"""Unit tests for the reference model (fast; no simulator needed).

    pytest model

The cocotb tests prove the RTL equals this model; these tests prove the model
does what a visualiser should.
"""
import math
import os
import sys

import pytest

sys.path.insert(0, os.path.dirname(__file__))
import config as C     # noqa: E402
import vismodel as M   # noqa: E402


def run_tone(freq, amp, seconds=0.12, gain=0):
    n = int(seconds * C.PDM_HZ)
    bits = M.pdm_modulator_2nd(M.sine(freq, amp, n), seed=11)
    return M.run_pdm(bits, gain).bar


def test_band_table():
    rows = M.band_table()
    assert len(rows) == C.N_BANDS
    for f, F, passes, tilt in rows:
        assert 0 < F < 2 ** C.COEF_W
        # the coefficient really tunes the filter to f
        f_back = C.FS * passes / math.pi * math.asin(F / 2 ** C.COEF_W / 2)
        assert f_back == pytest.approx(f, rel=2e-3)
        # Chamberlin stability: F < 2 - q
        q = 2 ** -C.Q_SHIFT_A + (2 ** -C.Q_SHIFT_B if C.Q_SHIFT_B else 0)
        assert F / 2 ** C.COEF_W < 2 - q
    ratios = [rows[k + 1][0] / rows[k][0] for k in range(C.N_BANDS - 1)]
    assert max(ratios) == pytest.approx(min(ratios))      # log spaced


def test_silence_is_dark():
    assert run_tone(1000, 0.0) == [0] * C.N_BANDS


@pytest.mark.parametrize("band", range(C.N_BANDS))
def test_tone_lights_its_band(band):
    bars = run_tone(C.band_freqs()[band], 0.05)
    assert max(range(C.N_BANDS), key=lambda k: bars[k]) == band, bars
    assert bars[band] >= 5


def test_log_bar_steps():
    assert M.log_bar(0) == 0
    # every doubling of the peak (+6 dB) is two LEDs
    for msb in range(5, 11):
        assert M.log_bar(2 ** (msb + 1)) - M.log_bar(2 ** msb) == 2
    assert M.log_bar(2 ** C.PEAK_W - 1) == 15


def test_peak_hold_decays():
    fb = M.FilterBank()
    tone = [int(0.2 * 2 ** (C.SVF_W - 3) * math.sin(2 * math.pi * 1239 * i / C.FS)) for i in range(4000)]
    for x in tone:
        fb.step(x)
    loud = fb.bar[4]
    for _ in range(int(0.3 * C.FS)):           # 300 ms of silence
        fb.step(0)
    assert loud >= 10
    # decay ~0.56 dB per tick at ~95 ticks/s = ~53 dB/s = ~17 LEDs/s
    assert fb.bar[4] <= loud - 4               # fell >= 4 LEDs (~12 dB) in 0.3 s
    for _ in range(int(1.0 * C.FS)):
        fb.step(0)
    assert fb.bar[4] == 0


def test_beat_detector():
    """Bass bursts (kick drum-ish) flash the beat output; steady bass doesn't."""
    fb = M.FilterBank()
    A = int(0.15 * 2 ** (C.SVF_W - 3))
    beats_on, beats_off, i = 0, 0, 0
    for burst in range(6):                     # 6 x (100 ms 60 Hz burst + 400 ms quiet)
        for j in range(int(0.5 * C.FS)):
            on = j < 0.1 * C.FS
            x = int(A * math.sin(2 * math.pi * 60 * i / C.FS)) if on else 0
            fb.step(x)
            i += 1
            if burst >= 2:                     # let the running average settle
                if j < 0.15 * C.FS:
                    beats_on += fb.beat
                elif j > 0.35 * C.FS:
                    beats_off += fb.beat
    assert beats_on > 0, "no flash during the bursts"
    assert beats_off == 0, "flash during the quiet gaps"

    # A steady tone: after the average catches up there must be no flashing.
    fb2 = M.FilterBank()
    flashes = 0
    for i in range(int(3 * C.FS)):
        fb2.step(int(A * math.sin(2 * math.pi * 60 * i / C.FS)))
        if i > 2 * C.FS:
            flashes += fb2.beat
    assert flashes == 0


def test_serpentine():
    assert M.led_xy(0) == (0, 0)
    assert M.led_xy(15) == (0, 15)
    assert M.led_xy(16) == (1, 15)             # column 1 runs top -> bottom
    assert M.led_xy(31) == (1, 0)
    assert M.led_xy(32) == (2, 0)


def test_full_column_is_clip_light():
    frame = M.render_frame([15] + [0] * (C.N_COLS - 1), palette=1, brightness=0)
    assert sum(1 for i, grb in enumerate(frame) if any(grb)) == C.N_ROWS
