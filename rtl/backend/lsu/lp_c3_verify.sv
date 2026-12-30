// Ref: back-end/Lsu/LsuPipeWriteback.cpp  RealLsu (A1-v2 + Fast Track 3 + W12 Cycle-3 pure-FF verify & recovery)
`default_nettype none

// Cycle-3 pure-FF late verification & 1-cycle registered recovery unit of the staged LSU:
//   - Verifies speculative 3c DCache loads (`lp_l3`), non-L3 loads (`s3_pend_q`), and DCache S3 responses (`dcl_s3`).
//   - Uses pre-registered 5b `wbw_lh5` / `s3_pend_q.l_h5` (0-gate synonym check) and isolates `wcb_any_hit` to cut
//     `s3_fail -> lp_wake` critical path.
//   - Registers recovery actions (`c3_{l3,sp,s3}_act_q`) 1 cycle before `lp_ldq` (`from_dcblk` stays 2-gate in C3).
module lp_c3_verify
  import ttg_cfg_pkg::*;
  import lp_pkg::*;
  import memcpu_pkg::REPLAY_HIT, memcpu_pkg::REPLAY_CONFLICT, memcpu_pkg::REPLAY_MSHR_HIT, memcpu_pkg::REPLAY_MSHR_FULL;
(
  input  logic                clk,
  input  logic                rst_n,
  // Pure-FF L3 outputs from lp_l3
  input  logic [NLD-1:0]      wbw_v,
  input  logic [LQW-1:0]      wbw_idx      [NLD],
  input  logic [LQ-1:0]       wbw_idx_oh   [NLD],
  input  logic [EPW-1:0]      wbw_ep       [NLD],
  input  logic [NLD-1:0]      wbw_from_dc,
  input  logic [NLD-1:0]      wbw_fp_defer,
  input  logic [NLD-1:0]      wbw_pf,
  input  logic [NLD-1:0]      wbw_pa_v,
  input  logic [NLD-1:0]      wbw_mmio,
  input  logic [PA_BITS-1:0]  wbw_paddr    [NLD],
  input  logic [S3A_PPN_H5W-1:0] wbw_lh5   [NLD],
  input  logic [7:0]          wbw_bmask8   [NLD],
  input  logic [NLD-1:0]      wbw_syn_nopa,
  input  logic [31:0]         wbw_syn_mask [NLD],
  // Pure-FF non-L3 C3 sidecar from lp_l2_admit
  input  lp_s3pend_t          s3_pend_q    [NLD],
  // Pure-FF Micro-WCB views from lp_drain/lp_wcb
  input  logic [NWCB-1:0]     wcb_valid,
  input  logic [LINEW-1:0]    wcb_line     [NWCB],
  input  logic [DST_STRB_W-1:0] wcb_bmask  [NWCB],
  input  logic [DST_DATA_W-1:0] wcb_data   [NWCB],
  input  lp_wcb_prev_t        wcb_drain_prev,
  // DCache Stage-3 responses
  input  logic [NLD-1:0]      dcl_s3_valid,
  input  logic [31:0]         dcl_s3_req_id [NLD],
  input  logic [1:0]          dcl_s3_replay [NLD],
  input  logic [NLD-1:0]      dcl_s3_verify_fail,
  input  logic [NLD-1:0]      dcl_s3_utag_misp,
  input  logic [NLD-1:0]      dcl_s3_wb_fwd,
  input  logic [NLD-1:0]      dcl_s3_tlb_cancel,
  // Pure-FF LDQ state / epoch views
  input  logic [LQ-1:0]       wb3_st,
  input  logic [LQ-1:0]       dcw_st,
  input  logic [LQ-1:0]       rpw_st,
  input  logic [EPW-1:0]      ldq_ep [LQ],
  // Outputs to lp_wake, lp_wb, lp_ldq
  output logic [NLD-1:0]      s3_fail,
  output logic [NLD-1:0]      wbw_v_emit,
  output logic [NLD-1:0]      wbw_busy,
  output lp_c3_act_t          c3_act [LQ]
);

  lp_c3_act_t     c3_l3_act [NLD], c3_sp_act [NLD], c3_s3_act [NLD], c3_db_act [NLD];
  lp_c3_act_t     c3_l3_act_q [NLD], c3_sp_act_q [NLD], c3_s3_act_q [NLD];
  logic [LQ-1:0]  c3_l3_oh_q [NLD], c3_sp_oh_q [NLD], c3_s3_oh_q [NLD];
  logic [LQW-1:0] c3_s3_idx [NLD];
  logic [LQ-1:0]  sp_acted_vec;

  // 1. Cycle-3 lp_l3 verify (driven strictly by pure-FF wbw_* outputs from lp_l3)
  always_comb begin
    s3_fail    = '0;
    wbw_v_emit = '0;
    wbw_busy   = '0;
    for (int p = 0; p < NLD; p++) begin
      logic                   dtlb_pf, dtlb_miss, dtlb_mmio, dtlb_bad;
      logic                   wcb_prev_raw, wcb_any_hit, wcb_prev_hit, wcb_cov, wcb_part;
      logic                   syn_fail_raw, syn_fail, dc_match, dc_fail, fail_p;
      logic [LINEW-1:0]       ld_line;
      logic [2:0]             ld_word;
      logic [7:0]             bm8, prev_m8;
      logic [NWCB-1:0]        khit_v, kcov, kpart;
      logic [XLEN_BITS-1:0]   kdw [NWCB];
      logic [SQW-1:0]         wcb_blk;
      logic [XLEN_BITS-1:0]   wcb_res;

      c3_l3_act[p] = '0;
      dtlb_pf      = wbw_pf[p];
      dtlb_miss    = !wbw_pa_v[p] && !dtlb_pf;
      dtlb_mmio    = wbw_pa_v[p] && wbw_mmio[p];
      dtlb_bad     = dtlb_pf || !wbw_pa_v[p] || wbw_mmio[p];
      ld_line      = wbw_paddr[p][PA_BITS-1:DCACHE_OFFSET_BITS];
      ld_word      = wbw_paddr[p][5:3];
      bm8          = wbw_bmask8[p];
      prev_m8      = wcb_drain_prev.bmask[{ld_word, 3'b000} +: 8];
      wcb_prev_raw = wcb_drain_prev.v && (wcb_drain_prev.line == ld_line) && |(prev_m8 & bm8);
      khit_v       = '0;
      kcov         = '0;
      kpart        = '0;
      wcb_blk      = SQW'(NWCB);
      wcb_res      = '0;
      for (int k = 0; k < NWCB; k++) begin
        logic [7:0] km8;
        logic       khit;
        km8       = wcb_bmask[k][{ld_word, 3'b000} +: 8];
        khit      = wcb_valid[k] && (wcb_line[k] == ld_line) && |(km8 & bm8);
        khit_v[k] = khit;
        kcov[k]   = khit && ((km8 & bm8) == bm8);
        kpart[k]  = khit && !kcov[k];
        kdw[k]    = wcb_data[k][{ld_word, 6'd0} +: XLEN_BITS];
        wcb_res   = wcb_res | ({XLEN_BITS{kcov[k]}} & kdw[k]);
        if (kpart[k]) wcb_blk = SQW'(k);
      end
      // W12: isolate lightweight wcb_any_hit (|khit_v) & pre-reg wbw_lh5 on s3_fail (zero kcov/kpart/s3a_ppn_h5!)
      wcb_any_hit  = |khit_v;
      syn_fail_raw = wbw_syn_nopa[p] || wbw_syn_mask[p][wbw_lh5[p]];
      dc_match     = dcl_s3_valid[p] && !dcl_s3_req_id[p][31] &&
                     (dcl_s3_req_id[p][LMW-1:0] == LMW'(wbw_idx[p])) &&
                     (dcl_s3_req_id[p][LMW +: EPW] == wbw_ep[p]);
      dc_fail      = !dc_match || dcl_s3_verify_fail[p];
      fail_p       = dtlb_bad || wcb_prev_raw || wcb_any_hit || syn_fail_raw || dc_fail;

      wcb_prev_hit = !dtlb_bad && wcb_prev_raw;
      wcb_cov      = !dtlb_bad && !wcb_prev_raw && (|kcov);
      wcb_part     = !dtlb_bad && !wcb_prev_raw && !(|kcov) && (|kpart);
      syn_fail     = !dtlb_bad && syn_fail_raw;

      if (wbw_v[p]) begin
        wbw_busy[p] = !wbw_fp_defer[p];
        if (!wbw_from_dc[p]) begin
          wbw_v_emit[p] = 1'b1;
        end else begin
          s3_fail[p] = fail_p;
          if (!fail_p) begin
            if (wbw_fp_defer[p]) begin
              c3_l3_act[p].en = 1'b1;
              c3_l3_act[p].st = LS_WBP;
            end else begin
              wbw_v_emit[p] = 1'b1;
            end
          end else begin
            c3_l3_act[p].en = 1'b1;
            if (dtlb_pf) begin
              c3_l3_act[p].st = LS_WBP;
            end else if (dtlb_miss) begin
              c3_l3_act[p].st             = LS_RDY;
              c3_l3_act[p].set_no_l1_spec = 1'b1;
            end else if (dtlb_mmio) begin
              c3_l3_act[p].st = LS_MMW;
            end else if (wcb_prev_hit) begin
              c3_l3_act[p].st = LS_RDY;
            end else if (wcb_cov) begin
              c3_l3_act[p].st      = LS_WBP;
              c3_l3_act[p].set_res = 1'b1;
              c3_l3_act[p].res     = wcb_res;
            end else if (wcb_part) begin
              c3_l3_act[p].st       = LS_RPW;
              c3_l3_act[p].set_park = 1'b1;
              c3_l3_act[p].rcause   = RC_SBUF;
              c3_l3_act[p].blk      = wcb_blk;
              c3_l3_act[p].rwait    = '0;
            end else if (syn_fail) begin
              c3_l3_act[p].st = LS_RDY;
            end else if (dc_match && dcl_s3_wb_fwd[p]) begin
              c3_l3_act[p].st = LS_DCW;
            end else if (dc_match) begin
              c3_l3_act[p].st             = LS_RPW;
              c3_l3_act[p].set_park       = 1'b1;
              c3_l3_act[p].rcause         = RC_DC;
              c3_l3_act[p].blk            = '0;
              c3_l3_act[p].rwait =
                (dcl_s3_replay[p] == REPLAY_MSHR_HIT || dcl_s3_replay[p] == REPLAY_MSHR_FULL)
                ? LSU_REPLAY_WAIT_CYCLES_WIDTH'(LSU_REPLAY_WAIT_CYCLES - 1) : '0;
              c3_l3_act[p].set_rtype      = 1'b1;
              c3_l3_act[p].rtype          = dcl_s3_replay[p];
              c3_l3_act[p].set_utag_rep   = dcl_s3_utag_misp[p];
              c3_l3_act[p].set_no_l1_spec = (dcl_s3_replay[p] != REPLAY_CONFLICT);
            end else begin
              c3_l3_act[p].st = LS_RDY;
            end
          end
        end
      end
    end
  end

  // 2. Cycle-3 s3_pend_q & dcl_s3 verification (s3_pend_q latch-killed on !l2a_kill; internal epoch pruned)
  always_comb begin
    sp_acted_vec = '0;
    for (int p = 0; p < NLD; p++) begin
      /* verilator lint_off UNUSEDSIGNAL */  // sp.ldq used only by !SYNTHESIS SVA in lp_core
      lp_s3pend_t           sp;
      /* verilator lint_on UNUSEDSIGNAL */
      logic                 live_db, live_dcw, wcb_prev_hit, wcb_cov, wcb_part, syn_fail;
      logic [LINEW-1:0]     ld_line;
      logic [2:0]           ld_word;
      logic [7:0]           bm8, prev_m8;
      logic [NWCB-1:0]      kcov, kpart;
      logic [XLEN_BITS-1:0] kdw [NWCB];
      logic [SQW-1:0]       wcb_blk;
      logic [XLEN_BITS-1:0] wcb_res;

      sp           = s3_pend_q[p];
      c3_db_act[p] = '0;
      c3_sp_act[p] = '0;
      live_db      = sp.v &&  sp.from_dcblk && |(sp.ldq_oh & rpw_st);
      live_dcw     = sp.v && !sp.from_dcblk && |(sp.ldq_oh & dcw_st);
      ld_line      = sp.paddr[PA_BITS-1:DCACHE_OFFSET_BITS];
      ld_word      = sp.paddr[5:3];
      bm8          = sp.bmask8;
      prev_m8      = wcb_drain_prev.bmask[{ld_word, 3'b000} +: 8];
      wcb_prev_hit = wcb_drain_prev.v && (wcb_drain_prev.line == ld_line) && |(prev_m8 & bm8);
      kcov         = '0;
      kpart        = '0;
      wcb_blk      = SQW'(NWCB);
      wcb_res      = '0;
      for (int k = 0; k < NWCB; k++) begin
        logic [7:0] km8;
        logic       khit;
        km8      = wcb_bmask[k][{ld_word, 3'b000} +: 8];
        khit     = wcb_valid[k] && (wcb_line[k] == ld_line) && |(km8 & bm8);
        kcov[k]  = khit && ((km8 & bm8) == bm8);
        kpart[k] = khit && !kcov[k];
        kdw[k]   = wcb_data[k][{ld_word, 6'd0} +: XLEN_BITS];
        wcb_res  = wcb_res | ({XLEN_BITS{kcov[k]}} & kdw[k]);
        if (kpart[k]) wcb_blk = SQW'(k);
      end
      wcb_cov  = |kcov;
      wcb_part = !wcb_cov && (|kpart);
      syn_fail = sp.syn_nopa || sp.syn_ppnh5_mask[sp.l_h5];

      if (live_db) begin
        if (sp.pf) begin
          c3_db_act[p].en = 1'b1;
          c3_db_act[p].st = LS_WBP;
        end else if (!sp.pa_v) begin
          c3_db_act[p].en             = 1'b1;
          c3_db_act[p].st             = LS_RDY;
          c3_db_act[p].set_no_l1_spec = 1'b1;
        end else if (sp.mmio) begin
          c3_db_act[p].en = 1'b1;
          c3_db_act[p].st = LS_MMW;
        end
      end

      if (live_dcw) begin
        if (sp.pf) begin
          c3_sp_act[p].en = 1'b1;
          c3_sp_act[p].st = LS_WBP;
        end else if (!sp.pa_v) begin
          c3_sp_act[p].en             = 1'b1;
          c3_sp_act[p].st             = LS_RDY;
          c3_sp_act[p].set_no_l1_spec = 1'b1;
        end else if (sp.mmio) begin
          c3_sp_act[p].en = 1'b1;
          c3_sp_act[p].st = LS_MMW;
        end else if (wcb_prev_hit) begin
          c3_sp_act[p].en = 1'b1;
          c3_sp_act[p].st = LS_RDY;
        end else if (wcb_part) begin
          c3_sp_act[p].en       = 1'b1;
          c3_sp_act[p].st       = LS_RPW;
          c3_sp_act[p].set_park = 1'b1;
          c3_sp_act[p].rcause   = RC_SBUF;
          c3_sp_act[p].blk      = wcb_blk;
          c3_sp_act[p].rwait    = '0;
        end else if (wcb_cov) begin
          c3_sp_act[p].en      = 1'b1;
          c3_sp_act[p].st      = LS_WBP;
          c3_sp_act[p].set_res = 1'b1;
          c3_sp_act[p].res     = wcb_res;
        end else if (syn_fail) begin
          c3_sp_act[p].en = 1'b1;
          c3_sp_act[p].st = LS_RDY;
        end
        if (c3_sp_act[p].en) sp_acted_vec = sp_acted_vec | sp.ldq_oh;
      end
    end

    // 3. Cycle-3 dcl_s3 responses for remaining LS_DCW loads (utag miss / L2b-collided fast hit / hidden retry)
    for (int p = 0; p < NLD; p++) begin
      logic [LQW-1:0] ix;
      c3_s3_act[p] = '0;
      c3_s3_idx[p] = dcl_s3_req_id[p][LQW-1:0];
      ix           = dcl_s3_req_id[p][LQW-1:0];
      if (dcl_s3_valid[p] && !dcl_s3_req_id[p][31] && (dcl_s3_req_id[p][LMW-1:0] < LMW'(LQ))) begin
        if (dcw_st[ix] && !sp_acted_vec[ix] &&
            (ldq_ep[ix] == dcl_s3_req_id[p][LMW +: EPW])) begin
          if (!dcl_s3_verify_fail[p]) begin
            c3_s3_act[p].en        = 1'b1;
            c3_s3_act[p].st        = LS_WBP;
            c3_s3_act[p].set_rtype = 1'b1;
            c3_s3_act[p].rtype     = REPLAY_HIT;
          end else if (!dcl_s3_wb_fwd[p] && !dcl_s3_tlb_cancel[p]) begin
            c3_s3_act[p].en             = 1'b1;
            c3_s3_act[p].st             = LS_RPW;
            c3_s3_act[p].set_park       = 1'b1;
            c3_s3_act[p].rcause         = RC_DC;
            c3_s3_act[p].blk            = '0;
            c3_s3_act[p].rwait =
              (dcl_s3_replay[p] == REPLAY_MSHR_HIT || dcl_s3_replay[p] == REPLAY_MSHR_FULL)
              ? LSU_REPLAY_WAIT_CYCLES_WIDTH'(LSU_REPLAY_WAIT_CYCLES - 1) : '0;
            c3_s3_act[p].set_rtype      = 1'b1;
            c3_s3_act[p].rtype          = dcl_s3_replay[p];
            c3_s3_act[p].set_utag_rep   = dcl_s3_utag_misp[p];
            c3_s3_act[p].set_no_l1_spec = (dcl_s3_replay[p] != REPLAY_CONFLICT);
          end
        end
      end
    end
  end

  // Fast Track 3 (WCB_1C): 1-cycle pipeline registers breaking u_wcb/line_q & l3_paddr_q -> u_core -> u_ldq!
  always_ff @(posedge clk) begin
    for (int p = 0; p < NLD; p++) begin
      if (!rst_n) begin
        c3_l3_act_q[p] <= '0;
        c3_sp_act_q[p] <= '0;
        c3_s3_act_q[p] <= '0;
        c3_l3_oh_q[p]  <= '0;
        c3_sp_oh_q[p]  <= '0;
        c3_s3_oh_q[p]  <= '0;
      end else begin
        c3_l3_act_q[p] <= c3_l3_act[p];
        c3_sp_act_q[p] <= c3_sp_act[p];
        c3_s3_act_q[p] <= c3_s3_act[p];
        c3_l3_oh_q[p]  <= wbw_idx_oh[p];
        c3_sp_oh_q[p]  <= s3_pend_q[p].ldq_oh;
        c3_s3_oh_q[p]  <= LQ'(1) << c3_s3_idx[p];
      end
    end
  end

  // Flat 1-level one-hot OR-reduce per ReplayQueue entry from pure FFs (c3_*_q + 2-gate pure-FF c3_db_act)
  always_comb begin
    localparam int C3AW = $bits(lp_c3_act_t);
    for (int e = 0; e < LQ; e++) begin
      logic [C3AW-1:0] acc;
      acc = '0;
      for (int p = 0; p < NLD; p++) begin
        logic hl3, hsp, hs3, hdb;
        hl3 = c3_l3_act_q[p].en && c3_l3_oh_q[p][e] && wb3_st[e];
        hsp = c3_sp_act_q[p].en && c3_sp_oh_q[p][e] && dcw_st[e];
        hs3 = c3_s3_act_q[p].en && c3_s3_oh_q[p][e] && dcw_st[e];
        hdb = c3_db_act[p].en   && s3_pend_q[p].ldq_oh[e] && rpw_st[e];
        acc = acc | ({C3AW{hl3}} & C3AW'(c3_l3_act_q[p]))
                  | ({C3AW{hsp}} & C3AW'(c3_sp_act_q[p]))
                  | ({C3AW{hs3}} & C3AW'(c3_s3_act_q[p]))
                  | ({C3AW{hdb}} & C3AW'(c3_db_act[p]));
      end
      c3_act[e] = lp_c3_act_t'(acc);
    end
  end

`ifndef SYNTHESIS
  for (genvar e = 0; e < LQ; e++) begin : g_c3_oh_sva
    logic [4*NLD-1:0] c3_src_e;
    always_comb begin
      for (int p = 0; p < NLD; p++) begin
        c3_src_e[p]         = c3_l3_act_q[p].en && c3_l3_oh_q[p][e] && wb3_st[e];
        c3_src_e[NLD + p]   = c3_sp_act_q[p].en && c3_sp_oh_q[p][e] && dcw_st[e];
        c3_src_e[2*NLD + p] = c3_s3_act_q[p].en && c3_s3_oh_q[p][e] && dcw_st[e];
        c3_src_e[3*NLD + p] = c3_db_act[p].en   && s3_pend_q[p].ldq_oh[e] && rpw_st[e];
      end
    end
    assert property (@(posedge clk) disable iff (!rst_n) $onehot0(c3_src_e))
      else $error("[lp_c3_verify] c3_act[%0d] multiple Cycle-3 writers: %b", e, c3_src_e);
  end
`endif

endmodule

`default_nettype wire
