// Ref: back-end/Lsu/RealLsuPipe.cpp  RealLsu (stq_head / stq_count / stq_ccount: comb_stq_commit_p, comb_dis2lsu_p,
`default_nettype none

// STQ pointers of the staged LSU.  Independent wrap-bit tag registers: head_tag (retire), commit_tag (commit),
// tail_tag (alloc/mispred/flush), plus registered 64-bit alive_q / cmt_q bitmasks.
// count_w / ccount_w are derived from tag differences (zero 5-way serial count_w adder chain).
module lp_ptr
  import ttg_cfg_pkg::*;
  import lp_pkg::*;
  import ttg_util_pkg::ttg_rob_younger;
  import dis_pkg::AMO_LR;
(
  input  logic                clk,
  input  logic                rst_n,
  input  logic                flush,
  input  logic                mispred,
  input  logic [ROBW-1:0]     dec_rob_idx,
  input  logic                dec_rob_flag,
  // P1 commit
  input  logic [NCM-1:0]      cm_valid,
  input  logic [4:0]          cm_type [NCM],
  input  logic [4:0]          cm_amo_op [NCM],
  input  logic [SQW-1:0]      cm_stq_idx [NCM],
  input  logic [SQ-1:0]       wbd_vec,
  output logic [SQ-1:0]       cm_go,
  // P10 allocation (NDIS_ST=4 active store ports, prefix-compact from port 0)
  input  logic [NDIS_ST-1:0]  al_req,
  output logic [SQ-1:0]       al_v,
  output logic [SQ*NDIS_ST-1:0] al_slot,
  // P11 mispredict cut (entry ROB pointer)
  input  logic [ROBW-1:0]     sq_rob_idx [SQ],
  input  logic [SQ-1:0]       sq_rob_flag,
  // P14 retire (done stores + stores atomically enqueued into Micro-WCB this cycle)
  input  logic [SQ-1:0]       done_q_vec,    // done bits as registered
  input  logic [NRET-1:0]     wcb_enq_pop,   // ranks 0..NRET-1 accepted into lp_wcb this cycle
  output logic [SQ-1:0]       ev_ret,
  output logic [NRET-1:0]     ret_pfx_o,     // 4-bit retire prefix for head_w + 0..3 (direct to lp_ldq/lp_wk)
  // state / views
  output logic [SQW-1:0]      head_w,
  output logic [SQ-1:0]       head_ge_q,     // mask of entries >= head_w (for hi/lo pick split in lp_wb/lp_stq/lp_ptr)
  output logic [SQ-1:0]       head_oh_q,     // pure-FF one-hot head mask (1 << head_w) for 0-decode lp_wcb / ev_ret
  output logic                head_flag_w,
  output logic [CNTW-1:0]     tail_tag_w,    // pure FF {stq_tail_flag, stq_tail} for 0-level lp_out
  output logic [CNTW-1:0]     stq_free_w,    // pure FF (SQ - count_w) for 0-level lp_out
  output logic [CNTW-1:0]     count_w,
  output logic [CNTW-1:0]     ccount_w,
  output logic [SQ-1:0]       alive_w,       // inside [head, head + count) at the start of the cycle (registered FF)
  output logic [SQ-1:0]       win13,         // rank < min(ccount, count) at start of cycle (registered FF AND)
  output logic [SQ-1:0]       alive_post,    // inside the final window
  output logic [SQ-1:0]       alive_flushed, // inside the window after rob-flush step only (uncached unit)
  output logic [SQ-1:0]       alive_fl       // rank < count after P11 (srp / unit views)
);

  logic [CNTW-1:0] head_tag_q, commit_tag_q, tail_tag_q, stq_free_q;
  logic [SQ-1:0]   alive_q, cmt_q;

  assign head_w      = head_tag_q[SQW-1:0];
  assign head_flag_w = head_tag_q[SQW];
  assign tail_tag_w  = tail_tag_q;
  assign stq_free_w  = stq_free_q;
  assign count_w     = tail_tag_q - head_tag_q;
  assign ccount_w    = commit_tag_q - head_tag_q;

  // ---- P1: parallel store commit matching (pure-FF wbd_win pre-mux + prefix AND + popcount) ----
  logic [NCM-1:0]  is_st_op, stq_eq_commit, cm_store, first_st;
  logic [NCM-1:0]  wbd_win, wbd_pfx, slot_go;
  logic [SQW-1:0]  commit_ptr;
  logic [CNTW-1:0] n_cm_st, n_wbd_ok, n_m_raw, commit_tag_if_ok, commit_tag_d;
  logic            first_ok;
  /* verilator lint_off UNUSEDSIGNAL */  // waiver: ttg_first_set.any unused; first_ok = |(first_st & stq_eq_commit)
  logic            unused_any_cm_st;
  /* verilator lint_on UNUSEDSIGNAL */

  assign commit_ptr = commit_tag_q[SQW-1:0];
  for (genvar i = 0; i < NCM; i++) begin : g_cm_pre
    assign is_st_op[i]      = (cm_type[i] == 5'd6) || (cm_type[i] == 5'd18 && cm_amo_op[i] != AMO_LR);
    assign stq_eq_commit[i] = (cm_stq_idx[i] == commit_ptr);
    assign cm_store[i]      = cm_valid[i] && is_st_op[i];
    // Pure-FF pre-mux of wbd_vec at commit_ptr + 0..7 (eliminates 8x 64:1 mux on late cm_stq_idx)
    assign wbd_win[i]       = wbd_vec[commit_ptr + SQW'(i)];
  end
  // Parallel prefix AND of pure-FF wbd_win[0..7]
  assign wbd_pfx[0] = wbd_win[0];
  for (genvar j = 1; j < NCM; j++) begin : g_wbd_pfx
    assign wbd_pfx[j] = &wbd_win[j:0];
  end

  ttg_first_set #(.N(NCM)) u_first_st (.req(cm_store), .onehot(first_st), .any(unused_any_cm_st));
  assign first_ok = |(first_st & stq_eq_commit);

  ttg_popcount #(.N(NCM), .CW(CNTW)) u_n_cm_st (.bits(cm_store), .count(n_cm_st));
  ttg_popcount #(.N(NCM), .CW(CNTW)) u_n_wbd   (.bits(wbd_pfx),  .count(n_wbd_ok));
  assign n_m_raw          = (n_cm_st <= n_wbd_ok) ? n_cm_st : n_wbd_ok;
  assign commit_tag_if_ok = commit_tag_q + n_m_raw;
  assign commit_tag_d     = first_ok ? commit_tag_if_ok : commit_tag_q;

  for (genvar j = 0; j < NCM; j++) begin : g_slot_go
    assign slot_go[j] = first_ok && wbd_pfx[j] && (CNTW'(j) < n_cm_st);
  end
  for (genvar s = 0; s < SQ; s++) begin : g_cm
    logic [NCM-1:0] by_off;
    for (genvar j = 0; j < NCM; j++) begin : g_p
      assign by_off[j] = slot_go[j] && ((commit_ptr + SQW'(j)) == SQW'(s));
    end
    assign cm_go[s] = |by_off;
  end

  // ---- P10: prefix-compact NDIS_ST=4 store allocation (constant tail+0..3 offsets from FF tail_tag_q) ----
  logic [NDIS_ST:0] al_oh;
  logic [CNTW-1:0]  tail_al_cand [NDIS_ST+1];
  logic [CNTW-1:0]  tail_tag_al;
  assign al_oh[0] = !al_req[0];
  for (genvar k = 1; k < NDIS_ST; k++) begin : g_al_oh
    assign al_oh[k] = al_req[k-1] && !al_req[k];
  end
  assign al_oh[NDIS_ST] = al_req[NDIS_ST-1];
  for (genvar k = 0; k <= NDIS_ST; k++) begin : g_tail_al_cand
    assign tail_al_cand[k] = tail_tag_q + CNTW'(k);
  end
  ttg_onehot_mux #(.N(NDIS_ST + 1), .W(CNTW)) u_tail_al_mux (
    .sel(al_oh), .data(tail_al_cand), .out(tail_tag_al)
  );
  for (genvar s = 0; s < SQ; s++) begin : g_al
    logic [NDIS_ST-1:0] hit;
    for (genvar i = 0; i < NDIS_ST; i++) begin : g_p
      assign hit[i] = al_req[i] && ((tail_tag_q[SQW-1:0] + SQW'(i)) == SQW'(s));
    end
    assign al_slot[s * NDIS_ST +: NDIS_ST] = hit;
    assign al_v[s] = |hit;
  end

  // ---- P14: up to NRET Done or WCB-enqueued stores at the head retire (using pure-FF head_oh_q, 0 decode) ----
  logic [NRET-1:0] ret_ok, ret_pfx;
  logic [CNTW-1:0] n_ret;
  logic [CNTW-1:0] head_tag_d;
  logic [SQ-1:0]   ev_ret_w;
  always_comb begin
    for (int k = 0; k < NRET; k++) begin
      logic [SQ-1:0] oh_k;
      for (int j = 0; j < SQ; j++) oh_k[j] = head_oh_q[(j - k) & (SQ - 1)];
      ret_ok[k] = (ccount_w > CNTW'(k)) && (count_w > CNTW'(k)) &&
                  ((|(done_q_vec & oh_k)) || wcb_enq_pop[k]);
    end
    ret_pfx[0] = ret_ok[0];
    ret_pfx[1] = ret_ok[0] && ret_ok[1];
    ret_pfx[2] = ret_ok[0] && ret_ok[1] && ret_ok[2];
    ret_pfx[3] = &ret_ok;
    n_ret = ret_pfx[3] ? CNTW'(4) :
            ret_pfx[2] ? CNTW'(3) :
            ret_pfx[1] ? CNTW'(2) :
            ret_pfx[0] ? CNTW'(1) : CNTW'(0);
    for (int j = 0; j < SQ; j++) begin
      ev_ret_w[j] = (head_oh_q[j]                   & ret_pfx[0]) |
                    (head_oh_q[(j - 1) & (SQ - 1)]  & ret_pfx[1]) |
                    (head_oh_q[(j - 2) & (SQ - 1)]  & ret_pfx[2]) |
                    (head_oh_q[(j - 3) & (SQ - 1)]  & ret_pfx[3]);
    end
    head_tag_d = head_tag_q + n_ret;
  end
  assign ev_ret    = ev_ret_w;
  assign ret_pfx_o = ret_pfx;

  // ---- P11 + 3-way parallel tail_tag_d / stq_free_d (W8-C: first_ok=0/1 parallel + zero first_ix subtractor) ----
  logic [CNTW-1:0] ccount_d_ok;
  logic [CNTW-1:0] keep_tag_0, keep_tag_1, tail_tag_hit, tail_exc_0, tail_exc_1, tail_tag_exc, tail_tag_d;
  logic [CNTW-1:0] stq_free_ret, free_if_cmt_base, free_if_cmt_ok;
  logic [CNTW-1:0] free_norm_cand [NDIS_ST+1];
  logic [CNTW-1:0] stq_free_norm, free_flush_0, free_flush_1;
  logic [CNTW-1:0] stq_free_hit_hi, stq_free_hit_lo, stq_free_hit;
  logic [CNTW-1:0] free_exc_0, free_exc_1, stq_free_exc, stq_free_d;
  logic [CNTW:0]   base_hi, base_lo;
  logic [SQ-1:0]   hit_slot, cmt_mask, uncmt_hit_slot;
  logic [SQ-1:0]   hi_hit, lo_hit, hi_oh, lo_oh;
  logic [SQW-1:0]  hi_ix, lo_ix;
  logic            any_hi, any_lo, any_hit;
  logic            cmt_gt_cnt_0, cmt_gt_cnt_1;
  logic            cnt_wrap, cmt0_wrap, cmt1_wrap;
  logic            hi_lt_cnt, lo_lt_cnt, hit_lt_cnt;
  logic            hi_lt_cmt0, lo_lt_cmt0, hit_lt_cmt_0;
  logic            hi_lt_cmt1, lo_lt_cmt1, hit_lt_cmt_1;
  logic            use_hit_m_0, use_hit_m_1;

  assign cmt_mask = cmt_q | cm_go;
  for (genvar s = 0; s < SQ; s++) begin : g_hit
    assign hit_slot[s] = ttg_rob_younger(sq_rob_idx[s], sq_rob_flag[s], dec_rob_idx, dec_rob_flag);
  end
  // Committing stores are strictly older than any unresolved mispredicted branch: hit_slot & cm_go == 0.
  assign uncmt_hit_slot = hit_slot & ~cmt_q;
`ifndef SYNTHESIS
  assert property (@(posedge clk) disable iff (!rst_n) !(mispred && (|(hit_slot & cm_go))));
