// Ref: back-end/Lsu/RealLsuPipe.cpp  RealLsu (STQ of the staged LSU: event decode for the per-entry state machines)
`default_nettype none

// STQ array of the staged LSU: one lp_stq_ent per entry; decodes STA/STD/DTLB/dispatch events into
// per-entry events and exports the vector views used by the glue. Cacheable store drain lives in lp_wcb.
module lp_stq
  import ttg_cfg_pkg::*;
  import lp_pkg::*;
#(
  parameter bit USE_EXT_SIDECAR = 1'b1
) (
  input  logic                  clk,
  input  logic                  rst_n,
  input  logic                  rb_flush,
  input  logic [SQW-1:0]        stq_head,
  input  logic [SQ-1:0]         alive_w,
  input  logic [SQ-1:0]         win13,
  input  logic [SQ-1:0]         cm_go,
  // P2 MMIO store response
  input  logic                  mm_done,
  input  logic [SQW-1:0]        mm_idx,
  // P5 write-back / SC verdict
  input  logic [SQ-1:0]         wb_go_s,
  input  logic [SQ-1:0]         sc_go,
  input  logic                  rsv_valid,
  input  logic [PA_BITS-1:0]    rsv_addr,
  // P6 / P8 STD / STA / Cycle-2 DTLB
  input  lp_std_t               sdw [NSD],
  input  lp_agu_st_t            ags [NST],
  input  logic [NST-1:0]        s2_alive,
  input  logic [SQW-1:0]        s2_stq [NST],
  input  logic [NST-1:0]        tl_s_miss,
  input  lp_tl_t                tl_s [NST],
  // P10 (NDIS_ST=4 active store ports)
  input  logic [SQ-1:0]         al_v,
  input  logic [SQ*NDIS_ST-1:0] al_slot,
  input  lp_dis_st_t            dis_st [NDIS_ST],
  // P13 / P14
  input  logic [SQ-1:0]         dr_mmio,
  input  logic [SQ-1:0]         srp_take,
  // lp_amo active STQ entry mask & post-ALU store-data writeback
  input  logic [SQ-1:0]         amo_stq_mask,
  input  logic                  amo_stq_wr_v,
  input  logic [XLEN_BITS-1:0]  amo_stq_wr_data,
  // views
  output lp_stq_t               sq [SQ],
  output lp_stq_nc_t            sq_nc,
  output lp_sta_info_t          vw [SQ],
  output logic [SQ-1:0]         trp_v,
  output logic [SQ-1:0]         d_elig,
  output logic [SQ-1:0]         sd_acc,
  output logic [NST-1:0]        sa_acc,
  output logic [S3A_PPN_HW-1:0]  sq_ppn_h  [SQ],
  output logic [S3A_PPN_HW-1:0]  sq_va_h6  [SQ],
  output logic [S3A_PPN_H5W-1:0] sq_ppn_h5 [SQ]
);

  logic [NST-1:0]         sa_acc_e [SQ];
  // W4-5 + Scheme A: pre-decode 64b one-hot s2_stq_oh[k] & shared STA/DTLB hashes once per port
  logic [SQ-1:0]          s2_stq_oh [NST];
  logic [S3A_PPN_HW-1:0]  sta_va_h6 [NST];
  logic [S3A_PPN_HW-1:0]  tl_ppn_h6 [NST];
  logic [S3A_PPN_H5W-1:0] tl_ppn_h5 [NST];

  always_comb begin
    sa_acc = '0;
    for (int j = 0; j < SQ; j++) sa_acc = sa_acc | sa_acc_e[j];
    for (int k = 0; k < NST; k++) begin
      s2_stq_oh[k] = '0;
      if (s2_alive[k]) s2_stq_oh[k][s2_stq[k]] = 1'b1;
      sta_va_h6[k] = s3a_ppn_h6(ags[k].vaddr[35:12]);
      tl_ppn_h6[k] = s3a_ppn_h6(tl_s[k].paddr[PA_BITS-1:12]);
      tl_ppn_h5[k] = s3a_ppn_h5(tl_s[k].paddr[PA_BITS-1:12]);
    end
  end

  // Track 5B: 1-entry oldest-wins non-canonical Sv39 VA sidecar for STQ[64] (flat parallel 4-way oldest pick)
  lp_stq_nc_t nc_q, nc_d;
  assign sq_nc = nc_q;

  always_comb begin
    logic [NST:0]          cand_v;
    logic [SQW-1:0]        cand_idx [NST+1];
    logic [XLEN_BITS-1:39] cand_ext [NST+1];
    logic [SQW-1:0]        cand_age [NST+1];
    logic [NST:0]          win_oh;
    logic                  old_overwritten;

    old_overwritten = 1'b0;
    for (int p = 0; p < NST; p++) begin
      if (sa_acc[p] && (ags[p].stq == nc_q.idx)) old_overwritten = 1'b1;
    end
    cand_v[0]   = nc_q.v && !al_v[nc_q.idx] && alive_w[nc_q.idx] && !old_overwritten;
    cand_idx[0] = nc_q.idx;
    cand_ext[0] = nc_q.ext;
    cand_age[0] = nc_q.idx - stq_head;

    for (int p = 0; p < NST; p++) begin
      logic [XLEN_BITS-1:39] p_ext;
      p_ext           = ags[p].vaddr[XLEN_BITS-1:39];
      cand_v[p + 1]   = sa_acc[p] && (p_ext != {25{ags[p].vaddr[38]}});
      cand_idx[p + 1] = ags[p].stq;
      cand_ext[p + 1] = p_ext;
      cand_age[p + 1] = ags[p].stq - stq_head;
    end

    for (int i = 0; i <= NST; i++) begin
      logic beaten;
      beaten = 1'b0;
      for (int j = 0; j <= NST; j++) begin
        if (j != i) begin
          if (cand_v[j] && ((cand_age[j] < cand_age[i]) || ((cand_age[j] == cand_age[i]) && (j > i))))
            beaten = 1'b1;
        end
      end
      win_oh[i] = cand_v[i] & !beaten;
    end

    nc_d = '0;
    for (int i = 0; i <= NST; i++) begin
      if (win_oh[i]) begin
        nc_d.v   = 1'b1;
        nc_d.idx = cand_idx[i];
        nc_d.ext = cand_ext[i];
      end
    end
  end

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      nc_q <= '0;
    end else begin
      nc_q <= nc_d;
    end
  end

  for (genvar j = 0; j < SQ; j++) begin : g_e
    logic [NST-1:0] tl_tgt, tl_tgt_oh;
    lp_dis_st_t     al_d;

    always_comb begin
      for (int k = 0; k < NST; k++) tl_tgt[k] = s2_stq_oh[k][j];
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

    lp_stq_ent #(.IDX(j), .USE_EXT_SIDECAR(USE_EXT_SIDECAR), .USE_PRE_HASH(1'b1)) u_ent (
      .clk(clk), .rst_n(rst_n), .rb_flush(rb_flush),
      .cm_go(cm_go[j]), .mm_done(mm_done && mm_idx == SQW'(j)),
      .wb_go(wb_go_s[j]), .sc_go(sc_go[j]), .rsv_valid(rsv_valid), .rsv_addr(rsv_addr),
      .sdw(sdw), .sta(ags),
      .amo_mask(amo_stq_mask[j]), .amo_wr_v(amo_stq_wr_v && amo_stq_mask[j]), .amo_wr_data(amo_stq_wr_data),
      .sd_acc(sd_acc[j]), .sa_acc(sa_acc_e[j]),
      .tl_tgt(tl_tgt_oh), .tl_miss(tl_s_miss), .tl(tl_s),
      .sta_va_h6_in(sta_va_h6), .tl_ppn_h6_in(tl_ppn_h6), .tl_ppn_h5_in(tl_ppn_h5),
      .al_v(al_v[j]), .al_d(al_d),
      .win13(win13[j]), .dr_mmio(dr_mmio[j]),
      .d_elig(d_elig[j]),
      .srp_take(srp_take[j]),
      .q_o(sq[j]), .vw(vw[j]),
      .trp_v(trp_v[j]),
      .ppn_h6_o(sq_ppn_h[j]), .va_h6_o(sq_va_h6[j]), .ppn_h5_o(sq_ppn_h5[j])
    );
  end

`ifndef SYNTHESIS
  // Track 5B SVA: verify exact 64b VA reconstruction for every alive STQ entry (while <= STQ_NC_N non-canon active)
  logic [XLEN_BITS-1:39] dbg_ext_q [SQ];
  always_ff @(posedge clk) begin
    for (int j = 0; j < SQ; j++) begin
      if (al_v[j]) begin
        dbg_ext_q[j] <= '0;
      end else begin
        for (int p = 0; p < NST; p++) begin
          if (sa_acc_e[j][p]) dbg_ext_q[j] <= ags[p].vaddr[XLEN_BITS-1:39];
        end
      end
    end
  end
  logic dbg_va_ok;
  always_comb begin
    logic           has_nc;
    logic [SQW-1:0] oldest_nc_idx, oldest_nc_age, j_age;
    has_nc        = 1'b0;
    oldest_nc_idx = '0;
    oldest_nc_age = '1;
    j_age         = '0;
    dbg_va_ok     = 1'b1;
    for (int j = 0; j < SQ; j++) begin
      if (alive_w[j] && sq[j].va_v && sq[j].vaddr[39]) begin
        j_age = SQW'(j) - stq_head;
        if (!has_nc || (j_age < oldest_nc_age)) begin
          has_nc        = 1'b1;
          oldest_nc_idx = SQW'(j);
          oldest_nc_age = j_age;
        end
      end
    end
    if (USE_EXT_SIDECAR) begin
      for (int j = 0; j < SQ; j++) begin
        if (alive_w[j] && sq[j].va_v && (!sq[j].vaddr[39] || (has_nc && (SQW'(j) == oldest_nc_idx)))) begin
          if (stq_unpack_va(sq[j].vaddr[40:0], SQW'(j), nc_q) !== {dbg_ext_q[j], sq[j].vaddr[38:0]})
            dbg_va_ok = 1'b0;
        end
      end
    end
  end
  assert property (@(posedge clk) disable iff (!rst_n) dbg_va_ok);
`endif

endmodule

`default_nettype wire
