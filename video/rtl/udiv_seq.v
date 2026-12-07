`timescale 1ns / 1ps
//unsigned sequential divider, restoring, 1 quotient bit per clock: quot = floor(num / den)
//start (one clock, num/den valid) -> done pulses NW clocks later, quot valid on that clock and held after
//den = 0 gives quot = all ones (the caller never does that, it is just defined)

module udiv_seq #(parameter NW = 25, DW = 14)
(
    input clk,
    input rst,
    input start,
    input [NW-1:0] num,
    input [DW-1:0] den,
    output reg done,
    output reg [NW-1:0] quot
);
    reg busy;
    reg [DW:0] rem;
    reg [DW-1:0] dd;
    reg [5:0] cnt;

    wire [DW:0] sh = {rem[DW-1:0], quot[NW-1]};   //remainder shifted, next numerator bit in
    wire ge = (sh >= {1'b0, dd});

    always @(posedge clk) begin
        if (rst) begin
            busy <= 1'b0;
            done <= 1'b0;
        end
        else begin
            done <= 1'b0;
            if (start) begin
                busy <= 1'b1;
                rem  <= 0;
                dd   <= den;
                quot <= num;                         //numerator shifts out of the top, quotient in at the bottom
                cnt  <= NW;
            end
            else if (busy) begin
                rem  <= ge ? (sh - {1'b0, dd}) : sh;
                quot <= {quot[NW-2:0], ge};
                cnt  <= cnt - 1'b1;
                if (cnt == 6'd1) begin
                    busy <= 1'b0;
                    done <= 1'b1;
                end
            end
        end
    end
endmodule
