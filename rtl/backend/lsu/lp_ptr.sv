// Ref: back-end/Lsu/RealLsuPipe.cpp  RealLsu (stq_head / stq_count / stq_ccount: comb_stq_commit_p, comb_dis2lsu_p,
`default_nettype none

// STQ pointers of the staged LSU.  Registers: head, head_flag, count (allocated), ccount (committed, not retired),
// plus registered 64-bit alive_q / cmt_q bitmasks (eliminates all count->shift->rotl64 / rotr64 barrel shifters).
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
  // P10 allocation
  input  logic [NDIS-1:0]     al_req,
  output logic [SQ-1:0]       al_v,
  output logic [SQ-1:0][NDIS-1:0] al_slot,
  // P11 mispredict cut (entry ROB pointer)
  input  logic [ROBW-1:0]     sq_rob_idx [SQ],
  input  logic [SQ-1:0]       sq_rob_flag,
  // P14 retire
  input  logic [SQ-1:0]       done_q_vec,    // done bits as registered
  output logic [SQ-1:0]       ev_ret,
  // state / views
  output logic [SQW-1:0]      head_q,
  output logic [SQ-1:0]       head_ge_q,     // mask of entries >= head_q (for hi/lo pick split in lp_wb/lp_stq/lp_ptr)
  output logic                head_flag_q,
  output logic [CNTW-1:0]     count_q,
  output logic [CNTW-1:0]     ccount_q,
  output logic [SQ-1:0]       alive_w,       // inside [head, head + count) at the start of the cycle (registered FF)
  output logic [SQ-1:0]       win4,          // rank < min(ccount, count) at start of cycle (registered FF AND)
  output logic [SQ-1:0]       win13,         // rank < min(ccount, count) at start of cycle (registered FF AND)
  output logic [SQ-1:0]       alive_post,    // inside the final window
  output logic [SQ-1:0]       alive_flushed, // inside the window after rob-flush step only (uncached unit)
  output logic [SQ-1:0]       alive_fl       // rank < count after P11 (srp / unit views)
);

  logic [SQ-1:0] alive_q, cmt_q;

  // ---- P1: parallel store commit matching ----
  logic [NCM-1:0]  cm_store, cm_match, first_st;
  logic [SQW-1:0]  commit_ptr;
  logic [CNTW-1:0] ccount_cm, n_m;
  logic            first_ok, wb_pre;
  assign commit_ptr = head_q + SQW'(ccount_q);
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
  assign ccount_cm = (ccount_q + n_m > CNTW'(SQ)) ? CNTW'(SQ) : ccount_q + n_m;
  for (genvar s = 0; s < SQ; s++) begin : g_cm
    logic [NCM-1:0] by_port;
    for (genvar i = 0; i < NCM; i++) begin : g_p
      assign by_port[i] = cm_match[i] && cm_stq_idx[i] == SQW'(s);
    end
    assign cm_go[s] = |by_port;
  end

  // ---- P10: dispatch slot i takes the entry tail + (number of requests before it) ----
  logic [CNTW-1:0] n_req [NDIS+1];
  logic [CNTW-1:0] count_al;
  for (genvar i = 0; i <= NDIS; i++) begin : g_nreq
    localparam logic [NDIS-1:0] BELOW = NDIS'((64'(1) << i) - 64'(1));
    ttg_popcount #(.N(NDIS), .CW(CNTW)) u_n (.bits(al_req & BELOW), .count(n_req[i]));
  end
  assign count_al = count_q + n_req[NDIS];
  for (genvar s = 0; s < SQ; s++) begin : g_al
    logic [NDIS-1:0] hit;
    for (genvar i = 0; i < NDIS; i++) begin : g_p
      assign hit[i] = al_req[i] && (head_q + SQW'(count_q) + SQW'(n_req[i])) == SQW'(s);
    end
    assign al_slot[s] = hit;
    assign al_v[s] = |hit;
  end

  // ---- P11: rob flush keeps committed stores, mispredict cuts STQ at first uncommitted entry younger than branch ----
  logic [CNTW-1:0] keep_committed, count_flushed, count_m, count_fl, count_fm;
  logic [SQ-1:0]   hit_slot, cmt_mask, uncmt_hit_slot;
  logic [SQ-1:0]   hi_hit, lo_hit, hi_oh, lo_oh;
  logic [SQW-1:0]  hi_ix, lo_ix, first_ix;
  logic            any_hi, any_lo, any_hit;

  assign keep_committed = ccount_cm > count_q ? count_q : ccount_cm;
  assign count_flushed  = flush ? keep_committed : count_al;
  assign count_fm       = flush ? keep_committed : count_q;
  assign cmt_mask       = cmt_q | cm_go;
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
  assign first_ix = (any_hi ? hi_ix : lo_ix) - head_q;
  always_comb begin
    count_m = count_fm;
    if (any_hit && CNTW'(first_ix) < count_fm) count_m = CNTW'(first_ix);
  end
  assign count_fl = mispred ? count_m : count_flushed;

  // ---- P14: up to NRET Done stores at the head retire (4 tiny decoders, no rotl64) ----
  logic [NRET-1:0] ret_ok;
  logic [CNTW-1:0] n_ret;
  logic [SQW:0]    head_sum;
  logic [SQ-1:0]   ev_ret_w;
  always_comb begin
    for (int k = 0; k < NRET; k++) begin
      ret_ok[k] = ccount_q > CNTW'(k) && count_q > CNTW'(k) && done_q_vec[head_q + SQW'(k)];
    end
    n_ret    = '0;
    ev_ret_w = '0;
    if (ret_ok[0]) begin
      n_ret = CNTW'(1);
      ev_ret_w[head_q] = 1'b1;
    end
    if (ret_ok[0] && ret_ok[1]) begin
      n_ret = CNTW'(2);
      ev_ret_w[head_q + SQW'(1)] = 1'b1;
    end
    if (ret_ok[0] && ret_ok[1] && ret_ok[2]) begin
      n_ret = CNTW'(3);
      ev_ret_w[head_q + SQW'(2)] = 1'b1;
    end
    if (&ret_ok) begin
      n_ret = CNTW'(4);
      ev_ret_w[head_q + SQW'(3)] = 1'b1;
    end
    head_sum = {1'b0, head_q} + n_ret[SQW:0];
  end
  assign ev_ret = ev_ret_w;

  // ---- views (pure FF / 1-2 gate logic, zero rotl64 / barrel shifts) ----
  logic [SQW-1:0]  head_d;
  logic [CNTW-1:0] count_d, ccount_d;
  logic [SQ-1:0]   cmt_reg_mask, alive_d, cmt_d;
  assign head_d        = head_sum[SQW-1:0];
  assign count_d       = count_fl - n_ret;
  assign ccount_d      = ccount_cm - n_ret;
  assign alive_w       = alive_q;
  assign cmt_reg_mask  = alive_q & cmt_q;
  assign win4          = cmt_reg_mask;
  assign win13         = cmt_reg_mask;
  assign alive_flushed = alive_q & cmt_mask;
  assign alive_post    = alive_q & ~ev_ret & ~(mispred ? uncmt_hit_slot : '0) & (flush ? cmt_mask : '1);
  assign alive_fl      = alive_q & ~(mispred ? uncmt_hit_slot : '0) & (flush ? cmt_mask : '1);

  // Next-cycle registered masks: match count_d / ccount_d bit-for-bit
  logic [SQ-1:0] alive_pre_ret;
  assign alive_pre_ret = flush   ? (alive_q & cmt_mask) :
                         mispred ? (alive_q & ~uncmt_hit_slot) :
                                   (alive_q | al_v);
  assign alive_d = alive_pre_ret & ~ev_ret;
  assign cmt_d   = cmt_mask & ~ev_ret;

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      head_q      <= '0;
      head_ge_q   <= '1;
      head_flag_q <= 1'b0;
      count_q     <= '0;
      ccount_q    <= '0;
      alive_q     <= '0;
      cmt_q       <= '0;
    end else begin
      head_q      <= head_d;
      head_ge_q   <= SQ'(64'(-1) << head_d);
      head_flag_q <= head_sum[SQW] ? !head_flag_q : head_flag_q;
      count_q     <= count_d;
      ccount_q    <= ccount_d;
      alive_q     <= alive_d;
      cmt_q       <= cmt_d;
    end
  end

`ifndef SYNTHESIS
  function automatic logic [SQ-1:0] ring_mask_ref(input logic [SQW-1:0] head, input logic [CNTW-1:0] cnt);
    logic [SQ-1:0] thermo;
    thermo = (cnt >= CNTW'(SQ)) ? '1 : ~('1 << cnt[SQW-1:0]);
    return SQ'(rotl64(64'(thermo), head));
  endfunction
  assert property (@(posedge clk) disable iff (!rst_n)
    alive_q == ring_mask_ref(head_q, count_q))
    else $error("[lp_ptr] alive_q mismatch: alive_q=%h ref=%h head=%0d count=%0d",
                alive_q, ring_mask_ref(head_q, count_q), head_q, count_q);
  assert property (@(posedge clk) disable iff (!rst_n)
    (alive_q & cmt_q) == ring_mask_ref(head_q, ccount_q > count_q ? count_q : ccount_q))
    else $error("[lp_ptr] cmt_q mismatch: cmt=%h ref=%h head=%0d ccount=%0d count=%0d",
                alive_q & cmt_q, ring_mask_ref(head_q, ccount_q > count_q ? count_q : ccount_q),
                head_q, ccount_q, count_q);
`endif

endmodule

`default_nettype wire
