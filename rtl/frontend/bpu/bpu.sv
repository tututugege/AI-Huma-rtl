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
    logic                   s0_aftb_hit;
    logic                   s0_aftb_used;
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
    r.s0_aftb_hit     = b.s0_aftb_hit;
    r.s0_aftb_used    = b.s0_aftb_used;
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

  // ---- Pipeline registers (A0 -> ah_key_q -> ah_a1_raw_q [S0] -> r0_q [S1] -> r1_q [S2] -> r_s3_q [S3]) ----
  logic [XLEN_BITS-1:0]    pc_q, pc_d, prev_base_q, prev_base_d;
  blk_pipe_t               r0_q, r0_d, r1_q, r1_d;
  blk_t                    r0_full, r1_full;
  s3_blk_t                 r_s3_q, r_s3_d;
  assign r0_full = unpack_blk_pipe(r0_q);
  assign r1_full = unpack_blk_pipe(r1_q);
  ah_pred_meta_t           r0_ah_meta_q, r1_ah_meta_q;
  ah_key_t                 ah_key_q, ah_key_d;
  ftb_ah_pipe_t            ah_a1_raw_q, ah_a1_raw_d;
  aftb_set_t               ah_aftb_a1_q, ah_aftb_a1_d;
  logic                    self0_v_q, self0_v_d;
  ftb_ah_raw_t             self0_raw_q;
  logic [EPOCH_W-1:0]      epoch_q, epoch_d;
  logic [FTB_BLK_ID_W-1:0] blk_seq_q, blk_seq_d;

  // ---- Control & S0 state ----
  ck_t                     spec_ck, pd_ck;
  sc_scalar_ck_t           spec_sc_ck;
  logic [SC_BLKLHT_B-1:0]  s0_blk_lht;
  logic                    spec_ras_nonempty, pdq_have, rep_ok_in;
  logic [XLEN_BITS-1:0]    spec_ras_top, pd_base, s0_base, s0_bnd;
  ex_fh_t                  spec_ex_fh;
  sc_fh_t                  spec_sc_fh;
  bt_fh_t                  spec_bt_fh;
  logic                    d_valid, s2_ovr, sc_patch, ovr, issue, s0_go, pd_restore, rep_ok;
  logic                    s3_ovr_ff;
  logic [1:0]              squash_n, ctl_hold_n;

  assign s0_base   = pc_q;
  assign s0_bnd    = block_bnd(s0_base);
  assign s3_ovr_ff = r_s3_q.valid && r_s3_q.s3_ovr;

  // ---- Single-bank internal u_rf_rec[256] pure single-port 1RW SRAM (519b <= 4x140b, 0-cycle read-priority) ----
  localparam int RF_BITS = $bits(bpu_rf_rec_t);
  logic [RF_BITS-1:0]      rf_rd_raw;
  bpu_rf_rec_t             rf_wd, rf_rc;
  logic                    rf_carried, rf_in_rng, rf_pc_canon;
  logic [FTB_VA_BITS-1:0]  rf_pc_hw, rf_pc_p1;
  logic [FTB_VA_BITS-5:0]  rf_pc_hi, rf_pc_hi_m1;

  always_comb begin
    rf_wd       = '{valid: 1'b1, id: blk_seq_q, epoch: epoch_q, base: sv39_pack(r1_q.base), ck: r1_q.ck};
    rf_rc       = bpu_rf_rec_t'(rf_rd_raw);
    rf_pc_canon = (rf_pc[XLEN_BITS-1:FTB_VA_BITS+1] == {(XLEN_BITS-FTB_VA_BITS-1){rf_pc[FTB_VA_BITS]}}) &&
                  !rf_pc[0];
    rf_pc_hw    = rf_pc[FTB_VA_BITS:SLOT_SHIFT];
    rf_pc_p1    = rf_pc_hw + FTB_VA_BITS'(1);
    rf_pc_hi    = rf_pc_hw[FTB_VA_BITS-1:4];
    rf_pc_hi_m1 = rf_pc_hi - (FTB_VA_BITS-4)'(1);
    rf_carried  = rf_rc.valid && (rf_rc.base == rf_pc_p1) &&
                  (rf_rc.base[FTB_VA_BITS-1] == rf_pc_hw[FTB_VA_BITS-1]);
    rf_in_rng   = (rf_rc.base[FTB_VA_BITS-1] == rf_pc_hw[FTB_VA_BITS-1]) &&
                  ((rf_pc_hw[3:0] >= rf_rc.base[3:0]) ? (rf_rc.base[FTB_VA_BITS-1:4] == rf_pc_hi)
                                                      : (rf_rc.base[FTB_VA_BITS-1:4] == rf_pc_hi_m1));
    rep_ok_in   = rf_valid && rf_pc_canon && rf_rc.valid && (rf_rc.id == rf_blk) && (rf_rc.epoch == epoch_q) &&
                  (rf_carried || rf_in_rng);
  end

  ttg_sram_1rw #(
    .DEPTH(FTB_RF_REC_N), .WIDTH(RF_BITS), .MASK_W(1), .TAG("BPU_RF_REC")
  ) u_rf_rec (
    .clk, .rst_n(rst_n), .rst_sw_addr(rst_sw_addr),
    .en   (next_rf_valid || d_valid),
    .we   (d_valid && !next_rf_valid),
    .addr (next_rf_valid ? next_rf_blk[FTB_RF_REC_W-1:0] : blk_seq_q[FTB_RF_REC_W-1:0]),
    .wdata(RF_BITS'(rf_wd)),
    .wmask(1'b1),
    .rdata(rf_rd_raw),
    .sram_cfg(sram_cfg)
  );

  // Wave 8 C2a: pure-FF 256x10b shadow of u_rf_rec[*].ck.head + 16x10b stage-1 read reg (rf_head_b_q).
  // Splits the 256:1 read mux across Cycle T-1 (next_rf_blk[7:4]) and Cycle T (pure-FF rf_blk[3:0]),
  // removing 370 ps 256x140 SRAM CK->Q from u_spec/u_r1_ck (540 ps 1024b ring mux) recovery path!
  logic [FTB_RF_REC_N-1:0][HR_PTR_W-1:0] rf_head_arr_q;
  logic [15:0][HR_PTR_W-1:0]             rf_head_b_q;
  logic [HR_PTR_W-1:0]                   rf_head_sel;

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      rf_head_arr_q <= '0;
    end else if (d_valid && !next_rf_valid) begin
      rf_head_arr_q[blk_seq_q[FTB_RF_REC_W-1:0]] <= r1_q.ck.head;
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
    if (rst_n && dbg_rf_v_q && (rf_head_b_q[dbg_rf_id_q[3:0]] !== rf_rc.ck.head))
      $error("bpu: rf_head shadow mismatch id=%0h shadow=%0h sram=%0h",
             dbg_rf_id_q, rf_head_b_q[dbg_rf_id_q[3:0]], rf_rc.ck.head);
    if (rst_n && rf_valid && (rf_head_sel !== rf_rc.ck.head))
      $error("bpu: rf_head_sel mismatch rf_blk=%0h shadow=%0h sram=%0h",
             rf_blk[FTB_RF_REC_W-1:0], rf_head_sel, rf_rc.ck.head);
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

  // ---- A0 2-Ahead & S0 Late 1RW SRAM read launch mux ----
  logic replay_pending_q, replay_read;
  logic ah_rd_en_eff, ftb1_spec_read, s0_late_rd;
  logic [XLEN_BITS-1:0] ah_rd_key_base;
  ex_tage_ix_t ah_rd_ex_ix;
  itt_ix_t     ah_rd_itt_ix;
  logic [EX_TN*BPU_AH_TAGE_BANKS-1:0] ah_bank_req0, ah_bank_req1;

  always_ff @(posedge clk) replay_pending_q <= rst_n && !refetch && ovr;
  // Pure-FF !s3_ovr_ff matches TM else-if priority (d.ovr > replay_pending): when replay_pending_q=1,
  // r1_q.valid is guaranteed 0 (cleared on prev ovr), so ovr can only be s3_ovr_ff; suppressing
  // replay_read on s3_ovr_ff prevents spurious ahead SRAM reads from blocking AFTB WrBuf drain.
  assign replay_read    = replay_pending_q && !icache_read_ready && !s3_ovr_ff;
  assign ah_rd_en_eff   = !refetch && (replay_read || icache_read_ready);
  assign ah_rd_key_base = replay_read ? ah_key_q.key_base : s0_base;
  assign ftb1_spec_read = !refetch && icache_read_ready;
  // Pure-FF S0 read enable for BackTAGE 4t & Compact SC 8m (0 dependency on S2 d.ovr!)
  assign s0_late_rd     = !refetch && icache_read_ready && !s3_ovr_ff;

  always_comb begin
    ah_rd_ex_ix  = '0;
    ah_rd_itt_ix = '0;
    if (replay_read) begin
      ah_rd_ex_ix.idx  = ah_ex_tage_idx(ah_key_q.key_base, ah_key_q.key_ex_fh);
      ah_rd_ex_ix.idx1 = ah_ex_tage_idx1(ah_key_q.key_base, ah_rd_ex_ix.idx);
      ah_rd_itt_ix.idx = ah_itt_idx(ah_key_q.key_base, ah_key_q.key_ex_fh);
    end else begin
      ah_rd_ex_ix.idx  = ah_ex_tage_idx(s0_base, spec_ex_fh[0]);
      ah_rd_ex_ix.idx1 = ah_ex_tage_idx1(s0_base, ah_rd_ex_ix.idx);
      ah_rd_itt_ix.idx = ah_itt_idx(s0_base, spec_ex_fh[0]);
    end
  end
  localparam int AH_TAGE_BK_W = (BPU_AH_TAGE_BANKS > 1) ? $clog2(BPU_AH_TAGE_BANKS) : 1;
  for (genvar t = 0; t < EX_TN; t++) begin : g_ahead_table
    for (genvar b = 0; b < BPU_AH_TAGE_BANKS; b++) begin : g_read_bank
      assign ah_bank_req0[t * BPU_AH_TAGE_BANKS + b] =
          ah_rd_en_eff && (ah_rd_ex_ix.idx[t][AH_TAGE_BK_W-1:0]  == AH_TAGE_BK_W'(b));
      assign ah_bank_req1[t * BPU_AH_TAGE_BANKS + b] =
          ah_rd_en_eff && (ah_rd_ex_ix.idx1[t][AH_TAGE_BK_W-1:0] == AH_TAGE_BK_W'(b));
    end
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
  logic                 s0_aftb_hit, s0_aftb_used, s0_aftb_inv_v;
  logic [AFTB_WAY_W-1:0] s0_aftb_way, s0_aftb_inv_way;
  logic [1:0]           s2_ftb_way;
  pred_t                g0, fin;
  sc_blk_hist_t         s0_blk_hist, s2_blk_hist;
  bt_s2_pre_t           s2_bt_pre;
  sc_s2_pre_t           s2_sc_pre;
  logic [7:0]           s2_sc_upd_th_hi;
  logic signed [6:0]    s2_sc_pupd_th;
  logic                 s2_sc_first_h_neg, s2_sc_second_h_neg;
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

  assign s2_ff_en    = d_valid && s2_ftb_hit && !r1_q.g.hit && fin.taken;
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
    aftb_ff_enq.valid   = d_valid && r1_q.ah_v && (aftb_miss_fill || aftb_stale_ref || aftb_alias_inv);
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
    .s0_base, .ah_rd_en(ah_rd_en_eff), .ah_rd_key_base, .ah_bank_req0, .ah_bank_req1, .ah_rd_ex_ix, .ah_rd_itt_ix,
    .ftb0_hit, .ftb0_pay, .ftb0_pre,
    .uftb_rd_touch_en(s0_go), .uftb_rd_ah_cold(!ah_src_v), .uftb_rd_aftb_hit(s0_aftb_hit),
    .far_hi, .ah_sram_raw, .ah_aftb_sram_raw, .ah_use_alt,
    .s0_ftb_read(ftb1_spec_read), .s0_late_rd,
    .s0_sc_fh(spec_sc_fh), .s0_sc_ck(spec_sc_ck), .s0_blk_lht, .s0_bt_fh(spec_bt_fh),
    .s1_valid(r0_q.valid), .s1_base(r0_full.base), .s1_bt_fh(r0_q.ck.bt_fh),
    .s2_base(r1_full.base),
    .s2_ftb_hit, .s2_ftb_way, .s2_ftb_ent,
    .s2_bt_pre, .s2_sc_pre, .s2_sc_upd_th_hi, .s2_sc_pupd_th, .s2_sc_first_h_neg, .s2_sc_second_h_neg,
    .s2_lp_cond_v, .s2_lp_off(s2_slot_off), .s2_lp_carried(s2_ftb_ent.pay.carried), .s2_lp_o(s2_lp),
    .s3_loop_upd_v(r_s3_q.valid), .s3_loop_upd(r_s3_q.lp_upd),
    .ff_en, .ff_ah_cold, .ff_pref_off, .ff_base, .ff_ent, .aftb_enq_i(aftb_ff_enq),
    .upd_en, .upd_start, .upd_ex_fh_tag, .upd_ah_v, .upd_ah_self0, .upd_ah_key_base, .upd_prev_base,
    .train_idx, .upd_ftb1_meta, .upd_ah_meta,
    .upd_sc_fh, .upd_sc_sc, .upd_sc_blk_lht, .upd_sc_pred_mask, .upd_sc_low_conf_mask, .upd_bt_meta,
    .upd_br, .upd_pre, .upd_pc,
    .clr_en(pd_valid && pd_nb_valid && pdq_have), .clr_base(pd_base), .clr_pc(pd_nb_pc)
  );

  // ---- S0 / S2 main evaluation (untouched critical path) ----
  bpu_eval u_eval (
    .refetch,
    .s0_base, .s0_bnd, .spec_ex_fh, .prev_base_q,
    .s0_ras_nonempty(spec_ras_nonempty), .s0_ras_top(spec_ras_top),
    .ah_a1_raw_q, .ah_aftb_a1_q, .ftb0_hit, .ftb0_pay, .ftb0_pre, .far_hi, .ah_use_alt,
    .r1_q(r1_full), .r1_ah_meta_q, .self0_v_q, .self0_raw_q,
    .s2_ftb_hit, .s2_ftb_way, .s2_ftb_ent, .blk_seq_q,
    .ah_src_v, .ah_hit, .s0_ah_dir_itt, .g0, .s0_blk_hist, .s0_ah_meta,
    .s0_aftb_hit, .s0_aftb_used, .s0_aftb_way, .s0_aftb_inv_v, .s0_aftb_inv_way,
    .fin, .fin_diff, .s2_blk_hist, .s2_ah_self0, .s2_ftb1_meta, .s2_ah_meta,
    .s2_bnd_o(s2_bnd), .s2_nslots_o(s2_nslots), .s2_in_rng_o(s2_in_rng), .s2_win_o(s2_win),
    .s2_slot_off_o(s2_slot_off), .s2_slot_ty_o(s2_slot_ty), .s2_slot_next_o(s2_slot_next),
    .s2_slot_hbits_o(s2_slot_hbits), .s2_slot3_ras_op_o(s2_slot3_ras_op),
    .s2_slot3_ras_val_o(s2_slot3_ras_val), .s2_slot3_rvc_o(s2_slot3_rvc), .s2_slot_is_bwd_o(s2_slot_is_bwd),
    .out_pred_dir(s2_pred_dir), .out_blk_id
  );

  // ---- S2 parallel late evaluation (BackTAGE pol=2 -> SC -> LoopPredHw -> pure FF r_s3_q) ----
  bpu_s2_late_eval u_s2_late (
    .d_valid, .refetch, .blk_seq_q, .r1_q(r1_full),
    .s2_ftb_hit, .s2_ftb_ent, .s2_ah_self0, .s2_ftb1_meta, .s2_ah_meta,
    .s2_out_taken(fin.taken),
    .s2_bnd, .s2_nslots, .s2_in_rng, .s2_win,
    .s2_slot_off, .s2_slot_ty, .s2_slot_next, .s2_slot_hbits,
    .s2_slot3_ras_op, .s2_slot3_ras_val, .s2_slot3_rvc, .s2_slot_is_bwd,
    .s2_bt_pre, .s2_sc_pre,
    .s2_upd_th_hi(s2_sc_upd_th_hi), .s2_pupd_th(s2_sc_pupd_th),
    .s2_first_h_neg(s2_sc_first_h_neg), .s2_second_h_neg(s2_sc_second_h_neg),
    .s2_lp,
    .r_s3_d
  );

  // ---- Control, speculative history/RAS, SC hist, PDCKPT ----
  logic [1:0]           h_mode, r_mode, r_op, hr_mode, rr_mode, rr_op;
  hist_ck_t             h_ck, hr_ck;
  logic                 h_push_en, hr_push_n;
  logic [HSYM_W-1:0]    h_push_bits, hr_push_bits;
  ras_ck_t              r_ck, rr_ck;
  logic [XLEN_BITS-1:0] r_val, rr_val;

  bpu_ctl u_ctl (
    .refetch, .refetch_pd, .rep_ok_in,
    .pd_valid, .pd_flush, .pdq_have, .icache_read_ready(icache_read_ready && !replay_read),
    .r0(r0_full), .r1(r1_full), .fin_diff, .sc_ovr(s3_ovr_ff),
    .d_valid, .s2_ovr, .sc_patch, .ovr, .squash_n, .hold_n(ctl_hold_n), .issue, .s0_go, .pd_restore, .rep_ok
  );

  ck_t rf_ck_cmd;
  always_comb begin
    rf_ck_cmd        = unpack_ck_slim(rf_rc.ck);
    rf_ck_cmd.h.head = rf_head_sel;
  end

  bpu_cmd u_cmd (
    .refetch, .pd_restore, .rep_ok, .ovr, .sc_ovr(sc_patch),
    .r1_ck(r1_full.ck), .s3_ck(unpack_ck_slim(r_s3_q.blk.ck)),
    .issue, .pc(pc_q), .refetch_address, .g0, .fin, .sc_fin(unpack_s3_pred(r_s3_q.s3_fin)),
    .pd_ck, .pd_hn, .pd_hbits, .pd_ras_op, .pd_ras_val,
    .rf_ck_rec(rf_ck_cmd), .rf_type, .rf_pc, .rf_is_rvc,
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
  assign eff_ck_write_slot = sc_patch ? s3_ck_write_slot_q : ck_write_slot_q;

  bpu_spec u_spec (
    .ck_write_slot_q(eff_ck_write_slot),
    .clk, .rst_n, .arch_taken_valid, .arch_hsym, .arch_ras_op, .arch_ras_val,
    .h_mode, .h_ck, .h_push_en, .h_push_bits, .r_mode, .r_ck, .r_op, .r_val,
    .spec_sc_ck, .spec_ck, .spec_ras_nonempty, .spec_ras_top, .spec_ex_fh, .spec_sc_fh, .spec_bt_fh,
    .refetch, .issue,
    .g0_h_en(g0.taken), .g0_h_bits(g0.hbits), .g0_r_op(g0.ras_op), .g0_r_val(g0.ras_val),
    .hr_mode, .hr_ck, .hr_push_n, .hr_push_bits, .rr_mode, .rr_ck, .rr_op, .rr_val
  );

  bpu_sc_hist u_sc_hist (
    .clk, .rst_n,
    .refetch, .pd_restore, .rep_ok,
    .pd_sc_ck(pd_ck.sc), .rf_sc_ck(rf_rc.ck.sc), .rf_rec_base(rf_rc.base),
    .rf_type, .rf_pc, .rf_is_rvc, .refetch_address,
    .ovr, .sc_ovr(sc_patch), .issue, .s0_base, .s0_blk_hist,
    .r0_valid(r0_q.valid), .r0_base(r0_full.base), .r0_s0_blk_lht(r0_q.s0_blk_lht),
    .r1_valid(r1_q.valid), .r1_base(r1_full.base), .r1_s0_blk_lht(r1_q.s0_blk_lht),
    .r1_sc_ck(r1_q.ck.sc), .s2_blk_hist,
    .s3_base(r_s3_q.blk.base), .s3_s0_blk_lht(r_s3_q.blk.s0_blk_lht),
    .s3_sc_ck(r_s3_q.blk.ck.sc), .s3_blk_hist(r_s3_q.s3_blk_hist),
    .train_valid, .train_pc, .train_br_type, .train_actual_dir, .train_target,
    .t0_pop_cond, .t0_pop_base, .t0_pop_dir,
    .spec_sc_ck, .s0_blk_lht
  );

  bpu_pdq u_pdq (
    .clk, .rst_n, .pop(pd_valid), .push(d_valid), .push_ck(r1_full.ck), .push_base(r1_full.base),
    .clear(refetch), .head_valid(pdq_have), .head_ck(pd_ck), .head_base(pd_base)
  );

  // ---- Pipeline & 2-Ahead registers ----
  always_comb begin
    r1_d              = r0_q;
    r1_d.valid        = r0_q.valid && !refetch && !ovr;
    r0_d              = '0;
    r0_d.valid        = s0_go;
    r0_d.sq           = r1_d.valid;
    r0_d.ah_v           = ah_src_v;
    r0_d.ah_hit         = ah_hit;
    r0_d.s0_aftb_hit    = s0_aftb_hit;
    r0_d.s0_aftb_used   = s0_aftb_used;
    r0_d.s0_aftb_way    = s0_aftb_way;
    r0_d.s0_aftb_inv_v  = s0_aftb_inv_v;
    r0_d.s0_aftb_inv_way = s0_aftb_inv_way;
    r0_d.ah_key_base  = ah_a1_raw_q.key_base;
    r0_d.prev_base    = sv39_pack(prev_base_q);
    r0_d.ah_key_ex_fh = ah_a1_raw_q.key_ex_fh;
    r0_d.base         = s0_base;
    r0_d.g            = pack_s3_pred(g0);
    r0_d.ck           = pack_ck_slim(spec_ck);
    r0_d.ah_dir_itt   = s0_ah_dir_itt;
    r0_d.s0_blk_lht   = s0_blk_lht;
    self0_v_d         = r1_d.valid && !r0_q.ah_v && ah_key_q.valid && (ah_key_q.key_base == r0_full.base);
    epoch_d           = epoch_q + EPOCH_W'(refetch && !pd_restore && !rep_ok);
    blk_seq_d         = blk_seq_q + FTB_BLK_ID_W'(d_valid);
  end

  always_comb begin
    logic [XLEN_BITS-1:0] ob_base;
    ex_fh0_t              ob_ex_fh0;
    ob_base      = sc_patch ? r_s3_q.blk.base : r1_full.base;
    ob_ex_fh0    = sc_patch ? r_s3_q.blk.ck.ex_fh0         : r1_q.ck.ex_fh0;
    ah_key_d     = ah_key_q;
    ah_a1_raw_d  = ah_a1_raw_q;
    ah_aftb_a1_d = ah_aftb_a1_q;
    prev_base_d  = prev_base_q;
    if (refetch) begin
      ah_key_d.valid    = 1'b0;
      ah_a1_raw_d.valid = 1'b0;
      prev_base_d       = '0;
    end else if (ovr) begin
      ah_a1_raw_d.valid = 1'b0;
      ah_key_d          = '{valid: 1'b0, key_base: ob_base, key_ex_fh: ob_ex_fh0};
      prev_base_d       = ob_base;
    end else if (replay_read) begin
      ah_key_d.valid = 1'b1;
    end else if (s0_go) begin
      ah_key_d     = '{valid: 1'b1, key_base: s0_base, key_ex_fh: spec_ex_fh[0]};
      ah_a1_raw_d  = '{valid: ah_key_q.valid, key_base: sv39_pack(ah_key_q.key_base),
                       key_ex_fh: ah_key_q.key_ex_fh, path_bit: s0_base != block_bnd(ah_key_q.key_base),
                       raw: ah_sram_raw};
      ah_aftb_a1_d = ah_aftb_sram_raw;
      prev_base_d  = s0_base;
    end
  end

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      pc_q <= '0; prev_base_q <= '0; r0_q <= '0; r1_q <= '0; r_s3_q <= '0;
      epoch_q <= '0; blk_seq_q <= '0;
      ah_key_q.valid <= 1'b0; ah_a1_raw_q.valid <= 1'b0;
      self0_v_q <= 1'b0;
    end else begin
      pc_q <= pc_d; prev_base_q <= prev_base_d; r0_q <= r0_d; r1_q <= r1_d;
      r_s3_q.valid <= r_s3_d.valid;
      if (r_s3_d.valid) begin
        r_s3_q.s3_ovr           <= r_s3_d.s3_ovr;
        r_s3_q.ftb_hit          <= r_s3_d.ftb_hit;
        r_s3_q.s2_out_taken     <= r_s3_d.s2_out_taken;
        r_s3_q.s2_ah_self0      <= r_s3_d.s2_ah_self0;
        r_s3_q.rec_id           <= r_s3_d.rec_id;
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
      end
      epoch_q <= epoch_d; blk_seq_q <= blk_seq_d;
      ah_key_q <= ah_key_d; ah_a1_raw_q <= ah_a1_raw_d; ah_aftb_a1_q <= ah_aftb_a1_d;
      self0_v_q <= self0_v_d;
    end
    if (!rst_n) self0_raw_q <= '0;
    else if (self0_v_d) self0_raw_q <= ah_sram_raw;
    r0_ah_meta_q <= s0_ah_meta;
    r1_ah_meta_q <= r0_ah_meta_q;
  end

  // ---- External ports (sc_patch_en mutually exclusive with s2_wr_req) ----
  assign icache_read_valid          = s0_go;
  assign fetch_address              = s0_base;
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
  always_comb dbg_exp_ftb0_pre = make_ftb0_pre(s0_base[12:1], ftb0_pay);
  always_ff @(posedge clk) begin
    if (rst_n && ftb0_hit) begin
      if (ftb0_pay.s0.valid &&
          ((ftb0_pre.f_lo0 !== dbg_exp_ftb0_pre.f_lo0) ||
           (ftb0_pre.carry0 !== dbg_exp_ftb0_pre.carry0) ||
           (ftb0_pre.off_in_rng[0] !== dbg_exp_ftb0_pre.off_in_rng[0])))
        $error("bpu: ftb0_pre s0 mismatch base=%0h", s0_base);
      if (ftb0_pay.s1.valid &&
          ((ftb0_pre.f_lo1 !== dbg_exp_ftb0_pre.f_lo1) ||
           (ftb0_pre.carry1 !== dbg_exp_ftb0_pre.carry1) ||
           (ftb0_pre.off_in_rng[1] !== dbg_exp_ftb0_pre.off_in_rng[1])))
        $error("bpu: ftb0_pre s1 mismatch base=%0h", s0_base);
      if (ftb0_pay.s0.valid && ftb0_pay.s1.valid &&
          ((ftb0_pre.s1_before_s0 !== dbg_exp_ftb0_pre.s1_before_s0) ||
           (ftb0_pre.off_neq !== dbg_exp_ftb0_pre.off_neq)))
        $error("bpu: ftb0_pre order mismatch base=%0h", s0_base);
    end
  end
  assert property (@(posedge clk) disable iff (!rst_n) !(s2_wr_req && sc_patch_en));
  assert property (@(posedge clk) disable iff (!rst_n) !(refetch && (s2_wr_req || sc_patch_en || ovr)));
  assert property (@(posedge clk) disable iff (!rst_n) !(sc_patch_en && s2_ovr));
  assert property (@(posedge clk) disable iff (!rst_n) !(s3_ovr_ff && s0_late_rd));
`endif

  logic unused_ok;
  assign unused_ok = ^{upd_pc, next_rf_blk[FTB_BLK_ID_W-1:FTB_RF_REC_W]};

endmodule
`default_nettype wire
