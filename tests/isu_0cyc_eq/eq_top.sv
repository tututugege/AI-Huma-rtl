// Full-module cycle-exact equivalence test of 5-knife rtl/isu-0cyc `isu` vs frozen 2f1a3a2 `ref_isu`.
// Models realistic SSA physical register lifetimes (mini-rename + mini-LSU wakeup/cancel pipeline) so all internal
// SVAs in both `isu` and `ref_isu` stay active and valid across 200,000+ cycles of dense random + corner stimulus:
//   - Contiguous dispatch enqueues across all 5 IQs (INT0, MEM, STD, FP, INT1)
//   - All 14 LSU wake channels (L1 spec [0..3], L3 [4..7], L2a/L2b [8..11], WBP [12..13]) + PRF load WB
//   - Legal 2-stage L1 / 1-stage L2a cancels, ALU grandchild cancels, PRF RR-stage bank cancels
//   - DIV/FDIV occupancy, ReplayQueue credit & head_incomplete bypass, STD0 AMO blocking STD1
//   - Branch mispredict (flush_br) and global flush (flush_all)
`default_nettype none
module eq_top
  import ttg_cfg_pkg::*;
  import dis_pkg::dis_iss_uop_t, dis_pkg::DIS_ISS_UOP_W;
  import isu_pkg::*;
#(
  parameter int NVEC = 200000
) ();

  logic clk = 1'b0;
  logic rst_n = 1'b0;

  // Inputs shared by DUT (`isu`) and reference (`ref_isu`)
  logic [IQ_NUM*IQ_DISPATCH_WIDTH-1:0]               dis2iss_req_valid;
  logic [IQ_NUM*IQ_DISPATCH_WIDTH*DIS_ISS_UOP_W-1:0] dis2iss_req_uop;
  logic [3*LSU_LDU_COUNT+1:0] lsu2iss_wake_valid;
  logic [PRF_IDX_WIDTH-1:0]   lsu2iss_wake_preg [3*LSU_LDU_COUNT+2];
  logic [LSU_LDU_COUNT-1:0]   lsu2iss_l2spec_mask;
  logic [LSU_LDU_COUNT-1:0]   lsu2iss_cancel_valid;
  logic [PRF_IDX_WIDTH-1:0]   lsu2iss_cancel_preg [LSU_LDU_COUNT];
  logic [LSU_RQ_IDX_WIDTH:0]  lsu2iss_rq_active;
  logic [LSU_LOAD_WB_WIDTH-1:0] prf_awake_wake_valid;
  logic [PRF_IDX_WIDTH-1:0]     prf_awake_wake_preg [LSU_LOAD_WB_WIDTH];
  logic [ISSUE_WIDTH-1:0]       prf2iss_rf_cancel;
  logic                         exe2iss_div_wb_in2;
  logic                         exe2iss_div_wake_valid;
  logic [PRF_IDX_WIDTH-1:0]     exe2iss_div_wake_preg;
  logic [3:0]                   exe2iss_inflight_loads;
  logic                         rob_bcast_flush;
  logic                         rob_bcast_head_incomplete_valid;
  logic [ROB_IDX_WIDTH-1:0]     rob_bcast_head_incomplete_rob_idx;
  logic                         dec_bcast_mispred;
  logic [ROB_IDX_WIDTH-1:0]     dec_bcast_redirect_rob_idx;
  logic                         dec_bcast_redirect_rob_flag;

  // DUT outputs
  logic [READY_NUM_W-1:0]   new_ready_num [IQ_NUM];
  logic [ISSUE_WIDTH-1:0]   new_valid;
  isu_uop_t                 new_uop [ISSUE_WIDTH];
  logic [ALU_NUM-1:0]       new_src1_byp [ISSUE_WIDTH];
  logic [ALU_NUM-1:0]       new_src2_byp [ISSUE_WIDTH];
  logic [ISSUE_WIDTH-1:0]   new_src1_lsubyp, new_src2_lsubyp;
  logic [ISSUE_WIDTH-1:0]   new_src1_wbbyp, new_src2_wbbyp;
  logic [LSU_LDU_COUNT-1:0] new_spec_mask [ISSUE_WIDTH];
  logic [WAKE_NUM-1:0]      new_wake_valid;
  logic [PRF_IDX_WIDTH-1:0] new_wake_preg [WAKE_NUM];
  logic [ALU_NUM-1:0]       new_cancel_valid;
  logic [PRF_IDX_WIDTH-1:0] new_cancel_preg [ALU_NUM];

  // Reference outputs
  logic [READY_NUM_W-1:0]   ref_ready_num [IQ_NUM];
  logic [ISSUE_WIDTH-1:0]   ref_valid;
  isu_uop_t                 ref_uop [ISSUE_WIDTH];
  logic [ALU_NUM-1:0]       ref_src1_byp [ISSUE_WIDTH];
  logic [ALU_NUM-1:0]       ref_src2_byp [ISSUE_WIDTH];
  logic [ISSUE_WIDTH-1:0]   ref_src1_lsubyp, ref_src2_lsubyp;
  logic [ISSUE_WIDTH-1:0]   ref_src1_wbbyp, ref_src2_wbbyp;
  logic [LSU_LDU_COUNT-1:0] ref_spec_mask [ISSUE_WIDTH];
  logic [WAKE_NUM-1:0]      ref_wake_valid;
  logic [PRF_IDX_WIDTH-1:0] ref_wake_preg [WAKE_NUM];
  logic [ALU_NUM-1:0]       ref_cancel_valid;
  logic [PRF_IDX_WIDTH-1:0] ref_cancel_preg [ALU_NUM];

  isu u_new (
    .clk, .rst_n,
    .dis2iss_req_valid, .dis2iss_req_uop,
    .lsu2iss_wake_valid, .lsu2iss_wake_preg, .lsu2iss_l2spec_mask,
    .lsu2iss_cancel_valid, .lsu2iss_cancel_preg, .lsu2iss_rq_active,
    .prf_awake_wake_valid, .prf_awake_wake_preg, .prf2iss_rf_cancel,
    .exe2iss_div_wb_in2, .exe2iss_div_wake_valid, .exe2iss_div_wake_preg,
    .exe2iss_inflight_loads,
    .rob_bcast_flush, .rob_bcast_head_incomplete_valid, .rob_bcast_head_incomplete_rob_idx,
    .dec_bcast_mispred, .dec_bcast_redirect_rob_idx, .dec_bcast_redirect_rob_flag,
    .iss2dis_ready_num(new_ready_num), .iss2prf_valid(new_valid), .iss2prf_uop(new_uop),
    .iss2prf_src1_byp(new_src1_byp), .iss2prf_src2_byp(new_src2_byp),
    .iss2prf_src1_lsubyp(new_src1_lsubyp), .iss2prf_src2_lsubyp(new_src2_lsubyp),
    .iss2prf_src1_wbbyp(new_src1_wbbyp), .iss2prf_src2_wbbyp(new_src2_wbbyp),
    .iss2prf_spec_mask(new_spec_mask),
    .iss_awake_wake_valid(new_wake_valid), .iss_awake_wake_preg(new_wake_preg),
    .iss_awake_cancel_valid(new_cancel_valid), .iss_awake_cancel_preg(new_cancel_preg)
  );

  ref_isu u_ref (
    .clk, .rst_n,
    .dis2iss_req_valid, .dis2iss_req_uop,
    .lsu2iss_wake_valid, .lsu2iss_wake_preg, .lsu2iss_l2spec_mask,
    .lsu2iss_cancel_valid, .lsu2iss_cancel_preg, .lsu2iss_rq_active,
    .prf_awake_wake_valid, .prf_awake_wake_preg, .prf2iss_rf_cancel,
    .exe2iss_div_wb_in2, .exe2iss_div_wake_valid, .exe2iss_div_wake_preg,
    .exe2iss_inflight_loads,
    .rob_bcast_flush, .rob_bcast_head_incomplete_valid, .rob_bcast_head_incomplete_rob_idx,
    .dec_bcast_mispred, .dec_bcast_redirect_rob_idx, .dec_bcast_redirect_rob_flag,
    .iss2dis_ready_num(ref_ready_num), .iss2prf_valid(ref_valid), .iss2prf_uop(ref_uop),
    .iss2prf_src1_byp(ref_src1_byp), .iss2prf_src2_byp(ref_src2_byp),
    .iss2prf_src1_lsubyp(ref_src1_lsubyp), .iss2prf_src2_lsubyp(ref_src2_lsubyp),
    .iss2prf_src1_wbbyp(ref_src1_wbbyp), .iss2prf_src2_wbbyp(ref_src2_wbbyp),
    .iss2prf_spec_mask(ref_spec_mask),
    .iss_awake_wake_valid(ref_wake_valid), .iss_awake_wake_preg(ref_wake_preg),
    .iss_awake_cancel_valid(ref_cancel_valid), .iss_awake_cancel_preg(ref_cancel_preg)
  );

  longint unsigned rs = 64'h1357_9bdf_2468_ace1;
  function automatic longint unsigned rnd();
    rs ^= rs << 13;
    rs ^= rs >> 7;
    rs ^= rs << 17;
    return rs;
  endfunction

  // Mini-rename busy table & rolling SSA tag allocators (prevents impossible stale tag reuse)
  // INT tags: 1..PRF_NUM-1 (255 tags); FP tags: FP_TAG_BASE..FP_TAG_BASE+FPRF_NUM-1 (96 tags)
  logic [TAG_NUM-1:0]       sim_busy;
  logic [TAG_NUM-1:0]       sim_in_lsu; // tags currently owned by an inflight load
  int                       int_alloc_ptr = 1;
  int                       fp_alloc_ptr  = 0;
  logic [PRF_IDX_WIDTH-1:0] recent_int [16];
  logic [PRF_IDX_WIDTH-1:0] recent_fp  [16];
  int                       rint_wr = 0, rfp_wr = 0;

  // Pending load tags issued from IQ_MEM (ports 6..9) to drive realistic L1/L2a/L2b/L3/WBP/PRF wakes & cancels
  localparam int LD_Q_SZ = 32;
  logic                     ld_q_v    [LD_Q_SZ];
  logic [PRF_IDX_WIDTH-1:0] ld_q_preg [LD_Q_SZ];
  logic [1:0]               ld_q_age  [LD_Q_SZ];

  // Track L1 (2-cycle) and L2a (1-cycle) speculative wakes for legal cancel generation
  logic [LSU_LDU_COUNT-1:0] l1_v_d1, l1_v_d2, l2s_v_d1;
  logic [PRF_IDX_WIDTH-1:0] l1_p_d1 [LSU_LDU_COUNT], l1_p_d2 [LSU_LDU_COUNT], l2s_p_d1 [LSU_LDU_COUNT];
  logic [ISSUE_WIDTH-1:0]   prev_grant_v;
  logic [ROB_IDX_WIDTH:0]   rob_tail;
  logic                     div_active;
  logic [3:0]               div_cnt;
  logic [PRF_IDX_WIDTH-1:0] div_dest;
  int                       nerr = 0;
  longint unsigned          tot_enq = 0, tot_iss = 0, tot_rf_cn = 0, tot_lsu_cn = 0, tot_br_fl = 0;
  longint unsigned          tot_l1_wk = 0, tot_l2_wk = 0, tot_l3_wk = 0, tot_wbp_wk = 0;

  function automatic logic [PRF_IDX_WIDTH-1:0] alloc_int_tag();
    logic [PRF_IDX_WIDTH-1:0] t;
    t = PRF_IDX_WIDTH'(int_alloc_ptr);
    int_alloc_ptr = (int_alloc_ptr == PRF_NUM - 1) ? 1 : (int_alloc_ptr + 1);
    sim_busy[t] = 1'b1;
    recent_int[rint_wr & 15] = t;
    rint_wr++;
    return t;
  endfunction

  function automatic logic [PRF_IDX_WIDTH-1:0] alloc_fp_tag();
    logic [PRF_IDX_WIDTH-1:0] t;
    t = PRF_IDX_WIDTH'(FP_TAG_BASE + fp_alloc_ptr);
    fp_alloc_ptr = (fp_alloc_ptr == FPRF_NUM - 1) ? 0 : (fp_alloc_ptr + 1);
    sim_busy[t] = 1'b1;
    recent_fp[rfp_wr & 15] = t;
    rfp_wr++;
    return t;
  endfunction

  function automatic logic [PRF_IDX_WIDTH-1:0] pick_src_int(input longint unsigned r);
    if (r[4:0] == 5'd0) return '0; // x0
    return recent_int[int'(r[3:0])];
  endfunction

  function automatic logic [PRF_IDX_WIDTH-1:0] pick_src_fp(input longint unsigned r);
    return recent_fp[int'(r[3:0])];
  endfunction

  task automatic drive_zero();
    dis2iss_req_valid = '0;
    dis2iss_req_uop   = '0;
    lsu2iss_wake_valid = '0;
    for (int k = 0; k < 3*LSU_LDU_COUNT+2; k++) lsu2iss_wake_preg[k] = '0;
    lsu2iss_l2spec_mask = '0;
    lsu2iss_cancel_valid = '0;
    for (int k = 0; k < LSU_LDU_COUNT; k++) lsu2iss_cancel_preg[k] = '0;
    lsu2iss_rq_active = '0;
    prf_awake_wake_valid = '0;
    for (int k = 0; k < LSU_LOAD_WB_WIDTH; k++) prf_awake_wake_preg[k] = '0;
    prf2iss_rf_cancel = '0;
    exe2iss_div_wb_in2 = 1'b0;
    exe2iss_div_wake_valid = 1'b0;
    exe2iss_div_wake_preg = '0;
    exe2iss_inflight_loads = '0;
    rob_bcast_flush = 1'b0;
    rob_bcast_head_incomplete_valid = 1'b0;
    rob_bcast_head_incomplete_rob_idx = '0;
    dec_bcast_mispred = 1'b0;
    dec_bcast_redirect_rob_idx = '0;
    dec_bcast_redirect_rob_flag = 1'b0;
  endtask

  task automatic reset_model_state();
    sim_busy      = '0;
    sim_in_lsu    = '0;
    int_alloc_ptr = 17;
    fp_alloc_ptr  = 16;
    rint_wr       = 0;
    rfp_wr        = 0;
    for (int i = 0; i < 16; i++) begin
      recent_int[i] = PRF_IDX_WIDTH'(1 + i);
      recent_fp[i]  = PRF_IDX_WIDTH'(FP_TAG_BASE + i);
    end
    for (int i = 0; i < LD_Q_SZ; i++) begin
      ld_q_v[i]    = 1'b0;
      ld_q_preg[i] = '0;
      ld_q_age[i]  = '0;
    end
    l1_v_d1 = '0; l1_v_d2 = '0; l2s_v_d1 = '0;
    for (int k = 0; k < LSU_LDU_COUNT; k++) begin
      l1_p_d1[k] = '0; l1_p_d2[k] = '0; l2s_p_d1[k] = '0;
    end
    prev_grant_v = '0;
    div_active = 1'b0; div_cnt = '0; div_dest = '0;
  endtask

  task automatic drive_cycle(input int cyc);
    longint unsigned r0, r1, r2;
    logic do_flush, do_mispred;
    int ld_cursor;
    r0 = rnd();
    r1 = rnd();
    r2 = rnd();

    drive_zero();

    // Flush before SSA tag pool can wrap so live IQ slots never alias a freshly allocated tag
    do_flush   = (int_alloc_ptr >= PRF_NUM - 20) || (fp_alloc_ptr >= FPRF_NUM - 14) || (r0[9:0] == 10'd1);
    do_mispred = !do_flush && (r0[7:0] == 8'd7);
    rob_bcast_flush   = do_flush;
    dec_bcast_mispred = do_mispred;
    if (do_mispred) begin
      logic [ROB_IDX_WIDTH:0] redir;
      redir = rob_tail - (ROB_IDX_WIDTH+1)'(1 + int'(r0[15:11]));
      dec_bcast_redirect_rob_idx  = redir[ROB_IDX_WIDTH-1:0];
      dec_bcast_redirect_rob_flag = redir[ROB_IDX_WIDTH];
      tot_br_fl++;
    end

    // ReplayQueue credit & head bypass
    lsu2iss_rq_active      = (r0[18:16] == 3'd0) ? (LSU_RQ_IDX_WIDTH+1)'(LSU_RQ_SIZE - 1)
                                                  : (LSU_RQ_IDX_WIDTH+1)'(int'(r0[23:19]) % LSU_RQ_SIZE);
    exe2iss_inflight_loads = (r0[18:16] == 3'd0) ? 4'd0 : (r0[27:24] & 4'd3);
    rob_bcast_head_incomplete_valid   = r0[28];
    rob_bcast_head_incomplete_rob_idx = rob_tail[ROB_IDX_WIDTH-1:0] - ROB_IDX_WIDTH'(int'(r0[34:29]));

    // Legal L1/L2a cancels (only on ports whose spec wake was active 2 / 1 cycles ago)
    for (int k = 0; k < LSU_LDU_COUNT; k++) begin
      logic cn_ok = 1'b0;
      logic [PRF_IDX_WIDTH-1:0] cn_p = '0;
      if (l1_v_d2[k] && !(l2s_v_d1[k] && (l2s_p_d1[k] != l1_p_d2[k]))) begin
        cn_ok = 1'b1;
        cn_p  = l1_p_d2[k];
      end else if (l2s_v_d1[k] && !l1_v_d2[k]) begin
        cn_ok = 1'b1;
        cn_p  = l2s_p_d1[k];
      end
      if (!do_flush && !do_mispred && cn_ok && (r1[8 + k*2 +: 2] == 2'b11)) begin
        lsu2iss_cancel_valid[k] = 1'b1;
        lsu2iss_cancel_preg[k]  = cn_p;
        sim_busy[cn_p]          = 1'b1;
        tot_lsu_cn++;
        // Re-queue cancelled load into ld_q so it wakes up later via L2/L3/WBP/PRF
        for (int s = 0; s < LD_Q_SZ; s++) begin
          if (!ld_q_v[s]) begin
            ld_q_v[s]    = 1'b1;
            ld_q_preg[s] = cn_p;
            ld_q_age[s]  = 2'd2;
            break;
          end
        end
      end
    end

    // Drive LSU wakeups [0..13] and PRF load WB from real inflight loads in ld_q (guarantees SSA busy invariant!)
    ld_cursor = int'(r1[20:16]) & (LD_Q_SZ - 1);
    for (int n = 0; n < LD_Q_SZ; n++) begin
      int idx = (ld_cursor + n) & (LD_Q_SZ - 1);
      if (ld_q_v[idx] && sim_busy[ld_q_preg[idx]]) begin
        longint unsigned rl = rnd();
        int ch_type = int'(rl[2:0]);
        logic [PRF_IDX_WIDTH-1:0] p = ld_q_preg[idx];
        // Avoid colliding with any tag cancelled this cycle
        logic cn_hit = 1'b0;
        for (int k = 0; k < LSU_LDU_COUNT; k++)
          if (lsu2iss_cancel_valid[k] && lsu2iss_cancel_preg[k] == p) cn_hit = 1'b1;
        if (!cn_hit && rl[3]) begin
          if (ch_type <= 2) begin
            // L1 spec [0..3]
            for (int k = 0; k < LSU_LDU_COUNT; k++) begin
              if (!lsu2iss_wake_valid[k]) begin
                lsu2iss_wake_valid[k] = 1'b1;
                lsu2iss_wake_preg[k]  = p;
                ld_q_v[idx]           = 1'b0;
                tot_l1_wk++;
                break;
              end
            end
          end else if (ch_type <= 4) begin
            // L2a/L2b [8..11]
            for (int k = 0; k < LSU_LDU_COUNT; k++) begin
              if (!lsu2iss_wake_valid[2*LSU_LDU_COUNT + k]) begin
                lsu2iss_wake_valid[2*LSU_LDU_COUNT + k] = 1'b1;
                lsu2iss_wake_preg[2*LSU_LDU_COUNT + k]  = p;
                lsu2iss_l2spec_mask[k]                  = rl[4];
                ld_q_v[idx]                             = 1'b0;
                tot_l2_wk++;
                break;
              end
            end
          end else if (ch_type == 5) begin
            // L3 [4..7]
            for (int k = 0; k < LSU_LDU_COUNT; k++) begin
              if (!lsu2iss_wake_valid[LSU_LDU_COUNT + k]) begin
                lsu2iss_wake_valid[LSU_LDU_COUNT + k] = 1'b1;
                lsu2iss_wake_preg[LSU_LDU_COUNT + k]  = p;
                ld_q_v[idx]                           = 1'b0;
                tot_l3_wk++;
                break;
              end
            end
          end else if (ch_type == 6) begin
            // WBP [12..13]
            for (int k = 0; k < 2; k++) begin
              if (!lsu2iss_wake_valid[3*LSU_LDU_COUNT + k]) begin
                lsu2iss_wake_valid[3*LSU_LDU_COUNT + k] = 1'b1;
                lsu2iss_wake_preg[3*LSU_LDU_COUNT + k]  = p;
                ld_q_v[idx]                             = 1'b0;
                tot_wbp_wk++;
                break;
              end
            end
          end else begin
            // PRF load WB
            for (int k = 0; k < LSU_LOAD_WB_WIDTH; k++) begin
              if (!prf_awake_wake_valid[k]) begin
                prf_awake_wake_valid[k] = 1'b1;
                prf_awake_wake_preg[k]  = p;
                ld_q_v[idx]             = 1'b0;
                break;
              end
            end
          end
        end
      end
    end

    // PRF RR bank cancels (only on non-FP ports that issued last cycle)
    for (int p = 0; p < ISSUE_WIDTH; p++) begin
      if (p < IQ_FP_PORT_BASE && prev_grant_v[p] && !do_flush && !do_mispred && (r2[p] && r2[16 + p])) begin
        prf2iss_rf_cancel[p] = 1'b1;
        tot_rf_cn++;
      end
    end

    // DIV wb_in2 / wake
    if (div_active && div_cnt == 4'd1) begin
      exe2iss_div_wb_in2     = 1'b1;
      exe2iss_div_wake_valid = 1'b1;
      exe2iss_div_wake_preg  = div_dest;
    end

    // Let combinational iss_awake_cancel_valid settle (depends only on cancels/registered state, not dis2iss)
    // so sim_busy reflects same-cycle ALU grandchild cancels just like dispatch.sv:122.
    #1;
    if (!do_flush) begin
      for (int k = 0; k < ALU_NUM; k++)
        if (ref_cancel_valid[k] && ref_cancel_preg[k] < PRF_IDX_WIDTH'(TAG_NUM))
          sim_busy[ref_cancel_preg[k]] = 1'b1;
    end

    // Dispatch enqueues (contiguous 0..n-1, flow-controlled by ref_ready_num[q])
    if (!do_flush) begin
      for (int q = 0; q < IQ_NUM; q++) begin
        int rnum = int'(ref_ready_num[q]);
        int ew   = iq_enq_width(q);
        int cap  = (rnum < ew) ? rnum : ew;
        longint unsigned rq = rnd();
        int n_enq = (cap == 0) ? 0 : (rq[2:0] == 3'd0 ? cap : int'(rq[6:3]) % (cap + 1));
        for (int w = 0; w < n_enq; w++) begin
          longint unsigned ru = rnd();
          longint unsigned rv = rnd();
          dis_iss_uop_t u;
          int dw_idx = q * IQ_DISPATCH_WIDTH + w;
          u = '0;
          u.rob_idx     = rob_tail[ROB_IDX_WIDTH-1:0];
          u.rob_flag    = rob_tail[ROB_IDX_WIDTH];
          rob_tail      = rob_tail + (ROB_IDX_WIDTH+1)'(1);
          u.ftq_idx     = ru[FTQ_IDX_WIDTH-1:0];
          u.ftq_offset  = ru[12 +: FTQ_OFFSET_WIDTH];
          u.stq_idx     = ru[16 +: STQ_IDX_WIDTH];
          u.stq_flag    = ru[23];
          u.ldq_idx     = ru[24 +: LDQ_IDX_WIDTH];
          u.csr_idx     = ru[30 +: CSR_IDX_WIDTH];
          u.imm         = rv[31:0];
          u.func3       = rv[34:32];
          u.func7       = rv[41:35];
          u.is_word     = rv[42];
          u.src2_is_imm = rv[43];

          case (q)
            IQ_INT0: begin
              int sel = int'(rv[51:47]) % 10;
              u.src1_en   = rv[52];
              u.src2_en   = rv[53];
              u.src1_preg = pick_src_int(ru);
              u.src2_preg = pick_src_int(rv);
              u.src1_busy = u.src1_en && sim_busy[u.src1_preg];
              u.src2_busy = u.src2_en && sim_busy[u.src2_preg];
              if (sel < 4) begin
                u.op = dis_pkg::UOP_ADD;
                u.src1_is_pc = (sel == 3);
                u.dest_en = rv[54];
                if (u.dest_en) u.dest_preg = alloc_int_tag();
              end else if (sel == 4) begin
                u.op = dis_pkg::UOP_MUL;
                u.dest_en = 1'b1;
                u.dest_preg = alloc_int_tag();
              end else if (sel == 5) begin
                u.op = dis_pkg::UOP_DIV;
                u.dest_en = 1'b1;
                u.dest_preg = alloc_int_tag();
              end else if (sel == 6) begin
                u.op = dis_pkg::UOP_CSR;
                u.dest_en = 1'b0; // CSR has no fast/delayed wakeup in ISU
              end else if (sel < 9) begin
                u.op = dis_pkg::UOP_BR;
                u.dest_en = 1'b0;
              end else begin
                u.op = dis_pkg::UOP_JUMP;
                u.dest_en = rv[54];
                if (u.dest_en) u.dest_preg = alloc_int_tag();
              end
            end
            IQ_MEM: begin
              u.op        = rv[47] ? dis_pkg::UOP_LOAD : dis_pkg::UOP_STA;
              u.is_atomic = rv[48] && rv[49];
              u.src1_en   = 1'b1;
              u.src1_preg = pick_src_int(ru);
              u.src1_busy = sim_busy[u.src1_preg];
              if (u.op == dis_pkg::UOP_LOAD) begin
                u.dest_en   = 1'b1;
                u.dest_fp   = rv[51];
                u.dest_preg = u.dest_fp ? alloc_fp_tag() : alloc_int_tag();
                sim_in_lsu[u.dest_preg] = 1'b1;
              end
            end
            IQ_STD: begin
              u.op        = dis_pkg::UOP_STD;
              u.is_atomic = (rv[49:47] == 3'd0);
              u.src1_en   = u.is_atomic && rv[50];
              u.src1_preg = pick_src_int(ru);
              u.src1_busy = u.src1_en && sim_busy[u.src1_preg];
              u.src2_en   = 1'b1;
              u.src2_fp   = rv[51];
              u.src2_preg = u.src2_fp ? pick_src_fp(rv) : pick_src_int(rv);
              u.src2_busy = sim_busy[u.src2_preg];
            end
            IQ_FP: begin
              int sel = int'(rv[49:47]) % 5;
              u.src1_en   = 1'b1;
              u.src2_en   = rv[50];
              u.src3_en   = (sel < 2) && rv[51];
              u.src1_fp   = 1'b1;
              u.src2_fp   = 1'b1;
              u.src1_preg = pick_src_fp(ru);
              u.src2_preg = pick_src_fp(rv);
              u.src3_preg = pick_src_fp(ru ^ rv);
              u.src1_busy = sim_busy[u.src1_preg];
              u.src2_busy = u.src2_en && sim_busy[u.src2_preg];
              u.src3_busy = u.src3_en && sim_busy[u.src3_preg];
              u.dest_en   = 1'b1;
              if (sel < 2) begin
                u.op        = dis_pkg::UOP_FMA;
                u.dest_fp   = 1'b1;
                u.dest_preg = alloc_fp_tag();
              end else if (sel < 4) begin
                u.op        = dis_pkg::UOP_FMISC;
                u.dest_fp   = rv[52]; // F2I when 0 -> Port 15
                u.dest_preg = u.dest_fp ? alloc_fp_tag() : alloc_int_tag();
              end else begin
                u.op        = dis_pkg::UOP_FDIV;
                u.dest_fp   = 1'b1;
                u.dest_preg = alloc_fp_tag();
              end
            end
            default: begin // IQ_INT1
              int sel = int'(rv[51:47]) % 9;
              u.src1_en   = rv[52];
              u.src2_en   = rv[53];
              u.src1_preg = pick_src_int(ru);
              u.src2_preg = pick_src_int(rv);
              u.src1_busy = u.src1_en && sim_busy[u.src1_preg];
              u.src2_busy = u.src2_en && sim_busy[u.src2_preg];
              if (sel < 4) begin
                u.op        = dis_pkg::UOP_ADD;
                u.src1_is_pc = (sel == 3);
                u.dest_en   = rv[54];
                if (u.dest_en) u.dest_preg = alloc_int_tag();
              end else if (sel == 4) begin
                u.op        = dis_pkg::UOP_MUL;
                u.dest_en   = 1'b1;
                u.dest_preg = alloc_int_tag();
              end else if (sel == 5) begin
                u.op        = dis_pkg::UOP_I2F;
                u.dest_en   = 1'b1;
                u.dest_fp   = 1'b1;
                u.dest_preg = alloc_fp_tag();
              end else if (sel < 8) begin
                u.op        = dis_pkg::UOP_BR;
                u.dest_en   = 1'b0;
              end else begin
                u.op        = dis_pkg::UOP_JUMP;
                u.dest_en   = rv[54];
                if (u.dest_en) u.dest_preg = alloc_int_tag();
              end
            end
          endcase
          dis2iss_req_valid[dw_idx] = 1'b1;
          dis2iss_req_uop[dw_idx * DIS_ISS_UOP_W +: DIS_ISS_UOP_W] = u;
          tot_enq++;
        end
      end
    end
  endtask

  task automatic check_cycle(input int cyc);
    for (int q = 0; q < IQ_NUM; q++) begin
      if (new_ready_num[q] !== ref_ready_num[q]) begin
        nerr++;
        if (nerr <= 10)
          $display("MISMATCH cyc=%0d ready_num[%0d] new=%0d ref=%0d", cyc, q, new_ready_num[q], ref_ready_num[q]);
      end
    end
    if (new_valid !== ref_valid) begin
      nerr++;
      if (nerr <= 10)
        $display("MISMATCH cyc=%0d iss2prf_valid new=%b ref=%b", cyc, new_valid, ref_valid);
    end
    for (int p = 0; p < ISSUE_WIDTH; p++) begin
      if (ref_valid[p]) tot_iss++;
      if (new_uop[p] !== ref_uop[p]) begin
        nerr++;
        if (nerr <= 10)
          $display("MISMATCH cyc=%0d iss2prf_uop[%0d] v=%b new=%h ref=%h", cyc, p, ref_valid[p], new_uop[p], ref_uop[p]);
      end
      if (new_src1_byp[p] !== ref_src1_byp[p] || new_src2_byp[p] !== ref_src2_byp[p]) begin
        nerr++;
        if (nerr <= 10)
          $display("MISMATCH cyc=%0d byp[%0d] new=(%b,%b) ref=(%b,%b)", cyc, p,
                   new_src1_byp[p], new_src2_byp[p], ref_src1_byp[p], ref_src2_byp[p]);
      end
      if (new_spec_mask[p] !== ref_spec_mask[p]) begin
        nerr++;
        if (nerr <= 10)
          $display("MISMATCH cyc=%0d spec_mask[%0d] new=%b ref=%b", cyc, p, new_spec_mask[p], ref_spec_mask[p]);
      end
    end
    if (new_src1_lsubyp !== ref_src1_lsubyp || new_src2_lsubyp !== ref_src2_lsubyp) begin
      nerr++;
      if (nerr <= 10)
        $display("MISMATCH cyc=%0d lsubyp new=(%b,%b) ref=(%b,%b)", cyc,
                 new_src1_lsubyp, new_src2_lsubyp, ref_src1_lsubyp, ref_src2_lsubyp);
    end
    if (new_src1_wbbyp !== ref_src1_wbbyp || new_src2_wbbyp !== ref_src2_wbbyp) begin
      nerr++;
      if (nerr <= 10)
        $display("MISMATCH cyc=%0d wbbyp new=(%b,%b) ref=(%b,%b)", cyc,
                 new_src1_wbbyp, new_src2_wbbyp, ref_src1_wbbyp, ref_src2_wbbyp);
    end
    if (new_wake_valid !== ref_wake_valid) begin
      nerr++;
      if (nerr <= 10)
        $display("MISMATCH cyc=%0d wake_valid new=%b ref=%b", cyc, new_wake_valid, ref_wake_valid);
    end
    for (int k = 0; k < WAKE_NUM; k++) begin
      if (new_wake_valid[k] && (new_wake_preg[k] !== ref_wake_preg[k])) begin
        nerr++;
        if (nerr <= 10)
          $display("MISMATCH cyc=%0d wake_preg[%0d] new=%0d ref=%0d", cyc, k, new_wake_preg[k], ref_wake_preg[k]);
      end
    end
    if (new_cancel_valid !== ref_cancel_valid) begin
      nerr++;
      if (nerr <= 10)
        $display("MISMATCH cyc=%0d cancel_valid new=%b ref=%b", cyc, new_cancel_valid, ref_cancel_valid);
    end
    for (int k = 0; k < ALU_NUM; k++) begin
      if (new_cancel_valid[k] && (new_cancel_preg[k] !== ref_cancel_preg[k])) begin
        nerr++;
        if (nerr <= 10)
          $display("MISMATCH cyc=%0d cancel_preg[%0d] new=%0d ref=%0d", cyc, k, new_cancel_preg[k], ref_cancel_preg[k]);
      end
    end
  endtask

  initial begin
    rob_tail = '0;
    reset_model_state();
    drive_zero();
    rst_n = 1'b0;
    for (int c = 0; c < 4; c++) begin
      #1 clk = 1'b1;
      #1 clk = 1'b0;
    end
    rst_n = 1'b1;

    for (int c = 0; c < NVEC; c++) begin
      drive_cycle(c);
      #1; // settle combinational outputs before clock edge
      check_cycle(c);
      if (nerr >= 10) begin
        $display("isu_0cyc_eq FAIL: stopping early at cyc=%0d (%0d mismatches)", c, nerr);
        $fatal(1, "isu_0cyc_eq mismatch");
      end

      // Update mini-rename busy table & mini-LSU trackers from pre-edge outputs
      if (rob_bcast_flush) begin
        reset_model_state();
      end else begin
        for (int k = 0; k < WAKE_NUM; k++)
          if (ref_wake_valid[k] && ref_wake_preg[k] < PRF_IDX_WIDTH'(TAG_NUM))
            sim_busy[ref_wake_preg[k]] = 1'b0;
        for (int k = 0; k < 3*LSU_LDU_COUNT+2; k++)
          if (lsu2iss_wake_valid[k] && lsu2iss_wake_preg[k] < PRF_IDX_WIDTH'(TAG_NUM))
            sim_busy[lsu2iss_wake_preg[k]] = 1'b0;
        for (int k = 0; k < ALU_NUM; k++)
          if (ref_cancel_valid[k] && ref_cancel_preg[k] < PRF_IDX_WIDTH'(TAG_NUM))
            sim_busy[ref_cancel_preg[k]] = 1'b1;
        // Record newly issued loads (AGU ports 6..9) into ld_q
        for (int p = IQ_AGU_PORT_BASE; p < IQ_AGU_PORT_BASE + LSU_LDU_COUNT; p++) begin
          if (ref_valid[p] && (ref_uop[p].op == op_t'(dis_pkg::UOP_LOAD)) && ref_uop[p].dest_en) begin
            for (int s = 0; s < LD_Q_SZ; s++) begin
              if (!ld_q_v[s]) begin
                ld_q_v[s]    = 1'b1;
                ld_q_preg[s] = ref_uop[p].dest_preg;
                ld_q_age[s]  = '0;
                break;
              end
            end
          end
        end
        l1_v_d2 = l1_v_d1;
        l1_p_d2 = l1_p_d1;
        l1_v_d1 = lsu2iss_wake_valid[LSU_LDU_COUNT-1:0];
        for (int k = 0; k < LSU_LDU_COUNT; k++) begin
          l1_p_d1[k]  = lsu2iss_wake_preg[k];
          l2s_v_d1[k] = lsu2iss_l2spec_mask[k];
          l2s_p_d1[k] = lsu2iss_wake_preg[2*LSU_LDU_COUNT + k];
        end
        prev_grant_v = ref_valid;
        if (div_active) begin
          if (div_cnt == 4'd1 || dec_bcast_mispred) begin
            div_active = 1'b0;
            div_cnt    = '0;
          end else begin
            div_cnt = div_cnt - 4'd1;
          end
        end else if (ref_valid[1] && (ref_uop[1].op == op_t'(dis_pkg::UOP_DIV))) begin
          div_active = 1'b1;
          div_cnt    = 4'd4;
          div_dest   = ref_uop[1].dest_preg;
        end
      end

      clk = 1'b1;
      #1;
      clk = 1'b0;
    end

    if (nerr == 0) begin
      $display("isu_0cyc_eq PASS: %0d cycles, enq=%0d, issued=%0d, l1=%0d, l2=%0d, l3=%0d, wbp=%0d, rf_cn=%0d, lsu_cn=%0d, br_fl=%0d, 0 mismatches",
               NVEC, tot_enq, tot_iss, tot_l1_wk, tot_l2_wk, tot_l3_wk, tot_wbp_wk, tot_rf_cn, tot_lsu_cn, tot_br_fl);
    end else begin
      $display("isu_0cyc_eq FAIL: %0d mismatches", nerr);
      $fatal(1, "isu_0cyc_eq mismatch");
    end
    $finish;
  end

endmodule
`default_nettype wire
