// rpc_dram_model.sv -- behavioural, pin-level model of the Etron EM6GA16L RPC DRAM (x16, 256Mb)
// written from the datasheet (Rev 1.4) for verifying the controller.  NOT synthesizable.
//
// The model samples STB / CS# / DB on CLK edges (DB and STB are centre-aligned to CLK, so CLK
// edges are the centre of their eyes) and checks that DQS strobes every received DB half-cycle.
// Read data are driven tDQSCK after CLK with a DDR3-style preamble/postamble.
// It checks the protocol rules and timings listed in docs/SPEC_NOTES.md and counts violations in
// `errors`.
`timescale 1ns/1ps
module rpc_dram_model #(
    parameter integer TCK_PS          = 2500,
    parameter integer TDQSCK_PS       = 3000,     // read output access time (2500..7000)
    parameter integer REF_ROWS_SIM    = 16,       // rows refreshed per bank (scaled down for simulation)
    parameter integer TREFI_SIM_PS    = 100000,   // per-row refresh time, REFOP=00 (Fast, tREFI 100 ns)
    parameter integer TREFI_LP_SIM_PS = 3200000,  // per-row refresh time, REFOP=01 (Low power, tREFI 3.2 us)
    parameter integer TRESET_PS       = 5000000,
    parameter integer TZQINIT_PS      = 2000000,
    parameter integer VERBOSE         = 0,
    parameter integer TDPD_PS         = 500000000,
    parameter integer TINIT_PS        = 200000000,
    parameter real    TPWRUP_NS       = 200000.0, // stable clock before the first command (Sec 4 step 2)
    parameter real    TRET_NS         = 64.0e6    // data retention (64 ms, Tcase <= 85C)
) (
    input  wire        clk_p,
    input  wire        clk_n,
    input  wire        cs_n,
    input  wire        stb,
    inout  wire [15:0] db,
    inout  wire [1:0]  dqs_p,
    inout  wire [1:0]  dqs_n
);
    // ------------------------------------------------------------------------------------------
    // timing parameters (datasheet Table 11-3), converted to cycles (ceil)
    // ------------------------------------------------------------------------------------------
    function automatic integer cyc(input integer ps);
        cyc = (ps + TCK_PS - 1) / TCK_PS;
    endfunction
    localparam integer C_RCD = (13750 + TCK_PS - 1) / TCK_PS;
    localparam integer C_RP  = (13750 + TCK_PS - 1) / TCK_PS;
    localparam integer C_RC  = (48750 + TCK_PS - 1) / TCK_PS;
    localparam integer C_RAS = (35000 + TCK_PS - 1) / TCK_PS;
    localparam integer C_WR  = (15000 + TCK_PS - 1) / TCK_PS;
    localparam integer C_RRD = (7500  + TCK_PS - 1) / TCK_PS;
    localparam integer C_MOD = ((15000 + TCK_PS - 1) / TCK_PS > 12) ? (15000 + TCK_PS - 1) / TCK_PS : 12;
    localparam integer C_MRD = 4;
    localparam integer C_ZQCS= (90000 + TCK_PS - 1) / TCK_PS;
    localparam integer C_ZQCL= (360000 + TCK_PS - 1) / TCK_PS;
    localparam integer C_ZQRS= (50000 + TCK_PS - 1) / TCK_PS;
    localparam integer C_ZQIN= (TZQINIT_PS + TCK_PS - 1) / TCK_PS;
    localparam integer C_RESET = (TRESET_PS + TCK_PS - 1) / TCK_PS;
    localparam real    T_NS  = TCK_PS / 1000.0;
    localparam real    EPS   = 0.001;              // ns (ns-scale timings)
    localparam real    EPSP  = 0.0001;             // ns (ps-scale setup/hold timings; sim precision is 1 ps)

    integer cyc_n = -1;                 // index of the current cycle (incremented on CLK rise)
    integer errors = 0;
    reg vb = 0;
    initial vb = $test$plusargs("mverbose");
    // coverage counters
    integer cv_prd=0, cv_pwr=0, cv_srd=0, cv_swr=0, cv_sact=0, cv_spre=0, cv_bst=0, cv_bstpre=0, cv_tog=0,
            cv_pact=0, cv_ppre=0, cv_ref=0, cv_mrs=0, cv_zq=0, cv_utr=0, cv_pd=0, cv_natend=0, cv_rdw=0, cv_wrw=0,
            cv_mask=0, cv_bubble=0, cv_sref=0, cv_sreset=0, cv_preset=0, cv_loopx=0;
    task report;
        begin
            $display("MODEL COVERAGE: P-RD=%0d P-WR=%0d S-RD=%0d S-WR=%0d S-ACT=%0d S-PRE=%0d BST=%0d BST+PRE=%0d TOG=%0d bubbles=%0d",
                     cv_prd, cv_pwr, cv_srd, cv_swr, cv_sact, cv_spre, cv_bst, cv_bstpre, cv_tog, cv_bubble);
            $display("MODEL COVERAGE: P-ACT=%0d P-PRE=%0d REF=%0d MRS=%0d ZQ=%0d UTR=%0d PD=%0d natural-ends=%0d rd-words=%0d wr-words=%0d partial-masked-words=%0d",
                     cv_pact, cv_ppre, cv_ref, cv_mrs, cv_zq, cv_utr, cv_pd, cv_natend, cv_rdw, cv_wrw, cv_mask);
            $display("MODEL COVERAGE: S-REF=%0d S-RESET=%0d P-RESET=%0d loop-ref-exits=%0d",
                     cv_sref, cv_sreset, cv_preset, cv_loopx);
        end
    endtask
    integer warnings = 0;
    task automatic err(input [8*120-1:0] msg);
        begin
            errors = errors + 1;
            $display("[%0t] RPC-MODEL ERROR (cyc %0d): %0s", $time, cyc_n, msg);
        end
    endtask

    // ------------------------------------------------------------------------------------------
    // memory: 2^20 WORDs of 256 bits, address {row, bank, col} like the controller (any bijection ok)
    // ------------------------------------------------------------------------------------------
    reg [255:0] mem [0:(1<<20)-1];
    function automatic [19:0] maddr(input [1:0] ba, input [11:0] row, input [5:0] col);
        maddr = {row, ba, col};
    endfunction
    integer mi;
    initial for (mi = 0; mi < (1<<20); mi = mi + 1) mem[mi] = {8{32'hDEADBEEF}};
    // data retention: last time each row was activated (-1 = never, no data), last time each bank
    // was refreshed, and per-WORD 'contents lost' flags (cleared when the word is written again)
    realtime row_t [0:16383];
    realtime bank_ref_t [0:3];
    reg      lost [0:(1<<20)-1];
    initial begin
        for (mi = 0; mi < 16384; mi = mi + 1) row_t[mi] = -1.0;
        for (mi = 0; mi < 4; mi = mi + 1) bank_ref_t[mi] = -1.0;
        for (mi = 0; mi < (1<<20); mi = mi + 1) lost[mi] = 0;
    end

    // ------------------------------------------------------------------------------------------
    // sampling
    // ------------------------------------------------------------------------------------------
    localparam integer H = 64;          // history depth (cycles)
    reg        h_stb_r [0:H-1], h_stb_f [0:H-1], h_cs [0:H-1], h_busy [0:H-1];
    reg [15:0] h_db_r [0:H-1], h_db_f [0:H-1];
    reg [1:0]  h_dqs_r [0:H-1], h_dqs_f [0:H-1];   // DQS level at 1/4 of each half (2 lanes)
    reg [1:0]  h_drv_r [0:H-1], h_drv_f [0:H-1];   // DQS lane actively driven (Low-Z) at that point
    reg [1:0]  h_drv_e [0:H-1];                    // ... and 2 ps before the end of the cycle
    realtime   t_cs_fall = 0, t_cs_rise = 0, t_cs_reg = 0;
    realtime   t_last_pkt = -1.0e9;     // last (falling-edge) beat of the latest request packet

    always @(negedge cs_n) t_cs_fall = $realtime;
    always @(posedge cs_n) begin
        t_cs_rise = $realtime;
        // tCSH: >= 5 ns from the packet's last (falling) beat (Fig 12-1, Fig 2-3)
        if ($realtime - t_last_pkt < 5.0 - EPS && t_last_pkt > 0) err("tCSH: CS# rose < 5ns after request packet");
    end

    // ------------------------------------------------------------------------------------------
    // device state
    // ------------------------------------------------------------------------------------------
    reg [3:0]  bk_open = 0;
    reg [11:0] bk_row [0:3];
    integer    t_act [0:3], t_pre [0:3], t_wrend [0:3], t_rdend [0:3];
    integer    t_act_any = -100000;
    integer    i;
    initial for (i = 0; i < 4; i = i + 1) begin
        t_act[i] = -100000; t_pre[i] = -100000; t_wrend[i] = -100000; t_rdend[i] = -100000; bk_row[i] = 0;
    end
    // mode register
    integer    mr_cl = 8, mr_nwr = 8, rl = 9;
    reg [3:0]  mr_zout = 0;
    reg [2:0]  mr_odt = 0;
    reg        mr_csrfx = 0;
    reg        mr_valid = 0, reset_done = 0, prea_done = 0, zq_done = 0, reset_ever = 0;
    reg        pu_reset_req = 1;        // next RESET must be the power-up form (power-up, DPD exit)
    reg        utr_en = 0; reg [1:0] utr_op = 0;
    // global timers (cycle numbers)
    integer    next_cmd_ok = 0;         // earliest cycle for next request packet (tZQ/tRESET/UTR tMOD)
    integer    mod_until = 0;           // earliest non-MRS packet after MRS (tMOD)
    integer    last_mrs_c = -1000;      // tMRD
    integer    zq_until = -1;           // last cycle of a ZQ calibration window
    integer    bstpre_v2_c = -1000;     // write BST+PRE: other than ACT/RD/WR/PRE only from here (Fig 12-12)
    integer    last_pkt_c = -1000;      // cycle of previous request packet
    reg        last_pkt_active = 0;     // DRAM was in Activate state at the previous packet
    integer    data_end_c = -1000;      // cycle after the last data cycle of the last burst
    reg        data_end_wr = 0;
    integer    wpst_pkt = -1;           // request packet whose write postamble is being checked
    reg        o_db_oe = 0, o_dqs_oe = 0;   // model output enables (read data)
    reg        ref_oe = 0, ref_lvl = 0;     // refresh BUSY drive: DQS and DQS# both at ref_lvl
    reg        ref_cs_busy = 0;             // refresh: CS# must stay high (REF packet .. DQS high->low)
    reg        ref_dqs_hi = 0;              // refresh: BUSY shown on DQS/DQS# (high)
    // power modes
    reg        in_pd = 0, in_dpd = 0, ref_busy = 0, ref_pend = 0;
    realtime   dpd_exit_t = -1.0e12;
    realtime   t_pd_entry = 0, t_lp_exit = -1.0e9;
    reg        f_pdstb = 0;

    // start / packet detection
    integer    start_c = -1;            // cycle in which STB was first sampled low
    integer    ign_until = -1;          // a start ignored during BUSY: skip its packet
    reg        reset_ser = 0; integer reset_ser_end = 0;

    // ------------------------------------------------------------------------------------------
    // burst state
    // ------------------------------------------------------------------------------------------
    reg        bu_on = 0;               // data machinery active
    reg        ser_on = 0;              // serial packets are being decoded
    integer    bu_T = 0;                // packet cycle
    reg        bu_dir = 0;              // 1 = write
    integer    bu_bc = 0;
    reg        bu_ser = 0;              // address streaming mode entered
    integer    bu_k = 1;                // next slot to decode
    integer    bu_last_k = -1;          // last data word index (known once ended), -1 = open
    integer    tog_wait = 0;            // >0 : waiting for RD/WR after toggle (slots since)
    reg [1:0]  cur_ba = 0; reg [5:0] cur_col = 0;
    reg [31:0] m_first = 0, m_last = 0;
    // plan per data slot (circular, 16 entries)
    reg        pl_v [0:15], pl_wr [0:15], pl_first [0:15];
    reg [1:0]  pl_ba [0:15]; reg [5:0] pl_col [0:15];
    reg [255:0] wword;                   // write word being assembled
    reg        wpend = 0;                // a completed write word waiting for commit
    reg [255:0] wpend_data; reg [19:0] wpend_addr; reg wpend_first = 0; integer wpend_k = 0;

    function automatic integer ser_end_c(input integer k);   // last cycle of slot k (k>=1)
        ser_end_c = bu_T + 8*k - 1;
    endfunction
    function automatic integer wstart(input integer k);
        wstart = bu_T + rl + 8*k;
    endfunction

    // ------------------------------------------------------------------------------------------
    // clock: free-running check, stop/restart only in PD/DPD/refresh (tCKSPE/tCKSPX), CLK# polarity
    // ------------------------------------------------------------------------------------------
    realtime   t_clk_first = -1.0, t_clk_prev = -1.0, t_ck_rise = -1.0e9, t_ck_edge = -1.0e9;
    real       tck_meas = 0.0;
    integer    lp_entry_c = -1000;      // cycle of PD/DPD entry or refresh BUSY start
    realtime   t_restart = -1.0e9;      // first CK rise after a clock stop
    reg        lp_gap = 0;              // the clock was stopped during the current low-power period
    reg        lp_prev = 0;             // low-power state (PD/DPD/refresh) at the previous CK rise
    reg        f_ckper = 0, f_clkn = 0, f_pu = 0;
    integer    n_dqsn = 0;
    function automatic real tck_now;
        tck_now = (tck_meas > 0.0) ? tck_meas : T_NS;
    endfunction
    task automatic clock_edge;
        real per;
        begin
            if (t_clk_first < 0) t_clk_first = $realtime;
            else begin
                per = $realtime - t_clk_prev;
                if (per > 1.5 * T_NS) begin
                    // the clock was stopped (or stretched): only legal inside PD / DPD / refresh, judged
                    // by the state when it stopped (it may restart after refresh exit, Fig 5-4)
                    t_restart = $realtime;
                    if (!(lp_prev || in_pd || in_dpd || ref_busy)) err("CLK stopped/stretched outside PD/DPD/refresh (CK must be free-running)");
                    else begin
                        lp_gap = 1;
                        if (cyc_n - lp_entry_c < 10) err("tCKSPE: CLK stopped < 10 tCK after PD/DPD/refresh entry");
                    end
                end else begin
                    tck_meas = per;
                    if ((per < T_NS * 0.99 || per > T_NS * 1.01) && !f_ckper) begin
                        f_ckper = 1; err("CLK period differs from the TCK_PS parameter");
                    end
                end
            end
            t_clk_prev = $realtime; t_ck_rise = $realtime; t_ck_edge = $realtime;
            lp_prev = in_pd || in_dpd || ref_busy;
        end
    endtask
    // check tCKSPX before leaving a low-power period in which the clock was stopped
    // to_edge: the exit is registered by the next CK rise (PD/DPD exit by CS# high, Fig 2-5)
    task automatic chk_ckspx(input reg to_edge);
        realtime t_end;
        begin
            t_end = to_edge ? t_ck_rise + tck_now() : $realtime;
            if ((lp_gap || $realtime - t_clk_prev > 1.5 * T_NS) &&
                (t_end - t_restart < 10.0 * tck_now() - EPS || $realtime - t_clk_prev > 1.5 * T_NS))
                err("tCKSPX: < 10 tCK of valid CLK before PD/DPD/refresh exit");
            lp_gap = 0;
        end
    endtask

    // ------------------------------------------------------------------------------------------
    // input setup/hold: STB (tIS_STB/tIH_STB, both CK edges), CS# (tIS/tIH, CK rise),
    // DB vs DQS (tDS/tDH, controller-driven DQS edges)
    // ------------------------------------------------------------------------------------------
    realtime t_stb_chg = -1.0e9, t_cs_chg = -1.0e9;
    realtime t_db_chg [0:1], t_dqs_e [0:1];
    reg [1:0] dqs_prev = 2'b00;
    initial begin t_db_chg[0] = -1.0e9; t_db_chg[1] = -1.0e9; t_dqs_e[0] = -1.0e9; t_dqs_e[1] = -1.0e9; end
    always @(stb) begin
        t_stb_chg = $realtime;
        if (t_clk_first >= 0 && $realtime - t_ck_edge < 0.045 - EPSP) err("tIH_STB: STB changed < 45ps after CLK edge");
    end
    reg cs_chg_busy = 0;                // CS# changed while BUSY was shown (asynchronous loop-exit pulse)
    always @(cs_n) begin
        t_cs_chg = $realtime; cs_chg_busy = ref_dqs_hi;
        if (t_clk_first >= 0 && $realtime - t_ck_rise < 0.120 - EPSP && t_clk_prev > $realtime - 1.5 * T_NS && !ref_dqs_hi)
            err("tIH: CS# changed < 120ps after CLK rise");
    end
    task automatic chk_setup(input reg rise);
        begin
            if (t_clk_first >= 0 && $realtime > 0) begin
                if ($realtime - t_stb_chg < 0.010 - EPSP) err("tIS_STB: STB changed < 10ps before CLK edge");
                if (rise && $realtime - t_cs_chg < 0.170 - EPSP && !cs_chg_busy) err("tIS: CS# changed < 170ps before CLK rise");
            end
        end
    endtask
    // tDS/tDH apply only around DQS edges that capture DB: the request packet, the write masks
    // and write data (not the preamble edges, Fig 2-1)
    always @(db[7:0])  if (!o_db_oe) begin t_db_chg[0] = $realtime; if ($realtime - t_dqs_e[0] < 0.045 - EPSP) err("tDH: DB changed < 45ps after DQS edge"); end
    always @(db[15:8]) if (!o_db_oe) begin t_db_chg[1] = $realtime; if ($realtime - t_dqs_e[1] < 0.045 - EPSP) err("tDH: DB changed < 45ps after DQS edge"); end
    function automatic capture_cycle(input integer cc);
        integer off, k;
        begin
            capture_cycle = (start_c >= 0 && cc == start_c + 2);
            if (bu_on) begin
                off = cc - (bu_T + rl);
                if (off + 2 >= 0 && ((off + 2) % 8) < 2) begin
                    k = (off + 2) / 8;
                    if ((bu_last_k < 0 || k <= bu_last_k) && pl_v[k % 16] && pl_wr[k % 16] && pl_first[k % 16]) capture_cycle = 1;
                end
                if (off >= 0) begin
                    k = off / 8;
                    if ((bu_last_k < 0 || k <= bu_last_k) && pl_v[k % 16] && pl_wr[k % 16]) capture_cycle = 1;
                end
            end
        end
    endfunction
    task automatic dqs_edge(input integer l);
        integer cc;
        begin
            if (!o_dqs_oe && !ref_oe && (dqs_p[l] === 1'b0 || dqs_p[l] === 1'b1) && (dqs_prev[l] === ~dqs_p[l])) begin
                // the CK cycle this (edge-aligned) DQS edge belongs to
                cc = cyc_n + (($realtime - t_ck_rise > 0.75 * T_NS) ? 1 : 0);
                if (capture_cycle(cc)) begin
                    t_dqs_e[l] = $realtime;
                    if ($realtime - t_db_chg[l] < 0.010 - EPSP) err("tDS: DB changed < 10ps before DQS edge");
                end else t_dqs_e[l] = -1.0e9;
            end
            dqs_prev[l] = dqs_p[l];
        end
    endtask
    always @(dqs_p[0]) dqs_edge(0);
    always @(dqs_p[1]) dqs_edge(1);

    // is a DQS lane driven by someone (strong), or only held by the board bias / floating?
    function automatic lane_driven(input integer l);
        reg [8*4-1:0] sv;
        begin
            if (l == 0) $sformat(sv, "%v", dqs_p[0]); else $sformat(sv, "%v", dqs_p[1]);
            // unknown formats are treated as driven, so the check can only miss, never false-fire
            lane_driven = !(sv[23:8] == "Pu" || sv[23:8] == "Hi" || sv[23:8] == "We" || sv[23:8] == "Sm" ||
                            sv[23:8] == "Me");
        end
    endfunction

    // ------------------------------------------------------------------------------------------
    // output drivers (read data / BUSY)
    // ------------------------------------------------------------------------------------------
    reg [15:0] o_db = 0;
    reg        o_dqs = 0, o_dqsn = 1;
    assign db    = o_db_oe  ? o_db : 16'hzzzz;
    assign dqs_p = ref_oe ? {2{ref_lvl}} : o_dqs_oe ? {2{o_dqs}}  : 2'bzz;
    assign dqs_n = ref_oe ? {2{ref_lvl}} : o_dqs_oe ? {2{o_dqsn}} : 2'bzz;
    localparam real TDQSCK = TDQSCK_PS / 1000.0;

    // read word lookup for cycle c: returns valid and fills rk/rj
    integer rk, rj;
    reg [255:0] rdword [0:15];
    function automatic rd_cycle(input integer c);
        integer off;
        begin
            rd_cycle = 0;
            if (bu_on) begin
                off = c - (bu_T + rl);
                if (off >= 0) begin
                    rk = off / 8; rj = off % 8;
                    if (pl_v[rk % 16] && !pl_wr[rk % 16] && (bu_last_k < 0 || rk <= bu_last_k)) rd_cycle = 1;
                end
            end
        end
    endfunction

    // ------------------------------------------------------------------------------------------
    // main clocked process
    // ------------------------------------------------------------------------------------------
    reg cs_prev_s = 1'b1;
    always @(posedge clk_p) begin
        clock_edge;
        chk_setup(1'b1);
        cyc_n = cyc_n + 1;
        h_stb_r[cyc_n % H] = stb;
        h_busy[cyc_n % H]  = ref_busy || ref_pend;
        h_cs[cyc_n % H]    = cs_n;
        h_db_r[cyc_n % H]  = db;
        // CK edge that registers CS# low (start of tCSS, Fig 2-1 / 12-1)
        if (cs_n === 1'b0 && cs_prev_s !== 1'b0) t_cs_reg = $realtime;
        cs_prev_s = cs_n;
        // power-up: CK stable >= 200 us with CS# and STB high before the first command (Sec 4 step 2)
        if (!reset_ever && !f_pu && $realtime - t_clk_first < TPWRUP_NS && (cs_n === 1'b0 || stb === 1'b0)) begin
            f_pu = 1; err("power-up: CS#/STB low during the 200us clock-stable period");
        end
        if (cyc_n > 0) end_of_cycle(cyc_n - 1);
        drive_half(cyc_n, 0);
    end
    always @(negedge clk_p) begin
        t_ck_edge = $realtime;
        chk_setup(1'b0);
        if (!reset_ever && !f_pu && $realtime - t_clk_first < TPWRUP_NS && stb === 1'b0) begin
            f_pu = 1; err("power-up: CS#/STB low during the 200us clock-stable period");
        end
        if (cyc_n >= 0) begin
            h_stb_f[cyc_n % H] = stb;
            h_db_f[cyc_n % H]  = db;
            drive_half(cyc_n, 1);
        end
    end
    // DQS level probes at 1/4 period after each CLK edge (middle of each half of an edge-aligned DQS)
    always @(posedge clk_p) begin : probe_r
        integer c;
        #(T_NS/4.0);
        c = cyc_n;
        if (c >= 0) begin
            h_dqs_r[c % H] = dqs_p;
            h_drv_r[c % H] = {lane_driven(1), lane_driven(0)};
            chk_pairs;
        end
    end
    always @(negedge clk_p) begin : probe_f
        integer c;
        #(T_NS/4.0);
        c = cyc_n;
        if (c >= 0) begin
            h_dqs_f[c % H] = dqs_p;
            h_drv_f[c % H] = {lane_driven(1), lane_driven(0)};
            chk_pairs;
        end
        #(T_NS/4.0 - 0.002);                  // just before the next CK rise: end of the tWPST window
        if (c >= 0) h_drv_e[c % H] = {lane_driven(1), lane_driven(0)};
    end
    // differential pairs: CLK# = ~CLK always; DQS# = ~DQS whenever the controller drives DQS
    task automatic chk_pairs;
        begin
            if (clk_n !== ~clk_p && !f_clkn) begin f_clkn = 1; err("CLK# is not the complement of CLK"); end
            if (!o_dqs_oe && !ref_oe && n_dqsn < 10 &&
                ((lane_driven(0) && dqs_n[0] !== ~dqs_p[0]) || (lane_driven(1) && dqs_n[1] !== ~dqs_p[1]))) begin
                n_dqsn = n_dqsn + 1; err("DQS# is not the complement of DQS while the controller drives the strobe");
            end
        end
    endtask

    function automatic dqs_toggled(input integer c);
        dqs_toggled = (h_dqs_r[c % H] === 2'b11) && (h_dqs_f[c % H] === 2'b00);
    endfunction

    // read output scheduling for one half cycle
    task automatic drive_half(input integer c, input integer half);
        reg act, pre, post;
        reg [255:0] w;
        reg [15:0] d;
        integer k0, j0;
        begin
            if (ref_busy) begin
                // refresh BUSY handled by its own process
            end else begin
                act = rd_cycle(c);
                k0 = rk; j0 = rj;
                pre = 0; post = 0;
                if (!act) begin
                    pre  = rd_cycle(c + 1);
                    post = rd_cycle(c - 1);
                end
                if (act && (mr_zout != 0)) begin
                    w = rdword[k0 % 16];
                    d = half ? w[32*j0+16 +: 16] : w[32*j0 +: 16];
                    o_db_oe  <= #(TDQSCK) 1'b1;
                    o_db     <= #(TDQSCK) d;
                    o_dqs_oe <= #(TDQSCK) 1'b1;
                    o_dqs    <= #(TDQSCK) (half ? 1'b0 : 1'b1);
                    o_dqsn   <= #(TDQSCK) (half ? 1'b1 : 1'b0);
                end else if (pre && (mr_zout != 0)) begin
                    // read preamble: DQS low, DB Hi-Z (tRPRE ~ 1 tCK here)
                    o_db_oe  <= #(TDQSCK) 1'b0;
                    o_dqs_oe <= #(TDQSCK) 1'b1;
                    o_dqs    <= #(TDQSCK) 1'b0;
                    o_dqsn   <= #(TDQSCK) 1'b1;
                end else if (post && half == 0 && (mr_zout != 0)) begin
                    o_db_oe  <= #(TDQSCK) 1'b0;
                    o_dqs_oe <= #(TDQSCK) 1'b1;
                    o_dqs    <= #(TDQSCK) 1'b0;
                    o_dqsn   <= #(TDQSCK) 1'b1;
                end else begin
                    o_db_oe  <= #(TDQSCK) 1'b0;
                    o_dqs_oe <= #(TDQSCK) 1'b0;
                end
            end
        end
    endtask

    // ------------------------------------------------------------------------------------------
    // end-of-cycle processing (all samples of cycle c are available)
    // ------------------------------------------------------------------------------------------
    reg pintrace = 0;
    initial pintrace = $test$plusargs("pintrace");
    function automatic [8*2-1:0] q2(input [1:0] v);   // DQS lane-0 level in a half: 0/1/z/x
        q2 = (v[0] === 1'b1) ? "1 " : (v[0] === 1'b0) ? "0 " : (v[0] === 1'bz) ? "z " : "x ";
    endfunction
    task automatic end_of_cycle(input integer c);
        integer hi;
        begin
            if (pintrace)
                $display("PIN cyc=%6d CS#=%b STB=%b%b DB=%h/%h DQS=%s%s %s", c, h_cs[c % H], h_stb_r[c % H], h_stb_f[c % H],
                         h_db_r[c % H], h_db_f[c % H], q2(h_dqs_r[c % H]), q2(h_dqs_f[c % H]),
                         ref_busy ? "BUSY" : (bu_on ? (ser_on ? "BURST" : "TAIL") : ""));
            if (bk_open == 0) last_pkt_active = 0;          // Idle state entered (Sec 2.9): 8-tCK grid released
            if (in_pd || in_dpd) power_mode_cycle(c);
            // ODT must be off during ZQ calibration (Sec 3.11): CS# low turns ODT on when MR ODT != 0
            if (c <= zq_until && mr_odt != 0 && h_cs[c % H] === 1'b0 && c > last_pkt_c + 1 + (5000 + TCK_PS / 2 + TCK_PS - 1) / TCK_PS) begin
                err("ZQ calibration with ODT enabled (CS# low, MR ODT != 0)"); zq_until = -1;
            end
            // write postamble after a request packet: DQS stays Low-Z >= tWPST (4.5 tCK, 0.5 at CL=3)
            if (wpst_pkt >= 0 && c > wpst_pkt) begin
                hi = 2 * (c - wpst_pkt - 1);              // half index of cycle c's rising half
                if (!o_dqs_oe && !ref_oe && hi < ((mr_cl == 3) ? 0 : 8) &&
                    (h_drv_r[c % H] !== 2'b11 || h_drv_f[c % H] !== 2'b11 || (hi == 6 && h_drv_e[c % H] !== 2'b11))) begin
                    err("tWPST: DQS released before the write postamble after the request packet ended");
                    wpst_pkt = -1;
                end else if (hi + 2 >= ((mr_cl == 3) ? 0 : 8)) wpst_pkt = -1;
            end
            if (bu_on) burst_data_cycle(c);
            if (ser_on && c == ser_end_c(bu_k)) decode_serial(c);
            if (reset_ser && c <= reset_ser_end) begin
                if (h_stb_r[c % H] !== 1'b0 || h_stb_f[c % H] !== 1'b0) err("serial RESET: STB must stay low 16 cycles after power-up parallel RESET");
            end else if (reset_ser && c > reset_ser_end) reset_ser = 0;
            // cycle start detection (STB high->low on a rising-edge sample) outside bursts
            if (!ser_on && !reset_ser && !in_pd && !in_dpd) begin
                if (start_c < 0 && c > ign_until) begin
                    if (h_stb_r[c % H] === 1'b0 && h_stb_f[(c-1) % H] === 1'b1) begin
                        start_c = c;
                        if (h_busy[c % H] || ref_busy || ref_pend) begin err("STB low while refresh BUSY (command ignored)"); start_c = -1; ign_until = c + 2; end
                        if (!reset_ever && $realtime - t_clk_first < TPWRUP_NS) err("power-up: first command < 200us after the clock started");
                        if (c - data_end_c < (data_end_wr ? 11 : 9)) err("tBESL: STB low too soon after end of burst");
                    end
                end
                if (start_c >= 0 && c == start_c + 1) begin
                    if (h_stb_r[start_c % H] !== 1'b0 || h_stb_f[start_c % H] !== 1'b0 ||
                        h_stb_r[c % H] !== 1'b0 || h_stb_f[c % H] !== 1'b0)
                        err("cycle start: STB must be low for 2 full cycles before the request packet");
                    if (!dqs_toggled(c)) err("request packet: DQS write preamble missing in cycle before packet");
                end
                if (start_c >= 0 && c == start_c + 2) begin
                    request_packet(c);
                    start_c = -1;
                end
            end
        end
    endtask

    // ------------------------------------------------------------------------------------------
    // request packet decode
    // ------------------------------------------------------------------------------------------
    task automatic enter_reset;
        begin
            // ZQINIT is required only after power-up / DPD exit (Fig 4-1, 2-6), not after a run-time
            // reset (Fig 2-3, 2-4), so zq_done is kept here
            bk_open = 0; mr_valid = 0; prea_done = 0; utr_en = 0;
            mr_cl = 8; mr_nwr = 8; rl = 9; mr_zout = 0; mr_odt = 0; mr_csrfx = 0;   // Table 7-2 defaults
            reset_done = 1; reset_ever = 1; last_pkt_active = 0; mod_until = 0;
        end
    endtask

    task automatic request_packet(input integer c);
        reg [15:0] R, F;
        reg [3:0]  op;
        reg [1:0]  ba; reg [11:0] row; reg [5:0] col; reg [5:0] bc; reg [3:0] bk;
        realtime   tp;
        integer    bb;
        reg        active_now;
        begin
            R = h_db_r[c % H]; F = h_db_f[c % H];
            tp = $realtime - T_NS;          // time of this packet's rising edge (we are 1 cycle later)
            if (^R === 1'bx || ^F === 1'bx) err("request packet contains X/Z");
            if (!dqs_toggled(c)) err("request packet: DQS not toggling during packet");
            if (h_cs[c % H] !== 1'b0) err("request packet with CS# high");
            if (tp - t_cs_reg < 10.0 - EPS) err("tCSS: CS# registered low < 10ns before request packet");
            t_last_pkt = tp + T_NS / 2.0;     // the packet's last (falling-edge) beat
            if (mr_cl == 3 && !o_dqs_oe && !ref_oe && h_drv_e[c % H] !== 2'b11)
                err("tWPST: DQS released before the write postamble after the request packet ended");
            if (t_cs_rise > tp && t_cs_rise - t_last_pkt < 5.0 - EPS) err("tCSH: CS# rose < 5ns after request packet");
            op = {F[0], R[2:0]};
            if (c < next_cmd_ok) err("request packet violates tZQ/tRESET/UTR-tMOD wait");
            if (op == 4'b0010) begin
                if (c - last_mrs_c < C_MRD) err("tMRD: MRS to MRS < 4 tCK");
            end else if (c < mod_until) err("tMOD: command < tMOD after MRS");
            if (c - 2 < bstpre_v2_c && !(op == 4'b0000 || op == 4'b0001 || op == 4'b0101 || op == 4'b0100))
                err("cycle start before the BST+PRE internal precharge: only ACT/RD/WR/PRE allowed (Fig 12-12)");
            active_now = (bk_open != 0);
            if (last_pkt_c > -1000) begin
                if (active_now || last_pkt_active) begin
                    if ((c - last_pkt_c) % 8 != 0) err("tPPD: parallel commands in Activate state not a multiple of 8 tCK");
                end else if (c - last_pkt_c < 4) err("tPPD: idle-state parallel commands < 4 tCK apart");
            end
            last_pkt_c = c;
            wpst_pkt = c;
            ba = R[4:3];
            bc = R[10:5];
            col = {F[15], F[14], F[13], R[15], R[14], R[13]};
            row = F[12:1];
            bk  = R[9:6];
            if (!reset_done && op != 4'b1000) err("command before RESET (power-up / DPD exit needs RESET first)");
            if (utr_en && !(op == 4'b0000 || op == 4'b0111 || op == 4'b1000)) err("only RD/UTR/RESET allowed while UTR enabled");
            if (reset_done && !zq_done && (op == 4'b0101 || op == 4'b0001 || op == 4'b0110 || (op == 4'b0000 && !utr_en)))
                err("ZQINIT not performed after power-up / DPD-exit init (Sec 3.11, Fig 4-1)");
            case (op)
                4'b0000, 4'b0001: begin   // RD / WR
                    if (!mr_valid) err("RD/WR before MRS");
                    if (!utr_en) begin
                        if (!bk_open[ba]) err("RD/WR to closed bank");
                        if (c + 1 - t_act[ba] < C_RCD) err("tRCD violated (parallel RD/WR)");
                    end else if (op[0]) err("WR while UTR enabled");
                    start_burst(c, op[0], ba, col, bc);
                    if (op[0]) cv_pwr = cv_pwr + 1; else cv_prd = cv_prd + 1;
                    if (VERBOSE || vb) $display("[%0t] RPC P-%s ba=%0d col=%0d bc=%0d", $time, op[0] ? "WR" : "RD", ba, col, bc);
                end
                4'b0010: begin            // MRS
                    if (bk_open != 0) err("MRS with open banks");
                    if (!prea_done) err("MRS before PRE-all after reset");
                    if (trp_bad(c)) err("tRP violated (MRS after precharge)");
                    case (R[5:3])
                        3'b000: mr_cl = 8; 3'b001: mr_cl = 10; 3'b010: mr_cl = 11; 3'b110: mr_cl = 3;
                        default: begin mr_cl = 8; err("MRS: reserved CL code"); end
                    endcase
                    case (R[8:6])
                        0: mr_nwr = 4; 1: mr_nwr = 6; 2: mr_nwr = 7; 3: mr_nwr = 8;
                        4: mr_nwr = 10; 5: mr_nwr = 12; 6: mr_nwr = 14; default: mr_nwr = 16;
                    endcase
                    mr_zout = R[12:9]; mr_odt = R[15:13];
                    mr_csrfx = F[13];
                    if (mr_zout == 0) err("MRS: Zout left open (no read output)");
                    if (mr_nwr < C_WR) err("MRS: nWR shorter than tWR");
                    if (F[15] !== 1'b0) err("MRS: falling-edge DB15 must be 0 (Table 7-1)");
                    // minimum tCK(avg) per CL (Table 11-3)
                    if (tck_now() < ((mr_cl == 3) ? 4.0 : (mr_cl == 8) ? 1.667 : (mr_cl == 10) ? 1.5 : 1.25) - 0.002)
                        err("MRS: CLK too fast for the programmed CL (Table 11-3 tCK(avg))");
                    rl = mr_cl + 1;
                    mr_valid = 1; cv_mrs = cv_mrs + 1;
                    last_mrs_c = c; mod_until = c + C_MOD;
                    if (VERBOSE || vb) $display("[%0t] RPC MRS CL=%0d nWR=%0d Zout=%b ODT=%b CSRFX=%b", $time, mr_cl, mr_nwr, mr_zout, mr_odt, mr_csrfx);
                end
                4'b0101: begin            // ACT
                    if (!mr_valid) err("ACT before MRS");
                    if (bk_open[ba]) err("ACT to open bank");
                    if (c + 1 - t_pre[ba] < C_RP) err("tRP violated (ACT)");
                    if (c + 1 - t_act[ba] < C_RC) err("tRC violated");
                    if (c + 1 - t_act_any < C_RRD) err("tRRD violated");
                    activate(ba, row);
                    t_act[ba] = c + 1; t_act_any = c + 1; cv_pact = cv_pact + 1;
                    if (VERBOSE || vb) $display("[%0t] RPC P-ACT ba=%0d row=%0d", $time, ba, row);
                end
                4'b0100: begin            // PRE
                    for (bb = 0; bb < 4; bb = bb + 1) if (bk[bb]) begin
                        if (bk_open[bb]) begin
                            if (c + 1 - t_act[bb] < C_RAS) err("tRAS violated");
                            if (c - t_wrend[bb] < C_WR) err("tWR violated (PRE)");
                            if (c + 1 - t_rdend[bb] < 0) err("PRE before read data done");
                        end else if (reset_done && prea_done) begin
                            err("PRE to an already precharged bank (Table 8-3 note 11)");
                        end
                        bk_open[bb] = 0; t_pre[bb] = c + 1;
                    end
                    if (bk == 4'b1111) prea_done = 1;
                    cv_ppre = cv_ppre + 1;
                    if (VERBOSE || vb) $display("[%0t] RPC P-PRE bk=%b", $time, bk);
                end
                4'b0110: begin            // REF: precharges all banks itself (Sec 5.1/5.2), then refreshes bk
                    for (bb = 0; bb < 4; bb = bb + 1) begin
                        if (bk_open[bb]) begin
                            if (c + 1 - t_act[bb] < C_RAS) err("tRAS violated (REF precharge)");
                            if (c - t_wrend[bb] < C_WR) err("tWR violated (REF precharge)");
                            if (c + 1 - t_rdend[bb] < 0) err("REF before read data done");
                        end else if (c + 1 - t_pre[bb] < C_RP) err("tRP violated (REF)");
                        if (c + 1 - t_act[bb] < C_RC) err("tRC violated (REF)");
                    end
                    if (F[2] == 1'b1) err("REF: reserved REFOP (REFOP1=1)");
                    if (bk == 4'b0000) err("REF with no bank selected (BK=0000)");
                    start_refresh(bk, F[2:1], 1'b0); cv_ref = cv_ref + 1;
                    if (VERBOSE || vb) $display("[%0t] RPC P-REF bk=%b op=%b", $time, bk, F[2:1]);
                end
                4'b0111: begin            // UTR
                    if (bk_open != 0) err("UTR with open banks");
                    if (trp_bad(c)) err("tRP violated (UTR)");
                    utr_en = R[3]; utr_op = R[5:4]; cv_utr = cv_utr + 1;
                    next_cmd_ok = c + C_MOD;
                end
                4'b1000: begin            // RESET
                    // power-up form (Fig 4-2): STB stays low, two serial RESETs follow in the next 16 cycles;
                    // plain parallel reset (Fig 2-3): STB is back high at the packet
                    if (h_stb_r[c % H] === 1'b0) begin
                        reset_ser = 1; reset_ser_end = c + 15;
                        if (h_stb_f[c % H] !== 1'b0) err("serial RESET: STB must stay low 16 cycles after power-up parallel RESET");
                    end else if (pu_reset_req) err("power-up / DPD-exit RESET must be one parallel + two serial RESETs (Fig 4-2, 2-6)");
                    if (reset_ser) pu_reset_req = 0;
                    enter_reset;
                    next_cmd_ok = c + C_RESET;          // tRESET from the parallel packet (Fig 2-3, Fig 4-1)
                    cv_preset = cv_preset + 1;
                    if (VERBOSE || vb) $display("[%0t] RPC RESET (%s)", $time, reset_ser ? "power-up form" : "parallel");
                end
                4'b1001: begin            // ZQ
                    if (bk_open != 0) err("ZQ with open banks");
                    if (trp_bad(c)) err("tRP violated (ZQ)");
                    case (R[15:14])
                        2'b00: next_cmd_ok = c + C_ZQIN;
                        2'b01: next_cmd_ok = c + C_ZQCL;
                        2'b10: next_cmd_ok = c + C_ZQCS;
                        2'b11: next_cmd_ok = c + C_ZQRS;
                    endcase
                    if (R[15:14] != 2'b11) zq_until = next_cmd_ok - 1;
                    if (R[15:14] == 2'b00) zq_done = 1;
                    cv_zq = cv_zq + 1;
                    if (VERBOSE || vb) $display("[%0t] RPC ZQ op=%b", $time, R[15:14]);
                end
                4'b1010: begin            // PD / DPD entry
                    if (F[2:0] == 3'b001) begin in_pd = 1; t_pd_entry = tp; lp_entry_c = c; lp_gap = 0; f_pdstb = 0; cv_pd = cv_pd + 1; end
                    else if (F[2:0] == 3'b101) begin in_dpd = 1; t_pd_entry = tp; lp_entry_c = c; lp_gap = 0; f_pdstb = 0; end
                    else err("unknown PD/DPD encoding");
                    if (VERBOSE || vb) $display("[%0t] RPC %s entry", $time, F[2] ? "DPD" : "PD");
                end
                default: err("unknown request packet opcode");
            endcase
            last_pkt_active = (bk_open != 0);
        end
    endtask

    function automatic trp_bad(input integer c);
        integer bb;
        begin
            trp_bad = 0;
            for (bb = 0; bb < 4; bb = bb + 1) if (c + 1 - t_pre[bb] < C_RP) trp_bad = 1;
        end
    endfunction

    // rows of bank ba whose retention time ran out before now lose their data (a later ACT or REF
    // restores whatever the cells hold, not the lost data)
    task automatic mark_lapsed(input integer ba);
        integer r, q;
        realtime last;
        begin
            for (r = 0; r < 4096; r = r + 1) if (row_t[{ba[1:0], r[11:0]}] >= 0.0) begin
                last = row_t[{ba[1:0], r[11:0]}];
                if (bank_ref_t[ba] > last) last = bank_ref_t[ba];
                if ($realtime - last > TRET_NS) begin
                    for (q = 0; q < 64; q = q + 1) lost[maddr(ba[1:0], r[11:0], q[5:0])] = 1;
                    row_t[{ba[1:0], r[11:0]}] = $realtime;    // marked; restart its clock
                end
            end
        end
    endtask

    // ACT: retention check (activating a row refreshes it; it must have survived until now)
    task automatic activate(input [1:0] ba, input [11:0] row);
        realtime last;
        integer  q;
        begin
            last = row_t[{ba, row}];
            if (bank_ref_t[ba] > last) last = bank_ref_t[ba];
            if (row_t[{ba, row}] >= 0.0 && $realtime - last > TRET_NS)       // retention time lapsed
                for (q = 0; q < 64; q = q + 1) lost[maddr(ba, row, q)] = 1;
            row_t[{ba, row}] = $realtime;
            bk_open[ba] = 1; bk_row[ba] = row;
        end
    endtask

    // ------------------------------------------------------------------------------------------
    // bursts
    // ------------------------------------------------------------------------------------------
    task automatic start_burst(input integer c, input reg wr, input [1:0] ba, input [5:0] col, input [5:0] bc);
        integer q;
        begin
            if (bu_on) err("new burst while previous burst data still in flight");
            for (q = 0; q < 16; q = q + 1) pl_v[q] = 0;
            bu_on = 1; ser_on = 1; bu_T = c; bu_dir = wr; bu_bc = bc; bu_ser = 0; bu_k = 1;
            bu_last_k = -1; tog_wait = 0; wpend = 0;
            cur_ba = ba; cur_col = col;
            plan(0, wr, ba, col, 1'b1);
        end
    endtask

    task automatic plan(input integer k, input reg wr, input [1:0] ba, input [5:0] col, input reg first);
        reg [19:0] a;
        begin
            pl_v[k % 16] = 1; pl_wr[k % 16] = wr; pl_ba[k % 16] = ba; pl_col[k % 16] = col;
            pl_first[k % 16] = first;
            pl_v[(k + 1) % 16] = 0;
            cur_ba = ba; cur_col = col;
            a = maddr(ba, bk_row[ba], col);
            if (!wr) begin
                if (utr_en) begin
                    case (utr_op)
                        2'b00: rdword[k % 16] = {8{32'hFFFF0000}};   // pins: 0,1,0,1,... (beat0 = 0)
                        2'b01: rdword[k % 16] = {4{64'h0000_0000_FFFF_FFFF}}; // 1100 -> beats 1,1,0,0
                        2'b10: rdword[k % 16] = {4{64'hFFFF_FFFF_0000_0000}}; // 0011
                        2'b11: rdword[k % 16] = {8{32'h0000FFFF}};   // 1010
                    endcase
                end else begin
                    rdword[k % 16] = mem[a];
                    if (lost[a]) err("retention: reading a WORD whose row was not refreshed within the retention time");
                end
                cv_rdw = cv_rdw + 1;
                t_rdend[ba] = wstart(k) + 8;
            end
        end
    endtask

    // decode serial packet of slot k (cycles bu_T+8(k-1) .. bu_T+8k-1); it controls data word k
    task automatic decode_serial(input integer c);
        reg [15:0] s;
        integer j, k, bb, nb, q;
        reg [1:0] ba; reg [5:0] col; reg rd;
        reg in_bc, is_nop;
        begin
            k = bu_k;
            for (j = 0; j < 8; j = j + 1) begin
                s[2*j]   = h_stb_r[(c - 7 + j) % H];
                s[2*j+1] = h_stb_f[(c - 7 + j) % H];
            end
            if (^s[1:0] === 1'bx) err("serial packet type bits contain X/Z");
            is_nop = (s[1:0] == 2'b11);                 // NOP: bits 2..15 are don't-care (Table 7-7)
            if (!is_nop && ^s === 1'bx) err("serial packet contains X/Z");
            if (utr_en && !is_nop && s != 16'h0000) begin
                err("serial command not allowed in UTR read mode (Sec 2.14), ignored");
                is_nop = 1;
            end
            in_bc = bu_ser || (k <= bu_bc);
            nb = (mr_cl <= 4) ? 0 : (mr_cl <= 12) ? 1 : 2;
            bu_k = k + 1;
            if (tog_wait > 0) begin
                // after Toggle: NOP bubbles, then RD/WR in the new direction
                if (is_nop) begin
                    pl_v[k % 16] = 0; cv_bubble = cv_bubble + 1;
                    tog_wait = tog_wait + 1;
                    // tRTW/tWTR max 80 tCK = 10 bubble NOPs (Table 11-3, Table 8 note 9.1); serial mode
                    // is then left (note 9.1: not to stay in serial mode without reading or writing)
                    if (tog_wait - 1 == 11) err("toggle: more than 80 clocks of bubbles");
                    if (tog_wait - 1 >= 20) begin                   // controller gave up: leave serial mode
                        j = data_end_c; bb = data_end_wr;
                        end_burst(k, 1'b0);
                        data_end_c = j; data_end_wr = bb;           // no data ended here (no tBESL from it)
                    end
                end else if (s[1:0] == 2'b10) begin
                    if (tog_wait - 1 < nb) err("toggle: fewer bubble NOPs than Table 3-1");
                    rd = s[4];
                    if (rd == bu_dir) err("toggle: RD/WR bit does not match new direction");
                    ba = s[3:2]; col = s[10:5];
                    if (!bk_open[ba]) err("serial RD/WR to closed bank");
                    if (c + 1 - t_act[ba] < C_RCD) err("tRCD violated (serial RD/WR)");
                    tog_wait = 0; if (rd) cv_srd = cv_srd + 1; else cv_swr = cv_swr + 1;
                    bu_ser = 1;
                    m_first = 0; m_last = 0;
                    plan(k, bu_dir, ba, col, 1'b1);
                end else if (s == 16'h0000) serial_reset(c, k);
                else err("toggle: only NOP or RD/WR may follow");
            end else if (!in_bc && !is_nop && s != 16'h0000) begin
                // burst count met without serial RD/WR: the burst is retired (Sec 3.2), so this
                // packet is not part of it and is not executed
                if (s[1:0] == 2'b10) err("serial RD/WR after burst count expired (Table 8 note 3/4)");
                else if (s[1:0] == 2'b01) err("serial ACT outside burst");
                else err("serial utility command after burst count expired (Sec 3.2)");
                end_burst(k, 1'b0); cv_natend = cv_natend + 1;
            end else if (is_nop) begin                                  // NOP
                if (in_bc) plan(k, bu_dir, cur_ba, cur_col + 6'd1, 1'b0);
                else begin end_burst(k, 1'b0); cv_natend = cv_natend + 1; end
            end else if (s[1:0] == 2'b10) begin                        // RD/WR
                rd = s[4]; ba = s[3:2]; col = s[10:5];
                if (rd == bu_dir) err("serial RD/WR direction differs from burst (needs Toggle)");
                if (!bk_open[ba]) err("serial RD/WR to closed bank");
                if (c + 1 - t_act[ba] < C_RCD) err("tRCD violated (serial RD/WR)");
                bu_ser = 1; if (rd) cv_srd = cv_srd + 1; else cv_swr = cv_swr + 1;
                plan(k, bu_dir, ba, col, 1'b0);
                if (VERBOSE || vb) $display("[%0t] RPC S-%s ba=%0d col=%0d", $time, rd ? "RD" : "WR", ba, col);
            end else if (s[1:0] == 2'b01) begin                        // ACT (pipelined)
                ba = s[3:2];
                if (bk_open[ba]) err("serial ACT to open bank");
                if (ba == cur_ba) err("serial ACT to the bank being accessed");
                if (c + 1 - t_pre[ba] < C_RP) err("tRP violated (serial ACT)");
                if (c + 1 - t_act[ba] < C_RC) err("tRC violated (serial ACT)");
                if (c + 1 - t_act_any < C_RRD) err("tRRD violated (serial ACT)");
                activate(ba, s[15:4]);
                t_act[ba] = c + 1; t_act_any = c + 1; cv_sact = cv_sact + 1;
                if (in_bc) plan(k, bu_dir, cur_ba, cur_col + 6'd1, 1'b0);
                if (VERBOSE || vb) $display("[%0t] RPC S-ACT ba=%0d row=%0d", $time, ba, s[15:4]);
            end else if (s == 16'h0000) begin                          // serial RESET (Table 7-8, Fig 2-4)
                serial_reset(c, k);
            end else begin                                              // utility
                if (s[2]) begin                                         // toggle
                    // illegal right after the parallel RD/WR (Table 8-1/8-2); legal after a serial
                    // NOP/ACT/RD/WR/PRE (Table 8-5/8-6)
                    if (k == 1) err("Toggle R/W directly after the parallel RD/WR (Table 8-1/8-2)");
                    pl_v[k % 16] = 0;
                    bu_dir = ~bu_dir;
                    tog_wait = 1; cv_tog = cv_tog + 1;
                    if (VERBOSE || vb) $display("[%0t] RPC S-TOG -> %s", $time, bu_dir ? "WR" : "RD");
                end else if (s[3] && !s[4] && !s[5]) begin              // BST
                    end_burst(k, 1'b0); cv_bst = cv_bst + 1;
                    if (VERBOSE || vb) $display("[%0t] RPC S-BST", $time);
                end else if (s[3] && s[4] && !s[5]) begin               // BST + PRE
                    end_burst(k, 1'b0); cv_bstpre = cv_bstpre + 1;
                    for (bb = 0; bb < 4; bb = bb + 1) if (s[6+bb]) begin
                        if (!bk_open[bb]) err("BST+PRE to closed bank");
                        bk_open[bb] = 0;
                        // precharge starts RL after BST (read) or nWR after last write data
                        // stored as PRE-begin + 1, the convention of a PRE packet at that cycle
                        t_pre[bb] = (bu_dir ? (wstart(k) + mr_nwr) : (c - 7 + rl)) + 1;
                        // tRAS is checked against the internal precharge start (Fig 12-11/12-12)
                        if (t_pre[bb] - t_act[bb] < C_RAS) err("tRAS violated (BST+PRE)");
                        if (bu_dir && t_pre[bb] - 1 > bstpre_v2_c) bstpre_v2_c = t_pre[bb] - 1;
                    end
                    if (VERBOSE || vb) $display("[%0t] RPC S-BST+PRE bk=%b", $time, s[9:6]);
                end else if (!s[3] && s[4] && !s[5]) begin              // pipelined PRE
                    for (bb = 0; bb < 4; bb = bb + 1) if (s[6+bb]) begin
                        if (!bk_open[bb]) err("serial PRE to closed bank");
                        if (bb == cur_ba) err("serial PRE of the bank being accessed");
                        if (c + 1 - t_act[bb] < C_RAS) err("tRAS violated (serial PRE)");
                        if (c + 1 - t_wrend[bb] < C_WR) err("tWR violated (serial PRE)");
                        if (c + 1 < t_rdend[bb]) err("serial PRE before read data of that bank done");
                        bk_open[bb] = 0; t_pre[bb] = c + 1;
                    end
                    cv_spre = cv_spre + 1;
                    if (in_bc) plan(k, bu_dir, cur_ba, cur_col + 6'd1, 1'b0);
                    if (VERBOSE || vb) $display("[%0t] RPC S-PRE bk=%b", $time, s[9:6]);
                end else if (!s[3] && !s[4] && s[5]) begin              // REF: BST, PRE all, start REF
                    end_burst(k, 1'b0); cv_sref = cv_sref + 1;
                    if (s[11]) err("serial REF: reserved REFOP (REFOP1=1)");
                    if (s[9:6] == 4'b0000) err("REF with no bank selected (BK=0000)");
                    start_refresh(s[9:6], s[11:10], 1'b1);
                    if (VERBOSE || vb) $display("[%0t] RPC S-REF bk=%b op=%b", $time, s[9:6], s[11:10]);
                end else err("serial utility: unsupported combination");
            end
        end
    endtask

    // serial RESET inside a burst: the burst stops, the device resets, tRESET from the end of the packet
    task automatic serial_reset(input integer c, input integer k);
        integer q;
        begin
            end_burst(k, 1'b0);
            if (wpend) commit_pending(1'b0);            // words fully received before the reset are kept
            bu_on = 0; wpend = 0;                       // data still in flight is abandoned
            for (q = 0; q < 16; q = q + 1) pl_v[q] = 0;
            enter_reset;
            next_cmd_ok = c + 1 + C_RESET;
            cv_sreset = cv_sreset + 1;
            if (VERBOSE || vb) $display("[%0t] RPC S-RESET", $time);
        end
    endtask

    task automatic end_burst(input integer k, input reg dummy);
        begin
            ser_on = 0;
            bu_last_k = k - 1;
            pl_v[k % 16] = 0;
            data_end_c = wstart(k);           // cycle after the last data cycle
            data_end_wr = bu_dir;
            tog_wait = 0;
        end
    endtask

    // data cycles of the current burst (cycle c complete)
    task automatic burst_data_cycle(input integer c);
        integer off, k, j;
        begin
            off = c - (bu_T + rl);
            // write masks of a "first" write word at WL-2 / WL-1
            if (off + 2 >= 0 && ((off + 2) % 8) < 2) begin
                k = (off + 2) / 8;
                if ((bu_last_k < 0 || k <= bu_last_k) && pl_v[k % 16] && pl_wr[k % 16] && pl_first[k % 16]) begin
                    if (!dqs_toggled(c)) err("write mask cycle without DQS toggling");
                    if ((off + 2) % 8 == 0 && !dqs_toggled(c - 1)) err("write preamble: DQS must toggle in the cycle before the write masks (WL-3)");
                    if (h_cs[c % H] !== 1'b0) err("write mask while CS# high (input buffer disabled)");
                    else if ((off + 2) % 8 == 0 && ($realtime - T_NS - t_cs_reg) < 10.0 - EPS) err("tCSS: CS# registered low < 10ns before write mask (Fig 2-2/12-6)");
                    if ((off + 2) % 8 == 0) m_first = {h_db_f[c % H], h_db_r[c % H]};
                    else                    m_last  = {h_db_f[c % H], h_db_r[c % H]};
                    if (^{h_db_f[c % H], h_db_r[c % H]} === 1'bx) err("write mask X/Z");
                end
            end
            if (off >= 0) begin
                k = off / 8; j = off % 8;
                if (bu_last_k >= 0 && k > bu_last_k) begin
                    bu_on = 0;           // all words done
                    commit_pending(1'b1);
                end else if (pl_v[k % 16]) begin
                    if (pl_wr[k % 16]) begin
                        if (!dqs_toggled(c)) err("write data cycle without DQS toggling");
                        if (h_cs[c % H] !== 1'b0) err("write data while CS# high (input buffer disabled)");
                        wword[32*j +: 16]    = h_db_r[c % H];
                        wword[32*j+16 +: 16] = h_db_f[c % H];
                        if (^{h_db_f[c % H], h_db_r[c % H]} === 1'bx) err("write data X/Z");
                        if (j == 7) begin
                            commit_pending(1'b0);
                            wpend = 1; wpend_data = wword; wpend_first = pl_first[k % 16]; wpend_k = k;
                            wpend_addr = maddr(pl_ba[k % 16], bk_row[pl_ba[k % 16]], pl_col[k % 16]);
                            t_wrend[pl_ba[k % 16]] = c + 1;
                            // the word is the last of its write run if the next slot carries no write word
                            if (!(pl_v[(k + 1) % 16] && pl_wr[(k + 1) % 16] && (bu_last_k < 0 || k + 1 <= bu_last_k)))
                                commit_pending(1'b1);
                        end
                    end
                end else begin
                    commit_pending(1'b1);    // gap (toggle bubble) => previous write word was last
                end
            end
        end
    endtask

    task automatic commit_pending(input reg is_last);
        reg [31:0] m;
        integer bt;
        reg [255:0] old;
        begin
            if (wpend) begin
                m = (wpend_first ? m_first : 32'd0) | (is_last ? m_last : 32'd0);
                cv_wrw = cv_wrw + 1; if (m != 0) cv_mask = cv_mask + 1;
                old = mem[wpend_addr];
                for (bt = 0; bt < 32; bt = bt + 1)
                    if (!m[bt]) old[8*bt +: 8] = wpend_data[8*bt +: 8];
                mem[wpend_addr] = old;
                if (m == 0) lost[wpend_addr] = 0;
                if (VERBOSE || vb) $display("[%0t] RPC commit addr=%h mask=%h last=%0d", $time, wpend_addr, m, is_last);
                wpend = 0;
            end
        end
    endtask

    // ------------------------------------------------------------------------------------------
    // refresh (Sec 5): precharge all, BUSY = DQS & DQS# high, then a low pulse, then Hi-Z.
    // One-shot (CSRFX=0): one pass over the selected banks, CS# high throughout.
    // Loop (CSRFX=1): passes repeat until a CS# low pulse (tCSLR 2..5 ns) during BUSY; the current
    // pass is finished, then the device exits.  Serial REF: BUSY follows the end of the burst
    // (after the read data, or nWR after the last write data, Fig 5-2/5-3).
    // ------------------------------------------------------------------------------------------
    integer  ref_nb = 0;
    reg [3:0] ref_bk = 0;
    reg [1:0] ref_op = 0;
    reg      ref_ser = 0, ref_wr = 0, ref_loop = 0, ref_exit_req = 0;
    realtime t_cs_fall_ref = -1.0;
    event    ev_ref;
    task automatic start_refresh(input [3:0] bk, input [1:0] op, input reg ser);
        integer bb;
        begin
            ref_nb = 0;
            for (bb = 0; bb < 4; bb = bb + 1) if (bk[bb]) ref_nb = ref_nb + 1;
            ref_bk = bk; ref_op = op; ref_ser = ser; ref_wr = bu_dir; ref_loop = mr_csrfx; ref_exit_req = 0;
            ref_cs_busy = 1; t_cs_fall_ref = -1.0;
            if (ser) begin
                ref_pend = 1;
                bk_open = 0;                              // no ACT is accepted any more
            end else begin
                for (bb = 0; bb < 4; bb = bb + 1) begin bk_open[bb] = 0; t_pre[bb] = cyc_n; end
                ref_busy = 1; lp_entry_c = cyc_n - 1; lp_gap = 0;   // tCKSPE from the REF packet cycle
            end
            -> ev_ref;
        end
    endtask
    reg nobusy = 0;
    initial nobusy = $test$plusargs("nobusy");     // fault injection: DRAM never signals BUSY on DQS
    // BUSY is driven through its own enable (ref_oe/ref_lvl, non-blocking) so pending read-drive
    // updates cannot cancel it and same-time-step probes see a consistent state
    always @(ev_ref) begin : ref_engine
        integer bb;
        real refi, pass;
        if (ref_ser) begin
            wait (!bu_on);                            // read data left the pins / last write data in
            if (ref_wr) #(mr_nwr * T_NS);             // write: nWR before the internal precharge
            for (bb = 0; bb < 4; bb = bb + 1) begin
                if (t_act[bb] > t_pre[bb] && cyc_n + 1 - t_act[bb] < C_RAS) err("tRAS violated (serial REF precharge)");
                t_pre[bb] = cyc_n + 1;
            end
            ref_pend = 0; ref_busy = 1; lp_entry_c = cyc_n; lp_gap = 0;
        end
        refi = (ref_op[0] ? TREFI_LP_SIM_PS : TREFI_SIM_PS) / 1000.0;
        pass = ref_nb * REF_ROWS_SIM * refi;
        if (pass <= 0.0) pass = refi;
        #(refi);                                      // tRFQSd <= 3 tREFI : use 1 tREFI
        if (!nobusy) begin ref_lvl <= 1'b1; ref_oe <= 1'b1; end
        ref_dqs_hi = 1;
        for (bb = 0; bb < 4; bb = bb + 1) if (ref_bk[bb]) begin mark_lapsed(bb); bank_ref_t[bb] = $realtime; end   // pass start (conservative)
        #(pass);
        while (ref_loop && !ref_exit_req) begin
            for (bb = 0; bb < 4; bb = bb + 1) if (ref_bk[bb]) begin mark_lapsed(bb); bank_ref_t[bb] = $realtime; end
            #(pass);
        end
        ref_dqs_hi = 0; ref_cs_busy = 0;
        if (!nobusy) ref_lvl <= 1'b0;                 // low pulse >= tRFQSL (5ns)
        t_lp_exit = $realtime;                        // tPXCSL counts from DQS/DQS# high -> low (Fig 5-4)
        #(10.0);
        ref_oe <= 1'b0;
        ref_busy = 0;
        if (ref_loop) cv_loopx = cv_loopx + 1;
        if (VERBOSE || vb) $display("[%0t] RPC refresh done", $time);
    end

    // ------------------------------------------------------------------------------------------
    // CS# falls: tPXCSL after refresh / PD exit, tINIT after DPD exit, CS# rules during refresh,
    //            tCKSPX before the first CS# fall after a refresh with a stopped clock (Fig 5-4)
    // CS# rises: PD/DPD exit timing, loop-refresh exit pulse (tCSLR)
    // ------------------------------------------------------------------------------------------
    always @(negedge cs_n) if (cs_n === 1'b0) begin
        if ($realtime - t_lp_exit < 10.0 - EPS) err("tPXCSL: CS# low < 10ns after refresh/PD exit");
        else if (ref_cs_busy && ($realtime - t_last_pkt > 5.0 - EPS)) begin
            if (ref_loop && ref_dqs_hi && !ref_exit_req) t_cs_fall_ref = $realtime;     // loop exit pulse
            else if (ref_loop && ref_dqs_hi) err("loop refresh: more than one CS# exit pulse");
            else if (!ref_dqs_hi) err("CS# low during refresh before DQS BUSY (tRFQSd)");
            else err("CS# low during one-shot refresh BUSY");
        end else if (!ref_cs_busy && !in_pd && !in_dpd) begin
            if ($realtime - dpd_exit_t < TINIT_PS / 1000.0) err("tINIT: CS# low too soon after DPD exit");
            chk_ckspx(1'b0);
        end
    end
    always @(posedge cs_n) if (cs_n === 1'b1) begin
        if (in_pd || in_dpd) begin
            if (in_pd && ($realtime - t_pd_entry) < ((7.5 > 3.0 * tck_now()) ? 7.5 : 3.0 * tck_now()) - EPS)
                err("tCKE: power-down too short (max(7.5ns, 3nCK))");
            if (in_dpd && ($realtime - t_pd_entry) < TDPD_PS / 1000.0) err("tDPD: deep power-down too short");
            chk_ckspx(1'b1);
            if (in_dpd) dpd_exit_t = $realtime;
            t_lp_exit = $realtime;
        end else if (ref_cs_busy && ref_loop && t_cs_fall_ref > 0) begin
            if ($realtime - t_cs_fall_ref < 2.0 - EPS || $realtime - t_cs_fall_ref > 5.0 + EPS)
                err("tCSLR: loop-refresh exit pulse outside 2..5 ns");
            ref_exit_req = 1; t_cs_fall_ref = -1.0;
        end
    end

    // ------------------------------------------------------------------------------------------
    // power-down / deep power-down: CS# low keeps the state, STB stays high, CS# high exits
    // ------------------------------------------------------------------------------------------
    task automatic power_mode_cycle(input integer c);
        begin
            if (h_cs[c % H] === 1'b1) begin
                if (VERBOSE || vb) $display("[%0t] RPC %s exit", $time, in_dpd ? "DPD" : "PD");
                if (in_dpd) begin reset_done = 0; mr_valid = 0; prea_done = 0; bk_open = 0; zq_done = 0; pu_reset_req = 1; end
                in_pd = 0; in_dpd = 0;
                last_pkt_c = -1000;                   // CK may have stopped: the command grid restarts
            end else if (c > lp_entry_c && (h_stb_r[c % H] === 1'b0 || h_stb_f[c % H] === 1'b0) && !f_pdstb) begin
                f_pdstb = 1; err("STB low during power-down (no commands allowed)");
            end
        end
    endtask

    // bus contention watchdog: DB / DQS must never resolve to X while anyone drives
    always @(db)    if (o_db_oe  && (^db === 1'bx)) err("DB contention while DRAM drives read data");
    always @(dqs_p) if ((o_dqs_oe || ref_oe) && (^dqs_p === 1'bx)) err("DQS contention while DRAM drives");
endmodule
