// Ref: back-end/Lsu/RealLsuPipe.cpp  RealLsu (STQ of the staged LSU: event decode for the per-entry state machines)
`default_nettype none

// STQ array of the staged LSU: one lp_stq_ent per entry; decodes STA/STD/DTLB/dispatch events into
// per-entry events and exports the vector views used by the glue. Cacheable store drain lives in lp_wcb.
module lp_stq
  import ttg_cfg_pkg::*;
  import lp_pkg::*;
(
  input  logic                  clk,
  input  logic                  rst_n,
  input  logic                  rb_flush,
  input  logic [SQ-1:0]         win13,
  input  logic [SQ-1:0]         cm_go,
  // P2 MMIO store response
  input  logic                  mm_done,
  input  logic [SQW-1:0]        mm_idx,
  // P5 write-back / SC verdict
  input  logic [SQ-1:0]         wb_go_s,
  input  logic [SQ-1:0]         sc_go,
  input  logic                  rsv_valid,
  input  logic [31:0]           rsv_addr,
  // P6 / P8 STD / STA / DTLB
  input  lp_std_t               sdw [NSD],
  input  lp_agu_st_t            ags [NST],
  input  logic [NST-1:0]        s1_v,
  input  logic [SQW-1:0]        s1_stq [NST],
  input  logic [NST-1:0]        tl_s_miss,
  input  lp_tl_t                tl_s [NST],
  // P10 (NDIS_ST=4 active store ports)
  input  logic [SQ-1:0]         al_v,
  input  logic [SQ*NDIS_ST-1:0] al_slot,
  input  lp_dis_st_t            dis_st [NDIS_ST],
  // P13 / P14
  input  logic [SQ-1:0]         dr_mmio,
  input  logic [SQ-1:0]         srp_take,
  // views
  output lp_stq_t               sq [SQ],
  output lp_sta_info_t          vw [SQ],
  output logic [SQ-1:0]         trp_v,
  output logic [SQ-1:0]         d_elig,
  output logic [SQ-1:0]         sd_acc,
  output logic [NST-1:0]        sa_acc
);

  logic [NST-1:0] sa_acc_e [SQ];
  // W4-5: pre-decode 64b one-hot s1_stq_oh[k] once per STA port (independent of DTLB)
  logic [SQ-1:0]  s1_stq_oh [NST];

  always_comb begin
    sa_acc = '0;
    for (int j = 0; j < SQ; j++) sa_acc = sa_acc | sa_acc_e[j];
    for (int k = 0; k < NST; k++) begin
      s1_stq_oh[k] = '0;
      if (s1_v[k]) s1_stq_oh[k][s1_stq[k]] = 1'b1;
    end
  end

  for (genvar j = 0; j < SQ; j++) begin : g_e
    logic [NST-1:0] tl_tgt, tl_tgt_oh;
    lp_dis_st_t     al_d;

    always_comb begin
      for (int k = 0; k < NST; k++) tl_tgt[k] = s1_stq_oh[k][j];
      // Preserve highest-k priority identical to `for (k=0; k<NST; k++) if (tl_tgt[k])`
      for (int k = 0; k < NST; k++) begin
        logic higher;
        higher = 1'b0;
        for (int h = k + 1; h < NST; h++) higher = higher | tl_tgt[h];
        tl_tgt_oh[k] = tl_tgt[k] & !higher;
      end
      al_d = '0;
      for (int i = 0; i < NDIS_ST; i++) if (al_slot[j * NDIS_ST + i]) al_d = dis_st[i];
    end

    lp_stq_ent #(.IDX(j)) u_ent (
      .clk(clk), .rst_n(rst_n), .rb_flush(rb_flush),
      .cm_go(cm_go[j]), .mm_done(mm_done && mm_idx == SQW'(j)),
      .wb_go(wb_go_s[j]), .sc_go(sc_go[j]), .rsv_valid(rsv_valid), .rsv_addr(rsv_addr),
      .sdw(sdw), .sta(ags), .sd_acc(sd_acc[j]), .sa_acc(sa_acc_e[j]),
      .tl_tgt(tl_tgt_oh), .tl_miss(tl_s_miss), .tl(tl_s),
      .al_v(al_v[j]), .al_d(al_d),
      .win13(win13[j]), .dr_mmio(dr_mmio[j]),
      .d_elig(d_elig[j]),
      .srp_take(srp_take[j]),
      .q_o(sq[j]), .vw(vw[j]),
      .trp_v(trp_v[j])
    );
  end

endmodule

`default_nettype wire
