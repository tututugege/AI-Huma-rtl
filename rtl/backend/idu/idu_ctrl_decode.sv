// Ref: back-end/Idu.cpp  class Idu::decode (control part: type / enables / func3 / areg fields)
`default_nettype none

// Instruction -> control word. The opcode/funct fields are first classified into ONE mutually exclusive class
// (one-hot, NCLS bits); every control bit is then a lookup in a constant table indexed by that class (AND-OR mux).
// The C++ `switch (opcode)` + nested if/else chains become: class one-hot (below) + ROM (further below).
module idu_ctrl_decode (
  input  logic [31:0] inst,
  input  logic [1:0]  privilege,         // current committed privilege: 0=U, 1=S, 3=M
  input  logic        mstatus_tvm,       // mstatus.TVM (bit 20): trap S-mode satp / sfence.vma
  input  logic        mstatus_tsr,       // mstatus.TSR (bit 22): trap S-mode sret
  output logic [4:0]  uop_type,
  output logic        dest_en,
  output logic        src1_en,
  output logic        src2_en,
  output logic        src1_is_pc,
  output logic        src2_is_imm,
  output logic        is_atomic,
  output logic [2:0]  func3,
  output logic [5:0]  dest_areg,
  output logic [5:0]  src1_areg,
  output logic [5:0]  src2_areg,
  output logic        illegal_inst,
  output logic        is_branch,
  output logic [6:0]  imm_sel            // one-hot (or none): U, J, I, B, S, CSR-rs1-field, FP-rs2-field
);

  // ---- InstType encoding (Ref: back-end/include/types.h enum InstType) ----
  localparam logic [4:0] T_NOP = 5'd0, T_JAL = 5'd1, T_JALR = 5'd2, T_ADD = 5'd3, T_BR = 5'd4, T_LOAD = 5'd5,
                         T_STORE = 5'd6, T_CSR = 5'd7, T_FENCE = 5'd8, T_ECALL = 5'd9, T_EBREAK = 5'd10,
                         T_WFI = 5'd11, T_SFENCE_VMA = 5'd12, T_FENCE_I = 5'd13, T_MRET = 5'd14,
                         T_SRET = 5'd15, T_MUL = 5'd16, T_DIV = 5'd17, T_AMO = 5'd18, T_FP = 5'd19;

  // ---- major opcodes (Ref: include/RISCV.h enum_number_opcode) ----
  localparam logic [6:0] OPC_LUI = 7'b0110111, OPC_AUIPC = 7'b0010111, OPC_JAL = 7'b1101111,
                         OPC_JALR = 7'b1100111, OPC_BRANCH = 7'b1100011, OPC_LOAD = 7'b0000011,
                         OPC_STORE = 7'b0100011, OPC_OPIMM = 7'b0010011, OPC_OP = 7'b0110011,
                         OPC_FENCE = 7'b0001111, OPC_SYSTEM = 7'b1110011, OPC_AMO = 7'b0101111,
                         OPC_FP = 7'b1010011;

  // exact encodings (Ref: include/RISCV.h INST_*)
  localparam logic [31:0] INST_ECALL = 32'h00000073, INST_EBREAK = 32'h00100073, INST_MRET = 32'h30200073,
                          INST_SRET = 32'h10200073, INST_WFI = 32'h10500073;
  localparam logic [4:0] AMO_LR = 5'b00010, AMO_SC = 5'b00011;   // funct7[6:2]

  // CSR addresses implemented by the CSR file (21 core + 10 standard RO-0 + 4 machine counters = 35 entries)
  localparam int NUM_KNOWN_CSR = 35;
  localparam logic [11:0] KNOWN_CSR [NUM_KNOWN_CSR] = '{
    12'h305, 12'h341, 12'h342, 12'h304, 12'h344, 12'h343, 12'h340, 12'h300, 12'h303, 12'h302, 12'h141,
    12'h105, 12'h142, 12'h140, 12'h143, 12'h100, 12'h104, 12'h144, 12'h180, 12'hf14, 12'h301,
    12'hf11, 12'hf12, 12'hf13, 12'hf15, 12'h310, 12'h30a, 12'h31a, 12'h10a, 12'h306, 12'h106,
    12'hb00, 12'hb80, 12'hb02, 12'hb82};
  // fflags / frm / fcsr: executed by the function model, no timing effect here; every other CSR outside KNOWN_CSR traps
  localparam logic [11:0] CSR_FFLAGS = 12'h001, CSR_FCSR = 12'h003;

  // ---- classes (index into the one-hot `cls` and into ROM) ----
  localparam int CLS_LUI = 0, CLS_AUIPC = 1, CLS_JAL = 2, CLS_JALR = 3, CLS_BR = 4, CLS_LOAD = 5, CLS_STORE = 6,
                 CLS_OPIMM = 7, CLS_OP_ALU = 8, CLS_OP_MUL = 9, CLS_OP_DIV = 10, CLS_FENCE = 11, CLS_FENCE_I = 12,
                 CLS_CSR = 13, CLS_CSR_NOP = 14, CLS_ECALL = 15, CLS_EBREAK = 16, CLS_MRET = 17, CLS_WFI = 18,
                 CLS_SRET = 19, CLS_SFENCE = 20, CLS_SYS_NOP = 21, CLS_AMO = 22, CLS_AMO_LR = 23, CLS_FP = 24,
                 CLS_FP_UNARY = 25, CLS_ILLEGAL = 26, NCLS = 27;

  // ---- ROM word: {type[4:0], dest_en, src1_en, src2_en, src1_is_pc, src2_is_imm, is_atomic, func3_zero,
  //                  src1_areg_zero, illegal, is_branch, imm_sel[6:0]} ----
  localparam int ROMW = 22;
  localparam logic [6:0] IMM_NONE = 7'b0000000, IMM_U = 7'b0000001, IMM_J = 7'b0000010, IMM_I = 7'b0000100,
                         IMM_B = 7'b0001000, IMM_S = 7'b0010000, IMM_CSR = 7'b0100000, IMM_RS2 = 7'b1000000;

  //                                   type  dst s1 s2 s1pc s2imm atom f3z s1z ill br   imm
  function automatic logic [ROMW-1:0] row(input logic [4:0] ty, input logic dst, input logic s1,
      input logic s2, input logic s1pc, input logic s2imm, input logic atom, input logic f3z,
      input logic s1z, input logic ill, input logic br, input logic [6:0] imm);
    return {ty, dst, s1, s2, s1pc, s2imm, atom, f3z, s1z, ill, br, imm};
  endfunction

  localparam logic [ROMW-1:0] ROM [NCLS] = '{
    CLS_LUI:      row(T_ADD,        1, 1, 0, 0, 1, 0, 1, 1, 0, 0, IMM_U),
    CLS_AUIPC:    row(T_ADD,        1, 0, 0, 1, 1, 0, 1, 0, 0, 0, IMM_U),
    CLS_JAL:      row(T_JAL,        1, 0, 0, 1, 1, 0, 1, 0, 0, 0, IMM_J),
    CLS_JALR:     row(T_JALR,       1, 1, 0, 1, 1, 0, 1, 0, 0, 1, IMM_I),
    CLS_BR:       row(T_BR,         0, 1, 1, 0, 1, 0, 0, 0, 0, 1, IMM_B),
    CLS_LOAD:     row(T_LOAD,       1, 1, 0, 0, 1, 0, 0, 0, 0, 0, IMM_I),
    CLS_STORE:    row(T_STORE,      0, 1, 1, 0, 1, 0, 0, 0, 0, 0, IMM_S),
    CLS_OPIMM:    row(T_ADD,        1, 1, 0, 0, 1, 0, 0, 0, 0, 0, IMM_I),
    CLS_OP_ALU:   row(T_ADD,        1, 1, 1, 0, 0, 0, 0, 0, 0, 0, IMM_NONE),
    CLS_OP_MUL:   row(T_MUL,        1, 1, 1, 0, 0, 0, 0, 0, 0, 0, IMM_NONE),
    CLS_OP_DIV:   row(T_DIV,        1, 1, 1, 0, 0, 0, 0, 0, 0, 0, IMM_NONE),
    CLS_FENCE:    row(T_FENCE,      0, 0, 0, 0, 1, 0, 0, 0, 0, 0, IMM_NONE),
    CLS_FENCE_I:  row(T_FENCE_I,    0, 0, 0, 0, 1, 0, 0, 0, 0, 0, IMM_NONE),
    CLS_CSR:      row(T_CSR,        1, 1, 1, 0, 1, 0, 0, 0, 0, 0, IMM_CSR),
    CLS_CSR_NOP:  row(T_NOP,        0, 0, 0, 0, 1, 0, 0, 0, 0, 0, IMM_NONE),
    CLS_ECALL:    row(T_ECALL,      0, 0, 0, 0, 1, 0, 0, 0, 0, 0, IMM_NONE),
    CLS_EBREAK:   row(T_EBREAK,     0, 0, 0, 0, 1, 0, 0, 0, 0, 0, IMM_NONE),
    CLS_MRET:     row(T_MRET,       0, 0, 0, 0, 1, 0, 0, 0, 0, 0, IMM_NONE),
    CLS_WFI:      row(T_WFI,        0, 0, 0, 0, 1, 0, 0, 0, 0, 0, IMM_NONE),
    CLS_SRET:     row(T_SRET,       0, 0, 0, 0, 1, 0, 0, 0, 0, 0, IMM_NONE),
    CLS_SFENCE:   row(T_SFENCE_VMA, 0, 1, 1, 0, 1, 0, 0, 0, 0, 0, IMM_NONE),
    CLS_SYS_NOP:  row(T_NOP,        0, 0, 0, 0, 1, 0, 0, 0, 1, 0, IMM_NONE),
    CLS_AMO:      row(T_AMO,        1, 1, 1, 0, 1, 1, 0, 0, 0, 0, IMM_NONE),
    CLS_AMO_LR:   row(T_AMO,        1, 1, 0, 0, 1, 1, 0, 0, 0, 0, IMM_NONE),
    CLS_FP:       row(T_FP,         1, 1, 1, 0, 0, 0, 0, 0, 0, 0, IMM_RS2),
    CLS_FP_UNARY: row(T_FP,         1, 1, 0, 0, 0, 0, 0, 0, 0, 0, IMM_RS2),
    CLS_ILLEGAL:  row(T_NOP,        0, 0, 0, 0, 1, 0, 0, 0, 1, 0, IMM_NONE)};

  // ---- instruction fields ----
  logic [6:0]  opcode;
  logic [2:0]  funct3;
  logic [6:0]  funct7;
  logic [4:0]  rd_idx, rs1_idx, rs2_idx;
  logic [11:0] imm12, csr_idx;
  logic [4:0]  amo_op;

  always_comb begin
    opcode  = inst[6:0];
    funct3  = inst[14:12];
    funct7  = inst[31:25];
    rd_idx  = inst[11:7];
    rs1_idx = inst[19:15];
    rs2_idx = inst[24:20];
    imm12   = inst[31:20];
    csr_idx = inst[31:20];
    amo_op  = inst[31:27];
  end

  logic op_system, fp_unary_f7;
  assign op_system   = (opcode == OPC_SYSTEM);
  assign fp_unary_f7 = (funct7 == 7'h60) | (funct7 == 7'h68) | (funct7 == 7'h2C) | (funct7 == 7'h70);  // no rs2 operand

  // ---- OP-IMM (0x13), OP (0x33), AMO (0x2F) sub-decode legality (G07) ----
  // Supported RV32 integer/bitmanip/atomic ISA: RV32IMAB (Zba/Zbb/Zbs) + Zbc + Zbkb(pack/packh).
  logic opimm_f1_ok, opimm_f5_ok, opimm_ok;
  logic op_alu_ok;
  logic amo_w_ok, amo_rmw_or_sc_ok;

  always_comb begin
    // 0x13 funct3=1: SLLI (f7=0x00), Zbs BSETI/BCLRI/BINVI (f7=0x14/0x24/0x34),
    //                Zbb unary CLZ/CTZ/CPOP/SEXT.B/SEXT.H (imm12=0x600/0x601/0x602/0x604/0x605)
    opimm_f1_ok = (funct7 == 7'h00) | (funct7 == 7'h14) | (funct7 == 7'h24) | (funct7 == 7'h34)
                | (imm12 == 12'h600) | (imm12 == 12'h601) | (imm12 == 12'h602)
                | (imm12 == 12'h604) | (imm12 == 12'h605);
    // 0x13 funct3=5: SRLI/SRAI (f7=0x00/0x20), Zbs BEXTI (f7=0x24), Zbb RORI (f7=0x30),
    //                Zbb ORC.B (imm12=0x287), Zbb REV8 (imm12=0x698, RV32)
    opimm_f5_ok = (funct7 == 7'h00) | (funct7 == 7'h20) | (funct7 == 7'h24) | (funct7 == 7'h30)
                | (imm12 == 12'h287) | (imm12 == 12'h698);
    // All other funct3 (ADDI/SLTI/SLTIU/XORI/ORI/ANDI) accept any 12-bit immediate
    opimm_ok    = ((funct3 != 3'b001) & (funct3 != 3'b101))
                | ((funct3 == 3'b001) & opimm_f1_ok)
                | ((funct3 == 3'b101) & opimm_f5_ok);

    // 0x33 non-M (funct7 != 7'h01): exact (funct7, funct3) set implemented by alu_decode
    op_alu_ok = 1'b0;
    case (funct7)
      7'h00:   op_alu_ok = 1'b1;                                                   // RV32I ALU (f3=0..7)
      7'h04:   op_alu_ok = (funct3 == 3'd4) | (funct3 == 3'd7);                    // Zbb/Zbkb PACK(ZEXT.H)/PACKH
      7'h05:   op_alu_ok = (funct3 != 3'd0);                                       // Zbc CLMUL*(1..3), Zbb MIN/MAX*
      7'h10:   op_alu_ok = (funct3 == 3'd2) | (funct3 == 3'd4) | (funct3 == 3'd6); // Zba SH1ADD/SH2ADD/SH3ADD
      7'h14:   op_alu_ok = (funct3 == 3'd1);                                       // Zbs BSET
      // RV32I SUB(0)/SRA(5), Zbb XNOR(4)/ORN(6)/ANDN(7)
      7'h20:   op_alu_ok = (funct3 == 3'd0) | (funct3 >= 3'd4);
      7'h24:   op_alu_ok = (funct3 == 3'd1) | (funct3 == 3'd5);                    // Zbs BCLR/BEXT
      7'h30:   op_alu_ok = (funct3 == 3'd1) | (funct3 == 3'd5);                    // Zbb ROL/ROR
      7'h34:   op_alu_ok = (funct3 == 3'd1);                                       // Zbs BINV
      default: op_alu_ok = 1'b0;
    endcase

    // 0x2F RV32A: funct3 must be 3'b010 (.W); amo_op must be one of the 11 standard RV32A ops; LR.W requires rs2 == 0
    amo_w_ok         = (funct3 == 3'b010);
    amo_rmw_or_sc_ok = 1'b0;
    case (amo_op)
      5'b00000, // AMOADD.W
      5'b00001, // AMOSWAP.W
      5'b00011, // SC.W
      5'b00100, // AMOXOR.W
      5'b01000, // AMOOR.W
      5'b01100, // AMOAND.W
      5'b10000, // AMOMIN.W
      5'b10100, // AMOMAX.W
      5'b11000, // AMOMINU.W
      5'b11100: amo_rmw_or_sc_ok = 1'b1; // AMOMAXU.W
      default:  amo_rmw_or_sc_ok = 1'b0;
    endcase
  end

  // ---- SYSTEM opcode sub-decode ----
  logic [NUM_KNOWN_CSR-1:0] csr_hit;
  logic csr_known, csr_form, csr_imm_form, sys_csr, sys_csr_ok, sys_plain, csr_illegal;
  logic csr_ro_illegal, csr_priv_illegal, csr_tvm_illegal;
  logic is_ecall, is_ebreak, is_mret, is_wfi, is_sret, is_sfence;
  logic mret_ok, sret_ok, sfence_ok;

  for (genvar c = 0; c < NUM_KNOWN_CSR; c++) begin : g_csr_hit
    assign csr_hit[c] = (csr_idx == KNOWN_CSR[c]);
  end

  assign csr_known        = |csr_hit;
  assign csr_form         = funct3[0] | funct3[1];                 // csrrw/s/c(i); funct3 = 000/100 is non-CSR
  assign csr_imm_form     = funct3[2] & csr_form;                  // csrrwi/si/ci
  assign csr_illegal      = (csr_idx < CSR_FFLAGS) | (csr_idx > CSR_FCSR);  // CSR_NOP holds unknown CSRs
  assign sys_csr          = op_system & csr_form;
  assign csr_ro_illegal   = (csr_idx[11:10] == 2'b11) & ((funct3[1:0] == 2'b01) | (rs1_idx != 5'd0));
  assign csr_priv_illegal = (privilege < csr_idx[9:8]);
  assign csr_tvm_illegal  = (privilege == 2'd1) & mstatus_tvm & (csr_idx == 12'h180);
  assign sys_csr_ok       = sys_csr & ~(csr_ro_illegal | csr_priv_illegal | csr_tvm_illegal);
  assign sys_plain        = op_system & ~csr_form;
  assign is_ecall         = (inst == INST_ECALL);
  assign is_ebreak        = (inst == INST_EBREAK);
  assign is_mret          = (inst == INST_MRET);
  assign is_wfi           = (inst == INST_WFI);
  assign is_sret          = (inst == INST_SRET);
  assign is_sfence        = (funct7 == 7'b0001001) & (funct3 == 3'b000) & (rd_idx == 5'd0);
  assign mret_ok          = is_mret & (privilege == 2'd3);
  assign sret_ok          = is_sret & ((privilege == 2'd3) | ((privilege == 2'd1) & ~mstatus_tsr));
  assign sfence_ok        = is_sfence & ((privilege == 2'd3) | ((privilege == 2'd1) & ~mstatus_tvm));

  // ---- class one-hot (mutually exclusive by construction; SYSTEM encodings differ in funct7/imm) ----
  logic [NCLS-1:0] cls;

  assign cls[CLS_LUI]      = (opcode == OPC_LUI);
  assign cls[CLS_AUIPC]    = (opcode == OPC_AUIPC);
  assign cls[CLS_JAL]      = (opcode == OPC_JAL);
  assign cls[CLS_JALR]     = (opcode == OPC_JALR) & (funct3 == 3'b000);
  assign cls[CLS_BR]       = (opcode == OPC_BRANCH) & (funct3[2:1] != 2'b01);
  assign cls[CLS_LOAD]     = (opcode == OPC_LOAD) &
                             ((funct3 == 3'b000) | (funct3 == 3'b001) | (funct3 == 3'b010) |
                              (funct3 == 3'b100) | (funct3 == 3'b101));
  assign cls[CLS_STORE]    = (opcode == OPC_STORE) &
                             ((funct3 == 3'b000) | (funct3 == 3'b001) | (funct3 == 3'b010));
  assign cls[CLS_OPIMM]    = (opcode == OPC_OPIMM) & opimm_ok;
  assign cls[CLS_OP_ALU]   = (opcode == OPC_OP) & op_alu_ok;
  assign cls[CLS_OP_MUL]   = (opcode == OPC_OP) & (funct7 == 7'd1) & ~funct3[2];
  assign cls[CLS_OP_DIV]   = (opcode == OPC_OP) & (funct7 == 7'd1) & funct3[2];
  assign cls[CLS_FENCE]    = (opcode == OPC_FENCE) & (funct3 == 3'b000);
  assign cls[CLS_FENCE_I]  = (opcode == OPC_FENCE) & (funct3 == 3'b001);
  assign cls[CLS_CSR]      = sys_csr_ok & csr_known;
  assign cls[CLS_CSR_NOP]  = sys_csr_ok & ~csr_known;
  assign cls[CLS_ECALL]    = sys_plain & is_ecall;
  assign cls[CLS_EBREAK]   = sys_plain & is_ebreak;
  assign cls[CLS_MRET]     = sys_plain & mret_ok;
  assign cls[CLS_WFI]      = sys_plain & is_wfi;
  assign cls[CLS_SRET]     = sys_plain & sret_ok;
  assign cls[CLS_SFENCE]   = sys_plain & sfence_ok;
  assign cls[CLS_SYS_NOP]  = sys_plain & ~(is_ecall | is_ebreak | mret_ok | is_wfi | sret_ok | sfence_ok);
  assign cls[CLS_AMO]      = (opcode == OPC_AMO) & amo_w_ok & amo_rmw_or_sc_ok;
  assign cls[CLS_AMO_LR]   = (opcode == OPC_AMO) & amo_w_ok & (amo_op == AMO_LR) & (rs2_idx == 5'd0);
  assign cls[CLS_FP_UNARY] = (opcode == OPC_FP) & fp_unary_f7;
  assign cls[CLS_FP]       = (opcode == OPC_FP) & ~fp_unary_f7;
  assign cls[CLS_ILLEGAL]  = ~|cls[NCLS-2:0];   // opcode or sub-encoding not listed above

  // ---- table lookup ----
  logic [ROMW-1:0] rom_word;
  logic rom_dest_en, rom_src2_en, rom_src2_is_imm, rom_func3_zero, rom_src1_zero, rom_illegal;

  ttg_onehot_mux #(.N(NCLS), .W(ROMW)) u_rom_mux (.sel(cls), .data(ROM), .out(rom_word));

  // ---- outputs (Ref: tail of Idu::decode: AMO rd==0 rename, dest_areg==0 kills dest_en, load/store flags) ----
  logic amo_rd_x0_rename;

  always_comb begin
    {uop_type, rom_dest_en, src1_en, rom_src2_en, src1_is_pc, rom_src2_is_imm, is_atomic, rom_func3_zero,
     rom_src1_zero, rom_illegal, is_branch, imm_sel} = rom_word;
    // SYSTEM opcode overrides src2_is_imm with "CSR immediate form" and masks src2_en of csrrwi/si/ci
    src2_is_imm = op_system ? csr_imm_form : rom_src2_is_imm;
    src2_en     = rom_src2_en & ~(op_system & csr_imm_form);
    func3       = rom_func3_zero ? 3'd0 : funct3;
    // AMO (not LR/SC) with rd == x0 writes pseudo areg 32 (keeps dest_en); everything else keeps rd
    amo_rd_x0_rename = cls[CLS_AMO] & (rd_idx == 5'd0) & (amo_op != AMO_SC);
    dest_areg    = amo_rd_x0_rename ? 6'd32 : {1'b0, rd_idx};
    dest_en      = rom_dest_en & (dest_areg != 6'd0);
    src1_areg    = rom_src1_zero ? 6'd0 : {1'b0, rs1_idx};
    src2_areg    = {1'b0, rs2_idx};
    illegal_inst = rom_illegal | (cls[CLS_CSR_NOP] & csr_illegal);
  end

endmodule

`default_nettype wire
