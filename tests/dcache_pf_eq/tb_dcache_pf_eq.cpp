// Cycle-by-cycle RTL-vs-C++ equivalence test for Timely-Berti (dcache_pf.sv vs DataPrefetcher.h).
// Covers:
//   - S4b 2-bank 1RW RF berti_hist (2w/cyc pipelined scan, write-priority, last_rec dedup, 1RW SVA)
//   - Separate 16x4w set-assoc berti_tab (DDELTAS=8, 3b Tree-PLRU, invertible RVC XOR hash) + 8->1 berti_gen
//   - Separate 16x4w set-assoc TimelyStrideHw (UniTab[64], 3b Tree-PLRU, MAX_LA=64, L2_MULT=3, L1 Near + L2 Far)
//   - QOPT xq[16] (L2 backpressure stall at >=14) / xans[8], L1 reqq[8], ext_pf <-> ext_pf_near_full backpressure
//   - 2 distinct fault-injection modes: EQ_FAULT_INJ=1 (head_valid flip), EQ_FAULT_INJ=2 (ext_pf_near_full desync)
#include <algorithm>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <verilated.h>
#include "Vdcache_pf.h"

// Provide sim_time required by DataPrefetcher.h
long long sim_time = 0;
#include "DataPrefetcher.h"

namespace {
struct Rng {
  uint64_t s = 0x9e3779b97f4a7c15ull;
  uint64_t next() {
    uint64_t x = s;
    x ^= x << 13;
    x ^= x >> 7;
    x ^= x << 17;
    s = x;
    return x;
  }
  uint32_t u32(uint32_t mod) { return uint32_t(next() % mod); }
};

bool g_model_ext_v = false;
uint32_t g_model_ext_line = 0;
void capture_model_ext(bool v, uint64_t addr) {
  g_model_ext_v = v;
  g_model_ext_line = uint32_t((addr >> 6) & pf::wmask(PF_LINE_BITS));
}

bool g_cur_ext_bp = false;
bool query_model_ext_full() { return g_cur_ext_bp; }

// Track recent in-flight demand misses & L1 prefetches so random stream exercises real LATEFIX & pf_hit paths!
struct TrackLine {
  bool valid = false;
  bool is_pf = false;
  uint32_t pline = 0;
  uint32_t vline = 0;
  uint32_t pc = 0;
  bool vaneg = false;
  int eta = 0;
};
} // namespace

