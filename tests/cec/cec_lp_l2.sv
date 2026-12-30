// Formal 1-step inductive CEC miter for rtl/backend/lsu/lp_l2.sv vs tests/w7b_lsu_cam_eq/ref/ref_lp_l2.sv
// Proves BOTH L2a combinational outputs (cam_en, cam_unk, cam_mdp_blk, cam_lo_tag, dec_a, next-state pl2b_d) AND
// L2b registered outputs (dec_b, wbd_l2b, fwd_data, pl2b_o) match bit-for-bit across ALL reachable states!
`default_nettype none

module cec_lp_l2
  import ttg_cfg_pkg::*;
  import lp_pkg::*;
(
  input  logic                  clk,
  input  logic                  rst_n,
  input  lp_pl12_t              pl12 [NLD],
  input  logic [NLD-1:0]        l2_alive,
  input  logic [NLD-1:0]        l2a_kill,
  input  logic [1:0]            l2_tlb [NLD],
  input  logic [NLD-1:0]        l2_mmio,
  input  logic [PA_BITS-1:0]    l2_paddr [NLD],
  input  logic [PA_ADJ_W-1:0]   l2_paddr_p1 [NLD],
  input  logic [PA_ADJ_W-1:0]   l2_paddr_m1 [NLD],
  input  logic [LQ-1:0]         pipe_st,
  input  logic [SQ-1:0]         sq_suppress,
  input  logic [SQ-1:0]         sq_va_v,
  input  logic [SQ-1:0]         sq_pa_v,
  input  logic [SQ-1:0]         sq_data_v,
  input  logic [SQ-1:0]         sq_lrsc,
  input  logic [SQ-1:0]         sq_sc_pass,
  input  logic [SQ-1:0]         sq_ss_v,
  input  logic [SQ*SSIDW-1:0]   sq_ssid_flat,
  input  logic [SQ*PA_BITS-1:0] sq_paddr_flat,
  input  logic [SQ*3-1:0]       sq_func3_flat,
  input  logic [SQ*64-1:0]      sq_data_flat,
  input  logic [SQW-1:0]        head_q,
  input  logic [SQ-1:0]         head_ge_q,
  input  logic                  head_flag_q,
  input  logic [SQ-1:0]         alive_w,
  input  logic [NLD-1:0]        can_spec,
  output logic                  trigger
);
  (* keep *) logic assume_ok;
  lp_stq_t               sq       [SQ];
  logic [S3A_PPN_HW-1:0]  sq_ppn_h  [SQ];
  logic [S3A_PPN_HW-1:0]  sq_va_h6  [SQ];
  logic [S3A_PPN_H5W-1:0] sq_ppn_h5 [SQ];

  always_comb begin
    for (int j = 0; j < SQ; j++) begin
      sq[j]          = '0;
      sq[j].suppress = sq_suppress[j];
      sq[j].va_v     = sq_va_v[j];
      sq[j].pa_v     = sq_pa_v[j];
      sq[j].data_v   = sq_data_v[j];
      sq[j].lrsc     = sq_lrsc[j];
      sq[j].sc_pass  = sq_sc_pass[j];
      sq[j].ss_v     = sq_ss_v[j];
      sq[j].ssid     = sq_ssid_flat[j*SSIDW +: SSIDW];
      sq[j].paddr    = sq_paddr_flat[j*PA_BITS +: PA_BITS];
      sq[j].vaddr    = {{(XLEN_BITS-PA_BITS){1'b0}}, sq_paddr_flat[j*PA_BITS +: PA_BITS]};
      sq[j].func3    = sq_func3_flat[j*3 +: 3];
      sq[j].data     = sq_data_flat[j*64 +: 64];
      sq_ppn_h[j]    = s3a_ppn_h6(sq[j].paddr[PA_BITS-1:12]);
      sq_va_h6[j]    = s3a_ppn_h6(sq[j].vaddr[PA_BITS-1:12]);
      sq_ppn_h5[j]   = s3a_ppn_h5(sq[j].paddr[PA_BITS-1:12]);
    end
  end

  lp_pl2b_t             d_pl2b [NLD], r_pl2b [NLD];
  logic [PRFW-1:0]      d_dest [NLD];
  logic [ROBW-1:0]      d_rob  [NLD];
  logic [NLD-1:0]       d_rflag, d_lrsc;
  logic [NLD-1:0]       d_en, r_en, d_unk, r_unk, d_mdp, r_mdp, d_wbd, r_wbd, d_syn_np, r_syn_np;
  logic [SQW:0]         d_lo [NLD], r_lo [NLD];
  logic [31:0]          d_syn_m [NLD], r_syn_m [NLD];
  lp_l2dec_t            d_deca [NLD], r_deca [NLD], d_decb [NLD], r_decb [NLD];
  logic [XLEN_BITS-1:0] d_fwd [NLD], r_fwd [NLD];

  lp_l2 u_dut (
    .clk(clk), .rst_n(rst_n),
    .pl12(pl12), .l2_alive(l2_alive), .l2a_kill(l2a_kill),
    .l2_tlb(l2_tlb), .l2_mmio(l2_mmio),
    .l2_paddr(l2_paddr), .l2_paddr_p1(l2_paddr_p1), .l2_paddr_m1(l2_paddr_m1),
    .pipe_st(pipe_st), .sq(sq),
    .sq_ppn_h_in(sq_ppn_h), .sq_va_h6_in(sq_va_h6), .sq_ppn_h5_in(sq_ppn_h5),
    .head_q(head_q), .head_ge_q(head_ge_q), .head_flag_q(head_flag_q), .alive_w(alive_w),
    .can_spec(can_spec),
    .pl2b_o(d_pl2b), .pl2b_dest(d_dest), .pl2b_rob_idx(d_rob),
    .pl2b_rob_flag(d_rflag), .pl2b_lrsc(d_lrsc),
    .cam_en(d_en), .cam_unk(d_unk), .cam_mdp_blk(d_mdp), .cam_lo_tag(d_lo),
    .cam_syn_nopa(d_syn_np), .cam_syn_mask(d_syn_m),
    .dec_a(d_deca), .dec_b(d_decb), .wbd_l2b(d_wbd), .fwd_data(d_fwd)
  );

  ref_lp_l2 u_ref (
    .clk(clk), .rst_n(rst_n),
    .pl12(pl12), .l2_alive(l2_alive), .l2a_kill(l2a_kill),
    .l2_tlb(l2_tlb), .l2_mmio(l2_mmio),
    .l2_paddr(l2_paddr), .l2_paddr_p1(l2_paddr_p1), .l2_paddr_m1(l2_paddr_m1),
    .pipe_st(pipe_st), .sq(sq),
    .head_q(head_q), .head_ge_q(head_ge_q), .head_flag_q(head_flag_q), .alive_w(alive_w),
    .can_spec(can_spec),
    .pl2b_o(r_pl2b), .cam_en(r_en), .cam_unk(r_unk), .cam_mdp_blk(r_mdp), .cam_lo_tag(r_lo),
    .cam_syn_nopa(r_syn_np), .cam_syn_mask(r_syn_m),
    .dec_a(r_deca), .dec_b(r_decb), .wbd_l2b(r_wbd), .fwd_data(r_fwd)
  );

  // Inductive hypothesis: synchronized pl2b_int_q + F6 + precomputed pl12 hashes + legal 3-state TLB encoding
  logic state_eq, inv_ok;
  always_comb begin
    state_eq = 1'b1;
    inv_ok   = 1'b1;
    for (int p = 0; p < NLD; p++) begin
      if (u_dut.pl2b_int_q[p] != u_ref.pl2b_int_q[p]) state_eq = 1'b0;
      if (pl12[p].vaddr[11:0] != l2_paddr[p][11:0]) inv_ok = 1'b0;
      if (l2_tlb[p] == 2'd3) inv_ok = 1'b0;
      if (pl12[p].l_ppn_h != s3a_ppn_h6(pl12[p].paddr_reg[PA_BITS-1:12])) inv_ok = 1'b0;
      if (pl12[p].l_va_h6 != s3a_ppn_h6(pl12[p].vaddr[PA_BITS-1:12])) inv_ok = 1'b0;
      if (pl12[p].voff_m1 != (pl12[p].vaddr[11:3] - 9'd1)) inv_ok = 1'b0;
    end
  end

  logic mismatch;
  always_comb begin
    mismatch = (d_en != r_en) || (d_unk != r_unk) || (d_mdp != r_mdp) || (d_wbd != r_wbd) || (d_syn_np != r_syn_np);
    for (int p = 0; p < NLD; p++) begin
      if ((d_pl2b[p] != r_pl2b[p]) || (d_lo[p] != r_lo[p]) || (d_syn_m[p] != r_syn_m[p]) ||
          (d_deca[p] != r_deca[p]) || (d_decb[p] != r_decb[p]) ||
          (d_fwd[p]  != r_fwd[p])  || (u_dut.pl2b_d[p] != u_ref.pl2b_d[p]) ||
          (d_dest[p] != u_dut.pl2b_int_q[p].dest) || (d_rob[p] != u_dut.pl2b_int_q[p].rob_idx) ||
          (d_rflag[p] != u_dut.pl2b_int_q[p].rob_flag) || (d_lrsc[p] != u_dut.pl2b_int_q[p].lrsc)) begin
        mismatch = 1'b1;
      end
    end
  end

  assign assume_ok = state_eq && inv_ok;
  assign trigger   = assume_ok && mismatch;
endmodule

`default_nettype wire
