// Ref: back-end/Lsu/RealLsuPipe.cpp  RealLsu (ReplayQueue[24]: event decode and AGU slot allocation)
`default_nettype none

// ReplayQueue array of the staged LSU (LQ = 24): one lp_ldq_ent per entry; allocates free RQ slots at L1 AGU
// arrival via 24->NLD lp_pickn on registered empty_w, decodes L2/DCache/DTLB/launch/wake events per entry, and
// produces MMIO load pick and MSHR-FULL wake limits.
module lp_ldq
  import ttg_cfg_pkg::*;
  import lp_pkg::*;
  import memcpu_pkg::REPLAY_HIT;
#(
  parameter bit INT_WB_CAP2 = 1'b0,
  localparam int WBP_NCLS   = INT_WB_CAP2 ? (FPRF_WR_BANK_NUM + PRF_BANK_NUM + 1) : (FPRF_WR_BANK_NUM + 1)
) (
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
`ifdef VERILATOR
  input  logic [NLD-1:0][XLEN_BITS-1:0] l2b_fwd_data = '0,
  input  logic [NLD-1:0]                l2a_ma_wbp = '0,
`else
  input  logic [NLD-1:0][XLEN_BITS-1:0] l2b_fwd_data,
  input  logic [NLD-1:0]                l2a_ma_wbp,
`endif
  input  logic [NLD-1:0]      dcl_valid,
  input  logic [31:0]         dcl_req_id [NLD],
  input  logic [XLEN_BITS-1:0] dcl_data [NLD],
  input  logic [1:0]          dcl_replay [NLD],
  input  lp_c3_act_t          c3_act [LQ],
  input  logic [NLD-1:0]      dcl_wbf_valid,
  input  logic [31:0]         dcl_wbf_req_id [NLD],
  input  logic [XLEN_BITS-1:0] dcl_wbf_data [NLD],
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
  input  logic [NRET-1:0]     ret_pfx,
  input  logic [SQ-1:0]       ev_sc,
  input  logic [SQ-1:0]       stq_va_v,
  input  logic [SQ-1:0]       stq_data_v,
  input  logic [SQ-1:0]       stq_sc_ok,
  input  logic [SQ-1:0]       alive_post,
  input  lp_sta_info_t        sta_info [NSTA_EV],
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
  output logic [LQ-1:0]       rpw_st,
  output logic [LQ-1:0]       wb3_st,
  output logic [LQ-1:0]       wbp_st,
  output logic [WBP_NCLS-1:0][LQ-1:0] wbp_cls_o,
  output logic [LQ-1:0]       kill_cur,
  output logic [LQ-1:0]       rdy9,
  output logic                mi_v,
  output logic [LQW-1:0]      mi_idx,
  output logic [PA_BITS-1:0]  mi_addr,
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

  // W7-B2: 3x8 4-bit unary thermometer 24->4 picker on pure-FF empty_w (replaces 5-stage binary-adder ttg_pick_k +
  // 24-way onehot_to_idx; packed vectors only, 0 ALWCOMBORDER).
  if ((LQ == 24) && (NLD == 4)) begin : g_unary24x4
    function automatic logic [3:0] unary4(input logic [3:0] x);
      logic p01, p23, g01, g23;
      p01 = x[0] | x[1];
      p23 = x[2] | x[3];
      g01 = x[0] & x[1];
      g23 = x[2] & x[3];
      return {g01 & g23, (g01 & p23) | (g23 & p01), g01 | g23 | (p01 & p23), p01 | p23};
    endfunction

    function automatic logic [3:0] unary_add4(input logic [3:0] a, input logic [3:0] b);
      logic [3:0] c;
      c[0] = a[0] | b[0];
      c[1] = a[1] | b[1] | (a[0] & b[0]);
      c[2] = a[2] | b[2] | (a[1] & b[0]) | (a[0] & b[1]);
      c[3] = a[3] | b[3] | (a[2] & b[0]) | (a[1] & b[1]) | (a[0] & b[2]);
      return c;
    endfunction

    function automatic logic [3:0][3:0] nibble_oh4(input logic [3:0] n);
      logic [3:0][3:0] oh;
      logic            s01, c01, one02, two02;
      s01   = n[0] ^ n[1];
      c01   = n[0] & n[1];
      one02 = (n[0] & !n[1] & !n[2]) | (!n[0] & n[1] & !n[2]) | (!n[0] & !n[1] & n[2]);
      two02 = (n[0] & n[1] & !n[2]) | (n[0] & !n[1] & n[2]) | (!n[0] & n[1] & n[2]);
      oh = '0;
      oh[0][0] = n[0];
      oh[0][1] = n[1] & !n[0];
      oh[0][2] = n[2] & !n[1] & !n[0];
      oh[0][3] = n[3] & !n[2] & !n[1] & !n[0];
      oh[1][1] = n[1] & n[0];
      oh[1][2] = n[2] & s01;
      oh[1][3] = n[3] & one02;
      oh[2][2] = n[2] & c01;
      oh[2][3] = n[3] & two02;
      oh[3][3] = n[3] & n[2] & n[1] & n[0];
      return oh;
    endfunction

    logic [2:0][3:0]      gc, pre, pre_eq;
    logic [3:0]           inc1, inc2;
    logic [2:0][3:0][7:0] loc_oh;
    logic [2:0][3:0][2:0] loc_ix;

    always_comb begin
      for (int g = 0; g < 3; g++) begin
        logic [7:0]      x;
        logic [3:0]      lo, hi, u_lo, u_hi;
        logic [4:0]      lo_eq;
        logic [3:0][3:0] lo_oh, hi_oh;
        x     = empty_w[g * 8 +: 8];
        lo    = x[3:0];
        hi    = x[7:4];
        u_lo  = unary4(lo);
        u_hi  = unary4(hi);
        gc[g] = unary_add4(u_lo, u_hi);
        lo_oh = nibble_oh4(lo);
        hi_oh = nibble_oh4(hi);

        lo_eq[0] = !u_lo[0];
        lo_eq[1] =  u_lo[0] && !u_lo[1];
        lo_eq[2] =  u_lo[1] && !u_lo[2];
        lo_eq[3] =  u_lo[2] && !u_lo[3];
        lo_eq[4] =  u_lo[3];

        for (int r = 0; r < 4; r++) begin
          logic [3:0] hi_sel;
          logic [7:0] grp_oh;
          hi_sel = 4'b0000;
          for (int c = 0; c <= r; c++) begin
            hi_sel = hi_sel | ({4{lo_eq[c]}} & hi_oh[r - c]);
          end
          grp_oh       = {hi_sel, lo_oh[r]};
          loc_oh[g][r] = grp_oh;
          loc_ix[g][r] = {|(grp_oh & 8'hF0), |(grp_oh & 8'hCC), |(grp_oh & 8'hAA)};
        end
      end

      // 1-stage prefix across 3 groups (g=0, 1, 2)
      pre[0]    = 4'b0000;
      pre[1]    = gc[0];
      pre[2]    = unary_add4(gc[0], gc[1]);
      inc1      = pre[2];
      inc2      = unary_add4(pre[2], gc[2]);
      rq_free_v = inc2;

      for (int g = 0; g < 3; g++) begin
        pre_eq[g][0] = !pre[g][0];
        for (int c = 1; c < 4; c++) pre_eq[g][c] = pre[g][c - 1] && !pre[g][c];
      end

      for (int k = 0; k < 4; k++) begin
        logic [2:0][7:0] goh;
        logic [2:0][2:0] glo;
        logic            ghit1, ghit2;
        goh[0] = loc_oh[0][k];
        glo[0] = loc_ix[0][k];
        for (int g = 1; g < 3; g++) begin
          logic [7:0] oh_g;
          logic [2:0] ix_g;
          oh_g = 8'd0;
          ix_g = 3'd0;
          for (int c = 0; c <= k; c++) begin
            oh_g = oh_g | ({8{pre_eq[g][c]}} & loc_oh[g][k - c]);
            ix_g = ix_g | ({3{pre_eq[g][c]}} & loc_ix[g][k - c]);
          end
          goh[g] = oh_g;
          glo[g] = ix_g;
        end
        ghit1         = !pre[1][k] && inc1[k];
        ghit2         = !pre[2][k] && inc2[k];
        rq_free_oh[k] = {goh[2], goh[1], goh[0]};
        rq_free_ix[k] = {ghit2, ghit1, (glo[0] | glo[1] | glo[2])};
      end
    end
  end else begin : g_generic_free
    lp_pickn #(.N(LQ), .K(NLD)) u_rq_free (.vec(empty_w), .onehot(rq_free_oh), .idx(rq_free_ix), .v(rq_free_v));
  end

  // Parallel one-hot rank selection per AGU port (eliminates serial nl = nl + 1 chain across ports 0..3)
  always_comb begin
    if (NLD == 4) begin
      logic [2:0] r2_oh;
      logic [3:0] r3_oh;
      r2_oh = {ag_acc[0] & ag_acc[1], ag_acc[0] ^ ag_acc[1], !ag_acc[0] & !ag_acc[1]};
      r3_oh = {
        ag_acc[0] & ag_acc[1] & ag_acc[2],
        (ag_acc[0] & ag_acc[1] & !ag_acc[2]) |
        (ag_acc[0] & !ag_acc[1] & ag_acc[2]) |
        (!ag_acc[0] & ag_acc[1] & ag_acc[2]),
        (ag_acc[0] & !ag_acc[1] & !ag_acc[2]) |
        (!ag_acc[0] & ag_acc[1] & !ag_acc[2]) |
        (!ag_acc[0] & !ag_acc[1] & ag_acc[2]),
        !ag_acc[0] & !ag_acc[1] & !ag_acc[2]
      };
      ag_rq[0]    = rq_free_ix[0];
      ag_rq_oh[0] = ag_acc[0] ? rq_free_oh[0] : '0;
      ag_rq[1]    = ag_acc[0] ? rq_free_ix[1] : rq_free_ix[0];
      ag_rq_oh[1] = ag_acc[1] ? (ag_acc[0] ? rq_free_oh[1] : rq_free_oh[0]) : '0;
      ag_rq[2]    = ({LQW{r2_oh[0]}} & rq_free_ix[0]) |
                    ({LQW{r2_oh[1]}} & rq_free_ix[1]) |
                    ({LQW{r2_oh[2]}} & rq_free_ix[2]);
      ag_rq_oh[2] = ag_acc[2] ? (({LQ{r2_oh[0]}} & rq_free_oh[0]) |
                                 ({LQ{r2_oh[1]}} & rq_free_oh[1]) |
                                 ({LQ{r2_oh[2]}} & rq_free_oh[2])) : '0;
      ag_rq[3]    = ({LQW{r3_oh[0]}} & rq_free_ix[0]) | ({LQW{r3_oh[1]}} & rq_free_ix[1]) |
                    ({LQW{r3_oh[2]}} & rq_free_ix[2]) | ({LQW{r3_oh[3]}} & rq_free_ix[3]);
      ag_rq_oh[3] = ag_acc[3] ? (({LQ{r3_oh[0]}} & rq_free_oh[0]) | ({LQ{r3_oh[1]}} & rq_free_oh[1]) |
                                 ({LQ{r3_oh[2]}} & rq_free_oh[2]) | ({LQ{r3_oh[3]}} & rq_free_oh[3])) : '0;
    end else begin
      logic [1:0] nl;
      nl = 2'd0;
      for (int p = 0; p < NLD; p++) begin
        ag_rq[p]    = rq_free_ix[nl];
        ag_rq_oh[p] = ag_acc[p] ? rq_free_oh[nl] : '0;
        if (ag_acc[p]) nl = nl + 2'd1;
      end
    end
  end

`ifndef SYNTHESIS
  logic [2:0]          dbg_n_acc;
  logic [RQCW-1:0]     dbg_n_free;
  ttg_popcount #(.N(NLD), .CW(3))    u_dbg_acc  (.bits(ag_acc),  .count(dbg_n_acc));
  ttg_popcount #(.N(LQ),  .CW(RQCW)) u_dbg_free (.bits(empty_w), .count(dbg_n_free));
  assert property (@(posedge clk) disable iff (!rst_n) RQCW'(dbg_n_acc) <= dbg_n_free);
  for (genvar p = 0; p < NLD; p++) begin : g_sva_ag_oh
    assert property (@(posedge clk) disable iff (!rst_n)
      (l1[p].v && !l1[p].replay) |-> (ag_rq_oh[p] == (LQ'(1) << l1[p].ldq)))
      else $error("[lp_ldq] W7-B2 ag_rq_oh[%0d]=%h != 1<<%0d", p, ag_rq_oh[p], l1[p].ldq);
  end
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

  // Shared pre-decoded 24-bit one-hot indices per port (flattens 4-iteration priority loops across all 24 entries!)
  logic [LQ-1:0]  dcl_idx_oh  [NLD], wbf_idx_oh [NLD];
  logic [LQ-1:0]  pl12_idx_oh [NLD], pl2b_idx_oh [NLD];
  logic [NLD-1:0] dcl_hit_p, l2b_wbp_p, l2b_rdy_p;
  always_comb begin
    for (int p = 0; p < NLD; p++) begin
      dcl_idx_oh[p]  = '0;
      wbf_idx_oh[p]  = '0;
      pl12_idx_oh[p] = '0;
      pl2b_idx_oh[p] = '0;
      if (dcl_valid[p] && !dcl_req_id[p][31] && (dcl_req_id[p][LMW-1:0] < LMW'(LQ)))
        dcl_idx_oh[p][dcl_req_id[p][LQW-1:0]] = 1'b1;
      if (dcl_wbf_valid[p] && !dcl_wbf_req_id[p][31] && (dcl_wbf_req_id[p][LMW-1:0] < LMW'(LQ)))
        wbf_idx_oh[p][dcl_wbf_req_id[p][LQW-1:0]] = 1'b1;
      if (pl12[p].v) pl12_idx_oh[p][pl12[p].ldq] = 1'b1;
      if (pl2b[p].v) pl2b_idx_oh[p][pl2b[p].ldq] = 1'b1;
      dcl_hit_p[p] = (dcl_replay[p] == REPLAY_HIT);
      l2b_wbp_p[p] = (l2b_dec[p].act == L2_WBP);
      l2b_rdy_p[p] = (l2b_dec[p].act == L2_RDY);
    end
  end

  for (genvar e = 0; e < LQ; e++) begin : g_e
    logic                 l2_v, l2_is_b, l2b_wbp_e, l2a_ma_wbp_e, l2b_rdy_e;
    logic                 rs_v, rs_hit_e, rs_busy_e, ag_we_e, wbf_v;
    logic [EPW-1:0]       l2_ep, rs_ep, wbf_ep;
    lp_l2dec_t            l2_dec_e;
    logic [XLEN_BITS-1:0] l2_fwd_data_e;
    logic [1:0]           rs_rep_e;
    logic [XLEN_BITS-1:0] rs_raw_e, wbf_raw_e;
    logic [NLD-1:0]       tl_tgt, l1_tgt, pl12_hit_oh, pl2b_hit_oh, rs_hit_oh, wbf_hit_oh;
    logic                 sp_we, sp_unk, sp_mdp_blk;
    logic [RAWQW-1:0]     sp_rawq_slot;
    lp_agu_ld_t           ag_s_e;
    lp_ldmeta_t           ag_m_e;
    logic [WBP_NCLS-1:0] ent_wbp_cls;

    for (genvar c = 0; c < WBP_NCLS; c++) begin : g_cls_map
      assign wbp_cls_o[c][e] = ent_wbp_cls[c];
    end

    always_comb begin
      logic [$bits(lp_l2dec_t)-1:0] l2_dec_bits;
      logic [$bits(lp_agu_ld_t)-1:0] ag_s_bits;
      logic [$bits(lp_ldmeta_t)-1:0] ag_m_bits;
      for (int p = 0; p < NLD; p++) begin
        logic l1_match_p;
        l1_match_p     = l1[p].replay ? (l1[p].ldq == LQW'(e)) : ag_rq_oh[p][e];
        pl12_hit_oh[p] = pl12_idx_oh[p][e] && (pl12[p].epoch == q_o[e].epoch);
        pl2b_hit_oh[p] = pl2b_idx_oh[p][e] && (pl2b[p].epoch == q_o[e].epoch);
        rs_hit_oh[p]   = dcl_idx_oh[p][e]  && (dcl_req_id[p][LMW +: EPW] == q_o[e].epoch);
        wbf_hit_oh[p]  = wbf_idx_oh[p][e]  && (dcl_wbf_req_id[p][LMW +: EPW] == q_o[e].epoch);
        tl_tgt[p]      = pl12_hit_oh[p] && pipe_st[e] && (pl12[p].need_tlb || pl12[p].ma);
        l1_tgt[p]      = l1[p].v && l1_match_p;
      end

      ag_we_e      = 1'b0;
      ag_s_bits    = '0;
      ag_m_bits    = '0;
      l2_dec_bits  = '0;
      l2_fwd_data_e = '0;
      sp_we        = |(pl12_hit_oh & cam_en);
      sp_unk       = |(pl12_hit_oh & cam_en & cam_unk);
      sp_mdp_blk   = |(pl12_hit_oh & cam_en & cam_mdp_blk);
      sp_rawq_slot = '0;
      rs_rep_e     = '0;
      rs_raw_e     = '0;
      wbf_raw_e    = '0;
      for (int p = 0; p < NLD; p++) begin
        ag_we_e       = ag_we_e       | ag_rq_oh[p][e];
        ag_s_bits     = ag_s_bits     | ({$bits(lp_agu_ld_t){ag_rq_oh[p][e]}} & agl[p]);
        ag_m_bits     = ag_m_bits     | ({$bits(lp_ldmeta_t){ag_rq_oh[p][e]}} & ag_meta[p]);
        l2_dec_bits   = l2_dec_bits   | ({$bits(lp_l2dec_t){pl12_hit_oh[p]}}  & l2a_dec[p])
                                      | ({$bits(lp_l2dec_t){pl2b_hit_oh[p]}}  & l2b_dec[p]);
        l2_fwd_data_e = l2_fwd_data_e | ({XLEN_BITS{pl2b_hit_oh[p]}}          & l2b_fwd_data[p]);
        sp_rawq_slot  = sp_rawq_slot  | ({RAWQW{pl12_hit_oh[p] && cam_en[p]}} & l2a_rawq_slot[p]);
        rs_rep_e      = rs_rep_e      | ({2{rs_hit_oh[p]}}                    & dcl_replay[p]);
        rs_raw_e      = rs_raw_e      | ({XLEN_BITS{rs_hit_oh[p]}}            & dcl_data[p]);
        wbf_raw_e     = wbf_raw_e     | ({XLEN_BITS{wbf_hit_oh[p]}}           & dcl_wbf_data[p]);
      end
      ag_s_e       = lp_agu_ld_t'(ag_s_bits);
      ag_m_e       = lp_ldmeta_t'(ag_m_bits);
      l2_dec_e     = lp_l2dec_t'(l2_dec_bits);
      l2_v         = (|pl12_hit_oh) || (|pl2b_hit_oh);
      l2_is_b      = |pl2b_hit_oh;
      l2b_wbp_e    = |(pl2b_hit_oh & l2b_wbp_p);
      l2a_ma_wbp_e = |(pl12_hit_oh & l2a_ma_wbp);
      l2b_rdy_e    = |(pl2b_hit_oh & l2b_rdy_p);
      l2_ep        = q_o[e].epoch;
      rs_v         = |rs_hit_oh;
      rs_ep        = q_o[e].epoch;
      rs_hit_e     = |(rs_hit_oh & dcl_hit_p);
      rs_busy_e    = |(rs_hit_oh & rs_busy);
      wbf_v        = |wbf_hit_oh;
      wbf_ep       = q_o[e].epoch;
    end

`ifndef SYNTHESIS
    assert property (@(posedge clk) disable iff (!rst_n)
      $onehot0({pl2b_hit_oh, pl12_hit_oh}) && $onehot0(rs_hit_oh) && $onehot0(wbf_hit_oh))
      else $error("[lp_ldq %0d] non-onehot0 port hit: pl2b=%b pl12=%b rs=%b wbf=%b",
                  e, pl2b_hit_oh, pl12_hit_oh, rs_hit_oh, wbf_hit_oh);
`endif

    lp_ldq_ent #(.USE_PRE_L2B_WBP(1'b1), .PRE_MATCHED_EP(1'b1), .INT_WB_CAP2(INT_WB_CAP2)) u_ent (
      .clk(clk), .rst_n(rst_n), .flush(flush), .mispred(mispred),
      .dec_rob_idx(dec_rob_idx), .dec_rob_flag(dec_rob_flag),
      .mm_go(mm_go && (mm_idx == LQW'(e))), .mm_data(mm_data),
      .l2_v(l2_v), .l2_is_b(l2_is_b), .l2_ep(l2_ep), .l2_dec(l2_dec_e),
      .l2_fwd_data(l2_fwd_data_e), .l2b_wbp(l2b_wbp_e), .l2a_ma_wbp(l2a_ma_wbp_e), .l2b_rdy(l2b_rdy_e),
      .rs_v(rs_v), .rs_ep(rs_ep), .rs_hit(rs_hit_e), .rs_rep(rs_rep_e),
      .rs_raw(rs_raw_e), .rs_busy(rs_busy_e), .c3_act(c3_act[e]),
      .wbf_v(wbf_v), .wbf_ep(wbf_ep), .wbf_raw(wbf_raw_e),
      .wb_go(wb_go[e]), .pipe_st(pipe_st[e]),
      .dcw_st(dcw_st[e]), .rpw_st(rpw_st[e]), .wb3_st(wb3_st[e]), .wbp_st(wbp_st[e]),
      .res_v(res_v[e]),
      .sp_we(sp_we), .sp_unk(sp_unk), .sp_mdp_blk(sp_mdp_blk), .sp_rawq_slot(sp_rawq_slot),
      .fb_new_v(fb_new_v[e]), .fb_new_hit(fb_new_hit[e]),
      .ag_we(ag_we_e), .ag_s(ag_s_e), .ag_m(ag_m_e),
      .tl_tgt(tl_tgt), .tl(tl_l),
      .rb_hi_valid(rb_hi_valid), .rb_hi_rob_idx(rb_hi_rob_idx), .rb_head_valid(rb_head_valid),
      .rb_head_rob_idx(rb_head_rob_idx), .stq_head_tag(stq_head_tag), .unc_busy(unc_busy),
      .mmw_ok(mmw_ok[e]), .mi_pick(mi_oh[e]),
      .l1_tgt(l1_tgt), .l1_launch_pre(l1_launch_pre), .kill_cur(kill_cur[e]),
      .head_tag(head_tag), .ev_sta(ev_sta), .ev_data(ev_data), .ret_pfx(ret_pfx), .ev_sc(ev_sc),
      .stq_va_v(stq_va_v), .stq_data_v(stq_data_v), .stq_sc_ok(stq_sc_ok),
      .alive_post(alive_post), .sta_info(sta_info), .sdw(sdw), .fill_v(fill_v), .fill_line(fill_line),
      .wcb_valid_q(wcb_valid_q), .wcb_drain_hit_mask(wcb_drain_hit_mask),
      .full_ok(full_ok[e]), .full_cand(full_cand[e]), .rdy9(rdy9[e]), .rp_pick(rp_pick[e]),
      .q_o(q_o[e]), .empty_w(empty_w[e]), .wbp_cls_o(ent_wbp_cls)
    );
  end

endmodule

`default_nettype wire
