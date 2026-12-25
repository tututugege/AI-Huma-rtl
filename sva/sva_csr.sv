// SVA checker bound to back_top (simulation/formal only; never included in synthesis).
// Permanently locks down privileged architecture invariants (D06, D09, D14, D19, and precise traps).
`default_nettype none
`ifndef SYNTHESIS

module sva_csr
  import ttg_cfg_pkg::*;
  import csr_pkg::*;
(
  input logic                     clk,
  input logic                     rst_n,
  input logic                     rob_bcast_flush,
  input logic                     rob_bcast_exception,
  input logic                     rob_bcast_ecall,
  input logic                     rob_bcast_illegal_inst,
  input logic                     rob_bcast_page_fault_inst,
  input logic                     rob_bcast_page_fault_load,
  input logic                     rob_bcast_page_fault_store,
  input logic                     rob_bcast_misalign_load,
  input logic                     rob_bcast_misalign_store,
  input logic                     rob_bcast_breakpoint,
  input logic                     rob2csr_commit,
  input logic                     rob2csr_interrupt_resp,
  input logic                     rob2csr_fs_dirty,
  input logic [4:0]               rob2csr_fflags,
  input logic [COMMIT_WIDTH-1:0]  rob_commit_valid,
  input logic [COMMIT_WIDTH-1:0]  ren_reclaim_all,
  input logic                     wbuf_we_q,
  input logic [1:0]               csr_status_privilege,
  input logic [XLEN_BITS-1:0]     csr_status_mstatus,
  input logic                     mret_act,
  input logic                     sret_act,
  input logic                     s_trap_only,
  input logic                     m_irq_any,
  input logic                     s_irq_any
);

  // ---- D09: Any non-CSR-commit flush MUST clear csr_wbuf.we_q by the next cycle ----
  a_csr_d09_wbuf_flush_clear: assert property (@(posedge clk) disable iff (!rst_n)
    (rob_bcast_flush && !rob2csr_commit) |=> !wbuf_we_q)
    else $error("[SVA_CSR][D09] csr_wbuf.we_q remained 1 after non-CSR flush!");

  // Also check any CSR commit clears we_q on the next cycle (no stale write carryover)
  a_csr_wbuf_commit_clear: assert property (@(posedge clk) disable iff (!rst_n)
    rob2csr_commit |=> !wbuf_we_q)
    else $error("[SVA_CSR][D09] csr_wbuf.we_q remained 1 after rob2csr_commit!");

  // ---- D14: Privilege mode and mstatus.MPP must NEVER enter reserved encoding 2'b10 ----
  a_csr_d14_priv_valid: assert property (@(posedge clk) disable iff (!rst_n)
    csr_status_privilege != 2'b10)
    else $error("[SVA_CSR][D14] csr_status_privilege entered reserved encoding 2'b10!");

  a_csr_d14_mpp_valid: assert property (@(posedge clk) disable iff (!rst_n)
    csr_status_mstatus[MSTATUS_MPP +: 2] != 2'b10)
    else $error("[SVA_CSR][D14] mstatus.MPP holds reserved encoding 2'b10!");

  // ---- D06: MRET (when MPP != M) and SRET MUST clear mstatus.MPRV (bit 17) ----
  a_csr_d06_mret_clears_mprv: assert property (@(posedge clk) disable iff (!rst_n)
    (mret_act && (csr_status_mstatus[MSTATUS_MPP +: 2] != PRV_M)) |=> !csr_status_mstatus[MSTATUS_MPRV])
    else $error("[SVA_CSR][D06] mstatus.MPRV not cleared after MRET to priv < M!");

  a_csr_d06_sret_clears_mprv: assert property (@(posedge clk) disable iff (!rst_n)
    sret_act |=> !csr_status_mstatus[MSTATUS_MPRV])
    else $error("[SVA_CSR][D06] mstatus.MPRV not cleared after SRET!");

  // ---- D19: M-mode synchronous exceptions must NEVER delegate to S-mode ----
  logic sync_exc_any;
  assign sync_exc_any = rob_bcast_ecall | rob_bcast_illegal_inst | rob_bcast_page_fault_inst
                      | rob_bcast_page_fault_load | rob_bcast_page_fault_store
                      | rob_bcast_misalign_load | rob_bcast_misalign_store | rob_bcast_breakpoint;

  a_csr_d19_mmode_no_s_deleg: assert property (@(posedge clk) disable iff (!rst_n)
    ((csr_status_privilege == PRV_M) && sync_exc_any && !m_irq_any && !s_irq_any) |-> !s_trap_only)
    else $error("[SVA_CSR][D19] M-mode synchronous exception was delegated to S-mode!");

  // ---- Precise exception / interrupt: no CSR commit, no multi-commit, no arch reg/FP side effects ----
  a_csr_precise_trap_no_commit: assert property (@(posedge clk) disable iff (!rst_n)
    (rob_bcast_exception || rob2csr_interrupt_resp) |->
      (!rob2csr_commit && (rob_commit_valid[COMMIT_WIDTH-1:1] == '0) &&
       (ren_reclaim_all == '0) && !rob2csr_fs_dirty && (rob2csr_fflags == '0)))
    else $error("[SVA_CSR][PRECISE] side effect on trap/irq: csr_cmt=%0b cmt=%b reclaim=%b fs=%0b fflags=%h",
                rob2csr_commit, rob_commit_valid, ren_reclaim_all, rob2csr_fs_dirty, rob2csr_fflags);

  // ---- Functional coverage points ----
  c_csr_flush_drop_wbuf: cover property (@(posedge clk) disable iff (!rst_n)
    rob_bcast_flush && !rob2csr_commit && wbuf_we_q);
  c_csr_mret_mprv_clr:   cover property (@(posedge clk) disable iff (!rst_n)
    mret_act && (csr_status_mstatus[MSTATUS_MPP +: 2] != PRV_M) && csr_status_mstatus[MSTATUS_MPRV]);
  c_csr_sret_mprv_clr:   cover property (@(posedge clk) disable iff (!rst_n)
    sret_act && csr_status_mstatus[MSTATUS_MPRV]);
  c_csr_mmode_sync_exc:  cover property (@(posedge clk) disable iff (!rst_n)
    (csr_status_privilege == PRV_M) && sync_exc_any && !m_irq_any && !s_irq_any);
  c_csr_irq_resp:        cover property (@(posedge clk) disable iff (!rst_n)
    rob2csr_interrupt_resp);

endmodule

`endif
`default_nettype wire
