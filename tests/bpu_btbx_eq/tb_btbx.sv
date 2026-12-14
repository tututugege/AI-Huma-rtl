// Directed + randomized equivalence & boundary suite for standalone BTB-X (btbx_8k_u256_opt):
//   1. Algebraic fold3 vs golden hsym_of (100,000 cases incl. +-4KB off12 carry & Sv39 sign-ext boundaries)
//   2. bpu_ftb_tab: FarHi-16 full-pool RR eviction, hit reuse, rst_n clear, off12 boundaries,
//      block-level carried invariant, slot-3 conditional rescue & stale alias clear, 2-cycle clr FSM
//   3. bpu_uftb: 10,000-cycle lockstep W0/C0 pre-decode, W1/C1->W0 bypass, W1 vs C1 same-way priority, rst_n
//   4. bpu_eval: S0/S2 off12 cond slots + FarHi-16 tail BR_CALL + carried + direct slot-3 RAS + Cut A2 fin_diff
`default_nettype none

module tb_btbx import ttg_cfg_pkg::*; import bpu_pkg::*; import bpu_stage_pkg::*; import bpu_types_pkg::*;
  import ttg_sram_pkg::*; #(
  parameter bit FAULT_INJ = 1'b0,
  parameter int N_FOLD    = 100000,
  parameter int N_UFTB    = 10000
);

  logic clk = 1'b0;
  always #5 clk = ~clk;

  logic                     rst_n;
  logic [SRAM_SWEEP_AW-1:0] rst_sw_addr;

  // ---- DUT 1: bpu_ftb_tab (4-bank 2048x4 + FarHi-16) ----
  logic                    t_rd_en, t_rd_hit, t_upd_en, t_upd_meta_hit;
  logic [XLEN_BITS-1:0]    t_rd_base, t_rd_cmp_base, t_upd_base;
  logic [1:0]              t_rd_way, t_upd_meta_way;
  ftb_ent_t                t_rd_ent, t_upd_meta_ent, t_upd_new_ent;
  far_hi_state_t           t_far_hi;
  ftb_br_upd_t             t_upd_br;
  logic [BPU_FTB1_BANKS-1:0] t_rd_bank_mask;
  logic                    t_upd_sl_v, t_upd_any_v;
  logic [FTB_SLOT_W-1:0]   t_upd_sl_idx;
  logic [1:0]              t_upd_sl_ctr;
  logic                    t_clr_en;
  logic [XLEN_BITS-1:0]    t_clr_base, t_clr_pc;

  bpu_ftb_tab u_tab (
    .clk, .rst_n, .rst_sw_addr,
    .rd_en(t_rd_en), .rd_base(t_rd_base), .rd_cmp_base(t_rd_cmp_base),
    .rd_hit(t_rd_hit), .rd_way(t_rd_way), .rd_ent(t_rd_ent),
    .far_hi_o(t_far_hi),
    .upd_en(t_upd_en), .upd_base(t_upd_base), .upd_br(t_upd_br),
    .upd_meta_hit(t_upd_meta_hit), .upd_meta_way(t_upd_meta_way), .upd_meta_ent(t_upd_meta_ent),
    .rd_bank_mask(t_rd_bank_mask),
    .upd_slot_valid(t_upd_sl_v), .upd_slot_idx(t_upd_sl_idx), .upd_slot_ctr(t_upd_sl_ctr),
    .upd_any_v(t_upd_any_v), .upd_new_ent_o(t_upd_new_ent),
    .clr_en(t_clr_en), .clr_base(t_clr_base), .clr_pc(t_clr_pc)
  );

  // ---- DUT 2: bpu_uftb (64x4 W0/C0 pre-decoded) ----
  localparam int U_W18 = FTB_S0_TAG_W + $clog2(FTB_S0_SETS);
  logic [U_W18-1:0] u_rd_w18, u_wr_w18, u_clr_w18;
  logic             u_rd_hit, u_wr_en, u_wr_has_taken, u_clr_en;
  btbx_pay_t        u_rd_pay, u_wr_pay;
  logic [3:0]       u_clr_off;

  bpu_uftb u_uftb (
    .clk, .rst_n,
    .rd_w18(u_rd_w18), .rd_hit(u_rd_hit), .rd_pay(u_rd_pay),
    .wr_en(u_wr_en), .wr_w18(u_wr_w18), .wr_pay(u_wr_pay), .wr_has_taken(u_wr_has_taken),
    .clr_en(u_clr_en), .clr_w18(u_clr_w18), .clr_off(u_clr_off)
  );

  // ---- DUT 3: bpu_eval (S0/S2 BTB-X fold3 + FarHi-16 + carried + direct slot-3 RAS + Cut A2 fin_diff) ----
  logic                    e_refetch, e_s0_ras_ne, e_ftb0_hit, e_self0_v, e_s2_ftb_hit;
  logic [XLEN_BITS-1:0]    e_s0_base, e_s0_bnd, e_prev_base, e_s0_ras_top;
  ex_fh_t                  e_spec_ex_fh;
  ftb_ah_pipe_t            e_ah_a1_raw;
  btbx_pay_t               e_ftb0_pay;
  far_hi_state_t           e_far_hi;
  logic [63:0]             e_ah_use_alt;
  blk_t                    e_r1;
  ah_pred_meta_t           e_r1_ah_meta, e_s0_ah_meta, e_s2_ah_meta;
  ftb_ah_raw_t             e_self0_raw;
  logic [1:0]              e_s2_ftb_way;
  ftb_ent_t                e_s2_ftb_ent;
  logic [FTB_BLK_ID_W-1:0] e_blk_seq, e_out_blk_id;
  logic                    e_ah_src_v, e_ah_hit, e_fin_diff, e_s2_ah_self0;
  ah_dir_itt_t             e_s0_ah_dir_itt;
  pred_t                   e_g0, e_fin;
  ftb1_lookup_meta_t       e_s2_ftb1_meta;
  logic [NLANE-1:0]        e_out_pred_dir, e_out_alt_pred;
  logic [PCPN_W-1:0]       e_out_pcpn [NLANE];

  bpu_eval u_eval (
    .refetch(e_refetch),
    .s0_base(e_s0_base), .s0_bnd(e_s0_bnd), .spec_ex_fh(e_spec_ex_fh), .prev_base_q(e_prev_base),
    .s0_ras_nonempty(e_s0_ras_ne), .s0_ras_top(e_s0_ras_top),
    .ah_a1_raw_q(e_ah_a1_raw), .ftb0_hit(e_ftb0_hit), .ftb0_pay(e_ftb0_pay), .far_hi(e_far_hi), .ah_use_alt(e_ah_use_alt),
    .r1_q(e_r1), .r1_ah_meta_q(e_r1_ah_meta), .self0_v_q(e_self0_v), .self0_raw_q(e_self0_raw),
    .s2_ftb_hit(e_s2_ftb_hit), .s2_ftb_way(e_s2_ftb_way), .s2_ftb_ent(e_s2_ftb_ent), .blk_seq_q(e_blk_seq),
    .ah_src_v(e_ah_src_v), .ah_hit(e_ah_hit), .s0_ah_dir_itt(e_s0_ah_dir_itt), .g0(e_g0), .s0_ah_meta(e_s0_ah_meta),
    .fin(e_fin), .fin_diff(e_fin_diff), .s2_ah_self0(e_s2_ah_self0), .s2_ftb1_meta(e_s2_ftb1_meta), .s2_ah_meta(e_s2_ah_meta),
    .out_pred_dir(e_out_pred_dir), .out_alt_pred(e_out_alt_pred), .out_pcpn(e_out_pcpn), .out_blk_id(e_out_blk_id)
  );

  // ---- Golden uFTB behavioral reference (mirrors BPU_pipe.h W0/C0 -> W1/C1) ----
  logic [FTB_S0_SETS-1:0][FTB_S0_WAYS-1:0]                   g_v;
  logic [FTB_S0_SETS-1:0][FTB_S0_WAYS-1:0][FTB_S0_TAG_W-1:0] g_tg;
  btbx_pay_t                                                  g_pay [FTB_S0_SETS * FTB_S0_WAYS];
  logic [FTB_S0_SETS-1:0][2:0]                               g_plru;
  logic        gw_fire; logic [5:0] gw_set; logic [3:0] gw_woh; logic [11:0] gw_tg; btbx_pay_t gw_pay; logic [2:0] gw_plru;
  logic        gc_fire; logic [5:0] gc_set; logic [3:0] gc_woh; logic [3:0] gc_smask; logic gc_kway, gc_kcar;

  function automatic logic [63:0] sv39_canon(input logic [63:0] a);
    return sv39_unpack(sv39_pack(a));
  endfunction

  task automatic do_reset();
    rst_n = 1'b0;
    rst_sw_addr = '0;
    t_rd_en = 0; t_rd_base = '0; t_rd_cmp_base = '0;
    t_upd_en = 0; t_upd_base = '0; t_upd_br = '0;
    t_upd_meta_hit = 0; t_upd_meta_way = '0; t_upd_meta_ent = '0; t_rd_bank_mask = '0;
    t_clr_en = 0; t_clr_base = '0; t_clr_pc = '0;
    u_rd_w18 = '0; u_wr_en = 0; u_wr_w18 = '0; u_wr_pay = '0; u_wr_has_taken = 0;
    u_clr_en = 0; u_clr_w18 = '0; u_clr_off = '0;
    e_refetch = 0; e_s0_ras_ne = 0; e_ftb0_hit = 0; e_self0_v = 0; e_s2_ftb_hit = 0;
    e_s0_base = '0; e_s0_bnd = '0; e_prev_base = '0; e_s0_ras_top = '0;
    e_spec_ex_fh = '0; e_ah_a1_raw = '0; e_ftb0_pay = '0; e_far_hi = '0; e_ah_use_alt = '0;
    e_r1 = '0; e_r1_ah_meta = '0; e_self0_raw = '0; e_s2_ftb_way = '0; e_s2_ftb_ent = '0; e_blk_seq = '0;
    g_v = '0; g_tg = '0; g_plru = '0;
    for (int i = 0; i < FTB_S0_SETS * FTB_S0_WAYS; i++) g_pay[i] = '0;
    gw_fire = 0; gc_fire = 0;
    for (int c = 0; c < 600; c++) begin
      rst_sw_addr = SRAM_SWEEP_AW'(c);
      @(posedge clk); #1;
    end
    rst_n = 1'b1;
    @(posedge clk); #1;
  endtask

  task automatic fail_msg(input string msg);
    $display("FAIL tb_btbx: %s", msg);
    $fatal(1);
  endtask

  task automatic step_uftb_golden(
    input logic wr_en, input logic [17:0] wr_w18, input btbx_pay_t wr_pay, input logic wr_tk,
    input logic clr_en, input logic [17:0] clr_w18, input logic [3:0] clr_off
  );
    logic [5:0] ws, cs;
    logic [11:0] wtg, ctg;
    logic [3:0] vc; logic [3:0][11:0] tc; logic [2:0] pb, pn;
    logic [1:0] vic, sw, cw;
    logic hf, invf, anyv, hoff0, cf, arem;
    logic [3:0] sm;
    btbx_pay_t wp;
    logic nwf, ncf, nkw, nkc; logic [5:0] nws, ncs; logic [3:0] nww, ncw, nsm; logic [11:0] nwt; btbx_pay_t nwp; logic [2:0] npl;

    ws = wr_w18[5:0] ^ wr_w18[11:6]; wtg = wr_w18[17:6];
    cs = clr_w18[5:0] ^ clr_w18[11:6]; ctg = clr_w18[17:6];
    vc = g_v[ws]; tc = g_tg[ws]; pb = g_plru[ws];
    if (gc_fire && gc_kway && gc_set == ws) vc = vc & ~gc_woh;
    if (gw_fire && gw_set == ws) begin
      for (int w = 0; w < 4; w++) if (gw_woh[w]) begin vc[w] = 1'b1; tc[w] = gw_tg; end
      pb = gw_plru;
    end
    vic = !pb[0] ? (pb[1] ? 2'd1 : 2'd0) : (pb[2] ? 2'd3 : 2'd2);
    hf = 0; invf = 0; sw = vic;
    for (int w = 0; w < 4; w++) if (!invf && !vc[w]) begin invf = 1; sw = 2'(w); end
    for (int w = 0; w < 4; w++) if (!hf && vc[w] && tc[w] == wtg) begin hf = 1; sw = 2'(w); end
    anyv = wr_pay.ts.valid; hoff0 = wr_pay.ts.valid && (wr_pay.ts.offset == 4'd0);
    for (int k = 0; k < 3; k++) if (wr_pay.cs[k].valid) begin anyv = 1; if (wr_pay.cs[k].offset == 4'd0) hoff0 = 1; end
    wp = wr_pay; wp.carried = hoff0 && wr_pay.carried;
    nwf = wr_en && anyv && (hf || wr_tk);
    nws = ws; nww = 4'd1 << sw; nwt = wtg; nwp = wp;
    pn = pb;
    if (sw < 2'd2) begin pn[0] = 1'b1; pn[1] = (sw == 2'd0); end
    else           begin pn[0] = 1'b0; pn[2] = (sw == 2'd2); end
    npl = pn;

    cf = 0; cw = 0;
    for (int w = 0; w < 4; w++) if (!cf && g_v[cs][w] && g_tg[cs][w] == ctg) begin cf = 1; cw = 2'(w); end
    sm = 0; arem = 0;
    for (int k = 0; k < 3; k++) begin
      if (g_pay[cs*4+cw].cs[k].valid && g_pay[cs*4+cw].cs[k].offset == clr_off) sm[k] = 1'b1;
      else if (g_pay[cs*4+cw].cs[k].valid) arem = 1'b1;
    end
    if (g_pay[cs*4+cw].ts.valid && g_pay[cs*4+cw].ts.offset == clr_off) sm[3] = 1'b1;
    else if (g_pay[cs*4+cw].ts.valid) arem = 1'b1;
    ncf = clr_en && cf && (|sm); ncs = cs; ncw = 4'd1 << cw; nsm = sm; nkw = !arem; nkc = !arem || (clr_off == 4'd0);

    // Apply C1 then W1
    if (gc_fire) begin
      for (int w = 0; w < 4; w++) if (gc_woh[w]) begin
        if (gc_kway) g_v[gc_set][w] = 1'b0;
        for (int k = 0; k < 3; k++) if (gc_smask[k]) g_pay[gc_set*4+w].cs[k].valid = 1'b0;
        if (gc_smask[3]) g_pay[gc_set*4+w].ts.valid = 1'b0;
        if (gc_kcar) g_pay[gc_set*4+w].carried = 1'b0;
      end
    end
    if (gw_fire) begin
      g_plru[gw_set] = gw_plru;
      for (int w = 0; w < 4; w++) if (gw_woh[w]) begin
        g_v[gw_set][w] = 1'b1; g_tg[gw_set][w] = gw_tg; g_pay[gw_set*4+w] = gw_pay;
      end
    end

    gw_fire = nwf; if (nwf) begin gw_set = nws; gw_woh = nww; gw_tg = nwt; gw_pay = nwp; gw_plru = npl; end
    gc_fire = ncf; if (ncf) begin gc_set = ncs; gc_woh = ncw; gc_smask = nsm; gc_kway = nkw; gc_kcar = nkc; end
  endtask

  initial begin
    int unsigned seed;
    seed = 32'h2026_1214;

    // =========================================================================
    // TEST 1: Algebraic fold3 bit-exactness vs golden hsym_of (N_FOLD cases)
    // =========================================================================
    for (int t = 0; t < N_FOLD; t++) begin
      logic [37:0] base_va, tgt_va_cond, tgt_va_tail;
      logic [11:0] base_lo, off12;
      logic [25:0] base_hi, base_hi_p1, base_hi_m1, hi_sel;
      logic [13:0] slot_delta, sum14;
      logic [3:0]  off4;
      logic        car;
      logic [17:0] hi18;
      logic [19:0] tgt20;
      logic [63:0] base64, bpc64, tgt64_cond, tgt64_tail;
      logic [2:0]  got_c, exp_c, got_t, exp_t;

      if (t == 0)      begin base_va = 38'h00_0000_0000; off4 = 4'd0;  car = 1'b0; off12 = 12'h800; end // -2048 at 0
      else if (t == 1) begin base_va = 38'h00_0000_0fff; off4 = 4'd15; car = 1'b0; off12 = 12'h7ff; end // max +carry
      else if (t == 2) begin base_va = 38'h1f_ffff_ffff; off4 = 4'd0;  car = 1'b0; off12 = 12'h7ff; end // Sv39 pos->neg
      else if (t == 3) begin base_va = 38'h20_0000_0000; off4 = 4'd0;  car = 1'b1; off12 = 12'h800; end // Sv39 neg->pos carried
      else if (t == 4) begin base_va = 38'h00_0000_1000; off4 = 4'd0;  car = 1'b1; off12 = 12'hfff; end // carried -1 across 4KB
      else begin
        base_va = {6'($urandom(seed)), $urandom(seed)};
        off4    = 4'($urandom(seed));
        car     = (off4 == 4'd0) ? 1'($urandom(seed)) : 1'b0;
        off12   = 12'($urandom(seed));
      end
      hi18  = 18'($urandom(seed));
      tgt20 = 20'($urandom(seed));

      base64     = sv39_unpack(base_va);
      bpc64      = car ? (base64 - 64'd2) : (base64 + {59'd0, off4, 1'b0});
      base_lo    = base_va[11:0];
      base_hi    = base_va[37:12];
      base_hi_p1 = base_hi + 26'd1;
      base_hi_m1 = base_hi - 26'd1;
      slot_delta = car ? 14'h3fff : {10'd0, off4};
      sum14      = {2'b00, base_lo} + {{2{off12[11]}}, off12} + slot_delta;
      hi_sel     = sum14[13] ? base_hi_m1 : (sum14[12] ? base_hi_p1 : base_hi);
      tgt_va_cond = {hi_sel, sum14[11:0]};
      tgt64_cond = sv39_unpack(tgt_va_cond);

      got_c = (sum14[2:0] ^ sum14[5:3]) ^ (sum14[8:6] ^ sum14[11:9]) ^
              (sum14[13] ? (hsym_pc_part(bpc64) ^ fold3_hi20(base_hi_m1[19:0])) :
               sum14[12] ? (hsym_pc_part(bpc64) ^ fold3_hi20(base_hi_p1[19:0])) :
                           (hsym_pc_part(bpc64) ^ fold3_hi20(base_hi[19:0])));
      if (FAULT_INJ && t == 7) got_c = got_c ^ 3'b001;
      exp_c = hsym_of(bpc64, tgt64_cond);
      if (got_c !== exp_c) fail_msg($sformatf("fold3 cond mismatch t=%0d got=%0b exp=%0b", t, got_c, exp_c));

      tgt_va_tail = {hi18, tgt20};
      tgt64_tail  = sv39_unpack(tgt_va_tail);
      got_t       = hsym_pc_part(bpc64) ^ (fold3_tgt20(tgt20) ^ fold3_hi12(hi18[11:0]));
      exp_t       = hsym_of(bpc64, tgt64_tail);
      if (got_t !== exp_t) fail_msg($sformatf("fold3 tail mismatch t=%0d got=%0b exp=%0b", t, got_t, exp_t));
    end
    $display("PASS [1/4] algebraic fold3: %0d/%0d bit-exact", N_FOLD, N_FOLD);

    // =========================================================================
    // TEST 2: bpu_ftb_tab FarHi-16 full-pool RR eviction + rst_n + off12 + carried + slot3 rescue
    // =========================================================================
    do_reset();
    if (t_far_hi.valid !== 16'd0) fail_msg("FarHi-16 not zeroed after rst_n");

    // 2a. Fill all 16 FarHi entries with distinct hi18 = 0x10..0x1f, then hit reuse, then evict #0 & #1 (RR wrap!)
    for (int i = 0; i < 16; i++) begin
      t_upd_en   = 1'b1;
      t_upd_base = sv39_canon(64'h0000_0000_8000_0000 + (64'(i) << 6));
      t_upd_br   = '{offset: 4'd2, carried: 1'b0, is_rvc: 1'b0, br_type: BR_JAL,
                     actual_dir: 1'b1, pred_dir: 1'b0, alt_pred: 1'b0, pcpn: 3'd4,
                     target: sv39_canon(({25'd0, 18'(18'h10 + 18'(i)), 20'h12345, 1'b0}))};
      #1;
      if (!t_upd_new_ent.pay.ts.is_far || (t_upd_new_ent.pay.ts.far_idx !== 4'(i)))
        fail_msg($sformatf("FarHi alloc i=%0d got is_far=%0b idx=%0d", i, t_upd_new_ent.pay.ts.is_far, t_upd_new_ent.pay.ts.far_idx));
      @(posedge clk); #1;
      if (!t_far_hi.valid[i] || (t_far_hi.hi18[i] !== 18'(18'h10 + 18'(i))) ||
          (t_far_hi.fold[i] !== fold3_hi12(12'(18'h10 + 18'(i)))))
        fail_msg($sformatf("FarHi state mismatch at i=%0d", i));
    end
    // Hit reuse of hi18 = 0x17 -> must return idx 7 and NOT evict
    t_upd_en   = 1'b1;
    t_upd_base = sv39_canon(64'h0000_0000_8000_1000);
    t_upd_br   = '{offset: 4'd4, carried: 1'b0, is_rvc: 1'b1, br_type: BR_CALL,
                   actual_dir: 1'b1, pred_dir: 1'b0, alt_pred: 1'b0, pcpn: 3'd4,
                   target: sv39_canon({25'd0, 18'h17, 20'h54321, 1'b0})};
    #1;
    if (!t_upd_new_ent.pay.ts.is_far || (t_upd_new_ent.pay.ts.far_idx !== 4'd7))
      fail_msg("FarHi hit reuse failed");
    @(posedge clk); #1;
    if (t_far_hi.hi18[0] !== 18'h10) fail_msg("FarHi hit unexpectedly evicted slot 0");

    // 17th distinct hi18 = 0x20 -> must evict RR slot 0, 18th = 0x21 -> must evict RR slot 1
    for (int e = 0; e < 2; e++) begin
      t_upd_en   = 1'b1;
      t_upd_base = sv39_canon(64'h0000_0000_8000_2000 + (64'(e) << 6));
      t_upd_br   = '{offset: 4'd1, carried: 1'b0, is_rvc: 1'b0, br_type: BR_JAL,
                     actual_dir: 1'b1, pred_dir: 1'b0, alt_pred: 1'b0, pcpn: 3'd4,
                     target: sv39_canon({25'd0, 18'(18'h20 + 18'(e)), 20'habcde, 1'b0})};
      #1;
      if (t_upd_new_ent.pay.ts.far_idx !== 4'(e))
        fail_msg($sformatf("FarHi RR evict e=%0d got idx=%0d", e, t_upd_new_ent.pay.ts.far_idx));
      @(posedge clk); #1;
      if (t_far_hi.hi18[e] !== 18'(18'h20 + 18'(e)))
        fail_msg($sformatf("FarHi RR state mismatch e=%0d", e));
    end
    t_upd_en = 1'b0;

    // 2b. Check off12 exact +-4KB boundaries + carried=1 + slot-3 BR_DIRECT rescue on uncond jump
    t_upd_base = 64'h0000_0000_8001_0000;
    // Slot 0: bpc = base - 2 = 0x8000_fffe, tgt = bpc - 4096 = 0x8000_effe (off12 = -2048 = 12'h800)
    t_upd_en = 1'b1;
    t_upd_br = '{offset: 4'd0, carried: 1'b1, is_rvc: 1'b0, br_type: BR_DIRECT,
                 actual_dir: 1'b1, pred_dir: 1'b0, alt_pred: 1'b0, pcpn: 3'd4,
                 target: 64'h0000_0000_8000_effe};
    #1;
    if (!t_upd_new_ent.pay.carried || !t_upd_new_ent.pay.cs[0].valid || (t_upd_new_ent.pay.cs[0].off12 !== 12'h800))
      fail_msg("off12 -4096 carried=1 failed");
    @(posedge clk); #1;
    // Slot 1: bpc = base + 4 = 0x8001_0004, tgt = bpc + 4094 = 0x8001_1002 (off12 = +2047 = 12'h7ff)
    t_upd_br = '{offset: 4'd2, carried: 1'b0, is_rvc: 1'b0, br_type: BR_DIRECT,
                 actual_dir: 1'b1, pred_dir: 1'b0, alt_pred: 1'b0, pcpn: 3'd4,
                 target: 64'h0000_0000_8001_1002};
    #1;
    if (!t_upd_new_ent.pay.carried || !t_upd_new_ent.pay.cs[1].valid || (t_upd_new_ent.pay.cs[1].off12 !== 12'h7ff))
      fail_msg("off12 +4094 failed");
    @(posedge clk); #1;
    // Slot 2: bpc = base + 8, tgt = bpc + 4096 (overflow -> off12 = 0)
    t_upd_br = '{offset: 4'd4, carried: 1'b0, is_rvc: 1'b0, br_type: BR_DIRECT,
                 actual_dir: 1'b1, pred_dir: 1'b0, alt_pred: 1'b0, pcpn: 3'd4,
                 target: 64'h0000_0000_8001_1008};
    #1;
    if (!t_upd_new_ent.pay.cs[2].valid || (t_upd_new_ent.pay.cs[2].off12 !== 12'h000))
      fail_msg("off12 +4096 overflow guard failed");
    @(posedge clk); #1;
    // Slot 3 (tail): BR_DIRECT at off=6, tgt = base + 0x20 (+10 hw from bpc=base+12)
    t_upd_br = '{offset: 4'd6, carried: 1'b0, is_rvc: 1'b0, br_type: BR_DIRECT,
                 actual_dir: 1'b1, pred_dir: 1'b0, alt_pred: 1'b0, pcpn: 3'd4,
                 target: 64'h0000_0000_8001_0020};
    #1;
    if (!t_upd_new_ent.pay.ts.valid || (t_upd_new_ent.pay.ts.br_type !== BR_DIRECT) || (t_upd_sl_idx !== 2'd3))
      fail_msg("4th cond branch into tail slot 3 failed");
    @(posedge clk); #1;
    // Now send unconditional BR_JAL at off=2 (clears alias in cs[1] -> frees cs[1] -> RESCUES slot3 BR_DIRECT into cs[1]!)
    t_upd_br = '{offset: 4'd2, carried: 1'b0, is_rvc: 1'b1, br_type: BR_JAL,
                 actual_dir: 1'b1, pred_dir: 1'b0, alt_pred: 1'b0, pcpn: 3'd4,
                 target: 64'h0000_0000_8001_0100};
    #1;
    if (!t_upd_new_ent.pay.ts.valid || (t_upd_new_ent.pay.ts.br_type !== BR_JAL) || (t_upd_new_ent.pay.ts.offset !== 4'd2))
      fail_msg("uncond jump slot 3 write failed");
    if (!t_upd_new_ent.pay.cs[1].valid || (t_upd_new_ent.pay.cs[1].offset !== 4'd6) ||
        (t_upd_new_ent.pay.cs[1].off12 !== 12'd10))
      fail_msg($sformatf("slot-3 cond rescue into freed cs[1] failed: v=%0b off=%0d off12=%0d",
                         t_upd_new_ent.pay.cs[1].valid, t_upd_new_ent.pay.cs[1].offset, t_upd_new_ent.pay.cs[1].off12));
    @(posedge clk); #1;
    t_upd_en = 1'b0;
    @(posedge clk); #1; // flush wb_q into SRAM

    // 2c. Clear off=0 via 2-cycle clr FSM -> must clear carried bit too!
    t_clr_en = 1'b1; t_clr_base = 64'h0000_0000_8001_0000; t_clr_pc = 64'h0000_0000_8000_fffe;
    @(posedge clk); #1;
    t_clr_en = 1'b0;
    repeat (4) @(posedge clk); #1;
    t_rd_en = 1'b1; t_rd_base = 64'h0000_0000_8001_0000;
    @(posedge clk); #1;
    t_rd_en = 1'b0; t_rd_cmp_base = 64'h0000_0000_8001_0000; #1;
    if (!t_rd_hit || t_rd_ent.pay.carried || t_rd_ent.pay.cs[0].valid)
      fail_msg($sformatf("clr off=0 failed: hit=%0b car=%0b cs0_v=%0b", t_rd_hit, t_rd_ent.pay.carried, t_rd_ent.pay.cs[0].valid));
    $display("PASS [2/4] bpu_ftb_tab FarHi-16 + off12 + carried + slot-3 rescue + clr FSM");

    // =========================================================================
    // TEST 3: bpu_uftb 10,000-cycle lockstep randomized W0/C0/W1/C1 equivalence
    // =========================================================================
    do_reset();
    for (int cyc = 0; cyc < N_UFTB; cyc++) begin
      logic [5:0]  hot_s;
      logic [17:0] r_w, w_w, c_w;
      btbx_pay_t   wp;
      logic        we, wtk, ce;
      logic [3:0]  coff;
      logic        exp_hit;
      btbx_pay_t   exp_pay;
      logic [5:0]  rs; logic [11:0] rtg;

      hot_s = {4'd0, 2'($urandom(seed))};
      r_w   = {9'd0, 3'($urandom(seed)), hot_s ^ {3'd0, 3'($urandom(seed))}};
      w_w   = {9'd0, 3'($urandom(seed)), hot_s ^ {3'd0, 3'($urandom(seed))}};
      c_w   = {9'd0, 3'($urandom(seed)), hot_s ^ {3'd0, 3'($urandom(seed))}};
      we    = ($urandom(seed) % 100) < 65;
      wtk   = ($urandom(seed) % 100) < 70;
      ce    = ($urandom(seed) % 100) < 40;
      coff  = 4'($urandom(seed) % 4);
      wp    = '0;
      wp.carried = 1'($urandom(seed));
      for (int k = 0; k < 3; k++) begin
        wp.cs[k] = '{valid: 1'($urandom(seed)), offset: 4'(k), ctr: 2'($urandom(seed)), off12: 12'($urandom(seed))};
      end
      wp.ts = '{valid: 1'($urandom(seed)), offset: 4'd3, is_rvc: 1'($urandom(seed)), br_type: 3'($urandom(seed) % 7),
                ctr: 2'($urandom(seed)), is_far: 1'($urandom(seed)), far_idx: 4'($urandom(seed)), tgt20: 20'($urandom(seed))};

      u_rd_w18 = r_w; u_wr_en = we; u_wr_w18 = w_w; u_wr_pay = wp; u_wr_has_taken = wtk;
      u_clr_en = ce; u_clr_w18 = c_w; u_clr_off = coff;
      #1;

      rs = r_w[5:0] ^ r_w[11:6]; rtg = r_w[17:6];
      exp_hit = 1'b0; exp_pay = '0;
      for (int w = 0; w < 4; w++) begin
        if (!exp_hit && g_v[rs][w] && (g_tg[rs][w] == rtg)) begin
          exp_hit = 1'b1; exp_pay = g_pay[rs * 4 + w];
        end
      end
      if (u_rd_hit !== exp_hit)
        fail_msg($sformatf("uFTB rd_hit mismatch cyc=%0d got=%0b exp=%0b", cyc, u_rd_hit, exp_hit));
      if (exp_hit) begin
        if (u_rd_pay.carried !== exp_pay.carried)
          fail_msg($sformatf("uFTB carried mismatch cyc=%0d", cyc));
        for (int k = 0; k < 3; k++) begin
          if (u_rd_pay.cs[k].valid !== exp_pay.cs[k].valid)
            fail_msg($sformatf("uFTB cs[%0d].valid mismatch cyc=%0d", k, cyc));
          if (exp_pay.cs[k].valid && (u_rd_pay.cs[k] !== exp_pay.cs[k]))
            fail_msg($sformatf("uFTB cs[%0d] data mismatch cyc=%0d", k, cyc));
        end
        if (u_rd_pay.ts.valid !== exp_pay.ts.valid)
          fail_msg($sformatf("uFTB ts.valid mismatch cyc=%0d", cyc));
        if (exp_pay.ts.valid && (u_rd_pay.ts !== exp_pay.ts))
          fail_msg($sformatf("uFTB ts data mismatch cyc=%0d", cyc));
      end

      step_uftb_golden(we, w_w, wp, wtk, ce, c_w, coff);
      @(posedge clk); #1;
    end
    $display("PASS [3/4] bpu_uftb W0/C0/W1/C1 lockstep: %0d/%0d cycles matched", N_UFTB, N_UFTB);

    // =========================================================================
    // TEST 4: bpu_eval S0/S2 off12 carried + FarHi-16 tail BR_CALL + direct slot-3 RAS + Cut A2 fin_diff
    // =========================================================================
    e_refetch    = 1'b0;
    e_far_hi     = '0;
    e_far_hi.valid[5] = 1'b1;
    e_far_hi.hi18[5]  = 18'h3f_ffe; // kernel upper VA
    e_far_hi.fold[5]  = fold3_hi12(12'hffe);

    // Case A: S0 & S2 both see slot0 carried BR_DIRECT (taken, off12=-16 hw -> 0x8001_ffde) + slot3 FarHi BR_CALL
    e_s0_base    = 64'h0000_0000_8002_0000;
    e_s0_bnd     = block_bnd(e_s0_base);
    e_ftb0_hit   = 1'b1;
    e_ftb0_pay   = '0;
    e_ftb0_pay.carried = 1'b1;
    e_ftb0_pay.cs[0]   = '{valid: 1'b1, offset: 4'd0, ctr: 2'd3, off12: 12'hff0}; // -16 hw from base-2 = 0x8001_ffde
    e_ftb0_pay.ts      = '{valid: 1'b1, offset: 4'd4, is_rvc: 1'b0, br_type: BR_CALL,
                           ctr: 2'd3, is_far: 1'b1, far_idx: 4'd5, tgt20: 20'h12345};
    #1;
    if (!e_g0.hit || !e_g0.taken || (e_g0.slot !== 4'd0) || !e_g0.carried ||
        (e_g0.next !== 64'h0000_0000_8001_ffde) || (e_g0.ras_op !== 2'd0) ||
        (e_g0.hbits !== hsym_of(64'h0000_0000_8001_fffe, 64'h0000_0000_8001_ffde)))
      fail_msg($sformatf("S0 carried off12 failed: next=%0h hbits=%0b ras_op=%0d", e_g0.next, e_g0.hbits, e_g0.ras_op));

    // Mirror to S2 -> Cut A2 fin_diff must be 0 when g matches S2
    e_r1         = '0;
    e_r1.valid   = 1'b1;
    e_r1.base    = e_s0_base;
    e_r1.g       = e_g0;
    e_s2_ftb_hit = 1'b1;
    e_s2_ftb_ent = '{valid: 1'b1, tag: '0, pay: e_ftb0_pay};
    #1;
    if (e_fin_diff || !e_fin.taken || (e_fin.next !== e_g0.next) || (e_fin.hbits !== e_g0.hbits))
      fail_msg($sformatf("S2 carried off12 Cut A2 failed: fin_diff=%0b next=%0h", e_fin_diff, e_fin.next));

    // Case B: Slot0 becomes NOT taken in S2 -> Slot3 FarHi BR_CALL wins -> fin_diff=1, direct slot-3 RAS push!
    e_s2_ftb_ent.pay.cs[0].ctr = 2'd0;
    #1;
    if (!e_fin_diff || !e_fin.taken || (e_fin.slot !== 4'd4) || e_fin.carried ||
        (e_fin.next !== sv39_unpack({18'h3f_ffe, 20'h12345})) ||
        (e_fin.ras_op !== 2'd1) || (e_fin.ras_val !== 64'h0000_0000_8002_000c) ||
        (e_fin.hbits !== hsym_of(64'h0000_0000_8002_0008, sv39_unpack({18'h3f_ffe, 20'h12345}))))
      fail_msg($sformatf("S2 FarHi BR_CALL override failed: diff=%0b next=%0h ras_op=%0d ras_val=%0h",
                         e_fin_diff, e_fin.next, e_fin.ras_op, e_fin.ras_val));
    // Also verify S0 direct slot-3 FarHi BR_CALL matches S2 with fin_diff=0
    e_ftb0_pay.cs[0].ctr = 2'd0;
    #1;
    e_r1.g = e_g0;
    #1;
    if (e_fin_diff || !e_g0.taken || (e_g0.ras_op !== 2'd1) || (e_g0.ras_val !== 64'h0000_0000_8002_000c) ||
        (e_g0.next !== sv39_unpack({18'h3f_ffe, 20'h12345})))
      fail_msg("S0/S2 FarHi BR_CALL match failed");
    $display("PASS [4/4] bpu_eval S0/S2 off12 + FarHi-16 + carried + direct slot-3 RAS + Cut A2");

    $display("ALL tb_btbx CHECKS PASSED");
    $finish;
  end

endmodule
`default_nettype wire
