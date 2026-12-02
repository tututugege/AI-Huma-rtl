// Ref: back-end/Lsu/RealLsuPipe.cpp  RealLsu (memory speculation: SPD release, post-DTLB PA check, Store Sets)
`default_nettype none

// Memory-dependence speculation helpers of the staged LSU (EXP-077):
//   unk_any / unk_rank : the oldest store (rank from the STQ head) without a translated PA (!pa_v && !pf && !suppress);
//                        an SPD load is released when no older store is untranslated (older count <= unk_rank)
//   sc_v / sc_rank     : qualified 1-cycle post-DTLB 32-bit PA check entries (purely from registered sta_chk_q & sq)
//   dis_ldw / dis_stw  : dispatch allocation requests annotated with Store Set lookups
module lp_ms
  import ttg_cfg_pkg::*;
  import lp_pkg::*;
(
  input  logic                clk,
  input  logic                rst_n,
  /* verilator lint_off UNUSEDSIGNAL */  // only speculation / qualification fields are read from sq / l1 / sta_chk_q
  input  lp_stq_t             sq [SQ],
  input  logic [SQ-1:0]       alive_w,
  input  logic [SQW-1:0]      head_q,
  input  logic [SQ-1:0]       head_ge_q,
  input  lp_sta_chk_t         sta_chk_q [NST],
  input  lp_dis_ld_t          dis_ld [NDIS],
  input  lp_dis_st_t          dis_st [NDIS],
  input  logic [LQ-1:0]       vio_new,
  input  logic [LQ-1:0]       fb_new_v,
  input  logic [LQ-1:0]       fb_new_hit,
  input  logic [LQ-1:0]       empty_w,
  input  lp_ldq_t             ldq_q [LQ],
  input  lp_l1in_t            l1 [NLD],
  /* verilator lint_on UNUSEDSIGNAL */
  output logic [NLD-1:0]      spec_ok,
  output logic                unk_any,
  output logic [SQW-1:0]      unk_rank,
  output logic [NST-1:0]      sc_v,
  output logic [SQW-1:0]      sc_rank [NST],
  output lp_dis_ld_t          dis_ldw [NDIS],
  output lp_dis_st_t          dis_stw [NDIS]
);

  logic [SQ-1:0]    unk_vec, unk_hi, unk_lo, unk_hi_oh, unk_lo_oh, unk_oh;
  logic             unk_hi_v, unk_lo_v;
  logic [SQW-1:0]   unk_idx;
  logic [NDIS-1:0]  ld_ss_v, st_ss_v;
  logic [SSIDW-1:0] ld_ssid [NDIS], st_ssid [NDIS];

  // Ref: RealLsu::lsu2exe (SPD release scan & sta_chk qualification) / RealLsu::l2_decide (spec_ok)
  always_comb begin
    for (int j = 0; j < SQ; j++) unk_vec[j] = !sq[j].pa_v && !sq[j].pf && !sq[j].suppress;
    unk_hi = unk_vec & head_ge_q;
    unk_lo = unk_vec & ~head_ge_q;
    for (int k = 0; k < NST; k++) begin
      logic [SQW-1:0] stq_ix;
      stq_ix     = sta_chk_q[k].stq;
      sc_v[k]    = sta_chk_q[k].v && alive_w[stq_ix] &&
                   (sq[stq_ix].rob_idx == sta_chk_q[k].rob_idx) &&
                   (sq[stq_ix].rob_flag == sta_chk_q[k].rob_flag) &&
                   sq[stq_ix].pa_v && !sq[stq_ix].suppress && !sq[stq_ix].pf;
      sc_rank[k] = stq_ix - head_q;
    end
    for (int k = 0; k < NLD; k++)
      spec_ok[k] = !l1[k].second && !l1[k].lrsc;
    for (int i = 0; i < NDIS; i++) begin
      dis_ldw[i]      = dis_ld[i];
      dis_ldw[i].ss_v = ld_ss_v[i];
      dis_ldw[i].ssid = ld_ssid[i];
      dis_stw[i]      = dis_st[i];
      dis_stw[i].ss_v = st_ss_v[i];
      dis_stw[i].ssid = st_ssid[i];
    end
  end
  ttg_first_set #(.N(SQ)) u_unk_hi (.req(unk_hi), .onehot(unk_hi_oh), .any(unk_hi_v));
  ttg_first_set #(.N(SQ)) u_unk_lo (.req(unk_lo), .onehot(unk_lo_oh), .any(unk_lo_v));
  assign unk_any = unk_hi_v || unk_lo_v;
  assign unk_oh  = unk_hi_v ? unk_hi_oh : unk_lo_oh;
  ttg_onehot_to_idx #(.N(SQ)) u_unkx (.onehot(unk_oh), .idx(unk_idx));
  assign unk_rank = unk_idx - head_q;

  lp_mdp u_mdp (
    .clk(clk), .rst_n(rst_n), .dis_ld(dis_ld), .dis_st(dis_st),
    .vio_new(vio_new), .fb_new_v(fb_new_v), .fb_new_hit(fb_new_hit),
    .empty_w(empty_w), .ldq_q(ldq_q),
    .dis_ld_ss_v(ld_ss_v), .dis_ld_ssid(ld_ssid),
    .dis_st_ss_v(st_ss_v), .dis_st_ssid(st_ssid)
  );

endmodule

`default_nettype wire
