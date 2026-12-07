# Real-time exposure correction on the PYNQ-Z1 (Zynq-7020)

Histogram-based exposure correction for video, as a streaming FPGA pipeline with two front ends:

- **HDMI**: laptop HDMI out → PYNQ HDMI in → FPGA → PYNQ HDMI out. 720p60 with no frame buffer
  and a constant 7-pixel-clock (94 ns) pixel latency. A 640×360 preview of the corrected video
  streams to the laptop over Ethernet.
- **Ethernet / DMA**: laptop → TCP → ARM → AXI DMA → FPGA → AXI DMA → ARM → TCP → laptop. This
  path is for bit-exact verification on real hardware and for benchmarks.

The algorithm is the one from `exposure_folded/`:

1. histogram of V = max(R, G, B)
2. weighted pdf `max·sqrt((pdf−min)/(max−min))`
3. cdf
4. `T = 256^cdf · v^(1−cdf)`

The Mitchell log/antilog modules from `exposure_folded/rtl` are reused unchanged.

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

- **Colour.** Scaling R, G and B by the same `gain[V] = lut[V]/V` (q8.10) makes the new V equal
  `lut[V]` and leaves hue and saturation unchanged. That is the HSV round trip of the original
  software, with no HSV hardware.
- **Frame flow.** Frame N counts into histogram bank A. At its end (vsync edge, or the DMA
  framing), ec_stats turns bank A into a new gain table in about 14.3k clocks. That is 193 µs at
  74.25 MHz, inside the 720p60 vertical blanking. Frame N+1 is corrected with frame N's
  statistics, so there is no stall and no frame buffer.
- **Histogram scaling.** 22-bit counters are read as `min(count >> shift, 65535)`, with
  `shift = max(0, bitlength(npix) − 16)`. 720p gives shift 4. This keeps the original 16-bit math.
- **Live controls (AXI-Lite).**
  - strength (blend toward identity)
  - temporal smoothing (per-bin IIR, stops flicker)
  - split screen + split line
  - bypass
  - freeze
  - soft reset
  - LUT readback
- **On-chip measurements.**
  - frames, tables, overruns
  - stats engine cycles
  - measured resolution, frame period
  - sof-in → sof-out latency
  - preview frames and drops

| block | file |
|---|---|
| core, histogram, stats engine, divider | `rtl/ec_core.v`, `rtl/ec_hist.v`, `rtl/ec_stats.v`, `rtl/udiv_seq.v` |
| AXI-Lite registers (clock crossing) | `rtl/ec_regs.v` (register map in the header) |
| DMA front end (XRGB / YUYV 4:2:2, credits) | `rtl/ec_axis.v`, `rtl/ec_color.v`, `rtl/ec_dma_top.v` |
| HDMI front end, preview | `rtl/ec_hdmi_io.v`, `rtl/ec_preview.v`, `rtl/ec_hdmi_top.v` |
| block designs (Tcl, batch) | `vivado/bd_ec_dma.tcl`, `vivado/bd_ec_hdmi.tcl`, `vivado/ps7_common.tcl` |
| bit-accurate model | `model/ec_model.py` |
| board server (PYNQ v2.4, Python 3.6) | `board/ec_server.py`, `board/deploy.sh` |
| laptop client | `host/ec_client.py` |

## Verification

Every RTL path is compared **bit for bit** with `model/ec_model.py`: every output pixel, every
DMA beat, every preview beat, and the LUT read back over AXI-Lite. The tests run in xsim
(Vivado 2026.1). The model reuses `exposure_folded/py/ec_tool.py`'s `hw_model` for the LUT, so
there is one reference for the math.

```bash
python3 video/sim/run_core_sim.py      # core: 11 scenarios (gaps, eof/no-eof, strength, smoothing, split, bypass, flat frame, overrun, 1280x720)
python3 video/sim/run_dma_sim.py       # axi-stream + axi-lite: xrgb/yuyv, random gaps + backpressure, slices, features
python3 video/sim/run_hdmi_sim.py      # video timing in/out (incl. full cea 720p60), sync latency, preview
```

On hardware, `ec_client.py --verify N` compares the FPGA's output frames with the same model.

## Results (measured)

Hardware: PYNQ-Z1, stock PYNQ v2.4 image, Vivado 2026.1. Laptop on a direct gigabit link.

**FPGA implementation**

