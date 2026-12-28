// Ref: back-end/Lsu/LsuPipeInternal.h  stq_cam_s3 (S3a Two-Level Partial-Address STQ CAM + Store Sets, EXP-077)
`default_nettype none

// Un-factored reference model for L2a Stage-1 STLF CAM (S3a partial-address 9b VA[11:3] + 6b XOR-PPN):
// keeps `spec_ok` inside all 64 leaf comparators and uses a single 6-level reduction tree with embedded idx_p1,
// serving as the golden reference for W7-B algebraic factoring CEC (`cec_lp_cam`) and `w7b_lsu_cam_eq`.
module ref_lp_cam
  import ttg_cfg_pkg::*;
  import lp_pkg::*;
(
  input  logic [11:0]             voff,
  input  logic [2:0]              func3,
  input  logic                    ld_pa_v,
  input  logic [S3A_PPN_HW-1:0]   l_ppn_h,
  input  logic [S3A_PPN_HW-1:0]   l_va_h6,
  input  logic [8:0]              paddr_m1_lo,
  input  logic [SQW-1:0]          snap_idx,
  input  logic                    snap_flag,
  input  logic [SQW-1:0]          head,
  input  logic [SQ-1:0]           head_ge_q,
  input  logic                    head_flag,
  input  logic [SQ-1:0]           alive_w,
  /* verilator lint_off UNUSEDSIGNAL */  // only low 12b offset / func3 / Store Set / valid flags of sq are read
  input  lp_stq_t                 sq [SQ],
  /* verilator lint_on UNUSEDSIGNAL */
  input  logic [S3A_PPN_HW-1:0]   sq_ppn_h [SQ],
  input  logic [S3A_PPN_HW-1:0]   sq_va_h6 [SQ],
  input  logic [S3A_PPN_H5W-1:0]  sq_ppn_h5 [SQ],
  input  logic                    spec_ok,   // memory speculation: !lrsc && (owns_rawq || rawq_free)
  input  logic                    ld_ss_v,   // load Store Set active
  input  logic [SSIDW-1:0]        ld_ssid,   // load Store Set ID
  output logic                    cand_v,
  output logic [SQW-1:0]          cand,
  output logic                    unk,       // an older store younger than the candidate was passed with an unknown address
  output logic                    mdp_blk,   // candidate is an unknown-address store blocked by Store Set
  output logic [SQW:0]            lo_tag,    // 7-bit STQ tag lower bound for post-DTLB violation check
  output logic                    syn_nopa,  // A1-v2: older store passed via va_h6 mismatch has !pa_v
  output logic [31:0]             syn_ppnh5_mask // A1-v2: 32b PPN-hash5 mask of va_h6-skipped stores
);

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
  logic [SQ-1:0]   mask_hi, mask_lo, raw_hit, raw_unk, raw_syn_skip;
  logic [SQ-1:0]   hit_hi, hit_lo, unk_hi, unk_lo;

  // Unrotated split around registered head_ge_q & alive_w (eliminates serial dst_t -> older -> end_sum chain).
  // Ref: lsu_pipe_detail::stq_cam_s3
  always_comb begin
    wrap     = (snap_flag != head_flag);
    ge_snap  = (snap_idx >= head);
    full_win = (wrap && ge_snap) || (!wrap && !ge_snap);
    for (int j = 0; j < SQ; j++) lt_snap[j] = (SQW'(j) < snap_idx);
    mask_hi = alive_w & head_ge_q  & ((wrap || full_win) ? '1 : lt_snap);
    mask_lo = alive_w & ~head_ge_q & (full_win ? '1 : (wrap ? lt_snap : '0));
  end

  // S3a: 4x16 balanced fanout banks; un-factored spec_ok inside leaves.
  logic [7:0] l_m8;
  logic       va_not_zero;
  assign l_m8        = byte_mask8(voff[2:0], func3);
  assign va_not_zero = (voff[11:3] != 9'd0);

  for (genvar b = 0; b < 4; b++) begin : g_bank
    logic [8:0]            vo_b, pa_m1_lo_b;
    logic                  ld_pa_v_b;
    logic [S3A_PPN_HW-1:0] l_ppn_h_b, l_va_h6_b;
    logic [7:0]            l_m_b;
    logic                  va_nz_b;
    logic                  ld_ss_v_b, spec_ok_b;
    logic [SSIDW-1:0]      ld_ssid_b;

    assign vo_b       = voff[11:3];
    assign pa_m1_lo_b = paddr_m1_lo;
    assign ld_pa_v_b  = ld_pa_v;
    assign l_ppn_h_b  = l_ppn_h;
    assign l_va_h6_b  = l_va_h6;
    assign l_m_b      = l_m8;
    assign va_nz_b    = va_not_zero;
    assign ld_ss_v_b  = ld_ss_v;
    assign ld_ssid_b  = ld_ssid;
    assign spec_ok_b  = spec_ok;

    for (genvar i = 0; i < 16; i++) begin : g_cmp
      localparam int J = b * 16 + i;
      logic        eq0_lo, l_s1_p, c0, cm, ppn_h_eq, va_h_eq, ov_off, hi_match, ov_s1;
      logic [14:0] s_m;
      logic        ss_match, blk_unk;

      assign eq0_lo   = (sq[J].vaddr[11:3] == vo_b);
      assign l_s1_p   = (sq[J].vaddr[11:3] == pa_m1_lo_b) && va_nz_b;
      assign ppn_h_eq = (sq_ppn_h[J] == l_ppn_h_b);
      assign va_h_eq  = (sq_va_h6[J] == l_va_h6_b);

      assign s_m      = byte_mask15(sq[J].vaddr[2:0], sq[J].func3);
      assign c0       = |(l_m_b & s_m[7:0]);
      assign cm       = |(l_m_b[6:0] & s_m[14:8]);
      assign hi_match = ld_pa_v_b ? (!sq[J].pa_v || ppn_h_eq) : va_h_eq;
      assign ov_s1    = (eq0_lo && c0 && hi_match) || (l_s1_p && cm);

      assign ss_match        = ld_ss_v_b && sq[J].ss_v && (ld_ssid_b == sq[J].ssid);
      assign blk_unk         = !spec_ok_b || ss_match;
      assign raw_hit[J]      = !sq[J].suppress && (!sq[J].va_v ? blk_unk : ov_s1);
      assign raw_unk[J]      = !sq[J].suppress && !sq[J].va_v;
      assign raw_syn_skip[J] = !ld_pa_v_b && !sq[J].suppress && sq[J].va_v &&
                               (eq0_lo && c0) && !va_h_eq && !(l_s1_p && cm);
    end
  end

  always_comb begin
    logic [SQ-1:0] older_mask;
    older_mask     = mask_hi | mask_lo;
    syn_nopa       = 1'b0;
    syn_ppnh5_mask = 32'd0;
    for (int j = 0; j < SQ; j++) begin
      if (older_mask[j] && raw_syn_skip[j]) begin
        if (!sq[j].pa_v) syn_nopa = 1'b1;
        else             syn_ppnh5_mask[sq_ppn_h5[j]] = 1'b1;
      end
    end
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
