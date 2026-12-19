// Standalone combinational equivalence + one-hot exclusivity test for alu_decode_fn + alu.sv
// Covers RV64I (+ *W) + Zba + Zbb + Zbs + Zicond (czero.eqz / czero.nez) over NOPS vectors.
`default_nettype none

module eq_top #(
  parameter int NOPS = 200000
);
  import ttg_cfg_pkg::*;
  import dis_pkg::*;
  import exu_fu_pkg::*;

  logic [UOP_TYPE_W-1:0] op;
  logic [2:0]            func3;
  logic [6:0]            func7;
  logic                  src2_is_imm;
  logic                  is_word;
  logic [4:0]            imm_lo;
  logic [63:0]           opa, opb;

  alu_ctl_t              ctl;
  logic [63:0]           dut_res;

  always_comb begin
    ctl = alu_decode_fn(op, func3, func7, src2_is_imm, is_word, imm_lo);
  end

  alu u_dut (
    .ctl(ctl),
    .opa(opa),
    .opb(opb),
    .result(dut_res)
  );

  // ---- Golden reference helpers ----
  function automatic logic [63:0] sext32(input logic [31:0] v);
    return {{32{v[31]}}, v};
  endfunction

  function automatic logic [63:0] ref_clz(input logic [63:0] x, input logic w);
    int n;
    n = 0;
    if (w) begin
      for (int i = 31; i >= 0; i--) begin
        if (x[i]) return 64'(n);
        n++;
      end
      return 64'd32;
    end else begin
      for (int i = 63; i >= 0; i--) begin
        if (x[i]) return 64'(n);
        n++;
      end
      return 64'd64;
    end
  endfunction

  function automatic logic [63:0] ref_ctz(input logic [63:0] x, input logic w);
    int n, lim;
    n = 0;
    lim = w ? 32 : 64;
    for (int i = 0; i < lim; i++) begin
      if (x[i]) return 64'(n);
      n++;
    end
    return 64'(lim);
  endfunction

  function automatic logic [63:0] ref_cpop(input logic [63:0] x, input logic w);
    int n, lim;
    n = 0;
    lim = w ? 32 : 64;
    for (int i = 0; i < lim; i++) n += int'(x[i]);
    return 64'(n);
  endfunction

  function automatic logic [63:0] ref_rol64(input logic [63:0] x, input logic [5:0] s);
    return (s == 0) ? x : ((x << s) | (x >> (6'd0 - s)));
  endfunction

  function automatic logic [63:0] ref_ror64(input logic [63:0] x, input logic [5:0] s);
    return (s == 0) ? x : ((x >> s) | (x << (6'd0 - s)));
  endfunction

  function automatic logic [63:0] ref_rol32(input logic [31:0] x, input logic [4:0] s);
    logic [31:0] r;
    r = (s == 0) ? x : ((x << s) | (x >> (5'd0 - s)));
    return sext32(r);
  endfunction

  function automatic logic [63:0] ref_ror32(input logic [31:0] x, input logic [4:0] s);
    logic [31:0] r;
    r = (s == 0) ? x : ((x >> s) | (x << (5'd0 - s)));
    return sext32(r);
  endfunction

  function automatic logic [63:0] ref_rev8(input logic [63:0] x);
    return {x[7:0], x[15:8], x[23:16], x[31:24], x[39:32], x[47:40], x[55:48], x[63:56]};
  endfunction

  function automatic logic [63:0] ref_orcb(input logic [63:0] x);
    logic [63:0] r;
    for (int i = 0; i < 8; i++) begin
      r[8*i +: 8] = (|x[8*i +: 8]) ? 8'hff : 8'h00;
    end
    return r;
  endfunction

  // ---- PRNG (xorshift64*) ----
  logic [63:0] rng_s;
  function automatic logic [63:0] next_rand();
    logic [63:0] x;
    x = rng_s;
    x ^= x >> 12;
    x ^= x << 25;
    x ^= x >> 27;
    rng_s = x;
    return x * 64'h2545F4914F6CDD1D;
  endfunction

  function automatic logic [63:0] pick_operand(input int idx);
    case (idx % 12)
      0:  return 64'h0;
      1:  return 64'h1;
      2:  return 64'hFFFFFFFFFFFFFFFF;
      3:  return 64'h8000000000000000;
      4:  return 64'h7FFFFFFFFFFFFFFF;
      5:  return 64'h0000000080000000;
      6:  return 64'h0000000100000000;
      7:  return 64'h00000000FFFFFFFF;
      default: return next_rand();
    endcase
  endfunction

  // Check one vector against expected result + strict one-hot mux exclusivity
  int unsigned err_cnt, vec_cnt, zicond_cnt;
  task automatic check_vec(
    input string                 name,
    input logic [UOP_TYPE_W-1:0] v_op,
    input logic [2:0]            v_f3,
    input logic [6:0]            v_f7,
    input logic                  v_imm,
    input logic                  v_word,
    input logic [4:0]            v_immlo,
    input logic [63:0]           v_a,
    input logic [63:0]           v_b,
    input logic [63:0]           exp
  );
    logic [7:0] sel_vec;
    logic [2:0] slot6_sel;
    logic [2:0] lg_sel;
    logic [6:0] un_sel;
    int         sel_pop, s6_pop, lg_pop, un_pop;
    op          = v_op;
    func3       = v_f3;
    func7       = v_f7;
    src2_is_imm = v_imm;
    is_word     = v_word;
    imm_lo      = v_immlo;
    opa         = v_a;
    opb         = v_b;
    #1;
    vec_cnt++;

    sel_vec = {
      ctl.clz | ctl.ctz | ctl.cpop | ctl.sext_b | ctl.sext_h | ctl.rev8 | ctl.orcb,
      ctl.pack | ctl.packh | ctl.czero,
      ctl.bext,
      ctl.shf,
      ctl.mm,
      ctl.lg_and | ctl.lg_or | ctl.lg_xor,
      ctl.slt | ctl.sltu,
      ctl.add
    };
    slot6_sel = {ctl.pack, ctl.packh, ctl.czero};
    lg_sel    = {ctl.lg_and, ctl.lg_or, ctl.lg_xor};
    un_sel    = {ctl.clz, ctl.ctz, ctl.cpop, ctl.sext_b, ctl.sext_h, ctl.rev8, ctl.orcb};

    sel_pop = $countones(sel_vec);
    s6_pop  = $countones(slot6_sel);
    lg_pop  = $countones(lg_sel);
    un_pop  = $countones(un_sel);

    if (sel_pop > 1 || (v_op == UOP_ADD && sel_pop != 1) || s6_pop > 1 || lg_pop > 1 || un_pop > 1) begin
      $display("FAIL [ONEHOT] %s vec=%0d sel=%b slot6=%b lg=%b un=%b f3=%0d f7=0x%02h imm=%0b w=%0b",
               name, vec_cnt, sel_vec, slot6_sel, lg_sel, un_sel, v_f3, v_f7, v_imm, v_word);
      err_cnt++;
      if (err_cnt >= 10) $fatal(1, "Too many errors");
    end

    if (dut_res !== exp) begin
      $display("FAIL [VALUE] %s vec=%0d opa=0x%016h opb=0x%016h got=0x%016h exp=0x%016h",
               name, vec_cnt, v_a, v_b, dut_res, exp);
      err_cnt++;
      if (err_cnt >= 10) $fatal(1, "Too many errors");
    end
  endtask

  initial begin
    logic [63:0] a, b, exp;
    logic [5:0]  sh6;
    logic [4:0]  sh5;
    int          kind;

    rng_s      = 64'hC0FF_EE20_2612_19CA;
    err_cnt    = 0;
    vec_cnt    = 0;
    zicond_cnt = 0;

    for (int i = 0; i < NOPS; i++) begin
      a   = pick_operand(i);
      b   = (i % 7 == 0) ? a : pick_operand(i + 5);
      sh6 = b[5:0];
      sh5 = b[4:0];
      kind = i % 56;

      case (kind)
        // ---- Zicond (weighted 6x across the 56 kinds for extra corner + random coverage) ----
        0, 1, 2: begin
          zicond_cnt++;
          exp = (b == 64'd0) ? 64'd0 : a;
          check_vec("czero.eqz", UOP_ADD, 3'd5, 7'h07, 1'b0, 1'b0, 5'd0, a, b, exp);
        end
        3, 4, 5: begin
          zicond_cnt++;
          exp = (b != 64'd0) ? 64'd0 : a;
          check_vec("czero.nez", UOP_ADD, 3'd7, 7'h07, 1'b0, 1'b0, 5'd0, a, b, exp);
        end
        // ---- RV64I base reg & imm ----
        6:  check_vec("add",   UOP_ADD, 3'd0, 7'h00, 1'b0, 1'b0, 5'd0, a, b, a + b);
        7:  check_vec("sub",   UOP_ADD, 3'd0, 7'h20, 1'b0, 1'b0, 5'd0, a, b, a - b);
        8:  check_vec("addi",  UOP_ADD, 3'd0, 7'h00, 1'b1, 1'b0, 5'd0, a, b, a + b);
        9:  check_vec("sll",   UOP_ADD, 3'd1, 7'h00, 1'b0, 1'b0, 5'd0, a, b, a << sh6);
        10: check_vec("slli",  UOP_ADD, 3'd1, {6'h00, sh6[5]}, 1'b1, 1'b0, sh5, a, b, a << sh6);
        11: check_vec("slt",   UOP_ADD, 3'd2, 7'h00, 1'b0, 1'b0, 5'd0, a, b, ($signed(a) < $signed(b)) ? 64'd1 : 64'd0);
        12: check_vec("sltu",  UOP_ADD, 3'd3, 7'h00, 1'b0, 1'b0, 5'd0, a, b, (a < b) ? 64'd1 : 64'd0);
        13: check_vec("xor",   UOP_ADD, 3'd4, 7'h00, 1'b0, 1'b0, 5'd0, a, b, a ^ b);
        14: check_vec("srl",   UOP_ADD, 3'd5, 7'h00, 1'b0, 1'b0, 5'd0, a, b, a >> sh6);
        15: check_vec("sra",   UOP_ADD, 3'd5, 7'h20, 1'b0, 1'b0, 5'd0, a, b, 64'($signed(a) >>> sh6));
        16: check_vec("srli",  UOP_ADD, 3'd5, {6'h00, sh6[5]}, 1'b1, 1'b0, sh5, a, b, a >> sh6);
        17: check_vec("srai",  UOP_ADD, 3'd5, {6'h10, sh6[5]}, 1'b1, 1'b0, sh5, a, b, 64'($signed(a) >>> sh6));
        18: check_vec("or",    UOP_ADD, 3'd6, 7'h00, 1'b0, 1'b0, 5'd0, a, b, a | b);
        19: check_vec("and",   UOP_ADD, 3'd7, 7'h00, 1'b0, 1'b0, 5'd0, a, b, a & b);
        // ---- RV64I *W ----
        20: check_vec("addw",  UOP_ADD, 3'd0, 7'h00, 1'b0, 1'b1, 5'd0, a, b, sext32(a[31:0] + b[31:0]));
        21: check_vec("subw",  UOP_ADD, 3'd0, 7'h20, 1'b0, 1'b1, 5'd0, a, b, sext32(a[31:0] - b[31:0]));
        22: check_vec("sllw",  UOP_ADD, 3'd1, 7'h00, 1'b0, 1'b1, 5'd0, a, b, sext32(a[31:0] << sh5));
        23: check_vec("srlw",  UOP_ADD, 3'd5, 7'h00, 1'b0, 1'b1, 5'd0, a, b, sext32(a[31:0] >> sh5));
        24: check_vec("sraw",  UOP_ADD, 3'd5, 7'h20, 1'b0, 1'b1, 5'd0, a, b, sext32(32'($signed(a[31:0]) >>> sh5)));
        // ---- Zba ----
        25: check_vec("sh1add",    UOP_ADD, 3'd2, 7'h10, 1'b0, 1'b0, 5'd0, a, b, (a << 1) + b);
        26: check_vec("sh2add",    UOP_ADD, 3'd4, 7'h10, 1'b0, 1'b0, 5'd0, a, b, (a << 2) + b);
        27: check_vec("sh3add",    UOP_ADD, 3'd6, 7'h10, 1'b0, 1'b0, 5'd0, a, b, (a << 3) + b);
        28: check_vec("add.uw",    UOP_ADD, 3'd0, 7'h04, 1'b0, 1'b1, 5'd0, a, b, {32'd0, a[31:0]} + b);
        29: check_vec("sh1add.uw", UOP_ADD, 3'd2, 7'h10, 1'b0, 1'b1, 5'd0, a, b, ({32'd0, a[31:0]} << 1) + b);
        30: check_vec("sh2add.uw", UOP_ADD, 3'd4, 7'h10, 1'b0, 1'b1, 5'd0, a, b, ({32'd0, a[31:0]} << 2) + b);
        31: check_vec("sh3add.uw", UOP_ADD, 3'd6, 7'h10, 1'b0, 1'b1, 5'd0, a, b, ({32'd0, a[31:0]} << 3) + b);
        32: check_vec("slli.uw",   UOP_ADD, 3'd1, {6'h02, sh6[5]}, 1'b1, 1'b1, sh5, a, b, {32'd0, a[31:0]} << sh6);
        // ---- Zbb ----
        33: check_vec("andn",   UOP_ADD, 3'd7, 7'h20, 1'b0, 1'b0, 5'd0, a, b, a & ~b);
        34: check_vec("orn",    UOP_ADD, 3'd6, 7'h20, 1'b0, 1'b0, 5'd0, a, b, a | ~b);
        35: check_vec("xnor",   UOP_ADD, 3'd4, 7'h20, 1'b0, 1'b0, 5'd0, a, b, ~(a ^ b));
        36: check_vec("min",    UOP_ADD, 3'd4, 7'h05, 1'b0, 1'b0, 5'd0, a, b, ($signed(a) < $signed(b)) ? a : b);
        37: check_vec("minu",   UOP_ADD, 3'd5, 7'h05, 1'b0, 1'b0, 5'd0, a, b, (a < b) ? a : b);
        38: check_vec("max",    UOP_ADD, 3'd6, 7'h05, 1'b0, 1'b0, 5'd0, a, b, ($signed(a) > $signed(b)) ? a : b);
        39: check_vec("maxu",   UOP_ADD, 3'd7, 7'h05, 1'b0, 1'b0, 5'd0, a, b, (a > b) ? a : b);
        40: check_vec("rol",    UOP_ADD, 3'd1, 7'h30, 1'b0, 1'b0, 5'd0, a, b, ref_rol64(a, sh6));
        41: check_vec("ror",    UOP_ADD, 3'd5, 7'h30, 1'b0, 1'b0, 5'd0, a, b, ref_ror64(a, sh6));
        42: check_vec("rolw",   UOP_ADD, 3'd1, 7'h30, 1'b0, 1'b1, 5'd0, a, b, ref_rol32(a[31:0], sh5));
        43: check_vec("rorw",   UOP_ADD, 3'd5, 7'h30, 1'b0, 1'b1, 5'd0, a, b, ref_ror32(a[31:0], sh5));
        44: check_vec("clz",    UOP_ADD, 3'd1, 7'h30, 1'b1, 1'b0, 5'd0, a, b, ref_clz(a, 1'b0));
        45: check_vec("ctz",    UOP_ADD, 3'd1, 7'h30, 1'b1, 1'b0, 5'd1, a, b, ref_ctz(a, 1'b0));
        46: check_vec("cpop",   UOP_ADD, 3'd1, 7'h30, 1'b1, 1'b0, 5'd2, a, b, ref_cpop(a, 1'b0));
        47: check_vec("sext.b", UOP_ADD, 3'd1, 7'h30, 1'b1, 1'b0, 5'd4, a, b, {{56{a[7]}}, a[7:0]});
        48: check_vec("sext.h", UOP_ADD, 3'd1, 7'h30, 1'b1, 1'b0, 5'd5, a, b, {{48{a[15]}}, a[15:0]});
        49: check_vec("rev8",   UOP_ADD, 3'd5, 7'h35, 1'b1, 1'b0, 5'd24, a, b, ref_rev8(a));
        50: check_vec("orc.b",  UOP_ADD, 3'd5, 7'h14, 1'b1, 1'b0, 5'd7,  a, b, ref_orcb(a));
        51: check_vec("pack",   UOP_ADD, 3'd4, 7'h04, 1'b0, 1'b0, 5'd0, a, b, {b[31:0], a[31:0]});
        52: check_vec("packh",  UOP_ADD, 3'd7, 7'h04, 1'b0, 1'b0, 5'd0, a, b, {48'd0, b[7:0], a[7:0]});
        // ---- Zbs ----
        53: check_vec("bclr",   UOP_ADD, 3'd1, 7'h24, 1'b0, 1'b0, 5'd0, a, b, a & ~(64'd1 << sh6));
        54: check_vec("bset",   UOP_ADD, 3'd1, 7'h14, 1'b0, 1'b0, 5'd0, a, b, a | (64'd1 << sh6));
        55: check_vec("bext",   UOP_ADD, 3'd5, 7'h24, 1'b0, 1'b0, 5'd0, a, b, (a >> sh6) & 64'd1);
        default: ;
      endcase
    end

    // Also test WFI (sel_vec == 0, result == 0) and non-ADD (result == opa + opb)
    check_vec("wfi", UOP_WFI, 3'd0, 7'h00, 1'b0, 1'b0, 5'd0, 64'h1234, 64'h5678, 64'd0);
    check_vec("non_add", UOP_LOAD, 3'd0, 7'h00, 1'b0, 1'b0, 5'd0, 64'h1234, 64'h5678, 64'h68ac);

    if (err_cnt == 0) begin
      $display("ALU_ZICOND_EQ PASS: vectors=%0d zicond_vectors=%0d errors=0", vec_cnt, zicond_cnt);
      $finish;
    end else begin
      $fatal(1, "ALU_ZICOND_EQ FAIL: errors=%0d", err_cnt);
    end
  end
endmodule

`default_nettype wire
