// Random-stream RTL-vs-C++ equivalence testbench for lp_wcb (Opt-4B 4x64B VIPT-safe Micro-WCB).
// Checks bit-exact equality every cycle for:
//   - enq_pop[3:0] (atomic STQ retire, pure-FF decoupled from dcs_replay)
//   - req_valid / req_addr / req_vcolor / req_data[511:0] / req_strb[63:0] / req_id
//   - wcb_valid_q / wcb_line_q / wcb_bmask_q / wcb_data_q / wcb_any_valid / wcb_drain_hit_mask
// Also exercises heavy VIPT same-PA different-vcolor eviction serialization, coalescing, LR/SC,
// MMIO head blocking, MSHR_HIT/MSHR_FULL fill wakeup, and L2b data retention on r_hit free.
#include "Vlp_wcb.h"
#include "verilated.h"

#include <array>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>

static constexpr int SQ = 64;
static constexpr int NWCB = 4;
static constexpr int ENQ_W = 4;

static constexpr uint8_t WCB_INVALID  = 0;
static constexpr uint8_t WCB_VALID    = 1;
static constexpr uint8_t WCB_INFLIGHT = 2;

static constexpr uint8_t REPLAY_HIT       = 0;
static constexpr uint8_t REPLAY_CONFLICT  = 1;
static constexpr uint8_t REPLAY_MSHR_HIT  = 2;
static constexpr uint8_t REPLAY_MSHR_FULL = 3;

static inline uint8_t replay_wait(uint8_t rt) {
  return (rt == REPLAY_MSHR_HIT || rt == REPLAY_MSHR_FULL) ? 4 : 0;
}

struct XorShift64 {
  uint64_t s;
  explicit XorShift64(uint64_t seed) : s(seed ? seed : 1ULL) {}
  uint64_t next() {
    uint64_t x = s;
    x ^= x << 13;
    x ^= x >> 7;
    x ^= x << 17;
    return s = x;
  }
  uint32_t u32(uint32_t mod) { return static_cast<uint32_t>(next() % mod); }
};

struct StqEnt {
  bool done = false;
  bool mmio = false;
  bool lrsc = false;
  uint64_t paddr = 0;
  uint64_t vaddr = 0;
  uint64_t data = 0;
  uint8_t func3 = 0;
};

struct RefWcbEnt {
  uint8_t st = WCB_INVALID;
  uint32_t line = 0;
  uint8_t vcolor = 0;
  uint8_t rtype = 0;
  uint8_t rwait = 0;
  uint64_t bmask = 0;
  uint8_t data[64] = {};
};

struct RefWcb {
  RefWcbEnt e[NWCB] = {};
  bool age_lt[NWCB][NWCB] = {};

  void reset() {
    std::memset(e, 0, sizeof(e));
    std::memset(age_lt, 0, sizeof(age_lt));
  }

  struct Out {
    uint8_t enq_pop = 0;
    bool req_valid = false;
    uint64_t req_addr = 0;
    uint8_t req_vcolor = 0;
    uint8_t req_data[64] = {};
    uint64_t req_strb = 0;
    uint8_t req_id = 0;
    uint8_t wcb_valid_q = 0;
    uint32_t wcb_line_q[NWCB] = {};
    uint64_t wcb_bmask_q[NWCB] = {};
    uint8_t wcb_data_q[NWCB][64] = {};
    bool wcb_any_valid = false;
    uint8_t wcb_drain_hit_mask = 0;
  };

