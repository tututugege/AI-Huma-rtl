// Ref: front-end/BPU/BPU_pipe.h & BpuFtb.h
// Unified S3 Late-Override BPU:
//   - A0 -> A1 (ah_a1_raw_q) -> S0 (uFTB 256 + 2-Ahead Skew-TAGE + ITT; launches FTB1 + BackTAGE 4t + SC 8m reads)
//   - S1 (FTB1 match + self0 capture + BackTAGE/SC pre-reduce -> pure FF)
//   - S2 (untouched bpu_eval || bpu_s2_late_eval [BackTAGE pol=2 -> SC -> LoopPredHw ovl16] -> pure FF r_s3_q)
//   - S3 (pure-FF sc_patch_en in-place FTQ patch + single-port 2-bank u_rec[512] write + O(1) history recovery)
`default_nettype none

module bpu import ttg_cfg_pkg::*; import bpu_pkg::*; import bpu_stage_pkg::*; import bpu_types_pkg::*;
  import ttg_sram_pkg::*; (
  input  logic                    clk,
  input  logic                    rst_n,
  input  logic [SRAM_SWEEP_AW-1:0] rst_sw_addr,
`ifdef VERILATOR
  input  sram_cfg_t               sram_cfg = DEFAULT_SRAM_CFG,
