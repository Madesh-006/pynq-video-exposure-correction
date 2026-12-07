`timescale 1ns / 1ps
//testbench for ec_core: streams frames from in_pixels.mem, writes every output pixel to out_pixels.mem
//
//plusargs:  +w=N +h=N +frames=N      geometry (in_pixels.mem holds frames*w*h lines, rrggbb hex)
//           +blank=N                 idle clocks between frames (default 20000 > one stats run)
//           +gaps                    random holes in the pixel stream (valid low)
//           +eof                     send the in_eof pulse after each frame (otherwise sof ends it)
//           +alpha=N +smooth=N +split=N +line +bypass +shift=N (forces the shift, no auto)
//checks here: sof/eol on the right output pixels, output count. pixel values: python compares.
//also writes lut_out.mem (lut readback of the last table) and status.txt

module tb_ec_core;
    reg clk = 1'b0;
    always #5 clk = ~clk;
    reg rst = 1'b1;

    localparam MAXPIX = 1 << 22;   //4 frames of 720p
    reg [23:0] pix_in [0:MAXPIX-1];
    reg [23:0] pix_out [0:MAXPIX-1];

    integer w, h, nframes, blank, alpha, smooth, split, shift;
    reg gaps, use_eof, line_en, bypass, forced;

    reg in_valid = 0, in_sof = 0, in_eol = 0, in_eof = 0;
    reg [23:0] in_rgb = 0;
    wire out_valid, out_sof, out_eol;
    wire [23:0] out_rgb;
    wire stats_busy, init_busy, st_tbank;
    wire [31:0] st_frames, st_tables, st_overruns, st_period;
    wire [15:0] st_stats_cycles, st_latency;
    wire [3:0] st_shift;
    wire [23:0] st_npix;
    wire [11:0] st_width, st_height;
    reg lut_re = 0;
    reg [7:0] lut_ra = 0;
    wire [31:0] lut_rd;

    ec_core dut(.clk(clk), .rst(rst),
        .in_valid(in_valid), .in_sof(in_sof), .in_eol(in_eol), .in_rgb(in_rgb), .in_eof(in_eof),
        .out_valid(out_valid), .out_sof(out_sof), .out_eol(out_eol), .out_rgb(out_rgb),
        .cfg_enable(!bypass), .cfg_freeze(1'b0), .cfg_auto_shift(!forced), .cfg_shift(shift[3:0]),
        .cfg_alpha(alpha[8:0]), .cfg_smooth(smooth[2:0]), .cfg_split(split[11:0]), .cfg_line(line_en),
        .stats_busy(stats_busy), .init_busy(init_busy),
        .st_frames(st_frames), .st_tables(st_tables), .st_overruns(st_overruns),
        .st_stats_cycles(st_stats_cycles), .st_shift(st_shift), .st_npix(st_npix),
        .st_width(st_width), .st_height(st_height), .st_period(st_period), .st_latency(st_latency),
        .st_tbank(st_tbank),
        .lut_clk(clk), .lut_re(lut_re), .lut_ra(lut_ra), .lut_rd(lut_rd));

    //output capture + framing checks
    integer nout = 0, errors = 0, max_stats = 0;
    always @(posedge clk) begin
        if (out_valid) begin
            if (out_sof !== ((nout % (w * h)) == 0)) begin
                if (errors < 10) $display("ERROR: sof wrong at output pixel %0d", nout);
                errors = errors + 1;
            end
            if (out_eol !== ((nout % w) == w - 1)) begin
                if (errors < 10) $display("ERROR: eol wrong at output pixel %0d", nout);
                errors = errors + 1;
            end
            pix_out[nout] = out_rgb;
            nout = nout + 1;
        end
        if (st_stats_cycles > max_stats) max_stats = st_stats_cycles;
    end

    integer f, y, x, i, k, fd;
    initial begin
        if (!$value$plusargs("w=%d", w)) w = 64;
        if (!$value$plusargs("h=%d", h)) h = 48;
        if (!$value$plusargs("frames=%d", nframes)) nframes = 3;
        if (!$value$plusargs("blank=%d", blank)) blank = 20000;
        if (!$value$plusargs("alpha=%d", alpha)) alpha = 256;
        if (!$value$plusargs("smooth=%d", smooth)) smooth = 0;
        if (!$value$plusargs("split=%d", split)) split = 0;
        forced = $value$plusargs("shift=%d", shift);
        if (!forced) shift = 0;
        gaps    = $test$plusargs("gaps");
        use_eof = $test$plusargs("eof");
        line_en = $test$plusargs("line");
        bypass  = $test$plusargs("bypass");

        $readmemh("in_pixels.mem", pix_in);
        repeat (5) @(posedge clk);
        rst <= 1'b0;
        @(posedge clk);
        while (init_busy) @(posedge clk);

        i = 0;
        for (f = 0; f < nframes; f = f + 1) begin
            for (y = 0; y < h; y = y + 1) begin
                for (x = 0; x < w; x = x + 1) begin
                    while (gaps && ($urandom % 4 == 0)) begin
                        in_valid <= 1'b0;
                        @(posedge clk);
                    end
                    in_valid <= 1'b1;
                    in_sof   <= (x == 0 && y == 0);
                    in_eol   <= (x == w - 1);
                    in_rgb   <= pix_in[i];
                    i = i + 1;
                    @(posedge clk);
                end
            end
            in_valid <= 1'b0;
            in_sof   <= 1'b0;
            in_eol   <= 1'b0;
            if (use_eof) begin
                @(posedge clk);
                in_eof <= 1'b1;
                @(posedge clk);
                in_eof <= 1'b0;
            end
            repeat (blank) @(posedge clk);
        end
        //last table: wait for the engine, read the lut back
        while (stats_busy) @(posedge clk);
        repeat (10) @(posedge clk);
        fd = $fopen("lut_out.mem", "w");
        for (k = 0; k < 256; k = k + 1) begin
            lut_re <= 1'b1;
            lut_ra <= k;
            @(posedge clk);
            lut_re <= 1'b0;
            @(posedge clk);
            $fdisplay(fd, "%08x", lut_rd);
        end
        $fclose(fd);

        if (nout != nframes * w * h) begin
            $display("ERROR: %0d output pixels, expected %0d", nout, nframes * w * h);
            errors = errors + 1;
        end
        $writememh("out_pixels.mem", pix_out, 0, nout - 1);
        fd = $fopen("status.txt", "w");
        $fdisplay(fd, "frames %0d tables %0d overruns %0d stats_cycles %0d max_stats_cycles %0d shift %0d npix %0d width %0d height %0d period %0d latency %0d",
                  st_frames, st_tables, st_overruns, st_stats_cycles, max_stats, st_shift, st_npix,
                  st_width, st_height, st_period, st_latency);
        $fclose(fd);
        $display("status: frames %0d tables %0d overruns %0d stats_cycles %0d width %0d height %0d latency %0d",
                 st_frames, st_tables, st_overruns, st_stats_cycles, st_width, st_height, st_latency);
        if (errors == 0) $display("TB DONE, framing ok");
        else             $display("TB FAIL, %0d framing error(s)", errors);
        $finish;
    end
endmodule
