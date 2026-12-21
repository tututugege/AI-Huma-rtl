// Ref: back-end/Exu/include/Fu.h  AluUnit
`default_nettype none

// Integer ALU: RV64I (+ *W forms) + Zba/Zbb/Zbs/Zicond subset (no dead RV32 Zbc clmul).
// Operands (opa, opb) and decoded control (ctl) are pre-selected and registered in RR stage
// (exu_ctrl_slot), so EX starts directly from FF outputs with zero decode or src1/src2 mux delay.
module alu
  import exu_fu_pkg::*;
  import ttg_cfg_pkg::*;
(
  input  alu_ctl_t             ctl,
  input  logic [XLEN_BITS-1:0] opa,
  input  logic [XLEN_BITS-1:0] opb,
  output logic [XLEN_BITS-1:0] result
);

  localparam int NSRC = 8;
  localparam int HW   = XLEN_BITS / 2;           // the *W word width (rv64: 32)
  localparam int SHW  = $clog2(XLEN_BITS);

  logic [SHW-1:0] shamt;
  always_comb begin
    shamt = ctl.w_shamt5 ? SHW'(opb[$clog2(HW)-1:0]) : opb[SHW-1:0];
  end

  // rv64 word-op operand1 preconditioning: zero-extended (add.uw, shNadd.uw, slli.uw, srlw), sign-extended (sraw)
  logic [XLEN_BITS-1:0] opa_w;
  always_comb begin
    opa_w = opa;
    if (ctl.w_zext_a)      opa_w = {{(XLEN_BITS - HW){1'b0}}, opa[HW-1:0]};
    else if (ctl.w_sext_a) opa_w = {{(XLEN_BITS - HW){opa[HW-1]}}, opa[HW-1:0]};
  end

  // ---- adder / subtractor (add, sub, sh1add, sh2add, sh3add) ----
  // Explicit 64-bit Kogge-Stone prefix adder avoids DC synthesizing slow V0P5 ripple/hybrid carry chains
  // on the alu_ctl_q[add_shamt] -> exe2prf -> prf -> slot_q critical bypass path.
  localparam int ADD_LV = $clog2(XLEN_BITS);
  logic [XLEN_BITS-1:0] add_a, add_b, add_res;
  always_comb begin
    logic [XLEN_BITS-1:0] gg [ADD_LV+1];
    logic [XLEN_BITS-1:0] pp [ADD_LV+1];
    unique case (ctl.add_shamt)
      2'd0:    add_a = opa_w;
      2'd1:    add_a = {opa_w[XLEN_BITS-2:0], 1'b0};
      2'd2:    add_a = {opa_w[XLEN_BITS-3:0], 2'b0};
      default: add_a = {opa_w[XLEN_BITS-4:0], 3'b0};
    endcase
    add_b = ctl.sub ? ~opb : opb;
    pp[0] = add_a ^ add_b;
    gg[0]    = add_a & add_b;
    // Exact carry-in injection: g'[0] = g[0] | (p[0] & cin), with c[i+1] = g'[i]
    gg[0][0] = (add_a[0] & add_b[0]) | (pp[0][0] & ctl.sub);
    for (int l = 0; l < ADD_LV; l++) begin
      for (int i = 0; i < XLEN_BITS; i++) begin
        if (i >= (1 << l)) begin
          gg[l+1][i] = gg[l][i] | (pp[l][i] & gg[l][i - (1 << l)]);
          pp[l+1][i] = pp[l][i] & pp[l][i - (1 << l)];
        end else begin
          gg[l+1][i] = gg[l][i];
          pp[l+1][i] = pp[l][i];
        end
      end
    end
    add_res = pp[0] ^ {gg[ADD_LV][XLEN_BITS-2:0], ctl.sub};
  end

  // ---- comparators (slt/sltu and min/max family share them) ----
  logic lt_s, lt_u, eq, gt_cmp, pick_a;
  always_comb begin
    lt_s   = $signed(opa) < $signed(opb);  // signed compare, explicit $signed
    lt_u   = opa < opb;
    eq     = (opa == opb);
    gt_cmp = ctl.mm_uns ? (!lt_u && !eq) : (!lt_s && !eq);
    pick_a = ctl.mm_max ? gt_cmp : (ctl.mm_uns ? lt_u : lt_s);  // keep operand1, else operand2
  end

  // ---- bitwise unit: and/or/xor of opa and B (B = opb, ~opb, or a one-hot bit mask) ----
  logic [XLEN_BITS-1:0] lg_b_raw, lg_b, lg_res;
  always_comb begin
    lg_b_raw = ctl.lg_bit_b ? (XLEN_BITS'(1) << shamt) : opb;
    lg_b     = ctl.lg_inv_b ? ~lg_b_raw : lg_b_raw;
    lg_res = (ctl.lg_and ? (opa & lg_b) : '0) | (ctl.lg_or ? (opa | lg_b) : '0)
           | (ctl.lg_xor ? (opa ^ lg_b) : '0);
  end

  logic [XLEN_BITS-1:0] shf_res, unary_res, mm_res, pack_res, czero_res;
  logic                 opb_zero, czero_zero;
  logic [XLEN_BITS-1:0] shf_x, cnt_x;

  // shifter input: rotates of a word run on {a, a}, the other word shifts on the extended opa_w
  always_comb begin
    shf_x = opa_w;
    cnt_x = opa;
    if (ctl.w_rot) shf_x = {opa[HW-1:0], opa[HW-1:0]};
    if (ctl.w_cnt) begin
      if (ctl.clz)       cnt_x = {opa[HW-1:0], {HW{1'b1}}};
      else if (ctl.ctz)  cnt_x = {HW'(1), opa[HW-1:0]};
      else               cnt_x = {{HW{1'b0}}, opa[HW-1:0]};
    end
  end

  alu_shift u_shift (
    .x(shf_x), .shamt(shamt), .left(ctl.shf_left), .rot(ctl.shf_rot), .arith(ctl.shf_arith), .y(shf_res)
  );
  alu_bitcnt u_unary (
    .x(cnt_x), .sel_clz(ctl.clz), .sel_ctz(ctl.ctz), .sel_cpop(ctl.cpop), .sel_sext_b(ctl.sext_b),
    .sel_sext_h(ctl.sext_h), .sel_rev8(ctl.rev8), .sel_orcb(ctl.orcb), .y(unary_res)
  );

  always_comb begin
    mm_res   = pick_a ? opa : opb;
    // pack: XLEN/2-bit halves (packw: 16-bit halves); packh: bytes
    pack_res = ctl.packh ? {{(XLEN_BITS - 16){1'b0}}, opb[7:0], opa[7:0]}
             : (ctl.w_res) ? XLEN_BITS'({opb[15:0], opa[15:0]})
             : {opb[XLEN_BITS/2-1:0], opa[XLEN_BITS/2-1:0]};
    // Zicond: czero.eqz (rs2 == 0 ? 0 : rs1) / czero.nez (rs2 != 0 ? 0 : rs1)
    opb_zero   = (opb == '0);
    czero_zero = ctl.czero_nez ? !opb_zero : opb_zero;
    czero_res  = czero_zero ? '0 : opa;
  end

  logic [XLEN_BITS-1:0] src [NSRC];
  always_comb begin
    src[0] = add_res;
    src[1] = {{(XLEN_BITS - 1){1'b0}}, ctl.slt ? lt_s : lt_u};
    src[2] = lg_res;
    src[3] = mm_res;
    src[4] = shf_res;
    src[5] = {{(XLEN_BITS - 1){1'b0}}, shf_res[0]};   // bext: (opa >> shamt) & 1, shifter run as a logical right shift
    src[6] = ctl.czero ? czero_res : pack_res;        // share slot with pack_res to keep NSRC=8 (depth-3 OR tree)
    src[7] = unary_res;
  end

  // the logic-unit selects are one-hot among themselves, so OR-ing them as one source is exact
  logic [XLEN_BITS-1:0] res_raw;
  ttg_onehot_mux #(.N(NSRC), .W(XLEN_BITS)) u_res (
    .sel({ctl.clz | ctl.ctz | ctl.cpop | ctl.sext_b | ctl.sext_h | ctl.rev8 | ctl.orcb,
          ctl.pack | ctl.packh | ctl.czero, ctl.bext, ctl.shf, ctl.mm,
          ctl.lg_and | ctl.lg_or | ctl.lg_xor, ctl.slt | ctl.sltu, ctl.add}),
    .data(src), .out(res_raw)
  );

  // rv64 *W: the 32-bit result is sign-extended
  assign result = ctl.w_res ? {{(XLEN_BITS - HW){res_raw[HW-1]}}, res_raw[HW-1:0]} : res_raw;

endmodule

`default_nettype wire
