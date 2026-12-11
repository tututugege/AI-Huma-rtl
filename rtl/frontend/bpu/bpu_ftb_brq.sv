// Ref: front-end/BPU/BPU_pipe.h  FTB_BRQ (16-entry BRQ + single-bank u_rec + T0->T1 training register)
`default_nettype none

module bpu_ftb_brq import ttg_cfg_pkg::*; import bpu_pkg::*; import bpu_stage_pkg::*; import bpu_types_pkg::*; (
  input  logic                    clk,
  input  logic                    rst_n,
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
  output ex_fh_t                  upd_ex_fh,
  output logic                    upd_ah_v,
  output logic                    upd_ah_self0,
  output logic [XLEN_BITS-1:0]    upd_ah_key_base,
  output logic [XLEN_BITS-1:0]    upd_prev_base,
  output logic [EX_TN-1:0][EX_TAGE_IDX_W-1:0] train_idx,
  output ftb1_lookup_meta_t       upd_ftb1_meta,
  output ah_pred_meta_t           upd_ah_meta,
  output ftb_br_upd_t             upd_br,
  output logic [XLEN_BITS-1:0]    upd_pc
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

  brq_ent_t         brq_q [FTB_BRQ_N];
  brq_ent_t         brq_d [FTB_BRQ_N];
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
      .clk  (clk), .rst_n(rst_n),
      .en   (bk_en),
      .we   (bk_we),
      .addr (bk_addr),
      .wdata(REC_BITS'(rec_wr_data)),
      .wmask(1'b1),
      .rdata(bk_rdata[b])
    );
  end
  assign rec_rd_raw = head_rd_bk_q ? bk_rdata[1] : bk_rdata[0];

  // ---- Stage T0 decode -> Stage T1 pipeline registers ----
  logic                 carried, in_blk, t1_v_d;
  brq_ent_t             q_head;
  ftb_rec_t             rc;
  ftb_br_upd_t          t1_br_d;

  logic                   train_t1_v_q;
  /* verilator lint_off UNUSEDSIGNAL */
  ftb_rec_t               train_t1_rc_q;
  /* verilator lint_on UNUSEDSIGNAL */
  ftb_br_upd_t            train_t1_br_q;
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
  end

  assign upd_en           = train_t1_v_q;
  assign upd_start        = sv39_unpack(train_t1_rc_q.base);
  assign upd_ex_fh        = train_t1_rc_q.ex_fh;
  assign upd_ah_v         = train_t1_rc_q.ah_v;
  assign upd_ah_self0     = train_t1_rc_q.ah_self0;
  assign upd_ah_key_base  = sv39_unpack(train_t1_rc_q.ah_key_base);
  assign upd_prev_base    = sv39_unpack(train_t1_rc_q.prev_base);
  assign train_idx = train_t1_rc_q.train_idx;
  assign upd_ftb1_meta    = train_t1_rc_q.ftb1_meta;
  assign upd_ah_meta      = train_t1_rc_q.ah_meta;
  assign upd_br           = train_t1_br_q;
  assign upd_pc           = sv39_unpack(train_t1_pc_q);

  // ---- 8-lane enqueue (after pop frees 1 slot) ----
  logic [PTR_W-1:0] wr_idx;
  logic [CNT_W-1:0] cur_cnt;
  brq_ent_t         enq_e;

  always_comb begin
    for (int k = 0; k < FTB_BRQ_N; k++) brq_d[k] = brq_q[k];
    head_d  = head_q + PTR_W'(do_pop);
    cur_cnt = cnt_q - CNT_W'(do_pop);
    wr_idx  = '0;
    enq_e   = '0;
    for (int i = 0; i < NCOMMIT; i++) begin
      if (upd_valid[i] && (br_type[i] != BR_NONCTL) && (cur_cnt < CNT_W'(FTB_BRQ_N))) begin
        wr_idx           = head_d + PTR_W'(cur_cnt);
        enq_e.blk_id     = blk_id[i];
        enq_e.pc         = sv39_pack(base_pc[i]);
        enq_e.is_rvc     = upd_is_rvc[i];
        enq_e.br_type    = br_type[i];
        enq_e.actual_dir = actual_dir[i];
        enq_e.pred_dir   = pred_dir[i];
        enq_e.alt_pred   = alt_pred[i];
        enq_e.pcpn       = pcpn[i];
        enq_e.target     = sv39_pack(target[i]);
        brq_d[wr_idx]    = enq_e;
        cur_cnt          = cur_cnt + CNT_W'(1);
      end
    end
    cnt_d = cur_cnt;
  end

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      head_q        <= '0;
      cnt_q         <= '0;
      head_rd_v_q   <= 1'b0;
      head_rd_bk_q  <= 1'b0;
      train_t1_v_q  <= 1'b0;
      train_t1_br_q <= '0;
      train_t1_pc_q <= '0;
      for (int k = 0; k < FTB_BRQ_N; k++) brq_q[k] <= '0;
    end else begin
      head_q       <= head_d;
      cnt_q        <= cnt_d;
      head_rd_v_q  <= head_rd_v_d;
      head_rd_bk_q <= head_rd_bk_d;
      train_t1_v_q <= t1_v_d;
      for (int k = 0; k < FTB_BRQ_N; k++) brq_q[k] <= brq_d[k];
      if (do_pop) begin
        train_t1_br_q <= t1_br_d;
        train_t1_pc_q <= q_head.pc;
      end
    end
    if (!rst_n)      train_t1_rc_q <= '0;
    else if (do_pop) train_t1_rc_q <= rc;
  end

`ifndef SYNTHESIS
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
