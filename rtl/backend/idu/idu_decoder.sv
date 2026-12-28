// Ref: back-end/Idu.cpp  class Idu::decode + the per-slot part of Idu::comb_decode
`default_nettype none

// One decode lane: instruction-buffer entry -> uop fields (everything except valid).
// Uop fields are only consumed for a valid lane, so an invalid entry is simply decoded like any other word.
// A page-fault entry becomes a NOP uop carrying the faulting inst in diag_val.
module idu_decoder import ttg_cfg_pkg::*; (
  input  logic [31:0]                 entry_inst,
  input  logic                        entry_page_fault_inst,
  input  logic                        entry_pf_inst_hi,
  input  logic [FTQ_IDX_WIDTH-1:0]    entry_ftq_idx,
  input  logic [FTQ_OFFSET_WIDTH-1:0] entry_ftq_offset,
  input  logic                        entry_ftq_is_last,
  output logic [XLEN_BITS-1:0]                 uop_diag_val,
  output logic [AREG_IDX_WIDTH-1:0]   uop_dest_areg,
  output logic [AREG_IDX_WIDTH-1:0]   uop_src1_areg,
  output logic [AREG_IDX_WIDTH-1:0]   uop_src2_areg,
  output logic [FTQ_IDX_WIDTH-1:0]    uop_ftq_idx,
  output logic [FTQ_OFFSET_WIDTH-1:0] uop_ftq_offset,
  output logic                        uop_ftq_is_last,
  output logic [4:0]                  uop_type,
  output logic                        uop_dest_en,
  output logic                        uop_src1_en,
  output logic                        uop_src2_en,
  output logic                        uop_is_atomic,
  output logic                        uop_src1_is_pc,
  output logic                        uop_src2_is_imm,
  output logic                        uop_is_word,
  output logic [2:0]                  uop_func3,
  output logic [6:0]                  uop_func7,
  output logic [31:0]                 uop_imm,
  output logic [CSR_IDX_WIDTH-1:0]    uop_csr_idx,
  output logic                        uop_page_fault_inst,
  output logic                        uop_pf_inst_hi,
  output logic                        uop_illegal_inst,
  output logic                        uop_dest_fp,           // F/D domain bits
  output logic                        uop_src1_fp,
  output logic                        uop_src2_fp,
  output logic                        uop_src3_en,           // = src3_fp: fused multiply-add third source
  output logic [AREG_IDX_WIDTH-1:0]   uop_src3_areg,
  output logic [2:0]                  uop_fp_cls
);

  // raw decode of the instruction word, as if the entry were a normal valid instruction
  logic [4:0]  raw_type;
  logic        raw_dest_en, raw_src1_en, raw_src2_en, raw_src1_is_pc, raw_src2_is_imm, raw_is_word, raw_is_atomic;
  logic [2:0]  raw_func3;
  logic [AREG_IDX_WIDTH-1:0] raw_dest_areg, raw_src1_areg, raw_src2_areg;
  logic        raw_illegal_inst;
  logic [6:0]  raw_imm_sel;
  logic        raw_dest_fp, raw_src1_fp, raw_src2_fp, raw_src3_en;
  logic [4:0]  raw_src3_areg;
  logic [2:0]  raw_fp_cls;
  logic [31:0] raw_imm;
  logic        decoded_en;     // not a page fault: decoded fields reach the output (page fault -> NOP uop)
  logic        c_mv_canon;     // `add rd, x0, rs2` (incl. expanded `c.mv`) -> `addi rd, rs2, 0` for move elimination

  idu_ctrl_decode u_ctrl (
    .inst(entry_inst), .uop_type(raw_type), .dest_en(raw_dest_en), .src1_en(raw_src1_en), .src2_en(raw_src2_en),
    .src1_is_pc(raw_src1_is_pc), .src2_is_imm(raw_src2_is_imm), .is_word(raw_is_word), .is_atomic(raw_is_atomic),
    .func3(raw_func3),
    .dest_areg(raw_dest_areg), .src1_areg(raw_src1_areg), .src2_areg(raw_src2_areg),
    .illegal_inst(raw_illegal_inst), .imm_sel(raw_imm_sel),
    .dest_fp(raw_dest_fp), .src1_fp(raw_src1_fp), .src2_fp(raw_src2_fp), .src3_en(raw_src3_en),
    .src3_areg(raw_src3_areg), .fp_cls(raw_fp_cls)
  );

  // H2a: raw_imm_sel is driven directly off class bits (bypassing u_rom_mux & CLS_ILLEGAL) so each imm bit
  // only depends on the subset of formats that can drive it (e.g. imm[31:5] never waits for 39-CSR compare).
  idu_imm_gen u_imm (.inst(entry_inst[31:2]), .imm_sel(raw_imm_sel), .imm(raw_imm));

  // Ref: Idu::comb_decode (page_fault -> NOP with diag_val = inst ; else decode())
  // H2a: Canonicalize `add rd, x0, rs2` (including every expanded `c.mv rd, rs2`) into `addi rd, rs2, 0`
  // directly from raw entry_inst bits in parallel with u_ctrl (off 44-class u_rom_mux).
  assign c_mv_canon = (entry_inst[6:0]   == 7'b0110011) &
                      (entry_inst[14:12] == 3'd0)       &
                      (entry_inst[31:25] == 7'd0)       &
                      (entry_inst[19:15] == 5'd0)       &
                      (|entry_inst[24:20])              &
                      (|entry_inst[11:7]);

  always_comb begin
    decoded_en                  = ~entry_page_fault_inst;
    uop_diag_val                = XLEN_BITS'(entry_inst);
    uop_page_fault_inst         = entry_page_fault_inst;
    uop_pf_inst_hi              = entry_pf_inst_hi;
    uop_ftq_idx                 = entry_ftq_idx;
    uop_ftq_offset              = entry_ftq_offset;
    uop_ftq_is_last             = entry_ftq_is_last;
    uop_type                    = raw_type & {5{decoded_en}};
    uop_dest_en                 = raw_dest_en & decoded_en;
    uop_src1_en                 = raw_src1_en & decoded_en;
    uop_src2_en                 = raw_src2_en & ~c_mv_canon & decoded_en;
    uop_is_atomic               = raw_is_atomic & decoded_en;
    uop_src1_is_pc              = raw_src1_is_pc & decoded_en;
    uop_src2_is_imm             = (raw_src2_is_imm | c_mv_canon) & decoded_en;
    uop_is_word                 = raw_is_word & decoded_en;
    uop_func3                   = raw_func3 & {3{decoded_en}};
    uop_func7                   = entry_inst[31:25] & {7{decoded_en}};
    // OPC_OP (incl. c_mv_canon) always has raw_imm_sel == 0, so ~c_mv_canon is redundant here.
    uop_imm                     = raw_imm & {32{decoded_en}};
    uop_csr_idx                 = entry_inst[31:20] & {CSR_IDX_WIDTH{decoded_en}};
    uop_dest_areg               = raw_dest_areg & {AREG_IDX_WIDTH{decoded_en}};
    uop_src1_areg               = (c_mv_canon ? entry_inst[24:20] : raw_src1_areg) & {AREG_IDX_WIDTH{decoded_en}};
    uop_src2_areg               = (c_mv_canon ? '0                : raw_src2_areg) & {AREG_IDX_WIDTH{decoded_en}};
    uop_illegal_inst            = raw_illegal_inst & decoded_en;
    uop_dest_fp                 = raw_dest_fp & decoded_en;
    uop_src1_fp                 = raw_src1_fp & decoded_en;
    uop_src2_fp                 = raw_src2_fp & decoded_en;
    uop_src3_en                 = raw_src3_en & decoded_en;
    uop_src3_areg               = AREG_IDX_WIDTH'(raw_src3_areg) & {AREG_IDX_WIDTH{decoded_en & raw_src3_en}};
    uop_fp_cls                  = raw_fp_cls & {3{decoded_en}};
  end

endmodule

`default_nettype wire
