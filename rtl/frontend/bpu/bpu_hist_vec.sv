// Ref: front-end/BPU/BPU_pipe.h  HistRing::push_phr (W2-S1: HR_BITS=512, FH13 2-copy + 8b PHR sh=3)
`default_nettype none

// Zero-shift t=0 FF-decoupled parallel overlapping-PHR history update for MAX_SYM = 1:
//   - Ring write masks (oh0..oh7 for head-5..head+2) use 2-level pre-decode from pure FF h.head at t=0.
//   - Pre-decoded one-hot MUX4 ring reader parameterized over HR_BITS (4 levels for HR_BITS=512).
module bpu_hist_vec import bpu_pkg::*; import bpu_stage_pkg::*; #(
  parameter int MAX_SYM = 1,
  parameter int DW      = 24
) (
  input  hist_t          h,
  input  logic [3:0]     sym_n,
  /* verilator lint_off UNUSEDSIGNAL */  // waiver: only d[7:0] used when MAX_SYM=1
  input  logic [DW-1:0]  d,
  /* verilator lint_on UNUSEDSIGNAL */
  output hist_t          h_next
);

  if (MAX_SYM != 1) begin : g_bad_max_sym
    $error("bpu_hist_vec: only MAX_SYM=1 is supported (got %0d)", MAX_SYM);
  end

  localparam int LO_W = HR_PTR_W / 2;
  localparam int HI_W = HR_PTR_W - LO_W;
  localparam int LO_N = 1 << LO_W;
  localparam int HI_N = 1 << HI_W;
  localparam int L1_N = HR_BITS / 4;
  localparam int L2_N = HR_BITS / 16;
  localparam int L3_N = HR_BITS / 64;
  localparam int L4_N = HR_BITS / 256;

  logic                  en;
  logic [HR_PTR_W-1:0]   head_push;
  logic [HSYM_W-1:0]     fp, tail8_push;
  logic [7:0][LO_N-1:0]  lo_m;
  logic [7:0][HI_N-1:0]  hi_m;
  logic [7:0]            v_q1;

  assign en         = (sym_n != 4'd0);
  assign fp         = d[HSYM_W-1:0];
  assign head_push  = h.head + HR_PTR_W'(HSYM_SH);
  assign tail8_push = {h.tail8[4:0], 3'b000} ^ fp;

  always_comb begin
    for (int k = 0; k < 8; k++) begin
      logic [HR_PTR_W-1:0] p;
      p       = h.head + HR_PTR_W'(k) - HR_PTR_W'(5);
      lo_m[k] = LO_N'(1) << p[LO_W-1:0];
      hi_m[k] = en ? (HI_N'(1) << p[HR_PTR_W-1:LO_W]) : '0;
      v_q1[k] = tail8_push[7 - k];
    end
    for (int hi = 0; hi < HI_N; hi++) begin
      for (int lo = 0; lo < LO_N; lo++) begin
        logic [7:0] om;
        int         idx;
        idx = hi * LO_N + lo;
        for (int k = 0; k < 8; k++) om[k] = hi_m[k][hi] & lo_m[k][lo];
        h_next.ring[idx] = (|om) ? (|(om & v_q1)) : h.ring[idx];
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

  ex_fh_t ex_fh_push;
  sc_fh_t sc_fh_push;
  bt_fh_t bt_fh_push;

  always_comb begin
    logic [EX_TN-1:0][2:0] ex_r;
    ex_r = '0;
    for (int k = 0; k < EX_FH_K; k++)
      ex_fh_push[k][0] = {6'd0, h.ex_fh[k][0][1:0], 3'b000} ^ {6'd0, fp[4:0]};
    for (int i = 1; i < EX_TN; i++) begin
      ex_r[i][0] = ring_rot_rd(ring_l2, s2_oh, s3_oh, s4_oh, ex_ghr_len(i));
      ex_r[i][1] = ring_rot_rd(ring_l2, s2_oh, s3_oh, s4_oh, ex_ghr_len(i) - 1);
      ex_r[i][2] = ring_rot_rd(ring_l2, s2_oh, s3_oh, s4_oh, ex_ghr_len(i) - 2);
      for (int k = 0; k < EX_FH_K; k++) begin
        logic [EX_FH_W-1:0] acc;
        acc = rotl_const_ex(h.ex_fh[k][i], HSYM_SH, ex_fh_len(k));
        acc[(ex_ghr_len(i) + 2) % ex_fh_len(k)] ^= ex_r[i][0];
        acc[(ex_ghr_len(i) + 1) % ex_fh_len(k)] ^= ex_r[i][1];
        acc[(ex_ghr_len(i))     % ex_fh_len(k)] ^= ex_r[i][2];
        ex_fh_push[k][i] = acc ^ {3'b000, fp};
      end
    end

    sc_fh_push.f0 = {h.sc_fh.f0[0], 3'b000} ^ fp[3:0];
    begin
      logic               r20, r21, r22;
      logic [EX_FH_W-1:0] a1, a2;
      a1 = rotl_const_ex({2'd0, h.sc_fh.f1}, HSYM_SH, SC_FH_LEN);
      a1[(sc_ghr_len(1) + 2) % SC_FH_LEN] ^= ex_r[1][1];
      a1[(sc_ghr_len(1) + 1) % SC_FH_LEN] ^= ex_r[1][2];
      a1[(sc_ghr_len(1))     % SC_FH_LEN] ^= h.tail8[7];
      sc_fh_push.f1 = a1[SC_FH_LEN-1:0] ^ {1'b0, fp};

      r20 = ring_rot_rd(ring_l2, s2_oh, s3_oh, s4_oh, sc_ghr_len(2));
      r21 = ring_rot_rd(ring_l2, s2_oh, s3_oh, s4_oh, sc_ghr_len(2) - 1);
      r22 = ring_rot_rd(ring_l2, s2_oh, s3_oh, s4_oh, sc_ghr_len(2) - 2);
      a2  = rotl_const_ex({2'd0, h.sc_fh.f2}, HSYM_SH, SC_FH_LEN);
      a2[(sc_ghr_len(2) + 2) % SC_FH_LEN] ^= r20;
      a2[(sc_ghr_len(2) + 1) % SC_FH_LEN] ^= r21;
      a2[(sc_ghr_len(2))     % SC_FH_LEN] ^= r22;
      sc_fh_push.f2 = a2[SC_FH_LEN-1:0] ^ {1'b0, fp};
    end

    for (int i = 0; i < BT_TN; i++) begin
      logic               r0, r1, r2;
      logic [EX_FH_W-1:0] a0, a1;
      r0 = ring_rot_rd(ring_l2, s2_oh, s3_oh, s4_oh, bt_ghr_len(i));
      r1 = ring_rot_rd(ring_l2, s2_oh, s3_oh, s4_oh, bt_ghr_len(i) - 1);
      r2 = (bt_ghr_len(i) == 180) ? ex_r[5][0]
                                  : ring_rot_rd(ring_l2, s2_oh, s3_oh, s4_oh, bt_ghr_len(i) - 2);

      a0 = rotl_const_ex({1'b0, h.bt_fh.f0[i]}, HSYM_SH, bt_fh_len(0));
      a0[(bt_ghr_len(i) + 2) % bt_fh_len(0)] ^= r0;
      a0[(bt_ghr_len(i) + 1) % bt_fh_len(0)] ^= r1;
      a0[(bt_ghr_len(i))     % bt_fh_len(0)] ^= r2;
      bt_fh_push.f0[i] = a0[9:0] ^ {2'b00, fp};

      a1 = rotl_const_ex(h.bt_fh.f1[i], HSYM_SH, bt_fh_len(1));
      a1[(bt_ghr_len(i) + 2) % bt_fh_len(1)] ^= r0;
      a1[(bt_ghr_len(i) + 1) % bt_fh_len(1)] ^= r1;
      a1[(bt_ghr_len(i))     % bt_fh_len(1)] ^= r2;
      bt_fh_push.f1[i] = a1[10:0] ^ {3'b000, fp};
    end
  end

  always_comb begin
    h_next.head  = en ? head_push  : h.head;
    h_next.tail8 = en ? tail8_push : h.tail8;
    h_next.ex_fh = en ? ex_fh_push : h.ex_fh;
    h_next.sc_fh = en ? sc_fh_push : h.sc_fh;
    h_next.bt_fh = en ? bt_fh_push : h.bt_fh;
  end

endmodule
`default_nettype wire
