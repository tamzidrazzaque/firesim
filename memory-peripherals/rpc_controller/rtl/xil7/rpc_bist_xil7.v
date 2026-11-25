// rpc_bist_xil7.v -- FPGA bring-up wrapper: rpc_ctrl_top_xil7 + on-chip write/read-back self test.
// Only DRAM pins, clocks, reset and status leave the FPGA (the 256-bit host buses stay internal).
// Test loop: write NW words (LFSR data, all byte lanes) starting at word 0, read them back, compare,
// advance the LFSR seed, repeat.  pass_cnt counts clean passes, err latches any mismatch.
`timescale 1ns/1ps
module rpc_bist_xil7 #(
    parameter integer TCK_PS = 7500,
    parameter integer CL     = 3,
    parameter integer NW     = 256          // words per pass
) (
    input  wire        clk, clk270, refclk200, rst_n,
    output wire        init_done,
    output reg         err,
    output reg  [7:0]  pass_cnt,
    output wire        rpc_clk_p, rpc_clk_n, rpc_cs_n, rpc_stb,
    inout  wire [15:0] rpc_db,
    inout  wire [1:0]  rpc_dqs_p, rpc_dqs_n
);
    reg          cmd_valid, cmd_write;
    reg  [19:0]  cmd_addr;
    wire         cmd_ready, wr_ready, rd_valid, rd_last, rd_utr;
    reg          wr_valid;
    wire [255:0] rd_data;
    reg  [31:0]  lfsr_w, lfsr_r, seed;
    wire         in_pd, in_dpd, ref_busy;
    wire [7:0]   err_flags;

    function [31:0] lstep(input [31:0] x);
        lstep = {x[30:0], x[31] ^ x[21] ^ x[1] ^ x[0]};
    endfunction
    function [255:0] expand(input [31:0] x);
        expand = {x, ~x, {x[15:0], x[31:16]}, x ^ 32'h5A5A_A5A5, ~x ^ 32'h0F0F_F0F0, x + 32'd1, x - 32'd7, {x[7:0], x[31:8]}};
    endfunction

    rpc_ctrl_top_xil7 #(.TCK_PS(TCK_PS), .CL(CL), .DQS_IDELAY_TAPS(TCK_PS / 4 / 78)) u_ctrl (
        .clk(clk), .clk270(clk270), .refclk200(refclk200), .rst_n(rst_n),
        .cmd_valid(cmd_valid), .cmd_ready(cmd_ready), .cmd_write(cmd_write), .cmd_addr(cmd_addr), .cmd_len(6'd63),
        .wr_valid(wr_valid), .wr_ready(wr_ready), .wr_data(expand(lfsr_w)), .wr_strb(32'hFFFF_FFFF),
        .rd_valid(rd_valid), .rd_ready(1'b1), .rd_data(rd_data), .rd_last(rd_last), .rd_utr(rd_utr),
        .ref_req(1'b0), .zq_req(1'b0), .utr_req(1'b0), .utr_op(2'b00), .pd_req(1'b0), .dpd_req(1'b0),
        .init_done(init_done), .in_pd(in_pd), .in_dpd(in_dpd), .ref_busy(ref_busy), .err_flags(err_flags),
        .rpc_clk_p(rpc_clk_p), .rpc_clk_n(rpc_clk_n), .rpc_cs_n(rpc_cs_n), .rpc_stb(rpc_stb),
        .rpc_db(rpc_db), .rpc_dqs_p(rpc_dqs_p), .rpc_dqs_n(rpc_dqs_n));

    localparam S_IDLE = 2'd0, S_WR = 2'd1, S_RD = 2'd2, S_CHK = 2'd3;
    reg [1:0]  st;
    reg [15:0] wcnt, rcnt, ccnt;           // words written / read commands words / words checked
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            st <= S_IDLE; cmd_valid <= 1'b0; cmd_write <= 1'b0; cmd_addr <= 20'd0; wr_valid <= 1'b0;
            lfsr_w <= 32'h1; lfsr_r <= 32'h1; seed <= 32'h1; wcnt <= 0; rcnt <= 0; ccnt <= 0;
            err <= 1'b0; pass_cnt <= 8'd0;
        end else begin
            if (cmd_valid && cmd_ready) cmd_valid <= 1'b0;
            case (st)
                S_IDLE: if (init_done) begin
                    st <= S_WR; wcnt <= 0; rcnt <= 0; ccnt <= 0; lfsr_w <= seed; lfsr_r <= seed;
                    cmd_valid <= 1'b1; cmd_write <= 1'b1; cmd_addr <= 20'd0;
                end
                S_WR: begin
                    wr_valid <= 1'b1;
                    if (wr_valid && wr_ready) begin
                        lfsr_w <= lstep(lfsr_w); wcnt <= wcnt + 16'd1;
                        if (wcnt[5:0] == 6'd63) begin
                            if (wcnt + 16'd1 == NW) begin
                                wr_valid <= 1'b0; st <= S_RD;
                                cmd_valid <= 1'b1; cmd_write <= 1'b0; cmd_addr <= 20'd0;
                            end else begin
                                cmd_valid <= 1'b1; cmd_write <= 1'b1; cmd_addr <= wcnt + 16'd1;
                            end
                        end
                    end
                end
                S_RD: if (!cmd_valid || cmd_ready) begin
                    if (rcnt + 16'd64 < NW) begin
                        rcnt <= rcnt + 16'd64; cmd_valid <= 1'b1; cmd_write <= 1'b0; cmd_addr <= rcnt + 16'd64;
                    end else st <= S_CHK;
                end
                default: ;
            endcase
            if (rd_valid) begin
                if (rd_data != expand(lfsr_r)) err <= 1'b1;
                lfsr_r <= lstep(lfsr_r); ccnt <= ccnt + 16'd1;
                if (ccnt + 16'd1 == NW) begin
                    pass_cnt <= pass_cnt + 8'd1; seed <= lstep(lstep(seed) ^ 32'h9E37_79B9); st <= S_IDLE;
                end
            end
        end
    end
endmodule
