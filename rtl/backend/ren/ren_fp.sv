// Ref: back-end/Ren.cpp  class Ren  (F/D rename: fp_spec_RAT, fp_arch_RAT, fp_free_list, sparse checkpoints + walk)
`default_nettype none

// FP rename domain: the second RAT / free list / sparse checkpoints of the rename stage. Instantiated by ren_core only
// when the core has an FP register file (FPRF_NUM > 0). The slot handshake (stall on an empty list, in order) stays in
// ren_core; this module exports monotonic fp_prefix_ok and allocated FP tags.
module ren_fp
  import ttg_cfg_pkg::*;
  import ren_pkg::*;
#(
  parameter int N  = DECODE_WIDTH,
  parameter int C  = COMMIT_WIDTH,
  parameter int NK = REN_CKPT_NUM,
  parameter int KW = (NK > 1) ? $clog2(NK) : 1,
  parameter int CW = $clog2(C + 1)
) (
  input  logic           clk,
  input  logic           rst_n,
  input  logic [N-1:0]   inst_valid,
  input  ren_inst_t      inst [N],
  input  logic [N-1:0]   out_valid,                 // ren2dis_valid (independent of dis_ready)
  input  logic           dis_ready,
  input  logic           dec_mispred,
  input  logic           rob_flush,
  // shared sparse checkpoint & walk control from ren_ckpt_ctl
  input  logic           ckpt_wr_en,
  input  logic [KW-1:0]  ckpt_wr_slot,
  input  logic [N-1:0]   ckpt_wr_lane_oh,
  input  logic           ckpt_rd_hit,
  input  logic [NK-1:0]  ckpt_rd_slot_oh,
  input  logic           walk_active,
  input  logic [N-1:0]   walk_slot_en,
  input  ren_log_entry_t walk_entry [N],
  // commit side (from local ren_log)
  input  logic [C-1:0]   reclaim,                   // commit slot retires an FP destination
  input  areg_t          c_dest_areg [C],
  input  preg_t          c_dest_preg [C],
  input  preg_t          c_old_dest_preg [C],
  output logic [N-1:0]   prefix_ok,                 // monotonic: lanes 0..i fit in FP free list
  output preg_t          dest_preg [N],
  output preg_t          src1_preg [N],
  output preg_t          src2_preg [N],
  output preg_t          src3_preg [N],
  output preg_t          old_dest_preg [N]
);

  localparam int NR = 4 * N;
  localparam int TW = FP_PTR_W;
  localparam int RW = FP_ARF_NUM * TW;
  localparam int SW     = $clog2(N + 1);
  localparam int AREG_W = $bits(areg_t);
  localparam int PREG_W = $bits(preg_t);

  logic [N-1:0]          alloc_req, alloc_valid;
  logic [N-2:0]          producer;
  areg_t                 dest_areg [N];
  logic [N*4*AREG_W-1:0] look_areg;
  areg_t                 rd_areg [NR];
  preg_t                 rd_preg [NR];
  logic [N*4*PREG_W-1:0] look_rat, look_preg;
  preg_t        window [N], alloc_reg [N];
  logic [N:0]   free_ge;
  logic [SW-1:0] need_after [N], shift_last, shift_raw;
  fp_ptr_t      head, head_after [N], ckpt_wr_head, ckpt_head;
  /* verilator lint_off UNUSEDSIGNAL */
  fp_ptr_t      free_count_unused;
  /* verilator lint_on UNUSEDSIGNAL */
  logic         any_out;
  logic [CW-1:0] free_rank [C];
  logic [CW-1:0] free_total;
  logic [RW-1:0] ckpt_wr_rat_flat, ckpt_rat_flat;

  // walk muxed RAT / free-list inputs
  logic [N-1:0] rat_alloc_cand, rat_lane_valid, walk_fp_alloc;
  areg_t        rat_alloc_areg [N];
  preg_t        rat_alloc_preg [N];
  logic [SW-1:0] walk_fp_cnt;

  // an FP-destination slot (f0 included: the decoder keeps dest_en for it)
  for (genvar i = 0; i < N; i++) begin : g_view
    assign dest_areg[i]                          = inst[i].dest_areg;
    assign alloc_req[i]                          = inst_valid[i] & inst[i].dest_en & inst[i].dest_fp;
    assign look_areg[(i * 4 + 0) * AREG_W +: AREG_W] = inst[i].src1_areg;
    assign look_areg[(i * 4 + 1) * AREG_W +: AREG_W] = inst[i].src2_areg;
    assign look_areg[(i * 4 + 2) * AREG_W +: AREG_W] = inst[i].src3_areg;
    assign look_areg[(i * 4 + 3) * AREG_W +: AREG_W] = inst[i].dest_areg;
    for (genvar q = 0; q < 4; q++) begin : g_q
      assign rd_areg[q*N+i]                              = areg_t'(look_areg[(i * 4 + q) * AREG_W +: AREG_W]);
      assign look_rat[(i * 4 + q) * PREG_W +: PREG_W]    = rd_preg[q*N+i];
    end

    assign walk_fp_alloc[i]    = walk_slot_en[i] & walk_entry[i].dest_en & walk_entry[i].dest_fp;
    assign rat_alloc_cand[i]   = walk_active ? walk_fp_alloc[i] : alloc_req[i];
    assign rat_lane_valid[i]   = walk_active ? walk_slot_en[i]  : out_valid[i];
    assign rat_alloc_areg[i]   = walk_active ? walk_entry[i].dest_areg : dest_areg[i];
    assign rat_alloc_preg[i]   = walk_active ? walk_entry[i].dest_preg : alloc_reg[i];
  end
  for (genvar i = 0; i < N - 1; i++) begin : g_prod
    assign producer[i] = alloc_req[i];
  end

  ttg_popcount #(.N(N)) u_walk_fp_pc (.bits(walk_fp_alloc), .count(walk_fp_cnt));

  logic [FP_ARF_NUM-1:0] fp_rd_oh_zero [NR];
  logic [FP_ARF_NUM-1:0] fp_wr_oh_zero [N];
  always_comb begin
    for (int r = 0; r < NR; r++) fp_rd_oh_zero[r] = '0;
    for (int i = 0; i < N;  i++) fp_wr_oh_zero[i] = '0;
  end

  ren_rat #(.NR(NR), .ENTRIES(FP_ARF_NUM), .FP(1'b1)) u_rat (
    .clk(clk), .rst_n(rst_n), .rd_areg(rd_areg), .rd_oh_in(fp_rd_oh_zero), .rd_preg(rd_preg),
    .alloc_cand(rat_alloc_cand), .lane_valid(rat_lane_valid), .fire_en(walk_active | dis_ready),
    .alloc_areg(rat_alloc_areg), .wr_oh_in(fp_wr_oh_zero), .use_wr_oh(1'b0), .alloc_preg(rat_alloc_preg),
    .ckpt_wr_en(ckpt_wr_en), .ckpt_wr_lane_oh(ckpt_wr_lane_oh),
    .reclaim(reclaim), .commit_areg(c_dest_areg), .commit_preg(c_dest_preg),
    .flush(rob_flush), .mispred(dec_mispred), .ckpt_hit(ckpt_rd_hit), .ckpt_rat(ckpt_rat_flat),
    .ckpt_wr_rat(ckpt_wr_rat_flat)
  );

  ren_alloc_sel u_alloc (
    .req(alloc_req), .window(window), .free_ge(free_ge), .alloc_valid(alloc_valid),
    .prefix_ok(prefix_ok), .need_after(need_after), .alloc_reg(alloc_reg)
  );

  ren_fp_dep u_dep (
    .producer(producer), .dest_areg(dest_areg), .look_areg(look_areg), .alloc_reg(alloc_reg),
    .look_rat(look_rat), .look_preg(look_preg)
  );

  for (genvar i = 0; i < N; i++) begin : g_out
    assign dest_preg[i]     = alloc_reg[i];
    assign src1_preg[i]     = preg_t'(look_preg[(i * 4 + 0) * PREG_W +: PREG_W]);
    assign src2_preg[i]     = preg_t'(look_preg[(i * 4 + 1) * PREG_W +: PREG_W]);
    assign src3_preg[i]     = preg_t'(look_preg[(i * 4 + 2) * PREG_W +: PREG_W]);
    assign old_dest_preg[i] = preg_t'(look_preg[(i * 4 + 3) * PREG_W +: PREG_W]);
  end

  // ---- commit side ----
  // 1-cycle pipelined FP free-list reclaim (mirrors INT free_q; cuts rob_commit_valid -> u_fp/u_fl)
  logic [CW-1:0] alloc_commit_total;
  ttg_popcount #(.N(C)) u_fp_ac_pc (.bits(reclaim), .count(alloc_commit_total));

  logic [C-1:0] fp_free_q;
  preg_t        fp_reclaim_preg_q [C];
  always_ff @(posedge clk) begin
    if (!rst_n) begin
      fp_free_q <= '0;
    end else begin
      fp_free_q         <= reclaim;
      fp_reclaim_preg_q <= c_old_dest_preg;
    end
  end
  ren_rank u_free_rank (.sel(fp_free_q), .rank(free_rank), .total(free_total));

  // Keep dis_ready off shift_raw; ren_free_list applies shift_en = walk_active | dis_ready at final 2:1 mux
  ren_last_write #(.N(N), .W(SW)) u_shift_next (
    .hit(out_valid), .data(need_after), .any(any_out), .value(shift_last)
  );
  assign shift_raw = walk_active ? walk_fp_cnt : (any_out ? shift_last : '0);

  // FP domain of the free list: when FPRF_NUM - FP_ARF_NUM is a power of two (160 - 32 = 128 = 2^7),
  // uses a 128-slot POW2=1 ring with 8-bit wrap pointers (zero modulo logic, saves 256 FFs);
  // head_commit advances on same-cycle alloc_commit_total while reclaimed tags enter tail 1 cycle later via fp_free_q
  ren_free_list #(
    .NUM      (FPN),
    .RESV     (FP_ARF_NUM),
    .RING_NUM (FP_FL_POW2 ? FP_FL_NUM : FPN),
    .TAG_BASE (FP_TAG_BASE),
    .PORT_W   (FP_PTR_W)
  ) u_fl (
    .clk(clk), .rst_n(rst_n), .shift_raw(shift_raw), .shift_en(walk_active | dis_ready), .walk_active(walk_active),
    .reclaim(fp_free_q), .reclaim_rank(free_rank),
    .reclaim_total(free_total), .alloc_commit_total(alloc_commit_total), .reclaim_preg(fp_reclaim_preg_q),
    .flush(rob_flush), .mispred(dec_mispred),
    .ckpt_hit(ckpt_rd_hit), .ckpt_head(ckpt_head), .window(window), .free_count(free_count_unused),
    .free_ge(free_ge), .head(head)
  );

  // ---- branch checkpoints: reuse need_after from u_alloc (no duplicate popcounts) ----
  for (genvar i = 0; i < N; i++) begin : g_head_after
    assign head_after[i] = fp_ptr_add(head, fp_ptr_t'(need_after[i]));
  end

  ttg_onehot_mux #(.N(N), .W(FP_PTR_W)) u_ckpt_head_sel (
    .sel(ckpt_wr_lane_oh), .data(head_after), .out(ckpt_wr_head)
  );

  // 1-cycle pipelined checkpoint write (matches ren_rat's 1-cycle ckpt_wr_rat)
  logic          ckpt_wr_en_q;
  logic [KW-1:0] ckpt_wr_slot_q;
  fp_ptr_t       ckpt_wr_head_q;
  always_ff @(posedge clk) begin
    if (!rst_n) begin
      ckpt_wr_en_q <= 1'b0;
    end else begin
      ckpt_wr_en_q <= ckpt_wr_en;
      if (ckpt_wr_en) begin
        ckpt_wr_slot_q <= ckpt_wr_slot;
        ckpt_wr_head_q <= ckpt_wr_head;
      end
    end
  end

  ren_ckpt #(.RW(RW), .HW(FP_PTR_W)) u_ckpt (
    .clk(clk), .rst_n(rst_n),
    .wr_en(ckpt_wr_en_q), .wr_slot(ckpt_wr_slot_q),
    .wr_rat(ckpt_wr_rat_flat), .wr_head(ckpt_wr_head_q),
    .rd_slot_oh(ckpt_rd_slot_oh), .rd_rat(ckpt_rat_flat), .rd_head(ckpt_head)
  );

  logic unused_av;
  assign unused_av = ^alloc_valid;

endmodule

`default_nettype wire
