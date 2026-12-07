`timescale 1ns / 1ps
//histogram (replaces Pdf_calculate). 256 bins x 16 bit, lives in a ram now, not 4096 flops
//one pixel per cycle: cycle t = read bin, cycle t+1 = +1 and write back
//problem: ram is read-first, so if the same pixel comes in back to back the 2nd read gets the OLD
//count (the write of the 1st one lands on the same edge). fix = bypass: reuse the value we just computed
//counter saturates at 65535 so it doesnt wrap to 0 if the whole frame is one value
//
//2 ways to use the read port: pix_valid (counting) or rd_en (sweep after the frame). never both at once.
//rd_data is valid 1 cycle after rd_en

module hist_unit
(
    input clk,
    input rst,
    //clear (fsm walks 0..255 at start of each frame)
    input clear_en,
    input [7:0] clear_addr,
    //pixel in
    input pix_valid,
    input [7:0] pix_data,
    //sweep read
    input rd_en,
    input [7:0] rd_addr,
    output [15:0] rd_data
);
    reg we_d1;
    reg [7:0] pix_d1;
    reg [15:0] last_wr;
    reg bypass_d1;

    wire [15:0] ram_q;
    wire [15:0] cur = bypass_d1 ? last_wr : ram_q;
    wire [15:0] nxt = (cur == 16'hFFFF) ? cur : cur + 1'b1;

    wire ram_we = clear_en | we_d1;
    wire [7:0] ram_wa = clear_en ? clear_addr : pix_d1;
    wire [15:0] ram_wd = clear_en ? 16'd0 : nxt;

    wire ram_re = pix_valid | rd_en;
    wire [7:0] ram_ra = pix_valid ? pix_data : rd_addr;

    sram_1r1w #(16, 256) u_ram(.clk(clk), .we(ram_we), .waddr(ram_wa), .wdata(ram_wd),
                               .re(ram_re), .raddr(ram_ra), .rdata(ram_q));

    assign rd_data = ram_q;

    always @(posedge clk) begin
        if (rst || clear_en) begin
            we_d1     <= 1'b0;
            bypass_d1 <= 1'b0;
        end
        else begin
            we_d1     <= pix_valid;
            bypass_d1 <= pix_valid && we_d1 && (pix_data == pix_d1);
        end
        pix_d1 <= pix_data;
        if (we_d1) last_wr <= nxt;
    end
endmodule
