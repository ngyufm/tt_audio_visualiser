/*
 * Time-multiplexed Chamberlin state-variable filter bank + level detector
 * ======================================================================
 *
 * For every audio sample x, and for each band k (centre f_k):
 *
 *     L = L + F*B             F = 2*sin(pi*f_k/fs)  (from band_rom)
 *     H = x - L - q*B         q = 1/Q, the damping (shifts only)
 *     B = B + F*H             B is the band-pass output
 *
 * Treble bands run those three lines twice per sample (2x oversampling),
 * because the Chamberlin SVF becomes unstable as F approaches 2 - q.
 *
 * One serial shift-and-add multiplier does every F*something product:
 *   each clock it looks at one bit of F (LSB first), adds the multiplicand to
 *   an accumulator if the bit is 1, then halves the accumulator.  After
 *   COEF_W clocks acc = floor(M * F / 2^COEF_W).  ~1 adder, no multiplier.
 *   The same adder also does the "L + product" and "B + product" updates.
 *
 * Per-band state lives in rotating queues: Lq[0], Bq[0], Pq[0] always belong
 * to the band being worked on.  When a band is finished every queue shifts by
 * one, so the next band slides into slot 0.  This avoids an N:1 multiplexer on
 * every state bit (which would cost far more area than the registers).
 *
 * Level detector, once per band per sample:
 *   mag  = |B|                       (ones'-complement abs, 1 LSB error)
 *   m    = sat(mag * 2^g / 2^MAG_SHIFT),   g = 2*gain_pin + tilt_k
 *   P    = max(m, P - decay)         fast attack, slow exponential decay
 *   bar  = 2*floor(log2 P) + next bit - LOG_OFFSET, clamped 0..15
 *
 * Beat detector (once per decay tick, ~95 Hz):
 *   avg  += P_bass - avg/32           avg/32 = running mean of the bass peak
 *   beat when P_bass > 1.5 * mean and P_bass >= BEAT_MIN, held >= BEAT_HOLD ticks
 *
 * The queues have no reset (saves area).  Instead the very first sample
 * after reset pushes zeros into every queue slot as the bands rotate past.
 */
