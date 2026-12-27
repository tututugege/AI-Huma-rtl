// Ref: front-end/BPU/BpuFtb.h & BpuExTage.h  (Single-Set 2-Ahead BPU: uFTB256 + FTB1 + 2-Way ExTAGE + 4-Tbl ITT)
`default_nettype none
package bpu_types_pkg;
  import ttg_cfg_pkg::*;
  import bpu_pkg::*;
  import bpu_stage_pkg::*;

  // ---- Geometry (BTB-X btbx_8k_u256_opt; sourced from ttg_cfg_pkg) ----
  localparam int FTB_SLOTS     = 4;
  localparam int FTB_SLOT_W    = 2;
  localparam int FTB_TAG_W     = 10;
  localparam int FTB_S0_SETS   = BPU_FTB0_SETS;  // 32 sets x 8 ways = 256 Compact 2-Slot FF uFTB (88b/entry)
  localparam int FTB_S0_WAYS   = BPU_FTB0_WAYS;  // 8
  localparam int FTB_S0_TAG_W  = BPU_FTB0_TAGB;  // 13
  localparam int FTB_S0_TGT_B  = BPU_FTB0_TGTB;  // 20
  localparam int FTB_S1_SETS   = BPU_FTB1_SETS;  // 2048 sets x 4 ways = 4-Bank 512x4w (108b/way -> 24 x 512x72 macros)
  localparam int FTB_S1_WAYS   = BPU_FTB1_WAYS;  // 4
  localparam int FTB_S1_TAG_W  = BPU_FTB1_TAGB;  // 13
  localparam int FTB_FAR_N     = BPU_FAR_HI_N;   // 16 x 18b shared FarHi FF pool
  localparam int FTB_FAR_W     = $clog2(FTB_FAR_N); // 4
  localparam int EX_TAGE_N      = 4096;
  localparam int EX_TAGE_WAYS   = 2;
  localparam int EX_TAGE_SETS   = EX_TAGE_N / EX_TAGE_WAYS;  // 2048 sets x 2 ways (S1a: 2-Bank 1024x32b)
  localparam int EX_TAGE_IDX_W  = $clog2(EX_TAGE_SETS);      // 11
  localparam int EX_TAGE_SLOTS  = BPU_EX_TAGE_SLOTS;         // 2 physical folded slots (32b/row)
  localparam int EX_TAGE_SLOT_W = $clog2(EX_TAGE_SLOTS);     // 1
  localparam int EX_TAGE_TAG_W  = 11;
  localparam int EX_TAGE_URST   = 11;
  localparam int FTB_ITT_N     = 512;
  localparam int FTB_ITT_IDX_W = $clog2(FTB_ITT_N);         // 9
  localparam int FTB_REC_N     = FTQ_SIZE;                  // 64 (A2: direct ftq_idx[5:0] 1R1W 2prf_64x64_wm)
  localparam int FTB_REC_W     = FTQ_IDX_WIDTH;             // 6
  localparam int FTB_RF_REC_N  = FTQ_SIZE;                  // 64 (A2: direct ftq_idx[5:0] 1RW hsrf_64x64_wm)
  localparam int FTB_RF_REC_W  = FTQ_IDX_WIDTH;             // 6
  localparam int FTB_BLK_ID_W  = T_IDX_W;
  localparam logic [3:0] FTB_USE_ALT_INIT = 4'd7;
  localparam logic [3:0] FTB_USE_ALT_THR  = 4'd8;

  // ---- BackTAGE 4t, Compact SC 8m & LoopPredHw ovl16 geometry ----
  localparam int BT_WRB_N      = BPU_BT_WRB_N;                // 8
  localparam int BT_WRBUF_N    = BPU_BT_WRBUF_N;              // 4
  localparam int BT_URST       = 11;
  localparam int SC_TBL_N      = 10;
  localparam int SC_UPD_N      = 128;
  localparam int SC_RMW_Q_N    = BPU_SC_RMW_Q;                // 4
  localparam int LP_SETS       = BPU_LOOP_SETS;               // 16
  localparam int LP_WAYS       = BPU_LOOP_WAYS;               // 4
  localparam int LP_N          = LP_SETS * LP_WAYS;           // 64
  localparam int LP_IDX_W      = $clog2(LP_N);                // 6
  localparam int LP_TAG_W      = BPU_LOOP_TAGB;               // 14
  localparam int LP_ITER_W     = BPU_LOOP_ITERB;              // 14

  // ---- Packed BTB-X structures (exact lossless storage: block carried + 3x19b off12 + 36b tgt20/FarHi-16) ----
  typedef struct packed {
    logic        valid;
    logic [3:0]  offset;
    logic [1:0]  ctr;
    logic [11:0] off12;
  } btbx_cond_slot_t; // 19 bits

  typedef struct packed {
    logic                    valid;
    logic [3:0]              offset;
    logic                    is_rvc;
    logic [2:0]              br_type;
    logic [1:0]              ctr;
    logic                    is_far;
    logic [FTB_FAR_W-1:0]    far_idx;
    logic [FTB_S0_TGT_B-1:0] tgt20;
  } btbx_tail_slot_t; // 36 bits

  typedef struct packed {
    logic                  carried; // 1b block-level (invariant: carried => offset == 0)
    btbx_cond_slot_t [2:0] cs;      // 57b (slots 0..2: BR_DIRECT only)
    btbx_tail_slot_t       ts;      // 36b (slot 3: tail slot)
  } btbx_pay_t; // 94 bits

  // Compact 2-Slot Smart-uFTB payload (58b vs 94b 4-slot: -36b/entry; 1b bias, 2b orig_slot for Skew-TAGE)
  typedef struct packed {
    logic        valid;     // 1b
    logic [3:0]  offset;    // 4b
    logic        bias;      // 1b (= ctr[1])
    logic [1:0]  orig_slot; // 2b (0..2)
    logic [11:0] off12;     // 12b
  } uftb_cond_slot_t; // 20 bits

  typedef struct packed {
    logic                    valid;     // 1b
    logic [3:0]              offset;    // 4b
    logic                    bias;      // 1b (= ctr[1])
    logic [1:0]              orig_slot; // 2b (3=tail slot; 0..2=2nd cond slot w/ off12 in tgt20[11:0])
    logic                    is_rvc;    // 1b (valid when orig_slot == 3)
    logic [2:0]              br_type;   // 3b (valid when orig_slot == 3; BR_DIRECT otherwise)
    logic                    is_far;    // 1b (valid when orig_slot == 3)
    logic [FTB_FAR_W-1:0]    far_idx;   // 4b (valid when orig_slot == 3)
    logic [FTB_S0_TGT_B-1:0] tgt20;     // 20b (tail tgt20 when orig_slot == 3; [11:0]=off12 otherwise)
  } uftb_slot1_t; // 37 bits

  typedef struct packed {
    logic            carried; // 1b block-level (invariant: carried => offset == 0)
    uftb_cond_slot_t s0;      // 20b (always cond slot 0..2)
    uftb_slot1_t     s1;      // 37b (tail slot 3 OR 2nd cond slot 0..2)
  } uftb_pay_t; // 58 bits

  typedef struct packed {
    logic                    valid;
    logic [FTB_S1_TAG_W-1:0] tag;   // 13b
    btbx_pay_t               pay;   // 94b
  } ftb_ent_t; // 108 bits (4 ways = 432b = exact 6 x 72b -> 24 x sm12_hsrf_512x72_wm)

  // 3-Block Ahead FTB (AFTB-4K 8w): 8 x 108b = 864b set + S2->S3 FastFill enqueue request
  typedef ftb_ent_t [AFTB_WAYS-1:0] aftb_set_t;

  typedef struct packed {
    logic                  valid;
    logic [AFTB_SET_W-1:0] set;
    logic [AFTB_TAG_W-1:0] tag;
    logic                  hit;
    logic [AFTB_WAY_W-1:0] way;
    logic                  inv_v;
    logic [AFTB_WAY_W-1:0] inv_way;
    ftb_ent_t              ent;
  } aftb_enq_t;

  typedef struct packed {
    logic [FTB_FAR_N-1:0]       valid;
    logic [FTB_FAR_N-1:0][17:0] hi18;
    logic [FTB_FAR_N-1:0][2:0]  fold;
  } far_hi_state_t;

  typedef struct packed {
    logic [31:0] w;
    logic [EX_TN-1:0][EX_TAGE_IDX_W-1:0] idx;
    logic [EX_TN-1:0][EX_TAGE_IDX_W-1:0] idx1;
    logic [EX_TN-1:0][EX_TAGE_TAG_W-1:0] tag;
  } ex_tage_ix_t;

  typedef struct packed {
    logic [EX_TAGE_WAYS-1:0][EX_TN-1:0] sup_mask_w;
    logic [EX_TN-1:0][EX_TAGE_WAYS-1:0][EX_TAGE_TAG_W-1:0] tag;
    logic [EX_TN-1:0][EX_TAGE_WAYS-1:0][2:0] cnt;
    logic [EX_TN-1:0][EX_TAGE_WAYS-1:0][1:0] useful;
  } ex_tage_slot_raw_t;

  typedef ex_tage_slot_raw_t [EX_TAGE_SLOTS-1:0] ex_tage_raw_t;

  typedef struct packed {
    logic [NITT-1:0][FTB_ITT_IDX_W-1:0] idx;
    logic [NITT-1:0][FTB_TAG_W-1:0]     tag;
  } itt_ix_t;

  typedef struct packed {
    logic valid; logic [FTB_TAG_W-1:0] tag; logic [1:0] conf; logic u;
    logic [FTB_VA_BITS-1:0] target;
  } ftb_itt_ent_t; // 52 bits

  typedef ftb_itt_ent_t [NITT-1:0] ftb_itt_raw_t;
  typedef struct packed { logic hit; logic [XLEN_BITS-1:0] target; } ftb_itt_sel_t;

  typedef struct packed {
    logic [3:0] offset; logic carried, is_rvc; logic [2:0] br_type;
    logic actual_dir, pred_dir; logic [XLEN_BITS-1:0] target;
  } ftb_br_upd_t;

  typedef struct packed { logic hit; logic [1:0] way; ftb_ent_t ent; } ftb1_lookup_meta_t;

  // Compact 2-Slot uFTB W0 write-time pre-folded S0 hbits, range & order helper (14b/entry vs 36b 4-slot!)
  // Removes 14b adder, 4-level fold3 XOR, 5b offset<nslots cmp, and offset sort from S0; 100% invariant on w18 & C1!
  typedef struct packed {
    logic [2:0] f_lo0;        // fold3(sum14[11:0]) for s0 (cond)
    logic [1:0] carry0;       // sum14[13:12]       for s0 (cond)
    logic [2:0] f_lo1;        // fold3_tgt20(s1.tgt20) if tail, else fold3(sum14[11:0]) for s1 (2nd cond)
    logic [1:0] carry1;       // 2'd0 if tail, else sum14[13:12] for s1
    logic [1:0] off_in_rng;   // [0]=s0 in range, [1]=s1 in range (invariant under C1 clear)
    logic       s1_before_s0; // (s1.offset < s0.offset) (canonical packing guarantees s0.orig_slot < s1.orig_slot)
    logic       off_neq;      // (s0.offset != s1.offset)
  } ftb0_pre_t; // 14 bits

  // 4-tier EXCL3 2-bit SRRIP S0->S1 read-hit transition: 0=ah_cold VIP, 1=AFTB-miss VIP, 2=fresh FF, 3=redundant victim
  function automatic logic [1:0] uftb_excl3_rd_rrpv(
    input logic [1:0] cur_r,
    input logic       ah_cold,
    input logic       aftb_hit
  );
    if (ah_cold)              return 2'd0;
    else if (cur_r == 2'd0)   return 2'd0;
    else if (!aftb_hit)       return 2'd1;
    else                      return 2'd3;
  endfunction

  function automatic ftb0_pre_t make_ftb0_pre(
    input logic [11:0] base_lo,
    input uftb_pay_t   pay
  );
    ftb0_pre_t   res;
    logic [4:0]  nslots;
    logic        is_car0, is_car1, s1_is_tail;
    logic [13:0] sd0, s14_0, sd1, s14_1;
    res    = '0;
    // Exact 4KB-page block_bnd(base) nslots from bijective base_lo[10:0] == base[11:1]
    nslots = (&base_lo[10:4]) ? (5'd16 - {1'b0, base_lo[3:0]}) : 5'd16;

    is_car0           = (pay.s0.offset == 4'd0) && pay.carried;
    sd0               = is_car0 ? 14'h3fff : {10'd0, pay.s0.offset};
    s14_0             = {2'b00, base_lo} + {{2{pay.s0.off12[11]}}, pay.s0.off12} + sd0;
    res.f_lo0         = (s14_0[2:0] ^ s14_0[5:3]) ^ (s14_0[8:6] ^ s14_0[11:9]);
    res.carry0        = s14_0[13:12];
    res.off_in_rng[0] = is_car0 || ({1'b0, pay.s0.offset} < nslots);

    s1_is_tail        = (pay.s1.orig_slot == 2'd3);
    is_car1           = (pay.s1.offset == 4'd0) && pay.carried;
    sd1               = is_car1 ? 14'h3fff : {10'd0, pay.s1.offset};
    s14_1             = {2'b00, base_lo} + {{2{pay.s1.tgt20[11]}}, pay.s1.tgt20[11:0]} + sd1;
    res.f_lo1         = s1_is_tail ? fold3_tgt20(pay.s1.tgt20)
                                   : ((s14_1[2:0] ^ s14_1[5:3]) ^ (s14_1[8:6] ^ s14_1[11:9]));
    res.carry1        = s1_is_tail ? 2'd0 : s14_1[13:12];
    res.off_in_rng[1] = is_car1 || ({1'b0, pay.s1.offset} < nslots);

    res.s1_before_s0  = (pay.s1.offset < pay.s0.offset);
    res.off_neq       = (pay.s0.offset != pay.s1.offset);
    return res;
  endfunction

  typedef struct packed {
    logic [3:0] pcpn; logic prov_way, pred, alt;
    logic [1:0] base_cnt; logic [2:0] prov_cnt; logic [1:0] prov_u;
    logic [EX_TN-1:0][EX_TAGE_WAYS-1:0][1:0] useful;
  } ex_tage_slot_meta_t;

  typedef ex_tage_slot_meta_t [FTB_SLOTS-1:0] ex_tage_meta_t;

  typedef struct packed {
    logic hit; logic [1:0] hit_k, conf; logic [NITT-1:0] valid_mask, u_mask;
    logic [FTB_VA_BITS-1:0] target;
  } itt_meta_t;

  typedef struct packed { logic path_bit; ex_tage_meta_t ex_tage; itt_meta_t itt; } ah_pred_meta_t;
  typedef struct packed { ah_slot_tage_t st; ex_tage_slot_meta_t meta; } ah_tage_slot_sel_t;

  // ---- BackTAGE 4t, Compact SC 8m & LoopPredHw ovl16 packed structures ----
  typedef struct packed {
    logic [BT_TN-1:0][BT_IDX_W-1:0] idx;
    logic [BT_TN-1:0][BT_TAG_W-1:0] tag;
  } bt_ix_t; // 84 bits

  typedef struct packed {
    logic                              hit;
    logic [1:0]                        pcpn;
    logic                              prov_way;
    logic [2:0]                        prov_cnt;
    logic                              used;
    logic [BT_TN-1:0][BT_WAYS-1:0][1:0] useful;
  } bt_slot_meta_t; // 24 bits

  typedef struct packed {
    logic                        valid;
    bt_ix_t                      ix;
    bt_slot_meta_t [FTB_SLOTS-1:0] s;
  } bt_meta_t; // 181 bits

  typedef struct packed {
    logic                              hit;
    logic [1:0]                        pcpn;
    logic                              prov_way;
    logic [2:0]                        prov_cnt;
    logic [1:0]                        prov_u;
    logic [BT_TN-1:0][BT_WAYS-1:0][1:0] useful;
  } bt_s2_slot_pre_t; // 25 bits

  typedef struct packed {
    logic                          valid;
    bt_ix_t                        ix;
    bt_s2_slot_pre_t [FTB_SLOTS-1:0] s;
  } bt_s2_pre_t;

  typedef struct packed {
    logic                  valid;
    bt_ix_t                ix;
    logic [FTB_SLOT_W-1:0] slot;
    logic                  real_dir;
    logic                  final_pred;
    logic                  main_dir;
    bt_slot_meta_t         m;
  } bt_upd_t;

  typedef struct packed {
    logic [31:0]      w;
    logic [8:0]       brow;
    logic [5:0][8:0]  feat; // G0, G1, G2, C0, I0, L0
    logic [7:0]       bw0;
  } sc_ix_t;

  // Pure-FF S2 carry-save SC partial sums (9b CS pair per slot x 2 tage_pred + 16x 7b signed b0+b1+b2+5):
  // Eliminates serial CPA #1 in bpu_sc S2 so bpu_s2_late_eval runs 1 CSA + 1 9b CPA -> raw9 = sum10 + 5!
  typedef struct packed {
    logic                             valid;
    logic [FTB_SLOTS-1:0][8:0]        ps0_s;
    logic [FTB_SLOTS-1:0][8:0]        ps0_c;
    logic [FTB_SLOTS-1:0][8:0]        ps1_s;
    logic [FTB_SLOTS-1:0][8:0]        ps1_c;
    logic signed [15:0][6:0]          b7;
  } sc_s2_pre_t;

  typedef struct packed {
    logic                  valid;
    logic                  real_dir;
    logic                  tage_pred;
    logic                  prov_hit;
    logic                  alt_pred;
    logic [FTB_SLOT_W-1:0] slot;
    logic [2:0]            prov_cnt;
    logic [1:0]            base_cnt;
    logic [2:0][1:0]       bway;
    sc_ix_t                ix;
  } sc_upd_req_t;

  typedef struct packed {
    logic                  valid;
    logic [LP_IDX_W-1:0]   idx;
    logic [LP_ITER_W-1:0]  post_iter;
  } lp_s2_touch_t;

  typedef struct packed {
    lp_s2_touch_t [3:0]  t;
  } lp_s2_upd_t;

  typedef struct packed {
    logic                  hit;
    logic                  exit_ready;
    logic                  dir;
    logic [LP_IDX_W-1:0]   idx;
    logic [LP_ITER_W-1:0]  next_iter;
  } lp_s2_slot_out_t;

  // S2-late -> S3 pure-FF block record (S3 patch, 1RW u_rec write, S4 u_rf_rec wrbuf, pure-FF LoopPredHw)
  typedef struct packed {
    logic                    valid;
    logic                    s3_ovr;
    logic                    ftb_hit;
    logic                    s2_out_taken;
    logic                    s2_ah_self0;
    logic [FTB_BLK_ID_W-1:0] rec_id;
    logic [EPOCH_W-1:0]      epoch;
    logic [FTB_SLOTS-1:0]    sc_pred_mask;
    logic [FTB_SLOTS-1:0]    sc_low_conf_mask;
    logic [FTB_SLOTS-1:0]    s3_in_rng;
    logic [FTB_SLOTS-1:0]    s3_final_dir;
    s3_slim_blk_t            blk;
    s3_pred_t                s3_fin;
    logic [NLANE-1:0]        s3_pred_dir;
    sc_blk_hist_t            s3_blk_hist;
    ftb1_lookup_meta_t       s2_meta;
    ah_pred_meta_t           s2_ah_meta;
    bt_meta_t                bt_meta;
    lp_s2_upd_t              lp_upd;
    logic                    use_r0_aat;
    aat_pred_t               r0_aat;
  } s3_blk_t;

  // Slim S2->S3 AAT-Lite pipeline types (Wall #1 timing cut: splits Stage 1+2 in S2 from Stage 3 in S3!)
  // Compresses 3b cnt + 2b useful -> 1b ge4 + 1b weak_uz, folded to S1a EX_TAGE_SLOTS=2 (533b total!)
  typedef struct packed {
    logic [EX_TAGE_WAYS-1:0][EX_TN-1:0]                    sup_mask_w;
    logic [EX_TN-1:0][EX_TAGE_WAYS-1:0][EX_TAGE_TAG_W-1:0] tag;
    logic [EX_TN-1:0][EX_TAGE_WAYS-1:0]                    ge4;
    logic [EX_TN-1:0][EX_TAGE_WAYS-1:0]                    weak_uz;
  } aat_ex_slot_raw_t;

  typedef struct packed {
    logic                   valid;
    logic [FTB_TAG_W-1:0]   tag;
    logic [FTB_VA_BITS-1:0] target;
  } aat_itt_ent_t;

  typedef struct packed {
    logic                                 path_bit;
    aat_ex_slot_raw_t [EX_TAGE_SLOTS-1:0] ex_tage_raw;
    aat_itt_ent_t     [NITT-1:0]          itt_raw;
  } aat_s3_ah_t; // 533 bits (S1a Folded 2-Slot)

  typedef struct packed {
    logic [FTB_VA_BITS-1:0] key_base;
    aat_s3_ah_t             ah;
  } aat_s2_ah_t; // 571 bits

  typedef struct packed {
    logic                                valid;
    logic [FTB_VA_BITS-1:0]              alt_pc;
    logic [3:0]                          alt_ua_idx;
    logic [EX_TN-1:0][EX_TAGE_TAG_W-1:0] alt_ex_tag;
    logic [NITT-1:0][FTB_TAG_W-1:0]      alt_itt_tag;
    btbx_pay_t                           alt_pay;
  } aat_s3_req_t; // 243 bits

  // Single-port 2-bank 1RW u_rec[512] record: 885b <= 7 x 140b = 980b (14 x sm12_hsrf_256x140)
  typedef struct packed {
    logic                                valid;
    logic [FTB_BLK_ID_W-1:0]             id;
    logic [FTB_VA_BITS-1:0]              base;
    ex_fh_tag_t                          ex_fh_tag;
    logic                                ah_v, ah_self0;
    logic [FTB_VA_BITS-1:0]              ah_key_base, prev_base;
    logic [EX_TN-1:0][EX_TAGE_IDX_W-1:0] train_idx;
    ftb1_lookup_meta_t                   ftb1_meta;
    ah_pred_meta_t                       ah_meta;
    sc_fh_t                              sc_fh;
    sc_scalar_ck_t                       sc_sc;
    logic [SC_BLKLHT_B-1:0]              sc_blk_lht;
    logic [FTB_SLOTS-1:0]                sc_pred_mask;
    logic [FTB_SLOTS-1:0]                sc_low_conf_mask;
    bt_meta_t                            bt_meta;
  } ftb_rec_t;

  // 256-entry 1RW u_rf_rec record: 463b live + 75b aat_pred_t = 538b <= 560b (4 x sm12_hsrf_256x140, 0 extra macros!)
  // Written from 1-entry S4 pure-FF write buffer r_s4_rf_q (replaces 64x320b rf_win_q via C2a+ 28b {head, r} shadow!)
  typedef struct packed {
    logic                    valid;
    logic [FTB_BLK_ID_W-1:0] id;
    logic [EPOCH_W-1:0]      epoch;
    logic [FTB_VA_BITS-1:0]  base;
    ck_rf_t                  ck;
    aat_pred_t               aat;
  } bpu_rf_rec_t;

  typedef struct packed { ex_tage_raw_t ex_tage_raw; ftb_itt_raw_t itt_raw; } ftb_ah_raw_t;
  typedef struct packed {
    logic valid; logic aftb_valid; logic [FTB_VA_BITS-1:0] key_base;
    ex_fh0_t key_ex_fh; logic path_bit; ftb_ah_raw_t raw;
  } ftb_ah_pipe_t;
  typedef struct packed {
    logic [$clog2(FTB_S1_SETS)-1:0] set_idx;
    logic [FTB_S1_TAG_W-1:0]        tag;
    logic [11:0]                    off12_val;
    logic                           is_far_upd;
  } ftb_upd_pre_t;

  typedef struct packed {
    logic [FTB_FAR_N-1:0] eq_0;
    logic [FTB_FAR_N-1:0] eq_p1;
    logic [FTB_FAR_N-1:0] eq_m1;
  } ftb_far_eq_t;

  typedef struct packed {
    ftb_ent_t ent; logic slot_found; logic [FTB_SLOT_W-1:0] slot_idx; logic [1:0] slot_ctr;
    logic used_far_tail; logic ent_changed;
  } ftb_upsert_res_t;

  // ---- Pure helper functions ----
  function automatic logic ftb_br_ind(input logic [2:0] ty);
    return (ty == BR_IDIRECT) || (ty == BR_ICALL);
  endfunction

  function automatic logic ftb_br_call(input logic [2:0] ty);
    return (ty == BR_CALL) || (ty == BR_ICALL);
  endfunction

  function automatic logic ftb_ent_payload_eq(input ftb_ent_t a, input ftb_ent_t b);
    return (a == b);
  endfunction

  // Wave 8 C2c: pure-FF S3 strict per-slot saturation mask (EXP-109), relocated from 49-level S2 chain
  // (100% bit-exact to original S2 s3_cskip_c; consumes only registered r_s3_q fields).
  /* verilator lint_off UNUSEDSIGNAL */
  function automatic logic [NLANE-1:0] bpu_s3_can_skip_mask(input s3_blk_t s3);
  /* verilator lint_on UNUSEDSIGNAL */
    logic [NLANE-1:0]     mask;
    logic [FTB_SLOTS-1:0] skip_v;
    logic [3:0]           sl_off [FTB_SLOTS];
    logic                 eff_ah_v, itt_sat;

    mask     = '0;
    skip_v   = '0;
    eff_ah_v = s3.blk.ah_v || s3.s2_ah_self0;
    itt_sat  = !eff_ah_v || (s3.s2_ah_meta.itt.hit && (s3.s2_ah_meta.itt.conf == 2'd3) &&
                             s3.s2_ah_meta.itt.u_mask[s3.s2_ah_meta.itt.hit_k]);

    for (int k = 0; k < FTB_SLOTS; k++) begin
      logic [1:0] sl_ctr;
      logic [2:0] sl_ty;
      logic       is_cond, pdir, ftb_sat, ex_sat, bt_sat, sc_sat, skip_k;
      /* verilator lint_off UNUSEDSIGNAL */
      ex_tage_slot_meta_t am_s;
      /* verilator lint_on UNUSEDSIGNAL */

      sl_off[k] = (k < 3) ? s3.s2_meta.ent.pay.cs[k].offset : s3.s2_meta.ent.pay.ts.offset;
      sl_ctr    = (k < 3) ? s3.s2_meta.ent.pay.cs[k].ctr    : s3.s2_meta.ent.pay.ts.ctr;
      sl_ty     = (k < 3) ? BR_DIRECT                       : s3.s2_meta.ent.pay.ts.br_type;
      is_cond   = s3.s3_in_rng[k] && (sl_ty == BR_DIRECT);
      pdir      = s3.s3_final_dir[k];
      am_s      = s3.s2_ah_meta.ex_tage[k];

      ftb_sat = pdir ? (sl_ctr == 2'd3) : (sl_ctr == 2'd0);
      ex_sat  = !eff_ah_v || (
                  (am_s.pred == pdir) &&
                  ((am_s.pcpn >= 4'(EX_TN)) ||
                   ((pdir ? (am_s.prov_cnt == 3'd7) : (am_s.prov_cnt == 3'd0)) &&
                    ((pdir == am_s.alt) || (am_s.prov_u == 2'd3))))
                );
      bt_sat  = !s3.bt_meta.s[k].hit ||
                (pdir ? (s3.bt_meta.s[k].prov_cnt == 3'd7) : (s3.bt_meta.s[k].prov_cnt == 3'd0));
      sc_sat  = !s3.sc_low_conf_mask[k] && (s3.sc_pred_mask[k] == pdir);

      if (!s3.bt_meta.valid || !s3.s3_in_rng[k]) skip_k = 1'b0;
      else if (is_cond)
        skip_k = ftb_sat && ex_sat && bt_sat && sc_sat && !s3.lp_upd.t[k].valid;
      else if (ftb_br_ind(sl_ty))                skip_k = (sl_ctr == 2'd3) && itt_sat;
      else                                       skip_k = (sl_ctr == 2'd3);

      skip_v[k] = skip_k;
    end

    for (int lane = 0; lane < NLANE; lane++) begin
      logic [FTB_SLOTS-1:0] hit_l;
      for (int k = 0; k < FTB_SLOTS; k++) hit_l[k] = skip_v[k] && (sl_off[k] == 4'(lane));
      mask[lane] = |hit_l;
    end
    return mask;
  endfunction

  // ---- 2-Ahead ExTAGE / ITT index & tag hash: one core, per-table shift (ExTAGE 11, ITT 10) ----
  // idx = wk ^ (wk >> sh) ^ key_fh;  tag = wc ^ (wc >> sh) ^ wk ^ fh1 ^ (fh2 << 1) ^ salt
  // wk = key block, wc = current block; salt = MORSL prev_base term, or the self0 constant.
  function automatic logic [31:0] ah_blk_w(input logic [XLEN_BITS-1:0] base);
    return 32'(base >> SLOT_SHIFT);
  endfunction

  function automatic logic [31:0] ah_idx_hash(input logic [31:0] wk, input int unsigned sh, input logic [31:0] fh);
    return wk ^ (wk >> sh) ^ fh;
  endfunction

  function automatic logic [31:0] ah_tag_hash(input logic [31:0] wk, input logic [31:0] wc, input int unsigned sh,
                                              input logic [31:0] fh1, input logic [31:0] fh2, input logic [31:0] salt);
    return wc ^ (wc >> sh) ^ wk ^ fh1 ^ (fh2 << 1) ^ salt;
  endfunction

  function automatic logic [31:0] ah_tag_salt(input logic [XLEN_BITS-1:0] prev_base, input logic is_self0,
                                              input logic [31:0] self_c);
    logic [31:0] sec;
    sec = (!is_self0 && (prev_base != '0)) ? (32'(prev_base >> 1) ^ 32'(prev_base >> 7)) : 32'd0;
    return sec ^ (is_self0 ? self_c : 32'd0);
  endfunction

  // ---- Skew-TAGE way-1 pure bijection (0 extra u_rec bits!) ----
  function automatic logic [10:0] rotl11(input logic [10:0] x, input int unsigned r);
    return (x << r) | (x >> (11 - r));
  endfunction

  function automatic logic [10:0] ex_tage_skew_const(input int unsigned t);
    case (t)
      0:       return 11'h35a;
      1:       return 11'h491;
      2:       return 11'h5c8;
      3:       return 11'h6ff;
      4:       return 11'h036;
      default: return 11'h16d;
    endcase
  endfunction

  function automatic logic [EX_TAGE_IDX_W-1:0] ex_tage_skew_idx1(
    input logic [31:0] wk,
    input logic [EX_TAGE_IDX_W-1:0] idx0,
    input int unsigned t
  );
    logic [10:0] wk_skew, fh0_11;
    wk_skew = rotl11(wk[10:0], 4) ^ rotl11(wk[21:11], 7) ^ {1'b0, wk[31:22]};
    fh0_11  = idx0 ^ wk[10:0] ^ wk[21:11];
    return wk_skew ^ rotl11(fh0_11, 5) ^ ex_tage_skew_const(t);
  endfunction

  // Index only (array read launch: needs neither the current block nor the tag)
  function automatic logic [EX_TN-1:0][EX_TAGE_IDX_W-1:0] ah_ex_tage_idx(input logic [XLEN_BITS-1:0] key_base,
                                                                        input ex_fh0_t key_ex_fh);
    logic [EX_TN-1:0][EX_TAGE_IDX_W-1:0] r;
    for (int t = 0; t < EX_TN; t++) r[t] = EX_TAGE_IDX_W'(ah_idx_hash(ah_blk_w(key_base), 11, 32'(key_ex_fh[t])));
    return r;
  endfunction

  function automatic logic [EX_TN-1:0][EX_TAGE_IDX_W-1:0] ah_ex_tage_idx1(
    input logic [XLEN_BITS-1:0] key_base,
    input logic [EX_TN-1:0][EX_TAGE_IDX_W-1:0] idx0
  );
    logic [EX_TN-1:0][EX_TAGE_IDX_W-1:0] r;
    logic [31:0] wk;
    wk = ah_blk_w(key_base);
    for (int t = 0; t < EX_TN; t++) r[t] = ex_tage_skew_idx1(wk, idx0[t], t);
    return r;
  endfunction

  // ---- BackTAGE 4t & Compact SC 8m pure index helpers ----
  function automatic bt_ix_t make_btage_index(input logic [XLEN_BITS-1:0] base, input bt_fh_t fh);
    bt_ix_t      ix;
    logic [31:0] wc;
    wc = ah_blk_w(base);
    for (int t = 0; t < BT_TN; t++) begin
      ix.idx[t] = BT_IDX_W'(wc ^ (wc >> 9) ^ (wc >> 18) ^ {23'd0, fh.f0[t]});
      ix.tag[t] = BT_TAG_W'(wc ^ (wc >> 11) ^ {20'd0, fh.f1[t]} ^ {20'd0, fh.f2[t], 1'b0});
    end
    return ix;
  endfunction

  function automatic sc_ix_t make_sc_index(
    input logic [31:0]            w,
    input sc_fh_t                 sc_fh,
    input sc_scalar_ck_t          sc_sc,
    input logic [SC_BLKLHT_B-1:0] blk_lht
  );
    sc_ix_t ix;
    ix.w       = w;
    ix.brow    = 9'(w ^ (w >> 2));
    ix.feat[0] = 9'(w ^ (w >> 9) ^ {28'd0, sc_fh.f0});
    ix.feat[1] = 9'(w ^ (w >> 9) ^ {23'd0, sc_fh.f1});
    ix.feat[2] = 9'(w ^ (w >> 9) ^ {23'd0, sc_fh.f2});
    ix.feat[3] = 9'(w ^ {20'd0, sc_sc.cghr} ^ {28'd0, sc_sc.cghr[11:8]});
    ix.feat[4] = 9'(w ^ {24'd0, sc_sc.imli} ^ {20'd0, sc_sc.imli, 4'd0});
    ix.feat[5] = 9'(w ^ {22'd0, blk_lht} ^ {30'd0, blk_lht[9:8]});
    ix.bw0     = 8'(w ^ {22'd0, sc_sc.bw_hist} ^ {30'd0, sc_sc.bw_hist[9:8]});
    return ix;
  endfunction

  function automatic logic [2:0][1:0] sc_bias_ways_of(
    input logic       tp,
    input logic       ph,
    input logic [2:0] pc,
    input logic [1:0] bc,
    input logic       ap
  );
    logic [2:0][1:0] bw;
    logic            lo, hi, ad;
    if (ph) begin
      lo = (pc == 3'd3) || (pc == 3'd4);
      hi = (pc == 3'd0) || (pc == 3'd7);
    end else begin
      lo = (bc == 2'd1) || (bc == 2'd2);
      hi = 1'b0;
    end
    ad    = (ap != tp);
    bw[0] = {lo && ad, tp};
    bw[1] = {hi, tp};
    bw[2] = {ad, tp};
    return bw;
  endfunction

  // Extract ordered conditional branch outcomes up to first taken branch (matching BpuFtb::eval_ent)
  function automatic sc_blk_hist_t sc_make_blk_hist(
    input logic [FTB_SLOTS-1:0] is_cond_in_rng,
    input logic [FTB_SLOTS-1:0] slot_tk,
    input logic [FTB_SLOTS-1:0] win_oh,
    input logic [3:0]           sl_off [FTB_SLOTS],
    input logic [FTB_SLOTS-1:0] is_bwd
  );
    sc_blk_hist_t res;
    logic         has_win;
    logic [3:0]   best_off;
    logic [FTB_SLOTS-1:0] elig;
    res      = '0;
    has_win  = |win_oh;
    best_off = 4'd15;
    for (int k = 0; k < FTB_SLOTS; k++) if (win_oh[k]) best_off = sl_off[k];
    for (int k = 0; k < FTB_SLOTS; k++)
      elig[k] = is_cond_in_rng[k] && (!has_win || (sl_off[k] <= best_off));
    // Parallel rank of each eligible slot among eligible slots (ascending offset, lower k tie-break)
    for (int k = 0; k < FTB_SLOTS; k++) begin
      if (elig[k]) begin
        logic [1:0] rk;
        rk = 2'd0;
        for (int j = 0; j < FTB_SLOTS; j++) begin
          if (elig[j] && ((sl_off[j] < sl_off[k]) || ((sl_off[j] == sl_off[k]) && (j < k))))
            rk = rk + 2'd1;
        end
        res.dirs[rk] = slot_tk[k];
        res.bwd[rk]  = is_bwd[k];
      end
    end
    res.n = {2'b00, elig[0]} + {2'b00, elig[1]} + {2'b00, elig[2]} + {2'b00, elig[3]};
    return res;
  endfunction

  function automatic logic [NITT-1:0][FTB_ITT_IDX_W-1:0] ah_itt_idx(input logic [XLEN_BITS-1:0] key_base,
                                                                   input ex_fh0_t key_ex_fh);
    logic [NITT-1:0][FTB_ITT_IDX_W-1:0] r;
    for (int k = 0; k < NITT; k++)
      r[k] = FTB_ITT_IDX_W'(ah_idx_hash(ah_blk_w(key_base), 10, 32'(key_ex_fh[ITT_EX_MAP[k]])));
    return r;
  endfunction

  /* verilator lint_off UNUSEDSIGNAL */
  function automatic logic btbx_slot_valid(input btbx_pay_t pay, input logic [FTB_SLOT_W-1:0] k);
    return (k == 2'd3) ? pay.ts.valid : pay.cs[k].valid;
  endfunction

  function automatic logic [3:0] btbx_slot_off(input btbx_pay_t pay, input logic [FTB_SLOT_W-1:0] k);
    return (k == 2'd3) ? pay.ts.offset : pay.cs[k].offset;
  endfunction

  function automatic logic [1:0] btbx_slot_ctr(input btbx_pay_t pay, input logic [FTB_SLOT_W-1:0] k);
    return (k == 2'd3) ? pay.ts.ctr : pay.cs[k].ctr;
  endfunction

  function automatic logic btbx_slot_is_cond(input btbx_pay_t pay, input logic [FTB_SLOT_W-1:0] k);
    return (k == 2'd3) ? (pay.ts.br_type == BR_DIRECT) : 1'b1;
  endfunction

  function automatic ex_tage_ix_t make_ah_ex_tage_index(input logic [XLEN_BITS-1:0] key_base,
                                                        input logic [XLEN_BITS-1:0] cur_base,
                                                        input ex_fh0_t key_ex_fh, input ex_fh_t tag_ex_fh,
                                                        input logic [XLEN_BITS-1:0] prev_base, input logic is_self0);
    ex_tage_ix_t ix;
    logic [31:0] wk, wc, salt;
    wk     = ah_blk_w(key_base);
    wc     = ah_blk_w(cur_base);
    salt   = ah_tag_salt(prev_base, is_self0, 32'h555);
    ix.w    = (wc != 32'd0) ? wc : wk;
    ix.idx  = ah_ex_tage_idx(key_base, key_ex_fh);
    ix.idx1 = ah_ex_tage_idx1(key_base, ix.idx);
    for (int t = 0; t < EX_TN; t++)
      ix.tag[t] = EX_TAGE_TAG_W'(ah_tag_hash(wk, wc, 11, 32'(tag_ex_fh[1][t]), 32'(tag_ex_fh[2][t]), salt));
    return ix;
  endfunction

  function automatic itt_ix_t make_ah_itt_index(input logic [XLEN_BITS-1:0] key_base,
                                                input logic [XLEN_BITS-1:0] cur_base,
                                                input ex_fh0_t key_ex_fh, input ex_fh_t tag_ex_fh,
                                                input logic [XLEN_BITS-1:0] prev_base, input logic is_self0);
    itt_ix_t     ix;
    logic [31:0] wk, wc, salt;
    wk     = ah_blk_w(key_base);
    wc     = ah_blk_w(cur_base);
    salt   = ah_tag_salt(prev_base, is_self0, 32'h2aa);
    ix.idx = ah_itt_idx(key_base, key_ex_fh);
    for (int k = 0; k < NITT; k++)
      ix.tag[k] = FTB_TAG_W'(ah_tag_hash(wk, wc, 10, 32'(tag_ex_fh[1][ITT_EX_MAP[k]]),
                                         32'(tag_ex_fh[2][ITT_EX_MAP[k]]), salt));
    return ix;
  endfunction

  function automatic ah_tage_slot_sel_t ah_ex_tage_select_slot(input ex_tage_ix_t ix,
                                                               input ex_tage_slot_raw_t r,
                                                               input logic [63:0] use_alt_vec,
                                                               input logic tag_msb_inv);
    ah_tage_slot_sel_t res;
    logic [EX_TN-1:0]  h0, h1, hit, p_oh, a_oh, t_way, t_ge4, t_ualt;
    logic [2:0]        t_cnt [EX_TN];
    logic [1:0]        t_u   [EX_TN];
    logic [3:0]        pcpn;
    logic [2:0]        prov_cnt_h;
    logic [1:0]        prov_u_h;
    logic              any_p, any_a, ua_le;

    res   = '0;
    ua_le = (use_alt_vec[{ix.w[5:2], 2'b00} +: 4] <= FTB_USE_ALT_THR);
    for (int t = 0; t < EX_TN; t++) begin
      logic [EX_TAGE_TAG_W-1:0] exp_tag;
      exp_tag   = {ix.tag[t][EX_TAGE_TAG_W-1] ^ tag_msb_inv, ix.tag[t][EX_TAGE_TAG_W-2:0]};
      h0[t]     = !r.sup_mask_w[0][t] && (r.tag[t][0] == exp_tag);
      h1[t]     = !r.sup_mask_w[1][t] && (r.tag[t][1] == exp_tag);
      hit[t]    = h0[t] || h1[t];
      t_way[t]  = h0[t] ? 1'b0 : 1'b1;
      t_cnt[t]  = h0[t] ? r.cnt[t][0] : r.cnt[t][1];
      t_u[t]    = h0[t] ? r.useful[t][0] : r.useful[t][1];
      t_ge4[t]  = t_cnt[t][2];
      t_ualt[t] = ((t_cnt[t] == 3'd3) || (t_cnt[t] == 3'd4)) && (t_u[t] == 2'd0) && ua_le;
    end
    p_oh = '0; a_oh = '0;
    for (int t = 0; t < EX_TN; t++) begin
      logic any_hi, one_hi;
      any_hi = 1'b0; one_hi = 1'b0;
      for (int j = t + 1; j < EX_TN; j++) begin
        one_hi = (one_hi & ~hit[j]) | (~any_hi & hit[j]);
        any_hi = any_hi | hit[j];
      end
      p_oh[t] = hit[t] & ~any_hi;
      a_oh[t] = hit[t] & one_hi;
    end
    any_p = |hit; any_a = |a_oh; pcpn = 4'(EX_TN); prov_cnt_h = 3'd0; prov_u_h = 2'd0;
    for (int t = 0; t < EX_TN; t++) begin
      if (p_oh[t]) begin pcpn = 4'(t); prov_cnt_h = t_cnt[t]; prov_u_h = t_u[t]; end
    end
    res.st.pcpn = pcpn; res.st.prov_dir = any_p && (|(p_oh & t_ge4));
    res.st.alt_is_tagged = any_a; res.st.alt_dir = any_a && (|(a_oh & t_ge4));
    res.st.use_alt = any_p && (|(p_oh & t_ualt));
    res.meta.pcpn = pcpn; res.meta.prov_way = any_p ? (|(p_oh & t_way)) : 1'b0;
    res.meta.prov_cnt = prov_cnt_h; res.meta.prov_u = prov_u_h; res.meta.useful = r.useful;
    return res;
  endfunction

  function automatic logic [2:0] resolve_ah_dir(input ah_slot_tage_t ts, input logic [1:0] ftb_ctr);
    logic bp, alt_o, ualt_o, pred_o;
    bp = ftb_ctr[1];
    alt_o = ts.alt_is_tagged ? ts.alt_dir : bp;
    if (ts.pcpn >= 4'(EX_TN)) begin ualt_o = 1'b0; pred_o = bp; end
    else begin ualt_o = ts.use_alt; pred_o = ts.use_alt ? alt_o : ts.prov_dir; end
    return {ualt_o, alt_o, pred_o};
  endfunction

  function automatic ftb_itt_sel_t ftb_itt_select(input itt_ix_t ix, input ftb_itt_raw_t r);
    ftb_itt_sel_t res;
    res = '0;
    for (int k = 0; k < NITT; k++) begin
      if (r[k].valid && r[k].tag == ix.tag[k]) begin
        res.hit = 1'b1; res.target = sv39_unpack(r[k].target);
      end
    end
    return res;
  endfunction

  function automatic itt_meta_t ftb_itt_meta(input itt_ix_t ix, input ftb_itt_raw_t r);
    itt_meta_t m;
    m = '0;
    for (int k = 0; k < NITT; k++) begin
      m.valid_mask[k] = r[k].valid; m.u_mask[k] = r[k].u;
      if (r[k].valid && r[k].tag == ix.tag[k]) begin
        m.hit = 1'b1; m.hit_k = 2'(k); m.conf = r[k].conf; m.target = r[k].target;
      end
    end
    return m;
  endfunction

  // Slim S1->S2->S3 AAT-Lite packing & Stage-3 tag-precomputed selectors (zero redundant tag XORs in S3!)
  function automatic aat_s2_ah_t pack_aat_s2_ah(input ftb_ah_pipe_t p);
    aat_s2_ah_t r;
    r.key_base    = p.key_base;
    r.ah.path_bit = p.path_bit;
    for (int s = 0; s < EX_TAGE_SLOTS; s++) begin
      r.ah.ex_tage_raw[s].sup_mask_w = p.raw.ex_tage_raw[s].sup_mask_w;
      r.ah.ex_tage_raw[s].tag        = p.raw.ex_tage_raw[s].tag;
      for (int t = 0; t < EX_TN; t++) begin
        for (int w = 0; w < EX_TAGE_WAYS; w++) begin
          logic [2:0] c;
          c = p.raw.ex_tage_raw[s].cnt[t][w];
          r.ah.ex_tage_raw[s].ge4[t][w]     = c[2];
          r.ah.ex_tage_raw[s].weak_uz[t][w] = ((c == 3'd3) || (c == 3'd4)) &&
                                              (p.raw.ex_tage_raw[s].useful[t][w] == 2'd0);
        end
      end
    end
    for (int k = 0; k < NITT; k++) begin
      r.ah.itt_raw[k].valid  = p.raw.itt_raw[k].valid;
      r.ah.itt_raw[k].tag    = p.raw.itt_raw[k].tag;
      r.ah.itt_raw[k].target = p.raw.itt_raw[k].target;
    end
    return r;
  endfunction

  // Direct 1-bit ExTAGE direction for AAT-Lite Stage 3 (flat 2-level p_oh/a_oh for EX_TN=6; no 4b pcpn encode!)
  // Supports S1a Folded 2-Slot via compile-time constant tag_msb_inv (0 for logical slots 0..1, 1 for 2..3).
  function automatic logic aat_ex_tage_dir(
    input logic [EX_TN-1:0][EX_TAGE_TAG_W-1:0] alt_tag,
    input logic                                ua_le,
    input aat_ex_slot_raw_t                    r,
    input logic                                bp,
    input logic                                tag_msb_inv
  );
    logic [EX_TN-1:0] h0, h1, hit, p_oh, a_oh, t_ge4, t_wuz;
    logic             h54_any, h54_one, h32_any, h32_one;
    logic             any_p, any_a, prov_dir, alt_dir, use_alt;

    for (int t = 0; t < EX_TN; t++) begin
      logic [EX_TAGE_TAG_W-1:0] exp_tag;
      exp_tag  = {alt_tag[t][EX_TAGE_TAG_W-1] ^ tag_msb_inv, alt_tag[t][EX_TAGE_TAG_W-2:0]};
      h0[t]    = !r.sup_mask_w[0][t] && (r.tag[t][0] == exp_tag);
      h1[t]    = !r.sup_mask_w[1][t] && (r.tag[t][1] == exp_tag);
      hit[t]   = h0[t] || h1[t];
      t_ge4[t] = h0[t] ? r.ge4[t][0]     : r.ge4[t][1];
      t_wuz[t] = h0[t] ? r.weak_uz[t][0] : r.weak_uz[t][1];
    end

    h54_any = hit[5] | hit[4];
    h54_one = hit[5] ^ hit[4];
    h32_any = hit[3] | hit[2];
    h32_one = hit[3] ^ hit[2];

    p_oh[5] = hit[5];
    p_oh[4] = hit[4] & ~hit[5];
    p_oh[3] = hit[3] & ~h54_any;
    p_oh[2] = hit[2] & ~h54_any & ~hit[3];
    p_oh[1] = hit[1] & ~h54_any & ~h32_any;
    p_oh[0] = hit[0] & ~h54_any & ~h32_any & ~hit[1];

    a_oh[5] = 1'b0;
    a_oh[4] = hit[4] & hit[5];
    a_oh[3] = hit[3] & h54_one;
    a_oh[2] = hit[2] & ((h54_one & ~hit[3]) | (~h54_any & hit[3]));
    a_oh[1] = hit[1] & ((h54_one & ~h32_any) | (~h54_any & h32_one));
    a_oh[0] = hit[0] & ((h54_one & ~h32_any & ~hit[1]) |
                        (~h54_any & h32_one & ~hit[1]) |
                        (~h54_any & ~h32_any & hit[1]));

    any_p    = h54_any | h32_any | hit[1] | hit[0];
    any_a    = |a_oh;
    prov_dir = |(p_oh & t_ge4);
    alt_dir  = any_a ? (|(a_oh & t_ge4)) : bp;
    use_alt  = ua_le && (|(p_oh & t_wuz));
    return any_p ? (use_alt ? alt_dir : prov_dir) : bp;
  endfunction

  function automatic ftb_itt_sel_t aat_itt_select(
    input logic [NITT-1:0][FTB_TAG_W-1:0] alt_tag,
    input aat_itt_ent_t [NITT-1:0]        r
  );
    ftb_itt_sel_t res;
    res = '0;
    for (int k = 0; k < NITT; k++) begin
      if (r[k].valid && (r[k].tag == alt_tag[k])) begin
        res.hit    = 1'b1;
        res.target = sv39_unpack(r[k].target);
      end
    end
    return res;
  endfunction

  // T0 precomputation helper (shared by bpu_ftb_brq T0 and unit testbenches):
  //   - off12_val depends only on (bpc_va, tgt_va) -> zero SRAM latency in bpu_ftb_brq T0
  //   - set_idx, tag, is_far_upd depend on base_va -> 1 XOR / 18-bit compare in parallel with T0 in_blk
  function automatic ftb_upd_pre_t ftb_make_upd_pre(input logic [FTB_VA_BITS-1:0] base_va,
                                                    input logic [FTB_VA_BITS-1:0] bpc_va,
                                                    input logic [FTB_VA_BITS-1:0] tgt_va,
                                                    input logic [2:0]             br_type,
                                                    input logic                   actual_dir);
    ftb_upd_pre_t         p;
    logic [FTB_VA_BITS:0] diff39;
    logic                 off12_ok, tgt20_ok;
    logic [XLEN_BITS-1:0] base_full;
    base_full    = sv39_unpack(base_va);
    diff39       = {tgt_va[FTB_VA_BITS-1], tgt_va} - {bpc_va[FTB_VA_BITS-1], bpc_va};
    off12_ok     = (diff39[FTB_VA_BITS:11] == {(FTB_VA_BITS - 10){diff39[11]}});
    tgt20_ok     = (base_va[FTB_VA_BITS-1:20] == tgt_va[FTB_VA_BITS-1:20]);
    p.set_idx    = ($clog2(FTB_S1_SETS))'(ftb_set_hash(base_full, $clog2(FTB_S1_SETS)));
    p.tag        = FTB_S1_TAG_W'(ftb_tag_hash(base_full, $clog2(FTB_S1_SETS), FTB_S1_TAG_W));
    p.off12_val  = off12_ok ? diff39[11:0] : 12'd0;
    p.is_far_upd = actual_dir && (br_type != BR_RET) && !tgt20_ok;
    return p;
  endfunction

  // Parallel T1 FF pre-comparison of all 16 FarHi entries against base_hi18 / base_hi18 +/- 1
  function automatic ftb_far_eq_t ftb_make_far_eq(input logic [FTB_VA_BITS-1:0] base_va,
                                                  input far_hi_state_t          far_st);
    ftb_far_eq_t fe;
    logic [17:0] bhi, bhi_p1, bhi_m1;
    bhi    = base_va[FTB_VA_BITS-1:20];
    bhi_p1 = bhi + 18'd1;
    bhi_m1 = bhi - 18'd1;
    for (int i = 0; i < FTB_FAR_N; i++) begin
      fe.eq_0[i]  = (far_st.hi18[i] == bhi);
      fe.eq_p1[i] = (far_st.hi18[i] == bhi_p1);
      fe.eq_m1[i] = (far_st.hi18[i] == bhi_m1);
    end
    return fe;
  endfunction

  // BTB-X heterogeneous slot upsert (exact match to BpuFtb::upsert_branch)
  //   - slots 0..2: BR_DIRECT only (12b signed halfword relative offset from bpc)
  //   - slot 3: tail slot (BR_DIRECT or unconditional jump; 20b + FarHi-16)
  //   - Uses T0-precomputed pre (off12_val, is_far_upd), parallel far_eq, 4b/12b rescue,
  //     2-level min_c tree, and exact parallel ent_changed (zero 108-bit tail compare).
  function automatic ftb_upsert_res_t ftb_upsert_branch(input logic [XLEN_BITS-1:0] base,
                                                        input ftb_ent_t             ent,
                                                        input ftb_br_upd_t          b,
                                                        input ftb_upd_pre_t         pre,
                                                        input logic [FTB_FAR_N-1:0] far_valid,
                                                        input ftb_far_eq_t          far_eq,
                                                        input logic [FTB_FAR_W-1:0] far_sel_idx);
    ftb_upsert_res_t        res;
    logic [FTB_VA_BITS-1:0] base_va, tgt_va;
    logic                   is_far_upd;
    logic [11:0]            off12_val;
    logic [19:0]            tgt20_val;
    logic                   hit_found, free_found, has_off0, old_has_off0, car_chg;
    logic [FTB_SLOT_W-1:0]  hit_k, free_k, pos;
    logic [FTB_FAR_W-1:0]   upd_far_idx;
    // Base-only precomputations (run from FF at t=0 in parallel with u_wrb CAM)
    logic [11:0]            base_lo12_m1;
    logic [7:0]             base_mid_p1, base_mid8, base_mid8_p1, base_mid8_m1;
    logic                   base_lo12_z, base_lo12_hi, base_mid8_ff, base_mid8_z;
    logic                   not_min_neg, not_max_pos;

    res     = '0;
    res.ent = ent;

    base_va      = sv39_pack(base);
    tgt_va       = sv39_pack(b.target);
    off12_val    = pre.off12_val;
    tgt20_val    = tgt_va[19:0];
    is_far_upd   = pre.is_far_upd;
    upd_far_idx  = is_far_upd ? far_sel_idx : '0;

    base_lo12_m1 = base_va[11:0] - 12'd1;
    base_mid_p1  = base_va[11:4] + 8'd1;
    base_lo12_z  = (base_va[11:0] == 12'd0);
    base_lo12_hi = (base_va[11:4] == 8'hff);
    base_mid8    = base_va[19:12];
    base_mid8_p1 = base_mid8 + 8'd1;
    base_mid8_m1 = base_mid8 - 8'd1;
    base_mid8_ff = (base_mid8 == 8'hff);
    base_mid8_z  = (base_mid8 == 8'h00);
    not_min_neg  = (base_va[FTB_VA_BITS-1:12] != 26'h200_0000);
    not_max_pos  = (base_va[FTB_VA_BITS-1:12] != 26'h1ff_ffff);

    old_has_off0 = (ent.pay.ts.valid && (ent.pay.ts.offset == 4'd0)) ||
                   (ent.pay.cs[0].valid && (ent.pay.cs[0].offset == 4'd0)) ||
                   (ent.pay.cs[1].valid && (ent.pay.cs[1].offset == 4'd0)) ||
                   (ent.pay.cs[2].valid && (ent.pay.cs[2].offset == 4'd0));
    car_chg      = (b.offset == 4'd0) ? (ent.pay.carried != b.carried)
                                      : (ent.pay.carried && !old_has_off0);

    if (b.br_type == BR_DIRECT) begin
      logic [3:0] hit_m, free_m;
      hit_m[0]  = ent.pay.cs[0].valid && (ent.pay.cs[0].offset == b.offset);
      hit_m[1]  = ent.pay.cs[1].valid && (ent.pay.cs[1].offset == b.offset);
      hit_m[2]  = ent.pay.cs[2].valid && (ent.pay.cs[2].offset == b.offset);
      hit_m[3]  = ent.pay.ts.valid    && (ent.pay.ts.offset    == b.offset);
      free_m[0] = !ent.pay.cs[0].valid;
      free_m[1] = !ent.pay.cs[1].valid;
      free_m[2] = !ent.pay.cs[2].valid;
      free_m[3] = !ent.pay.ts.valid;

      hit_found  = |hit_m;
      hit_k      = hit_m[0] ? 2'd0 : (hit_m[1] ? 2'd1 : (hit_m[2] ? 2'd2 : 2'd3));
      free_found = |free_m;
      free_k     = free_m[0] ? 2'd0 : (free_m[1] ? 2'd1 : (free_m[2] ? 2'd2 : 2'd3));

      if (hit_found) begin
        if (hit_k < 2'd3) begin
          btbx_cond_slot_t nc;
          logic            ctr_chg, off_chg;
          nc      = ent.pay.cs[hit_k];
          ctr_chg = b.actual_dir ? (nc.ctr != 2'd3) : (nc.ctr != 2'd0);
          off_chg = b.actual_dir && (nc.off12 != off12_val);
          if (b.actual_dir) nc.off12 = off12_val;
          nc.ctr = b.actual_dir ? ((nc.ctr < 2'd3) ? (nc.ctr + 2'd1) : 2'd3)
                                : ((nc.ctr > 2'd0) ? (nc.ctr - 2'd1) : 2'd0);
          res.ent.pay.cs[hit_k] = nc;
          res.slot_ctr          = nc.ctr;
          res.ent_changed       = ctr_chg || off_chg || car_chg;
        end else begin
          btbx_tail_slot_t nt;
          logic            ctr_chg, tgt_chg;
          nt      = ent.pay.ts;
          ctr_chg = b.actual_dir ? (nt.ctr != 2'd3) : (nt.ctr != 2'd0);
          tgt_chg = b.actual_dir && ((nt.is_far != is_far_upd) || (nt.far_idx != upd_far_idx) ||
                                     (nt.tgt20 != tgt20_val));
          res.ent_changed = (nt.br_type != BR_DIRECT) || (nt.is_rvc != b.is_rvc) ||
                            ctr_chg || tgt_chg || car_chg;
          nt.br_type = BR_DIRECT;
          nt.is_rvc  = b.is_rvc;
          if (b.actual_dir) begin
            nt.is_far  = is_far_upd;
            nt.far_idx = upd_far_idx;
            nt.tgt20   = tgt20_val;
            res.used_far_tail = is_far_upd;
          end
          nt.ctr = b.actual_dir ? ((nt.ctr < 2'd3) ? (nt.ctr + 2'd1) : 2'd3)
                                : ((nt.ctr > 2'd0) ? (nt.ctr - 2'd1) : 2'd0);
          res.ent.pay.ts = nt;
          res.slot_ctr   = nt.ctr;
        end
        res.slot_found = 1'b1;
        res.slot_idx   = hit_k;
      end else if (free_found || b.actual_dir) begin
        // 2-level balanced tournament tree for min_c (strict '<', lower index wins ties)
        logic [2:0] c0, c1, c2, c3, c01, c23;
        logic [1:0] p01, p23, ev_pos;
        c0  = {1'b0, ent.pay.cs[0].ctr};
        c1  = {1'b0, ent.pay.cs[1].ctr};
        c2  = {1'b0, ent.pay.cs[2].ctr};
        c3  = (ent.pay.ts.br_type == BR_DIRECT) ? {1'b0, ent.pay.ts.ctr} : 3'd7;
        p01 = (c1 < c0) ? 2'd1 : 2'd0;
        c01 = (c1 < c0) ? c1   : c0;
        p23 = (c3 < c2) ? 2'd3 : 2'd2;
        c23 = (c3 < c2) ? c3   : c2;
        ev_pos = (c23 < c01) ? p23 : p01;
        pos    = free_found ? free_k : ev_pos;

        if (pos < 2'd3) begin
          res.ent.pay.cs[pos] = '{
            valid:  1'b1,
            offset: b.offset,
            ctr:    b.actual_dir ? 2'd2 : 2'd1,
            off12:  off12_val
          };
          res.slot_ctr = b.actual_dir ? 2'd2 : 2'd1;
        end else begin
          res.ent.pay.ts = '{
            valid:   1'b1,
            offset:  b.offset,
            is_rvc:  b.is_rvc,
            br_type: BR_DIRECT,
            ctr:     b.actual_dir ? 2'd2 : 2'd1,
            is_far:  is_far_upd,
            far_idx: upd_far_idx,
            tgt20:   tgt20_val
          };
          res.slot_ctr      = b.actual_dir ? 2'd2 : 2'd1;
          res.used_far_tail = is_far_upd;
        end
        res.slot_found  = 1'b1;
        res.slot_idx    = pos;
        res.ent_changed = 1'b1; // !hit_found guarantees slot was invalid or had different offset
      end else begin
        res.ent_changed = 1'b0;
      end
    end else begin
      // Unconditional jump -> strictly tail slot 3
      logic [2:0] cs_clr_m;
      logic       cs_clr_any;
      for (int k = 0; k < 3; k++) begin
        cs_clr_m[k] = res.ent.pay.cs[k].valid && (res.ent.pay.cs[k].offset == b.offset);
        if (cs_clr_m[k]) res.ent.pay.cs[k] = '0;
      end
      cs_clr_any = |cs_clr_m;

      if (res.ent.pay.ts.valid && (res.ent.pay.ts.offset == b.offset)) begin
        btbx_tail_slot_t nt;
        logic            tgt_chg;
        nt      = res.ent.pay.ts;
        tgt_chg = b.actual_dir && ((nt.is_far != is_far_upd) || (nt.far_idx != upd_far_idx) ||
                                   (nt.tgt20 != tgt20_val));
        res.ent_changed = cs_clr_any || (nt.br_type != b.br_type) || (nt.is_rvc != b.is_rvc) ||
                          (nt.ctr != 2'd3) || tgt_chg || car_chg;
        nt.br_type = b.br_type;
        nt.is_rvc  = b.is_rvc;
        nt.ctr     = 2'd3;
        if (b.actual_dir) begin
          nt.is_far  = is_far_upd;
          nt.far_idx = upd_far_idx;
          nt.tgt20   = tgt20_val;
          res.used_far_tail = is_far_upd;
        end
        res.ent.pay.ts = nt;
      end else begin
        // Rescue existing BR_DIRECT in slot 3 into a free conditional slot 0..2 if off12 fits
        // Exact algebraic split: 4b add + 12b sub + parallel far_eq & 8b mid compare (zero 39b sub!)
        if (res.ent.pay.ts.valid && (res.ent.pay.ts.br_type == BR_DIRECT)) begin
          logic       fc_found, use_far_old, r_ok;
          logic [1:0] fc_k;
          logic [2:0] fc_m;
          fc_m[0]  = !res.ent.pay.cs[0].valid;
          fc_m[1]  = !res.ent.pay.cs[1].valid;
          fc_m[2]  = !res.ent.pay.cs[2].valid;
          fc_found = |fc_m;
          fc_k     = fc_m[0] ? 2'd0 : (fc_m[1] ? 2'd1 : 2'd2);
          if (fc_found) begin
            logic                 ts_is_car, bpc_bor, bpc_cry, nib_cry;
            logic [4:0]           nib_sum5;
            logic [11:0]          bpc_lo12;
            logic [12:0]          d13;
            logic                 b12, need_0, need_p1, need_m1;
            logic                 hi18_eq_0, hi18_eq_p1, hi18_eq_m1;
            logic                 t_eq_0, t_eq_p1, t_eq_m1;
            logic [7:0]           t_mid8;
            logic [FTB_FAR_W-1:0] fidx;

            fidx        = res.ent.pay.ts.far_idx;
            use_far_old = res.ent.pay.ts.is_far && far_valid[fidx];
            ts_is_car   = (res.ent.pay.ts.offset == 4'd0) && res.ent.pay.carried;
            nib_sum5    = {1'b0, base_va[3:0]} + {1'b0, res.ent.pay.ts.offset};
            nib_cry     = nib_sum5[4];
            bpc_bor     = ts_is_car && base_lo12_z;
            bpc_cry     = !ts_is_car && base_lo12_hi && nib_cry;
            bpc_lo12    = ts_is_car ? base_lo12_m1
                                    : {nib_cry ? base_mid_p1 : base_va[11:4], nib_sum5[3:0]};
            d13         = {1'b0, res.ent.pay.ts.tgt20[11:0]} - {1'b0, bpc_lo12};
            b12         = d13[12];
            need_0      = (b12 == d13[11]);
            need_p1     =  b12 && !d13[11];
            need_m1     = !b12 &&  d13[11];

            hi18_eq_0   = use_far_old ? far_eq.eq_0[fidx]  : 1'b1;
            hi18_eq_p1  = use_far_old ? far_eq.eq_p1[fidx] : 1'b0;
            hi18_eq_m1  = use_far_old ? far_eq.eq_m1[fidx] : 1'b0;

            t_mid8      = res.ent.pay.ts.tgt20[19:12];
            t_eq_0      = hi18_eq_0 && (t_mid8 == base_mid8);
            t_eq_p1     = (base_mid8_ff ? hi18_eq_p1 : hi18_eq_0) && (t_mid8 == base_mid8_p1);
            t_eq_m1     = (base_mid8_z  ? hi18_eq_m1 : hi18_eq_0) && (t_mid8 == base_mid8_m1);

            if (bpc_bor)      r_ok = (need_0 && t_eq_m1) || (need_p1 && not_min_neg && t_eq_0);
            else if (bpc_cry) r_ok = (need_0 && t_eq_p1) || (need_m1 && not_max_pos && t_eq_0);
            else              r_ok = (need_0 && t_eq_0)  || (need_p1 && not_max_pos && t_eq_p1) ||
                                     (need_m1 && not_min_neg && t_eq_m1);
            if (r_ok) begin
              res.ent.pay.cs[fc_k] = '{
                valid:  1'b1,
                offset: res.ent.pay.ts.offset,
                ctr:    res.ent.pay.ts.ctr,
                off12:  d13[11:0]
              };
            end
          end
        end
        res.ent.pay.ts = '{
          valid:   1'b1,
          offset:  b.offset,
          is_rvc:  b.is_rvc,
          br_type: b.br_type,
          ctr:     2'd3,
          is_far:  is_far_upd,
          far_idx: upd_far_idx,
          tgt20:   tgt20_val
        };
        res.used_far_tail = is_far_upd;
        res.ent_changed   = 1'b1; // ts was invalid or had different offset; independent of rescue!
      end
      res.slot_found = 1'b1;
      res.slot_idx   = 2'd3;
      res.slot_ctr   = 2'd3;
    end

    // Sync block-level ent.pay.carried (carried => offset == 0) whenever upsert succeeded
    if (res.slot_found) begin
      if (b.offset == 4'd0) begin
        res.ent.pay.carried = b.carried;
      end else begin
        has_off0 = (res.ent.pay.ts.valid && (res.ent.pay.ts.offset == 4'd0));
        for (int k = 0; k < 3; k++)
          if (res.ent.pay.cs[k].valid && (res.ent.pay.cs[k].offset == 4'd0)) has_off0 = 1'b1;
        if (!has_off0) res.ent.pay.carried = 1'b0;
      end
    end
    return res;
  endfunction
  /* verilator lint_on UNUSEDSIGNAL */

endpackage

`default_nettype wire
