// Focused equivalence & directed boundary test for P0-3 (Wall B):
//   1. prf_bank_arb: 200k randomized vectors vs golden sequential model (bank_rd_lo/hi, rd_sel, req_ok)
//   2. isu_wb_gate:  100k randomized cycles (with LSU cancel_valid & flush) vs golden WbBusy ring
//   3. isu_fp_gate:  100k randomized cycles (with LSU cancel_valid & flush) vs golden FpWbBusy ring
//   4. isu directed: verifies prf2iss_rf_cancel decoupling on div_busy_eff (no deadlock on next cycle),
//                    LSU cancel same-cycle div_busy release, and wb_gate conservative hold on MUL rf_cancel.
// Supports -DFAULT_INJECT=1..4 to confirm each check catches injected faults (rc=1).
`default_nettype none

module eq_top
  import ttg_cfg_pkg::*;
  import dis_pkg::*;
  import isu_pkg::*;
#(
  parameter int NVEC_ARB = 200000,
  parameter int NCYC_WB  = 100000,
  parameter int NCYC_FP  = 100000
);
`ifndef FAULT_INJECT
  localparam int FI = 0;
`else
  localparam int FI = `FAULT_INJECT;
`endif

  // =========================================================================
  // 1. prf_bank_arb randomized equivalence (Wave 4E Rec-F: K=4 + partitioned dedup)
  // =========================================================================
  localparam int NREQ     = 19;
  localparam int NBANK    = PRF_BANK_NUM;
  localparam int K        = PRF_BANK_RD_PORTS;
  localparam int PAIR_N   = 2 * ALU_NUM;
  localparam int AGU_N    = LSU_AGU_COUNT;
  localparam int INT_W    = $clog2(PRF_NUM);
  localparam int BANK_W   = $clog2(NBANK);
  localparam int ROW_W    = INT_W - BANK_W;
  localparam int ROW_LO_W = ROW_W / 2;
  localparam int ROW_HI_W = ROW_W - ROW_LO_W;
  localparam int ROW_LO_N = 1 << ROW_LO_W;
  localparam int ROW_HI_N = 1 << ROW_HI_W;

  localparam int N_AGU_EQ = AGU_N * (AGU_N - 1) / 2;

  logic [NREQ-1:0]                     arb_req_valid;
  logic [INT_W-1:0]                    arb_req_preg   [NREQ];
  logic [NREQ-1:0][NBANK-1:0]          arb_req_bank_oh;
  logic [PAIR_N/2-1:0]                 arb_pair_eq;
  logic [N_AGU_EQ-1:0]                 arb_agu_dup_cmp;
  logic                                arb_std_dup_cmp;
  logic [NBANK-1:0][NREQ-1:PAIR_N]     arb_int_b_uniq;
  logic [NBANK-1:0][PAIR_N/2-1:0]      arb_int_pr_p1;
  logic [NBANK-1:0][PAIR_N/2-1:0]      arb_int_pr_p2;
  logic [NBANK*K*ROW_LO_N-1:0]         arb_bank_rd_lo;
  logic [NBANK*K*ROW_HI_N-1:0]         arb_bank_rd_hi;
  logic [NBANK*K-1:0]                  arb_rd_sel     [NREQ];
  logic [NREQ-1:0]                     arb_req_ok;

  always_comb begin
    for (int r = 0; r < NREQ; r++)
      for (int b = 0; b < NBANK; b++)
        arb_req_bank_oh[r][b] = (arb_req_preg[r][BANK_W-1:0] == BANK_W'(b));
    for (int k = 0; k < PAIR_N / 2; k++)
      arb_pair_eq[k] = (arb_req_preg[2*k] == arb_req_preg[2*k + 1]);
    for (int a = 1; a < AGU_N; a++) begin
      for (int m = 0; m < a; m++) begin
        arb_agu_dup_cmp[a * (a - 1) / 2 + m] =
          arb_req_valid[PAIR_N + m] && (arb_req_preg[PAIR_N + m] == arb_req_preg[PAIR_N + a]);
      end
    end
    arb_std_dup_cmp = arb_req_valid[PAIR_N + AGU_N] &&
                      (arb_req_preg[PAIR_N + AGU_N] == arb_req_preg[PAIR_N + AGU_N + 1]);
    for (int b = 0; b < NBANK; b++) begin
      for (int k = 0; k < PAIR_N / 2; k++) begin
        logic b0, b1;
        b0 = arb_req_valid[2*k]     & arb_req_bank_oh[2*k][b];
        b1 = arb_req_valid[2*k + 1] & arb_req_bank_oh[2*k + 1][b];
        arb_int_pr_p1[b][k] = b0 | b1;
        arb_int_pr_p2[b][k] = b0 & b1 & ~arb_pair_eq[k];
      end
      for (int a = 0; a < AGU_N; a++) begin
        logic dup_a;
        dup_a = 1'b0;
        for (int m = 0; m < a; m++) dup_a |= arb_agu_dup_cmp[a * (a - 1) / 2 + m];
        arb_int_b_uniq[b][PAIR_N + a] = arb_req_valid[PAIR_N + a] & arb_req_bank_oh[PAIR_N + a][b] & ~dup_a;
      end
      arb_int_b_uniq[b][PAIR_N + AGU_N]     = arb_req_valid[PAIR_N + AGU_N] & arb_req_bank_oh[PAIR_N + AGU_N][b];
      arb_int_b_uniq[b][PAIR_N + AGU_N + 1] = arb_req_valid[PAIR_N + AGU_N + 1] &
                                              arb_req_bank_oh[PAIR_N + AGU_N + 1][b] & ~arb_std_dup_cmp;
    end
  end

  prf_bank_arb #(.NREQ(NREQ), .NBANK(NBANK), .K(K), .PAIR_N(PAIR_N), .AGU_N(AGU_N)) u_arb (
    .req_valid       (arb_req_valid),
    .req_preg        (arb_req_preg),
    .req_bank_oh     (arb_req_bank_oh),
    .pair_eq         (arb_pair_eq),
    .pre_agu_dup_cmp (arb_agu_dup_cmp),
    .pre_std_dup_cmp (arb_std_dup_cmp),
    .pre_int_b_uniq  (arb_int_b_uniq),
    .pre_int_pr_p1   (arb_int_pr_p1),
    .pre_int_pr_p2   (arb_int_pr_p2),
    .bank_rd_lo      (arb_bank_rd_lo),
    .bank_rd_hi      (arb_bank_rd_hi),
    .rd_sel          (arb_rd_sel),
    .req_ok          (arb_req_ok)
  );

  function automatic int arb_dup_group(int r);
    if (r < PAIR_N)         return r / 2;
    if (r < PAIR_N + AGU_N) return PAIR_N / 2;
    return (PAIR_N / 2) + 1;
  endfunction

  logic [ROW_LO_N-1:0] arb_ref_lo   [NBANK][K];
  logic [ROW_HI_N-1:0] arb_ref_hi   [NBANK][K];
  logic [NBANK*K-1:0]  arb_ref_sel  [NREQ];
  logic [NREQ-1:0]     arb_ref_ok;

  always_comb begin
    int n_granted [NBANK];
    bit granted   [NREQ];
    int grant_slot[NREQ];
    for (int b = 0; b < NBANK; b++) begin
      n_granted[b] = 0;
      for (int k = 0; k < K; k++) begin
        arb_ref_lo[b][k] = '0;
        arb_ref_hi[b][k] = '0;
      end
    end
    for (int r = 0; r < NREQ; r++) begin
      arb_ref_sel[r] = '0;
      arb_ref_ok[r]  = 1'b1;
      granted[r]     = 1'b0;
      grant_slot[r]  = 0;
    end
    for (int r = 0; r < NREQ; r++) begin
      if (arb_req_valid[r]) begin
        int b, g, slot;
        logic [ROW_W-1:0] row;
        bit is_dup, dup_granted;
        b           = int'(arb_req_preg[r][BANK_W-1:0]);
        row         = arb_req_preg[r][INT_W-1:BANK_W];
        g           = arb_dup_group(r);
        is_dup      = 1'b0;
        dup_granted = 1'b0;
        slot        = 0;
        for (int j = 0; j < r; j++) begin
          if (arb_req_valid[j] && (arb_dup_group(j) == g) && (arb_req_preg[j] == arb_req_preg[r])) begin
            is_dup      = 1'b1;
            dup_granted = granted[j];
            slot        = grant_slot[j];
            break;
          end
        end
        if (is_dup) begin
          granted[r]    = dup_granted;
          grant_slot[r] = slot;
          if (dup_granted) arb_ref_sel[r][b * K + slot] = 1'b1;
          else             arb_ref_ok[r] = 1'b0;
        end else if (n_granted[b] < K) begin
          slot = n_granted[b];
          arb_ref_lo[b][slot]          = ROW_LO_N'(1) << row[ROW_LO_W-1:0];
          arb_ref_hi[b][slot]          = ROW_HI_N'(1) << row[ROW_LO_W +: ROW_HI_W];
          arb_ref_sel[r][b * K + slot] = 1'b1;
          n_granted[b]                 = n_granted[b] + 1;
          granted[r]                   = 1'b1;
          grant_slot[r]                = slot;
        end else begin
          arb_ref_ok[r] = 1'b0;
          granted[r]    = 1'b0;
        end
      end
    end
  end

  // =========================================================================
  // 2. isu_wb_gate randomized equivalence (with LSU cancel_valid & flush)
  // =========================================================================
  logic                     clk, rst_n;
  logic                     wb_flush;
  logic [LSU_LDU_COUNT-1:0] wb_cancel_valid;
  logic [WB_NCLS-1:0]       wb_cls_1h [ISSUE_WIDTH];
  logic [ISSUE_WIDTH-1:0]   wb_reserve;
  logic [LSU_LDU_COUNT-1:0] wb_spec_mask [ISSUE_WIDTH];
  logic [WB_NCLS-1:0]       wb_cls_free [ISSUE_WIDTH];

  isu_wb_gate u_wb (
    .clk               (clk),
    .rst_n             (rst_n),
    .flush_all         (wb_flush),
    .cancel_valid      (wb_cancel_valid),
    .cls_1h            (wb_cls_1h),
    .reserve           (wb_reserve),
    .reserve_spec_mask (wb_spec_mask),
    .cls_free          (wb_cls_free)
  );

  // =========================================================================
  // 3. isu_fp_gate randomized equivalence (with LSU cancel_valid & flush)
  // =========================================================================
  localparam int NC = FP_REQ_UNITS;
  logic                     fp_flush;
  logic [LSU_LDU_COUNT-1:0] fp_cancel_valid;
  logic [NC-1:0]            fp_cand_valid, fp_cand_fpw, fp_cand_f1, fp_gate_ok;
  logic [LSU_LDU_COUNT-1:0] fp_cand_spec_mask [NC];
  logic [WB_NCLS-1:0]       fp_cand_cls_1h [NC];
  logic [6:0]               fp_free1_cls;

  always_comb begin
    for (int k = 0; k < NC; k++)
      fp_cand_f1[k] = |(fp_cand_cls_1h[k][10:4] & fp_free1_cls);
  end

  isu_fp_gate #(.NC(NC)) u_fp (
    .clk            (clk),
    .rst_n          (rst_n),
    .flush_all      (fp_flush),
    .cancel_valid   (fp_cancel_valid),
    .cand_valid     (fp_cand_valid),
    .cand_fpw       (fp_cand_fpw),
    .cand_spec_mask (fp_cand_spec_mask),
    .cand_cls_1h    (fp_cand_cls_1h),
    .cand_f1        (fp_cand_f1),
    .fp_free1_cls   (fp_free1_cls),
    .gate_ok        (fp_gate_ok)
  );

  // =========================================================================
  // 4. Full isu directed boundary test (div_busy_eff & wb_gate rf_cancel cut)
  // =========================================================================
  logic [IQ_NUM*IQ_DISPATCH_WIDTH-1:0]               isu_dis_v;
  logic [IQ_NUM*IQ_DISPATCH_WIDTH*DIS_ISS_UOP_W-1:0] isu_dis_uop;
  logic [3*LSU_LDU_COUNT+1:0]                        isu_lsu_wk_v;
  logic [PRF_IDX_WIDTH-1:0]                          isu_lsu_wk_p [3*LSU_LDU_COUNT+2];
  logic [LSU_LDU_COUNT-1:0]                          isu_lsu_l2spec;
  logic [LSU_LDU_COUNT-1:0]                          isu_lsu_cn_v;
  logic [PRF_IDX_WIDTH-1:0]                          isu_lsu_cn_p [LSU_LDU_COUNT];
  logic [LSU_RQ_IDX_WIDTH:0]                         isu_lsu_rq_act;
  logic [LSU_LOAD_WB_WIDTH-1:0]                      isu_prf_wk_v;
  logic [PRF_IDX_WIDTH-1:0]                          isu_prf_wk_p [LSU_LOAD_WB_WIDTH];
  logic [ISSUE_WIDTH-1:0]                            isu_rf_cn;
  logic                                              isu_div_wb_in2, isu_div_wk_v;
  logic [PRF_IDX_WIDTH-1:0]                          isu_div_wk_p;
  logic [3:0]                                        isu_inflight_ld;
  logic                                              isu_flush, isu_hi_v, isu_mispred, isu_redir_fl;
  logic [ROB_IDX_WIDTH-1:0]                          isu_hi_rob, isu_redir_rob;
  logic [READY_NUM_W-1:0]                            isu_rdy_num [IQ_NUM];
  logic [ISSUE_WIDTH-1:0]                            isu_iss_v;
  isu_uop_t                                          isu_iss_uop [ISSUE_WIDTH];
  logic [ALU_NUM-1:0]                                isu_byp1 [ISSUE_WIDTH], isu_byp2 [ISSUE_WIDTH];
  logic [ISSUE_WIDTH-1:0]                            isu_lsubyp1, isu_lsubyp2, isu_wbbyp1, isu_wbbyp2;
  logic [LSU_LDU_COUNT-1:0]                          isu_spec_m [ISSUE_WIDTH];
  logic [WAKE_NUM-1:0]                               isu_aw_v;
  logic [PRF_IDX_WIDTH-1:0]                          isu_aw_p [WAKE_NUM];
  logic [ALU_NUM-1:0]                                isu_aw_cn_v;
  logic [PRF_IDX_WIDTH-1:0]                          isu_aw_cn_p [ALU_NUM];

  isu u_isu (
    .clk(clk), .rst_n(rst_n),
    .dis2iss_req_valid(isu_dis_v), .dis2iss_req_uop(isu_dis_uop),
    .lsu2iss_wake_valid(isu_lsu_wk_v), .lsu2iss_wake_preg(isu_lsu_wk_p),
    .lsu2iss_l2spec_mask(isu_lsu_l2spec),
    .lsu2iss_cancel_valid(isu_lsu_cn_v), .lsu2iss_cancel_preg(isu_lsu_cn_p),
    .lsu2iss_rq_active(isu_lsu_rq_act),
    .prf_awake_wake_valid(isu_prf_wk_v), .prf_awake_wake_preg(isu_prf_wk_p),
    .prf2iss_rf_cancel(isu_rf_cn),
    .exe2iss_div_wb_in2(isu_div_wb_in2), .exe2iss_div_wake_valid(isu_div_wk_v),
    .exe2iss_div_wake_preg(isu_div_wk_p), .exe2iss_inflight_loads(isu_inflight_ld),
    .rob_bcast_flush(isu_flush),
    .rob_bcast_head_incomplete_valid(isu_hi_v), .rob_bcast_head_incomplete_rob_idx(isu_hi_rob),
    .dec_bcast_mispred(isu_mispred),
    .dec_bcast_redirect_rob_idx(isu_redir_rob), .dec_bcast_redirect_rob_flag(isu_redir_fl),
    .iss2dis_ready_num(isu_rdy_num),
    .iss2prf_valid(isu_iss_v), .iss2prf_uop(isu_iss_uop),
    .iss2prf_src1_byp(isu_byp1), .iss2prf_src2_byp(isu_byp2),
    .iss2prf_src1_lsubyp(isu_lsubyp1), .iss2prf_src2_lsubyp(isu_lsubyp2),
    .iss2prf_src1_wbbyp(isu_wbbyp1), .iss2prf_src2_wbbyp(isu_wbbyp2),
    .iss2prf_spec_mask(isu_spec_m),
    .iss_awake_wake_valid(isu_aw_v), .iss_awake_wake_preg(isu_aw_p),
    .iss_awake_cancel_valid(isu_aw_cn_v), .iss_awake_cancel_preg(isu_aw_cn_p)
  );

  task automatic tick();
    #1;
    clk = 1'b1;
    #1;
    clk = 1'b0;
    #1;
  endtask

  task automatic clear_isu_inputs();
    isu_dis_v       = '0;
    isu_dis_uop     = '0;
    isu_lsu_wk_v    = '0;
    isu_lsu_l2spec  = '0;
    isu_lsu_cn_v    = '0;
    isu_lsu_rq_act  = '0;
    isu_prf_wk_v    = '0;
    isu_rf_cn       = '0;
    isu_div_wb_in2  = 1'b0;
    isu_div_wk_v    = 1'b0;
    isu_div_wk_p    = '0;
    isu_inflight_ld = '0;
    isu_flush       = 1'b0;
    isu_hi_v        = 1'b0;
    isu_hi_rob      = '0;
    isu_mispred     = 1'b0;
    isu_redir_rob   = '0;
    isu_redir_fl    = 1'b0;
    for (int k = 0; k < 3*LSU_LDU_COUNT+2; k++) isu_lsu_wk_p[k] = '0;
    for (int k = 0; k < LSU_LDU_COUNT; k++)     isu_lsu_cn_p[k] = '0;
    for (int k = 0; k < LSU_LOAD_WB_WIDTH; k++) isu_prf_wk_p[k] = '0;
  endtask

  function automatic dis_iss_uop_t mk_uop(
    input op_t op_i, input int dst, input int s1, input bit s1_busy, input int s2, input bit s2_busy,
    input bit dst_fp, input int rob_i
  );
    dis_iss_uop_t u;
    u = '0;
    u.op        = uop_op_e'(op_i);
    u.dest_en   = (dst != 0);
    u.dest_preg = PRF_IDX_WIDTH'(dst);
    u.dest_fp   = dst_fp;
    u.src1_en   = (s1 != 0);
    u.src1_preg = PRF_IDX_WIDTH'(s1);
    u.src1_busy = s1_busy;
    u.src2_en   = (s2 != 0);
    u.src2_preg = PRF_IDX_WIDTH'(s2);
    u.src2_busy = s2_busy;
    u.rob_idx   = ROB_IDX_WIDTH'(rob_i);
    return u;
  endfunction

  task automatic set_enq(input int q, input int lane, input dis_iss_uop_t u);
    int idx;
    idx = q * IQ_DISPATCH_WIDTH + lane;
    isu_dis_v[idx] = 1'b1;
    isu_dis_uop[idx * DIS_ISS_UOP_W +: DIS_ISS_UOP_W] = u;
  endtask

  initial begin
    int unsigned seed;
    int mismatches;
    seed       = 32'h2026_1216;
    mismatches = 0;
    clk        = 1'b0;
    rst_n      = 1'b0;
    arb_req_valid   = '0;
    for (int r = 0; r < NREQ; r++) arb_req_preg[r] = '0;
    wb_flush        = 1'b0;
    wb_cancel_valid = '0;
    wb_reserve      = '0;
    for (int p = 0; p < ISSUE_WIDTH; p++) begin
      wb_cls_1h[p]    = '0;
      wb_spec_mask[p] = '0;
    end
    fp_flush        = 1'b0;
    fp_cancel_valid = '0;
    fp_cand_valid   = '0;
    fp_cand_fpw     = '0;
    for (int k = 0; k < NC; k++) begin
      fp_cand_spec_mask[k] = '0;
      fp_cand_cls_1h[k]    = '0;
    end
    clear_isu_inputs();
    repeat (3) tick();
    rst_n = 1'b1;
    tick();

    // -----------------------------------------------------------------------
    // Check 1: prf_bank_arb (200k vectors)
    // -----------------------------------------------------------------------
    begin
      longint unsigned tot_reqs = 0, tot_dups = 0, tot_cn = 0;
      for (int v = 0; v < NVEC_ARB; v++) begin
        int mode;
        mode = v % 4;
        for (int r = 0; r < NREQ; r++) begin
          seed = seed * 32'd1664525 + 32'd1013904223;
          if (mode == 0) begin
            arb_req_valid[r] = (seed[31:29] != 3'd0);
            arb_req_preg[r]  = seed[INT_W-1:0];
          end else if (mode == 1) begin
            arb_req_valid[r] = seed[31];
            arb_req_preg[r]  = {4'd0, seed[3:2], 2'(v & 3)};
          end else if (mode == 2) begin
            arb_req_valid[r] = 1'b1;
            arb_req_preg[r]  = {3'd0, seed[5:3], 1'b0, seed[0]};
          end else begin
            arb_req_valid[r] = (seed[31:28] < 4'd6);
            arb_req_preg[r]  = {4'd0, seed[3:0]};
          end
        end
        #1;
        for (int b = 0; b < NBANK; b++) begin
          for (int k = 0; k < K; k++) begin
            logic [ROW_LO_N-1:0] dlo;
            logic [ROW_HI_N-1:0] dhi;
            dlo = arb_bank_rd_lo[(b * K + k) * ROW_LO_N +: ROW_LO_N];
            dhi = arb_bank_rd_hi[(b * K + k) * ROW_HI_N +: ROW_HI_N];
            if (dlo !== arb_ref_lo[b][k] || dhi !== arb_ref_hi[b][k] || !$onehot0(dlo) || !$onehot0(dhi)) begin
              if (mismatches < 5) $display("FAIL[arb] v=%0d b=%0d k=%0d lo/hi mismatch", v, b, k);
              mismatches++;
            end
          end
        end
        for (int r = 0; r < NREQ; r++) begin
          logic dut_ok;
          dut_ok = arb_req_ok[r] ^ ((FI == 1) && (v == 100) && (r == 9));
          if (arb_req_valid[r]) tot_reqs++;
          if (arb_req_valid[r] && !arb_ref_ok[r]) tot_cn++;
          if (arb_rd_sel[r] !== arb_ref_sel[r] || !$onehot0(arb_rd_sel[r])) begin
            if (mismatches < 5) $display("FAIL[arb] v=%0d r=%0d rd_sel mismatch", v, r);
            mismatches++;
          end
          if (dut_ok !== arb_ref_ok[r]) begin
            if (mismatches < 5) $display("FAIL[arb] v=%0d r=%0d req_ok dut=%b ref=%b", v, r, dut_ok, arb_ref_ok[r]);
            mismatches++;
          end
          if (arb_req_valid[r] && arb_ref_ok[r]) begin
            int g = arb_dup_group(r);
            for (int j = 0; j < r; j++)
              if (arb_req_valid[j] && (arb_dup_group(j) == g) && (arb_req_preg[j] == arb_req_preg[r])) begin tot_dups++; break; end
          end
        end
      end
      $display("[1/4 prf_bank_arb] vec=%0d reqs=%0d dups=%0d cancels=%0d mismatches=%0d",
               NVEC_ARB, tot_reqs, tot_dups, tot_cn, mismatches);
    end

    // -----------------------------------------------------------------------
    // Check 2: isu_wb_gate (100k cycles with LSU cancel_valid & flush)
    // -----------------------------------------------------------------------
    begin
      localparam int RING = 64;
      bit ref_busy [ISSUE_WIDTH][RING];
      bit ref_sv   [ISSUE_WIDTH];
      logic [LSU_LDU_COUNT-1:0] ref_sm [ISSUE_WIDTH];
      int ref_slot [ISSUE_WIDTH];
      int wb_mm = 0, wb_cn_hits = 0, wb_refused = 0;

      for (int p = 0; p < ISSUE_WIDTH; p++) begin
        ref_sv[p] = 1'b0; ref_sm[p] = '0; ref_slot[p] = 0;
        for (int s = 0; s < RING; s++) ref_busy[p][s] = 1'b0;
      end

      for (int t = 0; t < NCYC_WB; t++) begin
        seed = seed * 32'd1664525 + 32'd1013904223;
        wb_flush        = (seed[31:25] == 7'd0);
        wb_cancel_valid = (seed[24:22] == 3'd0) ? seed[LSU_LDU_COUNT-1:0] : '0;

        // Apply LSU cancel_valid to golden ring before checking cls_free
        for (int p = 0; p < ISSUE_WIDTH; p++) begin
          if (ref_sv[p] && (|(ref_sm[p] & wb_cancel_valid))) begin
            ref_busy[p][ref_slot[p]] = 1'b0;
            wb_cn_hits++;
          end
        end

        // Generate picks & check cls_free
        for (int p = 0; p < ISSUE_WIDTH; p++) begin
          int cl_list [WB_NCLS];
          int ncl, pick_c;
          bit ok;
          ncl = 0;
          for (int c = 0; c < WB_NCLS; c++) if (port_serves_cls(p, c)) cl_list[ncl++] = c;
          seed = seed * 32'd1664525 + 32'd1013904223;
          pick_c = cl_list[seed[7:0] % ncl];
          wb_cls_1h[p] = WB_NCLS'(1) << pick_c;
          wb_spec_mask[p] = seed[11:8];
          ok = !ref_busy[p][(t + wb_cls_off(pick_c)) & (RING - 1)];
          wb_reserve[p] = (!wb_flush && seed[12] && ok);
          if (!wb_flush && seed[12] && !ok) wb_refused++;
        end
        #1;

        for (int p = 0; p < ISSUE_WIDTH; p++) begin
          logic [WB_NCLS-1:0] exp_free, dut_free;
          for (int c = 0; c < WB_NCLS; c++) begin
            if (cls_wb_blockable(p, c))
              exp_free[c] = !ref_busy[p][(t + wb_cls_off(c)) & (RING - 1)];
            else
              exp_free[c] = 1'b1;
          end
          dut_free = wb_cls_free[p] ^ (((FI == 2) && (t == 500) && (p == 2)) ? WB_NCLS'(1) : '0);
          if (dut_free !== exp_free) begin
            if (wb_mm < 5) $display("FAIL[wb_gate] t=%0d p=%0d dut=%b exp=%b", t, p, dut_free, exp_free);
            wb_mm++;
          end
        end

        // Advance golden ring
        for (int p = 0; p < ISSUE_WIDTH; p++) begin
          int pick_c;
          pick_c = 0;
          for (int c = 0; c < WB_NCLS; c++) if (wb_cls_1h[p][c]) pick_c = c;
          if (wb_flush) begin
            ref_sv[p] = 1'b0; ref_sm[p] = '0;
            for (int s = 0; s < RING; s++) ref_busy[p][s] = 1'b0;
          end else begin
            ref_sv[p] = wb_reserve[p] && (|wb_spec_mask[p]) && (wb_cls_off(pick_c) >= 2);
            ref_sm[p] = wb_spec_mask[p];
            ref_slot[p] = (t + wb_cls_off(pick_c)) & (RING - 1);
            if (wb_reserve[p] && (wb_cls_off(pick_c) >= 2))
              ref_busy[p][ref_slot[p]] = 1'b1;
            ref_busy[p][t & (RING - 1)] = 1'b0;
          end
        end
        tick();
      end
      mismatches += wb_mm;
      $display("[2/4 isu_wb_gate] cyc=%0d refused=%0d lsu_cn_hits=%0d mismatches=%0d",
               NCYC_WB, wb_refused, wb_cn_hits, wb_mm);
    end

    // -----------------------------------------------------------------------
    // Check 3: isu_fp_gate (100k cycles with LSU cancel_valid & flush)
    // -----------------------------------------------------------------------
    begin
      localparam int RING = 64;
      int ref_busy [RING];
      bit ref_sv   [NC];
      logic [LSU_LDU_COUNT-1:0] ref_sm [NC];
      int ref_slot [NC];
      int fp_mm = 0, fp_cn_hits = 0, fp_refused = 0;

      for (int s = 0; s < RING; s++) ref_busy[s] = 0;
      for (int k = 0; k < NC; k++) begin ref_sv[k] = 1'b0; ref_sm[k] = '0; ref_slot[k] = 0; end

      for (int t = 0; t < NCYC_FP; t++) begin
        logic [NC-1:0] exp_ok, dut_ok;
        int c_pick [NC];
        seed = seed * 32'd1664525 + 32'd1013904223;
        fp_flush        = (seed[31:25] == 7'd0);
        fp_cancel_valid = (seed[24:22] == 3'd0) ? seed[LSU_LDU_COUNT-1:0] : '0;

        for (int k = 0; k < NC; k++) begin
          if (ref_sv[k] && (|(ref_sm[k] & fp_cancel_valid))) begin
            ref_busy[ref_slot[k]]--;
            fp_cn_hits++;
          end
        end

        for (int k = 0; k < NC; k++) begin
          seed = seed * 32'd1664525 + 32'd1013904223;
          // k=0,1 are INT I2F ports (cls 10), k=2,3 are FMA/FMISC (cls 8,9), k=4 is FDIV/FMISC (cls 4..7,9)
          if (k < 2)      c_pick[k] = 10;
          else if (k < 4) c_pick[k] = seed[0] ? 8 : 9;
          else            c_pick[k] = (seed[2:0] < 3'd4) ? (4 + int'(seed[1:0])) : 9;
          fp_cand_valid[k]     = !fp_flush && seed[3];
          fp_cand_fpw[k]       = seed[4];
          fp_cand_spec_mask[k] = seed[8:5];
          fp_cand_cls_1h[k]    = WB_NCLS'(1) << c_pick[k];
        end
        #1;

        for (int k = 0; k < NC; k++) begin
          int lat, sl;
          lat = fp_cls_lat(c_pick[k]);
          sl  = (t + lat) & (RING - 1);
          if (!(fp_cand_valid[k] && fp_cand_fpw[k])) begin
            exp_ok[k] = 1'b1;
          end else if (ref_busy[sl] < 2) begin
            exp_ok[k] = 1'b1;
            if (!fp_flush) ref_busy[sl]++;
          end else begin
            exp_ok[k] = 1'b0;
            fp_refused++;
          end
        end

        dut_ok = fp_gate_ok ^ (((FI == 3) && (t == 500)) ? NC'(1) : '0);
        if (dut_ok !== exp_ok) begin
          if (fp_mm < 5) $display("FAIL[fp_gate] t=%0d dut=%b exp=%b", t, dut_ok, exp_ok);
          fp_mm++;
        end

        if (fp_flush) begin
          for (int s = 0; s < RING; s++) ref_busy[s] = 0;
          for (int k = 0; k < NC; k++) begin ref_sv[k] = 1'b0; ref_sm[k] = '0; end
        end else begin
          for (int k = 0; k < NC; k++) begin
            int lat;
            lat = fp_cls_lat(c_pick[k]);
            ref_sv[k]   = fp_cand_valid[k] && fp_cand_fpw[k] && exp_ok[k] && (|fp_cand_spec_mask[k]);
            ref_sm[k]   = fp_cand_spec_mask[k];
            ref_slot[k] = (t + lat) & (RING - 1);
          end
          ref_busy[t & (RING - 1)] = 0;
        end
        tick();
      end
      mismatches += fp_mm;
      $display("[3/4 isu_fp_gate] cyc=%0d refused=%0d lsu_cn_hits=%0d mismatches=%0d",
               NCYC_FP, fp_refused, fp_cn_hits, fp_mm);
    end

    // -----------------------------------------------------------------------
    // Check 4: Directed full-isu Wall B boundary scenarios
    // -----------------------------------------------------------------------
    begin
      int dir_mm = 0;
      // Flush clean
      clear_isu_inputs();
      isu_flush = 1'b1;
      tick();
      clear_isu_inputs();
      tick();

      // --- Scenario A: DIV rf_cancel decouples div_busy_eff (holds 1 cyc) & clears div_busy_q (no deadlock) ---
      set_enq(IQ_INT0, 0, mk_uop(op_t'(UOP_DIV), 10, 1, 1'b0, 2, 1'b0, 1'b0, 1));
      set_enq(IQ_INT0, 1, mk_uop(op_t'(UOP_DIV), 11, 3, 1'b0, 4, 1'b0, 1'b0, 2));
      tick();
      clear_isu_inputs();
      #1;
      // Cycle 1: DIV #1 issues on port 1 (rf_park=1)
      if (!(isu_iss_v[1] && isu_iss_uop[1].op == op_t'(UOP_DIV))) begin
        $display("FAIL[dir-A] cyc1 expected DIV#1 issue on port 1, got v=%b op=%0d", isu_iss_v[1], isu_iss_uop[1].op);
        dir_mm++;
      end
      tick();
      // Cycle 2: assert prf2iss_rf_cancel[1] = 1. div_busy_eff MUST remain 1 (decoupled!), so DIV#2 does NOT issue.
      clear_isu_inputs();
      isu_rf_cn[1] = 1'b1;
      #1;
      if ((isu_iss_v[1] ^ (FI == 4)) !== 1'b0) begin
        $display("FAIL[dir-A] cyc2 expected DIV#2 held during rf_cancel[1], got iss_v[1]=%b", isu_iss_v[1]);
        dir_mm++;
      end
      tick();
      // Cycle 3: deassert rf_cancel[1]. div_busy_q MUST be 0 (no deadlock!), so DIV issues on port 1.
      clear_isu_inputs();
      #1;
      if (!(isu_iss_v[1] && isu_iss_uop[1].op == op_t'(UOP_DIV))) begin
        $display("FAIL[dir-A] cyc3 expected DIV issue after div_busy_q cleared (deadlock!), got v=%b", isu_iss_v[1]);
        dir_mm++;
      end
      tick();

      // --- Scenario B: DIV LSU lsu2iss_cancel_valid STILL releases div_busy_eff in same cycle ---
      clear_isu_inputs();
      isu_flush = 1'b1;
      tick();
      clear_isu_inputs();
      // Enqueue DIV#1 waiting on preg 20 + DIV#2 ready
      set_enq(IQ_INT0, 0, mk_uop(op_t'(UOP_DIV), 12, 20, 1'b1, 0, 1'b0, 1'b0, 3));
      set_enq(IQ_INT0, 1, mk_uop(op_t'(UOP_DIV), 13,  5, 1'b0, 6, 1'b0, 1'b0, 4));
      // Wake preg 20 via LSU L1 spec channel 0 on enqueue cycle -> spec1_t1[0]=1 on DIV#1!
      isu_lsu_wk_v[0] = 1'b1;
      isu_lsu_wk_p[0] = PRF_IDX_WIDTH'(20);
      tick();
      clear_isu_inputs();
      #1;
      // Cycle 1: DIV#1 (lower slot 0) issues with spec_mask[1][0]=1
      if (!(isu_iss_v[1] && isu_spec_m[1][0])) begin
        $display("FAIL[dir-B] cyc1 expected spec DIV#1 issue on port 1, v=%b spec=%b", isu_iss_v[1], isu_spec_m[1]);
        dir_mm++;
      end
      tick();
      // Cycle 2: LSU cancels channel 0 -> div_busy_eff MUST drop to 0 same-cycle so DIV#2 issues immediately!
      clear_isu_inputs();
      isu_lsu_cn_v[0] = 1'b1;
      isu_lsu_cn_p[0] = PRF_IDX_WIDTH'(20);
      #1;
      if (!(isu_iss_v[1] && isu_iss_uop[1].rob_idx == ROB_IDX_WIDTH'(4))) begin
        $display("FAIL[dir-B] cyc2 expected DIV#2 immediate issue on LSU cancel, v=%b rob=%0d",
                 isu_iss_v[1], isu_iss_uop[1].rob_idx);
        dir_mm++;
      end
      tick();

      // --- Scenario C: MUL on port 2 with rf_cancel conservatively holds wb_gate offset-2 I2F for 1 cycle ---
      clear_isu_inputs();
      isu_flush = 1'b1;
      tick();
      clear_isu_inputs();
      // Port 2 serves MUL (off=3) and I2F (off=2); Port 3 also serves I2F, so put 2 I2Fs + 1 MUL in IQ_INT1!
      // Slot 0: MUL (issues on Port 2 at cyc 1 -> reserves port 2 busy_q[2] for T+3)
      // Slot 1: I2F#1 (issues on Port 3 at cyc 1)
      // Slot 2: I2F#2 (waits for cyc 2; on cyc 2 Port 2 has busy_q[2]=1 so cls 10 is blocked on Port 2;
      //                use Port 3 busy with another I2F or check Port 2 directly by adding an ALU on Port 3!)
      set_enq(IQ_INT1, 0, mk_uop(op_t'(UOP_MUL), 30, 1, 1'b0, 2, 1'b0, 1'b0, 10));
      set_enq(IQ_INT1, 1, mk_uop(op_t'(UOP_I2F), 260, 3, 1'b0, 0, 1'b0, 1'b1, 11));
      tick();
      clear_isu_inputs();
      #1;
      // Cycle 1: Slot 0 MUL issues on Port 2 (rf_park=1, reserves busy_q[2]=1 -> T+3), Slot 1 I2F issues on Port 3
      if (!(isu_iss_v[2] && isu_iss_uop[2].op == op_t'(UOP_MUL))) begin
        $display("FAIL[dir-C] cyc1 expected MUL on port 2, v=%b op=%0d", isu_iss_v[2], isu_iss_uop[2].op);
        dir_mm++;
      end
      // Enqueue two more I2Fs on Cycle 1 so on Cycle 2 Port 3 takes one and Port 2 sees the other!
      set_enq(IQ_INT1, 0, mk_uop(op_t'(UOP_I2F), 261, 4, 1'b0, 0, 1'b0, 1'b1, 12));
      set_enq(IQ_INT1, 1, mk_uop(op_t'(UOP_I2F), 262, 5, 1'b0, 0, 1'b0, 1'b1, 13));
      tick();
      // Cycle 2: Assert prf2iss_rf_cancel[2] = 1. Because isu_wb_gate is decoupled from rf_cancel,
      // Port 2's busy_q[2] stays 1 -> cls 10 (I2F, off=2) is BLOCKED on Port 2 (only Port 3 issues an I2F)!
      clear_isu_inputs();
      isu_rf_cn[2] = 1'b1;
      #1;
      if (isu_iss_v[2] !== 1'b0 || !isu_iss_v[3]) begin
        $display("FAIL[dir-C] cyc2 expected Port 2 blocked by conservative wb_gate & Port 3 issuing I2F, v2=%b v3=%b",
                 isu_iss_v[2], isu_iss_v[3]);
        dir_mm++;
      end
      tick();
      // Cycle 3: busy_q[2] shifted to busy_q[1] -> offset 2 (I2F) is now FREE on Port 2!
      clear_isu_inputs();
      #1;
      if (!isu_iss_v[2]) begin
        $display("FAIL[dir-C] cyc3 expected Port 2 to issue after busy_q shifted, v2=%b", isu_iss_v[2]);
        dir_mm++;
      end
      tick();

      mismatches += dir_mm;
      $display("[4/4 isu directed] scenarios=3 (div_rf_cancel, div_lsu_cancel, mul_wb_gate_rf_cancel) mismatches=%0d",
               dir_mm);
    end

    if (mismatches == 0) begin
      $display("PASS w2_prf_isu_eq (FI=%0d): 0 mismatches", FI);
      $finish;
    end else begin
      $display("FAIL w2_prf_isu_eq (FI=%0d): %0d mismatches", FI, mismatches);
      $fatal(1);
    end
  end

endmodule
`default_nettype wire
