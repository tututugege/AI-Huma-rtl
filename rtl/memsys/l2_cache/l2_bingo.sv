`default_nettype none
// Ref: MemSubSystem/include/PmpHw.h + axi-interconnect-kit/axi_interconnect/AXI_L2.cpp (S4c MICRO'22 PMP-6.75K-Tagged)
// Hardware-faithful Private L2 4KB Pattern Merging Spatial Prefetcher top (preserves l2_bingo external interface).
module l2_bingo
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
  input  logic                 pop_head,
  input  logic                 pf_sent,
  input  logic                 trig_v,
  input  logic                 trig_pf,
  input  logic [L2_LINE_W-1:0] trig_line,
  input  logic [11:0]          trig_pch,
  input  logic                 evict_v,
  input  logic [L2_LINE_W-7:0] evict_reg,
  output logic                 q_empty,
  output logic [L2_LINE_W-1:0] q_head_line
);
  localparam int REG_W     = L2_LINE_W - 6;
  localparam int BQ_N      = L2_BG_Q;
  localparam int B_DEG     = L2_BG_DEG;
  localparam int B_THR_DEG = L2_BG_THR_DEG;
  localparam int B_TWIN    = L2_BG_TWIN;
  localparam int B_TMIN    = L2_BG_TMIN;

  logic             pred_pend_v, pred_consume, cmt_empty, cmt_pop, pred_out_v;
  logic [REG_W-1:0] pred_pend_reg, pred_out_reg;
  logic [17:0] cmt_head_key;
  logic [11:0] pred_pend_pch;
  logic [5:0]  pred_pend_off, cmt_head_off, pred_out_off;
  logic [63:0] cmt_head_mask, pred_out_mask;

  l2_bingo_agt u_agt (
    .clk, .rst_n, .trig_v, .trig_line, .trig_pch, .evict_v, .evict_reg,
    .pred_consume, .cmt_pop,
    .pred_pend_v_q(pred_pend_v), .pred_pend_reg_q(pred_pend_reg),
    .pred_pend_pch_q(pred_pend_pch), .pred_pend_off_q(pred_pend_off),
    .cmt_empty, .cmt_head_key, .cmt_head_off, .cmt_head_mask
  );

  l2_bingo_pht u_pht (
    .clk, .rst_n, .rst_sw_addr, .sram_cfg,
    .pred_pend_v, .pred_pend_reg, .pred_pend_pch, .pred_pend_off,
    .cmt_empty, .cmt_head_key, .cmt_head_off, .cmt_head_mask,
    .pred_consume, .cmt_pop,
    .pred_out_v, .pred_out_reg, .pred_out_off, .pred_out_mask
  );

  logic [8:0] win_sent_q, win_sent_d, win_useful_q, win_useful_d, ns_tmp, nu_tmp;
  logic       throttled_q, throttled_d;
  logic [2:0] probe_cnt_q, probe_cnt_d;

  always_comb begin
    ns_tmp = win_sent_q + {8'd0, pf_sent};
    nu_tmp = win_useful_q + {8'd0, (trig_v && trig_pf)};
    if (ns_tmp >= 9'(B_TWIN)) begin
      throttled_d  = (nu_tmp < 9'(B_TMIN));
      win_sent_d   = 9'd0;
      win_useful_d = 9'd0;
    end else begin
      throttled_d  = throttled_q;
      win_sent_d   = ns_tmp;
      win_useful_d = nu_tmp;
    end
  end

  logic                 emit_v_q, emit_v_d;
  logic [REG_W-1:0]     emit_reg_q, emit_reg_d;
  logic [5:0]           emit_base_q, emit_base_d;
  logic [63:0]          emit_mask_q, emit_mask_d;
  logic [4:0]           emit_left_q, emit_left_d;
  logic                 push_cand_q, push_cand_d;
  logic [L2_LINE_W-1:0] cand_line_q, cand_line_d;

  logic [5:0]  emit_pick_d, emit_pick_idx;
  logic [63:0] emit_pick_oh;
  logic        emit_pick_any;

  // Wave 3B (W4): emit_mask_q is pre-rotated in u_pht Stage 2 (bit 0 == emit_base_q),
  // removing the 64-bit barrel rotator from the per-cycle emitter loop.
  ttg_first_set #(.N(64)) u_emit_fs (.req(emit_mask_q), .onehot(emit_pick_oh), .any(emit_pick_any));
  ttg_onehot_to_idx #(.N(64), .IDXW(6)) u_emit_idx (.onehot(emit_pick_oh), .idx(emit_pick_d));
  assign emit_pick_idx = emit_base_q + emit_pick_d;

  always_comb begin
    emit_v_d    = emit_v_q;
    emit_reg_d  = emit_reg_q;
    emit_base_d = emit_base_q;
    emit_mask_d = emit_mask_q;
    emit_left_d = emit_left_q;
    probe_cnt_d = probe_cnt_q;
    push_cand_d = 1'b0;
    cand_line_d = '0;

    if (emit_v_q && (emit_left_q != 5'd0) && emit_pick_any) begin
      cand_line_d = {emit_reg_q, emit_pick_idx};
      push_cand_d = 1'b1;
      emit_mask_d = emit_mask_q & ~emit_pick_oh;
      emit_left_d = emit_left_q - 5'd1;
      if ((emit_left_d == 5'd0) || (emit_mask_d == 64'd0)) emit_v_d = 1'b0;
    end
    if (pred_out_v) begin
      if (!throttled_q) begin
        emit_v_d    = 1'b1;
        emit_reg_d  = pred_out_reg;
        emit_base_d = pred_out_off;
        emit_mask_d = pred_out_mask;
        emit_left_d = 5'(B_DEG);
      end else begin
        probe_cnt_d = probe_cnt_q + 3'd1;
        if (probe_cnt_q == 3'd0) begin
          emit_v_d    = 1'b1;
          emit_reg_d  = pred_out_reg;
          emit_base_d = pred_out_off;
          emit_mask_d = pred_out_mask;
          emit_left_d = 5'(B_THR_DEG);
        end
      end
    end
  end

  logic [L2_LINE_W-1:0] cand_lines [1];
  logic                 q_near_full_unused;
  assign cand_lines[0] = cand_line_q;
  l2_pfq #(.N(BQ_N), .NCAND(1), .W(L2_LINE_W)) u_q (
    .clk, .rst_n, .pop(pop_head), .push_v(push_cand_q), .cand_line(cand_lines), .cand_sel(1'b0),
    .empty(q_empty), .head(q_head_line), .near_full(q_near_full_unused)
  );
  logic unused_ok;
  assign unused_ok = &{1'b0, q_near_full_unused};

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      win_sent_q   <= 9'd0;
      win_useful_q <= 9'd0;
      throttled_q  <= 1'b0;
      probe_cnt_q  <= 3'd0;
      emit_v_q     <= 1'b0;
      push_cand_q  <= 1'b0;
      cand_line_q  <= '0;
    end else begin
      win_sent_q   <= win_sent_d;
      win_useful_q <= win_useful_d;
      throttled_q  <= throttled_d;
      probe_cnt_q  <= probe_cnt_d;
      emit_v_q     <= emit_v_d;
      push_cand_q  <= push_cand_d;
      cand_line_q  <= cand_line_d;
    end
  end

  always_ff @(posedge clk) begin
    emit_reg_q  <= emit_reg_d;
    emit_base_q <= emit_base_d;
    emit_mask_q <= emit_mask_d;
    emit_left_q <= emit_left_d;
  end
endmodule
`default_nettype wire
