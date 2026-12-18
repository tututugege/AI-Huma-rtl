// Central SVA bind declarations (compiled only when SOC_SVA=1; zero impact on synthesis or fast builds)
bind rob_core sva_rob u_sva_rob (
  .clk             (clk),
  .rst_n           (rst_n),
  .count_q         (count_w),
  .head_oh_q       (rd_onehot_q[ROB_BANK_NUM-1]),
  .hb_oh_q         (hb_oh_q),
  .rob2dis_empty   (rob2dis_empty),
  .rob2dis_free    (rob2dis_free),
  .commit_valid    (commit_valid),
  .bcast_flush     (bcast_flush),
  .bcast_exception (bcast_exception),
  .bcast_interrupt (bcast_interrupt),
  .dec_mispred     (dec_mispred)
);

bind ren_core sva_ren u_sva_ren (
  .clk         (clk),
  .rst_n       (rst_n),
  .free_count  (free_count),
  .alloc_req   (alloc_req),
  .alloc_valid (alloc_valid),
  .fire        (fire),
  .elim        (elim),
  .walk_active (walk_active),
  .rob_flush   (rob_flush),
  .dec_mispred (dec_mispred)
);

bind lp_core sva_lsu u_sva_lsu (
  .clk                       (clk),
  .rst_n                     (rst_n),
  .count_q                   (count_q),
  .ccount_q                  (ccount_q),
  .o_stq_free                (o_stq_free),
  .o_ldq_free                (o_ldq_free),
  .o_committed_store_pending (o_committed_store_pending),
  .wcb_any_valid             (wcb_any_valid),
  .unc_valid_q               (unc_valid_q),
  .rsv_valid_q               (rsv_valid_q)
);

bind soc_top sva_axi_ddr u_sva_axi_ddr (
  .clk       (clk),
  .rst_n     (rst_n),
  .d_arvalid (d_arvalid),
  .d_arready (d_arready),
  .d_arid    (d_arid),
  .d_araddr  (d_araddr),
  .d_arlen   (d_arlen),
  .d_rvalid  (d_rvalid),
  .d_rready  (d_rready),
  .d_awvalid (d_awvalid),
  .d_awready (d_awready),
  .d_awid    (d_awid),
  .d_awaddr  (d_awaddr),
  .d_awlen   (d_awlen),
  .d_wvalid  (d_wvalid),
  .d_wready  (d_wready),
  .d_wdata   (d_wdata),
  .d_wstrb   (d_wstrb),
  .d_wlast   (d_wlast),
  .d_bvalid  (d_bvalid),
  .d_bready  (d_bready)
);

bind back_top sva_csr u_sva_csr (
  .clk                        (clk),
  .rst_n                      (rst_n),
  .rob_bcast_flush            (rob_bcast_flush),
  .rob_bcast_exception        (rob_bcast_exception),
  .rob_bcast_ecall            (rob_bcast_ecall),
  .rob_bcast_illegal_inst     (rob_bcast_illegal_inst),
  .rob_bcast_page_fault_inst  (rob_bcast_page_fault_inst),
  .rob_bcast_page_fault_load  (rob_bcast_page_fault_load),
  .rob_bcast_page_fault_store (rob_bcast_page_fault_store),
  .rob_bcast_breakpoint       (rob_bcast_breakpoint),
  .rob2csr_commit             (rob2csr_commit),
  .rob2csr_interrupt_resp     (rob2csr_interrupt_resp),
  .rob2csr_fs_dirty           (rob2csr_fs_dirty),
  .rob2csr_fflags             (rob2csr_fflags),
  .rob_commit_valid           (rob_commit_valid),
  .ren_reclaim_all            (u_ren.u_core.reclaim_all),
  .wbuf_we_q                  (u_csr.u_wbuf.we_q),
  .csr_status_privilege       (csr_status_privilege),
  .csr_status_mstatus         (csr_status_mstatus),
  .mret_act                   (u_csr.u_trap.mret_act),
  .sret_act                   (u_csr.u_trap.sret_act),
  .s_trap_only                (u_csr.u_trap.s_trap_only),
  .m_irq_any                  (u_csr.u_trap.u_class.m_irq_any),
  .s_irq_any                  (u_csr.u_trap.u_class.s_irq_any)
);
