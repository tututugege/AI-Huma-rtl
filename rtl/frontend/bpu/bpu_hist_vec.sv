// Ref: front-end/BPU/BPU_pipe.h  HistRing::push (Unified GHR ring: ex_fh[3][6], sc_fh[3], bt_fh[3][4])
`default_nettype none

// Zero-shift t=0 FF-decoupled parallel history update for MAX_SYM = 1:
//   - Ring write masks (oh0/oh1/oh2) use 2-level pre-decode from pure FF h.head at t=0.
//   - Pre-decoded one-hot MUX4 ring reader with deduplicated overlapping table taps (33 unique).
//   - Late-arriving sym_n (en) and d[2:0] only hit 1 XOR2 + 2:1 mux (protecting pc_q -> u_spec critical path!).
module bpu_hist_vec import bpu_pkg::*; import bpu_stage_pkg::*; #(
  parameter int MAX_SYM = 1,
  parameter int DW      = 24
) (
  input  hist_t          h,
  input  logic [3:0]     sym_n,
  /* verilator lint_off UNUSEDSIGNAL */  // waiver: only d[2:0] used when MAX_SYM=1
  input  logic [DW-1:0]  d,
  /* verilator lint_on UNUSEDSIGNAL */
  output hist_t          h_next
);

  if (MAX_SYM != 1) begin : g_bad_max_sym
    $error("bpu_hist_vec: only MAX_SYM=1 is supported (got %0d)", MAX_SYM);
  end

  localparam int LO_W   = HR_PTR_W / 2;
  localparam int HI_W   = HR_PTR_W - LO_W;
  localparam int LO_N   = 1 << LO_W;
  localparam int HI_N   = 1 << HI_W;
  localparam int L1_N   = HR_BITS / 4;
  localparam int L2_N   = HR_BITS / 16;
  localparam int L3_N   = HR_BITS / 64;
  localparam int L4_N   = HR_BITS / 256;

  logic                en;
  logic [HR_PTR_W-1:0] p0, p1, p2, head_push;
  logic [LO_N-1:0]     lo0, lo1, lo2;
  logic [HI_N-1:0]     hi0, hi1, hi2;
  logic [HR_BITS-1:0]  oh0, oh1, oh2, w_any;
  logic                en_d2, en_d1, en_d0;

  assign en        = (sym_n != 4'd0);
  assign p0        = h.head;
  assign p1        = h.head + HR_PTR_W'(1);
  assign p2        = h.head + HR_PTR_W'(2);
  assign head_push = h.head + HR_PTR_W'(3);

  // Two-level one-hot decode for ring write slots (EXP-094 P0-3, zero barrel shifter)
  always_comb begin
    lo0 = LO_N'(1) << p0[LO_W-1:0];
    hi0 = HI_N'(1) << p0[HR_PTR_W-1:LO_W];
    lo1 = LO_N'(1) << p1[LO_W-1:0];
    hi1 = HI_N'(1) << p1[HR_PTR_W-1:LO_W];
    lo2 = LO_N'(1) << p2[LO_W-1:0];
    hi2 = HI_N'(1) << p2[HR_PTR_W-1:LO_W];
    for (int hi = 0; hi < HI_N; hi++) begin
      for (int lo = 0; lo < LO_N; lo++) begin
        oh0[hi * LO_N + lo] = hi0[hi] && lo0[lo];
        oh1[hi * LO_N + lo] = hi1[hi] && lo1[lo];
        oh2[hi * LO_N + lo] = hi2[hi] && lo2[lo];
      end
    end
  end

  // Flat 1-level AOI2222 ring write (oh0/oh1/oh2 strictly one-hot at t=0)
  assign w_any = oh0 | oh1 | oh2;
  assign en_d2 = en & d[2];
  assign en_d1 = en & d[1];
  assign en_d0 = en & d[0];
  always_comb begin
    for (int i = 0; i < HR_BITS; i++) begin
      h_next.ring[i] = (oh0[i] & en_d2) | (oh1[i] & en_d1) | (oh2[i] & en_d0) |
                       ((!en | !w_any[i]) & h.ring[i]);
    end
  end

  // Shared 4x(HR_BITS/4) Level-1 & 16x(HR_BITS/16) Level-2 balanced one-hot MUX4 banks
  function automatic logic mux4_oh(input logic [3:0] a, input logic [3:0] s_oh);
    return (a[0] & s_oh[0]) | (a[1] & s_oh[1]) | (a[2] & s_oh[2]) | (a[3] & s_oh[3]);
  endfunction

  logic [3:0]           s0_oh, s1_oh, s2_oh, s3_oh;
  logic [L4_N-1:0]      s4_oh;
  logic [3:0][L1_N-1:0] ring_l1;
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

  // t=0 pure-FF folded history base computation (GL >= 4 > 3 => exiting bits never depend on d[2:0])
  ex_fh_t ex_fh_push;
  sc_fh_t sc_fh_push;
  bt_fh_t bt_fh_push;

  always_comb begin
    logic [EX_TN-1:0][2:0] ex_r;
    // 1. ExTAGE ex_fh[3][6] (L = {5, 11, 22, 44, 89, 178})
    for (int i = 0; i < EX_TN; i++) begin
      ex_r[i][0] = ring_rot_rd(ring_l2, s2_oh, s3_oh, s4_oh, ex_ghr_len(i));
      ex_r[i][1] = ring_rot_rd(ring_l2, s2_oh, s3_oh, s4_oh, ex_ghr_len(i) - 1);
      ex_r[i][2] = ring_rot_rd(ring_l2, s2_oh, s3_oh, s4_oh, ex_ghr_len(i) - 2);
      for (int k = 0; k < EX_FH_K; k++) begin
        logic [EX_FH_W-1:0] acc;
        acc = rotl_const_ex(h.ex_fh[k][i], 3, ex_fh_len(k));
        acc[(ex_ghr_len(i) + 2) % ex_fh_len(k)] ^= ex_r[i][0];
        acc[(ex_ghr_len(i) + 1) % ex_fh_len(k)] ^= ex_r[i][1];
        acc[(ex_ghr_len(i))     % ex_fh_len(k)] ^= ex_r[i][2];
        ex_fh_push[k][i] = acc ^ EX_FH_W'(d[2:0]);
      end
    end

    // 2. Compact SC sc_fh[3] (L=4 exact shift reg; L=10 reuses ex[1] taps 10,9; L=40)
    sc_fh_push.f0 = {h.sc_fh.f0[0], d[2:0]};
    begin
      logic               r10, r11, r12, r20, r21, r22;
      logic [EX_FH_W-1:0] a1, a2;
      r10 = ex_r[1][1]; // shift 10 == ex_ghr_len(1) - 1
      r11 = ex_r[1][2]; // shift 9  == ex_ghr_len(1) - 2
      r12 = ring_rot_rd(ring_l2, s2_oh, s3_oh, s4_oh, sc_ghr_len(1) - 2);
      a1  = rotl_const_ex({3'd0, h.sc_fh.f1}, 3, SC_FH_LEN);
      a1[(sc_ghr_len(1) + 2) % SC_FH_LEN] ^= r10;
      a1[(sc_ghr_len(1) + 1) % SC_FH_LEN] ^= r11;
      a1[(sc_ghr_len(1))     % SC_FH_LEN] ^= r12;
      sc_fh_push.f1 = a1[SC_FH_LEN-1:0] ^ SC_FH_LEN'(d[2:0]);

      r20 = ring_rot_rd(ring_l2, s2_oh, s3_oh, s4_oh, sc_ghr_len(2));
      r21 = ring_rot_rd(ring_l2, s2_oh, s3_oh, s4_oh, sc_ghr_len(2) - 1);
      r22 = ring_rot_rd(ring_l2, s2_oh, s3_oh, s4_oh, sc_ghr_len(2) - 2);
      a2  = rotl_const_ex({3'd0, h.sc_fh.f2}, 3, SC_FH_LEN);
      a2[(sc_ghr_len(2) + 2) % SC_FH_LEN] ^= r20;
      a2[(sc_ghr_len(2) + 1) % SC_FH_LEN] ^= r21;
      a2[(sc_ghr_len(2))     % SC_FH_LEN] ^= r22;
      sc_fh_push.f2 = a2[SC_FH_LEN-1:0] ^ SC_FH_LEN'(d[2:0]);
    end

    // 3. BackTAGE 4t bt_fh[3][4] (L={80,180,360,700}; L=180 tap 178 reuses ex[5] tap 178)
    for (int i = 0; i < BT_TN; i++) begin
      logic               r0, r1, r2;
      logic [EX_FH_W-1:0] a0, a1, a2;
      r0 = ring_rot_rd(ring_l2, s2_oh, s3_oh, s4_oh, bt_ghr_len(i));
      r1 = ring_rot_rd(ring_l2, s2_oh, s3_oh, s4_oh, bt_ghr_len(i) - 1);
      r2 = (bt_ghr_len(i) == 180) ? ex_r[5][0]
                                  : ring_rot_rd(ring_l2, s2_oh, s3_oh, s4_oh, bt_ghr_len(i) - 2);

      a0 = rotl_const_ex({3'd0, h.bt_fh.f0[i]}, 3, bt_fh_len(0));
      a0[(bt_ghr_len(i) + 2) % bt_fh_len(0)] ^= r0;
      a0[(bt_ghr_len(i) + 1) % bt_fh_len(0)] ^= r1;
      a0[(bt_ghr_len(i))     % bt_fh_len(0)] ^= r2;
      bt_fh_push.f0[i] = a0[8:0] ^ 9'(d[2:0]);

      a1 = rotl_const_ex(h.bt_fh.f1[i], 3, bt_fh_len(1));
      a1[(bt_ghr_len(i) + 2) % bt_fh_len(1)] ^= r0;
      a1[(bt_ghr_len(i) + 1) % bt_fh_len(1)] ^= r1;
      a1[(bt_ghr_len(i))     % bt_fh_len(1)] ^= r2;
      bt_fh_push.f1[i] = a1[11:0] ^ 12'(d[2:0]);

      a2 = rotl_const_ex({1'b0, h.bt_fh.f2[i]}, 3, bt_fh_len(2));
      a2[(bt_ghr_len(i) + 2) % bt_fh_len(2)] ^= r0;
      a2[(bt_ghr_len(i) + 1) % bt_fh_len(2)] ^= r1;
      a2[(bt_ghr_len(i))     % bt_fh_len(2)] ^= r2;
      bt_fh_push.f2[i] = a2[10:0] ^ 11'(d[2:0]);
    end
  end

  always_comb begin
    h_next.head  = en ? head_push  : h.head;
    h_next.ex_fh = en ? ex_fh_push : h.ex_fh;
    h_next.sc_fh = en ? sc_fh_push : h.sc_fh;
    h_next.bt_fh = en ? bt_fh_push : h.bt_fh;
  end

endmodule
`default_nettype wire
