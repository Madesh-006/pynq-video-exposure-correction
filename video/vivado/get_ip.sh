#!/bin/bash
# fetches the third party piece the hdmi design needs into video/build/ext (not committed):
#   digilent vivado-library (dvi2rgb / rgb2dvi ip + the tmds interface definition, MIT license)
# (the PYNQ-Z1 hdmi pins are in xdc_ec_hdmi.xdc, taken from the PYNQ v2.4 base overlay constraints)
set -e
here="$(cd "$(dirname "$0")" && pwd)"
ext="$here/../build/ext"
mkdir -p "$ext"
cd "$ext"
if [ ! -d vivado-library ]; then
    git clone --quiet --depth 1 https://github.com/Digilent/vivado-library.git
fi
echo "vivado-library $(git -C vivado-library rev-parse --short HEAD), $(ls vivado-library/ip | grep -c .) ip"
ls -d vivado-library/ip/dvi2rgb vivado-library/ip/rgb2dvi
