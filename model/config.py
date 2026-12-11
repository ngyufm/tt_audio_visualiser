"""Single source of truth for every design parameter.

Both the Python reference model and the ROM generator (gen_rom.py) read this
file, and gen_rom.py writes the matching Verilog `localparam`s into
src/vis_params.vh.  Change a number here, re-run `python model/gen_rom.py`,
and the RTL, the model and the cocotb tests all stay in step.
"""
import math

# ---------------------------------------------------------------- clocks
# 25 MHz, not 50: on GF180 a 23-bit add + saturate takes ~30 ns at the slow
# corner (125 C, 3.0 V), so 50 MHz only closed timing on typical silicon.
CLK_HZ = 25_000_000
PDM_DIV = 8                       # PDM clock = clk / 8 = 3.125 MHz
PDM_HZ = CLK_HZ / PDM_DIV

# ---------------------------------------------------------------- CIC
CIC_N = 3                         # order (number of integrator/comb pairs)
CIC_R = 64                        # decimation ratio
CIC_W = 1 + CIC_N * int(math.log2(CIC_R))   # Hogenauer: Bin + N*log2(R) = 19
FS = PDM_HZ / CIC_R               # 48 828.125 Hz audio sample rate

# ---------------------------------------------------------------- filter bank
N_BANDS = 8                       # must be a power of two (8 or 16)
F_LO, F_HI = 60.0, 12_000.0       # centre of first / last band
SVF_W = 22                        # state word width (signed); see docs/info.md
COEF_W = 16                       # F coefficient: unsigned Q0.16 (must be < 1.0)
# Damping q = 2^-Q_SHIFT_A + 2^-Q_SHIFT_B (Q_SHIFT_B = 0 means "no 2nd term").
# Q (selectivity) = 1/q.  No multiplier needed: q*B is just shifts and an add.
#  8 bands (~1.1 octave apart):  q = 1/2          -> Q = 2    neighbour -11 dB
# 16 bands (~0.5 octave apart):  q = 1/4 + 1/8    -> Q = 2.67 neighbour  -7 dB
Q_SHIFT_A, Q_SHIFT_B = (1, 0) if N_BANDS <= 8 else (2, 3)
# A band whose centre is above FS/TWO_PASS_DIV runs the SVF twice per sample
# (2x oversampling) because the Chamberlin SVF goes unstable as F -> 2-q.
TWO_PASS_DIV = 12

# The CIC output (0 .. 2^(CIC_W-1)) is centred and scaled so that PDM full
# scale maps to +/- 1/4 of the SVF word.  That leaves 4x headroom for the
# resonant gain (1/q) inside the filter.
X_SHIFT = SVF_W - 3 - (CIC_W - 2)  # left shift applied to (cic - 2^(CIC_W-2))
# The first CIC_N-1 decimator outputs after reset are a start-up transient
# (integrators begin at 0, not at mid-scale).  Feed zeros instead.
WARMUP = CIC_N - 1

# ---------------------------------------------------------------- level / peak
PEAK_W = 12                       # peak-hold register width per band
# |B| is shifted right by MAG_SHIFT - gain before entering the peak register.
# gain = 2 * uio_in[1:0] + band_tilt, so 0..9 (6 dB per step).
# Bandpass gain at the centre frequency is 1/q, so a full-scale tone gives
# |B| ~ 2^(SVF_W-1) * 1/4 * 1/q.  MAG_SHIFT puts that at the top of PEAK_W.
MAG_SHIFT = SVF_W - 2 - PEAK_W    # 8
GAIN_MAX = 2 * 3 + 3
DECAY_LOG2 = 9                    # decay tick every 2^9 samples (~95 Hz)
DECAY_SHIFT = 4                   # P -= P >> 4 per tick  (~0.56 dB/tick ~ 53 dB/s)
LOG_OFFSET = 8                    # bar = 2*msb(P) + next_bit - LOG_OFFSET, 0..15

# ---------------------------------------------------------------- beat detector
BEAT_AVG_SHIFT = 5                # running average time constant: 32 ticks (~0.34 s)
BEAT_MIN = 64                     # ignore bass peaks below this
BEAT_HOLD = 8                     # keep flash on for >= 8 ticks (~84 ms)

# ---------------------------------------------------------------- LEDs
N_COLS = N_BANDS
N_ROWS = 16                       # LEDs per column (power of two)
T_BIT = 31                        # 1.24 us  (WS2812: 1.25 us +/- 600 ns)
T0H = 10                          # 0.40 us  (spec 0.40 +/- 0.15)
T1H = 20                          # 0.80 us  (spec 0.80 +/- 0.15)
RESET_LEDS = 11                   # 11 "phantom" LEDs x 24 bits x 1.24 us = 327 us low


def band_freqs(n=N_BANDS):
    """Log-spaced centre frequencies from F_LO to F_HI."""
    return [F_LO * (F_HI / F_LO) ** (k / (n - 1)) for k in range(n)]
