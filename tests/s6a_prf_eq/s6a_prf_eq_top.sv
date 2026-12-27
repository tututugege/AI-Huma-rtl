`default_nettype none
module s6a_prf_eq_top import ttg_cfg_pkg::*; import ttg_util_pkg::ttg_rob_younger; #(
  parameter int NVEC = 100000
);
  localparam int LANES     = WB_FP_BASE + 1;  // 11 INT WB lanes
  localparam int NREG      = PRF_NUM;         // 256
  localparam int NBANK     = PRF_BANK_NUM;    // 4
  localparam int BANK_NRD  = PRF_BANK_RD_PORTS; // 4
  localparam int HI_LOCAL  = PRF_HI_LOCAL_NUM;  // 20
  localparam int HI_SHARED = PRF_HI_SHARED_NUM; // 12
  localparam int HI_REACH  = HI_LOCAL + HI_SHARED; // 32
  localparam int HI_BWR_K  = PRF_HI_BWR_PORTS;  // 2
  localparam int HI_SWR_K  = PRF_HI_SWR_PORTS;  // 2
  localparam int ROW_W     = $clog2(NREG / NBANK);
  localparam int ROW_LO_W  = ROW_W / 2;
  localparam int ROW_HI_W  = ROW_W - ROW_LO_W;
  localparam int ROW_LO_N  = 1 << ROW_LO_W;
  localparam int ROW_HI_N  = 1 << ROW_HI_W;
  localparam int ROB_TAG_W = ROB_IDX_WIDTH + 1;

  logic clk = 1'b0;
  always #5 clk = ~clk;

  logic                               rst_n;
  logic                               rob_flush_q;
  logic                               rob_flush_keep_head_q;
  logic [ROB_IDX_WIDTH-1:0]           rob_flush_head_idx_q;
  logic                               rob_flush_head_flag_q;
  logic [ROB_IDX_WIDTH-1:0]           rob_head_idx_q;
  logic                               rob_head_flag_q;
  logic                               dec_bcast_mispred;
  logic [ROB_IDX_WIDTH-1:0]           dec_bcast_redirect_rob_idx;
  logic                               dec_bcast_redirect_rob_flag;
  logic [COMMIT_WIDTH-1:0]            reclaim_valid;
  logic [PRF_IDX_WIDTH-1:0]           reclaim_preg [COMMIT_WIDTH];

  // prf_wb_pipe inputs (11 lanes)
  logic [LANES-1:0]                   exe_valid, exe_dest_en, exe_is_load, exe_use_fres, exe_rob_flag;
  logic [PRF_IDX_WIDTH-1:0]           exe_dest_preg [LANES];
  logic [XLEN_BITS-1:0]               exe_result    [LANES];
  logic [XLEN_BITS-1:0]               exe_fresult   [LANES];
  logic [ROB_IDX_WIDTH-1:0]           exe_rob_idx   [LANES];

  // prf_wb_pipe -> prf_regfile
  logic [LANES-1:0]                   wb_wen_q, wb_int_wen_q, wb_is_wide_q, wb_is_load_q, wb_rob_flag_q;
  logic [PRF_IDX_WIDTH-1:0]           wb_dest_preg_q [LANES];
  logic [XLEN_BITS-1:0]               wb_result_q    [LANES];
  logic [ROB_IDX_WIDTH-1:0]           wb_rob_idx_q   [LANES];

  // Read ports (4 banks x 4 rd) — exercises production PRE_HI_SEL=1 (19 requestors + bank_rd_grant)
  localparam int NREQ_T = 19;
  localparam int INT_W  = $clog2(NREG);
  localparam int BANK_W = $clog2(NBANK);
  logic [NBANK*BANK_NRD*ROW_LO_N-1:0]  bank_rd_lo;
  logic [NBANK*BANK_NRD*ROW_HI_N-1:0]  bank_rd_hi;
  logic [INT_W-1:0]                    req_preg [NREQ_T];
  logic [NBANK*BANK_NRD*NREQ_T-1:0]    bank_rd_grant;
  logic [NBANK*BANK_NRD*XLEN_BITS-1:0] bank_rd_data;
  logic [ROW_W-1:0]                    rd_row [NBANK][BANK_NRD];

  logic                               hi_low_q;
  logic [DECODE_WIDTH:1]              hi_ge_q;
  logic                               hi_ovf_valid;
  logic [ROB_IDX_WIDTH-1:0]           hi_ovf_rob_idx;
  logic                               hi_ovf_rob_flag;

  prf_wb_pipe #(
    .LANES       (LANES),
    .HAS_INT_RES ({LANES{1'b1}}),
    .HAS_LD_ROB  ({LANES{1'b1}})
  ) u_wb (
    .clk, .rst_n,
    .flush          (rob_flush_q),
    .bcast_mispred  (dec_bcast_mispred),
    .bcast_rob_idx  (dec_bcast_redirect_rob_idx),
    .bcast_rob_flag (dec_bcast_redirect_rob_flag),
    .exe_valid, .exe_dest_en, .exe_is_load, .exe_use_fres,
    .exe_dest_preg, .exe_result, .exe_fresult,
    .exe_rob_idx, .exe_rob_flag,
    .wb_wen_q, .wb_int_wen_q,
    .wb_is_wide   (wb_is_wide_q),
    .wb_is_load_q, .wb_dest_preg_q,
    .wb_result    (wb_result_q),
    .wb_rob_idx   (wb_rob_idx_q),
    .wb_rob_flag  (wb_rob_flag_q)
  );

  prf_regfile #(
    .LANES        (LANES),
    .NREG         (NREG),
    .NBANK        (NBANK),
    .BANK_NRD     (BANK_NRD),
    .PRE_IN_RANGE (1'b1),
    .PRE_HI_SEL   (1'b1),
    .NREQ         (NREQ_T)
  ) u_rf (
    .clk, .rst_n,
    .rob_flush_q, .rob_flush_keep_head_q,
    .rob_flush_head_idx_q, .rob_flush_head_flag_q,
    .rob_head_idx_q, .rob_head_flag_q,
    .dec_bcast_mispred, .dec_bcast_redirect_rob_idx, .dec_bcast_redirect_rob_flag,
    .reclaim_valid, .reclaim_preg,
    .wb_wen       (wb_int_wen_q),
    .wb_is_wide   (wb_is_wide_q),
    .wb_dest_preg (wb_dest_preg_q),
    .wb_result    (wb_result_q),
    .wb_rob_idx   (wb_rob_idx_q),
    .wb_rob_flag  (wb_rob_flag_q),
    .bank_rd_lo, .bank_rd_hi,
    .req_preg, .bank_rd_grant,
    .bank_rd_data,
    .hi_low_q, .hi_ge_q,
    .hi_ovf_valid, .hi_ovf_rob_idx, .hi_ovf_rob_flag
  );

  for (genvar b = 0; b < NBANK; b++) begin : g_rd_b
    for (genvar k = 0; k < BANK_NRD; k++) begin : g_rd_k
      localparam int BK = b * BANK_NRD + k;
      assign bank_rd_lo[BK * ROW_LO_N +: ROW_LO_N] = ROW_LO_N'(1) << rd_row[b][k][ROW_LO_W-1:0];
      assign bank_rd_hi[BK * ROW_HI_N +: ROW_HI_N] = ROW_HI_N'(1) << rd_row[b][k][ROW_LO_W +: ROW_HI_W];
      assign req_preg[BK]                          = {rd_row[b][k], BANK_W'(b)};
      assign bank_rd_grant[BK * NREQ_T +: NREQ_T]  = NREQ_T'(1) << BK;
    end
  end
  for (genvar r = NBANK * BANK_NRD; r < NREQ_T; r++) begin : g_rd_pad
    assign req_preg[r] = '0;
  end

  // ---- Golden Reference Model (SSA backend + exact hybrid Hi pool) ----
  function automatic logic is_wide64(input logic [63:0] v);
    return (v[63:40] != {24{v[39]}});
  endfunction

  function automatic logic [63:0] sext40(input logic [63:0] v);
    return {{24{v[39]}}, v[39:0]};
  endfunction

  // Golden PRF + ROB + RAT + FreeList state
  logic [63:0] gold_val [NREG];
  logic        gold_meta_v [NREG];
  int          gold_meta_i [NREG];
  logic        gold_loc_free [NBANK][HI_LOCAL];
  logic        gold_loc_spec [NBANK][HI_LOCAL];
  logic [ROB_TAG_W-1:0] gold_loc_rob [NBANK][HI_LOCAL];
  logic        gold_sh_free  [HI_SHARED];
  logic        gold_sh_spec  [HI_SHARED];
  logic [ROB_TAG_W-1:0] gold_sh_rob  [HI_SHARED];
  logic        gold_hi_low;
  logic [DECODE_WIDTH:1] gold_hi_ge;

  // Golden backend scheduler for realistic SSA preg lifecycle
  // preg state: 0=FREE, 1=INFLIGHT_NO_WB, 2=INFLIGHT_WB_DONE, 3=ARCH_LIVE, 4=PENDING_RECLAIM
  int          preg_state [NREG];
  int          arch_rat [32];
  typedef struct packed {
    logic        valid;
    logic        wb_sent;
    logic        wb_done;
    logic        ovf_self;
    logic [4:0]  rd;
    logic [7:0]  preg;
    logic [7:0]  old_preg;
    logic [ROB_TAG_W-1:0] rob_tag;
  } rob_ent_t;
  rob_ent_t    g_rob [ROB_NUM];
  logic [ROB_TAG_W-1:0] g_head, g_tail;
  int          g_rob_cnt;
  // 2-stage reclaim pipeline
  logic [COMMIT_WIDTH-1:0] recl_p1_v, recl_p2_v;
  logic [7:0]              recl_p1_p [COMMIT_WIDTH];
  logic [7:0]              recl_p2_p [COMMIT_WIDTH];

  // Counters for coverage assertions
  longint unsigned cnt_writes = 0, cnt_wide_writes = 0, cnt_narrow_writes = 0;
  longint unsigned cnt_loc_alloc = 0, cnt_sh_alloc = 0, cnt_ovf = 0;
  longint unsigned cnt_throttle = 0, cnt_reclaim = 0, cnt_mispred = 0;
  longint unsigned cnt_flush_keep = 0, cnt_flush_drop = 0, cnt_reads = 0;

  logic [31:0] rng = 32'h5A17_C0DE;
  function automatic logic [31:0] nxt_rng();
    rng ^= rng << 13;
    rng ^= rng >> 17;
    rng ^= rng << 5;
    return rng;
  endfunction

  function automatic logic [63:0] gen_val(input int force_kind);
    logic [31:0] r0, r1;
    int sel;
    r0 = nxt_rng();
    r1 = nxt_rng();
    sel = (force_kind >= 0) ? force_kind : int'(r0 % 20);
    case (sel)
      0:  return 64'h0000_007F_FFFF_FFFF; // max +40b (NARROW)
      1:  return 64'hFFFF_FF80_0000_0000; // min -40b (NARROW)
      2:  return 64'h0000_0080_0000_0000; // min +>40b (WIDE)
      3:  return 64'hFFFF_FF7F_FFFF_FFFF; // max ->40b (WIDE)
      4:  return 64'h0000_003F_FFFF_FFFF; // Sv39 user max (NARROW)
      5:  return 64'hFFFF_FFC0_0000_0000; // Sv39 kernel min (NARROW)
      6:  return 64'h0000_0000_0000_0000; // zero (NARROW)
      7:  return 64'hFFFF_FFFF_FFFF_FFFF; // -1 (NARROW)
      8, 9, 10, 11, 12, 13, 14: return {r1, r0}; // random 64b (mostly WIDE)
      default: return {{25{r0[31]}}, r0[30:0], r1[7:0]}; // 40b sign-ext (NARROW)
    endcase
  endfunction

  function automatic int alloc_free_preg(input int pref_bank);
    int start_p;
    start_p = int'(nxt_rng() % (NREG - 1)) + 1;
    for (int i = 0; i < NREG - 1; i++) begin
      int p;
      p = ((start_p - 1 + i) % (NREG - 1)) + 1;
      if (preg_state[p] == 0 && (pref_bank < 0 || (p & 3) == pref_bank)) return p;
    end
    return -1;
  endfunction

  function automatic int gold_min_reach_free();
    int ml, sf;
    ml = HI_LOCAL;
    for (int b = 0; b < NBANK; b++) begin
      int c = 0;
      for (int h = 0; h < HI_LOCAL; h++) if (gold_loc_free[b][h]) c++;
      if (c < ml) ml = c;
    end
    sf = 0;
    for (int h = 0; h < HI_SHARED; h++) if (gold_sh_free[h]) sf++;
    return ml + sf;
  endfunction

  task automatic reset_all();
    rst_n = 1'b0;
    rob_flush_q = 1'b0;
    rob_flush_keep_head_q = 1'b0;
    rob_flush_head_idx_q = '0;
    rob_flush_head_flag_q = 1'b0;
    rob_head_idx_q = '0;
    rob_head_flag_q = 1'b0;
    dec_bcast_mispred = 1'b0;
    dec_bcast_redirect_rob_idx = '0;
    dec_bcast_redirect_rob_flag = 1'b0;
    reclaim_valid = '0;
    for (int c = 0; c < COMMIT_WIDTH; c++) reclaim_preg[c] = '0;
    exe_valid = '0; exe_dest_en = '0; exe_is_load = '0; exe_use_fres = '0; exe_rob_flag = '0;
    for (int l = 0; l < LANES; l++) begin
      exe_dest_preg[l] = '0; exe_result[l] = '0; exe_fresult[l] = '0; exe_rob_idx[l] = '0;
    end
    for (int b = 0; b < NBANK; b++)
      for (int k = 0; k < BANK_NRD; k++) rd_row[b][k] = '0;

    for (int p = 0; p < NREG; p++) begin
      gold_val[p] = 64'd0;
      gold_meta_v[p] = 1'b0;
      gold_meta_i[p] = 0;
      preg_state[p] = (p == 0) ? 3 : 0;
    end
    arch_rat[0] = 0;
    for (int a = 1; a < 32; a++) begin
      arch_rat[a] = a;
      preg_state[a] = 3;
    end
    for (int b = 0; b < NBANK; b++)
      for (int h = 0; h < HI_LOCAL; h++) begin
        gold_loc_free[b][h] = 1'b1;
        gold_loc_spec[b][h] = 1'b0;
        gold_loc_rob[b][h]  = '0;
      end
    for (int h = 0; h < HI_SHARED; h++) begin
      gold_sh_free[h] = 1'b1;
      gold_sh_spec[h] = 1'b0;
      gold_sh_rob[h]  = '0;
    end
    gold_hi_low = 1'b0;
    gold_hi_ge  = '1;
    for (int i = 0; i < ROB_NUM; i++) g_rob[i] = '0;
    g_head = '0; g_tail = '0; g_rob_cnt = 0;
    recl_p1_v = '0; recl_p2_v = '0;
    for (int c = 0; c < COMMIT_WIDTH; c++) begin
      recl_p1_p[c] = '0; recl_p2_p[c] = '0;
    end
    repeat (4) @(posedge clk);
    #1;
    rst_n = 1'b1;
    @(posedge clk);
    #1;
  endtask

  // Golden step matching RTL posedge on wb_pipe_q + prf_regfile
  task automatic step_and_check(input int cyc);
    // 1. Check comb outputs BEFORE posedge: hi_low_q, hi_ge_q, bank_rd_data, hi_ovf_*
    #1;
    if (hi_low_q !== gold_hi_low) begin
      $fatal(1, "cyc=%0d hi_low_q mismatch: dut=%b gold=%b (mrf=%0d)", cyc, hi_low_q, gold_hi_low, gold_min_reach_free());
    end
    if (hi_ge_q !== gold_hi_ge) begin
      $fatal(1, "cyc=%0d hi_ge_q mismatch: dut=%b gold=%b (mrf=%0d)", cyc, hi_ge_q, gold_hi_ge, gold_min_reach_free());
    end
    // Check all 16 bank read ports against golden 64b values (for all live pregs + p0)
    for (int b = 0; b < NBANK; b++) begin
      for (int k = 0; k < BANK_NRD; k++) begin
        int bk, pid;
        logic [63:0] got;
        bk  = b * BANK_NRD + k;
        pid = int'(rd_row[b][k]) * NBANK + b;
        got = bank_rd_data[bk * XLEN_BITS +: XLEN_BITS];
        if (pid == 0 || preg_state[pid] == 2 || preg_state[pid] == 3) begin
          cnt_reads++;
          if (got !== gold_val[pid]) begin
            $fatal(1, "cyc=%0d RD mismatch bk=%0d pid=%0d st=%0d: dut=%h gold=%h",
                   cyc, bk, pid, preg_state[pid], got, gold_val[pid]);
          end
        end
      end
    end

    // Compute golden allocation & overflow from current wb_*_q and pre-update free masks
    begin
      logic old_loc_free [NBANK][HI_LOCAL];
      logic old_sh_free  [HI_SHARED];
      logic g_surv [LANES], g_wide [LANES], g_loc_gr [LANES], g_sh_gr [LANES], g_ovf [LANES];
      int   g_hi_idx [LANES];
      int   loc_cnt [NBANK], loc_lo [NBANK], loc_hi [NBANK];
      int   sh_cnt, sh_lo, sh_hi;
      int   mrf_pre;
      logic exp_ovf_v;
      logic [ROB_IDX_WIDTH-1:0] exp_ovf_idx;
      logic                     exp_ovf_flg;

      mrf_pre = gold_min_reach_free();
      for (int b = 0; b < NBANK; b++) begin
        loc_cnt[b] = 0; loc_lo[b] = 0; loc_hi[b] = HI_LOCAL - 1;
        for (int h = 0; h < HI_LOCAL; h++) old_loc_free[b][h] = gold_loc_free[b][h];
      end
      sh_cnt = 0; sh_lo = 0; sh_hi = HI_SHARED - 1;
      for (int h = 0; h < HI_SHARED; h++) old_sh_free[h] = gold_sh_free[h];

      for (int l = 0; l < LANES; l++) begin
        g_surv[l] = !rob_flush_q && wb_int_wen_q[l] && (wb_dest_preg_q[l][7:0] != 8'd0) &&
                    !(dec_bcast_mispred && ttg_rob_younger(wb_rob_idx_q[l], wb_rob_flag_q[l],
                                                           dec_bcast_redirect_rob_idx, dec_bcast_redirect_rob_flag));
        g_wide[l]   = g_surv[l] && is_wide64(wb_result_q[l]);
        g_loc_gr[l] = 1'b0;
        g_sh_gr[l]  = 1'b0;
        g_ovf[l]    = 1'b0;
        g_hi_idx[l] = 0;
        if (g_surv[l] && (wb_is_wide_q[l] !== is_wide64(wb_result_q[l]))) begin
          $fatal(1, "cyc=%0d wb_is_wide_q[%0d] mismatch: dut=%b gold=%b res=%h",
                 cyc, l, wb_is_wide_q[l], is_wide64(wb_result_q[l]), wb_result_q[l]);
        end
        if (g_wide[l]) begin
          int bk = int'(wb_dest_preg_q[l][1:0]);
          if (loc_cnt[bk] == 0) begin
            while (loc_lo[bk] < HI_LOCAL && !old_loc_free[bk][loc_lo[bk]]) loc_lo[bk]++;
            if (loc_lo[bk] < HI_LOCAL) begin
              g_loc_gr[l] = 1'b1;
              g_hi_idx[l] = loc_lo[bk];
              loc_lo[bk]++;
              loc_cnt[bk]++;
            end
          end else if (loc_cnt[bk] < HI_BWR_K) begin
            while (loc_hi[bk] >= loc_lo[bk] && !old_loc_free[bk][loc_hi[bk]]) loc_hi[bk]--;
            if (loc_hi[bk] >= loc_lo[bk]) begin
              g_loc_gr[l] = 1'b1;
              g_hi_idx[l] = loc_hi[bk];
              loc_hi[bk]--;
              loc_cnt[bk]++;
            end
          end
        end
      end

      exp_ovf_v   = 1'b0;
      exp_ovf_idx = '0;
      exp_ovf_flg = 1'b0;
      for (int l = 0; l < LANES; l++) begin
        if (g_wide[l] && !g_loc_gr[l]) begin
          if (sh_cnt == 0) begin
            while (sh_lo < HI_SHARED && !old_sh_free[sh_lo]) sh_lo++;
            if (sh_lo < HI_SHARED) begin
              g_sh_gr[l]  = 1'b1;
              g_hi_idx[l] = HI_LOCAL + sh_lo;
              sh_lo++;
              sh_cnt++;
            end
          end else if (sh_cnt < HI_SWR_K) begin
            while (sh_hi >= sh_lo && !old_sh_free[sh_hi]) sh_hi--;
            if (sh_hi >= sh_lo) begin
              g_sh_gr[l]  = 1'b1;
              g_hi_idx[l] = HI_LOCAL + sh_hi;
              sh_hi--;
              sh_cnt++;
            end
          end
          if (!g_sh_gr[l]) begin
            g_ovf[l] = 1'b1;
            if (!exp_ovf_v || ttg_rob_younger(exp_ovf_idx, exp_ovf_flg, wb_rob_idx_q[l], wb_rob_flag_q[l])) begin
              exp_ovf_v   = 1'b1;
              exp_ovf_idx = wb_rob_idx_q[l];
              exp_ovf_flg = wb_rob_flag_q[l];
            end
          end
        end
      end

      if (hi_ovf_valid !== exp_ovf_v || (exp_ovf_v && (hi_ovf_rob_idx !== exp_ovf_idx || hi_ovf_rob_flag !== exp_ovf_flg))) begin
        $fatal(1, "cyc=%0d hi_ovf mismatch: dut=(%b,%0d,%b) gold=(%b,%0d,%b)",
               cyc, hi_ovf_valid, hi_ovf_rob_idx, hi_ovf_rob_flag, exp_ovf_v, exp_ovf_idx, exp_ovf_flg);
      end

      // Apply golden state transitions for posedge
      // (a) promotion / squash on occupied spec slots
      for (int b = 0; b < NBANK; b++) begin
        for (int h = 0; h < HI_LOCAL; h++) begin
          if (!old_loc_free[b][h] && gold_loc_spec[b][h]) begin
            if (rob_flush_q) begin
              if (rob_flush_keep_head_q && gold_loc_rob[b][h] == {rob_flush_head_flag_q, rob_flush_head_idx_q})
                gold_loc_spec[b][h] = 1'b0;
              else begin
                gold_loc_free[b][h] = 1'b1;
                gold_loc_spec[b][h] = 1'b0;
              end
            end else if (dec_bcast_mispred &&
                         ttg_rob_younger(gold_loc_rob[b][h][ROB_IDX_WIDTH-1:0], gold_loc_rob[b][h][ROB_IDX_WIDTH],
                                         dec_bcast_redirect_rob_idx, dec_bcast_redirect_rob_flag)) begin
              gold_loc_free[b][h] = 1'b1;
              gold_loc_spec[b][h] = 1'b0;
            end else if (ttg_rob_younger(rob_head_idx_q, rob_head_flag_q,
                                         gold_loc_rob[b][h][ROB_IDX_WIDTH-1:0], gold_loc_rob[b][h][ROB_IDX_WIDTH])) begin
              gold_loc_spec[b][h] = 1'b0;
            end
          end
        end
      end
      for (int h = 0; h < HI_SHARED; h++) begin
        if (!old_sh_free[h] && gold_sh_spec[h]) begin
          if (rob_flush_q) begin
            if (rob_flush_keep_head_q && gold_sh_rob[h] == {rob_flush_head_flag_q, rob_flush_head_idx_q})
              gold_sh_spec[h] = 1'b0;
            else begin
              gold_sh_free[h] = 1'b1;
              gold_sh_spec[h] = 1'b0;
            end
          end else if (dec_bcast_mispred &&
                       ttg_rob_younger(gold_sh_rob[h][ROB_IDX_WIDTH-1:0], gold_sh_rob[h][ROB_IDX_WIDTH],
                                       dec_bcast_redirect_rob_idx, dec_bcast_redirect_rob_flag)) begin
            gold_sh_free[h] = 1'b1;
            gold_sh_spec[h] = 1'b0;
          end else if (ttg_rob_younger(rob_head_idx_q, rob_head_flag_q,
                                       gold_sh_rob[h][ROB_IDX_WIDTH-1:0], gold_sh_rob[h][ROB_IDX_WIDTH])) begin
            gold_sh_spec[h] = 1'b0;
          end
        end
      end

      // (b) architectural reclaim
      for (int c = 0; c < COMMIT_WIDTH; c++) begin
        if (reclaim_valid[c] && reclaim_preg[c] < PRF_IDX_WIDTH'(NREG) && reclaim_preg[c][7:0] != 8'd0) begin
          int rp = int'(reclaim_preg[c][7:0]);
          cnt_reclaim++;
          if (gold_meta_v[rp]) begin
            int idx = gold_meta_i[rp];
            if (idx < HI_LOCAL) begin
              gold_loc_free[rp & 3][idx] = 1'b1;
              gold_loc_spec[rp & 3][idx] = 1'b0;
            end else begin
              gold_sh_free[idx - HI_LOCAL] = 1'b1;
              gold_sh_spec[idx - HI_LOCAL] = 1'b0;
            end
          end
          if (preg_state[rp] == 4) preg_state[rp] = 0;
        end
      end

      // (c) WB allocations & value storage
      for (int l = 0; l < LANES; l++) begin
        if (g_surv[l]) begin
          int dp = int'(wb_dest_preg_q[l][7:0]);
          int ridx = int'(wb_rob_idx_q[l]);
          cnt_writes++;
          if (g_loc_gr[l]) begin
            cnt_wide_writes++;
            cnt_loc_alloc++;
            gold_loc_free[dp & 3][g_hi_idx[l]] = 1'b0;
            gold_loc_spec[dp & 3][g_hi_idx[l]] = 1'b1;
            gold_loc_rob[dp & 3][g_hi_idx[l]]  = {wb_rob_flag_q[l], wb_rob_idx_q[l]};
            gold_meta_v[dp] = 1'b1;
            gold_meta_i[dp] = g_hi_idx[l];
            gold_val[dp]    = wb_result_q[l];
          end else if (g_sh_gr[l]) begin
            cnt_wide_writes++;
            cnt_sh_alloc++;
            gold_sh_free[g_hi_idx[l] - HI_LOCAL] = 1'b0;
            gold_sh_spec[g_hi_idx[l] - HI_LOCAL] = 1'b1;
            gold_sh_rob[g_hi_idx[l] - HI_LOCAL]  = {wb_rob_flag_q[l], wb_rob_idx_q[l]};
            gold_meta_v[dp] = 1'b1;
            gold_meta_i[dp] = g_hi_idx[l];
            gold_val[dp]    = wb_result_q[l];
          end else if (g_ovf[l]) begin
            cnt_ovf++;
            gold_meta_v[dp] = 1'b0;
            gold_meta_i[dp] = 0;
            gold_val[dp]    = sext40(wb_result_q[l]);
            if (g_rob[ridx].valid && g_rob[ridx].rob_tag == {wb_rob_flag_q[l], wb_rob_idx_q[l]})
              g_rob[ridx].ovf_self = 1'b1;
          end else begin
            cnt_narrow_writes++;
            gold_meta_v[dp] = 1'b0;
            gold_meta_i[dp] = 0;
            gold_val[dp]    = sext40(wb_result_q[l]);
          end
          if (g_rob[ridx].valid && g_rob[ridx].rob_tag == {wb_rob_flag_q[l], wb_rob_idx_q[l]}) begin
            g_rob[ridx].wb_done = 1'b1;
            if (preg_state[dp] == 1) preg_state[dp] = 2;
          end
        end
      end

      begin
        gold_hi_low = (mrf_pre < PRF_HI_THRESH);
        for (int i = 1; i <= DECODE_WIDTH; i++) gold_hi_ge[i] = (mrf_pre >= i);
      end
    end

    @(posedge clk);
    #1;
  endtask

  // Helper to squash speculative ROB entries younger than (or >=) a point in golden scheduler
  task automatic squash_rob_after(input logic [ROB_TAG_W-1:0] redir_tag, input logic keep_redir);
    for (int i = 0; i < ROB_NUM; i++) begin
      if (g_rob[i].valid) begin
        logic kill;
        kill = keep_redir
             ? ttg_rob_younger(g_rob[i].rob_tag[ROB_IDX_WIDTH-1:0], g_rob[i].rob_tag[ROB_IDX_WIDTH],
                               redir_tag[ROB_IDX_WIDTH-1:0], redir_tag[ROB_IDX_WIDTH])
             : (!ttg_rob_younger(redir_tag[ROB_IDX_WIDTH-1:0], redir_tag[ROB_IDX_WIDTH],
                                 g_rob[i].rob_tag[ROB_IDX_WIDTH-1:0], g_rob[i].rob_tag[ROB_IDX_WIDTH]));
        if (kill) begin
          if (g_rob[i].preg != 8'd0 && (preg_state[g_rob[i].preg] == 1 || preg_state[g_rob[i].preg] == 2))
            preg_state[g_rob[i].preg] = 0;
          g_rob[i].valid = 1'b0;
        end
      end
    end
  endtask

  // Main test stimulus
  initial begin
    int cyc = 0;
    reset_all();

    // ---- Directed Phase 1: 40b boundaries, p0 wide write, same-bank 6-wide overflow, keep_head=1/0 ----
    begin
      // Enqueue 12 instructions into ROB, write boundaries + wide values on same bank 0 -> trigger local+shared+ovf
      logic [63:0] bvals [11];
      bvals[0]  = 64'h0000_007F_FFFF_FFFF; // narrow
      bvals[1]  = 64'hFFFF_FF80_0000_0000; // narrow
      bvals[2]  = 64'h0000_0080_0000_0000; // wide bank 0 (loc0)
      bvals[3]  = 64'hFFFF_FF7F_FFFF_FFFF; // wide bank 0 (loc1)
      bvals[4]  = 64'h1234_5678_9ABC_DEF0; // wide bank 0 (sh0)
      bvals[5]  = 64'hFEED_FACE_CAFE_BABE; // wide bank 0 (sh1)
      bvals[6]  = 64'h8000_0000_0000_0000; // wide bank 0 (OVF!)
      bvals[7]  = 64'h7FFF_FFFF_FFFF_FFFF; // wide bank 0 (OVF! younger)
      bvals[8]  = 64'h0000_003F_FFFF_FFFF; // narrow Sv39 user
      bvals[9]  = 64'hFFFF_FFC0_0000_0000; // narrow Sv39 kernel
      bvals[10] = 64'hDEAD_BEEF_1122_3344; // wide to p0 (ignored!)

      for (int i = 0; i < 10; i++) begin
        int p, r;
        p = alloc_free_preg((i >= 2 && i <= 7) ? 0 : -1);
        r = int'(g_tail[ROB_IDX_WIDTH-1:0]);
        g_rob[r].valid    = 1'b1;
        g_rob[r].wb_sent  = 1'b1;
        g_rob[r].wb_done  = 1'b0;
        g_rob[r].ovf_self = 1'b0;
        g_rob[r].rd       = 5'(1 + (i % 31));
        g_rob[r].preg     = 8'(p);
        g_rob[r].old_preg = 8'(arch_rat[g_rob[r].rd]);
        g_rob[r].rob_tag  = g_tail;
        preg_state[p]     = 1;
        exe_valid[i]      = 1'b1;
        exe_dest_en[i]    = 1'b1;
        exe_dest_preg[i]  = PRF_IDX_WIDTH'(p);
        exe_result[i]     = bvals[i];
        exe_rob_idx[i]    = g_tail[ROB_IDX_WIDTH-1:0];
        exe_rob_flag[i]   = g_tail[ROB_IDX_WIDTH];
        g_tail            = g_tail + ROB_TAG_W'(1);
        g_rob_cnt++;
      end
      // Lane 10 writes wide to p0
      exe_valid[10]     = 1'b1;
      exe_dest_en[10]   = 1'b1;
      exe_dest_preg[10] = '0;
      exe_result[10]    = bvals[10];
      exe_rob_idx[10]   = g_tail[ROB_IDX_WIDTH-1:0];
      exe_rob_flag[10]  = g_tail[ROB_IDX_WIDTH];

      step_and_check(cyc++); // latches into prf_wb_pipe
      exe_valid = '0; exe_dest_en = '0;
      // Next cycle: wb_pipe -> prf_regfile (triggers local + shared + overflow!)
      step_and_check(cyc++);
      if (cnt_ovf == 0) $fatal(1, "Directed phase 1 did not trigger expected bank-0 wide overflow!");

      // Read back all 10 pregs + p0 across bank read ports
      for (int k = 0; k < 4; k++) begin
        rd_row[0][k] = ROW_W'(g_rob[2 + k].preg >> 2);
        rd_row[1][k] = '0;
        rd_row[2][k] = '0;
        rd_row[3][k] = '0;
      end
      step_and_check(cyc++);

      // Flush with keep_head=0 (simulates flush_self) -> all speculative slots reclaimed
      rob_flush_q           = 1'b1;
      rob_flush_keep_head_q = 1'b0;
      rob_flush_head_idx_q  = g_head[ROB_IDX_WIDTH-1:0];
      rob_flush_head_flag_q = g_head[ROB_IDX_WIDTH];
      squash_rob_after(g_head, 1'b0);
      g_head = '0; g_tail = '0; g_rob_cnt = 0;
      rob_head_idx_q  = '0;
      rob_head_flag_q = 1'b0;
      cnt_flush_drop++;
      step_and_check(cyc++);
      rob_flush_q = 1'b0;
      step_and_check(cyc++);
      if (gold_min_reach_free() != HI_REACH)
        $fatal(1, "Directed flush(keep_head=0) leaked Hi slots! mrf=%0d != %0d", gold_min_reach_free(), HI_REACH);
    end

    // ---- Randomized Phase 2: Full SSA Out-of-Order Backend Stress (NVEC cycles) ----
    // Models exact 1-cycle FLUSH_REG pipeline from back_top.sv (pend_flush_* latched into rob_flush_*_q next cycle).
    begin
      logic                 pend_flush, pend_keep_head;
      logic [ROB_TAG_W-1:0] pend_head_tag;
      pend_flush     = 1'b0;
      pend_keep_head = 1'b0;
      pend_head_tag  = '0;

    for (int iter = 0; iter < NVEC; iter++) begin
      logic        do_flush, do_keep_head, do_mispred;
      logic [ROB_TAG_W-1:0] redir_tag;
      logic [COMMIT_WIDTH-1:0] next_recl_p1_v;
      logic [7:0]              next_recl_p1_p [COMMIT_WIDTH];
      int          enq_max;

      // Drive registered FLUSH_REG outputs from previous cycle's ROB flush decision
      rob_flush_q           = pend_flush;
      rob_flush_keep_head_q = pend_keep_head;
      rob_flush_head_idx_q  = pend_head_tag[ROB_IDX_WIDTH-1:0];
      rob_flush_head_flag_q = pend_head_tag[ROB_IDX_WIDTH];

      // Drive 2-cycle delayed reclaim_q from previous cycle
      reclaim_valid = recl_p2_v;
      for (int c = 0; c < COMMIT_WIDTH; c++) reclaim_preg[c] = PRF_IDX_WIDTH'(recl_p2_p[c]);
      recl_p2_v = recl_p1_v;
      recl_p2_p = recl_p1_p;
      next_recl_p1_v = '0;
      for (int c = 0; c < COMMIT_WIDTH; c++) next_recl_p1_p[c] = '0;

      // Decide ROB events for THIS cycle (flush takes effect at prf_regfile NEXT cycle via FLUSH_REG!)
      do_flush     = 1'b0;
      do_keep_head = 1'b0;
      do_mispred   = 1'b0;
      redir_tag    = '0;

      if (!rob_flush_q && g_rob_cnt > 0 && g_rob[g_head[ROB_IDX_WIDTH-1:0]].ovf_self) begin
        // flush_self (keep_head = 0)
        do_flush     = 1'b1;
        do_keep_head = 1'b0;
        cnt_flush_drop++;
      end else if (!rob_flush_q && g_rob_cnt > 0 && (nxt_rng() % 120) == 0) begin
        // Random global flush: 50% committing head CSR (keep_head=1 if head wb_done), 50% trap (keep_head=0)
        int hi;
        hi = int'(g_head[ROB_IDX_WIDTH-1:0]);
        do_flush = 1'b1;
        if (g_rob[hi].wb_done && (nxt_rng() & 1) == 1) begin
          do_keep_head = 1'b1;
          cnt_flush_keep++;
        end else begin
          do_keep_head = 1'b0;
          cnt_flush_drop++;
        end
      end else if (!rob_flush_q && g_rob_cnt >= 2 && (nxt_rng() % 25) == 0) begin
        // Random branch misprediction at some in-flight ROB entry
        int off;
        off = int'(nxt_rng() % (g_rob_cnt - 1));
        do_mispred = 1'b1;
        redir_tag  = g_head + ROB_TAG_W'(off);
        cnt_mispred++;
      end

      dec_bcast_mispred           = !rob_flush_q && !do_flush && do_mispred;
      dec_bcast_redirect_rob_idx  = redir_tag[ROB_IDX_WIDTH-1:0];
      dec_bcast_redirect_rob_flag = redir_tag[ROB_IDX_WIDTH];

      // Drive WB lanes from in-flight not-yet-sent ROB entries (out-of-order!)
      exe_valid = '0; exe_dest_en = '0; exe_is_load = '0; exe_use_fres = '0; exe_rob_flag = '0;
      for (int l = 0; l < LANES; l++) begin
        exe_dest_preg[l] = '0; exe_result[l] = '0; exe_fresult[l] = '0; exe_rob_idx[l] = '0;
      end
      if (!rob_flush_q && !do_flush && g_rob_cnt > 0) begin
        int lane, start_off;
        lane = 0;
        start_off = int'(nxt_rng() % g_rob_cnt);
        for (int step = 0; step < g_rob_cnt && lane < LANES; step++) begin
          int off, r;
          off = (start_off + step) % g_rob_cnt;
          r   = int'((g_head + ROB_TAG_W'(off)) & ROB_TAG_W'(ROB_NUM - 1));
          if (g_rob[r].valid && !g_rob[r].wb_sent && (nxt_rng() % 3) != 0) begin
            logic [63:0] v;
            // Bias 45% wide to regularly stress pool saturation & spill!
            v = gen_val(((nxt_rng() % 100) < 45) ? 8 : -1);
            g_rob[r].wb_sent    = 1'b1;
            exe_valid[lane]     = 1'b1;
            exe_dest_en[lane]   = 1'b1;
            exe_use_fres[lane]  = (nxt_rng() & 1);
            exe_dest_preg[lane] = PRF_IDX_WIDTH'(g_rob[r].preg);
            exe_result[lane]    = v;
            exe_fresult[lane]   = v;
            exe_rob_idx[lane]   = g_rob[r].rob_tag[ROB_IDX_WIDTH-1:0];
            exe_rob_flag[lane]  = g_rob[r].rob_tag[ROB_IDX_WIDTH];
            lane++;
          end
        end
      end

      // Randomize 16 bank read ports across live/arch pregs + p0
      for (int b = 0; b < NBANK; b++) begin
        for (int k = 0; k < BANK_NRD; k++) begin
          rd_row[b][k] = ROW_W'(nxt_rng() % (NREG / NBANK));
        end
      end

      // Advance clock & check DUT vs Golden!
      step_and_check(cyc++);

      // Latch FLUSH_REG for NEXT cycle & update golden ROB head / commit / squash / enqueue
      pend_flush     = do_flush;
      pend_keep_head = do_keep_head;
      pend_head_tag  = g_head;

      if (rob_flush_q) begin
        // Pipeline was just flushed on this cycle's FLUSH_REG; stay empty for 1 cycle before refilling
      end else if (do_flush) begin
        int hi;
        hi = int'(g_head[ROB_IDX_WIDTH-1:0]);
        if (do_keep_head && g_rob[hi].valid) begin
          int rd, np, op;
          rd = int'(g_rob[hi].rd);
          np = int'(g_rob[hi].preg);
          op = arch_rat[rd];
          arch_rat[rd]  = np;
          preg_state[np] = 3;
          if (op != 0) begin
            preg_state[op] = 4;
            next_recl_p1_v[0] = 1'b1;
            next_recl_p1_p[0] = 8'(op);
          end
        end
        squash_rob_after(g_head, do_keep_head);
        g_rob[hi].valid = 1'b0;
        g_head = '0; g_tail = '0; g_rob_cnt = 0;
      end else if (do_mispred) begin
        squash_rob_after(redir_tag, 1'b1);
        g_tail    = redir_tag + ROB_TAG_W'(1);
        g_rob_cnt = int'((g_tail - g_head) & ROB_TAG_W'(ROB_NUM - 1));
      end else begin
        // Normal commit up to COMMIT_WIDTH ready head entries
        int n_cmt;
        n_cmt = 0;
        for (int c = 0; c < COMMIT_WIDTH && g_rob_cnt > 0; c++) begin
          int hi;
          hi = int'(g_head[ROB_IDX_WIDTH-1:0]);
          if (!g_rob[hi].valid || !g_rob[hi].wb_done || g_rob[hi].ovf_self) break;
          begin
            int rd, np, op;
            rd = int'(g_rob[hi].rd);
            np = int'(g_rob[hi].preg);
            op = arch_rat[rd];
            arch_rat[rd]   = np;
            preg_state[np] = 3;
            if (op != 0) begin
              preg_state[op] = 4;
              next_recl_p1_v[c] = 1'b1;
              next_recl_p1_p[c] = 8'(op);
            end
          end
          g_rob[hi].valid = 1'b0;
          g_head = g_head + ROB_TAG_W'(1);
          g_rob_cnt--;
          n_cmt++;
        end

        // Rename enqueue with S6a conservative throttle (matches ren_core.sv!)
        if (gold_hi_low) begin
          cnt_throttle++;
          if (g_rob_cnt > 0) enq_max = 0;
          else begin
            enq_max = 0;
            for (int i = 1; i <= DECODE_WIDTH; i++) if (gold_hi_ge[i]) enq_max = i;
          end
        end else begin
          enq_max = DECODE_WIDTH;
        end
        for (int e = 0; e < enq_max && g_rob_cnt < ROB_NUM - 4; e++) begin
          int p, r;
          p = alloc_free_preg(-1);
          if (p < 0) break;
          r = int'(g_tail[ROB_IDX_WIDTH-1:0]);
          g_rob[r].valid    = 1'b1;
          g_rob[r].wb_sent  = 1'b0;
          g_rob[r].wb_done  = 1'b0;
          g_rob[r].ovf_self = 1'b0;
          g_rob[r].rd       = 5'(1 + (nxt_rng() % 31));
          g_rob[r].preg     = 8'(p);
          g_rob[r].old_preg = 8'(arch_rat[g_rob[r].rd]);
          g_rob[r].rob_tag  = g_tail;
          preg_state[p]     = 1;
          g_tail            = g_tail + ROB_TAG_W'(1);
          g_rob_cnt++;
        end
      end

      recl_p1_v       = next_recl_p1_v;
      recl_p1_p       = next_recl_p1_p;
      rob_head_idx_q  = g_head[ROB_IDX_WIDTH-1:0];
      rob_head_flag_q = g_head[ROB_IDX_WIDTH];
    end
    end

    $display("S6A_PRF_EQ PASS: cycles=%0d reads=%0d wr=%0d (wide=%0d narrow=%0d loc=%0d sh=%0d ovf=%0d) throttle=%0d recl=%0d mispred=%0d flush_keep=%0d flush_drop=%0d",
             cyc, cnt_reads, cnt_writes, cnt_wide_writes, cnt_narrow_writes, cnt_loc_alloc, cnt_sh_alloc,
             cnt_ovf, cnt_throttle, cnt_reclaim, cnt_mispred, cnt_flush_keep, cnt_flush_drop);
    if (cnt_wide_writes < 1000 || cnt_sh_alloc < 100 || cnt_ovf < 10 || cnt_throttle < 10 ||
        cnt_reclaim < 1000 || cnt_mispred < 100 || cnt_flush_keep < 20 || cnt_flush_drop < 20) begin
      $fatal(1, "S6A_PRF_EQ coverage too low!");
    end
    $finish;
  end
endmodule
`default_nettype wire
