// Ref: back-end/include/IssueQueue.h  class IssueQueue  (enqueue, wake-up, schedule, issue commit, flush)
`default_nettype none

// One issue queue: parameterised by depth, enqueue lanes and its physical issue ports.
module isu_iq
  import ttg_cfg_pkg::*;
  import isu_pkg::*, ttg_util_pkg::ttg_rob_younger;
#(
  parameter int SIZE      = 64,
  parameter int DW        = IQ_DISPATCH_WIDTH,
  parameter int NP        = 4,
  parameter int QID       = 0,   // issue queue number (its ports: isu_pkg iq_port)
  parameter bit AGE_EN    = 1'b0,   // the oldest-on-first-port select (isu_iq_select)
  parameter bit CAP_READY = 1'b1,   // 1: cap ready_num at DW (INT/STD/FP); 0: full 0..SIZE (LD0/LD1/STA)
  parameter bit HAS_SRC1  = (QID != IQ_STD),
  parameter bit HAS_SRC2  = 1'b1,
  parameter bit HAS_SRC3  = 1'b0,
  parameter bit HAS_CANCEL = 1'b0,
  parameter int SRC1_DOM  = 0,      // 0 = INT, 1 = FP
  parameter int SRC2_DOM  = 0,      // 0 = INT, 1 = FP, 2 = BOTH
  parameter int FP_TAGS    = FPRF_NUM,
  parameter int INT_W      = $clog2(PRF_NUM),
  parameter int CANCEL_N   = LSU_LDU_COUNT,
  parameter int SLOW_INT_N = 17
) (
  input  logic                     clk,
  input  logic                     rst_n,
  input  logic [DW-1:0]            enq_valid,
  input  isu_enq_t                 enq [DW],
  input  logic [PRF_NUM-1:0]       woken_slow_int,
  input  logic [FP_TAGS-1:0]       woken_slow_fp,
  /* verilator lint_off UNUSEDSIGNAL */   // waiver: domain/IQ-specific wake & RF-park inputs unused in some IQ types
  input  logic [SLOW_INT_N-1:0]    slow_int_enq_v,
  input  logic [INT_W-1:0]         slow_int_enq_p  [SLOW_INT_N],
  input  logic [LSU_LDU_COUNT-1:0] lsu_l1_int_v,
  input  logic [LSU_LDU_COUNT-1:0] lsu_l1_fp_v,
  input  logic [LSU_LDU_COUNT-1:0] lsu_l2_int_v,
  input  logic [LSU_LDU_COUNT-1:0] lsu_l2_fp_v,
  // Direct 8-bit CAM channels for late prf_awake[3:0] + LSU WBP[1:0] (bypass u_wake_int / u_wake_fp)
  input  logic [LSU_LOAD_WB_WIDTH-1:0] prf_aw_int_v,
  input  logic [LSU_LOAD_WB_WIDTH-1:0] prf_aw_fp_v,
  input  logic [INT_W-1:0]             prf_aw_preg_lo [LSU_LOAD_WB_WIDTH],
  input  logic [1:0]                   wbp_int_v,
  input  logic [1:0]                   wbp_fp_v,
  input  logic [INT_W-1:0]             wbp_preg_lo [2],
  input  logic [1:0]               wb_slow_valid,
  input  logic [INT_W-1:0]         wb_slow_preg    [2],
  input  logic [FAST_UNITS-1:0]    fast_prev_valid,
  input  logic [INT_W-1:0]         fast_prev_preg  [FAST_UNITS],
  input  logic [MUL_UNITS-1:0]     mul_prev_valid,
  input  logic [PRF_IDX_WIDTH-1:0] mul_prev_preg   [MUL_UNITS],
  /* verilator lint_on UNUSEDSIGNAL */
  input  logic [LSU_LDU_COUNT-1:0] lsu_l1_wake_valid,
  input  logic [PRF_IDX_WIDTH-1:0] lsu_l1_wake_preg [LSU_LDU_COUNT],
  input  logic [LSU_LDU_COUNT-1:0] lsu_l2_wake_valid,
  input  logic [PRF_IDX_WIDTH-1:0] lsu_l2_wake_preg [LSU_LDU_COUNT],
  input  logic [LSU_LDU_COUNT-1:0] lsu_l1_prev_valid,
  input  logic [PRF_IDX_WIDTH-1:0] lsu_l1_prev_preg [LSU_LDU_COUNT],
  input  logic [MUL_UNITS-1:0]     mul_exu_valid,
  input  logic [INT_W-1:0]         mul_exu_preg [MUL_UNITS],
  input  logic [FAST_UNITS-1:0]    fast_valid,
  input  logic [INT_W-1:0]         fast_preg [FAST_UNITS],
  input  logic [CANCEL_N-1:0]      cancel_valid,          // wrong L1-spec load
  input  logic [PRF_IDX_WIDTH-1:0] cancel_preg [CANCEL_N],
  input  logic [ALU_NUM-1:0]       fast_cancel_raw,       // ALU grandchild cancel (fast-only byp match)
  input  logic [LSU_LDU_COUNT-1:0] fast_spec_lsu_mask [ALU_NUM], // pure-FF ALU->LSU cancel mask
  input  logic [ALU_NUM-1:0]       fast_spec_rf_en,              // pure-FF ALU->RF cancel enable
  input  logic [ALU_NUM-1:0]       alu_rf_cancel,                // ALU ports RR-stage RF cancel
  input  logic [ALU_NUM-1:0]       fast_cancel_valid_chk, // simulation SVA oracle only
  input  logic [PRF_IDX_WIDTH-1:0] fast_cancel_preg_chk [ALU_NUM],
  input  logic [NP-1:0]            rf_cn_mask,            // per-local-port RR-stage PRF bank cancel
  input  logic [NP-1:0]            gate_ok,               // FP write-port gate (isu_fp_gate); 1 for ports without one
  // waiver: a queue whose ports have no blockable class (memory, STD, BR) does not read it
  /* verilator lint_off UNUSEDSIGNAL */
  // per port and completion class: the completion cycle is free (EXP-046)
  input  logic [WB_NCLS-1:0]       cls_free [NP],
  input  logic [6:0]               fp_free1_cls,    // registered per-class (4..10) busy_q[lat-1] < 2 from isu_fp_gate
  input  logic [1:0]               ld_budget,       // IQ_LD0/LD1 per-bank ReplayQueue load credit (0..2)
  input  logic                     ld_head_bypass,  // IQ_LD0/LD1 emergency bypass for head_incomplete_rob_idx
  input  logic [ROB_IDX_WIDTH-1:0] ld_head_rob_idx,
  /* verilator lint_on UNUSEDSIGNAL */
  input  logic                     issue_block,     // rob flush or misprediction this cycle
  input  logic                     flush_all,
  input  logic                     flush_br,
  input  logic [ROB_IDX_WIDTH-1:0] flush_rob_idx,
  input  logic                     flush_rob_flag,
  output logic [READY_NUM_W-1:0]   ready_num,       // registered free-slot count reported to dispatch
  output logic [NP-1:0]            sel_valid_out,   // raw selector valid (pre-cancel, used for shared AGU 2/3 arb)
  output logic [NP-1:0]            cand_valid,      // port's pick passes FU readiness and issue block (before the gate)
  output logic [NP-1:0]            grant_valid,
  output isu_uop_t                 grant_uop [NP],
  output logic [ALU_NUM-1:0]       grant_src1_byp    [NP],
  output logic [ALU_NUM-1:0]       grant_src2_byp    [NP],
  output logic [NP-1:0]            grant_src1_lsubyp,
  output logic [NP-1:0]            grant_src2_lsubyp,
  output logic [NP-1:0]            grant_src3_lsubyp,
  output logic [NP-1:0]            grant_src1_wbbyp,
  output logic [NP-1:0]            grant_src2_wbbyp,
  output logic [NP-1:0]            grant_rf_park,
  output logic [LSU_LDU_COUNT-1:0] grant_spec_mask   [NP],
  output logic [NP-1:0]            grant_fpw,       // pre-decoded FP register-file write flag (parallel with u_read)
  // pre-decoded one-hot FP completion class (parallel with u_read)
  output logic [WB_NCLS-1:0]       grant_fp_cls1h [NP],
  output logic [WB_NCLS-1:0]       grant_wb_cls1h [NP], // pre-decoded one-hot WB gate completion class (MUL + FP)
  output logic [NP-1:0]            grant_fp_f1,     // pre-evaluated free1 for the picked slot
  output logic [NP-1:0]            grant_fw_ok,     // pre-decoded single-cycle fast-wake enable (parallel 9b mux)
  output logic [INT_W-1:0]         grant_fw_preg [NP] // dedicated INT dest_preg for fast wakeup
);

  localparam int UW = $bits(isu_uop_t);
  localparam int CW = $clog2(SIZE + 1);

  /* verilator lint_off UNUSEDSIGNAL */ // waiver: slot_cn kept for SVA equivalence oracle against port_cn_lsu/rf
  logic [SIZE-1:0]          slot_cn;
  /* verilator lint_on UNUSEDSIGNAL */
  logic [LSU_LDU_COUNT-1:0] slot_cn_lsu_eff [SIZE];
  logic [ALU_NUM-1:0]       slot_cn_rf_eff  [SIZE];
  logic [SIZE-1:0] slot_valid, slot_surv_br, slot_ready;
  /* verilator lint_off UNUSEDSIGNAL */ // waiver: slot_rr_ret used only by `ifndef SYNTHESIS RR-count SVA
  logic [SIZE-1:0] slot_rr_ret;
  /* verilator lint_on UNUSEDSIGNAL */
  logic [SIZE-1:0] slot_lsubyp1, slot_lsubyp2, slot_lsubyp3, slot_wbbyp1, slot_wbbyp2, slot_rf_park;
  isu_uop_t        slot_uop  [SIZE];
  logic [ALU_NUM-1:0] slot_byp1 [SIZE];
  logic [ALU_NUM-1:0] slot_byp2 [SIZE];
  logic [LSU_LDU_COUNT-1:0] slot_spec_t1 [SIZE];
  logic [SIZE-1:0] sel_onehot [NP];
  logic [NP-1:0]   sel_valid;
  logic [SIZE-1:0] granted_slot;
  logic [SIZE-1:0] enq_free_slot [DW];
  logic [DW-1:0]   slot_free_hit [SIZE]; // per-slot one-hot-0 free rank (registered state only)
  /* verilator lint_off UNUSEDSIGNAL */ // waiver: enq_slot validated in u_alloc; IQ uses enq_free_slot + enq_valid
  logic [SIZE-1:0] enq_slot [DW];
  /* verilator lint_on UNUSEDSIGNAL */
  /* verilator lint_off UNUSEDSIGNAL */ // waiver: unused in IQ_STD (no age/blockable/FP/varcap/BR/fast)
  logic [SIZE-1:0] write_slot;           // slots written by an enqueue this cycle
  /* verilator lint_on UNUSEDSIGNAL */
  isu_uop_t        enq_uop  [DW];
  logic [DW-1:0]   enq_wait1_n, enq_wait2_n, enq_wait3_n;
  logic [DW-1:0]   enq_wake1, enq_wake2, enq_wake3;
  logic [DW-1:0]   enq_wbbyp1, enq_wbbyp2;
  logic [MUL_UNITS-1:0] enq_mul1 [DW];
  logic [MUL_UNITS-1:0] enq_mul2 [DW];
  logic [LSU_LDU_COUNT-1:0] enq_spec1_t1 [DW];
  logic [LSU_LDU_COUNT-1:0] enq_spec2_t1 [DW];
  logic [LSU_LDU_COUNT-1:0] enq_spec3_t1 [DW];
  logic [LSU_LDU_COUNT-1:0] enq_spec1_t2 [DW];
  logic [LSU_LDU_COUNT-1:0] enq_spec2_t2 [DW];
  logic [LSU_LDU_COUNT-1:0] enq_spec3_t2 [DW];

  // ---- select and grant (reads registered state only) ----
  logic [SIZE-1:0] older [SIZE];
  if (AGE_EN) begin : g_age
    isu_age_matrix #(.SIZE(SIZE)) u_age (.clk(clk), .write(write_slot), .slot_valid(slot_valid), .older(older));
  end else begin : g_noage
    for (genvar i = 0; i < SIZE; i++) begin : g_z
      assign older[i] = '0;
    end
  end
  // EXP-046: the slots each port may take this cycle: the slot's completion cycle on the port is free. Only the
  // classes that
  // can be blocked on the port (isu_pkg cls_blockable) are looked at; the class of a slot comes from its one-hot op
  // (plus is_word / func7
  // for the divides). Both inputs are registered (the stored uop, the reservation table).
  // the classes that can be blocked on some port of this queue; each slot keeps those class bits in a register written
  // at enqueue,
  // so the select reads a flop instead of decoding the stored op (cls_hit) every cycle
  function automatic logic [WB_NCLS-1:0] q_blockable();
    logic [WB_NCLS-1:0] m = '0;
    for (int p = 0; p < NP; p++) for (int c = 0; c < WB_NCLS; c++) if (cls_blockable(iq_port(QID, p), c)) m[c] = 1'b1;
    return m;
  endfunction
  localparam logic [WB_NCLS-1:0] QBLK = q_blockable();
  // waiver: all zero (not read) in a queue without blockable classes (memory, STD, BR)
  /* verilator lint_off UNUSEDSIGNAL */
  // slot's completion class, one-hot, only the QBLK bits (read only while the slot is valid)
  logic [WB_NCLS-1:0] slot_cls [SIZE];
  /* verilator lint_on UNUSEDSIGNAL */
  for (genvar i = 0; i < SIZE; i++) begin : g_cls
    for (genvar c = 0; c < WB_NCLS; c++) begin : g_c
      if (QBLK[c]) begin : g_k
        logic [DW-1:0] enq_cls_v;
        logic          nxt_val, nxt;
        for (genvar w = 0; w < DW; w++) begin : g_ew
          assign enq_cls_v[w] = cls_hit(op_onehot(enq_uop[w].op), enq_uop[w].is_word, enq_uop[w].func7, c);
        end
        assign nxt_val = |(slot_free_hit[i] & enq_cls_v);
        assign nxt     = write_slot[i] ? nxt_val : slot_cls[i][c];
        logic slot_cls_q;
        always_ff @(posedge clk) slot_cls_q <= nxt;
        assign slot_cls[i][c] = slot_cls_q;
      end else begin : g_z
        assign slot_cls[i][c] = 1'b0;
      end
    end
  end
  // Queue-wide union of port capabilities: only these op bits can ever exist in this queue (1..5 bits per slot).
  function automatic op_set_t q_cap_union();
    op_set_t m = '0;
    for (int p = 0; p < NP; p++) m = m | port_cap(iq_port(QID, p));
    return m;
  endfunction
  localparam op_set_t QCAP = q_cap_union();

  // Compute active QCAP op bits per enqueued uop
  /* verilator lint_off UNUSEDSIGNAL */  // unused in uniform-cap non-FP queues (IQ_STD) under -DSYNTHESIS
  op_set_t enq_op_oh [DW];
  /* verilator lint_on UNUSEDSIGNAL */
  for (genvar w = 0; w < DW; w++) begin : g_eop
    assign enq_op_oh[w] = op_onehot(enq_uop[w].op) & QCAP;
  end

  // Pre-decode per-slot FP write flag and one-hot FP completion class (c = 4..10) at enqueue for FP-capable queues
  localparam bit HAS_FPD_Q = ((QCAP & MASK_FPD) != '0);
  logic [SIZE-1:0]     slot_fpw;
  logic [WB_NCLS-1:0]  slot_fp_cls [SIZE];
  if (HAS_FPD_Q) begin : g_fpcls
    logic [DW-1:0]      enq_fpw;
    logic [WB_NCLS-1:0] enq_fp_cls [DW];
    for (genvar w = 0; w < DW; w++) begin : g_ew
      logic [WB_CLS_W-1:0] wc;
      assign wc = wb_class(enq_uop[w].op, enq_uop[w].func7, enq_uop[w].is_word);
      assign enq_fpw[w] = enq_uop[w].dest_en && enq_uop[w].dest_fp && ((enq_op_oh[w] & MASK_FPD) != '0);
      for (genvar c = 0; c < WB_NCLS; c++) begin : g_ec
        assign enq_fp_cls[w][c] = (fp_cls_lat(c) > 0) && (wc == WB_CLS_W'(c));
      end
    end
    for (genvar i = 0; i < SIZE; i++) begin : g_si
      logic nxt_fpw_v, nxt_fpw;
      assign nxt_fpw_v = |(slot_free_hit[i] & enq_fpw);
      assign nxt_fpw   = write_slot[i] ? nxt_fpw_v : slot_fpw[i];
      logic slot_fpw_q;
      always_ff @(posedge clk) slot_fpw_q <= nxt_fpw;
      assign slot_fpw[i] = slot_fpw_q;
      for (genvar c = 0; c < WB_NCLS; c++) begin : g_sc
        if (fp_cls_lat(c) > 0) begin : g_k
          logic [DW-1:0] enq_fpc_v;
          logic          nxt_c_v, nxt_c;
          for (genvar w = 0; w < DW; w++) begin : g_ew
            assign enq_fpc_v[w] = enq_fp_cls[w][c];
          end
          assign nxt_c_v = |(slot_free_hit[i] & enq_fpc_v);
          assign nxt_c   = write_slot[i] ? nxt_c_v : slot_fp_cls[i][c];
          logic slot_fp_cls_q;
          always_ff @(posedge clk) slot_fp_cls_q <= nxt_c;
          assign slot_fp_cls[i][c] = slot_fp_cls_q;
        end else begin : g_z
          assign slot_fp_cls[i][c] = 1'b0;
        end
      end
    end
  end else begin : g_nofpcls
    assign slot_fpw = '0;
    for (genvar i = 0; i < SIZE; i++) begin : g_zi
      assign slot_fp_cls[i] = '0;
    end
  end

  // Pre-decode per-port capability match at enqueue and register per slot; skip slot_cap_q FFs completely
  // for uniform-capability queues (IQ_LD0/LD1/STA/STD -> saves 176 FFs!).
  logic [SIZE-1:0] port_ok [NP];
  for (genvar p = 0; p < NP; p++) begin : g_pok
    localparam int PP = iq_port(QID, p);
    localparam op_set_t PCAP = port_cap(PP);
    // Only Port 4/5 (BRU ports) take src1_is_pc; only the last FP port writes INT PRF.
    localparam bit PORT_NO_PC  = (PP >= IQ_ALU_PORT_BASE) && (PP < IQ_ALU_PORT_BASE + ALU_NUM) &&
                                 ((PCAP & MASK_BR) == '0);
    localparam bit PORT_NO_F2I = (PP >= IQ_FP_PORT_BASE) && (PP < ISSUE_WIDTH - 1);
    localparam bit UNIFORM_CAP = ((QCAP & PCAP) == QCAP) && !PORT_NO_PC && !PORT_NO_F2I;
    logic [SIZE-1:0] slot_cap_v;
    if (UNIFORM_CAP) begin : g_unicap
      assign slot_cap_v = '1;
`ifndef SYNTHESIS
      for (genvar w = 0; w < DW; w++) begin : g_sva_uc
        assert property (@(posedge clk) disable iff (!rst_n)
          enq_valid[w] |-> (|(enq_op_oh[w] & PCAP)));
      end
`endif
    end else begin : g_varcap
      logic [DW-1:0]   enq_cap;
      logic [SIZE-1:0] slot_cap_q;
      for (genvar w = 0; w < DW; w++) begin : g_ecap
        assign enq_cap[w] = |(enq_op_oh[w] & PCAP) &&
                            !(PORT_NO_PC && enq_uop[w].src1_is_pc) &&
                            !(PORT_NO_F2I && enq_uop[w].dest_en && !enq_uop[w].dest_fp);
      end
      for (genvar i = 0; i < SIZE; i++) begin : g_scap
        logic nxt_v, nxt;
        assign nxt_v = |(slot_free_hit[i] & enq_cap);
        assign nxt   = write_slot[i] ? nxt_v : slot_cap_q[i];
        always_ff @(posedge clk) slot_cap_q[i] <= nxt;
      end
      assign slot_cap_v = slot_cap_q;
    end
    // per slot: blocked if its completion class is taken on port p (balanced reduction over blockable classes)
    for (genvar i = 0; i < SIZE; i++) begin : g_pok_i
      logic [WB_NCLS-1:0] blk_i;
      for (genvar c = 0; c < WB_NCLS; c++) begin : g_bi
        assign blk_i[c] = cls_blockable(PP, c) ? (!cls_free[p][c] && slot_cls[i][c]) : 1'b0;
      end
      assign port_ok[p][i] = slot_cap_v[i] && !(|blk_i);
    end
  end
  // Pre-decoded per-slot BR/JUMP mask for INT0/INT1 oldest-first BR selection on Port 4/5
  logic [SIZE-1:0] slot_is_br;
  if ((QCAP & MASK_BR) != '0) begin : g_br_mask
    logic [DW-1:0]   enq_is_br;
    logic [SIZE-1:0] slot_is_br_q;
    for (genvar w = 0; w < DW; w++) begin : g_ebr
      assign enq_is_br[w] = |(enq_op_oh[w] & MASK_BR);
    end
    for (genvar i = 0; i < SIZE; i++) begin : g_sbr
      logic nxt_br_v, nxt_br;
      assign nxt_br_v = |(slot_free_hit[i] & enq_is_br);
      assign nxt_br   = write_slot[i] ? nxt_br_v : slot_is_br_q[i];
      always_ff @(posedge clk) slot_is_br_q[i] <= nxt_br;
    end
    assign slot_is_br = slot_is_br_q;
  end else begin : g_nobr_mask
    assign slot_is_br = '0;
  end

  localparam bit IS_LD_Q  = (QID == IQ_LD0) || (QID == IQ_LD1);
  localparam bit IS_MEM_Q = IS_LD_Q || (QID == IQ_STA);
  logic [SIZE-1:0] ld_head_hit;
  if (IS_LD_Q) begin : g_lhh
    for (genvar i = 0; i < SIZE; i++) begin : g_s
      assign ld_head_hit[i] = (slot_uop[i].rob_idx == ld_head_rob_idx);
    end
  end else begin : g_nolhh
    assign ld_head_hit = '0;
  end
  /* verilator lint_off UNUSEDSIGNAL */ // waiver: q4_* / mem_* / std_oh1 used only in matching IQ types
  logic [7:0]      q4_p0_goh    [4];
  logic [7:0]      q4_p1_goh    [4];
  logic [7:0]      q4_p2_lo_goh [4];
  logic [7:0]      q4_p2_hi_goh [4];
  logic [3:0]      q4_p0_gsel, q4_p1_gsel;
  logic [7:0]      q4_pick8;
  logic            q4_br_v;
  logic [SIZE-1:0] q4_br_oh;
  logic [SIZE-1:0] mem_l_oh, mem_h_oh, std_oh1;
  logic            mem_o_eq_l;
  /* verilator lint_on UNUSEDSIGNAL */
  isu_iq_select #(.SIZE(SIZE), .NP(NP), .QID(QID), .AGE_EN(AGE_EN)) u_select (
    .ready(slot_ready), .older(older), .port_ok(port_ok), .br_mask(slot_is_br),
    .ld_budget(ld_budget), .ld_head_bypass(ld_head_bypass), .ld_head_hit(ld_head_hit),
    .sel_onehot(sel_onehot), .sel_valid(sel_valid),
    .q4_p0_goh(q4_p0_goh), .q4_p1_goh(q4_p1_goh),
    .q4_p2_lo_goh(q4_p2_lo_goh), .q4_p2_hi_goh(q4_p2_hi_goh),
    .q4_p0_gsel(q4_p0_gsel), .q4_p1_gsel(q4_p1_gsel),
    .q4_pick8(q4_pick8), .q4_br_v(q4_br_v), .q4_br_oh(q4_br_oh),
    .mem_l_oh(mem_l_oh), .mem_h_oh(mem_h_oh), .mem_o_eq_l(mem_o_eq_l), .std_oh1(std_oh1));
  assign sel_valid_out = sel_valid;

  // Pre-decode per-slot single-cycle ALU fast-wake enable at enqueue (dedicated 9b mux, decoupled from 138b u_read)
  localparam bit HAS_FAST_Q = ((QCAP & MASK_ALU) != '0);
  logic [SIZE-1:0] slot_fw_ok;
  if (HAS_FAST_Q) begin : g_fwok
    logic [DW-1:0]   enq_fw_ok;
    logic [SIZE-1:0] slot_fw_ok_q;
    for (genvar w = 0; w < DW; w++) begin : g_ew
      logic del_op;
      assign del_op = ((MUL_DELAYED != 0) && (enq_uop[w].op == op_t'(dis_pkg::UOP_MUL))) ||
                      ((DIV_MAX_LATENCY > 1) && (enq_uop[w].op == op_t'(dis_pkg::UOP_DIV))) ||
                      (enq_uop[w].op == op_t'(dis_pkg::UOP_I2F));
      assign enq_fw_ok[w] = enq_uop[w].dest_en && !del_op;
    end
    for (genvar i = 0; i < SIZE; i++) begin : g_si
      logic nxt_fw_v, nxt_fw;
      assign nxt_fw_v = |(slot_free_hit[i] & enq_fw_ok);
      assign nxt_fw   = write_slot[i] ? nxt_fw_v : slot_fw_ok_q[i];
      always_ff @(posedge clk) slot_fw_ok_q[i] <= nxt_fw;
    end
    assign slot_fw_ok = slot_fw_ok_q;
  end else begin : g_nofwok
    assign slot_fw_ok = '0;
  end

  localparam int BYPW       = 2 * ALU_NUM + LSU_LDU_COUNT + 6;
  localparam int FPCW       = 2 + WB_NCLS;
  localparam int FWW        = 1 + INT_W;
  // Pre-fold pure-FF cancel_valid into 1-bit slot_cn_lsu_bit at t=0.
  // Trim const-0 bits from slot_fm_bits:
  //   - IQ_FP: no INT fast-cancel (CNW_FM=1b vs 7b), only FP classes 4..9 (FPCW_FM=8b vs 13b) -> FMW 20b -> 9b!
  //   - IQ_INT1: only I2F class 10 (FPCW_FM=3b vs 13b) -> FMW 29b -> 19b!
  localparam int CNW        = 1 + ALU_NUM;
  localparam bit HAS_RF_CN  = (QID != IQ_FP);
  localparam int CNW_FM     = HAS_RF_CN ? CNW : 1;
  localparam int FPC_LO     = (QID == IQ_INT1) ? 10 : 4;
  localparam int FPC_HI     = (QID == IQ_FP)   ? 9  : 10;
  localparam int FPC_CW     = FPC_HI - FPC_LO + 1;
  localparam int FPCW_FM    = 2 + FPC_CW;
  localparam int FW_OFF     = CNW_FM;
  localparam int FPC_OFF    = CNW_FM + (HAS_FAST_Q ? FWW : 0);
  localparam int FMW        = FPC_OFF + (HAS_FPD_Q ? FPCW_FM : 0);
  localparam bit IS_Q4_MOD4 = (QID == IQ_INT0 || QID == IQ_INT1 || QID == IQ_FP) && (NP == 3) && (SIZE == 32);

  logic [UW-1:0]      slot_bits [SIZE];
  logic [BYPW-1:0]    slot_byp_bits [SIZE];
  /* verilator lint_off UNUSEDSIGNAL */   // waiver: read only when HAS_FPD_Q / HAS_FAST_Q / IS_Q4_MOD4 == 1
  logic [FPCW-1:0]    slot_fpc_bits [SIZE];
  logic [FPCW_FM-1:0] slot_fpc_fm_bits [SIZE];
  logic [FWW-1:0]     slot_fw_bits [SIZE];
  logic [CNW-1:0]     slot_cn_bits [SIZE];
  logic [CNW_FM-1:0]  slot_cn_fm_bits [SIZE];
  logic [FMW-1:0]     slot_fm_bits [SIZE];
  /* verilator lint_on UNUSEDSIGNAL */
  for (genvar i = 0; i < SIZE; i++) begin : g_bits
    logic sf1, scn_lsu;
    assign sf1                 = |(slot_fp_cls[i][10:4] & fp_free1_cls);
    assign scn_lsu             = HAS_CANCEL ? (|(slot_cn_lsu_eff[i] & cancel_valid[LSU_LDU_COUNT-1:0])) : 1'b0;
    assign slot_bits[i]        = slot_uop[i];
    assign slot_byp_bits[i]    = {slot_lsubyp3[i], slot_wbbyp2[i], slot_wbbyp1[i], slot_rf_park[i],
                                  slot_lsubyp2[i], slot_lsubyp1[i],
                                  slot_spec_t1[i], slot_byp2[i], slot_byp1[i]};
    assign slot_fpc_bits[i]    = {sf1, slot_fpw[i], slot_fp_cls[i]};
    assign slot_fpc_fm_bits[i] = {sf1, slot_fpw[i], slot_fp_cls[i][FPC_HI:FPC_LO]};
    assign slot_fw_bits[i]     = {slot_fw_ok[i], slot_uop[i].dest_preg[INT_W-1:0]};
    assign slot_cn_bits[i]     = {slot_cn_rf_eff[i], scn_lsu};
    assign slot_cn_fm_bits[i]  = HAS_RF_CN ? slot_cn_bits[i][CNW_FM-1:0] : CNW_FM'(scn_lsu);
    if (HAS_FAST_Q && HAS_FPD_Q) begin : g_fm_both
      assign slot_fm_bits[i] = {slot_fpc_fm_bits[i], slot_fw_bits[i], slot_cn_fm_bits[i]};
    end else if (HAS_FPD_Q) begin : g_fm_fp
      assign slot_fm_bits[i] = {slot_fpc_fm_bits[i], slot_cn_fm_bits[i]};
    end else if (HAS_FAST_Q) begin : g_fm_int
      assign slot_fm_bits[i] = {slot_fw_bits[i], slot_cn_fm_bits[i]};
    end else begin : g_fm_cn
      assign slot_fm_bits[i] = slot_cn_fm_bits[i];
    end
  end

  // Q4_MOD4 Stage-A parallel 8:1 group pre-mux of 16-bit {fw_bits, cn_rf_eff, cn_lsu_bit}:
  // runs in parallel with Stage B (overlap + pick8); early fm_p2_br folds into AOI221 p2_a3_n (ZERO extra depth!).
  /* verilator lint_off UNUSEDSIGNAL */ // waiver: q4_sel_fm used only when IS_Q4_MOD4 == 1
  logic [FMW-1:0] q4_sel_fm [NP];
  /* verilator lint_on UNUSEDSIGNAL */
  if (IS_Q4_MOD4) begin : g_q4_fm
    logic [FMW-1:0] fm_p0_g [4], fm_p1_g [4], fm_p2_lo_g [4], fm_p2_hi_g [4];
    logic [FMW-1:0] p0_a0_n, p0_a1_n, p1_a0_n, p1_a1_n;
    logic [FMW-1:0] p2_a0_n, p2_a1_n, p2_a2_n, p2_a3_n, fm_p2_br;
    for (genvar k = 0; k < 4; k++) begin : g_gk
      logic [FMW-1:0] grp_m [8];
      logic [FMW-1:0] t0_n [4], t1_n [4], t2l_n [4], t2h_n [4];
      for (genvar b = 0; b < 8; b++) begin : g_gb
        assign grp_m[b] = slot_fm_bits[4 * b + k];
      end
      for (genvar j = 0; j < 4; j++) begin : g_gj
        assign t0_n[j]  = ~((grp_m[2*j]   & {FMW{q4_p0_goh[k][2*j]}}) |
                            (grp_m[2*j+1] & {FMW{q4_p0_goh[k][2*j+1]}}));
        assign t1_n[j]  = ~((grp_m[2*j]   & {FMW{q4_p1_goh[k][2*j]}}) |
                            (grp_m[2*j+1] & {FMW{q4_p1_goh[k][2*j+1]}}));
        assign t2l_n[j] = ~((grp_m[2*j]   & {FMW{q4_p2_lo_goh[k][2*j]}}) |
                            (grp_m[2*j+1] & {FMW{q4_p2_lo_goh[k][2*j+1]}}));
        assign t2h_n[j] = ~((grp_m[2*j]   & {FMW{q4_p2_hi_goh[k][2*j]}}) |
                            (grp_m[2*j+1] & {FMW{q4_p2_hi_goh[k][2*j+1]}}));
      end
      assign fm_p0_g[k]    = ~(t0_n[0]  & t0_n[1]  & t0_n[2]  & t0_n[3]);
      assign fm_p1_g[k]    = ~(t1_n[0]  & t1_n[1]  & t1_n[2]  & t1_n[3]);
      assign fm_p2_lo_g[k] = ~(t2l_n[0] & t2l_n[1] & t2l_n[2] & t2l_n[3]);
      assign fm_p2_hi_g[k] = ~(t2h_n[0] & t2h_n[1] & t2h_n[2] & t2h_n[3]);
    end
    assign p0_a0_n      = ~((fm_p0_g[0] & {FMW{q4_p0_gsel[0]}}) | (fm_p0_g[1] & {FMW{q4_p0_gsel[1]}}));
    assign p0_a1_n      = ~((fm_p0_g[2] & {FMW{q4_p0_gsel[2]}}) | (fm_p0_g[3] & {FMW{q4_p0_gsel[3]}}));
    assign q4_sel_fm[0] = ~(p0_a0_n & p0_a1_n);

    assign p1_a0_n      = ~((fm_p1_g[0] & {FMW{q4_p1_gsel[0]}}) | (fm_p1_g[1] & {FMW{q4_p1_gsel[1]}}));
    assign p1_a1_n      = ~((fm_p1_g[2] & {FMW{q4_p1_gsel[2]}}) | (fm_p1_g[3] & {FMW{q4_p1_gsel[3]}}));
    assign q4_sel_fm[1] = ~(p1_a0_n & p1_a1_n);

    if (AGE_EN) begin : g_q4_br_fm
      // Balanced 4x8 AOI22->NAND4 -> AOI22->NAND4 tree for early q4_br_oh (finishes well before q4_pick8!)
      logic [FMW-1:0] br_g [4];
      logic [FMW-1:0] br_a0_n, br_a1_n;
      for (genvar g = 0; g < 4; g++) begin : g_bg
        logic [FMW-1:0] bt_n [4];
        for (genvar j = 0; j < 4; j++) begin : g_bj
          assign bt_n[j] = ~((slot_fm_bits[g*8 + 2*j]   & {FMW{q4_br_oh[g*8 + 2*j]}}) |
                             (slot_fm_bits[g*8 + 2*j+1] & {FMW{q4_br_oh[g*8 + 2*j+1]}}));
        end
        assign br_g[g] = ~(bt_n[0] & bt_n[1] & bt_n[2] & bt_n[3]);
      end
      assign br_a0_n  = ~(br_g[0] | br_g[1]);
      assign br_a1_n  = ~(br_g[2] | br_g[3]);
      assign fm_p2_br = ~(br_a0_n & br_a1_n);
    end else begin : g_q4_nobr_fm
      assign fm_p2_br = '0;
    end

    // q4_pick8 == 0 when q4_br_v == 1; folding early fm_p2_br into AOI221 p2_a3_n saves 2 lv on Port 2!
    assign p2_a0_n      = ~((fm_p2_lo_g[0] & {FMW{q4_pick8[0]}}) | (fm_p2_lo_g[1] & {FMW{q4_pick8[1]}}));
    assign p2_a1_n      = ~((fm_p2_lo_g[2] & {FMW{q4_pick8[2]}}) | (fm_p2_lo_g[3] & {FMW{q4_pick8[3]}}));
    assign p2_a2_n      = ~((fm_p2_hi_g[0] & {FMW{q4_pick8[4]}}) | (fm_p2_hi_g[1] & {FMW{q4_pick8[5]}}));
    assign p2_a3_n      = ~((fm_p2_hi_g[2] & {FMW{q4_pick8[6]}}) | (fm_p2_hi_g[3] & {FMW{q4_pick8[7]}}) | fm_p2_br);
    assign q4_sel_fm[2] = ~(p2_a0_n & p2_a1_n & p2_a2_n & p2_a3_n);
  end else begin : g_no_q4_fm
    for (genvar p = 0; p < NP; p++) begin : g_z
      assign q4_sel_fm[p] = '0;
    end
  end

  logic [SIZE-1:0] granted_by_port [NP];
  for (genvar p = 0; p < NP; p++) begin : g_port
    localparam int PP = iq_port(QID, p);
    logic [UW-1:0]      sel_bits;
    logic [BYPW-1:0]    sel_byp;
    logic [CNW-1:0]     sel_cn;
    logic               port_cn_lsu_bit;
    logic [ALU_NUM-1:0] port_cn_rf;
    isu_uop_t           sel_uop;
    logic               port_cn;
    ttg_onehot_mux #(.N(SIZE), .W(UW))   u_read     (.sel(sel_onehot[p]), .data(slot_bits),     .out(sel_bits));
    ttg_onehot_mux #(.N(SIZE), .W(BYPW)) u_read_byp (.sel(sel_onehot[p]), .data(slot_byp_bits), .out(sel_byp));
    if (IS_Q4_MOD4) begin : g_q4_out
      if (HAS_RF_CN) begin : g_q4_cn_full
        assign sel_cn = q4_sel_fm[p][CNW-1:0];
      end else begin : g_q4_cn_lsu
        assign sel_cn = {{ALU_NUM{1'b0}}, q4_sel_fm[p][0]};
      end
      if (HAS_FAST_Q) begin : g_q4_fw
        assign grant_fw_ok[p]   = q4_sel_fm[p][FW_OFF + INT_W];
        assign grant_fw_preg[p] = q4_sel_fm[p][FW_OFF +: INT_W];
      end else begin : g_q4_nofw
        assign grant_fw_ok[p]   = 1'b0;
        assign grant_fw_preg[p] = '0;
      end
    end else begin : g_std_out
      // Non-INT IQ parallel cancel pre-mux:
      //   - IQ_LD0/LD1/STA port 1: pre-mux cn_l/cn_h in parallel with o_oh, then 1-gate 2:1 mux by mem_o_eq_l (-4 lv!)
      //   - IQ_STD port 1: pre-mux on raw std_oh1 in parallel with same_slot (-3..4 lv!)
      if (IS_MEM_Q && (p == 1)) begin : g_mem_p1_cn
        logic [CNW-1:0] cn_l, cn_h;
        ttg_onehot_mux #(.N(SIZE), .W(CNW)) u_read_cn_l (.sel(mem_l_oh), .data(slot_cn_bits), .out(cn_l));
        ttg_onehot_mux #(.N(SIZE), .W(CNW)) u_read_cn_h (.sel(mem_h_oh), .data(slot_cn_bits), .out(cn_h));
        assign sel_cn = mem_o_eq_l ? cn_h : cn_l;
      end else if ((QID == IQ_STD) && (p == 1)) begin : g_std_p1_cn
        ttg_onehot_mux #(.N(SIZE), .W(CNW)) u_read_cn (.sel(std_oh1), .data(slot_cn_bits), .out(sel_cn));
      end else begin : g_norm_cn
        ttg_onehot_mux #(.N(SIZE), .W(CNW)) u_read_cn (.sel(sel_onehot[p]), .data(slot_cn_bits), .out(sel_cn));
      end
      if (HAS_FAST_Q) begin : g_rdfw
        logic [FWW-1:0] sel_fw;
        ttg_onehot_mux #(.N(SIZE), .W(FWW)) u_read_fw (.sel(sel_onehot[p]), .data(slot_fw_bits), .out(sel_fw));
        assign grant_fw_ok[p]   = sel_fw[INT_W];
        assign grant_fw_preg[p] = sel_fw[INT_W-1:0];
      end else begin : g_nordfw
        assign grant_fw_ok[p]   = 1'b0;
        assign grant_fw_preg[p] = '0;
      end
    end
    assign port_cn_lsu_bit = sel_cn[0];
    assign port_cn_rf      = sel_cn[1 +: ALU_NUM];
    if (HAS_FPD_Q) begin : g_rdfp
      if (IS_Q4_MOD4) begin : g_q4_fpc
        assign grant_fp_f1[p] = q4_sel_fm[p][FPC_OFF + FPC_CW + 1];
        assign grant_fpw[p]   = q4_sel_fm[p][FPC_OFF + FPC_CW];
        for (genvar c = 0; c < WB_NCLS; c++) begin : g_fpc_rec
          if ((c >= FPC_LO) && (c <= FPC_HI)) begin : g_act
            assign grant_fp_cls1h[p][c] = q4_sel_fm[p][FPC_OFF + (c - FPC_LO)];
          end else begin : g_zero
            assign grant_fp_cls1h[p][c] = 1'b0;
          end
        end
      end else begin : g_std_fpc
        logic [FPCW-1:0] sel_fpc;
        ttg_onehot_mux #(.N(SIZE), .W(FPCW)) u_read_fpc (.sel(sel_onehot[p]), .data(slot_fpc_bits), .out(sel_fpc));
        assign grant_fp_f1[p]    = sel_fpc[WB_NCLS + 1];
        assign grant_fpw[p]      = sel_fpc[WB_NCLS];
        assign grant_fp_cls1h[p] = sel_fpc[WB_NCLS-1:0];
      end
    end else begin : g_nordfp
      assign grant_fp_f1[p]    = 1'b1;
      assign grant_fpw[p]      = 1'b0;
      assign grant_fp_cls1h[p] = '0;
    end
    logic mul_cls_hit;
    if (port_serves_cls(PP, 1)) begin : g_wbmul
      logic [0:0] slot_mul_arr [SIZE];
      logic [0:0] sel_mul_v;
      for (genvar i = 0; i < SIZE; i++) begin : g_sm
        assign slot_mul_arr[i] = (slot_uop[i].op == op_t'(dis_pkg::UOP_MUL));
      end
      ttg_onehot_mux #(.N(SIZE), .W(1)) u_read_mul (.sel(sel_onehot[p]), .data(slot_mul_arr), .out(sel_mul_v));
      assign mul_cls_hit = sel_mul_v[0];
    end else begin : g_nomul
      assign mul_cls_hit = 1'b0;
    end
    assign grant_wb_cls1h[p][0]   = 1'b0;
    assign grant_wb_cls1h[p][1]   = mul_cls_hit;
    assign grant_wb_cls1h[p][3:2] = 2'b00;
    for (genvar c = 4; c < WB_NCLS; c++) begin : g_wbfp
      assign grant_wb_cls1h[p][c] = grant_fp_cls1h[p][c];
    end
    assign sel_uop              = isu_uop_t'(sel_bits);
    assign grant_uop[p]         = sel_uop;
    assign grant_src1_byp[p]    = sel_byp[ALU_NUM-1:0];
    assign grant_src2_byp[p]    = sel_byp[2*ALU_NUM-1:ALU_NUM];
    assign grant_spec_mask[p]   = sel_byp[2*ALU_NUM + LSU_LDU_COUNT - 1 : 2*ALU_NUM];
    assign grant_src1_lsubyp[p] = sel_byp[2*ALU_NUM + LSU_LDU_COUNT];
    assign grant_src2_lsubyp[p] = sel_byp[2*ALU_NUM + LSU_LDU_COUNT + 1];
    assign grant_rf_park[p]     = sel_byp[2*ALU_NUM + LSU_LDU_COUNT + 2];
    assign grant_src1_wbbyp[p]  = sel_byp[2*ALU_NUM + LSU_LDU_COUNT + 3];
    assign grant_src2_wbbyp[p]  = sel_byp[2*ALU_NUM + LSU_LDU_COUNT + 4];
    assign grant_src3_lsubyp[p] = sel_byp[2*ALU_NUM + LSU_LDU_COUNT + 5];
    // 1-bit pre-folded LSU cancel + 2-gate ALU RF cancel applied to pre-muxed pure-FF per-port cancel mask
    assign port_cn            = HAS_CANCEL
                                ? (port_cn_lsu_bit || (|(port_cn_rf & alu_rf_cancel)))
                                : 1'b0;
    assign cand_valid[p]      = sel_valid[p] && !issue_block && !port_cn;
    assign grant_valid[p]     = cand_valid[p] && gate_ok[p];
    assign granted_by_port[p] = sel_onehot[p] & {SIZE{grant_valid[p]}};
`ifndef SYNTHESIS
    logic            ref_port_cn;
    logic [FWW-1:0]  ref_sel_fw;
    logic [FPCW-1:0] ref_sel_fpc;
    assign ref_port_cn = HAS_CANCEL ? (|(sel_onehot[p] & slot_cn)) : 1'b0;
    ttg_onehot_mux #(.N(SIZE), .W(FWW))  u_ref_fw  (.sel(sel_onehot[p]), .data(slot_fw_bits),  .out(ref_sel_fw));
    ttg_onehot_mux #(.N(SIZE), .W(FPCW)) u_ref_fpc (.sel(sel_onehot[p]), .data(slot_fpc_bits), .out(ref_sel_fpc));
    always_ff @(posedge clk) if (rst_n && sel_valid[p]) begin
      assert (port_cn === ref_port_cn)
        else $error("isu_iq QID=%0d p=%0d: pre-masked port_cn=%0b != ref=%0b", QID, p, port_cn, ref_port_cn);
      if (HAS_FAST_Q) begin
        assert ({grant_fw_ok[p], grant_fw_preg[p]} === ref_sel_fw)
          else $error("isu_iq QID=%0d p=%0d: Q4 pre-mux fw=%h != ref=%h",
                      QID, p, {grant_fw_ok[p], grant_fw_preg[p]}, ref_sel_fw);
      end
      if (HAS_FPD_Q) begin
        assert ({grant_fp_f1[p], grant_fpw[p], grant_fp_cls1h[p]} === ref_sel_fpc)
          else $error("isu_iq QID=%0d p=%0d: Q4 pre-mux fpc=%h != ref=%h",
                      QID, p, {grant_fp_f1[p], grant_fpw[p], grant_fp_cls1h[p]}, ref_sel_fpc);
      end
    end
`endif
  end

  // Ref: IssueQueue::commit_issue
  always_comb begin
    granted_slot = '0;
    for (int p = 0; p < NP; p++) granted_slot = granted_slot | granted_by_port[p];
  end

  // ---- enqueue: dispatch uop, wake-up and same-cycle cancel folded in, slot allocation ----
  localparam int FP_W = (FP_TAGS > 1) ? $clog2(FP_TAGS) : 1;
  // Direct 17-ch 8-bit CAM for late dis2iss enqueue preg (avoids 256:1 woken_slow_int mux on critical path)
  function automatic logic enq_int_slow(input logic [PRF_IDX_WIDTH-1:0] preg);
    logic hit;
    hit = 1'b0;
    for (int k = 0; k < SLOW_INT_N; k++)
      hit = hit || (slow_int_enq_v[k] && (slow_int_enq_p[k] == preg[INT_W-1:0]));
    return (preg < PRF_IDX_WIDTH'(PRF_NUM)) && hit;
  endfunction
  function automatic logic enq_fp_slow(input logic [PRF_IDX_WIDTH-1:0] preg);
    logic [PRF_IDX_WIDTH-1:0] idx;
    logic                     hit;
    idx = preg - PRF_IDX_WIDTH'(FP_TAG_BASE);
    hit = ((preg >= PRF_IDX_WIDTH'(FP_TAG_BASE)) && (idx < PRF_IDX_WIDTH'(FP_TAGS)))
          ? woken_slow_fp[idx[FP_W-1:0]] : 1'b0;
    for (int k = 0; k < LSU_LOAD_WB_WIDTH; k++)
      hit = hit || (prf_aw_fp_v[k] && (prf_aw_preg_lo[k] == preg[INT_W-1:0]));
    for (int k = 0; k < 2; k++)
      hit = hit || (wbp_fp_v[k] && (wbp_preg_lo[k] == preg[INT_W-1:0]));
    return (preg >= PRF_IDX_WIDTH'(FP_TAG_BASE)) && hit;
  endfunction
  function automatic logic enq_lsu_cancel(input logic [PRF_IDX_WIDTH-1:0] preg);
    logic hit;
    hit = 1'b0;
    for (int k = 0; k < CANCEL_N; k++)
      hit = hit || (cancel_valid[k] && (cancel_preg[k] == preg));
    return hit;
  endfunction
  function automatic logic enq_alu_cancel(input logic [PRF_IDX_WIDTH-1:0] preg);
    logic hit;
    hit = 1'b0;
    for (int a = 0; a < ALU_NUM; a++)
      hit = hit || (fast_cancel_valid_chk[a] && (fast_cancel_preg_chk[a] == preg));
    return (preg != '0) && hit;
  endfunction

  for (genvar w = 0; w < DW; w++) begin : g_enq
    logic [LSU_LDU_COUNT-1:0] h1_l1_eq, h2_l1_eq, h3_l1_eq;
    logic [LSU_LDU_COUNT-1:0] h1_l2_eq, h2_l2_eq, h3_l2_eq;
    localparam bit HAS_SRC1_W = HAS_SRC1; // IQ_STD has HAS_SRC1=0 across all lanes (AMO.RMW runs post-STQ in LSU)
    assign enq_uop[w] = enq[w].uop;

    for (genvar k = 0; k < LSU_LDU_COUNT; k++) begin : g_el_eq
      assign h1_l1_eq[k] = HAS_SRC1_W && (enq[w].uop.src1_preg == lsu_l1_wake_preg[k]);
      assign h2_l1_eq[k] = HAS_SRC2 && (enq[w].uop.src2_preg == lsu_l1_wake_preg[k]);
      assign h3_l1_eq[k] = HAS_SRC3 && (enq[w].uop.src3_preg == lsu_l1_wake_preg[k]);
      assign h1_l2_eq[k] = HAS_SRC1_W && (enq[w].uop.src1_preg == lsu_l2_wake_preg[k]);
      assign h2_l2_eq[k] = HAS_SRC2 && (enq[w].uop.src2_preg == lsu_l2_wake_preg[k]);
      assign h3_l2_eq[k] = HAS_SRC3 && (enq[w].uop.src3_preg == lsu_l2_wake_preg[k]);
    end

    if (!HAS_SRC1_W) begin : g_no_e1
      assign enq_wait1_n[w] = 1'b1;
      assign enq_wake1[w]   = 1'b0;
      assign enq_mul1[w]    = '0;
    end else if (SRC1_DOM == 1) begin : g_e1_fp
      logic e1_lsu_woken, e1_cancel;
      assign e1_lsu_woken   = (|(lsu_l1_fp_v & h1_l1_eq)) || (|(lsu_l2_fp_v & h1_l2_eq));
      assign e1_cancel      = enq_lsu_cancel(enq[w].uop.src1_preg);
      assign enq_wake1[w]   = enq_fp_slow(enq[w].uop.src1_preg) || e1_lsu_woken;
      assign enq_mul1[w]    = '0;
      assign enq_wait1_n[w] = !(enq_valid[w] && enq[w].uop.src1_en && (enq[w].src1_busy || e1_cancel));
    end else begin : g_e1_int
      logic e1_lsu_woken, e1_cancel;
      logic [MUL_UNITS-1:0] e1_mul_m;
      always_comb begin
        for (int m = 0; m < MUL_UNITS; m++)
          e1_mul_m[m] = mul_exu_valid[m] && (mul_exu_preg[m] == enq[w].uop.src1_preg[INT_W-1:0]);
      end
      // Kunminghu EnqEntry: omit late 6-way ALU fast wakeup on same-cycle enqueue;
      // T+1 prev_enq sidecar wakes & sets wbbyp.
      assign e1_lsu_woken   = (|(lsu_l1_int_v & h1_l1_eq)) || (|(lsu_l2_int_v & h1_l2_eq));
      assign e1_cancel      = enq_lsu_cancel(enq[w].uop.src1_preg) || enq_alu_cancel(enq[w].uop.src1_preg);
      assign enq_wake1[w]   = enq_int_slow(enq[w].uop.src1_preg) || e1_lsu_woken;
      assign enq_mul1[w]    = (enq[w].uop.src1_en && (enq[w].uop.src1_preg != '0)) ? e1_mul_m : '0;
      assign enq_wait1_n[w] = !(enq_valid[w] && enq[w].uop.src1_en && (enq[w].src1_busy || e1_cancel));
    end

    if (HAS_SRC2) begin : g_e2
      logic e2_cancel;
      if (SRC2_DOM == 1) begin : g_e2_fp
        logic e2_lsu_woken;
        assign e2_lsu_woken = (|(lsu_l1_fp_v & h2_l1_eq)) || (|(lsu_l2_fp_v & h2_l2_eq));
        assign e2_cancel    = enq_lsu_cancel(enq[w].uop.src2_preg);
        assign enq_wake2[w] = enq_fp_slow(enq[w].uop.src2_preg) || e2_lsu_woken;
        assign enq_mul2[w]  = '0;
      end else if (SRC2_DOM == 2) begin : g_e2_both
        logic e2_is_int, e2_slow_woken, e2_lsu_woken;
        logic [MUL_UNITS-1:0] e2_mul_m;
        assign e2_is_int = enq[w].uop.src2_preg < PRF_IDX_WIDTH'(PRF_NUM);
        always_comb begin
          for (int m = 0; m < MUL_UNITS; m++)
            e2_mul_m[m] = e2_is_int && mul_exu_valid[m] && (mul_exu_preg[m] == enq[w].uop.src2_preg[INT_W-1:0]);
        end
        assign e2_slow_woken = e2_is_int ? enq_int_slow(enq[w].uop.src2_preg) : enq_fp_slow(enq[w].uop.src2_preg);
        assign e2_lsu_woken  = e2_is_int ? ((|(lsu_l1_int_v & h2_l1_eq)) || (|(lsu_l2_int_v & h2_l2_eq)))
                                         : ((|(lsu_l1_fp_v  & h2_l1_eq)) || (|(lsu_l2_fp_v  & h2_l2_eq)));
        assign e2_cancel     = enq_lsu_cancel(enq[w].uop.src2_preg) || enq_alu_cancel(enq[w].uop.src2_preg);
        assign enq_wake2[w]  = e2_slow_woken || e2_lsu_woken;
        assign enq_mul2[w]   = (enq[w].uop.src2_en && (enq[w].uop.src2_preg != '0)) ? e2_mul_m : '0;
      end else begin : g_e2_int
        logic e2_lsu_woken;
        logic [MUL_UNITS-1:0] e2_mul_m;
        always_comb begin
          for (int m = 0; m < MUL_UNITS; m++)
            e2_mul_m[m] = mul_exu_valid[m] && (mul_exu_preg[m] == enq[w].uop.src2_preg[INT_W-1:0]);
        end
        assign e2_lsu_woken = (|(lsu_l1_int_v & h2_l1_eq)) || (|(lsu_l2_int_v & h2_l2_eq));
        assign e2_cancel    = enq_lsu_cancel(enq[w].uop.src2_preg) || enq_alu_cancel(enq[w].uop.src2_preg);
        assign enq_wake2[w] = enq_int_slow(enq[w].uop.src2_preg) || e2_lsu_woken;
        assign enq_mul2[w]  = (enq[w].uop.src2_en && (enq[w].uop.src2_preg != '0)) ? e2_mul_m : '0;
      end
      assign enq_wait2_n[w] = !(enq_valid[w] && enq[w].uop.src2_en && (enq[w].src2_busy || e2_cancel));
    end else begin : g_no_e2
      assign enq_wait2_n[w] = 1'b1;
      assign enq_wake2[w]   = 1'b0;
      assign enq_mul2[w]    = '0;
    end

    if (HAS_SRC3) begin : g_e3
      logic e3_lsu_woken, e3_cancel;
      assign e3_lsu_woken   = (|(lsu_l1_fp_v & h3_l1_eq)) || (|(lsu_l2_fp_v & h3_l2_eq));
      assign e3_cancel      = enq_lsu_cancel(enq[w].uop.src3_preg);
      assign enq_wake3[w]   = enq_fp_slow(enq[w].uop.src3_preg) || e3_lsu_woken;
      assign enq_wait3_n[w] = !(enq_valid[w] && enq[w].uop.src3_en && (enq[w].src3_busy || e3_cancel));
    end else begin : g_no_e3
      assign enq_wait3_n[w] = 1'b1;
      assign enq_wake3[w]   = 1'b0;
    end
    always_comb begin
      logic e1_int_wb, e2_int_wb, wb1, wb2;
      e1_int_wb = HAS_SRC1_W && (QID != IQ_FP) && enq[w].uop.src1_en && (enq[w].uop.src1_preg != '0) &&
                  (enq[w].uop.src1_preg < PRF_IDX_WIDTH'(PRF_NUM));
      e2_int_wb = (QID != IQ_FP) && HAS_SRC2 && enq[w].uop.src2_en && (enq[w].uop.src2_preg != '0) &&
                  (enq[w].uop.src2_preg < PRF_IDX_WIDTH'(PRF_NUM));
      wb1 = 1'b0;
      wb2 = 1'b0;
      for (int k = 0; k < LSU_LDU_COUNT; k++) begin
        logic h1_l1, h2_l1, h3_l1, h1_l2, h2_l2, h3_l2, h1_p1, h2_p1, h3_p1;
        h1_l1 = HAS_SRC1_W && enq[w].uop.src1_en && h1_l1_eq[k];
        h2_l1 = HAS_SRC2 && enq[w].uop.src2_en && h2_l1_eq[k];
        h3_l1 = HAS_SRC3 && enq[w].uop.src3_en && h3_l1_eq[k];
        h1_l2 = HAS_SRC1_W && enq[w].uop.src1_en && h1_l2_eq[k];
        h2_l2 = HAS_SRC2 && enq[w].uop.src2_en && h2_l2_eq[k];
        h3_l2 = HAS_SRC3 && enq[w].uop.src3_en && h3_l2_eq[k];
        h1_p1 = HAS_SRC1_W && enq[w].uop.src1_en && (enq[w].uop.src1_preg == lsu_l1_prev_preg[k]);
        h2_p1 = HAS_SRC2 && enq[w].uop.src2_en && (enq[w].uop.src2_preg == lsu_l1_prev_preg[k]);
        h3_p1 = HAS_SRC3 && enq[w].uop.src3_en && (enq[w].uop.src3_preg == lsu_l1_prev_preg[k]);
        enq_spec1_t1[w][k] = lsu_l1_wake_valid[k] && h1_l1;
        enq_spec2_t1[w][k] = lsu_l1_wake_valid[k] && h2_l1;
        enq_spec3_t1[w][k] = lsu_l1_wake_valid[k] && h3_l1;
        enq_spec1_t2[w][k] = (lsu_l2_wake_valid[k] && h1_l2) || (lsu_l1_prev_valid[k] && h1_p1);
        enq_spec2_t2[w][k] = (lsu_l2_wake_valid[k] && h2_l2) || (lsu_l1_prev_valid[k] && h2_p1);
        enq_spec3_t2[w][k] = (lsu_l2_wake_valid[k] && h3_l2) || (lsu_l1_prev_valid[k] && h3_p1);
        wb1 = wb1 || (lsu_l1_prev_valid[k] && h1_p1) || (lsu_l2_int_v[k] && h1_l2);
        wb2 = wb2 || (lsu_l1_prev_valid[k] && h2_p1) || (lsu_l2_int_v[k] && h2_l2);
      end
      for (int k = 0; k < FAST_UNITS; k++) begin
        wb1 = wb1 || (fast_prev_valid[k] && (enq[w].uop.src1_preg[INT_W-1:0] == fast_prev_preg[k]));
        wb2 = wb2 || (fast_prev_valid[k] && (enq[w].uop.src2_preg[INT_W-1:0] == fast_prev_preg[k]));
      end
      for (int k = 0; k < MUL_UNITS; k++) begin
        wb1 = wb1 || (mul_prev_valid[k] && (enq[w].uop.src1_preg == mul_prev_preg[k]));
        wb2 = wb2 || (mul_prev_valid[k] && (enq[w].uop.src2_preg == mul_prev_preg[k]));
      end
      for (int k = 0; k < 2; k++) begin
        wb1 = wb1 || (wb_slow_valid[k] && (enq[w].uop.src1_preg[INT_W-1:0] == wb_slow_preg[k]));
        wb2 = wb2 || (wb_slow_valid[k] && (enq[w].uop.src2_preg[INT_W-1:0] == wb_slow_preg[k]));
      end
      enq_wbbyp1[w] = e1_int_wb && wb1;
      enq_wbbyp2[w] = e2_int_wb && wb2;
    end
  end

  // Dispatch delivers left-aligned contiguous enq_valid (req[r] |-> req[r-1]): precompute free_onehot from registered
  // ~slot_valid so write-data muxes pre-select before enq_valid arrives.
  isu_alloc_chain #(.NREQ(DW), .NSLOT(SIZE), .CONTIGUOUS_REQ(1'b1)) u_alloc (
    .clk(clk), .req(enq_valid),
    .free(~slot_valid),
    .free_onehot(enq_free_slot),
    .slot_onehot(enq_slot));

  for (genvar i = 0; i < SIZE; i++) begin : g_sfh
    for (genvar w = 0; w < DW; w++) begin : g_w
      assign slot_free_hit[i][w] = enq_free_slot[w][i];
    end
    assign write_slot[i] = |(slot_free_hit[i] & enq_valid);
  end

  // Kunminghu EnqEntry 4-lane registered sidecar: uops that skipped same-cycle 6-way fast ALU wakeup at T
  // compare their registered INT src1/src2 pregs against fast_prev_valid/preg at T+1 to clear wait*_d and set wbbyp*_d.
  localparam bit HAS_PE_S1 = HAS_SRC1 && (SRC1_DOM == 0);
  localparam bit HAS_PE_S2 = HAS_SRC2 && (SRC2_DOM != 1);
  localparam bit HAS_PE    = HAS_PE_S1 || HAS_PE_S2;
  logic [SIZE-1:0] prev_enq_fast1, prev_enq_fast2;

  if (HAS_PE) begin : g_prev_enq
    localparam int SLOT_W = $clog2(SIZE);
    logic [DW-1:0]     enq_free_any, enq_killed_iq;
    logic [SLOT_W-1:0] enq_free_idx [DW];
    logic [SLOT_W-1:0] prev_enq_slot_idx_q [DW];
    logic [DW-1:0]     pe_s1_hit, pe_s2_hit;

    always_comb begin
      for (int w = 0; w < DW; w++) begin
        enq_free_any[w]  = |enq_free_slot[w];
        enq_free_idx[w]  = '0;
        for (int i = 0; i < SIZE; i++) begin
          if (enq_free_slot[w][i]) enq_free_idx[w] = enq_free_idx[w] | SLOT_W'(i);
        end
        enq_killed_iq[w] = flush_br && ttg_rob_younger(enq[w].uop.rob_idx, enq[w].uop.rob_flag,
                                                       flush_rob_idx, flush_rob_flag);
      end
    end
    always_ff @(posedge clk) begin
      if (!rst_n) begin
        for (int w = 0; w < DW; w++) prev_enq_slot_idx_q[w] <= '0;
      end else begin
        for (int w = 0; w < DW; w++) prev_enq_slot_idx_q[w] <= enq_free_idx[w];
      end
    end

    if (HAS_PE_S1) begin : g_pe_s1
      logic [DW-1:0]  pe_s1_v_d, pe_s1_v_q;
      logic [INT_W-1:0] pe_s1_preg_q [DW];
      for (genvar w = 0; w < DW; w++) begin : g_w
        logic [FAST_UNITS-1:0] fp_m;
        assign pe_s1_v_d[w] = !flush_all && enq_valid[w] && enq_free_any[w] && !enq_killed_iq[w] &&
                              enq[w].uop.src1_en && (enq[w].uop.src1_preg != '0) &&
                              (enq[w].uop.src1_preg < PRF_IDX_WIDTH'(PRF_NUM));
        for (genvar k = 0; k < FAST_UNITS; k++) begin : g_k
          assign fp_m[k] = fast_prev_valid[k] && (fast_prev_preg[k] == pe_s1_preg_q[w]);
        end
        assign pe_s1_hit[w] = pe_s1_v_q[w] && (|fp_m);
      end
      always_ff @(posedge clk) begin
        if (!rst_n) begin
          pe_s1_v_q <= '0;
          for (int w = 0; w < DW; w++) pe_s1_preg_q[w] <= '0;
        end else begin
          pe_s1_v_q <= pe_s1_v_d;
          for (int w = 0; w < DW; w++) pe_s1_preg_q[w] <= enq[w].uop.src1_preg[INT_W-1:0];
        end
      end
    end else begin : g_no_pe_s1
      assign pe_s1_hit = '0;
    end

    if (HAS_PE_S2) begin : g_pe_s2
      logic [DW-1:0]  pe_s2_v_d, pe_s2_v_q;
      logic [INT_W-1:0] pe_s2_preg_q [DW];
      for (genvar w = 0; w < DW; w++) begin : g_w
        logic [FAST_UNITS-1:0] fp_m;
        assign pe_s2_v_d[w] = !flush_all && enq_valid[w] && enq_free_any[w] && !enq_killed_iq[w] &&
                              enq[w].uop.src2_en && (enq[w].uop.src2_preg != '0) &&
                              (enq[w].uop.src2_preg < PRF_IDX_WIDTH'(PRF_NUM));
        for (genvar k = 0; k < FAST_UNITS; k++) begin : g_k
          assign fp_m[k] = fast_prev_valid[k] && (fast_prev_preg[k] == pe_s2_preg_q[w]);
        end
        assign pe_s2_hit[w] = pe_s2_v_q[w] && (|fp_m);
      end
      always_ff @(posedge clk) begin
        if (!rst_n) begin
          pe_s2_v_q <= '0;
          for (int w = 0; w < DW; w++) pe_s2_preg_q[w] <= '0;
        end else begin
          pe_s2_v_q <= pe_s2_v_d;
          for (int w = 0; w < DW; w++) pe_s2_preg_q[w] <= enq[w].uop.src2_preg[INT_W-1:0];
        end
      end
    end else begin : g_no_pe_s2
      assign pe_s2_hit = '0;
    end

    for (genvar i = 0; i < SIZE; i++) begin : g_pe_slot
      logic [DW-1:0] slot_m;
      for (genvar w = 0; w < DW; w++) begin : g_w
        assign slot_m[w] = (prev_enq_slot_idx_q[w] == SLOT_W'(i));
      end
      assign prev_enq_fast1[i] = HAS_PE_S1 ? (|(slot_m & pe_s1_hit)) : 1'b0;
      assign prev_enq_fast2[i] = HAS_PE_S2 ? (|(slot_m & pe_s2_hit)) : 1'b0;
    end
  end else begin : g_no_prev_enq
    assign prev_enq_fast1 = '0;
    assign prev_enq_fast2 = '0;
  end

  // Unified per-IQ payload pruning parameters from isu_pkg::iq_cfg()
  localparam iq_cfg_t QCFG = iq_cfg(QID);

  isu_iq_store #(
    .SIZE(SIZE), .DW(DW), .NP(NP),
    .HAS_DEST(QCFG.has_dest), .HAS_SRC1(HAS_SRC1), .HAS_SRC2(HAS_SRC2), .HAS_SRC3(HAS_SRC3),
    .HAS_FTQ(QCFG.has_ftq), .HAS_STQ(QCFG.has_stq), .HAS_LDQ(QCFG.has_ldq),
    .HAS_CSR(QCFG.has_csr), .HAS_ATOMIC(QCFG.has_atomic), .HAS_FUNC7(QCFG.has_func7),
    .HAS_ALU_FL(QCFG.has_alu_fl), .HAS_FP_FL(QCFG.has_fp_fl),
    .IMM_W(QCFG.imm_w), .IMM_SEXT(QCFG.imm_sext),
    .HAS_CANCEL(HAS_CANCEL), .SRC1_DOM(SRC1_DOM), .SRC2_DOM(SRC2_DOM),
    .FP_TAGS(FP_TAGS), .INT_W(INT_W), .CANCEL_N(CANCEL_N)
  ) u_store (
    .clk(clk), .rst_n(rst_n),
    .enq_valid(enq_valid), .enq_free_slot(enq_free_slot), .enq_uop(enq_uop),
    .enq_wait1_n(enq_wait1_n), .enq_wait2_n(enq_wait2_n), .enq_wait3_n(enq_wait3_n),
    .enq_wake1(enq_wake1), .enq_wake2(enq_wake2), .enq_wake3(enq_wake3),
    .enq_wbbyp1(enq_wbbyp1), .enq_wbbyp2(enq_wbbyp2),
    .enq_mul1(enq_mul1), .enq_mul2(enq_mul2),
    .enq_spec1_t1(enq_spec1_t1), .enq_spec2_t1(enq_spec2_t1), .enq_spec3_t1(enq_spec3_t1),
    .enq_spec1_t2(enq_spec1_t2), .enq_spec2_t2(enq_spec2_t2), .enq_spec3_t2(enq_spec3_t2),
    .prev_enq_fast1(prev_enq_fast1), .prev_enq_fast2(prev_enq_fast2),
    .woken_slow_int(woken_slow_int), .woken_slow_fp(woken_slow_fp),
    .lsu_l1_int_v(lsu_l1_int_v), .lsu_l1_fp_v(lsu_l1_fp_v),
    .lsu_l2_int_v(lsu_l2_int_v), .lsu_l2_fp_v(lsu_l2_fp_v),
    .prf_aw_int_v(prf_aw_int_v), .prf_aw_fp_v(prf_aw_fp_v), .prf_aw_preg_lo(prf_aw_preg_lo),
    .wbp_int_v(wbp_int_v), .wbp_fp_v(wbp_fp_v), .wbp_preg_lo(wbp_preg_lo),
    .wb_slow_valid(wb_slow_valid), .wb_slow_preg(wb_slow_preg),
    .lsu_l1_wake_valid(lsu_l1_wake_valid), .lsu_l1_wake_preg(lsu_l1_wake_preg),
    .lsu_l2_wake_valid(lsu_l2_wake_valid), .lsu_l2_wake_preg(lsu_l2_wake_preg),
    .mul_exu_valid(mul_exu_valid), .mul_exu_preg(mul_exu_preg),
    .fast_valid(fast_valid), .fast_preg(fast_preg),
    .cancel_valid(cancel_valid), .cancel_preg(cancel_preg),
    .fast_cancel_raw(fast_cancel_raw),
    .fast_spec_lsu_mask(fast_spec_lsu_mask), .fast_spec_rf_en(fast_spec_rf_en),
    .fast_cancel_valid_chk(fast_cancel_valid_chk), .fast_cancel_preg_chk(fast_cancel_preg_chk),
    .rf_cn_mask(rf_cn_mask), .granted_by_port(granted_by_port),
    .issue_clear(granted_slot), .flush_all(flush_all), .flush_br(flush_br),
    .flush_rob_idx(flush_rob_idx), .flush_rob_flag(flush_rob_flag),
    .slot_valid(slot_valid), .slot_rr_ret(slot_rr_ret), .slot_surv_br(slot_surv_br), .slot_ready(slot_ready),
    .slot_cn(slot_cn), .slot_cn_lsu_eff(slot_cn_lsu_eff), .slot_cn_rf_eff(slot_cn_rf_eff),
    .slot_uop(slot_uop),
    .slot_byp1(slot_byp1), .slot_byp2(slot_byp2),
    .slot_lsubyp1(slot_lsubyp1), .slot_lsubyp2(slot_lsubyp2), .slot_lsubyp3(slot_lsubyp3),
    .slot_wbbyp1(slot_wbbyp1), .slot_wbbyp2(slot_wbbyp2), .slot_rf_park(slot_rf_park),
    .slot_spec_t1(slot_spec_t1));

  // ---- registered occupancy & capped ready_num (1-cycle grant_free_q, NP-bit RR-park count, 1-cycle flush_br_q) ----
  localparam int DW_CW = $clog2(DW + 1);
  localparam int NP_CW = $clog2(NP + 1);
  logic [DW_CW-1:0]         enq_cnt;
  logic [NP-1:0]            grant_free, grant_free_d, grant_free_q;
  logic [NP-1:0]            rr_park_rf_d, rr_park_rf_q, rr_park_ret;
  logic [LSU_LDU_COUNT-1:0] rr_park_spec_d [NP];
  logic [LSU_LDU_COUNT-1:0] rr_park_spec_q [NP];
  logic [NP_CW-1:0]         grant_free_cnt_q, rr_ret_cnt_np;
  logic                     flush_br_d, flush_br_q;
  logic [CW-1:0]            used_base, used_br, used_norm, used_d, used_q;
  logic [CW-1:0]            free_base, free_norm, free_br, free_next;
  logic [READY_NUM_W-1:0]   ready_num_d, ready_num_q;
  logic                     unused_surv_br;
  assign unused_surv_br = ^slot_surv_br;

  always_comb begin
    for (int p = 0; p < NP; p++) begin
      logic act, cn;
      grant_free[p]     = grant_valid[p] && !(|grant_spec_mask[p]) && !grant_rf_park[p];
      grant_free_d[p]   = (flush_all || flush_br) ? 1'b0 : grant_free[p];
      rr_park_spec_d[p] = (flush_all || flush_br || !grant_valid[p]) ? '0 : grant_spec_mask[p];
      rr_park_rf_d[p]   = (flush_all || flush_br || !grant_valid[p]) ? 1'b0 : grant_rf_park[p];
      act               = (|rr_park_spec_q[p]) || rr_park_rf_q[p];
      cn                = (|(rr_park_spec_q[p] & cancel_valid[LSU_LDU_COUNT-1:0])) ||
                          (rr_park_rf_q[p] && rf_cn_mask[p]);
      rr_park_ret[p]    = act && !cn;
    end
    flush_br_d = flush_all ? 1'b0 : flush_br;
  end
  always_ff @(posedge clk) begin
    if (!rst_n) begin
      grant_free_q <= '0;
      rr_park_rf_q <= '0;
      flush_br_q   <= 1'b0;
      for (int p = 0; p < NP; p++) rr_park_spec_q[p] <= '0;
    end else begin
      grant_free_q <= grant_free_d;
      rr_park_rf_q <= rr_park_rf_d;
      flush_br_q   <= flush_br_d;
      for (int p = 0; p < NP; p++) rr_park_spec_q[p] <= rr_park_spec_d[p];
    end
  end
  ttg_popcount #(.N(DW),   .CW(DW_CW)) u_enq_cnt   (.bits(enq_valid),    .count(enq_cnt));
  ttg_popcount #(.N(NP),   .CW(NP_CW)) u_gfree_cnt (.bits(grant_free_q), .count(grant_free_cnt_q));
  ttg_popcount #(.N(NP),   .CW(NP_CW)) u_rr_cnt    (.bits(rr_park_ret),  .count(rr_ret_cnt_np));
  // Count registered slot_valid on the cycle after flush_br (cuts slot_surv_br -> 64b popcount -> ready_num_q)
  ttg_popcount #(.N(SIZE), .CW(CW))    u_br_cnt    (.bits(slot_valid),   .count(used_br));
  always_comb begin
    used_base   = used_q - CW'(grant_free_cnt_q);
    used_norm   = used_base + CW'(enq_cnt) - CW'(rr_ret_cnt_np);
    used_d      = flush_all ? '0 : (flush_br_q ? used_br : used_norm);
    free_base   = CW'(SIZE) - used_q + CW'(grant_free_cnt_q);
    free_norm   = free_base + CW'(rr_ret_cnt_np) - CW'(enq_cnt);
    free_br     = CW'(SIZE) - used_br;
    free_next   = flush_all ? CW'(SIZE) : (flush_br ? '0 : (flush_br_q ? free_br : free_norm));
    ready_num_d = (CAP_READY && (free_next > CW'(DW))) ? READY_NUM_W'(DW) : READY_NUM_W'(free_next);
  end
  always_ff @(posedge clk) begin
    if (!rst_n) begin
      used_q      <= '0;
      ready_num_q <= (CAP_READY && (SIZE > DW)) ? READY_NUM_W'(DW) : READY_NUM_W'(SIZE);
    end else begin
      used_q      <= used_d;
      ready_num_q <= ready_num_d;
    end
  end
  assign ready_num = ready_num_q;

`ifndef SYNTHESIS
  logic [CW-1:0] used_chk, rr_ret_chk;
  ttg_popcount #(.N(SIZE), .CW(CW)) u_chk    (.bits(slot_valid),  .count(used_chk));
  ttg_popcount #(.N(SIZE), .CW(CW)) u_rr_chk (.bits(slot_rr_ret), .count(rr_ret_chk));
  assert property (@(posedge clk) disable iff (!rst_n)
    CW'(rr_ret_cnt_np) == rr_ret_chk);
  assert property (@(posedge clk) disable iff (!rst_n)
    flush_br_q || (used_q == (used_chk + CW'(grant_free_cnt_q))));
  assert property (@(posedge clk) disable iff (!rst_n)
    flush_br_q |-> (enq_valid == '0 && slot_rr_ret == '0 && grant_free_q == '0));
  assert property (@(posedge clk) disable iff (!rst_n)
    used_q <= CW'(SIZE));
  for (genvar r = 1; r < DW; r++) begin : g_enq_pfx_chk
    assert property (@(posedge clk) disable iff (!rst_n) enq_valid[r] |-> enq_valid[r - 1]);
  end
  if (IS_LD_Q) begin : g_ld_enq_chk
    for (genvar w = 0; w < DW; w++) begin : g_w
      assert property (@(posedge clk) disable iff (!rst_n)
        enq_valid[w] |-> (enq_uop[w].op == op_t'(dis_pkg::UOP_LOAD)));
    end
  end
  if (QID == IQ_STA) begin : g_sta_enq_chk
    for (genvar w = 0; w < DW; w++) begin : g_w
      assert property (@(posedge clk) disable iff (!rst_n)
        enq_valid[w] |-> (enq_uop[w].op == op_t'(dis_pkg::UOP_STA)));
    end
  end
  if (IS_MEM_Q || QID == IQ_STD) begin : g_p01_disjoint_chk
    assert property (@(posedge clk) disable iff (!rst_n)
      (sel_onehot[0] & sel_onehot[1]) == '0);
  end
  if ((QID == IQ_INT0 || QID == IQ_INT1 || QID == IQ_FP) && NP == 3) begin : g_p012_disjoint_chk
    assert property (@(posedge clk) disable iff (!rst_n)
      ((sel_onehot[0] & sel_onehot[1]) == '0) &&
      ((sel_onehot[0] & sel_onehot[2]) == '0) &&
      ((sel_onehot[1] & sel_onehot[2]) == '0));
    assert property (@(posedge clk) disable iff (!rst_n)
      q4_br_v |-> (q4_pick8 == '0));
  end
  // v4a_2p2_lsu2 2+2 INT bank half-binding contract: IQ_INT0 -> banks {0,1}, IQ_INT1 -> banks {2,3}
  if (QID == IQ_INT0) begin : g_v4a_int0_bank_chk
    for (genvar w = 0; w < DW; w++) begin : g_w
      assert property (@(posedge clk) disable iff (!rst_n)
        (enq_valid[w] && enq_uop[w].dest_en && !enq_uop[w].dest_fp && (enq_uop[w].dest_preg != '0))
          |-> (enq_uop[w].dest_preg[1] == 1'b0))
        else $error("isu_iq IQ_INT0: v4a_2p2_lsu2 bank violation dest_preg=%0d (bank=%0d)",
                    enq_uop[w].dest_preg, enq_uop[w].dest_preg[1:0]);
    end
  end
  if (QID == IQ_INT1) begin : g_v4a_int1_bank_chk
    for (genvar w = 0; w < DW; w++) begin : g_w
      assert property (@(posedge clk) disable iff (!rst_n)
        (enq_valid[w] && enq_uop[w].dest_en && !enq_uop[w].dest_fp && (enq_uop[w].dest_preg != '0))
          |-> (enq_uop[w].dest_preg[1] == 1'b1))
        else $error("isu_iq IQ_INT1: v4a_2p2_lsu2 bank violation dest_preg=%0d (bank=%0d)",
                    enq_uop[w].dest_preg, enq_uop[w].dest_preg[1:0]);
    end
  end
  if (HAS_PE) begin : g_pe_sva
    for (genvar i = 0; i < SIZE; i++) begin : g_si
      if (HAS_PE_S1) begin : g_s1
        assert property (@(posedge clk) disable iff (!rst_n)
          prev_enq_fast1[i] |-> (slot_valid[i] && slot_uop[i].src1_en &&
                                 (slot_uop[i].src1_preg != '0) &&
                                 (slot_uop[i].src1_preg < PRF_IDX_WIDTH'(PRF_NUM))));
      end
      if (HAS_PE_S2) begin : g_s2
        assert property (@(posedge clk) disable iff (!rst_n)
          prev_enq_fast2[i] |-> (slot_valid[i] && slot_uop[i].src2_en &&
                                 (slot_uop[i].src2_preg != '0) &&
                                 (slot_uop[i].src2_preg < PRF_IDX_WIDTH'(PRF_NUM))));
      end
    end
  end
  if (QID == IQ_STD) begin : g_std_amo_mutex_chk
    assert property (@(posedge clk) disable iff (!rst_n)
      !(grant_valid[0] && grant_valid[1] && grant_uop[0].src1_en));
    for (genvar w = 1; w < DW; w++) begin : g_std_hi_s1
      assert property (@(posedge clk) disable iff (!rst_n)
        enq_valid[w] |-> !enq_uop[w].src1_en);
    end
  end
`endif

endmodule

`default_nettype wire
