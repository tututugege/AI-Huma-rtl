// Wave 5C directed + random equivalence testbench covering:
//   1. lp_ldq_ent (W5-1 decoupled rs_raw_we + F6 canonical Sv39/shared off_q + non-canonical PF VA preserved)
//   2. lp_wb      (W5-2 dead extract_data removed + l3_res fast path + flat OR-of-ANDs mux + $onehot0)
//   3. lp_stq_ent (W5-11 tl_pa_hi_mux + F6/F15 non-canonical PF VA preserved across same/next-cycle STD)
`default_nettype none

module eq_top
  import ttg_cfg_pkg::*;
  import lp_pkg::*;
  import memcpu_pkg::REPLAY_HIT, memcpu_pkg::REPLAY_CONFLICT, memcpu_pkg::REPLAY_MSHR_HIT;
#(
  parameter int NVEC = 30000
) ();
  logic clk, rst_n;
  initial begin
    clk = 1'b0;
    forever #5 clk = ~clk;
  end

  // ---------------- 1. lp_ldq_ent DUT ----------------
  logic                 ld_flush, ld_mispred, ld_dec_flag, ld_mm_go;
  logic [ROBW-1:0]      ld_dec_idx, ld_hi_idx, ld_hd_idx;
  logic [XLEN_BITS-1:0] ld_mm_data, ld_rs_raw, ld_res_v;
  logic                 ld_l2_v, ld_l2_is_b, ld_rs_v, ld_rs_hit, ld_rs_busy, ld_wb_go;
  logic [EPW-1:0]       ld_l2_ep, ld_rs_ep;
  lp_l2dec_t            ld_l2_dec;
  logic [1:0]           ld_rs_rep;
  logic                 ld_sp_we, ld_sp_unk, ld_sp_mdp_blk, ld_fb_v, ld_fb_hit;
  logic [RAWQW-1:0]     ld_sp_slot;
  logic                 ld_ag_we, ld_hi_v, ld_hd_v, ld_unc_busy, ld_mmw_ok, ld_mi_pick;
  lp_agu_ld_t           ld_ag_s;
  lp_ldmeta_t           ld_ag_m;
  logic [NLD-1:0]       ld_tl_tgt, ld_l1_tgt, ld_l1_pre, ld_l1_ok;
  lp_tl_t               ld_tl [NLD];
  logic [SQW:0]         ld_stq_hd, ld_hd_tag;
  logic                 ld_pipe_st, ld_dcw_st, ld_wb3_st, ld_wbp_st, ld_kill_cur;
  logic [SQ-1:0]        ld_ev_sta, ld_ev_data, ld_ev_ret, ld_ev_sc, ld_va_v, ld_dv, ld_sc_ok, ld_alive;
  lp_sta_info_t         ld_si [NST];
  lp_std_t              ld_sdw [NSD];
  logic                 ld_fill_v, ld_full_ok, ld_full_cand, ld_rdy9, ld_rp_pick, ld_empty;
  logic [LINEW-1:0]     ld_fill_line;
  logic [NWCB-1:0]      ld_wcb_v, ld_wcb_hit;
  lp_ldq_t              ld_q_o;

  lp_ldq_ent u_ld (
    .clk, .rst_n, .flush(ld_flush), .mispred(ld_mispred),
    .dec_rob_idx(ld_dec_idx), .dec_rob_flag(ld_dec_flag),
    .mm_go(ld_mm_go), .mm_data(ld_mm_data),
    .l2_v(ld_l2_v), .l2_is_b(ld_l2_is_b), .l2_ep(ld_l2_ep), .l2_dec(ld_l2_dec),
    .rs_v(ld_rs_v), .rs_ep(ld_rs_ep), .rs_hit(ld_rs_hit), .rs_rep(ld_rs_rep),
    .rs_raw(ld_rs_raw), .rs_busy(ld_rs_busy),
    .wb_go(ld_wb_go), .res_v(ld_res_v),
    .sp_we(ld_sp_we), .sp_unk(ld_sp_unk), .sp_mdp_blk(ld_sp_mdp_blk), .sp_rawq_slot(ld_sp_slot),
    .fb_new_v(ld_fb_v), .fb_new_hit(ld_fb_hit),
    .ag_we(ld_ag_we), .ag_s(ld_ag_s), .ag_m(ld_ag_m),
    .tl_tgt(ld_tl_tgt), .tl(ld_tl),
    .rb_hi_valid(ld_hi_v), .rb_hi_rob_idx(ld_hi_idx),
    .rb_head_valid(ld_hd_v), .rb_head_rob_idx(ld_hd_idx),
    .stq_head_tag(ld_stq_hd), .unc_busy(ld_unc_busy),
    .mmw_ok(ld_mmw_ok), .mi_pick(ld_mi_pick),
    .l1_tgt(ld_l1_tgt), .l1_launch_pre(ld_l1_pre), .l1_tlb_ok(ld_l1_ok),
    .pipe_st(ld_pipe_st), .dcw_st(ld_dcw_st), .wb3_st(ld_wb3_st), .wbp_st(ld_wbp_st),
    .kill_cur(ld_kill_cur),
    .head_tag(ld_hd_tag), .ev_sta(ld_ev_sta), .ev_data(ld_ev_data), .ev_ret(ld_ev_ret), .ev_sc(ld_ev_sc),
    .stq_va_v(ld_va_v), .stq_data_v(ld_dv), .stq_sc_ok(ld_sc_ok), .alive_post(ld_alive),
    .sta_info(ld_si), .sdw(ld_sdw), .fill_v(ld_fill_v), .fill_line(ld_fill_line),
    .wcb_valid_q(ld_wcb_v), .wcb_drain_hit_mask(ld_wcb_hit),
    .full_ok(ld_full_ok), .full_cand(ld_full_cand),
    .rdy9(ld_rdy9), .rp_pick(ld_rp_pick), .q_o(ld_q_o), .empty_w(ld_empty)
  );

  // ---------------- 2. lp_wb DUT ----------------
  logic                 wb_flush, wb_mispred, wb_rsv_v;
  logic [NLD-1:0]       wb_wbd_v, wb_wbd_hd;
  logic [LQW-1:0]       wb_wbd_idx [NLD];
  logic [XLEN_BITS-1:0] wb_wbd_data [NLD], wb_ldq_res [LQ];
  lp_ldq_t              wb_ldq_q [LQ];
  logic [LQ-1:0]        wb_wbp_vec, wb_go;
  lp_stq_t              wb_sq [SQ];
  logic [SQ-1:0]        wb_alive, wb_head_ge, wb_go_s, wb_sc_go;
  logic [31:0]          wb_rsv_addr;
  logic [NWBP-1:0]      wb_wp_acc;
  logic [LQ-1:0]        wb_wp_oh [NWBP];
  logic [NLD-1:0]       wb_valid, wb_rob_flag, wb_dest_en, wb_pf_ld, wb_pf_st, wb_isw, wb_ish;
  logic [XLEN_BITS-1:0] wb_diag [NLD], wb_result [NLD];
  logic [PRFW-1:0]      wb_dest [NLD];
  logic [ROBW-1:0]      wb_rob [NLD];
  logic [NST-1:0]       wb_sta_v, wb_sta_rf, wb_sta_pf;
  logic [XLEN_BITS-1:0] wb_sta_va [NST];
  logic [ROBW-1:0]      wb_sta_rob [NST];
  logic                 wb_lr1_v, wb_sc_clr, wb_lr2_v, wb_lr1_rf, wb_lr2_rf;
  logic [31:0]          wb_lr1_a, wb_lr2_a;
  logic [ROBW-1:0]      wb_lr1_r, wb_lr2_r;

  lp_wb u_wb (
    .clk, .rst_n, .flush(wb_flush), .mispred(wb_mispred),
    .wbd_v(wb_wbd_v), .wbd_idx(wb_wbd_idx), .wbd_hasdata(wb_wbd_hd), .wbd_data(wb_wbd_data),
    .ldq_q(wb_ldq_q), .ldq_res(wb_ldq_res), .wbp_vec(wb_wbp_vec),
    .sq(wb_sq), .alive_w(wb_alive), .head_ge_q(wb_head_ge),
    .rsv_valid(wb_rsv_v), .rsv_addr(wb_rsv_addr),
    .wb_go(wb_go), .wb_go_s(wb_go_s), .sc_go(wb_sc_go),
    .wp_acc(wb_wp_acc), .wp_oh(wb_wp_oh),
    .wb_valid(wb_valid), .wb_diag(wb_diag), .wb_result(wb_result), .wb_dest(wb_dest),
    .wb_rob(wb_rob), .wb_rob_flag(wb_rob_flag), .wb_dest_en(wb_dest_en),
    .wb_pf_load(wb_pf_ld), .wb_pf_store(wb_pf_st), .wb_isw(wb_isw), .wb_ish(wb_ish),
    .sta_valid(wb_sta_v), .sta_vaddr(wb_sta_va), .sta_rob(wb_sta_rob),
    .sta_rob_flag(wb_sta_rf), .sta_pf(wb_sta_pf),
    .lr1_v(wb_lr1_v), .lr1_addr(wb_lr1_a), .lr1_rob_idx(wb_lr1_r), .lr1_rob_flag(wb_lr1_rf),
    .sc_clr(wb_sc_clr),
    .lr2_v(wb_lr2_v), .lr2_addr(wb_lr2_a), .lr2_rob_idx(wb_lr2_r), .lr2_rob_flag(wb_lr2_rf)
  );

  // ---------------- 3. lp_stq_ent DUT (IDX=5) ----------------
  logic                 st_flush, st_cm_go, st_mm_done, st_wb_go, st_sc_go, st_rsv_v;
  logic [31:0]          st_rsv_addr;
  lp_std_t              st_sdw [NSD];
  lp_agu_st_t           st_sta [NST];
  logic                 st_sd_acc, st_al_v, st_win13, st_dr_mmio, st_d_elig, st_srp_take, st_trp_v;
  logic [NST-1:0]       st_sa_acc, st_tl_tgt, st_tl_miss;
  lp_tl_t               st_tl [NST];
  lp_dis_st_t           st_al_d;
  lp_stq_t              st_q_o;
  lp_sta_info_t         st_vw;

  lp_stq_ent #(.IDX(5)) u_st (
    .clk, .rst_n, .rb_flush(st_flush), .cm_go(st_cm_go), .mm_done(st_mm_done),
    .wb_go(st_wb_go), .sc_go(st_sc_go), .rsv_valid(st_rsv_v), .rsv_addr(st_rsv_addr),
    .sdw(st_sdw), .sta(st_sta), .sd_acc(st_sd_acc), .sa_acc(st_sa_acc),
    .tl_tgt(st_tl_tgt), .tl_miss(st_tl_miss), .tl(st_tl),
    .al_v(st_al_v), .al_d(st_al_d), .win13(st_win13), .dr_mmio(st_dr_mmio),
    .d_elig(st_d_elig), .srp_take(st_srp_take), .q_o(st_q_o), .vw(st_vw), .trp_v(st_trp_v)
  );

  logic [63:0] rng = 64'hCAFE_1234_5678_9ABC;
  function automatic logic [63:0] next_rng();
    rng ^= rng << 13; rng ^= rng >> 7; rng ^= rng << 17;
    return rng;
  endfunction

  task automatic clear_ld();
    ld_flush = 0; ld_mispred = 0; ld_dec_idx = '0; ld_dec_flag = 0;
    ld_mm_go = 0; ld_mm_data = '0; ld_l2_v = 0; ld_l2_is_b = 0; ld_l2_ep = '0; ld_l2_dec = '0;
    ld_rs_v = 0; ld_rs_ep = '0; ld_rs_hit = 0; ld_rs_rep = '0; ld_rs_raw = '0; ld_rs_busy = 0;
    ld_wb_go = 0; ld_sp_we = 0; ld_sp_unk = 0; ld_sp_mdp_blk = 0; ld_sp_slot = '0;
    ld_ag_we = 0; ld_ag_s = '0; ld_ag_m = '0; ld_tl_tgt = '0; ld_l1_tgt = '0;
    ld_l1_pre = '0; ld_l1_ok = '0;
    for (int k = 0; k < NLD; k++) ld_tl[k] = '0;
    ld_hi_v = 0; ld_hi_idx = '0; ld_hd_v = 0; ld_hd_idx = '0; ld_stq_hd = '0;
    ld_unc_busy = 0; ld_mi_pick = 0; ld_hd_tag = '0;
    ld_ev_sta = '0; ld_ev_data = '0; ld_ev_ret = '0; ld_ev_sc = '0;
    ld_va_v = '0; ld_dv = '0; ld_sc_ok = '0; ld_alive = '0;
    for (int k = 0; k < NST; k++) ld_si[k] = '0;
    for (int k = 0; k < NSD; k++) ld_sdw[k] = '0;
    ld_fill_v = 0; ld_fill_line = '0; ld_wcb_v = '0; ld_wcb_hit = '0;
    ld_full_ok = 0; ld_rp_pick = 0;
  endtask

  task automatic clear_wb();
    wb_flush = 0; wb_mispred = 0; wb_rsv_v = 0; wb_rsv_addr = '0;
    wb_wbd_v = '0; wb_wbd_hd = '1; wb_wbp_vec = '0; wb_alive = '0; wb_head_ge = '1;
    for (int p = 0; p < NLD; p++) begin wb_wbd_idx[p] = '0; wb_wbd_data[p] = '0; end
    for (int e = 0; e < LQ; e++) begin wb_ldq_q[e] = '0; wb_ldq_res[e] = '0; end
    for (int j = 0; j < SQ; j++) wb_sq[j] = '0;
  endtask

  task automatic clear_st();
    st_flush = 0; st_cm_go = 0; st_mm_done = 0; st_wb_go = 0; st_sc_go = 0;
    st_rsv_v = 0; st_rsv_addr = '0; st_al_v = 0; st_al_d = '0;
    st_win13 = 0; st_dr_mmio = 0; st_srp_take = 0; st_tl_tgt = '0; st_tl_miss = '0;
    for (int k = 0; k < NSD; k++) st_sdw[k] = '0;
    for (int k = 0; k < NST; k++) begin st_sta[k] = '0; st_tl[k] = '0; end
  endtask

  initial begin
    clear_ld(); clear_wb(); clear_st();
    rst_n = 1'b0;
    repeat (4) @(posedge clk);
    @(negedge clk);
    rst_n = 1'b1;

    // ------------------------------------------------------------------
    // D1: lp_ldq_ent F6 non-canonical PF VA preserved even if rs_raw_we tries to fire
    // ------------------------------------------------------------------
    ld_ag_we          = 1'b1;
    ld_ag_s.rob_idx   = 8'd10;
    ld_ag_s.vaddr     = 64'hDEAD_BEEF_1234_5678;
    ld_ag_s.dest      = 9'd7;
    ld_ag_s.func3     = 3'd3;
    ld_tl_tgt[0]      = 1'b1;
    ld_tl[0].pf       = 1'b1;
    @(posedge clk);
    @(negedge clk);
    clear_ld();
    if (!ld_q_o.pf || ld_q_o.vaddr !== 64'hDEAD_BEEF_1234_5678 || ld_q_o.result !== 64'hDEAD_BEEF_1234_5678) begin
      $display("FAIL D1a: ldq_ent PF non-canon VA lost! pf=%b va=%h res=%h",
               ld_q_o.pf, ld_q_o.vaddr, ld_q_o.result); $fatal(1);
    end
    // Now fire rs_v + rs_hit + rs_busy matching epoch while st_q==LS_PIPE and pf_q==1: must NOT clobber result/VA!
    ld_rs_v    = 1'b1; ld_rs_hit = 1'b1; ld_rs_busy = 1'b1;
    ld_rs_ep   = ld_q_o.epoch; ld_rs_raw = 64'hAAAA_BBBB_CCCC_DDDD;
    @(posedge clk);
    @(negedge clk);
    clear_ld();
    if (ld_q_o.vaddr !== 64'hDEAD_BEEF_1234_5678 || ld_q_o.result !== 64'hDEAD_BEEF_1234_5678 || ld_q_o.res_raw) begin
      $display("FAIL D1b: rs_raw_we clobbered PF entry! va=%h res=%h raw=%b",
               ld_q_o.vaddr, ld_q_o.result, ld_q_o.res_raw); $fatal(1);
    end
    // D1c: sv39_edge regression — non-canonical VA arrives with DTLB suppressed (fence/cancel), then faults on replay
    ld_wb_go = 1'b1; @(posedge clk); @(negedge clk); clear_ld();
    ld_ag_we = 1'b1; ld_ag_s.rob_idx = 8'd13; ld_ag_s.vaddr = 64'h0000_0080_0000_0000;
    ld_ag_s.dest = 9'd8; ld_ag_s.func3 = 3'd3;
    @(posedge clk); @(negedge clk); clear_ld();
    if (ld_q_o.vaddr !== 64'h0000_0080_0000_0000 || ld_q_o.pa_v || ld_q_o.pf) begin
      $display("FAIL D1c-1: non-canon VA dropped while !pa_v! va=%h pa_v=%b pf=%b",
               ld_q_o.vaddr, ld_q_o.pa_v, ld_q_o.pf); $fatal(1);
    end
    // Simulate deferred tl_pf arriving on replay (ag_we==0)
    ld_tl_tgt[1] = 1'b1; ld_tl[1].pf = 1'b1;
    @(posedge clk); @(negedge clk); clear_ld();
    if (!ld_q_o.pf || ld_q_o.vaddr !== 64'h0000_0080_0000_0000 || ld_q_o.result !== 64'h0000_0080_0000_0000) begin
      $display("FAIL D1c-2: deferred tl_pf corrupted non-canon VA! pf=%b va=%h res=%h",
               ld_q_o.pf, ld_q_o.vaddr, ld_q_o.result); $fatal(1);
    end
    // Also verify sv39_edge exact address 0x0000_0040_0000_0000 (bit38=1, upper=0) after dirty f_q.result
    ld_wb_go = 1'b1; @(posedge clk); @(negedge clk); clear_ld();
    ld_ag_we = 1'b1; ld_ag_s.rob_idx = 8'd14; ld_ag_s.vaddr = 64'h0000_0040_0000_0000;
    ld_ag_s.dest = 9'd9; ld_ag_s.func3 = 3'd3;
    @(posedge clk); @(negedge clk); clear_ld();
    ld_tl_tgt[0] = 1'b1; ld_tl[0].pf = 1'b1;
    @(posedge clk); @(negedge clk); clear_ld();
    if (!ld_q_o.pf || ld_q_o.vaddr !== 64'h0000_0040_0000_0000 || ld_q_o.result !== 64'h0000_0040_0000_0000) begin
      $display("FAIL D1c-3: deferred tl_pf sign-extended 0x40_0000_0000! pf=%b va=%h res=%h",
               ld_q_o.pf, ld_q_o.vaddr, ld_q_o.result); $fatal(1);
    end
    $display("PASS D1: lp_ldq_ent F6 non-canon PF VA guarded against rs_raw_we & deferred replay tl_pf");

    // ------------------------------------------------------------------
    // D2: lp_ldq_ent W5-1 rs_raw_we in LS_PIPE+L2_DCW and park_a rwait priority
    // ------------------------------------------------------------------
    ld_wb_go = 1'b1;
    @(posedge clk); @(negedge clk); clear_ld();
    ld_ag_we = 1'b1; ld_ag_s.rob_idx = 8'd11;
    ld_ag_s.vaddr = 64'hFFFF_FFFF_8000_1005;
    ld_ag_s.func3 = 3'd2;
    ld_tl_tgt[0] = 1'b1; ld_tl[0].hit = 1'b1; ld_tl[0].paddr = 32'h8000_1005;
    @(posedge clk); @(negedge clk); clear_ld();
    if (ld_q_o.vaddr !== 64'hFFFF_FFFF_8000_1005 || ld_q_o.paddr !== 32'h8000_1005) begin
      $display("FAIL D2a: ldq_ent canonical F6 mismatch va=%h pa=%h", ld_q_o.vaddr, ld_q_o.paddr); $fatal(1);
    end
    // Simultaneous L2_DCW + rs_hit + rs_busy in LS_PIPE
    ld_l2_v = 1'b1; ld_l2_ep = ld_q_o.epoch; ld_l2_dec.act = L2_DCW;
    ld_rs_v = 1'b1; ld_rs_hit = 1'b1; ld_rs_busy = 1'b1; ld_rs_ep = ld_q_o.epoch;
    ld_rs_raw = 64'h0123_4567_89AB_CDEF;
    @(posedge clk); @(negedge clk); clear_ld();
    if (!ld_wbp_st || ld_res_v !== 64'h0123_4567_89AB_CDEF || !ld_q_o.res_raw || ld_q_o.rwait !== RWW'(5)) begin
      $display("FAIL D2b: W5-1 LS_PIPE+L2_DCW rs_raw_we mismatch wbp=%b res=%h raw=%b wt=%0d",
               ld_wbp_st, ld_res_v, ld_q_o.res_raw, ld_q_o.rwait); $fatal(1);
    end
    // park_a priority on rwait when rs_raw_we fires simultaneously in LS_PIPE
    ld_wb_go = 1'b1; @(posedge clk); @(negedge clk); clear_ld();
    ld_ag_we = 1'b1; ld_ag_s.rob_idx = 8'd12;
    ld_ag_s.vaddr = 64'h0000_0000_0010_2003; ld_tl_tgt[0] = 1'b1; ld_tl[0].hit = 1'b1; ld_tl[0].paddr = 32'h0010_2003;
    @(posedge clk); @(negedge clk); clear_ld();
    ld_l2_v = 1'b1; ld_l2_is_b = 1'b1; ld_l2_ep = ld_q_o.epoch;
    ld_l2_dec.act = L2_PARK; ld_l2_dec.cause = RC_DATA; ld_l2_dec.wait_c = RWW'(6);
    ld_rs_v = 1'b1; ld_rs_hit = 1'b1; ld_rs_busy = 1'b1; ld_rs_ep = ld_q_o.epoch; ld_rs_raw = 64'h55AA;
    @(posedge clk); @(negedge clk); clear_ld();
    if (ld_q_o.rwait !== RWW'(6) || ld_q_o.rcause !== 3'(RC_DATA)) begin
      $display("FAIL D2c: park_a lost rwait priority! wt=%0d rc=%0d", ld_q_o.rwait, ld_q_o.rcause); $fatal(1);
    end
    $display("PASS D2: lp_ldq_ent W5-1 LS_PIPE+L2_DCW & park_a rwait priority");

    // ------------------------------------------------------------------
    // D3: lp_stq_ent F6 non-canonical PF VA preserved across same-cycle & next-cycle STD + W5-11 tl_pa_hi_mux
    // ------------------------------------------------------------------
    st_al_v = 1'b1; st_al_d.rob_idx = 8'd20; st_al_d.func3 = 3'd3;
    @(posedge clk); @(negedge clk); clear_st();
    st_sta[1].v = 1'b1; st_sta[1].stq = 6'd5; st_sta[1].rob_idx = 8'd20;
    st_sta[1].vaddr = 64'hBEEF_CAFE_9876_5432; st_sta[1].func3 = 3'd3;
    st_tl_tgt[1] = 1'b1; st_tl[1].pf = 1'b1;
    // Same-cycle STD must NOT overwrite faulting 64b VA!
    st_sdw[0].v = 1'b1; st_sdw[0].stq = 6'd5; st_sdw[0].rob_idx = 8'd20; st_sdw[0].data = 64'h1111_2222_3333_4444;
    @(posedge clk); @(negedge clk); clear_st();
    if (!st_q_o.pf || !st_q_o.data_v || st_q_o.vaddr !== 64'hBEEF_CAFE_9876_5432) begin
      $display("FAIL D3a: stq_ent same-cyc STD overwrote PF VA! pf=%b dv=%b va=%h",
               st_q_o.pf, st_q_o.data_v, st_q_o.vaddr); $fatal(1);
    end
    // Next-cycle STD must ALSO NOT overwrite faulting 64b VA!
    st_sdw[1].v = 1'b1; st_sdw[1].stq = 6'd5; st_sdw[1].rob_idx = 8'd20; st_sdw[1].data = 64'h9999_8888_7777_6666;
    @(posedge clk); @(negedge clk); clear_st();
    if (st_q_o.vaddr !== 64'hBEEF_CAFE_9876_5432) begin
      $display("FAIL D3b: stq_ent next-cyc STD overwrote PF VA! va=%h", st_q_o.vaddr); $fatal(1);
    end
    // W5-11: canonical hit on port 2 with tl_pa_hi_mux
    st_al_v = 1'b1; st_al_d.rob_idx = 8'd21; st_al_d.func3 = 3'd2;
    @(posedge clk); @(negedge clk); clear_st();
    st_sta[2].v = 1'b1; st_sta[2].stq = 6'd5; st_sta[2].rob_idx = 8'd21;
    st_sta[2].vaddr = 64'hFFFF_FFC0_1234_5678; st_sta[2].func3 = 3'd2;
    st_tl_tgt[2] = 1'b1; st_tl[2].hit = 1'b1; st_tl[2].paddr = 32'h8765_4678; st_tl[2].mmio = 1'b1;
    @(posedge clk); @(negedge clk); clear_st();
    if (!st_q_o.pa_v || !st_q_o.mmio || st_q_o.paddr !== 32'h8765_4678 || st_q_o.vaddr !== 64'hFFFF_FFC0_1234_5678) begin
      $display("FAIL D3c: stq_ent W5-11 hit mismatch pa=%h va=%h mmio=%b", st_q_o.paddr, st_q_o.vaddr, st_q_o.mmio);
      $fatal(1);
    end
    // D3d: BARE-mode va_hi_nz clamp (32'h7fff_ffff, mmio=1) preserves exact paddr across lp_stq_ent and lp_ldq_ent
    st_al_v = 1'b1; st_al_d.rob_idx = 8'd22; st_al_d.func3 = 3'd2;
    @(posedge clk); @(negedge clk); clear_st();
    st_sta[0].v = 1'b1; st_sta[0].stq = 6'd5; st_sta[0].rob_idx = 8'd22;
    st_sta[0].vaddr = 64'hFFFF_FFFE_8000_7F5C; st_sta[0].func3 = 3'd2;
    st_tl_tgt[0] = 1'b1; st_tl[0].hit = 1'b1; st_tl[0].paddr = 32'h7FFF_FFFF; st_tl[0].mmio = 1'b1;
    @(posedge clk); @(negedge clk); clear_st();
    if (!st_q_o.pa_v || !st_q_o.mmio || st_q_o.paddr !== 32'h7FFF_FFFF) begin
      $display("FAIL D3d: stq_ent BARE va_hi_nz clamp lost! pa=%h mmio=%b", st_q_o.paddr, st_q_o.mmio); $fatal(1);
    end
    ld_wb_go = 1'b1; @(posedge clk); @(negedge clk); clear_ld();
    ld_ag_we = 1'b1; ld_ag_s.rob_idx = 8'd23; ld_ag_s.vaddr = 64'hAAAA_AAAB_0000_01D4;
    ld_tl_tgt[0] = 1'b1; ld_tl[0].hit = 1'b1; ld_tl[0].paddr = 32'h7FFF_FFFF; ld_tl[0].mmio = 1'b1;
    @(posedge clk); @(negedge clk); clear_ld();
    if (!ld_q_o.pa_v || !ld_q_o.mmio || ld_q_o.paddr !== 32'h7FFF_FFFF) begin
      $display("FAIL D3e: ldq_ent BARE va_hi_nz clamp lost! pa=%h mmio=%b", ld_q_o.paddr, ld_q_o.mmio); $fatal(1);
    end
    // D3f: cancelled/fenced non-canonical store (tl_miss=1) followed by STD and deferred tl_pf preserves both VA & data
    st_al_v = 1'b1; st_al_d.rob_idx = 8'd24; st_al_d.func3 = 3'd3;
    @(posedge clk); @(negedge clk); clear_st();
    st_sta[0].v = 1'b1; st_sta[0].stq = 6'd5; st_sta[0].rob_idx = 8'd24;
    st_sta[0].vaddr = 64'h0000_0080_0000_0000; st_sta[0].func3 = 3'd3;
    st_tl_tgt[0] = 1'b1; st_tl_miss[0] = 1'b1;
    @(posedge clk); @(negedge clk); clear_st();
    st_sdw[0].v = 1'b1; st_sdw[0].stq = 6'd5; st_sdw[0].rob_idx = 8'd24; st_sdw[0].data = 64'hDEAD_BEEF_CAFE_BABE;
    @(posedge clk); @(negedge clk); clear_st();
    st_tl_tgt[1] = 1'b1; st_tl[1].pf = 1'b1;
    @(posedge clk); @(negedge clk); clear_st();
    if (!st_q_o.pf || st_q_o.vaddr !== 64'h0000_0080_0000_0000 || st_q_o.data !== 64'hDEAD_BEEF_CAFE_BABE) begin
      $display("FAIL D3f: stq_ent deferred non-canon PF lost VA or data! pf=%b va=%h data=%h",
               st_q_o.pf, st_q_o.vaddr, st_q_o.data); $fatal(1);
    end
    // D3g: cancelled/fenced BARE va_hi_nz store preserves VA, clamped PA, and data across replay
    st_al_v = 1'b1; st_al_d.rob_idx = 8'd25; st_al_d.func3 = 3'd3;
    @(posedge clk); @(negedge clk); clear_st();
    st_sta[0].v = 1'b1; st_sta[0].stq = 6'd5; st_sta[0].rob_idx = 8'd25;
    st_sta[0].vaddr = 64'h0000_0040_0000_0010; st_sta[0].func3 = 3'd3;
    st_tl_tgt[0] = 1'b1; st_tl_miss[0] = 1'b1;
    @(posedge clk); @(negedge clk); clear_st();
    st_sdw[0].v = 1'b1; st_sdw[0].stq = 6'd5; st_sdw[0].rob_idx = 8'd25; st_sdw[0].data = 64'h1234_5678_9ABC_DEF0;
    @(posedge clk); @(negedge clk); clear_st();
    st_tl_tgt[0] = 1'b1; st_tl[0].hit = 1'b1; st_tl[0].paddr = 32'h7FFF_FFFF; st_tl[0].mmio = 1'b1;
    @(posedge clk); @(negedge clk); clear_st();
    if (!st_q_o.pa_v || !st_q_o.mmio || st_q_o.paddr !== 32'h7FFF_FFFF ||
        st_q_o.vaddr !== 64'h0000_0040_0000_0010 || st_q_o.data !== 64'h1234_5678_9ABC_DEF0) begin
      $display("FAIL D3g: stq_ent deferred BARE va_hi_nz mismatch! pa=%h va=%h data=%h",
               st_q_o.paddr, st_q_o.vaddr, st_q_o.data); $fatal(1);
    end
    $display("PASS D3: lp_stq_ent F6 non-canon PF STD-guard, deferred replay, W5-11 & BARE va_hi_nz clamp");

    // ------------------------------------------------------------------
    // D4 + Random: lp_wb W5-2 L3 fast path + WBP + SC simultaneous check
    // ------------------------------------------------------------------
    clear_wb();
    wb_ldq_q[3].pf        = 1'b1;
    wb_ldq_q[3].vaddr     = 64'hDEAD_0000_0000_1234;
    wb_ldq_q[3].dest_preg = 9'd5;
    wb_ldq_q[3].rob_idx   = 8'd30;
    wb_ldq_res[3]         = 64'hBAD0_BAD0_BAD0_BAD0;
    wb_ldq_q[9].pf        = 1'b0;
    wb_ldq_q[9].vaddr     = 64'h0000_0000_8000_0008;
    wb_ldq_q[9].dest_preg = 9'd9;
    wb_ldq_q[9].rob_idx   = 8'd31;
    wb_ldq_q[9].func3     = 3'd2;
    // W5-2b: lp_core carries faulting vaddr in wbd_data on wbd_l2a (wbd_hasdata==0)
    wb_wbd_v[1]    = 1'b1; wb_wbd_idx[1] = 5'd3; wb_wbd_hd[1] = 1'b0; wb_wbd_data[1] = 64'hDEAD_0000_0000_1234;
    wb_wbd_v[3]    = 1'b1; wb_wbd_idx[3] = 5'd9; wb_wbd_hd[3] = 1'b1; wb_wbd_data[3] = 64'h1234_5678_9ABC_DEF0;
    #1;
    if (!wb_valid[1] || wb_result[1] !== 64'hDEAD_0000_0000_1234 || wb_dest_en[1] || !wb_pf_ld[1]) begin
      $display("FAIL D4a: lp_wb PF l3_res mismatch v=%b res=%h", wb_valid[1], wb_result[1]); $fatal(1);
    end
    if (!wb_valid[3] || wb_result[3] !== 64'h1234_5678_9ABC_DEF0 || !wb_dest_en[3] || !wb_isw[3]) begin
      $display("FAIL D4b: lp_wb fast-path l3_res mismatch v=%b res=%h", wb_valid[3], wb_result[3]); $fatal(1);
    end
    // Random stress on lp_wb checking exact golden result across L3 / WBP / SC
    for (int cyc = 0; cyc < NVEC; cyc++) begin
      logic [63:0] r0, r1;
      @(negedge clk);
      r0 = next_rng(); r1 = next_rng();
      wb_flush   = (r0[5:0] == 6'd0);
      wb_mispred = !wb_flush && (r0[8:6] == 3'd0);
      wb_rsv_v   = r0[9];
      wb_rsv_addr = r0[41:10];
      wb_wbd_v   = r0[45:42];
      wb_wbp_vec = r1[LQ-1:0];
      wb_alive   = next_rng();
      for (int e = 0; e < LQ; e++) begin
        logic [63:0] re;
        re = next_rng();
        wb_ldq_q[e].pf        = (re[2:0] == 3'd0);
        wb_ldq_q[e].vaddr     = re;
        wb_ldq_q[e].paddr     = re[31:0];
        wb_ldq_q[e].dest_preg = re[40:32];
        wb_ldq_q[e].rob_idx   = re[48:41];
        wb_ldq_q[e].rob_flag  = re[49];
        wb_ldq_q[e].func3     = re[52:50];
        wb_ldq_q[e].lrsc      = (re[55:53] == 3'd0);
        wb_ldq_q[e].res_raw   = re[56];
        wb_ldq_q[e].rwait     = re[59:57];
        wb_ldq_res[e]         = next_rng();
      end
      for (int p = 0; p < NLD; p++) begin
        logic [LQW-1:0] ix;
        ix = LQW'(int'(next_rng()[4:0]) % LQ);
        wb_wbd_idx[p]  = ix;
        wb_wbd_hd[p]   = !wb_ldq_q[ix].pf;
        wb_wbd_data[p] = wb_ldq_q[ix].pf ? wb_ldq_q[ix].vaddr : next_rng();
      end
      #1;
      for (int p = 0; p < NLD; p++) begin
        if (wb_wbd_v[p]) begin
          logic [LQW-1:0] ix;
          logic [XLEN_BITS-1:0] exp_r;
          ix    = wb_wbd_idx[p];
          exp_r = wb_ldq_q[ix].pf ? wb_ldq_q[ix].vaddr : wb_wbd_data[p];
          if (!wb_valid[p] || wb_result[p] !== exp_r || wb_diag[p] !== wb_ldq_q[ix].vaddr) begin
            $display("FAIL lp_wb rand cyc=%0d p=%0d got=%h exp=%h", cyc, p, wb_result[p], exp_r);
            $fatal(1);
          end
        end
      end
      @(posedge clk);
    end
    $display("PASS w5c_lsu_eq: directed D1-D4 + %0d random lp_wb cycles, 0 mismatches", NVEC);
    $finish;
  end
endmodule
`default_nettype wire
