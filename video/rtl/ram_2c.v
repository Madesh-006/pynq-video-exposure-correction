`timescale 1ns / 1ps
//simple dual port ram with two clocks: write on wclk, read on rclk (1 clock read latency)
//used where the reader lives in another clock domain (lut readback over axi-lite)

module ram_2c #(parameter WIDTH = 32, DEPTH = 256)
(
    input wclk,
    input we,
    input [$clog2(DEPTH)-1:0] waddr,
    input [WIDTH-1:0] wdata,
    input rclk,
    input re,
    input [$clog2(DEPTH)-1:0] raddr,
    output reg [WIDTH-1:0] rdata
);
    (* ram_style = "block" *) reg [WIDTH-1:0] mem [0:DEPTH-1];

    always @(posedge wclk)
        if (we) mem[waddr] <= wdata;

    always @(posedge rclk)
        if (re) rdata <= mem[raddr];
endmodule
