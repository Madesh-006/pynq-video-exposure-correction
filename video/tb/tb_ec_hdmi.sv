`timescale 1ns / 1ps
//testbench for ec_hdmi_top: a video timing generator (like dvi2rgb's output) drives frames from
//in_pixels.mem through the core; checks the output timing is the input timing delayed by a constant,
//stores the active output pixels (out_pixels.mem) and the preview stream (preview.mem, preview_last.txt)
//
//plusargs: +w +h +frames (active size), +hfp +hs +hbp +vfp +vs +vbp (blanking, default = cea 720p60:
//          110 40 220 / 5 5 20), +alpha +smooth +split +line, +preview=N (request a preview before frame N),
//          +bp (random backpressure on the preview stream)
//pixel clock 74.25 MHz (13.468 ns), axi clock 100 MHz

module tb_ec_hdmi;
    reg pclk = 1'b0, aclk = 1'b0;
    always #6.734 pclk = ~pclk;
    always #5 aclk = ~aclk;
    reg aresetn = 1'b0, plocked = 1'b0;

    localparam MAXPIX = 1 << 22;
    reg [23:0] pix_in [0:MAXPIX-1];
    reg [23:0] pix_out [0:MAXPIX-1];
    reg [31:0] pv [0:MAXPIX-1];

    integer w, h, nframes, hfp, hsw, hbp, vfp, vsw, vbp, alpha, smooth, split, pv_frame;
    reg line_en, bp;

    reg [23:0] vin_data = 0;
    reg vin_de = 0, vin_hs = 0, vin_vs = 0;
    wire [23:0] vout_data;
    wire vout_de, vout_hs, vout_vs;

    reg [11:0] awaddr = 0, araddr = 0;
    reg awvalid = 0, wvalid = 0, bready = 0, arvalid = 0, rready = 0;
    reg [31:0] wdata = 0;
    wire awready, wready, bvalid, arready, rvalid;
    wire [1:0] bresp, rresp;
    wire [31:0] rdata;
    wire [31:0] pv_tdata;
    wire pv_tvalid, pv_tlast;
    reg pv_tready = 1'b1;

    ec_hdmi_top dut(.aclk(aclk), .aresetn(aresetn), .pclk(pclk), .plocked(plocked),
        .vid_in_data(vin_data), .vid_in_de(vin_de), .vid_in_hs(vin_hs), .vid_in_vs(vin_vs),
        .vid_out_data(vout_data), .vid_out_de(vout_de), .vid_out_hs(vout_hs), .vid_out_vs(vout_vs),
        .s_axi_awaddr(awaddr), .s_axi_awvalid(awvalid), .s_axi_awready(awready),
        .s_axi_wdata(wdata), .s_axi_wstrb(4'hF), .s_axi_wvalid(wvalid), .s_axi_wready(wready),
        .s_axi_bresp(bresp), .s_axi_bvalid(bvalid), .s_axi_bready(bready),
        .s_axi_araddr(araddr), .s_axi_arvalid(arvalid), .s_axi_arready(arready),
        .s_axi_rdata(rdata), .s_axi_rresp(rresp), .s_axi_rvalid(rvalid), .s_axi_rready(rready),
        .m_axis_preview_tdata(pv_tdata), .m_axis_preview_tvalid(pv_tvalid),
        .m_axis_preview_tready(pv_tready), .m_axis_preview_tlast(pv_tlast));

    task axi_write(input [11:0] a, input [31:0] d);
        begin
            @(posedge aclk);
            awaddr <= a; awvalid <= 1'b1; wdata <= d; wvalid <= 1'b1; bready <= 1'b1;
            fork
                begin @(posedge aclk); while (!awready) @(posedge aclk); awvalid <= 1'b0; end
                begin @(posedge aclk); while (!wready) @(posedge aclk); wvalid <= 1'b0; end
            join
            while (!bvalid) @(posedge aclk);
            @(posedge aclk);
            bready <= 1'b0;
        end
    endtask

    task axi_read(input [11:0] a, output [31:0] d);
        begin
            @(posedge aclk);
            araddr <= a; arvalid <= 1'b1; rready <= 1'b1;
            @(posedge aclk);
            while (!arready) @(posedge aclk);
            arvalid <= 1'b0;
            while (!rvalid) @(posedge aclk);
            d = rdata;
            @(posedge aclk);
            rready <= 1'b0;
        end
    endtask

    //timing check: every input sync / de edge must come out exactly 'lat' clocks later
    integer t_in = 0, t_out = 0, lat = -1, terr = 0;
    reg [2:0] in_prev = 0, out_prev = 0;
    integer in_edges [0:1023];
    integer in_wp = 0, out_rp = 0;
    always @(posedge pclk) begin
        t_in = t_in + 1;
        if ({vin_de, vin_hs, vin_vs} != in_prev) begin
            in_edges[in_wp % 1024] = t_in;
            in_wp = in_wp + 1;
        end
        in_prev <= {vin_de, vin_hs, vin_vs};
        if ({vout_de, vout_hs, vout_vs} != out_prev && out_rp < in_wp) begin
            if (lat < 0) lat = t_in - in_edges[out_rp % 1024];
            else if (t_in - in_edges[out_rp % 1024] != lat) begin
                if (terr < 5) $display("ERROR: output edge %0d late by %0d, expected %0d", out_rp,
                                       t_in - in_edges[out_rp % 1024], lat);
                terr = terr + 1;
            end
            out_rp = out_rp + 1;
        end
        out_prev <= {vout_de, vout_hs, vout_vs};
    end

    //capture
    integer nout = 0, npv = 0, fl;
    always @(posedge pclk) begin
        if (vout_de) begin
            pix_out[nout] = {vout_data[23:16], vout_data[7:0], vout_data[15:8]};   //rbg -> rgb
            nout = nout + 1;
        end
        if (bp) pv_tready <= ($urandom % 2);
        if (pv_tvalid && pv_tready) begin
            pv[npv] = pv_tdata;
            if (pv_tlast) $fdisplay(fl, "%0d", npv);
            npv = npv + 1;
        end
    end

    integer f, y, x, i, k, fd;
    reg [31:0] d;
    initial begin
        if (!$value$plusargs("w=%d", w)) w = 64;
        if (!$value$plusargs("h=%d", h)) h = 48;
        if (!$value$plusargs("frames=%d", nframes)) nframes = 3;
        if (!$value$plusargs("hfp=%d", hfp)) hfp = 110;
        if (!$value$plusargs("hs=%d", hsw)) hsw = 40;
        if (!$value$plusargs("hbp=%d", hbp)) hbp = 220;
        if (!$value$plusargs("vfp=%d", vfp)) vfp = 5;
        if (!$value$plusargs("vs=%d", vsw)) vsw = 5;
        if (!$value$plusargs("vbp=%d", vbp)) vbp = 20;
        if (!$value$plusargs("alpha=%d", alpha)) alpha = 256;
        if (!$value$plusargs("smooth=%d", smooth)) smooth = 0;
        if (!$value$plusargs("split=%d", split)) split = 0;
        if (!$value$plusargs("preview=%d", pv_frame)) pv_frame = -1;
        line_en = $test$plusargs("line");
        bp      = $test$plusargs("bp");
        fl = $fopen("preview_last.txt", "w");
        $readmemh("in_pixels.mem", pix_in);

        repeat (10) @(posedge aclk);
        aresetn <= 1'b1;
        axi_write(12'h014, {4'd0, h[11:0], 4'd0, w[11:0]});
        axi_write(12'h008, alpha);
        axi_write(12'h00C, smooth);
        axi_write(12'h010, split);
        axi_write(12'h004, (line_en << 3) | 32'h5);
        repeat (20) @(posedge pclk);
        plocked <= 1'b1;
        repeat (400) @(posedge pclk);   //lock sync + core init

        //frames: vsync, back porch lines, active lines, front porch lines (hsync on every line)
        i = 0;
        for (f = 0; f < nframes; f = f + 1) begin
            if (f == pv_frame) fork axi_write(12'h01C, 1); join_none
            for (y = 0; y < vsw + vbp + h + vfp; y = y + 1) begin
                for (x = 0; x < w + hfp + hsw + hbp; x = x + 1) begin
                    vin_vs <= (y < vsw);
                    vin_hs <= (x >= w + hfp) && (x < w + hfp + hsw);
                    vin_de <= (y >= vsw + vbp) && (y < vsw + vbp + h) && (x < w);
                    if ((y >= vsw + vbp) && (y < vsw + vbp + h) && (x < w)) begin
                        vin_data <= {pix_in[i][23:16], pix_in[i][7:0], pix_in[i][15:8]};   //rgb -> rbg
                        i = i + 1;
                    end
                    else vin_data <= 24'd0;
                    @(posedge pclk);
                end
            end
        end
        vin_de <= 1'b0;
        repeat (20000) @(posedge pclk);
        $fclose(fl);
        $writememh("out_pixels.mem", pix_out, 0, nout - 1);
        if (npv > 0) $writememh("preview.mem", pv, 0, npv - 1);
        fd = $fopen("regs.txt", "w");
        for (k = 12'h020; k <= 12'h044; k = k + 4) begin
            axi_read(k, d);
            $fdisplay(fd, "%03x %08x", k, d);
        end
        $fclose(fd);
        $display("TB DONE out pixels %0d (expected %0d), preview beats %0d, timing latency %0d clocks, timing errors %0d",
                 nout, nframes * w * h, npv, lat, terr);
        $finish;
    end
endmodule
