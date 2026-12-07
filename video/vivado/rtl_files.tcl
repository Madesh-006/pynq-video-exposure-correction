# rtl file lists for the block designs (paths relative to the repo), one place for every design
set _repo [file normalize [file dirname [info script]]/../..]

proc rtl_files {design} {
    global _repo
    set core [list \
        video/rtl/ec_core.v video/rtl/ec_hist.v video/rtl/ec_stats.v video/rtl/udiv_seq.v video/rtl/ram_2c.v \
        video/rtl/ec_regs.v video/rtl/ec_color.v \
        exposure_folded/rtl/sram_1r1w.v exposure_folded/rtl/minmax_scan.v exposure_folded/rtl/pdf_w_l_v2.v \
        exposure_folded/rtl/seq_div.v exposure_folded/rtl/final_transformation.v exposure_folded/rtl/log_16.v \
        exposure_folded/rtl/lod_4.v exposure_folded/rtl/lod_8.v exposure_folded/rtl/antilog_calc.v]
    switch $design {
        dma  { set extra [list video/rtl/ec_axis.v video/rtl/ec_dma_top.v] }
        hdmi { set extra [list video/rtl/ec_hdmi_io.v video/rtl/ec_preview.v video/rtl/ec_hdmi_top.v] }
        default { error "unknown design $design" }
    }
    set out {}
    foreach f [concat $core $extra] { lappend out $_repo/$f }
    return $out
}
