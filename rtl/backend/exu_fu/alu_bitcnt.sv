// Ref: back-end/Exu/include/Fu.h  AluUnit::impl_compute (Zbb clz/ctz/cpop/sext.b/sext.h/rev8/orc.b)
`default_nettype none

// Zbb unary operations on operand1 (XLEN_BITS wide). Exactly one select may be set; none set gives 0.
// Runs directly on raw opa + w_cnt (zero pre-mux on opa): parallel low/high 32-bit first_set for clz/ctz
// and 8x8-bit 3-level CSA -> 4x5-bit add -> 4:2 CSA -> 7-bit add for cpop/cpopw.
module alu_bitcnt import ttg_cfg_pkg::*; (
  input  logic [XLEN_BITS-1:0] x,
  input  logic                 w_cnt,
  input  logic                 sel_clz,
  input  logic                 sel_ctz,
  input  logic                 sel_cpop,
  input  logic                 sel_sext_b,
  input  logic                 sel_sext_h,
  input  logic                 sel_rev8,
  input  logic                 sel_orcb,
  output logic [XLEN_BITS-1:0] y
);

  localparam int W   = XLEN_BITS;
  localparam int HW  = W / 2;
  localparam int HIW = $clog2(HW);
  localparam int CW  = HIW + 2; // 7 bits for XLEN=64 (0..64)

  logic [HW-1:0]  x_lo, x_hi, x_lo_rev, x_hi_rev;
  logic [HW-1:0]  ctz_lo_oh, ctz_hi_oh, clz_lo_oh, clz_hi_oh;
  logic           ctz_lo_any, ctz_hi_any, clz_lo_any, clz_hi_any;
  logic [HIW-1:0] ctz_lo_idx, ctz_hi_idx, clz_lo_idx, clz_hi_idx;

  assign x_lo = x[HW-1:0];
  assign x_hi = x[W-1:HW];
  always_comb begin
    for (int i = 0; i < HW; i++) begin
      x_lo_rev[i] = x_lo[HW - 1 - i];
      x_hi_rev[i] = x_hi[HW - 1 - i];
    end
  end

  ttg_first_set #(.N(HW))     u_ctz_lo   (.req(x_lo),     .onehot(ctz_lo_oh), .any(ctz_lo_any));
  ttg_first_set #(.N(HW))     u_ctz_hi   (.req(x_hi),     .onehot(ctz_hi_oh), .any(ctz_hi_any));
  ttg_first_set #(.N(HW))     u_clz_lo   (.req(x_lo_rev), .onehot(clz_lo_oh), .any(clz_lo_any));
  ttg_first_set #(.N(HW))     u_clz_hi   (.req(x_hi_rev), .onehot(clz_hi_oh), .any(clz_hi_any));
  ttg_onehot_to_idx #(.N(HW)) u_ctz_lo_i (.onehot(ctz_lo_oh), .idx(ctz_lo_idx));
  ttg_onehot_to_idx #(.N(HW)) u_ctz_hi_i (.onehot(ctz_hi_oh), .idx(ctz_hi_idx));
  ttg_onehot_to_idx #(.N(HW)) u_clz_lo_i (.onehot(clz_lo_oh), .idx(clz_lo_idx));
  ttg_onehot_to_idx #(.N(HW)) u_clz_hi_i (.onehot(clz_hi_oh), .idx(clz_hi_idx));

  // ---- 8x8-bit 3-level CSA popcount -> 4x5-bit sums -> 4:2 CSA -> 7-bit final add ----
  logic [7:0][3:0] bpop;
  logic [3:0][4:0] hpop;
  logic [4:0]      h2_m, h3_m, csa_s1;
  logic [5:0]      csa_c1, csa_s2;
  logic [CW-1:0]   csa_c2, cpop_cnt, clz_cnt, ctz_cnt, cnt_sel;
  logic [W-1:0]    rev8_val, orcb_val, sext_b_val, sext_h_val;

  always_comb begin
    for (int k = 0; k < 8; k++) begin
      logic u0, v0, u1, v1, u2, v2, p0, q1, r1, q2;
      u0 = x[8*k + 0] ^ x[8*k + 1] ^ x[8*k + 2];
      v0 = (x[8*k + 0] & x[8*k + 1]) | (x[8*k + 0] & x[8*k + 2]) | (x[8*k + 1] & x[8*k + 2]);
      u1 = x[8*k + 3] ^ x[8*k + 4] ^ x[8*k + 5];
      v1 = (x[8*k + 3] & x[8*k + 4]) | (x[8*k + 3] & x[8*k + 5]) | (x[8*k + 4] & x[8*k + 5]);
      u2 = x[8*k + 6] ^ x[8*k + 7];
      v2 = x[8*k + 6] & x[8*k + 7];
      p0 = u0 ^ u1 ^ u2;
      q1 = (u0 & u1) | (u0 & u2) | (u1 & u2);
      r1 = v0 ^ v1 ^ v2;
      q2 = (v0 & v1) | (v0 & v2) | (v1 & v2);
      bpop[k] = {q2 & q1 & r1, q2 ^ (q1 & r1), q1 ^ r1, p0};
    end

    for (int k = 0; k < 4; k++) begin
      hpop[k] = {1'b0, bpop[2*k]} + {1'b0, bpop[2*k + 1]};
    end

    h2_m     = w_cnt ? 5'd0 : hpop[2];
    h3_m     = w_cnt ? 5'd0 : hpop[3];
    csa_s1   = hpop[0] ^ hpop[1] ^ h2_m;
    csa_c1   = {(hpop[0] & hpop[1]) | (hpop[0] & h2_m) | (hpop[1] & h2_m), 1'b0};
    csa_s2   = {1'b0, csa_s1} ^ csa_c1 ^ {1'b0, h3_m};
    csa_c2   = {({1'b0, csa_s1} & csa_c1) | ({1'b0, csa_s1} & {1'b0, h3_m}) | (csa_c1 & {1'b0, h3_m}), 1'b0};
    cpop_cnt = {1'b0, csa_s2} + csa_c2;

    if (w_cnt) begin
      ctz_cnt = ctz_lo_any ? {2'b00, ctz_lo_idx} : CW'(HW);
      clz_cnt = clz_lo_any ? {2'b00, clz_lo_idx} : CW'(HW);
    end else begin
      ctz_cnt = ctz_lo_any ? {2'b00, ctz_lo_idx} : (ctz_hi_any ? {2'b01, ctz_hi_idx} : CW'(W));
      clz_cnt = clz_hi_any ? {2'b00, clz_hi_idx} : (clz_lo_any ? {2'b01, clz_lo_idx} : CW'(W));
    end
    cnt_sel = (sel_clz ? clz_cnt : '0) | (sel_ctz ? ctz_cnt : '0) | (sel_cpop ? cpop_cnt : '0);

    for (int b = 0; b < W / 8; b++) orcb_val[8*b +: 8] = {8{|x[8*b +: 8]}};
    for (int b = 0; b < W / 8; b++) rev8_val[8*b +: 8] = x[8*(W/8 - 1 - b) +: 8];
    sext_b_val = {{(W - 8){x[7]}}, x[7:0]};
    sext_h_val = {{(W - 16){x[15]}}, x[15:0]};

    y = (sel_sext_b ? sext_b_val : '0)
      | (sel_sext_h ? sext_h_val : '0)
      | (sel_rev8   ? rev8_val   : '0)
      | (sel_orcb   ? orcb_val   : '0)
      | {{(W - CW){1'b0}}, cnt_sel};
  end

endmodule

`default_nettype wire
