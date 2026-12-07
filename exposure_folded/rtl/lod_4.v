`timescale 1ns / 1ps
//leading one detector for 4 bits
//old version gave 2'bx when input was all zero -> removed, x kills atpg and hides bugs
//valid tells u if there was any 1 at all

module lod_4
(
    input [3:0] data1,
    output reg [1:0] pos,
    output valid
);
    wire valid1 = data1[3] | data1[2];
    wire valid0 = data1[1] | data1[0];
    assign valid = valid0 | valid1;

    always @(*) begin
        if (valid1)
            pos = {1'b1, data1[3]};
        else if (valid0)
            pos = {1'b0, data1[1]};
        else
            pos = 2'b00;   //was 2'bx
    end
endmodule
