// Ref: back-end/Exu/include/Fu.h  BruUnit
`default_nettype none

// Branch unit: condition, target, taken/mispredict verdict against the FTQ prediction, and link value (pc + ilen)
// for single-uop JAL/JALR. The BRU shares Ports 4 & 5 with ALU and only sees UOP_BR / UOP_JUMP (OP_MASK_BR).
// Note (D08): main fixes RVC_ENABLE=1 (IALIGN=16), so 2-byte aligned branch/jump targets are always legal (no cause=0).
module bru
  import exu_fu_pkg::*;
  import ttg_cfg_pkg::*;
(
  input  logic [dis_pkg::UOP_TYPE_W-1:0] op,
  input  logic [2:0]      func3,
  input  logic            src1_en,
  input  logic [XLEN_BITS-1:0]     src1_rdata,
  input  logic [XLEN_BITS-1:0]     src2_rdata,
  input  logic [XLEN_BITS-1:0]     pc,
  input  logic [31:0]     imm,
  input  logic            ftq_pred_taken,
  input  logic            ftq_is_rvc,
  input  logic [XLEN_BITS-1:0]     ftq_next_pc,
  output logic            br_taken,
  output logic            mispred,
  output logic [XLEN_BITS-1:0]     diag_val,
  output logic [XLEN_BITS-1:0]     result
);

  logic        is_br, is_jump, cond_eq, cond_lt_s, cond_lt_u, cond_taken;
  logic [XLEN_BITS-1:0] pc_plus4, target, imm_x;
  // pc_plus4: the next sequential pc (pc + 4, or pc + 2 for a compressed instruction)
  assign imm_x = XLEN_BITS'($signed(imm));

  // Ref: BruUnit::impl_compute  (condition of a conditional branch)
  always_comb begin
    is_br     = (op == dis_pkg::UOP_BR);
    is_jump   = (op == dis_pkg::UOP_JUMP);
    cond_eq   = (src1_rdata == src2_rdata);
    cond_lt_s = $signed(src1_rdata) < $signed(src2_rdata);  // BLT/BGE compare as signed
    cond_lt_u = src1_rdata < src2_rdata;
    case (func3)
      3'b000:  cond_taken = cond_eq;
      3'b001:  cond_taken = !cond_eq;
      3'b100:  cond_taken = cond_lt_s;
      3'b101:  cond_taken = !cond_lt_s;
      3'b110:  cond_taken = cond_lt_u;
      3'b111:  cond_taken = !cond_lt_u;
      default: cond_taken = 1'b1;   // func3 = 2/3 are not branch encodings; the C++ keeps its initial "taken"
    endcase
  end

  // Ref: BruUnit::impl_compute  (target, taken, verdict)
  always_comb begin
    pc_plus4 = pc + (ftq_is_rvc ? XLEN_BITS'(2) : XLEN_BITS'(4));
    // JALR (src1_en) targets (rs1 + imm) with bit 0 cleared; JAL and conditional branches are pc-relative
    target   = (is_jump && src1_en) ? ((src1_rdata + imm_x) & ~XLEN_BITS'(1)) : (pc + imm_x);
    br_taken = is_jump || (is_br && cond_taken);
    diag_val = br_taken ? target : pc_plus4;
    result   = is_jump ? pc_plus4 : '0;
    // correct prediction = predicted taken to the right target, or predicted not-taken and not taken
    mispred  = br_taken ? !(ftq_pred_taken && (ftq_next_pc == target)) : ftq_pred_taken;
  end

endmodule

`default_nettype wire
