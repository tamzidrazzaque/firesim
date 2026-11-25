// rpc_ctrl_top_xil7.v -- RPC DRAM controller top level for Xilinx 7-series (rpc_phy_xil7 PHY).
// Generated from rpc_ctrl_top.v (only the PHY instance and the refclk200 port differ).
//
// Host interface (all on clk, valid/ready handshakes):
//   cmd   : cmd_write, cmd_addr[19:0] = WORD address {row[11:0], bank[1:0], col[5:0]},
//           cmd_len[5:0] = words-1 (1..64 words of 32 bytes)
//   wdata : one 256-bit WORD + 32-bit byte-enable per beat, in command order
//   rdata : one 256-bit WORD per beat, rd_last marks the last word of a read command,
//           rd_utr marks a word returned by a utility-register read (utr_req)
`timescale 1ns/1ps
module rpc_ctrl_top_xil7 #(
    parameter integer TCK_PS        = 2500,
    parameter integer CL            = 8,
    parameter integer STREAM_EN     = 1,
    parameter integer TOGGLE_EN     = 1,
    parameter integer LOOKAHEAD_EN  = 1,
    parameter integer DUMMY_RD_EN   = 1,
    parameter integer WB_AW         = 7,
    parameter integer RB_AW         = 6,
    parameter integer PWRUP_CYC     = 0,
    parameter integer TRESET_CYC    = 0,
    parameter integer TZQINIT_CYC   = 0,
    parameter [3:0]   ZOUT_CODE     = 4'b1010,
    parameter [2:0]   ODT_CODE      = 3'b000,
    parameter         ODTPD         = 1'b0,
    parameter         STBODT        = 1'b0,
    parameter integer REF_EN        = 1,
    parameter integer REF_INT_CYC   = 0,
    parameter integer REF_ALL_BANKS = 0,
    parameter [1:0]   REFOP         = 2'b00,
    parameter integer REF_ROWS      = 4096,
    parameter integer TDQSCK_MAX_PS = 7000,
    parameter integer ZQCS_INT_CYC  = 0,
    parameter integer TDPD_CYC      = 0,
    parameter integer TINITX_CYC    = 0,
    parameter integer DQS_IDELAY_TAPS = 8
) (
    input  wire         clk,
    input  wire         clk270,
    input  wire         refclk200,
    input  wire         rst_n,
    // host command
    input  wire         cmd_valid,
    output wire         cmd_ready,
    input  wire         cmd_write,
    input  wire [19:0]  cmd_addr,
    input  wire [5:0]   cmd_len,
    // host write data
    input  wire         wr_valid,
    output wire         wr_ready,
    input  wire [255:0] wr_data,
    input  wire [31:0]  wr_strb,
    // host read data
    output wire         rd_valid,
    input  wire         rd_ready,
    output wire [255:0] rd_data,
    output wire         rd_last,
    output wire         rd_utr,
    // maintenance / status
    input  wire         ref_req,
    input  wire         zq_req,
    input  wire         utr_req,
    input  wire [1:0]   utr_op,
    input  wire         pd_req,
    input  wire         dpd_req,
    output wire         init_done,
    output wire         in_pd,
    output wire         in_dpd,
    output wire         ref_busy,
    output wire [7:0]   err_flags,
    // RPC DRAM pins
    output wire         rpc_clk_p,
    output wire         rpc_clk_n,
    output wire         rpc_cs_n,
    output wire         rpc_stb,
    inout  wire [15:0]  rpc_db,
    inout  wire [1:0]   rpc_dqs_p,
    inout  wire [1:0]   rpc_dqs_n
);
    localparam SW = 94 + WB_AW;
    wire          s0_v, s1_v, s_pop;
    wire [SW-1:0] s0, s1;
    wire          wb_we, wb_release;
    wire [WB_AW-1:0] wb_waddr;
    wire [255:0]  wb_wdata;
    /* verilator lint_off UNUSEDSIGNAL */
    wire          fe_idle;          // frontend idle (status, unused here)
    /* verilator lint_on UNUSEDSIGNAL */

    rpc_frontend #(.WB_AW(WB_AW)) u_fe (
        .clk(clk), .rst_n(rst_n),
        .cmd_valid(cmd_valid), .cmd_ready(cmd_ready), .cmd_write(cmd_write),
        .cmd_addr(cmd_addr), .cmd_len(cmd_len),
        .wr_valid(wr_valid), .wr_ready(wr_ready), .wr_data(wr_data), .wr_strb(wr_strb),
        .wb_we(wb_we), .wb_waddr(wb_waddr), .wb_wdata(wb_wdata), .wb_release(wb_release),
        .s0_v(s0_v), .s0(s0), .s1_v(s1_v), .s1(s1), .s_pop(s_pop), .idle(fe_idle));

    wire        p_cs_n, p_stb_r, p_stb_f, p_db_oe, p_dqs_oe, p_dqs_r, p_dqs_f, p_rd_gate;
    wire [15:0] p_db_r, p_db_f;
    wire        p_rd_valid, p_rd_pop, p_dqs_level;
    wire [31:0] p_rd_beat;

    rpc_core #(
        .TCK_PS(TCK_PS), .CL(CL), .STREAM_EN(STREAM_EN), .TOGGLE_EN(TOGGLE_EN),
        .LOOKAHEAD_EN(LOOKAHEAD_EN), .DUMMY_RD_EN(DUMMY_RD_EN), .WB_AW(WB_AW), .RB_AW(RB_AW),
        .PWRUP_CYC(PWRUP_CYC), .TRESET_CYC(TRESET_CYC), .TZQINIT_CYC(TZQINIT_CYC),
        .ZOUT_CODE(ZOUT_CODE), .ODT_CODE(ODT_CODE), .ODTPD(ODTPD), .STBODT(STBODT),
        .REF_EN(REF_EN), .REF_INT_CYC(REF_INT_CYC), .REF_ALL_BANKS(REF_ALL_BANKS), .REFOP(REFOP),
        .REF_ROWS(REF_ROWS), .TDQSCK_MAX_PS(TDQSCK_MAX_PS), .ZQCS_INT_CYC(ZQCS_INT_CYC),
        .TDPD_CYC(TDPD_CYC), .TINITX_CYC(TINITX_CYC)
    ) u_core (
        .clk(clk), .rst_n(rst_n),
        .s0_v(s0_v), .s0(s0), .s1_v(s1_v), .s1(s1), .s_pop(s_pop),
        .wb_we(wb_we), .wb_waddr(wb_waddr), .wb_wdata(wb_wdata), .wb_release(wb_release),
        .rd_valid(rd_valid), .rd_ready(rd_ready), .rd_data(rd_data), .rd_last(rd_last), .rd_utr(rd_utr),
        .ref_req(ref_req), .zq_req(zq_req), .utr_req(utr_req), .utr_op(utr_op),
        .pd_req(pd_req), .dpd_req(dpd_req),
        .init_done(init_done), .in_pd(in_pd), .in_dpd(in_dpd), .ref_busy(ref_busy), .err_flags(err_flags),
        .p_cs_n(p_cs_n), .p_stb_r(p_stb_r), .p_stb_f(p_stb_f), .p_db_oe(p_db_oe),
        .p_db_r(p_db_r), .p_db_f(p_db_f), .p_dqs_oe(p_dqs_oe), .p_dqs_r(p_dqs_r), .p_dqs_f(p_dqs_f),
        .p_rd_gate(p_rd_gate), .p_rd_valid(p_rd_valid), .p_rd_beat(p_rd_beat), .p_rd_pop(p_rd_pop),
        .p_dqs_level(p_dqs_level));

    rpc_phy_xil7 #(.DQS_IDELAY_TAPS(DQS_IDELAY_TAPS)) u_phy (
        .clk(clk), .clk270(clk270), .refclk200(refclk200), .rst_n(rst_n),
        .p_cs_n(p_cs_n), .p_stb_r(p_stb_r), .p_stb_f(p_stb_f), .p_db_oe(p_db_oe),
        .p_db_r(p_db_r), .p_db_f(p_db_f), .p_dqs_oe(p_dqs_oe), .p_dqs_r(p_dqs_r), .p_dqs_f(p_dqs_f),
        .p_rd_gate(p_rd_gate), .p_rd_valid(p_rd_valid), .p_rd_beat(p_rd_beat), .p_rd_pop(p_rd_pop),
        .p_dqs_level(p_dqs_level),
        .rpc_clk_p(rpc_clk_p), .rpc_clk_n(rpc_clk_n), .rpc_cs_n(rpc_cs_n), .rpc_stb(rpc_stb),
        .rpc_db(rpc_db), .rpc_dqs_p(rpc_dqs_p), .rpc_dqs_n(rpc_dqs_n));
endmodule
