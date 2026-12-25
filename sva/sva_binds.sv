// Central SVA bind declarations (compiled only when SOC_SVA=1; zero impact on synthesis or fast builds).
// Strictly guarded by `ifndef SYNTHESIS.
`ifndef SYNTHESIS

// =========================================================================
// 1. Core Pipeline Invariants (ROB / Rename / LSU / CSR / Legacy DDR)
// =========================================================================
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
  .rob_bcast_misalign_load    (rob_bcast_misalign_load),
  .rob_bcast_misalign_store   (rob_bcast_misalign_store),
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

// =========================================================================
// 2. L1D VIPT Scheme B Cache (sva_dcache_vipt)
// =========================================================================
bind dcache sva_dcache_vipt u_sva_dcache_vipt (
  .clk                  (clk),
  .rst_n                (rst_n),
  .slot_valid           (slot_valid),
  .slot_tlb_ok          (slot_tlb_ok),
  .slot_replayed        (slot_replayed),
  .st_addr              (st_addr),
  .ld_lu_way_oh         (ld_lu_way_oh),
  .st_rd_valid          (st_rd_valid),
  .st_rd_tag            (st_rd_tag),
  .s2f_valid            (s2f_valid),
  .s2f_vcolor           (s2f_vcolor),
  .s2f_line             (s2f_line),
  .fs_valid             (fs_valid),
  .fs_dirty             (fs_dirty),
  .fs_tag               (fs_tag),
  .fill_valid           (fill_valid),
  .fill_victim          (fill_victim),
  .fill_way_tgt         (fill_way_tgt),
  .fill_done            (fill_done),
  .fill_done_id         (fill_done_id),
  .evict_valid          (evict_valid),
  .evict_line           (evict_line),
  .dirty_evict_valid    (dirty_evict_valid),
  .syn_inval_en         (syn_inval_en),
  .syn_evict_swb_en     (syn_evict_swb_en),
  .probe_resp_valid     (probe_resp_valid),
  .probe_resp_done      (probe_resp_done),
  .probe_resp_syn_dirty (probe_resp_syn_dirty),
  .probe_syn            (probe_syn),
  .arr_valid_q          (u_arr.valid_q),
  .mshr_valid_q         (u_mshr.valid_q),
  .mshr_valid_a         (u_mshr.valid_a),
  .mshr_issued_q        (u_mshr.issued_q),
  .mshr_nofill_q        (u_mshr.nofill_q),
  .mshr_discard_spec_q  (u_mshr.discard_spec_q),
  .mshr_alloc_en        (u_mshr.alloc_en),
  .mshr_valid_mask      (mshr_valid_mask),
  .mshr_line_q          (u_mshr.line_q),
  .mshr_n_valid_q       (u_mshr.n_valid_q),
  .mshr_free            (mshr_free),
  .mshr_hold_valid_q    (u_mshr.hold_valid_q),
  .mshr_hold_id_q       (u_mshr.hold_id_q),
  .mshr_resp_valid      (mshr_resp_valid),
  .mshr_resp_ready      (mshr_resp_ready),
  .mshr_resp_id         (mshr_resp_id),
  .wb_valid_q           (u_wb.valid_q),
  .wb_count_q           (u_wb.count_q),
  .wb_free              (wb_free),
  .wb_has_room          (wb_has_room),
  .wb_resp_valid        (wb_resp_valid),
  .swb_valid_q          (u_swb.valid_q),
  .swb_set_q            (u_swb.set_q),
  .swb_way_q            (u_swb.way_q),
  .swb_bmask_q          (u_swb.bmask_q),
  .swb_ovf_dbg          (u_swb.ovf_dbg)
);

// =========================================================================
// 3. L2 Banks, L3 Slices, & L2 <-> L3 Coherence / Credit Conservation
// =========================================================================
bind l2_bank sva_l2_bank u_sva_l2_bank (
  .clk               (clk),
  .rst_n             (rst_n),
  .bank_id_i         (bank_id_i),
  .s2_exec           (s2_exec),
  .s2_kind           (s2_q.kind),
  .s2_mshr_slot      (s2_q.mshr_slot),
  .s2_hit_vec        (s2_hit_vec),
  .mshr_state        ('{mshr_q[5].state, mshr_q[4].state, mshr_q[3].state,
                        mshr_q[2].state, mshr_q[1].state, mshr_q[0].state}),
  .mshr_line         ({mshr_q[5].addr[ttg_cfg_pkg::PA_BITS-1:6], mshr_q[4].addr[ttg_cfg_pkg::PA_BITS-1:6], mshr_q[3].addr[ttg_cfg_pkg::PA_BITS-1:6],
                       mshr_q[2].addr[ttg_cfg_pkg::PA_BITS-1:6], mshr_q[1].addr[ttg_cfg_pkg::PA_BITS-1:6], mshr_q[0].addr[ttg_cfg_pkg::PA_BITS-1:6]}),
  .mshr_stale_drop   ({mshr_q[5].stale_drop, mshr_q[4].stale_drop, mshr_q[3].stale_drop,
                       mshr_q[2].stale_drop, mshr_q[1].stale_drop, mshr_q[0].stale_drop}),
  .mshr_is_bypass    ({mshr_q[5].is_bypass, mshr_q[4].is_bypass, mshr_q[3].is_bypass,
                       mshr_q[2].is_bypass, mshr_q[1].is_bypass, mshr_q[0].is_bypass}),
  .mshr_waiter_cnt   ({mshr_q[5].waiter_cnt, mshr_q[4].waiter_cnt, mshr_q[3].waiter_cnt,
                       mshr_q[2].waiter_cnt, mshr_q[1].waiter_cnt, mshr_q[0].waiter_cnt}),
  .mshr_beats_done   ({mshr_q[5].beats_done, mshr_q[4].beats_done, mshr_q[3].beats_done,
                       mshr_q[2].beats_done, mshr_q[1].beats_done, mshr_q[0].beats_done}),
  .vqd_state         ('{vqd_q[3].state, vqd_q[2].state, vqd_q[1].state, vqd_q[0].state}),
  .s3_mshr_alloc_v   (s3_mshr_alloc_v),
  .s3_mshr_alloc_idx (s3_mshr_alloc_idx),
  .s3_vqd_alloc_v    (s3_vqd_alloc_v),
  .s3_vqd_alloc_idx  (s3_vqd_alloc_idx),
  .dn_r_hs           (dn_r_hs),
  .dn_r_slot         (dn_r_slot),
  .dn_b_hs           (dn_b_hs),
  .dn_b_slot         (dn_b_slot),
  .ptw_cnt_q         (ptw_cnt_q),
  .rd_cnt_q          (rd_cnt_q),
  .wr_cnt_q          (wr_cnt_q),
  .pf_cnt_q          (pf_cnt_q),
  .rout_cnt_q        (rout_cnt_q)
);

bind l3_slice sva_l3_slice u_sva_l3_slice (
  .clk               (clk),
  .rst_n             (rst_n),
  .slice_id_i        (slice_id_i),
  .s3_exec           (s3_exec),
  .s3_kind           (s3_q.kind),
  .s3_mshr_slot      (s3_q.mshr_slot),
  .s3_hit_vec        (s3_hit_vec),
  .mshr_state        ('{mshr_q[7].state, mshr_q[6].state, mshr_q[5].state, mshr_q[4].state,
                        mshr_q[3].state, mshr_q[2].state, mshr_q[1].state, mshr_q[0].state}),
  .mshr_line         ({mshr_q[7].addr[ttg_cfg_pkg::PA_BITS-1:6], mshr_q[6].addr[ttg_cfg_pkg::PA_BITS-1:6], mshr_q[5].addr[ttg_cfg_pkg::PA_BITS-1:6], mshr_q[4].addr[ttg_cfg_pkg::PA_BITS-1:6],
                       mshr_q[3].addr[ttg_cfg_pkg::PA_BITS-1:6], mshr_q[2].addr[ttg_cfg_pkg::PA_BITS-1:6], mshr_q[1].addr[ttg_cfg_pkg::PA_BITS-1:6], mshr_q[0].addr[ttg_cfg_pkg::PA_BITS-1:6]}),
  .mshr_stale_drop   ({mshr_q[7].stale_drop, mshr_q[6].stale_drop, mshr_q[5].stale_drop, mshr_q[4].stale_drop,
                       mshr_q[3].stale_drop, mshr_q[2].stale_drop, mshr_q[1].stale_drop, mshr_q[0].stale_drop}),
  .mshr_is_bypass    ({mshr_q[7].is_bypass, mshr_q[6].is_bypass, mshr_q[5].is_bypass, mshr_q[4].is_bypass,
                       mshr_q[3].is_bypass, mshr_q[2].is_bypass, mshr_q[1].is_bypass, mshr_q[0].is_bypass}),
  .mshr_waiter_cnt   ({mshr_q[7].waiter_cnt, mshr_q[6].waiter_cnt, mshr_q[5].waiter_cnt, mshr_q[4].waiter_cnt,
                       mshr_q[3].waiter_cnt, mshr_q[2].waiter_cnt, mshr_q[1].waiter_cnt, mshr_q[0].waiter_cnt}),
  .mshr_beats_done   ({mshr_q[7].beats_done, mshr_q[6].beats_done, mshr_q[5].beats_done, mshr_q[4].beats_done,
                       mshr_q[3].beats_done, mshr_q[2].beats_done, mshr_q[1].beats_done, mshr_q[0].beats_done}),
  .vqd_state         ('{vqd_q[7].state, vqd_q[6].state, vqd_q[5].state, vqd_q[4].state,
                        vqd_q[3].state, vqd_q[2].state, vqd_q[1].state, vqd_q[0].state}),
  .s3_mshr_alloc_v   (s3_mshr_alloc_v),
  .s3_mshr_alloc_idx (s3_mshr_alloc_idx),
  .s3_vqd_alloc_v    (s3_vqd_alloc_v),
  .s3_vqd_alloc_idx  (s3_vqd_alloc_idx),
  .dn_r_hs           (dn_r_hs),
  .dn_r_slot         (dn_r_slot),
  .dn_b_hs           (dn_b_hs),
  .dn_b_slot         (dn_b_slot),
  .rd_cnt_q          (rd_cnt_q),
  .wr_cnt_q          (wr_cnt_q),
  .pf_cnt_q          (pf_cnt_q),
  .rout_cnt_q        (rout_cnt_q)
);

bind l3_cache sva_l2_l3_coh u_sva_l2_l3_coh (
  .clk         (clk),
  .rst_n       (rst_n),
  .up_arvalid  (up_arvalid),
  .up_arready  (up_arready),
  .up_arid     (up_arid),
  .up_rvalid   (up_rvalid),
  .up_rready   (up_rready),
  .up_rid      (up_rid),
  .up_rlast    (up_rlast),
  .up_awvalid  (up_awvalid),
  .up_awready  (up_awready),
  .up_awid     (up_awid),
  .up_bvalid   (up_bvalid),
  .up_bready   (up_bready),
  .up_bid      (up_bid),
  .up_ar_cnt_q (up_ar_cnt_q),
  .up_aw_cnt_q (up_aw_cnt_q),
  .up_w_cnt_q  (up_w_cnt_q),
  .up_r_cnt_q  (up_r_cnt_q),
  .up_b_cnt_q  (up_b_cnt_q),
  .d_arvalid   (d_arvalid),
  .d_arready   (d_arready),
  .d_arid      (d_arid),
  .d_arlen     (d_arlen),
  .d_rvalid    (d_rvalid),
  .d_rready    (d_rready),
  .d_rid       (d_rid),
  .d_awvalid   (d_awvalid),
  .d_awready   (d_awready),
  .d_awid      (d_awid),
  .d_bvalid    (d_bvalid),
  .d_bready    (d_bready),
  .d_bid       (d_bid)
);

// =========================================================================
// 4. Unified FTQ-64 / IBuf & S3 Late-Override BPU (sva_ftq, sva_bpu)
// =========================================================================
bind ftq_ibuf sva_ftq u_sva_ftq (
  .clk              (clk),
  .rst_n            (rst_n),
  .train_ptr        (train_ptr),
  .comm_ptr         (comm_ptr),
  .pd_ptr           (pd_ptr),
  .s2_ptr           (s2_ptr),
  .ifu_ptr          (ifu_ptr),
  .bpu_ptr          (u_ptr.bpu_ptr),
  .s0_wr_idx        (s0_wr_idx),
  .s2_wr_idx        (u_pc.s2_wr_idx),
  .ftq_full         (ftq_full),
  .train_active     (train_active),
  .s0_wr_eff        (s0_wr_eff),
  .s2_wr_eff        (s2_wr_eff),
  .sc_patch_eff     (sc_patch_eff),
  .pd_fire_eff      (pd_fire_eff),
  .mispred_eff      (mispred_eff),
  .rob_bcast_flush  (rob_bcast_flush),
  .ib_count         (ib_count),
  .ib_pop_oh        ({idu_fire[7], u_ibuf.pop07_oh[7] & ~idu_fire[7], u_ibuf.pop07_oh[6:0]}),
  .push_cnt         (push_cnt),
  .queue_clear      (queue_clear),
  .idu_consume_fire (idu_consume_fire),
  .ibuf2idu_valid   (ibuf2idu_valid)
);

bind bpu sva_bpu u_sva_bpu (
  .clk               (clk),
  .rst_n             (rst_n),
  .refetch           (refetch),
  .icache_read_valid (icache_read_valid),
  .s2_wr_req         (s2_wr_req),
  .sc_patch_en       (sc_patch_en),
  .override_valid    (override_valid),
  .override_squash_n (override_squash_n),
  .d_valid           (d_valid),
  .s2_ovr            (s2_ovr),
  .s3_ovr_ff         (s3_ovr_ff),
  .s0_late_rd        (s0_late_rd),
  .r0_valid          (r0_q.valid),
  .r1_valid          (r1_q.valid),
  .r_s3_valid        (r_s3_q.valid),
  .r_s3_ovr          (r_s3_q.s3_ovr),
  .rf_valid          (rf_valid),
  .rf_blk            (rf_blk),
  .next_rf_valid     (next_rf_valid),
  .next_rf_blk       (next_rf_blk),
  .pd_restore        (pd_restore),
  .rep_ok            (rep_ok)
);

// =========================================================================
// 5. All 7 Issue Queues, FP WB Gate, & 4Bx4R Banked PRF (sva_isu_prf)
// =========================================================================
bind isu_iq sva_isu_iq #(
  .SIZE      (SIZE),
  .DW        (DW),
  .NP        (NP),
  .QID       (QID),
  .CAP_READY (CAP_READY)
) u_sva_isu_iq (
  .clk              (clk),
  .rst_n            (rst_n),
  .slot_valid       (slot_valid),
  .used_q           (used_q),
  .grant_free_cnt_q (grant_free_cnt_q),
  .flush_br_q       (flush_br_q),
  .flush_all        (flush_all),
  .issue_block      (issue_block),
  .ready_num        (ready_num),
  .write_slot       (write_slot),
  .grant_valid      (grant_valid),
  .granted_slot     (granted_slot),
  .granted_by_port  (granted_by_port)
);

bind isu_fp_gate sva_isu_fp_gate #(
  .NC (NC)
) u_sva_isu_fp_gate (
  .clk        (clk),
  .rst_n      (rst_n),
  .flush_all  (flush_all),
  .busy_q     (busy_q),
  .eff_busy   (eff_busy),
  .cand_valid (cand_valid),
  .cand_fpw   (cand_fpw),
  .gate_ok    (gate_ok),
  .lat_1h     (lat_1h)
);

bind prf sva_prf #(
  .N_INT_RD (N_INT_RD),
  .INT_WL   (INT_WL),
  .WL       (WL),
  .FPL      (FPL),
  .NU       (NU),
  .NC       (NC)
) u_sva_prf (
  .clk              (clk),
  .rst_n            (rst_n),
  .rf_req_valid     (rf_req_valid),
  .int_rd_preg_lo   (int_rd_preg_lo),
  .rf_rd_sel        (rf_rd_sel),
  .rf_req_ok        (rf_req_ok),
  .bank_rd_lo       (bank_rd_lo),
  .bank_rd_hi       (bank_rd_hi),
  .int_wb_wen       (int_wb_wen),
  .int_wb_dest_preg (int_wb_dest_preg),
  .fw_wen           (fw_wen),
  .fw_dest          (fw_dest),
  .u_w              (u_w),
  .u_left_rem       (u_left[NC]),
  .wb_wen_q         (wb_wen_q),
  .wb_dest_preg_q   (wb_dest_preg_q)
);

// =========================================================================
// 6. ITLB / DTLB & PTW 4-Slot Queue / L2TLB / Sv39 PTE (sva_tlb_ptw)
// =========================================================================
bind tlb_mmu_core sva_tlb_core #(
  .LANES   (LANES),
  .FETCH   (FETCH),
  .ENTRIES (ENTRIES)
) u_sva_tlb_core (
  .clk              (clk),
  .rst_n            (rst_n),
  .fence            (fence),
  .cancel           (cancel),
  .ptw_flush        (ptw_flush),
  .entry_valid      (entry_valid),
  .entry_asid_ok    (entry_asid_ok),
  .entry_level      (entry_level),
  .entry_vpn        (entry_vpn),
  .entry            (entry),
  .req_valid        (req_valid),
  .req_vaddr        (req_vaddr),
  .resp_valid       (resp_valid),
  .refill_valid_end (refill_valid_end),
  .refill_end       (refill_end)
);

bind ptw_walk_engine sva_ptw u_sva_ptw (
  .clk                (clk),
  .rst_n              (rst_n),
  .state_q            (state_q),
  .owner_q            (owner_q),
  .dtlb_valid_v       ({dtlb_q[3].valid, dtlb_q[2].valid, dtlb_q[1].valid, dtlb_q[0].valid}),
  .dtlb_stlb_rd_v     ({dtlb_q[3].stlb_rd_issued, dtlb_q[2].stlb_rd_issued,
                        dtlb_q[1].stlb_rd_issued, dtlb_q[0].stlb_rd_issued}),
  .dtlb_stlb_chk_v    ({dtlb_q[3].stlb_checked, dtlb_q[2].stlb_checked,
                        dtlb_q[1].stlb_checked, dtlb_q[0].stlb_checked}),
  .dtlb_in_ptw_v      ({dtlb_q[3].in_ptw, dtlb_q[2].in_ptw, dtlb_q[1].in_ptw, dtlb_q[0].in_ptw}),
  .dtlb_resp_rdy_v    ({dtlb_q[3].resp_ready, dtlb_q[2].resp_ready,
                        dtlb_q[1].resp_ready, dtlb_q[0].resp_ready}),
  .dtlb_resp_v_q      (dtlb_resp_v_q),
  .dtlb_flush         (dtlb_flush),
  .dtlb_req_valid     (dtlb_req_valid),
  .dtlb_req_ready     (dtlb_req_ready),
  .dtlb_resp_consumed (dtlb_resp_consumed),
  .sfence_flush       (sfence_flush),
  .stlb_any_valid     (|u_l2tlb.stlb_valid_q),
  .sp_valid_q         (u_l2tlb.sp_valid_q),
  .pwc_valid_q        (u_l2tlb.pwc_valid_q),
  .stlb_wr_pend_v     (stlb_wr_pend_q.valid),
  .lk_rd_en           (lk_rd_en),
  .wr_stlb            (u_l2tlb.wr_stlb),
  .in_itlb_stlb_lk    (in_itlb_stlb_lk),
  .dtlb_chk_en        (dtlb_chk_en),
  .event_hit          (event_hit),
  .event_data         (event_data),
  .pte_level          (pte_level),
  .pte_fault          (pte_fault),
  .pte_pointer        (pte_pointer),
  .pte_leaf           (pte_leaf),
  .pte_ppn            (pte_ppn)
);

// =========================================================================
// 7. Full-AXI4 Protocol Compliance Checkers (soc_top + chip_top + L2<->L3)
// =========================================================================
bind l3_cache sva_axi_soc #(
  .DATA_W    (256),
  .ADDR_W    (ttg_cfg_pkg::PA_BITS),
  .ID_W      (6),
  .MAX_OUT   (32),
  .HAS_RLAST (1'b1),
  .NAME      ("l2_l3_axi4")
) u_sva_axi_l2_l3 (
  .clk     (clk),
  .rst_n   (rst_n),
  .arvalid (up_arvalid),
  .arready (up_arready),
  .arid    (up_arid),
  .araddr  (up_araddr),
  .arlen   (up_arlen),
  .rvalid  (up_rvalid),
  .rready  (up_rready),
  .rid     (up_rid),
  .rdata   (up_rdata),
  .rlast   (up_rlast),
  .awvalid (up_awvalid),
  .awready (up_awready),
  .awid    (up_awid),
  .awaddr  (up_awaddr),
  .awlen   (up_awlen),
  .wvalid  (up_wvalid),
  .wready  (up_wready),
  .wdata   (up_wdata),
  .wstrb   (up_wstrb),
  .wlast   (up_wlast),
  .bvalid  (up_bvalid),
  .bready  (up_bready),
  .bid     (up_bid),
  .bresp   (up_bresp)
);

bind soc_top sva_axi_soc #(
  .DATA_W    (256),
  .ADDR_W    (ttg_cfg_pkg::PA_BITS),
  .ID_W      (6),
  .MAX_OUT   (32),
  .HAS_RLAST (1'b0),
  .NAME      ("soc_ddr_axi4")
) u_sva_axi_soc_ddr (
  .clk     (clk),
  .rst_n   (core_rst_n),
  .arvalid (d_arvalid),
  .arready (d_arready),
  .arid    (d_arid),
  .araddr  (d_araddr),
  .arlen   (d_arlen),
  .rvalid  (d_rvalid),
  .rready  (d_rready),
  .rid     (d_rid),
  .rdata   (d_rdata),
  .rlast   (1'b0),
  .awvalid (d_awvalid),
  .awready (d_awready),
  .awid    (d_awid),
  .awaddr  (d_awaddr),
  .awlen   (d_awlen),
  .wvalid  (d_wvalid),
  .wready  (d_wready),
  .wdata   (d_wdata),
  .wstrb   (d_wstrb),
  .wlast   (d_wlast),
  .bvalid  (d_bvalid),
  .bready  (d_bready),
  .bid     (d_bid),
  .bresp   (d_bresp)
);

bind chip_top sva_axi_soc #(
  .DATA_W    (DDR_DATA_W),
  .ADDR_W    (ttg_cfg_pkg::PA_BITS),
  .ID_W      (DDR_ID_W),
  .MAX_OUT   (32),
  .HAS_RLAST (1'b1),
  .NAME      ("chip_ddr_axi4")
) u_sva_axi_chip_ddr (
  .clk     (clk_core),
  .rst_n   (sys_rst_n),
  .arvalid (ddr_arvalid),
  .arready (ddr_arready),
  .arid    (ddr_arid),
  .araddr  (ddr_araddr),
  .arlen   (ddr_arlen),
  .rvalid  (ddr_rvalid),
  .rready  (ddr_rready),
  .rid     (ddr_rid),
  .rdata   (ddr_rdata),
  .rlast   (ddr_rlast),
  .awvalid (ddr_awvalid),
  .awready (ddr_awready),
  .awid    (ddr_awid),
  .awaddr  (ddr_awaddr),
  .awlen   (ddr_awlen),
  .wvalid  (ddr_wvalid),
  .wready  (ddr_wready),
  .wdata   (ddr_wdata),
  .wstrb   (ddr_wstrb),
  .wlast   (ddr_wlast),
  .bvalid  (ddr_bvalid),
  .bready  (ddr_bready),
  .bid     (ddr_bid),
  .bresp   (ddr_bresp)
);

bind chip_top sva_axi_soc #(
  .DATA_W    (64),
  .ADDR_W    (ttg_cfg_pkg::PA_BITS),
  .ID_W      (4),
  .MAX_OUT   (16),
  .HAS_RLAST (1'b1),
  .NAME      ("chip_mmio_axi4")
) u_sva_axi_chip_mmio (
  .clk     (clk_core),
  .rst_n   (sys_rst_n),
  .arvalid (mmio_arvalid),
  .arready (mmio_arready),
  .arid    (mmio_arid),
  .araddr  (mmio_araddr),
  .arlen   (mmio_arlen),
  .rvalid  (mmio_rvalid),
  .rready  (mmio_rready),
  .rid     (mmio_rid),
  .rdata   (mmio_rdata),
  .rlast   (mmio_rlast),
  .awvalid (mmio_awvalid),
  .awready (mmio_awready),
  .awid    (mmio_awid),
  .awaddr  (mmio_awaddr),
  .awlen   (mmio_awlen),
  .wvalid  (mmio_wvalid),
  .wready  (mmio_wready),
  .wdata   (mmio_wdata),
  .wstrb   (mmio_wstrb),
  .wlast   (mmio_wlast),
  .bvalid  (mmio_bvalid),
  .bready  (mmio_bready),
  .bid     (mmio_bid),
  .bresp   (mmio_bresp)
);

bind chip_top sva_axi_soc #(
  .DATA_W    (64),
  .ADDR_W    (ttg_cfg_pkg::PA_BITS),
  .ID_W      (OC_ID_W),
  .MAX_OUT   (16),
  .HAS_RLAST (1'b1),
  .NAME      ("chip_bootrom_axi4")
) u_sva_axi_chip_bootrom (
  .clk     (clk_core),
  .rst_n   (sys_rst_n),
  .arvalid (mem_arvalid[0]),
  .arready (mem_arready[0]),
  .arid    (mem_arid[0]),
  .araddr  (mem_araddr[0]),
  .arlen   (mem_arlen[0]),
  .rvalid  (mem_rvalid[0]),
  .rready  (mem_rready[0]),
  .rid     (mem_rid[0]),
  .rdata   (mem_rdata[0]),
  .rlast   (mem_rlast[0]),
  .awvalid (mem_awvalid[0]),
  .awready (mem_awready[0]),
  .awid    (mem_awid[0]),
  .awaddr  (mem_awaddr[0]),
  .awlen   (mem_awlen[0]),
  .wvalid  (mem_wvalid[0]),
  .wready  (mem_wready[0]),
  .wdata   (mem_wdata[0]),
  .wstrb   (mem_wstrb[0]),
  .wlast   (mem_wlast[0]),
  .bvalid  (mem_bvalid[0]),
  .bready  (mem_bready[0]),
  .bid     (mem_bid[0]),
  .bresp   (mem_bresp[0])
);

bind chip_top sva_axi_soc #(
  .DATA_W    (64),
  .ADDR_W    (ttg_cfg_pkg::PA_BITS),
  .ID_W      (OC_ID_W),
  .MAX_OUT   (16),
  .HAS_RLAST (1'b1),
  .NAME      ("chip_sram_axi4")
) u_sva_axi_chip_sram (
  .clk     (clk_core),
  .rst_n   (sys_rst_n),
  .arvalid (mem_arvalid[1]),
  .arready (mem_arready[1]),
  .arid    (mem_arid[1]),
  .araddr  (mem_araddr[1]),
  .arlen   (mem_arlen[1]),
  .rvalid  (mem_rvalid[1]),
  .rready  (mem_rready[1]),
  .rid     (mem_rid[1]),
  .rdata   (mem_rdata[1]),
  .rlast   (mem_rlast[1]),
  .awvalid (mem_awvalid[1]),
  .awready (mem_awready[1]),
  .awid    (mem_awid[1]),
  .awaddr  (mem_awaddr[1]),
  .awlen   (mem_awlen[1]),
  .wvalid  (mem_wvalid[1]),
  .wready  (mem_wready[1]),
  .wdata   (mem_wdata[1]),
  .wstrb   (mem_wstrb[1]),
  .wlast   (mem_wlast[1]),
  .bvalid  (mem_bvalid[1]),
  .bready  (mem_bready[1]),
  .bid     (mem_bid[1]),
  .bresp   (mem_bresp[1])
);

`endif
