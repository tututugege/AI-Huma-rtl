// Formal CEC miter for Wave 7 W7-D rtl/frontend/predecode_checker.sv vs frozen tests/w7d_headfix_eq/ref/predecode_checker_ref.sv
// Proves UNCONDITIONAL 100% exhaustive equivalence of parallel split lo21/hi43 flush comparators.
`default_nettype none

module cec_predecode_checker
  import ttg_cfg_pkg::*;
  import front_pkg::*;
(
  input  logic [FETCH_WIDTH-1:0]      predict_dir,
  input  logic [XLEN_BITS-1:0]        predict_next_fetch_address,
  input  logic [FETCH_WIDTH*2-1:0]    predecode_type_flat,
  input  logic [FETCH_WIDTH*XLEN_BITS-1:0] predecode_target_flat,
  input  logic [XLEN_BITS-1:0]        seq_next_pc,
  output logic                        trigger
);
  (* keep *) logic assume_ok;
  logic [1:0]           ptype [FETCH_WIDTH];
  logic [XLEN_BITS-1:0] ptgt  [FETCH_WIDTH];

  for (genvar i = 0; i < FETCH_WIDTH; i++) begin : g_unp
    assign ptype[i] = predecode_type_flat[i*2 +: 2];
    assign ptgt[i]  = predecode_target_flat[i*XLEN_BITS +: XLEN_BITS];
  end

  logic [FETCH_WIDTH-1:0] d_dir, r_dir;
  logic [XLEN_BITS-1:0]   d_next, r_next;
  logic                   d_flush, r_flush;

  predecode_checker u_dut (
    .predict_dir                          (predict_dir),
    .predict_next_fetch_address           (predict_next_fetch_address),
    .predecode_type                       (ptype),
    .predecode_target_address             (ptgt),
    .seq_next_pc                          (seq_next_pc),
    .predict_dir_corrected                (d_dir),
    .predict_next_fetch_address_corrected (d_next),
    .predecode_flush_enable               (d_flush)
  );

  predecode_checker_ref u_ref (
    .predict_dir                          (predict_dir),
    .predict_next_fetch_address           (predict_next_fetch_address),
    .predecode_type                       (ptype),
    .predecode_target_address             (ptgt),
    .seq_next_pc                          (seq_next_pc),
    .predict_dir_corrected                (r_dir),
    .predict_next_fetch_address_corrected (r_next),
    .predecode_flush_enable               (r_flush)
  );

  assign assume_ok = 1'b1;
  assign trigger   = (d_dir != r_dir) || (d_next != r_next) || (d_flush != r_flush);
endmodule

`default_nettype wire
