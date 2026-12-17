// Ref: front-end/BPU/BPU_pipe.h  HistRing::push (Unified 1024b GHR ring: ex_fh[3][6], sc_fh[3], bt_fh[3][4])
`default_nettype none

// Zero-shift t=0 FF-decoupled parallel history update for MAX_SYM = 1:
//   - Ring write masks (oh0/oh1/oh2) use 2-level (5->32)x(5->32) pre-decode from pure FF h.head at t=0.
//   - All exiting ring bits (r0/r1/r2) and base folded histories run purely from FF (h.ring, h.head, h.*_fh).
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

  logic                en;
  logic [HR_PTR_W-1:0] p0, p1, p2, head_push;
  logic [31:0]         lo0, hi0, lo1, hi1, lo2, hi2;
  logic [HR_BITS-1:0]  oh0, oh1, oh2, w_any;
  logic                en_d2, en_d1, en_d0;

  assign en        = (sym_n != 4'd0);
  assign p0        = h.head;
  assign p1        = h.head + HR_PTR_W'(1);
  assign p2        = h.head + HR_PTR_W'(2);
  assign head_push = h.head + HR_PTR_W'(3);

  // Two-level (5->32) x (5->32) one-hot decode for 1024-bit ring (EXP-094 P0-3, zero barrel shifter)
  always_comb begin
    lo0 = 32'd1 << p0[4:0];
    hi0 = 32'd1 << p0[9:5];
    lo1 = 32'd1 << p1[4:0];
    hi1 = 32'd1 << p1[9:5];
    lo2 = 32'd1 << p2[4:0];
    hi2 = 32'd1 << p2[9:5];
    for (int hi = 0; hi < 32; hi++) begin
      for (int lo = 0; lo < 32; lo++) begin
        oh0[hi * 32 + lo] = hi0[hi] && lo0[lo];
        oh1[hi * 32 + lo] = hi1[hi] && lo1[lo];
        oh2[hi * 32 + lo] = hi2[hi] && lo2[lo];
      end
    end
  end

  // Flat 1-level AOI2222 ring write (oh0/oh1/oh2 strictly one-hot at t=0; cuts d[2:0] -> ring depth by >100 ps!)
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

  // Shared 4x256 Level-1 (head[1:0]) & 16x64 Level-2 (head[3:2]) balanced MUX4 banks:
  //   - Cuts total MUX4s per instance by 4.4x (12,276 -> 2,804) & cuts h.head[1:0] fanout 9x!
  //   - Protects u_rf_rec/Q -> u_spec/u_r1_ck -> spec_q[bt_fh] recovery path!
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

  // t=0 pure-FF folded history base computation (GL >= 4 > 3 => exiting bits never depend on d[2:0])
  ex_fh_t ex_fh_base, ex_fh_push;
  sc_fh_t sc_fh_base, sc_fh_push;
  bt_fh_t bt_fh_base, bt_fh_push;

  always_comb begin
    // 1. ExTAGE ex_fh[3][6]
    for (int i = 0; i < EX_TN; i++) begin
      logic r0, r1, r2;
      r0 = ring_rot_rd(ring_l2, h.head[9:4], ex_ghr_len(i));
      r1 = ring_rot_rd(ring_l2, h.head[9:4], ex_ghr_len(i) - 1);
      r2 = ring_rot_rd(ring_l2, h.head[9:4], ex_ghr_len(i) - 2);
      for (int k = 0; k < EX_FH_K; k++) begin
        logic [EX_FH_W-1:0] acc;
        acc = rotl_const_ex(h.ex_fh[k][i], 3, ex_fh_len(k));
        acc[(ex_ghr_len(i) + 2) % ex_fh_len(k)] ^= r0;
        acc[(ex_ghr_len(i) + 1) % ex_fh_len(k)] ^= r1;
        acc[(ex_ghr_len(i))     % ex_fh_len(k)] ^= r2;
        ex_fh_base[k][i] = acc;
        ex_fh_push[k][i] = acc ^ EX_FH_W'(d[2:0]);
      end
    end

    // 2. Compact SC sc_fh[3] (L=4 is exact 4-bit shift register; L=10,40 folded in 9b)
    sc_fh_base    = '0;
    sc_fh_push.f0 = {h.sc_fh.f0[0], d[2:0]};
    begin
      logic               r10, r11, r12, r20, r21, r22;
      logic [EX_FH_W-1:0] a1, a2;
      r10 = ring_rot_rd(ring_l2, h.head[9:4], sc_ghr_len(1));
      r11 = ring_rot_rd(ring_l2, h.head[9:4], sc_ghr_len(1) - 1);
      r12 = ring_rot_rd(ring_l2, h.head[9:4], sc_ghr_len(1) - 2);
      a1  = rotl_const_ex({3'd0, h.sc_fh.f1}, 3, SC_FH_LEN);
      a1[(sc_ghr_len(1) + 2) % SC_FH_LEN] ^= r10;
      a1[(sc_ghr_len(1) + 1) % SC_FH_LEN] ^= r11;
      a1[(sc_ghr_len(1))     % SC_FH_LEN] ^= r12;
      sc_fh_base.f1 = a1[SC_FH_LEN-1:0];
      sc_fh_push.f1 = sc_fh_base.f1 ^ SC_FH_LEN'(d[2:0]);

      r20 = ring_rot_rd(ring_l2, h.head[9:4], sc_ghr_len(2));
      r21 = ring_rot_rd(ring_l2, h.head[9:4], sc_ghr_len(2) - 1);
      r22 = ring_rot_rd(ring_l2, h.head[9:4], sc_ghr_len(2) - 2);
      a2  = rotl_const_ex({3'd0, h.sc_fh.f2}, 3, SC_FH_LEN);
      a2[(sc_ghr_len(2) + 2) % SC_FH_LEN] ^= r20;
      a2[(sc_ghr_len(2) + 1) % SC_FH_LEN] ^= r21;
      a2[(sc_ghr_len(2))     % SC_FH_LEN] ^= r22;
      sc_fh_base.f2 = a2[SC_FH_LEN-1:0];
      sc_fh_push.f2 = sc_fh_base.f2 ^ SC_FH_LEN'(d[2:0]);
    end

    // 3. BackTAGE 4t bt_fh[3][4] (L={80,180,360,700}, FL={9,12,11})
    for (int i = 0; i < BT_TN; i++) begin
      logic               r0, r1, r2;
      logic [EX_FH_W-1:0] a0, a1, a2;
      r0 = ring_rot_rd(ring_l2, h.head[9:4], bt_ghr_len(i));
      r1 = ring_rot_rd(ring_l2, h.head[9:4], bt_ghr_len(i) - 1);
      r2 = ring_rot_rd(ring_l2, h.head[9:4], bt_ghr_len(i) - 2);

      a0 = rotl_const_ex({3'd0, h.bt_fh.f0[i]}, 3, bt_fh_len(0));
      a0[(bt_ghr_len(i) + 2) % bt_fh_len(0)] ^= r0;
      a0[(bt_ghr_len(i) + 1) % bt_fh_len(0)] ^= r1;
      a0[(bt_ghr_len(i))     % bt_fh_len(0)] ^= r2;
      bt_fh_base.f0[i] = a0[8:0];
      bt_fh_push.f0[i] = a0[8:0] ^ 9'(d[2:0]);

      a1 = rotl_const_ex(h.bt_fh.f1[i], 3, bt_fh_len(1));
      a1[(bt_ghr_len(i) + 2) % bt_fh_len(1)] ^= r0;
      a1[(bt_ghr_len(i) + 1) % bt_fh_len(1)] ^= r1;
      a1[(bt_ghr_len(i))     % bt_fh_len(1)] ^= r2;
      bt_fh_base.f1[i] = a1[11:0];
      bt_fh_push.f1[i] = a1[11:0] ^ 12'(d[2:0]);

      a2 = rotl_const_ex({1'b0, h.bt_fh.f2[i]}, 3, bt_fh_len(2));
      a2[(bt_ghr_len(i) + 2) % bt_fh_len(2)] ^= r0;
      a2[(bt_ghr_len(i) + 1) % bt_fh_len(2)] ^= r1;
      a2[(bt_ghr_len(i))     % bt_fh_len(2)] ^= r2;
      bt_fh_base.f2[i] = a2[10:0];
      bt_fh_push.f2[i] = a2[10:0] ^ 11'(d[2:0]);
    end
  end

  always_comb begin
    h_next.head  = en ? head_push  : h.head;
    h_next.ex_fh = en ? ex_fh_push : h.ex_fh;
    h_next.sc_fh = en ? sc_fh_push : h.sc_fh;
    h_next.bt_fh = en ? bt_fh_push : h.bt_fh;
  end

  logic unused_base;
  assign unused_base = ^{ex_fh_base, sc_fh_base, bt_fh_base};

endmodule
`default_nettype wire
