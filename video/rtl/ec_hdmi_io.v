`timescale 1ns / 1ps
//hdmi (dvi2rgb -> rgb2dvi) front/back end of ec_core, pixel clock domain, no buffering at all
//
//  d0  input registers (data, de, hsync, vsync)
//  d1  second stage: now we know if the next pixel is still active -> eol = de1 & !de0
//      sof = first active pixel after a vsync edge, eof pulse = first vsync edge after active video
//      (the stats engine then runs in the vertical blanking, the next frame uses the new table)
//  core: CORE_LAT clocks, de travels as valid, hsync / vsync go through a matching delay line
//total pixel latency in -> out = 2 + CORE_LAT clocks (7 pixel clocks = 94 ns at 74.25 MHz)
//
//digilent dvi2rgb / rgb2dvi pack pixels as {r, b, g}; the core works on {r, g, b}.

module ec_hdmi_io #(parameter CORE_LAT = 5)
(
    input pclk,
    input prst,
    input [23:0] in_rbg,
    input in_de,
    input in_hs,
    input in_vs,
    output [23:0] out_rbg,
    output out_de,
    output out_hs,
    output out_vs,
    //core
    output c_valid,
    output c_sof,
    output c_eol,
    output [23:0] c_rgb,
    output reg c_eof,
    input c_out_valid,
    input [23:0] c_out_rgb
);
    reg [23:0] rbg0, rbg1;
    reg de0, de1, hs0, hs1, vs0, vs1, vs_prev;
    reg sof_pend, active;

    always @(posedge pclk) begin
        rbg0 <= in_rbg; rbg1 <= rbg0;
        hs0  <= in_hs;  hs1  <= hs0;
        vs0  <= in_vs;  vs1  <= vs0;
        if (prst) begin
            de0 <= 1'b0; de1 <= 1'b0; vs_prev <= 1'b0;
            sof_pend <= 1'b0; active <= 1'b0; c_eof <= 1'b0;
        end
        else begin
            de0 <= in_de;
            de1 <= de0;
            vs_prev <= vs1;
            c_eof <= 1'b0;
            if (vs1 != vs_prev) begin
                sof_pend <= 1'b1;
                if (active) begin
                    c_eof  <= 1'b1;
                    active <= 1'b0;
                end
            end
            else if (de1) begin
                sof_pend <= 1'b0;
                active   <= 1'b1;
            end
        end
    end

    assign c_valid = de1;
    assign c_sof   = de1 & sof_pend;
    assign c_eol   = de1 & !de0;
    assign c_rgb   = {rbg1[23:16], rbg1[7:0], rbg1[15:8]};

    //syncs follow the pixel through the core
    reg [CORE_LAT-1:0] hs_d, vs_d;
    always @(posedge pclk) begin
        hs_d <= {hs_d[CORE_LAT-2:0], hs1};
        vs_d <= {vs_d[CORE_LAT-2:0], vs1};
    end
    assign out_hs  = hs_d[CORE_LAT-1];
    assign out_vs  = vs_d[CORE_LAT-1];
    assign out_de  = c_out_valid;
    assign out_rbg = c_out_valid ? {c_out_rgb[23:16], c_out_rgb[7:0], c_out_rgb[15:8]} : 24'd0;
endmodule
