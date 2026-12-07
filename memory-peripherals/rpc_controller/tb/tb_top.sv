// tb_top.sv -- self-checking testbench: rpc_ctrl_top + rpc_dram_model + shadow-memory scoreboard.
// Plusargs:  +seed=N  +nops=N  +test=<name>  +verbose  +vcd
`timescale 1ns/1ps
`ifdef ANOU
  `define MERR mem.total_err
  `define MIDX(i) {i[7:6], i[19:8], i[5:0]}
`else
  `define MERR mem.errors
  `define MIDX(i) i
`endif
module tb_top;
`ifndef TCK_PS
    `define TCK_PS 2500
`endif
`ifndef CL
    `define CL 8
`endif
`ifndef TDQSCK_PS
    `define TDQSCK_PS 3000
`endif
`ifndef STREAM_EN
    `define STREAM_EN 1
`endif
`ifndef LOOKAHEAD_EN
    `define LOOKAHEAD_EN 1
`endif
`ifndef TOGGLE_EN
    `define TOGGLE_EN 1
`endif
`ifndef DUMMY_RD_EN
    `define DUMMY_RD_EN 1
`endif
`ifndef REF_ALL
    `define REF_ALL 0
`endif
`ifndef REFOP
    `define REFOP 2'b00
`endif
    localparam integer TCK = `TCK_PS;
    localparam real    TNS = TCK / 1000.0;

    reg clk = 0, clk270 = 0, rst_n = 0;
    always #(TNS/2.0) clk = ~clk;
    always @(clk) clk270 <= #(TNS*0.75) clk;

    // host signals
    reg          cmd_valid = 0, cmd_write = 0;
    reg  [19:0]  cmd_addr = 0;
    reg  [5:0]   cmd_len = 0;
    wire         cmd_ready;
    reg          wr_valid = 0;
    reg  [255:0] wr_data = 0;
    reg  [31:0]  wr_strb = 0;
    wire         wr_ready;
    wire         rd_valid, rd_last, rd_utr;
    reg          rd_ready = 1;
    reg          bp_rd = 0, bp_wr = 0;
    initial begin bp_rd = $test$plusargs("rdbp"); bp_wr = $test$plusargs("wrgap"); end
    // read backpressure: rd_ready random (and occasionally low for long stretches)
    integer bp_hold = 0;
    always @(posedge clk) if (bp_rd) begin
        if (bp_hold > 0) begin bp_hold = bp_hold - 1; rd_ready <= 0; end
        else if ($urandom % 200 == 0) begin bp_hold = 50 + $urandom % 400; rd_ready <= 0; end
        else rd_ready <= $urandom % 2;
    end
    wire [255:0] rd_data;
    reg          ref_req = 0, zq_req = 0, utr_req = 0, pd_req = 0, dpd_req = 0;
    reg  [1:0]   utr_op = 0;
    wire         init_done, in_pd, in_dpd, ref_busy;
    wire [7:0]   err_flags;

    wire rpc_clk_p, rpc_clk_n, rpc_cs_n, rpc_stb;
    wire [15:0] rpc_db;
    wire [1:0]  rpc_dqs_p, rpc_dqs_n;
    // board-level bias of the idle strobes (see docs/SPEC_NOTES.md section 11)
    pulldown pd0 (rpc_dqs_p[0]); pulldown pd1 (rpc_dqs_p[1]);
    pullup   pu0 (rpc_dqs_n[0]); pullup   pu1 (rpc_dqs_n[1]);

    localparam integer REF_ROWS = 8;
`ifdef XIL7
    reg refclk200 = 0;
    always #2.5 refclk200 = ~refclk200;
    rpc_ctrl_top_xil7 #(
        .DQS_IDELAY_TAPS(TCK / 4 / 78),
`else
    rpc_ctrl_top #(
        .DQS_DLY_PS(TCK/4),
`endif
        .TCK_PS(TCK), .CL(`CL), .STREAM_EN(`STREAM_EN),
        .TOGGLE_EN(`TOGGLE_EN), .LOOKAHEAD_EN(`LOOKAHEAD_EN), .DUMMY_RD_EN(`DUMMY_RD_EN),
        `ifdef ANOU
        .PWRUP_CYC(0), .TRESET_CYC(0), .TZQINIT_CYC(0),
`else
        .PWRUP_CYC(200), .TRESET_CYC(100), .TZQINIT_CYC(80),
