`timescale 1ns / 1ps
//central fsm. one frame goes through these states:
//
//  CLEAR     walk 0..255, zero the histogram ram (also resets min/max/cum in the top)
//  HIST      pix_ready=1, counting pixels. leaves when the pixel with pix_last is accepted
//  DRAIN     1 clock so the last read-modify-write lands in the ram before we read it back
//  MINMAX    sweep bins 0..255 -> min/max. leaves when the LAST bin has been compared (mm_done)
//  WEIGHT    sweep bins 0..255 through the weight pipeline, running sum -> cum ram. leaves on w_done
//  CDF_RD    read cum[bin]
//  CDF_REQ   cum[bin] is on the ram output now -> pulse div_req
//  CDF_WAIT  wait for div_ack (cdf of this bin) -> pushed into the transform pipeline by the top.
//            then next bin. (RD->REQ->WAIT = 1+1+18 = 20 clocks per bin)
//  TF_DRAIN  wait until bin 255 comes out of the transform pipeline into the lut ram (tf_done)
//  OUT_RD    read lut[bin]
//  OUT_SEND  lut_valid=1 until lut_ready (valid/ready handshake). after bin 255 -> CLEAR
//
//why only some places have handshakes:
//  - the pipelines (weight, transform) have fixed latency and nothing can stall them -> only a valid bit
//    travels with the data, and this fsm waits for the valid of the LAST bin coming out. so changing the
//    pipeline depth doesnt need any change in here
//  - divider takes a while -> req/ack
//  - pixel in -> valid/ready (pix_ready low while we are busy processing, upstream has to wait)
//  - lut out  -> valid/ready (downstream may be slow)

module exposure_ctrl
(
    input clk,
    input rst,
    //from datapath
    input pix_fire_last,    //last pixel of the frame was accepted this clock
    input mm_done,
    input w_done,
    input div_ack,
    input tf_done,
    input lut_ready,
    //to datapath
    output reg [8:0] bin,   //9 bits: bin[8]=1 means "all 256 reads issued"
    output clear_en,
    output mm_rd,
    output w_rd,
    output cdf_rd,
    output div_req,
    output out_rd,
    //interface
    output pix_ready,
    output lut_valid,
    output lut_last,
    output frame_done,
    output busy
);
    localparam S_CLEAR    = 4'd0,
               S_HIST     = 4'd1,
               S_DRAIN    = 4'd2,
               S_MINMAX   = 4'd3,
               S_WEIGHT   = 4'd4,
               S_CDF_RD   = 4'd5,
               S_CDF_REQ  = 4'd6,
               S_CDF_WAIT = 4'd7,
               S_TF_DRAIN = 4'd8,
               S_OUT_RD   = 4'd9,
               S_OUT_SEND = 4'd10;

    reg [3:0] state;

    wire bin_is_255 = (bin[7:0] == 8'd255);

    assign clear_en  = (state == S_CLEAR);
    assign mm_rd     = (state == S_MINMAX) && !bin[8];
    assign w_rd      = (state == S_WEIGHT) && !bin[8];
    assign cdf_rd    = (state == S_CDF_RD);
    assign div_req   = (state == S_CDF_REQ);
    assign out_rd    = (state == S_OUT_RD);
    assign pix_ready = (state == S_HIST);
    assign lut_valid = (state == S_OUT_SEND);
    assign lut_last  = bin_is_255;
    assign frame_done = lut_valid && lut_ready && bin_is_255;
    assign busy      = (state != S_HIST);

    always @(posedge clk) begin
        if (rst) begin
            state <= S_CLEAR;
            bin   <= 9'd0;
        end
        else begin
            case (state)
                S_CLEAR: begin
                    if (bin_is_255) begin
                        bin   <= 9'd0;
                        state <= S_HIST;
                    end
                    else bin <= bin + 1'b1;
                end

                S_HIST: begin
                    if (pix_fire_last) state <= S_DRAIN;
                end

                S_DRAIN: begin
                    bin   <= 9'd0;
                    state <= S_MINMAX;
                end

                S_MINMAX: begin
                    if (!bin[8]) bin <= bin + 1'b1;     //issue 0..255, then hold at 256
                    if (mm_done) begin
                        bin   <= 9'd0;
                        state <= S_WEIGHT;
                    end
                end

                S_WEIGHT: begin
                    if (!bin[8]) bin <= bin + 1'b1;
                    if (w_done) begin
                        bin   <= 9'd0;
                        state <= S_CDF_RD;
                    end
                end

                S_CDF_RD:  state <= S_CDF_REQ;
                S_CDF_REQ: state <= S_CDF_WAIT;

                S_CDF_WAIT: begin
                    if (div_ack) begin
                        if (bin_is_255) state <= S_TF_DRAIN;
                        else begin
                            bin   <= bin + 1'b1;
                            state <= S_CDF_RD;
                        end
                    end
                end

                S_TF_DRAIN: begin
                    if (tf_done) begin
                        bin   <= 9'd0;
                        state <= S_OUT_RD;
                    end
                end

                S_OUT_RD: state <= S_OUT_SEND;

                S_OUT_SEND: begin
                    if (lut_ready) begin
                        if (bin_is_255) begin
                            bin   <= 9'd0;
                            state <= S_CLEAR;
                        end
                        else begin
                            bin   <= bin + 1'b1;
                            state <= S_OUT_RD;
                        end
                    end
                end

                default: state <= S_CLEAR;
            endcase
        end
    end
endmodule
