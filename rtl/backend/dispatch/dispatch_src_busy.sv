// Ref: back-end/Dispatch.cpp  Dispatch::comb_wake
`default_nettype none

// Source-operand busy bits of the dispatch group (OPT-D3b INT/FP domain split + H5a 2-stage 16x16 mux):
//   - Replaces unbalanced 256:1 / 160:1 variable-index muxes with balanced 2-stage 16x16 one-hot muxes:
//     lo_oh[15:0] (preg[3:0]) and domain-folded hi_oh (preg[8:4]) decode in parallel, feeding a
//     26x16 (src1/src2) or 10x16 (src3) ttg_onehot_mux followed by a 16:1 ttg_onehot_mux.
//   - Intra-group RAW uses pre-decoded inst[].dec.dest_written (src3 compares FP writers only).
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

  localparam int GRP_W    = 16;
  localparam int INT_GRPS = (PRF_NUM  + GRP_W - 1) / GRP_W;  // 16 groups for 256 INT pregs
  localparam int FP_GRPS  = (FPRF_NUM + GRP_W - 1) / GRP_W;  // 10 groups for 160 FP pregs
  localparam int TOT_GRPS = INT_GRPS + FP_GRPS;              // 26 groups total

`ifndef SYNTHESIS
  if (PRF_NUM != 256 || FP_TAG_BASE != PRF_NUM || INT_IDX_W != 8 ||
      PRF_IDX_WIDTH != INT_IDX_W + 1 || FPRF_NUM > 192 || FP_GRPS > 12) begin : g_cfg_chk
    $error("dispatch_src_busy: requires PRF_NUM==256, FP_TAG_BASE==256, PRF_IDX_WIDTH==9, FPRF_NUM<=192");
  end
