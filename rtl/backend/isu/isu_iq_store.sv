// Ref: back-end/include/IssueQueue.h  IssueQueue (entry, enqueue, comb_wakeup, flush_br, clear_br, commit_issue)
`default_nettype none

// Issue-queue storage: per slot a valid bit, the uop, per-source "still waiting" bits, and per-source 6-bit
// wakeup-driven one-hot EXU bypass masks (slot_byp1 / slot_byp2). When a waiting integer source is woken by one
// of the 6 ALU/MUL/DIV execution lanes, the corresponding bit in byp*_q is set for the next cycle and auto-clears
// the cycle after (once the result has moved to the WB stage), eliminating all EXU-stage tag comparators in PRF.
module isu_iq_store
  import ttg_cfg_pkg::*;
  import isu_pkg::*, ttg_util_pkg::ttg_rob_younger;
#(
  parameter int SIZE        = 64,
  parameter int DW          = IQ_DISPATCH_WIDTH,
  parameter int NP          = 3,
  parameter bit HAS_RF_PARK = 1'b1,
  parameter bit HAS_DEST    = 1'b1,
  parameter bit HAS_SRC1   = 1'b1,
  parameter bit HAS_SRC2   = 1'b1,
  parameter bit HAS_SRC3   = 1'b0,
  parameter bit HAS_FTQ    = 1'b1,
  parameter bit HAS_STQ    = 1'b1,
  parameter bit HAS_LDQ    = 1'b1,
  parameter bit HAS_CSR    = 1'b1,
  parameter bit HAS_ATOMIC = 1'b1,
  parameter bit HAS_FUNC7  = 1'b1,
  parameter bit HAS_ALU_FL = 1'b1,
  parameter bit HAS_FP_FL  = 1'b1,
  parameter int IMM_W      = 32,
  parameter bit IMM_SEXT   = 1'b0,
  parameter bit HAS_CANCEL = 1'b0,
  // 0 = integer domain only, 1 = FP domain only, 2 = both domains (STD src2)
  parameter int SRC1_DOM   = 0,
  parameter int SRC2_DOM   = 0,
  parameter int FP_TAGS    = FPRF_NUM,
  parameter int INT_W      = $clog2(PRF_NUM),
  parameter int CANCEL_N   = LSU_LDU_COUNT
) (
  input  logic                     clk,
  input  logic                     rst_n,
  // enqueue: enq_free_slot[w] is the w-th lowest free slot (registered state only); enq_valid is left-aligned prefix
  input  logic [DW-1:0]            enq_valid,
  input  logic [SIZE-1:0]          enq_free_slot [DW],
  /* verilator lint_off UNUSEDSIGNAL */   // waiver: per-IQ disabled payload fields and unused domain/cancel inputs
  input  isu_uop_t                 enq_uop  [DW],
  input  logic [DW-1:0]            enq_wait1_n,
  input  logic [DW-1:0]            enq_wait2_n,
  input  logic [DW-1:0]            enq_wait3_n,
  input  logic [DW-1:0]            enq_wake1,
  input  logic [DW-1:0]            enq_wake2,
  input  logic [DW-1:0]            enq_wake3,
  input  logic [DW-1:0]            enq_wbbyp1,
  input  logic [DW-1:0]            enq_wbbyp2,
  input  logic [ALU_NUM-1:0]       enq_byp1 [DW],
  input  logic [ALU_NUM-1:0]       enq_byp2 [DW],
  input  logic [1:0]               enq_mul1 [DW],
  input  logic [1:0]               enq_mul2 [DW],
  input  logic [LSU_LDU_COUNT-1:0] enq_spec1_t1 [DW],
  input  logic [LSU_LDU_COUNT-1:0] enq_spec2_t1 [DW],
  input  logic [LSU_LDU_COUNT-1:0] enq_spec3_t1 [DW],
  input  logic [LSU_LDU_COUNT-1:0] enq_spec1_t2 [DW],
  input  logic [LSU_LDU_COUNT-1:0] enq_spec2_t2 [DW],
  input  logic [LSU_LDU_COUNT-1:0] enq_spec3_t2 [DW],
  input  logic [SIZE-1:0]          prev_enq_fast1,
  input  logic [SIZE-1:0]          prev_enq_fast2,
  input  logic [PRF_NUM-1:0]       woken_slow_int,
  input  logic [FP_TAGS-1:0]       woken_slow_fp,
  input  logic [LSU_LDU_COUNT-1:0] lsu_l1_int_v,
  input  logic [LSU_LDU_COUNT-1:0] lsu_l1_fp_v,
  input  logic [LSU_LDU_COUNT-1:0] lsu_l2_int_v,
  input  logic [LSU_LDU_COUNT-1:0] lsu_l2_fp_v,
  // Direct 8-bit slot CAM channels for late prf_awake[3:0] + LSU WBP[1:0] (bypass u_wake_int / u_wake_fp)
  input  logic [LSU_LOAD_WB_WIDTH-1:0] prf_aw_int_v,
  input  logic [LSU_LOAD_WB_WIDTH-1:0] prf_aw_fp_v,
  input  logic [INT_W-1:0]             prf_aw_preg_lo [LSU_LOAD_WB_WIDTH],
  input  logic [1:0]                   wbp_int_v,
  input  logic [1:0]                   wbp_fp_v,
  input  logic [INT_W-1:0]             wbp_preg_lo [2],
  input  logic [1:0]               wb_slow_valid,
  input  logic [INT_W-1:0]         wb_slow_preg [2],
  input  logic [LSU_LDU_COUNT-1:0] lsu_l1_wake_valid,
  input  logic [PRF_IDX_WIDTH-1:0] lsu_l1_wake_preg [LSU_LDU_COUNT],
  input  logic [LSU_LDU_COUNT-1:0] lsu_l2_wake_valid,
  input  logic [PRF_IDX_WIDTH-1:0] lsu_l2_wake_preg [LSU_LDU_COUNT],
  input  logic [3:0]               slow_exu_valid,
  input  logic [INT_W-1:0]         slow_exu_preg [4],
  input  logic [FAST_UNITS-1:0]    fast_valid,
  input  logic [INT_W-1:0]         fast_preg [FAST_UNITS],
  input  logic [CANCEL_N-1:0]      cancel_valid,          // wrong L1-spec load
  input  logic [PRF_IDX_WIDTH-1:0] cancel_preg [CANCEL_N],
  input  logic [ALU_NUM-1:0]       fast_cancel_raw,       // ALU grandchild cancel (fast-only byp match)
  input  logic [LSU_LDU_COUNT-1:0] fast_spec_lsu_mask [ALU_NUM], // pure-FF ALU->LSU cancel mask
  input  logic [ALU_NUM-1:0]       fast_spec_rf_en,              // pure-FF ALU->RF cancel enable
  input  logic [ALU_NUM-1:0]       fast_cancel_valid_chk, // simulation SVA oracle only
  input  logic [PRF_IDX_WIDTH-1:0] fast_cancel_preg_chk [ALU_NUM],
  input  logic [NP-1:0]            rf_cn_mask,            // per-local-port RR-stage PRF bank cancel
  input  logic [SIZE-1:0]          granted_by_port [NP],  // per-local-port granted slot one-hot
  /* verilator lint_on UNUSEDSIGNAL */
  input  logic [SIZE-1:0]          issue_clear,    // slots granted this cycle
  input  logic                     flush_all,
  input  logic                     flush_br,       // misprediction without a global flush
  input  logic [ROB_IDX_WIDTH-1:0] flush_rob_idx,
  input  logic                     flush_rob_flag,
  // registered & occupancy-tracking views
  output logic [SIZE-1:0]          slot_valid,
  output logic [SIZE-1:0]          slot_rr_ret,
  output logic [SIZE-1:0]          slot_surv_br,
  output logic [SIZE-1:0]          slot_ready,
  output logic [SIZE-1:0]          slot_cn,
  // Pure-FF pre-computed per-slot effective LSU (4b) & RF (6b) cancel masks (for 2-gate port_cn in isu_iq)
  output logic [LSU_LDU_COUNT-1:0] slot_cn_lsu_eff [SIZE],
  output logic [ALU_NUM-1:0]       slot_cn_rf_eff  [SIZE],
  output isu_uop_t                 slot_uop     [SIZE],
  output logic [ALU_NUM-1:0]       slot_byp1    [SIZE],
  output logic [ALU_NUM-1:0]       slot_byp2    [SIZE],
  output logic [SIZE-1:0]          slot_lsubyp1,
  output logic [SIZE-1:0]          slot_lsubyp2,
  output logic [SIZE-1:0]          slot_lsubyp3,
  output logic [SIZE-1:0]          slot_wbbyp1,
  output logic [SIZE-1:0]          slot_wbbyp2,
  output logic [SIZE-1:0]          slot_rf_park,
  output logic [LSU_LDU_COUNT-1:0] slot_spec_t1 [SIZE]
);

  localparam int FP_W = (FP_TAGS > 1) ? $clog2(FP_TAGS) : 1;

  // Per-IQ F10 payload specialization derived uniquely from existing IQ feature parameters (no external port change).
  localparam bit IS_LD_CFG     = HAS_LDQ;
  localparam bit IS_STA_CFG    = HAS_STQ && !HAS_LDQ && !HAS_SRC2;
  localparam bit IS_STD_CFG    = HAS_STQ && !HAS_DEST;
  localparam bit IS_FP_CFG     = HAS_SRC3;
  localparam bit IS_INT0_CFG   = HAS_FTQ && HAS_CSR;
  localparam bit IS_INT1_CFG   = HAS_FTQ && !HAS_CSR;
  localparam bit CONST_OP_EN   = IS_LD_CFG || IS_STA_CFG || IS_STD_CFG;
  localparam bit NARROW_FP_OP  = IS_FP_CFG;
  localparam bit CONST_S1_EN   = IS_LD_CFG || IS_STA_CFG;
  localparam bit PACK_CSR_IMM  = IS_INT0_CFG && (IMM_W == 32);
  localparam bit FP_IMM_PACK   = IS_FP_CFG && (IMM_W == 17);
  localparam bit INT_S1_PREG   = !IS_FP_CFG;
  localparam bit INT_S2_PREG   = HAS_SRC2 && (SRC2_DOM == 0);
  localparam bit FP_S1_PREG    = IS_FP_CFG && (SRC1_DOM == 1);
  localparam bit FP_S2_PREG    = IS_FP_CFG && (SRC2_DOM == 1);
  localparam bit FP_S3_PREG    = IS_FP_CFG;
  localparam bit INT_DEST_PREG = HAS_DEST && (IS_INT0_CFG || IS_STA_CFG);
  localparam int S1_PREG_W     = INT_S1_PREG ? INT_W : (FP_S1_PREG ? FP_W : PRF_IDX_WIDTH);
  localparam int S2_PREG_W     = INT_S2_PREG ? INT_W : (FP_S2_PREG ? FP_W : PRF_IDX_WIDTH);
  localparam int S3_PREG_W     = FP_S3_PREG  ? FP_W  : PRF_IDX_WIDTH;
  localparam int DEST_PREG_W   = INT_DEST_PREG ? INT_W : PRF_IDX_WIDTH;
  localparam int OP_STORE_W    = CONST_OP_EN ? 0 : (NARROW_FP_OP ? 2 : $bits(op_t));

  function automatic logic [1:0] fp_op_enc(input op_t op);
    if (op == op_t'(dis_pkg::UOP_FMISC))     return 2'd1;
    else if (op == op_t'(dis_pkg::UOP_FDIV)) return 2'd2;
    else                                     return 2'd0;
  endfunction
  function automatic op_t fp_op_dec(input logic [1:0] e);
    if (e == 2'd1)      return op_t'(dis_pkg::UOP_FMISC);
    else if (e == 2'd2) return op_t'(dis_pkg::UOP_FDIV);
    else                return op_t'(dis_pkg::UOP_FMA);
  endfunction

  // Common payload fields stored in every IQ (src1_preg and func3 are generated per-IQ below so IQ_STD omits both)
  typedef struct packed {
    logic [ROB_IDX_WIDTH-1:0] rob_idx;
    logic                     rob_flag;
  } iq_core_t;
  localparam int CORE_W = $bits(iq_core_t);

  function automatic logic match_cancel(
    input logic [CANCEL_N-1:0]      cn_v,
    input logic [PRF_IDX_WIDTH-1:0] cn_p [CANCEL_N],
    input logic [PRF_IDX_WIDTH-1:0] preg
  );
    logic m;
    m = 1'b0;
    for (int k = 0; k < CANCEL_N; k++)
      m = m || (cn_v[k] && (cn_p[k] == preg));
    return m;
  endfunction

  // Two-stage 16x16 factored lookup for PRF_NUM==256 to flatten late woken_slow_int -> wait*_q mux tree
  function automatic logic lookup_int_map(input logic [PRF_NUM-1:0] m, input logic [PRF_IDX_WIDTH-1:0] preg);
    if (PRF_NUM == 256) begin
      logic [15:0] hi_oh, lo_oh, grp_hit;
      for (int h = 0; h < 16; h++) hi_oh[h] = (preg[7:4] == 4'(h));
      for (int l = 0; l < 16; l++) lo_oh[l] = (preg[3:0] == 4'(l));
      for (int h = 0; h < 16; h++) grp_hit[h] = hi_oh[h] && (|(m[h*16 +: 16] & lo_oh));
      return (preg < PRF_IDX_WIDTH'(PRF_NUM)) && (|grp_hit);
    end else begin
      return (preg < PRF_IDX_WIDTH'(PRF_NUM)) ? m[preg[INT_W-1:0]] : 1'b0;
    end
  endfunction

  function automatic logic lookup_fp_map(input logic [FP_TAGS-1:0] m, input logic [PRF_IDX_WIDTH-1:0] preg);
    logic [PRF_IDX_WIDTH-1:0] idx;
    idx = preg - PRF_IDX_WIDTH'(FP_TAG_BASE);
    return (preg >= PRF_IDX_WIDTH'(FP_TAG_BASE)) && (idx < PRF_IDX_WIDTH'(FP_TAGS)) ? m[idx[FP_W-1:0]] : 1'b0;
  endfunction

  // Explicit 3-gate 8-bit fast-wake tag equality (XNOR2 -> NAND3 -> NOR3); late fast_valid[k] gates output
  // in parallel with port_cn so tag match finishes before fast_valid arrives at wait1_q/wait2_q D-pin.
  function automatic logic fast_eq8(
    input logic [INT_W-1:0] a,
    input logic [INT_W-1:0] b
  );
    logic [INT_W-1:0] eq_b;
    logic             m0_n, m1_n, m2_n;
    eq_b = ~(a ^ b);
    m0_n = ~(eq_b[0] & eq_b[1] & eq_b[2]);
    m1_n = ~(eq_b[3] & eq_b[4] & eq_b[5]);
    m2_n = ~(eq_b[6] & eq_b[7]);
    return ~(m0_n | m1_n | m2_n);
  endfunction

  logic [CORE_W-1:0] enq_core [DW];
  logic [DW-1:0]     enq_killed;
  for (genvar w = 0; w < DW; w++) begin : g_pack
    assign enq_core[w]   = iq_core_t'{
      rob_idx:   enq_uop[w].rob_idx,
      rob_flag:  enq_uop[w].rob_flag
    };
    assign enq_killed[w] = flush_br && ttg_rob_younger(enq_uop[w].rob_idx, enq_uop[w].rob_flag, flush_rob_idx,
        flush_rob_flag);
  end

  // Single-stage NOR2 merges active-low enq_wait*_n with feasible enq_wake* once per lane,
  // avoiding AND2+INV double inversion across u_store and sharing the feasible-path LVT buffer tree.
  /* verilator lint_off UNUSEDSIGNAL */ // waiver: unused when HAS_SRC1/HAS_SRC2/HAS_SRC3 == 0
  logic [DW-1:0] enq_wait1_eff, enq_wait2_eff, enq_wait3_eff;
  /* verilator lint_on UNUSEDSIGNAL */
  assign enq_wait1_eff = ~(enq_wait1_n | enq_wake1);
  assign enq_wait2_eff = ~(enq_wait2_n | enq_wake2);
  assign enq_wait3_eff = ~(enq_wait3_n | enq_wake3);

  // Pure-FF transposed ALU->LSU cancel column matrix: alu_lsu_cn_col[k][a] = fast_spec_lsu_mask[a][k]
  /* verilator lint_off UNUSEDSIGNAL */ // waiver: unused in FP-only queues (slot_fast_cn_m == '0)
  logic [ALU_NUM-1:0] alu_lsu_cn_col [LSU_LDU_COUNT];
  /* verilator lint_on UNUSEDSIGNAL */
  for (genvar k = 0; k < LSU_LDU_COUNT; k++) begin : g_aluc
    for (genvar a = 0; a < ALU_NUM; a++) begin : g_alua
      assign alu_lsu_cn_col[k][a] = fast_spec_lsu_mask[a][k];
    end
  end

  for (genvar i = 0; i < SIZE; i++) begin : g_slot
    logic [DW-1:0]     free_hit;         // registered one-hot-0 free rank (independent of late enq_valid)
    logic              write;
    logic [CORE_W-1:0] new_core;
    logic              valid_q, valid_d;
    iq_core_t          core_q;
    isu_uop_t          uop;              // slot uop, assembled from the registered fields
    logic              wait1_c, wait2_c, wait3_c;
    logic              wait1_raw, wait2_raw, wait3_raw, s1_cn, s2_cn, s3_cn;
    logic              old_killed;

    for (genvar w = 0; w < DW; w++) begin : g_hit
      assign free_hit[w] = enq_free_slot[w][i];
    end
    assign write = |(free_hit & enq_valid);
    ttg_onehot_mux #(.N(DW), .W(CORE_W)) u_new_core (.sel(free_hit), .data(enq_core), .out(new_core));

    // ---- Per-IQ optional / F10-pruned payload fields ----
    logic [PRF_IDX_WIDTH-1:0]    f_src1_preg, f_dest_preg, f_src2_preg, f_src3_preg;
    logic                        f_src1_en, f_dest_en, f_src2_en, f_src3_en;
    logic [2:0]                  f_func3;
    op_t                         f_op;
    logic [FTQ_IDX_WIDTH-1:0]    f_ftq_idx;
    logic [FTQ_OFFSET_WIDTH-1:0] f_ftq_offset;
    logic [STQ_IDX_WIDTH-1:0]    f_stq_idx;
    logic                        f_stq_flag;
    logic [LDQ_IDX_WIDTH-1:0]    f_ldq_idx;
    logic [CSR_IDX_WIDTH-1:0]    f_csr_idx;
    logic                        f_is_atomic;
    logic [6:0]                  f_func7;
    logic                        f_src1_is_pc, f_src2_is_imm, f_is_word;
    logic                        f_dest_fp, f_src1_fp, f_src2_fp;
    logic [31:0]                 f_imm;

    // Per-IQ src1_preg & func3 storage (compiled out in IQ_STD)
    if (HAS_SRC1) begin : g_src1_p
      logic [S1_PREG_W-1:0] e [DW], sel, field_q;
      for (genvar w = 0; w < DW; w++) begin : g_w
        if (FP_S1_PREG) begin : g_fp1
          /* verilator lint_off UNUSEDSIGNAL */   // waiver: upper bits above FP_W are 0 inside FP domain
          logic [PRF_IDX_WIDTH-1:0] diff;
          /* verilator lint_on UNUSEDSIGNAL */
          assign diff = enq_uop[w].src1_preg - PRF_IDX_WIDTH'(FP_TAG_BASE);
          assign e[w] = diff[S1_PREG_W-1:0];
        end else begin : g_raw1
          assign e[w] = enq_uop[w].src1_preg[S1_PREG_W-1:0];
        end
      end
      ttg_onehot_mux #(.N(DW), .W(S1_PREG_W)) u_m (.sel(free_hit), .data(e), .out(sel));
      always_ff @(posedge clk) begin
        if (!rst_n)     field_q <= '0;
        else if (write) field_q <= sel;
      end
      if (FP_S1_PREG) begin : g_d_fp1
        assign f_src1_preg = PRF_IDX_WIDTH'(FP_TAG_BASE) + PRF_IDX_WIDTH'(field_q);
      end else begin : g_d_raw1
        assign f_src1_preg = PRF_IDX_WIDTH'(field_q);
      end
    end else begin : g_no_src1_p
      assign f_src1_preg = '0;
    end

    if (!IS_STD_CFG) begin : g_func3_f
      logic [2:0] e [DW], sel, field_q;
      for (genvar w = 0; w < DW; w++) begin : g_w
        assign e[w] = enq_uop[w].func3;
      end
      ttg_onehot_mux #(.N(DW), .W(3)) u_m (.sel(free_hit), .data(e), .out(sel));
      always_ff @(posedge clk) begin
        if (!rst_n)     field_q <= '0;
        else if (write) field_q <= sel;
      end
      assign f_func3 = field_q;
    end else begin : g_no_func3_f
      assign f_func3 = 3'd0;
    end

    if (!HAS_SRC1) begin : g_no_s1en
      assign f_src1_en = 1'b0;
    end else if (CONST_S1_EN) begin : g_const_s1en
      assign f_src1_en = 1'b1;
    end else begin : g_var_s1en
      logic [DW-1:0] e;
      logic          field_q;
      for (genvar w = 0; w < DW; w++) begin : g_w
        assign e[w] = enq_uop[w].src1_en;
      end
      always_ff @(posedge clk) begin
        if (!rst_n)     field_q <= 1'b0;
        else if (write) field_q <= |(free_hit & e);
      end
      assign f_src1_en = field_q;
    end

    if (CONST_OP_EN) begin : g_const_op
      assign f_op = IS_LD_CFG  ? op_t'(dis_pkg::UOP_LOAD)
                  : IS_STA_CFG ? op_t'(dis_pkg::UOP_STA)
                               : op_t'(dis_pkg::UOP_STD);
    end else if (NARROW_FP_OP) begin : g_fp_op
      logic [1:0] e [DW], sel, field_q;
      for (genvar w = 0; w < DW; w++) begin : g_w
        assign e[w] = fp_op_enc(enq_uop[w].op);
      end
      ttg_onehot_mux #(.N(DW), .W(2)) u_m (.sel(free_hit), .data(e), .out(sel));
      always_ff @(posedge clk) begin
        if (!rst_n)     field_q <= '0;
        else if (write) field_q <= sel;
      end
      assign f_op = fp_op_dec(field_q);
    end else begin : g_full_op
      localparam int OW = (OP_STORE_W > 0) ? OP_STORE_W : 1;
      logic [OW-1:0] e [DW], sel, field_q;
      for (genvar w = 0; w < DW; w++) begin : g_w
        assign e[w] = OW'(enq_uop[w].op);
      end
      ttg_onehot_mux #(.N(DW), .W(OW)) u_m (.sel(free_hit), .data(e), .out(sel));
      always_ff @(posedge clk) begin
        if (!rst_n)     field_q <= '0;
        else if (write) field_q <= sel;
      end
      assign f_op = op_t'(field_q);
    end

    if (HAS_DEST) begin : g_dest
      localparam int W = DEST_PREG_W + 1;
      logic [W-1:0] e [DW], sel, field_q;
      for (genvar w = 0; w < DW; w++) begin : g_w
        assign e[w] = {enq_uop[w].dest_preg[DEST_PREG_W-1:0], enq_uop[w].dest_en};
      end
      ttg_onehot_mux #(.N(DW), .W(W)) u_m (.sel(free_hit), .data(e), .out(sel));
      always_ff @(posedge clk) begin
        if (!rst_n)     field_q <= '0;
        else if (write) field_q <= sel;
      end
      assign f_dest_preg = PRF_IDX_WIDTH'(field_q[W-1:1]);
      assign f_dest_en   = field_q[0];
    end else begin : g_no_dest
      assign f_dest_preg = '0;
      assign f_dest_en   = 1'b0;
    end

    if (HAS_SRC2) begin : g_src2_f
      localparam int W = S2_PREG_W + 1;
      logic [W-1:0] e [DW], sel, field_q;
      for (genvar w = 0; w < DW; w++) begin : g_w
        if (FP_S2_PREG) begin : g_fp2
          /* verilator lint_off UNUSEDSIGNAL */   // waiver: upper bits above FP_W are 0 inside FP domain
          logic [PRF_IDX_WIDTH-1:0] diff;
          /* verilator lint_on UNUSEDSIGNAL */
          assign diff = enq_uop[w].src2_preg - PRF_IDX_WIDTH'(FP_TAG_BASE);
          assign e[w] = {diff[S2_PREG_W-1:0], enq_uop[w].src2_en};
        end else begin : g_raw2
          assign e[w] = {enq_uop[w].src2_preg[S2_PREG_W-1:0], enq_uop[w].src2_en};
        end
      end
      ttg_onehot_mux #(.N(DW), .W(W)) u_m (.sel(free_hit), .data(e), .out(sel));
      always_ff @(posedge clk) begin
        if (!rst_n)     field_q <= '0;
        else if (write) field_q <= sel;
      end
      if (FP_S2_PREG) begin : g_d_fp2
        assign f_src2_preg = PRF_IDX_WIDTH'(FP_TAG_BASE) + PRF_IDX_WIDTH'(field_q[W-1:1]);
      end else begin : g_d_raw2
        assign f_src2_preg = PRF_IDX_WIDTH'(field_q[W-1:1]);
      end
      assign f_src2_en = field_q[0];
    end else begin : g_no_src2_f
      assign f_src2_preg = '0;
      assign f_src2_en   = 1'b0;
    end

    if (HAS_SRC3) begin : g_src3_f
      localparam int W = S3_PREG_W + 1;
      logic [W-1:0] e [DW], sel, field_q;
      for (genvar w = 0; w < DW; w++) begin : g_w
        if (FP_S3_PREG) begin : g_fp3
          /* verilator lint_off UNUSEDSIGNAL */   // waiver: upper bits above FP_W are 0 inside FP domain
          logic [PRF_IDX_WIDTH-1:0] diff;
          /* verilator lint_on UNUSEDSIGNAL */
          assign diff = enq_uop[w].src3_preg - PRF_IDX_WIDTH'(FP_TAG_BASE);
          assign e[w] = {diff[S3_PREG_W-1:0], enq_uop[w].src3_en};
        end else begin : g_raw3
          assign e[w] = {enq_uop[w].src3_preg[S3_PREG_W-1:0], enq_uop[w].src3_en};
        end
      end
      ttg_onehot_mux #(.N(DW), .W(W)) u_m (.sel(free_hit), .data(e), .out(sel));
      always_ff @(posedge clk) begin
        if (!rst_n)     field_q <= '0;
        else if (write) field_q <= sel;
      end
      if (FP_S3_PREG) begin : g_d_fp3
        assign f_src3_preg = PRF_IDX_WIDTH'(FP_TAG_BASE) + PRF_IDX_WIDTH'(field_q[W-1:1]);
      end else begin : g_d_raw3
        assign f_src3_preg = PRF_IDX_WIDTH'(field_q[W-1:1]);
      end
      assign f_src3_en = field_q[0];
    end else begin : g_no_src3_f
      assign f_src3_preg = '0;
      assign f_src3_en   = 1'b0;
    end

    if (HAS_FTQ) begin : g_ftq_f
      localparam int W = FTQ_IDX_WIDTH + FTQ_OFFSET_WIDTH;
      logic [W-1:0] e [DW], sel, field_q;
      for (genvar w = 0; w < DW; w++) begin : g_w
        assign e[w] = {enq_uop[w].ftq_idx, enq_uop[w].ftq_offset};
      end
      ttg_onehot_mux #(.N(DW), .W(W)) u_m (.sel(free_hit), .data(e), .out(sel));
      always_ff @(posedge clk) begin
        if (!rst_n)     field_q <= '0;
        else if (write) field_q <= sel;
      end
      assign {f_ftq_idx, f_ftq_offset} = field_q;
    end else begin : g_no_ftq_f
      assign f_ftq_idx    = '0;
      assign f_ftq_offset = '0;
    end

    if (HAS_STQ) begin : g_stq_f
      if (IS_STA_CFG || IS_STD_CFG) begin : g_stq_noflag
        logic [STQ_IDX_WIDTH-1:0] e [DW], sel, field_q;
        for (genvar w = 0; w < DW; w++) begin : g_w
          assign e[w] = enq_uop[w].stq_idx;
        end
        ttg_onehot_mux #(.N(DW), .W(STQ_IDX_WIDTH)) u_m (.sel(free_hit), .data(e), .out(sel));
        always_ff @(posedge clk) begin
          if (!rst_n)     field_q <= '0;
          else if (write) field_q <= sel;
        end
        assign f_stq_idx  = field_q;
        assign f_stq_flag = 1'b0;
      end else begin : g_stq_flag
        localparam int W = STQ_IDX_WIDTH + 1;
        logic [W-1:0] e [DW], sel, field_q;
        for (genvar w = 0; w < DW; w++) begin : g_w
          assign e[w] = {enq_uop[w].stq_idx, enq_uop[w].stq_flag};
        end
        ttg_onehot_mux #(.N(DW), .W(W)) u_m (.sel(free_hit), .data(e), .out(sel));
        always_ff @(posedge clk) begin
          if (!rst_n)     field_q <= '0;
          else if (write) field_q <= sel;
        end
        assign {f_stq_idx, f_stq_flag} = field_q;
      end
    end else begin : g_no_stq_f
      assign f_stq_idx  = '0;
      assign f_stq_flag = 1'b0;
    end

    if (HAS_LDQ) begin : g_ldq_f
      logic [LDQ_IDX_WIDTH-1:0] e [DW], sel, field_q;
      for (genvar w = 0; w < DW; w++) begin : g_w
        assign e[w] = enq_uop[w].ldq_idx;
      end
      ttg_onehot_mux #(.N(DW), .W(LDQ_IDX_WIDTH)) u_m (.sel(free_hit), .data(e), .out(sel));
      always_ff @(posedge clk) begin
        if (!rst_n)     field_q <= '0;
        else if (write) field_q <= sel;
      end
      assign f_ldq_idx = field_q;
    end else begin : g_no_ldq_f
      assign f_ldq_idx = '0;
    end

    // csr_idx is packed into imm[31:20] on INT0 when PACK_CSR_IMM==1 (saves 32*12=384 FFs).
    if (HAS_CSR && !PACK_CSR_IMM) begin : g_csr_f
      logic [CSR_IDX_WIDTH-1:0] e [DW], sel, field_q;
      for (genvar w = 0; w < DW; w++) begin : g_w
        assign e[w] = enq_uop[w].csr_idx;
      end
      ttg_onehot_mux #(.N(DW), .W(CSR_IDX_WIDTH)) u_m (.sel(free_hit), .data(e), .out(sel));
      always_ff @(posedge clk) begin
        if (!rst_n)     field_q <= '0;
        else if (write) field_q <= sel;
      end
      assign f_csr_idx = field_q;
    end else if (!HAS_CSR) begin : g_no_csr_f
      assign f_csr_idx = '0;
    end

    if (HAS_ATOMIC) begin : g_atom_f
      logic [DW-1:0] e;
      logic field_q;
      for (genvar w = 0; w < DW; w++) begin : g_w
        assign e[w] = enq_uop[w].is_atomic;
      end
      always_ff @(posedge clk) begin
        if (!rst_n)     field_q <= 1'b0;
        else if (write) field_q <= |(free_hit & e);
      end
      assign f_is_atomic = field_q;
    end else begin : g_no_atom_f
      assign f_is_atomic = 1'b0;
    end

    if (HAS_FUNC7) begin : g_f7_f
      if (IS_STA_CFG) begin : g_f7_sta
        logic [DW-1:0] e;
        logic          field_q;
        for (genvar w = 0; w < DW; w++) begin : g_w
          assign e[w] = (enq_uop[w].func7[6:2] == dis_pkg::AMO_SC);
        end
        always_ff @(posedge clk) begin
          if (!rst_n)     field_q <= 1'b0;
          else if (write) field_q <= |(free_hit & e);
        end
        assign f_func7 = field_q ? {dis_pkg::AMO_SC, 2'b00} : 7'd0;
      end else begin : g_f7_full
        logic [6:0] e [DW], sel, field_q;
        for (genvar w = 0; w < DW; w++) begin : g_w
          assign e[w] = enq_uop[w].func7;
        end
        ttg_onehot_mux #(.N(DW), .W(7)) u_m (.sel(free_hit), .data(e), .out(sel));
        always_ff @(posedge clk) begin
          if (!rst_n)     field_q <= '0;
          else if (write) field_q <= sel;
        end
        assign f_func7 = field_q;
      end
    end else if (IS_LD_CFG) begin : g_f7_ld_const
      // Only AMO.LR enters IQ_LD0/LD1 with is_atomic=1 (AMO.RMW runs post-STQ in LSU lp_amo)
      assign f_func7 = f_is_atomic ? {dis_pkg::AMO_LR, 2'b00} : 7'd0;
    end else begin : g_no_f7_f
      assign f_func7 = '0;
    end

    if (HAS_ALU_FL) begin : g_alu_fl
      logic [2:0] e [DW], sel, field_q;
      for (genvar w = 0; w < DW; w++) begin : g_w
        assign e[w] = {enq_uop[w].src1_is_pc, enq_uop[w].src2_is_imm, enq_uop[w].is_word};
      end
      ttg_onehot_mux #(.N(DW), .W(3)) u_m (.sel(free_hit), .data(e), .out(sel));
      always_ff @(posedge clk) begin
        if (!rst_n)     field_q <= '0;
        else if (write) field_q <= sel;
      end
      assign {f_src1_is_pc, f_src2_is_imm, f_is_word} = field_q;
    end else begin : g_no_alu_fl
      assign {f_src1_is_pc, f_src2_is_imm, f_is_word} = 3'b0;
    end

    if (HAS_FP_FL) begin : g_fp_fl
      if (IS_STA_CFG) begin : g_fpfl_sta
        assign {f_dest_fp, f_src1_fp, f_src2_fp} = 3'b000;
      end else if (IS_STD_CFG) begin : g_fpfl_std
        logic [DW-1:0] e;
        logic          field_q;
        for (genvar w = 0; w < DW; w++) begin : g_w
          assign e[w] = enq_uop[w].src2_fp;
        end
        always_ff @(posedge clk) begin
          if (!rst_n)     field_q <= 1'b0;
          else if (write) field_q <= |(free_hit & e);
        end
        assign {f_dest_fp, f_src1_fp, f_src2_fp} = {2'b00, field_q};
      end else if (IS_INT1_CFG || IS_LD_CFG) begin : g_fpfl_dest_only
        logic [DW-1:0] e;
        logic          field_q;
        for (genvar w = 0; w < DW; w++) begin : g_w
          assign e[w] = enq_uop[w].dest_fp;
        end
        always_ff @(posedge clk) begin
          if (!rst_n)     field_q <= 1'b0;
          else if (write) field_q <= |(free_hit & e);
        end
        assign {f_dest_fp, f_src1_fp, f_src2_fp} = {field_q, 2'b00};
      end else if (IS_FP_CFG) begin : g_fpfl_fp
        logic [DW-1:0] e;
        logic          field_q;
        for (genvar w = 0; w < DW; w++) begin : g_w
          assign e[w] = enq_uop[w].dest_fp;
        end
        always_ff @(posedge clk) begin
          if (!rst_n)     field_q <= 1'b0;
          else if (write) field_q <= |(free_hit & e);
        end
        assign {f_dest_fp, f_src1_fp, f_src2_fp} = {field_q, 1'b1, f_src2_en};
      end else begin : g_fpfl_full
        logic [2:0] e [DW], sel, field_q;
        for (genvar w = 0; w < DW; w++) begin : g_w
          assign e[w] = {enq_uop[w].dest_fp, enq_uop[w].src1_fp, enq_uop[w].src2_fp};
        end
        ttg_onehot_mux #(.N(DW), .W(3)) u_m (.sel(free_hit), .data(e), .out(sel));
        always_ff @(posedge clk) begin
          if (!rst_n)     field_q <= '0;
          else if (write) field_q <= sel;
        end
        assign {f_dest_fp, f_src1_fp, f_src2_fp} = field_q;
      end
    end else begin : g_no_fp_fl
      assign {f_dest_fp, f_src1_fp, f_src2_fp} = 3'b0;
    end

    if (IMM_W > 0) begin : g_imm_f
      if (FP_IMM_PACK) begin : g_imm_fp8
        logic [7:0] e [DW], sel, field_q;
        for (genvar w = 0; w < DW; w++) begin : g_w
          assign e[w] = {enq_uop[w].imm[14:12], enq_uop[w].imm[4:0]};
        end
        ttg_onehot_mux #(.N(DW), .W(8)) u_m (.sel(free_hit), .data(e), .out(sel));
        always_ff @(posedge clk) begin
          if (!rst_n)     field_q <= '0;
          else if (write) field_q <= sel;
        end
        assign f_imm = {15'd0, 2'b10, field_q[7:5], f_func7, field_q[4:0]};
      end else if (PACK_CSR_IMM) begin : g_imm_csr32
        logic [31:0] e [DW], sel, field_q;
        for (genvar w = 0; w < DW; w++) begin : g_w
          assign e[w] = (enq_uop[w].op == op_t'(dis_pkg::UOP_CSR))
                        ? {enq_uop[w].csr_idx, 15'd0, enq_uop[w].imm[4:0]}
                        : enq_uop[w].imm;
        end
        ttg_onehot_mux #(.N(DW), .W(32)) u_m (.sel(free_hit), .data(e), .out(sel));
        always_ff @(posedge clk) begin
          if (!rst_n)     field_q <= '0;
          else if (write) field_q <= sel;
        end
        assign f_csr_idx = (f_op == op_t'(dis_pkg::UOP_CSR)) ? field_q[31:20] : '0;
        assign f_imm     = (f_op == op_t'(dis_pkg::UOP_CSR)) ? {27'd0, field_q[4:0]} : field_q;
      end else begin : g_imm_std
        localparam int IW = (IMM_W > 0) ? IMM_W : 1;
        logic [IW-1:0] e [DW], sel, field_q;
        for (genvar w = 0; w < DW; w++) begin : g_w
          assign e[w] = enq_uop[w].imm[IW-1:0];
        end
        ttg_onehot_mux #(.N(DW), .W(IW)) u_m (.sel(free_hit), .data(e), .out(sel));
        always_ff @(posedge clk) begin
          if (!rst_n)     field_q <= '0;
          else if (write) field_q <= sel;
        end
        if (IW == 32) begin : g_i32
          assign f_imm = field_q;
        end else if (IMM_SEXT) begin : g_isext
          assign f_imm = {{(32 - IW){field_q[IW-1]}}, field_q};
        end else begin : g_izext
          assign f_imm = {{(32 - IW){1'b0}}, field_q};
        end
      end
    end else begin : g_no_imm_f
      assign f_imm = 32'd0;
    end

    assign uop = '{
      dest_preg:   f_dest_preg,
      src1_preg:   f_src1_preg,
      src2_preg:   f_src2_preg,
      src3_preg:   f_src3_preg,
      ftq_idx:     f_ftq_idx,
      ftq_offset:  f_ftq_offset,
      is_atomic:   f_is_atomic,
      dest_en:     f_dest_en,
      src1_en:     f_src1_en,
      src2_en:     f_src2_en,
      src3_en:     f_src3_en,
      dest_fp:     f_dest_fp,
      src1_fp:     f_src1_fp,
      src2_fp:     f_src2_fp,
      src1_is_pc:  f_src1_is_pc,
      src2_is_imm: f_src2_is_imm,
      is_word:     f_is_word,
      func3:       f_func3,
      func7:       f_func7,
      imm:         f_imm,
      csr_idx:     f_csr_idx,
      rob_idx:     core_q.rob_idx,
      stq_idx:     f_stq_idx,
      stq_flag:    f_stq_flag,
      ldq_idx:     f_ldq_idx,
      rob_flag:    core_q.rob_flag,
      op:          f_op
    };

    // 2-stage per-source 4-bit L1/L2a-spec masks replace 4-way 9-bit cancel_preg CAMs on ready/select critical path
    /* verilator lint_off UNUSEDSIGNAL */  // spec1/spec2/spec3/rf_rr unused when HAS_SRC1/2/3/HAS_RF_PARK == 0
    logic [LSU_LDU_COUNT-1:0] spec1_t1_v, spec1_t1_d, spec1_t2_v, spec1_t2_d;
    logic [LSU_LDU_COUNT-1:0] spec2_t1_v, spec2_t1_d, spec2_t2_v, spec2_t2_d;
    logic [LSU_LDU_COUNT-1:0] spec3_t1_v, spec3_t1_d, spec3_t2_v, spec3_t2_d;
    /* verilator lint_on UNUSEDSIGNAL */
    logic [LSU_LDU_COUNT-1:0] spec_t1_w, spec_rr_q, spec_rr_d;
    logic [LSU_LDU_COUNT-1:0] cn_port_mask;
    logic [LSU_LDU_COUNT-1:0] enq_spec1_t1_sel, enq_spec2_t1_sel, enq_spec3_t1_sel;
    logic [LSU_LDU_COUNT-1:0] enq_spec1_t2_sel, enq_spec2_t2_sel, enq_spec3_t2_sel;
    logic [LSU_LDU_COUNT-1:0] wake_spec1_m, wake_spec2_m, wake_spec3_m;
    logic [LSU_LDU_COUNT-1:0] wake_l2_1_m, wake_l2_2_m, wake_l2_3_m;
    /* verilator lint_off UNUSEDSIGNAL */  // unused when HAS_RF_PARK == 0 or HAS_SRC1/HAS_SRC2 == 0
    logic [LSU_LDU_COUNT-1:0] wb_l2_1_m, wb_l2_2_m;
    logic                     s1_fast_cn, s2_fast_cn;
    /* verilator lint_on UNUSEDSIGNAL */
    assign cn_port_mask = cancel_valid[LSU_LDU_COUNT-1:0];
    assign spec_t1_w    = spec1_t1_v | spec2_t1_v | spec3_t1_v;

    // Shared per-slot direct LSU L1/L2 + prf_awake[3:0] + WBP[1:0] tag comparators
    /* verilator lint_off UNUSEDSIGNAL */ // waiver: src1/src2/src3 comparators unused when HAS_SRC1/2/3 == 0
    logic [LSU_LDU_COUNT-1:0]     l1_eq1, l2_eq1, l1_eq2, l2_eq2, l1_eq3, l2_eq3;
    logic [LSU_LOAD_WB_WIDTH-1:0] paw_eq1, paw_eq2, paw_eq3;
    logic [1:0]                   wbp_eq1, wbp_eq2, wbp_eq3;
    logic [ALU_NUM-1:0]           slot_fast_only1, slot_fast_only2;
    /* verilator lint_on UNUSEDSIGNAL */
    for (genvar k = 0; k < LSU_LDU_COUNT; k++) begin : g_lsu_eq
      assign l1_eq1[k] = HAS_SRC1 && (uop.src1_preg == lsu_l1_wake_preg[k]);
      assign l2_eq1[k] = HAS_SRC1 && (uop.src1_preg == lsu_l2_wake_preg[k]);
      assign l1_eq2[k] = HAS_SRC2 && (uop.src2_preg == lsu_l1_wake_preg[k]);
      assign l2_eq2[k] = HAS_SRC2 && (uop.src2_preg == lsu_l2_wake_preg[k]);
      assign l1_eq3[k] = HAS_SRC3 && (uop.src3_preg == lsu_l1_wake_preg[k]);
      assign l2_eq3[k] = HAS_SRC3 && (uop.src3_preg == lsu_l2_wake_preg[k]);
    end
    for (genvar k = 0; k < LSU_LOAD_WB_WIDTH; k++) begin : g_paw_eq
      assign paw_eq1[k] = HAS_SRC1 && (uop.src1_preg[INT_W-1:0] == prf_aw_preg_lo[k]);
      assign paw_eq2[k] = HAS_SRC2 && (uop.src2_preg[INT_W-1:0] == prf_aw_preg_lo[k]);
      assign paw_eq3[k] = HAS_SRC3 && (uop.src3_preg[INT_W-1:0] == prf_aw_preg_lo[k]);
    end
    for (genvar k = 0; k < 2; k++) begin : g_wbp_eq
      assign wbp_eq1[k] = HAS_SRC1 && (uop.src1_preg[INT_W-1:0] == wbp_preg_lo[k]);
      assign wbp_eq2[k] = HAS_SRC2 && (uop.src2_preg[INT_W-1:0] == wbp_preg_lo[k]);
      assign wbp_eq3[k] = HAS_SRC3 && (uop.src3_preg[INT_W-1:0] == wbp_preg_lo[k]);
    end

    // ---- src1 wait, wake, and EXU bypass mask (compiled out for IQ_STD) ----
    if (HAS_SRC1) begin : g_s1
      logic               wait1_q, wait1_d;
      logic               s1_cancel, s1_slow, s1_lsu_wake;
      logic               s1_enq_w;
      (* dont_touch = "true" *) logic s1_keep_no_fast;
      /* verilator lint_off UNUSEDSIGNAL */ // waiver: unused for FP-only src1
      logic [ALU_NUM-1:0] s1_fast_match_v;
      /* verilator lint_on UNUSEDSIGNAL */
      if (SRC1_DOM == 1) begin : g_s1_fp
        assign s1_cancel       = HAS_CANCEL ? (|(spec1_t2_v & cn_port_mask)) : 1'b0;
        assign s1_fast_cn      = 1'b0;
        assign s1_slow         = lookup_fp_map(woken_slow_fp, uop.src1_preg);
        assign s1_lsu_wake     = (|(lsu_l1_fp_v & l1_eq1)) || (|(lsu_l2_fp_v & l2_eq1)) ||
                                 (|(prf_aw_fp_v & paw_eq1)) || (|(wbp_fp_v & wbp_eq1));
        assign s1_fast_match_v = '0;
        assign slot_byp1[i]    = '0;
        assign slot_fast_only1 = '0;
      end else begin : g_s1_int
        logic [ALU_NUM-1:0] s1_fast_match, s1_slow_exu_match, enq_byp1_sel, byp1_q, byp1_d, fast_only_byp1;
        logic [ALU_NUM-1:0] s1_byp_no_fast;
        logic               s1_byp_en;
        logic [1:0]         enq_mul1_sel, mul_byp1_q, mul_byp1_d;
        logic               s1_fast_cancel;
        assign s1_slow     = lookup_int_map(woken_slow_int, uop.src1_preg);
        assign s1_lsu_wake = (|(lsu_l1_int_v & l1_eq1)) || (|(lsu_l2_int_v & l2_eq1)) ||
                             (|(prf_aw_int_v & paw_eq1)) || (|(wbp_int_v & wbp_eq1));
        always_comb begin
          s1_slow_exu_match = '0;
          for (int k = 0; k < ALU_NUM; k++)
            s1_fast_match[k] = fast_valid[k] & fast_eq8(fast_preg[k], uop.src1_preg[INT_W-1:0]);
          for (int k = 0; k < 4; k++)
            s1_slow_exu_match[k] = slow_exu_valid[k] && (slow_exu_preg[k] == uop.src1_preg[INT_W-1:0]);
        end
        assign s1_fast_match_v = s1_fast_match;
        ttg_onehot_mux #(.N(DW), .W(ALU_NUM)) u_eb1 (.sel(free_hit), .data(enq_byp1), .out(enq_byp1_sel));
        ttg_onehot_mux #(.N(DW), .W(2))       u_em1 (.sel(free_hit), .data(enq_mul1), .out(enq_mul1_sel));
        // Keep late s1_fast_match at final AO21 gate right before byp1_q D-pin
        assign s1_byp_en      = !write && wait1_c && uop.src1_en && (uop.src1_preg != '0);
        assign s1_byp_no_fast = write ? enq_byp1_sel : (s1_byp_en ? s1_slow_exu_match : '0);
        assign byp1_d         = s1_byp_no_fast | ({ALU_NUM{s1_byp_en}} & s1_fast_match);
        assign mul_byp1_d     = write ? enq_mul1_sel
                                      : (s1_byp_en ? {s1_slow_exu_match[2], s1_slow_exu_match[0]} : 2'b00);
        always_ff @(posedge clk) begin
          if (!rst_n) begin
            byp1_q     <= '0;
            mul_byp1_q <= 2'b00;
          end else begin
            byp1_q     <= byp1_d;
            mul_byp1_q <= mul_byp1_d;
          end
        end
        assign fast_only_byp1  = byp1_q & ~{{(ALU_NUM-3){1'b0}}, mul_byp1_q[1], 1'b0, mul_byp1_q[0]};
        assign slot_fast_only1 = fast_only_byp1;
        assign s1_fast_cancel  = |(fast_only_byp1 & fast_cancel_raw);
        assign s1_fast_cn      = s1_fast_cancel;
        assign s1_cancel       = HAS_CANCEL ? ((|(spec1_t2_v & cn_port_mask)) || s1_fast_cancel) : 1'b0;
        assign slot_byp1[i]    = byp1_q;
      end
      assign wait1_raw       = wait1_q;
      assign s1_cn           = s1_cancel;
      assign wait1_c         = HAS_CANCEL ? (wait1_q || (uop.src1_en && s1_cancel)) : wait1_q;
      assign s1_enq_w        = write && (|(free_hit & enq_wait1_eff));
      assign s1_keep_no_fast = !write && wait1_c && !(s1_slow | s1_lsu_wake | prev_enq_fast1[i]);
      if (SRC1_DOM == 1) begin : g_w1_fp
        assign wait1_d = s1_enq_w | s1_keep_no_fast;
      end else begin : g_w1_int
        // Apply late 6-way ALU fast match via NOR3 -> NAND3 -> NAND2 right at wait1_q FF D-pin
        logic s1_fast_lo_n, s1_fast_hi_n, s1_keep_after_fast_n;
        assign s1_fast_lo_n         = ~(|s1_fast_match_v[2:0]);
        assign s1_fast_hi_n         = ~(|s1_fast_match_v[5:3]);
        assign s1_keep_after_fast_n = ~(s1_keep_no_fast & s1_fast_lo_n & s1_fast_hi_n);
        assign wait1_d              = ~((~s1_enq_w) & s1_keep_after_fast_n);
      end
      always_ff @(posedge clk) begin
        if (!rst_n) wait1_q <= 1'b0;
        else        wait1_q <= wait1_d;
      end
`ifndef SYNTHESIS
      logic s1_lsu_cn_chk, s1_fast_cam_chk;
      assign s1_lsu_cn_chk = HAS_CANCEL ? match_cancel(cancel_valid, cancel_preg, uop.src1_preg) : 1'b0;
      always_comb begin
        s1_fast_cam_chk = 1'b0;
        if (HAS_CANCEL && (SRC1_DOM != 1)) begin
          for (int a = 0; a < ALU_NUM; a++)
            s1_fast_cam_chk = s1_fast_cam_chk || (fast_cancel_valid_chk[a] && (fast_cancel_preg_chk[a] ==
                uop.src1_preg));
        end
      end
      assert property (@(posedge clk) disable iff (!rst_n)
        (valid_q && !old_killed && !flush_all) |->
          (wait1_c == (wait1_q || (uop.src1_en && (s1_lsu_cn_chk || s1_fast_cam_chk)))));
