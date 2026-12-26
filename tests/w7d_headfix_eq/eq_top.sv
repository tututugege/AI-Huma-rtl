// Wave 7 W7-D equivalence test:
//   - Directed corner-case matrix: 2 MiB boundary wrap (+/-1), 64B line wrap, canonical Sv39 & 64b wrap,
//     max negative/positive JAL imm21 (-1048576, +1048574, -2, +2, 0) & B-type imm13 (-4096, +4094, -2, +2, 0),
//     carry asm_tgt (base-2) & straddler comp_tgt at every slot 0..15, RVC + RV32 mixed streams, odd base[0]=1
//   - 200,000 random cycles driving real inst_fifo -> front_head_fix (new vs 0d3fc5e ref)
//     -> predecode_checker (new vs 0d3fc5e ref) + speculative pd_cut_valid check.
`default_nettype none

module eq_top;
  import ttg_cfg_pkg::*;
  import front_pkg::*;
  import bpu_pkg::*;

  logic clk = 1'b0;
  logic rst_n = 1'b0;
  always #5 clk = ~clk;

  // ---- inst_fifo -> head_q ----
  logic             f_refetch, f_rd_en, f_wr_en, f_full, f_empty;
  logic [2:0]       f_size;
  inst_fifo_entry_t f_wr_entry, f_rd_entry;

  inst_fifo u_fifo (
    .clk, .rst_n,
    .refetch  (f_refetch),
    .rd_en    (f_rd_en),
    .wr_en    (f_wr_en),
    .wr_entry (f_wr_entry),
    .rd_entry (f_rd_entry),
    .full     (f_full),
    .empty    (f_empty),
    .size     (f_size)
  );

  // ---- Shared inputs to DUT & REF ----
  logic [XLEN_BITS-1:0]   pd_base_pc, pd_next_pc, lh_pc;
  logic [FETCH_WIDTH-1:0] predict_dir;
  logic                   lh_valid;
  logic [15:0]            lh_data;

  // ---- DUT outputs ----
  logic [31:0]            d_insts [FETCH_WIDTH];
  logic [FETCH_WIDTH-1:0] d_valid, d_pf, d_pf_hi, d_rvc;
  logic [1:0]             d_ptype [FETCH_WIDTH];
  logic [KIND_W-1:0]      d_kind  [FETCH_WIDTH];
  logic [XLEN_BITS-1:0]   d_tgt   [FETCH_WIDTH], d_spc [FETCH_WIDTH], d_ppc [FETCH_WIDTH];
  logic                   d_carry, d_straddle;
  logic [15:0]            d_clow;
  logic [XLEN_BITS-1:0]   d_end, d_seq;

  logic [FETCH_WIDTH-1:0] d_dir_corr;
  logic [XLEN_BITS-1:0]   d_next_corr;
  logic                   d_flush;

  front_head_fix u_dut_hf (
    .inst_e       (f_rd_entry),
    .pd_base_pc   (pd_base_pc),
    .predict_dir  (predict_dir),
    .lh_valid     (lh_valid),
    .lh_pc        (lh_pc),
    .lh_data      (lh_data),
    .insts_o      (d_insts),
    .valid_o      (d_valid),
    .pf_o         (d_pf),
    .pf_hi_o      (d_pf_hi),
    .ptype_o      (d_ptype),
    .kind_o       (d_kind),
    .ptarget_o    (d_tgt),
    .is_rvc_o     (d_rvc),
    .slot_pc_o    (d_spc),
    .pd_pc_o      (d_ppc),
    .carry        (d_carry),
    .straddle     (d_straddle),
    .carry_low    (d_clow),
    .group_end_pc (d_end),
    .seq_next_o   (d_seq)
  );

  predecode_checker u_dut_chk (
    .predict_dir                          (predict_dir),
    .predict_next_fetch_address           (pd_next_pc),
    .predecode_type                       (d_ptype),
    .predecode_target_address             (d_tgt),
    .seq_next_pc                          (d_seq),
    .predict_dir_corrected                (d_dir_corr),
    .predict_next_fetch_address_corrected (d_next_corr),
    .predecode_flush_enable               (d_flush)
  );

  // ---- REF (0d3fc5e) outputs ----
  logic [31:0]            r_insts [FETCH_WIDTH];
  logic [FETCH_WIDTH-1:0] r_valid, r_pf, r_pf_hi, r_rvc;
  logic [1:0]             r_ptype [FETCH_WIDTH];
  logic [KIND_W-1:0]      r_kind  [FETCH_WIDTH];
  logic [XLEN_BITS-1:0]   r_tgt   [FETCH_WIDTH], r_spc [FETCH_WIDTH], r_ppc [FETCH_WIDTH];
  logic                   r_carry, r_straddle;
  logic [15:0]            r_clow;
  logic [XLEN_BITS-1:0]   r_end, r_seq;

  logic [FETCH_WIDTH-1:0] r_dir_corr;
  logic [XLEN_BITS-1:0]   r_next_corr;
  logic                   r_flush;

  front_head_fix_ref u_ref_hf (
    .inst_e       (f_rd_entry),
    .pd_base_pc   (pd_base_pc),
    .predict_dir  (predict_dir),
    .lh_valid     (lh_valid),
    .lh_pc        (lh_pc),
    .lh_data      (lh_data),
    .insts_o      (r_insts),
    .valid_o      (r_valid),
    .pf_o         (r_pf),
    .pf_hi_o      (r_pf_hi),
    .ptype_o      (r_ptype),
    .kind_o       (r_kind),
    .ptarget_o    (r_tgt),
    .is_rvc_o     (r_rvc),
    .slot_pc_o    (r_spc),
    .pd_pc_o      (r_ppc),
    .carry        (r_carry),
    .straddle     (r_straddle),
    .carry_low    (r_clow),
    .group_end_pc (r_end),
    .seq_next_o   (r_seq)
  );

  predecode_checker_ref u_ref_chk (
    .predict_dir                          (predict_dir),
    .predict_next_fetch_address           (pd_next_pc),
    .predecode_type                       (r_ptype),
    .predecode_target_address             (r_tgt),
    .seq_next_pc                          (r_seq),
    .predict_dir_corrected                (r_dir_corr),
    .predict_next_fetch_address_corrected (r_next_corr),
    .predecode_flush_enable               (r_flush)
  );

  // ---- Mirror front_pred_path speculative pd_cut_valid vs ref ----
  function automatic logic kind_is_taken(input logic [KIND_W-1:0] k, input logic pred);
    case (ptype_of_kind(k))
      PREDECODE_BRANCH: return pred;
      PREDECODE_JAL,
      PREDECODE_JALR:   return 1'b1;
      default:          return 1'b0;
    endcase
  endfunction

  logic [FETCH_WIDTH-1:0] d_cut_valid, r_cut_valid;
  always_comb begin
    logic                   b0, b1, b2, b3, l0, l1, l2, l3, beq, craw;
    logic                   asm_is_br, asm_is_j, comp_is_br, comp_is_j;
    logic [FETCH_WIDTH-1:0] va, vb, tka, tkb, tba, tbb, ca, cb, tk_ref;

    b0   = (f_rd_entry.base[15:0]  == pd_base_pc[15:0]);
    b1   = (f_rd_entry.base[31:16] == pd_base_pc[31:16]);
    b2   = (f_rd_entry.base[47:32] == pd_base_pc[47:32]);
    b3   = (f_rd_entry.base[63:48] == pd_base_pc[63:48]);
    beq  = (b0 && b1) && (b2 && b3);

    l0   = (lh_pc[15:0]  == f_rd_entry.base[15:0]);
    l1   = (lh_pc[31:16] == f_rd_entry.base[31:16]);
    l2   = (lh_pc[47:32] == f_rd_entry.base[47:32]);
    l3   = (lh_pc[63:48] == f_rd_entry.base[63:48]);
    craw = (RVC_ENABLE != 0) && lh_valid && f_rd_entry.valid[0] && ((l0 && l1) && (l2 && l3));

    asm_is_br  = (lh_data[6:0] == OPCODE_BRANCH);
    asm_is_j   = (lh_data[6:0] == OPCODE_JAL) || (lh_data[6:0] == OPCODE_JALR);
    comp_is_br = (f_rd_entry.pre_comp_word[6:0] == OPCODE_BRANCH);
    comp_is_j  = (f_rd_entry.pre_comp_word[6:0] == OPCODE_JAL) || (f_rd_entry.pre_comp_word[6:0] == OPCODE_JALR);

    for (int i = 0; i < FETCH_WIDTH; i++) begin
      logic str_base, comp_base, comp_a, comp_b, str_a, str_b;
      logic s1_tk, comp_tk, asm_tk;
      str_base  = (RVC_ENABLE != 0) && f_rd_entry.pre_last_oh[i] && f_rd_entry.valid[0] &&
                  !f_rd_entry.pre_rvc[i] && !f_rd_entry.pf[i];
      comp_base = str_base && predict_dir[i] && f_rd_entry.pre_up_ok;
      comp_a    = comp_base && f_rd_entry.pre_sa[i];
      comp_b    = comp_base && f_rd_entry.pre_sb[i];
      str_a     = str_base && f_rd_entry.pre_sa[i] && !comp_a;
      str_b     = str_base && f_rd_entry.pre_sb[i] && !comp_b;

      va[i]     = ((RVC_ENABLE != 0) ? (f_rd_entry.valid[i] && f_rd_entry.pre_sa[i]) : f_rd_entry.valid[i]) && !str_a;
      vb[i]     = ((RVC_ENABLE != 0) ? (f_rd_entry.valid[i] && (f_rd_entry.pre_sb[i] || (i == 0))) : f_rd_entry.valid[i]) && !str_b;

      s1_tk     = kind_is_taken(f_rd_entry.pre_kind[i], predict_dir[i]);
      comp_tk   = comp_is_j || (comp_is_br && predict_dir[i]);
      asm_tk    = asm_is_j  || (asm_is_br  && predict_dir[0]);

      tka[i]    = va[i] && (comp_a ? comp_tk : s1_tk);
      tkb[i]    = vb[i] && ((i == 0) ? asm_tk : (comp_b ? comp_tk : s1_tk));
    end
    tba = tka << 1; tba = tba | (tba << 1); tba = tba | (tba << 2); tba = tba | (tba << 4); tba = tba | (tba << 8);
    ca  = va & ~tba;
    tbb = tkb << 1; tbb = tbb | (tbb << 1); tbb = tbb | (tbb << 2); tbb = tbb | (tbb << 4); tbb = tbb | (tbb << 8);
    cb  = vb & ~tbb;
    d_cut_valid = beq ? (craw ? cb : ca) : '0;

    tk_ref = (r_valid & r_dir_corr) << 1;
    tk_ref = tk_ref | (tk_ref << 1);
    tk_ref = tk_ref | (tk_ref << 2);
    tk_ref = tk_ref | (tk_ref << 4);
    tk_ref = tk_ref | (tk_ref << 8);
    r_cut_valid = r_valid & ~tk_ref;
  end

  // ---- Instruction builders ----
  function automatic logic [31:0] mk_jal(input logic [4:0] rd, input logic signed [20:0] imm);
    logic [20:0] u;
    u = imm;
    return {u[20], u[10:1], u[11], u[19:12], rd, OPCODE_JAL};
  endfunction

  function automatic logic [31:0] mk_br(input logic [2:0] f3, input logic signed [12:0] imm);
    logic [12:0] u;
    u = imm;
    return {u[12], u[10:5], 5'd2, 5'd1, f3, u[4:1], u[11], OPCODE_BRANCH};
  endfunction

  function automatic logic [31:0] mk_jalr(input logic [4:0] rd, input logic [4:0] rs1, input logic [11:0] imm);
    return {imm, rs1, 3'd0, rd, OPCODE_JALR};
  endfunction

  // ---- RNG ----
  logic [63:0] rng = 64'h9e37_79b9_7f4a_7c15;
  function automatic logic [63:0] next_rng();
    logic [63:0] x;
    x = rng;
    x = x ^ (x << 13);
    x = x ^ (x >> 7);
    x = x ^ (x << 17);
    rng = x;
    return x;
  endfunction

  function automatic logic [63:0] pick_boundary_base(input logic [63:0] r);
    case (r[3:0])
      4'd0:  return 64'h0000_0000_0020_0000;
      4'd1:  return 64'h0000_0000_001f_fffe;
      4'd2:  return 64'h0000_0000_001f_ffe0;
      4'd3:  return 64'h0000_0000_001f_ffe2;
      4'd4:  return 64'hffff_ffe0_0020_0000;
      4'd5:  return 64'hffff_ffe0_001f_fffe;
      4'd6:  return 64'hffff_ffff_ffff_fffe;
      4'd7:  return 64'h0000_0000_0000_0000;
      4'd8:  return 64'h0000_003f_ffff_fffe;
      4'd9:  return 64'hffff_ffff_ffe0_0000;
      4'd10: return {r[63:21], 21'h1ffffe} - {59'd0, r[8:4], 1'b0};
      4'd11: return {r[63:21], 21'h000000} + {59'd0, r[8:4], 1'b0};
      4'd12: return { {25{r[38]}}, r[38:1], 1'b0 }; // canonical Sv39
      4'd13: return { {25{r[38]}}, r[38:21], 21'h1fffc0 | {15'd0, r[9:5], 1'b0} };
      4'd14: return { r[63:1], 1'b1 }; // odd PC corner
      default: return { r[63:1], 1'b0 };
    endcase
  endfunction

  int unsigned dir_checks = 0, rand_checks = 0;
  int unsigned cov_carry = 0, cov_straddle = 0, cov_complete = 0, cov_flush = 0;
  int unsigned cov_wrap_p1 = 0, cov_wrap_m1 = 0, cov_base_neq = 0, cov_pf_hi = 0;

  task automatic check_now(input string ctx, input int id);
    if (d_valid !== r_valid || d_pf !== r_pf || d_pf_hi !== r_pf_hi || d_rvc !== r_rvc ||
        d_carry !== r_carry || d_straddle !== r_straddle || d_clow !== r_clow ||
        d_end !== r_end || d_seq !== r_seq ||
        d_dir_corr !== r_dir_corr || d_next_corr !== r_next_corr || d_flush !== r_flush ||
        d_cut_valid !== r_cut_valid) begin
      $display("FAIL [%s #%0d] scalar mismatch: base=%h pd_base=%h carry=%b/%b valid=%h/%h flush=%b/%b next=%h/%h cut=%h/%h",
               ctx, id, f_rd_entry.base, pd_base_pc, d_carry, r_carry, d_valid, r_valid,
               d_flush, r_flush, d_next_corr, r_next_corr, d_cut_valid, r_cut_valid);
      $fatal(1, "scalar mismatch");
    end
    for (int i = 0; i < FETCH_WIDTH; i++) begin
      if (d_insts[i] !== r_insts[i] || d_ptype[i] !== r_ptype[i] || d_kind[i] !== r_kind[i] ||
          d_tgt[i] !== r_tgt[i] || d_spc[i] !== r_spc[i] || d_ppc[i] !== r_ppc[i]) begin
        $display("FAIL [%s #%0d] lane %0d mismatch: base=%h carry=%b inst=%h/%h ptype=%0d/%0d kind=%0d/%0d tgt=%h/%h spc=%h/%h ppc=%h/%h",
                 ctx, id, i, f_rd_entry.base, d_carry, d_insts[i], r_insts[i],
                 d_ptype[i], r_ptype[i], d_kind[i], r_kind[i],
                 d_tgt[i], r_tgt[i], d_spc[i], r_spc[i], d_ppc[i], r_ppc[i]);
        $fatal(1, "lane mismatch");
      end
      if (d_valid[i] && (d_ptype[i] == PREDECODE_JAL || d_ptype[i] == PREDECODE_BRANCH)) begin
        if (d_tgt[i][XLEN_BITS-1:21] == f_rd_entry.base[XLEN_BITS-1:21] + 43'd1) cov_wrap_p1++;
        if (d_tgt[i][XLEN_BITS-1:21] == f_rd_entry.base[XLEN_BITS-1:21] - 43'd1) cov_wrap_m1++;
      end
    end
    if (d_carry)    cov_carry++;
    if (d_straddle) cov_straddle++;
    if (d_seq !== {f_rd_entry.pre_seq_carry ? (f_rd_entry.base[XLEN_BITS-1:6] + (XLEN_BITS - 6)'(1)) : f_rd_entry.base[XLEN_BITS-1:6], f_rd_entry.pre_seq_lo}) cov_complete++;
    if (d_flush)    cov_flush++;
    if (f_rd_entry.base !== pd_base_pc) cov_base_neq++;
    if (|d_pf_hi)   cov_pf_hi++;
  endtask

  task automatic push_and_eval(
    input inst_fifo_entry_t e,
    input logic [XLEN_BITS-1:0] pbase,
    input logic [XLEN_BITS-1:0] pnext,
    input logic [FETCH_WIDTH-1:0] pdir,
    input logic lv,
    input logic [XLEN_BITS-1:0] lpc,
    input logic [15:0] ldat,
    input string ctx,
    input int id
  );
    // Flush queue & push single entry -> lands directly in head_q on next posedge
    f_refetch  = 1'b1;
    f_wr_en    = 1'b1;
    f_rd_en    = 1'b0;
    f_wr_entry = e;
    @(posedge clk);
    #1;
    f_refetch   = 1'b0;
    f_wr_en     = 1'b0;
    pd_base_pc  = pbase;
    pd_next_pc  = pnext;
    predict_dir = pdir;
    lh_valid    = lv;
    lh_pc       = lpc;
    lh_data     = ldat;
    #1;
    check_now(ctx, id);
  endtask

  initial begin
    logic [63:0] bases [10];
    logic signed [20:0] jal_imms [6];
    logic signed [12:0] br_imms  [5];

    bases[0] = 64'h0000_0000_0020_0000; // exact 2 MiB
    bases[1] = 64'h0000_0000_001f_fffe; // 2 MiB - 2
    bases[2] = 64'h0000_0000_001f_ffe0; // 2 MiB - 32 (slot 15 = 2 MiB - 2)
    bases[3] = 64'h0000_0000_001f_ffe2; // 2 MiB - 30 (slot 15 = 2 MiB!)
    bases[4] = 64'hffff_ffe0_0020_0000; // canonical Sv39 2 MiB
    bases[5] = 64'hffff_ffe0_001f_fffe; // canonical Sv39 2 MiB - 2
    bases[6] = 64'hffff_ffff_ffff_fffe; // 64b top wrap
    bases[7] = 64'h0000_0000_0000_0000; // 64b zero wrap
    bases[8] = 64'h0000_003f_ffff_fffe; // Sv39 user top
    bases[9] = 64'h0000_0000_001f_ffff; // odd misaligned PC

    jal_imms[0] = -21'sd1048576; // min JAL (-1 MiB)
    jal_imms[1] =  21'sd1048574; // max JAL (+1 MiB - 2)
    jal_imms[2] = -21'sd2;
    jal_imms[3] =  21'sd2;
    jal_imms[4] =  21'sd0;
    jal_imms[5] = -21'sd32;

    br_imms[0]  = -13'sd4096;    // min B-type
    br_imms[1]  =  13'sd4094;    // max B-type
    br_imms[2]  = -13'sd2;
    br_imms[3]  =  13'sd2;
    br_imms[4]  =  13'sd0;

    f_refetch   = 1'b0;
    f_rd_en     = 1'b0;
    f_wr_en     = 1'b0;
    f_wr_entry  = '0;
    pd_base_pc  = '0;
    pd_next_pc  = '0;
    predict_dir = '0;
    lh_valid    = 1'b0;
    lh_pc       = '0;
    lh_data     = 16'd0;

    repeat (3) @(posedge clk);
    rst_n = 1'b1;
    @(posedge clk);

    // ---- 1) Directed corner-case matrix: 2 MiB wrap, max +/- imm21/imm13, asm_tgt, comp_tgt, RVC/RV32 ----
    for (int bi = 0; bi < 10; bi++) begin
      // 1a) JAL on every even slot + asm_word carry + comp_word straddle completion
      for (int ji = 0; ji < 6; ji++) begin
        logic [31:0] jw;
        inst_fifo_entry_t e;
        jw = mk_jal((ji[0]) ? 5'd1 : 5'd0, jal_imms[ji]);

        // All 32b JALs across slots 0,2,4,...,14, plus straddler at slot 15
        e = '0;
        e.base    = bases[bi];
        e.valid   = 16'hffff;
        e.tail_ok = 1'b1;
        e.up16    = jw[31:16];
        for (int s = 0; s < 14; s += 2) begin
          e.half[s]   = jw[15:0];
          e.half[s+1] = jw[31:16];
        end
        e.half[14] = 16'h0001; // C.NOP (RVC) so slot 15 starts a 32b straddler!
        e.half[15] = jw[15:0]; // low half of comp_word at slot 15!

        // Test carry=0, complete at slot 15
        push_and_eval(e, bases[bi], bases[bi] + 64'd32, 16'h8000, 1'b0, 64'd0, 16'd0, "dir_jal_comp", dir_checks);
        dir_checks++;

        // Test carry=1 with asm_word = jw (base - 2)
        e.half[0] = jw[31:16]; // high half of asm_word
        push_and_eval(e, bases[bi], bases[bi] - 64'd2 + {{43{jal_imms[ji][20]}}, jal_imms[ji]},
                      16'hffff, 1'b1, bases[bi], jw[15:0], "dir_jal_asm", dir_checks);
        dir_checks++;

        // Test exact target match (no flush) & hi-bit-only mismatch (flush)
        push_and_eval(e, bases[bi], (bases[bi] - 64'd2 + {{43{jal_imms[ji][20]}}, jal_imms[ji]}) ^ 64'h0000_0000_0020_0000,
                      16'h0001, 1'b1, bases[bi], jw[15:0], "dir_jal_himis", dir_checks);
        dir_checks++;
      end

      // 1b) B-type max +/- imm13 at every last valid slot 0..15 (tests last_idx 0..15 for comp_tgt & s1_tgt)
      for (int li = 0; li < 16; li++) begin
        logic [31:0] bw;
        inst_fifo_entry_t e;
        bw = mk_br(3'd0, br_imms[li % 5]);
        e = '0;
        e.base    = bases[bi];
        e.valid   = (16'hffff >> (15 - li));
        e.tail_ok = 1'b1;
        e.up16    = bw[31:16];
        for (int s = 0; s < li; s++) e.half[s] = 16'h0001; // C.NOP so slot li is always start!
        e.half[li] = bw[15:0];
        push_and_eval(e, bases[bi], bases[bi] + 64'(2 * li) + {{51{br_imms[li % 5][12]}}, br_imms[li % 5]},
                      (16'd1 << li), 1'b0, 64'd0, 16'd0, "dir_br_comp_li", dir_checks);
        dir_checks++;
      end
    end

    // ---- 2) 200,000 random cycles (RVC + RV32, JAL/B/JALR, carry, straddle, complete, pf, boundary bases) ----
    for (int iter = 0; iter < 200000; iter++) begin
      logic [63:0] r0, r1, r2, r3, base, pbase, pnext, lpc;
      logic [15:0] pdir, ldat;
      logic        lv;
      int          nval;
      inst_fifo_entry_t e;

      r0 = next_rng();
      r1 = next_rng();
      r2 = next_rng();
      r3 = next_rng();

      base = pick_boundary_base(r0);
      nval = (r1[4:0] == 5'd0) ? 0 : ((r1[3:0] == 4'd0) ? 16 : (int'(r1[3:0]) + 1));

      e = '0;
      e.base        = base;
      e.is_straddle = r1[5];
      e.single_word = (r1[7:6] == 2'b11);
      e.tail_ok     = r1[8];
      e.valid       = (nval == 0) ? 16'd0 : (16'hffff >> (16 - nval));
      e.pf          = (r1[11:9] == 3'b111) ? (e.valid & r2[15:0]) : 16'd0;
      e.up16        = r2[31:16];

      for (int s = 0; s < FETCH_WIDTH; s++) begin
        logic [63:0] rs;
        rs = next_rng();
        case (rs[2:0])
          3'd0: e.half[s] = {rs[15:7], OPCODE_JAL};                                  // 32b JAL lo
          3'd1: e.half[s] = {rs[15:7], OPCODE_BRANCH};                               // 32b BRANCH lo
          3'd2: e.half[s] = {rs[15:12], (rs[16] ? 5'd0 : 5'd1), OPCODE_JALR};        // 32b JALR lo
          3'd3: e.half[s] = {3'd5, rs[12:2], 2'b01};                                 // C.J
          3'd4: e.half[s] = {3'd6, rs[12:2], 2'b01};                                 // C.BEQZ
          3'd5: e.half[s] = {3'd4, rs[12], 5'd1, 5'd0, 2'b10};                       // C.JR ra / C.JALR ra
          3'd6: e.half[s] = {rs[15:2], 2'b11};                                       // other 32b lo/hi
          default: e.half[s] = rs[15:0];                                             // arbitrary RVC/hi
        endcase
      end

      // Skewed pd_base_pc (85% equal, 15% mismatch), carry (40% hit), pd_next_pc (match / off-by-lo / off-by-hi)
      pbase = (r1[15:12] < 4'd2) ? (base ^ (64'd1 << r1[21:16])) : base;
      lv    = r1[22];
      lpc   = (r1[24:23] != 2'b00) ? base : (base ^ (64'd1 << r1[30:25]));
      case (r3[2:0])
        3'd0: ldat = {r3[15:7], OPCODE_JAL};
        3'd1: ldat = {r3[15:7], OPCODE_BRANCH};
        3'd2: ldat = {r3[15:12], 5'd0, OPCODE_JALR};
        default: ldat = r3[15:0];
      endcase
      pdir  = r2[47:32];

      // Push & evaluate with a first pnext, then also test exact target match on same head_q
      pnext = (r3[17:16] == 2'd0) ? (base + {43'd0, r3[38:18]})
            : (r3[17:16] == 2'd1) ? {base[63:21] + 43'd1, r3[38:18]}
            : (r3[17:16] == 2'd2) ? {base[63:21] - 43'd1, r3[38:18]}
            : r3;

      push_and_eval(e, pbase, pnext, pdir, lv, lpc, ldat, "rand", iter);
      rand_checks++;

      // On every 4th cycle, also re-check with pd_next_pc == exact r_next_corr (tests flush==0 exact boundary!)
      if (iter[1:0] == 2'b00) begin
        pd_next_pc = r_next_corr;
        #1;
        check_now("rand_eq_next", iter);
        // Flip a single high bit (>=21) to test hi43_neq!
        pd_next_pc = r_next_corr ^ (64'd1 << (21 + (iter % 43)));
        #1;
        check_now("rand_hi_flip", iter);
      end
    end

    $display("W7D_HEADFIX_EQ PASS: dir=%0d rand=%0d (carry=%0d straddle=%0d comp=%0d flush=%0d wrap+1=%0d wrap-1=%0d base_neq=%0d pf_hi=%0d)",
             dir_checks, rand_checks, cov_carry, cov_straddle, cov_complete, cov_flush,
             cov_wrap_p1, cov_wrap_m1, cov_base_neq, cov_pf_hi);
    $finish;
  end
endmodule

`default_nettype wire
