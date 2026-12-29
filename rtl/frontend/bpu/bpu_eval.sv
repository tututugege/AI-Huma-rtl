// Ref: front-end/BPU/BPU_pipe.h (Single-Set 2-Ahead BPU + BTB-X btbx_u256_opt: S0/S2 fold3 + direct slot-3 RAS)
`default_nettype none

module bpu_eval import ttg_cfg_pkg::*; import bpu_pkg::*; import bpu_stage_pkg::*; import bpu_types_pkg::*; (
  input  logic                    refetch,
  // S0 inputs
  input  logic [XLEN_BITS-1:0]    s0_base,
  input  logic [XLEN_BITS-1:0]    s0_bnd,
  input  logic [4:0]              spec_tail5,
  input  ex_fh_t                  spec_ex_fh,
  input  logic                    s0_ras_nonempty,
  input  logic [XLEN_BITS-1:0]    s0_ras_top,
  input  ftb_ah_pipe_t            ah_a1_raw_q,
  input  aftb_set_t               ah_aftb_a1_q,
  input  logic                    ah_a1_hold_b1_q,
  /* verilator lint_off UNUSEDSIGNAL */  // valid/base_tag arrive via pure-FF s0_aat_valid/s0_aat_tag
  input  aat_pred_t               s0_aat_src,
  /* verilator lint_on UNUSEDSIGNAL */
  input  logic                    s0_aat_valid,
  input  logic [11:0]             s0_aat_tag,
  input  logic                    s0_aat_imli_bwd_nt,
  input  logic                    s0_aat_imli_bwd_tk,
  input  logic                    ftb0_hit,
  input  uftb_pay_t               ftb0_pay,
  input  ftb0_pre_t               ftb0_pre,
  input  far_hi_state_t           far_hi,
  input  logic [63:0]             ah_use_alt,
  // S2 inputs (r1_q + Main FTB1 SRAM + self0 FF)
  /* verilator lint_off UNUSEDSIGNAL */
  input  blk_t                    r1_q,
  /* verilator lint_on UNUSEDSIGNAL */
  input  ah_pred_meta_t           r1_ah_meta_q,
  input  logic                    self0_v_q,
  input  ftb_ah_raw_t             self0_raw_q,
  input  logic                    s2_ftb_hit,
  input  logic [1:0]              s2_ftb_way,
  input  ftb_ent_t                s2_ftb_ent,
  input  logic [FTB_BLK_ID_W-1:0] blk_seq_q,
  // S0 outputs
  output logic                    ah_src_v,
  output logic                    ah_hit,
  output ah_dir_itt_t             s0_ah_dir_itt,
  output pred_t                   g0,
  output sc_blk_hist_t            s0_blk_hist,
  output logic                    s0_imli_bwd_nt,
  output logic                    s0_imli_bwd_tk,
  output ah_pred_meta_t           s0_ah_meta,
  output logic                    s0_aftb_hit,
  output logic                    s0_aftb_used,
  output logic                    s0_aat_used,
  output logic [AFTB_WAY_W-1:0]   s0_aftb_way,
  output logic                    s0_aftb_inv_v,
  output logic [AFTB_WAY_W-1:0]   s0_aftb_inv_way,
  // S2 outputs
  output pred_t                   fin,
  output logic                    fin_diff,
  output sc_blk_hist_t            s2_blk_hist,
  output logic                    s2_imli_bwd_nt,
  output logic                    s2_imli_bwd_tk,
  output logic                    s2_ah_self0,
  output ftb1_lookup_meta_t       s2_ftb1_meta,
  output ah_pred_meta_t           s2_ah_meta,
  // Decoded S2 slot vectors shared with bpu_s2_late_eval (zero duplicate BTB-X decoders)
  output logic [XLEN_BITS-1:0]    s2_bnd_o,
  output logic [4:0]              s2_nslots_o,
  output logic [FTB_SLOTS-1:0]    s2_in_rng_o,
  output logic [FTB_SLOTS-1:0]    s2_win_o,
  output logic [3:0]              s2_slot_off_o    [FTB_SLOTS],
  output logic [2:0]              s2_slot_ty_o     [FTB_SLOTS],
  output logic [XLEN_BITS-1:0]    s2_slot_next_o   [FTB_SLOTS],
  output logic [HSYM_W-1:0]       s2_slot_hbits_o  [FTB_SLOTS],
  output logic [1:0]              s2_slot3_ras_op_o,
  output logic [XLEN_BITS-1:0]    s2_slot3_ras_val_o,
  output logic                    s2_slot3_rvc_o,
  output logic [FTB_SLOTS-1:0]    s2_slot_is_bwd_o,
  output logic [NLANE-1:0]        out_pred_dir,
  output logic [FTB_BLK_ID_W-1:0] out_blk_id
);

  // Fast 2-level 4-bit popcount (avoids 4-stage serial XOR chain on blk_hist.n[1])
  function automatic logic [2:0] eval_popcnt4(input logic [3:0] e);
    logic a01, o01, a23, o23;
    a01 = e[0] & e[1];
    o01 = e[0] | e[1];
    a23 = e[2] & e[3];
    o23 = e[2] | e[3];
    return {a01 & a23, ((a01 | a23) | (o01 & o23)) & ~(a01 & a23), (e[0] ^ e[1]) ^ (e[2] ^ e[3])};
  endfunction

  // Balanced 4-level 26-bit incrementer/decrementer (prevents Yosys ripple-AND chain on +26'd1 / -26'd1!)
  function automatic logic [25:0] fast_inc26(input logic [25:0] x);
    logic [5:0]  c0, c1, c2;
    logic [7:0]  c3;
    logic        a0, a1, a2, p1, p2, p3;
    c0 = x[5:0]   + 6'd1;
    c1 = x[11:6]  + 6'd1;
    c2 = x[17:12] + 6'd1;
    c3 = x[25:18] + 8'd1;
    a0 = &x[5:0];
    a1 = &x[11:6];
    a2 = &x[17:12];
    p1 = a0;
    p2 = a0 & a1;
    p3 = a0 & a1 & a2;
    return {p3 ? c3 : x[25:18], p2 ? c2 : x[17:12], p1 ? c1 : x[11:6], c0};
  endfunction

  function automatic logic [25:0] fast_dec26(input logic [25:0] x);
    logic [5:0]  c0, c1, c2;
    logic [7:0]  c3;
    logic        z0, z1, z2, b1, b2, b3;
    c0 = x[5:0]   - 6'd1;
    c1 = x[11:6]  - 6'd1;
    c2 = x[17:12] - 6'd1;
    c3 = x[25:18] - 8'd1;
    z0 = ~(|x[5:0]);
    z1 = ~(|x[11:6]);
    z2 = ~(|x[17:12]);
    b1 = z0;
    b2 = z0 & z1;
    b3 = z0 & z1 & z2;
    return {b3 ? c3 : x[25:18], b2 ? c2 : x[17:12], b1 ? c1 : x[11:6], c0};
  endfunction

  // Balanced 3-level wide reduction trees (prevents Yosys 15-level NOR2->INV ripple chains on != '1 / != 0!)
  function automatic logic fast_any1_32(input logic [31:0] x);
    logic [7:0] o1;
    logic [1:0] o2;
    for (int i = 0; i < 8; i++) o1[i] = |x[i * 4 +: 4];
    o2[0] = |o1[3:0];
    o2[1] = |o1[7:4];
    return o2[0] | o2[1];
  endfunction

  function automatic logic fast_all1_52(input logic [51:0] x);
    logic [12:0] a1;
    logic [3:0]  a2;
    for (int i = 0; i < 13; i++) a1[i] = &x[i * 4 +: 4];
    a2[0] = &a1[3:0];
    a2[1] = &a1[7:4];
    a2[2] = &a1[11:8];
    a2[3] = a1[12];
    return &a2;
  endfunction

  function automatic logic fast_any1_63(input logic [62:0] x);
    logic [15:0] o1;
    logic [3:0]  o2;
    for (int i = 0; i < 15; i++) o1[i] = |x[i * 4 +: 4];
    o1[15] = |x[62:60];
    for (int i = 0; i < 4; i++) o2[i] = |o1[i * 4 +: 4];
    return |o2;
  endfunction

  function automatic logic [15:0] fast_inc16(input logic [15:0] x);
    logic [3:0] c0, c1, c2, c3;
    logic       a0, a1, a2;
    c0 = x[3:0]   + 4'd1;
    c1 = x[7:4]   + 4'd1;
    c2 = x[11:8]  + 4'd1;
    c3 = x[15:12] + 4'd1;
    a0 = &x[3:0];
    a1 = &x[7:4];
    a2 = &x[11:8];
    return {(a0 & a1 & a2) ? c3 : x[15:12], (a0 & a1) ? c2 : x[11:8], a0 ? c1 : x[7:4], c0};
  endfunction

  function automatic logic [57:0] fast_inc58(input logic [57:0] x);
    logic [15:0] p0, p1, p2;
    logic [9:0]  p3;
    logic        a0, a1, a2;
    p0 = fast_inc16(x[15:0]);
    p1 = fast_inc16(x[31:16]);
    p2 = fast_inc16(x[47:32]);
    p3 = x[57:48] + 10'd1;
    a0 = (&x[3:0]) & (&x[7:4]) & (&x[11:8]) & (&x[15:12]);
    a1 = (&x[19:16]) & (&x[23:20]) & (&x[27:24]) & (&x[31:28]);
    a2 = (&x[35:32]) & (&x[39:36]) & (&x[43:40]) & (&x[47:44]);
    return {(a0 & a1 & a2) ? p3 : x[57:48],
            (a0 & a1)      ? p2 : x[47:32],
            a0             ? p1 : x[31:16],
            p0};
  endfunction

  // Fast physical-slot ExTAGE pair evaluator:
  //   - Operates directly on physical slot raw data (ZERO path_bit 204b mux before tag compare!)
  //   - Balanced 3-level 6-input XOR (ab_x ^ (tf1_rep ^ r.tag)) + shared 10-bit tag compare for inv=0/1
  //   - Precomputed t=0 wuz[t][w] + 3-pair balanced (H/M/L) direct (p0, p1) merge (4-5 gates after hit!)
  typedef struct packed {
    ah_slot_tage_t      st;
    ex_tage_slot_meta_t meta;
    logic               p0;
    logic               p1;
  } eval_tage_sel_t;

  typedef struct packed {
    eval_tage_sel_t lo; // tag_msb_inv = 0 (logical slots 0, 1)
    eval_tage_sel_t hi; // tag_msb_inv = 1 (logical slots 2, 3)
  } eval_tage_pair_t;

  function automatic eval_tage_sel_t eval_ex_tage_from_hits(
    input logic [EX_TN-1:0]                        h0,
    input logic [EX_TN-1:0]                        h1,
    input logic [EX_TN-1:0]                        wuz0_ua,
    input logic [EX_TN-1:0]                        wuz1_ua,
    input logic [EX_TN-1:0][EX_TAGE_WAYS-1:0][2:0] r_cnt,
    input logic [EX_TN-1:0][EX_TAGE_WAYS-1:0][1:0] r_useful
  );
    eval_tage_sel_t    res;
    logic [EX_TN-1:0]  hit, p_oh, a_oh, t_way, t_ge4, t_wuz;
    logic [2:0]        t_cnt [EX_TN];
    logic [1:0]        t_u   [EX_TN];
    logic              h54_any, h54_one, h32_any, h32_one;
    logic              any_a, prov_dir, alt_dir, use_alt;
    logic [3:0]        pcpn;
    logic [2:0]        prov_cnt_h;
    logic [1:0]        prov_u_h;
    // 3-pair balanced direct (p0, p1) merge variables
    logic              h_any, h_two, h_d1, h_u1, h_d2;
    logic              m_any, m_two, m_d1, m_u1, m_d2;
    logic              l_any, l_two, l_d1, l_u1, l_d2;
    logic              ml_any, ml_d1;
    logic              h_p0, h_p1, m_p0, m_p1, l_p0, l_p1;

    res = '0;
    for (int t = 0; t < EX_TN; t++) begin
      hit[t]   = h0[t] || h1[t];
      t_way[t] = !h0[t];
      t_cnt[t] = h0[t] ? r_cnt[t][0]    : r_cnt[t][1];
      t_u[t]   = h0[t] ? r_useful[t][0] : r_useful[t][1];
      t_ge4[t] = h0[t] ? r_cnt[t][0][2] : r_cnt[t][1][2];
      t_wuz[t] = h0[t] ? wuz0_ua[t]     : wuz1_ua[t];
    end

    // Direct 3-pair (H={5,4}, M={3,2}, L={1,0}) flat 1-hot merge for timing-critical (p0, p1)
    h_any = hit[5] | hit[4];
    h_two = hit[5] & hit[4];
    h_d1  = hit[5] ? t_ge4[5] : t_ge4[4];
    h_u1  = hit[5] ? t_wuz[5] : t_wuz[4];
    h_d2  = t_ge4[4];

    m_any = hit[3] | hit[2];
    m_two = hit[3] & hit[2];
    m_d1  = hit[3] ? t_ge4[3] : t_ge4[2];
    m_u1  = hit[3] ? t_wuz[3] : t_wuz[2];
    m_d2  = t_ge4[2];

    l_any = hit[1] | hit[0];
    l_two = hit[1] & hit[0];
    l_d1  = hit[1] ? t_ge4[1] : t_ge4[0];
    l_u1  = hit[1] ? t_wuz[1] : t_wuz[0];
    l_d2  = t_ge4[0];

    ml_any = m_any | l_any;
    ml_d1  = m_any ? m_d1 : l_d1;

    h_p0 = h_u1 ? (h_two ? h_d2 : (ml_any & ml_d1)) : h_d1;
    h_p1 = h_u1 ? (h_two ? h_d2 : (!ml_any | ml_d1)) : h_d1;
    m_p0 = m_u1 ? (m_two ? m_d2 : (l_any  & l_d1))  : m_d1;
    m_p1 = m_u1 ? (m_two ? m_d2 : (!l_any  | l_d1))  : m_d1;
    l_p0 = l_u1 ? (l_two & l_d2) : l_d1;
    l_p1 = l_u1 ? (!l_two | l_d2) : l_d1;

    begin
      logic g_h, g_m, g_l, g_none;
      g_h    =  h_any;
      g_m    = ~h_any &  m_any;
      g_l    = ~h_any & ~m_any &  l_any;
      g_none = ~h_any & ~m_any & ~l_any;
      res.p0 = (g_h & h_p0) | (g_m & m_p0) | (g_l & l_p0);
      res.p1 = (g_h & h_p1) | (g_m & m_p1) | (g_l & l_p1) | g_none;
    end

    // Metadata & ah_dir_itt outputs (parallel non-critical path to r0_q / r0_ah_meta_q)
    h54_any = h_any;
    h54_one = hit[5] ^ hit[4];
    h32_any = m_any;
    h32_one = hit[3] ^ hit[2];

    p_oh[5] = hit[5];
    p_oh[4] = hit[4] & ~hit[5];
    p_oh[3] = hit[3] & ~h54_any;
    p_oh[2] = hit[2] & ~h54_any & ~hit[3];
    p_oh[1] = hit[1] & ~h54_any & ~h32_any;
    p_oh[0] = hit[0] & ~h54_any & ~h32_any & ~hit[1];

    a_oh[5] = 1'b0;
    a_oh[4] = hit[4] & hit[5];
    a_oh[3] = hit[3] & h54_one;
    a_oh[2] = hit[2] & ((h54_one & ~hit[3]) | (~h54_any & hit[3]));
    a_oh[1] = hit[1] & ((h54_one & ~h32_any) | (~h54_any & h32_one));
    a_oh[0] = hit[0] & ((h54_one & ~h32_any & ~hit[1]) |
                        (~h54_any & h32_one & ~hit[1]) |
                        (~h54_any & ~h32_any & hit[1]));

    any_a      = |a_oh;
    pcpn       = 4'(EX_TN);
    prov_cnt_h = 3'd0;
    prov_u_h   = 2'd0;
    for (int t = 0; t < EX_TN; t++) begin
      if (p_oh[t]) begin
        pcpn       = 4'(t);
        prov_cnt_h = t_cnt[t];
        prov_u_h   = t_u[t];
      end
    end
    prov_dir              = |(p_oh & t_ge4);
    alt_dir               = |(a_oh & t_ge4);
    use_alt               = |(p_oh & t_wuz);
    res.st.pcpn           = pcpn;
    res.st.prov_dir       = prov_dir;
    res.st.alt_is_tagged  = any_a;
    res.st.alt_dir        = alt_dir;
    res.st.use_alt        = use_alt;
    res.meta.pcpn         = pcpn;
    res.meta.prov_way     = |(p_oh & t_way);
    res.meta.prov_cnt     = prov_cnt_h;
    res.meta.prov_u       = prov_u_h;
    res.meta.useful       = r_useful;
    return res;
  endfunction

  function automatic eval_tage_pair_t eval_ex_tage_phys_pair(
    input logic [EX_TAGE_TAG_W-1:0]            a_x,
    input logic [EX_TN-1:0][EX_TAGE_TAG_W-1:0] b_x,
    input logic [EX_TN-1:0][EX_TAGE_TAG_W-1:0] tf1_rep,
    input logic                                ua_le,
    input ex_tage_slot_raw_t                   r
  );
    eval_tage_pair_t  pair_r;
    logic [EX_TN-1:0] h0_lo, h1_lo, h0_hi, h1_hi, wuz0_ua, wuz1_ua;
    for (int t = 0; t < EX_TN; t++) begin
      logic [EX_TAGE_TAG_W-1:0] c0, c1, d0, d1;
      logic                     g0_0, g1_0, g2_lo0, g2_hi0;
      logic                     g0_1, g1_1, g2_lo1, g2_hi1;
      // 2-level 6-input XOR (a_x || b_x || c -> single XOR3!) + 2-level 3xNOR4+AND3 12-bit tag match (4 gates total!)
      c0       = tf1_rep[t] ^ r.tag[t][0];
      c1       = tf1_rep[t] ^ r.tag[t][1];
      d0       = a_x ^ b_x[t] ^ c0;
      d1       = a_x ^ b_x[t] ^ c1;
      g0_0     = ~(|d0[3:0]);
      g1_0     = ~(|d0[7:4]);
      g2_lo0   = ~(|{r.sup_mask_w[0][t],  d0[10], d0[9:8]});
      g2_hi0   = ~(|{r.sup_mask_w[0][t], ~d0[10], d0[9:8]});
      h0_lo[t] = g0_0 & g1_0 & g2_lo0;
      h0_hi[t] = g0_0 & g1_0 & g2_hi0;
      g0_1     = ~(|d1[3:0]);
      g1_1     = ~(|d1[7:4]);
      g2_lo1   = ~(|{r.sup_mask_w[1][t],  d1[10], d1[9:8]});
      g2_hi1   = ~(|{r.sup_mask_w[1][t], ~d1[10], d1[9:8]});
      h1_lo[t] = g0_1 & g1_1 & g2_lo1;
      h1_hi[t] = g0_1 & g1_1 & g2_hi1;
      wuz0_ua[t] = ua_le && ((r.cnt[t][0] == 3'd3) || (r.cnt[t][0] == 3'd4)) && (r.useful[t][0] == 2'd0);
      wuz1_ua[t] = ua_le && ((r.cnt[t][1] == 3'd3) || (r.cnt[t][1] == 3'd4)) && (r.useful[t][1] == 2'd0);
    end
    pair_r.lo = eval_ex_tage_from_hits(h0_lo, h1_lo, wuz0_ua, wuz1_ua, r.cnt, r.useful);
    pair_r.hi = eval_ex_tage_from_hits(h0_hi, h1_hi, wuz0_ua, wuz1_ua, r.cnt, r.useful);
    return pair_r;
  endfunction

  // Precomputed t=0 use_alt <= 8 predicate vector (shared by S0 and S2)
  logic [15:0] ua_le_vec;
  always_comb begin
    for (int i = 0; i < 16; i++) begin
      ua_le_vec[i] = !ah_use_alt[i * 4 + 3] || (ah_use_alt[i * 4 +: 3] == 3'd0);
    end
  end

  // ---- S0 Stage 1: 2-Ahead FF select (physical-slot paired eval + balanced 3-level XOR) ----
  // phys_p0/p1 indexed by {inv (k>=2), phys_sl}: avoids 1 gate of path_bit swap on critical S0 eval!
  logic [FTB_SLOTS-1:0] s0_phys_p0, s0_phys_p1;

  always_comb begin
    logic [31:0]                         wc;
    logic [10:0]                         wk11, wc_x11;
    logic [FTB_TAG_W-1:0]                s0_itt_base_x;
    logic                                s0_ua_le;
    logic [EX_TN-1:0][EX_TAGE_TAG_W-1:0] s0_k_tf0, s0_tf1_rep;
    itt_ix_t                             s0_itt_ix;
    eval_tage_pair_t                     ps_pair [EX_TAGE_SLOTS];
    eval_tage_sel_t                      sl_sel  [FTB_SLOTS];
    ftb_itt_sel_t                        s0_itt;
    logic                                pbit;

    ah_src_v      = !refetch && ah_a1_raw_q.valid && !ah_a1_hold_b1_q;
    wk11          = ah_a1_raw_q.key_base[10:0];
    wc            = ah_blk_w(s0_base);
    pbit          = ah_a1_raw_q.path_bit;
    s0_ua_le      = fast_any1_32(wc) ? ua_le_vec[wc[5:2]] : ua_le_vec[wk11[5:2]];
    // FH13 coprime 2-copy {11,10} + NO_MORSL: balanced 2-level 6-input XOR (wc_x11 || k_tf0 || c0 -> XOR3!)
    wc_x11        = wc[10:0] ^ wc[21:11];
    s0_itt_base_x = (wc[9:0] ^ wc[19:10]) ^ wk11[9:0];
    for (int t = 0; t < EX_TN; t++) begin
      logic [10:0] tf0, rot_tf0;
      logic [9:0]  tf1;
      tf0           = (t == 0) ? {6'd0, spec_tail5} : spec_ex_fh.f0[t - 1];
      tf1           = (t == 0) ? {5'd0, spec_tail5} : spec_ex_fh.f1[t - 1];
      rot_tf0       = {tf0[5:0], tf0[10:6]};
      s0_k_tf0[t]   = wk11 ^ rot_tf0;
      s0_tf1_rep[t] = {tf1, tf1[9]};
    end
    s0_itt_ix = '0;
    for (int k = 0; k < NITT; k++) begin
      s0_itt_ix.tag[k] = s0_itt_base_x ^
                         10'(ah_coprime_tag_h(spec_ex_fh.f0[ITT_EX_MAP[k] - 1],
                                              spec_ex_fh.f1[ITT_EX_MAP[k] - 1]));
    end

    ps_pair[0] = eval_ex_tage_phys_pair(wc_x11, s0_k_tf0, s0_tf1_rep, s0_ua_le, ah_a1_raw_q.raw.ex_tage_raw[0]);
    ps_pair[1] = eval_ex_tage_phys_pair(wc_x11, s0_k_tf0, s0_tf1_rep, s0_ua_le, ah_a1_raw_q.raw.ex_tage_raw[1]);

    // Unswapped physical-slot (p0, p1) indexed by {inv, phys_sl}
    s0_phys_p0 = {ps_pair[1].hi.p0, ps_pair[0].hi.p0, ps_pair[1].lo.p0, ps_pair[0].lo.p0};
    s0_phys_p1 = {ps_pair[1].hi.p1, ps_pair[0].hi.p1, ps_pair[1].lo.p1, ps_pair[0].lo.p1};

    sl_sel[0] = pbit ? ps_pair[1].lo : ps_pair[0].lo;
    sl_sel[1] = pbit ? ps_pair[0].lo : ps_pair[1].lo;
    sl_sel[2] = pbit ? ps_pair[1].hi : ps_pair[0].hi;
    sl_sel[3] = pbit ? ps_pair[0].hi : ps_pair[1].hi;

    s0_itt        = '0;
    s0_ah_dir_itt = '0;
    s0_ah_meta    = '0;
    for (int k = 0; k < FTB_SLOTS; k++) begin
      s0_ah_dir_itt.s[k].pcpn     = 4'(EX_TN);
      s0_ah_meta.ex_tage[k].pcpn  = 4'(EX_TN);
    end

    if (ah_src_v) begin
      s0_ah_meta.path_bit = pbit;
      s0_ah_dir_itt.valid = 1'b1;
      for (int k = 0; k < FTB_SLOTS; k++) begin
        s0_ah_dir_itt.s[k]    = sl_sel[k].st;
        s0_ah_meta.ex_tage[k] = sl_sel[k].meta;
      end
      s0_itt                = ftb_itt_select(s0_itt_ix, ah_a1_raw_q.raw.itt_raw);
      s0_ah_dir_itt.itt_hit = s0_itt.hit;
      s0_ah_dir_itt.itt_tgt = sv39_pack(s0_itt.target);
      s0_ah_meta.itt        = ftb_itt_meta(s0_itt_ix, ah_a1_raw_q.raw.itt_raw);
    end
  end

  // ---- S0 Stage 1b: Pure-FF 8-way AFTB flat 3-gate tag match || per-way CSA+KS sum14/bwd[0..3]/sp/sfb/rk_hit ----
  typedef struct packed {
    logic [2:0][13:0]          sum14;      // 42b: precomputed t=0 3:2 CSA + 2-op Kogge-Stone sum14
    logic [FTB_SLOTS-1:0]      bwd;        //  4b: precomputed t=0 backward flag for ALL 4 slots (incl. tail!)
    logic [FTB_SLOTS-1:0]      a_cond;     //  4b: precomputed t=0 conditional-in-range mask
    logic [FTB_SLOTS-1:0][3:0] sp;         // 16b: precomputed t=0 1-hot ExTAGE strobe {sp11,sp10,sp01,sp00}
    logic [FTB_SLOTS-1:0]      sfb;        //  4b: precomputed t=0 fallback/uncond taken mask
    logic [5:0]                off_lt;     //  6b: precomputed t=0 pairwise (off[j] <  off[k])
    logic [5:0]                off_le;     //  6b: precomputed t=0 pairwise (off[j] <= off[k])
    logic [FTB_SLOTS-1:0][FTB_SLOTS-1:0] rk_hit; // 16b: precomputed t=0 conditional rank 1-hot
    logic [FTB_SLOTS-1:0][3:0] off;        // 16b: slot offsets
    logic                      carried;    //  1b
    logic                      ts_rvc;     //  1b
    logic [2:0]                ts_ty;      //  3b
    logic                      ts_far;     //  1b
    logic [FTB_FAR_W-1:0]      ts_far_idx; //  4b
    logic [FTB_S0_TGT_B-1:0]   ts_tgt20;   // 20b
  } aftb_pre_pay_t; // 138b: zero adder, zero 20b bwd3 cmp, zero is_dir_3->sp strobe after aftb_oh!

  logic [AFTB_TAG_W-1:0]            aftb_w01;
  logic [AFTB_WAYS-1:0]             aftb_m, aftb_oh, aftb_inv, aftb_inv_oh;
  logic                             aftb_hit_raw, aftb_hit, aftb_inv_v_raw;
  logic [AFTB_WAY_W-1:0]            aftb_way_raw, aftb_inv_way_raw;
  logic [$bits(aftb_pre_pay_t)-1:0] aftb_pre_arr [AFTB_WAYS];
  logic [$bits(aftb_pre_pay_t)-1:0] aftb_pre_bits;
  aftb_pre_pay_t                    aftb_pre;

  // Shared S0 base geometry computed at t=0 via balanced prefix trees (shared by Path A & Path U)
  logic [31:0]            aftb_w_s0;
  logic                   s0_bnd_nz_c, s0_car_ok_c, s0_itt_hit_c;
  logic [NLANE-1:0]       s0_off_ok_c;
  logic [FTB_VA_BITS-1:0] s0_base_va_c;
  logic [11:0]            s0_base_lo_c;
  logic [25:0]            s0_base_hi_c, s0_base_hi_p1_c, s0_base_hi_m1_c;
  logic                   s0_pc_m2_msb_c;
  logic [NLANE-1:0]       s0_pc_off_msb_c;
  logic [19:0]            s0_pc_m2_lo20_c;
  logic [19:0]            s0_pc_off_lo20_c [NLANE];
  logic [HSYM_W-1:0]      s0_hsym_pc_m2_c;
  logic [HSYM_W-1:0]      s0_hsym_pc_off_c [NLANE];
  logic [FTB_FAR_N-1:0]   s0_far_lt0_c, s0_far_eq0_c, s0_far_ltp_c, s0_far_eqp_c, s0_far_ltm_c, s0_far_eqm_c;
  logic                   s0_bhi_lt_p1_c, s0_bhi_lt_m1_c, s0_m2_wrap_c;
  logic [NLANE-1:0]       s0_off_wrap_c;

  always_comb begin
    logic        s0_end_page, s0_hi52_nz, va37_zero, b37_5_all1, va19_4_all1;
    logic [3:0]  s0_max_off;
    logic        z_va_0, z_va_1, z_va_2, z_va_3;
    logic        a_hi_0, a_hi_1, a_hi_2, a_hi_3;
    logic [17:0] bhi18_0, bhi18_p1, bhi18_m1;
    logic [15:0] va19_4_p1;
    aftb_w_s0        = ah_blk_w(s0_base);
    aftb_w01         = aftb_w_s0[12:0] ^ aftb_w_s0[25:13];
    s0_itt_hit_c     = ah_src_v && s0_ah_dir_itt.itt_hit;
    // Exact identity: when &s0_base[11:5], nslots = 16 - s0_base[4:1] => off < nslots <=> off <= ~s0_base[4:1]
    s0_end_page      = (&s0_base[8:5]) & (&s0_base[11:9]);
    s0_hi52_nz       = !fast_all1_52(s0_base[XLEN_BITS-1:12]);
    s0_bnd_nz_c      = !s0_end_page || s0_hi52_nz;
    s0_max_off       = ~s0_base[4:1];
    for (int i = 0; i < NLANE; i++) begin
      s0_off_ok_c[i] = !s0_end_page || (s0_hi52_nz && (4'(i) <= s0_max_off));
    end
    s0_car_ok_c      = s0_bnd_nz_c && fast_any1_63(s0_base[XLEN_BITS-1:1]);
    s0_base_va_c     = sv39_pack(s0_base);
    s0_base_lo_c     = s0_base_va_c[11:0];
    s0_base_hi_c     = s0_base_va_c[FTB_VA_BITS-1:12];
    s0_base_hi_p1_c  = fast_inc26(s0_base_hi_c);
    s0_base_hi_m1_c  = fast_dec26(s0_base_hi_c);
    // Balanced 3-level trees for bit-38 wrap detection (0 ripple-AND chain!)
    z_va_0           = ~(|s0_base_va_c[8:0]);
    z_va_1           = ~(|s0_base_va_c[17:9]);
    z_va_2           = ~(|s0_base_va_c[26:18]);
    z_va_3           = ~(|s0_base_va_c[36:27]);
    va37_zero        = z_va_0 & z_va_1 & z_va_2 & z_va_3;
    s0_pc_m2_msb_c   = va37_zero ? ~s0_base_va_c[FTB_VA_BITS-1] : s0_base_va_c[FTB_VA_BITS-1];
    a_hi_0           = &s0_base[12:5];
    a_hi_1           = &s0_base[20:13];
    a_hi_2           = &s0_base[28:21];
    a_hi_3           = &s0_base[37:29];
    b37_5_all1       = a_hi_0 & a_hi_1 & a_hi_2 & a_hi_3;
    s0_pc_m2_lo20_c  = s0_base_va_c[19:0] - 20'd1;
    s0_hsym_pc_m2_c  = s0_pc_m2_lo20_c[7:0] ^ s0_pc_m2_lo20_c[15:8];
    bhi18_0          = s0_base_va_c[FTB_VA_BITS-1:20];
    bhi18_p1         = bhi18_0 + 18'd1;
    bhi18_m1         = bhi18_0 - 18'd1;
    s0_bhi_lt_p1_c   = (bhi18_0 != 18'h3ffff);
    s0_bhi_lt_m1_c   = (bhi18_0 == 18'd0);
    s0_m2_wrap_c     = ~(|s0_base_va_c[19:10]) & ~(|s0_base_va_c[9:0]);
    va19_4_all1      = (&s0_base_va_c[19:12]) & (&s0_base_va_c[11:4]);
    va19_4_p1        = fast_inc16(s0_base_va_c[19:4]);
    for (int f = 0; f < FTB_FAR_N; f++) begin
      s0_far_lt0_c[f] = (far_hi.hi18[f] <  bhi18_0);
      s0_far_eq0_c[f] = (far_hi.hi18[f] == bhi18_0);
      s0_far_ltp_c[f] = (far_hi.hi18[f] <  bhi18_p1);
      s0_far_eqp_c[f] = (far_hi.hi18[f] == bhi18_p1);
      s0_far_ltm_c[f] = (far_hi.hi18[f] <  bhi18_m1);
      s0_far_eqm_c[f] = (far_hi.hi18[f] == bhi18_m1);
    end
    for (int i = 0; i < NLANE; i++) begin
      logic [4:0] off4_sum;
      s0_pc_off_msb_c[i]  = (b37_5_all1 && (({1'b0, s0_base[4:1]} + 5'(i)) >= 5'd16))
                            ? ~s0_base[38] : s0_base[38];
      off4_sum            = {1'b0, s0_base_va_c[3:0]} + 5'(i);
      s0_pc_off_lo20_c[i] = {off4_sum[4] ? va19_4_p1 : s0_base_va_c[19:4], off4_sum[3:0]};
      s0_hsym_pc_off_c[i] = s0_pc_off_lo20_c[i][7:0] ^ s0_pc_off_lo20_c[i][15:8];
      s0_off_wrap_c[i]    = va19_4_all1 && off4_sum[4];
    end
  end

  for (genvar w = 0; w < AFTB_WAYS; w++) begin : g_aftb_way
    logic [AFTB_TAG_W-1:0] t2_w, d_w;
    aftb_pre_pay_t         pp_w;
    always_comb begin
      logic [3:0]           o0, o1, o2, o3;
      logic [FTB_SLOTS-1:0] w_in_rng, w_cond;
      logic [FTB_SLOTS-1:0] w_bef [FTB_SLOTS];
      logic                 pbit_w, pay_car_w;

      // Balanced 3-gate 13b tag match (XOR + 4xNOR4 + NAND4!)
      t2_w = {ah_aftb_a1_q[w].tag[12:6], ah_aftb_a1_q[w].tag[5:0] ^ aftb_w_s0[31:26]};
      d_w  = aftb_w01 ^ t2_w;
      aftb_m[w]   = ~(|d_w[3:0]) & ~(|d_w[7:4]) & ~(|d_w[11:8]) &
                    ~(|{~ah_aftb_a1_q[w].valid, d_w[12]});
      aftb_inv[w] = !ah_aftb_a1_q[w].valid;

      pbit_w       = ah_a1_raw_q.path_bit;
      pay_car_w    = ah_aftb_a1_q[w].pay.carried;
      pp_w         = '0;
      pp_w.carried = pay_car_w;
      for (int k = 0; k < 3; k++) begin
        btbx_cond_slot_t ck;
        logic            is_car_k, hi25_k, pc38_k, pb_k, ch_k, en_ah_k;
        logic [13:0]     a_op, b_op, c_op, csa_s, csa_c, sum14_k;
        ck            = ah_aftb_a1_q[w].pay.cs[k];
        is_car_k      = (ck.offset == 4'd0) && pay_car_w;
        a_op          = {2'b00, s0_base_lo_c};
        b_op          = {{2{ck.off12[11]}}, ck.off12};
        c_op          = is_car_k ? 14'h3fff : {10'd0, ck.offset};
        csa_s         = a_op ^ b_op ^ c_op;
        csa_c         = {((a_op[12:0] & b_op[12:0]) | (b_op[12:0] & c_op[12:0]) | (a_op[12:0] & c_op[12:0])), 1'b0};
        sum14_k       = csa_s + csa_c;
        hi25_k        = sum14_k[13] ? s0_base_hi_m1_c[25]
                                    : (sum14_k[12] ? s0_base_hi_p1_c[25] : s0_base_hi_c[25]);
        pc38_k        = is_car_k ? s0_pc_m2_msb_c : s0_pc_off_msb_c[ck.offset];
        w_in_rng[k]   = ck.valid && (is_car_k ? s0_car_ok_c : s0_off_ok_c[ck.offset]);
        pp_w.sum14[k] = sum14_k;
        pp_w.bwd[k]   = (hi25_k == pc38_k) ? ck.off12[11] : !hi25_k;
        pp_w.off[k]   = ck.offset;
        pb_k          = 1'(k & 1) ^ pbit_w;
        ch_k          = ck.ctr[1];
        en_ah_k       = w_in_rng[k] && ah_src_v;
        pp_w.sp[k]    = {en_ah_k &&  pb_k &&  ch_k, en_ah_k &&  pb_k && !ch_k,
                         en_ah_k && !pb_k &&  ch_k, en_ah_k && !pb_k && !ch_k};
        pp_w.sfb[k]   = w_in_rng[k] && !ah_src_v && ch_k;
      end
      begin
        btbx_tail_slot_t tk;
        logic            is_car_3, is_dir_3, use_far_3, hi_lt_3, hi_eq_3, pb_3, ch_3, en_ah_3;
        logic [19:0]     bpc_lo20_3;
        tk              = ah_aftb_a1_q[w].pay.ts;
        is_car_3        = (tk.offset == 4'd0) && pay_car_w;
        w_in_rng[3]     = tk.valid && (is_car_3 ? s0_car_ok_c : s0_off_ok_c[tk.offset]);
        is_dir_3        = (tk.br_type == BR_DIRECT);
        use_far_3       = tk.is_far && far_hi.valid[tk.far_idx];
        bpc_lo20_3      = is_car_3 ? s0_pc_m2_lo20_c : s0_pc_off_lo20_c[tk.offset];
        if (is_car_3 && s0_m2_wrap_c) begin
          hi_lt_3 = use_far_3 ? s0_far_ltm_c[tk.far_idx] : s0_bhi_lt_m1_c;
          hi_eq_3 = use_far_3 ? s0_far_eqm_c[tk.far_idx] : 1'b0;
        end else if (!is_car_3 && s0_off_wrap_c[tk.offset]) begin
          hi_lt_3 = use_far_3 ? s0_far_ltp_c[tk.far_idx] : s0_bhi_lt_p1_c;
          hi_eq_3 = use_far_3 ? s0_far_eqp_c[tk.far_idx] : 1'b0;
        end else begin
          hi_lt_3 = use_far_3 ? s0_far_lt0_c[tk.far_idx] : 1'b0;
          hi_eq_3 = use_far_3 ? s0_far_eq0_c[tk.far_idx] : 1'b1;
        end
        pp_w.bwd[3]     = hi_lt_3 || (hi_eq_3 && (tk.tgt20 < bpc_lo20_3));
        pp_w.off[3]     = tk.offset;
        pp_w.ts_rvc     = tk.is_rvc;
        pp_w.ts_ty      = tk.br_type;
        pp_w.ts_far     = tk.is_far;
        pp_w.ts_far_idx = tk.far_idx;
        pp_w.ts_tgt20   = tk.tgt20;
        pb_3            = !pbit_w;
        ch_3            = tk.ctr[1];
        en_ah_3         = w_in_rng[3] && is_dir_3 && ah_src_v;
        pp_w.sp[3]      = {en_ah_3 &&  pb_3 &&  ch_3, en_ah_3 &&  pb_3 && !ch_3,
                           en_ah_3 && !pb_3 &&  ch_3, en_ah_3 && !pb_3 && !ch_3};
        pp_w.sfb[3]     = (w_in_rng[3] && !is_dir_3) || (w_in_rng[3] && is_dir_3 && !ah_src_v && ch_3);
        w_cond          = {w_in_rng[3] && is_dir_3, w_in_rng[2:0]};
      end
      pp_w.a_cond = w_cond;
      o0 = pp_w.off[0]; o1 = pp_w.off[1]; o2 = pp_w.off[2]; o3 = pp_w.off[3];
      pp_w.off_lt = {(o2 <  o3), (o1 <  o3), (o1 <  o2), (o0 <  o3), (o0 <  o2), (o0 <  o1)};
      pp_w.off_le = {(o2 <= o3), (o1 <= o3), (o1 <= o2), (o0 <= o3), (o0 <= o2), (o0 <= o1)};
      w_bef[0] = {~pp_w.off_le[2], ~pp_w.off_le[1], ~pp_w.off_le[0], 1'b0};
      w_bef[1] = {~pp_w.off_le[4], ~pp_w.off_le[3], 1'b0, pp_w.off_le[0]};
      w_bef[2] = {~pp_w.off_le[5], 1'b0, pp_w.off_le[3], pp_w.off_le[1]};
      w_bef[3] = {1'b0, pp_w.off_le[5], pp_w.off_le[4], pp_w.off_le[2]};
      for (int k = 0; k < FTB_SLOTS; k++) begin
        logic [FTB_SLOTS-1:0] pre_w;
        logic                 b0, b1, b2;
        pre_w = w_cond & w_bef[k];
        b0    = (k == 0) ? pre_w[1] : pre_w[0];
        b1    = (k <= 1) ? pre_w[2] : pre_w[1];
        b2    = (k <= 2) ? pre_w[3] : pre_w[2];
        pp_w.rk_hit[0][k] = w_cond[k] & ~b0 & ~b1 & ~b2;
        pp_w.rk_hit[1][k] = w_cond[k] & ((b0 & ~b1 & ~b2) | (~b0 & b1 & ~b2) | (~b0 & ~b1 & b2));
        pp_w.rk_hit[2][k] = w_cond[k] & ((b0 & b1 & ~b2)  | (b0 & ~b1 & b2)  | (~b0 & b1 & b2));
        pp_w.rk_hit[3][k] = w_cond[k] &  b0 &  b1 &  b2;
      end
      aftb_pre_arr[w] = pp_w;
    end
  end

  // Flat 2-level 8-bit first-set for aftb_oh (cuts 3-stage prefix tree!)
  always_comb begin
    logic lo_any;
    lo_any       = |aftb_m[3:0];
    aftb_oh[0]   = aftb_m[0];
    aftb_oh[1]   = aftb_m[1] & ~aftb_m[0];
    aftb_oh[2]   = aftb_m[2] & ~aftb_m[0] & ~aftb_m[1];
    aftb_oh[3]   = aftb_m[3] & ~aftb_m[0] & ~aftb_m[1] & ~aftb_m[2];
    aftb_oh[4]   = aftb_m[4] & ~lo_any;
    aftb_oh[5]   = aftb_m[5] & ~lo_any & ~aftb_m[4];
    aftb_oh[6]   = aftb_m[6] & ~lo_any & ~aftb_m[4] & ~aftb_m[5];
    aftb_oh[7]   = aftb_m[7] & ~lo_any & ~aftb_m[4] & ~aftb_m[5] & ~aftb_m[6];
    aftb_hit_raw = lo_any | (|aftb_m[7:4]);
  end
  ttg_first_set #(.N(AFTB_WAYS)) u_aftb_inv_fs (
    .req(aftb_inv), .any(aftb_inv_v_raw), .onehot(aftb_inv_oh)
  );
  ttg_onehot_mux #(.N(AFTB_WAYS), .W($bits(aftb_pre_pay_t))) u_aftb_pay_mux (
    .sel(aftb_oh), .data(aftb_pre_arr), .out(aftb_pre_bits)
  );
  assign aftb_pre        = aftb_pre_pay_t'(aftb_pre_bits);
  assign aftb_hit        = ah_src_v && ah_a1_raw_q.aftb_valid && aftb_hit_raw;
  assign s0_aftb_hit     = aftb_hit;
  // AFTB_PRIO=1: full 4-slot AFTB wins over Compact 2-Slot uFTB whenever AFTB hits
  assign s0_aftb_used    = aftb_hit;
  assign s0_aftb_inv_v   = ah_src_v && ah_a1_raw_q.aftb_valid && aftb_inv_v_raw;
  always_comb begin
    aftb_way_raw     = '0;
    aftb_inv_way_raw = '0;
    for (int w = 0; w < AFTB_WAYS; w++) begin
      if (aftb_oh[w])     aftb_way_raw     = AFTB_WAY_W'(w);
      if (aftb_inv_oh[w]) aftb_inv_way_raw = AFTB_WAY_W'(w);
    end
    s0_aftb_way     = aftb_hit ? aftb_way_raw : '0;
    s0_aftb_inv_way = s0_aftb_inv_v ? aftb_inv_way_raw : '0;
  end

  // ---- S0 Stage 2: Split-Path Parallel S0 Eval + Fused Flat One-Hot Final g0 Mux ----
  logic [FTB_SLOTS-1:0] a0_slot_tk, a0_win;

  always_comb begin
    logic                   s0_bnd_nz, s0_car_ok;
    logic [11:0]            s0_base_lo;
    logic [25:0]            s0_base_hi, s0_base_hi_p1, s0_base_hi_m1;
    logic [XLEN_BITS-1:0]   s0_itt_tgt;
    logic                   s0_itt_hit;
    logic [57:0]            s0_ras_hi_p1;
    logic [XLEN_BITS-1:0]   s0_ras_m2_rvc, s0_ras_m2_32;
    logic [XLEN_BITS-1:0]   s0_ras_rvc      [NLANE];
    logic [XLEN_BITS-1:0]   s0_ras_32       [NLANE];
    logic                   pbit;
    logic                   aat_hit;
    logic                   u_imli_bwd_nt, u_imli_bwd_tk, a_imli_bwd_nt, a_imli_bwd_tk;
    logic                   aat_imli_bwd_nt, aat_imli_bwd_tk;
    sc_blk_hist_t           hist_u, hist_a, hist_aat;

    // Path U outputs for flat final g0 mux
    logic                   u_is_car0, u_is_car1, u_s1_is_tail;
    logic [1:0]             u_tk, u_win;
    logic [XLEN_BITS-1:0]   u_next0, u_next1, u_s1_rval;
    logic [HSYM_W-1:0]      u_hb0, u_hb1;
    logic [2:0]             u_ty1;
    logic [1:0]             u_s1_rop;

    // Path A outputs for fused final g0 mux
    logic [3:0]             a_off      [FTB_SLOTS];
    logic [2:0]             a_ty       [FTB_SLOTS];
    logic [XLEN_BITS-1:0]   a_next     [FTB_SLOTS];
    logic [HSYM_W-1:0]      a_hb       [FTB_SLOTS];
    logic [FTB_SLOTS-1:0]   a_car;
    logic [1:0]             a_s3_rop;
    logic [XLEN_BITS-1:0]   a_s3_rval;
    logic                   a_s3_rvc;

    // Path AAT outputs for flat final g0 mux
    logic [XLEN_BITS-1:0]   aat_tk_next, aat_tk_rval;
    logic [1:0]             aat_tk_rop;

    s0_bnd_nz       = s0_bnd_nz_c;
    s0_car_ok       = s0_car_ok_c;
    s0_base_lo      = s0_base_lo_c;
    s0_base_hi      = s0_base_hi_c;
    s0_base_hi_p1   = s0_base_hi_p1_c;
    s0_base_hi_m1   = s0_base_hi_m1_c;
    pbit            = ah_a1_raw_q.path_bit;

    s0_itt_hit      = s0_itt_hit_c;
    s0_itt_tgt      = sv39_unpack(s0_ah_dir_itt.itt_tgt);
    s0_ras_m2_rvc   = s0_base;
    s0_ras_m2_32    = s0_base + XLEN_BITS'(2);
    s0_ras_hi_p1    = fast_inc58(s0_base[XLEN_BITS-1:6]);
    for (int i = 0; i < NLANE; i++) begin
      logic [6:0] ras_rvc_lo, ras_32_lo;
      ras_rvc_lo    = {1'b0, s0_base[5:0]} + 7'(i * SLOT_BYTES + 2);
      ras_32_lo     = {1'b0, s0_base[5:0]} + 7'(i * SLOT_BYTES + 4);
      s0_ras_rvc[i] = {ras_rvc_lo[6] ? s0_ras_hi_p1 : s0_base[XLEN_BITS-1:6], ras_rvc_lo[5:0]};
      s0_ras_32[i]  = {ras_32_lo[6]  ? s0_ras_hi_p1 : s0_base[XLEN_BITS-1:6], ras_32_lo[5:0]};
    end

    // ---- Path U: Compact 2-Slot uFTB (indexes unswapped s0_phys_p0/p1 directly via orig_slot ^ pbit!) ----
    begin
      logic [1:0]           u_in_rng, u_cond, u_bwd, u_dir;
      logic [1:0]           u_ord_tk, u_ord_cond, u_ord_bwd;
      logic [1:0]           u_idx0, u_idx1;
      logic                 ue0, ue1;
      logic [11:0]          u_sum12_0, u_sum12_1c;
      logic [25:0]          u_hi_sel0, u_hi_sel1c;
      logic [XLEN_BITS-1:0] u_next1_c, u_next1_t;
      logic                 u_bwd1_c, u_bwd1_t;
      logic                 u_use_far1, u_use_ras1, u_use_itt1, u_hi_lt1, u_hi_eq1;
      logic [17:0]          u_hi18_1;
      logic [19:0]          u_bpc_lo20_1;

      u_idx0 = {ftb0_pay.s0.orig_slot[1], ftb0_pay.s0.orig_slot[0] ^ pbit};
      u_idx1 = {ftb0_pay.s1.orig_slot[1], ftb0_pay.s1.orig_slot[0] ^ pbit};

      // Slot 0 (always cond)
      u_is_car0   = (ftb0_pay.s0.offset == 4'd0) && ftb0_pay.carried;
      u_in_rng[0] = ftb0_hit && ftb0_pay.s0.valid && ftb0_pre.off_in_rng[0] &&
                    (u_is_car0 ? s0_car_ok : s0_bnd_nz);
      u_hi_sel0   = ftb0_pre.carry0[1] ? s0_base_hi_m1
                  : (ftb0_pre.carry0[0] ? s0_base_hi_p1 : s0_base_hi);
      u_sum12_0   = s0_base_lo + ftb0_pay.s0.off12 + (u_is_car0 ? 12'hfff : {8'd0, ftb0_pay.s0.offset});
      u_next0     = sv39_unpack({u_hi_sel0, u_sum12_0});
      u_hb0       = u_is_car0 ? s0_hsym_pc_m2_c : s0_hsym_pc_off_c[ftb0_pay.s0.offset];
      u_bwd[0]    = (u_hi_sel0[25] == (u_is_car0 ? s0_pc_m2_msb_c : s0_pc_off_msb_c[ftb0_pay.s0.offset]))
                    ? ftb0_pay.s0.off12[11] : !u_hi_sel0[25];
      u_cond[0]   = u_in_rng[0];
      u_dir[0]    = ah_src_v ? (ftb0_pay.s0.bias ? s0_phys_p1[u_idx0] : s0_phys_p0[u_idx0])
                             : ftb0_pay.s0.bias;
      u_tk[0]     = u_in_rng[0] && u_dir[0];

      // Slot 1 (tail when orig_slot == 3, else 2nd cond slot with off12 in tgt20[11:0])
      u_s1_is_tail = (ftb0_pay.s1.orig_slot == 2'd3);
      u_is_car1    = (ftb0_pay.s1.offset == 4'd0) && ftb0_pay.carried;
      u_in_rng[1]  = ftb0_hit && ftb0_pay.s1.valid && ftb0_pre.off_in_rng[1] &&
                     (u_is_car1 ? s0_car_ok : s0_bnd_nz);

      // Cond view of Slot 1
      u_hi_sel1c  = ftb0_pre.carry1[1] ? s0_base_hi_m1
                  : (ftb0_pre.carry1[0] ? s0_base_hi_p1 : s0_base_hi);
      u_sum12_1c  = s0_base_lo + ftb0_pay.s1.tgt20[11:0] + (u_is_car1 ? 12'hfff : {8'd0, ftb0_pay.s1.offset});
      u_next1_c   = sv39_unpack({u_hi_sel1c, u_sum12_1c});
      u_bwd1_c    = (u_hi_sel1c[25] == (u_is_car1 ? s0_pc_m2_msb_c : s0_pc_off_msb_c[ftb0_pay.s1.offset]))
                    ? ftb0_pay.s1.tgt20[11] : !u_hi_sel1c[25];

      // Tail view of Slot 1
      u_use_far1   = ftb0_pay.s1.is_far && far_hi.valid[ftb0_pay.s1.far_idx];
      u_hi18_1     = u_use_far1 ? far_hi.hi18[ftb0_pay.s1.far_idx] : s0_base_va_c[FTB_VA_BITS-1:20];
      u_use_ras1   = (ftb0_pay.s1.br_type == BR_RET) && s0_ras_nonempty;
      u_use_itt1   = !u_use_ras1 && ftb_br_ind(ftb0_pay.s1.br_type) && s0_itt_hit;
      u_next1_t    = u_use_ras1 ? s0_ras_top : (u_use_itt1 ? s0_itt_tgt : sv39_unpack({u_hi18_1, ftb0_pay.s1.tgt20}));
      u_bpc_lo20_1 = u_is_car1 ? s0_pc_m2_lo20_c : s0_pc_off_lo20_c[ftb0_pay.s1.offset];
      if (u_is_car1 && s0_m2_wrap_c) begin
        u_hi_lt1 = u_use_far1 ? s0_far_ltm_c[ftb0_pay.s1.far_idx] : s0_bhi_lt_m1_c;
        u_hi_eq1 = u_use_far1 ? s0_far_eqm_c[ftb0_pay.s1.far_idx] : 1'b0;
      end else if (!u_is_car1 && s0_off_wrap_c[ftb0_pay.s1.offset]) begin
        u_hi_lt1 = u_use_far1 ? s0_far_ltp_c[ftb0_pay.s1.far_idx] : s0_bhi_lt_p1_c;
        u_hi_eq1 = u_use_far1 ? s0_far_eqp_c[ftb0_pay.s1.far_idx] : 1'b0;
      end else begin
        u_hi_lt1 = u_use_far1 ? s0_far_lt0_c[ftb0_pay.s1.far_idx] : 1'b0;
        u_hi_eq1 = u_use_far1 ? s0_far_eq0_c[ftb0_pay.s1.far_idx] : 1'b1;
      end
      u_bwd1_t    = u_hi_lt1 || (u_hi_eq1 && (ftb0_pay.s1.tgt20 < u_bpc_lo20_1));

      u_next1     = u_s1_is_tail ? u_next1_t : u_next1_c;
      u_hb1       = u_is_car1 ? s0_hsym_pc_m2_c : s0_hsym_pc_off_c[ftb0_pay.s1.offset];
      u_bwd[1]    = u_s1_is_tail ? u_bwd1_t  : u_bwd1_c;
      u_ty1       = u_s1_is_tail ? ftb0_pay.s1.br_type : BR_DIRECT;
      u_cond[1]   = u_in_rng[1] && (!u_s1_is_tail || (ftb0_pay.s1.br_type == BR_DIRECT));
      u_dir[1]    = ah_src_v ? (ftb0_pay.s1.bias ? s0_phys_p1[u_idx1] : s0_phys_p0[u_idx1])
                             : ftb0_pay.s1.bias;
      u_tk[1]     = u_in_rng[1] && ((!u_s1_is_tail || (ftb0_pay.s1.br_type == BR_DIRECT)) ? u_dir[1] : 1'b1);
      u_s1_rop    = ftb_br_call(ftb0_pay.s1.br_type) ? 2'd1 : ((ftb0_pay.s1.br_type == BR_RET) ? 2'd2 : 2'd0);
      u_s1_rval   = u_is_car1 ? (ftb0_pay.s1.is_rvc ? s0_ras_m2_rvc : s0_ras_m2_32)
                              : (ftb0_pay.s1.is_rvc ? s0_ras_rvc[ftb0_pay.s1.offset] : s0_ras_32[ftb0_pay.s1.offset]);

      // 2-slot order via 1-bit ftb0_pre.s1_before_s0
      u_ord_tk    = ftb0_pre.s1_before_s0 ? {u_tk[0],   u_tk[1]}   : {u_tk[1],   u_tk[0]};
      u_ord_cond  = ftb0_pre.s1_before_s0 ? {u_cond[0], u_cond[1]} : {u_cond[1], u_cond[0]};
      u_ord_bwd   = ftb0_pre.s1_before_s0 ? {u_bwd[0],  u_bwd[1]}  : {u_bwd[1],  u_bwd[0]};

      u_win[0]    = ftb0_pre.s1_before_s0 ? (!u_tk[1] && u_tk[0]) : u_tk[0];
      u_win[1]    = ftb0_pre.s1_before_s0 ? u_tk[1]               : (!u_tk[0] && u_tk[1]);

      ue0         = u_ord_cond[0];
      ue1         = u_ord_cond[1] && !(u_ord_tk[0] && ftb0_pre.off_neq);
      hist_u      = '0;
      hist_u.dirs = {2'b00, (ue0 && ue1) ? u_ord_tk[1]  : 1'b0, ue0 ? u_ord_tk[0]  : (ue1 ? u_ord_tk[1]  : 1'b0)};
      hist_u.bwd  = {2'b00, (ue0 && ue1) ? u_ord_bwd[1] : 1'b0, ue0 ? u_ord_bwd[0] : (ue1 ? u_ord_bwd[1] : 1'b0)};
      hist_u.n    = {1'b0, (ue0 && ue1), (ue0 ^ ue1)};
      begin
        logic u_after0, u_after1;
        u_after0      =  ftb0_pre.s1_before_s0 && ftb0_pre.off_neq && u_tk[1];
        u_after1      = !ftb0_pre.s1_before_s0 && ftb0_pre.off_neq && u_tk[0];
        u_imli_bwd_nt = (u_cond[0] && !u_tk[0] && !u_after0 && u_bwd[0]) ||
                        (u_cond[1] && !u_tk[1] && !u_after1 && u_bwd[1]);
        u_imli_bwd_tk = (u_cond[0] &&  u_tk[0] && !u_after0 && u_bwd[0]) ||
                        (u_cond[1] &&  u_tk[1] && !u_after1 && u_bwd[1]);
      end
    end

    // ---- Path A: 2-gate strobe slot_tk + precomputed sum14/bwd[0..3]/off_lt/off_le/rk_hit ----
    begin
      logic [FTB_SLOTS-1:0] a_cond, a_bwd, a_after_win, a_elig;
      logic [FTB_SLOTS-1:0] a_off_bef [FTB_SLOTS];
      logic [FTB_SLOTS-1:0] a_off_gt  [FTB_SLOTS];
      logic [5:0]           lt_v, le_v;

      a_cond = aftb_pre.a_cond;
      a_bwd  = aftb_pre.bwd;
      for (int k = 0; k < 3; k++) begin
        logic        is_car_k;
        logic [25:0] hi_sel_k;

        is_car_k  = (aftb_pre.off[k] == 4'd0) && aftb_pre.carried;
        hi_sel_k  = aftb_pre.sum14[k][13] ? s0_base_hi_m1
                  : (aftb_pre.sum14[k][12] ? s0_base_hi_p1 : s0_base_hi);
        a_next[k] = sv39_unpack({hi_sel_k, aftb_pre.sum14[k][11:0]});
        a_off[k]  = aftb_pre.off[k];
        a_ty[k]   = BR_DIRECT;
        a_hb[k]   = is_car_k ? s0_hsym_pc_m2_c : s0_hsym_pc_off_c[aftb_pre.off[k]];
        a_car[k]  = is_car_k;
        if (k < EX_TAGE_SLOTS) begin
          a0_slot_tk[k] = (aftb_pre.sp[k][0] & s0_phys_p0[0]) | (aftb_pre.sp[k][1] & s0_phys_p1[0]) |
                          (aftb_pre.sp[k][2] & s0_phys_p0[1]) | (aftb_pre.sp[k][3] & s0_phys_p1[1]) |
                          aftb_pre.sfb[k];
        end else begin
          a0_slot_tk[k] = (aftb_pre.sp[k][0] & s0_phys_p0[2]) | (aftb_pre.sp[k][1] & s0_phys_p1[2]) |
                          (aftb_pre.sp[k][2] & s0_phys_p0[3]) | (aftb_pre.sp[k][3] & s0_phys_p1[3]) |
                          aftb_pre.sfb[k];
        end
      end

      begin
        logic                   is_car_3, use_far_3, use_ras_3, use_itt_3;
        logic [17:0]            hi18_3;
        logic [FTB_VA_BITS-1:0] raw_tgt_va_3;

        is_car_3      = (aftb_pre.off[3] == 4'd0) && aftb_pre.carried;
        use_far_3     = aftb_pre.ts_far && far_hi.valid[aftb_pre.ts_far_idx];
        hi18_3        = use_far_3 ? far_hi.hi18[aftb_pre.ts_far_idx] : s0_base_va_c[FTB_VA_BITS-1:20];
        raw_tgt_va_3  = {hi18_3, aftb_pre.ts_tgt20};
        use_ras_3     = (aftb_pre.ts_ty == BR_RET) && s0_ras_nonempty;
        use_itt_3     = !use_ras_3 && ftb_br_ind(aftb_pre.ts_ty) && s0_itt_hit;
        a_off[3]      = aftb_pre.off[3];
        a_ty[3]       = aftb_pre.ts_ty;
        a_next[3]     = use_ras_3 ? s0_ras_top : (use_itt_3 ? s0_itt_tgt : sv39_unpack(raw_tgt_va_3));
        a_hb[3]       = is_car_3 ? s0_hsym_pc_m2_c : s0_hsym_pc_off_c[aftb_pre.off[3]];
        a_car[3]      = is_car_3;
        a_s3_rop      = ftb_br_call(aftb_pre.ts_ty) ? 2'd1 : ((aftb_pre.ts_ty == BR_RET) ? 2'd2 : 2'd0);
        a_s3_rval     = is_car_3 ? (aftb_pre.ts_rvc ? s0_ras_m2_rvc : s0_ras_m2_32)
                                 : (aftb_pre.ts_rvc ? s0_ras_rvc[aftb_pre.off[3]] : s0_ras_32[aftb_pre.off[3]]);
        a_s3_rvc      = aftb_pre.ts_rvc;
        a0_slot_tk[3] = (aftb_pre.sp[3][0] & s0_phys_p0[2]) | (aftb_pre.sp[3][1] & s0_phys_p1[2]) |
                        (aftb_pre.sp[3][2] & s0_phys_p0[3]) | (aftb_pre.sp[3][3] & s0_phys_p1[3]) |
                        aftb_pre.sfb[3];
      end

      lt_v = aftb_pre.off_lt;
      le_v = aftb_pre.off_le;
      a_off_bef[0] = {~le_v[2], ~le_v[1], ~le_v[0], 1'b0};
      a_off_bef[1] = {~le_v[4], ~le_v[3], 1'b0, le_v[0]};
      a_off_bef[2] = {~le_v[5], 1'b0, le_v[3], le_v[1]};
      a_off_bef[3] = {1'b0, le_v[5], le_v[4], le_v[2]};

      a_off_gt[0]  = {~le_v[2], ~le_v[1], ~le_v[0], 1'b0};
      a_off_gt[1]  = {~le_v[4], ~le_v[3], 1'b0, lt_v[0]};
      a_off_gt[2]  = {~le_v[5], 1'b0, lt_v[3], lt_v[1]};
      a_off_gt[3]  = {1'b0, lt_v[5], lt_v[4], lt_v[2]};

      for (int k = 0; k < FTB_SLOTS; k++) begin
        a0_win[k]      = a0_slot_tk[k] && !(|(a0_slot_tk & a_off_bef[k]));
        a_after_win[k] = |(a0_slot_tk & a_off_gt[k]);
        a_elig[k]      = a_cond[k] && !a_after_win[k];
      end

      a_imli_bwd_nt = |(a_elig & ~a0_slot_tk & a_bwd);
      a_imli_bwd_tk = |(a_elig &  a0_slot_tk & a_bwd);

      hist_a = '0;
      for (int r = 0; r < FTB_SLOTS; r++) begin
        hist_a.dirs[r] = |(aftb_pre.rk_hit[r] & ~a_after_win & a0_slot_tk);
        hist_a.bwd[r]  = |(aftb_pre.rk_hit[r] & ~a_after_win & a_bwd);
      end
      hist_a.n = eval_popcnt4(a_elig);
    end

    // ---- Path AAT: Pure-FF 80-bit Seznec AaT/AaN prediction for cold B0 (!ah_src_v) ----
    // P0-7: s0_aat_valid / s0_aat_tag arrive directly from pure FFs (aat_s3_q / rf_b0_pred_q);
    // s0_aat_imli_bwd_nt/tk bypass alt_bh popcount/decode on the u_aat_s3 -> u_sc_hist path!
    begin
      logic aat_is_car, aat_use_ras;
      aat_hit         = !ah_src_v && s0_aat_valid && (s0_aat_tag == aat_base_tag(s0_base));
      aat_is_car      = (s0_aat_src.slot == 4'd0) && s0_aat_src.carried;
      aat_use_ras     = (s0_aat_src.ty == BR_RET) && s0_ras_nonempty;
      hist_aat        = s0_aat_src.blk_hist;
      aat_imli_bwd_nt = s0_aat_imli_bwd_nt;
      aat_imli_bwd_tk = s0_aat_imli_bwd_tk;
      aat_tk_next     = aat_use_ras ? s0_ras_top : sv39_unpack(s0_aat_src.next);
      aat_tk_rop      = aat_use_ras ? 2'd2
                        : (ftb_br_call(s0_aat_src.ty) ? 2'd1 : ((s0_aat_src.ty == BR_RET) ? 2'd2 : 2'd0));
      aat_tk_rval     = (!aat_use_ras && ftb_br_call(s0_aat_src.ty))
                        ? (aat_is_car ? (s0_aat_src.rvc ? s0_ras_m2_rvc : s0_ras_m2_32)
                                      : (s0_aat_src.rvc ? s0_ras_rvc[s0_aat_src.slot] : s0_ras_32[s0_aat_src.slot]))
                        : '0;
    end

    // ---- Fused Flat One-Hot Final Mux for g0 (sel_a fused into 4b w_a -> cuts final 64b sel_a mux!) ----
    begin
      logic                 sel_a, sel_aat, sel_u;
      logic                 a_ft, u_ft, ua_ft, w_aat_tk, w_any_ft;
      logic [1:0]           w_u;
      logic [FTB_SLOTS-1:0] w_a;
      logic [XLEN_BITS-1:0] g0_a_tk_next, g0_other_next;
      logic [UB_SLOT_W-1:0] g0_a_slot, g0_ua_slot;
      logic [2:0]           g0_a_ty, g0_ua_ty;
      logic [HSYM_W-1:0]    g0_a_hb, g0_ua_hb;
      logic                 g0_a_car, g0_ua_car, g0_a_rvc, g0_ua_rvc;
      logic [1:0]           g0_a_rop, g0_ua_rop;
      logic [XLEN_BITS-1:0] g0_ua_rval;

      sel_a    = aftb_hit;
      sel_aat  = aat_hit;
      sel_u    = !aftb_hit && !aat_hit;
      a_ft     = !(|a0_slot_tk);
      u_ft     = !(|u_tk);
      w_u      = {2{sel_u}} & u_win;
      w_a      = {FTB_SLOTS{sel_a}} & a0_win;
      w_aat_tk = sel_aat && s0_aat_src.taken;
      ua_ft    = (sel_u && u_ft) || (sel_aat && !s0_aat_src.taken);
      w_any_ft = (sel_a && a_ft) || (!sel_a && ua_ft);

      g0_a_tk_next  = ({XLEN_BITS{w_a[0]}} & a_next[0]) |
                      ({XLEN_BITS{w_a[1]}} & a_next[1]) |
                      ({XLEN_BITS{w_a[2]}} & a_next[2]) |
                      ({XLEN_BITS{w_a[3]}} & a_next[3]);
      g0_other_next = ({XLEN_BITS{w_u[0]}}    & u_next0)     |
                      ({XLEN_BITS{w_u[1]}}    & u_next1)     |
                      ({XLEN_BITS{w_aat_tk}}  & aat_tk_next) |
                      ({XLEN_BITS{w_any_ft}}  & s0_bnd);

      g0_a_slot  = ({UB_SLOT_W{a0_win[0]}} & UB_SLOT_W'(a_off[0])) |
                   ({UB_SLOT_W{a0_win[1]}} & UB_SLOT_W'(a_off[1])) |
                   ({UB_SLOT_W{a0_win[2]}} & UB_SLOT_W'(a_off[2])) |
                   ({UB_SLOT_W{a0_win[3]}} & UB_SLOT_W'(a_off[3]));
      g0_ua_slot = ({UB_SLOT_W{w_u[0]}}    & UB_SLOT_W'(ftb0_pay.s0.offset)) |
                   ({UB_SLOT_W{w_u[1]}}    & UB_SLOT_W'(ftb0_pay.s1.offset)) |
                   ({UB_SLOT_W{sel_aat}}   & s0_aat_src.slot);

      g0_a_ty    = ({3{a0_win[0] | a0_win[1] | a0_win[2]}} & BR_DIRECT) |
                   ({3{a0_win[3]}}                         & a_ty[3])   |
                   ({3{a_ft}}                              & BR_NONCTL);
      g0_ua_ty   = ({3{w_u[0]}}        & BR_DIRECT)     |
                   ({3{w_u[1]}}        & u_ty1)         |
                   ({3{sel_aat}}       & s0_aat_src.ty) |
                   ({3{sel_u && u_ft}} & BR_NONCTL);

      g0_a_hb    = ({HSYM_W{a0_win[0]}} & a_hb[0]) |
                   ({HSYM_W{a0_win[1]}} & a_hb[1]) |
                   ({HSYM_W{a0_win[2]}} & a_hb[2]) |
                   ({HSYM_W{a0_win[3]}} & a_hb[3]);
      g0_ua_hb   = ({HSYM_W{w_u[0]}}    & u_hb0) |
                   ({HSYM_W{w_u[1]}}    & u_hb1) |
                   ({HSYM_W{w_aat_tk}}  & s0_aat_src.hbits);

      g0_a_car   = |(a0_win & a_car);
      g0_ua_car  = (w_u[0] & u_is_car0) | (w_u[1] & u_is_car1) | (sel_aat & s0_aat_src.carried);
      g0_a_rvc   = a0_win[3] & a_s3_rvc;
      g0_ua_rvc  = (w_u[1] & u_s1_is_tail & ftb0_pay.s1.is_rvc) | (sel_aat & s0_aat_src.rvc);
      g0_a_rop   = {2{a0_win[3]}} & a_s3_rop;
      g0_ua_rop  = ({2{w_u[1] & u_s1_is_tail}} & u_s1_rop) | ({2{w_aat_tk}} & aat_tk_rop);
      g0_ua_rval = ({XLEN_BITS{sel_u}} & u_s1_rval) | ({XLEN_BITS{w_aat_tk}} & aat_tk_rval);

      g0         = '0;
      g0.hit     = (sel_a || sel_aat) ? 1'b1 : ftb0_hit;
      g0.taken   = sel_a ? !a_ft : !ua_ft;
      g0.next    = g0_a_tk_next | g0_other_next;
      g0.slot    = sel_a ? g0_a_slot  : g0_ua_slot;
      g0.ty      = sel_a ? g0_a_ty    : g0_ua_ty;
      g0.hbits   = sel_a ? g0_a_hb    : g0_ua_hb;
      g0.carried = sel_a ? g0_a_car   : g0_ua_car;
      g0.rvc     = sel_a ? g0_a_rvc   : g0_ua_rvc;
      g0.ras_op  = sel_a ? g0_a_rop   : g0_ua_rop;
      g0.ras_val = sel_a ? a_s3_rval  : g0_ua_rval;

      s0_blk_hist    = ({$bits(sc_blk_hist_t){sel_a}}   & hist_a)   |
                       ({$bits(sc_blk_hist_t){sel_aat}} & hist_aat) |
                       ({$bits(sc_blk_hist_t){sel_u}}   & hist_u);
      s0_imli_bwd_nt = (sel_a & a_imli_bwd_nt) | (sel_aat & aat_imli_bwd_nt) | (sel_u & u_imli_bwd_nt);
      s0_imli_bwd_tk = (sel_a & a_imli_bwd_tk) | (sel_aat & aat_imli_bwd_tk) | (sel_u & u_imli_bwd_tk);
    end
    s0_aat_used = aat_hit;
    ah_hit      = g0.hit && ah_src_v;
  end

  // ---- S2 Stage 1: self0 A0-reuse eval IN PARALLEL with u_ftb1 SRAM read ----
  logic                 eff_ah_v;
  ah_dir_itt_t          eff_di;
  ah_pred_meta_t        base_ah_meta;
  logic [FTB_SLOTS-1:0] eff_p0, eff_p1, eff_a0, eff_a1;

  always_comb begin
    logic                                s2_ua_le;
    logic [EX_TAGE_TAG_W-1:0]            s2_a_x;
    logic [EX_TN-1:0][EX_TAGE_TAG_W-1:0] s2_b_x, s2_tf1_rep;
    itt_ix_t                             s0_rf_itt_ix;
    ah_dir_itt_t                         self0_di;
    ah_pred_meta_t                       self0_meta;
    eval_tage_pair_t                     s2_pair [EX_TAGE_SLOTS];
    eval_tage_sel_t                      s2_sel  [FTB_SLOTS];
    ftb_itt_sel_t                        self0_itt;
    logic [FTB_SLOTS-1:0]                self0_p0, self0_p1, self0_a0, self0_a1;
    logic [FTB_SLOTS-1:0]                r1_p0, r1_p1, r1_a0, r1_a1;

    s2_ah_self0  = !r1_q.ah_v && self0_v_q;
    s2_ua_le     = ua_le_vec[r1_q.base[6:3]];
    s2_a_x       = r1_q.base[22:12] ^ 11'h555;
    // In self0, wk === wc === s2_w so (wc ^ wk) cancels to 0! FH13 coprime 2-copy {11,10}
    for (int t = 0; t < EX_TN; t++) begin
      logic [10:0] tf0, rot_tf0;
      logic [9:0]  tf1;
      tf0           = (t == 0) ? {6'd0, r1_q.ck.h.phr_tail[4:0]} : r1_q.ck.h.ex_fh.f0[t - 1];
      tf1           = (t == 0) ? {5'd0, r1_q.ck.h.phr_tail[4:0]} : r1_q.ck.h.ex_fh.f1[t - 1];
      rot_tf0       = {tf0[5:0], tf0[10:6]};
      s2_b_x[t]     = rot_tf0;
      s2_tf1_rep[t] = {tf1, tf1[9]};
    end
    s0_rf_itt_ix = '0;
    for (int k = 0; k < NITT; k++) begin
      s0_rf_itt_ix.tag[k] = (r1_q.base[20:11] ^ 10'h2aa) ^
                            10'(ah_coprime_tag_h(r1_q.ck.h.ex_fh.f0[ITT_EX_MAP[k] - 1],
                                                 r1_q.ck.h.ex_fh.f1[ITT_EX_MAP[k] - 1]));
    end

    s2_pair[0] = eval_ex_tage_phys_pair(s2_a_x, s2_b_x, s2_tf1_rep, s2_ua_le, self0_raw_q.ex_tage_raw[0]);
    s2_pair[1] = eval_ex_tage_phys_pair(s2_a_x, s2_b_x, s2_tf1_rep, s2_ua_le, self0_raw_q.ex_tage_raw[1]);
    s2_sel[0]  = s2_pair[0].lo;
    s2_sel[1]  = s2_pair[1].lo;
    s2_sel[2]  = s2_pair[0].hi;
    s2_sel[3]  = s2_pair[1].hi;

    self0_itt  = '0;
    self0_di   = '0;
    self0_meta = '0;
    self0_p0   = '0;
    self0_p1   = 4'b1111;
    self0_a0   = '0;
    self0_a1   = 4'b1111;
    for (int k = 0; k < FTB_SLOTS; k++) begin
      self0_di.s[k].pcpn         = 4'(EX_TN);
      self0_meta.ex_tage[k].pcpn = 4'(EX_TN);
    end
    if (s2_ah_self0) begin
      self0_di.valid = 1'b1;
      for (int k = 0; k < FTB_SLOTS; k++) begin
        self0_di.s[k]         = s2_sel[k].st;
        self0_meta.ex_tage[k] = s2_sel[k].meta;
        self0_p0[k]           = s2_sel[k].p0;
        self0_p1[k]           = s2_sel[k].p1;
        self0_a0[k]           = s2_sel[k].st.alt_is_tagged ? s2_sel[k].st.alt_dir : 1'b0;
        self0_a1[k]           = s2_sel[k].st.alt_is_tagged ? s2_sel[k].st.alt_dir : 1'b1;
      end
      self0_itt        = ftb_itt_select(s0_rf_itt_ix, self0_raw_q.itt_raw);
      self0_di.itt_hit = self0_itt.hit;
      self0_di.itt_tgt = sv39_pack(self0_itt.target);
      self0_meta.itt   = ftb_itt_meta(s0_rf_itt_ix, self0_raw_q.itt_raw);
    end

    for (int k = 0; k < FTB_SLOTS; k++) begin
      ah_slot_tage_t ts;
      ts       = r1_q.ah_dir_itt.s[k];
      r1_a0[k] = ts.alt_is_tagged ? ts.alt_dir : 1'b0;
      r1_a1[k] = ts.alt_is_tagged ? ts.alt_dir : 1'b1;
      r1_p0[k] = (ts.pcpn >= 4'(EX_TN)) ? 1'b0 : (ts.use_alt ? r1_a0[k] : ts.prov_dir);
      r1_p1[k] = (ts.pcpn >= 4'(EX_TN)) ? 1'b1 : (ts.use_alt ? r1_a1[k] : ts.prov_dir);
    end

    eff_ah_v     = r1_q.ah_v || s2_ah_self0;
    eff_di       = s2_ah_self0 ? self0_di : r1_q.ah_dir_itt;
    base_ah_meta = s2_ah_self0 ? self0_meta : r1_ah_meta_q;
    eff_p0       = s2_ah_self0 ? self0_p0 : r1_p0;
    eff_p1       = s2_ah_self0 ? self0_p1 : r1_p1;
    eff_a0       = s2_ah_self0 ? self0_a0 : r1_a0;
    eff_a1       = s2_ah_self0 ? self0_a1 : r1_a1;
  end

  // ---- S2 Stage 2: T=0 pre-folded base_hi+-1 + parallel BTB-X slot decode & Cut A2 diff ----
  logic [XLEN_BITS-1:0] s2_bnd;
  logic [4:0]           s2_nslots;
  logic [FTB_SLOTS-1:0] s2_in_rng, s2_diff_slot;
  logic                 s2_diff_ft, s2_itt_hit;
  logic [3:0]           s2_slot_off    [FTB_SLOTS];
  logic [2:0]           s2_slot_ty     [FTB_SLOTS];
  logic [XLEN_BITS-1:0] s2_slot_next   [FTB_SLOTS];
  logic [HSYM_W-1:0]    s2_slot_hbits  [FTB_SLOTS];
  logic [1:0]           s2_slot3_ras_op;
  logic [XLEN_BITS-1:0] s2_slot3_ras_val;
  logic                 s2_slot3_rvc;
  logic [FTB_SLOTS-1:0] s2_slot_is_bwd;

  always_comb begin
    logic                   s2_end_page, s2_hi52_nz, s2_bnd_nz, s2_car_ok;
    logic [3:0]             s2_max_off;
    logic [NLANE-1:0]       s2_off_ok;
    logic [FTB_VA_BITS-1:0] s2_base_va;
    logic [11:0]            s2_base_lo;
    logic [25:0]            s2_base_hi, s2_base_hi_p1, s2_base_hi_m1;
    logic [XLEN_BITS-1:0]   s2_itt_tgt, s2_ras_top_u;
    logic                   s2_ras_ne;
    logic [XLEN_BITS-1:0]   s2_pc_m2;
    logic [XLEN_BITS-1:0]   s2_pc_off       [NLANE];
    logic [HSYM_W-1:0]      s2_hsym_pc_m2;
    logic [HSYM_W-1:0]      s2_hsym_pc_off  [NLANE];
    logic [XLEN_BITS-1:0]   s2_ras_m2_rvc, s2_ras_m2_32;
    logic [XLEN_BITS-1:0]   s2_ras_rvc      [NLANE];
    logic [XLEN_BITS-1:0]   s2_ras_32       [NLANE];
    logic                   g_ras_eq_m2_rvc, g_ras_eq_m2_32;
    logic [NLANE-1:0]       g_ras_eq_rvc, g_ras_eq_32;
    logic [FTB_VA_BITS-1:0] g_next_va38;
    logic                   g_next_canon, g_next_eq_ras, g_next_eq_itt;
    pred_t                  s2_ft_pred;

    // Exact fast nslots/off_ok applied to S2 (with balanced prefix trees!)
    s2_bnd          = block_bnd(r1_q.base);
    s2_end_page     = (&r1_q.base[8:5]) & (&r1_q.base[11:9]);
    s2_hi52_nz      = !fast_all1_52(r1_q.base[XLEN_BITS-1:12]);
    s2_bnd_nz       = !s2_end_page || s2_hi52_nz;
    s2_nslots       = s2_bnd_nz ? (s2_end_page ? (5'd16 - {1'b0, r1_q.base[4:1]}) : 5'd16) : 5'd0;
    s2_max_off      = ~r1_q.base[4:1];
    for (int i = 0; i < NLANE; i++) begin
      s2_off_ok[i]  = !s2_end_page || (s2_hi52_nz && (4'(i) <= s2_max_off));
    end
    s2_car_ok       = s2_bnd_nz && fast_any1_63(r1_q.base[XLEN_BITS-1:1]);
    s2_base_va      = sv39_pack(r1_q.base);
    s2_base_lo      = s2_base_va[11:0];
    s2_base_hi      = s2_base_va[FTB_VA_BITS-1:12];
    s2_base_hi_p1   = fast_inc26(s2_base_hi);
    s2_base_hi_m1   = fast_dec26(s2_base_hi);

    s2_ras_ne       = (r1_q.ck.r.cnt != '0);
    s2_itt_hit      = eff_ah_v && eff_di.itt_hit;
    s2_itt_tgt      = sv39_unpack(eff_di.itt_tgt);
    s2_ras_top_u    = sv39_unpack(r1_q.ck.r.top);

    s2_pc_m2        = r1_q.base - XLEN_BITS'(SLOT_BYTES);
    s2_hsym_pc_m2   = hsym_of(s2_pc_m2);
    s2_ras_m2_rvc   = r1_q.base;
    s2_ras_m2_32    = r1_q.base + XLEN_BITS'(2);
    g_ras_eq_m2_rvc = (s2_ras_m2_rvc == r1_q.g.ras_val);
    g_ras_eq_m2_32  = (s2_ras_m2_32  == r1_q.g.ras_val);
    for (int i = 0; i < NLANE; i++) begin
      s2_pc_off[i]      = r1_q.base + XLEN_BITS'(i * SLOT_BYTES);
      s2_hsym_pc_off[i] = hsym_of(s2_pc_off[i]);
      s2_ras_rvc[i]     = r1_q.base + XLEN_BITS'(i * SLOT_BYTES + 2);
      s2_ras_32[i]      = r1_q.base + XLEN_BITS'(i * SLOT_BYTES + 4);
      g_ras_eq_rvc[i]   = (s2_ras_rvc[i] == r1_q.g.ras_val);
      g_ras_eq_32[i]    = (s2_ras_32[i]  == r1_q.g.ras_val);
    end
    g_next_va38     = sv39_pack(r1_q.g.next);
    g_next_canon    = (r1_q.g.next == sv39_unpack(g_next_va38));
    g_next_eq_ras   = g_next_canon && (r1_q.ck.r.top == g_next_va38);
    g_next_eq_itt   = g_next_canon && (eff_di.itt_tgt == g_next_va38);

    s2_ft_pred      = '0;
    s2_ft_pred.hit  = s2_ftb_hit;
    s2_ft_pred.next = s2_bnd;
    s2_ft_pred.ty   = BR_NONCTL;
    s2_diff_ft      = pred_differs(s2_ft_pred, r1_q.g);

    // Slots 0..2 (BR_DIRECT only)
    for (int k = 0; k < 3; k++) begin
      /* verilator lint_off UNUSEDSIGNAL */
      btbx_cond_slot_t        ck;
      /* verilator lint_on UNUSEDSIGNAL */
      logic                   is_car_k, next_eq_k;
      logic [13:0]            a_op, b_op, c_op, csa_s, csa_c, sum14;
      logic [25:0]            hi_sel;
      logic [FTB_VA_BITS-1:0] tgt_va_k;
      logic [HSYM_W-1:0]      hbits_k;

      ck           = s2_ftb_ent.pay.cs[k];
      is_car_k     = (ck.offset == 4'd0) && s2_ftb_ent.pay.carried;
      s2_in_rng[k] = ck.valid && (is_car_k ? s2_car_ok : s2_off_ok[ck.offset]);

      a_op       = {2'b00, s2_base_lo};
      b_op       = {{2{ck.off12[11]}}, ck.off12};
      c_op       = is_car_k ? 14'h3fff : {10'd0, ck.offset};
      csa_s      = a_op ^ b_op ^ c_op;
      csa_c      = {((a_op[12:0] & b_op[12:0]) | (b_op[12:0] & c_op[12:0]) | (a_op[12:0] & c_op[12:0])), 1'b0};
      sum14      = csa_s + csa_c;
      hi_sel     = sum14[13] ? s2_base_hi_m1 : (sum14[12] ? s2_base_hi_p1 : s2_base_hi);
      tgt_va_k   = {hi_sel, sum14[11:0]};
      hbits_k    = is_car_k ? s2_hsym_pc_m2 : s2_hsym_pc_off[ck.offset];

      next_eq_k        = g_next_canon && (tgt_va_k == g_next_va38);
      s2_slot_off[k]    = ck.offset;
      s2_slot_ty[k]     = BR_DIRECT;
      s2_slot_next[k]   = sv39_unpack(tgt_va_k);
      s2_slot_hbits[k]  = hbits_k;
      s2_slot_is_bwd[k] = (tgt_va_k[FTB_VA_BITS-1] == (is_car_k ? s2_pc_m2[38] : s2_pc_off[ck.offset][38]))
                          ? ck.off12[11] : !tgt_va_k[FTB_VA_BITS-1];
      s2_diff_slot[k]   = !next_eq_k || !r1_q.g.taken || (hbits_k != r1_q.g.hbits) || (r1_q.g.ras_op != 2'd0);
    end

    // Slot 3 (tail)
    begin
      /* verilator lint_off UNUSEDSIGNAL */
      btbx_tail_slot_t        tk;
      /* verilator lint_on UNUSEDSIGNAL */
      logic                   is_car_3, use_far_3, use_ras_3, use_itt_3, next_eq_3, ras_eq_3;
      logic [17:0]            hi18_3;
      logic [HSYM_W-1:0]      hbits_3;
      logic [FTB_VA_BITS-1:0] raw_tgt_va_3;

      tk           = s2_ftb_ent.pay.ts;
      is_car_3     = (tk.offset == 4'd0) && s2_ftb_ent.pay.carried;
      s2_in_rng[3] = tk.valid && (is_car_3 ? s2_car_ok : s2_off_ok[tk.offset]);

      use_far_3    = tk.is_far && far_hi.valid[tk.far_idx];
      hi18_3       = use_far_3 ? far_hi.hi18[tk.far_idx] : s2_base_va[FTB_VA_BITS-1:20];
      raw_tgt_va_3 = {hi18_3, tk.tgt20};

      use_ras_3 = (tk.br_type == BR_RET) && s2_ras_ne;
      use_itt_3 = !use_ras_3 && ftb_br_ind(tk.br_type) && s2_itt_hit;

      hbits_3          = is_car_3 ? s2_hsym_pc_m2 : s2_hsym_pc_off[tk.offset];
      s2_slot3_ras_op  = ftb_br_call(tk.br_type) ? 2'd1 : ((tk.br_type == BR_RET) ? 2'd2 : 2'd0);
      s2_slot3_ras_val = is_car_3 ? (tk.is_rvc ? s2_ras_m2_rvc : s2_ras_m2_32)
                                  : (tk.is_rvc ? s2_ras_rvc[tk.offset] : s2_ras_32[tk.offset]);
      s2_slot3_rvc     = tk.is_rvc;
      ras_eq_3         = is_car_3 ? (tk.is_rvc ? g_ras_eq_m2_rvc : g_ras_eq_m2_32)
                                  : (tk.is_rvc ? g_ras_eq_rvc[tk.offset] : g_ras_eq_32[tk.offset]);
      next_eq_3        = use_ras_3 ? g_next_eq_ras
                                   : (use_itt_3 ? g_next_eq_itt : (g_next_canon && (raw_tgt_va_3 == g_next_va38)));

      s2_slot_off[3]    = tk.offset;
      s2_slot_ty[3]     = tk.br_type;
      s2_slot_next[3]   = use_ras_3 ? s2_ras_top_u : (use_itt_3 ? s2_itt_tgt : sv39_unpack(raw_tgt_va_3));
      s2_slot_hbits[3]  = hbits_3;
      s2_slot_is_bwd[3] = raw_tgt_va_3 < (is_car_3 ? s2_pc_m2[38:1] : s2_pc_off[tk.offset][38:1]);
      s2_diff_slot[3]   = !next_eq_3 || !r1_q.g.taken || (hbits_3 != r1_q.g.hbits) ||
                         (s2_slot3_ras_op != r1_q.g.ras_op) || ((s2_slot3_ras_op == 2'd1) && !ras_eq_3);
    end
  end

  // ---- S2 Stage 3: ctr dir resolve, static off_bef/off_gt/rk_hit winner & s2_blk_hist (0 4x4 sort!) ----
  logic [FTB_SLOTS-1:0] s2_slot_tk, s2_win_c;

  always_comb begin
    logic [FTB_SLOTS-1:0] s2_dirs, s2_win, s2_alt, s2_cond_rng, s2_after_win, s2_elig;
    logic [FTB_SLOTS-1:0] s2_off_bef [FTB_SLOTS];
    logic [FTB_SLOTS-1:0] s2_off_gt  [FTB_SLOTS];
    logic [FTB_SLOTS-1:0] s2_rk_hit  [FTB_SLOTS];
    logic                 s2_found, sl_v_k, sl_cond_k;
    logic [1:0]           sl_ctr;

    sl_ctr       = '0; sl_v_k = 1'b0; sl_cond_k = 1'b0;
    s2_ftb1_meta = '{hit: s2_ftb_hit, way: s2_ftb_way, ent: s2_ftb_hit ? s2_ftb_ent : '0};
    s2_ah_meta   = base_ah_meta;
    s2_dirs      = '0; s2_alt = '0; s2_slot_tk = '0; s2_win = '0; s2_cond_rng = '0;

    if (s2_ftb_hit) begin
      for (int k = 0; k < FTB_SLOTS; k++) begin
        sl_v_k    = btbx_slot_valid(s2_ftb_ent.pay, FTB_SLOT_W'(k));
        sl_cond_k = btbx_slot_is_cond(s2_ftb_ent.pay, FTB_SLOT_W'(k));
        // Unoccupied FTB slots default to ctr=2 (weakly taken) in BpuFtb.h
        sl_ctr     = sl_v_k ? btbx_slot_ctr(s2_ftb_ent.pay, FTB_SLOT_W'(k)) : 2'd2;
        s2_dirs[k] = eff_ah_v ? (sl_ctr[1] ? eff_p1[k] : eff_p0[k]) : sl_ctr[1];
        s2_alt[k]  = eff_ah_v ? (sl_ctr[1] ? eff_a1[k] : eff_a0[k]) : sl_ctr[1];
        s2_ah_meta.ex_tage[k].base_cnt = sl_ctr;
        s2_ah_meta.ex_tage[k].alt      = s2_alt[k];
        s2_ah_meta.ex_tage[k].pred     = s2_dirs[k];
        if (s2_ah_meta.ex_tage[k].pcpn >= 4'(EX_TN))
          s2_ah_meta.ex_tage[k].prov_cnt = {1'b0, sl_ctr};
        s2_slot_tk[k]  = s2_in_rng[k] && (sl_cond_k ? s2_dirs[k] : 1'b1);
        s2_cond_rng[k] = s2_in_rng[k] && sl_cond_k;
      end
    end

    // Static t=0 pairwise offset matrices & conditional rank (runs in parallel with self0 eff_di!)
    for (int k = 0; k < FTB_SLOTS; k++) begin
      s2_off_bef[k] = '0;
      s2_off_gt[k]  = '0;
    end
    for (int j = 0; j < FTB_SLOTS; j++) begin
      for (int k = j + 1; k < FTB_SLOTS; k++) begin
        logic lt_jk, eq_jk;
        lt_jk            = (s2_slot_off[j] <  s2_slot_off[k]);
        eq_jk            = (s2_slot_off[j] == s2_slot_off[k]);
        s2_off_bef[k][j] =  lt_jk || eq_jk;
        s2_off_bef[j][k] = !lt_jk && !eq_jk;
        s2_off_gt[k][j]  =  lt_jk;
        s2_off_gt[j][k]  = !lt_jk && !eq_jk;
      end
    end
    for (int r = 0; r < FTB_SLOTS; r++) s2_rk_hit[r] = '0;
    for (int k = 0; k < FTB_SLOTS; k++) begin
      logic [FTB_SLOTS-1:0] pre_s2;
      logic [1:0]           rk_s2;
      pre_s2 = s2_cond_rng & s2_off_bef[k];
      rk_s2  = {1'b0, pre_s2[0]} + {1'b0, pre_s2[1]} + {1'b0, pre_s2[2]} + {1'b0, pre_s2[3]};
      for (int r = 0; r < FTB_SLOTS; r++)
        s2_rk_hit[r][k] = s2_cond_rng[k] && (rk_s2 == 2'(r));
    end

    for (int k = 0; k < FTB_SLOTS; k++) begin
      s2_win[k]       = s2_slot_tk[k] && !(|(s2_slot_tk & s2_off_bef[k]));
      s2_after_win[k] = |(s2_slot_tk & s2_off_gt[k]);
      s2_elig[k]      = s2_cond_rng[k] && !s2_after_win[k];
    end
    s2_win_c = s2_win;

    s2_imli_bwd_nt = |(s2_elig & ~s2_slot_tk & s2_slot_is_bwd);
    s2_imli_bwd_tk = |(s2_elig &  s2_slot_tk & s2_slot_is_bwd);

    s2_blk_hist = '0;
    for (int r = 0; r < FTB_SLOTS; r++) begin
      s2_blk_hist.dirs[r] = |(s2_rk_hit[r] & ~s2_after_win & s2_slot_tk);
      s2_blk_hist.bwd[r]  = |(s2_rk_hit[r] & ~s2_after_win & s2_slot_is_bwd);
    end
    s2_blk_hist.n = eval_popcnt4(s2_elig);

    s2_found    = |s2_slot_tk;
    fin_diff    = (|(s2_win & s2_diff_slot)) || (!s2_found && s2_diff_ft);
    fin         = '0;
    fin.hit     = s2_ftb_hit;
    fin.taken   = s2_found;
    fin.rvc     = s2_win[3] ? s2_slot3_rvc : 1'b0;
    fin.ras_op  = s2_win[3] ? s2_slot3_ras_op : 2'd0;
    fin.ras_val = s2_slot3_ras_val;
    fin.next    = ({XLEN_BITS{s2_win[0]}} & s2_slot_next[0]) |
                  ({XLEN_BITS{s2_win[1]}} & s2_slot_next[1]) |
                  ({XLEN_BITS{s2_win[2]}} & s2_slot_next[2]) |
                  ({XLEN_BITS{s2_win[3]}} & s2_slot_next[3]) |
                  ({XLEN_BITS{!s2_found}} & s2_bnd);
    fin.slot    = ({UB_SLOT_W{s2_win[0]}} & UB_SLOT_W'(s2_slot_off[0])) |
                  ({UB_SLOT_W{s2_win[1]}} & UB_SLOT_W'(s2_slot_off[1])) |
                  ({UB_SLOT_W{s2_win[2]}} & UB_SLOT_W'(s2_slot_off[2])) |
                  ({UB_SLOT_W{s2_win[3]}} & UB_SLOT_W'(s2_slot_off[3]));
    fin.ty      = ({3{s2_win[0]}} & s2_slot_ty[0]) |
                  ({3{s2_win[1]}} & s2_slot_ty[1]) |
                  ({3{s2_win[2]}} & s2_slot_ty[2]) |
                  ({3{s2_win[3]}} & s2_slot_ty[3]) |
                  ({3{!s2_found}} & BR_NONCTL);
    fin.hbits   = ({HSYM_W{s2_win[0]}} & s2_slot_hbits[0]) |
                  ({HSYM_W{s2_win[1]}} & s2_slot_hbits[1]) |
                  ({HSYM_W{s2_win[2]}} & s2_slot_hbits[2]) |
                  ({HSYM_W{s2_win[3]}} & s2_slot_hbits[3]);
    fin.carried = ((s2_win[0] && (s2_slot_off[0] == 4'd0)) ||
                   (s2_win[1] && (s2_slot_off[1] == 4'd0)) ||
                   (s2_win[2] && (s2_slot_off[2] == 4'd0)) ||
                   (s2_win[3] && (s2_slot_off[3] == 4'd0))) && s2_ftb_ent.pay.carried;

    out_pred_dir = '0; out_blk_id = blk_seq_q;
    if (s2_ftb_hit) begin
      for (int k = 0; k < FTB_SLOTS; k++) begin
        if (btbx_slot_valid(s2_ftb_ent.pay, FTB_SLOT_W'(k)) && ({1'b0, s2_slot_off[k]} < s2_nslots)) begin
          out_pred_dir[s2_slot_off[k]] = s2_slot_tk[k];
        end
      end
    end
  end

  assign s2_bnd_o           = s2_bnd;
  assign s2_nslots_o        = s2_nslots;
  assign s2_in_rng_o        = s2_in_rng;
  assign s2_win_o           = s2_win_c;
  assign s2_slot_off_o      = s2_slot_off;
  assign s2_slot_ty_o       = s2_slot_ty;
  assign s2_slot_next_o     = s2_slot_next;
  assign s2_slot_hbits_o    = s2_slot_hbits;
  assign s2_slot3_ras_op_o  = s2_slot3_ras_op;
  assign s2_slot3_ras_val_o = s2_slot3_ras_val;
  assign s2_slot3_rvc_o     = s2_slot3_rvc;
  assign s2_slot_is_bwd_o   = s2_slot_is_bwd;

  logic unused_ok;
  assign unused_ok = ^{eff_di.valid, eff_di.s, ah_a1_raw_q.key_base[FTB_VA_BITS-1:11],
                       ah_a1_raw_q.key_ex_fh, spec_ex_fh};

endmodule
`default_nettype wire
