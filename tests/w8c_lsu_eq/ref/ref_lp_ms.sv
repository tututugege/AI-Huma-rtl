// Ref: back-end/Lsu/RealLsuPipe.cpp  RealLsu (memory speculation: RawQueue release, post-DTLB PA check, Store Sets)
`default_nettype none

// Memory-dependence speculation helpers of the staged LSU:
//   unk_any / has_older_unk : 6-level Kogge-Stone prefix-OR over alive untranslated stores (!pa_v && !pf && !suppress);
//                             has_older_unk[s] = 1 iff an alive unknown store is strictly older than STQ index s
//   sc_v / sc_rank          : qualified 1-cycle post-DTLB 32-bit PA check entries (from registered sta_chk_q & sq)
//   dis_ldw / dis_stw       : dispatch allocation requests annotated with Store Set lookups
module ref_lp_ms
  import ttg_cfg_pkg::*;
  import lp_pkg::*;
(
  input  logic                clk,
  input  logic                rst_n,
  /* verilator lint_off UNUSEDSIGNAL */  // only speculation / qualification fields are read from sq / sta_chk_q
  input  lp_stq_t             sq [SQ],
  input  logic [SQ-1:0]       alive_w,
  input  logic [SQW-1:0]      head_q,
  input  logic [SQ-1:0]       head_ge_q,
  input  lp_sta_chk_t         sta_chk_q [NST],
  input  lp_dis_ld_t          dis_ld [NDIS],
  input  lp_dis_st_t          dis_st [NDIS],
  input  logic [RAWQ-1:0]     vio_new,
  input  logic [RAWQ-1:0]     rawq_v_q,
  input  lp_rawq_t            rawq_q [RAWQ],
  input  logic [LQ-1:0]       fb_new_v,
  input  logic [LQ-1:0]       fb_new_hit,
  input  logic [LQ-1:0]       empty_w,
  input  lp_ldq_t             ldq_q [LQ],
  /* verilator lint_on UNUSEDSIGNAL */
  output logic                unk_any,
  output logic [SQ-1:0]       has_older_unk,
  output logic [NST-1:0]      sc_v,
  output logic [SQW-1:0]      sc_rank [NST],
  output logic [RAWQ-1:0]     mdp_trn_keep,
  output lp_dis_ld_t          dis_ldw [NDIS],
  output lp_dis_st_t          dis_stw [NDIS]
);

  logic [SQ-1:0]    unk_vec, unk_hi, unk_lo, hi_pre, lo_pre, hi_lt, lo_lt;
  logic             unk_hi_any, unk_lo_any;
  logic [NDIS-1:0]  ld_ss_v, st_ss_v;
  logic [SSIDW-1:0] ld_ssid [NDIS], st_ssid [NDIS];

  // Ref: RealLsu::lsu2exe (RawQueue release scan & sta_chk qualification)
  always_comb begin
    for (int j = 0; j < SQ; j++) unk_vec[j] = alive_w[j] && !sq[j].pa_v && !sq[j].pf && !sq[j].ma && !sq[j].suppress;
    unk_hi = unk_vec & head_ge_q;
    unk_lo = unk_vec & ~head_ge_q;

    // 6-level Kogge-Stone prefix-OR: hi_pre[j] = |unk_hi[j:0], lo_pre[j] = |unk_lo[j:0]
    hi_pre = unk_hi;
    lo_pre = unk_lo;
    for (int s = 1; s < SQ; s = s * 2) begin
      hi_pre = hi_pre | (hi_pre << s);
      lo_pre = lo_pre | (lo_pre << s);
    end
    unk_hi_any = hi_pre[SQ-1];
    unk_lo_any = lo_pre[SQ-1];
    unk_any    = unk_hi_any || unk_lo_any;
    hi_lt      = {hi_pre[SQ-2:0], 1'b0};
    lo_lt      = {lo_pre[SQ-2:0], 1'b0};
    for (int s = 0; s < SQ; s++) begin
      has_older_unk[s] = head_ge_q[s] ? hi_lt[s] : (unk_hi_any || lo_lt[s]);
    end

    for (int k = 0; k < NST; k++) begin
      logic [SQW-1:0] stq_ix;
      stq_ix     = sta_chk_q[k].stq;
      sc_v[k]    = sta_chk_q[k].v && alive_w[stq_ix] &&
                   (sq[stq_ix].rob_idx == sta_chk_q[k].rob_idx) &&
                   (sq[stq_ix].rob_flag == sta_chk_q[k].rob_flag) &&
                   sq[stq_ix].pa_v && !sq[stq_ix].suppress && !sq[stq_ix].pf && !sq[stq_ix].ma;
      sc_rank[k] = stq_ix - head_q;
    end
    for (int i = 0; i < NDIS; i++) begin
      dis_ldw[i]      = dis_ld[i];
      dis_ldw[i].ss_v = ld_ss_v[i];
      dis_ldw[i].ssid = ld_ssid[i];
      dis_stw[i]      = dis_st[i];
      dis_stw[i].ss_v = st_ss_v[i];
      dis_stw[i].ssid = st_ssid[i];
    end
  end

  lp_mdp u_mdp (
    .clk(clk), .rst_n(rst_n), .dis_ld(dis_ld), .dis_st(dis_st),
    .vio_new(vio_new), .rawq_v_q(rawq_v_q), .rawq_q(rawq_q),
    .fb_new_v(fb_new_v), .fb_new_hit(fb_new_hit),
    .empty_w(empty_w), .ldq_q(ldq_q),
    .trn_keep_o(mdp_trn_keep),
    .dis_ld_ss_v(ld_ss_v), .dis_ld_ssid(ld_ssid),
    .dis_st_ss_v(st_ss_v), .dis_st_ssid(st_ssid)
  );

endmodule

`default_nettype wire
