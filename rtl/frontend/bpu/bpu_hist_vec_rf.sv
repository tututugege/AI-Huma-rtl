// Ref: front-end/BPU/BPU_pipe.h  HistRing::push_phr (W2-S1: HR_BITS=512, FH13 2-copy + 8b PHR 1-or-2 push)
`default_nettype none

// Shared-MUX4 1-or-2 symbol overlapping-PHR history engine (standalone port-compatible primitive).
module bpu_hist_vec_rf import bpu_pkg::*; import bpu_stage_pkg::*; (
  input  hist_t             h,
  input  logic              en1,
  input  logic [HSYM_W-1:0] sym1,
  input  logic [HSYM_W-1:0] sym2,
  output hist_t             h_next1,
  output hist_t             h_next2
);

  localparam int LO_W = HR_PTR_W / 2;
  localparam int HI_W = HR_PTR_W - LO_W;
  localparam int LO_N = 1 << LO_W;
  localparam int HI_N = 1 << HI_W;
  localparam int L1_N = HR_BITS / 4;
  localparam int L2_N = HR_BITS / 16;
  localparam int L3_N = HR_BITS / 64;
  localparam int L4_N = HR_BITS / 256;

  logic [HSYM_W-1:0]      t8_1, t8_1_s2, t8_2;
  logic [10:0][LO_N-1:0]  lo_m;
  logic [10:0][HI_N-1:0]  hi_m;
  logic [7:0]             v1;
  logic [10:0]            v2;

  assign t8_1    = {h.tail8[4:0], 3'b000} ^ sym1;
  assign t8_1_s2 = {h.tail8[4:0], 3'b000} ^ sym2;
  assign t8_2    = {t8_1[4:0],    3'b000} ^ sym2;

  always_comb begin
    for (int k = 0; k < 11; k++) begin
      logic [HR_PTR_W-1:0] p;
      p       = h.head + HR_PTR_W'(k) - HR_PTR_W'(5);
      lo_m[k] = LO_N'(1) << p[LO_W-1:0];
      hi_m[k] = HI_N'(1) << p[HR_PTR_W-1:LO_W];
    end
    for (int k = 0; k < 8; k++) v1[k] = t8_1[7 - k];
    v2[0]  = en1 ? t8_1[7] : t8_1_s2[7];
    v2[1]  = en1 ? t8_1[6] : t8_1_s2[6];
    v2[2]  = en1 ? t8_1[5] : t8_1_s2[5];
    v2[3]  = en1 ? t8_2[7] : t8_1_s2[4];
    v2[4]  = en1 ? t8_2[6] : t8_1_s2[3];
    v2[5]  = en1 ? t8_2[5] : t8_1_s2[2];
    v2[6]  = en1 ? t8_2[4] : t8_1_s2[1];
    v2[7]  = en1 ? t8_2[3] : t8_1_s2[0];
    v2[8]  = t8_2[2];
    v2[9]  = t8_2[1];
    v2[10] = t8_2[0];

    for (int hi = 0; hi < HI_N; hi++) begin
      for (int lo = 0; lo < LO_N; lo++) begin
        logic [7:0]  m1;
        logic [10:0] m2;
        int          idx;
        idx = hi * LO_N + lo;
        for (int k = 0; k < 8;  k++) m1[k] = en1 && hi_m[k][hi] && lo_m[k][lo];
        for (int k = 0; k < 8;  k++) m2[k] = hi_m[k][hi] && lo_m[k][lo];
        for (int k = 8; k < 11; k++) m2[k] = en1 && hi_m[k][hi] && lo_m[k][lo];
        h_next1.ring[idx] = (|m1) ? (|(m1 & v1)) : h.ring[idx];
        h_next2.ring[idx] = (|m2) ? (|(m2 & v2)) : h.ring[idx];
      end
    end
  end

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

  ex_fh_t                ex_base1, ex_push1_d1, ex_push1_d2, ex_push2;
  sc_fh_t                sc_base1, sc_push1_d1, sc_push1_d2, sc_push2;
  bt_fh_t                bt_base1, bt_push1_d1, bt_push1_d2, bt_push2;
  logic [EX_TN-1:0][5:0] ex_tap;
  logic [5:0]            sc2_tap;
  logic [BT_TN-1:0][5:0] bt_tap;

  always_comb begin
    ex_tap = '0;
    for (int i = 1; i < EX_TN; i++) begin
      int unsigned gl;
      gl = ex_ghr_len(i);
      ex_tap[i][0] = ring_rot_rd(ring_l2, s2_oh, s3_oh, s4_oh, gl);
      ex_tap[i][1] = ring_rot_rd(ring_l2, s2_oh, s3_oh, s4_oh, gl - 1);
      ex_tap[i][2] = ring_rot_rd(ring_l2, s2_oh, s3_oh, s4_oh, gl - 2);
      if (i == 1) begin
        ex_tap[i][3] = h.tail8[7];
        ex_tap[i][4] = h.tail8[6];
        ex_tap[i][5] = h.tail8[5];
      end else begin
        ex_tap[i][3] = ring_rot_rd(ring_l2, s2_oh, s3_oh, s4_oh, gl - 3);
        ex_tap[i][4] = ring_rot_rd(ring_l2, s2_oh, s3_oh, s4_oh, gl - 4);
        ex_tap[i][5] = ring_rot_rd(ring_l2, s2_oh, s3_oh, s4_oh, gl - 5);
      end
    end
    sc2_tap[0] = ex_tap[3][4];
    sc2_tap[1] = ex_tap[3][5];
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

  always_comb begin
    for (int k = 0; k < EX_FH_K; k++) begin
      ex_base1[k][0]    = {6'd0, h.ex_fh[k][0][1:0], 3'b000};
      ex_push1_d1[k][0] = ex_base1[k][0] ^ {6'd0, sym1[4:0]};
    end
    for (int i = 1; i < EX_TN; i++) begin
      int unsigned gl;
      gl = ex_ghr_len(i);
      for (int k = 0; k < EX_FH_K; k++) begin
        int unsigned        fl;
        logic [EX_FH_W-1:0] a1;
        fl = ex_fh_len(k);
        a1 = rotl_const_ex(h.ex_fh[k][i], HSYM_SH, fl);
        a1[(gl + 2) % fl] ^= ex_tap[i][0];
        a1[(gl + 1) % fl] ^= ex_tap[i][1];
        a1[ gl      % fl] ^= ex_tap[i][2];
        ex_base1[k][i]    = a1;
        ex_push1_d1[k][i] = a1 ^ {3'b000, sym1};
      end
    end

    sc_base1.f0    = {h.sc_fh.f0[0], 3'b000};
    sc_push1_d1.f0 = sc_base1.f0 ^ sym1[3:0];
    begin
      logic [EX_FH_W-1:0] a1, a2;
      int unsigned        gl1, gl2;
      gl1 = sc_ghr_len(1);
      gl2 = sc_ghr_len(2);
      a1  = rotl_const_ex({2'd0, h.sc_fh.f1}, HSYM_SH, SC_FH_LEN);
      a1[(gl1 + 2) % SC_FH_LEN] ^= ex_tap[1][1];
      a1[(gl1 + 1) % SC_FH_LEN] ^= ex_tap[1][2];
      a1[ gl1      % SC_FH_LEN] ^= h.tail8[7];
      sc_base1.f1    = a1[SC_FH_LEN-1:0];
      sc_push1_d1.f1 = sc_base1.f1 ^ {1'b0, sym1};

      a2  = rotl_const_ex({2'd0, h.sc_fh.f2}, HSYM_SH, SC_FH_LEN);
      a2[(gl2 + 2) % SC_FH_LEN] ^= sc2_tap[0];
      a2[(gl2 + 1) % SC_FH_LEN] ^= sc2_tap[1];
      a2[ gl2      % SC_FH_LEN] ^= sc2_tap[2];
      sc_base1.f2    = a2[SC_FH_LEN-1:0];
      sc_push1_d1.f2 = sc_base1.f2 ^ {1'b0, sym1};
    end

    for (int i = 0; i < BT_TN; i++) begin
      int unsigned        gl;
      logic [EX_FH_W-1:0] a0, a1;
      gl = bt_ghr_len(i);
      a0 = rotl_const_ex({1'b0, h.bt_fh.f0[i]}, HSYM_SH, bt_fh_len(0));
      a0[(gl + 2) % bt_fh_len(0)] ^= bt_tap[i][0];
      a0[(gl + 1) % bt_fh_len(0)] ^= bt_tap[i][1];
      a0[ gl      % bt_fh_len(0)] ^= bt_tap[i][2];
      bt_base1.f0[i]    = a0[9:0];
      bt_push1_d1.f0[i] = a0[9:0] ^ {2'b00, sym1};

      a1 = rotl_const_ex(h.bt_fh.f1[i], HSYM_SH, bt_fh_len(1));
      a1[(gl + 2) % bt_fh_len(1)] ^= bt_tap[i][0];
      a1[(gl + 1) % bt_fh_len(1)] ^= bt_tap[i][1];
      a1[ gl      % bt_fh_len(1)] ^= bt_tap[i][2];
      bt_base1.f1[i]    = a1[10:0];
      bt_push1_d1.f1[i] = a1[10:0] ^ {3'b000, sym1};
    end
  end

  always_comb begin
    logic [10:0] r3_11;
    logic [9:0]  r3_10;
    logic [8:0]  r3_9;
    r3_11 = {sym1, 3'b000};
    r3_10 = {sym1[6:0], 2'b00, sym1[7]};
    r3_9  = {sym1[5:0], 1'b0,  sym1[7:6]};

    for (int k = 0; k < EX_FH_K; k++) begin
      ex_push1_d2[k][0] = ex_base1[k][0] ^ {6'd0, sym2[4:0]};
      ex_push2[k][0]    = {6'd0, sym1[1:0], 3'b000} ^ {6'd0, sym2[4:0]};
    end
    for (int i = 1; i < EX_TN; i++) begin
      int unsigned gl;
      gl = ex_ghr_len(i);
      for (int k = 0; k < EX_FH_K; k++) begin
        int unsigned        fl;
        logic [EX_FH_W-1:0] a2, fp1_r3;
        fl                = ex_fh_len(k);
        fp1_r3            = (k == 0) ? r3_11 : {1'b0, r3_10};
        ex_push1_d2[k][i] = ex_base1[k][i] ^ {3'b000, sym2};
        a2 = rotl_const_ex(h.ex_fh[k][i], 6, fl);
        a2[(gl + 5) % fl] ^= ex_tap[i][0];
        a2[(gl + 4) % fl] ^= ex_tap[i][1];
        a2[(gl + 3) % fl] ^= ex_tap[i][2];
        a2[(gl + 2) % fl] ^= ex_tap[i][3];
        a2[(gl + 1) % fl] ^= ex_tap[i][4];
        a2[ gl      % fl] ^= ex_tap[i][5];
        ex_push2[k][i]     = a2 ^ fp1_r3 ^ {3'b000, sym2};
      end
    end

    sc_push1_d2.f0 = sc_base1.f0 ^ sym2[3:0];
    sc_push2.f0    = {sym1[0], 3'b000} ^ sym2[3:0];
    sc_push1_d2.f1 = sc_base1.f1 ^ {1'b0, sym2};
    sc_push1_d2.f2 = sc_base1.f2 ^ {1'b0, sym2};
    begin
      logic [EX_FH_W-1:0] b1, b2;
      int unsigned        gl1, gl2;
      gl1 = sc_ghr_len(1);
      gl2 = sc_ghr_len(2);
      b1  = rotl_const_ex({2'd0, h.sc_fh.f1}, 6, SC_FH_LEN);
      b1[(gl1 + 5) % SC_FH_LEN] ^= ex_tap[1][1];
      b1[(gl1 + 4) % SC_FH_LEN] ^= ex_tap[1][2];
      b1[(gl1 + 3) % SC_FH_LEN] ^= h.tail8[7];
      b1[(gl1 + 2) % SC_FH_LEN] ^= h.tail8[6];
      b1[(gl1 + 1) % SC_FH_LEN] ^= h.tail8[5];
      b1[ gl1      % SC_FH_LEN] ^= (h.tail8[4] ^ sym1[7]);
      sc_push2.f1 = b1[SC_FH_LEN-1:0] ^ r3_9 ^ {1'b0, sym2};

      b2  = rotl_const_ex({2'd0, h.sc_fh.f2}, 6, SC_FH_LEN);
      b2[(gl2 + 5) % SC_FH_LEN] ^= sc2_tap[0];
      b2[(gl2 + 4) % SC_FH_LEN] ^= sc2_tap[1];
      b2[(gl2 + 3) % SC_FH_LEN] ^= sc2_tap[2];
      b2[(gl2 + 2) % SC_FH_LEN] ^= sc2_tap[3];
      b2[(gl2 + 1) % SC_FH_LEN] ^= sc2_tap[4];
      b2[ gl2      % SC_FH_LEN] ^= sc2_tap[5];
      sc_push2.f2 = b2[SC_FH_LEN-1:0] ^ r3_9 ^ {1'b0, sym2};
    end

    for (int i = 0; i < BT_TN; i++) begin
      int unsigned        gl;
      logic [EX_FH_W-1:0] b0, b1;
      gl = bt_ghr_len(i);
      bt_push1_d2.f0[i] = bt_base1.f0[i] ^ {2'b00, sym2};
      bt_push1_d2.f1[i] = bt_base1.f1[i] ^ {3'b000, sym2};

      b0 = rotl_const_ex({1'b0, h.bt_fh.f0[i]}, 6, bt_fh_len(0));
      b0[(gl + 5) % bt_fh_len(0)] ^= bt_tap[i][0];
      b0[(gl + 4) % bt_fh_len(0)] ^= bt_tap[i][1];
      b0[(gl + 3) % bt_fh_len(0)] ^= bt_tap[i][2];
      b0[(gl + 2) % bt_fh_len(0)] ^= bt_tap[i][3];
      b0[(gl + 1) % bt_fh_len(0)] ^= bt_tap[i][4];
      b0[ gl      % bt_fh_len(0)] ^= bt_tap[i][5];
      bt_push2.f0[i] = b0[9:0] ^ r3_10 ^ {2'b00, sym2};

      b1 = rotl_const_ex(h.bt_fh.f1[i], 6, bt_fh_len(1));
      b1[(gl + 5) % bt_fh_len(1)] ^= bt_tap[i][0];
      b1[(gl + 4) % bt_fh_len(1)] ^= bt_tap[i][1];
      b1[(gl + 3) % bt_fh_len(1)] ^= bt_tap[i][2];
      b1[(gl + 2) % bt_fh_len(1)] ^= bt_tap[i][3];
      b1[(gl + 1) % bt_fh_len(1)] ^= bt_tap[i][4];
      b1[ gl      % bt_fh_len(1)] ^= bt_tap[i][5];
      bt_push2.f1[i] = b1[10:0] ^ r3_11 ^ {3'b000, sym2};
    end
  end

  assign h_next1.head  = en1 ? (h.head + HR_PTR_W'(HSYM_SH)) : h.head;
  assign h_next1.tail8 = en1 ? t8_1 : h.tail8;
  assign h_next1.ex_fh = en1 ? ex_push1_d1 : h.ex_fh;
  assign h_next1.sc_fh = en1 ? sc_push1_d1 : h.sc_fh;
  assign h_next1.bt_fh = en1 ? bt_push1_d1 : h.bt_fh;

  assign h_next2.head  = en1 ? (h.head + HR_PTR_W'(6)) : (h.head + HR_PTR_W'(HSYM_SH));
  assign h_next2.tail8 = en1 ? t8_2        : t8_1_s2;
  assign h_next2.ex_fh = en1 ? ex_push2    : ex_push1_d2;
  assign h_next2.sc_fh = en1 ? sc_push2    : sc_push1_d2;
  assign h_next2.bt_fh = en1 ? bt_push2    : bt_push1_d2;

endmodule
`default_nettype wire
