#include "BingoHw.h"
#include "Vl2_bingo.h"
#include "verilated.h"

#include <cstdint>
#include <cstdio>
#include <cstdlib>

static uint64_t g_rng = 0xCAFEBABEDEADBEEFull;
static uint64_t next_rng() {
  uint64_t x = g_rng;
  x ^= x >> 12;
  x ^= x << 25;
  x ^= x >> 27;
  g_rng = x;
  return x * 0x2545F4914F6CDD1Dull;
}

int main(int argc, char **argv) {
  Verilated::commandArgs(argc, argv);
  int ncyc = (argc > 1) ? std::atoi(argv[1]) : 120000;

  Vl2_bingo dut;
  BingoHw ref;

  // Full SRAM reset sweep (SRAM_SWEEP_CYCLES = 1024; sweep 1024 cycles to cover all PHT/PLRU sets)
  dut.rst_n = 0;
  dut.pop_head = 0;
  dut.pf_sent = 0;
  dut.trig_v = 0;
  dut.trig_pf = 0;
  dut.trig_line = 0;
  dut.trig_pch = 0;
  dut.evict_v = 0;
  dut.evict_reg = 0;
  for (int i = 0; i < 1024; ++i) {
    dut.rst_sw_addr = i & 0x3FF;
    dut.clk = 0;
    dut.eval();
    dut.clk = 1;
    dut.eval();
  }
  dut.rst_n = 1;
  ref.reset();

  uint64_t pop_cnt = 0, nonempty_cnt = 0;

  for (int cyc = 0; cyc < ncyc; ++cyc) {
    dut.clk = 0;
    dut.eval();

    const bool dut_empty = (dut.q_empty != 0);
    const bool ref_empty = ref.q_empty();
    if (dut_empty != ref_empty) {
      std::fprintf(stderr, "FAIL BINGO EQ cyc=%d q_empty dut=%d ref=%d\n", cyc, int(dut_empty), int(ref_empty));
      return 1;
    }
    if (!ref_empty) {
      nonempty_cnt++;
      const uint32_t dut_head = dut.q_head_line & 0x3FFFFFFu;
      const uint32_t ref_head = ref.q_head_line() & 0x3FFFFFFu;
      if (dut_head != ref_head) {
        std::fprintf(stderr, "FAIL BINGO EQ cyc=%d q_head_line dut=0x%07x ref=0x%07x\n", cyc, dut_head, ref_head);
        return 1;
      }
    }

    bool pop_head = false, pf_sent = false, trig_v = false, trig_pf = false, evict_v = false;
    uint32_t trig_line = 0, evict_reg = 0;
    uint16_t trig_pch = 0;

    if (cyc < 20000) {
      // Directed training + recall phase: build spatial footprints in 8 regions, evict to commit PHT_L/PHT_S,
      // then re-trigger same PCs to exercise PHT_L long hit, PHT_S short hit, dense skip, burst emit & PFQ
      const int phase = (cyc / 40) % 5;
      const int step = cyc % 40;
      const uint32_t reg = 0x80000u + uint32_t((cyc / 200) & 0x3Fu);
      const uint16_t pch = uint16_t(0x120u + ((cyc / 200) & 0x7u));
      if (phase < 3) {
        // Train region with sparse/dense spatial offsets
        if (step < 12) {
          trig_v = true;
          trig_pf = ((step & 3) == 0);
          const uint32_t off = (phase == 2) ? uint32_t((step * 5) & 63) : uint32_t((step * 3 + 7) & 63);
          trig_line = ((reg & 0xFFFFFu) << 6) | off;
          trig_pch = pch;
        } else if (step == 15) {
          evict_v = true;
          evict_reg = reg & 0xFFFFFu;
        }
      } else {
        // Trigger new region with same pch/off to hit PHT_L (phase 3) or PHT_S (phase 4)
        if (step == 0) {
          trig_v = true;
          trig_line = (((reg + 0x100u) & 0xFFFFFu) << 6) | ((phase == 3) ? 7u : 19u);
          trig_pch = pch;
        } else if (step == 18) {
          evict_v = true;
          evict_reg = (reg + 0x100u) & 0xFFFFFu;
        }
      }
      // Exercise throttler window crossings (256 pf_sent)
      pf_sent = ((cyc & 3) == 0);
      pop_head = (!ref_empty) && ((cyc % 3) != 0);
    } else {
      // Heavy randomized stress covering simultaneous evict+trig, full AGT/FT/CMTQ/PFQ, throttling
      const uint64_t r0 = next_rng();
      const uint64_t r1 = next_rng();
      pop_head = (!ref_empty) && ((r0 & 3u) != 0u);
      pf_sent = ((r0 >> 2) & 3u) == 0u;
      trig_v = ((r0 >> 4) & 3u) != 0u;
      trig_pf = ((r0 >> 6) & 7u) == 0u;
      // 48 hot regions to trigger frequent FT/AGT hits, promotions, and evictions
      const uint32_t reg = 0x80000u + uint32_t((r0 >> 9) % 48u);
      const uint32_t off = uint32_t((r0 >> 17) & 63u);
      trig_line = ((reg & 0xFFFFFu) << 6) | off;
      trig_pch = uint16_t(0x300u + ((r1) & 0x1Fu));
      evict_v = ((r1 >> 6) & 3u) == 0u;
      evict_reg = (0x80000u + uint32_t((r1 >> 8) % 48u)) & 0xFFFFFu;
    }

    if (pop_head) pop_cnt++;

    dut.pop_head = pop_head ? 1 : 0;
    dut.pf_sent = pf_sent ? 1 : 0;
    dut.trig_v = trig_v ? 1 : 0;
    dut.trig_pf = trig_pf ? 1 : 0;
    dut.trig_line = trig_line;
    dut.trig_pch = trig_pch;
    dut.evict_v = evict_v ? 1 : 0;
    dut.evict_reg = evict_reg;
    dut.eval();

    dut.clk = 1;
    dut.eval();
    ref.tick(pop_head, pf_sent, trig_v, trig_pf, trig_line, trig_pch, evict_v, evict_reg << 6);
  }

  std::printf("PASS BINGO EQ: %d cycles 0 mismatches (pops=%llu nonempty=%llu issued=%llu pht_hit=%llu short_hit=%llu dskip=%llu tskip=%llu commits=%llu evict_cmt=%llu)\n",
              ncyc, (unsigned long long)pop_cnt, (unsigned long long)nonempty_cnt,
              (unsigned long long)ref.stats_issued, (unsigned long long)ref.stats_pht_hit,
              (unsigned long long)ref.stats_short_hit, (unsigned long long)ref.stats_dense_skip,
              (unsigned long long)ref.stats_thr_skip, (unsigned long long)ref.stats_pht_commit,
              (unsigned long long)ref.stats_evict_commit);
  return 0;
}
