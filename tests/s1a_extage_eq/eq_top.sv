`default_nettype none
// S1a Standalone 100k-Cycle Equivalence, 1RW SVA & Fault-Injection Testbench:
//   1. bpu_ftb_ex_tage (100,000 random cycles):
//      - Folded 2-Slot (EX_TAGE_SLOTS=2) + 2-Bank per-way Write-Wins 1RW (24 x 1024x32_wm)
//      - Strict per-(table,way,bank) 1RW arbitration (Write-Wins rd_sup0/1, 0% write drop, 0 WrBuf)
//      - HOLD_RD0=1 across rd_en=0 stalls, 8-entry FF WRBypass CAM, per-PC use_alt[16],
//        4-bit LFSR, deferred 1RW uhi periodic reset across both physical slots & both banks
//      - Full 4-logical-slot folded selection check ((k&1)^pb + tag[10]^(k>=2))
//   2. bpu_eval S0 & S2 self0 Folded 2-Slot check (20,000 random vectors):
//      - Independent golden check of S0 path_bit={0,1} & S2 self0 folded-slot tag MSB inversion
module s1a_extage_eq_top;
  import ttg_cfg_pkg::*;
  import bpu_pkg::*;
  import bpu_stage_pkg::*;
  import bpu_types_pkg::*;
  import ttg_sram_pkg::*;

  localparam int BK_W = (BPU_AH_TAGE_BANKS > 1) ? $clog2(BPU_AH_TAGE_BANKS) : 1;

  logic clk = 1'b0;
  always #5 clk = ~clk;

  // ---- DUT 1: bpu_ftb_ex_tage + exact bpu_ftb_arrays/bpu 2-Bank Write-Wins arbitration ----
  logic                               rst_n;
  logic [SRAM_SWEEP_AW-1:0]           rst_sw_addr;
  logic                               rd_en;
  ex_tage_ix_t                        rd_ix;
  logic [EX_TN*BPU_AH_TAGE_BANKS-1:0] ah_bank_req0, ah_bank_req1;
  logic [EX_TN-1:0]                   rd_sup0, rd_sup1;
  ex_tage_raw_t                       rd_raw;
  logic [63:0]                        use_alt_o;
  logic                               upd_en;
  ex_tage_ix_t                        upd_ix;
  logic [EX_TAGE_SLOT_W-1:0]          upd_sl;
  logic                               upd_real_dir;
  logic [1:0]                         upd_base_ctr;
  logic                               upd_meta_valid;
  ex_tage_slot_meta_t                 upd_meta;
  logic [EX_TN-1:0]                   tbl_wr_mask_w0, tbl_wr_mask_w1;
  logic [EX_TN*BPU_AH_TAGE_BANKS-1:0] tbl_busy_mask;

  for (genvar t = 0; t < EX_TN; t++) begin : g_req_t
    for (genvar b = 0; b < BPU_AH_TAGE_BANKS; b++) begin : g_req_b
      assign ah_bank_req0[t * BPU_AH_TAGE_BANKS + b] = rd_en && (rd_ix.idx[t][BK_W-1:0]  == BK_W'(b));
      assign ah_bank_req1[t * BPU_AH_TAGE_BANKS + b] = rd_en && (rd_ix.idx1[t][BK_W-1:0] == BK_W'(b));
    end
  end

  always_comb begin
    logic [EX_TN*BPU_AH_TAGE_BANKS-1:0] busy_w0, busy_w1;
    logic [BPU_AH_TAGE_BANKS-1:0]       req0_k, req1_k;
    busy_w0 = '0;
    busy_w1 = '0;
    req0_k  = '0;
    req1_k  = '0;
    for (int k = 0; k < EX_TN; k++) begin
      if (tbl_wr_mask_w0[k])
        busy_w0[k * BPU_AH_TAGE_BANKS + int'(upd_ix.idx[k][BK_W-1:0])] = 1'b1;
      if (tbl_wr_mask_w1[k])
        busy_w1[k * BPU_AH_TAGE_BANKS + int'(upd_ix.idx1[k][BK_W-1:0])] = 1'b1;
    end
    rd_sup0 = '0;
    rd_sup1 = '0;
    if (rd_en) begin
      for (int k = 0; k < EX_TN; k++) begin
        req0_k     = ah_bank_req0[k * BPU_AH_TAGE_BANKS +: BPU_AH_TAGE_BANKS];
        req1_k     = ah_bank_req1[k * BPU_AH_TAGE_BANKS +: BPU_AH_TAGE_BANKS];
        rd_sup0[k] = |(busy_w0[k * BPU_AH_TAGE_BANKS +: BPU_AH_TAGE_BANKS] & req0_k);
        rd_sup1[k] = |(busy_w1[k * BPU_AH_TAGE_BANKS +: BPU_AH_TAGE_BANKS] & req1_k);
        busy_w0[k * BPU_AH_TAGE_BANKS +: BPU_AH_TAGE_BANKS] |= req0_k;
        busy_w1[k * BPU_AH_TAGE_BANKS +: BPU_AH_TAGE_BANKS] |= req1_k;
      end
    end
`ifdef FI_DROP_RD_SUP
    rd_sup0[0] = 1'b0; // Fault injection: drop way-0 table-0 suppression -> must trip 1RW !(re && we) SVA!
