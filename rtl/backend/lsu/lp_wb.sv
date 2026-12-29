// Ref: back-end/Lsu/RealLsuPipe.cpp  RealLsu (comb_lsu2exe_p: direct completions > STA / SC write-back > WBP loads,
`default_nettype none

// Write-back ports of the staged LSU (V2 decoupled WBP + 1-cycle pre-registered lowest-priority SC):
//   Load port p carries, in priority order: L3 direct completion on port p (`wbd_v[p]`), then up to NWBP WBP loads
//   (`wbp_vec`, lowest LDQ index first, parallel 64->NWBP pick), then at most one pre-registered SC result
//   (`sc_req_v_q`). WBP wake-up reads `wp_acc` / `wp_oh` in parallel with `wb_go` and `wb_dest` / `wb_result`.
//   STA completions: oldest NST stores with `wbp`.
module lp_wb
  import ttg_cfg_pkg::*;
  import lp_pkg::*;
#(
  parameter bit USE_EXT_SIDECAR = 1'b0,
  parameter bit USE_PRE_L3_FP   = 1'b0,
  parameter bit USE_WBD_BUSY    = 1'b0,
  parameter bit USE_PRE_WBP_CLS = 1'b0,
  parameter bit INT_WB_CAP2     = 1'b0,
  localparam int NCLS           = INT_WB_CAP2 ? (FPRF_WR_BANK_NUM + PRF_BANK_NUM + 1) : (FPRF_WR_BANK_NUM + 1)
) (
  input  logic                clk,
  input  logic                rst_n,
  input  logic                flush,
  input  logic                mispred,
  input  logic [NLD-1:0]      wbd_v,
  input  logic [LQW-1:0]      wbd_idx [NLD],
  /* verilator lint_off UNUSEDSIGNAL */  // wbd_hasdata is checked by SVA only (W5-2 removes dead extract_data)
  input  logic [NLD-1:0]      wbd_hasdata,
  /* verilator lint_on UNUSEDSIGNAL */
  input  logic [XLEN_BITS-1:0]         wbd_data [NLD],
  input  lp_ldq_t             ldq_q [LQ],
  input  logic [XLEN_BITS-1:0]         ldq_res [LQ],
  /* verilator lint_off UNUSEDSIGNAL */  // wbp_vec is checked by SVA when USE_PRE_WBP_CLS=1
  input  logic [LQ-1:0]       wbp_vec,
  /* verilator lint_on UNUSEDSIGNAL */
  input  lp_stq_t             sq [SQ],
  input  logic [SQ-1:0]       alive_w,
  input  logic [SQ-1:0]       head_ge_q,
  input  logic                rsv_valid,
  input  logic [PA_BITS-1:0]  rsv_addr,
  // EXP-121: pure-FF FPU FP writes completing this cycle per write bank (for bank-aware WBP 2-pick)
`ifdef VERILATOR
  input  logic [FPRF_WR_BANK_NUM-1:0][1:0] fpu_due_now_bank = '0,
  input  logic [PRF_BANK_NUM-1:0]          f2i_due_now_bank = '0,
  input  lp_stq_nc_t                       sq_nc = '0,
  input  logic [NLD-1:0]                   l3_is_fp = '0,
  input  logic [NLD-1:0]                   l3_is_int = '0,
  input  logic [1:0]                       l3_fp_bank [NLD] = '{default: '0},
  input  logic [PRFW-1:0]                  l3_dest_in [NLD] = '{default: '0},
  input  logic [NLD-1:0]                   l3_dest_en_in = '0,
  input  logic [NLD-1:0]                   wbd_busy = '0,
  input  logic [NCLS-1:0][LQ-1:0]          wbp_cls_in = '0,
