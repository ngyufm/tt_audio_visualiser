"""Design-space exploration with the reference model.

    python model/analyse.py            # bar-height matrix for the current config
    python model/analyse.py --sweep    # compare several SVF word widths

For each test tone (one per band centre) it prints the final bar heights of all
bands, so you can see that the right band lights up and how much the
neighbours leak.  The sweep shows how the state width (SVF_W) affects the
bass bands: too few bits and the 60 Hz filter loses quiet signals
("dead-band" - the update F*B rounds to zero).
"""
import argparse
import math
import os
import sys

sys.path.insert(0, os.path.dirname(__file__))
import config as C          # noqa: E402
import vismodel as M        # noqa: E402

DUR = 0.25                  # seconds of audio per stimulus


def cic_stream(signal_bits):
    cic, out = M.CIC(), []
    for b in signal_bits:
        v = cic.push(b)
        if v is not None:
            out.append(v)
    return out


def run_bank(cic_vals, gain=0):
    C.X_SHIFT = C.SVF_W - 3 - (C.CIC_W - 2)
    C.MAG_SHIFT = C.SVF_W - 2 - C.PEAK_W
    fb = M.FilterBank()
    peakB = [0] * fb.n
    for i, v in enumerate(cic_vals):
        fb.step(M.cic_to_x(v) if i >= C.WARMUP else 0, gain)
        if i > len(cic_vals) // 2:
            peakB = [max(a, abs(b)) for a, b in zip(peakB, fb.B)]
    return fb, peakB


def stimuli(amp):
    n = int(DUR * C.PDM_HZ)
    out = {"silence": cic_stream(M.pdm_modulator_2nd(M.sine(1, 0.0, n)))}
    for k, (f, *_rest) in enumerate(M.band_table()):
        out[f"{f:7.0f}Hz"] = cic_stream(M.pdm_modulator_2nd(M.sine(f, amp, n), seed=k))
    return out


def show(stims, gain):
    print(f"  SVF_W={C.SVF_W}  gain={gain}    bars per band (band 0 = 60 Hz)")
    for name, vals in stims.items():
        fb, _ = run_bank(vals, gain)
        print(f"   {name:>9}: " + " ".join(f"{b:2d}" for b in fb.bar))


def float_svf_peak(cic_vals, F, passes):
    """Ideal (floating point) Chamberlin SVF |B| peak, for precision checks."""
    q = 2 ** -C.Q_SHIFT_A + (2 ** -C.Q_SHIFT_B if C.Q_SHIFT_B else 0)
    L = B = 0.0
    pk = 0.0
    for i, v in enumerate(cic_vals):
        x = (M.cic_to_x(v) if i >= C.WARMUP else 0) / 2 ** (C.SVF_W - 1)
        for _ in range(passes):
            L += F * B
            H = x - L - q * B
            B += F * H
        if i > len(cic_vals) // 2:
            pk = max(pk, abs(B))
    return pk


if __name__ == "__main__":
    ap = argparse.ArgumentParser()
    ap.add_argument("--sweep", action="store_true")
    a = ap.parse_args()
    if not a.sweep:
        for amp, label in ((0.25, "-12 dBFS"), (0.0125, "-38 dBFS")):
            print(f"\nTones at {label}")
            st = stimuli(amp)
            for g in (0, 2):
                show(st, g)
        sys.exit()

    # ---- precision sweep: 60 Hz band, quiet tone, fixed vs float
    n = int(DUR * C.PDM_HZ)
    f0, F0, p0, _ = M.band_table()[0]
    print("60 Hz band |B| peak, fixed-point vs ideal float (ratio 1.00 = perfect)")
    for amp in (0.1, 0.01, 0.001):
        vals = cic_stream(M.pdm_modulator_2nd(M.sine(f0, amp, n), seed=3))
        line = f"  amp {20*math.log10(amp):6.1f} dBFS:"
        for W in (18, 20, 22, 24):
            C.SVF_W = W
            pk = run_bank(vals)[1][0]
            ideal = float_svf_peak(vals, F0 / 2 ** C.COEF_W, p0)
            line += f"  W={W}: {pk / 2 ** (W - 1) / ideal:5.2f}"
        print(line)
