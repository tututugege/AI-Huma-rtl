// Ref: MemSubSystem/include/MemPtwBlock.h  apply_stlb_lookup, apply_dtlb_stlb_and_resp, apply_l2tlb_seq
`default_nettype none

// Unified L2 TLB (2048-entry 4-way 4KB 1RW SRAM, 512x66b lossless encoding -> 4x sm12_hsrf_512x72_wm,
// 3-bit tree-PLRU) + 8-entry Superpage CAM (RR) + 32-entry Sv39 Page Walk Cache (RR).
// - STLB 1RW SRAM read (lk_rd_en) and buffered write (wr_stlb from stlb_wr_pend_q) are strictly mutually exclusive.
// - STLB entry encodes {root(20), vpn[26:9](18), ppn(20), perm(8)} = 66 bits; vpn[8:0] = idx ^ vpn[17:9] is
//   bijectively preserved by the 9-bit XOR index, and perm[5] is PTE_G (global).
// - PWC lookup port (pwc_lk_*) is independent of STLB lookup so DTLB can query PWC when starting a PTW walk.
module ptw_walk_l2tlb import memcpu_pkg::*; import ttg_cfg_pkg::*;
  import ttg_sram_pkg::*;
  import ttg_util_pkg::ttg_plru4_touch, ttg_util_pkg::ttg_plru4_victim; (
  input  logic                      clk,
  input  logic                      rst_n,
  input  logic [SRAM_SWEEP_AW-1:0]  rst_sw_addr,
`ifdef VERILATOR
  input  sram_cfg_t                 sram_cfg = DEFAULT_SRAM_CFG,