`else
  input  logic [FPRF_WR_BANK_NUM-1:0][1:0] fpu_due_now_bank,
  input  logic [PRF_BANK_NUM-1:0]          f2i_due_now_bank,
  input  lp_stq_nc_t                       sq_nc,
  input  logic [NLD-1:0]                   l3_is_fp,
  input  logic [NLD-1:0]                   l3_is_int,
  input  logic [1:0]                       l3_fp_bank [NLD],
  input  logic [PRFW-1:0]                  l3_dest_in [NLD],
  input  logic [NLD-1:0]                   l3_dest_en_in,
  input  logic [NLD-1:0]                   wbd_busy,
  input  logic [NCLS-1:0][LQ-1:0]          wbp_cls_in,
`endif
  // Post-STQ lp_amo writeback (shares lowest-priority SC load WB slot; mutually exclusive with sc_req_live)
  input  logic                amo_wb_v,
  input  logic [SQW-1:0]      amo_wb_stq,
  input  logic                amo_wb_pf,
  input  logic                amo_wb_ma,
  input  logic                amo_wb_dest_en,
  input  logic [PRFW-1:0]     amo_wb_dest,
  input  logic [ROBW-1:0]     amo_wb_rob,
  input  logic                amo_wb_rob_flag,
  input  logic [XLEN_BITS-1:0] amo_wb_vaddr,
  input  logic [XLEN_BITS-1:0] amo_wb_old,
  output logic                amo_wb_fire,
  output logic [LQ-1:0]       wb_go,               // RQ entries written back this cycle (freed)
  output logic [SQ-1:0]       wb_go_s,             // STQ entries whose STA / SC completion is sent
  output logic [SQ-1:0]       sc_go,
  output logic [NWBP-1:0]     wp_acc,              // accepted WBP picks (to lp_wake for direct one-hot wake-up)
  output logic [LQ-1:0]       wp_oh [NWBP],
  output logic [PRFW-1:0]     wp_wk_dest [NWBP],   // W10-T2: fast class-pre-muxed WBP wake dest (bypasses wp_oh 24:1)
  output logic [NWBP-1:0]     wp_wk_en,            // W10-T2: fast class-pre-muxed WBP wake elig
  // load write-back ports
  output logic [NLD-1:0]      wb_valid,
  output logic [XLEN_BITS-1:0]         wb_diag [NLD],
  output logic [XLEN_BITS-1:0]         wb_result [NLD],
  output logic [PRFW-1:0]     wb_dest [NLD],
  output logic [ROBW-1:0]     wb_rob [NLD],
  output logic [NLD-1:0]      wb_rob_flag,
  output logic [NLD-1:0]      wb_dest_en,
  output logic [NLD-1:0]      wb_pf_load,
  output logic [NLD-1:0]      wb_pf_store,
  output logic [NLD-1:0]      wb_ma_load,
  output logic [NLD-1:0]      wb_ma_store,
  output logic [NLD-1:0]      wb_isw,              // word load (lw / lwu / flw): flw data is NaN-boxed
  output logic [NLD-1:0]      wb_ish,              // halfword load (lh / lhu / flh): flh data is NaN-boxed
  // STA write-back ports
  output logic [NST-1:0]      sta_valid,
  output logic [XLEN_BITS-1:0]         sta_vaddr [NST],
  output logic [ROBW-1:0]     sta_rob [NST],
  output logic [NST-1:0]      sta_rob_flag,
  output logic [NST-1:0]      sta_pf,
  output logic [NST-1:0]      sta_ma,
  // LR/SC reservation effects (in order: direct LR arms, SC clears, WBP LR arms)
  output logic                lr1_v,
  output logic [PA_BITS-1:0]  lr1_addr,
  output logic [ROBW-1:0]     lr1_rob_idx,
  output logic                lr1_rob_flag,
  output logic                sc_clr,
  output logic                lr2_v,
  output logic [PA_BITS-1:0]  lr2_addr,
  output logic [ROBW-1:0]     lr2_rob_idx,
  output logic                lr2_rob_flag
);

  localparam int NF_W = $clog2(NLD + 1);
  localparam int WC_W = $clog2(NWBP + 1);

  // ---- picks: SC / STA in age order via head_ge_q hi/lo split, free ports (~wbd_v), WBP loads (64->NWBP) ----
  logic [SQ-1:0]  sc_vec, st_vec, sc_live, st_live, sc_hi, sc_lo, st_hi, st_lo;
  /* verilator lint_off UNUSEDSIGNAL */
  logic [1:0]     fr_ix [NLD];
  /* verilator lint_on UNUSEDSIGNAL */
  logic [SQ-1:0]  sc_hi_oh, sc_lo_oh, sc_oh_unrot;
  logic           sc_hi_v, sc_lo_v, sc_any_v;
  logic [SQW-1:0] sc_idx_unrot;
  logic [SQ-1:0]  st_wb_go_vec;
  logic [LQ-1:0]  wp_oh_w [NWBP];
  logic [NWBP-1:0] wp_pv, wp_acc_w;
  logic [NLD-1:0] free1;
  logic [NF_W-1:0] nfree_l3;
  logic [NLD-1:0] fr_oh [NLD];
  logic [NLD-1:0] fr_pv;
  logic [WC_W-1:0] wp_cnt;

  // Parallel hi/lo split on registered head_ge_q (eliminates both 64-bit rotr64 and rotl64 barrel shifters)
  always_comb begin
    for (int j = 0; j < SQ; j++) begin
      sc_vec[j] = sq[j].wbp && sq[j].lrsc;
      st_vec[j] = sq[j].wbp && !sq[j].lrsc;
    end
    free1   = USE_WBD_BUSY ? ~wbd_busy : ~wbd_v;
    sc_live = sc_vec & alive_w;
    st_live = st_vec & alive_w;
    sc_hi   = sc_live & head_ge_q;
    sc_lo   = sc_live & ~head_ge_q;
    st_hi   = st_live & head_ge_q;
    st_lo   = st_live & ~head_ge_q;
  end
  ttg_first_set #(.N(SQ))       u_sc_hi (.req(sc_hi),  .onehot(sc_hi_oh), .any(sc_hi_v));
  ttg_first_set #(.N(SQ))       u_sc_lo (.req(sc_lo),  .onehot(sc_lo_oh), .any(sc_lo_v));
  assign sc_any_v    = sc_hi_v || sc_lo_v;
  assign sc_oh_unrot = sc_hi_v ? sc_hi_oh : sc_lo_oh;
  ttg_onehot_to_idx #(.N(SQ))   u_sc_ix (.onehot(sc_oh_unrot), .idx(sc_idx_unrot));
  lp_pickn #(.N(NLD), .K(NLD))  u_fr    (.vec(free1),  .onehot(fr_oh),    .idx(fr_ix),    .v(fr_pv));
  ttg_popcount #(.N(NLD), .CW(NF_W))  u_nf  (.bits(free1),    .count(nfree_l3));

  // Wave 9 T1 + v4a_2p2_lsu2: parallel first_2_set WBP picker (5-class legacy or 9-class FP_b0..3 + INT_b0..3 + OTHER)
  // at t=0 from pure-FF wbp_cls_in, paired with pure-FF pre-registered l3_is_fp/l3_is_int/l3_fp_bank 2-gate LUT.
  logic [NLD-1:0]               l3_fp_p;
  /* verilator lint_off UNUSEDSIGNAL */ // waiver: unused when INT_WB_CAP2 == 0
  logic [NLD-1:0]               l3_int_p;
  logic [PRF_BANK_NUM-1:0]      int_rem_ge1, int_rem_ge2;
  /* verilator lint_on UNUSEDSIGNAL */
  logic [1:0]                   l3_bank_p [NLD];
  logic [FPRF_WR_BANK_NUM-1:0]  rem_ge1, rem_ge2;
  logic [LQ-1:0]                cls_vec [NCLS];
  logic [NCLS-1:0]              cls_v1, cls_v2;
  logic [LQ-1:0]                cls_oh1 [NCLS], cls_oh2 [NCLS];
  logic [LQW-1:0]               cls_ix1 [NCLS], cls_ix2 [NCLS];
  logic [NCLS-1:0][2:0]         cls_gv1, cls_gv2;
  logic [NCLS-1:0][2:0][7:0]    cls_goh1, cls_goh2;
  logic [NCLS-1:0][NCLS-1:0]    lt11, lt21, lt12, w1_if_k;
  logic [NCLS-1:0]              elig0, elig2_cap, win0, win1_from1, win1_from2, w1_v_if_k;
  logic [LQ-1:0]                wp_oh0, wp_oh1;
  logic                         wp_pv0, wp_pv1;

  if (!USE_WBD_BUSY) begin : g_unused_wbd_busy
    logic unused_wbd_busy;
    assign unused_wbd_busy = ^wbd_busy;
  end

  if (!USE_PRE_L3_FP) begin : g_unused_pre_l3
    logic unused_pre_l3;
    always_comb begin
      unused_pre_l3 = (^l3_is_fp) ^ (^l3_is_int) ^ (^l3_dest_en_in);
      for (int p = 0; p < NLD; p++) unused_pre_l3 = unused_pre_l3 ^ (^l3_fp_bank[p]) ^ (^l3_dest_in[p]);
    end
  end
  if (!INT_WB_CAP2) begin : g_unused_f2i_due
    logic unused_f2i_due;
    assign unused_f2i_due = (^f2i_due_now_bank) ^ (^l3_is_int);
  end
  if (!USE_PRE_WBP_CLS) begin : g_unused_pre_wbp_cls
    logic unused_pre_wc;
    assign unused_pre_wc = ^wbp_cls_in;
  end

  always_comb begin
    for (int p = 0; p < NLD; p++) begin
      l3_fp_p[p]   = USE_PRE_L3_FP ? l3_is_fp[p]
                                   : (!ldq_q[wbd_idx[p]].pf && !ldq_q[wbd_idx[p]].ma &&
                                      (ldq_q[wbd_idx[p]].dest_preg >= PRFW'(FP_TAG_BASE)));
      l3_int_p[p]  = USE_PRE_L3_FP ? l3_is_int[p]
                                   : (!ldq_q[wbd_idx[p]].pf && !ldq_q[wbd_idx[p]].ma &&
                                      (ldq_q[wbd_idx[p]].dest_preg != PRFW'(0)) &&
                                      (ldq_q[wbd_idx[p]].dest_preg < PRFW'(PRF_NUM)));
      l3_bank_p[p] = USE_PRE_L3_FP ? l3_fp_bank[p] : ldq_q[wbd_idx[p]].dest_preg[1:0];
    end
    for (int b = 0; b < FPRF_WR_BANK_NUM; b++) begin
      logic [NLD-1:0] h;
      logic           l3_zero, l3_le1;
      for (int p = 0; p < NLD; p++) begin
        h[p] = wbd_v[p] && l3_fp_p[p] && (l3_bank_p[p] == 2'(b));
      end
      l3_zero = ~(|h);
      if (NLD == 4) begin
        l3_le1 = ~((h[0] & h[1]) | (h[0] & h[2]) | (h[0] & h[3]) |
                   (h[1] & h[2]) | (h[1] & h[3]) | (h[2] & h[3]));
      end else begin
        logic [2:0] cnt_h;
        cnt_h = 3'd0;
        for (int p = 0; p < NLD; p++) cnt_h = cnt_h + 3'(h[p]);
        l3_le1 = (cnt_h <= 3'd1);
      end
      // FPRF_WR_BANK_PORTS == 2: exact 2-gate LUTs for rem >= 2 and rem >= 1
      rem_ge2[b] = (fpu_due_now_bank[b] == 2'd0) && l3_zero;
      rem_ge1[b] = ((fpu_due_now_bank[b] == 2'd0) && l3_le1) ||
                   ((fpu_due_now_bank[b] == 2'd1) && l3_zero);
    end
    for (int b = 0; b < PRF_BANK_NUM; b++) begin
      logic [NLD-1:0] hi;
      logic           l3_izero, l3_ile1;
      for (int p = 0; p < NLD; p++) begin
        hi[p] = wbd_v[p] && l3_int_p[p] && (l3_bank_p[p] == 2'(b));
      end
      l3_izero = ~(|hi);
      if (NLD == 4) begin
        l3_ile1 = ~((hi[0] & hi[1]) | (hi[0] & hi[2]) | (hi[0] & hi[3]) |
                    (hi[1] & hi[2]) | (hi[1] & hi[3]) | (hi[2] & hi[3]));
      end else begin
        logic [2:0] cnt_hi;
        cnt_hi = 3'd0;
        for (int p = 0; p < NLD; p++) cnt_hi = cnt_hi + 3'(hi[p]);
        l3_ile1 = (cnt_hi <= 3'd1);
      end
      // v4a_2p2_lsu2: INT LSU+F2I cap == 2 per bank, f2i_due_now_bank[b] in {0, 1}
      int_rem_ge2[b] = !f2i_due_now_bank[b] && l3_izero;
      int_rem_ge1[b] = (!f2i_due_now_bank[b] && l3_ile1) || (f2i_due_now_bank[b] && l3_izero);
    end
    if (USE_PRE_WBP_CLS) begin
      for (int c = 0; c < NCLS; c++) cls_vec[c] = wbp_cls_in[c];
    end else begin
      for (int c = 0; c < NCLS; c++) cls_vec[c] = '0;
      for (int e = 0; e < LQ; e++) begin
        logic       is_fp_e, is_int_e;
        logic [1:0] bank_e;
        is_fp_e  = !ldq_q[e].pf && !ldq_q[e].ma && (ldq_q[e].dest_preg >= PRFW'(FP_TAG_BASE));
        is_int_e = !ldq_q[e].pf && !ldq_q[e].ma && (ldq_q[e].dest_preg != PRFW'(0)) &&
                   (ldq_q[e].dest_preg < PRFW'(PRF_NUM));
        bank_e   = ldq_q[e].dest_preg[1:0];
        for (int b = 0; b < FPRF_WR_BANK_NUM; b++) begin
          cls_vec[b][e] = wbp_vec[e] && is_fp_e && (bank_e == 2'(b));
        end
        if (INT_WB_CAP2) begin
          for (int b = 0; b < PRF_BANK_NUM; b++) begin
            cls_vec[FPRF_WR_BANK_NUM + b][e] = wbp_vec[e] && is_int_e && (bank_e == 2'(b));
          end
          cls_vec[NCLS - 1][e] = wbp_vec[e] && !is_fp_e && !is_int_e;
        end else begin
          cls_vec[NCLS - 1][e] = wbp_vec[e] && !is_fp_e;
        end
      end
    end
  end

  // Parallel 24->2 (first, second) picker per class at t=0 (3x8 nibble tree when LQ==24, ~5 gates total)
  for (genvar c = 0; c < NCLS; c++) begin : g_cls_p2
    if (LQ == 24) begin : g_24
      always_comb begin
        logic [2:0]      gv1, gv2;
        logic [2:0][7:0] goh1, goh2;
        logic [2:0][2:0] gix1, gix2;
        for (int g = 0; g < 3; g++) begin
          logic [7:0] x;
          logic [3:0] lo, hi, lo1, lo2, hi1, hi2;
          logic       lo_v1, lo_v2, hi_v1, hi_v2;
          logic [7:0] oh1_g, oh2_g;
          x  = cls_vec[c][g*8 +: 8];
          lo = x[3:0];
          hi = x[7:4];
          lo_v1  = |lo;
          lo_v2  = (lo[0] & (|lo[3:1])) | (lo[1] & (|lo[3:2])) | (lo[2] & lo[3]);
          lo1[0] = lo[0];
          lo1[1] = lo[1] & !lo[0];
          lo1[2] = lo[2] & !lo[1] & !lo[0];
          lo1[3] = lo[3] & !lo[2] & !lo[1] & !lo[0];
          lo2[0] = 1'b0;
          lo2[1] = lo[1] & lo[0];
          lo2[2] = lo[2] & (lo[0] ^ lo[1]);
          lo2[3] = lo[3] & ((lo[0] & !lo[1] & !lo[2]) | (!lo[0] & lo[1] & !lo[2]) | (!lo[0] & !lo[1] & lo[2]));

          hi_v1  = |hi;
          hi_v2  = (hi[0] & (|hi[3:1])) | (hi[1] & (|hi[3:2])) | (hi[2] & hi[3]);
          hi1[0] = hi[0];
          hi1[1] = hi[1] & !hi[0];
          hi1[2] = hi[2] & !hi[1] & !hi[0];
          hi1[3] = hi[3] & !hi[2] & !hi[1] & !hi[0];
          hi2[0] = 1'b0;
          hi2[1] = hi[1] & hi[0];
          hi2[2] = hi[2] & (hi[0] ^ hi[1]);
          hi2[3] = hi[3] & ((hi[0] & !hi[1] & !hi[2]) | (!hi[0] & hi[1] & !hi[2]) | (!hi[0] & !hi[1] & hi[2]));

          gv1[g]  = lo_v1 | hi_v1;
          gv2[g]  = lo_v2 | (lo_v1 & hi_v1) | hi_v2;
          oh1_g   = lo_v1 ? {4'd0, lo1} : {hi1, 4'd0};
          oh2_g   = lo_v2 ? {4'd0, lo2} : (lo_v1 ? {hi1, 4'd0} : {hi2, 4'd0});
          goh1[g] = oh1_g;
          goh2[g] = oh2_g;
          gix1[g] = {|(oh1_g & 8'hF0), |(oh1_g & 8'hCC), |(oh1_g & 8'hAA)};
          gix2[g] = {|(oh2_g & 8'hF0), |(oh2_g & 8'hCC), |(oh2_g & 8'hAA)};
        end
        cls_gv1[c]  = gv1;
        cls_gv2[c]  = gv2;
        cls_goh1[c] = goh1;
        cls_goh2[c] = goh2;
        cls_v1[c]   = |gv1;
        cls_v2[c]   = gv2[0] | (gv1[0] & (gv1[1] | gv1[2])) | gv2[1] | (gv1[1] & gv1[2]) | gv2[2];
        cls_oh1[c]  = gv1[0] ? {16'd0, goh1[0]} : (gv1[1] ? {8'd0, goh1[1], 8'd0} : {goh1[2], 16'd0});
        cls_ix1[c]  = gv1[0] ? {2'd0, gix1[0]}  : (gv1[1] ? {2'd1, gix1[1]}       : {2'd2, gix1[2]});
        if (gv2[0]) begin
          cls_oh2[c] = {16'd0, goh2[0]};
          cls_ix2[c] = {2'd0, gix2[0]};
        end else if (gv1[0]) begin
          cls_oh2[c] = gv1[1] ? {8'd0, goh1[1], 8'd0} : {goh1[2], 16'd0};
          cls_ix2[c] = gv1[1] ? {2'd1, gix1[1]}       : {2'd2, gix1[2]};
        end else if (gv2[1]) begin
          cls_oh2[c] = {8'd0, goh2[1], 8'd0};
          cls_ix2[c] = {2'd1, gix2[1]};
        end else if (gv1[1]) begin
          cls_oh2[c] = {goh1[2], 16'd0};
          cls_ix2[c] = {2'd2, gix1[2]};
        end else begin
          cls_oh2[c] = {goh2[2], 16'd0};
          cls_ix2[c] = {2'd2, gix2[2]};
        end
      end
    end else begin : g_gen
      logic [LQ-1:0]  oh1_g, oh2_g, rem_g;
      logic           v1_g, v2_g;
      logic [LQW-1:0] ix1_g, ix2_g;
      ttg_first_set #(.N(LQ))     u_f1 (.req(cls_vec[c]), .onehot(oh1_g), .any(v1_g));
      assign rem_g = cls_vec[c] & ~oh1_g;
      ttg_first_set #(.N(LQ))     u_f2 (.req(rem_g),      .onehot(oh2_g), .any(v2_g));
      ttg_onehot_to_idx #(.N(LQ)) u_i1 (.onehot(oh1_g),   .idx(ix1_g));
      ttg_onehot_to_idx #(.N(LQ)) u_i2 (.onehot(oh2_g),   .idx(ix2_g));
      assign cls_gv1[c]  = '0;
      assign cls_gv2[c]  = '0;
      assign cls_goh1[c] = '0;
      assign cls_goh2[c] = '0;
      assign cls_v1[c]   = v1_g;
      assign cls_v2[c]   = v2_g;
      assign cls_oh1[c]  = oh1_g;
      assign cls_oh2[c]  = oh2_g;
      assign cls_ix1[c]  = ix1_g;
      assign cls_ix2[c]  = ix2_g;
    end
  end

  // W10-T2: Parallel 3x8 pre-mux of narrow (dest_preg, dest_en) AND fast 71-bit WB result payload per class at t=0
  // (runs directly off 8-bit group one-hots goh1/goh2 in parallel with 5x5 lt11/lt12/lt21 + win0 tournament!).
  typedef struct packed {
    logic [XLEN_BITS-1:0] res;
    logic [2:0]           func3;
    logic [OW-1:0]        raw_off;
    logic                 res_raw;
  } lp_wb_res_t;
  localparam int WBRW = $bits(lp_wb_res_t);

  logic [WBRW-1:0]      ldq_res_fp  [LQ];
  logic [WBRW-1:0]      ldq_res_int [LQ];
  logic [PRFW-1:0]      cls_dest1   [NCLS], cls_dest2 [NCLS];
  logic [NCLS-1:0]      cls_de1, cls_de2;
  logic [XLEN_BITS-1:0] cls_val1    [NCLS], cls_val2  [NCLS];
  logic [NCLS-1:0]      cls_isw1, cls_isw2, cls_ish1, cls_ish2;

  always_comb begin
    for (int e = 0; e < LQ; e++) begin
      lp_wb_res_t rf_e, ri_e;
      logic       flt_e;
      flt_e = ldq_q[e].pf || ldq_q[e].ma;
      rf_e  = '{res: ldq_res[e],
                func3: ldq_q[e].func3,
                raw_off: ldq_q[e].rwait[OW-1:0],
                res_raw: ldq_q[e].res_raw};
      ri_e  = '{res: flt_e ? ldq_q[e].vaddr : ldq_res[e],
                func3: ldq_q[e].func3,
                raw_off: ldq_q[e].rwait[OW-1:0],
                res_raw: flt_e ? 1'b0 : ldq_q[e].res_raw};
      ldq_res_fp[e]  = WBRW'(rf_e);
      ldq_res_int[e] = WBRW'(ri_e);
    end
  end

  for (genvar c = 0; c < NCLS; c++) begin : g_cls_pay
    if (LQ == 24) begin : g_pay24
      logic [WBRW-1:0] gr1 [3], gr2 [3];
      for (genvar g = 0; g < 3; g++) begin : g_grp
        logic [WBRW-1:0] g_vec [8];
        always_comb begin
          for (int i = 0; i < 8; i++) begin
            g_vec[i] = (c < NCLS - 1) ? ldq_res_fp[g*8 + i] : ldq_res_int[g*8 + i];
          end
        end
        ttg_onehot_mux #(.N(8), .W(WBRW)) u_gr1 (.sel(cls_goh1[c][g]), .data(g_vec), .out(gr1[g]));
        ttg_onehot_mux #(.N(8), .W(WBRW)) u_gr2 (.sel(cls_goh2[c][g]), .data(g_vec), .out(gr2[g]));
      end
      always_comb begin
        logic [2:0]      gv1, gv2;
        logic            s1_0, s1_1, s1_2;
        logic            s2_g0_2, s2_g1_1, s2_g1_2, s2_g2_1, s2_g2_2;
        logic [WBRW-1:0] r1_bits, r2_bits;
        lp_wb_res_t      r1_e, r2_e;
        gv1     = cls_gv1[c];
        gv2     = cls_gv2[c];
        s1_0    = gv1[0];
        s1_1    = !gv1[0] & gv1[1];
        s1_2    = !gv1[0] & !gv1[1] & gv1[2];
        s2_g0_2 = gv2[0];
        s2_g1_1 = !gv2[0] & gv1[0] & gv1[1];
        s2_g1_2 = !gv1[0] & gv2[1];
        s2_g2_1 = ((!gv2[0] & gv1[0] & !gv1[1]) | (!gv1[0] & !gv2[1] & gv1[1])) & gv1[2];
        s2_g2_2 = !gv1[0] & !gv1[1] & gv2[2];

        r1_bits     = ({WBRW{s1_0}} & gr1[0]) | ({WBRW{s1_1}} & gr1[1]) | ({WBRW{s1_2}} & gr1[2]);
        r2_bits     = ({WBRW{s2_g0_2}} & gr2[0]) | ({WBRW{s2_g1_1}} & gr1[1]) | ({WBRW{s2_g1_2}} & gr2[1]) |
                      ({WBRW{s2_g2_1}} & gr1[2]) | ({WBRW{s2_g2_2}} & gr2[2]);
        r1_e        = lp_wb_res_t'(r1_bits);
        r2_e        = lp_wb_res_t'(r2_bits);
        cls_val1[c] = r1_e.res_raw ? extract_data(r1_e.res, r1_e.raw_off, r1_e.func3) : r1_e.res;
        cls_val2[c] = r2_e.res_raw ? extract_data(r2_e.res, r2_e.raw_off, r2_e.func3) : r2_e.res;
        cls_isw1[c] = (r1_e.func3[1:0] == 2'd2);
        cls_isw2[c] = (r2_e.func3[1:0] == 2'd2);
        cls_ish1[c] = (r1_e.func3[1:0] == 2'd1);
        cls_ish2[c] = (r2_e.func3[1:0] == 2'd1);
      end
    end else begin : g_pay_gen
      logic [WBRW-1:0] r1_bits, r2_bits;
      if (c < NCLS - 1) begin : g_fp
        ttg_onehot_mux #(.N(LQ), .W(WBRW)) u_r1 (.sel(cls_oh1[c]), .data(ldq_res_fp), .out(r1_bits));
        ttg_onehot_mux #(.N(LQ), .W(WBRW)) u_r2 (.sel(cls_oh2[c]), .data(ldq_res_fp), .out(r2_bits));
      end else begin : g_int
        ttg_onehot_mux #(.N(LQ), .W(WBRW)) u_r1 (.sel(cls_oh1[c]), .data(ldq_res_int), .out(r1_bits));
        ttg_onehot_mux #(.N(LQ), .W(WBRW)) u_r2 (.sel(cls_oh2[c]), .data(ldq_res_int), .out(r2_bits));
      end
      always_comb begin
        lp_wb_res_t r1_e, r2_e;
        r1_e        = lp_wb_res_t'(r1_bits);
        r2_e        = lp_wb_res_t'(r2_bits);
        cls_val1[c] = r1_e.res_raw ? extract_data(r1_e.res, r1_e.raw_off, r1_e.func3) : r1_e.res;
        cls_val2[c] = r2_e.res_raw ? extract_data(r2_e.res, r2_e.raw_off, r2_e.func3) : r2_e.res;
        cls_isw1[c] = (r1_e.func3[1:0] == 2'd2);
        cls_isw2[c] = (r2_e.func3[1:0] == 2'd2);
        cls_ish1[c] = (r1_e.func3[1:0] == 2'd1);
        cls_ish2[c] = (r2_e.func3[1:0] == 2'd1);
      end
    end
  end

  always_comb begin
    for (int b = 0; b < FPRF_WR_BANK_NUM; b++) begin
      logic [PRFW-4:0] m1, m2;
      m1 = '0;
      m2 = '0;
      for (int e = 0; e < LQ; e++) begin
        m1 = m1 | ({(PRFW-3){cls_oh1[b][e]}} & ldq_q[e].dest_preg[PRFW-2:2]);
        m2 = m2 | ({(PRFW-3){cls_oh2[b][e]}} & ldq_q[e].dest_preg[PRFW-2:2]);
      end
      cls_dest1[b] = {1'b1, m1, 2'(b)};
      cls_dest2[b] = {1'b1, m2, 2'(b)};
      cls_de1[b]   = 1'b1;
      cls_de2[b]   = 1'b1;
    end
    if (INT_WB_CAP2) begin
      for (int b = 0; b < PRF_BANK_NUM; b++) begin
        logic [PRFW-4:0] m1, m2;
        m1 = '0;
        m2 = '0;
        for (int e = 0; e < LQ; e++) begin
          m1 = m1 | ({(PRFW-3){cls_oh1[FPRF_WR_BANK_NUM + b][e]}} & ldq_q[e].dest_preg[PRFW-2:2]);
          m2 = m2 | ({(PRFW-3){cls_oh2[FPRF_WR_BANK_NUM + b][e]}} & ldq_q[e].dest_preg[PRFW-2:2]);
        end
        cls_dest1[FPRF_WR_BANK_NUM + b] = {1'b0, m1, 2'(b)};
        cls_dest2[FPRF_WR_BANK_NUM + b] = {1'b0, m2, 2'(b)};
        cls_de1[FPRF_WR_BANK_NUM + b]   = 1'b1;
        cls_de2[FPRF_WR_BANK_NUM + b]   = 1'b1;
      end
    end
    begin
      logic [PRFW-1:0] d1, d2;
      logic            de1, de2;
      d1  = '0; d2  = '0;
      de1 = 1'b0; de2 = 1'b0;
      for (int e = 0; e < LQ; e++) begin
        logic            flt_e, de_e;
        logic [PRFW-1:0] dp_e;
        flt_e = ldq_q[e].pf || ldq_q[e].ma;
        dp_e  = flt_e ? PRFW'(0) : ldq_q[e].dest_preg;
        de_e  = !flt_e && (ldq_q[e].dest_preg != '0);
        d1    = d1  | ({PRFW{cls_oh1[NCLS - 1][e]}} & dp_e);
        d2    = d2  | ({PRFW{cls_oh2[NCLS - 1][e]}} & dp_e);
        de1   = de1 | (cls_oh1[NCLS - 1][e] && de_e);
        de2   = de2 | (cls_oh2[NCLS - 1][e] && de_e);
      end
      cls_dest1[NCLS - 1] = d1;
      cls_dest2[NCLS - 1] = d2;
      cls_de1[NCLS - 1]   = de1;
      cls_de2[NCLS - 1]   = de2;
    end
  end

  // W10-T2: Pairwise 5-bit comparisons + PARALLEL win0 & speculated w1_if_k[k][c] / w1_dest_if_k[k]
  // (removes serial win0 -> win1 chain completely; wp_dest[1] resolves on the same 5:1 win0 mux as wp_dest[0]!)
  logic [PRFW-1:0] w1_dest_if_k [NCLS];
  logic [NCLS-1:0] w1_de_if_k;

  always_comb begin
    for (int c = 0; c < NCLS; c++) begin
      for (int d = 0; d < NCLS; d++) begin
        lt11[c][d] = (cls_ix1[c] < cls_ix1[d]);
        lt21[c][d] = (cls_ix2[c] < cls_ix1[d]);
        lt12[c][d] = (cls_ix1[c] < cls_ix2[d]);
      end
    end
    for (int b = 0; b < FPRF_WR_BANK_NUM; b++) begin
      elig0[b]     = cls_v1[b] && rem_ge1[b];
      elig2_cap[b] = cls_v2[b] && rem_ge2[b];
    end
    if (INT_WB_CAP2) begin
      for (int b = 0; b < PRF_BANK_NUM; b++) begin
        elig0[FPRF_WR_BANK_NUM + b]     = cls_v1[FPRF_WR_BANK_NUM + b] && int_rem_ge1[b];
        elig2_cap[FPRF_WR_BANK_NUM + b] = cls_v2[FPRF_WR_BANK_NUM + b] && int_rem_ge2[b];
      end
    end
    elig0[NCLS - 1]     = cls_v1[NCLS - 1];
    elig2_cap[NCLS - 1] = cls_v2[NCLS - 1];

    for (int c = 0; c < NCLS; c++) begin
      logic w0;
      w0 = elig0[c];
      for (int d = 0; d < NCLS; d++) begin
        if (d != c) w0 = w0 && (!elig0[d] || lt11[c][d]);
      end
      win0[c] = w0;
    end

    // Parallel win1 speculation for every possible win0 winner k in 0..4 (same 5-term AND depth as win0!)
    for (int k = 0; k < NCLS; k++) begin
      logic wk_same;
      wk_same = elig2_cap[k];
      for (int d = 0; d < NCLS; d++) begin
        if (d != k) wk_same = wk_same && (!elig0[d] || lt21[k][d]);
      end
      w1_if_k[k][k] = wk_same;
      for (int c = 0; c < NCLS; c++) begin
        if (c != k) begin
          logic wk_other;
          wk_other = elig0[c] && (!elig2_cap[k] || lt12[c][k]);
          for (int d = 0; d < NCLS; d++) begin
            if ((d != c) && (d != k)) wk_other = wk_other && (!elig0[d] || lt11[c][d]);
          end
          w1_if_k[k][c] = wk_other;
        end
      end
      w1_dest_if_k[k] = {PRFW{w1_if_k[k][k]}} & cls_dest2[k];
      w1_de_if_k[k]   = w1_if_k[k][k] && cls_de2[k];
      w1_v_if_k[k]    = |w1_if_k[k];
      for (int c = 0; c < NCLS; c++) begin
        if (c != k) begin
          w1_dest_if_k[k] = w1_dest_if_k[k] | ({PRFW{w1_if_k[k][c]}} & cls_dest1[c]);
          w1_de_if_k[k]   = w1_de_if_k[k]   | (w1_if_k[k][c] && cls_de1[c]);
        end
      end
    end

    for (int c = 0; c < NCLS; c++) begin
      logic f1;
      f1 = 1'b0;
      for (int k = 0; k < NCLS; k++) begin
        if (k != c) f1 = f1 | (win0[k] & w1_if_k[k][c]);
      end
      win1_from1[c] = f1;
      win1_from2[c] = win0[c] & w1_if_k[c][c];
    end

    wp_pv0 = |elig0;
    wp_pv1 = |(win0 & w1_v_if_k);
    wp_oh0 = '0;
    wp_oh1 = '0;
    for (int c = 0; c < NCLS; c++) begin
      wp_oh0 = wp_oh0 | ({LQ{win0[c]}} & cls_oh1[c]);
      wp_oh1 = wp_oh1 | ({LQ{win1_from1[c]}} & cls_oh1[c]) | ({LQ{win1_from2[c]}} & cls_oh2[c]);
    end
  end
  assign wp_oh_w[0] = wp_oh0;
  assign wp_oh_w[1] = wp_oh1;
  assign wp_pv      = {wp_pv1, wp_pv0};

  // W6A: 16x8 unary thermometer-coded (4b >=1..>=4) Kogge-Stone STA picker + parallel group pre-mux.
  // Concatenating st_ord = {st_lo, st_hi} eliminates st_hi_cnt / lo_k / hi-lo combine mux;
  // splitting sta_ctrl (rob/flag/pf) from sta_vaddr removes the fanout-75 select buffer.
  localparam int STGW     = 8;
  localparam int STG_HALF = SQ / STGW;      // 8
  localparam int STG      = 2 * STG_HALF;   // 16

  function automatic logic [3:0] unary_add4(input logic [3:0] a, input logic [3:0] b);
    logic [3:0] c;
    c[0] = a[0] | b[0];
    c[1] = a[1] | b[1] | (a[0] & b[0]);
    c[2] = a[2] | b[2] | (a[1] & b[0]) | (a[0] & b[1]);
    c[3] = a[3] | b[3] | (a[2] & b[0]) | (a[1] & b[1]) | (a[0] & b[2]);
    return c;
  endfunction

  function automatic logic [3:0] unary4(input logic [3:0] x);
    logic p01, p23, g01, g23;
    p01 = x[0] | x[1];
    p23 = x[2] | x[3];
    g01 = x[0] & x[1];
    g23 = x[2] & x[3];
    return {g01 & g23, (g01 & p23) | (g23 & p01), g01 | g23 | (p01 & p23), p01 | p23};
  endfunction

  function automatic logic unary_eq4(input logic [3:0] u, input int k);
    case (k)
      0:       return !u[0];
      1:       return u[0] && !u[1];
      2:       return u[1] && !u[2];
      3:       return u[2] && !u[3];
      default: return 1'b0;
    endcase
  endfunction

  logic [3:0]                   st_gc      [STG];
  logic [STG-1:0][NST-1:0][7:0] st_loc_oh;
  logic [STG-1:0][3:0]          st_inc0, st_inc1, st_inc2, st_inc3, st_inc4;
  logic [3:0]                   st_pre_in  [STG];
  logic [3:0]                   st_pre_tot;

  always_comb begin
    logic [2*SQ-1:0] st_ord;
    st_ord = {st_lo, st_hi};
    for (int g = 0; g < STG; g++) begin
      logic [7:0] x;
      logic [3:0] lo, hi, u_lo, u_hi;
      logic [3:0] lo_pre [4];
      logic [3:0] hi_pre [4];
      logic [3:0] lo_oh  [NST];
      logic [3:0] hi_oh  [NST];
      x    = st_ord[g*STGW +: STGW];
      lo   = x[3:0];
      hi   = x[7:4];
      u_lo = unary4(lo);
      u_hi = unary4(hi);
      st_gc[g] = unary_add4(u_lo, u_hi);

      lo_pre[0] = 4'b0000;
      lo_pre[1] = {3'b000, lo[0]};
      lo_pre[2] = {2'b00, lo[0] & lo[1], lo[0] | lo[1]};
      lo_pre[3] = {1'b0, lo[0] & lo[1] & lo[2],
                   (lo[0] & lo[1]) | (lo[0] & lo[2]) | (lo[1] & lo[2]),
                   lo[0] | lo[1] | lo[2]};
      hi_pre[0] = 4'b0000;
      hi_pre[1] = {3'b000, hi[0]};
      hi_pre[2] = {2'b00, hi[0] & hi[1], hi[0] | hi[1]};
      hi_pre[3] = {1'b0, hi[0] & hi[1] & hi[2],
                   (hi[0] & hi[1]) | (hi[0] & hi[2]) | (hi[1] & hi[2]),
                   hi[0] | hi[1] | hi[2]};
      for (int r = 0; r < NST; r++) begin
        logic [3:0] hi_r;
        hi_r = 4'b0000;
        for (int b = 0; b < 4; b++) begin
          lo_oh[r][b] = lo[b] && unary_eq4(lo_pre[b], r);
          hi_oh[r][b] = hi[b] && unary_eq4(hi_pre[b], r);
        end
        for (int q = 0; q <= r; q++) begin
          if (unary_eq4(u_lo, r - q)) hi_r = hi_r | hi_oh[q];
        end
        st_loc_oh[g][r] = {hi_r, lo_oh[r]};
      end
      st_inc0[g] = st_gc[g];
    end
    for (int g = 0; g < STG; g++) st_inc1[g] = (g >= 1) ? unary_add4(st_inc0[g - 1], st_inc0[g]) : st_inc0[g];
    for (int g = 0; g < STG; g++) st_inc2[g] = (g >= 2) ? unary_add4(st_inc1[g - 2], st_inc1[g]) : st_inc1[g];
    for (int g = 0; g < STG; g++) st_inc3[g] = (g >= 4) ? unary_add4(st_inc2[g - 4], st_inc2[g]) : st_inc2[g];
    for (int g = 0; g < STG; g++) st_inc4[g] = (g >= 8) ? unary_add4(st_inc3[g - 8], st_inc3[g]) : st_inc3[g];
    st_pre_in[0] = 4'b0000;
    for (int g = 1; g < STG; g++) st_pre_in[g] = st_inc4[g - 1];
    st_pre_tot = st_inc4[STG - 1];

    st_wb_go_vec = '0;
    for (int g = 0; g < STG_HALF; g++) begin
      for (int b = 0; b < STGW; b++) begin
        logic go_hi, go_lo;
        go_hi = 1'b0;
        go_lo = 1'b0;
        for (int r = 0; r < NST; r++) begin
          go_hi = go_hi | (st_loc_oh[g][r][b]            && !st_pre_in[g][NST - 1 - r]);
          go_lo = go_lo | (st_loc_oh[g + STG_HALF][r][b] && !st_pre_in[g + STG_HALF][NST - 1 - r]);
        end
        st_wb_go_vec[g*STGW + b] = go_hi | go_lo;
      end
    end
  end

  // 1-cycle pre-registered SC request & immutable payload (W8-C C5b: eliminates Cycle-T 123b 64:1 sq[sc_req_idx_q] mux)
  // Track 5B: when USE_EXT_SIDECAR=1, mux compact 41b va41 across 64 entries and unpack once via 4-entry sq_nc sidecar.
  localparam int SC_VA_W = USE_EXT_SIDECAR ? 41 : XLEN_BITS;
  typedef struct packed {
    logic               pf;
    logic               ma;
    logic [PRFW-1:0]    dest_preg;
    logic [ROBW-1:0]    rob_idx;
    logic               rob_flag;
    logic [SC_VA_W-1:0] vaddr;
    logic [PA_BITS-1:0] paddr;
  } lp_sc_ent_t;
  localparam int SCEW = $bits(lp_sc_ent_t);

  logic [SCEW-1:0]      sq_sc_v [SQ];
  logic [SCEW-1:0]      sc_sel_bits;
  lp_sc_ent_t           sc_d_ent;
  logic [XLEN_BITS-1:0] sc_d_vaddr;
  always_comb begin
    for (int j = 0; j < SQ; j++) begin
      lp_sc_ent_t e_j;
      e_j = '{
        pf:        sq[j].pf,
        ma:        sq[j].ma,
        dest_preg: sq[j].dest_preg,
        rob_idx:   sq[j].rob_idx,
        rob_flag:  sq[j].rob_flag,
        vaddr:     sq[j].vaddr[SC_VA_W-1:0],
        paddr:     sq[j].paddr
      };
      sq_sc_v[j] = SCEW'(e_j);
    end
  end
  ttg_onehot_mux #(.N(SQ), .W(SCEW)) u_sc_mux (.sel(sc_oh_unrot), .data(sq_sc_v), .out(sc_sel_bits));
  assign sc_d_ent = lp_sc_ent_t'(sc_sel_bits);
  if (USE_EXT_SIDECAR) begin : g_sc_va_sc
    assign sc_d_vaddr = stq_unpack_va(sc_d_ent.vaddr[40:0], sc_idx_unrot, sq_nc);
  end else begin : g_sc_va_full
    logic unused_sq_nc_sc;
    assign unused_sq_nc_sc = ^sq_nc;
    assign sc_d_vaddr = sc_d_ent.vaddr;
  end

  logic                 sc_req_v_q;
  logic [SQW-1:0]       sc_req_idx_q;
  logic                 sc_pf_q, sc_ma_q, sc_dest_en_q, sc_rob_flag_q;
  logic [PRFW-1:0]      sc_dest_q;
  logic [ROBW-1:0]      sc_rob_q;
  logic [XLEN_BITS-1:0] sc_vaddr_q;
  logic [PA_BITS-1:0]   sc_paddr_q;
  logic                 sc_req_live, sc_fire, sc_d_fault;

  assign sc_d_fault  = sc_d_ent.pf || sc_d_ent.ma;
  assign sc_req_live = sc_req_v_q;

  always_ff @(posedge clk) begin
    if (!rst_n || flush || mispred) begin
      sc_req_v_q <= 1'b0;
    end else if (sc_req_live) begin
      sc_req_v_q <= !sc_fire;
    end else begin
      sc_req_v_q <= sc_any_v;
    end
  end

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      sc_req_idx_q  <= '0;
      sc_pf_q       <= 1'b0;
      sc_ma_q       <= 1'b0;
      sc_dest_en_q  <= 1'b0;
      sc_dest_q     <= '0;
      sc_rob_q      <= '0;
      sc_rob_flag_q <= 1'b0;
      sc_vaddr_q    <= '0;
      sc_paddr_q    <= '0;
    end else if (!sc_req_live && sc_any_v) begin
      sc_req_idx_q  <= sc_idx_unrot;
      sc_pf_q       <= sc_d_ent.pf;
      sc_ma_q       <= sc_d_ent.ma;
      sc_dest_en_q  <= !sc_d_fault && (sc_d_ent.dest_preg != '0);
      sc_dest_q     <= sc_d_fault ? PRFW'(0) : sc_d_ent.dest_preg;
      sc_rob_q      <= sc_d_ent.rob_idx;
      sc_rob_flag_q <= sc_d_ent.rob_flag;
      sc_vaddr_q    <= sc_d_vaddr;
      sc_paddr_q    <= sc_d_ent.paddr;
    end
  end

`ifndef SYNTHESIS
  logic [XLEN_BITS-1:0] sva_sc_vaddr;
  assign sva_sc_vaddr = USE_EXT_SIDECAR ? stq_unpack_va(sq[sc_req_idx_q].vaddr[40:0], sc_req_idx_q, sq_nc)
                                        : sq[sc_req_idx_q].vaddr;
  assert property (@(posedge clk) disable iff (!rst_n)
    sc_req_v_q |-> (alive_w[sc_req_idx_q] && sq[sc_req_idx_q].wbp && sq[sc_req_idx_q].lrsc &&
                    (sc_pf_q == sq[sc_req_idx_q].pf) &&
                    (sc_ma_q == sq[sc_req_idx_q].ma) &&
                    (sc_dest_q == ((sq[sc_req_idx_q].pf || sq[sc_req_idx_q].ma)
                                   ? PRFW'(0) : sq[sc_req_idx_q].dest_preg)) &&
                    (sc_dest_en_q == (!(sq[sc_req_idx_q].pf || sq[sc_req_idx_q].ma) &&
                                      (sq[sc_req_idx_q].dest_preg != '0))) &&
                    (sc_rob_q == sq[sc_req_idx_q].rob_idx) &&
                    (sc_rob_flag_q == sq[sc_req_idx_q].rob_flag) &&
                    (sc_vaddr_q == sva_sc_vaddr) &&
                    (sc_paddr_q == sq[sc_req_idx_q].paddr)))
    else $error("[lp_wb] W8-C sc_*_q mismatch vs sq[%0d]", sc_req_idx_q);
`endif

  always_comb begin
    for (int m = 0; m < NWBP; m++) wp_acc_w[m] = wp_pv[m] && (nfree_l3 > NF_W'(m));
  end
  assign wp_acc = wp_acc_w;
  assign wp_oh  = wp_oh_w;
  ttg_popcount #(.N(NWBP), .CW(WC_W)) u_wpc (.bits(wp_acc_w), .count(wp_cnt));

  // ---- W10-T2: Non-critical WBP fields (vaddr/paddr/rob/pf/ma/lrsc = 112b) via 4xWBGW + 4->1 mux;
  // critical wp_res/wp_isw/wp_ish & wp_dest/wp_dest_en come directly from parallel class pre-muxes! ----
  typedef struct packed {
    logic [XLEN_BITS-1:0] vaddr;
    logic [PA_BITS-1:0]   paddr;
    logic [ROBW-1:0]      rob_idx;
    logic                 rob_flag;
    logic                 pf;
    logic                 ma;
    logic                 lrsc;
  } lp_wb_ent_t;
  localparam int WBEW  = $bits(lp_wb_ent_t);
  localparam int WBGRP = 4;
  localparam int WBGW  = (LQ + WBGRP - 1) / WBGRP;   // 6 for LQ=24 (16 for LQ=64)

  logic [WBEW-1:0] ldq_wb_v [LQ];
  always_comb begin
    for (int e = 0; e < LQ; e++) begin
      lp_wb_ent_t ent_e;
      ent_e = '{
        vaddr:     ldq_q[e].vaddr,
        paddr:     ldq_q[e].paddr,
        rob_idx:   ldq_q[e].rob_idx,
        rob_flag:  ldq_q[e].rob_flag,
        pf:        ldq_q[e].pf,
        ma:        ldq_q[e].ma,
        lrsc:      ldq_q[e].lrsc
      };
      ldq_wb_v[e] = WBEW'(ent_e);
    end
  end

  lp_wb_ent_t           wp_ent [NWBP];
  logic [XLEN_BITS-1:0] wp_res [NWBP];
  logic [PRFW-1:0]      wp_dest [NWBP];
  logic [NWBP-1:0]      wp_dest_en, wp_isw, wp_ish;
  for (genvar m = 0; m < NWBP; m++) begin : g_wp_mux
    logic [WBEW-1:0] grp_out [WBGRP];
    logic [WBEW-1:0] sel_bits;
    for (genvar g = 0; g < WBGRP; g++) begin : g_sub
      logic [WBGW-1:0] g_sel;
      logic [WBEW-1:0] g_vec [WBGW];
      always_comb begin
        for (int i = 0; i < WBGW; i++) begin
          if (g * WBGW + i < LQ) begin
            g_sel[i] = wp_oh_w[m][g * WBGW + i];
            g_vec[i] = ldq_wb_v[g * WBGW + i];
          end else begin
            g_sel[i] = 1'b0;
            g_vec[i] = '0;
          end
        end
      end
      ttg_onehot_mux #(.N(WBGW), .W(WBEW)) u_sub (.sel(g_sel), .data(g_vec), .out(grp_out[g]));
    end
    always_comb begin
      sel_bits = '0;
      for (int g = 0; g < WBGRP; g++) sel_bits = sel_bits | grp_out[g];
      wp_ent[m] = lp_wb_ent_t'(sel_bits);
    end
  end

  // W10-T2: Root 5:1 / 10:1 one-hot selection for WBP dest, dest_en, result, isw, ish (ZERO late 24:1 mux!)
  always_comb begin
    wp_dest[0]    = '0;
    wp_dest[1]    = '0;
    wp_dest_en[0] = 1'b0;
    wp_dest_en[1] = 1'b0;
    wp_res[0]     = '0;
    wp_res[1]     = '0;
    wp_isw[0]     = 1'b0;
    wp_isw[1]     = 1'b0;
    wp_ish[0]     = 1'b0;
    wp_ish[1]     = 1'b0;
    for (int k = 0; k < NCLS; k++) begin
      wp_dest[0]    = wp_dest[0]    | ({PRFW{win0[k]}} & cls_dest1[k]);
      wp_dest_en[0] = wp_dest_en[0] | (win0[k] && cls_de1[k]);
      wp_dest[1]    = wp_dest[1]    | ({PRFW{win0[k]}} & w1_dest_if_k[k]);
      wp_dest_en[1] = wp_dest_en[1] | (win0[k] && w1_de_if_k[k]);

      wp_res[0]     = wp_res[0]     | ({XLEN_BITS{win0[k]}} & cls_val1[k]);
      wp_isw[0]     = wp_isw[0]     | (win0[k] && cls_isw1[k]);
      wp_ish[0]     = wp_ish[0]     | (win0[k] && cls_ish1[k]);

      wp_res[1]     = wp_res[1]     | ({XLEN_BITS{win1_from1[k]}} & cls_val1[k])
                                    | ({XLEN_BITS{win1_from2[k]}} & cls_val2[k]);
      wp_isw[1]     = wp_isw[1]     | (win1_from1[k] && cls_isw1[k]) | (win1_from2[k] && cls_isw2[k]);
      wp_ish[1]     = wp_ish[1]     | (win1_from1[k] && cls_ish1[k]) | (win1_from2[k] && cls_ish2[k]);
    end
  end
  assign wp_wk_dest = wp_dest;
  assign wp_wk_en   = wp_dest_en;

  // W5-2: L3 direct payload drops dead extract_data/res/raw_off/res_raw (wbd_hasdata==0 iff wbd_l2a==PL12_TLB_PF,
  // where l3_ent.pf==1 selects vaddr). Uses hierarchical 4xWBGW + 4->1 one-hot mux directly from FF wbd_idx[p].
  typedef struct packed {
    logic [XLEN_BITS-1:0] vaddr;
    logic [PA_BITS-1:0]   paddr;
    logic [PRFW-1:0]      dest_preg;
    logic [ROBW-1:0]      rob_idx;
    logic                 rob_flag;
    logic [2:0]           func3;
    logic                 pf;
    logic                 ma;
    logic                 lrsc;
  } lp_l3_ent_t;
  localparam int L3EW = $bits(lp_l3_ent_t);

  logic [L3EW-1:0] ldq_l3_v [LQ];
  always_comb begin
    for (int e = 0; e < LQ; e++) begin
      lp_l3_ent_t ent_l3;
      ent_l3 = '{
        vaddr:     ldq_q[e].vaddr,
        paddr:     ldq_q[e].paddr,
        dest_preg: ldq_q[e].dest_preg,
        rob_idx:   ldq_q[e].rob_idx,
        rob_flag:  ldq_q[e].rob_flag,
        func3:     ldq_q[e].func3,
        pf:        ldq_q[e].pf,
        ma:        ldq_q[e].ma,
        lrsc:      ldq_q[e].lrsc
      };
      ldq_l3_v[e] = L3EW'(ent_l3);
    end
  end

  lp_l3_ent_t           l3_ent [NLD];
  logic [XLEN_BITS-1:0] l3_res [NLD];
  logic [PRFW-1:0]      l3_dest [NLD];
  logic [NLD-1:0]       l3_dest_en, l3_isw, l3_ish;
  for (genvar p = 0; p < NLD; p++) begin : g_l3_mux
    logic [LQ-1:0]   l3_oh;
    logic [L3EW-1:0] grp_out [WBGRP];
    logic [L3EW-1:0] sel_bits;
    always_comb begin
      l3_oh = '0;
      l3_oh[wbd_idx[p]] = 1'b1;
    end
    for (genvar g = 0; g < WBGRP; g++) begin : g_sub
      logic [WBGW-1:0] g_sel;
      logic [L3EW-1:0] g_vec [WBGW];
      always_comb begin
        for (int i = 0; i < WBGW; i++) begin
          if (g * WBGW + i < LQ) begin
            g_sel[i] = l3_oh[g * WBGW + i];
            g_vec[i] = ldq_l3_v[g * WBGW + i];
          end else begin
            g_sel[i] = 1'b0;
            g_vec[i] = '0;
          end
        end
      end
      ttg_onehot_mux #(.N(WBGW), .W(L3EW)) u_sub (.sel(g_sel), .data(g_vec), .out(grp_out[g]));
    end
    always_comb begin
      logic l3_fault;
      sel_bits = '0;
      for (int g = 0; g < WBGRP; g++) sel_bits = sel_bits | grp_out[g];
      l3_ent[p]     = lp_l3_ent_t'(sel_bits);
      l3_fault      = l3_ent[p].pf || l3_ent[p].ma;
      // W5-2b: lp_core carries faulting vaddr in l3_data_q on wbd_l2a, so wbd_data[p] is already the final L3 result
      // (zero l3_idx_q -> l3_pf / l3_vaddr mux on wb_result[p]!).
      l3_res[p]     = wbd_data[p];
      l3_dest[p]    = USE_PRE_L3_FP ? l3_dest_in[p]    : (l3_fault ? PRFW'(0) : l3_ent[p].dest_preg);
      l3_dest_en[p] = USE_PRE_L3_FP ? l3_dest_en_in[p] : (!l3_fault && (l3_ent[p].dest_preg != '0));
      l3_isw[p]     = (l3_ent[p].func3[1:0] == 2'd2);
      l3_ish[p]     = (l3_ent[p].func3[1:0] == 2'd1);
    end
`ifndef SYNTHESIS
    assert property (@(posedge clk) disable iff (!rst_n)
      (wbd_v[p] && !wbd_hasdata[p]) |-> ((l3_ent[p].pf || l3_ent[p].ma) && (wbd_data[p] == l3_ent[p].vaddr)))
      else $error("[lp_wb] port %0d: !wbd_hasdata without l3_ent.pf/ma or vaddr mismatch", p);
    assert property (@(posedge clk) disable iff (!rst_n)
      (wbd_v[p] && (l3_ent[p].pf || l3_ent[p].ma)) |-> !wbd_hasdata[p])
      else $error("[lp_wb] port %0d: l3_ent.pf/ma with wbd_hasdata=1", p);
    assert property (@(posedge clk) disable iff (!rst_n)
      (USE_PRE_L3_FP && wbd_v[p]) |->
        ((l3_is_fp[p] == (!l3_ent[p].pf && !l3_ent[p].ma && (l3_ent[p].dest_preg >= PRFW'(FP_TAG_BASE)))) &&
         (!INT_WB_CAP2 || (l3_is_int[p] == (!l3_ent[p].pf && !l3_ent[p].ma &&
                                            (l3_ent[p].dest_preg != PRFW'(0)) &&
                                            (l3_ent[p].dest_preg < PRFW'(PRF_NUM))))) &&
         (!(l3_is_fp[p] || (INT_WB_CAP2 && l3_is_int[p])) || (l3_fp_bank[p] == l3_ent[p].dest_preg[1:0])) &&
         (l3_dest_in[p] == ((l3_ent[p].pf || l3_ent[p].ma) ? PRFW'(0) : l3_ent[p].dest_preg)) &&
         (l3_dest_en_in[p] == (!(l3_ent[p].pf || l3_ent[p].ma) && (l3_ent[p].dest_preg != '0)))))
      else $error("[lp_wb] T1 pre-registered l3_is_fp/is_int/dest mismatch on port %0d", p);
`endif
  end

  // SC / lp_amo shared lowest-priority payload (mutually exclusive; pure FF inputs)
  logic [XLEN_BITS-1:0] sc_diag, sc_res;
  logic [PRFW-1:0]      sc_dest;
  logic [ROBW-1:0]      sc_rob;
  logic                 sc_rob_flag, sc_dest_en, sc_pf, sc_ma;
  logic                 sc_amo_live, sc_amo_fire;
  assign sc_amo_live = sc_req_live || amo_wb_v;
  always_comb begin
    sc_pf       = amo_wb_v ? amo_wb_pf       : sc_pf_q;
    sc_ma       = amo_wb_v ? amo_wb_ma       : sc_ma_q;
    sc_diag     = amo_wb_v ? amo_wb_vaddr    : sc_vaddr_q;
    sc_res      = amo_wb_v ? ((amo_wb_pf || amo_wb_ma) ? amo_wb_vaddr : amo_wb_old)
                           : ((sc_pf_q || sc_ma_q) ? sc_vaddr_q
                              : ((rsv_valid && (rsv_addr == sc_paddr_q))
                                 ? XLEN_BITS'(0) : XLEN_BITS'(1)));
    sc_dest     = amo_wb_v ? amo_wb_dest     : sc_dest_q;
    sc_rob      = amo_wb_v ? amo_wb_rob      : sc_rob_q;
    sc_rob_flag = amo_wb_v ? amo_wb_rob_flag : sc_rob_flag_q;
    sc_dest_en  = amo_wb_v ? amo_wb_dest_en  : sc_dest_en_q;
  end

  // ---- Final per-port selection: L3 direct > WBP[0..NWBP-1] > lowest-priority pre-registered SC / lp_amo ----
  // W5-2: split wbd_v / wp_here / sc_port_oh buffering & flatten WP/SC OR-of-ANDs, leaving single 2:1 wbd_v mux at out
  logic [NLD-1:0]        sc_port_oh, kind_sc;
  logic [NWBP-1:0]       wp_here_res  [NLD];
  logic [NWBP-1:0]       wp_here_diag [NLD];
  logic [NWBP-1:0]       wp_here_ctrl [NLD];
  logic [NLD-1:0]        kind_sc_res, kind_sc_diag, kind_sc_ctrl;
  logic [PRF_BANK_NUM-1:0] int_post_wp_ge1;
  logic                    sc_int_wr, sc_bank_ok;
  always_comb begin
    for (int b = 0; b < PRF_BANK_NUM; b++) begin
      logic wp0_ib, wp1_ib;
      if (INT_WB_CAP2) begin
        wp0_ib = wp_acc_w[0] && win0[FPRF_WR_BANK_NUM + b];
        wp1_ib = wp_acc_w[1] && (win1_from1[FPRF_WR_BANK_NUM + b] || win1_from2[FPRF_WR_BANK_NUM + b]);
        int_post_wp_ge1[b] = (!wp0_ib && !wp1_ib) ? int_rem_ge1[b]
                           : ((wp0_ib ^ wp1_ib)   ? int_rem_ge2[b] : 1'b0);
      end else begin
        int_post_wp_ge1[b] = 1'b1;
      end
    end
    sc_int_wr   = INT_WB_CAP2 && !sc_pf && !sc_ma && sc_dest_en &&
                  (sc_dest != PRFW'(0)) && (sc_dest < PRFW'(PRF_NUM));
    sc_bank_ok  = !sc_int_wr || int_post_wp_ge1[sc_dest[1:0]];
    sc_amo_fire = 1'b0;
    sc_port_oh  = '0;
    for (int p = 0; p < NLD; p++) begin
      if (sc_amo_live && sc_bank_ok && (int'(wp_cnt) == p) && fr_pv[p]) begin
        sc_amo_fire = 1'b1;
        sc_port_oh  = fr_oh[p];
      end
    end
    sc_fire      = sc_amo_fire && sc_req_live;
    amo_wb_fire  = sc_amo_fire && amo_wb_v;
    kind_sc      = sc_amo_fire ? sc_port_oh : '0;
    kind_sc_res  = kind_sc;
    kind_sc_diag = kind_sc;
    kind_sc_ctrl = kind_sc;
    for (int p = 0; p < NLD; p++) begin
      logic [XLEN_BITS-1:0] wp_sc_diag, wp_sc_res;
      logic [PRFW-1:0]      wp_sc_dest;
      logic [ROBW-1:0]      wp_sc_rob;
      logic                 wp_sc_rob_flag, wp_sc_dest_en, wp_sc_pf_ld, wp_sc_pf_st;
      logic                 wp_sc_ma_ld, wp_sc_ma_st, wp_sc_isw, wp_sc_ish;
      for (int m = 0; m < NWBP; m++) begin
        logic wh;
        wh                 = wp_acc_w[m] && fr_oh[m][p];
        wp_here_res[p][m]  = wh;
        wp_here_diag[p][m] = wh;
        wp_here_ctrl[p][m] = wh;
      end
      wp_sc_res      = ({XLEN_BITS{kind_sc_res[p]}}  & sc_res);
      wp_sc_diag     = ({XLEN_BITS{kind_sc_diag[p]}} & sc_diag);
      wp_sc_dest     = ({PRFW{kind_sc_ctrl[p]}}      & sc_dest);
      wp_sc_rob      = ({ROBW{kind_sc_ctrl[p]}}      & sc_rob);
      wp_sc_rob_flag = (kind_sc_ctrl[p] && sc_rob_flag);
      wp_sc_dest_en  = (kind_sc_ctrl[p] && sc_dest_en);
      wp_sc_pf_ld    = 1'b0;
      wp_sc_pf_st    = (kind_sc_ctrl[p] && sc_pf);
      wp_sc_ma_ld    = 1'b0;
      wp_sc_ma_st    = (kind_sc_ctrl[p] && sc_ma);
      wp_sc_isw      = 1'b0;
      wp_sc_ish      = 1'b0;
      for (int m = 0; m < NWBP; m++) begin
        wp_sc_res      = wp_sc_res      | ({XLEN_BITS{wp_here_res[p][m]}}  & wp_res[m]);
        wp_sc_diag     = wp_sc_diag     | ({XLEN_BITS{wp_here_diag[p][m]}} & wp_ent[m].vaddr);
        wp_sc_dest     = wp_sc_dest     | ({PRFW{wp_here_ctrl[p][m]}}      & wp_dest[m]);
        wp_sc_rob      = wp_sc_rob      | ({ROBW{wp_here_ctrl[p][m]}}      & wp_ent[m].rob_idx);
        wp_sc_rob_flag = wp_sc_rob_flag | (wp_here_ctrl[p][m] && wp_ent[m].rob_flag);
        wp_sc_dest_en  = wp_sc_dest_en  | (wp_here_ctrl[p][m] && wp_dest_en[m]);
        wp_sc_pf_ld    = wp_sc_pf_ld    | (wp_here_ctrl[p][m] && wp_ent[m].pf);
        wp_sc_ma_ld    = wp_sc_ma_ld    | (wp_here_ctrl[p][m] && wp_ent[m].ma);
        wp_sc_isw      = wp_sc_isw      | (wp_here_ctrl[p][m] && wp_isw[m]);
        wp_sc_ish      = wp_sc_ish      | (wp_here_ctrl[p][m] && wp_ish[m]);
      end
      wb_valid[p]    = wbd_v[p] || (|wp_here_ctrl[p]) || kind_sc_ctrl[p];
      wb_result[p]   = wbd_v[p] ? l3_res[p]          : wp_sc_res;
      wb_diag[p]     = wbd_v[p] ? l3_ent[p].vaddr    : wp_sc_diag;
      wb_dest[p]     = wbd_v[p] ? l3_dest[p]         : wp_sc_dest;
      wb_rob[p]      = wbd_v[p] ? l3_ent[p].rob_idx  : wp_sc_rob;
      wb_rob_flag[p] = wbd_v[p] ? l3_ent[p].rob_flag : wp_sc_rob_flag;
      wb_dest_en[p]  = wbd_v[p] ? l3_dest_en[p]      : wp_sc_dest_en;
      wb_pf_load[p]  = wbd_v[p] ? l3_ent[p].pf       : wp_sc_pf_ld;
      wb_pf_store[p] = wbd_v[p] ? 1'b0               : wp_sc_pf_st;
      wb_ma_load[p]  = wbd_v[p] ? l3_ent[p].ma       : wp_sc_ma_ld;
      wb_ma_store[p] = wbd_v[p] ? 1'b0               : wp_sc_ma_st;
      wb_isw[p]      = wbd_v[p] ? l3_isw[p]          : wp_sc_isw;
      wb_ish[p]      = wbd_v[p] ? l3_ish[p]          : wp_sc_ish;
    end
  end
`ifndef SYNTHESIS
  assert property (@(posedge clk) disable iff (!rst_n) !(sc_req_live && amo_wb_v))
    else $error("[lp_wb] sc_req_live and amo_wb_v simultaneously active");
  for (genvar p = 0; p < NLD; p++) begin : g_wb_sel_sva
    assert property (@(posedge clk) disable iff (!rst_n)
      $onehot0({wbd_v[p], wp_here_ctrl[p], kind_sc_ctrl[p]}))
      else $error("[lp_wb] port %0d: non-onehot0 mux select", p);
  end
  for (genvar b = 0; b < FPRF_WR_BANK_NUM; b++) begin : g_fp_wr_bank_sva
    logic [2:0] dbg_wb_fp_b, dbg_l3_fp_b;
    always_comb begin
      dbg_wb_fp_b = 3'd0;
      dbg_l3_fp_b = 3'd0;
      for (int p = 0; p < NLD; p++) begin
        if (wbd_v[p] && !ldq_q[wbd_idx[p]].pf && !ldq_q[wbd_idx[p]].ma &&
            (ldq_q[wbd_idx[p]].dest_preg >= PRFW'(FP_TAG_BASE)) &&
            (ldq_q[wbd_idx[p]].dest_preg[1:0] == 2'(b))) begin
          dbg_l3_fp_b = dbg_l3_fp_b + 3'd1;
        end
        if (wb_valid[p] && wb_dest_en[p] && !wb_pf_load[p] && !wb_ma_load[p] &&
            (wb_dest[p] >= PRFW'(FP_TAG_BASE)) && (wb_dest[p][1:0] == 2'(b))) begin
          dbg_wb_fp_b = dbg_wb_fp_b + 3'd1;
        end
      end
    end
    assert property (@(posedge clk) disable iff (!rst_n)
      ({1'b0, fpu_due_now_bank[b]} + dbg_l3_fp_b) <= 3'(FPRF_WR_BANK_PORTS))
      else $error("[lp_wb] bank %0d: fpu_due_now=%0d + l3_fp=%0d > %0d",
                  b, fpu_due_now_bank[b], dbg_l3_fp_b, FPRF_WR_BANK_PORTS);
    assert property (@(posedge clk) disable iff (!rst_n)
      ({1'b0, fpu_due_now_bank[b]} + dbg_wb_fp_b) <= 3'(FPRF_WR_BANK_PORTS))
      else $error("[lp_wb] bank %0d: fpu_due_now=%0d + total_ld_fp=%0d > %0d",
                  b, fpu_due_now_bank[b], dbg_wb_fp_b, FPRF_WR_BANK_PORTS);
  end
  if (INT_WB_CAP2) begin : g_int_wr_bank_sva
    for (genvar b = 0; b < PRF_BANK_NUM; b++) begin : g_ib
      logic [2:0] dbg_wb_int_b, dbg_l3_int_b;
      always_comb begin
        dbg_wb_int_b = 3'd0;
        dbg_l3_int_b = 3'd0;
        for (int p = 0; p < NLD; p++) begin
          if (wbd_v[p] && !ldq_q[wbd_idx[p]].pf && !ldq_q[wbd_idx[p]].ma &&
              (ldq_q[wbd_idx[p]].dest_preg != PRFW'(0)) &&
              (ldq_q[wbd_idx[p]].dest_preg < PRFW'(PRF_NUM)) &&
              (ldq_q[wbd_idx[p]].dest_preg[1:0] == 2'(b))) begin
            dbg_l3_int_b = dbg_l3_int_b + 3'd1;
          end
          if (wb_valid[p] && wb_dest_en[p] && !wb_pf_load[p] && !wb_ma_load[p] &&
              !wb_pf_store[p] && !wb_ma_store[p] &&
              (wb_dest[p] != PRFW'(0)) && (wb_dest[p] < PRFW'(PRF_NUM)) &&
              (wb_dest[p][1:0] == 2'(b))) begin
            dbg_wb_int_b = dbg_wb_int_b + 3'd1;
          end
        end
      end
      assert property (@(posedge clk) disable iff (!rst_n)
        ({2'b00, f2i_due_now_bank[b]} + dbg_l3_int_b) <= 3'd2)
        else $error("[lp_wb] v4a INT bank %0d: f2i_due_now=%0d + l3_int=%0d > 2",
                    b, f2i_due_now_bank[b], dbg_l3_int_b);
      assert property (@(posedge clk) disable iff (!rst_n)
        ({2'b00, f2i_due_now_bank[b]} + dbg_wb_int_b) <= 3'd2)
        else $error("[lp_wb] v4a INT bank %0d: f2i_due_now=%0d + total_ld_int=%0d > 2",
                    b, f2i_due_now_bank[b], dbg_wb_int_b);
    end
  end
  assert property (@(posedge clk) disable iff (!rst_n)
    $onehot0(win0) && $onehot0({win1_from1, win1_from2}))
    else $error("[lp_wb] T1 win0/win1 not onehot0: win0=%b w1=%b/%b", win0, win1_from1, win1_from2);
  for (genvar m = 0; m < NWBP; m++) begin : g_wp_dest_sva
    logic [PRFW-1:0]      sva_dp;
    logic [XLEN_BITS-1:0] sva_res;
    logic [2:0]           sva_f3;
    logic [OW-1:0]        sva_off;
    logic                 sva_raw, sva_flt;
    always_comb begin
      sva_dp  = '0;
      sva_res = '0;
      sva_f3  = '0;
      sva_off = '0;
      sva_raw = 1'b0;
      for (int e = 0; e < LQ; e++) begin
        if (wp_oh_w[m][e]) begin
          sva_dp  = ldq_q[e].dest_preg;
          sva_res = ldq_res[e];
          sva_f3  = ldq_q[e].func3;
          sva_off = ldq_q[e].rwait[OW-1:0];
          sva_raw = ldq_q[e].res_raw;
        end
      end
      sva_flt = wp_ent[m].pf || wp_ent[m].ma;
    end
    assert property (@(posedge clk) disable iff (!rst_n)
      wp_pv[m] |->
        ((wp_dest[m] == (sva_flt ? PRFW'(0) : sva_dp)) &&
         (wp_dest_en[m] == (!sva_flt && (sva_dp != '0))) &&
         (wp_res[m] == (sva_flt ? wp_ent[m].vaddr
                                : (sva_raw ? extract_data(sva_res, sva_off, sva_f3) : sva_res))) &&
         (wp_isw[m] == (sva_f3[1:0] == 2'd2)) &&
         (wp_ish[m] == (sva_f3[1:0] == 2'd1))))
      else $error("[lp_wb] W10-T2 fast wp[%0d] mismatch vs wp_oh_w", m);
  end
  for (genvar e = 0; e < LQ; e++) begin : g_wbp_cls_sva
    logic sva_fp_e, sva_int_e;
    assign sva_fp_e  = !ldq_q[e].pf && !ldq_q[e].ma && (ldq_q[e].dest_preg >= PRFW'(FP_TAG_BASE));
    assign sva_int_e = !ldq_q[e].pf && !ldq_q[e].ma && (ldq_q[e].dest_preg != PRFW'(0)) &&
                       (ldq_q[e].dest_preg < PRFW'(PRF_NUM));
    if (INT_WB_CAP2) begin : g_cls9
      assert property (@(posedge clk) disable iff (!rst_n)
        USE_PRE_WBP_CLS |->
          ((wbp_cls_in[NCLS - 1][e] == (wbp_vec[e] && !sva_fp_e && !sva_int_e)) &&
           (wbp_cls_in[0][e] == (wbp_vec[e] && sva_fp_e  && (ldq_q[e].dest_preg[1:0] == 2'd0))) &&
           (wbp_cls_in[1][e] == (wbp_vec[e] && sva_fp_e  && (ldq_q[e].dest_preg[1:0] == 2'd1))) &&
           (wbp_cls_in[2][e] == (wbp_vec[e] && sva_fp_e  && (ldq_q[e].dest_preg[1:0] == 2'd2))) &&
           (wbp_cls_in[3][e] == (wbp_vec[e] && sva_fp_e  && (ldq_q[e].dest_preg[1:0] == 2'd3))) &&
           (wbp_cls_in[4][e] == (wbp_vec[e] && sva_int_e && (ldq_q[e].dest_preg[1:0] == 2'd0))) &&
           (wbp_cls_in[5][e] == (wbp_vec[e] && sva_int_e && (ldq_q[e].dest_preg[1:0] == 2'd1))) &&
           (wbp_cls_in[6][e] == (wbp_vec[e] && sva_int_e && (ldq_q[e].dest_preg[1:0] == 2'd2))) &&
           (wbp_cls_in[7][e] == (wbp_vec[e] && sva_int_e && (ldq_q[e].dest_preg[1:0] == 2'd3)))))
        else $error("[lp_wb] v4a wbp_cls_in mismatch on entry %0d", e);
    end else begin : g_cls5
      assert property (@(posedge clk) disable iff (!rst_n)
        USE_PRE_WBP_CLS |->
          ((wbp_cls_in[FPRF_WR_BANK_NUM][e] == (wbp_vec[e] && !sva_fp_e)) &&
           (wbp_cls_in[0][e] == (wbp_vec[e] && sva_fp_e && (ldq_q[e].dest_preg[1:0] == 2'd0))) &&
           (wbp_cls_in[1][e] == (wbp_vec[e] && sva_fp_e && (ldq_q[e].dest_preg[1:0] == 2'd1))) &&
           (wbp_cls_in[2][e] == (wbp_vec[e] && sva_fp_e && (ldq_q[e].dest_preg[1:0] == 2'd2))) &&
           (wbp_cls_in[3][e] == (wbp_vec[e] && sva_fp_e && (ldq_q[e].dest_preg[1:0] == 2'd3)))))
        else $error("[lp_wb] W10-T2 wbp_cls_in mismatch on entry %0d", e);
    end
  end
`endif

  // ---- bookkeeping: direct one-hot wb_go (zero wp_ix -> decoder loop) and STQ completions ----
  always_comb begin
    wb_go = '0;
    for (int p = 0; p < NLD; p++) if (wbd_v[p]) wb_go[wbd_idx[p]] = 1'b1;
    for (int m = 0; m < NWBP; m++) if (wp_acc_w[m]) wb_go = wb_go | wp_oh_w[m];
    wb_go_s = st_wb_go_vec;
    sc_go = '0;
    if (sc_fire) begin
      wb_go_s[sc_req_idx_q] = 1'b1;
      if (!sc_pf_q && !sc_ma_q) sc_go[sc_req_idx_q] = 1'b1;
    end
    if (amo_wb_fire) begin
      wb_go_s[amo_wb_stq] = 1'b1;
    end
  end

  // ---- LR/SC reservation ----
  always_comb begin
    lr1_v = 1'b0;
    lr1_addr = '0;
    lr1_rob_idx = '0;
    lr1_rob_flag = 1'b0;
    lr2_v = 1'b0;
    lr2_addr = '0;
    lr2_rob_idx = '0;
    lr2_rob_flag = 1'b0;
    sc_clr = sc_fire && !sc_pf_q && !sc_ma_q;
    for (int p = 0; p < NLD; p++) begin
      if (wbd_v[p] && l3_ent[p].lrsc && !l3_ent[p].pf && !l3_ent[p].ma) begin
        lr1_v        = 1'b1;
        lr1_addr     = l3_ent[p].paddr;
        lr1_rob_idx  = l3_ent[p].rob_idx;
        lr1_rob_flag = l3_ent[p].rob_flag;
      end
    end
    for (int m = 0; m < NWBP; m++) begin
      if (wp_acc_w[m] && wp_ent[m].lrsc && !wp_ent[m].pf && !wp_ent[m].ma) begin
        lr2_v        = 1'b1;
        lr2_addr     = wp_ent[m].paddr;
        lr2_rob_idx  = wp_ent[m].rob_idx;
        lr2_rob_flag = wp_ent[m].rob_flag;
      end
    end
  end

  // W6A + Track 5B: parallel 8:1 group pre-mux + split ctrl/vaddr selects (47b {idx, va41} when USE_EXT_SIDECAR=1)
  localparam int STAVW = USE_EXT_SIDECAR ? (SQW + 41) : XLEN_BITS;
  typedef struct packed {
    logic [ROBW-1:0] rob_idx;
    logic            rob_flag;
    logic            pf;
    logic            ma;
  } lp_sta_ctrl_t;
  localparam int STACW = $bits(lp_sta_ctrl_t);

  lp_sta_ctrl_t [STG-1:0][NST-1:0]         g_sta_ctrl;
  logic [STG-1:0][NST-1:0][STAVW-1:0]      g_sta_va;
  always_comb begin
    for (int g = 0; g < STG; g++) begin
      int base_g;
      base_g = ((g < STG_HALF) ? g : (g - STG_HALF)) * STGW;
      for (int r = 0; r < NST; r++) begin
        logic [STACW-1:0] c_acc;
        logic [STAVW-1:0] v_acc;
        c_acc = '0;
        v_acc = '0;
        for (int b = 0; b < STGW; b++) begin
          lp_sta_ctrl_t     c_b;
          logic [STAVW-1:0] v_b;
          c_b = '{rob_idx: sq[base_g + b].rob_idx,
                  rob_flag: sq[base_g + b].rob_flag,
                  pf: sq[base_g + b].pf,
                  ma: sq[base_g + b].ma};
          v_b = USE_EXT_SIDECAR ? STAVW'({SQW'(base_g + b), sq[base_g + b].vaddr[40:0]})
                                : STAVW'(sq[base_g + b].vaddr);
          c_acc = c_acc | ({STACW{st_loc_oh[g][r][b]}} & STACW'(c_b));
          v_acc = v_acc | ({STAVW{st_loc_oh[g][r][b]}} & v_b);
        end
        g_sta_ctrl[g][r] = lp_sta_ctrl_t'(c_acc);
        g_sta_va[g][r]   = v_acc;
      end
    end
  end

  always_comb begin
    for (int m = 0; m < NST; m++) begin
      logic [STACW-1:0] c_out;
      logic [STAVW-1:0] v_out;
      lp_sta_ctrl_t     c_sel;
      c_out = '0;
      v_out = '0;
      for (int g = 0; g < STG; g++) begin
        for (int r = 0; r <= m; r++) begin
          logic sel_c, sel_v;
          sel_c = unary_eq4(st_pre_in[g], m - r) && st_gc[g][r];
          sel_v = unary_eq4(st_pre_in[g], m - r) && st_gc[g][r];
          c_out = c_out | ({STACW{sel_c}} & STACW'(g_sta_ctrl[g][r]));
          v_out = v_out | ({STAVW{sel_v}} & g_sta_va[g][r]);
        end
      end
      c_sel           = lp_sta_ctrl_t'(c_out);
      sta_valid[m]    = st_pre_tot[m];
      sta_vaddr[m]    = USE_EXT_SIDECAR ? stq_unpack_va(v_out[40:0], v_out[41 +: SQW], sq_nc)
                                        : XLEN_BITS'(v_out);
      sta_rob[m]      = c_sel.rob_idx;
      sta_rob_flag[m] = c_sel.rob_flag;
      sta_pf[m]       = c_sel.pf;
      sta_ma[m]       = c_sel.ma;
    end
  end

endmodule

`default_nettype wire
