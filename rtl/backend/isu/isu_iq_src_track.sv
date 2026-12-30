// Ref: back-end/include/IssueQueue.h  IssueQueue (per-source wait, wake, cancel, EXU bypass, WB bypass)
`default_nettype none

// Shared per-source operand tracker instantiated once per active source (src1/src2/src3) inside isu_iq_store.
//   - Exploits Wave 11 v4a_2p2_lsu2 INT PRF half-binding: pure-FF src_preg[1] shrinks fast_eq8 -> 7-bit fast_eq7_g
//     and folds the 6-way fast-wake OR into 3 half-exclusive AOI22 pairs -> single NAND4 at wait_q D-pin.
//   - Cleanly splits fast_byp_q[5:0] (ALU fast-wake only, zero enq mux) and mul_byp_q[1:0] (MUL lanes 0/2 only),
//     eliminating enq_byp1/2 muxes, dead slow_exu[1,3] comparators, and ~mul_byp_q subtraction on the cancel path.
//   - Scopes (* dont_touch *) strictly to INT-reading wait_d (never applied to FP-only sources in IQ_FP).
module isu_iq_src_track
  import ttg_cfg_pkg::*;
  import isu_pkg::*;
#(
  parameter int DW         = IQ_DISPATCH_WIDTH,
  parameter int DOM        = 0,              // 0 = INT, 1 = FP, 2 = BOTH (STD src2)
  parameter bit HAS_CANCEL = 1'b1,
  parameter bit HAS_WBBYP  = 1'b1,           // 1 for INT-reading sources in non-FP IQs
  parameter int FP_TAGS    = FPRF_NUM,
  parameter int INT_W      = $clog2(PRF_NUM),
  parameter int CANCEL_N   = LSU_LDU_COUNT
) (
  input  logic                         clk,
  input  logic                         rst_n,
  input  logic                         write,
  input  logic [DW-1:0]                free_hit,
  input  logic                         src_en,
  input  logic [PRF_IDX_WIDTH-1:0]     src_preg,
  /* verilator lint_off UNUSEDSIGNAL */   // waiver: domain/wbbyp/SVA-only inputs unused in FP-only or synth builds
  input  logic [DW-1:0]                enq_wait_eff,
  input  logic [DW-1:0]                enq_wbbyp,
  input  logic [1:0]                   enq_mul [DW],
  input  logic                         prev_enq_fast,
  input  logic [PRF_NUM-1:0]           woken_slow_int,
  input  logic [FP_TAGS-1:0]           woken_slow_fp,
  input  logic [LSU_LDU_COUNT-1:0]     lsu_l1_int_v,
  input  logic [LSU_LDU_COUNT-1:0]     lsu_l1_fp_v,
  input  logic [LSU_LDU_COUNT-1:0]     lsu_l2_int_v,
  input  logic [LSU_LDU_COUNT-1:0]     lsu_l2_fp_v,
  input  logic [LSU_LOAD_WB_WIDTH-1:0] prf_aw_int_v,
  input  logic [LSU_LOAD_WB_WIDTH-1:0] prf_aw_fp_v,
  input  logic [1:0]                   wbp_int_v,
  input  logic [1:0]                   wbp_fp_v,
  input  logic [LSU_LDU_COUNT-1:0]     l1_eq,
  input  logic [LSU_LDU_COUNT-1:0]     l2_eq,
  input  logic [LSU_LOAD_WB_WIDTH-1:0] paw_eq,
  input  logic [1:0]                   wbp_eq,
  input  logic [1:0]                   wb_slow_valid,
  input  logic [INT_W-1:0]             wb_slow_preg [2],
  input  logic [MUL_UNITS-1:0]         mul_exu_valid,
  input  logic [INT_W-1:0]             mul_exu_preg [MUL_UNITS],
  input  logic [FAST_UNITS-1:0]        fast_valid,
  input  logic [INT_W-1:0]             fast_preg [FAST_UNITS],
  input  logic [LSU_LDU_COUNT-1:0]     spec_t1_v,
  input  logic [LSU_LDU_COUNT-1:0]     spec_t2_v,
  input  logic [LSU_LDU_COUNT-1:0]     wb_l2_m,
  input  logic [LSU_LDU_COUNT-1:0]     cn_port_mask,
  input  logic [ALU_NUM-1:0]           fast_cancel_raw,
  // SVA oracle inputs (unused under SYNTHESIS)
  input  logic                         sva_check_en,
  input  logic [CANCEL_N-1:0]          cancel_valid,
  input  logic [PRF_IDX_WIDTH-1:0]     cancel_preg [CANCEL_N],
  input  logic [ALU_NUM-1:0]           fast_cancel_valid_chk,
  input  logic [PRF_IDX_WIDTH-1:0]     fast_cancel_preg_chk [ALU_NUM],
  /* verilator lint_on UNUSEDSIGNAL */
  output logic                         wait_raw,
  output logic                         wait_c,
  output logic                         src_cn,
  output logic [ALU_NUM-1:0]           slot_byp,
  output logic [ALU_NUM-1:0]           slot_fast_only,
  output logic                         slot_wbbyp
);

  localparam int FP_W = (FP_TAGS > 1) ? $clog2(FP_TAGS) : 1;

`ifndef SYNTHESIS
  if (INT_W != 8 || FAST_UNITS != 6 || MUL_UNITS != 2) begin : g_cfg_err
    $error("isu_iq_src_track: half-binding fast_eq7 requires INT_W==8, FAST_UNITS==6, MUL_UNITS==2");
  end
