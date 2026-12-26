// Equivalence testbench for Wave 7 W7-B (lp_cam, lp_out, lp_l2 vs 0d3fc5e golden refs).
`default_nettype none

module eq_top;
  import ttg_cfg_pkg::*;
  import lp_pkg::*;

  parameter int NVEC = 100000;

  logic clk;
  logic rst_n;
  initial clk = 1'b0;
  always #5 clk = ~clk;

  // =========================================================================
  // 1. Standalone lp_cam vs ref_lp_cam
  // =========================================================================
  logic [11:0]      c_voff;
  logic [2:0]       c_func3;
  logic [PA_BITS-1:0]  c_paddr;
  logic [PA_ADJ_W-1:0] c_paddr_p1, c_paddr_m1;
  logic [SQW-1:0]   c_snap_idx, c_head;
  logic             c_snap_flag, c_head_flag;
  logic [SQ-1:0]    c_head_ge_q, c_alive_w;
  lp_stq_t          c_sq [SQ];
  logic             c_spec_ok, c_ld_ss_v;
  logic [SSIDW-1:0] c_ld_ssid;

  logic             dut_cand_v, ref_cand_v;
  logic [SQW-1:0]   dut_cand,   ref_cand;
  logic             dut_unk,    ref_unk;
  logic             dut_mdp,    ref_mdp;
  logic [SQW:0]     dut_lotag,  ref_lotag;

  logic [S3A_PPN_HW-1:0] c_l_ppn_h;
  logic [8:0]            c_paddr_m1_lo;
  logic [S3A_PPN_HW-1:0] c_sq_ppn_h [SQ];
  assign c_l_ppn_h     = s3a_ppn_h6(c_paddr[PA_BITS-1:12]);
  assign c_paddr_m1_lo = c_paddr_m1[8:0];
  always_comb begin
    for (int j = 0; j < SQ; j++) c_sq_ppn_h[j] = s3a_ppn_h6(c_sq[j].paddr[PA_BITS-1:12]);
  end

  lp_cam u_dut_cam (
    .voff(c_voff), .func3(c_func3), .l_ppn_h(c_l_ppn_h), .paddr_m1_lo(c_paddr_m1_lo),
    .snap_idx(c_snap_idx), .snap_flag(c_snap_flag),
    .head(c_head), .head_ge_q(c_head_ge_q), .head_flag(c_head_flag),
    .alive_w(c_alive_w), .sq(c_sq), .sq_ppn_h(c_sq_ppn_h),
    .spec_ok(c_spec_ok), .ld_ss_v(c_ld_ss_v), .ld_ssid(c_ld_ssid),
    .cand_v(dut_cand_v), .cand(dut_cand), .unk(dut_unk), .mdp_blk(dut_mdp), .lo_tag(dut_lotag)
  );
  ref_lp_cam u_ref_cam (
    .voff(c_voff), .func3(c_func3), .l_ppn_h(c_l_ppn_h), .paddr_m1_lo(c_paddr_m1_lo),
    .snap_idx(c_snap_idx), .snap_flag(c_snap_flag),
    .head(c_head), .head_ge_q(c_head_ge_q), .head_flag(c_head_flag),
    .alive_w(c_alive_w), .sq(c_sq), .sq_ppn_h(c_sq_ppn_h),
    .spec_ok(c_spec_ok), .ld_ss_v(c_ld_ss_v), .ld_ssid(c_ld_ssid),
    .cand_v(ref_cand_v), .cand(ref_cand), .unk(ref_unk), .mdp_blk(ref_mdp), .lo_tag(ref_lotag)
  );

  // =========================================================================
  // 2. Standalone lp_out vs ref_lp_out
  // =========================================================================
  logic [LM-1:0]   o_meta_empty;
  logic [CNTW-1:0] o_meta_free_cnt_q, o_tail_tag_q, o_stq_free_q, o_ccount_q;
  logic [LQ-1:0]   o_rq_empty;
  logic            o_wcb_any_valid;

  logic [SQW-1:0]  dut_stq_tail, ref_stq_tail;
  logic            dut_stq_tflg, ref_stq_tflg;
  logic [CNTW-1:0] dut_stq_free, ref_stq_free;
  logic [CNTW-1:0] dut_ldq_free, ref_ldq_free;
  logic [NDIS-1:0] dut_alloc_v,  ref_alloc_v;
  logic [LMW-1:0]  dut_alloc_ix [NDIS], ref_alloc_ix [NDIS];
  logic [RQCW-1:0] dut_rq_act,   ref_rq_act;
  logic            dut_csp,      ref_csp;

  lp_out u_dut_out (
    .meta_empty(o_meta_empty), .meta_free_cnt_q(o_meta_free_cnt_q), .rq_empty(o_rq_empty),
    .tail_tag_q(o_tail_tag_q), .stq_free_q(o_stq_free_q), .ccount_q(o_ccount_q),
    .wcb_any_valid(o_wcb_any_valid),
    .o_stq_tail(dut_stq_tail), .o_stq_tail_flag(dut_stq_tflg), .o_stq_free(dut_stq_free),
    .o_ldq_free(dut_ldq_free), .o_ldq_alloc_valid(dut_alloc_v), .o_ldq_alloc_idx(dut_alloc_ix),
    .o_rq_active(dut_rq_act), .o_committed_store_pending(dut_csp)
  );
  ref_lp_out u_ref_out (
    .meta_empty(o_meta_empty), .meta_free_cnt_q(o_meta_free_cnt_q), .rq_empty(o_rq_empty),
    .tail_tag_q(o_tail_tag_q), .stq_free_q(o_stq_free_q), .ccount_q(o_ccount_q),
    .wcb_any_valid(o_wcb_any_valid),
    .o_stq_tail(ref_stq_tail), .o_stq_tail_flag(ref_stq_tflg), .o_stq_free(ref_stq_free),
    .o_ldq_free(ref_ldq_free), .o_ldq_alloc_valid(ref_alloc_v), .o_ldq_alloc_idx(ref_alloc_ix),
    .o_rq_active(ref_rq_act), .o_committed_store_pending(ref_csp)
  );

  // =========================================================================
  // 3. Integrated lp_l2 (with lp_cam) vs ref_lp_l2 (with ref_lp_cam)
  // =========================================================================
  lp_pl12_t             l2_pl12 [NLD];
  logic [LQ-1:0]        l2_pipe_st;
  logic [EPW-1:0]       l2_ldq_ep [LQ];
  logic [NLD-1:0]       l2_can_spec;
  logic [NWCB-1:0]      l2_wcb_valid;
  logic [LINEW-1:0]     l2_wcb_line [NWCB];
  logic [DST_STRB_W-1:0] l2_wcb_bmask [NWCB];
  logic [DST_DATA_W-1:0] l2_wcb_data [NWCB];

  lp_pl2b_t             dut_pl2b [NLD], ref_pl2b [NLD];
  logic [NLD-1:0]       dut_cam_en, ref_cam_en, dut_cam_unk, ref_cam_unk, dut_cam_mdp, ref_cam_mdp;
  logic [SQW:0]         dut_cam_lo [NLD], ref_cam_lo [NLD];
  lp_l2dec_t            dut_deca [NLD], ref_deca [NLD], dut_decb [NLD], ref_decb [NLD];
  logic [NLD-1:0]       dut_wbd, ref_wbd;
  logic [XLEN_BITS-1:0] dut_fwd [NLD], ref_fwd [NLD];

  lp_l2 u_dut_l2 (
    .clk(clk), .rst_n(rst_n),
    .pl12(l2_pl12), .pipe_st(l2_pipe_st), .ldq_ep(l2_ldq_ep), .sq(c_sq),
    .head_q(c_head), .head_ge_q(c_head_ge_q), .head_flag_q(c_head_flag), .alive_w(c_alive_w),
    .can_spec(l2_can_spec),
    .wcb_valid(l2_wcb_valid), .wcb_line(l2_wcb_line), .wcb_bmask(l2_wcb_bmask), .wcb_data(l2_wcb_data),
    .pl2b_o(dut_pl2b), .cam_en(dut_cam_en), .cam_unk(dut_cam_unk),
    .cam_mdp_blk(dut_cam_mdp), .cam_lo_tag(dut_cam_lo),
    .dec_a(dut_deca), .dec_b(dut_decb), .wbd_l2b(dut_wbd), .fwd_data(dut_fwd)
  );
  ref_lp_l2 u_ref_l2 (
    .clk(clk), .rst_n(rst_n),
    .pl12(l2_pl12), .pipe_st(l2_pipe_st), .ldq_ep(l2_ldq_ep), .sq(c_sq),
    .head_q(c_head), .head_ge_q(c_head_ge_q), .head_flag_q(c_head_flag), .alive_w(c_alive_w),
    .can_spec(l2_can_spec),
    .wcb_valid(l2_wcb_valid), .wcb_line(l2_wcb_line), .wcb_bmask(l2_wcb_bmask), .wcb_data(l2_wcb_data),
    .pl2b_o(ref_pl2b), .cam_en(ref_cam_en), .cam_unk(ref_cam_unk),
    .cam_mdp_blk(ref_cam_mdp), .cam_lo_tag(ref_cam_lo),
    .dec_a(ref_deca), .dec_b(ref_decb), .wbd_l2b(ref_wbd), .fwd_data(ref_fwd)
  );

  // Simple deterministic PRNG (xorshift64*)
  logic [63:0] rng_s;
  function automatic logic [63:0] rng_next();
    logic [63:0] x;
    x = rng_s;
    x = x ^ (x >> 12);
    x = x ^ (x << 25);
    x = x ^ (x >> 27);
    rng_s = x;
    return x * 64'h2545F4914F6CDD1D;
  endfunction

  int err_cnt = 0;
  int cam_directed = 0;
  int out_directed = 0;

  task automatic check_cam(input string tag);
    #1;
    if ((dut_cand_v !== ref_cand_v) || (dut_cand !== ref_cand) ||
        (dut_unk !== ref_unk) || (dut_mdp !== ref_mdp) || (dut_lotag !== ref_lotag)) begin
      $display("FAIL [lp_cam %s] spec=%b head=%0d/%b snap=%0d/%b",
               tag, c_spec_ok, c_head, c_head_flag, c_snap_idx, c_snap_flag);
      $display("  DUT: cand_v=%b cand=%0d unk=%b mdp=%b lo_tag=%02x",
               dut_cand_v, dut_cand, dut_unk, dut_mdp, dut_lotag);
      $display("  REF: cand_v=%b cand=%0d unk=%b mdp=%b lo_tag=%02x",
               ref_cand_v, ref_cand, ref_unk, ref_mdp, ref_lotag);
      err_cnt++;
      if (err_cnt >= 10) $fatal(1, "Too many lp_cam mismatches");
    end
  endtask

  task automatic check_out(input string tag);
    #1;
    if ((dut_alloc_v !== ref_alloc_v) || (dut_stq_tail !== ref_stq_tail) ||
        (dut_stq_tflg !== ref_stq_tflg) || (dut_stq_free !== ref_stq_free) ||
        (dut_ldq_free !== ref_ldq_free) || (dut_rq_act !== ref_rq_act) || (dut_csp !== ref_csp)) begin
      $display("FAIL [lp_out %s] meta_empty=%016x dut_v=%b ref_v=%b",
               tag, o_meta_empty, dut_alloc_v, ref_alloc_v);
      err_cnt++;
      if (err_cnt >= 10) $fatal(1, "Too many lp_out mismatches");
    end
    for (int i = 0; i < NDIS; i++) begin
      if (dut_alloc_ix[i] !== ref_alloc_ix[i]) begin
        $display("FAIL [lp_out %s] meta_empty=%016x ix[%0d] dut=%0d ref=%0d",
                 tag, o_meta_empty, i, dut_alloc_ix[i], ref_alloc_ix[i]);
        err_cnt++;
        if (err_cnt >= 10) $fatal(1, "Too many lp_out idx mismatches");
      end
    end
  endtask

  task automatic check_l2(input int cyc);
    if ((dut_cam_en !== ref_cam_en) || (dut_cam_unk !== ref_cam_unk) ||
        (dut_cam_mdp !== ref_cam_mdp) || (dut_wbd !== ref_wbd)) begin
      $display("FAIL [lp_l2 cyc=%0d] en=%b/%b unk=%b/%b mdp=%b/%b wbd=%b/%b",
               cyc, dut_cam_en, ref_cam_en, dut_cam_unk, ref_cam_unk,
               dut_cam_mdp, ref_cam_mdp, dut_wbd, ref_wbd);
      err_cnt++;
    end
    for (int p = 0; p < NLD; p++) begin
      if ((dut_cam_lo[p] !== ref_cam_lo[p]) || (dut_deca[p] !== ref_deca[p]) ||
          (dut_decb[p] !== ref_decb[p]) || (dut_pl2b[p] !== ref_pl2b[p]) ||
          (dut_fwd[p] !== ref_fwd[p])) begin
        $display("FAIL [lp_l2 cyc=%0d p=%0d] deca=%x/%x decb=%x/%x pl2b=%x/%x lo=%x/%x fwd=%x/%x",
                 cyc, p, dut_deca[p], ref_deca[p], dut_decb[p], ref_decb[p],
                 dut_pl2b[p], ref_pl2b[p], dut_cam_lo[p], ref_cam_lo[p], dut_fwd[p], ref_fwd[p]);
        err_cnt++;
        if (err_cnt >= 10) $fatal(1, "Too many lp_l2 mismatches");
      end
    end
  endtask

  task automatic set_head(input logic [SQW-1:0] h, input logic hf);
    c_head      = h;
    c_head_flag = hf;
    for (int j = 0; j < SQ; j++) c_head_ge_q[j] = (SQW'(j) >= h);
  endtask

  task automatic clear_sq();
    for (int j = 0; j < SQ; j++) c_sq[j] = '0;
    c_alive_w = '0;
  endtask

  // Directed corner cases for lp_cam covering all (spec_ok, root1.h, root1.u, lo_root.h, unk_lo_any, idx==63 wrap)
  task automatic run_cam_directed();
    logic [PA_BITS-1:0] base_pa;
    base_pa     = PA_BITS'(64'h0_8000_1040);
    c_paddr     = base_pa;
    c_voff      = base_pa[11:0];
    c_paddr_p1  = base_pa[PA_BITS-1:3] + PA_ADJ_W'(1);
    c_paddr_m1  = base_pa[PA_BITS-1:3] - PA_ADJ_W'(1);
    c_func3     = 3'b011;
    c_ld_ss_v   = 1'b1;
    c_ld_ssid   = 5'd7;

    // Test every combination across hi/lo halves, idx==63 wrap, ss_match, spec_ok=0/1, head_flag=0/1
    for (int hf = 0; hf < 2; hf++) begin
      for (int sp = 0; sp < 2; sp++) begin
        c_spec_ok = 1'(sp);

        // Case D1: No hits, no unk (empty window)
        clear_sq();
        set_head(6'd10, 1'(hf));
        c_snap_idx = 6'd20; c_snap_flag = 1'(hf);
        check_cam("D1_empty"); cam_directed++;

        // Case D2: Hit in hi (idx=63 wrap!), NO younger unk -> idx_p1 wrap bit flips flag
        clear_sq();
        set_head(6'd50, 1'(hf));
        c_snap_idx = 6'd10; c_snap_flag = !1'(hf);
        c_alive_w[63] = 1'b1;
        c_sq[63].va_v = 1'b1; c_sq[63].pa_v = 1'b1; c_sq[63].paddr = base_pa; c_sq[63].vaddr = {{(XLEN_BITS-PA_BITS){1'b0}}, base_pa}; c_sq[63].func3 = 3'b011;
        check_cam("D2_hit_hi_63"); cam_directed++;

        // Case D3: Unk in hi (idx=63 wrap!), NO hit1 -> spec_ok=0 must pick 63 & wrap lo_tag; spec_ok=1 sets unk=1
        clear_sq();
        set_head(6'd50, 1'(hf));
        c_snap_idx = 6'd10; c_snap_flag = !1'(hf);
        c_alive_w[63] = 1'b1;
        c_sq[63].va_v = 1'b0; c_sq[63].ss_v = 1'b0;
        check_cam("D3_unk_hi_63"); cam_directed++;

        // Case D4: Hit in hi (idx=55), OLDER unk in hi (idx=52), NO younger unk -> spec_ok=0 STILL picks 55!
        clear_sq();
        set_head(6'd50, 1'(hf));
        c_snap_idx = 6'd10; c_snap_flag = !1'(hf);
        c_alive_w[52] = 1'b1; c_sq[52].va_v = 1'b0;
        c_alive_w[55] = 1'b1; c_sq[55].va_v = 1'b1; c_sq[55].pa_v = 1'b1; c_sq[55].paddr = base_pa; c_sq[55].vaddr = {{(XLEN_BITS-PA_BITS){1'b0}}, base_pa}; c_sq[55].func3 = 3'b011;
        check_cam("D4_older_unk_younger_hit"); cam_directed++;

        // Case D5: Hit in hi (idx=55), YOUNGER unk in lo (idx=3) -> spec_ok=0 picks 3 (lo!), spec_ok=1 picks 55 & unk=1!
        clear_sq();
        set_head(6'd50, 1'(hf));
        c_snap_idx = 6'd10; c_snap_flag = !1'(hf);
        c_alive_w[55] = 1'b1; c_sq[55].va_v = 1'b1; c_sq[55].pa_v = 1'b1; c_sq[55].paddr = base_pa; c_sq[55].vaddr = {{(XLEN_BITS-PA_BITS){1'b0}}, base_pa}; c_sq[55].func3 = 3'b011;
        c_alive_w[3]  = 1'b1; c_sq[3].va_v  = 1'b0;
        check_cam("D5_hit_hi_unk_lo"); cam_directed++;

        // Case D6: ss_match unk in hi (idx=55), YOUNGER non-matching unk in hi (idx=60) -> spec_ok=0 picks 60, spec_ok=1 picks 55 + mdp_blk=1 + unk=1!
        clear_sq();
        set_head(6'd50, 1'(hf));
        c_snap_idx = 6'd10; c_snap_flag = !1'(hf);
        c_alive_w[55] = 1'b1; c_sq[55].va_v = 1'b0; c_sq[55].ss_v = 1'b1; c_sq[55].ssid = 5'd7;
        c_alive_w[60] = 1'b1; c_sq[60].va_v = 1'b0; c_sq[60].ss_v = 1'b1; c_sq[60].ssid = 5'd3;
        check_cam("D6_ss_unk_and_younger_unk"); cam_directed++;

        // Case D7: ss_match unk in lo (idx=4), OLDER non-matching unk in hi (idx=60), NO younger unk -> spec_ok=0 picks 4 (mdp_blk=0), spec_ok=1 picks 4 (mdp_blk=1, unk=0)
        clear_sq();
        set_head(6'd50, 1'(hf));
        c_snap_idx = 6'd10; c_snap_flag = !1'(hf);
        c_alive_w[60] = 1'b1; c_sq[60].va_v = 1'b0;
        c_alive_w[4]  = 1'b1; c_sq[4].va_v  = 1'b0; c_sq[4].ss_v = 1'b1; c_sq[4].ssid = 5'd7;
        check_cam("D7_ss_unk_lo_no_younger"); cam_directed++;

        // Case D8: Hit in lo (idx=4), YOUNGER unk in lo (idx=8) -> spec_ok=0 picks 8 (lo!), spec_ok=1 picks 4 & unk=1
        clear_sq();
        set_head(6'd50, 1'(hf));
        c_snap_idx = 6'd10; c_snap_flag = !1'(hf);
        c_alive_w[4] = 1'b1; c_sq[4].va_v = 1'b1; c_sq[4].pa_v = 1'b1; c_sq[4].paddr = base_pa; c_sq[4].vaddr = {{(XLEN_BITS-PA_BITS){1'b0}}, base_pa}; c_sq[4].func3 = 3'b011;
        c_alive_w[8] = 1'b1; c_sq[8].va_v = 1'b0;
        check_cam("D8_hit_lo_unk_lo"); cam_directed++;

        // Case D9: Full window (head == snap_idx, wrap=1) with unk at idx=63 and hit at idx=0
        clear_sq();
        set_head(6'd32, 1'(hf));
        c_snap_idx = 6'd32; c_snap_flag = !1'(hf);
        c_alive_w = '1;
        for (int j = 0; j < SQ; j++) begin
          c_sq[j].va_v = 1'b1; c_sq[j].pa_v = 1'b1; c_sq[j].paddr = PA_BITS'(64'h0_9000_0000); c_sq[j].vaddr = 64'h9000_0000;
        end
        c_sq[63].va_v = 1'b0;
        c_sq[0].paddr = base_pa; c_sq[0].vaddr = {{(XLEN_BITS-PA_BITS){1'b0}}, base_pa}; c_sq[0].func3 = 3'b011;
        check_cam("D9_full_win_wrap"); cam_directed++;

        // Case D10: Suppressed unk at idx=63 must be ignored
        clear_sq();
        set_head(6'd50, 1'(hf));
        c_snap_idx = 6'd10; c_snap_flag = !1'(hf);
        c_alive_w[63] = 1'b1; c_sq[63].va_v = 1'b0; c_sq[63].suppress = 1'b1;
        check_cam("D10_suppressed_unk"); cam_directed++;
      end
    end
  endtask

  // Directed corner cases for lp_out (64->6 unary thermometer picker)
  task automatic run_out_directed();
    o_meta_free_cnt_q = 7'd32;
    o_rq_empty        = 24'h55_AA55;
    o_tail_tag_q      = 7'h2A;
    o_stq_free_q      = 7'd17;
    o_ccount_q        = 7'd3;
    o_wcb_any_valid   = 1'b1;

    // 0 bits & all 64 bits
    o_meta_empty = 64'd0; check_out("O_zero"); out_directed++;
    o_meta_empty = 64'hFFFF_FFFF_FFFF_FFFF; check_out("O_all1"); out_directed++;

    // All 64 single-bit patterns
    for (int i = 0; i < 64; i++) begin
      o_meta_empty = (64'd1 << i);
      check_out("O_1bit"); out_directed++;
    end

    // Sliding windows of 1..8 contiguous bits across every position 0..63
    for (int w = 2; w <= 8; w++) begin
      for (int pos = 0; pos <= 64 - w; pos++) begin
        o_meta_empty = (((64'd1 << w) - 64'd1) << pos);
        check_out("O_run"); out_directed++;
      end
    end

    // Every single 8-bit group count 0..8 placed in one group + boundary pairs
    for (int g = 0; g < 8; g++) begin
      for (int pat = 0; pat < 256; pat++) begin
        o_meta_empty = (64'(pat) << (g * 8));
        check_out("O_grp_exhaustive"); out_directed++;
      end
    end

    // Cross-group sparse 6-bit combinations hitting every carry bit of unary_add6
    for (int g0 = 0; g0 < 8; g0++) begin
      for (int g1 = g0 + 1; g1 < 8; g1++) begin
        o_meta_empty = (64'h07 << (g0 * 8)) | (64'hE0 << (g1 * 8));
        check_out("O_2grp_3plus3"); out_directed++;
        o_meta_empty = (64'h15 << (g0 * 8)) | (64'hA9 << (g1 * 8));
        check_out("O_2grp_mixed"); out_directed++;
      end
    end
  endtask

  initial begin
    rng_s = 64'hDEAD_BEEF_CAFE_BABE;
    rst_n = 1'b0;
    clear_sq();
    set_head(6'd0, 1'b0);
    c_voff = '0; c_func3 = '0; c_paddr = '0; c_paddr_p1 = PA_ADJ_W'(1); c_paddr_m1 = '1;
    c_snap_idx = '0; c_snap_flag = 1'b0; c_spec_ok = 1'b0; c_ld_ss_v = 1'b0; c_ld_ssid = '0;
    o_meta_empty = '0; o_meta_free_cnt_q = '0; o_rq_empty = '0;
    o_tail_tag_q = '0; o_stq_free_q = '0; o_ccount_q = '0; o_wcb_any_valid = 1'b0;
    l2_pipe_st = '0; l2_can_spec = '0; l2_wcb_valid = '0;
    for (int p = 0; p < NLD; p++) l2_pl12[p] = '0;
    for (int e = 0; e < LQ; e++) l2_ldq_ep[e] = '0;
    for (int k = 0; k < NWCB; k++) begin
      l2_wcb_line[k] = '0; l2_wcb_bmask[k] = '0; l2_wcb_data[k] = '0;
    end

    repeat (2) @(posedge clk);
    rst_n = 1'b1;
    @(negedge clk);

    // 1. Run directed corner suites
    run_cam_directed();
    run_out_directed();
    $display("Directed PASS: lp_cam=%0d, lp_out=%0d vectors", cam_directed, out_directed);

    // 2. Run NVEC random cycles covering lp_cam + lp_out + lp_l2 simultaneously
    for (int cyc = 0; cyc < NVEC; cyc++) begin
      logic [63:0] r0, r1, r2;
      logic [PA_BITS-1:0]  hot_pa;
      logic [PPN_BITS-1:0] hot_pg;
      logic [SQW-1:0] h_ix;
      logic           h_fl;

      @(negedge clk);
      r0     = rng_next();
      r1     = rng_next();
      r2     = rng_next();
      h_ix   = r0[5:0];
      h_fl   = r0[6];
      set_head(h_ix, h_fl);
      hot_pg = (r0[11:8] == 4'd0) ? {PPN_BITS{1'b1}} : ((r0[11:8] == 4'd1) ? '0 : r0[12 +: PPN_BITS]);
      hot_pa = {hot_pg, r0[43:32]};

      // Populate STQ with dense mix of unknown-addr, partial-PA, full-PA, ss_match, suppress
      c_alive_w = (r1[2:0] == 3'd0) ? '1 : r1;
      for (int j = 0; j < SQ; j++) begin
        logic [63:0] rj;
        logic [PA_BITS-1:0] sj_pa;
        rj = rng_next();
        c_sq[j] = '0;
        c_sq[j].suppress = (rj[3:0] == 4'd0);
        c_sq[j].va_v     = (rj[5:4] != 2'b00);  // 25% unknown address!
        c_sq[j].pa_v     = c_sq[j].va_v && rj[6];
        c_sq[j].data_v   = rj[7];
        c_sq[j].lrsc     = (rj[10:8] == 3'd0);
        c_sq[j].sc_pass  = rj[11];
        c_sq[j].ss_v     = rj[12];
        c_sq[j].ssid     = rj[17:13];
        c_sq[j].func3    = rj[20:18];
        // Bias addresses near hot_pa to heavily exercise byte-mask overlap & +/-1 DW boundaries
        case (rj[22:21])
          2'b00: sj_pa = {hot_pg, hot_pa[11:4], rj[26:23]};
          2'b01: sj_pa = hot_pa + PA_BITS'(rj[26:23]) - PA_BITS'(8);
          2'b10: sj_pa = {rj[63 -: PPN_BITS], hot_pa[11:4], rj[26:23]};
          default: sj_pa = rj[63 -: PA_BITS];
        endcase
        c_sq[j].paddr = sj_pa;
        c_sq[j].vaddr = {{(XLEN_BITS-PA_BITS){1'b0}}, sj_pa};  // F6 invariant: vaddr[11:0] == paddr[11:0]
        c_sq[j].data  = rng_next();
      end

      // Drive standalone lp_cam
      c_paddr     = hot_pa;
      c_voff      = hot_pa[11:0];
      c_paddr_p1  = hot_pa[PA_BITS-1:3] + PA_ADJ_W'(1);
      c_paddr_m1  = hot_pa[PA_BITS-1:3] - PA_ADJ_W'(1);
      c_func3     = r2[2:0];
      c_snap_idx  = r2[8:3];
      c_snap_flag = r2[9];
      c_spec_ok   = r2[10];
      c_ld_ss_v   = r2[11];
      c_ld_ssid   = r2[16:12];

      // Drive standalone lp_out with varied popcount densities (very sparse to dense)
      case (cyc & 7)
        0: o_meta_empty = rng_next() & rng_next() & rng_next() & rng_next(); // ~4 bits
        1: o_meta_empty = rng_next() & rng_next() & rng_next();              // ~8 bits
        2: o_meta_empty = rng_next() & rng_next();                           // ~16 bits
        3: o_meta_empty = (64'd1 << r2[22:17]) | (64'd1 << r2[28:23]);       // 1..2 bits
        4: o_meta_empty = (64'd1 << r2[22:17]) | (64'd1 << r2[28:23]) |
                          (64'd1 << r2[34:29]) | (64'd1 << r2[40:35]) |
                          (64'd1 << r2[46:41]) | (64'd1 << r2[52:47]);       // up to 6 bits
        5: o_meta_empty = ~(rng_next() & rng_next() & rng_next());           // ~56 bits
        6: o_meta_empty = rng_next() << (r2[58:53]);                         // high-only bits
        default: o_meta_empty = rng_next();                                  // ~32 bits
      endcase
      o_meta_free_cnt_q = r2[63:57];
      o_rq_empty        = r0[23:0];
      o_tail_tag_q      = r0[30:24];
      o_stq_free_q      = r0[37:31];
      o_ccount_q        = r0[44:38];
      o_wcb_any_valid   = r0[45];

      // Drive integrated lp_l2 (respecting SVA invariants on pl12)
      l2_pipe_st  = r1[LQ-1:0];
      l2_can_spec = r2[20:17];
      for (int e = 0; e < LQ; e++) l2_ldq_ep[e] = r0[3:0] ^ EPW'(e);
      l2_wcb_valid = r2[24:21];
      for (int k = 0; k < NWCB; k++) begin
        logic [63:0] rk;
        rk = rng_next();
        l2_wcb_line[k]  = (k == 0) ? hot_pa[PA_BITS-1:6] : ((k == 1) ? (hot_pa[PA_BITS-1:6] + LINEW'(1)) : rk[LINEW-1:0]);
        l2_wcb_bmask[k] = rng_next();
        for (int w = 0; w < 8; w++) l2_wcb_data[k][w*64 +: 64] = rng_next();
      end
      for (int p = 0; p < NLD; p++) begin
        logic [63:0] rp;
        logic [PA_BITS-1:0] pa_p;
        logic [2:0] f3_p;
        rp = rng_next();
        f3_p = rp[26:24];
        pa_p = rp[0] ? hot_pa : {hot_pg, hot_pa[11:6], rp[6:1]};
        case (f3_p[1:0])
          2'b01: pa_p[0]   = 1'b0;
          2'b10: pa_p[1:0] = 2'b00;
          2'b11: pa_p[2:0] = 3'b000;
          default: ;
        endcase
        l2_pl12[p]           = '0;
        l2_pl12[p].v         = rp[7];
        l2_pl12[p].ldq       = LQW'(rp[12:8] % LQ);
        l2_pl12[p].epoch     = rp[16:13];
        l2_pl12[p].tlb       = (rp[18:17] == 2'd3) ? PL12_TLB_HIT : rp[18:17];
        l2_pl12[p].mmio      = (rp[21:19] == 3'd0);
        l2_pl12[p].dcblk     = rp[22];
        l2_pl12[p].bloom     = rp[23];
        l2_pl12[p].paddr     = pa_p;
        l2_pl12[p].voff      = pa_p[11:0];
        l2_pl12[p].paddr_p1  = pa_p[PA_BITS-1:3] + PA_ADJ_W'(1);
        l2_pl12[p].paddr_m1  = pa_p[PA_BITS-1:3] - PA_ADJ_W'(1);
        l2_pl12[p].func3     = f3_p;
        l2_pl12[p].snap_idx  = rp[32:27];
        l2_pl12[p].snap_flag = rp[33];
        l2_pl12[p].ss_v      = rp[34];
        l2_pl12[p].ssid      = rp[39:35];
      end

      check_cam("RAND");
      check_out("RAND");
      #1;
      check_l2(cyc);
      @(posedge clk);
    end

    if (err_cnt == 0) begin
      $display("W7-B EQ PASS: lp_cam (%0d dir + %0d rand), lp_out (%0d dir + %0d rand), lp_l2 (%0d cyc) 0 mismatches!",
               cam_directed, NVEC, out_directed, NVEC, NVEC);
      $finish;
    end else begin
      $fatal(1, "W7-B EQ FAIL: %0d errors", err_cnt);
    end
  end

endmodule

`default_nettype wire
