// Ref: back-end/Lsu/LsuPipeInternal.h  stq_cam (L2 STQ CAM with Store Sets selective blocking, EXP-077)
`default_nettype none

// L2 STLF CAM of one load slot: 64 parallel comparators over purely registered STQ state; result = the youngest older
// store that may conflict (full 32-bit physical address compare whenever sq[j].pa_v, else 12-bit page offset; unknown-
// address store blocks iff !spec_ok or both load and store match the same Store Set ID).
// Zero-adder byte-mask overlap (using precomputed paddr_p1/paddr_m1 on both 32b and 12b paths) + single 6-level
// binary associative reduction tree computing (cand_v, cand, unk, mdp_blk, lo_tag) in parallel.
module lp_cam
  import ttg_cfg_pkg::*;
  import lp_pkg::*;
(
  input  logic [11:0]         voff,
  input  logic [2:0]          func3,
  input  logic [31:0]         paddr,
  input  logic [28:0]         paddr_p1,  // precomputed paddr[31:3] + 1 (eliminates all 29b & 9b adders in lp_cam)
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

  /* verilator lint_off UNUSEDSIGNAL */  // f3[2] (sign) does not change access width
  function automatic logic [14:0] byte_mask15(input logic [2:0] off3, input logic [2:0] f3);
    logic [7:0] wmask;
    case (f3[1:0])
      2'b00:   wmask = 8'h01;
      2'b01:   wmask = 8'h03;
      2'b10:   wmask = 8'h0F;
      default: wmask = 8'hFF;
    endcase
    return 15'(wmask) << off3;
  endfunction
  /* verilator lint_on UNUSEDSIGNAL */

  typedef struct packed {
    logic           h;       // any hit in subtree
    logic           u;       // any unk in subtree strictly younger than every hit in subtree (and not itself a hit)
    logic           m;       // youngest hit in subtree has raw_unk == 1
    logic [SQW-1:0] idx;     // STQ index of youngest hit in subtree
    logic [SQW:0]   idx_p1;  // {wrap_bit, (idx + 1)[SQW-1:0]} of youngest hit in subtree
  } cam_node_t;

  function automatic cam_node_t cam_merge(input cam_node_t o, input cam_node_t y);
    cam_node_t r;
    r.h      = y.h || o.h;
    r.u      = y.u || (!y.h && o.u);
    r.m      = y.h ? y.m      : o.m;
    r.idx    = y.h ? y.idx    : o.idx;
    r.idx_p1 = y.h ? y.idx_p1 : o.idx_p1;
    return r;
  endfunction

  logic            wrap, ge_snap, full_win;
  logic [SQ-1:0]   lt_snap;
  logic [SQ-1:0]   mask_hi, mask_lo, raw_hit, raw_unk;
  logic [SQ-1:0]   hit_hi, hit_lo, unk_hi, unk_lo;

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

  // Load-side byte-in-8 masks & wrap guards computed once per CAM
  logic [14:0] l_m_pa, l_m_va;
  logic        pa_not_max, pa_not_zero, va_not_max, va_not_zero;
  assign l_m_pa      = byte_mask15(paddr[2:0], func3);
  assign l_m_va      = byte_mask15(voff[2:0],  func3);
  assign pa_not_max  = !(&paddr[31:3]);
  assign pa_not_zero = (paddr[31:3] != 29'd0);
  assign va_not_max  = !(&voff[11:3]);
  assign va_not_zero = (voff[11:3] != 9'd0);

  for (genvar j = 0; j < SQ; j++) begin : g_cmp
    logic        eq0_f, s_l1_f, l_s1_f, c0_f, c1_f, cm_f, ov_full;
    logic        eq0_p, s_l1_p, l_s1_p, c0_p, c1_p, cm_p, ov_part;
    logic [14:0] s_m_pa, s_m_va;
    logic        ss_match, blk_unk;

    assign eq0_f   = (sq[j].paddr[31:3] == paddr[31:3]);
    assign s_l1_f  = (sq[j].paddr[31:3] == paddr_p1) && pa_not_max;
    assign l_s1_f  = (sq[j].paddr[31:3] == paddr_m1) && pa_not_zero;
    assign s_m_pa  = byte_mask15(sq[j].paddr[2:0], sq[j].func3);
    assign c0_f    = |(l_m_pa[7:0]  & s_m_pa[7:0]);
    assign c1_f    = |(l_m_pa[14:8] & s_m_pa[6:0]);
    assign cm_f    = |(l_m_pa[6:0]  & s_m_pa[14:8]);
    assign ov_full = (eq0_f && c0_f) || (s_l1_f && c1_f) || (l_s1_f && cm_f);

    // Zero store-side ripple adders: paddr_p1[8:0] == voff[11:3] + 1, paddr_m1[8:0] == voff[11:3] - 1
    // (guarded by SVA in lp_l2 whenever CAM output is consumed)
    assign eq0_p   = (sq[j].vaddr[11:3] == voff[11:3]);
    assign s_l1_p  = (sq[j].vaddr[11:3] == paddr_p1[8:0]) && va_not_max;
    assign l_s1_p  = (sq[j].vaddr[11:3] == paddr_m1[8:0]) && va_not_zero;
    assign s_m_va  = byte_mask15(sq[j].vaddr[2:0], sq[j].func3);
    assign c0_p    = |(l_m_va[7:0]  & s_m_va[7:0]);
    assign c1_p    = |(l_m_va[14:8] & s_m_va[6:0]);
    assign cm_p    = |(l_m_va[6:0]  & s_m_va[14:8]);
    assign ov_part = (eq0_p && c0_p) || (s_l1_p && c1_p) || (l_s1_p && cm_p);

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

  // Single 6-level binary associative reduction tree per half (SQ = 64), merged at root (lo younger than hi)
  cam_node_t hi_l0 [64], hi_l1 [32], hi_l2 [16], hi_l3 [8], hi_l4 [4], hi_l5 [2], hi_root;
  cam_node_t lo_l0 [64], lo_l1 [32], lo_l2 [16], lo_l3 [8], lo_l4 [4], lo_l5 [2], lo_root;
  cam_node_t root;
  logic [SQW:0] cand_tag;

  always_comb begin
    for (int j = 0; j < SQ; j++) begin
      hi_l0[j] = '{h: hit_hi[j], u: unk_hi[j] && !hit_hi[j], m: raw_unk[j],
                   idx: SQW'(j), idx_p1: (SQW+1)'(j) + (SQW+1)'(1)};
      lo_l0[j] = '{h: hit_lo[j], u: unk_lo[j] && !hit_lo[j], m: raw_unk[j],
                   idx: SQW'(j), idx_p1: (SQW+1)'(j) + (SQW+1)'(1)};
    end
    for (int i = 0; i < 32; i++) begin
      hi_l1[i] = cam_merge(hi_l0[2*i], hi_l0[2*i+1]);
      lo_l1[i] = cam_merge(lo_l0[2*i], lo_l0[2*i+1]);
    end
    for (int i = 0; i < 16; i++) begin
      hi_l2[i] = cam_merge(hi_l1[2*i], hi_l1[2*i+1]);
      lo_l2[i] = cam_merge(lo_l1[2*i], lo_l1[2*i+1]);
    end
    for (int i = 0; i < 8; i++) begin
      hi_l3[i] = cam_merge(hi_l2[2*i], hi_l2[2*i+1]);
      lo_l3[i] = cam_merge(lo_l2[2*i], lo_l2[2*i+1]);
    end
    for (int i = 0; i < 4; i++) begin
      hi_l4[i] = cam_merge(hi_l3[2*i], hi_l3[2*i+1]);
      lo_l4[i] = cam_merge(lo_l3[2*i], lo_l3[2*i+1]);
    end
    for (int i = 0; i < 2; i++) begin
      hi_l5[i] = cam_merge(hi_l4[2*i], hi_l4[2*i+1]);
      lo_l5[i] = cam_merge(lo_l4[2*i], lo_l4[2*i+1]);
    end
    hi_root  = cam_merge(hi_l5[0], hi_l5[1]);
    lo_root  = cam_merge(lo_l5[0], lo_l5[1]);
    root     = cam_merge(hi_root, lo_root);
    cand_v   = root.h;
    cand     = root.idx;
    unk      = root.u;
    mdp_blk  = root.h && root.m && spec_ok;
    cand_tag = {(lo_root.h ? !head_flag : head_flag) ^ root.idx_p1[SQW], root.idx_p1[SQW-1:0]};
    lo_tag   = root.h ? cand_tag : {head_flag, head};
  end

endmodule

`default_nettype wire
