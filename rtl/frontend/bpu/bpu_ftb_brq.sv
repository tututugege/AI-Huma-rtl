// Ref: front-end/BPU/BPU_pipe.h  FTB_BRQ (A2: 1-entry T0 reg + 64-entry ftq_idx true-1R1W u_rec + T0->T1 reg)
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
  // S3 ftb_rec single write port (indexed by ftq_idx[5:0])
  input  logic                    rec_wr_en,
  input  logic [FTB_REC_W-1:0]    rec_wr_addr,
  input  ftb_rec_t                rec_wr_data,
  // Single-branch/cycle FTQ train_ptr drain input (EXP-109)
  input  logic                    train_valid,
  input  logic [XLEN_BITS-1:0]    train_pc,
  input  logic                    train_actual_dir,
  input  logic                    train_is_rvc,
  input  logic [2:0]              train_br_type,
  input  logic [XLEN_BITS-1:0]    train_target,
  input  logic                    train_pred_dir,
  input  logic [FTB_BLK_ID_W-1:0] train_blk_id,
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

  localparam int REC_BITS = $bits(ftb_rec_t);

  typedef struct packed {
    logic [FTB_BLK_ID_W-1:0] blk_id;
    logic [FTB_VA_BITS-1:0]  pc;
    logic                    is_rvc;
    logic [2:0]              br_type;
    logic                    actual_dir;
    logic                    pred_dir;
    logic [FTB_VA_BITS-1:0]  target;
  } brq_ent_t;

  // A2: 1-entry T0 pipeline reg + 64-entry true-1R1W u_rec (14 x sm12_2prf_64x64_wm, zero bank conflicts!)
  logic                t0_v_q;
  brq_ent_t            t0_ent_q;
  logic                enq_req, do_pop;
  logic [REC_BITS-1:0] rec_rd_raw;

  assign enq_req = train_valid && (train_br_type != BR_NONCTL);
  assign do_pop  = t0_v_q;

  ttg_sram_1r1w #(
    .DEPTH      (FTB_REC_N),
    .WIDTH      (REC_BITS),
    .MASK_W     (1),
    .TAG        ("BPU_FTB_REC")
  ) u_rec (
    .clk        (clk),
    .rst_n      (rst_n),
    .rst_sw_addr(rst_sw_addr),
    .re         (enq_req),
    .raddr      (train_blk_id[FTB_REC_W-1:0]),
    .rdata      (rec_rd_raw),
    .we         (rec_wr_en),
    .waddr      (rec_wr_addr),
    .wdata      (REC_BITS'(rec_wr_data)),
    .wmask      (1'b1),
    .sram_cfg   (sram_cfg)
  );

  // ---- Stage T0 decode -> Stage T1 pipeline registers ----
  logic                 carried, in_blk, t1_v_d;
  brq_ent_t             q_head, enq_ent;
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
    q_head      = t0_ent_q;
    rc          = ftb_rec_t'(rec_rd_raw);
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
    t1_br_d.target     = sv39_unpack(q_head.target);
    t1_pre_d           = ftb_make_upd_pre(rc.base, q_head.pc, q_head.target, q_head.br_type, q_head.actual_dir);

    enq_ent = '{
      blk_id:     train_blk_id,
      pc:         sv39_pack(train_pc),
      is_rvc:     train_is_rvc,
      br_type:    train_br_type,
      actual_dir: train_actual_dir,
      pred_dir:   train_pred_dir,
      target:     sv39_pack(train_target)
    };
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

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      t0_v_q         <= 1'b0;
      train_t1_v_q   <= 1'b0;
      train_t1_br_q  <= '0;
      train_t1_pre_q <= '0;
      train_t1_pc_q  <= '0;
    end else begin
      t0_v_q       <= enq_req;
      train_t1_v_q <= t1_v_d;
      if (do_pop) begin
        train_t1_br_q  <= t1_br_d;
        train_t1_pre_q <= t1_pre_d;
        train_t1_pc_q  <= q_head.pc;
      end
    end
    if (rst_n && enq_req) t0_ent_q      <= enq_ent;
    if (!rst_n)           train_t1_rc_q <= '0;
    else if (do_pop)      train_t1_rc_q <= rc;
  end

`ifndef SYNTHESIS
  if (REC_BITS > 896) begin : g_rec_bits_err
    $error("bpu_ftb_brq: ftb_rec_t width %0d exceeds 896b (14 x 2prf_64x64_wm budget)", REC_BITS);
  end
  logic [FTB_REC_W-1:0] dbg_rec_id_q;
  always_ff @(posedge clk) begin
    if (!rst_n)       dbg_rec_id_q <= '0;
    else if (enq_req) dbg_rec_id_q <= train_blk_id[FTB_REC_W-1:0];
  end
  always_ff @(posedge clk) begin
    if (rst_n && do_pop && (dbg_rec_id_q != q_head.blk_id[FTB_REC_W-1:0]))
      $error("bpu_ftb_brq: u_rec pre-launch mismatch latched=%0h actual=%0h",
             dbg_rec_id_q, q_head.blk_id[FTB_REC_W-1:0]);
  end
  assert property (@(posedge clk) disable iff (!rst_n)
    !(rec_wr_en && enq_req && (rec_wr_addr == train_blk_id[FTB_REC_W-1:0])));
`endif

endmodule
`default_nettype wire
