# Real-time Exposure Correction on FPGA (PYNQ-Z1 / Zynq-7020)

![Verilog](https://img.shields.io/badge/HDL-Verilog%20%2F%20SystemVerilog-blue)
![Vivado](https://img.shields.io/badge/Vivado-2026.1-orange)
![Board](https://img.shields.io/badge/board-PYNQ--Z1%20(xc7z020)-green)
![Verification](https://img.shields.io/badge/verification-bit--exact-brightgreen)
![License](https://img.shields.io/badge/license-MIT-lightgrey)

A streaming, histogram-based exposure-correction pipeline for video. It processes **one pixel per
clock with no stalls and no frame buffer**: 720p60 HDMI in → HDMI out with a constant 94 ns pixel
latency. Every RTL path is checked **bit for bit** against a Python reference model, in simulation
and on the board.

<p align="center">
  <img src="docs/result_720p.png" alt="720p under-exposed input vs. FPGA-corrected output with V histograms" width="900">
</p>
<p align="center"><sub>A 1280×720 frame through <code>ec_core</code> in xsim. The output matches the bit-exact model on all 921,600 pixels.
The V histogram is stretched into the mid-tones, and hue and saturation are kept.</sub></p>

---

## Highlights

| | |
|---|---|
| **Throughput** | 1 pixel / clock: native 720p60 at 74.25 MHz, 108 fps of 720p at 100 MHz |
| **Latency (HDMI)** | 7 pixel clocks = **94 ns**, constant and jitter-free; no frame buffer |
| **Statistics engine** | 14,348 clocks per frame (193 µs at 74.25 MHz), fits inside the 720p vertical blanking |
| **Resources (`ec_hdmi`)** | 4,293 LUT (8.1 %), 5,764 FF, 10.5 BRAM, 17 DSP. Timing met, WNS +1.246 ns |
| **Verification** | xsim regressions compare every pixel / DMA beat / LUT entry with the model. On hardware, **60/60 720p frames bit-identical** |
| **ARM software reference** | numpy on the Zynq's ARM (V + histogram + LUT only): ~180 ms/frame (5.5 fps) at 720p |

## Algorithm

For each frame:

1. Histogram of **V = max(R, G, B)**
2. Weighted pdf: `pdf_w = max · sqrt((pdf − min) / (max − min))`
3. Normalised cdf
4. Transfer curve `T(v) = 256^cdf(v) · v^(1 − cdf(v))`, computed with **Mitchell log / antilog**
   (no multipliers or floating point)
5. Apply as a gain `gain[V] = T(V) / V` to R, G and B. The new V becomes `T(V)`, and hue and
   saturation are unchanged. This is the HSV round trip without any HSV hardware.

Frame N+1 is corrected with frame N's table, so the pixel path never waits for the statistics.

## Architecture

```
                 ┌──────────────────────── ec_core (1 pixel / clock, never stalls) ───────────────────────┐
 pixels  ──► s1 ─► V = max(r,g,b) ──► histogram bank A/B (ping-pong, 22-bit saturating) ─┐               │
 (sof/eol)  │                     └─► gain table bank A/B ─► r,g,b × gain[V] ─► clip ──► split screen ──► out
            │                                     ▲ swapped at sof                                       │
            └─ frame end ─► ec_stats: minmax ─► weighted pdf ─► cum ─► cdf (seq_div) ─► lut ─► gain = lut/V │
                            ─► strength blend ─► per-bin IIR smoothing ─► shadow gain bank (+ lut readback) │
                 └──────────────────────────────────────────────────────────────────────────────────────────┘
```

The same core sits behind two front ends:

- **HDMI:** laptop HDMI → PYNQ HDMI in → `ec_core` → PYNQ HDMI out (720p60). A 640×360 preview of
  the corrected video streams back to the laptop over Ethernet.
- **Ethernet / DMA:** laptop → TCP → ARM → AXI DMA → `ec_core` → AXI DMA → ARM → laptop. Used for
  bit-exact checks on hardware and for benchmarks. It accepts XRGB or YUYV 4:2:2, and backpressure
  is handled with exact pixel credits.

Live controls over AXI-Lite: strength, temporal smoothing (per-bin IIR), split-screen compare,
bypass, freeze, soft reset and LUT readback. The core also reports frame counts, overruns,
stats-engine cycles, measured resolution, frame period and in→out latency.

## Results (measured on hardware)

PYNQ-Z1, stock PYNQ v2.4 image, Vivado 2026.1, laptop on a direct gigabit link.

**Implementation**

| Design | Clocks | WNS / WHS | LUT | FF | BRAM | DSP | On-chip power* |
|---|---|---|---|---|---|---|---|
| `ec_dma`  | 100 MHz | +0.420 / +0.010 ns | 5,954 (11.2 %) | 8,251 (7.8 %) | 6.5 | 21 | 1.47 W |
| `ec_hdmi` | 74.25 MHz pixel, 371.25 MHz serial | +1.246 / +0.022 ns | 4,293 (8.1 %) | 5,764 (5.4 %) | 10.5 | 17 | 1.83 W |

<sub>*Includes the ARM processing system.</sub>

**Bit-exact on hardware:** 720p YUYV frames through the DMA path compared with the model.

- 60 / 60 frames identical (whole frames) and 60 / 60 identical with 8 slices per frame
- 200-frame runs: 0 overruns, input beats = output beats

**End-to-end over Ethernet** (laptop ↔ ARM ↔ FPGA ↔ ARM ↔ laptop, YUYV)

| Resolution | Lowest latency (slice pipelining) | Highest throughput |
|---|---|---|
| 1280×720 | 69 ms @ 14.7 fps | 16.5 fps |
| 960×540  | 42 ms @ 25.4 fps | 28.4 fps |
| 640×360  | 21 ms @ 46 fps   | 67.9 fps |

The Ethernet path stops at about 30 MB/s each way, limited by the ARM network stack, not the FPGA.
Slice pipelining (receive slice k+1 while the FPGA processes slice k and slice k−1 is sent back)
halves the 720p latency from 123 ms to 69 ms.

## Repository layout

```
exposure_folded/          first generation: still-image core (folded/pipelined, LUT only)
  rtl/                    histogram, min/max, weighted pdf, divider, Mitchell log/antilog
  py/ec_tool.py           stimulus generator + bit-accurate golden model (hw_model)
video/                    real-time video version (reuses the exposure_folded math unchanged)
  rtl/                    ec_core, ec_stats, ec_hist, ec_axis, ec_color, ec_hdmi_io, ec_preview, ec_regs
  tb/  sim/               SystemVerilog testbenches + Python regression runners (xsim)
  model/ec_model.py       bit-accurate model of the streaming core
  vivado/                 batch build: block designs in Tcl, build.sh / build.tcl
  board/                  PYNQ board server (Python 3.6) + deploy script
  host/ec_client.py       laptop client: camera / synthetic / HDMI preview, benchmark, --verify
docs/                     figures
```

A detailed write-up (register map pointers, PYNQ v2.4 issues and their fixes) is in
[`video/README.md`](video/README.md).

## Getting started

**Requirements:** Vivado 2026.1 (xsim + implementation), Python 3 with numpy and Pillow. For the
hardware path, a PYNQ-Z1 with the stock PYNQ v2.4 image.

### Simulate (bit-exact regressions)

```bash
python3 video/sim/run_core_sim.py            # core: 11 scenarios (gaps, strength, smoothing, split, bypass, overrun, 720p ...)
python3 video/sim/run_dma_sim.py             # AXI-Stream + AXI-Lite: XRGB/YUYV, random gaps + backpressure, slices
python3 video/sim/run_hdmi_sim.py            # full CEA 720p60 timing, sync latency, preview
python3 video/sim/run_core_sim.py basic hd720   # or pick scenarios by name
```

Each run prints `PASS` with the per-frame pixel mismatch count (0). Outputs go to `video/sim/out/<scenario>/`.

### Build bitstreams

```bash
video/vivado/get_ip.sh                       # Digilent dvi2rgb / rgb2dvi (HDMI design only)
video/vivado/build.sh ec_dma                 # full build -> video/build/ec_dma/out/ec_dma.bit + .hwh
video/vivado/build.sh ec_hdmi
video/vivado/build.sh ec_dma 4 synth         # synthesis only: utilization + estimated timing (~5 min)
```

The build fails on negative setup or hold slack. Projects are generated from Tcl every time, so
nothing in `video/build/` is checked in.

### Run on the board

```bash
video/board/deploy.sh up ec_dma              # copy bitstream + server, start it
python3 video/host/ec_client.py --synthetic --bench 120 --verify 60   # bit-exact check on hardware
python3 video/host/ec_client.py --camera 0   # live webcam through the FPGA
video/board/deploy.sh up ec_hdmi             # then: laptop HDMI out -> PYNQ HDMI in, monitor on HDMI out
python3 video/host/ec_client.py --hdmi       # corrected-video preview + live controls
video/board/deploy.sh down
```

The board address and sudo password can be overridden with `PYNQ_IP` and `PYNQ_PASSWORD`. The SSH key
path is set at the top of `deploy.sh`. The laptop client needs `opencv-python`, `numpy` and `pillow`.

## Design notes

- **No stalls by construction.** Valid bits travel with the data through fixed-latency
  pipelines. Backpressure exists only at the AXI-Stream boundary (`ec_axis`, exact pixel credits).
- **Ping-pong tables.** The histogram and gain tables are double-buffered. The stats engine
  works on frame N during frame N+1 or the vertical blanking, and the swap happens at start of frame.
- **One source of truth for the math.** The video model imports the still-image core's `hw_model`,
  so both generations are checked against the same reference.
- **Histogram scaling.** 22-bit counters are read as `min(count >> shift, 65535)`, with
  `shift = max(0, bitlength(npix) − 16)` (4 at 720p). This keeps the original 16-bit datapath for
  any frame of up to 4M pixels.
- **Clock crossing.** Configuration crosses into the pixel clock through toggle synchronisers,
  and status comes back as 4096-clock snapshots.

## License

[MIT](LICENSE)
