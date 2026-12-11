"""Bit-exact Python reference model of the whole visualiser.

Everything here uses Python integers with exactly the same widths, rounding
(floor = arithmetic shift right) and saturation as the Verilog, so the cocotb
tests can compare the chip's bar heights against this model number-for-number.

Pipeline:  PDM bits -> CIC decimator -> SVF filter bank -> |B| -> gain ->
           peak hold -> log2 -> bar height 0..15  -> colour per LED
"""
import math
import random

try:
    from . import config as C
except ImportError:            # run as a plain script
    import config as C


# =========================================================== helpers
def sat(v, w):
    """Clamp v to a w-bit signed range."""
    lo, hi = -(1 << (w - 1)), (1 << (w - 1)) - 1
    return lo if v < lo else hi if v > hi else v


def ashift(v, s):
    """Shift left by s (right if s < 0, rounding toward -inf like >>>)."""
    return v << s if s >= 0 else v >> -s


def wrap_u(v, w):
    """Unsigned w-bit wrap-around (what a plain w-bit adder does)."""
    return v & ((1 << w) - 1)


# =========================================================== coefficients
def band_table(n=C.N_BANDS):
    """Return [(f_centre, F_int, passes, tilt)] - exactly what the ROM holds.

    Chamberlin SVF tuning: F = 2*sin(pi*f/fs_eff), fs_eff = fs * passes.
    tilt: extra 6 dB steps of gain for treble bands.  Real music has much more
    energy in the bass (roughly -3 dB/octave), so without tilt the right half of
    the display would always look dead.
    """
    rows = []
    for k, f in enumerate(C.band_freqs(n)):
        passes = 2 if f > C.FS / C.TWO_PASS_DIV else 1
        F = 2 * math.sin(math.pi * f / (C.FS * passes))
        F_int = round(F * (1 << C.COEF_W))
        assert 0 < F_int < (1 << C.COEF_W), f"band {k}: F={F} does not fit Q0.{C.COEF_W}"
        octaves = math.log2(f / C.F_LO)
        tilt = min(3, int(octaves / 2.5))      # +6 dB every 2.5 octaves, max +18 dB
        rows.append((f, F_int, passes, tilt))
    return rows


# =========================================================== PDM sources
def pdm_modulator_2nd(signal, seed=1):
    """2nd-order delta-sigma modulator: stands in for a MEMS PDM microphone.

    signal: iterable of floats in [-1, 1] at the PDM rate.  Yields 0/1 bits.
    """
    rnd = random.Random(seed)
    i1 = i2 = 0.0
    y = 0.0
    for s in signal:
        i1 += s - y
        i2 += i1 - y
        bit = 1 if i2 + rnd.uniform(-1e-3, 1e-3) >= 0 else 0
        y = 1.0 if bit else -1.0
        yield bit


def sine(freq, amp, n, fs=C.PDM_HZ, phase=0.0):
    w = 2 * math.pi * freq / fs
    return (amp * math.sin(w * i + phase) for i in range(n))


# =========================================================== CIC decimator
class CIC:
    """N integrators at PDM rate, decimate by R, N combs.

    Register-transfer behaviour (matches cic.v):
      * integrators update together each PDM sample, each one adding the
        *previous* value of the stage before it (pipelined form),
      * when R PDM samples have been integrated, the last integrator is
        handed to the comb chain.  Combs are evaluated one after another
        (time-multiplexed through one subtractor) - same result as a chain.
    All registers are CIC_W bits and simply wrap: Hogenauer showed the final
    result is still correct as long as the register holds the output range.
    """

    def __init__(self, n=C.CIC_N, r=C.CIC_R, w=C.CIC_W):
        self.n, self.r, self.w = n, r, w
        self.integ = [0] * n
        self.delay = [0] * n
        self.count = 0

    def push(self, bit):
        """Feed one PDM bit; returns a new sample (unsigned) or None."""
        old = self.integ[:]
        self.integ[0] = wrap_u(old[0] + bit, self.w)
        for j in range(1, self.n):
            self.integ[j] = wrap_u(old[j] + old[j - 1], self.w)
        self.count = (self.count + 1) % self.r
        if self.count:
            return None
        v = self.integ[-1]
        for j in range(self.n):
            v, self.delay[j] = wrap_u(v - self.delay[j], self.w), v
        return v


def cic_to_x(v):
    """Centre the unsigned CIC output and scale it into the SVF word."""
    centred = v - (1 << (C.CIC_W - 2))
    return ashift(centred, C.X_SHIFT)


# =========================================================== filter bank
def mul(a, f):
    """What the serial shift-add multiplier produces: floor(a*F / 2^COEF_W)."""
    return (a * f) >> C.COEF_W


