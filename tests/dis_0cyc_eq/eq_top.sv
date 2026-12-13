// Full-module cycle-exact equivalence test: dispatch (rtl/dis-0cyc) vs ref_dispatch (main 2f1a3a2).
// Exercises all instruction types, AMO.RMW/LR/SC head-exclusivity, partial fire, backpressure,
// INT/FP busy table domains, intra-group RAW (incl. src3), wakeups, cancels, flush & mispred.
`default_nettype none

module eq_top
  import ttg_cfg_pkg::*;
  import dis_pkg::*;
  import ren_pkg::ren_out_uop_t;
#(
  parameter int NVEC = 200000
);

  logic clk;
  logic rst_n;
  initial begin
    clk = 1'b0;
    forever #5 clk = ~clk;
  end

  // Shared inputs to both DUT (new) and REF (2f1a3a2)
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

  // DUT outputs
  logic                          dut_ready;
  logic [DECODE_WIDTH-1:0]       dut_fire;
  logic                          dut_pmu_v [DECODE_WIDTH];
  dis_rob_uop_t                  dut_rob_uop [DECODE_WIDTH];
  logic [IQ_NUM*DECODE_WIDTH-1:0]               dut_iq_v;
  logic [IQ_NUM*DECODE_WIDTH*DIS_ISS_UOP_W-1:0] dut_iq_uop;
  logic [DECODE_WIDTH-1:0]       dut_st_req;
  logic [ROB_IDX_WIDTH-1:0]      dut_st_ridx [DECODE_WIDTH];
  logic [DECODE_WIDTH-1:0]       dut_st_rflg;
  logic [LSU_MDP_BITS-1:0]       dut_st_mdp [DECODE_WIDTH];
  logic [DECODE_WIDTH-1:0]       dut_ld_req;
  logic [5:0]                    dut_ld_idx [DECODE_WIDTH];
  logic [ROB_IDX_WIDTH-1:0]      dut_ld_ridx [DECODE_WIDTH];
  logic [DECODE_WIDTH-1:0]       dut_ld_rflg;
  logic [LSU_MDP_BITS-1:0]       dut_ld_mdp [DECODE_WIDTH];
  logic [31:0]                   dut_ld_pc [DECODE_WIDTH];

  // REF outputs
  logic                          ref_ready;
  logic [DECODE_WIDTH-1:0]       ref_fire;
  logic                          ref_pmu_v [DECODE_WIDTH];
  ref_dis_pkg::dis_rob_uop_t     ref_rob_uop [DECODE_WIDTH];
  logic [IQ_NUM*DECODE_WIDTH-1:0]               ref_iq_v;
  logic [IQ_NUM*DECODE_WIDTH*DIS_ISS_UOP_W-1:0] ref_iq_uop;
  logic [DECODE_WIDTH-1:0]       ref_st_req;
  logic [ROB_IDX_WIDTH-1:0]      ref_st_ridx [DECODE_WIDTH];
  logic [DECODE_WIDTH-1:0]       ref_st_rflg;
  logic [LSU_MDP_BITS-1:0]       ref_st_mdp [DECODE_WIDTH];
  logic [DECODE_WIDTH-1:0]       ref_ld_req;
  logic [5:0]                    ref_ld_idx [DECODE_WIDTH];
  logic [ROB_IDX_WIDTH-1:0]      ref_ld_ridx [DECODE_WIDTH];
  logic [DECODE_WIDTH-1:0]       ref_ld_rflg;
  logic [LSU_MDP_BITS-1:0]       ref_ld_mdp [DECODE_WIDTH];
  logic [31:0]                   ref_ld_pc [DECODE_WIDTH];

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
    .dis2ren_ready(dut_ready), .dis2rob_dis_fire(dut_fire), .pmu_slot_valid(dut_pmu_v),
    .dis2rob_uop(dut_rob_uop), .dis2iss_req_valid(dut_iq_v), .dis2iss_req_uop(dut_iq_uop),
    .dis2lsu_alloc_req(dut_st_req), .dis2lsu_rob_idx(dut_st_ridx), .dis2lsu_rob_flag(dut_st_rflg),
    .dis2lsu_stq_mdp(dut_st_mdp),
    .dis2lsu_ldq_alloc_req(dut_ld_req), .dis2lsu_ldq_idx(dut_ld_idx), .dis2lsu_ldq_rob_idx(dut_ld_ridx),
    .dis2lsu_ldq_rob_flag(dut_ld_rflg), .dis2lsu_ldq_mdp(dut_ld_mdp), .dis2lsu_ldq_pc(dut_ld_pc)
  );

  ref_dispatch u_ref (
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
    .dis2ren_ready(ref_ready), .dis2rob_dis_fire(ref_fire), .pmu_slot_valid(ref_pmu_v),
    .dis2rob_uop(ref_rob_uop), .dis2iss_req_valid(ref_iq_v), .dis2iss_req_uop(ref_iq_uop),
    .dis2lsu_alloc_req(ref_st_req), .dis2lsu_rob_idx(ref_st_ridx), .dis2lsu_rob_flag(ref_st_rflg),
    .dis2lsu_stq_mdp(ref_st_mdp),
    .dis2lsu_ldq_alloc_req(ref_ld_req), .dis2lsu_ldq_idx(ref_ld_idx), .dis2lsu_ldq_rob_idx(ref_ld_ridx),
    .dis2lsu_ldq_rob_flag(ref_ld_rflg), .dis2lsu_ldq_mdp(ref_ld_mdp), .dis2lsu_ldq_pc(ref_ld_pc)
  );

  // Deterministic PRNG (xorshift64*)
  logic [63:0] rng;
  function automatic logic [63:0] next_rng();
    logic [63:0] x;
    x = rng;
    x ^= x >> 12;
    x ^= x << 25;
    x ^= x >> 27;
    rng = x;
    return x * 64'h2545_f491_4f6c_dd1d;
  endfunction

  function automatic logic [PRF_IDX_WIDTH-1:0] rand_int_preg();
    logic [63:0] r;
    r = next_rng();
    // Mix hot small tags (0..31) with full 0..255 range to maximize RAW / wakeup / cancel collisions
    return (r[3:0] < 4'd10) ? PRF_IDX_WIDTH'(r[8:4]) : PRF_IDX_WIDTH'(r[11:4]);
  endfunction

  function automatic logic [PRF_IDX_WIDTH-1:0] rand_fp_preg();
    logic [63:0] r;
    int unsigned off;
    r = next_rng();
    off = (r[3:0] < 4'd10) ? int'(r[7:4]) : (int'(r[15:4]) % FPRF_NUM);
    return PRF_IDX_WIDTH'(FP_TAG_BASE + off);
  endfunction

  function automatic ren_out_uop_t make_rand_uop(input int mode);
    ren_out_uop_t u;
    logic [63:0]  r0, r1, r2;
    int           kind;
    inst_type_e   t;
    logic [4:0]   amo_op;
    logic [2:0]   fp_c;
    u  = '0;
    r0 = next_rng();
    r1 = next_rng();
    r2 = next_rng();

    // Pick instruction class with boosted coverage for AMO / STORE / LOAD / FP / BR / CSR / WFI
    if (mode == 1)      kind = int'(r0[3:0]);      // heavy AMO / memory / serialize stress
    else if (mode == 2) kind = 10 + (int'(r0[3:0]) % 6); // heavy FP / FMA / I2F stress
    else                kind = int'(r0[4:0]) % 22;

    amo_op = 5'd0;
    fp_c   = FPC_NONE;
    case (kind)
      0:  t = INST_ADD;
      1:  t = INST_ADD;
      2:  t = INST_LOAD;
      3:  t = INST_STORE;
      4:  t = INST_BR;
      5:  t = INST_JAL;
      6:  t = INST_JALR;
      7:  t = INST_MUL;
      8:  t = INST_DIV;
      9:  t = INST_NOP;
      10: begin t = INST_AMO; amo_op = AMO_LR; end
      11: begin t = INST_AMO; amo_op = AMO_SC; end
      12: begin t = INST_AMO; amo_op = AMO_SWAP; end
      13: begin t = INST_AMO; amo_op = 5'b00000; end // AMOADD (RMW)
      14: begin t = INST_FPOP; fp_c = FPC_FMA; end
      15: begin t = INST_FPOP; fp_c = FPC_FDIV; end
      16: begin t = INST_FPOP; fp_c = FPC_MISC; end
      17: begin t = INST_FPOP; fp_c = FPC_I2F; end
      18: t = INST_CSR;
      19: t = INST_WFI;
      20: t = (r0[8]) ? INST_FENCE : INST_FENCE_I;
      default: t = r0[9] ? (r0[10] ? INST_MRET : INST_SRET)
                         : (r0[10] ? INST_ECALL : (r0[11] ? INST_EBREAK : INST_SFENCE_VMA));
    endcase

    u.inst_type       = 5'(t);
    u.diag_val        = {32'd0, r1[31:0]};  // architectural contract: upper 32b always 0
    u.dest_areg       = r1[37:32];
    u.src1_areg       = r1[43:38];
    u.ftq_idx         = r1[49:44];
    u.ftq_offset      = r1[53:50];
    u.ftq_is_last     = r1[54];
    u.func3           = r1[57:55];
    u.func7           = (t == INST_AMO) ? {amo_op, r1[59:58]} : r2[6:0];
    u.imm             = r2[38:7];
    u.csr_idx         = (r2[41:39] == 3'd0) ? CSR_IDX_WIDTH'(r2[43:42]) : r2[50:39];
    u.is_atomic       = (t == INST_AMO);
    u.src1_is_pc      = (t == INST_ADD) && r2[51];
    u.src2_is_imm     = r2[52];
    u.is_word         = r2[53];
    u.page_fault_inst = (r2[59:54] == 6'd1);
    u.pf_inst_hi      = r2[60];
    u.illegal_inst    = (r2[59:54] == 6'd2);
    u.fp_cls          = fp_c;

    // Domain-consistent FP flags & physical register tags
    u.dest_en = (t != INST_STORE) && (t != INST_BR) && (t != INST_NOP) && (t != INST_WFI) && r0[16];
    u.src1_en = r0[17];
    u.src2_en = r0[18];
    u.src3_en = (t == INST_FPOP) && (fp_c == FPC_FMA) && r0[19];

    u.dest_fp = ((t == INST_FPOP) && (fp_c == FPC_FMA || fp_c == FPC_FDIV || fp_c == FPC_I2F ||
                 (fp_c == FPC_MISC && r0[20]))) ||
                ((t == INST_LOAD) && r0[21]);
    u.src1_fp = (t == INST_FPOP) && (fp_c != FPC_I2F);
    u.src2_fp = ((t == INST_FPOP) && (fp_c != FPC_I2F)) || ((t == INST_STORE) && r0[22]);

    // Ensure me_elim only occurs on plain INT ADD (no dest write in busy_table)
    u.me_elim = (t == INST_ADD) && !u.dest_fp && !u.src1_fp && (r0[25:23] == 3'd1);

    u.dest_preg = u.dest_fp ? rand_fp_preg() : rand_int_preg();
    u.src1_preg = u.src1_fp ? rand_fp_preg() : rand_int_preg();
    u.src2_preg = u.src2_fp ? rand_fp_preg() : rand_int_preg();
    u.src3_preg = rand_fp_preg();  // always FP domain
    return u;
  endfunction

  // Coverage counters
  longint unsigned cov_cycles;
  longint unsigned cov_fired_uops;
  longint unsigned cov_amo_rmw;
  longint unsigned cov_amo_lr;
  longint unsigned cov_amo_sc;
  longint unsigned cov_stores;
  longint unsigned cov_loads;
  longint unsigned cov_fma_src3;
  longint unsigned cov_me_elim;
  longint unsigned cov_partial_fire;
  longint unsigned cov_flushes;
  longint unsigned cov_mismatches;

  task automatic drive_inputs(input int cyc);
    logic [63:0] r;
    int mode;
    r = next_rng();
    mode = (cyc % 10 < 3) ? 1 : ((cyc % 10 < 5) ? 2 : 0);

    // Sparse / dense / empty ren2dis_valid patterns
    if (r[2:0] == 3'd0)      ren2dis_valid = '0;
    else if (r[2:0] <= 3'd3) ren2dis_valid = 8'hff;
    else                     ren2dis_valid = r[10:3];

    ren2dis_uop_is_rvc = r[18:11];
    for (int i = 0; i < DECODE_WIDTH; i++) begin
      logic [63:0] ri;
      ri = next_rng();
      ren2dis_uop[i]     = make_rand_uop(mode);
      ren2dis_uop_mdp[i] = ri[LSU_MDP_BITS-1:0];
      ren2dis_uop_pc[i]  = ri[47:16];
    end

    // Architectural contract: rob_free >= 8 (RenLog guarantees $countones(inst_valid) <= rob_free)
    r = next_rng();
    rob2dis_ready    = (r[3:0] != 4'd0);
    rob2dis_empty    = (r[6:4] == 3'd0) || (mode == 1 && r[7]);
    rob2dis_stall    = (r[11:8] == 4'd0);
    rob2dis_enq_idx  = r[19:12];
    rob2dis_rob_flag = r[20];
    rob2dis_free     = (ROB_IDX_WIDTH+1)'(8 + (int'(r[28:21]) % (ROB_NUM - 7)));

    // ISU ready_num capped at real EW = {4, 6, 4, 4, 4}
    r = next_rng();
    for (int q = 0; q < IQ_NUM; q++) begin
      int ew;
      ew = dis_iq_enq_w(q);
      iss2dis_ready_num[q] = IQ_READY_NUM_WIDTH'(int'(r[q*4 +: 4]) % (ew + 1));
    end

    // LSU queues & unique ldq_alloc_idx
    r = next_rng();
    lsu2dis_stq_tail      = r[5:0];
    lsu2dis_stq_tail_flag = r[6];
    lsu2dis_stq_free      = (r[9:7] == 3'd0) ? 7'(r[12:10]) : 7'(int'(r[19:13]) % (STQ_SIZE + 1));
    lsu2dis_ldq_free      = (r[22:20] == 3'd0) ? 7'(r[25:23]) : 7'(int'(r[32:26]) % (LDQ_SIZE + 1));
    for (int i = 0; i < DECODE_WIDTH; i++) begin
      lsu2dis_ldq_alloc_idx[i] = 6'((int'(r[38:33]) + i * 7) & 63);
    end

    // Wakeups (respecting INT-only channels [WAKE_MUL_BASE..WAKE_FP_BASE-1])
    r = next_rng();
    for (int w = 0; w < MAX_WAKEUP_PORTS; w++) begin
      logic [63:0] rw;
      rw = next_rng();
      iss_awake_wake_valid[w] = (rw[2:0] == 3'd0);
      if (w >= WAKE_MUL_BASE && w < WAKE_FP_BASE)
        iss_awake_wake_preg[w] = rand_int_preg();
      else
        iss_awake_wake_preg[w] = rw[3] ? rand_fp_preg() : rand_int_preg();
    end
    for (int w = 0; w < NUM_LSU_WAKE; w++) begin
      logic [63:0] rw;
      rw = next_rng();
      lsu2iss_wake_valid[w] = (rw[2:0] == 3'd0);
      lsu2iss_wake_preg[w]  = rw[3] ? rand_fp_preg() : rand_int_preg();
    end
    // Cancels (ALU cancel INT-only; LSU cancel INT or FP)
    for (int a = 0; a < ALU_NUM; a++) begin
      logic [63:0] rc;
      rc = next_rng();
      iss_awake_cancel_valid[a] = (rc[3:0] == 4'd0);
      iss_awake_cancel_preg[a]  = rand_int_preg();
    end
    for (int k = 0; k < LSU_LDU_COUNT; k++) begin
      logic [63:0] rc;
      rc = next_rng();
      lsu2iss_cancel_valid[k] = (rc[3:0] == 4'd0);
      lsu2iss_cancel_preg[k]  = rc[4] ? rand_fp_preg() : rand_int_preg();
    end

    rob_bcast_flush   = (r[45:40] == 6'd1);
    dec_bcast_mispred = (r[51:46] == 6'd1);
  endtask

  task automatic check_outputs(input int cyc);
    if (dut_ready !== ref_ready) begin
      $display("FAIL cyc=%0d: dis2ren_ready dut=%b ref=%b", cyc, dut_ready, ref_ready);
      cov_mismatches++;
    end
    if (dut_fire !== ref_fire) begin
      $display("FAIL cyc=%0d: dis2rob_dis_fire dut=%b ref=%b", cyc, dut_fire, ref_fire);
      cov_mismatches++;
    end
    for (int i = 0; i < DECODE_WIDTH; i++) begin
      if (dut_pmu_v[i] !== ref_pmu_v[i]) begin
        $display("FAIL cyc=%0d: pmu_slot_valid[%0d] dut=%b ref=%b", cyc, i, dut_pmu_v[i], ref_pmu_v[i]);
        cov_mismatches++;
      end
      if (dut_fire[i]) begin
        if (dut_rob_uop[i] !== ref_rob_uop[i]) begin
          $display("FAIL cyc=%0d: dis2rob_uop[%0d] mismatch!\n  dut=%h\n  ref=%h",
                   cyc, i, dut_rob_uop[i], ref_rob_uop[i]);
          cov_mismatches++;
        end
      end
    end
    if (dut_iq_v !== ref_iq_v) begin
      $display("FAIL cyc=%0d: dis2iss_req_valid dut=%h ref=%h", cyc, dut_iq_v, ref_iq_v);
      cov_mismatches++;
    end
    for (int q = 0; q < IQ_NUM; q++) begin
      for (int s = 0; s < DECODE_WIDTH; s++) begin
        int idx;
        idx = q * DECODE_WIDTH + s;
        if (dut_iq_v[idx]) begin
          logic [DIS_ISS_UOP_W-1:0] du, ru;
          du = dut_iq_uop[idx * DIS_ISS_UOP_W +: DIS_ISS_UOP_W];
          ru = ref_iq_uop[idx * DIS_ISS_UOP_W +: DIS_ISS_UOP_W];
          if (du !== ru) begin
            $display("FAIL cyc=%0d: dis2iss_req_uop[q=%0d,s=%0d] mismatch!\n  dut=%h\n  ref=%h",
                     cyc, q, s, du, ru);
            cov_mismatches++;
          end
        end
      end
    end
    if (dut_st_req !== ref_st_req) begin
      $display("FAIL cyc=%0d: dis2lsu_alloc_req dut=%b ref=%b", cyc, dut_st_req, ref_st_req);
      cov_mismatches++;
    end
    for (int k = 0; k < DECODE_WIDTH; k++) begin
      if (dut_st_req[k]) begin
        if (dut_st_ridx[k] !== ref_st_ridx[k] || dut_st_rflg[k] !== ref_st_rflg[k] ||
            dut_st_mdp[k]  !== ref_st_mdp[k]) begin
          $display("FAIL cyc=%0d: dis2lsu_st[%0d] mismatch dut=(%h,%b,%h) ref=(%h,%b,%h)",
                   cyc, k, dut_st_ridx[k], dut_st_rflg[k], dut_st_mdp[k],
                   ref_st_ridx[k], ref_st_rflg[k], ref_st_mdp[k]);
          cov_mismatches++;
        end
      end
    end
    if (dut_ld_req !== ref_ld_req) begin
      $display("FAIL cyc=%0d: dis2lsu_ldq_alloc_req dut=%b ref=%b", cyc, dut_ld_req, ref_ld_req);
      cov_mismatches++;
    end
    for (int k = 0; k < DECODE_WIDTH; k++) begin
      if (dut_ld_req[k]) begin
        if (dut_ld_idx[k]  !== ref_ld_idx[k]  || dut_ld_ridx[k] !== ref_ld_ridx[k] ||
            dut_ld_rflg[k] !== ref_ld_rflg[k] || dut_ld_mdp[k]  !== ref_ld_mdp[k]  ||
            dut_ld_pc[k]   !== ref_ld_pc[k]) begin
          $display("FAIL cyc=%0d: dis2lsu_ld[%0d] mismatch dut=(%h,%h,%b,%h,%h) ref=(%h,%h,%b,%h,%h)",
                   cyc, k, dut_ld_idx[k], dut_ld_ridx[k], dut_ld_rflg[k], dut_ld_mdp[k], dut_ld_pc[k],
                   ref_ld_idx[k], ref_ld_ridx[k], ref_ld_rflg[k], ref_ld_mdp[k], ref_ld_pc[k]);
          cov_mismatches++;
        end
      end
    end

    // Track coverage
    cov_cycles++;
    if (rob_bcast_flush || dec_bcast_mispred) cov_flushes++;
    if ((dut_fire != '0) && !dut_ready) cov_partial_fire++;
    for (int i = 0; i < DECODE_WIDTH; i++) begin
      if (dut_fire[i]) begin
        cov_fired_uops++;
        if (dut_rob_uop[i].expect_mask == '0) cov_me_elim++;
        if (inst_type_e'(dut_rob_uop[i].itype) == INST_AMO) begin
          if (dut_rob_uop[i].is_amo_lr) cov_amo_lr++;
          else if (dut_rob_uop[i].expect_mask == (CPLT_G0 | CPLT_G2)) cov_amo_sc++;
          else cov_amo_rmw++;
        end
      end
    end
    cov_stores += longint'($countones(dut_st_req));
    cov_loads  += longint'($countones(dut_ld_req));
    for (int s = 0; s < DECODE_WIDTH; s++) begin
      if (dut_iq_v[IQ_FP * DECODE_WIDTH + s]) begin
        dis_iss_uop_t fu;
        fu = dis_iss_uop_t'(dut_iq_uop[(IQ_FP * DECODE_WIDTH + s) * DIS_ISS_UOP_W +: DIS_ISS_UOP_W]);
        if (fu.src3_en) cov_fma_src3++;
      end
    end

    if (cov_mismatches >= 10) begin
      $display("ABORTING after %0d mismatches at cycle %0d", cov_mismatches, cyc);
      $fatal(1);
    end
  endtask

  initial begin
    // Initialize PRNG & coverage counters
    rng              = 64'h9e37_79b9_7f4a_7c15;
    cov_cycles       = 0;
    cov_fired_uops   = 0;
    cov_amo_rmw      = 0;
    cov_amo_lr       = 0;
    cov_amo_sc       = 0;
    cov_stores       = 0;
    cov_loads        = 0;
    cov_fma_src3     = 0;
    cov_me_elim      = 0;
    cov_partial_fire = 0;
    cov_flushes      = 0;
    cov_mismatches   = 0;
    // Reset sequence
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
    rob2dis_enq_idx = '0; rob2dis_free = (ROB_IDX_WIDTH+1)'(ROB_NUM); rob2dis_rob_flag = 1'b0;
    for (int q = 0; q < IQ_NUM; q++) iss2dis_ready_num[q] = IQ_READY_NUM_WIDTH'(dis_iq_enq_w(q));
    lsu2dis_stq_tail = '0; lsu2dis_stq_tail_flag = 1'b0;
    lsu2dis_stq_free = 7'(STQ_SIZE); lsu2dis_ldq_free = 7'(LDQ_SIZE);
    iss_awake_wake_valid = '0; iss_awake_cancel_valid = '0;
    lsu2iss_wake_valid = '0; lsu2iss_cancel_valid = '0;
    for (int w = 0; w < MAX_WAKEUP_PORTS; w++) iss_awake_wake_preg[w] = '0;
    for (int a = 0; a < ALU_NUM; a++) iss_awake_cancel_preg[a] = '0;
    for (int w = 0; w < NUM_LSU_WAKE; w++) lsu2iss_wake_preg[w] = '0;
    for (int k = 0; k < LSU_LDU_COUNT; k++) lsu2iss_cancel_preg[k] = '0;
    rob_bcast_flush = 1'b0; dec_bcast_mispred = 1'b0;

    repeat (5) @(posedge clk);
    @(negedge clk);
    rst_n = 1'b1;

    for (int cyc = 0; cyc < NVEC; cyc++) begin
      drive_inputs(cyc);
      #1;
      check_outputs(cyc);
      @(posedge clk);
      @(negedge clk);
    end

    if (cov_mismatches != 0) begin
      $display("dis_0cyc_eq FAILED: mismatches=%0d", cov_mismatches);
      $fatal(1);
    end
    if (cov_amo_rmw == 0 || cov_amo_lr == 0 || cov_amo_sc == 0 || cov_fma_src3 == 0 ||
        cov_partial_fire == 0 || cov_me_elim == 0 || cov_flushes == 0) begin
      $display("dis_0cyc_eq FAILED: insufficient coverage (rmw=%0d lr=%0d sc=%0d fma3=%0d pf=%0d me=%0d fl=%0d)",
               cov_amo_rmw, cov_amo_lr, cov_amo_sc, cov_fma_src3, cov_partial_fire, cov_me_elim, cov_flushes);
      $fatal(1);
    end
    $display("dis_0cyc_eq PASS: cycles=%0d mismatches=0 fired=%0d ld=%0d st=%0d amo_rmw=%0d amo_lr=%0d amo_sc=%0d fma_src3=%0d me_elim=%0d partial_fire=%0d flushes=%0d",
             cov_cycles, cov_fired_uops, cov_loads, cov_stores, cov_amo_rmw, cov_amo_lr, cov_amo_sc,
             cov_fma_src3, cov_me_elim, cov_partial_fire, cov_flushes);
    $finish;
  end

endmodule

`default_nettype wire
