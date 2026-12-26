// Ref: front-end/BPU/BpuPipe.cpp (E1-V2 Pipelined AAT-Lite Stage 1+2 in S2: Wall #1 timing cut)
`default_nettype none

// Pure-FF S2 AAT-Lite Stage 1+2 (AFTB-only, ZERO SRAM in AAT cone, ~0.58 ns):
//   - Case 1 (M predicted taken BR_DIRECT): matches AFTB(M-1) for bpc+4 (prio) or bpc+2 with unchanged M.ck.ex_fh.
//   - Case 2 (M predicted not-taken & s2_ftb_hit): picks best slot in M's FTB1 entry (score = uncond?10:ctr, min off),
//     reuses u_eval's pre-folded s2_slot_hbits[0..2] (and parallel s3_sym for slot 3) to push 1 history symbol via
//     balanced MUX4 ring lookup on spec_ring, and matches AFTB(M-1) for tgt.
//   - Precomputes alt_ex_tag[0..5], alt_itt_tag[0..3], and alt_ua_idx so S3 bpu_aat_s3 starts Stage 3 from t=0 FF!
module bpu_aat_s2 import ttg_cfg_pkg::*; import bpu_pkg::*; import bpu_stage_pkg::*; import bpu_types_pkg::*; (
  input  logic                  en,
  /* verilator lint_off UNUSEDSIGNAL */
  input  blk_t                  r1_q,
  /* verilator lint_on UNUSEDSIGNAL */
  input  logic                  s2_ftb_hit,
  /* verilator lint_off UNUSEDSIGNAL */
  input  ftb_ent_t              s2_ftb_ent,
  /* verilator lint_on UNUSEDSIGNAL */
  input  logic [FTB_SLOTS-1:0]  s2_in_rng,
  /* verilator lint_off UNUSEDSIGNAL */
  input  logic [XLEN_BITS-1:0]  s2_slot_next  [FTB_SLOTS],
  input  logic [HSYM_W-1:0]     s2_slot_hbits [FTB_SLOTS],
  /* verilator lint_on UNUSEDSIGNAL */
  input  logic [FTB_VA_BITS-1:0] s2_ah_m1_key_base,
  input  aftb_set_t             s2_aftb_m1_q,
  input  logic [HR_BITS-1:0]    spec_ring,
  input  far_hi_state_t         far_hi,
  output aat_s3_req_t           aat_s3_req_o
);

  // ---- Balanced 5-level MUX4 ring reader (identical structure to bpu_hist_vec.sv, EX_TN=6 tag folds only) ----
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
          chunk[c] = spec_ring[(i * 4 + c + HR_BITS - r4) % HR_BITS];
        ring_l1[r4][i] = mux4_1(chunk, r1_q.ck.h.head[1:0]);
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
        ring_l2[r16][i] = mux4_1(chunk, r1_q.ck.h.head[3:2]);
      end
    end
  end

  function automatic logic ring_rot_rd(
    input logic [15:0][63:0] l2_banks,
    input logic [5:0]        head_hi,
    input int                shift_back
  );
    int          sh, r16, q16;
    logic [63:0] rot64;
    logic [15:0] l3;
    logic [3:0]  l4;
    sh  = shift_back % HR_BITS;
    r16 = sh % 16;
    q16 = sh / 16;
    for (int j = 0; j < 64; j++)
      rot64[j] = l2_banks[r16][(j + 64 - q16) % 64];
    for (int i = 0; i < 16; i++) l3[i] = mux4_1(rot64[i*4 +: 4], head_hi[1:0]);
    for (int i = 0; i < 4;  i++) l4[i] = mux4_1(l3[i*4    +: 4], head_hi[3:2]);
    return mux4_1(l4, head_hi[5:4]);
  endfunction

  // ---- Stage 1: Parallel Case 1 (bpc+4 / bpc+2) & Case 2 (best FTB1 slot target) + t=0 folded-hist base ----
  logic                 case1, case2;
  logic [XLEN_BITS-1:0] c1_pc4, c1_pc2, c2_tgt;
  logic                 c2_found;
  logic [HSYM_W-1:0]    c2_sym;
  ex_fh_t               c2_ex_fh_base, c2_ex_fh;

  assign case1 = r1_q.g.taken && (r1_q.g.ty == BR_DIRECT);
  assign case2 = !r1_q.g.taken && s2_ftb_hit;

  always_comb begin
    logic                   c1_is_car, s3_is_car, s3_use_far, s3_use_ras;
    logic [XLEN_BITS-1:0]   c1_bpc, s3_bpc, s3_raw_tgt, s3_tgt;
    logic [17:0]            s3_hi18;
    logic [HSYM_W-1:0]      s3_hi_fold, s3_tgt_fold, s3_sym;
    logic [FTB_SLOTS-1:0]   c2_elig;
    logic [3:0]             c2_sc  [FTB_SLOTS];
    logic [3:0]             c2_off [FTB_SLOTS];
    logic [1:0]             best_k;
    logic [3:0]             best_sc, best_off;

    // Case 1: M predicted taken BR_DIRECT -> fall-through candidates bpc+4 (prio) or bpc+2
    c1_is_car = (r1_q.g.slot == 4'd0) && r1_q.g.carried;
    c1_bpc    = c1_is_car ? (r1_q.base - XLEN_BITS'(SLOT_BYTES))
                          : (r1_q.base + XLEN_BITS'({r1_q.g.slot, 1'b0}));
    c1_pc4    = c1_bpc + XLEN_BITS'(4);
    c1_pc2    = c1_bpc + XLEN_BITS'(2);

    // Case 2: M predicted not-taken & s2_ftb_hit -> single best eligible FTB1 slot (raw BTB-X target, no ITT)
    s3_use_far  = s2_ftb_ent.pay.ts.is_far && far_hi.valid[s2_ftb_ent.pay.ts.far_idx];
    s3_hi18     = s3_use_far ? far_hi.hi18[s2_ftb_ent.pay.ts.far_idx] : r1_q.base[FTB_VA_BITS:21];
    s3_raw_tgt  = sv39_unpack({s3_hi18, s2_ftb_ent.pay.ts.tgt20});
    s3_use_ras  = (s2_ftb_ent.pay.ts.br_type == BR_RET) && (r1_q.ck.r.cnt != '0);
    s3_tgt      = s3_use_ras ? sv39_unpack(r1_q.ck.r.top) : s3_raw_tgt;
    s3_is_car   = (s2_ftb_ent.pay.ts.offset == 4'd0) && s2_ftb_ent.pay.carried;
    s3_bpc      = s3_is_car ? (r1_q.base - XLEN_BITS'(SLOT_BYTES))
                            : (r1_q.base + XLEN_BITS'({s2_ftb_ent.pay.ts.offset, 1'b0}));
    s3_hi_fold  = s3_use_far ? far_hi.fold[s2_ftb_ent.pay.ts.far_idx] : fold3_hi12(r1_q.base[32:21]);
    s3_tgt_fold = s3_use_ras ? fold3_u32(r1_q.ck.r.top[31:0])
                             : (fold3_tgt20(s2_ftb_ent.pay.ts.tgt20) ^ s3_hi_fold);
    s3_sym      = hsym_pc_part(s3_bpc) ^ s3_tgt_fold;

    for (int k = 0; k < 3; k++) begin
      c2_elig[k] = s2_in_rng[k];
      c2_sc[k]   = {2'b00, s2_ftb_ent.pay.cs[k].ctr};
      c2_off[k]  = s2_ftb_ent.pay.cs[k].offset;
    end
    c2_elig[3] = s2_in_rng[3] && !((s2_ftb_ent.pay.ts.br_type != BR_DIRECT) && r1_q.g.hit);
    c2_sc[3]   = (s2_ftb_ent.pay.ts.br_type != BR_DIRECT) ? 4'd10 : {2'b00, s2_ftb_ent.pay.ts.ctr};
    c2_off[3]  = s2_ftb_ent.pay.ts.offset;

    c2_found = 1'b0;
    best_k   = 2'd0;
    best_sc  = 4'd0;
    best_off = 4'hF;
    for (int k = 0; k < FTB_SLOTS; k++) begin
      if (c2_elig[k]) begin
        if (!c2_found || (c2_sc[k] > best_sc) || ((c2_sc[k] == best_sc) && (c2_off[k] < best_off))) begin
          c2_found = 1'b1;
          best_k   = 2'(k);
          best_sc  = c2_sc[k];
          best_off = c2_off[k];
        end
      end
    end

    c2_tgt = (best_k == 2'd3) ? s3_tgt : s2_slot_next[best_k];
    // Reuse u_eval pre-folded s2_slot_hbits[0..2] (cuts 64b hsym_of after best_k mux!)
    c2_sym = (best_k == 2'd3) ? s3_sym : s2_slot_hbits[best_k];

    // Pure-FF t=0 folded history base (k = 1, 2 only) + 1 XOR2 with reversed symbol bits {sym[0], sym[1], sym[2]}
    c2_ex_fh_base = '0;
    c2_ex_fh      = '0;
    for (int i = 0; i < EX_TN; i++) begin
      logic r0, r1, r2;
      r0 = ring_rot_rd(ring_l2, r1_q.ck.h.head[9:4], ex_ghr_len(i));
      r1 = ring_rot_rd(ring_l2, r1_q.ck.h.head[9:4], ex_ghr_len(i) - 1);
      r2 = ring_rot_rd(ring_l2, r1_q.ck.h.head[9:4], ex_ghr_len(i) - 2);
      for (int k = 1; k < EX_FH_K; k++) begin
        logic [EX_FH_W-1:0] acc;
        acc = rotl_const_ex(r1_q.ck.h.ex_fh[k][i], 3, ex_fh_len(k));
        acc[(ex_ghr_len(i) + 2) % ex_fh_len(k)] ^= r0;
        acc[(ex_ghr_len(i) + 1) % ex_fh_len(k)] ^= r1;
        acc[(ex_ghr_len(i))     % ex_fh_len(k)] ^= r2;
        c2_ex_fh_base[k][i] = acc;
        c2_ex_fh[k][i]      = acc ^ EX_FH_W'({c2_sym[0], c2_sym[1], c2_sym[2]});
      end
    end
  end

  // ---- Stage 2: Parallel 8-way AFTB(M-1) 13b tag match for c1_pc4, c1_pc2, c2_tgt & shared payload mux ----
  logic [AFTB_TAG_W-1:0]        tag_c1_4, tag_c1_2, tag_c2;
  logic [AFTB_WAYS-1:0]         m_c1_4, m_c1_2, m_c2;
  logic [AFTB_WAYS-1:0]         oh_c1_4, oh_c1_2, oh_c2, alt_oh;
  logic                         hit_c1_4, hit_c1_2, hit_c2_raw, alt_hit;
  logic [$bits(btbx_pay_t)-1:0] aftb_pay_arr [AFTB_WAYS];
  logic [$bits(btbx_pay_t)-1:0] alt_pay_bits;
  btbx_pay_t                    alt_pay;
  logic [XLEN_BITS-1:0]         alt_pc;
  /* verilator lint_off UNUSEDSIGNAL */
  ex_fh_t                       alt_ex_fh;
  /* verilator lint_on UNUSEDSIGNAL */

  assign tag_c1_4 = aftb_tag_hash(c1_pc4);
  assign tag_c1_2 = aftb_tag_hash(c1_pc2);
  assign tag_c2   = aftb_tag_hash(c2_tgt);

  for (genvar w = 0; w < AFTB_WAYS; w++) begin : g_aftb_m1_way
    assign m_c1_4[w]       = s2_aftb_m1_q[w].valid && (s2_aftb_m1_q[w].tag == tag_c1_4);
    assign m_c1_2[w]       = s2_aftb_m1_q[w].valid && (s2_aftb_m1_q[w].tag == tag_c1_2);
    assign m_c2[w]         = s2_aftb_m1_q[w].valid && (s2_aftb_m1_q[w].tag == tag_c2);
    assign aftb_pay_arr[w] = s2_aftb_m1_q[w].pay;
  end

  ttg_first_set #(.N(AFTB_WAYS)) u_c1_fs4 (.req(m_c1_4), .any(hit_c1_4),   .onehot(oh_c1_4));
  ttg_first_set #(.N(AFTB_WAYS)) u_c1_fs2 (.req(m_c1_2), .any(hit_c1_2),   .onehot(oh_c1_2));
  ttg_first_set #(.N(AFTB_WAYS)) u_c2_fs  (.req(m_c2),   .any(hit_c2_raw), .onehot(oh_c2));

  assign alt_hit   = en && (case1 ? (hit_c1_4 || hit_c1_2) : (case2 && c2_found && hit_c2_raw));
  assign alt_pc    = case1 ? (hit_c1_4 ? c1_pc4 : c1_pc2) : c2_tgt;
  assign alt_oh    = case1 ? (hit_c1_4 ? oh_c1_4 : oh_c1_2) : oh_c2;
  assign alt_ex_fh = case1 ? r1_q.ck.h.ex_fh : c2_ex_fh;

  ttg_onehot_mux #(.N(AFTB_WAYS), .W($bits(btbx_pay_t))) u_alt_pay_mux (
    .sel(alt_oh), .data(aftb_pay_arr), .out(alt_pay_bits)
  );
  assign alt_pay = btbx_pay_t'(alt_pay_bits);

  // ---- Stage 2b: Precompute S3 ExTAGE (6x11b) & ITT (4x10b) tags + alt_ua_idx (saves -20 FFs & tag XORs in S3!) ----
  always_comb begin
    logic [31:0] wk, wc, salt;
    wk   = s2_ah_m1_key_base[31:0];
    wc   = ah_blk_w(alt_pc);
    salt = ah_tag_salt(r1_q.base, 1'b0, 32'd0);

    aat_s3_req_o            = '0;
    aat_s3_req_o.valid      = alt_hit;
    aat_s3_req_o.alt_pc     = sv39_pack(alt_pc);
    aat_s3_req_o.alt_ua_idx = (wc != 32'd0) ? wc[5:2] : wk[5:2];
    aat_s3_req_o.alt_pay    = alt_pay;
    for (int t = 0; t < EX_TN; t++) begin
      aat_s3_req_o.alt_ex_tag[t] = EX_TAGE_TAG_W'(
          ah_tag_hash(wk, wc, 11, 32'(alt_ex_fh[1][t]), 32'(alt_ex_fh[2][t]), salt));
    end
    for (int k = 0; k < NITT; k++) begin
      aat_s3_req_o.alt_itt_tag[k] = FTB_TAG_W'(
          ah_tag_hash(wk, wc, 10, 32'(alt_ex_fh[1][ITT_EX_MAP[k]]), 32'(alt_ex_fh[2][ITT_EX_MAP[k]]), salt));
    end
  end

  logic unused_ok;
  assign unused_ok = ^{c2_ex_fh_base, s2_slot_next[3], s2_slot_hbits[3],
                       s2_ah_m1_key_base[FTB_VA_BITS-1:32]};

endmodule
`default_nettype wire