`endif

  // Two-stage 16x16 factored lookup for PRF_NUM==256 to flatten late woken_slow_int -> wait_q mux tree
  function automatic logic lookup_int_map(input logic [PRF_NUM-1:0] m, input logic [PRF_IDX_WIDTH-1:0] preg);
    if (PRF_NUM == 256) begin
      logic [15:0] hi_oh, lo_oh, grp_hit;
      for (int h = 0; h < 16; h++) hi_oh[h] = (preg[7:4] == 4'(h));
      for (int l = 0; l < 16; l++) lo_oh[l] = (preg[3:0] == 4'(l));
      for (int h = 0; h < 16; h++) grp_hit[h] = hi_oh[h] && (|(m[h*16 +: 16] & lo_oh));
      return (preg < PRF_IDX_WIDTH'(PRF_NUM)) && (|grp_hit);
    end else begin
      return (preg < PRF_IDX_WIDTH'(PRF_NUM)) ? m[preg[INT_W-1:0]] : 1'b0;
    end
  endfunction

  function automatic logic lookup_fp_map(input logic [FP_TAGS-1:0] m, input logic [PRF_IDX_WIDTH-1:0] preg);
    logic [PRF_IDX_WIDTH-1:0] idx;
    idx = preg - PRF_IDX_WIDTH'(FP_TAG_BASE);
    return (preg >= PRF_IDX_WIDTH'(FP_TAG_BASE)) && (idx < PRF_IDX_WIDTH'(FP_TAGS)) ? m[idx[FP_W-1:0]] : 1'b0;
  endfunction

  // 3-gate 7-bit fast-wake tag equality with 0-level pure-FF half_ok folded into NAND4 -> NOR2
  function automatic logic fast_eq7_g(
    input logic [6:0] a7,
    input logic [6:0] b7,
    input logic       half_ok
  );
    logic [6:0] eq7;
    logic       m0_n, m1_n;
    eq7  = ~(a7 ^ b7);
    m0_n = ~(eq7[0] & eq7[1] & eq7[2] & eq7[3]);
    m1_n = ~(eq7[4] & eq7[5] & eq7[6] & half_ok);
    return ~(m0_n | m1_n);
  endfunction

  logic wait_q, wait_d;
  logic s_cancel, s_slow, s_lsu_wake, s_enq_w;

  if (DOM == 1) begin : g_fp
    // FP-only source: NO fast wakeup, NO (* dont_touch *), NO EXU/WB bypass FFs
    assign s_cancel       = HAS_CANCEL ? (|(spec_t2_v & cn_port_mask)) : 1'b0;
    assign s_slow         = lookup_fp_map(woken_slow_fp, src_preg);
    assign s_lsu_wake     = (|(lsu_l1_fp_v & l1_eq)) || (|(lsu_l2_fp_v & l2_eq)) ||
                            (|(prf_aw_fp_v & paw_eq)) || (|(wbp_fp_v & wbp_eq));
    assign slot_byp       = '0;
    assign slot_fast_only = '0;
    assign wait_raw       = wait_q;
    assign src_cn         = s_cancel;
    assign wait_c         = HAS_CANCEL ? (wait_q || (src_en && s_cancel)) : wait_q;
    assign s_enq_w        = write && (|(free_hit & enq_wait_eff));
    assign wait_d         = s_enq_w || (!write && wait_c && !(s_slow | s_lsu_wake));
    assign slot_wbbyp     = 1'b0;
  end else begin : g_int_or_both
    logic                 s_is_int, s_half, half0_ok, half1_ok;
    logic [ALU_NUM-1:0]   eq7_g, s_fast_match, fast_byp_q, fast_byp_d;
    logic [MUL_UNITS-1:0] s_mul_match, enq_mul_sel, mul_byp_q, mul_byp_d;
    logic                 s_byp_en, s_fast_cancel;
    logic [2:0]           pair_n;
    logic                 s_keep_after_fast_n;
    // Scope dont_touch strictly to INT-reading sources so late fast_valid/fast_preg stays at wait_q D-pin
    (* dont_touch = "true" *) logic s_keep_no_fast;

    if (DOM == 2) begin : g_dom2
      logic s_int_slow, s_fp_slow, s_int_lsu, s_fp_lsu;
      assign s_is_int   = src_preg < PRF_IDX_WIDTH'(PRF_NUM);
      assign s_int_slow = lookup_int_map(woken_slow_int, src_preg);
      assign s_fp_slow  = lookup_fp_map(woken_slow_fp, src_preg);
      assign s_slow     = s_is_int ? s_int_slow : s_fp_slow;
      assign s_int_lsu  = (|(lsu_l1_int_v & l1_eq)) || (|(lsu_l2_int_v & l2_eq)) ||
                          (|(prf_aw_int_v & paw_eq)) || (|(wbp_int_v & wbp_eq));
      assign s_fp_lsu   = (|(lsu_l1_fp_v  & l1_eq)) || (|(lsu_l2_fp_v  & l2_eq)) ||
                          (|(prf_aw_fp_v  & paw_eq)) || (|(wbp_fp_v  & wbp_eq));
      assign s_lsu_wake = s_is_int ? s_int_lsu : s_fp_lsu;
    end else begin : g_dom0
      assign s_is_int   = 1'b1;
      assign s_slow     = lookup_int_map(woken_slow_int, src_preg);
      assign s_lsu_wake = (|(lsu_l1_int_v & l1_eq)) || (|(lsu_l2_int_v & l2_eq)) ||
                          (|(prf_aw_int_v & paw_eq)) || (|(wbp_int_v & wbp_eq));
    end

    assign s_half   = src_preg[1];
    assign half0_ok = s_is_int & ~s_half;
    assign half1_ok = s_is_int &  s_half;

    always_comb begin
      for (int k = 0; k < FAST_UNITS; k++) begin
        eq7_g[k]        = fast_eq7_g({fast_preg[k][7:2], fast_preg[k][0]},
                                     {src_preg[7:2], src_preg[0]},
                                     fast_wake_half(k) ? half1_ok : half0_ok);
        s_fast_match[k] = fast_valid[k] & eq7_g[k];
      end
      for (int m = 0; m < MUL_UNITS; m++) begin
        s_mul_match[m] = s_is_int && mul_exu_valid[m] && (mul_exu_preg[m] == src_preg[INT_W-1:0]);
      end
    end

    ttg_onehot_mux #(.N(DW), .W(MUL_UNITS)) u_em (.sel(free_hit), .data(enq_mul), .out(enq_mul_sel));

    assign s_byp_en   = !write && s_is_int && wait_c && src_en && (src_preg != '0);
    // Split fast_byp_q[5:0] (ALU fast-wake only; zero enq mux since EnqEntry defers fast wake) and mul_byp_q[1:0]
    assign fast_byp_d = {ALU_NUM{s_byp_en}} & s_fast_match;
    assign mul_byp_d  = write ? enq_mul_sel : (s_byp_en ? s_mul_match : '0);

    always_ff @(posedge clk) begin
      if (!rst_n) begin
        fast_byp_q <= '0;
        mul_byp_q  <= '0;
      end else begin
        fast_byp_q <= fast_byp_d;
        mul_byp_q  <= mul_byp_d;
      end
    end

    // Cancel path reads pure-FF fast_byp_q directly (ZERO ~mul_byp_q subtraction gate!)
    assign slot_fast_only = fast_byp_q;
    assign slot_byp       = fast_byp_q | {{(ALU_NUM-3){1'b0}}, mul_byp_q[1], 1'b0, mul_byp_q[0]};
    assign s_fast_cancel  = |(fast_byp_q & fast_cancel_raw);
    assign s_cancel       = HAS_CANCEL ? ((|(spec_t2_v & cn_port_mask)) || s_fast_cancel) : 1'b0;

    assign wait_raw       = wait_q;
    assign src_cn         = s_cancel;
    assign wait_c         = HAS_CANCEL ? (wait_q || (src_en && s_cancel)) : wait_q;
    assign s_enq_w        = write && (|(free_hit & enq_wait_eff));
    assign s_keep_no_fast = !write && wait_c && !(s_slow | s_lsu_wake | prev_enq_fast);

    // 3 half-exclusive AOI22 pairs (0|2, 1|3, 4|5) -> single NAND4 + NAND2 at wait_q D-pin
    assign pair_n[0]           = ~((fast_valid[0] & eq7_g[0]) | (fast_valid[2] & eq7_g[2]));
    assign pair_n[1]           = ~((fast_valid[1] & eq7_g[1]) | (fast_valid[3] & eq7_g[3]));
    assign pair_n[2]           = ~((fast_valid[4] & eq7_g[4]) | (fast_valid[5] & eq7_g[5]));
    assign s_keep_after_fast_n = ~(s_keep_no_fast & pair_n[0] & pair_n[1] & pair_n[2]);
    assign wait_d              = ~((~s_enq_w) & s_keep_after_fast_n);

    if (HAS_WBBYP) begin : g_wbbyp
      logic s_int_ok, wb_s_slow, wbbyp_q, wbbyp_d;
      assign s_int_ok = src_en && (src_preg != '0) && s_is_int;
      always_comb begin
        wb_s_slow = 1'b0;
        for (int k = 0; k < 2; k++)
          wb_s_slow = wb_s_slow || (wb_slow_valid[k] && (src_preg[INT_W-1:0] == wb_slow_preg[k]));
      end
      assign wbbyp_d = write ? |(free_hit & enq_wbbyp)
                             : (s_int_ok && (((|fast_byp_q) && !s_fast_cancel) || (|mul_byp_q) ||
                                             (|spec_t1_v) || (|wb_l2_m) || wb_s_slow || prev_enq_fast));
      always_ff @(posedge clk) begin
        if (!rst_n) wbbyp_q <= 1'b0;
        else        wbbyp_q <= wbbyp_d;
      end
      assign slot_wbbyp = wbbyp_q;
    end else begin : g_no_wbbyp
      assign slot_wbbyp = 1'b0;
    end
  end

  always_ff @(posedge clk) begin
    if (!rst_n) wait_q <= 1'b0;
    else        wait_q <= wait_d;
  end

`ifndef SYNTHESIS
  logic s_lsu_cn_chk, s_fast_cam_chk;
  always_comb begin
    s_lsu_cn_chk = 1'b0;
    if (HAS_CANCEL) begin
      for (int k = 0; k < CANCEL_N; k++)
        s_lsu_cn_chk = s_lsu_cn_chk || (cancel_valid[k] && (cancel_preg[k] == src_preg));
    end
    s_fast_cam_chk = 1'b0;
    if (HAS_CANCEL && (DOM != 1)) begin
      for (int a = 0; a < ALU_NUM; a++)
        s_fast_cam_chk = s_fast_cam_chk || (fast_cancel_valid_chk[a] && (fast_cancel_preg_chk[a] == src_preg));
    end
  end
  assert property (@(posedge clk) disable iff (!rst_n)
    sva_check_en |-> (wait_c == (wait_q || (src_en && (s_lsu_cn_chk || s_fast_cam_chk)))));
`endif

endmodule

`default_nettype wire
