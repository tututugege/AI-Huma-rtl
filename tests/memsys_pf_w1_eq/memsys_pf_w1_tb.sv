`default_nettype none
// Cycle-exact equivalence testbench for Wave 1B MemSys Prefetchers:
//   1. l3_stream_pf (P0-4: 2-stage Step B S1/S2 pipeline) vs independent AXI_L3::StreamPrefetcher golden model
//   2. l2_bingo_agt (P0-2: 1-cycle evict_v_q/evict_reg_q + parallel a_match + pure-FF a_vict) vs BingoHw golden model
module memsys_pf_w1_tb #(
  parameter int NCYC = 100000
);
  import l3_pkg::*;
  import l2_pkg::*;

  logic clk = 1'b0;
  always #5 clk = ~clk;

  logic rst_n;

  // =========================================================================
  // DUT 1: production l3_stream_pf
  // =========================================================================
  logic                 l3_train_v;
  logic [L3_LINE_W-1:0] l3_train_line;
  logic                 l3_train_miss;
  logic                 l3_cand_v;
  logic [L3_LINE_W-1:0] l3_cand_line;

  l3_stream_pf u_l3_pf (
    .clk        (clk),
    .rst_n      (rst_n),
    .train_v    (l3_train_v),
    .train_line (l3_train_line),
    .train_miss (l3_train_miss),
    .cand_v     (l3_cand_v),
    .cand_line  (l3_cand_line)
  );

  // =========================================================================
  // DUT 2: production l2_bingo_agt
  // =========================================================================
  logic        bg_trig_v;
  logic [25:0] bg_trig_line;
  logic [11:0] bg_trig_pch;
  logic        bg_evict_v;
  logic [19:0] bg_evict_reg;
  logic        bg_pred_consume;
  logic        bg_cmt_pop;
  logic        bg_pred_pend_v_q;
  logic [19:0] bg_pred_pend_reg_q;
  logic [17:0] bg_pred_pend_key_q;
  logic [11:0] bg_pred_pend_pch_q;
  logic [5:0]  bg_pred_pend_off_q;
  logic        bg_cmt_empty;
  logic [17:0] bg_cmt_head_key;
  logic [5:0]  bg_cmt_head_off;
  logic [63:0] bg_cmt_head_mask;

  l2_bingo_agt u_bg_agt (
    .clk             (clk),
    .rst_n           (rst_n),
    .trig_v          (bg_trig_v),
    .trig_line       (bg_trig_line),
    .trig_pch        (bg_trig_pch),
    .evict_v         (bg_evict_v),
    .evict_reg       (bg_evict_reg),
    .pred_consume    (bg_pred_consume),
    .cmt_pop         (bg_cmt_pop),
    .pred_pend_v_q   (bg_pred_pend_v_q),
    .pred_pend_reg_q (bg_pred_pend_reg_q),
    .pred_pend_key_q (bg_pred_pend_key_q),
    .pred_pend_pch_q (bg_pred_pend_pch_q),
    .pred_pend_off_q (bg_pred_pend_off_q),
    .cmt_empty       (bg_cmt_empty),
    .cmt_head_key    (bg_cmt_head_key),
    .cmt_head_off    (bg_cmt_head_off),
    .cmt_head_mask   (bg_cmt_head_mask)
  );

  typedef int unsigned u32_t;

  // =========================================================================
  // Golden Model 1: Independent AXI_L3::StreamPrefetcher (0d33fbe)
  // =========================================================================
  typedef struct {
    bit          valid;
    int          dir;        // -1, 0, +1
    int          conf;       // 0..3
    int unsigned last_line;  // 26b
    int unsigned next_line;  // 26b
    int unsigned ahead;      // 0..31
    bit          next_ok;
    int unsigned pend_cnt;   // 0..16
  } ref_l3_ent_t;

  ref_l3_ent_t ref_l3_ent [32];
  int unsigned ref_l3_plru;
  int unsigned ref_l3_rr;
  bit          ref_l3_trn_v;
  int unsigned ref_l3_trn_line;
  bit          ref_l3_trn_miss;
  bit          ref_l3_s2_v;
  bit          ref_l3_s2_hit_any;
  int unsigned ref_l3_s2_hit_idx;
  bit          ref_l3_s2_hit_pos;
  int unsigned ref_l3_s2_step_m;
  int unsigned ref_l3_s2_line;

  // Coverage counters for L3 PF
  int unsigned cov_l3_emit;
  int unsigned cov_l3_s1_haz_ent;
  int unsigned cov_l3_s1_haz_line;
  int unsigned cov_l3_step_ab_coll;
  int unsigned cov_l3_alloc_plru;
  int unsigned cov_l3_neg_dir;
  int unsigned cov_l3_pos_dir;

  function automatic int unsigned ref_l3_tdist(input int conf);
    return (conf == 1) ? 4 : (conf == 2) ? 8 : 16;
  endfunction

  function automatic bit ref_l3_ram_ok(input int unsigned ln);
    logic [31:0] paddr;
    paddr = {ln[25:0], 6'd0};
    return ((paddr >= 32'h4000_0000) && (paddr < 32'h5000_0000)) || (paddr >= 32'h8000_0000);
  endfunction

  function automatic bit ref_l3_check_next_ok(
    input bit          in_rng,
    input int unsigned nln,
    input int unsigned last_ln,
    input int          conf
  );
    bit page_ok;
    if (!in_rng) return 1'b0;
    page_ok = (conf >= 2) || ((nln >> 6) == (last_ln >> 6));
    return page_ok && ref_l3_ram_ok(nln);
  endfunction

  function automatic int unsigned ref_l3_touch_plru(input int unsigned bits, input int unsigned idx);
    int unsigned nb, node, d;
    nb   = bits;
    node = 0;
    for (int lvl = 4; lvl >= 0; lvl--) begin
      d = (idx >> lvl) & 1;
      if (d == 0) nb = nb |  (32'd1 << node);
      else        nb = nb & ~(32'd1 << node);
      node = (node << 1) + 1 + d;
    end
    return nb & 32'h7FFF_FFFF;
  endfunction

  function automatic int unsigned ref_l3_pick_plru(input int unsigned bits);
    int unsigned node, idx, d;
    node = 0;
    idx  = 0;
    for (int lvl = 4; lvl >= 0; lvl--) begin
      d    = (bits >> node) & 1;
      idx  = (idx << 1) | d;
      node = (node << 1) + 1 + d;
    end
    return idx;
  endfunction

  task automatic ref_l3_reset();
    ref_l3_plru       = 0;
    ref_l3_rr         = 0;
    ref_l3_trn_v      = 0;
    ref_l3_trn_line   = 0;
    ref_l3_trn_miss   = 0;
    ref_l3_s2_v       = 0;
    ref_l3_s2_hit_any = 0;
    ref_l3_s2_hit_idx = 0;
    ref_l3_s2_hit_pos = 0;
    ref_l3_s2_step_m  = 0;
    ref_l3_s2_line    = 0;
    for (int i = 0; i < 32; i++) begin
      ref_l3_ent[i] = '{default: 0};
    end
  endtask

  task automatic ref_l3_comb_cand(output bit out_v, output logic [25:0] out_line);
    int win_hi, win_lo, pop_win;
    win_hi = -1;
    win_lo = -1;
    for (int i = 0; i < 32; i++) begin
      bit elig, good;
      elig = ref_l3_ent[i].valid && (ref_l3_ent[i].dir != 0) && (ref_l3_ent[i].pend_cnt != 0);
      good = elig && ref_l3_ent[i].next_ok && (ref_l3_ent[i].ahead <= ref_l3_tdist(ref_l3_ent[i].conf));
      if (good) begin
        if (win_lo < 0) win_lo = i;
        if ((i >= int'(ref_l3_rr)) && (win_hi < 0)) win_hi = i;
      end
    end
    pop_win  = (win_hi >= 0) ? win_hi : win_lo;
    out_v    = (pop_win >= 0);
    out_line = out_v ? ref_l3_ent[pop_win].next_line[25:0] : 26'd0;
  endtask

  task automatic ref_l3_step(input bit tv, input logic [25:0] tline, input bit tmiss);
    bit          pop_elig [32];
    bit          pop_good [32];
    int          win_hi, win_lo, pop_win;
    bit          cand_v_r;
    int unsigned a_next_ln, a_ahead, emit_rr_d;
    bit          a_next_ok;
    longint      nxt_s;
    bit          in_rng;

    int          inv_idx;
    int unsigned vic_idx, s2_wr_idx, plru_d;
    ref_l3_ent_t trn_hit_ent, trn_alloc_ent, e;
    int unsigned old_pf_ahead, cur_ahead, tdist, room, add_c, sum_c;

    int          s1_hit_idx;
    bit          s1_hit_pos, s1_hit_any, s1_haz_ent, s1_haz_line;
    int unsigned s1_step_m;
    bit          s2_v_d, s2_hit_any_d, s2_hit_pos_d;
    int unsigned s2_hit_idx_d, s2_step_m_d, s2_line_d;

    // Step A
    win_hi = -1;
    win_lo = -1;
    for (int i = 0; i < 32; i++) begin
      pop_elig[i] = ref_l3_ent[i].valid && (ref_l3_ent[i].dir != 0) && (ref_l3_ent[i].pend_cnt != 0);
      pop_good[i] = pop_elig[i] && ref_l3_ent[i].next_ok &&
                    (ref_l3_ent[i].ahead <= ref_l3_tdist(ref_l3_ent[i].conf));
      if (pop_good[i]) begin
        if (win_lo < 0) win_lo = i;
        if ((i >= int'(ref_l3_rr)) && (win_hi < 0)) win_hi = i;
      end
    end
    pop_win   = (win_hi >= 0) ? win_hi : win_lo;
    cand_v_r  = (pop_win >= 0);
    a_next_ln = 0;
    a_next_ok = 0;
    a_ahead   = 0;
    emit_rr_d = ref_l3_rr;
    if (cand_v_r) begin
      cov_l3_emit++;
      emit_rr_d = (pop_win + 1) & 31;
      nxt_s     = longint'(ref_l3_ent[pop_win].next_line) + longint'(ref_l3_ent[pop_win].dir);
      in_rng    = (nxt_s >= 0) && (nxt_s < (64'sd1 << 26));
      a_next_ln = u32_t'(nxt_s) & 32'h03FF_FFFF;
      a_next_ok = ref_l3_check_next_ok(in_rng, a_next_ln, ref_l3_ent[pop_win].last_line, ref_l3_ent[pop_win].conf);
      a_ahead   = (ref_l3_ent[pop_win].ahead < 31) ? (ref_l3_ent[pop_win].ahead + 1) : 31;
    end

    // Step B - Stage S2
    inv_idx = -1;
    for (int i = 0; i < 32; i++) begin
      if (!ref_l3_ent[i].valid) begin inv_idx = i; break; end
    end
    vic_idx   = (inv_idx >= 0) ? u32_t'(inv_idx) : ref_l3_pick_plru(ref_l3_plru);
    s2_wr_idx = ref_l3_s2_hit_any ? ref_l3_s2_hit_idx : vic_idx;
    plru_d    = ref_l3_plru;
    trn_hit_ent   = '{default: 0};
    trn_alloc_ent = '{default: 0};

    if (ref_l3_s2_v) begin
      if (ref_l3_s2_hit_any) begin
        if (!ref_l3_ent[ref_l3_s2_hit_idx].valid) begin
          $display("REF_FAIL: L3 S2 hit entry %0d invalid!", ref_l3_s2_hit_idx);
          $fatal(1);
        end
        e = ref_l3_ent[ref_l3_s2_hit_idx];
        old_pf_ahead = (e.ahead > 0) ? (e.ahead - 1) : 0;
        if (e.dir == 0) begin
          e.dir       = ref_l3_s2_hit_pos ? 1 : -1;
          if (e.dir > 0) cov_l3_pos_dir++; else cov_l3_neg_dir++;
          e.conf      = 1;
          e.last_line = ref_l3_s2_line;
          cur_ahead   = 0;
          nxt_s       = longint'(ref_l3_s2_line) + longint'(e.dir);
          in_rng      = (nxt_s >= 0) && (nxt_s < (64'sd1 << 26));
          e.next_line = u32_t'(nxt_s) & 32'h03FF_FFFF;
          e.next_ok   = ref_l3_check_next_ok(in_rng, e.next_line, ref_l3_s2_line, 1);
          e.ahead     = 1;
        end else begin
          if (e.conf < 3) e.conf++;
          e.last_line = ref_l3_s2_line;
          if (old_pf_ahead > ref_l3_s2_step_m) begin
            cur_ahead = old_pf_ahead - ref_l3_s2_step_m;
            e.ahead   = cur_ahead + 1;
            e.next_ok = ref_l3_check_next_ok(1'b1, e.next_line, ref_l3_s2_line, e.conf) &&
                        ((e.dir > 0) ? (e.next_line > ref_l3_s2_line) : (e.next_line < ref_l3_s2_line));
          end else begin
            cur_ahead   = 0;
            nxt_s       = longint'(ref_l3_s2_line) + longint'(e.dir);
            in_rng      = (nxt_s >= 0) && (nxt_s < (64'sd1 << 26));
            e.next_line = u32_t'(nxt_s) & 32'h03FF_FFFF;
            e.next_ok   = ref_l3_check_next_ok(in_rng, e.next_line, ref_l3_s2_line, e.conf);
            e.ahead     = 1;
          end
        end
        tdist = ref_l3_tdist(e.conf);
        if (cur_ahead < tdist) begin
          room  = tdist - cur_ahead;
          add_c = (4 < room) ? 4 : room;
          sum_c = e.pend_cnt + add_c;
          e.pend_cnt = (sum_c < room) ? sum_c : room;
        end
        trn_hit_ent = e;
        plru_d      = ref_l3_touch_plru(ref_l3_plru, ref_l3_s2_hit_idx);
      end else begin
        if (inv_idx < 0) cov_l3_alloc_plru++;
        trn_alloc_ent = '{1'b1, 0, 0, ref_l3_s2_line, ref_l3_s2_line, 0, 1'b0, 0};
        plru_d        = ref_l3_touch_plru(ref_l3_plru, vic_idx);
      end
    end

    // Step B - Stage S1
    s1_hit_idx = -1;
    s1_hit_pos = 0;
    s1_step_m  = 0;
    for (int i = 0; i < 32; i++) begin
      longint diff;
      bit     pos_ok, neg_ok, m;
      if (!ref_l3_ent[i].valid) continue;
      diff   = longint'(ref_l3_trn_line) - longint'(ref_l3_ent[i].last_line);
      pos_ok = (diff >= 1) && (diff <= 20);
      neg_ok = (diff <= -1) && (-diff <= 20);
      m      = 1'b0;
      if (ref_l3_ent[i].dir == 0) begin
        m = ((ref_l3_trn_line >> 6) == (ref_l3_ent[i].last_line >> 6)) &&
            ((pos_ok && (diff <= 4)) || (neg_ok && (-diff <= 4)));
      end else if (ref_l3_ent[i].dir > 0) begin
        m = pos_ok;
      end else begin
        m = neg_ok;
      end
      if (m) begin
        s1_hit_idx = i;
        s1_hit_pos = pos_ok;
        s1_step_m  = u32_t'(pos_ok ? diff : -diff);
        break;
      end
    end
    s1_hit_any  = (s1_hit_idx >= 0);
    s1_haz_ent  = ref_l3_s2_v && s1_hit_any && (u32_t'(s1_hit_idx) == s2_wr_idx);
    s1_haz_line = ref_l3_s2_v && (ref_l3_trn_line == ref_l3_s2_line);
    if (ref_l3_trn_v && (s1_hit_any || ref_l3_trn_miss)) begin
      if (s1_haz_ent)  cov_l3_s1_haz_ent++;
      if (s1_haz_line) cov_l3_s1_haz_line++;
    end
    s2_v_d       = ref_l3_trn_v && (s1_hit_any || ref_l3_trn_miss) && !(s1_haz_ent || s1_haz_line);
    s2_hit_any_d = s1_hit_any;
    s2_hit_idx_d = s1_hit_any ? u32_t'(s1_hit_idx) : 0;
    s2_hit_pos_d = s1_hit_pos;
    s2_step_m_d  = s1_step_m;
    s2_line_d    = ref_l3_trn_line;

    // Merge Step A & Step B-S2 (Step B-S2 wins on collision)
    if (cand_v_r && ref_l3_s2_v && (u32_t'(pop_win) == s2_wr_idx)) begin
      cov_l3_step_ab_coll++;
    end
    for (int i = 0; i < 32; i++) begin
      if (pop_elig[i] && !pop_good[i]) begin
        ref_l3_ent[i].pend_cnt = 0;
      end
      if (cand_v_r && (i == pop_win)) begin
        ref_l3_ent[i].next_line = a_next_ln;
        ref_l3_ent[i].next_ok   = a_next_ok;
        ref_l3_ent[i].ahead     = a_ahead;
        ref_l3_ent[i].pend_cnt--;
      end
      if (ref_l3_s2_v) begin
        if (ref_l3_s2_hit_any && (i == int'(ref_l3_s2_hit_idx))) begin
          ref_l3_ent[i] = trn_hit_ent;
        end else if (!ref_l3_s2_hit_any && (i == int'(vic_idx))) begin
          ref_l3_ent[i] = trn_alloc_ent;
        end
      end
    end

    ref_l3_plru       = plru_d;
    ref_l3_rr         = emit_rr_d;
    ref_l3_s2_v       = s2_v_d;
    ref_l3_s2_hit_any = s2_hit_any_d;
    ref_l3_s2_hit_idx = s2_hit_idx_d;
    ref_l3_s2_hit_pos = s2_hit_pos_d;
    ref_l3_s2_step_m  = s2_step_m_d;
    ref_l3_s2_line    = s2_line_d;
    ref_l3_trn_v      = tv;
    ref_l3_trn_line   = {6'd0, tline};
    ref_l3_trn_miss   = tmiss;
  endtask

  // =========================================================================
  // Golden Model 2: Independent BingoHw FT/AGT/CMTQ (0d33fbe)
  // =========================================================================
  typedef struct {
    bit          v;
    logic [19:0] reg_id;
    logic [17:0] key;
    logic [5:0]  trig_off;
  } ref_ft_t;

  typedef struct {
    bit          v;
    logic [19:0] reg_id;
    logic [17:0] key;
    logic [5:0]  trig_off;
    logic [63:0] mask;
  } ref_agt_t;

  typedef struct {
    logic [17:0] key;
    logic [5:0]  trig_off;
    logic [63:0] mask;
  } ref_cmt_t;

  ref_ft_t     ref_ft [32];
  int unsigned ref_ft_ptr;
  ref_agt_t    ref_agt [32];
  logic [30:0] ref_agt_plru;
  bit          ref_evict_v_q;
  logic [19:0] ref_evict_reg_q;
  bit          ref_pred_v;
  logic [19:0] ref_pred_reg;
  logic [17:0] ref_pred_key;
  logic [11:0] ref_pred_pch;
  logic [5:0]  ref_pred_off;
  ref_cmt_t    ref_cmt_q [4];
  int          ref_cmt_cnt;

  // Coverage counters for L2 Bingo AGT
  int unsigned cov_bg_ev_hit;
  int unsigned cov_bg_ev_trig_coll;
  int unsigned cov_bg_agt_hit;
  int unsigned cov_bg_promote;
  int unsigned cov_bg_trigger;
  int unsigned cov_bg_dbl_cmt_guard;
  int unsigned cov_bg_two_push;

  function automatic logic [30:0] ref_plru32_upd(input logic [30:0] p, input int unsigned slot);
    logic [30:0] n;
    int node;
    n    = p;
    node = 0;
    for (int lvl = 4; lvl >= 0; lvl--) begin
      if ((slot >> lvl) & 1) begin
        n[node] = 1'b0;
        node    = 2 * node + 2;
      end else begin
        n[node] = 1'b1;
        node    = 2 * node + 1;
      end
    end
    return n;
  endfunction

  function automatic int unsigned ref_plru32_vic(input logic [30:0] p);
    int node;
    int unsigned s;
    node = 0;
    s    = 0;
    for (int lvl = 4; lvl >= 0; lvl--) begin
      bit go_r;
      go_r = p[node];
      s    = (s << 1) | {31'd0, go_r};
      node = 2 * node + (go_r ? 2 : 1);
    end
    return s;
  endfunction

  task automatic ref_bg_reset();
    for (int i = 0; i < 32; i++) begin
      ref_ft[i].v  = 1'b0;
      ref_agt[i].v = 1'b0;
    end
    ref_ft_ptr      = 0;
    ref_agt_plru    = 31'd0;
    ref_evict_v_q   = 1'b0;
    ref_evict_reg_q = 20'd0;
    ref_pred_v      = 1'b0;
    ref_cmt_cnt     = 0;
  endtask

  task automatic ref_bg_step(
    input bit          tv,
    input logic [25:0] tline,
    input logic [11:0] tpch,
    input bit          ev_v,
    input logic [19:0] ev_reg,
    input bit          pconsume,
    input bit          cpop
  );
    bit          agt_v_pre [32];
    int          cmt_cnt_d;
    ref_cmt_t    cmt_q_d [4];
    bit          pred_v_d;
    logic [19:0] pred_reg_d;
    logic [17:0] pred_key_d;
    logic [11:0] pred_pch_d;
    logic [5:0]  pred_off_d;
    int          ev_hit_idx;
    bit          pushed_ev, pushed_pr;

    for (int i = 0; i < 32; i++) agt_v_pre[i] = ref_agt[i].v;

    // Pop commit queue
    cmt_cnt_d = ref_cmt_cnt;
    for (int i = 0; i < 4; i++) begin
      cmt_q_d[i] = (cpop && (i + 1 < 4)) ? ref_cmt_q[i + 1] : ref_cmt_q[i];
    end
    if (cpop && (cmt_cnt_d > 0)) cmt_cnt_d--;

    pred_v_d   = pconsume ? 1'b0 : ref_pred_v;
    pred_reg_d = ref_pred_reg;
    pred_key_d = ref_pred_key;
    pred_pch_d = ref_pred_pch;
    pred_off_d = ref_pred_off;

    ev_hit_idx = -1;
    pushed_ev  = 1'b0;
    pushed_pr  = 1'b0;

    // Evict using registered evict_v_q / evict_reg_q
    if (ref_evict_v_q) begin
      for (int i = 0; i < 32; i++) begin
        if (ref_agt[i].v && (ref_agt[i].reg_id == ref_evict_reg_q)) begin
          ev_hit_idx = i;
          cov_bg_ev_hit++;
          if ((ref_agt[i].mask & ~(64'd1 << ref_agt[i].trig_off)) != 64'd0) begin
            if (cmt_cnt_d < 4) begin
              cmt_q_d[cmt_cnt_d] = '{ref_agt[i].key, ref_agt[i].trig_off, ref_agt[i].mask};
              cmt_cnt_d++;
              pushed_ev = 1'b1;
            end
          end
          ref_agt[i].v = 1'b0;
          break;
        end
      end
    end

    // Trigger
    if (tv) begin
      logic [19:0] reg_id;
      logic [5:0]  off;
      logic [17:0] key;
      int          ai, fi, vict;
      reg_id = tline[25:6];
      off    = tline[5:0];
      key    = {tpch, off};

      if (ref_evict_v_q && (reg_id == ref_evict_reg_q) && (ev_hit_idx >= 0)) begin
        cov_bg_ev_trig_coll++;
      end

      ai = -1;
      for (int i = 0; i < 32; i++) begin
        if (ref_agt[i].v && (ref_agt[i].reg_id == reg_id)) begin ai = i; break; end
      end
      if (ai >= 0) begin
        cov_bg_agt_hit++;
        ref_agt[ai].mask = ref_agt[ai].mask | (64'd1 << off);
        ref_agt_plru     = ref_plru32_upd(ref_agt_plru, u32_t'(ai));
      end else begin
        fi = -1;
        for (int i = 0; i < 32; i++) begin
          if (ref_ft[i].v && (ref_ft[i].reg_id == reg_id)) begin fi = i; break; end
        end
        if (fi >= 0) begin
          if (ref_ft[fi].trig_off != off) begin
            cov_bg_promote++;
            vict = -1;
            for (int i = 0; i < 32; i++) begin
              if (!agt_v_pre[i]) begin vict = i; break; end
            end
            if (vict < 0) vict = int'(ref_plru32_vic(ref_agt_plru));
            if (vict == ev_hit_idx) cov_bg_dbl_cmt_guard++;
            if (ref_agt[vict].v) begin
              if ((ref_agt[vict].mask & ~(64'd1 << ref_agt[vict].trig_off)) != 64'd0) begin
                if (cmt_cnt_d < 4) begin
                  cmt_q_d[cmt_cnt_d] = '{ref_agt[vict].key, ref_agt[vict].trig_off, ref_agt[vict].mask};
                  cmt_cnt_d++;
                  pushed_pr = 1'b1;
                end
              end
            end
            ref_agt[vict] = '{1'b1, reg_id, ref_ft[fi].key, ref_ft[fi].trig_off,
                              (64'd1 << ref_ft[fi].trig_off) | (64'd1 << off)};
            ref_agt_plru  = ref_plru32_upd(ref_agt_plru, u32_t'(vict));
            ref_ft[fi].v  = 1'b0;
          end
        end else begin
          cov_bg_trigger++;
          ref_ft[ref_ft_ptr] = '{1'b1, reg_id, key, off};
          ref_ft_ptr         = (ref_ft_ptr + 1) & 31;
          pred_v_d           = 1'b1;
          pred_reg_d         = reg_id;
          pred_key_d         = key;
          pred_pch_d         = tpch;
          pred_off_d         = off;
        end
      end
    end

    if (pushed_ev && pushed_pr) cov_bg_two_push++;

    ref_pred_v      = pred_v_d;
    ref_pred_reg    = pred_reg_d;
    ref_pred_key    = pred_key_d;
    ref_pred_pch    = pred_pch_d;
    ref_pred_off    = pred_off_d;
    for (int i = 0; i < 4; i++) ref_cmt_q[i] = cmt_q_d[i];
    ref_cmt_cnt     = cmt_cnt_d;
    ref_evict_v_q   = ev_v;
    ref_evict_reg_q = ev_reg;
  endtask

  // =========================================================================
  // Cycle driver & bit-exact output checker
  // =========================================================================
  int unsigned cyc_cnt;
  logic [63:0] rng;

  function automatic logic [63:0] next_rng(input logic [63:0] s);
    logic [63:0] x;
    x = s;
    x = x ^ (x << 13);
    x = x ^ (x >> 7);
    x = x ^ (x << 17);
    return x;
  endfunction

  task automatic step_and_check(
    input bit          i_rst_n,
    input bit          i_l3_tv,
    input logic [25:0] i_l3_tline,
    input bit          i_l3_tmiss,
    input bit          i_bg_tv,
    input logic [25:0] i_bg_tline,
    input logic [11:0] i_bg_tpch,
    input bit          i_bg_ev_v,
    input logic [19:0] i_bg_ev_reg,
    input bit          i_bg_pconsume,
    input bit          i_bg_cpop
  );
    bit          exp_l3_v;
    logic [25:0] exp_l3_line;

    rst_n           = i_rst_n;
    l3_train_v      = i_l3_tv;
    l3_train_line   = i_l3_tline;
    l3_train_miss   = i_l3_tmiss;
    bg_trig_v       = i_bg_tv;
    bg_trig_line    = i_bg_tline;
    bg_trig_pch     = i_bg_tpch;
    bg_evict_v      = i_bg_ev_v;
    bg_evict_reg    = i_bg_ev_reg;
    bg_pred_consume = i_bg_pconsume;
    bg_cmt_pop      = i_bg_cpop;

    #1; // Let combinational outputs settle before posedge clk

    if (i_rst_n) begin
      // Check L3 combinational outputs
      ref_l3_comb_cand(exp_l3_v, exp_l3_line);
      if ((l3_cand_v !== exp_l3_v) || (exp_l3_v && (l3_cand_line !== exp_l3_line))) begin
        $display("FAIL [L3_PF] cyc=%0d cand_v dut=%b ref=%b cand_line dut=0x%07x ref=0x%07x",
                 cyc_cnt, l3_cand_v, exp_l3_v, l3_cand_line, exp_l3_line);
        $fatal(1);
      end

      // Check Bingo AGT registered outputs
      if (bg_pred_pend_v_q !== ref_pred_v) begin
        $display("FAIL [BINGO] cyc=%0d pred_pend_v dut=%b ref=%b", cyc_cnt, bg_pred_pend_v_q, ref_pred_v);
        $fatal(1);
      end
      if (ref_pred_v) begin
        if ((bg_pred_pend_reg_q !== ref_pred_reg) || (bg_pred_pend_key_q !== ref_pred_key) ||
            (bg_pred_pend_pch_q !== ref_pred_pch) || (bg_pred_pend_off_q !== ref_pred_off)) begin
          $display("FAIL [BINGO] cyc=%0d pred_pend payload mismatch", cyc_cnt);
          $fatal(1);
        end
      end
      if (bg_cmt_empty !== (ref_cmt_cnt == 0)) begin
        $display("FAIL [BINGO] cyc=%0d cmt_empty dut=%b ref=%b (ref_cnt=%0d)",
                 cyc_cnt, bg_cmt_empty, (ref_cmt_cnt == 0), ref_cmt_cnt);
        $fatal(1);
      end
      if (ref_cmt_cnt > 0) begin
        if ((bg_cmt_head_key  !== ref_cmt_q[0].key)      ||
            (bg_cmt_head_off  !== ref_cmt_q[0].trig_off) ||
            (bg_cmt_head_mask !== ref_cmt_q[0].mask)) begin
          $display("FAIL [BINGO] cyc=%0d cmt_head mismatch dut(k=%05x o=%02d m=%016x) ref(k=%05x o=%02d m=%016x)",
                   cyc_cnt, bg_cmt_head_key, bg_cmt_head_off, bg_cmt_head_mask,
                   ref_cmt_q[0].key, ref_cmt_q[0].trig_off, ref_cmt_q[0].mask);
          $fatal(1);
        end
      end
    end

    @(posedge clk);
    if (!i_rst_n) begin
      ref_l3_reset();
      ref_bg_reset();
    end else begin
      ref_l3_step(i_l3_tv, i_l3_tline, i_l3_tmiss);
      ref_bg_step(i_bg_tv, i_bg_tline, i_bg_tpch, i_bg_ev_v, i_bg_ev_reg, i_bg_pconsume, i_bg_cpop);
    end
    #1;
    cyc_cnt++;
  endtask

  // =========================================================================
  // Directed + 100k-cycle randomized test suite
  // =========================================================================
  logic [25:0] l3_stream_base [8];
  int          l3_stream_dir  [8];

  initial begin
    cyc_cnt = 0;
    rng     = 64'hCAFE_BABE_1234_5678;

    cov_l3_emit          = 0;
    cov_l3_s1_haz_ent    = 0;
    cov_l3_s1_haz_line   = 0;
    cov_l3_step_ab_coll  = 0;
    cov_l3_alloc_plru    = 0;
    cov_l3_neg_dir       = 0;
    cov_l3_pos_dir       = 0;
    cov_bg_ev_hit        = 0;
    cov_bg_ev_trig_coll  = 0;
    cov_bg_agt_hit       = 0;
    cov_bg_promote       = 0;
    cov_bg_trigger       = 0;
    cov_bg_dbl_cmt_guard = 0;
    cov_bg_two_push      = 0;

    // 1. Synchronous reset (4 cycles)
    repeat (4) step_and_check(0, 0, 26'd0, 0, 0, 26'd0, 12'd0, 0, 20'd0, 0, 0);

    // 2. Directed L3 PF: back-to-back same-line & same-entry S1->S2 hazard + Step A vs Step B-S2 collision
    step_and_check(1, 1, 26'h200_0100, 1, 0, 26'd0, 12'd0, 0, 20'd0, 0, 0); // alloc line 0x200_0100
    step_and_check(1, 1, 26'h200_0100, 1, 0, 26'd0, 12'd0, 0, 20'd0, 0, 0); // same-line hazard in S1!
    step_and_check(1, 1, 26'h200_0101, 1, 0, 26'd0, 12'd0, 0, 20'd0, 0, 0); // hit entry 0 (dir=+1)
    step_and_check(1, 1, 26'h200_0102, 1, 0, 26'd0, 12'd0, 0, 20'd0, 0, 0); // S1->S2 same-entry squash!
    step_and_check(1, 1, 26'h200_0103, 0, 0, 26'd0, 12'd0, 0, 20'd0, 0, 0); // hit entry 0 while Step A pops!
    step_and_check(1, 1, 26'h200_0104, 0, 0, 26'd0, 12'd0, 0, 20'd0, 0, 0); // Step A & Step B-S2 collision!
    // Negative direction stream + page crossing
    step_and_check(1, 1, 26'h200_0402, 1, 0, 26'd0, 12'd0, 0, 20'd0, 0, 0);
    step_and_check(1, 0, 26'd0,        0, 0, 26'd0, 12'd0, 0, 20'd0, 0, 0);
    step_and_check(1, 1, 26'h200_0400, 1, 0, 26'd0, 12'd0, 0, 20'd0, 0, 0); // dir=-1, conf=1
    step_and_check(1, 0, 26'd0,        0, 0, 26'd0, 12'd0, 0, 20'd0, 0, 0);
    step_and_check(1, 1, 26'h200_03FE, 0, 0, 26'd0, 12'd0, 0, 20'd0, 0, 0); // cross page boundary, conf=2
    repeat (6) step_and_check(1, 0, 26'd0, 0, 0, 26'd0, 12'd0, 0, 20'd0, 0, 0);

    // 3. Directed L2 Bingo AGT: fill all 32 AGT entries, then hit evict_q vs a_match,
    //    then trigger full-AGT double-commit guard (a_vict == ev_idx) AND 2-push (a_vict != ev_idx)
    for (int r = 0; r < 32; r++) begin
      // Insert reg r into FT (off=1), then promote into AGT (off=2), then hit (off=3)
      step_and_check(1, 0, 26'd0, 0, 1, {20'(r), 6'd1}, 12'(r), 0, 20'd0, 1, 1);
      step_and_check(1, 0, 26'd0, 0, 1, {20'(r), 6'd2}, 12'(r), 0, 20'd0, 1, 1);
      step_and_check(1, 0, 26'd0, 0, 1, {20'(r), 6'd3}, 12'(r), 0, 20'd0, 1, 1);
    end
    // Now AGT is 100% full (regs 0..31). Put reg 100 and reg 101 into FT.
    step_and_check(1, 0, 26'd0, 0, 1, {20'd100, 6'd4}, 12'h100, 0, 20'd0, 1, 1);
    step_and_check(1, 0, 26'd0, 0, 1, {20'd101, 6'd5}, 12'h101, 0, 20'd0, 1, 1);
    // Cycle T: present evict_v for reg 5 (latches into evict_v_q / evict_reg_q)
    step_and_check(1, 0, 26'd0, 0, 0, 26'd0, 12'd0, 1, 20'd5, 1, 1);
    // Cycle T+1: same-region collision! trig_v on reg 5 while evict_reg_q == 5 (evict_q > a_match!)
    step_and_check(1, 0, 26'd0, 0, 1, {20'd5, 6'd10}, 12'h55, 0, 20'd0, 1, 0);
    // Refill reg 5 into AGT so AGT is 100% full again (reg 5 is now in FT at off=10)
    step_and_check(1, 0, 26'd0, 0, 1, {20'd5, 6'd11}, 12'h55, 0, 20'd0, 1, 1);
    // Force a_vict == ev_idx: read PLRU victim from ref_agt_plru, evict that exact reg on T, promote reg 100 on T+1!
    begin
      int unsigned pv;
      logic [19:0] pv_reg;
      pv     = ref_plru32_vic(ref_agt_plru);
      pv_reg = ref_agt[pv].reg_id;
      step_and_check(1, 0, 26'd0, 0, 0, 26'd0, 12'd0, 1, pv_reg, 1, 1);
      step_and_check(1, 0, 26'd0, 0, 1, {20'd100, 6'd20}, 12'h100, 0, 20'd0, 1, 0);
    end
    // Now force a_vict != ev_idx when AGT is full (both ev_cmt_v and pr_cmt_v fire -> 2 pushes!)
    begin
      int unsigned pv, other_idx;
      logic [19:0] other_reg;
      pv        = ref_plru32_vic(ref_agt_plru);
      other_idx = (pv + 1) & 31;
      other_reg = ref_agt[other_idx].reg_id;
      step_and_check(1, 0, 26'd0, 0, 0, 26'd0, 12'd0, 1, other_reg, 1, 1);
      step_and_check(1, 0, 26'd0, 0, 1, {20'd101, 6'd21}, 12'h101, 0, 20'd0, 1, 0);
    end
    repeat (6) step_and_check(1, 0, 26'd0, 0, 0, 26'd0, 12'd0, 0, 20'd0, 1, 1);

    // 4. Randomized stress test (NCYC cycles, default >= 100,000) with mid-run resets & tight pools
    for (int s = 0; s < 8; s++) begin
      l3_stream_base[s] = 26'h200_0000 + (26'(s) << 12);
      l3_stream_dir[s]  = (s & 1) ? -1 : 1;
    end

    for (int c = 0; c < NCYC; c++) begin
      bit          do_rst;
      bit          l3_tv, l3_tm;
      logic [25:0] l3_tl;
      bit          bg_tv, bg_ev, bg_pc, bg_cp;
      logic [25:0] bg_tl;
      logic [11:0] bg_tp;
      logic [19:0] bg_er;
      int          sid, delta;
      logic [19:0] reg_pool;

      rng    = next_rng(rng);
      do_rst = ((c == 25000) || (c == 75000));

      // L3 stream PF stimulus: 85% valid, mix of strided streams, same-line repeats, and random RAM/non-RAM lines
      l3_tv = (rng[3:0] < 4'd14);
      l3_tm = (rng[5:4] != 2'd0);
      if (rng[7:6] == 2'd0) begin
        // Random boundary/RAM/non-RAM line to trigger PLRU evictions & boundary checks
        case (rng[10:8])
          3'd0: l3_tl = 26'h100_0000 + {20'd0, rng[16:11]}; // 0x4000_0000
          3'd1: l3_tl = 26'h13F_FFF0 + {21'd0, rng[15:11]}; // 0x4FFF_FFC0 edge
          3'd2: l3_tl = 26'h3FF_FFF0 + {21'd0, rng[15:11]}; // 0xFFFF_FFC0 edge
          3'd3: l3_tl = 26'h000_0000 + {20'd0, rng[16:11]}; // non-RAM
          default: l3_tl = 26'h200_0000 | {14'd0, rng[22:11]};
        endcase
      end else begin
        sid   = int'(rng[10:8]);
        delta = (rng[12:11] == 2'd0) ? 0 : (1 + int'(rng[14:13])); // 0 repeats exact same line!
        l3_stream_base[sid] = l3_stream_base[sid] + 26'(l3_stream_dir[sid] * delta);
        l3_tl = l3_stream_base[sid];
      end

      // L2 Bingo AGT stimulus: alternate high-fill (low evict) and high-evict phases so AGT saturates
      // frequently and exercises full-AGT a_vict==ev_idx double-commit guard & 2-push hundreds of times!
      rng      = next_rng(rng);
      bg_tv    = (rng[2:0] < 3'd7);
      reg_pool = {14'd0, rng[8:3] % 6'd40};
      bg_tl    = {reg_pool, rng[14:9]};
      bg_tp    = rng[26:15];
      bg_ev    = c[7] ? (rng[30:27] < 4'd2) : (rng[29:27] < 3'd5);
      bg_er    = {14'd0, rng[35:30] % 6'd40};
      bg_pc    = rng[36];
      bg_cp    = (rng[38:37] != 2'd0); // sometimes holds cmt_q full (cnt=3,4) to test overflow

      step_and_check(!do_rst, l3_tv, l3_tl, l3_tm, bg_tv, bg_tl, bg_tp, bg_ev, bg_er, bg_pc, bg_cp);
    end

    // Verify all critical corner cases were actually exercised!
    if (cov_l3_emit == 0 || cov_l3_s1_haz_ent == 0 || cov_l3_s1_haz_line == 0 ||
        cov_l3_step_ab_coll == 0 || cov_l3_alloc_plru == 0 || cov_l3_pos_dir == 0 || cov_l3_neg_dir == 0) begin
      $display("FAIL: Missing L3 PF corner coverage!");
      $fatal(1);
    end
    if (cov_bg_ev_hit == 0 || cov_bg_ev_trig_coll == 0 || cov_bg_agt_hit == 0 ||
        cov_bg_promote == 0 || cov_bg_trigger == 0 || cov_bg_dbl_cmt_guard == 0 || cov_bg_two_push == 0) begin
      $display("FAIL: Missing L2 Bingo AGT corner coverage!");
      $fatal(1);
    end

    $display("PASS memsys_pf_w1_tb: %0d cycles, 0 mismatches", cyc_cnt);
    $display("  [L3_PF cov] emit=%0d s1_haz_ent=%0d s1_haz_line=%0d step_ab_coll=%0d alloc_plru=%0d pos=%0d neg=%0d",
             cov_l3_emit, cov_l3_s1_haz_ent, cov_l3_s1_haz_line, cov_l3_step_ab_coll,
             cov_l3_alloc_plru, cov_l3_pos_dir, cov_l3_neg_dir);
    $display("  [BINGO cov] ev_hit=%0d ev_trig_coll=%0d agt_hit=%0d promote=%0d trigger=%0d dbl_cmt_guard=%0d two_push=%0d",
             cov_bg_ev_hit, cov_bg_ev_trig_coll, cov_bg_agt_hit, cov_bg_promote,
             cov_bg_trigger, cov_bg_dbl_cmt_guard, cov_bg_two_push);
    $finish;
  end
endmodule
`default_nettype wire
