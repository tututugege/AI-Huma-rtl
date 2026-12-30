// Ref: back-end/Lsu/RealLsuPipe.cpp  RealLsu (comb_lsu2exe_p: direct completions > STA / SC write-back > WBP loads)
`default_nettype none

// Write-back ports of the staged LSU (V2 decoupled WBP + 1-cycle pre-registered lowest-priority SC + pure-FF L3):
//   - Load port p carries, in priority order: L3 direct completion (`wbd_v[p]`, pure-FF metadata from lp_l3, zero
//     24:1 g_l3_mux!), up to NWBP bank-aware WBP loads (lp_wb_wbp), then at most one pre-registered SC / lp_amo.
//   - STA completions: oldest NST stores with `wbp` (lp_wb_sta).
module lp_wb
  import ttg_cfg_pkg::*;
  import lp_pkg::*;
(
  input  logic                clk,
  input  logic                rst_n,
  input  logic                flush,
  input  logic                mispred,
  input  logic [NLD-1:0]      wbd_v,
  input  logic [LQW-1:0]      wbd_idx [NLD],
  /* verilator lint_off UNUSEDSIGNAL */  // wbd_hasdata / wbp_vec are checked by SVA only
  input  logic [NLD-1:0]      wbd_hasdata,
  input  logic [LQ-1:0]       wbp_vec,
  /* verilator lint_on UNUSEDSIGNAL */
  input  logic [XLEN_BITS-1:0]         wbd_data [NLD],
  input  lp_ldq_t             ldq_q [LQ],
  input  logic [XLEN_BITS-1:0]         ldq_res [LQ],
  input  lp_stq_t             sq [SQ],
  input  logic [SQ-1:0]       alive_w,
  input  logic [SQ-1:0]       head_ge_q,
  input  logic                rsv_valid,
  input  logic [PA_BITS-1:0]  rsv_addr,
  // EXP-121 + v4a_2p2_lsu2: pure-FF FPU & Port-15 F2I due counts + pure-FF L3 metadata + 9-class WBP vectors
  input  logic [FPRF_WR_BANK_NUM-1:0][1:0] fpu_due_now_bank,
  input  logic [PRF_BANK_NUM-1:0]          f2i_due_now_bank,
  input  lp_stq_nc_t                       sq_nc,
  input  logic [NLD-1:0]                   l3_is_fp,
  input  logic [NLD-1:0]                   l3_is_int,
  input  logic [1:0]                       l3_fp_bank [NLD],
  input  logic [PRFW-1:0]                  l3_dest_in [NLD],
  input  logic [NLD-1:0]                   l3_dest_en_in,
  input  logic [ROBW-1:0]                  l3_rob_idx [NLD],
  input  logic [NLD-1:0]                   l3_rob_flag,
  input  logic [NLD-1:0]                   l3_pf,
  input  logic [NLD-1:0]                   l3_ma,
  input  logic [NLD-1:0]                   l3_lrsc,
  input  logic [PA_BITS-1:0]               l3_paddr [NLD],
  input  logic [NLD-1:0]                   l3_isw,
  input  logic [NLD-1:0]                   l3_ish,
  input  logic [NLD-1:0]                   wbd_busy,
  input  logic [WBP_NCLS-1:0][LQ-1:0]      wbp_cls_in,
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
  output logic [NWBP-1:0]     wp_acc,              // accepted WBP picks (to lp_wake for direct wake-up)
  output logic [LQ-1:0]       wp_oh [NWBP],
  output logic [PRFW-1:0]     wp_wk_dest [NWBP],   // W10-T2: fast class-pre-muxed WBP wake dest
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

  localparam int NBANK = WBP_NBANK;
  localparam int NF_W  = $clog2(NLD + 1);
  localparam int WC_W  = $clog2(NWBP + 1);
  localparam int WBLW  = $bits(lp_wb_lr_t);

  // ---- picks: SC / STA in age order via head_ge_q hi/lo split, free ports (~wbd_busy) ----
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
    free1   = ~wbd_busy;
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
  ttg_popcount #(.N(NLD), .CW(NF_W)) u_nf (.bits(free1), .count(nfree_l3));

  // ---- Per-bank remaining FP & INT write capacity (pure-FF wbd_busy + l3_is_fp/is_int/fp_bank) ----
  logic [FPRF_WR_BANK_NUM-1:0] rem_ge1, rem_ge2;
  logic [PRF_BANK_NUM-1:0]     int_rem_ge1, int_rem_ge2;
  logic [NBANK-1:0]            rem_ge1_all, rem_ge2_all;

  always_comb begin
    for (int b = 0; b < FPRF_WR_BANK_NUM; b++) begin
      logic [NLD-1:0] h;
      logic           l3_zero, l3_le1;
      for (int p = 0; p < NLD; p++) begin
        h[p] = wbd_busy[p] && l3_is_fp[p] && (l3_fp_bank[p] == 2'(b));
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
      rem_ge2[b]     = (fpu_due_now_bank[b] == 2'd0) && l3_zero;
      rem_ge1[b]     = ((fpu_due_now_bank[b] == 2'd0) && l3_le1) ||
                       ((fpu_due_now_bank[b] == 2'd1) && l3_zero);
      rem_ge1_all[b] = rem_ge1[b];
      rem_ge2_all[b] = rem_ge2[b];
    end
    for (int b = 0; b < PRF_BANK_NUM; b++) begin
      logic [NLD-1:0] hi;
      logic           l3_izero, l3_ile1;
      for (int p = 0; p < NLD; p++) begin
        hi[p] = wbd_busy[p] && l3_is_int[p] && (l3_fp_bank[p] == 2'(b));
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
      int_rem_ge2[b]                    = !f2i_due_now_bank[b] && l3_izero;
      int_rem_ge1[b]                    = (!f2i_due_now_bank[b] && l3_ile1) || (f2i_due_now_bank[b] && l3_izero);
      rem_ge1_all[FPRF_WR_BANK_NUM + b] = int_rem_ge1[b];
      rem_ge2_all[FPRF_WR_BANK_NUM + b] = int_rem_ge2[b];
    end
  end

  // ---- Direct-vector 9-class WBP 2-picker (lp_wb_wbp) ----
  logic                 wp_pv0, wp_pv1, sec_pv;
  logic [LQ-1:0]        wp_oh0, wp_oh1;
  logic [PRFW-1:0]      p0_dest, sec_dest, nob_dest [NBANK];
  logic                 p0_de, sec_de;
  logic [NBANK-1:0]     nob_de, nob_pv, nob_isw, nob_ish;
  logic [XLEN_BITS-1:0] p0_val, sec_val, nob_val [NBANK];
  logic                 p0_isw, sec_isw, p0_ish, sec_ish;
  lp_wb_lr_t            p0_lr, sec_lr, nob_lr [NBANK];
  /* verilator lint_off UNUSEDSIGNAL */  // lower FP bank bits of win0_in_b unused in SC INT bank check
  logic [NBANK-1:0]     win0_in_b;
  /* verilator lint_on UNUSEDSIGNAL */
  logic [NBANK-1:0]     exh_b;
  logic                 no_exh;

  lp_wb_wbp u_wbp (
    .wbp_cls_in(wbp_cls_in), .rem_ge1_all(rem_ge1_all), .rem_ge2_all(rem_ge2_all),
    .ldq_q(ldq_q), .ldq_res(ldq_res),
    .wp_pv0(wp_pv0), .wp_oh0(wp_oh0), .wp_pv1(wp_pv1), .wp_oh1(wp_oh1),
    .sec_pv(sec_pv), .nob_pv(nob_pv),
    .p0_dest(p0_dest), .p0_de(p0_de), .p0_val(p0_val), .p0_isw(p0_isw), .p0_ish(p0_ish), .p0_lr(p0_lr),
    .sec_dest(sec_dest), .sec_de(sec_de), .sec_val(sec_val), .sec_isw(sec_isw), .sec_ish(sec_ish), .sec_lr(sec_lr),
    .nob_dest(nob_dest), .nob_de(nob_de), .nob_val(nob_val), .nob_isw(nob_isw), .nob_ish(nob_ish), .nob_lr(nob_lr),
    .win0_in_b(win0_in_b), .exh_b(exh_b), .no_exh(no_exh)
  );
  assign wp_oh_w[0] = wp_oh0;
  assign wp_oh_w[1] = wp_oh1;
  assign wp_pv      = {wp_pv1, wp_pv0};

  // ---- W6A 16x8 unary Kogge-Stone STA picker (lp_wb_sta) ----
  lp_wb_sta u_sta (
    .sq(sq), .sq_nc(sq_nc), .st_hi(st_hi), .st_lo(st_lo),
    .st_wb_go_vec(st_wb_go_vec),
    .sta_valid(sta_valid), .sta_vaddr(sta_vaddr),
    .sta_rob(sta_rob), .sta_rob_flag(sta_rob_flag),
    .sta_pf(sta_pf), .sta_ma(sta_ma)
  );

  // ---- 1-cycle pre-registered SC request & immutable payload (W8-C C5b + Track 5B 41b sidecar) ----
  typedef struct packed {
    logic               pf;
    logic               ma;
    logic [PRFW-1:0]    dest_preg;
    logic [ROBW-1:0]    rob_idx;
    logic               rob_flag;
    logic [40:0]        vaddr;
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
        vaddr:     sq[j].vaddr[40:0],
        paddr:     sq[j].paddr
      };
      sq_sc_v[j] = SCEW'(e_j);
    end
  end
  ttg_onehot_mux #(.N(SQ), .W(SCEW)) u_sc_mux (.sel(sc_oh_unrot), .data(sq_sc_v), .out(sc_sel_bits));
  assign sc_d_ent   = lp_sc_ent_t'(sc_sel_bits);
  assign sc_d_vaddr = stq_unpack_va(sc_d_ent.vaddr, sc_idx_unrot, sq_nc);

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

  always_comb begin
    for (int m = 0; m < NWBP; m++) wp_acc_w[m] = wp_pv[m] && (nfree_l3 > NF_W'(m));
  end
  assign wp_acc = wp_acc_w;
  assign wp_oh  = wp_oh_w;
  ttg_popcount #(.N(NWBP), .CW(WC_W)) u_wpc (.bits(wp_acc_w), .count(wp_cnt));

  // ---- Non-critical WBP fields (vaddr/rob/pf/ma) via 4xWBGW + 4->1 mux ----
  typedef struct packed {
    logic [XLEN_BITS-1:0] vaddr;
    logic [ROBW-1:0]      rob_idx;
    logic                 rob_flag;
    logic                 pf;
    logic                 ma;
  } lp_wb_ent_t;
  localparam int WBEW  = $bits(lp_wb_ent_t);
  localparam int WBGRP = 4;
  localparam int WBGW  = (LQ + WBGRP - 1) / WBGRP;

  logic [WBEW-1:0] ldq_wb_v [LQ];
  always_comb begin
    for (int e = 0; e < LQ; e++) begin
      lp_wb_ent_t ent_e;
      ent_e = '{
        vaddr:    ldq_q[e].vaddr,
        rob_idx:  ldq_q[e].rob_idx,
        rob_flag: ldq_q[e].rob_flag,
        pf:       ldq_q[e].pf,
        ma:       ldq_q[e].ma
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

  lp_wb_lr_t wp_lr [NWBP];
  always_comb begin
    logic [WBLW-1:0] lr1_bits;
    wp_dest[0]    = p0_dest;
    wp_dest_en[0] = p0_de;
    wp_res[0]     = p0_val;
    wp_isw[0]     = p0_isw;
    wp_ish[0]     = p0_ish;
    wp_lr[0]      = p0_lr;

    wp_dest[1]    = {PRFW{no_exh}}      & sec_dest;
    wp_dest_en[1] = no_exh && sec_de;
    wp_res[1]     = {XLEN_BITS{no_exh}} & sec_val;
    wp_isw[1]     = no_exh && sec_isw;
    wp_ish[1]     = no_exh && sec_ish;
    lr1_bits      = {WBLW{no_exh}}      & WBLW'(sec_lr);
    for (int b = 0; b < NBANK; b++) begin
      wp_dest[1]    = wp_dest[1]    | ({PRFW{exh_b[b]}}      & nob_dest[b]);
      wp_dest_en[1] = wp_dest_en[1] | (exh_b[b] && nob_de[b]);
      wp_res[1]     = wp_res[1]     | ({XLEN_BITS{exh_b[b]}} & nob_val[b]);
      wp_isw[1]     = wp_isw[1]     | (exh_b[b] && nob_isw[b]);
      wp_ish[1]     = wp_ish[1]     | (exh_b[b] && nob_ish[b]);
      lr1_bits      = lr1_bits      | ({WBLW{exh_b[b]}}      & WBLW'(nob_lr[b]));
    end
    wp_lr[1] = lp_wb_lr_t'(lr1_bits);
  end
  assign wp_wk_dest = wp_dest;
  assign wp_wk_en   = wp_dest_en;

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

  // ---- Final per-port selection: pure-FF L3 direct > WBP[0..NWBP-1] > lowest-priority SC / lp_amo ----
  logic [NLD-1:0]  sc_port_oh, kind_sc;
  logic [NWBP-1:0] wp_here_diag [NLD];
  logic [NWBP-1:0] wp_here_ctrl [NLD];
  logic [NLD-1:0]  kind_sc_diag, kind_sc_ctrl;

  logic                 r0_v, r0_de, r0_isw, r0_ish;
  logic [PRFW-1:0]      r0_dest;
  logic [XLEN_BITS-1:0] r0_res;
  logic                 r1_v, r1_de, r1_isw, r1_ish;
  logic [PRFW-1:0]      r1_dest;
  logic [XLEN_BITS-1:0] r1_res;

  always_comb begin
    logic                    sc_int_wr, sc_ok_r0, sc_ok_r1, sc_ok_r2;
    logic                    sc_live_r0, sc_live_r1, sc_live_r2, sc_if_p0;
    logic [PRF_BANK_NUM-1:0] int_post_wp0_ge1, int_post_wp2_ge1;
    logic                    r1_sv, r1_sde, r1_sisw, r1_sish;
    logic [PRFW-1:0]         r1_sdest;
    logic [XLEN_BITS-1:0]    r1_sres;
    logic [NBANK-1:0]        r1_bv, r1_bde, r1_bisw, r1_bish;
    logic [PRFW-1:0]         r1_bdest [NBANK];
    logic [XLEN_BITS-1:0]    r1_bres  [NBANK];

    for (int b = 0; b < PRF_BANK_NUM; b++) begin
      logic w0_ib, w1_ib;
      w0_ib               = win0_in_b[FPRF_WR_BANK_NUM + b];
      w1_ib               = |(wp_oh1 & wbp_cls_in[FPRF_WR_BANK_NUM + b]);
      int_post_wp0_ge1[b] = w0_ib ? int_rem_ge2[b] : int_rem_ge1[b];
      int_post_wp2_ge1[b] = (!w0_ib && !w1_ib) ? int_rem_ge1[b]
                          : ((w0_ib ^ w1_ib)   ? int_rem_ge2[b] : 1'b0);
    end
    sc_int_wr  = !sc_pf && !sc_ma && sc_dest_en && (sc_dest != PRFW'(0)) && (sc_dest < PRFW'(PRF_NUM));
    sc_ok_r0   = !sc_int_wr || int_rem_ge1[sc_dest[1:0]];
    sc_ok_r1   = !sc_int_wr || int_post_wp0_ge1[sc_dest[1:0]];
    sc_ok_r2   = !sc_int_wr || int_post_wp2_ge1[sc_dest[1:0]];
    sc_live_r0 = sc_amo_live && sc_ok_r0;
    sc_live_r1 = sc_amo_live && sc_ok_r1;
    sc_live_r2 = sc_amo_live && sc_ok_r2;

    sc_if_p0 = sc_live_r1 && wp_pv0;
    r0_v     = wp_pv0 || sc_live_r0;
    r0_dest  = wp_pv0 ? p0_dest : ({PRFW{sc_live_r0}} & sc_dest);
    r0_de    = wp_pv0 ? p0_de   : (sc_live_r0 && sc_dest_en);
    r0_res   = wp_pv0 ? p0_val  : ({XLEN_BITS{sc_live_r0}} & sc_res);
    r0_isw   = wp_pv0 && p0_isw;
    r0_ish   = wp_pv0 && p0_ish;

    r1_sv    = sec_pv || sc_if_p0;
    r1_sdest = sec_pv ? sec_dest : ({PRFW{sc_if_p0}} & sc_dest);
    r1_sde   = sec_pv ? sec_de   : (sc_if_p0 && sc_dest_en);
    r1_sres  = sec_pv ? sec_val  : ({XLEN_BITS{sc_if_p0}} & sc_res);
    r1_sisw  = sec_pv && sec_isw;
    r1_sish  = sec_pv && sec_ish;
    for (int b = 0; b < NBANK; b++) begin
      r1_bv[b]    = nob_pv[b] || sc_if_p0;
      r1_bdest[b] = nob_pv[b] ? nob_dest[b] : ({PRFW{sc_if_p0}} & sc_dest);
      r1_bde[b]   = nob_pv[b] ? nob_de[b]   : (sc_if_p0 && sc_dest_en);
      r1_bres[b]  = nob_pv[b] ? nob_val[b]  : ({XLEN_BITS{sc_if_p0}} & sc_res);
      r1_bisw[b]  = nob_pv[b] && nob_isw[b];
      r1_bish[b]  = nob_pv[b] && nob_ish[b];
    end

    r1_v    = (no_exh && r1_sv)   || (|(exh_b & r1_bv));
    r1_de   = (no_exh && r1_sde)  || (|(exh_b & r1_bde));
    r1_isw  = (no_exh && r1_sisw) || (|(exh_b & r1_bisw));
    r1_ish  = (no_exh && r1_sish) || (|(exh_b & r1_bish));
    r1_dest = {PRFW{no_exh}}      & r1_sdest;
    r1_res  = {XLEN_BITS{no_exh}} & r1_sres;
    for (int b = 0; b < NBANK; b++) begin
      r1_dest = r1_dest | ({PRFW{exh_b[b]}}      & r1_bdest[b]);
      r1_res  = r1_res  | ({XLEN_BITS{exh_b[b]}} & r1_bres[b]);
    end

    if (NWBP == 2) begin
      logic sc_r0, sc_r1, sc_r2;
      sc_r0       = sc_live_r0 && !wp_pv0;
      sc_r1       = sc_live_r1 &&  wp_pv0 && !wp_pv1;
      sc_r2       = sc_live_r2 &&  wp_pv1;
      sc_amo_fire = (sc_r0 && fr_pv[0]) || (sc_r1 && fr_pv[1]) || (sc_r2 && fr_pv[2]);
      sc_port_oh  = ({NLD{sc_r0}} & fr_oh[0]) | ({NLD{sc_r1}} & fr_oh[1]) | ({NLD{sc_r2}} & fr_oh[2]);
    end else begin
      logic sc_bank_ok_gen;
      sc_bank_ok_gen = (wp_cnt == '0) ? sc_ok_r0 : ((wp_cnt == 1) ? sc_ok_r1 : sc_ok_r2);
      sc_amo_fire    = 1'b0;
      sc_port_oh     = '0;
      for (int p = 0; p < NLD; p++) begin
        if (sc_amo_live && sc_bank_ok_gen && (int'(wp_cnt) == p) && fr_pv[p]) begin
          sc_amo_fire = 1'b1;
          sc_port_oh  = fr_oh[p];
        end
      end
    end
    sc_fire      = sc_amo_fire && sc_req_live;
    amo_wb_fire  = sc_amo_fire && amo_wb_v;
    kind_sc      = sc_amo_fire ? sc_port_oh : '0;
    kind_sc_diag = kind_sc;
    kind_sc_ctrl = kind_sc;

    for (int p = 0; p < NLD; p++) begin
      logic [XLEN_BITS-1:0] wp_sc_diag, wp_sc_res;
      logic [PRFW-1:0]      wp_sc_dest;
      logic [ROBW-1:0]      wp_sc_rob;
      logic                 wp_sc_valid, wp_sc_rob_flag, wp_sc_dest_en, wp_sc_pf_ld, wp_sc_pf_st;
      logic                 wp_sc_ma_ld, wp_sc_ma_st, wp_sc_isw, wp_sc_ish;
      for (int m = 0; m < NWBP; m++) begin
        logic wh;
        wh                 = wp_acc_w[m] && fr_oh[m][p];
        wp_here_diag[p][m] = wh;
        wp_here_ctrl[p][m] = wh;
      end
      wp_sc_diag     = ({XLEN_BITS{kind_sc_diag[p]}} & sc_diag);
      wp_sc_rob      = ({ROBW{kind_sc_ctrl[p]}}      & sc_rob);
      wp_sc_rob_flag = (kind_sc_ctrl[p] && sc_rob_flag);
      wp_sc_pf_ld    = 1'b0;
      wp_sc_pf_st    = (kind_sc_ctrl[p] && sc_pf);
      wp_sc_ma_ld    = 1'b0;
      wp_sc_ma_st    = (kind_sc_ctrl[p] && sc_ma);
      for (int m = 0; m < NWBP; m++) begin
        wp_sc_diag     = wp_sc_diag     | ({XLEN_BITS{wp_here_diag[p][m]}} & wp_ent[m].vaddr);
        wp_sc_rob      = wp_sc_rob      | ({ROBW{wp_here_ctrl[p][m]}}      & wp_ent[m].rob_idx);
        wp_sc_rob_flag = wp_sc_rob_flag | (wp_here_ctrl[p][m] && wp_ent[m].rob_flag);
        wp_sc_pf_ld    = wp_sc_pf_ld    | (wp_here_ctrl[p][m] && wp_ent[m].pf);
        wp_sc_ma_ld    = wp_sc_ma_ld    | (wp_here_ctrl[p][m] && wp_ent[m].ma);
      end
      if (NWBP == 2) begin
        logic f0, f1, f2, r2_en;
        f0    = fr_oh[0][p];
        f1    = fr_oh[1][p];
        f2    = fr_oh[2][p];
        r2_en = f2 && sc_live_r2 && wp_pv1;
        wp_sc_valid   = (f0 && r0_v)   || (f1 && r1_v)   || r2_en;
        wp_sc_dest_en = (f0 && r0_de)  || (f1 && r1_de)  || (r2_en && sc_dest_en);
        wp_sc_isw     = (f0 && r0_isw) || (f1 && r1_isw);
        wp_sc_ish     = (f0 && r0_ish) || (f1 && r1_ish);
        wp_sc_dest    = ({PRFW{f0}}      & r0_dest) | ({PRFW{f1}}      & r1_dest) | ({PRFW{r2_en}}      & sc_dest);
        wp_sc_res     = ({XLEN_BITS{f0}} & r0_res)  | ({XLEN_BITS{f1}} & r1_res)  | ({XLEN_BITS{r2_en}} & sc_res);
      end else begin
        wp_sc_valid   = (|wp_here_ctrl[p]) || kind_sc_ctrl[p];
        wp_sc_res     = ({XLEN_BITS{kind_sc_ctrl[p]}} & sc_res);
        wp_sc_dest    = ({PRFW{kind_sc_ctrl[p]}}      & sc_dest);
        wp_sc_dest_en = (kind_sc_ctrl[p] && sc_dest_en);
        wp_sc_isw     = 1'b0;
        wp_sc_ish     = 1'b0;
        for (int m = 0; m < NWBP; m++) begin
          wp_sc_res     = wp_sc_res     | ({XLEN_BITS{wp_here_ctrl[p][m]}} & wp_res[m]);
          wp_sc_dest    = wp_sc_dest    | ({PRFW{wp_here_ctrl[p][m]}}      & wp_dest[m]);
          wp_sc_dest_en = wp_sc_dest_en | (wp_here_ctrl[p][m] && wp_dest_en[m]);
          wp_sc_isw     = wp_sc_isw     | (wp_here_ctrl[p][m] && wp_isw[m]);
          wp_sc_ish     = wp_sc_ish     | (wp_here_ctrl[p][m] && wp_ish[m]);
        end
      end
      // W12: L3 metadata comes directly from pure-FF lp_l3 (eliminates 4x24:1 g_l3_mux!).
      // wb_diag[p] is unused in exu_ctrl/prf/rob; faulting L3 loads carry vaddr in wbd_data[p].
      wb_valid[p]    = wbd_v[p] || wp_sc_valid;
      wb_result[p]   = wbd_v[p] ? wbd_data[p]     : wp_sc_res;
      wb_diag[p]     = wbd_v[p] ? wbd_data[p]     : wp_sc_diag;
      wb_dest[p]     = wbd_v[p] ? l3_dest_in[p]   : wp_sc_dest;
      wb_rob[p]      = wbd_v[p] ? l3_rob_idx[p]   : wp_sc_rob;
      wb_rob_flag[p] = wbd_v[p] ? l3_rob_flag[p]  : wp_sc_rob_flag;
      wb_dest_en[p]  = wbd_v[p] ? l3_dest_en_in[p] : wp_sc_dest_en;
      wb_pf_load[p]  = wbd_v[p] ? l3_pf[p]        : wp_sc_pf_ld;
      wb_pf_store[p] = wbd_v[p] ? 1'b0            : wp_sc_pf_st;
      wb_ma_load[p]  = wbd_v[p] ? l3_ma[p]        : wp_sc_ma_ld;
      wb_ma_store[p] = wbd_v[p] ? 1'b0            : wp_sc_ma_st;
      wb_isw[p]      = wbd_v[p] ? l3_isw[p]       : wp_sc_isw;
      wb_ish[p]      = wbd_v[p] ? l3_ish[p]       : wp_sc_ish;
    end
  end

  // ---- bookkeeping: direct one-hot wb_go and STQ completions ----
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
    lr1_v        = 1'b0;
    lr1_addr     = '0;
    lr1_rob_idx  = '0;
    lr1_rob_flag = 1'b0;
    lr2_v        = 1'b0;
    lr2_addr     = '0;
    lr2_rob_idx  = '0;
    lr2_rob_flag = 1'b0;
    sc_clr       = sc_fire && !sc_pf_q && !sc_ma_q;
    for (int p = 0; p < NLD; p++) begin
      if (wbd_v[p] && l3_lrsc[p] && !l3_pf[p] && !l3_ma[p]) begin
        lr1_v        = 1'b1;
        lr1_addr     = l3_paddr[p];
        lr1_rob_idx  = l3_rob_idx[p];
        lr1_rob_flag = l3_rob_flag[p];
      end
    end
    if (NWBP == 2) begin
      logic             lr_hit0, lr_hit1, sec_lr_ok;
      logic [NBANK-1:0] nob_lr_ok;
      sec_lr_ok = sec_pv && sec_lr.lr_ok;
      for (int b = 0; b < NBANK; b++) nob_lr_ok[b] = nob_pv[b] && nob_lr[b].lr_ok;
      lr_hit0      = fr_pv[0] && wp_pv0 && p0_lr.lr_ok;
      lr_hit1      = fr_pv[1] && ((no_exh && sec_lr_ok) || (|(exh_b & nob_lr_ok)));
      lr2_v        = lr_hit0 || lr_hit1;
      lr2_addr     = lr_hit1 ? wp_lr[1].paddr    : ({PA_BITS{lr_hit0}} & p0_lr.paddr);
      lr2_rob_idx  = lr_hit1 ? wp_lr[1].rob_idx  : ({ROBW{lr_hit0}}    & p0_lr.rob_idx);
      lr2_rob_flag = lr_hit1 ? wp_lr[1].rob_flag : (lr_hit0 && p0_lr.rob_flag);
    end else begin
      for (int m = 0; m < NWBP; m++) begin
        if (wp_acc_w[m] && wp_lr[m].lr_ok) begin
          lr2_v        = 1'b1;
          lr2_addr     = wp_lr[m].paddr;
          lr2_rob_idx  = wp_lr[m].rob_idx;
          lr2_rob_flag = wp_lr[m].rob_flag;
        end
      end
    end
  end

`ifndef SYNTHESIS
  logic [XLEN_BITS-1:0] sva_sc_vaddr;
  assign sva_sc_vaddr = stq_unpack_va(sq[sc_req_idx_q].vaddr[40:0], sc_req_idx_q, sq_nc);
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

  for (genvar p = 0; p < NLD; p++) begin : g_l3_pre_sva
    assert property (@(posedge clk) disable iff (!rst_n)
      (wbd_v[p] && !wbd_hasdata[p]) |->
        ((ldq_q[wbd_idx[p]].pf || ldq_q[wbd_idx[p]].ma) && (wbd_data[p] == ldq_q[wbd_idx[p]].vaddr)))
      else $error("[lp_wb] port %0d: !wbd_hasdata without ldq pf/ma or vaddr mismatch", p);
    assert property (@(posedge clk) disable iff (!rst_n)
      (wbd_v[p] && (ldq_q[wbd_idx[p]].pf || ldq_q[wbd_idx[p]].ma)) |-> !wbd_hasdata[p])
      else $error("[lp_wb] port %0d: ldq pf/ma with wbd_hasdata=1", p);
    assert property (@(posedge clk) disable iff (!rst_n)
      wbd_v[p] |->
        ((l3_is_fp[p]     == (!ldq_q[wbd_idx[p]].pf && !ldq_q[wbd_idx[p]].ma &&
                              (ldq_q[wbd_idx[p]].dest_preg >= PRFW'(FP_TAG_BASE)))) &&
         (l3_is_int[p]    == (!ldq_q[wbd_idx[p]].pf && !ldq_q[wbd_idx[p]].ma &&
                              (ldq_q[wbd_idx[p]].dest_preg != PRFW'(0)) &&
                              (ldq_q[wbd_idx[p]].dest_preg < PRFW'(PRF_NUM)))) &&
         (!(l3_is_fp[p] || l3_is_int[p]) || (l3_fp_bank[p] == ldq_q[wbd_idx[p]].dest_preg[1:0])) &&
         (l3_dest_in[p]   == ((ldq_q[wbd_idx[p]].pf || ldq_q[wbd_idx[p]].ma)
                              ? PRFW'(0) : ldq_q[wbd_idx[p]].dest_preg)) &&
         (l3_dest_en_in[p] == (!(ldq_q[wbd_idx[p]].pf || ldq_q[wbd_idx[p]].ma) &&
                               (ldq_q[wbd_idx[p]].dest_preg != '0))) &&
         (l3_rob_idx[p]   == ldq_q[wbd_idx[p]].rob_idx) &&
         (l3_rob_flag[p]  == ldq_q[wbd_idx[p]].rob_flag) &&
         (l3_pf[p]        == ldq_q[wbd_idx[p]].pf) &&
         (l3_ma[p]        == ldq_q[wbd_idx[p]].ma) &&
         (l3_lrsc[p]      == ldq_q[wbd_idx[p]].lrsc) &&
         (!(l3_lrsc[p] && !l3_pf[p] && !l3_ma[p]) || (l3_paddr[p] == ldq_q[wbd_idx[p]].paddr)) &&
         (l3_isw[p]       == (ldq_q[wbd_idx[p]].func3[1:0] == 2'd2)) &&
         (l3_ish[p]       == (ldq_q[wbd_idx[p]].func3[1:0] == 2'd1))))
      else $error("[lp_wb] W12 pure-FF l3_* mismatch vs ldq_q[%0d] on port %0d", wbd_idx[p], p);
  end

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
  for (genvar b = 0; b < PRF_BANK_NUM; b++) begin : g_int_wr_bank_sva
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
      ({2'b0, f2i_due_now_bank[b]} + dbg_l3_int_b) <= 3'd2)
      else $error("[lp_wb] INT bank %0d: f2i_due_now=%0d + l3_int=%0d > 2",
                  b, f2i_due_now_bank[b], dbg_l3_int_b);
    assert property (@(posedge clk) disable iff (!rst_n)
      ({2'b0, f2i_due_now_bank[b]} + dbg_wb_int_b) <= 3'd2)
      else $error("[lp_wb] INT bank %0d: f2i_due_now=%0d + total_ld_int=%0d > 2",
                  b, f2i_due_now_bank[b], dbg_wb_int_b);
  end
  assert property (@(posedge clk) disable iff (!rst_n)
    $onehot0(exh_b) && $onehot0(wp_oh0) && $onehot0(wp_oh1) && ((wp_oh0 & wp_oh1) == '0))
    else $error("[lp_wb] Track B direct-vector onehot0/disjoint violated: exh_b=%b oh0=%h oh1=%h",
                exh_b, wp_oh0, wp_oh1);
  for (genvar m = 0; m < NWBP; m++) begin : g_wp_dest_sva
    logic [PRFW-1:0]      sva_dp;
    logic [XLEN_BITS-1:0] sva_res;
    logic [2:0]           sva_f3;
    logic [OW-1:0]        sva_off;
    logic                 sva_raw, sva_flt, sva_lrsc;
    logic [PA_BITS-1:0]   sva_pa;
    always_comb begin
      sva_dp   = '0;
      sva_res  = '0;
      sva_f3   = '0;
      sva_off  = '0;
      sva_raw  = 1'b0;
      sva_lrsc = 1'b0;
      sva_pa   = '0;
      for (int e = 0; e < LQ; e++) begin
        if (wp_oh_w[m][e]) begin
          sva_dp   = ldq_q[e].dest_preg;
          sva_res  = ldq_res[e];
          sva_f3   = ldq_q[e].func3;
          sva_off  = ldq_q[e].rwait[OW-1:0];
          sva_raw  = ldq_q[e].res_raw;
          sva_lrsc = ldq_q[e].lrsc;
          sva_pa   = ldq_q[e].paddr;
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
         (wp_ish[m] == (sva_f3[1:0] == 2'd1)) &&
         (wp_lr[m].lr_ok == (sva_lrsc && !sva_flt)) &&
         (!wp_lr[m].lr_ok || ((wp_lr[m].paddr == sva_pa) &&
                              (wp_lr[m].rob_idx == wp_ent[m].rob_idx) &&
                              (wp_lr[m].rob_flag == wp_ent[m].rob_flag)))))
      else $error("[lp_wb] Track B fast wp[%0d] mismatch vs wp_oh_w", m);
  end
  for (genvar e = 0; e < LQ; e++) begin : g_wbp_cls_sva
    logic sva_fp_e, sva_int_e;
    assign sva_fp_e  = !ldq_q[e].pf && !ldq_q[e].ma && (ldq_q[e].dest_preg >= PRFW'(FP_TAG_BASE));
    assign sva_int_e = !ldq_q[e].pf && !ldq_q[e].ma && (ldq_q[e].dest_preg != PRFW'(0)) &&
                       (ldq_q[e].dest_preg < PRFW'(PRF_NUM));
    assert property (@(posedge clk) disable iff (!rst_n)
      (wbp_cls_in[WBP_NCLS - 1][e] == (wbp_vec[e] && !sva_fp_e && !sva_int_e)) &&
      (wbp_cls_in[0][e] == (wbp_vec[e] && sva_fp_e  && (ldq_q[e].dest_preg[1:0] == 2'd0))) &&
      (wbp_cls_in[1][e] == (wbp_vec[e] && sva_fp_e  && (ldq_q[e].dest_preg[1:0] == 2'd1))) &&
      (wbp_cls_in[2][e] == (wbp_vec[e] && sva_fp_e  && (ldq_q[e].dest_preg[1:0] == 2'd2))) &&
      (wbp_cls_in[3][e] == (wbp_vec[e] && sva_fp_e  && (ldq_q[e].dest_preg[1:0] == 2'd3))) &&
      (wbp_cls_in[4][e] == (wbp_vec[e] && sva_int_e && (ldq_q[e].dest_preg[1:0] == 2'd0))) &&
      (wbp_cls_in[5][e] == (wbp_vec[e] && sva_int_e && (ldq_q[e].dest_preg[1:0] == 2'd1))) &&
      (wbp_cls_in[6][e] == (wbp_vec[e] && sva_int_e && (ldq_q[e].dest_preg[1:0] == 2'd2))) &&
      (wbp_cls_in[7][e] == (wbp_vec[e] && sva_int_e && (ldq_q[e].dest_preg[1:0] == 2'd3))))
      else $error("[lp_wb] v4a wbp_cls_in mismatch on entry %0d", e);
  end
`endif

endmodule

`default_nettype wire
