// Ref: back-end/Lsu/RealLsuPipe.cpp  RealLsu (f7st L1 spec wakeup + L3 + L2b STLF / L2a fallback + V2 WBP)
`default_nettype none

// Load-consumer wakeup (NWK = 3*NLD + NWBP = 14) and speculative-wakeup cancel:
//   [0..NLD-1]         : L1 speculative wakeup from registered AGU/RP slot l1[p] gated by no_l1_spec,
//                        !ld_retry_busy[p], and 256x2-bit PC predictor l1_hit_pred_q[pc8] >= 2 (reset 2'd2)
//   [NLD..2*NLD-1]     : L3 register direct write-back wakeup when not already spec-woken (l3_sw_q[p] == 0)
//   [2*NLD..3*NLD-1]   : L2b confirmed STLF wakeup (wbd_l2b_ep[p]) or L2a fallback wakeup (!spec_w && !l2b_w)
//   [3*NLD..NWK-1]     : V2 decoupled WBP wakeup via 64->NWBP one-hot mux (wp_acc / wp_oh)
module lp_wake
  import ttg_cfg_pkg::*;
  import lp_pkg::*;
  import ttg_util_pkg::ttg_rob_younger;
#(
  parameter bit USE_PRE_META = 1'b0
) (
  input  logic                clk,
  input  logic                rst_n,
  input  logic                flush,
  input  logic                mispred,
  input  logic [ROBW-1:0]     dec_rob_idx,
  input  logic                dec_rob_flag,
  input  lp_l1in_t            l1 [NLD],
  input  logic [7:0]          ag_pc8 [NLD],          // W7-C: pure-FF RR-pre-read pc8 for parallel L1 hit pred lookup
  input  logic [NLD-1:0]      ld_retry_busy,
  input  lp_pl12_t            pl12 [NLD],
  input  logic [LQW-1:0]      pl2b_idx [NLD],
  input  logic [LQ-1:0]       pipe_st,
  input  lp_ldq_t             ldq_q [LQ],
  input  logic [NLD-1:0]      wbd_v,                 // direct completions decided at L2 (L2a MA or L2b STLF or DC HIT)
  input  logic [NLD-1:0]      wbd_from_dc,           // A1-v2: 1 = speculative 3c DCache load (ZERO DTLB!)
  input  logic [NLD-1:0]      wbd_fp_defer,          // A1-v2: 1 = FP bank throttled in C2 -> cancels C2 spec wake
  input  logic [LQW-1:0]      wbd_idx [NLD],
  input  logic [NLD-1:0]      wbd_l2b_ep,            // confirmed L2b STLF completion with matching epoch
  input  logic [NLD-1:0]      wbw_v,                 // write-back requests of this cycle (L3, after C3 verify)
  input  logic [LQW-1:0]      wbw_idx [NLD],
  input  logic [NLD-1:0]      c3_s3_fail,            // A1-v2: Cycle-3 late-verify fail -> fire C3 cancel[p]
  input  logic [NLD-1:0]      l3_from_dc,            // A1-v2: pure-FF l3[p].from_dc
  input  logic [ROBW-1:0]     l3_rob_idx [NLD],      // A1-v2: pure-FF l3[p].rob_idx
  input  logic [NLD-1:0]      l3_rob_flag,           // A1-v2: pure-FF l3[p].rob_flag
`ifdef VERILATOR
  input  logic [PRFW-1:0]     pl2b_dest [NLD] = '{default: '0},
  input  logic [ROBW-1:0]     pl2b_rob_idx [NLD] = '{default: '0},
  input  logic [NLD-1:0]      pl2b_rob_flag = '0,
  input  logic [PRFW-1:0]     l3_dest [NLD] = '{default: '0},
  input  logic [NLD-1:0]      l3_dest_en = '0,
  input  logic [PRFW-1:0]     wp_wk_dest [NWBP] = '{default: '0},
  input  logic [NWBP-1:0]     wp_wk_en = '0,
