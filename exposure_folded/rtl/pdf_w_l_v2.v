`timescale 1ns / 1ps
//weighted pdf, one bin per cycle, 3 stage pipeline. pdf_w = max * sqrt((pdf-min)/(max-min)) in log domain:
//  log(max) + 0.5*log(pdf-min) - 0.5*log(max-min)  -> antilog -> >>4
//stage1 : 3 logs
//stage2 : add / sub
//stage3 : antilog
//valid + addr travel with the data (no ready, nothing in here can stall). latency = 3 clocks
//pdf_max / pdf_min must stay constant while bins are flowing (they do, fsm only sweeps after minmax is done)
//if pdf == min (or max==min) the weight is 0
//data regs have no reset, valid bit is enough (less area, and nobody looks at data when valid=0)

module pdf_w_l_v2
(
    input clk,
    input rst,
    input valid_in,
    input [7:0] addr_in,
    input [15:0] pdf_max,
    input [15:0] pdf_min,
    input [15:0] pdf_l,
    output reg valid_out,
    output reg [7:0] addr_out,
    output reg [31:0] pdf_w
);
    wire [15:0] d_maxmin = (pdf_max > pdf_min) ? (pdf_max - pdf_min) : 16'd0;
    wire [15:0] d_lmin   = (pdf_l   > pdf_min) ? (pdf_l   - pdf_min) : 16'd0;

    wire [31:0] lg_maxmin, lg_lmin, lg_max;
    wire v_maxmin, v_lmin, v_max;

    log_16 L0(.data(d_maxmin), .log_val(lg_maxmin), .valid_out(v_maxmin));
    log_16 L1(.data(d_lmin),   .log_val(lg_lmin),   .valid_out(v_lmin));
    log_16 L2(.data(pdf_max),  .log_val(lg_max),    .valid_out(v_max));

    //stage 1
    reg v1, ok1;
    reg [7:0] a1;
    reg [31:0] r1_max, r1_lmin, r1_maxmin;

    always @(posedge clk) begin
        if (rst) v1 <= 1'b0;
        else     v1 <= valid_in;
        a1        <= addr_in;
        ok1       <= v_maxmin & v_lmin & v_max;
        r1_max    <= lg_max;
        r1_lmin   <= lg_lmin;
        r1_maxmin <= lg_maxmin;
    end

    //stage 2
    reg v2, ok2;
    reg [7:0] a2;
    reg [31:0] res2;

    always @(posedge clk) begin
        if (rst) v2 <= 1'b0;
        else     v2 <= v1;
        a2   <= a1;
        ok2  <= ok1;
        res2 <= (r1_max + (r1_lmin >> 1)) - (r1_maxmin >> 1);
    end

    //stage 3
    wire [31:0] anti;
    antilog_calc A1(.log_val(res2), .antilog_val(anti));

    always @(posedge clk) begin
        if (rst) valid_out <= 1'b0;
        else     valid_out <= v2;
        addr_out <= a2;
        pdf_w    <= ok2 ? (anti >> 4) : 32'd0;   //>>4 so the sum of 256 of them still fits in 32 bit
    end
endmodule