`endif

  logic [INT_GRPS*GRP_W-1:0] busy_int_pad;
  logic [FP_GRPS*GRP_W-1:0]  busy_fp_pad;
  logic [GRP_W-1:0]          busy_all_grp [TOT_GRPS];
  logic [GRP_W-1:0]          busy_fp_grp  [FP_GRPS];
  logic [NUM_SLOTS-1:0]      dest_written;
  logic [NUM_SLOTS-1:0]      dest_written_fp;

  always_comb begin
    busy_int_pad = '0;
    busy_int_pad[PRF_NUM-1:0] = busy_int;
    busy_fp_pad  = '0;
    busy_fp_pad[FPRF_NUM-1:0] = busy_fp;
    for (int g = 0; g < INT_GRPS; g++) begin
      busy_all_grp[g] = busy_int_pad[g * GRP_W +: GRP_W];
    end
    for (int g = 0; g < FP_GRPS; g++) begin
      busy_fp_grp[g]             = busy_fp_pad[g * GRP_W +: GRP_W];
      busy_all_grp[INT_GRPS + g] = busy_fp_pad[g * GRP_W +: GRP_W];
    end
    for (int i = 0; i < NUM_SLOTS; i++) begin
      dest_written[i]    = inst_valid[i] && inst[i].dec.dest_written;
      dest_written_fp[i] = dest_written[i] && inst[i].dest_fp;
    end
  end

  // 2x2 parallel 4-to-16 one-hot decoder (2 gate levels)
  function automatic logic [15:0] dec4_oh(input logic [3:0] x);
    logic [3:0] d01, d23;
    logic [15:0] oh;
    d01 = {x[1] & x[0], x[1] & ~x[0], ~x[1] & x[0], ~x[1] & ~x[0]};
    d23 = {x[3] & x[2], x[3] & ~x[2], ~x[3] & x[2], ~x[3] & ~x[2]};
    for (int h = 0; h < 4; h++) begin
      for (int l = 0; l < 4; l++) begin
        oh[h * 4 + l] = d23[h] & d01[l];
      end
    end
    return oh;
  endfunction

  // Domain-folded 5-to-TOT_GRPS (26) one-hot decoder: is_fp=0 -> [0..15], is_fp=1 -> [16..25] (OOB -> 0)
  function automatic logic [TOT_GRPS-1:0] dec_hi_all(input logic is_fp, input logic [3:0] hi);
    logic [3:0] d01, d23_int;
    logic [2:0] d23_fp;
    logic [TOT_GRPS-1:0] oh;
    d01     = {hi[1] & hi[0], hi[1] & ~hi[0], ~hi[1] & hi[0], ~hi[1] & ~hi[0]};
    d23_int = {!is_fp &  hi[3] &  hi[2], !is_fp &  hi[3] & ~hi[2],
               !is_fp & ~hi[3] &  hi[2], !is_fp & ~hi[3] & ~hi[2]};
    d23_fp  = { is_fp &  hi[3] & ~hi[2],  is_fp & ~hi[3] &  hi[2],
                is_fp & ~hi[3] & ~hi[2]};
    for (int g = 0; g < INT_GRPS; g++) begin
      oh[g] = d23_int[g >> 2] & d01[g & 3];
    end
    for (int g = 0; g < FP_GRPS; g++) begin
      oh[INT_GRPS + g] = d23_fp[g >> 2] & d01[g & 3];
    end
    return oh;
  endfunction

  // 4-to-FP_GRPS (10) one-hot decoder (OOB 10..15 -> 0)
  function automatic logic [FP_GRPS-1:0] dec_hi_fp(input logic [3:0] hi);
    logic [3:0] d01;
    logic [2:0] d23;
    logic [FP_GRPS-1:0] oh;
    d01 = {hi[1] & hi[0], hi[1] & ~hi[0], ~hi[1] & hi[0], ~hi[1] & ~hi[0]};
    d23 = {hi[3] & ~hi[2], ~hi[3] & hi[2], ~hi[3] & ~hi[2]};
    for (int g = 0; g < FP_GRPS; g++) begin
      oh[g] = d23[g >> 2] & d01[g & 3];
    end
    return oh;
  endfunction

  for (genvar i = 0; i < NUM_SLOTS; i++) begin : g_lane
    logic [TOT_GRPS-1:0] hi1_oh, hi2_oh;
    logic [FP_GRPS-1:0]  hi3_oh;
    logic [GRP_W-1:0]    lo1_oh, lo2_oh, lo3_oh;
    logic [GRP_W-1:0]    grp1, grp2, grp3;
    logic [0:0]          grp1_arr [GRP_W], grp2_arr [GRP_W], grp3_arr [GRP_W];
    logic [0:0]          tbl_b1_v, tbl_b2_v, tbl_b3_v;
    logic                older_writes_src1;
    logic                older_writes_src2;
    logic                older_writes_src3;

    assign lo1_oh = dec4_oh(inst[i].src1_preg[3:0]);
    assign hi1_oh = dec_hi_all(inst[i].src1_preg[INT_IDX_W], inst[i].src1_preg[7:4]);
    assign lo2_oh = dec4_oh(inst[i].src2_preg[3:0]);
    assign hi2_oh = dec_hi_all(inst[i].src2_preg[INT_IDX_W], inst[i].src2_preg[7:4]);
    assign lo3_oh = dec4_oh(inst[i].src3_preg[3:0]);
    assign hi3_oh = dec_hi_fp(inst[i].src3_preg[7:4]);

    ttg_onehot_mux #(.N(TOT_GRPS), .W(GRP_W)) u_hi1 (.sel(hi1_oh), .data(busy_all_grp), .out(grp1));
    ttg_onehot_mux #(.N(TOT_GRPS), .W(GRP_W)) u_hi2 (.sel(hi2_oh), .data(busy_all_grp), .out(grp2));
    ttg_onehot_mux #(.N(FP_GRPS),  .W(GRP_W)) u_hi3 (.sel(hi3_oh), .data(busy_fp_grp),  .out(grp3));

    for (genvar b = 0; b < GRP_W; b++) begin : g_b
      assign grp1_arr[b] = grp1[b];
      assign grp2_arr[b] = grp2[b];
      assign grp3_arr[b] = grp3[b];
    end
    ttg_onehot_mux #(.N(GRP_W), .W(1)) u_lo1 (.sel(lo1_oh), .data(grp1_arr), .out(tbl_b1_v));
    ttg_onehot_mux #(.N(GRP_W), .W(1)) u_lo2 (.sel(lo2_oh), .data(grp2_arr), .out(tbl_b2_v));
    ttg_onehot_mux #(.N(GRP_W), .W(1)) u_lo3 (.sel(lo3_oh), .data(grp3_arr), .out(tbl_b3_v));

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
      busy1[i] = inst[i].src1_en && (tbl_b1_v[0] || older_writes_src1);
      busy2[i] = inst[i].src2_en && (tbl_b2_v[0] || older_writes_src2);
      busy3[i] = inst[i].src3_en && (tbl_b3_v[0] || older_writes_src3);
    end
  end

endmodule

`default_nettype wire
