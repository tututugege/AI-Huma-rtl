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
  input  logic                    s0_imli_bwd_nt,
  input  logic                    s0_imli_bwd_tk,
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
  input  logic                    s2_imli_bwd_nt,
  input  logic                    s2_imli_bwd_tk,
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

  // Zero-carry 3:2 CSA check: (a + (is_rvc ? 2 : 4)) != b  <=>  (a + c + ~b) != '1
  function automatic logic neq_add_2_4(
    input logic [XLEN_BITS-1:0] a,
    input logic [XLEN_BITS-1:0] b,
    input logic                 is_rvc
  );
    logic [XLEN_BITS-1:0] c, nb, s, k;
    c  = is_rvc ? XLEN_BITS'(2) : XLEN_BITS'(4);
    nb = ~b;
    s  = a ^ c ^ nb;
    k  = {((a[XLEN_BITS-2:0] & c[XLEN_BITS-2:0]) |
           (c[XLEN_BITS-2:0] & nb[XLEN_BITS-2:0]) |
           (a[XLEN_BITS-2:0] & nb[XLEN_BITS-2:0])), 1'b0};
    return !(&(s ^ k));
  endfunction

  // Balanced 8x8b prefix-tree 64-bit unsigned '<' comparator
  function automatic logic lt_u64(
    input logic [XLEN_BITS-1:0] a,
    input logic [XLEN_BITS-1:0] b
  );
    logic [7:0] lt8, eq8;
    logic [3:0] lt16, eq16;
    logic [1:0] lt32;
    logic       eq32_hi;
    for (int g = 0; g < 8; g++) begin
      lt8[g] = (a[g * 8 +: 8] <  b[g * 8 +: 8]);
      eq8[g] = (a[g * 8 +: 8] == b[g * 8 +: 8]);
    end
    for (int g = 0; g < 4; g++) begin
      lt16[g] = lt8[2 * g + 1]  || (eq8[2 * g + 1]  && lt8[2 * g]);
      eq16[g] = eq8[2 * g + 1]  && eq8[2 * g];
    end
    for (int g = 0; g < 2; g++) begin
      lt32[g] = lt16[2 * g + 1] || (eq16[2 * g + 1] && lt16[2 * g]);
    end
    eq32_hi = eq16[3] && eq16[2];
    return lt32[1] || (eq32_hi && lt32[0]);
  endfunction

  function automatic logic [3:0] bh_act_mask(input logic [2:0] n);
    return {n[2], n[2] || (n[1] && n[0]), n[2] || n[1], |n};
  endfunction

  function automatic logic [SC_CGHR_W-1:0] push_cghr_blk(
    input logic [SC_CGHR_W-1:0] cur,
    /* verilator lint_off UNUSEDSIGNAL */
    input sc_blk_hist_t         bh
    /* verilator lint_on UNUSEDSIGNAL */
  );
    case (bh.n)
      3'd1:    return {cur[SC_CGHR_W-2:0], bh.dirs[0]};
      3'd2:    return {cur[SC_CGHR_W-3:0], bh.dirs[0], bh.dirs[1]};
      3'd3:    return {cur[SC_CGHR_W-4:0], bh.dirs[0], bh.dirs[1], bh.dirs[2]};
      3'd4:    return {cur[SC_CGHR_W-5:0], bh.dirs[0], bh.dirs[1], bh.dirs[2], bh.dirs[3]};
      default: return cur;
    endcase
  endfunction

  function automatic logic [SC_BW_W-1:0] push_bw_blk(
    input logic [SC_BW_W-1:0] cur,
    input sc_blk_hist_t       bh
  );
    logic [3:0] bwt;
    bwt = bh.dirs & bh.bwd;
    case (bh.n)
      3'd1:    return {cur[SC_BW_W-2:0], bwt[0]};
      3'd2:    return {cur[SC_BW_W-3:0], bwt[0], bwt[1]};
      3'd3:    return {cur[SC_BW_W-4:0], bwt[0], bwt[1], bwt[2]};
      3'd4:    return {cur[SC_BW_W-5:0], bwt[0], bwt[1], bwt[2], bwt[3]};
      default: return cur;
    endcase
  endfunction

  // S3 Algebraic Collapse ("at most 1 taken per fetch block, always last active slot"):
  //   Earlier slots are strictly NT (any bwd NT clears imli to 0); only last active slot can be bwd TK (+1).
  //   Collapses p2/p3/p4, Pair-A/B MUX3, and inc_after into 2-gate selection over {cur, cur+1, 0, 1}!
  function automatic logic [SC_IMLI_W-1:0] push_imli_fast(
    input logic [SC_IMLI_W-1:0] cur_imli,
    input logic                 any_bwd_nt,
    input logic                 win_bwd_tk
  );
    logic [SC_IMLI_W-1:0] p1;
    p1 = (&cur_imli) ? 8'hff : (cur_imli + 8'd1);
    return any_bwd_nt ? {7'd0, win_bwd_tk} : (win_bwd_tk ? p1 : cur_imli);
  endfunction

  function automatic sc_scalar_ck_t push_scalar_blk_fast(
    input sc_scalar_ck_t cur,
    input sc_blk_hist_t  bh,
    input logic          any_bwd_nt,
    input logic          win_bwd_tk
  );
    sc_scalar_ck_t s;
    s.cghr    = push_cghr_blk(cur.cghr, bh);
    s.bw_hist = push_bw_blk(cur.bw_hist, bh);
    s.imli    = push_imli_fast(cur.imli, any_bwd_nt, win_bwd_tk);
    return s;
  endfunction

  function automatic sc_scalar_ck_t push_scalar_blk(
    input sc_scalar_ck_t cur,
    input sc_blk_hist_t  bh
  );
    logic [3:0] act;
    act = bh_act_mask(bh.n);
    return push_scalar_blk_fast(cur, bh, |(act & bh.bwd & ~bh.dirs), |(act & bh.bwd & bh.dirs));
  endfunction

  // Balanced 4x4x4 radix-4 64:1 MUX for 10-bit blk_lht read (decoupled from 8x8 late_hi8 640-load tree!)
  function automatic logic [SC_BLKLHT_B-1:0] mux64_lht(
    input logic [SC_BLKLHT_N-1:0][SC_BLKLHT_B-1:0] arr,
    input logic [SC_BLKLHT_W-1:0]                  idx
  );
    logic [15:0][SC_BLKLHT_B-1:0] g16;
    logic [3:0][SC_BLKLHT_B-1:0]  g4;
    for (int g = 0; g < 16; g++) begin
      g16[g] = arr[{4'(g), idx[1:0]}];
    end
    for (int g = 0; g < 4; g++) begin
      g4[g] = g16[{2'(g), idx[3:2]}];
    end
    return g4[idx[5:4]];
  endfunction

  // Flat 1-stage shift mux for blk_lht (replaces 4-stage serial loop!)
  function automatic logic [SC_BLKLHT_B-1:0] push_lht_blk(
    input logic [SC_BLKLHT_B-1:0] cur,
    /* verilator lint_off UNUSEDSIGNAL */
    input sc_blk_hist_t           bh
    /* verilator lint_on UNUSEDSIGNAL */
  );
    case (bh.n)
      3'd1:    return {cur[SC_BLKLHT_B-2:0], bh.dirs[0]};
      3'd2:    return {cur[SC_BLKLHT_B-3:0], bh.dirs[0], bh.dirs[1]};
      3'd3:    return {cur[SC_BLKLHT_B-4:0], bh.dirs[0], bh.dirs[1], bh.dirs[2]};
      3'd4:    return {cur[SC_BLKLHT_B-5:0], bh.dirs[0], bh.dirs[1], bh.dirs[2], bh.dirs[3]};
      default: return cur;
    endcase
  endfunction

  // Fused 1-stage refetch LHT shift (0..5 bits: combines optional +1 rf_rep shift with bh.n in 1 flat mux!)
  function automatic logic [SC_BLKLHT_B-1:0] push_lht_rf(
    input logic [SC_BLKLHT_B-1:0] cur,
    input logic                   rep_shift,
    /* verilator lint_off UNUSEDSIGNAL */
    input sc_blk_hist_t           bh
    /* verilator lint_on UNUSEDSIGNAL */
  );
    case ({rep_shift, bh.n})
      4'b0_001: return {cur[SC_BLKLHT_B-2:0], bh.dirs[0]};
      4'b0_010: return {cur[SC_BLKLHT_B-3:0], bh.dirs[0], bh.dirs[1]};
      4'b0_011: return {cur[SC_BLKLHT_B-4:0], bh.dirs[0], bh.dirs[1], bh.dirs[2]};
      4'b0_100: return {cur[SC_BLKLHT_B-5:0], bh.dirs[0], bh.dirs[1], bh.dirs[2], bh.dirs[3]};
      4'b1_000: return {cur[SC_BLKLHT_B-2:0], 1'b0};
      4'b1_001: return {cur[SC_BLKLHT_B-3:0], 1'b0, bh.dirs[0]};
      4'b1_010: return {cur[SC_BLKLHT_B-4:0], 1'b0, bh.dirs[0], bh.dirs[1]};
      4'b1_011: return {cur[SC_BLKLHT_B-5:0], 1'b0, bh.dirs[0], bh.dirs[1], bh.dirs[2]};
      4'b1_100: return {cur[SC_BLKLHT_B-6:0], 1'b0, bh.dirs[0], bh.dirs[1], bh.dirs[2], bh.dirs[3]};
      default:  return rep_shift ? {cur[SC_BLKLHT_B-2:0], 1'b0} : cur;
    endcase
  endfunction

  // ---- Architectural updates (1-branch/cycle scalars on train_pkt; T0 pop -> arch_blk_lht) ----
  always_comb begin
    logic [SC_BLKLHT_W-1:0] tidx;
    arch_sc_d = (train_valid && (train_br_type == BR_DIRECT))
                ? push_scalar_one(arch_sc_q, train_actual_dir, lt_u64(train_target, train_pc))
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

  always_comb begin
    logic [SC_BLKLHT_W-1:0] ob_idx, late_idx;
    logic [SC_BLKLHT_B-1:0] s0_lht_val, s2_lht_val, s3_lht_val, ob_lht_val;
    logic [SC_BLKLHT_B-1:0] arch_s0_lht, arch_s0_lht_rep;
    logic [SC_BLKLHT_B-1:0] rf_s0_val0, rf_s0_val, late_lht_val;
    sc_blk_hist_t           rf_eff_bh;
    logic                   rf_do_rep, rf_idx_eq_s0, rf_rep_s0, use_rf_ck, late_en;
    logic [3:0]             ck_act;
    logic                   ck_bwd_nt, ck_bwd_tk, rf_bwt;
    logic [SC_IMLI_W-1:0]   rf_p1, rf_p2, ck_imli_keep, ck_imli_clr, ck_imli_inc;
    logic [SC_CGHR_W-1:0]   ck_cghr_keep, ck_cghr_tk0, ck_cghr_tk1;
    logic [SC_BW_W-1:0]     ck_bw_keep, ck_bw_bwt0, ck_bw_bwt1;
    logic [7:0]             late_lo8, late_hi8, rf_lo8, rf_hi8, r0_lo8, r0_hi8, r1_lo8, r1_hi8;
    logic [4:0]             rf_s0_tk_oh;
    logic                   use_s0, use_s2_ovr, r1_ovr_en;

    rf_is_cond   = (rf_type == BR_DIRECT);
    rf_tk        = neq_add_2_4(rf_pc, refetch_address, rf_is_rvc);
    rf_bwd       = lt_u64(refetch_address, rf_pc);
    rf_bwt       = rf_tk && rf_bwd;
    use_rf_ck    = !pd_restore && rep_ok;
    rf_do_rep    = use_rf_ck && rf_is_cond;
    rf_idx_eq_s0 = (rf_idx == rf_s0_idx);

    // Parallel refetch scalar/imli precomputation: rf_tk/rf_bwd hit ONLY final 2:1/3:1 mux (0 adders after rf_pc!)
    rf_p1 = (&rf_sc_ck.imli)          ? 8'hff : (rf_sc_ck.imli + 8'd1);
    rf_p2 = (rf_sc_ck.imli >= 8'd254) ? 8'hff : (rf_sc_ck.imli + 8'd2);

    rf_sc_rep.cghr    = rf_is_cond ? {rf_sc_ck.cghr[SC_CGHR_W-2:0], rf_tk}  : rf_sc_ck.cghr;
    rf_sc_rep.bw_hist = rf_is_cond ? {rf_sc_ck.bw_hist[SC_BW_W-2:0], rf_bwt} : rf_sc_ck.bw_hist;
    rf_sc_rep.imli    = (rf_is_cond && rf_bwd) ? (rf_tk ? rf_p1 : 8'd0) : rf_sc_ck.imli;
    rf_sc_post        = pd_restore ? pd_sc_ck : (rep_ok ? rf_sc_rep : arch_sc_q);

    ck_act       = bh_act_mask(rf_s0_blk_hist_ck.n);
    ck_bwd_nt    = |(ck_act & rf_s0_blk_hist_ck.bwd & ~rf_s0_blk_hist_ck.dirs);
    ck_bwd_tk    = |(ck_act & rf_s0_blk_hist_ck.bwd &  rf_s0_blk_hist_ck.dirs);
    ck_cghr_keep = push_cghr_blk(rf_sc_ck.cghr, rf_s0_blk_hist_ck);
    ck_cghr_tk0  = push_cghr_blk({rf_sc_ck.cghr[SC_CGHR_W-2:0], 1'b0}, rf_s0_blk_hist_ck);
    ck_cghr_tk1  = push_cghr_blk({rf_sc_ck.cghr[SC_CGHR_W-2:0], 1'b1}, rf_s0_blk_hist_ck);
    ck_bw_keep   = push_bw_blk(rf_sc_ck.bw_hist, rf_s0_blk_hist_ck);
    ck_bw_bwt0   = push_bw_blk({rf_sc_ck.bw_hist[SC_BW_W-2:0], 1'b0}, rf_s0_blk_hist_ck);
    ck_bw_bwt1   = push_bw_blk({rf_sc_ck.bw_hist[SC_BW_W-2:0], 1'b1}, rf_s0_blk_hist_ck);
    ck_imli_keep = ck_bwd_nt ? {7'd0, ck_bwd_tk} : (ck_bwd_tk ? rf_p1 : rf_sc_ck.imli);
    ck_imli_clr  = {7'd0, ck_bwd_tk};
    ck_imli_inc  = ck_bwd_nt ? {7'd0, ck_bwd_tk} : (ck_bwd_tk ? rf_p2 : rf_p1);

    rf_sc_s0_ck.cghr    = rf_is_cond ? (rf_tk  ? ck_cghr_tk1 : ck_cghr_tk0) : ck_cghr_keep;
    rf_sc_s0_ck.bw_hist = rf_is_cond ? (rf_bwt ? ck_bw_bwt1  : ck_bw_bwt0)  : ck_bw_keep;
    rf_sc_s0_ck.imli    = (rf_is_cond && rf_bwd) ? (rf_tk ? ck_imli_inc : ck_imli_clr) : ck_imli_keep;

    rf_sc_s0_pd   = push_scalar_blk(pd_sc_ck,  rf_s0_blk_hist_ar);
    rf_sc_s0_ar   = push_scalar_blk(arch_sc_q, rf_s0_blk_hist_ar);
    rf_sc_s0_next = pd_restore ? rf_sc_s0_pd : (rep_ok ? rf_sc_s0_ck : rf_sc_s0_ar);

    // Single-instance fused LHT push + single 10b late_lht_val + single final 2:1 mux at every FF!
    //   - Pre-muxes rf_eff_bh in parallel with radix-4 mux64_lht(arch_lht_q, rf_s0_idx) (cuts 4 serial muxes -> 1!).
    arch_s0_lht     = mux64_lht(arch_lht_q, rf_s0_idx);
    arch_s0_lht_rep = {arch_s0_lht[SC_BLKLHT_B-2:0], rf_tk};
    rf_rep_s0       = rf_do_rep && rf_idx_eq_s0;
    rf_post_s0_lht  = rf_rep_s0 ? arch_s0_lht_rep : arch_s0_lht;

    rf_eff_bh    = use_rf_ck ? rf_s0_blk_hist_ck : rf_s0_blk_hist_ar;
    rf_s0_tk_oh  = (rf_s0_blk_hist_ck.n <= 3'd4) ? (5'd1 << rf_s0_blk_hist_ck.n) : 5'd0;
    rf_s0_val0   = push_lht_rf(arch_s0_lht, rf_rep_s0, rf_eff_bh);
    rf_s0_val    = {rf_s0_val0[SC_BLKLHT_B-1:5],
                    rf_s0_val0[4:0] | ({5{rf_tk && rf_rep_s0}} & rf_s0_tk_oh)};

    // Parallel S0 / S2 / S3 scalar & single-instance LHT pushes
    s0_sc_next = push_scalar_blk_fast(spec_sc_q, s0_blk_hist, s0_imli_bwd_nt, s0_imli_bwd_tk);
    s2_sc_next = push_scalar_blk_fast(r1_sc_ck,  s2_blk_hist, s2_imli_bwd_nt, s2_imli_bwd_tk);
    s3_sc_next = push_scalar_blk(s3_sc_ck, s3_blk_hist);

    s0_lht_val = push_lht_blk(mux64_lht(spec_lht_q, s0_idx), s0_blk_hist);
    s2_lht_val = push_lht_blk(r1_s0_blk_lht, s2_blk_hist);
    s3_lht_val = push_lht_blk(s3_s0_blk_lht, s3_blk_hist);

    ob_idx       = sc_ovr ? s3_idx     : r1_idx;
    ob_lht_val   = sc_ovr ? s3_lht_val : s2_lht_val;
    use_s0       = !refetch && !ovr && issue;
    use_s2_ovr   = !refetch &&  ovr && !sc_ovr;

    // Mutually-exclusive single-entry late LHT write: (refetch && rf_s0_go) | (!refetch && ovr) | use_s0
    late_lht_val = refetch ? rf_s0_val : (ovr ? ob_lht_val : s0_lht_val);
    late_idx     = refetch ? rf_s0_idx : (ovr ? ob_idx     : s0_idx);
    late_en      = refetch ? rf_s0_go  : (ovr || issue);

    late_lo8  = 8'd1 << late_idx[2:0];
    late_hi8  = {8{late_en}} & (8'd1 << late_idx[5:3]);
    rf_lo8    = 8'd1 << rf_idx[2:0];
    rf_hi8    = {8{rf_do_rep}} & (8'd1 << rf_idx[5:3]);
    r0_lo8    = 8'd1 << r0_idx[2:0];
    r0_hi8    = {8{r0_valid}} & (8'd1 << r0_idx[5:3]);
    r1_ovr_en = sc_ovr && r1_valid;
    r1_lo8    = 8'd1 << r1_idx[2:0];
    r1_hi8    = {8{r1_ovr_en}} & (8'd1 << r1_idx[5:3]);

    for (int b = 0; b < 8; b++) begin
      for (int r = 0; r < 8; r++) begin
        int                     idx_i;
        logic                   late_wr_i, rf_hit_i, r0_hit_i, r1_hit_i;
        logic [SC_BLKLHT_B-1:0] base_rf_i, base_ovr_i, base_lht_i;
        idx_i      = (b << 3) | r;
        late_wr_i  = late_hi8[b] && late_lo8[r];
        rf_hit_i   = rf_hi8[b]   && rf_lo8[r];
        r0_hit_i   = r0_hi8[b]   && r0_lo8[r];
        r1_hit_i   = r1_hi8[b]   && r1_lo8[r];
        base_rf_i  = rf_hit_i ? {arch_lht_q[idx_i][SC_BLKLHT_B-2:0], rf_tk} : arch_lht_q[idx_i];
        base_ovr_i = r1_hit_i ? r1_s0_blk_lht : (r0_hit_i ? r0_s0_blk_lht : spec_lht_q[idx_i]);
        base_lht_i = refetch  ? base_rf_i : (ovr ? base_ovr_i : spec_lht_q[idx_i]);
        spec_lht_d[idx_i] = late_wr_i ? late_lht_val : base_lht_i;
      end
    end

    // Final flat selection for scalars: mutually exclusive use_s0 placed at outer 2:1 mux!
    begin
      sc_scalar_ck_t non_s0_sc, early_sc;
      if (refetch)  early_sc = rf_s0_go ? rf_sc_s0_next : rf_sc_post;
      else if (ovr) early_sc = s3_sc_next;
      else          early_sc = spec_sc_q;
      non_s0_sc = use_s2_ovr ? s2_sc_next : early_sc;
      spec_sc_d = use_s0     ? s0_sc_next : non_s0_sc;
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
  assign s0_blk_lht         = mux64_lht(spec_lht_q, s0_idx);
  assign rf_post_sc_ck      = rf_sc_post;
  assign rf_post_s0_blk_lht = rf_post_s0_lht;

`ifndef SYNTHESIS
  function automatic logic bh_trunc_ok(input logic [2:0] n, input logic [2:0] dirs_lo);
    logic a1, a2, a3;
    a1 = n[2] || n[1];
    a2 = n[2] || (n[1] && n[0]);
    a3 = n[2];
    return !((a1 && dirs_lo[0]) || (a2 && dirs_lo[1]) || (a3 && dirs_lo[2]));
  endfunction

  logic [3:0] dbg_s0_act, dbg_s2_act;
  assign dbg_s0_act = bh_act_mask(s0_blk_hist.n);
  assign dbg_s2_act = bh_act_mask(s2_blk_hist.n);

  // Structural invariant: fetch block truncates at first taken branch (only last active slot may be taken)
  assert property (@(posedge clk) disable iff (!rst_n)
    (!refetch && !ovr && issue) |-> bh_trunc_ok(s0_blk_hist.n, s0_blk_hist.dirs[2:0]));
  assert property (@(posedge clk) disable iff (!rst_n)
    (!refetch && ovr && !sc_ovr) |-> bh_trunc_ok(s2_blk_hist.n, s2_blk_hist.dirs[2:0]));
  assert property (@(posedge clk) disable iff (!rst_n)
    (!refetch && ovr && sc_ovr) |-> bh_trunc_ok(s3_blk_hist.n, s3_blk_hist.dirs[2:0]));
  assert property (@(posedge clk) disable iff (!rst_n)
    (refetch && rf_s0_go && !pd_restore && rep_ok) |-> bh_trunc_ok(rf_s0_blk_hist_ck.n, rf_s0_blk_hist_ck.dirs[2:0]));
  assert property (@(posedge clk) disable iff (!rst_n)
    (refetch && rf_s0_go && (pd_restore || !rep_ok)) |-> bh_trunc_ok(rf_s0_blk_hist_ar.n, rf_s0_blk_hist_ar.dirs[2:0]));
  // Bypass & fast-compare bit-exact equivalence checks
  assert property (@(posedge clk) disable iff (!rst_n)
    (!refetch && !ovr && issue) |->
      ((s0_imli_bwd_nt === |(dbg_s0_act & s0_blk_hist.bwd & ~s0_blk_hist.dirs)) &&
       (s0_imli_bwd_tk === |(dbg_s0_act & s0_blk_hist.bwd &  s0_blk_hist.dirs))));
  assert property (@(posedge clk) disable iff (!rst_n)
    (!refetch && ovr && !sc_ovr) |->
      ((s2_imli_bwd_nt === |(dbg_s2_act & s2_blk_hist.bwd & ~s2_blk_hist.dirs)) &&
       (s2_imli_bwd_tk === |(dbg_s2_act & s2_blk_hist.bwd &  s2_blk_hist.dirs))));
  assert property (@(posedge clk) disable iff (!rst_n)
    refetch |-> ((rf_tk  === (refetch_address != (rf_pc + (rf_is_rvc ? XLEN_BITS'(2) : XLEN_BITS'(4))))) &&
                 (rf_bwd === (refetch_address < rf_pc))));
`endif

  logic unused_hi;
  assign unused_hi = ^{rf_rec_base[FTB_VA_BITS-1:32], t0_pop_base[FTB_VA_BITS-1:32],
                       s0_base[XLEN_BITS-1:33], s0_base[0],
                       r0_base[XLEN_BITS-1:33], r0_base[0],
                       r1_base[XLEN_BITS-1:33], r1_base[0],
                       s3_base[XLEN_BITS-1:33], s3_base[0]};

endmodule
`default_nettype wire
