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
  parameter int N_UFTB    = 100000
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
  ftb_upd_pre_t            t_upd_pre;
  logic [BPU_FTB1_BANKS-1:0] t_rd_bank_mask;
  logic                    t_upd_sl_v, t_upd_any_v;
  logic [FTB_SLOT_W-1:0]   t_upd_sl_idx;
  logic [1:0]              t_upd_sl_ctr;
  logic                    t_clr_en;
  logic [XLEN_BITS-1:0]    t_clr_base, t_clr_pc;

  always_comb begin
    logic [FTB_VA_BITS-1:0] tb_base_va, tb_bpc_va, tb_tgt_va;
    tb_base_va = sv39_pack(t_upd_base);
    tb_tgt_va  = sv39_pack(t_upd_br.target);
    tb_bpc_va  = (t_upd_br.offset == 4'd0 && t_upd_br.carried) ? (tb_base_va - FTB_VA_BITS'(1))
                                                               : (tb_base_va + FTB_VA_BITS'(t_upd_br.offset));
    t_upd_pre  = ftb_make_upd_pre(tb_base_va, tb_bpc_va, tb_tgt_va, t_upd_br.br_type, t_upd_br.actual_dir);
  end

  bpu_ftb_tab u_tab (
    .clk, .rst_n, .rst_sw_addr,
    .rd_en(t_rd_en), .rd_base(t_rd_base), .rd_cmp_base(t_rd_cmp_base),
    .rd_hit(t_rd_hit), .rd_way(t_rd_way), .rd_ent(t_rd_ent),
    .far_hi_o(t_far_hi),
    .upd_en(t_upd_en), .upd_base(t_upd_base), .upd_br(t_upd_br), .upd_pre(t_upd_pre),
    .upd_meta_hit(t_upd_meta_hit), .upd_meta_way(t_upd_meta_way), .upd_meta_ent(t_upd_meta_ent),
    .rd_bank_mask(t_rd_bank_mask),
    .upd_slot_valid(t_upd_sl_v), .upd_slot_idx(t_upd_sl_idx), .upd_slot_ctr(t_upd_sl_ctr),
    .upd_any_v(t_upd_any_v), .upd_new_ent_o(t_upd_new_ent),
    .clr_en(t_clr_en), .clr_base(t_clr_base), .clr_pc(t_clr_pc)
  );

  // ---- DUT 2: bpu_uftb (32x8w Compact 2-Slot W0/C0/RD pre-decoded EXCL3 2b-SRRIP) ----
  localparam int U_W18   = FTB_S0_TAG_W + $clog2(FTB_S0_SETS);
  localparam int U_SET_W = $clog2(FTB_S0_SETS);
  localparam int U_WAY_W = $clog2(FTB_S0_WAYS);
  logic [U_W18-1:0] u_rd_w18, u_wr_w18, u_clr_w18;
  logic             u_rd_hit, u_rd_touch_en, u_rd_ah_cold, u_rd_aftb_hit;
  logic             u_wr_en, u_wr_has_taken, u_wr_is_ff, u_wr_is_ah_cold, u_clr_en;
  logic [3:0]       u_wr_pref_off, u_clr_off;
  btbx_pay_t        u_wr_pay;
  uftb_pay_t        u_rd_pay;
  ftb0_pre_t        u_rd_pre;

  bpu_uftb u_uftb (
    .clk, .rst_n,
    .rd_w18(u_rd_w18), .rd_hit(u_rd_hit), .rd_pay(u_rd_pay), .rd_pre(u_rd_pre),
    .rd_touch_en(u_rd_touch_en), .rd_ah_cold(u_rd_ah_cold), .rd_aftb_hit(u_rd_aftb_hit),
    .wr_en(u_wr_en), .wr_w18(u_wr_w18), .wr_pay(u_wr_pay), .wr_has_taken(u_wr_has_taken),
    .wr_is_fastfill(u_wr_is_ff), .wr_is_ah_cold(u_wr_is_ah_cold), .wr_pref_off(u_wr_pref_off),
    .clr_en(u_clr_en), .clr_w18(u_clr_w18), .clr_off(u_clr_off)
  );

  // ---- DUT 3: bpu_eval (S0/S2 BTB-X fold3 + FarHi-16 + carried + direct slot-3 RAS + Cut A2 fin_diff) ----
  logic                    e_refetch, e_s0_ras_ne, e_ftb0_hit, e_self0_v, e_s2_ftb_hit;
  logic [XLEN_BITS-1:0]    e_s0_base, e_s0_bnd, e_prev_base, e_s0_ras_top;
  ex_fh_t                  e_spec_ex_fh;
  ftb_ah_pipe_t            e_ah_a1_raw;
  uftb_pay_t               e_ftb0_pay;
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
    .ah_a1_raw_q(e_ah_a1_raw), .ah_aftb_a1_q('0), .ftb0_hit(e_ftb0_hit), .ftb0_pay(e_ftb0_pay),
    .ftb0_pre(make_ftb0_pre(e_s0_base[12:1], e_ftb0_pay)), .far_hi(e_far_hi), .ah_use_alt(e_ah_use_alt),
    .r1_q(e_r1), .r1_ah_meta_q(e_r1_ah_meta), .self0_v_q(e_self0_v), .self0_raw_q(e_self0_raw),
    .s2_ftb_hit(e_s2_ftb_hit), .s2_ftb_way(e_s2_ftb_way), .s2_ftb_ent(e_s2_ftb_ent), .blk_seq_q(e_blk_seq),
    .ah_src_v(e_ah_src_v), .ah_hit(e_ah_hit), .s0_ah_dir_itt(e_s0_ah_dir_itt), .g0(e_g0), .s0_ah_meta(e_s0_ah_meta),
    .s0_aftb_hit(), .s0_aftb_used(), .s0_aftb_way(), .s0_aftb_inv_v(), .s0_aftb_inv_way(),
    .fin(e_fin), .fin_diff(e_fin_diff), .s2_ah_self0(e_s2_ah_self0), .s2_ftb1_meta(e_s2_ftb1_meta), .s2_ah_meta(e_s2_ah_meta),
    .out_pred_dir(e_out_pred_dir), .out_alt_pred(e_out_alt_pred), .out_pcpn(e_out_pcpn), .out_blk_id(e_out_blk_id)
  );

  // ---- Independent 4-slot architectural uFTB golden reference (mirrors BPU_pipe.h 4-slot FtbEnt!) ----
  logic [FTB_S0_SETS-1:0][FTB_S0_WAYS-1:0]                   g_v;
  logic [FTB_S0_SETS-1:0][FTB_S0_WAYS-1:0][FTB_S0_TAG_W-1:0] g_tg;
  logic [FTB_S0_SETS-1:0][FTB_S0_WAYS-1:0][1:0]              g_rrpv;
  btbx_pay_t                                                  g_pay [FTB_S0_SETS * FTB_S0_WAYS];
  logic        gw_fire; logic [U_SET_W-1:0] gw_set; logic [U_WAY_W-1:0] gw_way;
  logic [FTB_S0_TAG_W-1:0] gw_tg; btbx_pay_t gw_pay; logic [1:0] gw_ins_r, gw_age_d;
  logic        gc_fire; logic [U_SET_W-1:0] gc_set; logic [U_WAY_W-1:0] gc_way;
  logic [3:0]  gc_smask; logic gc_kway, gc_kcar;
  logic        gr_valid, gr_ah_cold, gr_aftb_hit;
  logic [U_SET_W-1:0] gr_set; logic [U_WAY_W-1:0] gr_way;

  function automatic btbx_pay_t unpack_uftb_to_4slot(input uftb_pay_t p);
    btbx_pay_t r;
    r = '0;
    r.carried = p.carried;
    if (p.s0.valid) begin
      r.cs[p.s0.orig_slot] = '{
        valid:  1'b1,
        offset: p.s0.offset,
        ctr:    {p.s0.bias, 1'b0},
        off12:  p.s0.off12
      };
    end
    if (p.s1.valid) begin
      if (p.s1.orig_slot == 2'd3) begin
        r.ts = '{
          valid:   1'b1,
          offset:  p.s1.offset,
          is_rvc:  p.s1.is_rvc,
          br_type: p.s1.br_type,
          ctr:     {p.s1.bias, 1'b0},
          is_far:  p.s1.is_far,
          far_idx: p.s1.far_idx,
          tgt20:   p.s1.tgt20
        };
      end else begin
        r.cs[p.s1.orig_slot] = '{
          valid:  1'b1,
          offset: p.s1.offset,
          ctr:    {p.s1.bias, 1'b0},
          off12:  p.s1.tgt20[11:0]
        };
      end
    end
    return r;
  endfunction

  // Golden direct 39-bit / 108-bit reference for ftb_upsert_branch (used by TEST 5)
  function automatic ftb_upsert_res_t golden_upsert_branch(input logic [XLEN_BITS-1:0] base,
                                                           input ftb_ent_t             ent,
                                                           input ftb_br_upd_t          b,
                                                           input far_hi_state_t        far_st,
                                                           input logic [FTB_FAR_W-1:0] far_sel_idx);
    ftb_upsert_res_t res;
    logic [FTB_VA_BITS-1:0] base_va, tgt_va, bpc_va;
    logic [FTB_VA_BITS:0]   diff39;
    logic                   off12_ok, tgt20_ok, is_far_upd;
    logic [11:0]            off12_val;
    logic [19:0]            tgt20_val;
    logic                   hit_found, free_found, has_off0;
    logic [FTB_SLOT_W-1:0]  hit_k, free_k, pos;
    logic [2:0]             min_c;

    res = '0; res.ent = ent;
    base_va    = sv39_pack(base);
    tgt_va     = sv39_pack(b.target);
    bpc_va     = (b.offset == 4'd0 && b.carried) ? (base_va - FTB_VA_BITS'(1))
                                                 : (base_va + FTB_VA_BITS'(b.offset));
    diff39     = {tgt_va[FTB_VA_BITS-1], tgt_va} - {bpc_va[FTB_VA_BITS-1], bpc_va};
    off12_ok   = (diff39[FTB_VA_BITS:11] == {(FTB_VA_BITS - 10){diff39[11]}});
    off12_val  = off12_ok ? diff39[11:0] : 12'd0;
    tgt20_ok   = (base_va[FTB_VA_BITS-1:20] == tgt_va[FTB_VA_BITS-1:20]);
    tgt20_val  = tgt_va[19:0];
    is_far_upd = b.actual_dir && (b.br_type != BR_RET) && !tgt20_ok;

    if (b.br_type == BR_DIRECT) begin
      hit_found = 1'b0; hit_k = '0; free_found = 1'b0; free_k = '0;
      for (int k = 0; k < 3; k++) begin
        if (!hit_found && ent.pay.cs[k].valid && (ent.pay.cs[k].offset == b.offset)) begin
          hit_found = 1'b1; hit_k = FTB_SLOT_W'(k);
        end
        if (!free_found && !ent.pay.cs[k].valid) begin
          free_found = 1'b1; free_k = FTB_SLOT_W'(k);
        end
      end
      if (!hit_found && ent.pay.ts.valid && (ent.pay.ts.offset == b.offset)) begin
        hit_found = 1'b1; hit_k = 2'd3;
      end
      if (!free_found && !ent.pay.ts.valid) begin
        free_found = 1'b1; free_k = 2'd3;
      end
      if (hit_found) begin
        if (hit_k < 2'd3) begin
          btbx_cond_slot_t nc;
          nc = ent.pay.cs[hit_k];
          if (b.actual_dir) nc.off12 = off12_val;
          nc.ctr = b.actual_dir ? ((nc.ctr < 2'd3) ? (nc.ctr + 2'd1) : 2'd3)
                                : ((nc.ctr > 2'd0) ? (nc.ctr - 2'd1) : 2'd0);
          res.ent.pay.cs[hit_k] = nc;
          res.slot_ctr          = nc.ctr;
        end else begin
          btbx_tail_slot_t nt;
          nt = ent.pay.ts; nt.br_type = BR_DIRECT; nt.is_rvc = b.is_rvc;
          if (b.actual_dir) begin
            nt.is_far = is_far_upd; nt.far_idx = is_far_upd ? far_sel_idx : '0; nt.tgt20 = tgt20_val;
            res.used_far_tail = is_far_upd;
          end
          nt.ctr = b.actual_dir ? ((nt.ctr < 2'd3) ? (nt.ctr + 2'd1) : 2'd3)
                                : ((nt.ctr > 2'd0) ? (nt.ctr - 2'd1) : 2'd0);
          res.ent.pay.ts = nt; res.slot_ctr = nt.ctr;
        end
        res.slot_found = 1'b1; res.slot_idx = hit_k;
      end else if (free_found || b.actual_dir) begin
        pos = free_found ? free_k : 2'd0;
        if (!free_found) begin
          min_c = 3'd7;
          for (int k = 0; k < 3; k++)
            if ({1'b0, ent.pay.cs[k].ctr} < min_c) begin min_c = {1'b0, ent.pay.cs[k].ctr}; pos = FTB_SLOT_W'(k); end
          if ((ent.pay.ts.br_type == BR_DIRECT) && ({1'b0, ent.pay.ts.ctr} < min_c)) begin
            min_c = {1'b0, ent.pay.ts.ctr}; pos = 2'd3;
          end
        end
        if (pos < 2'd3) begin
          res.ent.pay.cs[pos] = '{valid: 1'b1, offset: b.offset, ctr: b.actual_dir ? 2'd2 : 2'd1, off12: off12_val};
          res.slot_ctr = b.actual_dir ? 2'd2 : 2'd1;
        end else begin
          res.ent.pay.ts = '{valid: 1'b1, offset: b.offset, is_rvc: b.is_rvc, br_type: BR_DIRECT,
                             ctr: b.actual_dir ? 2'd2 : 2'd1, is_far: is_far_upd,
                             far_idx: is_far_upd ? far_sel_idx : '0, tgt20: tgt20_val};
          res.slot_ctr = b.actual_dir ? 2'd2 : 2'd1; res.used_far_tail = is_far_upd;
        end
        res.slot_found = 1'b1; res.slot_idx = pos;
      end
    end else begin
      for (int k = 0; k < 3; k++)
        if (res.ent.pay.cs[k].valid && (res.ent.pay.cs[k].offset == b.offset)) res.ent.pay.cs[k] = '0;
      if (res.ent.pay.ts.valid && (res.ent.pay.ts.offset == b.offset)) begin
        btbx_tail_slot_t nt;
        nt = res.ent.pay.ts; nt.br_type = b.br_type; nt.is_rvc = b.is_rvc; nt.ctr = 2'd3;
        if (b.actual_dir) begin
          nt.is_far = is_far_upd; nt.far_idx = is_far_upd ? far_sel_idx : '0; nt.tgt20 = tgt20_val;
          res.used_far_tail = is_far_upd;
        end
        res.ent.pay.ts = nt;
      end else begin
        if (res.ent.pay.ts.valid && (res.ent.pay.ts.br_type == BR_DIRECT)) begin
          logic fc_found, use_far_old, r_ok; logic [1:0] fc_k;
          logic [17:0] old_hi18; logic [FTB_VA_BITS-1:0] old_tgt_va, old_bpc_va; logic [FTB_VA_BITS:0] r_diff39;
          fc_found = 1'b0; fc_k = 2'd0;
          for (int k = 0; k < 3; k++) if (!fc_found && !res.ent.pay.cs[k].valid) begin fc_found = 1'b1; fc_k = 2'(k); end
          if (fc_found) begin
            use_far_old = res.ent.pay.ts.is_far && far_st.valid[res.ent.pay.ts.far_idx];
            old_hi18    = use_far_old ? far_st.hi18[res.ent.pay.ts.far_idx] : base_va[FTB_VA_BITS-1:20];
            old_tgt_va  = {old_hi18, res.ent.pay.ts.tgt20};
            old_bpc_va  = (res.ent.pay.ts.offset == 4'd0 && res.ent.pay.carried)
                          ? (base_va - FTB_VA_BITS'(1)) : (base_va + FTB_VA_BITS'(res.ent.pay.ts.offset));
            r_diff39    = {old_tgt_va[FTB_VA_BITS-1], old_tgt_va} - {old_bpc_va[FTB_VA_BITS-1], old_bpc_va};
            r_ok        = (r_diff39[FTB_VA_BITS:11] == {(FTB_VA_BITS - 10){r_diff39[11]}});
            if (r_ok) res.ent.pay.cs[fc_k] = '{valid: 1'b1, offset: res.ent.pay.ts.offset, ctr: res.ent.pay.ts.ctr, off12: r_diff39[11:0]};
          end
        end
        res.ent.pay.ts = '{valid: 1'b1, offset: b.offset, is_rvc: b.is_rvc, br_type: b.br_type, ctr: 2'd3,
                           is_far: is_far_upd, far_idx: is_far_upd ? far_sel_idx : '0, tgt20: tgt20_val};
        res.used_far_tail = is_far_upd;
      end
      res.slot_found = 1'b1; res.slot_idx = 2'd3; res.slot_ctr = 2'd3;
    end
    if (res.slot_found) begin
      if (b.offset == 4'd0) res.ent.pay.carried = b.carried;
      else begin
        has_off0 = (res.ent.pay.ts.valid && (res.ent.pay.ts.offset == 4'd0));
        for (int k = 0; k < 3; k++) if (res.ent.pay.cs[k].valid && (res.ent.pay.cs[k].offset == 4'd0)) has_off0 = 1'b1;
        if (!has_off0) res.ent.pay.carried = 1'b0;
      end
    end
    res.ent_changed = !ftb_ent_payload_eq(res.ent, ent);
    return res;
  endfunction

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
    u_rd_w18 = '0; u_rd_touch_en = 0; u_rd_ah_cold = 0; u_rd_aftb_hit = 0;
    u_wr_en = 0; u_wr_w18 = '0; u_wr_pay = '0; u_wr_has_taken = 0;
    u_wr_is_ff = 0; u_wr_is_ah_cold = 0; u_wr_pref_off = '0;
    u_clr_en = 0; u_clr_w18 = '0; u_clr_off = '0;
    e_refetch = 0; e_s0_ras_ne = 0; e_ftb0_hit = 0; e_self0_v = 0; e_s2_ftb_hit = 0;
    e_s0_base = '0; e_s0_bnd = '0; e_prev_base = '0; e_s0_ras_top = '0;
    e_spec_ex_fh = '0; e_ah_a1_raw = '0; e_ftb0_pay = '0; e_far_hi = '0; e_ah_use_alt = '0;
    e_r1 = '0; e_r1_ah_meta = '0; e_self0_raw = '0; e_s2_ftb_way = '0; e_s2_ftb_ent = '0; e_blk_seq = '0;
    g_v = '0; g_tg = '0; g_rrpv = '1;
    for (int i = 0; i < FTB_S0_SETS * FTB_S0_WAYS; i++) g_pay[i] = '0;
    gw_fire = 0; gc_fire = 0; gr_valid = 0;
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
    input logic rd_touch_en, input logic rd_ah_cold, input logic rd_aftb_hit, input logic [17:0] rd_w18,
    input logic wr_en, input logic [17:0] wr_w18, input btbx_pay_t wr_pay, input logic wr_tk,
    input logic wr_is_ff, input logic wr_is_ah_cold, input logic [3:0] wr_pref_off,
    input logic clr_en, input logic [17:0] clr_w18, input logic [3:0] clr_off
  );
    logic [U_SET_W-1:0] rs, ws, cs;
    logic [FTB_S0_TAG_W-1:0] rtg, wtg, ctg;
    logic [FTB_S0_WAYS-1:0] vc;
    logic [FTB_S0_WAYS-1:0][FTB_S0_TAG_W-1:0] tc;
    logic [FTB_S0_WAYS-1:0][1:0] rc;
    logic [U_WAY_W-1:0] sw, cw, rw;
    logic rhf, hf, invf, cf, arem;
    logic [1:0] age_d, new_r;
    logic [3:0] sm;
    btbx_pay_t ex_p, wp, ce;
    logic [3:0] src_v, ex_has_k, km;
    int src_sc [4];
    int k1, k2, bsc, max_r;
    logic nwf, ncf, nkw, nkc;
    logic [U_SET_W-1:0] nws, ncs;
    logic [U_WAY_W-1:0] nww, ncw;
    logic [3:0] nsm;
    logic [1:0] nins_r, nage_d;
    logic [FTB_S0_TAG_W-1:0] nwt;
    btbx_pay_t nwp;

    rs  = rd_w18[U_SET_W-1:0]  ^ rd_w18[2*U_SET_W-1:U_SET_W];   rtg = rd_w18[U_SET_W +: FTB_S0_TAG_W];
    ws  = wr_w18[U_SET_W-1:0]  ^ wr_w18[2*U_SET_W-1:U_SET_W];   wtg = wr_w18[U_SET_W +: FTB_S0_TAG_W];
    cs  = clr_w18[U_SET_W-1:0] ^ clr_w18[2*U_SET_W-1:U_SET_W];  ctg = clr_w18[U_SET_W +: FTB_S0_TAG_W];

    // S0 read hit for delayed rd_q
    rhf = 0; rw = '0;
    for (int w = 0; w < FTB_S0_WAYS; w++) if (!rhf && g_v[rs][w] && (g_tg[rs][w] == rtg)) begin rhf = 1; rw = U_WAY_W'(w); end

    // Stage W0 with C1 -> RD -> W1 bypass
    vc = g_v[ws]; tc = g_tg[ws]; rc = g_rrpv[ws];
    if (gc_fire && gc_kway && (gc_set == ws)) vc[gc_way] = 1'b0;
    if (gr_valid && (gr_set == ws)) rc[gr_way] = uftb_excl3_rd_rrpv(rc[gr_way], gr_ah_cold, gr_aftb_hit);
    if (gw_fire && (gw_set == ws)) begin
      vc[gw_way] = 1'b1; tc[gw_way] = gw_tg;
      for (int w = 0; w < FTB_S0_WAYS; w++) begin
        int nr;
        nr = int'(rc[w]) + int'(gw_age_d);
        rc[w] = (nr >= 3) ? 2'd3 : 2'(nr);
      end
      rc[gw_way] = gw_ins_r;
    end
    hf = 0; invf = 0; sw = '0; age_d = 2'd0;
    for (int w = 0; w < FTB_S0_WAYS; w++) if (!invf && !vc[w]) begin invf = 1; sw = U_WAY_W'(w); end
    for (int w = 0; w < FTB_S0_WAYS; w++) if (!hf && vc[w] && (tc[w] == wtg)) begin hf = 1; sw = U_WAY_W'(w); end
    if (!hf && !invf) begin
      max_r = 0;
      for (int w = 0; w < FTB_S0_WAYS; w++) if (int'(rc[w]) > max_r) max_r = int'(rc[w]);
      age_d = 2'(3 - max_r);
      for (int w = 0; w < FTB_S0_WAYS; w++) begin
        if (int'(rc[w]) + int'(age_d) >= 3) begin sw = U_WAY_W'(w); break; end
      end
    end
    if (!hf) new_r = wr_is_ah_cold ? 2'd0 : 2'd2;
    else if (!wr_is_ah_cold && !wr_is_ff) new_r = rc[sw];
    else begin
      logic [1:0] br;
      br = wr_is_ah_cold ? 2'd0 : 2'd2;
      new_r = wr_tk ? ((rc[sw] < br) ? rc[sw] : br) : rc[sw];
    end

    ex_p = '0;
    if (hf) begin
      if (gw_fire && (gw_set == ws) && (gw_way == sw)) ex_p = gw_pay;
      else begin
        ex_p = g_pay[ws * FTB_S0_WAYS + sw];
        if (gc_fire && (gc_set == ws) && (gc_way == sw)) begin
          for (int k = 0; k < 3; k++) if (gc_smask[k]) ex_p.cs[k].valid = 1'b0;
          if (gc_smask[3]) ex_p.ts.valid = 1'b0;
          if (gc_kcar) ex_p.carried = 1'b0;
        end
      end
    end
    for (int k = 0; k < 3; k++) begin
      src_v[k]  = wr_pay.cs[k].valid;
      src_sc[k] = int'(wr_pay.cs[k].ctr) * 16 + (15 - int'(wr_pay.cs[k].offset));
      ex_has_k[k] = ex_p.cs[k].valid;
    end
    src_v[3]    = wr_pay.ts.valid;
    src_sc[3]   = ((wr_pay.ts.br_type != BR_DIRECT) ? 100 : int'(wr_pay.ts.ctr) * 16) + (15 - int'(wr_pay.ts.offset));
    ex_has_k[3] = ex_p.ts.valid;

    km = 4'b0;
    if (!wr_tk) begin
      logic match_ex;
      match_ex = (ex_p.ts.valid && (ex_p.ts.offset == wr_pref_off));
      for (int k = 0; k < 3; k++) if (ex_p.cs[k].valid && (ex_p.cs[k].offset == wr_pref_off)) match_ex = 1'b1;
      if (hf && match_ex) km = ex_has_k & src_v;
    end else begin
      k1 = -1;
      for (int k = 0; k < 4; k++) begin
        logic [3:0] koff;
        koff = (k == 3) ? wr_pay.ts.offset : wr_pay.cs[k].offset;
        if (src_v[k] && (koff == wr_pref_off)) begin k1 = k; break; end
      end
      if (k1 < 0) begin
        bsc = -1;
        for (int k = 0; k < 4; k++) if (src_v[k] && (src_sc[k] > bsc)) begin bsc = src_sc[k]; k1 = k; end
      end
      if (k1 >= 0) begin
        km[k1] = 1'b1;
        k2 = -1;
        if (hf) begin
          bsc = -1;
          for (int k = 0; k < 4; k++) if ((k != k1) && ex_has_k[k] && src_v[k] && (src_sc[k] > bsc)) begin bsc = src_sc[k]; k2 = k; end
        end
        if (k2 < 0) begin
          bsc = -1;
          for (int k = 0; k < 4; k++) if ((k != k1) && src_v[k] && (src_sc[k] > bsc)) begin bsc = src_sc[k]; k2 = k; end
        end
        if (k2 >= 0) km[k2] = 1'b1;
      end
    end
    // Independent 4-slot architectural payload (mirrors BpuFtb::build_uftb_ent directly!)
    wp = '0;
    begin
      logic hoff0;
      hoff0 = 1'b0;
      for (int k = 0; k < 3; k++) begin
        if (km[k]) begin
          wp.cs[k] = '{valid: 1'b1, offset: wr_pay.cs[k].offset, ctr: {wr_pay.cs[k].ctr[1], 1'b0}, off12: wr_pay.cs[k].off12};
          if (wr_pay.cs[k].offset == 4'd0) hoff0 = 1'b1;
        end
      end
      if (km[3]) begin
        wp.ts = '{valid: 1'b1, offset: wr_pay.ts.offset, is_rvc: wr_pay.ts.is_rvc, br_type: wr_pay.ts.br_type,
                  ctr: {wr_pay.ts.ctr[1], 1'b0}, is_far: wr_pay.ts.is_far, far_idx: wr_pay.ts.far_idx, tgt20: wr_pay.ts.tgt20};
        if (wr_pay.ts.offset == 4'd0) hoff0 = 1'b1;
      end
      wp.carried = hoff0 && wr_pay.carried;
    end
    nwf = wr_en && (|km) && (hf || wr_tk);
    nws = ws; nww = sw; nwt = wtg; nwp = wp; nins_r = new_r; nage_d = age_d;

    // Stage C0 with independent 4-slot mask & exact C1->W1 in-flight bypass (mirrors BPU_pipe.h!)
    cf = 0; cw = '0; ce = '0;
    for (int w = 0; w < FTB_S0_WAYS; w++) begin
      logic ev;
      logic [FTB_S0_TAG_W-1:0] etg;
      btbx_pay_t ep;
      if (gw_fire && (gw_set == cs) && (gw_way == U_WAY_W'(w))) begin
        ev = 1'b1; etg = gw_tg; ep = gw_pay;
      end else begin
        ev = g_v[cs][w]; etg = g_tg[cs][w]; ep = g_pay[cs * FTB_S0_WAYS + w];
        if (gc_fire && (gc_set == cs) && (gc_way == U_WAY_W'(w))) begin
          if (gc_kway) ev = 1'b0;
          for (int k = 0; k < 3; k++) if (gc_smask[k]) ep.cs[k].valid = 1'b0;
          if (gc_smask[3]) ep.ts.valid = 1'b0;
          if (gc_kcar) ep.carried = 1'b0;
        end
      end
      if (!cf && ev && (etg == ctg)) begin cf = 1'b1; cw = U_WAY_W'(w); ce = ep; end
    end
    sm = 4'b0; arem = 1'b0;
    if (cf) begin
      for (int k = 0; k < 3; k++) begin
        if (ce.cs[k].valid && (ce.cs[k].offset == clr_off)) sm[k] = 1'b1;
        else if (ce.cs[k].valid) arem = 1'b1;
      end
      if (ce.ts.valid && (ce.ts.offset == clr_off)) sm[3] = 1'b1;
      else if (ce.ts.valid) arem = 1'b1;
    end
    ncf = clr_en && cf && (|sm); ncs = cs; ncw = cw; nsm = sm; nkw = !arem; nkc = !arem || (clr_off == 4'd0);

    // Apply C1, then RD, then W1
    if (gc_fire) begin
      if (!(gw_fire && (gw_set == gc_set) && (gw_way == gc_way))) begin
        if (gc_kway) g_v[gc_set][gc_way] = 1'b0;
        for (int k = 0; k < 3; k++) if (gc_smask[k]) g_pay[gc_set * FTB_S0_WAYS + gc_way].cs[k].valid = 1'b0;
        if (gc_smask[3]) g_pay[gc_set * FTB_S0_WAYS + gc_way].ts.valid = 1'b0;
        if (gc_kcar) g_pay[gc_set * FTB_S0_WAYS + gc_way].carried = 1'b0;
      end
    end
    if (gr_valid) begin
      g_rrpv[gr_set][gr_way] = uftb_excl3_rd_rrpv(g_rrpv[gr_set][gr_way], gr_ah_cold, gr_aftb_hit);
    end
    if (gw_fire) begin
      for (int w = 0; w < FTB_S0_WAYS; w++) begin
        int nr;
        nr = int'(g_rrpv[gw_set][w]) + int'(gw_age_d);
        g_rrpv[gw_set][w] = (nr >= 3) ? 2'd3 : 2'(nr);
      end
      g_rrpv[gw_set][gw_way] = gw_ins_r;
      g_v[gw_set][gw_way]    = 1'b1;
      g_tg[gw_set][gw_way]   = gw_tg;
      g_pay[gw_set * FTB_S0_WAYS + gw_way] = gw_pay;
    end

    gr_valid = rd_touch_en && rhf;
    if (rhf) begin gr_ah_cold = rd_ah_cold; gr_aftb_hit = rd_aftb_hit; gr_set = rs; gr_way = rw; end
    gw_fire = nwf; if (nwf) begin gw_set = nws; gw_way = nww; gw_tg = nwt; gw_pay = nwp; gw_ins_r = nins_r; gw_age_d = nage_d; end
    gc_fire = ncf; if (ncf) begin gc_set = ncs; gc_way = ncw; gc_smask = nsm; gc_kway = nkw; gc_kcar = nkc; end
  endtask

  task automatic uftb_check_and_step(
    input string tag,
    input logic rd_touch_en, input logic rd_ah_cold, input logic rd_aftb_hit, input logic [17:0] rd_w18,
    input logic wr_en, input logic [17:0] wr_w18, input btbx_pay_t wr_pay, input logic wr_tk,
    input logic wr_is_ff, input logic wr_is_ah_cold, input logic [3:0] wr_pref_off,
    input logic clr_en, input logic [17:0] clr_w18, input logic [3:0] clr_off
  );
    logic [U_SET_W-1:0]      rs;
    logic [FTB_S0_TAG_W-1:0] rtg;
    logic                    exp_hit;
    btbx_pay_t               exp_4s, got_4s;
    ftb0_pre_t               exp_pre;

    u_rd_w18 = rd_w18; u_rd_touch_en = rd_touch_en; u_rd_ah_cold = rd_ah_cold; u_rd_aftb_hit = rd_aftb_hit;
    u_wr_en = wr_en; u_wr_w18 = wr_w18; u_wr_pay = wr_pay; u_wr_has_taken = wr_tk;
    u_wr_is_ff = wr_is_ff; u_wr_is_ah_cold = wr_is_ah_cold; u_wr_pref_off = wr_pref_off;
    u_clr_en = clr_en; u_clr_w18 = clr_w18; u_clr_off = clr_off;
    #1;

    rs = rd_w18[U_SET_W-1:0] ^ rd_w18[2*U_SET_W-1:U_SET_W]; rtg = rd_w18[U_SET_W +: FTB_S0_TAG_W];
    exp_hit = 1'b0; exp_4s = '0;
    for (int w = 0; w < FTB_S0_WAYS; w++) begin
      if (!exp_hit && g_v[rs][w] && (g_tg[rs][w] == rtg)) begin
        exp_hit = 1'b1; exp_4s = g_pay[rs * FTB_S0_WAYS + w];
      end
    end
    if (u_rd_hit !== exp_hit)
      fail_msg($sformatf("uFTB %s rd_hit mismatch got=%0b exp=%0b", tag, u_rd_hit, exp_hit));
    if (exp_hit) begin
      if (!u_rd_pay.s0.valid && !u_rd_pay.s1.valid)
        fail_msg($sformatf("uFTB %s zombie valid entry with 0 valid slots!", tag));
      got_4s = unpack_uftb_to_4slot(u_rd_pay);
      if (got_4s.carried !== exp_4s.carried)
        fail_msg($sformatf("uFTB %s carried mismatch got=%0b exp=%0b", tag, got_4s.carried, exp_4s.carried));
      for (int k = 0; k < 3; k++) begin
        if (got_4s.cs[k].valid !== exp_4s.cs[k].valid)
          fail_msg($sformatf("uFTB %s cs[%0d].valid mismatch got=%0b exp=%0b", tag, k, got_4s.cs[k].valid, exp_4s.cs[k].valid));
        if (exp_4s.cs[k].valid && (got_4s.cs[k] !== exp_4s.cs[k]))
          fail_msg($sformatf("uFTB %s cs[%0d] data mismatch got=%0h exp=%0h", tag, k, got_4s.cs[k], exp_4s.cs[k]));
      end
      if (got_4s.ts.valid !== exp_4s.ts.valid)
        fail_msg($sformatf("uFTB %s ts.valid mismatch got=%0b exp=%0b", tag, got_4s.ts.valid, exp_4s.ts.valid));
      if (exp_4s.ts.valid && (got_4s.ts !== exp_4s.ts))
        fail_msg($sformatf("uFTB %s ts data mismatch got=%0h exp=%0h", tag, got_4s.ts, exp_4s.ts));
      exp_pre = make_ftb0_pre(rd_w18[11:0], u_rd_pay);
      if (u_rd_pay.s0.valid &&
          ((u_rd_pre.f_lo0 !== exp_pre.f_lo0) || (u_rd_pre.carry0 !== exp_pre.carry0) ||
           (u_rd_pre.off_in_rng[0] !== exp_pre.off_in_rng[0])))
        fail_msg($sformatf("uFTB %s pre s0 mismatch", tag));
      if (u_rd_pay.s1.valid &&
          ((u_rd_pre.f_lo1 !== exp_pre.f_lo1) || (u_rd_pre.carry1 !== exp_pre.carry1) ||
           (u_rd_pre.off_in_rng[1] !== exp_pre.off_in_rng[1])))
        fail_msg($sformatf("uFTB %s pre s1 mismatch", tag));
      if (u_rd_pay.s0.valid && u_rd_pay.s1.valid &&
          ((u_rd_pre.s1_before_s0 !== exp_pre.s1_before_s0) || (u_rd_pre.off_neq !== exp_pre.off_neq)))
        fail_msg($sformatf("uFTB %s pre order mismatch", tag));
    end
    step_uftb_golden(rd_touch_en, rd_ah_cold, rd_aftb_hit, rd_w18,
                     wr_en, wr_w18, wr_pay, wr_tk, wr_is_ff, wr_is_ah_cold, wr_pref_off,
                     clr_en, clr_w18, clr_off);
    @(posedge clk); #1;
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
    $display("PASS [1/5] algebraic fold3: %0d/%0d bit-exact", N_FOLD, N_FOLD);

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
    $display("PASS [2/5] bpu_ftb_tab FarHi-16 + off12 + carried + slot-3 rescue + clr FSM");

    // =========================================================================
    // TEST 3a: Directed uFTB W1/C0 & C1/C0 & C1/W0 hazard stress tests
    //   (a) orig_slot repacking under concurrent W1+C0
    //   (b) same-way tag swap / eviction under concurrent W1+C0
    //   (c) partial slot clear with carried & ftb0_pre_t + back-to-back C1+C0 zero-zombie
    //   (d) W0 seeing in-flight C1 partial clear
    // =========================================================================
    do_reset();
    begin
      btbx_pay_t dp0, dp1, dp2;
      logic [17:0] w_a, w_b, w_c, w_d;
      // All in set 0: lo5 == tg[4:0]
      w_a = {13'h001, 5'h01};
      w_b = {13'h009, 5'h09};
      w_c = {13'h00a, 5'h0a};
      w_d = {13'h00b, 5'h0b};

      // (a) orig_slot=1 (off=4) initially packed in s0; W1 repacks orig_slot=0 (off=2,s0) + orig_slot=1 (off=4,s1);
      //     concurrent C0 clears off=4 -> MUST leave orig_slot=0 alive with exact carried/pre!
      dp0 = '0;
      dp0.cs[1] = '{valid: 1'b1, offset: 4'd4, ctr: 2'd3, off12: 12'h012};
      uftb_check_and_step("dirA_wr1", 0,0,0,w_a, 1,w_a,dp0,1,0,1,4'd4, 0,0,0);
      uftb_check_and_step("dirA_fl1", 0,0,0,w_a, 0,0,'0,0,0,0,0,       0,0,0);
      dp1 = dp0;
      dp1.cs[0] = '{valid: 1'b1, offset: 4'd2, ctr: 2'd2, off12: 12'h024};
      uftb_check_and_step("dirA_w0_repack", 0,0,0,w_a, 1,w_a,dp1,1,0,1,4'd2, 0,0,0);
      uftb_check_and_step("dirA_w1_plus_c0", 0,0,0,w_a, 0,0,'0,0,0,0,0, 1,w_a,4'd4);
      uftb_check_and_step("dirA_c1_commit", 0,0,0,w_a, 0,0,'0,0,0,0,0, 0,0,0);
      uftb_check_and_step("dirA_verify",    0,0,0,w_a, 0,0,'0,0,0,0,0, 0,0,0);
      if (!u_rd_hit || !u_rd_pay.s0.valid || u_rd_pay.s1.valid || (u_rd_pay.s0.orig_slot != 2'd0))
        fail_msg("dirA orig_slot repack under W1+C0 failed!");

      // (b) Fill all 8 ways of set 0 (w_a in way 0 w/ rrpv=2), evict way 0 with w_b while C0 clears w_a!
      do_reset();
      for (int i = 0; i < FTB_S0_WAYS; i++) begin
        logic [17:0] wi;
        wi = {13'(i + 1), 5'(i + 1)};
        dp0 = '0;
        dp0.cs[0] = '{valid: 1'b1, offset: 4'd4, ctr: 2'd3, off12: 12'h008 + 12'(i)};
        uftb_check_and_step("dirB_fill", 0,0,0,wi, 1,wi,dp0,1,1,0,4'd4, 0,0,0);
      end
      uftb_check_and_step("dirB_drain", 0,0,0,w_a, 0,0,'0,0,0,0,0, 0,0,0);
      dp1 = '0;
      dp1.cs[0] = '{valid: 1'b1, offset: 4'd4, ctr: 2'd3, off12: 12'h077};
      uftb_check_and_step("dirB_w0_evict", 0,0,0,w_b, 1,w_b,dp1,1,1,0,4'd4, 0,0,0);
      uftb_check_and_step("dirB_w1_plus_c0", 0,0,0,w_b, 0,0,'0,0,0,0,0, 1,w_a,4'd4);
      uftb_check_and_step("dirB_c1_commit",  0,0,0,w_b, 0,0,'0,0,0,0,0, 0,0,0);
      uftb_check_and_step("dirB_verify",     0,0,0,w_b, 0,0,'0,0,0,0,0, 0,0,0);
      if (!u_rd_hit || !u_rd_pay.s0.valid || (u_rd_pay.s0.off12 != 12'h077))
        fail_msg("dirB same-way tag swap under W1+C0 corrupted new tag!");

      // (c) Partial clear with carried=1 & ftb0_pre_t + back-to-back C1+C0 zero-zombie!
      do_reset();
      dp2 = '0;
      dp2.carried = 1'b1;
      dp2.cs[0]   = '{valid: 1'b1, offset: 4'd0, ctr: 2'd3, off12: 12'hffc};
      dp2.ts      = '{valid: 1'b1, offset: 4'd6, is_rvc: 1'b1, br_type: BR_CALL, ctr: 2'd3, is_far: 1'b0, far_idx: 4'd0, tgt20: 20'h01234};
      uftb_check_and_step("dirC1_w0",    0,0,0,w_c, 1,w_c,dp2,1,0,1,4'd0, 0,0,0);
      uftb_check_and_step("dirC1_w1_c0", 0,0,0,w_c, 0,0,'0,0,0,0,0,       1,w_c,4'd6);
      uftb_check_and_step("dirC1_c1",    0,0,0,w_c, 0,0,'0,0,0,0,0,       0,0,0);
      uftb_check_and_step("dirC1_ver",   0,0,0,w_c, 0,0,'0,0,0,0,0,       0,0,0);
      if (!u_rd_hit || !u_rd_pay.carried || !u_rd_pay.s0.valid || u_rd_pay.s1.valid)
        fail_msg("dirC1 partial clear off!=0 broke carried or s0!");
      uftb_check_and_step("dirC2_w0",     0,0,0,w_c, 1,w_c,dp2,1,0,1,4'd0, 0,0,0);
      uftb_check_and_step("dirC2_w1",     0,0,0,w_c, 0,0,'0,0,0,0,0,       0,0,0);
      uftb_check_and_step("dirC2_c0_o0",  0,0,0,w_c, 0,0,'0,0,0,0,0,       1,w_c,4'd0);
      uftb_check_and_step("dirC2_c1_c0",  0,0,0,w_c, 0,0,'0,0,0,0,0,       1,w_c,4'd6);
      uftb_check_and_step("dirC2_c1_end", 0,0,0,w_c, 0,0,'0,0,0,0,0,       0,0,0);
      uftb_check_and_step("dirC2_ver",    0,0,0,w_c, 0,0,'0,0,0,0,0,       0,0,0);
      if (u_rd_hit)
        fail_msg("dirC2 back-to-back C1+C0 left a zombie valid entry!");

      // (d) W0 seeing in-flight C1 partial clear: write off=2 & off=4, clear off=4, next cycle non-taken W0 pref_off=4!
      dp1 = '0;
      dp1.cs[0] = '{valid: 1'b1, offset: 4'd2, ctr: 2'd2, off12: 12'h024};
      dp1.cs[1] = '{valid: 1'b1, offset: 4'd4, ctr: 2'd3, off12: 12'h012};
      uftb_check_and_step("dirD_w0",      0,0,0,w_d, 1,w_d,dp1,1,0,1,4'd2, 0,0,0);
      uftb_check_and_step("dirD_w1",      0,0,0,w_d, 0,0,'0,0,0,0,0,       0,0,0);
      uftb_check_and_step("dirD_c0",      0,0,0,w_d, 0,0,'0,0,0,0,0,       1,w_d,4'd4);
      uftb_check_and_step("dirD_c1_w0",   0,0,0,w_d, 1,w_d,dp1,0,0,0,4'd4, 0,0,0);
      uftb_check_and_step("dirD_drain1",  0,0,0,w_d, 0,0,'0,0,0,0,0,       0,0,0);
      uftb_check_and_step("dirD_ver",     0,0,0,w_d, 0,0,'0,0,0,0,0,       0,0,0);
    end
    $display("PASS [3a/5] bpu_uftb directed W1/C0 repack + tag-swap + partial-clear/carried/pre + C1/C0 + C1/W0 hazards");

    // =========================================================================
    // TEST 3b: bpu_uftb 100,000-cycle lockstep randomized Compact 2-Slot 32x8w EXCL3 W0/C0/RD/W1/C1 eq
    // =========================================================================
    do_reset();
    for (int cyc = 0; cyc < N_UFTB; cyc++) begin
      logic [4:0]  hot_s, r_lo5, w_lo5, c_lo5;
      logic [3:0]  r_tg4, w_tg4, c_tg4;
      logic [17:0] r_w, w_w, c_w;
      btbx_pay_t   wp;
      logic        we, wtk, wff, wcd, ce, rte, rcd, rah;
      logic [3:0]  wpo, coff;

      hot_s = {4'd0, 1'($urandom(seed))};
      r_tg4 = 4'($urandom(seed)); r_lo5 = hot_s ^ {1'b0, r_tg4}; r_w = {9'd0, r_tg4, r_lo5};
      w_tg4 = 4'($urandom(seed)); w_lo5 = hot_s ^ {1'b0, w_tg4}; w_w = {9'd0, w_tg4, w_lo5};
      c_tg4 = 4'($urandom(seed)); c_lo5 = hot_s ^ {1'b0, c_tg4}; c_w = {9'd0, c_tg4, c_lo5};
      rte   = ($urandom(seed) % 100) < 80;
      rcd   = ($urandom(seed) % 100) < 35;
      rah   = !rcd && (($urandom(seed) % 100) < 60);
      we    = ($urandom(seed) % 100) < 70;
      wff   = ($urandom(seed) % 100) < 40;
      wcd   = ($urandom(seed) % 100) < 50;
      wtk   = wff ? 1'b1 : (wcd && (($urandom(seed) % 100) < 65));
      wpo   = 4'($urandom(seed) % 4);
      ce    = ($urandom(seed) % 100) < 45;
      coff  = 4'($urandom(seed) % 4);
      wp    = '0;
      wp.carried = 1'($urandom(seed));
      for (int k = 0; k < 3; k++) begin
        wp.cs[k] = '{valid: 1'($urandom(seed)), offset: 4'(k), ctr: 2'($urandom(seed)), off12: 12'($urandom(seed))};
      end
      wp.ts = '{valid: 1'($urandom(seed)), offset: 4'd3, is_rvc: 1'($urandom(seed)), br_type: 3'($urandom(seed) % 7),
                ctr: 2'($urandom(seed)), is_far: 1'($urandom(seed)), far_idx: 4'($urandom(seed)), tgt20: 20'($urandom(seed))};

      uftb_check_and_step($sformatf("cyc=%0d", cyc), rte, rcd, rah, r_w,
                          we, w_w, wp, wtk, wff, wcd, wpo,
                          ce, c_w, coff);
    end
    $display("PASS [3b/5] bpu_uftb Compact 2-Slot 32x8w EXCL3 W0/C0/RD/W1/C1 lockstep: %0d/%0d cycles 4-slot bit-exact", N_UFTB, N_UFTB);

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
    e_ftb0_pay.s0      = '{valid: 1'b1, offset: 4'd0, bias: 1'b1, orig_slot: 2'd0, off12: 12'hff0}; // -16 hw from base-2 = 0x8001_ffde
    e_ftb0_pay.s1      = '{valid: 1'b1, offset: 4'd4, bias: 1'b1, orig_slot: 2'd3, is_rvc: 1'b0, br_type: BR_CALL,
                           is_far: 1'b1, far_idx: 4'd5, tgt20: 20'h12345};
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
    e_s2_ftb_ent = '0;
    e_s2_ftb_ent.valid       = 1'b1;
    e_s2_ftb_ent.pay.carried = 1'b1;
    e_s2_ftb_ent.pay.cs[0]   = '{valid: 1'b1, offset: 4'd0, ctr: 2'd3, off12: 12'hff0};
    e_s2_ftb_ent.pay.ts      = '{valid: 1'b1, offset: 4'd4, is_rvc: 1'b0, br_type: BR_CALL,
                                 ctr: 2'd3, is_far: 1'b1, far_idx: 4'd5, tgt20: 20'h12345};
    #1;
    if (e_fin_diff || !e_fin.taken || (e_fin.next !== e_g0.next) || (e_fin.hbits !== e_g0.hbits))
      fail_msg($sformatf("S2 carried off12 Cut A2 failed: fin_diff=%0b next=%0h", e_fin_diff, e_fin.next));

    // Case B: Slot0 becomes NOT taken in S2 -> Slot3 FarHi BR_CALL wins -> fin_diff=1, direct slot-3 RAS push!
    // Also perturb S0 ftb0_pay.s1.tgt20 so S2 MUST compute fold3_tgt20 from s2_ftb_ent (no S0->S2 cross-bleed!).
    e_ftb0_pay.s1.tgt20        = 20'h54321;
    e_s2_ftb_ent.pay.cs[0].ctr = 2'd0;
    #1;
    if (!e_fin_diff || !e_fin.taken || (e_fin.slot !== 4'd4) || e_fin.carried ||
        (e_fin.next !== sv39_unpack({18'h3f_ffe, 20'h12345})) ||
        (e_fin.ras_op !== 2'd1) || (e_fin.ras_val !== 64'h0000_0000_8002_000c) ||
        (e_fin.hbits !== hsym_of(64'h0000_0000_8002_0008, sv39_unpack({18'h3f_ffe, 20'h12345}))))
      fail_msg($sformatf("S2 FarHi BR_CALL override failed: diff=%0b next=%0h ras_op=%0d ras_val=%0h",
                         e_fin_diff, e_fin.next, e_fin.ras_op, e_fin.ras_val));
    // Also verify S0 direct slot-3 FarHi BR_CALL matches S2 with fin_diff=0
    e_ftb0_pay.s1.tgt20 = 20'h12345;
    e_ftb0_pay.s0.bias  = 1'b0;
    #1;
    e_r1.g = e_g0;
    #1;
    if (e_fin_diff || !e_g0.taken || (e_g0.ras_op !== 2'd1) || (e_g0.ras_val !== 64'h0000_0000_8002_000c) ||
        (e_g0.next !== sv39_unpack({18'h3f_ffe, 20'h12345})))
      fail_msg("S0/S2 FarHi BR_CALL match failed");
    // Case C: mid-page base (0x8002_0010) must allow offset=10 (4KB-page block_bnd -> nslots=16, NOT 32B clamp!)
    e_s0_base          = 64'h0000_0000_8002_0010;
    e_s0_bnd           = block_bnd(e_s0_base);
    e_ftb0_pay         = '0;
    e_ftb0_pay.s0      = '{valid: 1'b1, offset: 4'd10, bias: 1'b1, orig_slot: 2'd0, off12: 12'h004};
    #1;
    if (!e_g0.taken || (e_g0.slot !== 4'd10))
      fail_msg($sformatf("S0 mid-page block_bnd off=10 failed: taken=%0b slot=%0d", e_g0.taken, e_g0.slot));
    $display("PASS [4/5] bpu_eval S0/S2 off12 + FarHi-16 + carried + direct slot-3 RAS + Cut A2");

    // =========================================================================
    // TEST 5: 100,000-case randomized + Sv39 boundary equivalence of ftb_upsert_branch
    //         (fast 4b/12b rescue + parallel far_eq + balanced min_c + parallel ent_changed)
    // =========================================================================
    for (int t = 0; t < N_FOLD; t++) begin
      logic [FTB_VA_BITS-1:0] b_va, bpc_va, tgt_va, old_t_va;
      logic [63:0]            base64;
      ftb_ent_t               cur_e;
      ftb_br_upd_t            bu;
      far_hi_state_t          fst;
      ftb_upd_pre_t           pre_v;
      ftb_far_eq_t            feq_v;
      logic [FTB_FAR_W-1:0]   fsel;
      ftb_upsert_res_t        got_r, exp_r;
      logic signed [15:0]     rel;

      // Stress Sv39 sign-wrap, 4KB/2MB page wrap, and random addresses
      case (t % 16)
        0:  b_va = 38'h00_0000_0000;
        1:  b_va = 38'h00_0000_0ff8;
        2:  b_va = 38'h1f_ffff_f000;
        3:  b_va = 38'h1f_ffff_fff8;
        4:  b_va = 38'h20_0000_0000;
        5:  b_va = 38'h20_0000_0ff8;
        6:  b_va = 38'h3f_ffff_f000;
        7:  b_va = 38'h3f_ffff_fff8;
        8:  b_va = {18'($urandom), 8'hff, 8'hff, 4'($urandom)};
        9:  b_va = {18'($urandom), 8'h00, 12'h000};
        10: b_va = {18'($urandom), 8'hff, 12'h000};
        11: b_va = {18'($urandom), 8'h00, 8'hff, 4'($urandom)};
        default: b_va = 38'({$urandom, $urandom});
      endcase
      base64 = sv39_unpack(b_va);

      fst = '0;
      fst.valid = 16'($urandom);
      for (int i = 0; i < 16; i++) begin
        case ((t + i) % 5)
          0: fst.hi18[i] = b_va[37:20];
          1: fst.hi18[i] = b_va[37:20] + 18'd1;
          2: fst.hi18[i] = b_va[37:20] - 18'd1;
          default: fst.hi18[i] = 18'($urandom);
        endcase
      end

      cur_e = '0;
      cur_e.valid       = 1'b1;
      cur_e.tag         = 13'($urandom);
      cur_e.pay.carried = 1'($urandom);
      for (int k = 0; k < 3; k++) begin
        cur_e.pay.cs[k] = '{valid: 1'($urandom), offset: 4'($urandom), ctr: 2'($urandom), off12: 12'($urandom)};
      end
      // Frequently place a near-boundary BR_DIRECT in slot 3 to stress rescue
      rel = 16'($signed(13'($urandom % 4160)) - 13'sd2080);
      old_t_va = b_va + FTB_VA_BITS'($signed(rel));
      cur_e.pay.ts = '{
        valid:   1'($urandom | (t[0])),
        offset:  (t[2:1] == 2'd0) ? 4'd0 : 4'($urandom),
        is_rvc:  1'($urandom),
        br_type: (t[1]) ? BR_DIRECT : 3'($urandom % 6),
        ctr:     2'($urandom),
        is_far:  1'($urandom),
        far_idx: 4'($urandom),
        tgt20:   (t[2]) ? old_t_va[19:0] : 20'($urandom)
      };
      if (t[2] && cur_e.pay.ts.is_far) begin
        fst.valid[cur_e.pay.ts.far_idx] = 1'b1;
        fst.hi18[cur_e.pay.ts.far_idx]  = old_t_va[37:20];
      end

      bu = '0;
      bu.offset     = (t[3:2] == 2'd0) ? 4'd0 : 4'($urandom);
      bu.carried    = (bu.offset == 4'd0) ? 1'($urandom) : 1'b0;
      bu.is_rvc     = 1'($urandom);
      bu.br_type    = (t[0]) ? BR_DIRECT : ((t[1]) ? BR_JAL : ((t[2]) ? BR_CALL : BR_RET));
      bu.actual_dir = 1'($urandom);
      bpc_va        = (bu.offset == 4'd0 && bu.carried) ? (b_va - 38'd1) : (b_va + 38'(bu.offset));
      tgt_va        = (t[3]) ? (bpc_va + FTB_VA_BITS'($signed(rel))) : 38'({$urandom, $urandom});
      bu.target     = sv39_unpack(tgt_va);
      fsel          = 4'($urandom);

      pre_v = ftb_make_upd_pre(b_va, bpc_va, tgt_va, bu.br_type, bu.actual_dir);
      feq_v = ftb_make_far_eq(b_va, fst);
      got_r = ftb_upsert_branch(base64, cur_e, bu, pre_v, fst.valid, feq_v, fsel);
      exp_r = golden_upsert_branch(base64, cur_e, bu, fst, fsel);
      if (got_r !== exp_r)
        fail_msg($sformatf("ftb_upsert_branch mismatch t=%0d got_chg=%0b exp_chg=%0b got_ent=%0h exp_ent=%0h",
                           t, got_r.ent_changed, exp_r.ent_changed, got_r.ent, exp_r.ent));
    end
    $display("PASS [5/5] ftb_upsert_branch: %0d/%0d bit-exact (rescue + far_eq + min_c + ent_changed)", N_FOLD, N_FOLD);

    $display("ALL tb_btbx CHECKS PASSED");
    $finish;
  end

endmodule
`default_nettype wire
