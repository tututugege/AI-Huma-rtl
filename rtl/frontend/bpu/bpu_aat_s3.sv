// Ref: front-end/BPU/BpuPipe.cpp (E1-V2 Pipelined AAT-Lite Stage 3 in S3: Wall #1 timing cut)
`default_nettype none

// Pure-FF S3 AAT-Lite Stage 3 (E1-V2.3: ~0.32 ns out -> kills 62/100 aat_s3_q -> u_spec/spec_q paths!):
//   - Direct 1-bit aat_ex_tage_dir (no 4b pcpn encode) & aat_itt_select IN PARALLEL with 4-slot BTB-X decode.
//   - Direct 1-level a_win via t=0 precomputed a_before[k][j] matrix (no a_ord permute/unpermute on a_win!).
//   - Direct one-hot OR-mux construction of s3_aat_pred using t=0.08ns a_pc_hb[k] & alt_base_tag (eliminates
//     the +230 ps post-a_win make_aat_pred bpc adder + hsym_pc_part XOR4/XOR3!).
module bpu_aat_s3 import ttg_cfg_pkg::*; import bpu_pkg::*; import bpu_stage_pkg::*; import bpu_types_pkg::*; (
  input  aat_s3_req_t            aat_s3_q,
  input  aat_s3_ah_t             s3_ah_m1_q,
  input  logic                   ob_ras_ne,
  input  logic [FTB_VA_BITS-1:0] ob_ras_top,
  input  far_hi_state_t          far_hi,
  input  logic [63:0]            ah_use_alt,
  output aat_pred_t              s3_aat_pred
);

  always_comb begin
    logic [XLEN_BITS-1:0]   alt_pc;
    logic                   alt_bnd_nz, alt_car_ok, ua_le;
    logic [5:0]             alt_diff6;
    logic [4:0]             alt_nslots;
    logic [FTB_VA_BITS-1:0] alt_base_va;
    logic [11:0]            alt_base_lo, alt_base_tag;
    logic [25:0]            alt_base_hi, alt_base_hi_p1, alt_base_hi_m1;
    logic [HSYM_W-1:0]      alt_hsym_hi_0, alt_hsym_hi_p1, alt_hsym_hi_m1, alt_hsym_s3_hi;
    logic [XLEN_BITS-1:0]   alt_pc_m2;
    logic [XLEN_BITS-1:0]   alt_pc_off       [NLANE];
    logic [HSYM_W-1:0]      alt_hsym_pc_m2;
    logic [HSYM_W-1:0]      alt_hsym_pc_off  [NLANE];
    logic [HSYM_W-1:0]      alt_pc_hi0_m2, alt_pc_hip1_m2, alt_pc_him1_m2;
    logic [HSYM_W-1:0]      alt_pc_hi0_off   [NLANE];
    logic [HSYM_W-1:0]      alt_pc_hip1_off  [NLANE];
    logic [HSYM_W-1:0]      alt_pc_him1_off  [NLANE];
    logic [HSYM_W-1:0]      alt_hsym_tgt_ras, alt_hsym_tgt_itt;
    ftb_itt_sel_t           alt_itt;
    btbx_pay_t              alt_pay;
    logic [FTB_SLOTS-1:0]   a_in_rng, a_slot_tk, a_cond, a_bwd, a_car, a_win, w_en;
    logic                   w_nt;
    logic [FTB_SLOTS-1:0]   a_before         [FTB_SLOTS];
    logic [3:0]             a_off            [FTB_SLOTS];
    logic [2:0]             a_ty             [FTB_SLOTS];
    logic [FTB_VA_BITS-1:0] a_next_va        [FTB_SLOTS];
    logic [HSYM_W-1:0]      a_hb             [FTB_SLOTS];
    logic [HSYM_W-1:0]      a_pc_hb          [FTB_SLOTS];
    logic [1:0]             a_ord            [FTB_SLOTS];
    logic [5:0]             a_lt_ord;
    logic [FTB_SLOTS-1:0]   a_ord_tk, a_ord_cond, a_ord_bwd;
    logic                   ae0, ae1, ae2, ae3, a_s3_rvc;
    sc_blk_hist_t           alt_bh;

    alt_pc       = sv39_unpack(aat_s3_q.alt_pc);
    alt_pay      = aat_s3_q.alt_pay;
    alt_base_tag = aat_base_tag(alt_pc);

    // 1. Precomputed-tag ITT selection & ua_le from t=0 FF
    ua_le   = (ah_use_alt[{aat_s3_q.alt_ua_idx, 2'b00} +: 4] <= FTB_USE_ALT_THR);
    alt_itt = aat_itt_select(aat_s3_q.alt_itt_tag, s3_ah_m1_q.itt_raw);

    // 2. Parallel 4-slot BTB-X decode (Wave 6 W6-D fast nslots/bnd_nz)
    alt_bnd_nz     = (alt_pc[XLEN_BITS-1:5] != {(XLEN_BITS-5){1'b1}});
    alt_diff6      = (&alt_pc[11:5]) ? (6'd0 - alt_pc[5:0]) : 6'd32;
    alt_nslots     = alt_bnd_nz ? ((&alt_pc[11:5]) ? 5'((alt_diff6 + 6'd1) >> 1) : 5'd16) : 5'd0;
    alt_car_ok     = alt_bnd_nz && (|alt_pc[XLEN_BITS-1:1]);
    alt_base_va    = aat_s3_q.alt_pc;
    alt_base_lo    = alt_base_va[11:0];
    alt_base_hi    = alt_base_va[FTB_VA_BITS-1:12];
    alt_base_hi_p1 = alt_base_hi + 26'd1;
    alt_base_hi_m1 = alt_base_hi - 26'd1;
    alt_hsym_hi_0  = fold3_hi20(alt_base_hi[19:0]);
    alt_hsym_hi_p1 = fold3_hi20(alt_base_hi_p1[19:0]);
    alt_hsym_hi_m1 = fold3_hi20(alt_base_hi_m1[19:0]);
    alt_hsym_s3_hi = fold3_hi12(alt_base_va[31:20]);
    alt_pc_m2      = alt_pc - XLEN_BITS'(SLOT_BYTES);
    alt_hsym_pc_m2 = hsym_pc_part(alt_pc_m2);
    alt_pc_hi0_m2  = alt_hsym_pc_m2 ^ alt_hsym_hi_0;
    alt_pc_hip1_m2 = alt_hsym_pc_m2 ^ alt_hsym_hi_p1;
    alt_pc_him1_m2 = alt_hsym_pc_m2 ^ alt_hsym_hi_m1;
    for (int i = 0; i < NLANE; i++) begin
      alt_pc_off[i]      = alt_pc + XLEN_BITS'(i * SLOT_BYTES);
      alt_hsym_pc_off[i] = hsym_pc_part(alt_pc_off[i]);
      alt_pc_hi0_off[i]  = alt_hsym_pc_off[i] ^ alt_hsym_hi_0;
      alt_pc_hip1_off[i] = alt_hsym_pc_off[i] ^ alt_hsym_hi_p1;
      alt_pc_him1_off[i] = alt_hsym_pc_off[i] ^ alt_hsym_hi_m1;
    end
    alt_hsym_tgt_ras = fold3_u32(ob_ras_top[31:0]);
    alt_hsym_tgt_itt = fold3_u32(32'(alt_itt.target >> SLOT_SHIFT));

    // Wave 10 Track 4: 3:2 CSA + 6b/8b split carry-select sum14 & parallel pre-XOR a_hb[0..2]
    // (cuts 3-operand 14b ripple adder + post-sum14 XOR3 off aat_s3_q -> u_spec/spec_q critical path!)
    for (int k = 0; k < 3; k++) begin
      btbx_cond_slot_t        ck;
      logic                   is_car_k, dir_k;
      logic [13:0]            op_a, op_b, slot_delta, csa_s, csa_c, sum14;
      logic [6:0]             lo7;
      logic [7:0]             hi0, hi1, hi_fin;
      logic [25:0]            hi_sel;
      logic [FTB_VA_BITS-1:0] tgt_va_k;
      logic [HSYM_W-1:0]      hsym_pc_k, pc_hi0_k, pc_hip1_k, pc_him1_k;
      logic [HSYM_W-1:0]      f_lo05, f_hi0, f_hi1;

      ck           = alt_pay.cs[k];
      is_car_k     = (ck.offset == 4'd0) && alt_pay.carried;
      a_car[k]     = is_car_k;
      a_in_rng[k]  = ck.valid && (is_car_k ? alt_car_ok : ({1'b0, ck.offset} < alt_nslots));
      op_a         = {2'b00, alt_base_lo};
      op_b         = {{2{ck.off12[11]}}, ck.off12};
      slot_delta   = is_car_k ? 14'h3fff : {10'd0, ck.offset};
      csa_s        = op_a ^ op_b ^ slot_delta;
      csa_c        = {((op_a[12:0] & op_b[12:0]) | (op_b[12:0] & slot_delta[12:0]) |
                       (slot_delta[12:0] & op_a[12:0])), 1'b0};
      lo7          = {1'b0, csa_s[5:0]} + {1'b0, csa_c[5:0]};
      hi0          = csa_s[13:6] + csa_c[13:6];
      hi1          = csa_s[13:6] + csa_c[13:6] + 8'd1;
      hi_fin       = lo7[6] ? hi1 : hi0;
      sum14        = {hi_fin, lo7[5:0]};
      hi_sel       = sum14[13] ? alt_base_hi_m1 : (sum14[12] ? alt_base_hi_p1 : alt_base_hi);
      tgt_va_k     = {hi_sel, sum14[11:0]};
      hsym_pc_k    = is_car_k ? alt_hsym_pc_m2 : alt_hsym_pc_off[ck.offset];
      pc_hi0_k     = is_car_k ? alt_pc_hi0_m2  : alt_pc_hi0_off[ck.offset];
      pc_hip1_k    = is_car_k ? alt_pc_hip1_m2 : alt_pc_hip1_off[ck.offset];
      pc_him1_k    = is_car_k ? alt_pc_him1_m2 : alt_pc_him1_off[ck.offset];
      f_lo05       = lo7[2:0] ^ lo7[5:3];
      f_hi0        = hi0[2:0] ^ hi0[5:3] ^ (hi0[7] ? pc_him1_k : (hi0[6] ? pc_hip1_k : pc_hi0_k));
      f_hi1        = hi1[2:0] ^ hi1[5:3] ^ (hi1[7] ? pc_him1_k : (hi1[6] ? pc_hip1_k : pc_hi0_k));
      a_off[k]     = ck.offset;
      a_ty[k]      = BR_DIRECT;
      a_next_va[k] = tgt_va_k;
      a_hb[k]      = f_lo05 ^ (lo7[6] ? f_hi1 : f_hi0);
      a_pc_hb[k]   = hsym_pc_k;
      a_cond[k]    = a_in_rng[k];
      a_bwd[k]     = (hi_sel[25] == (is_car_k ? alt_pc_m2[38] : alt_pc_off[ck.offset][38]))
                     ? ck.off12[11] : !hi_sel[25];
      dir_k        = aat_ex_tage_dir(
        aat_s3_q.alt_ex_tag, ua_le,
        s3_ah_m1_q.ex_tage_raw[(((k & 1) != 0) ? 1'b1 : 1'b0) ^ s3_ah_m1_q.path_bit],
        ck.ctr[1],
        (k >= EX_TAGE_SLOTS) ? 1'b1 : 1'b0
      );
      a_slot_tk[k] = a_in_rng[k] && dir_k;
    end

    begin
      btbx_tail_slot_t        tk;
      logic                   is_car_3, use_far_3, use_ras_3, use_itt_3, dir_3;
      logic [17:0]            hi18_3;
      logic [FTB_VA_BITS-1:0] raw_tgt_va_3, bpc_va_3;
      logic [HSYM_W-1:0]      hi_fold_3, raw_tgt_fold_3, hsym_pc_3, hsym_tgt_3;

      tk             = alt_pay.ts;
      a_s3_rvc       = tk.is_rvc;
      is_car_3       = (tk.offset == 4'd0) && alt_pay.carried;
      a_car[3]       = is_car_3;
      a_in_rng[3]    = tk.valid && (is_car_3 ? alt_car_ok : ({1'b0, tk.offset} < alt_nslots));
      use_far_3      = tk.is_far && far_hi.valid[tk.far_idx];
      hi18_3         = use_far_3 ? far_hi.hi18[tk.far_idx] : alt_base_va[FTB_VA_BITS-1:20];
      hi_fold_3      = use_far_3 ? far_hi.fold[tk.far_idx] : alt_hsym_s3_hi;
      raw_tgt_va_3   = {hi18_3, tk.tgt20};
      raw_tgt_fold_3 = fold3_tgt20(tk.tgt20) ^ hi_fold_3;
      use_ras_3      = (tk.br_type == BR_RET) && ob_ras_ne;
      use_itt_3      = !use_ras_3 && ftb_br_ind(tk.br_type) && alt_itt.hit;
      hsym_pc_3      = is_car_3 ? alt_hsym_pc_m2 : alt_hsym_pc_off[tk.offset];
      hsym_tgt_3     = use_ras_3 ? alt_hsym_tgt_ras : (use_itt_3 ? alt_hsym_tgt_itt : raw_tgt_fold_3);
      bpc_va_3       = is_car_3 ? sv39_pack(alt_pc_m2) : sv39_pack(alt_pc_off[tk.offset]);
      a_off[3]       = tk.offset;
      a_ty[3]        = tk.br_type;
      a_next_va[3]   = use_ras_3 ? ob_ras_top : (use_itt_3 ? sv39_pack(alt_itt.target) : raw_tgt_va_3);
      a_hb[3]        = hsym_pc_3 ^ hsym_tgt_3;
      a_pc_hb[3]     = hsym_pc_3;
      a_cond[3]      = a_in_rng[3] && (tk.br_type == BR_DIRECT);
      a_bwd[3]       = raw_tgt_va_3 < bpc_va_3;
      dir_3          = aat_ex_tage_dir(
        aat_s3_q.alt_ex_tag, ua_le,
        s3_ah_m1_q.ex_tage_raw[1'b1 ^ s3_ah_m1_q.path_bit],
        tk.ctr[1],
        1'b1
      );
      a_slot_tk[3]   = a_in_rng[3] && ((tk.br_type == BR_DIRECT) ? dir_3 : 1'b1);
    end

    // 3. Direct 1-level winner via t=0 pure-FF strict-earlier matrix (zero a_ord permute/unpermute!)
    for (int k = 0; k < FTB_SLOTS; k++) begin
      for (int j = 0; j < FTB_SLOTS; j++) begin
        a_before[k][j] = (a_off[j] < a_off[k]) || ((a_off[j] == a_off[k]) && (j < k));
      end
      a_win[k] = a_slot_tk[k] && !(|(a_before[k] & a_slot_tk));
      w_en[k]  = aat_s3_q.valid && a_win[k];
    end

    // 4. Parallel offset sort + blk_hist reduction (off critical hbits/pc_hbits path)
    for (int p = 0; p < FTB_SLOTS; p++) a_ord[p] = 2'(p);
    for (int k = 0; k < FTB_SLOTS; k++) begin
      int rk;
      rk = 0;
      for (int j = 0; j < FTB_SLOTS; j++) begin
        if ((j < k) && (a_off[j] <= a_off[k])) rk++;
        if ((j > k) && (a_off[j] <  a_off[k])) rk++;
      end
      a_ord[rk] = 2'(k);
    end
    a_lt_ord[0] = (a_off[a_ord[0]] < a_off[a_ord[1]]);
    a_lt_ord[1] = (a_off[a_ord[0]] < a_off[a_ord[2]]);
    a_lt_ord[2] = (a_off[a_ord[1]] < a_off[a_ord[2]]);
    a_lt_ord[3] = (a_off[a_ord[0]] < a_off[a_ord[3]]);
    a_lt_ord[4] = (a_off[a_ord[1]] < a_off[a_ord[3]]);
    a_lt_ord[5] = (a_off[a_ord[2]] < a_off[a_ord[3]]);

    for (int p = 0; p < FTB_SLOTS; p++) begin
      a_ord_tk[p]   = a_slot_tk[a_ord[p]];
      a_ord_cond[p] = a_cond[a_ord[p]];
      a_ord_bwd[p]  = a_bwd[a_ord[p]];
    end

    ae0 = a_ord_cond[0];
    ae1 = a_ord_cond[1] && !(a_ord_tk[0] && a_lt_ord[0]);
    ae2 = a_ord_cond[2] && !(a_ord_tk[0] && a_lt_ord[1]) && !(a_ord_tk[1] && a_lt_ord[2]);
    ae3 = a_ord_cond[3] && !(a_ord_tk[0] && a_lt_ord[3]) && !(a_ord_tk[1] && a_lt_ord[4]) &&
                           !(a_ord_tk[2] && a_lt_ord[5]);

    alt_bh         = '0;
    alt_bh.dirs[0] = ae0 ? a_ord_tk[0] : (ae1 ? a_ord_tk[1] : (ae2 ? a_ord_tk[2] : (ae3 ? a_ord_tk[3] : 1'b0)));
    alt_bh.dirs[1] = (ae0 && ae1) ? a_ord_tk[1]
                   : (((ae0 ^ ae1) && ae2) ? a_ord_tk[2]
                   : (((ae0 || ae1 || ae2) && ae3) ? a_ord_tk[3] : 1'b0));
    alt_bh.dirs[2] = (ae0 && ae1 && ae2) ? a_ord_tk[2]
                   : ((((ae0 && ae1) || (ae0 && ae2) || (ae1 && ae2)) && ae3) ? a_ord_tk[3] : 1'b0);
    alt_bh.dirs[3] = (ae0 && ae1 && ae2 && ae3) ? a_ord_tk[3] : 1'b0;

    alt_bh.bwd[0]  = ae0 ? a_ord_bwd[0] : (ae1 ? a_ord_bwd[1] : (ae2 ? a_ord_bwd[2] : (ae3 ? a_ord_bwd[3] : 1'b0)));
    alt_bh.bwd[1]  = (ae0 && ae1) ? a_ord_bwd[1]
                   : (((ae0 ^ ae1) && ae2) ? a_ord_bwd[2]
                   : (((ae0 || ae1 || ae2) && ae3) ? a_ord_bwd[3] : 1'b0));
    alt_bh.bwd[2]  = (ae0 && ae1 && ae2) ? a_ord_bwd[2]
                   : ((((ae0 && ae1) || (ae0 && ae2) || (ae1 && ae2)) && ae3) ? a_ord_bwd[3] : 1'b0);
    alt_bh.bwd[3]  = (ae0 && ae1 && ae2 && ae3) ? a_ord_bwd[3] : 1'b0;
    alt_bh.n       = {2'b00, ae0} + {2'b00, ae1} + {2'b00, ae2} + {2'b00, ae3};

    // 5. Direct one-hot OR-mux construction of s3_aat_pred (100% bit-exact to make_aat_pred, 0 post-a_win XOR!)
    w_nt                 = aat_s3_q.valid && !(|a_slot_tk);
    s3_aat_pred          = '0;
    s3_aat_pred.valid    = aat_s3_q.valid;
    s3_aat_pred.base_tag = aat_s3_q.valid ? alt_base_tag : '0;
    s3_aat_pred.taken    = aat_s3_q.valid && (|a_slot_tk);
    s3_aat_pred.next     = ({FTB_VA_BITS{w_en[0]}} & a_next_va[0]) |
                           ({FTB_VA_BITS{w_en[1]}} & a_next_va[1]) |
                           ({FTB_VA_BITS{w_en[2]}} & a_next_va[2]) |
                           ({FTB_VA_BITS{w_en[3]}} & a_next_va[3]);
    s3_aat_pred.slot     = ({UB_SLOT_W{w_en[0]}} & UB_SLOT_W'(a_off[0])) |
                           ({UB_SLOT_W{w_en[1]}} & UB_SLOT_W'(a_off[1])) |
                           ({UB_SLOT_W{w_en[2]}} & UB_SLOT_W'(a_off[2])) |
                           ({UB_SLOT_W{w_en[3]}} & UB_SLOT_W'(a_off[3]));
    s3_aat_pred.ty       = ({3{w_en[0]}} & a_ty[0]) |
                           ({3{w_en[1]}} & a_ty[1]) |
                           ({3{w_en[2]}} & a_ty[2]) |
                           ({3{w_en[3]}} & a_ty[3]) |
                           ({3{w_nt}}    & BR_NONCTL);
    s3_aat_pred.rvc      = w_en[3] && a_s3_rvc;
    s3_aat_pred.carried  = |(w_en & a_car);
    s3_aat_pred.hbits    = ({HSYM_W{w_en[0]}} & a_hb[0]) |
                           ({HSYM_W{w_en[1]}} & a_hb[1]) |
                           ({HSYM_W{w_en[2]}} & a_hb[2]) |
                           ({HSYM_W{w_en[3]}} & a_hb[3]);
    s3_aat_pred.pc_hbits = ({HSYM_W{w_en[0]}} & a_pc_hb[0]) |
                           ({HSYM_W{w_en[1]}} & a_pc_hb[1]) |
                           ({HSYM_W{w_en[2]}} & a_pc_hb[2]) |
                           ({HSYM_W{w_en[3]}} & a_pc_hb[3]);
    s3_aat_pred.blk_hist = aat_s3_q.valid ? alt_bh : '0;
  end

endmodule
`default_nettype wire
