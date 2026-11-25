// tb_bist.sv -- runs the FPGA BIST wrapper (Xilinx PHY, UNISIM) against the DRAM model (xsim).
`timescale 1ns/1ps
module tb_bist;
    localparam integer TCK = 7500;
    reg clk = 0, clk270 = 0, refclk = 0, rst_n = 0;
    always #(TCK/2000.0) clk = ~clk;
    always @(clk) clk270 <= #(TCK*0.75/1000.0) clk;
    always #2.5 refclk = ~refclk;
    wire init_done, err; wire [7:0] pass_cnt;
    wire ck_p, ck_n, cs_n, stb; wire [15:0] db; wire [1:0] dqs_p, dqs_n;
    pulldown (dqs_p[0]); pulldown (dqs_p[1]); pullup (dqs_n[0]); pullup (dqs_n[1]);
    rpc_bist_xil7 #(.TCK_PS(TCK), .CL(3), .NW(256)) dut (.clk(clk), .clk270(clk270), .refclk200(refclk), .rst_n(rst_n),
        .init_done(init_done), .err(err), .pass_cnt(pass_cnt), .rpc_clk_p(ck_p), .rpc_clk_n(ck_n), .rpc_cs_n(cs_n),
        .rpc_stb(stb), .rpc_db(db), .rpc_dqs_p(dqs_p), .rpc_dqs_n(dqs_n));
    rpc_dram_model #(.TCK_PS(TCK), .TDQSCK_PS(5000)) mem (.clk_p(ck_p), .clk_n(ck_n), .cs_n(cs_n), .stb(stb),
        .db(db), .dqs_p(dqs_p), .dqs_n(dqs_n));
    initial begin
        #100 rst_n = 1;
        wait (pass_cnt == 3 || err);
        $display("BIST: pass_cnt=%0d err=%0d model_errors=%0d", pass_cnt, err, mem.errors);
        mem.report();
        if (!err && mem.errors == 0) $display("TB RESULT: PASS"); else $display("TB RESULT: FAIL");
        $finish;
    end
    initial begin #5000000; $display("BIST timeout pass_cnt=%0d", pass_cnt); $display("TB RESULT: FAIL"); $finish; end
endmodule
