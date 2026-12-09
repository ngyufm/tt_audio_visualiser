# SPDX-FileCopyrightText: © 2026 ngyufm
# SPDX-License-Identifier: Apache-2.0
"""cocotb tests for tt_um_ngyufm_visualiser.

Every check compares the chip against the Python reference model in
model/vismodel.py.  Tests that peek at internal signals (the bar register
file) only run in RTL simulation; with GATES=yes (gate-level netlist) the
internal names are gone, so those tests fall back to checking what the chip
actually puts on its pins - the decoded WS2812 stream.
"""
import math
import os
import sys

import cocotb
from cocotb.clock import Clock
from cocotb.triggers import ClockCycles, FallingEdge, RisingEdge, Timer
from cocotb.utils import get_sim_time

sys.path.insert(0, os.path.join(os.path.dirname(__file__), "..", "model"))
import config as C       # noqa: E402
import vismodel as M     # noqa: E402

GL = os.environ.get("GATES") == "yes"
CLK_NS = 1e9 / C.CLK_HZ                     # 20 ns
N_LEDS = C.N_COLS * C.N_ROWS


# ============================================================== helpers
async def start(dut, ui=0, uio=0):
    cocotb.start_soon(Clock(dut.clk, CLK_NS, unit="ns").start())
    dut.ena.value = 1
    dut.ui_in.value = ui
    dut.uio_in.value = uio
    dut.rst_n.value = 0
    await ClockCycles(dut.clk, 10)
    dut.rst_n.value = 1


def now_ns():
    return get_sim_time(unit="ns")


async def capture_frame(dut, n_leds=N_LEDS, gap_ns=50_000):
    """Decode one WS2812 frame from ws_out.

    Waits for a low period longer than gap_ns (the latch/reset gap), then
    records n_leds*24 bits.  Returns (leds, highs, periods, gap_after)
    leds = [(g, r, b), ...] in chain order; highs/periods in ns.
    """
    last_fall = now_ns() if dut.ws_out.value == 0 else None
    while True:
        await RisingEdge(dut.ws_out)
        t = now_ns()
        if last_fall is not None and t - last_fall > gap_ns:
            break
        await FallingEdge(dut.ws_out)
        last_fall = now_ns()

    bits, highs, periods = [], [], []
    t_rise = t
    for i in range(n_leds * 24):
        await FallingEdge(dut.ws_out)
        t_fall = now_ns()
        highs.append(t_fall - t_rise)
        bits.append(1 if t_fall - t_rise > 600 else 0)
        await RisingEdge(dut.ws_out)
        t_next = now_ns()
        if i < n_leds * 24 - 1:
            periods.append(t_next - t_rise)
        else:
            gap_after = t_next - t_fall
        t_rise = t_next

    leds = []
    for j in range(n_leds):
        word = 0
        for b in bits[24 * j: 24 * j + 24]:
            word = (word << 1) | b
        leds.append(((word >> 16) & 0xFF, (word >> 8) & 0xFF, word & 0xFF))
    return leds, highs, periods, gap_after


def heights_from_leds(leds):
    """Turn a decoded frame back into bar heights (count lit LEDs per column)."""
    counts = [0] * C.N_COLS
    for i, grb in enumerate(leds):
        col, _ = M.led_xy(i)
        if any(grb):
            counts[col] += 1
    return [min(c, 15) for c in counts]


async def drive_pdm(dut, bits, ui_base):
    """Act like a PDM microphone: put a new bit out after each rising clock edge."""
    for b in bits:
        await RisingEdge(dut.pdm_clk)
        dut.ui_in.value = ui_base | b


class SampleCounter:
    """Counts decimated audio samples inside the chip (RTL only)."""

    def __init__(self, dut):
        self.n = 0
        cocotb.start_soon(self._run(dut.user_project.x_valid))

    async def _run(self, sig):
        while True:
            await RisingEdge(sig)
            self.n += 1


