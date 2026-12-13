// Ref: back-end/Lsu/LsuPipeTranslate.cpp  RealLsu::exe2lsu / dis2lsu / flush (PLdMeta[64] dispatch-to-AGU metadata)
`default_nettype none

// 64-entry dispatch-to-AGU load metadata array (OPT-D1c):
//   - Written at dispatch (NDIS_LD=6 active write ports) using Dispatch-allocated 6-bit ldq_idx
//   - Read & freed immediately when the load is accepted at L1 AGU (ag_acc)
//   - Cleared on ROB flush or younger branch mispredict
//   - Exports registered empty vector (meta_empty) AND registered 0-level free count (meta_free_cnt)
module lp_ldmeta
  import ttg_cfg_pkg::*;
  import lp_pkg::*;
  import ttg_util_pkg::ttg_rob_younger;
(
  input  logic                clk,
  input  logic                rst_n,
  input  logic                flush,
  input  logic                mispred,
  input  logic [ROBW-1:0]     dec_rob_idx,
  input  logic                dec_rob_flag,
  input  lp_dis_ld_t          dis [NDIS_LD],
  /* verilator lint_off UNUSEDSIGNAL */  // only v / ldq / rob_idx / rob_flag are read from agl
  input  lp_agu_ld_t          agl [NLD],
  /* verilator lint_on UNUSEDSIGNAL */
  output logic [NLD-1:0]      ag_acc,
  output lp_ldmeta_t          ag_meta [NLD],
  output logic [LM-1:0]       meta_empty,
  output logic [CNTW-1:0]     meta_free_cnt
);

  lp_ldmeta_t [LM-1:0] meta_q, meta_d;
  logic [CNTW-1:0]     meta_free_cnt_q, meta_free_cnt_d;

  assign meta_free_cnt = meta_free_cnt_q;

  always_comb begin
    for (int m = 0; m < LM; m++) meta_empty[m] = !meta_q[m].v;
    for (int p = 0; p < NLD; p++) begin
      lp_ldmeta_t cur_m;
      cur_m      = meta_q[agl[p].ldq];
      ag_acc[p]  = agl[p].v && cur_m.v &&
                   (cur_m.rob_idx == agl[p].rob_idx) && (cur_m.rob_flag == agl[p].rob_flag);
      ag_meta[p] = cur_m;
    end
  end

  logic [LM-1:0]      ag_clr, dis_we;
  logic [NDIS_LD-1:0] dis_v_act;
  lp_dis_ld_t         dis_sel [LM];
  always_comb begin
    ag_clr = '0;
    dis_we = '0;
    for (int m = 0; m < LM; m++) dis_sel[m] = '0;
    for (int p = 0; p < NLD; p++) begin
      if (ag_acc[p]) ag_clr[agl[p].ldq] = 1'b1;
    end
    for (int i = 0; i < NDIS_LD; i++) begin
      dis_v_act[i] = dis[i].v;
      if (dis[i].v) begin
        dis_we[dis[i].ldq]  = 1'b1;
        dis_sel[dis[i].ldq] = dis[i];
      end
    end
  end

  logic [LM-1:0] young_w, surv_empty;
  for (genvar m = 0; m < LM; m++) begin : g_m
    logic       v_pre, kill_m;
    lp_ldmeta_t next_ent;
    always_comb begin
      // Dispatch never fires during mispred (SVA guarded), so mispred only kills existing meta_q entries
      young_w[m]    = meta_q[m].v && ttg_rob_younger(meta_q[m].rob_idx, meta_q[m].rob_flag, dec_rob_idx, dec_rob_flag);
      surv_empty[m] = !meta_q[m].v || young_w[m];
      v_pre         = dis_we[m] ? 1'b1 : (meta_q[m].v && !ag_clr[m]);
      kill_m        = flush || (mispred && young_w[m]);
      next_ent      = meta_q[m];
      next_ent.v    = v_pre && !kill_m;
      if (dis_we[m]) begin
        next_ent.rob_idx  = dis_sel[m].rob_idx;
        next_ent.rob_flag = dis_sel[m].rob_flag;
        next_ent.pc       = dis_sel[m].pc;
        next_ent.mdp      = dis_sel[m].mdp;
        next_ent.ss_v     = dis_sel[m].ss_v;
        next_ent.ssid     = dis_sel[m].ssid;
      end
    end
    assign meta_d[m] = next_ent;
  end

  // Exact registered free count (0-level output to Dispatch; eliminates lp_pickn(64,8)+popcount from o_ldq_free)
  logic [CNTW-1:0] dis_cnt, ag_cnt, mp_empty_cnt, mp_ag_cnt;
  logic [NLD-1:0]  ag_acc_surv;
  always_comb begin
    for (int p = 0; p < NLD; p++) begin
      ag_acc_surv[p] = ag_acc[p] && !young_w[agl[p].ldq];
    end
  end
  ttg_popcount #(.N(NDIS_LD), .CW(CNTW)) u_dis_cnt (.bits(dis_v_act),   .count(dis_cnt));
  ttg_popcount #(.N(NLD),     .CW(CNTW)) u_ag_cnt  (.bits(ag_acc),      .count(ag_cnt));
  ttg_popcount #(.N(LM),      .CW(CNTW)) u_mp_emp  (.bits(surv_empty),  .count(mp_empty_cnt));
  ttg_popcount #(.N(NLD),     .CW(CNTW)) u_mp_ag   (.bits(ag_acc_surv), .count(mp_ag_cnt));

  always_comb begin
    if (flush)        meta_free_cnt_d = CNTW'(LM);
    else if (mispred) meta_free_cnt_d = mp_empty_cnt + mp_ag_cnt;
    else              meta_free_cnt_d = meta_free_cnt_q + ag_cnt - dis_cnt;
  end

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      for (int m = 0; m < LM; m++) meta_q[m].v <= 1'b0;
      meta_free_cnt_q <= CNTW'(LM);
    end else begin
      meta_q          <= meta_d;
      meta_free_cnt_q <= meta_free_cnt_d;
    end
  end

`ifndef SYNTHESIS
  always_ff @(posedge clk) begin
    if (rst_n) begin
      assert (!(mispred && (|dis_v_act)))
        else $error("[lp_ldmeta] dispatch allocation during mispred: dis_v=%b", dis_v_act);
      assert ((dis_we & ~meta_empty) == '0)
        else $error("[lp_ldmeta] dispatch overwrote occupied ldmeta entry: dis_we=%h empty=%h", dis_we, meta_empty);
      assert ($countones(ag_clr) == $countones(ag_acc))
        else $error("[lp_ldmeta] duplicate AGU ldq accept in same cycle");
      assert (meta_free_cnt_q == CNTW'($countones(meta_empty)))
        else $error("[lp_ldmeta] meta_free_cnt_q=%0d != popcount(meta_empty)=%0d",
                    meta_free_cnt_q, $countones(meta_empty));
    end
  end
`endif

endmodule

`default_nettype wire