def log_bar(p):
    """Leading-zero-count log: 2 steps per octave (~3 dB per LED)."""
    if p == 0:
        return 0
    msb = p.bit_length() - 1
    nxt = (p >> (msb - 1)) & 1 if msb >= 1 else 0
    return max(0, min(15, 2 * msb + nxt - C.LOG_OFFSET))


class FilterBank:
    def __init__(self, n=C.N_BANDS):
        self.n = n
        self.table = band_table(n)
        self.L = [0] * n
        self.B = [0] * n
        self.P = [0] * n
        self.bar = [0] * n
        self.sample_count = 0
        self.avg = 0            # beat detector running average (PEAK_W + BEAT_AVG_SHIFT bits)
        self.beat_hold = 0
        self.beat = 0

    def qB(self, b):
        return (b >> C.Q_SHIFT_A) + ((b >> C.Q_SHIFT_B) if C.Q_SHIFT_B else 0)

    def step(self, x, gain_sel=0):
        """Process one audio sample through every band."""
        W = C.SVF_W
        tick = (self.sample_count & ((1 << C.DECAY_LOG2) - 1)) == (1 << C.DECAY_LOG2) - 1
        self.sample_count += 1
        for k, (_, F, passes, tilt) in enumerate(self.table):
            L, B = self.L[k], self.B[k]
            for _ in range(passes):
                L = sat(L + mul(B, F), W)
                H = sat(x - L - self.qB(B), W)
                B = sat(B + mul(H, F), W)
            self.L[k], self.B[k] = L, B
            # ---- level detector
            mag = B if B >= 0 else ~B          # ones' complement |B| (= -B-1)
            g = 2 * gain_sel + tilt
            m = min(ashift(mag, g - C.MAG_SHIFT), (1 << C.PEAK_W) - 1)
            p = self.P[k]
            if tick and p:
                p -= max(p >> C.DECAY_SHIFT, 1)
            p = max(p, m)
            self.P[k] = p
            self.bar[k] = log_bar(p)
        if tick:
            self._beat()
        return self.bar

    def _beat(self):
        bass = self.P[0]
        thr = self.avg >> C.BEAT_AVG_SHIFT
        hit = bass >= C.BEAT_MIN and bass > thr + (thr >> 1)
        if hit:
            self.beat_hold = C.BEAT_HOLD
        elif self.beat_hold:
            self.beat_hold -= 1
        self.beat = 1 if self.beat_hold else 0
        # avg += bass - avg/32   (so avg ~= 32 * mean(bass))
        self.avg += bass - (self.avg >> C.BEAT_AVG_SHIFT)


# =========================================================== whole chain
def run_pdm(bits, gain_sel=0, on_sample=None):
    cic, fb = CIC(), FilterBank()
    n_out = 0
    for b in bits:
        v = cic.push(b)
        if v is not None:
            fb.step(cic_to_x(v) if n_out >= C.WARMUP else 0, gain_sel)
            n_out += 1
            if on_sample:
                on_sample(fb)
    return fb


# =========================================================== LEDs
HUES = [  # 4-bit (R, G, B) rainbow for palette 0
    (15, 0, 0), (15, 6, 0), (12, 12, 0), (0, 15, 0),
    (0, 12, 8), (0, 6, 15), (6, 0, 15), (12, 0, 10),
]


def test_pattern_height(frame, col):
    t = ((frame >> 4) + 4 * col) & 31
    return t if t < 16 else 31 - t


def led_colour(col, row, h, palette, brightness):
    """GRB bytes for one LED.  row 0 = bottom.  h = bar height 0..15."""
    r4 = (row * 16) // C.N_ROWS         # row scaled to 0..15
    lit = r4 < h or h == 15             # full column at h=15 doubles as a clip light
    if not lit:
        return (0, 0, 0)
    if palette == 0:                    # rainbow across columns
        rgb = HUES[(col * 8) // C.N_COLS]
    elif palette == 1:                  # VU meter: green / yellow / red
        rgb = (0, 15, 0) if r4 < 10 else (15, 15, 0) if r4 < 14 else (15, 0, 0)
    elif palette == 2:                  # fire: red at the bottom -> yellow on top
        rgb = (15, r4, 0)
    else:                               # ice: blue -> cyan -> white
        rgb = (r4 if r4 >= 12 else 0, r4, 15)
    sh = brightness + 1
    r, g, b = (v << sh for v in rgb)
    return (g, r, b)                    # WS2812 wants G, R, B


def led_xy(i):
    """Serpentine mapping from chain index to (col, row)."""
    col, rr = divmod(i, C.N_ROWS)
    row = rr if col % 2 == 0 else C.N_ROWS - 1 - rr
    return col, row


def render_frame(heights, palette=0, brightness=0):
    out = []
    for i in range(C.N_COLS * C.N_ROWS):
        col, row = led_xy(i)
        out.append(led_colour(col, row, heights[col], palette, brightness))
    return out
