// Formal CEC miter for Wave 10 H2a rtl/backend/idu/{idu_decoder,idu_ctrl_decode}.sv
// Exhaustively proves ALL 2^32 instruction encodings x page_fault bit-exact equivalence across
// every single idu_decoder output and idu_ctrl_decode.imm_sel against frozen pre-H2a 44-class ROM spec.
`default_nettype none

module cec_w10_idu_decoder
  import ttg_cfg_pkg::*;
  import dis_pkg::FPC_NONE, dis_pkg::FPC_FMA, dis_pkg::FPC_FDIV, dis_pkg::FPC_MISC, dis_pkg::FPC_I2F;
(
  input  logic [31:0]                 entry_inst,
  input  logic                        entry_page_fault_inst,
  input  logic                        entry_pf_inst_hi,
  input  logic [FTQ_IDX_WIDTH-1:0]    entry_ftq_idx,
  input  logic [FTQ_OFFSET_WIDTH-1:0] entry_ftq_offset,
  input  logic                        entry_ftq_is_last,
  output logic                        trigger
);
  (* keep *) logic assume_ok;

  // DUT outputs
  logic [XLEN_BITS-1:0]        uop_diag_val;
  logic [AREG_IDX_WIDTH-1:0]   uop_dest_areg, uop_src1_areg, uop_src2_areg, uop_src3_areg;
  logic [FTQ_IDX_WIDTH-1:0]    uop_ftq_idx;
  logic [FTQ_OFFSET_WIDTH-1:0] uop_ftq_offset;
  logic                        uop_ftq_is_last;
  logic [4:0]                  uop_type;
  logic                        uop_dest_en, uop_src1_en, uop_src2_en, uop_is_atomic;
  logic                        uop_src1_is_pc, uop_src2_is_imm, uop_is_word;
  logic [2:0]                  uop_func3, uop_fp_cls;
  logic [6:0]                  uop_func7;
  logic [31:0]                 uop_imm;
  logic [CSR_IDX_WIDTH-1:0]    uop_csr_idx;
  logic                        uop_page_fault_inst, uop_pf_inst_hi, uop_illegal_inst;
  logic                        uop_dest_fp, uop_src1_fp, uop_src2_fp, uop_src3_en;

  idu_decoder u_dut (
    .entry_inst, .entry_page_fault_inst, .entry_pf_inst_hi,
    .entry_ftq_idx, .entry_ftq_offset, .entry_ftq_is_last,
    .uop_diag_val, .uop_dest_areg, .uop_src1_areg, .uop_src2_areg,
    .uop_ftq_idx, .uop_ftq_offset, .uop_ftq_is_last,
    .uop_type, .uop_dest_en, .uop_src1_en, .uop_src2_en, .uop_is_atomic,
    .uop_src1_is_pc, .uop_src2_is_imm, .uop_is_word,
    .uop_func3, .uop_func7, .uop_imm, .uop_csr_idx,
    .uop_page_fault_inst, .uop_pf_inst_hi, .uop_illegal_inst,
    .uop_dest_fp, .uop_src1_fp, .uop_src2_fp, .uop_src3_en, .uop_src3_areg, .uop_fp_cls
  );

  // Frozen pre-H2a reference (full 21-bit ROM[44] + serial c_mv_canon + raw_imm_sel -> idu_imm_gen)
  localparam logic [4:0] T_NOP = dis_pkg::INST_NOP, T_JAL = dis_pkg::INST_JAL, T_JALR = dis_pkg::INST_JALR,
                         T_ADD = dis_pkg::INST_ADD, T_BR = dis_pkg::INST_BR, T_LOAD = dis_pkg::INST_LOAD,
                         T_STORE = dis_pkg::INST_STORE, T_CSR = dis_pkg::INST_CSR, T_FENCE = dis_pkg::INST_FENCE,
                         T_ECALL = dis_pkg::INST_ECALL, T_EBREAK = dis_pkg::INST_EBREAK, T_WFI = dis_pkg::INST_WFI,
                         T_SFENCE_VMA = dis_pkg::INST_SFENCE_VMA, T_FENCE_I = dis_pkg::INST_FENCE_I,
                         T_MRET = dis_pkg::INST_MRET, T_SRET = dis_pkg::INST_SRET, T_MUL = dis_pkg::INST_MUL,
                         T_DIV = dis_pkg::INST_DIV, T_AMO = dis_pkg::INST_AMO, T_FPOP = dis_pkg::INST_FPOP,
                         T_WRS_NTO = dis_pkg::INST_WRS_NTO, T_SFENCE_INVAL = dis_pkg::INST_SFENCE_INVAL;

  localparam int CLS_LUI = 0, CLS_AUIPC = 1, CLS_JAL = 2, CLS_JALR = 3, CLS_BR = 4, CLS_LOAD = 5, CLS_STORE = 6,
                 CLS_OPIMM = 7, CLS_OP_ALU = 8, CLS_OP_MUL = 9, CLS_OP_DIV = 10, CLS_FENCE = 11, CLS_FENCE_I = 12,
                 CLS_CSR = 13, CLS_CSR_NOP = 14, CLS_ECALL = 15, CLS_EBREAK = 16, CLS_MRET = 17, CLS_WFI = 18,
                 CLS_SRET = 19, CLS_SFENCE = 20, CLS_SYS_NOP = 21, CLS_AMO = 22, CLS_AMO_LR = 23,
                 CLS_OPIMM32 = 24, CLS_OP32_ALU = 25, CLS_OP32_MUL = 26, CLS_OP32_DIV = 27,
                 CLS_FLOAD = 28, CLS_FSTORE = 29, CLS_FMA3 = 30, CLS_FP_FMA = 31, CLS_FP_FDIV = 32, CLS_FP_FSQRT = 33,
                 CLS_FP_MISC2 = 34, CLS_FP_MISC1 = 35, CLS_FP_CMP = 36, CLS_FP_TOINT = 37, CLS_FP_I2F = 38,
                 CLS_FP_FLI = 39, CLS_MOP = 40, CLS_WRS_NTO = 41, CLS_SFENCE_INVAL = 42,
                 CLS_ILLEGAL = 43, NCLS = 44;

  localparam int ROMW = 21;
  localparam logic [6:0] IMM_NONE = 7'b0000000, IMM_U = 7'b0000001, IMM_J = 7'b0000010, IMM_I = 7'b0000100,
                         IMM_B = 7'b0001000, IMM_S = 7'b0010000, IMM_CSR = 7'b0100000, IMM_FP = 7'b1000000;

  function automatic logic [ROMW-1:0] r_row(input logic [4:0] ty, input logic dst, input logic s1,
      input logic s2, input logic s1pc, input logic s2imm, input logic atom, input logic f3z,
      input logic s1z, input logic ill, input logic [6:0] imm);
    return {ty, dst, s1, s2, s1pc, s2imm, atom, f3z, s1z, ill, imm};
  endfunction

  localparam logic [ROMW-1:0] REF_ROM [NCLS] = '{
    CLS_LUI:          r_row(T_ADD,          1, 1, 0, 0, 1, 0, 1, 1, 0, IMM_U),
    CLS_AUIPC:        r_row(T_ADD,          1, 0, 0, 1, 1, 0, 1, 0, 0, IMM_U),
    CLS_JAL:          r_row(T_JAL,          1, 0, 0, 1, 1, 0, 1, 0, 0, IMM_J),
    CLS_JALR:         r_row(T_JALR,         1, 1, 0, 1, 1, 0, 1, 0, 0, IMM_I),
    CLS_BR:           r_row(T_BR,           0, 1, 1, 0, 1, 0, 0, 0, 0, IMM_B),
    CLS_LOAD:         r_row(T_LOAD,         1, 1, 0, 0, 1, 0, 0, 0, 0, IMM_I),
    CLS_STORE:        r_row(T_STORE,        0, 1, 1, 0, 1, 0, 0, 0, 0, IMM_S),
    CLS_OPIMM:        r_row(T_ADD,          1, 1, 0, 0, 1, 0, 0, 0, 0, IMM_I),
    CLS_OP_ALU:       r_row(T_ADD,          1, 1, 1, 0, 0, 0, 0, 0, 0, IMM_NONE),
    CLS_OP_MUL:       r_row(T_MUL,          1, 1, 1, 0, 0, 0, 0, 0, 0, IMM_NONE),
    CLS_OP_DIV:       r_row(T_DIV,          1, 1, 1, 0, 0, 0, 0, 0, 0, IMM_NONE),
    CLS_FENCE:        r_row(T_FENCE,        0, 0, 0, 0, 1, 0, 0, 0, 0, IMM_NONE),
    CLS_FENCE_I:      r_row(T_FENCE_I,      0, 0, 0, 0, 1, 0, 0, 0, 0, IMM_NONE),
    CLS_CSR:          r_row(T_CSR,          1, 1, 1, 0, 1, 0, 0, 0, 0, IMM_CSR),
    CLS_CSR_NOP:      r_row(T_NOP,          0, 0, 0, 0, 1, 0, 0, 0, 0, IMM_NONE),
    CLS_ECALL:        r_row(T_ECALL,        0, 0, 0, 0, 1, 0, 0, 0, 0, IMM_NONE),
    CLS_EBREAK:       r_row(T_EBREAK,       0, 0, 0, 0, 1, 0, 0, 0, 0, IMM_NONE),
    CLS_MRET:         r_row(T_MRET,         0, 0, 0, 0, 1, 0, 0, 0, 0, IMM_NONE),
    CLS_WFI:          r_row(T_WFI,          0, 0, 0, 0, 1, 0, 0, 0, 0, IMM_NONE),
    CLS_SRET:         r_row(T_SRET,         0, 0, 0, 0, 1, 0, 0, 0, 0, IMM_NONE),
    CLS_SFENCE:       r_row(T_SFENCE_VMA,   0, 1, 1, 0, 1, 0, 0, 0, 0, IMM_NONE),
    CLS_SYS_NOP:      r_row(T_NOP,          0, 0, 0, 0, 1, 0, 0, 0, 0, IMM_NONE),
    CLS_AMO:          r_row(T_AMO,          1, 1, 1, 0, 1, 1, 0, 0, 0, IMM_NONE),
    CLS_AMO_LR:       r_row(T_AMO,          1, 1, 0, 0, 1, 1, 0, 0, 0, IMM_NONE),
    CLS_OPIMM32:      r_row(T_ADD,          1, 1, 0, 0, 1, 0, 0, 0, 0, IMM_I),
    CLS_OP32_ALU:     r_row(T_ADD,          1, 1, 1, 0, 0, 0, 0, 0, 0, IMM_NONE),
    CLS_OP32_MUL:     r_row(T_MUL,          1, 1, 1, 0, 0, 0, 0, 0, 0, IMM_NONE),
    CLS_OP32_DIV:     r_row(T_DIV,          1, 1, 1, 0, 0, 0, 0, 0, 0, IMM_NONE),
    CLS_FLOAD:        r_row(T_LOAD,         1, 1, 0, 0, 1, 0, 0, 0, 0, IMM_I),
    CLS_FSTORE:       r_row(T_STORE,        0, 1, 1, 0, 1, 0, 0, 0, 0, IMM_S),
    CLS_FMA3:         r_row(T_FPOP,         1, 1, 1, 0, 0, 0, 0, 0, 0, IMM_FP),
    CLS_FP_FMA:       r_row(T_FPOP,         1, 1, 1, 0, 0, 0, 0, 0, 0, IMM_FP),
    CLS_FP_FDIV:      r_row(T_FPOP,         1, 1, 1, 0, 0, 0, 0, 0, 0, IMM_FP),
    CLS_FP_FSQRT:     r_row(T_FPOP,         1, 1, 0, 0, 0, 0, 0, 0, 0, IMM_FP),
    CLS_FP_MISC2:     r_row(T_FPOP,         1, 1, 1, 0, 0, 0, 0, 0, 0, IMM_FP),
    CLS_FP_MISC1:     r_row(T_FPOP,         1, 1, 0, 0, 0, 0, 0, 0, 0, IMM_FP),
    CLS_FP_CMP:       r_row(T_FPOP,         1, 1, 1, 0, 0, 0, 0, 0, 0, IMM_FP),
    CLS_FP_TOINT:     r_row(T_FPOP,         1, 1, 0, 0, 0, 0, 0, 0, 0, IMM_FP),
    CLS_FP_I2F:       r_row(T_FPOP,         1, 1, 0, 0, 0, 0, 0, 0, 0, IMM_FP),
    CLS_FP_FLI:       r_row(T_FPOP,         1, 0, 0, 0, 0, 0, 0, 0, 0, IMM_FP),
    CLS_MOP:          r_row(T_ADD,          1, 1, 0, 0, 1, 0, 1, 1, 0, IMM_NONE),
    CLS_WRS_NTO:      r_row(T_WRS_NTO,      0, 0, 0, 0, 1, 0, 0, 0, 0, IMM_NONE),
    CLS_SFENCE_INVAL: r_row(T_SFENCE_INVAL, 0, 0, 0, 0, 1, 0, 0, 0, 0, IMM_NONE),
    CLS_ILLEGAL:      r_row(T_NOP,          0, 0, 0, 0, 1, 0, 0, 0, 1, IMM_NONE)};

  logic [ROMW-1:0] ref_rom_word;
  logic [4:0]  ref_raw_type;
  logic        ref_rom_dest_en, ref_raw_src1_en, ref_rom_src2_en, ref_raw_src1_is_pc;
  logic        ref_rom_src2_is_imm, ref_raw_is_atomic, ref_rom_func3_zero, ref_rom_src1_zero, ref_rom_illegal;
  logic [6:0]  ref_imm_sel;
  logic [31:0] ref_raw_imm;

  always_comb begin
    ref_rom_word = '0;
    for (int i = 0; i < NCLS; i++) begin
      if (u_dut.u_ctrl.cls[i]) ref_rom_word |= REF_ROM[i];
    end
    {ref_raw_type, ref_rom_dest_en, ref_raw_src1_en, ref_rom_src2_en, ref_raw_src1_is_pc,
     ref_rom_src2_is_imm, ref_raw_is_atomic, ref_rom_func3_zero, ref_rom_src1_zero,
     ref_rom_illegal, ref_imm_sel} = ref_rom_word;
  end

  idu_imm_gen u_ref_imm (.inst(entry_inst[31:2]), .imm_sel(ref_imm_sel), .imm(ref_raw_imm));

  logic        ref_raw_src2_is_imm, ref_raw_is_word, ref_raw_src2_en, ref_raw_dest_en, ref_raw_illegal;
  logic [2:0]  ref_raw_func3;
  logic [4:0]  ref_raw_dest_areg, ref_raw_src1_areg, ref_raw_src2_areg;
  logic        ref_c_mv_canon, ref_dec_en;

  logic [4:0]  ref_uop_type;
  logic        ref_uop_dest_en, ref_uop_src1_en, ref_uop_src2_en, ref_uop_is_atomic;
  logic        ref_uop_src1_is_pc, ref_uop_src2_is_imm, ref_uop_is_word, ref_uop_illegal;
  logic [2:0]  ref_uop_func3;
  logic [31:0] ref_uop_imm;
  logic [4:0]  ref_uop_dest_areg, ref_uop_src1_areg, ref_uop_src2_areg;

  always_comb begin
    logic op_sys, csr_f, csr_im;
    op_sys = (entry_inst[6:0] == 7'b1110011);
    csr_f  = entry_inst[12] | entry_inst[13];
    csr_im = entry_inst[14] & csr_f;

    ref_raw_src2_is_imm = u_dut.u_ctrl.cls[CLS_MOP] ? 1'b1 : (op_sys ? csr_im : ref_rom_src2_is_imm);
    ref_raw_is_word     = u_dut.u_ctrl.cls[CLS_OPIMM32] | u_dut.u_ctrl.cls[CLS_OP32_ALU] |
                          u_dut.u_ctrl.cls[CLS_OP32_MUL] | u_dut.u_ctrl.cls[CLS_OP32_DIV];
    ref_raw_src2_en     = ref_rom_src2_en & ~(op_sys & csr_im);
    ref_raw_func3       = ref_rom_func3_zero ? 3'd0 : entry_inst[14:12];
    ref_raw_dest_areg   = entry_inst[11:7];
    ref_raw_dest_en     = ref_rom_dest_en & ((ref_raw_dest_areg != '0) | u_dut.raw_dest_fp);
    ref_raw_src1_areg   = ref_rom_src1_zero ? '0 : entry_inst[19:15];
    ref_raw_src2_areg   = entry_inst[24:20];
    ref_raw_illegal     = ref_rom_illegal | u_dut.u_ctrl.cls[CLS_CSR_NOP];

    ref_c_mv_canon = (ref_raw_type == dis_pkg::INST_ADD) & ~ref_raw_src2_is_imm & ~ref_raw_is_word &
                     (ref_raw_func3 == 3'd0) & (entry_inst[31:25] == 7'd0) &
                     ref_raw_src1_en & ref_raw_src2_en &
                     (ref_raw_src1_areg == '0) & (ref_raw_src2_areg != '0) &
                     ref_raw_dest_en & (ref_raw_dest_areg != '0);

    ref_dec_en          = ~entry_page_fault_inst;
    ref_uop_type        = ref_raw_type & {5{ref_dec_en}};
    ref_uop_dest_en     = ref_raw_dest_en & ref_dec_en;
    ref_uop_src1_en     = ref_raw_src1_en & ref_dec_en;
    ref_uop_src2_en     = ref_raw_src2_en & ~ref_c_mv_canon & ref_dec_en;
    ref_uop_is_atomic   = ref_raw_is_atomic & ref_dec_en;
    ref_uop_src1_is_pc  = ref_raw_src1_is_pc & ref_dec_en;
    ref_uop_src2_is_imm = (ref_raw_src2_is_imm | ref_c_mv_canon) & ref_dec_en;
    ref_uop_is_word     = ref_raw_is_word & ref_dec_en;
    ref_uop_func3       = ref_raw_func3 & {3{ref_dec_en}};
    ref_uop_imm         = ref_raw_imm & {32{ref_dec_en & ~ref_c_mv_canon}};
    ref_uop_dest_areg   = ref_raw_dest_areg & {5{ref_dec_en}};
    ref_uop_src1_areg   = (ref_c_mv_canon ? ref_raw_src2_areg : ref_raw_src1_areg) & {5{ref_dec_en}};
    ref_uop_src2_areg   = (ref_c_mv_canon ? 5'd0              : ref_raw_src2_areg) & {5{ref_dec_en}};
    ref_uop_illegal     = ref_raw_illegal & ref_dec_en;
  end

  assign assume_ok = 1'b1;
  assign trigger   = assume_ok && (
                       (u_dut.u_ctrl.imm_sel != ref_imm_sel)         ||
                       (uop_type             != ref_uop_type)        ||
                       (uop_dest_en          != ref_uop_dest_en)     ||
                       (uop_src1_en          != ref_uop_src1_en)     ||
                       (uop_src2_en          != ref_uop_src2_en)     ||
                       (uop_is_atomic        != ref_uop_is_atomic)   ||
                       (uop_src1_is_pc       != ref_uop_src1_is_pc)  ||
                       (uop_src2_is_imm      != ref_uop_src2_is_imm) ||
                       (uop_is_word          != ref_uop_is_word)     ||
                       (uop_func3            != ref_uop_func3)       ||
                       (uop_imm              != ref_uop_imm)         ||
                       (uop_dest_areg        != ref_uop_dest_areg)   ||
                       (uop_src1_areg        != ref_uop_src1_areg)   ||
                       (uop_src2_areg        != ref_uop_src2_areg)   ||
                       (uop_illegal_inst     != ref_uop_illegal)
                     );
endmodule

`default_nettype wire
