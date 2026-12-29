// Ref: front-end/BPU/BpuSc.h  struct CompactSc (sc7: 1x 512x72 + 6x 256x64 1RW = 7 macros, RMW Q=4, no BlkLHT0/H)
`default_nettype none

// Compact Statistical Corrector (7 pure 1-bank 1RW macros, Predict-Always-Wins, sc7 single-threshold):
//   - u_bias:   1 x sm12_hsrf_512x72_wm (512 x 60b, MASK_W=12: fused 3x4w x 5b Bias/BiasSK/BiasBK)
//   - u_feat:   5 x sm12_hsrf_256x64_wm (256 x 40b, MASK_W=8: 2 cols/row x 4 slots x 5b for G0,G1,G2,C0,I0)
//   - u_bw0:    1 x sm12_hsrf_256x64_wm (256 x 40b, MASK_W=8: 2 ways(tp) x 4 slots x 5b, addr[0] parity init trick)
//   - S1: Level-1 3:2 CSA (fv[0..2]) + 6b sum (fv[3]+fv[4]) + 16x 3-bias (+4 folded) + S1->S2 signed half-thresholds
//   - S2: Pure-FF 2-level CSA -> carry-save (ps0_s/c, ps1_s/c) & pure-FF s2_{neg,pos}_th*_q
//   - Train: 4-entry bounded RMW queue stealing idle S0 cycles (Write > Read), dynamic upd_th & pupd_th[128]
module bpu_sc import ttg_cfg_pkg::*; import bpu_pkg::*; import bpu_stage_pkg::*; import bpu_types_pkg::*;
  import ttg_sram_pkg::*; (
  input  logic                     clk,
  input  logic                     rst_n,
  input  logic [SRAM_SWEEP_AW-1:0] rst_sw_addr,
`ifdef VERILATOR
  input  sram_cfg_t                sram_cfg = DEFAULT_SRAM_CFG,
