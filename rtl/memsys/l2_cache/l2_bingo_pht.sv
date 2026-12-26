`default_nettype none
// Ref: MemSubSystem/include/PmpHw.h (S4c: MICRO'22 PMP-6.75K-Tagged replacing L2 Bingo PHT)
// 1RW SRAM OPT (64 x 64 x 5b = 320b -> 5 x 64x64_wm) + PPT (128 x 2w x 136b -> 2 x 128x136)
// with 1b/set LRU, 5-state 1RW FSM (zero 1RW read/write conflict), divider-free dual-table
// frequency fusion, and zero-barrel-rotator relative prediction output pipeline.
module l2_bingo_pht
  import l2_pkg::*;
  import ttg_sram_pkg::*;
(
  input  logic                     clk,
  input  logic                     rst_n,
  input  logic [SRAM_SWEEP_AW-1:0] rst_sw_addr,
`ifdef VERILATOR
  input  sram_cfg_t                sram_cfg = DEFAULT_SRAM_CFG,
`else
  input  sram_cfg_t                sram_cfg,
`endif
  input  logic                 pred_pend_v,
  input  logic [L2_LINE_W-7:0] pred_pend_reg,
  input  logic [17:0]          pred_pend_key,
  input  logic [11:0]          pred_pend_pch,
  input  logic [5:0]           pred_pend_off,
  input  logic                 cmt_empty,
  input  logic [17:0]          cmt_head_key,
  input  logic [5:0]           cmt_head_off,
  input  logic [63:0]          cmt_head_mask,
  output logic                 pred_consume,
  output logic                 cmt_pop,
  output logic                 pred_out_v,
  output logic [L2_LINE_W-7:0] pred_out_reg,
  output logic [5:0]           pred_out_off,
  output logic [63:0]          pred_out_mask
);
  localparam int REG_W      = L2_LINE_W - 6;
  localparam int OPT_N      = L2_PMP_OPT_N;       // 64
  localparam int OPT_CBITS  = L2_PMP_OPT_CBITS;   // 5
  localparam int OPT_W      = 64 * OPT_CBITS;     // 320 (5 x sm12_hsrf_64x64_wm)
  localparam int PPT_SETS   = L2_PMP_PPT_SETS;    // 128
  localparam int PPT_WAYS   = L2_PMP_PPT_WAYS;    // 2
  localparam int PPT_TAGB   = L2_PMP_PPT_TAGB;    // 8
  localparam int PPT_BLKS   = L2_PMP_PPT_BLKS;    // 32
  localparam int PPT_CBITS  = L2_PMP_PPT_CBITS;   // 4
  localparam int PPT_CNTW   = PPT_BLKS * PPT_CBITS; // 128
  localparam int PPT_W      = PPT_TAGB + PPT_CNTW;  // 136 (1 x sm12_hsrf_128x136 per way)
  localparam int B_MAXDENSE = L2_BG_MAXDENSE;     // 48

  typedef enum logic [2:0] {
    ST_IDLE    = 3'd0,
    ST_PRED_RD = 3'd1,
    ST_PRED    = 3'd2,
    ST_CMT_RD  = 3'd3,
    ST_CMT     = 3'd4
  } fsm_t;

  function automatic logic [6:0] ppt_idx_fn(input logic [11:0] pch);
    return pch[6:0] ^ {2'b0, pch[11:7]};
  endfunction

  fsm_t             fsm_q, fsm_d;
  logic [REG_W-1:0] pred_cur_reg_q, pred_cur_reg_d;
  logic [11:0]      pred_cur_pch_q, pred_cur_pch_d;
  logic [5:0]       pred_cur_off_q, pred_cur_off_d;
  logic [11:0]      cmt_cur_pch_q,  cmt_cur_pch_d;
  logic [5:0]       cmt_cur_off_q,  cmt_cur_off_d;
  logic [63:0]      cmt_cur_mask_q, cmt_cur_mask_d;

  // 1-bit LRU per PPT set (reset-swept during !rst_n; pre-read into rd_ppt_lru_q at ST_IDLE)
  logic             ppt_lru_q [PPT_SETS];
  logic             rd_ppt_lru_q;

  logic                opt_rd_en, opt_wr_en;
  logic [5:0]          opt_rd_idx, opt_wr_idx;
  logic [OPT_W-1:0]    opt_wr_data;
  logic [OPT_W-1:0]    rd_opt_q, cap_opt_q;

  logic                ppt_rd_en;
  logic [6:0]          ppt_rd_idx, ppt_wr_idx;
  logic [PPT_WAYS-1:0] ppt_wr_en;
  logic [PPT_W-1:0]    ppt_wr_data;
  logic [PPT_W-1:0]    rd_ppt_q  [PPT_WAYS];
  logic [PPT_W-1:0]    cap_ppt_q [PPT_WAYS];

  logic                ppt_lru_we;
  logic [6:0]          ppt_lru_idx;
  logic                ppt_lru_wval;

  // OPT: 64 x 320b single-port synchronous 1RW RF (5 x sm12_hsrf_64x64_wm, INIT_SWEEP clears to 0)
  ttg_sram_1rw #(
    .DEPTH     (OPT_N),
    .WIDTH     (OPT_W),
    .MASK_W    (1),
    .INIT_VAL  ('0),
    .INIT_SWEEP(1'b1),
    .TAG       ("L2_PMP_OPT")
  ) u_opt_sram (
    .clk        (clk),
    .rst_n      (rst_n),
    .rst_sw_addr(rst_sw_addr),
    .en         (opt_wr_en || opt_rd_en),
    .we         (opt_wr_en),
    .addr       (opt_wr_en ? opt_wr_idx : opt_rd_idx),
    .wdata      (opt_wr_data),
    .wmask      (1'b1),
    .rdata      (rd_opt_q),
    .sram_cfg   (sram_cfg)
  );

  // PPT: 2 ways x 128 x 136b single-port synchronous 1RW RF (2 x sm12_hsrf_128x136, INIT_SWEEP clears to 0)
  for (genvar w = 0; w < PPT_WAYS; w++) begin : g_ppt_bank
    ttg_sram_1rw #(
      .DEPTH     (PPT_SETS),
      .WIDTH     (PPT_W),
      .MASK_W    (1),
      .INIT_VAL  ('0),
      .INIT_SWEEP(1'b1),
      .TAG       ("L2_PMP_PPT")
    ) u_sram (
      .clk        (clk),
      .rst_n      (rst_n),
      .rst_sw_addr(rst_sw_addr),
      .en         (ppt_wr_en[w] || ppt_rd_en),
      .we         (ppt_wr_en[w]),
      .addr       (ppt_wr_en[w] ? ppt_wr_idx : ppt_rd_idx),
      .wdata      (ppt_wr_data),
      .wmask      (1'b1),
      .rdata      (rd_ppt_q[w]),
      .sram_cfg   (sram_cfg)
    );
  end

  // =========================================================================
  // Stage 1: Prediction (ST_PRED) — divider-free OPT+PPT frequency fusion
  // =========================================================================
  logic [6:0]          pred_idx_p;
  logic [7:0]          pred_tag_p;
  logic [PPT_WAYS-1:0] pred_p_v, pred_p_eq;
  logic                pred_p_hit, pred_p_way;
  logic [PPT_CNTW-1:0] pred_ppt_cnts;
  logic [4:0]          o0;
  logic [3:0]          p0;
  logic [5:0]          p0_x3;
  logic                opt_v, ppt_v;
  logic [PPT_BLKS-1:0] pc_ge_3q, pc_ge_1h, pc_ge_1q;
  logic [62:0]         rel_pred;
  logic                pred_any;

  always_comb begin
    pred_idx_p = ppt_idx_fn(pred_cur_pch_q);
    pred_tag_p = pred_cur_pch_q[11:4];
    for (int w = 0; w < PPT_WAYS; w++) begin
      // Invariant: INIT_SWEEP=1 initializes cnt[0]==0; every commit sets coarse_mask[0]==1 so cnt[0] >= 1 forever
      pred_p_v[w]  = (cap_ppt_q[w][3:0] != 4'd0);
      pred_p_eq[w] = pred_p_v[w] && (cap_ppt_q[w][PPT_W-1:PPT_CNTW] == pred_tag_p);
    end
    pred_p_hit    = |pred_p_eq;
    pred_p_way    = pred_p_eq[0] ? 1'b0 : 1'b1;
    pred_ppt_cnts = pred_p_eq[0] ? cap_ppt_q[0][PPT_CNTW-1:0]
                  : (pred_p_eq[1] ? cap_ppt_q[1][PPT_CNTW-1:0] : '0);

    o0    = cap_opt_q[4:0];
    p0    = pred_ppt_cnts[3:0];
    opt_v = |o0[4:1];  // o0 >= 2
    ppt_v = |p0[3:1];  // p0 >= 2
    p0_x3 = {1'b0, p0, 1'b0} + {2'b00, p0};  // 3 * p0 (0..45)

    for (int g = 0; g < PPT_BLKS; g++) begin
      logic [3:0] pc;
      pc          = pred_ppt_cnts[4*g +: 4];
      pc_ge_3q[g] = ({pc, 2'b00} >= p0_x3);       // pc * 4 >= p0 * 3
      pc_ge_1h[g] = ({pc, 1'b0}  >= {1'b0, p0});  // pc * 2 >= p0
      pc_ge_1q[g] = ({pc, 2'b00} >= {2'b00, p0}); // pc * 4 >= p0
    end

    for (int d = 1; d < 64; d++) begin
      logic [4:0] oc;
      logic       oc_ge_1h, oc_ge_1q, oc_ge_1e;
      oc       = cap_opt_q[5*d +: 5];
      oc_ge_1h = ({oc, 1'b0}   >= {1'b0, o0});    // oc * 2 >= o0
      oc_ge_1q = ({oc, 2'b00}  >= {2'b00, o0});   // oc * 4 >= o0
      oc_ge_1e = ({oc, 3'b000} >= {3'b000, o0});  // oc * 8 >= o0

      if (ppt_v && opt_v) begin
        rel_pred[d - 1] = pc_ge_3q[d >> 1]
                       || (pc_ge_1q[d >> 1] && oc_ge_1q)
                       || (pc_ge_1h[d >> 1] && oc_ge_1e);
      end else if (ppt_v) begin
        rel_pred[d - 1] = pc_ge_1h[d >> 1];
      end else if (opt_v) begin
        rel_pred[d - 1] = oc_ge_1h;
      end else begin
        rel_pred[d - 1] = 1'b0;
      end
    end
    pred_any = |rel_pred;
  end

  // =========================================================================
  // Stage 2: Prediction output pipeline (zero barrel rotators!)
  // Because both OPT and PPT store relative offsets d=1..63, rotating hit_mask
  // right by (off+1) yields bit (d-1) == rel_pred[d] directly (bit 63 == 0).
  // =========================================================================
  logic             pout_v_q;
  logic [REG_W-1:0] pout_reg_q;
  logic [5:0]       pout_base_q;
  logic [62:0]      pout_rot_mask_q;
  logic [5:0]       pred_dense;

  ttg_popcount #(.N(63)) u_dense_cnt (.bits(pout_rot_mask_q), .count(pred_dense));

  // raw_mask had 1 (trigger bit) + popcount(rel_pred[63:1]); dense < 48 <=> pred_dense < 47
  assign pred_out_v    = pout_v_q && (pred_dense < 6'(B_MAXDENSE - 1));
  assign pred_out_reg  = pout_reg_q;
  assign pred_out_off  = pout_base_q;
  assign pred_out_mask = {1'b0, pout_rot_mask_q};

  // =========================================================================
  // Commit (ST_CMT) — relative pattern merge into OPT & 2-way tagged PPT
  // =========================================================================
  logic [6:0]          cmt_idx_p;
  logic [7:0]          cmt_tag_p;
  logic [PPT_WAYS-1:0] cmt_p_v, cmt_p_eq;
  logic                cmt_p_way;
  logic [63:0]         cmt_rel_rot, cmt_rel_mask;
  logic [PPT_BLKS-1:0] cmt_coarse_mask;
  logic                opt_halve, ppt_halve, w0_halve, w1_halve;
  logic [PPT_CNTW-1:0] sel_ppt_cnts;
  logic [OPT_W-1:0]    cmt_opt_wdata;
  logic [PPT_W-1:0]    cmt_ppt_wdata;

  always_comb begin
    cmt_idx_p = ppt_idx_fn(cmt_cur_pch_q);
    cmt_tag_p = cmt_cur_pch_q[11:4];

    for (int w = 0; w < PPT_WAYS; w++) begin
      cmt_p_v[w]  = (cap_ppt_q[w][3:0] != 4'd0);
      cmt_p_eq[w] = cmt_p_v[w] && (cap_ppt_q[w][PPT_W-1:PPT_CNTW] == cmt_tag_p);
    end

    if (cmt_p_eq[0])      cmt_p_way = 1'b0;
    else if (cmt_p_eq[1]) cmt_p_way = 1'b1;
    else if (!cmt_p_v[0]) cmt_p_way = 1'b0;
    else if (!cmt_p_v[1]) cmt_p_way = 1'b1;
    else                  cmt_p_way = rd_ppt_lru_q;

    cmt_rel_rot  = (cmt_cur_off_q == 6'd0) ? cmt_cur_mask_q
                 : ((cmt_cur_mask_q >> cmt_cur_off_q) | (cmt_cur_mask_q << (7'd64 - {1'b0, cmt_cur_off_q})));
    cmt_rel_mask = cmt_rel_rot | 64'd1;

    for (int g = 0; g < PPT_BLKS; g++) begin
      cmt_coarse_mask[g] = cmt_rel_mask[2*g] | cmt_rel_mask[2*g + 1];
    end

    // OPT merge: halve all 64 5b counters when cnt[0] saturates (== 31), then saturate-inc active offsets
    opt_halve = (cap_opt_q[4:0] == 5'd31);
    for (int d = 0; d < 64; d++) begin
      logic [4:0] co_raw, co_base, co_inc;
      co_raw  = cap_opt_q[5*d +: 5];
      co_base = opt_halve ? {1'b0, co_raw[4:1]} : co_raw;
      co_inc  = (co_base == 5'd31) ? 5'd31 : (co_base + 5'd1);
      cmt_opt_wdata[5*d +: 5] = cmt_rel_mask[d] ? co_inc : co_base;
    end

    // PPT merge: miss starts from 0 (decoupled from cmt_p_way / rd_ppt_lru_q)
    w0_halve     = (cap_ppt_q[0][3:0] == 4'd15);
    w1_halve     = (cap_ppt_q[1][3:0] == 4'd15);
    ppt_halve    = (cmt_p_eq[0] && w0_halve) || (cmt_p_eq[1] && w1_halve);
    sel_ppt_cnts = cmt_p_eq[0] ? cap_ppt_q[0][PPT_CNTW-1:0]
                 : (cmt_p_eq[1] ? cap_ppt_q[1][PPT_CNTW-1:0] : '0);

    cmt_ppt_wdata[PPT_W-1:PPT_CNTW] = cmt_tag_p;
    for (int g = 0; g < PPT_BLKS; g++) begin
      logic [3:0] cp_raw, cp_base, cp_inc;
      cp_raw  = sel_ppt_cnts[4*g +: 4];
      cp_base = ppt_halve ? {1'b0, cp_raw[3:1]} : cp_raw;
      cp_inc  = (cp_base == 4'd15) ? 4'd15 : (cp_base + 4'd1);
      cmt_ppt_wdata[4*g +: 4] = cmt_coarse_mask[g] ? cp_inc : cp_base;
    end
  end

  // =========================================================================
  // 5-state 1RW SRAM FSM (ST_IDLE reads only; ST_CMT writes only -> 0 conflicts)
  // =========================================================================
  always_comb begin
    fsm_d          = fsm_q;
    pred_consume   = 1'b0;
    cmt_pop        = 1'b0;
    pred_cur_reg_d = pred_cur_reg_q;
    pred_cur_pch_d = pred_cur_pch_q;
    pred_cur_off_d = pred_cur_off_q;
    cmt_cur_pch_d  = cmt_cur_pch_q;
    cmt_cur_off_d  = cmt_cur_off_q;
    cmt_cur_mask_d = cmt_cur_mask_q;

    opt_rd_en      = 1'b0;
    opt_rd_idx     = 6'd0;
    opt_wr_en      = 1'b0;
    opt_wr_idx     = cmt_cur_off_q;
    opt_wr_data    = cmt_opt_wdata;

    ppt_rd_en      = 1'b0;
    ppt_rd_idx     = 7'd0;
    ppt_wr_en      = '0;
    ppt_wr_idx     = cmt_idx_p;
    ppt_wr_data    = cmt_ppt_wdata;

    ppt_lru_we     = 1'b0;
    ppt_lru_idx    = 7'd0;
    ppt_lru_wval   = 1'b0;

    if (fsm_q == ST_PRED_RD) begin
      fsm_d = ST_PRED;
    end else if (fsm_q == ST_CMT_RD) begin
      fsm_d = ST_CMT;
    end else if (fsm_q == ST_PRED) begin
      if (pred_p_hit) begin
        ppt_lru_we   = 1'b1;
        ppt_lru_idx  = pred_idx_p;
        ppt_lru_wval = ~pred_p_way;
      end
      fsm_d = ST_IDLE;
    end else if (fsm_q == ST_CMT) begin
      opt_wr_en            = 1'b1;
      ppt_wr_en[cmt_p_way] = 1'b1;
      ppt_lru_we           = 1'b1;
      ppt_lru_idx          = cmt_idx_p;
      ppt_lru_wval         = ~cmt_p_way;
      fsm_d                = ST_IDLE;
    end else if (pred_pend_v) begin
      opt_rd_en      = 1'b1;
      opt_rd_idx     = pred_pend_off;
      ppt_rd_en      = 1'b1;
      ppt_rd_idx     = ppt_idx_fn(pred_pend_pch);
      pred_cur_reg_d = pred_pend_reg;
      pred_cur_pch_d = pred_pend_pch;
      pred_cur_off_d = pred_pend_off;
      pred_consume   = 1'b1;
      fsm_d          = ST_PRED_RD;
    end else if (!cmt_empty) begin
      opt_rd_en      = 1'b1;
      opt_rd_idx     = cmt_head_off;
      ppt_rd_en      = 1'b1;
      ppt_rd_idx     = ppt_idx_fn(cmt_head_key[17:6]);
      cmt_cur_pch_d  = cmt_head_key[17:6];
      cmt_cur_off_d  = cmt_head_off;
      cmt_cur_mask_d = cmt_head_mask;
      cmt_pop        = 1'b1;
      fsm_d          = ST_CMT_RD;
    end
  end

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      fsm_q           <= ST_IDLE;
      rd_ppt_lru_q    <= 1'b0;
      pout_v_q        <= 1'b0;
      pout_reg_q      <= '0;
      pout_base_q     <= 6'd0;
      pout_rot_mask_q <= 63'd0;
    end else begin
      fsm_q <= fsm_d;
      if (ppt_rd_en) rd_ppt_lru_q <= ppt_lru_q[ppt_rd_idx];
      pout_v_q <= (fsm_q == ST_PRED) && pred_any;
      if ((fsm_q == ST_PRED) && pred_any) begin
        pout_reg_q      <= pred_cur_reg_q;
        pout_base_q     <= pred_cur_off_q + 6'd1;
        pout_rot_mask_q <= rel_pred;
      end
    end
  end

  // Reset-sweep 128 x 1b PPT LRU array during !rst_n (single write port; zero reset-fanout spike)
  always_ff @(posedge clk) begin
    if (!rst_n) begin
      if (rst_sw_addr < SRAM_SWEEP_AW'(PPT_SETS)) ppt_lru_q[rst_sw_addr[6:0]] <= 1'b0;
    end else if (ppt_lru_we) begin
      ppt_lru_q[ppt_lru_idx] <= ppt_lru_wval;
    end
  end

  always_ff @(posedge clk) begin
    pred_cur_reg_q <= pred_cur_reg_d;
    pred_cur_pch_q <= pred_cur_pch_d;
    pred_cur_off_q <= pred_cur_off_d;
    cmt_cur_pch_q  <= cmt_cur_pch_d;
    cmt_cur_off_q  <= cmt_cur_off_d;
    cmt_cur_mask_q <= cmt_cur_mask_d;
    if ((fsm_q == ST_PRED_RD) || (fsm_q == ST_CMT_RD)) begin
      cap_opt_q <= rd_opt_q;
      for (int w = 0; w < PPT_WAYS; w++) cap_ppt_q[w] <= rd_ppt_q[w];
    end
  end

  logic unused_ok;
  assign unused_ok = &{1'b0, pred_pend_key, cmt_head_key[5:0]};

`ifndef SYNTHESIS
  // Shadow valid bitmap proving (cap_ppt_q[w][3:0] != 4'd0) is bit-exact equivalent to explicit valid bits
  logic [PPT_SETS-1:0][PPT_WAYS-1:0] sva_ppt_v_q;
  logic [PPT_WAYS-1:0]               sva_rd_ppt_v_q;
  always_ff @(posedge clk) begin
    if (!rst_n) begin
      sva_ppt_v_q    <= '0;
      sva_rd_ppt_v_q <= '0;
    end else begin
      if (ppt_rd_en) sva_rd_ppt_v_q <= sva_ppt_v_q[ppt_rd_idx];
      if (|ppt_wr_en) sva_ppt_v_q[ppt_wr_idx] <= sva_ppt_v_q[ppt_wr_idx] | ppt_wr_en;
    end
  end

  // Strict 1RW mutual exclusion on OPT and every PPT way bank
  assert property (@(posedge clk) disable iff (!rst_n) !(opt_rd_en && opt_wr_en));
  for (genvar w = 0; w < PPT_WAYS; w++) begin : g_sva_ppt_1rw
    assert property (@(posedge clk) disable iff (!rst_n) !(ppt_rd_en && ppt_wr_en[w]));
  end
  assert property (@(posedge clk) disable iff (!rst_n) $onehot0(ppt_wr_en));

  // Tag uniqueness per PPT set (at most 1 way matches)
  assert property (@(posedge clk) disable iff (!rst_n) (fsm_q == ST_PRED) |-> $onehot0(pred_p_eq));
  assert property (@(posedge clk) disable iff (!rst_n) (fsm_q == ST_CMT)  |-> $onehot0(cmt_p_eq));

  // Pre-read LRU exactness at ST_CMT
  assert property (@(posedge clk) disable iff (!rst_n)
    (fsm_q == ST_CMT) |-> (rd_ppt_lru_q == ppt_lru_q[cmt_idx_p]));

  // Mathematical equivalence of (cnt[0] != 0) valid bit vs explicit valid array
  assert property (@(posedge clk) disable iff (!rst_n)
    ((fsm_q == ST_PRED) || (fsm_q == ST_CMT)) |-> (pred_p_v == sva_rd_ppt_v_q));
`endif
endmodule
`default_nettype wire