`endif
    end else begin : g_no_s1
      assign wait1_raw       = 1'b0;
      assign s1_cn           = 1'b0;
      assign s1_fast_cn      = 1'b0;
      assign wait1_c         = 1'b0;
      assign slot_byp1[i]    = '0;
      assign slot_fast_only1 = '0;
    end

    // ---- src2 wait, wake, and EXU bypass mask (compiled out for IQ_MEM) ----
    if (HAS_SRC2) begin : g_s2
      logic               wait2_q, wait2_d;
      logic               s2_cancel, s2_slow, s2_lsu_wake;
      logic               s2_enq_w;
      (* dont_touch = "true" *) logic s2_keep_no_fast;
      /* verilator lint_off UNUSEDSIGNAL */ // waiver: unused for FP-only src2
      logic [ALU_NUM-1:0] s2_fast_match_v;
      /* verilator lint_on UNUSEDSIGNAL */
      if (SRC2_DOM == 1) begin : g_s2_fp
        assign s2_cancel       = HAS_CANCEL ? (|(spec2_t2_v & cn_port_mask)) : 1'b0;
        assign s2_fast_cn      = 1'b0;
        assign s2_slow         = lookup_fp_map(woken_slow_fp, uop.src2_preg);
        assign s2_lsu_wake     = (|(lsu_l1_fp_v & l1_eq2)) || (|(lsu_l2_fp_v & l2_eq2)) ||
                                 (|(prf_aw_fp_v & paw_eq2)) || (|(wbp_fp_v & wbp_eq2));
        assign s2_fast_match_v = '0;
        assign slot_byp2[i]    = '0;
        assign slot_fast_only2 = '0;
      end else if (SRC2_DOM == 2) begin : g_s2_both
        logic s2_is_int, s2_fast_cancel;
        logic s2_int_slow, s2_fp_slow, s2_int_lsu, s2_fp_lsu;
        logic [ALU_NUM-1:0] s2_fast_match, s2_slow_exu_match, enq_byp2_sel, byp2_q, byp2_d, fast_only_byp2;
        logic [ALU_NUM-1:0] s2_byp_no_fast;
        logic               s2_byp_en;
        logic [1:0]         enq_mul2_sel, mul_byp2_q, mul_byp2_d;
        assign s2_is_int   = uop.src2_preg < PRF_IDX_WIDTH'(PRF_NUM);
        assign s2_int_slow = lookup_int_map(woken_slow_int, uop.src2_preg);
        assign s2_fp_slow  = lookup_fp_map(woken_slow_fp, uop.src2_preg);
        assign s2_slow     = s2_is_int ? s2_int_slow : s2_fp_slow;
        assign s2_int_lsu  = (|(lsu_l1_int_v & l1_eq2)) || (|(lsu_l2_int_v & l2_eq2)) ||
                             (|(prf_aw_int_v & paw_eq2)) || (|(wbp_int_v & wbp_eq2));
        assign s2_fp_lsu   = (|(lsu_l1_fp_v  & l1_eq2)) || (|(lsu_l2_fp_v  & l2_eq2)) ||
                             (|(prf_aw_fp_v  & paw_eq2)) || (|(wbp_fp_v  & wbp_eq2));
        assign s2_lsu_wake = s2_is_int ? s2_int_lsu : s2_fp_lsu;
        always_comb begin
          s2_slow_exu_match = '0;
          for (int k = 0; k < ALU_NUM; k++)
            s2_fast_match[k] = fast_valid[k] & s2_is_int & fast_eq8(fast_preg[k], uop.src2_preg[INT_W-1:0]);
          for (int k = 0; k < 4; k++)
            s2_slow_exu_match[k] = s2_is_int && slow_exu_valid[k] && (slow_exu_preg[k] == uop.src2_preg[INT_W-1:0]);
        end
        assign s2_fast_match_v = s2_fast_match;
        ttg_onehot_mux #(.N(DW), .W(ALU_NUM)) u_eb2 (.sel(free_hit), .data(enq_byp2), .out(enq_byp2_sel));
        ttg_onehot_mux #(.N(DW), .W(2))       u_em2 (.sel(free_hit), .data(enq_mul2), .out(enq_mul2_sel));
        assign s2_byp_en      = !write && s2_is_int && wait2_c && uop.src2_en && (uop.src2_preg != '0);
        assign s2_byp_no_fast = write ? enq_byp2_sel : (s2_byp_en ? s2_slow_exu_match : '0);
        assign byp2_d         = s2_byp_no_fast | ({ALU_NUM{s2_byp_en}} & s2_fast_match);
        assign mul_byp2_d     = write ? enq_mul2_sel
                                      : (s2_byp_en ? {s2_slow_exu_match[2], s2_slow_exu_match[0]} : 2'b00);
        always_ff @(posedge clk) begin
          if (!rst_n) begin
            byp2_q     <= '0;
            mul_byp2_q <= 2'b00;
          end else begin
            byp2_q     <= byp2_d;
            mul_byp2_q <= mul_byp2_d;
          end
        end
        assign fast_only_byp2  = byp2_q & ~{{(ALU_NUM-3){1'b0}}, mul_byp2_q[1], 1'b0, mul_byp2_q[0]};
        assign slot_fast_only2 = fast_only_byp2;
        assign s2_fast_cancel  = |(fast_only_byp2 & fast_cancel_raw);
        assign s2_fast_cn      = s2_fast_cancel;
        assign s2_cancel       = HAS_CANCEL ? ((|(spec2_t2_v & cn_port_mask)) || s2_fast_cancel) : 1'b0;
        assign slot_byp2[i]    = byp2_q;
      end else begin : g_s2_int
        logic [ALU_NUM-1:0] s2_fast_match, s2_slow_exu_match, enq_byp2_sel, byp2_q, byp2_d, fast_only_byp2;
        logic [ALU_NUM-1:0] s2_byp_no_fast;
        logic               s2_byp_en;
        logic [1:0]         enq_mul2_sel, mul_byp2_q, mul_byp2_d;
        logic               s2_fast_cancel;
        assign s2_slow     = lookup_int_map(woken_slow_int, uop.src2_preg);
        assign s2_lsu_wake = (|(lsu_l1_int_v & l1_eq2)) || (|(lsu_l2_int_v & l2_eq2)) ||
                             (|(prf_aw_int_v & paw_eq2)) || (|(wbp_int_v & wbp_eq2));
        always_comb begin
          s2_slow_exu_match = '0;
          for (int k = 0; k < ALU_NUM; k++)
            s2_fast_match[k] = fast_valid[k] & fast_eq8(fast_preg[k], uop.src2_preg[INT_W-1:0]);
          for (int k = 0; k < 4; k++)
            s2_slow_exu_match[k] = slow_exu_valid[k] && (slow_exu_preg[k] == uop.src2_preg[INT_W-1:0]);
        end
        assign s2_fast_match_v = s2_fast_match;
        ttg_onehot_mux #(.N(DW), .W(ALU_NUM)) u_eb2 (.sel(free_hit), .data(enq_byp2), .out(enq_byp2_sel));
        ttg_onehot_mux #(.N(DW), .W(2))       u_em2 (.sel(free_hit), .data(enq_mul2), .out(enq_mul2_sel));
        assign s2_byp_en      = !write && wait2_c && uop.src2_en && (uop.src2_preg != '0);
        assign s2_byp_no_fast = write ? enq_byp2_sel : (s2_byp_en ? s2_slow_exu_match : '0);
        assign byp2_d         = s2_byp_no_fast | ({ALU_NUM{s2_byp_en}} & s2_fast_match);
        assign mul_byp2_d     = write ? enq_mul2_sel
                                      : (s2_byp_en ? {s2_slow_exu_match[2], s2_slow_exu_match[0]} : 2'b00);
        always_ff @(posedge clk) begin
          if (!rst_n) begin
            byp2_q     <= '0;
            mul_byp2_q <= 2'b00;
          end else begin
            byp2_q     <= byp2_d;
            mul_byp2_q <= mul_byp2_d;
          end
        end
        assign fast_only_byp2  = byp2_q & ~{{(ALU_NUM-3){1'b0}}, mul_byp2_q[1], 1'b0, mul_byp2_q[0]};
        assign slot_fast_only2 = fast_only_byp2;
        assign s2_fast_cancel  = |(fast_only_byp2 & fast_cancel_raw);
        assign s2_fast_cn      = s2_fast_cancel;
        assign s2_cancel       = HAS_CANCEL ? ((|(spec2_t2_v & cn_port_mask)) || s2_fast_cancel) : 1'b0;
        assign slot_byp2[i]    = byp2_q;
      end
      assign wait2_raw       = wait2_q;
      assign s2_cn           = s2_cancel;
      assign wait2_c         = HAS_CANCEL ? (wait2_q || (uop.src2_en && s2_cancel)) : wait2_q;
      assign s2_enq_w        = write && (|(free_hit & enq_wait2_eff));
      assign s2_keep_no_fast = !write && wait2_c && !(s2_slow | s2_lsu_wake | prev_enq_fast2[i]);
      if (SRC2_DOM == 1) begin : g_w2_fp
        assign wait2_d = s2_enq_w | s2_keep_no_fast;
      end else begin : g_w2_int
        logic s2_fast_lo_n, s2_fast_hi_n, s2_keep_after_fast_n;
        assign s2_fast_lo_n         = ~(|s2_fast_match_v[2:0]);
        assign s2_fast_hi_n         = ~(|s2_fast_match_v[5:3]);
        assign s2_keep_after_fast_n = ~(s2_keep_no_fast & s2_fast_lo_n & s2_fast_hi_n);
        assign wait2_d              = ~((~s2_enq_w) & s2_keep_after_fast_n);
      end
      always_ff @(posedge clk) begin
        if (!rst_n) wait2_q <= 1'b0;
        else        wait2_q <= wait2_d;
      end
`ifndef SYNTHESIS
      logic s2_lsu_cn_chk, s2_fast_cam_chk;
      assign s2_lsu_cn_chk = HAS_CANCEL ? match_cancel(cancel_valid, cancel_preg, uop.src2_preg) : 1'b0;
      always_comb begin
        s2_fast_cam_chk = 1'b0;
        if (HAS_CANCEL && (SRC2_DOM != 1)) begin
          for (int a = 0; a < ALU_NUM; a++)
            s2_fast_cam_chk = s2_fast_cam_chk || (fast_cancel_valid_chk[a] && (fast_cancel_preg_chk[a] ==
                uop.src2_preg));
        end
      end
      assert property (@(posedge clk) disable iff (!rst_n)
        (valid_q && !old_killed && !flush_all) |->
          (wait2_c == (wait2_q || (uop.src2_en && (s2_lsu_cn_chk || s2_fast_cam_chk)))));
