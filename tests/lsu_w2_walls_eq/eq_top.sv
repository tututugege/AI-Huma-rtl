// Side-by-side equivalence + directed boundary test for Wave2-B LSU walls:
//   1. lp_cam  vs main@19498a2 ref_lp_cam  (0-cycle: zero-adder byte-mask overlap + 6-level binary merge tree)
//   2. lp_rawq vs main@19498a2 ref_lp_rawq (0-cycle: pure-FF pre_wr payload mux + decoupled 1-bit cam_unk valid)
//   3. lp_stq  vs P1-1 spec    ref_lp_stq  (deferred same-cycle rsp_ok fill-wake + factored fill_v + pure-FF rw_dec_val)
`default_nettype none

module eq_top;
  import ttg_cfg_pkg::*;
  import lp_pkg::*;
  import memcpu_pkg::REPLAY_HIT, memcpu_pkg::REPLAY_CONFLICT, memcpu_pkg::REPLAY_MSHR_HIT, memcpu_pkg::REPLAY_MSHR_FULL;

  parameter int NVEC = 100000;

  logic clk;
  logic rst_n;
  initial begin
    clk = 1'b0;
    forever #5 clk = ~clk;
  end

  // ------------------------------------------------------------------
  // 1. lp_cam (combinational) DUT vs REF
  // ------------------------------------------------------------------
  logic [11:0]      cam_voff;
  logic [2:0]       cam_func3;
  logic [31:0]      cam_paddr;
  logic [28:0]      cam_paddr_p1, cam_paddr_m1;
  logic [SQW-1:0]   cam_snap_idx, cam_head;
  logic             cam_snap_flag, cam_head_flag;
  logic [SQ-1:0]    cam_head_ge_q, cam_alive_w;
  lp_stq_t          cam_sq [SQ];
  logic             cam_spec_ok, cam_ld_ss_v;
  logic [SSIDW-1:0] cam_ld_ssid;

  logic             dut_cand_v, ref_cand_v;
  logic [SQW-1:0]   dut_cand,   ref_cand;
  logic             dut_unk,    ref_unk;
  logic             dut_mdp,    ref_mdp;
  logic [SQW:0]     dut_lo_tag, ref_lo_tag;

  lp_cam u_dut_cam (
    .voff(cam_voff), .func3(cam_func3), .paddr(cam_paddr),
    .paddr_p1(cam_paddr_p1), .paddr_m1(cam_paddr_m1),
    .snap_idx(cam_snap_idx), .snap_flag(cam_snap_flag),
    .head(cam_head), .head_ge_q(cam_head_ge_q), .head_flag(cam_head_flag),
    .alive_w(cam_alive_w), .sq(cam_sq),
    .spec_ok(cam_spec_ok), .ld_ss_v(cam_ld_ss_v), .ld_ssid(cam_ld_ssid),
    .cand_v(dut_cand_v), .cand(dut_cand), .unk(dut_unk), .mdp_blk(dut_mdp), .lo_tag(dut_lo_tag)
  );
  ref_lp_cam u_ref_cam (
    .voff(cam_voff), .func3(cam_func3), .paddr(cam_paddr),
    .paddr_p1(cam_paddr_p1), .paddr_m1(cam_paddr_m1),
    .snap_idx(cam_snap_idx), .snap_flag(cam_snap_flag),
    .head(cam_head), .head_ge_q(cam_head_ge_q), .head_flag(cam_head_flag),
    .alive_w(cam_alive_w), .sq(cam_sq),
    .spec_ok(cam_spec_ok), .ld_ss_v(cam_ld_ss_v), .ld_ssid(cam_ld_ssid),
    .cand_v(ref_cand_v), .cand(ref_cand), .unk(ref_unk), .mdp_blk(ref_mdp), .lo_tag(ref_lo_tag)
  );

  // ------------------------------------------------------------------
  // 2. lp_rawq (sequential) DUT vs REF
  // ------------------------------------------------------------------
  logic             rq_flush, rq_mispred, rq_dec_rob_flag, rq_unk_any;
  logic [ROBW-1:0]  rq_dec_rob_idx, rq_rb_head_rob_idx;
  logic [SQW:0]     rq_head_tag;
  logic [SQ-1:0]    rq_has_older_unk;
  logic [NST-1:0]   rq_sc_v;
  logic [SQW-1:0]   rq_sc_rank [NST];
  lp_sta_chk_t      rq_sta_chk_q [NST];
  lp_pl12_t         rq_pl12 [NLD];
  logic [LQ-1:0]    rq_pipe_st;
  lp_ldq_t          rq_ldq_q [LQ];
  logic [NLD-1:0]   rq_cam_unk;
  logic [SQW:0]     rq_cam_lo_tag [NLD];
  logic [RAWQ-1:0]  rq_mdp_trn_keep;

  logic [NLD-1:0]   dut_can_spec, ref_can_spec;
  logic [RAWQW-1:0] dut_slot [NLD], ref_slot [NLD];
  lp_rawq_t         dut_rawq [RAWQ], ref_rawq [RAWQ];
  logic [RAWQ-1:0]  dut_rawq_v, ref_rawq_v, dut_vio_new, ref_vio_new;
  lp_vio_req_t      dut_vio_req [NST], ref_vio_req [NST];

  lp_rawq u_dut_rawq (
    .clk(clk), .rst_n(rst_n), .flush(rq_flush), .mispred(rq_mispred),
    .dec_rob_idx(rq_dec_rob_idx), .dec_rob_flag(rq_dec_rob_flag), .rb_head_rob_idx(rq_rb_head_rob_idx),
    .head_tag(rq_head_tag), .unk_any(rq_unk_any), .has_older_unk(rq_has_older_unk),
    .sc_v(rq_sc_v), .sc_rank(rq_sc_rank), .sta_chk_q(rq_sta_chk_q),
    .pl12(rq_pl12), .pipe_st(rq_pipe_st), .ldq_q(rq_ldq_q),
    .cam_unk(rq_cam_unk), .cam_lo_tag(rq_cam_lo_tag), .mdp_trn_keep(rq_mdp_trn_keep),
    .can_spec(dut_can_spec), .l2a_rawq_slot(dut_slot),
    .rawq_o(dut_rawq), .rawq_v_o(dut_rawq_v), .vio_new(dut_vio_new), .vio_req(dut_vio_req)
  );
  ref_lp_rawq u_ref_rawq (
    .clk(clk), .rst_n(rst_n), .flush(rq_flush), .mispred(rq_mispred),
    .dec_rob_idx(rq_dec_rob_idx), .dec_rob_flag(rq_dec_rob_flag), .rb_head_rob_idx(rq_rb_head_rob_idx),
    .head_tag(rq_head_tag), .unk_any(rq_unk_any), .has_older_unk(rq_has_older_unk),
    .sc_v(rq_sc_v), .sc_rank(rq_sc_rank), .sta_chk_q(rq_sta_chk_q),
    .pl12(rq_pl12), .pipe_st(rq_pipe_st), .ldq_q(rq_ldq_q),
    .cam_unk(rq_cam_unk), .cam_lo_tag(rq_cam_lo_tag), .mdp_trn_keep(rq_mdp_trn_keep),
    .can_spec(ref_can_spec), .l2a_rawq_slot(ref_slot),
    .rawq_o(ref_rawq), .rawq_v_o(ref_rawq_v), .vio_new(ref_vio_new), .vio_req(ref_vio_req)
  );

  // ------------------------------------------------------------------
  // 3. lp_stq + lp_stq_ent (sequential) DUT vs REF
  // ------------------------------------------------------------------
  logic                 st_rb_flush, st_mm_done, st_fill_v, st_rsv_valid;
  logic [SQ-1:0]        st_head_ge_q, st_win4, st_win13, st_cm_go;
  logic [SQW-1:0]       st_mm_idx;
  logic [NST-1:0]       st_dcs_valid;
  logic [31:0]          st_dcs_req_id [NST];
  logic [1:0]           st_dcs_replay [NST];
  logic [LINEW-1:0]     st_fill_line;
  logic [SQ-1:0]        st_wb_go_s, st_sc_go;
  logic [31:0]          st_rsv_addr;
  lp_std_t              st_sdw [NSD];
  lp_agu_st_t           st_ags [NST];
  logic [NST-1:0]       st_s1_v, st_tl_s_miss;
  logic [SQW-1:0]       st_s1_stq [NST];
  lp_tl_t               st_tl_s [NST];
  logic [SQ-1:0]        st_al_v;
  logic [SQ*NDIS_ST-1:0] st_al_slot;
  lp_dis_st_t           st_dis_st [NDIS_ST];
  logic [SQ-1:0]        st_dr_pick, st_dr_fol, st_wb_mark, st_dr_mmio, st_srp_take;
  logic [SQW-1:0]       st_dr_ml [SQ];

  lp_stq_t              dut_sq [SQ], ref_sq [SQ];
  lp_sta_info_t         dut_vw [SQ], ref_vw [SQ];
  logic [SQ-1:0]        dut_trp, ref_trp, dut_delig, ref_delig, dut_drdy, ref_drdy;
  logic [SQ-1:0]        dut_wbi, ref_wbi, dut_sdacc, ref_sdacc;
  logic [NST-1:0]       dut_saacc, ref_saacc;

  lp_stq u_dut_stq (
    .clk(clk), .rst_n(rst_n), .rb_flush(st_rb_flush), .head_ge_q(st_head_ge_q),
    .win4(st_win4), .win13(st_win13), .cm_go(st_cm_go),
    .mm_done(st_mm_done), .mm_idx(st_mm_idx),
    .dcs_valid(st_dcs_valid), .dcs_req_id(st_dcs_req_id), .dcs_replay(st_dcs_replay),
    .fill_v(st_fill_v), .fill_line(st_fill_line),
    .wb_go_s(st_wb_go_s), .sc_go(st_sc_go), .rsv_valid(st_rsv_valid), .rsv_addr(st_rsv_addr),
    .sdw(st_sdw), .ags(st_ags), .s1_v(st_s1_v), .s1_stq(st_s1_stq),
    .tl_s_miss(st_tl_s_miss), .tl_s(st_tl_s),
    .al_v(st_al_v), .al_slot(st_al_slot), .dis_st(st_dis_st),
    .dr_pick(st_dr_pick), .dr_fol(st_dr_fol), .wb_mark(st_wb_mark), .dr_ml(st_dr_ml),
    .dr_mmio(st_dr_mmio), .srp_take(st_srp_take),
    .sq(dut_sq), .vw(dut_vw), .trp_v(dut_trp), .d_elig(dut_delig), .d_rdy(dut_drdy),
    .wbi_v(dut_wbi), .sd_acc(dut_sdacc), .sa_acc(dut_saacc)
  );
  ref_lp_stq u_ref_stq (
    .clk(clk), .rst_n(rst_n), .rb_flush(st_rb_flush), .head_ge_q(st_head_ge_q),
    .win4(st_win4), .win13(st_win13), .cm_go(st_cm_go),
    .mm_done(st_mm_done), .mm_idx(st_mm_idx),
    .dcs_valid(st_dcs_valid), .dcs_req_id(st_dcs_req_id), .dcs_replay(st_dcs_replay),
    .fill_v(st_fill_v), .fill_line(st_fill_line),
    .wb_go_s(st_wb_go_s), .sc_go(st_sc_go), .rsv_valid(st_rsv_valid), .rsv_addr(st_rsv_addr),
    .sdw(st_sdw), .ags(st_ags), .s1_v(st_s1_v), .s1_stq(st_s1_stq),
    .tl_s_miss(st_tl_s_miss), .tl_s(st_tl_s),
    .al_v(st_al_v), .al_slot(st_al_slot), .dis_st(st_dis_st),
    .dr_pick(st_dr_pick), .dr_fol(st_dr_fol), .wb_mark(st_wb_mark), .dr_ml(st_dr_ml),
    .dr_mmio(st_dr_mmio), .srp_take(st_srp_take),
    .sq(ref_sq), .vw(ref_vw), .trp_v(ref_trp), .d_elig(ref_delig), .d_rdy(ref_drdy),
    .wbi_v(ref_wbi), .sd_acc(ref_sdacc), .sa_acc(ref_saacc)
  );

  // Deterministic PRNG (xorshift64*)
  logic [63:0] rng = 64'hCAFE_BABE_1234_5678;
  function automatic logic [63:0] next_rng();
    logic [63:0] x;
    x = rng;
    x ^= x >> 12;
    x ^= x << 25;
    x ^= x >> 27;
    rng = x;
    return x * 64'h2545_F491_4F6C_DD1D;
  endfunction

  task automatic clear_inputs();
    cam_voff = '0; cam_func3 = '0; cam_paddr = '0; cam_paddr_p1 = 29'd1; cam_paddr_m1 = 29'h1FFF_FFFF;
    cam_snap_idx = '0; cam_snap_flag = '0; cam_head = '0; cam_head_flag = '0;
    cam_head_ge_q = '1; cam_alive_w = '0; cam_spec_ok = '0; cam_ld_ss_v = '0; cam_ld_ssid = '0;
    for (int j = 0; j < SQ; j++) cam_sq[j] = '0;

    rq_flush = 1'b0; rq_mispred = 1'b0; rq_dec_rob_idx = '0; rq_dec_rob_flag = 1'b0; rq_rb_head_rob_idx = '0;
    rq_head_tag = '0; rq_unk_any = 1'b0; rq_has_older_unk = '0; rq_sc_v = '0;
    for (int k = 0; k < NST; k++) begin rq_sc_rank[k] = '0; rq_sta_chk_q[k] = '0; end
    for (int p = 0; p < NLD; p++) begin rq_pl12[p] = '0; rq_cam_unk[p] = 1'b0; rq_cam_lo_tag[p] = '0; end
    rq_pipe_st = '0;
    for (int l = 0; l < LQ; l++) rq_ldq_q[l] = '0;
    rq_mdp_trn_keep = '0;

    st_rb_flush = 1'b0; st_head_ge_q = '1; st_win4 = '0; st_win13 = '0; st_cm_go = '0;
    st_mm_done = 1'b0; st_mm_idx = '0; st_dcs_valid = '0; st_fill_v = 1'b0; st_fill_line = '0;
    st_wb_go_s = '0; st_sc_go = '0; st_rsv_valid = 1'b0; st_rsv_addr = '0;
    for (int k = 0; k < NST; k++) begin
      st_dcs_req_id[k] = '0; st_dcs_replay[k] = '0; st_ags[k] = '0;
      st_s1_v[k] = 1'b0; st_s1_stq[k] = '0; st_tl_s_miss[k] = 1'b0; st_tl_s[k] = '0;
    end
    for (int k = 0; k < NSD; k++) st_sdw[k] = '0;
    st_al_v = '0; st_al_slot = '0;
    for (int i = 0; i < NDIS_ST; i++) st_dis_st[i] = '0;
    st_dr_pick = '0; st_dr_fol = '0; st_wb_mark = '0; st_dr_mmio = '0; st_srp_take = '0;
    for (int j = 0; j < SQ; j++) st_dr_ml[j] = '0;
  endtask

  int cam_hits = 0, cam_unks = 0, rawq_allocs = 0, rawq_reuses = 0, stq_same_cyc_col = 0;

  initial begin
    clear_inputs();
    rst_n = 1'b0;
    repeat (4) @(posedge clk);
    // Initialize all 64 STQ entries via al_v so random power-up X-init is cleared on all valid entries
    @(negedge clk);
    rst_n = 1'b1;
    st_al_v = '1;
    @(posedge clk);
    @(negedge clk);
    st_al_v = '0;

    // ---- Directed P1-1 test: same-cycle dcs_replay=MSHR_FULL + fill_v must NOT wake on same cycle ----
    st_cm_go[5] = 1'b1;
    st_dr_pick[5] = 1'b1;
    @(posedge clk);
    @(negedge clk);
    st_cm_go = '0; st_dr_pick = '0;
    // Now entry 5 has cmt=1, iss=1. Fire dcs_replay=MSHR_FULL AND fill_v in same cycle!
    st_win4[5] = 1'b1; st_win13[5] = 1'b1;
    st_dcs_valid[0] = 1'b1; st_dcs_req_id[0] = 32'd5; st_dcs_replay[0] = REPLAY_MSHR_FULL;
    st_fill_v = 1'b1;
    @(posedge clk);
    #1;
    if (dut_sq[5].rwait !== RWW'(LSU_REPLAY_WAIT_CYCLES)) begin
      $display("FAIL directed P1-1: expected rwait=%0d after same-cycle MSHR_FULL+fill_v, got %0d",
               LSU_REPLAY_WAIT_CYCLES, dut_sq[5].rwait);
      $fatal(1);
    end
    @(negedge clk);
    // Next cycle: fill_v wakes entry 5 (now !iss && rtype==MSHR_FULL) -> rwait becomes 0
    st_dcs_valid = '0;
    st_fill_v = 1'b1;
    @(posedge clk);
    #1;
    if (dut_sq[5].rwait !== RWW'(0)) begin
      $display("FAIL directed P1-1 next-cycle wake: expected rwait=0, got %0d", dut_sq[5].rwait);
      $fatal(1);
    end
    @(negedge clk);
    clear_inputs();

    // ---- Randomized side-by-side equivalence loop ----
    for (int cyc = 0; cyc < NVEC; cyc++) begin
      logic [63:0] r0, r1, r2, r3;
      logic [31:0] base_pa;
      int          head_i;

      r0 = next_rng(); r1 = next_rng(); r2 = next_rng(); r3 = next_rng();

      // --- 1. Drive lp_cam with rich edge cases (4KB page wrap, 0/max PA, near-miss byte offsets) ---
      base_pa = {r0[31:12], (cyc % 16 == 0) ? 9'h000 : ((cyc % 16 == 1) ? 9'h1FF : r0[11:3]), r0[2:0]};
      if (cyc % 64 == 2) base_pa = {29'd0, r0[2:0]};
      if (cyc % 64 == 3) base_pa = {29'h1FFF_FFFF, r0[2:0]};
      cam_paddr    = base_pa;
      cam_voff     = base_pa[11:0];
      cam_paddr_p1 = base_pa[31:3] + 29'd1;
      cam_paddr_m1 = base_pa[31:3] - 29'd1;
      cam_func3    = r0[34:32];
      cam_head     = (cyc % 16 == 4) ? 6'd0 : ((cyc % 16 == 5) ? 6'd63 : r0[40:35]);
      cam_head_flag = r0[41];
      cam_snap_idx  = r0[47:42];
      cam_snap_flag = r0[48];
      cam_spec_ok   = r0[49];
      cam_ld_ss_v   = r0[50];
      cam_ld_ssid   = r0[55:51];
      for (int j = 0; j < SQ; j++) cam_head_ge_q[j] = (SQW'(j) >= cam_head);
      cam_alive_w = r1;
      for (int j = 0; j < SQ; j++) begin
        logic [63:0] rs;
        rs = next_rng();
        cam_sq[j]          = '0;
        cam_sq[j].suppress = (rs[2:0] == 3'd0);
        cam_sq[j].va_v     = (rs[5:3] != 3'd0);
        cam_sq[j].pa_v     = cam_sq[j].va_v && rs[6];
        cam_sq[j].ss_v     = rs[7];
        cam_sq[j].ssid     = rs[12:8];
        cam_sq[j].func3    = rs[15:13];
        // Bias ~25% of stores near load paddr/voff to exercise eq0 / +1 / -1 overlap heavily
        if (rs[17:16] == 2'd0) begin
          logic signed [4:0] delta;
          delta = $signed(rs[22:18]) - 5'sd16;
          cam_sq[j].paddr = base_pa + 32'(delta);
          cam_sq[j].vaddr = {32'd0, base_pa[31:12], 12'(base_pa[11:0] + 12'(delta))};
        end else begin
          cam_sq[j].paddr = rs[55:24];
          cam_sq[j].vaddr = {32'd0, rs[55:36], rs[35:24]};
        end
      end

      // --- 2. Drive lp_rawq with legal multi-port invariants ---
      rq_flush           = (r2[5:0] == 6'd0);
      rq_mispred         = (r2[10:6] == 5'd0);
      rq_dec_rob_idx     = r2[18:11];
      rq_dec_rob_flag    = r2[19];
      rq_rb_head_rob_idx = r2[27:20];
      rq_head_tag        = r2[34:28];
      rq_unk_any         = r2[35];
      rq_has_older_unk   = next_rng();
      rq_mdp_trn_keep    = next_rng();
      rq_pipe_st         = next_rng()[LQ-1:0];
      for (int l = 0; l < LQ; l++) begin
        rq_ldq_q[l] = '0;
        rq_ldq_q[l].epoch = r3[3:0] ^ EPW'(l);
      end
      for (int k = 0; k < NST; k++) begin
        logic [63:0] rk;
        rk = next_rng();
        rq_sc_v[k]               = rk[0];
        rq_sc_rank[k]            = rk[6:1];
        rq_sta_chk_q[k]          = '0;
        rq_sta_chk_q[k].paddr    = {20'h80000, rk[18:7]};
        rq_sta_chk_q[k].paddr_p1 = rq_sta_chk_q[k].paddr[31:3] + 29'd1;
        rq_sta_chk_q[k].paddr_m1 = rq_sta_chk_q[k].paddr[31:3] - 29'd1;
        rq_sta_chk_q[k].func3    = rk[21:19];
        rq_sta_chk_q[k].mdp      = rk[30:22];
      end
      for (int p = 0; p < NLD; p++) begin
        logic [63:0] rp;
        int          reuse_slot;
        rp = next_rng();
        rq_pl12[p]           = '0;
        rq_pl12[p].v         = rp[0];
        // Distinct ldq per port p so live ports have distinct ROB tags (real hardware invariant)
        rq_pl12[p].ldq       = LQW'(p * 5 + int'(rp[2:1]));
        rq_pl12[p].epoch     = rp[3] ? rq_ldq_q[rq_pl12[p].ldq].epoch : (rq_ldq_q[rq_pl12[p].ldq].epoch + 4'd1);
        rq_pl12[p].tlb       = (rp[5:4] == 2'd3) ? PL12_TLB_MISS : PL12_TLB_HIT;
        rq_pl12[p].mmio      = (rp[8:6] == 3'd0);
        rq_pl12[p].lrsc      = (rp[11:9] == 3'd0);
        rq_pl12[p].paddr     = {20'h80000, rp[23:12]};
        rq_pl12[p].func3     = rp[26:24];
        rq_pl12[p].snap_idx  = rp[32:27];
        rq_pl12[p].snap_flag = rp[33];
        rq_pl12[p].mdp       = rp[42:34];
        // Ensure distinct (rob_idx, rob_flag) per port, or reuse a distinct valid slot in partition p*16..p*16+15
        reuse_slot = p * 16 + int'(rp[46:43]);
        if (rp[47] && dut_rawq_v[reuse_slot]) begin
          rq_pl12[p].rawq_v   = 1'b1;
          rq_pl12[p].rawq_idx = RAWQW'(reuse_slot);
          rq_pl12[p].rob_idx  = dut_rawq[reuse_slot].rob_idx;
          rq_pl12[p].rob_flag = dut_rawq[reuse_slot].rob_flag;
          rawq_reuses++;
        end else begin
          rq_pl12[p].rawq_v   = 1'b0;
          rq_pl12[p].rawq_idx = '0;
          rq_pl12[p].rob_idx  = {rp[53:48], 2'(p)};
          rq_pl12[p].rob_flag = rp[54];
        end
        rq_cam_unk[p]    = rp[55];
        rq_cam_lo_tag[p] = rp[62:56];
        if (rq_pl12[p].v && rq_cam_unk[p]) rawq_allocs++;
      end

      // --- 3. Drive lp_stq with heavy concurrent store_resps + mshr_fill + drain + commit ---
      head_i = int'(r3[9:4]);
      for (int j = 0; j < SQ; j++) st_head_ge_q[j] = (j >= head_i);
      st_rb_flush  = (r3[14:10] == 5'd0);
      st_win4      = next_rng();
      st_win13     = st_win4;
      st_cm_go     = next_rng() & next_rng();
      st_mm_done   = r3[15];
      st_mm_idx    = r3[21:16];
      st_fill_v    = r3[22];
      st_fill_line = {20'h80000, r3[28:23]};
      st_wb_go_s   = next_rng() & next_rng();
      st_sc_go     = next_rng() & next_rng() & next_rng();
      st_rsv_valid = r3[29];
      st_rsv_addr  = {20'h80000, r3[41:30]};
      st_al_v      = '0;
      st_al_slot   = '0;
      // Pick up to 2 random entries to allocate (avoiding overlapping same-cycle al_v with active ops)
      if (r3[42]) begin
        int a0;
        a0 = int'(r3[48:43]);
        st_al_v[a0] = 1'b1;
        st_al_slot[a0 * NDIS_ST + 0] = 1'b1;
        st_dis_st[0].rob_idx  = r3[56:49];
        st_dis_st[0].rob_flag = r3[57];
        st_dis_st[0].func3    = r3[60:58];
      end
      for (int k = 0; k < NST; k++) begin
        logic [63:0] rs;
        rs = next_rng();
        st_dcs_valid[k]  = rs[0];
        st_dcs_req_id[k] = {26'd0, rs[6:1]};
        st_dcs_replay[k] = rs[8:7];
        if (st_dcs_valid[k] && st_fill_v) stq_same_cyc_col++;
        st_s1_v[k]       = rs[9];
        st_s1_stq[k]     = rs[15:10];
        st_tl_s_miss[k]  = rs[16];
        st_tl_s[k].hit   = !rs[16] && rs[17];
        st_tl_s[k].pf    = !rs[16] && !rs[17] && rs[18];
        st_tl_s[k].paddr = {20'h80000, rs[30:19]};
        st_tl_s[k].mmio  = (rs[33:31] == 3'd0);
        st_ags[k]        = '0;
        st_ags[k].v      = rs[34];
        st_ags[k].stq    = rs[40:35];
        st_ags[k].rob_idx  = dut_sq[rs[40:35]].rob_idx;
        st_ags[k].rob_flag = dut_sq[rs[40:35]].rob_flag;
        st_ags[k].vaddr    = {32'd0, 20'h80000, rs[52:41]};
        st_ags[k].func3    = rs[55:53];
        st_ags[k].sc       = rs[56];
      end
      for (int k = 0; k < NSD; k++) begin
        logic [63:0] rd;
        rd = next_rng();
        st_sdw[k]          = '0;
        st_sdw[k].v        = rd[0];
        st_sdw[k].stq      = rd[6:1];
        st_sdw[k].rob_idx  = dut_sq[rd[6:1]].rob_idx;
        st_sdw[k].rob_flag = dut_sq[rd[6:1]].rob_flag;
        st_sdw[k].data     = next_rng();
      end
      st_dr_pick  = next_rng() & next_rng() & ~st_al_v;
      st_dr_fol   = next_rng() & st_dr_pick;
      st_wb_mark  = next_rng() & next_rng();
      st_dr_mmio  = next_rng() & next_rng() & next_rng() & ~st_al_v;
      st_srp_take = next_rng() & next_rng();
      for (int j = 0; j < SQ; j++) st_dr_ml[j] = SQW'((j + 63) & 63);

      // Check combinational outputs BEFORE posedge
      #1;
      if (dut_cand_v) cam_hits++;
      if (dut_unk)    cam_unks++;
      if (dut_cand_v !== ref_cand_v ||
          (dut_cand_v && dut_cand !== ref_cand) ||
          dut_unk !== ref_unk ||
          dut_mdp !== ref_mdp ||
          dut_lo_tag !== ref_lo_tag) begin
        $display("FAIL cyc=%0d lp_cam mismatch: cand_v=%b/%b cand=%0d/%0d unk=%b/%b mdp=%b/%b lo_tag=%h/%h",
                 cyc, dut_cand_v, ref_cand_v, dut_cand, ref_cand, dut_unk, ref_unk,
                 dut_mdp, ref_mdp, dut_lo_tag, ref_lo_tag);
        $fatal(1);
      end
      if (dut_can_spec !== ref_can_spec || dut_vio_new !== ref_vio_new ||
          dut_rawq_v !== ref_rawq_v) begin
        $display("FAIL cyc=%0d lp_rawq comb mismatch: can_spec=%b/%b vio_new=%h/%h rawq_v=%h/%h",
                 cyc, dut_can_spec, ref_can_spec, dut_vio_new, ref_vio_new, dut_rawq_v, ref_rawq_v);
        $fatal(1);
      end
      for (int p = 0; p < NLD; p++) begin
        if (dut_slot[p] !== ref_slot[p]) begin
          $display("FAIL cyc=%0d lp_rawq l2a_rawq_slot[%0d] mismatch: %0d vs %0d", cyc, p, dut_slot[p], ref_slot[p]);
          $fatal(1);
        end
      end
      for (int k = 0; k < NST; k++) begin
        if (dut_vio_req[k].valid !== ref_vio_req[k].valid ||
            (dut_vio_req[k].valid && (dut_vio_req[k].rob_idx !== ref_vio_req[k].rob_idx ||
                                      dut_vio_req[k].rob_flag !== ref_vio_req[k].rob_flag))) begin
          $display("FAIL cyc=%0d lp_rawq vio_req[%0d] mismatch", cyc, k);
          $fatal(1);
        end
      end
      if (dut_trp !== ref_trp || dut_delig !== ref_delig || dut_drdy !== ref_drdy ||
          dut_wbi !== ref_wbi || dut_sdacc !== ref_sdacc || dut_saacc !== ref_saacc) begin
        $display("FAIL cyc=%0d lp_stq comb mismatch: trp=%h/%h delig=%h/%h drdy=%h/%h wbi=%h/%h sd=%h/%h sa=%b/%b",
                 cyc, dut_trp, ref_trp, dut_delig, ref_delig, dut_drdy, ref_drdy,
                 dut_wbi, ref_wbi, dut_sdacc, ref_sdacc, dut_saacc, ref_saacc);
        $fatal(1);
      end

      // Clock edge & check registered state
      @(posedge clk);
      #1;
      if (dut_rawq_v !== ref_rawq_v) begin
        $display("FAIL cyc=%0d lp_rawq post-clk rawq_v mismatch: %h vs %h", cyc, dut_rawq_v, ref_rawq_v);
        $fatal(1);
      end
      for (int r = 0; r < RAWQ; r++) begin
        if (dut_rawq_v[r] && ($bits(lp_rawq_t)'(dut_rawq[r]) !== $bits(lp_rawq_t)'(ref_rawq[r]))) begin
          $display("FAIL cyc=%0d lp_rawq[%0d] valid entry mismatch: dut=%h ref=%h",
                   cyc, r, $bits(lp_rawq_t)'(dut_rawq[r]), $bits(lp_rawq_t)'(ref_rawq[r]));
          $fatal(1);
        end
      end
      for (int j = 0; j < SQ; j++) begin
        if ($bits(lp_stq_t)'(dut_sq[j]) !== $bits(lp_stq_t)'(ref_sq[j])) begin
          $display("FAIL cyc=%0d lp_stq.sq[%0d] mismatch: dut.rwait=%0d ref.rwait=%0d dut=%h ref=%h",
                   cyc, j, dut_sq[j].rwait, ref_sq[j].rwait,
                   $bits(lp_stq_t)'(dut_sq[j]), $bits(lp_stq_t)'(ref_sq[j]));
          $fatal(1);
        end
        if ($bits(lp_sta_info_t)'(dut_vw[j]) !== $bits(lp_sta_info_t)'(ref_vw[j])) begin
          $display("FAIL cyc=%0d lp_stq.vw[%0d] mismatch", cyc, j);
          $fatal(1);
        end
      end
      @(negedge clk);
    end

    $display("PASS lsu_w2_walls_eq: %0d cycles (cam_hits=%0d cam_unks=%0d rawq_allocs=%0d rawq_reuses=%0d stq_col=%0d)",
             NVEC, cam_hits, cam_unks, rawq_allocs, rawq_reuses, stq_same_cyc_col);
    $finish;
  end

endmodule

`default_nettype wire
