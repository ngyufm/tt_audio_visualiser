#!/usr/bin/env bash
# Build (and optionally flash) the Tang Primer 20K bitstream with the
# open-source flow: Yosys -> nextpnr-himbaechel (Gowin) -> gowin_pack.
#
#   ./build.sh            # build build/visualiser.fs
#   ./build.sh prog       # build, then load into SRAM with openFPGALoader
#   ./build.sh flash      # build, then write to the SPI flash (survives power-off)
#
# Needs the OSS CAD Suite (yosys, nextpnr-himbaechel, gowin_pack, openFPGALoader) on PATH.
set -euo pipefail
cd "$(dirname "$0")"
SRC=../../src
mkdir -p build

yosys -q -l build/yosys.log -p "
  read_verilog -sv fpga_top.v tables.v \
    $SRC/project.v $SRC/pdm_frontend.v $SRC/cic.v $SRC/svf_bank.v $SRC/band_rom.v $SRC/ws2812.v;
  synth_gowin -top fpga_top -json build/visualiser.json"

nextpnr-himbaechel -q -l build/nextpnr.log \
  --json build/visualiser.json --write build/visualiser_pnr.json \
  --device GW2A-LV18PG256C8/I7 --vopt family=GW2A-18 --vopt cst=tang_primer_20k.cst \
  --freq 25

gowin_pack -d GW2A-18 -o build/visualiser.fs build/visualiser_pnr.json
grep -E "Max frequency for clock|Device utilisation" -A12 build/nextpnr.log | grep -E "MHz|LUT|DFF|ALU|MUX|PLL" || true
echo "bitstream: $(pwd)/build/visualiser.fs"

case "${1:-}" in
  prog)  openFPGALoader -b tangprimer20k build/visualiser.fs ;;
  flash) openFPGALoader -b tangprimer20k -f build/visualiser.fs ;;
esac