`endif
    end else begin : g_no_s2
      assign wait2_raw       = 1'b0;
      assign s2_cn           = 1'b0;
      assign s2_fast_cn      = 1'b0;
      assign wait2_c         = 1'b0;
      assign slot_byp2[i]    = '0;
      assign slot_fast_only2 = '0;
    end

    // ---- src3 wait & wake (FP queue only, FP domain only, no fast wake-up) ----
    if (HAS_SRC3) begin : g_s3
      logic wait3_q, wait3_d;
      logic s3_cancel, s3_slow, s3_lsu_wake;
      assign s3_cancel   = HAS_CANCEL ? (|(spec3_t2_v & cn_port_mask)) : 1'b0;
      assign s3_slow     = lookup_fp_map(woken_slow_fp, uop.src3_preg);
      assign s3_lsu_wake = (|(lsu_l1_fp_v & l1_eq3)) || (|(lsu_l2_fp_v & l2_eq3)) ||
                           (|(prf_aw_fp_v & paw_eq3)) || (|(wbp_fp_v & wbp_eq3));
      assign wait3_raw   = wait3_q;
      assign s3_cn       = s3_cancel;
      assign wait3_c     = HAS_CANCEL ? (wait3_q || (uop.src3_en && s3_cancel)) : wait3_q;
      assign wait3_d     = write ? |(free_hit & enq_wait3_eff) : ((wait3_c & ~s3_slow) & ~s3_lsu_wake);
      always_ff @(posedge clk) begin
        if (!rst_n) wait3_q <= 1'b0;
        else        wait3_q <= wait3_d;
      end
    end else begin : g_no_s3
      assign wait3_raw = 1'b0;
      assign s3_cn     = 1'b0;
      assign wait3_c   = 1'b0;
    end

    logic enq_killed_hit;
    logic rr_active_q, rr_active_d, rr_active, rr_cancelled, rr_retired;
    /* verilator lint_off UNUSEDSIGNAL */ // waiver: park_rr used only by `ifndef SYNTHESIS SVA
    logic park_rr;
    /* verilator lint_on UNUSEDSIGNAL */
    logic [NP-1:0] rf_rr_v, grant_port_oh;
    /* verilator lint_off UNUSEDSIGNAL */  // waiver: rf_rr_d unused when HAS_RF_PARK == 0 (IQ_FP)
    logic [NP-1:0] rf_rr_d;
    /* verilator lint_on UNUSEDSIGNAL */
    logic s1_lsubyp, s2_lsubyp, s3_lsubyp, need_rf_park;

    for (genvar p = 0; p < NP; p++) begin : g_gp
      assign grant_port_oh[p] = granted_by_port[p][i];
    end
    assign s1_lsubyp = HAS_SRC1 ? (|spec1_t1_v) : 1'b0;
    assign s2_lsubyp = HAS_SRC2 ? (|spec2_t1_v) : 1'b0;
    assign s3_lsubyp = HAS_SRC3 ? (|spec3_t1_v) : 1'b0;
    if (HAS_RF_PARK && IS_FP_CFG) begin : g_rf_park_fp
      // EXP-121 2B x 4R banked FP PRF: IQ_FP parks whenever any enabled FP source is not L1-LSU bypassed
      logic s1_fp_rf, s2_fp_rf, s3_fp_rf;
      assign s1_fp_rf       = uop.src1_en && uop.src1_fp && !s1_lsubyp;
      assign s2_fp_rf       = uop.src2_en && uop.src2_fp && !s2_lsubyp;
      assign s3_fp_rf       = uop.src3_en && !s3_lsubyp;
      assign need_rf_park   = s1_fp_rf || s2_fp_rf || s3_fp_rf;
      assign slot_wbbyp1[i] = 1'b0;
      assign slot_wbbyp2[i] = 1'b0;
    end else if (HAS_RF_PARK) begin : g_rf_park
      logic s1_rf, s2_rf, s2_fp_rf, s1_int_ok, s2_int_ok;
      assign s1_int_ok = HAS_SRC1 && uop.src1_en && (uop.src1_preg != '0) && (uop.src1_preg < PRF_IDX_WIDTH'(PRF_NUM));
      assign s2_int_ok = HAS_SRC2 && uop.src2_en && (uop.src2_preg != '0) && (uop.src2_preg < PRF_IDX_WIDTH'(PRF_NUM));
      assign s1_rf = s1_int_ok && !(|slot_byp1[i]) && !s1_lsubyp;
      assign s2_rf = s2_int_ok && !(|slot_byp2[i]) && !s2_lsubyp;
      assign s2_fp_rf = IS_STD_CFG && uop.src2_en && uop.src2_fp && !s2_lsubyp;
      assign need_rf_park = s1_rf || s2_rf || s2_fp_rf;
      if (HAS_SRC1) begin : g_wb1
        logic wb_s1_slow, wbbyp1_q, wbbyp1_d;
        always_comb begin
          wb_s1_slow = 1'b0;
          for (int k = 0; k < 2; k++)
            wb_s1_slow = wb_s1_slow || (wb_slow_valid[k] && (uop.src1_preg[INT_W-1:0] == wb_slow_preg[k]));
        end
        assign wbbyp1_d = write ? |(free_hit & enq_wbbyp1)
                                : (s1_int_ok && (((|slot_byp1[i]) && !s1_fast_cn) ||
                                                 (|spec1_t1_v) || (|wb_l2_1_m) || wb_s1_slow ||
                                                 prev_enq_fast1[i]));
        always_ff @(posedge clk) begin
          if (!rst_n) wbbyp1_q <= 1'b0;
          else        wbbyp1_q <= wbbyp1_d;
        end
        assign slot_wbbyp1[i] = wbbyp1_q;
      end else begin : g_no_wb1
        assign slot_wbbyp1[i] = 1'b0;
      end
      if (HAS_SRC2) begin : g_wb2
        logic wb_s2_slow, wbbyp2_q, wbbyp2_d;
        always_comb begin
          wb_s2_slow = 1'b0;
          for (int k = 0; k < 2; k++)
            wb_s2_slow = wb_s2_slow || (wb_slow_valid[k] && (uop.src2_preg[INT_W-1:0] == wb_slow_preg[k]));
        end
        assign wbbyp2_d = write ? |(free_hit & enq_wbbyp2)
                                : (s2_int_ok && (((|slot_byp2[i]) && !s2_fast_cn) ||
                                                 (|spec2_t1_v) || (|wb_l2_2_m) || wb_s2_slow ||
                                                 prev_enq_fast2[i]));
        always_ff @(posedge clk) begin
          if (!rst_n) wbbyp2_q <= 1'b0;
          else        wbbyp2_q <= wbbyp2_d;
        end
        assign slot_wbbyp2[i] = wbbyp2_q;
      end else begin : g_no_wb2
        assign slot_wbbyp2[i] = 1'b0;
      end
    end else begin : g_no_rf_park
      assign need_rf_park   = 1'b0;
      assign slot_wbbyp1[i] = 1'b0;
      assign slot_wbbyp2[i] = 1'b0;
    end

    ttg_onehot_mux #(.N(DW), .W(LSU_LDU_COUNT)) u_et1_1 (.sel(free_hit), .data(enq_spec1_t1), .out(enq_spec1_t1_sel));
    ttg_onehot_mux #(.N(DW), .W(LSU_LDU_COUNT)) u_et1_2 (.sel(free_hit), .data(enq_spec2_t1), .out(enq_spec2_t1_sel));
    ttg_onehot_mux #(.N(DW), .W(LSU_LDU_COUNT)) u_et1_3 (.sel(free_hit), .data(enq_spec3_t1), .out(enq_spec3_t1_sel));
    ttg_onehot_mux #(.N(DW), .W(LSU_LDU_COUNT)) u_et2_1 (.sel(free_hit), .data(enq_spec1_t2), .out(enq_spec1_t2_sel));
    ttg_onehot_mux #(.N(DW), .W(LSU_LDU_COUNT)) u_et2_2 (.sel(free_hit), .data(enq_spec2_t2), .out(enq_spec2_t2_sel));
    ttg_onehot_mux #(.N(DW), .W(LSU_LDU_COUNT)) u_et2_3 (.sel(free_hit), .data(enq_spec3_t2), .out(enq_spec3_t2_sel));

    // RR-stage speculative/RF-park state: pure-FF rr_active_q replaces 7-input OR in slot_ready (saves 2 lv!).
    assign rr_active    = rr_active_q;
    assign rr_cancelled = (|(spec_rr_q & cn_port_mask)) || (HAS_RF_PARK && (|(rf_rr_v & rf_cn_mask)));
    assign rr_retired   = rr_active_q && !rr_cancelled;

    // Ref: IssueQueue::enqueue / comb_wakeup / commit_issue / flush_br / clear_br / flush_all
    // Evaluate branch kill in parallel with u_alloc / u_new (enq_killed per lane, old_killed from core_q)
    always_comb begin
      enq_killed_hit = |(free_hit & enq_killed);
      old_killed     = flush_br && ttg_rob_younger(core_q.rob_idx, core_q.rob_flag, flush_rob_idx, flush_rob_flag);
      park_rr        = issue_clear[i] && ((|spec_t1_w) || need_rf_park);
      valid_d        = ((write && !enq_killed_hit) ||
                        (valid_q && !old_killed && !(issue_clear[i] && !((|spec_t1_w) || need_rf_park)) &&
                         !rr_retired)) && !flush_all;
      spec_rr_d      = (flush_all || old_killed || write || rr_active)
                       ? '0 : ((issue_clear[i] && (|spec_t1_w)) ? spec_t1_w : '0);
      rf_rr_d        = (!HAS_RF_PARK || flush_all || old_killed || write || rr_active)
                       ? '0 : ((issue_clear[i] && need_rf_park) ? grant_port_oh : '0);
      rr_active_d    = !(flush_all || old_killed || write || rr_active) &&
                       issue_clear[i] && ((|spec_t1_w) || (HAS_RF_PARK && need_rf_park));
      for (int k = 0; k < LSU_LDU_COUNT; k++) begin
        logic l2_hit1, l2_hit2;
        l2_hit1 = HAS_SRC1 && uop.src1_en && l2_eq1[k];
        l2_hit2 = HAS_SRC2 && uop.src2_en && l2_eq2[k];
        wake_spec1_m[k] = HAS_SRC1 && lsu_l1_wake_valid[k] && wait1_c && uop.src1_en && l1_eq1[k];
        wake_spec2_m[k] = HAS_SRC2 && lsu_l1_wake_valid[k] && wait2_c && uop.src2_en && l1_eq2[k];
        wake_spec3_m[k] = HAS_SRC3 && lsu_l1_wake_valid[k] && wait3_c && uop.src3_en && l1_eq3[k];
        wake_l2_1_m[k]  = HAS_SRC1 && lsu_l2_wake_valid[k] && wait1_c && l2_hit1;
        wake_l2_2_m[k]  = HAS_SRC2 && lsu_l2_wake_valid[k] && wait2_c && l2_hit2;
        wake_l2_3_m[k]  = HAS_SRC3 && lsu_l2_wake_valid[k] && wait3_c && uop.src3_en && l2_eq3[k];
        wb_l2_1_m[k]    = lsu_l2_int_v[k] && l2_hit1;
        wb_l2_2_m[k]    = lsu_l2_int_v[k] && l2_hit2;
      end
      // Empty slots (valid_d==0) are never read and always overwritten on write; park_rr implies
      // issue_clear -> slot_ready & !slot_cn -> wait*_c==0 -> wake_spec*_m==0 (SVA-checked).
      // Omitting dead !valid_d / park_rr severs u_gate -> valid_d -> spec*_t{1,2}_q cross-IQ wall.
      spec1_t1_d = !HAS_SRC1 ? '0 : (write ? enq_spec1_t1_sel : wake_spec1_m);
      spec2_t1_d = !HAS_SRC2 ? '0 : (write ? enq_spec2_t1_sel : wake_spec2_m);
      spec3_t1_d = !HAS_SRC3 ? '0 : (write ? enq_spec3_t1_sel : wake_spec3_m);
      spec1_t2_d = !HAS_SRC1 ? '0 : (write ? enq_spec1_t2_sel : (spec1_t1_v | wake_l2_1_m));
      spec2_t2_d = !HAS_SRC2 ? '0 : (write ? enq_spec2_t2_sel : (spec2_t1_v | wake_l2_2_m));
      spec3_t2_d = !HAS_SRC3 ? '0 : (write ? enq_spec3_t2_sel : (spec3_t1_v | wake_l2_3_m));
    end
