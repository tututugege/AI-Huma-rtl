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
#(
  parameter bit USE_RR_PRE = 1'b0
) (
  input  logic                clk,
  input  logic                rst_n,
  input  logic                flush,
  input  logic                mispred,
  input  logic [ROBW-1:0]     dec_rob_idx,
  input  logic                dec_rob_flag,
  input  lp_dis_ld_t          dis [NDIS_LD],
  /* verilator lint_off UNUSEDSIGNAL */  // only v / ldq (/ rob_idx / rob_flag when !USE_RR_PRE) are read from agl
  input  lp_agu_ld_t          agl [NLD],
  input  logic [LMW-1:0]      rr_ldq_idx  [NLD],  // W7-C: RR-stage pure-FF ldq_idx (used when USE_RR_PRE == 1)
  input  logic [ROBW-1:0]     rr_rob_idx  [NLD],
  input  logic [NLD-1:0]      rr_rob_flag,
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
  end

  logic [LM-1:0]      ag_clr, dis_we;
  logic [NDIS_LD-1:0] dis_v_act;
  lp_dis_ld_t         dis_sel [LM];

  if (USE_RR_PRE) begin : g_rr_pre
    // W7-C: Pre-read meta_q[rr_ldq_idx] in RR stage (1 cycle before EX AGU) and register payload + ROB match,
    // eliminating the 64:1 meta_q mux and 9b comparator from the EX-stage wakeup / DTLB critical path.
    logic [NLD-1:0]    pre_match_q, pre_match_d;
    logic [31:0]       pre_pc_q   [NLD], pre_pc_d   [NLD];
    logic [MDPW-1:0]   pre_mdp_q  [NLD], pre_mdp_d  [NLD];
    logic [NLD-1:0]    pre_ss_v_q, pre_ss_v_d;
    logic [SSIDW-1:0]  pre_ssid_q [NLD], pre_ssid_d [NLD];

    always_comb begin
      for (int p = 0; p < NLD; p++) begin
        ag_acc[p]          = agl[p].v && pre_match_q[p];
        ag_meta[p]         = '0;
        ag_meta[p].v       = pre_match_q[p];
        ag_meta[p].pc      = pre_pc_q[p];
        ag_meta[p].mdp     = pre_mdp_q[p];
        ag_meta[p].ss_v    = pre_ss_v_q[p];
        ag_meta[p].ssid    = pre_ssid_q[p];
      end
    end

    always_comb begin
      for (int p = 0; p < NLD; p++) begin
        lp_ldmeta_t rr_m;
        rr_m           = meta_q[rr_ldq_idx[p]];
        pre_match_d[p] = !flush && rr_m.v && !ag_clr[rr_ldq_idx[p]] &&
                         (rr_m.rob_idx == rr_rob_idx[p]) && (rr_m.rob_flag == rr_rob_flag[p]);
        pre_pc_d[p]    = rr_m.pc;
        pre_mdp_d[p]   = rr_m.mdp;
        pre_ss_v_d[p]  = rr_m.ss_v;
        pre_ssid_d[p]  = rr_m.ssid;
      end
    end

    always_ff @(posedge clk) begin
      if (!rst_n) begin
        pre_match_q <= '0;
        pre_ss_v_q  <= '0;
        for (int p = 0; p < NLD; p++) begin
          pre_pc_q[p]   <= '0;
          pre_mdp_q[p]  <= '0;
          pre_ssid_q[p] <= '0;
        end
      end else begin
        pre_match_q <= pre_match_d;
        pre_ss_v_q  <= pre_ss_v_d;
        for (int p = 0; p < NLD; p++) begin
          pre_pc_q[p]   <= pre_pc_d[p];
          pre_mdp_q[p]  <= pre_mdp_d[p];
          pre_ssid_q[p] <= pre_ssid_d[p];
        end
      end
    end

`ifndef SYNTHESIS
    lp_ldmeta_t     ref_m_chk   [NLD];
    logic [NLD-1:0] ref_acc_chk;
    always_comb begin
      for (int p = 0; p < NLD; p++) begin
        ref_m_chk[p]   = meta_q[agl[p].ldq];
        ref_acc_chk[p] = agl[p].v && ref_m_chk[p].v &&
                         (ref_m_chk[p].rob_idx == agl[p].rob_idx) &&
                         (ref_m_chk[p].rob_flag == agl[p].rob_flag);
      end
    end
    always_ff @(posedge clk) begin
      if (rst_n) begin
        for (int p = 0; p < NLD; p++) begin
          assert (ag_acc[p] == ref_acc_chk[p])
            else $error("[lp_ldmeta] W7-C RR pre-read ag_acc[%0d]=%0b != ref=%0b (ldq=%0d)",
                        p, ag_acc[p], ref_acc_chk[p], agl[p].ldq);
          if (ref_acc_chk[p]) begin
            assert ((ag_meta[p].pc == ref_m_chk[p].pc) && (ag_meta[p].mdp == ref_m_chk[p].mdp) &&
                    (ag_meta[p].ss_v == ref_m_chk[p].ss_v) && (ag_meta[p].ssid == ref_m_chk[p].ssid))
              else $error("[lp_ldmeta] W7-C RR pre-read ag_meta[%0d] mismatch (ldq=%0d)", p, agl[p].ldq);
          end
        end
      end
    end
`endif
  end else begin : g_ex_read
    always_comb begin
      for (int p = 0; p < NLD; p++) begin
        lp_ldmeta_t cur_m;
        cur_m      = meta_q[agl[p].ldq];
        ag_acc[p]  = agl[p].v && cur_m.v &&
                     (cur_m.rob_idx == agl[p].rob_idx) && (cur_m.rob_flag == agl[p].rob_flag);
        ag_meta[p] = cur_m;
      end
    end
  end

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
