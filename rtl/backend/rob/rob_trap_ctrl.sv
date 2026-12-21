// Ref: back-end/Rob.cpp  class Rob  (comb_commit single-commit tail: flush / exception / ecall / mret / ... broadcast)
`default_nettype none

module rob_trap_ctrl
  import ttg_cfg_pkg::*;
  import rob_pkg::*;
(
  input  logic              single_commit,
  input  logic              interrupt_fire,
  input  rob_entry_t        single_uop,         // first valid slot of the head line
  input  logic [XLEN-1:0]   ftq_resp_pc,        // ftq_rob_pc_resp.resp[0].pc, pc of the committing instruction
  output logic              flush,
  output logic              exception,
  output logic              mret,
  output logic              sret,
  output logic              ecall,
  output logic              fence,
  output logic              fence_i,
  output logic              page_fault_inst,
  output logic              page_fault_load,
  output logic              page_fault_store,
  output logic              misaligned_inst,
  output logic              misaligned_load,
  output logic              misaligned_store,
  output logic              illegal_inst,
  output logic              breakpoint,         // ebreak as a breakpoint exception (only with TTG_EBREAK_TRAP)
  output logic              rob2csr_commit,
  output logic              trap_val_valid,     // trap_val is meaningful (page fault / illegal instruction)
  output logic [XLEN-1:0]   trap_val,
  output logic [XLEN-1:0]   pc                  // meaningful only while flush
);

  // priority order of the C++ if / else-if chain (index 0 wins)
  localparam int SEL_INT = 0, SEL_ECALL = 1, SEL_MRET = 2, SEL_SRET = 3;
  localparam int SEL_MA_STORE = 4, SEL_MA_LOAD = 5, SEL_PF_STORE = 6, SEL_PF_LOAD = 7;
  localparam int SEL_PF_INST = 8, SEL_ILLEGAL = 9, SEL_MA_INST = 10, SEL_CSR = 11;
  localparam int SEL_SFENCE = 12, SEL_FENCE_I = 13, SEL_BP = 14, SEL_NUM = 15;

  logic [SEL_NUM-1:0] cand, sel;
  /* verilator lint_off UNUSEDSIGNAL */
  logic               sel_any;  // ebreak (legacy mode) flushes without a cause bit, so `any` carries no information
  /* verilator lint_on UNUSEDSIGNAL */
  logic               u_flush, flush_act, sel_bp_cond;

  // Ref: Rob::comb_commit (single_is_flush gate, then the cause chain; ebreak / wfi only flush or nothing)
  always_comb begin
    u_flush   = rob_is_flush_inst(single_uop);
    sel_bp_cond = EBREAK_TRAP && single_uop.itype == ITYPE_EBREAK;
    flush_act = single_commit && (u_flush || interrupt_fire);
    cand[SEL_INT]      = interrupt_fire;
    cand[SEL_ECALL]    = single_uop.itype == ITYPE_ECALL;
    cand[SEL_MRET]     = single_uop.itype == ITYPE_MRET;
    cand[SEL_SRET]     = single_uop.itype == ITYPE_SRET;
    cand[SEL_MA_STORE] = single_uop.ma_store;
    cand[SEL_MA_LOAD]  = single_uop.ma_load;
    cand[SEL_PF_STORE] = single_uop.pf_store;
    cand[SEL_PF_LOAD]  = single_uop.pf_load;
    cand[SEL_PF_INST]  = single_uop.pf_inst;
    cand[SEL_ILLEGAL]  = single_uop.illegal_inst;
    cand[SEL_MA_INST]  = single_uop.ma_inst;
    cand[SEL_CSR]      = single_uop.itype == ITYPE_CSR;
    cand[SEL_SFENCE]   = single_uop.itype == ITYPE_SFENCE_VMA;
    cand[SEL_FENCE_I]  = single_uop.itype == ITYPE_FENCE_I;
    cand[SEL_BP]       = sel_bp_cond;
  end

  ttg_first_set #(.N(SEL_NUM)) u_cause (.req(cand & {SEL_NUM{flush_act}}), .onehot(sel), .any(sel_any));

  always_comb begin
    flush            = flush_act;
    exception        = flush_act && (rob_is_exception(single_uop) || interrupt_fire || sel_bp_cond);
    ecall            = sel[SEL_ECALL];
    mret             = sel[SEL_MRET];
    sret             = sel[SEL_SRET];
    page_fault_store = sel[SEL_PF_STORE];
    page_fault_load  = sel[SEL_PF_LOAD];
    page_fault_inst  = sel[SEL_PF_INST];
    misaligned_store = sel[SEL_MA_STORE];
    misaligned_load  = sel[SEL_MA_LOAD];
    misaligned_inst  = sel[SEL_MA_INST];
    illegal_inst     = sel[SEL_ILLEGAL];
    breakpoint       = sel[SEL_BP];
    rob2csr_commit   = sel[SEL_CSR];
    fence            = sel[SEL_SFENCE];
    fence_i          = sel[SEL_FENCE_I];
    trap_val_valid   = sel[SEL_PF_STORE] || sel[SEL_PF_LOAD] || sel[SEL_PF_INST] ||
                       sel[SEL_MA_STORE] || sel[SEL_MA_LOAD] || sel[SEL_MA_INST] ||
                       sel[SEL_ILLEGAL] || sel[SEL_BP];
    trap_val         = (sel[SEL_PF_INST] || sel[SEL_BP]) ? ftq_resp_pc : single_uop.diag_val;
    pc               = ftq_resp_pc;
  end


endmodule

`default_nettype wire
