`timescale 1ns / 1ps
//testbench for ec_dma_top (axi-lite + axi-stream), the way the ps + dma use it
//
//plusargs:  +w=N +h=N +frames=N +fmt=0|1 (xrgb|yuyv) +slice=N +sync
//           +alpha=N +smooth=N +split=N +line
//           +gaps (random holes in s_axis tvalid)  +bp (random m_axis tready backpressure)
//in : in_beats.mem (32 bit hex per beat, all frames)
//out: out_beats.mem, out_last.txt (beat index of every tlast), regs.txt (status registers),
//     lut_out.mem (lut readback over axi-lite)

module tb_ec_dma;
    reg aclk = 1'b0;
    always #5 aclk = ~aclk;
    reg aresetn = 1'b0;

    localparam MAXB = 1 << 22;
    reg [31:0] beats_in [0:MAXB-1];
    reg [31:0] beats_out [0:MAXB-1];

    integer w, h, nframes, fmt, slice, alpha, smooth, split;
    reg sync, line_en, gaps, bp;

    //axi-lite
    reg [11:0] awaddr = 0, araddr = 0;
    reg awvalid = 0, wvalid = 0, bready = 0, arvalid = 0, rready = 0;
    reg [31:0] wdata = 0;
    wire awready, wready, bvalid, arready, rvalid;
    wire [1:0] bresp, rresp;
    wire [31:0] rdata;
    //axi-stream
    reg [31:0] s_tdata = 0;
    reg s_tvalid = 0, s_tlast = 0;
    wire s_tready;
    wire [31:0] m_tdata;
    wire m_tvalid, m_tlast;
    reg m_tready = 1'b0;

    ec_dma_top dut(.aclk(aclk), .aresetn(aresetn),
        .s_axi_awaddr(awaddr), .s_axi_awvalid(awvalid), .s_axi_awready(awready),
        .s_axi_wdata(wdata), .s_axi_wstrb(4'hF), .s_axi_wvalid(wvalid), .s_axi_wready(wready),
        .s_axi_bresp(bresp), .s_axi_bvalid(bvalid), .s_axi_bready(bready),
        .s_axi_araddr(araddr), .s_axi_arvalid(arvalid), .s_axi_arready(arready),
        .s_axi_rdata(rdata), .s_axi_rresp(rresp), .s_axi_rvalid(rvalid), .s_axi_rready(rready),
        .s_axis_tdata(s_tdata), .s_axis_tvalid(s_tvalid), .s_axis_tready(s_tready), .s_axis_tlast(s_tlast),
        .m_axis_tdata(m_tdata), .m_axis_tvalid(m_tvalid), .m_axis_tready(m_tready), .m_axis_tlast(m_tlast));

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

    //+debug: show what goes into / comes out of the core around the start of each frame
    reg dbg;
    initial dbg = $test$plusargs("debug");
    always @(posedge aclk) if (dbg) begin
        if (dut.u_axis.st_beats_in < 3 && (dut.u_axis.emit || dut.u_axis.e1 || dut.u_axis.e2 || dut.u_axis.c_valid))
            $display("%t emit=%b half=%b beat=%08x yuv_px=%06x | conv=%06x | c_valid=%b c_rgb=%06x",
                     $time, dut.u_axis.emit, dut.u_axis.half, dut.u_axis.beat, dut.u_axis.yuv_px,
                     dut.u_axis.conv_rgb, dut.u_axis.c_valid, dut.u_axis.c_rgb);
        if (dut.u_axis.c_valid && dut.u_axis.c_sof)
            $display("%t core in  sof rgb=%06x (yuv in %06x)", $time, dut.u_axis.c_rgb, dut.u_axis.yuv_px);
        if (dut.u_core.out_valid && dut.u_core.out_sof)
            $display("%t core out sof rgb=%06x  next yuv=%06x", $time, dut.u_core.out_rgb, dut.u_axis.out_yuv);
    end

    //output capture
    integer nout = 0, fl;
    always @(posedge aclk) begin
        if (bp) m_tready <= ($urandom % 3 != 0);
        else    m_tready <= 1'b1;
        if (m_tvalid && m_tready) begin
            beats_out[nout] = m_tdata;
            if (m_tlast) $fdisplay(fl, "%0d", nout);
            nout = nout + 1;
        end
    end

    integer i, k, nbeats, fd, ppb;
    reg [31:0] d;
    initial begin
        if (!$value$plusargs("w=%d", w)) w = 64;
        if (!$value$plusargs("h=%d", h)) h = 48;
        if (!$value$plusargs("frames=%d", nframes)) nframes = 3;
        if (!$value$plusargs("fmt=%d", fmt)) fmt = 1;
        if (!$value$plusargs("slice=%d", slice)) slice = 0;
        if (!$value$plusargs("alpha=%d", alpha)) alpha = 256;
        if (!$value$plusargs("smooth=%d", smooth)) smooth = 0;
        if (!$value$plusargs("split=%d", split)) split = 0;
        sync    = $test$plusargs("sync");
        line_en = $test$plusargs("line");
        gaps    = $test$plusargs("gaps");
        bp      = $test$plusargs("bp");
        ppb     = fmt ? 2 : 1;
        nbeats  = nframes * w * h / ppb;
        fl = $fopen("out_last.txt", "w");

        $readmemh("in_beats.mem", beats_in);
        repeat (10) @(posedge aclk);
        aresetn <= 1'b1;
        repeat (300) @(posedge aclk);   //core init

        axi_write(12'h014, {4'd0, h[11:0], 4'd0, w[11:0]});
        axi_write(12'h018, slice);
        axi_write(12'h008, alpha);
        axi_write(12'h00C, smooth);
        axi_write(12'h010, split);
        axi_write(12'h004, (fmt << 9) | (sync << 8) | (line_en << 3) | 32'h5);
        axi_read(12'h000, d);
        if (d !== 32'hEC0D0100) $display("ERROR: id register reads %08x", d);
        repeat (20) @(posedge aclk);

        //stream all frames, the dma cuts them into 'transfers' of random length (tlast ignored by dut)
        for (i = 0; i < nbeats; i = i + 1) begin
            while (gaps && ($urandom % 4 == 0)) begin
                s_tvalid <= 1'b0;
                @(posedge aclk);
            end
            s_tvalid <= 1'b1;
            s_tdata  <= beats_in[i];
            s_tlast  <= (i == nbeats - 1);
            @(posedge aclk);
            while (!s_tready) @(posedge aclk);
        end
        s_tvalid <= 1'b0;
        s_tlast  <= 1'b0;

        k = 0;
        while (nout < nbeats && k < 200000) begin
            @(posedge aclk);
            k = k + 1;
        end
        repeat (20000) @(posedge aclk);  //last stats + status snapshot
        $fclose(fl);
        $writememh("out_beats.mem", beats_out, 0, nout - 1);

        fd = $fopen("regs.txt", "w");
        for (k = 12'h020; k <= 12'h044; k = k + 4) begin
            axi_read(k, d);
            $fdisplay(fd, "%03x %08x", k, d);
        end
        $fclose(fd);
        fd = $fopen("lut_out.mem", "w");
        for (k = 0; k < 256; k = k + 1) begin
            axi_read(12'h400 + 4 * k, d);
            $fdisplay(fd, "%08x", d);
        end
        $fclose(fd);
        $display("TB DONE beats in %0d out %0d", nbeats, nout);
        $finish;
    end
endmodule