`else
  input  sram_cfg_t                sram_cfg,
`endif
  // S0 synchronous 1RW read launch (Predict-Always-Wins)
  input  logic                     s0_late_rd,
  input  logic [XLEN_BITS-1:0]     s0_base,
  input  logic [3:0]               s0_sc_f0,
  input  sc_fh_t                   s0_sc_fh,
  input  sc_scalar_ck_t            s0_sc_ck,
  // S1 -> S2 pure-FF partial sums & dynamic threshold view
  input  logic                     s1_valid,
  input  logic [XLEN_BITS-1:0]     s1_base,
  input  logic [XLEN_BITS-1:0]     s2_base,
  output sc_s2_pre_t               s2_sc_pre_o,
  output logic [7:0]               s2_neg_th_h_o,
  output logic [7:0]               s2_pos_th_h_o,
  output logic [7:0]               s2_neg_th2_h_o,
  output logic [6:0]               s2_pos_th2_h_o,
  // T1 pre-filtered commit update enqueue into RMW Q=4
  input  sc_upd_req_t              upd_req_i
);

  localparam int Q_PW = $clog2(SC_RMW_Q_N);
  localparam int Q_CW = $clog2(SC_RMW_Q_N + 1);

  // Constant INIT_VALs matching BpuSc.h::init() bit-for-bit:
  //   bias[0..3]   = {-16, +15, -1, 0}  -> {5'h00, 5'h1f, 5'h0f, 5'h10}
  //   biasSK[0..3] = { -4,  +3,-16,+15} -> {5'h0f, 5'h10, 5'h03, 5'h1c}
  //   biasBK[0..3] = { -8,  +7, -1, 0}  -> {5'h00, 5'h1f, 5'h07, 5'h18}
  localparam logic [59:0] BIAS_INIT = {
    5'h00, 5'h1f, 5'h07, 5'h18,
    5'h0f, 5'h10, 5'h03, 5'h1c,
    5'h00, 5'h1f, 5'h0f, 5'h10
  };
  // Feature tables (2 cols/row): col 1 (odd j) = 0, col 0 (even j) = -1
  localparam logic [39:0] FEAT_INIT = { {4{5'h00}}, {4{5'h1f}} };

  typedef struct packed {
    logic [FTB_SLOT_W-1:0]           slot;
    logic                            tage_pred;
    logic [SC_TBL_N-1:0]             wr_mask;
    sc_ix_t                          ix;
    logic [2:0][1:0]                 bway;
    logic signed [SC_TBL_N-1:0][4:0] new_val;
  } sc_wb_t;

  typedef struct packed {
    logic [7:0] neg_h;   // 9-bit -th_h  = {1'b1, neg_h}    (th_h  in [2,159])
    logic [7:0] pos_h;   // 9-bit +th_h  = {1'b0, pos_h}    (th_h  in [2,159])
    logic [7:0] neg_2h;  // 9-bit -th2_h = {1'b1, neg_2h}   (th2_h in [1,79])
    logic [6:0] pos_2h;  // 9-bit +th2_h = {2'b00, pos_2h}  (th2_h in [1,79])
  } sc_th_t;

  // Reset value: upd_th_q=128 (hi=16), pupd=0 -> th=16 -> th_h=8, th2_h=4
  localparam sc_th_t SC_TH_INIT = '{neg_h: 8'hF8, pos_h: 8'h08, neg_2h: 8'hFC, pos_2h: 7'h04};

  // ---- Pipeline, scalar threshold & RMW queue registers ----
  logic                            s1_rd_v_q;
  logic [4:0]                      s1_col_q;
  logic                            s1_bw_odd_q;
  logic [6:0]                      s1_iupd_q;
  logic signed [6:0]               s1_pupd_q;
  logic                            s1_byp_q;
  logic signed [6:0]               s1_byp_val_q;
  logic                            s2_cs_v_q;
  // P1-7: compact 5b/slot CSA regs (p1a[4:0] sign-extends to [8:5]; q1a[5:1] sign-extends to [8:6] with bit 0 = 0)
  logic [FTB_SLOTS-1:0][4:0]       s1_p1a_d, s1_q1a_d;
  logic [FTB_SLOTS-1:0][4:0]       s2_p1a_q, s2_q1a_q;
  logic signed [FTB_SLOTS-1:0][5:0] s1_f34_d, s2_f34_q;
  logic [39:0]                     s1_bw_d, s2_bw_q;
  logic [SC_REACH_N-1:0][4:0]      s1_b_s_d, s1_b_c_d, s2_b_s_q, s2_b_c_q;
  sc_th_t                          s2_th_q, s2_th_d;
  sc_s2_pre_t                      s2_pre_c;

  logic [10:0]                     upd_th_q, upd_th_d;
  logic signed [SC_UPD_N-1:0][6:0] pupd_th_q, pupd_th_d;

  sc_upd_req_t [SC_RMW_Q_N-1:0]    rmw_q, rmw_q_d;
  logic [Q_PW-1:0]                 rmw_h_q, rmw_h_d;
  logic [Q_CW-1:0]                 rmw_n_q, rmw_n_d;
  logic                            rmw_rd_v_q, rmw_rd_v_d;
  sc_upd_req_t                     rmw_rd_req_q, rmw_rd_req_d;
  logic signed [6:0]               rmw_rd_pupd_q, rmw_rd_pupd_d;
  logic                            rmw_cmp_v_q, rmw_cmp_v_d;
  sc_upd_req_t                     rmw_cmp_req_q, rmw_cmp_req_d;
  logic signed [SC_TBL_N-1:0][4:0] rmw_cmp_wt_q, rmw_cmp_wt_d;
  logic [5:0]                      rmw_cmp_s2a_q, rmw_cmp_s2a_d;
  logic [4:0]                      rmw_cmp_c2a_q, rmw_cmp_c2a_d; // bits [5:1]
  logic [5:0]                      rmw_cmp_s2b_q, rmw_cmp_s2b_d;
  logic [4:0]                      rmw_cmp_c2b_q, rmw_cmp_c2b_d; // bits [6:2]
  logic signed [6:0]               rmw_cmp_pupd_q, rmw_cmp_pupd_d;
  logic [9:0]                      rmw_k_th_q, rmw_k_th_d;
  logic                            rmw_wb_v_q, rmw_wb_v_d;
  sc_wb_t                          rmw_wb_q, rmw_wb_d;

  // ---- Pure helper functions ----
  function automatic logic [8:0] sext5_to_9(input logic signed [4:0] x);
    return {{4{x[4]}}, x};
  endfunction

  function automatic logic [5:0] sext5_to_6(input logic signed [4:0] x);
    return {x[4], x};
  endfunction

  function automatic void csa32_9(
    input  logic [8:0] a,
    input  logic [8:0] b,
    input  logic [8:0] c,
    output logic [8:0] s,
    output logic [8:0] cry
  );
    s   = a ^ b ^ c;
    cry = {((a[7:0] & b[7:0]) | (b[7:0] & c[7:0]) | (a[7:0] & c[7:0])), 1'b0};
  endfunction

  // 9-bit sign-bit of (fs + fc) with explicit 3-level Kogge-Stone carry tree
  function automatic logic add_sign9(input logic [8:0] fs, input logic [8:0] fc);
    logic [7:0] g0;
    logic [7:1] p0;
    logic       g1_7, g1_5, g1_3, g1_1, p1_7, p1_5, p1_3, g2_7, g2_3, p2_7, c8;
    g0   = fs[7:0] & fc[7:0];
    p0   = fs[7:1] | fc[7:1];
    g1_7 = g0[7] | (p0[7] & g0[6]);
    g1_5 = g0[5] | (p0[5] & g0[4]);
    g1_3 = g0[3] | (p0[3] & g0[2]);
    g1_1 = g0[1] | (p0[1] & g0[0]);
    p1_7 = p0[7] & p0[6];
    p1_5 = p0[5] & p0[4];
    p1_3 = p0[3] & p0[2];
    g2_7 = g1_7  | (p1_7  & g1_5);
    g2_3 = g1_3  | (p1_3  & g1_1);
    p2_7 = p1_7  & p1_5;
    c8   = g2_7  | (p2_7  & g2_3);
    return fs[8] ^ fc[8] ^ c8;
  endfunction

  // 10-bit sign-bit of (fs + fc) with explicit 4-level Kogge-Stone carry tree
  function automatic logic add_sign10(input logic [9:0] fs, input logic [9:0] fc);
    logic [8:0] g0;
    logic [8:1] p0;
    logic       g1_8, g1_6, g1_4, g1_2, p1_8, p1_6, p1_4, p1_2;
    logic       g2_8, g2_4, p2_8, p2_4, g3_8, p3_8, c9;
    g0   = fs[8:0] & fc[8:0];
    p0   = fs[8:1] | fc[8:1];
    g1_8 = g0[8] | (p0[8] & g0[7]);
    g1_6 = g0[6] | (p0[6] & g0[5]);
    g1_4 = g0[4] | (p0[4] & g0[3]);
    g1_2 = g0[2] | (p0[2] & g0[1]);
    p1_8 = p0[8] & p0[7];
    p1_6 = p0[6] & p0[5];
    p1_4 = p0[4] & p0[3];
    p1_2 = p0[2] & p0[1];
    g2_8 = g1_8  | (p1_8  & g1_6);
    g2_4 = g1_4  | (p1_4  & g1_2);
    p2_8 = p1_8  & p1_6;
    p2_4 = p1_4  & p1_2;
    g3_8 = g2_8  | (p2_8  & g2_4);
    p3_8 = p2_8  & p2_4;
    c9   = g3_8  | (p3_8  & g0[0]);
    return fs[9] ^ fc[9] ^ c9;
  endfunction

  // Explicit 3-level Kogge-Stone 6-bit adder (for S1 fv[3] + fv[4] after u_feat SRAM Q)
  function automatic logic [5:0] ks_add6(input logic [5:0] a, input logic [5:0] b);
    logic [5:0] p0_s, c;
    logic [4:0] g0, p0_c, g1, g2;
    logic [4:2] p1;
    logic       p2_4;
    p0_s  = a ^ b;
    p0_c  = a[4:0] | b[4:0];
    g0    = a[4:0] & b[4:0];
    g1[0] = g0[0];
    for (int i = 1; i < 5; i++) g1[i] = g0[i] | (p0_c[i] & g0[i - 1]);
    for (int i = 2; i < 5; i++) p1[i] = p0_c[i] & p0_c[i - 1];
    g2[0] = g1[0];
    g2[1] = g1[1];
    for (int i = 2; i < 5; i++) g2[i] = g1[i] | (p1[i] & g1[i - 2]);
    p2_4 = p1[4] & p1[2];
    c[0] = 1'b0;
    c[1] = g2[0];
    c[2] = g2[1];
    c[3] = g2[2];
    c[4] = g2[3];
    c[5] = g2[4] | (p2_4 & g2[0]);
    return p0_s ^ c;
  endfunction

  // Fast 2-stage 1-hot 16x8 128-to-1 MUX (let ABC map 16-way OR to AOI/OAI4 trees -> minimal depth)
  function automatic logic signed [6:0] mux128_7(
    input logic signed [SC_UPD_N-1:0][6:0] arr,
    input logic [6:0]                      idx
  );
    logic [15:0]     oh_lo;
    logic [7:0]      oh_hi;
    logic [7:0][6:0] g_val;
    logic [6:0]      res;
    oh_lo = 16'd1 << idx[3:0];
    oh_hi = 8'd1  << idx[6:4];
    for (int g = 0; g < 8; g++) begin
      logic [6:0] acc;
      acc = '0;
      for (int j = 0; j < 16; j++)
        acc |= {7{oh_lo[j]}} & arr[{3'(g), 4'(j)}];
      g_val[g] = acc;
    end
    res = '0;
    for (int g = 0; g < 8; g++)
      res |= {7{oh_hi[g]}} & g_val[g];
    return $signed(res);
  endfunction

  // S2 half of Baugh-Wooley (b0 + b1 + b2 + 4): 4-bit 2-level CLA from S1 carry-save (s[4:0], c_hi[4:0])
  function automatic logic signed [6:0] b7_cla_p4(
    input logic [4:0] s,
    input logic [4:0] c_hi
  );
    logic [5:2] fs, fc, g, p;
    logic [5:3] q;
    logic       g32, g54, q54, c3, c4, c5, c6;
    logic [6:0] res;
    res[0] = s[0];
    res[1] = s[1] ^ c_hi[0];
    fc[2]  = s[1] & c_hi[0];
    fs[2]  = ~(s[2] ^ c_hi[1]);
    fc[3]  = s[2] | c_hi[1];
    fs[3]  = s[3] ^ c_hi[2];
    fc[4]  = s[3] & c_hi[2];
    fs[4]  = ~(s[4] ^ c_hi[3]);
    fc[5]  = s[4] | c_hi[3];
    fs[5]  = c_hi[4];
    g      = fs & fc;
    p      = fs ^ fc;
    q      = fs[5:3] | fc[5:3];
    g32    = g[3] | (q[3] & g[2]);
    g54    = g[5] | (q[5] & g[4]);
    q54    = q[5] & q[4];
    c3     = g[2];
    c4     = g32;
    c5     = g[4] | (q[4] & g32);
    c6     = g54  | (q54  & g32);
    res[2] = p[2];
    res[3] = p[3] ^ c3;
    res[4] = p[4] ^ c4;
    res[5] = p[5] ^ c5;
    res[6] = ~c6;
    return $signed(res);
  endfunction

  // Explicit 4-level Kogge-Stone 10-bit adder (OR propagate on carry tree for lower depth)
  function automatic logic [9:0] ks_add10(input logic [9:0] a, input logic [9:0] b);
    logic [9:0] p0_s, c;
    logic [8:0] g0, g1, g2, g3, p0_c;
    logic [8:2] p1;
    logic [8:4] p2;
    logic       p3_8;
    p0_s  = a ^ b;
    p0_c  = a[8:0] | b[8:0];
    g0    = a[8:0] & b[8:0];
    g1[0] = g0[0];
    for (int i = 1; i < 9; i++) g1[i] = g0[i] | (p0_c[i] & g0[i - 1]);
    for (int i = 2; i < 9; i++) p1[i] = p0_c[i] & p0_c[i - 1];
    for (int i = 0; i < 2; i++) g2[i] = g1[i];
    for (int i = 2; i < 9; i++) g2[i] = g1[i] | (p1[i] & g1[i - 2]);
    for (int i = 4; i < 9; i++) p2[i] = p1[i] & p1[i - 2];
    for (int i = 0; i < 4; i++) g3[i] = g2[i];
    for (int i = 4; i < 9; i++) g3[i] = g2[i] | (p2[i] & g2[i - 4]);
    p3_8 = p2[8] & p2[4];
    c[0] = 1'b0;
    for (int i = 1; i < 9; i++) c[i] = g3[i - 1];
    c[9] = g3[8] | (p3_8 & g3[0]);
    return p0_s ^ c;
  endfunction

  // Explicit 4-level Kogge-Stone 11-bit adder (for exact (-279 - th) >>> 1 in Latch stage)
  function automatic logic [10:0] ks_add11(input logic [10:0] a, input logic [10:0] b);
    logic [10:0] p0_s, c;
    logic [9:0]  g0, g1, g2, g3, p0_c;
    logic [9:2]  p1;
    logic [9:4]  p2;
    logic [9:8]  p3;
    p0_s  = a ^ b;
    p0_c  = a[9:0] | b[9:0];
    g0    = a[9:0] & b[9:0];
    g1[0] = g0[0];
    for (int i = 1; i < 10; i++) g1[i] = g0[i] | (p0_c[i] & g0[i - 1]);
    for (int i = 2; i < 10; i++) p1[i] = p0_c[i] & p0_c[i - 1];
    for (int i = 0; i < 2;  i++) g2[i] = g1[i];
    for (int i = 2; i < 10; i++) g2[i] = g1[i] | (p1[i] & g1[i - 2]);
    for (int i = 4; i < 10; i++) p2[i] = p1[i] & p1[i - 2];
    for (int i = 0; i < 4;  i++) g3[i] = g2[i];
    for (int i = 4; i < 10; i++) g3[i] = g2[i] | (p2[i] & g2[i - 4]);
    for (int i = 8; i < 10; i++) p3[i] = p2[i] & p2[i - 4];
    c[0]  = 1'b0;
    for (int i = 1; i < 9;  i++) c[i]  = g3[i - 1];
    c[9]  = g3[8] | (p3[8] & g3[0]);
    c[10] = g3[9] | (p3[9] & g3[1]);
    return p0_s ^ c;
  endfunction

  // Explicit 4-level Kogge-Stone 10-bit adder with 3:2 CSA pre-stage (eliminates serial pre-adder!)
  function automatic logic [9:0] csa_ks_add10(input logic [9:0] a, input logic [9:0] b, input logic [9:0] k);
    logic [9:0] fs, fc;
    fs = a ^ b ^ k;
    fc = {((a[8:0] & b[8:0]) | (b[8:0] & k[8:0]) | (a[8:0] & k[8:0])), 1'b0};
    return ks_add10(fs, fc);
  endfunction

  // Explicit 4-level Kogge-Stone 11-bit adder with 3:2 CSA pre-stage
  function automatic logic [10:0] csa_ks_add11(input logic [10:0] a, input logic [10:0] b, input logic [10:0] k);
    logic [10:0] fs, fc;
    fs = a ^ b ^ k;
    fc = {((a[9:0] & b[9:0]) | (b[9:0] & k[9:0]) | (a[9:0] & k[9:0])), 1'b0};
    return ks_add11(fs, fc);
  endfunction

  // 10-bit sign bit of (a + b + k) via 3:2 CSA + 4-level Kogge-Stone
  function automatic logic csa_add_neg10(input logic [9:0] a, input logic [9:0] b, input logic [9:0] k);
    logic [9:0] fs, fc;
    fs = a ^ b ^ k;
    fc = {((a[8:0] & b[8:0]) | (b[8:0] & k[8:0]) | (a[8:0] & k[8:0])), 1'b0};
    return add_sign10(fs, fc);
  endfunction

  // Single-adder exact collapse for sc7 9-term SC with constant offset delta in {-1, 0, +1} folded via CSA:
  //   th = max(4, upd_hi + pupd + delta)
  //   pos_h  =  (th >> 1), neg_h  = -(th >> 1) = (-th + 1) >>> 1
  //   pos_2h =  (th >> 2), neg_2h = -(th >> 2) = (-th + 3) >>> 2
  function automatic sc_th_t calc_th_k(
    input logic [7:0]        upd_hi,
    input logic signed [6:0] pupd,
    input logic [9:0]        k_pos,
    input logic [9:0]        k_neg1,
    input logic [9:0]        k_neg3,
    input logic [9:0]        k_clamp
  );
    sc_th_t            r;
    logic [9:0]        a, b, na, nb;
    /* verilator lint_off UNUSEDSIGNAL */
    logic [9:0]        pos_x, neg_x1, neg_x3;
    /* verilator lint_on UNUSEDSIGNAL */
    logic              clamp4;
    a      = {2'b00, upd_hi};
    b      = {{3{pupd[6]}}, pupd};
    na     = {2'b11, ~upd_hi};
    nb     = {{3{~pupd[6]}}, ~pupd};
    pos_x  = csa_ks_add10(a,  b,  k_pos);
    neg_x1 = csa_ks_add10(na, nb, k_neg1);
    neg_x3 = csa_ks_add10(na, nb, k_neg3);
    clamp4 = !csa_add_neg10(na, nb, k_clamp);
    r.pos_h  = clamp4 ? 8'h02 : pos_x[8:1];
    r.pos_2h = clamp4 ? 7'h01 : pos_x[8:2];
    r.neg_h  = clamp4 ? 8'hFE : neg_x1[8:1];
    r.neg_2h = clamp4 ? 8'hFF : neg_x3[9:2];
    return r;
  endfunction

  function automatic sc_th_t calc_th(input logic [7:0] upd_hi, input logic signed [6:0] pupd);
    return calc_th_k(upd_hi, pupd, 10'd0, 10'd3, 10'd5, 10'd6);
  endfunction

  function automatic logic signed [BPU_SC_CTR_BITS-1:0] sat5_upd(
    input logic signed [BPU_SC_CTR_BITS-1:0] v,
    input logic                              up
  );
    if (up) return (v == 5'sd15)  ? 5'sd15  : (v + 5'sd1);
    else    return (v == -5'sd16) ? -5'sd16 : (v - 5'sd1);
  endfunction

  function automatic logic signed [6:0] sat7_upd(input logic signed [6:0] v, input logic up);
    if (up) return (v == 7'sd63)  ? 7'sd63  : (v + 7'sd1);
    else    return (v == -7'sd64) ? -7'sd64 : (v - 7'sd1);
  endfunction

  // ---- S0 read index ----
  /* verilator lint_off UNUSEDSIGNAL */
  sc_ix_t s0_ix;
  /* verilator lint_on UNUSEDSIGNAL */
  assign s0_ix = make_sc_index(32'(s0_base >> SLOT_SHIFT), s0_sc_f0, s0_sc_fh, s0_sc_ck);

  // ---- SRAM outputs (declared early for RMW compute stage) ----
  logic [59:0] bias_rdata;
  logic [39:0] feat_rdata [5];
  logic [39:0] bw0_rdata;

  // ---- RMW Latch Stage: SRAM Q -> 1-hot 4:1/8:1 mux + 2-level unsigned 9->4 CSA + pure-FF RMW threshold ----
  logic signed [SC_TBL_N-1:0][4:0] rd_wt_mux;
  logic [5:0]                      rd_s2a, rd_s2b;
  logic [4:0]                      rd_c2a, rd_c2b;
  logic [9:0]                      rd_k_th;

  always_comb begin
    logic [9:0]        a10, b10, na10, nb10;
    logic [10:0]       na11, nb11;
    /* verilator lint_off UNUSEDSIGNAL */
    logic [10:0]       kp11;
    logic [9:0]        kn10;
    /* verilator lint_on UNUSEDSIGNAL */
    logic [9:0]        ku_th_p, ku_th_n;
    logic              clamp4;
    logic [8:0][4:0]   u;
    logic [3:0]        b_oh0, b_oh1, b_oh2;
    logic [7:0]        bw0_oh;
    logic [4:0]        s1a, c1a, s1b, c1b, s1c, c1c;
    logic [5:0]        a2a, b2a, c2a_in, a2b, b2b, c2b_in;

    // Pure-FF inputs only (rmw_rd_pupd_q pre-read on Cycle T0 sram_do_rmw_rd when rmw_cmp_v_q==0!)
    //   ku_th_p = 4 - (th >> 1) - 144 = (-279 - th) >>> 1 = (na11 + nb11 - 277) >>> 1
    //   ku_th_n = 4 + (th >> 1) - 144 = (th - 280) >>> 1
    a10     = {2'b00, upd_th_q[10:3]};
    b10     = {{3{rmw_rd_pupd_q[6]}}, rmw_rd_pupd_q};
    na10    = {2'b11, ~upd_th_q[10:3]};
    nb10    = {{3{~rmw_rd_pupd_q[6]}}, ~rmw_rd_pupd_q};
    na11    = {3'b111, ~upd_th_q[10:3]};
    nb11    = {{4{~rmw_rd_pupd_q[6]}}, ~rmw_rd_pupd_q};
    kp11    = csa_ks_add11(na11, nb11, 11'h6EB);
    kn10    = csa_ks_add10(a10,  b10,  10'h2E8);
    clamp4  = !csa_add_neg10(na10, nb10, 10'd6);
    ku_th_p = clamp4 ? 10'h372 : kp11[10:1];
    ku_th_n = clamp4 ? 10'h376 : {kn10[9], kn10[9:1]};
    rd_k_th = rmw_rd_req_q.real_dir ? ku_th_p : ku_th_n;

    // t=0 pre-decoded 1-hot selects -> only 2-level NAND2+NAND4 after u_bias Q (0.39ns)!
    b_oh0 = 4'd1 << rmw_rd_req_q.bway[0];
    b_oh1 = 4'd1 << rmw_rd_req_q.bway[1];
    b_oh2 = 4'd1 << rmw_rd_req_q.bway[2];
    rd_wt_mux = '0;
    rd_wt_mux[0] = $signed(({5{b_oh0[0]}} & bias_rdata[4:0])   | ({5{b_oh0[1]}} & bias_rdata[9:5])   |
                           ({5{b_oh0[2]}} & bias_rdata[14:10]) | ({5{b_oh0[3]}} & bias_rdata[19:15]));
    rd_wt_mux[1] = $signed(({5{b_oh1[0]}} & bias_rdata[24:20]) | ({5{b_oh1[1]}} & bias_rdata[29:25]) |
                           ({5{b_oh1[2]}} & bias_rdata[34:30]) | ({5{b_oh1[3]}} & bias_rdata[39:35]));
    rd_wt_mux[2] = $signed(({5{b_oh2[0]}} & bias_rdata[44:40]) | ({5{b_oh2[1]}} & bias_rdata[49:45]) |
                           ({5{b_oh2[2]}} & bias_rdata[54:50]) | ({5{b_oh2[3]}} & bias_rdata[59:55]));
    for (int f = 0; f < 5; f++) begin
      logic [7:0] f_oh;
      logic [4:0] f_lo, f_hi, fval;
      f_oh = 8'd1 << {rmw_rd_req_q.ix.feat[f][0], rmw_rd_req_q.slot};
      f_lo = ({5{f_oh[0]}} & feat_rdata[f][4:0])   | ({5{f_oh[1]}} & feat_rdata[f][9:5])   |
             ({5{f_oh[2]}} & feat_rdata[f][14:10]) | ({5{f_oh[3]}} & feat_rdata[f][19:15]);
      f_hi = ({5{f_oh[4]}} & feat_rdata[f][24:20]) | ({5{f_oh[5]}} & feat_rdata[f][29:25]) |
             ({5{f_oh[6]}} & feat_rdata[f][34:30]) | ({5{f_oh[7]}} & feat_rdata[f][39:35]);
      fval = f_lo | f_hi;
      if (f < 4) rd_wt_mux[f + 3] = $signed(fval);
      else       rd_wt_mux[8]     = $signed(fval);
    end
    begin
      logic [4:0] bw_lo, bw_hi, bval;
      bw0_oh = 8'd1 << {rmw_rd_req_q.tage_pred, rmw_rd_req_q.slot};
      bw_lo  = ({5{bw0_oh[0]}} & bw0_rdata[4:0])   | ({5{bw0_oh[1]}} & bw0_rdata[9:5])   |
               ({5{bw0_oh[2]}} & bw0_rdata[14:10]) | ({5{bw0_oh[3]}} & bw0_rdata[19:15]);
      bw_hi  = ({5{bw0_oh[4]}} & bw0_rdata[24:20]) | ({5{bw0_oh[5]}} & bw0_rdata[29:25]) |
               ({5{bw0_oh[6]}} & bw0_rdata[34:30]) | ({5{bw0_oh[7]}} & bw0_rdata[39:35]);
      bval   = bw_lo | bw_hi;
      rd_wt_mux[7] = $signed(rmw_rd_req_q.ix.bw0[0] ? bval : ~bval);
    end

    // Baugh-Wooley unsigned conversion u[t] = {~w[t][4], w[t][3:0]} in [0,31]: sum9 = sum(u) - 144
    // Balanced 2-level 3:2 CSA in Latch stage (9 -> 4, 22 FFs): balances Latch (~0.60ns) vs Compute (~0.60ns)!
    for (int t = 0; t < 9; t++) u[t] = {~rd_wt_mux[t][4], rd_wt_mux[t][3:0]};
    s1a    = u[3] ^ u[4] ^ u[5];
    c1a    = (u[3] & u[4]) | (u[4] & u[5]) | (u[3] & u[5]);
    s1b    = u[6] ^ u[8] ^ u[0];
    c1b    = (u[6] & u[8]) | (u[8] & u[0]) | (u[6] & u[0]);
    s1c    = u[1] ^ u[2] ^ u[7];
    c1c    = (u[1] & u[2]) | (u[2] & u[7]) | (u[1] & u[7]);
    a2a    = {1'b0, s1a};
    b2a    = {c1a, 1'b0};
    c2a_in = {1'b0, s1b};
    rd_s2a = a2a ^ b2a ^ c2a_in;
    rd_c2a = (a2a[4:0] & b2a[4:0]) | (b2a[4:0] & c2a_in[4:0]) | (a2a[4:0] & c2a_in[4:0]);
    a2b    = {c1b, 1'b0};
    b2b    = {1'b0, s1c};
    c2b_in = {c1c, 1'b0};
    rd_s2b = a2b ^ b2b ^ c2b_in;
    rd_c2b = (a2b[5:1] & b2b[5:1]) | (b2b[5:1] & c2b_in[5:1]) | (a2b[5:1] & c2b_in[5:1]);
  end

  // ---- RMW Compute Stage A: 100% Pure-FF Precomputation from rmw_cmp_req_q & rmw_cmp_pupd_q ----
  logic [6:0]        wp_iupd;
  logic signed [6:0] pupd_inc_ff, pupd_dec_ff;
  logic [10:0]       upd_th_inc_ff, upd_th_dec_ff;
  logic [127:0]      wp_pupd_en_ff;

  always_comb begin
    logic inc_en, dec_en;
    wp_iupd     = rmw_cmp_req_q.ix.brow[6:0];
    pupd_inc_ff = sat7_upd(rmw_cmp_pupd_q, 1'b1);
    pupd_dec_ff = sat7_upd(rmw_cmp_pupd_q, 1'b0);

    // Explicit parallel-prefix inc11/dec11 (prevents Yosys alumacc from merging +/-1 behind late wp_sc_wrong!)
    inc_en           = !(&upd_th_q);
    dec_en           = |upd_th_q;
    upd_th_inc_ff[0] = upd_th_q[0] ^ inc_en;
    upd_th_dec_ff[0] = upd_th_q[0] ^ dec_en;
    for (int i = 1; i < 11; i++) begin
      logic all1, all0;
      all1 = 1'b1;
      all0 = 1'b1;
      for (int j = 0; j < i; j++) begin
        all1 = all1 &&  upd_th_q[j];
        all0 = all0 && !upd_th_q[j];
      end
      upd_th_inc_ff[i] = upd_th_q[i] ^ (inc_en && all1);
      upd_th_dec_ff[i] = upd_th_q[i] ^ (dec_en && all0);
    end

    wp_pupd_en_ff = 128'd0;
    if (rmw_cmp_v_q) wp_pupd_en_ff[wp_iupd] = 1'b1;
  end

  // ---- RMW Compute Stage B: Parallel (3:2 CSA || p_x3k) -> 4:2 Compressor -> 2 Parallel KS Sign Trees ----
  logic   wp_do_cmp, wp_do_tbl, wp_sc_wrong, wp_any_can_upd;
  sc_wb_t wp_wb;

  always_comb begin
    logic [5:0] x0, x1, x2, ta;
    logic [6:0] tb, x3, p_ab;
    logic [7:0] cout_abx;
    logic [8:0] p_x3k9, p4_9, fs9, fc9;
    logic [9:0] p_x3k10, p4_10, fs10, fc10;
    logic       sc_neg, k_th_neg;

    wp_do_cmp       = rmw_cmp_v_q;
    wp_wb           = '0;
    wp_wb.slot      = rmw_cmp_req_q.slot;
    wp_wb.tage_pred = rmw_cmp_req_q.tage_pred;
    wp_wb.ix        = rmw_cmp_req_q.ix;
    wp_wb.bway      = rmw_cmp_req_q.bway;

    // Parallel Stage 1: 6-bit 3:2 CSA on (s2a, c2a, s2b) || x3 ^ k
    x0       = rmw_cmp_s2a_q;
    x1       = {rmw_cmp_c2a_q, 1'b0};
    x2       = rmw_cmp_s2b_q;
    x3       = {rmw_cmp_c2b_q, 2'b00};
    ta       = x0 ^ x1 ^ x2;
    tb       = {((x0 & x1) | (x1 & x2) | (x0 & x2)), 1'b0};
    p_ab     = {1'b0, ta} ^ tb;
    cout_abx = {((({1'b0, ta} & tb) | (tb & x3) | ({1'b0, ta} & x3))), 1'b0};

    // Parallel Stage 2: 4:2 compressor on (ta, tb, x3, k) + 3/4-level KS sign tree
    p_x3k9   = {2'b00, x3} ^ 9'h174;
    p4_9     = {2'b00, p_ab} ^ p_x3k9;
    fs9      = p4_9 ^ {1'b0, cout_abx};
    fc9      = {((p4_9[7:0] & cout_abx) | (~p4_9[7:0] & 8'h74)), 1'b0};
    sc_neg   = add_sign9(fs9, fc9);

    p_x3k10  = {3'b000, x3} ^ rmw_k_th_q;
    p4_10    = {3'b000, p_ab} ^ p_x3k10;
    fs10     = p4_10 ^ {2'b00, cout_abx};
    fc10     = {((p4_10[8:0] & {1'b0, cout_abx}) | (~p4_10[8:0] & rmw_k_th_q[8:0])), 1'b0};
    k_th_neg = add_sign10(fs10, fc10);

    wp_sc_wrong = !(sc_neg ^ rmw_cmp_req_q.real_dir);
    wp_do_tbl   = rmw_cmp_req_q.real_dir ? k_th_neg : !k_th_neg;

    // t=0 parallel sat5_upd & can_upd (ZERO dependency on wp_do_tbl! Only 1-bit rmw_wb_v_d depends on wp_do_tbl!)
    for (int t = 0; t < SC_TBL_N; t++) begin
      wp_wb.new_val[t] = sat5_upd(rmw_cmp_wt_q[t], rmw_cmp_req_q.real_dir);
      wp_wb.wr_mask[t] = rmw_cmp_req_q.real_dir ? (rmw_cmp_wt_q[t] != 5'sd15) : (rmw_cmp_wt_q[t] != -5'sd16);
    end
    wp_any_can_upd = |wp_wb.wr_mask;
  end

  // ---- RMW Step 2 & 3: Pure-FF Idle S0 1RW arbitration (Write > Read) BEFORE Compute latches rmw_wb_q ----
  logic              sram_do_wr, sram_do_rmw_rd;
  sc_wb_t            wr_act;
  /* verilator lint_off UNUSEDSIGNAL */
  sc_upd_req_t       rmw_rd_act;
  /* verilator lint_on UNUSEDSIGNAL */
  logic signed [6:0] wp_pupd_new;

  always_comb begin
    logic                            wb_v_nxt, cmp_v_nxt, rd_v_nxt;
    sc_wb_t                          wb_nxt;
    sc_upd_req_t                     cmp_req_nxt, rd_req_nxt;
    logic signed [SC_TBL_N-1:0][4:0] cmp_wt_nxt;
    logic [Q_PW-1:0]                 h_mid;
    logic [Q_CW-1:0]                 n_mid;
    logic                            wp_do_upd;
    logic [10:0]                     upd_th_new;

    // Scalar updates from pure-FF Compute stage (pre-select 7b wp_pupd_new / 11b upd_th_new before 128-way fanout)
    wp_do_upd   = wp_do_cmp && wp_do_tbl;
    wp_pupd_new = wp_sc_wrong ? pupd_inc_ff   : pupd_dec_ff;
    upd_th_new  = wp_sc_wrong ? upd_th_inc_ff : upd_th_dec_ff;
    upd_th_d    = wp_do_upd ? upd_th_new : upd_th_q;
    pupd_th_d   = pupd_th_q;
    for (int i = 0; i < 128; i++) begin
      if (wp_pupd_en_ff[i] && wp_do_tbl)
        pupd_th_d[i] = wp_pupd_new;
    end

    // Step 2 (PURE-FF SRAM port arbitration — ZERO dependency on SRAM Q!)
    sram_do_wr     = 1'b0;
    sram_do_rmw_rd = 1'b0;
    wr_act         = rmw_wb_q;
    rmw_rd_act     = rmw_q[rmw_h_q];
    wb_v_nxt       = rmw_wb_v_q;
    wb_nxt         = rmw_wb_q;
    cmp_v_nxt      = rmw_cmp_v_q;
    cmp_req_nxt    = rmw_cmp_req_q;
    cmp_wt_nxt     = rmw_cmp_wt_q;
    rd_v_nxt       = rmw_rd_v_q;
    rd_req_nxt     = rmw_rd_req_q;
    rmw_rd_pupd_d  = rmw_rd_pupd_q;
    h_mid          = rmw_h_q;
    n_mid          = rmw_n_q;
    rmw_q_d        = rmw_q;

    if (!s0_late_rd) begin
      if (rmw_wb_v_q) begin
        sram_do_wr = 1'b1;
        wb_v_nxt   = 1'b0;
      end else if (!rmw_cmp_v_q && !rmw_rd_v_q && (rmw_n_q != '0)) begin
        sram_do_rmw_rd = 1'b1;
        rd_v_nxt       = 1'b1;
        rd_req_nxt     = rmw_q[rmw_h_q];
        // Pre-read pupd_th_q on Cycle T0 (rmw_cmp_v_q==0 => pupd_th_q frozen; zero 128:1 mux in Latch stage!)
        rmw_rd_pupd_d  = mux128_7(pupd_th_q, rmw_q[rmw_h_q].ix.brow[6:0]);
        h_mid          = rmw_h_q + Q_PW'(1);
        n_mid          = rmw_n_q - Q_CW'(1);
      end
    end

    // Step 3: Latch stage (SRAM Q -> 45b rmw_cmp_wt_q + 22b pre-compressed 9->4 CSA + 10b rmw_k_th_q)
    rmw_cmp_s2a_d  = rmw_cmp_s2a_q;
    rmw_cmp_c2a_d  = rmw_cmp_c2a_q;
    rmw_cmp_s2b_d  = rmw_cmp_s2b_q;
    rmw_cmp_c2b_d  = rmw_cmp_c2b_q;
    rmw_cmp_pupd_d = rmw_cmp_pupd_q;
    rmw_k_th_d     = rmw_k_th_q;
    if (rmw_rd_v_q) begin
      cmp_v_nxt      = 1'b1;
      cmp_req_nxt    = rmw_rd_req_q;
      cmp_wt_nxt     = rd_wt_mux;
      rmw_cmp_s2a_d  = rd_s2a;
      rmw_cmp_c2a_d  = rd_c2a;
      rmw_cmp_s2b_d  = rd_s2b;
      rmw_cmp_c2b_d  = rd_c2b;
      rmw_cmp_pupd_d = rmw_rd_pupd_q;
      rmw_k_th_d     = rd_k_th;
      rd_v_nxt       = 1'b0;
    end

    // Step 4: Pure-FF Compute stage latches rmw_wb_q unconditionally on wp_do_cmp (1-hot invariant: rmw_wb_v_q==0!)
    if (wp_do_cmp) begin
      cmp_v_nxt = 1'b0;
      wb_v_nxt  = wp_do_tbl && wp_any_can_upd;
      wb_nxt    = wp_wb;
    end

    // Step 5: Enqueue new T1 request into post-pop RMW Q=4
    if (upd_req_i.valid && (n_mid < Q_CW'(SC_RMW_Q_N))) begin
      rmw_q_d[Q_PW'(h_mid + Q_PW'(n_mid))] = upd_req_i;
      n_mid = n_mid + Q_CW'(1);
    end

    rmw_wb_v_d    = wb_v_nxt;
    rmw_wb_d      = wb_nxt;
    rmw_cmp_v_d   = cmp_v_nxt;
    rmw_cmp_req_d = cmp_req_nxt;
    rmw_cmp_wt_d  = cmp_wt_nxt;
    rmw_rd_v_d    = rd_v_nxt;
    rmw_rd_req_d  = rd_req_nxt;
    rmw_h_d       = h_mid;
    rmw_n_d       = n_mid;
  end

  // ---- 1. Fused 3x4w Bias 1RW SRAM (1 x sm12_hsrf_512x72_wm: 512 x 60b, MASK_W=12) ----
  logic        bias_en, bias_we;
  logic [8:0]  bias_addr;
  logic [59:0] bias_wdata;
  logic [11:0] bias_wmask;

  always_comb begin
    bias_we    = sram_do_wr && (|wr_act.wr_mask[2:0]);
    bias_en    = s0_late_rd || sram_do_rmw_rd || bias_we;
    bias_addr  = s0_late_rd ? s0_ix.brow : (sram_do_rmw_rd ? rmw_rd_act.ix.brow : wr_act.ix.brow);
    bias_wdata = {{4{wr_act.new_val[2]}}, {4{wr_act.new_val[1]}}, {4{wr_act.new_val[0]}}};
    bias_wmask = 12'd0;
    if (bias_we) begin
      if (wr_act.wr_mask[0]) bias_wmask[{2'd0, wr_act.bway[0]}]        = 1'b1;
      if (wr_act.wr_mask[1]) bias_wmask[4'd4 + {2'd0, wr_act.bway[1]}] = 1'b1;
      if (wr_act.wr_mask[2]) bias_wmask[4'd8 + {2'd0, wr_act.bway[2]}] = 1'b1;
    end
  end

  ttg_sram_1rw #(
    .DEPTH   (512),
    .WIDTH   (60),
    .MASK_W  (12),
    .INIT_VAL(BIAS_INIT),
    .TAG     ("BPU_SC_BIAS")
  ) u_bias (
    .clk(clk), .rst_n(rst_n), .rst_sw_addr(rst_sw_addr),
    .en(bias_en), .we(bias_we), .addr(bias_addr),
    .wdata(bias_wdata), .wmask(bias_wmask), .rdata(bias_rdata),
    .sram_cfg(sram_cfg)
  );

  // ---- 2. 5 x Feature Tables (5 x sm12_hsrf_256x64_wm: 256 x 40b, 2 cols/row, MASK_W=8; sc7 dropped BlkLHT0!) ----
  // f=0..4 map to CompactSc tables: G0(3), G1(4), G2(5), C0(6), I0(8)
  for (genvar f = 0; f < 5; f++) begin : g_feat
    localparam int T_ID = (f < 4) ? (f + 3) : 8;
    logic        f_en, f_we;
    logic [7:0]  f_addr;
    logic [39:0] f_wdata;
    logic [7:0]  f_wmask;

    always_comb begin
      f_we    = sram_do_wr && wr_act.wr_mask[T_ID];
      f_en    = s0_late_rd || sram_do_rmw_rd || f_we;
      f_addr  = s0_late_rd ? s0_ix.feat[f][8:1]
                           : (sram_do_rmw_rd ? rmw_rd_act.ix.feat[f][8:1] : wr_act.ix.feat[f][8:1]);
      f_wdata = {8{wr_act.new_val[T_ID]}};
      f_wmask = 8'd0;
      if (f_we) f_wmask[{wr_act.ix.feat[f][0], wr_act.slot}] = 1'b1;
    end

    ttg_sram_1rw #(
      .DEPTH   (256),
      .WIDTH   (40),
      .MASK_W  (8),
      .INIT_VAL(FEAT_INIT),
      .TAG     ("BPU_SC_FEAT")
    ) u_feat (
      .clk(clk), .rst_n(rst_n), .rst_sw_addr(rst_sw_addr),
      .en(f_en), .we(f_we), .addr(f_addr),
      .wdata(f_wdata), .wmask(f_wmask), .rdata(feat_rdata[f]),
      .sram_cfg(sram_cfg)
    );
  end

  // ---- 3. BW0 Table (1 x sm12_hsrf_256x64_wm: 256 x 40b, MASK_W=8, addr[0] parity init inversion) ----
  logic        bw_en, bw_we;
  logic [7:0]  bw_addr;
  logic [39:0] bw_wdata;
  logic [7:0]  bw_wmask;

  always_comb begin
    logic [4:0] bw_enc;
    bw_we    = sram_do_wr && wr_act.wr_mask[7];
    bw_en    = s0_late_rd || sram_do_rmw_rd || bw_we;
    bw_addr  = s0_late_rd ? s0_ix.bw0 : (sram_do_rmw_rd ? rmw_rd_act.ix.bw0 : wr_act.ix.bw0);
    bw_enc   = wr_act.ix.bw0[0] ? wr_act.new_val[7] : ~wr_act.new_val[7];
    bw_wdata = {8{bw_enc}};
    bw_wmask = 8'd0;
    if (bw_we) bw_wmask[{wr_act.tage_pred, wr_act.slot}] = 1'b1;
  end

  ttg_sram_1rw #(
    .DEPTH   (256),
    .WIDTH   (40),
    .MASK_W  (8),
    .INIT_VAL(40'd0),
    .TAG     ("BPU_SC_BW0")
  ) u_bw0 (
    .clk(clk), .rst_n(rst_n), .rst_sw_addr(rst_sw_addr),
    .en(bw_en), .we(bw_we), .addr(bw_addr),
    .wdata(bw_wdata), .wmask(bw_wmask), .rdata(bw0_rdata),
    .sram_cfg(sram_cfg)
  );

  // ---- S0 Stage: Pre-read pupd_th_q[s0_ix.brow[6:0]] (bypass deferred to S1 t=0 -> 0 bypass mux in S0!) ----
  logic signed [6:0] s0_pupd_raw;
  logic              s0_byp_hit;

  always_comb begin
    s0_pupd_raw = mux128_7(pupd_th_q, s0_ix.brow[6:0]);
    s0_byp_hit  = wp_do_cmp && wp_do_tbl && (wp_iupd == s0_ix.brow[6:0]);
  end

  // ---- S1 Stage: Level-1 3:2 CSA (fv[0..2]) + 6b KS (fv[3]+fv[4]) + 16x 3-bias 3:2 CSA + Pure-FF S1->S2 th ----
  always_comb begin
    logic [3:0][4:0]        ub0, ub1, ub2;
    logic [4:0][19:0]       s1_feat_col;
    logic signed [6:0]      s1_pupd_cur;
    logic                   s1_wp_match, upd_hi_inc_chg, upd_hi_dec_chg;
    sc_th_t                 s1_th_keep, s1_th_alt_nm, s1_th_inc_m, s1_th_dec_m;
    sc_th_t                 s1_th_inc, s1_th_dec, s1_th_upd;

    // Pure-FF s1_pupd_q / s1_byp_q eliminates 128:1 mux in S1 AND removes bypass mux from S0!
    s1_pupd_cur    = s1_byp_q ? s1_byp_val_q : s1_pupd_q;
    s1_wp_match    = (wp_iupd == s1_iupd_q);
    upd_hi_inc_chg = (&upd_th_q[2:0]) && !(&upd_th_q[10:3]);
    upd_hi_dec_chg = !(|upd_th_q[2:0]) && (|upd_th_q[10:3]);
    // Fold +1/-1 upd_hi delta directly as CSA constant -> eliminates upd_th_inc/dec_ff adder in series with calc_th!
    s1_th_keep   = calc_th(upd_th_q[10:3], s1_pupd_cur);
    s1_th_alt_nm = calc_th_k(
      upd_th_q[10:3], s1_pupd_cur,
      upd_hi_inc_chg ? 10'd1 : 10'h3FF,
      upd_hi_inc_chg ? 10'd2 : 10'd4,
      upd_hi_inc_chg ? 10'd4 : 10'd6,
      upd_hi_inc_chg ? 10'd5 : 10'd7
    );
    s1_th_inc_m  = calc_th_k(
      upd_th_q[10:3], pupd_inc_ff,
      upd_hi_inc_chg ? 10'd1 : 10'd0,
      upd_hi_inc_chg ? 10'd2 : 10'd3,
      upd_hi_inc_chg ? 10'd4 : 10'd5,
      upd_hi_inc_chg ? 10'd5 : 10'd6
    );
    s1_th_dec_m  = calc_th_k(
      upd_th_q[10:3], pupd_dec_ff,
      upd_hi_dec_chg ? 10'h3FF : 10'd0,
      upd_hi_dec_chg ? 10'd4   : 10'd3,
      upd_hi_dec_chg ? 10'd6   : 10'd5,
      upd_hi_dec_chg ? 10'd7   : 10'd6
    );
    // Late-select MUX tree: early FF muxes -> fast wp_sc_wrong (add_sign9) -> single final 2:1 mux on wp_do_tbl!
    s1_th_inc = s1_wp_match ? s1_th_inc_m : (upd_hi_inc_chg ? s1_th_alt_nm : s1_th_keep);
    s1_th_dec = s1_wp_match ? s1_th_dec_m : (upd_hi_dec_chg ? s1_th_alt_nm : s1_th_keep);
    s1_th_upd = wp_sc_wrong ? s1_th_inc   : s1_th_dec;
    s2_th_d   = (wp_do_cmp && wp_do_tbl) ? s1_th_upd : s1_th_keep;

    for (int f = 0; f < 5; f++)
      s1_feat_col[f] = s1_col_q[f] ? feat_rdata[f][39:20] : feat_rdata[f][19:0];
    s1_bw_d = s1_bw_odd_q ? bw0_rdata : ~bw0_rdata;

    // Baugh-Wooley unsigned + 1-level 5b 3:2 CSA in S1 (2-3 gates after u_bias Q; 4b CLA finishes in S2)
    for (int w = 0; w < 4; w++) begin
      logic [4:0] r0, r1, r2;
      r0     = bias_rdata[(w * 5)      +: 5];
      r1     = bias_rdata[(20 + w * 5) +: 5];
      r2     = bias_rdata[(40 + w * 5) +: 5];
      ub0[w] = {~r0[4], r0[3:0]};
      ub1[w] = {~r1[4], r1[3:0]};
      ub2[w] = {~r2[4], r2[3:0]};
    end
    for (int ri = 0; ri < SC_REACH_N; ri++) begin
      logic [3:0] idx;
      logic [1:0] w0, w1, w2;
      idx = SC_REACH_BI[ri];
      w0  = {idx[2], idx[3]};
      w1  = {idx[1], idx[3]};
      w2  = {idx[0], idx[3]};
      s1_b_s_d[ri] = ub0[w0] ^ ub1[w1] ^ ub2[w2];
      s1_b_c_d[ri] = (ub0[w0] & ub1[w1]) | (ub1[w1] & ub2[w2]) | (ub0[w0] & ub2[w2]);
    end

    for (int sl = 0; sl < FTB_SLOTS; sl++) begin
      logic signed [4:0][4:0] fv;
      logic [4:0]             a5, b5, c5;
      for (int f = 0; f < 5; f++) fv[f] = $signed(s1_feat_col[f][sl * 5 +: 5]);
      a5 = fv[0];
      b5 = fv[1];
      c5 = fv[2];
      s1_p1a_d[sl] = a5 ^ b5 ^ c5;
      s1_q1a_d[sl] = (a5 & b5) | (b5 & c5) | (a5 & c5);
      s1_f34_d[sl] = $signed(ks_add6(sext5_to_6(fv[3]), sext5_to_6(fv[4])));
    end
  end

  // ---- S2 Stage: Pure-FF 2-level 9b Carry-Save Wallace CSA + Parallel 4-bit CLA for 10x reachable b7 ----
  always_comb begin
    s2_pre_c       = '0;
    s2_pre_c.valid = s2_cs_v_q;
    for (int ri = 0; ri < SC_REACH_N; ri++)
      s2_pre_c.b7[ri] = b7_cla_p4(s2_b_s_q[ri], s2_b_c_q[ri]);

    for (int sl = 0; sl < FTB_SLOTS; sl++) begin
      logic [8:0]        p1a_9, q1a_9, p2, q2, f34_9;
      logic signed [4:0] bw_v0, bw_v1;
      bw_v0 = $signed(s2_bw_q[sl * 5 +: 5]);
      bw_v1 = $signed(s2_bw_q[(20 + sl * 5) +: 5]);
      p1a_9 = {{4{s2_p1a_q[sl][4]}}, s2_p1a_q[sl]};
      q1a_9 = {{3{s2_q1a_q[sl][4]}}, s2_q1a_q[sl], 1'b0};
      f34_9 = {{3{s2_f34_q[sl][5]}}, s2_f34_q[sl]};
      csa32_9(p1a_9, q1a_9, f34_9, p2, q2);
      csa32_9(p2, q2, sext5_to_9(bw_v0), s2_pre_c.ps0_s[sl], s2_pre_c.ps0_c[sl]);
      csa32_9(p2, q2, sext5_to_9(bw_v1), s2_pre_c.ps1_s[sl], s2_pre_c.ps1_c[sl]);
    end
  end

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      s1_rd_v_q      <= 1'b0;
      s1_col_q       <= '0;
      s1_bw_odd_q    <= 1'b0;
      s1_iupd_q      <= '0;
      s1_pupd_q      <= '0;
      s1_byp_q       <= 1'b0;
      s1_byp_val_q   <= '0;
      s2_cs_v_q      <= 1'b0;
      s2_p1a_q       <= '0;
      s2_q1a_q       <= '0;
      s2_f34_q       <= '0;
      s2_bw_q        <= '0;
      s2_b_s_q       <= '0;
      s2_b_c_q       <= '0;
      s2_th_q        <= SC_TH_INIT;
      upd_th_q       <= 11'd128; // 16 << 3
      pupd_th_q      <= '0;
      rmw_q          <= '0;
      rmw_h_q        <= '0;
      rmw_n_q        <= '0;
      rmw_rd_v_q     <= 1'b0;
      rmw_rd_req_q   <= '0;
      rmw_rd_pupd_q  <= '0;
      rmw_cmp_v_q    <= 1'b0;
      rmw_cmp_req_q  <= '0;
      rmw_cmp_wt_q   <= '0;
      rmw_cmp_s2a_q  <= '0;
      rmw_cmp_c2a_q  <= '0;
      rmw_cmp_s2b_q  <= '0;
      rmw_cmp_c2b_q  <= '0;
      rmw_cmp_pupd_q <= '0;
      rmw_k_th_q     <= '0;
      rmw_wb_v_q     <= 1'b0;
      rmw_wb_q       <= '0;
    end else begin
      s1_rd_v_q <= s0_late_rd;
      if (s0_late_rd) begin
        for (int f = 0; f < 5; f++) s1_col_q[f] <= s0_ix.feat[f][0];
        s1_bw_odd_q  <= s0_ix.bw0[0];
        s1_iupd_q    <= s0_ix.brow[6:0];
        s1_pupd_q    <= s0_pupd_raw;
        s1_byp_q     <= s0_byp_hit;
        s1_byp_val_q <= wp_pupd_new;
      end
      s2_cs_v_q <= s1_valid && s1_rd_v_q;
      if (s1_valid && s1_rd_v_q) begin
        s2_p1a_q <= s1_p1a_d;
        s2_q1a_q <= s1_q1a_d;
        s2_f34_q <= s1_f34_d;
        s2_bw_q  <= s1_bw_d;
        s2_b_s_q <= s1_b_s_d;
        s2_b_c_q <= s1_b_c_d;
      end
      s2_th_q        <= s2_th_d;
      upd_th_q       <= upd_th_d;
      pupd_th_q      <= pupd_th_d;
      rmw_q          <= rmw_q_d;
      rmw_h_q        <= rmw_h_d;
      rmw_n_q        <= rmw_n_d;
      rmw_rd_v_q     <= rmw_rd_v_d;
      rmw_rd_req_q   <= rmw_rd_req_d;
      rmw_rd_pupd_q  <= rmw_rd_pupd_d;
      rmw_cmp_v_q    <= rmw_cmp_v_d;
      rmw_cmp_req_q  <= rmw_cmp_req_d;
      rmw_cmp_wt_q   <= rmw_cmp_wt_d;
      rmw_cmp_s2a_q  <= rmw_cmp_s2a_d;
      rmw_cmp_c2a_q  <= rmw_cmp_c2a_d;
      rmw_cmp_s2b_q  <= rmw_cmp_s2b_d;
      rmw_cmp_c2b_q  <= rmw_cmp_c2b_d;
      rmw_cmp_pupd_q <= rmw_cmp_pupd_d;
      rmw_k_th_q     <= rmw_k_th_d;
      rmw_wb_v_q     <= rmw_wb_v_d;
      rmw_wb_q       <= rmw_wb_d;
    end
  end

  // ---- S2 pure-FF threshold & partial-sum outputs ----
  assign s2_sc_pre_o    = s2_pre_c;
  assign s2_neg_th_h_o  = s2_th_q.neg_h;
  assign s2_pos_th_h_o  = s2_th_q.pos_h;
  assign s2_neg_th2_h_o = s2_th_q.neg_2h;
  assign s2_pos_th2_h_o = s2_th_q.pos_2h;

`ifndef SYNTHESIS
  logic [31:0] dbg_s1_w, dbg_s2_w;
  logic [6:0]  dbg_s1_iupd, dbg_s2_iupd;
  sc_th_t      dbg_s2_exp;
  int          dbg_sum9, dbg_th, dbg_lsum, dbg_abs_lsum;
  logic        dbg_sc_pred, dbg_wrong, dbg_do_tbl;
  assign dbg_s1_w    = 32'(s1_base >> SLOT_SHIFT);
  assign dbg_s1_iupd = 7'(dbg_s1_w ^ (dbg_s1_w >> 2));
  assign dbg_s2_w    = 32'(s2_base >> SLOT_SHIFT);
  assign dbg_s2_iupd = 7'(dbg_s2_w ^ (dbg_s2_w >> 2));
  assign dbg_s2_exp  = calc_th(upd_th_q[10:3], pupd_th_q[dbg_s2_iupd]);
  always_comb begin
    dbg_sum9 = 0;
    for (int t = 0; t < SC_TBL_N; t++) dbg_sum9 += int'($signed(rmw_cmp_wt_q[t]));
    dbg_lsum     = 2 * dbg_sum9 + 9;
    dbg_abs_lsum = (dbg_lsum < 0) ? -dbg_lsum : dbg_lsum;
    dbg_th       = int'({1'b0, upd_th_q[10:3]}) + int'(rmw_cmp_pupd_q);
    if (dbg_th < 4) dbg_th = 4;
    dbg_sc_pred  = (dbg_lsum >= 0);
    dbg_wrong    = (dbg_sc_pred != rmw_cmp_req_q.real_dir);
    dbg_do_tbl   = dbg_wrong || (dbg_abs_lsum < dbg_th);
  end
  assert property (@(posedge clk) disable iff (!rst_n)
    (s1_valid && s1_rd_v_q) |-> ((s1_iupd_q === dbg_s1_iupd) &&
                                 ((s1_byp_q ? s1_byp_val_q : s1_pupd_q) === pupd_th_q[s1_iupd_q])));
  assert property (@(posedge clk) disable iff (!rst_n)
    rmw_rd_v_q |-> (rmw_rd_pupd_q === pupd_th_q[rmw_rd_req_q.ix.brow[6:0]]));
  assert property (@(posedge clk) disable iff (!rst_n)
    s2_cs_v_q |-> (s2_th_q === dbg_s2_exp));
  assert property (@(posedge clk) disable iff (!rst_n)
    rmw_cmp_v_q |-> (rmw_cmp_pupd_q === pupd_th_q[wp_iupd]));
  assert property (@(posedge clk) disable iff (!rst_n)
    rmw_cmp_v_q |-> ((wp_sc_wrong === dbg_wrong) && (wp_do_tbl === dbg_do_tbl)));
  assert property (@(posedge clk) disable iff (!rst_n)
    ({1'b0, rmw_rd_v_q} + {1'b0, rmw_cmp_v_q} + {1'b0, rmw_wb_v_q}) <= 2'd1);
  assert property (@(posedge clk) disable iff (!rst_n) !(s0_late_rd && (sram_do_wr || sram_do_rmw_rd)));
  assert property (@(posedge clk) disable iff (!rst_n) !(sram_do_wr && sram_do_rmw_rd));
  assert property (@(posedge clk) disable iff (!rst_n) rmw_n_q <= Q_CW'(SC_RMW_Q_N));
`endif

  logic unused_ok;
  assign unused_ok = ^{s0_base[XLEN_BITS-1:33], s0_base[0], s1_base, s2_base};

endmodule
`default_nettype wire
