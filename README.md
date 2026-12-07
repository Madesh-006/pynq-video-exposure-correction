# Real-time Exposure Correction on FPGA

![Verilog](https://img.shields.io/badge/HDL-Verilog-blue)
![Vivado](https://img.shields.io/badge/Vivado-2026.1-orange)
![Board](https://img.shields.io/badge/board-PYNQ--Z1%20(Zynq--7020)-green)
![Verification](https://img.shields.io/badge/verification-bit--exact-brightgreen)
![License](https://img.shields.io/badge/license-MIT-lightgrey)

Hardware implementation of **adaptive gamma correction** for live video on a Xilinx Zynq-7020 FPGA.
It brightens under-exposed frames and recovers detail in the dark regions without washing out the
bright ones. It runs at **720p60 over HDMI** with under 0.1 µs of added latency, and the hardware
output is **bit-identical** to the reference model.

<p align="center">
  <img src="docs/results.jpg" alt="Original, software reference and FPGA hardware results for a dark indoor portrait and a beach scene" width="860">
</p>

## Key results

| | |
|---|---|
| Video | 1280×720 at 60 fps, one pixel per clock, no frame buffer |
| Latency | 7 pixel clocks (94 ns), constant |
| FPGA resources | ~4.3k LUTs (8 %) and 17 DSPs on the Zynq-7020 |
| Accuracy | Matches the bit-accurate model on every pixel, in simulation and on the board (60/60 frames) |
| vs. CPU | A numpy version of the core steps on the board's ARM CPU runs at ~5.5 fps at 720p |

## Use cases

- **Surveillance and security cameras:** recover faces and detail in poorly lit scenes, live.
- **Automotive and drone vision:** even out exposure through tunnels, shadows and changing light
  before detection or recognition runs.
- **Video conferencing and streaming:** correct dim webcams or capture feeds on the fly.
- **Machine vision and inspection:** consistent brightness for downstream algorithms on low-power
  embedded hardware.
- **Pre-processing for AI models:** cheap, deterministic enhancement in front of a neural network,
  leaving the CPU or GPU free.

## How it works

The algorithm is adaptive gamma correction with weighting distribution (Huang, Cheng and Chiu,
2013). Each frame's brightness histogram builds a tone curve, and the next frame is corrected with
it. Logarithms and powers use low-cost Mitchell approximations, so there is no floating point.
Colour is kept by scaling R, G and B by the same gain.

Two ways to feed it video on the PYNQ-Z1 board:
- **HDMI in → HDMI out** for live video.
- **Ethernet → ARM → FPGA** for testing and benchmarks, with an on-hardware bit-exact check.

Technical details and all measurements are in [`video/README.md`](video/README.md).

## Repository

```
video/             real-time video design (RTL, testbenches, Vivado build, board + laptop code)
exposure_folded/   first version: still-image core and the Python reference model
docs/              figures
```

## Quick start

Requires Vivado 2026.1 and Python 3 with numpy and Pillow.

```bash
python3 video/sim/run_core_sim.py        # simulate and compare every pixel with the model
video/vivado/get_ip.sh                   # fetch the Digilent HDMI IP (once)
video/vivado/build.sh ec_hdmi            # build the HDMI bitstream for the PYNQ-Z1
video/board/deploy.sh up ec_hdmi         # load it on the board
```

## License

[MIT](LICENSE)