  Out comb_and_next(const StqEnt sq[SQ], uint64_t win13, uint8_t head_q,
                    bool retry_busy, bool dcs_valid, uint32_t dcs_req_id, uint8_t dcs_replay,
                    bool fill_v, uint32_t fill_line, RefWcb &nxt) const {
    Out o{};
    nxt = *this;

    for (int k = 0; k < NWCB; ++k) {
      if (e[k].st != WCB_INVALID) {
        o.wcb_valid_q |= static_cast<uint8_t>(1u << k);
        o.wcb_any_valid = true;
      }
      o.wcb_line_q[k] = e[k].line;
      o.wcb_bmask_q[k] = e[k].bmask;
      std::memcpy(o.wcb_data_q[k], e[k].data, 64);
    }

    // 1. MSHR fill wake
    if (fill_v) {
      bool woke_full = false;
      for (int k = 0; k < NWCB; ++k) {
        if (e[k].st != WCB_VALID || e[k].rwait == 0) continue;
        if (e[k].rtype == REPLAY_MSHR_HIT && e[k].line == fill_line) {
          nxt.e[k].rwait = 0;
        } else if (e[k].rtype == REPLAY_MSHR_FULL && !woke_full) {
          nxt.e[k].rwait = 0;
          woke_full = true;
        }
      }
    }

    // 2. DCache store response
    if (dcs_valid && dcs_req_id < NWCB && e[dcs_req_id].st == WCB_INFLIGHT) {
      if (dcs_replay == REPLAY_HIT) {
        o.wcb_drain_hit_mask |= static_cast<uint8_t>(1u << dcs_req_id);
        nxt.e[dcs_req_id].st = WCB_INVALID;
        nxt.e[dcs_req_id].rtype = 0;
        nxt.e[dcs_req_id].rwait = 0;
      } else {
        nxt.e[dcs_req_id].st = WCB_VALID;
        nxt.e[dcs_req_id].rtype = dcs_replay;
        nxt.e[dcs_req_id].rwait = replay_wait(dcs_replay);
      }
    }

    // 3. Drain oldest ready WCB_VALID
    bool rdy[NWCB] = {};
    for (int k = 0; k < NWCB; ++k) {
      if (e[k].st != WCB_VALID) continue;
      if (nxt.e[k].rwait > 0) nxt.e[k].rwait--;
      rdy[k] = (e[k].rwait <= 1);
    }
    bool drain_issued[NWCB] = {};
    int pick = -1;
    if (!retry_busy) {
      for (int k = 0; k < NWCB; ++k) {
        if (!rdy[k]) continue;
        bool older = false;
        for (int m = 0; m < NWCB; ++m) {
          if (m != k && rdy[m] && age_lt[m][k]) { older = true; break; }
        }
        if (!older) { pick = k; break; }
      }
    }
    if (pick >= 0) {
      o.req_valid = true;
      o.req_addr = static_cast<uint64_t>(e[pick].line) << 6;
      o.req_vcolor = e[pick].vcolor;
      std::memcpy(o.req_data, e[pick].data, 64);
      o.req_strb = e[pick].bmask;
      o.req_id = static_cast<uint8_t>(pick);
      nxt.e[pick].st = WCB_INFLIGHT;
      drain_issued[pick] = true;
    }

    // 4. Pure-FF Enqueue from STQ head (MAX_ALLOC=1, NO_DUP_LINE=1)
    int free_slot = -1;
    for (int k = 0; k < NWCB; ++k) {
      if (e[k].st == WCB_INVALID) { free_slot = k; break; }
    }
    int alloc_slot = -1;
    uint32_t alloc_line = 0;
    uint8_t alloc_vc = 0;

    auto overlay = [](RefWcbEnt &dst, const StqEnt &st) {
      const uint32_t off = st.paddr & 63u;
      const uint32_t w = 1u << (st.func3 & 3u);
      for (uint32_t b = 0; b < w && (off + b) < 64u; ++b) {
        dst.bmask |= (1ULL << (off + b));
        dst.data[off + b] = static_cast<uint8_t>((st.data >> (8u * b)) & 0xFFu);
      }
    };

    for (int r = 0; r < ENQ_W; ++r) {
      const uint32_t j = (head_q + r) & 63u;
      if (!((win13 >> j) & 1ULL)) break;
      const StqEnt &sc = sq[j];
      if (sc.done) continue;
      if (sc.mmio) break;
      const uint32_t line = static_cast<uint32_t>(sc.paddr >> 6);
      const uint8_t vc = static_cast<uint8_t>((sc.vaddr >> 12) & 3u);
      int hit = -1;
      for (int k = 0; k < NWCB; ++k) {
        if (e[k].st != WCB_INVALID && e[k].line == line) { hit = k; break; }
      }
      if (hit >= 0) {
        bool can = (e[hit].st == WCB_VALID) && !drain_issued[hit] && (e[hit].vcolor == vc) && !sc.lrsc;
        if (!can) break;
        overlay(nxt.e[hit], sc);
        o.enq_pop |= static_cast<uint8_t>(1u << r);
      } else if (alloc_slot >= 0 && alloc_line == line) {
        if (alloc_vc != vc || sc.lrsc) break;
        overlay(nxt.e[alloc_slot], sc);
        o.enq_pop |= static_cast<uint8_t>(1u << r);
      } else {
        if (alloc_slot >= 0 || free_slot < 0) break;
        alloc_slot = free_slot;
        alloc_line = line;
        alloc_vc = vc;
        nxt.e[alloc_slot].st = WCB_VALID;
        nxt.e[alloc_slot].line = line;
        nxt.e[alloc_slot].vcolor = vc;
        nxt.e[alloc_slot].rtype = REPLAY_HIT;
        nxt.e[alloc_slot].rwait = 0;
        nxt.e[alloc_slot].bmask = 0;
        overlay(nxt.e[alloc_slot], sc);
        for (int m = 0; m < NWCB; ++m) {
          if (m != alloc_slot) {
            nxt.age_lt[m][alloc_slot] = true;
            nxt.age_lt[alloc_slot][m] = false;
          }
        }
        o.enq_pop |= static_cast<uint8_t>(1u << r);
      }
    }
    return o;
  }
};

