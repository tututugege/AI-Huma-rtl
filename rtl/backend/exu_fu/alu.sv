// Ref: back-end/Exu/include/Fu.h  AluUnit
`default_nettype none

// Integer ALU: RV64I (+ *W forms) + Zba/Zbb/Zbs/Zicond subset (no dead RV32 Zbc clmul).
// Operands (opa, opb) and pre-decoded one-hot control (ctl) are registered in RR stage (exu_ctrl_slot),
// so EX launches directly from FF outputs: flat 1-level add_a mux -> 64b adder (shared with slt/sltu/min/max)
// -> late 2:1 fast-path mux (with *W sign-extension folded in parallel on the hi-half non-add arm).
module alu
  import exu_fu_pkg::*;
  import ttg_cfg_pkg::*;
(
  // waiver: legacy fields (add_shamt/slt/sltu/mm/mm_uns/shf/bext/pack) kept for alu_zicond_eq; DC prunes unloaded FFs
  /* verilator lint_off UNUSEDSIGNAL */
  input  alu_ctl_t             ctl,
  /* verilator lint_on UNUSEDSIGNAL */
  input  logic [XLEN_BITS-1:0] opa,
  input  logic [XLEN_BITS-1:0] opb,
  output logic [XLEN_BITS-1:0] result
);

  localparam int NON_ADD_N = 7;
  localparam int HW        = XLEN_BITS / 2;      // the *W word width (rv64: 32)
  localparam int SHW       = $clog2(XLEN_BITS);

  // ---- adder / subtractor (add, sub, addw, subw, add.uw, sh1/2/3add[.uw], shared with slt/sltu/min/max) ----
  // Flat 1-level AOI/OR selection directly from pre-decoded RR FFs add_sh_lo / add_sh_hi:
  // eliminates serial opa_w 3:1 mux and 2-bit add_shamt decode/fanout tree.
  logic [XLEN_BITS-1:0] add_a, add_b, add_res;
  logic                 add_cout;

  for (genvar i = 0; i < XLEN_BITS; i++) begin : g_add_a
    localparam bit HI0 = (i >= HW);
    localparam bit HI1 = (i >= HW + 1);
    localparam bit HI2 = (i >= HW + 2);
    localparam bit HI3 = (i >= HW + 3);
    logic s0, s1, s2, s3, a0, a1, a2, a3;
    assign s0 = HI0 ? ctl.add_sh_hi[0] : ctl.add_sh_lo[0];
    assign s1 = HI1 ? ctl.add_sh_hi[1] : ctl.add_sh_lo[1];
    assign s2 = HI2 ? ctl.add_sh_hi[2] : ctl.add_sh_lo[2];
    assign s3 = HI3 ? ctl.add_sh_hi[3] : ctl.add_sh_lo[3];
    assign a0 = opa[i];
    assign a1 = (i >= 1) ? opa[i - 1] : 1'b0;
    assign a2 = (i >= 2) ? opa[i - 2] : 1'b0;
    assign a3 = (i >= 3) ? opa[i - 3] : 1'b0;
    assign add_a[i] = (s0 & a0) | (s1 & a1) | (s2 & a2) | (s3 & a3);
  end

  assign add_b = ctl.sub ? ~opb : opb;
  assign {add_cout, add_res} = {1'b0, add_a} + {1'b0, add_b} + (XLEN_BITS + 1)'(ctl.sub);

  // ---- comparators (slt/sltu and min/max share the 64-bit subtractor carry-out) ----
  // For slt/sltu/min/max, alu_decode_fn sets ctl.sub=1, add_sh_lo/hi=4'b0001 -> add_cout = (opa >= opb).
  // For min/max, opa == opb returns either operand identically, so no separate 64-bit equality comparator is needed.
  logic lt_u, lt_s, cmp_lt, pick_a;
  always_comb begin
    lt_u   = !add_cout;
    lt_s   = (opa[XLEN_BITS-1] == opb[XLEN_BITS-1]) ? lt_u : opa[XLEN_BITS-1];
    cmp_lt = ctl.cmp_signed ? lt_s : lt_u;
    pick_a = ctl.mm_max ^ cmp_lt;
  end

  // ---- shift amount + 2-level 8x8 bit-mask decode + bitwise unit ----
  logic [SHW-1:0]       shamt;
  logic [7:0]           bm_lo, bm_hi;
  logic [XLEN_BITS-1:0] bit_mask, lg_b_raw, lg_b, lg_res;
  always_comb begin
    shamt = {opb[SHW-1] & ~ctl.w_shamt5, opb[SHW-2:0]};
    bm_lo = 8'd1 << shamt[2:0];
    bm_hi = 8'd1 << shamt[5:3];
    for (int h = 0; h < 8; h++) begin
      for (int l = 0; l < 8; l++) begin
        bit_mask[8 * h + l] = bm_hi[h] & bm_lo[l];
      end
    end
    lg_b_raw = ctl.lg_bit_b ? bit_mask : opb;
    lg_b     = ctl.lg_inv_b ? ~lg_b_raw : lg_b_raw;
    lg_res   = (ctl.lg_and ? (opa & lg_b) : '0)
             | (ctl.lg_or  ? (opa | lg_b) : '0)
             | (ctl.lg_xor ? (opa ^ lg_b) : '0);
  end

  // ---- shifter & Zbb unary ----
  logic [XLEN_BITS-1:0] shf_x, shf_res, shf_res_w, unary_res, mm_res, pack_res, czero_res;
  logic                 opb_zero, czero_zero;

  always_comb begin
    if (ctl.w_rot)         shf_x = {opa[HW-1:0], opa[HW-1:0]};
    else if (ctl.w_zext_a) shf_x = {{(XLEN_BITS - HW){1'b0}}, opa[HW-1:0]};
    else if (ctl.w_sext_a) shf_x = {{(XLEN_BITS - HW){opa[HW-1]}}, opa[HW-1:0]};
    else                   shf_x = opa;
  end

  alu_shift u_shift (
    .x(shf_x), .shamt(shamt), .left(ctl.shf_left), .rot(ctl.shf_rot), .arith(ctl.shf_arith), .y(shf_res)
  );
  alu_bitcnt u_unary (
    .x(opa), .w_cnt(ctl.w_cnt), .sel_clz(ctl.clz), .sel_ctz(ctl.ctz), .sel_cpop(ctl.cpop),
    .sel_sext_b(ctl.sext_b), .sel_sext_h(ctl.sext_h), .sel_rev8(ctl.rev8), .sel_orcb(ctl.orcb),
    .y(unary_res)
  );

  always_comb begin
    mm_res    = pick_a ? opa : opb;
    // pack: XLEN/2-bit halves (packw: 16-bit halves, already sign-extended to 64b); packh: bytes
    pack_res  = ctl.packh ? {{(XLEN_BITS - 16){1'b0}}, opb[7:0], opa[7:0]}
              : ctl.w_res ? {{(XLEN_BITS - HW){opb[15]}}, opb[15:0], opa[15:0]}
              : {opb[XLEN_BITS/2-1:0], opa[XLEN_BITS/2-1:0]};
    // Zicond: czero.eqz (rs2 == 0 ? 0 : rs1) / czero.nez (rs2 != 0 ? 0 : rs1)
    opb_zero   = (opb == '0);
    czero_zero = ctl.czero_nez ? !opb_zero : opb_zero;
    czero_res  = czero_zero ? '0 : opa;
    shf_res_w  = ctl.w_res ? {{(XLEN_BITS - HW){shf_res[HW-1]}}, shf_res[HW-1:0]} : shf_res;
  end

  // ---- 7-way non-add mux (in parallel with 64-bit adder) + late 2:1 fast-path for add_res ----
  logic [XLEN_BITS-1:0] non_src [NON_ADD_N];
  logic [XLEN_BITS-1:0] non_add_res;
  always_comb begin
    non_src[0] = {{(XLEN_BITS - 1){1'b0}}, cmp_lt};
    non_src[1] = lg_res;
    non_src[2] = mm_res;
    non_src[3] = shf_res_w;
    non_src[4] = {{(XLEN_BITS - 1){1'b0}}, shf_res[0]};  // bext: (opa >> shamt) & 1
    non_src[5] = ctl.czero ? czero_res : pack_res;
    non_src[6] = unary_res;
  end

  ttg_onehot_mux #(.N(NON_ADD_N), .W(XLEN_BITS)) u_non_add (
    .sel(ctl.non_add_sel), .data(non_src), .out(non_add_res)
  );

  // Upper 32b: add_res[31] (finishes 1 prefix level early) is folded into non-add arm via ctl.add_w,
  // leaving a single 2:1 mux on add_res[63:32] (and on add_res[31:0]) with zero serial w_res mux.
  logic [HW-1:0] non_add_hi;
  assign non_add_hi             = ctl.add_w  ? {HW{add_res[HW-1]}} : non_add_res[XLEN_BITS-1:HW];
  assign result[HW-1:0]         = ctl.add    ? add_res[HW-1:0]     : non_add_res[HW-1:0];
  assign result[XLEN_BITS-1:HW] = ctl.add_hi ? add_res[XLEN_BITS-1:HW] : non_add_hi;

endmodule

`default_nettype wire
