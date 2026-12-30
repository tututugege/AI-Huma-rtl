// Ref: back-end/Ren.cpp  Ren::comb_rename (v4a_2p2_lsu2: INT_WB_REN_BAL=2, INT_WB_IQ_MODE=1)
`default_nettype none

// Flattened 2-Quad (4+4) 16-way parallel-prefix 4-bank INT register allocator:
//   - CSR / DIV are restricted to banks 0..1 (amask = 4'b0011 -> IQ_INT0); all other INT ops may use 0..3.
//   - LOAD / AMO advance rr_ld; all other INT ops advance rr_alu.
//   - Wave 12 P0-3 v3: replaces the 8-lane serial b_rem subtractor ripple (~103 lv DC / 2.04 ns) with a
//     2-Quad ({0..3}, {4..7}) speculative tree using 1-gate 16-way pair selectors (sel01/sel23/sel45/sel67),
//     explicit 2-stage inverting 16:1 one-hot muxes, zero-XNOR start logic, 4-stage pair-shifted window
//     tags (w0->w2->w4->w6), and 4-stage zero-XOR unary counters (u01->u23->u45->u67).
//     Strictly 0-cycle and bit-for-bit equivalent to trace-model Ren::comb_rename.
module ren_bank_alloc_sel
  import ttg_cfg_pkg::*;
  import ren_pkg::*;
#(
  parameter int N     = DECODE_WIDTH,
  parameter int NBANK = PRF_BANK_NUM,
  parameter int SW    = $clog2(N + 1),
  parameter int NP_B  = PRF_NUM / NBANK,
  parameter int PW    = $clog2(NP_B) + 1
) (
  input  logic [N-1:0]  req,
  input  logic [N-1:0]  is_csr_div,
  input  logic [N-1:0]  is_ld,
  input  preg_t         window       [NBANK][N],
  input  logic [PW-1:0] b_free_count [NBANK],
  input  logic [1:0]    rr_alu_in,
  input  logic [1:0]    rr_ld_in,
  output logic [N-1:0]  alloc_valid,
  output logic [N-1:0]  prefix_ok,
  output preg_t         alloc_reg    [N],
  output logic [SW-1:0] b_need_after [N][NBANK],
  output logic [1:0]    rr_alu_after [N],
  output logic [1:0]    rr_ld_after  [N]
);

  localparam int PW_REG = $bits(preg_t);

`ifndef SYNTHESIS
  if (N != 8 || NBANK != 4) begin : g_cfg_chk
    $error("ren_bank_alloc_sel: 2-Quad 16-way network requires N == 8 and NBANK == 4");
  end
