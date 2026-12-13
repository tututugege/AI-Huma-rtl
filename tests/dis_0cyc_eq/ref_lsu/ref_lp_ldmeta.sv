// Ref: back-end/Lsu/LsuPipeTranslate.cpp  RealLsu::exe2lsu / dis2lsu / flush (PLdMeta[64] dispatch-to-AGU metadata)
`default_nettype none

// 64-entry dispatch-to-AGU load metadata array:
//   - Written at dispatch (dis_ldw) using Dispatch-allocated 6-bit ldq_idx
//   - Read & freed immediately when the load is accepted at L1 AGU (ag_acc)
//   - Cleared on ROB flush or younger branch mispredict
//   - Exports registered empty vector (meta_empty) to ref_lp_out for Dispatch allocation
module ref_lp_ldmeta
  import ttg_cfg_pkg::*;
  import ref_lp_pkg::*;
  import ttg_util_pkg::ttg_rob_younger;
(
  input  logic                clk,
  input  logic                rst_n,
  input  logic                flush,
  input  logic                mispred,
  input  logic [ROBW-1:0]     dec_rob_idx,
  input  logic                dec_rob_flag,
  input  lp_dis_ld_t          dis [NDIS],
  /* verilator lint_off UNUSEDSIGNAL */  // only v / ldq / rob_idx / rob_flag are read from agl
  input  lp_agu_ld_t          agl [NLD],
  /* verilator lint_on UNUSEDSIGNAL */
  output logic [NLD-1:0]      ag_acc,
  output lp_ldmeta_t          ag_meta [NLD],
  output logic [LM-1:0]       meta_empty
);

  lp_ldmeta_t [LM-1:0] meta_q, meta_d;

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

  logic [LM-1:0] ag_clr, dis_we;
  lp_dis_ld_t    dis_sel [LM];
  always_comb begin
    ag_clr = '0;
    dis_we = '0;
    for (int m = 0; m < LM; m++) dis_sel[m] = '0;
    for (int p = 0; p < NLD; p++) begin
      if (ag_acc[p]) ag_clr[agl[p].ldq] = 1'b1;
    end
    for (int i = 0; i < NDIS; i++) begin
      if (dis[i].v) begin
        dis_we[dis[i].ldq]  = 1'b1;
        dis_sel[dis[i].ldq] = dis[i];
      end
    end
  end

  for (genvar m = 0; m < LM; m++) begin : g_m
    logic            v_pre, kill_m, rflg_eff;
    logic [ROBW-1:0] ridx_eff;
    lp_ldmeta_t      next_ent;
    always_comb begin
      v_pre    = dis_we[m] ? 1'b1 : (meta_q[m].v && !ag_clr[m]);
      ridx_eff = dis_we[m] ? dis_sel[m].rob_idx  : meta_q[m].rob_idx;
      rflg_eff = dis_we[m] ? dis_sel[m].rob_flag : meta_q[m].rob_flag;
      kill_m   = flush || (mispred && v_pre && ttg_rob_younger(ridx_eff, rflg_eff, dec_rob_idx, dec_rob_flag));
      next_ent   = meta_q[m];
      next_ent.v = v_pre && !kill_m;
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

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      for (int m = 0; m < LM; m++) meta_q[m].v <= 1'b0;
    end else begin
      meta_q <= meta_d;
    end
  end

endmodule

`default_nettype wire
