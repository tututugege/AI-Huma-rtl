// Wave 10 Hidden-Wall Group C (H5a + H5b + H5c) full-module cycle-exact randomized equivalence
// testbench for rtl/backend/dispatch/dispatch.sv vs independent behavioral golden model.
`default_nettype none

module eq_top;
  import ttg_cfg_pkg::*;
  import dis_pkg::*;
  import ren_pkg::ren_out_uop_t;

  parameter int NVEC = 200000;

  logic clk = 1'b0;
  always #5 clk = ~clk;

  logic                          rst_n;
  logic [DECODE_WIDTH-1:0]       ren2dis_valid;
  ren_out_uop_t                  ren2dis_uop [DECODE_WIDTH];
  logic [DECODE_WIDTH-1:0]       ren2dis_uop_is_rvc;
  logic                          csr2rob_fs_off;
  logic [LSU_MDP_BITS-1:0]       ren2dis_uop_mdp [DECODE_WIDTH];
  logic [31:0]                   ren2dis_uop_pc  [DECODE_WIDTH];
  logic                          rob2dis_ready;
  logic                          rob2dis_empty;
  logic                          rob2dis_stall;
  logic [ROB_IDX_WIDTH-1:0]      rob2dis_enq_idx;
  logic [ROB_IDX_WIDTH:0]        rob2dis_free;
  logic                          rob2dis_rob_flag;
  logic [IQ_READY_NUM_WIDTH-1:0] iss2dis_ready_num [IQ_NUM];
  logic [5:0]                    lsu2dis_stq_tail;
  logic                          lsu2dis_stq_tail_flag;
  logic [6:0]                    lsu2dis_stq_free;
  logic [6:0]                    lsu2dis_ldq_free;
  logic [5:0]                    lsu2dis_ldq_alloc_idx [DECODE_WIDTH];
  logic [MAX_WAKEUP_PORTS-1:0]   iss_awake_wake_valid;
  logic [PRF_IDX_WIDTH-1:0]      iss_awake_wake_preg [MAX_WAKEUP_PORTS];
  logic [ALU_NUM-1:0]            iss_awake_cancel_valid;
  logic [PRF_IDX_WIDTH-1:0]      iss_awake_cancel_preg [ALU_NUM];
  logic [NUM_LSU_WAKE-1:0]       lsu2iss_wake_valid;
  logic [PRF_IDX_WIDTH-1:0]      lsu2iss_wake_preg [NUM_LSU_WAKE];
  logic [LSU_LDU_COUNT-1:0]      lsu2iss_cancel_valid;
  logic [PRF_IDX_WIDTH-1:0]      lsu2iss_cancel_preg [LSU_LDU_COUNT];
  logic                          rob_bcast_flush;
  logic                          dec_bcast_mispred;

  // DUT outputs
  logic                          dut_dis2ren_ready;
  logic [DECODE_WIDTH-1:0]       dut_dis2rob_dis_fire;
  logic                          dut_pmu_slot_valid [DECODE_WIDTH];
  dis_rob_uop_t                  dut_dis2rob_uop [DECODE_WIDTH];
  logic [IQ_NUM*IQ_PORTS-1:0]               dut_dis2iss_req_valid;
  logic [IQ_NUM*IQ_PORTS*DIS_ISS_UOP_W-1:0] dut_dis2iss_req_uop;
  logic [DECODE_WIDTH-1:0]       dut_dis2lsu_alloc_req;
  logic [ROB_IDX_WIDTH-1:0]      dut_dis2lsu_rob_idx [DECODE_WIDTH];
  logic [DECODE_WIDTH-1:0]       dut_dis2lsu_rob_flag;
  logic [LSU_MDP_BITS-1:0]       dut_dis2lsu_stq_mdp [DECODE_WIDTH];
  logic                          dut_dis2lsu_amo_rmw;
  logic [4:0]                    dut_dis2lsu_amo_op;
  logic [DECODE_WIDTH-1:0]       dut_dis2lsu_ldq_alloc_req;
  logic [5:0]                    dut_dis2lsu_ldq_idx [DECODE_WIDTH];
  logic [ROB_IDX_WIDTH-1:0]      dut_dis2lsu_ldq_rob_idx [DECODE_WIDTH];
  logic [DECODE_WIDTH-1:0]       dut_dis2lsu_ldq_rob_flag;
  logic [LSU_MDP_BITS-1:0]       dut_dis2lsu_ldq_mdp [DECODE_WIDTH];
  logic [31:0]                   dut_dis2lsu_ldq_pc  [DECODE_WIDTH];

  dispatch u_dut (
    .clk, .rst_n,
    .ren2dis_valid, .ren2dis_uop, .ren2dis_uop_is_rvc, .csr2rob_fs_off,
    .ren2dis_uop_mdp, .ren2dis_uop_pc,
    .rob2dis_ready, .rob2dis_empty, .rob2dis_stall,
    .rob2dis_enq_idx, .rob2dis_free, .rob2dis_rob_flag,
    .iss2dis_ready_num,
    .lsu2dis_stq_tail, .lsu2dis_stq_tail_flag, .lsu2dis_stq_free, .lsu2dis_ldq_free,
    .lsu2dis_ldq_alloc_idx,
    .iss_awake_wake_valid, .iss_awake_wake_preg,
    .iss_awake_cancel_valid, .iss_awake_cancel_preg,
    .lsu2iss_wake_valid, .lsu2iss_wake_preg,
    .lsu2iss_cancel_valid, .lsu2iss_cancel_preg,
    .rob_bcast_flush, .dec_bcast_mispred,
    .dis2ren_ready(dut_dis2ren_ready),
    .dis2rob_dis_fire(dut_dis2rob_dis_fire),
    .pmu_slot_valid(dut_pmu_slot_valid),
    .dis2rob_uop(dut_dis2rob_uop),
    .dis2iss_req_valid(dut_dis2iss_req_valid),
    .dis2iss_req_uop(dut_dis2iss_req_uop),
    .dis2lsu_alloc_req(dut_dis2lsu_alloc_req),
    .dis2lsu_rob_idx(dut_dis2lsu_rob_idx),
    .dis2lsu_rob_flag(dut_dis2lsu_rob_flag),
    .dis2lsu_stq_mdp(dut_dis2lsu_stq_mdp),
    .dis2lsu_amo_rmw(dut_dis2lsu_amo_rmw),
    .dis2lsu_amo_op(dut_dis2lsu_amo_op),
    .dis2lsu_ldq_alloc_req(dut_dis2lsu_ldq_alloc_req),
    .dis2lsu_ldq_idx(dut_dis2lsu_ldq_idx),
    .dis2lsu_ldq_rob_idx(dut_dis2lsu_ldq_rob_idx),
    .dis2lsu_ldq_rob_flag(dut_dis2lsu_ldq_rob_flag),
    .dis2lsu_ldq_mdp(dut_dis2lsu_ldq_mdp),
    .dis2lsu_ldq_pc(dut_dis2lsu_ldq_pc)
  );

  // ---- Independent Golden Behavioral Reference Model (pre-H5a/b/c semantics) ----
  dis_inst_t           ref_buf [DISBUF_SIZE];
  int                  ref_head, ref_tail, ref_cnt;
  logic                ref_br_tog, ref_ld_tog;
  logic [PRF_NUM-1:0]  ref_busy_int;
  logic [FPRF_NUM-1:0] ref_busy_fp;

  // Golden pre-H5c dis_predecode
  function automatic dis_dec_t ref_predecode(
    input inst_type_e               t,
    input logic [4:0]               a_op,
    input logic [2:0]               f_cls,
    input logic                     m_elim,
    input logic                     d_en,
    input logic [AREG_IDX_WIDTH-1:0] d_areg,
    input logic                     d_fp,
    input logic                     s1_en,
    input logic                     s2_en,
    input logic                     s2_fp,
    input logic [CSR_IDX_WIDTH-1:0] c_idx
  );
    dis_dec_t d;
    logic     is_jump;
    d.cls          = dis_classify(t, a_op, f_cls);
    d.is_csr_like  = dis_is_csr_like(t);
    d.is_wfi       = (t == INST_WFI);
    d.is_amo_lr    = (a_op == AMO_LR);
    d.is_amo_rmw   = d.cls.is_amo && !d.is_amo_lr && !d.cls.is_amo_sc;
    d.is_plain_st  = (t == INST_STORE);
    d.has_int      = d.cls.to_int && !m_elim;
    case (t)
      INST_MUL:          d.int_op = UOP_MUL;
      INST_DIV:          d.int_op = UOP_DIV;
      INST_CSR:          d.int_op = UOP_CSR;
      INST_FENCE:        d.int_op = UOP_FENCE;
      INST_ECALL:        d.int_op = UOP_ECALL;
      INST_MRET:         d.int_op = UOP_MRET;
      INST_SRET:         d.int_op = UOP_SRET;
      INST_SFENCE_VMA:   d.int_op = UOP_SFENCE_VMA;
      INST_FENCE_I:      d.int_op = UOP_FENCE_I;
      INST_EBREAK:       d.int_op = UOP_EBREAK;
      INST_WFI:          d.int_op = UOP_WFI;
      INST_WRS_NTO:      d.int_op = UOP_ADD;
      INST_SFENCE_INVAL: d.int_op = UOP_FENCE;
      INST_FPOP:         d.int_op = UOP_I2F;
      default:           d.int_op = UOP_ADD;
    endcase
    d.int_fixed_q0 = (d.int_op == UOP_CSR) || (d.int_op == UOP_DIV);
    d.int_fixed_q1 = (d.int_op == UOP_I2F);
    d.is_int_steer = d.has_int && !d.int_fixed_q0 && !d.int_fixed_q1;
    is_jump        = (t == INST_JAL) || (t == INST_JALR);
    d.br_op        = is_jump ? UOP_JUMP : UOP_BR;
    d.br_src1_en   = is_jump ? (t == INST_JALR) : s1_en;
    d.br_src2_en   = is_jump ? 1'b0 : s2_en;
    case (f_cls)
      FPC_FDIV: d.fp_op = UOP_FDIV;
      FPC_MISC: d.fp_op = UOP_FMISC;
      default:  d.fp_op = UOP_FMA;
    endcase
    d.dest_written = d_en && ((d_areg != '0) || d_fp) && !m_elim;
    d.busy_set_en  = d_en && !m_elim;
    d.fs_need      = (t == INST_FPOP) ||
                     (t == INST_LOAD && d_fp) ||
                     (t == INST_STORE && s2_fp) ||
                     (t == INST_CSR && c_idx >= CSR_IDX_WIDTH'(1) && c_idx <= CSR_IDX_WIDTH'(3));
    d.expect_mask  = '0;
    if (d.has_int || d.cls.to_br || d.cls.is_load || d.cls.to_fp) d.expect_mask = d.expect_mask | CPLT_G0;
    if (d.cls.is_store) d.expect_mask = d.expect_mask | CPLT_G1;
    if (d.cls.is_store) d.expect_mask = d.expect_mask | CPLT_G2;
    if (d.cls.is_amo && !d.is_amo_lr) d.expect_mask = CPLT_G0 | CPLT_G2;
    return d;
  endfunction

  // Golden outputs
  logic                          ref_dis2ren_ready;
  logic [DECODE_WIDTH-1:0]       ref_dis2rob_dis_fire;
  logic                          ref_pmu_slot_valid [DECODE_WIDTH];
  dis_rob_uop_t                  ref_dis2rob_uop [DECODE_WIDTH];
  logic [IQ_NUM*IQ_PORTS-1:0]    ref_req_valid;
  dis_iss_uop_t                  ref_req_uop [IQ_NUM * IQ_PORTS];
  logic [DECODE_WIDTH-1:0]       ref_st_req;
  logic [ROB_IDX_WIDTH-1:0]      ref_st_rob_idx [DECODE_WIDTH];
  logic [DECODE_WIDTH-1:0]       ref_st_rob_flag;
  logic [LSU_MDP_BITS-1:0]       ref_st_mdp [DECODE_WIDTH];
  logic                          ref_amo_rmw;
  logic [4:0]                    ref_amo_op;
  logic [DECODE_WIDTH-1:0]       ref_ld_req;
  logic [5:0]                    ref_ld_idx [DECODE_WIDTH];
  logic [ROB_IDX_WIDTH-1:0]      ref_ld_rob_idx [DECODE_WIDTH];
  logic [DECODE_WIDTH-1:0]       ref_ld_rob_flag;
  logic [LSU_MDP_BITS-1:0]       ref_ld_mdp [DECODE_WIDTH];
  logic [31:0]                   ref_ld_pc  [DECODE_WIDTH];

  task automatic compute_ref();
    dis_inst_t win [NUM_SLOTS];
    logic [NUM_SLOTS-1:0] v;
    int ld_cnt, st_cnt;
    int iq_cnt [IQ_NUM];
    int iq_cap [IQ_NUM];
    int r0, r1, gap, gap_c;
    logic br_p, int_p;
    logic stopped;

    ref_dis2ren_ready = (ref_cnt <= (DISBUF_SIZE - NUM_SLOTS));
    for (int i = 0; i < NUM_SLOTS; i++) begin
      v[i] = (i < ref_cnt);
      ref_pmu_slot_valid[i] = v[i];
      win[i] = ref_buf[(ref_head + i) % DISBUF_SIZE];
    end

    for (int q = 0; q < IQ_NUM; q++) begin
      iq_cnt[q] = 0;
      iq_cap[q] = (int'(iss2dis_ready_num[q]) >= dis_iq_enq_w(q)) ? dis_iq_enq_w(q) : int'(iss2dis_ready_num[q]);
    end
    for (int p = 0; p < IQ_NUM * IQ_PORTS; p++) begin
      ref_req_valid[p] = 1'b0;
      ref_req_uop[p]   = '0;
    end
    ref_st_req      = '0;
    ref_st_rob_flag = '0;
    ref_ld_req      = '0;
    ref_ld_rob_flag = '0;
    for (int k = 0; k < NUM_SLOTS; k++) begin
      ref_st_rob_idx[k] = '0; ref_st_mdp[k] = '0;
      ref_ld_idx[k] = '0; ref_ld_rob_idx[k] = '0; ref_ld_mdp[k] = '0; ref_ld_pc[k] = '0;
    end

    r0 = int'(iss2dis_ready_num[IQ_LD0][IQ_LD_READY_NUM_WIDTH-1:0]);
    r1 = int'(iss2dis_ready_num[IQ_LD1][IQ_LD_READY_NUM_WIDTH-1:0]);
    gap = (r1 > r0) ? (r1 - r0) : (r0 - r1);
    gap_c = (gap >= IQ_LD_ENQ_WIDTH) ? IQ_LD_ENQ_WIDTH : gap;

    ld_cnt  = 0;
    st_cnt  = 0;
    br_p    = ref_br_tog;
    int_p   = ~ref_br_tog;
    stopped = rob_bcast_flush || dec_bcast_mispred || rob2dis_stall || !rob2dis_ready;
    ref_dis2rob_dis_fire = '0;

    for (int i = 0; i < NUM_SLOTS; i++) begin
      logic [ROB_IDX_WIDTH:0] rpos;
      logic [STQ_POS_W-1:0]   spos;
      logic [LDQ_IDX_WIDTH-1:0] lidx;
      logic b1, b2, b3, ow1, ow2, ow3, t1, t2, t3;
      logic sblk, can_fire;
      logic [IQ_NUM-1:0] has_q;
      logic to_ld1;
      int ld_rk, st_rk;
      dis_iss_uop_t base_u, u_k [K_NUM];

      rpos = {rob2dis_rob_flag, rob2dis_enq_idx} + (ROB_IDX_WIDTH+1)'(i);
      spos = {lsu2dis_stq_tail_flag, lsu2dis_stq_tail} + STQ_POS_W'(st_cnt);
      lidx = (win[i].dec.cls.is_load && ld_cnt < LDQ_ACTIVE) ? lsu2dis_ldq_alloc_idx[ld_cnt] : '0;

      ref_dis2rob_uop[i] = '{
        diag_val:        {{(XLEN_BITS-32){1'b0}}, win[i].diag_val},
        dest_areg:       win[i].dest_areg,
        src1_areg:       win[i].src1_areg,
        dest_fp:         win[i].dest_fp,
        fs_need:         win[i].dec.fs_need,
        ftq_idx:         win[i].ftq_idx,
        ftq_offset:      win[i].ftq_offset,
        ftq_is_last:     win[i].ftq_is_last,
        itype:           win[i].itype,
        dest_en:         win[i].dest_en,
        is_amo_lr:       win[i].dec.is_amo_lr,
        imm:             win[i].imm,
        rob_idx:         rpos[ROB_IDX_WIDTH-1:0],
        stq_idx:         (win[i].dec.cls.is_load || win[i].dec.cls.is_store) ? spos[STQ_IDX_WIDTH-1:0] : '0,
        stq_flag:        (win[i].dec.cls.is_load || win[i].dec.cls.is_store) && spos[STQ_IDX_WIDTH],
        expect_mask:     win[i].dec.expect_mask,
        rob_flag:        rpos[ROB_IDX_WIDTH],
        page_fault_inst: win[i].page_fault_inst,
        pf_inst_hi:      win[i].pf_inst_hi,
        illegal_inst:    win[i].illegal_inst
      };

      // Source busy
      ow1 = 1'b0; ow2 = 1'b0; ow3 = 1'b0;
      for (int j = 0; j < i; j++) begin
        logic dw, dwf;
        dw  = v[j] && win[j].dec.dest_written;
        dwf = dw && win[j].dest_fp;
        if (dw  && (win[i].src1_preg == win[j].dest_preg)) ow1 = 1'b1;
        if (dw  && (win[i].src2_preg == win[j].dest_preg)) ow2 = 1'b1;
        if (dwf && (win[i].src3_preg[FP_IDX_W-1:0] == win[j].dest_preg[FP_IDX_W-1:0])) ow3 = 1'b1;
      end
      t1 = win[i].src1_preg[INT_IDX_W]
           ? ((int'(win[i].src1_preg[FP_IDX_W-1:0]) < FPRF_NUM) ? ref_busy_fp[win[i].src1_preg[FP_IDX_W-1:0]] : 1'b0)
           : ref_busy_int[win[i].src1_preg[INT_IDX_W-1:0]];
      t2 = win[i].src2_preg[INT_IDX_W]
           ? ((int'(win[i].src2_preg[FP_IDX_W-1:0]) < FPRF_NUM) ? ref_busy_fp[win[i].src2_preg[FP_IDX_W-1:0]] : 1'b0)
           : ref_busy_int[win[i].src2_preg[INT_IDX_W-1:0]];
      t3 = (int'(win[i].src3_preg[FP_IDX_W-1:0]) < FPRF_NUM) ? ref_busy_fp[win[i].src3_preg[FP_IDX_W-1:0]] : 1'b0;
      b1 = win[i].src1_en && (t1 || ow1);
      b2 = win[i].src2_en && (t2 || ow2);
      b3 = win[i].src3_en && (t3 || ow3);

      // Decompose
      base_u = '{dest_preg: win[i].dest_preg, src1_preg: win[i].src1_preg,
                 src2_preg: win[i].src2_preg, src3_preg: win[i].src3_preg,
                 ftq_idx: win[i].ftq_idx, ftq_offset: win[i].ftq_offset,
                 is_atomic: win[i].is_atomic, dest_en: win[i].dest_en,
                 src1_en: win[i].src1_en, src2_en: win[i].src2_en, src3_en: win[i].src3_en,
                 src1_busy: b1, src2_busy: b2, src3_busy: b3,
                 dest_fp: win[i].dest_fp, src1_fp: win[i].src1_fp, src2_fp: win[i].src2_fp,
                 src1_is_pc: win[i].src1_is_pc, src2_is_imm: win[i].src2_is_imm,
                 is_word: win[i].is_word, func3: win[i].func3, func7: win[i].func7,
                 imm: win[i].imm, csr_idx: win[i].csr_idx,
                 rob_idx: rpos[ROB_IDX_WIDTH-1:0],
                 stq_idx: ref_dis2rob_uop[i].stq_idx, stq_flag: ref_dis2rob_uop[i].stq_flag,
                 ldq_idx: lidx, rob_flag: rpos[ROB_IDX_WIDTH], op: UOP_ADD};

      for (int k = 0; k < K_NUM; k++) u_k[k] = base_u;
      u_k[K_INT].op = win[i].dec.int_op;
      u_k[K_LD].op  = UOP_LOAD;
      if (win[i].dec.cls.is_amo) u_k[K_LD].src2_en = 1'b0;
      u_k[K_STA].op = UOP_STA;
      u_k[K_STA].src2_en = 1'b0;
      if (!win[i].dec.cls.is_amo) u_k[K_STA].dest_en = 1'b0;
      u_k[K_STD].op = UOP_STD;
      u_k[K_STD].is_atomic = 1'b0;
      u_k[K_STD].dest_en = 1'b0;
      u_k[K_STD].src1_en = 1'b0;
      u_k[K_STD].src1_busy = 1'b0;
      u_k[K_STD].src2_en = 1'b1;
      u_k[K_BR].op  = win[i].dec.br_op;
      u_k[K_BR].src1_en = win[i].dec.br_src1_en;
      u_k[K_BR].src2_en = win[i].dec.br_src2_en;
      u_k[K_FP].op  = win[i].dec.fp_op;

      // Steering
      ld_rk = ld_cnt;
      st_rk = st_cnt;
      if (r0 == r1) to_ld1 = ref_ld_tog ^ ld_rk[0];
      else if (ld_rk < gap_c) to_ld1 = (r1 > r0);
      else if (gap_c == IQ_LD_ENQ_WIDTH) to_ld1 = (r0 > r1);
      else to_ld1 = (r1 > r0) ? (((ld_rk - gap_c) & 1) != 0) : (((ld_rk - gap_c) & 1) == 0);

      has_q = '0;
      if (win[i].dec.has_int) begin
        if (win[i].dec.int_fixed_q0)      has_q[IQ_INT]  = 1'b1;
        else if (win[i].dec.int_fixed_q1) has_q[IQ_INT1] = 1'b1;
        else begin
          if (int_p) has_q[IQ_INT1] = 1'b1; else has_q[IQ_INT] = 1'b1;
        end
      end
      if (win[i].dec.cls.to_br) begin
        if (br_p) has_q[IQ_INT1] = 1'b1; else has_q[IQ_INT] = 1'b1;
      end
      if (win[i].dec.cls.is_load) begin
        if (to_ld1) has_q[IQ_LD1] = 1'b1; else has_q[IQ_LD0] = 1'b1;
      end
      if (win[i].dec.cls.is_store) begin
        has_q[IQ_STA] = 1'b1;
        has_q[IQ_STD] = 1'b1;
      end
      if (win[i].dec.cls.to_fp) has_q[IQ_FP] = 1'b1;

      if (v[i]) begin
        sblk = (i == 0) ? ((win[i].dec.is_csr_like || win[i].dec.cls.is_amo) && !rob2dis_empty)
                        : (win[i].dec.is_csr_like || win[i].dec.cls.is_amo);
        can_fire = !stopped && !sblk;
        for (int q = 0; q < IQ_NUM; q++) begin
          if (has_q[q] && (iq_cnt[q] >= iq_cap[q])) can_fire = 1'b0;
        end
        if (win[i].dec.cls.is_load  && ((ld_cnt >= LDQ_ACTIVE) || (ld_cnt >= int'(lsu2dis_ldq_free)))) can_fire = 1'b0;
        if (win[i].dec.cls.is_store && ((st_cnt >= STQ_ACTIVE) || (st_cnt >= int'(lsu2dis_stq_free)))) can_fire = 1'b0;

        if (can_fire) begin
          ref_dis2rob_dis_fire[i] = 1'b1;
          for (int q = 0; q < IQ_NUM; q++) begin
            if (has_q[q]) begin
              int p = q * IQ_PORTS + iq_cnt[q];
              ref_req_valid[p] = 1'b1;
              case (q)
                IQ_INT, IQ_INT1: ref_req_uop[p] = win[i].dec.cls.to_br ? u_k[K_BR] : u_k[K_INT];
                IQ_LD0, IQ_LD1:  ref_req_uop[p] = u_k[K_LD];
                IQ_STA:          ref_req_uop[p] = u_k[K_STA];
                IQ_STD:          ref_req_uop[p] = u_k[K_STD];
                IQ_FP:           ref_req_uop[p] = u_k[K_FP];
                default: ;
              endcase
            end
          end
          if (win[i].dec.cls.is_store) begin
            ref_st_req[st_cnt]      = 1'b1;
            ref_st_rob_idx[st_cnt]  = rpos[ROB_IDX_WIDTH-1:0];
            ref_st_rob_flag[st_cnt] = rpos[ROB_IDX_WIDTH];
            ref_st_mdp[st_cnt]      = win[i].mdp;
          end
          if (win[i].dec.cls.is_load) begin
            ref_ld_req[ld_cnt]      = 1'b1;
            ref_ld_idx[ld_cnt]      = lsu2dis_ldq_alloc_idx[ld_cnt];
            ref_ld_rob_idx[ld_cnt]  = rpos[ROB_IDX_WIDTH-1:0];
            ref_ld_rob_flag[ld_cnt] = rpos[ROB_IDX_WIDTH];
            ref_ld_mdp[ld_cnt]      = win[i].mdp;
            ref_ld_pc[ld_cnt]       = win[i].pc;
          end
          if (win[i].dec.cls.is_amo || win[i].dec.is_wfi) stopped = 1'b1;
        end else begin
          stopped = 1'b1;
        end

        // Advance per-group counts for valid lanes (independent of fire for IQ/LSQ rank)
        for (int q = 0; q < IQ_NUM; q++) if (has_q[q]) iq_cnt[q]++;
        if (win[i].dec.cls.is_load)  ld_cnt++;
        if (win[i].dec.cls.is_store) st_cnt++;
        if (win[i].dec.cls.to_br)    br_p  = ~br_p;
        if (win[i].dec.is_int_steer) int_p = ~int_p;
      end
    end

    ref_amo_rmw = ref_dis2rob_dis_fire[0] && win[0].dec.is_amo_rmw;
    ref_amo_op  = win[0].func7[6:2];
  endtask

  task automatic step_ref();
    logic [PRF_NUM-1:0]  next_int;
    logic [FPRF_NUM-1:0] next_fp;
    int pop_n, enq_n;
    logic kill;
    logic br_flp, ld_flp;
    dis_inst_t win0 [NUM_SLOTS];

    for (int i = 0; i < NUM_SLOTS; i++) win0[i] = ref_buf[(ref_head + i) % DISBUF_SIZE];

    // Busy table update
    next_int = ref_busy_int;
    next_fp  = ref_busy_fp;
    for (int k = 0; k < LSU_LDU_COUNT; k++) begin
      if (lsu2iss_cancel_valid[k]) begin
        if (lsu2iss_cancel_preg[k][INT_IDX_W]) begin
          if (int'(lsu2iss_cancel_preg[k][FP_IDX_W-1:0]) < FPRF_NUM)
            next_fp[lsu2iss_cancel_preg[k][FP_IDX_W-1:0]] = 1'b1;
        end else begin
          next_int[lsu2iss_cancel_preg[k][INT_IDX_W-1:0]] = 1'b1;
        end
      end
    end
    for (int a = 0; a < ALU_NUM; a++) begin
      if (iss_awake_cancel_valid[a])
        next_int[iss_awake_cancel_preg[a][INT_IDX_W-1:0]] = 1'b1;
    end
    for (int w = 0; w < MAX_WAKEUP_PORTS; w++) begin
      if (iss_awake_wake_valid[w]) begin
        if (w >= WAKE_MUL_BASE && w < WAKE_FP_BASE)
          next_int[iss_awake_wake_preg[w][INT_IDX_W-1:0]] = 1'b0;
        else if (iss_awake_wake_preg[w][INT_IDX_W]) begin
          if (int'(iss_awake_wake_preg[w][FP_IDX_W-1:0]) < FPRF_NUM)
            next_fp[iss_awake_wake_preg[w][FP_IDX_W-1:0]] = 1'b0;
        end else begin
          next_int[iss_awake_wake_preg[w][INT_IDX_W-1:0]] = 1'b0;
        end
      end
    end
    for (int w = 0; w < NUM_LSU_WAKE; w++) begin
      if (lsu2iss_wake_valid[w]) begin
        if (lsu2iss_wake_preg[w][INT_IDX_W]) begin
          if (int'(lsu2iss_wake_preg[w][FP_IDX_W-1:0]) < FPRF_NUM)
            next_fp[lsu2iss_wake_preg[w][FP_IDX_W-1:0]] = 1'b0;
        end else begin
          next_int[lsu2iss_wake_preg[w][INT_IDX_W-1:0]] = 1'b0;
        end
      end
    end
    for (int i = 0; i < NUM_SLOTS; i++) begin
      if (ref_dis2rob_dis_fire[i] && win0[i].dec.busy_set_en) begin
        if (win0[i].dest_fp) begin
          if (int'(win0[i].dest_preg[FP_IDX_W-1:0]) < FPRF_NUM)
            next_fp[win0[i].dest_preg[FP_IDX_W-1:0]] = 1'b1;
        end else begin
          next_int[win0[i].dest_preg[INT_IDX_W-1:0]] = 1'b1;
        end
      end
    end
    ref_busy_int = next_int;
    ref_busy_fp  = next_fp;

    // Toggles
    br_flp = 1'b0;
    ld_flp = 1'b0;
    for (int i = 0; i < NUM_SLOTS; i++) begin
      if (ref_dis2rob_dis_fire[i] && win0[i].dec.cls.to_br) br_flp = ~br_flp;
      if (ref_dis2rob_dis_fire[i] && win0[i].dec.cls.is_load) ld_flp = ~ld_flp;
    end
    begin
      logic int_flp;
      int_flp = 1'b0;
      for (int i = 0; i < NUM_SLOTS; i++) begin
        if (ref_dis2rob_dis_fire[i] && win0[i].dec.is_int_steer) int_flp = ~int_flp;
      end
      ref_br_tog = ref_br_tog ^ (br_flp | int_flp);
      ref_ld_tog = ref_ld_tog ^ ld_flp;
    end

    // DisBuf update
    kill  = rob_bcast_flush || dec_bcast_mispred;
    pop_n = 0;
    for (int i = 0; i < NUM_SLOTS; i++) if (ref_dis2rob_dis_fire[i]) pop_n++;
    enq_n = 0;
    if (!kill && ref_dis2ren_ready) begin
      for (int j = 0; j < NUM_SLOTS; j++) begin
        if (ren2dis_valid[j]) begin
          inst_type_e it_raw, it_i;
          logic fp_off, de, s1e, s2e, dfp, s2fp, ill;
          dis_inst_t ni;
          it_raw = inst_type_e'(ren2dis_uop[j].inst_type);
          fp_off = csr2rob_fs_off &&
                   (((it_raw == INST_LOAD)  && ren2dis_uop[j].dest_fp) ||
                    ((it_raw == INST_STORE) && ren2dis_uop[j].src2_fp));
          it_i = fp_off ? INST_NOP : it_raw;
          de   = fp_off ? 1'b0 : ren2dis_uop[j].dest_en;
          s1e  = fp_off ? 1'b0 : ren2dis_uop[j].src1_en;
          s2e  = fp_off ? 1'b0 : ren2dis_uop[j].src2_en;
          dfp  = fp_off ? 1'b0 : ren2dis_uop[j].dest_fp;
          s2fp = fp_off ? 1'b0 : ren2dis_uop[j].src2_fp;
          ill  = fp_off ? 1'b1 : ren2dis_uop[j].illegal_inst;
          ni = '{
            diag_val: ren2dis_uop[j].diag_val[31:0],
            dest_areg: ren2dis_uop[j].dest_areg, src1_areg: ren2dis_uop[j].src1_areg,
            dest_preg: ren2dis_uop[j].dest_preg, src1_preg: ren2dis_uop[j].src1_preg,
            src2_preg: ren2dis_uop[j].src2_preg, src3_preg: ren2dis_uop[j].src3_preg,
            dest_fp: dfp, src1_fp: ren2dis_uop[j].src1_fp, src2_fp: s2fp,
            src3_en: ren2dis_uop[j].src3_en, ftq_idx: ren2dis_uop[j].ftq_idx,
            ftq_offset: ren2dis_uop[j].ftq_offset, ftq_is_last: ren2dis_uop[j].ftq_is_last,
            itype: it_i, dest_en: de, src1_en: s1e, src2_en: s2e,
            is_atomic: ren2dis_uop[j].is_atomic, src1_is_pc: ren2dis_uop[j].src1_is_pc,
            src2_is_imm: ren2dis_uop[j].src2_is_imm, is_word: ren2dis_uop[j].is_word,
            func3: ren2dis_uop[j].func3, func7: ren2dis_uop[j].func7,
            imm: ren2dis_uop[j].imm, csr_idx: ren2dis_uop[j].csr_idx,
            page_fault_inst: ren2dis_uop[j].page_fault_inst, pf_inst_hi: ren2dis_uop[j].pf_inst_hi,
            illegal_inst: ill, mdp: ren2dis_uop_mdp[j], pc: ren2dis_uop_pc[j],
            dec: ref_predecode(it_i, ren2dis_uop[j].func7[6:2], ren2dis_uop[j].fp_cls,
                               ren2dis_uop[j].me_elim, de, ren2dis_uop[j].dest_areg,
                               dfp, s1e, s2e, s2fp, ren2dis_uop[j].csr_idx)
          };
          ref_buf[(ref_tail + enq_n) % DISBUF_SIZE] = ni;
          enq_n++;
        end
      end
    end
    if (kill) begin
      ref_head = 0; ref_tail = 0; ref_cnt = 0;
    end else begin
      ref_head = (ref_head + pop_n) % DISBUF_SIZE;
      ref_tail = (ref_tail + enq_n) % DISBUF_SIZE;
      ref_cnt  = ref_cnt + enq_n - pop_n;
    end
  endtask

  logic [63:0] rng = 64'h517c_c1b7_2722_0a95;
  function automatic logic [31:0] urand();
    rng = rng ^ (rng << 13);
    rng = rng ^ (rng >> 7);
    rng = rng ^ (rng << 17);
    return rng[31:0];
  endfunction

  function automatic logic [PRF_IDX_WIDTH-1:0] rand_preg(input logic want_fp);
    logic [31:0] r = urand();
    if (want_fp) return {1'b1, FP_IDX_W'(r % FPRF_NUM)};
    else         return {1'b0, INT_IDX_W'(r & 8'hff)};
  endfunction

  task automatic drive_inputs();
    logic [31:0] r;
    ren2dis_uop_is_rvc = '0;
    r = urand();
    rob_bcast_flush   = (r[4:0] == 5'd0);
    dec_bcast_mispred = (r[9:5] == 5'd0);
    rob2dis_stall     = (r[12:10] == 3'd0);
    rob2dis_ready     = (r[15:13] != 3'd0);
    rob2dis_empty     = (r[18:16] == 3'd0);
    csr2rob_fs_off    = (r[21:19] == 3'd0);
    rob2dis_enq_idx   = r[29:22];
    rob2dis_rob_flag  = r[30];
    rob2dis_free      = (ROB_IDX_WIDTH+1)'(DISBUF_SIZE + (urand() % (ROB_NUM - DISBUF_SIZE + 1)));

    r = urand();
    lsu2dis_stq_tail      = r[5:0];
    lsu2dis_stq_tail_flag = r[6];
    // Bias toward tight boundaries 0..7 half the time to stress LDQ/STQ caps
    lsu2dis_stq_free = r[7] ? 7'(r[10:8]) : 7'(urand() % (STQ_SIZE + 1));
    lsu2dis_ldq_free = r[11] ? 7'(r[14:12]) : 7'(urand() % (LDQ_SIZE + 1));
    for (int i = 0; i < DECODE_WIDTH; i++) lsu2dis_ldq_alloc_idx[i] = 6'(urand());

    // Ready_num in legal SVA ranges (biased toward tight boundaries)
    for (int q = 0; q < IQ_NUM; q++) begin
      r = urand();
      if (q == IQ_LD0 || q == IQ_LD1)
        iss2dis_ready_num[q] = r[0] ? IQ_READY_NUM_WIDTH'(r[3:1] % 6)
                                    : IQ_READY_NUM_WIDTH'(r[15:8] % (IQ_LD_SIZE + 1));
      else if (q == IQ_STA)
        iss2dis_ready_num[q] = r[0] ? IQ_READY_NUM_WIDTH'(r[3:1] % 6)
                                    : IQ_READY_NUM_WIDTH'(r[15:8] % (IQ_STA_SIZE + 1));
      else
        iss2dis_ready_num[q] = IQ_READY_NUM_WIDTH'(r[7:0] % (dis_iq_enq_w(q) + 1));
    end

    // Ren2dis group
    r = urand();
    ren2dis_valid = r[7:0];
    for (int i = 0; i < DECODE_WIDTH; i++) begin
      logic [31:0] r1 = urand();
      logic [31:0] r2 = urand();
      inst_type_e it = inst_type_e'({27'd0, r1[4:0]} % 32'd22);
      logic dfp = r1[5];
      logic s1fp = r1[6];
      logic s2fp = r1[7];
      ren2dis_uop[i]                 = '0;
      ren2dis_uop[i].diag_val        = {32'd0, r2};
      ren2dis_uop[i].inst_type       = it;
      ren2dis_uop[i].dest_areg       = r1[12:8];
      ren2dis_uop[i].src1_areg       = r1[17:13];
      ren2dis_uop[i].dest_en         = r1[18];
      ren2dis_uop[i].src1_en         = r1[19];
      ren2dis_uop[i].src2_en         = r1[20];
      ren2dis_uop[i].src3_en         = (it == INST_FPOP) && r1[21];
      ren2dis_uop[i].dest_fp         = dfp;
      ren2dis_uop[i].src1_fp         = s1fp;
      ren2dis_uop[i].src2_fp         = s2fp;
      ren2dis_uop[i].dest_preg       = rand_preg(dfp);
      ren2dis_uop[i].src1_preg       = rand_preg(s1fp);
      ren2dis_uop[i].src2_preg       = rand_preg(s2fp);
      ren2dis_uop[i].src3_preg       = rand_preg(1'b1);
      ren2dis_uop[i].fp_cls          = 3'(r1[24:22] % 5);
      ren2dis_uop[i].me_elim         = r1[25] && (it == INST_ADD);
      ren2dis_uop[i].func3           = r1[28:26];
      ren2dis_uop[i].func7           = {5'(r2[4:0]), 2'b00};
      if (it == INST_AMO) begin
        case (r2[1:0])
          2'd0: ren2dis_uop[i].func7[6:2] = AMO_LR;
          2'd1: ren2dis_uop[i].func7[6:2] = AMO_SC;
          default: ren2dis_uop[i].func7[6:2] = AMO_ADD;
        endcase
      end
      ren2dis_uop[i].imm             = r2;
      ren2dis_uop[i].csr_idx         = r2[11:0];
      ren2dis_uop[i].ftq_idx         = r2[17:12];
      ren2dis_uop[i].ftq_offset      = r2[21:18];
      ren2dis_uop[i].ftq_is_last     = r2[22];
      ren2dis_uop[i].is_atomic       = (it == INST_AMO);
      ren2dis_uop[i].src1_is_pc      = r2[23];
      ren2dis_uop[i].src2_is_imm     = r2[24];
      ren2dis_uop[i].is_word         = r2[25];
      ren2dis_uop[i].page_fault_inst = r2[26];
      ren2dis_uop[i].pf_inst_hi      = r2[27];
      ren2dis_uop[i].illegal_inst    = r2[28];
      ren2dis_uop_mdp[i]             = r2[8:0];
      ren2dis_uop_pc[i]              = urand();
    end

    // Wakeups & cancels (respecting SVA domain invariants)
    for (int w = 0; w < MAX_WAKEUP_PORTS; w++) begin
      r = urand();
      iss_awake_wake_valid[w] = (r[2:0] == 3'd0);
      if (w >= WAKE_MUL_BASE && w < WAKE_FP_BASE)
        iss_awake_wake_preg[w] = rand_preg(1'b0);
      else
        iss_awake_wake_preg[w] = rand_preg(r[3]);
    end
    for (int a = 0; a < ALU_NUM; a++) begin
      r = urand();
      iss_awake_cancel_valid[a] = (r[3:0] == 4'd0);
      iss_awake_cancel_preg[a]  = rand_preg(1'b0);
    end
    for (int w = 0; w < NUM_LSU_WAKE; w++) begin
      r = urand();
      lsu2iss_wake_valid[w] = (r[2:0] == 3'd0);
      lsu2iss_wake_preg[w]  = rand_preg(r[3]);
    end
    for (int k = 0; k < LSU_LDU_COUNT; k++) begin
      r = urand();
      lsu2iss_cancel_valid[k] = (r[3:0] == 4'd0);
      lsu2iss_cancel_preg[k]  = rand_preg(r[4]);
    end
  endtask

  int mismatches = 0;

  initial begin
    rst_n = 1'b0;
    ref_head = 0; ref_tail = 0; ref_cnt = 0;
    ref_br_tog = 1'b0; ref_ld_tog = 1'b0;
    ref_busy_int = '0; ref_busy_fp = '0;
    for (int e = 0; e < DISBUF_SIZE; e++) ref_buf[e] = '0;
    drive_inputs();
    rob_bcast_flush = 1'b0; dec_bcast_mispred = 1'b0; ren2dis_valid = '0;
    repeat (3) @(posedge clk);
    @(negedge clk);
    rst_n = 1'b1;

    for (int cyc = 0; cyc < NVEC; cyc++) begin
      drive_inputs();
      #1;
      compute_ref();

      if (dut_dis2ren_ready !== ref_dis2ren_ready) begin
        if (mismatches < 10) $display("MISMATCH cyc=%0d dis2ren_ready dut=%b ref=%b", cyc, dut_dis2ren_ready, ref_dis2ren_ready);
        mismatches++;
      end
      if (dut_dis2rob_dis_fire !== ref_dis2rob_dis_fire) begin
        if (mismatches < 10) $display("MISMATCH cyc=%0d dis_fire dut=%b ref=%b", cyc, dut_dis2rob_dis_fire, ref_dis2rob_dis_fire);
        mismatches++;
      end
      if (dut_dis2iss_req_valid !== ref_req_valid) begin
        if (mismatches < 10) $display("MISMATCH cyc=%0d req_valid dut=%h ref=%h", cyc, dut_dis2iss_req_valid, ref_req_valid);
        mismatches++;
      end
      for (int p = 0; p < IQ_NUM * IQ_PORTS; p++) begin
        if (ref_req_valid[p]) begin
          automatic dis_iss_uop_t du = dis_iss_uop_t'(dut_dis2iss_req_uop[p * DIS_ISS_UOP_W +: DIS_ISS_UOP_W]);
          if (du !== ref_req_uop[p]) begin
            if (mismatches < 10) $display("MISMATCH cyc=%0d req_uop[%0d] dut=%h ref=%h", cyc, p, du, ref_req_uop[p]);
            mismatches++;
          end
        end
      end
      for (int i = 0; i < NUM_SLOTS; i++) begin
        if (dut_pmu_slot_valid[i] !== ref_pmu_slot_valid[i]) mismatches++;
        if (ref_dis2rob_dis_fire[i] && (dut_dis2rob_uop[i] !== ref_dis2rob_uop[i])) begin
          if (mismatches < 10) $display("MISMATCH cyc=%0d dis2rob_uop[%0d]", cyc, i);
          mismatches++;
        end
      end
      if (dut_dis2lsu_alloc_req !== ref_st_req || dut_dis2lsu_amo_rmw !== ref_amo_rmw ||
          (ref_amo_rmw && dut_dis2lsu_amo_op !== ref_amo_op) ||
          dut_dis2lsu_ldq_alloc_req !== ref_ld_req) begin
        if (mismatches < 10) $display("MISMATCH cyc=%0d lsu req/amo", cyc);
        mismatches++;
      end
      for (int k = 0; k < NUM_SLOTS; k++) begin
        if (ref_st_req[k] && (dut_dis2lsu_rob_idx[k] !== ref_st_rob_idx[k] ||
                              dut_dis2lsu_rob_flag[k] !== ref_st_rob_flag[k] ||
                              dut_dis2lsu_stq_mdp[k] !== ref_st_mdp[k])) begin
          if (mismatches < 10) $display("MISMATCH cyc=%0d st[%0d]", cyc, k);
          mismatches++;
        end
        if (ref_ld_req[k] && (dut_dis2lsu_ldq_idx[k] !== ref_ld_idx[k] ||
                              dut_dis2lsu_ldq_rob_idx[k] !== ref_ld_rob_idx[k] ||
                              dut_dis2lsu_ldq_rob_flag[k] !== ref_ld_rob_flag[k] ||
                              dut_dis2lsu_ldq_mdp[k] !== ref_ld_mdp[k] ||
                              dut_dis2lsu_ldq_pc[k] !== ref_ld_pc[k])) begin
          if (mismatches < 10) $display("MISMATCH cyc=%0d ld[%0d]", cyc, k);
          mismatches++;
        end
      end

      @(posedge clk);
      step_ref();
      @(negedge clk);
    end

    if (mismatches == 0) begin
      $display("PASS w10_h_dis_rob_eq: %0d cycles, 0 mismatches", NVEC);
      $finish;
    end else begin
      $display("FAIL w10_h_dis_rob_eq: %0d mismatches across %0d cycles", mismatches, NVEC);
      $fatal(1, "w10_h_dis_rob_eq failed");
    end
  end
endmodule

`default_nettype wire
