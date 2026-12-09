/*
 * PDM front end
 * -------------
 * Makes the PDM clock (clk / 2^DIV_LOG2, 25 MHz / 8 = 3.125 MHz) and samples
 * one bit per PDM period.
 *
 * Microphone mode (linein = 0)
 *   A MEMS PDM mic drives its data a short time after one clock edge and
 *   lets go after the other.  edge_sel picks which half we sample:
 *     edge_sel = 0 : sample just before the falling edge (mic SELECT = GND on
 *                    most parts - data launched after the rising edge)
 *     edge_sel = 1 : sample just before the rising edge
 *
 * Line-in mode (linein = 1): a DIY first-order delta-sigma modulator
 *
 *     audio --R1--+---------- comparator(+)        comparator out -> ui_in[0]
 *                 |           comparator(-) = VDD/2
 *     uo_out[2] --R2--+
 *                 C to GND
 *
 *   The comparator says "integrator voltage above mid-rail?".  We register
 *   that once per PDM clock (that register IS the 1-bit quantiser) and drive
 *   the opposite level back through R2, pulling the integrator back toward
 *   mid-rail.  The density of 1s then tracks the audio voltage - exactly a
 *   PDM stream - and the rest of the chip cannot tell it from a microphone.
 *
 * Inputs are asynchronous to clk, so they pass through a 2-flop synchroniser
 * first (protects against metastability).
 */
`default_nettype none

module pdm_frontend #(
    parameter DIV_LOG2 = 4
) (
    input  wire clk,
    input  wire rst,
    input  wire din,        // PDM data or comparator output
    input  wire linein,
    input  wire edge_sel,
    output wire pdm_clk,    // to the microphone
    output reg  fb,         // delta-sigma feedback (line-in mode), else 0
    output reg  bit_o,      // the sampled PDM bit
    output reg  valid       // 1-cycle strobe when bit_o is new
);
  localparam [DIV_LOG2-1:0] HALF = 1 << (DIV_LOG2 - 1);

  reg [DIV_LOG2-1:0] div;
  reg [1:0] sync;

  // The synchroniser delays the pin by 2 clocks, so sampling `sync[1]` when
  // div == 0 looks at the pin as it was 2 clocks before the falling edge.
  wire sample_now = (div == ((edge_sel && !linein) ? HALF : {DIV_LOG2{1'b0}}));

  always @(posedge clk) begin
    if (rst) begin
      div   <= 0;
      sync  <= 2'b00;
      bit_o <= 1'b0;
      valid <= 1'b0;
      fb    <= 1'b0;
    end else begin
      div   <= div + 1'b1;
      sync  <= {sync[0], din};
      valid <= sample_now;
      if (sample_now) begin
        bit_o <= sync[1];
        fb    <= linein & ~sync[1];
      end
    end
  end

  // Taken straight from a flip-flop, so the clock pin never glitches.
  assign pdm_clk = div[DIV_LOG2-1];

endmodule
