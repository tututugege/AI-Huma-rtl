// Formal CEC miter for Wave 7 W7-D rtl/frontend/front_head_fix.sv vs frozen tests/w7d_headfix_eq/ref/front_head_fix_ref.sv
// Proves exhaustive equivalence of shared base_hi+/-1 folded 22-bit halfword target adder + speculative carry=0/1 cones
// across ALL 64-bit PCs, instructions, predict_dir, and carry states under the inst_fifo structural invariant ($onehot0(pre_last_oh)).
`default_nettype none

module cec_front_head_fix
  import ttg_cfg_pkg::*;
  import front_pkg::*;
  import bpu_pkg::*;
(
  input  inst_fifo_entry_t        inst_e,
  input  logic [XLEN_BITS-1:0]    pd_base_pc,
  input  logic [FETCH_WIDTH-1:0]  predict_dir,
  input  logic                    lh_valid,
  input  logic [XLEN_BITS-1:0]    lh_pc,
  input  logic [15:0]             lh_data,
  output logic                    trigger
);
  (* keep *) logic assume_ok;
  logic [31:0]            d_insts [FETCH_WIDTH], r_insts [FETCH_WIDTH];
  logic [FETCH_WIDTH-1:0] d_valid, r_valid, d_pf, r_pf, d_pf_hi, r_pf_hi, d_rvc, r_rvc;
  logic [1:0]             d_ptype [FETCH_WIDTH], r_ptype [FETCH_WIDTH];
  logic [KIND_W-1:0]      d_kind  [FETCH_WIDTH], r_kind  [FETCH_WIDTH];
  logic [XLEN_BITS-1:0]   d_tgt   [FETCH_WIDTH], r_tgt   [FETCH_WIDTH];
  logic [XLEN_BITS-1:0]   d_spc   [FETCH_WIDTH], r_spc   [FETCH_WIDTH];
  logic [XLEN_BITS-1:0]   d_ppc   [FETCH_WIDTH], r_ppc   [FETCH_WIDTH];
  logic                   d_carry, r_carry, d_straddle, r_straddle;
  logic [15:0]            d_clow, r_clow;
  logic [XLEN_BITS-1:0]   d_end, r_end, d_seq, r_seq;

  front_head_fix u_dut (
    .inst_e(inst_e), .pd_base_pc(pd_base_pc), .predict_dir(predict_dir),
    .lh_valid(lh_valid), .lh_pc(lh_pc), .lh_data(lh_data),
    .insts_o(d_insts), .valid_o(d_valid), .pf_o(d_pf), .pf_hi_o(d_pf_hi),
    .ptype_o(d_ptype), .kind_o(d_kind), .ptarget_o(d_tgt), .is_rvc_o(d_rvc),
    .slot_pc_o(d_spc), .pd_pc_o(d_ppc), .carry(d_carry), .straddle(d_straddle),
    .carry_low(d_clow), .group_end_pc(d_end), .seq_next_o(d_seq),
    .base_eq_o(), .carry_raw_o(), .valid_a_o(), .valid_b_o(),
    .complete_a_oh_o(), .complete_b_oh_o()
  );

  front_head_fix_ref u_ref (
    .inst_e(inst_e), .pd_base_pc(pd_base_pc), .predict_dir(predict_dir),
    .lh_valid(lh_valid), .lh_pc(lh_pc), .lh_data(lh_data),
    .insts_o(r_insts), .valid_o(r_valid), .pf_o(r_pf), .pf_hi_o(r_pf_hi),
    .ptype_o(r_ptype), .kind_o(r_kind), .ptarget_o(r_tgt), .is_rvc_o(r_rvc),
    .slot_pc_o(r_spc), .pd_pc_o(r_ppc), .carry(r_carry), .straddle(r_straddle),
    .carry_low(r_clow), .group_end_pc(r_end), .seq_next_o(r_seq)
  );

  // Structural invariant guaranteed by inst_fifo: pre_last_oh is one-hot (or zero when valid[0]==0)
  assign assume_ok = ((inst_e.pre_last_oh & (inst_e.pre_last_oh - FETCH_WIDTH'(1))) == '0) &&
                     (!inst_e.valid[0] || (inst_e.pre_last_oh != '0));

  // Wave 1-C S6.2: insts_o/is_rvc_o/kind_o/ptype_o/ptarget_o are don't-care when valid_o[i]==0
  logic mismatch;
  always_comb begin
    mismatch = (d_valid != r_valid) || (d_pf != r_pf) || (d_pf_hi != r_pf_hi) ||
               (d_carry != r_carry) || (d_straddle != r_straddle) ||
               (d_clow != r_clow) || (d_end != r_end) || (d_seq != r_seq);
    for (int i = 0; i < FETCH_WIDTH; i++) begin
      if ((d_spc[i] != r_spc[i]) || (d_ppc[i] != r_ppc[i])) begin
        mismatch = 1'b1;
      end
      if (d_valid[i] &&
          ((d_insts[i] != r_insts[i]) || (d_rvc[i]   != r_rvc[i])   ||
           (d_ptype[i] != r_ptype[i]) || (d_kind[i]  != r_kind[i])  ||
           (d_tgt[i]   != r_tgt[i]))) begin
        mismatch = 1'b1;
      end
    end
  end

  assign trigger = assume_ok && mismatch;
endmodule

`default_nettype wire
