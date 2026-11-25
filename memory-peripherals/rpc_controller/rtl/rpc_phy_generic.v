// rpc_phy_generic.v -- generic (technology-independent) DDR PHY for the RPC controller.
//
// Inputs from rpc_core are "per DRAM clock cycle" values (rise half / fall half) registered on clk.
// Value produced by the core during clock cycle k appears on the pins for DRAM cycle k+1
// (fixed one-cycle PHY latency for every signal, so all relative timing is preserved).
//
//   * CLK/CLK#      : forwarded clk
//   * DQS (write)   : edge-aligned with CLK   (two flops + clk-selected mux)
//   * DB, STB, CS#  : centre-aligned, launched from clk270 (= clk delayed by 3/4 period)
//   * read capture  : DQS delayed by DQS_DLY_PS (~90 deg) clocks per-lane capture flops, data
//                     handed to the clk domain through per-lane async FIFOs; the core's read gate
//                     masks DQS outside expected read bursts (DQS assumed biased low when Hi-Z).
//
// NOTE: the clk-selected output muxes and the '#' DQS delay are for simulation / generic use.
// For an FPGA build, replace them with vendor primitives (ODDR/IDDR/IDELAY, see rpc_phy_xil7.v).
`timescale 1ns/1ps
/* verilator lint_off UNUSEDPARAM */
module rpc_phy_generic #(
    parameter integer DQS_DLY_PS = 625          // read DQS delay (typically tCK/4), simulation only
) (
/* verilator lint_on UNUSEDPARAM */
    input  wire        clk,
    input  wire        clk270,
    input  wire        rst_n,
    // core side
    input  wire        p_cs_n,
    input  wire        p_stb_r, p_stb_f,
    input  wire        p_db_oe,
    input  wire [15:0] p_db_r, p_db_f,
    input  wire        p_dqs_oe,
    input  wire        p_dqs_r, p_dqs_f,
    input  wire        p_rd_gate,
    output wire        p_rd_valid,
    output wire [31:0] p_rd_beat,
    input  wire        p_rd_pop,
    output wire        p_dqs_level,
    // DRAM pins
    output wire        rpc_clk_p,
    output wire        rpc_clk_n,
    output wire        rpc_cs_n,
    output wire        rpc_stb,
    inout  wire [15:0] rpc_db,
    inout  wire [1:0]  rpc_dqs_p,
    inout  wire [1:0]  rpc_dqs_n
);
    // ---------------- edge-aligned group (DQS) ----------------
    reg dqs_rq, dqs_fq, dqs_oe_rq, dqs_oe_fq;
    always @(negedge clk or negedge rst_n)
        if (!rst_n) begin dqs_rq <= 1'b0; dqs_oe_rq <= 1'b0; end
        else begin dqs_rq <= p_dqs_r; dqs_oe_rq <= p_dqs_oe; end
    always @(posedge clk or negedge rst_n)
        if (!rst_n) begin dqs_fq <= 1'b0; dqs_oe_fq <= 1'b0; end
        else begin dqs_fq <= p_dqs_f; dqs_oe_fq <= p_dqs_oe; end
    wire dqs_o  = clk ? dqs_rq : dqs_fq;
    wire dqs_oe = clk ? dqs_oe_rq : dqs_oe_fq;

    assign rpc_clk_p = clk;
    assign rpc_clk_n = ~clk;
    assign rpc_dqs_p = dqs_oe ? {2{dqs_o}}  : 2'bzz;
    assign rpc_dqs_n = dqs_oe ? {2{~dqs_o}} : 2'bzz;

    // ---------------- centre-aligned group (DB, STB, CS#) ----------------
    reg [15:0] db_rq, db_fq;
    reg        db_oe_rq, db_oe_fq, stb_rq, stb_fq, cs_rq, cs_fq;
    always @(negedge clk270 or negedge rst_n)
        if (!rst_n) begin db_rq <= 16'd0; db_oe_rq <= 1'b0; stb_rq <= 1'b1; cs_rq <= 1'b1; end
        else begin db_rq <= p_db_r; db_oe_rq <= p_db_oe; stb_rq <= p_stb_r; cs_rq <= p_cs_n; end
    always @(posedge clk270 or negedge rst_n)
        if (!rst_n) begin db_fq <= 16'd0; db_oe_fq <= 1'b0; stb_fq <= 1'b1; cs_fq <= 1'b1; end
        else begin db_fq <= p_db_f; db_oe_fq <= p_db_oe; stb_fq <= p_stb_f; cs_fq <= p_cs_n; end
    wire [15:0] db_o  = clk270 ? db_rq : db_fq;
    wire        db_oe = clk270 ? db_oe_rq : db_oe_fq;
    assign rpc_db   = db_oe ? db_o : 16'hzzzz;
    assign rpc_stb  = clk270 ? stb_rq : stb_fq;
    assign rpc_cs_n = clk270 ? cs_rq : cs_fq;

    // ---------------- read capture ----------------
    reg gate_q;
    always @(posedge clk or negedge rst_n)
        if (!rst_n) gate_q <= 1'b0; else gate_q <= p_rd_gate;

    wire [1:0] dqs_in = rpc_dqs_p;
    wire [1:0] dqs_dly;
`ifdef SYNTHESIS
    assign dqs_dly = dqs_in;     // placeholder: a real implementation needs a ~90 deg delay element
`else
    assign #(DQS_DLY_PS / 1000.0) dqs_dly = dqs_in;
`endif
    wire [1:0] dqs_g = dqs_dly & {2{gate_q}};

    wire [1:0] lane_empty;
    wire [15:0] lane_q [0:1];
    genvar l;
    generate for (l = 0; l < 2; l = l + 1) begin : g_lane
        reg [7:0] rise_q;
        always @(posedge dqs_g[l]) rise_q <= rpc_db[8*l +: 8];
        wire wclk = ~dqs_g[l];                       // write on DQS falling edge
        rpc_async_fifo #(.W(16), .AW(4)) u_af (
            .wclk(wclk), .wrst_n(rst_n), .wen(1'b1), .wdata({rpc_db[8*l +: 8], rise_q}), .wfull(),
            .rclk(clk), .rrst_n(rst_n), .ren(p_rd_pop), .rdata(lane_q[l]), .rempty(lane_empty[l]));
    end endgenerate

    assign p_rd_valid = ~lane_empty[0] & ~lane_empty[1];
    // beat = {fall[15:0], rise[15:0]}, lane1 = DB[15:8]
    assign p_rd_beat  = {lane_q[1][15:8], lane_q[0][15:8], lane_q[1][7:0], lane_q[0][7:0]};

    // DQS level (refresh BUSY indication) -> clk domain
    (* ASYNC_REG = "TRUE" *) reg lvl1, lvl2;
    always @(posedge clk or negedge rst_n)
        if (!rst_n) begin lvl1 <= 1'b0; lvl2 <= 1'b0; end
        else begin lvl1 <= dqs_in[0]; lvl2 <= lvl1; end
    assign p_dqs_level = lvl2;
endmodule
