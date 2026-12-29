// Ref: front-end/BPU/BpuSc.h  ScHistHelpers & BPU_pipe.h  spec/arch cghr, bw_hist, imli (sc7: BlkLHT0 deleted)
`default_nettype none

// Compact SC scalar history state (30b spec + 30b arch = 60 FF total; sc7 deleted 64x10b BlkLHT0):
//   - cghr (12b), bw_hist (10b), imli (8b); architectural updated on commit, checkpointed in ck_t.
module bpu_sc_hist import ttg_cfg_pkg::*; import bpu_pkg::*; import bpu_stage_pkg::*; (
  input  logic                    clk,
  input  logic                    rst_n,
  // Refetch & restore controls
  input  logic                    refetch,
  input  logic                    pd_restore,
  input  logic                    rep_ok,
  input  sc_scalar_ck_t           pd_sc_ck,
  input  sc_scalar_ck_t           rf_sc_ck,
  input  logic [2:0]              rf_type,
  input  logic [XLEN_BITS-1:0]    rf_pc,
  input  logic                    rf_is_rvc,
  input  logic [XLEN_BITS-1:0]    refetch_address,
  // S0 / S2 / S3 override & issue controls
  input  logic                    ovr,
  input  logic                    sc_ovr,
  input  logic                    issue,
  input  logic                    rf_s0_go,
  input  sc_blk_hist_t            s0_blk_hist,
  input  logic                    s0_imli_bwd_nt,
  input  logic                    s0_imli_bwd_tk,
  input  sc_blk_hist_t            rf_s0_blk_hist_ck,
  input  sc_blk_hist_t            rf_s0_blk_hist_ar,
  // Stage checkpoints for S2/S3 override restore
  input  sc_scalar_ck_t           r1_sc_ck,
  input  sc_blk_hist_t            s2_blk_hist,
  input  logic                    s2_imli_bwd_nt,
  input  logic                    s2_imli_bwd_tk,
  input  sc_scalar_ck_t           s3_sc_ck,
  input  sc_blk_hist_t            s3_blk_hist,
  // Architectural commit updates (1-branch/cycle scalars on train_pkt)
  input  logic                    train_valid,
  input  logic [XLEN_BITS-1:0]    train_pc,
  input  logic [2:0]              train_br_type,
  input  logic                    train_actual_dir,
  input  logic [XLEN_BITS-1:0]    train_target,
  // Registered S0 view (pure FF!) + post-restore view for EXP-118 win64_wbp (rf_s0_go)
  output sc_scalar_ck_t           spec_sc_ck,
  output sc_scalar_ck_t           rf_post_sc_ck
);

  sc_scalar_ck_t spec_sc_q, spec_sc_d;
  sc_scalar_ck_t arch_sc_q, arch_sc_d;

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
      if (!tk)                   nxt.imli = 8'd0;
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

  // ---- Architectural updates (1-branch/cycle scalars on train_pkt) ----
  always_comb begin
    arch_sc_d = (train_valid && (train_br_type == BR_DIRECT))
                ? push_scalar_one(arch_sc_q, train_actual_dir, lt_u64(train_target, train_pc))
                : arch_sc_q;
  end

  // ---- Speculative updates (refetch / ovr / issue / hold) ----
  logic          rf_is_cond, rf_tk, rf_bwd;
  sc_scalar_ck_t rf_sc_rep, rf_sc_post, rf_sc_s0_pd, rf_sc_s0_ck, rf_sc_s0_ar, rf_sc_s0_next;
  sc_scalar_ck_t s2_sc_next, s3_sc_next, s0_sc_next;

  always_comb begin
    logic [3:0]           ck_act;
    logic                 ck_bwd_nt, ck_bwd_tk, rf_bwt;
    logic [SC_IMLI_W-1:0] rf_p1, rf_p2, ck_imli_keep, ck_imli_clr, ck_imli_inc;
    logic [SC_CGHR_W-1:0] ck_cghr_keep, ck_cghr_tk0, ck_cghr_tk1;
    logic [SC_BW_W-1:0]   ck_bw_keep, ck_bw_bwt0, ck_bw_bwt1;
    logic                 use_s0, use_s2_ovr;
    sc_scalar_ck_t        non_s0_sc, early_sc;

    rf_is_cond = (rf_type == BR_DIRECT);
    rf_tk      = neq_add_2_4(rf_pc, refetch_address, rf_is_rvc);
    rf_bwd     = lt_u64(refetch_address, rf_pc);
    rf_bwt     = rf_tk && rf_bwd;

    // Parallel refetch scalar/imli precomputation: rf_tk/rf_bwd hit ONLY final 2:1/3:1 mux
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

    // Parallel S0 / S2 / S3 scalar pushes
    s0_sc_next = push_scalar_blk_fast(spec_sc_q, s0_blk_hist, s0_imli_bwd_nt, s0_imli_bwd_tk);
    s2_sc_next = push_scalar_blk_fast(r1_sc_ck,  s2_blk_hist, s2_imli_bwd_nt, s2_imli_bwd_tk);
    s3_sc_next = push_scalar_blk(s3_sc_ck, s3_blk_hist);

    use_s0     = !refetch && !ovr && issue;
    use_s2_ovr = !refetch &&  ovr && !sc_ovr;

    // Final flat selection for scalars: mutually exclusive use_s0 placed at outer 2:1 mux
    if (refetch)  early_sc = rf_s0_go ? rf_sc_s0_next : rf_sc_post;
    else if (ovr) early_sc = s3_sc_next;
    else          early_sc = spec_sc_q;
    non_s0_sc = use_s2_ovr ? s2_sc_next : early_sc;
    spec_sc_d = use_s0     ? s0_sc_next : non_s0_sc;
  end

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      spec_sc_q <= '0;
      arch_sc_q <= '0;
    end else begin
      spec_sc_q <= spec_sc_d;
      arch_sc_q <= arch_sc_d;
    end
  end

  assign spec_sc_ck    = spec_sc_q;
  assign rf_post_sc_ck = rf_sc_post;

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

endmodule
`default_nettype wire