`endif
        .REF_EN(1), .REF_INT_CYC(30000), .REF_ROWS(REF_ROWS), .REF_ALL_BANKS(`REF_ALL), .REFOP(`REFOP),
        .TDPD_CYC(2000), .TINITX_CYC(1000)
    ) dut (
        .clk(clk), .clk270(clk270), .rst_n(rst_n),
`ifdef XIL7
        .refclk200(refclk200),
`endif
        .cmd_valid(cmd_valid), .cmd_ready(cmd_ready), .cmd_write(cmd_write), .cmd_addr(cmd_addr), .cmd_len(cmd_len),
        .wr_valid(wr_valid), .wr_ready(wr_ready), .wr_data(wr_data), .wr_strb(wr_strb),
        .rd_valid(rd_valid), .rd_ready(rd_ready), .rd_data(rd_data), .rd_last(rd_last), .rd_utr(rd_utr),
        .ref_req(ref_req), .zq_req(zq_req), .utr_req(utr_req), .utr_op(utr_op), .pd_req(pd_req), .dpd_req(dpd_req),
        .init_done(init_done), .in_pd(in_pd), .in_dpd(in_dpd), .ref_busy(ref_busy), .err_flags(err_flags),
        .rpc_clk_p(rpc_clk_p), .rpc_clk_n(rpc_clk_n), .rpc_cs_n(rpc_cs_n), .rpc_stb(rpc_stb),
        .rpc_db(rpc_db), .rpc_dqs_p(rpc_dqs_p), .rpc_dqs_n(rpc_dqs_n));

`ifdef ANOU
    // Anoushka's model (sim/rpc_dram_model.sv + rpc_dram_pkg.sv): real datasheet init timing, scaled refresh
    rpc_dram_model #(.MEM_INIT(1), .DQSCK_NS(`TDQSCK_PS/1000.0), .REF_ROWS(REF_ROWS), .MAX_ERRORS(0), .VERBOSE(0)) mem (
        .clk(rpc_clk_p), .clk_n(rpc_clk_n), .cs_n(rpc_cs_n), .stb(rpc_stb), .db(rpc_db), .dqs(rpc_dqs_p), .dqs_n(rpc_dqs_n),
        .mon_cmd_valid(), .mon_cmd_write(), .mon_cmd_serial(), .mon_cmd_bank(), .mon_cmd_row(), .mon_cmd_col(),
        .mon_word_start(), .mon_word_end(), .mon_word_write(), .mon_word_bank(), .mon_word_row(), .mon_word_col());
`else
    rpc_dram_model #(
        .TCK_PS(TCK), .TDQSCK_PS(`TDQSCK_PS), .REF_ROWS_SIM(REF_ROWS), .TREFI_SIM_PS(100000),
        .TREFI_LP_SIM_PS(200000),   // REFOP=01 (LP): scaled like the rest of the refresh
        .TRESET_PS(100 * TCK), .TZQINIT_PS(80 * TCK), .VERBOSE(0),
        .TDPD_PS(2000 * TCK), .TINIT_PS(1000 * TCK),
        .TPWRUP_NS(100 * TCK / 1000.0)   // controller waits PWRUP_CYC=200 cycles (scaled 200 us); xsim GSR delays CK ~100ns
    ) mem (
        .clk_p(rpc_clk_p), .clk_n(rpc_clk_n), .cs_n(rpc_cs_n), .stb(rpc_stb),
        .db(rpc_db), .dqs_p(rpc_dqs_p), .dqs_n(rpc_dqs_n));
