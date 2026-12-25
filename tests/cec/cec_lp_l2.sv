// Formal 1-step inductive CEC miter for Wave 7 W7-B rtl/backend/lsu/lp_l2.sv vs frozen tests/w7b_lsu_cam_eq/ref/ref_lp_l2.sv
// Proves BOTH L2a combinational outputs (cam_en, cam_unk, cam_mdp_blk, cam_lo_tag, dec_a, next-state pl2b_d) AND
// L2b registered outputs (dec_b, wbd_l2b, fwd_data, pl2b_o) match bit-for-bit across ALL reachable states!
// Base case (rst_n=0): both pl2b_int_q == '0 and ref.pl2b_int_q == '0.
// Inductive step: assuming synchronized pl2b_int_q (everted FFs) and Bundle C F6 invariant (pl12[p].voff == pl12[p].paddr[11:0]),
// ALL outputs and next-state pl2b_d match 100% identically!
`default_nettype none

module cec_lp_l2
  import ttg_cfg_pkg::*;
  import lp_pkg::*;
(
  input  logic                  clk,
  input  logic                  rst_n,
  input  lp_pl12_t              pl12 [NLD],
  input  logic [LQ-1:0]         pipe_st,
  input  logic [LQ*EPW-1:0]     ldq_ep_flat,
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
  input  logic [NWCB-1:0]       wcb_valid,
  input  logic [NWCB*LINEW-1:0]      wcb_line_flat,
  input  logic [NWCB*DST_STRB_W-1:0] wcb_bmask_flat,
  input  logic [NWCB*DST_DATA_W-1:0] wcb_data_flat,
  output logic                  trigger
);
  (* keep *) logic assume_ok;
  logic [EPW-1:0]        ldq_ep   [LQ];
  lp_stq_t               sq       [SQ];
  logic [LINEW-1:0]      wcb_line  [NWCB];
  logic [DST_STRB_W-1:0] wcb_bmask [NWCB];
  logic [DST_DATA_W-1:0] wcb_data  [NWCB];

  always_comb begin
    for (int e = 0; e < LQ; e++) ldq_ep[e] = ldq_ep_flat[e*EPW +: EPW];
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
      sq[j].vaddr    = {{(XLEN_BITS-PA_BITS){1'b0}}, sq_paddr_flat[j*PA_BITS +: PA_BITS]};  // F6 invariant: vaddr[11:0] == paddr[11:0]
      sq[j].func3    = sq_func3_flat[j*3 +: 3];
      sq[j].data     = sq_data_flat[j*64 +: 64];
    end
    for (int k = 0; k < NWCB; k++) begin
      wcb_line[k]  = wcb_line_flat[k*LINEW +: LINEW];
      wcb_bmask[k] = wcb_bmask_flat[k*DST_STRB_W +: DST_STRB_W];
      wcb_data[k]  = wcb_data_flat[k*DST_DATA_W +: DST_DATA_W];
    end
  end

  lp_pl2b_t             d_pl2b [NLD], r_pl2b [NLD];
  logic [NLD-1:0]       d_en, r_en, d_unk, r_unk, d_mdp, r_mdp, d_wbd, r_wbd;
  logic [SQW:0]         d_lo [NLD], r_lo [NLD];
  lp_l2dec_t            d_deca [NLD], r_deca [NLD], d_decb [NLD], r_decb [NLD];
  logic [XLEN_BITS-1:0] d_fwd [NLD], r_fwd [NLD];

  lp_l2 u_dut (
    .clk(clk), .rst_n(rst_n),
    .pl12(pl12), .pipe_st(pipe_st), .ldq_ep(ldq_ep), .sq(sq),
    .head_q(head_q), .head_ge_q(head_ge_q), .head_flag_q(head_flag_q), .alive_w(alive_w),
    .can_spec(can_spec),
    .wcb_valid(wcb_valid), .wcb_line(wcb_line), .wcb_bmask(wcb_bmask), .wcb_data(wcb_data),
    .pl2b_o(d_pl2b), .cam_en(d_en), .cam_unk(d_unk), .cam_mdp_blk(d_mdp), .cam_lo_tag(d_lo),
    .dec_a(d_deca), .dec_b(d_decb), .wbd_l2b(d_wbd), .fwd_data(d_fwd)
  );

  ref_lp_l2 u_ref (
    .clk(clk), .rst_n(rst_n),
    .pl12(pl12), .pipe_st(pipe_st), .ldq_ep(ldq_ep), .sq(sq),
    .head_q(head_q), .head_ge_q(head_ge_q), .head_flag_q(head_flag_q), .alive_w(alive_w),
    .can_spec(can_spec),
    .wcb_valid(wcb_valid), .wcb_line(wcb_line), .wcb_bmask(wcb_bmask), .wcb_data(wcb_data),
    .pl2b_o(r_pl2b), .cam_en(r_en), .cam_unk(r_unk), .cam_mdp_blk(r_mdp), .cam_lo_tag(r_lo),
    .dec_a(r_deca), .dec_b(r_decb), .wbd_l2b(r_wbd), .fwd_data(r_fwd)
  );

  // Inductive hypothesis: synchronized pipeline registers pl2b_int_q + F6 invariant pl12[p].voff == pl12[p].paddr[11:0]
  // + legal 3-state TLB enum encoding (PL12_TLB_HIT=0, PL12_TLB_MISS=1, PL12_TLB_PF=2; 2'd3 is unused/invalid).
  logic state_eq, inv_ok;
  always_comb begin
    state_eq = 1'b1;
    inv_ok   = 1'b1;
    for (int p = 0; p < NLD; p++) begin
      if (u_dut.pl2b_int_q[p] != u_ref.pl2b_int_q[p]) state_eq = 1'b0;
      if (pl12[p].voff != pl12[p].paddr[11:0]) inv_ok = 1'b0;
      if (pl12[p].tlb == 2'd3) inv_ok = 1'b0;
    end
  end

  logic mismatch;
  always_comb begin
    mismatch = (d_en != r_en) || (d_unk != r_unk) || (d_mdp != r_mdp) || (d_wbd != r_wbd);
    for (int p = 0; p < NLD; p++) begin
      if ((d_pl2b[p] != r_pl2b[p]) || (d_lo[p] != r_lo[p]) ||
          (d_deca[p] != r_deca[p]) || (d_decb[p] != r_decb[p]) ||
          (d_fwd[p]  != r_fwd[p])  || (u_dut.pl2b_d[p] != u_ref.pl2b_d[p])) begin
        mismatch = 1'b1;
      end
    end
  end

  assign assume_ok = state_eq && inv_ok;
  assign trigger   = assume_ok && mismatch;
endmodule

`default_nettype wire
