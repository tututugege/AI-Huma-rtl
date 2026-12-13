// Ref: back-end/Dispatch.cpp  Dispatch::comb_wake
`default_nettype none

// Source-operand busy bits of the dispatch group (OPT-D3b INT/FP domain split):
//   - Reads INT (256:1) and FP (96:1) busy tables separately (src3 reads FP 96:1 only).
//   - Intra-group RAW uses pre-decoded inst[].dec.dest_written (src3 compares FP writers only, 7-bit).
module dispatch_src_busy
  import ttg_cfg_pkg::*;
  import dis_pkg::*;
(
  input  logic [PRF_NUM-1:0]   busy_int,
  input  logic [FPRF_NUM-1:0]  busy_fp,
  /* verilator lint_off UNUSEDSIGNAL */  // only src/dest preg, en, fp, dec.dest_written are read
  input  dis_inst_t            inst      [NUM_SLOTS],
  /* verilator lint_on UNUSEDSIGNAL */
  input  logic [NUM_SLOTS-1:0] inst_valid,
  output logic [NUM_SLOTS-1:0] busy1,
  output logic [NUM_SLOTS-1:0] busy2,
  output logic [NUM_SLOTS-1:0] busy3
);

  // Zero-pad FP table to 128 bits so 7-bit indexing is 100% OOB/4-state safe with zero extra hardware
  localparam int FP_PAD_N = 1 << FP_IDX_W;
  logic [FP_PAD_N-1:0]  busy_fp_pad;
  logic [NUM_SLOTS-1:0] dest_written;
  logic [NUM_SLOTS-1:0] dest_written_fp;

  assign busy_fp_pad = {{(FP_PAD_N-FPRF_NUM){1'b0}}, busy_fp};

  always_comb begin
    for (int i = 0; i < NUM_SLOTS; i++) begin
      dest_written[i]    = inst_valid[i] && inst[i].dec.dest_written;
      dest_written_fp[i] = dest_written[i] && inst[i].dest_fp;
    end
  end

  for (genvar i = 0; i < NUM_SLOTS; i++) begin : g_lane
    logic older_writes_src1;
    logic older_writes_src2;
    logic older_writes_src3;
    logic tbl_b1, tbl_b2, tbl_b3;
    // Ref: Dispatch::comb_wake inner loop over j < i
    always_comb begin
      older_writes_src1 = 1'b0;
      older_writes_src2 = 1'b0;
      older_writes_src3 = 1'b0;
      for (int j = 0; j < i; j++) begin
        older_writes_src1 = older_writes_src1 || (dest_written[j] && (inst[i].src1_preg == inst[j].dest_preg));
        older_writes_src2 = older_writes_src2 || (dest_written[j] && (inst[i].src2_preg == inst[j].dest_preg));
        older_writes_src3 = older_writes_src3 ||
                            (dest_written_fp[j] &&
                             (inst[i].src3_preg[FP_IDX_W-1:0] == inst[j].dest_preg[FP_IDX_W-1:0]));
      end
      tbl_b1   = inst[i].src1_preg[INT_IDX_W] ? busy_fp_pad[inst[i].src1_preg[FP_IDX_W-1:0]]
                                              : busy_int[inst[i].src1_preg[INT_IDX_W-1:0]];
      tbl_b2   = inst[i].src2_preg[INT_IDX_W] ? busy_fp_pad[inst[i].src2_preg[FP_IDX_W-1:0]]
                                              : busy_int[inst[i].src2_preg[INT_IDX_W-1:0]];
      tbl_b3   = busy_fp_pad[inst[i].src3_preg[FP_IDX_W-1:0]];
      busy1[i] = inst[i].src1_en && (tbl_b1 || older_writes_src1);
      busy2[i] = inst[i].src2_en && (tbl_b2 || older_writes_src2);
      busy3[i] = inst[i].src3_en && (tbl_b3 || older_writes_src3);
    end
  end

endmodule

`default_nettype wire
