#include "PmpHw.h"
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
  int ncyc = (argc > 1) ? std::atoi(argv[1]) : 150000;

  Vl2_bingo dut;
  PmpHw ref;

  // Full SRAM reset sweep (SRAM_SWEEP_CYCLES >= 1024; covers OPT 64, PPT 128, ppt_lru 128)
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
      std::fprintf(stderr, "FAIL PMP EQ cyc=%d q_empty dut=%d ref=%d\n", cyc, int(dut_empty), int(ref_empty));
      return 1;
    }
    if (!ref_empty) {
      nonempty_cnt++;
      const uint32_t dut_head = dut.q_head_line & PA_LINE_MASK;
      const uint32_t ref_head = ref.q_head_line() & PA_LINE_MASK;
      if (dut_head != ref_head) {
        std::fprintf(stderr, "FAIL PMP EQ cyc=%d q_head_line dut=0x%08x ref=0x%08x\n", cyc, dut_head, ref_head);
        return 1;
      }
    }

    bool pop_head = false, pf_sent = false, trig_v = false, trig_pf = false, evict_v = false;
    uint32_t trig_line = 0, evict_reg = 0;
    uint16_t trig_pch = 0;

    if (cyc < 10000) {
      // Phase A: PPT & OPT counter saturation + halving on a single stable PC (zero set eviction).
      // Train 20 regions with offsets {+2, +4} (saturating cnt[0] to 15 and triggering halving),
      // then train 15 regions with offsets {+20, +22} (old {+2, +4} decay ONLY if halving works),
      // then trigger fresh regions to observe the decayed vs non-decayed prediction mask.
      const int iter = cyc / 40;
      const int step = cyc % 40;
      const uint32_t reg = (0x200000u + uint32_t(iter)) & PPN_MASK;
      const uint16_t pch = 0x2A5u;
      if ((iter % 40) < 20) {
        if (step == 0) { trig_v = true; trig_line = (reg << 6) | 3u; trig_pch = pch; }
        else if (step == 2) { trig_v = true; trig_line = (reg << 6) | 5u; trig_pch = pch; }
        else if (step == 4) { trig_v = true; trig_line = (reg << 6) | 7u; trig_pch = pch; }
        else if (step == 10) { evict_v = true; evict_reg = reg; }
      } else {
        if (step == 0) { trig_v = true; trig_line = (reg << 6) | 3u; trig_pch = pch; }
        else if (step == 2) { trig_v = true; trig_line = (reg << 6) | 23u; trig_pch = pch; }
        else if (step == 4) { trig_v = true; trig_line = (reg << 6) | 25u; trig_pch = pch; }
        else if (step == 10) { evict_v = true; evict_reg = reg; }
      }
      pop_head = !ref_empty;
    } else if (cyc < 20000) {
      // Phase B: Dense-stream training (54 offsets per page) -> triggers MAX_DENSE (48) dense_skip!
      const int iter = (cyc - 10000) / 80;
      const int step = (cyc - 10000) % 80;
      const uint32_t reg = (0x240000u + uint32_t(iter)) & PPN_MASK;
      const uint16_t pch = 0x411u;
      if (step < 54) {
        trig_v = true;
        trig_line = (reg << 6) | uint32_t(step);
        trig_pch = pch;
      } else if (step == 60) {
        evict_v = true;
        evict_reg = reg;
      }
      pop_head = !ref_empty;
    } else if (cyc < 35000) {
      // Phase C: Throttler window crossing (low usefulness -> throttled=1 -> 1/8 probe & tskip > 0)
      // + 3-way colliding tags on a 2-way PPT set + OPT-only fallback
      const int phase = ((cyc - 20000) / 40) % 6;
      const int step = (cyc - 20000) % 40;
      const uint32_t reg_base = 0x280000u + uint32_t(((cyc - 20000) / 240) & 0xFFu);
      const uint16_t pch_set = 0x015u;
      const uint16_t pch_tag_sel = uint16_t((((cyc - 20000) / 240) % 3) << 7) | uint16_t(((cyc - 20000) / 240) % 3);
      const uint16_t pch = uint16_t((pch_set ^ pch_tag_sel) & 0xFFFu);
      if (phase < 3) {
        if (step < 10) {
          trig_v = true;
          trig_pf = false; // 0 useful -> force throttle ON
          const uint32_t off = (phase == 2) ? uint32_t((7 + step * 5) & 63) : uint32_t((7 + step * 3) & 63);
          trig_line = ((reg_base & PPN_MASK) << 6) | off;
          trig_pch = pch;
        } else if (step == 14) {
          evict_v = true;
          evict_reg = reg_base & PPN_MASK;
        }
      } else {
        if (step == 0) {
          trig_v = true;
          trig_line = (((reg_base + 0x400u + uint32_t(phase)) & PPN_MASK) << 6) | ((phase == 4) ? 7u : 19u);
          trig_pch = (phase == 4) ? pch : uint16_t((pch ^ 0xA50u) & 0xFFFu);
        } else if (step == 20) {
          evict_v = true;
          evict_reg = (reg_base + 0x400u + uint32_t(phase)) & PPN_MASK;
        }
      }
      pf_sent = ((cyc & 1) == 0); // quickly cross THR_WIN=256 with nu=0
      pop_head = (!ref_empty) && ((cyc % 3) != 0);
    } else {
      // Phase D: Heavy randomized stress covering simultaneous evict+trig, 2-way PPT thrashing, OPT/PPT halving,
      // full AGT/FT/CMTQ/PFQ, throttling, and PA36 upper-bit regions
      const uint64_t r0 = next_rng();
      const uint64_t r1 = next_rng();
      pop_head = (!ref_empty) && ((r0 & 3u) != 0u);
      pf_sent = ((r0 >> 2) & 3u) == 0u;
      trig_v = ((r0 >> 4) & 3u) != 0u;
      trig_pf = ((r0 >> 6) & 7u) == 0u;
      const uint32_t reg = 0x380000u + uint32_t((r0 >> 9) % 48u);
      const uint32_t off = uint32_t((r0 >> 17) & 63u);
      trig_line = ((reg & PPN_MASK) << 6) | off;
      trig_pch = uint16_t(((r1 & 0x7u) << 7) | ((r1 >> 3) & 0xFu));
      evict_v = ((r1 >> 8) & 3u) == 0u;
      evict_reg = (0x380000u + uint32_t((r1 >> 10) % 48u)) & PPN_MASK;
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

  std::printf("PASS PMP EQ: %d cycles 0 mismatches (pops=%llu nonempty=%llu issued=%llu ppt_hit=%llu opt_only=%llu dskip=%llu tskip=%llu commits=%llu evict_cmt=%llu)\n",
              ncyc, (unsigned long long)pop_cnt, (unsigned long long)nonempty_cnt,
              (unsigned long long)ref.stats_issued, (unsigned long long)ref.stats_ppt_hit,
              (unsigned long long)ref.stats_opt_only, (unsigned long long)ref.stats_dense_skip,
              (unsigned long long)ref.stats_thr_skip, (unsigned long long)ref.stats_commit,
              (unsigned long long)ref.stats_evict_commit);
  return 0;
}