int main(int argc, char **argv) {
  Verilated::commandArgs(argc, argv);
  int ncyc = (argc > 1) ? std::atoi(argv[1]) : 200000;
  uint64_t seed = (argc > 2) ? std::strtoull(argv[2], nullptr, 0) : 0x123456789abcdef0ull;
  int fault_inj = 0;
  if (const char *fi = std::getenv("EQ_FAULT_INJ")) fault_inj = std::atoi(fi);

  // Force clean default Timely-Berti config
  setenv("PF_ENABLE", "1", 1);
  setenv("PF_KIND", "4", 1);

  g_l2_ext_pf_in = capture_model_ext;
  g_l2_ext_pf_full = query_model_ext_full;
  g_pf_xq = PfXQ{};
  g_pf_xans_n = 0;

  DataPrefetcher ref;
  Vdcache_pf dut;

  // Reset RTL for 4 cycles
  dut.clk = 0;
  dut.rst_n = 0;
  dut.rst_sw_addr = 0;
  dut.head_taken = 0;
  dut.s2_pf_alloc_v = 0;
  dut.s2_pf_alloc_line = 0;
  dut.ext_pf_near_full = 0;
  dut.fill_valid = 0;
  dut.fill_line = 0;
  dut.fill_is_pf = 0;
  dut.acc_valid = 0;
  dut.acc_miss = 0;
  dut.acc_pf_hit = 0;
  dut.pf_xq_pop = 0;
  dut.pf_xans_v = 0;
  dut.pf_xans_llc = 0;
  for (int i = 0; i < LSU_LDU_COUNT; i++) {
    dut.acc_line[i] = 0;
    dut.acc_pc[i] = 0;
    dut.acc_va[i] = 0;
    dut.pf_xans_line[i] = 0;
    dut.pf_xans_vcolor[i] = 0;
  }
  for (int r = 0; r < 4; r++) {
    dut.clk = 0; dut.eval();
    dut.clk = 1; dut.eval();
  }
  dut.rst_n = 1;
  dut.clk = 0; dut.eval();

  Rng rng{seed};

  // Synthetic workload generators: 48 strided PCs (incl. large/negative strides & 2B RVC PCs to stress 16x4w PLRU
  // evictions & MAX_LA=64 * stride=+/-64!) + 32 irregular Berti PCs (80 PCs > 64 entries -> heavy set conflicts!)
  struct StreamGen {
    uint32_t pc;
    uint32_t vline;
    int32_t stride;
    bool vaneg;
    bool regular;
    int step_idx;
  };
  constexpr int NSTRM = 80;
  StreamGen streams[NSTRM];
  const int32_t strides[16] = {1, 2, -1, 3, 64, -64, 4, 1, -1, 8, 5, -3, 31, -17, 16, -32};
  for (int i = 0; i < 48; i++) {
    // Mix 2-byte aligned RVC PCs & colliding set hashes (same pc[4:1]^pc[8:5] across >4 ways)
    const uint32_t pc = 0x80001000u + uint32_t((i & 15) * 2) + uint32_t((i >> 4) * 0x200u);
    streams[i] = {pc, 0x100000u + uint32_t(i * 4096), strides[i & 15], (i & 1) != 0, true, 0};
  }
  for (int i = 0; i < 32; i++) {
    const uint32_t pc = 0x80004000u + uint32_t((i & 7) * 2) + uint32_t((i >> 3) * 0x200u);
    streams[48 + i] = {pc, 0x200000u + uint32_t(i * 2048), 0, (i & 1) != 0, false, 0};
  }

  TrackLine pending[32];
  uint64_t cnt_head_taken = 0, cnt_ext_pf = 0, cnt_ext_bp = 0;
  uint64_t cnt_xq_pop = 0, cnt_xans = 0, cnt_late = 0, cnt_pf_hit = 0, cnt_xq_hi = 0;

  for (int cyc = 0; cyc < ncyc; cyc++) {
    sim_time = cyc;

    // 1. Compare combinational outputs BEFORE clock edge
    dut.clk = 0;
    dut.eval();

    const bool ref_hv = ref.head_valid();
    const uint32_t ref_hl = ref_hv ? ((ref.head_addr() >> 6) & pf::wmask(PF_LINE_BITS)) : 0u;
    const bool ref_hllc = ref_hv ? ref.head_llc_only() : false;
    const uint8_t ref_hvc = ref_hv ? ref.head_vcolor() : 0u;

    bool dut_hv = dut.head_valid != 0;
    if (fault_inj == 1 && cyc == 5000) dut_hv = !dut_hv;

    if (dut_hv != ref_hv ||
        (ref_hv && (dut.head_line != ref_hl || (dut.head_llc != 0) != ref_hllc || dut.head_vcolor != ref_hvc))) {
      std::fprintf(stderr, "MISMATCH head @ cyc=%d: RTL(v=%d ln=%#x llc=%d vc=%d) vs REF(v=%d ln=%#x llc=%d vc=%d)\n",
                   cyc, int(dut_hv), dut.head_line, int(dut.head_llc), int(dut.head_vcolor),
                   int(ref_hv), ref_hl, int(ref_hllc), int(ref_hvc));
      return 1;
    }

    // Compare pf_xq_v / pf_xq_va / pf_xq_llc (exposed head entries BEFORE LSU pop)
    if (g_pf_xq.n >= PF_XQ_L2_LIM) cnt_xq_hi++;
    for (int i = 0; i < LSU_LDU_COUNT; i++) {
      const bool ref_xv = (i < g_pf_xq.n);
      const bool dut_xv = ((dut.pf_xq_v >> i) & 1) != 0;
      const uint64_t ref_va39 = ref_xv ? (g_pf_xq.q[i].va & 0x7fffffffffull) : 0ull;
      const bool ref_xllc = ref_xv ? g_pf_xq.q[i].llc : false;
      if (dut_xv != ref_xv || (ref_xv && (dut.pf_xq_va[i] != ref_va39 || (((dut.pf_xq_llc >> i) & 1) != 0) != ref_xllc))) {
        std::fprintf(stderr, "MISMATCH pf_xq[%d] @ cyc=%d: RTL(v=%d va=%#llx llc=%d) vs REF(v=%d va=%#llx llc=%d)\n",
                     i, cyc, int(dut_xv), (unsigned long long)dut.pf_xq_va[i], int((dut.pf_xq_llc >> i) & 1),
                     int(ref_xv), (unsigned long long)ref_va39, int(ref_xllc));
        return 1;
      }
    }

    // Save RTL ext_pf_valid/line BEFORE posedge (matches model's g_l2_ext_pf_in call inside ref.seq())
    const bool dut_ext_v_pre = (dut.ext_pf_valid != 0);
    const uint32_t dut_ext_ln_pre = dut.ext_pf_line;

    // 2. Drive random cycle inputs (identical to both RTL and REF)
    // 2a. ext_pf_near_full backpressure from L2 (25% active in bursts to exercise QOPT Channel B backpressure)
    const bool ext_bp = ((cyc & 63) < 16) ? (rng.u32(100) < 60) : (rng.u32(100) < 15);
    g_cur_ext_bp = ext_bp;
    dut.ext_pf_near_full = (fault_inj == 2 && cyc >= 2000) ? (ext_bp ? 0 : 1) : (ext_bp ? 1 : 0);
    if (ext_bp) cnt_ext_bp++;

    // 2b. head_taken & s2_pf_alloc
    const bool take_head = ref_hv && (rng.u32(100) < 75);
    dut.head_taken = take_head ? 1 : 0;
    ref.head_taken = take_head;
    if (take_head) cnt_head_taken++;

    bool s2_alloc_v = false;
    uint32_t s2_alloc_ln = 0;
    if (take_head && rng.u32(100) < 80) {
      s2_alloc_v = true;
      s2_alloc_ln = ref_hl;
      for (auto &p : pending) {
        if (!p.valid) {
          p = {true, true, s2_alloc_ln, s2_alloc_ln, 0, false, int(10 + rng.u32(160))};
          break;
        }
      }
    }
    dut.s2_pf_alloc_v = s2_alloc_v ? 1 : 0;
    dut.s2_pf_alloc_line = s2_alloc_ln;
    ref.s2_pf_alloc_v = s2_alloc_v;
    ref.s2_pf_alloc_line = s2_alloc_ln;

    // 2c. LSU cross-page DTLB pop & answer (vary drain rate so xq[16] hits >= 14 L2 backpressure & full 16!)
    const int avail_xq = std::min(g_pf_xq.n, LSU_LDU_COUNT);
    const int xq_pop = ((cyc & 127) < 40) ? 0
                       : ((avail_xq > 0) ? int(rng.u32(uint32_t(avail_xq + 1))) : 0);
    dut.pf_xq_pop = uint8_t(xq_pop);
    uint8_t xans_v_mask = 0;
    uint8_t xans_llc_mask = 0;
    for (int i = 0; i < LSU_LDU_COUNT; i++) {
      dut.pf_xans_line[i] = 0;
      dut.pf_xans_vcolor[i] = 0;
    }
    for (int i = 0; i < xq_pop; i++) {
      const PfXReq r = g_pf_xq.pop();
      cnt_xq_pop++;
      if (rng.u32(100) < 85) {
        const uint32_t pline = uint32_t(((r.va >> 6) ^ 0x1555500u) & pf::wmask(PF_LINE_BITS));
        const uint8_t vc = uint8_t((r.va >> 12) & 3u);
        xans_v_mask |= uint8_t(1u << i);
        if (r.llc) xans_llc_mask |= uint8_t(1u << i);
        dut.pf_xans_line[i] = pline;
        dut.pf_xans_vcolor[i] = vc;
        if (g_pf_xans_n < 8) g_pf_xans[g_pf_xans_n++] = {pline, r.llc, vc};
        cnt_xans++;
      }
    }
    dut.pf_xans_v = xans_v_mask;
    dut.pf_xans_llc = xans_llc_mask;

    // 2d. Cache fill event (from pending[])
    bool fill_v = false, fill_pf = false;
    uint32_t fill_ln = 0;
    for (auto &p : pending) {
      if (!p.valid) continue;
      if (p.eta > 0) p.eta--;
      if (!fill_v && p.eta == 0) {
        fill_v = true;
        fill_ln = p.pline;
        if (p.is_pf && rng.u32(100) < 30) {
          fill_pf = false;
          cnt_late++;
        } else {
          fill_pf = p.is_pf;
        }
        p.valid = false;
      }
    }
    dut.fill_valid = fill_v ? 1 : 0;
    dut.fill_line = fill_ln;
    dut.fill_is_pf = fill_pf ? 1 : 0;
    ref.fill_in = {fill_v, uint64_t(fill_ln) << 6, fill_pf};

    // 2e. Up to 4 load access events (mix of strided streams, irregular Berti, and pf_hits)
    uint8_t acc_v_m = 0, acc_miss_m = 0, acc_pfh_m = 0;
    // Focus on a rotating 24-stream active working set so PCs both train deeply AND evict across 16x4w!
    const int base_strm = ((cyc >> 10) * 11) % NSTRM;
    for (int i = 0; i < LSU_LDU_COUNT; i++) {
      dut.acc_line[i] = 0; dut.acc_pc[i] = 0; dut.acc_va[i] = 0;
      ref.acc[i] = PfAccess{};
      if (rng.u32(100) >= 40) continue;
      StreamGen &sg = streams[(base_strm + int(rng.u32(24))) % NSTRM];
      int32_t step = sg.stride;
      if (sg.regular) {
        uint32_t r = rng.u32(100);
        if (r < 72) step = sg.stride;
        else if (r < 80) step = 2 * sg.stride;
        else if (r < 85) step = 3 * sg.stride;
        else if (r < 89) step = 4 * sg.stride;
        else if (r < 93) step = -sg.stride;      // OoO straggler
        else if (r < 96) step = 0;               // duplicate line (exercises last_rec dedup!)
        else step = int32_t(rng.u32(21)) - 10;   // occasional phase break
      } else {
        const int32_t pat[4] = {1, 5, -2, 11};
        step = pat[sg.step_idx++ & 3];
      }
      sg.vline = uint32_t(int32_t(sg.vline) + step);
      const uint32_t pline = (sg.vline ^ 0x2aa000u) & pf::wmask(PF_LINE_BITS);
      const uint64_t va39 = (uint64_t(sg.vaneg ? 1 : 0) << 38) | (uint64_t(sg.vline) << 6);
      const uint64_t va64 = (sg.vaneg ? ~uint64_t(0x3fffffffffull) : 0ull) | va39;
      const bool is_miss = (rng.u32(100) < 65);
      const bool is_pfh = !is_miss;
      if (is_pfh) cnt_pf_hit++;

      acc_v_m |= uint8_t(1u << i);
      if (is_miss) acc_miss_m |= uint8_t(1u << i);
      if (is_pfh) acc_pfh_m |= uint8_t(1u << i);
      dut.acc_line[i] = pline;
      dut.acc_pc[i] = sg.pc;
      dut.acc_va[i] = va39;
      ref.acc[i] = {true, uint64_t(pline) << 6, is_miss, is_pfh, sg.pc, va64};

      if (is_miss) {
        for (auto &p : pending) {
          if (!p.valid) {
            p = {true, false, pline, sg.vline, sg.pc, sg.vaneg, int(8 + rng.u32(300))};
            break;
          }
        }
      }
    }
    dut.acc_valid = acc_v_m;
    dut.acc_miss = acc_miss_m;
    dut.acc_pf_hit = acc_pfh_m;

    // 3. Step both RTL (posedge clk) and REF (seq)
    g_model_ext_v = false;
    g_model_ext_line = 0;
    ref.seq();
    dut.eval();
    dut.clk = 1;
    dut.eval();

    // Verify pure-FF ext_pf output matches model's registered ext_pf handoff!
    if (dut_ext_v_pre != g_model_ext_v || (g_model_ext_v && dut_ext_ln_pre != g_model_ext_line)) {
      std::fprintf(stderr, "MISMATCH ext_pf @ cyc=%d: RTL(v=%d ln=%#x) vs REF(v=%d ln=%#x)\n",
                   cyc, int(dut_ext_v_pre), dut_ext_ln_pre, int(g_model_ext_v), g_model_ext_line);
      return 1;
    }
    if (g_model_ext_v) cnt_ext_pf++;
  }

  std::printf("PASS dcache_pf_eq: %d cycles, 0 mismatches (head_taken=%llu ext_pf=%llu ext_bp=%llu xq_pop=%llu xq_hi=%llu xans=%llu late=%llu pf_hit=%llu)\n",
              ncyc, (unsigned long long)cnt_head_taken, (unsigned long long)cnt_ext_pf,
              (unsigned long long)cnt_ext_bp, (unsigned long long)cnt_xq_pop,
              (unsigned long long)cnt_xq_hi, (unsigned long long)cnt_xans,
              (unsigned long long)cnt_late, (unsigned long long)cnt_pf_hit);
  return 0;
}
