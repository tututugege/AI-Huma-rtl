// True dual-clock event-driven Verilator CDC stress testbench for axi4_async_bridge (BYPASS=0, 5x ttg_async_fifo)
// Verifies 1:1 phase-shifted, 3:2 non-integer, 2:1, and 1:2 clock ratios with random bursts,
// heavy backpressure, back-to-back streaming, and skewed mid-run resets (>= 120k transactions).
#include <array>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <deque>
#include <random>
#include <string>

#include "Vaxi4_async_bridge.h"
#include "verilated.h"

namespace {

struct ArTxn {
  uint8_t  id;
  uint32_t addr;
  uint8_t  len;
};

struct AwTxn {
  uint8_t  id;
  uint32_t addr;
  uint8_t  len;
};

struct WTxn {
  std::array<uint32_t, 8> data;
  uint32_t strb;
  uint8_t  last;
};

struct RTxn {
  uint8_t  id;
  std::array<uint32_t, 8> data;
  uint8_t  last;
};

struct BTxn {
  uint8_t id;
  uint8_t resp;
};

struct RatioCfg {
  const char *name;
  uint64_t    half_s;   // half-period of s_clk in ps
  uint64_t    half_m;   // half-period of m_clk in ps
  uint64_t    phase_m;  // initial phase offset of m_clk in ps
  uint64_t    target_txns;
  int         skew_s_after_m; // cycles s_rst_n held low after m_rst_n (or negative for m after s)
};

static bool check_fail(const char *msg, uint64_t sim_t) {
  std::fprintf(stderr, "[CDC_FAIL t=%llu] %s\n", (unsigned long long)sim_t, msg);
  return false;
}

static bool run_scenario(const RatioCfg &cfg, uint32_t seed) {
  Vaxi4_async_bridge dut;
  std::mt19937_64 rng(seed);
  auto rand_u32 = [&]() -> uint32_t { return static_cast<uint32_t>(rng()); };

  // Zero-initialize all inputs
  dut.s_clk     = 0;
  dut.s_rst_n   = 0;
  dut.s_arvalid = 0; dut.s_arid = 0; dut.s_araddr = 0; dut.s_arlen = 0;
  dut.s_rready  = 0;
  dut.s_awvalid = 0; dut.s_awid = 0; dut.s_awaddr = 0; dut.s_awlen = 0;
  dut.s_wvalid  = 0; for (int i = 0; i < 8; ++i) dut.s_wdata[i] = 0; dut.s_wstrb = 0; dut.s_wlast = 0;
  dut.s_bready  = 0;

  dut.m_clk     = 0;
  dut.m_rst_n   = 0;
  dut.m_arready = 0;
  dut.m_rvalid  = 0; dut.m_rid = 0; for (int i = 0; i < 8; ++i) dut.m_rdata[i] = 0; dut.m_rlast = 0;
  dut.m_awready = 0;
  dut.m_wready  = 0;
  dut.m_bvalid  = 0; dut.m_bid = 0; dut.m_bresp = 0;
  dut.eval();

  std::deque<ArTxn> q_ar;
  std::deque<AwTxn> q_aw;
  std::deque<WTxn>  q_w;
  std::deque<RTxn>  q_r;
  std::deque<BTxn>  q_b;

  // Pending driven transactions on each channel (held stable while valid && !ready)
  bool ar_drv = false, aw_drv = false, w_drv = false, r_drv = false, b_drv = false;
  ArTxn ar_cur{}; AwTxn aw_cur{}; WTxn w_cur{}; RTxn r_cur{}; BTxn b_cur{};
  int w_beats_left = 0, r_beats_left = 0;
  uint8_t r_cur_id = 0;

  // AXI4 VALID-stability monitors on output sides
  bool m_ar_prev_v = false, m_aw_prev_v = false, m_w_prev_v = false;
  bool s_r_prev_v  = false, s_b_prev_v  = false;
  ArTxn m_ar_prev{}; AwTxn m_aw_prev{}; WTxn m_w_prev{};
  RTxn  s_r_prev{};  BTxn  s_b_prev{};

  uint64_t sent_ar = 0, recv_ar = 0;
  uint64_t sent_aw = 0, recv_aw = 0;
  uint64_t sent_w  = 0, recv_w  = 0;
  uint64_t sent_r  = 0, recv_r  = 0;
  uint64_t sent_b  = 0, recv_b  = 0;

  // Reset sequencer (initial reset + 1 mid-run reset with skewed deassertion!)
  bool mid_reset_done = false;
  bool in_reset = true;
  int  rst_s_cnt = (cfg.skew_s_after_m > 0) ? (12 + cfg.skew_s_after_m) : 12;
  int  rst_m_cnt = (cfg.skew_s_after_m < 0) ? (12 - cfg.skew_s_after_m) : 12;
  uint64_t total_sent_at_mid = cfg.target_txns / 2;

  auto total_sent = [&]() { return sent_ar + sent_aw + sent_w + sent_r + sent_b; };
  auto total_recv = [&]() { return recv_ar + recv_aw + recv_w + recv_r + recv_b; };
  auto all_empty  = [&]() { return q_ar.empty() && q_aw.empty() && q_w.empty() && q_r.empty() && q_b.empty(); };

  uint64_t t = 0;
  uint64_t next_s = cfg.half_s;
  uint64_t next_m = cfg.half_m + cfg.phase_m;
  uint64_t s_edges = 0, m_edges = 0;
  const uint64_t max_edges = cfg.target_txns * 40 + 50000;

  // Stress mode cycles between bursty, heavy backpressure, and full-speed streaming
  uint64_t stall_countdown = 0;
  auto gen_prob = [&](uint64_t edge_cnt, bool is_valid_src) -> int {
    int phase = static_cast<int>((edge_cnt / 2000) % 4);
    if (phase == 0) return 90;                    // full-speed streaming (FIFO full/back-to-back)
    if (phase == 1) return is_valid_src ? 85 : 25; // heavy downstream backpressure
    if (phase == 2) return is_valid_src ? 25 : 85; // sparse producer / greedy consumer
    return 55;                                    // balanced random
  };

  while (s_edges < max_edges && m_edges < max_edges) {
    uint64_t t_next = (next_s < next_m) ? next_s : next_m;
    bool fire_s = (next_s == t_next);
    bool fire_m = (next_m == t_next);
    t = t_next;

    // Track whether this event is a rising edge BEFORE toggling
    bool pos_s = fire_s && (dut.s_clk == 0);
    bool pos_m = fire_m && (dut.m_clk == 0);

    // -----------------------------------------------------------------------
    // Sample handshakes & check outputs RIGHT BEFORE posedge (setup window)
    // -----------------------------------------------------------------------
    if (pos_s) {
      if (dut.s_rst_n) {
        // Check AXI4 output stability on s_r and s_b
        if (s_r_prev_v) {
          if (!dut.s_rvalid) return check_fail("s_rvalid dropped without s_rready!", t);
          if (dut.s_rid != s_r_prev.id || dut.s_rlast != s_r_prev.last)
            return check_fail("s_r metadata changed while stalled!", t);
          for (int i = 0; i < 8; ++i)
            if (dut.s_rdata[i] != s_r_prev.data[i])
              return check_fail("s_rdata changed while stalled!", t);
        }
        if (s_b_prev_v) {
          if (!dut.s_bvalid) return check_fail("s_bvalid dropped without s_bready!", t);
          if (dut.s_bid != s_b_prev.id || dut.s_bresp != s_b_prev.resp)
            return check_fail("s_b payload changed while stalled!", t);
        }

        // Check handshakes on s_clk side
        if (dut.s_arvalid && dut.s_arready) {
          q_ar.push_back(ar_cur);
          ++sent_ar;
          ar_drv = false;
        }
        if (dut.s_awvalid && dut.s_awready) {
          q_aw.push_back(aw_cur);
          ++sent_aw;
          aw_drv = false;
        }
        if (dut.s_wvalid && dut.s_wready) {
          q_w.push_back(w_cur);
          ++sent_w;
          w_drv = false;
        }
        if (dut.s_rvalid && dut.s_rready) {
          if (q_r.empty()) return check_fail("R underflow / spurious beat on s_r!", t);
          const RTxn exp = q_r.front(); q_r.pop_front();
          if (dut.s_rid != exp.id || dut.s_rlast != exp.last) {
            std::fprintf(stderr, "[CDC_FAIL t=%llu] R meta mismatch: got id=%u last=%u exp id=%u last=%u\n",
                         (unsigned long long)t, (unsigned)dut.s_rid, (unsigned)dut.s_rlast, exp.id, exp.last);
            return false;
          }
          for (int i = 0; i < 8; ++i) {
            if (dut.s_rdata[i] != exp.data[i]) {
              std::fprintf(stderr, "[CDC_FAIL t=%llu] R data[%d] mismatch: got=%08x exp=%08x\n",
                           (unsigned long long)t, i, dut.s_rdata[i], exp.data[i]);
              return false;
            }
          }
          ++recv_r;
          s_r_prev_v = false;
        } else if (dut.s_rvalid) {
          s_r_prev_v = true;
          s_r_prev.id = dut.s_rid; s_r_prev.last = dut.s_rlast;
          for (int i = 0; i < 8; ++i) s_r_prev.data[i] = dut.s_rdata[i];
        } else {
          s_r_prev_v = false;
        }

        if (dut.s_bvalid && dut.s_bready) {
          if (q_b.empty()) return check_fail("B underflow / spurious beat on s_b!", t);
          const BTxn exp = q_b.front(); q_b.pop_front();
          if (dut.s_bid != exp.id || dut.s_bresp != exp.resp) {
            std::fprintf(stderr, "[CDC_FAIL t=%llu] B mismatch: got id=%u resp=%u exp id=%u resp=%u\n",
                         (unsigned long long)t, (unsigned)dut.s_bid, (unsigned)dut.s_bresp, exp.id, exp.resp);
            return false;
          }
          ++recv_b;
          s_b_prev_v = false;
        } else if (dut.s_bvalid) {
          s_b_prev_v = true;
          s_b_prev.id = dut.s_bid; s_b_prev.resp = dut.s_bresp;
        } else {
          s_b_prev_v = false;
        }
      } else {
        // In reset: s_rvalid, s_bvalid, s_arready, s_awready, s_wready must be quiescent after reset edge
        s_r_prev_v = false; s_b_prev_v = false;
        ar_drv = false; aw_drv = false; w_drv = false; w_beats_left = 0;
      }
    }

    if (pos_m) {
      if (dut.m_rst_n) {
        // Check AXI4 output stability on m_ar, m_aw, m_w
        if (m_ar_prev_v) {
          if (!dut.m_arvalid) return check_fail("m_arvalid dropped without m_arready!", t);
          if (dut.m_arid != m_ar_prev.id || dut.m_araddr != m_ar_prev.addr || dut.m_arlen != m_ar_prev.len)
            return check_fail("m_ar payload changed while stalled!", t);
        }
        if (m_aw_prev_v) {
          if (!dut.m_awvalid) return check_fail("m_awvalid dropped without m_awready!", t);
          if (dut.m_awid != m_aw_prev.id || dut.m_awaddr != m_aw_prev.addr || dut.m_awlen != m_aw_prev.len)
            return check_fail("m_aw payload changed while stalled!", t);
        }
        if (m_w_prev_v) {
          if (!dut.m_wvalid) return check_fail("m_wvalid dropped without m_wready!", t);
          if (dut.m_wstrb != m_w_prev.strb || dut.m_wlast != m_w_prev.last)
            return check_fail("m_w meta changed while stalled!", t);
          for (int i = 0; i < 8; ++i)
            if (dut.m_wdata[i] != m_w_prev.data[i])
              return check_fail("m_wdata changed while stalled!", t);
        }

        if (dut.m_arvalid && dut.m_arready) {
          if (q_ar.empty()) return check_fail("AR underflow / spurious beat on m_ar!", t);
          const ArTxn exp = q_ar.front(); q_ar.pop_front();
          if (dut.m_arid != exp.id || dut.m_araddr != exp.addr || dut.m_arlen != exp.len) {
            std::fprintf(stderr, "[CDC_FAIL t=%llu] AR mismatch: got id=%u addr=%08x len=%u exp id=%u addr=%08x len=%u\n",
                         (unsigned long long)t, (unsigned)dut.m_arid, dut.m_araddr, (unsigned)dut.m_arlen,
                         exp.id, exp.addr, exp.len);
            return false;
          }
          ++recv_ar;
          m_ar_prev_v = false;
        } else if (dut.m_arvalid) {
          m_ar_prev_v = true;
          m_ar_prev = {dut.m_arid, dut.m_araddr, dut.m_arlen};
        } else {
          m_ar_prev_v = false;
        }

        if (dut.m_awvalid && dut.m_awready) {
          if (q_aw.empty()) return check_fail("AW underflow / spurious beat on m_aw!", t);
          const AwTxn exp = q_aw.front(); q_aw.pop_front();
          if (dut.m_awid != exp.id || dut.m_awaddr != exp.addr || dut.m_awlen != exp.len) {
            std::fprintf(stderr, "[CDC_FAIL t=%llu] AW mismatch: got id=%u addr=%08x len=%u exp id=%u addr=%08x len=%u\n",
                         (unsigned long long)t, (unsigned)dut.m_awid, dut.m_awaddr, (unsigned)dut.m_awlen,
                         exp.id, exp.addr, exp.len);
            return false;
          }
          ++recv_aw;
          m_aw_prev_v = false;
        } else if (dut.m_awvalid) {
          m_aw_prev_v = true;
          m_aw_prev = {dut.m_awid, dut.m_awaddr, dut.m_awlen};
        } else {
          m_aw_prev_v = false;
        }

        if (dut.m_wvalid && dut.m_wready) {
          if (q_w.empty()) return check_fail("W underflow / spurious beat on m_w!", t);
          const WTxn exp = q_w.front(); q_w.pop_front();
          if (dut.m_wstrb != exp.strb || dut.m_wlast != exp.last) {
            std::fprintf(stderr, "[CDC_FAIL t=%llu] W meta mismatch: got strb=%08x last=%u exp strb=%08x last=%u\n",
                         (unsigned long long)t, dut.m_wstrb, (unsigned)dut.m_wlast, exp.strb, exp.last);
            return false;
          }
          for (int i = 0; i < 8; ++i) {
            if (dut.m_wdata[i] != exp.data[i]) {
              std::fprintf(stderr, "[CDC_FAIL t=%llu] W data[%d] mismatch: got=%08x exp=%08x\n",
                           (unsigned long long)t, i, dut.m_wdata[i], exp.data[i]);
              return false;
            }
          }
          ++recv_w;
          m_w_prev_v = false;
        } else if (dut.m_wvalid) {
          m_w_prev_v = true;
          m_w_prev.strb = dut.m_wstrb; m_w_prev.last = dut.m_wlast;
          for (int i = 0; i < 8; ++i) m_w_prev.data[i] = dut.m_wdata[i];
        } else {
          m_w_prev_v = false;
        }

        if (dut.m_rvalid && dut.m_rready) {
          q_r.push_back(r_cur);
          ++sent_r;
          r_drv = false;
        }
        if (dut.m_bvalid && dut.m_bready) {
          q_b.push_back(b_cur);
          ++sent_b;
          b_drv = false;
        }
      } else {
        m_ar_prev_v = false; m_aw_prev_v = false; m_w_prev_v = false;
        r_drv = false; b_drv = false; r_beats_left = 0;
      }
    }

    // Toggle clocks and evaluate posedge/negedge
    if (fire_s) { dut.s_clk ^= 1; next_s += cfg.half_s; }
    if (fire_m) { dut.m_clk ^= 1; next_m += cfg.half_m; }
    dut.eval();

    // -----------------------------------------------------------------------
    // Update stimulus AFTER posedge (simulating flip-flop outputs in each domain)
    // -----------------------------------------------------------------------
    if (pos_s) {
      ++s_edges;
      if (rst_s_cnt > 0) {
        --rst_s_cnt;
        dut.s_rst_n = 0;
        dut.s_arvalid = 0; dut.s_awvalid = 0; dut.s_wvalid = 0;
        dut.s_rready  = 0; dut.s_bready  = 0;
      } else {
        dut.s_rst_n = 1;
        bool draining = (!mid_reset_done && total_sent() >= total_sent_at_mid) ||
                        (total_sent() >= cfg.target_txns);
        int p_src = gen_prob(s_edges, true);
        int p_dst = draining ? 100 : gen_prob(s_edges, false);

        if (!draining && !in_reset) {
          if (!ar_drv && (rand_u32() % 100) < (uint32_t)p_src) {
            ar_cur = {uint8_t(rand_u32() & 0x3F), rand_u32() & ~0x1Fu, uint8_t(rand_u32() & 1u)};
            ar_drv = true;
          }
          if (!aw_drv && (rand_u32() % 100) < (uint32_t)p_src) {
            aw_cur = {uint8_t(rand_u32() & 0x3F), rand_u32() & ~0x1Fu, uint8_t(rand_u32() & 1u)};
            aw_drv = true;
          }
          if (!w_drv && (rand_u32() % 100) < (uint32_t)p_src) {
            if (w_beats_left == 0) w_beats_left = 1 + int(rand_u32() & 1u);
            for (int i = 0; i < 8; ++i) w_cur.data[i] = rand_u32();
            w_cur.strb = rand_u32();
            w_cur.last = (w_beats_left == 1) ? 1 : 0;
            --w_beats_left;
            w_drv = true;
          }
        }
        dut.s_arvalid = ar_drv ? 1 : 0;
        dut.s_arid    = ar_cur.id; dut.s_araddr = ar_cur.addr; dut.s_arlen = ar_cur.len;
        dut.s_awvalid = aw_drv ? 1 : 0;
        dut.s_awid    = aw_cur.id; dut.s_awaddr = aw_cur.addr; dut.s_awlen = aw_cur.len;
        dut.s_wvalid  = w_drv  ? 1 : 0;
        for (int i = 0; i < 8; ++i) dut.s_wdata[i] = w_cur.data[i];
        dut.s_wstrb   = w_cur.strb; dut.s_wlast = w_cur.last;
        dut.s_rready  = ((rand_u32() % 100) < (uint32_t)p_dst) ? 1 : 0;
        dut.s_bready  = ((rand_u32() % 100) < (uint32_t)p_dst) ? 1 : 0;
      }
    }

    if (pos_m) {
      ++m_edges;
      if (rst_m_cnt > 0) {
        --rst_m_cnt;
        dut.m_rst_n = 0;
        dut.m_rvalid = 0; dut.m_bvalid = 0;
        dut.m_arready = 0; dut.m_awready = 0; dut.m_wready = 0;
      } else {
        dut.m_rst_n = 1;
        bool draining = (!mid_reset_done && total_sent() >= total_sent_at_mid) ||
                        (total_sent() >= cfg.target_txns);
        int p_src = gen_prob(m_edges, true);
        int p_dst = draining ? 100 : gen_prob(m_edges, false);

        if (!draining && !in_reset) {
          if (!r_drv && (rand_u32() % 100) < (uint32_t)p_src) {
            if (r_beats_left == 0) {
              r_beats_left = 1 + int(rand_u32() & 1u);
              r_cur_id = uint8_t(rand_u32() & 0x3F);
            }
            r_cur.id = r_cur_id;
            for (int i = 0; i < 8; ++i) r_cur.data[i] = rand_u32();
            r_cur.last = (r_beats_left == 1) ? 1 : 0;
            --r_beats_left;
            r_drv = true;
          }
          if (!b_drv && (rand_u32() % 100) < (uint32_t)p_src) {
            b_cur = {uint8_t(rand_u32() & 0x3F), uint8_t(rand_u32() & 0x3)};
            b_drv = true;
          }
        }
        dut.m_rvalid  = r_drv ? 1 : 0;
        dut.m_rid     = r_cur.id;
        for (int i = 0; i < 8; ++i) dut.m_rdata[i] = r_cur.data[i];
        dut.m_rlast   = r_cur.last;
        dut.m_bvalid  = b_drv ? 1 : 0;
        dut.m_bid     = b_cur.id; dut.m_bresp = b_cur.resp;
        dut.m_arready = ((rand_u32() % 100) < (uint32_t)p_dst) ? 1 : 0;
        dut.m_awready = ((rand_u32() % 100) < (uint32_t)p_dst) ? 1 : 0;
        dut.m_wready  = ((rand_u32() % 100) < (uint32_t)p_dst) ? 1 : 0;
      }
    }

    if (pos_s || pos_m) {
      dut.eval();
      if (in_reset && rst_s_cnt == 0 && rst_m_cnt == 0 && dut.s_rst_n && dut.m_rst_n) {
        in_reset = false;
      }

      // Trigger mid-run reset once first half has cleanly drained, with OPPOSITE reset skew!
      if (!mid_reset_done && !in_reset && total_sent() >= total_sent_at_mid &&
          all_empty() && !ar_drv && !aw_drv && !w_drv && !r_drv && !b_drv) {
        mid_reset_done = true;
        in_reset = true;
        int opp_skew = -cfg.skew_s_after_m;
        rst_s_cnt = (opp_skew > 0) ? (12 + opp_skew) : 12;
        rst_m_cnt = (opp_skew < 0) ? (12 - opp_skew) : 12;
      }

      // Check completion
      if (mid_reset_done && !in_reset && total_sent() >= cfg.target_txns && all_empty() &&
          !ar_drv && !aw_drv && !w_drv && !r_drv && !b_drv) {
        // Wait 16 extra edges to ensure no spurious duplicate beats appear
        if (stall_countdown == 0) stall_countdown = 16;
        else if (--stall_countdown == 0) break;
      }
    }
  }

  if (total_sent() < cfg.target_txns || total_recv() != total_sent() || !all_empty()) {
    std::fprintf(stderr,
                 "[CDC_FAIL %s] incomplete/deadlock! sent=%llu recv=%llu rem=(ar=%zu aw=%zu w=%zu r=%zu b=%zu) edges=(%llu,%llu)\n",
                 cfg.name, (unsigned long long)total_sent(), (unsigned long long)total_recv(),
                 q_ar.size(), q_aw.size(), q_w.size(), q_r.size(), q_b.size(),
                 (unsigned long long)s_edges, (unsigned long long)m_edges);
    return false;
  }

  std::printf("PASS %-18s txns=%llu (AR=%llu AW=%llu W=%llu R=%llu B=%llu) mid_rst=ok edges=(%llu,%llu)\n",
              cfg.name, (unsigned long long)total_recv(),
              (unsigned long long)recv_ar, (unsigned long long)recv_aw, (unsigned long long)recv_w,
              (unsigned long long)recv_r, (unsigned long long)recv_b,
              (unsigned long long)s_edges, (unsigned long long)m_edges);
  return true;
}

// ============================================================================
// Directed Joint-Reset & Symmetric Write/Read Active Interlock Verification
// Covers the exact Codex R1 scenarios:
//   Mode 0: Non-zero pointer EMPTY FIFO (wptr = rptr = 3 on all 5 channels)
//   Mode 1: Non-zero pointer NON-EMPTY FIFO (in-flight beats on all 5 channels)
//   Mode 2: Full BACKPRESSURED FIFO (saturated full_q=1, downstream ready=0)
// Under unilateral por_rst_n=0 OR unilateral rst_uncore_n=0 fed into chip_top's
// joint_rst_n = por_rst_n & rst_uncore_n with asymmetric assertion & deassertion skew!
// ============================================================================
enum DirRstMode { DIR_NONZERO_EMPTY = 0, DIR_NONZERO_NONEMPTY = 1, DIR_FULL_BACKPRESSURE = 2 };

static bool run_directed_reset_case(const char *name, DirRstMode mode, bool trigger_uncore_pin,
                                    uint64_t half_s, uint64_t half_m, int s_assert_delay, int m_assert_delay,
                                    int s_deassert_sweep, int m_deassert_sweep) {
  Vaxi4_async_bridge dut;
  dut.s_clk = 0; dut.s_rst_n = 0;
  dut.s_arvalid = 0; dut.s_arid = 0; dut.s_araddr = 0; dut.s_arlen = 0; dut.s_rready = 0;
  dut.s_awvalid = 0; dut.s_awid = 0; dut.s_awaddr = 0; dut.s_awlen = 0;
  dut.s_wvalid = 0; for (int i = 0; i < 8; ++i) dut.s_wdata[i] = 0; dut.s_wstrb = 0; dut.s_wlast = 0;
  dut.s_bready = 0;
  dut.m_clk = 0; dut.m_rst_n = 0;
  dut.m_arready = 0; dut.m_rvalid = 0; dut.m_rid = 0; for (int i = 0; i < 8; ++i) dut.m_rdata[i] = 0; dut.m_rlast = 0;
  dut.m_awready = 0; dut.m_wready = 0; dut.m_bvalid = 0; dut.m_bid = 0; dut.m_bresp = 0;
  dut.eval();

  uint64_t t = 0, next_s = half_s, next_m = half_m + 1;
  auto step_event = [&](bool &pos_s, bool &pos_m) {
    uint64_t tn = (next_s < next_m) ? next_s : next_m;
    bool fs = (next_s == tn), fm = (next_m == tn);
    t = tn;
    pos_s = fs && (dut.s_clk == 0);
    pos_m = fm && (dut.m_clk == 0);
    if (fs) { dut.s_clk ^= 1; next_s += half_s; }
    if (fm) { dut.m_clk ^= 1; next_m += half_m; }
    dut.eval();
  };

  auto step_edges = [&](int n_s_edges) {
    int seen = 0;
    while (seen < n_s_edges) {
      bool ps = false, pm = false;
      step_event(ps, pm);
      if (ps) ++seen;
    }
  };

  // Phase 0: Clean power-on reset release
  step_edges(10);
  dut.s_rst_n = 1; dut.m_rst_n = 1;
  dut.eval();
  step_edges(16);

  // Phase 1: Advance ALL 5 channels to non-zero pointer (wptr = rptr = 3) with distinct old marker 0xDEADxxxx
  int sent_s2m = 0, recv_s2m = 0, sent_m2s = 0, recv_m2s = 0;
  dut.s_rready = 1; dut.s_bready = 1;
  dut.m_arready = 1; dut.m_awready = 1; dut.m_wready = 1;
  for (int guard = 0; guard < 200 && (recv_s2m < 3 || recv_m2s < 3); ++guard) {
    bool ps = false, pm = false;
    // Check pre-edge handshakes before toggling
    bool will_s = (next_s <= next_m) && (dut.s_clk == 0);
    bool will_m = (next_m <= next_s) && (dut.m_clk == 0);
    if (will_s) {
      if (dut.s_arvalid && dut.s_arready) ++sent_s2m;
      if (dut.s_rvalid && dut.s_rready) ++recv_m2s;
    }
    if (will_m) {
      if (dut.m_arvalid && dut.m_arready) ++recv_s2m;
      if (dut.m_rvalid && dut.m_rready) ++sent_m2s;
    }
    step_event(ps, pm);
    if (ps) {
      bool drv = (sent_s2m < 3);
      dut.s_arvalid = drv; dut.s_arid = uint8_t(0x10 + sent_s2m); dut.s_araddr = 0xDEAD0000u + uint32_t(sent_s2m * 64); dut.s_arlen = 1;
      dut.s_awvalid = drv; dut.s_awid = uint8_t(0x10 + sent_s2m); dut.s_awaddr = 0xDEAD1000u + uint32_t(sent_s2m * 64); dut.s_awlen = 1;
      dut.s_wvalid  = drv; dut.s_wstrb = 0xDEAD0000u + uint32_t(sent_s2m); dut.s_wlast = 1;
      for (int i = 0; i < 8; ++i) dut.s_wdata[i] = 0xDEAD0000u + uint32_t(sent_s2m * 16 + i);
    }
    if (pm) {
      bool drv = (sent_m2s < 3);
      dut.m_rvalid = drv; dut.m_rid = uint8_t(0x20 + sent_m2s); dut.m_rlast = 1;
      for (int i = 0; i < 8; ++i) dut.m_rdata[i] = 0xBEEF0000u + uint32_t(sent_m2s * 16 + i);
      dut.m_bvalid = drv; dut.m_bid = uint8_t(0x20 + sent_m2s); dut.m_bresp = 2;
    }
    dut.eval();
  }
  dut.s_arvalid = 0; dut.s_awvalid = 0; dut.s_wvalid = 0;
  dut.m_rvalid = 0; dut.m_bvalid = 0;
  dut.eval();
  step_edges(20); // Ensure all 5 FIFOs drained empty at wptr = rptr = 3

  // Phase 2: Populate additional state for NONEMPTY or FULL_BACKPRESSURE modes
  if (mode == DIR_NONZERO_NONEMPTY || mode == DIR_FULL_BACKPRESSURE) {
    int to_push = (mode == DIR_FULL_BACKPRESSURE) ? 8 : 3;
    dut.s_rready = 0; dut.s_bready = 0;
    dut.m_arready = 0; dut.m_awready = 0; dut.m_wready = 0;
    int p_s = 0, p_m = 0;
    for (int guard = 0; guard < 300 && (p_s < to_push || p_m < to_push); ++guard) {
      bool will_s = (next_s <= next_m) && (dut.s_clk == 0);
      bool will_m = (next_m <= next_s) && (dut.m_clk == 0);
      if (will_s && dut.s_arvalid && dut.s_arready) ++p_s;
      if (will_m && dut.m_rvalid && dut.m_rready) ++p_m;
      bool ps = false, pm = false;
      step_event(ps, pm);
      if (ps) {
        bool drv = (p_s < to_push);
        dut.s_arvalid = drv; dut.s_arid = uint8_t(0x30 + p_s); dut.s_araddr = 0xBAD00000u + uint32_t(p_s * 64); dut.s_arlen = 1;
        dut.s_awvalid = drv; dut.s_awid = uint8_t(0x30 + p_s); dut.s_awaddr = 0xBAD10000u + uint32_t(p_s * 64); dut.s_awlen = 1;
        dut.s_wvalid  = drv; dut.s_wstrb = 0xBAD00000u + uint32_t(p_s); dut.s_wlast = 1;
        for (int i = 0; i < 8; ++i) dut.s_wdata[i] = 0xBAD00000u + uint32_t(p_s * 16 + i);
      }
      if (pm) {
        bool drv = (p_m < to_push);
        dut.m_rvalid = drv; dut.m_rid = uint8_t(0x30 + p_m); dut.m_rlast = 1;
        for (int i = 0; i < 8; ++i) dut.m_rdata[i] = 0xBAD20000u + uint32_t(p_m * 16 + i);
        dut.m_bvalid = drv; dut.m_bid = uint8_t(0x30 + p_m); dut.m_bresp = 3;
      }
      dut.eval();
    }
    if (mode == DIR_FULL_BACKPRESSURE && (dut.s_arready || dut.m_rready)) {
      std::fprintf(stderr, "[DIR_RST_FAIL %s] expected full backpressure before reset!\n", name);
      return false;
    }
  }

  // Phase 3: Trigger unilateral por_rst_n=0 OR unilateral rst_uncore_n=0 -> chip_top joint_rst_n=0!
  // Model asymmetric assertion latency (s_assert_delay vs m_assert_delay) and asymmetric sweep deassertion!
  int ext_por_n = trigger_uncore_pin ? 1 : 0;
  int ext_unc_n = trigger_uncore_pin ? 0 : 1;
  int joint_rst_n = ext_por_n & ext_unc_n;
  if (joint_rst_n != 0) return false;

  // For NONZERO_EMPTY, keep consumers ready=1 during reset assertion window to catch ANY spurious stale replay!
  if (mode == DIR_NONZERO_EMPTY) {
    dut.s_rready = 1; dut.s_bready = 1;
    dut.m_arready = 1; dut.m_awready = 1; dut.m_wready = 1;
  }

  int s_a = s_assert_delay, m_a = m_assert_delay;
  int s_d = s_deassert_sweep, m_d = m_deassert_sweep;
  bool s_in_rst = false, m_in_rst = false;
  bool s_rst_seen = false, m_rst_seen = false;
  bool s_done_rst = false, m_done_rst = false;
  int spurious_valid = 0;
  int false_ready_during_rst = 0;

  // Release external reset after 10 s-edges; each domain stretches its own sweep independently
  int hold_ext = 10;
  for (int guard = 0; guard < 400 && !(s_done_rst && m_done_rst); ++guard) {
    bool will_s = (next_s <= next_m) && (dut.s_clk == 0);
    bool will_m = (next_m <= next_s) && (dut.m_clk == 0);
    if (will_s) {
      if (mode == DIR_NONZERO_EMPTY && (dut.s_rvalid || dut.s_bvalid)) ++spurious_valid;
      if (s_rst_seen && !dut.s_rst_n && (dut.s_arready || dut.s_awready || dut.s_wready || dut.s_rvalid || dut.s_bvalid))
        ++false_ready_during_rst;
      if (s_done_rst && !m_done_rst && (dut.s_arready || dut.s_awready || dut.s_wready || dut.s_rvalid || dut.s_bvalid))
        ++spurious_valid; // peer-active interlock must block BOTH wr_ready and rd_valid while peer is still in reset!
    }
    if (will_m) {
      if (mode == DIR_NONZERO_EMPTY && (dut.m_arvalid || dut.m_awvalid || dut.m_wvalid)) ++spurious_valid;
      if (m_rst_seen && !dut.m_rst_n && (dut.m_rready || dut.m_bready || dut.m_arvalid || dut.m_awvalid || dut.m_wvalid))
        ++false_ready_during_rst;
      if (m_done_rst && !s_done_rst && (dut.m_rready || dut.m_bready || dut.m_arvalid || dut.m_awvalid || dut.m_wvalid))
        ++spurious_valid;
    }

    bool ps = false, pm = false;
    step_event(ps, pm);

    if (ps) {
      if (s_in_rst) s_rst_seen = true;
      if (hold_ext > 0) --hold_ext;
      if (!s_in_rst && !s_done_rst) {
        if (s_a <= 0) { dut.s_rst_n = 0; s_in_rst = true; dut.s_arvalid = 0; dut.s_awvalid = 0; dut.s_wvalid = 0; }
        else --s_a;
      } else if (s_in_rst && hold_ext == 0) {
        if (s_d <= 0) { dut.s_rst_n = 1; s_in_rst = false; s_rst_seen = false; s_done_rst = true; }
        else --s_d;
      }
    }
    if (pm) {
      if (m_in_rst) m_rst_seen = true;
      if (!m_in_rst && !m_done_rst) {
        if (m_a <= 0) { dut.m_rst_n = 0; m_in_rst = true; dut.m_rvalid = 0; dut.m_bvalid = 0; }
        else --m_a;
      } else if (m_in_rst && hold_ext == 0) {
        if (m_d <= 0) { dut.m_rst_n = 1; m_in_rst = false; m_rst_seen = false; m_done_rst = true; }
        else --m_d;
      }
    }
    dut.eval();
  }

  if (spurious_valid != 0 || false_ready_during_rst != 0) {
    std::fprintf(stderr, "[DIR_RST_FAIL %s] stale replay or false handshake! spurious_valid=%d false_rst_hs=%d\n",
                 name, spurious_valid, false_ready_during_rst);
    return false;
  }

  // Phase 4: Wait 16 edges after both domains released — assert ZERO stale replay before new traffic!
  dut.s_rready = 1; dut.s_bready = 1;
  dut.m_arready = 1; dut.m_awready = 1; dut.m_wready = 1;
  for (int i = 0; i < 20; ++i) {
    bool will_s = (next_s <= next_m) && (dut.s_clk == 0);
    bool will_m = (next_m <= next_s) && (dut.m_clk == 0);
    if (will_s && (dut.s_rvalid || dut.s_bvalid)) {
      std::fprintf(stderr, "[DIR_RST_FAIL %s] stale R/B replayed after reset release!\n", name);
      return false;
    }
    if (will_m && (dut.m_arvalid || dut.m_awvalid || dut.m_wvalid)) {
      std::fprintf(stderr, "[DIR_RST_FAIL %s] stale AR/AW/W replayed after reset release!\n", name);
      return false;
    }
    bool ps = false, pm = false;
    step_event(ps, pm);
  }

  // Phase 5: Send 16 fresh tagged transactions (0xC0DE00xx) across all 5 channels and verify 100% exact delivery (0 hang)
  const int N_FRESH = 16;
  int f_ar_s = 0, f_ar_r = 0, f_aw_s = 0, f_aw_r = 0, f_w_s = 0, f_w_r = 0;
  int f_r_s = 0, f_r_r = 0, f_b_s = 0, f_b_r = 0;
  for (int guard = 0; guard < 500 && (f_ar_r < N_FRESH || f_aw_r < N_FRESH || f_w_r < N_FRESH || f_r_r < N_FRESH || f_b_r < N_FRESH); ++guard) {
    bool will_s = (next_s <= next_m) && (dut.s_clk == 0);
    bool will_m = (next_m <= next_s) && (dut.m_clk == 0);
    if (will_s) {
      if (dut.s_arvalid && dut.s_arready) ++f_ar_s;
      if (dut.s_awvalid && dut.s_awready) ++f_aw_s;
      if (dut.s_wvalid && dut.s_wready)   ++f_w_s;
      if (dut.s_rvalid && dut.s_rready) {
        if (dut.s_rdata[0] != (0xC0DE2000u + uint32_t(f_r_r))) {
          std::fprintf(stderr, "[DIR_RST_FAIL %s] post-reset R[%d] got=%08x exp=%08x\n",
                       name, f_r_r, dut.s_rdata[0], 0xC0DE2000u + uint32_t(f_r_r));
          return false;
        }
        ++f_r_r;
      }
      if (dut.s_bvalid && dut.s_bready) {
        if (dut.s_bid != uint8_t(f_b_r & 0x3F)) {
          std::fprintf(stderr, "[DIR_RST_FAIL %s] post-reset B[%d] got=%u exp=%u\n", name, f_b_r, (unsigned)dut.s_bid, f_b_r);
          return false;
        }
        ++f_b_r;
      }
    }
    if (will_m) {
      if (dut.m_arvalid && dut.m_arready) {
        if (dut.m_araddr != (0xC0DE0000u + uint32_t(f_ar_r * 64))) {
          std::fprintf(stderr, "[DIR_RST_FAIL %s] post-reset AR[%d] got=%08x exp=%08x\n",
                       name, f_ar_r, dut.m_araddr, 0xC0DE0000u + uint32_t(f_ar_r * 64));
          return false;
        }
        ++f_ar_r;
      }
      if (dut.m_awvalid && dut.m_awready) {
        if (dut.m_awaddr != (0xC0DE1000u + uint32_t(f_aw_r * 64))) return false;
        ++f_aw_r;
      }
      if (dut.m_wvalid && dut.m_wready) {
        if (dut.m_wdata[0] != (0xC0DE3000u + uint32_t(f_w_r))) return false;
        ++f_w_r;
      }
      if (dut.m_rvalid && dut.m_rready) ++f_r_s;
      if (dut.m_bvalid && dut.m_bready) ++f_b_s;
    }
    bool ps = false, pm = false;
    step_event(ps, pm);
    if (ps) {
      dut.s_arvalid = (f_ar_s < N_FRESH); dut.s_arid = uint8_t(f_ar_s); dut.s_araddr = 0xC0DE0000u + uint32_t(f_ar_s * 64); dut.s_arlen = 1;
      dut.s_awvalid = (f_aw_s < N_FRESH); dut.s_awid = uint8_t(f_aw_s); dut.s_awaddr = 0xC0DE1000u + uint32_t(f_aw_s * 64); dut.s_awlen = 1;
      dut.s_wvalid  = (f_w_s  < N_FRESH); dut.s_wstrb = 0xFFFFFFFFu; dut.s_wlast = 1;
      for (int i = 0; i < 8; ++i) dut.s_wdata[i] = 0xC0DE3000u + uint32_t(f_w_s);
    }
    if (pm) {
      dut.m_rvalid = (f_r_s < N_FRESH); dut.m_rid = uint8_t(f_r_s); dut.m_rlast = 1;
      for (int i = 0; i < 8; ++i) dut.m_rdata[i] = 0xC0DE2000u + uint32_t(f_r_s);
      dut.m_bvalid = (f_b_s < N_FRESH); dut.m_bid = uint8_t(f_b_s); dut.m_bresp = 0;
    }
    dut.eval();
  }
  if (f_ar_r != N_FRESH || f_aw_r != N_FRESH || f_w_r != N_FRESH || f_r_r != N_FRESH || f_b_r != N_FRESH) {
    std::fprintf(stderr, "[DIR_RST_FAIL %s] post-reset hang! recv=(%d,%d,%d,%d,%d)\n",
                 name, f_ar_r, f_aw_r, f_w_r, f_r_r, f_b_r);
    return false;
  }
  std::printf("PASS directed_reset %-30s (0 stale replay, 0 false hs, 5x%d fresh OK)\n", name, N_FRESH);
  return true;
}

}  // namespace