`endif
    tbl_busy_mask = busy_w0 | busy_w1;
  end

  bpu_ftb_ex_tage u_dut (
    .clk, .rst_n, .rst_sw_addr, .sram_cfg(DEFAULT_SRAM_CFG),
    .rd_en, .ah_bank_req0, .ah_bank_req1, .rd_sup0, .rd_sup1, .rd_ix,
    .rd_raw, .use_alt_o,
    .upd_en, .upd_ix, .upd_sl, .upd_real_dir, .upd_base_ctr, .upd_meta_valid, .upd_meta,
    .tbl_wr_mask_w0_o(tbl_wr_mask_w0), .tbl_wr_mask_w1_o(tbl_wr_mask_w1),
    .tbl_busy_mask
  );

  // ---- DUT 2: bpu_eval (verify S0 path_bit={0,1} & S2 self0 Folded 2-Slot select) ----
  logic                 e_refetch, e_self0_v;
  logic [XLEN_BITS-1:0] e_s0_base, e_s0_bnd, e_prev_base;
  ex_fh_t               e_spec_ex_fh;
  ftb_ah_pipe_t         e_ah_a1_raw;
  ftb_ah_raw_t          e_self0_raw;
  blk_t                 e_r1;
  logic [63:0]          e_use_alt;
  logic                 e_ah_src_v, e_s2_ah_self0;
  ah_dir_itt_t          e_s0_ah_dir_itt;
  ah_pred_meta_t        e_s0_ah_meta, e_s2_ah_meta;

  bpu_eval u_eval (
    .refetch(e_refetch),
    .s0_base(e_s0_base), .s0_bnd(e_s0_bnd), .spec_ex_fh(e_spec_ex_fh), .prev_base_q(e_prev_base),
    .s0_ras_nonempty(1'b0), .s0_ras_top('0),
    .ah_a1_raw_q(e_ah_a1_raw), .ah_aftb_a1_q('0), .ah_a1_hold_b1_q(1'b0), .s0_aat_src('0),
    .ftb0_hit(1'b0), .ftb0_pay('0), .ftb0_pre('0), .far_hi('0), .ah_use_alt(e_use_alt),
    .r1_q(e_r1), .r1_ah_meta_q('0), .self0_v_q(e_self0_v), .self0_raw_q(e_self0_raw),
    .s2_ftb_hit(1'b0), .s2_ftb_way(2'd0), .s2_ftb_ent('0), .blk_seq_q('0),
    .ah_src_v(e_ah_src_v), .ah_hit(), .s0_ah_dir_itt(e_s0_ah_dir_itt),
    .g0(), .g0_r_fold(), .s0_blk_hist(), .s0_ah_meta(e_s0_ah_meta),
    .s0_aftb_hit(), .s0_aftb_used(), .s0_aat_used(), .s0_aftb_way(), .s0_aftb_inv_v(), .s0_aftb_inv_way(),
    .fin(), .fin_diff(), .s2_blk_hist(), .s2_ah_self0(e_s2_ah_self0), .s2_ftb1_meta(), .s2_ah_meta(e_s2_ah_meta),
    .s2_bnd_o(), .s2_nslots_o(), .s2_in_rng_o(), .s2_win_o(),
    .s2_slot_off_o(), .s2_slot_ty_o(), .s2_slot_next_o(), .s2_slot_hbits_o(),
    .s2_slot3_ras_op_o(), .s2_slot3_ras_val_o(), .s2_slot3_rvc_o(), .s2_slot_is_bwd_o(),
    .out_pred_dir(), .out_blk_id()
  );

  // ---- Independent Golden Behavioral Model (mirrors trace-model ExBlockTage S1a) ----
  logic [10:0] g_tag [EX_TN][EX_TAGE_SLOTS][EX_TAGE_WAYS][EX_TAGE_SETS];
  logic [2:0]  g_cnt [EX_TN][EX_TAGE_SLOTS][EX_TAGE_WAYS][EX_TAGE_SETS];
  logic [1:0]  g_u   [EX_TN][EX_TAGE_SLOTS][EX_TAGE_WAYS][EX_TAGE_SETS];
  logic [3:0]  g_use_alt [16];
  logic [3:0]  g_lsfr;
  logic [31:0] g_reset_cnt;
  logic [EX_TN-1:0] g_rst_pend;
  logic [EX_TAGE_IDX_W-1:0] g_rst_row;
  logic [EX_TAGE_SLOT_W-1:0] g_rst_sl;
  ex_tage_raw_t g_rd_raw_q;

  typedef struct {
    logic valid;
    logic [2:0] tbl;
    logic [EX_TAGE_SLOT_W-1:0] sl;
    logic [EX_TAGE_IDX_W:0] idx;
    logic [2:0] cnt;
    logic [1:0] u;
  } g_wrb_t;
  g_wrb_t g_wrb [BPU_WRB_N];
  int g_wrb_ptr;

  function automatic logic [63:0] rand64(inout logic [63:0] s);
    s ^= s << 13;
    s ^= s >> 7;
    s ^= s << 17;
    return s;
  endfunction

  function automatic logic g_wrb_lookup(
    input logic [2:0] tbl, input logic [EX_TAGE_SLOT_W-1:0] sl, input logic [EX_TAGE_IDX_W:0] idx,
    output logic [2:0] c_out, output logic [1:0] u_out
  );
    c_out = 3'd0; u_out = 2'd0;
    for (int i = 0; i < BPU_WRB_N; i++) begin
      if (g_wrb[i].valid && g_wrb[i].tbl == tbl && g_wrb[i].sl == sl && g_wrb[i].idx == idx) begin
        c_out = g_wrb[i].cnt;
        u_out = g_wrb[i].u;
        return 1'b1;
      end
    end
    return 1'b0;
  endfunction

  task automatic g_wrb_insert(
    input logic [2:0] tbl, input logic [EX_TAGE_SLOT_W-1:0] sl, input logic [EX_TAGE_IDX_W:0] idx,
    input logic [2:0] c_in, input logic [1:0] u_in
  );
    for (int i = 0; i < BPU_WRB_N; i++) begin
      if (g_wrb[i].valid && g_wrb[i].tbl == tbl && g_wrb[i].sl == sl && g_wrb[i].idx == idx) begin
        g_wrb[i].cnt = c_in;
        g_wrb[i].u   = u_in;
        return;
      end
    end
    g_wrb[g_wrb_ptr] = '{valid: 1'b1, tbl: tbl, sl: sl, idx: idx, cnt: c_in, u: u_in};
    g_wrb_ptr = (g_wrb_ptr + 1) % BPU_WRB_N;
  endtask

  function automatic ah_tage_slot_sel_t golden_select_logical(
    input ex_tage_ix_t ix,
    input ex_tage_raw_t raw,
    input logic path_bit,
    input int logical_k,
    input logic [63:0] ua_vec
  );
    ah_tage_slot_sel_t res;
    int phys_sl, pcpn, altpcpn, prov_w, alt_w;
    logic [EX_TAGE_TAG_W-1:0] tag_xor, tgt_tag;
    ex_tage_slot_raw_t r;
    logic [2:0] pcnt;
    logic is_weak, ulow;
    logic [3:0] ua;

    res     = '0;
    phys_sl = (logical_k & 1) ^ int'(path_bit);
    tag_xor = (logical_k >= 2) ? 11'h400 : 11'h000;
    r       = raw[phys_sl];
    pcpn    = EX_TN;
    altpcpn = EX_TN;
    prov_w  = 0;
    alt_w   = 0;
    for (int t = 0; t < EX_TN; t++) begin
      tgt_tag = ix.tag[t] ^ tag_xor;
      for (int w = 0; w < EX_TAGE_WAYS; w++) begin
        if (r.sup_mask_w[w][t]) continue;
        if (r.tag[t][w] == tgt_tag) begin
          altpcpn = pcpn;
          alt_w   = prov_w;
          pcpn    = t;
          prov_w  = w;
          break;
        end
      end
    end
    pcnt    = (pcpn < EX_TN) ? r.cnt[pcpn][prov_w] : 3'd0;
    is_weak = (pcpn < EX_TN) && ((pcnt == 3'd3) || (pcnt == 3'd4));
    ulow    = (pcpn < EX_TN) && (r.useful[pcpn][prov_w] == 2'd0);
    ua      = ua_vec[{ix.w[5:2], 2'b00} +: 4];

    res.st.pcpn          = 4'(pcpn);
    res.st.prov_dir      = (pcpn < EX_TN) && (pcnt >= 3'd4);
    res.st.alt_is_tagged = (altpcpn < EX_TN);
    res.st.alt_dir       = (altpcpn < EX_TN) && (r.cnt[altpcpn][alt_w] >= 3'd4);
    res.st.use_alt       = (pcpn < EX_TN) && is_weak && ulow && (ua <= FTB_USE_ALT_THR);

    res.meta.pcpn     = 4'(pcpn);
    res.meta.prov_way = (pcpn < EX_TN) ? 1'(prov_w) : 1'b0;
    res.meta.prov_cnt = pcnt;
    res.meta.prov_u   = (pcpn < EX_TN) ? r.useful[pcpn][prov_w] : 2'd0;
    res.meta.useful   = r.useful;
    return res;
  endfunction

  // Golden counters for coverage verification
  longint unsigned cov_rd = 0, cov_hold = 0, cov_upd = 0;
  longint unsigned cov_sup0 = 0, cov_sup1 = 0, cov_other_bk_ok = 0;
  longint unsigned cov_rst_en = 0, cov_rst_fire = 0, cov_wrb_hit = 0;
  longint unsigned cov_slot23_hit = 0, cov_slot01_hit = 0, cov_alloc = 0, cov_dec_u = 0;

  initial begin
    logic [63:0] rng;
    rng = 64'h51a0_e7a9_2026_1226;

    // Reset state
    rst_n = 1'b0; rst_sw_addr = '0;
    rd_en = 1'b0; rd_ix = '0;
    upd_en = 1'b0; upd_ix = '0; upd_sl = 1'b0;
    upd_real_dir = 1'b0; upd_base_ctr = 2'd1; upd_meta_valid = 1'b0; upd_meta = '0;
    e_refetch = 1'b0; e_self0_v = 1'b0; e_s0_base = '0; e_s0_bnd = '0; e_prev_base = '0;
    e_spec_ex_fh = '0; e_ah_a1_raw = '0; e_self0_raw = '0; e_r1 = '0; e_use_alt = '0;

    for (int t = 0; t < EX_TN; t++)
      for (int s = 0; s < EX_TAGE_SLOTS; s++)
        for (int w = 0; w < EX_TAGE_WAYS; w++)
          for (int i = 0; i < EX_TAGE_SETS; i++) begin
            g_tag[t][s][w][i] = '0;
            g_cnt[t][s][w][i] = '0;
            g_u[t][s][w][i]   = '0;
          end
    for (int i = 0; i < 16; i++) g_use_alt[i] = FTB_USE_ALT_INIT;
    g_lsfr = 4'd8; g_reset_cnt = 32'd0; g_rst_pend = '0; g_rst_row = '0; g_rst_sl = 1'b0;
    g_rd_raw_q = '0;
    for (int i = 0; i < BPU_WRB_N; i++) g_wrb[i] = '{default: '0};
    g_wrb_ptr = 0;

    // Reset sweep (BK_DEPTH = 1024 -> sweep 1028 cycles)
    for (int c = 0; c <= (EX_TAGE_SETS / BPU_AH_TAGE_BANKS) + 4; c++) begin
      rst_sw_addr = SRAM_SWEEP_AW'(c);
      @(posedge clk); #1;
    end
    rst_n = 1'b1;

    // ---- TEST 1: 100,000 random cycles on bpu_ftb_ex_tage ----
    for (int cyc = 0; cyc < 100000; cyc++) begin
      logic [63:0] r0, r1, r2, r3;
      logic [EX_TN-1:0] exp_wr_w0, exp_wr_w1, exp_sup0, exp_sup1;
      logic [EX_TN-1:0] wp_mask, wp_alloc, wp_way;
      logic [2:0]       wp_cnt [EX_TN];
      logic [1:0]       wp_u   [EX_TN];
      logic             g_pdir, g_weak, g_prov_wr, g_do_alloc, g_do_dec_u;
      int               g_pcpn, g_pw, g_chosen;
      logic [EX_TN-1:0] g_rst_pend_eff, g_rst_fire;
      logic [EX_TAGE_IDX_W-1:0] g_rst_row_eff;
      logic [EX_TAGE_SLOT_W-1:0] g_rst_sl_eff;
      logic [EX_TN*BPU_AH_TAGE_BANKS-1:0] g_busy_w0, g_busy_w1, g_busy_any;
      ex_tage_raw_t g_next_raw;

      r0 = rand64(rng); r1 = rand64(rng); r2 = rand64(rng); r3 = rand64(rng);

      // Drive read inputs (75% active read, 25% stall for HOLD_RD0 check; hot set bias 60%)
      rd_en = (r0[1:0] != 2'b00);
      rd_ix = '0;
      rd_ix.w = r1[31:0];
      for (int t = 0; t < EX_TN; t++) begin
        logic [63:0] rt;
        rt = rand64(rng);
        rd_ix.idx[t]  = r0[2] ? {8'd0, rt[2:0]} : rt[10:0];
        rd_ix.idx1[t] = r0[2] ? {8'd0, rt[5:3]} : rt[21:11];
        rd_ix.tag[t]  = r0[3] ? {rt[32], 7'd0, rt[24:22]} : rt[32:22];
      end

      // Drive update inputs (75% active commit write; logical slot 0..3 folded to phys_sl + tag MSB flip)
      upd_en         = (r0[5:4] != 2'b00);
      upd_real_dir   = r0[6];
      upd_base_ctr   = r0[8:7];
      upd_meta_valid = (r0[10:9] != 2'b00);
      begin
        int log_sl;
        logic pb;
        log_sl = int'(r0[12:11]);
        pb     = r0[13];
        upd_sl = (1'(log_sl & 1)) ^ pb;
        upd_ix = '0;
        upd_ix.w = r2[31:0];
        for (int t = 0; t < EX_TN; t++) begin
          logic [63:0] ru;
          ru = rand64(rng);
          upd_ix.idx[t]  = r0[14] ? {8'd0, ru[2:0]} : ru[10:0];
          upd_ix.idx1[t] = r0[14] ? {8'd0, ru[5:3]} : ru[21:11];
          upd_ix.tag[t]  = (r0[15] ? {ru[32], 7'd0, ru[24:22]} : ru[32:22]) ^ ((log_sl >= 2) ? 11'h400 : 11'h000);
        end
      end
      upd_meta = '0;
      upd_meta.pcpn     = (r3[2:0] < 3'd6) ? {1'b0, r3[2:0]} : 4'(EX_TN);
      upd_meta.prov_way = r3[3];
      upd_meta.pred     = r3[4];
      upd_meta.alt      = r3[5];
      upd_meta.base_cnt = r3[7:6];
      upd_meta.prov_cnt = r3[10:8];
      upd_meta.prov_u   = r3[12:11];
      for (int t = 0; t < EX_TN; t++)
        for (int w = 0; w < EX_TAGE_WAYS; w++)
          upd_meta.useful[t][w] = r3[13 + (t * 2 + w) * 2 +: 2];

      #1; // Let combinational write masks & arbitration settle

      // ---- Compute Golden commit plan (before posedge) ----
      wp_mask  = '0; wp_alloc = '0; wp_way = '0;
      for (int t = 0; t < EX_TN; t++) begin wp_cnt[t] = '0; wp_u[t] = '0; end
      g_pdir = 1'b0; g_weak = 1'b0; g_prov_wr = 1'b0; g_do_alloc = 1'b0; g_do_dec_u = 1'b0;
      g_pcpn = upd_meta_valid ? int'(upd_meta.pcpn) : EX_TN;
      g_pw   = (upd_meta_valid && g_pcpn < EX_TN) ? int'(upd_meta.prov_way) : 0;
      g_chosen = 0;

      if (upd_en) begin
        logic [2:0] c, nc, dummy_c;
        logic [1:0] u, nu;
        logic alt, pred;
        int start_t, nf;
        int free_t [EX_TN];
        int free_w_a [EX_TN];
        logic [1:0] u_eff [EX_TN][EX_TAGE_WAYS];

        alt  = upd_meta_valid ? upd_meta.alt : upd_base_ctr[1];
        pred = upd_meta_valid ? upd_meta.pred : upd_base_ctr[1];
        c    = upd_meta_valid ? upd_meta.prov_cnt : {1'b0, upd_base_ctr};
        u    = upd_meta_valid ? upd_meta.prov_u : 2'd0;
        if (g_pcpn < EX_TN) begin
          logic [EX_TAGE_IDX_W-1:0] pi;
          logic [2:0] wc; logic [1:0] wu;
          pi = (g_pw == 1) ? upd_ix.idx1[g_pcpn] : upd_ix.idx[g_pcpn];
          if (g_wrb_lookup(3'(g_pcpn), upd_sl, {pi, 1'(g_pw)}, wc, wu)) begin
            c = wc; u = wu; cov_wrb_hit++;
          end
          g_pdir = (c >= 3'd4);
          g_weak = (c == 3'd3) || (c == 3'd4);
          nc = upd_real_dir ? ((c < 3'd7) ? (c + 3'd1) : 3'd7) : ((c > 3'd0) ? (c - 3'd1) : 3'd0);
          nu = (g_pdir != alt)
               ? ((g_pdir == upd_real_dir) ? ((u < 2'd3) ? (u + 2'd1) : 2'd3) : ((u > 2'd0) ? (u - 2'd1) : 2'd0))
               : u;
          if (nc != c || nu != u) begin
            g_prov_wr         = 1'b1;
            wp_mask[g_pcpn]   = 1'b1;
            wp_way[g_pcpn]    = 1'(g_pw);
            wp_cnt[g_pcpn]    = nc;
            wp_u[g_pcpn]      = nu;
          end
        end

        if (!upd_meta_valid || (pred != upd_real_dir)) begin
          nf = 0;
          start_t = (g_pcpn == EX_TN) ? 0 : (g_pcpn + 1);
          for (int t = start_t; t < EX_TN; t++) begin
            int cand_w, nzero;
            cand_w = -1;
            nzero  = 0;
            for (int w = 0; w < EX_TAGE_WAYS; w++) begin
              logic [EX_TAGE_IDX_W-1:0] ti;
              logic [1:0] ut, wu;
              ti = (w == 1) ? upd_ix.idx1[t] : upd_ix.idx[t];
              ut = upd_meta_valid ? upd_meta.useful[t][w] : 2'd0;
              if (g_wrb_lookup(3'(t), upd_sl, {ti, 1'(w)}, dummy_c, wu)) begin
                ut = wu; cov_wrb_hit++;
              end
              u_eff[t][w] = ut;
              if (ut == 2'd0) begin
                nzero++;
                if (cand_w < 0) cand_w = w;
              end
            end
            if (nzero > 0) begin
              if (nzero == 2) cand_w = int'(g_lsfr[0]);
              free_t[nf]   = t;
              free_w_a[nf] = cand_w;
              nf++;
            end
          end
          if (nf > 0) begin
            int pick;
            g_do_alloc = 1'b1;
            pick = (nf > 1 && (g_lsfr[1:0] == 2'b00)) ? 1 : 0;
            g_chosen = free_t[pick];
            wp_mask[g_chosen]  = 1'b1;
            wp_alloc[g_chosen] = 1'b1;
            wp_way[g_chosen]   = 1'(free_w_a[pick]);
            wp_cnt[g_chosen]   = upd_real_dir ? 3'd4 : 3'd3;
            wp_u[g_chosen]     = 2'd0;
            cov_alloc++;
          end else begin
            g_do_dec_u = 1'b1;
            cov_dec_u++;
            for (int t = start_t; t < EX_TN; t++) begin
              int dw;
              dw = (u_eff[t][1] < u_eff[t][0]) ? 1 : 0;
              if (u_eff[t][dw] == 2'd0) dw = 1 - dw;
              if (u_eff[t][dw] > 2'd0) begin
                wp_mask[t] = 1'b1;
                wp_way[t]  = 1'(dw);
                wp_u[t]    = u_eff[t][dw] - 2'd1;
              end
            end
          end
        end
      end

      exp_wr_w0 = wp_mask & ~wp_way;
      exp_wr_w1 = wp_mask &  wp_way;

      if (tbl_wr_mask_w0 !== exp_wr_w0 || tbl_wr_mask_w1 !== exp_wr_w1) begin
        $display("FAIL [wr_mask] cyc=%0d got_w0=%0b exp_w0=%0b got_w1=%0b exp_w1=%0b",
                 cyc, tbl_wr_mask_w0, exp_wr_w0, tbl_wr_mask_w1, exp_wr_w1);
        $fatal(1, "s1a_extage_eq wr_mask mismatch");
      end

      // Golden 2-Bank per-way Write-Wins arbitration
      g_busy_w0 = '0; g_busy_w1 = '0;
      for (int t = 0; t < EX_TN; t++) begin
        if (exp_wr_w0[t]) g_busy_w0[t * BPU_AH_TAGE_BANKS + int'(upd_ix.idx[t][BK_W-1:0])]  = 1'b1;
        if (exp_wr_w1[t]) g_busy_w1[t * BPU_AH_TAGE_BANKS + int'(upd_ix.idx1[t][BK_W-1:0])] = 1'b1;
      end
      exp_sup0 = '0; exp_sup1 = '0;
      if (rd_en) begin
        cov_rd++;
        for (int t = 0; t < EX_TN; t++) begin
          int b0, b1;
          b0 = int'(rd_ix.idx[t][BK_W-1:0]);
          b1 = int'(rd_ix.idx1[t][BK_W-1:0]);
          if (g_busy_w0[t * BPU_AH_TAGE_BANKS + b0]) begin exp_sup0[t] = 1'b1; cov_sup0++; end
          else begin
            if (exp_wr_w0[t]) cov_other_bk_ok++;
            g_busy_w0[t * BPU_AH_TAGE_BANKS + b0] = 1'b1;
          end
          if (g_busy_w1[t * BPU_AH_TAGE_BANKS + b1]) begin exp_sup1[t] = 1'b1; cov_sup1++; end
          else begin
            if (exp_wr_w1[t]) cov_other_bk_ok++;
            g_busy_w1[t * BPU_AH_TAGE_BANKS + b1] = 1'b1;
          end
        end
      end else begin
        cov_hold++;
      end
      g_busy_any = g_busy_w0 | g_busy_w1;

      // Golden read result BEFORE writes take effect (synchronous 1RW SRAM read sees pre-posedge contents!)
      g_next_raw = g_rd_raw_q;
      if (rd_en) begin
        for (int s = 0; s < EX_TAGE_SLOTS; s++) begin
          g_next_raw[s].sup_mask_w[0] = exp_sup0;
          g_next_raw[s].sup_mask_w[1] = exp_sup1;
          for (int t = 0; t < EX_TN; t++) begin
            if (exp_sup0[t]) begin
              g_next_raw[s].tag[t][0]    = '0;
              g_next_raw[s].cnt[t][0]    = 3'd0;
              g_next_raw[s].useful[t][0] = 2'd1;
            end else begin
              g_next_raw[s].tag[t][0]    = g_tag[t][s][0][rd_ix.idx[t]];
              g_next_raw[s].cnt[t][0]    = g_cnt[t][s][0][rd_ix.idx[t]];
              g_next_raw[s].useful[t][0] = g_u[t][s][0][rd_ix.idx[t]];
            end
            if (exp_sup1[t]) begin
              g_next_raw[s].tag[t][1]    = '0;
              g_next_raw[s].cnt[t][1]    = 3'd0;
              g_next_raw[s].useful[t][1] = 2'd1;
            end else begin
              g_next_raw[s].tag[t][1]    = g_tag[t][s][1][rd_ix.idx1[t]];
              g_next_raw[s].cnt[t][1]    = g_cnt[t][s][1][rd_ix.idx1[t]];
              g_next_raw[s].useful[t][1] = g_u[t][s][1][rd_ix.idx1[t]];
            end
          end
        end
      end

      // Clock edge!
      @(posedge clk); #1;

      // Golden sequential updates
      g_rd_raw_q = g_next_raw;

      // Deferred periodic uhi reset
      begin
        logic [31:0] rcnt_d;
        logic rst_en_g;
        rcnt_d   = upd_en ? (g_reset_cnt + 32'd1) : g_reset_cnt;
        rst_en_g = upd_en && (rcnt_d[EX_TAGE_URST-1:0] == '0);
        if (rst_en_g) cov_rst_en++;
        g_rst_pend_eff = rst_en_g ? {EX_TN{1'b1}} : g_rst_pend;
        g_rst_row_eff  = rst_en_g ? rcnt_d[EX_TAGE_URST +: EX_TAGE_IDX_W] : g_rst_row;
        g_rst_sl_eff   = rst_en_g ? upd_sl : g_rst_sl;
        g_reset_cnt    = rcnt_d;
      end

      // Apply commit writes to golden SRAM + WRBypass + use_alt + LFSR
      if (upd_en) begin
        logic [3:0] lf_n;
        cov_upd++;
        if (g_pcpn < EX_TN && g_weak && (g_pdir != (upd_meta_valid ? upd_meta.alt : upd_base_ctr[1]))) begin
          int uai;
          uai = int'(upd_ix.w[5:2]);
          if ((upd_meta_valid ? upd_meta.alt : upd_base_ctr[1]) == upd_real_dir) begin
            if (g_use_alt[uai] > 4'd0)  g_use_alt[uai] = g_use_alt[uai] - 4'd1;
          end else begin
            if (g_use_alt[uai] < 4'd15) g_use_alt[uai] = g_use_alt[uai] + 4'd1;
          end
        end
        lf_n   = {g_lsfr[2:0], g_lsfr[3] ^ g_lsfr[2]};
        g_lsfr = (lf_n == 4'd0) ? 4'd1 : lf_n;

        // WRBypass update order: provider first, then alloc (exact match to BpuExTage::apply_plan)
        if (g_prov_wr) begin
          logic [EX_TAGE_IDX_W-1:0] pi;
          pi = (g_pw == 1) ? upd_ix.idx1[g_pcpn] : upd_ix.idx[g_pcpn];
          g_wrb_insert(3'(g_pcpn), upd_sl, {pi, 1'(g_pw)}, wp_cnt[g_pcpn], wp_u[g_pcpn]);
        end
        if (g_do_alloc) begin
          logic [EX_TAGE_IDX_W-1:0] ci;
          ci = wp_way[g_chosen] ? upd_ix.idx1[g_chosen] : upd_ix.idx[g_chosen];
          g_wrb_insert(3'(g_chosen), upd_sl, {ci, wp_way[g_chosen]}, wp_cnt[g_chosen], wp_u[g_chosen]);
        end

        for (int t = 0; t < EX_TN; t++) begin
          if (!wp_mask[t]) continue;
          begin
            int tw;
            logic [EX_TAGE_IDX_W-1:0] ti;
            tw = int'(wp_way[t]);
            ti = (tw == 1) ? upd_ix.idx1[t] : upd_ix.idx[t];
            if (wp_alloc[t]) begin
              g_tag[t][upd_sl][tw][ti] = upd_ix.tag[t];
              g_cnt[t][upd_sl][tw][ti] = wp_cnt[t];
              g_u[t][upd_sl][tw][ti]   = wp_u[t];
            end else if (g_prov_wr && (t == g_pcpn)) begin
              g_cnt[t][upd_sl][tw][ti] = wp_cnt[t];
              g_u[t][upd_sl][tw][ti]   = wp_u[t];
            end else begin
              g_u[t][upd_sl][tw][ti]   = wp_u[t];
            end
          end
        end
      end

      // Apply deferred uhi reset to free banks (bank-disjoint from reads and writes)
      g_rst_fire = '0;
      for (int t = 0; t < EX_TN; t++) begin
        if (g_rst_pend_eff[t] && !g_busy_any[t * BPU_AH_TAGE_BANKS + int'(g_rst_row_eff[BK_W-1:0])]) begin
          g_rst_fire[t] = 1'b1;
          cov_rst_fire++;
          for (int w = 0; w < EX_TAGE_WAYS; w++)
            g_u[t][g_rst_sl_eff][w][g_rst_row_eff] &= 2'b01;
        end
      end
      g_rst_pend = g_rst_pend_eff & ~g_rst_fire;
      g_rst_row  = g_rst_row_eff;
      g_rst_sl   = g_rst_sl_eff;

      // ---- Compare DUT vs Golden ----
      if (rd_raw !== g_rd_raw_q) begin
        $display("FAIL [rd_raw] cyc=%0d rd_en=%0b", cyc, rd_en);
        for (int s = 0; s < EX_TAGE_SLOTS; s++)
          for (int t = 0; t < EX_TN; t++)
            for (int w = 0; w < EX_TAGE_WAYS; w++)
              if (rd_raw[s].tag[t][w] !== g_rd_raw_q[s].tag[t][w] ||
                  rd_raw[s].cnt[t][w] !== g_rd_raw_q[s].cnt[t][w] ||
                  rd_raw[s].useful[t][w] !== g_rd_raw_q[s].useful[t][w] ||
                  rd_raw[s].sup_mask_w[w][t] !== g_rd_raw_q[s].sup_mask_w[w][t])
                $display("  s=%0d t=%0d w=%0d got={sup=%0b tag=%0h cnt=%0d u=%0d} exp={sup=%0b tag=%0h cnt=%0d u=%0d}",
                         s, t, w,
                         rd_raw[s].sup_mask_w[w][t], rd_raw[s].tag[t][w], rd_raw[s].cnt[t][w], rd_raw[s].useful[t][w],
                         g_rd_raw_q[s].sup_mask_w[w][t], g_rd_raw_q[s].tag[t][w], g_rd_raw_q[s].cnt[t][w], g_rd_raw_q[s].useful[t][w]);
        $fatal(1, "s1a_extage_eq rd_raw mismatch");
      end
      begin
        logic [63:0] g_ua_flat;
        for (int i = 0; i < 16; i++) g_ua_flat[i*4 +: 4] = g_use_alt[i];
        if (use_alt_o !== g_ua_flat) begin
          $display("FAIL [use_alt] cyc=%0d got=%0h exp=%0h", cyc, use_alt_o, g_ua_flat);
          $fatal(1, "s1a_extage_eq use_alt mismatch");
        end
      end

      // Also verify ah_ex_tage_select_slot for all 4 logical slots (path_bit=0 and 1)
      if ((cyc & 3) == 0) begin
        for (int pb = 0; pb < 2; pb++) begin
          for (int k = 0; k < FTB_SLOTS; k++) begin
            ah_tage_slot_sel_t dut_sel, g_sel;
            logic [EX_TAGE_SLOT_W-1:0] psl;
            psl     = (((k & 1) != 0) ? 1'b1 : 1'b0) ^ 1'(pb);
            dut_sel = ah_ex_tage_select_slot(rd_ix, rd_raw[psl], use_alt_o, (k >= 2) ? 1'b1 : 1'b0);
            g_sel   = golden_select_logical(rd_ix, g_rd_raw_q, 1'(pb), k, use_alt_o);
            if (dut_sel !== g_sel) begin
              $display("FAIL [select] cyc=%0d pb=%0d k=%0d got=%0h exp=%0h", cyc, pb, k, dut_sel, g_sel);
              $fatal(1, "s1a_extage_eq select mismatch");
            end
            if (dut_sel.st.pcpn < 4'(EX_TN)) begin
              if (k >= 2) cov_slot23_hit++;
              else        cov_slot01_hit++;
            end
          end
        end
      end
    end

    $display("PASS [1/2] bpu_ftb_ex_tage 100,000 random cycles (Folded 2-Slot + 2-Bank WW 1RW + SVA)");
    $display("COV rd=%0d hold=%0d upd=%0d sup0=%0d sup1=%0d other_bk_ok=%0d wrb_hit=%0d alloc=%0d dec_u=%0d rst_en=%0d rst_fire=%0d s01_hit=%0d s23_hit=%0d",
             cov_rd, cov_hold, cov_upd, cov_sup0, cov_sup1, cov_other_bk_ok,
             cov_wrb_hit, cov_alloc, cov_dec_u, cov_rst_en, cov_rst_fire, cov_slot01_hit, cov_slot23_hit);

    if (cov_sup0 < 100 || cov_sup1 < 100 || cov_other_bk_ok < 100 ||
        cov_rst_fire < 50 || cov_wrb_hit < 100 || cov_slot23_hit < 100 || cov_slot01_hit < 100) begin
      $display("FAIL [coverage] insufficient stress coverage!");
      $fatal(1, "s1a_extage_eq coverage too low");
    end

    // ---- TEST 2: 20,000 random vectors on bpu_eval S0 & S2 self0 Folded 2-Slot ----
    for (int v = 0; v < 20000; v++) begin
      logic [63:0] r0, r1, r2;
      ex_tage_ix_t s0_ix, sf_ix;
      r0 = rand64(rng); r1 = rand64(rng); r2 = rand64(rng);

      e_refetch   = (r0[3:0] == 4'd0);
      e_s0_base   = {26'd0, r1[37:1], 1'b0};
      e_s0_bnd    = block_bnd(e_s0_base);
      e_prev_base = {26'd0, r2[37:1], 1'b0};
      e_use_alt   = rand64(rng);
      for (int k = 0; k < EX_FH_K; k++)
        for (int t = 0; t < EX_TN; t++) begin
          logic [63:0] rf;
          rf = rand64(rng);
          e_spec_ex_fh[k][t] = rf[11:0];
        end

      e_ah_a1_raw            = '0;
      e_ah_a1_raw.valid      = r0[4];
      e_ah_a1_raw.aftb_valid = 1'b1;
      e_ah_a1_raw.key_base = r1[55:18];
      e_ah_a1_raw.path_bit = r0[5];
      for (int t = 0; t < EX_TN; t++) e_ah_a1_raw.key_ex_fh[t] = r2[11:0] ^ 12'(t * 37);

      s0_ix = make_ah_ex_tage_index(sv39_unpack(e_ah_a1_raw.key_base), e_s0_base,
                                    e_ah_a1_raw.key_ex_fh, e_spec_ex_fh, e_prev_base, 1'b0);

      for (int s = 0; s < EX_TAGE_SLOTS; s++) begin
        logic [63:0] rs;
        rs = rand64(rng);
        e_ah_a1_raw.raw.ex_tage_raw[s].sup_mask_w[0] = rs[5:0];
        e_ah_a1_raw.raw.ex_tage_raw[s].sup_mask_w[1] = rs[11:6];
        for (int t = 0; t < EX_TN; t++)
          for (int w = 0; w < EX_TAGE_WAYS; w++) begin
            logic [63:0] rt;
            rt = rand64(rng);
            // Force hits on BOTH non-inverted (slots 0/1) and MSB-inverted (slots 2/3) tags!
            if (rt[1:0] == 2'b00)      e_ah_a1_raw.raw.ex_tage_raw[s].tag[t][w] = s0_ix.tag[t];
            else if (rt[1:0] == 2'b01) e_ah_a1_raw.raw.ex_tage_raw[s].tag[t][w] = s0_ix.tag[t] ^ 11'h400;
            else                       e_ah_a1_raw.raw.ex_tage_raw[s].tag[t][w] = rt[12:2];
            e_ah_a1_raw.raw.ex_tage_raw[s].cnt[t][w]    = rt[15:13];
            e_ah_a1_raw.raw.ex_tage_raw[s].useful[t][w] = rt[17:16];
          end
      end

      // Also drive S2 self0 path
      e_r1 = '0;
      e_r1.valid   = 1'b1;
      e_r1.ah_v    = r0[6];
      e_r1.base    = {26'd0, r2[49:13], 1'b0};
      e_r1.ck.h.ex_fh = e_spec_ex_fh;
      e_self0_v    = r0[7];
      sf_ix = make_ah_ex_tage_index(e_r1.base, e_r1.base, e_r1.ck.h.ex_fh[0], e_r1.ck.h.ex_fh, '0, 1'b1);
      e_self0_raw = '0;
      for (int s = 0; s < EX_TAGE_SLOTS; s++) begin
        logic [63:0] rs;
        rs = rand64(rng);
        e_self0_raw.ex_tage_raw[s].sup_mask_w[0] = rs[5:0];
        e_self0_raw.ex_tage_raw[s].sup_mask_w[1] = rs[11:6];
        for (int t = 0; t < EX_TN; t++)
          for (int w = 0; w < EX_TAGE_WAYS; w++) begin
            logic [63:0] rt;
            rt = rand64(rng);
            if (rt[1:0] == 2'b00)      e_self0_raw.ex_tage_raw[s].tag[t][w] = sf_ix.tag[t];
            else if (rt[1:0] == 2'b01) e_self0_raw.ex_tage_raw[s].tag[t][w] = sf_ix.tag[t] ^ 11'h400;
            else                       e_self0_raw.ex_tage_raw[s].tag[t][w] = rt[12:2];
            e_self0_raw.ex_tage_raw[s].cnt[t][w]    = rt[15:13];
            e_self0_raw.ex_tage_raw[s].useful[t][w] = rt[17:16];
          end
      end

      #1;
      if (e_ah_src_v) begin
        for (int k = 0; k < FTB_SLOTS; k++) begin
          ah_tage_slot_sel_t g_sel;
          g_sel = golden_select_logical(s0_ix, e_ah_a1_raw.raw.ex_tage_raw, e_ah_a1_raw.path_bit, k, e_use_alt);
          if (e_s0_ah_dir_itt.s[k] !== g_sel.st || e_s0_ah_meta.ex_tage[k] !== g_sel.meta) begin
            $display("FAIL [bpu_eval S0] v=%0d pb=%0b k=%0d", v, e_ah_a1_raw.path_bit, k);
            $fatal(1, "s1a_extage_eq bpu_eval S0 mismatch");
          end
        end
      end
      if (e_s2_ah_self0) begin
        for (int k = 0; k < FTB_SLOTS; k++) begin
          ah_tage_slot_sel_t g_sel;
          g_sel = golden_select_logical(sf_ix, e_self0_raw.ex_tage_raw, 1'b0, k, e_use_alt);
          if (e_s2_ah_meta.ex_tage[k] !== g_sel.meta) begin
            $display("FAIL [bpu_eval self0] v=%0d k=%0d", v, k);
            $fatal(1, "s1a_extage_eq bpu_eval self0 mismatch");
          end
        end
      end
    end
    $display("PASS [2/2] bpu_eval S0 & S2 self0 20,000 random vectors (Folded 2-Slot tag MSB XOR)");
    $display("ALL s1a_extage_eq CHECKS PASSED");
    $finish(0);
  end
endmodule
`default_nettype wire
