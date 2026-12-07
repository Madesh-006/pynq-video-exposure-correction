`timescale 1ns / 1ps
//mitchell log2 for 16 bit unsigned
//out = 32 bit, [31:16] = position of leading one (integer part), [15:0] = bits below the leading one (fraction)
//valid_out = 0 when data is 0 (log of 0 doesnt exist), log_val is forced to 0 then (no x anymore)

module log_16 #(parameter bit_width = 16)
(
    input [bit_width-1:0] data,
    output reg [2*bit_width-1:0] log_val,
    output valid_out
);
    wire [1:0] pos0, pos1, pos2, pos3;
    wire [2:0] pos_1_1, pos_1_2;
    wire [3:0] pos;
    wire valid0, valid1, valid2, valid3, valid1_1, valid1_2;
    reg  [bit_width-1:0] fraction;

    lod_4 l4_0(.data1(data[15:12]), .pos(pos0), .valid(valid0));
    lod_4 l4_1(.data1(data[11:8]),  .pos(pos1), .valid(valid1));
    lod_4 l4_2(.data1(data[7:4]),   .pos(pos2), .valid(valid2));
    lod_4 l4_3(.data1(data[3:0]),   .pos(pos3), .valid(valid3));

    lod_8 #(1) l8_0(.pos0(pos0), .pos1(pos1), .valid0(valid0), .valid1(valid1), .pos(pos_1_1), .valid(valid1_1));
    lod_8 #(1) l8_1(.pos0(pos2), .pos1(pos3), .valid0(valid2), .valid1(valid3), .pos(pos_1_2), .valid(valid1_2));
    lod_8 #(2) l8_2(.pos0(pos_1_1), .pos1(pos_1_2), .valid0(valid1_1), .valid1(valid1_2), .pos(pos), .valid(valid_out));

    always @(*) begin
        //shift the leading one out, left align what is left
        //(same thing the old case statement did, just shorter)
        fraction = data << (16 - pos);

        if (valid_out) begin
            log_val[2*bit_width-1:bit_width] = {12'b0, pos};
            log_val[bit_width-1:0]           = fraction;
        end
        else
            log_val = 32'd0;
    end
endmodule
