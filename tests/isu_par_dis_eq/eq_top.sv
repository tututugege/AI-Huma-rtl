`default_nettype none

// Production-RTL equivalence test for dispatch_core (with dispatch_disbuf, dispatch_lsu_alloc,
// dispatch_fire_ctl, dispatch_iq_alloc, dispatch_iq_req, dispatch_lsu_req, dispatch_decompose,
// dispatch_src_busy, dispatch_busy_table) vs an independent sequential behavioral reference
// mirroring trace-model Dispatch.cpp (comb_alloc + comb_dispatch + seq).
module eq_top;
  import ttg_cfg_pkg::*;
  import dis_pkg::*;

  localparam int NVEC = `ifdef EQ_NVEC `EQ_NVEC `else 200000 `endif;

  logic clk = 1'b0;
  logic rst_n = 1'b0;

  // DUT inputs
  logic [NUM_SLOTS-1:0]          ren_valid;
  dis_inst_t                     ren_inst [NUM_SLOTS];
  logic                          rob_ready;
  logic                          rob_empty;
  logic                          rob_stall;
  logic [ROB_IDX_WIDTH-1:0]      rob_enq_idx;
  logic [ROB_IDX_WIDTH:0]        rob_free;
  logic                          rob_enq_flag;
  logic [IQ_READY_NUM_WIDTH-1:0] ready_num [IQ_NUM];
  logic [STQ_IDX_WIDTH-1:0]      stq_tail;
  logic                          stq_tail_flag;
  logic [STQ_FREE_W-1:0]         stq_free;
  logic [LDQ_FREE_W-1:0]         ldq_free;
  logic [LDQ_IDX_WIDTH-1:0]      ldq_alloc_idx [LDQ_ACTIVE];
  logic [PRF_NUM-1:0]            cancel_int;
  logic [FPRF_NUM-1:0]           cancel_fp;
  logic [NUM_WAKE-1:0]           wk_int_valid;
  logic [INT_IDX_W-1:0]          wk_int_preg [NUM_WAKE];
  logic [NUM_WAKE_FP-1:0]        wk_fp_valid;
  logic [FP_IDX_W-1:0]           wk_fp_preg  [NUM_WAKE_FP];
  logic                          rob_flush;
  logic                          dec_mispred;

  // DUT outputs
  logic                                             dut_dis2ren_ready;
  logic [NUM_SLOTS-1:0]                             dut_dis_fire;
  logic [NUM_SLOTS-1:0]                             dut_slot_valid;
  dis_inst_t                                        dut_rob_inst [NUM_SLOTS];
  dis_res_t                                         dut_rob_res  [NUM_SLOTS];
  logic [CPLT_MASK_W-1:0]                           dut_rob_expect_mask [NUM_SLOTS];
  logic [IQ_NUM*IQ_PORTS-1:0]                       dut_req_valid;
  logic [IQ_NUM*IQ_PORTS*DIS_ISS_UOP_W-1:0]         dut_req_uop;
  logic [STQ_PORTS-1:0]                             dut_st_req;
  logic [ROB_IDX_WIDTH-1:0]                         dut_st_rob_idx [STQ_PORTS];
  logic [STQ_PORTS-1:0]                             dut_st_rob_flag;
  logic [LSU_MDP_BITS-1:0]                          dut_st_mdp [STQ_PORTS];
  logic [LDQ_PORTS-1:0]                             dut_ld_req;
  logic [LDQ_IDX_WIDTH-1:0]                         dut_ld_idx [LDQ_PORTS];
  logic [ROB_IDX_WIDTH-1:0]                         dut_ld_rob_idx [LDQ_PORTS];
  logic [LDQ_PORTS-1:0]                             dut_ld_rob_flag;
  logic [LSU_MDP_BITS-1:0]                          dut_ld_mdp [LDQ_PORTS];
  logic [31:0]                                      dut_ld_pc  [LDQ_PORTS];

  dispatch_core u_dut (
    .clk(clk), .rst_n(rst_n),
    .ren_valid(ren_valid), .ren_inst(ren_inst), .dis2ren_ready(dut_dis2ren_ready),
    .rob_ready(rob_ready), .rob_empty(rob_empty), .rob_stall(rob_stall),
    .rob_enq_idx(rob_enq_idx), .rob_free(rob_free), .rob_enq_flag(rob_enq_flag),
    .dis_fire(dut_dis_fire), .slot_valid(dut_slot_valid),
    .rob_inst(dut_rob_inst), .rob_res(dut_rob_res), .rob_expect_mask(dut_rob_expect_mask),
    .ready_num(ready_num), .req_valid(dut_req_valid), .req_uop(dut_req_uop),
    .stq_tail(stq_tail), .stq_tail_flag(stq_tail_flag),
    .stq_free(stq_free), .ldq_free(ldq_free), .ldq_alloc_idx(ldq_alloc_idx),
    .st_req(dut_st_req), .st_rob_idx(dut_st_rob_idx), .st_rob_flag(dut_st_rob_flag), .st_mdp(dut_st_mdp),
    .ld_req(dut_ld_req), .ld_idx(dut_ld_idx), .ld_rob_idx(dut_ld_rob_idx),
    .ld_rob_flag(dut_ld_rob_flag), .ld_mdp(dut_ld_mdp), .ld_pc(dut_ld_pc),
    .cancel_int(cancel_int), .cancel_fp(cancel_fp),
    .wk_int_valid(wk_int_valid), .wk_int_preg(wk_int_preg),
    .wk_fp_valid(wk_fp_valid), .wk_fp_preg(wk_fp_preg),
    .rob_flush(rob_flush), .dec_mispred(dec_mispred)
  );

  // ---- Independent Golden Behavioral Reference State (mirroring Dispatch.cpp) ----
  dis_inst_t ref_buf [DISBUF_SIZE];
  int        ref_head, ref_tail, ref_cnt;
  logic      ref_br_tog, ref_ld_tog;

  // Reference combinational outputs computed per cycle
  logic                                     ref_dis2ren_ready;
  logic [NUM_SLOTS-1:0]                     ref_dis_fire;
  logic [IQ_NUM*IQ_PORTS-1:0]               ref_req_valid;
  dis_iss_uop_t                             ref_req_uop [IQ_NUM * IQ_PORTS];
  logic [STQ_PORTS-1:0]                     ref_st_req;
  logic [ROB_IDX_WIDTH-1:0]                 ref_st_rob_idx [STQ_PORTS];
  logic [STQ_PORTS-1:0]                     ref_st_rob_flag;
  logic [LDQ_PORTS-1:0]                     ref_ld_req;
  logic [LDQ_IDX_WIDTH-1:0]                 ref_ld_idx [LDQ_PORTS];
  logic [ROB_IDX_WIDTH-1:0]                 ref_ld_rob_idx [LDQ_PORTS];
  logic [LDQ_PORTS-1:0]                     ref_ld_rob_flag;

  // Deterministic PRNG
  logic [63:0] rng = 64'h9e37_79b9_7f4a_7c15;
  function automatic logic [31:0] next_rand();
    rng = rng ^ (rng << 13);
    rng = rng ^ (rng >> 7);
    rng = rng ^ (rng << 17);
    return rng[31:0];
  endfunction

  function automatic dis_inst_t make_rand_inst(input int mode);
    dis_inst_t  inst;
    logic [31:0] r0, r1, r2;
    inst_type_e itype;
    logic [4:0] amo_op;
    logic [2:0] fp_cls;
    logic       me_elim, dest_en, dest_fp, s1_en, s2_en, s2_fp, s3_en, is_atom;
    logic [AREG_IDX_WIDTH-1:0] d_areg;
    logic [PRF_IDX_WIDTH-1:0]  d_preg, s1_preg, s2_preg, s3_preg;
    logic [CSR_IDX_WIDTH-1:0]  csr_idx;

    r0 = next_rand();
    r1 = next_rand();
    r2 = next_rand();
    inst = '0;

    amo_op  = 5'd0;
    fp_cls  = FPC_NONE;
    me_elim = 1'b0;
    dest_en = 1'b1;
    dest_fp = 1'b0;
    s1_en   = 1'b1;
    s2_en   = 1'b0;
    s2_fp   = 1'b0;
    s3_en   = 1'b0;
    is_atom = 1'b0;
    csr_idx = 12'h300;

    // Stress-weighted instruction selection by mode
    if (mode == 0) begin
      // Heavy load burst (hits LDQ_ACTIVE=6 cap & LD0/LD1 balancing)
      itype = (r0[3:0] < 4'd13) ? INST_LOAD : INST_STORE;
    end else if (mode == 1) begin
      // Heavy store burst (hits STQ_ACTIVE=4 cap)
      itype = (r0[3:0] < 4'd12) ? INST_STORE : INST_LOAD;
    end else if (mode == 2) begin
      // Mixed memory + AMO (LR / SC / RMW SWAP / RMW ADD)
      case (r0[3:0])
        4'd0, 4'd1, 4'd2, 4'd3, 4'd4: itype = INST_LOAD;
        4'd5, 4'd6, 4'd7, 4'd8:       itype = INST_STORE;
        4'd9, 4'd10: begin
          itype   = INST_AMO;
          is_atom = 1'b1;
          case (r1[1:0])
            2'd0: amo_op = AMO_LR;
            2'd1: amo_op = AMO_SC;
            2'd2: amo_op = AMO_SWAP;
            default: amo_op = 5'd0; // AMOADD (RMW)
          endcase
        end
        4'd11: itype = INST_BR;
        4'd12: itype = INST_ADD;
        4'd13: itype = INST_CSR;
        4'd14: itype = INST_WFI;
        default: itype = INST_FPOP;
      endcase
    end else begin
      // Full general mix
      case (r0[4:0] % 5'd16)
        5'd0, 5'd1, 5'd2: itype = INST_LOAD;
        5'd3, 5'd4:       itype = INST_STORE;
        5'd5, 5'd6:       itype = INST_ADD;
        5'd7:             itype = INST_BR;
        5'd8:             itype = INST_JAL;
        5'd9:             itype = INST_MUL;
        5'd10:            itype = INST_DIV;
        5'd11:            itype = INST_FPOP;
        5'd12: begin
          itype = INST_AMO;
          is_atom = 1'b1;
          amo_op = (r1[1:0] == 2'd0) ? AMO_LR : (r1[1:0] == 2'd1) ? AMO_SC :
                   (r1[1:0] == 2'd2) ? AMO_SWAP : 5'd0;
        end
        5'd13:            itype = INST_CSR;
        5'd14:            itype = INST_WFI;
        default:          itype = INST_NOP;
      endcase
    end

    case (itype)
      INST_LOAD:  begin dest_en = 1'b1; s1_en = 1'b1; s2_en = 1'b0; end
      INST_STORE: begin dest_en = 1'b0; s1_en = 1'b1; s2_en = 1'b1; s2_fp = r1[4]; end
      INST_AMO: begin
        s1_en = 1'b1;
        s2_en = (amo_op != AMO_LR);
        dest_en = 1'b1;
      end
      INST_BR:    begin dest_en = 1'b0; s1_en = 1'b1; s2_en = 1'b1; end
      INST_JAL:   begin dest_en = 1'b1; s1_en = 1'b0; s2_en = 1'b0; end
      INST_FPOP: begin
        case (r1[3:2])
          2'd0:    fp_cls = FPC_FMA;
          2'd1:    fp_cls = FPC_FDIV;
          2'd2:    fp_cls = FPC_MISC;
          default: fp_cls = FPC_I2F;
        endcase
        dest_fp = (fp_cls == FPC_FMA) || (fp_cls == FPC_FDIV) || (fp_cls == FPC_I2F) ||
                  ((fp_cls == FPC_MISC) && r1[5]);
        dest_en = 1'b1;
        s1_en   = 1'b1;
        s2_en   = (fp_cls != FPC_I2F);
        s2_fp   = (fp_cls != FPC_I2F);
        s3_en   = (fp_cls == FPC_FMA) && r1[6];
      end
      INST_CSR:   begin dest_en = 1'b1; s1_en = 1'b1; s2_en = 1'b0; end
      INST_WFI:   begin dest_en = 1'b0; s1_en = 1'b0; s2_en = 1'b0; end
      INST_NOP:   begin dest_en = 1'b0; s1_en = 1'b0; s2_en = 1'b0; end
      default:    begin dest_en = 1'b1; s1_en = 1'b1; s2_en = r1[7]; end
    endcase

    d_areg  = dest_en ? (AREG_IDX_WIDTH'(1 + (int'(r2[4:0]) % 31))) : '0;
    d_preg  = dest_en ? (dest_fp ? PRF_IDX_WIDTH'(FP_TAG_BASE + (int'(r2[11:5]) % FPRF_NUM))
                                 : PRF_IDX_WIDTH'(1 + (int'(r2[12:5]) % (PRF_NUM - 1)))) : '0;
    s1_preg = (itype == INST_FPOP && fp_cls != FPC_I2F)
              ? PRF_IDX_WIDTH'(FP_TAG_BASE + (int'(r1[14:8]) % FPRF_NUM))
              : PRF_IDX_WIDTH'(1 + (int'(r1[15:8]) % (PRF_NUM - 1)));
    s2_preg = s2_fp ? PRF_IDX_WIDTH'(FP_TAG_BASE + (int'(r1[22:16]) % FPRF_NUM))
                    : PRF_IDX_WIDTH'(1 + (int'(r1[23:16]) % (PRF_NUM - 1)));
    s3_preg = s3_en ? PRF_IDX_WIDTH'(FP_TAG_BASE + (int'(r2[20:14]) % FPRF_NUM)) : '0;

    inst.itype     = itype;
    inst.dest_areg = d_areg;
    inst.dest_preg = d_preg;
    inst.src1_preg = s1_preg;
    inst.src2_preg = s2_preg;
    inst.src3_preg = s3_preg;
    inst.dest_en   = dest_en;
    inst.dest_fp   = dest_fp;
    inst.src1_en   = s1_en;
    inst.src1_fp   = (itype == INST_FPOP && fp_cls != FPC_I2F);
    inst.src2_en   = s2_en;
    inst.src2_fp   = s2_fp;
    inst.src3_en   = s3_en;
    inst.is_atomic = is_atom;
    inst.func7     = {amo_op, 2'b00};
    inst.csr_idx   = csr_idx;
    inst.mdp       = LSU_MDP_BITS'(r2[30:22]);
    inst.pc        = {r2[31:2], 2'b00};
    inst.dec       = dis_predecode(itype, amo_op, fp_cls, me_elim, dest_en, d_areg,
                                   dest_fp, s1_en, s2_en, s2_fp, csr_idx);
    return inst;
  endfunction

  // ---- Golden Sequential Evaluation (Dispatch.cpp comb_alloc + comb_dispatch) ----
  function automatic void eval_golden();
    dis_inst_t win [NUM_SLOTS];
    logic [NUM_SLOTS-1:0] win_v, lsu_v;
    int loads, stores;
    int ldq_owner [LDQ_PORTS];
    int stq_owner [STQ_PORTS];
    logic [STQ_IDX_WIDTH-1:0] stq_ix [NUM_SLOTS];
    logic                     stq_fl [NUM_SLOTS];
    logic [LDQ_IDX_WIDTH-1:0] ldq_ix [NUM_SLOTS];
    logic [ROB_IDX_WIDTH-1:0] rob_ix [NUM_SLOTS];
    logic                     rob_fl [NUM_SLOTS];

    int rdy_ld0, rdy_ld1, rdy_sta, ld_gap, ld_gap_c;
    bit ld1_more, ld0_more;
    bit bp, ip, stalled, fired, gflush;
    int lr;
    int usage [IQ_NUM];
    int i, k;

    ref_dis2ren_ready = ((DISBUF_SIZE - ref_cnt) >= NUM_SLOTS);
    for (i = 0; i < NUM_SLOTS; i++) begin
      win_v[i] = (i < ref_cnt);
      win[i]   = win_v[i] ? ref_buf[(ref_head + i) & (DISBUF_SIZE - 1)] : '0;
    end

    // Step 1: comb_alloc (sequential in program order, matching Dispatch::comb_alloc)
    loads  = 0;
    stores = 0;
    for (k = 0; k < LDQ_PORTS; k++) ldq_owner[k] = -1;
    for (k = 0; k < STQ_PORTS; k++) stq_owner[k] = -1;

    for (i = 0; i < NUM_SLOTS; i++) begin
      logic [ROB_IDX_WIDTH:0] rpos;
      logic [STQ_POS_W-1:0]   spos;
      lsu_v[i]  = win_v[i];
      stq_ix[i] = '0;
      stq_fl[i] = 1'b0;
      ldq_ix[i] = '0;
      rpos      = {rob_enq_flag, rob_enq_idx} + (ROB_IDX_WIDTH + 1)'(i);
      rob_ix[i] = rpos[ROB_IDX_WIDTH-1:0];
      rob_fl[i] = rpos[ROB_IDX_WIDTH];
      if (!win_v[i]) continue;

      if (win[i].dec.cls.is_load) begin
        spos      = {stq_tail_flag, stq_tail} + STQ_POS_W'(stores);
        stq_ix[i] = spos[STQ_IDX_WIDTH-1:0];
        stq_fl[i] = spos[STQ_IDX_WIDTH];
        if (loads < int'(ldq_free) && loads < LDQ_ACTIVE) begin
          ldq_ix[i]        = ldq_alloc_idx[loads];
          ldq_owner[loads] = i;
          loads++;
        end else begin
          lsu_v[i] = 1'b0;
        end
      end
      if (win[i].dec.cls.is_store) begin
        if (stores < int'(stq_free) && stores < STQ_ACTIVE) begin
          spos              = {stq_tail_flag, stq_tail} + STQ_POS_W'(stores);
          stq_ix[i]         = spos[STQ_IDX_WIDTH-1:0];
          stq_fl[i]         = spos[STQ_IDX_WIDTH];
          stq_owner[stores] = i;
          stores++;
        end else begin
          lsu_v[i] = 1'b0;
        end
      end
    end

    // Step 2: comb_dispatch (sequential in lane order, matching Dispatch::comb_dispatch)
    ref_dis_fire  = '0;
    ref_req_valid = '0;
    for (k = 0; k < IQ_NUM * IQ_PORTS; k++) ref_req_uop[k] = '0;
    for (k = 0; k < IQ_NUM; k++) usage[k] = 0;

    gflush   = rob_flush || dec_mispred || rob_stall;
    rdy_ld0  = int'(ready_num[IQ_LD0][IQ_LD_READY_NUM_WIDTH-1:0]);
    rdy_ld1  = int'(ready_num[IQ_LD1][IQ_LD_READY_NUM_WIDTH-1:0]);
    rdy_sta  = int'(ready_num[IQ_STA]);
    ld1_more = (rdy_ld1 > rdy_ld0);
    ld0_more = (rdy_ld0 > rdy_ld1);
    ld_gap   = ld1_more ? (rdy_ld1 - rdy_ld0) : (rdy_ld0 - rdy_ld1);
    ld_gap_c = (ld_gap > IQ_LD_ENQ_WIDTH) ? IQ_LD_ENQ_WIDTH : ld_gap;

    bp      = 1'b0;
    ip      = 1'b0;
    lr      = 0;
    stalled = 1'b0;
    fired   = 1'b0;

    for (i = 0; i < NUM_SLOTS; i++) begin
      bit my_bp, my_ip, fit_i, fire_i;
      int my_lr, n_uops;
      int u_iqs [3];
      uop_op_e u_ops [3];
      bit u_s1 [3], u_s2 [3], u_dst [3], u_atm [3];
      int lane_use [IQ_NUM];

      my_bp = bp;
      my_ip = ip;
      my_lr = lr;
      if (win_v[i]) begin
        bp ^= win[i].dec.cls.to_br;
        ip ^= win[i].dec.is_int_steer;
        lr += int'(win[i].dec.cls.is_load);
      end
      if (!win_v[i] || stalled) continue;

      // Decompose instruction into 0..3 uops + steer to physical IQ (0..6)
      n_uops = 0;
      if (win[i].dec.has_int) begin
        bit to_i1;
        if (win[i].dec.int_fixed_q0)      to_i1 = 1'b0;
        else if (win[i].dec.int_fixed_q1) to_i1 = 1'b1;
        else                              to_i1 = (!ref_br_tog) ^ my_ip;
        u_iqs[n_uops] = to_i1 ? IQ_INT1 : IQ_INT;
        u_ops[n_uops] = win[i].dec.int_op;
        u_s1[n_uops]  = win[i].src1_en;
        u_s2[n_uops]  = win[i].src2_en;
        u_dst[n_uops] = win[i].dest_en;
        u_atm[n_uops] = win[i].is_atomic;
        n_uops++;
      end
      if (win[i].dec.cls.to_br) begin
        bit to_i1;
        to_i1         = ref_br_tog ^ my_bp;
        u_iqs[n_uops] = to_i1 ? IQ_INT1 : IQ_INT;
        u_ops[n_uops] = win[i].dec.br_op;
        u_s1[n_uops]  = (win[i].itype == INST_JALR) ? 1'b1 : (win[i].itype == INST_JAL) ? 1'b0 : win[i].src1_en;
        u_s2[n_uops]  = (win[i].itype == INST_JALR || win[i].itype == INST_JAL) ? 1'b0 : win[i].src2_en;
        u_dst[n_uops] = win[i].dest_en;
        u_atm[n_uops] = win[i].is_atomic;
        n_uops++;
      end
      if (win[i].dec.cls.is_load) begin
        int tgt;
        if (ld1_more) begin
          if (my_lr < ld_gap_c)                 tgt = 1;
          else if (ld_gap_c == IQ_LD_ENQ_WIDTH) tgt = 0;
          else                                  tgt = ((my_lr - ld_gap_c) & 1);
        end else if (ld0_more) begin
          if (my_lr < ld_gap_c)                 tgt = 0;
          else if (ld_gap_c == IQ_LD_ENQ_WIDTH) tgt = 1;
          else                                  tgt = 1 - ((my_lr - ld_gap_c) & 1);
        end else begin
          tgt = int'(ref_ld_tog) ^ (my_lr & 1);
        end
        u_iqs[n_uops] = (tgt == 0) ? IQ_LD0 : IQ_LD1;
        u_ops[n_uops] = UOP_LOAD;
        u_s1[n_uops]  = win[i].src1_en;
        u_s2[n_uops]  = (win[i].itype == INST_AMO) ? 1'b0 : win[i].src2_en;
        u_dst[n_uops] = win[i].dest_en;
        u_atm[n_uops] = win[i].is_atomic;
        n_uops++;
      end
      if (win[i].dec.cls.is_store) begin
        bit is_sc, is_rmw;
        is_sc  = (win[i].itype == INST_AMO) && (win[i].func7[6:2] == AMO_SC);
        is_rmw = win[i].dec.is_amo_rmw;
        // STA uop
        u_iqs[n_uops] = IQ_STA;
        u_ops[n_uops] = UOP_STA;
        u_s1[n_uops]  = win[i].src1_en;
        u_s2[n_uops]  = 1'b0;
        u_dst[n_uops] = is_sc ? 1'b1 : (is_rmw ? 1'b0 : win[i].dest_en);
        u_atm[n_uops] = win[i].is_atomic;
        n_uops++;
        // STD uop
        u_iqs[n_uops] = IQ_STD;
        u_ops[n_uops] = UOP_STD;
        u_s1[n_uops]  = is_rmw ? win[i].src1_en : 1'b0;
        u_s2[n_uops]  = (win[i].itype == INST_STORE) ? 1'b1 : win[i].src2_en;
        u_dst[n_uops] = (is_sc || is_rmw) ? 1'b0 : win[i].dest_en;
        u_atm[n_uops] = (is_sc || is_rmw) ? 1'b1 : win[i].is_atomic;
        n_uops++;
      end
      if (win[i].dec.cls.to_fp) begin
        u_iqs[n_uops] = IQ_FP;
        u_ops[n_uops] = win[i].dec.fp_op;
        u_s1[n_uops]  = win[i].src1_en;
        u_s2[n_uops]  = win[i].src2_en;
        u_dst[n_uops] = win[i].dest_en;
        u_atm[n_uops] = win[i].is_atomic;
        n_uops++;
      end

      fit_i = 1'b1;
      for (k = 0; k < IQ_NUM; k++) lane_use[k] = 0;
      for (k = 0; k < n_uops && fit_i; k++) begin
        int q, u_q, rdy_q, ew_q;
        q     = u_iqs[k];
        u_q   = usage[q] + lane_use[q];
        lane_use[q]++;
        ew_q  = dis_iq_enq_w(q);
        rdy_q = (q == IQ_LD0) ? rdy_ld0 : (q == IQ_LD1) ? rdy_ld1 : (q == IQ_STA) ? rdy_sta : int'(ready_num[q]);
        fit_i = (u_q < ew_q) && (u_q < rdy_q);
      end

      fire_i = lsu_v[i] && fit_i && rob_ready && !gflush;
      if ((win[i].dec.is_csr_like || win[i].dec.cls.is_amo) && (!rob_empty || fired)) fire_i = 1'b0;
      if (!fire_i) begin
        stalled = 1'b1;
        continue;
      end

      ref_dis_fire[i] = 1'b1;
      fired           = 1'b1;
      for (k = 0; k < n_uops; k++) begin
        int q, idx;
        q   = u_iqs[k];
        idx = q * IQ_PORTS + usage[q];
        ref_req_valid[idx]          = 1'b1;
        ref_req_uop[idx].op         = u_ops[k];
        ref_req_uop[idx].rob_idx    = rob_ix[i];
        ref_req_uop[idx].rob_flag   = rob_fl[i];
        ref_req_uop[idx].stq_idx    = stq_ix[i];
        ref_req_uop[idx].stq_flag   = stq_fl[i];
        ref_req_uop[idx].ldq_idx    = ldq_ix[i];
        ref_req_uop[idx].is_atomic  = u_atm[k];
        ref_req_uop[idx].src1_en    = u_s1[k];
        ref_req_uop[idx].src2_en    = u_s2[k];
        ref_req_uop[idx].dest_en    = u_dst[k];
        usage[q]++;
      end
      if (win[i].dec.cls.is_amo || win[i].dec.is_wfi) stalled = 1'b1;
    end

    // Step 3: LSU allocation requests
    ref_st_req      = '0;
    ref_st_rob_flag = '0;
    ref_ld_req      = '0;
    ref_ld_rob_flag = '0;
    for (k = 0; k < STQ_PORTS; k++) begin
      ref_st_rob_idx[k] = '0;
      if (k < STQ_ACTIVE && stq_owner[k] >= 0 && ref_dis_fire[stq_owner[k]]) begin
        ref_st_req[k]      = 1'b1;
        ref_st_rob_idx[k]  = rob_ix[stq_owner[k]];
        ref_st_rob_flag[k] = rob_fl[stq_owner[k]];
      end
    end
    for (k = 0; k < LDQ_PORTS; k++) begin
      ref_ld_idx[k]     = '0;
      ref_ld_rob_idx[k] = '0;
      if (k < LDQ_ACTIVE && ldq_owner[k] >= 0 && ref_dis_fire[ldq_owner[k]]) begin
        ref_ld_req[k]      = 1'b1;
        ref_ld_idx[k]      = ldq_alloc_idx[k];
        ref_ld_rob_idx[k]  = rob_ix[ldq_owner[k]];
        ref_ld_rob_flag[k] = rob_fl[ldq_owner[k]];
      end
    end
  endfunction

  function automatic void step_golden();
    bit f_br, f_int, f_ld, kill;
    int fcnt, rem, i;
    f_br = 1'b0; f_int = 1'b0; f_ld = 1'b0;
    fcnt = 0;
    for (i = 0; i < NUM_SLOTS; i++) begin
      if (ref_dis_fire[i]) begin
        dis_inst_t hi;
        hi    = ref_buf[(ref_head + i) & (DISBUF_SIZE - 1)];
        f_br  ^= hi.dec.cls.to_br;
        f_int ^= hi.dec.is_int_steer;
        f_ld  ^= hi.dec.cls.is_load;
        fcnt++;
      end
    end
    ref_br_tog = ref_br_tog ^ (f_br || f_int);
    ref_ld_tog = ref_ld_tog ^ f_ld;

    kill = rob_flush || dec_mispred;
    if (kill) begin
      ref_head = 0;
      ref_tail = 0;
      ref_cnt  = 0;
    end else begin
      ref_head = (ref_head + fcnt) & (DISBUF_SIZE - 1);
      rem      = ref_cnt - fcnt;
      if (ref_dis2ren_ready) begin
        for (i = 0; i < NUM_SLOTS; i++) begin
          if (ren_valid[i]) begin
            ref_buf[ref_tail] = ren_inst[i];
            ref_tail          = (ref_tail + 1) & (DISBUF_SIZE - 1);
            rem++;
          end
        end
      end
      ref_cnt = rem;
    end
  endfunction

  int mismatches = 0;
  int tot_fired = 0, cnt_ld0 = 0, cnt_ld1 = 0, cnt_sta = 0, cnt_std = 0;
  int cnt_eq_tog = 0, cnt_ldq6_cap = 0, cnt_stq4_cap = 0, cnt_amo_rmw = 0, cnt_flush = 0, cnt_stall = 0;

  initial begin
    // Initialize all inputs cleanly
    ren_valid     = '0;
    for (int i = 0; i < NUM_SLOTS; i++) ren_inst[i] = '0;
    rob_ready     = 1'b0;
    rob_empty     = 1'b1;
    rob_stall     = 1'b0;
    rob_enq_idx   = '0;
    rob_free      = (ROB_IDX_WIDTH + 1)'(ROB_NUM);
    rob_enq_flag  = 1'b0;
    for (int q = 0; q < IQ_NUM; q++) ready_num[q] = '0;
    stq_tail      = '0;
    stq_tail_flag = 1'b0;
    stq_free      = '0;
    ldq_free      = '0;
    for (int k = 0; k < LDQ_ACTIVE; k++) ldq_alloc_idx[k] = LDQ_IDX_WIDTH'(k);
    cancel_int    = '0;
    cancel_fp     = '0;
    wk_int_valid  = '0;
    for (int k = 0; k < NUM_WAKE; k++) wk_int_preg[k] = '0;
    wk_fp_valid   = '0;
    for (int k = 0; k < NUM_WAKE_FP; k++) wk_fp_preg[k] = '0;
    rob_flush     = 1'b0;
    dec_mispred   = 1'b0;

    ref_head   = 0;
    ref_tail   = 0;
    ref_cnt    = 0;
    ref_br_tog = 1'b0;
    ref_ld_tog = 1'b0;
    for (int i = 0; i < DISBUF_SIZE; i++) ref_buf[i] = '0;

    // Reset sequence (3 cycles)
    rst_n = 1'b0;
    for (int c = 0; c < 3; c++) begin
      #1 clk = 1'b1; #1 clk = 1'b0;
    end
    rst_n = 1'b1;

    for (int cyc = 0; cyc < NVEC; cyc++) begin
      logic [31:0] r0, r1, r2, r3;
      int mode, n_in, r0_ld, r1_ld;

      r0 = next_rand();
      r1 = next_rand();
      r2 = next_rand();
      r3 = next_rand();

      // Cycle mode: heavy loads (0), heavy stores (1), mixed mem+AMO (2), general (3)
      mode = int'(r0[1:0]);
      n_in = (r0[4:2] == 3'd0) ? 0 : (r0[4:2] < 3'd3) ? (1 + int'(r0[7:5])) : 8;
      ren_valid = '0;
      for (int i = 0; i < NUM_SLOTS; i++) begin
        if (i < n_in) begin
          ren_valid[i] = 1'b1;
          ren_inst[i]  = make_rand_inst(mode);
        end else begin
          ren_inst[i]  = '0;
        end
      end

      // Stress capacity boundaries (0..4, equal gap for ld_tog_q, small gap 1..4, large gap 5..20)
      case (r1[2:0])
        3'd0, 3'd1: begin // Equal LD0/LD1 free counts -> exercises ld_tog_q alternation
          r0_ld = int'(r1[7:3]) % (IQ_LD_SIZE + 1);
          r1_ld = r0_ld;
        end
        3'd2, 3'd3: begin // Tight low boundary 0..4
          r0_ld = int'(r1[5:3]) % 5;
          r1_ld = int'(r1[8:6]) % 5;
        end
        default: begin    // General 0..20
          r0_ld = int'(r1[13:9]) % (IQ_LD_SIZE + 1);
          r1_ld = int'(r1[18:14]) % (IQ_LD_SIZE + 1);
        end
      endcase
      ready_num[IQ_LD0]  = IQ_READY_NUM_WIDTH'(r0_ld);
      ready_num[IQ_LD1]  = IQ_READY_NUM_WIDTH'(r1_ld);
      ready_num[IQ_STA]  = (r1[19]) ? IQ_READY_NUM_WIDTH'(int'(r1[22:20]) % 5)
                                    : IQ_READY_NUM_WIDTH'(int'(r1[24:20]) % (IQ_STA_SIZE + 1));
      ready_num[IQ_INT]  = IQ_READY_NUM_WIDTH'(int'(r2[2:0]) % (dis_iq_enq_w(IQ_INT) + 1));
      ready_num[IQ_STD]  = IQ_READY_NUM_WIDTH'(int'(r2[5:3]) % (dis_iq_enq_w(IQ_STD) + 1));
      ready_num[IQ_FP]   = IQ_READY_NUM_WIDTH'(int'(r2[8:6]) % (dis_iq_enq_w(IQ_FP) + 1));
      ready_num[IQ_INT1] = IQ_READY_NUM_WIDTH'(int'(r2[11:9]) % (dis_iq_enq_w(IQ_INT1) + 1));
      // Bias to allow full firing frequently
      if (r2[15:12] < 4'd8) begin
        ready_num[IQ_INT]  = IQ_READY_NUM_WIDTH'(dis_iq_enq_w(IQ_INT));
        ready_num[IQ_STD]  = IQ_READY_NUM_WIDTH'(dis_iq_enq_w(IQ_STD));
        ready_num[IQ_FP]   = IQ_READY_NUM_WIDTH'(dis_iq_enq_w(IQ_FP));
        ready_num[IQ_INT1] = IQ_READY_NUM_WIDTH'(dis_iq_enq_w(IQ_INT1));
      end

      // LSQ free boundaries: explicitly hit 0..8 and full (64/48)
      ldq_free      = (r2[16]) ? LDQ_FREE_W'(int'(r2[20:17]) % 9) : LDQ_FREE_W'(LDQ_SIZE);
      stq_free      = (r2[21]) ? STQ_FREE_W'(int'(r2[24:22]) % 7) : STQ_FREE_W'(STQ_SIZE);
      stq_tail      = r2[30:25];
      stq_tail_flag = r2[31];
      for (int k = 0; k < LDQ_ACTIVE; k++) begin
        ldq_alloc_idx[k] = LDQ_IDX_WIDTH'((int'(r3[5:0]) + k * 7) & (LDQ_SIZE - 1));
      end

      rob_ready    = (r3[9:6] != 4'd0);          // 15/16 ready
      rob_empty    = (r3[11:10] == 2'd0);        // 1/4 empty (lets AMO/CSR fire)
      rob_stall    = (r3[15:12] == 4'd0);        // 1/16 rob_stall
      rob_flush    = (r3[20:16] == 5'd0);        // 1/32 rob_flush
      dec_mispred  = !rob_flush && (r3[24:21] == 4'd0); // 1/16 flush_br
      rob_enq_idx  = r3[30:23];
      rob_enq_flag = r3[31];
      // RenLog invariant: rob_free >= disbuf_cnt (SVA in dispatch_core)
      rob_free     = (ROB_IDX_WIDTH + 1)'(ref_cnt + (int'(r0[15:8]) % (ROB_NUM - DISBUF_SIZE)));

      #1; // settle combinational logic
      eval_golden();

      // ---- Strict Output Comparison ----
      if (dut_dis2ren_ready !== ref_dis2ren_ready) begin
        if (mismatches < 10)
          $display("MISMATCH cyc=%0d dis2ren_ready dut=%b ref=%b (ref_cnt=%0d)",
                   cyc, dut_dis2ren_ready, ref_dis2ren_ready, ref_cnt);
        mismatches++;
      end
      if (dut_dis_fire !== ref_dis_fire) begin
        if (mismatches < 10)
          $display("MISMATCH cyc=%0d dis_fire dut=%b ref=%b (ldq_free=%0d stq_free=%0d rdy_ld=%0d/%0d rdy_sta=%0d)",
                   cyc, dut_dis_fire, ref_dis_fire, ldq_free, stq_free,
                   ready_num[IQ_LD0], ready_num[IQ_LD1], ready_num[IQ_STA]);
        mismatches++;
      end
      if (dut_req_valid !== ref_req_valid) begin
        if (mismatches < 10)
          $display("MISMATCH cyc=%0d req_valid dut=%07h ref=%07h (rdy_ld=%0d/%0d ld_tog=%b)",
                   cyc, dut_req_valid, ref_req_valid,
                   ready_num[IQ_LD0], ready_num[IQ_LD1], ref_ld_tog);
        mismatches++;
      end
      for (int idx = 0; idx < IQ_NUM * IQ_PORTS; idx++) begin
        if (ref_req_valid[idx]) begin
          dis_iss_uop_t du;
          du = dis_iss_uop_t'(dut_req_uop[idx * DIS_ISS_UOP_W +: DIS_ISS_UOP_W]);
          if (du.op !== ref_req_uop[idx].op ||
              du.rob_idx !== ref_req_uop[idx].rob_idx ||
              du.rob_flag !== ref_req_uop[idx].rob_flag ||
              du.stq_idx !== ref_req_uop[idx].stq_idx ||
              du.stq_flag !== ref_req_uop[idx].stq_flag ||
              du.ldq_idx !== ref_req_uop[idx].ldq_idx ||
              du.is_atomic !== ref_req_uop[idx].is_atomic ||
              du.src1_en !== ref_req_uop[idx].src1_en ||
              du.src2_en !== ref_req_uop[idx].src2_en ||
              du.dest_en !== ref_req_uop[idx].dest_en) begin
            if (mismatches < 10)
              $display("MISMATCH cyc=%0d req_uop[%0d] q=%0d s=%0d op=%0d/%0d rob=%0d/%0d ldq=%0d/%0d stq=%0d/%0d",
                       cyc, idx, idx / IQ_PORTS, idx % IQ_PORTS,
                       du.op, ref_req_uop[idx].op, du.rob_idx, ref_req_uop[idx].rob_idx,
                       du.ldq_idx, ref_req_uop[idx].ldq_idx, du.stq_idx, ref_req_uop[idx].stq_idx);
            mismatches++;
          end
        end
      end
      if (dut_st_req !== ref_st_req || dut_ld_req !== ref_ld_req) begin
        if (mismatches < 10)
          $display("MISMATCH cyc=%0d lsu_req st=%b/%b ld=%b/%b (stq_free=%0d ldq_free=%0d)",
                   cyc, dut_st_req, ref_st_req, dut_ld_req, ref_ld_req, stq_free, ldq_free);
        mismatches++;
      end
      for (int k = 0; k < STQ_ACTIVE; k++) begin
        if (ref_st_req[k] && (dut_st_rob_idx[k] !== ref_st_rob_idx[k] || dut_st_rob_flag[k] !== ref_st_rob_flag[k])) begin
          if (mismatches < 10)
            $display("MISMATCH cyc=%0d st_meta[%0d] rob=%0d/%0d", cyc, k, dut_st_rob_idx[k], ref_st_rob_idx[k]);
          mismatches++;
        end
      end
      for (int k = 0; k < LDQ_ACTIVE; k++) begin
        if (ref_ld_req[k] && (dut_ld_idx[k] !== ref_ld_idx[k] ||
            dut_ld_rob_idx[k] !== ref_ld_rob_idx[k] || dut_ld_rob_flag[k] !== ref_ld_rob_flag[k])) begin
          if (mismatches < 10)
            $display("MISMATCH cyc=%0d ld_meta[%0d] ldq=%0d/%0d rob=%0d/%0d",
                     cyc, k, dut_ld_idx[k], ref_ld_idx[k], dut_ld_rob_idx[k], ref_ld_rob_idx[k]);
          mismatches++;
        end
      end

      // Coverage tracking
      tot_fired += int'($countones(ref_dis_fire));
      cnt_ld0   += int'($countones(ref_req_valid[IQ_LD0 * IQ_PORTS +: IQ_PORTS]));
      cnt_ld1   += int'($countones(ref_req_valid[IQ_LD1 * IQ_PORTS +: IQ_PORTS]));
      cnt_sta   += int'($countones(ref_req_valid[IQ_STA * IQ_PORTS +: IQ_PORTS]));
      cnt_std   += int'($countones(ref_req_valid[IQ_STD * IQ_PORTS +: IQ_PORTS]));
      if (r0_ld == r1_ld && (|ref_req_valid[IQ_LD0 * IQ_PORTS +: IQ_PORTS] ||
                             |ref_req_valid[IQ_LD1 * IQ_PORTS +: IQ_PORTS])) cnt_eq_tog++;
      if ($countones(ref_ld_req) == LDQ_ACTIVE && int'(ldq_free) > LDQ_ACTIVE) cnt_ldq6_cap++;
      if ($countones(ref_st_req) == STQ_ACTIVE && int'(stq_free) > STQ_ACTIVE) cnt_stq4_cap++;
      if (ref_dis_fire[0] && ref_cnt > 0 && ref_buf[ref_head].dec.is_amo_rmw) cnt_amo_rmw++;
      if (rob_flush || dec_mispred) cnt_flush++;
      if (rob_stall) cnt_stall++;

      // Clock edge
      clk = 1'b1; #1;
      step_golden();
      clk = 1'b0;
    end

    if (mismatches != 0) begin
      $display("isu_par_dis_eq FAIL: %0d mismatches across %0d cycles", mismatches, NVEC);
      $fatal(1, "production dispatch_core equivalence check failed");
    end
    $display("isu_par_dis_eq PASS: %0d cycles, fired=%0d (LD0=%0d LD1=%0d STA=%0d STD=%0d eq_tog=%0d ldq6_cap=%0d stq4_cap=%0d amo_rmw=%0d flush=%0d stall=%0d)",
             NVEC, tot_fired, cnt_ld0, cnt_ld1, cnt_sta, cnt_std,
             cnt_eq_tog, cnt_ldq6_cap, cnt_stq4_cap, cnt_amo_rmw, cnt_flush, cnt_stall);
    $finish;
  end

endmodule

`default_nettype wire
