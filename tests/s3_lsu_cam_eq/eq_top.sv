// Equivalence & Alias-Safety Testbench for S3 (S3a lp_cam/lp_l2 + S3b lp_rawq).
// Proves:
//   1. lp_cam bit-exact match against independent S3a behavioral golden model (NVEC vectors)
//   2. S3a Zero-False-Negative & Alias-Safety Invariant vs full 36-bit PA reference (every true older match is
//      caught with rank(dut) >= rank(ref), and any younger Stage-1 false alias cleanly parks in RC_HOLD in L2b
//      with fb_false=1 while non-aliasing MDP false waits return L2_RDY with fb_false=1).
//   3. lp_rawq bit-exact match against independent S3b behavioral golden model + Zero-False-Negative Invariant
//      against full 36-bit PA overlap (over naturally-aligned cacheable loads/stores, NVEC_RAWQ cycles).
`default_nettype none

module eq_top;
  import ttg_cfg_pkg::*;
  import lp_pkg::*;
  import ttg_util_pkg::ttg_rob_younger;

  parameter int NVEC      = 100000;
  parameter int NVEC_RAWQ = 40000;

  logic clk;
  logic rst_n;
  initial clk = 1'b0;
  always #5 clk = ~clk;

  // =========================================================================
  // 1. Standalone lp_cam + lp_l2 (S3a)
  // =========================================================================
  logic [11:0]             c_voff;
  logic [2:0]              c_func3;
  logic [PA_BITS-1:0]      c_paddr;
  logic [S3A_PPN_HW-1:0]   c_l_ppn_h;
  logic [8:0]              c_paddr_m1_lo;
  logic [SQW-1:0]          c_snap_idx, c_head;
  logic                    c_snap_flag, c_head_flag;
  logic [SQ-1:0]           c_head_ge_q, c_alive_w;
  lp_stq_t                 c_sq [SQ];
  logic [S3A_PPN_HW-1:0]   c_sq_ppn_h [SQ];
  logic                    c_spec_ok, c_ld_ss_v;
  logic [SSIDW-1:0]        c_ld_ssid;

  logic                    dut_cand_v, dut_unk, dut_mdp;
  logic [SQW-1:0]          dut_cand;
  logic [SQW:0]            dut_lotag;

  assign c_l_ppn_h     = s3a_ppn_h6(c_paddr[PA_BITS-1:12]);
  assign c_paddr_m1_lo = c_paddr[11:3] - 9'd1;
  always_comb begin
    for (int j = 0; j < SQ; j++) c_sq_ppn_h[j] = s3a_ppn_h6(c_sq[j].paddr[PA_BITS-1:12]);
  end

  lp_cam u_dut_cam (
    .voff(c_voff), .func3(c_func3),
    .l_ppn_h(c_l_ppn_h), .paddr_m1_lo(c_paddr_m1_lo),
    .snap_idx(c_snap_idx), .snap_flag(c_snap_flag),
    .head(c_head), .head_ge_q(c_head_ge_q), .head_flag(c_head_flag),
    .alive_w(c_alive_w), .sq(c_sq), .sq_ppn_h(c_sq_ppn_h),
    .spec_ok(c_spec_ok), .ld_ss_v(c_ld_ss_v), .ld_ssid(c_ld_ssid),
    .cand_v(dut_cand_v), .cand(dut_cand), .unk(dut_unk), .mdp_blk(dut_mdp), .lo_tag(dut_lotag)
  );

  lp_pl12_t              l2_pl12 [NLD];
  logic [LQ-1:0]         l2_pipe_st;
  logic [EPW-1:0]        l2_ldq_ep [LQ];
  logic [NLD-1:0]        l2_can_spec;
  logic [NWCB-1:0]       l2_wcb_valid;
  logic [LINEW-1:0]      l2_wcb_line [NWCB];
  logic [DST_STRB_W-1:0] l2_wcb_bmask [NWCB];
  logic [DST_DATA_W-1:0] l2_wcb_data [NWCB];

  lp_pl2b_t              dut_pl2b [NLD];
  logic [NLD-1:0]        dut_cam_en, dut_cam_unk, dut_cam_mdp, dut_wbd;
  logic [SQW:0]          dut_cam_lo [NLD];
  lp_l2dec_t             dut_deca [NLD], dut_decb [NLD];
  logic [XLEN_BITS-1:0]  dut_fwd [NLD];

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

  // =========================================================================
  // 2. Standalone lp_rawq (S3b)
  // =========================================================================
  logic                rq_flush, rq_mispred;
  logic [ROBW-1:0]     rq_dec_rob_idx, rq_rb_head_rob_idx;
  logic                rq_dec_rob_flag;
  logic [SQW:0]        rq_head_tag;
  logic                rq_unk_any;
  logic [SQ-1:0]       rq_has_older_unk;
  logic [NST-1:0]      rq_sc_v;
  logic [SQW-1:0]      rq_sc_rank [NST];
  lp_sta_chk_t         rq_sta_chk_q [NST];
  lp_pl12_t            rq_pl12 [NLD];
  logic [LQ-1:0]       rq_pipe_st;
  lp_ldq_t             rq_ldq_q [LQ];
  logic [NLD-1:0]      rq_cam_unk;
  logic [SQW:0]        rq_cam_lo_tag [NLD];
  logic [RAWQ-1:0]     rq_mdp_trn_keep;

  logic [NLD-1:0]      dut_can_spec;
  logic [RAWQW-1:0]    dut_l2a_slot [NLD];
  lp_rawq_t            dut_rawq_o [RAWQ];
  logic [RAWQ-1:0]     dut_rawq_v_o, dut_vio_new;
  lp_vio_req_t         dut_vio_req [NST];

  lp_rawq u_dut_rawq (
    .clk(clk), .rst_n(rst_n),
    .flush(rq_flush), .mispred(rq_mispred),
    .dec_rob_idx(rq_dec_rob_idx), .dec_rob_flag(rq_dec_rob_flag),
    .rb_head_rob_idx(rq_rb_head_rob_idx),
    .head_tag(rq_head_tag), .unk_any(rq_unk_any), .has_older_unk(rq_has_older_unk),
    .sc_v(rq_sc_v), .sc_rank(rq_sc_rank), .sta_chk_q(rq_sta_chk_q),
    .pl12(rq_pl12), .pipe_st(rq_pipe_st), .ldq_q(rq_ldq_q),
    .cam_unk(rq_cam_unk), .cam_lo_tag(rq_cam_lo_tag),
    .mdp_trn_keep(rq_mdp_trn_keep),
    .can_spec(dut_can_spec), .l2a_rawq_slot(dut_l2a_slot),
    .rawq_o(dut_rawq_o), .rawq_v_o(dut_rawq_v_o),
    .vio_new(dut_vio_new), .vio_req(dut_vio_req)
  );

  // Full 36-bit PA shadow table for S3b zero-false-negative invariant check
  logic [PA_BITS-1:0]  sh_pa [RAWQ];
  logic [2:0]          sh_f3 [RAWQ];
  logic [PA_BITS-1:0]  st_full_pa [NST];
  logic [2:0]          st_full_f3 [NST];

  // PRNG (xorshift64*)
  logic [63:0] rng;
  function automatic logic [63:0] next_rng();
    logic [63:0] x;
    x = rng;
    x = x ^ (x >> 12);
    x = x ^ (x << 25);
    x = x ^ (x >> 27);
    rng = x;
    return x * 64'h2545F4914F6CDD1D;
  endfunction

  function automatic logic [2:0] align_off3(input logic [2:0] raw, input logic [1:0] sz);
    case (sz)
      2'b00:   return raw;
      2'b01:   return {raw[2:1], 1'b0};
      2'b10:   return {raw[2], 2'b00};
      default: return 3'b000;
    endcase
  endfunction

  function automatic logic range_ovl36(input logic [PA_BITS-1:0] la, input logic [2:0] lf3,
                                       input logic [PA_BITS-1:0] sa, input logic [2:0] sf3);
    logic [PA_BITS:0] l0, l1, s0, s1;
    l0 = {1'b0, la};
    l1 = l0 + (PA_BITS+1)'(ld_width13(lf3));
    s0 = {1'b0, sa};
    s1 = s0 + (PA_BITS+1)'(ld_width13(sf3));
    return !(l1 <= s0 || l0 >= s1);
  endfunction

  function automatic logic range_ovl12(input logic [11:0] lo, input logic [2:0] lf3,
                                       input logic [11:0] so, input logic [2:0] sf3);
    logic [12:0] l0, l1, s0, s1;
    l0 = {1'b0, lo};
    l1 = l0 + ld_width13(lf3);
    s0 = {1'b0, so};
    s1 = s0 + ld_width13(sf3);
    return !(l1 <= s0 || l0 >= s1);
  endfunction

  // Independent golden behavioral models for S3a and Full-36b STQ CAM
  task automatic eval_cam_golden(
    input  logic [PA_BITS-1:0] lpaddr,
    input  logic [2:0]         lfunc3,
    input  logic [SQW-1:0]     snap_idx,
    input  logic               snap_flag,
    input  logic [SQW-1:0]     head,
    input  logic               head_flag,
    input  int                 stq_cnt,
    input  logic               spec_ok,
    input  logic               ld_ss_v,
    input  logic [SSIDW-1:0]   ld_ssid,
    output logic               g_s3_v,
    output logic [SQW-1:0]     g_s3_cand,
    output logic               g_s3_unk,
    output logic               g_s3_mdp,
    output logic [SQW:0]       g_s3_lotag,
    output logic               g_f36_v,
    output logic [SQW-1:0]     g_f36_cand,
    output int                 g_f36_rank,
    output int                 g_s3_rank
  );
    int h, b, dist_hb, older;
    int best_s3, best_f36, unk_rk_s3;
    logic best_s3_unk;
    logic [SQW:0] t;

    h = (head_flag ? SQ : 0) + int'(head);
    b = (snap_flag ? SQ : 0) + int'(snap_idx);
    dist_hb = (b + 2 * SQ - h) % (2 * SQ);
    older = (dist_hb < stq_cnt) ? dist_hb : stq_cnt;

    best_s3     = -1;
    best_f36    = -1;
    unk_rk_s3   = -1;
    best_s3_unk = 1'b0;
    g_s3_v      = 1'b0;
    g_s3_cand   = '0;
    g_f36_v     = 1'b0;
    g_f36_cand  = '0;

    for (int rk = 0; rk < older; rk++) begin
      int j;
      logic is_unk, ss_blk, hit_s3, hit_f36;
      logic [7:0] lb8;
      logic [14:0] sb15;
      logic eq0_c0, ls1_cm, h6_eq;
      j = (int'(head) + rk) % SQ;
      if (c_sq[j].suppress) continue;
      is_unk = !c_sq[j].va_v;
      ss_blk = ld_ss_v && c_sq[j].ss_v && (ld_ssid == c_sq[j].ssid);
      if (is_unk) begin
        if (spec_ok && !ss_blk) begin
          unk_rk_s3 = rk;
          continue;
        end
        hit_s3  = 1'b1;
        hit_f36 = 1'b1;
      end else begin
        lb8    = byte_mask8(lpaddr[2:0], lfunc3);
        sb15   = byte_mask15(c_sq[j].paddr[2:0], c_sq[j].func3);
        eq0_c0 = (c_sq[j].paddr[11:3] == lpaddr[11:3]) && |(lb8 & sb15[7:0]);
        ls1_cm = (lpaddr[11:3] != 9'd0) && (c_sq[j].paddr[11:3] == (lpaddr[11:3] - 9'd1)) &&
                 |(lb8[6:0] & sb15[14:8]);
        h6_eq  = (s3a_ppn_h6(c_sq[j].paddr[PA_BITS-1:12]) == s3a_ppn_h6(lpaddr[PA_BITS-1:12]));
        hit_s3 = (eq0_c0 && (!c_sq[j].pa_v || h6_eq)) || ls1_cm;
        if (c_sq[j].pa_v)
          hit_f36 = range_ovl36(lpaddr, lfunc3, c_sq[j].paddr, c_sq[j].func3);
        else
          hit_f36 = range_ovl12(lpaddr[11:0], lfunc3, c_sq[j].vaddr[11:0], c_sq[j].func3);
      end
      if (hit_s3) begin
        best_s3     = rk;
        best_s3_unk = is_unk;
        g_s3_v      = 1'b1;
        g_s3_cand   = SQW'(j);
      end
      if (hit_f36) begin
        best_f36   = rk;
        g_f36_v    = 1'b1;
        g_f36_cand = SQW'(j);
      end
    end

    g_s3_unk   = (unk_rk_s3 > best_s3);
    g_s3_mdp   = g_s3_v && best_s3_unk && spec_ok;
    t          = g_s3_v ? (SQW+1)'((h + best_s3 + 1) % (2 * SQ)) : (SQW+1)'(h);
    g_s3_lotag = t;
    g_f36_rank = best_f36;
    g_s3_rank  = best_s3;
  endtask

  longint s3a_vecs, s3a_true_hits, s3a_false_alias, s3a_hidden_true, s3a_l2b_ppn_hold, s3a_l2b_mdp_rdy;
  longint s3b_cyc, s3b_checks, s3b_true_vios, s3b_fp_vios, s3b_fp_rot_hit, s3b_stride201_fp;

  initial begin
    rng = 64'h9E3779B97F4A7C15;
    rst_n = 1'b0;
    c_voff = '0; c_func3 = '0; c_paddr = '0;
    c_snap_idx = '0; c_head = '0; c_snap_flag = 1'b0; c_head_flag = 1'b0;
    c_head_ge_q = '0; c_alive_w = '0; c_spec_ok = 1'b0; c_ld_ss_v = 1'b0; c_ld_ssid = '0;
    for (int j = 0; j < SQ; j++) c_sq[j] = '0;
    for (int p = 0; p < NLD; p++) l2_pl12[p] = '0;
    l2_pipe_st = '0;
    for (int e = 0; e < LQ; e++) l2_ldq_ep[e] = '0;
    l2_can_spec = '0; l2_wcb_valid = '0;
    for (int w = 0; w < NWCB; w++) begin
      l2_wcb_line[w] = '0; l2_wcb_bmask[w] = '0; l2_wcb_data[w] = '0;
    end
    rq_flush = 1'b0; rq_mispred = 1'b0;
    rq_dec_rob_idx = '0; rq_dec_rob_flag = 1'b0; rq_rb_head_rob_idx = '0;
    rq_head_tag = '0; rq_unk_any = 1'b0; rq_has_older_unk = '0;
    rq_sc_v = '0;
    for (int k = 0; k < NST; k++) begin
      rq_sc_rank[k] = '0; rq_sta_chk_q[k] = '0; st_full_pa[k] = '0; st_full_f3[k] = '0;
    end
    for (int p = 0; p < NLD; p++) begin rq_pl12[p] = '0; rq_cam_lo_tag[p] = '0; end
    rq_pipe_st = '0; rq_cam_unk = '0; rq_mdp_trn_keep = '0;
    for (int e = 0; e < LQ; e++) rq_ldq_q[e] = '0;
    for (int r = 0; r < RAWQ; r++) begin sh_pa[r] = '0; sh_f3[r] = '0; end

    s3a_vecs = 0; s3a_true_hits = 0; s3a_false_alias = 0; s3a_hidden_true = 0;
    s3a_l2b_ppn_hold = 0; s3a_l2b_mdp_rdy = 0;
    s3b_cyc = 0; s3b_checks = 0; s3b_true_vios = 0; s3b_fp_vios = 0;
    s3b_fp_rot_hit = 0; s3b_stride201_fp = 0;

    repeat (3) @(posedge clk);
    rst_n = 1'b1;
    @(posedge clk);

    // =========================================================================
    // PHASE 1: S3a lp_cam + lp_l2 randomized equivalence & alias safety
    // =========================================================================
    for (int t = 0; t < NVEC; t++) begin
      logic [63:0] r0, r1;
      int cnt, older_dist;
      logic [PPN_BITS-1:0] base_ppn;
      logic [8:0] base_off9;
      logic [1:0] lsz;
      logic [2:0] loff3;
      logic g_s3_v, g_s3_unk, g_s3_mdp, g_f36_v;
      logic [SQW-1:0] g_s3_cand, g_f36_cand;
      logic [SQW:0] g_s3_lotag;
      int g_f36_rank, g_s3_rank;

      r0 = next_rng();
      r1 = next_rng();

      c_head      = r0[5:0];
      c_head_flag = r0[6];
      cnt         = int'(r0[12:7]);
      if (r0[13] && cnt == 0) cnt = SQ;  // exercise full STQ (count=64)
      older_dist  = (cnt == 0) ? 0 : int'(r0[19:14]) % (cnt + 1);
      c_snap_idx  = SQW'((int'(c_head) + older_dist) % SQ);
      c_snap_flag = (((int'(c_head) + older_dist) >= SQ) ? !c_head_flag : c_head_flag);
      c_spec_ok   = r0[20];
      c_ld_ss_v   = r0[21];
      c_ld_ssid   = r0[22 +: SSIDW];

      base_ppn  = 24'h080020 ^ r1[23:0];
      base_off9 = r1[32:24];
      lsz       = r1[34:33];
      loff3     = align_off3(r1[37:35], lsz);
      c_func3   = {r1[38], lsz};
      c_paddr   = {base_ppn, base_off9, loff3};
      c_voff    = c_paddr[11:0];

      c_alive_w = '0;
      for (int j = 0; j < SQ; j++) begin
        c_head_ge_q[j] = (SQW'(j) >= c_head);
        c_sq[j]        = '0;
      end
      for (int rk = 0; rk < cnt; rk++) begin
        int j;
        logic [63:0] rs;
        logic [PPN_BITS-1:0] sppn;
        logic [8:0] soff9;
        logic [1:0] ssz;
        logic [2:0] soff3;
        logic pa_v, va_v;
        j = (int'(c_head) + rk) % SQ;
        c_alive_w[j] = 1'b1;
        rs = next_rng();
        c_sq[j].suppress = (rs[3:0] == 4'h0);
        va_v             = (rs[6:4] != 3'b000);
        pa_v             = va_v && (rs[8:7] != 2'b00);
        c_sq[j].va_v     = va_v;
        c_sq[j].pa_v     = pa_v;
        c_sq[j].data_v   = rs[9];
        c_sq[j].lrsc     = (rs[13:10] == 4'hF);
        c_sq[j].sc_pass  = rs[14];
        c_sq[j].ss_v     = rs[15];
        c_sq[j].ssid     = rs[16 +: SSIDW];
        ssz              = rs[26:25];
        // Heavily bias store addresses toward exact match, 6b-PPN alias collision, 4KB alias, and misaligned !pa_v
        case (rs[30:27])
          4'd0, 4'd1: begin  // exact PA match
            sppn  = base_ppn;
            soff9 = base_off9;
            soff3 = pa_v ? align_off3(rs[33:31], ssz) : rs[33:31];
          end
          4'd2, 4'd3, 4'd4: begin  // deliberate 6b XOR-PPN collision (diff = 0x041 or 0x082 or 0x104)
            sppn  = base_ppn ^ ((rs[34] ? 24'h000041 : 24'h000082) << rs[36:35]);
            soff9 = base_off9;
            soff3 = pa_v ? align_off3(rs[33:31], ssz) : rs[33:31];
          end
          4'd5: begin  // 4KB VA[11:3] alias (different 6b PPN hash)
            sppn  = base_ppn ^ 24'h000001;
            soff9 = base_off9;
            soff3 = pa_v ? align_off3(rs[33:31], ssz) : rs[33:31];
          end
          4'd6: begin  // adjacent -8B (exercise !pa_v misaligned cm overlap)
            sppn  = base_ppn;
            soff9 = base_off9 - 9'd1;
            soff3 = pa_v ? align_off3(rs[33:31], ssz) : rs[33:31];
          end
          default: begin  // random
            sppn  = rs[59:36];
            soff9 = rs[44:36];
            soff3 = pa_v ? align_off3(rs[33:31], ssz) : rs[33:31];
          end
        endcase
        c_sq[j].func3 = {1'b0, ssz};
        c_sq[j].paddr = {sppn, soff9, soff3};
        c_sq[j].vaddr = {28'd0, sppn, soff9, soff3};  // F6: vaddr[11:0] == paddr[11:0]
        c_sq[j].data  = rs;
      end

      #1;
      eval_cam_golden(c_paddr, c_func3, c_snap_idx, c_snap_flag, c_head, c_head_flag,
                      cnt, c_spec_ok, c_ld_ss_v, c_ld_ssid,
                      g_s3_v, g_s3_cand, g_s3_unk, g_s3_mdp, g_s3_lotag,
                      g_f36_v, g_f36_cand, g_f36_rank, g_s3_rank);
      s3a_vecs++;

      // 1. Bit-exact match against S3a golden model
      if (dut_cand_v !== g_s3_v || (g_s3_v && dut_cand !== g_s3_cand) ||
          dut_unk !== g_s3_unk || dut_mdp !== g_s3_mdp || dut_lotag !== g_s3_lotag) begin
        $fatal(1, "S3a lp_cam mismatch vec=%0d: dut=(v=%b c=%0d u=%b m=%b lt=%h) gold=(v=%b c=%0d u=%b m=%b lt=%h)",
               t, dut_cand_v, dut_cand, dut_unk, dut_mdp, dut_lotag,
               g_s3_v, g_s3_cand, g_s3_unk, g_s3_mdp, g_s3_lotag);
      end

      // 2. Zero-false-negative & rank-dominance invariant vs full 36-bit PA reference
      if (g_f36_v) begin
        s3a_true_hits++;
        if (!dut_cand_v) begin
          $fatal(1, "S3a FALSE NEGATIVE vec=%0d: ref_cand=%0d (rank=%0d) missed by lp_cam!", t, g_f36_cand, g_f36_rank);
        end
        if (g_s3_rank < g_f36_rank) begin
          $fatal(1, "S3a RANK VIOLATION vec=%0d: dut_rank=%0d < ref_rank=%0d!", t, g_s3_rank, g_f36_rank);
        end
      end

      // 3. Drive lp_l2 L2a -> L2b every 10th vector (and on EVERY false alias / hidden-true case!)
      if ((dut_cand_v && (!g_f36_v || dut_cand != g_f36_cand)) || (t % 10 == 0)) begin
        logic is_false_alias;
        is_false_alias = dut_cand_v && c_sq[dut_cand].va_v && c_sq[dut_cand].pa_v &&
                         !range_ovl36(c_paddr, c_func3, c_sq[dut_cand].paddr, c_sq[dut_cand].func3);
        if (is_false_alias) begin
          s3a_false_alias++;
          if (g_f36_v) s3a_hidden_true++;
        end

        l2_pl12[0]           = '0;
        l2_pl12[0].v         = 1'b1;
        l2_pl12[0].ldq       = 5'd3;
        l2_pl12[0].epoch     = 4'd5;
        l2_pl12[0].tlb       = PL12_TLB_HIT;
        l2_pl12[0].mmio      = 1'b0;
        l2_pl12[0].paddr     = c_paddr;
        l2_pl12[0].paddr_p1  = c_paddr[PA_BITS-1:3] + PA_ADJ_W'(1);
        l2_pl12[0].paddr_m1  = c_paddr[PA_BITS-1:3] - PA_ADJ_W'(1);
        l2_pl12[0].voff      = c_paddr[11:0];
        l2_pl12[0].func3     = c_func3;
        l2_pl12[0].snap_idx  = c_snap_idx;
        l2_pl12[0].snap_flag = c_snap_flag;
        l2_pl12[0].ss_v      = c_ld_ss_v;
        l2_pl12[0].ssid      = c_ld_ssid;
        l2_pipe_st           = '0;
        l2_pipe_st[3]        = 1'b1;
        l2_ldq_ep[3]         = 4'd5;
        l2_can_spec[0]       = c_spec_ok;

        @(posedge clk);
        #1;
        // Now L2b has latched cand (if dut_cand_v == 1)
        if (is_false_alias) begin
          if (dut_decb[0].act !== L2_PARK || dut_decb[0].cause !== RC_HOLD ||
              dut_decb[0].blk !== dut_cand || dut_decb[0].fb_false !== 1'b1) begin
            $fatal(1, "S3a L2b alias guard FAIL vec=%0d: expected RC_HOLD(blk=%0d, fb_false=1), got act=%0d cause=%0d blk=%0d fb_false=%b",
                   t, dut_cand, dut_decb[0].act, dut_decb[0].cause, dut_decb[0].blk, dut_decb[0].fb_false);
          end
          s3a_l2b_ppn_hold++;
        end else if (dut_cand_v && !c_sq[dut_cand].va_v) begin
          // Simulate MDP false wait resolving next cycle to a NON-aliasing PA -> must return L2_RDY + fb_false=1!
          c_sq[dut_cand].va_v  = 1'b1;
          c_sq[dut_cand].pa_v  = 1'b1;
          c_sq[dut_cand].paddr = {c_paddr[PA_BITS-1:12], c_paddr[11:3] ^ 9'h055, 3'b000};
          c_sq[dut_cand].vaddr = {28'd0, c_sq[dut_cand].paddr};
          c_sq[dut_cand].func3 = 3'b011;
          #1;
          if (dut_decb[0].act !== L2_RDY || dut_decb[0].fb_false !== 1'b1) begin
            $fatal(1, "S3a L2b MDP false-wait FAIL vec=%0d: expected L2_RDY(fb_false=1), got act=%0d cause=%0d fb_false=%b",
                   t, dut_decb[0].act, dut_decb[0].cause, dut_decb[0].fb_false);
          end
          s3a_l2b_mdp_rdy++;
        end
        l2_pl12[0].v = 1'b0;
      end
    end

    // =========================================================================
    // PHASE 2: S3b lp_rawq randomized zero-false-negative & hash-collision test
    // =========================================================================
    // Reset cleanly before Phase 2
    rst_n = 1'b0;
    @(posedge clk);
    #1;
    rst_n = 1'b1;
    @(posedge clk);
    #1;

    // Hot address pool shared across cycles so STA checks heavily hit live lp_rawq entries
    begin
      logic [PPN_BITS-1:0] hot_ppn [4];
      logic [8:0]          hot_off9 [4];
      for (int h = 0; h < 4; h++) begin
        logic [63:0] rh;
        rh = next_rng();
        hot_ppn[h]  = 24'h080020 ^ {16'd0, rh[7:0]};
        hot_off9[h] = rh[16:8];
      end

    for (int cyc = 0; cyc < NVEC_RAWQ; cyc++) begin
      logic [63:0] r0, r1;
      logic [RAWQ-1:0] exp_vio_new;
      logic [PPN_BITS-1:0] base_ppn;
      logic [8:0] base_off9;

      r0 = next_rng();
      r1 = next_rng();
      if ((cyc & 31) == 0) begin
        int slot;
        slot = int'(r1[1:0]);
        hot_ppn[slot]  = 24'h080020 ^ {16'd0, r1[9:2]};
        hot_off9[slot] = r1[18:10];
      end
      base_ppn  = hot_ppn[r0[1:0]];
      base_off9 = hot_off9[r0[1:0]];

      rq_flush           = (r0[23:17] == 7'd0);
      rq_mispred         = !rq_flush && (r0[27:24] == 4'd0);
      rq_dec_rob_idx     = r0[35:28];
      rq_dec_rob_flag    = r0[36];
      rq_rb_head_rob_idx = r0[44:37];
      rq_head_tag        = r0[51:45];
      rq_unk_any         = r0[52];
      rq_has_older_unk   = next_rng() | next_rng();  // keep entries alive long enough for STA hits
      rq_mdp_trn_keep    = next_rng();

      // Drive 4 L2a speculative load allocations (naturally-aligned cacheable loads)
      rq_pipe_st = '0;
      for (int p = 0; p < NLD; p++) begin
        logic [63:0] rp;
        logic [1:0] lsz;
        logic [2:0] loff3;
        logic [PPN_BITS-1:0] lppn;
        logic [8:0] loff9;
        rp = next_rng();
        rq_pl12[p]         = '0;
        rq_pl12[p].v       = rp[0];
        rq_pl12[p].ldq     = LQW'(p);
        rq_pl12[p].epoch   = 4'd1;
        rq_pl12[p].tlb     = PL12_TLB_HIT;
        rq_pl12[p].mmio    = 1'b0;
        rq_pl12[p].lrsc    = 1'b0;
        rq_pl12[p].rob_idx = rp[8:1];
        rq_pl12[p].rob_flag= rp[9];
        rq_pl12[p].snap_idx= rp[15:10];
        rq_pl12[p].snap_flag = rp[16];
        rq_pl12[p].mdp     = rp[17 +: MDPW];
        lsz                = rp[28:27];
        loff3              = align_off3(rp[31:29], lsz);
        case (rp[34:32])
          3'd0, 3'd1: begin lppn = base_ppn;                loff9 = base_off9; end
          3'd2:       begin lppn = base_ppn ^ 24'h000201;   loff9 = base_off9; end // unrotated 9b stride
          3'd3:       begin lppn = base_ppn ^ 24'h000208;   loff9 = base_off9; end // exact rotated 9b collision!
          default:    begin lppn = base_ppn ^ {16'd0, rp[42:35]}; loff9 = rp[51:43]; end
        endcase
        rq_pl12[p].paddr   = {lppn, loff9, loff3};
        rq_pl12[p].func3   = {rp[52], lsz};
        rq_pipe_st[p]      = 1'b1;
        rq_ldq_q[p].epoch  = 4'd1;
        rq_cam_lo_tag[p]   = rq_head_tag;
      end
      #1;
      for (int p = 0; p < NLD; p++) begin
        logic [63:0] ru;
        ru = next_rng();
        rq_cam_unk[p] = ru[0] && dut_can_spec[p];
      end

      // Drive 3 STA post-DTLB checks (naturally-aligned cacheable stores)
      for (int k = 0; k < NST; k++) begin
        logic [63:0] rk;
        logic [1:0] ssz;
        logic [2:0] soff3;
        logic [PPN_BITS-1:0] sppn;
        logic [8:0] soff9;
        rk = next_rng();
        rq_sc_v[k]    = rk[0];
        rq_sc_rank[k] = rk[6:1];
        ssz           = rk[8:7];
        soff3         = align_off3(rk[11:9], ssz);
        case (rk[14:12])
          3'd0, 3'd1: begin sppn = base_ppn;              soff9 = base_off9; end
          3'd2:       begin sppn = base_ppn ^ 24'h000201; soff9 = base_off9; end
          3'd3:       begin sppn = base_ppn ^ 24'h000208; soff9 = base_off9; end
          default:    begin sppn = base_ppn ^ {16'd0, rk[22:15]}; soff9 = rk[31:23]; end
        endcase
        st_full_pa[k]        = {sppn, soff9, soff3};
        st_full_f3[k]        = {1'b0, ssz};
        rq_sta_chk_q[k]      = '0;
        rq_sta_chk_q[k].v    = rq_sc_v[k];
        rq_sta_chk_q[k].pa_h = s3b_rawq_hash18(st_full_pa[k]);
        rq_sta_chk_q[k].bmask= byte_mask8(soff3, st_full_f3[k]);
        rq_sta_chk_q[k].mdp  = rk[32 +: MDPW];
      end

      #1;
      // Check S3b bit-exactness AND zero-false-negative invariant against 36-bit shadow table
      exp_vio_new = '0;
      for (int r = 0; r < RAWQ; r++) begin
        if (dut_rawq_o[r].v && !dut_rawq_o[r].vio) begin
          logic [SQW:0] d_raw, lo_diff;
          logic any_s3b, any_true;
          d_raw    = {dut_rawq_o[r].snap_flag, dut_rawq_o[r].snap_idx} - rq_head_tag;
          lo_diff  = dut_rawq_o[r].spec_lo_tag - rq_head_tag;
          any_s3b  = 1'b0;
          any_true = 1'b0;
          for (int k = 0; k < NST; k++) begin
            logic in_win, ov_h, ov_true;
            in_win = rq_sc_v[k] &&
                     (lo_diff[SQW] || (rq_sc_rank[k] >= lo_diff[SQW-1:0])) &&
                     (d_raw[SQW]   || (rq_sc_rank[k] <  d_raw[SQW-1:0]));
            if (!in_win) continue;
            s3b_checks++;
            ov_h    = (s3b_rawq_hash18(sh_pa[r]) == rq_sta_chk_q[k].pa_h) &&
                      |(byte_mask8(sh_pa[r][2:0], sh_f3[r]) & rq_sta_chk_q[k].bmask);
            ov_true = range_ovl36(sh_pa[r], sh_f3[r], st_full_pa[k], st_full_f3[k]);
            if (ov_true && !ov_h) begin
              $fatal(1, "S3b FALSE NEGATIVE cyc=%0d r=%0d k=%0d: lpa=%h lf3=%b spa=%h sf3=%b",
                     cyc, r, k, sh_pa[r], sh_f3[r], st_full_pa[k], st_full_f3[k]);
            end
            if (ov_true) s3b_true_vios++;
            else if (ov_h) begin
              logic [PPN_BITS-1:0] pdiff;
              pdiff = sh_pa[r][PA_BITS-1:12] ^ st_full_pa[k][PA_BITS-1:12];
              s3b_fp_vios++;
              if (pdiff == 24'h000208) s3b_fp_rot_hit++;
              if (pdiff == 24'h000201) s3b_stride201_fp++;
            end
            any_s3b  = any_s3b  || ov_h;
            any_true = any_true || ov_true;
          end
          exp_vio_new[r] = any_s3b;
        end
      end

      if (dut_vio_new !== exp_vio_new) begin
        for (int r = 0; r < RAWQ; r++) begin
          if (dut_vio_new[r] !== exp_vio_new[r]) begin
            $display("  DIFF r=%0d: dut_v=%b vio=%b dut_pah=%h sh_pah=%h dut_bm=%h sh_bm=%h snap=%b/%0d lo=%h htag=%h",
                     r, dut_rawq_o[r].v, dut_rawq_o[r].vio, dut_rawq_o[r].pa_h, s3b_rawq_hash18(sh_pa[r]),
                     dut_rawq_o[r].bmask, byte_mask8(sh_pa[r][2:0], sh_f3[r]),
                     dut_rawq_o[r].snap_flag, dut_rawq_o[r].snap_idx, dut_rawq_o[r].spec_lo_tag, rq_head_tag);
          end
        end
        $fatal(1, "S3b lp_rawq vio_new mismatch cyc=%0d: dut=%h exp=%h", cyc, dut_vio_new, exp_vio_new);
      end

      // Update full-PA shadow table on clock edge matching lp_rawq allocation
      begin
        logic [RAWQW-1:0] alloc_s [NLD];
        logic [NLD-1:0]   alloc_en;
        for (int p = 0; p < NLD; p++) begin
          logic pkill;
          pkill = rq_flush || (rq_mispred && ttg_rob_younger(rq_pl12[p].rob_idx, rq_pl12[p].rob_flag,
                                                             rq_dec_rob_idx, rq_dec_rob_flag));
          alloc_en[p] = rq_pl12[p].v && !pkill && rq_cam_unk[p];
          alloc_s[p]  = dut_l2a_slot[p];
        end
        @(posedge clk);
        #1;
        for (int p = 0; p < NLD; p++) begin
          if (alloc_en[p]) begin
            sh_pa[alloc_s[p]] = rq_pl12[p].paddr;
            sh_f3[alloc_s[p]] = rq_pl12[p].func3;
          end
        end
      end
      s3b_cyc++;
    end
    end

    if (s3a_false_alias == 0 || s3a_hidden_true == 0 || s3a_l2b_ppn_hold == 0 || s3a_l2b_mdp_rdy == 0) begin
      $fatal(1, "S3a insufficient corner-case coverage: false=%0d hidden=%0d hold=%0d mdp_rdy=%0d",
             s3a_false_alias, s3a_hidden_true, s3a_l2b_ppn_hold, s3a_l2b_mdp_rdy);
    end
    if (s3b_true_vios == 0 || s3b_fp_rot_hit == 0 || s3b_stride201_fp != 0) begin
      $fatal(1, "S3b hash coverage/rotation failure: true=%0d fp_rot=%0d stride201_fp=%0d",
             s3b_true_vios, s3b_fp_rot_hit, s3b_stride201_fp);
    end

    $display("PASS s3_lsu_cam_eq:");
    $display("  S3a: vecs=%0d true_hits=%0d false_alias=%0d hidden_true=%0d l2b_ppn_hold=%0d l2b_mdp_rdy=%0d FN=0",
             s3a_vecs, s3a_true_hits, s3a_false_alias, s3a_hidden_true, s3a_l2b_ppn_hold, s3a_l2b_mdp_rdy);
    $display("  S3b: cyc=%0d checks=%0d true_vios=%0d fp_vios=%0d fp_rot208=%0d fp_stride201=%0d FN=0",
             s3b_cyc, s3b_checks, s3b_true_vios, s3b_fp_vios, s3b_fp_rot_hit, s3b_stride201_fp);
    $finish;
  end
endmodule
`default_nettype wire
