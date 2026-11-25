// rpc_phy_xil7.v -- Xilinx 7-series PHY for the RPC controller (drop-in for rpc_phy_generic).
//
// Same core-side contract as rpc_phy_generic (one-cycle output latency, DQS edge-aligned to CLK,
// DB/STB/CS# centre-aligned via an ODDR clocked by clk270 = clk + 270 deg, typically from an MMCM).
// Read capture: DQS -> IDELAYE2 (fixed ~90 deg) -> gate (core read window) -> BUFR -> capture flops
// -> per-lane async FIFO, exactly like the generic PHY.
//
// STATUS: synthesizes with Vivado 2023.1; NOT validated on hardware, and the source-synchronous
// input timing (DQS/DB skew, BUFR placement, gating glitch margin) needs board-level
// constraints/calibration (see docs/REPORT.md, limitations).
`timescale 1ns/1ps
module rpc_phy_xil7 #(
    parameter integer DQS_IDELAY_TAPS = 8,        // 78 ps/tap @ 200 MHz IDELAYCTRL refclk
    parameter         IODELAY_GRP     = "RPC_IODELAY"
) (
    input  wire        clk,
    input  wire        clk270,
    input  wire        refclk200,                 // IDELAYCTRL reference
    input  wire        rst_n,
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
    output wire        rpc_clk_p,
    output wire        rpc_clk_n,
    output wire        rpc_cs_n,
    output wire        rpc_stb,
    inout  wire [15:0] rpc_db,
    inout  wire [1:0]  rpc_dqs_p,
    inout  wire [1:0]  rpc_dqs_n
);
    wire rst = ~rst_n;

    // ---------------- IDELAYCTRL ----------------
    (* IODELAY_GROUP = IODELAY_GRP *)
    IDELAYCTRL u_idc (.REFCLK(refclk200), .RST(rst), .RDY());

    // ---------------- forwarded clock ----------------
    wire clk_oddr;
    ODDR #(.DDR_CLK_EDGE("SAME_EDGE"), .INIT(1'b0), .SRTYPE("SYNC")) u_ck_oddr (
        .Q(clk_oddr), .C(clk), .CE(1'b1), .D1(1'b1), .D2(1'b0), .R(1'b0), .S(1'b0));
    OBUFDS u_ck_obuf (.I(clk_oddr), .O(rpc_clk_p), .OB(rpc_clk_n));

    // ---------------- CS#, STB (centre aligned, clk270) ----------------
    wire cs_o, stb_o;
    ODDR #(.DDR_CLK_EDGE("SAME_EDGE"), .INIT(1'b1), .SRTYPE("SYNC")) u_cs_oddr (
        .Q(cs_o), .C(clk270), .CE(1'b1), .D1(p_cs_n), .D2(p_cs_n), .R(1'b0), .S(rst));
    ODDR #(.DDR_CLK_EDGE("SAME_EDGE"), .INIT(1'b1), .SRTYPE("SYNC")) u_stb_oddr (
        .Q(stb_o), .C(clk270), .CE(1'b1), .D1(p_stb_r), .D2(p_stb_f), .R(1'b0), .S(rst));
    OBUF u_cs_obuf  (.I(cs_o),  .O(rpc_cs_n));
    OBUF u_stb_obuf (.I(stb_o), .O(rpc_stb));

    // ---------------- DB (centre aligned, clk270) ----------------
    wire [15:0] db_in;
    genvar i;
    generate for (i = 0; i < 16; i = i + 1) begin : g_db
        wire d_o, t_o;
        ODDR #(.DDR_CLK_EDGE("SAME_EDGE"), .INIT(1'b0), .SRTYPE("SYNC")) u_d (
            .Q(d_o), .C(clk270), .CE(1'b1), .D1(p_db_r[i]), .D2(p_db_f[i]), .R(rst), .S(1'b0));
        ODDR #(.DDR_CLK_EDGE("SAME_EDGE"), .INIT(1'b1), .SRTYPE("SYNC")) u_t (
            .Q(t_o), .C(clk270), .CE(1'b1), .D1(~p_db_oe), .D2(~p_db_oe), .R(1'b0), .S(rst));
        wire d_i;
        IOBUF u_io (.I(d_o), .T(t_o), .O(d_i), .IO(rpc_db[i]));
        // matched input delay (0 taps): cancels the IDELAYE2 insertion delay present on the DQS path,
        // so DQS lags DB by exactly DQS_IDELAY_TAPS
        (* IODELAY_GROUP = IODELAY_GRP *)
        IDELAYE2 #(.IDELAY_TYPE("FIXED"), .IDELAY_VALUE(0), .DELAY_SRC("IDATAIN"),
                   .REFCLK_FREQUENCY(200.0), .SIGNAL_PATTERN("DATA"), .HIGH_PERFORMANCE_MODE("TRUE"))
            u_dly (.IDATAIN(d_i), .DATAOUT(db_in[i]), .C(1'b0), .CE(1'b0), .INC(1'b0), .LD(1'b0),
                   .LDPIPEEN(1'b0), .REGRST(1'b0), .CNTVALUEIN(5'd0), .CNTVALUEOUT(), .CINVCTRL(1'b0),
                   .DATAIN(1'b0));
    end endgenerate

    // ---------------- DQS (edge aligned, clk) + read capture ----------------
    reg gate_q;
    always @(posedge clk or posedge rst) if (rst) gate_q <= 1'b0; else gate_q <= p_rd_gate;

    wire [1:0]  lane_empty;
    wire [15:0] lane_q [0:1];
    wire [1:0]  dqs_in;
    generate for (i = 0; i < 2; i = i + 1) begin : g_dqs
        wire q_o, q_t, q_dly, q_g, q_clk;
        ODDR #(.DDR_CLK_EDGE("SAME_EDGE"), .INIT(1'b0), .SRTYPE("SYNC")) u_q (
            .Q(q_o), .C(clk), .CE(1'b1), .D1(p_dqs_r), .D2(p_dqs_f), .R(rst), .S(1'b0));
        ODDR #(.DDR_CLK_EDGE("SAME_EDGE"), .INIT(1'b1), .SRTYPE("SYNC")) u_t (
            .Q(q_t), .C(clk), .CE(1'b1), .D1(~p_dqs_oe), .D2(~p_dqs_oe), .R(1'b0), .S(rst));
        IOBUFDS u_io (.I(q_o), .T(q_t), .O(dqs_in[i]), .IO(rpc_dqs_p[i]), .IOB(rpc_dqs_n[i]));
        (* IODELAY_GROUP = IODELAY_GRP *)
        IDELAYE2 #(.IDELAY_TYPE("FIXED"), .IDELAY_VALUE(DQS_IDELAY_TAPS), .DELAY_SRC("IDATAIN"),
                   .REFCLK_FREQUENCY(200.0), .SIGNAL_PATTERN("CLOCK"), .HIGH_PERFORMANCE_MODE("TRUE"))
            u_dly (.IDATAIN(dqs_in[i]), .DATAOUT(q_dly), .C(1'b0), .CE(1'b0), .INC(1'b0), .LD(1'b0),
                   .LDPIPEEN(1'b0), .REGRST(1'b0), .CNTVALUEIN(5'd0), .CNTVALUEOUT(), .CINVCTRL(1'b0),
                   .DATAIN(1'b0));
        assign q_g = q_dly & gate_q;
        BUFR #(.BUFR_DIVIDE("BYPASS")) u_bufr (.I(q_g), .O(q_clk), .CE(1'b1), .CLR(1'b0));
        (* IOB = "TRUE" *) reg [7:0] rise_q;
        always @(posedge q_clk) rise_q <= db_in[8*i +: 8];
        rpc_async_fifo #(.W(16), .AW(4)) u_af (
            .wclk(~q_clk), .wrst_n(rst_n), .wen(1'b1), .wdata({db_in[8*i +: 8], rise_q}), .wfull(),
            .rclk(clk), .rrst_n(rst_n), .ren(p_rd_pop), .rdata(lane_q[i]), .rempty(lane_empty[i]));
    end endgenerate

    assign p_rd_valid = ~lane_empty[0] & ~lane_empty[1];
    assign p_rd_beat  = {lane_q[1][15:8], lane_q[0][15:8], lane_q[1][7:0], lane_q[0][7:0]};

    (* ASYNC_REG = "TRUE" *) reg lvl1, lvl2;
    always @(posedge clk or posedge rst) if (rst) begin lvl1 <= 1'b0; lvl2 <= 1'b0; end
                                        else begin lvl1 <= dqs_in[0]; lvl2 <= lvl1; end
    assign p_dqs_level = lvl2;
endmodule
