`timescale 1ns / 1ps
//mitchell antilog : 2^(int.frac) ~ (1+frac) << int
//output is q16.16 (value * 65536). pure combinational

module antilog_calc #(parameter bit_width = 16)
(
    input [2*bit_width-1:0] log_val,
    output reg [2*bit_width-1:0] antilog_val
);
    reg [2*bit_width-1:0] frac_part;
    wire [bit_width-1:0] int_part = log_val[2*bit_width-1:bit_width];

    always @(*) begin
        frac_part   = 32'h0001_0000 + {16'b0, log_val[bit_width-1:0]};
        antilog_val = frac_part << int_part;
    end
endmodule
