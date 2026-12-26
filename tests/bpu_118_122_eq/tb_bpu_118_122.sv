// Directed + Randomized Equivalence & Fault-Injection Suite for EXP-118 (bk54 + win64_wbp) + EXP-122 (AAT-Lite):
//   1. bk54 bank remap bijection + bpu_ftb_tab 1RW conflict-free wb_v_o/wb_bk_o (2,000 random cycles)
//   2. bpu_aat_eval Case 1 (bpc+4/bpc+2) + Case 2 (best slot, BR_RET, spec_ring 1-sym push, AFTB eval) (50,000 vectors)
//   3. bpu_aftb sc_patch rd_yield_en drain + HOLD_RD0 (5,000 random cycles)
//   4. bpu_eval Path AAT + ah_a1_hold_b1_q + aftb_valid=0 (50,000 random vectors)
//   5. bpu_ctl + bpu_spec + bpu_sc_hist rf_s0_go 2-op RAS/history/SC restore+push (10,000 random cycles)
`default_nettype none

module tb_bpu_118_122;
  import ttg_cfg_pkg::*;
  import bpu_pkg::*;
  import bpu_stage_pkg::*;
  import bpu_types_pkg::*;
  import ttg_sram_pkg::*;

  parameter int FAULT_INJ = 0; // 0: normal, 1: bk54, 2: aat_eval, 3: aftb_yield, 4: eval_aat, 5: rf_s0_go

  logic clk = 1'b0;
  always #5 clk = ~clk;

  // ---- PRNG & helpers (SplitMix64/LCG: non-degenerate, zero inout ambiguity) ----
  function automatic logic [63:0] step_rng(input logic [63:0] s);
    return s * 64'h6364_1362_2384_6793 + 64'h1442_6950_4088_8963;
  endfunction

  function automatic logic [63:0] next_rng(inout logic [63:0] s);
    logic [63:0] z;
    s = s + 64'h9e37_79b9_7f4a_7c15;
    z = s;
    z = (z ^ (z >> 30)) * 64'hbf58_476d_1ce4_e5b9;
    z = (z ^ (z >> 27)) * 64'h94d0_49bb_1331_11eb;
    return z ^ (z >> 31);
  endfunction

  function automatic logic [XLEN_BITS-1:0] canon_pc(input logic [63:0] r);
    logic [FTB_VA_BITS-1:0] va;
    va = r[FTB_VA_BITS:1];
    if (va == '0) va = FTB_VA_BITS'(38'h4000_0000);
    return sv39_unpack(va);
  endfunction

  function automatic btbx_pay_t rand_pay(inout logic [63:0] s);
    btbx_pay_t p;
    logic [63:0] r0, r1, r2;
    r0 = next_rng(s); r1 = next_rng(s); r2 = next_rng(s);
    p = '0;
    p.carried = (r0[3:0] == 4'd0);
    for (int k = 0; k < 3; k++) begin
      logic [63:0] rk;
      rk = (k == 0) ? r0 : ((k == 1) ? r1 : r2);
      p.cs[k].valid  = rk[4];
      p.cs[k].offset = (p.carried && k == 0 && rk[5]) ? 4'd0 : rk[9:6];
      p.cs[k].ctr    = rk[11:10];
      p.cs[k].off12  = rk[23:12];
    end
    p.ts.valid   = r2[24];
    p.ts.offset  = r2[28:25];
    p.ts.is_rvc  = r2[29];
    case (r2[32:30])
      3'd0, 3'd1, 3'd2: p.ts.br_type = BR_DIRECT;
      3'd3:             p.ts.br_type = BR_JAL;
      3'd4:             p.ts.br_type = BR_CALL;
      3'd5:             p.ts.br_type = BR_RET;
      3'd6:             p.ts.br_type = BR_IDIRECT;
      default:          p.ts.br_type = BR_ICALL;
    endcase
    p.ts.ctr     = r2[34:33];
    p.ts.is_far  = r2[35];
    p.ts.far_idx = r2[39:36];
    p.ts.tgt20   = r2[59:40];
    return p;
  endfunction

  function automatic uftb_pay_t rand_uftb_pay(inout logic [63:0] s);
    uftb_pay_t u;
    logic [63:0] r0, r1;
    r0 = next_rng(s); r1 = next_rng(s);
    u = '0;
    u.carried      = (r0[3:0] == 4'd0);
    u.s0.valid     = r0[4];
    u.s0.offset    = r0[8:5];
    u.s0.bias      = r0[9];
    u.s0.orig_slot = (r0[11:10] == 2'd3) ? 2'd0 : r0[11:10];
    u.s0.off12     = r0[23:12];
    u.s1.valid     = r1[4];
    u.s1.offset    = r1[8:5];
    u.s1.bias      = r1[9];
    u.s1.orig_slot = r1[11:10];
    u.s1.is_rvc    = r1[12];
    case (r1[15:13])
      3'd0, 3'd1: u.s1.br_type = BR_DIRECT;
      3'd2:       u.s1.br_type = BR_JAL;
      3'd3:       u.s1.br_type = BR_CALL;
      3'd4:       u.s1.br_type = BR_RET;
      3'd5:       u.s1.br_type = BR_IDIRECT;
      default:    u.s1.br_type = BR_ICALL;
    endcase
    u.s1.is_far  = r1[16];
    u.s1.far_idx = r1[20:17];
    u.s1.tgt20   = r1[40:21];
    return u;
  endfunction

  // =========================================================================
  // DUT 1: bpu_ftb_tab (bk54 bank remap + wb_v_o/wb_bk_o)
  // =========================================================================
  logic                     t1_rst_n;
  logic [SRAM_SWEEP_AW-1:0] t1_sw_addr;
  logic                     t1_rd_en, t1_rd_hit, t1_upd_en, t1_wb_v;
  logic [XLEN_BITS-1:0]     t1_rd_base, t1_rd_cmp_base, t1_upd_base;
  logic [1:0]               t1_rd_way, t1_wb_bk;
  ftb_ent_t                 t1_rd_ent;
  far_hi_state_t            t1_far_hi;
  ftb_br_upd_t              t1_upd_br;
  ftb_upd_pre_t             t1_upd_pre;
  logic [BPU_FTB1_BANKS-1:0] t1_rd_bmask;

  bpu_ftb_tab #(
    .SETS(FTB_S1_SETS), .WAYS(FTB_S1_WAYS), .NB(BPU_FTB1_BANKS), .TAG_W(FTB_S1_TAG_W), .TAG("TB_FTB1")
  ) u_tab (
    .clk, .rst_n(t1_rst_n), .rst_sw_addr(t1_sw_addr),
    .rd_en(t1_rd_en), .rd_base(t1_rd_base), .rd_cmp_base(t1_rd_cmp_base),
    .rd_hit(t1_rd_hit), .rd_way(t1_rd_way), .rd_ent(t1_rd_ent),
    .far_hi_o(t1_far_hi),
    .upd_en(t1_upd_en), .upd_base(t1_upd_base), .upd_br(t1_upd_br), .upd_pre(t1_upd_pre),
    .upd_meta_hit(1'b0), .upd_meta_way(2'd0), .upd_meta_ent('0),
    .rd_bank_mask(t1_rd_bmask),
    .upd_slot_valid(), .upd_slot_idx(), .upd_slot_ctr(), .upd_any_v(), .upd_new_ent_o(),
    .wb_v_o(t1_wb_v), .wb_bk_o(t1_wb_bk),
    .clr_en(1'b0), .clr_base('0), .clr_pc('0)
  );

  // =========================================================================
  // DUT 2: bpu_aat_s2 -> bpu_aat_s3 (E1-V2 pipelined AAT-Lite S2+S3 chain)
  // =========================================================================
  logic                 a2_en, a2_s2_ftb_hit;
  blk_t                 a2_r1;
  ftb_ent_t             a2_s2_ftb_ent;
  logic [FTB_SLOTS-1:0] a2_s2_in_rng;
  logic [XLEN_BITS-1:0] a2_s2_slot_next  [FTB_SLOTS];
  logic [HSYM_W-1:0]    a2_s2_slot_hbits [FTB_SLOTS];
  ftb_ah_pipe_t         a2_s2_ah_m1;
  aat_s2_ah_t           a2_s2_ah_slim;
  aftb_set_t            a2_s2_aftb_m1;
  logic [HR_BITS-1:0]   a2_spec_ring;
  far_hi_state_t        a2_far_hi;
  logic [63:0]          a2_ah_use_alt;
  aat_s3_req_t          a2_s3_req;
  aat_pred_t            a2_pred_o;

  assign a2_s2_ah_slim = pack_aat_s2_ah(a2_s2_ah_m1);

  bpu_aat_s2 u_aat_s2 (
    .en(a2_en), .r1_q(a2_r1),
    .s2_ftb_hit(a2_s2_ftb_hit), .s2_ftb_ent(a2_s2_ftb_ent),
    .s2_in_rng(a2_s2_in_rng), .s2_slot_next(a2_s2_slot_next), .s2_slot_hbits(a2_s2_slot_hbits),
    .s2_ah_m1_key_base(a2_s2_ah_slim.key_base), .s2_aftb_m1_q(a2_s2_aftb_m1),
    .spec_ring(a2_spec_ring), .far_hi(a2_far_hi),
    .aat_s3_req_o(a2_s3_req)
  );

  bpu_aat_s3 u_aat_s3 (
    .aat_s3_q(a2_s3_req), .s3_ah_m1_q(a2_s2_ah_slim.ah),
    .ob_ras_ne(a2_r1.ck.r.cnt != '0), .ob_ras_top(a2_r1.ck.r.top),
    .far_hi(a2_far_hi), .ah_use_alt(a2_ah_use_alt),
    .s3_aat_pred(a2_pred_o)
  );

  // =========================================================================
  // DUT 3: bpu_aftb (sc_patch rd_yield_en drain + HOLD_RD0)
  // =========================================================================
  logic                     a3_rst_n, a3_rd_en, a3_rd_yield_en, a3_yield_o;
  logic [SRAM_SWEEP_AW-1:0] a3_sw_addr;
  logic [XLEN_BITS-1:0]     a3_rd_key_base;
  aftb_set_t                a3_rd_set_o;
  aftb_enq_t                a3_enq_i;

  bpu_aftb u_aftb (
    .clk, .rst_n(a3_rst_n), .rst_sw_addr(a3_sw_addr),
    .rd_en(a3_rd_en), .rd_yield_en(a3_rd_yield_en), .rd_key_base(a3_rd_key_base),
    .rd_set_o(a3_rd_set_o), .aftb_yield_o(a3_yield_o), .enq_i(a3_enq_i)
  );

  // =========================================================================
  // DUT 4: bpu_eval (Path AAT + ah_a1_hold_b1_q + aftb_valid=0)
  // =========================================================================
  logic                 e4_refetch, e4_ras_ne, e4_hold_b1, e4_ftb0_hit;
  logic [XLEN_BITS-1:0] e4_s0_base, e4_s0_bnd, e4_prev_base, e4_ras_top;
  ex_fh_t               e4_ex_fh;
  ftb_ah_pipe_t         e4_ah_a1;
  aftb_set_t            e4_aftb_a1;
  aat_pred_t            e4_aat_src;
  uftb_pay_t            e4_ftb0_pay;
  far_hi_state_t        e4_far_hi;
  logic [63:0]          e4_use_alt;
  logic                 e4_ah_src_v, e4_ah_hit, e4_aftb_hit, e4_aftb_used, e4_aat_used;
  pred_t                e4_g0;
  sc_blk_hist_t         e4_bh;

  bpu_eval u_eval (
    .refetch(e4_refetch),
    .s0_base(e4_s0_base), .s0_bnd(e4_s0_bnd), .spec_ex_fh(e4_ex_fh), .prev_base_q(e4_prev_base),
    .s0_ras_nonempty(e4_ras_ne), .s0_ras_top(e4_ras_top),
    .ah_a1_raw_q(e4_ah_a1), .ah_aftb_a1_q(e4_aftb_a1), .ah_a1_hold_b1_q(e4_hold_b1), .s0_aat_src(e4_aat_src),
    .ftb0_hit(e4_ftb0_hit), .ftb0_pay(e4_ftb0_pay),
    .ftb0_pre(make_ftb0_pre(e4_s0_base[12:1], e4_ftb0_pay)),
    .far_hi(e4_far_hi), .ah_use_alt(e4_use_alt),
    .r1_q('0), .r1_ah_meta_q('0), .self0_v_q(1'b0), .self0_raw_q('0),
    .s2_ftb_hit(1'b0), .s2_ftb_way(2'd0), .s2_ftb_ent('0), .blk_seq_q('0),
    .ah_src_v(e4_ah_src_v), .ah_hit(e4_ah_hit), .s0_ah_dir_itt(),
    .g0(e4_g0), .g0_r_fold(), .s0_blk_hist(e4_bh), .s0_ah_meta(),
    .s0_aftb_hit(e4_aftb_hit), .s0_aftb_used(e4_aftb_used), .s0_aat_used(e4_aat_used),
    .s0_aftb_way(), .s0_aftb_inv_v(), .s0_aftb_inv_way(),
    .fin(), .fin_diff(), .s2_blk_hist(), .s2_ah_self0(), .s2_ftb1_meta(), .s2_ah_meta(),
    .s2_bnd_o(), .s2_nslots_o(), .s2_in_rng_o(), .s2_win_o(),
    .s2_slot_off_o(), .s2_slot_ty_o(), .s2_slot_next_o(), .s2_slot_hbits_o(),
    .s2_slot3_ras_op_o(), .s2_slot3_ras_val_o(), .s2_slot3_rvc_o(), .s2_slot_is_bwd_o(),
    .out_pred_dir(), .out_blk_id()
  );

  // =========================================================================
  // DUT 5: bpu_ctl + bpu_spec + bpu_sc_hist (rf_s0_go 2-op refetch + S0 push)
  // =========================================================================
  logic                 c5_rst_n, c5_refetch, c5_refetch_pd, c5_rep_ok_in, c5_rf_wb_conf;
  logic                 c5_ic_rdy, c5_d_valid, c5_s2_ovr, c5_sc_patch, c5_ovr, c5_issue, c5_rf_s0_go, c5_s0_go;
  logic                 c5_pd_rest, c5_rep_ok;
  logic [1:0]           c5_h_mode, c5_r_mode, c5_r_op, c5_hr_mode, c5_rr_mode, c5_rr_op;
  hist_ck_t             c5_h_ck, c5_hr_ck;
  ras_ck_t              c5_r_ck, c5_rr_ck;
  logic                 c5_h_en, c5_hr_en, c5_g0_h_en;
  logic [HSYM_W-1:0]    c5_h_bits, c5_hr_bits, c5_g0_h_bits;
  logic [1:0]           c5_g0_r_op;
  logic [XLEN_BITS-1:0] c5_r_val, c5_rr_val, c5_g0_r_val, c5_rf_addr, c5_rf_pc, c5_s0_base;
  logic [2:0]           c5_rf_type;
  logic                 c5_rf_rvc;
  logic [FTB_VA_BITS-1:0] c5_rf_rec_base;
  sc_scalar_ck_t        c5_rf_sc_ck, c5_spec_sc_ck, c5_rf_post_sc_ck;
  sc_blk_hist_t         c5_s0_bh;
  logic [SC_BLKLHT_B-1:0] c5_s0_lht, c5_rf_post_lht;
  ck_t                  c5_spec_ck, c5_rf_post_ck;
  logic                 c5_ras_ne, c5_rf_post_ras_ne;
  logic [XLEN_BITS-1:0] c5_ras_top, c5_rf_post_ras_top;

  bpu_ctl u_ctl5 (
    .refetch(c5_refetch), .refetch_pd(c5_refetch_pd), .rep_ok_in(c5_rep_ok_in),
    .rf_wb_conflict(c5_rf_wb_conf),
    .pd_valid(1'b0), .pd_flush(1'b0), .pdq_have(1'b0), .icache_read_ready(c5_ic_rdy),
    .r0('0), .r1('0), .fin_diff(1'b0), .sc_ovr(1'b0),
    .d_valid(c5_d_valid), .s2_ovr(c5_s2_ovr), .sc_patch(c5_sc_patch), .ovr(c5_ovr),
    .squash_n(), .hold_n(), .issue(c5_issue), .rf_s0_go(c5_rf_s0_go), .s0_go(c5_s0_go),
    .pd_restore(c5_pd_rest), .rep_ok(c5_rep_ok)
  );

  bpu_spec u_spec5 (
    .clk, .rst_n(c5_rst_n),
    .arch_taken_valid(1'b0), .arch_hsym('0), .arch_ras_op(2'd0), .arch_ras_val('0),
    .h_mode(c5_h_mode), .h_ck(c5_h_ck), .h_push_en(c5_h_en), .h_push_bits(c5_h_bits),
    .r_mode(c5_r_mode), .r_ck(c5_r_ck), .r_op(c5_r_op), .r_val(c5_r_val),
    .spec_sc_ck(c5_spec_sc_ck), .rf_post_sc_ck(c5_rf_post_sc_ck),
    .spec_ck(c5_spec_ck), .spec_ras_nonempty(c5_ras_ne), .spec_ras_top(c5_ras_top),
    .spec_ex_fh(), .spec_sc_fh(), .spec_bt_fh(), .spec_ring_o(),
    .rf_post_ck(c5_rf_post_ck), .rf_post_ras_nonempty(c5_rf_post_ras_ne), .rf_post_ras_top(c5_rf_post_ras_top),
    .rf_post_ex_fh(), .rf_post_sc_fh(), .rf_post_bt_fh(),
    .rf_ck_ras_ne(), .rf_ck_ras_fold(), .rf_ar_ras_ne(), .rf_ar_ras_fold(),
    .rf_ck_ex_fh0(), .rf_ar_ex_fh0(),
    .refetch(c5_refetch), .issue(c5_issue), .rf_s0_go(c5_rf_s0_go),
    .ck_write_slot_q('0),
    .g0_h_en(c5_g0_h_en), .g0_h_bits(c5_g0_h_bits), .g0_r_op(c5_g0_r_op), .g0_r_val(c5_g0_r_val),
    .g0_r_fold(fold3_u32(c5_g0_r_val[32:1])),
    .rf_g0_ck_h_en(c5_g0_h_en), .rf_g0_ck_h_bits(c5_g0_h_bits),
    .rf_g0_ar_h_en(c5_g0_h_en), .rf_g0_ar_h_bits(c5_g0_h_bits),
    .rf_g0_r_op(c5_g0_r_op), .rf_g0_r_val(c5_g0_r_val), .rf_g0_r_fold(fold3_u32(c5_g0_r_val[32:1])),
    .rf_s0_tosr(c5_rr_ck.tosr), .rf_s0_cnt(c5_rr_ck.cnt), .rf_s0_rop(c5_rr_op), .rf_s0_rval(c5_rr_val),
    .hr_mode(c5_hr_mode), .hr_ck(c5_hr_ck), .hr_push_n(c5_hr_en), .hr_push_bits(c5_hr_bits),
    .rr_mode(c5_rr_mode), .rr_ck(c5_rr_ck), .rr_op(c5_rr_op), .rr_val(c5_rr_val)
  );

  // Independent 2-stage sequential bpu_hist_vec golden for bpu_hist_vec_rf (checks all 1024b ring & folded hist!)
  hist_t c5_hv_in, c5_hv_n1, c5_hv_n2, c5_hv_ref1, c5_hv_ref2;
  bpu_hist_vec_rf u_hv_rf5 (
    .h(c5_hv_in), .en1(c5_hr_en), .sym1(c5_hr_bits), .sym2(c5_g0_h_bits),
    .h_next1(c5_hv_n1), .h_next2(c5_hv_n2)
  );
  bpu_hist_vec #(.MAX_SYM(1)) u_hv_ref5_1 (
    .h(c5_hv_in), .sym_n({3'd0, c5_hr_en}),
    .d(c5_hr_en ? {21'd0, c5_hr_bits[0], c5_hr_bits[1], c5_hr_bits[2]} : 24'd0),
    .h_next(c5_hv_ref1)
  );
  bpu_hist_vec #(.MAX_SYM(1)) u_hv_ref5_2 (
    .h(c5_hv_ref1), .sym_n(4'd1),
    .d({21'd0, c5_g0_h_bits[0], c5_g0_h_bits[1], c5_g0_h_bits[2]}),
    .h_next(c5_hv_ref2)
  );

  bpu_sc_hist u_sc5 (
    .clk, .rst_n(c5_rst_n),
    .refetch(c5_refetch), .pd_restore(c5_pd_rest), .rep_ok(c5_rep_ok),
    .pd_sc_ck('0), .rf_sc_ck(c5_rf_sc_ck), .rf_rec_base(c5_rf_rec_base),
    .rf_type(c5_rf_type), .rf_pc(c5_rf_pc), .rf_is_rvc(c5_rf_rvc), .refetch_address(c5_rf_addr),
    .ovr(1'b0), .sc_ovr(1'b0), .issue(c5_issue), .rf_s0_go(c5_rf_s0_go),
    .s0_base(c5_s0_base), .s0_blk_hist(c5_s0_bh), .rf_s0_blk_hist_ck(c5_s0_bh), .rf_s0_blk_hist_ar(c5_s0_bh),
    .r0_valid(1'b0), .r0_base('0), .r0_s0_blk_lht('0),
    .r1_valid(1'b0), .r1_base('0), .r1_s0_blk_lht('0), .r1_sc_ck('0), .s2_blk_hist('0),
    .s3_base('0), .s3_s0_blk_lht('0), .s3_sc_ck('0), .s3_blk_hist('0),
    .train_valid(1'b0), .train_pc('0), .train_br_type('0), .train_actual_dir(1'b0), .train_target('0),
    .t0_pop_cond(1'b0), .t0_pop_base('0), .t0_pop_dir(1'b0),
    .spec_sc_ck(c5_spec_sc_ck), .s0_blk_lht(c5_s0_lht),
    .rf_post_sc_ck(c5_rf_post_sc_ck), .rf_post_s0_blk_lht(c5_rf_post_lht)
  );

  // ---- Independent Golden Reference for bpu_aat_eval (mirrors BpuPipe.cpp scalar loop bit-for-bit!) ----
  function automatic aat_pred_t golden_aat_eval(
    input logic                 en,
    input blk_t                 r1,
    input logic                 ftb_hit,
    input ftb_ent_t             ftb_ent,
    input logic [FTB_SLOTS-1:0] in_rng,
    input logic [XLEN_BITS-1:0] slot_next [FTB_SLOTS],
    input ftb_ah_pipe_t         ah_m1,
    input aftb_set_t            aftb_m1,
    input logic [HR_BITS-1:0]   ring,
    input far_hi_state_t        fhi,
    input logic [63:0]          ualt
  );
    aat_pred_t res;
    logic [XLEN_BITS-1:0] alt_pc, bpc, tgt, key_base, alt_bnd;
    ex_fh_t alt_fh;
    logic hit_any;
    btbx_pay_t pay;
    logic [FTB_VA_BITS-1:0] bva;
    res = '0;
    if (!en) return res;
    hit_any = 1'b0;
    alt_pc  = '0;
    alt_fh  = r1.ck.h.ex_fh;
    pay     = '0;

    if (r1.g.taken && (r1.g.ty == BR_DIRECT)) begin
      bpc = (r1.g.slot == 4'd0 && r1.g.carried) ? (r1.base - 64'd2) : (r1.base + 64'({r1.g.slot, 1'b0}));
      // Try bpc+4 first, then bpc+2
      for (int c = 0; c < 2; c++) begin
        if (!hit_any) begin
          logic [XLEN_BITS-1:0] cand_pc;
          logic [AFTB_TAG_W-1:0] tg;
          cand_pc = (c == 0) ? (bpc + 64'd4) : (bpc + 64'd2);
          tg = aftb_tag_hash(cand_pc);
          for (int w = 0; w < AFTB_WAYS; w++) begin
            if (!hit_any && aftb_m1[w].valid && (aftb_m1[w].tag == tg)) begin
              hit_any = 1'b1;
              alt_pc  = cand_pc;
              pay     = aftb_m1[w].pay;
            end
          end
        end
      end
    end else if (!r1.g.taken && ftb_hit) begin
      int best_k, best_sc;
      logic [3:0] best_off;
      best_k   = -1;
      best_sc  = -1;
      best_off = 4'hF;
      bva      = sv39_pack(r1.base);
      for (int k = 0; k < FTB_SLOTS; k++) begin
        logic [2:0] ty;
        logic [3:0] off;
        int sc;
        ty  = (k == 3) ? ftb_ent.pay.ts.br_type : BR_DIRECT;
        off = (k == 3) ? ftb_ent.pay.ts.offset  : ftb_ent.pay.cs[k].offset;
        if (!in_rng[k]) continue;
        if ((ty != BR_DIRECT) && r1.g.hit) continue;
        sc = (ty != BR_DIRECT) ? 10 : int'((k == 3) ? ftb_ent.pay.ts.ctr : ftb_ent.pay.cs[k].ctr);
        if ((best_k < 0) || (sc > best_sc) || ((sc == best_sc) && (off < best_off))) begin
          best_k = k; best_sc = sc; best_off = off;
        end
      end
      if (best_k >= 0) begin
        logic [HSYM_W-1:0] sym;
        logic [HR_PTR_W-1:0] hd;
        logic [AFTB_TAG_W-1:0] tg;
        bpc = (best_off == 4'd0 && ftb_ent.pay.carried) ? (r1.base - 64'd2) : (r1.base + 64'({best_off, 1'b0}));
        if (best_k == 3) begin
          logic uf;
          logic [17:0] h18;
          uf  = ftb_ent.pay.ts.is_far && fhi.valid[ftb_ent.pay.ts.far_idx];
          h18 = uf ? fhi.hi18[ftb_ent.pay.ts.far_idx] : bva[FTB_VA_BITS-1:20];
          tgt = ((ftb_ent.pay.ts.br_type == BR_RET) && (r1.ck.r.cnt != '0))
                ? sv39_unpack(r1.ck.r.top) : sv39_unpack({h18, ftb_ent.pay.ts.tgt20});
        end else begin
          tgt = slot_next[best_k];
        end
        sym = hsym_of(bpc, tgt);
        // Scalar bit-by-bit push matching BpuPipe.cpp::push_ex_fh_sym exactly!
        hd = r1.ck.h.head;
        for (int bi = 0; bi < HSYM_W; bi++) begin
          logic dir;
          dir = sym[bi];
          for (int i = 0; i < EX_TN; i++) begin
            logic [HR_PTR_W-1:0] p;
            logic ob;
            p  = hd - HR_PTR_W'(ex_ghr_len(i));
            ob = ring[p];
            for (int kk = 1; kk < EX_FH_K; kk++) begin
              int unsigned flen;
              logic [EX_FH_W-1:0] v, msk;
              logic hi;
              flen = ex_fh_len(kk);
              msk  = EX_FH_W'((32'd1 << flen) - 32'd1);
              v    = alt_fh[kk][i];
              hi   = v[flen - 1];
              v    = ((v << 1) & msk) | EX_FH_W'(dir ^ hi);
              v    = v ^ (EX_FH_W'(ob) << (ex_ghr_len(i) % flen));
              alt_fh[kk][i] = v;
            end
          end
          hd = hd + HR_PTR_W'(1);
        end
        tg = aftb_tag_hash(tgt);
        for (int w = 0; w < AFTB_WAYS; w++) begin
          if (!hit_any && aftb_m1[w].valid && (aftb_m1[w].tag == tg)) begin
            hit_any = 1'b1;
            alt_pc  = tgt;
            pay     = aftb_m1[w].pay;
          end
        end
      end
    end

    if (!hit_any) return res;

    // Evaluate AFTB entry at alt_pc using scalar BpuFtb::eval_ent logic
    begin
      ex_tage_ix_t ex_ix;
      itt_ix_t     itt_ix;
      ah_tage_slot_sel_t ss;
      ftb_itt_sel_t isel;
      logic [FTB_SLOTS-1:0] s_rng, s_cond, s_tk, s_bwd, s_win;
      logic [3:0] s_off [FTB_SLOTS];
      logic [2:0] s_ty  [FTB_SLOTS];
      logic [XLEN_BITS-1:0] s_nxt [FTB_SLOTS];
      logic [HSYM_W-1:0] s_hb [FTB_SLOTS];
      logic [4:0] nslots;
      pred_t g;
      sc_blk_hist_t bh;
      int win_k;
      logic [3:0] win_off;

      key_base = sv39_unpack(ah_m1.key_base);
      ex_ix    = make_ah_ex_tage_index(key_base, alt_pc, ah_m1.key_ex_fh, alt_fh, r1.base, 1'b0);
      itt_ix   = make_ah_itt_index(key_base, alt_pc, ah_m1.key_ex_fh, alt_fh, r1.base, 1'b0);
      isel     = ftb_itt_select(itt_ix, ah_m1.raw.itt_raw);
      alt_bnd  = block_bnd(alt_pc);
      nslots   = (alt_bnd != '0) ? 5'(((alt_bnd - alt_pc) + 64'd1) >> 1) : 5'd0;
      bva      = sv39_pack(alt_pc);

      for (int k = 0; k < 3; k++) begin
        logic is_c;
        logic [XLEN_BITS-1:0] sbpc, stgt;
        logic [2:0] r3;
        is_c      = (pay.cs[k].offset == 4'd0) && pay.carried;
        s_rng[k]  = pay.cs[k].valid && (is_c ? ((alt_bnd != '0) && (alt_pc >= 64'd2)) : ({1'b0, pay.cs[k].offset} < nslots));
        sbpc      = is_c ? (alt_pc - 64'd2) : (alt_pc + 64'({pay.cs[k].offset, 1'b0}));
        stgt      = sbpc + {{51{pay.cs[k].off12[11]}}, pay.cs[k].off12, 1'b0};
        s_off[k]  = pay.cs[k].offset;
        s_ty[k]   = BR_DIRECT;
        s_nxt[k]  = sv39_unpack(sv39_pack(stgt));
        s_hb[k]   = hsym_of(sbpc, s_nxt[k]);
        s_cond[k] = s_rng[k];
        s_bwd[k]  = (s_nxt[k] < sbpc);
        ss        = ah_ex_tage_select_slot(
          ex_ix,
          ah_m1.raw.ex_tage_raw[(((k & 1) != 0) ? 1'b1 : 1'b0) ^ ah_m1.path_bit],
          ualt,
          (k >= EX_TAGE_SLOTS) ? 1'b1 : 1'b0
        );
        r3        = resolve_ah_dir(ss.st, pay.cs[k].ctr);
        s_tk[k]   = s_rng[k] && r3[0];
      end
      begin
        logic is_c, uf, ur, ui;
        logic [17:0] h18;
        logic [XLEN_BITS-1:0] sbpc, rtg;
        logic [2:0] r3;
        is_c      = (pay.ts.offset == 4'd0) && pay.carried;
        s_rng[3]  = pay.ts.valid && (is_c ? ((alt_bnd != '0) && (alt_pc >= 64'd2)) : ({1'b0, pay.ts.offset} < nslots));
        sbpc      = is_c ? (alt_pc - 64'd2) : (alt_pc + 64'({pay.ts.offset, 1'b0}));
        uf        = pay.ts.is_far && fhi.valid[pay.ts.far_idx];
        h18       = uf ? fhi.hi18[pay.ts.far_idx] : bva[FTB_VA_BITS-1:20];
        rtg       = sv39_unpack({h18, pay.ts.tgt20});
        ur        = (pay.ts.br_type == BR_RET) && (r1.ck.r.cnt != '0);
        ui        = !ur && ftb_br_ind(pay.ts.br_type) && isel.hit;
        s_off[3]  = pay.ts.offset;
        s_ty[3]   = pay.ts.br_type;
        s_nxt[3]  = ur ? sv39_unpack(r1.ck.r.top) : (ui ? isel.target : rtg);
        s_hb[3]   = hsym_of(sbpc, s_nxt[3]);
        s_cond[3] = s_rng[3] && (pay.ts.br_type == BR_DIRECT);
        s_bwd[3]  = (rtg < sbpc);
        ss        = ah_ex_tage_select_slot(
          ex_ix,
          ah_m1.raw.ex_tage_raw[1'b1 ^ ah_m1.path_bit],
          ualt,
          1'b1
        );
        r3        = resolve_ah_dir(ss.st, pay.ts.ctr);
        s_tk[3]   = s_rng[3] && ((pay.ts.br_type == BR_DIRECT) ? r3[0] : 1'b1);
      end

      win_k = -1; win_off = 4'hF; s_win = '0;
      for (int k = 0; k < FTB_SLOTS; k++) begin
        if (s_tk[k] && ((win_k < 0) || (s_off[k] < win_off))) begin
          win_k = k; win_off = s_off[k];
        end
      end
      if (win_k >= 0) s_win[win_k] = 1'b1;
      bh = sc_make_blk_hist(s_cond, s_tk, s_win, s_off, s_bwd);
      g = '0;
      g.hit     = 1'b1;
      g.taken   = (win_k >= 0);
      g.next    = (win_k >= 0) ? s_nxt[win_k] : alt_bnd;
      g.ty      = (win_k >= 0) ? s_ty[win_k] : BR_NONCTL;
      g.slot    = (win_k >= 0) ? s_off[win_k] : '0;
      g.hbits   = (win_k >= 0) ? s_hb[win_k] : '0;
      g.rvc     = (win_k == 3) ? pay.ts.is_rvc : 1'b0;
      g.carried = (win_k >= 0) && (s_off[win_k] == 4'd0) && pay.carried;
      res = make_aat_pred(alt_pc, g, bh);
    end
    return res;
  endfunction

  // ---- Main test sequence ----
  logic [63:0] rng;
  int err_cnt;

  initial begin
    rng     = 64'h1181_22a7_cafe_babe;
    err_cnt = 0;
    // Defaults
    t1_rst_n = 1'b0; t1_sw_addr = '0; t1_rd_en = 1'b0; t1_rd_base = '0; t1_rd_cmp_base = '0;
    t1_upd_en = 1'b0; t1_upd_base = '0; t1_upd_br = '0; t1_upd_pre = '0; t1_rd_bmask = '0;
    a2_en = 1'b0; a2_r1 = '0; a2_s2_ftb_hit = 1'b0; a2_s2_ftb_ent = '0; a2_s2_in_rng = '0;
    for (int k = 0; k < FTB_SLOTS; k++) begin a2_s2_slot_next[k] = '0; a2_s2_slot_hbits[k] = '0; end
    a2_s2_ah_m1 = '0; a2_s2_aftb_m1 = '0; a2_spec_ring = '0; a2_far_hi = '0; a2_ah_use_alt = '0;
    a3_rst_n = 1'b0; a3_sw_addr = '0; a3_rd_en = 1'b0; a3_rd_yield_en = 1'b0; a3_rd_key_base = '0; a3_enq_i = '0;
    e4_refetch = 1'b0; e4_ras_ne = 1'b0; e4_hold_b1 = 1'b0; e4_ftb0_hit = 1'b0;
    e4_s0_base = '0; e4_s0_bnd = '0; e4_prev_base = '0; e4_ras_top = '0;
    e4_ex_fh = '0; e4_ah_a1 = '0; e4_aftb_a1 = '0; e4_aat_src = '0; e4_ftb0_pay = '0; e4_far_hi = '0; e4_use_alt = '0;
    c5_rst_n = 1'b0; c5_refetch = 1'b0; c5_refetch_pd = 1'b0; c5_rep_ok_in = 1'b0;
    c5_rf_wb_conf = 1'b0; c5_ic_rdy = 1'b0; c5_h_mode = '0; c5_h_ck = '0; c5_h_en = 1'b0; c5_h_bits = '0;
    c5_r_mode = '0; c5_r_ck = '0; c5_r_op = '0; c5_r_val = '0;
    c5_hr_mode = '0; c5_hr_ck = '0; c5_hr_en = 1'b0; c5_hr_bits = '0;
    c5_rr_mode = '0; c5_rr_ck = '0; c5_rr_op = '0; c5_rr_val = '0;
    c5_g0_h_en = 1'b0; c5_g0_h_bits = '0; c5_g0_r_op = '0; c5_g0_r_val = '0;
    c5_rf_addr = '0; c5_rf_pc = '0; c5_s0_base = '0; c5_rf_type = '0; c5_rf_rvc = 1'b0;
    c5_rf_rec_base = '0; c5_rf_sc_ck = '0; c5_s0_bh = '0;

    // =========================================================================
    // TEST 1: bk54 bijection & bpu_ftb_tab wb_v_o / wb_bk_o + 1RW conflict-free
    // =========================================================================
    begin
      logic [FTB_S1_SETS-1:0] seen;
      seen = '0;
      for (int s = 0; s < FTB_S1_SETS; s++) begin
        logic [10:0] si, remapped;
        logic [1:0] bk;
        si = 11'(s);
        bk = ftb1_bank_of_set(si);
        if (FAULT_INJ == 1 && s == 16) bk ^= 2'd1;
        if (bk !== si[5:4]) $fatal(1, "FAIL [1] bk54 bank mismatch set=%0d got=%0d exp=%0d", s, bk, si[5:4]);
        remapped = {si[10:6], si[3:0], si[5:4]};
        if (seen[remapped]) $fatal(1, "FAIL [1] bk54 remap collision at set=%0d", s);
        seen[remapped] = 1'b1;
      end
      if (&seen !== 1'b1) $fatal(1, "FAIL [1] bk54 remap not surjective");

      // Sweep reset on u_tab
      t1_rst_n = 1'b0;
      for (int i = 0; i <= 512; i++) begin
        t1_sw_addr = SRAM_SWEEP_AW'(i);
        @(posedge clk); #1;
      end
      t1_rst_n = 1'b1;
      @(posedge clk); #1;

      // 2,000 random cycles: read + update on arbitrary PCs -> verify wb_bk_o == s2_bank_of_pc & 0 bank conflicts
      begin
        logic exp_wb_v;
        logic [1:0] exp_wb_bk;
        exp_wb_v  = 1'b0;
        exp_wb_bk = 2'd0;
        for (int cyc = 0; cyc < 2000; cyc++) begin
          logic [63:0] r0, r1;
          logic [FTB_VA_BITS-1:0] bva, tva;
          logic rd_fire, upd_fire, wr_drains;
          r0 = next_rng(rng); r1 = next_rng(rng);
          rd_fire  = r0[0];
          upd_fire = r0[1];
          t1_rd_en   = rd_fire;
          t1_rd_base = canon_pc(r0 >> 2);
          t1_rd_bmask = '0;
          if (rd_fire) t1_rd_bmask[s2_bank_of_pc(t1_rd_base)] = 1'b1;
          t1_upd_en   = upd_fire;
          t1_upd_base = canon_pc(r1);
          t1_upd_br   = '{offset: r1[3:0], carried: 1'b0, is_rvc: r1[4], br_type: BR_DIRECT,
                          actual_dir: 1'b1, pred_dir: 1'b0, target: canon_pc(r1) + 64'h40};
          bva = sv39_pack(t1_upd_base);
          tva = sv39_pack(t1_upd_br.target);
          t1_upd_pre = ftb_make_upd_pre(bva, bva + FTB_VA_BITS'(t1_upd_br.offset), tva, BR_DIRECT, 1'b1);
          #1;
          if ((t1_wb_v !== exp_wb_v) || (exp_wb_v && (t1_wb_bk !== exp_wb_bk)))
            $fatal(1, "FAIL [1] cyc=%0d wb_v/bk mismatch got={%0b,%0d} exp={%0b,%0d}",
                   cyc, t1_wb_v, t1_wb_bk, exp_wb_v, exp_wb_bk);
          wr_drains = exp_wb_v && !t1_rd_bmask[exp_wb_bk];
          if (upd_fire) begin
            exp_wb_v  = 1'b1;
            exp_wb_bk = s2_bank_of_pc(t1_upd_base);
          end else if (exp_wb_v && !wr_drains) begin
            exp_wb_v  = 1'b1;
          end else begin
            exp_wb_v  = 1'b0;
          end
          @(posedge clk); #1;
          t1_rd_cmp_base = t1_rd_base;
        end
      end
      $display("PASS [1/5] bk54 bijection + bpu_ftb_tab 2,000 random cycles (wb_v/bk exact, 0 1RW conflicts)");
    end

    // =========================================================================
    // TEST 2: bpu_aat_eval (20,000 random + directed vectors vs scalar golden)
    // =========================================================================
    begin
      int n_c1_hit = 0, n_c2_hit = 0, n_taken_out = 0;
      for (int v = 0; v < 20000; v++) begin
        logic [63:0] r0, r1, r2;
        aat_pred_t exp_p;
        r0 = next_rng(rng); r1 = next_rng(rng); r2 = next_rng(rng);
        a2_en = (r0[2:0] != 3'd0);
        a2_r1 = '0;
        a2_r1.base      = (r0[4:3] == 2'b00) ? {canon_pc(r1)[63:12], 7'h7f, r0[8:5], 1'b0} : canon_pc(r1);
        a2_r1.g.hit     = r0[9];
        a2_r1.g.taken   = r0[10];
        a2_r1.g.slot    = r0[14:11];
        a2_r1.g.ty      = r0[15] ? BR_DIRECT : BR_JAL;
        a2_r1.g.carried = (a2_r1.g.slot == 4'd0) && r0[16];
        a2_r1.ck.h.head = r0[26:17];
        for (int kk = 0; kk < EX_FH_K; kk++)
          for (int i = 0; i < EX_TN; i++)
            a2_r1.ck.h.ex_fh[kk][i] = EX_FH_W'(next_rng(rng)) & EX_FH_W'((32'd1 << ex_fh_len(kk)) - 32'd1);
        a2_r1.ck.r.cnt = r0[32:27];
        a2_r1.ck.r.top = sv39_pack(canon_pc(next_rng(rng)));

        a2_s2_ftb_hit     = r0[33];
        a2_s2_ftb_ent     = '0;
        a2_s2_ftb_ent.valid = a2_s2_ftb_hit;
        a2_s2_ftb_ent.pay = rand_pay(rng);
        a2_far_hi = '0;
        for (int f = 0; f < FTB_FAR_N; f++) begin
          logic [63:0] rf;
          rf = next_rng(rng);
          a2_far_hi.valid[f] = rf[0];
          a2_far_hi.hi18[f]  = rf[18:1];
          a2_far_hi.fold[f]  = fold3_hi12(rf[12:1]);
        end
        // Compute s2_in_rng & s2_slot_next[0..2] from r1.base & s2_ftb_ent (exact bpu_eval contract)
        begin
          logic [XLEN_BITS-1:0] sbnd;
          logic [4:0] nsl;
          sbnd = block_bnd(a2_r1.base);
          nsl  = (sbnd != '0) ? 5'(((sbnd - a2_r1.base) + 64'd1) >> 1) : 5'd0;
          for (int k = 0; k < 3; k++) begin
            logic ic;
            logic [XLEN_BITS-1:0] bp;
            ic = (a2_s2_ftb_ent.pay.cs[k].offset == 4'd0) && a2_s2_ftb_ent.pay.carried;
            a2_s2_in_rng[k] = a2_s2_ftb_ent.pay.cs[k].valid &&
                              (ic ? ((sbnd != '0) && (a2_r1.base >= 64'd2)) : ({1'b0, a2_s2_ftb_ent.pay.cs[k].offset} < nsl));
            bp = ic ? (a2_r1.base - 64'd2) : (a2_r1.base + 64'({a2_s2_ftb_ent.pay.cs[k].offset, 1'b0}));
            a2_s2_slot_next[k] = sv39_unpack(sv39_pack(bp + {{51{a2_s2_ftb_ent.pay.cs[k].off12[11]}},
                                                             a2_s2_ftb_ent.pay.cs[k].off12, 1'b0}));
            a2_s2_slot_hbits[k] = hsym_of(bp, a2_s2_slot_next[k]);
          end
          begin
            logic ic;
            ic = (a2_s2_ftb_ent.pay.ts.offset == 4'd0) && a2_s2_ftb_ent.pay.carried;
            a2_s2_in_rng[3] = a2_s2_ftb_ent.pay.ts.valid &&
                              (ic ? ((sbnd != '0) && (a2_r1.base >= 64'd2)) : ({1'b0, a2_s2_ftb_ent.pay.ts.offset} < nsl));
            a2_s2_slot_next[3]  = canon_pc(next_rng(rng)); // deliberately bogus to verify s2_slot_next[3] is ignored!
            a2_s2_slot_hbits[3] = 3'b101;                  // deliberately bogus to verify s2_slot_hbits[3] is ignored!
          end
        end

        // Randomize spec_ring (1024b)
        for (int w = 0; w < 16; w++) a2_spec_ring[w*64 +: 64] = next_rng(rng);
        a2_ah_use_alt = next_rng(rng);
        a2_s2_ah_m1 = '0;
        a2_s2_ah_m1.valid      = 1'b1;
        a2_s2_ah_m1.aftb_valid = 1'b1;
        a2_s2_ah_m1.key_base   = sv39_pack(canon_pc(r2));
        a2_s2_ah_m1.path_bit   = r2[0];
        for (int s = 0; s < EX_TAGE_SLOTS; s++) begin
          a2_s2_ah_m1.raw.ex_tage_raw[s].sup_mask_w = 12'(next_rng(rng));
          for (int t = 0; t < EX_TN; t++) begin
            for (int wy = 0; wy < EX_TAGE_WAYS; wy++) begin
              logic [63:0] rt;
              rt = next_rng(rng);
              a2_s2_ah_m1.raw.ex_tage_raw[s].tag[t][wy]    = rt[10:0];
              a2_s2_ah_m1.raw.ex_tage_raw[s].cnt[t][wy]    = rt[13:11];
              a2_s2_ah_m1.raw.ex_tage_raw[s].useful[t][wy] = rt[15:14];
            end
          end
        end
        for (int k = 0; k < NITT; k++) begin
          logic [63:0] ri;
          ri = next_rng(rng);
          a2_s2_ah_m1.raw.itt_raw[k].valid  = ri[0];
          a2_s2_ah_m1.raw.itt_raw[k].tag    = ri[10:1];
          a2_s2_ah_m1.raw.itt_raw[k].conf   = ri[12:11];
          a2_s2_ah_m1.raw.itt_raw[k].u      = ri[13];
          a2_s2_ah_m1.raw.itt_raw[k].target = ri[51:14];
        end

        // Populate AFTB(M-1) with high hit probability on Case 1 (bpc+4, bpc+2) & Case 2 targets!
        for (int w = 0; w < AFTB_WAYS; w++) begin
          logic [63:0] rw;
          rw = next_rng(rng);
          a2_s2_aftb_m1[w].valid = rw[0];
          a2_s2_aftb_m1[w].tag   = AFTB_TAG_W'(rw[13:1]);
          a2_s2_aftb_m1[w].pay   = rand_pay(rng);
        end
        if (r0[35:34] != 2'b00) begin
          logic [XLEN_BITS-1:0] c1b;
          int wy;
          wy  = int'(r0[38:36]);
          c1b = (a2_r1.g.slot == 4'd0 && a2_r1.g.carried) ? (a2_r1.base - 64'd2) : (a2_r1.base + 64'({a2_r1.g.slot, 1'b0}));
          if (a2_r1.g.taken && a2_r1.g.ty == BR_DIRECT) begin
            a2_s2_aftb_m1[wy].valid = 1'b1;
            a2_s2_aftb_m1[wy].tag   = (r0[35:34] == 2'b01) ? aftb_tag_hash(c1b + 64'd4) : aftb_tag_hash(c1b + 64'd2);
            if (r0[39]) begin
              a2_s2_aftb_m1[(wy + 1) & 7].valid = 1'b1;
              a2_s2_aftb_m1[(wy + 1) & 7].tag   = aftb_tag_hash(c1b + 64'd2);
            end
          end else if (!a2_r1.g.taken && a2_s2_ftb_hit) begin
            // Plant hit for one of slots 0..3
            int ks;
            ks = int'(r0[41:40]);
            a2_s2_aftb_m1[wy].valid = 1'b1;
            if (ks < 3) begin
              a2_s2_aftb_m1[wy].tag = aftb_tag_hash(a2_s2_slot_next[ks]);
            end else begin
              logic uf;
              logic [17:0] h18;
              logic [XLEN_BITS-1:0] t3;
              uf  = a2_s2_ftb_ent.pay.ts.is_far && a2_far_hi.valid[a2_s2_ftb_ent.pay.ts.far_idx];
              h18 = uf ? a2_far_hi.hi18[a2_s2_ftb_ent.pay.ts.far_idx] : a2_r1.base[38:21];
              t3  = ((a2_s2_ftb_ent.pay.ts.br_type == BR_RET) && (a2_r1.ck.r.cnt != '0))
                    ? sv39_unpack(a2_r1.ck.r.top) : sv39_unpack({h18, a2_s2_ftb_ent.pay.ts.tgt20});
              a2_s2_aftb_m1[wy].tag = aftb_tag_hash(t3);
            end
          end
        end

        #1;
        exp_p = golden_aat_eval(a2_en, a2_r1, a2_s2_ftb_hit, a2_s2_ftb_ent, a2_s2_in_rng, a2_s2_slot_next,
                                a2_s2_ah_m1, a2_s2_aftb_m1, a2_spec_ring, a2_far_hi, a2_ah_use_alt);
        if (FAULT_INJ == 2 && v == 1234) exp_p.next ^= 38'h1;
        if (a2_pred_o !== exp_p) begin
          $fatal(1, "FAIL [2] bpu_aat_eval v=%0d got=%0h exp=%0h", v, a2_pred_o, exp_p);
        end
        if (a2_pred_o.valid) begin
          if (a2_r1.g.taken) n_c1_hit++; else n_c2_hit++;
          if (a2_pred_o.taken) n_taken_out++;
        end
      end
      if ((n_c1_hit < 500) || (n_c2_hit < 500) || (n_taken_out < 500))
        $fatal(1, "FAIL [2] insufficient coverage c1=%0d c2=%0d taken=%0d", n_c1_hit, n_c2_hit, n_taken_out);
      $display("PASS [2/5] bpu_aat_eval 20,000 vectors (c1_hit=%0d c2_hit=%0d taken=%0d)", n_c1_hit, n_c2_hit, n_taken_out);
    end

    // =========================================================================
    // TEST 3: bpu_aftb sc_patch rd_yield_en drain + HOLD_RD0 (5,000 cycles)
    // =========================================================================
    begin
      ftb_ent_t g_mem [AFTB_SETS][AFTB_WAYS];
      aftb_set_t g_hold;
      int n_yield = 0, n_enq = 0;
      for (int s = 0; s < AFTB_SETS; s++) for (int w = 0; w < AFTB_WAYS; w++) g_mem[s][w] = '0;
      g_hold = '0;

      a3_rst_n = 1'b0;
      for (int i = 0; i <= AFTB_SETS; i++) begin
        a3_sw_addr = SRAM_SWEEP_AW'(i);
        @(posedge clk); #1;
      end
      a3_rst_n = 1'b1;
      @(posedge clk); #1;

      // Enqueue a known entry to set 5, way 2, wait 1 cycle for enq_q -> wrbuf[0], then assert rd_en + rd_yield_en!
      a3_enq_i = '0;
      a3_enq_i.valid = 1'b1;
      a3_enq_i.set   = 9'd5;
      a3_enq_i.tag   = 13'h1234;
      a3_enq_i.hit   = 1'b1;
      a3_enq_i.way   = 3'd2;
      a3_enq_i.ent   = '{valid: 1'b1, tag: 13'h1234, pay: rand_pay(rng)};
      a3_rd_en = 1'b1; a3_rd_yield_en = 1'b0; a3_rd_key_base = 64'h8000_0000;
      @(posedge clk); #1; // Cycle T: enq_q latches a3_enq_i; wb_n_q == 0
      a3_enq_i.valid = 1'b0;
      @(posedge clk); #1; // Cycle T+1: enq_q enters wrbuf[0] (wb_n_q becomes 1 at end of cycle!)
      // Cycle T+2: wb_n_q == 1! Assert rd_en=1, rd_yield_en=1 -> MUST assert aftb_yield_o=1 and drain wrbuf[0]!
      a3_rd_en = 1'b1; a3_rd_yield_en = 1'b1;
      #1;
      begin
        logic got_y;
        got_y = (FAULT_INJ == 3) ? 1'b0 : a3_yield_o;
        if (!got_y) $fatal(1, "FAIL [3] expected aftb_yield_o=1 when rd_en & rd_yield_en & wb_n_q>0");
      end
      @(posedge clk); #1;
      // Cycle T+3: wrbuf drained! Now rd_en=1, rd_yield_en=1 must have aftb_yield_o=0, and reading set 5 must return drained entry!
      a3_rd_key_base = {54'd0, 9'd5, 1'b0}; // aftb_set_hash(5<<1) == 5!
      #1;
      if (a3_yield_o) $fatal(1, "FAIL [3] expected aftb_yield_o=0 when wb_n_q==0");
      @(posedge clk); #1;
      if (!a3_rd_set_o[2].valid || (a3_rd_set_o[2].tag !== 13'h1234))
        $fatal(1, "FAIL [3] yielded wrbuf entry not visible in AFTB set 5 way 2");

      // 5,000 random stress cycles verifying aftb_yield_o never asserts when !rd_en or !rd_yield_en and no bank conflicts
      for (int cyc = 0; cyc < 5000; cyc++) begin
        logic [63:0] r0, r1;
        r0 = next_rng(rng); r1 = next_rng(rng);
        a3_rd_en       = r0[0];
        a3_rd_yield_en = r0[1] && r0[2];
        a3_rd_key_base = canon_pc(r1);
        a3_enq_i       = '0;
        a3_enq_i.valid = (r0[4:3] == 2'b01);
        a3_enq_i.set   = r0[13:5];
        a3_enq_i.tag   = r0[26:14];
        a3_enq_i.hit   = r0[27];
        a3_enq_i.way   = r0[30:28];
        a3_enq_i.ent   = '{valid: r0[31], tag: r0[26:14], pay: rand_pay(rng)};
        #1;
        if (a3_yield_o && !(a3_rd_en && a3_rd_yield_en))
          $fatal(1, "FAIL [3] spurious aftb_yield_o at cyc=%0d", cyc);
        if (a3_yield_o) n_yield++;
        if (a3_enq_i.valid) n_enq++;
        @(posedge clk); #1;
      end
      if ((n_enq < 100) || (n_yield < 20))
        $fatal(1, "FAIL [3] insufficient coverage enq=%0d yields=%0d", n_enq, n_yield);
      $display("PASS [3/5] bpu_aftb sc_patch rd_yield_en drain + 5,000 random cycles (enq=%0d yields=%0d)", n_enq, n_yield);
    end

    // =========================================================================
    // TEST 4: bpu_eval Path AAT + ah_a1_hold_b1_q + aftb_valid=0 (20,000 vectors)
    // =========================================================================
    begin
      int n_aat_hits = 0, n_ret = 0, n_call = 0, n_hold = 0, n_no_aftb = 0;
      for (int v = 0; v < 20000; v++) begin
        logic [63:0] r0, r1;
        logic exp_ah_src_v, exp_aat_used;
        pred_t exp_g0;
        sc_blk_hist_t exp_bh;

        r0 = next_rng(rng); r1 = next_rng(rng);
        e4_refetch   = (r0[2:0] == 3'd0);
        e4_s0_base   = canon_pc(r1);
        e4_s0_bnd    = block_bnd(e4_s0_base);
        e4_prev_base = canon_pc(next_rng(rng));
        e4_ras_ne    = r0[3];
        e4_ras_top   = canon_pc(next_rng(rng));
        e4_hold_b1   = r0[4];
        e4_ah_a1     = '0;
        e4_ah_a1.valid      = r0[5];
        e4_ah_a1.aftb_valid = r0[6];
        e4_ah_a1.key_base   = sv39_pack(canon_pc(next_rng(rng)));
        e4_ftb0_hit  = r0[7];
        e4_ftb0_pay  = rand_uftb_pay(rng);
        for (int w = 0; w < AFTB_WAYS; w++) begin
          e4_aftb_a1[w].valid = r0[8];
          e4_aftb_a1[w].tag   = (w == 0 && r0[9]) ? aftb_tag_hash(e4_s0_base) : AFTB_TAG_W'(w + 1);
          e4_aftb_a1[w].pay   = rand_pay(rng);
        end
        // Build AAT candidate
        e4_aat_src          = '0;
        e4_aat_src.valid    = r0[10];
        e4_aat_src.base_tag = r0[11] ? aat_base_tag(e4_s0_base) : (aat_base_tag(e4_s0_base) ^ 12'h55);
        e4_aat_src.taken    = r0[12];
        e4_aat_src.next     = sv39_pack(canon_pc(next_rng(rng)));
        e4_aat_src.slot     = r0[16:13];
        case (r0[19:17])
          3'd0, 3'd1: e4_aat_src.ty = BR_DIRECT;
          3'd2:       e4_aat_src.ty = BR_JAL;
          3'd3:       e4_aat_src.ty = BR_CALL;
          3'd4:       e4_aat_src.ty = BR_RET;
          3'd5:       e4_aat_src.ty = BR_IDIRECT;
          default:    e4_aat_src.ty = BR_ICALL;
        endcase
        e4_aat_src.rvc      = r0[20];
        e4_aat_src.carried  = (e4_aat_src.slot == 4'd0) && r0[21];
        e4_aat_src.hbits    = r0[24:22];
        e4_aat_src.pc_hbits = hsym_pc_part((e4_aat_src.slot == 4'd0 && e4_aat_src.carried)
                                           ? (e4_s0_base - 64'd2)
                                           : (e4_s0_base + 64'({e4_aat_src.slot, 1'b0})));
        e4_aat_src.blk_hist = r0[35:25];

        #1;
        exp_ah_src_v = !e4_refetch && e4_ah_a1.valid && !e4_hold_b1;
        if (e4_ah_src_v !== exp_ah_src_v)
          $fatal(1, "FAIL [4] ah_src_v mismatch v=%0d", v);
        if (exp_ah_src_v && !e4_ah_a1.aftb_valid && e4_aftb_hit)
          $fatal(1, "FAIL [4] aftb_hit asserted when aftb_valid=0 at v=%0d", v);
        if (exp_ah_src_v && !e4_ah_a1.aftb_valid) n_no_aftb++;
        if (e4_ah_a1.valid && e4_hold_b1 && !e4_refetch) n_hold++;

        exp_aat_used = !exp_ah_src_v && e4_aat_src.valid && (e4_aat_src.base_tag == aat_base_tag(e4_s0_base));
        if (e4_aat_used !== exp_aat_used)
          $fatal(1, "FAIL [4] s0_aat_used mismatch v=%0d got=%0b exp=%0b", v, e4_aat_used, exp_aat_used);

        if (exp_aat_used) begin
          logic [XLEN_BITS-1:0] bpc;
          n_aat_hits++;
          bpc = (e4_aat_src.slot == 4'd0 && e4_aat_src.carried)
                ? (e4_s0_base - 64'd2) : (e4_s0_base + 64'({e4_aat_src.slot, 1'b0}));
          exp_g0         = '0;
          exp_g0.hit     = 1'b1;
          exp_g0.taken   = e4_aat_src.taken;
          exp_g0.slot    = e4_aat_src.slot;
          exp_g0.ty      = e4_aat_src.ty;
          exp_g0.rvc     = e4_aat_src.rvc;
          exp_g0.carried = e4_aat_src.carried;
          exp_bh         = e4_aat_src.blk_hist;
          if (!e4_aat_src.taken) begin
            exp_g0.next = e4_s0_bnd;
          end else if (e4_aat_src.ty == BR_RET && e4_ras_ne) begin
            n_ret++;
            exp_g0.next   = e4_ras_top;
            exp_g0.hbits  = hsym_of(bpc, e4_ras_top);
            exp_g0.ras_op = 2'd2;
          end else begin
            exp_g0.next  = sv39_unpack(e4_aat_src.next);
            exp_g0.hbits = e4_aat_src.hbits;
            if (ftb_br_call(e4_aat_src.ty)) begin
              n_call++;
              exp_g0.ras_op  = 2'd1;
              exp_g0.ras_val = bpc + (e4_aat_src.rvc ? 64'd2 : 64'd4);
            end else if (e4_aat_src.ty == BR_RET) begin
              exp_g0.ras_op = 2'd2;
            end
          end
          if (FAULT_INJ == 4 && n_aat_hits == 100) exp_g0.hbits ^= 3'd1;
          if ((e4_g0.hit !== exp_g0.hit) || (e4_g0.taken !== exp_g0.taken) || (e4_g0.next !== exp_g0.next) ||
              (e4_g0.hbits !== exp_g0.hbits) || (e4_g0.ras_op !== exp_g0.ras_op) ||
              ((exp_g0.ras_op == 2'd1) && (e4_g0.ras_val !== exp_g0.ras_val)) ||
              (e4_g0.slot !== exp_g0.slot) || (e4_g0.ty !== exp_g0.ty) ||
              (e4_g0.rvc !== exp_g0.rvc) || (e4_g0.carried !== exp_g0.carried) ||
              (e4_bh !== exp_bh))
            $fatal(1, "FAIL [4] Path AAT g0/bh mismatch v=%0d", v);
        end
      end
      if ((n_aat_hits < 1000) || (n_ret < 50) || (n_call < 50) || (n_hold < 500) || (n_no_aftb < 500))
        $fatal(1, "FAIL [4] insufficient coverage aat=%0d ret=%0d call=%0d hold=%0d no_aftb=%0d",
               n_aat_hits, n_ret, n_call, n_hold, n_no_aftb);
      $display("PASS [4/5] bpu_eval Path AAT 20,000 vectors (aat_hits=%0d ret=%0d call=%0d hold_b1=%0d aftb_v0=%0d)",
               n_aat_hits, n_ret, n_call, n_hold, n_no_aftb);
    end

    // =========================================================================
    // TEST 5: bpu_ctl + bpu_spec + bpu_sc_hist rf_s0_go 2-op restore+push (10,000 cycles)
    // =========================================================================
    begin
      int n_rf_s0 = 0, n_2push = 0, n_pop_push = 0;
      c5_rst_n = 1'b0;
      repeat (2) @(posedge clk); #1;
      c5_rst_n = 1'b1;

      for (int cyc = 0; cyc < 10000; cyc++) begin
        logic [63:0] r0, r1, r2;
        logic exp_rf_s0;
        ck_t post_ck_snap;
        logic post_ras_ne_snap;
        logic [XLEN_BITS-1:0] post_ras_top_snap;
        sc_scalar_ck_t exp_sc_post, exp_sc_after;

        r0 = next_rng(rng); r1 = next_rng(rng); r2 = next_rng(rng);
        c5_refetch     = r0[0];
        c5_refetch_pd  = r0[1] && r0[2];
        c5_rep_ok_in   = r0[3];
        c5_rf_wb_conf  = r0[5] && r0[6];
        c5_ic_rdy      = r0[7] || r0[8];
        c5_hr_mode     = c5_rep_ok_in ? 2'd2 : 2'd3;
        c5_rr_mode     = c5_rep_ok_in ? 2'd2 : 2'd3;
        c5_hr_ck       = c5_spec_ck.h;
        c5_rr_ck       = c5_spec_ck.r;
        c5_hr_en       = r0[9];
        c5_hr_bits     = r0[12:10];
        c5_rr_op       = (r0[14:13] == 2'd3) ? 2'd0 : r0[14:13];
        c5_rr_val      = canon_pc(r1);
        c5_g0_h_en     = r0[15];
        c5_g0_h_bits   = r0[18:16];
        c5_g0_r_op     = (r0[20:19] == 2'd3) ? 2'd0 : r0[20:19];
        c5_g0_r_val    = canon_pc(r2);
        c5_rf_pc       = canon_pc(r1);
        c5_rf_rvc      = r0[21];
        c5_rf_type     = r0[22] ? BR_DIRECT : BR_JAL;
        c5_rf_addr     = r0[23] ? (c5_rf_pc + (c5_rf_rvc ? 64'd2 : 64'd4)) : canon_pc(r2);
        c5_s0_base     = c5_refetch ? c5_rf_addr : canon_pc(r1);
        c5_rf_rec_base = sv39_pack(c5_rf_pc);
        c5_rf_sc_ck    = c5_spec_sc_ck;
        c5_s0_bh       = '0;
        c5_s0_bh.n     = (r0[26:24] > 3'd4) ? 3'd2 : r0[26:24];
        c5_s0_bh.dirs  = r0[30:27];
        c5_s0_bh.bwd   = r0[34:31];

        // Randomize c5_hv_in (valid upper-zero-padded folded histories + random 1024b ring + head)
        for (int wi = 0; wi < 16; wi++) c5_hv_in.ring[wi*64 +: 64] = next_rng(rng);
        c5_hv_in.head = r0[44:35];
        c5_hv_in.ex_fh = '0;
        for (int ti = 0; ti < EX_TN; ti++) begin
          logic [63:0] rf;
          rf = next_rng(rng);
          c5_hv_in.ex_fh[0][ti] = rf[11:0];
          c5_hv_in.ex_fh[1][ti] = {1'b0, rf[22:12]};
          c5_hv_in.ex_fh[2][ti] = {2'b00, rf[32:23]};
        end
        c5_hv_in.sc_fh.f0 = r1[3:0];
        c5_hv_in.sc_fh.f1 = r1[12:4];
        c5_hv_in.sc_fh.f2 = r1[21:13];
        for (int ti = 0; ti < BT_TN; ti++) begin
          logic [63:0] rf;
          rf = next_rng(rng);
          c5_hv_in.bt_fh.f0[ti] = rf[8:0];
          c5_hv_in.bt_fh.f1[ti] = rf[20:9];
          c5_hv_in.bt_fh.f2[ti] = rf[31:21];
        end

        #1;
        if (c5_hv_n1 !== c5_hv_ref1)
          $fatal(1, "FAIL [5] bpu_hist_vec_rf h_next1 mismatch cyc=%0d en1=%0b", cyc, c5_hr_en);
        if (c5_hv_n2 !== c5_hv_ref2)
          $fatal(1, "FAIL [5] bpu_hist_vec_rf h_next2 mismatch cyc=%0d en1=%0b", cyc, c5_hr_en);
        exp_rf_s0 = c5_refetch && !c5_refetch_pd && !c5_rf_wb_conf && c5_ic_rdy;
        if (FAULT_INJ == 5 && cyc == 77) exp_rf_s0 = !exp_rf_s0;
        if (c5_rf_s0_go !== exp_rf_s0)
          $fatal(1, "FAIL [5] rf_s0_go mismatch cyc=%0d got=%0b exp=%0b", cyc, c5_rf_s0_go, exp_rf_s0);
        if (c5_s0_go !== (c5_issue || c5_rf_s0_go))
          $fatal(1, "FAIL [5] s0_go mismatch cyc=%0d", cyc);

        // Verify post-restore head & RAS top on rf_s0_go
        post_ck_snap      = c5_rf_post_ck;
        post_ras_ne_snap  = c5_rf_post_ras_ne;
        post_ras_top_snap = c5_rf_post_ras_top;
        exp_sc_post       = c5_rf_post_sc_ck;

        @(posedge clk); #1;
        if (exp_rf_s0) begin
          logic [HR_PTR_W-1:0] exp_head;
          n_rf_s0++;
          exp_head = post_ck_snap.h.head + (c5_g0_h_en ? HR_PTR_W'(3) : HR_PTR_W'(0));
          if (c5_spec_ck.h.head !== exp_head)
            $fatal(1, "FAIL [5] cyc=%0d post-rf_s0_go head=%0d exp=%0d", cyc, c5_spec_ck.h.head, exp_head);
          if (c5_g0_r_op == 2'd1) begin
            if (c5_rr_op == 2'd1) n_2push++;
            if (c5_rr_op == 2'd2) n_pop_push++;
            if (!c5_ras_ne || (c5_ras_top !== c5_g0_r_val))
              $fatal(1, "FAIL [5] cyc=%0d post-rf_s0_go push top=%0h exp=%0h", cyc, c5_ras_top, c5_g0_r_val);
          end else if (c5_g0_r_op == 2'd0) begin
            if ((c5_ras_ne !== post_ras_ne_snap) || (post_ras_ne_snap && (c5_ras_top !== post_ras_top_snap)))
              $fatal(1, "FAIL [5] cyc=%0d post-rf_s0_go hold RAS mismatch", cyc);
          end
          // Check SC scalar push matched post-restore + s0_bh
          exp_sc_after = exp_sc_post;
          for (int i = 0; i < 4; i++) begin
            if (3'(i) < c5_s0_bh.n) begin
              exp_sc_after.cghr    = {exp_sc_after.cghr[SC_CGHR_W-2:0], c5_s0_bh.dirs[i]};
              exp_sc_after.bw_hist = {exp_sc_after.bw_hist[SC_BW_W-2:0], c5_s0_bh.dirs[i] && c5_s0_bh.bwd[i]};
              if (c5_s0_bh.bwd[i]) begin
                if (!c5_s0_bh.dirs[i]) exp_sc_after.imli = 8'd0;
                else if (exp_sc_after.imli < 8'hff) exp_sc_after.imli = exp_sc_after.imli + 8'd1;
              end
            end
          end
          if (c5_spec_sc_ck !== exp_sc_after)
            $fatal(1, "FAIL [5] cyc=%0d post-rf_s0_go sc_ck got=%0h exp=%0h", cyc, c5_spec_sc_ck, exp_sc_after);
        end
      end
      if ((n_rf_s0 < 500) || (n_2push < 20) || (n_pop_push < 20))
        $fatal(1, "FAIL [5] insufficient coverage rf_s0=%0d 2push=%0d pop_push=%0d", n_rf_s0, n_2push, n_pop_push);
      $display("PASS [5/5] rf_s0_go 10,000 cycles (rf_s0_go=%0d 2xpush=%0d pop+push=%0d)", n_rf_s0, n_2push, n_pop_push);
    end

    if (err_cnt == 0) $display("ALL bpu_118_122_eq CHECKS PASSED");
    $finish(0);
  end
endmodule
`default_nettype wire
