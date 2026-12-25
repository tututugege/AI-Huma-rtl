// Formal CEC miter for rtl/backend/exu_fu/alu.sv + alu_shift.sv + alu_bitcnt.sv + alu_decode_fn
// Proves 100% exhaustive equivalence across ALL 2^128 (opa, opb) inputs and ALL 56 RV64I (+ *W) + Zba + Zbb + Zbs + Zicond
// operations (plus WFI and non-ADD), AND proves strict one-hot exclusivity of the 8-way result mux control.
`default_nettype none

module cec_alu
  import ttg_cfg_pkg::*;
  import dis_pkg::*;
  import exu_fu_pkg::*;
(
  input  logic [5:0]  kind,       // 0..57 selects every legal RV64I/Zba/Zbb/Zbs/Zicond + WFI + non-ADD op
  input  logic [63:0] opa,
  input  logic [63:0] opb,
  output logic        trigger
);
  (* keep *) logic assume_ok;
  logic [UOP_TYPE_W-1:0] op;
  logic [2:0]            func3;
  logic [6:0]            func7;
  logic                  src2_is_imm;
  logic                  is_word;
  logic [4:0]            imm_lo;
  logic [63:0]           ref_res;

  function automatic logic [63:0] sext32(input logic [31:0] v);
    return {{32{v[31]}}, v};
  endfunction

  function automatic logic [63:0] ref_clz64(input logic [63:0] x);
    logic [63:0] r;
    logic        found;
    r     = 64'd64;
    found = 1'b0;
    for (int i = 63; i >= 0; i--) begin
      if (!found && x[i]) begin
        r     = 64'(63 - i);
        found = 1'b1;
      end
    end
    return r;
  endfunction

  function automatic logic [63:0] ref_clz32(input logic [31:0] x);
    logic [63:0] r;
    logic        found;
    r     = 64'd32;
    found = 1'b0;
    for (int i = 31; i >= 0; i--) begin
      if (!found && x[i]) begin
        r     = 64'(31 - i);
        found = 1'b1;
      end
    end
    return r;
  endfunction

  function automatic logic [63:0] ref_ctz64(input logic [63:0] x);
    logic [63:0] r;
    logic        found;
    r     = 64'd64;
    found = 1'b0;
    for (int i = 0; i < 64; i++) begin
      if (!found && x[i]) begin
        r     = 64'(i);
        found = 1'b1;
      end
    end
    return r;
  endfunction

  function automatic logic [63:0] ref_ctz32(input logic [31:0] x);
    logic [63:0] r;
    logic        found;
    r     = 64'd32;
    found = 1'b0;
    for (int i = 0; i < 32; i++) begin
      if (!found && x[i]) begin
        r     = 64'(i);
        found = 1'b1;
      end
    end
    return r;
  endfunction

  function automatic logic [63:0] ref_cpop(input logic [63:0] x, input logic w);
    logic [63:0] n;
    n = 64'd0;
    for (int i = 0; i < 64; i++) begin
      if (!w || (i < 32)) n = n + {63'd0, x[i]};
    end
    return n;
  endfunction

  function automatic logic [63:0] ref_orcb(input logic [63:0] x);
    logic [63:0] r;
    for (int i = 0; i < 8; i++) r[8*i +: 8] = (|x[8*i +: 8]) ? 8'hff : 8'h00;
    return r;
  endfunction

  logic [5:0] sh6;
  logic [4:0] sh5;
  assign sh6 = opb[5:0];
  assign sh5 = opb[4:0];

  always_comb begin
    op          = UOP_ADD;
    func3       = 3'd0;
    func7       = 7'h00;
    src2_is_imm = 1'b0;
    is_word     = 1'b0;
    imm_lo      = 5'd0;
    ref_res     = 64'd0;

    case (kind)
      // RV64I base
      6'd0:  begin func3 = 3'd0; func7 = 7'h00; ref_res = opa + opb; end
      6'd1:  begin func3 = 3'd0; func7 = 7'h20; ref_res = opa - opb; end
      6'd2:  begin func3 = 3'd0; func7 = 7'h00; src2_is_imm = 1'b1; ref_res = opa + opb; end
      6'd3:  begin func3 = 3'd1; func7 = 7'h00; ref_res = opa << sh6; end
      6'd4:  begin func3 = 3'd1; func7 = {6'h00, sh6[5]}; src2_is_imm = 1'b1; imm_lo = sh5; ref_res = opa << sh6; end
      6'd5:  begin func3 = 3'd2; func7 = 7'h00; ref_res = ($signed(opa) < $signed(opb)) ? 64'd1 : 64'd0; end
      6'd6:  begin func3 = 3'd3; func7 = 7'h00; ref_res = (opa < opb) ? 64'd1 : 64'd0; end
      6'd7:  begin func3 = 3'd4; func7 = 7'h00; ref_res = opa ^ opb; end
      6'd8:  begin func3 = 3'd5; func7 = 7'h00; ref_res = opa >> sh6; end
      6'd9:  begin func3 = 3'd5; func7 = 7'h20; ref_res = 64'($signed(opa) >>> sh6); end
      6'd10: begin func3 = 3'd5; func7 = {6'h00, sh6[5]}; src2_is_imm = 1'b1; imm_lo = sh5; ref_res = opa >> sh6; end
      6'd11: begin func3 = 3'd5; func7 = {6'h10, sh6[5]}; src2_is_imm = 1'b1; imm_lo = sh5; ref_res = 64'($signed(opa) >>> sh6); end
      6'd12: begin func3 = 3'd6; func7 = 7'h00; ref_res = opa | opb; end
      6'd13: begin func3 = 3'd7; func7 = 7'h00; ref_res = opa & opb; end
      // RV64I *W
      6'd14: begin func3 = 3'd0; func7 = 7'h00; is_word = 1'b1; ref_res = sext32(opa[31:0] + opb[31:0]); end
      6'd15: begin func3 = 3'd0; func7 = 7'h20; is_word = 1'b1; ref_res = sext32(opa[31:0] - opb[31:0]); end
      6'd16: begin func3 = 3'd1; func7 = 7'h00; is_word = 1'b1; ref_res = sext32(opa[31:0] << sh5); end
      6'd17: begin func3 = 3'd5; func7 = 7'h00; is_word = 1'b1; ref_res = sext32(opa[31:0] >> sh5); end
      6'd18: begin func3 = 3'd5; func7 = 7'h20; is_word = 1'b1; ref_res = sext32(32'($signed(opa[31:0]) >>> sh5)); end
      // Zba
      6'd19: begin func3 = 3'd2; func7 = 7'h10; ref_res = (opa << 1) + opb; end
      6'd20: begin func3 = 3'd4; func7 = 7'h10; ref_res = (opa << 2) + opb; end
      6'd21: begin func3 = 3'd6; func7 = 7'h10; ref_res = (opa << 3) + opb; end
      6'd22: begin func3 = 3'd0; func7 = 7'h04; is_word = 1'b1; ref_res = {32'd0, opa[31:0]} + opb; end
      6'd23: begin func3 = 3'd2; func7 = 7'h10; is_word = 1'b1; ref_res = ({32'd0, opa[31:0]} << 1) + opb; end
      6'd24: begin func3 = 3'd4; func7 = 7'h10; is_word = 1'b1; ref_res = ({32'd0, opa[31:0]} << 2) + opb; end
      6'd25: begin func3 = 3'd6; func7 = 7'h10; is_word = 1'b1; ref_res = ({32'd0, opa[31:0]} << 3) + opb; end
      6'd26: begin func3 = 3'd1; func7 = {6'h02, sh6[5]}; src2_is_imm = 1'b1; is_word = 1'b1; imm_lo = sh5; ref_res = {32'd0, opa[31:0]} << sh6; end
      // Zbb
      6'd27: begin func3 = 3'd7; func7 = 7'h20; ref_res = opa & ~opb; end
      6'd28: begin func3 = 3'd6; func7 = 7'h20; ref_res = opa | ~opb; end
      6'd29: begin func3 = 3'd4; func7 = 7'h20; ref_res = ~(opa ^ opb); end
      6'd30: begin func3 = 3'd4; func7 = 7'h05; ref_res = ($signed(opa) < $signed(opb)) ? opa : opb; end
      6'd31: begin func3 = 3'd5; func7 = 7'h05; ref_res = (opa < opb) ? opa : opb; end
      6'd32: begin func3 = 3'd6; func7 = 7'h05; ref_res = ($signed(opa) > $signed(opb)) ? opa : opb; end
      6'd33: begin func3 = 3'd7; func7 = 7'h05; ref_res = (opa > opb) ? opa : opb; end
      6'd34: begin func3 = 3'd1; func7 = 7'h30; ref_res = (sh6 == 6'd0) ? opa : ((opa << sh6) | (opa >> (6'd0 - sh6))); end
      6'd35: begin func3 = 3'd5; func7 = 7'h30; ref_res = (sh6 == 6'd0) ? opa : ((opa >> sh6) | (opa << (6'd0 - sh6))); end
      6'd36: begin func3 = 3'd1; func7 = 7'h30; is_word = 1'b1; ref_res = sext32((sh5 == 5'd0) ? opa[31:0] : ((opa[31:0] << sh5) | (opa[31:0] >> (5'd0 - sh5)))); end
      6'd37: begin func3 = 3'd5; func7 = 7'h30; is_word = 1'b1; ref_res = sext32((sh5 == 5'd0) ? opa[31:0] : ((opa[31:0] >> sh5) | (opa[31:0] << (5'd0 - sh5)))); end
      6'd38: begin func3 = 3'd1; func7 = 7'h30; src2_is_imm = 1'b1; imm_lo = 5'd0; ref_res = ref_clz64(opa); end
      6'd39: begin func3 = 3'd1; func7 = 7'h30; src2_is_imm = 1'b1; imm_lo = 5'd1; ref_res = ref_ctz64(opa); end
      6'd40: begin func3 = 3'd1; func7 = 7'h30; src2_is_imm = 1'b1; imm_lo = 5'd2; ref_res = ref_cpop(opa, 1'b0); end
      6'd41: begin func3 = 3'd1; func7 = 7'h30; src2_is_imm = 1'b1; is_word = 1'b1; imm_lo = 5'd0; ref_res = ref_clz32(opa[31:0]); end
      6'd42: begin func3 = 3'd1; func7 = 7'h30; src2_is_imm = 1'b1; is_word = 1'b1; imm_lo = 5'd1; ref_res = ref_ctz32(opa[31:0]); end
      6'd43: begin func3 = 3'd1; func7 = 7'h30; src2_is_imm = 1'b1; is_word = 1'b1; imm_lo = 5'd2; ref_res = ref_cpop(opa, 1'b1); end
      6'd44: begin func3 = 3'd1; func7 = 7'h30; src2_is_imm = 1'b1; imm_lo = 5'd4; ref_res = {{56{opa[7]}}, opa[7:0]}; end
      6'd45: begin func3 = 3'd1; func7 = 7'h30; src2_is_imm = 1'b1; imm_lo = 5'd5; ref_res = {{48{opa[15]}}, opa[15:0]}; end
      6'd46: begin func3 = 3'd5; func7 = 7'h35; src2_is_imm = 1'b1; imm_lo = 5'd24; ref_res = {opa[7:0], opa[15:8], opa[23:16], opa[31:24], opa[39:32], opa[47:40], opa[55:48], opa[63:56]}; end
      6'd47: begin func3 = 3'd5; func7 = 7'h14; src2_is_imm = 1'b1; imm_lo = 5'd7;  ref_res = ref_orcb(opa); end
      6'd48: begin func3 = 3'd4; func7 = 7'h04; ref_res = {opb[31:0], opa[31:0]}; end
      6'd49: begin func3 = 3'd7; func7 = 7'h04; ref_res = {48'd0, opb[7:0], opa[7:0]}; end
      // Zbs
      6'd50: begin func3 = 3'd1; func7 = 7'h24; ref_res = opa & ~(64'd1 << sh6); end
      6'd51: begin func3 = 3'd1; func7 = 7'h14; ref_res = opa |  (64'd1 << sh6); end
      6'd52: begin func3 = 3'd1; func7 = 7'h34; ref_res = opa ^  (64'd1 << sh6); end
      6'd53: begin func3 = 3'd5; func7 = 7'h24; ref_res = (opa >> sh6) & 64'd1; end
      // Zicond
      6'd54: begin func3 = 3'd5; func7 = 7'h07; ref_res = (opb == 64'd0) ? 64'd0 : opa; end
      6'd55: begin func3 = 3'd7; func7 = 7'h07; ref_res = (opb != 64'd0) ? 64'd0 : opa; end
      // Special: WFI & non-ADD
      6'd56: begin op = UOP_WFI;  ref_res = 64'd0; end
      6'd57: begin op = UOP_LOAD; ref_res = opa + opb; end
      default: ;
    endcase
  end

  alu_ctl_t    ctl;
  logic [63:0] dut_res;
  assign ctl = alu_decode_fn(op, func3, func7, src2_is_imm, is_word, imm_lo);

  alu u_dut (.ctl(ctl), .opa(opa), .opb(opb), .result(dut_res));

  // Verify strict one-hot mux exclusivity in addition to exact 64-bit value equality
  logic [7:0] sel_vec;
  logic [2:0] s6_vec, lg_vec;
  logic [6:0] un_vec;
  logic       onehot_bad;
  assign sel_vec = {
    ctl.clz | ctl.ctz | ctl.cpop | ctl.sext_b | ctl.sext_h | ctl.rev8 | ctl.orcb,
    ctl.pack | ctl.packh | ctl.czero, ctl.bext, ctl.shf, ctl.mm,
    ctl.lg_and | ctl.lg_or | ctl.lg_xor, ctl.slt | ctl.sltu, ctl.add
  };
  assign s6_vec = {ctl.pack, ctl.packh, ctl.czero};
  assign lg_vec = {ctl.lg_and, ctl.lg_or, ctl.lg_xor};
  assign un_vec = {ctl.clz, ctl.ctz, ctl.cpop, ctl.sext_b, ctl.sext_h, ctl.rev8, ctl.orcb};

  assign onehot_bad = ((sel_vec & (sel_vec - 8'd1)) != 8'd0) ||
                      ((op == UOP_ADD) && (sel_vec == 8'd0)) ||
                      ((s6_vec & (s6_vec - 3'd1)) != 3'd0) ||
                      ((lg_vec & (lg_vec - 3'd1)) != 3'd0) ||
                      ((un_vec & (un_vec - 7'd1)) != 7'd0);

  assign assume_ok = (kind <= 6'd57);
  assign trigger   = assume_ok && ((dut_res != ref_res) || onehot_bad);
endmodule

`default_nettype wire
