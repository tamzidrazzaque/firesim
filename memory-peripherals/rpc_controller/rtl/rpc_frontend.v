// rpc_frontend.v -- host command/write-data intake and burst "segmenter".
//
// Converts host commands (word address + length) into DRAM burst segments:
//   * a segment never crosses a 2KB page (64 WORDs): RPC bursts wrap inside the page (DS 2.5/3.1)
//   * a write segment never has a partially-masked word except its first and/or last word:
//     RPC only provides a first-word and a last-word byte mask per burst (DS 2.6/2.7)
//   * a write segment is only released when ALL its data words are in the write buffer,
//     because write data must be delivered at a fixed latency once the burst is issued.
// Segment record fields (LSB first):
//   wr(1) bank(2) row(12) col(6) nm1(6) wptr(WB_AW) m0(32) m1(32) ff(1) lf(1) clast(1)
`timescale 1ns/1ps
module rpc_frontend #(
    parameter WB_AW   = 7,          // write buffer depth = 2**WB_AW words (>= 64 required)
    parameter SQ_AW   = 2           // segment queue depth = 2**SQ_AW
) (
    input  wire               clk,
    input  wire               rst_n,
    // host command channel
    input  wire               cmd_valid,
    output wire               cmd_ready,
    input  wire               cmd_write,
    input  wire [19:0]        cmd_addr,     // WORD address {row[11:0], bank[1:0], col[5:0]}
    input  wire [5:0]         cmd_len,      // number of words - 1
    // host write data channel (one 256-bit WORD per beat, in command order)
    input  wire               wr_valid,
    output wire               wr_ready,
    input  wire [255:0]       wr_data,
    input  wire [31:0]        wr_strb,      // byte enables, 1 = write byte
    // write buffer write port
    output wire               wb_we,
    output wire [WB_AW-1:0]   wb_waddr,
    output wire [255:0]       wb_wdata,
    input  wire               wb_release,   // engine: one word transmitted, slot can be reused
    // segment queue (two-entry peek)
    output wire               s0_v,
    output wire [94+WB_AW-1:0] s0,
    output wire               s1_v,
    output wire [94+WB_AW-1:0] s1,
    input  wire               s_pop,
    output wire               idle          // no partially built command/segment inside
);
    localparam SW = 94 + WB_AW;
    localparam WBD = (1 << WB_AW);
    localparam SQD = (1 << SQ_AW);

    // ---------------- segment queue with 2-entry peek ----------------
    reg [SW-1:0] sq [0:SQD-1];
    reg [SQ_AW-1:0] sq_wp, sq_rp;
    reg [SQ_AW:0]   sq_cnt;
    wire sq_full = (sq_cnt == SQD);
    reg          emit;
    reg [SW-1:0] emit_rec;
    assign s0_v = (sq_cnt != 0);
    assign s1_v = (sq_cnt > 1);
    assign s0   = sq[sq_rp];
    assign s1   = sq[sq_rp + 1'b1];
    wire do_pop = s_pop & s0_v;
    always @(posedge clk) if (emit) sq[sq_wp] <= emit_rec;
    always @(posedge clk or negedge rst_n)
        if (!rst_n) begin sq_wp <= 0; sq_rp <= 0; sq_cnt <= 0; end
        else begin
            if (emit)   sq_wp <= sq_wp + 1'b1;
            if (do_pop) sq_rp <= sq_rp + 1'b1;
            sq_cnt <= sq_cnt + {{SQ_AW{1'b0}},emit} - {{SQ_AW{1'b0}},do_pop};
        end

    // ---------------- command state ----------------
    reg         busy, c_wr;
    reg [19:0]  c_addr;
    reg [6:0]   c_rem;          // remaining words incl. current (1..64)
    reg [WB_AW-1:0] wb_wp;
    reg [WB_AW:0]   wb_used;
    // open write segment
    reg [6:0]   o_cnt;
    reg [19:0]  o_addr;
    reg [WB_AW-1:0] o_wptr;
    reg [31:0]  o_m0, o_ml;
    reg         o_ff, o_lf;

    assign cmd_ready = ~busy;
    assign idle      = ~busy & (o_cnt == 0);
    wire   wb_space  = (wb_used < WBD);
    assign wr_ready  = busy & c_wr & wb_space & ~sq_full;
    wire   wacc      = wr_valid & wr_ready;
    assign wb_we     = wacc;
    assign wb_waddr  = wb_wp;
    assign wb_wdata  = wr_data;

    // read segmentation length
    wire [6:0] to_pg_end = 7'd64 - {1'b0, c_addr[5:0]};
    wire [6:0] rd_n      = (c_rem < to_pg_end) ? c_rem : to_pg_end;

    // write word classification
    wire        w_partial = ~&wr_strb;
    wire        w_lastc   = (c_rem == 7'd1) | (c_addr[5:0] == 6'd63);

    function [SW-1:0] mkrec;
        input        wr;
        input [19:0] addr;
        /* verilator lint_off UNUSEDSIGNAL */
        input [6:0]  n;              // 1..64 (bit 6 only set for 64 -> nm1 = 63)
        /* verilator lint_on UNUSEDSIGNAL */
        input [WB_AW-1:0] wptr;
        input [31:0] m0, m1;
        input        ff, lf, clast;
        begin
            mkrec = {clast, lf, ff, m1, m0, wptr, n[5:0] - 6'd1, addr[5:0], addr[19:8], addr[7:6], wr};
        end
    endfunction

    always @* begin
        emit = 1'b0;
        emit_rec = {SW{1'b0}};
        if (busy & ~c_wr & ~sq_full) begin
            emit = 1'b1;
            emit_rec = mkrec(1'b0, c_addr, rd_n, {WB_AW{1'b0}}, 32'd0, 32'd0, 1'b1, 1'b1, (c_rem == rd_n));
        end else if (wacc) begin
            if ((o_cnt != 0) & w_partial & ~w_lastc) begin
                // split: close the open segment before this partially-masked middle word
                emit = 1'b1;
                emit_rec = mkrec(1'b1, o_addr, o_cnt, o_wptr, o_m0, o_ml, o_ff, o_lf, 1'b0);
            end else if (w_lastc) begin
                emit = 1'b1;
                if (o_cnt == 0)
                    emit_rec = mkrec(1'b1, c_addr, 7'd1, wb_wp, ~wr_strb, ~wr_strb, ~w_partial, ~w_partial, (c_rem == 7'd1));
                else
                    emit_rec = mkrec(1'b1, o_addr, o_cnt + 7'd1, o_wptr, o_m0, ~wr_strb, o_ff, ~w_partial, (c_rem == 7'd1));
            end
        end
    end

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            busy <= 1'b0; c_wr <= 1'b0; c_addr <= 0; c_rem <= 0;
            wb_wp <= 0; wb_used <= 0;
            o_cnt <= 0; o_addr <= 0; o_wptr <= 0; o_m0 <= 0; o_ml <= 0; o_ff <= 1'b0; o_lf <= 1'b0;
        end else begin
            wb_used <= wb_used + {{WB_AW{1'b0}},wacc} - {{WB_AW{1'b0}},wb_release};
            if (~busy) begin
                if (cmd_valid) begin
                    busy   <= 1'b1;
                    c_wr   <= cmd_write;
                    c_addr <= cmd_addr;
                    c_rem  <= {1'b0, cmd_len} + 7'd1;
                end
            end else if (~c_wr) begin
                if (~sq_full) begin
                    c_addr <= c_addr + {13'd0, rd_n};
                    c_rem  <= c_rem - rd_n;
                    if (c_rem == rd_n) busy <= 1'b0;
                end
            end else if (wacc) begin
                wb_wp <= wb_wp + 1'b1;
                if ((o_cnt != 0) & w_partial & ~w_lastc) begin
                    // previous segment emitted; this word starts a new one
                    o_cnt  <= 7'd1;
                    o_addr <= c_addr;
                    o_wptr <= wb_wp;
                    o_m0   <= ~wr_strb;
                    o_ff   <= 1'b0;
                    o_ml   <= ~wr_strb;
                    o_lf   <= 1'b0;
                end else if (w_lastc) begin
                    o_cnt <= 7'd0;
                end else begin
                    if (o_cnt == 0) begin
                        o_addr <= c_addr;
                        o_wptr <= wb_wp;
                        o_m0   <= ~wr_strb;
                        o_ff   <= ~w_partial;
                    end
                    o_cnt <= o_cnt + 7'd1;
                    o_ml  <= ~wr_strb;
                    o_lf  <= ~w_partial;
                end
                c_addr <= c_addr + 20'd1;
                c_rem  <= c_rem - 7'd1;
                if (c_rem == 7'd1) busy <= 1'b0;
            end
        end
    end
endmodule
