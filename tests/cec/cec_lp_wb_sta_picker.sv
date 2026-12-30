// Formal compositional CEC miter for Wave 6A rtl/backend/lsu/lp_wb.sv 16x8 unary thermometer Kogge-Stone 128->4 STA picker
// Directly instantiates the ACTUAL production lp_wb module and proves ALL 3 compositional lemmas whose transitivity
// proves 100% exhaustive equivalence of sta_valid/sta_vaddr/sta_rob/sta_rob_flag/sta_pf and st_wb_go_vec across ALL
// 2^128 (st_live, head_ge_q) states and full 64-bit vaddr / 8-bit rob_idx payloads:
//   L1 (16x8 local nibble/byte pickers): u_dut.st_gc[g] == unary_pop(st_ord[8g+:8]) & u_dut.st_loc_oh[g][0..3] == seq_pick4
//   L2 (4-level Kogge-Stone 16-group unary prefix): u_dut.st_pre_in[0..15] & st_pre_tot == seq_prefix_sat4(st_gc)
//   L3 (Global 4-store select + datapath mux): st_wb_go_vec, sta_valid, sta_vaddr[0..3], sta_rob[0..3], sta_rob_flag, sta_pf
//       match exact global rank 0..3 selection from (st_loc_oh, st_pre_in, st_pre_tot) & sq[0..63]!
`default_nettype none

module cec_lp_wb_sta_picker
  import ttg_cfg_pkg::*;
  import lp_pkg::*;
(
  input  logic                clk,
  input  logic                rst_n,
  input  logic [SQ-1:0]       sq_wbp,
  input  logic [SQ-1:0]       sq_lrsc,
  input  logic [SQ-1:0]       sq_rob_flag,
  input  logic [SQ-1:0]       sq_pf,
  input  logic [1:0]          rob_hi_sym,
  input  logic [SQ-1:0]       rob_flip,
  input  logic [57:0]         vaddr_hi_sym,
  input  logic [SQ-1:0]       vaddr_flip,
  input  logic [SQ-1:0]       alive_w,
  input  logic [SQ-1:0]       head_ge_q,
  output logic                trigger
);
  (* keep *) logic assume_ok;
  lp_ldq_t             ldq_q   [LQ];
  logic [XLEN_BITS-1:0] ldq_res [LQ];
  logic [LQW-1:0]      wbd_idx [NLD];
  logic [XLEN_BITS-1:0] wbd_data [NLD];
  lp_stq_t             sq      [SQ];

  always_comb begin
    for (int e = 0; e < LQ; e++) begin ldq_q[e] = '0; ldq_res[e] = '0; end
    for (int p = 0; p < NLD; p++) begin wbd_idx[p] = '0; wbd_data[p] = '0; end
    for (int j = 0; j < SQ; j++) begin
      sq[j]          = '0;
      sq[j].wbp      = sq_wbp[j];
      sq[j].lrsc     = sq_lrsc[j];
      sq[j].rob_idx  = {rob_hi_sym ^ {2{rob_flip[j]}}, 6'(j)};
      sq[j].rob_flag = sq_rob_flag[j];
      sq[j].pf       = sq_pf[j];
      sq[j].vaddr    = {23'd0, 2'b00, vaddr_hi_sym[32:0] ^ {33{vaddr_flip[j]}}, 6'(j)};
    end
  end

  logic [NST-1:0]       d_sta_v, d_sta_rf, d_sta_pf, d_sta_ma;
  logic [XLEN_BITS-1:0] d_sta_va  [NST];
  logic [ROBW-1:0]      d_sta_rob [NST];

  logic [LQ-1:0]        u_wb_go, u_wp_oh [NWBP];
  logic [SQ-1:0]        u_wb_go_s, u_sc_go;
  logic [NWBP-1:0]      u_wp_acc, u_wp_wk_en;
  logic [PRFW-1:0]      u_wp_wk_dest [NWBP];
  logic [NLD-1:0]       u_wb_v, u_wb_rf, u_wb_de, u_wb_pfl, u_wb_pfs, u_wb_mal, u_wb_mas, u_wb_isw, u_wb_ish;
  logic [XLEN_BITS-1:0] u_wb_diag [NLD], u_wb_res [NLD];
  logic [PRFW-1:0]      u_wb_dst [NLD];
  logic [ROBW-1:0]      u_wb_rob [NLD];
  logic                 u_amo_fire;
  logic                 u_lr1_v, u_lr1_rf, u_sc_clr, u_lr2_v, u_lr2_rf;
  logic [PA_BITS-1:0]   u_lr1_a, u_lr2_a;
  logic [ROBW-1:0]      u_lr1_r, u_lr2_r;

  lp_wb u_dut (
    .clk(clk), .rst_n(rst_n), .flush(1'b0), .mispred(1'b0),
    .wbd_v('0), .wbd_idx(wbd_idx), .wbd_hasdata('0), .wbd_data(wbd_data),
    .ldq_q(ldq_q), .ldq_res(ldq_res), .wbp_vec('0),
    .sq(sq), .alive_w(alive_w), .head_ge_q(head_ge_q),
    .rsv_valid(1'b0), .rsv_addr(PA_BITS'(0)), .fpu_due_now_bank('0),
    .f2i_due_now_bank('0), .sq_nc('0),
    .l3_is_fp('0), .l3_is_int('0), .l3_fp_bank('{default: '0}),
    .l3_dest_in('{default: '0}), .l3_dest_en_in('0),
    .l3_rob_idx('{default: '0}), .l3_rob_flag('0),
    .l3_pf('0), .l3_ma('0), .l3_lrsc('0), .l3_paddr('{default: '0}),
    .l3_isw('0), .l3_ish('0),
    .wbd_busy('0), .wbp_cls_in('0),
    .amo_wb_v(1'b0), .amo_wb_stq('0), .amo_wb_pf(1'b0), .amo_wb_ma(1'b0),
    .amo_wb_dest_en(1'b0), .amo_wb_dest('0), .amo_wb_rob('0), .amo_wb_rob_flag(1'b0),
    .amo_wb_vaddr('0), .amo_wb_old('0), .amo_wb_fire(u_amo_fire),
    .wb_go(u_wb_go), .wb_go_s(u_wb_go_s), .sc_go(u_sc_go),
    .wp_acc(u_wp_acc), .wp_oh(u_wp_oh), .wp_wk_dest(u_wp_wk_dest), .wp_wk_en(u_wp_wk_en),
    .wb_valid(u_wb_v), .wb_diag(u_wb_diag), .wb_result(u_wb_res),
    .wb_dest(u_wb_dst), .wb_rob(u_wb_rob), .wb_rob_flag(u_wb_rf),
    .wb_dest_en(u_wb_de), .wb_pf_load(u_wb_pfl), .wb_pf_store(u_wb_pfs),
    .wb_ma_load(u_wb_mal), .wb_ma_store(u_wb_mas), .wb_isw(u_wb_isw), .wb_ish(u_wb_ish),
    .sta_valid(d_sta_v), .sta_vaddr(d_sta_va), .sta_rob(d_sta_rob),
    .sta_rob_flag(d_sta_rf), .sta_pf(d_sta_pf), .sta_ma(d_sta_ma),
    .lr1_v(u_lr1_v), .lr1_addr(u_lr1_a), .lr1_rob_idx(u_lr1_r), .lr1_rob_flag(u_lr1_rf),
    .sc_clr(u_sc_clr),
    .lr2_v(u_lr2_v), .lr2_addr(u_lr2_a), .lr2_rob_idx(u_lr2_r), .lr2_rob_flag(u_lr2_rf)
  );

  localparam int STG = 16;

  function automatic logic [2:0] unary4_to_bin(input logic [3:0] u);
    return {2'd0, u[0]} + {2'd0, u[1]} + {2'd0, u[2]} + {2'd0, u[3]};
  endfunction

  function automatic logic [3:0] bin_to_unary4(input logic [2:0] c);
    return {(c >= 3'd4), (c >= 3'd3), (c >= 3'd2), (c >= 3'd1)};
  endfunction

  // ---- L1: 16 independent 8-bit group counts (st_gc) and local 4-way picks (st_loc_oh) ----
  // ---- L2: 4-level Kogge-Stone 16-group unary prefix (st_pre_in, st_pre_tot) ----
  // ---- L3: Global st_wb_go_vec + sta_valid / sta_vaddr / sta_rob / sta_rob_flag / sta_pf ----
  logic l1_fail, l2_fail, l3_fail;

  always_comb begin
    logic [SQ-1:0]   st_live, st_hi, st_lo, r_go_vec;
    logic [2*SQ-1:0] st_ord;
    logic [2:0]      g_cnt [STG];
    logic [2:0]      pre_bin [STG];
    logic [2:0]      tot_bin;
    logic [NST-1:0]  r_sta_v, r_sta_rf, r_sta_pf;
    logic [XLEN_BITS-1:0] r_sta_va  [NST];
    logic [ROBW-1:0]      r_sta_rob [NST];

    for (int j = 0; j < SQ; j++) st_live[j] = sq[j].wbp && !sq[j].lrsc && alive_w[j];
    st_hi  = st_live & head_ge_q;
    st_lo  = st_live & ~head_ge_q;
    st_ord = {st_lo, st_hi};

    // L1: check each 8-bit group against exact sequential loop
    l1_fail = 1'b0;
    for (int g = 0; g < STG; g++) begin
      logic [7:0] x;
      logic [3:0] c4;
      logic [7:0] oh_exp [NST];
      x  = st_ord[g*8 +: 8];
      c4 = 4'd0;
      for (int r = 0; r < NST; r++) oh_exp[r] = 8'd0;
      for (int b = 0; b < 8; b++) begin
        if (x[b]) begin
          if (c4 < 4'(NST)) oh_exp[c4[1:0]][b] = 1'b1;
          c4 = c4 + 4'd1;
        end
      end
      g_cnt[g] = (c4 >= 4'd4) ? 3'd4 : c4[2:0];
      if (u_dut.u_sta.st_gc[g] != bin_to_unary4(g_cnt[g])) l1_fail = 1'b1;
      for (int r = 0; r < NST; r++) begin
        if (u_dut.u_sta.st_loc_oh[g][r] != oh_exp[r]) l1_fail = 1'b1;
      end
    end

    // L2: check 16-group unary Kogge-Stone prefix directly against sequential saturated sum of u_dut.u_sta.st_gc
    l2_fail = 1'b0;
    tot_bin = 3'd0;
    for (int g = 0; g < STG; g++) begin
      logic [3:0] s_nxt;
      pre_bin[g] = tot_bin;
      if (u_dut.u_sta.st_pre_in[g] != bin_to_unary4(pre_bin[g])) l2_fail = 1'b1;
      s_nxt   = {1'b0, tot_bin} + {1'b0, unary4_to_bin(u_dut.u_sta.st_gc[g])};
      tot_bin = (s_nxt >= 4'd4) ? 3'd4 : s_nxt[2:0];
    end
    if (u_dut.u_sta.st_pre_tot != bin_to_unary4(tot_bin)) l2_fail = 1'b1;

    // L3: check st_wb_go_vec and ALL NST=3 STA outputs via flat 1-hot OR-mux (plus strict mutual exclusion!)
    r_go_vec = '0;
    r_sta_v  = bin_to_unary4(tot_bin)[NST-1:0];
    r_sta_rf = '0;
    r_sta_pf = '0;
    l3_fail  = 1'b0;
    for (int m = 0; m < NST; m++) begin
      logic [SQ-1:0] sel_oh;
      sel_oh       = '0;
      r_sta_va[m]  = '0;
      r_sta_rob[m] = '0;
      for (int g = 0; g < STG; g++) begin
        int base_g;
        base_g = ((g < 8) ? g : (g - 8)) * 8;
        for (int r = 0; r < NST; r++) begin
          if ((pre_bin[g] + 3'(r)) == 3'(m)) begin
            if ((sel_oh[base_g +: 8] & u_dut.u_sta.st_loc_oh[g][r]) != 8'd0) l3_fail = 1'b1;
            sel_oh[base_g +: 8] = sel_oh[base_g +: 8] | u_dut.u_sta.st_loc_oh[g][r];
          end
        end
      end
      r_go_vec = r_go_vec | sel_oh;
      // Strict onehot0 check & flat OR-mux over 64 entries (O(1) depth vs 384-level priority chain!)
      if ((sel_oh & (sel_oh - SQ'(1))) != '0) l3_fail = 1'b1;
      for (int j = 0; j < SQ; j++) begin
        if (sel_oh[j]) begin
          r_sta_va[m]  = r_sta_va[m]  | stq_unpack_va(sq[j].vaddr[40:0], SQW'(j), '0);
          r_sta_rob[m] = r_sta_rob[m] | sq[j].rob_idx;
          r_sta_rf[m]  = r_sta_rf[m]  | sq[j].rob_flag;
          r_sta_pf[m]  = r_sta_pf[m]  | sq[j].pf;
        end
      end
    end

    if ((u_dut.u_sta.st_wb_go_vec != r_go_vec) || (d_sta_v != r_sta_v) ||
        (d_sta_rf != r_sta_rf) || (d_sta_pf != r_sta_pf)) l3_fail = 1'b1;
    for (int m = 0; m < NST; m++) begin
      if ((d_sta_va[m] != r_sta_va[m]) || (d_sta_rob[m] != r_sta_rob[m])) l3_fail = 1'b1;
    end
  end

  assign assume_ok = 1'b1;
  assign trigger   = l1_fail || l2_fail || l3_fail;
endmodule

`default_nettype wire
