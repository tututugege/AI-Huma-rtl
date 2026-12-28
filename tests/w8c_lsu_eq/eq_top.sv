// Wave 8 W8-C cycle-exact directed + random equivalence testbench covering:
//   1. C3a + C3b: lp_rawq + lp_ms (t=0 4-entry pairwise age matrix, pure-FF kill_exist, rel32_ovl_pre_s,
//                 hoisted sign-bit rank compare, pre-decoded sta_chk_q.stq_oh) vs 08793d7 ref_lp_rawq + ref_lp_ms
//   2. C3c + C3e: lp_ptr + lp_wk (direct 4b ret_pfx_o, 2-gate blk_ret_oh, b_ret-free sta_rdy/wbp/rc/wt/res,
//                 first_ok=0/1 parallel speculation + zero-first_ix hi/lo arithmetic) vs 08793d7 ref_lp_ptr + ref_lp_wk
//   3. C5b:       lp_wb (pre-registered immutable SC payload + sc_req_live=sc_req_v_q) vs 08793d7 ref_lp_wb
//   4. C3d:       tlb_mmu resp_pa_ovf + lp_ldq_ent + lp_stq_ent (BARE normal/va_hi_nz/0x7fff_ffff & Sv39 0x7fff_ffff)
`default_nettype none

module eq_top
  import ttg_cfg_pkg::*;
  import lp_pkg::*;
  import tlb_mmu_pkg::*;
  import dis_pkg::AMO_LR;
#(
  parameter int NVEC = 50000
);

  logic clk, rst_n;
  initial begin
    clk = 1'b0;
    forever #5 clk = ~clk;
  end

  // Deterministic xorshift64* PRNG
  logic [63:0] rng;
  function automatic logic [63:0] next_rng();
    logic [63:0] x;
    x = rng;
    x ^= x >> 12;
    x ^= x << 25;
    x ^= x >> 27;
    rng = x;
    return x * 64'h2545F4914F6CDD1D;
  endfunction

  // =========================================================================
  // 1. C3a + C3b: lp_ms + lp_rawq (DUT vs 08793d7 REF)
  // =========================================================================
  logic                rq_flush, rq_mispred, rq_dec_flag;
  logic [ROBW-1:0]     rq_dec_idx, rq_rb_head;
  logic [SQW:0]        rq_head_tag;
  lp_stq_t             ms_sq [SQ];
  logic [SQ-1:0]       ms_alive, ms_head_ge;
  lp_sta_chk_t         ms_sta_chk [NST];
  lp_dis_ld_t          ms_dis_ld [NDIS];
  lp_dis_st_t          ms_dis_st [NDIS];
  lp_pl12_t            rq_pl12 [NLD];
  logic [LQ-1:0]       rq_pipe_st, rq_empty_w, rq_fb_v, rq_fb_hit;
  lp_ldq_t             rq_ldq [LQ];
  logic [NLD-1:0]      rq_cam_unk;
  logic [SQW:0]        rq_cam_lo_tag [NLD];

  logic                d_unk_any, r_unk_any;
  logic [SQ-1:0]       d_older_unk, r_older_unk;
  logic [NST-1:0]      d_sc_v, r_sc_v;
  logic [SQW-1:0]      d_sc_rank [NST], r_sc_rank [NST];
  logic [RAWQ-1:0]     d_mdp_keep, r_mdp_keep;
  lp_dis_ld_t          d_dis_ldw [NDIS], r_dis_ldw [NDIS];
  lp_dis_st_t          d_dis_stw [NDIS], r_dis_stw [NDIS];
  logic [NLD-1:0]      d_can_spec, r_can_spec;
  logic [RAWQW-1:0]    d_slot [NLD], r_slot [NLD];
  lp_rawq_t            d_rawq [RAWQ], r_rawq [RAWQ];
  logic [RAWQ-1:0]     d_rawq_v, r_rawq_v, d_vio_new, r_vio_new;
  lp_vio_req_t         d_vio_req [NST], r_vio_req [NST];

  lp_ms u_dut_ms (
    .clk, .rst_n, .sq(ms_sq), .alive_w(ms_alive), .head_q(rq_head_tag[SQW-1:0]),
    .head_ge_q(ms_head_ge), .sta_chk_q(ms_sta_chk),
    .dis_ld(ms_dis_ld), .dis_st(ms_dis_st),
    .vio_new(d_vio_new), .rawq_v_q(d_rawq_v), .rawq_q(d_rawq),
    .fb_new_v(rq_fb_v), .fb_new_hit(rq_fb_hit), .empty_w(rq_empty_w), .ldq_q(rq_ldq),
    .unk_any(d_unk_any), .has_older_unk(d_older_unk), .sc_v(d_sc_v), .sc_rank(d_sc_rank),
    .mdp_trn_keep(d_mdp_keep), .dis_ldw(d_dis_ldw), .dis_stw(d_dis_stw)
  );
  ref_lp_ms u_ref_ms (
    .clk, .rst_n, .sq(ms_sq), .alive_w(ms_alive), .head_q(rq_head_tag[SQW-1:0]),
    .head_ge_q(ms_head_ge), .sta_chk_q(ms_sta_chk),
    .dis_ld(ms_dis_ld), .dis_st(ms_dis_st),
    .vio_new(r_vio_new), .rawq_v_q(r_rawq_v), .rawq_q(r_rawq),
    .fb_new_v(rq_fb_v), .fb_new_hit(rq_fb_hit), .empty_w(rq_empty_w), .ldq_q(rq_ldq),
    .unk_any(r_unk_any), .has_older_unk(r_older_unk), .sc_v(r_sc_v), .sc_rank(r_sc_rank),
    .mdp_trn_keep(r_mdp_keep), .dis_ldw(r_dis_ldw), .dis_stw(r_dis_stw)
  );

  lp_rawq u_dut_rawq (
    .clk, .rst_n, .flush(rq_flush), .mispred(rq_mispred),
    .dec_rob_idx(rq_dec_idx), .dec_rob_flag(rq_dec_flag), .rb_head_rob_idx(rq_rb_head),
    .head_tag(rq_head_tag), .unk_any(d_unk_any), .has_older_unk(d_older_unk),
    .sc_v(d_sc_v), .sc_rank(d_sc_rank), .sta_chk_q(ms_sta_chk),
    .pl12(rq_pl12), .pipe_st(rq_pipe_st), .ldq_q(rq_ldq),
    .cam_unk(rq_cam_unk), .cam_lo_tag(rq_cam_lo_tag), .mdp_trn_keep(d_mdp_keep),
    .can_spec(d_can_spec), .l2a_rawq_slot(d_slot), .rawq_o(d_rawq),
    .rawq_v_o(d_rawq_v), .vio_new(d_vio_new), .vio_req(d_vio_req)
  );
  ref_lp_rawq u_ref_rawq (
    .clk, .rst_n, .flush(rq_flush), .mispred(rq_mispred),
    .dec_rob_idx(rq_dec_idx), .dec_rob_flag(rq_dec_flag), .rb_head_rob_idx(rq_rb_head),
    .head_tag(rq_head_tag), .unk_any(r_unk_any), .has_older_unk(r_older_unk),
    .sc_v(r_sc_v), .sc_rank(r_sc_rank), .sta_chk_q(ms_sta_chk),
    .pl12(rq_pl12), .pipe_st(rq_pipe_st), .ldq_q(rq_ldq),
    .cam_unk(rq_cam_unk), .cam_lo_tag(rq_cam_lo_tag), .mdp_trn_keep(r_mdp_keep),
    .can_spec(r_can_spec), .l2a_rawq_slot(r_slot), .rawq_o(r_rawq),
    .rawq_v_o(r_rawq_v), .vio_new(r_vio_new), .vio_req(r_vio_req)
  );

  // =========================================================================
  // 2. C3c + C3e: lp_ptr + lp_wk (DUT vs 08793d7 REF)
  // =========================================================================
  logic                pt_flush, pt_mispred, pt_dec_flag;
  logic [ROBW-1:0]     pt_dec_idx;
  logic [NCM-1:0]      pt_cm_v;
  logic [4:0]          pt_cm_type [NCM], pt_cm_amo [NCM];
  logic [SQW-1:0]      pt_cm_stq [NCM];
  logic [SQ-1:0]       pt_wbd_v, pt_done_v, pt_sq_flag;
  logic [NDIS_ST-1:0]  pt_al_req;
  logic [ROBW-1:0]     pt_sq_rob [SQ];
  logic [NRET-1:0]     pt_wcb_pop;

  logic [SQ-1:0]        d_cm_go, r_cm_go, d_al_v, r_al_v, d_ev_ret, r_ev_ret;
  logic [SQ*NDIS_ST-1:0] d_al_slot, r_al_slot;
  logic [NRET-1:0]      d_ret_pfx;
  logic [SQW-1:0]       d_head_w, r_head_w;
  logic [SQ-1:0]        d_head_ge, r_head_ge, d_head_oh, r_head_oh;
  logic                 d_head_fl, r_head_fl;
  logic [CNTW-1:0]      d_tail_tag, r_tail_tag, d_stq_free, r_stq_free;
  logic [CNTW-1:0]      d_count, r_count, d_ccount, r_ccount;
  logic [SQ-1:0]        d_alive, r_alive, d_win13, r_win13;
  logic [SQ-1:0]        d_alive_p, r_alive_p, d_alive_fd, r_alive_fd, d_alive_fl, r_alive_fl;

  lp_ptr u_dut_ptr (
    .clk, .rst_n, .flush(pt_flush), .mispred(pt_mispred),
    .dec_rob_idx(pt_dec_idx), .dec_rob_flag(pt_dec_flag),
    .cm_valid(pt_cm_v), .cm_type(pt_cm_type), .cm_amo_op(pt_cm_amo),
    .cm_stq_idx(pt_cm_stq), .wbd_vec(pt_wbd_v), .cm_go(d_cm_go),
    .al_req(pt_al_req), .al_v(d_al_v), .al_slot(d_al_slot),
    .sq_rob_idx(pt_sq_rob), .sq_rob_flag(pt_sq_flag),
    .done_q_vec(pt_done_v), .wcb_enq_pop(pt_wcb_pop),
    .ev_ret(d_ev_ret), .ret_pfx_o(d_ret_pfx),
    .head_w(d_head_w), .head_ge_q(d_head_ge), .head_oh_q(d_head_oh),
    .head_flag_w(d_head_fl), .tail_tag_w(d_tail_tag), .stq_free_w(d_stq_free),
    .count_w(d_count), .ccount_w(d_ccount),
    .alive_w(d_alive), .win13(d_win13), .alive_post(d_alive_p),
    .alive_flushed(d_alive_fd), .alive_fl(d_alive_fl)
  );
  ref_lp_ptr u_ref_ptr (
    .clk, .rst_n, .flush(pt_flush), .mispred(pt_mispred),
    .dec_rob_idx(pt_dec_idx), .dec_rob_flag(pt_dec_flag),
    .cm_valid(pt_cm_v), .cm_type(pt_cm_type), .cm_amo_op(pt_cm_amo),
    .cm_stq_idx(pt_cm_stq), .wbd_vec(pt_wbd_v), .cm_go(r_cm_go),
    .al_req(pt_al_req), .al_v(r_al_v), .al_slot(r_al_slot),
    .sq_rob_idx(pt_sq_rob), .sq_rob_flag(pt_sq_flag),
    .done_q_vec(pt_done_v), .wcb_enq_pop(pt_wcb_pop),
    .ev_ret(r_ev_ret),
    .head_w(r_head_w), .head_ge_q(r_head_ge), .head_oh_q(r_head_oh),
    .head_flag_w(r_head_fl), .tail_tag_w(r_tail_tag), .stq_free_w(r_stq_free),
    .count_w(r_count), .ccount_w(r_ccount),
    .alive_w(r_alive), .win13(r_win13), .alive_post(r_alive_p),
    .alive_flushed(r_alive_fd), .alive_fl(r_alive_fl)
  );

  logic [2:0]           wk_cause, wk_f3;
  logic [SQW-1:0]       wk_blk;
  logic [11:0]          wk_voff;
  logic [PA_BITS-1:0]   wk_pa;
  logic [SQ-1:0]        wk_ev_sta, wk_ev_data, wk_ev_sc, wk_va_v, wk_data_v, wk_sc_ok;
  logic [SQW:0]         wk_l_tag;
  lp_sta_info_t         wk_sta_info [NST];
  lp_std_t              wk_sdw [NSD];
  lp_wk_t               d_wk_o, r_wk_o;

  lp_wk u_dut_wk (
    .cause(wk_cause), .blk(wk_blk), .l_voff(wk_voff), .l_paddr(wk_pa), .l_func3(wk_f3),
    .ev_sta(wk_ev_sta), .ev_data(wk_ev_data), .ret_pfx(d_ret_pfx), .ev_sc(wk_ev_sc),
    .l_stq_tag(wk_l_tag), .head_tag({d_head_fl, d_head_w}),
    .stq_va_v(wk_va_v), .stq_data_v(wk_data_v), .stq_sc_ok(wk_sc_ok),
    .alive_post(d_alive), .sta_info(wk_sta_info), .sdw(wk_sdw), .o(d_wk_o)
  );
  ref_lp_wk u_ref_wk (
    .cause(wk_cause), .blk(wk_blk), .l_voff(wk_voff), .l_paddr(wk_pa), .l_func3(wk_f3),
    .ev_sta(wk_ev_sta), .ev_data(wk_ev_data), .ev_ret(r_ev_ret), .ev_sc(wk_ev_sc),
    .l_stq_tag(wk_l_tag), .head_tag({r_head_fl, r_head_w}),
    .stq_va_v(wk_va_v), .stq_data_v(wk_data_v), .stq_sc_ok(wk_sc_ok),
    .alive_post(r_alive), .sta_info(wk_sta_info), .sdw(wk_sdw), .o(r_wk_o)
  );

  // =========================================================================
  // 3. C5b: lp_wb (DUT vs 08793d7 REF under legal SC immutability lifecycle)
  // =========================================================================
  logic                 wb_flush, wb_mispred, wb_rsv_v;
  logic [PA_BITS-1:0]   wb_rsv_addr;
  logic [NLD-1:0]       wb_wbd_v, wb_wbd_hd;
  logic [LQW-1:0]       wb_wbd_idx [NLD];
  logic [XLEN_BITS-1:0] wb_wbd_data [NLD], wb_ldq_res [LQ];
  lp_ldq_t              wb_ldq [LQ];
  logic [LQ-1:0]        wb_wbp_vec;
  lp_stq_t              wb_sq [SQ];
  logic [SQ-1:0]        wb_alive, wb_head_ge;
  logic [FPRF_WR_BANK_NUM-1:0][1:0] wb_fpu_due_now_bank;

  logic [LQ-1:0]        d_wb_go, r_wb_go;
  logic [SQ-1:0]        d_wb_go_s, r_wb_go_s, d_sc_go, r_sc_go;
  logic [NWBP-1:0]      d_wp_acc, r_wp_acc;
  logic [LQ-1:0]        d_wp_oh [NWBP], r_wp_oh [NWBP];
  logic [NLD-1:0]       d_wb_v, r_wb_v, d_wb_rf, r_wb_rf, d_wb_de, r_wb_de;
  logic [NLD-1:0]       d_wb_pfl, r_wb_pfl, d_wb_pfs, r_wb_pfs, d_wb_mal, r_wb_mal, d_wb_mas, r_wb_mas, d_wb_isw, r_wb_isw, d_wb_ish;
  logic [XLEN_BITS-1:0] d_wb_diag [NLD], r_wb_diag [NLD], d_wb_res [NLD], r_wb_res [NLD];
  logic [PRFW-1:0]      d_wb_dst [NLD], r_wb_dst [NLD];
  logic [ROBW-1:0]      d_wb_rob [NLD], r_wb_rob [NLD];
  logic [NST-1:0]       d_sta_v, r_sta_v, d_sta_rf, r_sta_rf, d_sta_pf, r_sta_pf, d_sta_ma, r_sta_ma;
  logic [XLEN_BITS-1:0] d_sta_va [NST], r_sta_va [NST];
  logic [ROBW-1:0]      d_sta_rob [NST], r_sta_rob [NST];
  logic                 d_lr1_v, r_lr1_v, d_lr1_rf, r_lr1_rf, d_sc_clr, r_sc_clr, d_lr2_v, r_lr2_v, d_lr2_rf, r_lr2_rf;
  logic [PA_BITS-1:0]   d_lr1_a, r_lr1_a, d_lr2_a, r_lr2_a;
  logic [ROBW-1:0]      d_lr1_r, r_lr1_r, d_lr2_r, r_lr2_r;
  /* verilator lint_off UNUSEDSIGNAL */
  logic                 unused_amo_wb_fire;
  logic [PRFW-1:0]      unused_wp_wk_dest [NWBP];
  logic [NWBP-1:0]      unused_wp_wk_en;
  logic [FPRF_WR_BANK_NUM:0] unused_wbp_cls;
  /* verilator lint_on UNUSEDSIGNAL */

  lp_wb u_dut_wb (
    .clk, .rst_n, .flush(wb_flush), .mispred(wb_mispred),
    .wbd_v(wb_wbd_v), .wbd_idx(wb_wbd_idx), .wbd_hasdata(wb_wbd_hd), .wbd_data(wb_wbd_data),
    .ldq_q(wb_ldq), .ldq_res(wb_ldq_res), .wbp_vec(wb_wbp_vec),
    .sq(wb_sq), .alive_w(wb_alive), .head_ge_q(wb_head_ge),
    .rsv_valid(wb_rsv_v), .rsv_addr(wb_rsv_addr),
    .fpu_due_now_bank(wb_fpu_due_now_bank),
    .amo_wb_v(1'b0), .amo_wb_stq('0), .amo_wb_pf(1'b0), .amo_wb_ma(1'b0),
    .amo_wb_dest_en(1'b0), .amo_wb_dest('0), .amo_wb_rob('0), .amo_wb_rob_flag(1'b0),
    .amo_wb_vaddr('0), .amo_wb_old('0), .amo_wb_fire(unused_amo_wb_fire),
    .wb_go(d_wb_go), .wb_go_s(d_wb_go_s), .sc_go(d_sc_go),
    .wp_acc(d_wp_acc), .wp_oh(d_wp_oh),
    .wp_wk_dest(unused_wp_wk_dest), .wp_wk_en(unused_wp_wk_en),
    .wb_valid(d_wb_v), .wb_diag(d_wb_diag), .wb_result(d_wb_res),
    .wb_dest(d_wb_dst), .wb_rob(d_wb_rob), .wb_rob_flag(d_wb_rf),
    .wb_dest_en(d_wb_de), .wb_pf_load(d_wb_pfl), .wb_pf_store(d_wb_pfs),
    .wb_ma_load(d_wb_mal), .wb_ma_store(d_wb_mas), .wb_isw(d_wb_isw), .wb_ish(d_wb_ish),
    .sta_valid(d_sta_v), .sta_vaddr(d_sta_va), .sta_rob(d_sta_rob),
    .sta_rob_flag(d_sta_rf), .sta_pf(d_sta_pf), .sta_ma(d_sta_ma),
    .lr1_v(d_lr1_v), .lr1_addr(d_lr1_a), .lr1_rob_idx(d_lr1_r), .lr1_rob_flag(d_lr1_rf),
    .sc_clr(d_sc_clr),
    .lr2_v(d_lr2_v), .lr2_addr(d_lr2_a), .lr2_rob_idx(d_lr2_r), .lr2_rob_flag(d_lr2_rf)
  );
  ref_lp_wb u_ref_wb (
    .clk, .rst_n, .flush(wb_flush), .mispred(wb_mispred),
    .wbd_v(wb_wbd_v), .wbd_idx(wb_wbd_idx), .wbd_hasdata(wb_wbd_hd), .wbd_data(wb_wbd_data),
    .ldq_q(wb_ldq), .ldq_res(wb_ldq_res), .wbp_vec(wb_wbp_vec),
    .sq(wb_sq), .alive_w(wb_alive), .head_ge_q(wb_head_ge),
    .rsv_valid(wb_rsv_v), .rsv_addr(wb_rsv_addr),
    .fpu_due_now_bank(wb_fpu_due_now_bank),
    .wb_go(r_wb_go), .wb_go_s(r_wb_go_s), .sc_go(r_sc_go),
    .wp_acc(r_wp_acc), .wp_oh(r_wp_oh),
    .wb_valid(r_wb_v), .wb_diag(r_wb_diag), .wb_result(r_wb_res),
    .wb_dest(r_wb_dst), .wb_rob(r_wb_rob), .wb_rob_flag(r_wb_rf),
    .wb_dest_en(r_wb_de), .wb_pf_load(r_wb_pfl), .wb_pf_store(r_wb_pfs),
    .wb_ma_load(r_wb_mal), .wb_ma_store(r_wb_mas), .wb_isw(r_wb_isw),
    .sta_valid(r_sta_v), .sta_vaddr(r_sta_va), .sta_rob(r_sta_rob),
    .sta_rob_flag(r_sta_rf), .sta_pf(r_sta_pf), .sta_ma(r_sta_ma),
    .lr1_v(r_lr1_v), .lr1_addr(r_lr1_a), .lr1_rob_idx(r_lr1_r), .lr1_rob_flag(r_lr1_rf),
    .sc_clr(r_sc_clr),
    .lr2_v(r_lr2_v), .lr2_addr(r_lr2_a), .lr2_rob_idx(r_lr2_r), .lr2_rob_flag(r_lr2_rf)
  );

  // =========================================================================
  // 4. C3d: tlb_mmu + lp_ldq_ent + lp_stq_ent resp_pa_ovf directed verification
  // =========================================================================
  logic [LSU_AGU_COUNT-1:0] tm_req_v, tm_req_st, tm_resp_v, tm_resp_mmio, tm_resp_ovf;
  logic [XLEN_BITS-1:0]     tm_req_va [LSU_AGU_COUNT];
  logic [5:0]               tm_req_idx [LSU_AGU_COUNT], tm_resp_idx [LSU_AGU_COUNT];
  logic [XLEN_BITS-1:0]     tm_satp;
  logic [1:0]               tm_priv, tm_mpp, tm_resp_res [LSU_AGU_COUNT];
  logic                     tm_mxr, tm_sum, tm_mprv, tm_fence, tm_flush, tm_mispred;
  logic                     tm_ptw_v, tm_ptw_fault;
  logic [VPN_W-1:0]         tm_ptw_vpn, tm_walk_vpn, tm_ptw_req_vpn;
  logic [PPN_W-1:0]         tm_ptw_ppn, tm_ptw_req_root;
  logic [PERM_W-1:0]        tm_ptw_perm;
  logic [LVL_W-1:0]         tm_ptw_lvl;
  logic [PA_BITS-1:0]       tm_resp_pa [LSU_AGU_COUNT];
  logic [PA_ADJ_W-1:0]      tm_resp_p1 [LSU_AGU_COUNT], tm_resp_m1 [LSU_AGU_COUNT];
  logic                     tm_ptw_req_v, tm_ptw_cons, tm_ptw_fl, tm_walk_v;

  tlb_mmu u_dut_dtlb (
    .clk, .rst_n,
    .req_valid(tm_req_v), .req_vaddr(tm_req_va), .req_entry_idx(tm_req_idx),
    .req_is_store(tm_req_st), .req_is_pf('0),
    .csr_status_satp(tm_satp), .csr_status_privilege(tm_priv),
    .csr_status_mstatus_mxr(tm_mxr), .csr_status_mstatus_sum(tm_sum),
    .csr_status_mstatus_mprv(tm_mprv), .csr_status_mstatus_mpp(tm_mpp),
    .rob_bcast_fence(tm_fence), .rob_bcast_flush(tm_flush), .dec_bcast_mispred(tm_mispred),
    .ptw_walk_req_ready(1'b1), .ptw_walk_resp_valid(tm_ptw_v), .ptw_walk_resp_fault(tm_ptw_fault),
    .ptw_walk_resp_vpn(tm_ptw_vpn), .ptw_walk_resp_leaf_ppn(tm_ptw_ppn),
    .ptw_walk_resp_leaf_perm(tm_ptw_perm), .ptw_walk_resp_leaf_level(tm_ptw_lvl),
    .resp_valid(tm_resp_v), .resp_result(tm_resp_res), .resp_paddr(tm_resp_pa),
    .resp_paddr_p1(tm_resp_p1), .resp_paddr_m1(tm_resp_m1),
    .resp_mmio(tm_resp_mmio), .resp_pa_ovf(tm_resp_ovf), .resp_entry_idx(tm_resp_idx),
    .ptw_walk_req_valid(tm_ptw_req_v), .ptw_walk_req_vpn(tm_ptw_req_vpn),
    .ptw_walk_req_root_ppn(tm_ptw_req_root), .ptw_walk_resp_consumed(tm_ptw_cons),
    .ptw_walk_flush(tm_ptw_fl)
  );

  logic         ld_ag_we, st_al_v;
  lp_agu_ld_t   ld_ag_s;
  lp_ldmeta_t   ld_ag_m;
  lp_dis_st_t   st_al_d;
  lp_agu_st_t   st_sta [NST];
  lp_std_t      st_sdw [NSD];
  logic [NLD-1:0] ld_tl_tgt;
  logic [NST-1:0] st_tl_tgt;
  lp_tl_t       ld_tl [NLD], st_tl [NST];
  lp_ldq_t      ld_q_o;
  lp_stq_t      st_q_o;
  lp_sta_info_t st_vw;
  logic [XLEN_BITS-1:0] ld_res_v;
  logic         ld_fb_v, ld_fb_h, ld_mmw_ok, ld_pipe, ld_dcw, ld_wb3, ld_wbp, ld_kill, ld_fc, ld_rdy, ld_emp;
  logic         st_sd_acc, st_d_elig, st_trp_v;
  logic [NST-1:0] st_sa_acc;
  lp_l2dec_t    zero_l2d;
  lp_sta_info_t zero_si [NST];
  lp_std_t      zero_sd [NSD];

  always_comb begin
    zero_l2d = '0;
    for (int k = 0; k < NST; k++) zero_si[k] = '0;
    for (int k = 0; k < NSD; k++) zero_sd[k] = '0;
  end

  lp_ldq_ent u_dut_ldent (
    .clk, .rst_n, .flush(1'b0), .mispred(1'b0), .dec_rob_idx('0), .dec_rob_flag(1'b0),
    .mm_go(1'b0), .mm_data('0), .l2_v(1'b0), .l2_is_b(1'b0), .l2_ep('0), .l2_dec(zero_l2d),
    .rs_v(1'b0), .rs_ep('0), .rs_hit(1'b0), .rs_rep('0), .rs_raw('0), .rs_busy(1'b0),
    .wb_go(1'b0), .res_v(ld_res_v), .sp_we(1'b0), .sp_unk(1'b0), .sp_mdp_blk(1'b0), .sp_rawq_slot('0),
    .fb_new_v(ld_fb_v), .fb_new_hit(ld_fb_h), .ag_we(ld_ag_we), .ag_s(ld_ag_s), .ag_m(ld_ag_m),
    .tl_tgt(ld_tl_tgt), .tl(ld_tl),
    .rb_hi_valid(1'b0), .rb_hi_rob_idx('0), .rb_head_valid(1'b0), .rb_head_rob_idx('0),
    .stq_head_tag('0), .unc_busy(1'b0), .mmw_ok(ld_mmw_ok), .mi_pick(1'b0),
    .l1_tgt('0), .l1_launch_pre('0), .l1_tlb_ok('0),
    .pipe_st(ld_pipe), .dcw_st(ld_dcw), .wb3_st(ld_wb3), .wbp_st(ld_wbp), .kill_cur(ld_kill),
    .head_tag('0), .ev_sta('0), .ev_data('0), .ret_pfx('0), .ev_sc('0),
    .stq_va_v('0), .stq_data_v('0), .stq_sc_ok('0), .alive_post('0),
    .sta_info(zero_si), .sdw(zero_sd), .fill_v(1'b0), .fill_line('0),
    .wcb_valid_q('0), .wcb_drain_hit_mask('0), .full_ok(1'b0), .full_cand(ld_fc),
    .rdy9(ld_rdy), .rp_pick(1'b0), .q_o(ld_q_o), .empty_w(ld_emp), .wbp_cls_o(unused_wbp_cls)
  );

  lp_stq_ent #(.IDX(3)) u_dut_stent (
    .clk, .rst_n, .rb_flush(1'b0), .cm_go(1'b0), .mm_done(1'b0),
    .wb_go(1'b0), .sc_go(1'b0), .rsv_valid(1'b0), .rsv_addr('0),
    .sdw(st_sdw), .sta(st_sta),
    .amo_mask(1'b0), .amo_wr_v(1'b0), .amo_wr_data('0),
    .sd_acc(st_sd_acc), .sa_acc(st_sa_acc),
    .tl_tgt(st_tl_tgt), .tl_miss('0), .tl(st_tl),
    .al_v(st_al_v), .al_d(st_al_d), .win13(1'b0), .dr_mmio(1'b0), .d_elig(st_d_elig),
    .srp_take(1'b0), .q_o(st_q_o), .vw(st_vw), .trp_v(st_trp_v)
  );

  // Counters
  int cnt_rawq_vio = 0, cnt_ptr_both = 0, cnt_wk_ret = 0, cnt_wk_sta = 0, cnt_wb_sc = 0, cnt_wb_sc_hold = 0;
  logic [ROBW:0] next_rob_tag, slot_rob_tag [SQ];

  task automatic clear_all();
    rq_flush = 0; rq_mispred = 0; rq_dec_flag = 0; rq_dec_idx = '0; rq_rb_head = '0; rq_head_tag = '0;
    ms_alive = '0; ms_head_ge = '1; rq_pipe_st = '0; rq_empty_w = '1; rq_fb_v = '0; rq_fb_hit = '0;
    rq_cam_unk = '0;
    for (int j = 0; j < SQ; j++) ms_sq[j] = '0;
    for (int k = 0; k < NST; k++) ms_sta_chk[k] = '0;
    for (int i = 0; i < NDIS; i++) begin ms_dis_ld[i] = '0; ms_dis_st[i] = '0; end
    for (int p = 0; p < NLD; p++) begin rq_pl12[p] = '0; rq_cam_lo_tag[p] = '0; end
    for (int e = 0; e < LQ; e++) rq_ldq[e] = '0;

    pt_flush = 0; pt_mispred = 0; pt_dec_flag = 0; pt_dec_idx = '0; pt_cm_v = '0;
    pt_wbd_v = '0; pt_done_v = '0; pt_sq_flag = '0; pt_al_req = '0; pt_wcb_pop = '0;
    for (int i = 0; i < NCM; i++) begin pt_cm_type[i] = '0; pt_cm_amo[i] = '0; pt_cm_stq[i] = '0; end
    for (int s = 0; s < SQ; s++) begin pt_sq_rob[s] = '0; slot_rob_tag[s] = '0; end
    next_rob_tag = '0;

    wk_cause = '0; wk_f3 = '0; wk_blk = '0; wk_voff = '0; wk_pa = '0;
    wk_ev_sta = '0; wk_ev_data = '0; wk_ev_sc = '0; wk_va_v = '0; wk_data_v = '0; wk_sc_ok = '0; wk_l_tag = '0;
    for (int k = 0; k < NST; k++) wk_sta_info[k] = '0;
    for (int k = 0; k < NSD; k++) wk_sdw[k] = '0;

    wb_flush = 0; wb_mispred = 0; wb_rsv_v = 0; wb_rsv_addr = '0;
    wb_wbd_v = '0; wb_wbd_hd = '1; wb_wbp_vec = '0; wb_alive = '0; wb_head_ge = '1;
    wb_fpu_due_now_bank = '0;
    for (int p = 0; p < NLD; p++) begin wb_wbd_idx[p] = '0; wb_wbd_data[p] = '0; end
    for (int e = 0; e < LQ; e++) begin wb_ldq[e] = '0; wb_ldq_res[e] = '0; end
    for (int j = 0; j < SQ; j++) wb_sq[j] = '0;

    tm_req_v = '0; tm_req_st = '0; tm_satp = '0; tm_priv = 2'd3; tm_mpp = 2'd0;
    tm_mxr = 0; tm_sum = 0; tm_mprv = 0; tm_fence = 0; tm_flush = 0; tm_mispred = 0;
    tm_ptw_v = 0; tm_ptw_fault = 0; tm_ptw_vpn = '0; tm_ptw_ppn = '0; tm_ptw_perm = '0; tm_ptw_lvl = '0;
    for (int i = 0; i < LSU_AGU_COUNT; i++) begin tm_req_va[i] = '0; tm_req_idx[i] = '0; end
    ld_ag_we = 0; ld_ag_s = '0; ld_ag_m = '0; ld_tl_tgt = '0;
    st_al_v = 0; st_al_d = '0; st_tl_tgt = '0;
    for (int k = 0; k < NLD; k++) ld_tl[k] = '0;
    for (int k = 0; k < NST; k++) begin st_sta[k] = '0; st_tl[k] = '0; end
    for (int k = 0; k < NSD; k++) st_sdw[k] = '0;
  endtask

  task automatic test_c3d_case(
    input string tag, input logic [XLEN_BITS-1:0] satp_v, input logic [1:0] priv_v,
    input logic [XLEN_BITS-1:0] va, input logic [PA_BITS-1:0] exp_pa, input logic exp_ovf
  );
    // Allocate STQ slot 3
    @(negedge clk);
    st_al_v = 1'b1; st_al_d.rob_idx = 8'd7; st_al_d.func3 = 3'd2;
    @(posedge clk);
    @(negedge clk);
    st_al_v = 1'b0;

    // Issue load (lane 0) & store (lane 4 -> STA slot 0) to tlb_mmu
    tm_satp = satp_v; tm_priv = priv_v;
    tm_req_v = 5'b10001; tm_req_st = 5'b10000;
    tm_req_va[0] = va; tm_req_va[4] = va;
    tm_req_idx[0] = 6'd0; tm_req_idx[4] = 6'd3;
    #1;
    if (!tm_resp_v[0] || tm_resp_res[0] != RES_HIT || tm_resp_pa[0] !== exp_pa || tm_resp_ovf[0] !== exp_ovf) begin
      $display("FAIL C3d [%s] dtlb lane0: v=%b res=%0d pa=%h(exp %h) ovf=%b(exp %b)",
               tag, tm_resp_v[0], tm_resp_res[0], tm_resp_pa[0], exp_pa, tm_resp_ovf[0], exp_ovf);
      $fatal(1);
    end

    // Drive lp_ldq_ent & lp_stq_ent with tlb_mmu output
    ld_ag_we = 1'b1; ld_ag_s.rob_idx = 8'd6; ld_ag_s.vaddr = va; ld_ag_s.func3 = 3'd2;
    ld_tl_tgt = 4'b0001;
    ld_tl[0].hit    = 1'b1;
    ld_tl[0].paddr  = tm_resp_pa[0];
    ld_tl[0].mmio   = tm_resp_mmio[0];
    ld_tl[0].pa_ovf = tm_resp_ovf[0];

    st_sta[0].v = 1'b1; st_sta[0].stq = 6'd3; st_sta[0].rob_idx = 8'd7;
    st_sta[0].vaddr = va; st_sta[0].func3 = 3'd2;
    st_tl_tgt = 3'b001;
    st_tl[0].hit    = 1'b1;
    st_tl[0].paddr  = tm_resp_pa[4];
    st_tl[0].mmio   = tm_resp_mmio[4];
    st_tl[0].pa_ovf = tm_resp_ovf[4];
    @(posedge clk);
    @(negedge clk);
    ld_ag_we = 1'b0; ld_tl_tgt = '0; ld_tl[0] = '0;
    st_sta[0] = '0; st_tl_tgt = '0; st_tl[0] = '0;
    tm_req_v = '0;
    if (ld_q_o.paddr !== exp_pa || st_q_o.paddr !== exp_pa) begin
      $display("FAIL C3d [%s] ent_paddr mismatch: ld=%h st=%h exp=%h", tag, ld_q_o.paddr, st_q_o.paddr, exp_pa);
      $fatal(1);
    end
  endtask

  initial begin
    rng = 64'h8C00_CAFE_BABE_1234;
    clear_all();
    rst_n = 1'b0;
    repeat (4) @(posedge clk);
    @(negedge clk);
    rst_n = 1'b1;

    // -----------------------------------------------------------------------
    // Directed C3d tests (BARE normal, BARE va_hi_nz, BARE direct 0x7fff_ffff, Sv39 -> 0x7fff_ffff)
    // -----------------------------------------------------------------------
    test_c3d_case("bare_normal_pa36", 64'd0, 2'd3, 64'h0000_000F_8000_1234, 36'hF_8000_1234, 1'b0);
    test_c3d_case("bare_va_hi_nz",    64'd0, 2'd3, 64'hFFFF_FFFE_8000_0120, 36'h0_7FFF_FFFF, 1'b1);
    test_c3d_case("bare_exact_7fff",  64'd0, 2'd3, 64'h0000_0000_7FFF_FFFF, 36'h0_7FFF_FFFF, 1'b0);

    // Install Sv39 4K leaf mapping VA 0x0000_0000_0010_0xxx -> PPN 24'h07FFFF (so off=0xfff hits PA 36'h0_7FFF_FFFF!)
    @(negedge clk);
    tm_satp = {4'd8, 16'd1, 44'h80000}; tm_priv = 2'd1;
    tm_req_v = 5'b00001; tm_req_st = 5'b00000; tm_req_va[0] = 64'h0000_0000_0010_0FFF;
    @(posedge clk); // allocates walk slot
    @(negedge clk);
    tm_req_v = '0;
    @(posedge clk); // issues walk (req_sent=1)
    @(negedge clk);
    tm_ptw_v = 1'b1; tm_ptw_fault = 1'b0; tm_ptw_vpn = 27'h0000100;
    tm_ptw_ppn = 24'h07FFFF; tm_ptw_perm = 8'hCF; tm_ptw_lvl = 2'd0;
    @(posedge clk); // drains & refills TLB!
    @(negedge clk);
    tm_ptw_v = 1'b0;
    test_c3d_case("sv39_exact_7fff", {4'd8, 16'd1, 44'h80000}, 2'd1, 64'h0000_0000_0010_0FFF, 36'h0_7FFF_FFFF, 1'b0);
    $display("PASS [C3d]: tlb_mmu resp_pa_ovf + lp_ldq_ent + lp_stq_ent (4/4 directed incl. PA36 & Sv39 0x7fff_ffff)");

    // -----------------------------------------------------------------------
    // Main NVEC-cycle randomized side-by-side equivalence loop
    // -----------------------------------------------------------------------
    for (int cyc = 0; cyc < NVEC; cyc++) begin
      logic [63:0] r0, r1, r2, r3;
      int cnt_now, ccnt_now, free_now, uncmt_now, want_al, max_cm, cm_cnt, placed;
      logic [SQW-1:0] cptr, tptr;
      logic force_miss;
      logic [ROBW:0] min_cut_tag;

      @(negedge clk);
      r0 = next_rng(); r1 = next_rng(); r2 = next_rng(); r3 = next_rng();

      // --- 1. Drive lp_ms + lp_rawq (heavy violations, age ties, mispred/flush, wrap-around) ---
      rq_flush    = (r0[5:0] == 6'd0);
      rq_mispred  = (r0[8:6] == 3'd0);
      rq_dec_idx  = r0[15:8];
      rq_dec_flag = r0[16];
      rq_rb_head  = r0[24:17];
      rq_head_tag = r0[31:25];
      ms_alive    = next_rng() | next_rng(); // ~75% alive so STA checks fire heavily
      for (int j = 0; j < SQ; j++) ms_head_ge[j] = (SQW'(j) >= rq_head_tag[SQW-1:0]);
      rq_pipe_st  = r1[LQ-1:0];
      rq_empty_w  = ~r1[LQ-1:0];
      rq_cam_unk  = r1[27:24] | r1[31:28];
      for (int e = 0; e < LQ; e++) begin
        rq_ldq[e].epoch = r1[31:28];
        rq_ldq[e].mdp   = r1[32 +: MDPW];
      end
      for (int j = 0; j < SQ; j++) begin
        logic [63:0] rs;
        rs = next_rng();
        ms_sq[j].pa_v     = (rs[1:0] == 2'd0);
        ms_sq[j].pf       = (rs[4:2] == 3'd0);
        ms_sq[j].ma       = (rs[7:5] == 3'd0);
        ms_sq[j].suppress = (rs[10:8] == 3'd0);
        ms_sq[j].rob_idx  = rs[17:10];
        ms_sq[j].rob_flag = rs[18];
      end
      for (int k = 0; k < NST; k++) begin
        logic [63:0] rk;
        logic [SQW-1:0] ix;
        logic [PA_BITS-1:0] pa_k;
        logic [2:0] f3_k;
        logic [3:0] lo_k;
        rk = next_rng();
        // Bias ix into [head+8, head+39] so sc_rank routinely overlaps [lo_diff, d_raw)
        ix = rq_head_tag[SQW-1:0] + SQW'(6'd8 + {1'b0, rk[4:0]});
        f3_k = {1'b0, rk[26:25]};
        lo_k = rk[9:6];
        case (f3_k[1:0])
          2'd1: lo_k[0]   = 1'b0;
          2'd2: lo_k[1:0] = 2'b00;
          2'd3: lo_k[2:0] = 3'b000;
          default: ;
        endcase
        // Compact 16-byte naturally aligned PA window so multiple RAWQ entries in the same 4-entry group violate together!
        pa_k = {32'h8_0000_010, lo_k};
        ms_sta_chk[k].v        = (rk[14:12] != 3'd0);
        ms_sta_chk[k].stq      = ix;
        ms_sta_chk[k].stq_oh   = SQ'(64'd1) << ix;
        ms_sta_chk[k].rob_idx  = (rk[16:15] != 2'd0) ? ms_sq[ix].rob_idx  : rk[23:16];
        ms_sta_chk[k].rob_flag = (rk[16:15] != 2'd0) ? ms_sq[ix].rob_flag : rk[24];
        ms_sta_chk[k].pa_h     = s3b_rawq_hash18(pa_k);
        ms_sta_chk[k].bmask    = byte_mask8(pa_k[2:0], f3_k);
        ms_sta_chk[k].mdp      = rk[27 +: MDPW];
      end
      for (int p = 0; p < NLD; p++) begin
        logic [63:0] rp;
        logic [SQW:0] snap_t, lo_t;
        logic [2:0] f3_p;
        logic [3:0] lo_p;
        rp = next_rng();
        f3_p = rp[38:36];
        lo_p = rp[31:28];
        case (f3_p[1:0])
          2'd1: lo_p[0]   = 1'b0;
          2'd2: lo_p[1:0] = 2'b00;
          2'd3: lo_p[2:0] = 3'b000;
          default: ;
        endcase
        rq_pl12[p].v         = (rp[1:0] != 2'd0);
        rq_pl12[p].ldq       = LQW'(int'(rp[5:1]) % LQ);
        rq_pl12[p].epoch     = (rp[7:6] != 2'd0) ? rq_ldq[rq_pl12[p].ldq].epoch : rp[10:7];
        rq_pl12[p].tlb       = (rp[12:11] != 2'd0) ? PL12_TLB_HIT : PL12_TLB_MISS;
        rq_pl12[p].mmio      = (rp[15:13] == 3'd0);
        rq_pl12[p].lrsc      = (rp[17:16] == 2'd0);
        // Deliberately reuse small rob_idx subset periodically to stress age ties in grp_beaten_by!
        rq_pl12[p].rob_idx   = rp[18] ? {5'd0, rp[21:19]} : rp[26:19];
        rq_pl12[p].rob_flag  = rp[27];
        rq_pl12[p].paddr     = {32'h8_0000_010, lo_p};
        rq_pl12[p].func3     = f3_p;
        snap_t               = rq_head_tag + (SQW + 1)'(7'd36 + {2'b00, rp[43:39]});
        lo_t                 = rq_head_tag + (SQW + 1)'({4'd0, rp[34:32]});
        rq_pl12[p].snap_idx  = snap_t[SQW-1:0];
        rq_pl12[p].snap_flag = snap_t[SQW];
        rq_pl12[p].mdp       = rp[46 +: MDPW];
        rq_pl12[p].rawq_v    = rp[56];
        rq_pl12[p].rawq_idx  = rp[62:57];
        rq_cam_lo_tag[p]     = rp[63] ? lo_t : (snap_t - (SQW + 1)'(rp[3:0]));
      end
      // Prevent two ports from owning the exact same RawQueue slot (legal LSU invariant)
      for (int p = 0; p < NLD; p++) begin
        for (int q = 0; q < p; q++) begin
          if (rq_pl12[p].rawq_v && rq_pl12[q].rawq_v && (rq_pl12[p].rawq_idx == rq_pl12[q].rawq_idx))
            rq_pl12[p].rawq_v = 1'b0;
        end
      end

      // --- 2. Drive lp_ptr + lp_wk (legal STQ lifecycle + (ev_sta & ev_ret)==0) ---
      cnt_now   = int'(r_count);
      ccnt_now  = int'(r_ccount);
      free_now  = int'(r_stq_free);
      uncmt_now = cnt_now - ccnt_now;
      cptr      = r_head_w + r_ccount[SQW-1:0];
      tptr      = r_tail_tag[SQW-1:0];

      for (int s = 0; s < SQ; s++) begin
        pt_wbd_v[s]  = r_alive[s] && ((next_rng() & 64'h3) != 0);
        pt_done_v[s] = r_win13[s] && (cyc[6:0] >= 7'd16) && ((next_rng() & 64'h3) != 0);
      end
      pt_wcb_pop = r2[3:0];
      pt_cm_v    = '0;
      force_miss = (r2[7:4] == 4'hF);
      max_cm     = (uncmt_now < NCM) ? uncmt_now : NCM;
      cm_cnt     = (max_cm > 0) ? (int'(r2[11:8]) % (max_cm + 1)) : 0;
      if (force_miss) cm_cnt = 1 + (int'(r2[10:8]) % 4);
      placed = 0;
      for (int i = 0; i < NCM; i++) begin
        pt_cm_type[i] = 5'd1; pt_cm_amo[i] = 5'd0; pt_cm_stq[i] = r3[i*6 +: 6];
        if ((r3[56+i] || (NCM - i <= cm_cnt - placed)) && placed < cm_cnt) begin
          pt_cm_v[i]    = 1'b1;
          pt_cm_type[i] = r2[12+i] ? 5'd18 : 5'd6;
          pt_cm_amo[i]  = r2[12+i] ? 5'd3  : 5'd0;
          pt_cm_stq[i]  = (force_miss && placed == 0) ? (cptr + SQW'(1 + (int'(r2[23:20]) % (SQ - 1))))
                                                      : (cptr + SQW'(placed));
          placed++;
        end
      end
      want_al = int'(r2[27:24]) % (NDIS_ST + 1);
      if (want_al > free_now) want_al = free_now;
      pt_al_req = '0;
      for (int i = 0; i < NDIS_ST; i++) if (i < want_al) pt_al_req[i] = 1'b1;

      pt_flush   = (r2[31:28] == 4'h1) || (r2[35:28] == 8'hFF);
      pt_mispred = (r2[35:32] == 4'h2) || (r2[35:28] == 8'hFF);
      if (pt_flush && pt_mispred) cnt_ptr_both++;
      min_cut_tag = next_rob_tag;
      if (uncmt_now > 0) begin
        automatic int start_off = force_miss ? 0 : placed;
        if (start_off < uncmt_now) begin
          automatic int pick_off = start_off + (int'(r2[43:36]) % (uncmt_now - start_off + 1));
          if (pick_off < uncmt_now) min_cut_tag = slot_rob_tag[cptr + SQW'(pick_off)];
        end
      end
      pt_dec_idx  = min_cut_tag[ROBW-1:0];
      pt_dec_flag = min_cut_tag[ROBW];
      for (int s = 0; s < SQ; s++) begin
        pt_sq_rob[s]  = slot_rob_tag[s][ROBW-1:0];
        pt_sq_flag[s] = slot_rob_tag[s][ROBW];
      end

      // Drive lp_wk inputs (bias blk into head+0..3 half the time, enforce proved (ev_sta & ev_ret)==0)
      begin
        logic [63:0] rw;
        logic [PA_BITS-1:0] lpa;
        rw       = next_rng();
        wk_cause = (rw[1:0] == 2'd0) ? 3'(RC_ADDR) : ((rw[1:0] == 2'd1) ? 3'(RC_HOLD) : 3'(RC_DATA));
        wk_blk   = rw[2] ? (r_head_w + SQW'(rw[4:3])) : rw[10:5];
        lpa      = {28'h8_0000_02, rw[18:11]};
        wk_pa    = lpa;
        wk_voff  = lpa[11:0];
        wk_f3    = rw[21:19];
        wk_l_tag = {r_head_fl, r_head_w} + (SQW + 1)'(rw[27:22]);
        wk_ev_data = next_rng();
        wk_ev_sc   = next_rng();
        wk_va_v    = next_rng();
        wk_data_v  = next_rng();
        wk_sc_ok   = next_rng();
        for (int k = 0; k < NST; k++) begin
          logic [63:0] rs;
          logic [PA_BITS-1:0] spa;
          rs = next_rng();
          spa = {28'h8_0000_02, rs[7:0]};
          wk_sta_info[k].v        = rs[8];
          wk_sta_info[k].stq      = rs[9] ? wk_blk : rs[15:10];
          wk_sta_info[k].va_v     = rs[16];
          wk_sta_info[k].voff     = spa[11:0];
          wk_sta_info[k].func3    = {1'b0, rs[18:17]};
          wk_sta_info[k].pa_v     = rs[19];
          wk_sta_info[k].paddr    = spa;
          wk_sta_info[k].paddr_p1 = spa[PA_BITS-1:3] + PA_ADJ_W'(1);
          wk_sta_info[k].paddr_m1 = spa[PA_BITS-1:3] - PA_ADJ_W'(1);
          wk_sta_info[k].data_v   = rs[20];
          wk_sta_info[k].hold_sc  = rs[21];
          wk_sta_info[k].suppress = (rs[24:22] == 3'd0);
          wk_sta_info[k].data     = next_rng();
        end
        for (int k = 0; k < NSD; k++) begin
          wk_sdw[k].v    = rw[28 + k];
          wk_sdw[k].stq  = rw[30 + k] ? wk_blk : rw[37:32];
          wk_sdw[k].data = next_rng();
        end
      end
      #1; // let r_ev_ret settle so wk_ev_sta respects proved (ev_sta & ev_ret)==0!
      wk_ev_sta = next_rng() & ~r_ev_ret;
      if (r_ev_ret[wk_blk]) cnt_wk_ret++;
      if (wk_ev_sta[wk_blk] && wk_cause == 3'(RC_ADDR)) cnt_wk_sta++;

      // --- 3. Drive lp_wb with legal SC immutability lifecycle ---
      // Any slot j that is alive && wbp && lrsc stays immutable until wb_go_s[j] or flush/mispred!
      wb_flush    = (r3[4:0] == 5'd0);
      wb_mispred  = (r3[7:5] == 3'd0);
      wb_rsv_v    = r3[8];
      wb_rsv_addr = {28'h8_0000_03, r3[16:9]};
      wb_wbd_v    = r3[20:17]; // frequently all 1s so SC holds across cycles!
      wb_wbp_vec  = r3[21] ? next_rng()[LQ-1:0] : '0;
      for (int p = 0; p < NLD; p++) begin
        wb_wbd_idx[p]  = LQW'(int'(r3[22 + p*5 +: 5]) % LQ);
        wb_wbd_hd[p]   = !wb_ldq[wb_wbd_idx[p]].pf && !wb_ldq[wb_wbd_idx[p]].ma;
        wb_wbd_data[p] = wb_wbd_hd[p] ? next_rng() : wb_ldq[wb_wbd_idx[p]].vaddr;
      end
      for (int e = 0; e < LQ; e++) begin
        logic [63:0] rl;
        rl = next_rng();
        wb_ldq[e].vaddr     = rl;
        wb_ldq[e].paddr     = {28'h8_0000_03, rl[7:0]};
        wb_ldq[e].dest_preg = rl[8 +: PRFW];
        wb_ldq[e].rob_idx   = rl[24:17];
        wb_ldq[e].rob_flag  = rl[25];
        wb_ldq[e].func3     = rl[28:26];
        wb_ldq[e].pf        = (rl[31:29] == 3'd0);
        wb_ldq[e].ma        = !wb_ldq[e].pf && (rl[34:32] == 3'd0);
        wb_ldq[e].lrsc      = (rl[37:35] == 3'd0);
        wb_ldq[e].res_raw   = !wb_ldq[e].pf && !wb_ldq[e].ma && rl[38];
        wb_ldq[e].rwait     = rl[41:39];
        wb_ldq_res[e]       = next_rng();
      end
      for (int p = 0; p < NLD; p++) begin
        wb_wbd_hd[p]   = !wb_ldq[wb_wbd_idx[p]].pf && !wb_ldq[wb_wbd_idx[p]].ma;
        wb_wbd_data[p] = wb_wbd_hd[p] ? next_rng() : wb_ldq[wb_wbd_idx[p]].vaddr;
      end
      // Enforce EXP-121 lp_core FP write-bank invariant: fpu_due_now_bank[b] + l3_fp_cnt[b] <= FPRF_WR_BANK_PORTS
      begin
        automatic int fp_used [FPRF_WR_BANK_NUM];
        for (int b = 0; b < FPRF_WR_BANK_NUM; b++) begin
          automatic logic [1:0] raw_due = r3[48 + b*2 +: 2];
          wb_fpu_due_now_bank[b] = (raw_due == 2'd3) ? 2'd2 : raw_due;
          fp_used[b] = int'(wb_fpu_due_now_bank[b]);
        end
        for (int p = 0; p < NLD; p++) begin
          if (wb_wbd_v[p]) begin
            automatic lp_ldq_t e_cur = wb_ldq[wb_wbd_idx[p]];
            if (!e_cur.pf && !e_cur.ma && (e_cur.dest_preg >= PRFW'(FP_TAG_BASE))) begin
              automatic int bk = int'(e_cur.dest_preg[1:0]);
              if (fp_used[bk] >= FPRF_WR_BANK_PORTS)
                wb_wbd_v[p] = 1'b0;
              else
                fp_used[bk]++;
            end
          end
        end
      end
      // Populate new STQ entries only on slots not currently holding a pending SC (wbp && lrsc)
      for (int j = 0; j < SQ; j++) begin
        if (!(wb_alive[j] && wb_sq[j].wbp && wb_sq[j].lrsc)) begin
          logic [63:0] rq;
          rq = next_rng();
          wb_alive[j]       = rq[0];
          wb_sq[j].wbp      = (rq[3:1] == 3'd0);
          wb_sq[j].lrsc     = (rq[6:4] == 3'd0);
          wb_sq[j].pf       = (rq[9:7] == 3'd0);
          wb_sq[j].ma       = !wb_sq[j].pf && (rq[12:10] == 3'd0);
          wb_sq[j].vaddr    = rq;
          wb_sq[j].paddr    = {28'h8_0000_03, rq[20:13]};
          // RISC-V SC always writes an INT GPR (< FP_TAG_BASE)
          wb_sq[j].dest_preg = (rq[22:21] == 2'd0) ? PRFW'(0) : {1'b0, rq[23 +: PRFW-1]};
          wb_sq[j].rob_idx  = rq[39:32];
          wb_sq[j].rob_flag = rq[40];
        end
      end
      begin
        automatic int h = int'(r3[47:42]);
        for (int j = 0; j < SQ; j++) wb_head_ge[j] = (j >= h);
      end

      #1;
      // --- CHECK 1: lp_ms + lp_rawq ---
      if (d_vio_new != '0) cnt_rawq_vio++;
      if (d_unk_any !== r_unk_any || d_older_unk !== r_older_unk || d_sc_v !== r_sc_v ||
          d_mdp_keep !== r_mdp_keep || d_can_spec !== r_can_spec ||
          d_rawq_v !== r_rawq_v || d_vio_new !== r_vio_new) begin
        $display("FAIL cyc=%0d lp_ms/lp_rawq mismatch: sc_v=%b/%b vio_new=%h/%h rawq_v=%h/%h",
                 cyc, d_sc_v, r_sc_v, d_vio_new, r_vio_new, d_rawq_v, r_rawq_v);
        $fatal(1);
      end
      for (int p = 0; p < NLD; p++) begin
        if (d_slot[p] !== r_slot[p]) begin $display("FAIL cyc=%0d rawq slot[%0d]", cyc, p); $fatal(1); end
      end
      for (int k = 0; k < NST; k++) begin
        if (d_sc_rank[k] !== r_sc_rank[k] || d_vio_req[k] !== r_vio_req[k]) begin
          $display("FAIL cyc=%0d rawq vio_req[%0d] dut=%h ref=%h", cyc, k, d_vio_req[k], r_vio_req[k]);
          $fatal(1);
        end
      end

      // --- CHECK 2: lp_ptr + lp_wk ---
      if (d_cm_go !== r_cm_go || d_al_v !== r_al_v || d_al_slot !== r_al_slot ||
          d_ev_ret !== r_ev_ret || d_head_w !== r_head_w || d_head_ge !== r_head_ge ||
          d_head_oh !== r_head_oh || d_head_fl !== r_head_fl || d_tail_tag !== r_tail_tag ||
          d_stq_free !== r_stq_free || d_count !== r_count || d_ccount !== r_ccount ||
          d_alive !== r_alive || d_win13 !== r_win13 || d_alive_p !== r_alive_p ||
          d_alive_fd !== r_alive_fd || d_alive_fl !== r_alive_fl) begin
        $display("FAIL cyc=%0d lp_ptr mismatch: free=%0d/%0d tail=%0d/%0d ev_ret=%h/%h",
                 cyc, d_stq_free, r_stq_free, d_tail_tag, r_tail_tag, d_ev_ret, r_ev_ret);
        $fatal(1);
      end
      if (d_wk_o.rdy !== r_wk_o.rdy || d_wk_o.wbp !== r_wk_o.wbp ||
          d_wk_o.rc_set !== r_wk_o.rc_set || d_wk_o.rc !== r_wk_o.rc ||
          d_wk_o.wt_set !== r_wk_o.wt_set || d_wk_o.wt !== r_wk_o.wt ||
          d_wk_o.res_set !== r_wk_o.res_set || d_wk_o.res !== r_wk_o.res ||
          d_wk_o.sta_rdy !== (wk_ev_sta[wk_blk] && (wk_cause == 3'(RC_ADDR)) && r_wk_o.rdy)) begin
        $display("FAIL cyc=%0d lp_wk mismatch: cause=%0d blk=%0d head=%0d ret_pfx=%b dut=%h ref=%h",
                 cyc, wk_cause, wk_blk, d_head_w, d_ret_pfx, d_wk_o, r_wk_o);
        $fatal(1);
      end

      // --- CHECK 3: lp_wb ---
      if (|d_sc_go) cnt_wb_sc++;
      if (u_dut_wb.sc_req_v_q && !u_dut_wb.sc_fire) cnt_wb_sc_hold++;
      if (d_wb_go !== r_wb_go || d_wb_go_s !== r_wb_go_s || d_sc_go !== r_sc_go ||
          d_wp_acc !== r_wp_acc || d_wb_v !== r_wb_v || d_wb_rf !== r_wb_rf ||
          d_wb_de !== r_wb_de || d_wb_pfl !== r_wb_pfl || d_wb_pfs !== r_wb_pfs ||
          d_wb_mal !== r_wb_mal || d_wb_mas !== r_wb_mas || d_wb_isw !== r_wb_isw ||
          d_sta_v !== r_sta_v || d_sta_rf !== r_sta_rf || d_sta_pf !== r_sta_pf || d_sta_ma !== r_sta_ma ||
          d_lr1_v !== r_lr1_v || d_lr1_a !== r_lr1_a || d_lr1_r !== r_lr1_r || d_lr1_rf !== r_lr1_rf ||
          d_sc_clr !== r_sc_clr ||
          d_lr2_v !== r_lr2_v || d_lr2_a !== r_lr2_a || d_lr2_r !== r_lr2_r || d_lr2_rf !== r_lr2_rf) begin
        $display("FAIL cyc=%0d lp_wb ctrl mismatch: wb_v=%b/%b wb_de=%b/%b sc_go=%h/%h sc_clr=%b/%b",
                 cyc, d_wb_v, r_wb_v, d_wb_de, r_wb_de, d_sc_go, r_sc_go, d_sc_clr, r_sc_clr);
        $fatal(1);
      end
      for (int p = 0; p < NLD; p++) begin
        if (d_wb_v[p] && (d_wb_diag[p] !== r_wb_diag[p] || d_wb_res[p] !== r_wb_res[p] ||
                          d_wb_dst[p] !== r_wb_dst[p] || d_wb_rob[p] !== r_wb_rob[p])) begin
          $display("FAIL cyc=%0d lp_wb port[%0d] payload mismatch: res=%h/%h dst=%0d/%0d",
                   cyc, p, d_wb_res[p], r_wb_res[p], d_wb_dst[p], r_wb_dst[p]);
          $fatal(1);
        end
      end

      // Update lp_ptr shadow ROB tags & clear completed/flushed SCs in wb_sq
      if (!pt_flush && !pt_mispred) begin
        for (int i = 0; i < NDIS_ST; i++) begin
          if (pt_al_req[i]) begin
            slot_rob_tag[tptr + SQW'(i)] = next_rob_tag;
            next_rob_tag                 = next_rob_tag + (ROBW + 1)'(1);
          end
        end
      end

      begin
        automatic logic [SQ-1:0] prev_wb_go_s = d_wb_go_s;
        automatic logic          prev_fl_mp   = wb_flush || wb_mispred;
        @(posedge clk);
        #1; // Wait until all always_ff NBAs and SVAs complete before updating shadow STQ state
        for (int j = 0; j < SQ; j++) begin
          if (prev_wb_go_s[j]) wb_sq[j].wbp = 1'b0;
          if (prev_fl_mp)      wb_alive[j]  = 1'b0;
        end
      end
    end

    $display("PASS w8c_lsu_eq: %0d cycles 0 mismatches (rawq_vio=%0d ptr_both=%0d wk_ret=%0d wk_sta=%0d wb_sc=%0d sc_hold=%0d)",
             NVEC, cnt_rawq_vio, cnt_ptr_both, cnt_wk_ret, cnt_wk_sta, cnt_wb_sc, cnt_wb_sc_hold);
    $finish;
  end

endmodule
`default_nettype wire
