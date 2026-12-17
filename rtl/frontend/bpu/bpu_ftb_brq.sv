// Ref: front-end/BPU/BPU_pipe.h  FTB_BRQ (16-entry BRQ + single-bank u_rec + T0->T1 training register)
`default_nettype none

module bpu_ftb_brq import ttg_cfg_pkg::*; import bpu_pkg::*; import bpu_stage_pkg::*; import bpu_types_pkg::*;
  import ttg_sram_pkg::*; (
  input  logic                     clk,
  input  logic                     rst_n,
  input  logic [SRAM_SWEEP_AW-1:0] rst_sw_addr,
`ifdef VERILATOR
  input  sram_cfg_t                sram_cfg = DEFAULT_SRAM_CFG,
`else
  input  sram_cfg_t                sram_cfg,
`endif
  // S2 ftb_rec single write port
  input  logic                    rec_wr_en,
  input  logic [FTB_REC_W-1:0]    rec_wr_addr,
  input  ftb_rec_t                rec_wr_data,
  // 8-lane commit stream
  input  logic [NCOMMIT-1:0]      upd_valid,
  input  logic [XLEN_BITS-1:0]    base_pc    [NCOMMIT],
  input  logic [NCOMMIT-1:0]      actual_dir,
  input  logic [NCOMMIT-1:0]      upd_is_rvc,
  input  logic [2:0]              br_type    [NCOMMIT],
  input  logic [XLEN_BITS-1:0]    target     [NCOMMIT],
  input  logic [NCOMMIT-1:0]      pred_dir,
  input  logic [NCOMMIT-1:0]      alt_pred,
  input  logic [PCPN_W-1:0]       pcpn       [NCOMMIT],
  input  logic [FTB_BLK_ID_W-1:0] blk_id     [NCOMMIT],
  // 2-cycle registered head output (T0 -> T1: decoupled from the u_rec read)
  output logic                    upd_en,
  output logic [XLEN_BITS-1:0]    upd_start,
  output ex_fh_tag_t              upd_ex_fh_tag,
  output logic                    upd_ah_v,
  output logic                    upd_ah_self0,
  output logic [XLEN_BITS-1:0]    upd_ah_key_base,
  output logic [XLEN_BITS-1:0]    upd_prev_base,
  output logic [EX_TN*EX_TAGE_IDX_W-1:0] train_idx,
  output ftb1_lookup_meta_t       upd_ftb1_meta,
  output ah_pred_meta_t           upd_ah_meta,
  output sc_fh_t                  upd_sc_fh,
  output sc_scalar_ck_t           upd_sc_sc,
  output logic [SC_BLKLHT_B-1:0]  upd_sc_blk_lht,
  output logic [FTB_SLOTS-1:0]    upd_sc_pred_mask,
  output logic [FTB_SLOTS-1:0]    upd_sc_low_conf_mask,
  output bt_meta_t                upd_bt_meta,
  output ftb_br_upd_t             upd_br,
  output ftb_upd_pre_t            upd_pre,
  output logic [XLEN_BITS-1:0]    upd_pc,
  // T0 pop notification for architectural SC blk_lht update (Ref: BPU_pipe.h Step 1)
  output logic                    t0_pop_cond,
  output logic [FTB_VA_BITS-1:0]  t0_pop_base,
  output logic                    t0_pop_dir
);

  localparam int PTR_W    = $clog2(FTB_BRQ_N);
  localparam int CNT_W    = $clog2(FTB_BRQ_N + 1);
  localparam int REC_BITS = $bits(ftb_rec_t);

  typedef struct packed {
    logic [FTB_BLK_ID_W-1:0] blk_id;
    logic [FTB_VA_BITS-1:0]  pc;
    logic                    is_rvc;
    logic [2:0]              br_type;
    logic                    actual_dir;
    logic                    pred_dir;
    logic                    alt_pred;
    logic [PCPN_W-1:0]       pcpn;
    logic [FTB_VA_BITS-1:0]  target;
  } brq_ent_t;

  brq_ent_t [FTB_BRQ_N-1:0] brq_q;
  brq_ent_t [FTB_BRQ_N-1:0] brq_d;
  logic [PTR_W-1:0] head_q, head_d;
  logic [CNT_W-1:0] cnt_q, cnt_d;

  logic [FTB_REC_W-1:0] next_rec_id;
  logic [REC_BITS-1:0]  rec_rd_raw;
  logic [REC_BITS-1:0]  bk_rdata [2];
  logic                 head_rd_v_q, head_rd_v_d;
  logic                 head_rd_bk_q, head_rd_bk_d;
  logic                 do_pop, need_rd, rd_bk, wr_bk, rd_conflict, rd_fire;

  logic [NCOMMIT-1:0] enq_req;
  for (genvar lane = 0; lane < NCOMMIT; lane++) begin : g_enq_req
    assign enq_req[lane] = upd_valid[lane] && br_type[lane] != BR_NONCTL;
  end

  // Next cycle's head blk_id:
  // - If !do_pop and queue non-empty (previous pre-read conflicted with S2 write), retry current head.
  // - Else if do_pop and cnt_q > 1, advance to head_q + 1.
  // - Else (queue becomes empty before enqueue), pick first arriving commit branch lane.
  always_comb begin
    next_rec_id = '0;
    for (int i = NCOMMIT-1; i >= 0; i--)
      if (enq_req[i]) next_rec_id = blk_id[i][FTB_REC_W-1:0];
    if (!do_pop && (cnt_q != '0))
      next_rec_id = brq_q[head_q].blk_id[FTB_REC_W-1:0];
    else if (do_pop && (cnt_q > CNT_W'(1)))
      next_rec_id = brq_q[head_q + PTR_W'(1)].blk_id[FTB_REC_W-1:0];
  end
  assign need_rd     = (!do_pop && (cnt_q != '0)) || (do_pop && (cnt_q > CNT_W'(1))) || (|enq_req);
  assign rd_bk       = next_rec_id[0];
  assign wr_bk       = rec_wr_addr[0];
  assign rd_conflict = rec_wr_en && (rd_bk == wr_bk);
  assign rd_fire     = need_rd && !rd_conflict;
  assign head_rd_v_d = rd_fire;
  assign head_rd_bk_d = rd_bk;

  // Even/odd 2-bank pure single-port 1RW SRAM (2 x 256 x REC_BITS), write-priority on S2 rec_wr_en.
  // Since blk_seq_q increments +1 per write, a bank written this cycle is guaranteed free next cycle.
  for (genvar b = 0; b < 2; b++) begin : g_rec_bk
    logic                 bk_we, bk_re, bk_en;
    logic [FTB_REC_W-2:0] bk_addr;
    assign bk_we   = rec_wr_en && (wr_bk == 1'(b));
    assign bk_re   = rd_fire && (rd_bk == 1'(b));
    assign bk_en   = bk_we || bk_re;
    assign bk_addr = bk_we ? rec_wr_addr[FTB_REC_W-1:1] : next_rec_id[FTB_REC_W-1:1];
    ttg_sram_1rw #(
      .DEPTH      (FTB_REC_N / 2),
      .WIDTH      (REC_BITS),
      .MASK_W     (1),
      .TAG        ("BPU_FTB_REC")
    ) u_rec_bk (
      .clk  (clk), .rst_n(rst_n), .rst_sw_addr(rst_sw_addr),
      .en   (bk_en),
      .we   (bk_we),
      .addr (bk_addr),
      .wdata(REC_BITS'(rec_wr_data)),
      .wmask(1'b1),
      .rdata(bk_rdata[b]),
      .sram_cfg(sram_cfg)
    );
  end
  assign rec_rd_raw = head_rd_bk_q ? bk_rdata[1] : bk_rdata[0];

  // ---- Stage T0 decode -> Stage T1 pipeline registers ----
  logic                 carried, in_blk, t1_v_d;
  brq_ent_t             q_head;
  ftb_rec_t             rc;
  ftb_br_upd_t          t1_br_d;
  ftb_upd_pre_t         t1_pre_d;

  logic                   train_t1_v_q;
  /* verilator lint_off UNUSEDSIGNAL */
  ftb_rec_t               train_t1_rc_q;
  /* verilator lint_on UNUSEDSIGNAL */
  ftb_br_upd_t            train_t1_br_q;
  ftb_upd_pre_t           train_t1_pre_q;
  logic [FTB_VA_BITS-1:0] train_t1_pc_q;

  always_comb begin
    logic [FTB_VA_BITS-1:0] q_pc_p1;
    logic [10:0]            diff11;
    logic                   same_page, in_page_rng;
    do_pop    = (cnt_q != '0) && head_rd_v_q;
    q_head    = brq_q[head_q];
    rc        = ftb_rec_t'(rec_rd_raw);
    // T=0 38-bit Sv39 halfword arithmetic (replaces 64-bit block_bnd + 2x 64-bit cmp + 64-bit sub)
    q_pc_p1     = q_head.pc + FTB_VA_BITS'(1);
    carried     = (rc.base == q_pc_p1) &&
                  ((rc.base[FTB_VA_BITS-1] == q_head.pc[FTB_VA_BITS-1]) || (q_head.pc == {FTB_VA_BITS{1'b1}}));
    same_page   = (q_head.pc[FTB_VA_BITS-1:11] == rc.base[FTB_VA_BITS-1:11]);
    diff11      = q_head.pc[10:0] - rc.base[10:0];
    in_page_rng = same_page && (q_head.pc[10:0] >= rc.base[10:0]) && (diff11[10:4] == 7'd0);
    in_blk      = carried || in_page_rng;
    t1_v_d      = do_pop && rc.valid && (rc.id == q_head.blk_id) && in_blk;

    t1_br_d.offset     = carried ? 4'd0 : diff11[3:0];
    t1_br_d.carried    = carried;
    t1_br_d.is_rvc     = q_head.is_rvc;
    t1_br_d.br_type    = q_head.br_type;
    t1_br_d.actual_dir = q_head.actual_dir;
    t1_br_d.pred_dir   = q_head.pred_dir;
    t1_br_d.alt_pred   = q_head.alt_pred;
    t1_br_d.pcpn       = q_head.pcpn;
    t1_br_d.target     = sv39_unpack(q_head.target);
    // Precompute T1 hash (set_idx/tag), FF-only off12_val (bpc_va == q_head.pc whenever in_blk), and is_far_upd
    t1_pre_d = ftb_make_upd_pre(rc.base, q_head.pc, q_head.target, q_head.br_type, q_head.actual_dir);
  end

  assign upd_en               = train_t1_v_q;
  assign upd_start            = sv39_unpack(train_t1_rc_q.base);
  assign upd_ex_fh_tag        = train_t1_rc_q.ex_fh_tag;
  assign upd_ah_v             = train_t1_rc_q.ah_v;
  assign upd_ah_self0         = train_t1_rc_q.ah_self0;
  assign upd_ah_key_base      = sv39_unpack(train_t1_rc_q.ah_key_base);
  assign upd_prev_base        = sv39_unpack(train_t1_rc_q.prev_base);
  assign train_idx            = train_t1_rc_q.train_idx;
  assign upd_ftb1_meta        = train_t1_rc_q.ftb1_meta;
  assign upd_ah_meta          = train_t1_rc_q.ah_meta;
  assign upd_sc_fh            = train_t1_rc_q.sc_fh;
  assign upd_sc_sc            = train_t1_rc_q.sc_sc;
  assign upd_sc_blk_lht       = train_t1_rc_q.sc_blk_lht;
  assign upd_sc_pred_mask     = train_t1_rc_q.sc_pred_mask;
  assign upd_sc_low_conf_mask = train_t1_rc_q.sc_low_conf_mask;
  assign upd_bt_meta          = train_t1_rc_q.bt_meta;
  assign upd_br               = train_t1_br_q;
  assign upd_pre              = train_t1_pre_q;
  assign upd_pc               = sv39_unpack(train_t1_pc_q);

  assign t0_pop_cond          = t1_v_d && (q_head.br_type == BR_DIRECT);
  assign t0_pop_base          = rc.base;
  assign t0_pop_dir           = q_head.actual_dir;

  // ---- Parallel prefix-sum 8-lane enqueue + parallel slot write (after pop frees 1 slot) ----
  localparam int ENQ_STAGES = (NCOMMIT > 1) ? $clog2(NCOMMIT) : 0;
  localparam int BRQ_ENT_W  = $bits(brq_ent_t);

  logic [CNT_W-1:0]     enq_pre [(ENQ_STAGES + 1) * NCOMMIT];
  logic [CNT_W-1:0]     enq_pfx [NCOMMIT];
  logic [CNT_W-1:0]     tot_enq, base_cnt, free_cnt;
  logic [PTR_W-1:0]     base_tail;
  logic [PTR_W-1:0]     enq_idx [NCOMMIT];
  logic [NCOMMIT-1:0]   enq_accept;
  logic [BRQ_ENT_W-1:0] enq_bits [NCOMMIT];
  logic [FTB_BRQ_N-1:0] slot_we;

  for (genvar i = 0; i < NCOMMIT; i++) begin : g_enq_init
    assign enq_pre[i] = CNT_W'(enq_req[i]);
  end

  for (genvar s = 0; s < ENQ_STAGES; s++) begin : g_enq_stage
    localparam int HALF = 1 << s;
    for (genvar i = 0; i < NCOMMIT; i++) begin : g_enq_elem
      if ((i & HALF) != 0) begin : g_enq_add
        localparam int LEFT_IDX = (i & ~(HALF - 1)) - 1;
        assign enq_pre[(s + 1) * NCOMMIT + i] = enq_pre[s * NCOMMIT + LEFT_IDX] + enq_pre[s * NCOMMIT + i];
      end else begin : g_enq_pass
        assign enq_pre[(s + 1) * NCOMMIT + i] = enq_pre[s * NCOMMIT + i];
      end
    end
  end

  always_comb begin
    enq_pfx[0] = '0;
    for (int i = 1; i < NCOMMIT; i++) enq_pfx[i] = enq_pre[ENQ_STAGES * NCOMMIT + i - 1];
    tot_enq   = enq_pre[ENQ_STAGES * NCOMMIT + NCOMMIT - 1];
    head_d    = head_q + PTR_W'(do_pop);
    base_cnt  = cnt_q - CNT_W'(do_pop);
    base_tail = head_d + PTR_W'(base_cnt);
    free_cnt  = CNT_W'(FTB_BRQ_N) - base_cnt;
    for (int i = 0; i < NCOMMIT; i++) begin
      brq_ent_t e;
      enq_accept[i] = enq_req[i] && (enq_pfx[i] < free_cnt);
      enq_idx[i]    = base_tail + PTR_W'(enq_pfx[i]);
      e = '{
        blk_id:     blk_id[i],
        pc:         sv39_pack(base_pc[i]),
        is_rvc:     upd_is_rvc[i],
        br_type:    br_type[i],
        actual_dir: actual_dir[i],
        pred_dir:   pred_dir[i],
        alt_pred:   alt_pred[i],
        pcpn:       pcpn[i],
        target:     sv39_pack(target[i])
      };
      enq_bits[i] = BRQ_ENT_W'(e);
    end
    cnt_d = (tot_enq >= free_cnt) ? CNT_W'(FTB_BRQ_N) : (base_cnt + tot_enq);
  end

  for (genvar k = 0; k < FTB_BRQ_N; k++) begin : g_brq_slot
    logic [NCOMMIT-1:0]   lane_oh;
    logic [BRQ_ENT_W-1:0] slot_mux_bits;
    for (genvar i = 0; i < NCOMMIT; i++) begin : g_lane
      assign lane_oh[i] = enq_accept[i] && (enq_idx[i] == PTR_W'(k));
    end
    assign slot_we[k] = |lane_oh;
    ttg_onehot_mux #(.N(NCOMMIT), .W(BRQ_ENT_W)) u_slot_mux (
      .sel (lane_oh),
      .data(enq_bits),
      .out (slot_mux_bits)
    );
    assign brq_d[k] = brq_ent_t'(slot_mux_bits);
  end

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      head_q        <= '0;
      cnt_q         <= '0;
      head_rd_v_q   <= 1'b0;
      head_rd_bk_q  <= 1'b0;
      train_t1_v_q   <= 1'b0;
      train_t1_br_q  <= '0;
      train_t1_pre_q <= '0;
      train_t1_pc_q  <= '0;
    end else begin
      head_q       <= head_d;
      cnt_q        <= cnt_d;
      head_rd_v_q  <= head_rd_v_d;
      head_rd_bk_q <= head_rd_bk_d;
      train_t1_v_q <= t1_v_d;
      if (do_pop) begin
        train_t1_br_q  <= t1_br_d;
        train_t1_pre_q <= t1_pre_d;
        train_t1_pc_q  <= q_head.pc;
      end
    end
    if (!rst_n)      train_t1_rc_q <= '0;
    else if (do_pop) train_t1_rc_q <= rc;
  end

  // Payload brq_q is guarded by cnt_q/head_q: no reset needed (4-state safe)
  always_ff @(posedge clk) begin
    if (rst_n) begin
      for (int k = 0; k < FTB_BRQ_N; k++) begin
        if (slot_we[k]) brq_q[k] <= brq_d[k];
      end
    end
  end

`ifndef SYNTHESIS
  // Architectural width budget check: ftb_rec_t must fit in 7 x 140b = 980b (14 x sm12_hsrf_256x140 across 2 banks)
  if (REC_BITS > 980) begin : g_rec_bits_err
    $error("bpu_ftb_brq: ftb_rec_t width %0d exceeds 980b (7 x 256x140 budget)", REC_BITS);
  end
  logic [FTB_REC_W-1:0] dbg_rec_id_q;
  always_ff @(posedge clk) begin
    if (!rst_n)        dbg_rec_id_q <= '0;
    else if (rd_fire)  dbg_rec_id_q <= next_rec_id;
  end
  always_ff @(posedge clk) begin
    if (rst_n && do_pop && (dbg_rec_id_q != q_head.blk_id[FTB_REC_W-1:0]))
      $error("bpu_ftb_brq: u_rec pre-launch mismatch latched=%0h actual=%0h",
             dbg_rec_id_q, q_head.blk_id[FTB_REC_W-1:0]);
  end
`endif

endmodule
`default_nettype wire