def rtl_bars(dut):
    v = int(dut.user_project.bars.value)
    return [(v >> (4 * k)) & 0xF for k in range(C.N_BANDS)]


def model_bars_per_sample(bits, gain=0):
    """Model bar heights after every audio sample.  The chip's first PDM
    sample after reset is always 0 (synchroniser reset value), so prepend it."""
    snaps = []
    M.run_pdm([0] + list(bits), gain, on_sample=lambda fb: snaps.append(list(fb.bar)))
    return snaps


# ============================================================== tests
@cocotb.test()
async def test_ws2812_timing(dut):
    """Bit timing, bit count and reset gap of the WS2812 stream."""
    await start(dut, ui=(1 << 6))                # test pattern so we see 1s and 0s
    leds, highs, periods, gap = await capture_frame(dut)

    t0 = [h for h in highs if h < 600]
    t1 = [h for h in highs if h >= 600]
    dut._log.info(f"T0H {min(t0)}-{max(t0)} ns, T1H {min(t1)}-{max(t1)} ns, "
                  f"period {min(periods)}-{max(periods)} ns, reset gap {gap / 1000:.1f} us")
    assert t0 and t1, "expected both 0 and 1 bits in the test pattern"
    assert all(250 <= h <= 550 for h in t0), "T0H outside 0.40 us +/- 150 ns"
    assert all(650 <= h <= 950 for h in t1), "T1H outside 0.80 us +/- 150 ns"
    assert all(650 <= p <= 1850 for p in periods), "bit period outside 1.25 us +/- 600 ns"
    assert all(abs(p - C.T_BIT * CLK_NS) < 1 for p in periods), "bit period jitter"
    assert gap >= 300_000, f"reset gap {gap} ns < 300 us"


@cocotb.test()
async def test_test_pattern(dut):
    """Animated bars with no audio: the full GRB stream must match the model."""
    pal, bright = 1, 2
    await start(dut, ui=(1 << 6) | (pal << 4) | (bright << 2))

    leds, *_ = await capture_frame(dut)
    # frames 0..15 all show phase 0 (the pattern advances every 16 frames)
    heights = [M.test_pattern_height(0, c) for c in range(C.N_COLS)]
    assert heights_from_leds(leds) == heights
    assert leds == M.render_frame(heights, pal, bright), "colours differ from model"

    # another palette / brightness, set during the reset gap
    dut.ui_in.value = (1 << 6) | (3 << 4) | (0 << 2)
    leds, *_ = await capture_frame(dut)
    assert leds == M.render_frame(heights, 3, 0)

    if not GL:
        # Jump the frame counter forward to check the animation without
        # simulating hundreds of frames.
        await FallingEdge(dut.ws_out)
        dut.user_project.leds.frame.value = 0x1A7
        dut.ui_in.value = (1 << 6) | (0 << 4) | (3 << 2)
        leds, *_ = await capture_frame(dut)
        frame = int(dut.user_project.leds.frame.value)
        heights = [M.test_pattern_height(frame, c) for c in range(C.N_COLS)]
        dut._log.info(f"frame {frame:#x}: heights {heights}")
        assert leds == M.render_frame(heights, 0, 3)


