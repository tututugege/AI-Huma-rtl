// Ref: back-end/Lsu/RealLsuPipe.cpp  RealLsu (ReplayQueue[24]: event decode and AGU slot allocation)
`default_nettype none

// ReplayQueue array of the staged LSU (LQ = 24): one lp_ldq_ent per entry; allocates free RQ slots at L1 AGU
// arrival via 24->NLD lp_pickn on registered empty_w, decodes L2/DCache/DTLB/launch/wake events per entry, and
// produces MMIO load pick and MSHR-FULL wake limits.
module lp_ldq
  import ttg_cfg_pkg::*;
  import lp_pkg::*;
  import memcpu_pkg::REPLAY_HIT;
(
  input  logic                clk,
  input  logic                rst_n,
  input  logic                flush,
  input  logic                mispred,
  input  logic [ROBW-1:0]     dec_rob_idx,
  input  logic                dec_rob_flag,
  // P2 MMIO response
  input  logic                mm_go,
  input  logic [LQW-1:0]      mm_idx,
  input  logic [XLEN_BITS-1:0] mm_data,
  // P3 L2a/L2b decisions, DCache load responses
  input  lp_pl12_t            pl12 [NLD],
  input  lp_l2dec_t           l2a_dec [NLD],
  input  lp_pl2b_t            pl2b [NLD],
  input  lp_l2dec_t           l2b_dec [NLD],
  input  logic [NLD-1:0]      dcl_valid,
  input  logic [31:0]         dcl_req_id [NLD],
  input  logic [XLEN_BITS-1:0] dcl_data [NLD],
  input  logic [1:0]          dcl_replay [NLD],
  input  logic [NLD-1:0]      rs_busy,
  // P5 write-back
  input  logic [LQ-1:0]       wb_go,
  // L2a CAM sidecar / MDP updates
  input  logic [NLD-1:0]      cam_en,
  input  logic [NLD-1:0]      cam_unk,
  input  logic [NLD-1:0]      cam_mdp_blk,
  input  logic [RAWQW-1:0]    l2a_rawq_slot [NLD],
  output logic [LQ-1:0]       fb_new_v,
  output logic [LQ-1:0]       fb_new_hit,
  // P6 / P8 / P12 L1 (AGU acceptance + metadata from lp_ldmeta)
  input  lp_agu_ld_t          agl [NLD],
  input  logic [NLD-1:0]      ag_acc,
  input  lp_ldmeta_t          ag_meta [NLD],
  output logic [LQW-1:0]      ag_rq [NLD],
  input  lp_l1in_t            l1 [NLD],
  input  lp_tl_t              tl_l [NLD],
  input  logic [NLD-1:0]      l1_launch_pre,
  input  logic [NLD-1:0]      l1_tlb_ok,
  // P9 MMIO issue
  input  logic                rb_hi_valid,
  input  logic [ROBW-1:0]     rb_hi_rob_idx,
  input  logic                rb_head_valid,
  input  logic [ROBW-1:0]     rb_head_rob_idx,
  input  logic [SQW:0]        stq_head_tag,
  input  logic                unc_busy,
  // P13 wake-up
  input  logic [SQW:0]        head_tag,
  input  logic [SQ-1:0]       ev_sta,
  input  logic [SQ-1:0]       ev_data,
  input  logic [SQ-1:0]       ev_ret,
  input  logic [SQ-1:0]       ev_sc,
  input  logic [SQ-1:0]       stq_va_v,
  input  logic [SQ-1:0]       stq_data_v,
  input  logic [SQ-1:0]       stq_sc_ok,
  input  logic [SQ-1:0]       alive_post,
  input  lp_sta_info_t        sta_info [NST],
  input  lp_std_t             sdw [NSD],
  input  logic                fill_v,
  input  logic [LINEW-1:0]    fill_line,
  input  logic [NWCB-1:0]     wcb_valid_q,
  input  logic [NWCB-1:0]     wcb_drain_hit_mask,
  // P14
  input  logic [LQ-1:0]       rp_pick,
  // views
  output lp_ldq_t             q_o [LQ],
  output logic [LQ-1:0]       empty_w,
  output logic [XLEN_BITS-1:0] res_v [LQ],
  output logic [LQ-1:0]       pipe_st,
  output logic [LQ-1:0]       dcw_st,
  output logic [LQ-1:0]       wb3_st,
  output logic [LQ-1:0]       wbp_st,
  output logic [LQ-1:0]       kill_cur,
  output logic [LQ-1:0]       rdy9,
  output logic                mi_v,
  output logic [LQW-1:0]      mi_idx,
  output logic [31:0]         mi_addr,
  output logic [2:0]          mi_func3
);

  logic [LQ-1:0]  mmw_ok, mi_oh, full_cand, full_ok;
  logic [LQ-1:0]  full_oh [NLD];
  logic [LQ-1:0]  rq_free_oh [NLD], ag_rq_oh [NLD];
  logic [LQW-1:0] rq_free_ix [NLD];
  /* verilator lint_off UNUSEDSIGNAL */  // primitive outputs not needed here
  logic [LQW-1:0] full_ix [NLD];
  logic [NLD-1:0] full_pv, rq_free_v;
  /* verilator lint_on UNUSEDSIGNAL */

  // 24 -> NLD free ReplayQueue slots from registered empty_w (guaranteed available by IQ_MEM credit flow)
  lp_pickn #(.N(LQ), .K(NLD)) u_rq_free (.vec(empty_w), .onehot(rq_free_oh), .idx(rq_free_ix), .v(rq_free_v));

  always_comb begin
    logic [1:0] nl;
    nl = 2'd0;
    for (int p = 0; p < NLD; p++) begin
      ag_rq[p]    = rq_free_ix[nl];
      ag_rq_oh[p] = ag_acc[p] ? rq_free_oh[nl] : '0;
      if (ag_acc[p]) nl = nl + 2'd1;
    end
  end

`ifndef SYNTHESIS
  logic [2:0]          dbg_n_acc;
  logic [RQCW-1:0]     dbg_n_free;
  ttg_popcount #(.N(NLD), .CW(3))    u_dbg_acc  (.bits(ag_acc),  .count(dbg_n_acc));
  ttg_popcount #(.N(LQ),  .CW(RQCW)) u_dbg_free (.bits(empty_w), .count(dbg_n_free));
  assert property (@(posedge clk) disable iff (!rst_n) RQCW'(dbg_n_acc) <= dbg_n_free);
`endif

  ttg_first_set #(.N(LQ)) u_mi (.req(mmw_ok), .onehot(mi_oh), .any(mi_v));
  ttg_onehot_to_idx #(.N(LQ)) u_mix (.onehot(mi_oh), .idx(mi_idx));
  assign mi_addr  = q_o[mi_idx].paddr;
  assign mi_func3 = q_o[mi_idx].func3;

  // MSHR-FULL wake: the first LD entries (lowest index) of the full candidates
  lp_pickn #(.N(LQ), .K(NLD)) u_full (.vec(full_cand), .onehot(full_oh), .idx(full_ix), .v(full_pv));
  always_comb begin
    full_ok = '0;
    for (int m = 0; m < NLD; m++) full_ok = full_ok | full_oh[m];
  end

  for (genvar e = 0; e < LQ; e++) begin : g_e
    logic                 l2_v, l2_is_b, rs_v, rs_hit_e, rs_busy_e, ag_we_e;
    logic [EPW-1:0]       l2_ep, rs_ep;
    lp_l2dec_t            l2_dec_e;
    logic [1:0]           rs_rep_e;
    logic [XLEN_BITS-1:0] rs_raw_e;
    logic [NLD-1:0]       tl_tgt, l1_tgt;
    logic                 sp_we, sp_unk, sp_mdp_blk;
    logic [RAWQW-1:0]     sp_rawq_slot;
    lp_agu_ld_t           ag_s_e;
    lp_ldmeta_t           ag_m_e;

    always_comb begin
      l2_v         = 1'b0;
      l2_is_b      = 1'b0;
      l2_ep        = '0;
      l2_dec_e     = '0;
      rs_v         = 1'b0;
      rs_ep        = '0;
      rs_hit_e     = 1'b0;
      rs_busy_e    = 1'b0;
      rs_rep_e     = '0;
      rs_raw_e     = '0;
      sp_we        = 1'b0;
      sp_unk       = 1'b0;
      sp_mdp_blk   = 1'b0;
      sp_rawq_slot = '0;
      ag_we_e      = 1'b0;
      ag_s_e       = '0;
      ag_m_e       = '0;
      for (int p = 0; p < NLD; p++) begin
        tl_tgt[p] = l1[p].v && l1[p].need_tlb && (l1[p].ldq == LQW'(e));
        l1_tgt[p] = l1[p].v && (l1[p].ldq == LQW'(e));
        if (ag_rq_oh[p][e]) begin
          ag_we_e = 1'b1;
          ag_s_e  = agl[p];
          ag_m_e  = ag_meta[p];
        end
        if (pl12[p].v && (pl12[p].ldq == LQW'(e)) && (pl12[p].epoch == q_o[e].epoch)) begin
          l2_v     = 1'b1;
          l2_is_b  = 1'b0;
          l2_ep    = pl12[p].epoch;
          l2_dec_e = l2a_dec[p];
          if (cam_en[p]) begin
            sp_we        = 1'b1;
            sp_unk       = cam_unk[p];
            sp_mdp_blk   = cam_mdp_blk[p];
            sp_rawq_slot = l2a_rawq_slot[p];
          end
        end
        if (pl2b[p].v && (pl2b[p].ldq == LQW'(e)) && (pl2b[p].epoch == q_o[e].epoch)) begin
          l2_v     = 1'b1;
          l2_is_b  = 1'b1;
          l2_ep    = pl2b[p].epoch;
          l2_dec_e = l2b_dec[p];
        end
        // dcl_req_id carries {epoch[3:0], 6'(rq_idx)} using LMW = LDQ_IDX_WIDTH = 6
        if (dcl_valid[p] && !dcl_req_id[p][31] && (dcl_req_id[p][LMW-1:0] == LMW'(e)) &&
            (dcl_req_id[p][LMW +: EPW] == q_o[e].epoch)) begin
          rs_v      = 1'b1;
          rs_ep     = dcl_req_id[p][LMW +: EPW];
          rs_hit_e  = (dcl_replay[p] == REPLAY_HIT);
          rs_rep_e  = dcl_replay[p];
          rs_raw_e  = dcl_data[p];
          rs_busy_e = rs_busy[p];
        end
      end
    end

    lp_ldq_ent u_ent (
      .clk(clk), .rst_n(rst_n), .flush(flush), .mispred(mispred),
      .dec_rob_idx(dec_rob_idx), .dec_rob_flag(dec_rob_flag),
      .mm_go(mm_go && (mm_idx == LQW'(e))), .mm_data(mm_data),
      .l2_v(l2_v), .l2_is_b(l2_is_b), .l2_ep(l2_ep), .l2_dec(l2_dec_e),
      .rs_v(rs_v), .rs_ep(rs_ep), .rs_hit(rs_hit_e), .rs_rep(rs_rep_e), .rs_raw(rs_raw_e), .rs_busy(rs_busy_e),
      .wb_go(wb_go[e]), .pipe_st(pipe_st[e]),
      .dcw_st(dcw_st[e]), .wb3_st(wb3_st[e]), .wbp_st(wbp_st[e]),
      .res_v(res_v[e]),
      .sp_we(sp_we), .sp_unk(sp_unk), .sp_mdp_blk(sp_mdp_blk), .sp_rawq_slot(sp_rawq_slot),
      .fb_new_v(fb_new_v[e]), .fb_new_hit(fb_new_hit[e]),
      .ag_we(ag_we_e), .ag_s(ag_s_e), .ag_m(ag_m_e),
      .tl_tgt(tl_tgt), .tl(tl_l),
      .rb_hi_valid(rb_hi_valid), .rb_hi_rob_idx(rb_hi_rob_idx), .rb_head_valid(rb_head_valid),
      .rb_head_rob_idx(rb_head_rob_idx), .stq_head_tag(stq_head_tag), .unc_busy(unc_busy),
      .mmw_ok(mmw_ok[e]), .mi_pick(mi_oh[e]),
      .l1_tgt(l1_tgt), .l1_launch_pre(l1_launch_pre), .l1_tlb_ok(l1_tlb_ok), .kill_cur(kill_cur[e]),
      .head_tag(head_tag), .ev_sta(ev_sta), .ev_data(ev_data), .ev_ret(ev_ret), .ev_sc(ev_sc),
      .stq_va_v(stq_va_v), .stq_data_v(stq_data_v), .stq_sc_ok(stq_sc_ok),
      .alive_post(alive_post), .sta_info(sta_info), .sdw(sdw), .fill_v(fill_v), .fill_line(fill_line),
      .wcb_valid_q(wcb_valid_q), .wcb_drain_hit_mask(wcb_drain_hit_mask),
      .full_ok(full_ok[e]), .full_cand(full_cand[e]), .rdy9(rdy9[e]), .rp_pick(rp_pick[e]),
      .q_o(q_o[e]), .empty_w(empty_w[e])
    );
  end

endmodule

`default_nettype wire
