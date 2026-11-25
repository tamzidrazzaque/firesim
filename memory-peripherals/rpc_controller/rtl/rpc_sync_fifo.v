// rpc_sync_fifo.v -- simple synchronous FIFO, first-word-fall-through (FWFT).
// Registers-based (small depths) ; synthesizable Verilog-2005.
`timescale 1ns/1ps
module rpc_sync_fifo #(
    parameter W  = 8,
    parameter AW = 2               // depth = 2**AW
) (
    input  wire          clk,
    input  wire          rst_n,
    input  wire          push,
    input  wire [W-1:0]  din,
    output wire          full,
    input  wire          pop,
    output wire [W-1:0]  dout,
    output wire          empty,
    output reg  [AW:0]   count
);
    localparam D = (1 << AW);
    reg [W-1:0] mem [0:D-1];
    reg [AW-1:0] wp, rp;
    assign full  = (count == D);
    assign empty = (count == 0);
    assign dout  = mem[rp];
    wire do_push = push & ~full;
    wire do_pop  = pop & ~empty;
    always @(posedge clk) if (do_push) mem[wp] <= din;
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            wp <= 0; rp <= 0; count <= 0;
        end else begin
            if (do_push) wp <= wp + 1'b1;
            if (do_pop)  rp <= rp + 1'b1;
            count <= count + {{AW{1'b0}},do_push} - {{AW{1'b0}},do_pop};
        end
    end
endmodule
