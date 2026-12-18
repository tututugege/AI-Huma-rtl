#include "BopHw.h"
#include "Vl2_bop.h"
#include "verilated.h"

#include <cstdint>
#include <cstdio>
#include <cstdlib>

static uint64_t g_rng = 0x123456789ABCDEF0ull;
static uint64_t next_rng() {
  uint64_t x = g_rng;
  x ^= x >> 12;
  x ^= x << 25;
  x ^= x >> 27;
  g_rng = x;
  return x * 0x2545F4914F6CDD1Dull;
}

static uint32_t gen_line(uint64_t r) {
  switch (r & 7u) {
    case 0: return uint32_t((0x2000000u) | ((r >> 3) & 0xFFFu));         // 0x8000_0000+ dense stream
    case 1: return uint32_t((0x1000000u) | ((r >> 3) & 0x3FFu));         // 0x4000_0000+ RAM
    case 2: return uint32_t((0x2000000u) | (((r >> 3) & 0x3Fu) << 6) | 63u); // page boundary off=63
    case 3: return uint32_t((r >> 3) & 0x3Fu);                           // small line (underflow wraparound)
    default: return uint32_t((0x2000000u) | ((r >> 3) & 0x3FFu));
  }
}

int main(int argc, char **argv) {
  Verilated::commandArgs(argc, argv);
  int ncyc = (argc > 1) ? std::atoi(argv[1]) : 120000;

  Vl2_bop dut;
  BopHw ref;

  auto step_clk = [&]() {
    dut.clk = 0;
    dut.eval();
    dut.clk = 1;
    dut.eval();
  };

  // Synchronous reset
  dut.rst_n = 0;
  dut.pop_head = 0;
  dut.fill_v = 0;
  dut.fill_pf = 0;
  dut.fill_line = 0;
  dut.trig_v = 0;
  dut.trig_line = 0;
  for (int i = 0; i < 4; ++i) step_clk();
  dut.rst_n = 1;
  ref.reset();

  uint64_t pop_cnt = 0, trig_cnt = 0, fill_cnt = 0, nonempty_cnt = 0;
  uint32_t stream_base = 0x2000100u;

  for (int cyc = 0; cyc < ncyc; ++cyc) {
    dut.clk = 0;
    dut.eval();

    // Check Moore outputs BEFORE clock edge
    const bool dut_empty = (dut.q_empty != 0);
    const bool ref_empty = ref.q_empty();
    if (dut_empty != ref_empty) {
      std::fprintf(stderr, "FAIL BOP EQ cyc=%d q_empty dut=%d ref=%d\n", cyc, int(dut_empty), int(ref_empty));
      return 1;
    }
    if (!ref_empty) {
      nonempty_cnt++;
      const uint32_t dut_head = dut.q_head_line & 0x3FFFFFFu;
      const uint32_t ref_head = ref.q_head_line() & 0x3FFFFFFu;
      if (dut_head != ref_head) {
        std::fprintf(stderr, "FAIL BOP EQ cyc=%d q_head_line dut=0x%07x ref=0x%07x\n", cyc, dut_head, ref_head);
        return 1;
      }
    }

    // Generate next inputs: mix directed stride phases + underflow/boundary + heavy random stress
    bool pop_head = false, fill_v = false, fill_pf = false, trig_v = false;
    uint32_t fill_line = 0, trig_line = 0;

    if (cyc < 5000) {
      // Directed stride +4 learning (forces SCORE_MAX=31 phase end & best=4 selection)
      const uint32_t ln = stream_base + uint32_t(cyc * 4);
      trig_v = true;
      trig_line = ln & 0x3FFFFFFu;
      fill_v = (cyc >= 2);
      fill_pf = (cyc & 1) != 0;
      fill_line = (ln - (fill_pf ? 4u : 8u)) & 0x3FFFFFFu;
      pop_head = (!ref_empty) && ((cyc % 3) != 0);
    } else if (cyc < 10000) {
      // Directed zero-hit phase (forces ROUNDS=100 phase end & on=0 BAD_SCORE off-state)
      trig_v = true;
      trig_line = (0x2010000u + uint32_t((cyc - 5000) * 17)) & 0x3FFFFFFu;
      fill_v = ((cyc & 7) == 0);
      fill_pf = false;
      fill_line = (0x2090000u + uint32_t(cyc)) & 0x3FFFFFFu;
      pop_head = (!ref_empty) && ((cyc & 1) == 0);
    } else if (cyc < 15000) {
      // Directed same-cycle fill->probe forwarding + page boundary + 27-bit underflow
      const uint64_t r = next_rng();
      trig_v = true;
      trig_line = (cyc < 12000) ? uint32_t((cyc - 10000) & 0x3Fu) : (0x2000000u | uint32_t((r & 0xFFu)));
      fill_v = true;
      fill_pf = (r & 1u) != 0u;
      fill_line = fill_pf ? ((trig_line + ref.best() - 1u) & 0x3FFFFFFu) : ((trig_line - 1u) & 0x3FFFFFFu);
      pop_head = (!ref_empty) && ((r & 3u) != 0u);
    } else {
      // Pure randomized stress (including full-queue drop-oldest & dedup)
      const uint64_t r0 = next_rng();
      const uint64_t r1 = next_rng();
      pop_head = (!ref_empty) && ((r0 & 3u) != 0u);
      fill_v = ((r0 >> 2) & 1u) != 0u;
      fill_pf = ((r0 >> 3) & 1u) != 0u;
      fill_line = gen_line(r0 >> 4);
      trig_v = ((r1 & 3u) != 0u);
      trig_line = gen_line(r1 >> 2);
    }

    if (pop_head) pop_cnt++;
    if (fill_v) fill_cnt++;
    if (trig_v) trig_cnt++;

    dut.pop_head = pop_head ? 1 : 0;
    dut.fill_v = fill_v ? 1 : 0;
    dut.fill_pf = fill_pf ? 1 : 0;
    dut.fill_line = fill_line;
    dut.trig_v = trig_v ? 1 : 0;
    dut.trig_line = trig_line;
    dut.eval();

    dut.clk = 1;
    dut.eval();
    ref.tick(pop_head, fill_v, fill_pf, fill_line, trig_v, trig_line);
  }

  std::printf("PASS BOP EQ: %d cycles 0 mismatches (trigs=%llu fills=%llu pops=%llu nonempty=%llu phases=%llu off_phases=%llu issued=%llu)\n",
              ncyc, (unsigned long long)trig_cnt, (unsigned long long)fill_cnt,
              (unsigned long long)pop_cnt, (unsigned long long)nonempty_cnt,
              (unsigned long long)ref.stats_phases, (unsigned long long)ref.stats_off_phases,
              (unsigned long long)ref.stats_issued);
  return 0;
}
