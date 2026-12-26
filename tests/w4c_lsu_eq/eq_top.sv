// Wave 4C equivalence testbench:
//   1. lp_stq + lp_stq_ent vs ref_lp_stq + ref_lp_stq_ent (100% 0-cycle bit-exact)
//   2. lp_rawq vs ref_lp_rawq (100% 0-cycle bit-exact under valid ROB age window)
//   3. lp_wake vs ref_lp_wake (verifies W4-6A l2_sw_base > l2b_w priority & flush/mispred outbound rule)
`default_nettype none

module eq_top
  import ttg_cfg_pkg::*;
  import lp_pkg::*;
  import ttg_util_pkg::ttg_rob_younger;
#(
  parameter int NVEC = 50000
) ();
  logic clk;
  logic rst_n;
  initial begin
    clk = 1'b0;
    forever #5 clk = ~clk;
  end

  // ---------------- 1. lp_stq ----------------
  logic                  st_rb_flush, st_mm_done, st_rsv_valid;
  logic [SQ-1:0]         st_win13, st_cm_go, st_wb_go_s, st_sc_go, st_al_v, st_dr_mmio, st_srp_take;
  logic [SQW-1:0]        st_mm_idx;
  logic [31:0]           st_rsv_addr;
  lp_std_t               st_sdw [NSD];
  lp_agu_st_t            st_ags [NST];
  logic [NST-1:0]        st_s1_v, st_tl_miss;
  logic [SQW-1:0]        st_s1_stq [NST];
  lp_tl_t                st_tl [NST];
  logic [SQ*NDIS_ST-1:0] st_al_slot;
  lp_dis_st_t            st_dis_st [NDIS_ST];

  lp_stq_t               d_sq [SQ], r_sq [SQ];
  lp_sta_info_t          d_vw [SQ], r_vw [SQ];
  logic [SQ-1:0]         d_trp_v, r_trp_v, d_d_elig, r_d_elig, d_sd_acc, r_sd_acc;
  logic [NST-1:0]        d_sa_acc, r_sa_acc;

  lp_stq u_dut_stq (
    .clk, .rst_n, .rb_flush(st_rb_flush), .win13(st_win13), .cm_go(st_cm_go),
    .mm_done(st_mm_done), .mm_idx(st_mm_idx),
    .wb_go_s(st_wb_go_s), .sc_go(st_sc_go), .rsv_valid(st_rsv_valid), .rsv_addr(st_rsv_addr),
    .sdw(st_sdw), .ags(st_ags), .s1_v(st_s1_v), .s1_stq(st_s1_stq),
    .tl_s_miss(st_tl_miss), .tl_s(st_tl),
    .al_v(st_al_v), .al_slot(st_al_slot), .dis_st(st_dis_st),
    .dr_mmio(st_dr_mmio), .srp_take(st_srp_take),
    .amo_stq_mask('0), .amo_stq_wr_v(1'b0), .amo_stq_wr_data('0),
    .sq(d_sq), .vw(d_vw), .trp_v(d_trp_v), .d_elig(d_d_elig), .sd_acc(d_sd_acc), .sa_acc(d_sa_acc)
  );
  ref_lp_stq u_ref_stq (
    .clk, .rst_n, .rb_flush(st_rb_flush), .win13(st_win13), .cm_go(st_cm_go),
    .mm_done(st_mm_done), .mm_idx(st_mm_idx),
    .wb_go_s(st_wb_go_s), .sc_go(st_sc_go), .rsv_valid(st_rsv_valid), .rsv_addr(st_rsv_addr),
    .sdw(st_sdw), .ags(st_ags), .s1_v(st_s1_v), .s1_stq(st_s1_stq),
    .tl_s_miss(st_tl_miss), .tl_s(st_tl),
    .al_v(st_al_v), .al_slot(st_al_slot), .dis_st(st_dis_st),
    .dr_mmio(st_dr_mmio), .srp_take(st_srp_take),
    .sq(r_sq), .vw(r_vw), .trp_v(r_trp_v), .d_elig(r_d_elig), .sd_acc(r_sd_acc), .sa_acc(r_sa_acc)
  );

  // ---------------- 2. lp_rawq ----------------
  logic                rq_flush, rq_mispred, rq_dec_flag, rq_unk_any;
  logic [ROBW-1:0]     rq_dec_idx, rq_head_idx;
  logic [SQW:0]        rq_head_tag;
  logic [SQ-1:0]       rq_has_older_unk;
  logic [NST-1:0]      rq_sc_v;
  logic [SQW-1:0]      rq_sc_rank [NST];
  lp_sta_chk_t         rq_sta_chk [NST];
  lp_pl12_t            rq_pl12 [NLD];
  logic [LQ-1:0]       rq_pipe_st;
  lp_ldq_t             rq_ldq [LQ];
  logic [NLD-1:0]      rq_cam_unk;
  logic [SQW:0]        rq_cam_lo_tag [NLD];
  logic [RAWQ-1:0]     rq_mdp_trn_keep;

  logic [NLD-1:0]      d_can_spec, r_can_spec;
  logic [RAWQW-1:0]    d_rawq_slot [NLD], r_rawq_slot [NLD];
  lp_rawq_t            d_rawq_o [RAWQ], r_rawq_o [RAWQ];
  logic [RAWQ-1:0]     d_rawq_v_o, r_rawq_v_o, d_vio_new, r_vio_new;
  lp_vio_req_t         d_vio_req [NST], r_vio_req [NST];

  lp_rawq u_dut_rawq (
    .clk, .rst_n, .flush(rq_flush), .mispred(rq_mispred),
    .dec_rob_idx(rq_dec_idx), .dec_rob_flag(rq_dec_flag), .rb_head_rob_idx(rq_head_idx),
    .head_tag(rq_head_tag), .unk_any(rq_unk_any), .has_older_unk(rq_has_older_unk),
    .sc_v(rq_sc_v), .sc_rank(rq_sc_rank), .sta_chk_q(rq_sta_chk),
    .pl12(rq_pl12), .pipe_st(rq_pipe_st), .ldq_q(rq_ldq),
    .cam_unk(rq_cam_unk), .cam_lo_tag(rq_cam_lo_tag), .mdp_trn_keep(rq_mdp_trn_keep),
    .can_spec(d_can_spec), .l2a_rawq_slot(d_rawq_slot),
    .rawq_o(d_rawq_o), .rawq_v_o(d_rawq_v_o), .vio_new(d_vio_new), .vio_req(d_vio_req)
  );
  ref_lp_rawq u_ref_rawq (
    .clk, .rst_n, .flush(rq_flush), .mispred(rq_mispred),
    .dec_rob_idx(rq_dec_idx), .dec_rob_flag(rq_dec_flag), .rb_head_rob_idx(rq_head_idx),
    .head_tag(rq_head_tag), .unk_any(rq_unk_any), .has_older_unk(rq_has_older_unk),
    .sc_v(rq_sc_v), .sc_rank(rq_sc_rank), .sta_chk_q(rq_sta_chk),
    .pl12(rq_pl12), .pipe_st(rq_pipe_st), .ldq_q(rq_ldq),
    .cam_unk(rq_cam_unk), .cam_lo_tag(rq_cam_lo_tag), .mdp_trn_keep(rq_mdp_trn_keep),
    .can_spec(r_can_spec), .l2a_rawq_slot(r_rawq_slot),
    .rawq_o(r_rawq_o), .rawq_v_o(r_rawq_v_o), .vio_new(r_vio_new), .vio_req(r_vio_req)
  );

  // ---------------- 3. lp_wake ----------------
  logic                wk_flush, wk_mispred, wk_dec_flag;
  logic [ROBW-1:0]     wk_dec_idx;
  lp_l1in_t            wk_l1 [NLD];
  logic [NLD-1:0]      wk_retry_busy, wk_wbd_v, wk_wbd_l2b_ep, wk_wbw_v;
  lp_pl12_t            wk_pl12 [NLD];
  logic [LQW-1:0]      wk_pl2b_idx [NLD], wk_wbd_idx [NLD], wk_wbw_idx [NLD];
  logic [LQ-1:0]       wk_pipe_st;
  lp_ldq_t             wk_ldq [LQ];
  logic [NWBP-1:0]     wk_wp_acc;
  logic [LQ-1:0]       wk_wp_oh [NWBP];

  logic [NLD-1:0]      d_l1_sw, r_l1_sw, d_l2_sw, r_l2_sw, d_cn_v, r_cn_v;
  logic [NWK-1:0]      d_wk_v, r_wk_v;
  logic [PRFW-1:0]     d_wk_preg [NWK], r_wk_preg [NWK];
  logic [PRFW-1:0]     d_cn_preg [NLD], r_cn_preg [NLD];

  logic [7:0] wk_ag_pc8 [NLD];
  always_comb begin
    for (int p = 0; p < NLD; p++) wk_ag_pc8[p] = wk_l1[p].pc8;
  end

  lp_wake u_dut_wake (
    .clk, .rst_n, .flush(wk_flush), .mispred(wk_mispred),
    .dec_rob_idx(wk_dec_idx), .dec_rob_flag(wk_dec_flag),
    .l1(wk_l1), .ag_pc8(wk_ag_pc8), .ld_retry_busy(wk_retry_busy), .pl12(wk_pl12), .pl2b_idx(wk_pl2b_idx),
    .pipe_st(wk_pipe_st), .ldq_q(wk_ldq),
    .wbd_v(wk_wbd_v), .wbd_idx(wk_wbd_idx), .wbd_l2b_ep(wk_wbd_l2b_ep),
    .wbw_v(wk_wbw_v), .wbw_idx(wk_wbw_idx), .wp_acc(wk_wp_acc), .wp_oh(wk_wp_oh),
    .l1_spec_w(d_l1_sw), .l2_spec_w(d_l2_sw),
    .wk_valid(d_wk_v), .wk_preg(d_wk_preg), .cn_valid(d_cn_v), .cn_preg(d_cn_preg)
  );
  ref_lp_wake u_ref_wake (
    .clk, .rst_n, .flush(wk_flush), .mispred(wk_mispred),
    .dec_rob_idx(wk_dec_idx), .dec_rob_flag(wk_dec_flag),
    .l1(wk_l1), .ld_retry_busy(wk_retry_busy), .pl12(wk_pl12), .pl2b_idx(wk_pl2b_idx),
    .pipe_st(wk_pipe_st), .ldq_q(wk_ldq),
    .wbd_v(wk_wbd_v), .wbd_idx(wk_wbd_idx), .wbd_l2b_ep(wk_wbd_l2b_ep),
    .wbw_v(wk_wbw_v), .wbw_idx(wk_wbw_idx), .wp_acc(wk_wp_acc), .wp_oh(wk_wp_oh),
    .l1_spec_w(r_l1_sw), .l2_spec_w(r_l2_sw),
    .wk_valid(r_wk_v), .wk_preg(r_wk_preg), .cn_valid(r_cn_v), .cn_preg(r_cn_preg)
  );

  // ---------------- PRNG ----------------
  logic [63:0] rng = 64'h5a5a_c3c3_1234_9876;
  function automatic logic [63:0] next_rng();
    rng = rng ^ (rng << 13);
    rng = rng ^ (rng >> 7);
    rng = rng ^ (rng << 17);
    return rng;
  endfunction

  int unsigned vio_hits = 0, st_tl_hits = 0, wk_coll_hits = 0;

  // Helper: generate valid ROB (idx, flag) at offset off in [0, ROB_NUM-1] ahead of (head_idx, head_flag)
  function automatic void mk_rob(input logic [ROBW-1:0] h_idx, input logic h_flg,
                                 input logic [ROBW-1:0] off,
                                 output logic [ROBW-1:0] o_idx, output logic o_flg);
    logic [ROBW:0] s;
    s = {1'b0, h_idx} + {1'b0, off};
    o_idx = s[ROBW-1:0];
    o_flg = h_flg ^ s[ROBW];
  endfunction

  initial begin
    logic [ROBW-1:0] rob_h_idx;
    logic            rob_h_flg;
    // Zero all inputs
    st_rb_flush = 0; st_mm_done = 0; st_rsv_valid = 0;
    st_win13 = '0; st_cm_go = '0; st_wb_go_s = '0; st_sc_go = '0;
    st_al_v = '0; st_dr_mmio = '0; st_srp_take = '0; st_mm_idx = '0; st_rsv_addr = '0;
    st_s1_v = '0; st_tl_miss = '0; st_al_slot = '0;
    for (int k = 0; k < NSD; k++) st_sdw[k] = '0;
    for (int k = 0; k < NST; k++) begin st_ags[k] = '0; st_s1_stq[k] = '0; st_tl[k] = '0; end
    for (int k = 0; k < NDIS_ST; k++) st_dis_st[k] = '0;

    rq_flush = 0; rq_mispred = 0; rq_dec_flag = 0; rq_unk_any = 0;
    rq_dec_idx = '0; rq_head_idx = '0; rq_head_tag = '0; rq_has_older_unk = '0;
    rq_sc_v = '0; rq_pipe_st = '0; rq_cam_unk = '0; rq_mdp_trn_keep = '0;
    for (int k = 0; k < NST; k++) begin rq_sc_rank[k] = '0; rq_sta_chk[k] = '0; end
    for (int p = 0; p < NLD; p++) begin rq_pl12[p] = '0; rq_cam_lo_tag[p] = '0; end
    for (int e = 0; e < LQ; e++) rq_ldq[e] = '0;

    wk_flush = 0; wk_mispred = 0; wk_dec_flag = 0; wk_dec_idx = '0;
    wk_retry_busy = '0; wk_wbd_v = '0; wk_wbd_l2b_ep = '0; wk_wbw_v = '0;
    wk_pipe_st = '0; wk_wp_acc = '0;
    for (int p = 0; p < NLD; p++) begin
      wk_l1[p] = '0; wk_pl12[p] = '0; wk_pl2b_idx[p] = '0; wk_wbd_idx[p] = '0; wk_wbw_idx[p] = '0;
    end
    for (int e = 0; e < LQ; e++) wk_ldq[e] = '0;
    for (int m = 0; m < NWBP; m++) wk_wp_oh[m] = '0;

    rob_h_idx = '0;
    rob_h_flg = 1'b0;

    rst_n = 1'b0;
    repeat (4) @(posedge clk);
    rst_n = 1'b1;

    for (int cyc = 0; cyc < NVEC; cyc++) begin
      @(negedge clk);
      // ---- Drive lp_stq random inputs ----
      begin
        logic [63:0] r0, r1, r2;
        r0 = next_rng(); r1 = next_rng(); r2 = next_rng();
        st_rb_flush  = r0[0] & (r0[3:1] == 3'd0);
        st_mm_done   = r0[4];
        st_mm_idx    = r0[10:5];
        st_rsv_valid = r0[11];
        st_rsv_addr  = {r0[43:14], 2'b00};
        st_win13     = r1;
        st_cm_go     = r1 & r2;
        st_wb_go_s   = r1 & ~r2;
        st_sc_go     = r2 & ~r1 & next_rng();
        st_dr_mmio   = next_rng() & next_rng() & next_rng();
        st_srp_take  = next_rng() & next_rng();
        st_al_v      = '0;
        st_al_slot   = '0;
        for (int i = 0; i < NDIS_ST; i++) begin
          logic [63:0] ra;
          logic [SQW-1:0] idx;
          ra = next_rng();
          idx = ra[SQW-1:0];
          st_dis_st[i] = '0;
          st_dis_st[i].func3    = {1'b0, ra[7:6]};
          st_dis_st[i].rob_idx  = ra[16:9];
          st_dis_st[i].rob_flag = ra[17];
          st_dis_st[i].ss_v     = ra[18];
          st_dis_st[i].ssid     = ra[23:19];
          st_dis_st[i].mdp      = ra[32:24];
          if (ra[63:61] == 3'd0 && !st_al_v[idx]) begin
            st_al_v[idx] = 1'b1;
            st_al_slot[idx * NDIS_ST + i] = 1'b1;
          end
        end
        for (int k = 0; k < NSD; k++) begin
          logic [63:0] rs;
          rs = next_rng();
          st_sdw[k] = '0;
          st_sdw[k].v        = rs[0];
          st_sdw[k].stq      = rs[6:1];
          st_sdw[k].rob_idx  = r_sq[rs[6:1]].rob_idx;
          st_sdw[k].rob_flag = r_sq[rs[6:1]].rob_flag;
          st_sdw[k].data     = next_rng();
        end
        for (int k = 0; k < NST; k++) begin
          logic [63:0] ra, rt, rva;
          ra = next_rng(); rt = next_rng(); rva = next_rng();
          st_ags[k] = '0;
          st_ags[k].v        = ra[0];
          st_ags[k].stq      = ra[6:1];
          st_ags[k].rob_idx  = r_sq[ra[6:1]].rob_idx;
          st_ags[k].rob_flag = r_sq[ra[6:1]].rob_flag;
          // F6: legal Sv39 canonical VA (non-canonical PF preservation tested directly in tests/w5c_lsu_eq)
          st_ags[k].vaddr    = {{25{rva[38]}}, rva[38:0]};
          st_ags[k].func3    = {1'b0, ra[8:7]};
          st_ags[k].sc       = ra[10];
          st_ags[k].dest     = ra[19:11];
          st_s1_v[k]         = rt[0];
          st_s1_stq[k]       = rt[6:1];
          st_tl_miss[k]      = rt[7] && !rt[8] && !rt[9];
          st_tl[k]           = '0;
          st_tl[k].hit       = rt[8] && !rt[9];
          st_tl[k].pf        = rt[9];
          st_tl[k].mmio      = rt[10];
          st_tl[k].paddr     = {rt[42:23], 12'd0};
          if (st_s1_v[k] && (st_tl[k].hit || st_tl[k].pf || st_tl_miss[k])) st_tl_hits++;
        end
        for (int k = 0; k < NST; k++) begin
          logic [11:0] voff_k;
          logic        has_sa, ent_va6, ent_pf;
          has_sa = 1'b0;
          voff_k = r_sq[st_s1_stq[k]].vaddr[11:0];
          for (int j = 0; j < NST; j++) begin
            if (st_ags[j].v && st_ags[j].stq == st_s1_stq[k]) begin
              has_sa = 1'b1;
              voff_k = st_ags[j].vaddr[11:0];
            end
          end
          ent_va6 = r_sq[st_s1_stq[k]].va_v || has_sa;
          ent_pf  = r_sq[st_s1_stq[k]].pf;
          // Real LSU protocol: DTLB only fires on entries with valid VA and not already faulted;
          // STA never re-fires on an already-faulted entry.
          if (r_sq[st_ags[k].stq].pf) st_ags[k].v = 1'b0;
          if (!ent_va6 || ent_pf)     st_s1_v[k]  = 1'b0;
          st_tl[k].paddr[11:0] = voff_k;
        end
      end

      // ---- Drive lp_rawq random inputs (valid ROB age window) ----
      begin
        logic [63:0] r0, r1;
        logic [ROBW-1:0] dec_off;
        logic [RAWQ-1:0] used_slot;
        r0 = next_rng(); r1 = next_rng();
        // Slowly advance ROB head only on flush/reset so existing rawq entries stay in valid ROB window
        rq_flush    = (r0[5:0] == 6'd0);
        rq_mispred  = !rq_flush && (r0[8:6] == 3'd0);
        if (rq_flush) begin
          rob_h_idx = r0[16:9];
          rob_h_flg = r0[17];
        end
        rq_head_idx = rob_h_idx;
        dec_off     = r0[25:18];
        mk_rob(rob_h_idx, rob_h_flg, dec_off, rq_dec_idx, rq_dec_flag);
        rq_head_tag      = r0[32:26];
        rq_unk_any       = r0[33];
        rq_has_older_unk = next_rng();
        rq_mdp_trn_keep  = next_rng();
        rq_pipe_st       = next_rng()[LQ-1:0];
        for (int e = 0; e < LQ; e++) begin
          rq_ldq[e] = '0;
          rq_ldq[e].epoch = next_rng()[EPW-1:0];
        end
        used_slot = '0;
        for (int p = 0; p < NLD; p++) begin
          logic [63:0] rp;
          logic [ROBW-1:0] off, ridx;
          logic rflg;
          rp = next_rng();
          off = rp[ROBW-1:0];
          mk_rob(rob_h_idx, rob_h_flg, off, ridx, rflg);
          rq_pl12[p] = '0;
          rq_pl12[p].v        = rp[8];
          rq_pl12[p].ldq      = LQW'(rp[13:9] % LQW'(LQ));
          rq_pl12[p].epoch    = rq_ldq[rq_pl12[p].ldq].epoch;
          rq_pl12[p].tlb      = rp[15] ? PL12_TLB_HIT : PL12_TLB_MISS;
          rq_pl12[p].mmio     = rp[16];
          rq_pl12[p].lrsc     = rp[17];
          rq_pl12[p].rawq_v   = rp[18];
          rq_pl12[p].rawq_idx = rp[24:19];
          if (rq_pl12[p].rawq_v && r_rawq_o[rq_pl12[p].rawq_idx].v && !used_slot[rq_pl12[p].rawq_idx]) begin
            rq_pl12[p].rob_idx  = r_rawq_o[rq_pl12[p].rawq_idx].rob_idx;
            rq_pl12[p].rob_flag = r_rawq_o[rq_pl12[p].rawq_idx].rob_flag;
            used_slot[rq_pl12[p].rawq_idx] = 1'b1;
          end else begin
            rq_pl12[p].rawq_v   = 1'b0;
            rq_pl12[p].rob_idx  = ridx;
            rq_pl12[p].rob_flag = rflg;
          end
          rq_pl12[p].paddr     = {28'h1000000, rp[28:25]};
          rq_pl12[p].func3     = {1'b0, rp[38:37]};
          rq_pl12[p].snap_idx  = rq_head_tag[SQW-1:0] + rp[44:39];
          rq_pl12[p].snap_flag = rq_head_tag[SQW] ^ (({1'b0, rq_head_tag[SQW-1:0]} + {1'b0, rp[44:39]}) >= 7'd64);
          rq_pl12[p].mdp       = rp[54:46];
          rq_cam_unk[p]        = (rp[56:55] != 2'd0) && d_can_spec[p];
          rq_cam_lo_tag[p]     = rq_head_tag + {4'd0, rp[59:57]};
        end
        for (int k = 0; k < NST; k++) begin
          logic [63:0] rs;
          logic [31:0] pa;
          rs = next_rng();
          rq_sc_v[k]    = rs[0];
          rq_sc_rank[k] = {2'd0, rs[4:1]};
          pa            = {28'h1000000, rs[10:7]};
          rq_sta_chk[k] = '0;
          rq_sta_chk[k].paddr    = pa;
          rq_sta_chk[k].paddr_p1 = pa[31:3] + 29'd1;
          rq_sta_chk[k].paddr_m1 = pa[31:3] - 29'd1;
          rq_sta_chk[k].func3    = {1'b0, rs[20:19]};
          rq_sta_chk[k].mdp      = rs[29:21];
        end
      end

      // ---- Drive lp_wake random inputs ----
      begin
        logic [63:0] r0;
        r0 = next_rng();
        wk_flush      = (r0[4:0] == 5'd0);
        wk_mispred    = !wk_flush && (r0[7:5] == 3'd0);
        wk_dec_idx    = r0[15:8];
        wk_dec_flag   = r0[16];
        wk_retry_busy = r0[20:17];
        wk_wbd_v      = r0[24:21];
        wk_wbd_l2b_ep = r0[28:25];
        wk_wbw_v      = r0[32:29];
        wk_wp_acc     = r0[34:33];
        wk_pipe_st    = next_rng()[LQ-1:0];
        for (int e = 0; e < LQ; e++) begin
          logic [63:0] re;
          re = next_rng();
          wk_ldq[e] = '0;
          wk_ldq[e].pf        = re[0];
          wk_ldq[e].dest_preg = re[PRFW:1];
          wk_ldq[e].rob_idx   = re[17:10];
          wk_ldq[e].rob_flag  = re[18];
          wk_ldq[e].epoch     = re[22:19];
        end
        for (int p = 0; p < NLD; p++) begin
          logic [63:0] rp;
          rp = next_rng();
          wk_l1[p] = '0;
          wk_l1[p].v          = rp[0];
          wk_l1[p].no_l1_spec = rp[1];
          wk_l1[p].replay     = rp[2];
          wk_l1[p].pc8        = rp[10:3];
          wk_l1[p].dest       = rp[19:11];
          wk_l1[p].rob_idx    = rp[27:20];
          wk_l1[p].rob_flag   = rp[28];

          wk_pl12[p] = '0;
          wk_pl12[p].v         = rp[29];
          wk_pl12[p].spec_w    = rp[30];
          wk_pl12[p].ldq       = LQW'(rp[35:31] % LQW'(LQ));
          wk_pl12[p].epoch     = rp[36] ? wk_ldq[wk_pl12[p].ldq].epoch : rp[40:37];
          wk_pl12[p].tlb       = rp[41] ? PL12_TLB_HIT : PL12_TLB_MISS;
          wk_pl12[p].mmio      = rp[42];
          wk_pl12[p].dcblk     = rp[43];
          wk_pl12[p].bloom     = rp[44];
          wk_pl12[p].spec_preg = rp[53:45];
          wk_pl12[p].pc8       = rp[61:54];

          wk_pl2b_idx[p] = LQW'(next_rng()[4:0] % LQW'(LQ));
          wk_wbd_idx[p]  = LQW'(next_rng()[4:0] % LQW'(LQ));
          wk_wbw_idx[p]  = LQW'(next_rng()[4:0] % LQW'(LQ));
        end
        for (int m = 0; m < NWBP; m++) begin
          logic [LQW-1:0] ix;
          ix = LQW'(next_rng()[LQW-1:0] % LQW'(LQ));
          wk_wp_oh[m] = '0;
          wk_wp_oh[m][ix] = 1'b1;
        end
      end

      #1; // settle comb

      // ---- Check 1: lp_stq 100% bit-exact ----
      if (d_trp_v !== r_trp_v || d_d_elig !== r_d_elig || d_sd_acc !== r_sd_acc || d_sa_acc !== r_sa_acc) begin
        $display("FAIL lp_stq scalar cyc=%0d trp=%h/%h elig=%h/%h sd=%h/%h sa=%h/%h",
                 cyc, d_trp_v, r_trp_v, d_d_elig, r_d_elig, d_sd_acc, r_sd_acc, d_sa_acc, r_sa_acc);
        $fatal(1);
      end
      for (int j = 0; j < SQ; j++) begin
        lp_stq_t ds, rs;
        lp_sta_info_t dv, rv;
        ds = d_sq[j]; rs = r_sq[j];
        dv = d_vw[j]; rv = r_vw[j];
        // F6: paddr[11:0] aliases vaddr[11:0] (va_ext_q preserves [63:39] and data_q stays exact even on pf)
        if (!ds.pa_v) ds.paddr[11:0] = rs.paddr[11:0];
        if (!dv.pa_v) dv.paddr[11:0] = rv.paddr[11:0];
        if (ds !== rs || dv !== rv) begin
          $display("FAIL lp_stq[%0d] cyc=%0d sq=%h/%h vw=%h/%h", j, cyc, ds, rs, dv, rv);
          $fatal(1);
        end
      end

      // ---- Check 2: lp_rawq 100% bit-exact (F15: vio_smdp overlays paddr[8:0] when vio==1) ----
      if (d_can_spec !== r_can_spec || d_rawq_v_o !== r_rawq_v_o || d_vio_new !== r_vio_new) begin
        $display("FAIL lp_rawq scalar cyc=%0d can=%h/%h v=%h/%h vio=%h/%h",
                 cyc, d_can_spec, r_can_spec, d_rawq_v_o, r_rawq_v_o, d_vio_new, r_vio_new);
        $fatal(1);
      end
      for (int p = 0; p < NLD; p++) begin
        if (d_rawq_slot[p] !== r_rawq_slot[p]) begin
          $display("FAIL lp_rawq slot[%0d] cyc=%0d %0d/%0d", cyc, p, d_rawq_slot[p], r_rawq_slot[p]);
          $fatal(1);
        end
      end
      for (int r = 0; r < RAWQ; r++) begin
        lp_rawq_t dr, rr;
        dr = d_rawq_o[r]; rr = r_rawq_o[r];
        if (dr.v || rr.v) begin
          if (dr.vio || rr.vio) dr.paddr = rr.paddr;
          else                  dr.vio_smdp = rr.vio_smdp;
          if (dr !== rr) begin
            $display("FAIL lp_rawq ent[%0d] cyc=%0d %h/%h", cyc, r, dr, rr);
            $fatal(1);
          end
        end
      end
      for (int k = 0; k < NST; k++) begin
        if (d_vio_req[k].valid) vio_hits++;
        if (d_vio_req[k] !== r_vio_req[k]) begin
          $display("FAIL lp_rawq vio_req[%0d] cyc=%0d %h/%h", cyc, k, d_vio_req[k], r_vio_req[k]);
          $fatal(1);
        end
      end

      // ---- Check 3: lp_wake W4-6A spec check ----
      if (d_l1_sw !== r_l1_sw) begin
        $display("FAIL lp_wake l1_spec_w cyc=%0d %h/%h", cyc, d_l1_sw, r_l1_sw);
        $fatal(1);
      end
      for (int p = 0; p < NLD; p++) begin
        logic l2a_alive_p, l2_sw_base, l2b_nz, exp_l2_sw_w;
        logic [PRFW-1:0] l2a_preg, l2b_preg;
        l2a_preg    = wk_ldq[wk_pl12[p].ldq].dest_preg;
        l2b_preg    = wk_ldq[wk_pl2b_idx[p]].dest_preg;
        l2b_nz      = (l2b_preg != '0);
        l2a_alive_p = wk_pl12[p].v && wk_pipe_st[wk_pl12[p].ldq] &&
                      (wk_pl12[p].epoch == wk_ldq[wk_pl12[p].ldq].epoch);
        l2_sw_base  = !wk_pl12[p].spec_w && l2a_alive_p &&
                      (wk_pl12[p].tlb == PL12_TLB_HIT) && !wk_pl12[p].mmio &&
                      !wk_pl12[p].dcblk && !wk_pl12[p].bloom && (l2a_preg != '0);
        exp_l2_sw_w = l2_sw_base && !wk_flush &&
                      !(wk_mispred && ttg_rob_younger(wk_ldq[wk_pl12[p].ldq].rob_idx,
                                                      wk_ldq[wk_pl12[p].ldq].rob_flag,
                                                      wk_dec_idx, wk_dec_flag));
        if (l2_sw_base && wk_wbd_l2b_ep[p] && l2b_nz) wk_coll_hits++;
        if (d_l2_sw[p] !== exp_l2_sw_w) begin
          $display("FAIL lp_wake l2_spec_w[%0d] cyc=%0d got=%b exp=%b", cyc, p, d_l2_sw[p], exp_l2_sw_w);
          $fatal(1);
        end
        if (d_wk_v[2*NLD + p] !== (l2_sw_base || (wk_wbd_l2b_ep[p] && l2b_nz)) ||
            d_wk_preg[2*NLD + p] !== (l2_sw_base ? l2a_preg : l2b_preg)) begin
          $display("FAIL lp_wake port2[%0d] cyc=%0d v=%b preg=%0d", cyc, p, d_wk_v[2*NLD+p], d_wk_preg[2*NLD+p]);
          $fatal(1);
        end
        if (!wk_flush && !wk_mispred) begin
          if (d_wk_v[p] !== r_wk_v[p] || d_wk_preg[p] !== r_wk_preg[p]) begin
            $display("FAIL lp_wake L1[%0d] cyc=%0d", cyc, p);
            $fatal(1);
          end
        end
      end
      if (!wk_flush && !wk_mispred) begin
        for (int m = 0; m < NWBP; m++) begin
          if (d_wk_v[3*NLD + m] !== r_wk_v[3*NLD + m] || d_wk_preg[3*NLD + m] !== r_wk_preg[3*NLD + m]) begin
            $display("FAIL lp_wake WBP[%0d] cyc=%0d", cyc, m);
            $fatal(1);
          end
        end
      end

      @(posedge clk);
    end

    $display("PASS w4c_lsu_eq: %0d cycles, 0 mismatches (st_tl_hits=%0d vio_hits=%0d wk_coll_hits=%0d)",
             NVEC, st_tl_hits, vio_hits, wk_coll_hits);
    $finish;
  end
endmodule

`default_nettype wire
