/*
 * Tang Primer 20K + Dock demo for tt_um_ngyufm_visualiser
 * =======================================================
 *
 * The ASIC design (src/) is used unchanged.  This wrapper plays the part of
 * the Tiny Tapeout demo board AND of the outside world:
 *
 *   test-signal generator  ->  PDM  ->  [ the chip ]  ->  WS2812 stream
 *                                                            |
 *            decode it back into 8 bar heights  <------------+
 *                 |
 *                 +-> PMOD 1 : one LED per band, brightness = bar height
 *                 +-> PMOD 2 : 8-segment level meter of the loudest band
 *                 +-> RGB LED: colour of the loudest band
 *
 * The Dock has no microphone, so a sine generator + 2nd-order delta-sigma
 * modulator acts as one: it is clocked by the chip's own PDM clock pin and
 * presents a new bit after every rising edge, exactly like a MEMS mic.
 *
 * Clock: 27 MHz -> rPLL 50.14 MHz -> its built-in /2 output = 25.07 MHz.
 * (25 MHz straight from the PLL is impossible: the phase detector input
 * would be 27/14 = 1.9 MHz, below the 3 MHz minimum.)
 *
 * Keys (active low)              Onboard LEDs (active low)
 *   KEY1 T10 : next source         LED0 : beat (uo_out[3])
 *   KEY2 T3  : gain 0..3           LED4..1 : source number (binary)
 *   KEY3 T2  : test pattern        LED5 : test pattern on
 *   KEY4 D7  : palette (ext strip)
 *   KEY5 C7  : reset (hold)
 *
 * Sources: 0 log sweep 40 Hz-14 kHz (4 s)   1..8 steady tone at band 0..7
 *          9 "kick drum" 55 Hz bursts
 *
 * Pressing KEY2 shows the gain on PMOD 2 for ~1.3 s (1-4 LEDs).
 */
`default_nettype none

module fpga_top #(
    parameter LED_ACTIVE_LOW  = 1,  // Dock LEDs
    parameter PMOD_ACTIVE_LOW = 1   // Sipeed PMOD 8-LED module
) (
    input  wire       clk27,
    input  wire [4:0] key_n,       // T10 T3 T2 D7 C7
    output wire [5:0] led,         // onboard
    output wire       rgb_led,     // onboard WS2812 (T9)
    output wire [7:0] pmod1,       // LED module: one LED per band
    output wire [7:0] pmod2        // LED module: level meter
);
  // ================================================================== clock
  wire clk, pll_lock;
`ifdef SIM
  assign clk = clk27;              // testbench drives 25 MHz directly
  assign pll_lock = 1'b1;
