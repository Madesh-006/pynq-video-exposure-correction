`timescale 1ns / 1ps
//axi-stream front/back end of ec_core for the dma path (laptop -> ps -> dma -> here -> dma -> ps)
//
//pixel formats on the 32 bit stream (little endian, same bytes the ps has in memory):
//  fmt 0  xrgb  1 pixel / beat   bytes b, g, r, x      (opencv bgra)  -> tdata = {x, r, g, b}
//  fmt 1  yuyv  2 pixels / beat  bytes y0, u, y1, v    (4:2:2)        -> tdata = {v, y1, u, y0}
//  yuyv: both pixels of a pair use the pair's u,v on the way in; on the way out u,v are the rounded
//  mean of the two pixels ((a+b+1)>>1). width must be even for yuyv.
//
//framing comes from cfg width/height (the stream has no sof/eol): sof on pixel (0,0), eol at x=w-1,
//in_eof to the core after the last pixel. tlast is ignored on the input (the dma may cut a frame in
//any number of transfers) and generated on the output every 'slice' lines (0 = once per frame),
//which is where the ps posts its receive buffers.
//
//the core never stalls, so backpressure works with credits: one credit per pixel that may be inside
//the pipeline or the output fifo. a pixel only enters the core if a credit is free, and a credit comes
//back when its beat leaves the fifo. with cfg_sync = 1 the next frame waits until the stats engine has
//finished the table of the previous one (then frame n+1 is always corrected with frame n).

module ec_axis #(parameter FIFO_AW = 6)
(
    input clk,
    input rst,
    input [31:0] s_tdata,
    input s_tvalid,
    output s_tready,
    input s_tlast,
    output [31:0] m_tdata,
    output m_tvalid,
    input m_tready,
    output m_tlast,
    //config
    input cfg_fmt,
    input cfg_sync,
    input [11:0] cfg_width,
    input [11:0] cfg_height,
    input [11:0] cfg_slice,
    //to / from the core
    output reg c_valid,
    output reg c_sof,
    output reg c_eol,
    output reg [23:0] c_rgb,
    output reg c_eof,
    input c_out_valid,
    input c_out_sof,
    input c_out_eol,
    input [23:0] c_out_rgb,
    input c_stats_busy,
    //status
    output reg [31:0] st_beats_in,
    output reg [31:0] st_beats_out
);
    localparam DEPTH = 1 << FIFO_AW;

    //------------------------------------------------------------------------ input: beat -> pixels
    reg have, half;
    reg [31:0] beat;
    reg [11:0] x, y;
    reg [FIFO_AW+1:0] credits;
    reg hold;                       //cfg_sync: waiting for the stats of the previous frame
    reg [2:0] hold_cnt;

    wire last_px = (x == cfg_width - 1) && (y == cfg_height - 1);
    wire emit = have && !hold && (credits != 0);
    wire beat_done = emit && (!cfg_fmt || half);
    assign s_tready = !have || beat_done;

    wire [7:0] y_px = half ? beat[23:16] : beat[7:0];
    wire [23:0] yuv_px = {y_px, beat[15:8], beat[31:24]};

    //the pixel goes into the core 3 clocks later for yuyv (conversion) and xrgb (matched delay)
    reg e1, e2, e3, sof1, sof2, sof3, eol1, eol2, eol3, eof1, eof2, eof3, eof4, fmt1, fmt2, fmt3;
    reg [23:0] xrgb1, xrgb2, xrgb3;
    wire [23:0] conv_rgb;
    ec_yuv2rgb u_in(.clk(clk), .yuv(yuv_px), .rgb(conv_rgb));

    always @(posedge clk) begin
        if (rst) begin
            have <= 1'b0; half <= 1'b0; x <= 0; y <= 0;
            hold <= 1'b0; hold_cnt <= 0;
            e1 <= 1'b0; e2 <= 1'b0; e3 <= 1'b0; eof1 <= 1'b0; eof2 <= 1'b0; eof3 <= 1'b0; eof4 <= 1'b0;
            c_valid <= 1'b0; c_eof <= 1'b0;
            st_beats_in <= 0;
        end
        else begin
            if (s_tvalid && s_tready) begin
                beat <= s_tdata;
                have <= 1'b1;
                half <= 1'b0;
                st_beats_in <= st_beats_in + 1'b1;
            end
            else if (beat_done) have <= 1'b0;
            else if (emit) half <= 1'b1;

            if (emit) begin
                if (x == cfg_width - 1) begin
                    x <= 0;
                    y <= (y == cfg_height - 1) ? 12'd0 : y + 1'b1;
                end
                else x <= x + 1'b1;
            end

            //sync mode: after the last pixel give the core a few clocks to start the stats,
            //then wait while the engine is busy
            if (emit && last_px && cfg_sync) begin
                hold <= 1'b1;
                hold_cnt <= 3'd7;
            end
            else if (hold) begin
                if (hold_cnt != 0) hold_cnt <= hold_cnt - 1'b1;
                else if (!c_stats_busy) hold <= 1'b0;
            end

            e1   <= emit;               e2   <= e1;      e3   <= e2;
            sof1 <= (x == 0 && y == 0); sof2 <= sof1;    sof3 <= sof2;
            eol1 <= (x == cfg_width - 1); eol2 <= eol1;  eol3 <= eol2;
            eof1 <= emit && last_px;    eof2 <= eof1;    eof3 <= eof2;   eof4 <= eof3;
            fmt1 <= cfg_fmt;            fmt2 <= fmt1;    fmt3 <= fmt2;
            xrgb1 <= beat[23:0];        xrgb2 <= xrgb1;  xrgb3 <= xrgb2;

            c_valid <= e3;
            c_sof   <= sof3;
            c_eol   <= eol3;
            c_rgb   <= fmt3 ? conv_rgb : xrgb3;
            c_eof   <= eof4;     //one clock after the last pixel (the core wants eof after the pixel)
        end
    end

    //------------------------------------------------------------------------ output: pixels -> beats
    wire [23:0] out_yuv;
    ec_rgb2yuv u_out(.clk(clk), .rgb(c_out_rgb), .yuv(out_yuv));
    reg o1, o2, o3, osof1, osof2, osof3, oeol1, oeol2, oeol3;
    reg [23:0] orgb1, orgb2, orgb3;
    always @(posedge clk) begin
        if (rst) begin
            o1 <= 1'b0; o2 <= 1'b0; o3 <= 1'b0;
        end
        else begin
            o1 <= c_out_valid; o2 <= o1; o3 <= o2;
        end
        osof1 <= c_out_sof; osof2 <= osof1; osof3 <= osof2;
        oeol1 <= c_out_eol; oeol2 <= oeol1; oeol3 <= oeol2;
        orgb1 <= c_out_rgb; orgb2 <= orgb1; orgb3 <= orgb2;
    end

    //output line counter -> tlast
    reg [11:0] oy, sl;
    wire frame_last_line = (oy == cfg_height - 1);
    wire slice_last_line = (cfg_slice != 0) && (sl == cfg_slice - 1);
    wire px_last = oeol3 && (frame_last_line || slice_last_line);

    //pair up for yuyv
    reg pend;
    reg [23:0] p0;
    reg w_en;
    reg [32:0] w_data;     //{tlast, tdata}
    wire [8:0] u_avg = p0[15:8] + out_yuv[15:8] + 1'b1;
    wire [8:0] v_avg = p0[7:0]  + out_yuv[7:0]  + 1'b1;

    always @(posedge clk) begin
        if (rst) begin
            oy <= 0; sl <= 0; pend <= 1'b0; w_en <= 1'b0;
        end
        else begin
            w_en <= 1'b0;
            if (o3) begin
                if (osof3) begin
                    oy <= oeol3 ? 12'd1 : 12'd0;
                    sl <= oeol3 ? 12'd1 : 12'd0;
                end
                else if (oeol3) begin
                    oy <= frame_last_line ? 12'd0 : oy + 1'b1;
                    sl <= (frame_last_line || slice_last_line) ? 12'd0 : sl + 1'b1;
                end
                if (!cfg_fmt) begin
                    w_en   <= 1'b1;
                    w_data <= {px_last, 8'h00, orgb3};
                end
                else if (!pend) begin
                    pend <= 1'b1;
                    p0   <= out_yuv;
                end
                else begin
                    pend   <= 1'b0;
                    w_en   <= 1'b1;
                    w_data <= {px_last, v_avg[8:1], out_yuv[23:16], u_avg[8:1], p0[23:16]};
                end
            end
        end
    end

    //------------------------------------------------------------------------ output fifo + credits
    reg [32:0] mem [0:DEPTH-1];
    reg [FIFO_AW:0] wp, rp;
    wire empty = (wp == rp);
    assign m_tvalid = !empty;
    assign m_tdata  = mem[rp[FIFO_AW-1:0]][31:0];
    assign m_tlast  = mem[rp[FIFO_AW-1:0]][32];
    wire pop = m_tvalid && m_tready;

    always @(posedge clk) begin
        if (w_en) mem[wp[FIFO_AW-1:0]] <= w_data;
        if (rst) begin
            wp <= 0; rp <= 0; credits <= DEPTH; st_beats_out <= 0;
        end
        else begin
            if (w_en) wp <= wp + 1'b1;
            if (pop) begin
                rp <= rp + 1'b1;
                st_beats_out <= st_beats_out + 1'b1;
            end
            //a yuyv beat gives back 2 credits; at most DEPTH pixels are in flight, so the fifo
            //(DEPTH beats) can never overflow
            credits <= credits - emit + (pop ? (cfg_fmt ? 2 : 1) : 0);
        end
    end
endmodule
