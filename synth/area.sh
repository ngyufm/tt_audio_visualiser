#!/usr/bin/env bash
# Quick GF180 area / flip-flop estimate (no PnR).  Real numbers come from the
# GDS action, but this runs in seconds and is good for comparing ideas.
#
#   python synth/fetch_gf180_lib.py synth/gf180_x1.lib    # once
#   ./synth/area.sh
set -euo pipefail
cd "$(dirname "$0")/.."
LIB=${GF180_LIB:-synth/gf180_x1.lib}
[ -f "$LIB" ] || { echo "missing $LIB - run: python synth/fetch_gf180_lib.py $LIB"; exit 1; }
yosys -q -l synth/area.log -p "
  read_verilog -sv src/project.v src/pdm_frontend.v src/cic.v src/svf_bank.v src/band_rom.v src/ws2812.v;
  synth -top tt_um_ngyufm_visualiser;
  dfflibmap -liberty $LIB;
  abc -liberty $LIB -D 20000;
  opt_clean;
  stat -liberty $LIB" >/dev/null
sed -n '/design hierarchy/,$p' synth/area.log | grep -E "cells|dff|Chip area"
