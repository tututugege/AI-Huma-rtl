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

  // ---- P1: parallel store commit matching (pure-FF wbd_win pre-mux + 2x4b one-hot popcount) ----
  logic [NCM-1:0]  is_st_op, stq_eq_commit, cm_store, first_st;
  logic [NCM-1:0]  wbd_win, wbd_pfx, slot_go;
  logic [SQW-1:0]  commit_ptr;
  logic [CNTW-1:0] n_wbd_ok, commit_tag_d;
  logic [NCM:0]    cnt_oh, cm_oh;
  logic [NCM-1:0]  cnt_ge;
  logic            first_ok;
  /* verilator lint_off UNUSEDSIGNAL */  // unused ttg_first_set.any; n_m_raw/free_if_cmt_ok for cec_lp_ptr_w8c
  logic            unused_any_cm_st;
  logic [CNTW-1:0] n_m_raw, free_if_cmt_ok;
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

  ttg_popcount #(.N(NCM), .CW(CNTW)) u_n_wbd (.bits(wbd_pfx), .count(n_wbd_ok));

  // Wave 9 T5a: 2x4b one-hot popcount of cm_store[7:0] (4 gates total, zero binary adders/comparators)
  function automatic logic [4:0] pop4_oh(input logic [3:0] x);
    logic [4:0] oh;
    logic       p01, g01, x01, p23, g23, x23;
    p01 = x[0] | x[1]; g01 = x[0] & x[1]; x01 = x[0] ^ x[1];
    p23 = x[2] | x[3]; g23 = x[2] & x[3]; x23 = x[2] ^ x[3];
    oh[0] = !p01 & !p23;
    oh[1] = (x01 & !p23) | (!p01 & x23);
    oh[2] = (g01 & !p23) | (x01 & x23) | (!p01 & g23);
    oh[3] = (g01 & x23) | (x01 & g23);
    oh[4] = g01 & g23;
    return oh;
  endfunction

  always_comb begin
    if (NCM == 8) begin
      logic [4:0] lo_oh, hi_oh;
      lo_oh  = pop4_oh(cm_store[3:0]);
      hi_oh  = pop4_oh(cm_store[7:4]);
      cnt_oh = '0;
      for (int a = 0; a <= 4; a++) begin
        for (int b = 0; b <= 4; b++) begin
          cnt_oh[a + b] = cnt_oh[a + b] | (lo_oh[a] & hi_oh[b]);
        end
      end
    end else begin
      logic [CNTW-1:0] cnt_bin;
      cnt_bin = '0;
      for (int i = 0; i < NCM; i++) cnt_bin = cnt_bin + CNTW'(cm_store[i]);
      cnt_oh = '0;
      for (int k = 0; k <= NCM; k++) cnt_oh[k] = (cnt_bin == CNTW'(k));
    end
    for (int j = 0; j < NCM; j++) begin
      cnt_ge[j] = 1'b0;
      for (int k = 1; k <= NCM; k++) begin
        if (k > j) cnt_ge[j] = cnt_ge[j] | cnt_oh[k];
      end
    end
    cm_oh[0] = !first_ok;
    for (int k = 1; k <= NCM; k++) cm_oh[k] = first_ok && cnt_oh[k];
  end

  for (genvar j = 0; j < NCM; j++) begin : g_slot_go
    assign slot_go[j] = first_ok && wbd_pfx[j] && cnt_ge[j];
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

  // ---- P11 + Wave 10 T2: alive_q-masked uncmt_hit_slot, 8x8 balanced first_set_idx64, and mispred hoisted out of
  // 9-way flush mux (dec_rob_idx completely decoupled from g_cm_cand / u_tail_fl_mux / u_free_fl_mux) ----
  logic [CNTW-1:0] tail_tag_hit, tail_tag_fl, tail_no_hit, tail_tag_d;
  logic [CNTW-1:0] stq_free_ret, free_if_cmt_base;
  logic [CNTW-1:0] free_norm_cand [NDIS_ST+1];
  logic [CNTW-1:0] stq_free_norm;
  logic [CNTW-1:0] stq_free_hit_hi, stq_free_hit_lo, stq_free_hit;
  logic [CNTW-1:0] stq_free_fl, free_no_hit, stq_free_d;
  logic [CNTW-1:0] mk_cand [NCM+1], cmt_tag_cand [NCM+1], tail_fl_cand [NCM+1], free_fl_cand [NCM+1];
  logic [CNTW:0]   base_hi, base_lo;
  logic [SQ-1:0]   hit_slot, cmt_mask, alive_uncmt, uncmt_hit_slot;
  logic [SQ-1:0]   hi_elig, lo_elig, hi_hit, lo_hit;
  logic [SQW-1:0]  hi_ix, lo_ix;
  logic            any_hi, any_lo, any_hit, use_hit;

  assign cmt_mask    = cmt_q | cm_go;
  assign alive_uncmt = alive_q & ~cmt_q;
  assign hi_elig     = alive_uncmt & head_ge_q;
  assign lo_elig     = alive_uncmt & ~head_ge_q;
  for (genvar s = 0; s < SQ; s++) begin : g_hit
    assign hit_slot[s] = ttg_rob_younger(sq_rob_idx[s], sq_rob_flag[s], dec_rob_idx, dec_rob_flag);
  end
  // Masking with pure-FF alive_q guarantees hit_lt_cnt === 1 whenever any_hit == 1;
  // committing stores are strictly older than any unresolved mispredicted branch: hit_slot & cm_go == 0.
  assign uncmt_hit_slot = hit_slot & alive_uncmt;
`ifndef SYNTHESIS
  assert property (@(posedge clk) disable iff (!rst_n) !(mispred && (|(hit_slot & cm_go))));
`endif
  // Parallel hi/lo split on registered head_ge_q & alive_uncmt (1 AND gate after hit_slot)
  assign hi_hit = hit_slot & hi_elig;
  assign lo_hit = hit_slot & lo_elig;

  // Explicit 8x8 grouped balanced tree for 64-bit first-set index (replaces 64b ttg_first_set + onehot_to_idx)
  function automatic logic [6:0] first_set_idx64(input logic [63:0] x);
    logic [7:0]      gv;
    logic [7:0][2:0] gix;
    logic [3:0]      gl, gh, gl_oh, gh_oh;
    logic            any_l, any_h, any_all;
    logic [1:0]      gl_ix, gh_ix;
    logic [2:0]      l_lo3, h_lo3;
    logic [5:0]      idx_all;
    for (int g = 0; g < 8; g++) begin
      logic [3:0] lo, hi;
      logic       lo_v, hi_v;
      logic [1:0] nlo_ix, nhi_ix;
      lo        = x[g*8 +: 4];
      hi        = x[g*8 + 4 +: 4];
      lo_v      = |lo;
      hi_v      = |hi;
      nlo_ix[1] = !lo[0] & !lo[1];
      nlo_ix[0] = !lo[0] & (lo[1] | !lo[2]);
      nhi_ix[1] = !hi[0] & !hi[1];
      nhi_ix[0] = !hi[0] & (hi[1] | !hi[2]);
      gv[g]     = lo_v | hi_v;
      gix[g]    = lo_v ? {1'b0, nlo_ix} : {1'b1, nhi_ix};
    end
    gl       = gv[3:0];
    gh       = gv[7:4];
    any_l    = |gl;
    any_h    = |gh;
    any_all  = any_l | any_h;
    gl_ix[1] = !gl[0] & !gl[1];
    gl_ix[0] = !gl[0] & (gl[1] | !gl[2]);
    gh_ix[1] = !gh[0] & !gh[1];
    gh_ix[0] = !gh[0] & (gh[1] | !gh[2]);
    gl_oh[0] = gl[0];
    gl_oh[1] = gl[1] & !gl[0];
    gl_oh[2] = gl[2] & !gl[1] & !gl[0];
    gl_oh[3] = gl[3] & !gl[2] & !gl[1] & !gl[0];
    gh_oh[0] = gh[0];
    gh_oh[1] = gh[1] & !gh[0];
    gh_oh[2] = gh[2] & !gh[1] & !gh[0];
    gh_oh[3] = gh[3] & !gh[2] & !gh[1] & !gh[0];
    l_lo3    = ({3{gl_oh[0]}} & gix[0]) | ({3{gl_oh[1]}} & gix[1]) |
               ({3{gl_oh[2]}} & gix[2]) | ({3{gl_oh[3]}} & gix[3]);
    h_lo3    = ({3{gh_oh[0]}} & gix[4]) | ({3{gh_oh[1]}} & gix[5]) |
               ({3{gh_oh[2]}} & gix[6]) | ({3{gh_oh[3]}} & gix[7]);
    idx_all  = any_l ? {1'b0, gl_ix, l_lo3} : {1'b1, gh_ix, h_lo3};
    return {any_all, idx_all};
  endfunction

  if (SQ == 64) begin : g_fs64
    logic [6:0] hi_res, lo_res;
    assign hi_res = first_set_idx64(hi_hit);
    assign lo_res = first_set_idx64(lo_hit);
    assign any_hi = hi_res[6];
    assign hi_ix  = hi_res[5:0];
    assign any_lo = lo_res[6];
    assign lo_ix  = lo_res[5:0];
  end else begin : g_fs_gen
    logic [SQ-1:0] hi_oh, lo_oh;
    ttg_first_set #(.N(SQ)) u_fhi (.req(hi_hit), .onehot(hi_oh), .any(any_hi));
    ttg_first_set #(.N(SQ)) u_flo (.req(lo_hit), .onehot(lo_oh), .any(any_lo));
    ttg_onehot_to_idx #(.N(SQ)) u_ixhi (.onehot(hi_oh), .idx(hi_ix));
    ttg_onehot_to_idx #(.N(SQ)) u_ixlo (.onehot(lo_oh), .idx(lo_ix));
  end
  assign any_hit = any_hi || any_lo;

  // Path 1 (norm): 100% independent of rob_commit / flush / mispred; 1-level onehot mux after al_oh
  assign stq_free_ret = stq_free_q + n_ret;
  for (genvar k = 0; k <= NDIS_ST; k++) begin : g_free_norm_cand
    assign free_norm_cand[k] = stq_free_ret - CNTW'(k);
  end
  ttg_onehot_mux #(.N(NDIS_ST + 1), .W(CNTW)) u_free_norm_mux (
    .sel(al_oh), .data(free_norm_cand), .out(stq_free_norm)
  );

  // Path 3 (mispred) base arithmetic (independent of rob_commit & flush; zero hi_lt_cnt/lo_lt_cnt comparators!)
  assign tail_tag_hit     = any_hi ? {head_tag_q[SQW], hi_ix} : {!head_tag_q[SQW], lo_ix};
  assign base_lo          = (CNTW + 1)'(head_w) + (CNTW + 1)'(n_ret);
  assign base_hi          = (CNTW + 1)'(SQ) + base_lo;
  assign stq_free_hit_hi  = CNTW'(base_hi - (CNTW + 1)'(hi_ix));
  assign stq_free_hit_lo  = CNTW'(base_lo - (CNTW + 1)'(lo_ix));
  assign stq_free_hit     = any_hi ? stq_free_hit_hi : stq_free_hit_lo;
  assign free_if_cmt_base = (CNTW'(SQ) - ccount_w) + n_ret;

  // Pre-compute ALL 9 flush candidates (k=0..8) in parallel with ROB (0 dependency on cm_store/mispred/dec_rob_idx!)
  for (genvar k = 0; k <= NCM; k++) begin : g_cm_cand
    logic [CNTW-1:0] mk, cmt_tag_k, ccount_k, keep_tag_k, free_fl_k;
    logic            cmt_gt_cnt_k;
    if (k == 0) begin : g_mk0
      assign mk = '0;
    end else begin : g_mkn
      assign mk = (CNTW'(k) <= n_wbd_ok) ? CNTW'(k) : n_wbd_ok;
    end
    assign mk_cand[k]       = mk;
    assign cmt_tag_k        = commit_tag_q + mk;
    assign cmt_tag_cand[k]  = cmt_tag_k;
    assign ccount_k         = ccount_w + mk;
    assign cmt_gt_cnt_k     = (ccount_k > count_w);
    assign keep_tag_k       = cmt_gt_cnt_k ? tail_tag_q   : cmt_tag_k;
    assign free_fl_k        = cmt_gt_cnt_k ? stq_free_ret : (free_if_cmt_base - mk);
    assign tail_fl_cand[k]  = keep_tag_k;
    assign free_fl_cand[k]  = free_fl_k;
  end

  // Late 9:1 one-hot select driven directly by cm_oh (0 dependency on dec_rob_idx / mispred!)
  ttg_onehot_mux #(.N(NCM + 1), .W(CNTW)) u_cmt_tag_mux (.sel(cm_oh), .data(cmt_tag_cand), .out(commit_tag_d));
  ttg_onehot_mux #(.N(NCM + 1), .W(CNTW)) u_tail_fl_mux (.sel(cm_oh), .data(tail_fl_cand), .out(tail_tag_fl));
  ttg_onehot_mux #(.N(NCM + 1), .W(CNTW)) u_free_fl_mux (.sel(cm_oh), .data(free_fl_cand), .out(stq_free_fl));
  // Reference taps for cec_lp_ptr_w8c (0 fanout in production -> pruned to 0 cells by synthesis)
  ttg_onehot_mux #(.N(NCM + 1), .W(CNTW)) u_nm_raw_ref  (.sel(cnt_oh), .data(mk_cand),     .out(n_m_raw));
  assign free_if_cmt_ok = free_if_cmt_base - n_m_raw;

  // Under !(mispred && |(hit_slot & cm_go)), flush strictly dominates mispred: single 2:1 late select for tail_tag_hit!
  assign tail_no_hit = flush ? tail_tag_fl : (mispred ? tail_tag_q   : tail_tag_al);
  assign free_no_hit = flush ? stq_free_fl : (mispred ? stq_free_ret : stq_free_norm);
  assign use_hit     = !flush && mispred && any_hit;
  assign tail_tag_d  = use_hit ? tail_tag_hit : tail_no_hit;
  assign stq_free_d  = use_hit ? stq_free_hit : free_no_hit;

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
  for (genvar i = 1; i < NDIS_ST; i++) begin : g_sva_al_compact
    assert property (@(posedge clk) disable iff (!rst_n) !al_req[i] || al_req[i-1])
      else $error("[lp_ptr] al_req not prefix-compact: %b", al_req);
  end
  // Check pure-FF ring invariants inside a single synchronous block using local *_q registers
  // directly (avoids Verilator 5.052 --threads 8 MTask race between NBA writes and aliased output wires).
  always_ff @(posedge clk) begin
    if (rst_n) begin
      assert (head_oh_q == SQ'(64'd1 << head_tag_q[SQW-1:0]))
        else $error("[lp_ptr] head_oh_q=%h != 1<<%0d", head_oh_q, head_tag_q[SQW-1:0]);
      assert (stq_free_q == (CNTW'(SQ) - (tail_tag_q - head_tag_q)))
        else $error("[lp_ptr] stq_free_q=%0d != SQ-count=%0d", stq_free_q, CNTW'(SQ) - (tail_tag_q - head_tag_q));
      assert (alive_q == ring_mask_ref(head_tag_q[SQW-1:0], tail_tag_q - head_tag_q))
        else $error("[lp_ptr] alive_q mismatch: alive_q=%h ref=%h head=%0d count=%0d",
                    alive_q, ring_mask_ref(head_tag_q[SQW-1:0], tail_tag_q - head_tag_q),
                    head_tag_q[SQW-1:0], tail_tag_q - head_tag_q);
      assert ((alive_q & cmt_q) == ring_mask_ref(head_tag_q[SQW-1:0],
              ((commit_tag_q - head_tag_q) > (tail_tag_q - head_tag_q))
                ? (tail_tag_q - head_tag_q) : (commit_tag_q - head_tag_q)))
        else $error("[lp_ptr] cmt_q mismatch: cmt=%h ref=%h head=%0d ccount=%0d count=%0d",
                    alive_q & cmt_q,
                    ring_mask_ref(head_tag_q[SQW-1:0],
                      ((commit_tag_q - head_tag_q) > (tail_tag_q - head_tag_q))
                        ? (tail_tag_q - head_tag_q) : (commit_tag_q - head_tag_q)),
                    head_tag_q[SQW-1:0], commit_tag_q - head_tag_q, tail_tag_q - head_tag_q);
    end
  end
`endif

endmodule

`default_nettype wire