// Pack StqEnt into lp_stq_t VlWide<7> (exact LSB layout matching lp_pkg.sv)
// LSB first: rob_flag(1), rob_idx(7), dest_preg(8), func3(3), data(64), paddr(32), vaddr(64),
//            done(1), mmw(1), cmt(1), wbd(1), wbp(1), trp(1), suppress(1), sc_pass(1), lrsc(1), mmio(1), ...
template <size_t N>
static void pack_stq(VlWide<N> &dst, const StqEnt &s) {
  for (size_t i = 0; i < N; ++i) dst.m_storage[i] = 0;
  auto set_bits = [&](int lo, int w, uint64_t val) {
    for (int b = 0; b < w; ++b) {
      if ((val >> b) & 1ULL) dst.m_storage[(lo + b) / 32] |= (1u << ((lo + b) % 32));
    }
  };
  constexpr int kRobFlag = 0;
  constexpr int kRobIdx  = kRobFlag + 1;
  constexpr int kDest    = kRobIdx + 7;   // ROB_IDX_WIDTH = 8? Wait: let's read dynamically!
  (void)kDest;
}

// Use exact compile-time config constants passed via -DROB_W=... -DPRF_W=... -DPA_W=...
#ifndef ROB_W
#define ROB_W 8
#endif
#ifndef PRF_W
#define PRF_W 8
#endif
#ifndef PA_W
#define PA_W 36
#endif

template <size_t N>
static void pack_stq_cfg(VlWide<N> &dst, const StqEnt &s) {
  for (size_t i = 0; i < N; ++i) dst.m_storage[i] = 0;
  auto set_bits = [&](int lo, int w, uint64_t val) {
    for (int b = 0; b < w; ++b) {
      if ((val >> b) & 1ULL) dst.m_storage[(lo + b) / 32] |= (1u << ((lo + b) % 32));
    }
  };
  constexpr int kRobFlag = 0;
  constexpr int kRobIdx  = kRobFlag + 1;
  constexpr int kDest    = kRobIdx + ROB_W;
  constexpr int kFunc3   = kDest + PRF_W;
  constexpr int kData    = kFunc3 + 3;
  constexpr int kPaddr   = kData + 64;
  constexpr int kVaddr   = kPaddr + PA_W;
  constexpr int kDone    = kVaddr + 64;
  constexpr int kLrsc    = kDone + 8;
  constexpr int kMmio    = kDone + 9;
  set_bits(kFunc3, 3, s.func3);
  set_bits(kData,  64, s.data);
  set_bits(kPaddr, PA_W, s.paddr);
  set_bits(kVaddr, 64, s.vaddr);
  set_bits(kDone,  1, s.done ? 1 : 0);
  set_bits(kLrsc,  1, s.lrsc ? 1 : 0);
  set_bits(kMmio,  1, s.mmio ? 1 : 0);
}

