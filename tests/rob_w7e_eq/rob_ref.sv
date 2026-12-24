// Auto-generated frozen 0d3fc5e baseline ROB for W7-E side-by-side equivalence test

// ===== rtl/backend/rob/pkg/rob_pkg.sv (0d3fc5e) =====
// Ref: back-end/Rob.cpp  class Rob  (types, constants and pure functions shared by the rob_* modules)
`default_nettype none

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
    logic                     pf_inst;
    logic                     pf_load;
    logic                     pf_store;
    logic                     illegal;     // F/D: found illegal at execute (reserved encoding / rounding mode)
    logic [4:0]               fflags;
    logic                     fs_off;      // mstatus.FS == Off now (committed state)
    logic [UOP_TYPE_W-1:0]    op;
  } rob_wb_t;

  // What one write-back port does to the slot it addresses (precomputed per port; valid/rob_idx decoded in rob_core).
  typedef struct packed {
    logic [CPLT_W-1:0]        cplt_bit;
    logic                     pf_inst;
    logic                     pf_load;
    logic                     pf_store;
    logic                     sta_clr_load;  // STA port with fault: drop pf_load if the slot has pf_store (AMO)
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

  // D05/D07 + WFI TW: ROB-head privilege/TVM/TW/TSR check for MRET/SRET/SFENCE.VMA/WFI (zero extra rob_entry_t bits).
  function automatic logic rob_is_sys_priv_illegal(input rob_entry_t e, input logic [1:0] priv,
                                                   input logic tvm, input logic tw, input logic tsr);
    logic mret_ill, sret_ill, sfence_ill, wfi_ill;
    mret_ill   = (e.itype == INST_MRET) && (priv != 2'd3);
    sret_ill   = (e.itype == INST_SRET) && ((priv == 2'd0) || ((priv == 2'd1) && tsr));
    sfence_ill = (e.itype == INST_SFENCE_VMA) && ((priv == 2'd0) || ((priv == 2'd1) && tvm));
    wfi_ill    = (e.itype == INST_WFI) && ((priv == 2'd0) || ((priv == 2'd1) && tw));
    return mret_ill | sret_ill | sfence_ill | wfi_ill;
  endfunction

  // D01/D02: single ROB-head CSR legality check directly from ROB_INST_WORD SRAM output (zero ROB entry FFs).
  function automatic logic rob_is_csr_word_illegal(input logic [31:0] inst_word, input logic [1:0] priv,
                                                   input logic tvm);
    logic [1:0] csr_min_priv;
    logic       csr_we, csr_ro_we, is_satp;
    csr_min_priv = inst_word[29:28];
    csr_we       = (inst_word[13:12] == 2'b01) || (|inst_word[19:15]);
    csr_ro_we    = (inst_word[31:30] == 2'b11) && csr_we;
    is_satp      = (inst_word[31:20] == 12'h180);
    return (priv < csr_min_priv) || csr_ro_we || (is_satp && (priv == 2'd1) && tvm);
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
    logic mem_port;
    has_pf = wb.pf_inst | wb.pf_load | wb.pf_store;
    mem_port = is_ld | is_sta;
    ev.cplt_bit = cplt_bit;
    ev.pf_inst = mem_port & wb.pf_inst;
    ev.pf_load = mem_port & wb.pf_load;
    ev.pf_store = mem_port & wb.pf_store;
    ev.sta_clr_load = is_sta & has_pf;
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
    return nxt;
  endfunction

endpackage

`default_nettype wire


// ===== rtl/backend/rob/rob_wb_decode.sv (0d3fc5e) =====
// Ref: back-end/Rob.cpp  class Rob  (comb_complete: per write-back port, which slot field is written how)
`default_nettype none

module rob_ref_wb_decode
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

`default_nettype wire


// ===== rtl/backend/rob/rob_entry.sv (0d3fc5e) =====
// Ref: back-end/Rob.cpp  class Rob  (one slot of entry[bank][line]; next-state of entry_1 over comb_commit..comb_flush)
`default_nettype none

module rob_ref_entry
  import ttg_cfg_pkg::*;
  import rob_ref_pkg::*;
(
  input  logic                      clk,
  input  logic                      rst_n,
  input  logic                      flush,            // Rob::comb_flush
  input  logic                      fire_we,          // Rob::comb_fire writes this slot
  input  rob_entry_t                fire_uop,
  input  logic                      commit_clr,       // Rob::comb_commit retires this slot
  input  logic                      branch_clr,       // Rob::comb_branch kills this slot (younger than redirect)
  input  logic                      mark_last,        // Rob::comb_branch: redirecting branch, set ftq_is_last
  input  logic [ROB_WB_WIDTH-1:0]   wb_hit,           // pre-decoded bank*line match per write-back port
  input  rob_event_t                wb_ev [ROB_WB_WIDTH],
  input  logic [LSU_STA_COUNT-1:0]  vio_valid,        // late valid bit per RAW violation port
  input  logic [LSU_STA_COUNT-1:0]  vio_idx_hit,      // pre-decoded bank*line match per RAW violation port
  input  logic [LSU_STA_COUNT-1:0]  vio_flag,         // rob_flag per RAW violation port
  output rob_entry_t                entry_uop
);

  logic       valid_q, valid_d;
  rob_entry_t uop_q, uop_d;

  // Ref: Rob::comb_complete / comb_branch / comb_fire (uop payload, later stage overrides earlier stage)
  always_comb begin
    logic [LSU_STA_COUNT-1:0] vio_pre_hit;
    uop_d = uop_q;
    // write-backs are applied in ascending port order, like the for (i < ROB_WB_WIDTH) loop; no valid check on purpose
    for (int p = 0; p < ROB_WB_WIDTH; p++) begin
      if (wb_hit[p]) uop_d = rob_apply_event(uop_d, wb_ev[p]);
    end
    for (int v = 0; v < LSU_STA_COUNT; v++) begin
      vio_pre_hit[v] = vio_idx_hit[v] && valid_q && (vio_flag[v] == uop_q.rob_flag);
    end
    if (|(vio_valid & vio_pre_hit)) uop_d.flush_self = 1'b1;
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

  assign entry_uop = uop_q;

endmodule

`default_nettype wire


