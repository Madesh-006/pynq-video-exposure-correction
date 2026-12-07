`timescale 1ns / 1ps
//simple 1 read 1 write synchronous ram (behavioural)
//no reset on purpose, a real macro wont have one -> the fsm clears it when needed
//read is "read first": if u read and write the same addr in the same cycle u get the OLD data
//(the histogram bypass logic in hist_unit exists because of this)
//rdata only changes when re=1, so it holds its value while idle
//for asic: swap this with the memory compiler macro, mbist wrapper goes around it

module sram_1r1w #(parameter WIDTH = 16, DEPTH = 256)
(
    input clk,
    input we,
    input [$clog2(DEPTH)-1:0] waddr,
    input [WIDTH-1:0] wdata,
    input re,
    input [$clog2(DEPTH)-1:0] raddr,
    output reg [WIDTH-1:0] rdata
);
    reg [WIDTH-1:0] mem [0:DEPTH-1];

    always @(posedge clk) begin
        if (we) mem[waddr] <= wdata;
        if (re) rdata <= mem[raddr];
    end
endmodule
