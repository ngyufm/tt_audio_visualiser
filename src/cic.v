/*
 * CIC decimator (Cascaded Integrator-Comb, Hogenauer 1981)
 * --------------------------------------------------------
 * Turns the 1-bit 3.125 MHz PDM stream into W-bit samples at 3.125M/R.
 *
 *   N integrators  y[n] = y[n-1] + x[n]       run at the PDM rate
 *   keep 1 of every R samples                 (decimate)
 *   N combs        y[n] = x[n] - x[n-1]       run at the slow rate
 *
 * The result equals N cascaded moving-average (boxcar) filters of length R,
 * which removes most of the PDM quantisation noise before we throw samples
 * away - but needs no multipliers and no coefficient storage.
 *
 * The integrators overflow all the time.  That is fine: with W = 1 + N*log2(R)
 * bits of two's-complement (modular) arithmetic, every wrap in the
 * integrators is undone by the combs, and the final answer is exact.
 *
 * Integrators run in "pipelined" form: every stage adds the *previous* value
 * of the stage before it, so each adder only sees one register -> one adder
 * per path, easy timing.  (That just adds a couple of samples of delay.)
 *
 * The N combs run only once per R*16 clocks, so they share ONE subtractor and
 * take N clocks.  The delay registers form a little shift register: each comb
 * step uses dly[0] and pushes its own input onto the far end, so after N steps
 * they are back in order.  No multiplexers needed.
 */
`default_nettype none

module cic #(
    parameter N      = 3,
    parameter R_LOG2 = 6,
    parameter W      = 19
) (
    input  wire         clk,
    input  wire         rst,
    input  wire         bit_i,
    input  wire         valid_i,
    output reg  [W-1:0] y,        // unsigned: 0 .. 2^(W-1); held until the next output
    output reg          y_valid
);
  reg [W-1:0] integ[0:N-1];
  reg [W-1:0] dly  [0:N-1];
  reg [R_LOG2-1:0] cnt;
  reg busy;
  reg [$clog2(N)-1:0] step;

  // first comb step reads the last integrator, later steps chain through y
  wire [W-1:0] comb_in  = (step == 0) ? integ[N-1] : y;
  wire [W-1:0] comb_out = comb_in - dly[0];

  integer j;
  always @(posedge clk) begin
    if (rst) begin
      for (j = 0; j < N; j = j + 1) begin
        integ[j] <= 0;
        dly[j]   <= 0;
      end
      cnt     <= 0;
      busy    <= 1'b0;
      step    <= 0;
      y       <= 0;
      y_valid <= 1'b0;
    end else begin
      y_valid <= 1'b0;

      if (valid_i) begin
        integ[0] <= integ[0] + {{(W - 1) {1'b0}}, bit_i};
        for (j = 1; j < N; j = j + 1) integ[j] <= integ[j] + integ[j-1];
        cnt <= cnt + 1'b1;
        if (&cnt) begin  // R-th sample: start the combs next clock
          busy <= 1'b1;
          step <= 0;
        end
      end

      if (busy) begin
        y <= comb_out;
        for (j = 0; j < N - 1; j = j + 1) dly[j] <= dly[j+1];
        dly[N-1] <= comb_in;
        step <= step + 1'b1;
        if (step == N - 1) begin
          busy    <= 1'b0;
          y_valid <= 1'b1;
        end
      end
    end
  end

endmodule
