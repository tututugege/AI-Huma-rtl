// Ref: back-end/Lsu/LsuPipeInternal.h  stq_cam (L2 STQ CAM with Store Sets selective blocking, EXP-077)
`default_nettype none

// L2 STLF CAM of one load slot: 64 parallel comparators over purely registered STQ state; result = the youngest older
// store that may conflict (full 32-bit physical address compare whenever sq[j].pa_v, else 12-bit page offset; unknown-
// address store blocks iff !spec_ok or both load and store match the same Store Set ID).
// Zero-adder byte-mask overlap (using precomputed paddr_p1/paddr_m1 on both 32b and 12b paths).
// W7-B: algebraic factoring of late `spec_ok` (from lp_rawq/can_spec) out to the root! The 6-level binary reduction
// tree runs purely with spec_ok=1 (zero spec_ok dependency) in parallel with a lightweight youngest-raw_unk finder and
// lp_rawq/can_spec; root merges with `use_unk = !spec_ok && root1.u` in 1-2 gates (strictly 0-cycle bit-exact).
module lp_cam
  import ttg_cfg_pkg::*;
  import lp_pkg::*;
(
  /* verilator lint_off UNUSEDSIGNAL */  // voff[2:0] shares paddr[2:0] (F6 invariant, guarded in lp_l2)
  input  logic [11:0]         voff,
  /* verilator lint_on UNUSEDSIGNAL */
  input  logic [2:0]          func3,
  input  logic [PA_BITS-1:0]  paddr,
  input  logic [PA_ADJ_W-1:0] paddr_p1,  // precomputed paddr[PA_BITS-1:3] + 1
  input  logic [PA_ADJ_W-1:0] paddr_m1,  // precomputed paddr[PA_BITS-1:3] - 1
  input  logic [SQW-1:0]      snap_idx,
  input  logic                snap_flag,
  input  logic [SQW-1:0]      head,
  input  logic [SQ-1:0]       head_ge_q,
  input  logic                head_flag,
  input  logic [SQ-1:0]       alive_w,
  /* verilator lint_off UNUSEDSIGNAL */  // only address / Store Set fields of sq are read
  input  lp_stq_t             sq [SQ],
  /* verilator lint_on UNUSEDSIGNAL */
  input  logic                spec_ok,   // memory speculation: !lrsc && (owns_rawq || rawq_free)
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

  // Compact tree node: idx_p1 is computed once at the root (cuts 7b/node across 126 internal merge nodes).
  typedef struct packed {
    logic           h;       // any spec_ok=1 hit in subtree
    logic           u;       // any raw_unk in subtree strictly younger than every hit in subtree (and not itself a hit)
    logic           m;       // youngest spec_ok=1 hit in subtree has raw_unk == 1
    logic [SQW-1:0] idx;     // STQ index of youngest spec_ok=1 hit in subtree
  } cam_node_t;

  function automatic cam_node_t cam_merge(input cam_node_t o, input cam_node_t y);
    cam_node_t r;
    r.h   = y.h || o.h;
    r.u   = y.u || (!y.h && o.u);
    r.m   = y.h ? y.m   : o.m;
    r.idx = y.h ? y.idx : o.idx;
    return r;
  endfunction

  logic          wrap, ge_snap, full_win;
  logic [SQ-1:0] lt_snap;
  logic [SQ-1:0] mask_hi, mask_lo, raw_hit1, raw_unk;
  logic [SQ-1:0] hit1_hi, hit1_lo, unk_hi, unk_lo;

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

  // W5-11 + F6: split 64 comparators into 4x16 balanced fanout banks for pl12_q[paddr], and share
  // sq[j].paddr[11:0] == sq[j].vaddr[11:0] (guarded by SVA in lp_l2) to eliminate 64x byte_mask15 & [11:3] compares.
  // W7-B: spec_ok is completely absent from all 64 leaf comparators.
  logic [14:0] l_m_pa;
  logic        pa_not_max, pa_not_zero, va_not_max, va_not_zero;
  assign l_m_pa      = byte_mask15(paddr[2:0], func3);
  assign pa_not_max  = !(&paddr[PA_BITS-1:3]);
  assign pa_not_zero = (paddr[PA_BITS-1:3] != '0);
  assign va_not_max  = !(&voff[11:3]);
  assign va_not_zero = (voff[11:3] != 9'd0);

  for (genvar b = 0; b < 4; b++) begin : g_bank
    logic [PPN_BITS-1:0] pa_hi_b;
    logic [PA_ADJ_W-1:0] pa_p1_b, pa_m1_b;
    logic [8:0]          vo_b;
    logic [14:0]         l_m_b;
    logic                pa_nm_b, pa_nz_b, va_nm_b, va_nz_b;
    logic                ld_ss_v_b;
    logic [SSIDW-1:0]    ld_ssid_b;

    assign pa_hi_b   = paddr[PA_BITS-1:12];
    assign pa_p1_b   = paddr_p1;
    assign pa_m1_b   = paddr_m1;
    assign vo_b      = voff[11:3];
    assign l_m_b     = l_m_pa;
    assign pa_nm_b   = pa_not_max;
    assign pa_nz_b   = pa_not_zero;
    assign va_nm_b   = va_not_max;
    assign va_nz_b   = va_not_zero;
    assign ld_ss_v_b = ld_ss_v;
    assign ld_ssid_b = ld_ssid;

    for (genvar i = 0; i < 16; i++) begin : g_cmp
      localparam int J = b * 16 + i;
      logic        eq0_lo, eq0_f, s_l1_lo, s_l1_f, l_s1_lo, l_s1_f;
      logic        s_l1_p, l_s1_p, c0, c1, cm, ov_full, ov_part;
      logic [14:0] s_m;
      logic        ss_match;

      assign eq0_lo  = (sq[J].paddr[11:3] == vo_b);
      assign s_l1_lo = (sq[J].paddr[11:3] == pa_p1_b[8:0]);
      assign l_s1_lo = (sq[J].paddr[11:3] == pa_m1_b[8:0]);

      assign eq0_f   = eq0_lo  && (sq[J].paddr[PA_BITS-1:12] == pa_hi_b);
      assign s_l1_f  = s_l1_lo && (sq[J].paddr[PA_BITS-1:12] == pa_p1_b[PA_ADJ_W-1:9]) && pa_nm_b;
      assign l_s1_f  = l_s1_lo && (sq[J].paddr[PA_BITS-1:12] == pa_m1_b[PA_ADJ_W-1:9]) && pa_nz_b;
      assign s_l1_p  = s_l1_lo && va_nm_b;
      assign l_s1_p  = l_s1_lo && va_nz_b;

      assign s_m     = byte_mask15(sq[J].paddr[2:0], sq[J].func3);
      assign c0      = |(l_m_b[7:0]  & s_m[7:0]);
      assign c1      = |(l_m_b[14:8] & s_m[6:0]);
      assign cm      = |(l_m_b[6:0]  & s_m[14:8]);
      assign ov_full = (eq0_f  && c0) || (s_l1_f && c1) || (l_s1_f && cm);
      assign ov_part = (eq0_lo && c0) || (s_l1_p && c1) || (l_s1_p && cm);

      assign ss_match    = ld_ss_v_b && sq[J].ss_v && (ld_ssid_b == sq[J].ssid);
      assign raw_hit1[J] = !sq[J].suppress &&
                           (!sq[J].va_v ? ss_match : (sq[J].pa_v ? ov_full : ov_part));
      assign raw_unk[J]  = !sq[J].suppress && !sq[J].va_v;
    end
  end

  assign hit1_hi = mask_hi & raw_hit1;
  assign hit1_lo = mask_lo & raw_hit1;
  assign unk_hi  = mask_hi & raw_unk;
  assign unk_lo  = mask_lo & raw_unk;

  // Parallel lightweight youngest-raw_unk finder (pure FF sq.va_v/suppress + mask; finishes ~200ps before can_spec).
  logic [SQ-1:0]  unk_hi_rev, unk_lo_rev, unk_hi_oh, unk_lo_oh;
  /* verilator lint_off UNUSEDSIGNAL */  // root1.u == 1 guarantees an unk exists whenever use_unk == 1
  logic           unk_hi_any;
  /* verilator lint_on UNUSEDSIGNAL */
  logic           unk_lo_any;
  logic [SQW-1:0] unk_hi_rix, unk_lo_rix, unk_hi_idx, unk_lo_idx, unk_idx;

  always_comb begin
    for (int j = 0; j < SQ; j++) begin
      unk_hi_rev[SQ - 1 - j] = unk_hi[j];
      unk_lo_rev[SQ - 1 - j] = unk_lo[j];
    end
  end

  ttg_first_set #(.N(SQ)) u_unk_hi_fs (.req(unk_hi_rev), .onehot(unk_hi_oh), .any(unk_hi_any));
  ttg_first_set #(.N(SQ)) u_unk_lo_fs (.req(unk_lo_rev), .onehot(unk_lo_oh), .any(unk_lo_any));
  ttg_onehot_to_idx #(.N(SQ), .IDXW(SQW)) u_unk_hi_ix (.onehot(unk_hi_oh), .idx(unk_hi_rix));
  ttg_onehot_to_idx #(.N(SQ), .IDXW(SQW)) u_unk_lo_ix (.onehot(unk_lo_oh), .idx(unk_lo_rix));

  assign unk_hi_idx = ~unk_hi_rix;  // SQ = 64: (63 - rix) == ~rix
  assign unk_lo_idx = ~unk_lo_rix;
  assign unk_idx    = unk_lo_any ? unk_lo_idx : unk_hi_idx;

  // 6-level binary associative reduction tree per half with fixed spec_ok=1 (packed stage arrays: EXP-094 safe).
  cam_node_t [63:0] hi_l0, lo_l0;
  cam_node_t [31:0] hi_l1, lo_l1;
  cam_node_t [15:0] hi_l2, lo_l2;
  cam_node_t [7:0]  hi_l3, lo_l3;
  cam_node_t [3:0]  hi_l4, lo_l4;
  cam_node_t [1:0]  hi_l5, lo_l5;
  cam_node_t        hi_root, lo_root, root1;
  logic [SQW:0]     cand1_p1, unk_p1, cand1_tag, unk_tag;
  logic             use_unk;

  always_comb begin
    for (int j = 0; j < SQ; j++) begin
      hi_l0[j] = '{h: hit1_hi[j], u: unk_hi[j] && !hit1_hi[j], m: raw_unk[j], idx: SQW'(j)};
      lo_l0[j] = '{h: hit1_lo[j], u: unk_lo[j] && !hit1_lo[j], m: raw_unk[j], idx: SQW'(j)};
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
    hi_root   = cam_merge(hi_l5[0], hi_l5[1]);
    lo_root   = cam_merge(lo_l5[0], lo_l5[1]);
    root1     = cam_merge(hi_root, lo_root);

    cand1_p1  = {1'b0, root1.idx} + (SQW + 1)'(1);
    unk_p1    = {1'b0, unk_idx}   + (SQW + 1)'(1);
    cand1_tag = {(lo_root.h  ? !head_flag : head_flag) ^ cand1_p1[SQW], cand1_p1[SQW-1:0]};
    unk_tag   = {(unk_lo_any ? !head_flag : head_flag) ^ unk_p1[SQW],   unk_p1[SQW-1:0]};

    // Algebraic root merge with late spec_ok (1-2 gates from spec_ok to cand_v / cand / unk / mdp_blk / lo_tag).
    use_unk   = !spec_ok && root1.u;
    cand_v    = root1.h || use_unk;
    cand      = use_unk ? unk_idx : root1.idx;
    unk       = spec_ok && root1.u;
    mdp_blk   = spec_ok && root1.h && root1.m;
    lo_tag    = use_unk ? unk_tag : (root1.h ? cand1_tag : {head_flag, head});
  end

endmodule

`default_nettype wire
