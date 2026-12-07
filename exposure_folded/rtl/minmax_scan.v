`timescale 1ns / 1ps
//replaces the two 255-comparator trees. bins come in one per cycle, 2 comparators + 2 regs
//init=1 (fsm is in clear state) resets min/max, valid=1 means data is a real bin value this cycle

module minmax_scan
(
    input clk,
    input init,
    input valid,
    input [15:0] data,
    output reg [15:0] pdf_max,
    output reg [15:0] pdf_min
);
    always @(posedge clk) begin
        if (init) begin
            pdf_max <= 16'd0;
            pdf_min <= 16'hFFFF;
        end
        else if (valid) begin
            if (data > pdf_max) pdf_max <= data;
            if (data < pdf_min) pdf_min <= data;
        end
    end
endmodule
