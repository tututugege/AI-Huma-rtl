// Ref: back-end/Lsu/LsuPipeInternal.h  stq_cam (L2 STQ CAM with Store Sets selective blocking, EXP-077)
`default_nettype none

// L2 STLF CAM of one load slot: 64 parallel comparators over purely registered STQ state; result = the youngest older
// store that may conflict (full 32-bit physical address compare whenever sq[j].pa_v, else 12-bit page offset; unknown-
// address store blocks iff !spec_ok or both load and store match the same Store Set ID).
module ref_lp_cam
  import ttg_cfg_pkg::*;
  import lp_pkg::*;
(
  input  logic [11:0]         voff,
  input  logic [2:0]          func3,
  input  logic [31:0]         paddr,
  input  logic [28:0]         paddr_p1,  // precomputed paddr[31:3] + 1 (eliminates 512x 29b adders across 4 CAMs)
  input  logic [28:0]         paddr_m1,  // precomputed paddr[31:3] - 1
  input  logic [SQW-1:0]      snap_idx,
  input  logic                snap_flag,
  input  logic [SQW-1:0]      head,
  input  logic [SQ-1:0]       head_ge_q,
  input  logic                head_flag,
  input  logic [SQ-1:0]       alive_w,
  /* verilator lint_off UNUSEDSIGNAL */  // only address / Store Set fields of sq are read
  input  lp_stq_t             sq [SQ],
  /* verilator lint_on UNUSEDSIGNAL */
  input  logic                spec_ok,   // memory speculation: !second && !lrsc
  input  logic                ld_ss_v,   // load Store Set active
  input  logic [SSIDW-1:0]    ld_ssid,   // load Store Set ID
  output logic                cand_v,
  output logic [SQW-1:0]      cand,
  output logic                unk,       // an older store younger than the candidate was passed with an unknown address
  output logic                mdp_blk,   // candidate is an unknown-address store blocked by Store Set
  output logic [SQW:0]        lo_tag     // 7-bit STQ tag lower bound for post-DTLB violation check
);

  logic [SQW:0]    cand_tag;
  logic            wrap, ge_snap, full_win;
  logic [SQ-1:0]   lt_snap;
  logic [SQ-1:0]   mask_hi, mask_lo, raw_hit, raw_unk;
  logic [SQ-1:0]   hit_hi, hit_lo, hit_hi_rev, hit_lo_rev;
  logic [SQ-1:0]   last_hi_rev, last_lo_rev, last_hi_oh, last_lo_oh, last_oh;
  logic [SQ-1:0]   hi_ge, lo_ge, unk_hi, unk_lo, unk_hi_rev, unk_lo_rev;
  logic            any_hi, any_lo, unk_lo_young, unk_hi_young;

  // Unrotated split around registered head_ge_q & alive_w (eliminates serial dst_t -> older -> end_sum chain).
  // Ref: lsu_pipe_detail::stq_cam
  always_comb begin
    wrap     = (snap_flag != head_flag);
    ge_snap  = (snap_idx >= head);
    full_win = (wrap && ge_snap) || (!wrap && !ge_snap);
    for (int j = 0; j < SQ; j++) lt_snap[j] = (SQW'(j) < snap_idx);
    mask_hi = alive_w & head_ge_q  & ((wrap || full_win) ? '1 : lt_snap);
    mask_lo = alive_w & ~head_ge_q & (full_win ? '1 : (wrap ? lt_snap : '0));
  end

  for (genvar j = 0; j < SQ; j++) begin : g_cmp
    logic ov_full, ov_part, ss_match, blk_unk;
    assign ov_full  = (rel32_pre_l(paddr, paddr_p1, paddr_m1, func3, sq[j].paddr, sq[j].func3) != 2'd0);
    ref_lp_ovl #(.W(12)) u_part (.lo(voff), .lf(func3), .so(sq[j].vaddr[11:0]), .sf(sq[j].func3), .ovl(ov_part));
    assign ss_match   = ld_ss_v && sq[j].ss_v && (ld_ssid == sq[j].ssid);
    assign blk_unk    = !spec_ok || ss_match;
    assign raw_hit[j] = !sq[j].suppress &&
                        (!sq[j].va_v ? blk_unk : (sq[j].pa_v ? ov_full : ov_part));
    assign raw_unk[j] = !sq[j].suppress && !sq[j].va_v;
  end

  assign hit_hi = mask_hi & raw_hit;
  assign hit_lo = mask_lo & raw_hit;
  assign unk_hi = mask_hi & raw_unk;
  assign unk_lo = mask_lo & raw_unk;

  for (genvar j = 0; j < SQ; j++) begin : g_rev
    assign hit_hi_rev[j]  = hit_hi[SQ-1-j];
    assign hit_lo_rev[j]  = hit_lo[SQ-1-j];
    assign last_hi_oh[j]  = last_hi_rev[SQ-1-j];
    assign last_lo_oh[j]  = last_lo_rev[SQ-1-j];
    assign unk_hi_rev[j]  = unk_hi[SQ-1-j];
    assign unk_lo_rev[j]  = unk_lo[SQ-1-j];
  end

  ref_lp_ffs_p #(.N(SQ)) u_hi (.req(hit_hi_rev), .onehot(last_hi_rev), .any(any_hi), .pre(hi_ge));
  ref_lp_ffs_p #(.N(SQ)) u_lo (.req(hit_lo_rev), .onehot(last_lo_rev), .any(any_lo), .pre(lo_ge));
  logic [SQ-1:0]   last_oh_p1;
  logic [SQW-1:0]  cand_p1;
  assign cand_v     = any_lo || any_hi;
  assign last_oh    = any_lo ? last_lo_oh : last_hi_oh;
  assign last_oh_p1 = {last_oh[SQ-2:0], last_oh[SQ-1]};
  ttg_onehot_to_idx #(.N(SQ)) u_idx   (.onehot(last_oh),    .idx(cand));
  ttg_onehot_to_idx #(.N(SQ)) u_idxp1 (.onehot(last_oh_p1), .idx(cand_p1));

  assign unk_lo_young = |(unk_lo_rev & ~lo_ge);
  assign unk_hi_young = |(unk_hi_rev & ~hi_ge);
  assign unk      = any_lo ? unk_lo_young : ((|unk_lo) || unk_hi_young);
  assign mdp_blk  = (|(last_oh & raw_unk)) && spec_ok;
  assign cand_tag = {(any_lo ? !head_flag : head_flag) ^ last_oh[SQ-1], cand_p1};
  assign lo_tag   = cand_v ? cand_tag : {head_flag, head};

endmodule

`default_nettype wire
