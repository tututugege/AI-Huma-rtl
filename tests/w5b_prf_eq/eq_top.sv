// Directed + randomized equivalence test for W5-B PRF changes:
//   1. prf_bypass: 4x(4:1) bank-first mux + rf_k_sel collapse + final 2:1 lsu_byp mux vs golden model
//   2. prf_wb_pipe: F14b/c HAS_INT_RES / HAS_LD_ROB + exe_use_fres + wb_int_wen_q vs golden model
// Supports -DFAULT_INJ={1,2,3} to verify fault-injection sensitivity.
`default_nettype none

module eq_top
  import ttg_cfg_pkg::*;
#(
  parameter int NVEC = 200000
);
  logic clk = 1'b0;
  always #5 clk = ~clk;
  localparam int WL       = WB_LANES;
  localparam int INT_WL   = WB_FP_BASE + 1;
  localparam int NBANK    = PRF_BANK_NUM;
  localparam int K        = PRF_BANK_RD_PORTS;
  localparam int RF_N     = NBANK * K;
  localparam int BANK_W   = $clog2(NBANK);
  localparam int EXU_N    = ALU_NUM;
  localparam int LSUB_N   = LSU_LOAD_WB_WIDTH;
  localparam int W        = XLEN_BITS;

  function automatic logic [WL-1:0] mk_int_res_mask();
    logic [WL-1:0] m = '0;
    for (int l = 0; l < WB_FP_BASE; l++) m[l] = 1'b1;
    m[WL - 1] = 1'b1;
    return m;
  endfunction
  function automatic logic [WL-1:0] mk_ld_rob_mask();
    logic [WL-1:0] m = '0;
    for (int j = 0; j < LSU_LOAD_WB_WIDTH; j++) m[WB_LD_BASE + j] = 1'b1;
    return m;
  endfunction
  localparam logic [WL-1:0] INT_RES_MASK = mk_int_res_mask();
  localparam logic [WL-1:0] LD_ROB_MASK  = mk_ld_rob_mask();

  // ---- 1. prf_bypass signals ----
  logic                     bp_src_en;
  logic [PRF_IDX_WIDTH-1:0] bp_src_preg;
  logic [RF_N-1:0]          bp_rf_sel;
  logic [W-1:0]             bp_rf_bank_data   [RF_N];
  logic [INT_WL-1:0]        bp_wb_hits;
  logic [W-1:0]             bp_wb_result      [INT_WL];
  logic [EXU_N-1:0]         bp_fu_sel;
  logic [W-1:0]             bp_fu_result      [EXU_N];
  logic [LSUB_N-1:0]        bp_lsu_valid;
  logic [PRF_IDX_WIDTH-1:0] bp_lsu_preg       [LSUB_N];
  logic [W-1:0]             bp_lsu_result     [LSUB_N];
  logic [W-1:0]             bp_rdata_dut;

  prf_bypass #(.WBL(INT_WL), .EXU_N(EXU_N), .LSUB_N(LSUB_N), .NBANK(NBANK), .K(K), .RF_N(RF_N), .W(W)) u_bp (
    .src_en         (bp_src_en),
    .src_preg       (bp_src_preg),
    .rf_sel         (bp_rf_sel),
    .rf_bank_data   (bp_rf_bank_data),
    .wb_hits        (bp_wb_hits),
    .wb_result      (bp_wb_result),
    .fu_sel         (bp_fu_sel),
    .fu_result      (bp_fu_result),
    .lsu_byp_valid  (bp_lsu_valid),
    .lsu_byp_preg   (bp_lsu_preg),
    .lsu_byp_result (bp_lsu_result),
    .rdata          (bp_rdata_dut)
  );

  // ---- 2. prf_wb_pipe signals ----
  logic                     wb_rst_n, wb_flush, wb_mispred, wb_bcast_flag;
  logic [ROB_IDX_WIDTH-1:0] wb_bcast_idx;
  logic [WL-1:0]            exe_valid, exe_dest_en, exe_is_load, exe_use_fres, exe_rob_flag;
  logic [PRF_IDX_WIDTH-1:0] exe_dest_preg [WL];
  logic [W-1:0]             exe_result    [WL];
  logic [W-1:0]             exe_fresult   [WL];
  logic [ROB_IDX_WIDTH-1:0] exe_rob_idx   [WL];
  logic [WL-1:0]            wb_wen_q, wb_int_wen_q, wb_is_load_q, wb_rob_flag;
  logic [PRF_IDX_WIDTH-1:0] wb_dest_preg_q [WL];
  logic [W-1:0]             wb_result      [WL];
  logic [ROB_IDX_WIDTH-1:0] wb_rob_idx     [WL];

  prf_wb_pipe #(.LANES(WL), .HAS_INT_RES(INT_RES_MASK), .HAS_LD_ROB(LD_ROB_MASK)) u_wb (
    .clk, .rst_n(wb_rst_n),
    .flush          (wb_flush),
    .bcast_mispred  (wb_mispred),
    .bcast_rob_idx  (wb_bcast_idx),
    .bcast_rob_flag (wb_bcast_flag),
    .exe_valid      (exe_valid),
    .exe_dest_en    (exe_dest_en),
    .exe_is_load    (exe_is_load),
    .exe_use_fres   (exe_use_fres),
    .exe_dest_preg  (exe_dest_preg),
    .exe_result     (exe_result),
    .exe_fresult    (exe_fresult),
    .exe_rob_idx    (exe_rob_idx),
    .exe_rob_flag   (exe_rob_flag),
    .wb_wen_q       (wb_wen_q),
    .wb_int_wen_q   (wb_int_wen_q),
    .wb_is_wide     (),
    .wb_is_load_q   (wb_is_load_q),
    .wb_dest_preg_q (wb_dest_preg_q),
    .wb_result      (wb_result),
    .wb_rob_idx     (wb_rob_idx),
    .wb_rob_flag    (wb_rob_flag)
  );

  // Golden bypass model
  function automatic logic [W-1:0] ref_bypass(
    input logic                     src_en,
    input logic [PRF_IDX_WIDTH-1:0] src_preg,
    input logic [RF_N-1:0]          rf_sel,
    input logic [W-1:0]             rf_bank_data [RF_N],
    input logic [INT_WL-1:0]        wb_hits,
    input logic [W-1:0]             wb_result    [INT_WL],
    input logic [EXU_N-1:0]         fu_sel,
    input logic [W-1:0]             fu_result    [EXU_N],
    input logic [LSUB_N-1:0]        lsu_valid,
    input logic [PRF_IDX_WIDTH-1:0] lsu_preg     [LSUB_N],
    input logic [W-1:0]             lsu_result   [LSUB_N]
  );
    logic [W-1:0] rf_d, wb_d, fu_d, lsu_d;
    logic [LSUB_N-1:0] lhits;
    rf_d = '0; for (int i = 0; i < RF_N; i++)   if (rf_sel[i])  rf_d |= rf_bank_data[i];
    wb_d = '0; for (int i = 0; i < INT_WL; i++) if (wb_hits[i]) wb_d |= wb_result[i];
    fu_d = '0; for (int i = 0; i < EXU_N; i++)  if (fu_sel[i])  fu_d |= fu_result[i];
    lhits = '0;
    lsu_d = '0;
    for (int i = 0; i < LSUB_N; i++) begin
      if (lsu_valid[i] && (lsu_preg[i] == src_preg)) begin
        lhits[i] = 1'b1;
        lsu_d |= lsu_result[i];
      end
    end
    if (!src_en || src_preg == '0) return '0;
    if (|fu_sel)   return fu_d;
    if (|lhits)    return lsu_d;
    if (|wb_hits)  return wb_d;
    return rf_d;
  endfunction

  function automatic logic [63:0] xorshift64(input logic [63:0] s);
    logic [63:0] x;
    x = s;
    x ^= x << 13;
    x ^= x >> 7;
    x ^= x << 17;
    return x;
  endfunction

  logic [63:0] seed = 64'hCAFE_BABE_5B00_0001;
  int mismatches = 0;
  int bp_hit_fu = 0, bp_hit_lsu = 0, bp_hit_wb = 0, bp_hit_rf = 0;
  logic [WL-1:0]            exp_wen_q, exp_int_wen_q, exp_is_load_q, exp_rob_flag_q;
  logic [PRF_IDX_WIDTH-1:0] exp_dest_q [WL];
  logic [W-1:0]             exp_res_q  [WL];
  logic [ROB_IDX_WIDTH-1:0] exp_ridx_q [WL];

  initial begin
    // Reset wb_pipe
    wb_rst_n = 1'b0;
    wb_flush = 1'b0; wb_mispred = 1'b0; wb_bcast_idx = '0; wb_bcast_flag = 1'b0;
    exe_valid = '0; exe_dest_en = '0; exe_is_load = '0; exe_use_fres = '0; exe_rob_flag = '0;
    for (int l = 0; l < WL; l++) begin
      exe_dest_preg[l] = '0; exe_result[l] = '0; exe_fresult[l] = '0; exe_rob_idx[l] = '0;
      exp_dest_q[l] = '0; exp_res_q[l] = '0; exp_ridx_q[l] = '0;
    end
    exp_wen_q = '0; exp_int_wen_q = '0; exp_is_load_q = '0; exp_rob_flag_q = '0;
    repeat (3) @(posedge clk);
    wb_rst_n = 1'b1;

    for (int v = 0; v < NVEC; v++) begin
      logic [63:0] r;
      logic [W-1:0] exp_bp;
      logic [BANK_W-1:0] bsel;
      int ksel, wsel, fsel, lsel;

      // Drive prf_bypass inputs
      seed = xorshift64(seed); r = seed;
      bp_src_en   = (r[2:0] != 3'd0);
      bp_src_preg = (r[7:3] == 5'd0) ? '0 : {1'b0, r[15:8]};
      bsel        = bp_src_preg[BANK_W-1:0];
      ksel        = int'(r[17:16]);
      bp_rf_sel   = '0;
      if (r[18]) bp_rf_sel[int'(bsel) * K + ksel] = 1'b1;
      for (int i = 0; i < RF_N; i++) begin
        seed = xorshift64(seed); bp_rf_bank_data[i] = seed;
      end

      bp_wb_hits = '0;
      if (r[20:19] == 2'd1) begin
        seed = xorshift64(seed); wsel = int'(seed % 64'(INT_WL));
        bp_wb_hits[wsel] = 1'b1;
      end
      for (int i = 0; i < INT_WL; i++) begin
        seed = xorshift64(seed); bp_wb_result[i] = seed;
      end

      bp_fu_sel = '0;
      if (r[22:21] == 2'd1) begin
        seed = xorshift64(seed); fsel = int'(seed % 64'(EXU_N));
        bp_fu_sel[fsel] = 1'b1;
      end
      for (int i = 0; i < EXU_N; i++) begin
        seed = xorshift64(seed); bp_fu_result[i] = seed;
      end

      bp_lsu_valid = '0;
      for (int i = 0; i < LSUB_N; i++) begin
        logic [63:0] rl;
        seed = xorshift64(seed); rl = seed;
        bp_lsu_valid[i]  = rl[0];
        bp_lsu_preg[i]   = rl[PRF_IDX_WIDTH:1];
        seed = xorshift64(seed); bp_lsu_result[i] = seed;
      end
      if (r[24:23] == 2'd1) begin
        lsel = int'(r[26:25]);
        bp_lsu_valid[lsel] = 1'b1;
        bp_lsu_preg[lsel]  = bp_src_preg;
      end

      // Drive prf_wb_pipe inputs
      seed = xorshift64(seed); r = seed;
      wb_flush      = (r[3:0] == 4'hF);
      wb_mispred    = (r[7:4] == 4'hE);
      wb_bcast_idx  = r[15:8];
      wb_bcast_flag = r[16];
      for (int l = 0; l < WL; l++) begin
        logic [63:0] rw;
        seed = xorshift64(seed); rw = seed;
        exe_valid[l]     = rw[0];
        exe_dest_en[l]   = rw[1];
        exe_is_load[l]   = (l >= WB_LD_BASE && l < WB_LD_BASE + LSU_LOAD_WB_WIDTH) ? rw[2] : 1'b0;
        exe_use_fres[l]  = rw[3];
        exe_rob_flag[l]  = rw[4];
        exe_rob_idx[l]   = rw[12:5];
        exe_dest_preg[l] = (rw[14:13] == 2'b11) ? (PRF_IDX_WIDTH'(FP_TAG_BASE) + PRF_IDX_WIDTH'(rw[21:15]))
                                                : PRF_IDX_WIDTH'(rw[22:15]);
        seed = xorshift64(seed); exe_result[l]  = seed;
        seed = xorshift64(seed); exe_fresult[l] = seed;
      end

      #1;
      // Check prf_bypass
      exp_bp = ref_bypass(bp_src_en, bp_src_preg, bp_rf_sel, bp_rf_bank_data,
                          bp_wb_hits, bp_wb_result, bp_fu_sel, bp_fu_result,
                          bp_lsu_valid, bp_lsu_preg, bp_lsu_result);
      if (bp_rdata_dut !== exp_bp) begin
        if (mismatches < 5)
          $display("FAIL bypass v=%0d preg=%0d rf_sel=%b fu=%b wb=%b lsu_v=%b dut=%h exp=%h",
                   v, bp_src_preg, bp_rf_sel, bp_fu_sel, bp_wb_hits, bp_lsu_valid, bp_rdata_dut, exp_bp);
        mismatches++;
      end else if (bp_src_en && bp_src_preg != '0) begin
        if (|bp_fu_sel) bp_hit_fu++;
        else if (bp_lsu_valid[0] && bp_lsu_preg[0] == bp_src_preg ||
                 bp_lsu_valid[1] && bp_lsu_preg[1] == bp_src_preg ||
                 bp_lsu_valid[2] && bp_lsu_preg[2] == bp_src_preg ||
                 bp_lsu_valid[3] && bp_lsu_preg[3] == bp_src_preg) bp_hit_lsu++;
        else if (|bp_wb_hits) bp_hit_wb++;
        else if (|bp_rf_sel) bp_hit_rf++;
      end

      // Compute expected wb_pipe next state before clock edge
      for (int l = 0; l < WL; l++) begin
        logic w_d;
        w_d = !wb_flush && exe_valid[l] && exe_dest_en[l] &&
              !(wb_mispred && ttg_util_pkg::ttg_rob_younger(exe_rob_idx[l], exe_rob_flag[l],
                                                            wb_bcast_idx, wb_bcast_flag));
        exp_wen_q[l]     = w_d;
        exp_int_wen_q[l] = w_d && (exe_dest_preg[l] < PRF_IDX_WIDTH'(PRF_NUM));
        exp_is_load_q[l] = exe_is_load[l];
        exp_dest_q[l]    = exe_dest_preg[l];
        exp_res_q[l]     = INT_RES_MASK[l] ? (exe_use_fres[l] ? exe_fresult[l] : exe_result[l]) : '0;
        exp_ridx_q[l]    = LD_ROB_MASK[l]  ? exe_rob_idx[l]  : '0;
        exp_rob_flag_q[l] = LD_ROB_MASK[l] ? exe_rob_flag[l] : 1'b0;
      end

      @(posedge clk);
      #1;
      if (wb_wen_q !== exp_wen_q || wb_int_wen_q !== exp_int_wen_q ||
          wb_is_load_q !== exp_is_load_q || wb_rob_flag !== exp_rob_flag_q) begin
        if (mismatches < 5)
          $display("FAIL wb_pipe ctrl v=%0d wen=%b/%b iwen=%b/%b ld=%b/%b rflg=%b/%b",
                   v, wb_wen_q, exp_wen_q, wb_int_wen_q, exp_int_wen_q,
                   wb_is_load_q, exp_is_load_q, wb_rob_flag, exp_rob_flag_q);
        mismatches++;
      end
      for (int l = 0; l < WL; l++) begin
        if (wb_dest_preg_q[l] !== exp_dest_q[l] || wb_result[l] !== exp_res_q[l] || wb_rob_idx[l] !== exp_ridx_q[l]) begin
          if (mismatches < 5)
            $display("FAIL wb_pipe lane=%0d v=%0d dest=%0d/%0d res=%h/%h ridx=%0d/%0d",
                     l, v, wb_dest_preg_q[l], exp_dest_q[l], wb_result[l], exp_res_q[l], wb_rob_idx[l], exp_ridx_q[l]);
          mismatches++;
        end
      end
    end

    if (mismatches == 0) begin
      $display("PASS w5b_prf_eq: %0d vectors (fu=%0d lsu=%0d wb=%0d rf=%0d), 0 mismatches",
               NVEC, bp_hit_fu, bp_hit_lsu, bp_hit_wb, bp_hit_rf);
      $finish;
    end else begin
      $display("FAIL w5b_prf_eq: %0d mismatches", mismatches);
      $fatal(1, "w5b_prf_eq failed");
    end
  end
endmodule

`default_nettype wire