`else
  rPLL #(
      .FCLKIN          ("27"),
      .DEVICE          ("GW2A-18"),
      .IDIV_SEL        (6),           // /7   -> 3.857 MHz phase detector (min 3 MHz)
      .FBDIV_SEL       (12),          // x13  -> 50.14 MHz on CLKOUT
      .ODIV_SEL        (16),          // VCO = 802 MHz
      .DYN_IDIV_SEL    ("false"),
      .DYN_FBDIV_SEL   ("false"),
      .DYN_ODIV_SEL    ("false"),
      .PSDA_SEL        ("0000"),
      .DYN_DA_EN       ("false"),
      .DUTYDA_SEL      ("1000"),
      .CLKOUT_FT_DIR   (1'b1),
      .CLKOUTP_FT_DIR  (1'b1),
      .CLKOUT_DLY_STEP (0),
      .CLKOUTP_DLY_STEP(0),
      .CLKFB_SEL       ("internal"),
      .CLKOUT_BYPASS   ("false"),
      .CLKOUTP_BYPASS  ("false"),
      .CLKOUTD_BYPASS  ("false"),
      .DYN_SDIV_SEL    (2),           // CLKOUTD = CLKOUT / 2 = 25.07 MHz
      .CLKOUTD_SRC     ("CLKOUT"),
      .CLKOUTD3_SRC    ("CLKOUT")
  ) pll (
      .CLKOUT  (),
      .LOCK    (pll_lock),
      .CLKOUTP (),
      .CLKOUTD (clk),
      .CLKOUTD3(),
      .RESET   (1'b0),
      .RESET_P (1'b0),
      .CLKIN   (clk27),
      .CLKFB   (1'b0),
      .FBDSEL  (6'b0),
      .IDSEL   (6'b0),
      .ODSEL   (6'b0),
      .PSDA    (4'b0),
      .DUTYDA  (4'b0),
      .FDLY    (4'b0)
  );
`endif

  // ================================================================== reset
  reg [15:0] por = 0;  // ~1.3 ms after PLL lock (2^15 clocks), or while KEY5 is held
  always @(posedge clk)
    if (!pll_lock || !key_n[4]) por <= 0;
    else if (!por[15]) por <= por + 1'b1;
  wire rst_n = por[15];
  wire rst = ~rst_n;

  // ================================================================== keys
  wire k_src, k_gain, k_test, k_pal;
  debounce db0 (.clk(clk), .btn_n(key_n[0]), .press(k_src));
  debounce db1 (.clk(clk), .btn_n(key_n[1]), .press(k_gain));
  debounce db2 (.clk(clk), .btn_n(key_n[2]), .press(k_test));
  debounce db3 (.clk(clk), .btn_n(key_n[3]), .press(k_pal));

  reg [3:0] source = 0;
  reg [1:0] gain = 0, palette = 0;
  reg test_mode = 0;
  reg [24:0] osd = 0;  // >0: PMOD 2 shows the gain (~1.3 s)
  always @(posedge clk) begin
    if (k_src) source <= (source == 4'd9) ? 4'd0 : source + 1'b1;
    if (k_gain) begin
      gain <= gain + 1'b1;
      osd  <= {25{1'b1}};
    end else if (osd != 0) osd <= osd - 1'b1;
    if (k_test) test_mode <= ~test_mode;
    if (k_pal) palette <= palette + 1'b1;
  end

  // ================================================================== the chip
  wire [7:0] uo_out, uio_out, uio_oe;
  wire pdm_in;
  tt_um_ngyufm_visualiser chip (
      .ui_in  ({1'b0, test_mode, palette, 2'd1, 1'b0, pdm_in}),
      .uo_out (uo_out),
      .uio_in ({6'b0, gain}),
      .uio_out(uio_out),
      .uio_oe (uio_oe),
      .ena    (1'b1),
      .clk    (clk),
      .rst_n  (rst_n)
  );
  wire chip_ws = uo_out[0];
  wire chip_pdm_clk = uo_out[1];
  wire beat = uo_out[3];

  // ================================================================== fake microphone
  wire mic_bit;
  test_source src (
      .clk    (clk),
      .rst    (rst),
      .pdm_clk(chip_pdm_clk),
      .mode   (source),
      .bit_o  (mic_bit)
  );
  assign pdm_in = mic_bit;

  // ================================================================== read the LEDs back
  wire [8*5-1:0] heights;  // lit LEDs per column, 0..16
  ws2812_decode dec (
      .clk    (clk),
      .rst    (rst),
      .ws     (chip_ws),
      .heights(heights)
  );

  // loudest band
  reg [4:0] hmax;
  reg [2:0] kmax;
  integer m;
  always @(*) begin
    hmax = 0;
    kmax = 0;
    for (m = 0; m < 8; m = m + 1)
      if (heights[m*5+:5] > hmax) begin
        hmax = heights[m*5+:5];
        kmax = m[2:0];
      end
  end

  // ================================================================== PMOD 1: band brightness
  // LEDs look roughly logarithmic to the eye, so double the duty every 2 steps.
  function [7:0] duty(input [4:0] h);
    case (h)
      5'd0: duty = 0;     5'd1: duty = 1;    5'd2: duty = 2;    5'd3: duty = 3;
      5'd4: duty = 4;     5'd5: duty = 6;    5'd6: duty = 8;    5'd7: duty = 11;
      5'd8: duty = 16;    5'd9: duty = 22;   5'd10: duty = 32;  5'd11: duty = 45;
      5'd12: duty = 64;   5'd13: duty = 90;  5'd14: duty = 128; 5'd15: duty = 180;
      default: duty = 255;
    endcase
  endfunction
  reg [14:0] pwm_cnt = 0;  // 25 MHz / 32768 = 763 Hz PWM, no flicker
  always @(posedge clk) pwm_cnt <= pwm_cnt + 1'b1;
  wire [7:0] pwm = pwm_cnt[14:7];
  wire [7:0] band_on, meter;
  genvar g;
  generate
    for (g = 0; g < 8; g = g + 1) begin : g_leds
      wire [4:0] h = heights[g*5+:5];
      wire [7:0] d = duty(h);
      assign band_on[g] = (h != 0) && (pwm < d || d == 8'd255);
      // PMOD 2: level meter of the loudest band, or the gain just after KEY2
      assign meter[g] = (osd != 0) ? (g <= gain) : (2 * g + 1 <= hmax);
    end
  endgenerate

  assign pmod1 = PMOD_ACTIVE_LOW ? ~band_on : band_on;
  assign pmod2 = PMOD_ACTIVE_LOW ? ~meter : meter;

  // ================================================================== RGB LED: loudest band colour
  reg [3:0] hr, hg, hb;
  always @(*) begin
    case (kmax)  // same rainbow as palette 0 of the chip
      3'd0: {hr, hg, hb} = {4'd15, 4'd0, 4'd0};
      3'd1: {hr, hg, hb} = {4'd15, 4'd6, 4'd0};
      3'd2: {hr, hg, hb} = {4'd12, 4'd12, 4'd0};
      3'd3: {hr, hg, hb} = {4'd0, 4'd15, 4'd0};
      3'd4: {hr, hg, hb} = {4'd0, 4'd12, 4'd8};
      3'd5: {hr, hg, hb} = {4'd0, 4'd6, 4'd15};
      3'd6: {hr, hg, hb} = {4'd6, 4'd0, 4'd15};
      default: {hr, hg, hb} = {4'd12, 4'd0, 4'd10};
    endcase
  end
  wire [8:0] sr = hr * hmax, sg = hg * hmax, sb = hb * hmax;  // up to 240
  ws2812_one rgb (
      .clk (clk),
      .rst (rst),
      .grb ({sg[8:1], sr[8:1], sb[8:1]}),  // halved: the onboard LED is bright
      .dout(rgb_led)
  );

  // ================================================================== onboard LEDs
  wire [5:0] led_on = {test_mode, source, beat};
  assign led = LED_ACTIVE_LOW ? ~led_on : led_on;

  wire _unused = &{uio_out, uio_oe, uo_out[7:4], 1'b0};

endmodule


// ---------------------------------------------------------------------------
// Sine / sweep / kick generator + 2nd-order delta-sigma modulator.
// Updates once per rising edge of the chip's PDM clock.
module test_source (
    input  wire       clk,
    input  wire       rst,
    input  wire       pdm_clk,
    input  wire [3:0] mode,
    output reg        bit_o
);
  reg pdm_q;
  always @(posedge clk) pdm_q <= pdm_clk;
  wire tick = pdm_clk & ~pdm_q;  // rising edge: a mic drives new data now

  reg [31:0] phase, sweep_inc;
  reg [11:0] sweep_div;
  reg [20:0] kick_cnt;
  wire [31:0] lo, hi, band_inc;
  sweep_limits lim (.lo(lo), .hi(hi));
  tone_inc tinc (.band(mode == 4'd9 ? 4'd15 : mode - 4'd1), .inc(band_inc));
  wire [31:0] inc = (mode == 4'd0) ? sweep_inc : band_inc;

  wire signed [15:0] s;
  sine_lut lut (.idx(phase[31:24]), .y(s));
  // kick: 55 Hz on for 84 ms out of every 671 ms (~90 bpm)
  wire signed [15:0] x = (mode == 4'd9 && kick_cnt[20:18] != 0) ? 16'sd0 : s;

  // delta-sigma: integrate (input - feedback) twice, output the sign
  reg signed [19:0] i1;
  reg signed [23:0] i2;
  wire signed [19:0] fb1 = bit_o ? 20'sd32768 : -20'sd32768;
  wire signed [19:0] i1_n = i1 + x - fb1;
  wire signed [23:0] i2_n = i2 + i1_n - fb1;

  always @(posedge clk) begin
    if (rst) begin
      phase <= 0;
      sweep_inc <= 0;
      sweep_div <= 0;
      kick_cnt <= 0;
      i1 <= 0;
      i2 <= 0;
      bit_o <= 1'b0;
    end else if (tick) begin
      phase <= phase + inc;
      kick_cnt <= kick_cnt + 1'b1;
      // exponential sweep: inc *= (1 + 1/1024) every 2048 PDM clocks (~4 s total)
      sweep_div <= sweep_div + 1'b1;
      if (sweep_inc < lo || sweep_inc > hi) sweep_inc <= lo;
      else if (&sweep_div) sweep_inc <= sweep_inc + (sweep_inc >> 10);
      i1 <= i1_n;
      i2 <= i2_n;
      bit_o <= (i2_n >= 0);
    end
  end
endmodule


// ---------------------------------------------------------------------------
// Decode a WS2812 stream and count lit LEDs per column (8 columns x 16).
// At 25 MHz a '1' is high for 20 clocks, a '0' for 10; > 50 us low = end of frame.
module ws2812_decode (
    input  wire          clk,
    input  wire          rst,
    input  wire          ws,
    output reg  [8*5-1:0] heights
);
  reg ws_q;
  reg [5:0] hi_cnt;
  reg [11:0] lo_cnt;
  reg [4:0] bitn;
  reg [7:0] led_idx;
  reg any;
  reg [8*5-1:0] acc;

  always @(posedge clk) begin
    ws_q <= ws;
    if (rst) begin
      hi_cnt <= 0;
      lo_cnt <= 0;
      bitn <= 0;
      led_idx <= 0;
      any <= 1'b0;
      acc <= 0;
      heights <= 0;
    end else begin
      if (ws) begin
        if (!(&hi_cnt)) hi_cnt <= hi_cnt + 1'b1;
        lo_cnt <= 0;
      end else if (!(&lo_cnt)) lo_cnt <= lo_cnt + 1'b1;

      if (ws_q && !ws) begin  // falling edge: one bit received
        hi_cnt <= 0;
        if (bitn == 5'd23) begin
          bitn <= 0;
          any <= 1'b0;
          if ((any || hi_cnt > 15) && led_idx < 128)
            acc[led_idx[6:4]*5+:5] <= acc[led_idx[6:4]*5+:5] + 1'b1;
          led_idx <= led_idx + 1'b1;
        end else begin
          bitn <= bitn + 1'b1;
          if (hi_cnt > 15) any <= 1'b1;
        end
      end

      if (lo_cnt == 12'd1250) begin  // 50 us low: frame finished
        if (led_idx == 128) heights <= acc;
        acc <= 0;
        led_idx <= 0;
        bitn <= 0;
        any <= 1'b0;
      end
    end
  end
endmodule


// ---------------------------------------------------------------------------
// Drive a single WS2812 with a 24-bit GRB value, refreshed every ~350 us.
// 25 MHz: 31-clock bits, 10/20 clocks high, 320 us latch gap.
module ws2812_one (
    input  wire        clk,
    input  wire        rst,
    input  wire [23:0] grb,
    output reg         dout
);
  reg [4:0] tcnt;
  reg [4:0] bitn;
  reg [12:0] gap;
  reg [23:0] word;
  wire b = word[23 - bitn];
  always @(posedge clk) begin
    if (rst) begin
      tcnt <= 0;
      bitn <= 0;
      gap <= 0;
      word <= 0;
      dout <= 1'b0;
    end else if (gap != 0) begin  // latch gap (>= 300 us low)
      dout <= 1'b0;
      gap <= gap - 1'b1;
      if (gap == 1) word <= grb;
    end else begin
      dout <= tcnt < (b ? 5'd20 : 5'd10);
      if (tcnt == 5'd30) begin
        tcnt <= 0;
        if (bitn == 5'd23) begin
          bitn <= 0;
          gap <= 13'd8000;  // 320 us
        end else bitn <= bitn + 1'b1;
      end else tcnt <= tcnt + 1'b1;
    end
  end
endmodule


// ---------------------------------------------------------------------------
// Synchronise an active-low push button, ignore bounces shorter than ~20 ms,
// and pulse `press` for one clock when it goes down.
module debounce (
    input  wire clk,
    input  wire btn_n,
    output reg  press
);
  reg [1:0] sync = 2'b11;
  reg [18:0] cnt = 0;
  reg state = 1'b0;  // 1 = pressed
  always @(posedge clk) begin
    sync  <= {sync[0], btn_n};
    press <= 1'b0;
    if (~sync[1] == state) cnt <= 0;
    else begin
      cnt <= cnt + 1'b1;
      if (&cnt) begin
        state <= ~sync[1];
        press <= ~sync[1];
      end
    end
  end
endmodule