// ===== rtl/backend/rob/rob_bank.sv (0d3fc5e) =====
// Ref: back-end/Rob.cpp  class Rob  (one bank of ROB_LINE_NUM entries + local 32:1 one-hot read mux)
`default_nettype none

module rob_ref_bank
  import ttg_cfg_pkg::*;
  import rob_ref_pkg::*;
(
  input  logic                       clk,
  input  logic                       rst_n,
  input  logic                       flush,
  // enqueue
  input  logic                       bank_we,
  input  logic [ROB_LINE_IDX_W-1:0]  bank_line,
  input  rob_entry_t                 bank_uop,
  // commit / read
  input  logic                       bank_clr,
  input  logic [ROB_LINE_NUM-1:0]    rd_onehot,
  // branch recovery
  input  logic                       dec_mispred,
  input  logic                       recover,
  input  logic                       br_wrap,
  input  logic                       head_bank_lt,
  input  logic                       redir_bank_gt,
  input  logic                       redir_bank_eq,
  input  logic [ROB_LINE_NUM-1:0]    head_line_lt,
  input  logic [ROB_LINE_NUM-1:0]    head_line_eq,
  input  logic [ROB_LINE_NUM-1:0]    redir_line_gt,
  input  logic [ROB_LINE_NUM-1:0]    redir_line_eq,
  // write-back & RAW violation
  input  logic [ROB_WB_WIDTH-1:0]    wb_bank_hit,
  input  logic [ROB_LINE_NUM-1:0]    wb_line_oh [ROB_WB_WIDTH],
  input  rob_event_t                 wb_ev [ROB_WB_WIDTH],
  input  logic [LSU_STA_COUNT-1:0]   vio_valid,
  input  logic [LSU_STA_COUNT-1:0]   vio_bank_hit,
  input  logic [ROB_LINE_NUM-1:0]    vio_line_oh [LSU_STA_COUNT],
  input  logic [LSU_STA_COUNT-1:0]   vio_flag,
  // read output (selected window entry of this bank)
  output logic [ROB_ENTRY_W-1:0]     bank_bits
);

  localparam int NL    = ROB_LINE_NUM;
  localparam int LW    = ROB_LINE_IDX_W;
  localparam int SLOTW = ROB_ENTRY_W;

  logic [SLOTW-1:0] slot_bits [NL];

  for (genvar l = 0; l < NL; l++) begin : g_line
    logic                     lt_h, gt_r, is_younger;
    logic                     clr_commit, clr_branch, mark;
    logic [ROB_WB_WIDTH-1:0]  wb_hit;
    logic [LSU_STA_COUNT-1:0] vio_hit;
    rob_entry_t               slot_uop;

    // committed: window slot (b - head) mod 8 of the line that this bank reads
    assign clr_commit = bank_clr && rd_onehot[l];
    assign lt_h       = head_line_lt[l] || (head_line_eq[l] && head_bank_lt);
    assign gt_r       = redir_line_gt[l] || (redir_line_eq[l] && redir_bank_gt);
    assign is_younger = br_wrap ? (lt_h && gt_r) : (lt_h || gt_r);
    // flush overrides branch_clr inside rob_entry, so gating with dec_mispred alone is bit-exact
    assign clr_branch = dec_mispred && is_younger;
    assign mark       = recover && redir_bank_eq && redir_line_eq[l];

    for (genvar p = 0; p < ROB_WB_WIDTH; p++) begin : g_wbh
      assign wb_hit[p] = wb_bank_hit[p] && wb_line_oh[p][l];
    end
    for (genvar v = 0; v < LSU_STA_COUNT; v++) begin : g_vioh
      assign vio_hit[v] = vio_bank_hit[v] && vio_line_oh[v][l];
    end

    rob_ref_entry u_entry (
      .clk(clk), .rst_n(rst_n), .flush(flush),
      .fire_we(bank_we && (bank_line == LW'(l))), .fire_uop(bank_uop),
      .commit_clr(clr_commit), .branch_clr(clr_branch), .mark_last(mark),
      .wb_hit(wb_hit), .wb_ev(wb_ev),
      .vio_valid(vio_valid), .vio_idx_hit(vio_hit), .vio_flag(vio_flag),
      .entry_uop(slot_uop)
    );
    assign slot_bits[l] = slot_uop;
  end

  ttg_onehot_mux #(.N(NL), .W(SLOTW)) u_rd_mux (.sel(rd_onehot), .data(slot_bits), .out(bank_bits));

endmodule

`default_nettype wire


// ===== rtl/backend/rob/rob_trap_ctrl.sv (0d3fc5e) =====
// Ref: back-end/Rob.cpp  class Rob  (comb_commit single-commit tail: flush / exception / ecall / mret / ... broadcast)
`default_nettype none

module rob_ref_trap_ctrl
  import ttg_cfg_pkg::*;
  import rob_ref_pkg::*;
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


// ===== rtl/backend/rob/rob_core.sv (0d3fc5e) =====
// Ref: back-end/Rob.cpp  class Rob (compact ROB, EXP-028): comb_ready, comb_ftq_pc_req, comb_commit_compact,
//      comb_branch, comb_fire, comb_flush, seq
`default_nettype none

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
module rob_ref_core
  import ttg_cfg_pkg::*;
  import ttg_sram_pkg::*;
  import rob_ref_pkg::*;
  import ftq_ibuf_pkg::FTQ_PC_BANKS;