| design | timing (WNS / WHS) | LUT | FF | BRAM | DSP | on-chip power |
|---|---|---|---|---|---|---|
| `ec_dma` (100 MHz) | +0.420 / +0.010 ns | 5954 (11.2%) | 8251 (7.8%) | 6.5 | 21 | 1.47 W |
| `ec_hdmi` (74.25 MHz pixel, 371.25 MHz serial, 100/200 MHz) | +1.246 / +0.022 ns | 4293 (8.1%) | 5764 (5.4%) | 10.5 | 17 | 1.83 W |

(The power figures include the ARM processing system.)

**Core**

- 1 pixel per clock. That is 108 fps of 720p at 100 MHz, and native 720p60 at the 74.25 MHz
  pixel clock.
- The stats engine needs 14,348 clocks per frame: 143 µs at 100 MHz, 193 µs at 74.25 MHz.
- HDMI pixel latency is 7 pixel clocks (94 ns) from input to output, constant and jitter-free
  (verified in simulation with full CEA 720p60 timing).
- Software reference on the ARM (numpy, V + histogram + LUT only, 720p): about 180 ms per frame
  (5.5 fps).

**Bit-exact on hardware.** 720p YUYV frames sent through the Ethernet/DMA path were compared
with the model:

- 60/60 frames identical with whole frames
- 60/60 frames identical with 8 slices per frame
- 200-frame runs: 0 overruns, input beats = output beats

**Ethernet path (720p and lower, YUYV, laptop ↔ board ↔ FPGA ↔ board ↔ laptop)**

| resolution | lowest latency (slices, 1 in flight) | highest throughput |
|---|---|---|
| 1280×720 | 69 ms mean @ 14.7 fps (8 slices) | 16.5 fps (123 ms) |
| 960×540 | 42 ms @ 25.4 fps (6 slices) | 28.4 fps (72 ms) |
| 640×360 | 21 ms @ 46 fps (8 slices) | 67.9 fps (30 ms) |

All of these stop at about 30 MB/s each way. The ARM's network stack is the limit, not the
FPGA. During a run the board shows 45% kernel, 23% softirq and 9% user CPU, and every eth0
interrupt lands on core 0.

**Slice pipelining.** The FPGA ends an output packet every `SLICE` lines. The ARM then receives
slice k+1, runs slice k through the FPGA and sends slice k−1 at the same time. At 720p this
halves the latency (123 → 69 ms); at 640×360 the latency is 21 ms.

**Things learned on PYNQ v2.4** (worked around in `board/ec_server.py`):

- Vivado module references are listed as hierarchies, not IP. The register block is mapped
  from the `.hwh` address with `pynq.MMIO`.
- `cma_flush_cache` / `cma_invalidate_cache` ignore an offset into a buffer. A partial flush
  left the most recently written cache lines out of DDR, and the FPGA read zeros there. Fix:
  one CMA buffer per slice.
- CMA allocated by a process is not returned when the process ends. The server reclaims it
  (`xlnk_reset`) at start and on `deploy.sh down`.

## Build and run

```bash
video/vivado/get_ip.sh                 # digilent dvi2rgb / rgb2dvi (hdmi design only), into video/build/ext
video/vivado/build.sh ec_dma           # -> video/build/ec_dma/out/ec_dma.bit + .hwh (fails on negative slack)
video/vivado/build.sh ec_hdmi
video/vivado/build.sh ec_dma 4 synth   # synthesis only (utilization + estimated timing), no bitstream

nmcli con up pynq-link                 # laptop 192.168.2.1 <-> board 192.168.2.99
video/board/deploy.sh up ec_dma        # copies to /home/xilinx/exposure_video, starts the server
video/.venv/bin/python video/host/ec_client.py --camera 0
video/.venv/bin/python video/host/ec_client.py --synthetic --bench 300 --verify 60
video/board/deploy.sh up ec_hdmi       # then: laptop hdmi out -> pynq hdmi in (720p), monitor on hdmi out
video/.venv/bin/python video/host/ec_client.py --hdmi
video/board/deploy.sh down             # always, before the board goes back to other work
```

Laptop Python packages (OpenCV) live in `video/.venv`:
`python3 -m venv --without-pip video/.venv && python3 -m pip --python video/.venv/bin/python install opencv-python numpy pillow`.
The system Python is never touched.

The board stays on the stock PYNQ v2.4 image. Nothing is installed or changed on it. Files only
go to `/home/xilinx/exposure_video`, and the server refuses to start while another FPGA
application (`ris_server.py`) owns the board.
