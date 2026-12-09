/*
 * Tang Primer 20K (GW2A-LV18PG256C8/I7) + Dock wrapper for tt_um_ngyufm_visualiser
 * ===============================================================================
 *
 * The ASIC design is used unchanged.  This wrapper only provides what the
 * Tiny Tapeout chip gets from its demo board: a ~50 MHz clock, a reset, and
 * something to drive the ui_in / uio_in pins - here the Dock's buttons.
 *
 * Clock: 27 MHz crystal -> rPLL -> 27 * 13 / 7 = 50.14 MHz (0.3 % fast; the
 * GW2A PLL needs >= 3 MHz at its phase detector, so exactly 50 MHz is not
 * possible from 27 MHz).
 *
 * Buttons (each press steps a setting, LEDs show it):
 *   T3     : reset (hold)
 *   T10    : test pattern on/off
 *   T2     : palette   0..3
 *   D7     : brightness 0..3
 *   C7     : gain      0..3  (0 / +12 / +24 / +36 dB)
 *
 * Jumper inputs on the PMOD (internal pull-down = 0 when unconnected):
 *   P16 : 1 = line-in (DIY delta-sigma) mode
 *   R8  : PDM sample edge select
 *
 * LEDs: 0 beat, 1 test pattern, 3:2 palette, 5:4 gain
 */
`default_nettype none

module fpga_top #(
    parameter LED_ACTIVE_LOW = 1
) (
    input  wire       clk27,
    input  wire       btn_rst_n,   // T3
    input  wire       btn_test_n,  // T10
    input  wire       btn_pal_n,   // T2
    input  wire       btn_bri_n,   // D7
    input  wire       btn_gain_n,  // C7
    output wire [5:0] led,
    output wire       rgb_led,     // on-board WS2812 (shows LED 0 of the chain)
    // PMOD
    output wire       ws_out,      // T6  : WS2812 data to the LED matrix
    output wire       pdm_clk,     // R16 : PDM clock to the microphone
    input  wire       pdm_dat,     // P6  : PDM data / comparator output
    output wire       ds_fb,       // P15 : delta-sigma feedback
    output wire       beat_out,    // T7
    input  wire       linein_sel,  // P16
    input  wire       edge_sel     // R8
);
  // ------------------------------------------------------------------ clock
  wire clk, pll_lock;
  rPLL #(
      .FCLKIN          ("27"),
      .DEVICE          ("GW2A-18"),
      .IDIV_SEL        (6),           // /7   -> 3.857 MHz phase detector
      .FBDIV_SEL       (12),          // x13  -> 50.14 MHz
      .ODIV_SEL        (16),          // VCO = 802 MHz (500..1250 allowed)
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
      .DYN_SDIV_SEL    (2),
      .CLKOUTD_SRC     ("CLKOUT"),
      .CLKOUTD3_SRC    ("CLKOUT")
  ) pll (
      .CLKOUT  (clk),
      .LOCK    (pll_lock),
      .CLKOUTP (),
      .CLKOUTD (),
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

  // ------------------------------------------------------------------ reset
  // Held in reset until the PLL locks, plus ~1.3 ms, or while T3 is pressed.
  reg [15:0] por = 0;
  always @(posedge clk)
    if (!pll_lock || !btn_rst_n) por <= 0;
    else if (!por[15]) por <= por + 1'b1;
  wire rst_n = por[15];

  // ------------------------------------------------------------------ buttons
  wire test_p, pal_p, bri_p, gain_p;
  debounce db0 (.clk(clk), .btn_n(btn_test_n), .press(test_p));
  debounce db1 (.clk(clk), .btn_n(btn_pal_n),  .press(pal_p));
  debounce db2 (.clk(clk), .btn_n(btn_bri_n),  .press(bri_p));
  debounce db3 (.clk(clk), .btn_n(btn_gain_n), .press(gain_p));

  reg test_mode = 1'b1;      // start in test-pattern mode: proves the LEDs work
  reg [1:0] palette = 0, bright = 0, gain = 1;
  always @(posedge clk) begin
    if (test_p) test_mode <= ~test_mode;
    if (pal_p) palette <= palette + 1'b1;
    if (bri_p) bright <= bright + 1'b1;
    if (gain_p) gain <= gain + 1'b1;
  end

  // ------------------------------------------------------------------ the chip
  wire [7:0] uo_out, uio_out, uio_oe;
  tt_um_ngyufm_visualiser chip (
      .ui_in  ({edge_sel, test_mode, palette, bright, linein_sel, pdm_dat}),
      .uo_out (uo_out),
      .uio_in ({6'b0, gain}),
      .uio_out(uio_out),
      .uio_oe (uio_oe),
      .ena    (1'b1),
      .clk    (clk),
      .rst_n  (rst_n)
  );

  assign ws_out   = uo_out[0];
  assign rgb_led  = uo_out[0];
  assign pdm_clk  = uo_out[1];
  assign ds_fb    = uo_out[2];
  assign beat_out = uo_out[3];

  wire [5:0] led_on = {gain, palette, test_mode, uo_out[3]};
  assign led = LED_ACTIVE_LOW ? ~led_on : led_on;

  wire _unused = &{uio_out, uio_oe, uo_out[7:4], 1'b0};

endmodule


// Synchronise an active-low push button, ignore bounces shorter than ~10 ms,
// and give a single-clock pulse when it is pressed.
module debounce (
    input  wire clk,
    input  wire btn_n,
    output reg  press
);
  reg [1:0] sync = 2'b11;
  reg [18:0] cnt = 0;
  reg state = 1'b0;          // 1 = pressed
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
