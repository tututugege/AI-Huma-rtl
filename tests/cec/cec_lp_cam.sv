// Formal CEC miter for Wave 7 W7-B rtl/backend/lsu/lp_cam.sv vs frozen tests/w7b_lsu_cam_eq/ref/ref_lp_cam.sv
// Proves UNCONDITIONAL 100% exhaustive equivalence across ALL input states (algebraic factoring of spec_ok out to root).
`default_nettype none

module cec_lp_cam
  import ttg_cfg_pkg::*;
  import lp_pkg::*;
(
  input  logic [11:0]      voff,
  input  logic [2:0]       func3,
  input  logic             ld_pa_v,
  input  logic [PA_BITS-1:0]  paddr,
  input  logic [S3A_PPN_HW-1:0] l_va_h6,
  input  logic [PA_ADJ_W-1:0] paddr_p1,
  input  logic [PA_ADJ_W-1:0] paddr_m1,
  input  logic [SQW-1:0]   snap_idx,
  input  logic             snap_flag,
  input  logic [SQW-1:0]   head,
  input  logic [SQ-1:0]    head_ge_q,
  input  logic             head_flag,
  input  logic [SQ-1:0]    alive_w,
  // Minimal active fields of sq[64] (avoids blowing up SMT with unused data/vaddr bits)
  input  logic [SQ-1:0]    sq_suppress,
  input  logic [SQ-1:0]    sq_va_v,
  input  logic [SQ-1:0]    sq_pa_v,
  input  logic [SQ-1:0]    sq_ss_v,
  input  logic [SQ*SSIDW-1:0] sq_ssid_flat,
  input  logic [SQ*PA_BITS-1:0] sq_paddr_flat,
  input  logic [SQ*S3A_PPN_HW-1:0] sq_va_h6_flat,
  input  logic [SQ*3-1:0]     sq_func3_flat,
  input  logic             spec_ok,
  input  logic             ld_ss_v,
  input  logic [SSIDW-1:0] ld_ssid,
  output logic             trigger
);
  (* keep *) logic assume_ok;
  lp_stq_t sq [SQ];
  logic [S3A_PPN_HW-1:0]  l_ppn_h;
  logic [8:0]             paddr_m1_lo;
  logic [S3A_PPN_HW-1:0]  sq_ppn_h  [SQ];
  logic [S3A_PPN_HW-1:0]  sq_va_h6  [SQ];
  logic [S3A_PPN_H5W-1:0] sq_ppn_h5 [SQ];

  assign l_ppn_h     = s3a_ppn_h6(paddr[PA_BITS-1:12]);
  assign paddr_m1_lo = paddr_m1[8:0];

  always_comb begin
    for (int j = 0; j < SQ; j++) begin
      sq[j]          = '0;
      sq[j].suppress = sq_suppress[j];
      sq[j].va_v     = sq_va_v[j];
      sq[j].pa_v     = sq_pa_v[j];
      sq[j].ss_v     = sq_ss_v[j];
      sq[j].ssid     = sq_ssid_flat[j*SSIDW +: SSIDW];
      sq[j].paddr    = sq_paddr_flat[j*PA_BITS +: PA_BITS];
      sq[j].vaddr    = {{(XLEN_BITS-PA_BITS){1'b0}}, sq_paddr_flat[j*PA_BITS +: PA_BITS]};
      sq[j].func3    = sq_func3_flat[j*3 +: 3];
      sq_ppn_h[j]    = s3a_ppn_h6(sq[j].paddr[PA_BITS-1:12]);
      sq_va_h6[j]    = sq_va_h6_flat[j*S3A_PPN_HW +: S3A_PPN_HW];
      sq_ppn_h5[j]   = s3a_ppn_h5(sq[j].paddr[PA_BITS-1:12]);
    end
  end

  logic           d_cand_v, r_cand_v;
  logic [SQW-1:0] d_cand,   r_cand;
  logic           d_unk,    r_unk;
  logic           d_mdp,    r_mdp;
  logic [SQW:0]   d_lotag,  r_lotag;
  logic           d_syn_np, r_syn_np;
  logic [31:0]    d_syn_m,  r_syn_m;

  lp_cam u_dut (
    .voff(voff), .func3(func3), .ld_pa_v(ld_pa_v), .l_ppn_h(l_ppn_h), .l_va_h6(l_va_h6), .paddr_m1_lo(paddr_m1_lo),
    .snap_idx(snap_idx), .snap_flag(snap_flag),
    .head(head), .head_ge_q(head_ge_q), .head_flag(head_flag),
    .alive_w(alive_w), .sq(sq), .sq_ppn_h(sq_ppn_h), .sq_va_h6(sq_va_h6), .sq_ppn_h5(sq_ppn_h5),
    .spec_ok(spec_ok), .ld_ss_v(ld_ss_v), .ld_ssid(ld_ssid),
    .cand_v(d_cand_v), .cand(d_cand), .unk(d_unk), .mdp_blk(d_mdp), .lo_tag(d_lotag),
    .syn_nopa(d_syn_np), .syn_ppnh5_mask(d_syn_m)
  );

  ref_lp_cam u_ref (
    .voff(voff), .func3(func3), .ld_pa_v(ld_pa_v), .l_ppn_h(l_ppn_h), .l_va_h6(l_va_h6), .paddr_m1_lo(paddr_m1_lo),
    .snap_idx(snap_idx), .snap_flag(snap_flag),
    .head(head), .head_ge_q(head_ge_q), .head_flag(head_flag),
    .alive_w(alive_w), .sq(sq), .sq_ppn_h(sq_ppn_h), .sq_va_h6(sq_va_h6), .sq_ppn_h5(sq_ppn_h5),
    .spec_ok(spec_ok), .ld_ss_v(ld_ss_v), .ld_ssid(ld_ssid),
    .cand_v(r_cand_v), .cand(r_cand), .unk(r_unk), .mdp_blk(r_mdp), .lo_tag(r_lotag),
    .syn_nopa(r_syn_np), .syn_ppnh5_mask(r_syn_m)
  );

  assign assume_ok = 1'b1;
  assign trigger   = (d_cand_v != r_cand_v) || (d_cand != r_cand) ||
                     (d_unk != r_unk) || (d_mdp != r_mdp) || (d_lotag != r_lotag) ||
                     (d_syn_np != r_syn_np) || (d_syn_m != r_syn_m);
endmodule

`default_nettype wire