async def tone_test(dut, freq, expect_band, amp=0.25, gain=0, ms=16.0):
    ui_base = 0                                  # mic mode, rainbow, dim
    await start(dut, ui=ui_base, uio=gain)
    n_bits = int(ms * 1e-3 * C.PDM_HZ)
    bits = list(M.pdm_modulator_2nd(M.sine(freq, amp, n_bits), seed=7))
    cocotb.start_soon(drive_pdm(dut, bits, ui_base))
    counter = None if GL else SampleCounter(dut)

    # end-to-end: let the tone settle, then decode what the LEDs would show
    await Timer(4.5, unit="ms")
    leds, *_ = await capture_frame(dut)
    seen = heights_from_leds(leds)
    dut._log.info(f"{freq:.0f} Hz -> LED bar heights {seen}")
    assert max(range(C.N_COLS), key=lambda c: seen[c]) == expect_band, \
        f"band {expect_band} should be tallest"
    assert seen[expect_band] >= 6

    if not GL:
        # bit-exact: the chip's bar registers must equal the model's
        await RisingEdge(dut.user_project.x_valid)
        # the bank needs ~370 clocks; the next sample arrives after PDM_DIV*CIC_R
        await ClockCycles(dut.clk, C.PDM_DIV * C.CIC_R - 40)
        n = counter.n
        expect = model_bars_per_sample(bits, gain)[n - 1]
        got = rtl_bars(dut)
        dut._log.info(f"after {n} samples: chip {got}  model {expect}")
        assert got == expect
        assert int(dut.bass_bar.value) == expect[0]


@cocotb.test()
async def test_pdm_tone_1k2(dut):
    """1.24 kHz PDM sine lights band 4 (and matches the model exactly)."""
    await tone_test(dut, C.band_freqs()[4], expect_band=4)


@cocotb.test()
async def test_pdm_tone_5k6(dut):
    """5.6 kHz (a two-pass band) lights band 6."""
    await tone_test(dut, C.band_freqs()[6], expect_band=6, amp=0.1)


@cocotb.test()
async def test_linein_feedback(dut):
    """Line-in mode: feedback pin is the inverse of the registered comparator,
    and a closed delta-sigma loop through a simulated RC integrator works."""
    await start(dut, ui=0b10)                    # line-in mode
    await ClockCycles(dut.clk, 20)
    for comp in (1, 0, 1):
        dut.ui_in.value = 0b10 | comp
        await ClockCycles(dut.clk, 40)           # > 1 PDM period + synchroniser
        assert int(dut.fb_out.value) == 1 - comp

    # Mic mode never drives feedback
    dut.ui_in.value = 0b01
    await ClockCycles(dut.clk, 40)
    assert int(dut.fb_out.value) == 0

    # Closed loop.  Node voltage v (0..1 of VDD) on capacitor C, fed by the
    # audio through R1 and the feedback pin through R2 (R1 = R2 = R).
    # Per PDM period: dv = a*(vin - v) + a*(fb - v),  a = T/(R*C).
    dut.ui_in.value = 0b10
    f = C.band_freqs()[4]
    v, a, t = 0.5, 0.05, 0.0
    ones = total = 0
    for i in range(int(3e-3 * C.PDM_HZ)):
        await RisingEdge(dut.pdm_clk)
        vin = 0.5 + 0.2 * math.sin(2 * math.pi * f * t)
        fb = int(dut.fb_out.value)
        v += a * (vin - v) + a * (fb - v)
        comp = 1 if v > 0.5 else 0
        dut.ui_in.value = 0b10 | comp
        ones += comp
        total += 1
        t += 1 / C.PDM_HZ
    dut._log.info(f"closed loop: density of ones {ones / total:.3f} (expect ~0.5)")
    assert 0.45 < ones / total < 0.55
    if not GL:
        bars = rtl_bars(dut)
        dut._log.info(f"line-in {f:.0f} Hz -> bars {bars}")
        assert max(range(C.N_BANDS), key=lambda k: bars[k]) == 4


@cocotb.test()
async def test_pdm_clock(dut):
    """PDM clock is clk/PDM_DIV (3.125 MHz) with 50% duty."""
    await start(dut)
    await RisingEdge(dut.pdm_clk)
    t0 = now_ns()
    await FallingEdge(dut.pdm_clk)
    t1 = now_ns()
    await RisingEdge(dut.pdm_clk)
    t2 = now_ns()
    assert t2 - t0 == C.PDM_DIV * CLK_NS
    assert t1 - t0 == C.PDM_DIV * CLK_NS / 2
