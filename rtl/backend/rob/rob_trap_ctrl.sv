// Ref: back-end/Rob.cpp  class Rob  (comb_commit single-commit tail: flush / exception / ecall / mret / ... broadcast)
`default_nettype none

module rob_trap_ctrl
  import ttg_cfg_pkg::*;
  import rob_pkg::*;
  import dis_pkg::INST_CSR, dis_pkg::INST_EBREAK, dis_pkg::INST_ECALL, dis_pkg::INST_FENCE_I, dis_pkg::INST_MRET,
         dis_pkg::INST_SFENCE_VMA, dis_pkg::INST_SRET;
(
  input  logic              flush_act,          // single_commit && (rob_is_flush_inst(head) || interrupt_fire)
  input  logic              interrupt_fire,
  input  logic              head_priv_illegal,  // D01/D02/D05/D07: ROB-head priv/RO/TVM/TSR violation
  input  rob_entry_t        single_uop,         // the head entry (slot 0 of the commit window)
  input  logic [ROB_XLEN-1:0]   ftq_resp_pc,        // ftq_rob_pc_resp.resp[0].pc, pc of the committing instruction
  input  logic [ROB_XLEN-1:0]   oldest_trap_val,    // oldest pf_load/pf_store faulting vaddr
  input  logic [31:0]           head_inst_word,     // 32-bit instruction word of head entry (from ROB inst SRAM)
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
  output logic              illegal_inst,
  output logic              breakpoint,         // ebreak as a breakpoint exception (cause 3, mtval = pc)
  output logic              flush_self,         // memory-order violator: refetch from own pc without committing
  output logic              rob2csr_commit,
  output logic [ROB_XLEN-1:0]   trap_val,
  output logic [ROB_XLEN-1:0]   pc                  // meaningful only while flush
);

  // priority order of the C++ if / else-if chain (index 0 wins)
  localparam int SEL_INT = 0, SEL_ECALL = 1, SEL_MRET = 2, SEL_SRET = 3, SEL_PF_STORE = 4, SEL_PF_LOAD = 5;
  localparam int SEL_PF_INST = 6, SEL_ILLEGAL = 7, SEL_CSR = 8, SEL_SFENCE = 9, SEL_FENCE_I = 10;
  localparam int SEL_BP = 11, SEL_FLUSH_SELF = 12, SEL_NUM = 13;

  logic [SEL_NUM-1:0]  cand, raw_sel, sel;
  /* verilator lint_off UNUSEDSIGNAL */
  logic                sel_any;  // waiver: the flush is flush_act; whether a cause bit is set is not needed
  /* verilator lint_on UNUSEDSIGNAL */
  logic                sel_bp_cond;
  logic [ROB_XLEN-1:0] ftq_pc_p2;
  logic [3:0]          tv_sel;
  logic [ROB_XLEN-1:0] tv_cand [4];

  // Ref: Rob::comb_commit (single_is_flush gate, then the cause chain; ebreak raises a breakpoint (OpenSBI's
  // semihosting probe needs it), wfi only flushes or nothing)
  always_comb begin
    sel_bp_cond          = single_uop.itype == INST_EBREAK;
    cand[SEL_INT]        = interrupt_fire;
    cand[SEL_ECALL]      = single_uop.itype == INST_ECALL;
    cand[SEL_MRET]       = (single_uop.itype == INST_MRET) && !head_priv_illegal;
    cand[SEL_SRET]       = (single_uop.itype == INST_SRET) && !head_priv_illegal;
    cand[SEL_PF_STORE]   = single_uop.pf_store;
    cand[SEL_PF_LOAD]    = single_uop.pf_load;
    cand[SEL_PF_INST]    = single_uop.pf_inst;
    cand[SEL_ILLEGAL]    = single_uop.illegal_inst || head_priv_illegal;
    cand[SEL_CSR]        = (single_uop.itype == INST_CSR) && !head_priv_illegal;
    cand[SEL_SFENCE]     = (single_uop.itype == INST_SFENCE_VMA) && !head_priv_illegal;
    cand[SEL_FENCE_I]    = single_uop.itype == INST_FENCE_I;
    cand[SEL_BP]         = sel_bp_cond;
    cand[SEL_FLUSH_SELF] = single_uop.flush_self;
  end

  // Priority-encode candidates in parallel with flush_act, then gate the one-hot winner.
  ttg_first_set #(.N(SEL_NUM)) u_cause (.req(cand), .onehot(raw_sel), .any(sel_any));
  assign sel = raw_sel & {SEL_NUM{flush_act}};

  // Precompute ftq_resp_pc + 2 in parallel and select trap_val via a flat 4:1 one-hot mux.
  assign ftq_pc_p2  = ftq_resp_pc + ROB_XLEN'(2);
  assign tv_cand[0] = ftq_pc_p2;
  assign tv_cand[1] = ftq_resp_pc;
  assign tv_cand[2] = {{(ROB_XLEN-32){1'b0}}, head_inst_word};
  assign tv_cand[3] = oldest_trap_val;

  always_comb begin
    tv_sel[0] = sel[SEL_PF_INST] &&  single_uop.pf_inst_hi;
    tv_sel[1] = (sel[SEL_PF_INST] && !single_uop.pf_inst_hi) || sel[SEL_BP];
    tv_sel[2] = sel[SEL_ILLEGAL];
    tv_sel[3] = !(sel[SEL_PF_INST] || sel[SEL_BP] || sel[SEL_ILLEGAL]);
  end

  ttg_onehot_mux #(.N(4), .W(ROB_XLEN)) u_trap_val_mux (.sel(tv_sel), .data(tv_cand), .out(trap_val));

  always_comb begin
    flush            = flush_act;
    exception        = flush_act && (rob_is_exception(single_uop) || head_priv_illegal
                                     || interrupt_fire || sel_bp_cond);
    ecall            = sel[SEL_ECALL];
    mret             = sel[SEL_MRET];
    sret             = sel[SEL_SRET];
    page_fault_store = sel[SEL_PF_STORE];
    page_fault_load  = sel[SEL_PF_LOAD];
    page_fault_inst  = sel[SEL_PF_INST];
    illegal_inst     = sel[SEL_ILLEGAL];
    breakpoint       = sel[SEL_BP];
    flush_self       = sel[SEL_FLUSH_SELF];
    rob2csr_commit   = sel[SEL_CSR];
    fence            = sel[SEL_SFENCE];
    fence_i          = sel[SEL_FENCE_I];
    pc               = ftq_resp_pc;
  end


endmodule

`default_nettype wire
