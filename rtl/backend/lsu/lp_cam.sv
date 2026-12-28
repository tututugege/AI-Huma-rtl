// Ref: back-end/Lsu/LsuPipeInternal.h  stq_cam_s3 (A1-v2: va_h6 filter + 32b Sv39 synonym guard, ZERO DTLB!)
`default_nettype none

// L2a Stage-1 STLF CAM of one load slot: 64 parallel comparators over purely registered STQ state.
// - When ld_pa_v == 1 (known-PA replay): compares 9b VA[11:3] + 6b XOR-PPN (15b) + byte-mask overlap (exact S3a).
// - When ld_pa_v == 0 (pass 1, ZERO DTLB!): compares 9b VA[11:3] + 6b XOR-VA[35:12] (`va_h6`) + byte-mask overlap
//   to eliminate 4K false-alias CF_REPLAY, while simultaneously collecting `syn_nopa` (1b) + `syn_ppnh5_mask` (32b
//   bitmask of `s3a_ppn_h5(sq.paddr[35:12])` over all older same-4K diff-va_h6 stores) for 100% Sv39 synonym safety
//   verified in Cycle 3!
module lp_cam
  import ttg_cfg_pkg::*;
  import lp_pkg::*;
(
  input  logic [11:0]             voff,       // load page offset paddr[11:0] == vaddr[11:0]
  input  logic [2:0]              func3,
  input  logic                    ld_pa_v,    // 0 on pass 1 (pure-FF VA), 1 on replay with known PA
  input  logic [S3A_PPN_HW-1:0]   l_ppn_h,    // S3a: 6-bit XOR-folded load PPN (used when ld_pa_v == 1)
  input  logic [S3A_PPN_HW-1:0]   l_va_h6,    // A1-v2: 6-bit XOR-folded load VA[35:12] (used when ld_pa_v == 0)
  input  logic [8:0]              paddr_m1_lo,// precomputed vaddr[11:3] - 1 (for misaligned store cm check)
  input  logic [SQW-1:0]          snap_idx,
  input  logic                    snap_flag,
  input  logic [SQW-1:0]          head,
  input  logic [SQ-1:0]           head_ge_q,
  input  logic                    head_flag,
  input  logic [SQ-1:0]           alive_w,
  /* verilator lint_off UNUSEDSIGNAL */  // only low 12b offset / func3 / Store Set / valid flags of sq are read
  input  lp_stq_t                 sq [SQ],
  /* verilator lint_on UNUSEDSIGNAL */
  input  logic [S3A_PPN_HW-1:0]   sq_ppn_h  [SQ], // shared 6b XOR-folded STQ PPNs
  input  logic [S3A_PPN_HW-1:0]   sq_va_h6  [SQ], // shared 6b XOR-folded STQ VA[35:12]
  input  logic [S3A_PPN_H5W-1:0]  sq_ppn_h5 [SQ], // shared 5b XOR-folded STQ PPNs for 32b synonym mask
  input  logic                    spec_ok,   // memory speculation: !lrsc && (owns_rawq || rawq_free)
  input  logic                    ld_ss_v,   // load Store Set active
  input  logic [SSIDW-1:0]        ld_ssid,   // load Store Set ID
  output logic                    cand_v,
  output logic [SQW-1:0]          cand,
  output logic                    unk,       // an older store younger than cand was passed with unknown address
  output logic                    mdp_blk,   // candidate is an unknown-address store blocked by Store Set
  output logic [SQW:0]            lo_tag,    // 7-bit STQ tag lower bound for post-DTLB violation check
  output logic                    syn_nopa,  // A1-v2: older 4K-offset diff-va_h6 store had !pa_v -> C3 replay
  output logic [31:0]             syn_ppnh5_mask // A1-v2: 32-bit PPN-hash5 mask of older 4K-offset diff-va_h6 stores
);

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
  logic [SQ-1:0] mask_hi, mask_lo, older_m, raw_hit1, raw_unk, syn_cand;
  logic [SQ-1:0] hit1_hi, hit1_lo, unk_hi, unk_lo;

  always_comb begin
    wrap     = (snap_flag != head_flag);
    ge_snap  = (snap_idx >= head);
    full_win = (wrap && ge_snap) || (!wrap && !ge_snap);
    for (int j = 0; j < SQ; j++) lt_snap[j] = (SQW'(j) < snap_idx);
    mask_hi = alive_w & head_ge_q  & ((wrap || full_win) ? '1 : lt_snap);
    mask_lo = alive_w & ~head_ge_q & (full_win ? '1 : (wrap ? lt_snap : '0));
    older_m = mask_hi | mask_lo;
  end

  logic [7:0] l_m8;
  logic       va_not_zero;
  assign l_m8        = byte_mask8(voff[2:0], func3);
  assign va_not_zero = (voff[11:3] != 9'd0);

  for (genvar b = 0; b < 4; b++) begin : g_bank
    logic [8:0]              vo_b, pa_m1_lo_b;
    logic                    ld_pa_v_b;
    logic [S3A_PPN_HW-1:0]   l_ppn_h_b, l_va_h6_b;
    logic [7:0]              l_m_b;
    logic                    va_nz_b;
    logic                    ld_ss_v_b;
    logic [SSIDW-1:0]        ld_ssid_b;

    assign vo_b       = voff[11:3];
    assign pa_m1_lo_b = paddr_m1_lo;
    assign ld_pa_v_b  = ld_pa_v;
    assign l_ppn_h_b  = l_ppn_h;
    assign l_va_h6_b  = l_va_h6;
    assign l_m_b      = l_m8;
    assign va_nz_b    = va_not_zero;
    assign ld_ss_v_b  = ld_ss_v;
    assign ld_ssid_b  = ld_ssid;

    for (genvar i = 0; i < 16; i++) begin : g_cmp
      localparam int J = b * 16 + i;
      logic        eq0_lo, l_s1_p, c0, cm, ppn_h_eq, va_h_eq, ov_s1, eq0_c0, ls1_cm;
      logic [14:0] s_m;
      logic        ss_match;

      assign eq0_lo   = (sq[J].paddr[11:3] == vo_b);
      assign l_s1_p   = (sq[J].paddr[11:3] == pa_m1_lo_b) && va_nz_b;
      assign ppn_h_eq = (sq_ppn_h[J] == l_ppn_h_b);
      assign va_h_eq  = (sq_va_h6[J] == l_va_h6_b);

      assign s_m      = byte_mask15(sq[J].paddr[2:0], sq[J].func3);
      assign c0       = |(l_m_b & s_m[7:0]);
      assign cm       = |(l_m_b[6:0] & s_m[14:8]);
      assign eq0_c0   = eq0_lo && c0;
      assign ls1_cm   = l_s1_p && cm;

      // ld_pa_v==1: exact S3a; ld_pa_v==0: filter by 6b va_h6 + collect Sv39 synonym guard mask
      assign ov_s1 = ld_pa_v_b
                     ? ((eq0_c0 && (!sq[J].pa_v || ppn_h_eq)) || ls1_cm)
                     : ((eq0_c0 && va_h_eq)                   || ls1_cm);
      assign syn_cand[J] = !ld_pa_v_b && older_m[J] && !sq[J].suppress && sq[J].va_v &&
                           eq0_c0 && !va_h_eq && !ls1_cm;

      assign ss_match    = ld_ss_v_b && sq[J].ss_v && (ld_ssid_b == sq[J].ssid);
      assign raw_hit1[J] = !sq[J].suppress && (!sq[J].va_v ? ss_match : ov_s1);
      assign raw_unk[J]  = !sq[J].suppress && !sq[J].va_v;
    end
  end

  always_comb begin
    syn_nopa       = 1'b0;
    syn_ppnh5_mask = 32'd0;
    for (int j = 0; j < SQ; j++) begin
      if (syn_cand[j]) begin
        if (!sq[j].pa_v) syn_nopa = 1'b1;
        else             syn_ppnh5_mask[sq_ppn_h5[j]] = 1'b1;
      end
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
