`timescale 1ns / 1ps
//bt.601 full range (jpeg) colour conversion, fixed point x16384, 3 stage pipelines, 1 pixel / clock
//the python model (video/model/ec_model.py yuv_to_rgb / rgb_to_yuv) does the exact same integer math
//
//  yuv -> rgb   R = Y + ((22970*(V-128) + 8192) >>> 14)
//               G = Y - ((5638*(U-128) + 11700*(V-128) + 8192) >>> 14)
//               B = Y + ((29032*(U-128) + 8192) >>> 14)
//  rgb -> yuv   Y = (4899 R + 9617 G + 1868 B + 8192) >> 14
//               U = ((-2765 R - 5427 G + 8192 B + 8192) >>> 14) + 128
//               V = ((8192 R - 6860 G - 1332 B + 8192) >>> 14) + 128
//all results clipped to 0..255

module ec_yuv2rgb
(
    input clk,
    input [23:0] yuv,          //{y,u,v}
    output reg [23:0] rgb      //{r,g,b}, 3 clocks later
);
    //clip to 0..255 (separate wires, not a function called 3x in one concatenation: xsim mishandles that)
    function automatic [7:0] clip(input signed [15:0] x);
        clip = (x < 16'sd0) ? 8'd0 : (x > 16'sd255) ? 8'd255 : x[7:0];
    endfunction

    //1: products
    wire signed [9:0] du = $signed({2'b00, yuv[15:8]}) - 10'sd128;
    wire signed [9:0] dv = $signed({2'b00, yuv[7:0]})  - 10'sd128;
    reg signed [24:0] pr, pg1, pg2, pb;
    reg [7:0] y1, y2;
    always @(posedge clk) begin
        y1  <= yuv[23:16];
        pr  <= 25'sd22970 * dv;
        pg1 <= 25'sd5638 * du;
        pg2 <= 25'sd11700 * dv;
        pb  <= 25'sd29032 * du;
    end
    //2: sums, rounding, shift
    reg signed [15:0] r2, g2, b2;
    always @(posedge clk) begin
        r2 <= $signed({8'd0, y1}) + ((pr + 25'sd8192) >>> 14);
        g2 <= $signed({8'd0, y1}) - ((pg1 + pg2 + 25'sd8192) >>> 14);
        b2 <= $signed({8'd0, y1}) + ((pb + 25'sd8192) >>> 14);
    end
    //3: clip
    wire [7:0] cr = clip(r2), cg = clip(g2), cb = clip(b2);
    always @(posedge clk)
        rgb <= {cr, cg, cb};
endmodule

module ec_rgb2yuv
(
    input clk,
    input [23:0] rgb,          //{r,g,b}
    output reg [23:0] yuv      //{y,u,v}, 3 clocks later
);
    function automatic [7:0] clip(input signed [15:0] x);
        clip = (x < 16'sd0) ? 8'd0 : (x > 16'sd255) ? 8'd255 : x[7:0];
    endfunction

    //1: products
    wire signed [9:0] r = {2'b00, rgb[23:16]};
    wire signed [9:0] g = {2'b00, rgb[15:8]};
    wire signed [9:0] b = {2'b00, rgb[7:0]};
    reg signed [24:0] yr, yg, yb, ur, ug, ub, vr, vg, vb;
    always @(posedge clk) begin
        yr <= 25'sd4899 * r;  yg <= 25'sd9617 * g;  yb <= 25'sd1868 * b;
        ur <= -25'sd2765 * r; ug <= -25'sd5427 * g; ub <= 25'sd8192 * b;
        vr <= 25'sd8192 * r;  vg <= -25'sd6860 * g; vb <= -25'sd1332 * b;
    end
    //2: sums, rounding, shift
    reg signed [15:0] y2, u2, v2;
    always @(posedge clk) begin
        y2 <= (yr + yg + yb + 25'sd8192) >>> 14;
        u2 <= ((ur + ug + ub + 25'sd8192) >>> 14) + 16'sd128;
        v2 <= ((vr + vg + vb + 25'sd8192) >>> 14) + 16'sd128;
    end
    //3: clip
    wire [7:0] cy = clip(y2), cu = clip(u2), cv = clip(v2);
    always @(posedge clk)
        yuv <= {cy, cu, cv};
endmodule