static bool cmp_data512(const VlWide<16> &rtl, const uint8_t ref[64], uint64_t mask) {
  for (int bi = 0; bi < 64; ++bi) {
    if (!((mask >> bi) & 1ULL)) continue;
    uint8_t rb = static_cast<uint8_t>((rtl.m_storage[bi / 4] >> (8 * (bi % 4))) & 0xFFu);
    if (rb != ref[bi]) return false;
  }
  return true;
}

static int run_stream(uint64_t seed, int cycles, bool hot_stress) {
  auto *dut = new Vlp_wcb;
  RefWcb ref;
  XorShift64 rng(seed);

  // Reset
  dut->rst_n = 0;
  dut->clk = 0;
  dut->win13 = 0;
  dut->head_q = 0;
  dut->head_oh_q = 1ULL;
  dut->retry_busy = 0;
  dut->dcs_valid = 0;
  dut->dcs_req_id[0] = 0;
  dut->dcs_replay[0] = 0;
  dut->fill_v = 0;
  dut->fill_line = 0;
  for (int c = 0; c < 3; ++c) {
    dut->clk = 0; dut->eval();
    dut->clk = 1; dut->eval();
  }
  dut->rst_n = 1;
  ref.reset();

  // Simulated 1-cycle-in-flight DCache response queue (realistic protocol + random replays/fills)
  bool inflight_v = false;
  uint32_t inflight_id = 0;
  uint32_t inflight_line = 0;

  uint64_t cnt_enq = 0, cnt_drain = 0, cnt_hit = 0, cnt_rep = 0, cnt_vc_stall = 0, cnt_mrg = 0;

  for (int cyc = 0; cyc < cycles; ++cyc) {
    StqEnt sq[SQ] = {};
    uint8_t head_q = static_cast<uint8_t>(rng.u32(SQ));
    int n_cmt = static_cast<int>(rng.u32(hot_stress ? 6 : 8));
    uint64_t win13 = 0;
    uint32_t line_pool[6];
    constexpr uint32_t kLineHi = (PA_W > 32) ? (0x24000000u) : (0x02000000u);
    for (int p = 0; p < 6; ++p) line_pool[p] = hot_stress ? (kLineHi + p) : (kLineHi + rng.u32(16));

    for (int r = 0; r < n_cmt && r < 6; ++r) {
      uint32_t j = (head_q + r) & 63u;
      win13 |= (1ULL << j);
      StqEnt &s = sq[j];
      uint32_t kind = rng.u32(100);
      s.done = (kind < 8);
      s.mmio = (!s.done && kind < 13);
      s.lrsc = (!s.done && !s.mmio && kind < 20);
      uint32_t ln = line_pool[rng.u32(hot_stress ? 3 : 6)];
      uint8_t f3 = static_cast<uint8_t>(rng.u32(4));
      uint32_t align = 1u << f3;
      uint32_t off = (rng.u32(64) / align) * align;
      if (off + align > 64) off = 64 - align;
      s.paddr = (static_cast<uint64_t>(ln) << 6) | off;
      uint32_t vc = rng.u32(hot_stress ? 4 : 2);
      s.vaddr = (static_cast<uint64_t>(vc) << 12) | (s.paddr & 0xFFFu);
      s.data = rng.next();
      s.func3 = f3;
    }

    bool retry_busy = (rng.u32(100) < (hot_stress ? 25 : 10));
    bool dcs_valid = false;
    uint32_t dcs_req_id = 0;
    uint8_t dcs_replay = REPLAY_HIT;
    if (inflight_v && rng.u32(100) < 80) {
      dcs_valid = true;
      dcs_req_id = inflight_id;
      uint32_t rk = rng.u32(100);
      if (rk < 65) dcs_replay = REPLAY_HIT;
      else if (rk < 78) dcs_replay = REPLAY_CONFLICT;
      else if (rk < 90) dcs_replay = REPLAY_MSHR_HIT;
      else dcs_replay = REPLAY_MSHR_FULL;
      inflight_v = false;
    }
    bool fill_v = (rng.u32(100) < 25);
    uint32_t fill_line = line_pool[rng.u32(hot_stress ? 3 : 6)];

    // Drive DUT inputs
    dut->win13 = win13;
    dut->head_q = head_q;
    dut->head_oh_q = 1ULL << head_q;
    dut->retry_busy = retry_busy ? 1 : 0;
    dut->dcs_valid = dcs_valid ? 1 : 0;
    dut->dcs_req_id[0] = dcs_req_id;
    dut->dcs_replay[0] = dcs_replay;
    dut->fill_v = fill_v ? 1 : 0;
    dut->fill_line = fill_line;
    for (int j = 0; j < SQ; ++j) pack_stq_cfg(dut->sq[j], sq[j]);

    dut->clk = 0;
    dut->eval();

    RefWcb ref_nxt;
    RefWcb::Out exp = ref.comb_and_next(sq, win13, head_q, retry_busy, dcs_valid, dcs_req_id, dcs_replay,
                                        fill_v, fill_line, ref_nxt);

    // Track coverage stats
    cnt_enq += __builtin_popcount(exp.enq_pop);
    if (exp.req_valid) cnt_drain++;
    if (exp.wcb_drain_hit_mask) cnt_hit++;
    if (dcs_valid && dcs_replay != REPLAY_HIT) cnt_rep++;
    for (int r = 0; r < ENQ_W; ++r) {
      uint32_t j = (head_q + r) & 63u;
      if (!((win13 >> j) & 1ULL) || sq[j].done || sq[j].mmio) continue;
      for (int k = 0; k < NWCB; ++k) {
        if (ref.e[k].st != WCB_INVALID && ref.e[k].line == (sq[j].paddr >> 6)) {
          if (ref.e[k].vcolor != ((sq[j].vaddr >> 12) & 3u)) cnt_vc_stall++;
          else if ((exp.enq_pop >> r) & 1u) cnt_mrg++;
        }
      }
    }

    // Compare ALL outputs bit-exact!
    bool err = false;
    if (dut->enq_pop != exp.enq_pop) {
      std::fprintf(stderr, "FAIL seed=%llu cyc=%d enq_pop rtl=%x exp=%x\n", (unsigned long long)seed, cyc, dut->enq_pop, exp.enq_pop);
      err = true;
    }
    if ((dut->req_valid & 1) != (exp.req_valid ? 1 : 0)) {
      std::fprintf(stderr, "FAIL seed=%llu cyc=%d req_valid rtl=%d exp=%d\n", (unsigned long long)seed, cyc, dut->req_valid, exp.req_valid);
      err = true;
    }
    if (exp.req_valid) {
      if (static_cast<uint64_t>(dut->req_addr[0]) != exp.req_addr || dut->req_vcolor[0] != exp.req_vcolor ||
          dut->req_strb[0] != exp.req_strb || dut->req_id[0] != exp.req_id ||
          !cmp_data512(dut->req_data[0], exp.req_data, exp.req_strb)) {
        std::fprintf(stderr, "FAIL seed=%llu cyc=%d req payload mismatch addr=%llx/%llx vc=%d/%d strb=%llx/%llx id=%d/%d\n",
                     (unsigned long long)seed, cyc, (unsigned long long)dut->req_addr[0], (unsigned long long)exp.req_addr,
                     dut->req_vcolor[0], exp.req_vcolor,
                     (unsigned long long)dut->req_strb[0], (unsigned long long)exp.req_strb,
                     dut->req_id[0], exp.req_id);
        err = true;
      }
    }
    if (dut->wcb_valid != exp.wcb_valid_q || dut->wcb_any_valid != (exp.wcb_any_valid ? 1 : 0) ||
        dut->wcb_drain_hit_mask != exp.wcb_drain_hit_mask) {
      std::fprintf(stderr, "FAIL seed=%llu cyc=%d status mismatch v=%x/%x any=%d/%d hit=%x/%x\n",
                   (unsigned long long)seed, cyc, dut->wcb_valid, exp.wcb_valid_q,
                   dut->wcb_any_valid, exp.wcb_any_valid, dut->wcb_drain_hit_mask, exp.wcb_drain_hit_mask);
      err = true;
    }
    for (int k = 0; k < NWCB; ++k) {
      if ((exp.wcb_valid_q >> k) & 1u) {
        if (dut->wcb_line[k] != exp.wcb_line_q[k] || dut->wcb_bmask[k] != exp.wcb_bmask_q[k] ||
            !cmp_data512(dut->wcb_data[k], exp.wcb_data_q[k], exp.wcb_bmask_q[k])) {
          std::fprintf(stderr, "FAIL seed=%llu cyc=%d slot %d mismatch line=%x/%x bm=%llx/%llx\n",
                       (unsigned long long)seed, cyc, k, dut->wcb_line[k], exp.wcb_line_q[k],
                       (unsigned long long)dut->wcb_bmask[k], (unsigned long long)exp.wcb_bmask_q[k]);
          err = true;
        }
      }
    }
    if (err) { delete dut; return 1; }

    // Remember newly drained slot to answer in a future cycle
    if (exp.req_valid) {
      inflight_v = true;
      inflight_id = exp.req_id;
      inflight_line = static_cast<uint32_t>(exp.req_addr >> 6);
    }

    // Also check L2b data retention invariant: if slot k freed on r_hit this cycle, its data_q must stay intact next cycle!
    uint8_t freed_mask = exp.wcb_drain_hit_mask;
    uint8_t prev_data[NWCB][64];
    uint64_t prev_bm[NWCB];
    for (int k = 0; k < NWCB; ++k) {
      std::memcpy(prev_data[k], exp.wcb_data_q[k], 64);
      prev_bm[k] = exp.wcb_bmask_q[k];
    }

    dut->clk = 1;
    dut->eval();
    ref = ref_nxt;

    for (int k = 0; k < NWCB; ++k) {
      if ((freed_mask >> k) & 1u) {
        if (!cmp_data512(dut->wcb_data[k], prev_data[k], prev_bm[k])) {
          std::fprintf(stderr, "FAIL seed=%llu cyc=%d L2b data retention violated on freed slot %d!\n",
                       (unsigned long long)seed, cyc, k);
          delete dut;
          return 1;
        }
      }
    }
  }

  std::printf("PASS seed=%llu cycles=%d (enq=%llu mrg=%llu drain=%llu hit=%llu rep=%llu vc_stall=%llu)\n",
              (unsigned long long)seed, cycles, (unsigned long long)cnt_enq, (unsigned long long)cnt_mrg,
              (unsigned long long)cnt_drain, (unsigned long long)cnt_hit,
              (unsigned long long)cnt_rep, (unsigned long long)cnt_vc_stall);
  delete dut;
  return 0;
}

int main(int argc, char **argv) {
  Verilated::commandArgs(argc, argv);
  if (run_stream(0x123456789ABCDEF0ULL, 100000, false) != 0) return 1;
  if (run_stream(0xFEDCBA9876543211ULL, 100000, true)  != 0) return 1;
  std::printf("ALL 200,000 RANDOM CYCLES PASSED (0 DIFF)\n");
  return 0;
}
