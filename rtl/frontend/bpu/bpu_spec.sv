// Ref: front-end/BPU/BPU_pipe.h  State::spec / arch / sras / aras (GHR ring, 704b arch_sr, ex_fh+sc_fh+bt_fh)
`default_nettype none

module bpu_spec import ttg_cfg_pkg::*; import bpu_pkg::*; import bpu_stage_pkg::*; (
  input  logic                clk,
  input  logic                rst_n,
  // Single-block/cycle architectural history & RAS update from FTQ train_ptr (EXP-109)
  input  logic                arch_taken_valid,
  input  logic [HSYM_W-1:0]   arch_hsym,
  input  logic [1:0]          arch_ras_op,
  input  logic [XLEN_BITS-1:0] arch_ras_val,
  // !refetch && !issue restore command (S2 or S3 override: 0..1 symbol, 0..1 RAS op)
  input  logic [1:0]          h_mode,
  input  hist_ck_t            h_ck,
  input  logic                h_push_en,
  input  logic [HSYM_W-1:0]   h_push_bits,
  input  logic [1:0]          r_mode,
  input  ras_ck_t             r_ck,
  input  logic [1:0]          r_op,
  input  logic [XLEN_BITS-1:0] r_val,
  // Registered S0 view (always from registered spec_q / rp_q / st_q!)
  input  sc_scalar_ck_t       spec_sc_ck,
  input  sc_scalar_ck_t       rf_post_sc_ck,
  output ck_t                 spec_ck,
  output logic                spec_ras_nonempty,
  output logic [XLEN_BITS-1:0] spec_ras_top,
  output ex_fh_t              spec_ex_fh,
  output sc_fh_t              spec_sc_fh,
  output bt_fh_t              spec_bt_fh,
  output logic [HR_BITS-1:0]  spec_ring_o,
  // Post-restore S0 view for EXP-118 full_wbp same-cycle refetch S0 issue (rf_s0_go)
  output ck_t                 rf_post_ck,
  output logic                rf_post_ras_nonempty,
  output logic [XLEN_BITS-1:0] rf_post_ras_top,
  output ex_fh_t              rf_post_ex_fh,
  output sc_fh_t              rf_post_sc_fh,
  output bt_fh_t              rf_post_bt_fh,
  // E1-V2.2 decoupled pre-folded CK & AR RAS top + A0 ex_fh0 (ZERO rep_ok & ZERO u_pdq false path!)
  output logic                rf_ck_ras_ne,
  output logic [HSYM_W-1:0]   rf_ck_ras_fold,
  output logic                rf_ar_ras_ne,
  output logic [HSYM_W-1:0]   rf_ar_ras_fold,
  output ex_fh0_t             rf_ck_ex_fh0,
  output ex_fh0_t             rf_ar_ex_fh0,
  // Control + S0 single-block issue push + refetch-only restore command
  input  logic                refetch,
  input  logic                issue,
  input  logic                rf_s0_go,
  input  logic [RASQ_N-1:0]   ck_write_slot_q,
  input  logic                g0_h_en,
  input  logic [HSYM_W-1:0]   g0_h_bits,
  input  logic [1:0]          g0_r_op,
  input  logic [XLEN_BITS-1:0] g0_r_val,
  input  logic [HSYM_W-1:0]   g0_r_fold,
  input  logic                rf_g0_ck_h_en,
  input  logic [HSYM_W-1:0]   rf_g0_ck_h_bits,
  input  logic                rf_g0_ar_h_en,
  input  logic [HSYM_W-1:0]   rf_g0_ar_h_bits,
  input  logic [1:0]          rf_g0_r_op,
  input  logic [XLEN_BITS-1:0] rf_g0_r_val,
  input  logic [HSYM_W-1:0]   rf_g0_r_fold,
  input  logic [RASQ_W-1:0]   rf_s0_tosr,
  input  logic [RAS_CNT_W-1:0] rf_s0_cnt,
  input  logic [1:0]          rf_s0_rop,
  input  logic [XLEN_BITS-1:0] rf_s0_rval,
  input  logic [1:0]          hr_mode,
  input  hist_ck_t            hr_ck,
  input  logic                hr_push_n,
  input  logic [HSYM_W-1:0]   hr_push_bits,
  input  logic [1:0]          rr_mode,
  input  ras_ck_t             rr_ck,
  input  logic [1:0]          rr_op,
  input  logic [XLEN_BITS-1:0] rr_val
);

  localparam logic [1:0] M_CK   = 2'd2;

  // Architectural history never rolls back: 704-bit linear shift register (covers BT_GHR_LEN[3] = 700)
  localparam int ARCH_SR_W = 704;
  localparam int LO_W      = HR_PTR_W / 2;
  localparam int HI_W      = HR_PTR_W - LO_W;
  localparam int LO_N      = 1 << LO_W;
  localparam int HI_N      = 1 << HI_W;
  localparam int L1_N      = HR_BITS / 4;
  localparam int L2_N      = HR_BITS / 16;
  localparam int L3_N      = HR_BITS / 64;
  localparam int L4_N      = HR_BITS / 256;

  hist_t                  spec_q, spec_d;
  logic [ARCH_SR_W-1:0]   arch_sr_q, arch_sr_d;
  ex_fh_t                 arch_ex_fh_q, arch_ex_fh_d;
  sc_fh_t                 arch_sc_fh_q, arch_sc_fh_d;
  bt_fh_t                 arch_bt_fh_q, arch_bt_fh_d;
  logic [RAS_DEPTH-1:0][FTB_VA_BITS-1:0]  aras_lin_q, aras_lin_d;
  logic [RAS_DEPTH-1:0][HSYM_W-1:0]       aras_fold_lin_q, aras_fold_lin_d;
  logic [RAS_CNT_W-1:0]                   aras_cnt_q, aras_cnt_d;
  logic [FTB_VA_BITS-1:0]                 aras_top_q, aras_top_d;
  logic [HSYM_W-1:0]                      aras_fold_top_q, aras_fold_top_d;
  logic [RASQ_N-1:0][FTB_VA_BITS-1:0]     st_q, st_d;
  logic [RASQ_N-1:0][HSYM_W-1:0]          st_fold_q, st_fold_d;
  logic [RASQ_N-1:0][HSYM_W-1:0]          st_fold_pop_q, st_fold_pop_d;
  logic [RASQ_N-1:0][RASQ_W-1:0]          nos_q, nos_d;
  rptr_t                                  rp_q;

  // Pre-decoded one-hot slices of spec_q.head for zero-decode t=0 u_q1 MUX4 ring reader
  logic [3:0]             q1_s0_oh_q, q1_s0_oh_d;
  logic [3:0]             q1_s1_oh_q, q1_s1_oh_d;
  logic [3:0]             q1_s2_oh_q, q1_s2_oh_d;
  logic [3:0]             q1_s3_oh_q, q1_s3_oh_d;
  logic [L4_N-1:0]        q1_s4_oh_q, q1_s4_oh_d;

  // ---- Shared pure-FF architectural folded-history base (computed ONCE for both arch_*_d & rf_g0_ar!) ----
  ex_fh_t arch_ex_base;
  sc_fh_t arch_sc_base;
  bt_fh_t arch_bt_base;

  always_comb begin
    for (int k = 0; k < EX_FH_K; k++) begin
      for (int i = 0; i < EX_TN; i++) begin
        logic [EX_FH_W-1:0] acc;
        logic [2:0]         out3;
        out3 = {arch_sr_q[ex_ghr_len(i)-1], arch_sr_q[ex_ghr_len(i)-2], arch_sr_q[ex_ghr_len(i)-3]};
        acc  = rotl_const_ex(arch_ex_fh_q[k][i], 3, ex_fh_len(k));
        acc[(ex_ghr_len(i) + 2) % ex_fh_len(k)] ^= out3[2];
        acc[(ex_ghr_len(i) + 1) % ex_fh_len(k)] ^= out3[1];
        acc[(ex_ghr_len(i))     % ex_fh_len(k)] ^= out3[0];
        arch_ex_base[k][i] = acc;
      end
    end

    arch_sc_base.f0 = {arch_sr_q[0], 3'b000};
    begin
      logic [EX_FH_W-1:0] acc1, acc2;
      logic [2:0]         o1, o2;
      o1   = {arch_sr_q[sc_ghr_len(1)-1], arch_sr_q[sc_ghr_len(1)-2], arch_sr_q[sc_ghr_len(1)-3]};
      o2   = {arch_sr_q[sc_ghr_len(2)-1], arch_sr_q[sc_ghr_len(2)-2], arch_sr_q[sc_ghr_len(2)-3]};
      acc1 = rotl_const_ex({3'd0, arch_sc_fh_q.f1}, 3, SC_FH_LEN);
      acc1[(sc_ghr_len(1) + 2) % SC_FH_LEN] ^= o1[2];
      acc1[(sc_ghr_len(1) + 1) % SC_FH_LEN] ^= o1[1];
      acc1[(sc_ghr_len(1))     % SC_FH_LEN] ^= o1[0];
      arch_sc_base.f1 = acc1[SC_FH_LEN-1:0];

      acc2 = rotl_const_ex({3'd0, arch_sc_fh_q.f2}, 3, SC_FH_LEN);
      acc2[(sc_ghr_len(2) + 2) % SC_FH_LEN] ^= o2[2];
      acc2[(sc_ghr_len(2) + 1) % SC_FH_LEN] ^= o2[1];
      acc2[(sc_ghr_len(2))     % SC_FH_LEN] ^= o2[0];
      arch_sc_base.f2 = acc2[SC_FH_LEN-1:0];
    end

    for (int i = 0; i < BT_TN; i++) begin
      logic [EX_FH_W-1:0] a0, a1, a2;
      logic [2:0]         ob;
      ob = {arch_sr_q[bt_ghr_len(i)-1], arch_sr_q[bt_ghr_len(i)-2], arch_sr_q[bt_ghr_len(i)-3]};
      a0 = rotl_const_ex({3'd0, arch_bt_fh_q.f0[i]}, 3, bt_fh_len(0));
      a0[(bt_ghr_len(i) + 2) % bt_fh_len(0)] ^= ob[2];
      a0[(bt_ghr_len(i) + 1) % bt_fh_len(0)] ^= ob[1];
      a0[(bt_ghr_len(i))     % bt_fh_len(0)] ^= ob[0];
      arch_bt_base.f0[i] = a0[8:0];

      a1 = rotl_const_ex(arch_bt_fh_q.f1[i], 3, bt_fh_len(1));
      a1[(bt_ghr_len(i) + 2) % bt_fh_len(1)] ^= ob[2];
      a1[(bt_ghr_len(i) + 1) % bt_fh_len(1)] ^= ob[1];
      a1[(bt_ghr_len(i))     % bt_fh_len(1)] ^= ob[0];
      arch_bt_base.f1[i] = a1[11:0];

      a2 = rotl_const_ex({1'b0, arch_bt_fh_q.f2[i]}, 3, bt_fh_len(2));
      a2[(bt_ghr_len(i) + 2) % bt_fh_len(2)] ^= ob[2];
      a2[(bt_ghr_len(i) + 1) % bt_fh_len(2)] ^= ob[1];
      a2[(bt_ghr_len(i))     % bt_fh_len(2)] ^= ob[0];
      arch_bt_base.f2[i] = a2[10:0];
    end
  end

  function automatic ex_fh_t xor_ex_fh(input ex_fh_t base, input logic [2:0] d);
    ex_fh_t r;
    for (int k = 0; k < EX_FH_K; k++)
      for (int i = 0; i < EX_TN; i++)
        r[k][i] = base[k][i] ^ EX_FH_W'(d);
    return r;
  endfunction

  function automatic sc_fh_t xor_sc_fh(input sc_fh_t base, input logic [2:0] d);
    sc_fh_t r;
    r.f0 = {base.f0[3], d};
    r.f1 = base.f1 ^ SC_FH_LEN'(d);
    r.f2 = base.f2 ^ SC_FH_LEN'(d);
    return r;
  endfunction

  function automatic bt_fh_t xor_bt_fh(input bt_fh_t base, input logic [2:0] d);
    bt_fh_t r;
    for (int i = 0; i < BT_TN; i++) begin
      r.f0[i] = base.f0[i] ^ 9'(d);
      r.f1[i] = base.f1[i] ^ 12'(d);
      r.f2[i] = base.f2[i] ^ 11'(d);
    end
    return r;
  endfunction

  always_comb begin
    logic [2:0] d_arch;
    d_arch       = {arch_hsym[0], arch_hsym[1], arch_hsym[2]};
    arch_sr_d    = arch_taken_valid ? {arch_sr_q[ARCH_SR_W-4:0], d_arch} : arch_sr_q;
    arch_ex_fh_d = arch_taken_valid ? xor_ex_fh(arch_ex_base, d_arch)    : arch_ex_fh_q;
    arch_sc_fh_d = arch_taken_valid ? xor_sc_fh(arch_sc_base, d_arch)    : arch_sc_fh_q;
    arch_bt_fh_d = arch_taken_valid ? xor_bt_fh(arch_bt_base, d_arch)    : arch_bt_fh_q;
  end

  // ---- Linearized architectural RAS update (100% bit-exact to circular aras_rot[0..31], ZERO barrel rotator!) ----
  always_comb begin
    logic [FTB_VA_BITS-1:0] av;
    logic [HSYM_W-1:0]      af;
    av              = sv39_pack(arch_ras_val);
    af              = fold3_u32(arch_ras_val[32:1]);
    aras_lin_d      = aras_lin_q;
    aras_fold_lin_d = aras_fold_lin_q;
    aras_cnt_d      = aras_cnt_q;
    aras_top_d      = aras_top_q;
    aras_fold_top_d = aras_fold_top_q;
    if (arch_ras_op == 2'd1) begin
      if (aras_cnt_q < RAS_CNT_W'(RAS_DEPTH)) begin
        aras_lin_d[aras_cnt_q[RAS_PTR_W-1:0]]      = av;
        aras_fold_lin_d[aras_cnt_q[RAS_PTR_W-1:0]] = af;
        aras_cnt_d                                 = aras_cnt_q + RAS_CNT_W'(1);
      end else begin
        for (int j = 0; j < RAS_DEPTH - 1; j++) begin
          aras_lin_d[j]      = aras_lin_q[j + 1];
          aras_fold_lin_d[j] = aras_fold_lin_q[j + 1];
        end
        aras_lin_d[RAS_DEPTH - 1]      = av;
        aras_fold_lin_d[RAS_DEPTH - 1] = af;
      end
      aras_top_d      = av;
      aras_fold_top_d = af;
    end else if (arch_ras_op == 2'd2 && aras_cnt_q != '0) begin
      aras_cnt_d      = aras_cnt_q - RAS_CNT_W'(1);
      aras_top_d      = (aras_cnt_q > RAS_CNT_W'(1))
                        ? aras_lin_q[RAS_PTR_W'(aras_cnt_q - RAS_CNT_W'(2))] : '0;
      aras_fold_top_d = (aras_cnt_q > RAS_CNT_W'(1))
                        ? aras_fold_lin_q[RAS_PTR_W'(aras_cnt_q - RAS_CNT_W'(2))] : '0;
    end
  end

  // ---- Speculative history update ----
  // S7: Merge mutually-exclusive override (u_n1_ck, !refetch) & refetch (u_r1_ck, refetch) into ONE
  //     shared bpu_hist_vec_rf (u_ovr_rf); keep u_q1 pure-FF (spec_q.head + pre-decoded one-hot q1_s*_oh_q)
  //     so late S2 ovr/issue NEVER enters a 1024b MUX4 rotator!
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

  // 1) Pure-FF S0 issue folded-history rotator (u_q1 equivalent, zero decode via q1_s*_oh_q, deduplicated 33 taps)
  logic [3:0][L1_N-1:0]  q1_ring_l1;
  logic [15:0][L2_N-1:0] q1_ring_l2;
  ex_fh_t                q1_ex_fh;
  sc_fh_t                q1_sc_fh;
  bt_fh_t                q1_bt_fh;
  logic [HR_PTR_W-1:0]   q1_head;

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
    logic [2:0]            d_g0;
    logic [EX_TN-1:0][2:0] ex_r;
    d_g0    = {g0_h_bits[0], g0_h_bits[1], g0_h_bits[2]};
    q1_head = spec_q.head + HR_PTR_W'(3);

    for (int i = 0; i < EX_TN; i++) begin
      ex_r[i][0] = ring_rot_rd_oh(q1_ring_l2, q1_s2_oh_q, q1_s3_oh_q, q1_s4_oh_q, ex_ghr_len(i));
      ex_r[i][1] = ring_rot_rd_oh(q1_ring_l2, q1_s2_oh_q, q1_s3_oh_q, q1_s4_oh_q, ex_ghr_len(i) - 1);
      ex_r[i][2] = ring_rot_rd_oh(q1_ring_l2, q1_s2_oh_q, q1_s3_oh_q, q1_s4_oh_q, ex_ghr_len(i) - 2);
      for (int k = 0; k < EX_FH_K; k++) begin
        logic [EX_FH_W-1:0] acc;
        acc = rotl_const_ex(spec_q.ex_fh[k][i], 3, ex_fh_len(k));
        acc[(ex_ghr_len(i) + 2) % ex_fh_len(k)] ^= ex_r[i][0];
        acc[(ex_ghr_len(i) + 1) % ex_fh_len(k)] ^= ex_r[i][1];
        acc[(ex_ghr_len(i))     % ex_fh_len(k)] ^= ex_r[i][2];
        q1_ex_fh[k][i] = acc ^ EX_FH_W'(d_g0);
      end
    end

    q1_sc_fh.f0 = {spec_q.sc_fh.f0[0], d_g0};
    begin
      logic               r12, r20, r21, r22;
      logic [EX_FH_W-1:0] a1, a2;
      r12 = ring_rot_rd_oh(q1_ring_l2, q1_s2_oh_q, q1_s3_oh_q, q1_s4_oh_q, sc_ghr_len(1) - 2);
      a1  = rotl_const_ex({3'd0, spec_q.sc_fh.f1}, 3, SC_FH_LEN);
      a1[(sc_ghr_len(1) + 2) % SC_FH_LEN] ^= ex_r[1][1];
      a1[(sc_ghr_len(1) + 1) % SC_FH_LEN] ^= ex_r[1][2];
      a1[(sc_ghr_len(1))     % SC_FH_LEN] ^= r12;
      q1_sc_fh.f1 = a1[SC_FH_LEN-1:0] ^ SC_FH_LEN'(d_g0);

      r20 = ring_rot_rd_oh(q1_ring_l2, q1_s2_oh_q, q1_s3_oh_q, q1_s4_oh_q, sc_ghr_len(2));
      r21 = ring_rot_rd_oh(q1_ring_l2, q1_s2_oh_q, q1_s3_oh_q, q1_s4_oh_q, sc_ghr_len(2) - 1);
      r22 = ring_rot_rd_oh(q1_ring_l2, q1_s2_oh_q, q1_s3_oh_q, q1_s4_oh_q, sc_ghr_len(2) - 2);
      a2  = rotl_const_ex({3'd0, spec_q.sc_fh.f2}, 3, SC_FH_LEN);
      a2[(sc_ghr_len(2) + 2) % SC_FH_LEN] ^= r20;
      a2[(sc_ghr_len(2) + 1) % SC_FH_LEN] ^= r21;
      a2[(sc_ghr_len(2))     % SC_FH_LEN] ^= r22;
      q1_sc_fh.f2 = a2[SC_FH_LEN-1:0] ^ SC_FH_LEN'(d_g0);
    end

    for (int i = 0; i < BT_TN; i++) begin
      logic               r0, r1, r2;
      logic [EX_FH_W-1:0] a0, a1, a2;
      r0 = ring_rot_rd_oh(q1_ring_l2, q1_s2_oh_q, q1_s3_oh_q, q1_s4_oh_q, bt_ghr_len(i));
      r1 = ring_rot_rd_oh(q1_ring_l2, q1_s2_oh_q, q1_s3_oh_q, q1_s4_oh_q, bt_ghr_len(i) - 1);
      r2 = (bt_ghr_len(i) == 180) ? ex_r[5][0]
                                  : ring_rot_rd_oh(q1_ring_l2, q1_s2_oh_q, q1_s3_oh_q, q1_s4_oh_q, bt_ghr_len(i) - 2);

      a0 = rotl_const_ex({3'd0, spec_q.bt_fh.f0[i]}, 3, bt_fh_len(0));
      a0[(bt_ghr_len(i) + 2) % bt_fh_len(0)] ^= r0;
      a0[(bt_ghr_len(i) + 1) % bt_fh_len(0)] ^= r1;
      a0[(bt_ghr_len(i))     % bt_fh_len(0)] ^= r2;
      q1_bt_fh.f0[i] = a0[8:0] ^ 9'(d_g0);

      a1 = rotl_const_ex(spec_q.bt_fh.f1[i], 3, bt_fh_len(1));
      a1[(bt_ghr_len(i) + 2) % bt_fh_len(1)] ^= r0;
      a1[(bt_ghr_len(i) + 1) % bt_fh_len(1)] ^= r1;
      a1[(bt_ghr_len(i))     % bt_fh_len(1)] ^= r2;
      q1_bt_fh.f1[i] = a1[11:0] ^ 12'(d_g0);

      a2 = rotl_const_ex({1'b0, spec_q.bt_fh.f2[i]}, 3, bt_fh_len(2));
      a2[(bt_ghr_len(i) + 2) % bt_fh_len(2)] ^= r0;
      a2[(bt_ghr_len(i) + 1) % bt_fh_len(2)] ^= r1;
      a2[(bt_ghr_len(i))     % bt_fh_len(2)] ^= r2;
      q1_bt_fh.f2[i] = a2[10:0] ^ 11'(d_g0);
    end
  end

  // 2) Shared override + refetch history rotator (replaces BOTH u_n1_ck & u_r1_ck!)
  //    - Balanced one-hot MUX4 banks parameterized over HR_BITS (faster & zero reg->out violations!)
  //    - Deduplicated 59 unique ring taps across ExTAGE/SC/BackTAGE
  //    - Pre-XORs rotl(fh) ^ d before late ring tap so tap hits ONLY 1 XOR2!
  logic [3:0]            ovr_s0_oh, ovr_s1_oh, ovr_s2_oh, ovr_s3_oh;
  logic [L4_N-1:0]       ovr_s4_oh;
  logic [3:0][L1_N-1:0]  ovr_ring_l1;
  logic [15:0][L2_N-1:0] ovr_ring_l2;
  logic [EX_TN-1:0][5:0] ovr_ex_tap;
  logic [5:0]            ovr_sc2_tap;
  logic [BT_TN-1:0][5:0] ovr_bt_tap;
  logic [2:0]            ovr_d1, ovr_d2;
  logic [HR_PTR_W-1:0]   ovr_rf_head;
  ex_fh_t                ovr_h_ex_fh, ovr_ex_p1_d1, ovr_ex_p1_spec, ovr_ex_p2;
  sc_fh_t                ovr_h_sc_fh, ovr_sc_p1_d1, ovr_sc_p1_spec, ovr_sc_p2;
  bt_fh_t                ovr_h_bt_fh, ovr_bt_p1_d1, ovr_bt_p1_spec, ovr_bt_p2;
  hist_ck_t              ovr_next1_ck, ovr_next2_ck;

  always_comb begin
    logic [3:0]        hr_s0, hr_s1, hr_s2, hr_s3, h_s0, h_s1, h_s2, h_s3;
    logic [L4_N-1:0]   hr_s4, h_s4;
    logic [HSYM_W-1:0] s1;

    hr_s0 = 4'd1 << hr_ck.head[1:0];       h_s0 = 4'd1 << h_ck.head[1:0];
    hr_s1 = 4'd1 << hr_ck.head[3:2];       h_s1 = 4'd1 << h_ck.head[3:2];
    hr_s2 = 4'd1 << hr_ck.head[5:4];       h_s2 = 4'd1 << h_ck.head[5:4];
    hr_s3 = 4'd1 << hr_ck.head[7:6];       h_s3 = 4'd1 << h_ck.head[7:6];
    hr_s4 = L4_N'(1) << hr_ck.head[HR_PTR_W-1:8];
    h_s4  = L4_N'(1) << h_ck.head[HR_PTR_W-1:8];

    ovr_rf_head = refetch ? hr_ck.head  : h_ck.head;
    ovr_s0_oh   = refetch ? hr_s0 : h_s0;
    ovr_s1_oh   = refetch ? hr_s1 : h_s1;
    ovr_s2_oh   = refetch ? hr_s2 : h_s2;
    ovr_s3_oh   = refetch ? hr_s3 : h_s3;
    ovr_s4_oh   = refetch ? hr_s4 : h_s4;
    ovr_h_ex_fh = refetch ? hr_ck.ex_fh : h_ck.ex_fh;
    ovr_h_sc_fh = refetch ? hr_ck.sc_fh : h_ck.sc_fh;
    ovr_h_bt_fh = refetch ? hr_ck.bt_fh : h_ck.bt_fh;
    s1          = refetch ? hr_push_bits : h_push_bits;
    ovr_d1      = {s1[0], s1[1], s1[2]};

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
    for (int i = 0; i < EX_TN; i++) begin
      int unsigned gl;
      gl = ex_ghr_len(i);
      ovr_ex_tap[i][0] = ring_rot_rd_oh(ovr_ring_l2, ovr_s2_oh, ovr_s3_oh, ovr_s4_oh, gl);
      ovr_ex_tap[i][1] = ring_rot_rd_oh(ovr_ring_l2, ovr_s2_oh, ovr_s3_oh, ovr_s4_oh, gl - 1);
      ovr_ex_tap[i][2] = ring_rot_rd_oh(ovr_ring_l2, ovr_s2_oh, ovr_s3_oh, ovr_s4_oh, gl - 2);
      ovr_ex_tap[i][3] = ring_rot_rd_oh(ovr_ring_l2, ovr_s2_oh, ovr_s3_oh, ovr_s4_oh, gl - 3);
      ovr_ex_tap[i][4] = ring_rot_rd_oh(ovr_ring_l2, ovr_s2_oh, ovr_s3_oh, ovr_s4_oh, gl - 4);
      if (gl == 5) ovr_ex_tap[i][5] = ovr_d1[2];
      else         ovr_ex_tap[i][5] = ring_rot_rd_oh(ovr_ring_l2, ovr_s2_oh, ovr_s3_oh, ovr_s4_oh, gl - 5);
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

  // 1-symbol push (d1 only, ZERO dependency on rf_g0_ck_h_bits -> drives rf_post_* cleanly!)
  // Pre-XOR rotl3(fh) ^ d1 BEFORE late ring tap so tap hits ONLY 1 XOR2!
  always_comb begin
    logic ovr_en1;
    ovr_en1 = refetch ? hr_push_n : 1'b1;

    for (int i = 0; i < EX_TN; i++) begin
      int unsigned gl;
      gl = ex_ghr_len(i);
      for (int k = 0; k < EX_FH_K; k++) begin
        int unsigned        fl;
        logic [EX_FH_W-1:0] pre, tm;
        fl = ex_fh_len(k);
        pre = rotl_const_ex(ovr_h_ex_fh[k][i], 3, fl) ^ EX_FH_W'(ovr_d1);
        tm  = '0;
        tm[(gl + 2) % fl] = ovr_ex_tap[i][0];
        tm[(gl + 1) % fl] = ovr_ex_tap[i][1];
        tm[ gl      % fl] = ovr_ex_tap[i][2];
        ovr_ex_p1_d1[k][i] = pre ^ tm;
      end
    end

    ovr_sc_p1_d1.f0 = {ovr_h_sc_fh.f0[0], ovr_d1};
    begin
      int unsigned          gl1, gl2;
      logic [SC_FH_LEN-1:0] pre1, pre2, tm1, tm2;
      gl1  = sc_ghr_len(1);
      gl2  = sc_ghr_len(2);
      pre1 = {ovr_h_sc_fh.f1[SC_FH_LEN-4:0], ovr_h_sc_fh.f1[SC_FH_LEN-1:SC_FH_LEN-3]} ^ SC_FH_LEN'(ovr_d1);
      tm1  = '0;
      tm1[(gl1 + 2) % SC_FH_LEN] = ovr_ex_tap[1][1];
      tm1[(gl1 + 1) % SC_FH_LEN] = ovr_ex_tap[1][2];
      tm1[ gl1      % SC_FH_LEN] = ovr_ex_tap[1][3];
      ovr_sc_p1_d1.f1 = pre1 ^ tm1;

      pre2 = {ovr_h_sc_fh.f2[SC_FH_LEN-4:0], ovr_h_sc_fh.f2[SC_FH_LEN-1:SC_FH_LEN-3]} ^ SC_FH_LEN'(ovr_d1);
      tm2  = '0;
      tm2[(gl2 + 2) % SC_FH_LEN] = ovr_sc2_tap[0];
      tm2[(gl2 + 1) % SC_FH_LEN] = ovr_sc2_tap[1];
      tm2[ gl2      % SC_FH_LEN] = ovr_sc2_tap[2];
      ovr_sc_p1_d1.f2 = pre2 ^ tm2;
    end

    for (int i = 0; i < BT_TN; i++) begin
      int unsigned gl;
      logic [8:0]  p0, m0;
      logic [11:0] p1, m1;
      logic [10:0] p2, m2;
      gl = bt_ghr_len(i);
      p0 = {ovr_h_bt_fh.f0[i][5:0], ovr_h_bt_fh.f0[i][8:6]} ^ 9'(ovr_d1);
      m0 = '0;
      m0[(gl + 2) % bt_fh_len(0)] = ovr_bt_tap[i][0];
      m0[(gl + 1) % bt_fh_len(0)] = ovr_bt_tap[i][1];
      m0[ gl      % bt_fh_len(0)] = ovr_bt_tap[i][2];
      ovr_bt_p1_d1.f0[i] = p0 ^ m0;

      p1 = {ovr_h_bt_fh.f1[i][8:0], ovr_h_bt_fh.f1[i][11:9]} ^ 12'(ovr_d1);
      m1 = '0;
      m1[(gl + 2) % bt_fh_len(1)] = ovr_bt_tap[i][0];
      m1[(gl + 1) % bt_fh_len(1)] = ovr_bt_tap[i][1];
      m1[ gl      % bt_fh_len(1)] = ovr_bt_tap[i][2];
      ovr_bt_p1_d1.f1[i] = p1 ^ m1;

      p2 = {ovr_h_bt_fh.f2[i][7:0], ovr_h_bt_fh.f2[i][10:8]} ^ 11'(ovr_d1);
      m2 = '0;
      m2[(gl + 2) % bt_fh_len(2)] = ovr_bt_tap[i][0];
      m2[(gl + 1) % bt_fh_len(2)] = ovr_bt_tap[i][1];
      m2[ gl      % bt_fh_len(2)] = ovr_bt_tap[i][2];
      ovr_bt_p1_d1.f2[i] = p2 ^ m2;
    end

    ovr_next1_ck.head  = ovr_en1 ? (ovr_rf_head + HR_PTR_W'(3)) : ovr_rf_head;
    ovr_next1_ck.ex_fh = ovr_en1 ? ovr_ex_p1_d1 : ovr_h_ex_fh;
    ovr_next1_ck.sc_fh = ovr_en1 ? ovr_sc_p1_d1 : ovr_h_sc_fh;
    ovr_next1_ck.bt_fh = ovr_en1 ? ovr_bt_p1_d1 : ovr_h_bt_fh;
  end

  // 2-symbol & spec_d 1-symbol push (pre-selects d_p1_spec before pre-XOR; cuts 1 mux level & 358b XORs!)
  assign ovr_d2 = {rf_g0_ck_h_bits[0], rf_g0_ck_h_bits[1], rf_g0_ck_h_bits[2]};

  always_comb begin
    logic [2:0] d_p1_spec;
    d_p1_spec = (refetch && !hr_push_n) ? ovr_d2 : ovr_d1;

    for (int i = 0; i < EX_TN; i++) begin
      int unsigned gl;
      gl = ex_ghr_len(i);
      for (int k = 0; k < EX_FH_K; k++) begin
        int unsigned        fl;
        logic [EX_FH_W-1:0] pre1, tm1, pre2, tm2;
        fl   = ex_fh_len(k);
        pre1 = rotl_const_ex(ovr_h_ex_fh[k][i], 3, fl) ^ EX_FH_W'(d_p1_spec);
        tm1  = '0;
        tm1[(gl + 2) % fl] = ovr_ex_tap[i][0];
        tm1[(gl + 1) % fl] = ovr_ex_tap[i][1];
        tm1[ gl      % fl] = ovr_ex_tap[i][2];
        ovr_ex_p1_spec[k][i] = pre1 ^ tm1;

        pre2 = rotl_const_ex(ovr_h_ex_fh[k][i], 6, fl) ^ EX_FH_W'({ovr_d1, ovr_d2});
        tm2  = '0;
        tm2[(gl + 5) % fl] = ovr_ex_tap[i][0];
        tm2[(gl + 4) % fl] = ovr_ex_tap[i][1];
        tm2[(gl + 3) % fl] = ovr_ex_tap[i][2];
        tm2[(gl + 2) % fl] = ovr_ex_tap[i][3];
        tm2[(gl + 1) % fl] = ovr_ex_tap[i][4];
        tm2[ gl      % fl] = ovr_ex_tap[i][5];
        ovr_ex_p2[k][i] = pre2 ^ tm2;
      end
    end

    ovr_sc_p1_spec.f0 = {ovr_h_sc_fh.f0[0], d_p1_spec};
    ovr_sc_p2.f0      = {ovr_d1[0], ovr_d2};
    begin
      int unsigned          gl1, gl2;
      logic [SC_FH_LEN-1:0] p1a, m1a, p1b, m1b, p2a, m2a, p2b, m2b;
      gl1 = sc_ghr_len(1);
      gl2 = sc_ghr_len(2);

      p1a = {ovr_h_sc_fh.f1[SC_FH_LEN-4:0], ovr_h_sc_fh.f1[SC_FH_LEN-1:SC_FH_LEN-3]} ^ SC_FH_LEN'(d_p1_spec);
      m1a = '0;
      m1a[(gl1 + 2) % SC_FH_LEN] = ovr_ex_tap[1][1];
      m1a[(gl1 + 1) % SC_FH_LEN] = ovr_ex_tap[1][2];
      m1a[ gl1      % SC_FH_LEN] = ovr_ex_tap[1][3];
      ovr_sc_p1_spec.f1 = p1a ^ m1a;

      p1b = {ovr_h_sc_fh.f1[SC_FH_LEN-7:0], ovr_h_sc_fh.f1[SC_FH_LEN-1:SC_FH_LEN-6]} ^ SC_FH_LEN'({ovr_d1, ovr_d2});
      m1b = '0;
      m1b[(gl1 + 5) % SC_FH_LEN] = ovr_ex_tap[1][1];
      m1b[(gl1 + 4) % SC_FH_LEN] = ovr_ex_tap[1][2];
      m1b[(gl1 + 3) % SC_FH_LEN] = ovr_ex_tap[1][3];
      m1b[(gl1 + 2) % SC_FH_LEN] = ovr_ex_tap[1][4];
      m1b[(gl1 + 1) % SC_FH_LEN] = ovr_ex_tap[1][5];
      m1b[ gl1      % SC_FH_LEN] = ovr_ex_tap[0][0];
      ovr_sc_p2.f1 = p1b ^ m1b;

      p2a = {ovr_h_sc_fh.f2[SC_FH_LEN-4:0], ovr_h_sc_fh.f2[SC_FH_LEN-1:SC_FH_LEN-3]} ^ SC_FH_LEN'(d_p1_spec);
      m2a = '0;
      m2a[(gl2 + 2) % SC_FH_LEN] = ovr_sc2_tap[0];
      m2a[(gl2 + 1) % SC_FH_LEN] = ovr_sc2_tap[1];
      m2a[ gl2      % SC_FH_LEN] = ovr_sc2_tap[2];
      ovr_sc_p1_spec.f2 = p2a ^ m2a;

      p2b = {ovr_h_sc_fh.f2[SC_FH_LEN-7:0], ovr_h_sc_fh.f2[SC_FH_LEN-1:SC_FH_LEN-6]} ^ SC_FH_LEN'({ovr_d1, ovr_d2});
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
      logic [8:0]  p0a, p0b, m0a, m0b;
      logic [11:0] p1a, p1b, m1a, m1b;
      logic [10:0] p2a, p2b, m2a, m2b;
      gl = bt_ghr_len(i);

      p0a = {ovr_h_bt_fh.f0[i][5:0], ovr_h_bt_fh.f0[i][8:6]} ^ 9'(d_p1_spec);
      m0a = '0;
      m0a[(gl + 2) % bt_fh_len(0)] = ovr_bt_tap[i][0];
      m0a[(gl + 1) % bt_fh_len(0)] = ovr_bt_tap[i][1];
      m0a[ gl      % bt_fh_len(0)] = ovr_bt_tap[i][2];
      ovr_bt_p1_spec.f0[i] = p0a ^ m0a;

      p0b = {ovr_h_bt_fh.f0[i][2:0], ovr_h_bt_fh.f0[i][8:3]} ^ 9'({ovr_d1, ovr_d2});
      m0b = '0;
      m0b[(gl + 5) % bt_fh_len(0)] = ovr_bt_tap[i][0];
      m0b[(gl + 4) % bt_fh_len(0)] = ovr_bt_tap[i][1];
      m0b[(gl + 3) % bt_fh_len(0)] = ovr_bt_tap[i][2];
      m0b[(gl + 2) % bt_fh_len(0)] = ovr_bt_tap[i][3];
      m0b[(gl + 1) % bt_fh_len(0)] = ovr_bt_tap[i][4];
      m0b[ gl      % bt_fh_len(0)] = ovr_bt_tap[i][5];
      ovr_bt_p2.f0[i] = p0b ^ m0b;

      p1a = {ovr_h_bt_fh.f1[i][8:0], ovr_h_bt_fh.f1[i][11:9]} ^ 12'(d_p1_spec);
      m1a = '0;
      m1a[(gl + 2) % bt_fh_len(1)] = ovr_bt_tap[i][0];
      m1a[(gl + 1) % bt_fh_len(1)] = ovr_bt_tap[i][1];
      m1a[ gl      % bt_fh_len(1)] = ovr_bt_tap[i][2];
      ovr_bt_p1_spec.f1[i] = p1a ^ m1a;

      p1b = {ovr_h_bt_fh.f1[i][5:0], ovr_h_bt_fh.f1[i][11:6]} ^ 12'({ovr_d1, ovr_d2});
      m1b = '0;
      m1b[(gl + 5) % bt_fh_len(1)] = ovr_bt_tap[i][0];
      m1b[(gl + 4) % bt_fh_len(1)] = ovr_bt_tap[i][1];
      m1b[(gl + 3) % bt_fh_len(1)] = ovr_bt_tap[i][2];
      m1b[(gl + 2) % bt_fh_len(1)] = ovr_bt_tap[i][3];
      m1b[(gl + 1) % bt_fh_len(1)] = ovr_bt_tap[i][4];
      m1b[ gl      % bt_fh_len(1)] = ovr_bt_tap[i][5];
      ovr_bt_p2.f1[i] = p1b ^ m1b;

      p2a = {ovr_h_bt_fh.f2[i][7:0], ovr_h_bt_fh.f2[i][10:8]} ^ 11'(d_p1_spec);
      m2a = '0;
      m2a[(gl + 2) % bt_fh_len(2)] = ovr_bt_tap[i][0];
      m2a[(gl + 1) % bt_fh_len(2)] = ovr_bt_tap[i][1];
      m2a[ gl      % bt_fh_len(2)] = ovr_bt_tap[i][2];
      ovr_bt_p1_spec.f2[i] = p2a ^ m2a;

      p2b = {ovr_h_bt_fh.f2[i][4:0], ovr_h_bt_fh.f2[i][10:5]} ^ 11'({ovr_d1, ovr_d2});
      m2b = '0;
      m2b[(gl + 5) % bt_fh_len(2)] = ovr_bt_tap[i][0];
      m2b[(gl + 4) % bt_fh_len(2)] = ovr_bt_tap[i][1];
      m2b[(gl + 3) % bt_fh_len(2)] = ovr_bt_tap[i][2];
      m2b[(gl + 2) % bt_fh_len(2)] = ovr_bt_tap[i][3];
      m2b[(gl + 1) % bt_fh_len(2)] = ovr_bt_tap[i][4];
      m2b[ gl      % bt_fh_len(2)] = ovr_bt_tap[i][5];
      ovr_bt_p2.f2[i] = p2b ^ m2b;
    end

    ovr_next2_ck.head  = hr_push_n ? (ovr_rf_head + HR_PTR_W'(6)) : (ovr_rf_head + HR_PTR_W'(3));
    ovr_next2_ck.ex_fh = hr_push_n ? ovr_ex_p2 : ovr_ex_p1_spec;
    ovr_next2_ck.sc_fh = hr_push_n ? ovr_sc_p2 : ovr_sc_p1_spec;
    ovr_next2_ck.bt_fh = hr_push_n ? ovr_bt_p2 : ovr_bt_p1_spec;
  end

  // 3) Architectural refetch folded histories + flat 1-mux spec_rf_post (cuts 1 mux off hr_ck -> rf_post_ck!)
  hist_ck_t spec_r1_ar_ck, spec_rf_g0_ar_ck, spec_rf_post;
  always_comb begin
    logic [2:0] d_rf_ar;
    logic       rf_post_use_p1;
    hist_ck_t   rf_post_base;
    d_rf_ar                = {rf_g0_ar_h_bits[0], rf_g0_ar_h_bits[1], rf_g0_ar_h_bits[2]};
    spec_r1_ar_ck.head     = '0;
    spec_r1_ar_ck.ex_fh    = arch_ex_fh_q;
    spec_r1_ar_ck.sc_fh    = arch_sc_fh_q;
    spec_r1_ar_ck.bt_fh    = arch_bt_fh_q;

    spec_rf_g0_ar_ck.head  = HR_PTR_W'(3);
    spec_rf_g0_ar_ck.ex_fh = xor_ex_fh(arch_ex_base, d_rf_ar);
    spec_rf_g0_ar_ck.sc_fh = xor_sc_fh(arch_sc_base, d_rf_ar);
    spec_rf_g0_ar_ck.bt_fh = xor_bt_fh(arch_bt_base, d_rf_ar);

    rf_post_use_p1         = (hr_mode == M_CK) && hr_push_n;
    rf_post_base           = (hr_mode == M_CK) ? hr_ck : spec_r1_ar_ck;
    spec_rf_post.head      = rf_post_use_p1 ? (ovr_rf_head + HR_PTR_W'(3)) : rf_post_base.head;
    spec_rf_post.ex_fh     = rf_post_use_p1 ? ovr_ex_p1_d1                 : rf_post_base.ex_fh;
    spec_rf_post.sc_fh     = rf_post_use_p1 ? ovr_sc_p1_d1                 : rf_post_base.sc_fh;
    spec_rf_post.bt_fh     = rf_post_use_p1 ? ovr_bt_p1_d1                 : rf_post_base.bt_fh;
  end

  // 4) Flat 1-level one-hot 4-way spec_d.{head, ex_fh, sc_fh, bt_fh} (rotator hits ONLY 2 gates to D!)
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
      non_rot_ck = '{head: spec_q.head, ex_fh: spec_q.ex_fh, sc_fh: spec_q.sc_fh, bt_fh: spec_q.bt_fh};
    end

    // Pairwise-disjoint 4-way one-hot AOI2222 mux directly into spec_q/D!
    spec_d.head  = (q1_head                   & {HR_PTR_W{use_q1}})
                 | ((ovr_rf_head + HR_PTR_W'(6)) & {HR_PTR_W{sel_p2}})
                 | ((ovr_rf_head + HR_PTR_W'(3)) & {HR_PTR_W{sel_p1}})
                 | (non_rot_ck.head           & {HR_PTR_W{sel_non_rot}});
    spec_d.ex_fh = (q1_ex_fh        & {$bits(ex_fh_t){use_q1}})
                 | (ovr_ex_p2       & {$bits(ex_fh_t){sel_p2}})
                 | (ovr_ex_p1_spec  & {$bits(ex_fh_t){sel_p1}})
                 | (non_rot_ck.ex_fh & {$bits(ex_fh_t){sel_non_rot}});
    spec_d.sc_fh = (q1_sc_fh        & {$bits(sc_fh_t){use_q1}})
                 | (ovr_sc_p2       & {$bits(sc_fh_t){sel_p2}})
                 | (ovr_sc_p1_spec  & {$bits(sc_fh_t){sel_p1}})
                 | (non_rot_ck.sc_fh & {$bits(sc_fh_t){sel_non_rot}});
    spec_d.bt_fh = (q1_bt_fh        & {$bits(bt_fh_t){use_q1}})
                 | (ovr_bt_p2       & {$bits(bt_fh_t){sel_p2}})
                 | (ovr_bt_p1_spec  & {$bits(bt_fh_t){sel_p1}})
                 | (non_rot_ck.bt_fh & {$bits(bt_fh_t){sel_non_rot}});

    // Pre-decode next spec_d.head one-hot slices for cycle T+1 u_q1
    q1_s0_oh_d = 4'd1 << spec_d.head[1:0];
    q1_s1_oh_d = 4'd1 << spec_d.head[3:2];
    q1_s2_oh_d = 4'd1 << spec_d.head[5:4];
    q1_s3_oh_d = 4'd1 << spec_d.head[7:6];
    q1_s4_oh_d = L4_N'(1) << spec_d.head[HR_PTR_W-1:8];
  end

  // Flat single-stage spec_d.ring writer:
  //   - Pre-decodes hr_ck.head (+0..+5) & h_ck.head (+0..+2) IN PARALLEL before refetch!
  //   - Gates 32b hi-vectors ONCE with en_012 / en_345 / use_q1 (cuts refetch->ring by ~280 ps!).
  logic [HR_BITS-1:0] ring_non_q1;

  always_comb begin
    logic [HR_PTR_W-1:0] hrp0, hrp1, hrp2, hrp3, hrp4, hrp5;
    logic [HR_PTR_W-1:0] hp0, hp1, hp2, qp0, qp1, qp2;
    logic [LO_N-1:0]     hr_lo0, hr_lo1, hr_lo2, hr_lo3, hr_lo4, hr_lo5;
    logic [HI_N-1:0]     hr_hi0, hr_hi1, hr_hi2, hr_hi3, hr_hi4, hr_hi5;
    logic [LO_N-1:0]     h_lo0, h_lo1, h_lo2, qlo0, qlo1, qlo2;
    logic [HI_N-1:0]     h_hi0, h_hi1, h_hi2, qhi0, qhi1, qhi2;
    logic [LO_N-1:0]     olo0, olo1, olo2;
    logic [HI_N-1:0]     ehi0, ehi1, ehi2, ehi3, ehi4, ehi5, qehi0, qehi1, qehi2;
    logic                w1_en, w2_en, en_012, en_345, use_arch, ar_g0_en;
    logic [HSYM_W-1:0]   sym_012;

    // Parallel +0..+5 / +0..+2 pre-decode from hr_ck.head, h_ck.head, spec_q.head (ZERO refetch before adders!)
    hrp0 = hr_ck.head;
    hrp1 = hr_ck.head + HR_PTR_W'(1);
    hrp2 = hr_ck.head + HR_PTR_W'(2);
    hrp3 = hr_ck.head + HR_PTR_W'(3);
    hrp4 = hr_ck.head + HR_PTR_W'(4);
    hrp5 = hr_ck.head + HR_PTR_W'(5);
    hr_lo0 = LO_N'(1) << hrp0[LO_W-1:0]; hr_hi0 = HI_N'(1) << hrp0[HR_PTR_W-1:LO_W];
    hr_lo1 = LO_N'(1) << hrp1[LO_W-1:0]; hr_hi1 = HI_N'(1) << hrp1[HR_PTR_W-1:LO_W];
    hr_lo2 = LO_N'(1) << hrp2[LO_W-1:0]; hr_hi2 = HI_N'(1) << hrp2[HR_PTR_W-1:LO_W];
    hr_lo3 = LO_N'(1) << hrp3[LO_W-1:0]; hr_hi3 = HI_N'(1) << hrp3[HR_PTR_W-1:LO_W];
    hr_lo4 = LO_N'(1) << hrp4[LO_W-1:0]; hr_hi4 = HI_N'(1) << hrp4[HR_PTR_W-1:LO_W];
    hr_lo5 = LO_N'(1) << hrp5[LO_W-1:0]; hr_hi5 = HI_N'(1) << hrp5[HR_PTR_W-1:LO_W];

    hp0 = h_ck.head;
    hp1 = h_ck.head + HR_PTR_W'(1);
    hp2 = h_ck.head + HR_PTR_W'(2);
    h_lo0 = LO_N'(1) << hp0[LO_W-1:0]; h_hi0 = HI_N'(1) << hp0[HR_PTR_W-1:LO_W];
    h_lo1 = LO_N'(1) << hp1[LO_W-1:0]; h_hi1 = HI_N'(1) << hp1[HR_PTR_W-1:LO_W];
    h_lo2 = LO_N'(1) << hp2[LO_W-1:0]; h_hi2 = HI_N'(1) << hp2[HR_PTR_W-1:LO_W];

    qp0 = spec_q.head;
    qp1 = spec_q.head + HR_PTR_W'(1);
    qp2 = spec_q.head + HR_PTR_W'(2);
    qlo0 = LO_N'(1) << qp0[LO_W-1:0]; qhi0 = HI_N'(1) << qp0[HR_PTR_W-1:LO_W];
    qlo1 = LO_N'(1) << qp1[LO_W-1:0]; qhi1 = HI_N'(1) << qp1[HR_PTR_W-1:LO_W];
    qlo2 = LO_N'(1) << qp2[LO_W-1:0]; qhi2 = HI_N'(1) << qp2[HR_PTR_W-1:LO_W];

    w1_en    = refetch ? ((hr_mode == M_CK) && hr_push_n) : use_n1_ck1;
    w2_en    = refetch && (hr_mode == M_CK) && rf_s0_go && rf_g0_ck_h_en;
    en_012   = w1_en || w2_en;
    en_345   = w1_en && w2_en;
    sym_012  = w1_en ? (refetch ? hr_push_bits : h_push_bits) : rf_g0_ck_h_bits;
    use_arch = refetch && (hr_mode != M_CK);
    ar_g0_en = rf_s0_go && rf_g0_ar_h_en;

    // Gate hi-vectors ONCE (32b each) so all 1024b one-hot masks are already enable-gated!
    olo0  = refetch ? hr_lo0 : h_lo0;
    olo1  = refetch ? hr_lo1 : h_lo1;
    olo2  = refetch ? hr_lo2 : h_lo2;
    ehi0  = en_012 ? (refetch ? hr_hi0 : h_hi0) : '0;
    ehi1  = en_012 ? (refetch ? hr_hi1 : h_hi1) : '0;
    ehi2  = en_012 ? (refetch ? hr_hi2 : h_hi2) : '0;
    ehi3  = en_345 ? hr_hi3 : '0;
    ehi4  = en_345 ? hr_hi4 : '0;
    ehi5  = en_345 ? hr_hi5 : '0;
    qehi0 = use_q1 ? qhi0 : '0;
    qehi1 = use_q1 ? qhi1 : '0;
    qehi2 = use_q1 ? qhi2 : '0;

    for (int hi = 0; hi < HI_N; hi++) begin
      for (int lo = 0; lo < LO_N; lo++) begin
        logic m0, m1, m2, m3, m4, m5, q0, q1, q2;
        logic w_ovr, w_q1, ovr_val, ovr_rf_bit;
        m0 = ehi0[hi] & olo0[lo];
        m1 = ehi1[hi] & olo1[lo];
        m2 = ehi2[hi] & olo2[lo];
        m3 = ehi3[hi] & hr_lo3[lo];
        m4 = ehi4[hi] & hr_lo4[lo];
        m5 = ehi5[hi] & hr_lo5[lo];
        q0 = qehi0[hi] & qlo0[lo];
        q1 = qehi1[hi] & qlo1[lo];
        q2 = qehi2[hi] & qlo2[lo];

        w_ovr      = m0 | m1 | m2 | m3 | m4 | m5;
        ovr_val    = (m0 & sym_012[0]) | (m1 & sym_012[1]) | (m2 & sym_012[2]) |
                     (m3 & rf_g0_ck_h_bits[0]) | (m4 & rf_g0_ck_h_bits[1]) | (m5 & rf_g0_ck_h_bits[2]);
        ovr_rf_bit = w_ovr ? ovr_val : spec_q.ring[hi * LO_N + lo];

        if ((hi * LO_N + lo) < 3) begin
          ring_non_q1[hi * LO_N + lo] = use_arch ? (ar_g0_en ? rf_g0_ar_h_bits[hi * LO_N + lo] : 1'b0) : ovr_rf_bit;
        end else if ((hi * LO_N + lo) < (HR_BITS - ARCH_SR_W)) begin
          ring_non_q1[hi * LO_N + lo] = !use_arch && ovr_rf_bit;
        end else begin
          ring_non_q1[hi * LO_N + lo] = use_arch ? arch_sr_q[HR_BITS - 1 - (hi * LO_N + lo)] : ovr_rf_bit;
        end

        w_q1 = q0 | q1 | q2;
        spec_d.ring[hi * LO_N + lo] = (q0 & g0_h_bits[0]) | (q1 & g0_h_bits[1]) | (q2 & g0_h_bits[2]) |
                                      (!w_q1 & ring_non_q1[hi * LO_N + lo]);
      end
    end
  end

  // Keep named aliases for formal CEC miter (tests/w8b_bpu_eq/cec_w8b_comb.sv); dead-stripped in synth
  /* verilator lint_off UNUSEDSIGNAL */
  hist_t spec_n1_ck1, spec_early;
  always_comb begin
    hist_ck_t rf_fin_alias;
    spec_n1_ck1.ring  = ring_non_q1;
    spec_n1_ck1.head  = ovr_next1_ck.head;
    spec_n1_ck1.ex_fh = ovr_next1_ck.ex_fh;
    spec_n1_ck1.sc_fh = ovr_next1_ck.sc_fh;
    spec_n1_ck1.bt_fh = ovr_next1_ck.bt_fh;

    rf_fin_alias      = (hr_mode == M_CK) ? ((rf_s0_go && rf_g0_ck_h_en) ? ovr_next2_ck : ovr_next1_ck) : rf_ar_fin_ck;
    spec_early.ring   = ring_non_q1;
    spec_early.head   = refetch ? rf_fin_alias.head  : ((h_mode == M_CK) ? h_ck.head  : spec_q.head);
    spec_early.ex_fh  = refetch ? rf_fin_alias.ex_fh : ((h_mode == M_CK) ? h_ck.ex_fh : spec_q.ex_fh);
    spec_early.sc_fh  = refetch ? rf_fin_alias.sc_fh : ((h_mode == M_CK) ? h_ck.sc_fh : spec_q.sc_fh);
    spec_early.bt_fh  = refetch ? rf_fin_alias.bt_fh : ((h_mode == M_CK) ? h_ck.bt_fh : spec_q.bt_fh);
  end
  /* verilator lint_on UNUSEDSIGNAL */

  // ---- Speculative RAS: balanced 3-level one-hot MUX4 readers + 5-stage aras barrel rotator ----
  function automatic logic [RASQ_W-1:0] nos_rd64(
    input logic [RASQ_N-1:0][RASQ_W-1:0] arr,
    input logic [RASQ_W-1:0]             idx
  );
    logic [3:0]                  oh0, oh1, oh2;
    logic [15:0][RASQ_W-1:0]     l1;
    logic [3:0][RASQ_W-1:0]      l2;
    logic [RASQ_W-1:0]           res;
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

  function automatic logic [FTB_VA_BITS-1:0] st_rd64_oh(
    input logic [RASQ_N-1:0][FTB_VA_BITS-1:0] arr,
    input logic [3:0]                         oh0,
    input logic [3:0]                         oh1,
    input logic [3:0]                         oh2
  );
    logic [15:0][FTB_VA_BITS-1:0] l1;
    logic [3:0][FTB_VA_BITS-1:0]  l2;
    logic [FTB_VA_BITS-1:0]       res;
    for (int b = 0; b < FTB_VA_BITS; b++) begin
      for (int i = 0; i < 16; i++)
        l1[i][b] = mux4_oh({arr[i*4+3][b], arr[i*4+2][b], arr[i*4+1][b], arr[i*4+0][b]}, oh0);
      for (int i = 0; i < 4; i++)
        l2[i][b] = mux4_oh({l1[i*4+3][b],  l1[i*4+2][b],  l1[i*4+1][b],  l1[i*4+0][b]},  oh1);
      res[b] = mux4_oh({l2[3][b], l2[2][b], l2[1][b], l2[0][b]}, oh2);
    end
    return res;
  endfunction

  function automatic logic [HSYM_W-1:0] fold_rd64(
    input logic [RASQ_N-1:0][HSYM_W-1:0] arr,
    input logic [RASQ_W-1:0]             idx
  );
    logic [3:0]                 oh0, oh1, oh2;
    logic [15:0][HSYM_W-1:0]    l1;
    logic [3:0][HSYM_W-1:0]     l2;
    logic [HSYM_W-1:0]          res;
    oh0 = 4'd1 << idx[1:0];
    oh1 = 4'd1 << idx[3:2];
    oh2 = 4'd1 << idx[5:4];
    for (int b = 0; b < HSYM_W; b++) begin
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

  // Refetch s_d1 pointers (independent of rf_g0_r_op so bpu.sv rf_post_ras_nonempty -> g0_rf has zero loop!)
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

  // Refetch s_d2 pointers (depends on rf_g0_r_op, separated from s_d1_p)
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
    spec_ras_top_va   = st_rd64(st_q, rp_q.tosr);
    spec_ck.h.head    = spec_q.head;
    spec_ck.h.ex_fh   = spec_q.ex_fh;
    spec_ck.h.sc_fh   = spec_q.sc_fh;
    spec_ck.h.bt_fh   = spec_q.bt_fh;
    spec_ck.r         = '{tosr: rp_q.tosr, tosw: rp_q.tosw, cnt: rp_q.cnt, top: spec_ras_top_va};
    spec_ck.sc        = spec_sc_ck;
    spec_ras_nonempty = (rp_q.cnt != '0);
    spec_ras_top      = sv39_unpack(spec_ras_top_va);
    spec_ex_fh        = spec_q.ex_fh;
    spec_sc_fh        = spec_q.sc_fh;
    spec_bt_fh        = spec_q.bt_fh;
    spec_ring_o       = spec_q.ring;
  end

  // Direct fast rf_post_ras_top_va: bypasses rd_st comparator & separates push (rr_val) from st_q read!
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
    h:  '{head: spec_rf_post.head, ex_fh: spec_rf_post.ex_fh, sc_fh: spec_rf_post.sc_fh, bt_fh: spec_rf_post.bt_fh},
    r:  '{tosr: s_d1_p.tosr, tosw: s_d1_p.tosw, cnt: s_d1_p.cnt, top: rf_post_ras_top_va},
    sc: rf_post_sc_ck
  };
  assign rf_post_ex_fh = spec_rf_post.ex_fh;
  assign rf_post_sc_fh = spec_rf_post.sc_fh;
  assign rf_post_bt_fh = spec_rf_post.bt_fh;
  assign rf_ck_ex_fh0  = ovr_next1_ck.ex_fh[0];
  assign rf_ar_ex_fh0  = spec_r1_ar_ck.ex_fh[0];

  // Single-level st_fold_q / st_fold_pop_q lookup (eliminates serial nos_q -> st_fold_q!)
  always_comb begin
    logic [HSYM_W-1:0] f_hold, f_pop, f_push;
    f_hold         = fold_rd64(st_fold_q, rf_s0_tosr);
    f_pop          = fold_rd64(st_fold_pop_q, rf_s0_tosr);
    f_push         = fold3_u32(rf_s0_rval[32:1]);
    rf_ck_ras_ne   = (rf_s0_rop == 2'd1) ? 1'b1
                   : ((rf_s0_rop == 2'd2) ? (rf_s0_cnt > RAS_CNT_W'(1)) : (rf_s0_cnt != '0));
    rf_ck_ras_fold = (rf_s0_rop == 2'd1) ? f_push
                   : (((rf_s0_rop == 2'd2) && (rf_s0_cnt != '0)) ? f_pop : f_hold);
    rf_ar_ras_ne   = (aras_cnt_q != '0);
    rf_ar_ras_fold = aras_fold_top_q;
  end

  // S5 #87: Decoupled st_d / st_fold_d / st_fold_pop_d / nos_d update:
  //   - Shared scalar write bus wr_a (muxed ONCE across refetch/issue/ovr instead of 64x!)
  //   - 6-bit comparators for st_fold_pop forwarding (ZERO 64:1 muxes per slot!)
  //   - M_ARCH arch_copy ONLY gates j < RAS_DEPTH (0..31); j >= 32 has ZERO rr_mode arch_copy!
  //   - Pure-FF linearized aras_lin_q[0..31] ready at t=0.05ns directly into final 2:1 mux!
  always_comb begin
    logic [HSYM_W-1:0]      f_rr_val, f_r_val, wr_a_fold, wr_a_parent_fold, wr_b_parent_fold;
    logic [HSYM_W-1:0]      ck_parent_fold, ar_parent_fold;
    logic [FTB_VA_BITS-1:0] wr_a_val, rf_g0_val_va;
    logic [RASQ_W-1:0]      wr_a_nos, wr_a_idx;
    logic [RASQ_N-1:0]      rp_tosw_oh, rr_tosw_oh, rf_g0_ck_oh, rf_g0_ar_oh, rf_g0_tosw_oh;
    logic [RASQ_N-1:0]      wr_a_we, wr_b_we;
    logic                   en_rf_ck_wr, en_iss_wr, en_ovr_ck, en_ovr_hd, wr_a_en, en_rf_g0, arch_copy;
    logic                   b_self_ovw, a_b_ovw, a_self_ovw;

    f_rr_val     = fold3_u32(rr_val[32:1]);
    f_r_val      = fold3_u32(r_val[32:1]);
    rf_g0_val_va = sv39_pack(rf_g0_r_val);

    wr_a_val  = refetch ? sv39_pack(rr_val) : (issue ? sv39_pack(g0_r_val) : sv39_pack(r_val));
    wr_a_fold = refetch ? f_rr_val          : (issue ? g0_r_fold          : f_r_val);
    wr_a_nos  = refetch ? rr_ck.tosr        : ((issue || (r_mode != M_CK)) ? rp_q.tosr : r_ck.tosr);
    wr_a_idx  = refetch ? rr_ck.tosw        : ((issue || (r_mode != M_CK)) ? rp_q.tosw : r_ck.tosw);

    rp_tosw_oh    = RASQ_N'(1) << rp_q.tosw;
    rr_tosw_oh    = RASQ_N'(1) << rr_ck.tosw;
    rf_g0_ck_oh   = RASQ_N'(1) << s_d1_ck_p.tosw;
    rf_g0_ar_oh   = RASQ_N'(1) << s_d1_ar_p.tosw;
    rf_g0_tosw_oh = (rr_mode == M_CK) ? rf_g0_ck_oh : rf_g0_ar_oh;

    en_rf_ck_wr = refetch && (rr_mode == M_CK) && (rr_op == 2'd1);
    en_iss_wr   = !refetch && issue && (g0_r_op == 2'd1);
    en_ovr_ck   = !refetch && !issue && (r_op == 2'd1) && (r_mode == M_CK);
    en_ovr_hd   = !refetch && !issue && (r_op == 2'd1) && (r_mode != M_CK);
    wr_a_en     = en_rf_ck_wr || en_iss_wr || en_ovr_ck || en_ovr_hd;
    en_rf_g0    = refetch && rf_s0_go && (rf_g0_r_op == 2'd1);
    arch_copy   = refetch && (rr_mode != M_CK);

    wr_a_we = (en_rf_ck_wr ? rr_tosw_oh : '0) |
              ((en_iss_wr || en_ovr_hd) ? rp_tosw_oh : '0) |
              (en_ovr_ck ? ck_write_slot_q : '0);
    wr_b_we = en_rf_g0 ? rf_g0_tosw_oh : '0;

    b_self_ovw       = en_rf_g0 && (s_d1_p.tosr == s_d1_p.tosw);
    a_b_ovw          = en_rf_g0 && (wr_a_nos == s_d1_p.tosw);
    a_self_ovw       = wr_a_en  && (wr_a_nos == wr_a_idx);

    ck_parent_fold   = (rr_op == 2'd1) ? f_rr_val
                     : (rr_ck_do_pop ? fold_rd64(st_fold_pop_q, rr_ck.tosr)
                                     : fold_rd64(st_fold_q, rr_ck.tosr));
    ar_parent_fold   = (aras_cnt_q != '0) ? aras_fold_top_q : aras_fold_lin_q[0];
    wr_b_parent_fold = b_self_ovw ? rf_g0_r_fold : ((rr_mode == M_CK) ? ck_parent_fold : ar_parent_fold);
    wr_a_parent_fold = a_b_ovw ? rf_g0_r_fold : (a_self_ovw ? wr_a_fold : fold_rd64(st_fold_q, wr_a_nos));

    for (int j = 0; j < RASQ_N; j++) begin
      logic [FTB_VA_BITS-1:0] st_non_arch;
      logic [HSYM_W-1:0]      sf_non_arch, sp_keep;
      logic [RASQ_W-1:0]      nos_non_arch, t;
      logic                   hit_b_t, hit_a_t;
      logic                   eq_rp, eq_rr, eq_rck, eq_b_ck, eq_b_ar;

      st_non_arch  = wr_b_we[j] ? rf_g0_val_va : (wr_a_we[j] ? wr_a_val  : st_q[j]);
      sf_non_arch  = wr_b_we[j] ? rf_g0_r_fold : (wr_a_we[j] ? wr_a_fold : st_fold_q[j]);
      nos_non_arch = wr_b_we[j] ? s_d1_p.tosr  : (wr_a_we[j] ? wr_a_nos  : nos_q[j]);

      // Parallel pre-comparisons BEFORE rr_mode/r_mode so late control only hits shallow AND-OR!
      t       = nos_q[j];
      eq_rp   = (t == rp_q.tosw);
      eq_rr   = (t == rr_ck.tosw);
      eq_rck  = (t == r_ck.tosw);
      eq_b_ck = (t == s_d1_ck_p.tosw);
      eq_b_ar = (t == s_d1_ar_p.tosw);
      hit_b_t = en_rf_g0 && ((rr_mode == M_CK) ? eq_b_ck : eq_b_ar);
      hit_a_t = (en_rf_ck_wr && eq_rr) || ((en_iss_wr || en_ovr_hd) && eq_rp) || (en_ovr_ck && eq_rck);
      sp_keep = hit_b_t ? rf_g0_r_fold : (hit_a_t ? wr_a_fold : st_fold_pop_q[j]);

      if (j < RAS_DEPTH) begin
        logic arch_we_j;
        int   prev_j;
        prev_j           = (j == 0) ? 0 : (j - 1);
        arch_we_j        = arch_copy && !wr_b_we[j];
        st_d[j]          = arch_we_j ? aras_lin_q[j]      : st_non_arch;
        st_fold_d[j]     = arch_we_j ? aras_fold_lin_q[j] : sf_non_arch;
        nos_d[j]         = arch_we_j ? RASQ_W'(prev_j)    : nos_non_arch;
        st_fold_pop_d[j] = arch_we_j
                           ? (wr_b_we[prev_j] ? rf_g0_r_fold : aras_fold_lin_q[prev_j])
                           : (wr_b_we[j] ? wr_b_parent_fold : (wr_a_we[j] ? wr_a_parent_fold : sp_keep));
      end else begin
        st_d[j]          = st_non_arch;
        st_fold_d[j]     = sf_non_arch;
        nos_d[j]         = nos_non_arch;
        st_fold_pop_d[j] = wr_b_we[j] ? wr_b_parent_fold : (wr_a_we[j] ? wr_a_parent_fold : sp_keep);
      end
    end
  end

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      spec_q          <= '0;
      arch_sr_q       <= '0;
      arch_ex_fh_q    <= '0;
      arch_sc_fh_q    <= '0;
      arch_bt_fh_q    <= '0;
      rp_q            <= '0;
      aras_lin_q      <= '0;
      aras_fold_lin_q <= '0;
      aras_cnt_q      <= '0;
      aras_top_q      <= '0;
      aras_fold_top_q <= '0;
      st_q            <= '0;
      st_fold_q       <= '0;
      st_fold_pop_q   <= '0;
      nos_q           <= '0;
      q1_s0_oh_q      <= 4'b0001;
      q1_s1_oh_q      <= 4'b0001;
      q1_s2_oh_q      <= 4'b0001;
      q1_s3_oh_q      <= 4'b0001;
      q1_s4_oh_q      <= L4_N'(1);
    end else begin
      spec_q          <= spec_d;
      arch_sr_q       <= arch_sr_d;
      arch_ex_fh_q    <= arch_ex_fh_d;
      arch_sc_fh_q    <= arch_sc_fh_d;
      arch_bt_fh_q    <= arch_bt_fh_d;
      rp_q            <= next_rp;
      aras_lin_q      <= aras_lin_d;
      aras_fold_lin_q <= aras_fold_lin_d;
      aras_cnt_q      <= aras_cnt_d;
      aras_top_q      <= aras_top_d;
      aras_fold_top_q <= aras_fold_top_d;
      st_q            <= st_d;
      st_fold_q       <= st_fold_d;
      st_fold_pop_q   <= st_fold_pop_d;
      nos_q           <= nos_d;
      q1_s0_oh_q      <= q1_s0_oh_d;
      q1_s1_oh_q      <= q1_s1_oh_d;
      q1_s2_oh_q      <= q1_s2_oh_d;
      q1_s3_oh_q      <= q1_s3_oh_d;
      q1_s4_oh_q      <= q1_s4_oh_d;
    end
  end

`ifndef SYNTHESIS
  localparam logic [1:0] M_ARCH = 2'd3;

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
    !(rf_s0_go && (rr_mode == M_CK) && (rf_s0_rop == 2'd2) && (rf_s0_cnt != '0)) ||
    (fold_rd64(st_fold_pop_q, rf_s0_tosr) === st_fold_q[nos_rd64(nos_q, rf_s0_tosr)]));
  assert property (@(posedge clk) disable iff (!rst_n)
    !(rf_s0_go && (rr_mode == M_CK)) ||
    ((rf_ck_ras_ne === rf_post_ras_nonempty) &&
     (!rf_post_ras_nonempty || (rf_ck_ras_fold === fold3_u32(rf_post_ras_top[32:1])))));
  assert property (@(posedge clk) disable iff (!rst_n)
    !(rf_s0_go && (rr_mode == M_ARCH)) ||
    ((rf_ar_ras_ne === rf_post_ras_nonempty) &&
     (!rf_post_ras_nonempty || (rf_ar_ras_fold === fold3_u32(rf_post_ras_top[32:1])))));
  assert property (@(posedge clk) disable iff (!rst_n)
    (q1_s0_oh_q === (4'd1 << spec_q.head[1:0])) &&
    (q1_s1_oh_q === (4'd1 << spec_q.head[3:2])) &&
    (q1_s2_oh_q === (4'd1 << spec_q.head[5:4])) &&
    (q1_s3_oh_q === (4'd1 << spec_q.head[7:6])) &&
    (q1_s4_oh_q === (L4_N'(1) << spec_q.head[HR_PTR_W-1:8])));
  assert property (@(posedge clk) disable iff (!rst_n)
    (aras_cnt_q === aras_ref_q.cnt) &&
    (aras_top_q === ((aras_ref_q.cnt != '0) ? aras_ref_q.st[aras_ref_q.ptr] : '0)) &&
    (aras_fold_top_q === ((aras_ref_q.cnt != '0) ? fold3_u32(aras_ref_q.st[aras_ref_q.ptr][31:0]) : '0)));
  for (genvar j = 0; j < RASQ_N; j++) begin : g_st_fold_chk
    assert property (@(posedge clk) disable iff (!rst_n) st_fold_q[j] === fold3_u32(st_q[j][31:0]));
  end
  for (genvar j = 0; j < RAS_DEPTH; j++) begin : g_aras_fold_chk
    assert property (@(posedge clk) disable iff (!rst_n)
      aras_lin_q[j] === aras_ref_q.st[aras_ref_q.ptr - aras_ref_q.cnt[RAS_PTR_W-1:0] + RAS_PTR_W'(1) + RAS_PTR_W'(j)]);
    assert property (@(posedge clk) disable iff (!rst_n) aras_fold_lin_q[j] === fold3_u32(aras_lin_q[j][31:0]));
  end
`endif

  logic unused_ok;
  assign unused_ok = ^{r_ck.top, rr_ck.top, r_val, rr_val, g0_r_val, rf_g0_r_val, rf_s0_rval,
                       spec_n1_ck1, spec_early};

endmodule

`default_nettype wire
