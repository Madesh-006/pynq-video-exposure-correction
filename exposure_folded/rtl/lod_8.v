`timescale 1ns / 1ps
//combines two lower level lods (pos0 = upper half, pos1 = lower half)
//WIDTH=1 -> 4bit lods in, 8bit out ; WIDTH=2 -> 8bit lods in, 16bit out

module lod_8 #(parameter WIDTH = 1)
(
    input [WIDTH:0] pos0, pos1,
    input valid0, valid1,
    output reg [WIDTH+1:0] pos,
    output valid
);
    assign valid = valid0 | valid1;

    always @(*) begin
        if (valid0)
            pos = {1'b1, pos0};
        else if (valid1)
            pos = {1'b0, pos1};
        else
            pos = {(WIDTH+2){1'b0}};   //was 4'bx
    end
endmodule
