// Ref: front-end/BPU/BPU_pipe.h  HistRing::push (Unified GHR ring: 0/1 + mandatory 2nd symbol for refetch/ovr)
`default_nettype none

// Shared-MUX4 1-or-2 symbol history engine (shared by override + refetch inside bpu_spec):
//   - Pre-decoded one-hot MUX4 banks parameterized over HR_BITS (supports 1024b & Wave 2 512b).
//   - Deduplicates all 12 overlapping table ring taps across ExTAGE/SC/BackTAGE (71 -> 59 unique reads).
//   - Computes BOTH h_next1 (0 or 1 push of sym1) AND h_next2 (h_next1 pushed by sym2) directly from h.ring.
module bpu_hist_vec_rf import bpu_pkg::*; import bpu_stage_pkg::*; (
  input  hist_t             h,
  input  logic              en1,
  input  logic [HSYM_W-1:0] sym1,
  input  logic [HSYM_W-1:0] sym2,
  output hist_t             h_next1,
  output hist_t             h_next2
);

  localparam int LO_W   = HR_PTR_W / 2;
  localparam int HI_W   = HR_PTR_W - LO_W;
  localparam int LO_N   = 1 << LO_W;
  localparam int HI_N   = 1 << HI_W;
  localparam int L1_N   = HR_BITS / 4;
  localparam int L2_N   = HR_BITS / 16;
  localparam int L3_N   = HR_BITS / 64;
  localparam int L4_N   = HR_BITS / 256;

  logic [2:0]          d1, d2;
  logic [HR_PTR_W-1:0] p0, p1, p2, p3, p4, p5;
  logic [LO_N-1:0]     lo0, lo1, lo2, lo3, lo4, lo5;
  logic [HI_N-1:0]     hi0, hi1, hi2, hi3, hi4, hi5;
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

  // Two-level one-hot decode for 6 consecutive ring write slots (pairwise disjoint)
  always_comb begin
    lo0 = LO_N'(1) << p0[LO_W-1:0]; hi0 = HI_N'(1) << p0[HR_PTR_W-1:LO_W];
    lo1 = LO_N'(1) << p1[LO_W-1:0]; hi1 = HI_N'(1) << p1[HR_PTR_W-1:LO_W];
    lo2 = LO_N'(1) << p2[LO_W-1:0]; hi2 = HI_N'(1) << p2[HR_PTR_W-1:LO_W];
    lo3 = LO_N'(1) << p3[LO_W-1:0]; hi3 = HI_N'(1) << p3[HR_PTR_W-1:LO_W];
    lo4 = LO_N'(1) << p4[LO_W-1:0]; hi4 = HI_N'(1) << p4[HR_PTR_W-1:LO_W];
    lo5 = LO_N'(1) << p5[LO_W-1:0]; hi5 = HI_N'(1) << p5[HR_PTR_W-1:LO_W];
    for (int hi = 0; hi < HI_N; hi++) begin
      for (int lo = 0; lo < LO_N; lo++) begin
        oh0[hi * LO_N + lo] = hi0[hi] && lo0[lo];
        oh1[hi * LO_N + lo] = hi1[hi] && lo1[lo];
        oh2[hi * LO_N + lo] = hi2[hi] && lo2[lo];
        oh3[hi * LO_N + lo] = hi3[hi] && lo3[lo];
        oh4[hi * LO_N + lo] = hi4[hi] && lo4[lo];
        oh5[hi * LO_N + lo] = hi5[hi] && lo5[lo];
      end
    end
  end

  // Flat 3-term AOI2222 ring writes (kept for standalone port compatibility; dead-stripped in bpu_spec)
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

  // Shared balanced one-hot MUX4 banks
  function automatic logic mux4_oh(input logic [3:0] a, input logic [3:0] s_oh);
    return (a[0] & s_oh[0]) | (a[1] & s_oh[1]) | (a[2] & s_oh[2]) | (a[3] & s_oh[3]);
  endfunction

  logic [3:0]            s0_oh, s1_oh, s2_oh, s3_oh;
  logic [L4_N-1:0]       s4_oh;
  logic [3:0][L1_N-1:0]  ring_l1;
  logic [15:0][L2_N-1:0] ring_l2;

  assign s0_oh = 4'd1 << h.head[1:0];
  assign s1_oh = 4'd1 << h.head[3:2];
  assign s2_oh = 4'd1 << h.head[5:4];
  assign s3_oh = 4'd1 << h.head[7:6];
  assign s4_oh = L4_N'(1) << h.head[HR_PTR_W-1:8];

  always_comb begin
    for (int r4 = 0; r4 < 4; r4++) begin
      for (int i = 0; i < L1_N; i++) begin
        logic [3:0] chunk;
        for (int c = 0; c < 4; c++)
          chunk[c] = h.ring[(i * 4 + c + HR_BITS - r4) % HR_BITS];
        ring_l1[r4][i] = mux4_oh(chunk, s0_oh);
      end
    end
    for (int r16 = 0; r16 < 16; r16++) begin
      int r4, q4;
      r4 = r16 % 4;
      q4 = r16 / 4;
      for (int i = 0; i < L2_N; i++) begin
        logic [3:0] chunk;
        for (int c = 0; c < 4; c++)
          chunk[c] = ring_l1[r4][(i * 4 + c + L1_N - q4) % L1_N];
        ring_l2[r16][i] = mux4_oh(chunk, s1_oh);
      end
    end
  end

  function automatic logic ring_rot_rd(
    input logic [15:0][L2_N-1:0] l2_banks,
    input logic [3:0]            oh2_s,
    input logic [3:0]            oh3_s,
    input logic [L4_N-1:0]       oh4_s,
    input int                    shift_back
  );
    int              sh, r16, q16;
    logic [L2_N-1:0] rot_l2;
    logic [L3_N-1:0] l3;
    logic [L4_N-1:0] l4;
    logic            res;
    sh  = shift_back % HR_BITS;
    r16 = sh % 16;
    q16 = sh / 16;
    for (int j = 0; j < L2_N; j++)
      rot_l2[j] = l2_banks[r16][(j + L2_N - q16) % L2_N];
    for (int i = 0; i < L3_N; i++) l3[i] = mux4_oh(rot_l2[i*4 +: 4], oh2_s);
    for (int i = 0; i < L4_N; i++) l4[i] = mux4_oh(l3[i*4     +: 4], oh3_s);
    res = 1'b0;
    for (int i = 0; i < L4_N; i++) res |= (l4[i] & oh4_s[i]);
    return res;
  endfunction

  // Parallel 1-symbol and 2-symbol folded-history updates directly from h.ring (deduplicated taps!)
  // Split into d1-only (ex_push1_d1 -> h_next1) vs d2-dependent (push1_d2/push2 -> h_next2) to avoid
  // false block-level combinational loops in Verilator when h_next1 feeds downstream logic driving sym2.
  ex_fh_t ex_base1, ex_push1_d1, ex_push1_d2, ex_push2;
  sc_fh_t sc_base1, sc_push1_d1, sc_push1_d2, sc_push2;
  bt_fh_t bt_base1, bt_push1_d1, bt_push1_d2, bt_push2;
  logic [EX_TN-1:0][5:0] ex_tap;
  logic [5:0]            sc2_tap;
  logic [BT_TN-1:0][5:0] bt_tap;

  always_comb begin
    for (int i = 0; i < EX_TN; i++) begin
      int unsigned gl;
      gl = ex_ghr_len(i);
      ex_tap[i][0] = ring_rot_rd(ring_l2, s2_oh, s3_oh, s4_oh, gl);
      ex_tap[i][1] = ring_rot_rd(ring_l2, s2_oh, s3_oh, s4_oh, gl - 1);
      ex_tap[i][2] = ring_rot_rd(ring_l2, s2_oh, s3_oh, s4_oh, gl - 2);
      ex_tap[i][3] = ring_rot_rd(ring_l2, s2_oh, s3_oh, s4_oh, gl - 3);
      ex_tap[i][4] = ring_rot_rd(ring_l2, s2_oh, s3_oh, s4_oh, gl - 4);
      if (gl == 5) ex_tap[i][5] = d1[2];
      else         ex_tap[i][5] = ring_rot_rd(ring_l2, s2_oh, s3_oh, s4_oh, gl - 5);
    end
    sc2_tap[0] = ex_tap[3][4]; // 40 == ex_ghr_len(3) - 4
    sc2_tap[1] = ex_tap[3][5]; // 39 == ex_ghr_len(3) - 5
    sc2_tap[2] = ring_rot_rd(ring_l2, s2_oh, s3_oh, s4_oh, sc_ghr_len(2) - 2);
    sc2_tap[3] = ring_rot_rd(ring_l2, s2_oh, s3_oh, s4_oh, sc_ghr_len(2) - 3);
    sc2_tap[4] = ring_rot_rd(ring_l2, s2_oh, s3_oh, s4_oh, sc_ghr_len(2) - 4);
    sc2_tap[5] = ring_rot_rd(ring_l2, s2_oh, s3_oh, s4_oh, sc_ghr_len(2) - 5);
    for (int i = 0; i < BT_TN; i++) begin
      int unsigned gl;
      gl = bt_ghr_len(i);
      bt_tap[i][0] = ring_rot_rd(ring_l2, s2_oh, s3_oh, s4_oh, gl);
      bt_tap[i][1] = ring_rot_rd(ring_l2, s2_oh, s3_oh, s4_oh, gl - 1);
      if (gl == 180) begin
        bt_tap[i][2] = ex_tap[5][0];
        bt_tap[i][3] = ex_tap[5][1];
        bt_tap[i][4] = ex_tap[5][2];
        bt_tap[i][5] = ex_tap[5][3];
      end else begin
        bt_tap[i][2] = ring_rot_rd(ring_l2, s2_oh, s3_oh, s4_oh, gl - 2);
        bt_tap[i][3] = ring_rot_rd(ring_l2, s2_oh, s3_oh, s4_oh, gl - 3);
        bt_tap[i][4] = ring_rot_rd(ring_l2, s2_oh, s3_oh, s4_oh, gl - 4);
        bt_tap[i][5] = ring_rot_rd(ring_l2, s2_oh, s3_oh, s4_oh, gl - 5);
      end
    end
  end

  // 1-symbol base + d1 push (ZERO dependency on sym2 / d2!)
  always_comb begin
    for (int i = 0; i < EX_TN; i++) begin
      int unsigned gl;
      gl = ex_ghr_len(i);
      for (int k = 0; k < EX_FH_K; k++) begin
        int unsigned        fl;
        logic [EX_FH_W-1:0] a1;
        fl = ex_fh_len(k);
        a1 = rotl_const_ex(h.ex_fh[k][i], 3, fl);
        a1[(gl + 2) % fl] ^= ex_tap[i][0];
        a1[(gl + 1) % fl] ^= ex_tap[i][1];
        a1[ gl      % fl] ^= ex_tap[i][2];
        ex_base1[k][i]     = a1;
        ex_push1_d1[k][i]  = a1 ^ EX_FH_W'(d1);
      end
    end

    sc_base1.f0    = {h.sc_fh.f0[0], 3'b000};
    sc_push1_d1.f0 = {h.sc_fh.f0[0], d1};
    begin
      logic [EX_FH_W-1:0] a1, a2;
      int unsigned        gl1, gl2;
      gl1 = sc_ghr_len(1);
      gl2 = sc_ghr_len(2);
      a1  = rotl_const_ex({3'd0, h.sc_fh.f1}, 3, SC_FH_LEN);
      a1[(gl1 + 2) % SC_FH_LEN] ^= ex_tap[1][1];
      a1[(gl1 + 1) % SC_FH_LEN] ^= ex_tap[1][2];
      a1[ gl1      % SC_FH_LEN] ^= ex_tap[1][3];
      sc_base1.f1    = a1[SC_FH_LEN-1:0];
      sc_push1_d1.f1 = sc_base1.f1 ^ SC_FH_LEN'(d1);

      a2  = rotl_const_ex({3'd0, h.sc_fh.f2}, 3, SC_FH_LEN);
      a2[(gl2 + 2) % SC_FH_LEN] ^= sc2_tap[0];
      a2[(gl2 + 1) % SC_FH_LEN] ^= sc2_tap[1];
      a2[ gl2      % SC_FH_LEN] ^= sc2_tap[2];
      sc_base1.f2    = a2[SC_FH_LEN-1:0];
      sc_push1_d1.f2 = sc_base1.f2 ^ SC_FH_LEN'(d1);
    end

    for (int i = 0; i < BT_TN; i++) begin
      int unsigned        gl;
      logic [EX_FH_W-1:0] a0, a1, a2;
      gl = bt_ghr_len(i);
      a0 = rotl_const_ex({3'd0, h.bt_fh.f0[i]}, 3, bt_fh_len(0));
      a0[(gl + 2) % bt_fh_len(0)] ^= bt_tap[i][0];
      a0[(gl + 1) % bt_fh_len(0)] ^= bt_tap[i][1];
      a0[ gl      % bt_fh_len(0)] ^= bt_tap[i][2];
      bt_base1.f0[i]    = a0[8:0];
      bt_push1_d1.f0[i] = a0[8:0] ^ 9'(d1);

      a1 = rotl_const_ex(h.bt_fh.f1[i], 3, bt_fh_len(1));
      a1[(gl + 2) % bt_fh_len(1)] ^= bt_tap[i][0];
      a1[(gl + 1) % bt_fh_len(1)] ^= bt_tap[i][1];
      a1[ gl      % bt_fh_len(1)] ^= bt_tap[i][2];
      bt_base1.f1[i]    = a1[11:0];
      bt_push1_d1.f1[i] = a1[11:0] ^ 12'(d1);

      a2 = rotl_const_ex({1'b0, h.bt_fh.f2[i]}, 3, bt_fh_len(2));
      a2[(gl + 2) % bt_fh_len(2)] ^= bt_tap[i][0];
      a2[(gl + 1) % bt_fh_len(2)] ^= bt_tap[i][1];
      a2[ gl      % bt_fh_len(2)] ^= bt_tap[i][2];
      bt_base1.f2[i]    = a2[10:0];
      bt_push1_d1.f2[i] = a2[10:0] ^ 11'(d1);
    end
  end

  // 2-symbol & sym2 push (only drives h_next2)
  always_comb begin
    for (int i = 0; i < EX_TN; i++) begin
      int unsigned gl;
      gl = ex_ghr_len(i);
      for (int k = 0; k < EX_FH_K; k++) begin
        int unsigned        fl;
        logic [EX_FH_W-1:0] a2;
        fl = ex_fh_len(k);
        ex_push1_d2[k][i] = ex_base1[k][i] ^ EX_FH_W'(d2);
        a2 = rotl_const_ex(h.ex_fh[k][i], 6, fl);
        a2[(gl + 5) % fl] ^= ex_tap[i][0];
        a2[(gl + 4) % fl] ^= ex_tap[i][1];
        a2[(gl + 3) % fl] ^= ex_tap[i][2];
        a2[(gl + 2) % fl] ^= ex_tap[i][3];
        a2[(gl + 1) % fl] ^= ex_tap[i][4];
        a2[ gl      % fl] ^= ex_tap[i][5];
        ex_push2[k][i]     = a2 ^ EX_FH_W'({d1, 3'b000}) ^ EX_FH_W'(d2);
      end
    end

    sc_push1_d2.f0 = {sc_base1.f0[3], d2};
    sc_push2.f0    = {d1[0], d2};
    sc_push1_d2.f1 = sc_base1.f1 ^ SC_FH_LEN'(d2);
    sc_push1_d2.f2 = sc_base1.f2 ^ SC_FH_LEN'(d2);
    begin
      logic [EX_FH_W-1:0] b1, b2;
      int unsigned        gl1, gl2;
      gl1 = sc_ghr_len(1);
      gl2 = sc_ghr_len(2);
      b1  = rotl_const_ex({3'd0, h.sc_fh.f1}, 6, SC_FH_LEN);
      b1[(gl1 + 5) % SC_FH_LEN] ^= ex_tap[1][1];
      b1[(gl1 + 4) % SC_FH_LEN] ^= ex_tap[1][2];
      b1[(gl1 + 3) % SC_FH_LEN] ^= ex_tap[1][3];
      b1[(gl1 + 2) % SC_FH_LEN] ^= ex_tap[1][4];
      b1[(gl1 + 1) % SC_FH_LEN] ^= ex_tap[1][5];
      b1[ gl1      % SC_FH_LEN] ^= ex_tap[0][0];
      sc_push2.f1 = b1[SC_FH_LEN-1:0] ^ SC_FH_LEN'({d1, 3'b000}) ^ SC_FH_LEN'(d2);

      b2  = rotl_const_ex({3'd0, h.sc_fh.f2}, 6, SC_FH_LEN);
      b2[(gl2 + 5) % SC_FH_LEN] ^= sc2_tap[0];
      b2[(gl2 + 4) % SC_FH_LEN] ^= sc2_tap[1];
      b2[(gl2 + 3) % SC_FH_LEN] ^= sc2_tap[2];
      b2[(gl2 + 2) % SC_FH_LEN] ^= sc2_tap[3];
      b2[(gl2 + 1) % SC_FH_LEN] ^= sc2_tap[4];
      b2[ gl2      % SC_FH_LEN] ^= sc2_tap[5];
      sc_push2.f2 = b2[SC_FH_LEN-1:0] ^ SC_FH_LEN'({d1, 3'b000}) ^ SC_FH_LEN'(d2);
    end

    for (int i = 0; i < BT_TN; i++) begin
      int unsigned        gl;
      logic [EX_FH_W-1:0] b0, b1, b2;
      gl = bt_ghr_len(i);
      bt_push1_d2.f0[i] = bt_base1.f0[i] ^ 9'(d2);
      bt_push1_d2.f1[i] = bt_base1.f1[i] ^ 12'(d2);
      bt_push1_d2.f2[i] = bt_base1.f2[i] ^ 11'(d2);

      b0 = rotl_const_ex({3'd0, h.bt_fh.f0[i]}, 6, bt_fh_len(0));
      b0[(gl + 5) % bt_fh_len(0)] ^= bt_tap[i][0];
      b0[(gl + 4) % bt_fh_len(0)] ^= bt_tap[i][1];
      b0[(gl + 3) % bt_fh_len(0)] ^= bt_tap[i][2];
      b0[(gl + 2) % bt_fh_len(0)] ^= bt_tap[i][3];
      b0[(gl + 1) % bt_fh_len(0)] ^= bt_tap[i][4];
      b0[ gl      % bt_fh_len(0)] ^= bt_tap[i][5];
      bt_push2.f0[i] = b0[8:0] ^ 9'({d1, 3'b000}) ^ 9'(d2);

      b1 = rotl_const_ex(h.bt_fh.f1[i], 6, bt_fh_len(1));
      b1[(gl + 5) % bt_fh_len(1)] ^= bt_tap[i][0];
      b1[(gl + 4) % bt_fh_len(1)] ^= bt_tap[i][1];
      b1[(gl + 3) % bt_fh_len(1)] ^= bt_tap[i][2];
      b1[(gl + 2) % bt_fh_len(1)] ^= bt_tap[i][3];
      b1[(gl + 1) % bt_fh_len(1)] ^= bt_tap[i][4];
      b1[ gl      % bt_fh_len(1)] ^= bt_tap[i][5];
      bt_push2.f1[i] = b1[11:0] ^ 12'({d1, 3'b000}) ^ 12'(d2);

      b2 = rotl_const_ex({1'b0, h.bt_fh.f2[i]}, 6, bt_fh_len(2));
      b2[(gl + 5) % bt_fh_len(2)] ^= bt_tap[i][0];
      b2[(gl + 4) % bt_fh_len(2)] ^= bt_tap[i][1];
      b2[(gl + 3) % bt_fh_len(2)] ^= bt_tap[i][2];
      b2[(gl + 2) % bt_fh_len(2)] ^= bt_tap[i][3];
      b2[(gl + 1) % bt_fh_len(2)] ^= bt_tap[i][4];
      b2[ gl      % bt_fh_len(2)] ^= bt_tap[i][5];
      bt_push2.f2[i] = b2[10:0] ^ 11'({d1, 3'b000}) ^ 11'(d2);
    end
  end

  assign h_next1.head  = en1 ? (h.head + HR_PTR_W'(3)) : h.head;
  assign h_next1.ex_fh = en1 ? ex_push1_d1 : h.ex_fh;
  assign h_next1.sc_fh = en1 ? sc_push1_d1 : h.sc_fh;
  assign h_next1.bt_fh = en1 ? bt_push1_d1 : h.bt_fh;

  assign h_next2.head  = en1 ? (h.head + HR_PTR_W'(6)) : (h.head + HR_PTR_W'(3));
  assign h_next2.ex_fh = en1 ? ex_push2    : ex_push1_d2;
  assign h_next2.sc_fh = en1 ? sc_push2    : sc_push1_d2;
  assign h_next2.bt_fh = en1 ? bt_push2    : bt_push1_d2;

endmodule
`default_nettype wire
