`default_nettype none
// Golden baseline (8bd7caf) ROB reference for side-by-side equivalence testing

// --- rtl/backend/rob/pkg/rob_pkg.sv ---
// Ref: back-end/Rob.cpp  class Rob  (types, constants and pure functions shared by the rob_* modules)


// waiver (reviewed): a package is linted standalone, where its constants and the whole-struct arguments of its
// classification functions look unused; every one of them is used by the rob_* modules.
/* verilator lint_off UNUSEDSIGNAL */
package rob_ref_pkg;
  import ttg_cfg_pkg::*;
  import dis_pkg::INST_CSR, dis_pkg::INST_EBREAK, dis_pkg::INST_ECALL, dis_pkg::INST_FENCE, dis_pkg::INST_FENCE_I,
         dis_pkg::INST_MRET, dis_pkg::INST_SFENCE_VMA, dis_pkg::INST_SRET, dis_pkg::INST_TYPE_W, dis_pkg::INST_WFI,
         dis_pkg::UOP_BR, dis_pkg::UOP_JUMP, dis_pkg::UOP_TYPE_W;

  // ---- widths that the reference model derives in C++ but ttg_cfg_pkg does not export ----
  localparam int ROB_LINE_IDX_W = $clog2(ROB_LINE_NUM);
  localparam int ROB_BANK_IDX_W = $clog2(ROB_BANK_NUM);
  localparam int CPLT_W = 3;  // ROB_CPLT_MASK_WIDTH: one completion bit per uop group G0/G1/G2
  localparam int ROB_XLEN = XLEN_BITS;

  // (InstType / UopType encodings and widths: dis_pkg inst_type_e / uop_op_e, INST_TYPE_W / UOP_TYPE_W)

  // ---- completion groups (ROB_CPLT_G0/1/2) ----
  localparam logic [CPLT_W-1:0] CPLT_G0 = CPLT_W'(1);
  localparam logic [CPLT_W-1:0] CPLT_G1 = CPLT_W'(2);
  localparam logic [CPLT_W-1:0] CPLT_G2 = CPLT_W'(4);

  // One ROB slot payload (slimmer than RobStoredInst: diag_val moved to FTQ + single oldest_trap reg,
  // imm/src1_areg compressed to 1b is_ret, func7 compressed to 1b is_amo_lr, rob_idx implicit from ENTRY_IDX).
  typedef struct packed {
    logic [AREG_IDX_WIDTH-1:0] dest_areg;
    logic                      dest_fp;     // F/D: FP destination (commit sets mstatus.FS dirty)
    logic                      dest_en;
    logic [FTQ_IDX_WIDTH-1:0]  ftq_idx;
    logic [FTQ_OFFSET_WIDTH-1:0] ftq_offset;
    logic                      ftq_is_last;
    logic                      br_taken;
    logic                      is_ret;      // jalr x0, 0(ra): pre-decoded for BPU commit training
    logic                      is_amo_lr;   // func7[6:2] == AMO_LR: pre-decoded for LSU STQ commit
    logic                      rob_flag;
    logic [STQ_IDX_WIDTH-1:0]  stq_idx;
    logic                      stq_flag;
    logic [CPLT_W-1:0]         pend_mask;  // completion groups still outstanding (expect_mask & ~cplt_mask)
    logic                      pf_inst;
    logic                      pf_inst_hi;
    logic                      pf_load;
    logic                      pf_store;
    logic                      illegal_inst;
    logic                      fs_need;     // F/D: needs mstatus.FS != Off (FP instruction, FP load / store, FP CSR)
    logic [4:0]                fflags;      // F/D: exception flags, accrued into fcsr at commit
    logic                      flush_self;  // memory-order violator: refetch from own pc without committing
    logic [INST_TYPE_W-1:0]    itype;
  } rob_entry_t;

  typedef struct packed {
    logic                     valid;
    logic [ROB_IDX_WIDTH-1:0] rob_idx;
    logic                     rob_flag;
  } rob_vio_t;

  localparam int ROB_ENTRY_W = $bits(rob_entry_t);

  // One EXU write-back port (ExuRobIO::ExuRobEntry).
  typedef struct packed {
    logic                     valid;
    logic [ROB_XLEN-1:0]      result;
    logic [ROB_IDX_WIDTH-1:0] rob_idx;
    logic                     br_taken;
    logic                     pf_inst;
    logic                     pf_load;
    logic                     pf_store;
    logic                     illegal;     // F/D: found illegal at execute (reserved encoding / rounding mode)
    logic [4:0]               fflags;
    logic                     fs_off;      // mstatus.FS == Off now (committed state)
    logic [UOP_TYPE_W-1:0]    op;
  } rob_wb_t;

  // What one write-back port does to the slot it addresses (precomputed per port, no 64-bit payload).
  typedef struct packed {
    logic                     valid;
    logic [ROB_IDX_WIDTH-1:0] rob_idx;
    logic [CPLT_W-1:0]        cplt_bit;
    logic                     pf_inst;
    logic                     pf_load;
    logic                     pf_store;
    logic                     sta_clr_load;  // STA port with fault: drop pf_load if the slot has pf_store (AMO)
    logic                     br_we;
    logic                     br_taken;
    logic                     illegal;
    logic [4:0]               fflags;
    logic                     fs_off;
  } rob_event_t;

  // ---- classification of a stored instruction (Rob.cpp anonymous namespace) ----
  function automatic logic rob_is_page_fault(input rob_entry_t e);
    return e.pf_inst | e.pf_load | e.pf_store;
  endfunction

  function automatic logic rob_is_exception(input rob_entry_t e);
    return rob_is_page_fault(e) | e.illegal_inst | (e.itype == INST_ECALL);
  endfunction

  function automatic logic rob_is_flush_inst(input rob_entry_t e);
    return (e.itype == INST_CSR) | (e.itype == INST_ECALL) | (e.itype == INST_MRET) | (e.itype == INST_SRET) |
           (e.itype == INST_SFENCE_VMA) | (e.itype == INST_FENCE_I) | (e.itype == INST_EBREAK) |
           rob_is_exception(e) | e.flush_self;
  endfunction

  function automatic logic rob_is_fence_inst(input rob_entry_t e);
    return (e.itype == INST_FENCE) | (e.itype == INST_FENCE_I) | (e.itype == INST_SFENCE_VMA);
  endfunction

  function automatic logic rob_is_wfi(input rob_entry_t e);
    return e.itype == INST_WFI;
  endfunction

  function automatic logic rob_is_complete(input rob_entry_t e);
    return e.pend_mask == '0;
  endfunction

  // ---- write-back channel -> completion group (rob_cplt_mask_from_issue_port, util.h) ----
  function automatic logic [CPLT_W-1:0] rob_port_cplt_bit(input int port);
    logic [CPLT_W-1:0] bit_g;
    bit_g = '0;
    if (port >= ROB_WB_ALU_BASE && port < ROB_WB_ALU_BASE + ALU_NUM)           bit_g = CPLT_G0;
    if (port >= ROB_WB_LD_BASE  && port < ROB_WB_LD_BASE  + LSU_LOAD_WB_WIDTH) bit_g = CPLT_G0;
    if (port >= ROB_WB_STA_BASE && port < ROB_WB_STA_BASE + LSU_STA_COUNT)     bit_g = CPLT_G1;
    if (port >= ROB_WB_STD_BASE && port < ROB_WB_STD_BASE + LSU_SDU_COUNT)     bit_g = CPLT_G2;
    if (port >= ROB_WB_FP_BASE)                                                 bit_g = CPLT_G0;   // F/D: like INT / LD
    return bit_g;
  endfunction

  // ---- Rob::comb_complete body for one port, split into "what the port does" (this) and "apply it" (below) ----
  function automatic rob_event_t rob_make_event(input rob_wb_t wb, input logic is_ld, input logic is_sta,
                                                input logic [CPLT_W-1:0] cplt_bit);
    rob_event_t ev;
    logic has_pf;
    logic is_br;
    logic mem_port;
    has_pf = wb.pf_inst | wb.pf_load | wb.pf_store;
    is_br = (wb.op == UOP_JUMP) | (wb.op == UOP_BR);
    mem_port = is_ld | is_sta;
    ev.valid = wb.valid;
    ev.rob_idx = wb.rob_idx;
    ev.cplt_bit = cplt_bit;
    ev.pf_inst = mem_port & wb.pf_inst;
    ev.pf_load = mem_port & wb.pf_load;
    ev.pf_store = mem_port & wb.pf_store;
    ev.sta_clr_load = is_sta & has_pf;
    ev.br_we = is_br;
    ev.br_taken = wb.br_taken;
    ev.illegal = wb.illegal;
    ev.fflags = wb.fflags;
    ev.fs_off = wb.fs_off;
    return ev;
  endfunction

  function automatic rob_entry_t rob_apply_event(input rob_entry_t cur, input rob_event_t ev);
    rob_entry_t nxt;
    nxt = cur;
    nxt.pend_mask = cur.pend_mask & ~ev.cplt_bit;
    nxt.pf_inst = cur.pf_inst | ev.pf_inst;
    nxt.pf_load = cur.pf_load | ev.pf_load;
    nxt.pf_store = cur.pf_store | ev.pf_store;
    // F/D: the FS = Off check is made when the instruction completes, against the committed mstatus (CSR writes and
    // traps flush the younger instructions, so a stale FS can only be seen by instructions that are discarded)
    nxt.illegal_inst = cur.illegal_inst | ev.illegal | (cur.fs_need & ev.fs_off);
    nxt.fflags = cur.fflags | ev.fflags;
    if (ev.sta_clr_load && nxt.pf_store) nxt.pf_load = 1'b0;
    if (ev.br_we) begin
      nxt.br_taken = ev.br_taken;
    end
    return nxt;
  endfunction

endpackage




// --- rtl/backend/rob/rob_wb_decode.sv ---
// Ref: back-end/Rob.cpp  class Rob  (comb_complete: per write-back port, which slot field is written how)


module rob_wb_decode_ref
  import ttg_cfg_pkg::*;
  import rob_ref_pkg::*;
(
  input  rob_wb_t    wb [ROB_WB_WIDTH],
  output rob_event_t wb_ev [ROB_WB_WIDTH]
);

  for (genvar p = 0; p < ROB_WB_WIDTH; p++) begin : g_port
    localparam bit IS_LD  = (p >= ROB_WB_LD_BASE)  && (p < ROB_WB_LD_BASE  + LSU_LOAD_WB_WIDTH);
    localparam bit IS_STA = (p >= ROB_WB_STA_BASE) && (p < ROB_WB_STA_BASE + LSU_STA_COUNT);
    assign wb_ev[p] = rob_make_event(wb[p], IS_LD, IS_STA, rob_port_cplt_bit(p));
  end

endmodule




// --- rtl/backend/rob/rob_entry.sv ---
// Ref: back-end/Rob.cpp  class Rob  (one slot of entry[bank][line]; next-state of entry_1 over comb_commit..comb_flush)


module rob_entry_ref
  import ttg_cfg_pkg::*;
  import rob_ref_pkg::*;
#(
  parameter int ENTRY_IDX = 0  // rob_idx of this slot = line * ROB_BANK_NUM + bank
) (
  input  logic       clk,
  input  logic       rst_n,
  input  logic       flush,            // Rob::comb_flush
  input  logic       fire_we,          // Rob::comb_fire writes this slot
  input  rob_entry_t fire_uop,
  input  logic       commit_clr,       // Rob::comb_commit retires this slot
  input  logic       branch_clr,       // Rob::comb_branch kills this slot (younger than the redirect point)
  input  logic       mark_last,        // Rob::comb_branch: this is the redirecting branch, set ftq_is_last
  input  rob_event_t wb_ev [ROB_WB_WIDTH],
  input  rob_vio_t   vio_req [LSU_STA_COUNT],
  output logic       entry_valid,
  output rob_entry_t entry_uop
);

  logic       valid_q, valid_d;
  rob_entry_t uop_q, uop_d;

  // Ref: Rob::comb_complete / comb_branch / comb_fire (uop payload, later stage overrides earlier stage)
  always_comb begin
    uop_d = uop_q;
    // write-backs are applied in ascending port order, like the for (i < ROB_WB_WIDTH) loop; no valid check on purpose
    for (int p = 0; p < ROB_WB_WIDTH; p++) begin
      if (wb_ev[p].valid && wb_ev[p].rob_idx == ROB_IDX_WIDTH'(ENTRY_IDX)) uop_d = rob_apply_event(uop_d, wb_ev[p]);
    end
    for (int v = 0; v < LSU_STA_COUNT; v++) begin
      if (vio_req[v].valid && valid_q && vio_req[v].rob_idx == ROB_IDX_WIDTH'(ENTRY_IDX) &&
          vio_req[v].rob_flag == uop_q.rob_flag)
        uop_d.flush_self = 1'b1;
    end
    if (mark_last) uop_d.ftq_is_last = 1'b1;
    if (fire_we) uop_d = fire_uop;
  end

  // Ref: Rob::comb_commit (clear) -> comb_branch (clear) -> comb_fire (set) -> comb_flush (clear): last writer wins
  always_comb begin
    valid_d = valid_q;
    if (commit_clr) valid_d = 1'b0;
    if (branch_clr) valid_d = 1'b0;
    if (fire_we) valid_d = 1'b1;
    if (flush) valid_d = 1'b0;
  end

  // Ref: Rob::seq
  always_ff @(posedge clk) begin
    if (!rst_n) begin
      valid_q <= 1'b0;
      uop_q   <= '0;
    end else begin
      valid_q <= valid_d;
      uop_q   <= uop_d;
    end
  end

  assign entry_valid = valid_q;
  assign entry_uop   = uop_q;

endmodule




// --- rtl/backend/rob/rob_trap_ctrl.sv ---
// Ref: back-end/Rob.cpp  class Rob  (comb_commit single-commit tail: flush / exception / ecall / mret / ... broadcast)


module rob_trap_ctrl_ref
  import ttg_cfg_pkg::*;
  import rob_ref_pkg::*;
  import dis_pkg::INST_CSR, dis_pkg::INST_EBREAK, dis_pkg::INST_ECALL, dis_pkg::INST_FENCE_I, dis_pkg::INST_MRET,
         dis_pkg::INST_SFENCE_VMA, dis_pkg::INST_SRET;
(
  input  logic              single_commit,
  input  logic              interrupt_fire,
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

  logic [SEL_NUM-1:0] cand, sel;
  /* verilator lint_off UNUSEDSIGNAL */
  logic               sel_any;  // waiver: the flush is flush_act; whether a cause bit is set is not needed
  /* verilator lint_on UNUSEDSIGNAL */
  logic               u_flush, flush_act, sel_bp_cond;

  // Ref: Rob::comb_commit (single_is_flush gate, then the cause chain; ebreak raises a breakpoint (OpenSBI's
  // semihosting probe needs it), wfi only flushes or nothing)
  always_comb begin
    u_flush   = rob_is_flush_inst(single_uop);
    sel_bp_cond = single_uop.itype == INST_EBREAK;
    flush_act = single_commit && (u_flush || interrupt_fire);
    cand[SEL_INT]      = interrupt_fire;
    cand[SEL_ECALL]    = single_uop.itype == INST_ECALL;
    cand[SEL_MRET]     = single_uop.itype == INST_MRET;
    cand[SEL_SRET]     = single_uop.itype == INST_SRET;
    cand[SEL_PF_STORE] = single_uop.pf_store;
    cand[SEL_PF_LOAD]  = single_uop.pf_load;
    cand[SEL_PF_INST]  = single_uop.pf_inst;
    cand[SEL_ILLEGAL]  = single_uop.illegal_inst;
    cand[SEL_CSR]      = single_uop.itype == INST_CSR;
    cand[SEL_SFENCE]   = single_uop.itype == INST_SFENCE_VMA;
    cand[SEL_FENCE_I]  = single_uop.itype == INST_FENCE_I;
    cand[SEL_BP]         = sel_bp_cond;
    cand[SEL_FLUSH_SELF] = single_uop.flush_self;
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
    illegal_inst     = sel[SEL_ILLEGAL];
    breakpoint       = sel[SEL_BP];
    flush_self       = sel[SEL_FLUSH_SELF];
    rob2csr_commit   = sel[SEL_CSR];
    fence            = sel[SEL_SFENCE];
    fence_i          = sel[SEL_FENCE_I];
    trap_val         = sel[SEL_PF_INST] ? (ftq_resp_pc + (single_uop.pf_inst_hi ? ROB_XLEN'(2) : ROB_XLEN'(0)))
                     : sel[SEL_BP]      ? ftq_resp_pc
                     : sel[SEL_ILLEGAL] ? {{(ROB_XLEN-32){1'b0}}, head_inst_word}
                                        : oldest_trap_val;
    pc               = ftq_resp_pc;
  end


endmodule




// --- rtl/backend/rob/rob_core.sv ---
// Ref: back-end/Rob.cpp  class Rob (compact ROB, EXP-028): comb_ready, comb_ftq_pc_req, comb_commit_compact,
//      comb_branch, comb_fire, comb_flush, seq


// Compact ROB (EXP-028).  Entries are allocated one after another: rob_idx is the ring position, entry e lives in
// bank e % 8, line e / 8 (the same storage as the line ROB); a dispatch group no longer takes a whole line.
// State: head entry, number of valid entries, wrap flag of the head.  The 8 oldest entries form the commit window:
// bank b holds window slot (b - head) mod 8 in line head_line or head_line + 1, rotated to the slot order.
// Commit: the head retires alone when it is a flush-type / fence / WFI instruction (or an interrupt is taken);
// otherwise the longest completed prefix of the window that holds no such instruction, cut by the BPU commit
// credits: the control-flow instructions may not exceed the free update-queue entries and the fetch-block ends may
// not exceed the free uBTB train-queue entries, both from the registered BPU occupancy minus what was committed
// last cycle (those commits reach the BPU queues this cycle).  The oldest entry is never held back by the credits.
// A mispredict keeps the entries up to the branch (the tail moves to the entry after it).
module rob_core_ref
  import ttg_cfg_pkg::*;
  import rob_ref_pkg::*;
  import dis_pkg::INST_BR, dis_pkg::INST_JAL, dis_pkg::INST_JALR;
  import ftq_ibuf_pkg::ftq_in_window;
(
  input  logic                       clk,
  input  logic                       rst_n,
  // inputs
  input  logic                       dec_mispred,
  input  logic                       ren_walking,      // Ren forward walk in progress (1R1W RenLog: pause commit)
  input  logic [ROB_IDX_WIDTH-1:0]   dec_redirect_rob_idx,
  input  logic                       interrupt_req,
  input  logic                       committed_store_pending,
  input  logic [FTQ_IDX_WIDTH-1:0]   ftq_head,         // oldest live FTQ index (8-bank commit window guard)
  input  logic [ROB_XLEN-1:0]            ftq_resp_pc,
  input  logic [ROB_BANK_NUM-1:0]    dis_fire,
  input  logic [ROB_IDX_WIDTH-1:0]   dis_rob_idx [ROB_BANK_NUM],
  input  logic [ROB_XLEN-1:0]        dis_trap_val [ROB_BANK_NUM],
  input  rob_entry_t                 dis_uop [ROB_BANK_NUM],
  input  rob_wb_t                    wb [ROB_WB_WIDTH],
  input  rob_vio_t                   vio_req [LSU_STA_COUNT],
  // rob2dis
  output logic                       rob2dis_stall,
  output logic                       rob2dis_empty,
  output logic                       rob2dis_ready,
  output logic [ROB_IDX_WIDTH-1:0]   rob2dis_enq_idx,  // tail entry (the first dispatched instruction goes here)
  output logic                       rob2dis_rob_flag,
  output logic [ROB_IDX_WIDTH:0]     rob2dis_free,     // free entries
  // rob2csr
  output logic                       rob2csr_commit,
  output logic                       rob2csr_interrupt_resp,
  // rob_commit (slot k = k-th oldest entry)
  output logic [ROB_BANK_NUM-1:0]    commit_valid,
  output logic [ROB_IDX_WIDTH-1:0]   commit_rob_idx [ROB_BANK_NUM],
  output rob_entry_t                 commit_uop [ROB_BANK_NUM],
  // rob_bcast
  output logic                       bcast_flush,
  output logic                       bcast_mret,
  output logic                       bcast_sret,
  output logic                       bcast_ecall,
  output logic                       bcast_breakpoint,
  output logic                       bcast_exception,
  output logic                       bcast_fence,
  output logic                       bcast_fence_i,
  output logic                       bcast_page_fault_inst,
  output logic                       bcast_page_fault_load,
  output logic                       bcast_page_fault_store,
  output logic                       bcast_illegal_inst,
  output logic                       bcast_interrupt,
  output logic                       bcast_flush_self,
  output logic [ROB_XLEN-1:0]            bcast_trap_val,
  output logic [ROB_XLEN-1:0]            bcast_pc,
  output logic [ROB_IDX_WIDTH-1:0]   bcast_head_rob_idx,
  output logic                       bcast_head_valid,
  output logic [ROB_IDX_WIDTH-1:0]   bcast_head_incomplete_rob_idx,
  output logic                       bcast_head_incomplete_valid,
  // ftq_pc_req
  output logic [FTQ_IDX_WIDTH-1:0]   ftq_req_ftq_idx,
  output logic [FTQ_OFFSET_WIDTH-1:0] ftq_req_ftq_offset
);

  localparam int NB    = ROB_BANK_NUM;
  localparam int NL    = ROB_LINE_NUM;
  localparam int IW    = ROB_IDX_WIDTH;
  localparam int BW    = ROB_BANK_IDX_W;
  localparam int LW    = ROB_LINE_IDX_W;
  localparam int SLOTW = 1 + ROB_ENTRY_W;
  localparam int CW    = $clog2(NB + 1);   // 0 .. 8

  // ---- state (independent wrap-bit head/tail tags; count_w derived as tail - head) ----
  logic [IW:0]   head_tag_q, tail_tag_q;
  logic [IW-1:0] head_w;
  logic          hflag_w;
  logic [IW:0]   count_w;
  assign {hflag_w, head_w} = head_tag_q;
  assign count_w           = tail_tag_q - head_tag_q;
  // registered views of the head (kept in step with head_w, so the read does not decode the pointer every cycle)
  logic [NL-1:0] rd_onehot_q [NB]; // one-hot line of bank b that holds a window slot
  logic [NB-1:0] hb_oh_q;          // one-hot head bank
  // unified oldest-trap tval register (pf_load / pf_store vaddr or illegal instruction word)
  logic          trap_v_q, trap_v_d;
  logic [IW-1:0] trap_idx_q, trap_idx_d;
  logic [ROB_XLEN-1:0] trap_val_q, trap_val_d;
  logic          head_inst_valid_q;   // ROB_INST_WORD SRAM read at head_w has settled
  // next state
  logic [IW:0]   head_tag_d, tail_tag_d;
  logic [IW-1:0] head_d;
  assign head_d = head_tag_d[IW-1:0];

  // ---- storage ----
  logic       slot_valid [NB][NL];
  rob_entry_t slot_uop   [NB][NL];
  logic [SLOTW-1:0] slot_bits [NB][NL];

  // ---- per-bank views ----
  logic [NB-1:0]   slot_sel  [NB];          // slot_sel[k][b]: window slot k is in bank b ((head + k) mod 8)
  logic [NB-1:0]   bank_clr;                // the window slot held by bank b retires this cycle
  logic [SLOTW-1:0] bank_bits [NB];
  // ---- commit window (slot order) ----
  logic [NB-1:0]   w_valid, w_in, w_complete, w_flush, w_fence, w_wfi;
  rob_entry_t      w_uop [NB];
  logic [SLOTW-1:0] w_bits [NB];
  // ---- decisions ----
  logic          nonempty, mispred_any, recover, flush_w;
  logic          h_alone, single_commit, interrupt_fire, group_go;
  logic [NB-1:0] ok, prefix;
  logic [CW-1:0] m_fire;
  // ---- enqueue ----
  logic [NB-1:0]   bank_we;
  rob_entry_t      bank_uop  [NB];
  logic [LW-1:0]   bank_line [NB];
  // ---- branch recovery ----
  logic [IW-1:0]   br_off;
  logic [IW:0]     keep;
  // ---- write-back events ----
  rob_event_t      wb_ev [ROB_WB_WIDTH];

  rob_wb_decode_ref u_wb_decode (.wb(wb), .wb_ev(wb_ev));

  assign nonempty    = count_w != '0;
  assign mispred_any = dec_mispred;
  assign recover     = dec_mispred && !flush_w;
  // ---- read: bank b holds window slot (b - head) mod 8, in the head line or the next one ----
  for (genvar b = 0; b < NB; b++) begin : g_rd
    ttg_onehot_mux #(.N(NL), .W(SLOTW)) u_rd_mux (.sel(rd_onehot_q[b]), .data(slot_bits[b]), .out(bank_bits[b]));
  end

  // rotate banks to window slots: slot k is bank (head + k) mod 8, i.e. bank b when the head bank is (b - k) mod 8
  for (genvar k = 0; k < NB; k++) begin : g_rot
    for (genvar b = 0; b < NB; b++) begin : g_sel
      assign slot_sel[k][b] = hb_oh_q[(b - k + NB) % NB];
    end
    ttg_onehot_mux #(.N(NB), .W(SLOTW)) u_rot (.sel(slot_sel[k]), .data(bank_bits), .out(w_bits[k]));
  end
  always_comb begin
    for (int b = 0; b < NB; b++) begin
      bank_clr[b] = 1'b0;
      for (int k = 0; k < NB; k++) bank_clr[b] = bank_clr[b] | (slot_sel[k][b] & commit_valid[k]);
    end
  end

  for (genvar k = 0; k < NB; k++) begin : g_win
    assign w_valid[k]    = w_bits[k][ROB_ENTRY_W];
    assign w_uop[k]      = w_bits[k][ROB_ENTRY_W-1:0];
    assign w_in[k]       = count_w > (IW+1)'(k);        // the slot holds a valid entry
    assign w_complete[k] = rob_is_complete(w_uop[k]);
    assign w_flush[k]    = rob_is_flush_inst(w_uop[k]);
    assign w_fence[k]    = rob_is_fence_inst(w_uop[k]);
    assign w_wfi[k]      = rob_is_wfi(w_uop[k]);
    assign commit_rob_idx[k] = head_w + IW'(k);
    assign commit_uop[k]     = w_uop[k];
  end

  // ---- commit (Rob::comb_commit_compact) ----
  always_comb begin
    h_alone = w_flush[0] | w_fence[0] | w_wfi[0];
    interrupt_fire = !mispred_any && !ren_walking && nonempty && interrupt_req;
    single_commit  = interrupt_fire ||
                     (!mispred_any && !ren_walking && nonempty && !interrupt_req && h_alone &&
                      (w_complete[0] || w_uop[0].flush_self) &&
                      !(w_fence[0] && committed_store_pending) &&
                      !(w_uop[0].illegal_inst && !head_inst_valid_q));
    group_go = !mispred_any && !ren_walking && nonempty && !interrupt_req && !h_alone;
    for (int k = 0; k < NB; k++) begin
      ok[k] = w_in[k] && w_complete[k] && !w_flush[k] && !w_fence[k] && !w_wfi[k];
      if (k > 0) begin
        if (!ftq_in_window(w_uop[k].ftq_idx, ftq_head)) ok[k] = 1'b0;
      end
    end
    for (int k = 0; k < NB; k++) prefix[k] = &(ok | ~(NB'((1 << (k + 1)) - 1)));
    commit_valid = single_commit ? NB'(1) : (group_go ? prefix : '0);
  end

  // ---- head information (Rob::comb_ready / comb_ftq_pc_req / comb_commit_compact) ----
  // the first window slot that holds an incomplete entry
  logic [NB-1:0] incpl_oh;
  logic [BW-1:0] incpl_k;
  ttg_first_set #(.N(NB)) u_incpl (.req(w_in & ~w_complete), .onehot(incpl_oh), .any(bcast_head_incomplete_valid));
  ttg_onehot_to_idx #(.N(NB), .IDXW(BW)) u_incpl_k (.onehot(incpl_oh), .idx(incpl_k));
  assign bcast_head_incomplete_rob_idx = bcast_head_incomplete_valid ? head_w + IW'(incpl_k) : '0;
  always_comb begin
    rob2dis_stall = |(w_in & w_flush);
    ftq_req_ftq_idx = w_uop[0].ftq_idx;
    ftq_req_ftq_offset = w_uop[0].ftq_offset;
    bcast_head_valid = nonempty;
    bcast_head_rob_idx = nonempty ? head_w : '0;
  end

  // ---- dispatch side (Rob::comb_commit_compact tail, comb_ready) ----
  logic [IW:0] tail_sum;
  assign tail_sum         = {1'b0, head_w} + count_w;
  assign rob2dis_enq_idx  = tail_sum[IW-1:0];
  assign rob2dis_rob_flag = hflag_w ^ tail_sum[IW];
  assign rob2dis_free     = (IW+1)'(ROB_NUM) - count_w;
  assign rob2dis_empty    = !nonempty;
  assign rob2dis_ready    = count_w != (IW+1)'(ROB_NUM);

  // ---- enqueue (Rob::comb_fire): Dispatch numbered the fired slots tail, tail+1, ...; bank b takes the slot
  // whose rob_idx falls in it (at most one: at most 8 consecutive entries) ----
  logic [31:0] bank_inst_word [NB];
  logic [31:0] bank_inst_rd   [NB];
  logic [31:0] head_inst_word;

  ttg_popcount #(.N(NB), .CW(CW)) u_m_fire (.bits(dis_fire & {NB{rob2dis_ready}}), .count(m_fire));
  always_comb begin
    for (int b = 0; b < NB; b++) begin
      bank_we[b]        = 1'b0;
      bank_uop[b]       = '0;
      bank_line[b]      = '0;
      bank_inst_word[b] = '0;
      for (int i = 0; i < NB; i++) begin
        if (dis_fire[i] && rob2dis_ready && dis_rob_idx[i][BW-1:0] == BW'(b)) begin
          bank_we[b]        = 1'b1;
          bank_uop[b]       = dis_uop[i];
          bank_line[b]      = dis_rob_idx[i][IW-1:BW];
          bank_inst_word[b] = dis_trap_val[i][31:0];
        end
      end
    end
  end

  // 8 x (32 x 32b) strict sync 1R1W SRAM storing 32-bit instruction words for illegal-instruction mtval
  // (covers decode-time, FS=Off, and execute-time FP illegal exceptions with 0 ROB entry FF overhead).
  for (genvar b = 0; b < NB; b++) begin : g_inst_sram
    ttg_sram_1r1w #(
      .DEPTH      (NL),
      .WIDTH      (32),
      .MASK_W     (1),
      .TAG        ("ROB_INST_WORD")
    ) u_inst_sram (
      .clk  (clk), .rst_n(rst_n), .rst_sw_addr('0),
      .re   (hb_oh_q[b]),
      .raddr(head_w[IW-1:BW]),
      .rdata(bank_inst_rd[b]),
      .we   (bank_we[b]),
      .waddr(bank_line[b]),
      .wdata(bank_inst_word[b]),
      .wmask(1'b1)
    );
  end
  assign head_inst_word = bank_inst_rd[head_w[BW-1:0]];

  // ---- branch recovery (Rob::comb_branch): keep the entries up to the branch ----
  assign br_off = dec_redirect_rob_idx - head_w;
  assign keep   = {1'b0, br_off} + (IW+1)'(1);

  // ---- storage ----
  for (genvar b = 0; b < NB; b++) begin : g_bank
    for (genvar l = 0; l < NL; l++) begin : g_line
      localparam int E = l * NB + b;
      logic [IW-1:0] off;
      logic          clr_commit, clr_branch, mark;
      assign off        = IW'(E) - head_w;
      // committed: window slot (b - head) mod 8 of the line that bank b reads
      assign clr_commit = bank_clr[b] && rd_onehot_q[b][l];
      assign clr_branch = recover && off > br_off;
      assign mark       = recover && dec_redirect_rob_idx == IW'(E);
      rob_entry_ref #(.ENTRY_IDX(E)) u_entry (
        .clk(clk), .rst_n(rst_n), .flush(flush_w),
        .fire_we(bank_we[b] && bank_line[b] == LW'(l)), .fire_uop(bank_uop[b]),
        .commit_clr(clr_commit), .branch_clr(clr_branch), .mark_last(mark),
        .wb_ev(wb_ev), .vio_req(vio_req), .entry_valid(slot_valid[b][l]), .entry_uop(slot_uop[b][l])
      );
      assign slot_bits[b][l] = {slot_valid[b][l], slot_uop[b][l]};
    end
  end

  // ---- oldest pf_load / pf_store faulting-vaddr tracker (3-level 12b key tournament + 8:1 payload mux) ----
  typedef struct packed {
    logic          v;
    logic [IW-1:0] off;
    logic [2:0]    src;
  } trap_key_t;

  function automatic trap_key_t pick_older_trap(input trap_key_t a, input trap_key_t b);
    if (!a.v)                return b;
    else if (!b.v)           return a;
    else if (b.off <= a.off) return b; // higher port (STA > LD > cur) wins ties (e.g. AMO pf_store over pf_load)
    else                     return a;
  endfunction

  logic [7:0]          trap_win_oh;
  logic [IW-1:0]       trap_cand_idx [8], trap_win_idx;
  logic [ROB_XLEN-1:0] trap_cand_val [8], trap_win_val;
  logic                trap_win_v;

  always_comb begin
    trap_key_t k0 [8];
    trap_key_t k1 [4];
    trap_key_t k2 [2];
    /* verilator lint_off UNUSEDSIGNAL */
    trap_key_t win;
    /* verilator lint_on UNUSEDSIGNAL */

    for (int k = 0; k < 8; k++) begin
      k0[k]            = '0;
      trap_cand_idx[k] = '0;
      trap_cand_val[k] = '0;
    end
    k0[0].v          = trap_v_q && !(recover && ((trap_idx_q - head_w) > br_off));
    k0[0].off        = trap_idx_q - head_w;
    k0[0].src        = 3'd0;
    trap_cand_idx[0] = trap_idx_q;
    trap_cand_val[0] = trap_val_q;

    for (int k = 0; k < LSU_LOAD_WB_WIDTH; k++) begin
      logic [IW-1:0] off_p;
      off_p = wb_ev[ROB_WB_LD_BASE + k].rob_idx - head_w;
      k0[1 + k].v          = wb_ev[ROB_WB_LD_BASE + k].valid &&
                             (wb_ev[ROB_WB_LD_BASE + k].pf_load || wb_ev[ROB_WB_LD_BASE + k].pf_store) &&
                             (!recover || (off_p <= br_off));
      k0[1 + k].off        = off_p;
      k0[1 + k].src        = 3'(1 + k);
      trap_cand_idx[1 + k] = wb_ev[ROB_WB_LD_BASE + k].rob_idx;
      trap_cand_val[1 + k] = wb[ROB_WB_LD_BASE + k].result;
    end
    for (int k = 0; k < LSU_STA_COUNT; k++) begin
      logic [IW-1:0] off_p;
      off_p = wb_ev[ROB_WB_STA_BASE + k].rob_idx - head_w;
      k0[1 + LSU_LOAD_WB_WIDTH + k].v          =
        wb_ev[ROB_WB_STA_BASE + k].valid &&
        (wb_ev[ROB_WB_STA_BASE + k].pf_load || wb_ev[ROB_WB_STA_BASE + k].pf_store) &&
        (!recover || (off_p <= br_off));
      k0[1 + LSU_LOAD_WB_WIDTH + k].off        = off_p;
      k0[1 + LSU_LOAD_WB_WIDTH + k].src        = 3'(1 + LSU_LOAD_WB_WIDTH + k);
      trap_cand_idx[1 + LSU_LOAD_WB_WIDTH + k] = wb_ev[ROB_WB_STA_BASE + k].rob_idx;
      trap_cand_val[1 + LSU_LOAD_WB_WIDTH + k] = wb[ROB_WB_STA_BASE + k].result;
    end

    for (int k = 0; k < 4; k++) k1[k] = pick_older_trap(k0[2*k], k0[2*k + 1]);
    for (int k = 0; k < 2; k++) k2[k] = pick_older_trap(k1[2*k], k1[2*k + 1]);
    win        = pick_older_trap(k2[0], k2[1]);
    trap_win_v = win.v;
    for (int k = 0; k < 8; k++) trap_win_oh[k] = (win.src == 3'(k));
  end

  ttg_onehot_mux #(.N(8), .W(IW))       u_trap_idx_mux (.sel(trap_win_oh), .data(trap_cand_idx), .out(trap_win_idx));
  ttg_onehot_mux #(.N(8), .W(ROB_XLEN)) u_trap_val_mux (.sel(trap_win_oh), .data(trap_cand_val), .out(trap_win_val));

  always_comb begin
    if (flush_w || !trap_win_v) begin
      trap_v_d   = 1'b0;
      trap_idx_d = '0;
      trap_val_d = '0;
    end else begin
      trap_v_d   = 1'b1;
      trap_idx_d = trap_win_idx;
      trap_val_d = trap_win_val;
    end
  end

  // ---- trap / flush of the single-retired head ----
  rob_trap_ctrl_ref u_trap (
    .single_commit(single_commit), .interrupt_fire(interrupt_fire),
    .single_uop(w_uop[0]), .ftq_resp_pc(ftq_resp_pc),
    .oldest_trap_val((trap_v_q && (trap_idx_q == head_w)) ? trap_val_q : '0),
    .head_inst_word(head_inst_word),
    .flush(flush_w), .exception(bcast_exception), .mret(bcast_mret), .sret(bcast_sret), .ecall(bcast_ecall),
    .fence(bcast_fence), .fence_i(bcast_fence_i),
    .page_fault_inst(bcast_page_fault_inst), .page_fault_load(bcast_page_fault_load),
    .page_fault_store(bcast_page_fault_store), .illegal_inst(bcast_illegal_inst), .breakpoint(bcast_breakpoint),
    .flush_self(bcast_flush_self),
    .rob2csr_commit(rob2csr_commit), .trap_val(bcast_trap_val), .pc(bcast_pc)
  );
  assign bcast_flush            = flush_w;
  assign bcast_interrupt        = interrupt_fire;
  assign rob2csr_interrupt_resp = interrupt_fire;

  // ---- next state (Rob::seq): flush > recovery > commit + enqueue.  commit_valid is a thermometer (a prefix), so the
  // committed count selects among precomputed head+j / (count+m_fire)-j candidates (no adder after commit_valid!) ----
  logic [NB:0] n_oh;
  logic [IW:0] tail_norm, tail_rec;
  logic [IW:0] head_cand [NB+1];
  logic [IW:0] head_sel;

  assign tail_norm = tail_tag_q + (IW+1)'(m_fire);
  assign tail_rec  = head_tag_q + keep + (IW+1)'(m_fire);
  for (genvar j = 0; j <= NB; j++) begin : g_next_cand
    assign head_cand[j] = head_tag_q + (IW+1)'(j);   // the flag flips when the head wraps
  end

  always_comb begin
    n_oh[0] = !commit_valid[0];
    for (int j = 1; j < NB; j++) n_oh[j] = commit_valid[j-1] & !commit_valid[j];
    n_oh[NB] = commit_valid[NB-1];
  end

  ttg_onehot_mux #(.N(NB + 1), .W(IW + 1)) u_head_sel (.sel(n_oh), .data(head_cand), .out(head_sel));

  always_comb begin
    if (flush_w) begin
      head_tag_d = '0;
      tail_tag_d = '0;
    end else begin
      head_tag_d = head_sel;
      tail_tag_d = recover ? tail_rec : tail_norm;
    end
  end

  // precompute each bank's next one-hot line directly from head_d (eliminates use_next_q fanout on read path)
  logic [NL-1:0] rd_onehot_d [NB];
  always_comb begin
    logic [LW-1:0] hl_d, nl_d;
    hl_d = head_d[IW-1:BW];
    nl_d = hl_d + LW'(1);
    for (int b = 0; b < NB; b++) begin
      logic [LW-1:0] bl_d;
      bl_d = (head_d[BW-1:0] > BW'(b)) ? nl_d : hl_d;
      for (int l = 0; l < NL; l++) rd_onehot_d[b][l] = (bl_d == LW'(l));
    end
  end

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      head_tag_q <= '0;
      tail_tag_q <= '0;
      for (int b = 0; b < NB; b++) rd_onehot_q[b] <= NL'(1);
      hb_oh_q    <= NB'(1);
      trap_v_q          <= 1'b0;
      trap_idx_q        <= '0;
      trap_val_q        <= '0;
      head_inst_valid_q <= 1'b0;
    end else begin
      head_tag_q        <= head_tag_d;
      tail_tag_q        <= tail_tag_d;
      for (int b = 0; b < NB; b++) rd_onehot_q[b] <= rd_onehot_d[b];
      for (int b = 0; b < NB; b++) hb_oh_q[b] <= head_d[BW-1:0] == BW'(b);
      trap_v_q          <= trap_v_d;
      trap_idx_q        <= trap_idx_d;
      trap_val_q        <= trap_val_d;
      head_inst_valid_q <= nonempty && !flush_w && !(|commit_valid);
    end
  end

`ifndef SYNTHESIS
  for (genvar b = 0; b < NB; b++) begin : g_sva_rd
    assert property (@(posedge clk) disable iff (!rst_n)
      rd_onehot_q[b] == (NL'(1) << (head_w[IW-1:BW] + LW'({1'b0, head_w[BW-1:0]} > (BW + 1)'(b)))));
  end
