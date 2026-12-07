`timescale 1ns / 1ps
//preview tap for the ethernet: corrected video, 2x2 box average (1280x720 -> 640x360), yuyv,
//axi-stream (pixel clock domain, an async fifo in the block design brings it to the dma)
//
//  horizontal: pixel pairs summed (9 bit / channel)
//  vertical:   even lines park their pair sums in a line ram, odd lines add them -> (sum + 2) >> 2
//  then ec_rgb2yuv and two preview pixels -> one yuyv beat (u, v = rounded mean, like ec_axis)
//one frame per request (req pulse = PREVIEW register write): the next frame that starts after the
//request is sent completely, tlast on its last beat, then nothing until the next request. so the ps
//only ever gets whole frames, at whatever rate it can take them. the video never waits: if the fifo
//is full a beat is dropped and counted (st_drops), tlast still ends the frame.

module ec_preview #(parameter XW = 12)
(
    input clk,
    input rst,
    input req,
    input [XW-1:0] cfg_width,        //full resolution
    input [XW-1:0] cfg_height,
    input in_valid,
    input in_sof,
    input in_eol,
    input [23:0] in_rgb,
    output reg [31:0] m_tdata,
    output reg m_tvalid,
    input m_tready,
    output reg m_tlast,
    output reg [31:0] st_frames,
    output reg [31:0] st_drops
);
    //position
    reg [XW-1:0] x, y;
    wire [XW-1:0] xc = in_sof ? 0 : x;
    wire [XW-1:0] yc = in_sof ? 0 : y;
    always @(posedge clk) begin
        if (rst) begin
            x <= 0; y <= 0;
        end
        else if (in_valid) begin
            x <= in_eol ? 0 : xc + 1'b1;
            y <= in_eol ? yc + 1'b1 : yc;
        end
    end

    //frame gating
    reg armed, sending;
    always @(posedge clk) begin
        if (rst) begin
            armed <= 1'b0;
            sending <= 1'b0;
        end
        else begin
            if (req) armed <= 1'b1;
            if (in_valid && in_sof && armed) begin
                sending <= 1'b1;
                armed   <= 1'b0;
            end
            else if (m_tvalid && m_tlast) sending <= 1'b0;
        end
    end

    //horizontal pair sum
    reg [23:0] left;
    reg h_v;
    reg [26:0] h_sum;              //3 x 9 bit
    reg [XW-2:0] h_x;
    reg h_odd_line, h_last_line;
    always @(posedge clk) begin
        if (rst) h_v <= 1'b0;
        else     h_v <= in_valid && xc[0] && sending;     //sending is already set at x = 1 of the sof line
        if (in_valid && !xc[0]) left <= in_rgb;
        h_sum <= {{1'b0, left[23:16]} + in_rgb[23:16], {1'b0, left[15:8]} + in_rgb[15:8],
                  {1'b0, left[7:0]} + in_rgb[7:0]};
        h_x <= xc[XW-1:1];
        h_odd_line  <= yc[0];
        h_last_line <= (yc == cfg_height - 1);
    end

    //line ram: even line writes, odd line reads (same address one line later)
    reg [26:0] lbuf [0:(1 << (XW-1)) - 1];
    reg [26:0] l_q;
    always @(posedge clk) begin
        if (h_v && !h_odd_line) lbuf[h_x] <= h_sum;
        l_q <= lbuf[h_x];
    end
    reg v_v, v_last;
    reg [26:0] h_sum_d;
    reg [XW-2:0] v_x;
    always @(posedge clk) begin
        if (rst) v_v <= 1'b0;
        else     v_v <= h_v && h_odd_line;
        h_sum_d <= h_sum;
        v_x     <= h_x;
        v_last  <= h_last_line && (h_x == cfg_width[XW-1:1] - 1);
    end
    wire [9:0] sr = l_q[26:18] + h_sum_d[26:18] + 2'd2;
    wire [9:0] sg = l_q[17:9]  + h_sum_d[17:9]  + 2'd2;
    wire [9:0] sb = l_q[8:0]   + h_sum_d[8:0]   + 2'd2;
    wire [23:0] p_rgb = {sr[9:2], sg[9:2], sb[9:2]};

    //rgb -> yuv (3 clocks), pair up
    wire [23:0] p_yuv;
    ec_rgb2yuv u_c(.clk(clk), .rgb(p_rgb), .yuv(p_yuv));
    reg c1, c2, c3, l1, l2, l3;
    always @(posedge clk) begin
        if (rst) begin
            c1 <= 1'b0; c2 <= 1'b0; c3 <= 1'b0;
        end
        else begin
            c1 <= v_v; c2 <= c1; c3 <= c2;
        end
        l1 <= v_last; l2 <= l1; l3 <= l2;
    end

    reg pend;
    reg [23:0] p0;
    wire [8:0] u_avg = p0[15:8] + p_yuv[15:8] + 1'b1;
    wire [8:0] v_avg = p0[7:0]  + p_yuv[7:0]  + 1'b1;
    always @(posedge clk) begin
        if (rst) begin
            pend <= 1'b0; m_tvalid <= 1'b0; m_tlast <= 1'b0;
            st_frames <= 0; st_drops <= 0;
        end
        else begin
            if (m_tvalid && m_tready) m_tvalid <= 1'b0;
            if (c3) begin
                if (!pend) begin
                    pend <= 1'b1;
                    p0   <= p_yuv;
                end
                else begin
                    pend <= 1'b0;
                    if (m_tvalid && !m_tready) st_drops <= st_drops + 1'b1;   //previous beat still waiting
                    m_tvalid <= 1'b1;
                    m_tdata  <= {v_avg[8:1], p_yuv[23:16], u_avg[8:1], p0[23:16]};
                    m_tlast  <= l3;
                    if (l3) st_frames <= st_frames + 1'b1;
                end
            end
        end
    end
endmodule
