// Formal CEC miter for Wave 8 W8-D rtl/backend/isu/isu_wake_bus.sv
// Proves BOTH production instances (u_wake_int: N=20, BASE=0, TAGS=256 and u_wake_fp: N=45, BASE=256, TAGS=96)
// 100% unconstrained bit-exact against canonical behavioral tag matching.
`default_nettype none

module cec_w8d_wake_bus
  import ttg_cfg_pkg::*;
  import isu_pkg::*;
(
  input  logic [19:0]                   int_valid,
  input  logic [20*PRF_IDX_WIDTH-1:0]   int_preg_flat,
  input  logic [44:0]                   fp_valid,
  input  logic [45*PRF_IDX_WIDTH-1:0]   fp_preg_flat,
  output logic                          trigger
);
  (* keep *) logic assume_ok;

  localparam int NI = 20;
  localparam int NF = 45;

  logic [PRF_IDX_WIDTH-1:0] int_preg [NI];
  logic [PRF_IDX_WIDTH-1:0] fp_preg  [NF];

  for (genvar k = 0; k < NI; k++) begin : g_i
    assign int_preg[k] = int_preg_flat[k*PRF_IDX_WIDTH +: PRF_IDX_WIDTH];
  end
  for (genvar k = 0; k < NF; k++) begin : g_f
    assign fp_preg[k] = fp_preg_flat[k*PRF_IDX_WIDTH +: PRF_IDX_WIDTH];
  end

  logic [PRF_NUM-1:0]  dut_int, ref_int;
  logic [FPRF_NUM-1:0] dut_fp,  ref_fp;

  isu_wake_bus #(.N(NI), .BASE(0), .TAGS(PRF_NUM)) u_dut_int (
    .wake_valid(int_valid), .wake_preg(int_preg), .woken(dut_int)
  );
  isu_wake_bus #(.N(NF), .BASE(FP_TAG_BASE), .TAGS(FPRF_NUM)) u_dut_fp (
    .wake_valid(fp_valid), .wake_preg(fp_preg), .woken(dut_fp)
  );

  always_comb begin
    ref_int = '0;
    for (int k = 0; k < NI; k++) begin
      if (int_valid[k] && (int_preg[k] < PRF_IDX_WIDTH'(PRF_NUM)))
        ref_int[int_preg[k][$clog2(PRF_NUM)-1:0]] = 1'b1;
    end
    ref_fp = '0;
    for (int k = 0; k < NF; k++) begin
      if (fp_valid[k] &&
          (fp_preg[k] >= PRF_IDX_WIDTH'(FP_TAG_BASE)) &&
          (fp_preg[k] < PRF_IDX_WIDTH'(FP_TAG_BASE + FPRF_NUM)))
        ref_fp[fp_preg[k] - PRF_IDX_WIDTH'(FP_TAG_BASE)] = 1'b1;
    end
  end

  assign assume_ok = 1'b1;
  assign trigger   = (dut_int != ref_int) || (dut_fp != ref_fp);
endmodule

`default_nettype wire
