// Ref: front-end/BPU/BpuSc.h  ScHistHelpers & BPU_pipe.h  spec/arch cghr, bw_hist, imli, blk_lht[64x10b]
`default_nettype none

// Compact SC scalar & block-LHT history state:
//   - Scalar (30b): cghr (12b), bw_hist (10b), imli (8b); architectural updated on commit, checkpointed in ck_t.
//   - Block-LHT (64x10b packed FF): arch updated at T0 BRQ pop; spec uses O(1) 3-point youngest-to-oldest
//     undo on S2/S3 override (0 640b snapshots!) and single-cycle copy from arch_blk_lht_q on refetch.
module bpu_sc_hist import ttg_cfg_pkg::*; import bpu_pkg::*; import bpu_stage_pkg::*; (
  input  logic                    clk,
  input  logic                    rst_n,
  // Refetch & restore controls
  input  logic                    refetch,
  input  logic                    pd_restore,
  input  logic                    rep_ok,
  input  sc_scalar_ck_t           pd_sc_ck,
  input  sc_scalar_ck_t           rf_sc_ck,
  input  logic [FTB_VA_BITS-1:0]  rf_rec_base,
  input  logic [2:0]              rf_type,
  input  logic [XLEN_BITS-1:0]    rf_pc,
  input  logic                    rf_is_rvc,
  input  logic [XLEN_BITS-1:0]    refetch_address,
  // S0 / S2 / S3 override & issue controls
  input  logic                    ovr,
  input  logic                    sc_ovr,
  input  logic                    issue,
  input  logic [XLEN_BITS-1:0]    s0_base,
  input  sc_blk_hist_t            s0_blk_hist,
  // Stage registers for 3-point O(1) blk_lht undo and override restore
  input  logic                    r0_valid,
  input  logic [XLEN_BITS-1:0]    r0_base,
  input  logic [SC_BLKLHT_B-1:0]  r0_s0_blk_lht,
  input  logic                    r1_valid,
  input  logic [XLEN_BITS-1:0]    r1_base,
  input  logic [SC_BLKLHT_B-1:0]  r1_s0_blk_lht,
  input  sc_scalar_ck_t           r1_sc_ck,
  input  sc_blk_hist_t            s2_blk_hist,
  input  logic [XLEN_BITS-1:0]    s3_base,
  input  logic [SC_BLKLHT_B-1:0]  s3_s0_blk_lht,
  input  sc_scalar_ck_t           s3_sc_ck,
  input  sc_blk_hist_t            s3_blk_hist,
  // Architectural commit updates (scalars on commit; arch_blk_lht on T0 BRQ pop)
  input  logic [NCOMMIT-1:0]      upd_valid,
  input  logic [XLEN_BITS-1:0]    base_pc    [NCOMMIT],
  input  logic [2:0]              br_type    [NCOMMIT],
  input  logic [NCOMMIT-1:0]      actual_dir,
  input  logic [XLEN_BITS-1:0]    target     [NCOMMIT],
  input  logic                    t0_pop_cond,
  input  logic [FTB_VA_BITS-1:0]  t0_pop_base,
  input  logic                    t0_pop_dir,
  // Registered S0 views (pure FF!)
  output sc_scalar_ck_t           spec_sc_ck,
  output logic [SC_BLKLHT_B-1:0]  s0_blk_lht
);

  sc_scalar_ck_t                                spec_sc_q, spec_sc_d;
  sc_scalar_ck_t                                arch_sc_q, arch_sc_d;
  logic [SC_BLKLHT_N-1:0][SC_BLKLHT_B-1:0]      spec_lht_q, spec_lht_d;
  logic [SC_BLKLHT_N-1:0][SC_BLKLHT_B-1:0]      arch_lht_q, arch_lht_d;

  function automatic sc_scalar_ck_t push_scalar_one(
    input sc_scalar_ck_t cur,
    input logic          tk,
    input logic          bwd
  );
    sc_scalar_ck_t nxt;
    nxt.cghr    = {cur.cghr[SC_CGHR_W-2:0], tk};
    nxt.bw_hist = {cur.bw_hist[SC_BW_W-2:0], tk && bwd};
    nxt.imli    = cur.imli;
    if (bwd) begin
      if (!tk)                  nxt.imli = 8'd0;
      else if (cur.imli < 8'hff) nxt.imli = cur.imli + 8'd1;
    end
    return nxt;
  endfunction

  // Zero-adder-after-bh parallel scalar block push (t=0 precomputes cur+1..4; bh only hits shallow mux!)
  function automatic sc_scalar_ck_t push_scalar_blk(
    input sc_scalar_ck_t cur,
    input sc_blk_hist_t  bh
  );
    sc_scalar_ck_t s;
    logic [3:0]    bwt, act, clr, inc;
    logic [7:0]    p1, p2, p3, p4;
    logic [2:0]    inc_cnt;

    for (int i = 0; i < 4; i++) begin
      bwt[i] = bh.dirs[i] && bh.bwd[i];
      act[i] = (3'(i) < bh.n);
      clr[i] = act[i] && bh.bwd[i] && !bh.dirs[i];
      inc[i] = act[i] && bh.bwd[i] &&  bh.dirs[i];
    end

    case (bh.n)
      3'd1: begin
        s.cghr    = {cur.cghr[SC_CGHR_W-2:0], bh.dirs[0]};
        s.bw_hist = {cur.bw_hist[SC_BW_W-2:0], bwt[0]};
      end
      3'd2: begin
        s.cghr    = {cur.cghr[SC_CGHR_W-3:0], bh.dirs[0], bh.dirs[1]};
        s.bw_hist = {cur.bw_hist[SC_BW_W-3:0], bwt[0], bwt[1]};
      end
      3'd3: begin
        s.cghr    = {cur.cghr[SC_CGHR_W-4:0], bh.dirs[0], bh.dirs[1], bh.dirs[2]};
        s.bw_hist = {cur.bw_hist[SC_BW_W-4:0], bwt[0], bwt[1], bwt[2]};
      end
      3'd4: begin
        s.cghr    = {cur.cghr[SC_CGHR_W-5:0], bh.dirs[0], bh.dirs[1], bh.dirs[2], bh.dirs[3]};
        s.bw_hist = {cur.bw_hist[SC_BW_W-5:0], bwt[0], bwt[1], bwt[2], bwt[3]};
      end
      default: begin
        s.cghr    = cur.cghr;
        s.bw_hist = cur.bw_hist;
      end
    endcase

    // Precompute cur.imli + 1..4 (saturated at 255) in parallel with bh; flat parallel clr mask!
    p1 = (cur.imli >= 8'd255) ? 8'd255 : (cur.imli + 8'd1);
    p2 = (cur.imli >= 8'd254) ? 8'd255 : (cur.imli + 8'd2);
    p3 = (cur.imli >= 8'd253) ? 8'd255 : (cur.imli + 8'd3);
    p4 = (cur.imli >= 8'd252) ? 8'd255 : (cur.imli + 8'd4);

    begin
      logic       after_c1, after_c2, after_c3;
      logic [2:0] inc_after;
      after_c3  = !clr[3];
      after_c2  = !(clr[3] | clr[2]);
      after_c1  = !(clr[3] | clr[2] | clr[1]);
      inc_cnt   = {2'd0, inc[0]} + {2'd0, inc[1]} + {2'd0, inc[2]} + {2'd0, inc[3]};
      inc_after = {2'd0, (inc[1] && after_c1)} + {2'd0, (inc[2] && after_c2)} + {2'd0, (inc[3] && after_c3)};
      if (|clr) begin
        s.imli = {5'd0, inc_after};
      end else begin
        case (inc_cnt)
          3'd1:    s.imli = p1;
          3'd2:    s.imli = p2;
          3'd3:    s.imli = p3;
          3'd4:    s.imli = p4;
          default: s.imli = cur.imli;
        endcase
      end
    end
    return s;
  endfunction

  function automatic logic [SC_BLKLHT_B-1:0] push_lht_blk(
    input logic [SC_BLKLHT_B-1:0] cur,
    /* verilator lint_off UNUSEDSIGNAL */
    input sc_blk_hist_t           bh
    /* verilator lint_on UNUSEDSIGNAL */
  );
    logic [SC_BLKLHT_B-1:0] v;
    v = cur;
    for (int i = 0; i < 4; i++) begin
      if (3'(i) < bh.n) v = {v[SC_BLKLHT_B-2:0], bh.dirs[i]};
    end
    return v;
  endfunction

  // ---- Architectural updates (parallel 8-lane commit -> scalars; T0 BRQ pop -> arch_blk_lht) ----
  always_comb begin
    logic [SC_BLKLHT_W-1:0] tidx;
    logic [NCOMMIT-1:0]     c_en, c_bwd, c_bwt, c_clr, c_inc;
    logic [3:0]             n_en, n_inc_all, n_inc_after;
    logic [7:0]             p_imli [9];
    logic [7:0]             dir_pk, bwt_pk;
    logic [NCOMMIT-1:0]     after_mask;
    logic                   any_clr, clr_ge;
    logic [2:0]             rk_after;

    for (int i = 0; i < NCOMMIT; i++) begin
      c_en[i]  = upd_valid[i] && (br_type[i] == BR_DIRECT);
      c_bwd[i] = (target[i] < base_pc[i]);
      c_bwt[i] = actual_dir[i] && c_bwd[i];
      c_clr[i] = c_en[i] && c_bwd[i] && !actual_dir[i];
      c_inc[i] = c_en[i] && c_bwd[i] &&  actual_dir[i];
    end

    // Parallel rank compaction of c_en lanes (max 8 bits; 3-level depth, 0 serial imli adders!)
    dir_pk   = '0;
    bwt_pk   = '0;
    n_en     = 4'd0;
    rk_after = 3'd0;
    for (int i = 0; i < NCOMMIT; i++) n_en = n_en + {3'd0, c_en[i]};
    for (int i = 0; i < NCOMMIT; i++) begin
      rk_after = 3'd0;
      for (int j = i + 1; j < NCOMMIT; j++) rk_after = rk_after + {2'd0, c_en[j]};
      if (c_en[i]) begin
        dir_pk[rk_after] = actual_dir[i];
        bwt_pk[rk_after] = c_bwt[i];
      end
    end

    case (n_en)
      4'd1: begin
        arch_sc_d.cghr    = {arch_sc_q.cghr[SC_CGHR_W-2:0], dir_pk[0]};
        arch_sc_d.bw_hist = {arch_sc_q.bw_hist[SC_BW_W-2:0], bwt_pk[0]};
      end
      4'd2: begin
        arch_sc_d.cghr    = {arch_sc_q.cghr[SC_CGHR_W-3:0], dir_pk[1:0]};
        arch_sc_d.bw_hist = {arch_sc_q.bw_hist[SC_BW_W-3:0], bwt_pk[1:0]};
      end
      4'd3: begin
        arch_sc_d.cghr    = {arch_sc_q.cghr[SC_CGHR_W-4:0], dir_pk[2:0]};
        arch_sc_d.bw_hist = {arch_sc_q.bw_hist[SC_BW_W-4:0], bwt_pk[2:0]};
      end
      4'd4: begin
        arch_sc_d.cghr    = {arch_sc_q.cghr[SC_CGHR_W-5:0], dir_pk[3:0]};
        arch_sc_d.bw_hist = {arch_sc_q.bw_hist[SC_BW_W-5:0], bwt_pk[3:0]};
      end
      4'd5: begin
        arch_sc_d.cghr    = {arch_sc_q.cghr[SC_CGHR_W-6:0], dir_pk[4:0]};
        arch_sc_d.bw_hist = {arch_sc_q.bw_hist[SC_BW_W-6:0], bwt_pk[4:0]};
      end
      4'd6: begin
        arch_sc_d.cghr    = {arch_sc_q.cghr[SC_CGHR_W-7:0], dir_pk[5:0]};
        arch_sc_d.bw_hist = {arch_sc_q.bw_hist[SC_BW_W-7:0], bwt_pk[5:0]};
      end
      4'd7: begin
        arch_sc_d.cghr    = {arch_sc_q.cghr[SC_CGHR_W-8:0], dir_pk[6:0]};
        arch_sc_d.bw_hist = {arch_sc_q.bw_hist[SC_BW_W-8:0], bwt_pk[6:0]};
      end
      4'd8: begin
        arch_sc_d.cghr    = {arch_sc_q.cghr[SC_CGHR_W-9:0], dir_pk[7:0]};
        arch_sc_d.bw_hist = {arch_sc_q.bw_hist[SC_BW_W-9:0], bwt_pk[7:0]};
      end
      default: begin
        arch_sc_d.cghr    = arch_sc_q.cghr;
        arch_sc_d.bw_hist = arch_sc_q.bw_hist;
      end
    endcase

    // t=0 pure-FF precomputed arch_sc_q.imli + 0..8 (saturated at 255)
    for (int k = 0; k <= NCOMMIT; k++) begin
      p_imli[k] = (arch_sc_q.imli >= (8'd255 - 8'(k))) ? 8'd255 : (arch_sc_q.imli + 8'(k));
    end

    // Youngest clear mask: after_mask[i] = 1 iff no clr at j >= i (i.e. strictly after youngest clr)
    any_clr = |c_clr;
    clr_ge  = 1'b0;
    for (int i = 0; i < NCOMMIT; i++) begin
      clr_ge = 1'b0;
      for (int j = i; j < NCOMMIT; j++) clr_ge = clr_ge | c_clr[j];
      after_mask[i] = !clr_ge;
    end
    n_inc_all   = 4'd0;
    n_inc_after = 4'd0;
    for (int i = 0; i < NCOMMIT; i++) begin
      n_inc_all   = n_inc_all   + {3'd0, c_inc[i]};
      n_inc_after = n_inc_after + {3'd0, (c_inc[i] && after_mask[i])};
    end
    arch_sc_d.imli = any_clr ? {4'd0, n_inc_after} : p_imli[n_inc_all];

    arch_lht_d = arch_lht_q;
    tidx       = blk_lht_idx(t0_pop_base[31:0]);
    if (t0_pop_cond) begin
      arch_lht_d[tidx] = {arch_lht_q[tidx][SC_BLKLHT_B-2:0], t0_pop_dir};
    end
  end

`ifndef SYNTHESIS
  sc_scalar_ck_t dbg_ref_arch_sc;
  always_comb begin
    dbg_ref_arch_sc = arch_sc_q;
    for (int i = 0; i < NCOMMIT; i++) begin
      if (upd_valid[i] && (br_type[i] == BR_DIRECT))
        dbg_ref_arch_sc = push_scalar_one(dbg_ref_arch_sc, actual_dir[i], target[i] < base_pc[i]);
    end
  end
  always_ff @(posedge clk) begin
    if (rst_n && (arch_sc_d !== dbg_ref_arch_sc))
      $error("bpu_sc_hist: parallel arch_sc_d mismatch got=%0h ref=%0h", arch_sc_d, dbg_ref_arch_sc);
  end
