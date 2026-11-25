// rpc_dram_model.sv -- behavioural, pin-level model of the Etron EM6GA16L RPC DRAM (x16, 256Mb)
// written from the datasheet (Rev 1.4) for verifying the controller.  NOT synthesizable.
//
// The model samples STB / CS# / DB on CLK edges (DB and STB are centre-aligned to CLK, so CLK
// edges are the centre of their eyes) and checks that DQS strobes every received DB half-cycle.
// Read data are driven tDQSCK after CLK with a DDR3-style preamble/postamble.
// It checks the protocol rules and timings listed in docs/SPEC_NOTES.md and counts violations in
// `errors`.  Interpretation choices are identical to those documented there, so a shared
// misreading of the datasheet would NOT be caught -- see report.
`timescale 1ns/1ps
module rpc_dram_model #(
    parameter integer TCK_PS        = 2500,
    parameter integer TDQSCK_PS     = 3000,     // read output access time (2500..7000)
    parameter integer REF_ROWS_SIM  = 16,       // rows refreshed per bank (scaled down for simulation)
    parameter integer TREFI_SIM_PS  = 100000,   // per-row refresh time used for BUSY duration
    parameter integer TRESET_PS     = 5000000,
    parameter integer TZQINIT_PS    = 2000000,
    parameter integer VERBOSE       = 0,
    parameter integer TDPD_PS       = 500000000,
    parameter integer TINIT_PS      = 200000000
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
    localparam integer C_ZQCS= (90000 + TCK_PS - 1) / TCK_PS;
    localparam integer C_ZQCL= (360000 + TCK_PS - 1) / TCK_PS;
    localparam integer C_ZQRS= (50000 + TCK_PS - 1) / TCK_PS;
    localparam real    T_NS  = TCK_PS / 1000.0;

    integer cyc_n = -1;                 // index of the current cycle (incremented on CLK rise)
    integer errors = 0;
    reg vb = 0;
    initial vb = $test$plusargs("mverbose");
    // coverage counters
    integer cv_prd=0, cv_pwr=0, cv_srd=0, cv_swr=0, cv_sact=0, cv_spre=0, cv_bst=0, cv_bstpre=0, cv_tog=0,
            cv_pact=0, cv_ppre=0, cv_ref=0, cv_mrs=0, cv_zq=0, cv_utr=0, cv_pd=0, cv_natend=0, cv_rdw=0, cv_wrw=0,
            cv_mask=0, cv_bubble=0;
    task report;
        begin
            $display("MODEL COVERAGE: P-RD=%0d P-WR=%0d S-RD=%0d S-WR=%0d S-ACT=%0d S-PRE=%0d BST=%0d BST+PRE=%0d TOG=%0d bubbles=%0d",
                     cv_prd, cv_pwr, cv_srd, cv_swr, cv_sact, cv_spre, cv_bst, cv_bstpre, cv_tog, cv_bubble);
            $display("MODEL COVERAGE: P-ACT=%0d P-PRE=%0d REF=%0d MRS=%0d ZQ=%0d UTR=%0d PD=%0d natural-ends=%0d rd-words=%0d wr-words=%0d partial-masked-words=%0d",
                     cv_pact, cv_ppre, cv_ref, cv_mrs, cv_zq, cv_utr, cv_pd, cv_natend, cv_rdw, cv_wrw, cv_mask);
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

    // ------------------------------------------------------------------------------------------
    // sampling
    // ------------------------------------------------------------------------------------------
    localparam integer H = 64;          // history depth (cycles)
    reg        h_stb_r [0:H-1], h_stb_f [0:H-1], h_cs [0:H-1];
    reg [15:0] h_db_r [0:H-1], h_db_f [0:H-1];
    reg [1:0]  h_dqs_r [0:H-1], h_dqs_f [0:H-1];   // DQS level at 1/4 of each half (2 lanes)
    realtime   t_cs_fall = 0, t_cs_rise = 0;
    realtime   t_last_pkt = -1.0e9;

    always @(negedge cs_n) t_cs_fall = $realtime;
    always @(posedge cs_n) begin
        t_cs_rise = $realtime;
        if ($realtime - t_last_pkt < 5.0 - 0.001 && t_last_pkt > 0) err("tCSH: CS# rose < 5ns after request packet");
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
    reg        mr_valid = 0, reset_done = 0, prea_done = 0, zq_done = 0;
    reg        utr_en = 0; reg [1:0] utr_op = 0;
    // global timers (cycle numbers)
    integer    next_cmd_ok = 0;         // earliest cycle for next request packet (tMOD/tZQ/tRESET)
    integer    last_pkt_c = -1000;      // cycle of previous request packet
    reg        last_pkt_active = 0;     // DRAM was in Activate state at the previous packet
    integer    data_end_c = -1000;      // cycle after the last data cycle of the last burst
    reg        data_end_wr = 0;
    // power modes
    reg        in_pd = 0, in_dpd = 0, ref_busy = 0;
    realtime   dpd_exit_t = -1.0e12;
    realtime   t_pd_entry = 0, t_lp_exit = -1.0e9;

    // start / packet detection
    integer    start_c = -1;            // cycle in which STB was first sampled low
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
    // output drivers (read data / BUSY)
    // ------------------------------------------------------------------------------------------
    reg        o_db_oe = 0, o_dqs_oe = 0;
    reg [15:0] o_db = 0;
    reg        o_dqs = 0, o_dqsn = 1;
    assign db    = o_db_oe  ? o_db : 16'hzzzz;
    assign dqs_p = o_dqs_oe ? {2{o_dqs}}  : 2'bzz;
    assign dqs_n = o_dqs_oe ? {2{o_dqsn}} : 2'bzz;
    localparam real TDQSCK = TDQSCK_PS / 1000.0;

    // read word lookup for cycle c: returns valid and fills rk/rj
    integer rk, rj;
    reg [255:0] rdword [0:15];
    function automatic rd_cycle(input integer c);
        integer off;
        begin
            rd_cycle = 0;
            if (bu_on && !bu_dir_at(c)) begin
                off = c - (bu_T + rl);
                if (off >= 0) begin
                    rk = off / 8; rj = off % 8;
                    if (pl_v[rk % 16] && !pl_wr[rk % 16] && (bu_last_k < 0 || rk <= bu_last_k)) rd_cycle = 1;
                end
            end
        end
    endfunction
    function automatic bu_dir_at(input integer c);   // per-word direction is in pl_wr; this is a stub
        bu_dir_at = 0;
    endfunction

    // ------------------------------------------------------------------------------------------
    // main clocked process
    // ------------------------------------------------------------------------------------------
    always @(posedge clk_p) begin
        cyc_n = cyc_n + 1;
        h_stb_r[cyc_n % H] = stb;
        h_cs[cyc_n % H]    = cs_n;
        h_db_r[cyc_n % H]  = db;
        if (cyc_n > 0) end_of_cycle(cyc_n - 1);
        drive_half(cyc_n, 0);
    end
    always @(negedge clk_p) begin
        if (cyc_n >= 0) begin
            h_stb_f[cyc_n % H] = stb;
            h_db_f[cyc_n % H]  = db;
            drive_half(cyc_n, 1);
        end
    end
    // DQS level probes at 1/4 period after each CLK edge (middle of each half of an edge-aligned DQS)
    always @(posedge clk_p) begin : probe_r
        integer c; c = cyc_n;
        #(T_NS/4.0);
        if (c >= 0) h_dqs_r[c % H] = dqs_p;
    end
    always @(negedge clk_p) begin : probe_f
        integer c; c = cyc_n;
        #(T_NS/4.0);
        if (c >= 0) h_dqs_f[c % H] = dqs_p;
    end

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
        begin
            if (pintrace)
                $display("PIN cyc=%6d CS#=%b STB=%b%b DB=%h/%h DQS=%s%s %s", c, h_cs[c % H], h_stb_r[c % H], h_stb_f[c % H],
                         h_db_r[c % H], h_db_f[c % H], q2(h_dqs_r[c % H]), q2(h_dqs_f[c % H]),
                         ref_busy ? "BUSY" : (bu_on ? (ser_on ? "BURST" : "TAIL") : ""));
            if (in_pd || in_dpd) power_mode_cycle(c);
            if (bu_on) burst_data_cycle(c);
            if (ser_on && c == ser_end_c(bu_k)) decode_serial(c);
            if (reset_ser && c <= reset_ser_end) begin
                if (h_stb_r[c % H] !== 1'b0 || h_stb_f[c % H] !== 1'b0) err("serial RESET: STB must stay low 16 cycles after parallel RESET");
            end else if (reset_ser && c > reset_ser_end) reset_ser = 0;
            // cycle start detection (STB high->low on a rising-edge sample) outside bursts
            if (!ser_on && !reset_ser && !in_pd && !in_dpd) begin
                if (start_c < 0) begin
                    if (h_stb_r[c % H] === 1'b0 && h_stb_f[(c-1) % H] === 1'b1) begin
                        start_c = c;
                        if (ref_busy) err("STB low while refresh BUSY");
                        if ($realtime - dpd_exit_t < TINIT_PS / 1000.0) err("tINIT: command too soon after DPD exit");
                        if ($realtime - t_lp_exit < 10.0 + T_NS) err("tPXCSL: command too soon after refresh/PD exit");
                        if (c - data_end_c < (data_end_wr ? 11 : 9)) err("tBESL: STB low too soon after end of burst");
                    end else if (h_stb_r[c % H] === 1'b0 || h_stb_f[c % H] === 1'b0) begin
                        if (!(h_stb_r[c % H] === 1'b0 && cyc_n > 1))
                            ; // falling-edge-only low pulse is treated below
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
            if (tp - t_cs_fall < 10.0 - 0.001) err("tCSS: CS# low < 10ns before request packet");
            t_last_pkt = tp + T_NS;          // end of packet (for tCSH)
            if (c < next_cmd_ok) err("request packet violates tMOD/tZQ/tRESET/ref-exit wait");
            active_now = (bk_open != 0);
            if (last_pkt_c > -1000) begin
                if (active_now || last_pkt_active) begin
                    if ((c - last_pkt_c) % 8 != 0) err("tPPD: parallel commands in Activate state not a multiple of 8 tCK");
                end else if (c - last_pkt_c < 4) err("tPPD: idle-state parallel commands < 4 tCK apart");
            end
            last_pkt_c = c;
            op = {F[0], R[2:0]};
            ba = R[4:3];
            bc = R[10:5];
            col = {F[15], F[14], F[13], R[15], R[14], R[13]};
            row = F[12:1];
            bk  = R[9:6];
            if (!reset_done && op != 4'b1000) err("command before RESET (power-up / DPD exit needs RESET first)");
            if (utr_en && !(op == 4'b0000 || op == 4'b0111 || op == 4'b1000)) err("only RD/UTR/RESET allowed while UTR enabled");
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
                    case (R[5:3])
                        3'b000: mr_cl = 8; 3'b001: mr_cl = 10; 3'b010: mr_cl = 11; 3'b110: mr_cl = 3;
                        default: begin mr_cl = 8; err("MRS: reserved CL code"); end
                    endcase
                    case (R[8:6])
                        0: mr_nwr = 4; 1: mr_nwr = 6; 2: mr_nwr = 7; 3: mr_nwr = 8;
                        4: mr_nwr = 10; 5: mr_nwr = 12; 6: mr_nwr = 14; default: mr_nwr = 16;
                    endcase
                    mr_zout = R[12:9]; mr_odt = R[15:13];
                    if (mr_zout == 0) err("MRS: Zout left open (no read output)");
                    if (mr_nwr < C_WR) err("MRS: nWR shorter than tWR");
                    if (F[15] !== 1'b0 || F[13] !== 1'b0) ; // CSRFX=1 (loop refresh) not modelled
                    rl = mr_cl + 1;
                    mr_valid = 1; cv_mrs = cv_mrs + 1;
                    next_cmd_ok = c + 1 + C_MOD;
                    if (VERBOSE || vb) $display("[%0t] RPC MRS CL=%0d nWR=%0d Zout=%b ODT=%b", $time, mr_cl, mr_nwr, mr_zout, mr_odt);
                end
                4'b0101: begin            // ACT
                    if (!mr_valid) err("ACT before MRS");
                    if (bk_open[ba]) err("ACT to open bank");
                    if (c + 1 - t_pre[ba] < C_RP) err("tRP violated (ACT)");
                    if (c + 1 - t_act[ba] < C_RC) err("tRC violated");
                    if (c + 1 - t_act_any < C_RRD) err("tRRD violated");
                    bk_open[ba] = 1; bk_row[ba] = row; t_act[ba] = c + 1; t_act_any = c + 1; cv_pact = cv_pact + 1;
                    if (VERBOSE || vb) $display("[%0t] RPC P-ACT ba=%0d row=%0d", $time, ba, row);
                end
                4'b0100: begin            // PRE
                    for (bb = 0; bb < 4; bb = bb + 1) if (bk[bb]) begin
                        if (bk_open[bb]) begin
                            if (c + 1 - t_act[bb] < C_RAS) err("tRAS violated");
                            if (c + 1 - t_wrend[bb] < mr_nwr || c + 1 - t_wrend[bb] < C_WR) err("tWR violated (PRE)");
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
                4'b0110: begin            // REF
                    if (bk_open != 0) err("REF with open banks (controller should precharge first)");
                    for (bb = 0; bb < 4; bb = bb + 1) begin
                        if (c + 1 - t_pre[bb] < C_RP) err("tRP violated (REF)");
                        if (c + 1 - t_act[bb] < C_RC) err("tRC violated (REF)");
                    end
                    if (F[2:1] == 2'b10 || F[2:1] == 2'b11) err("REF: reserved REFOP");
                    start_refresh(bk); cv_ref = cv_ref + 1;
                    if (VERBOSE || vb) $display("[%0t] RPC P-REF bk=%b op=%b", $time, bk, F[2:1]);
                end
                4'b0111: begin            // UTR
                    if (bk_open != 0) err("UTR with open banks");
                    utr_en = R[3]; utr_op = R[5:4]; cv_utr = cv_utr + 1;
                    next_cmd_ok = c + 1 + C_MOD;
                end
                4'b1000: begin            // RESET
                    reset_ser = 1; reset_ser_end = c + 15;
                    bk_open = 0; mr_valid = 0; prea_done = 0; utr_en = 0; zq_done = 0;
                    reset_done = 1;
                    next_cmd_ok = c + (TRESET_PS + TCK_PS - 1) / TCK_PS;
                    if (VERBOSE || vb) $display("[%0t] RPC RESET", $time);
                end
                4'b1001: begin            // ZQ
                    if (bk_open != 0) err("ZQ with open banks");
                    case (R[15:14])
                        2'b00: next_cmd_ok = c + 1 + (TZQINIT_PS + TCK_PS - 1) / TCK_PS;
                        2'b01: next_cmd_ok = c + 1 + C_ZQCL;
                        2'b10: next_cmd_ok = c + 1 + C_ZQCS;
                        2'b11: next_cmd_ok = c + 1 + C_ZQRS;
                    endcase
                    zq_done = 1; cv_zq = cv_zq + 1;
                    if (VERBOSE || vb) $display("[%0t] RPC ZQ op=%b", $time, R[15:14]);
                end
                4'b1010: begin            // PD / DPD entry
                    if (F[2:0] == 3'b001) begin in_pd = 1; t_pd_entry = tp; cv_pd = cv_pd + 1; end
                    else if (F[2:0] == 3'b101) begin in_dpd = 1; t_pd_entry = tp; end
                    else err("unknown PD/DPD encoding");
                    if (VERBOSE || vb) $display("[%0t] RPC %s entry", $time, F[2] ? "DPD" : "PD");
                end
                default: err("unknown request packet opcode");
            endcase
            last_pkt_active = (bk_open != 0) || active_now;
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
                end else rdword[k % 16] = mem[a];
                cv_rdw = cv_rdw + 1;
                t_rdend[ba] = wstart(k) + 8;
            end
        end
    endtask

    // decode serial packet of slot k (cycles bu_T+8(k-1) .. bu_T+8k-1); it controls data word k
    task automatic decode_serial(input integer c);
        reg [15:0] s;
        integer j, k, bb, nb;
        reg [1:0] ba; reg [5:0] col; reg rd;
        reg in_bc;
        begin
            k = bu_k;
            for (j = 0; j < 8; j = j + 1) begin
                s[2*j]   = h_stb_r[(c - 7 + j) % H];
                s[2*j+1] = h_stb_f[(c - 7 + j) % H];
            end
            if (^s === 1'bx) err("serial packet contains X/Z");
            in_bc = bu_ser || (k <= bu_bc);
            nb = (mr_cl <= 4) ? 0 : (mr_cl <= 12) ? 1 : 2;
            bu_k = k + 1;
            if (tog_wait > 0) begin
                // after Toggle: NOP bubbles, then RD/WR in the new direction
                if (s == 16'hFFFF) begin
                    pl_v[k % 16] = 0; cv_bubble = cv_bubble + 1;
                    tog_wait = tog_wait + 1;
                    if (tog_wait > 10) err("toggle: more than 80 clocks of bubbles");
                end else if (s[1:0] == 2'b10) begin
                    if (tog_wait - 1 < nb) err("toggle: fewer bubble NOPs than Table 3-1");
                    rd = s[4];
                    if (rd == bu_dir) err("toggle: RD/WR bit does not match new direction");
                    ba = s[3:2]; col = s[10:5];
                    if (!bk_open[ba]) err("serial RD/WR to closed bank");
                    if (c + 1 - t_act[ba] < C_RCD) err("tRCD violated (serial RD/WR)");
                    tog_wait = 0; if (rd) cv_srd = cv_srd + 1; else cv_swr = cv_swr + 1;
                    m_first = 0; m_last = 0;
                    plan(k, bu_dir, ba, col, 1'b1);
                end else err("toggle: only NOP or RD/WR may follow");
            end else if (s == 16'hFFFF) begin                         // NOP
                if (in_bc) plan(k, bu_dir, cur_ba, cur_col + 6'd1, 1'b0);
                else begin end_burst(k, 1'b0); cv_natend = cv_natend + 1; end
            end else if (s[1:0] == 2'b10) begin                        // RD/WR
                rd = s[4]; ba = s[3:2]; col = s[10:5];
                if (!in_bc) err("serial RD/WR after burst count expired (Table 8 note 3/4)");
                if (rd == bu_dir) err("serial RD/WR direction differs from burst (needs Toggle)");
                if (!bk_open[ba]) err("serial RD/WR to closed bank");
                if (c + 1 - t_act[ba] < C_RCD) err("tRCD violated (serial RD/WR)");
                bu_ser = 1; if (rd) cv_srd = cv_srd + 1; else cv_swr = cv_swr + 1;
                plan(k, bu_dir, ba, col, 1'b0);
                if (VERBOSE || vb) $display("[%0t] RPC S-%s ba=%0d col=%0d", $time, rd ? "RD" : "WR", ba, col);
            end else if (s[1:0] == 2'b01) begin                        // ACT (pipelined)
                ba = s[3:2];
                if (!in_bc) err("serial ACT outside burst");
                if (bk_open[ba]) err("serial ACT to open bank");
                if (ba == cur_ba) err("serial ACT to the bank being accessed");
                if (c + 1 - t_pre[ba] < C_RP) err("tRP violated (serial ACT)");
                if (c + 1 - t_act[ba] < C_RC) err("tRC violated (serial ACT)");
                if (c + 1 - t_act_any < C_RRD) err("tRRD violated (serial ACT)");
                bk_open[ba] = 1; bk_row[ba] = s[15:4]; t_act[ba] = c + 1; t_act_any = c + 1; cv_sact = cv_sact + 1;
                if (in_bc) plan(k, bu_dir, cur_ba, cur_col + 6'd1, 1'b0);
                if (VERBOSE || vb) $display("[%0t] RPC S-ACT ba=%0d row=%0d", $time, ba, s[15:4]);
            end else if (s == 16'h0000) begin
                err("serial RESET inside a burst (not expected from this controller)");
            end else begin                                              // utility
                if (s[2]) begin                                         // toggle
                    if (!bu_ser) err("Toggle R/W without prior serial RD/WR (conservative check, Table 8-1)");
                    pl_v[k % 16] = 0;
                    bu_dir = ~bu_dir;
                    tog_wait = 1; cv_tog = cv_tog + 1;
                    // the word before the toggle is the last word of the old direction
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
                        t_pre[bb] = bu_dir ? (wstart(k) + mr_nwr) : (c - 7 + rl);
                        // tRAS is checked against the internal precharge start (Fig 12-11/12-12)
                        if (t_pre[bb] - t_act[bb] < C_RAS) err("tRAS violated (BST+PRE)");
                    end
                    if (VERBOSE || vb) $display("[%0t] RPC S-BST+PRE bk=%b", $time, s[9:6]);
                end else if (!s[3] && s[4] && !s[5]) begin              // pipelined PRE
                    if (!in_bc) err("serial PRE outside burst");
                    for (bb = 0; bb < 4; bb = bb + 1) if (s[6+bb]) begin
                        if (!bk_open[bb]) err("serial PRE to closed bank");
                        if (bb == cur_ba) err("serial PRE of the bank being accessed");
                        if (c + 1 - t_act[bb] < C_RAS) err("tRAS violated (serial PRE)");
                        if (c + 1 - t_wrend[bb] < C_WR || c + 1 - t_wrend[bb] < mr_nwr) err("tWR violated (serial PRE)");
                        if (c + 1 < t_rdend[bb]) err("serial PRE before read data of that bank done");
                        bk_open[bb] = 0; t_pre[bb] = c + 1;
                    end
                    cv_spre = cv_spre + 1;
                    if (in_bc) plan(k, bu_dir, cur_ba, cur_col + 6'd1, 1'b0);
                    if (VERBOSE || vb) $display("[%0t] RPC S-PRE bk=%b", $time, s[9:6]);
                end else if (!s[3] && !s[4] && s[5]) begin              // REF
                    end_burst(k, 1'b0);
                    err("serial REF used (not expected from this controller)");
                end else err("serial utility: unsupported combination");
            end
        end
    endtask

    task automatic end_burst(input integer k, input reg dummy);
        begin
            ser_on = 0;
            bu_last_k = k - 1;
            pl_v[k % 16] = 0;
            data_end_c = wstart(k);           // cycle after the last data cycle
            data_end_wr = bu_dir;
        end
    endtask

    // data cycles of the current burst (cycle c complete)
    task automatic burst_data_cycle(input integer c);
        integer off, k, j;
        reg [19:0] a;
        reg [31:0] msk;
        integer bb;
        begin
            off = c - (bu_T + rl);
            // write masks for a "first" write word at WL-2 / WL-1
            if (off >= -2) begin
                k = (off + 2) / 8; j = (off + 2) % 8;
                if (j >= 0 && j <= 1 && (off + 2) >= 0) begin
                    // cycles wstart(k)-2 .. wstart(k)-1  =>  off = 8k-2, 8k-1
                end
            end
            for (k = 0; k < 2; k = k + 1) ; // (no-op, keeps iverilog happy with loop vars)
            // masks
            if (off + 2 >= 0 && ((off + 2) % 8) < 2) begin
                k = (off + 2) / 8;
                if ((bu_last_k < 0 || k <= bu_last_k) && pl_v[k % 16] && pl_wr[k % 16] && pl_first[k % 16]) begin
                    if (!dqs_toggled(c)) err("write mask cycle without DQS toggling");
                    if (h_cs[c % H] !== 1'b0) err("write mask while CS# high (input buffer disabled)");
                    else if ((off + 2) % 8 == 0 && ($realtime - T_NS - t_cs_fall) < 10.0 - 0.001) err("tCSS: CS# low < 10ns before write mask (Fig 2-2/12-6)");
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
                    end else begin
                        // read word: check bus is free of contention (sampled by the model itself)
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
                if (VERBOSE || vb) $display("[%0t] RPC commit addr=%h mask=%h last=%0d", $time, wpend_addr, m, is_last);
                wpend = 0;
            end
        end
    endtask

    // ------------------------------------------------------------------------------------------
    // refresh: precharge all, BUSY = DQS & DQS# high, then low pulse, then Hi-Z
    // ------------------------------------------------------------------------------------------
    integer ref_nb;
    task automatic start_refresh(input [3:0] bk);
        integer bb;
        begin
            ref_nb = 0;
            for (bb = 0; bb < 4; bb = bb + 1) begin
                if (bk[bb]) ref_nb = ref_nb + 1;
                bk_open[bb] = 0; t_pre[bb] = cyc_n;
            end
            ref_busy = 1;
            -> ev_ref;
        end
    endtask
    event ev_ref;
    reg nobusy = 0;
    initial nobusy = $test$plusargs("nobusy");     // fault injection: DRAM never signals BUSY on DQS
    always @(ev_ref) begin
        #(TREFI_SIM_PS / 1000.0);                 // tRFQSd <= 3 tREFI : use 1 tREFI
        if (!nobusy) begin o_dqs_oe = 1; o_dqs = 1; o_dqsn = 1; o_db_oe = 0; end
        #((ref_nb * REF_ROWS_SIM * TREFI_SIM_PS) / 1000.0);
        if (!nobusy) begin o_dqs = 0; o_dqsn = 0; end   // low pulse >= tRFQSL (5ns)
        #(10.0);
        o_dqs_oe = 0;
        ref_busy = 0;
        t_lp_exit = $realtime;
        if (VERBOSE || vb) $display("[%0t] RPC refresh done", $time);
    end
    // CS# must stay high while BUSY (one-shot mode)
    always @(negedge cs_n) if (ref_busy && ($realtime - t_last_pkt > 5.0)) err("CS# low during refresh BUSY");

    // ------------------------------------------------------------------------------------------
    // power-down / deep power-down: CS# low keeps the state, CS# high exits
    // ------------------------------------------------------------------------------------------
    task automatic power_mode_cycle(input integer c);
        begin
            if (h_cs[c % H] === 1'b1) begin
                if (in_pd && ($realtime - T_NS - t_pd_entry) < 7.5) err("tCKE: power-down too short");
                if (in_dpd && ($realtime - T_NS - t_pd_entry) < TDPD_PS / 1000.0) err("tDPD: deep power-down too short");
                if (in_dpd) begin dpd_exit_t = $realtime - T_NS; end
                if (VERBOSE || vb) $display("[%0t] RPC %s exit", $time, in_dpd ? "DPD" : "PD");
                if (in_dpd) begin reset_done = 0; mr_valid = 0; prea_done = 0; bk_open = 0; end
                in_pd = 0; in_dpd = 0;
                t_lp_exit = $realtime - T_NS;
            end
        end
    endtask

    // bus contention watchdog: DB / DQS must never resolve to X while anyone drives
    always @(db)    if (o_db_oe  && (^db === 1'bx)) err("DB contention while DRAM drives read data");
    always @(dqs_p) if (o_dqs_oe && (^dqs_p === 1'bx)) err("DQS contention while DRAM drives");
endmodule
