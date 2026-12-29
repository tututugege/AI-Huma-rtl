// Ref: front-end/front_top.cpp  InstPort::comb_read (single expand+predecode, O(log N) prefix start scan,
// FTQ PD PC cut, rvc_head_fix)
`default_nettype none

// Instruction-queue head preparation before predecode_checker (the A/B line-straddle merge is done before the queue,
// in front_fetch_buf; the entry is one halfword window with a prefix of valid slots):
//   1) 32-bit window per slot ({next slot, slot}; {0, slot} on the last valid slot), sequential pc;
//   2) Single 16-lane RVC expand + branch decode + 4-round O(log N) Kogge-Stone start_a/start_b prefix scan;
//   3) Parallel FTQ PD PC agreement cut (4-round prefix-OR) + log-depth valid count (ttg_first_set);
//   4) RVC=1 C910-style carry assembly, cross-page 2nd-halfword page-fault offset (+2), and straddler handling.
module front_head_fix import ttg_cfg_pkg::*; import front_pkg::*; import bpu_pkg::*; (
  input  inst_fifo_entry_t        inst_e,
  input  logic [XLEN_BITS-1:0]    pd_base_pc,
  input  logic [FETCH_WIDTH-1:0]  predict_dir,
  input  logic                    lh_valid,
  input  logic [XLEN_BITS-1:0]    lh_pc,
  input  logic [15:0]             lh_data,
  output logic [31:0]             insts_o      [FETCH_WIDTH],
  output logic [FETCH_WIDTH-1:0]  valid_o,
  output logic [FETCH_WIDTH-1:0]  pf_o,
  output logic [FETCH_WIDTH-1:0]  pf_hi_o,
  output logic [1:0]              ptype_o      [FETCH_WIDTH],   // 0 (non-branch) on an invalid slot
  output logic [KIND_W-1:0]       kind_o       [FETCH_WIDTH],   // BR_* of insts_o (every slot; the FTQ slot kind)
  output logic [XLEN_BITS-1:0]    ptarget_o    [FETCH_WIDTH],
  output logic [FETCH_WIDTH-1:0]  is_rvc_o,
  output logic [XLEN_BITS-1:0]    slot_pc_o    [FETCH_WIDTH],
  output logic [XLEN_BITS-1:0]    pd_pc_o      [FETCH_WIDTH],
  output logic                    carry,
  output logic                    straddle,
  output logic [15:0]             carry_low,
  output logic [XLEN_BITS-1:0]    group_end_pc,
  output logic [XLEN_BITS-1:0]    seq_next_o,
  // P1-7: export speculative carry=0/1 cones & comparators for front_pred_path (zero duplication)
  output logic                    base_eq_o,
  output logic                    carry_raw_o,
  output logic [FETCH_WIDTH-1:0]  valid_a_o,
  output logic [FETCH_WIDTH-1:0]  valid_b_o,
  output logic [FETCH_WIDTH-1:0]  complete_a_oh_o,
  output logic [FETCH_WIDTH-1:0]  complete_b_oh_o
);

  // ---- Step 1: slot PCs + pure-FF pre-decoded fields from inst_fifo head_q (Wave 4 W4-9 + Wave 7 W7-D) ----
  logic [FETCH_WIDTH-1:0] s1_v, s1_pf;
  logic [XLEN_BITS-1:0]   s1_pc   [FETCH_WIDTH], pd_pc [FETCH_WIDTH];
  logic [XLEN_BITS-1:0]   s1_pc_p2 [FETCH_WIDTH], s1_pc_p4 [FETCH_WIDTH];
  logic [15:0]            s1_lo0;

  assign s1_v   = inst_e.valid;
  assign s1_pf  = inst_e.pf;
  assign s1_lo0 = inst_e.half[0];

  // Shared 58-bit high-word +1 incrementer: covers s1_pc, s1_pc_p2, s1_pc_p4 (max offset 30+4=34, 63+34=97 < 128)
  // and pd_pc, replacing 64x 64-bit adders with 2x 58-bit incrementers + 7-bit low adds.
  logic [XLEN_BITS-7:0] base_hi6_p1, pd_base_hi6_p1;
  assign base_hi6_p1    = inst_e.base[XLEN_BITS-1:6] + (XLEN_BITS - 6)'(1);
  assign pd_base_hi6_p1 = pd_base_pc[XLEN_BITS-1:6]  + (XLEN_BITS - 6)'(1);

  always_comb begin
    for (int i = 0; i < FETCH_WIDTH; i++) begin
      logic [6:0] s1_lo7, s1_lo7_p2, s1_lo7_p4, pd_lo7;
      s1_lo7      = {1'b0, inst_e.base[5:0]} + 7'(SLOT_BYTES * i);
      s1_lo7_p2   = {1'b0, inst_e.base[5:0]} + 7'(SLOT_BYTES * i + 2);
      s1_lo7_p4   = {1'b0, inst_e.base[5:0]} + 7'(SLOT_BYTES * i + 4);
      pd_lo7      = {1'b0, pd_base_pc[5:0]}  + 7'(SLOT_BYTES * i);
      s1_pc[i]    = {s1_lo7[6]    ? base_hi6_p1    : inst_e.base[XLEN_BITS-1:6], s1_lo7[5:0]};
      s1_pc_p2[i] = {s1_lo7_p2[6] ? base_hi6_p1    : inst_e.base[XLEN_BITS-1:6], s1_lo7_p2[5:0]};
      s1_pc_p4[i] = {s1_lo7_p4[6] ? base_hi6_p1    : inst_e.base[XLEN_BITS-1:6], s1_lo7_p4[5:0]};
      pd_pc[i]    = {pd_lo7[6]    ? pd_base_hi6_p1 : pd_base_pc[XLEN_BITS-1:6],  pd_lo7[5:0]};
    end
  end

  logic [FETCH_WIDTH-1:0] s1_last_oh;
  logic                   s1_has_v, s1_up_ok;
  logic [XLEN_BITS-1:0]   s1_last_pc_p2, s2_last_pc_p4, s1_seq;
  logic [3:0]             last_idx;

  assign s1_last_oh = inst_e.pre_last_oh;
  assign s1_has_v   = s1_v[0];
  assign s1_up_ok   = inst_e.pre_up_ok;
  assign s1_seq     = {inst_e.pre_seq_carry ? base_hi6_p1 : inst_e.base[XLEN_BITS-1:6], inst_e.pre_seq_lo};

  // One-hot -> 4-bit binary index of the last valid slot (pure FF OR-tree; used by folded comp_tgt).
  assign last_idx[0] = |(s1_last_oh & 16'b1010_1010_1010_1010);
  assign last_idx[1] = |(s1_last_oh & 16'b1100_1100_1100_1100);
  assign last_idx[2] = |(s1_last_oh & 16'b1111_0000_1111_0000);
  assign last_idx[3] = |(s1_last_oh & 16'b1111_1111_0000_0000);

  ttg_onehot_mux #(.N(FETCH_WIDTH), .W(XLEN_BITS)) u_s1_lpc2 (.sel(s1_last_oh), .data(s1_pc_p2), .out(s1_last_pc_p2));
  ttg_onehot_mux #(.N(FETCH_WIDTH), .W(XLEN_BITS)) u_s2_lpc4 (.sel(s1_last_oh), .data(s1_pc_p4), .out(s2_last_pc_p4));

  // ---- Step 2: Shared ONE base[63:21]+/-1 + folded 22-bit halfword target adders (Wave 7 W7-D) ----
  // Pure-FF shared upper-43b inc/dec replaces 18x2=36 per-lane 43-bit adders that previously waited on s1_pc[i].
  logic [XLEN_BITS-22:0] base_hi21, base_hi21_p1, base_hi21_m1;
  assign base_hi21    = inst_e.base[XLEN_BITS-1:21];
  assign base_hi21_p1 = base_hi21 + (XLEN_BITS - 21)'(1);
  assign base_hi21_m1 = base_hi21 - (XLEN_BITS - 21)'(1);

  // Folded target adder in 2-byte (halfword) units:
  //   target = (base + 2*slot_hw_off) + sext(imm21), where imm21[0] == 0 so target[0] == base[0].
  //   Range of base[20:1] + sext(imm21[20:1]) + slot_hw_off (slot_hw_off in [-1, 15]):
  //     min = 0 - 2^19 - 1 = -2^19 - 1 > -2^20;  max = (2^20-1) + (2^19-1) + 15 = 3*2^19 + 13 < 2^21.
  //   Hence 22-bit signed carry sum22[21:20] is strictly in {2'b11 (-1), 2'b00 (0), 2'b01 (+1)}.
  //   imm20_hw selects JAL vs BRANCH using pure-FF inst[3] (1 for JAL 7'b1101111, 0 for BRANCH 7'b1100011),
  //   taking the 7-bit opcode compare completely off the adder input path.
  function automatic logic [XLEN_BITS-1:0] calc_br_target_folded(
    input logic [20:0]           base_lo21,
    input logic [XLEN_BITS-22:0] hi0,
    input logic [XLEN_BITS-22:0] hi_p1,
    input logic [XLEN_BITS-22:0] hi_m1,
    input logic [21:0]           slot_hw_off,
    input logic [31:0]           inst
  );
    logic                  is_jal, is_branch;
    logic [19:0]           imm20_hw;
    logic [21:0]           op_a, op_b, csa_s, csa_c, sum22;
    logic [20:0]           csa_maj;
    logic [XLEN_BITS-22:0] hi_sel;
    is_jal    = (inst[6:0] == OPCODE_JAL);
    is_branch = (inst[6:0] == OPCODE_BRANCH);
    imm20_hw  = inst[3]
              ? {inst[31], inst[19:12], inst[20], inst[30:21]}
              : {{8{inst[31]}}, inst[31], inst[7], inst[30:25], inst[11:8]};
    // 1-level 3:2 CSA collapses 3-operand addition into a single 22-bit CPA
    op_a      = {2'b00, base_lo21[20:1]};
    op_b      = {{2{imm20_hw[19]}}, imm20_hw};
    csa_s     = op_a ^ op_b ^ slot_hw_off;
    csa_maj   = (op_a[20:0] & op_b[20:0]) | (op_a[20:0] & slot_hw_off[20:0]) | (op_b[20:0] & slot_hw_off[20:0]);
    csa_c     = {csa_maj, 1'b0};
    sum22     = csa_s + csa_c;
    hi_sel    = sum22[21] ? hi_m1 : (sum22[20] ? hi_p1 : hi0);
    return (is_jal || is_branch) ? {hi_sel, sum22[19:0], base_lo21[0]} : '0;
  endfunction

  logic [31:0]            s1_inst [FETCH_WIDTH];
  logic [FETCH_WIDTH-1:0] s1_rvc, s1_sa, s1_sb;
  logic [KIND_W-1:0]      s1_kind [FETCH_WIDTH];
  logic [XLEN_BITS-1:0]   s1_tgt  [FETCH_WIDTH];

  assign s1_rvc = inst_e.pre_rvc;
  assign s1_sa  = inst_e.pre_sa;
  assign s1_sb  = inst_e.pre_sb;

  // Wave 5 W5-8: decode branch kind of 32-bit word (used for comp_word and asm_word)
  /* verilator lint_off UNUSEDSIGNAL */
  function automatic logic [KIND_W-1:0] decode_comp_kind(input logic [31:0] inst);
    logic is_jal, is_branch, is_jalr, rd_ra, is_ret;
    logic [KIND_W-1:0] k;
    is_jal    = (inst[6:0] == OPCODE_JAL);
    is_branch = (inst[6:0] == OPCODE_BRANCH);
    is_jalr   = (inst[6:0] == OPCODE_JALR);
    rd_ra     = (inst[11:7] == 5'd1);
    is_ret    = (inst[19:15] == 5'd1) && (inst[11:7] == 5'd0) && (inst[31:20] == 12'd0);
    k         = BR_NONCTL;
    if (is_branch) k = BR_DIRECT;
    if (is_jal)    k = rd_ra ? BR_CALL : BR_JAL;
    if (is_jalr)   k = is_ret ? BR_RET : rd_ra ? BR_ICALL : BR_IDIRECT;
    return k;
  endfunction
  /* verilator lint_on UNUSEDSIGNAL */

  for (genvar i = 0; i < FETCH_WIDTH; i++) begin : g_dec
    assign s1_inst[i] = inst_e.pre_inst[i];
    // Refine 32b JALR rd==0 -> BR_RET purely from FF pre_inst[i] (C.JR ra is already BR_RET in pre_kind[i])
    assign s1_kind[i] = ((inst_e.pre_kind[i] == BR_IDIRECT) &&
                         (inst_e.pre_inst[i][11:7]  == 5'd0) &&
                         (inst_e.pre_inst[i][19:15] == 5'd1) &&
                         (inst_e.pre_inst[i][31:20] == 12'd0))
                        ? BR_RET : inst_e.pre_kind[i];
    assign s1_tgt[i]  = calc_br_target_folded(inst_e.base[20:0], base_hi21, base_hi21_p1, base_hi21_m1,
                                              22'(i), s1_inst[i]);
  end

  // ---- Step 3: Balanced 4x16b base_eq & carry_raw comparators (pure FF inputs) ----
  // Algebraic identity: s1_pc[i] = inst_e.base + 2*i and pd_pc[i] = pd_base_pc + 2*i (mod 2^64),
  // so s1_pc[i] == pd_pc[i] for all i iff (inst_e.base == pd_base_pc).
  logic base_eq0, base_eq1, base_eq2, base_eq3, base_eq;
  logic lh_eq0, lh_eq1, lh_eq2, lh_eq3, lh_eq, carry_raw;

  assign base_eq0  = (inst_e.base[15:0]  == pd_base_pc[15:0]);
  assign base_eq1  = (inst_e.base[31:16] == pd_base_pc[31:16]);
  assign base_eq2  = (inst_e.base[47:32] == pd_base_pc[47:32]);
  assign base_eq3  = (inst_e.base[63:48] == pd_base_pc[63:48]);
  assign base_eq   = (base_eq0 && base_eq1) && (base_eq2 && base_eq3);

  assign lh_eq0    = (lh_pc[15:0]  == inst_e.base[15:0]);
  assign lh_eq1    = (lh_pc[31:16] == inst_e.base[31:16]);
  assign lh_eq2    = (lh_pc[47:32] == inst_e.base[47:32]);
  assign lh_eq3    = (lh_pc[63:48] == inst_e.base[63:48]);
  assign lh_eq     = (lh_eq0 && lh_eq1) && (lh_eq2 && lh_eq3);
  assign carry_raw = (RVC_ENABLE != 0) && lh_valid && s1_v[0] && lh_eq;
  assign carry     = base_eq && carry_raw;
  assign pf_o      = s1_pf;

  // ---- Step 4: RVC=1 carry assembly + speculative carry=0/1 pre-computation + straddler ----
  logic [XLEN_BITS-1:0]   asm_pc, asm_tgt, comp_tgt;
  logic [31:0]            asm_word, comp_word;
  logic [KIND_W-1:0]      asm_kind, comp_kind;
  logic [FETCH_WIDTH-1:0] straddle_base_oh, complete_base_oh;
  logic [FETCH_WIDTH-1:0] complete_a_oh, complete_b_oh, straddle_a_oh, straddle_b_oh;
  logic [FETCH_WIDTH-1:0] valid_a, valid_b, valid_raw, complete_oh_raw, straddle_oh_raw;
  logic [31:0]            inst_a  [FETCH_WIDTH], inst_b  [FETCH_WIDTH];
  logic [1:0]             ptype_a [FETCH_WIDTH], ptype_b [FETCH_WIDTH];
  logic [15:0]            raw_low [FETCH_WIDTH];
  logic                   comp_any_a, comp_any_b, str_any_a, str_any_b;

  assign asm_pc    = inst_e.base - XLEN_BITS'(SLOT_BYTES);
  assign asm_word  = {s1_lo0, lh_data};   // carry => slot 0 valid => slot 0 is a Block A slot (a_len >= 1)
  assign asm_kind  = decode_comp_kind(asm_word);
  assign asm_tgt   = calc_br_target_folded(inst_e.base[20:0], base_hi21, base_hi21_p1, base_hi21_m1,
                                           22'h3fffff, asm_word);

  assign comp_word = inst_e.pre_comp_word;
  assign comp_kind = decode_comp_kind(comp_word);
  assign comp_tgt  = calc_br_target_folded(inst_e.base[20:0], base_hi21, base_hi21_p1, base_hi21_m1,
                                           {18'd0, last_idx}, comp_word);

  // Pure-FF speculative carry=0 (a) and carry=1 (b) cones: removes 64b carry_raw compare from before
  // insts_o/ptype_o/valid_o and removes 16b OR from after carry_raw, while keeping ptarget_o un-duplicated.
  always_comb begin
    for (int i = 0; i < FETCH_WIDTH; i++) begin
      logic [31:0]       inst_s1_masked;
      logic [KIND_W-1:0] ka, kb;
      straddle_base_oh[i] = (RVC_ENABLE != 0) && s1_last_oh[i] && s1_has_v && !s1_rvc[i] && !s1_pf[i];
      complete_base_oh[i] = straddle_base_oh[i] && predict_dir[i] && s1_up_ok;

      complete_a_oh[i]    = complete_base_oh[i] && s1_sa[i];
      complete_b_oh[i]    = complete_base_oh[i] && s1_sb[i];
      straddle_a_oh[i]    = straddle_base_oh[i] && s1_sa[i] && !complete_a_oh[i];
      straddle_b_oh[i]    = straddle_base_oh[i] && s1_sb[i] && !complete_b_oh[i];

      valid_a[i]          = ((RVC_ENABLE != 0) ? (s1_v[i] && s1_sa[i]) : s1_v[i]) && !straddle_a_oh[i];
      valid_b[i]          = ((RVC_ENABLE != 0) ? (s1_v[i] && (s1_sb[i] || (i == 0))) : s1_v[i]) && !straddle_b_oh[i];

      inst_s1_masked      = s1_pf[i] ? 32'h00000013 : s1_inst[i];
      inst_a[i]           = complete_a_oh[i] ? comp_word : inst_s1_masked;
      inst_b[i]           = (i == 0) ? (s1_pf[0] ? 32'h00000013 : asm_word)
                                     : (complete_b_oh[i] ? comp_word : inst_s1_masked);

      ka                  = complete_a_oh[i] ? comp_kind : s1_kind[i];
      kb                  = (i == 0) ? asm_kind : (complete_b_oh[i] ? comp_kind : s1_kind[i]);
      ptype_a[i]          = valid_a[i] ? ptype_of_kind(ka) : PREDECODE_NON_BRANCH;
      ptype_b[i]          = valid_b[i] ? ptype_of_kind(kb) : PREDECODE_NON_BRANCH;
      raw_low[i]          = s1_inst[i][15:0];
    end
    comp_any_a = |complete_a_oh;
    comp_any_b = |complete_b_oh;
    str_any_a  = |straddle_a_oh;
    str_any_b  = |straddle_b_oh;
  end

  always_comb begin
    complete_oh_raw = carry_raw ? complete_b_oh : complete_a_oh;
    straddle_oh_raw = carry_raw ? straddle_b_oh : straddle_a_oh;
    valid_raw       = carry_raw ? valid_b : valid_a;
    valid_o         = base_eq ? valid_raw : '0;

    for (int i = 0; i < FETCH_WIDTH; i++) begin
      logic [XLEN_BITS-1:0] t_raw;
      logic [KIND_W-1:0]    k_out;

      slot_pc_o[i]   = (i == 0 && carry) ? asm_pc : s1_pc[i];
      pd_pc_o[i]     = (i == 0 && carry) ? asm_pc : pd_pc[i];
      ptype_o[i]     = base_eq ? (carry_raw ? ptype_b[i] : ptype_a[i]) : PREDECODE_NON_BRANCH;

      t_raw          = (i == 0 && carry_raw) ? asm_tgt : (complete_oh_raw[i] ? comp_tgt : s1_tgt[i]);
      ptarget_o[i]   = valid_o[i] ? t_raw : '0;

      // Wave 1-C S6.2: when base_eq == 0, valid_o == '0 (front_pred_path pd_cut_valid == '0, empty_blk == 1),
      // so downstream core_front2back/ibuf/u_pd/FTQ never consume insts_o/is_rvc_o/kind_o -> drop 64b base_eq!
      insts_o[i]     = carry_raw ? inst_b[i] : inst_a[i];
      if (i == 0 && carry_raw) begin
        is_rvc_o[i] = 1'b0;
        k_out       = asm_kind;
      end else if (complete_oh_raw[i]) begin
        is_rvc_o[i] = 1'b0;
        k_out       = comp_kind;
      end else begin
        is_rvc_o[i] = (RVC_ENABLE != 0) && s1_rvc[i];
        k_out       = s1_kind[i];
      end
      kind_o[i]  = s1_pf[i] ? BR_NONCTL : k_out;
      // Explicit 1-bit flag for cross-page 2nd-halfword instruction page-fault (+2 in ROB stval)
      pf_hi_o[i] = s1_pf[i] && (i == 0) && carry;
    end
    group_end_pc = (base_eq && s1_has_v) ? ((s1_last_oh[0] && carry_raw) ? inst_e.base : s1_last_pc_p2) : slot_pc_o[0];
  end

  assign straddle        = base_eq && (carry_raw ? str_any_b  : str_any_a);
  assign seq_next_o      = (base_eq && (carry_raw ? comp_any_b : comp_any_a)) ? s2_last_pc_p4 : s1_seq;
  assign base_eq_o       = base_eq;
  assign carry_raw_o     = carry_raw;
  assign valid_a_o       = valid_a;
  assign valid_b_o       = valid_b;
  assign complete_a_oh_o = complete_a_oh;
  assign complete_b_oh_o = complete_b_oh;
  ttg_onehot_mux #(.N(FETCH_WIDTH), .W(16)) u_carry_low (.sel(straddle_oh_raw), .data(raw_low), .out(carry_low));

  logic unused_hf;
  assign unused_hf = ^{inst_e.is_straddle, inst_e.single_word, inst_e.tail_ok, inst_e.up16,
                       inst_e.pre_comp_kind, inst_e.half[FETCH_WIDTH-1:1]};

endmodule

`default_nettype wire
