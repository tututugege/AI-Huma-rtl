// Ref: front-end/front_top.cpp  InstPort::comb_read (single expand+predecode, O(log N) prefix start scan,
// FTQ PD PC cut, rvc_head_fix)
`default_nettype none

// Instruction-queue head preparation before predecode_checker (the A/B line-straddle merge is done before the queue,
// in front_fetch_buf; the entry is one halfword window with a prefix of valid slots):
//   1) 32-bit window per slot ({next slot, slot}; {0, slot} on the last valid slot), sequential pc;
//   2) Single 16-lane RVC expand + branch decode + 4-round O(log N) Kogge-Stone start_a/start_b prefix scan;
//   3) Parallel FTQ PD PC agreement cut (4-round prefix-OR) + log-depth valid count (ttg_first_set);
//   4) RVC=1 C910-style carry assembly, cross-page 2nd-halfword page-fault offset (+2), and straddler handling.
module front_head_fix_ref import ttg_cfg_pkg::*; import front_pkg::*; import bpu_pkg::*; (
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
  output logic [XLEN_BITS-1:0]    seq_next_o
);

  // ---- Step 1: slot PCs + pure-FF pre-decoded fields from inst_fifo head_q (Wave 4 W4-9) ----
  logic [FETCH_WIDTH-1:0] s1_v, s1_pf;
  logic [XLEN_BITS-1:0]   s1_pc   [FETCH_WIDTH], pd_pc [FETCH_WIDTH];
  logic [15:0]            s1_lo0;

  assign s1_v   = inst_e.valid;
  assign s1_pf  = inst_e.pf;
  assign s1_lo0 = inst_e.half[0];

  // Shared high-word +1 incrementer: replaces 32x 64-bit adders with 2x 58-bit incrementers + 32x 6-bit adds.
  logic [XLEN_BITS-7:0] base_hi_p1, pd_base_hi_p1;
  assign base_hi_p1    = inst_e.base[XLEN_BITS-1:6] + (XLEN_BITS - 6)'(1);
  assign pd_base_hi_p1 = pd_base_pc[XLEN_BITS-1:6]  + (XLEN_BITS - 6)'(1);

  always_comb begin
    for (int i = 0; i < FETCH_WIDTH; i++) begin
      logic [6:0] s1_lo7, pd_lo7;
      s1_lo7   = {1'b0, inst_e.base[5:0]} + 7'(SLOT_BYTES * i);
      pd_lo7   = {1'b0, pd_base_pc[5:0]}  + 7'(SLOT_BYTES * i);
      s1_pc[i] = {s1_lo7[6] ? base_hi_p1    : inst_e.base[XLEN_BITS-1:6], s1_lo7[5:0]};
      pd_pc[i] = {pd_lo7[6] ? pd_base_hi_p1 : pd_base_pc[XLEN_BITS-1:6],  pd_lo7[5:0]};
    end
  end

  logic [FETCH_WIDTH-1:0] s1_last_oh;
  logic                   s1_has_v, s1_up_ok;
  logic [XLEN_BITS-1:0]   s1_pc_p2 [FETCH_WIDTH], s1_pc_p4 [FETCH_WIDTH];
  logic [XLEN_BITS-1:0]   s1_last_pc_p2, s1_seq;

  for (genvar i = 0; i < FETCH_WIDTH; i++) begin : g_s1_pcp
    assign s1_pc_p2[i] = s1_pc[i] + XLEN_BITS'(2);
    assign s1_pc_p4[i] = s1_pc[i] + XLEN_BITS'(4);
  end

  assign s1_last_oh = inst_e.pre_last_oh;
  assign s1_has_v   = s1_v[0];
  assign s1_up_ok   = inst_e.pre_up_ok;
  assign s1_seq     = {inst_e.pre_seq_carry ? base_hi_p1 : inst_e.base[XLEN_BITS-1:6], inst_e.pre_seq_lo};
  ttg_onehot_mux #(.N(FETCH_WIDTH), .W(XLEN_BITS)) u_s1_lpc2 (.sel(s1_last_oh), .data(s1_pc_p2), .out(s1_last_pc_p2));

  // ---- Step 2: Pure-FF pre-decoded inst/rvc/kind/sa/sb + lightweight target adder ----
  function automatic logic [XLEN_BITS-1:0] calc_br_target(
    input logic [XLEN_BITS-1:0] pc,
    input logic [31:0]          inst
  );
    logic                  is_jal, is_branch;
    logic [20:0]           imm21;
    logic [21:0]           lo22;
    logic [XLEN_BITS-22:0] hi_p1, hi_m1, hi_sel;
    is_jal    = (inst[6:0] == OPCODE_JAL);
    is_branch = (inst[6:0] == OPCODE_BRANCH);
    imm21     = ({21{is_jal}}    & {inst[31], inst[19:12], inst[20], inst[30:21], 1'b0}) |
                ({21{is_branch}} & {{8{inst[31]}}, inst[31], inst[7], inst[30:25], inst[11:8], 1'b0});
    lo22      = {1'b0, pc[20:0]} + {1'b0, imm21};
    hi_p1     = pc[XLEN_BITS-1:21] + (XLEN_BITS - 21)'(1);
    hi_m1     = pc[XLEN_BITS-1:21] - (XLEN_BITS - 21)'(1);
    hi_sel    = (!imm21[20] && lo22[21]) ? hi_p1
              : (imm21[20] && !lo22[21]) ? hi_m1
              : pc[XLEN_BITS-1:21];
    return (is_jal || is_branch) ? {hi_sel, lo22[20:0]} : '0;
  endfunction

  logic [31:0]            s1_inst [FETCH_WIDTH];
  logic [FETCH_WIDTH-1:0] s1_rvc, s1_sa, s1_sb;
  logic [KIND_W-1:0]      s1_kind [FETCH_WIDTH];
  logic [XLEN_BITS-1:0]   s1_tgt  [FETCH_WIDTH];

  assign s1_rvc = inst_e.pre_rvc;
  assign s1_sa  = inst_e.pre_sa;
  assign s1_sb  = inst_e.pre_sb;

  // Wave 5 W5-8: decode comp_kind from pure-FF pre_comp_word (off icache -> inst_fifo write cone)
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
    assign s1_tgt[i]  = calc_br_target(s1_pc[i], s1_inst[i]);
  end

  // ---- Step 3: Parallel FTQ PD PC agreement cut (Wave 6 W6-C: base_eq factored to output gates) ----
  // Algebraic identity: s1_pc[i] = inst_e.base + 2*i and pd_pc[i] = pd_base_pc + 2*i (mod 2^64),
  // so s1_pc[i] == pd_pc[i] for all i iff (inst_e.base == pd_base_pc).
  // Evaluate all head-fix cones speculatively against s1_v/s1_has_v in parallel with the 64-bit base_eq
  // compare (balanced 4x16b reduction), then apply base_eq at the output AND/MUX stage.
  logic                   base_eq, base_eq0, base_eq1, base_eq2, base_eq3;
  logic [XLEN_BITS-1:0]   s2_last_pc, s2_last_pc_p4, s2_seq;

  assign base_eq0 = (inst_e.base[15:0]  == pd_base_pc[15:0]);
  assign base_eq1 = (inst_e.base[31:16] == pd_base_pc[31:16]);
  assign base_eq2 = (inst_e.base[47:32] == pd_base_pc[47:32]);
  assign base_eq3 = (inst_e.base[63:48] == pd_base_pc[63:48]);
  assign base_eq  = (base_eq0 && base_eq1) && (base_eq2 && base_eq3);
  assign s2_seq   = s1_seq;
  assign pf_o     = s1_pf;

  ttg_onehot_mux #(.N(FETCH_WIDTH), .W(XLEN_BITS)) u_s2_lpc  (.sel(s1_last_oh), .data(s1_pc),    .out(s2_last_pc));
  ttg_onehot_mux #(.N(FETCH_WIDTH), .W(XLEN_BITS)) u_s2_lpc4 (.sel(s1_last_oh), .data(s1_pc_p4), .out(s2_last_pc_p4));

  // ---- Step 4: RVC=1 carry assembly + instruction-start filter + straddler ----
  logic [XLEN_BITS-1:0]   asm_pc, comp_pc;
  logic [31:0]            asm_word, comp_word;
  logic [KIND_W-1:0]      asm_kind, comp_kind;
  logic [XLEN_BITS-1:0]   asm_tgt, comp_tgt;
  logic                   carry_raw;
  logic [FETCH_WIDTH-1:0] chain_raw, straddle_raw_oh, complete_oh_raw, straddle_oh_raw, complete_oh, keep_raw, valid_raw;
  logic [15:0]            raw_low [FETCH_WIDTH];

  assign carry_raw = (RVC_ENABLE != 0) && lh_valid && (lh_pc == s1_pc[0]) && s1_v[0];
  assign carry     = base_eq && carry_raw;
  assign asm_pc    = s1_pc[0] - XLEN_BITS'(SLOT_BYTES);
  assign asm_word  = {s1_lo0, lh_data};   // carry => slot 0 valid => slot 0 is a Block A slot (a_len >= 1)

  predecode_lane u_asm (.pc(asm_pc), .inst(asm_word), .kind(asm_kind), .target(asm_tgt));

  always_comb begin
    chain_raw = carry_raw ? s1_sb : s1_sa;
    for (int i = 0; i < FETCH_WIDTH; i++) begin
      straddle_raw_oh[i] = (RVC_ENABLE != 0) && s1_last_oh[i] && s1_has_v && chain_raw[i] && !s1_rvc[i] && !s1_pf[i];
      complete_oh_raw[i] = straddle_raw_oh[i] && predict_dir[i] && s1_up_ok;
      straddle_oh_raw[i] = straddle_raw_oh[i] && !complete_oh_raw[i];
      complete_oh[i]     = base_eq && complete_oh_raw[i];
      raw_low[i]         = s1_inst[i][15:0];
      keep_raw[i]        = (RVC_ENABLE != 0) ? (s1_v[i] && (chain_raw[i] || (carry_raw && (i == 0)))) : s1_v[i];
      valid_raw[i]       = keep_raw[i] && !straddle_oh_raw[i];
      valid_o[i]         = base_eq && valid_raw[i];
      slot_pc_o[i]       = (i == 0 && carry) ? asm_pc : s1_pc[i];
      pd_pc_o[i]         = (i == 0 && carry) ? asm_pc : pd_pc[i];
    end
  end

  assign comp_pc   = s2_last_pc;
  assign comp_word = inst_e.pre_comp_word;
  assign comp_kind = decode_comp_kind(comp_word);
  assign comp_tgt  = calc_br_target(comp_pc, comp_word);

  always_comb begin
    for (int i = 0; i < FETCH_WIDTH; i++) begin
      logic [KIND_W-1:0]    k_raw, k_out;
      logic [XLEN_BITS-1:0] t_raw;
      if (i == 0 && carry_raw) begin
        k_raw = asm_kind;
        t_raw = asm_tgt;
      end else if (complete_oh_raw[i]) begin
        k_raw = comp_kind;
        t_raw = comp_tgt;
      end else begin
        k_raw = s1_kind[i];
        t_raw = s1_tgt[i];
      end
      if (i == 0 && carry) begin
        insts_o[i]  = asm_word;
        is_rvc_o[i] = 1'b0;
        k_out       = asm_kind;
      end else if (complete_oh[i]) begin
        insts_o[i]  = comp_word;
        is_rvc_o[i] = 1'b0;
        k_out       = comp_kind;
      end else begin
        insts_o[i]  = s1_inst[i];
        is_rvc_o[i] = (RVC_ENABLE != 0) && s1_rvc[i];
        k_out       = s1_kind[i];
      end
      // the checker sees the decode of the assembled word even on a fault (valid_o => !cut); the FTQ kind is the NOP's
      ptype_o[i]   = (base_eq && valid_raw[i]) ? ptype_of_kind(k_raw) : PREDECODE_NON_BRANCH;
      ptarget_o[i] = (base_eq && valid_raw[i]) ? t_raw : '0;
      kind_o[i]    = s1_pf[i] ? BR_NONCTL : k_out;
      // Explicit 1-bit flag for cross-page 2nd-halfword instruction page-fault (+2 in ROB stval)
      pf_hi_o[i] = s1_pf[i] && (i == 0) && carry;
      if (s1_pf[i]) insts_o[i] = 32'h00000013;
    end
    group_end_pc = (base_eq && s1_has_v) ? ((s1_last_oh[0] && carry_raw) ? s1_pc[0] : s1_last_pc_p2) : slot_pc_o[0];
  end

  assign straddle   = base_eq && (|straddle_oh_raw);
  assign seq_next_o = (base_eq && (|complete_oh_raw)) ? s2_last_pc_p4 : s2_seq;
  ttg_onehot_mux #(.N(FETCH_WIDTH), .W(16)) u_carry_low (.sel(straddle_oh_raw), .data(raw_low), .out(carry_low));

  logic unused_hf;
  assign unused_hf = ^{inst_e.is_straddle, inst_e.single_word, inst_e.tail_ok, inst_e.up16,
                       inst_e.pre_comp_kind, inst_e.half[FETCH_WIDTH-1:1]};

endmodule

`default_nettype wire
