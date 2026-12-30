`default_nettype none

// Directed unit tests for RV32 baseline (2d96516) bug fixes:
//   SEC1_1  : stlf_class 32-bit address end wraparound
//   SEC2_1  : JALR with funct3 != 0 must trap as illegal instruction
//   SEC2_2  : mtvec reserved mode (2/3) legalized to direct (0)
//   SEC2_3  : stvec reserved mode (2/3) legalized to direct (0)
//   SEC2_4  : mepc write mask clears bits [1:0] (no-C RV32)
//   SEC2_5  : sepc write mask clears bits [1:0] (no-C RV32)
//   SEC2_6  : medeleg write mask clears reserved bits (0x0000_b3ff)
//   SEC2_7  : M-mode ECALL always reports mcause=11 even if medeleg[8]=1
//   SEC2_8  : mret/sret clears mstatus.MPRV when returning to privilege < M
//   SEC2_9  : DTLB effective_priv honours MPRV in M-mode only
//   SEC2_10 : vectored tvec synchronous trap jumps to BASE (clears [1:0])
//   SEC2_11 : undelegated SSIP routes to M-mode (cause 1); delegated routes to S-mode
//   SEC2_12 : M-mode interrupt priority MEIP(11) > MSIP(3) > MTIP(7)
//   SEC2_EXTRA_csr_warl       : CSR WARL masks (mip, misa, mhartid, mstatus.MPP=2)
//   EXTRA_branch_load_store_f3: reserved funct3 on BRANCH / LOAD / STORE traps as illegal_inst
//   PRECOND_lrsc_flush        : lsu_lrsc clears reservation on global trap/interrupt/xRET flush
//   PRECOND_sys_fence_illegal : unknown SYSTEM encodings (CLS_SYS_NOP) and reserved MISC-MEM funct3 trap illegal
//   D09_csr_wbuf_flush        : trap/interrupt flush discards staged CSR write in csr_wbuf
//   D12_mip_seip_sw_ext       : mip.SEIP software bit preserved when external SEIP is low, OR'd when high
//   D13_mstatus_sd_ro         : mstatus/sstatus SD (bit 31) is read-only summary of FS/XS
//   D19_m_sync_no_deleg       : M-mode synchronous exceptions never delegate to S-mode
//   G01_G05_csr_avail         : 10 standard RO-0 CSRs (mvendorid..scounteren) decode legal and read 0
//   D01_csr_priv_tvm          : CSR privilege check & S-mode TVM=1 satp access trap illegal
//   D02_csr_ro_write          : write intent to read-only CSR (mhartid) traps illegal; zero-imm read legal
//   D05_xret_priv_tsr         : unauthorized MRET/SRET & S-mode TSR=1 SRET trap illegal
//   D07_sfence_priv_tvm       : U-mode & S-mode TVM=1 SFENCE.VMA trap illegal
//   MA_lsu_misaligned_detect  : LSU is_misaligned + LDQ/STQ skip TLB & set ma fault
//   MA_rob_csr_cause4_6_prio  : misaligned load/store/AMO -> cause 4/6, beats page fault, mtval=vaddr, medeleg
//   D08_bru_rob_csr_cause0    : misaligned taken JAL/JALR/BEQ -> cause 0, mepc=jump PC, mtval=target; NT BNE ok
//   MA_D08_ren_suppress_rd    : ren_commit_filter suppresses rd reclaim when rob_exception=1
//   D12_1_mip_seip_rmw        : mip.SEIP CSRRS/CSRRC RMW uses stored sw bit (external SEIP pin never latches into sw)
//   D13_1_mstatus_wpri_0_4    : mstatus/sstatus WPRI bits 0 and 4 are RO-0
//   D13_2_mstatus_xs_ro0      : mstatus/sstatus XS (bits 16:15) is RO-0
//   ZFINX_mstatus_fs_ro0      : mstatus/sstatus FS (bits 14:13) and SD (bit 31) are hardwired 0 per Zfinx
//   G06_counters_and_m1_rmw   : mcycle/mcycleh/minstret/minstreth decode, inc, rollover, write-prec, M1 atomic RMW
//   G07_decode_illegal_subenc : strict sub-decode legality on 0x13 (OP-IMM), 0x33 (OP), and 0x2F (AMO)
//   D22_dcache_s1_cancel      : dcache_s1 full-flush and selective branch-mispredict load retry cancellation
//   D21_axi_ic_haz_wb_ic      : axi_ic_haz unblocks DCache WB behind un-dispatched ICache read, keeps in-flight hazard
//   D21_axi_ic_stage_preempt  : axi_ic_stage read-by-read preemption (1-cycle hysteresis) & write-before-read same-line
//   D21_axi_ic_wb_dispatch_race     : full axi_interconnect T0/T1/T2 dispatch race (Scen 1 liveness + Scen 2 ordering)
//   D21_axi_ic_wb_read_preempt_race : full axi_interconnect same-tick pre_r_en + wr_acc[0] race
//   D21_axi_ic_wb_preempt_hysteresis: full axi_interconnect pre_r_q hysteresis aligned with u_wr.ready_q[0] race
module formal_fixes_tb;
  import ttg_cfg_pkg::*;
  import lsu_pkg::*;
  import csr_pkg::*;
  import tlb_mmu_pkg::*;
  import exu_fu_pkg::*;
  import rob_pkg::*;
  import ren_pkg::*;

  int fail_cnt = 0;

  task automatic check(input string name, input logic cond, input string msg);
    if (!cond) begin
      $display("FAIL [%s]: %s", name, msg);
      fail_cnt++;
    end else begin
      $display("PASS [%s]", name);
    end
  endtask

  // ---- Shared clock / reset ----
  logic clk = 1'b0;
  logic rst_n = 1'b0;
  always #5 clk = ~clk;

  // ---- DUT: csr_trap (SEC2_8) ----
  logic [31:0]     trap_regs [NREG];
  logic [NIRQ-1:0] trap_m_pending = '0, trap_m_s_pending = '0, trap_s_pending = '0;
  logic            trap_irq_resp = 1'b0, trap_mret = 1'b0, trap_sret = 1'b0;
  logic            trap_ecall = 1'b0, trap_pfi = 1'b0, trap_pfl = 1'b0, trap_pfs = 1'b0;
  logic            trap_mai = 1'b0, trap_mal = 1'b0, trap_mas = 1'b0;
  logic            trap_ill = 1'b0, trap_bp = 1'b0;
  logic [31:0]     trap_val = 32'd0, trap_pc_in = 32'd0;
  logic [1:0]      trap_priv;
  logic            trap_taken, xret_taken;
  logic [31:0]     trap_pc_out, trap_epc;
  logic            trap_wr_en [NREG];
  logic [31:0]     trap_wr_val [NREG];

  csr_trap u_csr_trap (
    .clk(clk), .rst_n(rst_n), .regs(trap_regs),
    .m_pending(trap_m_pending), .m_s_pending(trap_m_s_pending), .s_pending(trap_s_pending), .interrupt_resp(trap_irq_resp),
    .mret(trap_mret), .sret(trap_sret), .ecall(trap_ecall),
    .page_fault_inst(trap_pfi), .page_fault_load(trap_pfl), .page_fault_store(trap_pfs),
    .misaligned_inst(trap_mai), .misaligned_load(trap_mal), .misaligned_store(trap_mas),
    .illegal_inst(trap_ill), .breakpoint(trap_bp),
    .trap_val(trap_val), .pc(trap_pc_in),
    .privilege(trap_priv), .trap_taken(trap_taken), .trap_pc(trap_pc_out),
    .xret_taken(xret_taken), .epc(trap_epc), .wr_en(trap_wr_en), .wr_val(trap_wr_val)
  );

  // ---- DUT: csr_trap_target (SEC2_10) ----
  logic [31:0] tgt_tvec = 32'd0;
  logic        tgt_is_irq = 1'b0;
  logic [3:0]  tgt_cause = 4'd0;
  logic [31:0] tgt_pc;

  csr_trap_target u_csr_trap_target (
    .tvec(tgt_tvec), .is_interrupt(tgt_is_irq), .cause_code(tgt_cause), .target_pc(tgt_pc)
  );

  // ---- DUT: csr_irq + csr_trap_class (SEC2_7, SEC2_11, SEC2_12) ----
  logic [31:0]     irq_mstatus = 32'd0, irq_mie = 32'd0, irq_mip = 32'd0, irq_mideleg = 32'd0;
  logic [1:0]      irq_priv = PRV_M;
  logic [NIRQ-1:0] irq_m_pending, irq_m_s_pending, irq_s_pending;
  logic            irq_req;

  csr_irq u_csr_irq (
    .mstatus(irq_mstatus), .mie(irq_mie), .mip(irq_mip), .mideleg(irq_mideleg),
    .privilege(irq_priv), .m_pending(irq_m_pending), .m_s_pending(irq_m_s_pending),
    .s_pending(irq_s_pending), .interrupt_req(irq_req)
  );

  logic [1:0]      cls_priv = PRV_M;
  logic [31:0]     cls_medeleg = 32'd0;
  logic [NIRQ-1:0] cls_m_pending = '0, cls_m_s_pending = '0, cls_s_pending = '0;
  logic            cls_irq_resp = 1'b0, cls_ecall = 1'b0, cls_ill = 1'b0, cls_pfl = 1'b0;
  logic            cls_mai = 1'b0, cls_mal = 1'b0, cls_mas = 1'b0;
  logic            cls_m_trap, cls_s_trap, cls_m_is_irq, cls_s_is_irq;
  logic [3:0]      cls_m_code, cls_s_code;

  csr_trap_class u_csr_trap_class (
    .privilege(cls_priv), .medeleg(cls_medeleg),
    .m_pending(cls_m_pending), .m_s_pending(cls_m_s_pending), .s_pending(cls_s_pending),
    .interrupt_resp(cls_irq_resp), .ecall(cls_ecall),
    .page_fault_inst(1'b0), .page_fault_load(cls_pfl), .page_fault_store(1'b0),
    .misaligned_inst(cls_mai), .misaligned_load(cls_mal), .misaligned_store(cls_mas),
    .illegal_inst(cls_ill), .breakpoint(1'b0),
    .m_trap(cls_m_trap), .s_trap(cls_s_trap),
    .m_is_irq(cls_m_is_irq), .s_is_irq(cls_s_is_irq),
    .m_code(cls_m_code), .s_code(cls_s_code)
  );

  // ---- DUT: bru (D08) ----
  logic            bru_en = 1'b1, bru_consume = 1'b0, bru_src1_en = 1'b0, bru_pred_taken = 1'b0;
  logic [OP_W-1:0] bru_op = '0;
  logic [2:0]      bru_func3 = 3'd0;
  logic [31:0]     bru_src1 = 32'd0, bru_src2 = 32'd0, bru_pc = 32'd0, bru_imm = 32'd0, bru_next_pc = 32'd0;
  logic            bru_complete, bru_ready, bru_taken, bru_mispred;
  logic [31:0]     bru_diag_val;
  bru u_bru (
    .en(bru_en), .consume(bru_consume), .op(bru_op), .func3(bru_func3), .src1_en(bru_src1_en),
    .src1_rdata(bru_src1), .src2_rdata(bru_src2), .pc(bru_pc), .imm(bru_imm),
    .ftq_pred_taken(bru_pred_taken), .ftq_next_pc(bru_next_pc),
    .complete(bru_complete), .ready(bru_ready), .br_taken(bru_taken), .mispred(bru_mispred), .diag_val(bru_diag_val)
  );

  // ---- DUT: rob_trap_ctrl (MA & D08) ----
  logic            rtc_single_commit = 1'b0, rtc_irq_fire = 1'b0;
  rob_entry_t      rtc_uop = '0;
  logic [31:0]     rtc_pc_in = 32'd0;
  logic            rtc_flush, rtc_exc, rtc_mret, rtc_sret, rtc_ecall, rtc_fence, rtc_fence_i;
  logic            rtc_pfi, rtc_pfl, rtc_pfs, rtc_mai, rtc_mal, rtc_mas, rtc_ill, rtc_bp;
  logic            rtc_csr_commit, rtc_tval_vld;
  logic [31:0]     rtc_tval, rtc_pc_out;
  rob_trap_ctrl u_rob_trap_ctrl (
    .single_commit(rtc_single_commit), .interrupt_fire(rtc_irq_fire), .single_uop(rtc_uop), .ftq_resp_pc(rtc_pc_in),
    .flush(rtc_flush), .exception(rtc_exc), .mret(rtc_mret), .sret(rtc_sret), .ecall(rtc_ecall),
    .fence(rtc_fence), .fence_i(rtc_fence_i),
    .page_fault_inst(rtc_pfi), .page_fault_load(rtc_pfl), .page_fault_store(rtc_pfs),
    .misaligned_inst(rtc_mai), .misaligned_load(rtc_mal), .misaligned_store(rtc_mas),
    .illegal_inst(rtc_ill), .breakpoint(rtc_bp),
    .rob2csr_commit(rtc_csr_commit), .trap_val_valid(rtc_tval_vld), .trap_val(rtc_tval), .pc(rtc_pc_out)
  );

  // ---- DUT: ren_commit_filter (MA & D08 rd suppression) ----
  logic [COMMIT_WIDTH-1:0] rcf_valid = '0, rcf_dest_en = '0, rcf_reclaim;
  logic [INST_TYPE_WIDTH-1:0] rcf_itype [COMMIT_WIDTH];
  logic [$clog2(COMMIT_WIDTH+1)-1:0] rcf_rank [COMMIT_WIDTH], rcf_total;
  logic rcf_rob_exc = 1'b0;
  ren_commit_filter u_ren_cf (
    .commit_valid(rcf_valid), .commit_dest_en(rcf_dest_en),
    .commit_page_fault_inst('0), .commit_page_fault_load('0), .commit_page_fault_store('0),
    .commit_illegal_inst('0), .commit_inst_type(rcf_itype),
    .rob_interrupt(1'b0), .rob_exception(rcf_rob_exc),
    .reclaim(rcf_reclaim), .rank(rcf_rank), .total(rcf_total)
  );

  // ---- DUT: lsu_ldq_ent + lsu_stq_ent (MA skip-TLB check) ----
  ldq_agu_t  ldq_agu_ev = '0;
  ldq_al_t   ldq_al_ev  = '0;
  ld_state_t ldq_st_cur, ldq_st_rsp, ldq_st_agu, ldq_st_tlb, ldq_st_win, ldq_st_fl;
  ldq_fld_t  ldq_fld_cur, ldq_fld_e;
  logic [31:0] ldq_res_f;
  lsu_ldq_ent u_ldq_ent (
    .clk(clk), .rst_n(rst_n),
    .mm_ev('0), .dc_ev('0), .wb_go(1'b0), .agu_ev(ldq_agu_ev), .tr_ev('0), .tw_ev('0), .sf_ev('0),
    .al_ev(ldq_al_ev), .flush(1'b0), .mispred(1'b0), .dec_br_mask('0), .clear_mask('0), .iss_go(1'b0),
    .st_cur(ldq_st_cur), .st_rsp(ldq_st_rsp), .st_agu(ldq_st_agu), .st_tlb(ldq_st_tlb),
    .st_win(ldq_st_win), .st_fl(ldq_st_fl), .fld_cur(ldq_fld_cur), .fld_e(ldq_fld_e), .result_f(ldq_res_f)
  );

  stq_ex_t   stq_ex_ev = '0;
  stq_tw_t   stq_tw_ev = '0;
  stq_al_t   stq_al_ev = '0;
  st_state_t stq_st_cur, stq_st_dc, stq_st_exe, stq_st_tlb, stq_st_win, stq_st_al, stq_st_nx;
  stq_fld_t  stq_fld_cur, stq_fld_e;
  logic [RWW-1:0] stq_wait_dc, stq_wait_n;
  logic [BRW-1:0] stq_br_al;
  lsu_stq_ent u_stq_ent (
    .clk(clk), .rst_n(rst_n),
    .cm_go(1'b0), .flush(1'b0), .mm_go(1'b0), .dc_ev('0), .wk_go(1'b0), .wb_ev('0),
    .ex_ev(stq_ex_ev), .tr_ev('0), .tw_ev(stq_tw_ev), .al_ev(stq_al_ev), .clr_win(1'b0),
    .clear_mask('0), .is_ev('0),
    .st_cur(stq_st_cur), .st_dc(stq_st_dc), .st_exe(stq_st_exe), .st_tlb(stq_st_tlb),
    .st_win(stq_st_win), .st_al(stq_st_al), .st_nx(stq_st_nx),
    .fld_cur(stq_fld_cur), .fld_e(stq_fld_e), .wait_dc(stq_wait_dc), .wait_n(stq_wait_n), .br_al(stq_br_al)
  );

  // ---- DUT: csr_wbuf (D09) ----
  logic        wb_exe_we = 1'b0, wb_flush = 1'b0, wb_commit = 1'b0, wb_commit_fire;
  logic [11:0] wb_exe_idx = 12'd0, wb_pending_idx;
  logic [31:0] wb_exe_wdata = 32'd0, wb_exe_old_val = 32'd0, wb_commit_wdata, wb_commit_old_val;
  logic [1:0]  wb_exe_wcmd = 2'd0, wb_commit_wcmd;

  csr_wbuf u_csr_wbuf (
    .clk(clk), .rst_n(rst_n),
    .exe_we(wb_exe_we), .exe_idx(wb_exe_idx), .exe_wdata(wb_exe_wdata), .exe_wcmd(wb_exe_wcmd),
    .exe_old_val(wb_exe_old_val),
    .flush(wb_flush), .commit(wb_commit),
    .pending_idx(wb_pending_idx), .commit_fire(wb_commit_fire), .commit_wdata(wb_commit_wdata),
    .commit_wcmd(wb_commit_wcmd), .commit_old_val(wb_commit_old_val)
  );

  // ---- DUT: csr_regfile (SEC2_2..SEC2_6, SEC2_EXTRA, D12, D12.1, D13, D13.1, D13.2, Zfinx) ----
  logic        rf_trap_we [NREG];
  logic [31:0] rf_trap_wv [NREG];
  logic        rf_commit_fire = 1'b0;
  logic [11:0] rf_commit_idx = 12'd0;
  logic [31:0] rf_commit_wdata = 32'd0, rf_commit_old_val = 32'd0;
  logic [1:0]  rf_commit_wcmd = 2'b01;
  logic [RETIRE_CNT_W-1:0] rf_retire_cnt = '0;
  logic        rf_inj_seip_vld = 1'b0, rf_inj_seip = 1'b0;
  logic [31:0] rf_regs [NREG];

  csr_regfile u_csr_regfile (
    .clk(clk), .rst_n(rst_n),
    .trap_wr_en(rf_trap_we), .trap_wr_val(rf_trap_wv),
    .commit_fire(rf_commit_fire), .commit_idx(rf_commit_idx), .commit_wdata(rf_commit_wdata),
    .commit_wcmd(rf_commit_wcmd), .commit_old_val(rf_commit_old_val), .retire_cnt(rf_retire_cnt),
    .inj_external_valid(1'b0), .inj_external(1'b0),
    .inj_supervisor_external_valid(rf_inj_seip_vld), .inj_supervisor_external(rf_inj_seip),
    .inj_timer_valid(1'b0), .inj_timer(1'b0),
    .regs(rf_regs)
  );

  // ---- DUT: full csr (G06 counters & M1 atomic RMW) ----
  logic        csr_rst_n = 1'b0;
  logic        csr_exe_we = 1'b0, csr_exe_re = 1'b0, csr_rob_commit = 1'b0;
  logic [11:0] csr_exe_idx = 12'd0;
  logic [31:0] csr_exe_wdata = 32'd0;
  logic [1:0]  csr_exe_wcmd = 2'd0;
  logic [RETIRE_CNT_W-1:0] csr_retire_cnt = '0;
  logic        csr_rdata_vld, csr_irq_req, csr_epc_vld, csr_trap_vld;
  logic [31:0] csr_rdata, csr_epc, csr_trap_pc, csr_sstatus, csr_mstatus, csr_satp;
  logic [1:0]  csr_priv;

  csr u_csr (
    .clk(clk), .rst_n(csr_rst_n),
    .exe2csr_we(csr_exe_we), .exe2csr_re(csr_exe_re), .exe2csr_idx(csr_exe_idx),
    .exe2csr_wdata(csr_exe_wdata), .exe2csr_wcmd(csr_exe_wcmd),
    .rob_bcast_mret(1'b0), .rob_bcast_sret(1'b0), .rob_bcast_ecall(1'b0), .rob_bcast_breakpoint(1'b0),
    .rob_bcast_page_fault_inst(1'b0), .rob_bcast_page_fault_load(1'b0), .rob_bcast_page_fault_store(1'b0),
    .rob_bcast_misaligned_inst(1'b0), .rob_bcast_misaligned_load(1'b0), .rob_bcast_misaligned_store(1'b0),
    .rob_bcast_illegal_inst(1'b0), .rob_bcast_trap_val(32'd0), .rob_bcast_pc(32'd0),
    .rob2csr_interrupt_resp(1'b0), .rob2csr_commit(csr_rob_commit), .rob2csr_retire_cnt(csr_retire_cnt),
    .interrupt_inject_external_irq_pending_valid(1'b0), .interrupt_inject_external_irq_pending(1'b0),
    .interrupt_inject_supervisor_external_irq_pending_valid(1'b0), .interrupt_inject_supervisor_external_irq_pending(1'b0),
    .interrupt_inject_timer_irq_pending_valid(1'b0), .interrupt_inject_timer_irq_pending(1'b0),
    .csr2exe_rdata_vld(csr_rdata_vld), .csr2exe_rdata(csr_rdata),
    .csr2rob_interrupt_req(csr_irq_req), .csr2front_epc_vld(csr_epc_vld), .csr2front_epc(csr_epc),
    .csr2front_trap_pc_vld(csr_trap_vld), .csr2front_trap_pc(csr_trap_pc),
    .csr_status_sstatus(csr_sstatus), .csr_status_mstatus(csr_mstatus),
    .csr_status_satp(csr_satp), .csr_status_privilege(csr_priv)
  );

  // ---- DUT: dcache_s1 (D22 load cancel) ----
  logic                            dc_rst_n = 1'b0, dc_fr_valid = 1'b0;
  logic [dcache_pkg::NLD-1:0]      dc_ld_v = '0;
  logic [31:0]                     dc_ld_addr [dcache_pkg::NLD];
  logic [31:0]                     dc_ld_id   [dcache_pkg::NLD];
  logic                            dc_cancel_all = 1'b0;
  logic [dcache_pkg::LD_SLOT_N-1:0] dc_cancel_slot = '0;
  logic [dcache_pkg::NSLOT-1:0]    dc_slot_valid, dc_slot_replayed, dc_retry_issue;
  logic [31:0]                     dc_slot_addr [dcache_pkg::NSLOT];
  logic [31:0]                     dc_slot_id   [dcache_pkg::NSLOT];
  logic [31:0]                     dc_slot_data [dcache_pkg::NST];
  logic [3:0]                      dc_slot_strb [dcache_pkg::NST];
  logic [2:0]                      dc_icache_s2;
  logic                            dc_s2f_valid, dc_s2f_dirty, dc_same_fill;
  logic [dcache_pkg::MSHR_IDW-1:0] dc_s2f_id;
  logic [dcache_pkg::LINE_W-1:0]   dc_s2f_line;
  logic [dcache_pkg::LINE_BITS-1:0] dc_s2f_data;

  dcache_s1 u_dcache_s1 (
    .clk(clk), .rst_n(dc_rst_n),
    .ld_req_valid(dc_ld_v), .ld_req_addr(dc_ld_addr), .ld_req_id(dc_ld_id),
    .st_req_valid('0), .st_req_addr('{default: '0}), .st_req_data('{default: '0}),
    .st_req_strb('{default: '0}), .st_req_id('{default: '0}), .icache_req(3'd4),
    .ld_cancel_all(dc_cancel_all), .ld_cancel_slot(dc_cancel_slot),
    .blocked('0), .fr_valid(dc_fr_valid), .fr_line(26'h2000010), .fr_id('0), .fr_dirty(1'b0), .fr_data('0),
    .s2_fill_valid(1'b0), .mrg_en('0), .mrg_data('{default: '0}), .mrg_strb('{default: '0}), .mrg_word('{default: '0}),
    .slot_valid(dc_slot_valid), .slot_replayed(dc_slot_replayed), .slot_addr(dc_slot_addr), .slot_id(dc_slot_id),
    .slot_data(dc_slot_data), .slot_strb(dc_slot_strb), .icache_req_s2(dc_icache_s2), .retry_issue(dc_retry_issue),
    .s2f_valid(dc_s2f_valid), .s2f_id(dc_s2f_id), .s2f_dirty(dc_s2f_dirty), .s2f_line(dc_s2f_line),
    .s2f_data(dc_s2f_data), .same_fill(dc_same_fill)
  );

  // ---- DUT: axi_ic_haz & axi_ic_stage (D21) ----
  logic [31:0] haz_w_addr [axi_ic_pkg::NW];
  logic        haz_m_rd_v [axi_ic_pkg::NR];
  logic [31:0] haz_m_rd_a [axi_ic_pkg::NR];
  logic        haz_up_v   [axi_ic_pkg::NR];
  logic [31:0] haz_up_a   [axi_ic_pkg::NR];
  logic        haz_stg_rd_any = 1'b0;
  logic [31:0] haz_stg_rd_a = 32'd0;
  logic        haz_out [axi_ic_pkg::NW];

  axi_ic_haz u_axi_ic_haz (
    .w_addr(haz_w_addr), .m_rd_valid(haz_m_rd_v), .m_rd_addr(haz_m_rd_a),
    .up_v(haz_up_v), .up_addr(haz_up_a), .stage_rd_any(haz_stg_rd_any), .stage_rd_addr(haz_stg_rd_a),
    .hz_lookup_rd(1'b0), .hz_lookup_addr(32'd0), .lo_mem_rd_valid(1'b0), .lo_mem_rd_addr(32'd0),
    .hz_mshr_rd('{default: 1'b0}), .hz_mshr_line('{default: 32'd0}),
    .pr_v('0), .pr_line('{default: 26'd0}), .hazard(haz_out)
  );

  logic        stg_rst_n = 1'b0;
  logic        stg_rd_acc [axi_ic_pkg::NR];
  logic [31:0] stg_rd_a   [axi_ic_pkg::NR];
  logic [7:0]  stg_rd_sz  [axi_ic_pkg::NR];
  logic [3:0]  stg_rd_id  [axi_ic_pkg::NR];
  logic        stg_rd_byp [axi_ic_pkg::NR];
  logic        stg_wr_acc [axi_ic_pkg::NW];
  logic [31:0] stg_wr_a   [axi_ic_pkg::NW];
  logic [7:0]  stg_wr_sz  [axi_ic_pkg::NW];
  logic [3:0]  stg_wr_id  [axi_ic_pkg::NW];
  logic        stg_wr_byp [axi_ic_pkg::NW];
  logic [511:0] stg_wr_d  [axi_ic_pkg::NW];
  logic [63:0] stg_wr_strb [axi_ic_pkg::NW];
  logic        stg_lo_rd_rdy [axi_ic_pkg::NR];
  logic        stg_lo_wr_rdy [axi_ic_pkg::NW];
  logic        stg_up_v [axi_ic_pkg::NR];
  logic [31:0] stg_up_a [axi_ic_pkg::NR];
  logic [3:0]  stg_up_id [axi_ic_pkg::NR];
  logic        stg_rd_v [axi_ic_pkg::NR];
  logic [3:0]  stg_o_rd_id;
  logic        stg_o_rd_any;
  logic [31:0] stg_o_rd_a;
  logic        stg_wr_v [axi_ic_pkg::NW];
  logic [31:0] stg_li_a;
  logic [7:0]  stg_li_sz;
  logic [3:0]  stg_li_id;
  logic        stg_li_byp;
  logic [511:0] stg_li_wd;
  logic [63:0] stg_li_ws;
  logic        stg_acc_o1_rd [axi_ic_pkg::NR], stg_acc_new_rd [axi_ic_pkg::NR];
  logic [3:0]  stg_acc_o1_id [axi_ic_pkg::NR], stg_acc_new_id [axi_ic_pkg::NR];
  logic        stg_acc_o1_wr [axi_ic_pkg::NW], stg_acc_new_wr [axi_ic_pkg::NW];

  axi_ic_stage u_axi_ic_stage (
    .clk(clk), .rst_n(stg_rst_n), .phase0(1'b0),
    .rd_acc(stg_rd_acc), .rd_addr(stg_rd_a), .rd_size(stg_rd_sz), .rd_id(stg_rd_id), .rd_byp(stg_rd_byp),
    .wr_acc(stg_wr_acc), .wr_addr(stg_wr_a), .wr_size(stg_wr_sz), .wr_id(stg_wr_id), .wr_byp(stg_wr_byp),
    .wr_data(stg_wr_d), .wr_strb(stg_wr_strb),
    .lo_rd_ready(stg_lo_rd_rdy), .lo_wr_ready(stg_lo_wr_rdy),
    .up_v(stg_up_v), .up_addr(stg_up_a), .up_id(stg_up_id),
    .stg_rd_v(stg_rd_v), .stg_rd_id(stg_o_rd_id), .stg_rd_any(stg_o_rd_any), .stg_rd_addr(stg_o_rd_a),
    .stg_wr_v(stg_wr_v),
    .li_addr(stg_li_a), .li_size(stg_li_sz), .li_id(stg_li_id), .li_byp(stg_li_byp),
    .li_wdata(stg_li_wd), .li_wstrb(stg_li_ws),
    .acc_o1_rd(stg_acc_o1_rd), .acc_o1_id(stg_acc_o1_id), .acc_o1_wr(stg_acc_o1_wr),
    .acc_new_rd(stg_acc_new_rd), .acc_new_id(stg_acc_new_id), .acc_new_wr(stg_acc_new_wr)
  );

  // ---- DUT: full axi_interconnect (D21 same-tick WB/ICache dispatch & preemption races) ----
  logic         ic_rst_n = 1'b0;
  logic         ic_phase0 = 1'b1;
  logic         ic_m_rd_v [4];
  logic [31:0]  ic_m_rd_a [4];
  logic [7:0]   ic_m_rd_sz [4];
  logic [3:0]   ic_m_rd_id [4];
  logic         ic_m_rd_byp [4];
  logic         ic_m_wr_v [2];
  logic [31:0]  ic_m_wr_a [2];
  logic [511:0] ic_m_wr_d [2];
  logic [63:0]  ic_m_wr_strb [2];
  logic [7:0]   ic_m_wr_sz [2];
  logic [3:0]   ic_m_wr_id [2];
  logic         ic_m_wr_byp [2];
  logic         ic_lo_rd_rdy [4];
  logic         ic_lo_wr_rdy [2];
  logic         ic_m_rd_resp_v [4], ic_m_rd_acc [4], ic_m_rd_acc_new [4];
  logic [3:0]   ic_m_rd_resp_id [4], ic_m_rd_acc_id [4], ic_m_rd_acc_new_id [4];
  logic [511:0] ic_m_rd_resp_d [4];
  logic         ic_m_wr_acc_new [2], ic_m_wr_acc [2], ic_m_wr_resp_v [2];
  logic [3:0]   ic_m_wr_resp_id [2];
  logic [1:0]   ic_m_wr_resp_r [2];
  logic         ic_d_rready, ic_d_bready, ic_rd0_rdy, ic_rd3_rdy, ic_wr1_rdy;
  logic         ic_d_arvalid, ic_d_awvalid, ic_d_wvalid, ic_d_wlast;
  logic [5:0]   ic_d_arid, ic_d_awid;
  logic [31:0]  ic_d_araddr, ic_d_awaddr;
  logic [7:0]   ic_d_arlen, ic_d_awlen;
  logic [255:0] ic_d_wdata;
  logic [31:0]  ic_d_wstrb;
  logic         ic_li_rd_v [4], ic_li_rd_byp [4], ic_li_rd_resp_rdy [4];
  logic [31:0]  ic_li_rd_a [4];
  logic [7:0]   ic_li_rd_sz [4];
  logic [3:0]   ic_li_rd_id [4];
  logic         ic_li_wr_v [2], ic_li_wr_byp [2], ic_li_wr_resp_rdy [2];
  logic [31:0]  ic_li_wr_a [2];
  logic [511:0] ic_li_wr_d [2];
  logic [63:0]  ic_li_wr_strb [2];
  logic [7:0]   ic_li_wr_sz [2];
  logic [3:0]   ic_li_wr_id [2];
  logic         ic_li_mrd_rdy, ic_li_mrd_rv, ic_li_mwr_rdy, ic_li_mwr_rv;
  logic [511:0] ic_li_mrd_rd;
  logic [3:0]   ic_li_mrd_rid;
  logic [1:0]   ic_li_mwr_resp;

  axi_interconnect u_axi_ic (
    .clk(clk), .rst_n(ic_rst_n), .phase0(ic_phase0),
    .m_rd_valid(ic_m_rd_v), .m_rd_addr(ic_m_rd_a), .m_rd_size(ic_m_rd_sz),
    .m_rd_id(ic_m_rd_id), .m_rd_bypass(ic_m_rd_byp), .m_rd_resp_ready('{default: 1'b1}),
    .m_wr_valid(ic_m_wr_v), .m_wr_addr(ic_m_wr_a), .m_wr_data(ic_m_wr_d),
    .m_wr_strb(ic_m_wr_strb), .m_wr_size(ic_m_wr_sz), .m_wr_id(ic_m_wr_id),
    .m_wr_bypass(ic_m_wr_byp), .m_wr_resp_ready('{default: 1'b1}),
    .d_arready(1'b0), .d_rvalid(1'b0), .d_rid(6'd0), .d_rdata(256'd0),
    .d_awready(1'b0), .d_wready(1'b0), .d_bvalid(1'b0), .d_bid(6'd0), .d_bresp(2'd0),
    .lo_rd_req_ready(ic_lo_rd_rdy), .lo_rd_resp_valid('{default: 1'b0}),
    .lo_rd_resp_id('{default: 4'd0}), .lo_rd_resp_data('{default: 512'd0}),
    .lo_wr_req_ready(ic_lo_wr_rdy), .lo_wr_resp_valid('{default: 1'b0}),
    .lo_wr_resp_id('{default: 4'd0}), .lo_wr_resp_resp('{default: 2'd0}),
    .lo_mem_rd_req_valid(1'b0), .lo_mem_rd_req_addr(32'd0), .lo_mem_rd_req_size(8'd0), .lo_mem_rd_req_id(4'd0),
    .lo_mem_wr_req_valid(1'b0), .lo_mem_wr_req_addr(32'd0), .lo_mem_wr_req_data(512'd0),
    .lo_mem_wr_req_strb(64'd0), .lo_mem_wr_req_size(8'd0), .lo_mem_wr_req_id(4'd0),
    .hz_lookup_valid(1'b0), .hz_lookup_is_write(1'b0), .hz_lookup_addr(32'd0),
    .hz_lookup_master(2'd0), .hz_lookup_id(4'd0),
    .hz_rresp_fresh('{default: 1'b0}), .hz_rresp_valid('{default: 1'b0}), .hz_rresp_id('{default: 4'd0}),
    .hz_mshr_valid('{default: 1'b0}), .hz_mshr_is_write('{default: 1'b0}),
    .hz_mshr_master('{default: 2'd0}), .hz_mshr_id('{default: 4'd0}), .hz_mshr_line('{default: 32'd0}),
    .m_rd_resp_valid(ic_m_rd_resp_v), .m_rd_resp_id(ic_m_rd_resp_id), .m_rd_resp_data(ic_m_rd_resp_d),
    .m_rd_accepted(ic_m_rd_acc), .m_rd_accepted_id(ic_m_rd_acc_id),
    .m_rd_acc_new(ic_m_rd_acc_new), .m_rd_acc_new_id(ic_m_rd_acc_new_id),
    .m_wr_acc_new(ic_m_wr_acc_new), .m_wr_accepted(ic_m_wr_acc),
    .m_wr_resp_valid(ic_m_wr_resp_v), .m_wr_resp_id(ic_m_wr_resp_id), .m_wr_resp_resp(ic_m_wr_resp_r),
    .d_rready(ic_d_rready), .d_bready(ic_d_bready),
    .m_rd0_req_ready(ic_rd0_rdy), .m_rd3_req_ready(ic_rd3_rdy), .m_wr1_req_ready(ic_wr1_rdy),
    .d_arvalid(ic_d_arvalid), .d_arid(ic_d_arid), .d_araddr(ic_d_araddr), .d_arlen(ic_d_arlen),
    .d_awvalid(ic_d_awvalid), .d_awid(ic_d_awid), .d_awaddr(ic_d_awaddr), .d_awlen(ic_d_awlen),
    .d_wvalid(ic_d_wvalid), .d_wdata(ic_d_wdata), .d_wstrb(ic_d_wstrb), .d_wlast(ic_d_wlast),
    .li_rd_valid(ic_li_rd_v), .li_rd_addr(ic_li_rd_a), .li_rd_size(ic_li_rd_sz),
    .li_rd_id(ic_li_rd_id), .li_rd_bypass(ic_li_rd_byp), .li_rd_resp_ready(ic_li_rd_resp_rdy),
    .li_wr_valid(ic_li_wr_v), .li_wr_addr(ic_li_wr_a), .li_wr_data(ic_li_wr_d),
    .li_wr_strb(ic_li_wr_strb), .li_wr_size(ic_li_wr_sz), .li_wr_id(ic_li_wr_id),
    .li_wr_bypass(ic_li_wr_byp), .li_wr_resp_ready(ic_li_wr_resp_rdy),
    .li_mem_rd_req_ready(ic_li_mrd_rdy), .li_mem_rd_resp_valid(ic_li_mrd_rv),
    .li_mem_rd_resp_data(ic_li_mrd_rd), .li_mem_rd_resp_id(ic_li_mrd_rid),
    .li_mem_wr_req_ready(ic_li_mwr_rdy), .li_mem_wr_resp_valid(ic_li_mwr_rv), .li_mem_wr_resp(ic_li_mwr_resp)
  );

  // ---- DUT: csr_read (G01..G05) ----
  logic [11:0] rd_csr_idx = 12'd0;
  logic [31:0] rd_csr_data;
  csr_read u_csr_read (.idx(rd_csr_idx), .regs(rf_regs), .rdata(rd_csr_data));

  // ---- DUT: lsu_lrsc (PRECOND_lrsc_flush) ----
  logic           lrsc_valid_q, lrsc_valid_i = 1'b0, lrsc_flush = 1'b0, lrsc_pf = 1'b0, lrsc_mispred = 1'b0;
  logic [31:0]    lrsc_addr_q, lrsc_addr_i = 32'd0;
  logic [BRW-1:0] lrsc_br_q, lrsc_br_i = '0, lrsc_dec_bm = '0, lrsc_clr_bm = '0;

  lsu_lrsc u_lsu_lrsc (
    .clk(clk), .rst_n(rst_n),
    .valid_q(lrsc_valid_q), .addr_q(lrsc_addr_q), .br_q(lrsc_br_q),
    .valid_i(lrsc_valid_i), .addr_i(lrsc_addr_i), .br_i(lrsc_br_i),
    .flush(lrsc_flush), .pf_clear(lrsc_pf), .mispred(lrsc_mispred),
    .dec_br_mask(lrsc_dec_bm), .clear_mask(lrsc_clr_bm)
  );

  // ---- DUT: idu_ctrl_decode (SEC2_1, EXTRA, D01, D02, D05, D07) ----
  logic [31:0] dec_inst = 32'd0;
  logic [1:0]  dec_priv = PRV_M;
  logic        dec_tvm = 1'b0, dec_tsr = 1'b0;
  logic [4:0]  dec_uop_type;
  logic        dec_dest_en, dec_src1_en, dec_src2_en, dec_src1_is_pc, dec_src2_is_imm, dec_is_atomic;
  logic [2:0]  dec_func3;
  logic [5:0]  dec_dest_areg, dec_src1_areg, dec_src2_areg;
  logic        dec_illegal, dec_is_branch;
  logic [6:0]  dec_imm_sel;

  idu_ctrl_decode u_idu_ctrl_decode (
    .inst(dec_inst), .privilege(dec_priv), .mstatus_tvm(dec_tvm), .mstatus_tsr(dec_tsr),
    .uop_type(dec_uop_type),
    .dest_en(dec_dest_en), .src1_en(dec_src1_en), .src2_en(dec_src2_en),
    .src1_is_pc(dec_src1_is_pc), .src2_is_imm(dec_src2_is_imm), .is_atomic(dec_is_atomic),
    .func3(dec_func3), .dest_areg(dec_dest_areg), .src1_areg(dec_src1_areg), .src2_areg(dec_src2_areg),
    .illegal_inst(dec_illegal), .is_branch(dec_is_branch), .imm_sel(dec_imm_sel)
  );

  initial begin
    for (int r = 0; r < NREG; r++) begin
      trap_regs[r]  = 32'd0;
      rf_trap_we[r] = 1'b0;
      rf_trap_wv[r] = 32'd0;
    end

    // Reset sequence
    rst_n = 1'b0;
    repeat (2) @(posedge clk);
    rst_n = 1'b1;
    @(posedge clk);

    // =========================================================================
    // [一.1] stlf_class 32-bit address wraparound
    // =========================================================================
    begin
      logic [1:0] r_lb, r_lh, r_lw, r_cover, r_part;
      r_lb    = stlf_class(32'hffff_ffff, 2'b00, 32'h0000_0000, 2'b00);
      r_lh    = stlf_class(32'hffff_fffe, 2'b01, 32'h0000_0000, 2'b00);
      r_lw    = stlf_class(32'hffff_fffc, 2'b10, 32'h0000_0000, 2'b00);
      r_cover = stlf_class(32'hffff_ffff, 2'b00, 32'hffff_fffc, 2'b10);
      r_part  = stlf_class(32'hffff_fffc, 2'b10, 32'hffff_fffe, 2'b01);
      check("SEC1_1_stlf_wrap",
            (r_lb == 2'd0) && (r_lh == 2'd0) && (r_lw == 2'd0) &&
            (r_cover == 2'd1) && (r_part == 2'd2),
            $sformatf("lb=%0d lh=%0d lw=%0d cover=%0d part=%0d", r_lb, r_lh, r_lw, r_cover, r_part));
    end

    // =========================================================================
    // [二.1] JALR with funct3 != 0 must be illegal_inst
    // =========================================================================
    begin
      logic ill_ok, ill_bad1, ill_bad7;
      dec_inst = 32'h0000_0067; #1; ill_ok   = dec_illegal;
      dec_inst = 32'h0000_1067; #1; ill_bad1 = dec_illegal;
      dec_inst = 32'h0000_7067; #1; ill_bad7 = dec_illegal;
      check("SEC2_1_jalr_funct3",
            (!ill_ok) && ill_bad1 && ill_bad7,
            $sformatf("f3=0:%0b f3=1:%0b f3=7:%0b", ill_ok, ill_bad1, ill_bad7));
    end

    // =========================================================================
    // [二.2] mtvec reserved mode (2/3) legalized to direct (0)
    // =========================================================================
    begin
      logic [31:0] mtvec_m2, mtvec_m1;
      @(negedge clk);
      rf_commit_fire = 1'b1; rf_commit_idx = 12'h305; rf_commit_wdata = 32'h0000_0102;
      @(posedge clk); #1; mtvec_m2 = rf_regs[R_MTVEC];
      @(negedge clk);
      rf_commit_idx = 12'h305; rf_commit_wdata = 32'h0000_0101;
      @(posedge clk); #1; mtvec_m1 = rf_regs[R_MTVEC];
      @(negedge clk); rf_commit_fire = 1'b0;
      check("SEC2_2_mtvec_mode2",
            (mtvec_m2 == 32'h0000_0100) && (mtvec_m1 == 32'h0000_0101),
            $sformatf("mtvec_m2=0x%08x mtvec_m1=0x%08x", mtvec_m2, mtvec_m1));
    end

    // =========================================================================
    // [二.3] stvec reserved mode (2/3) legalized to direct (0)
    // =========================================================================
    begin
      logic [31:0] stvec_m2, stvec_m3;
      @(negedge clk);
      rf_commit_fire = 1'b1; rf_commit_idx = 12'h105; rf_commit_wdata = 32'h0000_0202;
      @(posedge clk); #1; stvec_m2 = rf_regs[R_STVEC];
      @(negedge clk);
      rf_commit_idx = 12'h105; rf_commit_wdata = 32'h0000_0203;
      @(posedge clk); #1; stvec_m3 = rf_regs[R_STVEC];
      @(negedge clk); rf_commit_fire = 1'b0;
      check("SEC2_3_stvec_mode2",
            (stvec_m2 == 32'h0000_0200) && (stvec_m3 == 32'h0000_0200),
            $sformatf("stvec_m2=0x%08x stvec_m3=0x%08x", stvec_m2, stvec_m3));
    end

    // =========================================================================
    // [二.4] mepc write mask clears bits [1:0]
    // =========================================================================
    begin
      @(negedge clk);
      rf_commit_fire = 1'b1; rf_commit_idx = 12'h341; rf_commit_wdata = 32'h1234_567f;
      @(posedge clk); #1;
      @(negedge clk); rf_commit_fire = 1'b0;
      check("SEC2_4_mepc_align",
            (rf_regs[R_MEPC] == 32'h1234_567c),
            $sformatf("mepc=0x%08x", rf_regs[R_MEPC]));
    end

    // =========================================================================
    // [二.5] sepc write mask clears bits [1:0]
    // =========================================================================
    begin
      @(negedge clk);
      rf_commit_fire = 1'b1; rf_commit_idx = 12'h141; rf_commit_wdata = 32'h0000_0001;
      @(posedge clk); #1;
      @(negedge clk); rf_commit_fire = 1'b0;
      check("SEC2_5_sepc_align",
            (rf_regs[R_SEPC] == 32'h0000_0000),
            $sformatf("sepc=0x%08x", rf_regs[R_SEPC]));
    end

    // =========================================================================
    // [二.6] medeleg write mask clears reserved bits (0x0000_b3ff)
    // =========================================================================
    begin
      @(negedge clk);
      rf_commit_fire = 1'b1; rf_commit_idx = 12'h302; rf_commit_wdata = 32'hffff_ffff;
      @(posedge clk); #1;
      @(negedge clk); rf_commit_fire = 1'b0;
      check("SEC2_6_medeleg_warl",
            (rf_regs[R_MEDELEG] == 32'h0000_b3ff),
            $sformatf("medeleg=0x%08x", rf_regs[R_MEDELEG]));
    end

    // =========================================================================
    // [二.7] M-mode ECALL with medeleg[8]=1 must still report mcause=11
    // =========================================================================
    begin
      cls_priv      = PRV_M;
      cls_medeleg   = (32'd1 << MEDELEG_U_ECALL);
      cls_m_pending = '0; cls_m_s_pending = '0; cls_s_pending = '0;
      cls_irq_resp  = 1'b0; cls_ecall = 1'b1;
      #1;
      check("SEC2_7_m_ecall_cause",
            cls_m_trap && !cls_m_is_irq && (cls_m_code == 4'd11),
            $sformatf("m_trap=%0b m_is_irq=%0b m_code=%0d", cls_m_trap, cls_m_is_irq, cls_m_code));
      cls_ecall = 1'b0;
    end

    // =========================================================================
    // [二.8] mret/sret must clear mstatus.MPRV when returning to privilege < M
    // =========================================================================
    begin
      logic mprv_to_s, mprv_to_u, mprv_to_m, mprv_sret;
      trap_regs[R_MSTATUS] = (32'd1 << 17) | (32'd1 << 11);
      trap_mret = 1'b1; trap_sret = 1'b0; #1; mprv_to_s = trap_wr_val[R_MSTATUS][17];
      trap_regs[R_MSTATUS] = (32'd1 << 17) | (32'd0 << 11);
      #1; mprv_to_u = trap_wr_val[R_MSTATUS][17];
      trap_regs[R_MSTATUS] = (32'd1 << 17) | (32'd3 << 11);
      #1; mprv_to_m = trap_wr_val[R_MSTATUS][17];
      trap_regs[R_MSTATUS] = (32'd1 << 17) | (32'd1 << 8);
      trap_mret = 1'b0; trap_sret = 1'b1; #1; mprv_sret = trap_wr_val[R_MSTATUS][17];
      trap_sret = 1'b0;
      check("SEC2_8_xret_mprv",
            (mprv_to_s == 1'b0) && (mprv_to_u == 1'b0) && (mprv_to_m == 1'b1) && (mprv_sret == 1'b0),
            $sformatf("mret->S:%0b mret->U:%0b mret->M:%0b sret:%0b", mprv_to_s, mprv_to_u, mprv_to_m, mprv_sret));
    end

    // =========================================================================
    // [二.9] DTLB effective_priv: MPRV only applies in M-mode
    // =========================================================================
    begin
      logic [1:0] ep_s_ld, ep_u_st, ep_m_ld, ep_m_if;
      ep_s_ld = effective_priv(ACC_LOAD,  PRV_S, 1'b1, PRV_M);
      ep_u_st = effective_priv(ACC_STORE, PRV_U, 1'b1, PRV_M);
      ep_m_ld = effective_priv(ACC_LOAD,  PRV_M, 1'b1, PRV_S);
      ep_m_if = effective_priv(ACC_FETCH, PRV_M, 1'b1, PRV_S);
      check("SEC2_9_dtlb_mprv",
            (ep_s_ld == PRV_S) && (ep_u_st == PRV_U) && (ep_m_ld == PRV_S) && (ep_m_if == PRV_M),
            $sformatf("S_ld=%0d U_st=%0d M_ld=%0d M_if=%0d", ep_s_ld, ep_u_st, ep_m_ld, ep_m_if));
    end

    // =========================================================================
    // [二.10] csr_trap_target: vectored tvec synchronous trap clears [1:0]
    // =========================================================================
    begin
      logic [31:0] sync_vec, irq_vec, sync_dir;
      tgt_tvec = 32'h0000_0101; tgt_is_irq = 1'b0; tgt_cause = 4'd2; #1; sync_vec = tgt_pc;
      tgt_tvec = 32'h0000_0101; tgt_is_irq = 1'b1; tgt_cause = 4'd7; #1; irq_vec  = tgt_pc;
      tgt_tvec = 32'h0000_0100; tgt_is_irq = 1'b0; tgt_cause = 4'd2; #1; sync_dir = tgt_pc;
      check("SEC2_10_tvec_sync",
            (sync_vec == 32'h0000_0100) && (irq_vec == 32'h0000_011c) && (sync_dir == 32'h0000_0100),
            $sformatf("sync_vec=0x%08x irq_vec=0x%08x sync_dir=0x%08x", sync_vec, irq_vec, sync_dir));
    end

    // =========================================================================
    // [二.11] Undelegated SSIP routes to M-mode (cause 1); delegated routes to S-mode
    // =========================================================================
    begin
      logic       undel_m_trap, undel_s_trap, del_m_trap, del_s_trap;
      logic [3:0] undel_m_code, del_s_code;
      irq_priv = PRV_S; irq_mstatus = (32'd1 << MSTATUS_SIE);
      irq_mie  = (32'd1 << 1); irq_mip = (32'd1 << 1); irq_mideleg = 32'd0;
      #1;
      cls_priv = PRV_S; cls_medeleg = 32'd0; cls_irq_resp = 1'b1;
      cls_m_pending = irq_m_pending; cls_m_s_pending = irq_m_s_pending; cls_s_pending = irq_s_pending;
      #1;
      undel_m_trap = cls_m_trap; undel_s_trap = cls_s_trap; undel_m_code = cls_m_code;

      irq_mideleg = (32'd1 << 1);
      #1;
      cls_m_pending = irq_m_pending; cls_m_s_pending = irq_m_s_pending; cls_s_pending = irq_s_pending;
      #1;
      del_m_trap = cls_m_trap; del_s_trap = cls_s_trap; del_s_code = cls_s_code;
      cls_m_pending = '0; cls_m_s_pending = '0; cls_s_pending = '0; cls_irq_resp = 1'b0;

      check("SEC2_11_ssip_routing",
            undel_m_trap && !undel_s_trap && (undel_m_code == 4'd1) &&
            !del_m_trap && del_s_trap && (del_s_code == 4'd1),
            $sformatf("undel(m=%0b,s=%0b,mc=%0d) del(m=%0b,s=%0b,sc=%0d)",
                      undel_m_trap, undel_s_trap, undel_m_code, del_m_trap, del_s_trap, del_s_code));
    end

    // =========================================================================
    // [二.12] M-mode interrupt priority: MEIP(11) > MSIP(3) > MTIP(7)
    // =========================================================================
    begin
      logic [3:0] code_meip_msip, code_msip_mtip;
      cls_priv = PRV_M; cls_medeleg = 32'd0; cls_irq_resp = 1'b1;
      cls_m_pending = 3'b101; #1; code_meip_msip = cls_m_code;
      cls_m_pending = 3'b011; #1; code_msip_mtip = cls_m_code;
      cls_m_pending = '0; cls_irq_resp = 1'b0;
      check("SEC2_12_meip_msip_prio",
            (code_meip_msip == 4'd11) && (code_msip_mtip == 4'd3),
            $sformatf("MEIP+MSIP=%0d MSIP+MTIP=%0d", code_meip_msip, code_msip_mtip));
    end

    // =========================================================================
    // [二.补充] CSR WARL masks: mip, misa, mhartid, mstatus.MPP=2
    // =========================================================================
    begin
      logic [31:0] v_mip, v_misa, v_mhartid;
      logic [1:0]  v_mpp;
      @(negedge clk);
      rf_commit_fire = 1'b1; rf_commit_idx = 12'h344; rf_commit_wdata = 32'hffff_ffff;
      @(posedge clk); #1; v_mip = rf_regs[R_MIP];
      @(negedge clk);
      rf_commit_idx = 12'h301; rf_commit_wdata = 32'h0000_0000;
      @(posedge clk); #1; v_misa = rf_regs[R_MISA];
      @(negedge clk);
      rf_commit_idx = 12'hf14; rf_commit_wdata = 32'hdead_beef;
      @(posedge clk); #1; v_mhartid = rf_regs[R_MHARTID];
      @(negedge clk);
      rf_commit_idx = 12'h300; rf_commit_wdata = (32'd2 << 11);
      @(posedge clk); #1; v_mpp = rf_regs[R_MSTATUS][12:11];
      @(negedge clk); rf_commit_fire = 1'b0;
      check("SEC2_EXTRA_csr_warl",
            (v_mip == 32'h0000_0222) && (v_misa == MISA_RESET) &&
            (v_mhartid == 32'd0) && (v_mpp == PRV_U),
            $sformatf("mip=0x%08x misa=0x%08x mhartid=0x%08x mpp=%0d", v_mip, v_misa, v_mhartid, v_mpp));
    end

    // =========================================================================
    // [额外收紧] Reserved funct3 on BRANCH / LOAD / STORE must trap as illegal_inst
    // =========================================================================
    begin
      logic br_ok, br_bad2, br_bad3, ld_ok, ld_bad3, ld_bad6, ld_bad7, st_ok, st_bad3, st_bad7;
      dec_inst = {17'd0, 3'b000, 5'd0, 7'b1100011}; #1; br_ok   = dec_illegal;
      dec_inst = {17'd0, 3'b010, 5'd0, 7'b1100011}; #1; br_bad2 = dec_illegal;
      dec_inst = {17'd0, 3'b011, 5'd0, 7'b1100011}; #1; br_bad3 = dec_illegal;
      dec_inst = {17'd0, 3'b010, 5'd0, 7'b0000011}; #1; ld_ok   = dec_illegal;
      dec_inst = {17'd0, 3'b011, 5'd0, 7'b0000011}; #1; ld_bad3 = dec_illegal;
      dec_inst = {17'd0, 3'b110, 5'd0, 7'b0000011}; #1; ld_bad6 = dec_illegal;
      dec_inst = {17'd0, 3'b111, 5'd0, 7'b0000011}; #1; ld_bad7 = dec_illegal;
      dec_inst = {17'd0, 3'b010, 5'd0, 7'b0100011}; #1; st_ok   = dec_illegal;
      dec_inst = {17'd0, 3'b011, 5'd0, 7'b0100011}; #1; st_bad3 = dec_illegal;
      dec_inst = {17'd0, 3'b111, 5'd0, 7'b0100011}; #1; st_bad7 = dec_illegal;
      check("EXTRA_branch_load_store_f3",
            (!br_ok) && br_bad2 && br_bad3 &&
            (!ld_ok) && ld_bad3 && ld_bad6 && ld_bad7 &&
            (!st_ok) && st_bad3 && st_bad7,
            $sformatf("br=%0b/%0b/%0b ld=%0b/%0b/%0b/%0b st=%0b/%0b/%0b",
                      br_ok, br_bad2, br_bad3, ld_ok, ld_bad3, ld_bad6, ld_bad7, st_ok, st_bad3, st_bad7));
    end

    // =========================================================================
    // [前提收紧] lsu_lrsc clears reservation on global flush (trap/interrupt/xRET)
    // =========================================================================
    begin
      logic v_armed, v_after_flush;
      @(negedge clk);
      lrsc_valid_i = 1'b1; lrsc_addr_i = 32'h8000_1000; lrsc_br_i = '0; lrsc_flush = 1'b0;
      @(posedge clk); #1; v_armed = lrsc_valid_q;
      @(negedge clk);
      lrsc_valid_i = 1'b1; lrsc_flush = 1'b1;
      @(posedge clk); #1; v_after_flush = lrsc_valid_q;
      @(negedge clk); lrsc_valid_i = 1'b0; lrsc_flush = 1'b0;
      check("PRECOND_lrsc_flush",
            v_armed && !v_after_flush,
            $sformatf("armed=%0b after_flush=%0b", v_armed, v_after_flush));
    end

    // =========================================================================
    // [前提收紧] Unknown SYSTEM encodings and reserved MISC-MEM funct3 trap illegal
    // =========================================================================
    begin
      logic fence_ok, fencei_ok, fence_bad2, fence_bad7, sys_bad_uret, sys_bad_f4;
      dec_inst = 32'h0ff0_000f; #1; fence_ok     = dec_illegal; // FENCE (f3=000) -> legal
      dec_inst = 32'h0000_100f; #1; fencei_ok    = dec_illegal; // FENCE.I (f3=001) -> legal
      dec_inst = 32'h0000_200f; #1; fence_bad2   = dec_illegal; // MISC-MEM f3=010 -> illegal
      dec_inst = 32'h0000_700f; #1; fence_bad7   = dec_illegal; // MISC-MEM f3=111 -> illegal
      dec_inst = 32'h0020_0073; #1; sys_bad_uret = dec_illegal; // URET (unknown SYSTEM) -> illegal
      dec_inst = 32'h0000_4073; #1; sys_bad_f4   = dec_illegal; // SYSTEM f3=100 -> illegal
      check("PRECOND_sys_fence_illegal",
            (!fence_ok) && (!fencei_ok) && fence_bad2 && fence_bad7 && sys_bad_uret && sys_bad_f4,
            $sformatf("f=%0b fi=%0b f2=%0b f7=%0b uret=%0b f4=%0b",
                      fence_ok, fencei_ok, fence_bad2, fence_bad7, sys_bad_uret, sys_bad_f4));
    end

    // =========================================================================
    // [D09] csr_wbuf flush discards cancelled CSR write on trap/interrupt
    // =========================================================================
    begin
      logic fire_after_flush;
      @(negedge clk);
      wb_exe_we = 1'b1; wb_exe_idx = 12'h340; wb_exe_wdata = 32'd7; wb_flush = 1'b0; wb_commit = 1'b0;
      @(posedge clk);
      @(negedge clk);
      wb_exe_we = 1'b0; wb_flush = 1'b1; // interrupt cancels staged write
      @(posedge clk);
      @(negedge clk);
      wb_flush = 1'b0; wb_commit = 1'b1; // later commit in trap handler must NOT fire cancelled write
      #1; fire_after_flush = wb_commit_fire;
      @(posedge clk);
      @(negedge clk); wb_commit = 1'b0;
      check("D09_csr_wbuf_flush", !fire_after_flush, $sformatf("fire_after_flush=%0b", fire_after_flush));
    end

    // =========================================================================
    // [D12] mip.SEIP software bit preserved when external SEIP is low, OR'd when high
    // =========================================================================
    begin
      logic seip_sw_with_ext0, seip_ext1_with_sw0;
      @(negedge clk);
      rf_commit_fire = 1'b1; rf_commit_idx = 12'h344; rf_commit_wdata = (32'd1 << MIP_SEIP);
      rf_inj_seip_vld = 1'b1; rf_inj_seip = 1'b0;
      @(posedge clk); #1; seip_sw_with_ext0 = rf_regs[R_MIP][MIP_SEIP];
      @(negedge clk);
      rf_commit_wdata = 32'd0; rf_inj_seip = 1'b1;
      @(posedge clk); #1; seip_ext1_with_sw0 = rf_regs[R_MIP][MIP_SEIP];
      @(negedge clk);
      rf_commit_fire = 1'b0; rf_inj_seip = 1'b0;
      @(posedge clk);
      @(negedge clk); rf_inj_seip_vld = 1'b0;
      check("D12_mip_seip_sw_ext",
            seip_sw_with_ext0 && seip_ext1_with_sw0,
            $sformatf("sw1_ext0=%0b sw0_ext1=%0b", seip_sw_with_ext0, seip_ext1_with_sw0));
    end

    // =========================================================================
    // [D13] mstatus/sstatus SD (bit 31) and FS (bits 14:13) are RO-0 under Zfinx
    // =========================================================================
    begin
      logic        sd_clean, sd_after_fs;
      logic [1:0]  fs_after_wr;
      logic [31:0] sstat_after_fs;
      @(negedge clk);
      rf_commit_fire = 1'b1; rf_commit_idx = 12'h300; rf_commit_wdata = 32'h8000_0000; // try SD=1
      rf_commit_wcmd = 2'b01;
      @(posedge clk); #1; sd_clean = rf_regs[R_MSTATUS][31];
      @(negedge clk);
      rf_commit_wdata = 32'h0000_6000; // try FS=3 -> Zfinx hardwires FS=0 and SD=0
      @(posedge clk); #1;
      sd_after_fs = rf_regs[R_MSTATUS][31];
      fs_after_wr = rf_regs[R_MSTATUS][14:13];
      rd_csr_idx  = 12'h100; #1; sstat_after_fs = rd_csr_data;
      @(negedge clk); rf_commit_fire = 1'b0;
      check("D13_mstatus_sd_ro",
            (!sd_clean) && (!sd_after_fs) && (fs_after_wr == 2'b00) && (sstat_after_fs == 32'd0),
            $sformatf("sd_clean=%0b sd_fs=%0b fs=%0b sstat=%h", sd_clean, sd_after_fs, fs_after_wr, sstat_after_fs));
    end

    // =========================================================================
    // [D19] M-mode synchronous exceptions never delegate to S-mode
    // =========================================================================
    begin
      logic ill_m, ill_s, pfl_m, pfl_s;
      cls_priv    = PRV_M;
      cls_medeleg = 32'h0000_b3ff;
      cls_ill     = 1'b1; cls_pfl = 1'b0; #1;
      ill_m = cls_m_trap; ill_s = cls_s_trap;
      cls_ill     = 1'b0; cls_pfl = 1'b1; #1;
      pfl_m = cls_m_trap; pfl_s = cls_s_trap;
      cls_pfl     = 1'b0;
      check("D19_m_sync_no_deleg",
            ill_m && !ill_s && pfl_m && !pfl_s,
            $sformatf("ill(m=%0b,s=%0b) pfl(m=%0b,s=%0b)", ill_m, ill_s, pfl_m, pfl_s));
    end

    // =========================================================================
    // [G01..G05] 10 standard RO-0 CSRs decode legal and read 0
    // =========================================================================
    begin
      localparam logic [11:0] ADD_CSRS [10] = '{
        12'hf11, 12'hf12, 12'hf13, 12'hf15, 12'h310, 12'h30a, 12'h31a, 12'h10a, 12'h306, 12'h106
      };
      logic all_ok;
      all_ok = 1'b1;
      for (int i = 0; i < 10; i++) begin
        dec_inst   = {ADD_CSRS[i], 5'd0, 3'b010, 5'd5, 7'b1110011}; // csrrs x5, csr, x0
        rd_csr_idx = ADD_CSRS[i];
        #1;
        if (dec_illegal || (rd_csr_data != 32'd0)) all_ok = 1'b0;
      end
      check("G01_G05_csr_avail", all_ok, "one or more G01-G05 CSRs failed decode or read-0");
    end

    // =========================================================================
    // [D01] CSR privilege check & S-mode TVM=1 satp access trap illegal
    // =========================================================================
    begin
      logic s_read_mstatus, u_read_sstatus, s_tvm_satp, s_notvm_satp, m_read_mstatus;
      dec_priv = PRV_S; dec_tvm = 1'b0; dec_tsr = 1'b0;
      dec_inst = {12'h300, 5'd0, 3'b010, 5'd5, 7'b1110011}; #1; s_read_mstatus = dec_illegal; // S read mstatus -> illegal
      dec_priv = PRV_U;
      dec_inst = {12'h100, 5'd0, 3'b010, 5'd5, 7'b1110011}; #1; u_read_sstatus = dec_illegal; // U read sstatus -> illegal
      dec_priv = PRV_S; dec_tvm = 1'b1;
      dec_inst = {12'h180, 5'd0, 3'b010, 5'd5, 7'b1110011}; #1; s_tvm_satp     = dec_illegal; // S TVM=1 read satp -> illegal
      dec_tvm  = 1'b0;
      #1;                                                       s_notvm_satp   = dec_illegal; // S TVM=0 read satp -> legal
      dec_priv = PRV_M;
      dec_inst = {12'h300, 5'd0, 3'b010, 5'd5, 7'b1110011}; #1; m_read_mstatus = dec_illegal; // M read mstatus -> legal
      check("D01_csr_priv_tvm",
            s_read_mstatus && u_read_sstatus && s_tvm_satp && (!s_notvm_satp) && (!m_read_mstatus),
            $sformatf("s_mstat=%0b u_sstat=%0b s_tvm=%0b s_ok=%0b m_ok=%0b",
                      s_read_mstatus, u_read_sstatus, s_tvm_satp, s_notvm_satp, m_read_mstatus));
    end

    // =========================================================================
    // [D02] Write intent to read-only CSR (mhartid) traps illegal; zero-imm read legal
    // =========================================================================
    begin
      logic w_csrrw, w_csrrs_x1, w_csrrsi_1, r_csrrs_x0, r_csrrsi_0;
      dec_priv = PRV_M; dec_tvm = 1'b0; dec_tsr = 1'b0;
      dec_inst = {12'hf14, 5'd0, 3'b001, 5'd5, 7'b1110011}; #1; w_csrrw    = dec_illegal; // csrrw x5, mhartid, x0 -> illegal
      dec_inst = {12'hf14, 5'd1, 3'b010, 5'd5, 7'b1110011}; #1; w_csrrs_x1 = dec_illegal; // csrrs x5, mhartid, x1 -> illegal
      dec_inst = {12'hf14, 5'd1, 3'b110, 5'd5, 7'b1110011}; #1; w_csrrsi_1 = dec_illegal; // csrrsi x5, mhartid, 1 -> illegal
      dec_inst = {12'hf14, 5'd0, 3'b010, 5'd5, 7'b1110011}; #1; r_csrrs_x0 = dec_illegal; // csrrs x5, mhartid, x0 -> legal
      dec_inst = {12'hf14, 5'd0, 3'b110, 5'd5, 7'b1110011}; #1; r_csrrsi_0 = dec_illegal; // csrrsi x5, mhartid, 0 -> legal
      check("D02_csr_ro_write",
            w_csrrw && w_csrrs_x1 && w_csrrsi_1 && (!r_csrrs_x0) && (!r_csrrsi_0),
            $sformatf("rw=%0b rs1=%0b rsi1=%0b rs0=%0b rsi0=%0b",
                      w_csrrw, w_csrrs_x1, w_csrrsi_1, r_csrrs_x0, r_csrrsi_0));
    end

    // =========================================================================
    // [D05] Unauthorized MRET/SRET & S-mode TSR=1 SRET trap illegal
    // =========================================================================
    begin
      logic mret_s, mret_u, mret_m, sret_u, sret_s_tsr, sret_s_ok;
      dec_tvm = 1'b0; dec_tsr = 1'b0;
      dec_inst = 32'h3020_0073; // MRET
      dec_priv = PRV_S; #1; mret_s = dec_illegal;
      dec_priv = PRV_U; #1; mret_u = dec_illegal;
      dec_priv = PRV_M; #1; mret_m = dec_illegal;
      dec_inst = 32'h1020_0073; // SRET
      dec_priv = PRV_U; #1; sret_u = dec_illegal;
      dec_priv = PRV_S; dec_tsr = 1'b1; #1; sret_s_tsr = dec_illegal;
      dec_tsr  = 1'b0; #1; sret_s_ok = dec_illegal;
      check("D05_xret_priv_tsr",
            mret_s && mret_u && (!mret_m) && sret_u && sret_s_tsr && (!sret_s_ok),
            $sformatf("mret(S=%0b,U=%0b,M=%0b) sret(U=%0b,S_tsr=%0b,S_ok=%0b)",
                      mret_s, mret_u, mret_m, sret_u, sret_s_tsr, sret_s_ok));
    end

    // =========================================================================
    // [D07] U-mode & S-mode TVM=1 SFENCE.VMA trap illegal
    // =========================================================================
    begin
      logic sf_u, sf_s_tvm, sf_s_ok, sf_m_ok;
      dec_tsr = 1'b0;
      dec_inst = 32'h1200_0073; // SFENCE.VMA x0, x0
      dec_priv = PRV_U; dec_tvm = 1'b0; #1; sf_u     = dec_illegal;
      dec_priv = PRV_S; dec_tvm = 1'b1; #1; sf_s_tvm = dec_illegal;
      dec_priv = PRV_S; dec_tvm = 1'b0; #1; sf_s_ok  = dec_illegal;
      dec_priv = PRV_M; dec_tvm = 1'b1; #1; sf_m_ok  = dec_illegal;
      check("D07_sfence_priv_tvm",
            sf_u && sf_s_tvm && (!sf_s_ok) && (!sf_m_ok),
            $sformatf("U=%0b S_tvm=%0b S_ok=%0b M_ok=%0b", sf_u, sf_s_tvm, sf_s_ok, sf_m_ok));
    end

    // =========================================================================
    // [MA_lsu] LSU is_misaligned + LDQ/STQ skip TLB & set ma fault
    // =========================================================================
    begin
      logic fn_ok, ld_ok, st_ok;
      fn_ok = (!is_misaligned(2'd1, 2'b00)) && (!is_misaligned(2'd3, 2'b00)) &&
              (!is_misaligned(2'd2, 2'b01)) &&   is_misaligned(2'd1, 2'b01)  && is_misaligned(2'd3, 2'b01) &&
              (!is_misaligned(2'd0, 2'b10)) &&   is_misaligned(2'd1, 2'b10)  && is_misaligned(2'd2, 2'b10);
      @(negedge clk);
      ldq_agu_ev = '0; ldq_agu_ev.go = 1'b1; ldq_agu_ev.vaddr = 32'h0040_0001; ldq_agu_ev.func3 = 3'b010;
      ldq_agu_ev.ma = 1'b1;
      stq_ex_ev  = '0; stq_ex_ev.sta_go = 1'b1; stq_ex_ev.vaddr = 32'h0040_0001; stq_ex_ev.func3 = 3'b010;
      stq_ex_ev.ma = 1'b1;
      stq_tw_ev  = '0; stq_tw_ev.done = 1'b1;
      #1;
      ld_ok = (ldq_st_agu == LD_WAIT_FINISH) && ldq_fld_e.ma;
      st_ok = (stq_st_exe == ST_WAIT_DONE) && (stq_st_win == ST_PAGE_FAULT) && stq_fld_e.ma;
      ldq_agu_ev = '0; stq_ex_ev = '0; stq_tw_ev = '0;
      check("MA_lsu_misaligned_detect", fn_ok && ld_ok && st_ok,
            $sformatf("fn=%0b ld=%0b st=%0b", fn_ok, ld_ok, st_ok));
    end

    // =========================================================================
    // [MA_rob_csr] Misaligned load/store/AMO -> cause 4/6, beats page fault, medeleg
    // =========================================================================
    begin
      rob_wb_t    wb_ld, wb_st;
      rob_event_t ev_ld, ev_st;
      rob_entry_t ent;
      logic       ld_ok, amo_ok, deleg_ok;
      // Load misaligned + page_fault simultaneously -> misaligned (cause 4) wins
      rtc_uop = '0; rtc_uop.ma_load = 1'b1; rtc_uop.pf_load = 1'b1; rtc_uop.diag_val = 32'h0040_0001;
      rtc_single_commit = 1'b1; rtc_pc_in = 32'h0000_010c; #1;
      cls_priv = PRV_M; cls_medeleg = 32'h0000_b3ff;
      cls_mai = 1'b0; cls_mal = rtc_mal; cls_mas = rtc_mas; cls_pfl = rtc_pfl; #1;
      ld_ok = rtc_exc && rtc_mal && (!rtc_pfl) && (rtc_tval == 32'h0040_0001) &&
              cls_m_trap && (!cls_s_trap) && (cls_m_code == 4'd4);
      // AMO: LD sets ma_load, then STA sets ma_store -> sta_clr_load drops ma_load -> cause 6
      wb_ld = '0; wb_ld.valid = 1'b1; wb_ld.op = UOP_TYPE_W'(8); wb_ld.result = 32'h8000_1002; wb_ld.ma_load = 1'b1;
      wb_st = '0; wb_st.valid = 1'b1; wb_st.op = UOP_TYPE_W'(10); wb_st.result = 32'h8000_1002; wb_st.ma_store = 1'b1;
      ev_ld = rob_make_event(wb_ld, 1'b1, 1'b0, CPLT_G0);
      ev_st = rob_make_event(wb_st, 1'b0, 1'b1, CPLT_G1);
      ent   = rob_apply_event(rob_apply_event('0, ev_ld), ev_st);
      rtc_uop = ent; #1;
      cls_mal = rtc_mal; cls_mas = rtc_mas; cls_pfl = 1'b0; #1;
      amo_ok = (!ent.ma_load) && ent.ma_store && rtc_mas && (rtc_tval == 32'h8000_1002) &&
               cls_m_trap && (cls_m_code == 4'd6);
      // S-mode delegation via medeleg[6]
      cls_priv = PRV_S; #1;
      deleg_ok = (!cls_m_trap) && cls_s_trap && (cls_s_code == 4'd6);
      rtc_single_commit = 1'b0; cls_mal = 1'b0; cls_mas = 1'b0;
      check("MA_rob_csr_cause4_6_prio", ld_ok && amo_ok && deleg_ok,
            $sformatf("ld=%0b amo=%0b deleg=%0b", ld_ok, amo_ok, deleg_ok));
    end

    // =========================================================================
    // [D08] Misaligned taken JAL/JALR/BEQ -> cause 0, mepc=jump PC, mtval=target
    // =========================================================================
    begin
      logic jal_ok, jalr_ma_ok, jalr_al_ok, beq_ok, bne_nt_ok, trap_ok;
      rob_wb_t    wb_br;
      rob_event_t ev_br;
      rob_entry_t ent_br;
      bru_en = 1'b1; bru_pred_taken = 1'b0; bru_pc = 32'h0000_0010;
      // JAL +2 -> target 0x12 (misaligned, no frontend mispred redirect)
      bru_op = UOP_JUMP; bru_src1_en = 1'b0; bru_imm = 32'd2; #1;
      jal_ok = bru_taken && (bru_diag_val == 32'h12) && (!bru_mispred);
      // JALR 0x12(x0) -> target 0x12 (misaligned)
      bru_src1_en = 1'b1; bru_src1 = 32'd0; bru_imm = 32'h12; #1;
      jalr_ma_ok = bru_taken && (bru_diag_val == 32'h12) && (!bru_mispred);
      // JALR 0x15(x0) -> bit 0 cleared -> 0x14 (aligned, mispred=1 since pred_taken=0)
      bru_imm = 32'h15; #1;
      jalr_al_ok = bru_taken && (bru_diag_val == 32'h14) && bru_mispred;
      // BEQ x0, x0, +2 (taken) -> target 0x12 (misaligned)
      bru_op = UOP_BR; bru_func3 = 3'b000; bru_src1_en = 1'b0; bru_src1 = 32'd0; bru_src2 = 32'd0; bru_imm = 32'd2; #1;
      beq_ok = bru_taken && (bru_diag_val == 32'h12) && (!bru_mispred);
      // BNE x0, x0, +2 (not taken) -> diag_val=0x14, aligned
      bru_func3 = 3'b001; #1;
      bne_nt_ok = (!bru_taken) && (bru_diag_val == 32'h14) && (!bru_mispred);
      // ROB + CSR cause 0 check for JAL to 0x12 at PC 0x10
      wb_br = '0; wb_br.valid = 1'b1; wb_br.op = rob_pkg::UOP_JUMP; wb_br.br_taken = 1'b1; wb_br.diag_val = 32'h12;
      ev_br  = rob_make_event(wb_br, 1'b0, 1'b0, CPLT_G1);
      ent_br = rob_apply_event('0, ev_br);
      rtc_uop = ent_br; rtc_single_commit = 1'b1; rtc_pc_in = 32'h10; #1;
      trap_mai = rtc_mai; trap_val = rtc_tval; trap_pc_in = rtc_pc_out; #1;
      trap_ok = ent_br.ma_inst && rtc_exc && rtc_mai && (rtc_tval == 32'h12) && (rtc_pc_out == 32'h10) &&
                trap_taken && (trap_wr_val[R_MCAUSE] == 32'd0) &&
                (trap_wr_val[R_MEPC] == 32'h10) && (trap_wr_val[R_MTVAL] == 32'h12);
      rtc_single_commit = 1'b0; trap_mai = 1'b0;
      check("D08_bru_rob_csr_cause0",
            jal_ok && jalr_ma_ok && jalr_al_ok && beq_ok && bne_nt_ok && trap_ok,
            $sformatf("jal=%0b jalr_ma=%0b jalr_al=%0b beq=%0b bne=%0b trap=%0b",
                      jal_ok, jalr_ma_ok, jalr_al_ok, beq_ok, bne_nt_ok, trap_ok));
    end

    // =========================================================================
    // [MA_D08_ren] ren_commit_filter suppresses rd reclaim when rob_exception=1
    // =========================================================================
    begin
      logic normal_reclaim, exc_suppressed;
      for (int k = 0; k < COMMIT_WIDTH; k++) rcf_itype[k] = '0;
      rcf_valid = '0; rcf_valid[0] = 1'b1;
      rcf_dest_en = '0; rcf_dest_en[0] = 1'b1;
      rcf_rob_exc = 1'b0; #1; normal_reclaim = rcf_reclaim[0];
      rcf_rob_exc = 1'b1; #1; exc_suppressed = !rcf_reclaim[0];
      rcf_rob_exc = 1'b0;
      check("MA_D08_ren_suppress_rd", normal_reclaim && exc_suppressed,
            $sformatf("normal=%0b exc_sup=%0b", normal_reclaim, exc_suppressed));
    end

    // =========================================================================
    // [D12.1] mip.SEIP RMW operates on stored software bit (external pin never latches)
    // =========================================================================
    begin
      logic [31:0] mip_after_s, mip_after_c;
      // Clear mip first, assert external SEIP=1
      @(negedge clk);
      rf_commit_fire = 1'b1; rf_commit_idx = 12'h344; rf_commit_wdata = 32'd0; rf_commit_wcmd = 2'b01;
      rf_inj_seip_vld = 1'b1; rf_inj_seip = 1'b1;
      @(posedge clk); #1;
      // CSRRS mip, 0x2 while ext SEIP=1
      @(negedge clk);
      rf_commit_fire = 1'b1; rf_commit_idx = 12'h344; rf_commit_wdata = 32'h2; rf_commit_wcmd = WCMD_S;
      @(posedge clk); #1;
      // Drop external SEIP -> SEIP (bit 9) must fall to 0, SSIP (bit 1) stays 1
      @(negedge clk);
      rf_commit_fire = 1'b0; rf_inj_seip = 1'b0;
      @(posedge clk); #1; mip_after_s = rf_regs[R_MIP];
      // Re-assert external SEIP=1 and run CSRRC mip, 0x2
      @(negedge clk); rf_inj_seip = 1'b1; @(posedge clk); #1;
      @(negedge clk);
      rf_commit_fire = 1'b1; rf_commit_idx = 12'h344; rf_commit_wdata = 32'h2; rf_commit_wcmd = WCMD_C;
      @(posedge clk); #1;
      @(negedge clk);
      rf_commit_fire = 1'b0; rf_inj_seip = 1'b0;
      @(posedge clk); #1; mip_after_c = rf_regs[R_MIP];
      @(negedge clk); rf_inj_seip_vld = 1'b0; rf_commit_wcmd = 2'b01;
      check("D12_1_mip_seip_rmw",
            (mip_after_s == 32'h2) && (mip_after_c == 32'h0),
            $sformatf("after_s=0x%08x after_c=0x%08x", mip_after_s, mip_after_c));
    end

    // =========================================================================
    // [D13.1] mstatus/sstatus WPRI bits 0 and 4 are RO-0
    // =========================================================================
    begin
      logic [31:0] m_val, s_val;
      @(negedge clk);
      rf_commit_fire = 1'b1; rf_commit_idx = 12'h300; rf_commit_wdata = 32'h0000_0011; rf_commit_wcmd = 2'b01;
      @(posedge clk); #1; m_val = rf_regs[R_MSTATUS];
      @(negedge clk);
      rf_commit_idx = 12'h100; rf_commit_wdata = 32'h0000_0011;
      @(posedge clk); #1; rd_csr_idx = 12'h100; #1; s_val = rd_csr_data;
      @(negedge clk); rf_commit_fire = 1'b0;
      check("D13_1_mstatus_wpri_0_4", (m_val == 32'd0) && (s_val == 32'd0),
            $sformatf("mstatus=0x%08x sstatus=0x%08x", m_val, s_val));
    end

    // =========================================================================
    // [D13.2] mstatus/sstatus XS (bits 16:15) is RO-0
    // =========================================================================
    begin
      logic [31:0] m_val, s_val;
      @(negedge clk);
      rf_commit_fire = 1'b1; rf_commit_idx = 12'h300; rf_commit_wdata = 32'h0001_8000; rf_commit_wcmd = 2'b01;
      @(posedge clk); #1; m_val = rf_regs[R_MSTATUS];
      @(negedge clk);
      rf_commit_idx = 12'h100; rf_commit_wdata = 32'h0001_8000;
      @(posedge clk); #1; rd_csr_idx = 12'h100; #1; s_val = rd_csr_data;
      @(negedge clk); rf_commit_fire = 1'b0;
      check("D13_2_mstatus_xs_ro0", (m_val == 32'd0) && (s_val == 32'd0),
            $sformatf("mstatus=0x%08x sstatus=0x%08x", m_val, s_val));
    end

    // =========================================================================
    // [ZFINX] mstatus/sstatus FS (bits 14:13) and SD (bit 31) hardwired 0
    // =========================================================================
    begin
      logic [31:0] m_all, s_all;
      @(negedge clk);
      rf_commit_fire = 1'b1; rf_commit_idx = 12'h300; rf_commit_wdata = 32'hFFFF_FFFF; rf_commit_wcmd = 2'b01;
      @(posedge clk); #1;
      m_all = rf_regs[R_MSTATUS];
      rd_csr_idx = 12'h100; #1; s_all = rd_csr_data;
      @(negedge clk); rf_commit_fire = 1'b0;
      check("ZFINX_mstatus_fs_ro0",
            (m_all == 32'h007E_19AA) && (s_all == 32'h000C_0122),
            $sformatf("mstatus=0x%08x sstatus=0x%08x", m_all, s_all));
    end

    // =========================================================================
    // [G06] mcycle/mcycleh/minstret/minstreth + M1 atomic RMW
    // =========================================================================
    begin
      localparam logic [11:0] C_ADDRS [4] = '{12'hb00, 12'hb80, 12'hb02, 12'hb82};
      logic        dec_ok, cyc_ok, m1_lo_ok, m1_hi_ok, instret_ok;
      logic [31:0] v_lo, v_hi, rd_snap;
      dec_ok = 1'b1;
      for (int i = 0; i < 4; i++) begin
        dec_priv = PRV_M; dec_inst = {C_ADDRS[i], 5'd0, 3'b010, 5'd1, 7'h73}; #1; if (dec_illegal)  dec_ok = 1'b0;
        dec_priv = PRV_S; dec_inst = {C_ADDRS[i], 5'd0, 3'b010, 5'd1, 7'h73}; #1; if (!dec_illegal) dec_ok = 1'b0;
        dec_priv = PRV_U; dec_inst = {C_ADDRS[i], 5'd0, 3'b010, 5'd1, 7'h73}; #1; if (!dec_illegal) dec_ok = 1'b0;
      end
      // Reset u_csr cleanly
      @(negedge clk); csr_rst_n = 1'b0; csr_exe_we = 1'b0; csr_rob_commit = 1'b0; csr_retire_cnt = 4'd0;
      @(posedge clk); @(negedge clk); csr_rst_n = 1'b1;
      // Write mcycle = 0xFFFF_FFFE, let it roll over to 1:0
      csr_exe_we = 1'b1; csr_exe_re = 1'b1; csr_exe_idx = 12'hb00; csr_exe_wdata = 32'hFFFF_FFFE; csr_exe_wcmd = 2'b01;
      @(posedge clk); #1; csr_exe_we = 1'b0; csr_rob_commit = 1'b1; csr_retire_cnt = 4'd1;
      @(posedge clk); #1; csr_rob_commit = 1'b0; csr_retire_cnt = 4'd0;
      @(posedge clk); #1; // 0xFFFF_FFFF
      @(posedge clk); #1; // 0x0000_0000, mcycleh=1
      csr_exe_idx = 12'hb00; #1; v_lo = csr_rdata;
      csr_exe_idx = 12'hb80; #1; v_hi = csr_rdata;
      cyc_ok = (v_lo == 32'd0) && (v_hi == 32'd1);
      // M1 atomic RMW on mcycle: write 7, then CSRRS 8 (1 cycle later -> rd=7, mcycle=15, NOT 8!)
      @(negedge clk);
      csr_exe_we = 1'b1; csr_exe_idx = 12'hb00; csr_exe_wdata = 32'd7; csr_exe_wcmd = 2'b01;
      @(posedge clk); #1; csr_exe_we = 1'b0; csr_rob_commit = 1'b1;
      @(posedge clk); #1; csr_rob_commit = 1'b0;
      csr_exe_we = 1'b1; csr_exe_idx = 12'hb00; csr_exe_wdata = 32'd8; csr_exe_wcmd = WCMD_S;
      #1; rd_snap = csr_rdata;
      @(posedge clk); #1; csr_exe_we = 1'b0; csr_rob_commit = 1'b1;
      @(posedge clk); #1; csr_rob_commit = 1'b0;
      csr_exe_idx = 12'hb00; #1; v_lo = csr_rdata;
      m1_lo_ok = (rd_snap == 32'd7) && (v_lo == 32'd15);
      // M1 atomic RMW on mcycleh across carry: mcycleh=7, mcycle=0xFFFF_FFFF, CSRRS mcycleh, 8 -> rd=7, mcycleh=15
      @(negedge clk);
      csr_exe_we = 1'b1; csr_exe_idx = 12'hb80; csr_exe_wdata = 32'd7; csr_exe_wcmd = 2'b01;
      @(posedge clk); #1; csr_exe_we = 1'b0; csr_rob_commit = 1'b1;
      @(posedge clk); #1; csr_rob_commit = 1'b0;
      csr_exe_we = 1'b1; csr_exe_idx = 12'hb00; csr_exe_wdata = 32'hFFFF_FFFF; csr_exe_wcmd = 2'b01;
      @(posedge clk); #1; csr_exe_we = 1'b0; csr_rob_commit = 1'b1;
      @(posedge clk); #1; csr_rob_commit = 1'b0;
      csr_exe_we = 1'b1; csr_exe_idx = 12'hb80; csr_exe_wdata = 32'd8; csr_exe_wcmd = WCMD_S;
      #1; rd_snap = csr_rdata;
      @(posedge clk); #1; csr_exe_we = 1'b0; csr_rob_commit = 1'b1;
      @(posedge clk); #1; csr_rob_commit = 1'b0;
      csr_exe_idx = 12'hb80; #1; v_hi = csr_rdata;
      m1_hi_ok = (rd_snap == 32'd7) && (v_hi == 32'd15);
      // minstret multi-wide + write suppression + rollover (note earlier mcycle write retired 1 insn -> base=1)
      @(negedge clk); csr_retire_cnt = 4'd8; @(posedge clk); #1;
      @(negedge clk); csr_retire_cnt = 4'd5; @(posedge clk); #1;
      @(negedge clk); csr_retire_cnt = 4'd0;
      csr_exe_we = 1'b1; csr_exe_idx = 12'hb02; csr_exe_wdata = 32'hFFFF_FFFE; csr_exe_wcmd = 2'b01;
      #1; rd_snap = csr_rdata; // 1 + 8 + 5 = 14
      @(posedge clk); #1; csr_exe_we = 1'b0; csr_rob_commit = 1'b1; csr_retire_cnt = 4'd1;
      @(posedge clk); #1; csr_rob_commit = 1'b0; csr_retire_cnt = 4'd4;
      @(posedge clk); #1; csr_retire_cnt = 4'd0;
      csr_exe_idx = 12'hb02; #1; v_lo = csr_rdata;
      csr_exe_idx = 12'hb82; #1; v_hi = csr_rdata;
      instret_ok = (rd_snap == 32'd14) && (v_lo == 32'd2) && (v_hi == 32'd1);
      csr_exe_re = 1'b0;
      check("G06_counters_and_m1_rmw", dec_ok && cyc_ok && m1_lo_ok && m1_hi_ok && instret_ok,
            $sformatf("dec=%0b cyc=%0b m1_lo=%0b m1_hi=%0b instret=%0b",
                      dec_ok, cyc_ok, m1_lo_ok, m1_hi_ok, instret_ok));
    end

    // =========================================================================
    // [G07] Strict sub-decode legality on 0x13 (OP-IMM), 0x33 (OP), 0x2F (AMO)
    // =========================================================================
    begin
      logic ok;
      ok = 1'b1;
      dec_priv = PRV_M; dec_tvm = 1'b0; dec_tsr = 1'b0;
      // 0x13 legal: SLLI, BSETI, CLZ, ORC.B, REV8
      dec_inst = {7'h00, 5'd3, 5'd1, 3'b001, 5'd2, 7'h13}; #1; if (dec_illegal) ok = 1'b0;
      dec_inst = {7'h14, 5'd3, 5'd1, 3'b001, 5'd2, 7'h13}; #1; if (dec_illegal) ok = 1'b0;
      dec_inst = {12'h600,     5'd1, 3'b001, 5'd2, 7'h13}; #1; if (dec_illegal) ok = 1'b0;
      dec_inst = {12'h287,     5'd1, 3'b101, 5'd2, 7'h13}; #1; if (dec_illegal) ok = 1'b0;
      dec_inst = {12'h698,     5'd1, 3'b101, 5'd2, 7'h13}; #1; if (dec_illegal) ok = 1'b0;
      // 0x13 illegal: bad funct7 on f3=1/5, bad unary imm12
      dec_inst = {7'h01, 5'd3, 5'd1, 3'b001, 5'd2, 7'h13}; #1; if (!dec_illegal) ok = 1'b0;
      dec_inst = {12'h603,     5'd1, 3'b001, 5'd2, 7'h13}; #1; if (!dec_illegal) ok = 1'b0;
      dec_inst = {7'h40, 5'd3, 5'd1, 3'b101, 5'd2, 7'h13}; #1; if (!dec_illegal) ok = 1'b0;
      // 0x33 legal: ADD, PACK, CLMUL, SH1ADD, BINV
      dec_inst = {7'h00, 5'd2, 5'd1, 3'd0, 5'd3, 7'h33}; #1; if (dec_illegal) ok = 1'b0;
      dec_inst = {7'h04, 5'd2, 5'd1, 3'd4, 5'd3, 7'h33}; #1; if (dec_illegal) ok = 1'b0;
      dec_inst = {7'h05, 5'd2, 5'd1, 3'd1, 5'd3, 7'h33}; #1; if (dec_illegal) ok = 1'b0;
      dec_inst = {7'h10, 5'd2, 5'd1, 3'd2, 5'd3, 7'h33}; #1; if (dec_illegal) ok = 1'b0;
      dec_inst = {7'h34, 5'd2, 5'd1, 3'd1, 5'd3, 7'h33}; #1; if (dec_illegal) ok = 1'b0;
      // 0x33 illegal: bad (funct7, funct3)
      dec_inst = {7'h02, 5'd2, 5'd1, 3'd0, 5'd3, 7'h33}; #1; if (!dec_illegal) ok = 1'b0;
      dec_inst = {7'h05, 5'd2, 5'd1, 3'd0, 5'd3, 7'h33}; #1; if (!dec_illegal) ok = 1'b0;
      dec_inst = {7'h04, 5'd2, 5'd1, 3'd0, 5'd3, 7'h33}; #1; if (!dec_illegal) ok = 1'b0;
      dec_inst = {7'h10, 5'd2, 5'd1, 3'd1, 5'd3, 7'h33}; #1; if (!dec_illegal) ok = 1'b0;
      // 0x2F legal: LR.W (rs2=0), SC.W, AMOADD.W; illegal: f3!=010, LR.W rs2!=0, bad amo_op
      dec_inst = {5'b00010, 2'b00, 5'd0, 5'd1, 3'b010, 5'd3, 7'h2f}; #1; if (dec_illegal)  ok = 1'b0;
      dec_inst = {5'b00011, 2'b00, 5'd2, 5'd1, 3'b010, 5'd3, 7'h2f}; #1; if (dec_illegal)  ok = 1'b0;
      dec_inst = {5'b00000, 2'b00, 5'd2, 5'd1, 3'b010, 5'd3, 7'h2f}; #1; if (dec_illegal)  ok = 1'b0;
      dec_inst = {5'b00010, 2'b00, 5'd1, 5'd1, 3'b010, 5'd3, 7'h2f}; #1; if (!dec_illegal) ok = 1'b0;
      dec_inst = {5'b00000, 2'b00, 5'd2, 5'd1, 3'b011, 5'd3, 7'h2f}; #1; if (!dec_illegal) ok = 1'b0;
      dec_inst = {5'b00101, 2'b00, 5'd2, 5'd1, 3'b010, 5'd3, 7'h2f}; #1; if (!dec_illegal) ok = 1'b0;
      check("G07_decode_illegal_subenc", ok, "G07 decode legality mismatch");
    end

    // =========================================================================
    // [D22] dcache_s1 full-flush & selective mispredict load cancel
    // =========================================================================
    begin
      logic flush_ok, sel_ok, route_ok;
      for (int i = 0; i < dcache_pkg::NLD; i++) begin dc_ld_addr[i] = 32'd0; dc_ld_id[i] = 32'd0; end
      @(negedge clk); dc_rst_n = 1'b0; dc_fr_valid = 1'b0; dc_ld_v = '0; dc_cancel_all = 1'b0; dc_cancel_slot = '0;
      @(posedge clk); @(negedge clk); dc_rst_n = 1'b1; dc_fr_valid = 1'b1;
      // Full flush cancels bank-conflicted LSU load (slot 3)
      dc_ld_v = 4'b0001; dc_ld_addr[0] = 32'h8000_0000; dc_ld_id[0] = {1'b0, 25'd7, 6'd3};
      @(posedge clk); #1;
      @(negedge clk); dc_ld_v = '0; dc_cancel_all = 1'b1;
      @(posedge clk); #1;
      @(negedge clk); dc_cancel_all = 1'b0; dc_fr_valid = 1'b0;
      @(posedge clk); #1;
      flush_ok = !dc_slot_valid[0];
      // Selective mispredict kills slot 3 (port 1) and preserves older slot 1 (port 0)
      @(negedge clk); dc_fr_valid = 1'b1;
      dc_ld_v = 4'b0011;
      dc_ld_addr[0] = 32'h8000_0400; dc_ld_id[0] = {1'b0, 25'd6, 6'd1};
      dc_ld_addr[1] = 32'h8000_0000; dc_ld_id[1] = {1'b0, 25'd7, 6'd3};
      @(posedge clk); #1;
      @(negedge clk); dc_ld_v = '0; dc_cancel_slot = '0; dc_cancel_slot[3] = 1'b1;
      @(posedge clk); #1;
      @(negedge clk); dc_cancel_slot = '0; dc_fr_valid = 1'b0;
      @(posedge clk); #1;
      sel_ok = dc_slot_valid[0] && (!dc_slot_replayed[0]) && (dc_slot_id[0] == {1'b0, 25'd6, 6'd1}) &&
               (!dc_slot_valid[1]);
      // Route requests (id[31]==1) are excluded from LSU cancellation and never enter hidden retry machinery
      @(negedge clk); dc_fr_valid = 1'b1;
      dc_ld_v = 4'b0001; dc_ld_addr[0] = 32'h8000_0000; dc_ld_id[0] = 32'h8000_0003;
      @(posedge clk); #1;
      route_ok = dc_slot_valid[0] && dc_slot_replayed[0] && (dc_slot_id[0] == 32'h8000_0003) && !dc_retry_issue[0];
      @(negedge clk); dc_ld_v = '0; dc_cancel_all = 1'b1; #1;
      route_ok = route_ok && dc_slot_valid[0] && dc_slot_replayed[0] && !dc_retry_issue[0] &&
                 !u_dcache_s1.slot_killed[0] && !u_dcache_s1.rty_set[0];
      @(posedge clk); #1;
      route_ok = route_ok && !dc_slot_valid[0] && !dc_retry_issue[0] && !u_dcache_s1.rty_valid_q[0];
      @(negedge clk); dc_cancel_all = 1'b0; dc_fr_valid = 1'b0;
      check("D22_dcache_s1_cancel", flush_ok && sel_ok && route_ok,
            $sformatf("flush=%0b sel=%0b route=%0b", flush_ok, sel_ok, route_ok));
    end

    // =========================================================================
    // [D21] axi_ic_haz: DCache WB unblocked behind un-dispatched ICache read
    // =========================================================================
    begin
      logic ic_m_no_haz, ic_u_no_haz, dc_m_haz, stg_haz;
      for (int w = 0; w < axi_ic_pkg::NW; w++) haz_w_addr[w] = 32'h8000_1000;
      for (int m = 0; m < axi_ic_pkg::NR; m++) begin
        haz_m_rd_v[m] = 1'b0; haz_m_rd_a[m] = 32'h8000_1000;
        haz_up_v[m]   = 1'b0; haz_up_a[m]   = 32'h8000_1000;
      end
      haz_stg_rd_any = 1'b0; haz_stg_rd_a = 32'h8000_1000;
      // Un-dispatched ICache read (m==0) at m_rd_valid -> no hazard on MASTER_DCACHE_W (w==0)
      haz_m_rd_v[0] = 1'b1; #1; ic_m_no_haz = !haz_out[axi_ic_pkg::MASTER_DCACHE_W];
      haz_m_rd_v[0] = 1'b0;
      // Un-dispatched ICache read (m==0) in up_rd_q -> no hazard on MASTER_DCACHE_W
      haz_up_v[0] = 1'b1; #1; ic_u_no_haz = !haz_out[axi_ic_pkg::MASTER_DCACHE_W];
      haz_up_v[0] = 1'b0;
      // DCache read (m==1) -> MUST still block MASTER_DCACHE_W
      haz_m_rd_v[1] = 1'b1; #1; dc_m_haz = haz_out[axi_ic_pkg::MASTER_DCACHE_W];
      haz_m_rd_v[1] = 1'b0;
      // In-stage read -> MUST still block MASTER_DCACHE_W
      haz_stg_rd_any = 1'b1; #1; stg_haz = haz_out[axi_ic_pkg::MASTER_DCACHE_W];
      haz_stg_rd_any = 1'b0;
      check("D21_axi_ic_haz_wb_ic", ic_m_no_haz && ic_u_no_haz && dc_m_haz && stg_haz,
            $sformatf("ic_m=%0b ic_u=%0b dc_m=%0b stg=%0b", ic_m_no_haz, ic_u_no_haz, dc_m_haz, stg_haz));
    end

    // =========================================================================
    // [D21] axi_ic_stage: read-by-read preemption (1-cycle hysteresis) & WR-before-RD
    // =========================================================================
    begin
      logic preempt_ok, hyst_ok, wr_first_ok;
      for (int m = 0; m < axi_ic_pkg::NR; m++) begin
        stg_rd_acc[m] = 1'b0; stg_rd_a[m] = 32'd0; stg_rd_sz[m] = 8'd64;
        stg_rd_id[m] = 4'(m); stg_rd_byp[m] = 1'b0; stg_lo_rd_rdy[m] = 1'b0;
      end
      for (int w = 0; w < axi_ic_pkg::NW; w++) begin
        stg_wr_acc[w] = 1'b0; stg_wr_a[w] = 32'd0; stg_wr_sz[w] = 8'd64;
        stg_wr_id[w] = 4'(w); stg_wr_byp[w] = 1'b0; stg_wr_d[w] = '0; stg_wr_strb[w] = '1;
        stg_lo_wr_rdy[w] = 1'b0;
      end
      @(negedge clk); stg_rst_n = 1'b0;
      @(posedge clk); @(negedge clk); stg_rst_n = 1'b1;
      // Capture reads from master 0 (line A) and master 1 (line B)
      stg_rd_acc[0] = 1'b1; stg_rd_a[0] = 32'h8000_2000;
      stg_rd_acc[1] = 1'b1; stg_rd_a[1] = 32'h8000_2040;
      @(posedge clk); #1; // both captured in up_rd_q
      @(negedge clk); stg_rd_acc[0] = 1'b0; stg_rd_acc[1] = 1'b0;
      @(posedge clk); #1; // master 0 dispatched to stage, master 1 waiting in up_rd_q[1]
      // Both stalled -> master 1 must preempt master 0 (HoL deadlock broken!)
      @(posedge clk); #1;
      preempt_ok = stg_rd_v[1] && stg_up_v[0] && (!stg_up_v[1]);
      // Next tick with both stalled -> 1-cycle hysteresis keeps master 1 in stage (no 1-tick ping-pong)
      @(posedge clk); #1;
      hyst_ok = stg_rd_v[1] && stg_up_v[0];
      // Reset and test write-before-read same-line dispatch
      @(negedge clk); stg_rst_n = 1'b0;
      @(posedge clk); @(negedge clk); stg_rst_n = 1'b1;
      stg_rd_acc[0] = 1'b1; stg_rd_a[0] = 32'h8000_3000;
      stg_wr_acc[0] = 1'b1; stg_wr_a[0] = 32'h8000_3000;
      @(posedge clk); #1; // both captured
      @(negedge clk); stg_rd_acc[0] = 1'b0; stg_wr_acc[0] = 1'b0;
      @(posedge clk); #1; // same line -> write must dispatch before read
      wr_first_ok = stg_wr_v[0] && stg_up_v[0] && (!stg_rd_v[0]);
      check("D21_axi_ic_stage_preempt", preempt_ok && hyst_ok && wr_first_ok,
            $sformatf("preempt=%0b hyst=%0b wr_first=%0b", preempt_ok, hyst_ok, wr_first_ok));
    end

    // =========================================================================
    // [D21] Full axi_interconnect: T0/T1/T2 dispatch race (Scenario 1 & 2)
    // =========================================================================
    begin
      localparam logic [31:0]  LINE_X   = 32'h8000_1000;
      localparam logic [31:0]  LINE_Y   = 32'h8000_2000;
      localparam logic [511:0] WB_PAT1  = {16{32'hCAFE_BABE}};
      localparam logic [63:0]  WB_STRB1 = 64'hFFFF_FFFF_FFFF_FFFF;
      logic s1_ok, s2_ok, t2_acc;
      for (int m = 0; m < 4; m++) begin
        ic_m_rd_v[m] = 1'b0; ic_m_rd_a[m] = 32'd0; ic_m_rd_sz[m] = 8'd63;
        ic_m_rd_id[m] = 4'd0; ic_m_rd_byp[m] = 1'b0; ic_lo_rd_rdy[m] = 1'b0;
      end
      for (int w = 0; w < 2; w++) begin
        ic_m_wr_v[w] = 1'b0; ic_m_wr_a[w] = 32'd0; ic_m_wr_d[w] = 512'd0;
        ic_m_wr_strb[w] = 64'd0; ic_m_wr_sz[w] = 8'd63; ic_m_wr_id[w] = 4'd0;
        ic_m_wr_byp[w] = 1'b0; ic_lo_wr_rdy[w] = 1'b0;
      end
      ic_phase0 = 1'b1;
      // Pass 1: Scenario 1 (lo_rd_req_ready[0]=0, lo_wr_req_ready[0]=1) + payload/ID check
      @(negedge clk); ic_rst_n = 1'b0;
      @(posedge clk); @(negedge clk); ic_rst_n = 1'b1;
      // T0: ICache X (2-tick ready-first) & DCache Y (1-tick immediate)
      ic_m_rd_v[0] = 1'b1; ic_m_rd_a[0] = LINE_X; ic_m_rd_id[0] = 4'hA;
      ic_m_rd_v[1] = 1'b1; ic_m_rd_a[1] = LINE_Y; ic_m_rd_id[1] = 4'h5;
      @(posedge clk); #1;
      // T1: Hold ICache X (captures into up_rd_q[0]), drop DCache Y (dispatches to stg_q), present WB X (arms ready_q)
      @(negedge clk);
      ic_m_rd_v[1] = 1'b0;
      ic_m_wr_v[0] = 1'b1; ic_m_wr_a[0] = LINE_X; ic_m_wr_id[0] = 4'hC;
      ic_m_wr_d[0] = WB_PAT1; ic_m_wr_strb[0] = WB_STRB1;
      @(posedge clk); #1;
      s1_ok = ic_li_rd_v[1] && (ic_li_rd_a[1] == LINE_Y) && u_axi_ic.u_stage.up_rd_q[0].v && u_axi_ic.u_wr.ready_q[0];
      // T2 (race tick): drop ICache X, hold WB X, LLC accepts Y -> WB captures, RD0 stays in up_rd_q[0], stage empty
      @(negedge clk);
      ic_m_rd_v[0] = 1'b0; ic_lo_rd_rdy[1] = 1'b1;
      #1; t2_acc = u_axi_ic.wr_acc[0];
      @(posedge clk); #1;
      s1_ok = s1_ok && t2_acc && u_axi_ic.u_stage.up_wr_q[0].v && u_axi_ic.u_stage.up_rd_q[0].v &&
              !u_axi_ic.u_stage.stg_q.v;
      // T3: drop WB request & Y ready -> WB X dispatches to stage ahead of RD0 X
      @(negedge clk);
      ic_m_wr_v[0] = 1'b0; ic_lo_rd_rdy[1] = 1'b0;
      @(posedge clk); #1;
      s1_ok = s1_ok && ic_li_wr_v[0] && !ic_li_rd_v[0] && (ic_li_wr_a[0] == LINE_X) &&
              (ic_li_wr_id[0] == 4'hC) && (ic_li_wr_d[0] == WB_PAT1) && (ic_li_wr_strb[0] == WB_STRB1) &&
              u_axi_ic.u_stage.up_rd_q[0].v;
      // T4: stall WB 1 tick -> payload remains stable & RD0 X stays queued
      @(posedge clk); #1;
      s1_ok = s1_ok && ic_li_wr_v[0] && (ic_li_wr_d[0] == WB_PAT1) && (ic_li_wr_strb[0] == WB_STRB1) &&
              u_axi_ic.u_stage.up_rd_q[0].v;
      // T5: Scenario 1 liveness — lo_wr_req_ready[0]=1 while lo_rd_req_ready[0]=0 -> WB drains, then RD0 X stages
      @(negedge clk); ic_lo_wr_rdy[0] = 1'b1; ic_lo_rd_rdy[0] = 1'b0;
      @(posedge clk); #1;
      s1_ok = s1_ok && ic_li_rd_v[0] && !ic_li_wr_v[0] && (ic_li_rd_a[0] == LINE_X) && (ic_li_rd_id[0] == 4'hA);
      // T6: accept RD0 X -> interconnect drains cleanly
      @(negedge clk); ic_lo_wr_rdy[0] = 1'b0; ic_lo_rd_rdy[0] = 1'b1;
      @(posedge clk); #1;
      s1_ok = s1_ok && !u_axi_ic.u_stage.stg_q.v && !u_axi_ic.u_stage.up_rd_q[0].v && !u_axi_ic.u_stage.up_wr_q[0].v;

      // Pass 2: Scenario 2 ordering (both lo_rd_req_ready[0]=1 and lo_wr_req_ready[0]=1 from T3 -> WB beats RD0)
      @(negedge clk); ic_lo_rd_rdy[0] = 1'b0; ic_rst_n = 1'b0;
      @(posedge clk); @(negedge clk); ic_rst_n = 1'b1;
      ic_m_rd_v[0] = 1'b1; ic_m_rd_a[0] = LINE_X; ic_m_rd_id[0] = 4'hA;
      ic_m_rd_v[1] = 1'b1; ic_m_rd_a[1] = LINE_Y; ic_m_rd_id[1] = 4'h5;
      @(posedge clk); #1;
      @(negedge clk);
      ic_m_rd_v[1] = 1'b0;
      ic_m_wr_v[0] = 1'b1; ic_m_wr_a[0] = LINE_X; ic_m_wr_id[0] = 4'hC;
      ic_m_wr_d[0] = WB_PAT1; ic_m_wr_strb[0] = WB_STRB1;
      @(posedge clk); #1;
      @(negedge clk); ic_m_rd_v[0] = 1'b0; ic_lo_rd_rdy[1] = 1'b1;
      @(posedge clk); #1;
      @(negedge clk); ic_m_wr_v[0] = 1'b0; ic_lo_rd_rdy[1] = 1'b0;
      ic_lo_wr_rdy[0] = 1'b1; ic_lo_rd_rdy[0] = 1'b1;
      @(posedge clk); #1; // T3 post-edge: WB X presented FIRST even with both ready
      s2_ok = ic_li_wr_v[0] && !ic_li_rd_v[0] && (ic_li_wr_a[0] == LINE_X) && (ic_li_wr_d[0] == WB_PAT1);
      @(posedge clk); #1; // T4 post-edge: WB X popped, now RD0 X presented SECOND
      s2_ok = s2_ok && ic_li_rd_v[0] && !ic_li_wr_v[0] && (ic_li_rd_a[0] == LINE_X) && (ic_li_rd_id[0] == 4'hA);
      @(negedge clk); ic_lo_wr_rdy[0] = 1'b0; ic_lo_rd_rdy[0] = 1'b0;
      check("D21_axi_ic_wb_dispatch_race", s1_ok && s2_ok,
            $sformatf("scen1=%0b scen2=%0b", s1_ok, s2_ok));
    end

    // =========================================================================
    // [D21] Full axi_interconnect: same-tick pre_r_en + wr_acc[0] race
    // =========================================================================
    begin
      localparam logic [31:0]  LINE_X   = 32'h8000_1000;
      localparam logic [31:0]  LINE_Y   = 32'h8000_2000;
      localparam logic [511:0] WB_PAT2  = {16{32'hDEAD_BEEF}};
      localparam logic [63:0]  WB_STRB2 = 64'hF0F0_F0F0_0F0F_0F0F;
      logic ok, t2_acc;
      for (int m = 0; m < 4; m++) begin
        ic_m_rd_v[m] = 1'b0; ic_m_rd_a[m] = 32'd0; ic_m_rd_sz[m] = 8'd63;
        ic_m_rd_id[m] = 4'd0; ic_m_rd_byp[m] = 1'b0; ic_lo_rd_rdy[m] = 1'b0;
      end
      for (int w = 0; w < 2; w++) begin
        ic_m_wr_v[w] = 1'b0; ic_m_wr_a[w] = 32'd0; ic_m_wr_d[w] = 512'd0;
        ic_m_wr_strb[w] = 64'd0; ic_m_wr_sz[w] = 8'd63; ic_m_wr_id[w] = 4'd0;
        ic_m_wr_byp[w] = 1'b0; ic_lo_wr_rdy[w] = 1'b0;
      end
      ic_phase0 = 1'b1;
      @(negedge clk); ic_rst_n = 1'b0;
      @(posedge clk); @(negedge clk); ic_rst_n = 1'b1;
      // T0: ICache X + DCache Y
      ic_m_rd_v[0] = 1'b1; ic_m_rd_a[0] = LINE_X; ic_m_rd_id[0] = 4'hA;
      ic_m_rd_v[1] = 1'b1; ic_m_rd_a[1] = LINE_Y; ic_m_rd_id[1] = 4'h5;
      @(posedge clk); #1;
      // T1: Hold ICache X, drop DCache Y, present WB X (arms ready_q[0])
      @(negedge clk);
      ic_m_rd_v[1] = 1'b0;
      ic_m_wr_v[0] = 1'b1; ic_m_wr_a[0] = LINE_X; ic_m_wr_id[0] = 4'hE;
      ic_m_wr_d[0] = WB_PAT2; ic_m_wr_strb[0] = WB_STRB2;
      @(posedge clk); #1;
      // T2 (pre_r_en race tick): keep lo_rd_req_ready[1]=0 while wr_acc[0]=1 -> RD0 X MUST NOT preempt Y!
      @(negedge clk);
      ic_m_rd_v[0] = 1'b0; ic_lo_rd_rdy[1] = 1'b0;
      #1; t2_acc = u_axi_ic.wr_acc[0];
      @(posedge clk); #1;
      ok = t2_acc && u_axi_ic.u_stage.up_wr_q[0].v && u_axi_ic.u_stage.up_rd_q[0].v &&
           u_axi_ic.u_stage.stg_q.v && !u_axi_ic.u_stage.stg_q.is_wr &&
           (u_axi_ic.u_stage.stg_q.master == 2'd1) && !u_axi_ic.u_stage.pre_r_q;
      // T3: drop WB request, keep Y stalled -> captured WB X preempts stalled Y (pre_w_en=1)
      @(negedge clk); ic_m_wr_v[0] = 1'b0;
      @(posedge clk); #1;
      ok = ok && ic_li_wr_v[0] && (ic_li_wr_a[0] == LINE_X) && (ic_li_wr_id[0] == 4'hE) &&
           (ic_li_wr_d[0] == WB_PAT2) && (ic_li_wr_strb[0] == WB_STRB2) &&
           u_axi_ic.u_stage.up_rd_q[0].v && (u_axi_ic.u_stage.up_rd_q[0].id == 4'hA) &&
           u_axi_ic.u_stage.up_rd_q[1].v && (u_axi_ic.u_stage.up_rd_q[1].id == 4'h5);
      // T4: accept WB X -> both reads preserved cleanly (one staged, one queued)
      @(negedge clk); ic_lo_wr_rdy[0] = 1'b1;
      @(posedge clk); #1;
      ok = ok && !ic_li_wr_v[0] && u_axi_ic.u_stage.stg_q.v && !u_axi_ic.u_stage.stg_q.is_wr &&
           ((ic_li_rd_v[0] && (ic_li_rd_id[0] == 4'hA) && u_axi_ic.u_stage.up_rd_q[1].v &&
             (u_axi_ic.u_stage.up_rd_q[1].id == 4'h5)) ||
            (ic_li_rd_v[1] && (ic_li_rd_id[1] == 4'h5) && u_axi_ic.u_stage.up_rd_q[0].v &&
             (u_axi_ic.u_stage.up_rd_q[0].id == 4'hA)));
      @(negedge clk); ic_lo_wr_rdy[0] = 1'b0;
      check("D21_axi_ic_wb_read_preempt_race", ok, "pre_r_en + wr_acc[0] race failed");
    end

    // =========================================================================
    // [D21] Full axi_interconnect: pre_r_q hysteresis aligned with u_wr.ready_q[0]
    // =========================================================================
    begin
      localparam logic [31:0]  LINE_X   = 32'h8000_1000;
      localparam logic [31:0]  LINE_Y   = 32'h8000_2000;
      localparam logic [511:0] WB_PAT3  = {16{32'h1234_5678}};
      localparam logic [63:0]  WB_STRB3 = 64'hAAAA_5555_FFFF_00FF;
      logic ok, t2_acc;
      for (int m = 0; m < 4; m++) begin
        ic_m_rd_v[m] = 1'b0; ic_m_rd_a[m] = 32'd0; ic_m_rd_sz[m] = 8'd63;
        ic_m_rd_id[m] = 4'd0; ic_m_rd_byp[m] = 1'b0; ic_lo_rd_rdy[m] = 1'b0;
      end
      for (int w = 0; w < 2; w++) begin
        ic_m_wr_v[w] = 1'b0; ic_m_wr_a[w] = 32'd0; ic_m_wr_d[w] = 512'd0;
        ic_m_wr_strb[w] = 64'd0; ic_m_wr_sz[w] = 8'd63; ic_m_wr_id[w] = 4'd0;
        ic_m_wr_byp[w] = 1'b0; ic_lo_wr_rdy[w] = 1'b0;
      end
      ic_phase0 = 1'b1;
      @(negedge clk); ic_rst_n = 1'b0;
      @(posedge clk); @(negedge clk); ic_rst_n = 1'b1;
      // Setup: get stg_q = RD(0, X) and up_rd_q[1] = RD(1, Y) with pre_r_q = 0
      ic_m_rd_v[0] = 1'b1; ic_m_rd_a[0] = LINE_X; ic_m_rd_id[0] = 4'hA;
      @(posedge clk); #1; // arm ready_q[0]
      @(posedge clk); #1; // capture RD(0, X) into up_rd_q[0]
      @(negedge clk);
      ic_m_rd_v[0] = 1'b0;
      ic_m_rd_v[1] = 1'b1; ic_m_rd_a[1] = LINE_Y; ic_m_rd_id[1] = 4'h5;
      @(posedge clk); #1; // RD(0, X) dispatches to stg_q, RD(1, Y) captures into up_rd_q[1]
      ok = ic_li_rd_v[0] && (ic_li_rd_a[0] == LINE_X) && u_axi_ic.u_stage.up_rd_q[1].v && !u_axi_ic.u_stage.pre_r_q;
      // T0: drop DCache Y req, present WB X (blocked by stg_q=X -> ready_q[0] stays 0); RD(1, Y) preempts RD(0, X)
      @(negedge clk);
      ic_m_rd_v[1] = 1'b0;
      ic_m_wr_v[0] = 1'b1; ic_m_wr_a[0] = LINE_X; ic_m_wr_id[0] = 4'hD;
      ic_m_wr_d[0] = WB_PAT3; ic_m_wr_strb[0] = WB_STRB3;
      @(posedge clk); #1;
      ok = ok && ic_li_rd_v[1] && (ic_li_rd_a[1] == LINE_Y) && u_axi_ic.u_stage.up_rd_q[0].v &&
           u_axi_ic.u_stage.pre_r_q && !u_axi_ic.u_wr.ready_q[0];
      // T1: hysteresis tick (pre_r_q==1 suppresses pre_r_en -> pre_r_q<=0; stg_q=Y unblocks WB X -> ready_q[0]<=1)
      @(posedge clk); #1;
      ok = ok && ic_li_rd_v[1] && u_axi_ic.u_stage.up_rd_q[0].v &&
           !u_axi_ic.u_stage.pre_r_q && u_axi_ic.u_wr.ready_q[0];
      // T2 (hysteresis-aligned race tick): pre_r_q==0 & wr_acc[0]==1 -> RD(0, X) MUST stay in up_rd_q[0]!
      @(negedge clk); #1; t2_acc = u_axi_ic.wr_acc[0];
      @(posedge clk); #1;
      ok = ok && t2_acc && u_axi_ic.u_stage.up_wr_q[0].v && u_axi_ic.u_stage.up_rd_q[0].v &&
           ic_li_rd_v[1] && !u_axi_ic.u_stage.pre_r_q;
      // T3: drop WB X req -> captured WB X preempts stalled Y with payload/strb/ID intact
      @(negedge clk); ic_m_wr_v[0] = 1'b0;
      @(posedge clk); #1;
      ok = ok && ic_li_wr_v[0] && (ic_li_wr_a[0] == LINE_X) && (ic_li_wr_id[0] == 4'hD) &&
           (ic_li_wr_d[0] == WB_PAT3) && (ic_li_wr_strb[0] == WB_STRB3) &&
           u_axi_ic.u_stage.up_rd_q[0].v && (u_axi_ic.u_stage.up_rd_q[0].id == 4'hA) &&
           u_axi_ic.u_stage.up_rd_q[1].v && (u_axi_ic.u_stage.up_rd_q[1].id == 4'h5);
      check("D21_axi_ic_wb_preempt_hysteresis", ok, "pre_r_q hysteresis-aligned race failed");
    end

    if (fail_cnt == 0) begin
      $display("FORMAL_FIXES_TB: ALL 42 TESTS PASSED");
      $finish;
    end else begin
      $display("FORMAL_FIXES_TB: %0d TEST(S) FAILED", fail_cnt);
      $fatal(1, "formal_fixes_tb failed");
    end
  end

endmodule

`default_nettype wire
