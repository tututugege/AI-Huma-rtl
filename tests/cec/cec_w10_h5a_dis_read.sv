// Formal CEC miter for Wave 10 H5a:
//   1) dispatch_disbuf flat 16:1 head_16_oh_q readout of {dest_preg, src1_preg, src2_preg, src3_preg, mdp}
//   2) dispatch_src_busy 2-stage 26x16 / 10x16 one-hot busy lookup + intra-group RAW
`default_nettype none

module cec_w10_h5a_dis_read
  import ttg_cfg_pkg::*;
  import dis_pkg::*;
(
  input  logic                                clk,
  input  logic                                rst_n,
  input  logic                                kill,
  input  logic [NUM_SLOTS-1:0]                ren_valid,
  input  logic [NUM_SLOTS-1:0]                fire,
  input  logic [PRF_NUM-1:0]                  busy_int,
  input  logic [FPRF_NUM-1:0]                 busy_fp,
  input  logic [NUM_SLOTS-1:0]                inst_valid,
  input  logic [NUM_SLOTS*PRF_IDX_WIDTH-1:0]  src1_preg_flat,
  input  logic [NUM_SLOTS*PRF_IDX_WIDTH-1:0]  src2_preg_flat,
  input  logic [NUM_SLOTS*PRF_IDX_WIDTH-1:0]  src3_preg_flat,
  input  logic [NUM_SLOTS*PRF_IDX_WIDTH-1:0]  dest_preg_flat,
  input  logic [NUM_SLOTS-1:0]                src1_en,
  input  logic [NUM_SLOTS-1:0]                src2_en,
  input  logic [NUM_SLOTS-1:0]                src3_en,
  input  logic [NUM_SLOTS-1:0]                dest_fp,
  input  logic [NUM_SLOTS-1:0]                dest_written,
  output logic                                trigger
);
  (* keep *) logic assume_ok;

  // ---- Part 1: dispatch_disbuf flat 16:1 head_16_oh_q readout ----
  localparam int DEPTH = DISBUF_SIZE;
  localparam int PTR_W = $clog2(DEPTH);
  localparam int BNK_W = $clog2(NUM_SLOTS);

  dis_inst_t                         ren_inst_zero [NUM_SLOTS];
  logic                              dis2ren_ready_unused;
  logic [NUM_SLOTS-1:0]              valid_q_unused;
  dis_inst_t                         head_inst [NUM_SLOTS];
  logic [$clog2(DISBUF_SIZE+1)-1:0]  cnt_q_unused;

  always_comb begin
    for (int i = 0; i < NUM_SLOTS; i++) ren_inst_zero[i] = '0;
  end

  dispatch_disbuf u_buf (
    .clk, .rst_n, .kill, .ren_valid, .ren_inst(ren_inst_zero), .fire,
    .dis2ren_ready(dis2ren_ready_unused), .valid_q(valid_q_unused),
    .head_inst(head_inst), .cnt_q(cnt_q_unused)
  );

  logic [NUM_SLOTS-1:0] exp_head_oh, exp_bank_hi;
  logic [DEPTH-1:0]     exp_head_16_oh;
  logic                 buf_mismatch;

  always_comb begin
    for (int b = 0; b < NUM_SLOTS; b++) begin
      exp_head_oh[b] = (u_buf.head_q[BNK_W-1:0] == BNK_W'(b));
      exp_bank_hi[b] = u_buf.head_q[PTR_W-1] ^ (BNK_W'(b) < u_buf.head_q[BNK_W-1:0]);
    end
    for (int e = 0; e < DEPTH; e++) begin
      exp_head_16_oh[e] = (u_buf.head_q == PTR_W'(e));
    end
    buf_mismatch = 1'b0;
    for (int i = 0; i < NUM_SLOTS; i++) begin
      logic [PTR_W-1:0] idx;
      idx = u_buf.head_q + PTR_W'(i);
      if (head_inst[i].dest_preg != u_buf.buf_q[idx].dest_preg) buf_mismatch = 1'b1;
      if (head_inst[i].src1_preg != u_buf.buf_q[idx].src1_preg) buf_mismatch = 1'b1;
      if (head_inst[i].src2_preg != u_buf.buf_q[idx].src2_preg) buf_mismatch = 1'b1;
      if (head_inst[i].src3_preg != u_buf.buf_q[idx].src3_preg) buf_mismatch = 1'b1;
      if (head_inst[i].mdp       != u_buf.buf_q[idx].mdp)       buf_mismatch = 1'b1;
    end
  end

  // ---- Part 2: dispatch_src_busy 2-stage 26x16 / 10x16 lookup ----
  dis_inst_t            sb_inst [NUM_SLOTS];
  logic [NUM_SLOTS-1:0] dut_b1, dut_b2, dut_b3;
  logic [NUM_SLOTS-1:0] ref_b1, ref_b2, ref_b3;

  always_comb begin
    for (int i = 0; i < NUM_SLOTS; i++) begin
      sb_inst[i]                  = '0;
      sb_inst[i].src1_preg        = src1_preg_flat[i*PRF_IDX_WIDTH +: PRF_IDX_WIDTH];
      sb_inst[i].src2_preg        = src2_preg_flat[i*PRF_IDX_WIDTH +: PRF_IDX_WIDTH];
      sb_inst[i].src3_preg        = src3_preg_flat[i*PRF_IDX_WIDTH +: PRF_IDX_WIDTH];
      sb_inst[i].dest_preg        = dest_preg_flat[i*PRF_IDX_WIDTH +: PRF_IDX_WIDTH];
      sb_inst[i].src1_en          = src1_en[i];
      sb_inst[i].src2_en          = src2_en[i];
      sb_inst[i].src3_en          = src3_en[i];
      sb_inst[i].dest_fp          = dest_fp[i];
      sb_inst[i].dec.dest_written = dest_written[i];
    end
  end

  dispatch_src_busy u_sb (
    .busy_int, .busy_fp, .inst(sb_inst), .inst_valid,
    .busy1(dut_b1), .busy2(dut_b2), .busy3(dut_b3)
  );

  localparam int FP_PAD_N = 1 << FP_IDX_W;
  logic [FP_PAD_N-1:0] busy_fp_ref_pad;
  assign busy_fp_ref_pad = {{(FP_PAD_N-FPRF_NUM){1'b0}}, busy_fp};

  always_comb begin
    for (int i = 0; i < NUM_SLOTS; i++) begin
      logic ow1, ow2, ow3, t1, t2, t3;
      ow1 = 1'b0; ow2 = 1'b0; ow3 = 1'b0;
      for (int j = 0; j < i; j++) begin
        logic dw, dwf;
        dw  = inst_valid[j] && sb_inst[j].dec.dest_written;
        dwf = dw && sb_inst[j].dest_fp;
        ow1 = ow1 || (dw && (sb_inst[i].src1_preg == sb_inst[j].dest_preg));
        ow2 = ow2 || (dw && (sb_inst[i].src2_preg == sb_inst[j].dest_preg));
        ow3 = ow3 || (dwf && (sb_inst[i].src3_preg[FP_IDX_W-1:0] == sb_inst[j].dest_preg[FP_IDX_W-1:0]));
      end
      t1 = sb_inst[i].src1_preg[INT_IDX_W] ? busy_fp_ref_pad[sb_inst[i].src1_preg[FP_IDX_W-1:0]]
                                           : busy_int[sb_inst[i].src1_preg[INT_IDX_W-1:0]];
      t2 = sb_inst[i].src2_preg[INT_IDX_W] ? busy_fp_ref_pad[sb_inst[i].src2_preg[FP_IDX_W-1:0]]
                                           : busy_int[sb_inst[i].src2_preg[INT_IDX_W-1:0]];
      t3 = busy_fp_ref_pad[sb_inst[i].src3_preg[FP_IDX_W-1:0]];
      ref_b1[i] = sb_inst[i].src1_en && (t1 || ow1);
      ref_b2[i] = sb_inst[i].src2_en && (t2 || ow2);
      ref_b3[i] = sb_inst[i].src3_en && (t3 || ow3);
    end
  end

  assign assume_ok = (u_buf.head_oh_q == exp_head_oh) &&
                     (u_buf.bank_hi_q == exp_bank_hi) &&
                     (u_buf.head_16_oh_q == exp_head_16_oh);

  assign trigger = assume_ok && (buf_mismatch ||
                                 (dut_b1 != ref_b1) ||
                                 (dut_b2 != ref_b2) ||
                                 (dut_b3 != ref_b3));
endmodule

`default_nettype wire
