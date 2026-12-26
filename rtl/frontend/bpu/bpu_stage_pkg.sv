// Ref: front-end/BPU/BPU_pipe.h & BpuExTage.h  (Unified S3 BPU: HR_BITS=1024, ex_fh[3][6], sc_fh[3], bt_fh[3][4])
`default_nettype none
package bpu_stage_pkg;
  import ttg_cfg_pkg::*;
  import bpu_pkg::*;

  localparam int UB_SLOT_W   = $clog2(FETCH_WIDTH);
  localparam int HSYM_W      = 3;
  localparam int HR_BITS     = BPU_HR_BITS;          // 1024
  localparam int HR_PTR_W    = $clog2(HR_BITS);      // 10
  localparam int PQ_DEPTH    = 32;
  localparam int NITT        = 4;
  localparam int ITT_EX_MAP [NITT] = '{1, 2, 3, 5};
  localparam int EPOCH_W     = 8;

  // ---- Unified 6-table geometric history engine (shared by 2-Way Skew-TAGE & 4-Table ITT) ----
  localparam int EX_TN       = 6;
  localparam int EX_FH_K     = 3;
  localparam int EX_FH_W     = 12;

  // ---- Compact SC & BackTAGE 4t history geometry ----
  localparam int SC_FH_LEN   = 9;
  localparam int SC_CGHR_W   = 12;
  localparam int SC_BW_W     = 10;
  localparam int SC_IMLI_W   = 8;
  localparam int SC_BLKLHT_N = BPU_SC_BLKLHT_N;      // 64
  localparam int SC_BLKLHT_W = $clog2(SC_BLKLHT_N);  // 6
  localparam int SC_BLKLHT_B = BPU_SC_BLKLHT_B;      // 10

  localparam int BT_TN       = BPU_BT_TN;            // 4
  localparam int BT_SETS     = BPU_BT_SETS;          // 512
  localparam int BT_WAYS     = BPU_BT_WAYS;          // 2
  localparam int BT_IDX_W    = $clog2(BT_SETS);      // 9
  localparam int BT_TAG_W    = BPU_BT_TAGB;          // 12

  // ---- 3-Block Ahead FTB (AFTB-4K 8-Way 1-Bank 1RW: 512x8w -> 12x sm12_hsrf_512x72_wm) ----
  localparam int AFTB_SETS    = BPU_AFTB_SETS;        // 512
  localparam int AFTB_WAYS    = BPU_AFTB_WAYS;        // 8
  localparam int AFTB_BANKS   = BPU_AFTB_BANKS;       // 1
  localparam int AFTB_SET_W   = $clog2(AFTB_SETS);    // 9
  localparam int AFTB_WAY_W   = $clog2(AFTB_WAYS);    // 3
  localparam int AFTB_TAG_W   = BPU_AFTB_TAGB;        // 13
  localparam int AFTB_WRBUF_N = BPU_AFTB_WRBUF;       // 4
  localparam int AFTB_WRB_N   = BPU_AFTB_WRB_N;       // 8

  // ---- Deep-Macro Multi-Bank 1RW geometry & 38-bit Sv39 VA target compression ----
  // BPU_FTB1_BANKS (4) is exported from trace-model/include/config.h via ttg_cfg_pkg
  localparam int BPU_AH_TAGE_BANKS = BPU_EX_TAGE_BANKS; // 2-Bank 1RW (1024x32b -> 24 x 1024x32_wm macros)
  localparam int BPU_ITT_BANKS     = 2;  // 2-Bank 1RW (256-deep x 52b  ->  8 x 256x64 macros across 4 tables)
  localparam int BPU_WRB_N         = 8;  // 8-entry FF WRBypass CAM+Mem
  localparam int FTB_VA_BITS       = 38; // stores pc[38:1]; sign-extended bit 38 to [63:39], bit 0 = 0

  /* verilator lint_off UNUSEDSIGNAL */
  // EXP-118 bk54: 0-gate wire permutation {set[10:6], set[3:0], set[5:4]} -> bank = set[5:4]
  function automatic logic [$clog2(BPU_FTB1_BANKS)-1:0] ftb1_bank_of_set(
    input logic [$clog2(BPU_FTB1_SETS)-1:0] set_idx
  );
    return ($clog2(BPU_FTB1_BANKS))'(set_idx >> 4);
  endfunction

  function automatic logic [$clog2(BPU_FTB1_BANKS)-1:0] s2_bank_of_w(input logic [31:0] w);
    logic [$clog2(BPU_FTB1_SETS)-1:0] s;
    s = ($clog2(BPU_FTB1_SETS))'(w ^ (w >> $clog2(BPU_FTB1_SETS)));
    return ftb1_bank_of_set(s);
  endfunction

  function automatic logic [$clog2(BPU_FTB1_BANKS)-1:0] s2_bank_of_pc(input logic [XLEN_BITS-1:0] pc);
    return s2_bank_of_w(32'(pc >> SLOT_SHIFT));
  endfunction

  function automatic logic [11:0] aat_base_tag(input logic [XLEN_BITS-1:0] pc);
    logic [31:0] w;
    w = 32'(pc >> SLOT_SHIFT);
    return 12'(w ^ (w >> 12) ^ (w >> 24));
  endfunction

  function automatic logic [FTB_VA_BITS-1:0] sv39_pack(input logic [XLEN_BITS-1:0] pc);
    return pc[FTB_VA_BITS:1];
  endfunction

  function automatic logic [XLEN_BITS-1:0] sv39_unpack(input logic [FTB_VA_BITS-1:0] va);
    return {{(XLEN_BITS - FTB_VA_BITS - 1){va[FTB_VA_BITS-1]}}, va, 1'b0};
  endfunction
  /* verilator lint_on UNUSEDSIGNAL */

  function automatic int unsigned ex_ghr_len(input int i);
    case (i)
      0: return 5;
      1: return 11;
      2: return 22;
      3: return 44;
      4: return 89;
      default: return 178;
    endcase
  endfunction

  function automatic int unsigned ex_fh_len(input int k);
    case (k)
      0: return 12;
      1: return 11;
      default: return 10;
    endcase
  endfunction

  function automatic int unsigned sc_ghr_len(input int g);
    case (g)
      0: return 4;
      1: return 10;
      default: return 40;
    endcase
  endfunction

  function automatic int unsigned bt_ghr_len(input int i);
    case (i)
      0: return 80;
      1: return 180;
      2: return 360;
      default: return 700;
    endcase
  endfunction

  function automatic int unsigned bt_fh_len(input int k);
    case (k)
      0: return 9;
      1: return 12;
      default: return 11;
    endcase
  endfunction

  /* verilator lint_off UNUSEDSIGNAL */
  function automatic logic [SC_BLKLHT_W-1:0] blk_lht_idx(input logic [31:0] w);
    return SC_BLKLHT_W'(w ^ (w >> 6));
  endfunction
  /* verilator lint_on UNUSEDSIGNAL */

  // Folded-history rotate left within len bits (bpu_hist_vec SYNTHESIS path and bpu_spec architectural push)
  function automatic logic [EX_FH_W-1:0] rotl_const_ex(input logic [EX_FH_W-1:0] x, input int unsigned a,
                                                       input int unsigned len);
    logic [EX_FH_W-1:0] msk;
    msk = EX_FH_W'((32'd1 << len) - 32'd1);
    return (a == 0) ? x : (((x << a) | (x >> (len - a))) & msk);
  endfunction

  // rotate by 3 * sn bits (sn symbols of 3 bits), sn = 0..8
  function automatic logic [EX_FH_W-1:0] rotl_sym_ex(input logic [EX_FH_W-1:0] x, input logic [3:0] sn,
                                                     input int unsigned len);
    case (sn)
      4'd1:    return rotl_const_ex(x,  3 % len, len);
      4'd2:    return rotl_const_ex(x,  6 % len, len);
      4'd3:    return rotl_const_ex(x,  9 % len, len);
      4'd4:    return rotl_const_ex(x, 12 % len, len);
      4'd5:    return rotl_const_ex(x, 15 % len, len);
      4'd6:    return rotl_const_ex(x, 18 % len, len);
      4'd7:    return rotl_const_ex(x, 21 % len, len);
      4'd8:    return rotl_const_ex(x, 24 % len, len);
      default: return x;
    endcase
  endfunction

  // ---- FTB set index / tag hash (shared by uFTB and FTB1; callers cut to their SET_W / tag width) ----
  function automatic logic [31:0] ftb_set_hash(input logic [XLEN_BITS-1:0] pc, input int unsigned set_w);
    logic [31:0] w;
    w = 32'(pc >> SLOT_SHIFT);
    return w ^ (w >> set_w);
  endfunction

  function automatic logic [31:0] ftb_tag_hash(input logic [XLEN_BITS-1:0] pc, input int unsigned set_w,
                                               input int unsigned tag_w);
    logic [31:0] w, mask;
    w    = 32'(pc >> SLOT_SHIFT);
    mask = (32'd1 << tag_w) - 32'd1;
    return (w >> set_w) & mask;
  endfunction

  // ---- AFTB PC-only set hash & 13-bit folded cur_base tag hash ----
  /* verilator lint_off UNUSEDSIGNAL */
  function automatic logic [AFTB_SET_W-1:0] aftb_set_hash(input logic [XLEN_BITS-1:0] pc);
    logic [31:0] w;
    w = 32'(pc >> SLOT_SHIFT);
    return AFTB_SET_W'(w ^ (w >> AFTB_SET_W));
  endfunction

  function automatic logic [AFTB_TAG_W-1:0] aftb_tag_hash(input logic [XLEN_BITS-1:0] pc);
    logic [31:0] w;
    w = 32'(pc >> SLOT_SHIFT);
    return AFTB_TAG_W'(w ^ (w >> AFTB_TAG_W) ^ (w >> (2 * AFTB_TAG_W)));
  endfunction
  /* verilator lint_on UNUSEDSIGNAL */

  // ---- Predecode false-branch clear: slot offset of clr_pc in the entry at clr_base ----
  // vok: clr_pc lies in the block (or is the carried slot just before it); off: slot offset to clear.
  typedef struct packed { logic vok; logic [3:0] off; } ftb_clr_pos_t;

  function automatic ftb_clr_pos_t ftb_clr_pos(input logic [XLEN_BITS-1:0] clr_pc,
                                               input logic [XLEN_BITS-1:0] clr_base);
    ftb_clr_pos_t r;
    logic         car;
    car   = (clr_pc + XLEN_BITS'(SLOT_BYTES) == clr_base);
    r.vok = car || (clr_pc >= clr_base);
    r.off = car ? 4'd0 : 4'((clr_pc - clr_base) >> SLOT_SHIFT);
    return r;
  endfunction

  // ---- Unified history ring + folded histories, SC scalars, RAS ----
  typedef logic [EX_FH_K-1:0][EX_TN-1:0][EX_FH_W-1:0] ex_fh_t;
  // k = 0 slice of ex_fh_t (the index fold): all a 2-Ahead key needs (make_ah_*_index reads only key_ex_fh[0])
  typedef logic [EX_TN-1:0][EX_FH_W-1:0] ex_fh0_t;
  // Tag-only slices of ex_fh_t (k = 1 [11b] + k = 2 [10b] = 126b, stored in u_rec)
  typedef struct packed {
    logic [EX_TN-1:0][10:0] f1;
    logic [EX_TN-1:0][9:0]  f2;
  } ex_fh_tag_t;

  // Compact SC folded histories (L=4 -> exact 4b, L=10/40 -> 9b each; 22b total)
  typedef struct packed {
    logic [3:0]           f0;
    logic [SC_FH_LEN-1:0] f1;
    logic [SC_FH_LEN-1:0] f2;
  } sc_fh_t;

  // BackTAGE 4t folded histories (4 x (9 + 12 + 11) = 128b exact)
  typedef struct packed {
    logic [BT_TN-1:0][8:0]  f0;
    logic [BT_TN-1:0][11:0] f1;
    logic [BT_TN-1:0][10:0] f2;
  } bt_fh_t;

  // SC scalar checkpoint (cghr 12b + bw_hist 10b + imli 8b = 30b)
  typedef struct packed {
    logic [SC_CGHR_W-1:0] cghr;
    logic [SC_BW_W-1:0]   bw_hist;
    logic [SC_IMLI_W-1:0] imli;
  } sc_scalar_ck_t;

  // Ordered conditional branch outcomes within one fetch block (for SC scalar + blk_lht updates)
  typedef struct packed {
    logic [2:0] n;
    logic [3:0] dirs;
    logic [3:0] bwd;
  } sc_blk_hist_t;

  typedef struct packed {
    logic [HR_BITS-1:0]  ring;
    logic [HR_PTR_W-1:0] head;
    ex_fh_t              ex_fh;
    sc_fh_t              sc_fh;
    bt_fh_t              bt_fh;
  } hist_t;

  typedef struct packed {
    logic [RAS_DEPTH-1:0][FTB_VA_BITS-1:0] st;
    logic [RAS_PTR_W-1:0]                  ptr;
    logic [RAS_CNT_W-1:0]                  cnt;
  } rasc_t;

  typedef struct packed {
    logic [HR_PTR_W-1:0] head;
    ex_fh_t              ex_fh;
    sc_fh_t              sc_fh;
    bt_fh_t              bt_fh;
  } hist_ck_t;

  typedef struct packed {
    logic [RASQ_W-1:0]      tosr;
    logic [RASQ_W-1:0]      tosw;
    logic [RAS_CNT_W-1:0]   cnt;
    logic [FTB_VA_BITS-1:0] top;
  } ras_ck_t;

  typedef struct packed {
    hist_ck_t      h;
    ras_ck_t       r;
    sc_scalar_ck_t sc;
  } ck_t;

  // Wave 5 F16: slim checkpoint omitting the 18 const-0 upper bits of ex_fh[1..2] (ex_fh_len=11,10).
  typedef struct packed {
    logic [HR_PTR_W-1:0] head;
    ex_fh0_t             ex_fh0;
    ex_fh_tag_t          ex_fh_tag;
    sc_fh_t              sc_fh;
    bt_fh_t              bt_fh;
    ras_ck_t             r;
    sc_scalar_ck_t       sc;
  } ck_slim_t;

  // ---- Block prediction summary shared by S0 / S1 / S2 ----
  typedef struct packed {
    logic                 hit;
    logic                 taken;
    logic [UB_SLOT_W-1:0] slot;
    logic [2:0]           ty;
    logic                 rvc;
    logic                 carried;
    logic [XLEN_BITS-1:0] next;
    logic [HSYM_W-1:0]    hbits;
    logic [1:0]           ras_op;
    logic [XLEN_BITS-1:0] ras_val;
  } pred_t;

  // Wave 5 F16: 38b Sv39 compact prediction record for r_s3_q.s3_fin & bpu.sv pipeline regs (-52b/record).
  typedef struct packed {
    logic                   hit;
    logic                   taken;
    logic [UB_SLOT_W-1:0]   slot;
    logic [2:0]             ty;
    logic                   rvc;
    logic                   carried;
    logic [XLEN_BITS-1:0]   next;
    logic [HSYM_W-1:0]      hbits;
    logic [1:0]             ras_op;
    logic [FTB_VA_BITS-1:0] ras_val;
  } s3_pred_t;

  // ---- 2-Ahead resolved direction/ITT summary carried S0 -> S1 -> S2 ----
  typedef struct packed {
    logic [3:0] pcpn;
    logic       prov_dir;
    logic       alt_is_tagged;
    logic       alt_dir;
    logic       use_alt;
  } ah_slot_tage_t;

  typedef struct packed {
    logic                   valid;
    ah_slot_tage_t [3:0]    s;
    logic                   itt_hit;
    logic [FTB_VA_BITS-1:0] itt_tgt;
  } ah_dir_itt_t;

  // ---- RAS pointers (defined ahead of ck_rf_t) ----
  typedef struct packed {
    logic [RASQ_W-1:0]    tosr;
    logic [RASQ_W-1:0]    tosw;
    logic [RAS_CNT_W-1:0] cnt;
  } rptr_t;

  // Compact 78-bit pre-evaluated B0 redirect-recovery prediction (EXP-122 AAT-Lite, Seznec RR-2825 §6):
  //   valid(1) + base_tag(12) + taken(1) + next(38) + slot(4) + ty(3) + rvc(1) + carried(1)
  //   + hbits(3) + pc_hbits(3) + blk_hist(11) = 78 bits (fits in existing 4 x 256x140 u_rf_rec: 541b <= 560b!).
  typedef struct packed {
    logic                   valid;
    logic [11:0]            base_tag;
    logic                   taken;
    logic [FTB_VA_BITS-1:0] next;
    logic [UB_SLOT_W-1:0]   slot;
    logic [2:0]             ty;
    logic                   rvc;
    logic                   carried;
    logic [HSYM_W-1:0]      hbits;
    logic [HSYM_W-1:0]      pc_hbits;
    sc_blk_hist_t           blk_hist;
  } aat_pred_t;

  // E1-V2.2 16x2w pure-FF cold-B0 AAT cache entry for rf_s0_go (taken implicitly 1; pre-stores 3b pc_hbits!)
  typedef struct packed {
    logic                   valid;
    logic [11:0]            base_tag;
    logic [FTB_VA_BITS-1:0] next;
    logic [UB_SLOT_W-1:0]   slot;
    logic [2:0]             ty;
    logic                   rvc;
    logic                   carried;
    logic [HSYM_W-1:0]      hbits;
    logic [HSYM_W-1:0]      pc_hbits;
    sc_blk_hist_t           blk_hist;
  } rf_cache_ent_t; // 77 bits

  localparam int RF_CACHE_SETS  = 16;
  localparam int RF_CACHE_WAYS  = 2;
  localparam int RF_CACHE_SET_W = $clog2(RF_CACHE_SETS);

  /* verilator lint_off UNUSEDSIGNAL */
  function automatic logic [RF_CACHE_SET_W-1:0] rf_cache_set_idx(input logic [XLEN_BITS-1:0] pc);
    logic [31:0] w;
    w = 32'(pc >> SLOT_SHIFT);
    return RF_CACHE_SET_W'(w ^ (w >> RF_CACHE_SET_W));
  endfunction
  /* verilator lint_on UNUSEDSIGNAL */

  /* verilator lint_off UNUSEDSIGNAL */
  function automatic rf_cache_ent_t pack_rf_cache_ent(input aat_pred_t a);
    rf_cache_ent_t e;
    e.valid    = a.valid;
    e.base_tag = a.base_tag;
    e.next     = a.next;
    e.slot     = a.slot;
    e.ty       = a.ty;
    e.rvc      = a.rvc;
    e.carried  = a.carried;
    e.hbits    = a.hbits;
    e.pc_hbits = a.pc_hbits;
    e.blk_hist = a.blk_hist;
    return e;
  endfunction
  /* verilator lint_on UNUSEDSIGNAL */

  function automatic aat_pred_t unpack_rf_cache_ent(input rf_cache_ent_t e);
    aat_pred_t a;
    a.valid    = e.valid;
    a.base_tag = e.base_tag;
    a.taken    = 1'b1;
    a.next     = e.next;
    a.slot     = e.slot;
    a.ty       = e.ty;
    a.rvc      = e.rvc;
    a.carried  = e.carried;
    a.hbits    = e.hbits;
    a.pc_hbits = e.pc_hbits;
    a.blk_hist = e.blk_hist;
    return a;
  endfunction

  // Slim u_rf_rec checkpoint omitting dead 38b r.top (406b; frees 97b in 560b 4x256x140 budget for 75b aat_pred_t)
  typedef struct packed {
    logic [HR_PTR_W-1:0] head;
    ex_fh0_t             ex_fh0;
    ex_fh_tag_t          ex_fh_tag;
    sc_fh_t              sc_fh;
    bt_fh_t              bt_fh;
    rptr_t               r;
    sc_scalar_ck_t       sc;
  } ck_rf_t;

  // ---- Block registers of S1 / S2 stages (single-block 1-Taken) ----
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
    logic [XLEN_BITS-1:0]   ah_key_base;
    logic [XLEN_BITS-1:0]   prev_base;
    ex_fh0_t                ah_key_ex_fh;
    logic [XLEN_BITS-1:0]   base;
    pred_t                  g;
    ck_t                    ck;
    ah_dir_itt_t            ah_dir_itt;
    logic [SC_BLKLHT_B-1:0] s0_blk_lht;
  } blk_t;

  // Wave 5 F16: slim S3 block record keeping only fields consumed in S3 with 38b Sv39 PCs & ck_slim_t (-329b).
  typedef struct packed {
    logic                   ah_v;
    logic                   g_hit;
    logic [FTB_VA_BITS-1:0] ah_key_base;
    logic [FTB_VA_BITS-1:0] prev_base;
    ex_fh0_t                ah_key_ex_fh;
    logic [XLEN_BITS-1:0]   base;
    ck_slim_t               ck;
    logic [SC_BLKLHT_B-1:0] s0_blk_lht;
  } s3_slim_blk_t;

  // ---- Helpers (Same-Page Line-Straddle 2-Fetch: full 32B block, truncates only at 4KB page boundary) ----
  function automatic logic [XLEN_BITS-1:0] block_bnd(input logic [XLEN_BITS-1:0] base);
    logic [XLEN_BITS-1:0] plus;
    plus = base + XLEN_BITS'(FETCH_WIDTH * SLOT_BYTES);
    return (base[XLEN_BITS-1:12] != plus[XLEN_BITS-1:12]) ? {plus[XLEN_BITS-1:12], 12'd0} : plus;
  endfunction

  function automatic logic [HSYM_W-1:0] fold3_u32(input logic [31:0] v);
    logic [HSYM_W-1:0] r;
    r = '0;
    for (int i = 0; i < 32; i += HSYM_W) r = r ^ HSYM_W'(v >> i);
    return r;
  endfunction

  // Algebraic fold3 decomposition helpers (100% bit-exact to fold3_u32, zero extra uFTB array FFs)
  function automatic logic [HSYM_W-1:0] fold3_hi20(input logic [19:0] hi);
    return hi[2:0] ^ hi[5:3] ^ hi[8:6] ^ hi[11:9] ^ hi[14:12] ^ hi[17:15] ^ {1'b0, hi[19:18]};
  endfunction

  function automatic logic [HSYM_W-1:0] fold3_tgt20(input logic [19:0] t);
    return t[2:0] ^ t[5:3] ^ t[8:6] ^ t[11:9] ^ t[14:12] ^ t[17:15] ^ {1'b0, t[19:18]};
  endfunction

  function automatic logic [HSYM_W-1:0] fold3_hi12(input logic [11:0] h);
    return {h[0], 2'b00} ^ h[3:1] ^ h[6:4] ^ h[9:7] ^ {1'b0, h[11:10]};
  endfunction

  function automatic logic [HSYM_W-1:0] hsym_pc_part(input logic [XLEN_BITS-1:0] pc);
    logic [XLEN_BITS-1:0] w;
    w = pc >> SLOT_SHIFT;
    return fold3_u32(32'(w ^ (w >> 7)));
  endfunction

  function automatic logic [HSYM_W-1:0] hsym_of(input logic [XLEN_BITS-1:0] pc, input logic [XLEN_BITS-1:0] tgt);
    logic [31:0]          v;
    logic [XLEN_BITS-1:0] w;
    w = pc >> SLOT_SHIFT;
    v = 32'(w ^ (tgt >> SLOT_SHIFT) ^ (w >> 7));
    return fold3_u32(v);
  endfunction

  /* verilator lint_off UNUSEDSIGNAL */
  function automatic logic pred_differs(input pred_t a, input pred_t b);
    return (a.next != b.next) || (a.taken != b.taken) || (a.hbits != b.hbits) || (a.ras_op != b.ras_op) ||
           (a.ras_op == 2'd1 && a.ras_val != b.ras_val);
  endfunction
  /* verilator lint_on UNUSEDSIGNAL */

  // ---- Unified history ring ----
  function automatic hist_t hist_restore(input hist_t h, input hist_ck_t c);
    hist_t n;
    n       = h;
    n.head  = c.head;
    n.ex_fh = c.ex_fh;
    n.sc_fh = c.sc_fh;
    n.bt_fh = c.bt_fh;
    return n;
  endfunction

  /* verilator lint_off UNUSEDSIGNAL */  // waiver: fh[0] and upper unused bits of fh[1..2] intentionally omitted
  function automatic ex_fh_tag_t pack_ex_fh_tag(input ex_fh_t fh);
    ex_fh_tag_t r;
    for (int t = 0; t < EX_TN; t++) begin
      r.f1[t] = fh[1][t][10:0];
      r.f2[t] = fh[2][t][9:0];
    end
    return r;
  endfunction
  /* verilator lint_on UNUSEDSIGNAL */

  function automatic ex_fh_t unpack_ex_fh_tag(input ex_fh_tag_t t);
    ex_fh_t r;
    r = '0;
    for (int i = 0; i < EX_TN; i++) begin
      r[1][i] = {1'b0, t.f1[i]};
      r[2][i] = {2'b00, t.f2[i]};
    end
    return r;
  endfunction

  function automatic ck_slim_t pack_ck_slim(input ck_t c);
    ck_slim_t r;
    r.head      = c.h.head;
    r.ex_fh0    = c.h.ex_fh[0];
    r.ex_fh_tag = pack_ex_fh_tag(c.h.ex_fh);
    r.sc_fh     = c.h.sc_fh;
    r.bt_fh     = c.h.bt_fh;
    r.r         = c.r;
    r.sc        = c.sc;
    return r;
  endfunction

  function automatic ck_t unpack_ck_slim(input ck_slim_t c);
    ck_t    r;
    ex_fh_t fh;
    fh    = unpack_ex_fh_tag(c.ex_fh_tag);
    fh[0] = c.ex_fh0;
    r.h.head  = c.head;
    r.h.ex_fh = fh;
    r.h.sc_fh = c.sc_fh;
    r.h.bt_fh = c.bt_fh;
    r.r       = c.r;
    r.sc      = c.sc;
    return r;
  endfunction

  function automatic s3_pred_t pack_s3_pred(input pred_t p);
    s3_pred_t r;
    r.hit     = p.hit;
    r.taken   = p.taken;
    r.slot    = p.slot;
    r.ty      = p.ty;
    r.rvc     = p.rvc;
    r.carried = p.carried;
    r.next    = p.next;
    r.hbits   = p.hbits;
    r.ras_op  = p.ras_op;
    r.ras_val = sv39_pack(p.ras_val);
    return r;
  endfunction

  function automatic pred_t unpack_s3_pred(input s3_pred_t p);
    pred_t r;
    r.hit     = p.hit;
    r.taken   = p.taken;
    r.slot    = p.slot;
    r.ty      = p.ty;
    r.rvc     = p.rvc;
    r.carried = p.carried;
    r.next    = p.next;
    r.hbits   = p.hbits;
    r.ras_op  = p.ras_op;
    r.ras_val = sv39_unpack(p.ras_val);
    return r;
  endfunction

  /* verilator lint_off UNUSEDSIGNAL */
  function automatic ck_rf_t pack_ck_rf(input ck_slim_t c);
    ck_rf_t r;
    r.head      = c.head;
    r.ex_fh0    = c.ex_fh0;
    r.ex_fh_tag = c.ex_fh_tag;
    r.sc_fh     = c.sc_fh;
    r.bt_fh     = c.bt_fh;
    r.r         = '{tosr: c.r.tosr, tosw: c.r.tosw, cnt: c.r.cnt};
    r.sc        = c.sc;
    return r;
  endfunction

  function automatic ck_t unpack_ck_rf(input ck_rf_t c);
    ck_t    r;
    ex_fh_t fh;
    fh        = unpack_ex_fh_tag(c.ex_fh_tag);
    fh[0]     = c.ex_fh0;
    r.h.head  = c.head;
    r.h.ex_fh = fh;
    r.h.sc_fh = c.sc_fh;
    r.h.bt_fh = c.bt_fh;
    r.r       = '{tosr: c.r.tosr, tosw: c.r.tosw, cnt: c.r.cnt, top: '0};
    r.sc      = c.sc;
    return r;
  endfunction

  function automatic aat_pred_t make_aat_pred(
    input logic [XLEN_BITS-1:0] base,
    input pred_t                o,
    input sc_blk_hist_t         bh
  );
    aat_pred_t            p;
    logic                 is_car;
    logic [XLEN_BITS-1:0] bpc;
    p          = '0;
    p.valid    = 1'b1;
    p.base_tag = aat_base_tag(base);
    p.taken    = o.taken;
    p.next     = o.taken ? sv39_pack(o.next) : '0;
    p.slot     = o.slot;
    p.ty       = o.ty;
    p.rvc      = o.rvc;
    p.carried  = o.carried;
    p.hbits    = o.taken ? o.hbits : '0;
    is_car     = (o.slot == 4'd0) && o.carried;
    bpc        = is_car ? (base - XLEN_BITS'(SLOT_BYTES))
                        : (base + XLEN_BITS'({o.slot, 1'b0}));
    p.pc_hbits = o.taken ? hsym_pc_part(bpc) : '0;
    p.blk_hist = bh;
    return p;
  endfunction
  /* verilator lint_on UNUSEDSIGNAL */

  // RAS write overlay of one cycle: every path of bpu_spec applies at most one RAS op, so at most one push
  typedef struct packed {
    logic                    arch;   // read the architectural RAS below the queue
    logic                    w;      // one push: entry idx <- (val, nos)
    logic [RASQ_W-1:0]       idx;
    logic [FTB_VA_BITS-1:0]  val;
    logic [RASQ_W-1:0]       nos;
  } rov_t;

  typedef struct packed { rptr_t p; rov_t o; } rst_t;

endpackage

`default_nettype wire
