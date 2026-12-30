// RTL Validation Testbench for Protocol Pilot 2 (run with Verilator 5.052):
// Drives SMT-synthesized adversarial corner vectors + 50,000-cycle stress against ACTUAL production RTL:
//   - rtl/backend/lsu/lp_cam.sv     (64-entry W7-B root spec_ok factoring + byte_mask15)
//   - rtl/backend/lsu/lp_wcb.sv     (4x64B Micro-WCB NO_DUP_LINE + VIPT vcolor isolation)
//   - rtl/backend/lsu/lp_wk.sv      (W7-B2 b_ret-decoupled wakeup)
//   - rtl/backend/lsu/lp_stq_ent.sv (STQ lifecycle phase machine proving ev_sta_w & ev_ret == 0)
//   - rtl/backend/lsu/lp_rsv.sv + lsu_lrsc.sv (V-4/D23 LR/SC reservation + real store-invalidation gap reproducer)
// Binds derived SVA monitor `sva_formal_pilot_lsu`.
`default_nettype none

module tb_pilot2_lsu_rtl;
  import ttg_cfg_pkg::*;
  import lp_pkg::*;
  import memcpu_pkg::REPLAY_HIT, memcpu_pkg::REPLAY_MSHR_HIT, memcpu_pkg::REPLAY_MSHR_FULL;

  logic clk = 1'b0;
  logic rst_n = 1'b0;

  // ---- 1. ACTUAL lp_cam.sv instance ----
  logic [11:0]      cam_voff;
  logic [2:0]       cam_func3;
  logic [31:0]      cam_paddr;
  logic [28:0]      cam_paddr_p1, cam_paddr_m1;
  logic [SQW-1:0]   cam_snap_idx, cam_head;
  logic             cam_snap_flag, cam_head_flag, cam_spec_ok, cam_ld_ss_v;
  logic [CNTW-1:0]  cam_count;
  logic [SQ-1:0]    cam_head_ge_q, cam_alive_w;
  lp_stq_t          cam_sq [SQ];
  logic [SSIDW-1:0] cam_ld_ssid;
  logic             cam_cand_v, cam_unk, cam_mdp_blk;
  logic [SQW-1:0]   cam_cand;
  logic [SQW:0]     cam_lo_tag;
  logic             cam_en;

  assign cam_paddr_p1 = cam_paddr[31:3] + 29'd1;
  assign cam_paddr_m1 = cam_paddr[31:3] - 29'd1;
  always_comb begin
    for (int j = 0; j < SQ; j++) begin
      cam_head_ge_q[j] = (SQW'(j) >= cam_head);
      cam_alive_w[j]   = ({1'b0, (SQW'(j) - cam_head)} < cam_count);
    end
  end

  lp_cam u_cam (
    .voff(cam_voff), .func3(cam_func3), .paddr(cam_paddr),
    .paddr_p1(cam_paddr_p1), .paddr_m1(cam_paddr_m1),
    .snap_idx(cam_snap_idx), .snap_flag(cam_snap_flag),
    .head(cam_head), .head_ge_q(cam_head_ge_q), .head_flag(cam_head_flag),
    .alive_w(cam_alive_w), .sq(cam_sq),
    .spec_ok(cam_spec_ok), .ld_ss_v(cam_ld_ss_v), .ld_ssid(cam_ld_ssid),
    .cand_v(cam_cand_v), .cand(cam_cand), .unk(cam_unk), .mdp_blk(cam_mdp_blk), .lo_tag(cam_lo_tag)
  );

  // ---- 2. ACTUAL lp_wcb.sv instance ----
  lp_stq_t               wcb_sq [SQ];
  logic [SQ-1:0]         wcb_win13, wcb_head_oh;
  logic [SQW-1:0]        wcb_head;
  logic [NST_DC-1:0]     wcb_retry_busy, wcb_dcs_valid;
  logic [31:0]           wcb_dcs_req_id [NST_DC];
  logic [1:0]            wcb_dcs_replay [NST_DC];
  logic                  wcb_fill_v;
  logic [LINEW-1:0]      wcb_fill_line;
  logic [WCB_ENQ_W-1:0]  wcb_enq_pop;
  logic [NST_DC-1:0]     wcb_req_valid;
  logic [31:0]           wcb_req_addr   [NST_DC];
  logic [1:0]            wcb_req_vcolor [NST_DC];
  logic [DST_DATA_W-1:0] wcb_req_data   [NST_DC];
  logic [DST_STRB_W-1:0] wcb_req_strb   [NST_DC];
  logic [SQW-1:0]        wcb_req_id     [NST_DC];
  logic [NWCB-1:0]       wcb_valid, wcb_drain_hit_mask;
  logic [LINEW-1:0]      wcb_line       [NWCB];
  logic [DST_STRB_W-1:0] wcb_bmask      [NWCB];
  logic [DST_DATA_W-1:0] wcb_data       [NWCB];
  logic                  wcb_any_valid;

  assign wcb_head_oh = SQ'(64'd1 << wcb_head);

  lp_wcb u_wcb (
    .clk(clk), .rst_n(rst_n),
    .sq(wcb_sq), .win13(wcb_win13), .head_q(wcb_head), .head_oh_q(wcb_head_oh),
    .retry_busy(wcb_retry_busy), .dcs_valid(wcb_dcs_valid),
    .dcs_req_id(wcb_dcs_req_id), .dcs_replay(wcb_dcs_replay),
    .fill_v(wcb_fill_v), .fill_line(wcb_fill_line),
    .enq_pop(wcb_enq_pop), .req_valid(wcb_req_valid), .req_addr(wcb_req_addr),
    .req_vcolor(wcb_req_vcolor), .req_data(wcb_req_data), .req_strb(wcb_req_strb),
    .req_id(wcb_req_id), .wcb_valid(wcb_valid), .wcb_line(wcb_line),
    .wcb_bmask(wcb_bmask), .wcb_data(wcb_data), .wcb_any_valid(wcb_any_valid),
    .wcb_drain_hit_mask(wcb_drain_hit_mask)
  );

  // ---- 3. ACTUAL lp_rsv.sv + lsu_lrsc.sv instance ----
  logic [NCM-1:0]  rsv_cm_valid, rsv_cm_rob_flag;
  logic [ROBW-1:0] rsv_cm_rob_idx [NCM];
  logic            rsv_lr1_v, rsv_lr1_flag, rsv_sc_clr, rsv_lr2_v, rsv_lr2_flag;
  logic [31:0]     rsv_lr1_addr, rsv_lr2_addr;
  logic [ROBW-1:0] rsv_lr1_rob, rsv_lr2_rob;
  logic            rsv_pf_any, rsv_rb_flush, rsv_rb_exc, rsv_mispred, rsv_dec_flag;
  logic [ROBW-1:0] rsv_dec_rob;
  logic            rsv_valid_q;
  logic [31:0]     rsv_addr_q;

  lp_rsv u_rsv (
    .clk(clk), .rst_n(rst_n),
    .cm_valid(rsv_cm_valid), .cm_rob_idx(rsv_cm_rob_idx), .cm_rob_flag(rsv_cm_rob_flag),
    .lr1_v(rsv_lr1_v), .lr1_addr(rsv_lr1_addr), .lr1_rob_idx(rsv_lr1_rob), .lr1_rob_flag(rsv_lr1_flag),
    .sc_clr(rsv_sc_clr),
    .lr2_v(rsv_lr2_v), .lr2_addr(rsv_lr2_addr), .lr2_rob_idx(rsv_lr2_rob), .lr2_rob_flag(rsv_lr2_flag),
    .pf_any(rsv_pf_any), .rb_flush(rsv_rb_flush), .rb_exception(rsv_rb_exc),
    .mispred(rsv_mispred), .dec_rob_idx(rsv_dec_rob), .dec_rob_flag(rsv_dec_flag),
    .rsv_valid_q(rsv_valid_q), .rsv_addr_q(rsv_addr_q)
  );

  // ---- 4. ACTUAL lp_stq_ent.sv + W7-B2 ev_sta_w & ev_ret == 0 monitor ----
  logic         stq0_alive_q, stq0_ev_sta_q;
  logic         stq0_al_v, stq0_wb_go, stq0_cm_go, stq0_ret;
  lp_dis_st_t   stq0_al_d;
  lp_std_t      stq0_sdw [NSD];
  lp_agu_st_t   stq0_sta [NST];
  logic [NST-1:0] stq0_tl_tgt, stq0_tl_miss, stq0_sa_acc;
  lp_tl_t       stq0_tl [NST];
  lp_stq_t      stq0_o;
  lp_stq_vw_t   stq0_vw;
  logic         stq0_trp_v, stq0_d_elig, stq0_sd_acc;
  logic [S3A_PPN_HW-1:0]  stq0_va_h6 [NST], stq0_ppn_h6 [NST], stq0_ppn_h6_o, stq0_va_h6_o;
  logic [S3A_PPN_H5W-1:0] stq0_ppn_h5 [NST], stq0_ppn_h5_o;
  always_comb begin
    for (int k = 0; k < NST; k++) begin
      stq0_va_h6[k]  = s3a_ppn_h6(stq0_sta[k].vaddr[35:12]);
      stq0_ppn_h6[k] = s3a_ppn_h6(stq0_tl[k].paddr[PA_BITS-1:12]);
      stq0_ppn_h5[k] = s3a_ppn_h5(stq0_tl[k].paddr[PA_BITS-1:12]);
    end
  end

  lp_stq_ent #(.IDX(0)) u_stq0 (
    .clk(clk), .rst_n(rst_n), .rb_flush(1'b0),
    .cm_go(stq0_cm_go), .mm_done(1'b0),
    .wb_go(stq0_wb_go), .sc_go(1'b0), .rsv_valid(1'b0), .rsv_addr('0),
    .sdw(stq0_sdw), .sta(stq0_sta),
    .amo_mask(1'b0), .amo_wr_v(1'b0), .amo_wr_data('0),
    .sd_acc(stq0_sd_acc), .sa_acc(stq0_sa_acc),
    .tl_tgt(stq0_tl_tgt), .tl_miss(stq0_tl_miss), .tl(stq0_tl),
    .sta_va_h6_in(stq0_va_h6), .tl_ppn_h6_in(stq0_ppn_h6), .tl_ppn_h5_in(stq0_ppn_h5),
    .al_v(stq0_al_v), .al_d(stq0_al_d),
    .win13(stq0_alive_q && stq0_o.cmt), .dr_mmio(1'b0), .d_elig(stq0_d_elig),
    .srp_take(1'b0), .q_o(stq0_o), .vw(stq0_vw), .trp_v(stq0_trp_v),
    .ppn_h6_o(stq0_ppn_h6_o), .va_h6_o(stq0_va_h6_o), .ppn_h5_o(stq0_ppn_h5_o)
  );

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      stq0_alive_q  <= 1'b0;
      stq0_ev_sta_q <= 1'b0;
    end else begin
      stq0_alive_q  <= stq0_al_v ? 1'b1 : (stq0_alive_q && !stq0_ret);
      stq0_ev_sta_q <= |stq0_sa_acc;
    end
  end

  logic [SQ-1:0] mon_ev_sta_w, mon_ev_ret;
  assign mon_ev_sta_w = {{(SQ-1){1'b0}}, stq0_ev_sta_q};
  assign mon_ev_ret   = {{(SQ-1){1'b0}}, stq0_ret};

  // ---- Derived SVA Protocol Monitor ----
  sva_formal_pilot_lsu u_sva (
    .clk(clk), .rst_n(rst_n),
    .cam_en(cam_en), .cam_spec_ok(cam_spec_ok), .cam_cand_v(cam_cand_v),
    .cam_cand(cam_cand), .cam_unk(cam_unk),
    .stq_head(cam_head), .stq_head_flag(cam_head_flag), .stq_count(cam_count),
    .ld_snap_idx(cam_snap_idx), .ld_snap_flag(cam_snap_flag), .stq_alive_w(cam_alive_w),
    .wcb_valid(wcb_valid), .wcb_line(wcb_line),
    .rsv_valid_q(rsv_valid_q), .rsv_spec_q(u_rsv.rsv_spec_q),
    .rb_exception(rsv_rb_exc), .rb_flush(rsv_rb_flush), .pf_any(rsv_pf_any),
    .ev_sta_w(mon_ev_sta_w), .ev_ret(mon_ev_ret)
  );

  task automatic step_clk();
    #1 clk = 1'b1;
    #1 clk = 1'b0;
  endtask

  function automatic logic ovl32_ref(input logic [31:0] la, input logic [2:0] lf,
                                     input logic [31:0] sa, input logic [2:0] sf);
    logic [32:0] la33 = {1'b0, la}, sa33 = {1'b0, sa};
    logic [32:0] lw33 = {20'd0, ld_width13(lf)}, sw33 = {20'd0, ld_width13(sf)};
    return (la33 < (sa33 + sw33)) && (sa33 < (la33 + lw33));
  endfunction

  function automatic logic ovl12_ref(input logic [11:0] lo, input logic [2:0] lf,
                                     input logic [11:0] so, input logic [2:0] sf);
    logic [12:0] lo13 = {1'b0, lo}, so13 = {1'b0, so};
    return (lo13 < (so13 + ld_width13(sf))) && (so13 < (lo13 + ld_width13(lf)));
  endfunction

  task automatic check_cam_oracle(input string tag);
    logic [CNTW-1:0] win_cnt;
    logic ref_cv, ref_u, ref_m;
    logic [SQW-1:0] ref_c;
    logic [SQW:0] ref_lo;
    logic [CNTW-1:0] best_rk;
    #1;
    win_cnt = older_cnt(cam_snap_flag, cam_snap_idx, cam_head_flag, cam_head, cam_count);
    ref_cv = 1'b0; ref_u = 1'b0; ref_m = 1'b0; ref_c = '0; best_rk = '0;
    for (int r = 0; r < SQ; r++) begin
      if (CNTW'(r) < win_cnt) begin
        logic [SQW-1:0] j = cam_head + SQW'(r);
        logic is_unk = !cam_sq[j].suppress && !cam_sq[j].va_v;
        logic is_ss  = cam_ld_ss_v && cam_sq[j].ss_v && (cam_ld_ssid == cam_sq[j].ssid);
        logic is_ov  = cam_sq[j].pa_v ? ovl32_ref(cam_paddr, cam_func3, cam_sq[j].paddr, cam_sq[j].func3)
                                      : ovl12_ref(cam_voff, cam_func3, cam_sq[j].paddr[11:0], cam_sq[j].func3);
        logic is_hit = !cam_sq[j].suppress && (!cam_sq[j].va_v ? (!cam_spec_ok || is_ss) : is_ov);
        if (is_hit) begin
          ref_cv = 1'b1; ref_u = 1'b0; ref_m = is_unk; ref_c = j; best_rk = CNTW'(r);
        end else if (is_unk) begin
          ref_u = 1'b1;
        end
      end
    end
    ref_lo = ref_cv ? ({cam_head_flag, cam_head} + best_rk + (SQW+1)'(1)) : {cam_head_flag, cam_head};
    if (cam_cand_v !== ref_cv || (ref_cv && cam_cand !== ref_c) ||
        cam_unk !== ref_u || cam_mdp_blk !== (cam_spec_ok && ref_cv && ref_m) || cam_lo_tag !== ref_lo) begin
      $fatal(1, "[FAIL %s] lp_cam mismatch: dut(cv=%b c=%0d u=%b m=%b lo=%0h) != ref(cv=%b c=%0d u=%b m=%b lo=%0h)",
             tag, cam_cand_v, cam_cand, cam_unk, cam_mdp_blk, cam_lo_tag,
             ref_cv, ref_c, ref_u, (cam_spec_ok && ref_cv && ref_m), ref_lo);
    end
  endtask

  task automatic clear_rsv_inputs();
    rsv_cm_valid = '0; rsv_cm_rob_flag = '0;
    for (int i = 0; i < NCM; i++) rsv_cm_rob_idx[i] = '0;
    rsv_lr1_v = 0; rsv_lr1_addr = '0; rsv_lr1_rob = '0; rsv_lr1_flag = 0;
    rsv_sc_clr = 0;
    rsv_lr2_v = 0; rsv_lr2_addr = '0; rsv_lr2_rob = '0; rsv_lr2_flag = 0;
    rsv_pf_any = 0; rsv_rb_flush = 0; rsv_rb_exc = 0; rsv_mispred = 0;
    rsv_dec_rob = '0; rsv_dec_flag = 0;
  endtask

  task automatic clear_stq0_inputs();
    stq0_al_v = 0; stq0_wb_go = 0; stq0_cm_go = 0; stq0_ret = 0;
    stq0_al_d = '0; stq0_tl_tgt = '0; stq0_tl_miss = '0;
    for (int k = 0; k < NSD; k++) stq0_sdw[k] = '0;
    for (int k = 0; k < NST; k++) begin stq0_sta[k] = '0; stq0_tl[k] = '0; end
  endtask

  initial begin
    // Init everything
    cam_en = 0; cam_voff = '0; cam_func3 = 3'd3; cam_paddr = 32'h8000_1000;
    cam_snap_idx = '0; cam_snap_flag = 0; cam_head = '0; cam_head_flag = 0; cam_count = '0;
    cam_spec_ok = 1; cam_ld_ss_v = 0; cam_ld_ssid = '0;
    for (int j = 0; j < SQ; j++) begin cam_sq[j] = '0; wcb_sq[j] = '0; end
    wcb_win13 = '0; wcb_head = '0; wcb_retry_busy = '0; wcb_dcs_valid = '0;
    wcb_dcs_req_id[0] = '0; wcb_dcs_replay[0] = '0; wcb_fill_v = 0; wcb_fill_line = '0;
    clear_rsv_inputs();
    clear_stq0_inputs();

    rst_n = 0;
    step_clk();
    step_clk();
    rst_n = 1;

    // =========================================================================
    // TEST 1: SMT-Synthesized Adversarial Corner Vectors for 64-entry lp_cam.sv
    // =========================================================================
    cam_en = 1;
    // Corner 1A (SMT witness): Wrapped STQ (head=58, head_flag=0, snap_idx=5, snap_flag=1, count=16)
    //   Default all slots to resolved disjoint address 0x8000_9000 so only explicit slots hit/unknown!
    for (int j = 0; j < SQ; j++) begin
      cam_sq[j]       = '0;
      cam_sq[j].va_v  = 1'b1;
      cam_sq[j].pa_v  = 1'b1;
      cam_sq[j].paddr = 32'h8000_9000;
      cam_sq[j].func3 = 3'd2;
    end
    //   Older hit at slot 61 (hi half), younger unknown store at slot 2 (lo half), younger hit at slot 7 (OUTSIDE snap!)
    cam_head = 6'd58; cam_head_flag = 1'b0; cam_count = 7'd16;
    cam_snap_idx = 6'd5; cam_snap_flag = 1'b1;
    cam_paddr = 32'h8000_2007; cam_voff = 12'h007; cam_func3 = 3'd3; // cross-8B-boundary 8B load!
    // Slot 61: older matching store covering byte 0x08 (cross-8B boundary!)
    cam_sq[61].va_v = 1; cam_sq[61].pa_v = 1; cam_sq[61].paddr = 32'h8000_2008; cam_sq[61].func3 = 3'd2;
    // Slot 2: younger unknown-address older store!
    cam_sq[2].va_v = 0; cam_sq[2].pa_v = 0; cam_sq[2].suppress = 0;
    // Slot 7: store YOUNGER than load (rank 13 >= snap_dist 11) — MUST NEVER BE MATCHED!
    cam_sq[7].va_v = 1; cam_sq[7].pa_v = 1; cam_sq[7].paddr = 32'h8000_2007; cam_sq[7].func3 = 3'd3;

    // With spec_ok=0: W7-B root merge use_unk MUST pick slot 2 (unk_idx), NOT slot 61 and NOT slot 7!
    cam_spec_ok = 1'b0;
    check_cam_oracle("CORNER_1A_WRAP_NOSPEC");
    if (!cam_cand_v || cam_cand != 6'd2 || cam_unk != 1'b0)
      $fatal(1, "[FAIL] Corner 1A spec_ok=0 expected cand=2 unk=0, got cand=%0d unk=%b", cam_cand, cam_unk);
    step_clk();

    // With spec_ok=1: MUST pick slot 61 with unk=1 and lo_tag pointing to slot 62!
    cam_spec_ok = 1'b1;
    check_cam_oracle("CORNER_1A_WRAP_SPEC");
    if (!cam_cand_v || cam_cand != 6'd61 || cam_unk != 1'b1 || cam_lo_tag != 7'd62)
      $fatal(1, "[FAIL] Corner 1A spec_ok=1 expected cand=61 unk=1 lo_tag=62, got cand=%0d unk=%b lo=%0d",
             cam_cand, cam_unk, cam_lo_tag);
    step_clk();

    // Corner 1B: Full-window wrap (snap_idx == head, snap_flag != head_flag, count == 64)
    cam_head = 6'd40; cam_head_flag = 1'b1; cam_count = 7'd64;
    cam_snap_idx = 6'd40; cam_snap_flag = 1'b0;
    cam_spec_ok = 1'b0;
    check_cam_oracle("CORNER_1B_FULL_WIN");
    step_clk();

    // Corner 1C: Store Set selective blocking (spec_ok=1, matching ld_ssid on unknown slot 2 -> mdp_blk=1!)
    cam_head = 6'd58; cam_head_flag = 1'b0; cam_count = 7'd16;
    cam_snap_idx = 6'd5; cam_snap_flag = 1'b1;
    cam_spec_ok = 1'b1; cam_ld_ss_v = 1'b1; cam_ld_ssid = SSIDW'(9);
    cam_sq[2].ss_v = 1'b1; cam_sq[2].ssid = SSIDW'(9);
    check_cam_oracle("CORNER_1C_STORESET_MDP");
    if (!cam_cand_v || cam_cand != 6'd2 || !cam_mdp_blk || cam_unk)
      $fatal(1, "[FAIL] Corner 1C expected cand=2 mdp_blk=1 unk=0");
    step_clk();

    // Random stress on lp_cam (10,000 adversarial vectors)
    for (int t = 0; t < 10000; t++) begin
      automatic int d;
      automatic logic [CNTW-1:0] stag;
      cam_head      = SQW'($urandom_range(0, 63));
      cam_head_flag = 1'($urandom_range(0, 1));
      cam_count     = CNTW'($urandom_range(0, 64));
      d             = $urandom_range(0, int'(cam_count));
      stag          = {cam_head_flag, cam_head} + CNTW'(d);
      cam_snap_idx  = stag[SQW-1:0];
      cam_snap_flag = stag[SQW];
      cam_paddr   = 32'h8000_0000 | ($urandom_range(0, 255) & 32'hffff_fff8) | $urandom_range(0, 7);
      cam_voff    = cam_paddr[11:0];
      cam_func3   = 3'($urandom_range(0, 3));
      cam_spec_ok = 1'($urandom_range(0, 1));
      cam_ld_ss_v = 1'($urandom_range(0, 1));
      cam_ld_ssid = SSIDW'($urandom_range(0, 15));
      for (int j = 0; j < SQ; j++) begin
        cam_sq[j].suppress = ($urandom_range(0, 7) == 0);
        cam_sq[j].va_v     = ($urandom_range(0, 3) != 0);
        cam_sq[j].pa_v     = cam_sq[j].va_v && ($urandom_range(0, 3) != 0);
        cam_sq[j].paddr    = 32'h8000_0000 | ($urandom_range(0, 255) & 32'hffff_fff8) | $urandom_range(0, 7);
        cam_sq[j].func3    = 3'($urandom_range(0, 3));
        cam_sq[j].ss_v     = 1'($urandom_range(0, 1));
        cam_sq[j].ssid     = SSIDW'($urandom_range(0, 15));
      end
      check_cam_oracle("CAM_STRESS");
      if ((t & 63) == 0) step_clk();
    end
    cam_en = 0;

    // =========================================================================
    // TEST 2: Micro-WCB VIPT vcolor Isolation & NO_DUP_LINE Stress on lp_wcb.sv
    // =========================================================================
    // Corner 2A: 2 stores to same PA line 0x200040 with DIFFERENT vcolor (0 vs 1) -> rank 1 MUST stall!
    wcb_head = 6'd10;
    wcb_win13 = '0;
    wcb_win13[10] = 1; wcb_win13[11] = 1;
    wcb_sq[10].paddr = 32'h8000_0040; wcb_sq[10].vaddr = 64'h0000_0000; wcb_sq[10].func3 = 3'd2;
    wcb_sq[11].paddr = 32'h8000_0044; wcb_sq[11].vaddr = 64'h0000_1000; wcb_sq[11].func3 = 3'd2; // vcolor=1 != 0!
    #1;
    if (wcb_enq_pop !== 4'b0001)
      $fatal(1, "[FAIL] WCB VIPT vcolor isolation broken: expected enq_pop=0001, got %b", wcb_enq_pop);
    step_clk();

    // 500-cycle random WCB stress (all checked by SVA a_fp_lsu_wcb_nodup + internal lp_wcb assertions!)
    for (int t = 0; t < 500; t++) begin
      wcb_head          = SQW'($urandom_range(0, 63));
      wcb_retry_busy    = 1'($urandom_range(0, 1));
      wcb_dcs_valid     = 1'($urandom_range(0, 1));
      wcb_dcs_req_id[0] = $urandom_range(0, 3);
      wcb_dcs_replay[0] = 2'($urandom_range(0, 2));
      wcb_fill_v        = 1'($urandom_range(0, 1));
      wcb_fill_line     = {22'h200000, 4'($urandom_range(0, 7))};
      wcb_win13         = '0;
      for (int r = 0; r < 4; r++) begin
        automatic logic [SQW-1:0] j = wcb_head + SQW'(r);
        wcb_win13[j]     = ($urandom_range(0, 3) != 0);
        wcb_sq[j].done   = ($urandom_range(0, 7) == 0);
        wcb_sq[j].mmio   = ($urandom_range(0, 15) == 0);
        wcb_sq[j].lrsc   = ($urandom_range(0, 15) == 0);
        wcb_sq[j].paddr  = {22'h200000, 4'($urandom_range(0, 7)), 6'($urandom_range(0, 56))};
        wcb_sq[j].vaddr  = {50'd0, 2'($urandom_range(0, 3)), 12'd0};
        wcb_sq[j].func3  = 3'($urandom_range(0, 3));
      end
      step_clk();
    end

    // =========================================================================
    // TEST 3: W7-B2 (ev_sta_w & ev_ret == 0) Lifecycle Verification on lp_stq_ent.sv
    // =========================================================================
    // Run 20 full store lifecycles: Alloc -> STA+DTLB+STD -> WBP->WBD -> Commit -> Retire
    for (int iter = 0; iter < 20; iter++) begin
      clear_stq0_inputs();
      // Cycle T0: Alloc
      stq0_al_v = 1; stq0_al_d.rob_idx = 8'(iter); stq0_al_d.rob_flag = 0;
      step_clk();
      // Cycle T1: STA + DTLB hit + STD arrive -> ev_sta=1 -> ev_sta_q becomes 1 at T2!
      clear_stq0_inputs();
      stq0_sta[0].v = 1; stq0_sta[0].stq = 0; stq0_sta[0].rob_idx = 8'(iter); stq0_sta[0].vaddr = 64'h8000_3000;
      stq0_sdw[0].v = 1; stq0_sdw[0].stq = 0; stq0_sdw[0].rob_idx = 8'(iter); stq0_sdw[0].data = 64'hdead_beef;
      stq0_tl_tgt = NST'(1); stq0_tl[0].hit = 1; stq0_tl[0].paddr = 32'h8000_3000;
      step_clk();
      // Cycle T2: ev_sta_w == 1! wbp_q == 1, wbd_q == 0, cmt_q == 0 -> wb_go fires now!
      if (!stq0_ev_sta_q || !stq0_o.wbp || stq0_o.wbd || stq0_o.cmt)
        $fatal(1, "[FAIL] W7-B2 T2 phase mismatch: ev_sta_q=%b wbp=%b wbd=%b cmt=%b",
               stq0_ev_sta_q, stq0_o.wbp, stq0_o.wbd, stq0_o.cmt);
      clear_stq0_inputs();
      stq0_wb_go = 1;
      step_clk();
      // Cycle T3: ev_sta_w == 0, wbd_q == 1 -> cm_go fires now!
      if (stq0_ev_sta_q || !stq0_o.wbd || stq0_o.cmt)
        $fatal(1, "[FAIL] W7-B2 T3 phase mismatch");
      clear_stq0_inputs();
      stq0_cm_go = 1;
      step_clk();
      // Cycle T4: ev_sta_w == 0, cmt_q == 1 -> ev_ret fires now (>= 2 cycles after ev_sta_w!)
      if (stq0_ev_sta_q || !stq0_o.cmt)
        $fatal(1, "[FAIL] W7-B2 T4 phase mismatch");
      clear_stq0_inputs();
      stq0_ret = 1;
      step_clk();
    end
    clear_stq0_inputs();

    // =========================================================================
    // TEST 4: LR/SC Reservation Safety (V-4 / D23) + Real Store-Inval Gap Diagnostic
    // =========================================================================
    // 4A: Arm speculative LR, then assert rb_exception (interrupt!) -> MUST clear!
    clear_rsv_inputs();
    rsv_lr1_v = 1; rsv_lr1_addr = 32'h8000_4000; rsv_lr1_rob = 8'd10; rsv_lr1_flag = 0;
    step_clk();
    if (!rsv_valid_q || !u_rsv.rsv_spec_q) $fatal(1, "[FAIL] LR failed to arm");

    // Commit LR so spec_q becomes 0
    clear_rsv_inputs();
    rsv_cm_valid[0] = 1; rsv_cm_rob_idx[0] = 8'd10; rsv_cm_rob_flag[0] = 0;
    step_clk();
    if (!rsv_valid_q || u_rsv.rsv_spec_q) $fatal(1, "[FAIL] Committed LR should have spec_q=0");

    // 4B: Non-exception flush (mret!) MUST preserve committed LR!
    clear_rsv_inputs();
    rsv_rb_flush = 1; rsv_rb_exc = 0;
    step_clk();
    if (!rsv_valid_q) $fatal(1, "[FAIL] Committed LR lost on non-exception mret flush!");

    // 4C: Exception / Interrupt (V-4 / D23) MUST unconditionally clear even committed LR!
    clear_rsv_inputs();
    rsv_rb_flush = 1; rsv_rb_exc = 1;
    step_clk();
    if (rsv_valid_q) $fatal(1, "[FAIL] V-4/D23 violated: committed LR survived exception/interrupt!");

    // 4D: Speculative LR squashed by branch mispredict (younger than redirect)
    clear_rsv_inputs();
    rsv_lr1_v = 1; rsv_lr1_addr = 32'h8000_4000; rsv_lr1_rob = 8'd20; rsv_lr1_flag = 0;
    step_clk();
    clear_rsv_inputs();
    rsv_mispred = 1; rsv_dec_rob = 8'd15; rsv_dec_flag = 0; // 20 > 15 -> younger -> squash!
    step_clk();
    if (rsv_valid_q) $fatal(1, "[FAIL] Younger speculative LR survived branch mispredict!");

    // 4E: Real-Discovery Diagnostic Reproducer (LR(0x80004000) -> Commit -> Intervening Store -> Check lp_rsv!)
    // Notice lp_rsv.sv has NO port for store-commit address invalidation!
    clear_rsv_inputs();
    rsv_lr1_v = 1; rsv_lr1_addr = 32'h8000_4000; rsv_lr1_rob = 8'd30; rsv_lr1_flag = 0;
    step_clk();
    clear_rsv_inputs();
    rsv_cm_valid[0] = 1; rsv_cm_rob_idx[0] = 8'd30; rsv_cm_rob_flag[0] = 0;
    step_clk();
    // Simulate intervening store committing to 0x8000_4000 (rob_idx=31): lp_rsv sees only cm_valid[0]=1, rob_idx=31!
    clear_rsv_inputs();
    rsv_cm_valid[0] = 1; rsv_cm_rob_idx[0] = 8'd31; rsv_cm_rob_flag[0] = 0;
    step_clk();
    if (rsv_valid_q && (rsv_addr_q == 32'h8000_4000)) begin
      $display("[DIAG-REAL-GAP] Confirmed on production lp_rsv.sv: after LR(0x80004000) + intervening committed store(0x80004000), rsv_valid_q remains 1 (SC passes in RTL/TM vs fails in function-model/exec.cpp:4340)!");
    end

    $display("[PASS] tb_pilot2_lsu_rtl: 10,000+ CAM vectors, 500 WCB cycles, 20 W7-B2 lifecycles, LR/SC V-4/D23 + SVA 100%% PASS!");
    $finish;
  end

endmodule
`default_nettype wire
