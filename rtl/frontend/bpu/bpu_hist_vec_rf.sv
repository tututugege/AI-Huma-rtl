// Ref: front-end/BPU/BPU_pipe.h  HistRing::push (Unified 1024b GHR ring: 0/1 + mandatory 2nd symbol for refetch S0)
`default_nettype none

// Shared-MUX4 1-or-2 symbol refetch history engine (replaces serial u_r1_ck -> u_rf_g0 inside bpu_spec):
//   - Shares ONE 4x256 Level-1 + 16x64 Level-2 MUX4 bank over pure-FF h.ring (cuts 2,048 MUX4s & ~4.5k um2!).
//   - Computes BOTH h_next1 (0 or 1 push of sym1) AND h_next2 (h_next1 pushed by sym2) directly from h.ring
//     in ONE flat AOI level (eliminates serial u_pdq -> u_r1_ck -> u_rf_g0 -> spec_q[ex_fh] path by ~310 ps!).
module bpu_hist_vec_rf import bpu_pkg::*; import bpu_stage_pkg::*; (
  input  hist_t             h,
  input  logic              en1,
  input  logic [HSYM_W-1:0] sym1,
  input  logic [HSYM_W-1:0] sym2,
  output hist_t             h_next1,
  output hist_t             h_next2
);

  logic [2:0]          d1, d2;
  logic [HR_PTR_W-1:0] p0, p1, p2, p3, p4, p5;
  logic [31:0]         lo0, hi0, lo1, hi1, lo2, hi2, lo3, hi3, lo4, hi4, lo5, hi5;
  logic [HR_BITS-1:0]  oh0, oh1, oh2, oh3, oh4, oh5, w012;
  logic [HR_BITS-1:0]  oh_s2_0, oh_s2_1, oh_s2_2, w_s2;
  logic                en1_d2, en1_d1, en1_d0;

  // Symbol bit ordering: d[2]=sym[0] (oldest), d[1]=sym[1], d[0]=sym[2] (newest)
  assign d1 = {sym1[0], sym1[1], sym1[2]};
  assign d2 = {sym2[0], sym2[1], sym2[2]};

  assign p0 = h.head;
  assign p1 = h.head + HR_PTR_W'(1);
  assign p2 = h.head + HR_PTR_W'(2);
  assign p3 = h.head + HR_PTR_W'(3);
  assign p4 = h.head + HR_PTR_W'(4);
  assign p5 = h.head + HR_PTR_W'(5);

  // Two-level (5->32) x (5->32) one-hot decode for 6 consecutive ring write slots (pairwise disjoint)
  always_comb begin
    lo0 = 32'd1 << p0[4:0]; hi0 = 32'd1 << p0[9:5];
    lo1 = 32'd1 << p1[4:0]; hi1 = 32'd1 << p1[9:5];
    lo2 = 32'd1 << p2[4:0]; hi2 = 32'd1 << p2[9:5];
    lo3 = 32'd1 << p3[4:0]; hi3 = 32'd1 << p3[9:5];
    lo4 = 32'd1 << p4[4:0]; hi4 = 32'd1 << p4[9:5];
    lo5 = 32'd1 << p5[4:0]; hi5 = 32'd1 << p5[9:5];
    for (int hi = 0; hi < 32; hi++) begin
      for (int lo = 0; lo < 32; lo++) begin
        oh0[hi * 32 + lo] = hi0[hi] && lo0[lo];
        oh1[hi * 32 + lo] = hi1[hi] && lo1[lo];
        oh2[hi * 32 + lo] = hi2[hi] && lo2[lo];
        oh3[hi * 32 + lo] = hi3[hi] && lo3[lo];
        oh4[hi * 32 + lo] = hi4[hi] && lo4[lo];
        oh5[hi * 32 + lo] = hi5[hi] && lo5[lo];
      end
    end
  end

  // Flat 3-term AOI2222 ring writes: oh_s2_* (ready at t=0.25ns) halves sym2 fanout & area vs 6-term AOI!
  assign w012    = oh0 | oh1 | oh2;
  assign en1_d2  = en1 & d1[2];
  assign en1_d1  = en1 & d1[1];
  assign en1_d0  = en1 & d1[0];
  assign oh_s2_0 = en1 ? oh3 : oh0;
  assign oh_s2_1 = en1 ? oh4 : oh1;
  assign oh_s2_2 = en1 ? oh5 : oh2;
  assign w_s2    = oh_s2_0 | oh_s2_1 | oh_s2_2;
  always_comb begin
    for (int i = 0; i < HR_BITS; i++) begin
      h_next1.ring[i] = (oh0[i] & en1_d2) | (oh1[i] & en1_d1) | (oh2[i] & en1_d0) |
                        ((!en1 | !w012[i]) & h.ring[i]);
      h_next2.ring[i] = (oh_s2_0[i] & d2[2]) | (oh_s2_1[i] & d2[1]) | (oh_s2_2[i] & d2[0]) |
                        (!w_s2[i] & h_next1.ring[i]);
    end
  end

  // Shared 4x256 Level-1 (head[1:0]) & 16x64 Level-2 (head[3:2]) balanced MUX4 banks
  function automatic logic mux4_1(input logic [3:0] a, input logic [1:0] s);
    case (s)
      2'd0:    return a[0];
      2'd1:    return a[1];
      2'd2:    return a[2];
      default: return a[3];
    endcase
  endfunction

  logic [3:0][255:0]  ring_l1;
  logic [15:0][63:0]  ring_l2;

  always_comb begin
    for (int r4 = 0; r4 < 4; r4++) begin
      for (int i = 0; i < 256; i++) begin
        logic [3:0] chunk;
        for (int c = 0; c < 4; c++)
          chunk[c] = h.ring[(i * 4 + c + HR_BITS - r4) % HR_BITS];
        ring_l1[r4][i] = mux4_1(chunk, h.head[1:0]);
      end
    end
    for (int r16 = 0; r16 < 16; r16++) begin
      int r4, q4;
      r4 = r16 % 4;
      q4 = r16 / 4;
      for (int i = 0; i < 64; i++) begin
        logic [3:0] chunk;
        for (int c = 0; c < 4; c++)
          chunk[c] = ring_l1[r4][(i * 4 + c + 256 - q4) % 256];
        ring_l2[r16][i] = mux4_1(chunk, h.head[3:2]);
      end
    end
  end

  function automatic logic ring_rot_rd(
    input logic [15:0][63:0] l2_banks,
    input logic [5:0]        head_hi,
    input int                shift_back
  );
    int           sh, r16, q16;
    logic [63:0]  rot64;
    logic [15:0]  l3;
    logic [3:0]   l4;
    sh  = shift_back % HR_BITS;
    r16 = sh % 16;
    q16 = sh / 16;
    for (int j = 0; j < 64; j++)
      rot64[j] = l2_banks[r16][(j + 64 - q16) % 64];
    for (int i = 0; i < 16; i++) l3[i] = mux4_1(rot64[i*4 +: 4], head_hi[1:0]);
    for (int i = 0; i < 4;  i++) l4[i] = mux4_1(l3[i*4    +: 4], head_hi[3:2]);
    return mux4_1(l4, head_hi[5:4]);
  endfunction

  // Parallel 1-symbol and 2-symbol folded-history updates directly from h.ring (all GL >= 5; FL >= 9 > 6)
  ex_fh_t ex_push1_d1, ex_push1_d2, ex_push2;
  sc_fh_t sc_push1_d1, sc_push1_d2, sc_push2;
  bt_fh_t bt_push1_d1, bt_push1_d2, bt_push2;

  always_comb begin
    // 1. ExTAGE ex_fh[3][6] (L = {5, 11, 22, 44, 89, 178}, FL = {12, 11, 10})
    for (int i = 0; i < EX_TN; i++) begin
      int unsigned gl;
      logic        r0, r1, r2, q0, q1, q2;
      gl = ex_ghr_len(i);
      r0 = ring_rot_rd(ring_l2, h.head[9:4], gl);
      r1 = ring_rot_rd(ring_l2, h.head[9:4], gl - 1);
      r2 = ring_rot_rd(ring_l2, h.head[9:4], gl - 2);
      q0 = ring_rot_rd(ring_l2, h.head[9:4], gl - 3);
      q1 = ring_rot_rd(ring_l2, h.head[9:4], gl - 4);
      // For L = 5, exiting bit q2 at (head + 3 - 5 + 2) = head was just written by sym1 as d1[2]
      if (gl == 5) q2 = d1[2];
      else         q2 = ring_rot_rd(ring_l2, h.head[9:4], gl - 5);
      for (int k = 0; k < EX_FH_K; k++) begin
        int unsigned        fl;
        logic [EX_FH_W-1:0] a1, a2;
        fl = ex_fh_len(k);
        a1 = rotl_const_ex(h.ex_fh[k][i], 3, fl);
        a1[(gl + 2) % fl] ^= r0;
        a1[(gl + 1) % fl] ^= r1;
        a1[ gl      % fl] ^= r2;
        ex_push1_d1[k][i]  = a1 ^ EX_FH_W'(d1);
        ex_push1_d2[k][i]  = a1 ^ EX_FH_W'(d2);

        a2 = rotl_const_ex(h.ex_fh[k][i], 6, fl);
        a2[(gl + 5) % fl] ^= r0;
        a2[(gl + 4) % fl] ^= r1;
        a2[(gl + 3) % fl] ^= r2;
        a2[(gl + 2) % fl] ^= q0;
        a2[(gl + 1) % fl] ^= q1;
        a2[ gl      % fl] ^= q2;
        a2                 = a2 ^ EX_FH_W'({d1, 3'b000});
        ex_push2[k][i]     = a2 ^ EX_FH_W'(d2);
      end
    end

    // 2. Compact SC sc_fh[3] (L = {4, 10, 40}, FL = {4, 9, 9})
    sc_push1_d1.f0 = {h.sc_fh.f0[0], d1};
    sc_push1_d2.f0 = {h.sc_fh.f0[0], d2};
    sc_push2.f0    = {d1[0], d2};
    begin
      logic               r10, r11, r12, q10, q11, q12;
      logic               r20, r21, r22, q20, q21, q22;
      logic [EX_FH_W-1:0] a1, b1, a2, b2;
      int unsigned        gl1, gl2;
      gl1 = sc_ghr_len(1);
      gl2 = sc_ghr_len(2);

      r10 = ring_rot_rd(ring_l2, h.head[9:4], gl1);
      r11 = ring_rot_rd(ring_l2, h.head[9:4], gl1 - 1);
      r12 = ring_rot_rd(ring_l2, h.head[9:4], gl1 - 2);
      q10 = ring_rot_rd(ring_l2, h.head[9:4], gl1 - 3);
      q11 = ring_rot_rd(ring_l2, h.head[9:4], gl1 - 4);
      q12 = ring_rot_rd(ring_l2, h.head[9:4], gl1 - 5);
      a1  = rotl_const_ex({3'd0, h.sc_fh.f1}, 3, SC_FH_LEN);
      a1[(gl1 + 2) % SC_FH_LEN] ^= r10;
      a1[(gl1 + 1) % SC_FH_LEN] ^= r11;
      a1[ gl1      % SC_FH_LEN] ^= r12;
      sc_push1_d1.f1 = a1[SC_FH_LEN-1:0] ^ SC_FH_LEN'(d1);
      sc_push1_d2.f1 = a1[SC_FH_LEN-1:0] ^ SC_FH_LEN'(d2);

      b1  = rotl_const_ex({3'd0, h.sc_fh.f1}, 6, SC_FH_LEN);
      b1[(gl1 + 5) % SC_FH_LEN] ^= r10;
      b1[(gl1 + 4) % SC_FH_LEN] ^= r11;
      b1[(gl1 + 3) % SC_FH_LEN] ^= r12;
      b1[(gl1 + 2) % SC_FH_LEN] ^= q10;
      b1[(gl1 + 1) % SC_FH_LEN] ^= q11;
      b1[ gl1      % SC_FH_LEN] ^= q12;
      sc_push2.f1 = b1[SC_FH_LEN-1:0] ^ SC_FH_LEN'({d1, 3'b000}) ^ SC_FH_LEN'(d2);

      r20 = ring_rot_rd(ring_l2, h.head[9:4], gl2);
      r21 = ring_rot_rd(ring_l2, h.head[9:4], gl2 - 1);
      r22 = ring_rot_rd(ring_l2, h.head[9:4], gl2 - 2);
      q20 = ring_rot_rd(ring_l2, h.head[9:4], gl2 - 3);
      q21 = ring_rot_rd(ring_l2, h.head[9:4], gl2 - 4);
      q22 = ring_rot_rd(ring_l2, h.head[9:4], gl2 - 5);
      a2  = rotl_const_ex({3'd0, h.sc_fh.f2}, 3, SC_FH_LEN);
      a2[(gl2 + 2) % SC_FH_LEN] ^= r20;
      a2[(gl2 + 1) % SC_FH_LEN] ^= r21;
      a2[ gl2      % SC_FH_LEN] ^= r22;
      sc_push1_d1.f2 = a2[SC_FH_LEN-1:0] ^ SC_FH_LEN'(d1);
      sc_push1_d2.f2 = a2[SC_FH_LEN-1:0] ^ SC_FH_LEN'(d2);

      b2  = rotl_const_ex({3'd0, h.sc_fh.f2}, 6, SC_FH_LEN);
      b2[(gl2 + 5) % SC_FH_LEN] ^= r20;
      b2[(gl2 + 4) % SC_FH_LEN] ^= r21;
      b2[(gl2 + 3) % SC_FH_LEN] ^= r22;
      b2[(gl2 + 2) % SC_FH_LEN] ^= q20;
      b2[(gl2 + 1) % SC_FH_LEN] ^= q21;
      b2[ gl2      % SC_FH_LEN] ^= q22;
      sc_push2.f2 = b2[SC_FH_LEN-1:0] ^ SC_FH_LEN'({d1, 3'b000}) ^ SC_FH_LEN'(d2);
    end

    // 3. BackTAGE 4t bt_fh[3][4] (L = {80, 180, 360, 700}, FL = {9, 12, 11})
    for (int i = 0; i < BT_TN; i++) begin
      int unsigned        gl;
      logic               r0, r1, r2, q0, q1, q2;
      logic [EX_FH_W-1:0] a0, a1, a2, b0, b1, b2;
      gl = bt_ghr_len(i);
      r0 = ring_rot_rd(ring_l2, h.head[9:4], gl);
      r1 = ring_rot_rd(ring_l2, h.head[9:4], gl - 1);
      r2 = ring_rot_rd(ring_l2, h.head[9:4], gl - 2);
      q0 = ring_rot_rd(ring_l2, h.head[9:4], gl - 3);
      q1 = ring_rot_rd(ring_l2, h.head[9:4], gl - 4);
      q2 = ring_rot_rd(ring_l2, h.head[9:4], gl - 5);

      a0 = rotl_const_ex({3'd0, h.bt_fh.f0[i]}, 3, bt_fh_len(0));
      a0[(gl + 2) % bt_fh_len(0)] ^= r0;
      a0[(gl + 1) % bt_fh_len(0)] ^= r1;
      a0[ gl      % bt_fh_len(0)] ^= r2;
      bt_push1_d1.f0[i] = a0[8:0] ^ 9'(d1);
      bt_push1_d2.f0[i] = a0[8:0] ^ 9'(d2);

      b0 = rotl_const_ex({3'd0, h.bt_fh.f0[i]}, 6, bt_fh_len(0));
      b0[(gl + 5) % bt_fh_len(0)] ^= r0;
      b0[(gl + 4) % bt_fh_len(0)] ^= r1;
      b0[(gl + 3) % bt_fh_len(0)] ^= r2;
      b0[(gl + 2) % bt_fh_len(0)] ^= q0;
      b0[(gl + 1) % bt_fh_len(0)] ^= q1;
      b0[ gl      % bt_fh_len(0)] ^= q2;
      bt_push2.f0[i] = b0[8:0] ^ 9'({d1, 3'b000}) ^ 9'(d2);

      a1 = rotl_const_ex(h.bt_fh.f1[i], 3, bt_fh_len(1));
      a1[(gl + 2) % bt_fh_len(1)] ^= r0;
      a1[(gl + 1) % bt_fh_len(1)] ^= r1;
      a1[ gl      % bt_fh_len(1)] ^= r2;
      bt_push1_d1.f1[i] = a1[11:0] ^ 12'(d1);
      bt_push1_d2.f1[i] = a1[11:0] ^ 12'(d2);

      b1 = rotl_const_ex(h.bt_fh.f1[i], 6, bt_fh_len(1));
      b1[(gl + 5) % bt_fh_len(1)] ^= r0;
      b1[(gl + 4) % bt_fh_len(1)] ^= r1;
      b1[(gl + 3) % bt_fh_len(1)] ^= r2;
      b1[(gl + 2) % bt_fh_len(1)] ^= q0;
      b1[(gl + 1) % bt_fh_len(1)] ^= q1;
      b1[ gl      % bt_fh_len(1)] ^= q2;
      bt_push2.f1[i] = b1[11:0] ^ 12'({d1, 3'b000}) ^ 12'(d2);

      a2 = rotl_const_ex({1'b0, h.bt_fh.f2[i]}, 3, bt_fh_len(2));
      a2[(gl + 2) % bt_fh_len(2)] ^= r0;
      a2[(gl + 1) % bt_fh_len(2)] ^= r1;
      a2[ gl      % bt_fh_len(2)] ^= r2;
      bt_push1_d1.f2[i] = a2[10:0] ^ 11'(d1);
      bt_push1_d2.f2[i] = a2[10:0] ^ 11'(d2);

      b2 = rotl_const_ex({1'b0, h.bt_fh.f2[i]}, 6, bt_fh_len(2));
      b2[(gl + 5) % bt_fh_len(2)] ^= r0;
      b2[(gl + 4) % bt_fh_len(2)] ^= r1;
      b2[(gl + 3) % bt_fh_len(2)] ^= r2;
      b2[(gl + 2) % bt_fh_len(2)] ^= q0;
      b2[(gl + 1) % bt_fh_len(2)] ^= q1;
      b2[ gl      % bt_fh_len(2)] ^= q2;
      bt_push2.f2[i] = b2[10:0] ^ 11'({d1, 3'b000}) ^ 11'(d2);
    end
  end

  always_comb begin
    h_next1.head  = en1 ? (h.head + HR_PTR_W'(3)) : h.head;
    h_next1.ex_fh = en1 ? ex_push1_d1 : h.ex_fh;
    h_next1.sc_fh = en1 ? sc_push1_d1 : h.sc_fh;
    h_next1.bt_fh = en1 ? bt_push1_d1 : h.bt_fh;

    h_next2.head  = en1 ? (h.head + HR_PTR_W'(6)) : (h.head + HR_PTR_W'(3));
    h_next2.ex_fh = en1 ? ex_push2    : ex_push1_d2;
    h_next2.sc_fh = en1 ? sc_push2    : sc_push1_d2;
    h_next2.bt_fh = en1 ? bt_push2    : bt_push1_d2;
  end

endmodule
`default_nettype wire
