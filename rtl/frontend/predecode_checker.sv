// Ref: front-end/predecode_checker.cpp  predecode_check (log-depth parallel single-block check)
`default_nettype none

module predecode_checker import ttg_cfg_pkg::*; import front_pkg::*; (
  input  logic [FETCH_WIDTH-1:0] predict_dir,
  input  logic [XLEN_BITS-1:0]   predict_next_fetch_address,
  input  logic [1:0]             predecode_type           [FETCH_WIDTH],
  input  logic [XLEN_BITS-1:0]   predecode_target_address [FETCH_WIDTH],
  input  logic [XLEN_BITS-1:0]   seq_next_pc,
  output logic [FETCH_WIDTH-1:0] predict_dir_corrected,
  output logic [XLEN_BITS-1:0]   predict_next_fetch_address_corrected,
  output logic                   predecode_flush_enable
);

  logic [FETCH_WIDTH-1:0] taken, lane_uses_target;
  logic [FETCH_WIDTH-1:0] first_taken_onehot;
  logic                   any_taken, first_taken_uses_target;
  logic [XLEN_BITS-1:0]   first_taken_target;

  always_comb begin
    for (int i = 0; i < FETCH_WIDTH; i++) begin
      case (predecode_type[i])
        PREDECODE_BRANCH: taken[i] = predict_dir[i];
        PREDECODE_JALR:               taken[i] = 1'b1;
        PREDECODE_JAL:                taken[i] = 1'b1;
        default:                      taken[i] = 1'b0;
      endcase
      predict_dir_corrected[i] = taken[i];
      lane_uses_target[i]      = (predecode_type[i] == PREDECODE_BRANCH) ||
                                 (predecode_type[i] == PREDECODE_JAL);
    end
  end

  ttg_first_set #(.N(FETCH_WIDTH)) u_first_taken (.req(taken), .onehot(first_taken_onehot), .any(any_taken));
  ttg_onehot_mux #(.N(FETCH_WIDTH), .W(XLEN_BITS)) u_first_taken_target (
    .sel(first_taken_onehot), .data(predecode_target_address), .out(first_taken_target)
  );
  assign first_taken_uses_target = |(first_taken_onehot & lane_uses_target);

  // Wave 7 W7-D: compare seq_next_pc and per-lane targets against predict_next_fetch_address in parallel with
  // u_first_taken / u_first_taken_target (split lo21/hi43 so DC CSEs shared upper-43b base_hi+/-1 compares),
  // eliminating the serial 64b 16:1 mux -> 64b comparator chain on predecode_flush_enable.
  logic                   seq_neq;
  logic [FETCH_WIDTH-1:0] lane_lo_neq, lane_hi_neq, lane_tgt_neq;

  assign seq_neq = (predict_next_fetch_address[20:0] != seq_next_pc[20:0]) ||
                   (predict_next_fetch_address[XLEN_BITS-1:21] != seq_next_pc[XLEN_BITS-1:21]);

  always_comb begin
    for (int i = 0; i < FETCH_WIDTH; i++) begin
      lane_lo_neq[i]  = (predict_next_fetch_address[20:0] != predecode_target_address[i][20:0]);
      lane_hi_neq[i]  = (predict_next_fetch_address[XLEN_BITS-1:21] != predecode_target_address[i][XLEN_BITS-1:21]);
      lane_tgt_neq[i] = lane_lo_neq[i] || lane_hi_neq[i];
    end
    if (!any_taken)                   predict_next_fetch_address_corrected = seq_next_pc;
    else if (first_taken_uses_target) predict_next_fetch_address_corrected = first_taken_target;
    else                              predict_next_fetch_address_corrected = predict_next_fetch_address;
    predecode_flush_enable = (!any_taken && seq_neq) ||
                             (|(first_taken_onehot & lane_uses_target & lane_tgt_neq));
  end

endmodule

`default_nettype wire