`endif

  // ---- Speculative updates (refetch / ovr / issue / hold) ----
  logic [SC_BLKLHT_W-1:0] s0_idx, r0_idx, r1_idx, s3_idx, rf_idx;
  assign s0_idx = blk_lht_idx(32'(s0_base >> SLOT_SHIFT));
  assign r0_idx = blk_lht_idx(32'(r0_base >> SLOT_SHIFT));
  assign r1_idx = blk_lht_idx(32'(r1_base >> SLOT_SHIFT));
  assign s3_idx = blk_lht_idx(32'(s3_base >> SLOT_SHIFT));
  assign rf_idx = blk_lht_idx(rf_rec_base[31:0]);

  // Precompute parallel refetch paths (M_CK vs M_ARCH) so late rep_ok only drives final 2:1 mux
  logic          rf_is_cond, rf_tk, rf_bwd;
  sc_scalar_ck_t rf_sc_rep, ovr_sc_base, ovr_sc_next, s0_sc_next;
  logic [SC_BLKLHT_N-1:0][SC_BLKLHT_B-1:0] lht_rf_rep, lht_ovr, lht_s0;

  always_comb begin
    logic [XLEN_BITS-1:0] rf_pc_next;
    logic [SC_BLKLHT_W-1:0] ob_idx;
    logic [SC_BLKLHT_B-1:0] ob_lht_pre;
    sc_blk_hist_t           ovr_bh;

    rf_pc_next = rf_pc + (rf_is_rvc ? XLEN_BITS'(2) : XLEN_BITS'(4));
    rf_is_cond = (rf_type == BR_DIRECT);
    rf_tk      = (refetch_address != rf_pc_next);
    rf_bwd     = (refetch_address < rf_pc);

    rf_sc_rep  = rf_is_cond ? push_scalar_one(rf_sc_ck, rf_tk, rf_bwd) : rf_sc_ck;
    lht_rf_rep = arch_lht_q;
    if (rf_is_cond) lht_rf_rep[rf_idx] = {arch_lht_q[rf_idx][SC_BLKLHT_B-2:0], rf_tk};

    // Override (S3 or S2): 3-point youngest-to-oldest undo of spec_lht_q + push_blk
    ovr_sc_base = sc_ovr ? s3_sc_ck    : r1_sc_ck;
    ovr_bh      = sc_ovr ? s3_blk_hist : s2_blk_hist;
    ob_idx      = sc_ovr ? s3_idx      : r1_idx;
    ob_lht_pre  = sc_ovr ? s3_s0_blk_lht : r1_s0_blk_lht;

    ovr_sc_next = push_scalar_blk(ovr_sc_base, ovr_bh);
    lht_ovr     = spec_lht_q;
    if (r0_valid)           lht_ovr[r0_idx] = r0_s0_blk_lht;
    if (sc_ovr && r1_valid) lht_ovr[r1_idx] = r1_s0_blk_lht;
    lht_ovr[ob_idx] = push_lht_blk(ob_lht_pre, ovr_bh);

    // Normal S0 issue
    s0_sc_next      = push_scalar_blk(spec_sc_q, s0_blk_hist);
    lht_s0          = spec_lht_q;
    lht_s0[s0_idx]  = push_lht_blk(spec_lht_q[s0_idx], s0_blk_hist);

    // Single final 2:1 mux on late s0_sc_next (pc_q -> u_ftb0 -> u_eval -> spec_sc_q/D!)
    begin
      sc_scalar_ck_t                           other_sc;
      logic [SC_BLKLHT_N-1:0][SC_BLKLHT_B-1:0] other_lht;
      logic                                    use_s0;
      if (refetch) begin
        other_sc  = pd_restore ? pd_sc_ck  : (rep_ok ? rf_sc_rep  : arch_sc_q);
        other_lht = pd_restore ? arch_lht_q : (rep_ok ? lht_rf_rep : arch_lht_q);
      end else if (ovr) begin
        other_sc  = ovr_sc_next;
        other_lht = lht_ovr;
      end else begin
        other_sc  = spec_sc_q;
        other_lht = spec_lht_q;
      end
      use_s0     = !refetch && !ovr && issue;
      spec_sc_d  = use_s0 ? s0_sc_next : other_sc;
      spec_lht_d = use_s0 ? lht_s0     : other_lht;
    end
  end

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      spec_sc_q  <= '0;
      arch_sc_q  <= '0;
      spec_lht_q <= '0;
      arch_lht_q <= '0;
    end else begin
      spec_sc_q  <= spec_sc_d;
      arch_sc_q  <= arch_sc_d;
      spec_lht_q <= spec_lht_d;
      arch_lht_q <= arch_lht_d;
    end
  end

  assign spec_sc_ck = spec_sc_q;
  assign s0_blk_lht = spec_lht_q[s0_idx];

  logic unused_hi;
  assign unused_hi = ^{rf_rec_base[FTB_VA_BITS-1:32], t0_pop_base[FTB_VA_BITS-1:32],
                       s0_base[XLEN_BITS-1:33], s0_base[0],
                       r0_base[XLEN_BITS-1:33], r0_base[0],
                       r1_base[XLEN_BITS-1:33], r1_base[0],
                       s3_base[XLEN_BITS-1:33], s3_base[0]};

endmodule
`default_nettype wire
