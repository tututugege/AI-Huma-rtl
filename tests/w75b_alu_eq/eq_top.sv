// W7.5-B Combinational + Sequential Equivalence Test:
//   1. alu_decode_fn + alu + alu_shift + alu_bitcnt over NOPS (>=200k) random + directed corner vectors
//      covering ALL RV64I (+ *W) + Zba + Zbb + Zbs + Zicond + WFI + non-ADD ops.
//   2. exu_ctrl_slot + exu_ctrl_csr_req + exu_ctrl_fu_in + exu_ctrl_fu_view + exu_ctrl_port_arb + exu_ctrl_wb_prf
//      over NCYC (20k) cycles checking fu_en, fu_occ, and INT lane exe2prf[0..5].result exactness under
//      ALU / MUL / DIV / I2F / BRU / CSR / flush / mispred / idle-slot transitions.
`default_nettype none

module eq_top #(
  parameter int NOPS = 250000,
  parameter int NCYC = 20000
);
  import ttg_cfg_pkg::*;
  import dis_pkg::*;
  import exu_fu_pkg::*;
  import exu_ctrl_pkg::*;
  import fp_pkg::*;

  // =========================================================================
  // Part 1: Combinational ALU + Decoder + Bitcnt + Shifter Equivalence
  // =========================================================================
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

  // =========================================================================
  // Part 2: Sequential exu_ctrl_slot + exu_ctrl_wb_prf Equivalence
  // =========================================================================
  logic                     clk, rst_n;
  logic                     c_flush, c_mispred;
  logic [ROB_IDX_WIDTH-1:0] c_kill_rob_idx;
  logic                     c_kill_rob_flag;
  logic [ISSUE_WIDTH-1:0]   c_iss_valid;
  xc_inst_t                 c_iss_inst [ISSUE_WIDTH];
  logic [CSR_IDX_WIDTH-1:0] c_iss_csr_idx;
  logic [N_FU-1:0]          c_fu_en, c_fu_occ;
  xc_inst_t                 c_fu_inst [N_FU];
  alu_ctl_t                 c_alu_ctl [ALU_NUM];
  logic [CSR_IDX_WIDTH-1:0] c_csr_idx;

  logic [XLEN_BITS-1:0]     c_alu_res [ALU_NUM];
  logic [XLEN_BITS-1:0]     c_agu_res [LSU_AGU_COUNT];
  logic [XLEN_BITS-1:0]     c_sdu_res [LSU_SDU_COUNT];
  logic [XLEN_BITS-1:0]     c_bru_diag [BRU_NUM];
  logic [XLEN_BITS-1:0]     c_bru_res [BRU_NUM];
  logic                     c_bru_mispred [BRU_NUM];
  logic                     c_bru_taken [BRU_NUM];
  logic [N_MC-1:0]          c_mc_complete;
  logic [XLEN_BITS-1:0]     c_mc_res [N_MC];
  logic [PRF_IDX_WIDTH-1:0] c_mc_dest_preg [N_MC];
  logic [N_MC-1:0]          c_mc_dest_en;
  logic [ROB_IDX_WIDTH-1:0] c_mc_rob_idx [N_MC];
  logic [N_MC-1:0]          c_mc_rob_flag;
  logic [N_FPU-1:0]         c_fp_complete;
  logic [XLEN_BITS-1:0]     c_fp_res [N_FPU];
  logic [FW-1:0]            c_fp_fres [N_FPU];
  logic [FFLAGS_W-1:0]      c_fp_fflags [N_FPU];
  logic [N_FPU-1:0]         c_fp_illegal;
  logic [PRF_IDX_WIDTH-1:0] c_fp_dest_preg [N_FPU];
  logic [N_FPU-1:0]         c_fp_dest_en;
  logic [ROB_IDX_WIDTH-1:0] c_fp_rob_idx [N_FPU];
  logic [N_FPU-1:0]         c_fp_rob_flag;
  logic [XLEN_BITS-1:0]     c_csr_rdata;
  xc_lsu_wb_t               c_ld_wb [LSU_LOAD_WB_WIDTH];

  xc_fu_res_t               c_fu_res [N_FU];
  xc_done_t                 c_fu_done [N_FU];
  logic [ISSUE_WIDTH-1:0]   c_win_valid;
  logic [ALU_NUM-1:0]       c_win_is_csr;
  xc_done_t                 c_win [ISSUE_WIDTH];
  logic                     c_csr_we, c_csr_re, c_csr_re_occ;
  logic [CSR_IDX_WIDTH-1:0] c_csr_out_idx;
  logic [XLEN_BITS-1:0]     c_csr_wdata;
  logic [1:0]               c_csr_wcmd;
  xc_prf_wb_t               c_wb [WB_LANES];

  exu_ctrl_slot u_slot (
    .clk(clk), .rst_n(rst_n),
    .flush(c_flush), .mispred(c_mispred),
    .kill_rob_idx(c_kill_rob_idx), .kill_rob_flag(c_kill_rob_flag),
    .iss_valid(c_iss_valid), .iss_inst(c_iss_inst), .iss_csr_idx(c_iss_csr_idx),
    .fu_en(c_fu_en), .fu_occ(c_fu_occ), .fu_inst(c_fu_inst), .alu_ctl(c_alu_ctl), .csr_idx(c_csr_idx)
  );
  exu_ctrl_fu_in u_fu_in (
    .fu_alu_result(c_alu_res), .fu_agu_result(c_agu_res), .fu_sdu_result(c_sdu_res),
    .fu_bru_diag_val(c_bru_diag), .fu_bru_result(c_bru_res), .fu_bru_mispred(c_bru_mispred),
    .fu_bru_br_taken(c_bru_taken),
    .fu_mc_complete(c_mc_complete), .fu_mc_result(c_mc_res), .fu_mc_dest_preg(c_mc_dest_preg),
    .fu_mc_dest_en(c_mc_dest_en), .fu_mc_rob_idx(c_mc_rob_idx), .fu_mc_rob_flag(c_mc_rob_flag),
    .fu_fp_complete(c_fp_complete), .fu_fp_result(c_fp_res), .fu_fp_fresult(c_fp_fres),
    .fu_fp_fflags(c_fp_fflags), .fu_fp_illegal(c_fp_illegal), .fu_fp_dest_preg(c_fp_dest_preg),
    .fu_fp_dest_en(c_fp_dest_en), .fu_fp_rob_idx(c_fp_rob_idx), .fu_fp_rob_flag(c_fp_rob_flag),
    .fu_res(c_fu_res)
  );
  exu_ctrl_fu_view u_view (.fu_en(c_fu_en), .fu_inst(c_fu_inst), .fu_res(c_fu_res), .fu_done(c_fu_done));
  exu_ctrl_port_arb u_arb (.fu_done(c_fu_done), .win_valid(c_win_valid), .win(c_win), .win_is_csr(c_win_is_csr));
  exu_ctrl_csr_req u_csr (
    .csr_en(c_fu_en[CSR_FU]), .func3(c_fu_inst[CSR_FU].func3), .imm(c_fu_inst[CSR_FU].imm),
    .dest_preg(c_fu_inst[CSR_FU].dest_preg), .src2_is_imm(c_fu_inst[CSR_FU].src2_is_imm),
    .src1_rdata(c_fu_inst[CSR_FU].src1_rdata), .csr_idx(c_csr_idx),
    .we(c_csr_we), .re(c_csr_re), .re_occ(c_csr_re_occ),
    .idx(c_csr_out_idx), .wdata(c_csr_wdata), .wcmd(c_csr_wcmd)
  );
  exu_ctrl_wb_prf u_wb_prf (
    .win_valid(c_win_valid), .win(c_win),
    .csr_re_occ(c_csr_re_occ), .csr_rdata(c_csr_rdata),
    .fu_occ(c_fu_occ), .fu_res(c_fu_res), .fu_alu_result(c_alu_res),
    .ld_wb(c_ld_wb), .wb(c_wb)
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
    case (idx % 20)
      0:  return 64'h0;
      1:  return 64'h1;
      2:  return 64'hFFFFFFFFFFFFFFFF;
      3:  return 64'h8000000000000000;
      4:  return 64'h7FFFFFFFFFFFFFFF;
      5:  return 64'h0000000080000000;
      6:  return 64'h000000007FFFFFFF;
      7:  return 64'h0000000100000000;
      8:  return 64'h00000000FFFFFFFF;
      9:  return 64'hFFFFFFFF00000000;
      10: return 64'hFFFFFFFF80000000;
      11: return 64'h0000000000008000;
      12: return 64'h0000000000000080;
      13: return 64'd1 << (idx[5:0]);
      14: return ~(64'd1 << (idx[5:0]));
      default: return next_rand();
    endcase
  endfunction

  int unsigned err_cnt, vec_cnt, cyc_cnt;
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
    logic [7:0] sel_all;
    int         pop_all, pop_shlo, pop_shhi;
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

    sel_all  = {ctl.non_add_sel, ctl.add};
    pop_all  = $countones(sel_all);
    pop_shlo = $countones(ctl.add_sh_lo);
    pop_shhi = $countones(ctl.add_sh_hi);

    if (pop_all > 1 || (v_op == UOP_ADD && pop_all != 1) || pop_shlo != 1 || pop_shhi > 1
        || (ctl.add_hi !== (ctl.add && !ctl.w_res))
        || (ctl.add_w  !== (ctl.add &&  ctl.w_res))) begin
      $display("FAIL [PREDEC] %s vec=%0d sel=%b shlo=%b shhi=%b add_hi=%0b add_w=%0b w=%0b",
               name, vec_cnt, sel_all, ctl.add_sh_lo, ctl.add_sh_hi, ctl.add_hi, ctl.add_w, v_word);
      err_cnt++;
      if (err_cnt >= 10) $fatal(1, "Too many errors");
    end

    if (dut_res !== exp) begin
      $display("FAIL [ALU] %s vec=%0d opa=0x%016h opb=0x%016h got=0x%016h exp=0x%016h",
               name, vec_cnt, v_a, v_b, dut_res, exp);
      err_cnt++;
      if (err_cnt >= 10) $fatal(1, "Too many errors");
    end
  endtask

  // Golden slot reference model for Part 2
  logic [ISSUE_WIDTH-1:0] ref_valid_q;
  xc_inst_t               ref_slot_q [ISSUE_WIDTH];
  localparam logic [31:0] REF_ALU_OPS = 32'(xc_kind_mask(XC_K_ALU));

  initial begin
    logic [63:0] a, b;
    logic [5:0]  sh6;
    logic [4:0]  sh5;
    int          kind;

    rng_s   = 64'hF75B_2026_1225_A10B;
    err_cnt = 0;
    vec_cnt = 0;
    cyc_cnt = 0;

    // Initialize sequential inputs
    clk             = 1'b0;
    rst_n           = 1'b0;
    c_flush         = 1'b0;
    c_mispred       = 1'b0;
    c_kill_rob_idx  = '0;
    c_kill_rob_flag = 1'b0;
    c_iss_valid     = '0;
    c_iss_csr_idx   = '0;
    c_csr_rdata     = '0;
    c_mc_complete   = '0;
    c_mc_dest_en    = '0;
    c_mc_rob_flag   = '0;
    c_fp_complete   = '0;
    c_fp_illegal    = '0;
    c_fp_dest_en    = '0;
    c_fp_rob_flag   = '0;
    for (int i = 0; i < ISSUE_WIDTH; i++)       c_iss_inst[i]     = '0;
    for (int i = 0; i < ALU_NUM; i++)           c_alu_res[i]      = '0;
    for (int i = 0; i < LSU_AGU_COUNT; i++)     c_agu_res[i]      = '0;
    for (int i = 0; i < LSU_SDU_COUNT; i++)     c_sdu_res[i]      = '0;
    for (int i = 0; i < BRU_NUM; i++) begin
      c_bru_diag[i] = '0; c_bru_res[i] = '0; c_bru_mispred[i] = 1'b0; c_bru_taken[i] = 1'b0;
    end
    for (int i = 0; i < N_MC; i++) begin
      c_mc_res[i] = '0; c_mc_dest_preg[i] = '0; c_mc_rob_idx[i] = '0;
    end
    for (int i = 0; i < N_FPU; i++) begin
      c_fp_res[i] = '0; c_fp_fres[i] = '0; c_fp_fflags[i] = '0; c_fp_dest_preg[i] = '0; c_fp_rob_idx[i] = '0;
    end
    for (int i = 0; i < LSU_LOAD_WB_WIDTH; i++) c_ld_wb[i] = '0;

    // -----------------------------------------------------------------------
    // Part 1: Combinational ALU Equivalence (64 distinct instruction forms)
    // -----------------------------------------------------------------------
    for (int i = 0; i < NOPS; i++) begin
      a = pick_operand(i);
      case (i % 9)
        0: b = a;
        1: b = a + 64'd1;
        2: b = a - 64'd1;
        3: b = ~a;
        default: b = pick_operand(i + 7);
      endcase
      sh6  = b[5:0];
      sh5  = b[4:0];
      kind = i % 64;

      case (kind)
        // RV64I base
        0:  check_vec("add",       UOP_ADD, 3'd0, 7'h00, 1'b0, 1'b0, 5'd0,  a, b, a + b);
        1:  check_vec("sub",       UOP_ADD, 3'd0, 7'h20, 1'b0, 1'b0, 5'd0,  a, b, a - b);
        2:  check_vec("addi",      UOP_ADD, 3'd0, 7'h00, 1'b1, 1'b0, 5'd0,  a, b, a + b);
        3:  check_vec("sll",       UOP_ADD, 3'd1, 7'h00, 1'b0, 1'b0, 5'd0,  a, b, a << sh6);
        4:  check_vec("slli",      UOP_ADD, 3'd1, {6'h00, sh6[5]}, 1'b1, 1'b0, sh5, a, b, a << sh6);
        5:  check_vec("slt",       UOP_ADD, 3'd2, 7'h00, 1'b0, 1'b0, 5'd0,  a, b, ($signed(a) < $signed(b)) ? 64'd1 : 64'd0);
        6:  check_vec("slti",      UOP_ADD, 3'd2, 7'h00, 1'b1, 1'b0, 5'd0,  a, b, ($signed(a) < $signed(b)) ? 64'd1 : 64'd0);
        7:  check_vec("sltu",      UOP_ADD, 3'd3, 7'h00, 1'b0, 1'b0, 5'd0,  a, b, (a < b) ? 64'd1 : 64'd0);
        8:  check_vec("sltiu",     UOP_ADD, 3'd3, 7'h00, 1'b1, 1'b0, 5'd0,  a, b, (a < b) ? 64'd1 : 64'd0);
        9:  check_vec("xor",       UOP_ADD, 3'd4, 7'h00, 1'b0, 1'b0, 5'd0,  a, b, a ^ b);
        10: check_vec("srl",       UOP_ADD, 3'd5, 7'h00, 1'b0, 1'b0, 5'd0,  a, b, a >> sh6);
        11: check_vec("sra",       UOP_ADD, 3'd5, 7'h20, 1'b0, 1'b0, 5'd0,  a, b, 64'($signed(a) >>> sh6));
        12: check_vec("srli",      UOP_ADD, 3'd5, {6'h00, sh6[5]}, 1'b1, 1'b0, sh5, a, b, a >> sh6);
        13: check_vec("srai",      UOP_ADD, 3'd5, {6'h10, sh6[5]}, 1'b1, 1'b0, sh5, a, b, 64'($signed(a) >>> sh6));
        14: check_vec("or",        UOP_ADD, 3'd6, 7'h00, 1'b0, 1'b0, 5'd0,  a, b, a | b);
        15: check_vec("and",       UOP_ADD, 3'd7, 7'h00, 1'b0, 1'b0, 5'd0,  a, b, a & b);
        // RV64I *W
        16: check_vec("addw",      UOP_ADD, 3'd0, 7'h00, 1'b0, 1'b1, 5'd0,  a, b, sext32(a[31:0] + b[31:0]));
        17: check_vec("addiw",     UOP_ADD, 3'd0, 7'h00, 1'b1, 1'b1, 5'd0,  a, b, sext32(a[31:0] + b[31:0]));
        18: check_vec("subw",      UOP_ADD, 3'd0, 7'h20, 1'b0, 1'b1, 5'd0,  a, b, sext32(a[31:0] - b[31:0]));
        19: check_vec("sllw",      UOP_ADD, 3'd1, 7'h00, 1'b0, 1'b1, 5'd0,  a, b, sext32(a[31:0] << sh5));
        20: check_vec("slliw",     UOP_ADD, 3'd1, 7'h00, 1'b1, 1'b1, sh5,   a, b, sext32(a[31:0] << sh5));
        21: check_vec("srlw",      UOP_ADD, 3'd5, 7'h00, 1'b0, 1'b1, 5'd0,  a, b, sext32(a[31:0] >> sh5));
        22: check_vec("srliw",     UOP_ADD, 3'd5, 7'h00, 1'b1, 1'b1, sh5,   a, b, sext32(a[31:0] >> sh5));
        23: check_vec("sraw",      UOP_ADD, 3'd5, 7'h20, 1'b0, 1'b1, 5'd0,  a, b, sext32(32'($signed(a[31:0]) >>> sh5)));
        24: check_vec("sraiw",     UOP_ADD, 3'd5, 7'h20, 1'b1, 1'b1, sh5,   a, b, sext32(32'($signed(a[31:0]) >>> sh5)));
        // Zba (including all .uw forms)
        25: check_vec("sh1add",    UOP_ADD, 3'd2, 7'h10, 1'b0, 1'b0, 5'd0,  a, b, (a << 1) + b);
        26: check_vec("sh2add",    UOP_ADD, 3'd4, 7'h10, 1'b0, 1'b0, 5'd0,  a, b, (a << 2) + b);
        27: check_vec("sh3add",    UOP_ADD, 3'd6, 7'h10, 1'b0, 1'b0, 5'd0,  a, b, (a << 3) + b);
        28: check_vec("add.uw",    UOP_ADD, 3'd0, 7'h04, 1'b0, 1'b1, 5'd0,  a, b, {32'd0, a[31:0]} + b);
        29: check_vec("sh1add.uw", UOP_ADD, 3'd2, 7'h10, 1'b0, 1'b1, 5'd0,  a, b, ({32'd0, a[31:0]} << 1) + b);
        30: check_vec("sh2add.uw", UOP_ADD, 3'd4, 7'h10, 1'b0, 1'b1, 5'd0,  a, b, ({32'd0, a[31:0]} << 2) + b);
        31: check_vec("sh3add.uw", UOP_ADD, 3'd6, 7'h10, 1'b0, 1'b1, 5'd0,  a, b, ({32'd0, a[31:0]} << 3) + b);
        32: check_vec("slli.uw",   UOP_ADD, 3'd1, {6'h02, sh6[5]}, 1'b1, 1'b1, sh5, a, b, {32'd0, a[31:0]} << sh6);
        // Zbb
        33: check_vec("andn",      UOP_ADD, 3'd7, 7'h20, 1'b0, 1'b0, 5'd0,  a, b, a & ~b);
        34: check_vec("orn",       UOP_ADD, 3'd6, 7'h20, 1'b0, 1'b0, 5'd0,  a, b, a | ~b);
        35: check_vec("xnor",      UOP_ADD, 3'd4, 7'h20, 1'b0, 1'b0, 5'd0,  a, b, ~(a ^ b));
        36: check_vec("min",       UOP_ADD, 3'd4, 7'h05, 1'b0, 1'b0, 5'd0,  a, b, ($signed(a) < $signed(b)) ? a : b);
        37: check_vec("minu",      UOP_ADD, 3'd5, 7'h05, 1'b0, 1'b0, 5'd0,  a, b, (a < b) ? a : b);
        38: check_vec("max",       UOP_ADD, 3'd6, 7'h05, 1'b0, 1'b0, 5'd0,  a, b, ($signed(a) > $signed(b)) ? a : b);
        39: check_vec("maxu",      UOP_ADD, 3'd7, 7'h05, 1'b0, 1'b0, 5'd0,  a, b, (a > b) ? a : b);
        40: check_vec("rol",       UOP_ADD, 3'd1, 7'h30, 1'b0, 1'b0, 5'd0,  a, b, ref_rol64(a, sh6));
        41: check_vec("ror",       UOP_ADD, 3'd5, 7'h30, 1'b0, 1'b0, 5'd0,  a, b, ref_ror64(a, sh6));
        42: check_vec("rori",      UOP_ADD, 3'd5, {6'h18, sh6[5]}, 1'b1, 1'b0, sh5, a, b, ref_ror64(a, sh6));
        43: check_vec("rolw",      UOP_ADD, 3'd1, 7'h30, 1'b0, 1'b1, 5'd0,  a, b, ref_rol32(a[31:0], sh5));
        44: check_vec("rorw",      UOP_ADD, 3'd5, 7'h30, 1'b0, 1'b1, 5'd0,  a, b, ref_ror32(a[31:0], sh5));
        45: check_vec("clz",       UOP_ADD, 3'd1, 7'h30, 1'b1, 1'b0, 5'd0,  a, b, ref_clz(a, 1'b0));
        46: check_vec("clzw",      UOP_ADD, 3'd1, 7'h30, 1'b1, 1'b1, 5'd0,  a, b, ref_clz(a, 1'b1));
        47: check_vec("ctz",       UOP_ADD, 3'd1, 7'h30, 1'b1, 1'b0, 5'd1,  a, b, ref_ctz(a, 1'b0));
        48: check_vec("ctzw",      UOP_ADD, 3'd1, 7'h30, 1'b1, 1'b1, 5'd1,  a, b, ref_ctz(a, 1'b1));
        49: check_vec("cpop",      UOP_ADD, 3'd1, 7'h30, 1'b1, 1'b0, 5'd2,  a, b, ref_cpop(a, 1'b0));
        50: check_vec("cpopw",     UOP_ADD, 3'd1, 7'h30, 1'b1, 1'b1, 5'd2,  a, b, ref_cpop(a, 1'b1));
        51: check_vec("sext.b",    UOP_ADD, 3'd1, 7'h30, 1'b1, 1'b0, 5'd4,  a, b, {{56{a[7]}}, a[7:0]});
        52: check_vec("sext.h",    UOP_ADD, 3'd1, 7'h30, 1'b1, 1'b0, 5'd5,  a, b, {{48{a[15]}}, a[15:0]});
        53: check_vec("rev8",      UOP_ADD, 3'd5, 7'h35, 1'b1, 1'b0, 5'd24, a, b, ref_rev8(a));
        54: check_vec("orc.b",     UOP_ADD, 3'd5, 7'h14, 1'b1, 1'b0, 5'd7,  a, b, ref_orcb(a));
        55: check_vec("pack",      UOP_ADD, 3'd4, 7'h04, 1'b0, 1'b0, 5'd0,  a, b, {b[31:0], a[31:0]});
        56: check_vec("packw",     UOP_ADD, 3'd4, 7'h04, 1'b0, 1'b1, 5'd0,  a, b, sext32({b[15:0], a[15:0]}));
        57: check_vec("packh",     UOP_ADD, 3'd7, 7'h04, 1'b0, 1'b0, 5'd0,  a, b, {48'd0, b[7:0], a[7:0]});
        // Zbs (reg + imm)
        58: check_vec("bclr",      UOP_ADD, 3'd1, 7'h24, 1'b0, 1'b0, 5'd0,  a, b, a & ~(64'd1 << sh6));
        59: check_vec("bset",      UOP_ADD, 3'd1, 7'h14, 1'b0, 1'b0, 5'd0,  a, b, a | (64'd1 << sh6));
        60: check_vec("binv",      UOP_ADD, 3'd1, 7'h34, 1'b0, 1'b0, 5'd0,  a, b, a ^ (64'd1 << sh6));
        61: check_vec("bext",      UOP_ADD, 3'd5, 7'h24, 1'b0, 1'b0, 5'd0,  a, b, (a >> sh6) & 64'd1);
        // Zicond
        62: check_vec("czero.eqz", UOP_ADD, 3'd5, 7'h07, 1'b0, 1'b0, 5'd0,  a, b, (b == 64'd0) ? 64'd0 : a);
        63: check_vec("czero.nez", UOP_ADD, 3'd7, 7'h07, 1'b0, 1'b0, 5'd0,  a, b, (b != 64'd0) ? 64'd0 : a);
        default: ;
      endcase
    end

    // Directed WFI and non-ADD checks
    check_vec("wfi",     UOP_WFI,  3'd0, 7'h00, 1'b0, 1'b0, 5'd0, 64'hDEAD_BEEF_1234_5678, 64'h1111_2222_3333_4444, 64'd0);
    check_vec("non_add", UOP_LOAD, 3'd0, 7'h00, 1'b0, 1'b0, 5'd0, 64'h0000_0000_FFFF_FFFF, 64'h0000_0000_0000_0001, 64'h0000_0001_0000_0000);

    // -----------------------------------------------------------------------
    // Part 2: Sequential exu_ctrl_slot + exu_ctrl_wb_prf Equivalence
    // -----------------------------------------------------------------------
    ref_valid_q = '0;
    for (int p = 0; p < ISSUE_WIDTH; p++) ref_slot_q[p] = '0;

    // Reset pulse
    rst_n = 1'b0;
    #1; clk = 1'b1; #1; clk = 1'b0;
    rst_n = 1'b1;

    for (int cyc = 0; cyc < NCYC; cyc++) begin
      logic [63:0] r0, r1;
      r0 = next_rand();
      r1 = next_rand();

      // Drive flush/mispred & random per-port inputs respecting ISU invariants
      c_flush         = (r0[3:0] == 4'hF);
      c_mispred       = (r0[6:4] == 3'h7);
      c_kill_rob_idx  = r0[15:8];
      c_kill_rob_flag = r0[16];
      c_csr_rdata     = next_rand();
      c_iss_csr_idx   = r1[11:0];

      // Random FU result payloads
      for (int i = 0; i < ALU_NUM; i++)       c_alu_res[i] = next_rand();
      for (int i = 0; i < BRU_NUM; i++)       c_bru_res[i] = next_rand();
      for (int i = 0; i < N_MC; i++) begin
        c_mc_res[i]       = next_rand();
        c_mc_dest_preg[i] = next_rand()[PRF_IDX_WIDTH-1:0];
        c_mc_dest_en[i]   = 1'b1;
        c_mc_rob_idx[i]   = next_rand()[ROB_IDX_WIDTH-1:0];
        c_mc_rob_flag[i]  = next_rand()[0];
      end
      for (int i = 0; i < N_FPU; i++) begin
        c_fp_res[i]       = next_rand();
        c_fp_fres[i]      = c_fp_res[i];
        c_fp_dest_preg[i] = next_rand()[PRF_IDX_WIDTH-1:0];
        c_fp_dest_en[i]   = 1'b1;
        c_fp_rob_idx[i]   = next_rand()[ROB_IDX_WIDTH-1:0];
        c_fp_rob_flag[i]  = next_rand()[0];
      end

      // Schedule MC/FP completions strictly mutually exclusive with live single-cycle ops on same port
      c_mc_complete = '0;
      c_fp_complete = '0;
      for (int p = 0; p < ALU_NUM; p++) begin
        logic [63:0] rp;
        logic        sc_live;
        rp = next_rand();
        sc_live = ref_valid_q[p] && !c_flush &&
                  !xc_killed(c_mispred, ref_slot_q[p].rob_idx, ref_slot_q[p].rob_flag,
                             c_kill_rob_idx, c_kill_rob_flag) &&
                  (REF_ALU_OPS[ref_slot_q[p].op] ||
                   ((p == CSR_PORT) && (ref_slot_q[p].op == UOP_CSR)) ||
                   ((p >= IQ_BR_PORT_BASE) && ((ref_slot_q[p].op == UOP_BR) || (ref_slot_q[p].op == UOP_JUMP))));
        if (!sc_live && rp[0]) begin
          if (p == 0)      c_mc_complete[0] = 1'b1; // MUL0
          else if (p == 1) c_mc_complete[1] = 1'b1; // DIV0
          else if (p == 2) begin
            if (rp[1]) c_mc_complete[2] = 1'b1;     // MUL1
            else       c_fp_complete[0] = 1'b1;     // I2F0
          end else if (p == 3) c_fp_complete[1] = 1'b1; // I2F1
        end
      end

      // Next-cycle issue inputs
      for (int p = 0; p < ISSUE_WIDTH; p++) begin
        logic [63:0] rp;
        xc_inst_t    u;
        rp = next_rand();
        u  = '0;
        c_iss_valid[p]  = rp[0];
        u.pc            = (p >= IQ_BR_PORT_BASE && p < IQ_BR_PORT_BASE + BRU_NUM) ? next_rand() : 64'd0;
        u.src1_rdata    = next_rand();
        u.src2_rdata    = next_rand();
        u.imm           = next_rand()[31:0];
        u.dest_preg     = rp[15:7];
        u.dest_en       = rp[16];
        u.src1_is_pc    = (p >= IQ_BR_PORT_BASE && p < ALU_NUM) ? rp[17] : 1'b0;
        u.src2_is_imm   = rp[18];
        u.is_word       = rp[19];
        u.func3         = rp[22:20];
        u.func7         = rp[29:23];
        u.rob_idx       = rp[37:30];
        u.rob_flag      = rp[38];
        if (p == 0) begin
          case (rp[40:39])
            2'd0: u.op = UOP_ADD;
            2'd1: u.op = UOP_CSR;
            2'd2: u.op = UOP_MUL;
            default: u.op = UOP_ADD;
          endcase
        end else if (p == 1) begin
          u.op = rp[39] ? UOP_ADD : UOP_DIV;
        end else if (p == 2) begin
          case (rp[40:39])
            2'd0: u.op = UOP_ADD;
            2'd1: u.op = UOP_MUL;
            default: u.op = UOP_I2F;
          endcase
        end else if (p == 3) begin
          u.op = rp[39] ? UOP_ADD : UOP_I2F;
        end else if (p == 4 || p == 5) begin
          case (rp[40:39])
            2'd0: u.op = UOP_ADD;
            2'd1: u.op = UOP_BR;
            default: u.op = UOP_JUMP;
          endcase
        end else if (p >= 6 && p <= 10) begin
          u.op = (p == 10) ? UOP_STA : UOP_LOAD;
        end else if (p == 11 || p == 12) begin
          u.op = UOP_STD;
        end else begin
          u.op = UOP_FMISC;
        end
        c_iss_inst[p] = u;
      end

      #1;
      cyc_cnt++;

      // Check fu_occ, fu_en, and INT exe2prf[0..5] exactness against golden reference
      for (int f = 0; f < N_FU; f++) begin
        int               pt;
        logic [31:0]      km;
        logic             exp_occ, exp_en, ref_killed;
        pt = xc_fu_port(f);
        km = 32'(xc_kind_mask(xc_fu_kind(f)));
        ref_killed = xc_killed(c_mispred, ref_slot_q[pt].rob_idx, ref_slot_q[pt].rob_flag,
                               c_kill_rob_idx, c_kill_rob_flag);
        exp_occ    = ref_valid_q[pt] && km[ref_slot_q[pt].op];
        exp_en     = exp_occ && !c_flush && !ref_killed;
        if (c_fu_occ[f] !== exp_occ || c_fu_en[f] !== exp_en) begin
          $display("FAIL [SLOT] cyc=%0d fu=%0d occ=%0b(exp %0b) en=%0b(exp %0b)",
                   cyc, f, c_fu_occ[f], exp_occ, c_fu_en[f], exp_en);
          err_cnt++;
          if (err_cnt >= 10) $fatal(1, "Too many errors");
        end
      end

      for (int l = 0; l < ALU_NUM; l++) begin
        logic [63:0] exp_res;
        logic        exp_v;
        exp_v   = c_win_valid[l] && c_win[l].dest_en;
        exp_res = (c_win_is_csr[l] && c_csr_re) ? c_csr_rdata : c_win[l].result;
        if (c_wb[l].valid !== exp_v || (exp_v && (c_wb[l].result !== exp_res))) begin
          $display("FAIL [WB_PRF] cyc=%0d lane=%0d v=%0b(exp %0b) res=0x%016h(exp 0x%016h)",
                   cyc, l, c_wb[l].valid, exp_v, c_wb[l].result, exp_res);
          err_cnt++;
          if (err_cnt >= 10) $fatal(1, "Too many errors");
        end
      end

      // Advance clock + golden reference state
      clk = 1'b1; #1; clk = 1'b0;
      for (int p = 0; p < ISSUE_WIDTH; p++) begin
        logic p_load;
        p_load = !c_flush && c_iss_valid[p] &&
                 !xc_killed(c_mispred, c_iss_inst[p].rob_idx, c_iss_inst[p].rob_flag,
                            c_kill_rob_idx, c_kill_rob_flag);
        ref_valid_q[p] = p_load;
        if (p_load) begin
          xc_inst_t u;
          u = c_iss_inst[p];
          if ((p < ALU_NUM) && REF_ALU_OPS[u.op]) begin
            u.src1_rdata = u.src1_is_pc  ? u.pc : u.src1_rdata;
            u.src2_rdata = u.src2_is_imm ? 64'($signed(u.imm)) : u.src2_rdata;
          end
          ref_slot_q[p] = u;
        end
      end
    end

    if (err_cnt == 0) begin
      $display("W75B_ALU_EQ PASS: alu_vectors=%0d ctrl_cycles=%0d errors=0", vec_cnt, cyc_cnt);
      $finish;
    end else begin
      $fatal(1, "W75B_ALU_EQ FAIL: errors=%0d", err_cnt);
    end
  end

endmodule

`default_nettype wire
