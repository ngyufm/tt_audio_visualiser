"""Run the cocotb tests without `make` (handy on Windows).

    python test/run_local.py                      # all tests
    python test/run_local.py test_ws2812_timing   # one test
    WAVES=1 python test/run_local.py ...          # also write tb.fst

Needs iverilog on PATH (e.g. from the OSS CAD Suite).
"""
import os
import sys
from pathlib import Path

from cocotb_tools.runner import get_runner

HERE = Path(__file__).resolve().parent
SRC = HERE.parent / "src"
SOURCES = ["project.v", "pdm_frontend.v", "cic.v", "svf_bank.v", "band_rom.v", "ws2812.v"]

runner = get_runner("icarus")
runner.build(
    sources=[SRC / s for s in SOURCES] + [HERE / "tb.v"],
    hdl_toplevel="tb",
    includes=[SRC],
    build_dir=HERE / "sim_build" / "rtl",
    timescale=("1ns", "1ps"),
    always=True,
)
runner.test(
    hdl_toplevel="tb",
    test_module="test",
    test_dir=HERE,
    build_dir=HERE / "sim_build" / "rtl",
    testcase=sys.argv[1:] or None,
    plusargs=[] if os.environ.get("WAVES") == "1" else ["+nodump"],
)
