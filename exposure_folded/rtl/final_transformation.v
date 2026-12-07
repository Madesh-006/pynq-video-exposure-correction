`timescale 1ns / 1ps
//T = 256^cdf * T_l^(1-cdf)   (q16.16 out), all in log domain, 4 stage pipeline, one heavy op per stage:
//  stage1 : log(T_l)   , (1-cdf) , cdf<<3
//  stage2 : (1-cdf) * log(T_l)                  <- multiplier
//  stage3 : antilog(cdf<<3) , antilog(stage2)   <- 2 barrel shifters
//  stage4 : product of the two antilogs         <- multiplier
//T_l is the plain intensity (0..255) like data.mem had, NOT q8.8
//valid + addr travel with the data, no ready. latency = 4 clocks
//bin 0 is forced to 0 (log of 0 doesnt exist). bin 255 comes out as 256.0 by itself because cdf = 1.0 there
//cdf_l is 17 bits (0..65536 = 0.0..1.0)

module final_transformation
(
    input clk,
    input rst,
    input valid_in,
    input [7:0] addr_in,
    input [15:0] T_l,
    input [16:0] cdf_l,
    output reg valid_out,
    output reg [7:0] addr_out,
    output reg [31:0] transformed_val
);
    //stage 1
    wire [31:0] lg_T;
    wire v_T;
    log_16 L0(.data(T_l), .log_val(lg_T), .valid_out(v_T));

    reg v1;
    reg [7:0] a1;
    reg [31:0] r1_logT, r1_k;
    reg [16:0] r1_1mc;

    always @(posedge clk) begin
        if (rst) v1 <= 1'b0;
        else     v1 <= valid_in;
        a1     <= addr_in;
        r1_logT <= lg_T;
        r1_1mc  <= 17'h10000 - cdf_l;
        r1_k    <= {12'd0, cdf_l, 3'b000};     //cdf<<3
    end

    //stage 2
    wire [63:0] p1 = r1_1mc * r1_logT;
    reg v2;
    reg [7:0] a2;
    reg [31:0] r2_k, r2_inter;

    always @(posedge clk) begin
        if (rst) v2 <= 1'b0;
        else     v2 <= v1;
        a2       <= a1;
        r2_k     <= r1_k;
        r2_inter <= p1[47:16];
    end

    //stage 3
    wire [31:0] anti_k, anti_i;
    antilog_calc A0(.log_val(r2_k),     .antilog_val(anti_k));
    antilog_calc A1(.log_val(r2_inter), .antilog_val(anti_i));
    reg v3;
    reg [7:0] a3;
    reg [31:0] r3_ak, r3_ai;

    always @(posedge clk) begin
        if (rst) v3 <= 1'b0;
        else     v3 <= v2;
        a3    <= a2;
        r3_ak <= anti_k;
        r3_ai <= anti_i;
    end

    //stage 4
    wire [63:0] p2 = r3_ak * r3_ai;

    always @(posedge clk) begin
        if (rst) valid_out <= 1'b0;
        else     valid_out <= v3;
        addr_out        <= a3;
        transformed_val <= (a3 == 8'd0) ? 32'd0 : p2[47:16];
    end
endmodule
