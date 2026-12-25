// Ref: back-end/Exu/include/Fu.h  AluUnit/BruUnit/SduUnit (constants shared by the exu_fu leaf modules)
`default_nettype none

package exu_fu_pkg;

  import ttg_cfg_pkg::*;

  // (uop types: dis_pkg::uop_op_e / UOP_TYPE_W, the one definition of base_types.h enum UopType)

  // ---- AMO operations = funct7[6:2] (back-end/include/types.h namespace AmoOp) ----
  localparam int AMO_W = 5;
  localparam logic [AMO_W-1:0] AMO_ADD  = AMO_W'(5'b00000);
  localparam logic [AMO_W-1:0] AMO_XOR  = AMO_W'(5'b00100);
  localparam logic [AMO_W-1:0] AMO_OR   = AMO_W'(5'b01000);
  localparam logic [AMO_W-1:0] AMO_AND  = AMO_W'(5'b01100);
  localparam logic [AMO_W-1:0] AMO_MIN  = AMO_W'(5'b10000);
  localparam logic [AMO_W-1:0] AMO_MAX  = AMO_W'(5'b10100);
  localparam logic [AMO_W-1:0] AMO_MINU = AMO_W'(5'b11000);
  localparam logic [AMO_W-1:0] AMO_MAXU = AMO_W'(5'b11100);

  // ---- number of instances of the FU kinds that ttg_cfg_pkg does not export (count of ports in
  //      GLOBAL_ISSUE_PORT_CONFIG whose support_mask has OP_MASK_MUL / OP_MASK_DIV: config.h:371-398) ----
  localparam int MUL_NUM = 2;
  localparam int DIV_NUM = 1;

  // ---- ALU: one-hot-ish control decoded from (op, func3, func7, src2_is_imm, imm[4:0]) by alu_decode ----
  typedef struct packed {
    logic       add;        // adder result (add / sub / shNadd; also every non-ADD, non-WFI op)
    logic       add_hi;     // add && !w_res: upper 32b selects add_res[63:32] directly
    logic       add_w;      // add &&  w_res: upper 32b selects {32{add_res[31]}} in parallel
    logic       sub;        // adder subtracts operand2 (sub / subw / slt / sltu / min* / max*)
    logic [1:0] add_shamt;  // operand1 << add_shamt before the adder (retained for decoder checks)
    logic [3:0] add_sh_lo;  // pre-decoded one-hot 1 << add_shamt (lower 32b + boundary bits 32..34)
    logic [3:0] add_sh_hi;  // w_zext_a ? 4'b0 : (1 << add_shamt) (upper bits, zero-masks *.uw in 0 gates)
    logic       slt;        // signed  less-than, zero-extended
    logic       sltu;       // unsigned less-than, zero-extended
    logic       cmp_signed; // 1 = signed compare (slt / min / max), 0 = unsigned (sltu / minu / maxu)
    logic       lg_and;     // bitwise unit selected: and / or / xor of operand1 and B
    logic       lg_or;
    logic       lg_xor;
    logic       lg_inv_b;   // B = ~operand2   (andn, orn, xnor, bclr)
    logic       lg_bit_b;   // B = 1 << shamt  (bclr, bset, binv)
    logic       mm;         // min/max family selected
    logic       mm_max;     // max (else min)
    logic       mm_uns;     // unsigned compare
    logic       shf;        // funnel shifter result (sll/srl/sra/rol/ror)
    logic       shf_left;
    logic       shf_rot;
    logic       shf_arith;
    logic       bext;       // (operand1 >> shamt) & 1
    logic       pack;
    logic       packh;
    logic       clz;
    logic       ctz;
    logic       cpop;
    logic       sext_b;
    logic       sext_h;
    logic       rev8;
    logic       orcb;
    logic       czero;      // Zicond conditional zero (czero.eqz / czero.nez)
    logic       czero_nez;  // 1 = czero.nez, 0 = czero.eqz
    // rv64 *W instructions (is_word): operand preconditioning and result sign-extension
    logic       w_res;      // result = sext32(result[31:0])
    logic       w_zext_a;   // operand1 = zext32(operand1) before the adder / shifter (add.uw, shNadd.uw, slli.uw, srlw)
    logic       w_sext_a;   // operand1 = sext32(operand1) before the shifter (sraw)
    logic       w_rot;      // 32-bit rotate: shifter input {a[31:0], a[31:0]}
    logic       w_shamt5;   // shift amount is operand2[4:0] (else operand2[5:0] on rv64)
    logic       w_cnt;      // clzw / ctzw / cpopw: bit-count unit sees the low word only
    logic [6:0] non_add_sel;// pre-decoded 7-way one-hot select {unary, pack/czero, bext, shf, mm, lg, slt/sltu}
  } alu_ctl_t;

  // Decode (op, func3, func7_in, src2_is_imm, is_word, imm[4:0]) into alu_ctl_t in the RR stage
  // (before exu_ctrl_slot registers slot_q), removing decode from the EX critical path.
  function automatic alu_ctl_t alu_decode_fn(
    input logic [dis_pkg::UOP_TYPE_W-1:0] op,
    input logic [2:0]                     func3,
    input logic [6:0]                     func7_in,
    input logic                           src2_is_imm,
    input logic                           is_word,
    input logic [4:0]                     imm_lo
  );
    localparam logic [6:0] F7_BASE   = 7'h00;
    localparam logic [6:0] F7_ALT    = 7'h20;
    localparam logic [6:0] F7_SHADD  = 7'h10;
    localparam logic [6:0] F7_MINMAX = 7'h05;
    localparam logic [6:0] F7_PACK   = 7'h04;
    localparam logic [6:0] F7_ROT    = 7'h30;
    localparam logic [6:0] F7_BCLR   = 7'h24;
    localparam logic [6:0] F7_BSET   = 7'h14;
    localparam logic [6:0] F7_BINV   = 7'h34;
    localparam logic [6:0] F7_CZERO  = 7'h07;

    alu_ctl_t   ctl;
    logic [6:0] func7;
    logic       op_is_add, op_is_wfi, imm_form, reg_form;
    logic       f3_sub, f3_sll, f3_slt, f3_sltu, f3_xor, f3_srl, f3_or, f3_and;
    logic       f7_base, f7_bclr, f7_bset, f7_binv, f7_rot;
    logic       alt_r, shadd_r, mm_r, pack_r, czero_r;
    logic       sll_s, rol_s, srl_s, sra_s, ror_s, bclr_s, bset_s, binv_s, bext_s, unary_s, rev8_s, orcb_s;
    logic       srl_other, uw_add, uw_sll;

    func7     = src2_is_imm ? {func7_in[6:1], 1'b0} : func7_in;
    op_is_add = (op == dis_pkg::UOP_ADD);
    op_is_wfi = (op == dis_pkg::UOP_WFI);
    imm_form  = src2_is_imm;
    reg_form  = !src2_is_imm;
    f3_sub    = (func3 == 3'd0);
    f3_sll    = (func3 == 3'd1);
    f3_slt    = (func3 == 3'd2);
    f3_sltu   = (func3 == 3'd3);
    f3_xor    = (func3 == 3'd4);
    f3_srl    = (func3 == 3'd5);
    f3_or     = (func3 == 3'd6);
    f3_and    = (func3 == 3'd7);
    f7_base   = (func7 == F7_BASE);
    f7_bclr   = (func7 == F7_BCLR);
    f7_bset   = (func7 == F7_BSET);
    f7_binv   = (func7 == F7_BINV);
    f7_rot    = (func7 == F7_ROT);
    alt_r     = (func7 == F7_ALT) && reg_form;
    shadd_r   = (func7 == F7_SHADD) && reg_form;
    mm_r      = (func7 == F7_MINMAX) && reg_form;
    pack_r    = (func7 == F7_PACK) && reg_form;
    czero_r   = (func7 == F7_CZERO) && reg_form;

    sll_s     = f3_sll && f7_base;
    rol_s     = f3_sll && f7_rot && reg_form;
    bclr_s    = f3_sll && f7_bclr;
    bset_s    = f3_sll && f7_bset;
    binv_s    = f3_sll && f7_binv;
    unary_s   = f3_sll && f7_rot && imm_form;
    sra_s     = f3_srl && (alt_r || (func7[5] && imm_form && !(f7_rot || f7_bclr || f7_binv || f7_bset)));
    ror_s     = f3_srl && f7_rot;
    bext_s    = f3_srl && f7_bclr;
    rev8_s    = f3_srl && f7_binv && imm_form && (imm_lo == 5'd24);
    orcb_s    = f3_srl && f7_bset && imm_form && (imm_lo == 5'd7);
    srl_other = alt_r || (func7[5] && imm_form) || f7_rot || f7_bclr || (f7_binv && imm_form)
             || (f7_bset && imm_form) || mm_r || czero_r;
    srl_s     = f3_srl && !srl_other;
    uw_add    = is_word && reg_form && (func7 == F7_PACK) && f3_sub;
    uw_sll    = is_word && imm_form && f3_sll && (func7 == F7_PACK);

    ctl = '0;
    if (op_is_add) begin
      ctl.add       = f3_sub || (f3_slt && shadd_r) || (f3_xor && shadd_r) || (f3_or && shadd_r);
      ctl.add_shamt = {shadd_r && (f3_xor || f3_or), shadd_r && (f3_slt || f3_or)};
      ctl.slt       = f3_slt && !(shadd_r || mm_r);
      ctl.sltu      = f3_sltu && !mm_r;
      ctl.lg_and    = (f3_and && !(mm_r || pack_r || czero_r)) || bclr_s;
      ctl.lg_or     = (f3_or && !(mm_r || shadd_r)) || bset_s;
      ctl.lg_xor    = (f3_xor && !(shadd_r || mm_r || pack_r)) || binv_s;
      ctl.lg_inv_b  = (alt_r && (f3_and || f3_or || f3_xor)) || bclr_s;
      ctl.lg_bit_b  = bclr_s || bset_s || binv_s;
      ctl.mm        = mm_r && (f3_xor || f3_or || f3_srl || f3_and);
      ctl.mm_max    = mm_r && (f3_or || f3_and);
      ctl.mm_uns    = mm_r && (f3_srl || f3_and);
      ctl.sub       = (f3_sub && func7[5] && reg_form) || ctl.slt || ctl.sltu || ctl.mm;
      ctl.cmp_signed = ctl.slt || (ctl.mm && !ctl.mm_uns);
      ctl.shf       = sll_s || rol_s || srl_s || sra_s || ror_s || uw_sll;
      ctl.shf_left  = sll_s || rol_s || uw_sll;
      ctl.shf_rot   = rol_s || ror_s;
      ctl.shf_arith = sra_s;
      ctl.bext      = bext_s;
      ctl.pack      = f3_xor && pack_r;
      ctl.packh     = f3_and && pack_r;
      ctl.clz       = unary_s && (imm_lo == 5'd0);
      ctl.ctz       = unary_s && (imm_lo == 5'd1);
      ctl.cpop      = unary_s && (imm_lo == 5'd2);
      ctl.sext_b    = unary_s && (imm_lo == 5'd4);
      ctl.sext_h    = unary_s && (imm_lo == 5'd5);
      ctl.rev8      = rev8_s;
      ctl.orcb      = orcb_s;
      ctl.czero     = czero_r && (f3_srl || f3_and);
      ctl.czero_nez = czero_r && f3_and;
      ctl.w_res     = is_word && !uw_add && !uw_sll && !(shadd_r && (f3_slt || f3_xor || f3_or));
      ctl.w_zext_a  = uw_add || uw_sll || (is_word && shadd_r) || (is_word && srl_s);
      ctl.w_sext_a  = is_word && sra_s;
      ctl.w_rot     = is_word && (rol_s || ror_s);
      ctl.w_shamt5  = is_word && !uw_sll;
      ctl.w_cnt     = is_word && unary_s;
      ctl.add_hi    = ctl.add && !ctl.w_res;
      ctl.add_w     = ctl.add &&  ctl.w_res;
      ctl.add_sh_lo = 4'b0001 << ctl.add_shamt;
      ctl.add_sh_hi = ctl.w_zext_a ? 4'b0000 : ctl.add_sh_lo;
      ctl.non_add_sel = {
        ctl.clz | ctl.ctz | ctl.cpop | ctl.sext_b | ctl.sext_h | ctl.rev8 | ctl.orcb,
        ctl.pack | ctl.packh | ctl.czero,
        ctl.bext,
        ctl.shf,
        ctl.mm,
        ctl.lg_and | ctl.lg_or | ctl.lg_xor,
        ctl.slt | ctl.sltu
      };
    end else begin
      ctl.add       = !op_is_wfi;
      ctl.add_hi    = !op_is_wfi;
      ctl.add_sh_lo = 4'b0001;
      ctl.add_sh_hi = 4'b0001;
    end
    return ctl;
  endfunction

  // ---- payload of a multi-cycle FU entry: the ExuInst fields the Exu consumers read for a MUL/DIV uop
  //      (to_exe_prf_wb_uop / to_exu_rob_uop; every other ExuInst field of a MUL/DIV is constant 0 or unread) ----
  typedef struct packed {
    logic [XLEN_BITS-1:0]     result;
    logic [ROB_IDX_WIDTH-1:0] rob_idx;
    logic                     rob_flag;
    logic [PRF_IDX_WIDTH-1:0] dest_preg;
    logic                     dest_en;
  } fu_uop_t;
  // payload of an F/D unit entry: the 64-bit FP register value (or the integer result in its low bits), the flags
  typedef struct packed {
    logic [63:0]              fresult;
    logic [4:0]               fflags;
    logic                     illegal;
    logic [ROB_IDX_WIDTH-1:0] rob_idx;
    logic                     rob_flag;
    logic [PRF_IDX_WIDTH-1:0] dest_preg;
    logic                     dest_en;
  } fp_uop_t;

endpackage

`default_nettype wire
