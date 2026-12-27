// Ref: front-end/BPU/BpuFtb.h & BPU_pipe.h (Unified S3 arrays: FTB, Skew-TAGE, ITT, BackTAGE, SC, Loop)
`default_nettype none

module bpu_ftb_arrays import ttg_cfg_pkg::*; import bpu_pkg::*; import bpu_stage_pkg::*; import bpu_types_pkg::*;
  import ttg_sram_pkg::*; (
  input  logic                     clk,
  input  logic                     rst_n,
  input  logic [SRAM_SWEEP_AW-1:0] rst_sw_addr,
`ifdef VERILATOR
  input  sram_cfg_t                sram_cfg = DEFAULT_SRAM_CFG,
`else
  input  sram_cfg_t                sram_cfg,
`endif
  input  logic                     refetch,
  // S0 uFTB (pure-FF pc_q ONLY: Wall #2A cut!) + S0 SRAMs (s0_base) + A0 2-Ahead 1RW SRAM read launch
  input  logic [XLEN_BITS-1:0]     s0_uftb_base,
  input  logic [XLEN_BITS-1:0]     s0_base,
  input  logic                     ah_rd_en,
  input  logic                     aftb_rd_yield_en,
  input  logic [XLEN_BITS-1:0]     ah_rd_key_base,
  input  logic [EX_TN*BPU_AH_TAGE_BANKS-1:0] ah_bank_req0,
  input  logic [EX_TN*BPU_AH_TAGE_BANKS-1:0] ah_bank_req1,
  input  ex_tage_ix_t              ah_rd_ex_ix,
  input  itt_ix_t                  ah_rd_itt_ix,
  output logic                     ftb0_hit,
  output uftb_pay_t                ftb0_pay,
  output ftb0_pre_t                ftb0_pre,
  input  logic                     uftb_rd_touch_en,
  input  logic                     uftb_rd_ah_cold,
  input  logic                     uftb_rd_aftb_hit,
  output far_hi_state_t            far_hi,
  output ftb_ah_raw_t              ah_sram_raw,
  output aftb_set_t                ah_aftb_sram_raw,
  output logic                     aftb_yield_o,
  output logic [63:0]              ah_use_alt,
  // Registered u_ftb1 FtbWrBuf status for EXP-118 win64_wbp same-bank check
  output logic                     ftb1_wb_v_o,
  output logic [$clog2(BPU_FTB1_BANKS)-1:0] ftb1_wb_bk_o,
  // S0 launches Main FTB1 + BackTAGE 4t + Compact SC 8m 1RW reads; S1 matches/pre-reduces -> S2 FF
  input  logic                     s0_ftb_read,
  input  logic                     s0_late_rd,
  input  sc_fh_t                   s0_sc_fh,
  input  sc_scalar_ck_t            s0_sc_ck,
  input  logic [SC_BLKLHT_B-1:0]   s0_blk_lht,
  input  bt_fh_t                   s0_bt_fh,
  input  logic                     s1_valid,
  input  logic [XLEN_BITS-1:0]     s1_base,
  input  bt_fh_t                   s1_bt_fh,
  input  logic [XLEN_BITS-1:0]     s2_base,
  output logic                     s2_ftb_hit,
  output logic [1:0]               s2_ftb_way,
  output ftb_ent_t                 s2_ftb_ent,
  output bt_s2_pre_t               s2_bt_pre,
  output sc_s2_pre_t               s2_sc_pre,
  output logic [7:0]               s2_sc_upd_th_hi,
  output logic signed [6:0]        s2_sc_pupd_th,
  output logic                     s2_sc_first_h_neg,
  output logic                     s2_sc_second_h_neg,
  // LoopPredHw S2 lookup & pure-FF S3 graduation update (commit uses pure-FF BRQ T1 upd_en/upd_pc/upd_br below)
  input  logic [FTB_SLOTS-1:0]     s2_lp_cond_v,
  input  logic [3:0]               s2_lp_off [FTB_SLOTS],
  input  logic                     s2_lp_carried,
  output lp_s2_slot_out_t          s2_lp_o   [FTB_SLOTS],
  input  logic                     s3_loop_upd_v,
  input  lp_s2_upd_t               s3_loop_upd,
  // S2/S3 uFTB FastFill (active only when commit upd_en == 0) + S2 AFTB FastFill enqueue
  input  logic                     ff_en,
  input  logic                     ff_ah_cold,
  input  logic [3:0]               ff_pref_off,
  input  logic [XLEN_BITS-1:0]     ff_base,
  input  ftb_ent_t                 ff_ent,
  input  aftb_enq_t                aftb_enq_i,
  // Registered T1 commit update from bpu_ftb_brq (ZERO T0 read!)
  input  logic                     upd_en,
  input  logic [XLEN_BITS-1:0]     upd_start,
  input  ex_fh_tag_t               upd_ex_fh_tag,
  input  logic                     upd_ah_v,
  input  logic                     upd_ah_self0,
  input  logic [XLEN_BITS-1:0]     upd_ah_key_base,
  input  logic [XLEN_BITS-1:0]     upd_prev_base,
  input  logic [EX_TN*EX_TAGE_IDX_W-1:0] train_idx,
  input  ftb1_lookup_meta_t        upd_ftb1_meta,
  input  ah_pred_meta_t            upd_ah_meta,
  input  sc_fh_t                   upd_sc_fh,
  input  sc_scalar_ck_t            upd_sc_sc,
  input  logic [SC_BLKLHT_B-1:0]   upd_sc_blk_lht,
  input  logic [FTB_SLOTS-1:0]     upd_sc_pred_mask,
  input  logic [FTB_SLOTS-1:0]     upd_sc_low_conf_mask,
  input  bt_meta_t                 upd_bt_meta,
  input  ftb_br_upd_t              upd_br,
  input  ftb_upd_pre_t             upd_pre,
  input  logic [XLEN_BITS-1:0]     upd_pc,
  // Predecode false-branch slot clear
  input  logic                     clr_en,
  input  logic [XLEN_BITS-1:0]     clr_base,
  input  logic [XLEN_BITS-1:0]     clr_pc
);

  // ---- Predict read bank mask for Main FTB1 (Predict-Always-Wins) ----
  logic [BPU_FTB1_BANKS-1:0] ftb1_rd_mask;
  always_comb begin
    ftb1_rd_mask = '0;
    if (s0_ftb_read) ftb1_rd_mask[s2_bank_of_pc(s0_base)] = 1'b1;
  end

  // ---- Inter-module commit plan & self0/2-Ahead/Skew-TAGE/BackTAGE/SC index reconstruction ----
  logic                  ftb1_sl_v, ftb1_sl_v_raw, ftb1_any_v;
  logic [FTB_SLOT_W-1:0] ftb1_sl_idx;
  logic [1:0]            ftb1_sl_ctr;
  ftb_ent_t              ftb1_new_ent;
  logic                  s2_slot_meta_ok, has_ah, is_s0_train;
  logic                  ah_tage_upd_en, ah_itt_upd_en, bt_upd_en;
  logic [XLEN_BITS-1:0]  ah_kbase, ah_pbase;
  ex_fh0_t               ah_kfh;
  ex_fh_t                upd_ex_fh_full;
  ex_tage_ix_t           upd_ah_ex_ix;
  itt_ix_t               upd_ah_itt_ix;
  sc_upd_req_t           sc_upd_req;

  assign ftb1_sl_v = upd_en && ftb1_any_v && ftb1_sl_v_raw;

  always_comb begin
    logic [EX_TN-1:0][EX_TAGE_IDX_W-1:0] tr_idx_u;
    logic                                sc_need_upd, use_bt_ctx;
    logic [3:0]                          sm_pcpn;
    logic [2:0]                          sm_prov_cnt;
    logic [1:0]                          sm_base_cnt;
    logic                                sm_pred, sm_alt;

    has_ah           = upd_ah_v || upd_ah_self0;
    is_s0_train      = !upd_ah_v && upd_ah_self0;
    ah_kbase         = is_s0_train ? upd_start : upd_ah_key_base;
    ah_kfh           = '0;
    ah_pbase         = is_s0_train ? '0 : upd_prev_base;
    upd_ex_fh_full   = unpack_ex_fh_tag(upd_ex_fh_tag);
    upd_ah_ex_ix     = make_ah_ex_tage_index(ah_kbase, upd_start, ah_kfh, upd_ex_fh_full, ah_pbase, is_s0_train);
    upd_ah_itt_ix    = make_ah_itt_index(ah_kbase, upd_start, ah_kfh, upd_ex_fh_full, ah_pbase, is_s0_train);
    tr_idx_u          = train_idx;
    upd_ah_ex_ix.idx  = tr_idx_u;
    upd_ah_ex_ix.idx1 = ah_ex_tage_idx1(ah_kbase, tr_idx_u);
    // S1a Folded 2-Slot: logical slots 2..3 invert tag MSB bit[10] to prevent aliasing with slots 0..1
    for (int t = 0; t < EX_TN; t++) begin
      upd_ah_ex_ix.tag[t][EX_TAGE_TAG_W-1] = upd_ah_ex_ix.tag[t][EX_TAGE_TAG_W-1] ^ ftb1_sl_idx[1];
    end
    for (int k = 0; k < NITT; k++) begin
      upd_ah_itt_ix.idx[k] = FTB_ITT_IDX_W'(tr_idx_u[ITT_EX_MAP[k]]) ^
                             FTB_ITT_IDX_W'((ah_blk_w(ah_kbase) >> 10) ^ (ah_blk_w(ah_kbase) >> 11));
    end
    ah_tage_upd_en  = upd_en && has_ah && (upd_br.br_type == BR_DIRECT) && ftb1_any_v && ftb1_sl_v_raw;
    ah_itt_upd_en   = upd_en && has_ah && ftb_br_ind(upd_br.br_type) && upd_br.actual_dir;
    s2_slot_meta_ok = upd_ftb1_meta.hit &&
                      btbx_slot_valid(upd_ftb1_meta.ent.pay, ftb1_sl_idx) &&
                      (btbx_slot_off(upd_ftb1_meta.ent.pay, ftb1_sl_idx) == upd_br.offset);
    bt_upd_en       = upd_en && (upd_br.br_type == BR_DIRECT) && ftb1_any_v && ftb1_sl_v_raw &&
                      s2_slot_meta_ok && upd_bt_meta.valid;

    // 2-bit per-slot S2 pre-filter for Compact SC RMW enqueue (matches BpuFtb.h:1410-1448)
    sc_need_upd = 1'b1;
    if (upd_ftb1_meta.hit && s2_slot_meta_ok) begin
      sc_need_upd = (upd_sc_pred_mask[ftb1_sl_idx] != upd_br.actual_dir) || upd_sc_low_conf_mask[ftb1_sl_idx];
    end
    sm_pcpn     = upd_ah_meta.ex_tage[ftb1_sl_idx].pcpn;
    sm_prov_cnt = upd_ah_meta.ex_tage[ftb1_sl_idx].prov_cnt;
    sm_base_cnt = upd_ah_meta.ex_tage[ftb1_sl_idx].base_cnt;
    sm_pred     = upd_ah_meta.ex_tage[ftb1_sl_idx].pred;
    sm_alt      = upd_ah_meta.ex_tage[ftb1_sl_idx].alt;
    use_bt_ctx  = s2_slot_meta_ok && upd_bt_meta.valid && upd_bt_meta.s[ftb1_sl_idx].used;
    sc_upd_req  = '0;
    if (upd_en && (upd_br.br_type == BR_DIRECT) && ftb1_any_v && ftb1_sl_v_raw && sc_need_upd) begin
      sc_upd_req.valid    = 1'b1;
      sc_upd_req.slot     = ftb1_sl_idx;
      sc_upd_req.real_dir = upd_br.actual_dir;
      sc_upd_req.ix       = make_sc_index(ah_blk_w(upd_start), upd_sc_fh, upd_sc_sc, upd_sc_blk_lht);
      if (use_bt_ctx) begin
        sc_upd_req.prov_hit  = 1'b1;
        sc_upd_req.tage_pred = upd_bt_meta.s[ftb1_sl_idx].prov_cnt[2];
        sc_upd_req.prov_cnt  = upd_bt_meta.s[ftb1_sl_idx].prov_cnt;
        sc_upd_req.base_cnt  = sm_base_cnt;
        sc_upd_req.alt_pred  = sm_pred;
      end else if (s2_slot_meta_ok) begin
        sc_upd_req.prov_hit  = has_ah && (sm_pcpn < 4'(EX_TN));
        sc_upd_req.tage_pred = sm_pred;
        sc_upd_req.prov_cnt  = sm_prov_cnt;
        sc_upd_req.base_cnt  = sm_base_cnt;
        sc_upd_req.alt_pred  = sm_alt;
      end else begin
        sc_upd_req.prov_hit  = 1'b0;
        sc_upd_req.tage_pred = 1'b0;
        sc_upd_req.prov_cnt  = 3'd1;
        sc_upd_req.base_cnt  = 2'd1;
        sc_upd_req.alt_pred  = 1'b0;
      end
      sc_upd_req.bway = sc_bias_ways_of(sc_upd_req.tage_pred, sc_upd_req.prov_hit,
                                        sc_upd_req.prov_cnt, sc_upd_req.base_cnt, sc_upd_req.alt_pred);
    end
  end

  // Register committed ExTAGE, ITT, and BackTAGE updates (T1 -> T2)
  typedef struct packed {
    ex_tage_ix_t               ix;
    logic [EX_TAGE_SLOT_W-1:0] slot;
    logic                      dir;
    logic [1:0]                ctr;
    logic                      meta_valid;
    ex_tage_slot_meta_t        meta;
  } tage_update_t;
  tage_update_t tage_update_q;
  logic         tage_update_v_q;

  always_ff @(posedge clk) begin
    tage_update_v_q <= rst_n && ah_tage_upd_en;
    if (ah_tage_upd_en) begin
      tage_update_q.ix         <= upd_ah_ex_ix;
      tage_update_q.slot       <= ftb1_sl_idx[EX_TAGE_SLOT_W-1:0] ^ EX_TAGE_SLOT_W'(upd_ah_v && upd_ah_meta.path_bit);
      tage_update_q.dir        <= upd_br.actual_dir;
      tage_update_q.ctr        <= ftb1_sl_ctr;
      tage_update_q.meta_valid <= s2_slot_meta_ok;
      tage_update_q.meta       <= upd_ah_meta.ex_tage[ftb1_sl_idx];
    end
  end

  typedef struct packed {
    itt_ix_t                ix;
    logic [FTB_VA_BITS-1:0] target;
    itt_meta_t              meta;
  } itt_update_t;
  itt_update_t itt_update_q;
  logic        itt_update_v_q;

  always_ff @(posedge clk) begin
    itt_update_v_q <= rst_n && ah_itt_upd_en;
    if (ah_itt_upd_en) begin
      itt_update_q.ix     <= upd_ah_itt_ix;
      itt_update_q.target <= sv39_pack(upd_br.target);
      itt_update_q.meta   <= upd_ah_meta.itt;
    end
  end

  bt_upd_t bt_upd_q;
  always_ff @(posedge clk) begin
    if (!rst_n) begin
      bt_upd_q <= '0;
    end else begin
      bt_upd_q.valid <= bt_upd_en;
      if (bt_upd_en) begin
        bt_upd_q.ix         <= upd_bt_meta.ix;
        bt_upd_q.slot       <= ftb1_sl_idx;
        bt_upd_q.real_dir   <= upd_br.actual_dir;
        bt_upd_q.final_pred <= upd_br.pred_dir;
        bt_upd_q.main_dir   <= upd_ah_meta.ex_tage[ftb1_sl_idx].pred;
        bt_upd_q.m          <= upd_bt_meta.s[ftb1_sl_idx];
      end
    end
  end

  // ---- Per-way write-wins 1RW bank arbitration for Skew-TAGE (2B/way) & ITT (2B) ----
  localparam int AH_TAGE_BK_W = (BPU_AH_TAGE_BANKS > 1) ? $clog2(BPU_AH_TAGE_BANKS) : 1;
  logic [EX_TN-1:0]                   ah_tage_wr_w0, ah_tage_wr_w1;
  logic [EX_TN-1:0]                   ah_tage_sup0, ah_tage_sup1;
  logic [NITT-1:0]                    ah_itt_wr_mask, ah_itt_sup;
  logic [EX_TN*BPU_AH_TAGE_BANKS-1:0] ah_tage_busy_any;

  always_comb begin
    logic [EX_TN*BPU_AH_TAGE_BANKS-1:0] busy_w0, busy_w1;
    logic [NITT-1:0][BPU_ITT_BANKS-1:0] ah_itt_busy;
    logic [BPU_AH_TAGE_BANKS-1:0]       req0_k, req1_k;

    busy_w0     = '0;
    busy_w1     = '0;
    ah_itt_busy = '0;
    req0_k      = '0;
    req1_k      = '0;
    for (int k = 0; k < EX_TN; k++) begin
      if (ah_tage_wr_w0[k])
        busy_w0[k * BPU_AH_TAGE_BANKS + int'(tage_update_q.ix.idx[k][AH_TAGE_BK_W-1:0])] = 1'b1;
      if (ah_tage_wr_w1[k])
        busy_w1[k * BPU_AH_TAGE_BANKS + int'(tage_update_q.ix.idx1[k][AH_TAGE_BK_W-1:0])] = 1'b1;
    end
    for (int k = 0; k < NITT; k++)
      if (ah_itt_wr_mask[k]) ah_itt_busy[k][itt_update_q.ix.idx[k][0]] = 1'b1;

    ah_tage_sup0 = '0;
    ah_tage_sup1 = '0;
    ah_itt_sup   = '0;
    if (ah_rd_en) begin
      for (int k = 0; k < EX_TN; k++) begin
        req0_k          = ah_bank_req0[k * BPU_AH_TAGE_BANKS +: BPU_AH_TAGE_BANKS];
        req1_k          = ah_bank_req1[k * BPU_AH_TAGE_BANKS +: BPU_AH_TAGE_BANKS];
        ah_tage_sup0[k] = |(busy_w0[k * BPU_AH_TAGE_BANKS +: BPU_AH_TAGE_BANKS] & req0_k);
        ah_tage_sup1[k] = |(busy_w1[k * BPU_AH_TAGE_BANKS +: BPU_AH_TAGE_BANKS] & req1_k);
        busy_w0[k * BPU_AH_TAGE_BANKS +: BPU_AH_TAGE_BANKS] |= req0_k;
        busy_w1[k * BPU_AH_TAGE_BANKS +: BPU_AH_TAGE_BANKS] |= req1_k;
      end
      for (int k = 0; k < NITT; k++) begin
        if (ah_itt_busy[k][ah_rd_itt_ix.idx[k][0]]) ah_itt_sup[k] = 1'b1;
        else                                        ah_itt_busy[k][ah_rd_itt_ix.idx[k][0]] = 1'b1;
      end
    end
    ah_tage_busy_any = busy_w0 | busy_w1;
  end

  // ---- 1. S0 Compact 2-Slot Smart-uFTB (32x8w=256 FF, EXCL3 2b-SRRIP; Stage 0 wr/clr regs -> W0/C0 -> W1/C1) ----
  localparam int UFTB_W_BITS = FTB_S0_TAG_W + $clog2(FTB_S0_SETS);
  logic                   uftb_wr_en_q, uftb_wr_has_taken_q, uftb_wr_is_ff_q, uftb_wr_is_ah_cold_q;
  logic [3:0]             uftb_wr_pref_off_q;
  logic [UFTB_W_BITS-1:0] uftb_wr_w18_q;
  btbx_pay_t              uftb_wr_pay_q;
  logic                   uftb_clr_en_q;
  logic [UFTB_W_BITS-1:0] uftb_clr_w18_q;
  logic [3:0]             uftb_clr_off_q;

  ftb_clr_pos_t uftb_clr_pos;
  assign uftb_clr_pos = ftb_clr_pos(clr_pc, clr_base);

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      uftb_wr_en_q         <= 1'b0;
      uftb_wr_has_taken_q  <= 1'b0;
      uftb_wr_is_ff_q      <= 1'b0;
      uftb_wr_is_ah_cold_q <= 1'b0;
      uftb_wr_pref_off_q   <= '0;
      uftb_wr_w18_q        <= '0;
      uftb_wr_pay_q        <= '0;
      uftb_clr_en_q        <= 1'b0;
      uftb_clr_w18_q       <= '0;
      uftb_clr_off_q       <= '0;
    end else begin
      uftb_wr_en_q <= upd_en || ff_en;
      if (upd_en || ff_en) begin
        uftb_wr_w18_q        <= upd_en ? upd_start[UFTB_W_BITS:1] : ff_base[UFTB_W_BITS:1];
        uftb_wr_pay_q        <= upd_en ? ftb1_new_ent.pay : ff_ent.pay;
        // uFTB Selective Fill (SEL=1): commit allocates only on ah_cold (!upd_ah_v); hits still refresh
        uftb_wr_has_taken_q  <= upd_en ? (upd_br.actual_dir && !upd_ah_v) : 1'b1;
        uftb_wr_is_ff_q      <= !upd_en;
        uftb_wr_is_ah_cold_q <= upd_en ? !upd_ah_v : ff_ah_cold;
        uftb_wr_pref_off_q   <= upd_en ? upd_br.offset : ff_pref_off;
      end
      uftb_clr_en_q <= clr_en && uftb_clr_pos.vok;
      if (clr_en && uftb_clr_pos.vok) begin
        uftb_clr_w18_q <= clr_base[UFTB_W_BITS:1];
        uftb_clr_off_q <= uftb_clr_pos.off;
      end
    end
  end

  bpu_uftb u_ftb0 (
    .clk, .rst_n,
    .rd_w18(s0_uftb_base[UFTB_W_BITS:1]), .rd_hit(ftb0_hit), .rd_pay(ftb0_pay), .rd_pre(ftb0_pre),
    .rd_touch_en(uftb_rd_touch_en), .rd_ah_cold(uftb_rd_ah_cold), .rd_aftb_hit(uftb_rd_aftb_hit),
    .wr_en(uftb_wr_en_q), .wr_w18(uftb_wr_w18_q),
    .wr_pay(uftb_wr_pay_q), .wr_has_taken(uftb_wr_has_taken_q),
    .wr_is_fastfill(uftb_wr_is_ff_q), .wr_is_ah_cold(uftb_wr_is_ah_cold_q), .wr_pref_off(uftb_wr_pref_off_q),
    .clr_en(uftb_clr_en_q), .clr_w18(uftb_clr_w18_q), .clr_off(uftb_clr_off_q)
  );

  // ---- 1b. 3-Block Ahead FTB (AFTB-4K 8w 1RW: 12x 512x72_wm, HOLD_RD0=1, PAW + sc_patch drain) ----
  bpu_aftb u_aftb (
    .clk, .rst_n, .rst_sw_addr, .sram_cfg,
    .rd_en(ah_rd_en), .rd_yield_en(aftb_rd_yield_en), .rd_key_base(ah_rd_key_base),
    .rd_set_o(ah_aftb_sram_raw), .aftb_yield_o(aftb_yield_o),
    .enq_i(aftb_enq_i)
  );

  // ---- 2. Main FTB1 (2048x4 = 4-Bank 512x4w 1RW -> 24 x 512x72_wm + FarHi-16 pool) ----
  logic       s1_ftb_hit, s2_ftb_hit_q;
  logic [1:0] s1_ftb_way, s2_ftb_way_q;
  ftb_ent_t   s1_ftb_ent, s2_ftb_ent_q;

  always_ff @(posedge clk) begin
    s2_ftb_hit_q <= rst_n && s1_valid && s1_ftb_hit;
    if (s1_valid) begin
      s2_ftb_way_q <= s1_ftb_way;
      s2_ftb_ent_q <= s1_ftb_ent;
    end
  end
  assign s2_ftb_hit = s2_ftb_hit_q;
  assign s2_ftb_way = s2_ftb_way_q;
  assign s2_ftb_ent = s2_ftb_ent_q;

  bpu_ftb_tab #(
    .SETS(FTB_S1_SETS), .WAYS(FTB_S1_WAYS), .NB(BPU_FTB1_BANKS), .TAG_W(FTB_S1_TAG_W), .TAG("BPU_FTB1")
  ) u_ftb1 (
    .clk, .rst_n, .rst_sw_addr, .sram_cfg,
    .rd_en(s0_ftb_read), .rd_base(s0_base), .rd_cmp_base(s1_base),
    .rd_hit(s1_ftb_hit), .rd_way(s1_ftb_way), .rd_ent(s1_ftb_ent),
    .far_hi_o(far_hi),
    .upd_en(upd_en), .upd_base(upd_start), .upd_br(upd_br), .upd_pre(upd_pre),
    .upd_meta_hit(upd_ftb1_meta.hit), .upd_meta_way(upd_ftb1_meta.way), .upd_meta_ent(upd_ftb1_meta.ent),
    .rd_bank_mask(ftb1_rd_mask),
    .upd_slot_valid(ftb1_sl_v_raw), .upd_slot_idx(ftb1_sl_idx), .upd_slot_ctr(ftb1_sl_ctr),
    .upd_any_v(ftb1_any_v), .upd_new_ent_o(ftb1_new_ent),
    .wb_v_o(ftb1_wb_v_o), .wb_bk_o(ftb1_wb_bk_o),
    .clr_en(clr_en), .clr_base(clr_base), .clr_pc(clr_pc)
  );

  // ---- 3. Skewed 2-Way 6-table 2-Ahead ExBlockTage (S1a: Folded 2-Slot + 2-Bank 1024x32b 1RW -> 24 x 1024x32_wm) ----
  bpu_ftb_ex_tage u_ah_ex_tage (
    .clk, .rst_n, .rst_sw_addr, .sram_cfg,
    .ah_bank_req0, .ah_bank_req1, .rd_en(ah_rd_en),
    .rd_sup0(ah_tage_sup0), .rd_sup1(ah_tage_sup1), .rd_ix(ah_rd_ex_ix),
    .rd_raw(ah_sram_raw.ex_tage_raw), .use_alt_o(ah_use_alt),
    .upd_en(tage_update_v_q), .upd_ix(tage_update_q.ix), .upd_sl(tage_update_q.slot),
    .upd_real_dir(tage_update_q.dir), .upd_base_ctr(tage_update_q.ctr),
    .upd_meta_valid(tage_update_q.meta_valid), .upd_meta(tage_update_q.meta),
    .tbl_wr_mask_w0_o(ah_tage_wr_w0), .tbl_wr_mask_w1_o(ah_tage_wr_w1),
    .tbl_busy_mask(ah_tage_busy_any)
  );

  // ---- 4. 4-table 512-entry 2-Ahead ITT (2-Bank 256x52b 1RW -> 8 x 256x64_wm) ----
  bpu_ftb_itt #(.N_ENT(FTB_ITT_N), .NB(BPU_ITT_BANKS), .HOLD_RD0(1'b1), .TAG("BPU_AITT")) u_aitt (
    .clk, .rst_n, .rst_sw_addr, .sram_cfg,
    .rd_en(ah_rd_en), .rd_sup(ah_itt_sup), .rd_ix(ah_rd_itt_ix), .rd_raw(ah_sram_raw.itt_raw),
    .upd_en(itt_update_v_q), .upd_ix(itt_update_q.ix),
    .upd_target(sv39_unpack(itt_update_q.target)), .upd_meta(itt_update_q.meta),
    .wr_mask_o(ah_itt_wr_mask)
  );

  // ---- 5. BackTAGE 4t (8 x sm12_hsrf_512x72_wm 1RW, PAW + WrBuf=4) ----
  bpu_back_tage u_btage (
    .clk, .rst_n, .rst_sw_addr, .sram_cfg,
    .s0_late_rd, .s0_base, .s0_bt_fh,
    .s1_valid, .s1_base, .s1_bt_fh,
    .s2_bt_pre_o(s2_bt_pre),
    .upd_i(bt_upd_q)
  );

  // ---- 6. Compact SC 8m (1x 512x72_wm + 7x 256x64_wm 1RW, PAW + RMW Q=4) ----
  bpu_sc u_sc (
    .clk, .rst_n, .rst_sw_addr, .sram_cfg,
    .s0_late_rd, .s0_base, .s0_sc_fh, .s0_sc_ck, .s0_blk_lht,
    .s1_valid, .s1_base, .s2_base,
    .s2_sc_pre_o(s2_sc_pre),
    .s2_upd_th_hi_o(s2_sc_upd_th_hi),
    .s2_pupd_th_o(s2_sc_pupd_th),
    .s2_first_h_neg_o(s2_sc_first_h_neg),
    .s2_second_h_neg_o(s2_sc_second_h_neg),
    .upd_req_i(sc_upd_req)
  );

  // ---- 7. Bounded LoopPredHw (64e 16x4 FF + direct-indexed 64e overlay, S1 tag pre-match + S2 4-slot lookup) ----
  bpu_loop_hw u_loop (
    .clk, .rst_n, .refetch,
    .s1_valid, .s1_base,
    .s2_base, .s2_sl_cond_v(s2_lp_cond_v), .s2_sl_off(s2_lp_off), .s2_sl_carried(s2_lp_carried),
    .s2_lp_o,
    .s3_upd_v(s3_loop_upd_v), .s3_upd_i(s3_loop_upd),
    .cm_valid(upd_en && (upd_br.br_type == BR_DIRECT)),
    .cm_pc(upd_pc),
    .cm_actual_dir(upd_br.actual_dir),
    .cm_pred_dir(upd_br.pred_dir)
  );

  logic unused_arr;
  assign unused_arr = ^{ftb1_sl_v, ah_rd_ex_ix.w,
                        s0_uftb_base[XLEN_BITS-1:UFTB_W_BITS+1], s0_uftb_base[0],
                        ff_base[XLEN_BITS-1:UFTB_W_BITS+1], ff_base[0], ff_ent.valid, ff_ent.tag,
                        ftb1_new_ent.valid, ftb1_new_ent.tag, upd_ftb1_meta.ent.valid, upd_ftb1_meta.ent.tag};

endmodule
`default_nettype wire
