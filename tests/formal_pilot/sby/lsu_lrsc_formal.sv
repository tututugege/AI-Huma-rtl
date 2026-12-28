// Direct RTL Formal Proof Harness for ACTUAL production rtl/backend/lsu/lp_rsv.sv + lsu_lrsc.sv
// Proves unboundedly (k-induction):
//   Task `prove`:
//     1. Exception / interrupt (`rb_exception`) unconditionally clears `rsv_valid_q` next cycle (V-4 / D23).
//     2. Page fault (`pf_any`) unconditionally clears `rsv_valid_q` next cycle.
//     3. Any ROB flush (`rb_flush`) clears a speculative LR reservation (`spec_i`).
//     4. Branch mispredict (`mispred`) clears a speculative LR younger than `dec_rob_idx/flag`.
//     5. Committed LR survives non-exception flush (`mret` checkpoint restore compatibility).
//     6. SC (`sc_clr`, without concurrent WBP LR2) clears `rsv_valid_q`.
//   Task `check_store_inval_gap` (expected FAIL -> REAL DISCOVERY counterexample!):
//     Checks whether an intervening committed store to `rsv_addr_q` clears `rsv_valid_q`
//     (matching function-model/exec.cpp:4340). Demonstrates that unmodified lp_rsv.sv lacks
//     store-invalidation logic!
`default_nettype none

module lsu_lrsc_formal
  import ttg_cfg_pkg::*;
  import lp_pkg::*;
  import ttg_util_pkg::ttg_rob_younger;
(
  input  logic            clk,
  input  logic            rst_n,
  input  logic [NCM-1:0]  cm_valid,
  input  logic [ROBW-1:0] cm_rob_idx [NCM],
  input  logic [NCM-1:0]  cm_rob_flag,
  input  logic            lr1_v,
  input  logic [PA_BITS-1:0] lr1_addr,
  input  logic [ROBW-1:0] lr1_rob_idx,
  input  logic            lr1_rob_flag,
  input  logic            sc_clr,
  input  logic            lr2_v,
  input  logic [PA_BITS-1:0] lr2_addr,
  input  logic [ROBW-1:0] lr2_rob_idx,
  input  logic            lr2_rob_flag,
  input  logic            pf_ld_any,
  input  logic            pf_st_any,
  input  logic            rb_flush,
  input  logic            rb_exception,
  input  logic            mispred,
  input  logic [ROBW-1:0] dec_rob_idx,
  input  logic            dec_rob_flag,
  // Auxiliary witness input for real store-invalidation gap check
  input  logic            st_cmt_v,
  input  logic [PA_BITS-1:0] st_cmt_addr
);

  logic               rsv_valid_q;
  logic [PA_BITS-1:0] rsv_addr_q;

  lp_rsv u_dut (
    .clk          (clk),
    .rst_n        (rst_n),
    .cm_valid     (cm_valid),
    .cm_rob_idx   (cm_rob_idx),
    .cm_rob_flag  (cm_rob_flag),
    .lr1_v        (lr1_v),
    .lr1_addr     (lr1_addr),
    .lr1_rob_idx  (lr1_rob_idx),
    .lr1_rob_flag (lr1_rob_flag),
    .sc_clr       (sc_clr),
    .lr2_v        (lr2_v),
    .lr2_addr     (lr2_addr),
    .lr2_rob_idx  (lr2_rob_idx),
    .lr2_rob_flag (lr2_rob_flag),
    .pf_ld_any    (pf_ld_any),
    .pf_st_any    (pf_st_any),
    .rb_flush     (rb_flush),
    .rb_exception (rb_exception),
    .mispred      (mispred),
    .dec_rob_idx  (dec_rob_idx),
    .dec_rob_flag (dec_rob_flag),
    .rsv_valid_q  (rsv_valid_q),
    .rsv_addr_q   (rsv_addr_q)
  );

`ifdef FORMAL
  logic f_past_valid = 1'b0;
  always_ff @(posedge clk) f_past_valid <= 1'b1;

  // Enforce clean reset on cycle 0
  always_comb begin
    if (!f_past_valid) assume (!rst_n);
  end

  // Track architectural shadow signals across 1 cycle for clean k-induction assertions
  logic            p_rst_n, p_exc, p_pf_ld, p_pf_st, p_flush, p_mispred, p_sc_clr, p_lr1, p_lr2;
  logic            p_spec_i, p_younger, p_rsv_v, p_rsv_spec, p_st_hit;

  logic            cur_cm_hit, cur_spec_i, cur_younger;
  logic [ROBW-1:0] cur_ridx_i;
  logic            cur_rflg_i;

  always_comb begin
    cur_cm_hit = 1'b0;
    for (int i = 0; i < NCM; i++) begin
      if (cm_valid[i] && cm_rob_idx[i] == u_dut.rsv_rob_idx_q && cm_rob_flag[i] == u_dut.rsv_rob_flag_q)
        cur_cm_hit = 1'b1;
    end
    cur_spec_i = pf_ld_any ? 1'b0 : (u_dut.rsv_spec_q && !cur_cm_hit);
    cur_ridx_i = u_dut.rsv_rob_idx_q;
    cur_rflg_i = u_dut.rsv_rob_flag_q;
    if (lr1_v) begin
      cur_spec_i = 1'b1;
      cur_ridx_i = lr1_rob_idx;
      cur_rflg_i = lr1_rob_flag;
    end
    if (sc_clr) cur_spec_i = 1'b0;
    if (lr2_v) begin
      cur_spec_i = 1'b1;
      cur_ridx_i = lr2_rob_idx;
      cur_rflg_i = lr2_rob_flag;
    end
    cur_younger = ttg_rob_younger(cur_ridx_i, cur_rflg_i, dec_rob_idx, dec_rob_flag);
  end

  always_ff @(posedge clk) begin
    p_rst_n    <= rst_n;
    p_exc      <= rb_exception;
    p_pf_ld    <= pf_ld_any;
    p_pf_st    <= pf_st_any;
    p_flush    <= rb_flush;
    p_mispred  <= mispred;
    p_sc_clr   <= sc_clr;
    p_lr1      <= lr1_v;
    p_lr2      <= lr2_v;
    p_spec_i   <= cur_spec_i;
    p_younger  <= cur_younger;
    p_rsv_v    <= rsv_valid_q;
    p_rsv_spec <= u_dut.rsv_spec_q;
    p_st_hit   <= st_cmt_v && rsv_valid_q && (st_cmt_addr == rsv_addr_q) && !lr1_v && !lr2_v;
  end

  always_ff @(posedge clk) begin
    if (f_past_valid && p_rst_n) begin
      // Inductive hygiene
      a_lrsc_hygiene:      assert (rsv_valid_q || !u_dut.rsv_spec_q);
      // V-4 / D23: Exception or interrupt unconditionally clears reservation!
      a_lrsc_exc_clear:    assert (!p_exc || !rsv_valid_q);
      // Store page fault / misaligned unconditionally clears reservation; load PF clears unless LR arms after it!
      a_lrsc_pf_st_clear:  assert (!p_pf_st || !rsv_valid_q);
      a_lrsc_pf_ld_clear:  assert (!(p_pf_ld && !p_lr1 && !p_lr2) || !rsv_valid_q);
      // Flush squashing speculative LR clears reservation!
      a_lrsc_flush_spec:   assert (!(p_flush && p_spec_i) || !rsv_valid_q);
      // Mispredict squashing younger speculative LR clears reservation!
      a_lrsc_mispred_spec: assert (!(p_mispred && p_spec_i && p_younger) || !rsv_valid_q);
      // SC clears reservation (unless concurrent WBP LR2 re-arms)
      a_lrsc_sc_clear:     assert (!(p_sc_clr && !p_lr2) || !rsv_valid_q);
      // Committed LR survives non-exception flush (mret checkpoint restore compatibility)
      a_lrsc_mret_survive: assert (!(p_rsv_v && !p_rsv_spec && p_flush && !p_exc && !p_pf_ld && !p_pf_st &&
                                     !p_sc_clr && !p_lr1 && !p_lr2)
                                   || (rsv_valid_q && !u_dut.rsv_spec_q));
`ifdef CHECK_STORE_INVAL_GAP
      // Spec / Function-Model requirement: intervening committed store to rsv_addr invalidates reservation!
      // On unmodified lp_rsv.sv this intentionally FAILS with a minimal counterexample (real FM vs RTL/TM gap!).
      a_lrsc_store_inval:  assert (!p_st_hit || !rsv_valid_q);
`endif
    end
  end
`endif

endmodule
`default_nettype wire
