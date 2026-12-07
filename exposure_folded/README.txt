exposure correction - folded + pipelined version
=================================================

quick start
  ./run_sim.sh                      # sample image
  ./run_sim.sh photo.jpg            # your image (resized to 256x256, max 65536 pixels)
  ./run_sim.sh photo.jpg "+gaps +bp"   # random holes on pixel input, random backpressure on lut output
results end up in sim/results/ (side_by_side.png = input | software | hardware)

in vivado/modelsim: add rtl/*.v + tb/tb_exposure_top.v, run from a folder that has v_values.mem (and lut_golden.mem)
  python py/ec_tool.py to_mem photo.jpg --outdir <that folder>

files
  rtl/exposure_top.v         top. use this one when integrating
  rtl/exposure_ctrl.v        the fsm (states + why handshakes only where they are, see header comment)
  rtl/hist_unit.v            histogram in a ram, read-modify-write with bypass, saturating counter
  rtl/minmax_scan.v          sequential min/max (2 comparators)
  rtl/pdf_w_l_v2.v           weighted pdf, 3 stage pipeline
  rtl/seq_div.v              sequential divider (req/ack), 1 bit/clk
  rtl/final_transformation.v 4 stage pipeline, 256^cdf * T^(1-cdf)
  rtl/log_16.v lod_4.v lod_8.v antilog_calc.v   mitchell log/antilog (no x's anymore)
  rtl/sram_1r1w.v            behavioural ram, replace with macro for asic
  tb/tb_exposure_top.v       testbench (plusargs: +npix= +frames= +gaps +bp +bin)
  py/ec_tool.py              to_mem : image -> v_values.mem (+ lut_golden.mem)
                             compare: lut_out.mem -> images + errors, hw vs software

interface (exposure_top)
  pix_valid/pix_data[7:0]/pix_last/pix_ready      V pixels in, pix_last on the last pixel of the frame
  lut_valid/lut_ready/lut_idx/lut_data/lut_last   256 entry table out, q16.16 (>>16 and clip to 255 for 8 bit)
  frame_done, busy
  clk, rst (sync, active high)

things to know
  - max 65536 pixels / frame, histogram counters saturate at 65535
  - pix_ready is low while the block processes (~5.6k clocks + clear 256 + output 512). sensor input needs a fifo in front
  - block outputs the LUT, it does not remap pixels (that needs a frame buffer or use the lut on the next frame)
  - T_l is the plain intensity 0..255 (like data.mem), cdf is 17 bit so 1.0 doesnt wrap to 0 anymore
  - hardware vs float software differs by the mitchell approximation (see compare output)
