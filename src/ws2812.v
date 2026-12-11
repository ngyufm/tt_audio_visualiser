/*
 * WS2812 ("NeoPixel") chain driver with on-the-fly colours
 * --------------------------------------------------------
 * Each LED takes 24 bits, G7..G0 R7..R0 B7..B0, MSB first.  Every bit is one
 * T_BIT-clock slot that starts high:
 *     '0' : high for T0H clocks, then low       (0.40 us of 1.24 us)
 *     '1' : high for T1H clocks, then low       (0.80 us of 1.24 us)
 * (at 25 MHz: T_BIT = 31, T0H = 10, T1H = 20)
 * After the last LED the line stays low for > 300 us ("reset"), which tells
 * the LEDs to latch the new colours.
 *
 * There is no frame buffer: the colour of each LED is worked out from its
 * (column, row), that column's bar height and the palette at the moment its
 * bits are sent.
 *
 * Layout is serpentine, data entering at the bottom of column 0:
 *
 *     col0  col1  col2 ...
 *      15 -> 16    47
 *      ..    ..    ..
 *       1    30    33
 *       0    31 -> 32           (numbers = position in the chain)
 *
 * The reset gap is generated as a phantom column N_COLS: the same counters run
 * through another N_ROWS "LEDs" with the output held low:
 * 16 * 24 * 1.24 us = 476 us.
 */
`default_nettype none

module ws2812 #(
    parameter N_COLS   = 8,
    parameter COL_LOG2 = 3,
    parameter N_ROWS   = 16,
    parameter ROW_LOG2 = 4,
    parameter T_BIT    = 62,
    parameter T0H      = 20,
    parameter T1H      = 40
) (
    input  wire                clk,
    input  wire                rst,
    input  wire [4*N_COLS-1:0] bars,        // 4-bit height per column
    input  wire                test_mode,
    input  wire [         1:0] palette,
    input  wire [         1:0] bright,
    output reg                 dout,
    output reg  [         8:0] frame        // frame counter (test pattern clock)
);
  localparam TW = $clog2(T_BIT);
  localparam integer ROW_LAST_I = N_ROWS - 1;
  localparam [ROW_LOG2-1:0] ROW_LAST = ROW_LAST_I[ROW_LOG2-1:0];
  localparam [TW-1:0] T_LAST = T_BIT - 1;

  reg [TW-1:0] tcnt;          // clock within a bit slot
  reg [4:0] bitn;             // 0..23 bit within the LED
  reg [ROW_LOG2-1:0] rr;      // position within the column, in chain order
  reg [COL_LOG2:0] col;       // N_COLS = the phantom "reset" column
  reg [3:0] h;                // bar height, latched at the start of each LED

  wire in_reset = (col == N_COLS);
  wire [COL_LOG2-1:0] c = col[COL_LOG2-1:0];
  wire [ROW_LOG2-1:0] row = c[0] ? ~rr : rr;    // serpentine: odd columns run downward
  wire [3:0] r4 = row << (4 - ROW_LOG2);        // row scaled to 0..15

  // ---------------------------------------------------------- bar height source
  // test pattern: a triangle wave that walks across the columns
  wire [4:0] tp_t = frame[8:4] + {c, 2'b00};
  wire [3:0] tp_h = tp_t[4] ? ~tp_t[3:0] : tp_t[3:0];
  wire [3:0] live_h = bars[c*4+:4];
  wire [3:0] h_src = test_mode ? tp_h : live_h;

  // ---------------------------------------------------------- colour
  wire lit = (r4 < h) || (h == 4'd15);          // full column = "clip" indicator
  wire [2:0] hue = c >> (COL_LOG2 - 3);
  reg [3:0] lr, lg, lb;                         // 4-bit levels
  always @(*) begin
    case (palette)
      2'd0:                                     // rainbow across the columns
      case (hue)
        3'd0: {lr, lg, lb} = {4'd15, 4'd0, 4'd0};
        3'd1: {lr, lg, lb} = {4'd15, 4'd6, 4'd0};
        3'd2: {lr, lg, lb} = {4'd12, 4'd12, 4'd0};
        3'd3: {lr, lg, lb} = {4'd0, 4'd15, 4'd0};
        3'd4: {lr, lg, lb} = {4'd0, 4'd12, 4'd8};
        3'd5: {lr, lg, lb} = {4'd0, 4'd6, 4'd15};
        3'd6: {lr, lg, lb} = {4'd6, 4'd0, 4'd15};
        default: {lr, lg, lb} = {4'd12, 4'd0, 4'd10};
      endcase
      2'd1:                                     // VU meter: green / yellow / red
      if (r4 < 10) {lr, lg, lb} = {4'd0, 4'd15, 4'd0};
      else if (r4 < 14) {lr, lg, lb} = {4'd15, 4'd15, 4'd0};
      else {lr, lg, lb} = {4'd15, 4'd0, 4'd0};
      2'd2: {lr, lg, lb} = {4'd15, r4, 4'd0};   // fire: red -> yellow
      default: {lr, lg, lb} = {(r4 >= 12) ? r4 : 4'd0, r4, 4'd15};  // ice
    endcase
  end

  // pick this bit's channel (G, R, B) and its bit position (MSB first)
  wire [3:0] lvl = (bitn < 8) ? lg : (bitn < 16) ? lr : lb;
  wire [2:0] bpos = 3'd7 - bitn[2:0];
  // byte = lvl << (bright + 1);  bit bpos of that byte = lvl[bpos - bright - 1]
  wire [3:0] sh = {2'b00, bright} + 4'd1;
  wire [3:0] idx = {1'b0, bpos} - sh;           // wraps negative -> out of range
  wire data_bit = lit && !in_reset && (({1'b0, bpos} >= sh) && (idx < 4)) && lvl[idx[1:0]];

  // ---------------------------------------------------------- bit timing
  wire [TW-1:0] t_high = data_bit ? T1H[TW-1:0] : T0H[TW-1:0];

  always @(posedge clk) begin
    if (rst) begin
      tcnt  <= 0;
      bitn  <= 0;
      rr    <= 0;
      col   <= 0;
      h     <= 0;
      dout  <= 1'b0;
      frame <= 0;
    end else begin
      // The first T0H clocks of every slot are high whatever the bit is, so it
      // is safe to latch h on clock 0 and use it from clock 1 onwards.
      if (tcnt == 0 && bitn == 0) h <= h_src;
      dout <= !in_reset && (tcnt < t_high);

      if (tcnt == T_LAST) begin
        tcnt <= 0;
        if (bitn == 23) begin
          bitn <= 0;
          rr   <= rr + 1'b1;
          if (rr == ROW_LAST) begin
            if (in_reset) begin
              col   <= 0;
              frame <= frame + 1'b1;
            end else begin
              col <= col + 1'b1;
            end
          end
        end else begin
          bitn <= bitn + 1'b1;
        end
      end else begin
        tcnt <= tcnt + 1'b1;
      end
    end
  end

endmodule