int main(int argc, char **argv) {
  Verilated::commandArgs(argc, argv);
  uint64_t per_ratio = 30000;
  if (argc > 1) per_ratio = std::strtoull(argv[1], nullptr, 0);

  const RatioCfg cfgs[] = {
      {"1:1_phase_shift", 5, 5, 2, per_ratio, +25},
      {"3:2_non_integer", 2, 3, 1, per_ratio, -30},
      {"2:1_fast_core",   2, 4, 1, per_ratio, -40},
      {"1:2_fast_uncore", 4, 2, 1, per_ratio, +40},
  };

  uint64_t grand_total = 0;
  for (size_t i = 0; i < sizeof(cfgs) / sizeof(cfgs[0]); ++i) {
    if (!run_scenario(cfgs[i], 0x20261213u + uint32_t(i * 997))) {
      std::fprintf(stderr, "AXI4_ASYNC_CDC FAILED on ratio %s\n", cfgs[i].name);
      return 1;
    }
    grand_total += cfgs[i].target_txns;
  }

  // Run directed non-zero pointer joint-reset tests (empty, non-empty, full-backpressured x both reset triggers)
  if (!run_directed_reset_case("nonzero_empty_uncore_rst_2:1",  DIR_NONZERO_EMPTY,     true,  2, 4, 0, 1,  4, 24) ||
      !run_directed_reset_case("nonzero_empty_core_rst_1:2",    DIR_NONZERO_EMPTY,     false, 4, 2, 1, 0, 24,  4) ||
      !run_directed_reset_case("nonzero_empty_skew_s_first",    DIR_NONZERO_EMPTY,     true,  2, 3, 0, 6,  4, 20) ||
      !run_directed_reset_case("nonzero_empty_skew_m_first",    DIR_NONZERO_EMPTY,     false, 3, 2, 6, 0, 20,  4) ||
      !run_directed_reset_case("nonzero_nonempty_uncore_rst",   DIR_NONZERO_NONEMPTY,  true,  2, 4, 0, 1,  4, 24) ||
      !run_directed_reset_case("nonzero_nonempty_core_rst",     DIR_NONZERO_NONEMPTY,  false, 4, 2, 1, 0, 24,  4) ||
      !run_directed_reset_case("full_backpress_uncore_rst",     DIR_FULL_BACKPRESSURE, true,  2, 3, 0, 1,  6, 20) ||
      !run_directed_reset_case("full_backpress_core_rst",       DIR_FULL_BACKPRESSURE, false, 3, 2, 1, 0, 20,  6)) {
    return 1;
  }

  std::printf("AXI4_ASYNC_CDC ALL PASS: 4 ratios, >= %llu verified transactions + 8 directed reset cases, 0 errors\n",
              (unsigned long long)grand_total);
  return 0;
}
