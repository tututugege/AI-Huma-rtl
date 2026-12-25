// Formal CEC miter for Wave 8 W8-D rtl/backend/dispatch/dispatch_busy_table.sv
// Proves 100% unconstrained bit-exact equivalence of busy_int_d[255:0] and busy_fp_d[95:0]
// (with d12 pre-factoring and arrival-grouped 4-ary OR trees) against golden behavioral spec.
`default_nettype none

module cec_w8d_busy_table
  import ttg_cfg_pkg::*;
  import dis_pkg::*;
(
  input  logic                               clk,
  input  logic                               rst_n,
  input  logic [PRF_NUM-1:0]                 cancel_int,
  input  logic [FPRF_NUM-1:0]                cancel_fp,
  input  logic [NUM_WAKE-1:0]                wk_int_valid,
  input  logic [NUM_WAKE*INT_IDX_W-1:0]      wk_int_preg_flat,
  input  logic [NUM_WAKE_FP-1:0]             wk_fp_valid,
  input  logic [NUM_WAKE_FP*FP_IDX_W-1:0]    wk_fp_preg_flat,
  input  logic [NUM_SLOTS-1:0]               set_int_valid,
  input  logic [NUM_SLOTS*INT_IDX_W-1:0]     set_int_preg_flat,
  input  logic [NUM_SLOTS-1:0]               set_fp_valid,
  input  logic [NUM_SLOTS*FP_IDX_W-1:0]      set_fp_preg_flat,
  output logic                               trigger
);
  (* keep *) logic assume_ok;

  logic [INT_IDX_W-1:0] wk_int_preg  [NUM_WAKE];
  logic [FP_IDX_W-1:0]  wk_fp_preg   [NUM_WAKE_FP];
  logic [INT_IDX_W-1:0] set_int_preg [NUM_SLOTS];
  logic [FP_IDX_W-1:0]  set_fp_preg  [NUM_SLOTS];

  for (genvar w = 0; w < NUM_WAKE; w++) begin : g_wki
    assign wk_int_preg[w] = wk_int_preg_flat[w*INT_IDX_W +: INT_IDX_W];
  end
  for (genvar w = 0; w < NUM_WAKE_FP; w++) begin : g_wkf
    assign wk_fp_preg[w] = wk_fp_preg_flat[w*FP_IDX_W +: FP_IDX_W];
  end
  for (genvar i = 0; i < NUM_SLOTS; i++) begin : g_st
    assign set_int_preg[i] = set_int_preg_flat[i*INT_IDX_W +: INT_IDX_W];
    assign set_fp_preg[i]  = set_fp_preg_flat[i*FP_IDX_W +: FP_IDX_W];
  end

  logic [PRF_NUM-1:0]  busy_int_q;
  logic [FPRF_NUM-1:0] busy_fp_q;

  dispatch_busy_table u_dut (
    .clk, .rst_n,
    .cancel_int, .cancel_fp,
    .wk_int_valid, .wk_int_preg,
    .wk_fp_valid, .wk_fp_preg,
    .set_int_valid, .set_int_preg,
    .set_fp_valid, .set_fp_preg,
    .busy_int_q, .busy_fp_q
  );

  // Golden behavioral specification (exact mirror of Dispatch::seq)
  logic [PRF_NUM-1:0]  ref_int_d;
  logic [FPRF_NUM-1:0] ref_fp_d;

  always_comb begin
    ref_int_d = busy_int_q | cancel_int;
    for (int w = 0; w < NUM_WAKE; w++) begin
      if (wk_int_valid[w]) ref_int_d[wk_int_preg[w]] = 1'b0;
    end
    for (int i = 0; i < NUM_SLOTS; i++) begin
      if (set_int_valid[i]) ref_int_d[set_int_preg[i]] = 1'b1;
    end

    ref_fp_d = busy_fp_q | cancel_fp;
    for (int w = 0; w < NUM_WAKE_FP; w++) begin
      if (wk_fp_valid[w] && (wk_fp_preg[w] < FP_IDX_W'(FPRF_NUM)))
        ref_fp_d[wk_fp_preg[w]] = 1'b0;
    end
    for (int i = 0; i < NUM_SLOTS; i++) begin
      if (set_fp_valid[i] && (set_fp_preg[i] < FP_IDX_W'(FPRF_NUM)))
        ref_fp_d[set_fp_preg[i]] = 1'b1;
    end
  end

  assign assume_ok = 1'b1;
  assign trigger   = (u_dut.busy_int_d != ref_int_d) || (u_dut.busy_fp_d != ref_fp_d);
endmodule

`default_nettype wire