`ifndef SYNTHESIS
    always_ff @(posedge clk) if (rst_n) begin
      assert (rr_active_q == ((|spec_rr_q) || (HAS_RF_PARK && (|rf_rr_v))))
        else $error("isu_iq_store: rr_active_q=%b != (|spec_rr_q | |rf_rr_v) slot=%0d", rr_active_q, i);
      if (park_rr) begin
        assert ((wake_spec1_m == '0) && (wake_spec2_m == '0) && (wake_spec3_m == '0))
          else $error("isu_iq_store: park_rr set with nonzero wake_spec_m slot=%0d", i);
      end
    end
`endif

    always_ff @(posedge clk) begin
      if (!rst_n) begin
        valid_q     <= 1'b0;
        core_q      <= '0;
        spec_rr_q   <= '0;
        rr_active_q <= 1'b0;
      end else begin
        valid_q     <= valid_d;
        if (write) core_q <= iq_core_t'(new_core);
        spec_rr_q   <= spec_rr_d;
        rr_active_q <= rr_active_d;
      end
    end

    // Guard const-0 spec1/spec2/spec3/rf_rr FFs with generate-if
    if (HAS_SRC1) begin : g_spec1_ff
      logic [LSU_LDU_COUNT-1:0] spec1_t1_q, spec1_t2_q;
      always_ff @(posedge clk) begin
        if (!rst_n) begin
          spec1_t1_q <= '0;
          spec1_t2_q <= '0;
        end else begin
          spec1_t1_q <= spec1_t1_d;
          spec1_t2_q <= spec1_t2_d;
        end
      end
      assign spec1_t1_v = spec1_t1_q;
      assign spec1_t2_v = spec1_t2_q;
    end else begin : g_no_spec1_ff
      assign spec1_t1_v = '0;
      assign spec1_t2_v = '0;
    end
    if (HAS_SRC2) begin : g_spec2_ff
      logic [LSU_LDU_COUNT-1:0] spec2_t1_q, spec2_t2_q;
      always_ff @(posedge clk) begin
        if (!rst_n) begin
          spec2_t1_q <= '0;
          spec2_t2_q <= '0;
        end else begin
          spec2_t1_q <= spec2_t1_d;
          spec2_t2_q <= spec2_t2_d;
        end
      end
      assign spec2_t1_v = spec2_t1_q;
      assign spec2_t2_v = spec2_t2_q;
    end else begin : g_no_spec2_ff
      assign spec2_t1_v = '0;
      assign spec2_t2_v = '0;
    end

    if (HAS_SRC3) begin : g_spec3_ff
      logic [LSU_LDU_COUNT-1:0] spec3_t1_q, spec3_t2_q;
      always_ff @(posedge clk) begin
        if (!rst_n) begin
          spec3_t1_q <= '0;
          spec3_t2_q <= '0;
        end else begin
          spec3_t1_q <= spec3_t1_d;
          spec3_t2_q <= spec3_t2_d;
        end
      end
      assign spec3_t1_v = spec3_t1_q;
      assign spec3_t2_v = spec3_t2_q;
    end else begin : g_no_spec3_ff
      assign spec3_t1_v = '0;
      assign spec3_t2_v = '0;
    end

    if (HAS_RF_PARK) begin : g_rfrr_ff
      logic [NP-1:0] rf_rr_q;
      always_ff @(posedge clk) begin
        if (!rst_n) rf_rr_q <= '0;
        else        rf_rr_q <= rf_rr_d;
      end
      assign rf_rr_v = rf_rr_q;
    end else begin : g_no_rfrr_ff
      assign rf_rr_v = '0;
    end

    assign slot_valid[i]   = valid_q;
    assign slot_rr_ret[i]  = valid_q && rr_retired;
    assign slot_surv_br[i] = valid_q && !old_killed && !rr_retired;
    assign slot_ready[i]   = valid_q && !rr_active && !wait1_raw && !wait2_raw && !wait3_raw;
    assign slot_cn[i]      = HAS_CANCEL
                             ? ((HAS_SRC1 && uop.src1_en && s1_cn) ||
                                (HAS_SRC2 && uop.src2_en && s2_cn) ||
                                (HAS_SRC3 && uop.src3_en && s3_cn))
                             : 1'b0;
    // Pre-computed pure-FF per-slot cancel masks (direct spec*_t2_v + folded ALU grandchild mask)
    logic [LSU_LDU_COUNT-1:0] slot_lsu_cn_m;
    logic [ALU_NUM-1:0]       slot_fast_cn_m;
    assign slot_lsu_cn_m  = HAS_CANCEL
                            ? (((HAS_SRC1 && uop.src1_en) ? spec1_t2_v : '0) |
                               ((HAS_SRC2 && uop.src2_en) ? spec2_t2_v : '0) |
                               ((HAS_SRC3 && uop.src3_en) ? spec3_t2_v : '0))
                            : '0;
    assign slot_fast_cn_m = HAS_CANCEL
                            ? (((HAS_SRC1 && (SRC1_DOM != 1) && uop.src1_en) ? slot_fast_only1 : '0) |
                               ((HAS_SRC2 && (SRC2_DOM != 1) && uop.src2_en) ? slot_fast_only2 : '0))
                            : '0;
    for (genvar k = 0; k < LSU_LDU_COUNT; k++) begin : g_cn_lsu
      assign slot_cn_lsu_eff[i][k] = slot_lsu_cn_m[k] | (|(slot_fast_cn_m & alu_lsu_cn_col[k]));
    end
    assign slot_cn_rf_eff[i] = slot_fast_cn_m & fast_spec_rf_en;
    assign slot_uop[i]     = uop;
    assign slot_spec_t1[i] = spec_t1_w;
    assign slot_lsubyp1[i] = s1_lsubyp;
    assign slot_lsubyp2[i] = s2_lsubyp;
    assign slot_lsubyp3[i] = s3_lsubyp;
    assign slot_rf_park[i] = need_rf_park;

`ifndef SYNTHESIS
    if (i == 0) begin : g_f10_sva
      for (genvar w = 0; w < DW; w++) begin : g_w
        if (IS_LD_CFG) begin : g_sva_ld
          assert property (@(posedge clk) disable iff (!rst_n)
            enq_valid[w] |-> (enq_uop[w].op == op_t'(dis_pkg::UOP_LOAD) && enq_uop[w].src1_en &&
                              !enq_uop[w].src1_fp && !enq_uop[w].src2_fp &&
                              enq_uop[w].src1_preg < PRF_IDX_WIDTH'(PRF_NUM) &&
                              (!enq_uop[w].is_atomic || (enq_uop[w].func7[6:2] == dis_pkg::AMO_LR))));
        end
        if (IS_STA_CFG) begin : g_sva_sta
          assert property (@(posedge clk) disable iff (!rst_n)
            enq_valid[w] |-> (enq_uop[w].op == op_t'(dis_pkg::UOP_STA) && enq_uop[w].src1_en &&
                              !enq_uop[w].src2_en && !enq_uop[w].dest_fp && !enq_uop[w].src1_fp &&
                              enq_uop[w].src1_preg < PRF_IDX_WIDTH'(PRF_NUM) &&
                              (!enq_uop[w].dest_en || enq_uop[w].dest_preg < PRF_IDX_WIDTH'(PRF_NUM))))
            else $error("[isu_iq_store g_sva_sta w=%0d] op=%0d s1en=%0d s2en=%0d fp=%b%b%b s1p=%0d den=%0d dp=%0d",
                        w, enq_uop[w].op, enq_uop[w].src1_en, enq_uop[w].src2_en,
                        enq_uop[w].dest_fp, enq_uop[w].src1_fp, enq_uop[w].src2_fp,
                        enq_uop[w].src1_preg, enq_uop[w].dest_en, enq_uop[w].dest_preg);
        end
        if (IS_STD_CFG) begin : g_sva_std
          assert property (@(posedge clk) disable iff (!rst_n)
            enq_valid[w] |-> (enq_uop[w].op == op_t'(dis_pkg::UOP_STD) &&
                              !enq_uop[w].dest_fp && !enq_uop[w].src1_fp &&
                              !enq_uop[w].src1_en && !enq_uop[w].is_atomic));
        end
        if (IS_FP_CFG) begin : g_sva_fp
          assert property (@(posedge clk) disable iff (!rst_n)
            enq_valid[w] |-> ((enq_uop[w].op == op_t'(dis_pkg::UOP_FMA) ||
                               enq_uop[w].op == op_t'(dis_pkg::UOP_FMISC) ||
                               enq_uop[w].op == op_t'(dis_pkg::UOP_FDIV)) &&
                              enq_uop[w].src1_fp && (enq_uop[w].src2_fp == enq_uop[w].src2_en) &&
                              (!enq_uop[w].src1_en || enq_uop[w].src1_preg >= PRF_IDX_WIDTH'(FP_TAG_BASE)) &&
                              (!enq_uop[w].src2_en || enq_uop[w].src2_preg >= PRF_IDX_WIDTH'(FP_TAG_BASE)) &&
                              (!enq_uop[w].src3_en || enq_uop[w].src3_preg >= PRF_IDX_WIDTH'(FP_TAG_BASE))));
          if (FP_IMM_PACK) begin : g_sva_fpimm
            assert property (@(posedge clk) disable iff (!rst_n)
              enq_valid[w] |-> (enq_uop[w].imm[16:15] == 2'b10 &&
                                enq_uop[w].imm[11:5] == enq_uop[w].func7));
          end
        end
        if (IS_INT0_CFG) begin : g_sva_int0
          assert property (@(posedge clk) disable iff (!rst_n)
            enq_valid[w] |-> ((!enq_uop[w].src1_en || enq_uop[w].src1_preg < PRF_IDX_WIDTH'(PRF_NUM)) &&
                              (!enq_uop[w].src2_en || enq_uop[w].src2_preg < PRF_IDX_WIDTH'(PRF_NUM)) &&
                              (!enq_uop[w].dest_en || enq_uop[w].dest_preg < PRF_IDX_WIDTH'(PRF_NUM))));
          if (PACK_CSR_IMM) begin : g_sva_csr
            assert property (@(posedge clk) disable iff (!rst_n)
              (enq_valid[w] && enq_uop[w].op == op_t'(dis_pkg::UOP_CSR)) |->
                (enq_uop[w].imm[31:5] == '0));
          end
        end
        if (IS_INT1_CFG) begin : g_sva_int1
          assert property (@(posedge clk) disable iff (!rst_n)
            enq_valid[w] |-> (!enq_uop[w].src1_fp && !enq_uop[w].src2_fp &&
                              (!enq_uop[w].src1_en || enq_uop[w].src1_preg < PRF_IDX_WIDTH'(PRF_NUM)) &&
                              (!enq_uop[w].src2_en || enq_uop[w].src2_preg < PRF_IDX_WIDTH'(PRF_NUM))));
        end
      end
    end
`endif
  end

endmodule

`default_nettype wire
