// Ref: back-end/Lsu/RealLsuPipe.cpp  RealLsu (stq_head / stq_count / stq_ccount: comb_stq_commit_p, comb_dis2lsu_p,
`default_nettype none

// STQ pointers of the staged LSU.  Independent wrap-bit tag registers: head_tag (retire), commit_tag (commit),
// tail_tag (alloc/mispred/flush), plus registered 64-bit alive_q / cmt_q bitmasks.
// count_w / ccount_w are derived from tag differences (zero 5-way serial count_w adder chain).
module ref_lp_ptr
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
  // P14 retire
  input  logic [SQ-1:0]       done_q_vec,    // done bits as registered
  output logic [SQ-1:0]       ev_ret,
  // state / views
  output logic [SQW-1:0]      head_w,
  output logic [SQ-1:0]       head_ge_q,     // mask of entries >= head_w (for hi/lo pick split in lp_wb/lp_stq/lp_ptr)
  output logic                head_flag_w,
  output logic [CNTW-1:0]     tail_tag_w,    // pure FF {stq_tail_flag, stq_tail} for 0-level lp_out
  output logic [CNTW-1:0]     stq_free_w,    // pure FF (SQ - count_w) for 0-level lp_out
  output logic [CNTW-1:0]     count_w,
  output logic [CNTW-1:0]     ccount_w,
  output logic [SQ-1:0]       alive_w,       // inside [head, head + count) at the start of the cycle (registered FF)
  output logic [SQ-1:0]       win4,          // rank < min(ccount, count) at start of cycle (registered FF AND)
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

  // ---- P1: parallel store commit matching ----
  logic [NCM-1:0]  cm_store, cm_match, first_st;
  logic [SQW-1:0]  commit_ptr;
  logic [CNTW-1:0] commit_tag_d, n_m;
  logic            first_ok, wb_pre;
  assign commit_ptr = commit_tag_q[SQW-1:0];
  always_comb begin
    first_ok = 1'b0;
    wb_pre   = 1'b1;
    for (int i = 0; i < NCM; i++) begin
      cm_store[i] = cm_valid[i] && (cm_type[i] == 5'd6 || (cm_type[i] == 5'd18 && cm_amo_op[i] != AMO_LR));
      first_st[i] = cm_store[i];
      for (int k = 0; k < i; k++) first_st[i] = first_st[i] && !cm_store[k];
      first_ok = first_ok || (first_st[i] && cm_stq_idx[i] == commit_ptr);
    end
    for (int i = 0; i < NCM; i++) begin
      wb_pre = wb_pre && (!cm_store[i] || wbd_vec[cm_stq_idx[i]]);
      cm_match[i] = cm_store[i] && first_ok && wb_pre;
    end
    n_m = '0;
    for (int i = 0; i < NCM; i++) n_m = n_m + CNTW'(cm_match[i]);
  end
  assign commit_tag_d = commit_tag_q + n_m;
  for (genvar s = 0; s < SQ; s++) begin : g_cm
    logic [NCM-1:0] by_port;
    for (genvar i = 0; i < NCM; i++) begin : g_p
      assign by_port[i] = cm_match[i] && cm_stq_idx[i] == SQW'(s);
    end
    assign cm_go[s] = |by_port;
  end

  // ---- P10: prefix-compact NDIS_ST=4 store allocation (constant tail+0..3 offsets from FF tail_tag_q) ----
  logic [CNTW-1:0] n_al_req;
  logic [CNTW-1:0] tail_tag_al;
  ttg_popcount #(.N(NDIS_ST), .CW(CNTW)) u_n_al (.bits(al_req), .count(n_al_req));
  assign tail_tag_al = tail_tag_q + n_al_req;
  for (genvar s = 0; s < SQ; s++) begin : g_al
    logic [NDIS_ST-1:0] hit;
    for (genvar i = 0; i < NDIS_ST; i++) begin : g_p
      assign hit[i] = al_req[i] && ((tail_tag_q[SQW-1:0] + SQW'(i)) == SQW'(s));
    end
    assign al_slot[s * NDIS_ST +: NDIS_ST] = hit;
    assign al_v[s] = |hit;
  end

  // ---- P11: rob flush keeps committed stores, mispredict cuts STQ at first uncommitted entry younger than branch ----
  logic [CNTW-1:0] keep_tag, tail_tag_flushed, tail_tag_fm, tail_tag_m, tail_tag_d;
  logic [CNTW-1:0] count_fm;
  logic [SQ-1:0]   hit_slot, cmt_mask, uncmt_hit_slot;
  logic [SQ-1:0]   hi_hit, lo_hit, hi_oh, lo_oh;
  logic [SQW-1:0]  hi_ix, lo_ix, first_ix;
  logic            any_hi, any_lo, any_hit;

  assign keep_tag         = ((commit_tag_d - head_tag_q) > count_w) ? tail_tag_q : commit_tag_d;
  assign tail_tag_flushed = flush ? keep_tag : tail_tag_al;
  assign tail_tag_fm      = flush ? keep_tag : tail_tag_q;
  assign count_fm         = tail_tag_fm - head_tag_q;
  assign cmt_mask         = cmt_q | cm_go;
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
  assign any_hit  = any_hi || any_lo;
  assign first_ix = (any_hi ? hi_ix : lo_ix) - head_w;
  always_comb begin
    tail_tag_m = tail_tag_fm;
    if (any_hit && CNTW'(first_ix) < count_fm) tail_tag_m = head_tag_q + CNTW'(first_ix);
  end
  assign tail_tag_d = mispred ? tail_tag_m : tail_tag_flushed;

  // ---- P14: up to NRET Done stores at the head retire (4 tiny decoders, no rotl64) ----
  logic [NRET-1:0] ret_ok;
  logic [CNTW-1:0] n_ret;
  logic [CNTW-1:0] head_tag_d;
  logic [SQ-1:0]   ev_ret_w;
  always_comb begin
    for (int k = 0; k < NRET; k++) begin
      ret_ok[k] = ccount_w > CNTW'(k) && count_w > CNTW'(k) && done_q_vec[head_w + SQW'(k)];
    end
    n_ret    = '0;
    ev_ret_w = '0;
    if (ret_ok[0]) begin
      n_ret = CNTW'(1);
      ev_ret_w[head_w] = 1'b1;
    end
    if (ret_ok[0] && ret_ok[1]) begin
      n_ret = CNTW'(2);
      ev_ret_w[head_w + SQW'(1)] = 1'b1;
    end
    if (ret_ok[0] && ret_ok[1] && ret_ok[2]) begin
      n_ret = CNTW'(3);
      ev_ret_w[head_w + SQW'(2)] = 1'b1;
    end
    if (&ret_ok) begin
      n_ret = CNTW'(4);
      ev_ret_w[head_w + SQW'(3)] = 1'b1;
    end
    head_tag_d = head_tag_q + n_ret;
  end
  assign ev_ret = ev_ret_w;

  // ---- views (pure FF / 1-2 gate logic, zero rotl64 / barrel shifts) ----
  logic [SQW-1:0]  head_d;
  logic [SQ-1:0]   cmt_reg_mask, alive_d, cmt_d;
  assign head_d        = head_tag_d[SQW-1:0];
  assign alive_w       = alive_q;
  assign cmt_reg_mask  = alive_q & cmt_q;
  assign win4          = cmt_reg_mask;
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
  logic [CNTW-1:0] stq_free_d;
  assign stq_free_d = CNTW'(SQ) - (tail_tag_d - head_tag_d);

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      head_tag_q   <= '0;
      commit_tag_q <= '0;
      tail_tag_q   <= '0;
      stq_free_q   <= CNTW'(SQ);
      head_ge_q    <= '1;
      alive_q      <= '0;
      cmt_q        <= '0;
    end else begin
      head_tag_q   <= head_tag_d;
      commit_tag_q <= commit_tag_d;
      tail_tag_q   <= tail_tag_d;
      stq_free_q   <= stq_free_d;
      head_ge_q    <= SQ'(64'(-1) << head_d);
      alive_q      <= alive_d;
      cmt_q        <= cmt_d;
    end
  end

`ifndef SYNTHESIS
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