`endif

    // ------------------------------------------------------------------------------------------
    // scoreboard
    // ------------------------------------------------------------------------------------------
    reg [255:0] shadow [0:(1<<20)-1];
    integer si;
    initial for (si = 0; si < (1<<20); si = si + 1) shadow[si] = `ifdef ANOU 256'd0 `else {8{32'hDEADBEEF}} `endif;
    localparam integer EQ = 4096;
    reg [255:0] exp_q [0:EQ-1];
    reg         exp_last [0:EQ-1];
    integer eq_wp = 0, eq_rp = 0;
    integer n_memdiff = 0;
    integer n_rd_words = 0, n_wr_words = 0, n_cmds = 0, n_mismatch = 0, n_utr = 0;
    reg [255:0] utr_seen;

    always @(posedge clk) begin
        if (rd_valid && rd_ready) begin
            if (rd_utr) begin
                n_utr = n_utr + 1; utr_seen = rd_data;
            end else if (eq_rp == eq_wp) begin
                $display("[%0t] TB ERROR: unexpected read data", $time); n_mismatch = n_mismatch + 1;
            end else begin
                if (rd_data !== exp_q[eq_rp % EQ] || rd_last !== exp_last[eq_rp % EQ]) begin
                    n_mismatch = n_mismatch + 1;
                    if (n_mismatch < 10)
                        $display("[%0t] TB ERROR: read mismatch #%0d\n   got %h last=%0d\n   exp %h last=%0d",
                                 $time, eq_rp, rd_data, rd_last, exp_q[eq_rp % EQ], exp_last[eq_rp % EQ]);
                end
                eq_rp = eq_rp + 1;
                n_rd_words = n_rd_words + 1;
            end
        end
    end

    // ------------------------------------------------------------------------------------------
    // host tasks
    // ------------------------------------------------------------------------------------------
    function automatic [255:0] rnd256;
        integer k;
        begin
            for (k = 0; k < 8; k = k + 1) rnd256[32*k +: 32] = $urandom;
        end
    endfunction

    task automatic host_write(input [19:0] addr, input integer nw, input integer maskmode);
        integer k;
        reg [255:0] d, o;
        reg [31:0] s;
        integer bt;
        begin
            @(posedge clk);
            cmd_valid <= 1; cmd_write <= 1; cmd_addr <= addr; cmd_len <= nw - 1;
            @(posedge clk);
            while (!cmd_ready) @(posedge clk);
            cmd_valid <= 0;
            n_cmds = n_cmds + 1;
            for (k = 0; k < nw; k = k + 1) begin
                d = rnd256();
                case (maskmode)
                    0: s = 32'hFFFFFFFF;
                    1: s = $urandom;                                   // random byte enables
                    2: s = (k == 0 || k == nw - 1) ? $urandom : 32'hFFFFFFFF;
                    default: s = ($urandom % 4 == 0) ? $urandom : 32'hFFFFFFFF;
                endcase
                if (bp_wr && ($urandom % 3 == 0)) begin
                    wr_valid <= 0;
                    repeat ($urandom % 20) @(posedge clk);
                end
                wr_valid <= 1; wr_data <= d; wr_strb <= s;
                @(posedge clk);
                while (!wr_ready) @(posedge clk);
                o = shadow[(addr + k) & 20'hFFFFF];
                for (bt = 0; bt < 32; bt = bt + 1) if (s[bt]) o[8*bt +: 8] = d[8*bt +: 8];
                shadow[(addr + k) & 20'hFFFFF] = o;
                n_wr_words = n_wr_words + 1;
            end
            wr_valid <= 0;
        end
    endtask

    task automatic host_read(input [19:0] addr, input integer nw);
        integer k;
        begin
            @(posedge clk);
            cmd_valid <= 1; cmd_write <= 0; cmd_addr <= addr; cmd_len <= nw - 1;
            @(posedge clk);
            while (!cmd_ready) @(posedge clk);
            cmd_valid <= 0;
            n_cmds = n_cmds + 1;
            for (k = 0; k < nw; k = k + 1) begin
                exp_q[eq_wp % EQ] = shadow[(addr + k) & 20'hFFFFF];
                exp_last[eq_wp % EQ] = (k == nw - 1);
                eq_wp = eq_wp + 1;
            end
        end
    endtask

    task automatic drain(input integer maxcyc);
        integer t;
        begin
            t = 0;
            while ((eq_rp != eq_wp) && t < maxcyc) begin @(posedge clk); t = t + 1; end
            if (eq_rp != eq_wp) begin
                $display("[%0t] TB ERROR: timeout waiting for %0d read words", $time, eq_wp - eq_rp);
                n_mismatch = n_mismatch + 1;
            end
        end
    endtask

    // random address with locality
    reg [19:0] last_addr = 0;
    function automatic [19:0] pick_addr(input integer mode);
        reg [11:0] row; reg [1:0] ba; reg [5:0] col;
        begin
            case (mode)
                0: pick_addr = last_addr;                                         // same place
                1: pick_addr = {last_addr[19:6], 6'd0} | ($urandom % 64);         // same page
                2: begin row = (($urandom % 4) == 0) ? last_addr[19:8] : 12'($urandom % 8); ba = 2'($urandom % 4); col = 6'($urandom % 64); pick_addr = {row, ba, col}; end
                default: pick_addr = $urandom & 20'hFFFFF;                        // anywhere
            endcase
        end
    endfunction

    // ------------------------------------------------------------------------------------------
    // test sequences
    // ------------------------------------------------------------------------------------------
    integer seed, nops, op, k, nw, mode;
    reg [255:0] tmp;
    reg [8*32-1:0] testname;
    integer t0, t1;

    task automatic random_traffic(input integer n, input integer maskmode, input integer maxlen);
        integer q;
        begin
            for (q = 0; q < n; q = q + 1) begin
                mode = $urandom % 4;
                last_addr = pick_addr(mode);
                nw = 1 + ($urandom % maxlen);
                if ($urandom % 2) host_write(last_addr, nw, (maskmode < 0) ? ($urandom % 4) : maskmode);
                else host_read(last_addr, nw);
                if ((q % 64) == 63) drain(200000);
            end
            drain(400000);
        end
    endtask

    initial begin
        if (!$value$plusargs("seed=%d", seed)) seed = 1;
        if (!$value$plusargs("nops=%d", nops)) nops = 400;
        if (!$value$plusargs("test=%s", testname)) testname = "all";
        k = $urandom(seed);
        if ($test$plusargs("vcd")) begin $dumpfile("tb_top.vcd"); $dumpvars(0, tb_top); end
        $display("TB: TCK=%0dps CL=%0d tDQSCK=%0dps STREAM_EN=%0d seed=%0d nops=%0d test=%0s",
                 TCK, `CL, `TDQSCK_PS, `STREAM_EN, seed, nops, testname);
        repeat (5) @(posedge clk);
        rst_n <= 1;
        wait (init_done);
        repeat (200) @(posedge clk);
        $display("[%0t] TB: init done", $time);

        if ($test$plusargs("short")) begin
            // compact scenario for pin traces: P-WR/P-RD, streaming RD hit, pipelined ACT, toggle, BST+PRE
            host_write(20'h00040, 2, 2);           // bank1 row0 col0..1, masked first/last
            host_read (20'h00040, 2);              // row hit
            host_read (20'h00080, 1);              // bank2 (closed) -> pipelined/parallel ACT
            host_write(20'h00042, 1, 0);           // toggle back to write in bank1
            host_read (20'h01040, 1);              // bank1 row 4 -> BST+PRE / PRE + ACT
            drain(20000);
            host_read(20'h00000, 1); drain(20000);
            repeat (50) @(posedge clk);
            mem.report();
            $display("TB SUMMARY: cmds=%0d wr_words=%0d rd_words=%0d mismatches=%0d model_errors=%0d err_flags=%b",
                     n_cmds, n_wr_words, n_rd_words, n_mismatch, `MERR, err_flags);
            if (n_mismatch == 0 && `MERR == 0) $display("TB RESULT: PASS"); else $display("TB RESULT: FAIL");
            $finish;
        end
        // ---- directed: single word write/read ----
        host_write(20'h00010, 1, 0);
        host_read (20'h00010, 1);
        drain(20000);
        $display("[%0t] TB: directed single-word done (mismatch=%0d, model errors=%0d)", $time, n_mismatch, `MERR);

        // ---- directed: multi-word, page crossing, masks ----
        host_write(20'h00120, 8, 0);   host_read(20'h00120, 8);
        host_write(20'h0013C, 10, 2);  host_read(20'h0013C, 10);          // crosses page at col 63
        host_write(20'h00200, 16, 1);  host_read(20'h00200, 16);          // random masks everywhere
        host_write(20'h00300, 64, 0);  host_read(20'h00300, 64);          // full page
        host_write(20'h00305, 64, 3);  host_read(20'h00305, 64);
        drain(50000);
        $display("[%0t] TB: directed multi-word done (mismatch=%0d, model errors=%0d)", $time, n_mismatch, `MERR);

        // ---- directed: bank interleave and row conflicts ----
        for (k = 0; k < 8; k = k + 1) host_write({12'(k), 2'(k % 4), 6'(k * 3)}, 4, 0);
        for (k = 0; k < 8; k = k + 1) host_read ({12'(k), 2'(k % 4), 6'(k * 3)}, 4);
        for (k = 0; k < 6; k = k + 1) begin host_write({12'(100 + k), 2'b01, 6'd5}, 2, 0); host_read({12'(100 + k), 2'b01, 6'd5}, 2); end
        drain(50000);
        $display("[%0t] TB: directed banks done (mismatch=%0d, model errors=%0d)", $time, n_mismatch, `MERR);

        // ---- directed: back-to-back reads/writes to open rows (streaming + toggles) ----
        for (k = 0; k < 16; k = k + 1) begin
            host_write({12'd7, 2'(k % 4), 6'(k)}, 1 + (k % 3), 0);
            host_read ({12'd7, 2'((k + 1) % 4), 6'(k)}, 1 + (k % 2));
        end
        drain(50000);
        $display("[%0t] TB: directed toggles done (mismatch=%0d, model errors=%0d)", $time, n_mismatch, `MERR);

        // ---- maintenance: refresh request, ZQ, UTR, power-down ----
        ref_req <= 1; @(posedge clk); ref_req <= 0;
        host_read(20'h00120, 8);
        drain(200000);
        zq_req <= 1; @(posedge clk); zq_req <= 0;
        host_read(20'h00200, 4);
        drain(50000);
        utr_op <= 2'b00; utr_req <= 1; @(posedge clk); utr_req <= 0;
        t0 = 0; while (n_utr == 0 && t0 < 20000) begin @(posedge clk); t0 = t0 + 1; end
        if (n_utr == 0) begin $display("TB ERROR: no UTR word returned"); n_mismatch = n_mismatch + 1; end
        else $display("[%0t] TB: UTR word = %h", $time, utr_seen);
        pd_req <= 1;
        t0 = 0; while (!in_pd && t0 < 20000) begin @(posedge clk); t0 = t0 + 1; end
        if (!in_pd) begin $display("TB ERROR: power-down not entered"); n_mismatch = n_mismatch + 1; end
        repeat (100) @(posedge clk);
        pd_req <= 0;
        host_read(20'h00300, 4);
        drain(50000);
        // deep power-down: contents are lost, controller must re-initialise (RESET/PRE/MRS/ZQ)
        if ($test$plusargs("dpd")) begin
            dpd_req <= 1;
            t0 = 0; while (!in_dpd && t0 < 20000) begin @(posedge clk); t0 = t0 + 1; end
            if (!in_dpd) begin $display("TB ERROR: DPD not entered"); n_mismatch = n_mismatch + 1; end
            repeat (3000) @(posedge clk);
            dpd_req <= 0;
            wait (!in_dpd);
            repeat (10) @(posedge clk);
            if (init_done) begin $display("TB ERROR: init_done not deasserted after DPD exit"); n_mismatch = n_mismatch + 1; end
            wait (init_done);
            $display("[%0t] TB: DPD exit + re-init done", $time);
            host_write(20'h00400, 4, 0); host_read(20'h00400, 4); drain(50000);
        end
        $display("[%0t] TB: maintenance done (mismatch=%0d, model errors=%0d)", $time, n_mismatch, `MERR);

        // ---- random traffic ----
        random_traffic(nops, -1, 16);
        $display("[%0t] TB: random short done (mismatch=%0d, model errors=%0d)", $time, n_mismatch, `MERR);
        random_traffic(nops / 4, 0, 64);
        $display("[%0t] TB: random long done (mismatch=%0d, model errors=%0d)", $time, n_mismatch, `MERR);

        // quiesce: the controller is strictly in-order, so a final read completes after all writes
        host_read(20'h00000, 1);
        drain(100000);
        repeat (100) @(posedge clk);
        mem.report();
        // full-array comparison of the DRAM model contents against the shadow memory
        n_memdiff = 0;
        for (si = 0; si < (1<<20); si = si + 1)
            if (mem.mem[`MIDX(si)] !== shadow[si]) begin
                n_memdiff = n_memdiff + 1;
                if (n_memdiff <= 5) $display("TB ERROR: final memory differs at word %h\n   dram   %h\n   shadow %h", si[19:0], mem.mem[`MIDX(si)], shadow[si]);
            end
        $display("TB: final memory compare: %0d differing words", n_memdiff);
        if (n_memdiff != 0) n_mismatch = n_mismatch + n_memdiff;
        $display("=====================================================================");
        $display("TB SUMMARY: cmds=%0d wr_words=%0d rd_words=%0d mismatches=%0d model_errors=%0d err_flags=%b",
                 n_cmds, n_wr_words, n_rd_words, n_mismatch, `MERR, err_flags);
        if (n_mismatch == 0 && `MERR == 0 && err_flags[4:1] == 0) $display("TB RESULT: PASS");
        else $display("TB RESULT: FAIL");
        $finish;
    end

    initial begin
        #(64'd400_000_000);
        $display("TB ERROR: global timeout"); $display("TB RESULT: FAIL"); $finish;
    end
endmodule