`else
  input  logic [PRFW-1:0]     pl2b_dest [NLD],
  input  logic [ROBW-1:0]     pl2b_rob_idx [NLD],
  input  logic [NLD-1:0]      pl2b_rob_flag,
  input  logic [PRFW-1:0]     l3_dest [NLD],
  input  logic [NLD-1:0]      l3_dest_en,
  input  logic [PRFW-1:0]     wp_wk_dest [NWBP],
  input  logic [NWBP-1:0]     wp_wk_en,
`endif
  input  logic [NWBP-1:0]     wp_acc,                // V2 WBP accepted picks (from lp_wb)
  /* verilator lint_off UNUSEDSIGNAL */  // wp_oh is checked by SVA when USE_PRE_META=1
  input  logic [LQ-1:0]       wp_oh [NWBP],
  /* verilator lint_on UNUSEDSIGNAL */
  output logic [NLD-1:0]      l1_spec_w,
  output logic [NLD-1:0]      l2_spec_w,
  output logic [NWK-1:0]      wk_valid,
  output logic [PRFW-1:0]     wk_preg [NWK],
  output logic [NLD-1:0]      cn_valid,
  output logic [PRFW-1:0]     cn_preg [NLD]
);

  if (!USE_PRE_META) begin : g_unused_pre_meta
    logic unused_pm;
    always_comb begin
      unused_pm = (^pl2b_rob_flag) ^ (^l3_dest_en) ^ (^wp_wk_en);
      for (int p = 0; p < NLD; p++) unused_pm = unused_pm ^ (^pl2b_dest[p]) ^ (^pl2b_rob_idx[p]) ^ (^l3_dest[p]);
      for (int m = 0; m < NWBP; m++) unused_pm = unused_pm ^ (^wp_wk_dest[m]);
    end
  end

  // 256 x 2-bit saturating PC-indexed L1D hit confidence predictor (packed: 0 $mem_v2, reset 2'd2, wake iff >= 2)
  logic [255:0][1:0] l1_hit_pred_q;

  logic [NLD-1:0] l1_sw_w, l2b_w, l2_sw_w, l1_eff_w, spec_trk, hit_direct, train_en;
  logic [PRFW-1:0] spec_preg_trk [NLD];
  logic [NLD-1:0] l3_sw_q, cn_q;
  logic [PRFW-1:0] cn_preg_q [NLD];
  logic [NLD-1:0]  train_en_q, train_hit_q;
  logic [7:0]      train_pc8_q [NLD];

  // V2 WBP direct one-hot metadata mux (bypassed completely when USE_PRE_META=1 via wp_wk_dest/wp_wk_en from lp_wb!)
  typedef struct packed {
    logic            elig;
    logic [PRFW-1:0] dest_preg;
  } lp_wbp_wk_t;
  lp_wbp_wk_t wbp_meta_sel [NWBP];

  if (!USE_PRE_META) begin : g_wbp_wk_legacy
    lp_wbp_wk_t wbp_meta_v [LQ];
    always_comb begin
      for (int e = 0; e < LQ; e++) begin
        // W4-6A: drop redundant flush/mispred gating on outbound WBP wakeup (squashed consumers are killed in IQ)
        wbp_meta_v[e].elig      = !ldq_q[e].pf && !ldq_q[e].ma && (ldq_q[e].dest_preg != '0);
        wbp_meta_v[e].dest_preg = ldq_q[e].dest_preg;
      end
    end
    for (genvar m = 0; m < NWBP; m++) begin : g_wbp_wk
      ttg_onehot_mux #(.N(LQ), .W($bits(lp_wbp_wk_t))) u_wbp_mux (
        .sel(wp_oh[m]), .data(wbp_meta_v), .out(wbp_meta_sel[m])
      );
    end
  end else begin : g_wbp_wk_pre
    for (genvar m = 0; m < NWBP; m++) begin : g_wbp_wk_p
      assign wbp_meta_sel[m].elig      = wp_wk_en[m];
      assign wbp_meta_sel[m].dest_preg = wp_wk_dest[m];
    end
  end

  always_comb begin
    wk_valid = '0;
    for (int k = 0; k < NWK; k++) wk_preg[k] = '0;
    l1_sw_w      = '0;
    l2b_w        = '0;
    l2_sw_w      = '0;
    l1_eff_w     = '0;
    spec_trk     = '0;
    hit_direct   = '0;
    train_en     = '0;
    for (int p = 0; p < NLD; p++) spec_preg_trk[p] = '0;

    for (int p = 0; p < NLD; p++) begin
      logic            l2a_alive_p, l1_pred_ok, l1_sw_out, l2_sw_base, l2b_dest_nz;
      logic            l2a_rflag, l2b_rflag;
      logic [LQW-1:0]  l2a_ldq, l2b_ldq, l3_ldq;
      logic [PRFW-1:0] l2a_preg, l2b_preg;
      logic [ROBW-1:0] l2a_ridx, l2b_ridx;

      // [0..NLD-1]: f7st L1 speculative wakeup from registered AGU/RP slot
      // W7-C: index l1_hit_pred_q directly by pure-FF ag_pc8[p] in parallel with lp_l1 (replay short-circuits to 1)
      l1_pred_ok  = l1[p].replay || l1_hit_pred_q[ag_pc8[p]][1];
      l1_sw_out   = l1[p].v && !l1[p].no_l1_spec && !ld_retry_busy[p] && l1_pred_ok &&
                    (l1[p].dest != '0);
      l1_sw_w[p]  = l1_sw_out && !flush &&
                    !(mispred && ttg_rob_younger(l1[p].rob_idx, l1[p].rob_flag, dec_rob_idx, dec_rob_flag));
      wk_valid[p] = l1_sw_out;
      wk_preg[p]  = l1[p].dest;

      // [NLD..2*NLD-1]: L3 register direct write-back wakeup (Wave 9 T8: pure-FF l3_dest/l3_dest_en when USE_PRE_META)
      l3_ldq = wbw_idx[p];
      wk_valid[NLD + p] = wbw_v[p] && !l3_sw_q[p] &&
                          (USE_PRE_META
                           ? l3_dest_en[p]
                           : (!ldq_q[l3_ldq].pf && !ldq_q[l3_ldq].ma && (ldq_q[l3_ldq].dest_preg != '0)));
      wk_preg[NLD + p]  = USE_PRE_META ? l3_dest[p] : ldq_q[l3_ldq].dest_preg;

      // [2*NLD..3*NLD-1]: W4-6A pure-FF L2a fallback priority > L2b confirmed STLF wakeup
      // Wave 9 T8: pure-FF pl12.{spec_preg,rob_idx,rob_flag} & pl2b_{dest,rob_idx,rob_flag} (zero 24:1 ldq_q mux!)
      l2a_ldq     = pl12[p].ldq;
      l2b_ldq     = pl2b_idx[p];
      l2a_preg    = USE_PRE_META ? pl12[p].spec_preg : ldq_q[l2a_ldq].dest_preg;
      l2a_ridx    = USE_PRE_META ? pl12[p].rob_idx   : ldq_q[l2a_ldq].rob_idx;
      l2a_rflag   = USE_PRE_META ? pl12[p].rob_flag  : ldq_q[l2a_ldq].rob_flag;
      l2b_preg    = USE_PRE_META ? pl2b_dest[p]      : ldq_q[l2b_ldq].dest_preg;
      l2b_ridx    = USE_PRE_META ? pl2b_rob_idx[p]   : ldq_q[l2b_ldq].rob_idx;
      l2b_rflag   = USE_PRE_META ? pl2b_rob_flag[p]  : ldq_q[l2b_ldq].rob_flag;
      l2b_dest_nz = (l2b_preg != '0);
      l2a_alive_p = pl12[p].v && pipe_st[l2a_ldq] && (pl12[p].epoch == ldq_q[l2a_ldq].epoch);

      l1_eff_w[p] = pl12[p].v && pl12[p].spec_w && !flush &&
                    !(mispred && ttg_rob_younger(l2a_ridx, l2a_rflag, dec_rob_idx, dec_rob_flag));

      l2_sw_base  = !pl12[p].spec_w && l2a_alive_p &&
                    !pl12[p].ma && !pl12[p].dcblk &&
                    (l2a_preg != '0);

      l2_sw_w[p]  = l2_sw_base && !flush &&
                    !(mispred && ttg_rob_younger(l2a_ridx, l2a_rflag, dec_rob_idx, dec_rob_flag));

      l2b_w[p]    = !l2_sw_base && wbd_l2b_ep[p] && l2b_dest_nz && !flush &&
                    !(mispred && ttg_rob_younger(l2b_ridx, l2b_rflag, dec_rob_idx, dec_rob_flag));

      wk_valid[2*NLD + p] = l2_sw_base || (wbd_l2b_ep[p] && l2b_dest_nz);
      wk_preg[2*NLD + p]  = l2_sw_base ? l2a_preg : l2b_preg;

      // Cancel / L3 sw tracking for L1 or L2a speculative wakeups (A1-v2: ZERO DTLB in C2; C3 handles late fail!)
      spec_trk[p]      = l1_eff_w[p] || l2_sw_w[p];
      spec_preg_trk[p] = l1_eff_w[p] ? pl12[p].spec_preg : l2a_preg;
      hit_direct[p]    = wbd_v[p] && wbd_from_dc[p] && !wbd_fp_defer[p] && (wbd_idx[p] == l2a_ldq);

      // Train L1D hit confidence predictor (+1 on direct hit, -1 on non-direct)
      train_en[p] = pl12[p].v && !pl12[p].replay && !pl12[p].dcblk && !pl12[p].ma &&
                    pipe_st[l2a_ldq] && (ldq_q[l2a_ldq].epoch == pl12[p].epoch) &&
                    (l2a_preg != '0) && !flush &&
                    !(mispred && ttg_rob_younger(l2a_ridx, l2a_rflag, dec_rob_idx, dec_rob_flag));
    end

    // [3*NLD..NWK-1]: V2 decoupled WBP wakeup
    for (int m = 0; m < NWBP; m++) begin
      wk_valid[3*NLD + m] = wp_acc[m] && wbp_meta_sel[m].elig;
      wk_preg[3*NLD + m]  = wbp_meta_sel[m].dest_preg;
    end
  end

  // Targeted <= NLD-port same-pc8 merged predictor update (2x(4->16) pre-decode + one-hot write per touched bucket;
  // eliminates 256 x 4 serial saturating counter grid while preserving exact ascending port order 0..NLD-1)
  logic [NLD-1:0]       pred_wr_en;
  logic [1:0]           pred_wr_val [NLD];
  logic [NLD-1:0][15:0] pred_dec_lo, pred_dec_hi;
  logic [255:0]         pred_we;
  logic [255:0][1:0]    pred_wval;

  always_comb begin
    for (int p = 0; p < NLD; p++) begin
      logic       has_later;
      logic [1:0] cur_c;
      has_later = 1'b0;
      for (int q = 0; q < NLD; q++) begin
        if ((q > p) && train_en_q[q] && (train_pc8_q[q] == train_pc8_q[p])) has_later = 1'b1;
      end
      pred_wr_en[p] = train_en_q[p] && !has_later;
      cur_c         = l1_hit_pred_q[train_pc8_q[p]];
      for (int q = 0; q < NLD; q++) begin
        if ((q <= p) && train_en_q[q] && (train_pc8_q[q] == train_pc8_q[p])) begin
          if (train_hit_q[q]) cur_c = (cur_c < 2'd3) ? (cur_c + 2'd1) : 2'd3;
          else                cur_c = (cur_c > 2'd0) ? (cur_c - 2'd1) : 2'd0;
        end
      end
      pred_wr_val[p] = cur_c;
      for (int d = 0; d < 16; d++) begin
        pred_dec_lo[p][d] = pred_wr_en[p] && (train_pc8_q[p][3:0] == 4'(d));
        pred_dec_hi[p][d] = (train_pc8_q[p][7:4] == 4'(d));
      end
    end
    for (int b = 0; b < 256; b++) begin
      logic [NLD-1:0] hit_b;
      logic [1:0]     val_b;
      val_b = 2'd0;
      for (int p = 0; p < NLD; p++) begin
        hit_b[p] = pred_dec_lo[p][b & 15] & pred_dec_hi[p][b >> 4];
        val_b    = val_b | ({2{hit_b[p]}} & pred_wr_val[p]);
      end
      pred_we[b]   = |hit_b;
      pred_wval[b] = val_b;
    end
  end

  assign l1_spec_w = l1_sw_w;

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      l1_hit_pred_q <= {256{2'd2}};
      train_en_q    <= '0;
      train_hit_q   <= '0;
      for (int p = 0; p < NLD; p++) train_pc8_q[p] <= '0;
    end else begin
      for (int b = 0; b < 256; b++) begin
        if (pred_we[b]) l1_hit_pred_q[b] <= pred_wval[b];
      end
      train_en_q  <= train_en;
      train_hit_q <= hit_direct;
      for (int p = 0; p < NLD; p++) train_pc8_q[p] <= pl12[p].pc8;
    end
    for (int p = 0; p < NLD; p++) begin
      cn_q[p]      <= rst_n && spec_trk[p] && !hit_direct[p];
      cn_preg_q[p] <= spec_preg_trk[p];
      l3_sw_q[p]   <= rst_n && !wbd_fp_defer[p] && ((spec_trk[p] && hit_direct[p]) || l2b_w[p]);
    end
  end

  // A1-v2: Cycle-3 late-verify cancel merges cleanly onto idle port p (mutually exclusive with C2 cn_q[p]!)
  logic [NLD-1:0] c3_cn_v;
  always_comb begin
    for (int p = 0; p < NLD; p++) begin
      logic [PRFW-1:0] c3_preg_p;
      c3_preg_p  = USE_PRE_META ? l3_dest[p] : ldq_q[wbw_idx[p]].dest_preg;
      c3_cn_v[p] = c3_s3_fail[p] && l3_from_dc[p] && l3_sw_q[p] && (c3_preg_p != '0) && !flush &&
                   !(mispred && ttg_rob_younger(l3_rob_idx[p], l3_rob_flag[p], dec_rob_idx, dec_rob_flag));
      cn_valid[p] = cn_q[p] || c3_cn_v[p];
      cn_preg[p]  = c3_cn_v[p] ? c3_preg_p : cn_preg_q[p];
    end
  end

  assign l2_spec_w = l2_sw_w;

`ifndef SYNTHESIS
  for (genvar p = 0; p < NLD; p++) begin : g_c3_cn_sva
    assert property (@(posedge clk) disable iff (!rst_n) !(cn_q[p] && c3_cn_v[p]))
      else $error("[lp_wake] A1-v2 port %0d: C2 cn_q and C3 s3_fail cancel collided!", p);
  end
`endif

`ifndef SYNTHESIS
  for (genvar p = 0; p < NLD; p++) begin : g_t8_sva
    assert property (@(posedge clk) disable iff (!rst_n)
      (USE_PRE_META && pl12[p].v && pipe_st[pl12[p].ldq] && (pl12[p].epoch == ldq_q[pl12[p].ldq].epoch)) |->
        ((pl12[p].spec_preg == ldq_q[pl12[p].ldq].dest_preg) &&
         (pl12[p].rob_idx   == ldq_q[pl12[p].ldq].rob_idx) &&
         (pl12[p].rob_flag  == ldq_q[pl12[p].ldq].rob_flag)))
      else $error("[lp_wake] T8 pl12[%0d] metadata mismatch vs ldq_q", p);
    assert property (@(posedge clk) disable iff (!rst_n)
      (USE_PRE_META && wbd_l2b_ep[p]) |->
        ((pl2b_dest[p]     == ldq_q[pl2b_idx[p]].dest_preg) &&
         (pl2b_rob_idx[p]  == ldq_q[pl2b_idx[p]].rob_idx) &&
         (pl2b_rob_flag[p] == ldq_q[pl2b_idx[p]].rob_flag)))
      else $error("[lp_wake] T8 pl2b[%0d] metadata mismatch vs ldq_q", p);
    assert property (@(posedge clk) disable iff (!rst_n)
      (USE_PRE_META && wbw_v[p]) |->
        ((l3_dest_en[p] == (!ldq_q[wbw_idx[p]].pf && !ldq_q[wbw_idx[p]].ma && (ldq_q[wbw_idx[p]].dest_preg != '0))) &&
         (!l3_dest_en[p] || (l3_dest[p] == ldq_q[wbw_idx[p]].dest_preg))))
      else $error("[lp_wake] T8 l3[%0d] metadata mismatch vs ldq_q", p);
  end
  for (genvar m = 0; m < NWBP; m++) begin : g_w10_wbp_sva
    logic            sva_elig;
    logic [PRFW-1:0] sva_dest;
    always_comb begin
      sva_elig = 1'b0;
      sva_dest = '0;
      for (int e = 0; e < LQ; e++) begin
        if (wp_oh[m][e]) begin
          sva_elig = !ldq_q[e].pf && !ldq_q[e].ma && (ldq_q[e].dest_preg != '0);
          sva_dest = ldq_q[e].dest_preg;
        end
      end
    end
    assert property (@(posedge clk) disable iff (!rst_n)
      (USE_PRE_META && wp_acc[m]) |->
        ((wp_wk_en[m] == sva_elig) && (!wp_wk_en[m] || (wp_wk_dest[m] == sva_dest))))
      else $error("[lp_wake] W10-T2 wp_wk[%0d] mismatch vs wp_oh", m);
  end
`endif

endmodule

`default_nettype wire
