// Ref: front-end/BPU/BpuSc.h  struct CompactSc (c2_pack8_blklht: 1x 512x72 + 7x 256x64 1RW, RMW Q=4)
`default_nettype none

// Compact Statistical Corrector (8 pure 1-bank 1RW macros, Predict-Always-Wins):
//   - u_bias:   1 x sm12_hsrf_512x72_wm (512 x 60b, MASK_W=12: fused 3x4w x 5b Bias/BiasSK/BiasBK)
//   - u_feat:   6 x sm12_hsrf_256x64_wm (256 x 40b, MASK_W=8: 2 cols/row x 4 slots x 5b for G0,G1,G2,C0,I0,BlkLHT0)
//   - u_bw0:    1 x sm12_hsrf_256x64_wm (256 x 40b, MASK_W=8: 2 ways(tp) x 4 slots x 5b, addr[0] parity init trick)
//   - S1: Level-1 3:2 CSA + 16x 3-bias pre-sums (TEST1=0 +80..150ps slack!) + S1->S2 pupd_th latch w/ 1-entry bypass
//   - S2: Pure-FF 2-level CSA + 8b add (psum0/psum1 ready ~0.25ns) & pure-FF s2_pupd_th_q (t=0.05ns)
//   - Train: 4-entry bounded RMW queue stealing idle S0 cycles (Write > Read), dynamic thresholds & H counters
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
  input  sc_fh_t                   s0_sc_fh,
  input  sc_scalar_ck_t            s0_sc_ck,
  input  logic [SC_BLKLHT_B-1:0]   s0_blk_lht,
  // S1 -> S2 pure-FF partial sums & dynamic threshold view
  input  logic                     s1_valid,
  input  logic [XLEN_BITS-1:0]     s1_base,
  input  logic [XLEN_BITS-1:0]     s2_base,
  output sc_s2_pre_t               s2_sc_pre_o,
  output logic [7:0]               s2_neg_th_h_o,
  output logic [6:0]               s2_neg_th_hi_o,
  output logic [5:0]               s2_neg_th4_h_o,
  output logic                     s2_first_h_neg_o,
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
    logic [FTB_SLOT_W-1:0]         slot;
    logic                          tage_pred;
    logic [SC_TBL_N-1:0]           wr_mask;
    sc_ix_t                        ix;
    logic [2:0][1:0]               bway;
    logic signed [SC_TBL_N-1:0][4:0] new_val;
  } sc_wb_t;

  typedef struct packed {
    logic [7:0] neg_h;   // 9-bit -th_h  is {1'b1,   neg_h}  (th_h  in [2,159])
    logic [6:0] neg_2h;  // 9-bit -th2_h is {2'b11,  neg_2h} (th2_h in [1,80])
    logic [5:0] neg_4h;  // 9-bit -th4_h is {3'b111, neg_4h} (th4_h in [1,40])
  } sc_neg_th_t;

  // Reset value: upd_th_q=128 (hi=16), pupd=0 -> th_p=16 -> th_h=8, th2_h=4, th4_h=2
  localparam sc_neg_th_t SC_NEG_TH_INIT = '{neg_h: 8'hF8, neg_2h: 7'h7C, neg_4h: 6'h3E};

  // ---- Pipeline, scalar threshold & RMW queue registers ----
  logic                            s1_rd_v_q;
  logic [5:0]                      s1_col_q;
  logic                            s1_bw_odd_q;
  logic                            s2_cs_v_q;
  logic [FTB_SLOTS-1:0][8:0]       s1_p1a_d, s1_q1a_d, s1_p1b_d, s1_q1b_d;
  logic [FTB_SLOTS-1:0][8:0]       s2_p1a_q, s2_q1a_q, s2_p1b_q, s2_q1b_q;
  logic [39:0]                     s1_bw_d, s2_bw_q;
  logic signed [15:0][6:0]         s1_b7_d, s2_b7_q;
  logic [7:0]                      s2_neg_th_h_q,  s2_neg_th_h_d;
  logic [6:0]                      s2_neg_th_hi_q, s2_neg_th_hi_d;
  logic [5:0]                      s2_neg_th4_h_q, s2_neg_th4_h_d;
  sc_s2_pre_t                      s2_pre_c;

  logic [10:0]                     upd_th_q, upd_th_d;
  logic signed [SC_UPD_N-1:0][6:0] pupd_th_q, pupd_th_d;
  logic signed [6:0]               first_h_q, first_h_d;
  logic signed [6:0]               second_h_q, second_h_d;

  sc_upd_req_t [SC_RMW_Q_N-1:0]    rmw_q, rmw_q_d;
  logic [Q_PW-1:0]                 rmw_h_q, rmw_h_d;
  logic [Q_CW-1:0]                 rmw_n_q, rmw_n_d;
  logic                            rmw_rd_v_q, rmw_rd_v_d;
  sc_upd_req_t                     rmw_rd_req_q, rmw_rd_req_d;
  logic                            rmw_cmp_v_q, rmw_cmp_v_d;
  sc_upd_req_t                     rmw_cmp_req_q, rmw_cmp_req_d;
  logic signed [SC_TBL_N-1:0][4:0] rmw_cmp_wt_q, rmw_cmp_wt_d;
  logic signed [6:0]               rmw_cmp_pupd_q, rmw_cmp_pupd_d;
  logic [9:0]                      rmw_k_th_p_q, rmw_k_th_n_q, rmw_k_th2_p_q, rmw_k_th2_n_q;
  logic [9:0]                      rmw_k_th4_p_q, rmw_k_th4_n_q;
  logic [9:0]                      rmw_k_th_p_d, rmw_k_th_n_d, rmw_k_th2_p_d, rmw_k_th2_n_d;
  logic [9:0]                      rmw_k_th4_p_d, rmw_k_th4_n_d;
  logic                            rmw_wb_v_q, rmw_wb_v_d;
  sc_wb_t                          rmw_wb_q, rmw_wb_d;

  // ---- Pure helper functions ----
  function automatic logic [9:0] sext5_to_10(input logic signed [4:0] x);
    return {{5{x[4]}}, x};
  endfunction

  function automatic logic [8:0] sext5_to_9(input logic signed [4:0] x);
    return {{4{x[4]}}, x};
  endfunction

  function automatic logic [6:0] sext5_to_7(input logic signed [4:0] x);
    return {{2{x[4]}}, x};
  endfunction

  function automatic void csa32_10(
    input  logic [9:0] a,
    input  logic [9:0] b,
    input  logic [9:0] c,
    output logic [9:0] s,
    output logic [9:0] cry
  );
    s   = a ^ b ^ c;
    cry = {((a[8:0] & b[8:0]) | (b[8:0] & c[8:0]) | (a[8:0] & c[8:0])), 1'b0};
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

  // Sign bit of (a + b + k) in 10-bit signed 2's complement with explicit 4-level Kogge-Stone carry tree
  function automatic logic csa_add_neg10(
    input logic [9:0] a,
    input logic [9:0] b,
    input logic [9:0] k
  );
    logic [9:0] fs, fc;
    logic [8:0] g0;
    logic [8:1] p0;
    logic       g1_8, g1_6, g1_4, g1_2, p1_8, p1_6, p1_4, p1_2;
    logic       g2_8, g2_4, p2_8, p2_4, g3_8, p3_8, c9;
    csa32_10(a, b, k, fs, fc);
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

  // Explicit 4-level Kogge-Stone 10-bit adder (avoids Yosys ripple chains after 128:1 pupd_th_q mux!)
  function automatic logic [9:0] ks_add10(input logic [9:0] a, input logic [9:0] b);
    logic [9:0] p0, c;
    logic [8:0] g0, g1, g2, g3;
    logic [8:2] p1;
    logic [8:4] p2;
    logic       p3_8;
    p0    = a ^ b;
    g0    = a[8:0] & b[8:0];
    g1[0] = g0[0];
    for (int i = 1; i < 9; i++) g1[i] = g0[i] | (p0[i] & g0[i - 1]);
    for (int i = 2; i < 9; i++) p1[i] = p0[i] & p0[i - 1];
    for (int i = 0; i < 2; i++) g2[i] = g1[i];
    for (int i = 2; i < 9; i++) g2[i] = g1[i] | (p1[i] & g1[i - 2]);
    for (int i = 4; i < 9; i++) p2[i] = p1[i] & p1[i - 2];
    for (int i = 0; i < 4; i++) g3[i] = g2[i];
    for (int i = 4; i < 9; i++) g3[i] = g2[i] | (p2[i] & g2[i - 4]);
    p3_8 = p2[8] & p2[4];
    c[0] = 1'b0;
    for (int i = 1; i < 9; i++) c[i] = g3[i - 1];
    c[9] = g3[8] | (p3_8 & g3[0]);
    return p0 ^ c;
  endfunction

  // Explicit 4-level Kogge-Stone 10-bit sign-bit only (for clamp4 = !(na + nb + 6)[9]!)
  function automatic logic ks_sign10(input logic [9:0] a, input logic [9:0] b);
    logic [8:0] g0;
    logic [8:1] p0;
    logic       g1_8, g1_6, g1_4, g1_2, p1_8, p1_6, p1_4, p1_2;
    logic       g2_8, g2_4, p2_8, p2_4, g3_8, p3_8, c9, s9;
    g0   = a[8:0] & b[8:0];
    p0   = a[8:1] | b[8:1];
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
    s9   = a[9]  ^ b[9];
    return s9 ^ c9;
  endfunction

  // Single-adder exact collapse of 4 serial CPAs into 1 parallel 2-input Kogge-Stone stage:
  //   Pre-adds constants {+2, +3, +5, +6} to early t=0 FF na = ~upd_hi; clamp4 === !(na + nb + 6)[9]!
  function automatic sc_neg_th_t calc_neg_th(input logic [7:0] upd_hi, input logic signed [6:0] pupd);
    sc_neg_th_t        r;
    logic [9:0]        na, nb;
    /* verilator lint_off UNUSEDSIGNAL */
    logic [9:0]        neg_x, neg_x1, neg_x3;
    /* verilator lint_on UNUSEDSIGNAL */
    logic              clamp4;
    na     = {2'b11, ~upd_hi};
    nb     = {{3{~pupd[6]}}, ~pupd};
    neg_x  = ks_add10(na + 10'd2, nb);
    neg_x1 = ks_add10(na + 10'd3, nb);
    neg_x3 = ks_add10(na + 10'd5, nb);
    clamp4 = !ks_sign10(na + 10'd6, nb);
    r.neg_h  = clamp4 ? 8'hFE : neg_x[8:1];
    r.neg_2h = clamp4 ? 7'h7F : neg_x1[8:2];
    r.neg_4h = clamp4 ? 6'h3F : neg_x3[8:3];
    return r;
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
  assign s0_ix = make_sc_index(32'(s0_base >> SLOT_SHIFT), s0_sc_fh, s0_sc_ck, s0_blk_lht);

  // ---- SRAM outputs (declared early for RMW compute stage) ----
  logic [59:0] bias_rdata;
  logic [39:0] feat_rdata [6];
  logic [39:0] bw0_rdata;

  // ---- RMW Latch Stage: SRAM Q -> 4:1 mux + parallel RMW threshold precompute (rmw_rd_v_q => !rmw_cmp_v_q!) ----
  logic signed [SC_TBL_N-1:0][4:0] rd_wt_mux;
  logic signed [6:0]               rd_pupd_val;
  logic [9:0]                      rd_k_th_p, rd_k_th_n, rd_k_th2_p, rd_k_th2_n, rd_k_th4_p, rd_k_th4_n;

  always_comb begin
    logic [39:0]       bw0_dec;
    logic [6:0]        rd_iupd;
    logic [9:0]        a10, b10, na10, nb10;
    /* verilator lint_off UNUSEDSIGNAL */
    logic [9:0]        kp, kn, k2p, k2n, k4p, k4n;
    /* verilator lint_on UNUSEDSIGNAL */
    logic              clamp4;

    rd_iupd = 7'(rmw_rd_req_q.ix.w ^ (rmw_rd_req_q.ix.w >> 2));
    begin
      logic signed [7:0][6:0] rd_g8;
      for (int g = 0; g < 8; g++) rd_g8[g] = pupd_th_q[{3'(g), rd_iupd[3:0]}];
      rd_pupd_val = rd_g8[rd_iupd[6:4]];
    end
    // Single-stage parallel Kogge-Stone threshold constants (replaces 4 serial CPAs in RMW Latch!)
    a10        = {2'b00, upd_th_q[10:3]};
    b10        = {{3{rd_pupd_val[6]}}, rd_pupd_val};
    na10       = {2'b11, ~upd_th_q[10:3]};
    nb10       = {{3{~rd_pupd_val[6]}}, ~rd_pupd_val};
    kp         = ks_add10(na10 + 10'd12, nb10);
    kn         = ks_add10(a10  + 10'd9,  b10);
    k2p        = ks_add10(na10 + 10'd23, nb10);
    k2n        = ks_add10(a10  + 10'd18, b10);
    k4p        = ks_add10(na10 + 10'd45, nb10);
    k4n        = ks_add10(a10  + 10'd36, b10);
    clamp4     = !ks_sign10(na10 + 10'd6, nb10);
    rd_k_th_p  = clamp4 ? 10'd3 : {kp[9], kp[9:1]};
    rd_k_th_n  = clamp4 ? 10'd6 : {kn[9], kn[9:1]};
    rd_k_th2_p = clamp4 ? 10'd4 : {{2{k2p[9]}}, k2p[9:2]};
    rd_k_th2_n = clamp4 ? 10'd5 : {{2{k2n[9]}}, k2n[9:2]};
    rd_k_th4_p = clamp4 ? 10'd4 : {{3{k4p[9]}}, k4p[9:3]};
    rd_k_th4_n = clamp4 ? 10'd5 : {{3{k4n[9]}}, k4n[9:3]};

    rd_wt_mux = '0;
    // Extract 10 x 5b live weights from SRAM Q (explicit case avoids dynamic *5 / $mul, EXP-094 P0-1)
    case (rmw_rd_req_q.bway[0])
      2'd0:    rd_wt_mux[0] = $signed(bias_rdata[4:0]);
      2'd1:    rd_wt_mux[0] = $signed(bias_rdata[9:5]);
      2'd2:    rd_wt_mux[0] = $signed(bias_rdata[14:10]);
      default: rd_wt_mux[0] = $signed(bias_rdata[19:15]);
    endcase
    case (rmw_rd_req_q.bway[1])
      2'd0:    rd_wt_mux[1] = $signed(bias_rdata[24:20]);
      2'd1:    rd_wt_mux[1] = $signed(bias_rdata[29:25]);
      2'd2:    rd_wt_mux[1] = $signed(bias_rdata[34:30]);
      default: rd_wt_mux[1] = $signed(bias_rdata[39:35]);
    endcase
    case (rmw_rd_req_q.bway[2])
      2'd0:    rd_wt_mux[2] = $signed(bias_rdata[44:40]);
      2'd1:    rd_wt_mux[2] = $signed(bias_rdata[49:45]);
      2'd2:    rd_wt_mux[2] = $signed(bias_rdata[54:50]);
      default: rd_wt_mux[2] = $signed(bias_rdata[59:55]);
    endcase
    begin
      logic [19:0] fcol;
      logic [4:0]  fval;
      for (int f = 0; f < 6; f++) begin
        fcol = rmw_rd_req_q.ix.feat[f][0] ? feat_rdata[f][39:20] : feat_rdata[f][19:0];
        case (rmw_rd_req_q.slot)
          2'd0:    fval = fcol[4:0];
          2'd1:    fval = fcol[9:5];
          2'd2:    fval = fcol[14:10];
          default: fval = fcol[19:15];
        endcase
        if (f < 4) rd_wt_mux[f + 3] = $signed(fval);
        else       rd_wt_mux[f + 4] = $signed(fval);
      end
    end
    bw0_dec = rmw_rd_req_q.ix.bw0[0] ? bw0_rdata : ~bw0_rdata;
    begin
      logic [19:0] bway_col;
      logic [4:0]  bval;
      bway_col = rmw_rd_req_q.tage_pred ? bw0_dec[39:20] : bw0_dec[19:0];
      case (rmw_rd_req_q.slot)
        2'd0:    bval = bway_col[4:0];
        2'd1:    bval = bway_col[9:5];
        2'd2:    bval = bway_col[14:10];
        default: bval = bway_col[19:15];
      endcase
      rd_wt_mux[7] = $signed(bval);
    end
  end

  // ---- RMW Compute Stage A: 100% Pure-FF Precomputation from rmw_cmp_req_q & rmw_cmp_pupd_q ----
  logic [6:0]        wp_iupd;
  logic              wp_lo_ff, wp_med_ff, wp_hi_ff;
  logic signed [6:0] pupd_inc_ff, pupd_dec_ff, first_h_nxt_ff, second_h_nxt_ff;
  logic [10:0]       upd_th_inc_ff, upd_th_dec_ff;
  logic [127:0]      wp_pupd_en_ff;

  always_comb begin
    logic tage_ok_ff;

    wp_iupd = 7'(rmw_cmp_req_q.ix.w ^ (rmw_cmp_req_q.ix.w >> 2));

    if (rmw_cmp_req_q.prov_hit) begin
      wp_lo_ff  = (rmw_cmp_req_q.prov_cnt == 3'd3) || (rmw_cmp_req_q.prov_cnt == 3'd4);
      wp_med_ff = (rmw_cmp_req_q.prov_cnt == 3'd1) || (rmw_cmp_req_q.prov_cnt == 3'd6);
      wp_hi_ff  = (rmw_cmp_req_q.prov_cnt == 3'd0) || (rmw_cmp_req_q.prov_cnt == 3'd7);
    end else begin
      wp_lo_ff  = (rmw_cmp_req_q.base_cnt == 2'd1) || (rmw_cmp_req_q.base_cnt == 2'd2);
      wp_med_ff = !wp_lo_ff;
      wp_hi_ff  = 1'b0;
    end

    tage_ok_ff      = (rmw_cmp_req_q.tage_pred == rmw_cmp_req_q.real_dir);
    pupd_inc_ff     = sat7_upd(rmw_cmp_pupd_q, 1'b1);
    pupd_dec_ff     = sat7_upd(rmw_cmp_pupd_q, 1'b0);
    upd_th_inc_ff   = (upd_th_q < 11'd2047) ? (upd_th_q + 11'd1) : upd_th_q;
    upd_th_dec_ff   = (upd_th_q > 11'd0)    ? (upd_th_q - 11'd1) : upd_th_q;
    first_h_nxt_ff  = sat7_upd(first_h_q,  tage_ok_ff);
    second_h_nxt_ff = sat7_upd(second_h_q, tage_ok_ff);

    wp_pupd_en_ff = 128'd0;
    if (rmw_cmp_v_q) wp_pupd_en_ff[wp_iupd] = 1'b1;
  end

  // ---- RMW Compute Stage B: 100% Pure-FF Wallace CSA + Parallel Folded Threshold Compares ----
  logic   wp_do_cmp, wp_do_second_h, wp_do_first_h, wp_do_tbl, wp_sc_wrong;
  sc_wb_t wp_wb;

  always_comb begin
    logic [9:0] w0, w1, w2, w3, w4, w5, w6, w7, w8, w9;
    logic [9:0] s1a, c1a, s1b, c1b, s1c, c1c;
    logic [9:0] s2a, c2a, s2b, c2b, s3a, c3a, s4a, c4a, csa_s, csa_c;
    logic       sc_pred, lt_th, lt_th2, lt_th4;
    logic       lt_th_p, lt_th_n, lt_th2_p, lt_th2_n, lt_th4_p, lt_th4_n;

    wp_do_cmp      = rmw_cmp_v_q;
    wp_do_second_h = 1'b0;
    wp_do_first_h  = 1'b0;
    wp_wb          = '0;
    wp_wb.slot      = rmw_cmp_req_q.slot;
    wp_wb.tage_pred = rmw_cmp_req_q.tage_pred;
    wp_wb.ix        = rmw_cmp_req_q.ix;
    wp_wb.bway      = rmw_cmp_req_q.bway;

    // 10 -> 2 Wallace 3:2 CSA tree starting from pure FF rmw_cmp_wt_q (t=0.06ns -> positive slack!)
    w0 = sext5_to_10(rmw_cmp_wt_q[0]); w1 = sext5_to_10(rmw_cmp_wt_q[1]); w2 = sext5_to_10(rmw_cmp_wt_q[2]);
    w3 = sext5_to_10(rmw_cmp_wt_q[3]); w4 = sext5_to_10(rmw_cmp_wt_q[4]); w5 = sext5_to_10(rmw_cmp_wt_q[5]);
    w6 = sext5_to_10(rmw_cmp_wt_q[6]); w7 = sext5_to_10(rmw_cmp_wt_q[7]); w8 = sext5_to_10(rmw_cmp_wt_q[8]);
    w9 = sext5_to_10(rmw_cmp_wt_q[9]);
    csa32_10(w0,  w1,  w2,  s1a, c1a);
    csa32_10(w3,  w4,  w5,  s1b, c1b);
    csa32_10(w6,  w7,  w8,  s1c, c1c);
    csa32_10(s1a, c1a, s1b, s2a, c2a);
    csa32_10(c1b, s1c, c1c, s2b, c2b);
    csa32_10(s2a, c2a, s2b, s3a, c3a);
    csa32_10(s3a, c3a, c2b, s4a, c4a);
    csa32_10(s4a, c4a, w9,  csa_s, csa_c);

    // 7 parallel 10b sign-only threshold evaluations (pure-FF precomputed rmw_k_th*_q!)
    sc_pred  = !csa_add_neg10(csa_s, csa_c, 10'd5);
    lt_th_p  =  csa_add_neg10(csa_s, csa_c, rmw_k_th_p_q);
    lt_th_n  = !csa_add_neg10(csa_s, csa_c, rmw_k_th_n_q);
    lt_th2_p =  csa_add_neg10(csa_s, csa_c, rmw_k_th2_p_q);
    lt_th2_n = !csa_add_neg10(csa_s, csa_c, rmw_k_th2_n_q);
    lt_th4_p =  csa_add_neg10(csa_s, csa_c, rmw_k_th4_p_q);
    lt_th4_n = !csa_add_neg10(csa_s, csa_c, rmw_k_th4_n_q);

    lt_th  = sc_pred ? lt_th_p  : lt_th_n;
    lt_th2 = sc_pred ? lt_th2_p : lt_th2_n;
    lt_th4 = sc_pred ? lt_th4_p : lt_th4_n;

    if ((rmw_cmp_req_q.tage_pred != sc_pred) && lt_th) begin
      if (wp_hi_ff  && !lt_th4 && lt_th2) wp_do_second_h = 1'b1;
      if (wp_med_ff &&  lt_th4)           wp_do_first_h  = 1'b1;
    end

    wp_sc_wrong = (sc_pred != rmw_cmp_req_q.real_dir);
    wp_do_tbl   = wp_sc_wrong || lt_th;
    for (int t = 0; t < SC_TBL_N; t++) begin
      logic signed [4:0] nv;
      nv = sat5_upd(rmw_cmp_wt_q[t], rmw_cmp_req_q.real_dir);
      wp_wb.new_val[t] = wp_do_tbl ? nv : 5'sd0;
      wp_wb.wr_mask[t] = wp_do_tbl && (nv != rmw_cmp_wt_q[t]);
    end
  end

  // ---- RMW Step 2 & 3: Pure-FF Idle S0 1RW arbitration (Write > Read) BEFORE Compute latches rmw_wb_q ----
  // Breaks same-cycle SRAM-to-SRAM RMW bypass! Invariant: !(rmw_rd_v_q && rmw_wb_v_q).
  logic        sram_do_wr, sram_do_rmw_rd;
  sc_wb_t      wr_act;
  /* verilator lint_off UNUSEDSIGNAL */
  sc_upd_req_t rmw_rd_act;
  /* verilator lint_on UNUSEDSIGNAL */

  always_comb begin
    logic                            wb_v_nxt, cmp_v_nxt, rd_v_nxt;
    sc_wb_t                          wb_nxt;
    sc_upd_req_t                     cmp_req_nxt, rd_req_nxt;
    logic signed [SC_TBL_N-1:0][4:0] cmp_wt_nxt;
    logic [Q_PW-1:0]                 h_mid;
    logic [Q_CW-1:0]                 n_mid;

    // Scalar updates from pure-FF Compute stage (rmw_cmp_v_q)
    upd_th_d   = upd_th_q;
    pupd_th_d  = pupd_th_q;
    first_h_d  = first_h_q;
    second_h_d = second_h_q;
    if (wp_do_cmp) begin
      if (wp_do_second_h) second_h_d = second_h_nxt_ff;
      if (wp_do_first_h)  first_h_d  = first_h_nxt_ff;
      if (wp_do_tbl)      upd_th_d   = wp_sc_wrong ? upd_th_inc_ff : upd_th_dec_ff;
    end
    for (int i = 0; i < 128; i++) begin
      if (wp_pupd_en_ff[i] && wp_do_tbl)
        pupd_th_d[i] = wp_sc_wrong ? pupd_inc_ff : pupd_dec_ff;
    end

    // Step 2 (PURE-FF SRAM port arbitration — ZERO dependency on SRAM Q!):
    // Predict ALWAYS wins; on idle S0 cycle: Write (from pure FF rmw_wb_q) > Read (from rmw_q)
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
        h_mid          = rmw_h_q + Q_PW'(1);
        n_mid          = rmw_n_q - Q_CW'(1);
      end
    end

    // Step 3: Latch stage (SRAM Q -> 50b pure-FF rmw_cmp_wt_q + precomputed RMW thresholds!)
    rmw_cmp_pupd_d = rmw_cmp_pupd_q;
    rmw_k_th_p_d   = rmw_k_th_p_q;
    rmw_k_th_n_d   = rmw_k_th_n_q;
    rmw_k_th2_p_d  = rmw_k_th2_p_q;
    rmw_k_th2_n_d  = rmw_k_th2_n_q;
    rmw_k_th4_p_d  = rmw_k_th4_p_q;
    rmw_k_th4_n_d  = rmw_k_th4_n_q;
    if (rmw_rd_v_q) begin
      cmp_v_nxt      = 1'b1;
      cmp_req_nxt    = rmw_rd_req_q;
      cmp_wt_nxt     = rd_wt_mux;
      rmw_cmp_pupd_d = rd_pupd_val;
      rmw_k_th_p_d   = rd_k_th_p;
      rmw_k_th_n_d   = rd_k_th_n;
      rmw_k_th2_p_d  = rd_k_th2_p;
      rmw_k_th2_n_d  = rd_k_th2_n;
      rmw_k_th4_p_d  = rd_k_th4_p;
      rmw_k_th4_n_d  = rd_k_th4_n;
      rd_v_nxt       = 1'b0;
    end

    // Step 4: Pure-FF Compute stage latches next rmw_wb_q (strict 1-hot: rmw_wb_v_q guaranteed 0!)
    if (wp_do_cmp) begin
      cmp_v_nxt = 1'b0;
      if (|wp_wb.wr_mask) begin
        wb_v_nxt = 1'b1;
        wb_nxt   = wp_wb;
      end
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

  // ---- 2. 6 x Feature Tables (6 x sm12_hsrf_256x64_wm: 256 x 40b, 2 cols/row, MASK_W=8) ----
  // f=0..5 map to CompactSc tables: G0(3), G1(4), G2(5), C0(6), I0(8), L0(9)
  for (genvar f = 0; f < 6; f++) begin : g_feat
    localparam int T_ID = (f < 4) ? (f + 3) : (f + 4);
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

  // ---- S1 Stage: Level-1 3:2 CSA + 16x 3-bias pre-sums + parallel S1->S2 neg_th bypass latch ----
  logic [31:0] s1_w;
  logic [6:0]  s1_iupd;
  assign s1_w    = 32'(s1_base >> SLOT_SHIFT);
  assign s1_iupd = 7'(s1_w ^ (s1_w >> 2));

  always_comb begin
    logic signed [3:0][4:0] b0, b1, b2;
    logic [5:0][19:0]       s1_feat_col;
    logic signed [6:0]      s1_pupd_cur;
    logic                   s1_wp_match, upd_hi_inc_chg, upd_hi_dec_chg;
    logic [7:0]             upd_hi_alt;
    sc_neg_th_t             s1_th_keep, s1_th_alt_nm, s1_th_inc_nm, s1_th_dec_nm, s1_th_inc_m, s1_th_dec_m;
    sc_neg_th_t             s1_th_inc, s1_th_dec, s2_neg_th_d;

    // Structured 16x8 balanced MUX for pupd_th_q[s1_iupd] (low fanout on s1_iupd!)
    begin
      logic signed [7:0][6:0] pupd_g8;
      for (int g = 0; g < 8; g++) begin
        pupd_g8[g] = pupd_th_q[{3'(g), s1_iupd[3:0]}];
      end
      s1_pupd_cur = pupd_g8[s1_iupd[6:4]];
    end
    s1_wp_match    = (wp_iupd == s1_iupd);
    // upd_th_q[2:0] cannot be both 3'b111 and 3'b000, so non-match only needs 2 calc_neg_th calls (keep + alt)!
    upd_hi_inc_chg = (upd_th_q[2:0] == 3'b111) && (upd_th_q < 11'd2047);
    upd_hi_dec_chg = (upd_th_q[2:0] == 3'b000) && (upd_th_q > 11'd0);
    upd_hi_alt     = upd_hi_inc_chg ? upd_th_inc_ff[10:3] : upd_th_dec_ff[10:3];
    s1_th_keep     = calc_neg_th(upd_th_q[10:3],      s1_pupd_cur);
    s1_th_alt_nm   = calc_neg_th(upd_hi_alt,          s1_pupd_cur);
    s1_th_inc_nm   = upd_hi_inc_chg ? s1_th_alt_nm : s1_th_keep;
    s1_th_dec_nm   = upd_hi_dec_chg ? s1_th_alt_nm : s1_th_keep;
    s1_th_inc_m    = calc_neg_th(upd_th_inc_ff[10:3], pupd_inc_ff);
    s1_th_dec_m    = calc_neg_th(upd_th_dec_ff[10:3], pupd_dec_ff);
    s1_th_inc      = s1_wp_match ? s1_th_inc_m : s1_th_inc_nm;
    s1_th_dec      = s1_wp_match ? s1_th_dec_m : s1_th_dec_nm;
    s2_neg_th_d    = (wp_do_cmp && wp_do_tbl) ? (wp_sc_wrong ? s1_th_inc : s1_th_dec) : s1_th_keep;
    s2_neg_th_h_d  = s2_neg_th_d.neg_h;
    s2_neg_th_hi_d = second_h_d[6] ? {1'b1, s2_neg_th_d.neg_4h} : s2_neg_th_d.neg_2h;
    s2_neg_th4_h_d = s2_neg_th_d.neg_4h;

    for (int f = 0; f < 6; f++)
      s1_feat_col[f] = s1_col_q[f] ? feat_rdata[f][39:20] : feat_rdata[f][19:0];
    s1_bw_d = s1_bw_odd_q ? bw0_rdata : ~bw0_rdata;

    for (int w = 0; w < 4; w++) begin
      b0[w] = $signed(bias_rdata[(w * 5)      +: 5]);
      b1[w] = $signed(bias_rdata[(20 + w * 5) +: 5]);
      b2[w] = $signed(bias_rdata[(40 + w * 5) +: 5]);
    end
    for (int idx = 0; idx < 16; idx++) begin
      logic [1:0] w0, w1, w2;
      w0 = {idx[2], idx[3]};
      w1 = {idx[1], idx[3]};
      w2 = {idx[0], idx[3]};
      // Fold +5 constant of sum(2*w+1)=2*(sum10+5) directly into signed 7b b7 in [-43,+50] (0 extra S1 gates!)
      s1_b7_d[idx] = $signed(sext5_to_7(b0[w0]) + sext5_to_7(b1[w1]) + sext5_to_7(b2[w2]) + 7'd5);
    end

    for (int sl = 0; sl < FTB_SLOTS; sl++) begin
      logic signed [5:0][4:0] fv;
      for (int f = 0; f < 6; f++) fv[f] = $signed(s1_feat_col[f][sl * 5 +: 5]);
      csa32_9(sext5_to_9(fv[0]), sext5_to_9(fv[1]), sext5_to_9(fv[2]), s1_p1a_d[sl], s1_q1a_d[sl]);
      csa32_9(sext5_to_9(fv[3]), sext5_to_9(fv[4]), sext5_to_9(fv[5]), s1_p1b_d[sl], s1_q1b_d[sl]);
    end
  end

  // ---- S2 Stage: Pure-FF 9b Carry-Save Wallace CSA ONLY (ZERO CPA #1! Cuts ~220ps off u_sc -> r_s3_q!) ----
  always_comb begin
    s2_pre_c       = '0;
    s2_pre_c.valid = s2_cs_v_q;
    s2_pre_c.b7    = s2_b7_q;

    for (int sl = 0; sl < FTB_SLOTS; sl++) begin
      logic [8:0]        p2, q2, p3, q3;
      logic signed [4:0] bw_v0, bw_v1;
      bw_v0 = $signed(s2_bw_q[sl * 5 +: 5]);
      bw_v1 = $signed(s2_bw_q[(20 + sl * 5) +: 5]);
      csa32_9(s2_p1a_q[sl], s2_q1a_q[sl], s2_p1b_q[sl], p2, q2);
      csa32_9(p2, q2, s2_q1b_q[sl], p3, q3);
      csa32_9(p3, q3, sext5_to_9(bw_v0), s2_pre_c.ps0_s[sl], s2_pre_c.ps0_c[sl]);
      csa32_9(p3, q3, sext5_to_9(bw_v1), s2_pre_c.ps1_s[sl], s2_pre_c.ps1_c[sl]);
    end
  end

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      s1_rd_v_q    <= 1'b0;
      s1_col_q     <= '0;
      s1_bw_odd_q  <= 1'b0;
      s2_cs_v_q    <= 1'b0;
      s2_p1a_q     <= '0;
      s2_q1a_q     <= '0;
      s2_p1b_q     <= '0;
      s2_q1b_q     <= '0;
      s2_bw_q        <= '0;
      s2_b7_q        <= '0;
      s2_neg_th_h_q  <= SC_NEG_TH_INIT.neg_h;
      s2_neg_th_hi_q <= SC_NEG_TH_INIT.neg_2h;
      s2_neg_th4_h_q <= SC_NEG_TH_INIT.neg_4h;
      upd_th_q       <= 11'd128; // 16 << 3
      pupd_th_q      <= '0;
      first_h_q      <= '0;
      second_h_q     <= '0;
      rmw_q          <= '0;
      rmw_h_q        <= '0;
      rmw_n_q        <= '0;
      rmw_rd_v_q     <= 1'b0;
      rmw_rd_req_q   <= '0;
      rmw_cmp_v_q    <= 1'b0;
      rmw_cmp_req_q  <= '0;
      rmw_cmp_wt_q   <= '0;
      rmw_cmp_pupd_q <= '0;
      rmw_k_th_p_q   <= '0;
      rmw_k_th_n_q   <= '0;
      rmw_k_th2_p_q  <= '0;
      rmw_k_th2_n_q  <= '0;
      rmw_k_th4_p_q  <= '0;
      rmw_k_th4_n_q  <= '0;
      rmw_wb_v_q     <= 1'b0;
      rmw_wb_q       <= '0;
    end else begin
      s1_rd_v_q <= s0_late_rd;
      if (s0_late_rd) begin
        for (int f = 0; f < 6; f++) s1_col_q[f] <= s0_ix.feat[f][0];
        s1_bw_odd_q <= s0_ix.bw0[0];
      end
      s2_cs_v_q <= s1_valid && s1_rd_v_q;
      if (s1_valid && s1_rd_v_q) begin
        s2_p1a_q  <= s1_p1a_d;
        s2_q1a_q  <= s1_q1a_d;
        s2_p1b_q  <= s1_p1b_d;
        s2_q1b_q  <= s1_q1b_d;
        s2_bw_q <= s1_bw_d;
        s2_b7_q <= s1_b7_d;
      end
      s2_neg_th_h_q  <= s2_neg_th_h_d;
      s2_neg_th_hi_q <= s2_neg_th_hi_d;
      s2_neg_th4_h_q <= s2_neg_th4_h_d;
      upd_th_q       <= upd_th_d;
      pupd_th_q      <= pupd_th_d;
      first_h_q      <= first_h_d;
      second_h_q     <= second_h_d;
      rmw_q          <= rmw_q_d;
      rmw_h_q        <= rmw_h_d;
      rmw_n_q        <= rmw_n_d;
      rmw_rd_v_q     <= rmw_rd_v_d;
      rmw_rd_req_q   <= rmw_rd_req_d;
      rmw_cmp_v_q    <= rmw_cmp_v_d;
      rmw_cmp_req_q  <= rmw_cmp_req_d;
      rmw_cmp_wt_q   <= rmw_cmp_wt_d;
      rmw_cmp_pupd_q <= rmw_cmp_pupd_d;
      rmw_k_th_p_q   <= rmw_k_th_p_d;
      rmw_k_th_n_q   <= rmw_k_th_n_d;
      rmw_k_th2_p_q  <= rmw_k_th2_p_d;
      rmw_k_th2_n_q  <= rmw_k_th2_n_d;
      rmw_k_th4_p_q  <= rmw_k_th4_p_d;
      rmw_k_th4_n_q  <= rmw_k_th4_n_d;
      rmw_wb_v_q     <= rmw_wb_v_d;
      rmw_wb_q       <= rmw_wb_d;
    end
  end

  // ---- S2 pure-FF threshold & partial-sum outputs ----
  assign s2_sc_pre_o      = s2_pre_c;
  assign s2_neg_th_h_o    = s2_neg_th_h_q;
  assign s2_neg_th_hi_o   = s2_neg_th_hi_q;
  assign s2_neg_th4_h_o   = s2_neg_th4_h_q;
  assign s2_first_h_neg_o = first_h_q[6];

`ifndef SYNTHESIS
  logic [31:0] dbg_s2_w;
  logic [6:0]  dbg_s2_iupd;
  sc_neg_th_t  dbg_s2_exp;
  assign dbg_s2_w    = 32'(s2_base >> SLOT_SHIFT);
  assign dbg_s2_iupd = 7'(dbg_s2_w ^ (dbg_s2_w >> 2));
  assign dbg_s2_exp  = calc_neg_th(upd_th_q[10:3], pupd_th_q[dbg_s2_iupd]);
  assert property (@(posedge clk) disable iff (!rst_n)
    s2_cs_v_q |-> ((s2_neg_th_h_q  === dbg_s2_exp.neg_h) &&
                   (s2_neg_th4_h_q === dbg_s2_exp.neg_4h) &&
                   (s2_neg_th_hi_q === (second_h_q[6] ? {1'b1, dbg_s2_exp.neg_4h} : dbg_s2_exp.neg_2h))));
  assert property (@(posedge clk) disable iff (!rst_n)
    rmw_cmp_v_q |-> (rmw_cmp_pupd_q === pupd_th_q[wp_iupd]));
  assert property (@(posedge clk) disable iff (!rst_n)
    ({1'b0, rmw_rd_v_q} + {1'b0, rmw_cmp_v_q} + {1'b0, rmw_wb_v_q}) <= 2'd1);
  assert property (@(posedge clk) disable iff (!rst_n) !(s0_late_rd && (sram_do_wr || sram_do_rmw_rd)));
  assert property (@(posedge clk) disable iff (!rst_n) !(sram_do_wr && sram_do_rmw_rd));
  assert property (@(posedge clk) disable iff (!rst_n) rmw_n_q <= Q_CW'(SC_RMW_Q_N));
`endif

  logic unused_ok;
  assign unused_ok = ^{s0_base[XLEN_BITS-1:33], s0_base[0],
                       s1_base[XLEN_BITS-1:33], s1_base[0], s1_w[31:9],
                       s2_base};

endmodule
`default_nettype wire
