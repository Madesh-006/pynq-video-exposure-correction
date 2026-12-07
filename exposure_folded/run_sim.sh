#!/bin/bash
# usage:  ./run_sim.sh [image] [extra tb plusargs]
#   ./run_sim.sh                       -> uses sample_dark.png
#   ./run_sim.sh photo.jpg "+gaps +bp" -> random input holes + random output backpressure
# needs: iverilog (vvp), python3 with numpy + pillow (matplotlib optional)
set -e
here="$(cd "$(dirname "$0")" && pwd)"
img="${1:-$here/sample_dark.png}"
img="$(realpath "$img")"
extra="${2:-}"

mkdir -p "$here/sim" && cd "$here/sim"
python3 "$here/py/ec_tool.py" to_mem "$img" --outdir .
npix=$(wc -l < v_values.mem)
iverilog -g2012 -o sim.vvp "$here/tb/tb_exposure_top.v" "$here"/rtl/*.v
vvp sim.vvp +npix=$npix $extra
python3 "$here/py/ec_tool.py" compare "$img" lut_out.mem --outdir results
