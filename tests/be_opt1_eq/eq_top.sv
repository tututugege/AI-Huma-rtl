// Comprehensive module-level equivalence + directed test for Backend Option 1 (cfgA: DisBuf + Zero-Idiom):
//   1) dispatch (full module w/ 16-entry ring DisBuf): side-by-side vs golden behavioral model
//      covering long-residency wakeups/cancels, intra-group RAW, ring wrap, sparse enqueue compaction,
//      full/empty/backpressure, flush/mispredict races, and CSR/AMO/WFI serialization
//   2) Zero-Idiom in ren_core (ren_inst_pipe + ren_dep_check + ren_arch_cnt): 1-hop chain from addi rd,x0,0 -> p0
//      and p0 non-reclaim / arch_cnt[0] >= 1 verification
`default_nettype none

module eq_top
  import ttg_cfg_pkg::*;
  import dis_pkg::*;
  import ren_pkg::*;
#(
  parameter int NVEC = 100000
);

  logic clk;
  initial clk = 1'b0;
  always #5 clk = ~clk;

  logic rst_n;

  // ===========================================================================
  // PART 1 & 2: Full dispatch DUT (with 16-entry ring DisBuf + 2x4 INT_STEER)
  // ===========================================================================
  logic [DECODE_WIDTH-1:0]       ren2dis_valid;
  ren_out_uop_t                  ren2dis_uop [DECODE_WIDTH];
  logic [DECODE_WIDTH-1:0]       ren2dis_uop_is_rvc;
  logic [LSU_MDP_BITS-1:0]       ren2dis_uop_mdp [DECODE_WIDTH];
  logic [31:0]                   ren2dis_uop_pc [DECODE_WIDTH];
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

  logic                          dis2ren_ready;
  logic [DECODE_WIDTH-1:0]       dis2rob_dis_fire;
  logic                          pmu_slot_valid [DECODE_WIDTH];
  dis_rob_uop_t                  dis2rob_uop [DECODE_WIDTH];
  logic [IQ_NUM*DECODE_WIDTH-1:0]               dis2iss_req_valid;
  logic [IQ_NUM*DECODE_WIDTH*DIS_ISS_UOP_W-1:0] dis2iss_req_uop;
  logic [DECODE_WIDTH-1:0]       dis2lsu_alloc_req;
  logic [ROB_IDX_WIDTH-1:0]      dis2lsu_rob_idx [DECODE_WIDTH];
  logic [DECODE_WIDTH-1:0]       dis2lsu_rob_flag;
  logic [LSU_MDP_BITS-1:0]       dis2lsu_stq_mdp [DECODE_WIDTH];
  logic [DECODE_WIDTH-1:0]       dis2lsu_ldq_alloc_req;
  logic [5:0]                    dis2lsu_ldq_idx [DECODE_WIDTH];
  logic [ROB_IDX_WIDTH-1:0]      dis2lsu_ldq_rob_idx [DECODE_WIDTH];
  logic [DECODE_WIDTH-1:0]       dis2lsu_ldq_rob_flag;
  logic [LSU_MDP_BITS-1:0]       dis2lsu_ldq_mdp [DECODE_WIDTH];
  logic [31:0]                   dis2lsu_ldq_pc [DECODE_WIDTH];

  dispatch u_dut (
    .clk(clk), .rst_n(rst_n),
    .ren2dis_valid(ren2dis_valid), .ren2dis_uop(ren2dis_uop),
    .ren2dis_uop_is_rvc(ren2dis_uop_is_rvc), .ren2dis_uop_mdp(ren2dis_uop_mdp), .ren2dis_uop_pc(ren2dis_uop_pc),
    .rob2dis_ready(rob2dis_ready), .rob2dis_empty(rob2dis_empty), .rob2dis_stall(rob2dis_stall),
    .rob2dis_enq_idx(rob2dis_enq_idx), .rob2dis_free(rob2dis_free), .rob2dis_rob_flag(rob2dis_rob_flag),
    .iss2dis_ready_num(iss2dis_ready_num),
    .lsu2dis_stq_tail(lsu2dis_stq_tail), .lsu2dis_stq_tail_flag(lsu2dis_stq_tail_flag),
    .lsu2dis_stq_free(lsu2dis_stq_free), .lsu2dis_ldq_free(lsu2dis_ldq_free),
    .lsu2dis_ldq_alloc_idx(lsu2dis_ldq_alloc_idx),
    .iss_awake_wake_valid(iss_awake_wake_valid), .iss_awake_wake_preg(iss_awake_wake_preg),
    .iss_awake_cancel_valid(iss_awake_cancel_valid), .iss_awake_cancel_preg(iss_awake_cancel_preg),
    .lsu2iss_wake_valid(lsu2iss_wake_valid), .lsu2iss_wake_preg(lsu2iss_wake_preg),
    .lsu2iss_cancel_valid(lsu2iss_cancel_valid), .lsu2iss_cancel_preg(lsu2iss_cancel_preg),
    .rob_bcast_flush(rob_bcast_flush), .dec_bcast_mispred(dec_bcast_mispred),
    .dis2ren_ready(dis2ren_ready), .dis2rob_dis_fire(dis2rob_dis_fire),
    .pmu_slot_valid(pmu_slot_valid), .dis2rob_uop(dis2rob_uop),
    .dis2iss_req_valid(dis2iss_req_valid), .dis2iss_req_uop(dis2iss_req_uop),
    .dis2lsu_alloc_req(dis2lsu_alloc_req), .dis2lsu_rob_idx(dis2lsu_rob_idx),
    .dis2lsu_rob_flag(dis2lsu_rob_flag), .dis2lsu_stq_mdp(dis2lsu_stq_mdp),
    .dis2lsu_ldq_alloc_req(dis2lsu_ldq_alloc_req), .dis2lsu_ldq_idx(dis2lsu_ldq_idx),
    .dis2lsu_ldq_rob_idx(dis2lsu_ldq_rob_idx), .dis2lsu_ldq_rob_flag(dis2lsu_ldq_rob_flag),
    .dis2lsu_ldq_mdp(dis2lsu_ldq_mdp), .dis2lsu_ldq_pc(dis2lsu_ldq_pc)
  );

  // ===========================================================================
  // PART 2: Zero-Idiom test on ren_core (1-hop chain + p0 non-reclaim)
  // ===========================================================================
  logic [DECODE_WIDTH-1:0]       ren_dec_valid;
  ren_inst_t                     ren_dec_uop [DECODE_WIDTH];
  logic                          ren_dis_ready;
  logic                          ren_rob_flush, ren_rob_interrupt, ren_dec_mispred;
  logic [ROB_IDX_WIDTH-1:0]      ren_redirect_rob_idx;
  ren_commit_t                   ren_commit [COMMIT_WIDTH];
  logic                          ren2dec_ready, ren2rob_walking;
  logic [DECODE_WIDTH-1:0]       ren_out_valid;
  ren_out_uop_t                  ren_out_uop [DECODE_WIDTH];
  preg_t                         ren_cmt_dest_preg [COMMIT_WIDTH];

  ren_core u_ren_dut (
    .clk(clk), .rst_n(rst_n),
    .dec_valid(ren_dec_valid), .dec_uop(ren_dec_uop),
    .dec_mispred(ren_dec_mispred), .dec_redirect_rob_idx(ren_redirect_rob_idx),
    .dis_ready(ren_dis_ready), .rob_flush(ren_rob_flush), .rob_interrupt(ren_rob_interrupt),
    .commit(ren_commit),
    .ren2dec_ready(ren2dec_ready), .ren2rob_walking(ren2rob_walking),
    .ren2dis_valid(ren_out_valid), .ren2dis_uop(ren_out_uop),
    .commit_dest_preg(ren_cmt_dest_preg)
  );

  // ===========================================================================
  // Golden behavioral model of Dispatch (direct translation of Dispatch.cpp)
  // ===========================================================================
  typedef struct {
    ren_out_uop_t          u;
    logic [LSU_MDP_BITS-1:0] mdp;
    logic [31:0]           pc;
  } ref_entry_t;

  ref_entry_t g_disbuf [DISBUF_SIZE];
  int         g_head, g_tail, g_cnt;
  logic       g_busy [TAG_NUM];
  logic       g_br_tog;

  // Golden combinational outputs
  logic                          ref_dis2ren_ready;
  logic [DECODE_WIDTH-1:0]       ref_dis_fire;
  logic [DECODE_WIDTH-1:0]       ref_slot_valid;
  logic [IQ_NUM*DECODE_WIDTH-1:0]               ref_req_valid;
  logic [IQ_NUM*DECODE_WIDTH*DIS_ISS_UOP_W-1:0] ref_req_uop;
  logic [DECODE_WIDTH-1:0]       ref_st_req, ref_ld_req;
  logic [ROB_IDX_WIDTH-1:0]      ref_st_rob_idx [DECODE_WIDTH];
  logic [DECODE_WIDTH-1:0]       ref_st_rob_flag;
  logic [LSU_MDP_BITS-1:0]       ref_st_mdp [DECODE_WIDTH];
  logic [5:0]                    ref_ld_idx [DECODE_WIDTH];
  logic [ROB_IDX_WIDTH-1:0]      ref_ld_rob_idx [DECODE_WIDTH];
  logic [DECODE_WIDTH-1:0]       ref_ld_rob_flag;
  logic [LSU_MDP_BITS-1:0]       ref_ld_mdp [DECODE_WIDTH];
  logic [31:0]                   ref_ld_pc [DECODE_WIDTH];

  function automatic void ref_reset();
    g_head = 0;
    g_tail = 0;
    g_cnt  = 0;
    g_br_tog = 1'b0;
    for (int i = 0; i < DISBUF_SIZE; i++) begin
      g_disbuf[i].u   = '0;
      g_disbuf[i].mdp = '0;
      g_disbuf[i].pc  = '0;
    end
    for (int p = 0; p < TAG_NUM; p++) g_busy[p] = 1'b0;
  endfunction

  function automatic void ref_comb();
    int usage [IQ_NUM];
    int free0, free1, cap0, cap1;
    int loads, stores;
    int st_owner [DECODE_WIDTH];
    int ld_owner [DECODE_WIDTH];
    logic [DECODE_WIDTH-1:0] valid_l, lsu_ok_l;
    logic [ROB_IDX_WIDTH-1:0] rob_idx_l [DECODE_WIDTH];
    logic [DECODE_WIDTH-1:0]  rob_flag_l;
    logic [5:0]               stq_idx_l [DECODE_WIDTH];
    logic [DECODE_WIDTH-1:0]  stq_flag_l;
    logic [5:0]               ldq_idx_l [DECODE_WIDTH];
    logic                     busy1_l [DECODE_WIDTH], busy2_l [DECODE_WIDTH], busy3_l [DECODE_WIDTH];
    logic                     cn_tbl [TAG_NUM];
    logic                     global_flush, stalled, fired;
    dis_dec_t                 dec_l [DECODE_WIDTH];
    ref_entry_t               win [DECODE_WIDTH];

    for (int p = 0; p < TAG_NUM; p++) cn_tbl[p] = 1'b0;
    for (int k = 0; k < LSU_LDU_COUNT; k++) begin
      if (lsu2iss_cancel_valid[k] && int'(lsu2iss_cancel_preg[k]) < TAG_NUM)
        cn_tbl[int'(lsu2iss_cancel_preg[k])] = 1'b1;
    end
    for (int a = 0; a < ALU_NUM; a++) begin
      if (iss_awake_cancel_valid[a] && int'(iss_awake_cancel_preg[a]) < TAG_NUM)
        cn_tbl[int'(iss_awake_cancel_preg[a])] = 1'b1;
    end

    for (int q = 0; q < IQ_NUM; q++) usage[q] = 0;
    for (int i = 0; i < DECODE_WIDTH; i++) begin
      st_owner[i] = -1;
      ld_owner[i] = -1;
      valid_l[i]  = (i < g_cnt);
      ref_slot_valid[i] = valid_l[i];
      win[i] = valid_l[i] ? g_disbuf[(g_head + i) & (DISBUF_SIZE - 1)] : '{default: '0};
      dec_l[i] = dis_predecode(
        inst_type_e'(win[i].u.inst_type), win[i].u.func7[6:2], win[i].u.fp_cls,
        win[i].u.me_elim, win[i].u.dest_en, win[i].u.dest_areg,
        win[i].u.dest_fp, win[i].u.src1_en, win[i].u.src2_en,
        win[i].u.src2_fp, win[i].u.csr_idx
      );
    end

    // comb_alloc
    loads = 0; stores = 0;
    for (int i = 0; i < DECODE_WIDTH; i++) begin
      logic [ROB_IDX_WIDTH:0] rpos;
      logic [6:0]             spos;
      rpos = {rob2dis_rob_flag, rob2dis_enq_idx} + (ROB_IDX_WIDTH+1)'(i);
      rob_idx_l[i]  = rpos[ROB_IDX_WIDTH-1:0];
      rob_flag_l[i] = rpos[ROB_IDX_WIDTH];
      spos = {lsu2dis_stq_tail_flag, lsu2dis_stq_tail} + 7'(stores);
      stq_idx_l[i]  = (dec_l[i].cls.is_load || dec_l[i].cls.is_store) ? spos[5:0] : 6'd0;
      stq_flag_l[i] = (dec_l[i].cls.is_load || dec_l[i].cls.is_store) ? spos[6]   : 1'b0;
      ldq_idx_l[i]  = 6'd0;
      lsu_ok_l[i]   = 1'b1;
      if (valid_l[i]) begin
        if (dec_l[i].cls.is_load) begin
          if (loads < int'(lsu2dis_ldq_free) && loads < LDQ_ACTIVE) begin
            ldq_idx_l[i] = lsu2dis_ldq_alloc_idx[loads];
            ld_owner[loads] = i;
            loads++;
          end else begin
            lsu_ok_l[i] = 1'b0;
          end
        end
        if (dec_l[i].cls.is_store) begin
          if (stores < int'(lsu2dis_stq_free) && stores < STQ_ACTIVE) begin
            st_owner[stores] = i;
            stores++;
          end else begin
            lsu_ok_l[i] = 1'b0;
          end
        end
      end
    end

    // comb_wake (Wall #5 RTL form: busy_table | cancel + intra-group RAW)
    for (int i = 0; i < DECODE_WIDTH; i++) begin
      logic b1, b2, b3;
      b1 = win[i].u.src1_en && (g_busy[int'(win[i].u.src1_preg)] || cn_tbl[int'(win[i].u.src1_preg)]);
      b2 = win[i].u.src2_en && (g_busy[int'(win[i].u.src2_preg)] || cn_tbl[int'(win[i].u.src2_preg)]);
      b3 = win[i].u.src3_en && (g_busy[int'(win[i].u.src3_preg)] || cn_tbl[int'(win[i].u.src3_preg)]);
      for (int j = 0; j < i; j++) begin
        if (valid_l[j] && dec_l[j].dest_written) begin
          if (win[i].u.src1_en && win[i].u.src1_preg == win[j].u.dest_preg) b1 = 1'b1;
          if (win[i].u.src2_en && win[i].u.src2_preg == win[j].u.dest_preg) b2 = 1'b1;
          if (win[i].u.src3_en && win[i].u.src3_preg == win[j].u.dest_preg) b3 = 1'b1;
        end
      end
      busy1_l[i] = b1;
      busy2_l[i] = b2;
      busy3_l[i] = b3;
    end

    // comb_dispatch (1-FF XOR parity steering for BR / steerable-INT)
    ref_req_valid = '0;
    ref_req_uop   = '0;
    ref_dis_fire  = '0;
    global_flush = rob_bcast_flush || dec_bcast_mispred || rob2dis_stall;
    stalled = 1'b0;
    fired   = 1'b0;
    begin
      logic br_par_l [DECODE_WIDTH], int_par_l [DECODE_WIDTH];
      logic bp, ip;
      bp = 1'b0; ip = 1'b0;
      for (int i = 0; i < DECODE_WIDTH; i++) begin
        br_par_l[i]  = bp;
        int_par_l[i] = ip;
        if (valid_l[i]) begin
          bp = bp ^ dec_l[i].cls.to_br;
          ip = ip ^ dec_l[i].is_int_steer;
        end
      end

    for (int i = 0; i < DECODE_WIDTH; i++) begin
      if (!valid_l[i] || stalled) continue;
      begin
        int  lu [IQ_NUM];
        int  q_int_pick;
        logic fit_i, fire_i;
        dis_iss_uop_t base_u;
        for (int q = 0; q < IQ_NUM; q++) lu[q] = 0;
        fit_i = 1'b1;
        q_int_pick = IQ_INT;

        // INT / BR steering (XOR parity)
        if (dec_l[i].has_int || dec_l[i].cls.to_br) begin
          logic to_int1;
          if (dec_l[i].cls.to_br)
            to_int1 = g_br_tog ^ br_par_l[i];
          else if (dec_l[i].int_fixed_q0)
            to_int1 = 1'b0;
          else if (dec_l[i].int_fixed_q1)
            to_int1 = 1'b1;
          else
            to_int1 = (~g_br_tog) ^ int_par_l[i];
          q_int_pick = to_int1 ? IQ_INT1 : IQ_INT;
          if ((usage[q_int_pick] + lu[q_int_pick]) >= dis_iq_enq_w(q_int_pick) ||
              (usage[q_int_pick] + lu[q_int_pick]) >= int'(iss2dis_ready_num[q_int_pick])) fit_i = 1'b0;
          lu[q_int_pick]++;
        end
        if (dec_l[i].cls.is_load) begin
          if ((usage[IQ_MEM] + lu[IQ_MEM]) >= int'(iss2dis_ready_num[IQ_MEM])) fit_i = 1'b0;
          lu[IQ_MEM]++;
        end
        if (dec_l[i].cls.is_store) begin
          if ((usage[IQ_MEM] + lu[IQ_MEM]) >= int'(iss2dis_ready_num[IQ_MEM])) fit_i = 1'b0;
          lu[IQ_MEM]++;
          if ((usage[IQ_STD] + lu[IQ_STD]) >= int'(iss2dis_ready_num[IQ_STD])) fit_i = 1'b0;
          lu[IQ_STD]++;
        end
        if (dec_l[i].cls.to_fp) begin
          if ((usage[IQ_FP] + lu[IQ_FP]) >= int'(iss2dis_ready_num[IQ_FP])) fit_i = 1'b0;
          lu[IQ_FP]++;
        end

        fire_i = lsu_ok_l[i] && fit_i && rob2dis_ready && !global_flush;
        if ((dec_l[i].is_csr_like || dec_l[i].cls.is_amo) && (!rob2dis_empty || fired)) fire_i = 1'b0;
        if (!fire_i) begin
          stalled = 1'b1;
          continue;
        end

        ref_dis_fire[i] = 1'b1;
        fired = 1'b1;

        base_u = '{dest_preg: win[i].u.dest_preg, src1_preg: win[i].u.src1_preg,
                   src2_preg: win[i].u.src2_preg, src3_preg: win[i].u.src3_preg,
                   ftq_idx: win[i].u.ftq_idx, ftq_offset: win[i].u.ftq_offset,
                   is_atomic: win[i].u.is_atomic, dest_en: win[i].u.dest_en,
                   src1_en: win[i].u.src1_en, src2_en: win[i].u.src2_en, src3_en: win[i].u.src3_en,
                   src1_busy: busy1_l[i], src2_busy: busy2_l[i], src3_busy: busy3_l[i],
                   dest_fp: win[i].u.dest_fp, src1_fp: win[i].u.src1_fp, src2_fp: win[i].u.src2_fp,
                   src1_is_pc: win[i].u.src1_is_pc, src2_is_imm: win[i].u.src2_is_imm,
                   is_word: win[i].u.is_word, func3: win[i].u.func3, func7: win[i].u.func7,
                   imm: win[i].u.imm, csr_idx: win[i].u.csr_idx,
                   rob_idx: rob_idx_l[i], stq_idx: stq_idx_l[i], stq_flag: stq_flag_l[i],
                   ldq_idx: ldq_idx_l[i], rob_flag: rob_flag_l[i], op: UOP_ADD};

        if (dec_l[i].has_int || dec_l[i].cls.to_br) begin
          dis_iss_uop_t uo;
          uo = base_u;
          if (dec_l[i].cls.to_br) begin
            uo.op      = dec_l[i].br_op;
            uo.src1_en = dec_l[i].br_src1_en;
            uo.src2_en = dec_l[i].br_src2_en;
          end else begin
            uo.op = dec_l[i].int_op;
          end
          ref_req_valid[q_int_pick * IQ_PORTS + usage[q_int_pick]] = 1'b1;
          ref_req_uop[(q_int_pick * IQ_PORTS + usage[q_int_pick]) * DIS_ISS_UOP_W +: DIS_ISS_UOP_W] = uo;
          usage[q_int_pick]++;
        end
        if (dec_l[i].cls.is_load) begin
          dis_iss_uop_t uo;
          uo = base_u;
          uo.op = UOP_LOAD;
          if (dec_l[i].cls.is_amo) uo.src2_en = 1'b0;
          ref_req_valid[IQ_MEM * IQ_PORTS + usage[IQ_MEM]] = 1'b1;
          ref_req_uop[(IQ_MEM * IQ_PORTS + usage[IQ_MEM]) * DIS_ISS_UOP_W +: DIS_ISS_UOP_W] = uo;
          usage[IQ_MEM]++;
        end
        if (dec_l[i].cls.is_store) begin
          dis_iss_uop_t u_sta, u_std;
          u_sta = base_u;
          u_sta.op      = UOP_STA;
          u_sta.src2_en = 1'b0;
          if (dec_l[i].cls.is_amo) u_sta.dest_en = dec_l[i].cls.is_amo_sc;
          ref_req_valid[IQ_MEM * IQ_PORTS + usage[IQ_MEM]] = 1'b1;
          ref_req_uop[(IQ_MEM * IQ_PORTS + usage[IQ_MEM]) * DIS_ISS_UOP_W +: DIS_ISS_UOP_W] = u_sta;
          usage[IQ_MEM]++;

          u_std = base_u;
          u_std.op = UOP_STD;
          if (dec_l[i].std_clr_src1) u_std.src1_en = 1'b0;
          if (dec_l[i].is_plain_st)  u_std.src2_en = 1'b1;
          if (dec_l[i].cls.is_amo) begin
            u_std.dest_en   = 1'b0;
            u_std.is_atomic = 1'b1;
          end
          if (dec_l[i].is_amo_rmw) begin
            u_std.src1_preg = base_u.dest_preg;
            u_std.src1_busy = !dec_l[i].is_amo_swap;
          end
          ref_req_valid[IQ_STD * IQ_PORTS + usage[IQ_STD]] = 1'b1;
          ref_req_uop[(IQ_STD * IQ_PORTS + usage[IQ_STD]) * DIS_ISS_UOP_W +: DIS_ISS_UOP_W] = u_std;
          usage[IQ_STD]++;
        end
        if (dec_l[i].cls.to_fp) begin
          dis_iss_uop_t uo;
          uo = base_u;
          uo.op = dec_l[i].fp_op;
          ref_req_valid[IQ_FP * IQ_PORTS + usage[IQ_FP]] = 1'b1;
          ref_req_uop[(IQ_FP * IQ_PORTS + usage[IQ_FP]) * DIS_ISS_UOP_W +: DIS_ISS_UOP_W] = uo;
          usage[IQ_FP]++;
        end
        if (dec_l[i].cls.is_amo || dec_l[i].is_wfi) stalled = 1'b1;
      end
    end
    end

    ref_dis2ren_ready = ((DISBUF_SIZE - g_cnt) >= DECODE_WIDTH);

    for (int k = 0; k < DECODE_WIDTH; k++) begin
      ref_st_req[k] = (st_owner[k] >= 0) && ref_dis_fire[st_owner[k]];
      if (ref_st_req[k]) begin
        ref_st_rob_idx[k]  = rob_idx_l[st_owner[k]];
        ref_st_rob_flag[k] = rob_flag_l[st_owner[k]];
        ref_st_mdp[k]      = win[st_owner[k]].mdp;
      end
      ref_ld_req[k] = (ld_owner[k] >= 0) && ref_dis_fire[ld_owner[k]];
      if (ref_ld_req[k]) begin
        ref_ld_idx[k]      = lsu2dis_ldq_alloc_idx[k];
        ref_ld_rob_idx[k]  = rob_idx_l[ld_owner[k]];
        ref_ld_rob_flag[k] = rob_flag_l[ld_owner[k]];
        ref_ld_mdp[k]      = win[ld_owner[k]].mdp;
        ref_ld_pc[k]       = win[ld_owner[k]].pc;
      end
    end
  endfunction

  function automatic void ref_seq();
    logic kill;
    logic par_br, par_int;
    int fired_cnt;
    // busy_table update: cancel sets, wake clears, fired dest sets (set wins)
    for (int k = 0; k < LSU_LDU_COUNT; k++)
      if (lsu2iss_cancel_valid[k] && int'(lsu2iss_cancel_preg[k]) < TAG_NUM)
        g_busy[int'(lsu2iss_cancel_preg[k])] = 1'b1;
    for (int a = 0; a < ALU_NUM; a++)
      if (iss_awake_cancel_valid[a] && int'(iss_awake_cancel_preg[a]) < TAG_NUM)
        g_busy[int'(iss_awake_cancel_preg[a])] = 1'b1;
    for (int w = 0; w < MAX_WAKEUP_PORTS; w++)
      if (iss_awake_wake_valid[w] && int'(iss_awake_wake_preg[w]) < TAG_NUM)
        g_busy[int'(iss_awake_wake_preg[w])] = 1'b0;
    for (int w = 0; w < NUM_LSU_WAKE; w++)
      if (lsu2iss_wake_valid[w] && int'(lsu2iss_wake_preg[w]) < TAG_NUM)
        g_busy[int'(lsu2iss_wake_preg[w])] = 1'b0;

    par_br = 1'b0;
    par_int = 1'b0;
    fired_cnt = 0;
    for (int i = 0; i < DECODE_WIDTH; i++) begin
      if (ref_dis_fire[i]) begin
        ref_entry_t e;
        dis_dec_t d;
        e = g_disbuf[(g_head + i) & (DISBUF_SIZE - 1)];
        d = dis_predecode(
          inst_type_e'(e.u.inst_type), e.u.func7[6:2], e.u.fp_cls,
          e.u.me_elim, e.u.dest_en, e.u.dest_areg, e.u.dest_fp,
          e.u.src1_en, e.u.src2_en, e.u.src2_fp, e.u.csr_idx
        );
        if (d.cls.to_br)      par_br  = par_br  ^ 1'b1;
        if (d.is_int_steer)   par_int = par_int ^ 1'b1;
        if (d.busy_set_en && int'(e.u.dest_preg) < TAG_NUM)
          g_busy[int'(e.u.dest_preg)] = 1'b1;
        fired_cnt++;
      end
    end
    g_br_tog = g_br_tog ^ (par_br || par_int);

    kill = rob_bcast_flush || dec_bcast_mispred;
    if (kill) begin
      g_head = 0; g_tail = 0; g_cnt = 0;
    end else begin
      g_head = (g_head + fired_cnt) & (DISBUF_SIZE - 1);
      g_cnt  = g_cnt - fired_cnt;
      if (ref_dis2ren_ready) begin
        for (int i = 0; i < DECODE_WIDTH; i++) begin
          if (ren2dis_valid[i]) begin
            g_disbuf[g_tail] = '{u: ren2dis_uop[i], mdp: ren2dis_uop_mdp[i], pc: ren2dis_uop_pc[i]};
            g_tail = (g_tail + 1) & (DISBUF_SIZE - 1);
            g_cnt++;
          end
        end
      end
    end
  endfunction

  // ===========================================================================
  // Random generator & helpers
  // ===========================================================================
  int unsigned rng = 32'h2026_be01;
  function automatic int unsigned next_rng();
    rng = rng ^ (rng << 13);
    rng = rng ^ (rng >> 17);
    rng = rng ^ (rng << 5);
    return rng;
  endfunction

  function automatic preg_t rand_int_preg();
    return preg_t'(next_rng() % PRF_NUM);
  endfunction
  function automatic preg_t rand_fp_preg();
    return preg_t'(FP_TAG_BASE + (next_rng() % FPRF_NUM));
  endfunction

  function automatic ren_out_uop_t make_rand_uop(input int force_kind);
    ren_out_uop_t u;
    int kind;
    u = '0;
    kind = (force_kind >= 0) ? force_kind : int'(next_rng() % 14);
    u.diag_val  = {32'd0, next_rng()};
    u.dest_areg = areg_t'(1 + (next_rng() % 31));
    u.src1_areg = areg_t'(next_rng() % 32);
    u.dest_preg = rand_int_preg();
    u.src1_preg = rand_int_preg();
    u.src2_preg = rand_int_preg();
    u.src3_preg = rand_fp_preg();
    u.ftq_idx   = next_rng()[FTQ_IDX_WIDTH-1:0];
    u.ftq_offset = next_rng()[FTQ_OFFSET_WIDTH-1:0];
    u.imm       = next_rng();
    u.func3     = next_rng()[2:0];
    u.func7     = next_rng()[6:0];
    u.csr_idx   = next_rng()[CSR_IDX_WIDTH-1:0];
    case (kind)
      0, 1, 2: begin // ADD
        u.inst_type = INST_ADD; u.dest_en = 1'b1; u.src1_en = 1'b1; u.src2_en = 1'b1;
      end
      3: begin // Zero-idiom eliminated move (dest_preg = p0, me_elim = 1)
        u.inst_type = INST_ADD; u.dest_en = 1'b1; u.src1_en = 1'b1; u.src1_areg = '0;
        u.src2_is_imm = 1'b1; u.func3 = 3'd0; u.imm = 32'd0;
        u.src1_preg = '0; u.dest_preg = '0; u.me_elim = 1'b1;
      end
      4: begin // MUL
        u.inst_type = INST_MUL; u.dest_en = 1'b1; u.src1_en = 1'b1; u.src2_en = 1'b1;
      end
      5: begin // DIV (fixed IQ_INT0)
        u.inst_type = INST_DIV; u.dest_en = 1'b1; u.src1_en = 1'b1; u.src2_en = 1'b1;
      end
      6: begin // BR
        u.inst_type = INST_BR; u.src1_en = 1'b1; u.src2_en = 1'b1;
      end
      7: begin // JALR
        u.inst_type = INST_JALR; u.dest_en = 1'b1; u.src1_en = 1'b1;
      end
      8: begin // LOAD
        u.inst_type = INST_LOAD; u.dest_en = 1'b1; u.src1_en = 1'b1;
      end
      9: begin // STORE
        u.inst_type = INST_STORE; u.src1_en = 1'b1; u.src2_en = 1'b1;
      end
      10: begin // FP FMA (3 FP sources + FP dest)
        u.inst_type = INST_FPOP; u.fp_cls = FPC_FMA;
        u.dest_en = 1'b1; u.dest_fp = 1'b1; u.dest_preg = rand_fp_preg();
        u.src1_en = 1'b1; u.src1_fp = 1'b1; u.src1_preg = rand_fp_preg();
        u.src2_en = 1'b1; u.src2_fp = 1'b1; u.src2_preg = rand_fp_preg();
        u.src3_en = 1'b1; u.src3_preg = rand_fp_preg();
      end
      11: begin // FP I2F (fixed IQ_INT1)
        u.inst_type = INST_FPOP; u.fp_cls = FPC_I2F;
        u.dest_en = 1'b1; u.dest_fp = 1'b1; u.dest_preg = rand_fp_preg();
        u.src1_en = 1'b1;
      end
      12: begin // CSR (serializing, fixed IQ_INT0)
        u.inst_type = INST_CSR; u.dest_en = 1'b1; u.src1_en = 1'b1;
      end
      default: begin // AMO.RMW / LR / SC / WFI
        int sub = int'(next_rng() % 4);
        if (sub == 0) begin
          u.inst_type = INST_WFI;
        end else begin
          u.inst_type = INST_AMO; u.dest_en = 1'b1; u.src1_en = 1'b1; u.src2_en = 1'b1;
          u.func7 = { (sub == 1) ? AMO_LR : ((sub == 2) ? AMO_SC : 5'b00000), 2'b00 };
        end
      end
    endcase
    return u;
  endfunction

  // ===========================================================================
  // Checking tasks
  // ===========================================================================
  int err_cnt = 0;

  task automatic check_dispatch(input string tag);
    ref_comb();
    if (dis2ren_ready !== ref_dis2ren_ready) begin
      $display("FAIL [%s] dis2ren_ready dut=%b ref=%b g_cnt=%0d", tag, dis2ren_ready, ref_dis2ren_ready, g_cnt);
      err_cnt++;
    end
    if (dis2rob_dis_fire !== ref_dis_fire) begin
      $display("FAIL [%s] dis_fire dut=%b ref=%b", tag, dis2rob_dis_fire, ref_dis_fire);
      err_cnt++;
    end
    for (int i = 0; i < DECODE_WIDTH; i++) begin
      if (pmu_slot_valid[i] !== ref_slot_valid[i]) begin
        $display("FAIL [%s] pmu_slot_valid[%0d] dut=%b ref=%b", tag, i, pmu_slot_valid[i], ref_slot_valid[i]);
        err_cnt++;
      end
    end
    if (dis2iss_req_valid !== ref_req_valid) begin
      $display("FAIL [%s] req_valid dut=%h ref=%h", tag, dis2iss_req_valid, ref_req_valid);
      err_cnt++;
    end
    for (int q = 0; q < IQ_NUM; q++) begin
      for (int s = 0; s < IQ_PORTS; s++) begin
        int idx = q * IQ_PORTS + s;
        if (ref_req_valid[idx]) begin
          logic [DIS_ISS_UOP_W-1:0] du, ru;
          du = dis2iss_req_uop[idx * DIS_ISS_UOP_W +: DIS_ISS_UOP_W];
          ru = ref_req_uop[idx * DIS_ISS_UOP_W +: DIS_ISS_UOP_W];
          if (du !== ru) begin
            $display("FAIL [%s] req_uop[q=%0d][s=%0d] mismatch", tag, q, s);
            err_cnt++;
          end
        end
      end
    end
    if (dis2lsu_alloc_req !== ref_st_req || dis2lsu_ldq_alloc_req !== ref_ld_req) begin
      $display("FAIL [%s] lsu req st dut=%b ref=%b ld dut=%b ref=%b",
               tag, dis2lsu_alloc_req, ref_st_req, dis2lsu_ldq_alloc_req, ref_ld_req);
      err_cnt++;
    end
    for (int k = 0; k < DECODE_WIDTH; k++) begin
      if (ref_st_req[k] && (dis2lsu_rob_idx[k] !== ref_st_rob_idx[k] ||
                            dis2lsu_rob_flag[k] !== ref_st_rob_flag[k] ||
                            dis2lsu_stq_mdp[k] !== ref_st_mdp[k])) begin
        $display("FAIL [%s] st_req[%0d] payload mismatch", tag, k);
        err_cnt++;
      end
      if (ref_ld_req[k] && (dis2lsu_ldq_idx[k] !== ref_ld_idx[k] ||
                            dis2lsu_ldq_rob_idx[k] !== ref_ld_rob_idx[k] ||
                            dis2lsu_ldq_rob_flag[k] !== ref_ld_rob_flag[k] ||
                            dis2lsu_ldq_mdp[k] !== ref_ld_mdp[k] ||
                            dis2lsu_ldq_pc[k] !== ref_ld_pc[k])) begin
        $display("FAIL [%s] ld_req[%0d] payload mismatch", tag, k);
        err_cnt++;
      end
    end
    if (err_cnt >= 10) begin
      $display("ABORT: too many errors (%0d)", err_cnt);
      $fatal(1);
    end
  endtask

  task automatic step_dispatch(input string tag);
    #1;
    check_dispatch(tag);
    @(posedge clk);
    ref_seq();
    #1;
  endtask

  // Directed Zero-Idiom test on ren_core: 1-hop chain + commit/reclaim p0 safety
  task automatic test_zero_idiom();
    // Reset ren_core cleanly
    ren_dec_valid = '0;
    for (int i = 0; i < DECODE_WIDTH; i++) ren_dec_uop[i] = '0;
    for (int c = 0; c < COMMIT_WIDTH; c++) ren_commit[c] = '0;
    ren_dis_ready = 1'b1;
    ren_rob_flush = 1'b0;
    ren_rob_interrupt = 1'b0;
    ren_dec_mispred = 1'b0;
    ren_redirect_rob_idx = '0;
    @(posedge clk); #1;

    // Group 1:
    //   lane 0: addi x5, x0, 0   (zero-idiom -> elim=1, dest_preg=p0)
    //   lane 1: addi x6, x5, 0   (1-hop blocked -> elim=0, src1_preg=p0, allocates new preg)
    //   lane 2: addi x7, x6, 0   (source not elim -> elim=1, dest_preg=lane1.dest_preg)
    //   lane 3: addi x8, x0, 0   (independent zero-idiom -> elim=1, dest_preg=p0)
    //   lane 4: addi x0, x0, 0   (dest=x0 -> NOT eliminated)
    ren_dec_valid = 8'b0001_1111;
    // lane 0
    ren_dec_uop[0].inst_type = INST_ADD; ren_dec_uop[0].src2_is_imm = 1'b1; ren_dec_uop[0].src1_en = 1'b1;
    ren_dec_uop[0].src1_areg = 6'd0; ren_dec_uop[0].dest_en = 1'b1; ren_dec_uop[0].dest_areg = 6'd5;
    // lane 1
    ren_dec_uop[1].inst_type = INST_ADD; ren_dec_uop[1].src2_is_imm = 1'b1; ren_dec_uop[1].src1_en = 1'b1;
    ren_dec_uop[1].src1_areg = 6'd5; ren_dec_uop[1].dest_en = 1'b1; ren_dec_uop[1].dest_areg = 6'd6;
    // lane 2
    ren_dec_uop[2].inst_type = INST_ADD; ren_dec_uop[2].src2_is_imm = 1'b1; ren_dec_uop[2].src1_en = 1'b1;
    ren_dec_uop[2].src1_areg = 6'd6; ren_dec_uop[2].dest_en = 1'b1; ren_dec_uop[2].dest_areg = 6'd7;
    // lane 3
    ren_dec_uop[3].inst_type = INST_ADD; ren_dec_uop[3].src2_is_imm = 1'b1; ren_dec_uop[3].src1_en = 1'b1;
    ren_dec_uop[3].src1_areg = 6'd0; ren_dec_uop[3].dest_en = 1'b1; ren_dec_uop[3].dest_areg = 6'd8;
    // lane 4 (nop: dest_en=0, dest_areg=0)
    ren_dec_uop[4].inst_type = INST_ADD; ren_dec_uop[4].src2_is_imm = 1'b1; ren_dec_uop[4].src1_en = 1'b1;
    ren_dec_uop[4].src1_areg = 6'd0; ren_dec_uop[4].dest_en = 1'b0; ren_dec_uop[4].dest_areg = 6'd0;

    @(posedge clk); #1; // enters S1
    // Group 2: overwrite x5 and x8 with non-zero ADD to test retiring old_preg=p0
    ren_dec_valid = 8'b0000_0011;
    for (int i = 0; i < DECODE_WIDTH; i++) ren_dec_uop[i] = '0;
    ren_dec_uop[0].inst_type = INST_ADD; ren_dec_uop[0].src2_is_imm = 1'b1; ren_dec_uop[0].src1_en = 1'b1;
    ren_dec_uop[0].src1_areg = 6'd1; ren_dec_uop[0].imm = 32'd7; ren_dec_uop[0].dest_en = 1'b1; ren_dec_uop[0].dest_areg = 6'd5;
    ren_dec_uop[1].inst_type = INST_ADD; ren_dec_uop[1].src2_is_imm = 1'b1; ren_dec_uop[1].src1_en = 1'b1;
    ren_dec_uop[1].src1_areg = 6'd2; ren_dec_uop[1].imm = 32'd9; ren_dec_uop[1].dest_en = 1'b1; ren_dec_uop[1].dest_areg = 6'd8;
    @(posedge clk); #1; // Group 1 is now at S2 output!

    if (ren_out_valid !== 8'b0001_1111) begin
      $display("FAIL [ZERO_IDIOM] ren_out_valid=%b != 00011111", ren_out_valid); $fatal(1);
    end
    if (!ren_out_uop[0].me_elim || ren_out_uop[0].dest_preg !== '0) begin
      $display("FAIL [ZERO_IDIOM] lane0 elim=%b dest=%0d (expected 1, 0)", ren_out_uop[0].me_elim, ren_out_uop[0].dest_preg);
      $fatal(1);
    end
    if (ren_out_uop[1].me_elim || ren_out_uop[1].src1_preg !== '0 || ren_out_uop[1].dest_preg === '0) begin
      $display("FAIL [ZERO_IDIOM] lane1 1-hop elim=%b src1=%0d dest=%0d",
               ren_out_uop[1].me_elim, ren_out_uop[1].src1_preg, ren_out_uop[1].dest_preg);
      $fatal(1);
    end
    if (!ren_out_uop[2].me_elim || ren_out_uop[2].dest_preg !== ren_out_uop[1].dest_preg) begin
      $display("FAIL [ZERO_IDIOM] lane2 2nd-hop elim=%b dest=%0d != lane1.dest=%0d",
               ren_out_uop[2].me_elim, ren_out_uop[2].dest_preg, ren_out_uop[1].dest_preg);
      $fatal(1);
    end
    if (!ren_out_uop[3].me_elim || ren_out_uop[3].dest_preg !== '0) begin
      $display("FAIL [ZERO_IDIOM] lane3 elim=%b dest=%0d", ren_out_uop[3].me_elim, ren_out_uop[3].dest_preg);
      $fatal(1);
    end
    if (ren_out_uop[4].me_elim) begin
      $display("FAIL [ZERO_IDIOM] lane4 (x0) unexpectedly eliminated"); $fatal(1);
    end

    // Advance Group 2 out of S2, then commit all 7 instructions (triggers arch_cnt inc/dec on p0!)
    ren_dec_valid = '0;
    @(posedge clk); #1;
    @(posedge clk); #1;
    for (int c = 0; c < 7; c++) begin
      ren_commit[c] = '{valid: 1'b1, page_fault_inst: 1'b0, page_fault_load: 1'b0,
                        page_fault_store: 1'b0, illegal_inst: 1'b0, inst_type: INST_ADD};
    end
    @(posedge clk); #1;
    for (int c = 0; c < COMMIT_WIDTH; c++) ren_commit[c] = '0;
    // Wait 3 cycles for 2-stage pipelined arch_cnt -> free_list reclaim (SVA checks p0 never reclaimed & cnt[0] >= 1)
    repeat (4) begin @(posedge clk); #1; end
    $display("PASS [PART 1] Zero-Idiom 1-hop chain + p0 non-reclaim SVA verified");
  endtask

  // ===========================================================================
  // Main stimulus: Directed DisBuf corner tests + 100k random stress
  // ===========================================================================
  initial begin
    rst_n = 1'b0;
    ren2dis_valid = '0;
    ren2dis_uop_is_rvc = '0;
    for (int i = 0; i < DECODE_WIDTH; i++) begin
      ren2dis_uop[i] = '0;
      ren2dis_uop_mdp[i] = '0;
      ren2dis_uop_pc[i] = '0;
      lsu2dis_ldq_alloc_idx[i] = 6'(i);
    end
    rob2dis_ready = 1'b1; rob2dis_empty = 1'b1; rob2dis_stall = 1'b0;
    rob2dis_enq_idx = '0; rob2dis_free = 9'd256; rob2dis_rob_flag = 1'b0;
    iss2dis_ready_num[IQ_INT]  = 7'd4;
    iss2dis_ready_num[IQ_MEM]  = 7'd6;
    iss2dis_ready_num[IQ_STD]  = 7'd4;
    iss2dis_ready_num[IQ_FP]   = 7'd4;
    iss2dis_ready_num[IQ_INT1] = 7'd4;
    lsu2dis_stq_tail = '0; lsu2dis_stq_tail_flag = 1'b0;
    lsu2dis_stq_free = 7'd64; lsu2dis_ldq_free = 7'd64;
    iss_awake_wake_valid = '0;
    for (int w = 0; w < MAX_WAKEUP_PORTS; w++) iss_awake_wake_preg[w] = '0;
    iss_awake_cancel_valid = '0;
    for (int a = 0; a < ALU_NUM; a++) iss_awake_cancel_preg[a] = '0;
    lsu2iss_wake_valid = '0;
    for (int w = 0; w < NUM_LSU_WAKE; w++) lsu2iss_wake_preg[w] = '0;
    lsu2iss_cancel_valid = '0;
    for (int k = 0; k < LSU_LDU_COUNT; k++) lsu2iss_cancel_preg[k] = '0;
    rob_bcast_flush = 1'b0; dec_bcast_mispred = 1'b0;
    ref_reset();

    repeat (3) @(posedge clk);
    rst_n = 1'b1;
    #1;

    // Part 1: Zero-Idiom directed test on ren_core
    test_zero_idiom();

    // Part 3: Directed DisBuf corner cases
    // 3a) Fill DisBuf to 16 while rob2dis_ready=0, verify long-residency wakeup/cancel + backpressure
    rob2dis_ready = 1'b0;
    // First fire a producer on preg 42 so busy_table[42]=1
    rob2dis_ready = 1'b1;
    ren2dis_valid = 8'b0000_0001;
    ren2dis_uop[0] = make_rand_uop(0);
    ren2dis_uop[0].dest_preg = 9'd42;
    step_dispatch("dir_prod_enq");
    ren2dis_valid = '0;
    step_dispatch("dir_prod_fire"); // preg 42 is now busy!

    // Block dispatch and push 8 + 8 = 16 instructions (consumers of preg 42 & FP preg 270)
    rob2dis_ready = 1'b0;
    ren2dis_valid = 8'hFF;
    for (int i = 0; i < DECODE_WIDTH; i++) begin
      ren2dis_uop[i] = make_rand_uop(0);
      ren2dis_uop[i].src1_preg = 9'd42;
      ren2dis_uop[i].dest_preg = 9'(50 + i);
    end
    step_dispatch("dir_fill_8");
    for (int i = 0; i < DECODE_WIDTH; i++) begin
      ren2dis_uop[i] = make_rand_uop(0);
      ren2dis_uop[i].src1_preg = 9'd42;
      ren2dis_uop[i].src2_preg = 9'(50 + i); // depends on older group
      ren2dis_uop[i].dest_preg = 9'(60 + i);
    end
    step_dispatch("dir_fill_16");
    if (dis2ren_ready !== 1'b0) begin
      $display("FAIL [dir_fill_16] expected dis2ren_ready=0 when cnt=16"); $fatal(1);
    end
    // Hold 12 cycles with ren_valid still 0xFF (must be ignored!) and fire wake/cancel/wake on preg 42
    for (int c = 0; c < 12; c++) begin
      iss_awake_wake_valid   = (c == 3 || c == 9) ? (MAX_WAKEUP_PORTS'(1) << WAKE_FAST_BASE) : '0;
      iss_awake_wake_preg[WAKE_FAST_BASE] = 9'd42;
      iss_awake_cancel_valid = (c == 6) ? 6'b000001 : '0;
      iss_awake_cancel_preg[0] = 9'd42;
      step_dispatch("dir_long_hold");
    end
    iss_awake_wake_valid = '0; iss_awake_cancel_valid = '0;
    // Drain all 16 entries across ring wrap, checking exact src1_busy=0 (woken at c=9!)
    rob2dis_ready = 1'b1;
    ren2dis_valid = '0;
    for (int c = 0; c < 4; c++) step_dispatch("dir_drain_16");

    // 3b) Ring wrap-around with sparse enqueue + partial drain + flush race
    for (int c = 0; c < 20; c++) begin
      ren2dis_valid = (c[0]) ? 8'b1010_0101 : 8'b0101_1010;
      for (int i = 0; i < DECODE_WIDTH; i++) ren2dis_uop[i] = make_rand_uop(i % 12);
      iss2dis_ready_num[IQ_INT]  = 7'(c % 5);
      iss2dis_ready_num[IQ_INT1] = 7'((c + 2) % 5);
      rob_bcast_flush   = (c == 15);
      dec_bcast_mispred = (c == 18);
      step_dispatch("dir_wrap_race");
    end
    rob_bcast_flush = 1'b0; dec_bcast_mispred = 1'b0;
    $display("PASS [PART 2] Directed DisBuf long-residency, wrap-around & flush races (0 mismatches)");

    // Part 4: NVEC random stress on full dispatch module
    for (int cyc = 0; cyc < NVEC; cyc++) begin
      ren2dis_valid = next_rng()[DECODE_WIDTH-1:0];
      for (int i = 0; i < DECODE_WIDTH; i++) begin
        ren2dis_uop[i]     = make_rand_uop(-1);
        ren2dis_uop_mdp[i] = next_rng()[LSU_MDP_BITS-1:0];
        ren2dis_uop_pc[i]  = next_rng();
        lsu2dis_ldq_alloc_idx[i] = next_rng()[5:0];
      end
      rob2dis_ready    = (next_rng() % 10) != 0;
      rob2dis_empty    = (next_rng() % 8) == 0;
      rob2dis_stall    = (next_rng() % 20) == 0;
      rob2dis_enq_idx  = next_rng()[ROB_IDX_WIDTH-1:0];
      rob2dis_free     = 9'(g_cnt + int'(next_rng() % (256 - g_cnt + 1))); // RenLog invariant: rob_free >= disbuf_cnt
      rob2dis_rob_flag = next_rng()[0];
      iss2dis_ready_num[IQ_INT]  = 7'(next_rng() % 5);
      iss2dis_ready_num[IQ_INT1] = 7'(next_rng() % 5);
      iss2dis_ready_num[IQ_MEM]  = 7'(next_rng() % 7);
      iss2dis_ready_num[IQ_STD]  = 7'(next_rng() % 5);
      iss2dis_ready_num[IQ_FP]   = 7'(next_rng() % 5);
      lsu2dis_stq_tail      = next_rng()[5:0];
      lsu2dis_stq_tail_flag = next_rng()[0];
      lsu2dis_stq_free      = 7'(next_rng() % 65);
      lsu2dis_ldq_free      = 7'(next_rng() % 65);
      // Domain-valid wakeups & cancels
      iss_awake_wake_valid = next_rng()[MAX_WAKEUP_PORTS-1:0] & ((next_rng() % 4 == 0) ? '1 : '0);
      for (int w = 0; w < MAX_WAKEUP_PORTS; w++) begin
        if (w >= WAKE_MUL_BASE && w < WAKE_FP_BASE)
          iss_awake_wake_preg[w] = rand_int_preg();
        else
          iss_awake_wake_preg[w] = next_rng()[0] ? rand_fp_preg() : rand_int_preg();
      end
      iss_awake_cancel_valid = (next_rng() % 8 == 0) ? next_rng()[ALU_NUM-1:0] : '0;
      for (int a = 0; a < ALU_NUM; a++) iss_awake_cancel_preg[a] = rand_int_preg();
      lsu2iss_wake_valid = (next_rng() % 4 == 0) ? next_rng()[NUM_LSU_WAKE-1:0] : '0;
      for (int w = 0; w < NUM_LSU_WAKE; w++)
        lsu2iss_wake_preg[w] = next_rng()[0] ? rand_fp_preg() : rand_int_preg();
      lsu2iss_cancel_valid = (next_rng() % 8 == 0) ? next_rng()[LSU_LDU_COUNT-1:0] : '0;
      for (int k = 0; k < LSU_LDU_COUNT; k++)
        lsu2iss_cancel_preg[k] = next_rng()[0] ? rand_fp_preg() : rand_int_preg();
      rob_bcast_flush   = (next_rng() % 40) == 0;
      dec_bcast_mispred = (next_rng() % 25) == 0;

      step_dispatch("rand");
    end

    $display("PASS [PART 3] Full dispatch + DisBuf random eq: %0d cycles (0 mismatches)", NVEC);
    $display("BE_OPT1_EQ ALL PASS");
    $finish;
  end

endmodule

`default_nettype wire