`default_nettype none

module svf_bank #(
    parameter N_BANDS        = 8,
    parameter BAND_LOG2      = 3,
    parameter W              = 22,
    parameter CIC_W          = 19,
    parameter X_SHIFT        = 2,
    parameter COEF_W         = 16,
    parameter Q_SHIFT_A      = 1,
    parameter Q_SHIFT_B      = 0,
    parameter PEAK_W         = 12,
    parameter MAG_SHIFT      = 8,
    parameter DECAY_LOG2     = 9,
    parameter DECAY_SHIFT    = 4,
    parameter LOG_OFFSET     = 8,
    parameter WARMUP         = 2,
    parameter BEAT_AVG_SHIFT = 5,
    parameter BEAT_MIN       = 64,
    parameter BEAT_HOLD      = 8
) (
    input  wire                 clk,
    input  wire                 rst,
    input  wire [    CIC_W-1:0] x_raw,     // CIC output, stable while we work
    input  wire                 x_valid,
    input  wire [          1:0] gain,      // 0..3  ->  +0/+12/+24/+36 dB
    output reg                  bar_we,
    output reg  [BAND_LOG2-1:0] bar_idx,
    output reg  [          3:0] bar_val,
    output wire                 beat
);
  // ------------------------------------------------------------------ states
  localparam S_IDLE = 4'd0, S_MUL1 = 4'd1, S_UPDL = 4'd2, S_CALCH = 4'd3,
             S_MUL2 = 4'd4, S_UPDB = 4'd5, S_LEVEL = 4'd6, S_ROT = 4'd7,
             S_BEAT = 4'd8;
  localparam CYC_W = $clog2(COEF_W);
  localparam AVG_W = PEAK_W + BEAT_AVG_SHIFT;
  localparam integer CYC_LAST_I = COEF_W - 1;
  localparam integer BAND_LAST_I = N_BANDS - 1;
  localparam [CYC_W-1:0] CYC_LAST = CYC_LAST_I[CYC_W-1:0];
  localparam [BAND_LOG2-1:0] BAND_LAST = BAND_LAST_I[BAND_LOG2-1:0];
  localparam [5:0] LOG_OFF6 = LOG_OFFSET;

  reg [3:0] state;
  reg [BAND_LOG2-1:0] band;
  reg pass;
  reg [CYC_W-1:0] cyc;
  reg signed [W-1:0] acc;
  reg signed [W-1:0] hreg;
  reg tick;               // this sample applies peak decay + beat update
  reg [DECAY_LOG2-1:0] scnt;
  reg [1:0] warm;
  reg use_x;              // warm-up done: feed real audio
  reg clearing;           // first sample after reset: zero the queues
  reg [AVG_W-1:0] avg;
  reg [3:0] hold;

  // per-band rotating queues (slot 0 = current band)
  reg signed [W-1:0] Lq[0:N_BANDS-1];
  reg signed [W-1:0] Bq[0:N_BANDS-1];
  reg [PEAK_W-1:0] Pq[0:N_BANDS-1];

  // ------------------------------------------------------------------ ROM
  wire [COEF_W-1:0] F;
  wire two_pass;
  wire [1:0] tilt;
  band_rom rom (
      .band(band),
      .F(F),
      .two_pass(two_pass),
      .tilt(tilt)
  );

  // ------------------------------------------------------------------ input
  // centre the unsigned CIC output: subtract 2^(CIC_W-2) (only touches 2 MSBs)
  wire [CIC_W-1:0] xc = {x_raw[CIC_W-1:CIC_W-2] - 2'b01, x_raw[CIC_W-3:0]};
  wire signed [W-1:0] x_w = use_x ?
      ($signed({{(W - CIC_W) {xc[CIC_W-1]}}, xc}) <<< X_SHIFT) : {W{1'b0}};

  // ------------------------------------------------------------------ shared adder
  wire signed [W-1:0] L0 = Lq[0];
  wire signed [W-1:0] B0 = Bq[0];
  wire fbit = F[cyc];
  reg signed [W-1:0] opnd;
  always @(*) begin
    case (state)
      S_MUL1:  opnd = fbit ? B0 : {W{1'b0}};
      S_MUL2:  opnd = fbit ? hreg : {W{1'b0}};
      S_UPDL:  opnd = L0;
      default: opnd = B0;  // S_UPDB
    endcase
  end
  wire signed [W:0] sum = {acc[W-1], acc} + {opnd[W-1], opnd};

  function signed [W-1:0] sat_w1(input signed [W:0] v);  // W+1 -> W bits
    sat_w1 = (v[W] == v[W-1]) ? v[W-1:0] : {v[W], {(W - 1) {~v[W]}}};
  endfunction

  // ------------------------------------------------------------------ H = x - L - qB
  // work in W+2 bits so nothing can overflow before we saturate
  wire signed [W+1:0] B0x = {{2{B0[W-1]}}, B0};
  wire signed [W+1:0] L0x = {{2{L0[W-1]}}, L0};
  wire signed [W+1:0] x_x = {{2{x_w[W-1]}}, x_w};
  wire signed [W+1:0] qB_b = (Q_SHIFT_B != 0) ? (B0x >>> Q_SHIFT_B) : {(W + 2) {1'b0}};
  wire signed [W+1:0] qB = (B0x >>> Q_SHIFT_A) + qB_b;
  wire signed [W+1:0] h_full = x_x - L0x - qB;
  wire signed [W-1:0] h_sat =
      (h_full > $signed({3'b000, {(W - 1) {1'b1}}})) ? {1'b0, {(W - 1) {1'b1}}} :
      (h_full < $signed({3'b111, {(W - 1) {1'b0}}})) ? {1'b1, {(W - 1) {1'b0}}} :
      h_full[W-1:0];

  // ------------------------------------------------------------------ level detector
  localparam GW = 4;                       // gain 0..9 needs 4 bits
  localparam SHW = (W - 1) + 9;            // mag shifted left by up to 9
  wire [W-2:0] mag = B0[W-1] ? ~B0[W-2:0] : B0[W-2:0];
  wire [GW-1:0] g = {1'b0, gain, 1'b0} + {2'b00, tilt};
  // The low MAG_SHIFT bits of mag_sh are shifted out on purpose.
  /* verilator lint_off UNUSEDSIGNAL */
  wire [SHW-1:0] mag_sh = {{9{1'b0}}, mag} << g;
  /* verilator lint_on UNUSEDSIGNAL */
  wire [SHW-MAG_SHIFT-1:0] m_full = mag_sh[SHW-1:MAG_SHIFT];
  wire [PEAK_W-1:0] m = (|m_full[SHW-MAG_SHIFT-1:PEAK_W]) ? {PEAK_W{1'b1}} : m_full[PEAK_W-1:0];

  wire [PEAK_W-1:0] P0 = Pq[0];
  wire [PEAK_W-1:0] p_dec_amt = (P0 >> DECAY_SHIFT) == 0 ? 1 : (P0 >> DECAY_SHIFT);
  wire [PEAK_W-1:0] p_dec = (tick && P0 != 0) ? P0 - p_dec_amt : P0;
  wire [PEAK_W-1:0] p_new = (m > p_dec) ? m : p_dec;

  // leading-zero-count log, 2 steps per octave
  function [3:0] log_bar(input [PEAK_W-1:0] p);
    integer i;
    reg [5:0] lvl, d;
    begin
      lvl = 0;
      for (i = 1; i < PEAK_W; i = i + 1) if (p[i]) lvl = {i[4:0], p[i-1]};  // 2*i + next bit
      d = lvl - LOG_OFF6;
      if (lvl < LOG_OFF6) log_bar = 4'd0;
      else if (d > 6'd15) log_bar = 4'd15;
      else log_bar = d[3:0];
    end
  endfunction

  // ------------------------------------------------------------------ beat detector
  wire [PEAK_W-1:0] thr = avg[AVG_W-1:BEAT_AVG_SHIFT];
  wire [PEAK_W:0] thr15 = {1'b0, thr} + {2'b00, thr[PEAK_W-1:1]};
  wire hit = (P0 >= BEAT_MIN) && ({1'b0, P0} > thr15);
  assign beat = (hold != 0);

  // ------------------------------------------------------------------ sequencer
  integer k;
  always @(posedge clk) begin
    // queues: no reset, rotate on S_ROT
    if (state == S_ROT) begin
      for (k = 0; k < N_BANDS - 1; k = k + 1) begin
        Lq[k] <= Lq[k+1];
        Bq[k] <= Bq[k+1];
        Pq[k] <= Pq[k+1];
      end
      Lq[N_BANDS-1] <= clearing ? {W{1'b0}} : L0;
      Bq[N_BANDS-1] <= clearing ? {W{1'b0}} : B0;
      Pq[N_BANDS-1] <= clearing ? {PEAK_W{1'b0}} : P0;
    end else if (state == S_UPDL) begin
      Lq[0] <= sat_w1(sum);
    end else if (state == S_UPDB) begin
      Bq[0] <= sat_w1(sum);
    end else if (state == S_LEVEL) begin
      Pq[0] <= p_new;
    end
  end

  always @(posedge clk) begin
    if (rst) begin
      state    <= S_IDLE;
      band     <= 0;
      pass     <= 1'b0;
      cyc      <= 0;
      acc      <= 0;
      hreg     <= 0;
      tick     <= 1'b0;
      scnt     <= 0;
      warm     <= 0;
      use_x    <= 1'b0;
      clearing <= 1'b1;
      avg      <= 0;
      hold     <= 0;
      bar_we   <= 1'b0;
      bar_idx  <= 0;
      bar_val  <= 0;
    end else begin
      bar_we <= 1'b0;
      case (state)
        S_IDLE:
        if (x_valid) begin
          tick  <= &scnt;
          scnt  <= scnt + 1'b1;
          use_x <= (warm == WARMUP);
          if (warm != WARMUP) warm <= warm + 1'b1;
          band  <= 0;
          pass  <= 1'b0;
          cyc   <= 0;
          acc   <= 0;
          state <= S_MUL1;
        end

        S_MUL1, S_MUL2: begin
          acc <= sum[W:1];  // add (or not), then halve
          cyc <= cyc + 1'b1;
          if (cyc == CYC_LAST) state <= (state == S_MUL1) ? S_UPDL : S_UPDB;
        end

        S_UPDL: begin  // Lq[0] <= L + F*B (in the queue block above)
          acc   <= 0;
          state <= S_CALCH;
        end

        S_CALCH: begin  // register H so the multiplier sees a clean value
          hreg  <= h_sat;
          state <= S_MUL2;
        end

        S_UPDB: begin  // Bq[0] <= B + F*H
          acc <= 0;
          if (two_pass && !pass) begin
            pass  <= 1'b1;
            state <= S_MUL1;
          end else begin
            state <= S_LEVEL;
          end
        end

        S_LEVEL: state <= S_ROT;  // Pq[0] <= p_new

        S_ROT: begin
          bar_we  <= 1'b1;
          bar_idx <= band;
          bar_val <= clearing ? 4'd0 : log_bar(P0);
          pass    <= 1'b0;
          band    <= band + 1'b1;
          if (band == BAND_LAST) begin
            clearing <= 1'b0;
            state    <= S_BEAT;
          end else begin
            state <= S_MUL1;
          end
        end
        // The queues have rotated all the way round, so Pq[0] is band 0 again.
        S_BEAT: begin
          if (tick) begin
            avg <= avg + {{BEAT_AVG_SHIFT{1'b0}}, P0} - {{BEAT_AVG_SHIFT{1'b0}}, thr};
            if (hit) hold <= BEAT_HOLD;
            else if (hold != 0) hold <= hold - 1'b1;
          end
          state <= S_IDLE;
        end

        default: state <= S_IDLE;
      endcase
    end
  end

endmodule
