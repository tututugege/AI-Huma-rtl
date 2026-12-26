// Ref: back-end/Exu/Csr.cpp  class Csr
`default_nettype none

// CSR file, privilege, interrupt pending and trap handling. Top level only adapts ports.
module csr
  import csr_pkg::*;
  import ttg_cfg_pkg::*;
(
  input  logic        clk,
  input  logic        rst_n,
  input  logic        exe2csr_we,
  input  logic [11:0] exe2csr_idx,
  input  logic [XLEN_BITS-1:0] exe2csr_wdata,
  input  logic [1:0]  exe2csr_wcmd,
  input  logic        rob_bcast_flush,      // D09: same-cycle ROB flush (clears csr_wbuf on non-CSR flush)
  input  logic        rob_bcast_mret,
  input  logic        rob_bcast_sret,
  input  logic        rob_bcast_ecall,
  input  logic        rob_bcast_breakpoint,
  input  logic        rob_bcast_page_fault_inst,
  input  logic        rob_bcast_page_fault_load,
  input  logic        rob_bcast_page_fault_store,
  input  logic        rob_bcast_misalign_load,
  input  logic        rob_bcast_misalign_store,
  input  logic        rob_bcast_illegal_inst,
  input  logic [XLEN_BITS-1:0] rob_bcast_trap_val,
  input  logic [XLEN_BITS-1:0] rob_bcast_pc,
  input  logic        rob2csr_interrupt_resp,
  input  logic        rob2csr_commit,
  input  logic [4:0]  rob2csr_fflags,       // F/D: exception flags of the instructions committing this cycle
  input  logic        rob2csr_fs_dirty,     // F/D: one of them makes mstatus.FS Dirty
  input  logic [3:0]  rob2csr_retire_cnt,   // Zicntr: non-trapping committed instructions (0..8) for minstret
  input  logic [63:0] clint_mtime,          // Zicntr/Sstc: live CLINT mtime (registered 1 cycle inside csr_regfile)
  input  logic [3:0]  hpm_ev_inc [HPM_EV_NUM], // Zihpm/Sscofpmf: 20-event hardware PMU increments
  input  logic        interrupt_inject_software_irq_pending_valid,
  input  logic        interrupt_inject_software_irq_pending,
  input  logic        interrupt_inject_external_irq_pending_valid,
  input  logic        interrupt_inject_external_irq_pending,
  input  logic        interrupt_inject_supervisor_external_irq_pending_valid,
  input  logic        interrupt_inject_supervisor_external_irq_pending,
  input  logic        interrupt_inject_timer_irq_pending_valid,
  input  logic        interrupt_inject_timer_irq_pending,
  output logic [XLEN_BITS-1:0] csr2exe_rdata,
  output logic        csr2rob_interrupt_req,
  output logic        csr2rob_fs_off,       // F/D: mstatus.FS == Off (FP instructions are illegal)
  output logic [2:0]  csr2exe_frm,          // F/D: dynamic rounding mode
  output logic [XLEN_BITS-1:0] csr2front_epc,
  output logic [XLEN_BITS-1:0] csr2front_trap_pc,
  output logic [XLEN_BITS-1:0] csr_status_sstatus,
  output logic [XLEN_BITS-1:0] csr_status_mstatus,
  output logic [XLEN_BITS-1:0] csr_status_satp,
  output logic [1:0]  csr_status_privilege,
  output logic        csr_status_menvcfg_stce,      // Sstc: 0-level FF menvcfg.STCE for ROB head check
  output logic [2+HPM_NUM:0] csr_status_mcounteren, // Zicntr+Zihpm: 0-level FF mcounteren[10:0] for ROB head check
  output logic [2+HPM_NUM:0] csr_status_scounteren  // Zicntr+Zihpm: 0-level FF scounteren[10:0] for ROB head check
`ifdef RVFI
`ifndef SYNTHESIS
  ,
  output logic [XLEN_BITS-1:0] rvfi_csr_regs [NREG]
`endif
`endif
);

  logic [XLEN_BITS-1:0] regs     [NREG];   // effective view (mip.SEIP == seip_sw | seip_ext_q)
  logic [XLEN_BITS-1:0] regs_raw [NREG];   // raw stored view (mip.SEIP == seip_sw only, for RMW, D12)
  logic [1:0]  privilege;

  // ---- interrupts ----
  logic [NIRQ_M-1:0] m_pending;
  logic [NIRQ_S-1:0] s_pending;
  csr_irq u_irq (
    .mstatus(regs[R_MSTATUS]), .mie(regs[R_MIE]), .mip(regs[R_MIP]), .mideleg(regs[R_MIDELEG]),
    .privilege(privilege), .m_pending(m_pending), .s_pending(s_pending), .interrupt_req(csr2rob_interrupt_req));

  // ---- trap / xRET ----
  logic        trap_wr_en  [NREG];
  logic [XLEN_BITS-1:0] trap_wr_val [NREG];
  logic        trap_tval_en;
  csr_trap u_trap (
    .clk(clk), .rst_n(rst_n), .regs(regs), .m_pending(m_pending), .s_pending(s_pending),
    .interrupt_resp(rob2csr_interrupt_resp), .mret(rob_bcast_mret), .sret(rob_bcast_sret),
    .ecall(rob_bcast_ecall), .page_fault_inst(rob_bcast_page_fault_inst),
    .page_fault_load(rob_bcast_page_fault_load), .page_fault_store(rob_bcast_page_fault_store),
    .misalign_load(rob_bcast_misalign_load), .misalign_store(rob_bcast_misalign_store),
    .illegal_inst(rob_bcast_illegal_inst), .breakpoint(rob_bcast_breakpoint),
    .trap_val(rob_bcast_trap_val), .pc(rob_bcast_pc),
    .privilege(privilege), .trap_pc(csr2front_trap_pc),
    .epc(csr2front_epc), .tval_en(trap_tval_en), .wr_en(trap_wr_en), .wr_val(trap_wr_val));

  // ---- CSR instruction: read at execute (effective view), staged write (RMW reads regs_raw, D12), commit ----
  logic [11:0] pending_idx;
  logic [XLEN_BITS-1:0] std_exe_rdata, std_pend_old, hpm_exe_rdata, hpm_pend_rdata, pending_old, commit_wdata;
  logic        hpm_exe_hit, hpm_pend_hit, lcofi_pulse;
  logic        commit_fire;
  csr_read u_read_exe (.idx(exe2csr_idx), .regs(regs), .rdata(std_exe_rdata));
  csr_read u_read_pending (.idx(pending_idx), .regs(regs_raw), .rdata(std_pend_old));
  csr_hpm u_hpm (
    .clk(clk), .rst_n(rst_n),
    .exe_idx(exe2csr_idx), .pending_idx(pending_idx),
    .commit_fire(commit_fire), .commit_idx(pending_idx), .commit_wdata(commit_wdata),
    .privilege(privilege),
    .mcounteren_hpm(regs[R_MCOUNTEREN][3 +: HPM_NUM]),
    .mcountinhibit_hpm(regs[R_MCOUNTINHIBIT][3 +: HPM_NUM]),
    .hpm_ev_inc(hpm_ev_inc),
    .exe_hit(hpm_exe_hit), .exe_rdata(hpm_exe_rdata),
    .pending_hit(hpm_pend_hit), .pending_rdata(hpm_pend_rdata),
    .lcofi_pulse(lcofi_pulse)
  );
  assign csr2exe_rdata = hpm_exe_hit  ? hpm_exe_rdata  : std_exe_rdata;
  assign pending_old   = hpm_pend_hit ? hpm_pend_rdata : std_pend_old;
  csr_wbuf u_wbuf (
    .clk(clk), .rst_n(rst_n), .exe_we(exe2csr_we), .exe_idx(exe2csr_idx), .exe_wdata(exe2csr_wdata),
    .exe_wcmd(exe2csr_wcmd), .commit(rob2csr_commit), .drop(rob_bcast_flush & ~rob2csr_commit),
    .old_value(pending_old), .pending_idx(pending_idx),
    .commit_fire(commit_fire), .commit_wdata(commit_wdata));

  csr_regfile u_regfile (
    .clk(clk), .rst_n(rst_n), .trap_wr_en(trap_wr_en), .trap_wr_val(trap_wr_val), .tval_en(trap_tval_en),
    .commit_fire(commit_fire), .commit_idx(pending_idx), .commit_wdata(commit_wdata),
    .fflags_acc(rob2csr_fflags), .fs_dirty(rob2csr_fs_dirty),
    .retire_cnt(rob2csr_retire_cnt), .clint_mtime(clint_mtime), .lcofi_pulse(lcofi_pulse),
    .inj_software_valid(interrupt_inject_software_irq_pending_valid),
    .inj_software(interrupt_inject_software_irq_pending),
    .inj_external_valid(interrupt_inject_external_irq_pending_valid),
    .inj_external(interrupt_inject_external_irq_pending),
    .inj_supervisor_external_valid(interrupt_inject_supervisor_external_irq_pending_valid),
    .inj_supervisor_external(interrupt_inject_supervisor_external_irq_pending),
    .inj_timer_valid(interrupt_inject_timer_irq_pending_valid), .inj_timer(interrupt_inject_timer_irq_pending),
    .regs(regs), .regs_raw(regs_raw));

  // ---- status for MMU / LSU / front end ----
  assign csr2rob_fs_off       = (regs[R_MSTATUS][MSTATUS_FS +: 2] == 2'b00);
  assign csr2exe_frm          = regs[R_FCSR][7:5];
  assign csr_status_mstatus   = regs[R_MSTATUS];
  assign csr_status_sstatus   = regs[R_MSTATUS] & SSTATUS_MASK;
  assign csr_status_satp         = regs[R_SATP];
  assign csr_status_privilege    = privilege;
  assign csr_status_menvcfg_stce = regs[R_MENVCFG][MENVCFG_STCE];
  assign csr_status_mcounteren   = regs[R_MCOUNTEREN][2+HPM_NUM:0];
  assign csr_status_scounteren   = regs[R_SCOUNTEREN][2+HPM_NUM:0];
`ifdef RVFI
`ifndef SYNTHESIS
  assign rvfi_csr_regs           = regs;
`endif
`endif

endmodule

`default_nettype wire
