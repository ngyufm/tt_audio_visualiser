// Quick check of the FPGA wrapper (no PLL):  iverilog -DSIM ...  (see build.sh sim)
`timescale 1ns / 1ps
`default_nettype none
module sim_tb;
  reg clk = 0;
  always #20 clk = ~clk;  // 25 MHz
  wire [5:0] led;
  wire [7:0] pmod1, pmod2;
  wire rgb;
  fpga_top dut (.clk27(clk), .key_n(5'b11111), .led(led), .rgb_led(rgb), .pmod1(pmod1), .pmod2(pmod2));

  integer k, bad;
  initial begin
    #1000;
    dut.source = 4'd5;  // steady tone at band 4 (1.24 kHz) - skip the 10 ms key debounce
    #14_000_000;
    bad = 0;
    $write("chip bars     :");
    for (k = 0; k < 8; k = k + 1) $write(" %2d", dut.chip.bars[k*4+:4]);
    $write("\ndecoded height:");
    for (k = 0; k < 8; k = k + 1) begin
      $write(" %2d", dut.heights[k*5+:5]);
      // the decoded frame is a few ms older than the live register: allow +/-1
      if ((dut.heights[k*5+:5] > ((dut.chip.bars[k*4+:4] == 15) ? 16 : dut.chip.bars[k*4+:4]) + 1) ||
          (dut.heights[k*5+:5] + 1 < dut.chip.bars[k*4+:4])) bad = bad + 1;
    end
    $display("\nloudest band %0d (h=%0d), pmod2 meter %b, leds %b", dut.kmax, dut.hmax, ~pmod2, ~led);
    if (bad || dut.kmax != 4) $display("FAIL"); else $display("PASS");
    $finish;
  end
endmodule
