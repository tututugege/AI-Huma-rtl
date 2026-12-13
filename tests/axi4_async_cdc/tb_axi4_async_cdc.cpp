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

  std::printf("AXI4_ASYNC_CDC ALL PASS: 4 ratios, >= %llu verified transactions, 0 errors\n",
              (unsigned long long)grand_total);
  return 0;
}
