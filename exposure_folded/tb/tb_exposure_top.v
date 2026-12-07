`timescale 1ns / 1ps
//testbench for exposure_top
//
//  vvp sim.vvp                      defaults: 65536 pixels, 2 frames back to back
//  +npix=N        number of pixels in v_values.mem (to_mem prints the right number)
//  +frames=N      how many frames to push (same image each time, frame 2.. must give the same lut as frame 1)
//  +gaps          random holes in the pixel stream (valid toggling)
//  +bp            random backpressure on the lut output (lut_ready toggling)
//  +bin           v_values.mem is binary ($readmemb) instead of hex
//
//input  : v_values.mem   (python ec_tool.py to_mem ...)
//output : lut_out.mem    (256 lines, q16.16 hex)  -> python ec_tool.py compare ...
//if lut_golden.mem exists the lut is also compared bit for bit here

module tb_exposure_top;
    reg clk = 1'b0;
    always #5 clk = ~clk;

    reg rst;
    reg pix_valid;
    reg [7:0] pix_data;
    reg pix_last;
    wire pix_ready;
    wire lut_valid;
    reg lut_ready;
    wire [7:0] lut_idx;
    wire [31:0] lut_data;
    wire lut_last;
    wire frame_done, busy;

    exposure_top dut(
        .clk(clk), .rst(rst),
        .pix_valid(pix_valid), .pix_data(pix_data), .pix_last(pix_last), .pix_ready(pix_ready),
        .lut_valid(lut_valid), .lut_ready(lut_ready), .lut_idx(lut_idx), .lut_data(lut_data), .lut_last(lut_last),
        .frame_done(frame_done), .busy(busy)
    );

    reg [7:0]  pix_mem [0:65535];
    reg [31:0] lut_mem [0:255];
    reg [31:0] lut_first [0:255];
    reg [31:0] golden [0:255];

    integer npix, nframes, gaps, bp, use_bin;
    integer have_golden, fd;
    integer errors;
    integer f, k;
    integer cyc;
    integer t_first, t_last, t_lut0, t_done;
    integer frames_done;

    always @(posedge clk) cyc <= cyc + 1;
    always @(posedge clk) if (frame_done) frames_done <= frames_done + 1;

    //watchdog
    always @(posedge clk) if (cyc > 4000000) begin
        $display("TIMEOUT - fsm stuck? state = %0d", dut.u_ctrl.state);
        $finish;
    end

    //phase monitor: prints how long every fsm phase took (cdf_rd/req/wait and out_rd/send are lumped together)
    reg [3:0] grp_prev;
    integer grp_t0, pr_frame;
    function [3:0] grp;
        input [3:0] st;
        begin
            case (st)
                4'd5, 4'd6, 4'd7: grp = 4'd5;
                4'd9, 4'd10:      grp = 4'd9;
                default:          grp = st;
            endcase
        end
    endfunction
    function [71:0] gname;
        input [3:0] g;
        begin
            case (g)
                4'd0: gname = "CLEAR    ";
                4'd1: gname = "HIST     ";
                4'd2: gname = "DRAIN    ";
                4'd3: gname = "MINMAX   ";
                4'd4: gname = "WEIGHT   ";
                4'd5: gname = "CDF (div)";
                4'd8: gname = "TF_DRAIN ";
                4'd9: gname = "OUT      ";
                default: gname = "?        ";
            endcase
        end
    endfunction

    always @(posedge clk) begin
        if (!rst && grp(dut.u_ctrl.state) !== grp_prev) begin
            if (pr_frame == 0 && grp_prev !== 4'hF)
                $display("    %0s %7d clocks", gname(grp_prev), cyc - grp_t0);
            if (grp_prev == 4'd9) pr_frame = pr_frame + 1;    //only print the phases of the 1st frame
            grp_prev <= grp(dut.u_ctrl.state);
            grp_t0   <= cyc;
        end
    end

    //send one frame. a transfer happens on clocks where pix_valid && pix_ready are both high
    task send_frame;
        integer i;
        begin
            i = 0;
            while (i < npix) begin
                pix_valid <= (gaps == 0) || (($random & 3) != 0);
                pix_data  <= pix_mem[i];
                pix_last  <= (i == npix - 1);
                @(posedge clk);
                if (pix_valid && pix_ready) begin
                    if (i == 0) t_first = cyc;
                    i = i + 1;
                end
            end
            t_last = cyc;
            pix_valid <= 1'b0;
            pix_last  <= 1'b0;
        end
    endtask

    //take the 256 lut words
    task recv_lut;
        integer j;
        begin
            j = 0;
            while (j < 256) begin
                lut_ready <= (bp == 0) || ($random & 1);
                @(posedge clk);
                if (lut_valid && lut_ready) begin
                    if (j == 0) t_lut0 = cyc;
                    lut_mem[j] = lut_data;
                    if (lut_idx !== j[7:0]) begin
                        errors = errors + 1;
                        $display("ERROR lut_idx %0d, expected %0d", lut_idx, j);
                    end
                    if (lut_last !== (j == 255)) begin
                        errors = errors + 1;
                        $display("ERROR lut_last wrong at idx %0d", j);
                    end
                    j = j + 1;
                end
            end
            lut_ready <= 1'b0;
            t_done = cyc;
        end
    endtask

    initial begin
        cyc = 0; errors = 0; frames_done = 0; grp_prev = 4'hF; grp_t0 = 0; pr_frame = 0; f = 0;
        pix_valid = 0; pix_data = 0; pix_last = 0; lut_ready = 0; rst = 1;

        if (!$value$plusargs("npix=%d", npix))     npix = 65536;
        if (!$value$plusargs("frames=%d", nframes)) nframes = 2;
        gaps    = $test$plusargs("gaps");
        bp      = $test$plusargs("bp");
        use_bin = $test$plusargs("bin");

        if (use_bin) $readmemb("v_values.mem", pix_mem);
        else         $readmemh("v_values.mem", pix_mem);

        have_golden = 0;
        fd = $fopen("lut_golden.mem", "r");
        if (fd != 0) begin
            $fclose(fd);
            $readmemh("lut_golden.mem", golden);
            have_golden = 1;
        end

        $display("tb: %0d pixels, %0d frame(s), gaps=%0d, backpressure=%0d, golden=%0d", npix, nframes, gaps, bp, have_golden);

        repeat (5) @(posedge clk);
        rst <= 1'b0;

        for (f = 0; f < nframes; f = f + 1) begin
            $display("frame %0d", f);
            send_frame;
            recv_lut;

            //checks
            for (k = 0; k < 256; k = k + 1) begin
                if ((^lut_mem[k]) === 1'bx) begin
                    errors = errors + 1;
                    $display("ERROR x in lut[%0d]", k);
                end
            end
            if (f == 0) begin
                for (k = 0; k < 256; k = k + 1) lut_first[k] = lut_mem[k];
                $display("  last pixel taken @ cycle %0d, first lut word @ %0d -> processing latency %0d clocks",
                         t_last, t_lut0, t_lut0 - t_last);
                $display("  frame total (first pixel -> last lut word taken): %0d clocks", t_done - t_first);
                if (have_golden) begin
                    k = 0;
                    while (k < 256) begin
                        if (lut_mem[k] !== golden[k]) begin
                            errors = errors + 1;
                            if (errors < 10) $display("ERROR lut[%0d] = %08x, golden %08x", k, lut_mem[k], golden[k]);
                        end
                        k = k + 1;
                    end
                end
            end
            else begin
                //same image again, must give the same lut (catches things not cleared between frames)
                for (k = 0; k < 256; k = k + 1)
                    if (lut_mem[k] !== lut_first[k]) begin
                        errors = errors + 1;
                        if (errors < 10) $display("ERROR frame %0d lut[%0d] = %08x, frame 0 had %08x", f, k, lut_mem[k], lut_first[k]);
                    end
            end
        end

        repeat (3) @(posedge clk);
        if (frames_done != nframes) begin
            errors = errors + 1;
            $display("ERROR frame_done pulsed %0d times, expected %0d", frames_done, nframes);
        end

        $writememh("lut_out.mem", lut_mem);
        $display("wrote lut_out.mem");
        if (errors == 0) $display("TB PASS%0s", have_golden ? " (bit exact vs lut_golden.mem)" : " (no golden file, only self checks)");
        else             $display("TB FAIL, %0d error(s)", errors);
        $finish;
    end
endmodule
