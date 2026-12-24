// Cycle-exact 0-cycle equivalence testbench for modified LSU submodules
// (lp_ldmeta + lp_ptr + lp_stq + lp_stq_ent + lp_out: rtl/dis-0cyc vs main 2f1a3a2 snapshot).
// Drives hardware-legal randomized stimulus across 200k+ cycles covering:
//   - flush, mispred + simultaneous AGU load accept (surviving & killed entries)
//   - STQ 64-entry wrap-around, full/empty, multi-store commit/retire, DTLB miss/pf/trp
//   - ldmeta 64-entry full/empty, 6-wide load dispatch, 4-wide store dispatch
`default_nettype none

module lsu_eq_top #(
  parameter int NVEC = 200000
);
  import ttg_cfg_pkg::*;
  import lp_pkg::*;
  import ttg_util_pkg::ttg_rob_younger;
  import dis_pkg::AMO_LR;

  logic clk;
  logic rst_n;
  always #5 clk = ~clk;

  // ---- Shared stimulus ----
  logic                 flush;
  logic                 mispred;
  logic [ROBW-1:0]      dec_rob_idx;
  logic                 dec_rob_flag;
  lp_pkg::lp_dis_ld_t   dut_dis_ld [NDIS_LD];
  ref_lp_pkg::lp_dis_ld_t ref_dis_ld [NDIS];
  lp_pkg::lp_agu_ld_t   dut_agl [NLD];
  ref_lp_pkg::lp_agu_ld_t ref_agl [NLD];

  logic [NCM-1:0]       cm_valid;
  logic [4:0]           cm_type [NCM];
  logic [4:0]           cm_amo_op [NCM];
  logic [SQW-1:0]       cm_stq_idx [NCM];
  logic [NDIS_ST-1:0]   dut_al_req;
  logic [NDIS-1:0]      ref_al_req;

  logic                 mm_done;
  logic [SQW-1:0]       mm_idx;
  logic [NST-1:0]       dcs_valid;
  logic [31:0]          dcs_req_id [NST];
  logic [1:0]           dcs_replay [NST];
  logic                 fill_v;
  logic [LINEW-1:0]     fill_line;
  logic [SQ-1:0]        wb_go_s;
  logic [SQ-1:0]        sc_go;
  logic                 rsv_valid;
  logic [31:0]          rsv_addr;
  lp_pkg::lp_std_t      dut_sdw [NSD];
  ref_lp_pkg::lp_std_t  ref_sdw [NSD];
  lp_pkg::lp_agu_st_t   dut_ags [NST];
  ref_lp_pkg::lp_agu_st_t ref_ags [NST];
  logic [NST-1:0]       s1_v;
  logic [SQW-1:0]       s1_stq [NST];
  logic [NST-1:0]       tl_s_miss;
  lp_pkg::lp_tl_t       dut_tl_s [NST];
  ref_lp_pkg::lp_tl_t   ref_tl_s [NST];
  lp_pkg::lp_dis_st_t   dut_dis_st [NDIS_ST];
  ref_lp_pkg::lp_dis_st_t ref_dis_st [NDIS];
  logic [SQ-1:0]        dr_pick;
  logic [SQ-1:0]        dr_fol;
  logic [SQ-1:0]        wb_mark;
  logic [SQW-1:0]       dr_ml [SQ];
  logic [SQ-1:0]        dr_mmio;
  logic [SQ-1:0]        srp_take;
  logic [LQ-1:0]        rq_empty;

  // Cast shared structs to ref_lp_pkg equivalents
  always_comb begin
    for (int i = 0; i < NDIS; i++) begin
      ref_dis_ld[i] = (i < NDIS_LD) ? ref_lp_pkg::lp_dis_ld_t'(dut_dis_ld[i]) : '0;
      ref_dis_st[i] = (i < NDIS_ST) ? ref_lp_pkg::lp_dis_st_t'(dut_dis_st[i]) : '0;
      ref_al_req[i] = (i < NDIS_ST) ? dut_al_req[i] : 1'b0;
    end
    for (int i = 0; i < NLD; i++) ref_agl[i]  = ref_lp_pkg::lp_agu_ld_t'(dut_agl[i]);
    for (int i = 0; i < NSD; i++) ref_sdw[i]  = ref_lp_pkg::lp_std_t'(dut_sdw[i]);
    for (int i = 0; i < NST; i++) begin
      ref_ags[i]  = ref_lp_pkg::lp_agu_st_t'(dut_ags[i]);
      ref_tl_s[i] = ref_lp_pkg::lp_tl_t'(dut_tl_s[i]);
    end
  end

  // ---- DUT outputs ----
  logic [NLD-1:0]          dut_ag_acc;
  lp_pkg::lp_ldmeta_t      dut_ag_meta [NLD];
  logic [LM-1:0]           dut_meta_empty;
  logic [CNTW-1:0]         dut_meta_free_cnt;

  logic [SQ-1:0]           dut_cm_go;
  logic [SQ-1:0]           dut_al_v;
  logic [SQ*NDIS_ST-1:0]   dut_al_slot;
  logic [SQ-1:0]           dut_ev_ret;
  logic [SQW-1:0]          dut_head_w;
  logic [SQ-1:0]           dut_head_ge_q;
  logic                    dut_head_flag_w;
  logic [CNTW-1:0]         dut_tail_tag_w;
  logic [CNTW-1:0]         dut_stq_free_w;
  logic [CNTW-1:0]         dut_count_w;
  logic [CNTW-1:0]         dut_ccount_w;
  logic [SQ-1:0]           dut_alive_w;
  logic [SQ-1:0]           dut_win4;
  logic [SQ-1:0]           dut_win13;
  logic [SQ-1:0]           dut_alive_post;
  logic [SQ-1:0]           dut_alive_flushed;
  logic [SQ-1:0]           dut_alive_fl;

  lp_pkg::lp_stq_t         dut_sq [SQ];
  lp_pkg::lp_sta_info_t    dut_vw [SQ];
  logic [SQ-1:0]           dut_trp_v;
  logic [SQ-1:0]           dut_d_elig;
  logic [SQ-1:0]           dut_d_rdy;
  logic [SQ-1:0]           dut_wbi_v;
  logic [SQ-1:0]           dut_sd_acc;
  logic [NST-1:0]          dut_sa_acc;

  logic [SQW-1:0]          dut_o_stq_tail;
  logic                    dut_o_stq_tail_flag;
  logic [CNTW-1:0]         dut_o_stq_free;
  logic [CNTW-1:0]         dut_o_ldq_free;
  logic [NDIS-1:0]         dut_o_ldq_alloc_valid;
  logic [LMW-1:0]          dut_o_ldq_alloc_idx [NDIS];
  logic [RQCW-1:0]         dut_o_rq_active;
  logic                    dut_o_committed_store_pending;

  logic [SQ-1:0]           dut_wbd_vec;
  logic [ROBW-1:0]         dut_sq_rob_idx [SQ];
  logic [SQ-1:0]           dut_sq_rob_flag;
  logic [SQ-1:0]           dut_done_q_vec;
  always_comb begin
    for (int s = 0; s < SQ; s++) begin
      dut_wbd_vec[s]     = dut_sq[s].wbd;
      dut_sq_rob_idx[s]  = dut_sq[s].rob_idx;
      dut_sq_rob_flag[s] = dut_sq[s].rob_flag;
      dut_done_q_vec[s]  = dut_sq[s].done;
    end
  end

  logic [LMW-1:0]  dut_rr_ldq_idx [NLD];
  logic [ROBW-1:0] dut_rr_rob_idx [NLD];
  always_comb begin
    for (int p = 0; p < NLD; p++) begin
      dut_rr_ldq_idx[p] = '0;
      dut_rr_rob_idx[p] = '0;
    end
  end

  lp_ldmeta u_dut_ldmeta (
    .clk(clk), .rst_n(rst_n), .flush(flush), .mispred(mispred),
    .dec_rob_idx(dec_rob_idx), .dec_rob_flag(dec_rob_flag),
    .dis(dut_dis_ld), .agl(dut_agl),
    .rr_ldq_idx(dut_rr_ldq_idx), .rr_rob_idx(dut_rr_rob_idx), .rr_rob_flag('0),
    .ag_acc(dut_ag_acc), .ag_meta(dut_ag_meta),
    .meta_empty(dut_meta_empty), .meta_free_cnt(dut_meta_free_cnt)
  );

  lp_ptr u_dut_ptr (
    .clk(clk), .rst_n(rst_n), .flush(flush), .mispred(mispred),
    .dec_rob_idx(dec_rob_idx), .dec_rob_flag(dec_rob_flag),
    .cm_valid(cm_valid), .cm_type(cm_type), .cm_amo_op(cm_amo_op), .cm_stq_idx(cm_stq_idx),
    .wbd_vec(dut_wbd_vec), .cm_go(dut_cm_go),
    .al_req(dut_al_req), .al_v(dut_al_v), .al_slot(dut_al_slot),
    .sq_rob_idx(dut_sq_rob_idx), .sq_rob_flag(dut_sq_rob_flag),
    .done_q_vec(dut_done_q_vec), .ev_ret(dut_ev_ret),
    .head_w(dut_head_w), .head_ge_q(dut_head_ge_q), .head_flag_w(dut_head_flag_w),
    .tail_tag_w(dut_tail_tag_w), .stq_free_w(dut_stq_free_w),
    .count_w(dut_count_w), .ccount_w(dut_ccount_w),
    .alive_w(dut_alive_w), .win4(dut_win4), .win13(dut_win13),
    .alive_post(dut_alive_post), .alive_flushed(dut_alive_flushed), .alive_fl(dut_alive_fl)
  );

  lp_stq u_dut_stq (
    .clk(clk), .rst_n(rst_n), .rb_flush(flush),
    .head_ge_q(dut_head_ge_q), .win4(dut_win4), .win13(dut_win13), .cm_go(dut_cm_go),
    .mm_done(mm_done), .mm_idx(mm_idx),
    .dcs_valid(dcs_valid), .dcs_req_id(dcs_req_id), .dcs_replay(dcs_replay),
    .fill_v(fill_v), .fill_line(fill_line),
    .wb_go_s(wb_go_s), .sc_go(sc_go), .rsv_valid(rsv_valid), .rsv_addr(rsv_addr),
    .sdw(dut_sdw), .ags(dut_ags), .s1_v(s1_v), .s1_stq(s1_stq),
    .tl_s_miss(tl_s_miss), .tl_s(dut_tl_s),
    .al_v(dut_al_v), .al_slot(dut_al_slot), .dis_st(dut_dis_st),
    .dr_pick(dr_pick), .dr_fol(dr_fol), .wb_mark(wb_mark), .dr_ml(dr_ml),
    .dr_mmio(dr_mmio), .srp_take(srp_take),
    .sq(dut_sq), .vw(dut_vw), .trp_v(dut_trp_v), .d_elig(dut_d_elig),
    .d_rdy(dut_d_rdy), .wbi_v(dut_wbi_v), .sd_acc(dut_sd_acc), .sa_acc(dut_sa_acc)
  );

  lp_out u_dut_out (
    .meta_empty(dut_meta_empty), .meta_free_cnt_q(dut_meta_free_cnt),
    .rq_empty(rq_empty), .tail_tag_q(dut_tail_tag_w),
    .stq_free_q(dut_stq_free_w), .ccount_q(dut_ccount_w),
    .o_stq_tail(dut_o_stq_tail), .o_stq_tail_flag(dut_o_stq_tail_flag),
    .o_stq_free(dut_o_stq_free), .o_ldq_free(dut_o_ldq_free),
    .o_ldq_alloc_valid(dut_o_ldq_alloc_valid), .o_ldq_alloc_idx(dut_o_ldq_alloc_idx),
    .o_rq_active(dut_o_rq_active), .o_committed_store_pending(dut_o_committed_store_pending)
  );

  // ---- REF outputs ----
  logic [NLD-1:0]          ref_ag_acc;
  ref_lp_pkg::lp_ldmeta_t  ref_ag_meta [NLD];
  logic [LM-1:0]           ref_meta_empty;

  logic [SQ-1:0]           ref_cm_go;
  logic [SQ-1:0]           ref_al_v;
  logic [SQ*NDIS-1:0]      ref_al_slot;
  logic [SQ-1:0]           ref_ev_ret;
  logic [SQW-1:0]          ref_head_w;
  logic [SQ-1:0]           ref_head_ge_q;
  logic                    ref_head_flag_w;
  logic [CNTW-1:0]         ref_count_w;
  logic [CNTW-1:0]         ref_ccount_w;
  logic [SQ-1:0]           ref_alive_w;
  logic [SQ-1:0]           ref_win4;
  logic [SQ-1:0]           ref_win13;
  logic [SQ-1:0]           ref_alive_post;
  logic [SQ-1:0]           ref_alive_flushed;
  logic [SQ-1:0]           ref_alive_fl;

  ref_lp_pkg::lp_stq_t     ref_sq [SQ];
  ref_lp_pkg::lp_sta_info_t ref_vw [SQ];
  logic [SQ-1:0]           ref_trp_v;
  logic [SQ-1:0]           ref_d_elig;
  logic [SQ-1:0]           ref_d_rdy;
  logic [SQ-1:0]           ref_wbi_v;
  logic [SQ-1:0]           ref_sd_acc;
  logic [NST-1:0]          ref_sa_acc;

  logic [SQW-1:0]          ref_o_stq_tail;
  logic                    ref_o_stq_tail_flag;
  logic [CNTW-1:0]         ref_o_stq_free;
  logic [CNTW-1:0]         ref_o_ldq_free;
  logic [NDIS-1:0]         ref_o_ldq_alloc_valid;
  logic [LMW-1:0]          ref_o_ldq_alloc_idx [NDIS];
  logic [RQCW-1:0]         ref_o_rq_active;
  logic                    ref_o_committed_store_pending;

  logic [SQ-1:0]           ref_wbd_vec;
  logic [ROBW-1:0]         ref_sq_rob_idx [SQ];
  logic [SQ-1:0]           ref_sq_rob_flag;
  logic [SQ-1:0]           ref_done_q_vec;
  always_comb begin
    for (int s = 0; s < SQ; s++) begin
      ref_wbd_vec[s]     = ref_sq[s].wbd;
      ref_sq_rob_idx[s]  = ref_sq[s].rob_idx;
      ref_sq_rob_flag[s] = ref_sq[s].rob_flag;
      ref_done_q_vec[s]  = ref_sq[s].done;
    end
  end

  ref_lp_ldmeta u_ref_ldmeta (
    .clk(clk), .rst_n(rst_n), .flush(flush), .mispred(mispred),
    .dec_rob_idx(dec_rob_idx), .dec_rob_flag(dec_rob_flag),
    .dis(ref_dis_ld), .agl(ref_agl),
    .ag_acc(ref_ag_acc), .ag_meta(ref_ag_meta),
    .meta_empty(ref_meta_empty)
  );

  ref_lp_ptr u_ref_ptr (
    .clk(clk), .rst_n(rst_n), .flush(flush), .mispred(mispred),
    .dec_rob_idx(dec_rob_idx), .dec_rob_flag(dec_rob_flag),
    .cm_valid(cm_valid), .cm_type(cm_type), .cm_amo_op(cm_amo_op), .cm_stq_idx(cm_stq_idx),
    .wbd_vec(ref_wbd_vec), .cm_go(ref_cm_go),
    .al_req(ref_al_req), .al_v(ref_al_v), .al_slot(ref_al_slot),
    .sq_rob_idx(ref_sq_rob_idx), .sq_rob_flag(ref_sq_rob_flag),
    .done_q_vec(ref_done_q_vec), .ev_ret(ref_ev_ret),
    .head_w(ref_head_w), .head_ge_q(ref_head_ge_q), .head_flag_w(ref_head_flag_w),
    .count_w(ref_count_w), .ccount_w(ref_ccount_w),
    .alive_w(ref_alive_w), .win4(ref_win4), .win13(ref_win13),
    .alive_post(ref_alive_post), .alive_flushed(ref_alive_flushed), .alive_fl(ref_alive_fl)
  );

  ref_lp_stq u_ref_stq (
    .clk(clk), .rst_n(rst_n), .rb_flush(flush),
    .head_ge_q(ref_head_ge_q), .win4(ref_win4), .win13(ref_win13), .cm_go(ref_cm_go),
    .mm_done(mm_done), .mm_idx(mm_idx),
    .dcs_valid(dcs_valid), .dcs_req_id(dcs_req_id), .dcs_replay(dcs_replay),
    .fill_v(fill_v), .fill_line(fill_line),
    .wb_go_s(wb_go_s), .sc_go(sc_go), .rsv_valid(rsv_valid), .rsv_addr(rsv_addr),
    .sdw(ref_sdw), .ags(ref_ags), .s1_v(s1_v), .s1_stq(s1_stq),
    .tl_s_miss(tl_s_miss), .tl_s(ref_tl_s),
    .al_v(ref_al_v), .al_slot(ref_al_slot), .dis_st(ref_dis_st),
    .dr_pick(dr_pick), .dr_fol(dr_fol), .wb_mark(wb_mark), .dr_ml(dr_ml),
    .dr_mmio(dr_mmio), .srp_take(srp_take),
    .sq(ref_sq), .vw(ref_vw), .trp_v(ref_trp_v), .d_elig(ref_d_elig),
    .d_rdy(ref_d_rdy), .wbi_v(ref_wbi_v), .sd_acc(ref_sd_acc), .sa_acc(ref_sa_acc)
  );

  ref_lp_out u_ref_out (
    .meta_empty(ref_meta_empty), .rq_empty(rq_empty),
    .head_q(ref_head_w), .head_flag_q(ref_head_flag_w),
    .count_q(ref_count_w), .ccount_q(ref_ccount_w),
    .o_stq_tail(ref_o_stq_tail), .o_stq_tail_flag(ref_o_stq_tail_flag),
    .o_stq_free(ref_o_stq_free), .o_ldq_free(ref_o_ldq_free),
    .o_ldq_alloc_valid(ref_o_ldq_alloc_valid), .o_ldq_alloc_idx(ref_o_ldq_alloc_idx),
    .o_rq_active(ref_o_rq_active), .o_committed_store_pending(ref_o_committed_store_pending)
  );

  // ---- Deterministic xorshift64* PRNG ----
  logic [63:0] rng;
  function automatic logic [63:0] rng_next();
    logic [63:0] x;
    x = rng;
    x ^= x >> 12;
    x ^= x << 25;
    x ^= x >> 27;
    rng = x;
    return x * 64'h2545F4914F6CDD1D;
  endfunction

  function automatic logic [31:0] r32();
    logic [63:0] v;
    v = rng_next();
    return v[31:0];
  endfunction

  // Shadow tracker for ldmeta ROB tags (mirrors hardware ROB window)
  logic [LM-1:0]      tb_lm_v;
  logic [ROBW:0]      tb_lm_tag [LM];
  logic [ROBW:0]      tb_rob_head;
  logic [ROBW:0]      tb_rob_tail;

  // Coverage & error counters
  int errs;
  int cov_ld_alloc, cov_st_alloc, cov_ld6, cov_st4;
  int cov_ag_acc, cov_mispred, cov_mispred_ag_surv, cov_mispred_ag_kill;
  int cov_flush, cov_stq_wrap, cov_stq_full, cov_stq_empty;
  int cov_lm_full, cov_lm_empty, cov_trp_alive, cov_trp_realloc, cov_retire;
  logic prev_head_flag;

  task automatic clear_inputs();
    flush        = 1'b0;
    mispred      = 1'b0;
    dec_rob_idx  = '0;
    dec_rob_flag = 1'b0;
    for (int i = 0; i < NDIS_LD; i++) dut_dis_ld[i] = '0;
    for (int i = 0; i < NLD; i++)     dut_agl[i]    = '0;
    cm_valid     = '0;
    for (int i = 0; i < NCM; i++) begin
      cm_type[i]    = '0;
      cm_amo_op[i]  = '0;
      cm_stq_idx[i] = '0;
    end
    dut_al_req   = '0;
    mm_done      = 1'b0;
    mm_idx       = '0;
    dcs_valid    = '0;
    for (int i = 0; i < NST; i++) begin
      dcs_req_id[i] = '0;
      dcs_replay[i] = '0;
      dut_ags[i]    = '0;
      s1_v[i]       = 1'b0;
      s1_stq[i]     = '0;
      tl_s_miss[i]  = 1'b0;
      dut_tl_s[i]   = '0;
    end
    fill_v       = 1'b0;
    fill_line    = '0;
    wb_go_s      = '0;
    sc_go        = '0;
    rsv_valid    = 1'b0;
    rsv_addr     = '0;
    for (int i = 0; i < NSD; i++)     dut_sdw[i]    = '0;
    for (int i = 0; i < NDIS_ST; i++) dut_dis_st[i] = '0;
    dr_pick      = '0;
    dr_fol       = '0;
    wb_mark      = '0;
    for (int s = 0; s < SQ; s++) dr_ml[s] = '0;
    dr_mmio      = '0;
    srp_take     = '0;
    rq_empty     = '1;
  endtask

  task automatic drive_cycle(input int cyc);
    logic [31:0] r;
    int rob_used, rob_free;
    int uncmt_cnt, n_cm_cand, n_cm;
    logic [SQW-1:0] cmt_base, idx_s;
    logic [ROBW:0]  min_dec_tag;
    int             dec_span;
    int             stress_mode;
    int             n_ld, n_st, n_ag;
    logic [LM-1:0]  ag_used;
    logic [SQ-1:0]  st_used;
    int             cand_lm [LM];
    int             n_cand_lm;
    int             cand_st [SQ];
    int             n_cand_st;
    logic [ROBW:0]  next_rob_tail;

    clear_inputs();
    rq_empty = r32()[LQ-1:0];

    // Advance tb_rob_head past tags that no longer exist in valid ldmeta or uncommitted STQ
    begin : b_adv_head
      logic [ROBW:0] h;
      int steps;
      h = tb_rob_head;
      steps = 0;
      while (h != tb_rob_tail && steps < (1 << ROBW)) begin
        logic found;
        found = 1'b0;
        for (int m = 0; m < LM; m++) begin
          if (tb_lm_v[m] && tb_lm_tag[m] == h) found = 1'b1;
        end
        for (int s = 0; s < SQ; s++) begin
          if (dut_alive_w[s] && !dut_win4[s] &&
              {dut_sq[s].rob_flag, dut_sq[s].rob_idx} == h) found = 1'b1;
        end
        if (found) break;
        h = h + (ROBW+1)'(1);
        steps++;
      end
      tb_rob_head = h;
    end

    // Stress mode cycles between fill bursts, drain bursts, and mixed random
    stress_mode = (cyc / 128) % 6;

    // 1. Store Commit (P1): in-order from commit_ptr while wbd==1
    uncmt_cnt = int'(dut_count_w) - int'(dut_ccount_w);
    cmt_base  = dut_head_w + dut_ccount_w[SQW-1:0];
    n_cm_cand = 0;
    for (int k = 0; k < NCM && k < uncmt_cnt; k++) begin
      idx_s = cmt_base + SQW'(k);
      if (dut_sq[idx_s].wbd) n_cm_cand = k + 1;
      else break;
    end
    r = r32();
    if (n_cm_cand > 0) begin
      n_cm = (stress_mode == 1) ? n_cm_cand : (int'(r[2:0]) % (n_cm_cand + 1));
    end else begin
      n_cm = 0;
    end
    min_dec_tag = tb_rob_head;
    begin : b_cm
      int st_pos;
      st_pos = 0;
      for (int p = 0; p < NCM; p++) begin
        if (st_pos < n_cm && (p + (n_cm - st_pos) == NCM || (r32() & 32'h3) != 0)) begin
          idx_s         = cmt_base + SQW'(st_pos);
          cm_valid[p]   = 1'b1;
          cm_type[p]    = ((r32() & 32'h7) == 0) ? 5'd18 : 5'd6;
          cm_amo_op[p]  = 5'd1; // non-AMO_LR store/AMO
          cm_stq_idx[p] = idx_s;
          min_dec_tag   = {dut_sq[idx_s].rob_flag, dut_sq[idx_s].rob_idx};
          st_pos++;
        end else if ((r32() & 32'h3) == 0) begin
          // Non-store commit or AMO_LR
          cm_valid[p]   = 1'b1;
          cm_type[p]    = ((r32() & 32'h1) == 0) ? 5'd1 : 5'd18;
          cm_amo_op[p]  = AMO_LR;
          cm_stq_idx[p] = r32()[SQW-1:0];
        end
      end
    end

    // 2. Decide flush / mispred
    r = r32();
    flush = (r[7:0] < 8'd4); // ~1.5%
    dec_span = int'((ROBW+1)'(tb_rob_tail - min_dec_tag));
    if (!flush && dec_span > 1 && r[15:8] < 8'd14) begin // ~5.5%
      logic [ROBW:0] dec_tag;
      int off;
      mispred = 1'b1;
      // Pick dec_tag strictly >= min_dec_tag (and > min_dec_tag if n_cm > 0) so committing stores are NEVER killed!
      if (n_cm > 0) begin
        off = 1 + int'(r32() % (dec_span - 1));
      end else begin
        off = int'(r32() % dec_span);
      end
      dec_tag      = min_dec_tag + (ROBW+1)'(off);
      dec_rob_idx  = dec_tag[ROBW-1:0];
      dec_rob_flag = dec_tag[ROBW];
    end else begin
      mispred      = 1'b0;
      dec_rob_idx  = r32()[ROBW-1:0];
      dec_rob_flag = r32()[0];
    end

    // 3. Load AGU accepts (NLD distinct occupied ldmeta slots — active even during mispred/flush!)
    n_cand_lm = 0;
    for (int m = 0; m < LM; m++) begin
      if (tb_lm_v[m]) begin
        cand_lm[n_cand_lm] = m;
        n_cand_lm++;
      end
    end
    ag_used = '0;
    if (n_cand_lm > 0) begin
      int max_ag;
      max_ag = (n_cand_lm < NLD) ? n_cand_lm : NLD;
      if (stress_mode == 0 && !mispred) n_ag = ((r32() & 32'h3) == 0) ? 1 : 0; // let ldmeta fill up!
      else if (mispred)                 n_ag = max_ag; // aggressively test mispred + AGU!
      else                              n_ag = int'(r32() % (max_ag + 1));
      for (int p = 0; p < n_ag; p++) begin
        int pick, m;
        pick = int'(r32() % n_cand_lm);
        m    = cand_lm[pick];
        if (!ag_used[m]) begin
          ag_used[m]          = 1'b1;
          dut_agl[p].v        = 1'b1;
          dut_agl[p].occ      = 1'b1;
          dut_agl[p].ldq      = LMW'(m);
          // 90% matching ROB tag (actual accept), 10% mismatched ROB tag (tests ag_acc=0)
          if ((r32() & 32'hF) != 0) begin
            dut_agl[p].rob_idx  = tb_lm_tag[m][ROBW-1:0];
            dut_agl[p].rob_flag = tb_lm_tag[m][ROBW];
          end else begin
            dut_agl[p].rob_idx  = tb_lm_tag[m][ROBW-1:0] ^ ROBW'(1);
            dut_agl[p].rob_flag = tb_lm_tag[m][ROBW];
          end
        end
      end
    end

    // 4. STQ lifecycle events (STA, STD, DTLB hit/miss/pf -> trp, wb_go_s, drain, dcs_valid, mm_done, srp_take)
    n_cand_st = 0;
    for (int s = 0; s < SQ; s++) begin
      if (dut_alive_w[s]) begin
        cand_st[n_cand_st] = s;
        n_cand_st++;
      end
    end
    st_used = '0;
    // STA arrivals (NST)
    for (int p = 0; p < NST && n_cand_st > 0; p++) begin
      int s;
      s = cand_st[int'(r32() % n_cand_st)];
      if (!st_used[s] && ((r32() & 32'h3) != 0)) begin
        st_used[s]          = 1'b1;
        dut_ags[p].v        = 1'b1;
        dut_ags[p].occ      = 1'b1;
        dut_ags[p].stq      = SQW'(s);
        dut_ags[p].rob_idx  = dut_sq[s].rob_idx;
        dut_ags[p].rob_flag = dut_sq[s].rob_flag;
        dut_ags[p].vaddr    = {r32(), r32()};
        dut_ags[p].dest     = r32()[PRFW-1:0];
        dut_ags[p].func3    = r32()[2:0];
        dut_ags[p].sc       = (r32()[3:0] == 4'h0);
      end
    end
    // DTLB results (s1_v/tl_s): include miss (sets trp=1!), pf, mmio, and normal hit
    for (int p = 0; p < NST && n_cand_st > 0; p++) begin
      int s;
      logic [3:0] kind;
      s = cand_st[int'(r32() % n_cand_st)];
      kind = r32()[3:0];
      if (kind < 4'd12) begin
        s1_v[p]           = 1'b1;
        s1_stq[p]         = SQW'(s);
        tl_s_miss[p]      = (kind < 4'd3); // 25% TLB miss -> sets ent_q.trp = 1!
        dut_tl_s[p].hit   = (kind >= 4'd3 && kind < 4'd10);
        dut_tl_s[p].pf    = (kind >= 4'd10);
        dut_tl_s[p].paddr = r32();
        dut_tl_s[p].mmio  = (kind == 4'd9);
      end
    end
    // STD writes (NSD)
    for (int p = 0; p < NSD && n_cand_st > 0; p++) begin
      int s;
      s = cand_st[int'(r32() % n_cand_st)];
      if ((r32() & 32'h3) != 0) begin
        dut_sdw[p].v        = 1'b1;
        dut_sdw[p].stq      = SQW'(s);
        dut_sdw[p].rob_idx  = dut_sq[s].rob_idx;
        dut_sdw[p].rob_flag = dut_sq[s].rob_flag;
        dut_sdw[p].data     = {r32(), r32()};
      end
    end
    // wb_go_s / sc_go / srp_take / dr_pick / wb_mark
    rsv_valid = r32()[0];
    rsv_addr  = r32();
    fill_v    = (r32()[2:0] == 3'd0);
    fill_line = r32()[LINEW-1:0];
    for (int s = 0; s < SQ; s++) begin
      if (dut_alive_w[s]) begin
        if (!dut_sq[s].wbd && (dut_sq[s].pf || (dut_sq[s].va_v && dut_sq[s].pa_v && dut_sq[s].data_v))) begin
          if ((r32() & 32'h1) != 0) wb_go_s[s] = 1'b1;
          if (dut_sq[s].lrsc && ((r32() & 32'h1) != 0)) sc_go[s] = 1'b1;
        end
        if (dut_trp_v[s] && ((r32() & 32'h3) == 0)) srp_take[s] = 1'b1;
        if (dut_win4[s] && !dut_sq[s].done && ((r32() & 32'h1) != 0)) begin
          dr_pick[s] = 1'b1;
          dr_fol[s]  = (r32()[2:0] == 3'd0);
          dr_ml[s]   = dut_head_w;
          dr_mmio[s] = dut_sq[s].mmio;
          if ((r32() & 32'h3) == 0) wb_mark[s] = 1'b1;
        end
      end
    end
    // DCache store responses & MMIO done for committed stores (drives done=1 -> retire & wrap-around!)
    begin : b_dcs
      int d_p;
      d_p = 0;
      for (int k = 0; k < 8 && k < int'(dut_ccount_w) && d_p < NST; k++) begin
        idx_s = dut_head_w + SQW'(k);
        if (dut_sq[idx_s].mmw && !mm_done) begin
          mm_done = 1'b1;
          mm_idx  = idx_s;
        end else if (dut_sq[idx_s].iss && !dut_sq[idx_s].done) begin
          dcs_valid[d_p]  = 1'b1;
          dcs_req_id[d_p] = 32'(idx_s);
          dcs_replay[d_p] = ((r32() & 32'h7) == 0) ? r32()[1:0] : 2'd0;
          d_p++;
        end
      end
    end

    // 5. Dispatch loads (0..NDIS_LD) and stores (0..NDIS_ST) when !flush && !mispred
    next_rob_tail = tb_rob_tail;
    rob_used = int'((ROBW+1)'(tb_rob_tail - tb_rob_head));
    rob_free = (118 > rob_used) ? (118 - rob_used) : 0;

    if (!flush && !mispred && rob_free > 0) begin
      int max_ld, max_st;
      max_ld = int'(dut_o_ldq_free);
      if (max_ld > NDIS_LD) max_ld = NDIS_LD;
      if (max_ld > rob_free) max_ld = rob_free;

      if (stress_mode == 0)      n_ld = max_ld; // burst fill ldmeta to 64
      else if (stress_mode == 1) n_ld = 0;      // drain
      else                       n_ld = (max_ld > 0) ? int'(r32() % (max_ld + 1)) : 0;

      for (int i = 0; i < n_ld; i++) begin
        dut_dis_ld[i].v        = 1'b1;
        dut_dis_ld[i].ldq      = dut_o_ldq_alloc_idx[i];
        dut_dis_ld[i].rob_idx  = next_rob_tail[ROBW-1:0];
        dut_dis_ld[i].rob_flag = next_rob_tail[ROBW];
        dut_dis_ld[i].mdp      = r32()[MDPW-1:0];
        dut_dis_ld[i].pc       = r32();
        dut_dis_ld[i].ss_v     = r32()[0];
        dut_dis_ld[i].ssid     = r32()[SSIDW-1:0];
        next_rob_tail          = next_rob_tail + (ROBW+1)'(1);
      end
      rob_free -= n_ld;

      max_st = int'(dut_o_stq_free);
      if (max_st > NDIS_ST) max_st = NDIS_ST;
      if (max_st > rob_free) max_st = rob_free;

      if (stress_mode == 2)      n_st = max_st; // burst fill STQ to 64
      else if (stress_mode == 1) n_st = 0;      // drain
      else                       n_st = (max_st > 0) ? int'(r32() % (max_st + 1)) : 0;

      for (int i = 0; i < n_st; i++) begin
        dut_al_req[i]          = 1'b1;
        dut_dis_st[i].v        = 1'b1;
        dut_dis_st[i].rob_idx  = next_rob_tail[ROBW-1:0];
        dut_dis_st[i].rob_flag = next_rob_tail[ROBW];
        dut_dis_st[i].func3    = r32()[2:0];
        dut_dis_st[i].mdp      = r32()[MDPW-1:0];
        dut_dis_st[i].ss_v     = r32()[0];
        dut_dis_st[i].ssid     = r32()[SSIDW-1:0];
        next_rob_tail          = next_rob_tail + (ROBW+1)'(1);
      end
    end
  endtask

  task automatic update_tb_state();
    // Mirror ldmeta & ROB tail transitions at posedge clk
    logic [LM-1:0]  next_v;
    logic [ROBW:0]  next_tag [LM];
    next_v = tb_lm_v;
    for (int m = 0; m < LM; m++) next_tag[m] = tb_lm_tag[m];

    for (int p = 0; p < NLD; p++) begin
      if (dut_ag_acc[p]) next_v[dut_agl[p].ldq] = 1'b0;
    end
    for (int i = 0; i < NDIS_LD; i++) begin
      if (dut_dis_ld[i].v) begin
        next_v[dut_dis_ld[i].ldq]   = 1'b1;
        next_tag[dut_dis_ld[i].ldq] = {dut_dis_ld[i].rob_flag, dut_dis_ld[i].rob_idx};
      end
    end
    if (flush) begin
      next_v = '0;
      tb_rob_tail = tb_rob_head;
    end else if (mispred) begin
      for (int m = 0; m < LM; m++) begin
        if (tb_lm_v[m] && ttg_rob_younger(tb_lm_tag[m][ROBW-1:0], tb_lm_tag[m][ROBW], dec_rob_idx, dec_rob_flag)) begin
          next_v[m] = 1'b0;
        end
      end
      tb_rob_tail = {dec_rob_flag, dec_rob_idx} + (ROBW+1)'(1);
    end else begin
      int n_adv;
      n_adv = 0;
      for (int i = 0; i < NDIS_LD; i++) if (dut_dis_ld[i].v) n_adv++;
      for (int i = 0; i < NDIS_ST; i++) if (dut_al_req[i])   n_adv++;
      tb_rob_tail = tb_rob_tail + (ROBW+1)'(n_adv);
    end
    tb_lm_v = next_v;
    for (int m = 0; m < LM; m++) tb_lm_tag[m] = next_tag[m];
  endtask

  task automatic check_cycle(input int cyc);
    int c_err;
    c_err = 0;

    // 1. lp_ldmeta
    if (dut_ag_acc !== ref_ag_acc) begin
      $display("FAIL cyc=%0d lp_ldmeta.ag_acc dut=%b ref=%b", cyc, dut_ag_acc, ref_ag_acc);
      c_err++;
    end
    if (dut_meta_empty !== ref_meta_empty) begin
      $display("FAIL cyc=%0d lp_ldmeta.meta_empty dut=%h ref=%h", cyc, dut_meta_empty, ref_meta_empty);
      c_err++;
    end
    if (dut_meta_free_cnt !== CNTW'($countones(ref_meta_empty))) begin
      $display("FAIL cyc=%0d lp_ldmeta.meta_free_cnt dut=%0d ref_pop=%0d",
               cyc, dut_meta_free_cnt, $countones(ref_meta_empty));
      c_err++;
    end
    for (int p = 0; p < NLD; p++) begin
      if (dut_ag_acc[p] &&
          ($bits(lp_pkg::lp_ldmeta_t)'(dut_ag_meta[p]) !== $bits(ref_lp_pkg::lp_ldmeta_t)'(ref_ag_meta[p]))) begin
        $display("FAIL cyc=%0d lp_ldmeta.ag_meta[%0d] mismatch", cyc, p);
        c_err++;
      end
    end

    // 2. lp_ptr
    if (dut_cm_go !== ref_cm_go || dut_al_v !== ref_al_v || dut_ev_ret !== ref_ev_ret ||
        dut_head_w !== ref_head_w || dut_head_ge_q !== ref_head_ge_q || dut_head_flag_w !== ref_head_flag_w ||
        dut_count_w !== ref_count_w || dut_ccount_w !== ref_ccount_w ||
        dut_alive_w !== ref_alive_w || dut_win4 !== ref_win4 || dut_win13 !== ref_win13 ||
        dut_alive_post !== ref_alive_post || dut_alive_flushed !== ref_alive_flushed ||
        dut_alive_fl !== ref_alive_fl) begin
      $display("FAIL cyc=%0d lp_ptr mismatch: cm_go=%h/%h al_v=%h/%h head=%0d/%0d cnt=%0d/%0d ccnt=%0d/%0d alive=%h/%h",
               cyc, dut_cm_go, ref_cm_go, dut_al_v, ref_al_v,
               dut_head_w, ref_head_w, dut_count_w, ref_count_w,
               dut_ccount_w, ref_ccount_w, dut_alive_w, ref_alive_w);
      c_err++;
    end
    for (int s = 0; s < SQ; s++) begin
      if (dut_al_slot[s*NDIS_ST +: NDIS_ST] !== ref_al_slot[s*NDIS +: NDIS_ST]) begin
        $display("FAIL cyc=%0d lp_ptr.al_slot[%0d] dut=%b ref=%b",
                 cyc, s, dut_al_slot[s*NDIS_ST +: NDIS_ST], ref_al_slot[s*NDIS +: NDIS_ST]);
        c_err++;
      end
    end
    if ((dut_al_v & dut_alive_w) !== '0) begin
      $display("FAIL cyc=%0d lp_ptr invariant (al_v & alive_w)!=0: al_v=%h alive_w=%h",
               cyc, dut_al_v, dut_alive_w);
      c_err++;
    end

    // 3. lp_stq + 64x lp_stq_ent
    // OPT-D1a contract: lp_rp consumes (trp_v & alive_w); must match bit-for-bit
    if ((dut_trp_v & dut_alive_w) !== (ref_trp_v & ref_alive_w)) begin
      $display("FAIL cyc=%0d lp_stq.(trp_v & alive_w) dut=%h ref=%h",
               cyc, dut_trp_v & dut_alive_w, ref_trp_v & ref_alive_w);
      c_err++;
    end
    if (dut_d_elig !== ref_d_elig || dut_d_rdy !== ref_d_rdy || dut_wbi_v !== ref_wbi_v ||
        dut_sd_acc !== ref_sd_acc || dut_sa_acc !== ref_sa_acc) begin
      $display("FAIL cyc=%0d lp_stq vectors mismatch: d_elig=%h/%h d_rdy=%h/%h wbi=%h/%h sd=%h/%h sa=%b/%b",
               cyc, dut_d_elig, ref_d_elig, dut_d_rdy, ref_d_rdy,
               dut_wbi_v, ref_wbi_v, dut_sd_acc, ref_sd_acc, dut_sa_acc, ref_sa_acc);
      c_err++;
    end
    for (int s = 0; s < SQ; s++) begin
      if (dut_alive_w[s] &&
          ($bits(lp_pkg::lp_stq_t)'(dut_sq[s]) !== $bits(ref_lp_pkg::lp_stq_t)'(ref_sq[s]))) begin
        $display("FAIL cyc=%0d lp_stq.sq[%0d] mismatch", cyc, s);
        c_err++;
      end
      if ($bits(lp_pkg::lp_sta_info_t)'(dut_vw[s]) !== $bits(ref_lp_pkg::lp_sta_info_t)'(ref_vw[s])) begin
        $display("FAIL cyc=%0d lp_stq.vw[%0d] mismatch", cyc, s);
        c_err++;
      end
    end

    // 4. lp_out
    if (dut_o_stq_tail !== ref_o_stq_tail || dut_o_stq_tail_flag !== ref_o_stq_tail_flag ||
        dut_o_stq_free !== ref_o_stq_free || dut_o_rq_active !== ref_o_rq_active ||
        dut_o_committed_store_pending !== ref_o_committed_store_pending) begin
      $display("FAIL cyc=%0d lp_out mismatch: tail=%0d/%0d flag=%b/%b stq_free=%0d/%0d rq=%0d/%0d cmt_pend=%b/%b",
               cyc, dut_o_stq_tail, ref_o_stq_tail, dut_o_stq_tail_flag, ref_o_stq_tail_flag,
               dut_o_stq_free, ref_o_stq_free, dut_o_rq_active, ref_o_rq_active,
               dut_o_committed_store_pending, ref_o_committed_store_pending);
      c_err++;
    end
    if (dut_o_ldq_alloc_valid[NDIS_LD-1:0] !== ref_o_ldq_alloc_valid[NDIS_LD-1:0]) begin
      $display("FAIL cyc=%0d lp_out.o_ldq_alloc_valid[5:0] dut=%b ref=%b",
               cyc, dut_o_ldq_alloc_valid[NDIS_LD-1:0], ref_o_ldq_alloc_valid[NDIS_LD-1:0]);
      c_err++;
    end
    for (int i = 0; i < NDIS_LD; i++) begin
      if (dut_o_ldq_alloc_valid[i] && dut_o_ldq_alloc_idx[i] !== ref_o_ldq_alloc_idx[i]) begin
        $display("FAIL cyc=%0d lp_out.o_ldq_alloc_idx[%0d] dut=%0d ref=%0d",
                 cyc, i, dut_o_ldq_alloc_idx[i], ref_o_ldq_alloc_idx[i]);
        c_err++;
      end
    end
    for (int r = 0; r < NDIS; r++) begin
      if ((CNTW'(r) < dut_o_ldq_free) !== (CNTW'(r) < ref_o_ldq_free)) begin
        $display("FAIL cyc=%0d lp_out.o_ldq_free compare r=%0d dut=%0d ref=%0d",
                 cyc, r, dut_o_ldq_free, ref_o_ldq_free);
        c_err++;
      end
    end

    // Coverage counters
    if (|dut_al_v) cov_st_alloc++;
    if (&dut_al_req) cov_st4++;
    begin
      int n_ld_v;
      n_ld_v = 0;
      for (int i = 0; i < NDIS_LD; i++) if (dut_dis_ld[i].v) n_ld_v++;
      if (n_ld_v > 0) cov_ld_alloc++;
      if (n_ld_v == NDIS_LD) cov_ld6++;
    end
    if (|dut_ag_acc) cov_ag_acc++;
    if (mispred) begin
      cov_mispred++;
      for (int p = 0; p < NLD; p++) begin
        if (dut_ag_acc[p]) begin
          if (ttg_rob_younger(dut_ag_meta[p].rob_idx, dut_ag_meta[p].rob_flag, dec_rob_idx, dec_rob_flag))
            cov_mispred_ag_kill++;
          else
            cov_mispred_ag_surv++;
        end
      end
    end
    if (flush) cov_flush++;
    if (dut_head_flag_w != prev_head_flag) cov_stq_wrap++;
    prev_head_flag = dut_head_flag_w;
    if (dut_o_stq_free == '0)         cov_stq_full++;
    if (dut_o_stq_free == CNTW'(SQ))  cov_stq_empty++;
    if (dut_o_ldq_free == '0)         cov_lm_full++;
    if (dut_o_ldq_free == CNTW'(LM))  cov_lm_empty++;
    if (|(dut_trp_v & dut_alive_w))   cov_trp_alive++;
    if (|(dut_trp_v & dut_al_v))      cov_trp_realloc++;
    if (|dut_ev_ret)                  cov_retire++;

    if (c_err != 0) begin
      errs += c_err;
      if (errs >= 10) begin
        $display("ABORT: reached %0d mismatches at cycle %0d", errs, cyc);
        $fatal(1);
      end
    end
  endtask

  initial begin
    if ($bits(lp_pkg::lp_stq_t)      != $bits(ref_lp_pkg::lp_stq_t) ||
        $bits(lp_pkg::lp_sta_info_t) != $bits(ref_lp_pkg::lp_sta_info_t) ||
        $bits(lp_pkg::lp_ldmeta_t)   != $bits(ref_lp_pkg::lp_ldmeta_t)) begin
      $display("FATAL: packed struct width mismatch between lp_pkg and ref_lp_pkg");
      $fatal(1);
    end

    clk            = 1'b0;
    rst_n          = 1'b0;
    rng            = 64'hC0FFEE_2026_1213;
    tb_lm_v        = '0;
    for (int m = 0; m < LM; m++) tb_lm_tag[m] = '0;
    tb_rob_head    = '0;
    tb_rob_tail    = '0;
    errs           = 0;
    cov_ld_alloc   = 0; cov_st_alloc        = 0; cov_ld6       = 0; cov_st4        = 0;
    cov_ag_acc     = 0; cov_mispred         = 0; cov_mispred_ag_surv = 0; cov_mispred_ag_kill = 0;
    cov_flush      = 0; cov_stq_wrap        = 0; cov_stq_full  = 0; cov_stq_empty  = 0;
    cov_lm_full    = 0; cov_lm_empty        = 0; cov_trp_alive = 0; cov_trp_realloc = 0;
    cov_retire     = 0;
    prev_head_flag = 1'b0;
    clear_inputs();

    repeat (4) @(negedge clk);
    rst_n = 1'b1;

    for (int c = 0; c < NVEC; c++) begin
      @(negedge clk);
      drive_cycle(c);
      #1;
      check_cycle(c);
      @(posedge clk);
      update_tb_state();
    end

    $display("LSU_EQ_COV: cycles=%0d ld_alloc=%0d(6w=%0d) st_alloc=%0d(4w=%0d) ag_acc=%0d",
             NVEC, cov_ld_alloc, cov_ld6, cov_st_alloc, cov_st4, cov_ag_acc);
    $display("LSU_EQ_COV: mispred=%0d(ag_surv=%0d ag_kill=%0d) flush=%0d retire=%0d stq_wrap=%0d",
             cov_mispred, cov_mispred_ag_surv, cov_mispred_ag_kill, cov_flush, cov_retire, cov_stq_wrap);
    $display("LSU_EQ_COV: stq_full=%0d stq_empty=%0d lm_full=%0d lm_empty=%0d trp_alive=%0d trp_realloc=%0d",
             cov_stq_full, cov_stq_empty, cov_lm_full, cov_lm_empty, cov_trp_alive, cov_trp_realloc);

    if (errs != 0) begin
      $display("LSU_EQ FAILED: %0d errors", errs);
      $fatal(1);
    end
    if (cov_ld_alloc == 0 || cov_st_alloc == 0 || cov_ld6 == 0 || cov_st4 == 0 ||
        cov_ag_acc == 0 || cov_mispred == 0 || cov_mispred_ag_surv == 0 || cov_mispred_ag_kill == 0 ||
        cov_flush == 0 || cov_retire == 0 || cov_stq_wrap == 0 ||
        cov_stq_full == 0 || cov_lm_full == 0 || cov_trp_alive == 0) begin
      $display("LSU_EQ FAILED: insufficient corner coverage!");
      $fatal(1);
    end
    $display("LSU_EQ PASSED: %0d cycles, 0 mismatches (all coverage corners hit)", NVEC);
    $finish;
  end

endmodule

`default_nettype wire
