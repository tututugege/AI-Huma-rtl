#include "Vfi_tb.h"
#include "verilated.h"
#include <cstdio>

int main(int argc, char** argv) {
  Verilated::commandArgs(argc, argv);
  Verilated::assertOn(true);
  Vfi_tb tb;
  tb.clk   = 0;
  tb.rst_n = 0;
  tb.eval();

  for (int cyc = 0; cyc < 120 && !Verilated::gotFinish() && !Verilated::gotError(); ++cyc) {
    tb.rst_n = (cyc >= 3) ? 1 : 0;
    tb.clk   = 0;
    tb.eval();
    tb.clk   = 1;
    tb.eval();
  }

  tb.final();
  return Verilated::gotError() ? 1 : 0;
}
