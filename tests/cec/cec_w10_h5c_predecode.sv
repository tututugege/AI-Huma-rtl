// Formal CEC miter for Wave 10 H5c:
//   Proves flattened dis_predecode + parallel fp_mem_fs_off override (dispatch.sv) === golden
//   pre-H5c dis_predecode(itype_i, ..., dest_en_i, ...) across ALL possible inputs.
`default_nettype none

module cec_w10_h5c_predecode
  import ttg_cfg_pkg::*;
  import dis_pkg::*;
(
  input  logic [INST_TYPE_W-1:0]   inst_type_in,
  input  logic [4:0]               amo_op,
  input  logic [2:0]               fp_cls,
  input  logic                     csr2rob_fs_off,
  input  logic                     me_elim,
  input  logic                     dest_en,
  input  logic [AREG_IDX_WIDTH-1:0] dest_areg,
  input  logic                     dest_fp,
  input  logic                     src1_en,
  input  logic                     src2_en,
  input  logic                     src2_fp,
  input  logic [CSR_IDX_WIDTH-1:0] csr_idx,
  output logic                     trigger
);
  (* keep *) logic assume_ok;

  inst_type_e itype_raw, itype_i;
  logic       fp_mem_fs_off;
  logic       dest_en_i, src1_en_i, src2_en_i, dest_fp_i, src2_fp_i;
  dis_dec_t   dut_dec, ref_dec;

  // Golden pre-H5c dis_predecode (uses serial int_op comparisons and post-override itype_i)
  function automatic dis_dec_t ref_dis_predecode(
    input inst_type_e               t,
    input logic [4:0]               a_op,
    input logic [2:0]               f_cls,
    input logic                     m_elim,
    input logic                     d_en,
    input logic [AREG_IDX_WIDTH-1:0] d_areg,
    input logic                     d_fp,
    input logic                     s1_en,
    input logic                     s2_en,
    input logic                     s2_fp,
    input logic [CSR_IDX_WIDTH-1:0] c_idx
  );
    dis_dec_t d;
    logic     is_jump;
    d.cls          = dis_classify(t, a_op, f_cls);
    d.is_csr_like  = dis_is_csr_like(t);
    d.is_wfi       = (t == INST_WFI);
    d.is_amo_lr    = (a_op == AMO_LR);
    d.is_amo_rmw   = d.cls.is_amo && !d.is_amo_lr && !d.cls.is_amo_sc;
    d.is_plain_st  = (t == INST_STORE);
    d.has_int      = d.cls.to_int && !m_elim;
    case (t)
      INST_MUL:          d.int_op = UOP_MUL;
      INST_DIV:          d.int_op = UOP_DIV;
      INST_CSR:          d.int_op = UOP_CSR;
      INST_FENCE:        d.int_op = UOP_FENCE;
      INST_ECALL:        d.int_op = UOP_ECALL;
      INST_MRET:         d.int_op = UOP_MRET;
      INST_SRET:         d.int_op = UOP_SRET;
      INST_SFENCE_VMA:   d.int_op = UOP_SFENCE_VMA;
      INST_FENCE_I:      d.int_op = UOP_FENCE_I;
      INST_EBREAK:       d.int_op = UOP_EBREAK;
      INST_WFI:          d.int_op = UOP_WFI;
      INST_WRS_NTO:      d.int_op = UOP_ADD;
      INST_SFENCE_INVAL: d.int_op = UOP_FENCE;
      INST_FPOP:         d.int_op = UOP_I2F;
      default:           d.int_op = UOP_ADD;
    endcase
    d.int_fixed_q0 = (d.int_op == UOP_CSR) || (d.int_op == UOP_DIV);
    d.int_fixed_q1 = (d.int_op == UOP_I2F);
    d.is_int_steer = d.has_int && !d.int_fixed_q0 && !d.int_fixed_q1;
    is_jump        = (t == INST_JAL) || (t == INST_JALR);
    d.br_op        = is_jump ? UOP_JUMP : UOP_BR;
    d.br_src1_en   = is_jump ? (t == INST_JALR) : s1_en;
    d.br_src2_en   = is_jump ? 1'b0 : s2_en;
    case (f_cls)
      FPC_FDIV: d.fp_op = UOP_FDIV;
      FPC_MISC: d.fp_op = UOP_FMISC;
      default:  d.fp_op = UOP_FMA;
    endcase
    d.dest_written = d_en && ((d_areg != '0) || d_fp) && !m_elim;
    d.busy_set_en  = d_en && !m_elim;
    d.fs_need      = (t == INST_FPOP) ||
                     (t == INST_LOAD && d_fp) ||
                     (t == INST_STORE && s2_fp) ||
                     (t == INST_CSR && c_idx >= CSR_IDX_WIDTH'(1) && c_idx <= CSR_IDX_WIDTH'(3));
    d.expect_mask  = '0;
    if (d.has_int || d.cls.to_br || d.cls.is_load || d.cls.to_fp) d.expect_mask = d.expect_mask | CPLT_G0;
    if (d.cls.is_store) d.expect_mask = d.expect_mask | CPLT_G1;
    if (d.cls.is_store) d.expect_mask = d.expect_mask | CPLT_G2;
    if (d.cls.is_amo && !d.is_amo_lr) d.expect_mask = CPLT_G0 | CPLT_G2;
    return d;
  endfunction

  always_comb begin
    dis_dec_t dec_raw;
    itype_raw     = inst_type_e'(inst_type_in);
    fp_mem_fs_off = csr2rob_fs_off &&
                    (((itype_raw == INST_LOAD)  && dest_fp) ||
                     ((itype_raw == INST_STORE) && src2_fp));
    itype_i       = fp_mem_fs_off ? INST_NOP : itype_raw;
    dest_en_i     = fp_mem_fs_off ? 1'b0 : dest_en;
    src1_en_i     = fp_mem_fs_off ? 1'b0 : src1_en;
    src2_en_i     = fp_mem_fs_off ? 1'b0 : src2_en;
    dest_fp_i     = fp_mem_fs_off ? 1'b0 : dest_fp;
    src2_fp_i     = fp_mem_fs_off ? 1'b0 : src2_fp;

    // DUT: exact dispatch.sv H5c parallel dis_predecode + 1-gate override
    dec_raw = dis_predecode(
      itype_raw, amo_op, fp_cls, me_elim, dest_en, dest_areg, dest_fp,
      src1_en, src2_en, src2_fp, csr_idx
    );
    dut_dec              = dec_raw;
    dut_dec.cls.is_load  = dec_raw.cls.is_load  && !fp_mem_fs_off;
    dut_dec.cls.is_store = dec_raw.cls.is_store && !fp_mem_fs_off;
    dut_dec.cls.to_int   = dec_raw.cls.to_int   ||  fp_mem_fs_off;
    dut_dec.is_plain_st  = dec_raw.is_plain_st  && !fp_mem_fs_off;
    dut_dec.has_int      = (dec_raw.cls.to_int  ||  fp_mem_fs_off) && !me_elim;
    dut_dec.is_int_steer = (dec_raw.is_int_steer || (fp_mem_fs_off && !me_elim));
    dut_dec.br_src1_en   = dec_raw.br_src1_en   && !fp_mem_fs_off;
    dut_dec.br_src2_en   = dec_raw.br_src2_en   && !fp_mem_fs_off;
    dut_dec.dest_written = dec_raw.dest_written && !fp_mem_fs_off;
    dut_dec.busy_set_en  = dec_raw.busy_set_en  && !fp_mem_fs_off;
    dut_dec.fs_need      = dec_raw.fs_need      && !fp_mem_fs_off;
    dut_dec.expect_mask  = fp_mem_fs_off ? (me_elim ? '0 : CPLT_G0) : dec_raw.expect_mask;

    // Golden pre-H5c
    ref_dec = ref_dis_predecode(
      itype_i, amo_op, fp_cls, me_elim, dest_en_i, dest_areg, dest_fp_i,
      src1_en_i, src2_en_i, src2_fp_i, csr_idx
    );
  end

  assign assume_ok = 1'b1;
  assign trigger   = (dut_dec != ref_dec);
endmodule

`default_nettype wire