`endif

  // lint sink (Verilator ignores unused_* names): w_valid is the stored valid bit of the window slots; the window
  // position (w_in) is what the logic uses
  logic unused_ok;
  always_comb begin
    unused_ok = ^w_valid;
    for (int i = 0; i < NB; i++) unused_ok = unused_ok ^ (^dis_trap_val[i][ROB_XLEN-1:32]);
  end

endmodule




// --- rtl/backend/rob/rob.sv ---
// Ref: back-end/Rob.cpp  class Rob  (top level: adapts packed dis2rob / exu2rob structs to rob_core_ref)


module rob_ref
  import ttg_cfg_pkg::*;
  import rob_ref_pkg::*;
  import dis_pkg::dis_rob_uop_t;
  import exu_ctrl_pkg::xc_rob_wb_t, exu_ctrl_pkg::xc_vio_req_t;
(
  input  logic                      clk,
  input  logic                      rst_n,
  input  logic                      dec_bcast_mispred,
  input  logic                      ren2rob_walking,
  input  logic                      flush_pend,
  input  logic [ROB_IDX_WIDTH-1:0]  dec_bcast_redirect_rob_idx,
  input  logic                      csr2rob_interrupt_req,
  input  logic                      lsu2rob_committed_store_pending,
  input  logic [FTQ_IDX_WIDTH-1:0]  ftq_head,
  input  logic [XLEN_BITS-1:0]      ftq_rob_pc_resp_pc [1],
  input  logic [DECODE_WIDTH-1:0]   dis2rob_dis_fire,
  input  dis_rob_uop_t              dis2rob_uop [DECODE_WIDTH],
  input  xc_rob_wb_t                exu2rob     [ROB_WB_WIDTH],
  input  xc_vio_req_t               exu2rob_vio [LSU_STA_COUNT],
  input  logic                      csr2rob_fs_off,
  output logic                      rob2dis_stall,
  output logic                      rob2dis_empty,
  output logic                      rob2dis_ready,
  output logic [ROB_IDX_WIDTH-1:0]  rob2dis_enq_idx,
  output logic [ROB_IDX_WIDTH:0]    rob2dis_free,
  output logic                      rob2dis_rob_flag,
  output logic                      rob2csr_commit,
  output logic [4:0]                rob2csr_fflags,
  output logic                      rob2csr_fs_dirty,
  output logic                      rob2csr_interrupt_resp,
  output logic [COMMIT_WIDTH-1:0]   rob_commit_valid,
  output logic [5:0]                rob_commit_uop_dest_areg [COMMIT_WIDTH],
  output logic [COMMIT_WIDTH-1:0]   rob_commit_uop_dest_fp,
  output logic [5:0]                rob_commit_uop_ftq_idx [COMMIT_WIDTH],
  output logic [FTQ_OFFSET_WIDTH-1:0] rob_commit_uop_ftq_offset [COMMIT_WIDTH],
  output logic [COMMIT_WIDTH-1:0]   rob_commit_uop_ftq_is_last,
  output logic [COMMIT_WIDTH-1:0]   rob_commit_uop_br_taken,
  output logic [COMMIT_WIDTH-1:0]   rob_commit_uop_dest_en,
  output logic [6:0]                rob_commit_uop_func7 [COMMIT_WIDTH],
  output logic [ROB_IDX_WIDTH-1:0]  rob_commit_uop_rob_idx [COMMIT_WIDTH],
  output logic [COMMIT_WIDTH-1:0]   rob_commit_uop_rob_flag,
  output logic [5:0]                rob_commit_uop_stq_idx [COMMIT_WIDTH],
  output logic [COMMIT_WIDTH-1:0]   rob_commit_uop_stq_flag,
  output logic [COMMIT_WIDTH-1:0]   rob_commit_uop_page_fault_inst,
  output logic [COMMIT_WIDTH-1:0]   rob_commit_uop_page_fault_load,
  output logic [COMMIT_WIDTH-1:0]   rob_commit_uop_page_fault_store,
  output logic [COMMIT_WIDTH-1:0]   rob_commit_uop_illegal_inst,
  output logic [4:0]                rob_commit_uop_type [COMMIT_WIDTH],
  output logic [COMMIT_WIDTH-1:0]   commit_extra_is_ret,
  output logic                      rob_bcast_flush,
  output logic                      rob_bcast_mret,
  output logic                      rob_bcast_sret,
  output logic                      rob_bcast_ecall,
  output logic                      rob_bcast_breakpoint,
  output logic                      rob_bcast_exception,
  output logic                      rob_bcast_fence,
  output logic                      rob_bcast_fence_i,
  output logic                      rob_bcast_page_fault_inst,
  output logic                      rob_bcast_page_fault_load,
  output logic                      rob_bcast_page_fault_store,
  output logic                      rob_bcast_illegal_inst,
  output logic                      rob_bcast_interrupt,
  output logic                      rob_bcast_flush_self,
  output logic [XLEN_BITS-1:0]      rob_bcast_trap_val,
  output logic [XLEN_BITS-1:0]      rob_bcast_pc,
  output logic [ROB_IDX_WIDTH-1:0]  rob_bcast_head_rob_idx,
  output logic                      rob_bcast_head_valid,
  output logic [ROB_IDX_WIDTH-1:0]  rob_bcast_head_incomplete_rob_idx,
  output logic                      rob_bcast_head_incomplete_valid,
  output logic [5:0]                ftq_rob_pc_req_ftq_idx [1],
  output logic [FTQ_OFFSET_WIDTH-1:0] ftq_rob_pc_req_ftq_offset [1]
);

  rob_entry_t               dis_uop      [ROB_BANK_NUM];
  logic [ROB_IDX_WIDTH-1:0] dis_rob_idx  [ROB_BANK_NUM];
  logic [XLEN_BITS-1:0]     dis_trap_val [ROB_BANK_NUM];
  rob_wb_t                  wb           [ROB_WB_WIDTH];
  rob_vio_t                 vio_req      [LSU_STA_COUNT];

  for (genvar b = 0; b < ROB_BANK_NUM; b++) begin : g_dispatch
    assign dis_rob_idx[b]  = dis2rob_uop[b].rob_idx;
    assign dis_trap_val[b] = dis2rob_uop[b].diag_val;
    assign dis_uop[b] = '{
      dest_areg:    dis2rob_uop[b].dest_areg,
      dest_fp:      dis2rob_uop[b].dest_fp,
      dest_en:      dis2rob_uop[b].dest_en,
      ftq_idx:      dis2rob_uop[b].ftq_idx,
      ftq_offset:   dis2rob_uop[b].ftq_offset,
      ftq_is_last:  dis2rob_uop[b].ftq_is_last,
      br_taken:     1'b0,
      is_ret:       (dis2rob_uop[b].itype == dis_pkg::INST_JALR) && (dis2rob_uop[b].src1_areg == 6'd1) &&
                    (dis2rob_uop[b].dest_areg == 6'd0) && (dis2rob_uop[b].imm == 32'd0),
      is_amo_lr:    dis2rob_uop[b].is_amo_lr,
      rob_flag:     dis2rob_uop[b].rob_flag,
      stq_idx:      dis2rob_uop[b].stq_idx,
      stq_flag:     dis2rob_uop[b].stq_flag,
      pend_mask:    dis2rob_uop[b].expect_mask,
      pf_inst:      dis2rob_uop[b].page_fault_inst,
      pf_inst_hi:   dis2rob_uop[b].pf_inst_hi,
      pf_load:      1'b0,
      pf_store:     1'b0,
      illegal_inst: dis2rob_uop[b].illegal_inst,
      fs_need:      dis2rob_uop[b].fs_need,
      fflags:       '0,
      flush_self:   1'b0,
      itype:        dis2rob_uop[b].itype
    };
  end

  for (genvar p = 0; p < ROB_WB_WIDTH; p++) begin : g_writeback
    assign wb[p] = '{
      valid:      exu2rob[p].valid,
      result:     exu2rob[p].result,
      rob_idx:    exu2rob[p].rob_idx,
      br_taken:   exu2rob[p].br_taken,
      pf_inst:    1'b0,
      pf_load:    exu2rob[p].page_fault_load,
      pf_store:   exu2rob[p].page_fault_store,
      illegal:    exu2rob[p].illegal,
      fflags:     exu2rob[p].fflags,
      fs_off:     csr2rob_fs_off,
      op:         exu2rob[p].op
    };
  end

  for (genvar v = 0; v < LSU_STA_COUNT; v++) begin : g_vio
    assign vio_req[v] = '{
      valid:    exu2rob_vio[v].valid,
      rob_idx:  exu2rob_vio[v].rob_idx,
      rob_flag: exu2rob_vio[v].rob_flag
    };
  end

  logic [ROB_BANK_NUM-1:0]  commit_valid;
  logic [ROB_IDX_WIDTH-1:0] commit_rob_idx [ROB_BANK_NUM];
  rob_entry_t               commit_uop [ROB_BANK_NUM];

  logic dec_mispred_eff;
  assign dec_mispred_eff = dec_bcast_mispred && !flush_pend;

  rob_core_ref u_core (
    .clk(clk), .rst_n(rst_n),
    .dec_mispred(dec_mispred_eff), .ren_walking(ren2rob_walking), .dec_redirect_rob_idx(dec_bcast_redirect_rob_idx),
    .interrupt_req(csr2rob_interrupt_req), .committed_store_pending(lsu2rob_committed_store_pending),
    .ftq_head(ftq_head),
    .ftq_resp_pc(ftq_rob_pc_resp_pc[0]),
    .dis_fire(dis2rob_dis_fire), .dis_rob_idx(dis_rob_idx), .dis_trap_val(dis_trap_val),
    .dis_uop(dis_uop), .wb(wb), .vio_req(vio_req),
    .rob2dis_stall(rob2dis_stall), .rob2dis_empty(rob2dis_empty), .rob2dis_ready(rob2dis_ready),
    .rob2dis_enq_idx(rob2dis_enq_idx), .rob2dis_rob_flag(rob2dis_rob_flag), .rob2dis_free(rob2dis_free),
    .rob2csr_commit(rob2csr_commit), .rob2csr_interrupt_resp(rob2csr_interrupt_resp),
    .commit_valid(commit_valid), .commit_rob_idx(commit_rob_idx), .commit_uop(commit_uop),
    .bcast_flush(rob_bcast_flush), .bcast_mret(rob_bcast_mret), .bcast_sret(rob_bcast_sret),
    .bcast_ecall(rob_bcast_ecall), .bcast_breakpoint(rob_bcast_breakpoint),
    .bcast_exception(rob_bcast_exception), .bcast_fence(rob_bcast_fence),
    .bcast_fence_i(rob_bcast_fence_i), .bcast_page_fault_inst(rob_bcast_page_fault_inst),
    .bcast_page_fault_load(rob_bcast_page_fault_load), .bcast_page_fault_store(rob_bcast_page_fault_store),
    .bcast_illegal_inst(rob_bcast_illegal_inst), .bcast_interrupt(rob_bcast_interrupt),
    .bcast_flush_self(rob_bcast_flush_self),
    .bcast_trap_val(rob_bcast_trap_val), .bcast_pc(rob_bcast_pc),
    .bcast_head_rob_idx(rob_bcast_head_rob_idx), .bcast_head_valid(rob_bcast_head_valid),
    .bcast_head_incomplete_rob_idx(rob_bcast_head_incomplete_rob_idx),
    .bcast_head_incomplete_valid(rob_bcast_head_incomplete_valid),
    .ftq_req_ftq_idx(ftq_rob_pc_req_ftq_idx[0]),
    .ftq_req_ftq_offset(ftq_rob_pc_req_ftq_offset[0])
  );

  always_comb begin
    rob2csr_fflags   = '0;
    rob2csr_fs_dirty = 1'b0;
    for (int b = 0; b < ROB_BANK_NUM; b++) begin
      if (commit_valid[b] && !rob_is_exception(commit_uop[b]) && !rob_bcast_interrupt && !rob_bcast_flush_self) begin
        rob2csr_fflags   = rob2csr_fflags | commit_uop[b].fflags;
        rob2csr_fs_dirty = rob2csr_fs_dirty | commit_uop[b].dest_fp | (|commit_uop[b].fflags);
      end
    end
  end

  for (genvar b = 0; b < ROB_BANK_NUM; b++) begin : g_commit
    assign rob_commit_valid[b]                = commit_valid[b];
    assign rob_commit_uop_dest_areg[b]        = commit_uop[b].dest_areg;
    assign rob_commit_uop_dest_fp[b]          = commit_uop[b].dest_fp;
    assign rob_commit_uop_ftq_idx[b]          = commit_uop[b].ftq_idx;
    assign rob_commit_uop_ftq_offset[b]       = commit_uop[b].ftq_offset;
    assign rob_commit_uop_ftq_is_last[b]      = commit_uop[b].ftq_is_last;
    assign rob_commit_uop_br_taken[b]         = commit_uop[b].br_taken;
    assign rob_commit_uop_dest_en[b]          = commit_uop[b].dest_en;
    assign rob_commit_uop_func7[b]            = {commit_uop[b].is_amo_lr ? 5'b00010 : 5'b00000, 2'b00};
    assign rob_commit_uop_rob_idx[b]          = commit_rob_idx[b];
    assign rob_commit_uop_rob_flag[b]         = commit_uop[b].rob_flag;
    assign rob_commit_uop_stq_idx[b]          = commit_uop[b].stq_idx;
    assign rob_commit_uop_stq_flag[b]         = commit_uop[b].stq_flag;
    assign rob_commit_uop_page_fault_inst[b]  = commit_uop[b].pf_inst;
    assign rob_commit_uop_page_fault_load[b]  = commit_uop[b].pf_load;
    assign rob_commit_uop_page_fault_store[b] = commit_uop[b].pf_store;
    assign rob_commit_uop_illegal_inst[b]     = commit_uop[b].illegal_inst;
    assign rob_commit_uop_type[b]             = commit_uop[b].itype;
    assign commit_extra_is_ret[b]                          = commit_uop[b].is_ret;
  end

endmodule




`default_nettype wire
