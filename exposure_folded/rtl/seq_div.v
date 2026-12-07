`timescale 1ns / 1ps
//sequential divider, 1 bit per clock. replaces the 255 combinational 64/32 dividers in CDF.sv
//quot = floor(num * 65536 / den)  -> q0.16 cdf, 17 bits because num==den gives exactly 65536 (cdf = 1.0)
//(old CDF.sv kept only 16 bits so 1.0 wrapped around to 0)
//needs num <= den (cum sum <= total, always true here)
//den = 0 (all weights zero -> flat histogram) is treated as 1 so it doesnt hang, quot = 0 then
//
//handshake: pulse req (with num/den valid) -> ack pulses 18 clocks later, quot valid on that clock
//1st iteration = integer bit, next 16 = fraction bits -> 17 iterations
//todo: radix-4 (2 bits/clk) if 18 clocks per bin is too slow

module seq_div
(
    input clk,
    input rst,
    input req,
    input [31:0] num,
    input [31:0] den,
    output reg ack,
    output reg [16:0] quot
);
    reg busy, first;
    reg [4:0] cnt;
    reg [32:0] rem;
    reg [31:0] dd;

    wire [32:0] base = first ? rem : {rem[31:0], 1'b0};
    wire ge = (base >= {1'b0, dd});

    always @(posedge clk) begin
        if (rst) begin
            busy  <= 1'b0;
            ack   <= 1'b0;
            first <= 1'b0;
            cnt   <= 5'd0;
        end
        else begin
            ack <= 1'b0;
            if (req && !busy) begin
                busy  <= 1'b1;
                first <= 1'b1;
                cnt   <= 5'd0;
                rem   <= {1'b0, num};
                dd    <= (den == 32'd0) ? 32'd1 : den;
                quot  <= 17'd0;
            end
            else if (busy) begin
                first <= 1'b0;
                rem   <= ge ? (base - {1'b0, dd}) : base;
                quot  <= {quot[15:0], ge};
                cnt   <= cnt + 1'b1;
                if (cnt == 5'd16) begin
                    busy <= 1'b0;
                    ack  <= 1'b1;
                end
            end
        end
    end
endmodule
