// Ref: front-end/BPU/BpuPipe.cpp (P0-6 AAT-Lite Stage 1+2: 15x MUX3 linear SR taps, 0 barrel rotators!)
`default_nettype none

// Pure-FF S2 AAT-Lite Stage 1+2 (AFTB-only, ZERO SRAM in AAT cone):
//   - Case 1 (M predicted taken BR_DIRECT): matches AFTB(M-1) for bpc+4 (prio) or bpc+2 with unchanged M.ck.ex_fh.
//   - Case 2 (M predicted not-taken & s2_ftb_hit): picks best slot in M's FTB1 entry (score = uncond?10:ctr, min off),
//     reuses u_eval's pure PC-only s2_slot_hbits[0..3] to push 1 overlapping PHR symbol (sh=3, 8b fp) via 15x MUX3
//     direct taps off spec_sr_aat[183:0] (delta_aat in 0..2), and matches AFTB(M-1) for tgt.
//   - Precomputes coprime 2-copy NO_MORSL alt_ex_tag[0..5], alt_itt_tag[0..3], and alt_ua_idx for S3 bpu_aat_s3.
module bpu_aat_s2 import ttg_cfg_pkg::*; import bpu_pkg::*; import bpu_stage_pkg::*; import bpu_types_pkg::*; (
  input  logic                   en,
  /* verilator lint_off UNUSEDSIGNAL */
  input  blk_t                   r1_q,
  /* verilator lint_on UNUSEDSIGNAL */
  input  logic                   s2_ftb_hit,
  /* verilator lint_off UNUSEDSIGNAL */
  input  ftb_ent_t               s2_ftb_ent,
  /* verilator lint_on UNUSEDSIGNAL */
  input  logic [FTB_SLOTS-1:0]   s2_in_rng,
  /* verilator lint_off UNUSEDSIGNAL */
  input  logic [XLEN_BITS-1:0]   s2_slot_next  [FTB_SLOTS],
  /* verilator lint_on UNUSEDSIGNAL */
  input  logic [HSYM_W-1:0]      s2_slot_hbits [FTB_SLOTS],
  input  logic [FTB_VA_BITS-1:0] s2_ah_m1_key_base,
  input  aftb_set_t              s2_aftb_m1_q,
  /* verilator lint_off UNUSEDSIGNAL */  // only the 15x3=45 table tap positions inside [183:0] are read
  input  logic [AAT_SR_W-1:0]    spec_sr_aat,
  /* verilator lint_on UNUSEDSIGNAL */
  input  logic [SYM_CNT_W-1:0]   spec_sym_cnt,
  input  far_hi_state_t          far_hi,
  output aat_s3_req_t            aat_s3_req_o
);

  function automatic logic mux3_aat(input logic b0, input logic b1, input logic b2, input logic [1:0] d);
    case (d)
      2'd0:    return b0;
      2'd1:    return b1;
      default: return b2;
    endcase
  endfunction

  // ---- Stage 1: Parallel Case 1 (bpc+4 / bpc+2) & Case 2 (best FTB1 slot target) + 15x MUX3 FH13 PHR push ----
  logic                 case1, case2;
  logic [XLEN_BITS-1:0] c1_pc4, c1_pc2, c2_tgt;
  logic                 c2_found;
  logic [HSYM_W-1:0]    c2_sym;
  logic [4:0]           c2_tail5;
  ex_fh_t               c2_ex_fh;
  /* verilator lint_off UNUSEDSIGNAL */  // delta_aat <= 2 checked by clocked SVA in bpu.sv
  logic [SYM_CNT_W-1:0] delta_aat;
  /* verilator lint_on UNUSEDSIGNAL */

  assign case1     = r1_q.g.taken && (r1_q.g.ty == BR_DIRECT);
  assign case2     = !r1_q.g.taken && s2_ftb_hit;
  assign delta_aat = spec_sym_cnt - r1_q.ck.h.sym_cnt;

  always_comb begin
    logic                   c1_is_car, s3_use_far, s3_use_ras;
    logic [XLEN_BITS-1:0]   c1_bpc, s3_raw_tgt, s3_tgt;
    logic [17:0]            s3_hi18;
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
    c2_sym = s2_slot_hbits[best_k];

    // Pure-FF t=0 overlapping PHR folded history push via 15x MUX3 taps on spec_sr_aat[183:0] (delta_aat in 0..2)
    c2_tail5 = {r1_q.ck.h.phr_tail[1:0], 3'b000} ^ c2_sym[4:0];
    c2_ex_fh = '0;
    for (int i = 1; i < EX_TN; i++) begin
      int unsigned        gl;
      logic               r0, r1, r2;
      logic [EX_FH_W-1:0] acc0, acc1;
      gl = ex_ghr_len(i);
      r0 = mux3_aat(spec_sr_aat[gl - 1], spec_sr_aat[gl + 2], spec_sr_aat[gl + 5], delta_aat[1:0]);
      r1 = mux3_aat(spec_sr_aat[gl - 2], spec_sr_aat[gl + 1], spec_sr_aat[gl + 4], delta_aat[1:0]);
      r2 = mux3_aat(spec_sr_aat[gl - 3], spec_sr_aat[gl],     spec_sr_aat[gl + 3], delta_aat[1:0]);
      acc0 = rotl_const_ex(r1_q.ck.h.ex_fh.f0[i - 1], HSYM_SH, ex_fh_len(0));
      acc0[(gl + 2) % ex_fh_len(0)] ^= r0;
      acc0[(gl + 1) % ex_fh_len(0)] ^= r1;
      acc0[ gl      % ex_fh_len(0)] ^= r2;
      c2_ex_fh.f0[i - 1] = acc0 ^ {3'b000, c2_sym};

      acc1 = rotl_const_ex({1'b0, r1_q.ck.h.ex_fh.f1[i - 1]}, HSYM_SH, ex_fh_len(1));
      acc1[(gl + 2) % ex_fh_len(1)] ^= r0;
      acc1[(gl + 1) % ex_fh_len(1)] ^= r1;
      acc1[ gl      % ex_fh_len(1)] ^= r2;
      c2_ex_fh.f1[i - 1] = acc1[9:0] ^ {2'b00, c2_sym};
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
  logic [4:0]                   alt_tail5;
  ex_fh_t                       alt_ex_fh;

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
  assign alt_tail5 = case1 ? r1_q.ck.h.phr_tail[4:0] : c2_tail5;
  assign alt_ex_fh = case1 ? r1_q.ck.h.ex_fh : c2_ex_fh;

  ttg_onehot_mux #(.N(AFTB_WAYS), .W($bits(btbx_pay_t))) u_alt_pay_mux (
    .sel(alt_oh), .data(aftb_pay_arr), .out(alt_pay_bits)
  );
  assign alt_pay = btbx_pay_t'(alt_pay_bits);

  // ---- Stage 2b: Precompute coprime 2-copy NO_MORSL S3 ExTAGE (6x11b) & ITT (4x10b) tags + alt_ua_idx ----
  always_comb begin
    logic [31:0] wk, wc;
    wk = s2_ah_m1_key_base[31:0];
    wc = ah_blk_w(alt_pc);

    aat_s3_req_o            = '0;
    aat_s3_req_o.valid      = alt_hit;
    aat_s3_req_o.alt_pc     = sv39_pack(alt_pc);
    aat_s3_req_o.alt_ua_idx = (wc != 32'd0) ? wc[5:2] : wk[5:2];
    aat_s3_req_o.alt_pay    = alt_pay;
    aat_s3_req_o.alt_ex_tag[0] = EX_TAGE_TAG_W'(
        ah_tag_hash(wk, wc, 11, {6'd0, alt_tail5}, {5'd0, alt_tail5}, 32'd0));
    for (int t = 1; t < EX_TN; t++) begin
      aat_s3_req_o.alt_ex_tag[t] = EX_TAGE_TAG_W'(
          ah_tag_hash(wk, wc, 11, alt_ex_fh.f0[t - 1], alt_ex_fh.f1[t - 1], 32'd0));
    end
    for (int k = 0; k < NITT; k++) begin
      aat_s3_req_o.alt_itt_tag[k] = FTB_TAG_W'(
          ah_tag_hash(wk, wc, 10, alt_ex_fh.f0[ITT_EX_MAP[k] - 1], alt_ex_fh.f1[ITT_EX_MAP[k] - 1], 32'd0));
    end
  end

  logic unused_ok;
  assign unused_ok = ^{s2_slot_next[3], s2_ah_m1_key_base[FTB_VA_BITS-1:32]};

endmodule
`default_nettype wire
