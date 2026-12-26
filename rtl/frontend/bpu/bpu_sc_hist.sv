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
  input  logic                    rf_s0_go,
  input  logic [XLEN_BITS-1:0]    s0_base,
  input  sc_blk_hist_t            s0_blk_hist,
  input  sc_blk_hist_t            rf_s0_blk_hist_ck,
  input  sc_blk_hist_t            rf_s0_blk_hist_ar,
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
  // Architectural commit updates (1-branch/cycle scalars on train_pkt; arch_blk_lht on T0 pop)
  input  logic                    train_valid,
  input  logic [XLEN_BITS-1:0]    train_pc,
  input  logic [2:0]              train_br_type,
  input  logic                    train_actual_dir,
  input  logic [XLEN_BITS-1:0]    train_target,
  input  logic                    t0_pop_cond,
  input  logic [FTB_VA_BITS-1:0]  t0_pop_base,
  input  logic                    t0_pop_dir,
  // Registered S0 views (pure FF!) + post-restore view for EXP-118 win64_wbp (rf_s0_go)
  output sc_scalar_ck_t           spec_sc_ck,
  output logic [SC_BLKLHT_B-1:0]  s0_blk_lht,
  output sc_scalar_ck_t           rf_post_sc_ck,
  output logic [SC_BLKLHT_B-1:0]  rf_post_s0_blk_lht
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

    // Wave 8: direct bit-decoded act[3:0] + Pair-A/Pair-B parallel MUX3 tree for imli (no 4b popcount adder!)
    act[0] = |bh.n;
    act[1] = bh.n[2] || bh.n[1];
    act[2] = bh.n[2] || (bh.n[1] && bh.n[0]);
    act[3] = bh.n[2];
    for (int i = 0; i < 4; i++) begin
      bwt[i] = bh.dirs[i] && bh.bwd[i];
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
      logic       a0, a1, b0, b1, any_clr;
      logic       e1, e2, e3;
      logic [1:0] inc_after;
      logic [7:0] q0, q1, q2, imli_no_clr;
      a0 = !inc[1] && !inc[0];
      a1 =  inc[1] ^   inc[0];
      b0 = !inc[3] && !inc[2];
      b1 =  inc[3] ^   inc[2];
      q0 = a0 ? cur.imli : (a1 ? p1 : p2);
      q1 = a0 ? p1       : (a1 ? p2 : p3);
      q2 = a0 ? p2       : (a1 ? p3 : p4);
      imli_no_clr = b0 ? q0 : (b1 ? q1 : q2);

      // When |clr == 1, at least one slot cleared so at most 3 slots after it can increment (inc_after in 0..3).
      // inc[1] and clr[1] are mutually exclusive, so !clr[1] is redundant in e1.
      any_clr   = |clr;
      e1        = inc[1] && !clr[2] && !clr[3];
      e2        = inc[2] && !clr[3];
      e3        = inc[3];
      inc_after = { (e1 && e2) || (e1 && e3) || (e2 && e3), e1 ^ e2 ^ e3 };
      s.imli    = { ({6{!any_clr}} & imli_no_clr[7:2]), (any_clr ? inc_after : imli_no_clr[1:0]) };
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

  // ---- Architectural updates (1-branch/cycle scalars on train_pkt; T0 pop -> arch_blk_lht) ----
  always_comb begin
    logic [SC_BLKLHT_W-1:0] tidx;
    arch_sc_d = (train_valid && (train_br_type == BR_DIRECT))
                ? push_scalar_one(arch_sc_q, train_actual_dir, (train_target < train_pc))
                : arch_sc_q;

    arch_lht_d = arch_lht_q;
    tidx       = blk_lht_idx(t0_pop_base[31:0]);
    if (t0_pop_cond) begin
      arch_lht_d[tidx] = {arch_lht_q[tidx][SC_BLKLHT_B-2:0], t0_pop_dir};
    end
  end

  // ---- Speculative updates (refetch / ovr / issue / hold) ----
  logic [SC_BLKLHT_W-1:0] s0_idx, r0_idx, r1_idx, s3_idx, rf_idx, rf_s0_idx;
  assign s0_idx    = blk_lht_idx(32'(s0_base >> SLOT_SHIFT));
  assign r0_idx    = blk_lht_idx(32'(r0_base >> SLOT_SHIFT));
  assign r1_idx    = blk_lht_idx(32'(r1_base >> SLOT_SHIFT));
  assign s3_idx    = blk_lht_idx(32'(s3_base >> SLOT_SHIFT));
  assign rf_idx    = blk_lht_idx(rf_rec_base[31:0]);
  assign rf_s0_idx = blk_lht_idx(32'(refetch_address >> SLOT_SHIFT));

  // Precompute parallel refetch paths (M_CK vs M_ARCH) and parallel S2/S3 override scalar pushes (Wave 4 W4-2)
  // E1-V2.3: zero 64:1 read mux on late u_rf_rec rf_idx — pre-read arch_lht_q[rf_s0_idx] at t=0.05ns, compute
  // push_lht_blk for both no_rep & yes_rep in parallel, and apply flat per-entry updates (-370 ps off spec_lht_q!).
  logic          rf_is_cond, rf_tk, rf_bwd;
  sc_scalar_ck_t rf_sc_rep, rf_sc_post, rf_sc_s0_pd, rf_sc_s0_ck, rf_sc_s0_ar, rf_sc_s0_next;
  sc_scalar_ck_t s2_sc_next, s3_sc_next, s0_sc_next;
  logic [SC_BLKLHT_B-1:0]                  rf_post_s0_lht;
  logic [SC_BLKLHT_N-1:0][SC_BLKLHT_B-1:0] rf_lht_fin, lht_ovr, lht_s0;

  always_comb begin
    logic [XLEN_BITS-1:0]   rf_pc_next;
    logic [SC_BLKLHT_W-1:0] ob_idx;
    logic [SC_BLKLHT_B-1:0] s2_lht_val, s3_lht_val, ob_lht_val;
    logic                   rf_do_rep, rf_idx_eq_s0;
    logic [SC_BLKLHT_B-1:0] arch_s0_lht, arch_s0_lht_rep;
    logic [SC_BLKLHT_B-1:0] rf_s0_lht_ar, rf_s0_lht_no_rep_ck, rf_s0_lht_yes_rep_ck, rf_s0_lht_ck, rf_s0_lht_fin;

    rf_pc_next   = rf_pc + (rf_is_rvc ? XLEN_BITS'(2) : XLEN_BITS'(4));
    rf_is_cond   = (rf_type == BR_DIRECT);
    rf_tk        = (refetch_address != rf_pc_next);
    rf_bwd       = (refetch_address < rf_pc);
    rf_do_rep    = !pd_restore && rep_ok && rf_is_cond;
    rf_idx_eq_s0 = (rf_idx == rf_s0_idx);

    // E1-V2.4: decoupled CK/AR hist_rf_ck & hist_rf_ar -> ZERO rep_ok before push_scalar_blk & push_lht_blk!
    rf_sc_rep     = rf_is_cond ? push_scalar_one(rf_sc_ck, rf_tk, rf_bwd) : rf_sc_ck;
    rf_sc_post    = pd_restore ? pd_sc_ck : (rep_ok ? rf_sc_rep : arch_sc_q);
    rf_sc_s0_pd   = push_scalar_blk(pd_sc_ck,  rf_s0_blk_hist_ar);
    rf_sc_s0_ck   = push_scalar_blk(rf_sc_rep, rf_s0_blk_hist_ck);
    rf_sc_s0_ar   = push_scalar_blk(arch_sc_q, rf_s0_blk_hist_ar);
    rf_sc_s0_next = pd_restore ? rf_sc_s0_pd : (rep_ok ? rf_sc_s0_ck : rf_sc_s0_ar);

    arch_s0_lht          = arch_lht_q[rf_s0_idx];
    arch_s0_lht_rep      = {arch_s0_lht[SC_BLKLHT_B-2:0], rf_tk};
    rf_post_s0_lht       = (rf_do_rep && rf_idx_eq_s0) ? arch_s0_lht_rep : arch_s0_lht;
    rf_s0_lht_ar         = push_lht_blk(arch_s0_lht,     rf_s0_blk_hist_ar);
    rf_s0_lht_no_rep_ck  = push_lht_blk(arch_s0_lht,     rf_s0_blk_hist_ck);
    rf_s0_lht_yes_rep_ck = push_lht_blk(arch_s0_lht_rep, rf_s0_blk_hist_ck);
    rf_s0_lht_ck         = (rf_is_cond && rf_idx_eq_s0) ? rf_s0_lht_yes_rep_ck : rf_s0_lht_no_rep_ck;
    rf_s0_lht_fin        = (pd_restore || !rep_ok) ? rf_s0_lht_ar : rf_s0_lht_ck;

    for (int i = 0; i < SC_BLKLHT_N; i++) begin
      logic hit_s0_i, hit_rf_i;
      hit_s0_i = rf_s0_go  && (rf_s0_idx == SC_BLKLHT_W'(i));
      hit_rf_i = rf_do_rep && (rf_idx    == SC_BLKLHT_W'(i));
      if (hit_s0_i)      rf_lht_fin[i] = rf_s0_lht_fin;
      else if (hit_rf_i) rf_lht_fin[i] = {arch_lht_q[i][SC_BLKLHT_B-2:0], rf_tk};
      else               rf_lht_fin[i] = arch_lht_q[i];
    end

    // Parallel S2 & S3 scalar/LHT pushes (no sc_ovr mux before push_scalar_blk!)
    s2_sc_next = push_scalar_blk(r1_sc_ck, s2_blk_hist);
    s3_sc_next = push_scalar_blk(s3_sc_ck, s3_blk_hist);
    s2_lht_val = push_lht_blk(r1_s0_blk_lht, s2_blk_hist);
    s3_lht_val = push_lht_blk(s3_s0_blk_lht, s3_blk_hist);

    ob_idx     = sc_ovr ? s3_idx     : r1_idx;
    ob_lht_val = sc_ovr ? s3_lht_val : s2_lht_val;
    lht_ovr    = spec_lht_q;
    if (r0_valid)           lht_ovr[r0_idx] = r0_s0_blk_lht;
    if (sc_ovr && r1_valid) lht_ovr[r1_idx] = r1_s0_blk_lht;
    lht_ovr[ob_idx] = ob_lht_val;

    // Normal S0 issue
    s0_sc_next      = push_scalar_blk(spec_sc_q, s0_blk_hist);
    lht_s0          = spec_lht_q;
    lht_s0[s0_idx]  = push_lht_blk(spec_lht_q[s0_idx], s0_blk_hist);

    // Final flat selection: mutually exclusive use_s0 placed at outer 2:1 mux for critical S0 path (#100)!
    begin
      sc_scalar_ck_t                           non_s0_sc, early_sc;
      logic [SC_BLKLHT_N-1:0][SC_BLKLHT_B-1:0] other_lht;
      logic                                    use_s0, use_s2_ovr;
      if (refetch) begin
        early_sc  = rf_s0_go ? rf_sc_s0_next : rf_sc_post;
        other_lht = rf_lht_fin;
      end else if (ovr) begin
        early_sc  = s3_sc_next;
        other_lht = lht_ovr;
      end else begin
        early_sc  = spec_sc_q;
        other_lht = spec_lht_q;
      end
      use_s0     = !refetch && !ovr && issue;
      use_s2_ovr = !refetch &&  ovr && !sc_ovr;
      non_s0_sc  = use_s2_ovr ? s2_sc_next : early_sc;
      spec_sc_d  = use_s0     ? s0_sc_next : non_s0_sc;
      spec_lht_d = use_s0     ? lht_s0     : other_lht;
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

  assign spec_sc_ck         = spec_sc_q;
  assign s0_blk_lht         = spec_lht_q[s0_idx];
  assign rf_post_sc_ck      = rf_sc_post;
  assign rf_post_s0_blk_lht = rf_post_s0_lht;

  logic unused_hi;
  assign unused_hi = ^{rf_rec_base[FTB_VA_BITS-1:32], t0_pop_base[FTB_VA_BITS-1:32],
                       s0_base[XLEN_BITS-1:33], s0_base[0],
                       r0_base[XLEN_BITS-1:33], r0_base[0],
                       r1_base[XLEN_BITS-1:33], r1_base[0],
                       s3_base[XLEN_BITS-1:33], s3_base[0]};

endmodule
`default_nettype wire
