// Ref: front-end/BPU/BpuPipe.cpp (P0-7 AAT-Lite Stage 3: folded 2-phys-slot eval_aat_phys_pair + t=0 rk_hit)
`default_nettype none

// Pure-FF S3 AAT-Lite Stage 3 (P0-7 timing crush):
//   - Folded 2-phys-slot eval_aat_phys_pair sharing lower-10b 3xNOR4+AND3 tag compares + 3-pair H/M/L (p0,p1) merge.
//   - Static t=0 rk_hit[0..3] conditional rank matrix (replaces 4-slot sort + 4-level ternary).
//   - Direct s3_aat_imli_bwd_nt/tk and pure-FF s3_aat_valid/s3_aat_tag decouple u_eval/u_sc_hist from u_aat_s3!
module bpu_aat_s3 import ttg_cfg_pkg::*; import bpu_pkg::*; import bpu_stage_pkg::*; import bpu_types_pkg::*; (
  input  aat_s3_req_t            aat_s3_q,
  input  aat_s3_ah_t             s3_ah_m1_q,
  input  logic                   ob_ras_ne,
  input  logic [FTB_VA_BITS-1:0] ob_ras_top,
  input  far_hi_state_t          far_hi,
  input  logic [63:0]            ah_use_alt,
  output aat_pred_t              s3_aat_pred,
  output logic                   s3_aat_valid,
  output logic [11:0]            s3_aat_tag,
  output logic                   s3_aat_imli_bwd_nt,
  output logic                   s3_aat_imli_bwd_tk
);

  typedef struct packed {
    logic p0;
    logic p1;
  } aat_p01_t;

  typedef struct packed {
    aat_p01_t lo; // tag_msb_inv = 0 (logical slots 0, 1)
    aat_p01_t hi; // tag_msb_inv = 1 (logical slots 2, 3)
  } aat_pair_t;

  function automatic aat_p01_t eval_aat_from_hits(
    input logic [EX_TN-1:0]                    h0,
    input logic [EX_TN-1:0]                    h1,
    input logic [EX_TN-1:0]                    wuz0_ua,
    input logic [EX_TN-1:0]                    wuz1_ua,
    input logic [EX_TN-1:0][EX_TAGE_WAYS-1:0]  r_ge4
  );
    aat_p01_t         res;
    logic [EX_TN-1:0] hit, t_ge4, t_wuz;
    logic             h_any, h_two, h_d1, h_u1, h_d2;
    logic             m_any, m_two, m_d1, m_u1, m_d2;
    logic             l_any, l_two, l_d1, l_u1, l_d2;
    logic             ml_any, ml_d1;
    logic             h_p0, h_p1, m_p0, m_p1, l_p0, l_p1;
    logic             g_h, g_m, g_l, g_none;

    for (int t = 0; t < EX_TN; t++) begin
      hit[t]   = h0[t] | h1[t];
      t_ge4[t] = h0[t] ? r_ge4[t][0] : r_ge4[t][1];
      t_wuz[t] = h0[t] ? wuz0_ua[t]  : wuz1_ua[t];
    end

    h_any  = hit[5] | hit[4];
    h_two  = hit[5] & hit[4];
    h_d1   = hit[5] ? t_ge4[5] : t_ge4[4];
    h_u1   = hit[5] ? t_wuz[5] : t_wuz[4];
    h_d2   = t_ge4[4];

    m_any  = hit[3] | hit[2];
    m_two  = hit[3] & hit[2];
    m_d1   = hit[3] ? t_ge4[3] : t_ge4[2];
    m_u1   = hit[3] ? t_wuz[3] : t_wuz[2];
    m_d2   = t_ge4[2];

    l_any  = hit[1] | hit[0];
    l_two  = hit[1] & hit[0];
    l_d1   = hit[1] ? t_ge4[1] : t_ge4[0];
    l_u1   = hit[1] ? t_wuz[1] : t_wuz[0];
    l_d2   = t_ge4[0];

    ml_any = m_any | l_any;
    ml_d1  = m_any ? m_d1 : l_d1;

    h_p0   = h_u1 ? (h_two ? h_d2 : (ml_any & ml_d1)) : h_d1;
    h_p1   = h_u1 ? (h_two ? h_d2 : (!ml_any | ml_d1)) : h_d1;
    m_p0   = m_u1 ? (m_two ? m_d2 : (l_any  & l_d1))  : m_d1;
    m_p1   = m_u1 ? (m_two ? m_d2 : (!l_any  | l_d1))  : m_d1;
    l_p0   = l_u1 ? (l_two & l_d2) : l_d1;
    l_p1   = l_u1 ? (!l_two | l_d2) : l_d1;

    g_h    =  h_any;
    g_m    = ~h_any &  m_any;
    g_l    = ~h_any & ~m_any &  l_any;
    g_none = ~h_any & ~m_any & ~l_any;
    res.p0 = (g_h & h_p0) | (g_m & m_p0) | (g_l & l_p0);
    res.p1 = (g_h & h_p1) | (g_m & m_p1) | (g_l & l_p1) | g_none;
    return res;
  endfunction

  function automatic aat_pair_t eval_aat_phys_pair(
    input logic [EX_TN-1:0][EX_TAGE_TAG_W-1:0] alt_tag,
    input logic                                ua_le,
    input aat_ex_slot_raw_t                    r
  );
    aat_pair_t        pair_r;
    logic [EX_TN-1:0] h0_lo, h1_lo, h0_hi, h1_hi, wuz0_ua, wuz1_ua;
    for (int t = 0; t < EX_TN; t++) begin
      logic [EX_TAGE_TAG_W-1:0] d0, d1;
      logic                     g0_0, g1_0, g2_lo0, g2_hi0;
      logic                     g0_1, g1_1, g2_lo1, g2_hi1;
      d0         = alt_tag[t] ^ r.tag[t][0];
      d1         = alt_tag[t] ^ r.tag[t][1];
      g0_0       = ~(|d0[3:0]);
      g1_0       = ~(|d0[7:4]);
      g2_lo0     = ~(|{r.sup_mask_w[0][t],  d0[10], d0[9:8]});
      g2_hi0     = ~(|{r.sup_mask_w[0][t], ~d0[10], d0[9:8]});
      h0_lo[t]   = g0_0 & g1_0 & g2_lo0;
      h0_hi[t]   = g0_0 & g1_0 & g2_hi0;
      g0_1       = ~(|d1[3:0]);
      g1_1       = ~(|d1[7:4]);
      g2_lo1     = ~(|{r.sup_mask_w[1][t],  d1[10], d1[9:8]});
      g2_hi1     = ~(|{r.sup_mask_w[1][t], ~d1[10], d1[9:8]});
      h1_lo[t]   = g0_1 & g1_1 & g2_lo1;
      h1_hi[t]   = g0_1 & g1_1 & g2_hi1;
      wuz0_ua[t] = ua_le & r.weak_uz[t][0];
      wuz1_ua[t] = ua_le & r.weak_uz[t][1];
    end
    pair_r.lo = eval_aat_from_hits(h0_lo, h1_lo, wuz0_ua, wuz1_ua, r.ge4);
    pair_r.hi = eval_aat_from_hits(h0_hi, h1_hi, wuz0_ua, wuz1_ua, r.ge4);
    return pair_r;
  endfunction

  function automatic logic [2:0] aat_popcnt4(input logic [3:0] e);
    logic a01, o01, a23, o23;
    a01 = e[0] & e[1];
    o01 = e[0] | e[1];
    a23 = e[2] & e[3];
    o23 = e[2] | e[3];
    return {a01 & a23, ((a01 | a23) | (o01 & o23)) & ~(a01 & a23), (e[0] ^ e[1]) ^ (e[2] ^ e[3])};
  endfunction

  // Pure-FF valid/tag outputs (zero dependency on ExTAGE / ITT / BTB-X decode)
  logic [XLEN_BITS-1:0] alt_pc_ff;
  assign alt_pc_ff    = sv39_unpack(aat_s3_q.alt_pc);
  assign s3_aat_valid = aat_s3_q.valid;
  assign s3_aat_tag   = aat_base_tag(alt_pc_ff);

  // Stage A: Folded 2-physical-slot ExTAGE evaluation & ITT selection (parallel with BTB-X decode)
  logic [FTB_SLOTS-1:0] aat_dir_c;
  ftb_itt_sel_t         alt_itt_c;

  always_comb begin
    logic [15:0] ua_le_vec;
    logic        ua_le, pbit;
    aat_pair_t   ps_pair [EX_TAGE_SLOTS];
    aat_p01_t    sl_p    [FTB_SLOTS];

    for (int i = 0; i < 16; i++)
      ua_le_vec[i] = !ah_use_alt[i * 4 + 3] || (ah_use_alt[i * 4 +: 3] == 3'd0);
    ua_le      = ua_le_vec[aat_s3_q.alt_ua_idx];
    pbit       = s3_ah_m1_q.path_bit;
    alt_itt_c  = aat_itt_select(aat_s3_q.alt_itt_tag, s3_ah_m1_q.itt_raw);
    ps_pair[0] = eval_aat_phys_pair(aat_s3_q.alt_ex_tag, ua_le, s3_ah_m1_q.ex_tage_raw[0]);
    ps_pair[1] = eval_aat_phys_pair(aat_s3_q.alt_ex_tag, ua_le, s3_ah_m1_q.ex_tage_raw[1]);

    sl_p[0] = pbit ? ps_pair[1].lo : ps_pair[0].lo;
    sl_p[1] = pbit ? ps_pair[0].lo : ps_pair[1].lo;
    sl_p[2] = pbit ? ps_pair[1].hi : ps_pair[0].hi;
    sl_p[3] = pbit ? ps_pair[0].hi : ps_pair[1].hi;

    for (int k = 0; k < 3; k++)
      aat_dir_c[k] = aat_s3_q.alt_pay.cs[k].ctr[1] ? sl_p[k].p1 : sl_p[k].p0;
    aat_dir_c[3] = aat_s3_q.alt_pay.ts.ctr[1] ? sl_p[3].p1 : sl_p[3].p0;
  end

  // Stage B: Parallel 4-slot BTB-X decode + t=0 rk_hit[0..3] + flat 1-level winner & direct imli outputs
  always_comb begin
    logic                   alt_bnd_nz, alt_car_ok;
    logic [5:0]             alt_diff6;
    logic [4:0]             alt_nslots;
    logic [FTB_VA_BITS-1:0] alt_base_va;
    logic [11:0]            alt_base_lo;
    logic [25:0]            alt_base_hi, alt_base_hi_p1, alt_base_hi_m1;
    logic [XLEN_BITS-1:0]   alt_pc_m2;
    logic [XLEN_BITS-1:0]   alt_pc_off      [NLANE];
    logic [HSYM_W-1:0]      alt_hsym_pc_m2;
    logic [HSYM_W-1:0]      alt_hsym_pc_off [NLANE];
    btbx_pay_t              alt_pay;
    logic [FTB_SLOTS-1:0]   a_in_rng, a_slot_tk, a_cond, a_bwd, a_car, a_win, w_en;
    logic [FTB_SLOTS-1:0]   a_after_win, a_elig;
    logic                   w_nt, a_s3_rvc;
    logic [5:0]             off_lt, off_le;
    logic [FTB_SLOTS-1:0]   a_before        [FTB_SLOTS];
    logic [FTB_SLOTS-1:0]   a_off_gt        [FTB_SLOTS];
    logic [FTB_SLOTS-1:0]   rk_hit          [FTB_SLOTS];
    logic [3:0]             a_off           [FTB_SLOTS];
    logic [2:0]             a_ty            [FTB_SLOTS];
    logic [FTB_VA_BITS-1:0] a_next_va       [FTB_SLOTS];
    logic [HSYM_W-1:0]      a_hb            [FTB_SLOTS];
    sc_blk_hist_t           alt_bh;

    alt_pay        = aat_s3_q.alt_pay;
    alt_bnd_nz     = (alt_pc_ff[XLEN_BITS-1:5] != {(XLEN_BITS-5){1'b1}});
    alt_diff6      = (&alt_pc_ff[11:5]) ? (6'd0 - alt_pc_ff[5:0]) : 6'd32;
    alt_nslots     = alt_bnd_nz ? ((&alt_pc_ff[11:5]) ? 5'((alt_diff6 + 6'd1) >> 1) : 5'd16) : 5'd0;
    alt_car_ok     = alt_bnd_nz && (|alt_pc_ff[XLEN_BITS-1:1]);
    alt_base_va    = aat_s3_q.alt_pc;
    alt_base_lo    = alt_base_va[11:0];
    alt_base_hi    = alt_base_va[FTB_VA_BITS-1:12];
    alt_base_hi_p1 = alt_base_hi + 26'd1;
    alt_base_hi_m1 = alt_base_hi - 26'd1;
    alt_pc_m2      = alt_pc_ff - XLEN_BITS'(SLOT_BYTES);
    alt_hsym_pc_m2 = hsym_of(alt_pc_m2);
    for (int i = 0; i < NLANE; i++) begin
      alt_pc_off[i]      = alt_pc_ff + XLEN_BITS'(i * SLOT_BYTES);
      alt_hsym_pc_off[i] = hsym_of(alt_pc_off[i]);
    end

    for (int k = 0; k < 3; k++) begin
      /* verilator lint_off UNUSEDSIGNAL */  // ctr[1] consumed in Stage A; ctr[0] unused
      btbx_cond_slot_t        ck;
      /* verilator lint_on UNUSEDSIGNAL */
      logic                   is_car_k;
      logic [13:0]            op_a, op_b, slot_delta, csa_s, csa_c, sum14;
      logic [6:0]             lo7;
      logic [7:0]             hi0, hi1, hi_fin;
      logic [25:0]            hi_sel;
      logic [FTB_VA_BITS-1:0] tgt_va_k;

      ck           = alt_pay.cs[k];
      is_car_k     = (ck.offset == 4'd0) && alt_pay.carried;
      a_car[k]     = is_car_k;
      a_in_rng[k]  = ck.valid && (is_car_k ? alt_car_ok : ({1'b0, ck.offset} < alt_nslots));
      op_a         = {2'b00, alt_base_lo};
      op_b         = {{2{ck.off12[11]}}, ck.off12};
      slot_delta   = is_car_k ? 14'h3fff : {10'd0, ck.offset};
      csa_s        = op_a ^ op_b ^ slot_delta;
      csa_c        = {((op_a[12:0] & op_b[12:0]) | (op_b[12:0] & slot_delta[12:0]) |
                       (slot_delta[12:0] & op_a[12:0])), 1'b0};
      lo7          = {1'b0, csa_s[5:0]} + {1'b0, csa_c[5:0]};
      hi0          = csa_s[13:6] + csa_c[13:6];
      hi1          = csa_s[13:6] + csa_c[13:6] + 8'd1;
      hi_fin       = lo7[6] ? hi1 : hi0;
      sum14        = {hi_fin, lo7[5:0]};
      hi_sel       = sum14[13] ? alt_base_hi_m1 : (sum14[12] ? alt_base_hi_p1 : alt_base_hi);
      tgt_va_k     = {hi_sel, sum14[11:0]};
      a_off[k]     = ck.offset;
      a_ty[k]      = BR_DIRECT;
      a_next_va[k] = tgt_va_k;
      a_hb[k]      = is_car_k ? alt_hsym_pc_m2 : alt_hsym_pc_off[ck.offset];
      a_cond[k]    = a_in_rng[k];
      a_bwd[k]     = (hi_sel[25] == (is_car_k ? alt_pc_m2[38] : alt_pc_off[ck.offset][38]))
                     ? ck.off12[11] : !hi_sel[25];
      a_slot_tk[k] = a_in_rng[k] && aat_dir_c[k];
    end

    begin
      /* verilator lint_off UNUSEDSIGNAL */  // ctr[1] consumed in Stage A; ctr[0] unused
      btbx_tail_slot_t        tk;
      /* verilator lint_on UNUSEDSIGNAL */
      logic                   is_car_3, use_far_3, use_ras_3, use_itt_3;
      logic [17:0]            hi18_3;
      logic [FTB_VA_BITS-1:0] raw_tgt_va_3, bpc_va_3;

      tk           = alt_pay.ts;
      a_s3_rvc     = tk.is_rvc;
      is_car_3     = (tk.offset == 4'd0) && alt_pay.carried;
      a_car[3]     = is_car_3;
      a_in_rng[3]  = tk.valid && (is_car_3 ? alt_car_ok : ({1'b0, tk.offset} < alt_nslots));
      use_far_3    = tk.is_far && far_hi.valid[tk.far_idx];
      hi18_3       = use_far_3 ? far_hi.hi18[tk.far_idx] : alt_base_va[FTB_VA_BITS-1:20];
      raw_tgt_va_3 = {hi18_3, tk.tgt20};
      use_ras_3    = (tk.br_type == BR_RET) && ob_ras_ne;
      use_itt_3    = !use_ras_3 && ftb_br_ind(tk.br_type) && alt_itt_c.hit;
      bpc_va_3     = is_car_3 ? sv39_pack(alt_pc_m2) : sv39_pack(alt_pc_off[tk.offset]);
      a_off[3]     = tk.offset;
      a_ty[3]      = tk.br_type;
      a_next_va[3] = use_ras_3 ? ob_ras_top : (use_itt_3 ? sv39_pack(alt_itt_c.target) : raw_tgt_va_3);
      a_hb[3]      = is_car_3 ? alt_hsym_pc_m2 : alt_hsym_pc_off[tk.offset];
      a_cond[3]    = a_in_rng[3] && (tk.br_type == BR_DIRECT);
      a_bwd[3]     = raw_tgt_va_3 < bpc_va_3;
      a_slot_tk[3] = a_in_rng[3] && ((tk.br_type == BR_DIRECT) ? aat_dir_c[3] : 1'b1);
    end

    // t=0 pure-FF pairwise offset order & static rk_hit[0..3] conditional rank matrix
    off_lt      = {(a_off[2] <  a_off[3]), (a_off[1] <  a_off[3]), (a_off[1] <  a_off[2]),
                   (a_off[0] <  a_off[3]), (a_off[0] <  a_off[2]), (a_off[0] <  a_off[1])};
    off_le      = {(a_off[2] <= a_off[3]), (a_off[1] <= a_off[3]), (a_off[1] <= a_off[2]),
                   (a_off[0] <= a_off[3]), (a_off[0] <= a_off[2]), (a_off[0] <= a_off[1])};
    a_before[0] = {~off_le[2], ~off_le[1], ~off_le[0], 1'b0};
    a_before[1] = {~off_le[4], ~off_le[3], 1'b0, off_le[0]};
    a_before[2] = {~off_le[5], 1'b0, off_le[3], off_le[1]};
    a_before[3] = {1'b0, off_le[5], off_le[4], off_le[2]};
    a_off_gt[0] = {~off_le[2], ~off_le[1], ~off_le[0], 1'b0};
    a_off_gt[1] = {~off_le[4], ~off_le[3], 1'b0, off_lt[0]};
    a_off_gt[2] = {~off_le[5], 1'b0, off_lt[3], off_lt[1]};
    a_off_gt[3] = {1'b0, off_lt[5], off_lt[4], off_lt[2]};

    for (int k = 0; k < FTB_SLOTS; k++) begin
      logic [FTB_SLOTS-1:0] pre_k;
      logic                 b0, b1, b2;
      pre_k        = a_cond & a_before[k];
      b0           = (k == 0) ? pre_k[1] : pre_k[0];
      b1           = (k <= 1) ? pre_k[2] : pre_k[1];
      b2           = (k <= 2) ? pre_k[3] : pre_k[2];
      rk_hit[0][k] = a_cond[k] & ~b0 & ~b1 & ~b2;
      rk_hit[1][k] = a_cond[k] & ((b0 & ~b1 & ~b2) | (~b0 & b1 & ~b2) | (~b0 & ~b1 & b2));
      rk_hit[2][k] = a_cond[k] & ((b0 & b1 & ~b2)  | (b0 & ~b1 & b2)  | (~b0 & b1 & b2));
      rk_hit[3][k] = a_cond[k] &  b0 &  b1 &  b2;

      a_win[k]       = a_slot_tk[k] && !(|(a_before[k] & a_slot_tk));
      w_en[k]        = aat_s3_q.valid && a_win[k];
      a_after_win[k] = |(a_slot_tk & a_off_gt[k]);
      a_elig[k]      = a_cond[k] && !a_after_win[k];
    end

    alt_bh = '0;
    for (int r = 0; r < FTB_SLOTS; r++) begin
      alt_bh.dirs[r] = |(rk_hit[r] & ~a_after_win & a_slot_tk);
      alt_bh.bwd[r]  = |(rk_hit[r] & ~a_after_win & a_bwd);
    end
    alt_bh.n = aat_popcnt4(a_elig);

    s3_aat_imli_bwd_nt = aat_s3_q.valid && (|(a_elig & ~a_slot_tk & a_bwd));
    s3_aat_imli_bwd_tk = aat_s3_q.valid && (|(a_elig &  a_slot_tk & a_bwd));

    // Direct one-hot OR-mux construction of s3_aat_pred (pure PC-only 8b hbits)
    w_nt                 = aat_s3_q.valid && !(|a_slot_tk);
    s3_aat_pred          = '0;
    s3_aat_pred.valid    = aat_s3_q.valid;
    s3_aat_pred.base_tag = aat_s3_q.valid ? s3_aat_tag : '0;
    s3_aat_pred.taken    = aat_s3_q.valid && (|a_slot_tk);
    s3_aat_pred.next     = ({FTB_VA_BITS{w_en[0]}} & a_next_va[0]) |
                           ({FTB_VA_BITS{w_en[1]}} & a_next_va[1]) |
                           ({FTB_VA_BITS{w_en[2]}} & a_next_va[2]) |
                           ({FTB_VA_BITS{w_en[3]}} & a_next_va[3]);
    s3_aat_pred.slot     = ({UB_SLOT_W{w_en[0]}} & UB_SLOT_W'(a_off[0])) |
                           ({UB_SLOT_W{w_en[1]}} & UB_SLOT_W'(a_off[1])) |
                           ({UB_SLOT_W{w_en[2]}} & UB_SLOT_W'(a_off[2])) |
                           ({UB_SLOT_W{w_en[3]}} & UB_SLOT_W'(a_off[3]));
    s3_aat_pred.ty       = ({3{w_en[0]}} & a_ty[0]) |
                           ({3{w_en[1]}} & a_ty[1]) |
                           ({3{w_en[2]}} & a_ty[2]) |
                           ({3{w_en[3]}} & a_ty[3]) |
                           ({3{w_nt}}    & BR_NONCTL);
    s3_aat_pred.rvc      = w_en[3] && a_s3_rvc;
    s3_aat_pred.carried  = |(w_en & a_car);
    s3_aat_pred.hbits    = ({HSYM_W{w_en[0]}} & a_hb[0]) |
                           ({HSYM_W{w_en[1]}} & a_hb[1]) |
                           ({HSYM_W{w_en[2]}} & a_hb[2]) |
                           ({HSYM_W{w_en[3]}} & a_hb[3]);
    s3_aat_pred.blk_hist = aat_s3_q.valid ? alt_bh : '0;
  end

endmodule
`default_nettype wire
