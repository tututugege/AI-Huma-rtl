// Ref: front-end/BPU/BPU_pipe.h  State::spec / arch / sras / aras (W2-S1: HR_BITS=512, FH13 2-copy + 8b PHR)
`default_nettype none

module bpu_spec import ttg_cfg_pkg::*; import bpu_pkg::*; import bpu_stage_pkg::*; (
  input  logic                 clk,
  input  logic                 rst_n,
  // Single-block/cycle architectural history & RAS update from FTQ train_ptr (EXP-109)
  input  logic                 arch_taken_valid,
  input  logic [HSYM_W-1:0]    arch_hsym,
  input  logic [1:0]           arch_ras_op,
  input  logic [XLEN_BITS-1:0] arch_ras_val,
  // !refetch && !issue restore command (S2 or S3 override: 0..1 symbol, 0..1 RAS op)
  input  logic [1:0]           h_mode,
  input  hist_ck_t             h_ck,
  input  logic                 h_push_en,
  input  logic [HSYM_W-1:0]    h_push_bits,
  input  logic [1:0]           r_mode,
  input  ras_ck_t              r_ck,
  input  logic [1:0]           r_op,
  input  logic [XLEN_BITS-1:0] r_val,
  // Registered S0 view (always from registered spec_q / rp_q / st_q!)
  input  sc_scalar_ck_t        spec_sc_ck,
  input  sc_scalar_ck_t        rf_post_sc_ck,
  output ck_t                  spec_ck,
  output logic                 spec_ras_nonempty,
  output logic [XLEN_BITS-1:0] spec_ras_top,
  output ex_fh_t               spec_ex_fh,
  output sc_fh_t               spec_sc_fh,
  output bt_fh_t               spec_bt_fh,
  output logic [HR_BITS-1:0]   spec_ring_o,
  // Post-restore S0 view for EXP-118 full_wbp same-cycle refetch S0 issue (rf_s0_go)
  output ck_t                  rf_post_ck,
  output logic                 rf_post_ras_nonempty,
  output logic [XLEN_BITS-1:0] rf_post_ras_top,
  output ex_fh_t               rf_post_ex_fh,
  output sc_fh_t               rf_post_sc_fh,
  output bt_fh_t               rf_post_bt_fh,
  // Decoupled A0 ex_fh0 for parallel refetch A0 launch (ZERO rep_ok & ZERO u_pdq false path!)
  output ex_fh0_t              rf_ck_ex_fh0,
  output ex_fh0_t              rf_ar_ex_fh0,
  // Control + S0 single-block issue push + refetch-only restore command
  input  logic                 refetch,
  input  logic                 issue,
  input  logic                 rf_s0_go,
  input  logic [RASQ_N-1:0]    ck_write_slot_q,
  input  logic                 g0_h_en,
  input  logic [HSYM_W-1:0]    g0_h_bits,
  input  logic [1:0]           g0_r_op,
  input  logic [XLEN_BITS-1:0] g0_r_val,
  input  logic                 rf_g0_ck_h_en,
  input  logic [HSYM_W-1:0]    rf_g0_ck_h_bits,
  input  logic                 rf_g0_ar_h_en,
  input  logic [HSYM_W-1:0]    rf_g0_ar_h_bits,
  input  logic [1:0]           rf_g0_r_op,
  input  logic [XLEN_BITS-1:0] rf_g0_r_val,
  input  logic [1:0]           hr_mode,
  input  hist_ck_t             hr_ck,
  input  logic                 hr_push_n,
  input  logic [HSYM_W-1:0]    hr_push_bits,
  input  logic [1:0]           rr_mode,
  input  ras_ck_t              rr_ck,
  input  logic [1:0]           rr_op,
  input  logic [XLEN_BITS-1:0] rr_val
);

  localparam logic [1:0] M_CK = 2'd2;

  // Architectural history never rolls back: 512-bit linear shift register (covers BT_GHR_LEN[3] = 480)
  localparam int ARCH_SR_W = HR_BITS;       // 512
  localparam int LO_W      = HR_PTR_W / 2;  // 4
  localparam int HI_W      = HR_PTR_W - LO_W; // 5
  localparam int LO_N      = 1 << LO_W;     // 16
  localparam int HI_N      = 1 << HI_W;     // 32
  localparam int L1_N      = HR_BITS / 4;   // 128
  localparam int L2_N      = HR_BITS / 16;  // 32
  localparam int L3_N      = HR_BITS / 64;  // 8
  localparam int L4_N      = HR_BITS / 256; // 2

  hist_t                                  spec_q, spec_d;
  logic [ARCH_SR_W-1:0]                   arch_sr_q, arch_sr_d;
  ex_fh_t                                 arch_ex_fh_q, arch_ex_fh_d;
  sc_fh_t                                 arch_sc_fh_q, arch_sc_fh_d;
  bt_fh_t                                 arch_bt_fh_q, arch_bt_fh_d;
  logic [RAS_DEPTH-1:0][FTB_VA_BITS-1:0]  aras_lin_q, aras_lin_d;
  logic [RAS_CNT_W-1:0]                   aras_cnt_q, aras_cnt_d;
  logic [FTB_VA_BITS-1:0]                 aras_top_q, aras_top_d;
  logic [RASQ_N-1:0][FTB_VA_BITS-1:0]     st_q, st_d;
  logic [RASQ_N-1:0][RASQ_W-1:0]          nos_q, nos_d;
  rptr_t                                  rp_q;

  // Pre-decoded one-hot slices of spec_q.head for zero-decode t=0 u_q1 MUX4 ring reader
  logic [3:0]      q1_s0_oh_q, q1_s0_oh_d;
  logic [3:0]      q1_s1_oh_q, q1_s1_oh_d;
  logic [3:0]      q1_s2_oh_q, q1_s2_oh_d;
  logic [3:0]      q1_s3_oh_q, q1_s3_oh_d;
  logic [L4_N-1:0] q1_s4_oh_q, q1_s4_oh_d;

  // Helper: rotate 8-bit fp left by 3 mod len (len in {9, 10, 11})
  function automatic logic [10:0] rotl3_fp11(input logic [7:0] fp);
    return {fp, 3'b000};
  endfunction

  function automatic logic [9:0] rotl3_fp10(input logic [7:0] fp);
    return {fp[6:0], 2'b00, fp[7]};
  endfunction

  function automatic logic [8:0] rotl3_fp9(input logic [7:0] fp);
    return {fp[5:0], 1'b0, fp[7:6]};
  endfunction

  // ---- Shared pure-FF architectural folded-history base (computed ONCE for arch_*_d & rf_g0_ar!) ----
  ex_fh_t arch_ex_base;
  sc_fh_t arch_sc_base;
  bt_fh_t arch_bt_base;

  always_comb begin
    // P0-5: ex_fh_t stores tables t=1..5 (t=0 is arch_sr_q[4:0]); sc_fh_t stores f1/f2 (f0=arch_sr_q[3:0])
    for (int i = 1; i < EX_TN; i++) begin
      logic [EX_FH_W-1:0] acc0, acc1;
      logic [2:0]         out3;
      out3 = {arch_sr_q[ex_ghr_len(i)-1], arch_sr_q[ex_ghr_len(i)-2], arch_sr_q[ex_ghr_len(i)-3]};
      acc0 = rotl_const_ex(arch_ex_fh_q.f0[i - 1], HSYM_SH, ex_fh_len(0));
      acc0[(ex_ghr_len(i) + 2) % ex_fh_len(0)] ^= out3[2];
      acc0[(ex_ghr_len(i) + 1) % ex_fh_len(0)] ^= out3[1];
      acc0[(ex_ghr_len(i))     % ex_fh_len(0)] ^= out3[0];
      arch_ex_base.f0[i - 1] = acc0;

      acc1 = rotl_const_ex({1'b0, arch_ex_fh_q.f1[i - 1]}, HSYM_SH, ex_fh_len(1));
      acc1[(ex_ghr_len(i) + 2) % ex_fh_len(1)] ^= out3[2];
      acc1[(ex_ghr_len(i) + 1) % ex_fh_len(1)] ^= out3[1];
      acc1[(ex_ghr_len(i))     % ex_fh_len(1)] ^= out3[0];
      arch_ex_base.f1[i - 1] = acc1[9:0];
    end

    begin
      logic [EX_FH_W-1:0] acc1, acc2;
      logic [2:0]         o1, o2;
      o1   = {arch_sr_q[sc_ghr_len(1)-1], arch_sr_q[sc_ghr_len(1)-2], arch_sr_q[sc_ghr_len(1)-3]};
      o2   = {arch_sr_q[sc_ghr_len(2)-1], arch_sr_q[sc_ghr_len(2)-2], arch_sr_q[sc_ghr_len(2)-3]};
      acc1 = rotl_const_ex({2'd0, arch_sc_fh_q.f1}, HSYM_SH, SC_FH_LEN);
      acc1[(sc_ghr_len(1) + 2) % SC_FH_LEN] ^= o1[2];
      acc1[(sc_ghr_len(1) + 1) % SC_FH_LEN] ^= o1[1];
      acc1[(sc_ghr_len(1))     % SC_FH_LEN] ^= o1[0];
      arch_sc_base.f1 = acc1[SC_FH_LEN-1:0];

      acc2 = rotl_const_ex({2'd0, arch_sc_fh_q.f2}, HSYM_SH, SC_FH_LEN);
      acc2[(sc_ghr_len(2) + 2) % SC_FH_LEN] ^= o2[2];
      acc2[(sc_ghr_len(2) + 1) % SC_FH_LEN] ^= o2[1];
      acc2[(sc_ghr_len(2))     % SC_FH_LEN] ^= o2[0];
      arch_sc_base.f2 = acc2[SC_FH_LEN-1:0];
    end

    for (int i = 0; i < BT_TN; i++) begin
      logic [EX_FH_W-1:0] a0, a1;
      logic [2:0]         ob;
      ob = {arch_sr_q[bt_ghr_len(i)-1], arch_sr_q[bt_ghr_len(i)-2], arch_sr_q[bt_ghr_len(i)-3]};
      a0 = rotl_const_ex({1'b0, arch_bt_fh_q.f0[i]}, HSYM_SH, bt_fh_len(0));
      a0[(bt_ghr_len(i) + 2) % bt_fh_len(0)] ^= ob[2];
      a0[(bt_ghr_len(i) + 1) % bt_fh_len(0)] ^= ob[1];
      a0[(bt_ghr_len(i))     % bt_fh_len(0)] ^= ob[0];
      arch_bt_base.f0[i] = a0[9:0];

      a1 = rotl_const_ex(arch_bt_fh_q.f1[i], HSYM_SH, bt_fh_len(1));
      a1[(bt_ghr_len(i) + 2) % bt_fh_len(1)] ^= ob[2];
      a1[(bt_ghr_len(i) + 1) % bt_fh_len(1)] ^= ob[1];
      a1[(bt_ghr_len(i))     % bt_fh_len(1)] ^= ob[0];
      arch_bt_base.f1[i] = a1[10:0];
    end
  end

  function automatic ex_fh_t xor_ex_fh(input ex_fh_t base, input logic [HSYM_W-1:0] fp);
    ex_fh_t r;
    for (int i = 1; i < EX_TN; i++) begin
      r.f0[i - 1] = base.f0[i - 1] ^ {3'b000, fp};
      r.f1[i - 1] = base.f1[i - 1] ^ {2'b00,  fp};
    end
    return r;
  endfunction

  function automatic sc_fh_t xor_sc_fh(input sc_fh_t base, input logic [HSYM_W-1:0] fp);
    sc_fh_t r;
    r.f1 = base.f1 ^ {1'b0, fp};
    r.f2 = base.f2 ^ {1'b0, fp};
    return r;
  endfunction

  function automatic bt_fh_t xor_bt_fh(input bt_fh_t base, input logic [HSYM_W-1:0] fp);
    bt_fh_t r;
    for (int i = 0; i < BT_TN; i++) begin
      r.f0[i] = base.f0[i] ^ {2'b00, fp};
      r.f1[i] = base.f1[i] ^ {3'b000, fp};
    end
    return r;
  endfunction

  always_comb begin
    arch_sr_d    = arch_taken_valid
                   ? ({arch_sr_q[ARCH_SR_W-4:0], 3'b000} ^ {{(ARCH_SR_W - HSYM_W){1'b0}}, arch_hsym})
                   : arch_sr_q;
    arch_ex_fh_d = arch_taken_valid ? xor_ex_fh(arch_ex_base, arch_hsym) : arch_ex_fh_q;
    arch_sc_fh_d = arch_taken_valid ? xor_sc_fh(arch_sc_base, arch_hsym) : arch_sc_fh_q;
    arch_bt_fh_d = arch_taken_valid ? xor_bt_fh(arch_bt_base, arch_hsym) : arch_bt_fh_q;
  end

  // ---- Linearized architectural RAS update (ZERO barrel rotator, FH13 drops all fold3!) ----
  always_comb begin
    logic [FTB_VA_BITS-1:0] av;
    av         = sv39_pack(arch_ras_val);
    aras_lin_d = aras_lin_q;
    aras_cnt_d = aras_cnt_q;
    aras_top_d = aras_top_q;
    if (arch_ras_op == 2'd1) begin
      if (aras_cnt_q < RAS_CNT_W'(RAS_DEPTH)) begin
        aras_lin_d[aras_cnt_q[RAS_PTR_W-1:0]] = av;
        aras_cnt_d                            = aras_cnt_q + RAS_CNT_W'(1);
      end else begin
        for (int j = 0; j < RAS_DEPTH - 1; j++)
          aras_lin_d[j] = aras_lin_q[j + 1];
        aras_lin_d[RAS_DEPTH - 1] = av;
      end
      aras_top_d = av;
    end else if (arch_ras_op == 2'd2 && aras_cnt_q != '0) begin
      aras_cnt_d = aras_cnt_q - RAS_CNT_W'(1);
      aras_top_d = (aras_cnt_q > RAS_CNT_W'(1))
                   ? aras_lin_q[RAS_PTR_W'(aras_cnt_q - RAS_CNT_W'(2))] : '0;
    end
  end

  // ---- Speculative history update (HR_BITS=512 -> 4-level MUX4 rotator!) ----
  function automatic logic mux4_oh(input logic [3:0] a, input logic [3:0] s_oh);
    return (a[0] & s_oh[0]) | (a[1] & s_oh[1]) | (a[2] & s_oh[2]) | (a[3] & s_oh[3]);
  endfunction

  function automatic logic ring_rot_rd_oh(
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

  // 1) Pure-FF S0 issue folded-history rotator (u_q1 equivalent, zero decode via q1_s*_oh_q)
  logic [3:0][L1_N-1:0]  q1_ring_l1;
  logic [15:0][L2_N-1:0] q1_ring_l2;
  ex_fh_t                q1_ex_fh;
  sc_fh_t                q1_sc_fh;
  bt_fh_t                q1_bt_fh;
  logic [HR_PTR_W-1:0]   q1_head;
  logic [HSYM_W-1:0]     q1_tail8;

  always_comb begin
    for (int r4 = 0; r4 < 4; r4++) begin
      for (int i = 0; i < L1_N; i++) begin
        logic [3:0] chunk;
        for (int c = 0; c < 4; c++)
          chunk[c] = spec_q.ring[(i * 4 + c + HR_BITS - r4) % HR_BITS];
        q1_ring_l1[r4][i] = mux4_oh(chunk, q1_s0_oh_q);
      end
    end
    for (int r16 = 0; r16 < 16; r16++) begin
      int r4, q4;
      r4 = r16 % 4;
      q4 = r16 / 4;
      for (int i = 0; i < L2_N; i++) begin
        logic [3:0] chunk;
        for (int c = 0; c < 4; c++)
          chunk[c] = q1_ring_l1[r4][(i * 4 + c + L1_N - q4) % L1_N];
        q1_ring_l2[r16][i] = mux4_oh(chunk, q1_s1_oh_q);
      end
    end
  end

  always_comb begin
    logic [EX_TN-1:0][2:0] ex_r;
    q1_head  = spec_q.head + HR_PTR_W'(HSYM_SH);
    q1_tail8 = {spec_q.tail8[4:0], 3'b000} ^ g0_h_bits;

    ex_r = '0;
    for (int i = 1; i < EX_TN; i++) begin
      logic [EX_FH_W-1:0] acc0, acc1;
      ex_r[i][0] = ring_rot_rd_oh(q1_ring_l2, q1_s2_oh_q, q1_s3_oh_q, q1_s4_oh_q, ex_ghr_len(i));
      ex_r[i][1] = ring_rot_rd_oh(q1_ring_l2, q1_s2_oh_q, q1_s3_oh_q, q1_s4_oh_q, ex_ghr_len(i) - 1);
      ex_r[i][2] = ring_rot_rd_oh(q1_ring_l2, q1_s2_oh_q, q1_s3_oh_q, q1_s4_oh_q, ex_ghr_len(i) - 2);
      acc0 = rotl_const_ex(spec_q.ex_fh.f0[i - 1], HSYM_SH, ex_fh_len(0));
      acc0[(ex_ghr_len(i) + 2) % ex_fh_len(0)] ^= ex_r[i][0];
      acc0[(ex_ghr_len(i) + 1) % ex_fh_len(0)] ^= ex_r[i][1];
      acc0[(ex_ghr_len(i))     % ex_fh_len(0)] ^= ex_r[i][2];
      q1_ex_fh.f0[i - 1] = acc0 ^ {3'b000, g0_h_bits};

      acc1 = rotl_const_ex({1'b0, spec_q.ex_fh.f1[i - 1]}, HSYM_SH, ex_fh_len(1));
      acc1[(ex_ghr_len(i) + 2) % ex_fh_len(1)] ^= ex_r[i][0];
      acc1[(ex_ghr_len(i) + 1) % ex_fh_len(1)] ^= ex_r[i][1];
      acc1[(ex_ghr_len(i))     % ex_fh_len(1)] ^= ex_r[i][2];
      q1_ex_fh.f1[i - 1] = acc1[9:0] ^ {2'b00, g0_h_bits};
    end

    // SC: f1 (gl=10) reuses ex_r[1][1..2] + spec_q.tail8[7] (head-8); f0 is strictly tail8[3:0]
    begin
      logic               r20, r21, r22;
      logic [EX_FH_W-1:0] a1, a2;
      a1  = rotl_const_ex({2'd0, spec_q.sc_fh.f1}, HSYM_SH, SC_FH_LEN);
      a1[(sc_ghr_len(1) + 2) % SC_FH_LEN] ^= ex_r[1][1];
      a1[(sc_ghr_len(1) + 1) % SC_FH_LEN] ^= ex_r[1][2];
      a1[(sc_ghr_len(1))     % SC_FH_LEN] ^= spec_q.tail8[7];
      q1_sc_fh.f1 = a1[SC_FH_LEN-1:0] ^ {1'b0, g0_h_bits};

      r20 = ring_rot_rd_oh(q1_ring_l2, q1_s2_oh_q, q1_s3_oh_q, q1_s4_oh_q, sc_ghr_len(2));
      r21 = ring_rot_rd_oh(q1_ring_l2, q1_s2_oh_q, q1_s3_oh_q, q1_s4_oh_q, sc_ghr_len(2) - 1);
      r22 = ring_rot_rd_oh(q1_ring_l2, q1_s2_oh_q, q1_s3_oh_q, q1_s4_oh_q, sc_ghr_len(2) - 2);
      a2  = rotl_const_ex({2'd0, spec_q.sc_fh.f2}, HSYM_SH, SC_FH_LEN);
      a2[(sc_ghr_len(2) + 2) % SC_FH_LEN] ^= r20;
      a2[(sc_ghr_len(2) + 1) % SC_FH_LEN] ^= r21;
      a2[(sc_ghr_len(2))     % SC_FH_LEN] ^= r22;
      q1_sc_fh.f2 = a2[SC_FH_LEN-1:0] ^ {1'b0, g0_h_bits};
    end

    for (int i = 0; i < BT_TN; i++) begin
      logic               r0, r1, r2;
      logic [EX_FH_W-1:0] a0, a1;
      r0 = ring_rot_rd_oh(q1_ring_l2, q1_s2_oh_q, q1_s3_oh_q, q1_s4_oh_q, bt_ghr_len(i));
      r1 = ring_rot_rd_oh(q1_ring_l2, q1_s2_oh_q, q1_s3_oh_q, q1_s4_oh_q, bt_ghr_len(i) - 1);
      r2 = (bt_ghr_len(i) == 180) ? ex_r[5][0]
                                  : ring_rot_rd_oh(q1_ring_l2, q1_s2_oh_q, q1_s3_oh_q, q1_s4_oh_q, bt_ghr_len(i) - 2);

      a0 = rotl_const_ex({1'b0, spec_q.bt_fh.f0[i]}, HSYM_SH, bt_fh_len(0));
      a0[(bt_ghr_len(i) + 2) % bt_fh_len(0)] ^= r0;
      a0[(bt_ghr_len(i) + 1) % bt_fh_len(0)] ^= r1;
      a0[(bt_ghr_len(i))     % bt_fh_len(0)] ^= r2;
      q1_bt_fh.f0[i] = a0[9:0] ^ {2'b00, g0_h_bits};

      a1 = rotl_const_ex(spec_q.bt_fh.f1[i], HSYM_SH, bt_fh_len(1));
      a1[(bt_ghr_len(i) + 2) % bt_fh_len(1)] ^= r0;
      a1[(bt_ghr_len(i) + 1) % bt_fh_len(1)] ^= r1;
      a1[(bt_ghr_len(i))     % bt_fh_len(1)] ^= r2;
      q1_bt_fh.f1[i] = a1[10:0] ^ {3'b000, g0_h_bits};
    end
  end

  // 2) Shared override + refetch history rotator (S7: 4-level MUX4 for HR_BITS=512, FH13 2-copy + phr_tail!)
  logic [3:0]            ovr_s0_oh, ovr_s1_oh, ovr_s2_oh, ovr_s3_oh;
  logic [L4_N-1:0]       ovr_s4_oh;
  logic [3:0][L1_N-1:0]  ovr_ring_l1;
  logic [15:0][L2_N-1:0] ovr_ring_l2;
  logic [EX_TN-1:0][5:0] ovr_ex_tap;
  logic [5:0]            ovr_sc2_tap;
  logic [BT_TN-1:0][5:0] ovr_bt_tap;
  logic [HSYM_W-1:0]     ovr_fp1, ovr_fp2, ovr_phr_tail;
  logic [HSYM_W-1:0]     ovr_t8_p1_d1, ovr_t8_p1_spec, ovr_t8_p2;
  logic [HR_PTR_W-1:0]   ovr_rf_head;
  ex_fh_t                ovr_h_ex_fh, ovr_ex_p1_d1, ovr_ex_p1_spec, ovr_ex_p2;
  sc_fh_t                ovr_h_sc_fh, ovr_sc_p1_d1, ovr_sc_p1_spec, ovr_sc_p2;
  bt_fh_t                ovr_h_bt_fh, ovr_bt_p1_d1, ovr_bt_p1_spec, ovr_bt_p2;

  always_comb begin
    logic [3:0]      hr_s0, hr_s1, hr_s2, hr_s3, h_s0, h_s1, h_s2, h_s3;
    logic [L4_N-1:0] hr_s4, h_s4;

    hr_s0 = 4'd1 << hr_ck.head[1:0];       h_s0 = 4'd1 << h_ck.head[1:0];
    hr_s1 = 4'd1 << hr_ck.head[3:2];       h_s1 = 4'd1 << h_ck.head[3:2];
    hr_s2 = 4'd1 << hr_ck.head[5:4];       h_s2 = 4'd1 << h_ck.head[5:4];
    hr_s3 = 4'd1 << hr_ck.head[7:6];       h_s3 = 4'd1 << h_ck.head[7:6];
    hr_s4 = L4_N'(1) << hr_ck.head[HR_PTR_W-1:8];
    h_s4  = L4_N'(1) << h_ck.head[HR_PTR_W-1:8];

    ovr_rf_head  = refetch ? hr_ck.head     : h_ck.head;
    ovr_phr_tail = refetch ? hr_ck.phr_tail : h_ck.phr_tail;
    ovr_s0_oh    = refetch ? hr_s0 : h_s0;
    ovr_s1_oh    = refetch ? hr_s1 : h_s1;
    ovr_s2_oh    = refetch ? hr_s2 : h_s2;
    ovr_s3_oh    = refetch ? hr_s3 : h_s3;
    ovr_s4_oh    = refetch ? hr_s4 : h_s4;
    ovr_h_ex_fh  = refetch ? hr_ck.ex_fh : h_ck.ex_fh;
    ovr_h_sc_fh  = refetch ? hr_ck.sc_fh : h_ck.sc_fh;
    ovr_h_bt_fh  = refetch ? hr_ck.bt_fh : h_ck.bt_fh;
    ovr_fp1      = refetch ? hr_push_bits : h_push_bits;

    for (int r4 = 0; r4 < 4; r4++) begin
      for (int i = 0; i < L1_N; i++) begin
        logic [3:0] chunk;
        for (int c = 0; c < 4; c++)
          chunk[c] = spec_q.ring[(i * 4 + c + HR_BITS - r4) % HR_BITS];
        ovr_ring_l1[r4][i] = mux4_oh(chunk, ovr_s0_oh);
      end
    end
    for (int r16 = 0; r16 < 16; r16++) begin
      int r4, q4;
      r4 = r16 % 4;
      q4 = r16 / 4;
      for (int i = 0; i < L2_N; i++) begin
        logic [3:0] chunk;
        for (int c = 0; c < 4; c++)
          chunk[c] = ovr_ring_l1[r4][(i * 4 + c + L1_N - q4) % L1_N];
        ovr_ring_l2[r16][i] = mux4_oh(chunk, ovr_s1_oh);
      end
    end
  end

  always_comb begin
    ovr_ex_tap = '0;
    // i=0 (gl=5) needs zero ring taps; i=1 (gl=11) taps 3..5 = c-8..c-6 = ovr_phr_tail[7:5]!
    for (int i = 1; i < EX_TN; i++) begin
      int unsigned gl;
      gl = ex_ghr_len(i);
      ovr_ex_tap[i][0] = ring_rot_rd_oh(ovr_ring_l2, ovr_s2_oh, ovr_s3_oh, ovr_s4_oh, gl);
      ovr_ex_tap[i][1] = ring_rot_rd_oh(ovr_ring_l2, ovr_s2_oh, ovr_s3_oh, ovr_s4_oh, gl - 1);
      ovr_ex_tap[i][2] = ring_rot_rd_oh(ovr_ring_l2, ovr_s2_oh, ovr_s3_oh, ovr_s4_oh, gl - 2);
      if (i == 1) begin
        ovr_ex_tap[i][3] = ovr_phr_tail[7];
        ovr_ex_tap[i][4] = ovr_phr_tail[6];
        ovr_ex_tap[i][5] = ovr_phr_tail[5];
      end else begin
        ovr_ex_tap[i][3] = ring_rot_rd_oh(ovr_ring_l2, ovr_s2_oh, ovr_s3_oh, ovr_s4_oh, gl - 3);
        ovr_ex_tap[i][4] = ring_rot_rd_oh(ovr_ring_l2, ovr_s2_oh, ovr_s3_oh, ovr_s4_oh, gl - 4);
        ovr_ex_tap[i][5] = ring_rot_rd_oh(ovr_ring_l2, ovr_s2_oh, ovr_s3_oh, ovr_s4_oh, gl - 5);
      end
    end
    ovr_sc2_tap[0] = ovr_ex_tap[3][4];
    ovr_sc2_tap[1] = ovr_ex_tap[3][5];
    ovr_sc2_tap[2] = ring_rot_rd_oh(ovr_ring_l2, ovr_s2_oh, ovr_s3_oh, ovr_s4_oh, sc_ghr_len(2) - 2);
    ovr_sc2_tap[3] = ring_rot_rd_oh(ovr_ring_l2, ovr_s2_oh, ovr_s3_oh, ovr_s4_oh, sc_ghr_len(2) - 3);
    ovr_sc2_tap[4] = ring_rot_rd_oh(ovr_ring_l2, ovr_s2_oh, ovr_s3_oh, ovr_s4_oh, sc_ghr_len(2) - 4);
    ovr_sc2_tap[5] = ring_rot_rd_oh(ovr_ring_l2, ovr_s2_oh, ovr_s3_oh, ovr_s4_oh, sc_ghr_len(2) - 5);
    for (int i = 0; i < BT_TN; i++) begin
      int unsigned gl;
      gl = bt_ghr_len(i);
      ovr_bt_tap[i][0] = ring_rot_rd_oh(ovr_ring_l2, ovr_s2_oh, ovr_s3_oh, ovr_s4_oh, gl);
      ovr_bt_tap[i][1] = ring_rot_rd_oh(ovr_ring_l2, ovr_s2_oh, ovr_s3_oh, ovr_s4_oh, gl - 1);
      if (gl == 180) begin
        ovr_bt_tap[i][2] = ovr_ex_tap[5][0];
        ovr_bt_tap[i][3] = ovr_ex_tap[5][1];
        ovr_bt_tap[i][4] = ovr_ex_tap[5][2];
        ovr_bt_tap[i][5] = ovr_ex_tap[5][3];
      end else begin
        ovr_bt_tap[i][2] = ring_rot_rd_oh(ovr_ring_l2, ovr_s2_oh, ovr_s3_oh, ovr_s4_oh, gl - 2);
        ovr_bt_tap[i][3] = ring_rot_rd_oh(ovr_ring_l2, ovr_s2_oh, ovr_s3_oh, ovr_s4_oh, gl - 3);
        ovr_bt_tap[i][4] = ring_rot_rd_oh(ovr_ring_l2, ovr_s2_oh, ovr_s3_oh, ovr_s4_oh, gl - 4);
        ovr_bt_tap[i][5] = ring_rot_rd_oh(ovr_ring_l2, ovr_s2_oh, ovr_s3_oh, ovr_s4_oh, gl - 5);
      end
    end
  end

  // 1-symbol push (fp1 only, ZERO dependency on rf_g0_ck_h_bits -> drives rf_post_* cleanly!)
  logic ovr_en1;
  assign ovr_en1 = refetch ? hr_push_n : 1'b1;

  always_comb begin
    ovr_t8_p1_d1 = {ovr_phr_tail[4:0], 3'b000} ^ ovr_fp1;

    for (int i = 1; i < EX_TN; i++) begin
      int unsigned        gl;
      logic [EX_FH_W-1:0] pre0, tm0;
      logic [9:0]         pre1, tm1;
      gl   = ex_ghr_len(i);
      pre0 = rotl_const_ex(ovr_h_ex_fh.f0[i - 1], HSYM_SH, ex_fh_len(0)) ^ {3'b000, ovr_fp1};
      tm0  = '0;
      tm0[(gl + 2) % ex_fh_len(0)] = ovr_ex_tap[i][0];
      tm0[(gl + 1) % ex_fh_len(0)] = ovr_ex_tap[i][1];
      tm0[ gl      % ex_fh_len(0)] = ovr_ex_tap[i][2];
      ovr_ex_p1_d1.f0[i - 1] = pre0 ^ tm0;

      pre1 = {ovr_h_ex_fh.f1[i - 1][6:0], ovr_h_ex_fh.f1[i - 1][9:7]} ^ {2'b00, ovr_fp1};
      tm1  = '0;
      tm1[(gl + 2) % ex_fh_len(1)] = ovr_ex_tap[i][0];
      tm1[(gl + 1) % ex_fh_len(1)] = ovr_ex_tap[i][1];
      tm1[ gl      % ex_fh_len(1)] = ovr_ex_tap[i][2];
      ovr_ex_p1_d1.f1[i - 1] = pre1 ^ tm1;
    end

    begin
      int unsigned          gl1, gl2;
      logic [SC_FH_LEN-1:0] pre1, pre2, tm1, tm2;
      gl1  = sc_ghr_len(1);
      gl2  = sc_ghr_len(2);
      pre1 = {ovr_h_sc_fh.f1[SC_FH_LEN-4:0], ovr_h_sc_fh.f1[SC_FH_LEN-1:SC_FH_LEN-3]} ^ {1'b0, ovr_fp1};
      tm1  = '0;
      tm1[(gl1 + 2) % SC_FH_LEN] = ovr_ex_tap[1][1];
      tm1[(gl1 + 1) % SC_FH_LEN] = ovr_ex_tap[1][2];
      tm1[ gl1      % SC_FH_LEN] = ovr_phr_tail[7];
      ovr_sc_p1_d1.f1 = pre1 ^ tm1;

      pre2 = {ovr_h_sc_fh.f2[SC_FH_LEN-4:0], ovr_h_sc_fh.f2[SC_FH_LEN-1:SC_FH_LEN-3]} ^ {1'b0, ovr_fp1};
      tm2  = '0;
      tm2[(gl2 + 2) % SC_FH_LEN] = ovr_sc2_tap[0];
      tm2[(gl2 + 1) % SC_FH_LEN] = ovr_sc2_tap[1];
      tm2[ gl2      % SC_FH_LEN] = ovr_sc2_tap[2];
      ovr_sc_p1_d1.f2 = pre2 ^ tm2;
    end

    for (int i = 0; i < BT_TN; i++) begin
      int unsigned gl;
      logic [9:0]  p0, m0;
      logic [10:0] p1, m1;
      gl = bt_ghr_len(i);
      p0 = {ovr_h_bt_fh.f0[i][6:0], ovr_h_bt_fh.f0[i][9:7]} ^ {2'b00, ovr_fp1};
      m0 = '0;
      m0[(gl + 2) % bt_fh_len(0)] = ovr_bt_tap[i][0];
      m0[(gl + 1) % bt_fh_len(0)] = ovr_bt_tap[i][1];
      m0[ gl      % bt_fh_len(0)] = ovr_bt_tap[i][2];
      ovr_bt_p1_d1.f0[i] = p0 ^ m0;

      p1 = {ovr_h_bt_fh.f1[i][7:0], ovr_h_bt_fh.f1[i][10:8]} ^ {3'b000, ovr_fp1};
      m1 = '0;
      m1[(gl + 2) % bt_fh_len(1)] = ovr_bt_tap[i][0];
      m1[(gl + 1) % bt_fh_len(1)] = ovr_bt_tap[i][1];
      m1[ gl      % bt_fh_len(1)] = ovr_bt_tap[i][2];
      ovr_bt_p1_d1.f1[i] = p1 ^ m1;
    end
  end

  // 2-symbol & spec_d 1-symbol push (handles rotl(fp1,3,len) wrap & SC[1] phr_tail[4]^fp1[7] tap!)
  assign ovr_fp2 = rf_g0_ck_h_bits;

  always_comb begin
    logic [HSYM_W-1:0] fp_p1_spec;
    logic [10:0]       r3_fp1_11;
    logic [9:0]        r3_fp1_10;
    logic [8:0]        r3_fp1_9;

    fp_p1_spec     = (refetch && !hr_push_n) ? ovr_fp2 : ovr_fp1;
    ovr_t8_p1_spec = {ovr_phr_tail[4:0], 3'b000} ^ fp_p1_spec;
    ovr_t8_p2      = {ovr_t8_p1_d1[4:0], 3'b000} ^ ovr_fp2;
    r3_fp1_11      = rotl3_fp11(ovr_fp1);
    r3_fp1_10      = rotl3_fp10(ovr_fp1);
    r3_fp1_9       = rotl3_fp9(ovr_fp1);

    for (int i = 1; i < EX_TN; i++) begin
      int unsigned        gl;
      logic [EX_FH_W-1:0] pre1_0, tm1_0, pre2_0, tm2_0;
      logic [9:0]         pre1_1, tm1_1, pre2_1, tm2_1;
      gl = ex_ghr_len(i);

      pre1_0 = rotl_const_ex(ovr_h_ex_fh.f0[i - 1], HSYM_SH, ex_fh_len(0)) ^ {3'b000, fp_p1_spec};
      tm1_0  = '0;
      tm1_0[(gl + 2) % ex_fh_len(0)] = ovr_ex_tap[i][0];
      tm1_0[(gl + 1) % ex_fh_len(0)] = ovr_ex_tap[i][1];
      tm1_0[ gl      % ex_fh_len(0)] = ovr_ex_tap[i][2];
      ovr_ex_p1_spec.f0[i - 1] = pre1_0 ^ tm1_0;

      pre2_0 = rotl_const_ex(ovr_h_ex_fh.f0[i - 1], 6, ex_fh_len(0)) ^ r3_fp1_11 ^ {3'b000, ovr_fp2};
      tm2_0  = '0;
      tm2_0[(gl + 5) % ex_fh_len(0)] = ovr_ex_tap[i][0];
      tm2_0[(gl + 4) % ex_fh_len(0)] = ovr_ex_tap[i][1];
      tm2_0[(gl + 3) % ex_fh_len(0)] = ovr_ex_tap[i][2];
      tm2_0[(gl + 2) % ex_fh_len(0)] = ovr_ex_tap[i][3];
      tm2_0[(gl + 1) % ex_fh_len(0)] = ovr_ex_tap[i][4];
      tm2_0[ gl      % ex_fh_len(0)] = ovr_ex_tap[i][5];
      ovr_ex_p2.f0[i - 1] = pre2_0 ^ tm2_0;

      pre1_1 = {ovr_h_ex_fh.f1[i - 1][6:0], ovr_h_ex_fh.f1[i - 1][9:7]} ^ {2'b00, fp_p1_spec};
      tm1_1  = '0;
      tm1_1[(gl + 2) % ex_fh_len(1)] = ovr_ex_tap[i][0];
      tm1_1[(gl + 1) % ex_fh_len(1)] = ovr_ex_tap[i][1];
      tm1_1[ gl      % ex_fh_len(1)] = ovr_ex_tap[i][2];
      ovr_ex_p1_spec.f1[i - 1] = pre1_1 ^ tm1_1;

      pre2_1 = {ovr_h_ex_fh.f1[i - 1][3:0], ovr_h_ex_fh.f1[i - 1][9:4]} ^ r3_fp1_10 ^ {2'b00, ovr_fp2};
      tm2_1  = '0;
      tm2_1[(gl + 5) % ex_fh_len(1)] = ovr_ex_tap[i][0];
      tm2_1[(gl + 4) % ex_fh_len(1)] = ovr_ex_tap[i][1];
      tm2_1[(gl + 3) % ex_fh_len(1)] = ovr_ex_tap[i][2];
      tm2_1[(gl + 2) % ex_fh_len(1)] = ovr_ex_tap[i][3];
      tm2_1[(gl + 1) % ex_fh_len(1)] = ovr_ex_tap[i][4];
      tm2_1[ gl      % ex_fh_len(1)] = ovr_ex_tap[i][5];
      ovr_ex_p2.f1[i - 1] = pre2_1 ^ tm2_1;
    end

    begin
      int unsigned          gl1, gl2;
      logic [SC_FH_LEN-1:0] p1a, m1a, p1b, m1b, p2a, m2a, p2b, m2b;
      gl1 = sc_ghr_len(1);
      gl2 = sc_ghr_len(2);

      p1a = {ovr_h_sc_fh.f1[SC_FH_LEN-4:0], ovr_h_sc_fh.f1[SC_FH_LEN-1:SC_FH_LEN-3]} ^ {1'b0, fp_p1_spec};
      m1a = '0;
      m1a[(gl1 + 2) % SC_FH_LEN] = ovr_ex_tap[1][1];
      m1a[(gl1 + 1) % SC_FH_LEN] = ovr_ex_tap[1][2];
      m1a[ gl1      % SC_FH_LEN] = ovr_phr_tail[7];
      ovr_sc_p1_spec.f1 = p1a ^ m1a;

      p1b = {ovr_h_sc_fh.f1[SC_FH_LEN-7:0], ovr_h_sc_fh.f1[SC_FH_LEN-1:SC_FH_LEN-6]} ^ r3_fp1_9 ^ {1'b0, ovr_fp2};
      m1b = '0;
      m1b[(gl1 + 5) % SC_FH_LEN] = ovr_ex_tap[1][1];
      m1b[(gl1 + 4) % SC_FH_LEN] = ovr_ex_tap[1][2];
      m1b[(gl1 + 3) % SC_FH_LEN] = ovr_phr_tail[7];
      m1b[(gl1 + 2) % SC_FH_LEN] = ovr_phr_tail[6];
      m1b[(gl1 + 1) % SC_FH_LEN] = ovr_phr_tail[5];
      m1b[ gl1      % SC_FH_LEN] = ovr_phr_tail[4] ^ ovr_fp1[7];
      ovr_sc_p2.f1 = p1b ^ m1b;

      p2a = {ovr_h_sc_fh.f2[SC_FH_LEN-4:0], ovr_h_sc_fh.f2[SC_FH_LEN-1:SC_FH_LEN-3]} ^ {1'b0, fp_p1_spec};
      m2a = '0;
      m2a[(gl2 + 2) % SC_FH_LEN] = ovr_sc2_tap[0];
      m2a[(gl2 + 1) % SC_FH_LEN] = ovr_sc2_tap[1];
      m2a[ gl2      % SC_FH_LEN] = ovr_sc2_tap[2];
      ovr_sc_p1_spec.f2 = p2a ^ m2a;

      p2b = {ovr_h_sc_fh.f2[SC_FH_LEN-7:0], ovr_h_sc_fh.f2[SC_FH_LEN-1:SC_FH_LEN-6]} ^ r3_fp1_9 ^ {1'b0, ovr_fp2};
      m2b = '0;
      m2b[(gl2 + 5) % SC_FH_LEN] = ovr_sc2_tap[0];
      m2b[(gl2 + 4) % SC_FH_LEN] = ovr_sc2_tap[1];
      m2b[(gl2 + 3) % SC_FH_LEN] = ovr_sc2_tap[2];
      m2b[(gl2 + 2) % SC_FH_LEN] = ovr_sc2_tap[3];
      m2b[(gl2 + 1) % SC_FH_LEN] = ovr_sc2_tap[4];
      m2b[ gl2      % SC_FH_LEN] = ovr_sc2_tap[5];
      ovr_sc_p2.f2 = p2b ^ m2b;
    end

    for (int i = 0; i < BT_TN; i++) begin
      int unsigned gl;
      logic [9:0]  p0a, p0b, m0a, m0b;
      logic [10:0] p1a, p1b, m1a, m1b;
      gl = bt_ghr_len(i);

      p0a = {ovr_h_bt_fh.f0[i][6:0], ovr_h_bt_fh.f0[i][9:7]} ^ {2'b00, fp_p1_spec};
      m0a = '0;
      m0a[(gl + 2) % bt_fh_len(0)] = ovr_bt_tap[i][0];
      m0a[(gl + 1) % bt_fh_len(0)] = ovr_bt_tap[i][1];
      m0a[ gl      % bt_fh_len(0)] = ovr_bt_tap[i][2];
      ovr_bt_p1_spec.f0[i] = p0a ^ m0a;

      p0b = {ovr_h_bt_fh.f0[i][3:0], ovr_h_bt_fh.f0[i][9:4]} ^ r3_fp1_10 ^ {2'b00, ovr_fp2};
      m0b = '0;
      m0b[(gl + 5) % bt_fh_len(0)] = ovr_bt_tap[i][0];
      m0b[(gl + 4) % bt_fh_len(0)] = ovr_bt_tap[i][1];
      m0b[(gl + 3) % bt_fh_len(0)] = ovr_bt_tap[i][2];
      m0b[(gl + 2) % bt_fh_len(0)] = ovr_bt_tap[i][3];
      m0b[(gl + 1) % bt_fh_len(0)] = ovr_bt_tap[i][4];
      m0b[ gl      % bt_fh_len(0)] = ovr_bt_tap[i][5];
      ovr_bt_p2.f0[i] = p0b ^ m0b;

      p1a = {ovr_h_bt_fh.f1[i][7:0], ovr_h_bt_fh.f1[i][10:8]} ^ {3'b000, fp_p1_spec};
      m1a = '0;
      m1a[(gl + 2) % bt_fh_len(1)] = ovr_bt_tap[i][0];
      m1a[(gl + 1) % bt_fh_len(1)] = ovr_bt_tap[i][1];
      m1a[ gl      % bt_fh_len(1)] = ovr_bt_tap[i][2];
      ovr_bt_p1_spec.f1[i] = p1a ^ m1a;

      p1b = {ovr_h_bt_fh.f1[i][4:0], ovr_h_bt_fh.f1[i][10:5]} ^ r3_fp1_11 ^ {3'b000, ovr_fp2};
      m1b = '0;
      m1b[(gl + 5) % bt_fh_len(1)] = ovr_bt_tap[i][0];
      m1b[(gl + 4) % bt_fh_len(1)] = ovr_bt_tap[i][1];
      m1b[(gl + 3) % bt_fh_len(1)] = ovr_bt_tap[i][2];
      m1b[(gl + 2) % bt_fh_len(1)] = ovr_bt_tap[i][3];
      m1b[(gl + 1) % bt_fh_len(1)] = ovr_bt_tap[i][4];
      m1b[ gl      % bt_fh_len(1)] = ovr_bt_tap[i][5];
      ovr_bt_p2.f1[i] = p1b ^ m1b;
    end
  end

  // 3) Architectural refetch folded histories + flat 1-mux spec_rf_post
  hist_ck_t spec_r1_ar_ck, spec_rf_g0_ar_ck, spec_rf_post;
  always_comb begin
    logic     rf_post_use_p1;
    hist_ck_t rf_post_base;
    spec_r1_ar_ck.head     = '0;
    spec_r1_ar_ck.phr_tail = arch_sr_q[HSYM_W-1:0];
    spec_r1_ar_ck.ex_fh    = arch_ex_fh_q;
    spec_r1_ar_ck.sc_fh    = arch_sc_fh_q;
    spec_r1_ar_ck.bt_fh    = arch_bt_fh_q;

    spec_rf_g0_ar_ck.head     = HR_PTR_W'(HSYM_SH);
    spec_rf_g0_ar_ck.phr_tail = {arch_sr_q[4:0], 3'b000} ^ rf_g0_ar_h_bits;
    spec_rf_g0_ar_ck.ex_fh    = xor_ex_fh(arch_ex_base, rf_g0_ar_h_bits);
    spec_rf_g0_ar_ck.sc_fh    = xor_sc_fh(arch_sc_base, rf_g0_ar_h_bits);
    spec_rf_g0_ar_ck.bt_fh    = xor_bt_fh(arch_bt_base, rf_g0_ar_h_bits);

    rf_post_use_p1         = (hr_mode == M_CK) && hr_push_n;
    rf_post_base           = (hr_mode == M_CK) ? hr_ck : spec_r1_ar_ck;
    spec_rf_post.head      = rf_post_use_p1 ? (ovr_rf_head + HR_PTR_W'(HSYM_SH)) : rf_post_base.head;
    spec_rf_post.phr_tail  = rf_post_use_p1 ? ovr_t8_p1_d1                       : rf_post_base.phr_tail;
    spec_rf_post.ex_fh     = rf_post_use_p1 ? ovr_ex_p1_d1                       : rf_post_base.ex_fh;
    spec_rf_post.sc_fh     = rf_post_use_p1 ? ovr_sc_p1_d1                       : rf_post_base.sc_fh;
    spec_rf_post.bt_fh     = rf_post_use_p1 ? ovr_bt_p1_d1                       : rf_post_base.bt_fh;
  end

  // 4) Flat 1-level one-hot 4-way spec_d.{head, tail8, ex_fh, sc_fh, bt_fh}
  logic     use_n1_ck1, use_q1;
  hist_ck_t rf_ar_fin_ck, non_rot_ck;
  assign use_n1_ck1 = !refetch && !issue && (h_mode == M_CK) && h_push_en;
  assign use_q1     = !refetch &&  issue && g0_h_en;

  always_comb begin
    logic sel_p2, sel_p1, sel_non_rot;
    logic rf_ck_en, rf_ck_g0;
    rf_ck_en    = refetch && (hr_mode == M_CK);
    rf_ck_g0    = rf_s0_go && rf_g0_ck_h_en;
    sel_p2      = rf_ck_en &&  hr_push_n && rf_ck_g0;
    sel_p1      = (rf_ck_en && (hr_push_n ^ rf_ck_g0)) || use_n1_ck1;
    sel_non_rot = !use_q1 && !sel_p2 && !sel_p1;

    rf_ar_fin_ck = (rf_s0_go && rf_g0_ar_h_en) ? spec_rf_g0_ar_ck : spec_r1_ar_ck;

    if (refetch) begin
      non_rot_ck = (hr_mode == M_CK) ? hr_ck : rf_ar_fin_ck;
    end else if (h_mode == M_CK) begin
      non_rot_ck = h_ck;
    end else begin
      non_rot_ck = '{head: spec_q.head, phr_tail: spec_q.tail8,
                     ex_fh: spec_q.ex_fh, sc_fh: spec_q.sc_fh, bt_fh: spec_q.bt_fh};
    end

    spec_d.head  = (q1_head                         & {HR_PTR_W{use_q1}})
                 | ((ovr_rf_head + HR_PTR_W'(6))    & {HR_PTR_W{sel_p2}})
                 | ((ovr_rf_head + HR_PTR_W'(3))    & {HR_PTR_W{sel_p1}})
                 | (non_rot_ck.head                 & {HR_PTR_W{sel_non_rot}});
    spec_d.tail8 = (q1_tail8                        & {HSYM_W{use_q1}})
                 | (ovr_t8_p2                       & {HSYM_W{sel_p2}})
                 | (ovr_t8_p1_spec                  & {HSYM_W{sel_p1}})
                 | (non_rot_ck.phr_tail             & {HSYM_W{sel_non_rot}});
    spec_d.ex_fh = (q1_ex_fh                        & {$bits(ex_fh_t){use_q1}})
                 | (ovr_ex_p2                       & {$bits(ex_fh_t){sel_p2}})
                 | (ovr_ex_p1_spec                  & {$bits(ex_fh_t){sel_p1}})
                 | (non_rot_ck.ex_fh                & {$bits(ex_fh_t){sel_non_rot}});
    spec_d.sc_fh = (q1_sc_fh                        & {$bits(sc_fh_t){use_q1}})
                 | (ovr_sc_p2                       & {$bits(sc_fh_t){sel_p2}})
                 | (ovr_sc_p1_spec                  & {$bits(sc_fh_t){sel_p1}})
                 | (non_rot_ck.sc_fh                & {$bits(sc_fh_t){sel_non_rot}});
    spec_d.bt_fh = (q1_bt_fh                        & {$bits(bt_fh_t){use_q1}})
                 | (ovr_bt_p2                       & {$bits(bt_fh_t){sel_p2}})
                 | (ovr_bt_p1_spec                  & {$bits(bt_fh_t){sel_p1}})
                 | (non_rot_ck.bt_fh                & {$bits(bt_fh_t){sel_non_rot}});

    // Pre-decode next spec_d.head one-hot slices for cycle T+1 u_q1
    q1_s0_oh_d = 4'd1 << spec_d.head[1:0];
    q1_s1_oh_d = 4'd1 << spec_d.head[3:2];
    q1_s2_oh_d = 4'd1 << spec_d.head[5:4];
    q1_s3_oh_d = 4'd1 << spec_d.head[7:6];
    q1_s4_oh_d = L4_N'(1) << spec_d.head[HR_PTR_W-1:8];
  end

  // Flat single-stage spec_d.ring writer for FH13 overlapping PHR (HR_BITS = 512):
  //   - Restore/ovr/refetch writes <=14 consecutive positions c-8..c+5 (offset k-8) from {t8, t8_1, t8_2}.
  //   - S0 issue (use_q1) writes 8 consecutive positions qp-5..qp+2 (k=0..7 -> offset k-5) from q1_tail8[7:0].
  //   - Architectural refetch (use_arch) loads arch_sr_q[511-i] (+ optional 8-bit PHR push on ar_g0_en).
  logic [HR_BITS-1:0] ring_non_q1;

  always_comb begin
    logic [13:0][LO_N-1:0] hr_lo, o_lo;
    logic [13:0][HI_N-1:0] hr_hi, o_ehi;
    logic [10:0][LO_N-1:0] h_lo;
    logic [10:0][HI_N-1:0] h_hi;
    logic [7:0][LO_N-1:0]  q_lo;
    logic [7:0][HI_N-1:0]  q_hi;
    logic [13:0]           v_ovr;
    logic [7:0]            v_q1;
    logic                  en_restore, w1_en, w2_en, en_012, en_345, use_arch, ar_g0_en;

    // Parallel pre-decode of c-8..c+5 from hr_ck.head, c-8..c+2 from h_ck.head, qp-5..qp+2 from spec_q.head
    for (int k = 0; k < 14; k++) begin
      logic [HR_PTR_W-1:0] p;
      p        = hr_ck.head + HR_PTR_W'(k) - HR_PTR_W'(8);
      hr_lo[k] = LO_N'(1) << p[LO_W-1:0];
      hr_hi[k] = HI_N'(1) << p[HR_PTR_W-1:LO_W];
    end
    for (int k = 0; k < 11; k++) begin
      logic [HR_PTR_W-1:0] p;
      p       = h_ck.head + HR_PTR_W'(k) - HR_PTR_W'(8);
      h_lo[k] = LO_N'(1) << p[LO_W-1:0];
      h_hi[k] = HI_N'(1) << p[HR_PTR_W-1:LO_W];
    end
    for (int k = 0; k < 8; k++) begin
      logic [HR_PTR_W-1:0] p;
      p       = spec_q.head + HR_PTR_W'(k) - HR_PTR_W'(5);
      q_lo[k] = LO_N'(1) << p[LO_W-1:0];
      q_hi[k] = HI_N'(1) << p[HR_PTR_W-1:LO_W];
    end

    en_restore = refetch ? (hr_mode == M_CK) : (!issue && (h_mode == M_CK));
    w1_en      = refetch ? ((hr_mode == M_CK) && hr_push_n) : use_n1_ck1;
    w2_en      = refetch && (hr_mode == M_CK) && rf_s0_go && rf_g0_ck_h_en;
    en_012     = en_restore && (w1_en || w2_en);
    en_345     = en_restore && (w1_en && w2_en);
    use_arch   = refetch && (hr_mode != M_CK);
    ar_g0_en   = rf_s0_go && rf_g0_ar_h_en;

    // 14 data bits for c-8..c+5 (k=0 -> c-8, ..., k=7 -> c-1, k=8 -> c+0, ..., k=13 -> c+5)
    v_ovr[0]  = ovr_phr_tail[7];
    v_ovr[1]  = ovr_phr_tail[6];
    v_ovr[2]  = ovr_phr_tail[5];
    v_ovr[3]  = en_012 ? ovr_t8_p1_spec[7] : ovr_phr_tail[4];
    v_ovr[4]  = en_012 ? ovr_t8_p1_spec[6] : ovr_phr_tail[3];
    v_ovr[5]  = en_012 ? ovr_t8_p1_spec[5] : ovr_phr_tail[2];
    v_ovr[6]  = en_345 ? ovr_t8_p2[7]      : (en_012 ? ovr_t8_p1_spec[4] : ovr_phr_tail[1]);
    v_ovr[7]  = en_345 ? ovr_t8_p2[6]      : (en_012 ? ovr_t8_p1_spec[3] : ovr_phr_tail[0]);
    v_ovr[8]  = en_345 ? ovr_t8_p2[5]      : ovr_t8_p1_spec[2];
    v_ovr[9]  = en_345 ? ovr_t8_p2[4]      : ovr_t8_p1_spec[1];
    v_ovr[10] = en_345 ? ovr_t8_p2[3]      : ovr_t8_p1_spec[0];
    v_ovr[11] = ovr_t8_p2[2];
    v_ovr[12] = ovr_t8_p2[1];
    v_ovr[13] = ovr_t8_p2[0];

    // 8 data bits for qp-5..qp+2 (k=0 -> qp-5 = q1_tail8[7], ..., k=7 -> qp+2 = q1_tail8[0])
    for (int k = 0; k < 8; k++) v_q1[k] = q1_tail8[7 - k];

    // Gate hi-vectors ONCE (32b each)
    for (int k = 0; k < 8; k++) begin
      o_lo[k]  = refetch ? hr_lo[k] : h_lo[k];
      o_ehi[k] = en_restore ? (refetch ? hr_hi[k] : h_hi[k]) : '0;
    end
    for (int k = 8; k < 11; k++) begin
      o_lo[k]  = refetch ? hr_lo[k] : h_lo[k];
      o_ehi[k] = en_012 ? (refetch ? hr_hi[k] : h_hi[k]) : '0;
    end
    for (int k = 11; k < 14; k++) begin
      o_lo[k]  = hr_lo[k];
      o_ehi[k] = en_345 ? hr_hi[k] : '0;
    end
    // P0-7: hoist use_q1 out of q_hi/qm -> compute qm_raw/w_q1_raw purely from FF spec_q.head,
    // gate only the final 2:1 select!
    for (int hi = 0; hi < HI_N; hi++) begin
      for (int lo = 0; lo < LO_N; lo++) begin
        int           idx;
        logic [13:0]  om;
        logic [7:0]   qm_raw;
        logic         w_ovr, w_q1_raw, ovr_val, q1_val, ovr_rf_bit, arch_bit;
        idx = hi * LO_N + lo;
        for (int k = 0; k < 14; k++) om[k]     = o_ehi[k][hi] & o_lo[k][lo];
        for (int k = 0; k < 8;  k++) qm_raw[k] = q_hi[k][hi]  & q_lo[k][lo];

        w_ovr      = |om;
        ovr_val    = |(om & v_ovr);
        ovr_rf_bit = w_ovr ? ovr_val : spec_q.ring[idx];

        if (idx < 3) begin
          arch_bit = ar_g0_en ? rf_g0_ar_h_bits[2 - idx] : arch_sr_q[HR_BITS - 1 - idx];
        end else if (idx >= (HR_BITS - 5)) begin
          arch_bit = ar_g0_en ? (arch_sr_q[HR_BITS - 1 - idx] ^ rf_g0_ar_h_bits[HR_BITS + 2 - idx])
                              : arch_sr_q[HR_BITS - 1 - idx];
        end else begin
          arch_bit = arch_sr_q[HR_BITS - 1 - idx];
        end

        ring_non_q1[idx] = use_arch ? arch_bit : ovr_rf_bit;
        w_q1_raw         = |qm_raw;
        q1_val           = |(qm_raw & v_q1);
        spec_d.ring[idx] = (use_q1 && w_q1_raw) ? q1_val : ring_non_q1[idx];
      end
    end
  end

  // ---- Speculative RAS: balanced 3-level one-hot MUX4 readers (FH13: ZERO st_fold/st_fold_pop/aras_fold!) ----
  function automatic logic [RASQ_W-1:0] nos_rd64(
    input logic [RASQ_N-1:0][RASQ_W-1:0] arr,
    input logic [RASQ_W-1:0]             idx
  );
    logic [3:0]              oh0, oh1, oh2;
    logic [15:0][RASQ_W-1:0] l1;
    logic [3:0][RASQ_W-1:0]  l2;
    logic [RASQ_W-1:0]       res;
    oh0 = 4'd1 << idx[1:0];
    oh1 = 4'd1 << idx[3:2];
    oh2 = 4'd1 << idx[5:4];
    for (int b = 0; b < RASQ_W; b++) begin
      for (int i = 0; i < 16; i++)
        l1[i][b] = mux4_oh({arr[i*4+3][b], arr[i*4+2][b], arr[i*4+1][b], arr[i*4+0][b]}, oh0);
      for (int i = 0; i < 4; i++)
        l2[i][b] = mux4_oh({l1[i*4+3][b],  l1[i*4+2][b],  l1[i*4+1][b],  l1[i*4+0][b]},  oh1);
      res[b] = mux4_oh({l2[3][b], l2[2][b], l2[1][b], l2[0][b]}, oh2);
    end
    return res;
  endfunction

  function automatic logic [FTB_VA_BITS-1:0] st_rd64(
    input logic [RASQ_N-1:0][FTB_VA_BITS-1:0] arr,
    input logic [RASQ_W-1:0]                  idx
  );
    logic [3:0]                   oh0, oh1, oh2;
    logic [15:0][FTB_VA_BITS-1:0] l1;
    logic [3:0][FTB_VA_BITS-1:0]  l2;
    logic [FTB_VA_BITS-1:0]       res;
    oh0 = 4'd1 << idx[1:0];
    oh1 = 4'd1 << idx[3:2];
    oh2 = 4'd1 << idx[5:4];
    for (int b = 0; b < FTB_VA_BITS; b++) begin
      for (int i = 0; i < 16; i++)
        l1[i][b] = mux4_oh({arr[i*4+3][b], arr[i*4+2][b], arr[i*4+1][b], arr[i*4+0][b]}, oh0);
      for (int i = 0; i < 4; i++)
        l2[i][b] = mux4_oh({l1[i*4+3][b],  l1[i*4+2][b],  l1[i*4+1][b],  l1[i*4+0][b]},  oh1);
      res[b] = mux4_oh({l2[3][b], l2[2][b], l2[1][b], l2[0][b]}, oh2);
    end
    return res;
  endfunction

  // RAS pointer computation: fully decoupled M_CK vs M_ARCH & t=0 precomputed hold/push/pop
  rptr_t                   s_d1_ck_p, s_d1_ar_p, s_d1_p;
  rptr_t                   s_d2_ck_p, s_d2_ar_p, s_d2_p;
  rptr_t                   s_q1_p, s_old_p, next_rp;
  logic [RASQ_W-1:0]       rr_nos_pop, rr_nos_pop2;
  logic                    rr_ck_do_pop;
  logic [FTB_VA_BITS-1:0]  rf_post_ras_top_va, spec_ras_top_va;

  // Non-refetch pointers (t=0 pure FF for rp_q and r_ck)
  always_comb begin
    rptr_t rp_ck_0, rp_ck_1, rp_ck_2, rp_hd_0, rp_hd_1, rp_hd_2;
    rptr_t s_old_ck_p, s_old_hd_p;
    logic [RASQ_W-1:0] ck_pop_nos, hd_pop_nos;

    ck_pop_nos = nos_rd64(nos_q, r_ck.tosr);
    hd_pop_nos = nos_rd64(nos_q, rp_q.tosr);

    rp_ck_0 = '{tosr: r_ck.tosr, tosw: r_ck.tosw, cnt: r_ck.cnt};
    rp_ck_1 = '{tosr: r_ck.tosw, tosw: r_ck.tosw + RASQ_W'(1),
                cnt: (r_ck.cnt < RAS_CNT_W'(RAS_DEPTH)) ? (r_ck.cnt + RAS_CNT_W'(1)) : r_ck.cnt};
    rp_ck_2 = (r_ck.cnt != '0) ? '{tosr: ck_pop_nos, tosw: r_ck.tosw, cnt: r_ck.cnt - RAS_CNT_W'(1)} : rp_ck_0;

    rp_hd_0 = rp_q;
    rp_hd_1 = '{tosr: rp_q.tosw, tosw: rp_q.tosw + RASQ_W'(1),
                cnt: (rp_q.cnt < RAS_CNT_W'(RAS_DEPTH)) ? (rp_q.cnt + RAS_CNT_W'(1)) : rp_q.cnt};
    rp_hd_2 = (rp_q.cnt != '0) ? '{tosr: hd_pop_nos, tosw: rp_q.tosw, cnt: rp_q.cnt - RAS_CNT_W'(1)} : rp_hd_0;

    s_old_ck_p = (r_op == 2'd1) ? rp_ck_1 : ((r_op == 2'd2) ? rp_ck_2 : rp_ck_0);
    s_old_hd_p = (r_op == 2'd1) ? rp_hd_1 : ((r_op == 2'd2) ? rp_hd_2 : rp_hd_0);
    s_old_p    = (r_mode == M_CK) ? s_old_ck_p : s_old_hd_p;
    s_q1_p     = (g0_r_op == 2'd1) ? rp_hd_1 : ((g0_r_op == 2'd2) ? rp_hd_2 : rp_hd_0);
  end

  // Refetch s_d1 pointers
  always_comb begin
    rr_nos_pop     = nos_rd64(nos_q, rr_ck.tosr);
    rr_nos_pop2    = nos_rd64(nos_q, rr_nos_pop);
    rr_ck_do_pop   = (rr_op == 2'd2) && (rr_ck.cnt != '0);

    s_d1_ck_p.tosr = (rr_op == 2'd1) ? rr_ck.tosw : (rr_ck_do_pop ? rr_nos_pop : rr_ck.tosr);
    s_d1_ck_p.tosw = (rr_op == 2'd1) ? (rr_ck.tosw + RASQ_W'(1)) : rr_ck.tosw;
    s_d1_ck_p.cnt  = (rr_op == 2'd1)
                     ? ((rr_ck.cnt < RAS_CNT_W'(RAS_DEPTH)) ? (rr_ck.cnt + RAS_CNT_W'(1)) : rr_ck.cnt)
                     : (rr_ck_do_pop ? (rr_ck.cnt - RAS_CNT_W'(1)) : rr_ck.cnt);

    s_d1_ar_p.cnt  = aras_cnt_q;
    s_d1_ar_p.tosr = (aras_cnt_q == '0) ? '0 : RASQ_W'(aras_cnt_q - RAS_CNT_W'(1));
    s_d1_ar_p.tosw = RASQ_W'(aras_cnt_q);

    s_d1_p         = (rr_mode == M_CK) ? s_d1_ck_p : s_d1_ar_p;
  end

  // Refetch s_d2 pointers
  always_comb begin
    logic [RASQ_W-1:0] ck_pop2_tosr, ar_pop2_tosr;

    ck_pop2_tosr = (rr_op == 2'd1) ? rr_ck.tosr : (rr_ck_do_pop ? rr_nos_pop2 : rr_nos_pop);
    s_d2_ck_p    = s_d1_ck_p;
    if (rf_g0_r_op == 2'd1) begin
      s_d2_ck_p.tosr = s_d1_ck_p.tosw;
      s_d2_ck_p.tosw = s_d1_ck_p.tosw + RASQ_W'(1);
      if (s_d1_ck_p.cnt < RAS_CNT_W'(RAS_DEPTH)) s_d2_ck_p.cnt = s_d1_ck_p.cnt + RAS_CNT_W'(1);
    end else if (rf_g0_r_op == 2'd2 && s_d1_ck_p.cnt != '0) begin
      s_d2_ck_p.tosr = ck_pop2_tosr;
      s_d2_ck_p.cnt  = s_d1_ck_p.cnt - RAS_CNT_W'(1);
    end

    ar_pop2_tosr = (s_d1_ar_p.tosr == '0) ? '0 : (s_d1_ar_p.tosr - RASQ_W'(1));
    s_d2_ar_p    = s_d1_ar_p;
    if (rf_g0_r_op == 2'd1) begin
      s_d2_ar_p.tosr = s_d1_ar_p.tosw;
      s_d2_ar_p.tosw = s_d1_ar_p.tosw + RASQ_W'(1);
      if (s_d1_ar_p.cnt < RAS_CNT_W'(RAS_DEPTH)) s_d2_ar_p.cnt = s_d1_ar_p.cnt + RAS_CNT_W'(1);
    end else if (rf_g0_r_op == 2'd2 && s_d1_ar_p.cnt != '0) begin
      s_d2_ar_p.tosr = ar_pop2_tosr;
      s_d2_ar_p.cnt  = s_d1_ar_p.cnt - RAS_CNT_W'(1);
    end

    s_d2_p  = (rr_mode == M_CK) ? s_d2_ck_p : s_d2_ar_p;
    next_rp = refetch ? (rf_s0_go ? s_d2_p : s_d1_p) : (issue ? s_q1_p : s_old_p);
  end

  // Registered S0 view
  always_comb begin
    spec_ras_top_va    = st_rd64(st_q, rp_q.tosr);
    spec_ck.h.head     = spec_q.head;
    spec_ck.h.phr_tail = spec_q.tail8;
    spec_ck.h.ex_fh    = spec_q.ex_fh;
    spec_ck.h.sc_fh    = spec_q.sc_fh;
    spec_ck.h.bt_fh    = spec_q.bt_fh;
    spec_ck.r          = '{tosr: rp_q.tosr, tosw: rp_q.tosw, cnt: rp_q.cnt, top: spec_ras_top_va};
    spec_ck.sc         = spec_sc_ck;
    spec_ras_nonempty  = (rp_q.cnt != '0);
    spec_ras_top       = sv39_unpack(spec_ras_top_va);
    spec_ex_fh         = spec_q.ex_fh;
    spec_sc_fh         = spec_q.sc_fh;
    spec_bt_fh         = spec_q.bt_fh;
    spec_ring_o        = spec_q.ring;
  end

  // Direct fast rf_post_ras_top_va
  always_comb begin
    logic [RASQ_W-1:0]      rr_st_rd_idx;
    logic [FTB_VA_BITS-1:0] ck_ras_top_va, ck_st_rd_va;
    rr_st_rd_idx       = rr_ck_do_pop ? rr_nos_pop : rr_ck.tosr;
    ck_st_rd_va        = st_rd64(st_q, rr_st_rd_idx);
    ck_ras_top_va      = (rr_op == 2'd1) ? sv39_pack(rr_val) : ck_st_rd_va;
    rf_post_ras_top_va = (rr_mode == M_CK) ? ck_ras_top_va : aras_top_q;
  end

  assign rf_post_ras_nonempty = (s_d1_p.cnt != '0);
  assign rf_post_ras_top      = sv39_unpack(rf_post_ras_top_va);
  assign rf_post_ck           = '{
    h:  spec_rf_post,
    r:  '{tosr: s_d1_p.tosr, tosw: s_d1_p.tosw, cnt: s_d1_p.cnt, top: rf_post_ras_top_va},
    sc: rf_post_sc_ck
  };
  assign rf_post_ex_fh = spec_rf_post.ex_fh;
  assign rf_post_sc_fh = spec_rf_post.sc_fh;
  assign rf_post_bt_fh = spec_rf_post.bt_fh;
  assign rf_ck_ex_fh0  = make_ex_fh0(ovr_en1 ? ovr_t8_p1_d1[4:0] : ovr_phr_tail[4:0],
                                     ovr_en1 ? ovr_ex_p1_d1      : ovr_h_ex_fh);
  assign rf_ar_ex_fh0  = make_ex_fh0(spec_r1_ar_ck.phr_tail[4:0], spec_r1_ar_ck.ex_fh);

  // S5 #87: Decoupled st_d / nos_d update (FH13: ZERO st_fold/st_fold_pop!)
  always_comb begin
    logic [FTB_VA_BITS-1:0] wr_a_val, rf_g0_val_va;
    logic [RASQ_W-1:0]      wr_a_nos;
    logic [RASQ_N-1:0]      rp_tosw_oh, rr_tosw_oh, rf_g0_ck_oh, rf_g0_ar_oh, rf_g0_tosw_oh;
    logic [RASQ_N-1:0]      wr_a_we, wr_b_we;
    logic                   en_rf_ck_wr, en_iss_wr, en_ovr_ck, en_ovr_hd, en_rf_g0, arch_copy;

    rf_g0_val_va = sv39_pack(rf_g0_r_val);
    wr_a_val     = refetch ? sv39_pack(rr_val) : (issue ? sv39_pack(g0_r_val) : sv39_pack(r_val));
    wr_a_nos     = refetch ? rr_ck.tosr        : ((issue || (r_mode != M_CK)) ? rp_q.tosr : r_ck.tosr);

    rp_tosw_oh    = RASQ_N'(1) << rp_q.tosw;
    rr_tosw_oh    = RASQ_N'(1) << rr_ck.tosw;
    rf_g0_ck_oh   = RASQ_N'(1) << s_d1_ck_p.tosw;
    rf_g0_ar_oh   = RASQ_N'(1) << s_d1_ar_p.tosw;
    rf_g0_tosw_oh = (rr_mode == M_CK) ? rf_g0_ck_oh : rf_g0_ar_oh;

    en_rf_ck_wr = refetch && (rr_mode == M_CK) && (rr_op == 2'd1);
    en_iss_wr   = !refetch && issue && (g0_r_op == 2'd1);
    en_ovr_ck   = !refetch && !issue && (r_op == 2'd1) && (r_mode == M_CK);
    en_ovr_hd   = !refetch && !issue && (r_op == 2'd1) && (r_mode != M_CK);
    en_rf_g0    = refetch && rf_s0_go && (rf_g0_r_op == 2'd1);
    arch_copy   = refetch && (rr_mode != M_CK);

    wr_a_we = (en_rf_ck_wr ? rr_tosw_oh : '0) |
              ((en_iss_wr || en_ovr_hd) ? rp_tosw_oh : '0) |
              (en_ovr_ck ? ck_write_slot_q : '0);
    wr_b_we = en_rf_g0 ? rf_g0_tosw_oh : '0;

    for (int j = 0; j < RASQ_N; j++) begin
      logic [FTB_VA_BITS-1:0] st_non_arch;
      logic [RASQ_W-1:0]      nos_non_arch;

      st_non_arch  = wr_b_we[j] ? rf_g0_val_va : (wr_a_we[j] ? wr_a_val : st_q[j]);
      nos_non_arch = wr_b_we[j] ? s_d1_p.tosr  : (wr_a_we[j] ? wr_a_nos : nos_q[j]);

      if (j < RAS_DEPTH) begin
        logic              arch_we_j;
        logic [RASQ_W-1:0] prev_j;
        prev_j    = (j == 0) ? '0 : RASQ_W'(j - 1);
        arch_we_j = arch_copy && !wr_b_we[j];
        st_d[j]   = arch_we_j ? aras_lin_q[j] : st_non_arch;
        nos_d[j]  = arch_we_j ? prev_j        : nos_non_arch;
      end else begin
        st_d[j]  = st_non_arch;
        nos_d[j] = nos_non_arch;
      end
    end
  end

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      spec_q       <= '0;
      arch_sr_q    <= '0;
      arch_ex_fh_q <= '0;
      arch_sc_fh_q <= '0;
      arch_bt_fh_q <= '0;
      rp_q         <= '0;
      aras_lin_q   <= '0;
      aras_cnt_q   <= '0;
      aras_top_q   <= '0;
      st_q         <= '0;
      nos_q        <= '0;
      q1_s0_oh_q   <= 4'b0001;
      q1_s1_oh_q   <= 4'b0001;
      q1_s2_oh_q   <= 4'b0001;
      q1_s3_oh_q   <= 4'b0001;
      q1_s4_oh_q   <= L4_N'(1);
    end else begin
      spec_q       <= spec_d;
      arch_sr_q    <= arch_sr_d;
      arch_ex_fh_q <= arch_ex_fh_d;
      arch_sc_fh_q <= arch_sc_fh_d;
      arch_bt_fh_q <= arch_bt_fh_d;
      rp_q         <= next_rp;
      aras_lin_q   <= aras_lin_d;
      aras_cnt_q   <= aras_cnt_d;
      aras_top_q   <= aras_top_d;
      st_q         <= st_d;
      nos_q        <= nos_d;
      q1_s0_oh_q   <= q1_s0_oh_d;
      q1_s1_oh_q   <= q1_s1_oh_d;
      q1_s2_oh_q   <= q1_s2_oh_d;
      q1_s3_oh_q   <= q1_s3_oh_d;
      q1_s4_oh_q   <= q1_s4_oh_d;
    end
  end

`ifndef SYNTHESIS
  // Shadow circular architectural RAS oracle to verify linearized aras_lin_q & aras_top_q every cycle
  rasc_t aras_ref_q, aras_ref_d;
  always_comb begin
    logic [RAS_PTR_W-1:0] np;
    aras_ref_d = aras_ref_q;
    np         = aras_ref_q.ptr + RAS_PTR_W'(1);
    if (arch_ras_op == 2'd1) begin
      aras_ref_d.ptr    = np;
      aras_ref_d.st[np] = sv39_pack(arch_ras_val);
      if (aras_ref_q.cnt < RAS_CNT_W'(RAS_DEPTH)) aras_ref_d.cnt = aras_ref_q.cnt + RAS_CNT_W'(1);
    end else if (arch_ras_op == 2'd2 && aras_ref_q.cnt != '0) begin
      aras_ref_d.ptr = aras_ref_q.ptr - RAS_PTR_W'(1);
      aras_ref_d.cnt = aras_ref_q.cnt - RAS_CNT_W'(1);
    end
  end
  always_ff @(posedge clk) begin
    if (!rst_n) aras_ref_q <= '0;
    else        aras_ref_q <= aras_ref_d;
  end

  assert property (@(posedge clk) disable iff (!rst_n) !(issue && (refetch || (h_mode == M_CK))));
  assert property (@(posedge clk) disable iff (!rst_n)
    !(!refetch && !issue && (r_op == 2'd1) && (r_mode == M_CK)) ||
    (ck_write_slot_q === (RASQ_N'(1) << r_ck.tosw)));
  assert property (@(posedge clk) disable iff (!rst_n)
    (q1_s0_oh_q === (4'd1 << spec_q.head[1:0])) &&
    (q1_s1_oh_q === (4'd1 << spec_q.head[3:2])) &&
    (q1_s2_oh_q === (4'd1 << spec_q.head[5:4])) &&
    (q1_s3_oh_q === (4'd1 << spec_q.head[7:6])) &&
    (q1_s4_oh_q === (L4_N'(1) << spec_q.head[HR_PTR_W-1:8])));
  // Verify spec_q.tail8 matches newest 8 ring bits every cycle!
  for (genvar j = 0; j < HSYM_W; j++) begin : g_tail8_chk
    assert property (@(posedge clk) disable iff (!rst_n)
      spec_q.tail8[j] === spec_q.ring[HR_PTR_W'(spec_q.head - HR_PTR_W'(1 + j))]);
  end
  assert property (@(posedge clk) disable iff (!rst_n)
    (aras_cnt_q === aras_ref_q.cnt) &&
    (aras_top_q === ((aras_ref_q.cnt != '0) ? aras_ref_q.st[aras_ref_q.ptr] : '0)));
  for (genvar j = 0; j < RAS_DEPTH; j++) begin : g_aras_chk
    assert property (@(posedge clk) disable iff (!rst_n)
      aras_lin_q[j] === aras_ref_q.st[aras_ref_q.ptr - aras_ref_q.cnt[RAS_PTR_W-1:0] + RAS_PTR_W'(1) + RAS_PTR_W'(j)]);
  end
`endif

  logic unused_ok;
  assign unused_ok = ^{r_ck.top, rr_ck.top, r_val, rr_val, g0_r_val, rf_g0_r_val};

endmodule

`default_nettype wire