`else
  input  sram_cfg_t                 sram_cfg,
`endif
  input  logic                      sfence_flush,
  // Cycle T: 1RW SRAM read launch (mutually exclusive with wr_stlb)
  input  logic                      lk_rd_en,
  input  logic [PT_STLB_IDX_W-1:0]  lk_rd_idx,
  // Cycle T+1: STLB + SP CAM tag compare
  input  logic                      lk_en,
  input  logic [PT_STLB_IDX_W-1:0]  lk_idx,
  input  logic [PT_VPN_W-1:0]       lk_vpn,
  input  logic [PT_PPN_W-1:0]       lk_root,
  output logic                      hit_leaf,
  output logic [PT_PPN_W-1:0]       hit_ppn,
  output logic [PT_PERM_W-1:0]      hit_perm,
  output logic [PT_LVL_W-1:0]       hit_level,
  // Independent PWC lookup (pure FF CAM)
  input  logic                      pwc_lk_en,
  input  logic [PT_VPN_W-1:0]       pwc_lk_vpn,
  input  logic [PT_PPN_W-1:0]       pwc_lk_root,
  output logic                      hit_pwc,
  output logic [PT_PPN_W-1:0]       pwc_ppn,
  output logic [PT_LVL_W-1:0]       pwc_next_level,
  // 1-cycle buffered 4KB STLB SRAM write (from stlb_wr_pend_q, mutually exclusive with lk_rd_en)
  input  logic                      wr_stlb,
  input  logic [PT_STLB_IDX_W-1:0]  wr_stlb_idx,
  input  logic [PT_VPN_W-1:0]       wr_stlb_vpn,
  input  logic [PT_PPN_W-1:0]       wr_stlb_root,
  input  logic [PT_PPN_W-1:0]       wr_stlb_ppn,
  input  logic [PT_PERM_W-1:0]      wr_stlb_perm,
  // Superpage CAM & PWC refills (pure FF, same cycle as event_hit)
  input  logic                      wr_sp,
  input  logic                      wr_pwc,
  input  logic [PT_VPN_W-1:0]       wr_vpn,
  input  logic [PT_PPN_W-1:0]       wr_root,
  input  logic [PT_PPN_W-1:0]       wr_ppn,
  input  logic [PT_PERM_W-1:0]      wr_perm,
  input  logic [PT_LVL_W-1:0]       wr_level
);

  // ---- Lossless 66-bit 4KB STLB SRAM payload: {root(20), vpn[26:9](18), ppn(20), perm(8)} ----
  // Fits in a single 512x72 12nm-PDK HS RF macro per way (4 macros total, smaller than 4x 256x140!).
  localparam int STLB_VPN_HI_W = PT_VPN_W - PT_STLB_IDX_W; // 27 - 9 = 18
  localparam int STLB_ENTRY_W  = PT_PPN_W + STLB_VPN_HI_W + PT_PPN_W + PT_PERM_W; // 66
  localparam int B_PERM_LO     = 0;
  localparam int B_PPN_LO      = PT_PERM_W;
  localparam int B_VPNHI_LO    = B_PPN_LO + PT_PPN_W;
  localparam int B_ROOT_LO     = B_VPNHI_LO + STLB_VPN_HI_W;

  // ---- STLB storage: 4 banks of 512 x 66b 1RW SRAM + valid/PLRU FFs ----
  logic [STLB_ENTRY_W-1:0]                   stlb_rd_q       [PT_STLB_WAYS];
  logic [PT_STLB_SETS-1:0][PT_STLB_WAYS-1:0] stlb_valid_q;
  logic [PT_STLB_SETS-1:0][2:0]              stlb_plru_q;
  logic [PT_STLB_WAYS-1:0]                   stlb_rd_valid_q;
  logic [2:0]                                stlb_rd_plru_q;

  // ---- Superpage CAM (8 entries, RR replacement) ----
  logic [PT_SP_N-1:0]       sp_valid_q;
  logic                     sp_global_q [PT_SP_N];
  logic [PT_LVL_W-1:0]      sp_lvl_q    [PT_SP_N];
  logic [PT_PPN_W-1:0]      sp_root_q   [PT_SP_N];
  logic [PT_VPN_PART_W-1:0] sp_vpn2_q   [PT_SP_N];
  logic [PT_VPN_PART_W-1:0] sp_vpn1_q   [PT_SP_N];
  logic [PT_PPN_W-1:0]      sp_ppn_q    [PT_SP_N];
  logic [PT_PERM_W-1:0]     sp_perm_q   [PT_SP_N];
  logic [PT_SP_IDX_W-1:0]   sp_rr_q;

  // ---- Sv39 PWC (32 entries, RR replacement) ----
  logic [PT_PWC_N-1:0]      pwc_valid_q;
  logic                     pwc_isl1_q  [PT_PWC_N];   // 0 = L2 (top), 1 = L1 (mid)
  logic [PT_PPN_W-1:0]      pwc_root_q  [PT_PWC_N];
  logic [PT_VPN_PART_W-1:0] pwc_vpn2_q  [PT_PWC_N];
  logic [PT_VPN_PART_W-1:0] pwc_vpn1_q  [PT_PWC_N];
  logic [PT_PPN_W-1:0]      pwc_ppn_q   [PT_PWC_N];
  logic [PT_PWC_IDX_W-1:0]  pwc_rr_q;

  // ---- 1. 4KB STLB hit (Cycle T+1; compares vpn[26:9] since idx = vpn[8:0] ^ vpn[17:9] is bijective) ----
  wire [STLB_VPN_HI_W-1:0] lk_vpn_hi = lk_vpn[PT_STLB_IDX_W +: STLB_VPN_HI_W];
  wire [PT_VPN_PART_W-1:0] lk_vpn2   = lk_vpn[2 * PT_VPN_PART_W +: PT_VPN_PART_W];
  wire [PT_VPN_PART_W-1:0] lk_vpn1   = lk_vpn[1 * PT_VPN_PART_W +: PT_VPN_PART_W];

  logic                     stlb_hit;
  logic [PT_STLB_WAY_W-1:0] stlb_hit_way;
  logic [PT_PPN_W-1:0]      stlb_hit_ppn;
  logic [PT_PERM_W-1:0]     stlb_hit_perm;
  always_comb begin
    logic                     e_glob;
    logic [PT_PPN_W-1:0]      e_root;
    logic [STLB_VPN_HI_W-1:0] e_vpn_hi;
    stlb_hit      = 1'b0;
    stlb_hit_way  = '0;
    stlb_hit_ppn  = '0;
    stlb_hit_perm = '0;
    e_glob        = 1'b0;
    e_root        = '0;
    e_vpn_hi      = '0;
    for (int w = PT_STLB_WAYS - 1; w >= 0; w--) begin
      e_glob   = stlb_rd_q[w][B_PERM_LO + 5]; // PTE_G
      e_root   = stlb_rd_q[w][B_ROOT_LO  +: PT_PPN_W];
      e_vpn_hi = stlb_rd_q[w][B_VPNHI_LO +: STLB_VPN_HI_W];
      if (lk_en && stlb_rd_valid_q[w] && (e_vpn_hi == lk_vpn_hi) && (e_glob || (e_root == lk_root))) begin
        stlb_hit      = 1'b1;
        stlb_hit_way  = PT_STLB_WAY_W'(w);
        stlb_hit_ppn  = stlb_rd_q[w][B_PPN_LO  +: PT_PPN_W];
        stlb_hit_perm = stlb_rd_q[w][B_PERM_LO +: PT_PERM_W];
      end
    end
  end

  // ---- 2. Superpage CAM hit (lowest matching entry) ----
  logic                sp_hit;
  logic [PT_PPN_W-1:0] sp_hit_ppn;
  logic [PT_PERM_W-1:0] sp_hit_perm;
  logic [PT_LVL_W-1:0] sp_hit_lvl;
  always_comb begin
    sp_hit      = 1'b0;
    sp_hit_ppn  = '0;
    sp_hit_perm = '0;
    sp_hit_lvl  = '0;
    for (int i = PT_SP_N - 1; i >= 0; i--) begin
      if (lk_en && sp_valid_q[i] && (sp_global_q[i] || (sp_root_q[i] == lk_root)) &&
          (sp_vpn2_q[i] == lk_vpn2) && ((sp_lvl_q[i] == PT_LVL_W'(2)) || (sp_vpn1_q[i] == lk_vpn1))) begin
        sp_hit      = 1'b1;
        sp_hit_ppn  = sp_ppn_q[i];
        sp_hit_perm = sp_perm_q[i];
        sp_hit_lvl  = sp_lvl_q[i];
      end
    end
  end

  assign hit_leaf  = stlb_hit || sp_hit;
  assign hit_ppn   = stlb_hit ? stlb_hit_ppn  : sp_hit_ppn;
  assign hit_perm  = stlb_hit ? stlb_hit_perm : sp_hit_perm;
  assign hit_level = stlb_hit ? PT_LVL_W'(0)  : sp_hit_lvl;

  // ---- 3. Independent PWC lookup (parallel 32-entry 1-hot CAM, L1 priority over L2) ----
  // wr_pwc overwrites matching keys in place, guaranteeing at most one L1 and one L2 match (SVA-verified).
  wire [PT_VPN_PART_W-1:0] pwc_lk_vpn2 = pwc_lk_vpn[2 * PT_VPN_PART_W +: PT_VPN_PART_W];
  wire [PT_VPN_PART_W-1:0] pwc_lk_vpn1 = pwc_lk_vpn[1 * PT_VPN_PART_W +: PT_VPN_PART_W];
  logic [PT_PWC_N-1:0] pwc_l1_oh, pwc_l2_oh;
  logic                pwc_l1_any, pwc_l2_any, pwc_l1_hit, pwc_l2_hit;
  logic [PT_PPN_W-1:0] pwc_l1_ppn, pwc_l2_ppn;

  always_comb begin
    for (int i = 0; i < PT_PWC_N; i++) begin
      logic base_match;
      base_match   = pwc_valid_q[i] && (pwc_root_q[i] == pwc_lk_root) && (pwc_vpn2_q[i] == pwc_lk_vpn2);
      pwc_l1_oh[i] = base_match &&  pwc_isl1_q[i] && (pwc_vpn1_q[i] == pwc_lk_vpn1);
      pwc_l2_oh[i] = base_match && !pwc_isl1_q[i];
    end
  end

  ttg_onehot_mux #(.N(PT_PWC_N), .W(PT_PPN_W)) u_pwc_l1_ppn (.sel(pwc_l1_oh), .data(pwc_ppn_q), .out(pwc_l1_ppn));
  ttg_onehot_mux #(.N(PT_PWC_N), .W(PT_PPN_W)) u_pwc_l2_ppn (.sel(pwc_l2_oh), .data(pwc_ppn_q), .out(pwc_l2_ppn));

  assign pwc_l1_any     = |pwc_l1_oh;
  assign pwc_l2_any     = |pwc_l2_oh;
  assign pwc_l1_hit     = pwc_lk_en && pwc_l1_any;
  assign pwc_l2_hit     = pwc_lk_en && pwc_l2_any;
  assign hit_pwc        = pwc_l1_hit || pwc_l2_hit;
  assign pwc_ppn        = pwc_lk_en ? (pwc_l1_any ? pwc_l1_ppn : pwc_l2_ppn) : '0;
  assign pwc_next_level = pwc_l1_hit ? PT_LVL_W'(0) : PT_LVL_W'(1);

  // ---- 4. STLB buffered write slot selection (pure FF wr_stlb_idx -> zero timing pressure) ----
  wire [STLB_VPN_HI_W-1:0] wr_stlb_vpn_hi = wr_stlb_vpn[PT_STLB_IDX_W +: STLB_VPN_HI_W];
  wire [STLB_ENTRY_W-1:0]  wr_stlb_entry  = {wr_stlb_root, wr_stlb_vpn_hi, wr_stlb_ppn, wr_stlb_perm};
  wire [PT_STLB_WAYS-1:0]  wr_set_valid   = stlb_valid_q[wr_stlb_idx];
  wire [2:0]               wr_set_plru    = stlb_plru_q[wr_stlb_idx];

  logic                     stlb_has_inv;
  logic [PT_STLB_WAY_W-1:0] stlb_inv_way, wr_stlb_way;
  always_comb begin
    stlb_has_inv = 1'b0;
    stlb_inv_way = '0;
    for (int w = PT_STLB_WAYS - 1; w >= 0; w--) begin
      if (!wr_set_valid[w]) begin
        stlb_has_inv = 1'b1;
        stlb_inv_way = PT_STLB_WAY_W'(w);
      end
    end
    wr_stlb_way = stlb_has_inv ? stlb_inv_way : ttg_plru4_victim(wr_set_plru);
  end

  // ---- 5. SP CAM & PWC write slot selection ----
  wire                     wr_glob = wr_perm[5];
  wire [PT_VPN_PART_W-1:0] wr_vpn2 = wr_vpn[2 * PT_VPN_PART_W +: PT_VPN_PART_W];
  wire [PT_VPN_PART_W-1:0] wr_vpn1 = wr_vpn[1 * PT_VPN_PART_W +: PT_VPN_PART_W];

  logic                   sp_has_match, sp_has_inv, sp_evict;
  logic [PT_SP_IDX_W-1:0] sp_match_slot, sp_inv_slot, wr_sp_slot;
  always_comb begin
    sp_has_match  = 1'b0;
    sp_match_slot = '0;
    sp_has_inv    = 1'b0;
    sp_inv_slot   = '0;
    for (int i = PT_SP_N - 1; i >= 0; i--) begin
      if (sp_valid_q[i] && (sp_lvl_q[i] == wr_level) && (sp_global_q[i] || (sp_root_q[i] == wr_root)) &&
          (sp_vpn2_q[i] == wr_vpn2) && ((wr_level == PT_LVL_W'(2)) || (sp_vpn1_q[i] == wr_vpn1))) begin
        sp_has_match  = 1'b1;
        sp_match_slot = PT_SP_IDX_W'(i);
      end
      if (!sp_valid_q[i]) begin
        sp_has_inv  = 1'b1;
        sp_inv_slot = PT_SP_IDX_W'(i);
      end
    end
    sp_evict   = !sp_has_match && !sp_has_inv;
    wr_sp_slot = sp_has_match ? sp_match_slot : (sp_has_inv ? sp_inv_slot : sp_rr_q);
  end

  wire                 wr_pwc_isl1 = (wr_level == PT_LVL_W'(1));
  logic [PT_PWC_N-1:0] pwc_wr_match_vec, pwc_inv_oh, pwc_rr_oh, wr_pwc_oh;
  logic                pwc_has_match, pwc_has_inv, pwc_evict;
  always_comb begin
    for (int i = 0; i < PT_PWC_N; i++) begin
      pwc_wr_match_vec[i] = pwc_valid_q[i] && (pwc_isl1_q[i] == wr_pwc_isl1) &&
                            (pwc_root_q[i] == wr_root) && (pwc_vpn2_q[i] == wr_vpn2) &&
                            (!wr_pwc_isl1 || (pwc_vpn1_q[i] == wr_vpn1));
    end
  end
  ttg_first_set #(.N(PT_PWC_N)) u_pwc_inv (.req(~pwc_valid_q), .onehot(pwc_inv_oh), .any(pwc_has_inv));
  assign pwc_has_match = |pwc_wr_match_vec;
  assign pwc_evict     = !pwc_has_match && !pwc_has_inv;
  assign pwc_rr_oh     = PT_PWC_N'(1) << pwc_rr_q;
  assign wr_pwc_oh     = pwc_has_match ? pwc_wr_match_vec : (pwc_has_inv ? pwc_inv_oh : pwc_rr_oh);

  // ---- 6. 1RW SRAM banks for 4KB STLB (4x 512x66b -> 4x sm12_hsrf_512x72_wm) ----
  for (genvar w = 0; w < PT_STLB_WAYS; w++) begin : g_stlb_sram
    wire bank_we = wr_stlb && !sfence_flush && (wr_stlb_way == PT_STLB_WAY_W'(w));
    wire bank_re = lk_rd_en;
    ttg_sram_1rw #(
      .DEPTH (PT_STLB_SETS),
      .WIDTH (STLB_ENTRY_W),
      .MASK_W(1),
      .TAG   ("L2TLB_STLB")
    ) u_sram (
      .clk  (clk), .rst_n(rst_n), .rst_sw_addr(rst_sw_addr),
      .en   (bank_we || bank_re),
      .we   (bank_we),
      .addr (lk_rd_en ? lk_rd_idx : wr_stlb_idx),
      .wdata(wr_stlb_entry),
      .wmask(1'b1),
      .rdata(stlb_rd_q[w]),
      .sram_cfg(sram_cfg)
    );
  end

  logic unused_bits;
  assign unused_bits = (^lk_vpn[PT_STLB_IDX_W-1:0]) ^ (^pwc_lk_vpn[PT_VPN_PART_W-1:0]) ^
                       (^wr_stlb_vpn[PT_STLB_IDX_W-1:0]) ^ (^wr_vpn[PT_VPN_PART_W-1:0]);

  // ---- 7. Resettable control/valid FF state ----
  always_ff @(posedge clk) begin
    if (!rst_n) begin
      stlb_valid_q    <= '0;
      stlb_plru_q     <= '0;
      stlb_rd_valid_q <= '0;
      stlb_rd_plru_q  <= '0;
      sp_valid_q      <= '0;
      sp_rr_q         <= '0;
      pwc_valid_q     <= '0;
      pwc_rr_q        <= '0;
    end else begin
      if (sfence_flush) begin
        stlb_valid_q    <= '0;
        stlb_plru_q     <= '0;
        stlb_rd_valid_q <= '0;
        stlb_rd_plru_q  <= '0;
        sp_valid_q      <= '0;
        sp_rr_q         <= '0;
        pwc_valid_q     <= '0;
        pwc_rr_q        <= '0;
      end else begin
        if (lk_rd_en) begin
          stlb_rd_valid_q <= stlb_valid_q[lk_rd_idx];
          stlb_rd_plru_q  <= stlb_plru_q[lk_rd_idx];
        end
        if (stlb_hit) begin
          stlb_plru_q[lk_idx] <= ttg_plru4_touch(stlb_rd_plru_q, stlb_hit_way);
        end
        if (wr_stlb) begin
          stlb_valid_q[wr_stlb_idx][wr_stlb_way] <= 1'b1;
          stlb_plru_q[wr_stlb_idx]               <= ttg_plru4_touch(wr_set_plru, wr_stlb_way);
        end
        if (wr_sp) begin
          sp_valid_q[wr_sp_slot] <= 1'b1;
          if (sp_evict) sp_rr_q  <= sp_rr_q + PT_SP_IDX_W'(1);
        end
        if (wr_pwc) begin
          pwc_valid_q <= pwc_valid_q | wr_pwc_oh;
          if (pwc_evict) pwc_rr_q  <= pwc_rr_q + PT_PWC_IDX_W'(1);
        end
      end
    end
  end

  // ---- 8. Non-reset payload FFs: SP CAM & PWC ----
  always_ff @(posedge clk) begin
    if (!sfence_flush) begin
      if (wr_sp) begin
        sp_global_q[wr_sp_slot] <= wr_glob;
        sp_lvl_q[wr_sp_slot]    <= wr_level;
        sp_root_q[wr_sp_slot]   <= wr_root;
        sp_vpn2_q[wr_sp_slot]   <= wr_vpn2;
        sp_vpn1_q[wr_sp_slot]   <= wr_vpn1;
        sp_ppn_q[wr_sp_slot]    <= wr_ppn;
        sp_perm_q[wr_sp_slot]   <= wr_perm;
      end
      if (wr_pwc) begin
        for (int i = 0; i < PT_PWC_N; i++) begin
          if (wr_pwc_oh[i]) begin
            pwc_isl1_q[i] <= wr_pwc_isl1;
            pwc_root_q[i] <= wr_root;
            pwc_vpn2_q[i] <= wr_vpn2;
            pwc_vpn1_q[i] <= wr_pwc_isl1 ? wr_vpn1 : '0;
            pwc_ppn_q[i]  <= wr_ppn;
          end
        end
      end
    end
  end

`ifndef SYNTHESIS
  assert property (@(posedge clk) disable iff (!rst_n) !(lk_rd_en && wr_stlb));
  assert property (@(posedge clk) disable iff (!rst_n) $onehot0(pwc_l1_oh));
  assert property (@(posedge clk) disable iff (!rst_n) $onehot0(pwc_l2_oh));
  assert property (@(posedge clk) disable iff (!rst_n) !wr_pwc || $onehot0(pwc_wr_match_vec));
`endif

endmodule

`default_nettype wire
