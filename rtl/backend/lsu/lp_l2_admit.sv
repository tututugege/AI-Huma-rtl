// Ref: back-end/Lsu/LsuPipeWriteback.cpp  RealLsu (L2->L3 bank-cap=2 admission + C3 shadow / s3_pend_q)
`default_nettype none

// Cycle-2 L2/L3 admission & Cycle-3 shadow builder of the staged LSU:
//   - Parallel 2-bit unary cap=2 admission per FP & INT write bank (L2b STLF > DCache HIT), deferring excess to WBP.
//   - Builds pure-FF L3 write-back metadata (`wbd_*` incl. `wbd_ma`, `wbd_lrsc`, `wbd_kill`) so lp_wb drops g_l3_mux.
//   - Latches `s3_pend_q[NLD]` (latch-killed on `!l2a_kill`, internal epoch pruned, pre-registered 5b `l_h5`).
module lp_l2_admit
  import ttg_cfg_pkg::*;
  import lp_pkg::*;
  import ttg_util_pkg::ttg_rob_younger;
  import memcpu_pkg::REPLAY_HIT;
(
  input  logic                clk,
  input  logic                rst_n,
  input  logic                rb_flush,
  input  logic                dec_mispred,
  input  logic [ROBW-1:0]     dec_rob_idx,
  input  logic                dec_rob_flag,
  input  logic [1:0]          fpu_due_next_bank [FPRF_WR_BANK_NUM],
  input  logic [PRF_BANK_NUM-1:0] f2i_due_next_bank,
  /* verilator lint_off UNUSEDSIGNAL */  // only relevant L2/LDQ/TLB fields read
  input  lp_pl12_t            pl12_q [NLD],
  input  logic [NLD-1:0]      l2_alive,
  input  logic [NLD-1:0]      l2a_kill,
  input  lp_l2dec_t           l2a_dec [NLD],
  input  lp_pl2b_t            pl2b_q [NLD],
  input  logic [PRFW-1:0]     pl2b_dest [NLD],
  input  logic [ROBW-1:0]     pl2b_rob_idx [NLD],
  input  logic [NLD-1:0]      pl2b_rob_flag,
  input  logic [NLD-1:0]      pl2b_lrsc,
  input  lp_l2dec_t           l2b_dec [NLD],
  input  logic [NLD-1:0]      wbd_l2b,
  input  logic [XLEN_BITS-1:0] fwd_data [NLD],
  input  logic [NLD-1:0]      dcl_valid,
  input  logic [31:0]         dcl_req_id [NLD],
  input  logic [XLEN_BITS-1:0] dcl_data [NLD],
  input  logic [1:0]          dcl_replay [NLD],
  input  logic [LQ-1:0]       dcw_st,
  input  logic [LQ-1:0]       kill_cur,
  input  lp_ldq_t             ldq_q [LQ],
  input  lp_tl_t              tl_l [NLD],
  /* verilator lint_on UNUSEDSIGNAL */
  input  logic [NLD-1:0]      cam_syn_nopa,
  input  logic [31:0]         cam_syn_mask [NLD],
  output lp_l2dec_t           l2a_dec_eff [NLD],
  output lp_l2dec_t           l2b_dec_eff [NLD],
  output logic [NLD-1:0]      wbd_l2a,
  output logic [NLD-1:0]      wbd_l2b_ep,
  output logic [NLD-1:0]      l2a_ma_wbp,
  output logic [NLD-1:0]      rs_busy_eff,
  output logic [NLD-1:0]      wbd_v,
  output logic [NLD-1:0]      wbd_kill,
  output logic [LQW-1:0]      wbd_idx      [NLD],
  output logic [LQ-1:0]       wbd_idx_oh   [NLD],
  output logic [EPW-1:0]      wbd_ep       [NLD],
  output logic [NLD-1:0]      wbd_hasdata,
  output logic [NLD-1:0]      wbd_raw,
  output logic [OW-1:0]       wbd_off      [NLD],
  output logic [2:0]          wbd_f3       [NLD],
  output logic [XLEN_BITS-1:0] wbd_data    [NLD],
  output logic [NLD-1:0]      wbd_is_fp,
  output logic [NLD-1:0]      wbd_is_int,
  output logic [PRFW-1:0]     wbd_dest     [NLD],
  output logic [NLD-1:0]      wbd_dest_en,
  output logic [ROBW-1:0]     wbd_rob_idx  [NLD],
  output logic [NLD-1:0]      wbd_rob_flag,
  output logic [NLD-1:0]      wbd_from_dc,
  output logic [NLD-1:0]      wbd_fp_defer,
  output logic [NLD-1:0]      wbd_pf,
  output logic [NLD-1:0]      wbd_ma,
  output logic [NLD-1:0]      wbd_lrsc,
  output logic [NLD-1:0]      wbd_pa_v,
  output logic [NLD-1:0]      wbd_mmio,
  output logic [PA_BITS-1:0]  wbd_paddr    [NLD],
  output logic [7:0]          wbd_bmask8   [NLD],
  output logic [NLD-1:0]      wbd_syn_nopa,
  output logic [31:0]         wbd_syn_mask [NLD],
  output lp_s3pend_t          s3_pend_q    [NLD]
);

  function automatic logic [3:0] unary_cap2_allow4(
    input logic       ge1,
    input logic       ge2,
    input logic [2:0] req
  );
    logic [3:0] al;
    logic       none2, le1_3, none3;
    none2 = !req[0] && !req[1];
    none3 = none2 && !req[2];
    le1_3 = ~((req[0] & req[1]) | (req[0] & req[2]) | (req[1] & req[2]));
    al[0] = ge1;
    al[1] = ge2 || (ge1 && !req[0]);
    al[2] = (ge2 && !(req[0] && req[1])) || (ge1 && none2);
    al[3] = (ge2 && le1_3) || (ge1 && none3);
    return al;
  endfunction

  lp_s3pend_t     s3_pend_d [NLD];
  logic [NLD-1:0] wbd_l2, rs_dir_raw, fp_defer_l2b, fp_defer_rs, int_defer_l2b, int_defer_rs;
  logic [LQW-1:0] rs_idx [NLD];

  always_comb begin
    logic [FPRF_WR_BANK_NUM-1:0]           cap_ge1, cap_ge2, rem2_ge1, rem2_ge2;
    logic [FPRF_WR_BANK_NUM-1:0][NLD-1:0]  l2b_b_req, l2b_b_al, rs_b_req, rs_b_al;
    logic [PRF_BANK_NUM-1:0]               icap_ge1, icap_ge2, irem2_ge1, irem2_ge2;
    logic [PRF_BANK_NUM-1:0][NLD-1:0]      l2b_ib_req, l2b_ib_al, rs_ib_req, rs_ib_al;
    logic [NLD-1:0]                        l2b_is_fp, l2b_is_int, rs_is_fp, rs_is_int, wbd_l2a_raw;
    logic [1:0]                            l2b_bank [NLD], rs_bank [NLD];

    for (int b = 0; b < FPRF_WR_BANK_NUM; b++) begin
      cap_ge2[b] = (fpu_due_next_bank[b] == 2'd0);
      cap_ge1[b] = (fpu_due_next_bank[b] <= 2'd1);
    end
    for (int b = 0; b < PRF_BANK_NUM; b++) begin
      icap_ge2[b] = !f2i_due_next_bank[b];
      icap_ge1[b] = 1'b1;
    end

    // Pass 1 (parallel across banks 0..3): L2b STLF forwards (pure-FF pl2b_dest!)
    for (int p = 0; p < NLD; p++) begin
      l2b_is_fp[p]  = (pl2b_dest[p] >= PRFW'(FP_TAG_BASE));
      l2b_is_int[p] = (pl2b_dest[p] != PRFW'(0)) && (pl2b_dest[p] < PRFW'(PRF_NUM));
      l2b_bank[p]   = pl2b_dest[p][1:0];
    end
    for (int b = 0; b < FPRF_WR_BANK_NUM; b++) begin
      logic l2b_zero_b, l2b_le1_b;
      for (int p = 0; p < NLD; p++) begin
        l2b_b_req[b][p] = wbd_l2b[p] && l2b_is_fp[p] && (l2b_bank[p] == 2'(b));
      end
      l2b_b_al[b] = unary_cap2_allow4(cap_ge1[b], cap_ge2[b], l2b_b_req[b][2:0]);
      l2b_zero_b  = ~(|l2b_b_req[b]);
      l2b_le1_b   = ~((l2b_b_req[b][0] & l2b_b_req[b][1]) | (l2b_b_req[b][0] & l2b_b_req[b][2]) |
                      (l2b_b_req[b][0] & l2b_b_req[b][3]) | (l2b_b_req[b][1] & l2b_b_req[b][2]) |
                      (l2b_b_req[b][1] & l2b_b_req[b][3]) | (l2b_b_req[b][2] & l2b_b_req[b][3]));
      rem2_ge2[b] = cap_ge2[b] && l2b_zero_b;
      rem2_ge1[b] = (cap_ge2[b] && l2b_le1_b) || (cap_ge1[b] && l2b_zero_b);
    end
    for (int b = 0; b < PRF_BANK_NUM; b++) begin
      logic l2b_izero_b, l2b_ile1_b;
      for (int p = 0; p < NLD; p++) begin
        l2b_ib_req[b][p] = wbd_l2b[p] && l2b_is_int[p] && (l2b_bank[p] == 2'(b));
      end
      l2b_ib_al[b] = unary_cap2_allow4(icap_ge1[b], icap_ge2[b], l2b_ib_req[b][2:0]);
      l2b_izero_b  = ~(|l2b_ib_req[b]);
      l2b_ile1_b   = ~((l2b_ib_req[b][0] & l2b_ib_req[b][1]) | (l2b_ib_req[b][0] & l2b_ib_req[b][2]) |
                       (l2b_ib_req[b][0] & l2b_ib_req[b][3]) | (l2b_ib_req[b][1] & l2b_ib_req[b][2]) |
                       (l2b_ib_req[b][1] & l2b_ib_req[b][3]) | (l2b_ib_req[b][2] & l2b_ib_req[b][3]));
      irem2_ge2[b] = icap_ge2[b] && l2b_izero_b;
      irem2_ge1[b] = (icap_ge2[b] && l2b_ile1_b) || (icap_ge1[b] && l2b_izero_b);
    end

    for (int p = 0; p < NLD; p++) begin
      logic l2b_defer_p;
      fp_defer_l2b[p]  = wbd_l2b[p] && l2b_is_fp[p]  && !l2b_b_al[l2b_bank[p]][p];
      int_defer_l2b[p] = wbd_l2b[p] && l2b_is_int[p] && !l2b_ib_al[l2b_bank[p]][p];
      l2b_defer_p      = fp_defer_l2b[p] || int_defer_l2b[p];
      l2b_dec_eff[p]   = l2b_dec[p];
      if (l2b_defer_p) l2b_dec_eff[p].act = L2_WBP;
      wbd_l2b_ep[p]    = wbd_l2b[p] && !l2b_defer_p;
      // A1-v2: ZERO DTLB in L2a! Only pure-FF misaligned loads claim wbd_l2a; DTLB PF/miss/MMIO verify in C3!
      wbd_l2a_raw[p] = l2_alive[p] && pl12_q[p].ma;
      wbd_l2a[p]     = wbd_l2a_raw[p] && !wbd_l2b_ep[p];
      l2a_ma_wbp[p]  = pl12_q[p].v && pl12_q[p].ma && wbd_l2b_ep[p];
      l2a_dec_eff[p] = l2a_dec[p];
      if (wbd_l2a[p]) l2a_dec_eff[p].act = L2_WBD;
      wbd_l2[p]      = wbd_l2b_ep[p] || wbd_l2a_raw[p];
    end

    // Pass 2 (parallel across banks 0..3): DCache Track-1 fast utag HIT completions (ZERO DTLB!)
    for (int p = 0; p < NLD; p++) begin
      logic rs_in_range, rs_pl12_same, rs_l2a_dcw;
      rs_in_range   = (dcl_req_id[p][LMW-1:0] < LMW'(LQ));
      rs_idx[p]     = dcl_req_id[p][LQW-1:0];
      rs_pl12_same  = l2_alive[p] && (pl12_q[p].ldq == rs_idx[p]);
      rs_l2a_dcw    = rs_pl12_same && (l2a_dec[p].act == L2_DCW);
      rs_dir_raw[p] = dcl_valid[p] && !dcl_req_id[p][31] && rs_in_range &&
                      (dcw_st[rs_idx[p]] || rs_l2a_dcw) &&
                      (dcl_req_id[p][LMW +: EPW] == ldq_q[rs_idx[p]].epoch) &&
                      (dcl_replay[p] == REPLAY_HIT) && !wbd_l2[p];
      rs_is_fp[p]   = !ldq_q[rs_idx[p]].pf && !ldq_q[rs_idx[p]].ma &&
                      (ldq_q[rs_idx[p]].dest_preg >= PRFW'(FP_TAG_BASE));
      rs_is_int[p]  = !ldq_q[rs_idx[p]].pf && !ldq_q[rs_idx[p]].ma &&
                      (ldq_q[rs_idx[p]].dest_preg != PRFW'(0)) &&
                      (ldq_q[rs_idx[p]].dest_preg < PRFW'(PRF_NUM));
      rs_bank[p]    = ldq_q[rs_idx[p]].dest_preg[1:0];
    end

    for (int b = 0; b < FPRF_WR_BANK_NUM; b++) begin
      for (int p = 0; p < NLD; p++) begin
        rs_b_req[b][p] = rs_dir_raw[p] && rs_is_fp[p] && (rs_bank[p] == 2'(b));
      end
      rs_b_al[b] = unary_cap2_allow4(rem2_ge1[b], rem2_ge2[b], rs_b_req[b][2:0]);
    end
    for (int b = 0; b < PRF_BANK_NUM; b++) begin
      for (int p = 0; p < NLD; p++) begin
        rs_ib_req[b][p] = rs_dir_raw[p] && rs_is_int[p] && (rs_bank[p] == 2'(b));
      end
      rs_ib_al[b] = unary_cap2_allow4(irem2_ge1[b], irem2_ge2[b], rs_ib_req[b][2:0]);
    end

    for (int p = 0; p < NLD; p++) begin
      logic               l2a_dcw_p, l2a_dcblk_p, l2a_took_l3_p, l2b_k;
      logic               rs_pl12_hit_p, rs_tl_hit, rs_tl_pf, rs_tl_mmio;
      logic [PA_BITS-1:0] sp_pa;

      fp_defer_rs[p]  = rs_dir_raw[p] && rs_is_fp[p]  && !rs_b_al[rs_bank[p]][p];
      int_defer_rs[p] = rs_dir_raw[p] && rs_is_int[p] && !rs_ib_al[rs_bank[p]][p];
      // A1-v2: FP/INT-bank-deferred DCache fast hits still enter lp_l3 (fp_defer=1) so C3 verifies PA first!
      rs_busy_eff[p]  = wbd_l2[p];
      wbd_v[p]        = wbd_l2[p] || rs_dir_raw[p];
      wbd_from_dc[p]  = !wbd_l2[p] && rs_dir_raw[p];
      wbd_fp_defer[p] = fp_defer_rs[p] || int_defer_rs[p];
      wbd_idx[p]      = wbd_l2b_ep[p] ? pl2b_q[p].ldq : (wbd_l2a[p] ? pl12_q[p].ldq : rs_idx[p]);
      wbd_ep[p]       = dcl_req_id[p][LMW +: EPW];
      wbd_hasdata[p]  = wbd_l2b_ep[p] ? 1'b1 : (wbd_l2a[p] ? 1'b0 : 1'b1);
      wbd_dest[p]     = wbd_l2b_ep[p] ? pl2b_dest[p]
                                      : (wbd_l2a[p] ? PRFW'(0) : ldq_q[rs_idx[p]].dest_preg);
      wbd_is_fp[p]    = wbd_l2b_ep[p] ? l2b_is_fp[p]
                                      : (wbd_l2a[p] ? 1'b0 : rs_is_fp[p]);
      wbd_is_int[p]   = wbd_l2b_ep[p] ? l2b_is_int[p]
                                      : (wbd_l2a[p] ? 1'b0 : rs_is_int[p]);
      wbd_dest_en[p]  = !wbd_l2a[p] && (wbd_dest[p] != PRFW'(0));
      wbd_rob_idx[p]  = wbd_l2b_ep[p] ? pl2b_rob_idx[p]
                                      : (wbd_l2a[p] ? pl12_q[p].rob_idx : ldq_q[rs_idx[p]].rob_idx);
      wbd_rob_flag[p] = wbd_l2b_ep[p] ? pl2b_rob_flag[p]
                                      : (wbd_l2a[p] ? pl12_q[p].rob_flag : ldq_q[rs_idx[p]].rob_flag);
      wbd_raw[p]      = !wbd_l2[p];
      wbd_off[p]      = ldq_q[rs_idx[p]].vaddr[OW-1:0];
      wbd_f3[p]       = wbd_l2b_ep[p] ? pl2b_q[p].func3
                                      : (wbd_l2a[p] ? pl12_q[p].func3 : ldq_q[rs_idx[p]].func3);
      wbd_data[p]     = wbd_l2b_ep[p] ? fwd_data[p]
                      : (wbd_l2a[p]   ? pl12_q[p].vaddr
                                      : dcl_data[p]);
      wbd_idx_oh[p]   = LQ'(1) << wbd_idx[p];
      wbd_bmask8[p]   = byte_mask8(ldq_q[rs_idx[p]].vaddr[2:0], ldq_q[rs_idx[p]].func3);
      wbd_ma[p]       = wbd_l2a[p];
      wbd_lrsc[p]     = wbd_l2b_ep[p] ? pl2b_lrsc[p]
                                      : (wbd_l2a[p] ? pl12_q[p].lrsc : ldq_q[rs_idx[p]].lrsc);

      rs_pl12_hit_p   = l2_alive[p] && (pl12_q[p].ldq == rs_idx[p]) &&
                        (dcl_req_id[p][LMW +: EPW] == ldq_q[rs_idx[p]].epoch);
      rs_tl_hit       = rs_pl12_hit_p && tl_l[p].hit;
      rs_tl_pf        = rs_pl12_hit_p && tl_l[p].pf;
      rs_tl_mmio      = rs_tl_hit && tl_l[p].mmio;
      wbd_pf[p]       = wbd_from_dc[p] ? (ldq_q[rs_idx[p]].pf || rs_tl_pf) : 1'b0;
      wbd_pa_v[p]     = ldq_q[rs_idx[p]].pa_v || rs_tl_hit;
      wbd_mmio[p]     = rs_tl_hit ? rs_tl_mmio : ldq_q[rs_idx[p]].mmio;
      wbd_paddr[p]    = wbd_l2b_ep[p] ? pl2b_q[p].paddr
                                      : (rs_tl_hit ? tl_l[p].paddr : ldq_q[rs_idx[p]].paddr);

      l2b_k           = rb_flush || (dec_mispred && ttg_rob_younger(pl2b_rob_idx[p], pl2b_rob_flag[p],
                                                                    dec_rob_idx, dec_rob_flag));
      wbd_kill[p]     = wbd_l2b_ep[p] ? l2b_k : (wbd_l2a[p] ? l2a_kill[p] : kill_cur[rs_idx[p]]);

      // Track L2a -> L3 / s3_pend Sv39 synonym masks (ZERO DTLB! s3_pend latch-killed on !l2a_kill!)
      l2a_dcw_p       = l2_alive[p] && (l2a_dec_eff[p].act == L2_DCW);
      l2a_dcblk_p     = l2_alive[p] && (l2a_dec_eff[p].act == L2_PARK) && pl12_q[p].dcblk;
      l2a_took_l3_p   = wbd_v[p] && wbd_from_dc[p] && l2a_dcw_p && (wbd_idx[p] == pl12_q[p].ldq);
      wbd_syn_nopa[p] = l2a_took_l3_p ? cam_syn_nopa[p] : 1'b0;
      wbd_syn_mask[p] = l2a_took_l3_p ? cam_syn_mask[p] : 32'd0;
      sp_pa           = tl_l[p].hit ? tl_l[p].paddr : ldq_q[pl12_q[p].ldq].paddr;
      s3_pend_d[p]    = '0;
      if (!l2a_kill[p] && (l2a_dcblk_p || (l2a_dcw_p && !l2a_took_l3_p))) begin
        s3_pend_d[p] = '{
          v:              1'b1,
          ldq:            pl12_q[p].ldq,
          ldq_oh:         LQ'(1) << pl12_q[p].ldq,
          from_dcblk:     l2a_dcblk_p,
          pf:             ldq_q[pl12_q[p].ldq].pf   || tl_l[p].pf,
          pa_v:           ldq_q[pl12_q[p].ldq].pa_v || tl_l[p].hit,
          mmio:           tl_l[p].hit ? tl_l[p].mmio : ldq_q[pl12_q[p].ldq].mmio,
          paddr:          sp_pa,
          l_h5:           s3a_ppn_h5(sp_pa[PA_BITS-1:12]),
          bmask8:         byte_mask8(pl12_q[p].vaddr[2:0], pl12_q[p].func3),
          syn_nopa:       cam_syn_nopa[p],
          syn_ppnh5_mask: cam_syn_mask[p]
        };
      end
    end
  end

  always_ff @(posedge clk) begin
    for (int p = 0; p < NLD; p++) begin
      if (!rst_n) s3_pend_q[p] <= '0;
      else        s3_pend_q[p] <= s3_pend_d[p];
    end
  end

endmodule

`default_nettype wire
