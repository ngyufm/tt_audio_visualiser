![](../../workflows/gds/badge.svg) ![](../../workflows/docs/badge.svg) ![](../../workflows/test/badge.svg)

# PDM Audio Spectrum Visualiser

A Tiny Tapeout (GF180) chip by **ngyufm** that turns sound into an LED
spectrum display, all in hardware: no microcontroller and no frame buffer.

```
PDM mic ──► CIC decimator ──► 8 × state-variable ──► peak hold ──► log2 ──► WS2812 LED matrix
                              band-pass filters                            (8 bars × 16 LEDs)
```

- 8 bands, 60 Hz to 12 kHz, about 3 dB per LED, with a beat output for kick drums
- PDM MEMS microphone input, or line-in through an external comparator (delta-sigma)
- 4 palettes, 4 brightness levels and 4 gain steps, all set from input pins
- 25 MHz clock, 2×2 tiles

**Full datasheet (how it works, pinout, how to test, wiring):
[docs/info.md](docs/info.md)**

## Status

| | |
|---|---|
| GDS | DRC, LVS and antenna checks clean; Tiny Tapeout precheck passes |
| Size | 711 × 325 µm (2×2 tiles); 6,066 standard cells, 787 flip-flops, 60% used |
| Timing at 25 MHz | Typical corner +16 ns slack; slow corner (125 °C, 3.0 V) −7 ns |
| Tests | 6 cocotb tests pass on the RTL and on the gate-level netlist after place and route |

## Repository layout

| Path | Contents |
|---|---|
| [src/](src/) | Verilog for the chip. `tt_um_ngyufm_visualiser` is in `project.v` |
| [test/](test/) | cocotb testbench. Checks the bar heights number for number against the Python model |
| [model/](model/) | Bit-exact Python reference model, design-space sweeps, and the generator for `src/band_rom.v` |
| [fpga/tang_primer_20k/](fpga/tang_primer_20k/) | Demo of the same RTL on a Sipeed Tang Primer 20K, with a built-in test signal |
| [synth/](synth/) | Quick GF180 area estimate with Yosys (no place and route) |

## Running things locally

The tools come from the [OSS CAD Suite](https://github.com/YosysHQ/oss-cad-suite-build)
(iverilog, yosys, nextpnr, openFPGALoader). cocotb 2.1 needs Python 3.12 or
earlier.

```sh
pip install -r test/requirements.txt

# RTL simulation
cd test && make -B            # or, without make:  python test/run_local.py

# Reference model
pytest model                  # unit tests for the model itself
python model/analyse.py       # bar heights for a tone at each band centre
python model/gen_rom.py       # regenerate src/band_rom.v after editing model/config.py

# Area estimate
python synth/fetch_gf180_lib.py synth/gf180_x1.lib   # once
./synth/area.sh

# Tang Primer 20K demo
./fpga/tang_primer_20k/build.sh prog
```

`model/config.py` is the single source of truth for band frequencies, word
widths and gains. After changing it, rerun `gen_rom.py` and the tests so
that the RTL and the model stay in step.

## About Tiny Tapeout

[Tiny Tapeout](https://tinytapeout.com) is an educational project that makes
it easier and cheaper than ever to get digital and analog designs
manufactured on a real chip. The GitHub Actions in this repository build
the GDS with [LibreLane](https://www.zerotoasiccourse.com/terminology/librelane/),
run the gate-level tests, and publish the docs.

## License

[Apache 2.0](LICENSE)
