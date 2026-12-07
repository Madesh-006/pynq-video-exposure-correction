#!/bin/bash
# usage: video/vivado/build.sh <design> [jobs] [synth]   e.g.  ./build.sh ec_dma 4
#        synth: stop after synthesis (quick utilization / estimated timing), no bitstream
# runs vivado 2026.1 in batch mode, log -> video/build/<design>.log (<design>.synth.log for synth)
# jobs defaults to 4: 8 parallel runs ran out of memory on this laptop (15 GB)
set -e
here="$(cd "$(dirname "$0")" && pwd)"
design="${1:?usage: build.sh <design> [jobs]}"
source "${XILINX_VIVADO_SETTINGS:-$HOME/Xilinx/2026.1/Vivado/settings64.sh}"
mkdir -p "$here/../build"
cd "$here/../build"
step="${3:-impl}"
log="$design.log"
[ "$step" = synth ] && log="$design.synth.log"
vivado -mode batch -nojournal -nolog -source "$here/build.tcl" -tclargs "$design" "${2:-4}" "$step" 2>&1 | tee "$log" \
    | grep -E "^(ERROR|CRITICAL WARNING|BUILD OK|SYNTH OK)" || true
grep -qE "^(BUILD|SYNTH) OK" "$log"
