// rpc_core.v -- RPC DRAM protocol engine (technology independent, single clock domain).
//
// Clock: clk = DRAM CLK frequency (1:1).  All outputs are registered "per DRAM clock cycle"
// values handed to a PHY (rpc_phy_*), which serializes rise/fall halves (DDR).
//
// Key structure (see docs/ARCHITECTURE.md):
//   * a free-running 8-cycle phase counter defines a global "slot" grid; every request packet is
//     issued on phase 0 (T == 0 mod 8), serial packets occupy whole slots.
//   * parallel-command decision at phase 3 (for the slot starting 5 cycles later),
//     serial-packet decision at phase 4 (for the slot starting 4 cycles later).
//   * one word descriptor per data slot is pushed into a 3-slot delay line; write masks/data,
//     DQS, and the read gate are generated from it at fixed offsets from RL.
`timescale 1ns/1ps
module rpc_core #(
    parameter integer TCK_PS        = 2500,     // DRAM clock period (ps)
    parameter integer CL            = 8,        // 3, 8, 10, 11 (datasheet MRS codes)
    parameter integer STREAM_EN     = 1,        // allow address-streaming (serial RD/WR, BST, toggle)
    parameter integer TOGGLE_EN     = 1,        // allow serial Toggle R/W inside a stream
    parameter integer LOOKAHEAD_EN  = 1,        // pipelined ACT/PRE for the next segment
    parameter integer DUMMY_RD_EN   = 1,        // allow discarded read words while a stream waits
    parameter integer WB_AW         = 7,
    parameter integer RB_AW         = 6,
    parameter integer PWRUP_CYC     = 0,        // 0 => 200us from TCK_PS
    parameter integer TRESET_CYC    = 0,        // 0 => 5us
    parameter integer TZQINIT_CYC   = 0,        // 0 => 2us
    parameter [3:0]   ZOUT_CODE     = 4'b1010,  // 40 ohm
    parameter [2:0]   ODT_CODE      = 3'b000,   // ODT open
    parameter         ODTPD         = 1'b0,
    parameter         STBODT        = 1'b0,
    parameter integer REF_EN        = 1,
    parameter integer REF_INT_CYC   = 0,        // cycles between REF commands; 0 => 16ms (64ms/4 banks)
    parameter integer REF_ALL_BANKS = 0,        // 1: refresh all 4 banks per command
    parameter [1:0]   REFOP         = 2'b00,    // 00 FST (tREFI=100ns), 01 LP (3.2us)
    parameter integer REF_ROWS      = 4096,     // rows per bank (fallback refresh timeout only)
    parameter integer TDQSCK_MAX_PS = 7000,
    parameter integer ZQCS_INT_CYC  = 0,        // 0 = no periodic ZQCS
    parameter integer TDPD_CYC      = 0,        // 0 => 500us minimum deep power-down
    parameter integer TINITX_CYC    = 0         // 0 => 200us tINIT after DPD exit
) (
    input  wire               clk,
    input  wire               rst_n,
    // segment queue (from rpc_frontend)
    input  wire               s0_v,
    input  wire [94+WB_AW-1:0] s0,
    input  wire               s1_v,
    input  wire [94+WB_AW-1:0] s1,
    output reg                s_pop,
    // write buffer write side (from frontend) and release
    input  wire               wb_we,
    input  wire [WB_AW-1:0]   wb_waddr,
    input  wire [255:0]       wb_wdata,
    output reg                wb_release,
    // host read return
    output wire               rd_valid,
    input  wire               rd_ready,
    output wire [255:0]       rd_data,
    output wire               rd_last,
    output wire               rd_utr,
    // maintenance / status
    input  wire               ref_req,          // pulse: refresh now (in addition to the timer)
    input  wire               zq_req,           // pulse: ZQ short calibration
    input  wire               utr_req,          // pulse: utility register read (returns 1 word)
    input  wire [1:0]         utr_op,
    input  wire               pd_req,           // level: enter/stay in power-down when idle
    input  wire               dpd_req,          // level: enter/stay in deep power-down when idle
    output wire               init_done,
    output wire               in_pd,
    output wire               in_dpd,
    output wire               ref_busy,
    output reg  [7:0]         err_flags,        // sticky diagnostic flags
    // PHY interface (values for one DRAM clock cycle; PHY adds a fixed latency)
    output reg                p_cs_n,
    output reg                p_stb_r, p_stb_f,
    output reg                p_db_oe,
    output reg  [15:0]        p_db_r, p_db_f,
    output reg                p_dqs_oe,
    output reg                p_dqs_r, p_dqs_f,
    output reg                p_rd_gate,
    input  wire               p_rd_valid,
    input  wire [31:0]        p_rd_beat,        // {fall[15:0], rise[15:0]}
    output wire               p_rd_pop,
    input  wire               p_dqs_level       // synchronized DQS level (refresh BUSY detect)
);
    // ------------------------------------------------------------------------------------------
    // derived timing (cycles)
    // ------------------------------------------------------------------------------------------
    localparam integer RL      = CL + 1;                 // AL = 1 fixed
    localparam integer T_RCD   = (13750 + TCK_PS - 1) / TCK_PS;
    localparam integer T_RP    = (13750 + TCK_PS - 1) / TCK_PS;
    localparam integer T_RC    = (48750 + TCK_PS - 1) / TCK_PS;
    localparam integer T_RAS   = (35000 + TCK_PS - 1) / TCK_PS;
    localparam integer T_WRc   = (15000 + TCK_PS - 1) / TCK_PS;
    localparam integer T_RRD   = (7500  + TCK_PS - 1) / TCK_PS;
    localparam integer T_CSS   = (10000 + TCK_PS - 1) / TCK_PS;
    localparam integer T_CSH   = (5000  + TCK_PS - 1) / TCK_PS;
    localparam integer T_MOD0  = (15000 + TCK_PS - 1) / TCK_PS;
    localparam integer T_MOD   = (T_MOD0 > 12) ? T_MOD0 : 12;
    localparam integer T_PXCSL = (10000 + TCK_PS - 1) / TCK_PS;
    localparam integer T_CKE0  = (7500  + TCK_PS - 1) / TCK_PS;
    localparam integer T_CKE   = (T_CKE0 > 3) ? T_CKE0 : 3;
    localparam integer T_ZQCS  = (90000 + TCK_PS - 1) / TCK_PS;
    localparam integer T_RFQSL = (5000  + TCK_PS - 1) / TCK_PS;
    localparam integer T_REFI  = ((REFOP == 2'b01) ? 3200000 : 100000) / TCK_PS + 1;
    localparam integer T_RFQSD = 3 * T_REFI;
    localparam integer T_PWRUP = (PWRUP_CYC   != 0) ? PWRUP_CYC   : (200000000 / TCK_PS + 1);
    localparam integer T_RESET = (TRESET_CYC  != 0) ? TRESET_CYC  : (5000000  / TCK_PS + 1);
    localparam integer T_ZQINIT= (TZQINIT_CYC != 0) ? TZQINIT_CYC : (2000000  / TCK_PS + 1);
    localparam integer T_DPD   = (TDPD_CYC   != 0) ? TDPD_CYC   : 500000000 / TCK_PS + 1;
    localparam integer T_INITX = (TINITX_CYC != 0) ? TINITX_CYC : 200000000 / TCK_PS + 1;   // tINIT after DPD exit
    localparam integer T_REFINT= (REF_INT_CYC != 0) ? REF_INT_CYC : (15500000 / TCK_PS) * 1000;
    localparam integer NREFB   = REF_ALL_BANKS ? 4 : 1;
    // worst-case refresh duration used when BUSY cannot be observed (+12.5% margin on rows x tREFI)
    localparam integer T_REFMAX= (NREFB * REF_ROWS * T_REFI / 8) * 9 + T_RFQSD + 64;
    // nWR: smallest legal MRS value >= tWR
    localparam integer NWR     = (T_WRc <= 4) ? 4 : (T_WRc <= 6) ? 6 : (T_WRc <= 7) ? 7 : (T_WRc <= 8) ? 8 :
                                 (T_WRc <= 10) ? 10 : (T_WRc <= 12) ? 12 : (T_WRc <= 14) ? 14 : 16;
    localparam [2:0]   NWR_CODE= (NWR == 4) ? 3'd0 : (NWR == 6) ? 3'd1 : (NWR == 7) ? 3'd2 : (NWR == 8) ? 3'd3 :
                                 (NWR == 10) ? 3'd4 : (NWR == 12) ? 3'd5 : (NWR == 14) ? 3'd6 : 3'd7;
    localparam integer T_WR    = (NWR > T_WRc) ? NWR : T_WRc;
    localparam [2:0]   CL_CODE = (CL == 8) ? 3'b000 : (CL == 10) ? 3'b001 : (CL == 11) ? 3'b010 : 3'b110;
    localparam integer NBUB    = (CL <= 4) ? 0 : (CL <= 12) ? 1 : 2;        // Table 3-1
    localparam integer POST    = (CL == 3) ? 1 : 5;                         // tWPST 0.5 / 4.5 tCK
    // before MRS the DRAM is at its default CL=8, so init packets need the 4.5 tCK postamble
    localparam integer GX      = (TDQSCK_MAX_PS + TCK_PS - 1) / TCK_PS + 1; // read gate tail
    localparam integer TBESL_R = 9, TBESL_W = 11;
    localparam integer DP      = 5;    // parallel decision lead (phase 3 -> phase 0)
    localparam integer DS      = 2;    // serial decision lead   (phase 6 -> phase 0)
    localparam [2:0]   PH_PAR  = 3'd3, PH_SER = 3'd6;
    localparam integer RBD     = (1 << RB_AW);
    localparam integer SW      = 94 + WB_AW;

    // ------------------------------------------------------------------------------------------
    // packet builders
    // ------------------------------------------------------------------------------------------
    // 32-bit request packet: [15:0] = rising-edge half, [31:16] = falling-edge half
    function [31:0] pk_rdwr(input wr, input [1:0] ba, input [5:0] col, input [5:0] bc);
        pk_rdwr = {col[5], col[4], col[3], 13'd0,
                   col[2], col[1], col[0], 2'b00, bc, ba[1], ba[0], 2'b00, wr};
    endfunction
    function [31:0] pk_act(input [1:0] ba, input [11:0] row);
        pk_act = {3'd0, row, 1'b0, 11'd0, ba[1], ba[0], 3'b101};
    endfunction
    function [31:0] pk_pre(input [3:0] bk);
        pk_pre = {16'd0, 6'd0, bk, 3'b000, 3'b100};   // BK3..0 = DB[9:6]
    endfunction
    function [31:0] pk_ref(input [3:0] bk, input [1:0] op);
        pk_ref = {13'd0, op[1], op[0], 1'b0, 6'd0, bk, 3'b000, 3'b110};   // BK3..0 = DB[9:6]
    endfunction
    localparam [31:0] PK_MRS   = {1'b0, ODTPD, 1'b0 /*CSRFX*/, STBODT, 12'd0,
                                  ODT_CODE, ZOUT_CODE, NWR_CODE, CL_CODE, 3'b010};
    localparam [31:0] PK_RESET = {15'd0, 1'b1, 13'd0, 3'b000};
    localparam [31:0] PK_PD    = {13'd0, 3'b001, 13'd0, 3'b010};
    localparam [31:0] PK_DPD   = {13'd0, 3'b101, 13'd0, 3'b010};
    function [31:0] pk_zq(input [1:0] op);
        pk_zq = {15'd0, 1'b1, op, 11'd0, 3'b001};
    endfunction
    function [31:0] pk_utr(input en, input [1:0] op);
        pk_utr = {16'd0, 10'd0, op, en, 3'b111};
    endfunction
    // 16-bit serial packets, bit 0 transmitted first
    localparam [15:0] SP_NOP = 16'hFFFF;
    localparam [15:0] SP_TOG = 16'h0004;
    localparam [15:0] SP_BST = 16'h0008;
    function [15:0] sp_rdwr(input rd, input [1:0] ba, input [5:0] col);
        sp_rdwr = {5'd0, col, rd, ba[1], ba[0], 2'b10};
    endfunction
    function [15:0] sp_act(input [1:0] ba, input [11:0] row);
        sp_act = {row, ba[1], ba[0], 2'b01};
    endfunction
    function [15:0] sp_pre(input [3:0] bk, input bst);
        sp_pre = {6'd0, bk, 2'b01, bst, 3'b000};
    endfunction

    // ------------------------------------------------------------------------------------------
    // segment field extraction
    // ------------------------------------------------------------------------------------------
    // The decision logic uses REGISTERED copies of the segment queue head (s0r/s1r) and of all
    // per-bank "timing satisfied" flags.  They are computed in the cycle before each decision
    // (phase 2 for the parallel decision, phase 4 for the serial one) with threshold lead+1;
    // nothing that they depend on can change in that one cycle (counters are only loaded at
    // decision phases, the queue head only changes after a pop), so behaviour is identical to a
    // same-cycle evaluation while the critical path is cut (FPGA timing).
    /* verilator lint_off UNUSEDSIGNAL */
    reg [SW-1:0] s0r, s1r;               // s1r: only bank/row are used
    /* verilator lint_on UNUSEDSIGNAL */
    reg          s0r_v, s1r_v;
    wire        s0_wr   = s0r[0];
    wire [1:0]  s0_ba   = s0r[2:1];
    wire [11:0] s0_row  = s0r[14:3];
    wire [5:0]  s0_col  = s0r[20:15];
    wire [5:0]  s0_nm1  = s0r[26:21];
    wire [WB_AW-1:0] s0_wp = s0r[27 +: WB_AW];
    wire [31:0] s0_m0   = s0r[27+WB_AW +: 32];
    wire [31:0] s0_m1   = s0r[59+WB_AW +: 32];
    wire        s0_ff   = s0r[91+WB_AW];
    wire        s0_lf   = s0r[92+WB_AW];
    wire        s0_cl   = s0r[93+WB_AW];
    wire [6:0]  s0_n    = {1'b0, s0_nm1} + 7'd1;
    wire [1:0]  s1_ba   = s1r[2:1];
    wire [11:0] s1_row  = s1r[14:3];
    // live (unregistered) fields, only used by the precompute stage
    wire [1:0]  l0_ba   = s0[2:1];
    wire [11:0] l0_row  = s0[14:3];
    wire [6:0]  l0_n    = {1'b0, s0[26:21]} + 7'd1;
    wire [1:0]  l1_ba   = s1[2:1];
    wire [11:0] l1_row  = s1[14:3];

    // word descriptor
    localparam integer DW = 6 + WB_AW + 64;
    function [DW-1:0] mkdesc(input v, input wr, input first, input disc, input clast, input utr,
                             input [WB_AW-1:0] wp, input [31:0] m0, input [31:0] m1);
        mkdesc = {m1, m0, wp, utr, clast, disc, first, wr, v};
    endfunction
    `define D_V(d)     d[0]
    `define D_WR(d)    d[1]
    `define D_FIRST(d) d[2]
    `define D_DISC(d)  d[3]
    `define D_CLAST(d) d[4]
    `define D_UTR(d)   d[5]
    `define D_WP(d)    d[6 +: WB_AW]
    `define D_M0(d)    d[6+WB_AW +: 32]
    `define D_M1(d)    d[38+WB_AW +: 32]

    // ------------------------------------------------------------------------------------------
    // state
    // ------------------------------------------------------------------------------------------
    localparam [3:0] M_PWRUP = 4'd0, M_RESET = 4'd1, M_PREA = 4'd2, M_MRS = 4'd3, M_ZQI = 4'd4,
                     M_RUN = 4'd5, M_REFW = 4'd6, M_REFB = 4'd7, M_REFX = 4'd8, M_PD = 4'd9,
                     M_PDX = 4'd10, M_DPD = 4'd11, M_DPDX = 4'd12;
    reg [3:0]  mst;
    reg [31:0] mtim;
    reg [2:0]  ph;
    reg [3:0]  bopen;
    reg [47:0] brow;
    reg [31:0] c_act, c_cas, c_pre;      // 4 x 8-bit per-bank "cycles until allowed"
    reg [31:0] c_ras;                    // tRAS only (BST+PRE: the DRAM itself handles tWR / data)
    reg [7:0]  c_rrd;
    reg [15:0] c_par;
    // stream
    reg        st_act, st_wr, st_ser, st_nat, st_cl;
    reg [6:0]  st_rem, st_k;
    reg [1:0]  st_ba;
    reg [WB_AW-1:0] st_wp;
    reg [1:0]  st_tog;
    // slot registers
    reg        nx_pv;
    reg [31:0] nx_p;
    reg [15:0] nx_s, cur_s;
    reg [1:0]  rst_slots;
    reg [DW-1:0] w_x, w_x1;
    reg [DW-1:0] dl0, dl1, dl2;
    // misc
    reg [2:0]  dqs_post;
    reg [5:0]  gate_cnt;
    reg [255:0] wcur;
    reg [7:0]  cs_hold, cs_age, wr_cs;
    reg [RB_AW:0] rd_out;               // read words reserved (issued, not yet taken by host)
    reg [31:0] ref_tim, zq_tim;
    reg        ref_due, zq_due, utr_due;
    reg [1:0]  utr_step, utr_opq;
    reg [1:0]  ref_rr;
    reg        dqs_s1;                  // extra stage on the synchronized DQS level
    reg        ref_fb;                  // refresh BUSY not observed -> worst-case wait
    // precomputed decision inputs (see comment at segment field extraction)
    reg [3:0]  f_act, f_cas, f_pre, f_ras;
    reg        f_rrd, f_par, f_all_act, f_all_pre;
    reg        q_bo0, q_rh0, q_bo1, q_rh1, q_cred0;

    // "usable": initialised and not in (or recovering from) deep power-down
    assign init_done = (mst == M_RUN) || (mst == M_REFW) || (mst == M_REFB) || (mst == M_REFX) ||
                       (mst == M_PD) || (mst == M_PDX);
    assign in_pd   = (mst == M_PD);
    assign in_dpd  = (mst == M_DPD);
    assign ref_busy= (mst == M_REFW) || (mst == M_REFB) || (mst == M_REFX);

    // ------------------------------------------------------------------------------------------
    // write buffer RAM (written by frontend, read by data path)
    // ------------------------------------------------------------------------------------------
    reg [255:0] wbuf [0:(1<<WB_AW)-1];
    wire [WB_AW-1:0] wb_ra;
    reg [255:0] wb_rq;
    always @(posedge clk) begin
        if (wb_we) wbuf[wb_waddr] <= wb_wdata;
        wb_rq <= wbuf[wb_ra];
    end

    // ------------------------------------------------------------------------------------------
    // helpers
    // ------------------------------------------------------------------------------------------
    function [7:0] g8(input [31:0] v, input [1:0] i);
        g8 = v[i*8 +: 8];
    endfunction
    function [7:0] dec8(input [7:0] v);
        dec8 = (v == 0) ? 8'd0 : v - 8'd1;
    endfunction
    function [7:0] mx8(input [7:0] a, input integer b);
        mx8 = (b > a) ? b[7:0] : a;
    endfunction

    // credits
    wire [RB_AW:0] rd_credit = RBD[RB_AW:0] - rd_out;

    // ------------------------------------------------------------------------------------------
    // combinational next-state
    // ------------------------------------------------------------------------------------------
    reg  [3:0]  n_mst;   reg [31:0] n_mtim;
    reg  [3:0]  n_bopen; reg [47:0] n_brow;
    reg  [31:0] n_c_act, n_c_cas, n_c_pre, n_c_ras;
    reg  [7:0]  n_c_rrd; reg [15:0] n_c_par;
    // counter load requests: at most one per counter per cycle (decisions are exclusive), so each
    // counter needs a single max() comparator after the decision logic
    reg  [3:0]  ld_act, ld_cas, ld_pre, ld_ras;
    reg  [31:0] v_act, v_cas, v_pre, v_ras;
    reg         ld_rrd, ld_par;
    reg  [7:0]  v_rrd;
    reg  [15:0] v_par;
    // registered load requests, applied one cycle after the decision (value pre-decremented)
    reg  [3:0]  ldq_act, ldq_cas, ldq_pre, ldq_ras;
    reg  [31:0] vq_act, vq_cas, vq_pre, vq_ras;
    reg         ldq_rrd, ldq_par;
    reg  [7:0]  vq_rrd;
    reg  [15:0] vq_par;
    reg         n_st_act, n_st_wr, n_st_ser, n_st_nat, n_st_cl;
    reg  [6:0]  n_st_rem, n_st_k;
    reg  [1:0]  n_st_ba;  reg [WB_AW-1:0] n_st_wp; reg [1:0] n_st_tog;
    reg         n_nx_pv;  reg [31:0] n_nx_p; reg [15:0] n_nx_s;
    reg  [1:0]  n_rst_slots;
    reg  [DW-1:0] n_w_x, n_w_x1;
    reg  [7:0]  n_cs_hold;
    reg         n_ref_due, n_zq_due, n_utr_due;
    reg  [1:0]  n_utr_step, n_ref_rr;
    reg         n_ref_fb;
    reg  [6:0]  rsv;                    // read words reserved this cycle
    reg  [7:0]  n_err;
    integer     i;
    reg  [1:0]  b;
    reg         par_ok, cs_ok, maint, any_open, all_pre_ok, all_act_ok, issued;
    reg  [3:0]  omask;
    reg         stream_mode, can_same, can_tog, can_dmy, rowhit0, s0_ready;
    reg  [15:0] la_s;                   // lookahead serial packet
    reg         la_v;
    reg  [6:0]  rel_end;

    // lookahead helper: produce a serial ACT/PRE for segment s0 if useful and legal now
    task automatic lookahead_ser;
        begin
            la_v = 1'b0; la_s = SP_NOP;
            if (LOOKAHEAD_EN != 0 && s0r_v && !maint && (s0_ba != st_ba)) begin
                if (q_bo0 && !q_rh0) begin
                    if (f_pre[s0_ba]) begin
                        la_v = 1'b1; la_s = sp_pre(4'b0001 << s0_ba, 1'b0);
                    end
                end else if (!q_bo0) begin
                    if (f_act[s0_ba] && f_rrd) begin
                        la_v = 1'b1; la_s = sp_act(s0_ba, s0_row);
                    end
                end
            end
        end
    endtask

    always @* begin
        // defaults: hold / count down
        n_mst = mst; n_mtim = (mtim == 0) ? 32'd0 : mtim - 32'd1;
        n_bopen = bopen; n_brow = brow;
        for (i = 0; i < 4; i = i + 1) begin
            n_c_act[i*8 +: 8] = dec8(c_act[i*8 +: 8]);
            n_c_cas[i*8 +: 8] = dec8(c_cas[i*8 +: 8]);
            n_c_pre[i*8 +: 8] = dec8(c_pre[i*8 +: 8]);
            n_c_ras[i*8 +: 8] = dec8(c_ras[i*8 +: 8]);
        end
        n_c_rrd = dec8(c_rrd);
        n_c_par = (c_par == 0) ? 16'd0 : c_par - 16'd1;
        // loads requested by the previous cycle's decision
        for (i = 0; i < 4; i = i + 1) begin
            if (ldq_act[i] && (vq_act[i*8 +: 8] > n_c_act[i*8 +: 8])) n_c_act[i*8 +: 8] = vq_act[i*8 +: 8];
            if (ldq_cas[i] && (vq_cas[i*8 +: 8] > n_c_cas[i*8 +: 8])) n_c_cas[i*8 +: 8] = vq_cas[i*8 +: 8];
            if (ldq_pre[i] && (vq_pre[i*8 +: 8] > n_c_pre[i*8 +: 8])) n_c_pre[i*8 +: 8] = vq_pre[i*8 +: 8];
            if (ldq_ras[i] && (vq_ras[i*8 +: 8] > n_c_ras[i*8 +: 8])) n_c_ras[i*8 +: 8] = vq_ras[i*8 +: 8];
        end
        if (ldq_rrd && (vq_rrd > n_c_rrd)) n_c_rrd = vq_rrd;
        if (ldq_par && (vq_par > n_c_par)) n_c_par = vq_par;
        ld_act = 4'd0; ld_cas = 4'd0; ld_pre = 4'd0; ld_ras = 4'd0; ld_rrd = 1'b0; ld_par = 1'b0;
        v_act = 32'd0; v_cas = 32'd0; v_pre = 32'd0; v_ras = 32'd0; v_rrd = 8'd0; v_par = 16'd0;
        n_st_act = st_act; n_st_wr = st_wr; n_st_ser = st_ser; n_st_nat = st_nat; n_st_cl = st_cl;
        n_st_rem = st_rem; n_st_k = st_k; n_st_ba = st_ba; n_st_wp = st_wp; n_st_tog = st_tog;
        n_nx_pv = nx_pv; n_nx_p = nx_p; n_nx_s = nx_s; n_rst_slots = rst_slots;
        n_w_x = w_x; n_w_x1 = w_x1;
        n_cs_hold = dec8(cs_hold);
        n_ref_due = ref_due; n_zq_due = zq_due; n_utr_due = utr_due;
        n_utr_step = utr_step; n_ref_rr = ref_rr; n_ref_fb = ref_fb;
        n_err = err_flags;
        s_pop = 1'b0; rsv = 7'd0;
        issued = 1'b0;
        la_v = 1'b0; la_s = SP_NOP;
        stream_mode = 1'b0; can_same = 1'b0; can_tog = 1'b0; can_dmy = 1'b0;
        rowhit0 = 1'b0; s0_ready = 1'b0; rel_end = 7'd0; b = 2'd0;

        // request flags
        if (ref_req) n_ref_due = 1'b1;
        if (zq_req)  n_zq_due  = 1'b1;
        if (utr_req && !utr_due) begin n_utr_due = 1'b1; end
        maint = ref_due | zq_due | utr_due | (dpd_req & ~s0r_v) | (pd_req & ~s0r_v);

        any_open = |bopen;
        omask = bopen;
        all_pre_ok = f_all_pre; all_act_ok = f_all_act;
        cs_ok  = (p_cs_n == 1'b0) && ({24'd0, cs_age} + DP >= T_CSS + 1);
        par_ok = f_par && cs_ok;

        // ---------------- slot boundary: shift slot registers ----------------
        if (ph == 3'd7) begin
            n_nx_pv = 1'b0; n_nx_p = 32'd0;
            n_nx_s  = (rst_slots != 0) ? 16'h0000 : SP_NOP;
            if (rst_slots != 0) n_rst_slots = rst_slots - 2'd1;
            n_w_x  = w_x1;
            n_w_x1 = {DW{1'b0}};
        end

        // ---------------- maintenance / init state machine (non-slot parts) ----------------
        case (mst)
            M_PWRUP: if (mtim == 0) n_mst = M_RESET;
            M_REFW: begin   // wait for DQS BUSY high (within tRFQSd)
                if (dqs_s1) begin n_mst = M_REFB; n_mtim = T_REFMAX; n_ref_fb = 1'b0; end
                else if (mtim == 0) begin                 // BUSY never seen: fall back to worst-case wait
                    n_mst = M_REFB; n_mtim = T_REFMAX; n_ref_fb = 1'b1; n_err[0] = 1'b1;
                end
            end
            M_REFB: begin   // wait for BUSY to drop (or the worst-case timeout)
                if (!ref_fb && !dqs_s1) begin n_mst = M_REFX; n_mtim = T_RFQSL + T_PXCSL + 4; end
                else if (mtim == 0) begin
                    n_mst = M_REFX; n_mtim = T_RFQSL + T_PXCSL + 4;
                    if (!ref_fb) n_err[1] = 1'b1;
                end
            end
            M_REFX: if (mtim == 0) n_mst = M_RUN;
            M_PD:   if (mtim == 0 && (!pd_req || s0r_v || ref_due || zq_due || utr_due || dpd_req)) begin
                        n_mst = M_PDX; n_mtim = T_PXCSL + 2;
                    end
            M_PDX:  if (mtim == 0) n_mst = M_RUN;
            M_DPD:  if (mtim == 0 && !dpd_req) begin n_mst = M_DPDX; n_mtim = T_INITX; end
            M_DPDX: if (mtim == 0) n_mst = M_RESET;
            default: ;
        endcase

        // ---------------- parallel decision (phase 3) ----------------
        if (ph == PH_PAR && !st_act && par_ok) begin
            case (mst)
                M_RESET: begin
                    n_nx_pv = 1'b1; n_nx_p = PK_RESET; n_nx_s = 16'h0000; n_rst_slots = 2'd1; // + two serial Resets
                    begin ld_par = 1'b1; v_par = DP + 24 + T_RESET; end   // tRESET counted from the END of the 2 serial resets
                    n_mst = M_PREA; issued = 1'b1;
                    n_bopen = 4'b0000;
                end
                M_PREA: begin
                    n_nx_pv = 1'b1; n_nx_p = pk_pre(4'b1111); issued = 1'b1;
                    for (i = 0; i < 4; i = i + 1) begin ld_act[i] = 1'b1; v_act[i*8 +: 8] = DP + T_RP; end
                    n_mst = M_MRS;
                end
                M_MRS: if (all_act_ok) begin
                    n_nx_pv = 1'b1; n_nx_p = PK_MRS; issued = 1'b1;
                    begin ld_par = 1'b1; v_par = DP + 1 + T_MOD; end n_mst = M_ZQI;
                end
                M_ZQI: begin
                    n_nx_pv = 1'b1; n_nx_p = pk_zq(2'b00); issued = 1'b1;
                    begin ld_par = 1'b1; v_par = DP + 1 + T_ZQINIT; end n_mst = M_RUN;
                end
                M_RUN: begin
                    if (maint) begin
                        // close every open bank first, then issue the maintenance command
                        if (any_open) begin
                            if (all_pre_ok) begin
                                n_nx_pv = 1'b1; n_nx_p = pk_pre(omask); issued = 1'b1;
                                for (i = 0; i < 4; i = i + 1)
                                    if (omask[i]) begin ld_act[i] = 1'b1; v_act[i*8 +: 8] = DP + 1 + T_RP; end
                                n_bopen = 4'b0000;
                            end
                        end else if (all_act_ok) begin
                            if (ref_due) begin
                                n_nx_pv = 1'b1; issued = 1'b1;
                                n_nx_p = pk_ref(REF_ALL_BANKS ? 4'b1111 : (4'b0001 << ref_rr), REFOP);
                                n_ref_rr = ref_rr + 2'd1;
                                n_ref_due = ref_req;         // a new request in this cycle stays pending
                                n_mst = M_REFW; n_mtim = DP + T_RFQSD + 16;
                                n_cs_hold = mx8(n_cs_hold, DP + 1 + T_CSH);
                            end else if (zq_due) begin
                                n_nx_pv = 1'b1; n_nx_p = pk_zq(2'b10); issued = 1'b1;
                                n_zq_due = zq_req;
                                begin ld_par = 1'b1; v_par = DP + 1 + T_ZQCS; end
                            end else if (utr_due) begin
                                // UTR read: UTR(EN=1) -> RD BC=0 -> UTR(EN=0)
                                if (utr_step == 2'd0) begin
                                    n_nx_pv = 1'b1; n_nx_p = pk_utr(1'b1, utr_opq); issued = 1'b1;
                                    begin ld_par = 1'b1; v_par = DP + 1 + T_MOD; end n_utr_step = 2'd1;
                                end else if (utr_step == 2'd1) begin
                                    if (rd_credit != 0) begin
                                        n_nx_pv = 1'b1; n_nx_p = pk_rdwr(1'b0, 2'b00, 6'd0, 6'd0); issued = 1'b1;
                                        n_w_x = mkdesc(1'b1, 1'b0, 1'b1, 1'b0, 1'b1, 1'b1, {WB_AW{1'b0}}, 32'd0, 32'd0);
                                        rsv = 7'd1;
                                        // natural one-word burst
                                        n_st_act = 1'b1; n_st_wr = 1'b0; n_st_ser = 1'b0; n_st_nat = 1'b1;
                                        n_st_rem = 7'd0; n_st_k = 7'd1; n_st_ba = 2'b00; n_st_tog = 2'd0;
                                        n_utr_step = 2'd2;
                                    end
                                end else begin
                                    n_nx_pv = 1'b1; n_nx_p = pk_utr(1'b0, utr_opq); issued = 1'b1;
                                    begin ld_par = 1'b1; v_par = DP + 1 + T_MOD; end n_utr_step = 2'd0; n_utr_due = 1'b0;
                                end
                            end else if (dpd_req && !s0r_v) begin
                                n_nx_pv = 1'b1; n_nx_p = PK_DPD; issued = 1'b1;
                                n_mst = M_DPD; n_mtim = DP + T_DPD;
                            end else if (pd_req && !s0r_v) begin
                                n_nx_pv = 1'b1; n_nx_p = PK_PD; issued = 1'b1;
                                n_mst = M_PD; n_mtim = DP + 1 + T_CKE;
                            end
                        end
                    end else if (s0r_v) begin
                        b = s0_ba;
                        rowhit0 = q_rh0;
                        if (q_bo0 && !rowhit0) begin
                            if (f_pre[b]) begin
                                n_nx_pv = 1'b1; n_nx_p = pk_pre(4'b0001 << b); issued = 1'b1;
                                begin ld_act[b] = 1'b1; v_act[b*8 +: 8] = DP + 1 + T_RP; end
                                n_bopen[b] = 1'b0;
                            end
                        end else if (!q_bo0) begin
                            if (f_act[b] && f_rrd) begin
                                n_nx_pv = 1'b1; n_nx_p = pk_act(b, s0_row); issued = 1'b1;
                                n_bopen[b] = 1'b1; n_brow[b*12 +: 12] = s0_row;
                                begin ld_cas[b] = 1'b1; v_cas[b*8 +: 8] = DP + 1 + T_RCD; end
                                begin ld_act[b] = 1'b1; v_act[b*8 +: 8] = DP + 1 + T_RC; end
                                begin ld_pre[b] = 1'b1; v_pre[b*8 +: 8] = DP + 1 + T_RAS; end
                                begin ld_ras[b] = 1'b1; v_ras[b*8 +: 8] = DP + 1 + T_RAS; end
                                begin ld_rrd = 1'b1; v_rrd = DP + 1 + T_RRD; end
                            end
                        end else if (f_cas[b] && (s0_wr || q_cred0)) begin
                            // start a burst
                            stream_mode = (STREAM_EN != 0) && (s0_nm1 != 6'd63) && (!s0_wr || s0_lf);
                            n_nx_pv = 1'b1; issued = 1'b1;
                            n_nx_p = pk_rdwr(s0_wr, b, s0_col, stream_mode ? 6'd63 : s0_nm1);
                            n_w_x  = mkdesc(1'b1, s0_wr, 1'b1, 1'b0, s0_cl & (s0_nm1 == 0), 1'b0,
                                            s0_wp, s0_m0, stream_mode ? 32'd0 : s0_m1);
                            if (!s0_wr) rsv = s0_n;
                            n_st_act = 1'b1; n_st_wr = s0_wr; n_st_ser = 1'b0; n_st_nat = ~stream_mode;
                            n_st_rem = s0_n - 7'd1; n_st_k = 7'd1; n_st_ba = b; n_st_wp = s0_wp + 1'b1;
                            n_st_cl = s0_cl; n_st_tog = 2'd0;
                            s_pop = 1'b1;
                            begin ld_pre[b] = 1'b1; v_pre[b*8 +: 8] = DP + RL + 8 + (s0_wr ? T_WR : 0); end
                        end
                        // lookahead on the following segment if nothing was issued for s0
                        if (!issued && LOOKAHEAD_EN != 0 && s1r_v && (s1_ba != b)) begin
                            if (q_bo1 && !q_rh1) begin
                                if (f_pre[s1_ba]) begin
                                    n_nx_pv = 1'b1; n_nx_p = pk_pre(4'b0001 << s1_ba); issued = 1'b1;
                                    begin ld_act[s1_ba] = 1'b1; v_act[s1_ba*8 +: 8] = DP + 1 + T_RP; end
                                    n_bopen[s1_ba] = 1'b0;
                                end
                            end else if (!q_bo1) begin
                                if (f_act[s1_ba] && f_rrd) begin
                                    n_nx_pv = 1'b1; n_nx_p = pk_act(s1_ba, s1_row); issued = 1'b1;
                                    n_bopen[s1_ba] = 1'b1; n_brow[s1_ba*12 +: 12] = s1_row;
                                    begin ld_cas[s1_ba] = 1'b1; v_cas[s1_ba*8 +: 8] = DP + 1 + T_RCD; end
                                    begin ld_act[s1_ba] = 1'b1; v_act[s1_ba*8 +: 8] = DP + 1 + T_RC; end
                                    begin ld_pre[s1_ba] = 1'b1; v_pre[s1_ba*8 +: 8] = DP + 1 + T_RAS; end
                                    begin ld_ras[s1_ba] = 1'b1; v_ras[s1_ba*8 +: 8] = DP + 1 + T_RAS; end
                                    begin ld_rrd = 1'b1; v_rrd = DP + 1 + T_RRD; end
                                end
                            end
                        end
                    end
                end
                default: ;
            endcase
            if (issued) begin
                n_cs_hold = mx8(n_cs_hold, DP + 1 + T_CSH);
                if (!ld_par || v_par < DP + 8) begin ld_par = 1'b1; v_par = DP + 8; end   // never two packets in one slot
            end
        end

        // ---------------- serial decision (phase 4) ----------------
        if (ph == PH_SER && st_act) begin
            n_st_k = st_k + 7'd1;
            n_nx_s = SP_NOP;
            n_w_x1 = {DW{1'b0}};
            // word ds = x+1 starts at DS + 8 + RL from now; the previous word (ds=x) ends at DS+RL+8
            rel_end = DS + RL + 8;
            lookahead_ser;
            if (st_tog != 0) begin
                if (st_tog > 2'd1) begin
                    n_st_tog = st_tog - 2'd1;               // bubble NOP
                end else begin
                    // first RD/WR in the new direction (checked when the toggle was issued)
                    b = s0_ba;
                    n_nx_s = sp_rdwr(~st_wr, b, s0_col);
                    n_w_x1 = mkdesc(1'b1, st_wr, st_wr, 1'b0, s0_cl & (s0_nm1 == 0), 1'b0, s0_wp, s0_m0, 32'd0);
                    n_st_rem = s0_n - 7'd1; n_st_ba = b; n_st_wp = s0_wp + 1'b1; n_st_cl = s0_cl;
                    n_st_tog = 2'd0; s_pop = 1'b1;
                    begin ld_pre[b] = 1'b1; v_pre[b*8 +: 8] = DS + 8 + RL + 8 + (st_wr ? T_WR : 0); end
                end
            end else if (st_rem != 0) begin
                // sequential continuation word, slot is free for a pipelined ACT/PRE
                n_w_x1 = mkdesc(1'b1, st_wr, 1'b0, 1'b0, st_cl & (st_rem == 7'd1), 1'b0, st_wp, 32'd0, 32'd0);
                n_st_wp = st_wp + 1'b1; n_st_rem = st_rem - 7'd1;
                begin ld_pre[st_ba] = 1'b1; v_pre[st_ba*8 +: 8] = DS + 8 + RL + 8 + (st_wr ? T_WR : 0); end
                if (la_v) n_nx_s = la_s;
            end else if (st_nat) begin
                // burst ends by Burst Count; this slot is outside the burst
                n_st_act = 1'b0;
                ld_par = 1'b1; v_par = DS + RL + 8 + (st_wr ? TBESL_W : TBESL_R) + 2;
            end else begin
                b = s0_ba;
                rowhit0  = s0r_v && q_rh0;
                s0_ready = rowhit0 && f_cas[b];
                can_same = s0r_v && !maint && (s0_wr == st_wr) && s0_ready && (st_ser || st_k < 7'd64) &&
                           (s0_wr ? (s0_ff & s0_lf) : q_cred0);
                can_tog  = (TOGGLE_EN != 0) && s0r_v && !maint && (s0_wr != st_wr) && st_ser && s0_ready &&
                           (s0_wr ? s0_lf : q_cred0);
                can_dmy  = (DUMMY_RD_EN != 0) && !st_wr && s0r_v && !maint && !s0_wr && (b != st_ba) &&
                           (st_ser || st_k < 7'd63) && q_cred0 &&
                           (la_v || (rowhit0 && !s0_ready));
                if (can_same) begin
                    n_nx_s = sp_rdwr(~st_wr, b, s0_col);
                    n_w_x1 = mkdesc(1'b1, st_wr, 1'b0, 1'b0, s0_cl & (s0_nm1 == 0), 1'b0, s0_wp, 32'd0, 32'd0);
                    if (!s0_wr) rsv = s0_n;
                    n_st_ser = 1'b1; n_st_rem = s0_n - 7'd1; n_st_ba = b; n_st_wp = s0_wp + 1'b1; n_st_cl = s0_cl;
                    s_pop = 1'b1;
                    begin ld_pre[b] = 1'b1; v_pre[b*8 +: 8] = DS + 8 + RL + 8 + (st_wr ? T_WR : 0); end
                end else if (can_tog) begin
                    n_nx_s = SP_TOG;
                    n_st_wr = ~st_wr;
                    n_st_tog = NBUB + 1;
                    if (!s0_wr) rsv = s0_n;    // reserve now, word issued after the bubbles
                end else if (can_dmy) begin
                    // discarded read word keeps the stream alive while s0's bank gets ready
                    n_w_x1 = mkdesc(1'b1, 1'b0, 1'b0, 1'b1, 1'b0, 1'b0, {WB_AW{1'b0}}, 32'd0, 32'd0);
                    begin ld_pre[st_ba] = 1'b1; v_pre[st_ba*8 +: 8] = DS + 8 + RL + 8; end
                    if (la_v) n_nx_s = la_s;
                end else begin
                    // end the stream: BST, or BST+PRE when s0 needs another row in the current bank
                    n_st_act = 1'b0;
                    if (s0r_v && !maint && (b == st_ba) && q_bo0 && !rowhit0 && f_ras[st_ba]) begin
                        n_nx_s = sp_pre(4'b0001 << st_ba, 1'b1);
                        n_bopen[st_ba] = 1'b0;
                        begin ld_act[st_ba] = 1'b1; v_act[st_ba*8 +: 8] = rel_end + T_WR + T_RP; end
                    end else begin
                        n_nx_s = SP_BST;
                    end
                    ld_par = 1'b1; v_par = DS + RL + 8 + (st_wr ? TBESL_W : TBESL_R) + 2;
                end
            end
            // pipelined ACT/PRE bookkeeping (only if the lookahead packet was actually used)
            if (la_v && (n_nx_s == la_s)) begin
                if (la_s[1:0] == 2'b01) begin
                    n_bopen[s0_ba] = 1'b1; n_brow[s0_ba*12 +: 12] = s0_row;
                    begin ld_cas[s0_ba] = 1'b1; v_cas[s0_ba*8 +: 8] = DS + 8 + T_RCD; end
                    begin ld_act[s0_ba] = 1'b1; v_act[s0_ba*8 +: 8] = DS + 8 + T_RC; end
                    begin ld_pre[s0_ba] = 1'b1; v_pre[s0_ba*8 +: 8] = DS + 8 + T_RAS; end
                    begin ld_ras[s0_ba] = 1'b1; v_ras[s0_ba*8 +: 8] = DS + 8 + T_RAS; end
                    begin ld_rrd = 1'b1; v_rrd = DS + 8 + T_RRD; end
                end else begin
                    n_bopen[s0_ba] = 1'b0;
                    begin ld_act[s0_ba] = 1'b1; v_act[s0_ba*8 +: 8] = DS + 8 + T_RP; end
                end
            end
        end

        // (counter load requests ld_*/v_* are registered and applied in the next cycle)

        // ---------------- periodic timers ----------------
        if (REF_EN != 0 && init_done && ref_tim == 0) n_ref_due = 1'b1;
        if (ZQCS_INT_CYC != 0 && init_done && zq_tim == 0) n_zq_due = 1'b1;
    end

    // ------------------------------------------------------------------------------------------
    // data path: slot delay line, write data / masks / DQS, read gate, CS#
    // ------------------------------------------------------------------------------------------
    wire [2:0]  oph = ph + 3'd1;                       // phase of the output cycle
    wire [2:0]  eb  = ph + 3'd1 - RL[2:0];             // beat index of the output cycle
    wire [4:0]  ib  = (RL - 1 + {2'b0, eb}) >> 3;      // dl index of the word owning this beat
    /* verilator lint_off UNUSEDSIGNAL */
    wire [DW-1:0] dsel_b = (ib == 5'd0) ? dl0 : (ib == 5'd1) ? dl1 : dl2;
    /* verilator lint_on UNUSEDSIGNAL */
    wire [DW-1:0] dsel_m = (ib == 5'd1) ? dl0 : (ib == 5'd2) ? dl1 : {DW{1'b0}};   // next word
    wire        wr_beat = `D_V(dsel_b) & `D_WR(dsel_b);
    assign      wb_ra   = `D_WP(dsel_m);
    wire [31:0] dm_m0   = `D_M0(dsel_m);
    wire [31:0] dm_m1   = `D_M1(dsel_m);
    wire        mfirst  = `D_V(dsel_m) & `D_WR(dsel_m) & `D_FIRST(dsel_m);
    wire        wpre    = mfirst & (eb == 3'd5);
    wire        wm0     = mfirst & (eb == 3'd6);
    wire        wm1     = mfirst & (eb == 3'd7);
    wire        rd_open = `D_V(dsel_m) & ~`D_WR(dsel_m) & (eb == 3'd7);
    wire        par_tog = nx_pv & ((oph == 3'd7) | (oph == 3'd0));
    wire        stb_pre = nx_pv & ((oph == 3'd6) | (oph == 3'd7));
    // read-expect queue (one entry per read word: {utr, clast, discard})
    wire        rx_push = rd_open;
    wire [2:0]  rx_din  = {`D_UTR(dsel_m), `D_CLAST(dsel_m), `D_DISC(dsel_m)};
    wire [2:0]  rx_dout;
    wire        rx_empty, rx_full;
    reg         rx_pop;

    // CS# request
    wire        par_work = (mst == M_RESET) | (mst == M_PREA) | (mst == M_MRS) | (mst == M_ZQI) |
                           ((mst == M_RUN) & (s0r_v | ref_due | zq_due | utr_due | pd_req | dpd_req));
    // A write word descriptor in flight (w_x1/w_x) must also hold CS# low: without it, a W->R toggle decided
    // while a one-word write is pending drops st_wr one slot before wr_cs starts -> 1-cycle CS# glitch and a
    // tCSS violation before the write mask at CL=3 (found by the third-party model cross-check).
    wire        cs_low_req = (cs_hold != 0) | (wr_cs != 0) | (st_act & st_wr) |
                             (`D_V(w_x) & `D_WR(w_x)) | (`D_V(w_x1) & `D_WR(w_x1)) |
                             (~st_act & par_work & (c_par <= T_CSS + 16));
    wire        cs_force_hi = (mst == M_PWRUP) | (((mst == M_REFW) | (mst == M_REFB) | (mst == M_REFX)) & (cs_hold == 0)) |
                              (mst == M_PDX) | (mst == M_DPDX);
    wire        cs_force_lo = (mst == M_PD) | (mst == M_DPD);
    wire        n_cs_n = cs_force_hi ? 1'b1 : cs_force_lo ? 1'b0 : ~cs_low_req;

    // ------------------------------------------------------------------------------------------
    // read return: assemble 8 beats -> WORD, drop discarded words, push to host buffer
    // ------------------------------------------------------------------------------------------
    rpc_sync_fifo #(.W(3), .AW(4)) u_rx (
        .clk(clk), .rst_n(rst_n), .push(rx_push), .din(rx_din), .full(rx_full),
        .pop(rx_pop), .dout(rx_dout), .empty(rx_empty), .count());

    reg  [2:0]   rb_cnt;
    reg  [223:0] rb_sh;
    wire         rb_take  = p_rd_valid;            // credits guarantee space in the host buffer
    assign       p_rd_pop = rb_take;
    wire         rb_done  = rb_take & (rb_cnt == 3'd7);
    wire [255:0] rb_word  = {p_rd_beat, rb_sh};
    wire         rbuf_push = rb_done & ~rx_empty & ~rx_dout[0];
    wire         rbuf_full, rbuf_empty;
    always @* rx_pop = rb_done & ~rx_empty;

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            rb_cnt <= 0; rb_sh <= 0;
        end else if (rb_take) begin
            rb_cnt <= rb_cnt + 3'd1;
            rb_sh  <= {p_rd_beat, rb_sh[223:32]};
        end
    end

    rpc_sync_fifo #(.W(258), .AW(RB_AW)) u_rbuf (
        .clk(clk), .rst_n(rst_n), .push(rbuf_push), .din({rx_dout[2], rx_dout[1], rb_word}),
        .full(rbuf_full), .pop(rd_ready), .dout({rd_utr, rd_last, rd_data}), .empty(rbuf_empty),
        .count());
    assign rd_valid = ~rbuf_empty;



    // ------------------------------------------------------------------------------------------
    // decision-input precompute (registered one cycle before each decision phase)
    // ------------------------------------------------------------------------------------------
    wire [7:0] pc_thr = (ph == (PH_PAR - 3'd1)) ? (DP + 1) : (DS + 1);
    integer pi;
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            s0r <= 0; s1r <= 0; s0r_v <= 1'b0; s1r_v <= 1'b0;
            f_act <= 0; f_cas <= 0; f_pre <= 0; f_ras <= 0;
            f_rrd <= 1'b0; f_par <= 1'b0; f_all_act <= 1'b0; f_all_pre <= 1'b0;
            q_bo0 <= 1'b0; q_rh0 <= 1'b0; q_bo1 <= 1'b0; q_rh1 <= 1'b0; q_cred0 <= 1'b0;
        end else begin
            s0r <= s0; s1r <= s1; s0r_v <= s0_v & ~s_pop; s1r_v <= s1_v & ~s_pop;
            for (pi = 0; pi < 4; pi = pi + 1) begin
                f_act[pi] <= (c_act[pi*8 +: 8] <= pc_thr);
                f_cas[pi] <= (c_cas[pi*8 +: 8] <= pc_thr);
                f_pre[pi] <= (c_pre[pi*8 +: 8] <= pc_thr);
                f_ras[pi] <= (c_ras[pi*8 +: 8] <= pc_thr);
            end
            f_all_act <= (c_act[7:0] <= pc_thr) && (c_act[15:8] <= pc_thr) &&
                         (c_act[23:16] <= pc_thr) && (c_act[31:24] <= pc_thr);
            f_all_pre <= (!bopen[0] || c_pre[7:0]   <= pc_thr) && (!bopen[1] || c_pre[15:8]  <= pc_thr) &&
                         (!bopen[2] || c_pre[23:16] <= pc_thr) && (!bopen[3] || c_pre[31:24] <= pc_thr);
            f_rrd <= (c_rrd <= pc_thr);
            f_par <= (c_par <= {8'd0, pc_thr});
            q_bo0 <= bopen[l0_ba];
            q_rh0 <= bopen[l0_ba] && (brow[l0_ba*12 +: 12] == l0_row);
            q_bo1 <= bopen[l1_ba];
            q_rh1 <= bopen[l1_ba] && (brow[l1_ba*12 +: 12] == l1_row);
            q_cred0 <= (rd_credit >= l0_n);
        end
    end

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            mst <= M_PWRUP; mtim <= T_PWRUP; ph <= 3'd0;
            bopen <= 4'b0; brow <= 48'd0;
            c_act <= 0; c_cas <= 0; c_pre <= 0; c_ras <= 0;
            ldq_act <= 0; ldq_cas <= 0; ldq_pre <= 0; ldq_ras <= 0; ldq_rrd <= 0; ldq_par <= 0;
            vq_act <= 0; vq_cas <= 0; vq_pre <= 0; vq_ras <= 0; vq_rrd <= 0; vq_par <= 0; c_rrd <= 0; c_par <= 0;
            st_act <= 0; st_wr <= 0; st_ser <= 0; st_nat <= 0; st_cl <= 0;
            st_rem <= 0; st_k <= 0; st_ba <= 0; st_wp <= 0; st_tog <= 0;
            nx_pv <= 0; nx_p <= 0; nx_s <= SP_NOP; cur_s <= SP_NOP;
            rst_slots <= 0;
            w_x <= 0; w_x1 <= 0; dl0 <= 0; dl1 <= 0; dl2 <= 0;
            dqs_post <= 0; gate_cnt <= 0; wcur <= 0;
            cs_hold <= 0; cs_age <= 0; wr_cs <= 0;
            rd_out <= 0;
            ref_tim <= T_REFINT; zq_tim <= ZQCS_INT_CYC;
            ref_due <= 0; zq_due <= 0; utr_due <= 0; utr_step <= 0; utr_opq <= 0; ref_rr <= 0;
            err_flags <= 0; dqs_s1 <= 0; ref_fb <= 0;
            p_cs_n <= 1'b1; p_stb_r <= 1'b1; p_stb_f <= 1'b1;
            p_db_oe <= 1'b0; p_db_r <= 0; p_db_f <= 0;
            p_dqs_oe <= 1'b0; p_dqs_r <= 1'b0; p_dqs_f <= 1'b0; p_rd_gate <= 1'b0;
            wb_release <= 1'b0;
        end else begin
            ph <= ph + 3'd1;
            mst <= n_mst; mtim <= n_mtim;
            bopen <= n_bopen; brow <= n_brow;
            ldq_act <= ld_act; ldq_cas <= ld_cas; ldq_pre <= ld_pre; ldq_ras <= ld_ras; ldq_rrd <= ld_rrd; ldq_par <= ld_par;
            for (pi = 0; pi < 4; pi = pi + 1) begin
                vq_act[pi*8 +: 8] <= v_act[pi*8 +: 8] - 8'd1; vq_cas[pi*8 +: 8] <= v_cas[pi*8 +: 8] - 8'd1;
                vq_pre[pi*8 +: 8] <= v_pre[pi*8 +: 8] - 8'd1; vq_ras[pi*8 +: 8] <= v_ras[pi*8 +: 8] - 8'd1;
            end
            vq_rrd <= v_rrd - 8'd1; vq_par <= v_par - 16'd1;
            c_act <= n_c_act; c_cas <= n_c_cas; c_pre <= n_c_pre; c_ras <= n_c_ras; c_rrd <= n_c_rrd; c_par <= n_c_par;
            st_act <= n_st_act; st_wr <= n_st_wr; st_ser <= n_st_ser; st_nat <= n_st_nat; st_cl <= n_st_cl;
            st_rem <= n_st_rem; st_k <= n_st_k; st_ba <= n_st_ba; st_wp <= n_st_wp; st_tog <= n_st_tog;
            nx_pv <= n_nx_pv; nx_p <= n_nx_p; nx_s <= n_nx_s; rst_slots <= n_rst_slots;
            w_x <= n_w_x; w_x1 <= n_w_x1;
            ref_due <= n_ref_due; zq_due <= n_zq_due; utr_due <= n_utr_due;
            utr_step <= n_utr_step; ref_rr <= n_ref_rr; ref_fb <= n_ref_fb;
            if (utr_req && !utr_due) utr_opq <= utr_op;
            err_flags <= n_err | {3'b000, (rbuf_push & rbuf_full), (rb_done & rx_empty), (rx_push & rx_full), 2'b00};
            dqs_s1 <= p_dqs_level;
            cs_hold <= n_cs_hold;
            ref_tim <= (ref_tim == 0) ? T_REFINT : ref_tim - 1;
            zq_tim  <= (zq_tim == 0) ? ZQCS_INT_CYC : zq_tim - 1;
            rd_out  <= rd_out + rsv - {{RB_AW{1'b0}}, (rd_valid & rd_ready)};

            // slot boundary: next -> current, push the data word of the starting slot
            if (ph == 3'd7) begin
                cur_s <= nx_s;
                dl0 <= w_x; dl1 <= dl0; dl2 <= dl1;
            end

            // ---- outputs for the next cycle ----
            // STB
            if (stb_pre) begin
                p_stb_r <= 1'b0; p_stb_f <= 1'b0;
            end else if (oph == 3'd0) begin
                p_stb_r <= nx_s[0]; p_stb_f <= nx_s[1];
            end else begin
                p_stb_r <= cur_s[{oph, 1'b0}]; p_stb_f <= cur_s[{oph, 1'b1}];
            end
            // DB
            wb_release <= 1'b0;
            if (par_tog && oph == 3'd0) begin
                p_db_oe <= 1'b1; p_db_r <= nx_p[15:0]; p_db_f <= nx_p[31:16];
            end else if (wm0) begin
                p_db_oe <= 1'b1; p_db_r <= dm_m0[15:0]; p_db_f <= dm_m0[31:16];
            end else if (wm1) begin
                p_db_oe <= 1'b1; p_db_r <= dm_m1[15:0]; p_db_f <= dm_m1[31:16];
            end else if (wr_beat) begin
                p_db_oe <= 1'b1;
                if (eb == 3'd0) begin
                    wcur <= wb_rq;
                    p_db_r <= wb_rq[15:0]; p_db_f <= wb_rq[31:16];
                end else begin
                    p_db_r <= wcur[{eb, 5'd0} +: 16]; p_db_f <= wcur[{eb, 5'd16} +: 16];
                end
                if (eb == 3'd7) wb_release <= 1'b1;
            end else begin
                p_db_oe <= 1'b0;
            end
            // DQS
            if (par_tog | wpre | wm0 | wm1 | wr_beat) begin
                p_dqs_oe <= 1'b1; p_dqs_r <= 1'b1; p_dqs_f <= 1'b0; dqs_post <= init_done ? POST : 3'd5;
            end else if (dqs_post != 0) begin
                p_dqs_oe <= 1'b1; p_dqs_r <= 1'b0; p_dqs_f <= 1'b0; dqs_post <= dqs_post - 3'd1;
            end else begin
                p_dqs_oe <= 1'b0; p_dqs_r <= 1'b0; p_dqs_f <= 1'b0;
            end
            // read gate
            if (rd_open) gate_cnt <= 6'd9 + GX;
            else if (gate_cnt != 0) gate_cnt <= gate_cnt - 6'd1;
            p_rd_gate <= rd_open | (gate_cnt > 6'd1);
            // CS#
            p_cs_n <= n_cs_n;
            cs_age <= n_cs_n ? 8'd0 : ((cs_age == 8'hFF) ? cs_age : cs_age + 8'd1);
            // write CS# window: from a write word's push until its data end + tCSH
            if (ph == 3'd7 && `D_V(w_x) && `D_WR(w_x)) wr_cs <= RL + 8 + T_CSH + 2;
            else if (wr_cs != 0) wr_cs <= wr_cs - 8'd1;
        end
    end

    `undef D_V
    `undef D_WR
    `undef D_FIRST
    `undef D_DISC
    `undef D_CLAST
    `undef D_UTR
    `undef D_WP
    `undef D_M0
    `undef D_M1
endmodule