`else
  input  sram_cfg_t               sram_cfg,
`endif
  input  logic                    refetch,
  input  logic [XLEN_BITS-1:0]    refetch_address,
  input  logic                    refetch_pd,
  input  logic                    icache_read_ready,
  input  logic [FTQ_IDX_WIDTH-1:0] ftq_s2_idx,
  input  logic                    rf_valid,
  input  logic [FTB_BLK_ID_W-1:0] rf_blk,
  input  logic                    next_rf_valid,
  input  logic [FTB_BLK_ID_W-1:0] next_rf_blk,
  input  logic [2:0]              rf_type,
  input  logic [XLEN_BITS-1:0]    rf_pc,
  input  logic                    rf_is_rvc,
  input  logic                    pd_valid,
  input  logic                    pd_flush,
  input  logic                    pd_hn,
  input  logic [HSYM_W-1:0]       pd_hbits,
  input  logic [1:0]              pd_ras_op,
  input  logic [XLEN_BITS-1:0]    pd_ras_val,
  input  logic                    pd_nb_valid,
  input  logic [XLEN_BITS-1:0]    pd_nb_pc,
  input  logic                    train_valid,
  input  logic [XLEN_BITS-1:0]    train_pc,
  input  logic                    train_actual_dir,
  input  logic                    train_is_rvc,
  input  logic [2:0]              train_br_type,
  input  logic [XLEN_BITS-1:0]    train_target,
  input  logic                    train_pred_dir,
  input  logic [FTB_BLK_ID_W-1:0] train_blk_id,
  input  logic                    arch_taken_valid,
  input  logic [HSYM_W-1:0]       arch_hsym,
  input  logic [1:0]              arch_ras_op,
  input  logic [XLEN_BITS-1:0]    arch_ras_val,
  output logic                    icache_read_valid,
  output logic [XLEN_BITS-1:0]    fetch_address,
  output logic                    override_valid,
  output logic [1:0]              override_squash_n,
  output logic [1:0]              hold_n,
  output logic                    s2_wr_req,
  output logic                    sc_patch_en,
  output logic                    s3_valid,
  output logic [NLANE-1:0]        s3_can_skip_mask,
  output logic [XLEN_BITS-1:0]    s2_base_pc,
  output logic [XLEN_BITS-1:0]    predict_next_fetch_address,
  output logic [NLANE-1:0]        out_pred_dir,
  output logic [FTB_BLK_ID_W-1:0] out_blk_id
);

  typedef struct packed {
    logic                 valid;
    logic                 aftb_valid;
    logic [XLEN_BITS-1:0] key_base;
    ex_fh0_t              key_ex_fh;
  } ah_key_t;

  // Wave 5 F16: slim 38b Sv39 pipeline structs for r0_q / r1_q (keeps pc_q 64b for icache non-canonical faults;
  // unpacks to blk_t at u_eval/u_ctl/u_cmd boundary, cutting 130b/stage + 18b const-0 ex_fh in r0_q/r1_q).
  typedef struct packed {
    logic                   valid;
    logic                   sq;
    logic                   ah_v;
    logic                   ah_hit;
    logic                   ah_aftb_v;
    logic                   s0_uftb_hit;
    logic                   s0_aftb_hit;
    logic                   s0_aftb_used;
    logic                   s0_aat_used;
    logic [AFTB_WAY_W-1:0]  s0_aftb_way;
    logic                   s0_aftb_inv_v;
    logic [AFTB_WAY_W-1:0]  s0_aftb_inv_way;
    logic [FTB_VA_BITS-1:0] ah_key_base;
    logic [FTB_VA_BITS-1:0] prev_base;
    ex_fh0_t                ah_key_ex_fh;
    logic [XLEN_BITS-1:0]   base;
    s3_pred_t               g;
    ck_slim_t               ck;
    ah_dir_itt_t            ah_dir_itt;
    logic [SC_BLKLHT_B-1:0] s0_blk_lht;
  } blk_pipe_t;

  function automatic blk_t unpack_blk_pipe(input blk_pipe_t b);
    blk_t r;
    r.valid           = b.valid;
    r.sq              = b.sq;
    r.ah_v            = b.ah_v;
    r.ah_hit          = b.ah_hit;
    r.ah_aftb_v       = b.ah_aftb_v;
    r.s0_uftb_hit     = b.s0_uftb_hit;
    r.s0_aftb_hit     = b.s0_aftb_hit;
    r.s0_aftb_used    = b.s0_aftb_used;
    r.s0_aat_used     = b.s0_aat_used;
    r.s0_aftb_way     = b.s0_aftb_way;
    r.s0_aftb_inv_v   = b.s0_aftb_inv_v;
    r.s0_aftb_inv_way = b.s0_aftb_inv_way;
    r.ah_key_base     = sv39_unpack(b.ah_key_base);
    r.prev_base       = sv39_unpack(b.prev_base);
    r.ah_key_ex_fh    = b.ah_key_ex_fh;
    r.base            = b.base;
    r.g               = unpack_s3_pred(b.g);
    r.ck              = unpack_ck_slim(b.ck);
    r.ah_dir_itt      = b.ah_dir_itt;
    r.s0_blk_lht      = b.s0_blk_lht;
    return r;
  endfunction

  // ---- Pipeline registers (A0 -> ah_key_q -> ah_a1_raw_q [S0] -> r0 [S1] -> r1 [S2] -> r_s3 [S3] -> r_s4 [S4]) ----
  logic [XLEN_BITS-1:0]    pc_q, pc_d, prev_base_q, prev_base_d;
  blk_pipe_t               r0_q, r0_d, r1_q, r1_d;
  blk_t                    r0_full, r1_full;
  s3_blk_t                 r_s3_q, r_s3_d;
  assign r0_full = unpack_blk_pipe(r0_q);
  assign r1_full = unpack_blk_pipe(r1_q);
  ah_pred_meta_t           r0_ah_meta_q, r1_ah_meta_q;
  sc_blk_hist_t            r0_blk_hist_q;
  ah_key_t                 ah_key_q, ah_key_d;
  ftb_ah_pipe_t            ah_a1_raw_q, ah_a1_raw_d;
  aftb_set_t               ah_aftb_a1_q, ah_aftb_a1_d;
  logic                    ah_a1_hold_b1_q, ah_a1_hold_b1_d;
  logic                    ah_a0_preloaded_q, ah_a0_preloaded_d;
  aat_pred_t               rf_b0_pred_q, rf_b0_pred_d;
  logic                    s2_ovr_aat_en_q, s2_ovr_aat_en_d;
  logic                    s2_m1_ok_q, s1_m1_ok;
  aat_s2_ah_t              s2_ah_m1_q;
  aftb_set_t               s2_aftb_m1_q;
  aat_s3_req_t             aat_s3_q, aat_s3_req;
  aat_s3_ah_t              s3_ah_m1_q;
  bpu_rf_rec_t             r_s4_rf_q;
  // E1-V2 32x2w pure-FF cold-B0 AAT cache for rf_s0_go (Wall #2A cut: 0 u_ftb0 on refetch!)
  rf_cache_ent_t           rf_b0_cache_q [RF_CACHE_SETS][RF_CACHE_WAYS];
  logic [RF_CACHE_SETS-1:0] rf_b0_lru_q;
  logic                    self0_v_q, self0_v_d;
  ftb_ah_raw_t             self0_raw_q;
  logic [EPOCH_W-1:0]      epoch_q, epoch_d;
  logic [3:0]              a2_gen_q, a2_gen_d;
  logic [FTB_BLK_ID_W-1:0] s2_rec_id;
  assign s2_rec_id = {a2_gen_q, ftq_s2_idx};

  // ---- Control & S0 state (u_eval & u_ftb0 strictly pure-FF pc_q; refetch SRAMs use *_eff) ----
  ck_t                     spec_ck, pd_ck, rf_post_ck, s0_ck_eff;
  sc_scalar_ck_t           spec_sc_ck, rf_post_sc_ck, s0_sc_ck_eff;
  logic [SC_BLKLHT_B-1:0]  s0_blk_lht, rf_post_s0_blk_lht, s0_blk_lht_eff;
  logic                    spec_ras_nonempty, rf_post_ras_nonempty, pdq_have, rep_ok_in;
  logic                    rf_ck_ras_ne, rf_ar_ras_ne;
  logic [HSYM_W-1:0]       rf_ck_ras_fold, rf_ar_ras_fold;
  ex_fh0_t                 rf_ck_ex_fh0, rf_ar_ex_fh0;
  logic [XLEN_BITS-1:0]    spec_ras_top, rf_post_ras_top, pd_base;
  logic [XLEN_BITS-1:0]    s0_base, s0_bnd, s0_base_eff;
  ex_fh_t                  spec_ex_fh;
  /* verilator lint_off UNUSEDSIGNAL */ // only [0] index fold consumed by A0; [2:1] tag folds stay in spec_q
  ex_fh_t                  rf_post_ex_fh;
  /* verilator lint_on UNUSEDSIGNAL */
  sc_fh_t                  spec_sc_fh, rf_post_sc_fh, s0_sc_fh_eff;
  bt_fh_t                  spec_bt_fh, rf_post_bt_fh, s0_bt_fh_eff;
  logic [HR_BITS-1:0]      spec_ring;
  logic                    d_valid, s2_ovr, sc_patch, ovr, issue, rf_s0_go, s0_go, pd_restore, rep_ok;
  logic                    s3_ovr_ff, s4_rf_wr, rf_sram_we;
  logic                    rf_wb_conflict, ftb1_wb_v, aftb_yield;
  logic [$clog2(BPU_FTB1_BANKS)-1:0] ftb1_wb_bk;
  logic [1:0]              squash_n, ctl_hold_n;

  assign s0_base          = pc_q;
  assign s0_bnd           = block_bnd(pc_q);
  assign s0_base_eff      = refetch ? refetch_address    : pc_q;
  assign s0_ck_eff        = refetch ? rf_post_ck         : spec_ck;
  assign s0_sc_fh_eff     = refetch ? rf_post_sc_fh      : spec_sc_fh;
  assign s0_bt_fh_eff     = refetch ? rf_post_bt_fh      : spec_bt_fh;
  assign s0_sc_ck_eff     = refetch ? rf_post_sc_ck      : spec_sc_ck;
  assign s0_blk_lht_eff   = refetch ? rf_post_s0_blk_lht : s0_blk_lht;
  assign s3_ovr_ff        = r_s3_q.valid && r_s3_q.s3_ovr;
  assign s4_rf_wr         = r_s4_rf_q.valid && !refetch;
  assign rf_sram_we       = s4_rf_wr && !next_rf_valid;

  // ---- Single-bank internal u_rf_rec[256] (541b <= 4x140b, S4 r_s4_rf_q write) + Wave 8 C2a 10b head shadow ----
  localparam int RF_BITS = $bits(bpu_rf_rec_t);
  logic [RF_BITS-1:0]      rf_rd_raw;
  bpu_rf_rec_t             rf_sram_rc;
  ck_t                     rf_eff_ck;
  aat_pred_t               s0_aat_src, s3_aat_pred, s2_r0_aat;
  logic                    s2_use_r0_aat;
  logic                    rf_carried, rf_in_rng, rf_pc_canon;
  logic [FTB_VA_BITS-1:0]  rf_pc_hw, rf_pc_p1;
  logic [FTB_VA_BITS-5:0]  rf_pc_hi, rf_pc_hi_m1;
  // Wave 8 C2a exact 10b pure-FF shadow of u_rf_rec[*].ck.head + 16x10b stage-1 reg (0 load on next_rf_blk!),
  // plus E1-V2.4 256x6b rf_tosr_arr_q read directly by t=0.04ns rf_blk[7:0] (-260ps off u_spec!).
  logic [FTB_RF_REC_N-1:0][HR_PTR_W-1:0] rf_head_arr_q;
  logic [15:0][HR_PTR_W-1:0]             rf_head_b_q;
  logic [HR_PTR_W-1:0]                   rf_head_sel;
  logic [FTB_RF_REC_N-1:0][RASQ_W-1:0]   rf_tosr_arr_q;
  logic [RASQ_W-1:0]                     rf_tosr_sel;

  always_comb begin
    ex_fh_t rf_fh_tag_u;
    rf_wb_conflict = ftb1_wb_v && (ftb1_wb_bk == s2_bank_of_pc(refetch_address));

    rf_sram_rc = bpu_rf_rec_t'(rf_rd_raw);

    // Pure-FF C2a head (t=0.14ns) + direct rf_blk tosr (t=0.22ns): 0 u_rf_rec CK->Q in u_r1_ck & rf_ck_ras_fold!
    rf_fh_tag_u       = unpack_ex_fh_tag(rf_sram_rc.ck.ex_fh_tag);
    rf_fh_tag_u[0]    = rf_sram_rc.ck.ex_fh0;
    rf_eff_ck.h.head  = rf_head_sel;
    rf_eff_ck.h.ex_fh = rf_fh_tag_u;
    rf_eff_ck.h.sc_fh = rf_sram_rc.ck.sc_fh;
    rf_eff_ck.h.bt_fh = rf_sram_rc.ck.bt_fh;
    rf_eff_ck.r       = '{tosr: rf_tosr_sel, tosw: rf_sram_rc.ck.r.tosw, cnt: rf_sram_rc.ck.r.cnt, top: '0};
    rf_eff_ck.sc      = rf_sram_rc.ck.sc;

    rf_pc_canon = (rf_pc[XLEN_BITS-1:FTB_VA_BITS+1] == {(XLEN_BITS-FTB_VA_BITS-1){rf_pc[FTB_VA_BITS]}}) &&
                  !rf_pc[0];
    rf_pc_hw    = rf_pc[FTB_VA_BITS:SLOT_SHIFT];
    rf_pc_p1    = rf_pc_hw + FTB_VA_BITS'(1);
    rf_pc_hi    = rf_pc_hw[FTB_VA_BITS-1:4];
    rf_pc_hi_m1 = rf_pc_hi - (FTB_VA_BITS-4)'(1);
    rf_carried  = rf_sram_rc.valid && (rf_sram_rc.base == rf_pc_p1) &&
                  (rf_sram_rc.base[FTB_VA_BITS-1] == rf_pc_hw[FTB_VA_BITS-1]);
    rf_in_rng   = (rf_sram_rc.base[FTB_VA_BITS-1] == rf_pc_hw[FTB_VA_BITS-1]) &&
                  ((rf_pc_hw[3:0] >= rf_sram_rc.base[3:0]) ? (rf_sram_rc.base[FTB_VA_BITS-1:4] == rf_pc_hi)
                                                           : (rf_sram_rc.base[FTB_VA_BITS-1:4] == rf_pc_hi_m1));
    rep_ok_in   = rf_valid && rf_pc_canon && rf_sram_rc.valid && (rf_sram_rc.id == rf_blk) &&
                  (rf_sram_rc.epoch == epoch_q) && (rf_carried || rf_in_rng);
  end

  ttg_sram_1rw #(
    .DEPTH(FTB_RF_REC_N), .WIDTH(RF_BITS), .MASK_W(1), .TAG("BPU_RF_REC")
  ) u_rf_rec (
    .clk, .rst_n(rst_n), .rst_sw_addr(rst_sw_addr),
    .en   (next_rf_valid || s4_rf_wr),
    .we   (rf_sram_we),
    .addr (next_rf_valid ? next_rf_blk[FTB_RF_REC_W-1:0] : r_s4_rf_q.id[FTB_RF_REC_W-1:0]),
    .wdata(RF_BITS'(r_s4_rf_q)),
    .wmask(1'b1),
    .rdata(rf_rd_raw),
    .sram_cfg(sram_cfg)
  );

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      rf_head_arr_q <= '0;
      rf_tosr_arr_q <= '0;
    end else if (rf_sram_we) begin
      rf_head_arr_q[r_s4_rf_q.id[FTB_RF_REC_W-1:0]] <= r_s4_rf_q.ck.head;
      rf_tosr_arr_q[r_s4_rf_q.id[FTB_RF_REC_W-1:0]] <= r_s4_rf_q.ck.r.tosr;
    end
  end

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      rf_head_b_q <= '0;
    end else if (next_rf_valid) begin
      for (int b = 0; b < 16; b++) begin
        rf_head_b_q[b] <= rf_head_arr_q[{next_rf_blk[FTB_RF_REC_W-1:4], 4'(b)}];
      end
    end
  end

  assign rf_head_sel = rf_head_b_q[rf_blk[3:0]];
  assign rf_tosr_sel = rf_tosr_arr_q[rf_blk[FTB_RF_REC_W-1:0]];

  // ---- E1-V2.4 Dedicated Refetch S0 Prediction g0_rf / hist_rf (u_rf_rec.aat > rf_b0_cache 16x2w > fall-through) ----
  // Pre-stored 3b pc_hbits, pre-folded rf_g0_r_fold, and decoupled hist_rf_ck/hist_rf_ar cut all u_rf_rec walls!
  pred_t                g0_rf;
  sc_blk_hist_t         hist_rf, hist_rf_ck, hist_rf_ar;
  logic                 rf_aat_used;
  logic                 rf_g0_ck_h_en, rf_g0_ar_h_en;
  logic [HSYM_W-1:0]    rf_g0_ck_h_bits, rf_g0_ar_h_bits, rf_g0_r_fold;
  logic [1:0]           rf_s0_rop;
  logic [XLEN_BITS-1:0] rf_s0_rval;

  assign rf_s0_rop  = (rf_type == BR_CALL || rf_type == BR_ICALL) ? 2'd1
                    : ((rf_type == BR_RET) ? 2'd2 : 2'd0);
  assign rf_s0_rval = rf_pc + (rf_is_rvc ? XLEN_BITS'(2) : XLEN_BITS'(4));

  always_comb begin
    logic [11:0]                rf_aat_tag;
    logic [RF_CACHE_SET_W-1:0]  rf_c_set;
    logic                       rf_rec_aat_hit_ck, rf_rec_aat_hit, rf_c_h0, rf_c_h1, rf_cache_hit_raw, rf_cache_hit;
    rf_cache_ent_t              c_e0, c_e1;
    /* verilator lint_off UNUSEDSIGNAL */ // valid & base_tag checked before mux; pc_hbits used on parallel hbits path
    aat_pred_t                  rf_cache_aat, rf_aat_eff;
    /* verilator lint_on UNUSEDSIGNAL */
    logic [XLEN_BITS-1:0]       rf_bnd;
    logic [XLEN_BITS-1:0]       rf_ras_m2_rvc, rf_ras_m2_32;
    logic [XLEN_BITS-1:0]       rf_ras_rvc [NLANE];
    logic [XLEN_BITS-1:0]       rf_ras_32  [NLANE];
    logic [HSYM_W-1:0]          rf_ras_m2_rvc_f, rf_ras_m2_32_f;
    logic [HSYM_W-1:0]          rf_ras_rvc_f [NLANE];
    logic [HSYM_W-1:0]          rf_ras_32_f  [NLANE];
    logic [HSYM_W-1:0]          ck_pc_hb, ck_raw_hb;
    logic [HSYM_W-1:0]          w0_hb_ar, w1_hb_ar;
    logic                       ck_is_ret, rf_is_car, rf_use_ras;

    rf_aat_tag        = aat_base_tag(refetch_address);
    rf_rec_aat_hit_ck = rf_sram_rc.aat.valid && (rf_sram_rc.aat.base_tag == rf_aat_tag);
    rf_rec_aat_hit    = rep_ok && rf_rec_aat_hit_ck;
    rf_c_set          = rf_cache_set_idx(refetch_address);
    c_e0              = rf_b0_cache_q[rf_c_set][0];
    c_e1              = rf_b0_cache_q[rf_c_set][1];
    rf_c_h0           = c_e0.valid && (c_e0.base_tag == rf_aat_tag);
    rf_c_h1           = !rf_c_h0 && c_e1.valid && (c_e1.base_tag == rf_aat_tag);
    rf_cache_hit_raw  = rf_c_h0 || rf_c_h1;
    rf_cache_hit      = !rf_rec_aat_hit && rf_cache_hit_raw;
    rf_aat_used       = rf_rec_aat_hit || rf_cache_hit;
    rf_cache_aat      = unpack_rf_cache_ent(rf_c_h0 ? c_e0 : c_e1);
    rf_aat_eff        = rf_rec_aat_hit ? rf_sram_rc.aat : rf_cache_aat;
    hist_rf_ar        = rf_cache_hit_raw ? rf_cache_aat.blk_hist : '0;
    hist_rf_ck        = rf_rec_aat_hit_ck ? rf_sram_rc.aat.blk_hist : hist_rf_ar;

    // Precompute ras_val and pre-folded 3b ras_fold from refetch_address in parallel with u_rf_rec
    rf_bnd          = block_bnd(refetch_address);
    rf_ras_m2_rvc   = refetch_address;
    rf_ras_m2_32    = refetch_address + XLEN_BITS'(2);
    rf_ras_m2_rvc_f = fold3_u32(rf_ras_m2_rvc[32:1]);
    rf_ras_m2_32_f  = fold3_u32(rf_ras_m2_32[32:1]);
    for (int i = 0; i < NLANE; i++) begin
      rf_ras_rvc[i]   = refetch_address + XLEN_BITS'(i * SLOT_BYTES + 2);
      rf_ras_32[i]    = refetch_address + XLEN_BITS'(i * SLOT_BYTES + 4);
      rf_ras_rvc_f[i] = fold3_u32(rf_ras_rvc[i][32:1]);
      rf_ras_32_f[i]  = fold3_u32(rf_ras_32[i][32:1]);
    end

    // Parallel CK & AR history push enable/symbol (E1-V2.3: select rec/w0/w1 first so rf_ck_ras_fold hits 1 XOR+MUX!)
    ck_is_ret       = rf_rec_aat_hit_ck ? (rf_sram_rc.aat.ty == BR_RET)
                    : (rf_c_h0 ? (c_e0.ty == BR_RET) : (c_e1.ty == BR_RET));
    ck_pc_hb        = rf_rec_aat_hit_ck ? rf_sram_rc.aat.pc_hbits
                    : (rf_c_h0 ? c_e0.pc_hbits : c_e1.pc_hbits);
    ck_raw_hb       = rf_rec_aat_hit_ck ? rf_sram_rc.aat.hbits
                    : (rf_c_h0 ? c_e0.hbits : c_e1.hbits);
    rf_g0_ck_h_en   = rf_rec_aat_hit_ck ? rf_sram_rc.aat.taken : rf_cache_hit_raw;
    rf_g0_ck_h_bits = (ck_is_ret && rf_ck_ras_ne) ? (ck_pc_hb ^ rf_ck_ras_fold) : ck_raw_hb;

    w0_hb_ar        = ((c_e0.ty == BR_RET) && rf_ar_ras_ne) ? (c_e0.pc_hbits ^ rf_ar_ras_fold) : c_e0.hbits;
    w1_hb_ar        = ((c_e1.ty == BR_RET) && rf_ar_ras_ne) ? (c_e1.pc_hbits ^ rf_ar_ras_fold) : c_e1.hbits;
    rf_g0_ar_h_en   = rf_cache_hit_raw; // rf_cache_aat.taken is implicitly 1'b1
    rf_g0_ar_h_bits = rf_c_h0 ? w0_hb_ar : w1_hb_ar;

    g0_rf        = '0;
    g0_rf.next   = rf_bnd;
    g0_rf.ty     = BR_NONCTL;
    hist_rf      = '0;
    rf_g0_r_fold = '0;
    rf_is_car    = 1'b0;
    rf_use_ras   = 1'b0;
    if (rf_aat_used) begin
      rf_is_car     = (rf_aat_eff.slot == 4'd0) && rf_aat_eff.carried;
      rf_use_ras    = (rf_aat_eff.ty == BR_RET) && rf_post_ras_nonempty;
      hist_rf       = rf_aat_eff.blk_hist;
      g0_rf.hit     = 1'b1;
      g0_rf.taken   = rf_aat_eff.taken;
      g0_rf.slot    = rf_aat_eff.slot;
      g0_rf.ty      = rf_aat_eff.ty;
      g0_rf.rvc     = rf_aat_eff.rvc;
      g0_rf.carried = rf_aat_eff.carried;
      if (!rf_aat_eff.taken) begin
        g0_rf.next = rf_bnd;
      end else if (rf_use_ras) begin
        g0_rf.next   = rf_post_ras_top;
        g0_rf.hbits  = rep_ok ? rf_g0_ck_h_bits : rf_g0_ar_h_bits;
        g0_rf.ras_op = 2'd2;
      end else begin
        g0_rf.next    = sv39_unpack(rf_aat_eff.next);
        g0_rf.hbits   = rf_aat_eff.hbits;
        g0_rf.ras_op  = ftb_br_call(rf_aat_eff.ty) ? 2'd1 : ((rf_aat_eff.ty == BR_RET) ? 2'd2 : 2'd0);
        g0_rf.ras_val = ftb_br_call(rf_aat_eff.ty)
                        ? (rf_is_car ? (rf_aat_eff.rvc ? rf_ras_m2_rvc : rf_ras_m2_32)
                                     : (rf_aat_eff.rvc ? rf_ras_rvc[rf_aat_eff.slot] : rf_ras_32[rf_aat_eff.slot]))
                        : '0;
        rf_g0_r_fold  = ftb_br_call(rf_aat_eff.ty)
                        ? (rf_is_car ? (rf_aat_eff.rvc ? rf_ras_m2_rvc_f : rf_ras_m2_32_f)
                                     : (rf_aat_eff.rvc ? rf_ras_rvc_f[rf_aat_eff.slot] : rf_ras_32_f[rf_aat_eff.slot]))
                        : '0;
      end
    end
  end

`ifndef SYNTHESIS
  if (RF_BITS > 560) begin : g_rf_bits_err
    $error("bpu: bpu_rf_rec_t width %0d exceeds 560b (4 x 256x140 budget)", RF_BITS);
  end
  logic                    dbg_rf_v_q;
  logic [FTB_RF_REC_W-1:0] dbg_rf_id_q;
  always_ff @(posedge clk) begin
    if (!rst_n) begin
      dbg_rf_v_q  <= 1'b0;
      dbg_rf_id_q <= '0;
    end else begin
      dbg_rf_v_q  <= next_rf_valid;
      dbg_rf_id_q <= next_rf_blk[FTB_RF_REC_W-1:0];
    end
  end
  always_ff @(posedge clk) begin
    if (rst_n && rf_valid && (!dbg_rf_v_q || (dbg_rf_id_q != rf_blk[FTB_RF_REC_W-1:0])))
      $error("bpu: u_rf_rec 1RW pre-launch mismatch v=%0b latched=%0h actual=%0h",
             dbg_rf_v_q, dbg_rf_id_q, rf_blk[FTB_RF_REC_W-1:0]);
    if (rst_n && dbg_rf_v_q && (rf_head_b_q[dbg_rf_id_q[3:0]] !== rf_sram_rc.ck.head))
      $error("bpu: C2a rf_head shadow mismatch id=%0h shadow=%0h sram=%0h",
             dbg_rf_id_q, rf_head_b_q[dbg_rf_id_q[3:0]], rf_sram_rc.ck.head);
    if (rst_n && rf_valid && (rf_head_sel !== rf_sram_rc.ck.head))
      $error("bpu: C2a rf_head_sel mismatch rf_blk=%0h shadow=%0h sram=%0h",
             rf_blk[FTB_RF_REC_W-1:0], rf_head_sel, rf_sram_rc.ck.head);
    if (rst_n && rf_valid && (rf_tosr_sel !== rf_sram_rc.ck.r.tosr))
      $error("bpu: E1-V2.4 rf_tosr_sel mismatch rf_blk=%0h shadow=%0h sram=%0h",
             rf_blk[FTB_RF_REC_W-1:0], rf_tosr_sel, rf_sram_rc.ck.r.tosr);
  end
`endif

  // ---- Commit branch queue (T0 -> T1) + single-port S3 write to 2-bank 1RW u_rec[512] ----
  logic                 upd_en, upd_ah_v, upd_ah_self0;
  logic [XLEN_BITS-1:0] upd_start, upd_ah_key_base, upd_prev_base, upd_pc;
  ex_fh_tag_t           upd_ex_fh_tag;
  logic [EX_TN*EX_TAGE_IDX_W-1:0] train_idx;
  ftb1_lookup_meta_t    s2_ftb1_meta, upd_ftb1_meta;
  ah_pred_meta_t        s0_ah_meta, s2_ah_meta, upd_ah_meta;
  sc_fh_t               upd_sc_fh;
  sc_scalar_ck_t        upd_sc_sc;
  logic [SC_BLKLHT_B-1:0] upd_sc_blk_lht;
  logic [FTB_SLOTS-1:0] upd_sc_pred_mask, upd_sc_low_conf_mask;
  bt_meta_t             upd_bt_meta;
  ftb_br_upd_t          upd_br;
  ftb_upd_pre_t         upd_pre;
  ftb_rec_t             rec_wr_data;
  logic                 s2_ah_self0;
  logic                 t0_pop_cond, t0_pop_dir;
  logic [FTB_VA_BITS-1:0] t0_pop_base;

  // Written ONCE at S3 purely from FF r_s3_q (zero S2 write port, zero S2 setup pressure!)
  assign rec_wr_data = '{
    valid:            1'b1,
    id:               r_s3_q.rec_id,
    base:             sv39_pack(r_s3_q.blk.base),
    ex_fh_tag:        r_s3_q.blk.ck.ex_fh_tag,
    ah_v:             r_s3_q.blk.ah_v,
    ah_self0:         r_s3_q.s2_ah_self0,
    ah_key_base:      r_s3_q.blk.ah_key_base,
    prev_base:        r_s3_q.blk.prev_base,
    train_idx:        r_s3_q.blk.ah_v
                      ? ah_ex_tage_idx(sv39_unpack(r_s3_q.blk.ah_key_base), r_s3_q.blk.ah_key_ex_fh)
                      : ah_ex_tage_idx(r_s3_q.blk.base, r_s3_q.blk.ck.ex_fh0),
    ftb1_meta:        r_s3_q.s2_meta,
    ah_meta:          r_s3_q.s2_ah_meta,
    sc_fh:            r_s3_q.blk.ck.sc_fh,
    sc_sc:            r_s3_q.blk.ck.sc,
    sc_blk_lht:       r_s3_q.blk.s0_blk_lht,
    sc_pred_mask:     r_s3_q.sc_pred_mask,
    sc_low_conf_mask: r_s3_q.sc_low_conf_mask,
    bt_meta:          r_s3_q.bt_meta
  };

  bpu_ftb_brq u_brq (
    .clk, .rst_n, .rst_sw_addr, .sram_cfg,
    .rec_wr_en(r_s3_q.valid && !refetch),
    .rec_wr_addr(r_s3_q.rec_id[FTB_REC_W-1:0]),
    .rec_wr_data,
    .train_valid, .train_pc, .train_actual_dir, .train_is_rvc,
    .train_br_type, .train_target, .train_pred_dir, .train_blk_id,
    .upd_en, .upd_start, .upd_ex_fh_tag, .upd_ah_v, .upd_ah_self0, .upd_ah_key_base, .upd_prev_base,
    .train_idx, .upd_ftb1_meta, .upd_ah_meta,
    .upd_sc_fh, .upd_sc_sc, .upd_sc_blk_lht, .upd_sc_pred_mask, .upd_sc_low_conf_mask, .upd_bt_meta,
    .upd_br, .upd_pre, .upd_pc,
    .t0_pop_cond, .t0_pop_base, .t0_pop_dir
  );

  // ---- A0 2-Ahead & S0 Late 1RW SRAM read launch mux (pure-FF/inputs, 0 s2_ovr; rep_ok hoisted to final mux!) ----
  logic replay_pending_q, replay_read;
  logic ah_rd_en_eff, ftb1_spec_read, s0_late_rd;
  logic [XLEN_BITS-1:0] ah_rd_key_base;
  ex_tage_ix_t ah_rd_ex_ix;
  itt_ix_t     ah_rd_itt_ix;
  logic [EX_TN*BPU_AH_TAGE_BANKS-1:0] ah_bank_req0, ah_bank_req1;

  always_ff @(posedge clk) replay_pending_q <= rst_n && !refetch && ovr;
  // Pure-FF !s3_ovr_ff & !ah_a1_hold_b1_q & !ah_a0_preloaded_q matches TM else-if priority (d.ovr > replay_pending)
  assign replay_read    = replay_pending_q && !icache_read_ready && !s3_ovr_ff &&
                          !ah_a1_hold_b1_q && !ah_a0_preloaded_q;
  assign ah_rd_en_eff   = rf_s0_go || sc_patch || (!refetch && !s3_ovr_ff && (replay_read || icache_read_ready));
  assign ftb1_spec_read = (rf_s0_go || !refetch) && icache_read_ready;
  // Pure-FF S0 read enable for BackTAGE 4t & Compact SC 8m (0 dependency on S2 d.ovr!)
  assign s0_late_rd     = (rf_s0_go || (!refetch && !s3_ovr_ff)) && icache_read_ready;

  // E1-V2.2 Cut #3: compute rf_s0_go CK (rf_ck_ex_fh0) & AR (rf_ar_ex_fh0) ExTAGE/ITT indices & bank reqs
  // in parallel with rep_ok so rep_ok sits ONLY at the final 2:1 mux (~110 ps off u_rf_rec -> u_ah_ex_tage/ADR)!
  localparam int AH_TAGE_BK_W = (BPU_AH_TAGE_BANKS > 1) ? $clog2(BPU_AH_TAGE_BANKS) : 1;
  always_comb begin
    logic [XLEN_BITS-1:0]                    norm_key_base;
    ex_fh0_t                                 norm_key_fh0;
    logic [EX_TN-1:0][EX_TAGE_IDX_W-1:0]     rf_ck_idx0, rf_ck_idx1, rf_ar_idx0, rf_ar_idx1, norm_idx0, norm_idx1;
    logic [NITT-1:0][FTB_ITT_IDX_W-1:0]      rf_ck_itt, rf_ar_itt, norm_itt;
    logic [EX_TN*BPU_AH_TAGE_BANKS-1:0]      rf_ck_req0, rf_ck_req1, rf_ar_req0, rf_ar_req1, norm_req0, norm_req1;

    if (sc_patch) begin
      norm_key_base = r_s3_q.blk.base;
      norm_key_fh0  = r_s3_q.blk.ck.ex_fh0;
    end else if (replay_read) begin
      norm_key_base = ah_key_q.key_base;
      norm_key_fh0  = ah_key_q.key_ex_fh;
    end else begin
      norm_key_base = s0_base;
      norm_key_fh0  = spec_ex_fh[0];
    end

    rf_ck_idx0 = ah_ex_tage_idx(refetch_address, rf_ck_ex_fh0);
    rf_ck_idx1 = ah_ex_tage_idx1(refetch_address, rf_ck_idx0);
    rf_ck_itt  = ah_itt_idx(refetch_address, rf_ck_ex_fh0);

    rf_ar_idx0 = ah_ex_tage_idx(refetch_address, rf_ar_ex_fh0);
    rf_ar_idx1 = ah_ex_tage_idx1(refetch_address, rf_ar_idx0);
    rf_ar_itt  = ah_itt_idx(refetch_address, rf_ar_ex_fh0);

    norm_idx0  = ah_ex_tage_idx(norm_key_base, norm_key_fh0);
    norm_idx1  = ah_ex_tage_idx1(norm_key_base, norm_idx0);
    norm_itt   = ah_itt_idx(norm_key_base, norm_key_fh0);

    for (int t = 0; t < EX_TN; t++) begin
      for (int b = 0; b < BPU_AH_TAGE_BANKS; b++) begin
        rf_ck_req0[t * BPU_AH_TAGE_BANKS + b] = (rf_ck_idx0[t][AH_TAGE_BK_W-1:0] == AH_TAGE_BK_W'(b));
        rf_ck_req1[t * BPU_AH_TAGE_BANKS + b] = (rf_ck_idx1[t][AH_TAGE_BK_W-1:0] == AH_TAGE_BK_W'(b));
        rf_ar_req0[t * BPU_AH_TAGE_BANKS + b] = (rf_ar_idx0[t][AH_TAGE_BK_W-1:0] == AH_TAGE_BK_W'(b));
        rf_ar_req1[t * BPU_AH_TAGE_BANKS + b] = (rf_ar_idx1[t][AH_TAGE_BK_W-1:0] == AH_TAGE_BK_W'(b));
        norm_req0[t * BPU_AH_TAGE_BANKS + b]  = (norm_idx0[t][AH_TAGE_BK_W-1:0]  == AH_TAGE_BK_W'(b));
        norm_req1[t * BPU_AH_TAGE_BANKS + b]  = (norm_idx1[t][AH_TAGE_BK_W-1:0]  == AH_TAGE_BK_W'(b));
      end
    end

    ah_rd_key_base   = rf_s0_go ? refetch_address : norm_key_base;
    ah_rd_ex_ix      = '0;
    ah_rd_itt_ix     = '0;
    ah_rd_ex_ix.idx  = rf_s0_go ? (rep_ok ? rf_ck_idx0 : rf_ar_idx0) : norm_idx0;
    ah_rd_ex_ix.idx1 = rf_s0_go ? (rep_ok ? rf_ck_idx1 : rf_ar_idx1) : norm_idx1;
    ah_rd_itt_ix.idx = rf_s0_go ? (rep_ok ? rf_ck_itt  : rf_ar_itt)  : norm_itt;
    ah_bank_req0     = ah_rd_en_eff ? (rf_s0_go ? (rep_ok ? rf_ck_req0 : rf_ar_req0) : norm_req0) : '0;
    ah_bank_req1     = ah_rd_en_eff ? (rf_s0_go ? (rep_ok ? rf_ck_req1 : rf_ar_req1) : norm_req1) : '0;
  end

  // ---- Unified Predictor Arrays (Compact 2-Slot uFTB, AFTB, FTB1, Skew-TAGE, ITT, BackTAGE, SC, Loop) ----
  logic                 ftb0_hit, s2_ftb_hit, ff_en, s2_ff_en, s3_ff_en, ff_ah_cold;
  logic                 ah_src_v, ah_hit, fin_diff;
  ah_dir_itt_t          s0_ah_dir_itt;
  logic [3:0]           ff_pref_off;
  logic [63:0]          ah_use_alt;
  uftb_pay_t            ftb0_pay;
  ftb0_pre_t            ftb0_pre;
  far_hi_state_t        far_hi;
  ftb_ent_t             s2_ftb_ent, ff_ent;
  logic [XLEN_BITS-1:0] ff_base;
  ftb_ah_raw_t          ah_sram_raw;
  aftb_set_t            ah_aftb_sram_raw;
  aftb_enq_t            aftb_ff_enq;
  logic                 s0_aftb_hit, s0_aftb_used, s0_aat_used, s0_aftb_inv_v;
  logic [AFTB_WAY_W-1:0] s0_aftb_way, s0_aftb_inv_way;
  logic [1:0]           s2_ftb_way;
  pred_t                g0, fin;
  logic [HSYM_W-1:0]    g0_r_fold;
  sc_blk_hist_t         s0_blk_hist, s2_blk_hist;
  logic                 s0_imli_bwd_nt, s0_imli_bwd_tk, s2_imli_bwd_nt, s2_imli_bwd_tk;
  bt_s2_pre_t           s2_bt_pre;
  sc_s2_pre_t           s2_sc_pre;
  logic [7:0]           s2_sc_neg_th_h;
  logic [6:0]           s2_sc_neg_th_hi;
  logic [5:0]           s2_sc_neg_th4_h;
  logic                 s2_sc_first_h_neg;
  lp_s2_slot_out_t      s2_lp [FTB_SLOTS];

  // Decoded S2 slot wires shared between bpu_eval, u_loop, and u_s2_late
  logic [XLEN_BITS-1:0] s2_bnd;
  logic [4:0]           s2_nslots;
  logic [FTB_SLOTS-1:0] s2_in_rng, s2_win, s2_slot_is_bwd, s2_lp_cond_v;
  logic [3:0]           s2_slot_off    [FTB_SLOTS];
  logic [2:0]           s2_slot_ty     [FTB_SLOTS];
  logic [XLEN_BITS-1:0] s2_slot_next   [FTB_SLOTS];
  logic [HSYM_W-1:0]    s2_slot_hbits  [FTB_SLOTS];
  logic [1:0]           s2_slot3_ras_op;
  logic [XLEN_BITS-1:0] s2_slot3_ras_val;
  logic                 s2_slot3_rvc;
  logic [NLANE-1:0]     s2_pred_dir;

  for (genvar k = 0; k < FTB_SLOTS; k++) begin : g_lp_cond
    assign s2_lp_cond_v[k] = s2_ftb_hit && s2_in_rng[k] && (s2_slot_ty[k] == BR_DIRECT);
  end

  assign s2_ff_en    = d_valid && s2_ftb_hit &&
                       (!r1_q.g.hit || (r1_q.s0_aat_used && !r1_q.s0_uftb_hit && s2_ovr)) &&
                       fin.taken;
  assign s3_ff_en    = sc_patch && r_s3_q.ftb_hit && !r_s3_q.blk.g_hit && r_s3_q.s3_fin.taken && !r_s3_q.s2_out_taken;
  assign ff_en       = s2_ff_en || s3_ff_en;
  assign ff_ah_cold  = sc_patch ? !r_s3_q.blk.ah_v    : !r1_q.ah_v;
  assign ff_pref_off = sc_patch ? r_s3_q.s3_fin.slot  : fin.slot;
  assign ff_base     = sc_patch ? r_s3_q.blk.base : r1_full.base;
  assign ff_ent      = sc_patch ? r_s3_q.s2_meta.ent  : s2_ftb_ent;

  // S2-FastFill-Only AFTB enqueue (miss_fill / stale_ref / alias_inv; registered 1 cycle inside u_aftb)
  always_comb begin
    logic aftb_miss_fill, aftb_stale_ref, aftb_alias_inv;
    aftb_miss_fill = !r1_q.s0_aftb_hit && s2_ftb_hit && fin.taken;
    aftb_stale_ref = r1_q.s0_aftb_hit && s2_ftb_hit && r1_q.s0_aftb_used && s2_ovr;
    aftb_alias_inv = r1_q.s0_aftb_hit && !s2_ftb_hit;
    aftb_ff_enq         = '0;
    aftb_ff_enq.valid   = d_valid && r1_q.ah_v && r1_q.ah_aftb_v &&
                          (aftb_miss_fill || aftb_stale_ref || aftb_alias_inv);
    aftb_ff_enq.set     = aftb_set_hash(r1_full.ah_key_base);
    aftb_ff_enq.tag     = aftb_tag_hash(r1_full.base);
    aftb_ff_enq.hit     = r1_q.s0_aftb_hit;
    aftb_ff_enq.way     = r1_q.s0_aftb_way;
    aftb_ff_enq.inv_v   = r1_q.s0_aftb_inv_v;
    aftb_ff_enq.inv_way = r1_q.s0_aftb_inv_way;
    aftb_ff_enq.ent     = aftb_alias_inv ? '0 : '{valid: 1'b1, tag: aftb_ff_enq.tag, pay: s2_ftb_ent.pay};
  end

  bpu_ftb_arrays u_arrays (
    .clk, .rst_n, .rst_sw_addr, .sram_cfg, .refetch,
    .s0_uftb_base(pc_q), .s0_base(s0_base_eff), .ah_rd_en(ah_rd_en_eff), .aftb_rd_yield_en(sc_patch),
    .ah_rd_key_base, .ah_bank_req0, .ah_bank_req1, .ah_rd_ex_ix, .ah_rd_itt_ix,
    .ftb0_hit, .ftb0_pay, .ftb0_pre,
    .uftb_rd_touch_en(issue), .uftb_rd_ah_cold(!ah_src_v), .uftb_rd_aftb_hit(s0_aftb_hit),
    .far_hi, .ah_sram_raw, .ah_aftb_sram_raw, .aftb_yield_o(aftb_yield), .ah_use_alt,
    .ftb1_wb_v_o(ftb1_wb_v), .ftb1_wb_bk_o(ftb1_wb_bk),
    .s0_ftb_read(ftb1_spec_read), .s0_late_rd,
    .s0_sc_fh(s0_sc_fh_eff), .s0_sc_ck(s0_sc_ck_eff), .s0_blk_lht(s0_blk_lht_eff), .s0_bt_fh(s0_bt_fh_eff),
    .s1_valid(r0_q.valid && !refetch), .s1_base(r0_full.base), .s1_bt_fh(r0_q.ck.bt_fh),
    .s2_base(r1_full.base),
    .s2_ftb_hit, .s2_ftb_way, .s2_ftb_ent,
    .s2_bt_pre, .s2_sc_pre, .s2_sc_neg_th_h, .s2_sc_neg_th_hi, .s2_sc_neg_th4_h,
    .s2_sc_first_h_neg,
    .s2_lp_cond_v, .s2_lp_off(s2_slot_off), .s2_lp_carried(s2_ftb_ent.pay.carried), .s2_lp_o(s2_lp),
    .s3_loop_upd_v(r_s3_q.valid), .s3_loop_upd(r_s3_q.lp_upd),
    .ff_en, .ff_ah_cold, .ff_pref_off, .ff_base, .ff_ent, .aftb_enq_i(aftb_ff_enq),
    .upd_en, .upd_start, .upd_ex_fh_tag, .upd_ah_v, .upd_ah_self0, .upd_ah_key_base, .upd_prev_base,
    .train_idx, .upd_ftb1_meta, .upd_ah_meta,
    .upd_sc_fh, .upd_sc_sc, .upd_sc_blk_lht, .upd_sc_pred_mask, .upd_sc_low_conf_mask, .upd_bt_meta,
    .upd_br, .upd_pre, .upd_pc,
    .clr_en(pd_valid && pd_nb_valid && pdq_have), .clr_base(pd_base), .clr_pc(pd_nb_pc)
  );

  // ---- S0 / S2 main evaluation (strictly pure-FF pc_q/spec_ex_fh/spec_ras; Wall #2B/#2C 0-leak!) ----
  assign s0_aat_src = s2_ovr_aat_en_q ? s3_aat_pred : rf_b0_pred_q;

  bpu_eval u_eval (
    .refetch,
    .s0_base(pc_q), .s0_bnd(s0_bnd), .spec_ex_fh(spec_ex_fh), .prev_base_q(prev_base_q),
    .s0_ras_nonempty(spec_ras_nonempty), .s0_ras_top(spec_ras_top),
    .ah_a1_raw_q, .ah_aftb_a1_q, .ah_a1_hold_b1_q, .s0_aat_src,
    .ftb0_hit, .ftb0_pay, .ftb0_pre, .far_hi, .ah_use_alt,
    .r1_q(r1_full), .r1_ah_meta_q, .self0_v_q, .self0_raw_q,
    .s2_ftb_hit, .s2_ftb_way, .s2_ftb_ent, .blk_seq_q(s2_rec_id),
    .ah_src_v, .ah_hit, .s0_ah_dir_itt, .g0, .g0_r_fold, .s0_blk_hist,
    .s0_imli_bwd_nt, .s0_imli_bwd_tk, .s0_ah_meta,
    .s0_aftb_hit, .s0_aftb_used, .s0_aat_used, .s0_aftb_way, .s0_aftb_inv_v, .s0_aftb_inv_way,
    .fin, .fin_diff, .s2_blk_hist, .s2_imli_bwd_nt, .s2_imli_bwd_tk, .s2_ah_self0, .s2_ftb1_meta, .s2_ah_meta,
    .s2_bnd_o(s2_bnd), .s2_nslots_o(s2_nslots), .s2_in_rng_o(s2_in_rng), .s2_win_o(s2_win),
    .s2_slot_off_o(s2_slot_off), .s2_slot_ty_o(s2_slot_ty), .s2_slot_next_o(s2_slot_next),
    .s2_slot_hbits_o(s2_slot_hbits), .s2_slot3_ras_op_o(s2_slot3_ras_op),
    .s2_slot3_ras_val_o(s2_slot3_ras_val), .s2_slot3_rvc_o(s2_slot3_rvc), .s2_slot_is_bwd_o(s2_slot_is_bwd),
    .out_pred_dir(s2_pred_dir), .out_blk_id
  );

  // ---- E1-V2 Pipelined AAT-Lite: Stage 1+2 in S2 (bpu_aat_s2) -> aat_s3_q -> Stage 3 in S3 (bpu_aat_s3) ----
  bpu_aat_s2 u_aat_s2 (
    .en(d_valid && s2_m1_ok_q),
    .r1_q(r1_full),
    .s2_ftb_hit, .s2_ftb_ent,
    .s2_in_rng, .s2_slot_next, .s2_slot_hbits,
    .s2_ah_m1_key_base(s2_ah_m1_q.key_base), .s2_aftb_m1_q,
    .spec_ring, .far_hi,
    .aat_s3_req_o(aat_s3_req)
  );

  bpu_aat_s3 u_aat_s3 (
    .aat_s3_q, .s3_ah_m1_q,
    .ob_ras_ne(r_s3_q.blk.ck.r.cnt != '0),
    .ob_ras_top(r_s3_q.blk.ck.r.top),
    .far_hi, .ah_use_alt,
    .s3_aat_pred
  );

  assign s2_use_r0_aat = s2_ovr && r0_q.valid && r0_q.g.hit;
  assign s2_r0_aat     = make_aat_pred(r0_full.base, r0_full.g, r0_blk_hist_q);

  // ---- S2 parallel late evaluation (BackTAGE pol=2 -> SC -> LoopPredHw -> pure FF r_s3_q) ----
  bpu_s2_late_eval u_s2_late (
    .d_valid, .refetch, .blk_seq_q(s2_rec_id), .epoch_q, .s2_use_r0_aat, .s2_r0_aat,
    .r1_q(r1_full),
    .s2_ftb_hit, .s2_ftb_ent, .s2_ah_self0, .s2_ftb1_meta, .s2_ah_meta,
    .s2_out_taken(fin.taken),
    .s2_bnd, .s2_nslots, .s2_in_rng, .s2_win,
    .s2_slot_off, .s2_slot_ty, .s2_slot_next, .s2_slot_hbits,
    .s2_slot3_ras_op, .s2_slot3_ras_val, .s2_slot3_rvc, .s2_slot_is_bwd,
    .s2_bt_pre, .s2_sc_pre,
    .s2_neg_th_h(s2_sc_neg_th_h), .s2_neg_th_hi(s2_sc_neg_th_hi), .s2_neg_th4_h(s2_sc_neg_th4_h),
    .s2_first_h_neg(s2_sc_first_h_neg),
    .s2_lp,
    .r_s3_d
  );

  // ---- Control, speculative history/RAS, SC hist, PDCKPT ----
  logic [1:0]           h_mode, r_mode, r_op, hr_mode, rr_mode, rr_op;
  hist_ck_t             h_ck, h_ck_eff, hr_ck;
  logic                 h_push_en, hr_push_n;
  logic [HSYM_W-1:0]    h_push_bits, hr_push_bits;
  ras_ck_t              r_ck, rr_ck;
  logic [XLEN_BITS-1:0] r_val, rr_val;
  // Wave 10 Track 4: pre-registered 10b pure-FF h_ck.head (t=0.05ns) + pure-FF s3_ovr_ff decouples
  // refetch_BAR completely out of u_spec/u_n1_ck & u_cmd.ob_ck (0-cycle, SVA-verified every cycle).
  logic [HR_PTR_W-1:0]  ob_head_q, ob_head_d;

  bpu_ctl u_ctl (
    .refetch, .refetch_pd, .rep_ok_in, .rf_wb_conflict,
    .pd_valid, .pd_flush, .pdq_have, .icache_read_ready(icache_read_ready && !replay_read),
    .r0(r0_full), .r1(r1_full), .fin_diff, .sc_ovr(s3_ovr_ff),
    .d_valid, .s2_ovr, .sc_patch, .ovr, .squash_n, .hold_n(ctl_hold_n),
    .issue, .rf_s0_go, .s0_go, .pd_restore, .rep_ok
  );

  bpu_cmd u_cmd (
    .refetch, .pd_restore, .rep_ok, .ovr, .sc_ovr(s3_ovr_ff),
    .r1_ck(r1_full.ck), .s3_ck(unpack_ck_slim(r_s3_q.blk.ck)),
    .issue, .rf_s0_go, .pc(pc_q), .refetch_address, .g0, .g0_rf, .fin, .sc_fin(unpack_s3_pred(r_s3_q.s3_fin)),
    .pd_ck, .pd_hn, .pd_hbits, .pd_ras_op, .pd_ras_val,
    .rf_ck_rec(rf_eff_ck), .rf_type, .rf_pc, .rf_is_rvc,
    .h_mode, .h_ck, .h_push_en, .h_push_bits, .r_mode, .r_ck, .r_op, .r_val, .pc_d,
    .hr_mode, .hr_ck, .hr_push_n, .hr_push_bits, .rr_mode, .rr_ck, .rr_op, .rr_val
  );

  logic [RASQ_N-1:0] ck_write_slot_q, s3_ck_write_slot_q, eff_ck_write_slot;
  for (genvar j = 0; j < RASQ_N; j++) begin : g_ck_write_slot
    always_ff @(posedge clk) begin
      ck_write_slot_q[j]    <= (r0_q.ck.r.tosw == RASQ_W'(j));
      s3_ck_write_slot_q[j] <= ck_write_slot_q[j];
    end
  end
  assign eff_ck_write_slot = s3_ovr_ff ? s3_ck_write_slot_q : ck_write_slot_q;
  assign ob_head_d         = (r_s3_d.valid && r_s3_d.s3_ovr) ? r1_q.ck.head : r0_q.ck.head;
  assign h_ck_eff          = '{head: ob_head_q, ex_fh: h_ck.ex_fh, sc_fh: h_ck.sc_fh, bt_fh: h_ck.bt_fh};

  bpu_spec u_spec (
    .ck_write_slot_q(eff_ck_write_slot),
    .clk, .rst_n, .arch_taken_valid, .arch_hsym, .arch_ras_op, .arch_ras_val,
    .h_mode, .h_ck(h_ck_eff), .h_push_en, .h_push_bits, .r_mode, .r_ck, .r_op, .r_val,
    .spec_sc_ck, .rf_post_sc_ck,
    .spec_ck, .spec_ras_nonempty, .spec_ras_top, .spec_ex_fh, .spec_sc_fh, .spec_bt_fh,
    .spec_ring_o(spec_ring),
    .rf_post_ck, .rf_post_ras_nonempty, .rf_post_ras_top, .rf_post_ex_fh, .rf_post_sc_fh, .rf_post_bt_fh,
    .rf_ck_ras_ne, .rf_ck_ras_fold, .rf_ar_ras_ne, .rf_ar_ras_fold, .rf_ck_ex_fh0, .rf_ar_ex_fh0,
    .refetch, .issue, .rf_s0_go,
    .g0_h_en(g0.taken), .g0_h_bits(g0.hbits), .g0_r_op(g0.ras_op), .g0_r_val(g0.ras_val), .g0_r_fold,
    .rf_g0_ck_h_en, .rf_g0_ck_h_bits, .rf_g0_ar_h_en, .rf_g0_ar_h_bits,
    .rf_g0_r_op(g0_rf.ras_op), .rf_g0_r_val(g0_rf.ras_val), .rf_g0_r_fold,
    .rf_s0_tosr(rf_tosr_sel), .rf_s0_cnt(rf_sram_rc.ck.r.cnt), .rf_s0_rop, .rf_s0_rval,
    .hr_mode, .hr_ck, .hr_push_n, .hr_push_bits, .rr_mode, .rr_ck, .rr_op, .rr_val
  );

  bpu_sc_hist u_sc_hist (
    .clk, .rst_n,
    .refetch, .pd_restore, .rep_ok,
    .pd_sc_ck(pd_ck.sc), .rf_sc_ck(rf_eff_ck.sc), .rf_rec_base(rf_sram_rc.base),
    .rf_type, .rf_pc, .rf_is_rvc, .refetch_address,
    .ovr, .sc_ovr(sc_patch), .issue, .rf_s0_go, .s0_base(pc_q), .s0_blk_hist,
    .s0_imli_bwd_nt, .s0_imli_bwd_tk,
    .rf_s0_blk_hist_ck(hist_rf_ck), .rf_s0_blk_hist_ar(hist_rf_ar),
    .r0_valid(r0_q.valid), .r0_base(r0_full.base), .r0_s0_blk_lht(r0_q.s0_blk_lht),
    .r1_valid(r1_q.valid), .r1_base(r1_full.base), .r1_s0_blk_lht(r1_q.s0_blk_lht),
    .r1_sc_ck(r1_q.ck.sc), .s2_blk_hist, .s2_imli_bwd_nt, .s2_imli_bwd_tk,
    .s3_base(r_s3_q.blk.base), .s3_s0_blk_lht(r_s3_q.blk.s0_blk_lht),
    .s3_sc_ck(r_s3_q.blk.ck.sc), .s3_blk_hist(r_s3_q.s3_blk_hist),
    .train_valid, .train_pc, .train_br_type, .train_actual_dir, .train_target,
    .t0_pop_cond, .t0_pop_base, .t0_pop_dir,
    .spec_sc_ck, .s0_blk_lht, .rf_post_sc_ck, .rf_post_s0_blk_lht
  );

  bpu_pdq u_pdq (
    .clk, .rst_n, .pop(pd_valid), .push(d_valid), .push_ck(r1_full.ck), .push_base(r1_full.base),
    .clear(refetch), .head_valid(pdq_have), .head_ck(pd_ck), .head_base(pd_base)
  );

  // ---- Pipeline & 2-Ahead registers ----
  always_comb begin
    r1_d                 = r0_q;
    r1_d.valid           = r0_q.valid && !refetch && !ovr;
    r0_d                 = '0;
    r0_d.valid           = s0_go;
    r0_d.sq              = r1_d.valid;
    r0_d.ah_v            = rf_s0_go ? 1'b0 : ah_src_v;
    r0_d.ah_hit          = rf_s0_go ? 1'b0 : ah_hit;
    r0_d.ah_aftb_v       = rf_s0_go ? 1'b0 : (ah_src_v && ah_a1_raw_q.aftb_valid);
    r0_d.s0_uftb_hit     = rf_s0_go ? 1'b0 : ftb0_hit;
    r0_d.s0_aftb_hit     = rf_s0_go ? 1'b0 : s0_aftb_hit;
    r0_d.s0_aftb_used    = rf_s0_go ? 1'b0 : s0_aftb_used;
    r0_d.s0_aat_used     = rf_s0_go ? rf_aat_used : s0_aat_used;
    r0_d.s0_aftb_way     = rf_s0_go ? '0 : s0_aftb_way;
    r0_d.s0_aftb_inv_v   = rf_s0_go ? 1'b0 : s0_aftb_inv_v;
    r0_d.s0_aftb_inv_way = rf_s0_go ? '0 : s0_aftb_inv_way;
    r0_d.ah_key_base     = (!rf_s0_go && ah_src_v) ? ah_a1_raw_q.key_base : '0;
    r0_d.prev_base       = rf_s0_go ? '0 : sv39_pack(prev_base_q);
    r0_d.ah_key_ex_fh    = (!rf_s0_go && ah_src_v) ? ah_a1_raw_q.key_ex_fh : '0;
    r0_d.base            = s0_base_eff;
    r0_d.g               = pack_s3_pred(rf_s0_go ? g0_rf : g0);
    r0_d.ck              = pack_ck_slim(s0_ck_eff);
    r0_d.ah_dir_itt      = rf_s0_go ? '0 : s0_ah_dir_itt;
    r0_d.s0_blk_lht      = s0_blk_lht_eff;
    self0_v_d            = r1_d.valid && !r0_q.ah_v && ah_key_q.valid && (ah_key_q.key_base == r0_full.base);
    s1_m1_ok             = r0_q.valid && !refetch && !ovr &&
                           ah_a1_raw_q.valid && ah_a1_raw_q.aftb_valid && !ah_a1_hold_b1_q &&
                           (r0_q.prev_base != '0) && (ah_a1_raw_q.key_base == r0_q.prev_base);
    epoch_d              = epoch_q + EPOCH_W'(refetch && !pd_restore && !rep_ok);
    a2_gen_d             = a2_gen_q + 4'(refetch || (d_valid && (ftq_s2_idx == FTQ_IDX_WIDTH'(FTQ_SIZE - 1))));
  end

  always_comb begin
    logic [XLEN_BITS-1:0] ob_base;
    ex_fh0_t              ob_ex_fh0;
    ob_base           = sc_patch ? r_s3_q.blk.base      : r1_full.base;
    ob_ex_fh0         = sc_patch ? r_s3_q.blk.ck.ex_fh0 : r1_q.ck.ex_fh0;
    ah_key_d          = ah_key_q;
    ah_a1_raw_d       = ah_a1_raw_q;
    ah_aftb_a1_d      = ah_aftb_a1_q;
    ah_a1_hold_b1_d   = ah_a1_hold_b1_q;
    ah_a0_preloaded_d = ah_a0_preloaded_q;
    rf_b0_pred_d      = rf_b0_pred_q;
    s2_ovr_aat_en_d   = 1'b0;
    prev_base_d       = prev_base_q;
    if (refetch) begin
      ah_a1_raw_d.valid = 1'b0;
      ah_a1_hold_b1_d   = 1'b0;
      ah_a0_preloaded_d = 1'b0;
      if (rf_s0_go) begin
        ah_key_d     = '{valid: 1'b1, aftb_valid: !aftb_yield,
                         key_base: refetch_address, key_ex_fh: rf_post_ex_fh[0]};
        rf_b0_pred_d = '0;
        prev_base_d  = refetch_address;
      end else begin
        ah_key_d.valid = 1'b0;
        rf_b0_pred_d   = rep_ok ? rf_sram_rc.aat : '0;
        prev_base_d    = '0;
      end
    end else if (sc_patch) begin
      ah_key_d          = '{valid: 1'b1, aftb_valid: !aftb_yield, key_base: ob_base, key_ex_fh: ob_ex_fh0};
      ah_a1_raw_d.valid = 1'b0;
      ah_a1_hold_b1_d   = 1'b0;
      ah_a0_preloaded_d = 1'b1;
      rf_b0_pred_d      = s3_aat_pred;
      prev_base_d       = ob_base;
    end else if (s2_ovr) begin
      ah_key_d          = '{valid: 1'b0, aftb_valid: 1'b0, key_base: ob_base, key_ex_fh: ob_ex_fh0};
      ah_a0_preloaded_d = 1'b0;
      rf_b0_pred_d      = '0;
      s2_ovr_aat_en_d   = 1'b1;
      prev_base_d       = ob_base;
      // Mechanism A (OVR_B1): preserve A0/A1(ob) across B0 so B1 stays 3-block ahead warm!
      if (ah_a1_raw_q.valid && (sv39_unpack(ah_a1_raw_q.key_base) == ob_base)) begin
        ah_a1_hold_b1_d = 1'b1;
      end else if (ah_key_q.valid && (ah_key_q.key_base == ob_base)) begin
        ah_a1_raw_d     = '{valid: 1'b1, aftb_valid: ah_key_q.aftb_valid,
                            key_base: sv39_pack(ah_key_q.key_base), key_ex_fh: ah_key_q.key_ex_fh,
                            path_bit: 1'b0, raw: ah_sram_raw};
        ah_aftb_a1_d    = ah_aftb_sram_raw;
        ah_a1_hold_b1_d = 1'b1;
      end else begin
        ah_a1_raw_d.valid = 1'b0;
        ah_a1_hold_b1_d   = 1'b0;
      end
    end else if (issue) begin
      ah_key_d          = '{valid: 1'b1, aftb_valid: !aftb_yield, key_base: s0_base, key_ex_fh: spec_ex_fh[0]};
      ah_a0_preloaded_d = 1'b0;
      rf_b0_pred_d      = '0;
      prev_base_d       = s0_base;
      if (ah_a1_hold_b1_q) begin
        ah_a1_hold_b1_d      = 1'b0;
        ah_a1_raw_d.path_bit = (s0_base != block_bnd(sv39_unpack(ah_a1_raw_q.key_base)));
      end else begin
        ah_a1_raw_d  = '{valid: ah_key_q.valid, aftb_valid: ah_key_q.aftb_valid,
                         key_base: sv39_pack(ah_key_q.key_base), key_ex_fh: ah_key_q.key_ex_fh,
                         path_bit: (s0_base != block_bnd(ah_key_q.key_base)), raw: ah_sram_raw};
        ah_aftb_a1_d = ah_aftb_sram_raw;
      end
    end else begin
      // Stalled (!icache_read_ready): if s2_ovr_aat_en_q was pending, capture s3_aat_pred into rf_b0_pred_q!
      if (s2_ovr_aat_en_q) rf_b0_pred_d = s3_aat_pred;
      if (replay_read) begin
        ah_key_d.valid      = 1'b1;
        ah_key_d.aftb_valid = !aftb_yield;
      end
    end
  end

  // Precompute S3 rf_b0_cache_q update signals combinationally (strict S6 <= hygiene in always_ff)
  logic [RF_CACHE_SET_W-1:0] rf_c_upd_set;
  logic                      rf_c_upd_h0, rf_c_upd_h1, rf_c_upd_vic;
  rf_cache_ent_t             rf_c_upd_ent;

  always_comb begin
    logic [11:0] u_ct;
    rf_c_upd_set = rf_cache_set_idx(r_s3_q.blk.base);
    u_ct         = aat_base_tag(r_s3_q.blk.base);
    rf_c_upd_h0  = rf_b0_cache_q[rf_c_upd_set][0].valid && (rf_b0_cache_q[rf_c_upd_set][0].base_tag == u_ct);
    rf_c_upd_h1  = !rf_c_upd_h0 && rf_b0_cache_q[rf_c_upd_set][1].valid &&
                   (rf_b0_cache_q[rf_c_upd_set][1].base_tag == u_ct);
    rf_c_upd_vic = !rf_b0_cache_q[rf_c_upd_set][0].valid ? 1'b0
                   : (!rf_b0_cache_q[rf_c_upd_set][1].valid ? 1'b1 : rf_b0_lru_q[rf_c_upd_set]);
    rf_c_upd_ent = pack_rf_cache_ent(
        make_aat_pred(r_s3_q.blk.base, unpack_s3_pred(r_s3_q.s3_fin), r_s3_q.s3_blk_hist));
  end

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      pc_q <= '0; prev_base_q <= '0; r0_q <= '0; r1_q <= '0; r_s3_q <= '0;
      ob_head_q <= '0;
      epoch_q <= '0; a2_gen_q <= '0;
      ah_key_q.valid <= 1'b0; ah_key_q.aftb_valid <= 1'b0;
      ah_a1_raw_q.valid <= 1'b0; ah_a1_raw_q.aftb_valid <= 1'b0;
      ah_a1_hold_b1_q <= 1'b0; ah_a0_preloaded_q <= 1'b0;
      rf_b0_pred_q <= '0;
      s2_ovr_aat_en_q <= 1'b0;
      s2_m1_ok_q <= 1'b0;
      aat_s3_q.valid <= 1'b0;
      r_s4_rf_q.valid <= 1'b0;
      for (int s = 0; s < RF_CACHE_SETS; s++) begin
        rf_b0_cache_q[s][0].valid <= 1'b0;
        rf_b0_cache_q[s][1].valid <= 1'b0;
        rf_b0_lru_q[s]            <= 1'b0;
      end
      r0_blk_hist_q <= '0;
      self0_v_q <= 1'b0;
    end else begin
      pc_q <= pc_d; prev_base_q <= prev_base_d; r0_q <= r0_d; r1_q <= r1_d;
      ob_head_q <= ob_head_d;
      r_s3_q.valid <= r_s3_d.valid;
      if (r_s3_d.valid) begin
        r_s3_q.s3_ovr           <= r_s3_d.s3_ovr;
        r_s3_q.ftb_hit          <= r_s3_d.ftb_hit;
        r_s3_q.s2_out_taken     <= r_s3_d.s2_out_taken;
        r_s3_q.s2_ah_self0      <= r_s3_d.s2_ah_self0;
        r_s3_q.rec_id           <= r_s3_d.rec_id;
        r_s3_q.epoch            <= r_s3_d.epoch;
        r_s3_q.sc_pred_mask     <= r_s3_d.sc_pred_mask;
        r_s3_q.sc_low_conf_mask <= r_s3_d.sc_low_conf_mask;
        r_s3_q.s3_in_rng        <= r_s3_d.s3_in_rng;
        r_s3_q.s3_final_dir     <= r_s3_d.s3_final_dir;
        r_s3_q.blk              <= r_s3_d.blk;
        r_s3_q.s3_fin           <= r_s3_d.s3_fin;
        r_s3_q.s3_pred_dir      <= r_s3_d.s3_pred_dir;
        r_s3_q.s3_blk_hist      <= r_s3_d.s3_blk_hist;
        r_s3_q.s2_meta          <= r_s3_d.s2_meta;
        r_s3_q.s2_ah_meta       <= r_s3_d.s2_ah_meta;
        r_s3_q.bt_meta          <= r_s3_d.bt_meta;
        r_s3_q.lp_upd           <= r_s3_d.lp_upd;
        r_s3_q.use_r0_aat       <= r_s3_d.use_r0_aat;
        r_s3_q.r0_aat           <= r_s3_d.r0_aat;
      end
      // 1-entry S4 u_rf_rec write buffer (latches r_s3_q + s3_aat_pred, writes u_rf_rec & C2a+ next cycle!)
      r_s4_rf_q.valid <= r_s3_q.valid && !refetch;
      if (r_s3_q.valid && !refetch) begin
        r_s4_rf_q.id    <= r_s3_q.rec_id;
        r_s4_rf_q.epoch <= r_s3_q.epoch;
        r_s4_rf_q.base  <= sv39_pack(r_s3_q.blk.base);
        r_s4_rf_q.ck    <= pack_ck_rf(r_s3_q.blk.ck);
        r_s4_rf_q.aat   <= r_s3_q.use_r0_aat ? r_s3_q.r0_aat : s3_aat_pred;
      end
      // 32x2w pure-FF cold-B0 AAT cache update at S3 (Policy B: exact match to BpuPipe.cpp!)
      if (r_s3_q.valid && !refetch && r_s3_q.bt_meta.valid) begin
        if (r_s3_q.s3_fin.taken) begin
          if (rf_c_upd_h0 || rf_c_upd_h1) begin
            rf_b0_cache_q[rf_c_upd_set][rf_c_upd_h0 ? 1'b0 : 1'b1] <= rf_c_upd_ent;
            rf_b0_lru_q[rf_c_upd_set]                              <= rf_c_upd_h0 ? 1'b1 : 1'b0;
          end else if (!r_s3_q.blk.ah_v) begin
            rf_b0_cache_q[rf_c_upd_set][rf_c_upd_vic] <= rf_c_upd_ent;
            rf_b0_lru_q[rf_c_upd_set]                 <= !rf_c_upd_vic;
          end
        end else if (rf_c_upd_h0 || rf_c_upd_h1) begin
          rf_b0_cache_q[rf_c_upd_set][rf_c_upd_h0 ? 1'b0 : 1'b1].valid <= 1'b0;
          rf_b0_lru_q[rf_c_upd_set]                                    <= rf_c_upd_h0 ? 1'b0 : 1'b1;
        end
      end
      // S2 -> S3 pipelined AAT-Lite latch (clock-enabled on aat_s3_req.valid!)
      aat_s3_q.valid <= !refetch && aat_s3_req.valid;
      if (!refetch && aat_s3_req.valid) begin
        aat_s3_q.alt_pc      <= aat_s3_req.alt_pc;
        aat_s3_q.alt_ua_idx  <= aat_s3_req.alt_ua_idx;
        aat_s3_q.alt_ex_tag  <= aat_s3_req.alt_ex_tag;
        aat_s3_q.alt_itt_tag <= aat_s3_req.alt_itt_tag;
        aat_s3_q.alt_pay     <= aat_s3_req.alt_pay;
        s3_ah_m1_q           <= s2_ah_m1_q.ah;
      end
      epoch_q <= epoch_d; a2_gen_q <= a2_gen_d;
      ah_key_q <= ah_key_d; ah_a1_raw_q <= ah_a1_raw_d; ah_aftb_a1_q <= ah_aftb_a1_d;
      ah_a1_hold_b1_q <= ah_a1_hold_b1_d; ah_a0_preloaded_q <= ah_a0_preloaded_d;
      rf_b0_pred_q <= rf_b0_pred_d;
      s2_ovr_aat_en_q <= s2_ovr_aat_en_d;
      s2_m1_ok_q <= s1_m1_ok;
      if (s1_m1_ok) begin
        s2_ah_m1_q   <= pack_aat_s2_ah(ah_a1_raw_q);
        s2_aftb_m1_q <= ah_aftb_a1_q;
      end
      r0_blk_hist_q <= rf_s0_go ? hist_rf : s0_blk_hist;
      self0_v_q <= self0_v_d;
    end
    if (!rst_n) self0_raw_q <= '0;
    else if (self0_v_d) self0_raw_q <= ah_sram_raw;
    r0_ah_meta_q <= s0_ah_meta;
    r1_ah_meta_q <= r0_ah_meta_q;
  end

  // ---- External ports (sc_patch_en mutually exclusive with s2_wr_req) ----
  assign icache_read_valid          = s0_go;
  assign fetch_address              = s0_base_eff;
  assign override_valid             = ovr;
  assign override_squash_n          = squash_n;
  assign hold_n                     = ctl_hold_n;
  assign s2_wr_req                  = d_valid;
  assign sc_patch_en                = sc_patch;
  assign s3_valid                   = r_s3_q.valid && !refetch;
  assign s3_can_skip_mask           = bpu_s3_can_skip_mask(r_s3_q);
  assign s2_base_pc                 = r1_full.base;
  assign predict_next_fetch_address = sc_patch ? r_s3_q.s3_fin.next : fin.next;
  assign out_pred_dir               = sc_patch ? r_s3_q.s3_pred_dir : s2_pred_dir;

`ifndef SYNTHESIS
  ftb0_pre_t dbg_exp_ftb0_pre;
  always_comb dbg_exp_ftb0_pre = make_ftb0_pre(pc_q[12:1], ftb0_pay);
  always_ff @(posedge clk) begin
    if (rst_n && ftb0_hit) begin
      if (ftb0_pay.s0.valid &&
          ((ftb0_pre.f_lo0 !== dbg_exp_ftb0_pre.f_lo0) ||
           (ftb0_pre.carry0 !== dbg_exp_ftb0_pre.carry0) ||
           (ftb0_pre.off_in_rng[0] !== dbg_exp_ftb0_pre.off_in_rng[0])))
        $error("bpu: ftb0_pre s0 mismatch base=%0h", pc_q);
      if (ftb0_pay.s1.valid &&
          ((ftb0_pre.f_lo1 !== dbg_exp_ftb0_pre.f_lo1) ||
           (ftb0_pre.carry1 !== dbg_exp_ftb0_pre.carry1) ||
           (ftb0_pre.off_in_rng[1] !== dbg_exp_ftb0_pre.off_in_rng[1])))
        $error("bpu: ftb0_pre s1 mismatch base=%0h", pc_q);
      if (ftb0_pay.s0.valid && ftb0_pay.s1.valid &&
          ((ftb0_pre.s1_before_s0 !== dbg_exp_ftb0_pre.s1_before_s0) ||
           (ftb0_pre.off_neq !== dbg_exp_ftb0_pre.off_neq)))
        $error("bpu: ftb0_pre order mismatch base=%0h", pc_q);
    end
  end
  assert property (@(posedge clk) disable iff (!rst_n) !(s2_wr_req && sc_patch_en));
  assert property (@(posedge clk) disable iff (!rst_n) !(refetch && (s2_wr_req || sc_patch_en || ovr)));
  assert property (@(posedge clk) disable iff (!rst_n) !(sc_patch_en && s2_ovr));
  assert property (@(posedge clk) disable iff (!rst_n) !(!refetch && s3_ovr_ff && s0_late_rd));
  assert property (@(posedge clk) disable iff (!rst_n) !(rf_s0_go && pd_restore));
  assert property (@(posedge clk) disable iff (!rst_n) (ob_head_q === h_ck.head));
`endif

  logic unused_ok;
  assign unused_ok = ^{upd_pc, next_rf_blk[FTB_BLK_ID_W-1:FTB_RF_REC_W],
                       r_s4_rf_q.id[FTB_BLK_ID_W-1:FTB_RF_REC_W],
                       rf_sram_rc.ck.head, rf_sram_rc.ck.r.tosr, h_ck.head};

endmodule
`default_nettype wire