`endif
  // Parallel hi/lo split on registered head_ge_q (eliminates 64-bit rotr64 barrel shifter)
  assign hi_hit = uncmt_hit_slot & head_ge_q;
  assign lo_hit = uncmt_hit_slot & ~head_ge_q;
  ttg_first_set #(.N(SQ)) u_fhi (.req(hi_hit), .onehot(hi_oh), .any(any_hi));
  ttg_first_set #(.N(SQ)) u_flo (.req(lo_hit), .onehot(lo_oh), .any(any_lo));
  ttg_onehot_to_idx #(.N(SQ)) u_ixhi (.onehot(hi_oh), .idx(hi_ix));
  ttg_onehot_to_idx #(.N(SQ)) u_ixlo (.onehot(lo_oh), .idx(lo_ix));
  assign any_hit = any_hi || any_lo;

  // Path 1 (norm): 100% independent of rob_commit / flush / mispred; 1-level onehot mux after al_oh
  assign stq_free_ret = stq_free_q + n_ret;
  for (genvar k = 0; k <= NDIS_ST; k++) begin : g_free_norm_cand
    assign free_norm_cand[k] = stq_free_ret - CNTW'(k);
  end
  ttg_onehot_mux #(.N(NDIS_ST + 1), .W(CNTW)) u_free_norm_mux (
    .sel(al_oh), .data(free_norm_cand), .out(stq_free_norm)
  );

  // Path 2 (flush): parallel first_ok=0 (pure FF/n_ret) vs first_ok=1 (depends only on n_m_raw)
  assign ccount_d_ok      = ccount_w + n_m_raw;
  assign cmt_gt_cnt_0     = (ccount_w > count_w);
  assign cmt_gt_cnt_1     = (ccount_d_ok > count_w);
  assign keep_tag_0       = cmt_gt_cnt_0 ? tail_tag_q : commit_tag_q;
  assign keep_tag_1       = cmt_gt_cnt_1 ? tail_tag_q : commit_tag_if_ok;
  assign free_if_cmt_base = (CNTW'(SQ) - ccount_w) + n_ret;
  assign free_if_cmt_ok   = free_if_cmt_base - n_m_raw;
  assign free_flush_0     = cmt_gt_cnt_0 ? stq_free_ret : free_if_cmt_base;
  assign free_flush_1     = cmt_gt_cnt_1 ? stq_free_ret : free_if_cmt_ok;

  // Path 3 (mispred): direct hi_ix/lo_ix parallel arithmetic (eliminates serial first_ix subtractor & any_hi mux)
  // hi_ix >= head_w => first_ix = hi_ix - head_w; lo_ix < head_w => first_ix = 64 + lo_ix - head_w.
  assign tail_tag_hit    = any_hi ? {head_tag_q[SQW], hi_ix} : {!head_tag_q[SQW], lo_ix};
  assign base_lo         = (CNTW + 1)'(head_w) + (CNTW + 1)'(n_ret);
  assign base_hi         = (CNTW + 1)'(SQ) + base_lo;
  assign stq_free_hit_hi = CNTW'(base_hi - (CNTW + 1)'(hi_ix));
  assign stq_free_hit_lo = CNTW'(base_lo - (CNTW + 1)'(lo_ix));
  assign stq_free_hit    = any_hi ? stq_free_hit_hi : stq_free_hit_lo;

  assign cnt_wrap     = (tail_tag_q[SQW]       != head_tag_q[SQW]);
  assign cmt0_wrap    = (commit_tag_q[SQW]     != head_tag_q[SQW]);
  assign cmt1_wrap    = (commit_tag_if_ok[SQW] != head_tag_q[SQW]);
  assign hi_lt_cnt    = count_w[SQW]     || cnt_wrap  || (hi_ix < tail_tag_q[SQW-1:0]);
  assign lo_lt_cnt    = count_w[SQW]     || (cnt_wrap  && (lo_ix < tail_tag_q[SQW-1:0]));
  assign hit_lt_cnt   = any_hi ? hi_lt_cnt : lo_lt_cnt;
  assign hi_lt_cmt0   = ccount_w[SQW]    || cmt0_wrap || (hi_ix < commit_tag_q[SQW-1:0]);
  assign lo_lt_cmt0   = ccount_w[SQW]    || (cmt0_wrap && (lo_ix < commit_tag_q[SQW-1:0]));
  assign hit_lt_cmt_0 = any_hi ? hi_lt_cmt0 : lo_lt_cmt0;
  assign hi_lt_cmt1   = ccount_d_ok[SQW] || cmt1_wrap || (hi_ix < commit_tag_if_ok[SQW-1:0]);
  assign lo_lt_cmt1   = ccount_d_ok[SQW] || (cmt1_wrap && (lo_ix < commit_tag_if_ok[SQW-1:0]));
  assign hit_lt_cmt_1 = any_hi ? hi_lt_cmt1 : lo_lt_cmt1;

  assign use_hit_m_0  = any_hit && hit_lt_cnt && (!flush || hit_lt_cmt_0);
  assign use_hit_m_1  = any_hit && hit_lt_cnt && (!flush || hit_lt_cmt_1);

  assign tail_exc_0   = (mispred && use_hit_m_0) ? tail_tag_hit : (flush ? keep_tag_0   : tail_tag_q);
  assign tail_exc_1   = (mispred && use_hit_m_1) ? tail_tag_hit : (flush ? keep_tag_1   : tail_tag_q);
  assign free_exc_0   = (mispred && use_hit_m_0) ? stq_free_hit : (flush ? free_flush_0 : stq_free_ret);
  assign free_exc_1   = (mispred && use_hit_m_1) ? stq_free_hit : (flush ? free_flush_1 : stq_free_ret);

  // Late first_ok selects at final 2:1 mux
  assign tail_tag_exc = first_ok ? tail_exc_1 : tail_exc_0;
  assign stq_free_exc = first_ok ? free_exc_1 : free_exc_0;
  assign tail_tag_d   = (flush || mispred) ? tail_tag_exc : tail_tag_al;
  assign stq_free_d   = (flush || mispred) ? stq_free_exc : stq_free_norm;

  // ---- views (pure FF / 1-2 gate logic, zero rotl64 / barrel shifts) ----
  logic [SQW-1:0]  head_d;
  logic [SQ-1:0]   cmt_reg_mask, alive_d, cmt_d;
  assign head_d        = head_tag_d[SQW-1:0];
  assign alive_w       = alive_q;
  assign cmt_reg_mask  = alive_q & cmt_q;
  assign win13         = cmt_reg_mask;
  assign alive_flushed = alive_q & cmt_mask;
  assign alive_post    = alive_q & ~ev_ret & ~(mispred ? uncmt_hit_slot : '0) & (flush ? cmt_mask : '1);
  assign alive_fl      = alive_q & ~(mispred ? uncmt_hit_slot : '0) & (flush ? cmt_mask : '1);

  // Next-cycle registered masks: match tag differences bit-for-bit
  logic [SQ-1:0] alive_pre_ret;
  assign alive_pre_ret = flush   ? (alive_q & cmt_mask) :
                         mispred ? (alive_q & ~uncmt_hit_slot) :
                                   (alive_q | al_v);
  assign alive_d = alive_pre_ret & ~ev_ret;
  assign cmt_d   = cmt_mask & ~ev_ret;

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      head_tag_q   <= '0;
      commit_tag_q <= '0;
      tail_tag_q   <= '0;
      stq_free_q   <= CNTW'(SQ);
      head_ge_q    <= '1;
      head_oh_q    <= SQ'(64'd1);
      alive_q      <= '0;
      cmt_q        <= '0;
    end else begin
      head_tag_q   <= head_tag_d;
      commit_tag_q <= commit_tag_d;
      tail_tag_q   <= tail_tag_d;
      stq_free_q   <= stq_free_d;
      head_ge_q    <= SQ'(64'(-1) << head_d);
      head_oh_q    <= SQ'(64'd1 << head_d);
      alive_q      <= alive_d;
      cmt_q        <= cmt_d;
    end
  end

`ifndef SYNTHESIS
  assert property (@(posedge clk) disable iff (!rst_n) head_oh_q == SQ'(64'd1 << head_w))
    else $error("[lp_ptr] head_oh_q=%h != 1<<%0d", head_oh_q, head_w);
  logic [NCM-1:0] sva_stq_bad;
  always_comb begin
    logic [SQW-1:0] exp_idx;
    sva_stq_bad = '0;
    exp_idx     = commit_ptr;
    for (int i = 0; i < NCM; i++) begin
      if (cm_store[i]) begin
        sva_stq_bad[i] = (cm_stq_idx[i] != exp_idx);
        exp_idx        = exp_idx + SQW'(1);
      end
    end
  end
  assert property (@(posedge clk) disable iff (!rst_n) !(first_ok && (|sva_stq_bad)))
    else $error("[lp_ptr] non-consecutive cm_stq_idx in commit group: bad=%b commit_ptr=%0d",
                sva_stq_bad, commit_ptr);
  function automatic logic [SQ-1:0] ring_mask_ref(input logic [SQW-1:0] head, input logic [CNTW-1:0] cnt);
    logic [SQ-1:0] thermo;
    thermo = (cnt >= CNTW'(SQ)) ? '1 : ~('1 << cnt[SQW-1:0]);
    return SQ'(rotl64(64'(thermo), head));
  endfunction
  assert property (@(posedge clk) disable iff (!rst_n)
    stq_free_q == (CNTW'(SQ) - count_w))
    else $error("[lp_ptr] stq_free_q=%0d != SQ-count=%0d", stq_free_q, CNTW'(SQ) - count_w);
  for (genvar i = 1; i < NDIS_ST; i++) begin : g_sva_al_compact
    assert property (@(posedge clk) disable iff (!rst_n) !al_req[i] || al_req[i-1])
      else $error("[lp_ptr] al_req not prefix-compact: %b", al_req);
  end
  assert property (@(posedge clk) disable iff (!rst_n)
    alive_q == ring_mask_ref(head_w, count_w))
    else $error("[lp_ptr] alive_q mismatch: alive_q=%h ref=%h head=%0d count=%0d",
                alive_q, ring_mask_ref(head_w, count_w), head_w, count_w);
  assert property (@(posedge clk) disable iff (!rst_n)
    (alive_q & cmt_q) == ring_mask_ref(head_w, ccount_w > count_w ? count_w : ccount_w))
    else $error("[lp_ptr] cmt_q mismatch: cmt=%h ref=%h head=%0d ccount=%0d count=%0d",
                alive_q & cmt_q, ring_mask_ref(head_w, ccount_w > count_w ? count_w : ccount_w),
                head_w, ccount_w, count_w);
`endif

endmodule

`default_nettype wire
