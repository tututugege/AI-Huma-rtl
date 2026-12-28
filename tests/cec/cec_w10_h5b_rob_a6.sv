// Formal CEC miter for Wave 10 H5b (ROB side, rob_core.sv Wave 9 A6 sidecar):
//   Proves contiguous-prefix dis_fire factorization out of u_gf_fs / u_fd_fs and u_gf_{idx,word} /
//   u_fd_{idx,word} is 100% observationally equivalent (valid bits exact, and idx/word exact whenever
//   valid==1) against pre-H5b Wave 9 A6 across all contiguous-prefix dis_fire[7:0] and all inputs.
`default_nettype none

module cec_w10_h5b_rob_a6
  import ttg_cfg_pkg::*;
(
  input  logic                       ready_q,
  input  logic [ROB_BANK_NUM-1:0]    dis_fire,
  input  logic [ROB_BANK_NUM-1:0]    need_gflush_raw,
  input  logic [ROB_BANK_NUM-1:0]    lane_fp_dyn_rm,
  input  logic [ROB_IDX_WIDTH-1:0]   tail_w,
  input  logic [ROB_BANK_NUM*32-1:0] dis_word32_flat,
  input  logic                       flush_w,
  input  logic                       gflush_alive,
  input  logic [ROB_IDX_WIDTH-1:0]   gflush_idx_q,
  input  logic [31:0]                gflush_word_q,
  input  logic                       fpdyn_alive,
  input  logic [ROB_IDX_WIDTH-1:0]   fpdyn_idx_q,
  input  logic [31:0]                fpdyn_word_q,
  output logic                       trigger
);
  (* keep *) logic assume_ok;

  localparam int NB = ROB_BANK_NUM;
  localparam int IW = ROB_IDX_WIDTH;

  logic [IW-1:0] dis_idx_cand [NB];
  logic [31:0]   dis_word32   [NB];
  logic [NB-1:0] need_fpdyn_raw;

  always_comb begin
    for (int i = 0; i < NB; i++) begin
      dis_idx_cand[i]   = tail_w + IW'(i);
      dis_word32[i]     = dis_word32_flat[i*32 +: 32];
      need_fpdyn_raw[i] = lane_fp_dyn_rm[i] && !need_gflush_raw[i];
    end
  end

  // ---- DUT: H5b factored dis_fire ----
  logic [NB-1:0] dut_gf_oh, dut_fd_oh;
  logic          dut_gf_raw_any, dut_fd_raw_any;
  logic          dut_gf_any, dut_fd_any;
  logic [IW-1:0] dut_gf_idx, dut_fd_idx;
  logic [31:0]   dut_gf_word, dut_fd_word;
  logic          dut_gflush_v_d, dut_fpdyn_v_d;
  logic [IW-1:0] dut_gflush_idx_d, dut_fpdyn_idx_d;
  logic [31:0]   dut_gflush_word_d, dut_fpdyn_word_d;

  ttg_first_set  #(.N(NB))         u_dut_gf_fs   (.req(need_gflush_raw), .onehot(dut_gf_oh), .any(dut_gf_raw_any));
  ttg_onehot_mux #(.N(NB), .W(IW)) u_dut_gf_idx  (.sel(dut_gf_oh), .data(dis_idx_cand), .out(dut_gf_idx));
  ttg_onehot_mux #(.N(NB), .W(32)) u_dut_gf_word (.sel(dut_gf_oh), .data(dis_word32),   .out(dut_gf_word));
  assign dut_gf_any = ready_q && |(dut_gf_oh & dis_fire);

  ttg_first_set  #(.N(NB))         u_dut_fd_fs   (.req(need_fpdyn_raw), .onehot(dut_fd_oh), .any(dut_fd_raw_any));
  ttg_onehot_mux #(.N(NB), .W(IW)) u_dut_fd_idx  (.sel(dut_fd_oh), .data(dis_idx_cand), .out(dut_fd_idx));
  ttg_onehot_mux #(.N(NB), .W(32)) u_dut_fd_word (.sel(dut_fd_oh), .data(dis_word32),   .out(dut_fd_word));
  assign dut_fd_any = ready_q && |(dut_fd_oh & dis_fire);

  always_comb begin
    if (flush_w) begin
      dut_gflush_v_d    = 1'b0;
      dut_gflush_idx_d  = '0;
      dut_gflush_word_d = '0;
      dut_fpdyn_v_d     = 1'b0;
      dut_fpdyn_idx_d   = '0;
      dut_fpdyn_word_d  = '0;
    end else begin
      dut_gflush_v_d    = gflush_alive ? 1'b1          : dut_gf_any;
      dut_gflush_idx_d  = gflush_alive ? gflush_idx_q  : dut_gf_idx;
      dut_gflush_word_d = gflush_alive ? gflush_word_q : dut_gf_word;
      dut_fpdyn_v_d     = fpdyn_alive  ? 1'b1          : dut_fd_any;
      dut_fpdyn_idx_d   = fpdyn_alive  ? fpdyn_idx_q   : dut_fd_idx;
      dut_fpdyn_word_d  = fpdyn_alive  ? fpdyn_word_q  : dut_fd_word;
    end
  end

  // ---- Golden Wave 9 A6 ----
  logic [NB-1:0] ref_need_gf, ref_need_fd, ref_gf_oh, ref_fd_oh;
  logic          ref_gf_any, ref_fd_any;
  logic [IW-1:0] ref_gf_idx, ref_fd_idx;
  logic [31:0]   ref_gf_word, ref_fd_word;
  logic          ref_gflush_v_d, ref_fpdyn_v_d;
  logic [IW-1:0] ref_gflush_idx_d, ref_fpdyn_idx_d;
  logic [31:0]   ref_gflush_word_d, ref_fpdyn_word_d;

  always_comb begin
    for (int i = 0; i < NB; i++) begin
      ref_need_gf[i] = ready_q && dis_fire[i] && need_gflush_raw[i];
      ref_need_fd[i] = ready_q && dis_fire[i] && lane_fp_dyn_rm[i] && !ref_need_gf[i];
    end
  end

  ttg_first_set  #(.N(NB))         u_ref_gf_fs   (.req(ref_need_gf), .onehot(ref_gf_oh), .any(ref_gf_any));
  ttg_onehot_mux #(.N(NB), .W(IW)) u_ref_gf_idx  (.sel(ref_gf_oh), .data(dis_idx_cand), .out(ref_gf_idx));
  ttg_onehot_mux #(.N(NB), .W(32)) u_ref_gf_word (.sel(ref_gf_oh), .data(dis_word32),   .out(ref_gf_word));

  ttg_first_set  #(.N(NB))         u_ref_fd_fs   (.req(ref_need_fd), .onehot(ref_fd_oh), .any(ref_fd_any));
  ttg_onehot_mux #(.N(NB), .W(IW)) u_ref_fd_idx  (.sel(ref_fd_oh), .data(dis_idx_cand), .out(ref_fd_idx));
  ttg_onehot_mux #(.N(NB), .W(32)) u_ref_fd_word (.sel(ref_fd_oh), .data(dis_word32),   .out(ref_fd_word));

  always_comb begin
    if (flush_w) begin
      ref_gflush_v_d    = 1'b0;
      ref_gflush_idx_d  = '0;
      ref_gflush_word_d = '0;
      ref_fpdyn_v_d     = 1'b0;
      ref_fpdyn_idx_d   = '0;
      ref_fpdyn_word_d  = '0;
    end else begin
      ref_gflush_v_d    = gflush_alive ? 1'b1          : ref_gf_any;
      ref_gflush_idx_d  = gflush_alive ? gflush_idx_q  : ref_gf_idx;
      ref_gflush_word_d = gflush_alive ? gflush_word_q : ref_gf_word;
      ref_fpdyn_v_d     = fpdyn_alive  ? 1'b1          : ref_fd_any;
      ref_fpdyn_idx_d   = fpdyn_alive  ? fpdyn_idx_q   : ref_fd_idx;
      ref_fpdyn_word_d  = fpdyn_alive  ? fpdyn_word_q  : ref_fd_word;
    end
  end

  // Contiguous-prefix invariant (SVA-verified in rob_core.sv g_sva_pfx)
  logic pfx_ok;
  always_comb begin
    pfx_ok = 1'b1;
    for (int i = 1; i < NB; i++) begin
      if (dis_fire[i] && !dis_fire[i-1]) pfx_ok = 1'b0;
    end
  end

  assign assume_ok = pfx_ok;
  assign trigger   = assume_ok && (
    (dut_gflush_v_d != ref_gflush_v_d) ||
    (dut_fpdyn_v_d  != ref_fpdyn_v_d)  ||
    (dut_gflush_v_d && ((dut_gflush_idx_d != ref_gflush_idx_d) || (dut_gflush_word_d != ref_gflush_word_d))) ||
    (dut_fpdyn_v_d  && ((dut_fpdyn_idx_d  != ref_fpdyn_idx_d)  || (dut_fpdyn_word_d  != ref_fpdyn_word_d)))
  );
endmodule

`default_nettype wire