`endif

  // 2-level SOP clockwise 4-bank one-hot picker: first set bit in e[3:0] starting at one-hot s[3:0]
  function automatic logic [3:0] pick4_oh(input logic [3:0] s, input logic [3:0] e);
    logic [3:0] ne, p;
    ne   = ~e;
    p[0] = e[0] & (s[0] | (s[3] & ne[3]) | (s[2] & ne[2] & ne[3]) | (s[1] & ne[1] & ne[2] & ne[3]));
    p[1] = e[1] & (s[1] | (s[0] & ne[0]) | (s[3] & ne[3] & ne[0]) | (s[2] & ne[2] & ne[3] & ne[0]));
    p[2] = e[2] & (s[2] | (s[1] & ne[1]) | (s[0] & ne[0] & ne[1]) | (s[3] & ne[3] & ne[0] & ne[1]));
    p[3] = e[3] & (s[3] | (s[2] & ne[2]) | (s[1] & ne[1] & ne[2]) | (s[0] & ne[0] & ne[1] & ne[2]));
    return p;
  endfunction

  function automatic logic [3:0] rot1_oh(input logic [3:0] x);
    return {x[2:0], x[3]};
  endfunction

  function automatic logic [1:0] oh4_to_bin2(input logic [3:0] oh);
    return {oh[3] | oh[2], oh[3] | oh[1] | (oh[0] & 1'b0)};
  endfunction

  function automatic logic [3:0] rot1_const(input int k);
    return 4'd1 << ((k + 1) & 3);
  endfunction

  // Explicit 2-stage inverting 16:1 one-hot mux (AOI22 -> NAND4 per 4-group -> NAND4 root)
  function automatic logic [4:0] oh_mux16_5b(input logic [15:0] sel, input logic [4:0] d [16]);
    logic [4:0] g0, g1, g2, g3;
    logic [4:0] p0, p1, p2, p3, p4, p5, p6, p7;
    p0 = ~(({5{sel[0]}}  & d[0])  | ({5{sel[1]}}  & d[1]));
    p1 = ~(({5{sel[2]}}  & d[2])  | ({5{sel[3]}}  & d[3]));
    p2 = ~(({5{sel[4]}}  & d[4])  | ({5{sel[5]}}  & d[5]));
    p3 = ~(({5{sel[6]}}  & d[6])  | ({5{sel[7]}}  & d[7]));
    p4 = ~(({5{sel[8]}}  & d[8])  | ({5{sel[9]}}  & d[9]));
    p5 = ~(({5{sel[10]}} & d[10]) | ({5{sel[11]}} & d[11]));
    p6 = ~(({5{sel[12]}} & d[12]) | ({5{sel[13]}} & d[13]));
    p7 = ~(({5{sel[14]}} & d[14]) | ({5{sel[15]}} & d[15]));
    g0 = ~(p0 & p1);
    g1 = ~(p2 & p3);
    g2 = ~(p4 & p5);
    g3 = ~(p6 & p7);
    return g0 | g1 | g2 | g3;
  endfunction

  // Explicit 2-stage inverting 4:1 one-hot mux (AOI22 -> NAND2)
  function automatic logic [4:0] oh_mux4_5b(input logic [3:0] sel, input logic [4:0] d [4]);
    logic [4:0] a0, a1;
    a0 = ~(({5{sel[0]}} & d[0]) | ({5{sel[1]}} & d[1]));
    a1 = ~(({5{sel[2]}} & d[2]) | ({5{sel[3]}} & d[3]));
    return ~(a0 & a1);
  endfunction

  // Derive 3-bit one-hot bank shift {sh2, sh1, sh0} for pair (LA, LB) from 16-bit sel_ab[kA*4+kB]
  function automatic logic [2:0] pair_bank_sh(
    input logic [15:0] sel_ab,
    input logic        rA,
    input logic        rB,
    input int          b
  );
    logic sh2, sh1;
    sh2 = 1'b0;
    sh1 = 1'b0;
    for (int kA = 0; kA < 4; kA++) begin
      for (int kB = 0; kB < 4; kB++) begin
        logic hA, hB;
        hA = (kA == b) ? ((kA == 0) ? rA : 1'b1) : 1'b0;
        hB = (kB == b) ? ((kB == 0) ? rB : 1'b1) : 1'b0;
        if (hA && hB)       sh2 |= sel_ab[kA * 4 + kB];
        else if (hA ^ hB)   sh1 |= sel_ab[kA * 4 + kB];
      end
    end
    return {sh2, sh1, ~(sh2 | sh1)};
  endfunction

  // ---- Stage 0 (t=0): initial 4-bank thermometers t0[b][7:0] & 1-hot RRs ----
  logic [3:0] ra0_oh, ra4_oh;
  logic [3:0] rl0_oh, rl4_oh;
  logic [7:0] t0 [4];
  logic [3:0] t4 [4];

  assign ra0_oh = 4'd1 << rr_alu_in;
  assign rl0_oh = 4'd1 << rr_ld_in;

  for (genvar b = 0; b < 4; b++) begin : g_init_t
    logic       ge8;
    logic [2:0] lo3;
    assign ge8 = |b_free_count[b][PW-1:3];
    assign lo3 = b_free_count[b][2:0];
    for (genvar k = 0; k < 8; k++) begin : g_tk
      if (k == 7) begin : g_k7
        assign t0[b][7] = ge8;
      end else begin : g_klt7
        assign t0[b][k] = ge8 || (lo3 > 3'(k));
      end
    end
  end

  // Per-lane resolved picks, failures, and 4 pair 3-way bank shifts {sh2, sh1, sh0}
  // Kept as separate per-pair arrays so Verilator sees the acyclic q=0 -> q=1 dataflow cleanly.
  logic [3:0] pick_oh   [8];
  logic [7:0] lane_fail;
  logic [2:0] sh_p0     [4];
  logic [2:0] sh_p1     [4];
  logic [2:0] sh_p2     [4];
  logic [2:0] sh_p3     [4];

  // ---- 2-Quad speculative 4-lane collapse with 16-way sel01/sel23: Quad 0 = {0..3}, Quad 1 = {4..7} ----
  for (genvar q = 0; q < 2; q++) begin : g_quad
    localparam int L0 = 4 * q;
    localparam int L1 = 4 * q + 1;
    localparam int L2 = 4 * q + 2;
    localparam int L3 = 4 * q + 3;
    localparam int M  = (q == 0) ? 8 : 4;

    logic [M-1:0] t_in [4];
    logic [3:0]   ra_in, rl_in;
    if (q == 0) begin : g_tin0
      assign ra_in = ra0_oh;
      assign rl_in = rl0_oh;
      for (genvar b = 0; b < 4; b++) begin : g_b
        assign t_in[b] = t0[b];
      end
    end else begin : g_tin1
      assign ra_in = ra4_oh;
      assign rl_in = rl4_oh;
      for (genvar b = 0; b < 4; b++) begin : g_b
        assign t_in[b] = t4[b];
      end
    end

    // t=0 pure-FF per-quad qualifiers (zero XNOR2!)
    logic r0, r1, r2, r3;
    logic c0, c1, c2, c3;
    logic d0, d1, d2, d3;
    logic a0, a1, a2, l0, l1, l2;
    assign r0 = req[L0]; assign r1 = req[L1]; assign r2 = req[L2]; assign r3 = req[L3];
    assign c0 = is_csr_div[L0]; assign c1 = is_csr_div[L1];
    assign c2 = is_csr_div[L2]; assign c3 = is_csr_div[L3];
    assign d0 = is_ld[L0]; assign d1 = is_ld[L1]; assign d2 = is_ld[L2]; assign d3 = is_ld[L3];
    assign a0 = r0 & ~d0; assign l0 = r0 & d0;
    assign a1 = r1 & ~d1; assign l1 = r1 & d1;
    assign a2 = r2 & ~d2; assign l2 = r2 & d2;

    // Lane L0 (direct)
    logic [3:0] av0, eff0, st0, p0, sel0;
    logic       f0;
    for (genvar b = 0; b < 4; b++) begin : g_av0
      assign av0[b] = t_in[b][0];
    end
    assign eff0 = c0 ? {2'b00, av0[1:0]} : av0;
    assign st0  = d0 ? rl_in : ra_in;
    assign p0   = r0 ? pick4_oh(st0, eff0) : 4'b0000;
    assign f0   = r0 & ~(|eff0);
    assign sel0 = r0 ? p0 : 4'b0001;

    // Speculative Lane L1 (4 cases: k0 = 0..3)
    logic [4:0] pf1_c [4];
    for (genvar k0 = 0; k0 < 4; k0++) begin : g_l1
      logic [3:0] av1, eff1, st1_a, st1_l, st1, p1_k;
      logic       f1_k;
      for (genvar b = 0; b < 4; b++) begin : g_av1
        if (b == k0) begin : g_hit
          if (k0 == 0) begin : g_k0z
            assign av1[b] = r0 ? t_in[b][1] : t_in[b][0];
          end else begin : g_k0nz
            assign av1[b] = t_in[b][1];
          end
        end else begin : g_miss
          assign av1[b] = t_in[b][0];
        end
      end
      assign eff1      = c1 ? {2'b00, av1[1:0]} : av1;
      assign st1_a     = a0 ? rot1_const(k0) : ra_in;
      assign st1_l     = l0 ? rot1_const(k0) : rl_in;
      assign st1       = d1 ? st1_l : st1_a;
      assign p1_k      = r1 ? pick4_oh(st1, eff1) : 4'b0000;
      assign f1_k      = r1 & ~(|eff1);
      assign pf1_c[k0] = {f1_k, p1_k};
    end

    // Speculative Lane L2 (16 cases: k0, k1 = 0..3)
    logic [4:0] pf2_c [16];
    for (genvar k0 = 0; k0 < 4; k0++) begin : g_l2_0
      for (genvar k1 = 0; k1 < 4; k1++) begin : g_l2_1
        logic [3:0] av2, eff2, st2_a, st2_l, st2, p2_k;
        logic       f2_k;
        for (genvar b = 0; b < 4; b++) begin : g_av2
          localparam bit H0 = (b == k0);
          localparam bit H1 = (b == k1);
          if (H0 && H1) begin : g_h01
            logic u0, u1;
            assign u0     = (k0 == 0) ? r0 : 1'b1;
            assign u1     = (k1 == 0) ? r1 : 1'b1;
            assign av2[b] = (u0 & u1) ? t_in[b][2] : ((u0 | u1) ? t_in[b][1] : t_in[b][0]);
          end else if (H0) begin : g_h0
            assign av2[b] = ((k0 == 0) ? r0 : 1'b1) ? t_in[b][1] : t_in[b][0];
          end else if (H1) begin : g_h1
            assign av2[b] = ((k1 == 0) ? r1 : 1'b1) ? t_in[b][1] : t_in[b][0];
          end else begin : g_hnone
            assign av2[b] = t_in[b][0];
          end
        end
        assign eff2              = c2 ? {2'b00, av2[1:0]} : av2;
        assign st2_a             = a1 ? rot1_const(k1) : (a0 ? rot1_const(k0) : ra_in);
        assign st2_l             = l1 ? rot1_const(k1) : (l0 ? rot1_const(k0) : rl_in);
        assign st2               = d2 ? st2_l : st2_a;
        assign p2_k              = r2 ? pick4_oh(st2, eff2) : 4'b0000;
        assign f2_k              = r2 & ~(|eff2);
        assign pf2_c[k0 * 4 + k1] = {f2_k, p2_k};
      end
    end

    // Speculative Lane L3 (64 cases: k0, k1, k2 = 0..3)
    logic [4:0] pf3_c [4][16];   // indexed [k2][k0*4 + k1] for direct 16:1 mux by sel01!
    for (genvar k0 = 0; k0 < 4; k0++) begin : g_l3_0
      for (genvar k1 = 0; k1 < 4; k1++) begin : g_l3_1
        for (genvar k2 = 0; k2 < 4; k2++) begin : g_l3_2
          logic [3:0] av3, eff3, st3_a, st3_l, st3, p3_k;
          logic       f3_k;
          for (genvar b = 0; b < 4; b++) begin : g_av3
            localparam bit H0 = (b == k0);
            localparam bit H1 = (b == k1);
            localparam bit H2 = (b == k2);
            localparam int NH = int'(H0) + int'(H1) + int'(H2);
            if (NH == 0) begin : g_n0
              assign av3[b] = t_in[b][0];
            end else if (NH == 1) begin : g_n1
              logic u_one;
              if (H0) begin : g_h0
                assign u_one = (k0 == 0) ? r0 : 1'b1;
              end else if (H1) begin : g_h1
                assign u_one = (k1 == 0) ? r1 : 1'b1;
              end else begin : g_h2
                assign u_one = (k2 == 0) ? r2 : 1'b1;
              end
              assign av3[b] = u_one ? t_in[b][1] : t_in[b][0];
            end else if (NH == 2) begin : g_n2
              logic ua, ub;
              if (H0 && H1) begin : g_01
                assign ua = (k0 == 0) ? r0 : 1'b1;
                assign ub = (k1 == 0) ? r1 : 1'b1;
              end else if (H0 && H2) begin : g_02
                assign ua = (k0 == 0) ? r0 : 1'b1;
                assign ub = (k2 == 0) ? r2 : 1'b1;
              end else begin : g_12
                assign ua = (k1 == 0) ? r1 : 1'b1;
                assign ub = (k2 == 0) ? r2 : 1'b1;
              end
              assign av3[b] = (ua & ub) ? t_in[b][2] : ((ua | ub) ? t_in[b][1] : t_in[b][0]);
            end else begin : g_n3
              logic       u0, u1, u2;
              logic [1:0] usum;
              logic [3:0] t4_lo;
              assign u0     = (k0 == 0) ? r0 : 1'b1;
              assign u1     = (k1 == 0) ? r1 : 1'b1;
              assign u2     = (k2 == 0) ? r2 : 1'b1;
              assign usum   = 2'(u0) + 2'(u1) + 2'(u2);
              assign t4_lo  = t_in[b][3:0];
              assign av3[b] = t4_lo[usum];
            end
          end
          assign eff3                   = c3 ? {2'b00, av3[1:0]} : av3;
          assign st3_a                  = a2 ? rot1_const(k2)
                                        : (a1 ? rot1_const(k1) : (a0 ? rot1_const(k0) : ra_in));
          assign st3_l                  = l2 ? rot1_const(k2)
                                        : (l1 ? rot1_const(k1) : (l0 ? rot1_const(k0) : rl_in));
          assign st3                    = d3 ? st3_l : st3_a;
          assign p3_k                   = r3 ? pick4_oh(st3, eff3) : 4'b0000;
          assign f3_k                   = r3 & ~(|eff3);
          assign pf3_c[k2][k0 * 4 + k1] = {f3_k, p3_k};
        end
      end
    end

    // ---- 1-gate 16-way sel01 -> parallel 16:1 mux for pf2 & pf3_s2 -> 1-gate 16-way sel23 ----
    logic [15:0] sel01, sel23;
    logic [4:0]  pf1, pf2, pf3;
    logic [4:0]  pf3_s2 [4];
    logic [3:0]  p1, p2, p3, sel2;
    logic        f1, f2, f3;

    for (genvar k0 = 0; k0 < 4; k0++) begin : g_s01_0
      for (genvar k1 = 0; k1 < 4; k1++) begin : g_s01_1
        if (k1 == 0) begin : g_k1z
          assign sel01[k0 * 4 + k1] = sel0[k0] & (~r1 | pf1_c[k0][0]);
        end else begin : g_k1nz
          assign sel01[k0 * 4 + k1] = sel0[k0] & (r1 & pf1_c[k0][k1]);
        end
      end
    end

    assign pf1      = oh_mux4_5b(sel0, pf1_c);
    assign {f1, p1} = pf1;

    assign pf2      = oh_mux16_5b(sel01, pf2_c);
    assign {f2, p2} = pf2;
    assign sel2     = r2 ? p2 : 4'b0001;

    for (genvar k2 = 0; k2 < 4; k2++) begin : g_m3_s2
      assign pf3_s2[k2] = oh_mux16_5b(sel01, pf3_c[k2]);
    end
    assign pf3      = oh_mux4_5b(sel2, pf3_s2);
    assign {f3, p3} = pf3;

    for (genvar k2 = 0; k2 < 4; k2++) begin : g_s23_0
      for (genvar k3 = 0; k3 < 4; k3++) begin : g_s23_1
        if (k3 == 0) begin : g_k3z
          assign sel23[k2 * 4 + k3] = sel2[k2] & (~r3 | pf3_s2[k2][0]);
        end else begin : g_k3nz
          assign sel23[k2 * 4 + k3] = sel2[k2] & (r3 & pf3_s2[k2][k3]);
        end
      end
    end

    assign pick_oh[L0]   = p0; assign pick_oh[L1]   = p1;
    assign pick_oh[L2]   = p2; assign pick_oh[L3]   = p3;
    assign lane_fail[L0] = f0; assign lane_fail[L1] = f1;
    assign lane_fail[L2] = f2; assign lane_fail[L3] = f3;

    for (genvar b = 0; b < 4; b++) begin : g_psh
      if (q == 0) begin : g_p01
        assign sh_p0[b] = pair_bank_sh(sel01, r0, r1, b);
        assign sh_p1[b] = pair_bank_sh(sel23, r2, r3, b);
      end else begin : g_p23
        assign sh_p2[b] = pair_bank_sh(sel01, r0, r1, b);
        assign sh_p3[b] = pair_bank_sh(sel23, r2, r3, b);
      end
    end

    // Quad 0 -> Quad 1 handoff: 2-stage pair thermometer shift (t0 -> t2 -> t4) & t=0 priority RR mux
    if (q == 0) begin : g_q0_out
      for (genvar b = 0; b < 4; b++) begin : g_tb
        logic [5:0] t2_b;
        logic [2:0] s01, s23;
        assign s01 = sh_p0[b];
        assign s23 = sh_p1[b];
        assign t2_b  = ({6{s01[0]}} & t0[b][5:0]) | ({6{s01[1]}} & t0[b][6:1]) | ({6{s01[2]}} & t0[b][7:2]);
        assign t4[b] = ({4{s23[0]}} & t2_b[3:0])  | ({4{s23[1]}} & t2_b[4:1])  | ({4{s23[2]}} & t2_b[5:2]);
      end

      // Zero-chain t=0 priority one-hot select for ra_q_in[1] / rl_q_in[1]
      logic [3:0] q0_alu_hit, q0_ld_hit;
      logic [4:0] q0_alu_sel, q0_ld_sel;
      logic [3:0] q0_ra_cand [5], q0_rl_cand [5];
      assign q0_alu_hit    = {r3 & ~d3, a2, a1, a0};
      assign q0_ld_hit     = {r3 &  d3, l2, l1, l0};
      assign q0_alu_sel[4] = q0_alu_hit[3];
      assign q0_alu_sel[3] = q0_alu_hit[2] & ~q0_alu_hit[3];
      assign q0_alu_sel[2] = q0_alu_hit[1] & ~(|q0_alu_hit[3:2]);
      assign q0_alu_sel[1] = q0_alu_hit[0] & ~(|q0_alu_hit[3:1]);
      assign q0_alu_sel[0] = ~(|q0_alu_hit);
      assign q0_ld_sel[4]  = q0_ld_hit[3];
      assign q0_ld_sel[3]  = q0_ld_hit[2] & ~q0_ld_hit[3];
      assign q0_ld_sel[2]  = q0_ld_hit[1] & ~(|q0_ld_hit[3:2]);
      assign q0_ld_sel[1]  = q0_ld_hit[0] & ~(|q0_ld_hit[3:1]);
      assign q0_ld_sel[0]  = ~(|q0_ld_hit);

      assign q0_ra_cand[0] = ra0_oh;
      assign q0_ra_cand[1] = rot1_oh(p0);
      assign q0_ra_cand[2] = rot1_oh(p1);
      assign q0_ra_cand[3] = rot1_oh(p2);
      assign q0_ra_cand[4] = rot1_oh(p3);
      assign q0_rl_cand[0] = rl0_oh;
      assign q0_rl_cand[1] = rot1_oh(p0);
      assign q0_rl_cand[2] = rot1_oh(p1);
      assign q0_rl_cand[3] = rot1_oh(p2);
      assign q0_rl_cand[4] = rot1_oh(p3);

      ttg_onehot_mux #(.N(5), .W(4)) u_ra4 (.sel(q0_alu_sel), .data(q0_ra_cand), .out(ra4_oh));
      ttg_onehot_mux #(.N(5), .W(4)) u_rl4 (.sel(q0_ld_sel),  .data(q0_rl_cand), .out(rl4_oh));
    end
  end

  // ---- 4-stage pair-shifted window tags (w0 -> w2 -> w4 -> w6) + single-lane odd taps ----
  preg_t win_lane [8][4];
  for (genvar b = 0; b < 4; b++) begin : g_wshift
    preg_t w2 [6], w4 [4], w6 [2];
    logic [2:0] s01, s23, s45;
    assign s01 = sh_p0[b];
    assign s23 = sh_p1[b];
    assign s45 = sh_p2[b];

    assign win_lane[0][b] = window[b][0];
    assign win_lane[1][b] = pick_oh[0][b] ? window[b][1] : window[b][0];

    for (genvar k = 0; k < 6; k++) begin : g_w2
      assign w2[k] = ({PW_REG{s01[0]}} & window[b][k])
                   | ({PW_REG{s01[1]}} & window[b][k + 1])
                   | ({PW_REG{s01[2]}} & window[b][k + 2]);
    end
    assign win_lane[2][b] = w2[0];
    assign win_lane[3][b] = pick_oh[2][b] ? w2[1] : w2[0];

    for (genvar k = 0; k < 4; k++) begin : g_w4
      assign w4[k] = ({PW_REG{s23[0]}} & w2[k])
                   | ({PW_REG{s23[1]}} & w2[k + 1])
                   | ({PW_REG{s23[2]}} & w2[k + 2]);
    end
    assign win_lane[4][b] = w4[0];
    assign win_lane[5][b] = pick_oh[4][b] ? w4[1] : w4[0];

    for (genvar k = 0; k < 2; k++) begin : g_w6
      assign w6[k] = ({PW_REG{s45[0]}} & w4[k])
                   | ({PW_REG{s45[1]}} & w4[k + 1])
                   | ({PW_REG{s45[2]}} & w4[k + 2]);
    end
    assign win_lane[6][b] = w6[0];
    assign win_lane[7][b] = pick_oh[6][b] ? w6[1] : w6[0];
  end

  // ---- 4-stage zero-XOR pair unary counters (u01 -> u23 -> u45 -> u67) + odd taps ----
  logic [SW-1:0] cnt_raw  [8][4];
  logic [SW-1:0] cnt_prev [8][4];
  for (genvar b = 0; b < 4; b++) begin : g_ucnt
    logic [2:0] s01, s23, s45, s67;
    logic [2:0] u1;
    logic [3:1] u2;
    logic [4:0] u3;
    logic [5:1] u4;
    logic [6:0] u5;
    logic [7:1] u6;
    logic [8:1] u7;

    assign s01 = sh_p0[b];
    assign s23 = sh_p1[b];
    assign s45 = sh_p2[b];
    assign s67 = sh_p3[b];

    assign u1 = s01;
    assign u2 = pick_oh[2][b] ? u1[2:0] : {1'b0, u1[2:1]};
    assign u3 = ({5{s23[0]}} & {2'b00, u1})
              | ({5{s23[1]}} & {1'b0, u1, 1'b0})
              | ({5{s23[2]}} & {u1, 2'b00});
    assign u4 = pick_oh[4][b] ? u3[4:0] : {1'b0, u3[4:1]};
    assign u5 = ({7{s45[0]}} & {2'b00, u3})
              | ({7{s45[1]}} & {1'b0, u3, 1'b0})
              | ({7{s45[2]}} & {u3, 2'b00});
    assign u6 = pick_oh[6][b] ? u5[6:0] : {1'b0, u5[6:1]};
    assign u7 = ({8{s67[0]}} & {2'b00, u5[6:1]})
              | ({8{s67[1]}} & {1'b0, u5[6:0]})
              | ({8{s67[2]}} & {u5[6:0], 1'b0});

    assign cnt_raw[0][b] = {3'b000, pick_oh[0][b]};
    assign cnt_raw[1][b] = {2'b00, u1[2], u1[1]};
    assign cnt_raw[2][b] = {2'b00, u2[2] | u2[3], u2[1] | u2[3]};
    assign cnt_raw[3][b] = {1'b0, u3[4], u3[2] | u3[3], u3[1] | u3[3]};
    assign cnt_raw[4][b] = {1'b0, u4[4] | u4[5], u4[2] | u4[3], u4[1] | u4[3] | u4[5]};
    assign cnt_raw[5][b] = {1'b0, u5[4] | u5[5] | u5[6], u5[2] | u5[3] | u5[6], u5[1] | u5[3] | u5[5]};
    assign cnt_raw[6][b] = {1'b0, u6[4] | u6[5] | u6[6] | u6[7],
                            u6[2] | u6[3] | u6[6] | u6[7], u6[1] | u6[3] | u6[5] | u6[7]};
    assign cnt_raw[7][b] = {u7[8], u7[4] | u7[5] | u7[6] | u7[7],
                            u7[2] | u7[3] | u7[6] | u7[7], u7[1] | u7[3] | u7[5] | u7[7]};

    assign cnt_prev[0][b] = '0;
    for (genvar i = 1; i < 8; i++) begin : g_cp
      assign cnt_prev[i][b] = cnt_raw[i - 1][b];
    end
  end

  // ---- Zero-chain per-lane RR pointers (t=0 priority one-hot select from rot1(pick_oh)) ----
  logic [1:0] rot1_bin    [8];
  logic [1:0] ra_lane_bin [8], rl_lane_bin [8];
  logic [1:0] ra_prev_bin [8], rl_prev_bin [8];

  for (genvar i = 0; i < 8; i++) begin : g_rbin
    assign rot1_bin[i] = oh4_to_bin2(rot1_oh(pick_oh[i]));
  end

  for (genvar i = 0; i < 8; i++) begin : g_rr_lane
    logic [i:0]   a_hit, l_hit;
    logic [i+1:0] a_sel, l_sel;
    logic [1:0]   a_cand [i+2], l_cand [i+2];
    assign a_cand[0] = rr_alu_in;
    assign l_cand[0] = rr_ld_in;
    for (genvar j = 0; j <= i; j++) begin : g_j
      assign a_hit[j]      = req[j] & ~is_ld[j];
      assign l_hit[j]      = req[j] &  is_ld[j];
      assign a_cand[j + 1] = rot1_bin[j];
      assign l_cand[j + 1] = rot1_bin[j];
    end
    assign a_sel[0] = ~(|a_hit);
    assign l_sel[0] = ~(|l_hit);
    for (genvar j = 0; j <= i; j++) begin : g_sel
      if (j == i) begin : g_top
        assign a_sel[j + 1] = a_hit[j];
        assign l_sel[j + 1] = l_hit[j];
      end else begin : g_lo
        assign a_sel[j + 1] = a_hit[j] & ~(|a_hit[i:j+1]);
        assign l_sel[j + 1] = l_hit[j] & ~(|l_hit[i:j+1]);
      end
    end
    ttg_onehot_mux #(.N(i + 2), .W(2)) u_ra_l (.sel(a_sel), .data(a_cand), .out(ra_lane_bin[i]));
    ttg_onehot_mux #(.N(i + 2), .W(2)) u_rl_l (.sel(l_sel), .data(l_cand), .out(rl_lane_bin[i]));
    assign ra_prev_bin[i] = (i == 0) ? rr_alu_in : ra_lane_bin[i - 1];
    assign rl_prev_bin[i] = (i == 0) ? rr_ld_in  : rl_lane_bin[i - 1];
  end

  // ---- Prefix validity, stall freezing & final outputs ----
  logic [7:0]    first_stall_oh;
  logic [1:0]    ra_frozen, rl_frozen;
  logic [SW-1:0] b_need_frozen [4];

  for (genvar i = 0; i < 8; i++) begin : g_pfx
    assign prefix_ok[i]      = ~(|lane_fail[i:0]);
    assign alloc_valid[i]    = req[i] & prefix_ok[i];
    assign first_stall_oh[i] = ~prefix_ok[i] & ((i == 0) ? 1'b1 : prefix_ok[i - 1]);
  end

  ttg_onehot_mux #(.N(8), .W(2)) u_ra_frz (.sel(first_stall_oh), .data(ra_prev_bin), .out(ra_frozen));
  ttg_onehot_mux #(.N(8), .W(2)) u_rl_frz (.sel(first_stall_oh), .data(rl_prev_bin), .out(rl_frozen));
  for (genvar b = 0; b < 4; b++) begin : g_cnt_frz
    logic [SW-1:0] cp_b [8];
    for (genvar i = 0; i < 8; i++) begin : g_i
      assign cp_b[i] = cnt_prev[i][b];
    end
    ttg_onehot_mux #(.N(8), .W(SW)) u_cf (.sel(first_stall_oh), .data(cp_b), .out(b_need_frozen[b]));
  end

  for (genvar i = 0; i < 8; i++) begin : g_lane_out
    logic [3:0] lane_sel;
    assign lane_sel        = pick_oh[i] & {4{prefix_ok[i]}};
    assign rr_alu_after[i] = prefix_ok[i] ? ra_lane_bin[i] : ra_frozen;
    assign rr_ld_after[i]  = prefix_ok[i] ? rl_lane_bin[i] : rl_frozen;
    for (genvar b = 0; b < 4; b++) begin : g_bn
      assign b_need_after[i][b] = prefix_ok[i] ? cnt_raw[i][b] : b_need_frozen[b];
    end
    ttg_onehot_mux #(.N(4), .W(PW_REG)) u_areg (
      .sel  (lane_sel),
      .data (win_lane[i]),
      .out  (alloc_reg[i])
    );
  end

endmodule

`default_nettype wire