(
  input  logic                       clk,
  input  logic                       rst_n,
  input  logic [SRAM_SWEEP_AW-1:0]   rst_sw_addr,
`ifdef VERILATOR
  input  sram_cfg_t                  sram_cfg = DEFAULT_SRAM_CFG,
`else
  input  sram_cfg_t                  sram_cfg,
`endif
  // inputs
  input  logic                       dec_mispred,
  input  logic                       ren_walking,      // Ren forward walk in progress (1R1W RenLog: pause commit)
  input  logic [ROB_IDX_WIDTH-1:0]   dec_redirect_rob_idx,
  input  logic                       interrupt_req,
  input  logic                       committed_store_pending,
  input  logic [1:0]                 csr_status_privilege,
  input  logic                       csr_status_mstatus_tvm,
  input  logic                       csr_status_mstatus_tw,
  input  logic                       csr_status_mstatus_tsr,
  input  logic [FTQ_IDX_WIDTH-1:0]   ftq_head,         // oldest live FTQ index (8-bank commit window guard)
  input  logic [ROB_XLEN-1:0]            ftq_resp_pc,
  input  logic [ROB_BANK_NUM-1:0]    dis_fire,
  /* verilator lint_off UNUSEDSIGNAL */ // waiver: enqueue derives bank/line from tail_tag_q + fire_en; checked by SVA
  input  logic [ROB_IDX_WIDTH-1:0]   dis_rob_idx [ROB_BANK_NUM],
  /* verilator lint_on UNUSEDSIGNAL */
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
  output logic                       head_priv_illegal,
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

  localparam int NB         = ROB_BANK_NUM;
  localparam int NL         = ROB_LINE_NUM;
  localparam int IW         = ROB_IDX_WIDTH;
  localparam int BW         = ROB_BANK_IDX_W;
  localparam int LW         = ROB_LINE_IDX_W;
  localparam int SLOTW      = ROB_ENTRY_W;
  localparam int CW         = $clog2(NB + 1);   // 0 .. 8
  localparam int FTQ_BANK_W   = $clog2(FTQ_PC_BANKS);
  localparam int FTQ_HI_W     = FTQ_IDX_WIDTH - FTQ_BANK_W;
  localparam int COUNT_PACK_W = (IW + 1) + (IW + 1) + 1 + 1 + NB;

  // ---- state (head/tail wrap tags + registered occupancy/window boundary mirrors for 0-level outputs) ----
  logic [IW:0]   head_tag_q, tail_tag_q;
  logic [IW:0]   count_q, free_q;
  logic          nonempty_q, ready_q;
  logic [NB-1:0] w_in_q;
  logic [IW-1:0] head_w, tail_w;
  logic          hflag_w;
  logic [IW:0]   count_w;
  assign {hflag_w, head_w} = head_tag_q;
  assign tail_w            = tail_tag_q[IW-1:0];
  assign count_w           = count_q;
  // registered views of the head (kept in step with head_w, so the read does not decode the pointer every cycle)
  logic [NL-1:0] rd_onehot_q [NB]; // one-hot line of bank b that holds a window slot
  logic [NB-1:0] hb_oh_q;          // one-hot head bank
  // unified oldest-trap tval register (pf_load / pf_store vaddr or illegal instruction word)
  logic          trap_v_q, trap_v_d;
  logic [IW-1:0] trap_idx_q, trap_idx_d;
  logic [ROB_XLEN-1:0] trap_val_q, trap_val_d;
  logic          head_inst_valid_q;   // ROB_INST_WORD SRAM read at head_w has settled
  logic [31:0]   head_inst_word;      // ROB_INST_WORD SRAM output at head_w
  logic          head_incomplete_valid_q;   // W4-8B: 1-cycle registered head_incomplete broadcast
  logic [IW-1:0] head_incomplete_rob_idx_q;
  // next state
  logic [IW:0]   head_tag_d, tail_tag_d, count_d, free_d;
  logic          nonempty_d, ready_d;
  logic [NB-1:0] w_in_d;

  // ---- per-bank views ----
  logic [NB-1:0]    slot_sel [NB];         // slot_sel[k][b]: window slot k is in bank b ((head + k) mod 8)
  logic [NB-1:0]    bank_clr, bank_in;     // bank_clr: retiring this cycle; bank_in: bank holds a valid window slot
  logic [SLOTW-1:0] bank_bits  [NB];
  rob_entry_t       bank_uop_rd [NB];
  logic [NB-1:0]    bank_complete, bank_flush, bank_fence, bank_alone, bank_sys_priv_illegal, bank_is_csr;
  logic [NB-1:0]    bank_ftq_ok, bank_norm_ok0, bank_norm_ok, bank_single_base, bank_single_fbase;
  // ---- commit window (slot order) ----
  logic [NB-1:0]    w_in, w_complete;
  rob_entry_t       w_uop [NB];
  logic [SLOTW-1:0] w_bits [NB];
  // ---- decisions ----
  logic          nonempty, mispred_any, recover, flush_w;
  logic          h_alone, h_fence, h_sys_priv_illegal, h_is_csr, h_csr_priv_illegal, h_priv_illegal;
  logic          h_single_base, h_single_fbase, fence_block, can_norm_commit;
  logic          single_commit, interrupt_fire, group_go;
  logic [NB-1:0] ok, prefix;
  logic [CW-1:0] m_fire;
  // ---- enqueue ----
  logic [NB-1:0]   bank_we;
  rob_entry_t      bank_uop  [NB];
  logic [LW-1:0]   bank_line [NB];
  // ---- branch recovery ----
  logic [IW-1:0]   br_off;
  logic            br_wrap;
  logic [NL-1:0]   head_line_lt, head_line_eq, redir_line_gt, redir_line_eq;
  logic [NB-1:0]   head_bank_lt, redir_bank_gt, redir_bank_eq;
  // ---- write-back events & factored bank*line decode ----
  rob_event_t      wb_ev       [ROB_WB_WIDTH];
  logic [NB-1:0]   wb_bank_oh  [ROB_WB_WIDTH];
  logic [NL-1:0]   wb_line_oh  [ROB_WB_WIDTH];
  logic [NB-1:0]   vio_bank_oh [LSU_STA_COUNT];
  logic [NL-1:0]   vio_line_oh [LSU_STA_COUNT];
  logic [LSU_STA_COUNT-1:0] vio_valid, vio_flag;

  rob_ref_wb_decode u_wb_decode (.wb(wb), .wb_ev(wb_ev));

  always_comb begin
    for (int p = 0; p < ROB_WB_WIDTH; p++) begin
      for (int b = 0; b < NB; b++) wb_bank_oh[p][b] = wb[p].valid && (wb[p].rob_idx[BW-1:0] == BW'(b));
      for (int l = 0; l < NL; l++) wb_line_oh[p][l] = (wb[p].rob_idx[IW-1:BW] == LW'(l));
    end
    for (int v = 0; v < LSU_STA_COUNT; v++) begin
      vio_valid[v] = vio_req[v].valid;
      vio_flag[v]  = vio_req[v].rob_flag;
      for (int b = 0; b < NB; b++) vio_bank_oh[v][b] = (vio_req[v].rob_idx[BW-1:0] == BW'(b));
      for (int l = 0; l < NL; l++) vio_line_oh[v][l] = (vio_req[v].rob_idx[IW-1:BW] == LW'(l));
    end
  end

  assign nonempty    = nonempty_q;
  assign mispred_any = dec_mispred;
  assign recover     = dec_mispred && !flush_w;
  // ---- read: bank b holds window slot (b - head) mod 8; decode 4 flags 8x (per bank) after 32:1 mux ----
  for (genvar b = 0; b < NB; b++) begin : g_rd
    assign bank_uop_rd[b]           = bank_bits[b];
    assign bank_complete[b]         = rob_is_complete(bank_uop_rd[b]);
    assign bank_flush[b]            = rob_is_flush_inst(bank_uop_rd[b]);
    assign bank_fence[b]            = rob_is_fence_inst(bank_uop_rd[b]);
    assign bank_alone[b]            = bank_flush[b] || bank_fence[b] || rob_is_wfi(bank_uop_rd[b]);
    assign bank_sys_priv_illegal[b] = rob_is_sys_priv_illegal(bank_uop_rd[b], csr_status_privilege,
                                                              csr_status_mstatus_tvm, csr_status_mstatus_tw,
                                                              csr_status_mstatus_tsr);
    assign bank_is_csr[b]           = (bank_uop_rd[b].itype == dis_pkg::INST_CSR);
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
      bank_in[b]  = 1'b0;
      for (int k = 0; k < NB; k++) begin
        bank_clr[b] = bank_clr[b] | (slot_sel[k][b] & commit_valid[k]);
        bank_in[b]  = bank_in[b]  | (slot_sel[k][b] & w_in[k]);
      end
    end
  end

  // Per-bank split high/low ftq_in_window & single-commit base (committed_store_pending gated post-rotation!)
  logic [FTQ_BANK_W-1:0] ftq_head_lo;
  logic [FTQ_HI_W-1:0]   ftq_head_hi, ftq_head_hi_p1;
  assign ftq_head_lo    = ftq_head[FTQ_BANK_W-1:0];
  assign ftq_head_hi    = ftq_head[FTQ_IDX_WIDTH-1:FTQ_BANK_W];
  assign ftq_head_hi_p1 = ftq_head_hi + FTQ_HI_W'(1);

  always_comb begin
    for (int b = 0; b < NB; b++) begin
      bank_ftq_ok[b]       = (bank_uop_rd[b].ftq_idx[FTQ_BANK_W-1:0] < ftq_head_lo)
                           ? (bank_uop_rd[b].ftq_idx[FTQ_IDX_WIDTH-1:FTQ_BANK_W] == ftq_head_hi_p1)
                           : (bank_uop_rd[b].ftq_idx[FTQ_IDX_WIDTH-1:FTQ_BANK_W] == ftq_head_hi);
      bank_norm_ok0[b]     = bank_complete[b] && !bank_alone[b];
      bank_norm_ok[b]      = bank_norm_ok0[b] && bank_ftq_ok[b];
      bank_single_base[b]  = bank_alone[b] &&
                             (bank_complete[b] || bank_uop_rd[b].flush_self) &&
                             !((bank_uop_rd[b].illegal_inst || bank_sys_priv_illegal[b] || bank_is_csr[b]) &&
                               !head_inst_valid_q);
      bank_single_fbase[b] = bank_single_base[b] && (bank_flush[b] || bank_sys_priv_illegal[b]);
    end
  end

  for (genvar k = 0; k < NB; k++) begin : g_win
    assign w_uop[k]          = w_bits[k];
    assign w_in[k]           = w_in_q[k];
    assign commit_rob_idx[k] = head_w + IW'(k);
    assign commit_uop[k]     = w_uop[k];
  end

  // ---- commit (Rob::comb_commit_compact): lightweight 1-bit flag rotation -> prefix / single / flush ----
  always_comb begin
    for (int k = 0; k < NB; k++) begin
      w_complete[k] = |(slot_sel[k] & bank_complete);
      ok[k]         = w_in[k] && ((k == 0) ? |(hb_oh_q & bank_norm_ok0) : |(slot_sel[k] & bank_norm_ok));
    end
    h_alone            = |(hb_oh_q & bank_alone);
    h_fence            = |(hb_oh_q & bank_fence);
    h_sys_priv_illegal = |(hb_oh_q & bank_sys_priv_illegal);
    h_is_csr           = |(hb_oh_q & bank_is_csr);
    h_csr_priv_illegal = head_inst_valid_q && h_is_csr &&
                         rob_is_csr_word_illegal(head_inst_word, csr_status_privilege, csr_status_mstatus_tvm);
    h_priv_illegal     = h_sys_priv_illegal || h_csr_priv_illegal;
    h_single_base      = |(hb_oh_q & bank_single_base);
    h_single_fbase     = |(hb_oh_q & bank_single_fbase);
    fence_block     = h_fence && committed_store_pending;
    // W10A: pause normal/single commit 1 cycle when pure-FF vio_req_q is arriving so flush_self latches first
    can_norm_commit = !mispred_any && !ren_walking && nonempty && !interrupt_req && !(|vio_valid);
    interrupt_fire  = !mispred_any && !ren_walking && nonempty && interrupt_req;
    single_commit   = interrupt_fire || (can_norm_commit && h_single_base && !fence_block);
    flush_w         = interrupt_fire || (can_norm_commit && h_single_fbase && !fence_block);
    group_go        = can_norm_commit && !h_alone;
    for (int k = 0; k < NB; k++) prefix[k] = &(ok | ~(NB'((1 << (k + 1)) - 1)));
    commit_valid = single_commit ? NB'(1) : (group_go ? prefix : '0);
  end

  // ---- head information (Rob::comb_ready / comb_ftq_pc_req / comb_commit_compact) ----
  // first incomplete slot in window (registered 1 cycle at head_incomplete_*_q to cut rob -> isu/iss_rr)
  logic [NB-1:0] incpl_oh;
  logic          incpl_valid_w;
  logic [IW-1:0] incpl_rob_idx_w;
  ttg_first_set #(.N(NB)) u_incpl (.req(w_in & ~w_complete), .onehot(incpl_oh), .any(incpl_valid_w));
  ttg_onehot_mux #(.N(NB), .W(IW)) u_incpl_idx (
    .sel(incpl_oh), .data(commit_rob_idx), .out(incpl_rob_idx_w)
  );
  assign bcast_head_incomplete_valid   = head_incomplete_valid_q;
  assign bcast_head_incomplete_rob_idx = head_incomplete_rob_idx_q;
  always_comb begin
    rob2dis_stall      = |(bank_in & bank_flush);
    ftq_req_ftq_idx    = w_uop[0].ftq_idx;
    ftq_req_ftq_offset = w_uop[0].ftq_offset;
    bcast_head_valid   = nonempty_q;
    bcast_head_rob_idx = nonempty_q ? head_w : '0;
  end

  // ---- dispatch side (0-level direct FF outputs) ----
  assign rob2dis_enq_idx  = tail_tag_q[IW-1:0];
  assign rob2dis_rob_flag = tail_tag_q[IW];
  assign rob2dis_free     = free_q;
  assign rob2dis_empty    = !nonempty_q;
  assign rob2dis_ready    = ready_q;

  // ---- enqueue (Rob::comb_fire): 3-stage butterfly left-compactor + 3-stage barrel rotator ----
  // Dispatch fires an in-order subset of lanes, assigning consecutive ROB indices tail_w + rank(i).
  // Deriving bank_line/bank_we from registered tail_tag_q + fire_en and compacting via a 3-stage butterfly
  // cuts dis2rob_uop[*][rob_idx] load to 0 and caps every dis2rob_uop data bit to <=2 MUX2 loads inside rob.
  localparam int ENQW = SLOTW + 32;
  logic [31:0]      bank_inst_word [NB];
  logic [31:0]      bank_inst_rd   [NB];
  logic [NB-1:0]    fire_en;
  logic [LW-1:0]    tail_line_w, tail_line_p1;
  logic [NB-1:0]    pack_we, r0_we, r1_we;
  logic [BW-1:0]    enq_gap [NB];
  logic [ENQW-1:0]  dis_enq_d [NB], s0_d [NB], s1_d [NB], pack_d [NB], r0_d [NB], r1_d [NB], bank_enq_d [NB];

  assign fire_en      = dis_fire & {NB{ready_q}};
  assign tail_line_w  = tail_w[IW-1:BW];
  assign tail_line_p1 = tail_line_w + LW'(1);

  ttg_popcount #(.N(NB), .CW(CW)) u_m_fire (.bits(fire_en), .count(m_fire));

  for (genvar i = 0; i < NB; i++) begin : g_enq_in
    assign dis_enq_d[i] = {dis_uop[i], dis_trap_val[i][31:0]};
  end
  for (genvar b = 0; b < NB; b++) begin : g_enq_line
    assign bank_line[b]      = (b == NB - 1) ? tail_line_w :
                               ((BW'(b) < tail_w[BW-1:0]) ? tail_line_p1 : tail_line_w);
    assign bank_uop[b]       = bank_enq_d[b][ENQW-1:32];
    assign bank_inst_word[b] = bank_enq_d[b][31:0];
  end

  always_comb begin
    logic [NB-2:0] s0_mv;
    logic [NB-1:2] s0_v;
    logic [1:0]    s0_g [NB-1:2];
    logic [NB-3:0] s1_mv;
    logic [NB-1:4] s1_v, s1_g;
    logic [NB-5:0] s2_mv;
    // Prefix count of non-fired lanes before i (gap[i] = i - popcount(fire_en[i-1:0]))
    enq_gap[0] = '0;
    for (int i = 1; i < NB; i++) begin
      enq_gap[i] = enq_gap[i-1] + BW'(!fire_en[i-1]);
    end
    // Stage 0: shift left by 0 or 1 (max 2 MUX2 loads per dis_enq_d[i] input bit)
    for (int j = 0; j < NB - 1; j++) begin
      s0_mv[j] = fire_en[j+1] && enq_gap[j+1][0];
      s0_d[j]  = s0_mv[j] ? dis_enq_d[j+1] : dis_enq_d[j];
    end
    s0_d[NB-1] = dis_enq_d[NB-1];
    for (int j = 2; j < NB - 1; j++) begin
      s0_v[j] = s0_mv[j] || (fire_en[j] && !enq_gap[j][0]);
      s0_g[j] = s0_mv[j] ? enq_gap[j+1][2:1] : enq_gap[j][2:1];
    end
    s0_v[NB-1] = fire_en[NB-1] && !enq_gap[NB-1][0];
    s0_g[NB-1] = enq_gap[NB-1][2:1];
    // Stage 1: shift left by 0 or 2
    for (int j = 0; j < NB - 2; j++) begin
      s1_mv[j] = s0_v[j+2] && s0_g[j+2][0];
      s1_d[j]  = s1_mv[j] ? s0_d[j+2] : s0_d[j];
    end
    for (int j = NB - 2; j < NB; j++) s1_d[j] = s0_d[j];
    for (int j = 4; j < NB - 2; j++) begin
      s1_v[j] = s1_mv[j] || (s0_v[j] && !s0_g[j][0]);
      s1_g[j] = s1_mv[j] ? s0_g[j+2][1] : s0_g[j][1];
    end
    for (int j = NB - 2; j < NB; j++) begin
      s1_v[j] = s0_v[j] && !s0_g[j][0];
      s1_g[j] = s0_g[j][1];
    end
    // Stage 2: shift left by 0 or 4
    for (int j = 0; j < NB - 4; j++) begin
      s2_mv[j]  = s1_v[j+4] && s1_g[j+4];
      pack_d[j] = s2_mv[j] ? s1_d[j+4] : s1_d[j];
    end
    for (int j = NB - 4; j < NB; j++) pack_d[j] = s1_d[j];
    // Stage 3: cyclic right-rotate packed payload & write-enables by tail_w[2:0]
    for (int r = 0; r < NB; r++) pack_we[r] = (m_fire > CW'(r));
    for (int b = 0; b < NB; b++) begin
      r0_we[b] = tail_w[0] ? pack_we[(b + 7) & 7] : pack_we[b];
      r0_d[b]  = tail_w[0] ? pack_d[(b + 7) & 7]  : pack_d[b];
    end
    for (int b = 0; b < NB; b++) begin
      r1_we[b] = tail_w[1] ? r0_we[(b + 6) & 7] : r0_we[b];
      r1_d[b]  = tail_w[1] ? r0_d[(b + 6) & 7]  : r0_d[b];
    end
    for (int b = 0; b < NB; b++) begin
      bank_we[b]    = tail_w[2] ? r1_we[(b + 4) & 7] : r1_we[b];
      bank_enq_d[b] = tail_w[2] ? r1_d[(b + 4) & 7]  : r1_d[b];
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
      .clk  (clk), .rst_n(rst_n), .rst_sw_addr(rst_sw_addr),
      .re   (hb_oh_q[b]),
      .raddr(head_w[IW-1:BW]),
      .rdata(bank_inst_rd[b]),
      .we   (bank_we[b]),
      .waddr(bank_line[b]),
      .wdata(bank_inst_word[b]),
      .wmask(1'b1),
      .sram_cfg(sram_cfg)
    );
  end
  ttg_onehot_mux #(.N(NB), .W(32)) u_head_inst_mux (.sel(hb_oh_q), .data(bank_inst_rd), .out(head_inst_word));

  // ---- branch recovery (Rob::comb_branch): ring-geometry younger mask (no per-entry subtractors) ----
  assign br_off  = dec_redirect_rob_idx - head_w;
  assign br_wrap = head_w > dec_redirect_rob_idx;
  always_comb begin
    for (int l = 0; l < NL; l++) begin
      head_line_lt[l]  = LW'(l) <  head_w[IW-1:BW];
      head_line_eq[l]  = LW'(l) == head_w[IW-1:BW];
      redir_line_gt[l] = LW'(l) >  dec_redirect_rob_idx[IW-1:BW];
      redir_line_eq[l] = LW'(l) == dec_redirect_rob_idx[IW-1:BW];
    end
    for (int b = 0; b < NB; b++) begin
      head_bank_lt[b]  = BW'(b) <  head_w[BW-1:0];
      redir_bank_gt[b] = BW'(b) >  dec_redirect_rob_idx[BW-1:0];
      redir_bank_eq[b] = BW'(b) == dec_redirect_rob_idx[BW-1:0];
    end
  end

  // ---- storage (8 dedicated rob_bank modules, each holding 32 rob_entry + local 32:1 one-hot read mux) ----
  for (genvar b = 0; b < NB; b++) begin : g_bank
    logic [ROB_WB_WIDTH-1:0]  wb_bhit;
    logic [LSU_STA_COUNT-1:0] vio_bhit;
    for (genvar p = 0; p < ROB_WB_WIDTH; p++) begin : g_wbh
      assign wb_bhit[p] = wb_bank_oh[p][b];
    end
    for (genvar v = 0; v < LSU_STA_COUNT; v++) begin : g_vioh
      assign vio_bhit[v] = vio_bank_oh[v][b];
    end
    rob_ref_bank u_bank (
      .clk(clk), .rst_n(rst_n), .flush(flush_w),
      .bank_we(bank_we[b]), .bank_line(bank_line[b]), .bank_uop(bank_uop[b]),
      .bank_clr(bank_clr[b]), .rd_onehot(rd_onehot_q[b]),
      .dec_mispred(dec_mispred), .recover(recover), .br_wrap(br_wrap),
      .head_bank_lt(head_bank_lt[b]), .redir_bank_gt(redir_bank_gt[b]), .redir_bank_eq(redir_bank_eq[b]),
      .head_line_lt(head_line_lt), .head_line_eq(head_line_eq),
      .redir_line_gt(redir_line_gt), .redir_line_eq(redir_line_eq),
      .wb_bank_hit(wb_bhit), .wb_line_oh(wb_line_oh), .wb_ev(wb_ev),
      .vio_valid(vio_valid), .vio_bank_hit(vio_bhit), .vio_line_oh(vio_line_oh), .vio_flag(vio_flag),
      .bank_bits(bank_bits[b])
    );
  end

  // ---- oldest pf_load / pf_store faulting-vaddr tracker (1-stage 8x8 age matrix + 8:1 one-hot mux) ----
  // Uses dec_mispred directly (not recover = dec_mispred && !flush_w): when flush_w == 1, trap_*_d are cleared
  // at the final gate anyway, decoupling the critical rd_onehot_q -> flush_w path from the tracker.
  logic [7:0]          trap_cand_v;
  logic [IW-1:0]       trap_cand_off [8];
  logic [7:0]          trap_win_oh;
  logic [IW-1:0]       trap_cand_idx [8], trap_win_idx;
  logic [ROB_XLEN-1:0] trap_cand_val [8], trap_win_val;
  logic                trap_win_v;

  always_comb begin
    logic [7:0] trap_beat [8];

    trap_cand_v = '0;
    for (int k = 0; k < 8; k++) begin
      trap_cand_off[k] = '0;
      trap_cand_idx[k] = '0;
      trap_cand_val[k] = '0;
    end

    trap_cand_off[0] = trap_idx_q - head_w;
    trap_cand_v[0]   = trap_v_q && !(dec_mispred && (trap_cand_off[0] > br_off));
    trap_cand_idx[0] = trap_idx_q;
    trap_cand_val[0] = trap_val_q;

    for (int k = 0; k < LSU_LOAD_WB_WIDTH; k++) begin
      logic [IW-1:0] off_p;
      off_p = wb[ROB_WB_LD_BASE + k].rob_idx - head_w;
      trap_cand_v[1 + k]   = wb[ROB_WB_LD_BASE + k].valid &&
                             (wb_ev[ROB_WB_LD_BASE + k].pf_load || wb_ev[ROB_WB_LD_BASE + k].pf_store) &&
                             (!dec_mispred || (off_p <= br_off));
      trap_cand_off[1 + k] = off_p;
      trap_cand_idx[1 + k] = wb[ROB_WB_LD_BASE + k].rob_idx;
      trap_cand_val[1 + k] = wb[ROB_WB_LD_BASE + k].result;
    end
    for (int k = 0; k < LSU_STA_COUNT; k++) begin
      logic [IW-1:0] off_p;
      off_p = wb[ROB_WB_STA_BASE + k].rob_idx - head_w;
      trap_cand_v[1 + LSU_LOAD_WB_WIDTH + k] =
        wb[ROB_WB_STA_BASE + k].valid &&
        (wb_ev[ROB_WB_STA_BASE + k].pf_load || wb_ev[ROB_WB_STA_BASE + k].pf_store) &&
        (!dec_mispred || (off_p <= br_off));
      trap_cand_off[1 + LSU_LOAD_WB_WIDTH + k] = off_p;
      trap_cand_idx[1 + LSU_LOAD_WB_WIDTH + k] = wb[ROB_WB_STA_BASE + k].rob_idx;
      trap_cand_val[1 + LSU_LOAD_WB_WIDTH + k] = wb[ROB_WB_STA_BASE + k].result;
    end

    // Strict total order on (off, -index): higher port index (STA > LD > cur) wins ties (AMO pf_store over pf_load)
    for (int i = 0; i < 8; i++) trap_beat[i][i] = trap_cand_v[i];
    for (int i = 0; i < 8; i++) begin
      for (int j = i + 1; j < 8; j++) begin
        logic lt_ij;
        lt_ij           = trap_cand_off[i] < trap_cand_off[j];
        trap_beat[i][j] = !trap_cand_v[j] ||  lt_ij;
        trap_beat[j][i] = !trap_cand_v[i] || !lt_ij;
      end
    end
    for (int i = 0; i < 8; i++) trap_win_oh[i] = &trap_beat[i];
    trap_win_v = |trap_cand_v;
  end

  ttg_onehot_mux #(.N(8), .W(IW))       u_trap_idx_mux (.sel(trap_win_oh), .data(trap_cand_idx), .out(trap_win_idx));
  ttg_onehot_mux #(.N(8), .W(ROB_XLEN)) u_trap_val_mux (.sel(trap_win_oh), .data(trap_cand_val), .out(trap_win_val));

  // When !trap_win_v, trap_win_oh == '0 so trap_win_idx/trap_win_val are already '0; flush_w is a single final gate.
  always_comb begin
    if (flush_w) begin
      trap_v_d   = 1'b0;
      trap_idx_d = '0;
      trap_val_d = '0;
    end else begin
      trap_v_d   = trap_win_v;
      trap_idx_d = trap_win_idx;
      trap_val_d = trap_win_val;
    end
  end

  // ---- trap / flush of the single-retired head ----
  rob_ref_trap_ctrl u_trap (
    .flush_act(flush_w), .interrupt_fire(interrupt_fire),
    .head_priv_illegal(h_priv_illegal),
    .single_uop(w_uop[0]), .ftq_resp_pc(ftq_resp_pc),
    .oldest_trap_val((trap_v_q && (trap_idx_q == head_w)) ? trap_val_q : '0),
    .head_inst_word(head_inst_word),
    .flush(bcast_flush), .exception(bcast_exception), .mret(bcast_mret), .sret(bcast_sret), .ecall(bcast_ecall),
    .fence(bcast_fence), .fence_i(bcast_fence_i),
    .page_fault_inst(bcast_page_fault_inst), .page_fault_load(bcast_page_fault_load),
    .page_fault_store(bcast_page_fault_store), .illegal_inst(bcast_illegal_inst), .breakpoint(bcast_breakpoint),
    .flush_self(bcast_flush_self),
    .rob2csr_commit(rob2csr_commit), .trap_val(bcast_trap_val), .pc(bcast_pc)
  );
  assign bcast_interrupt        = interrupt_fire;
  assign rob2csr_interrupt_resp = interrupt_fire;
  assign head_priv_illegal      = h_priv_illegal;

  // ---- next state (Rob::seq): flush > recovery > commit + enqueue ----
  logic [NB:0]             n_oh;
  logic [IW:0]             tail_norm, tail_rec, redir_sum;
  logic [IW:0]             head_cand [NB+1];
  logic [IW:0]             head_sel;
  logic [IW:0]             count_base, free_base, count_rec, free_rec;
  logic [COUNT_PACK_W-1:0] cnt_cand [NB+1];
  logic [COUNT_PACK_W-1:0] cnt_norm, cnt_rec_pack, cnt_flush_pack, cnt_d_pack;
  logic [NL-1:0]           rd_onehot_d [NB];
  logic [NB-1:0]           hb_oh_d, n_rot_oh;

  assign tail_norm  = tail_tag_q + (IW+1)'(m_fire);
  assign redir_sum  = {1'b0, dec_redirect_rob_idx} + (IW+1)'(m_fire) + (IW+1)'(1);
  assign tail_rec   = {hflag_w ^ br_wrap ^ redir_sum[IW], redir_sum[IW-1:0]};
  assign count_base = count_w + (IW+1)'(m_fire);
  assign free_base  = free_q  - (IW+1)'(m_fire);
  assign count_rec  = {1'b0, br_off} + (IW+1)'(1) + (IW+1)'(m_fire);
  assign free_rec   = (IW+1)'(ROB_NUM) - count_rec;

  for (genvar j = 0; j <= NB; j++) begin : g_next_cand
    logic [IW:0]   c_j, f_j;
    logic [NB-1:0] wi_j;
    assign head_cand[j] = head_tag_q + (IW+1)'(j);   // the flag flips when the head wraps
    assign c_j          = count_base - (IW+1)'(j);
    assign f_j          = free_base  + (IW+1)'(j);
    for (genvar k = 0; k < NB; k++) begin : g_wi
      assign wi_j[k] = c_j > (IW+1)'(k);
    end
    assign cnt_cand[j]  = {c_j, f_j, (c_j != '0), (c_j != (IW+1)'(ROB_NUM)), wi_j};
  end

  // Compute one-hot commit count directly in parallel with commit_valid (single_commit & group_go are disjoint).
  always_comb begin
    n_oh[0] = !single_commit && (!group_go || !ok[0]);
    n_oh[1] = single_commit || (group_go && ok[0] && !ok[1]);
    for (int j = 2; j < NB; j++) n_oh[j] = group_go && prefix[j-1] && !ok[j];
    n_oh[NB] = group_go && prefix[NB-1];
  end

  ttg_onehot_mux #(.N(NB + 1), .W(IW + 1))       u_head_sel (.sel(n_oh), .data(head_cand), .out(head_sel));
  ttg_onehot_mux #(.N(NB + 1), .W(COUNT_PACK_W)) u_cnt_sel  (.sel(n_oh), .data(cnt_cand),  .out(cnt_norm));

  always_comb begin
    logic [NB-1:0] wi_rec;
    for (int k = 0; k < NB; k++) wi_rec[k] = count_rec > (IW+1)'(k);
    cnt_rec_pack   = {count_rec, free_rec, (count_rec != '0), (count_rec != (IW+1)'(ROB_NUM)), wi_rec};
    cnt_flush_pack = {(IW+1)'(0), (IW+1)'(ROB_NUM), 1'b0, 1'b1, {NB{1'b0}}};
    if (flush_w) begin
      head_tag_d = '0;
      tail_tag_d = '0;
      cnt_d_pack = cnt_flush_pack;
    end else begin
      head_tag_d = head_sel;
      tail_tag_d = dec_mispred ? tail_rec : tail_norm;
      cnt_d_pack = dec_mispred ? cnt_rec_pack : cnt_norm;
    end
  end
  assign {count_d, free_d, nonempty_d, ready_d, w_in_d} = cnt_d_pack;

  // Incremental 1-level one-hot pointer updates (at most 1 entry retires per bank each cycle).
  always_comb begin
    for (int b = 0; b < NB; b++) begin
      if (flush_w)          rd_onehot_d[b] = NL'(1);
      else if (bank_clr[b]) rd_onehot_d[b] = {rd_onehot_q[b][NL-2:0], rd_onehot_q[b][NL-1]};
      else                  rd_onehot_d[b] = rd_onehot_q[b];
    end
    n_rot_oh[0] = n_oh[0] | n_oh[NB];
    for (int j = 1; j < NB; j++) n_rot_oh[j] = n_oh[j];
    if (flush_w) begin
      hb_oh_d = NB'(1);
    end else begin
      for (int b = 0; b < NB; b++) begin
        hb_oh_d[b] = 1'b0;
        for (int j = 0; j < NB; j++) hb_oh_d[b] = hb_oh_d[b] | (n_rot_oh[j] & hb_oh_q[(b - j + NB) % NB]);
      end
    end
  end

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      head_tag_q        <= '0;
      tail_tag_q        <= '0;
      count_q           <= '0;
      free_q            <= (IW+1)'(ROB_NUM);
      nonempty_q        <= 1'b0;
      ready_q           <= 1'b1;
      w_in_q            <= '0;
      for (int b = 0; b < NB; b++) rd_onehot_q[b] <= NL'(1);
      hb_oh_q           <= NB'(1);
      trap_v_q          <= 1'b0;
      trap_idx_q        <= '0;
      trap_val_q        <= '0;
      head_inst_valid_q <= 1'b0;
      head_incomplete_valid_q   <= 1'b0;
      head_incomplete_rob_idx_q <= '0;
    end else begin
      head_tag_q        <= head_tag_d;
      tail_tag_q        <= tail_tag_d;
      count_q           <= count_d;
      free_q            <= free_d;
      nonempty_q        <= nonempty_d;
      ready_q           <= ready_d;
      w_in_q            <= w_in_d;
      for (int b = 0; b < NB; b++) rd_onehot_q[b] <= rd_onehot_d[b];
      hb_oh_q           <= hb_oh_d;
      trap_v_q          <= trap_v_d;
      trap_idx_q        <= trap_idx_d;
      trap_val_q        <= trap_val_d;
      head_inst_valid_q <= nonempty && !flush_w && !commit_valid[0];
      if (flush_w || dec_mispred) begin
        head_incomplete_valid_q   <= 1'b0;
        head_incomplete_rob_idx_q <= '0;
      end else begin
        head_incomplete_valid_q   <= incpl_valid_w;
        head_incomplete_rob_idx_q <= incpl_rob_idx_w;
      end
    end
  end

`ifndef SYNTHESIS
  for (genvar b = 0; b < NB; b++) begin : g_sva_rd
    assert property (@(posedge clk) disable iff (!rst_n)
      rd_onehot_q[b] == (NL'(1) << (head_w[IW-1:BW] + LW'({1'b0, head_w[BW-1:0]} > (BW + 1)'(b)))));
  end
  assert property (@(posedge clk) disable iff (!rst_n) hb_oh_q == (NB'(1) << head_w[BW-1:0]));
  assert property (@(posedge clk) disable iff (!rst_n) count_q == (tail_tag_q - head_tag_q));
  assert property (@(posedge clk) disable iff (!rst_n) free_q == ((IW+1)'(ROB_NUM) - count_q));
  assert property (@(posedge clk) disable iff (!rst_n) nonempty_q == (count_q != '0));
  assert property (@(posedge clk) disable iff (!rst_n) ready_q == (count_q != (IW+1)'(ROB_NUM)));
  for (genvar k = 0; k < NB; k++) begin : g_sva_win
    assert property (@(posedge clk) disable iff (!rst_n) w_in_q[k] == (count_q > (IW+1)'(k)));
  end
  for (genvar i = 0; i < NB; i++) begin : g_sva_enq
    assert property (@(posedge clk) disable iff (!rst_n)
      fire_en[i] |-> (dis_rob_idx[i] == (tail_w + IW'(BW'(i) - enq_gap[i]))));
  end
  assert property (@(posedge clk) disable iff (!rst_n) $onehot0(trap_win_oh) && ((|trap_win_oh) == trap_win_v));
`endif

  // lint sink (Verilator ignores unused_* names)
  logic unused_ok;
  always_comb begin
    unused_ok = 1'b0;
    for (int i = 0; i < NB; i++) unused_ok = unused_ok ^ (^dis_trap_val[i][ROB_XLEN-1:32]);
  end

endmodule

`default_nettype wire


// ===== rtl/backend/rob/rob.sv (0d3fc5e) =====
// Ref: back-end/Rob.cpp  class Rob  (top level: adapts packed dis2rob / exu2rob structs to rob_core)
`default_nettype none

module rob_ref
  import ttg_cfg_pkg::*;
  import ttg_sram_pkg::*;
  import rob_ref_pkg::*;
  import dis_pkg::dis_rob_uop_t;
  import exu_ctrl_pkg::xc_rob_wb_t, exu_ctrl_pkg::xc_vio_req_t;
(
  input  logic                      clk,
  input  logic                      rst_n,
  input  logic [SRAM_SWEEP_AW-1:0]  rst_sw_addr,
`ifdef VERILATOR
  input  sram_cfg_t                 sram_cfg = DEFAULT_SRAM_CFG,
`else
  input  sram_cfg_t                 sram_cfg,
`endif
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
  input  logic [1:0]                csr_status_privilege,   // D01/D05/D07: committed privilege (0-level FF from u_csr)
  input  logic                      csr_status_mstatus_tvm, // D01/D07: committed mstatus.TVM (bit 20)
  input  logic                      csr_status_mstatus_tw,  // WFI: committed mstatus.TW (bit 21)
  input  logic                      csr_status_mstatus_tsr, // D05: committed mstatus.TSR (bit 22)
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
  logic                     head_priv_illegal;

  logic dec_mispred_eff;
  assign dec_mispred_eff = dec_bcast_mispred && !flush_pend;

  rob_ref_core u_core (
    .clk(clk), .rst_n(rst_n), .rst_sw_addr(rst_sw_addr), .sram_cfg(sram_cfg),
    .dec_mispred(dec_mispred_eff), .ren_walking(ren2rob_walking), .dec_redirect_rob_idx(dec_bcast_redirect_rob_idx),
    .interrupt_req(csr2rob_interrupt_req), .committed_store_pending(lsu2rob_committed_store_pending),
    .csr_status_privilege(csr_status_privilege),
    .csr_status_mstatus_tvm(csr_status_mstatus_tvm),
    .csr_status_mstatus_tw(csr_status_mstatus_tw),
    .csr_status_mstatus_tsr(csr_status_mstatus_tsr),
    .ftq_head(ftq_head),
    .ftq_resp_pc(ftq_rob_pc_resp_pc[0]),
    .dis_fire(dis2rob_dis_fire), .dis_rob_idx(dis_rob_idx), .dis_trap_val(dis_trap_val),
    .dis_uop(dis_uop), .wb(wb), .vio_req(vio_req),
    .rob2dis_stall(rob2dis_stall), .rob2dis_empty(rob2dis_empty), .rob2dis_ready(rob2dis_ready),
    .rob2dis_enq_idx(rob2dis_enq_idx), .rob2dis_rob_flag(rob2dis_rob_flag), .rob2dis_free(rob2dis_free),
    .rob2csr_commit(rob2csr_commit), .rob2csr_interrupt_resp(rob2csr_interrupt_resp),
    .commit_valid(commit_valid), .commit_rob_idx(commit_rob_idx), .commit_uop(commit_uop),
    .head_priv_illegal(head_priv_illegal),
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
      if (commit_valid[b] && !rob_is_exception(commit_uop[b]) &&
          !((b == 0) && head_priv_illegal) && !rob_bcast_interrupt && !rob_bcast_flush_self) begin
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
    assign rob_commit_uop_dest_en[b]          = commit_uop[b].dest_en;
    assign rob_commit_uop_func7[b]            = {commit_uop[b].is_amo_lr ? 5'b00010 : 5'b00000, 2'b00};
    assign rob_commit_uop_rob_idx[b]          = commit_rob_idx[b];
    assign rob_commit_uop_rob_flag[b]         = commit_uop[b].rob_flag;
    assign rob_commit_uop_stq_idx[b]          = commit_uop[b].stq_idx;
    assign rob_commit_uop_stq_flag[b]         = commit_uop[b].stq_flag;
    assign rob_commit_uop_page_fault_inst[b]  = commit_uop[b].pf_inst;
    assign rob_commit_uop_page_fault_load[b]  = commit_uop[b].pf_load;
    assign rob_commit_uop_page_fault_store[b] = commit_uop[b].pf_store;
    assign rob_commit_uop_illegal_inst[b]     = commit_uop[b].illegal_inst |
                                                ((b == 0) ? head_priv_illegal : 1'b0);
    assign rob_commit_uop_type[b]             = commit_uop[b].itype;
  end

endmodule

`default_nettype wire

