// Ref: back-end/Rob.cpp  class Rob  (types, constants and pure functions shared by the rob_* modules)
`default_nettype none

// waiver (reviewed): a package is linted standalone, where its constants and the whole-struct arguments of its
// classification functions look unused; every one of them is used by the rob_* modules.
/* verilator lint_off UNUSEDSIGNAL */
package rob_pkg;
  import ttg_cfg_pkg::*;
  import dis_pkg::INST_CSR, dis_pkg::INST_EBREAK, dis_pkg::INST_ECALL, dis_pkg::INST_FENCE, dis_pkg::INST_FENCE_I,
         dis_pkg::INST_MRET, dis_pkg::INST_SFENCE_INVAL, dis_pkg::INST_SFENCE_VMA, dis_pkg::INST_SRET,
         dis_pkg::INST_TYPE_W, dis_pkg::INST_WFI, dis_pkg::INST_WRS_NTO,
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
    logic                      ma_load;
    logic                      ma_store;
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
    logic                     ma_load;
    logic                     ma_store;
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
    logic                     ma_load;
    logic                     ma_store;
    logic                     sta_clr_load;  // STA fault: drop pf_load/ma_load on AMO pf_store/ma_store
    logic                     illegal;
    logic                     sets_flush;    // pre-reduced pf_inst|pf_load|pf_store|ma_load|ma_store|illegal
    logic [4:0]               fflags;
    logic                     fs_off;
  } rob_event_t;

  // ---- classification of a stored instruction (Rob.cpp anonymous namespace) ----
  function automatic logic rob_is_page_fault(input rob_entry_t e);
    return e.pf_inst | e.pf_load | e.pf_store;
  endfunction

  function automatic logic rob_is_exception(input rob_entry_t e);
    return rob_is_page_fault(e) | e.ma_load | e.ma_store | e.illegal_inst | (e.itype == INST_ECALL);
  endfunction

  function automatic logic rob_is_flush_inst(input rob_entry_t e);
    return (e.itype == INST_CSR) | (e.itype == INST_ECALL) | (e.itype == INST_MRET) | (e.itype == INST_SRET) |
           (e.itype == INST_SFENCE_VMA) | (e.itype == INST_FENCE_I) | (e.itype == INST_EBREAK) |
           rob_is_exception(e) | e.flush_self;
  endfunction

  function automatic logic rob_is_fence_inst(input rob_entry_t e);
    return (e.itype == INST_FENCE) | (e.itype == INST_FENCE_I) | (e.itype == INST_SFENCE_VMA) |
           (e.itype == INST_SFENCE_INVAL);
  endfunction

  function automatic logic rob_is_wfi(input rob_entry_t e);
    return (e.itype == INST_WFI) | (e.itype == INST_WRS_NTO);
  endfunction

  function automatic logic rob_is_complete(input rob_entry_t e);
    return e.pend_mask == '0;
  endfunction

  // D05/D07 + WFI/Zawrs/Svinval: ROB-head privilege/TVM/TW/TSR check (zero extra rob_entry_t bits).
  function automatic logic rob_is_sys_priv_illegal(input rob_entry_t e, input logic [1:0] priv,
                                                   input logic tvm, input logic tw, input logic tsr);
    logic mret_ill, sret_ill, sfence_ill, sfence_inval_ill, wfi_ill, wrs_nto_ill;
    mret_ill         = (e.itype == INST_MRET) && (priv != 2'd3);
    sret_ill         = (e.itype == INST_SRET) && ((priv == 2'd0) || ((priv == 2'd1) && tsr));
    sfence_ill       = (e.itype == INST_SFENCE_VMA) && ((priv == 2'd0) || ((priv == 2'd1) && tvm));
    sfence_inval_ill = (e.itype == INST_SFENCE_INVAL) && (priv == 2'd0);
    wfi_ill          = (e.itype == INST_WFI) && ((priv == 2'd0) || ((priv == 2'd1) && tw));
    wrs_nto_ill      = (e.itype == INST_WRS_NTO) && (priv != 2'd3) && tw;
    return mret_ill | sret_ill | sfence_ill | sfence_inval_ill | wfi_ill | wrs_nto_ill;
  endfunction

  // D01/D02 + Sstc/Zicntr: single ROB-head CSR legality check directly from ROB_INST_WORD SRAM output (zero ROB FFs).
  function automatic logic rob_is_csr_word_illegal(input logic [31:0] inst_word, input logic [1:0] priv,
                                                   input logic tvm, input logic menvcfg_stce,
                                                   input logic [2:0] mcounteren, input logic [2:0] scounteren);
    logic [11:0] csr_addr;
    logic [1:0]  csr_min_priv;
    logic        csr_we, csr_ro_we, is_satp, is_stimecmp, is_cycle, is_time, is_instret;
    logic        stimecmp_ill, is_cntr, cntr_en_s, cntr_en_u, cntr_ill;
    csr_addr     = inst_word[31:20];
    csr_min_priv = inst_word[29:28];
    csr_we       = (inst_word[13:12] == 2'b01) || (|inst_word[19:15]);
    csr_ro_we    = (inst_word[31:30] == 2'b11) && csr_we;
    is_satp      = (csr_addr == 12'h180);
    is_stimecmp  = (csr_addr == 12'h14d);
    is_cycle     = (csr_addr == 12'hc00);
    is_time      = (csr_addr == 12'hc01);
    is_instret   = (csr_addr == 12'hc02);
    stimecmp_ill = is_stimecmp && (priv == 2'd1) && !(menvcfg_stce && mcounteren[1]);
    is_cntr      = is_cycle | is_time | is_instret;
    cntr_en_s    = (is_cycle & mcounteren[0]) | (is_time & mcounteren[1]) | (is_instret & mcounteren[2]);
    cntr_en_u    = (is_cycle & scounteren[0]) | (is_time & scounteren[1]) | (is_instret & scounteren[2]);
    cntr_ill     = is_cntr && (((priv == 2'd1) && !cntr_en_s) || ((priv == 2'd0) && !(cntr_en_s && cntr_en_u)));
    return (priv < csr_min_priv) || csr_ro_we || (is_satp && (priv == 2'd1) && tvm) || stimecmp_ill || cntr_ill;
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
    logic has_mem_fault;
    logic mem_port;
    has_mem_fault = wb.pf_inst | wb.pf_load | wb.pf_store | wb.ma_load | wb.ma_store;
    mem_port = is_ld | is_sta;
    // Faulting AMO RMW load never wakes dest_preg, so its dependent STD (G2) cannot issue; clear G2 as well.
    ev.cplt_bit = cplt_bit | ((is_ld & (wb.pf_load | wb.ma_load)) ? CPLT_G2 : '0);
    ev.pf_inst = mem_port & wb.pf_inst;
    ev.pf_load = mem_port & wb.pf_load;
    ev.pf_store = mem_port & wb.pf_store;
    ev.ma_load = mem_port & wb.ma_load;
    ev.ma_store = mem_port & wb.ma_store;
    ev.sta_clr_load = is_sta & has_mem_fault;
    ev.illegal = wb.illegal;
    ev.sets_flush = ev.pf_inst | ev.pf_load | ev.pf_store | ev.ma_load | ev.ma_store | ev.illegal;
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
    nxt.ma_load = cur.ma_load | ev.ma_load;
    nxt.ma_store = cur.ma_store | ev.ma_store;
    // F/D: the FS = Off check is made when the instruction completes, against the committed mstatus (CSR writes and
    // traps flush the younger instructions, so a stale FS can only be seen by instructions that are discarded)
    nxt.illegal_inst = cur.illegal_inst | ev.illegal | (cur.fs_need & ev.fs_off);
    nxt.fflags = cur.fflags | ev.fflags;
    if (ev.sta_clr_load && (nxt.pf_store || nxt.ma_store)) begin
      nxt.pf_load = 1'b0;
      nxt.ma_load = 1'b0;
    end
    return nxt;
  endfunction

endpackage

`default_nettype wire
