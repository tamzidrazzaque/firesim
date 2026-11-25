// rpc_async_fifo.v -- dual-clock FIFO with Gray-coded pointers (Cummings style).
// Used by the PHY to move DQS-captured read beats into the controller clock domain.
// The write clock may be a gated/strobe clock (DQS): pointers are updated on its edges only,
// and the read side sees the final pointer value through a 2-flop synchronizer.
`timescale 1ns/1ps
module rpc_async_fifo #(
    parameter W  = 16,
    parameter AW = 3
) (
    input  wire          wclk,
    input  wire          wrst_n,
    input  wire          wen,
    input  wire [W-1:0]  wdata,
    output wire          wfull,
    input  wire          rclk,
    input  wire          rrst_n,
    input  wire          ren,
    output wire [W-1:0]  rdata,
    output wire          rempty
);
    localparam D = (1 << AW);
    reg [W-1:0] mem [0:D-1];
    reg [AW:0] wbin, wgray, rbin, rgray;
    (* ASYNC_REG = "TRUE" *) reg [AW:0] rgray_w1, rgray_w2;
    (* ASYNC_REG = "TRUE" *) reg [AW:0] wgray_r1, wgray_r2;

    wire [AW:0] wbin_n  = wbin + {{AW{1'b0}}, (wen & ~wfull)};
    wire [AW:0] wgray_n = (wbin_n >> 1) ^ wbin_n;
    wire [AW:0] rbin_n  = rbin + {{AW{1'b0}}, (ren & ~rempty)};
    wire [AW:0] rgray_n = (rbin_n >> 1) ^ rbin_n;

    always @(posedge wclk) if (wen & ~wfull) mem[wbin[AW-1:0]] <= wdata;

    always @(posedge wclk or negedge wrst_n)
        if (!wrst_n) begin wbin <= 0; wgray <= 0; end
        else begin wbin <= wbin_n; wgray <= wgray_n; end
    always @(posedge wclk or negedge wrst_n)
        if (!wrst_n) begin rgray_w1 <= 0; rgray_w2 <= 0; end
        else begin rgray_w1 <= rgray; rgray_w2 <= rgray_w1; end
    assign wfull = (wgray == {~rgray_w2[AW:AW-1], rgray_w2[AW-2:0]});

    always @(posedge rclk or negedge rrst_n)
        if (!rrst_n) begin rbin <= 0; rgray <= 0; end
        else begin rbin <= rbin_n; rgray <= rgray_n; end
    always @(posedge rclk or negedge rrst_n)
        if (!rrst_n) begin wgray_r1 <= 0; wgray_r2 <= 0; end
        else begin wgray_r1 <= wgray; wgray_r2 <= wgray_r1; end
    assign rempty = (rgray == wgray_r2);
    assign rdata  = mem[rbin[AW-1:0]];
endmodule
