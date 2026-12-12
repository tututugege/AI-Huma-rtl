// Ref: back-end/Ren.cpp  class Ren  (sparse K-entry FIFO checkpoint control, RenLog pointers, 8-wide forward walk FSM)
`default_nettype none

module ren_ckpt_ctl
  import ttg_cfg_pkg::*;
  import ren_pkg::*;
#(
  parameter int N        = DECODE_WIDTH,
  parameter int C        = COMMIT_WIDTH,
  parameter int NK       = REN_CKPT_NUM,
  parameter int INTERVAL = REN_CKPT_INTERVAL,
  parameter int KW       = (NK > 1) ? $clog2(NK) : 1
) (
  input  logic                     clk,
  input  logic                     rst_n,
  input  logic [N-1:0]             inst_valid,
  input  logic [N-1:0]             out_valid,        // ren2dis_valid (independent of dis_ready)
  input  logic                     dis_ready,
  input  logic [N-1:0]             is_branch,
  input  logic [C-1:0]             commit_valid,
  input  logic                     flush,
  input  logic                     mispred,
  input  logic [ROB_IDX_WIDTH-1:0] dec_redirect_rob_idx,
  // RenLog / handshake interface
  output logic                     walk_active,
  output logic [N-1:0]             log_prefix_ok,    // monotonic: lanes 0..i fit in RenLog (and not walking)
  output logic [ROB_IDX_WIDTH-1:0] lane_rob_idx [N], // ROB index for each lane (valid prefix)
  output logic [ROB_LINE_NUM-1:0]  rd_base_oh,       // pre-decoded one-hot line select for next-cycle ren_log read
  output logic [ROB_BANK_NUM-1:0]  rd_use_next,      // per-bank next-line flag for next-cycle ren_log read
  output logic [$clog2(ROB_BANK_NUM)-1:0] rd_base_bank, // base bank for next-cycle ren_log rotation
  output logic [N-1:0]             walk_slot_en,     // slots active in current walk step
  // Single-write-port checkpoint data control (shared by INT and FP ren_ckpt)
  output logic                     ckpt_wr_en,
  output logic [KW-1:0]            ckpt_wr_slot,
  output logic [N-1:0]             ckpt_wr_lane_oh,
  output logic                     ckpt_rd_hit,      // 1: restore ckpt_rd_slot_oh; 0: restore arch_rat/head_commit
  output logic [NK-1:0]            ckpt_rd_slot_oh
);

  localparam int IW  = ROB_IDX_WIDTH;
  localparam int ICW = ROB_IDX_WIDTH + 1;
  localparam int CW  = $clog2(N + 1);
  localparam int KCW = $clog2(NK + 1);
  localparam int NB  = ROB_BANK_NUM;
  localparam int NL  = ROB_LINE_NUM;
  localparam int BW  = $clog2(NB);
  localparam int LW  = $clog2(NL);
  localparam int RPK = NL + NB + BW;

  // ---- state (independent wrap-bit head/tail tags; pre-registered log_ge_q and slot_ptr_q) ----
  logic [ICW-1:0] ren_head_tag_q, ren_head_tag_d;
  logic [ICW-1:0] ren_tail_tag_q, ren_tail_tag_d;
  logic [IW-1:0]  ren_rob_head, ren_rob_tail;
  logic [N:1]     log_ge_q, log_ge_d;
  logic [N:0]     log_ge;
  logic [NK-1:0]  ckpt_valid_q;
  logic [IW-1:0]  ckpt_rob_idx_q [NK];
  logic [IW-1:0]  slot_ptr_q [NK];       // pre-registered ckpt_rob_idx_q[s] + 1
  logic [KCW-1:0] ckpt_head_tag_q, ckpt_tail_tag_q;
  logic [KW-1:0]  ckpt_head, ckpt_tail;
  logic [KCW-1:0] ckpt_count;
  logic           walk_active_q;
  logic [IW-1:0]  walk_ptr_q;
  logic [ICW-1:0] walk_rem_q;

  assign ren_rob_head = ren_head_tag_q[IW-1:0];
  assign ren_rob_tail = ren_tail_tag_q[IW-1:0];
  assign log_ge       = {log_ge_q, 1'b1};
  assign ckpt_head    = ckpt_head_tag_q[KW-1:0];
  assign ckpt_tail    = ckpt_tail_tag_q[KW-1:0];
  assign ckpt_count   = ckpt_tail_tag_q - ckpt_head_tag_q;

  assign walk_active = walk_active_q;

  // ---- RenLog free space (pre-registered log_ge_q) & per-lane ROB indices (shared popcounts) ----
  logic [CW-1:0]  val_before [N];
  logic [ICW-1:0] tail_after [N], tail_last, tail_taken_cand, normal_tail_tag_d;
  logic           any_out_ctl;

  for (genvar i = 0; i < N; i++) begin : g_lane_idx
    logic ok_cur, ok_nxt;
    if (i == 0) begin : g_zero
      assign val_before[i] = '0;
    end else begin : g_cnt
      logic [$clog2(i+1)-1:0] cnt_i;
      ttg_popcount #(.N(i)) u_pc (.bits(inst_valid[i-1:0]), .count(cnt_i));
      assign val_before[i] = CW'(cnt_i);
    end
    assign lane_rob_idx[i]  = ren_rob_tail + IW'(val_before[i]);
    assign tail_after[i]    = ren_tail_tag_q + ICW'(val_before[i]) + ICW'(1);
    assign ok_cur           = log_ge[val_before[i]];
    assign ok_nxt           = log_ge[val_before[i] + CW'(1)];
    assign log_prefix_ok[i] = ~walk_active_q & (inst_valid[i] ? ok_nxt : ok_cur);
  end

  logic [CW-1:0] commit_cnt;
  ttg_popcount #(.N(C)) u_cmt_pc (.bits(commit_valid), .count(commit_cnt));

  // Factor dis_ready past ren_last_write and past ren_log_free / log_ge_d comparators
  ren_last_write #(.N(N), .W(ICW)) u_ptr_next (
    .hit(out_valid), .data(tail_after), .any(any_out_ctl), .value(tail_last)
  );
  assign tail_taken_cand   = any_out_ctl ? tail_last : ren_tail_tag_q;
  assign normal_tail_tag_d = dis_ready   ? tail_taken_cand : ren_tail_tag_q;

  // ---- checkpoint allocation (at most 1 per cycle, registered capacity & anchor) ----
  logic           can_alloc;
  logic [KW-1:0]  last_slot;
  logic [IW-1:0]  anchor_idx;
  logic [N-1:0]   alloc_cand;
  logic           any_cand;
  logic [IW-1:0]  ckpt_wr_rob_idx;

  assign can_alloc  = (ckpt_count < KCW'(NK));
  assign last_slot  = ckpt_tail - KW'(1);
  assign anchor_idx = (ckpt_count != '0) ? ckpt_rob_idx_q[last_slot] : ren_rob_head;

  for (genvar i = 0; i < N; i++) begin : g_alloc_cand
    logic [IW-1:0] dist_i;
    assign dist_i        = lane_rob_idx[i] - anchor_idx;
    assign alloc_cand[i] = inst_valid[i] & is_branch[i] & (dist_i >= IW'(INTERVAL));
  end

  ttg_first_set #(.N(N)) u_pick_ckpt (.req(alloc_cand), .onehot(ckpt_wr_lane_oh), .any(any_cand));
  ttg_onehot_mux #(.N(N), .W(IW)) u_pick_ridx (.sel(ckpt_wr_lane_oh), .data(lane_rob_idx), .out(ckpt_wr_rob_idx));

  assign ckpt_wr_en   = ~flush & ~mispred & ~walk_active_q & can_alloc & any_cand & dis_ready
                      & (|(ckpt_wr_lane_oh & out_valid));
  assign ckpt_wr_slot = ckpt_tail;

  // ---- commit-time checkpoint retirement ----
  logic [NK-1:0]  retire_k;
  logic [KCW-1:0] retire_cnt;
  logic [KCW-1:0] ckpt_head_tag_after_ret;
  logic [NK-1:0]  retire_slot_mask;

  for (genvar k = 0; k < NK; k++) begin : g_ret_k
    logic [KW-1:0] s;
    logic [IW-1:0] age_k;
    assign s         = ckpt_head + KW'(k);
    assign age_k     = ckpt_rob_idx_q[s] - ren_rob_head;
    assign retire_k[k] = (KCW'(k) < ckpt_count) & ckpt_valid_q[s] & ({1'b0, age_k} < ICW'(commit_cnt));
  end
  ttg_popcount #(.N(NK)) u_ret_pc (.bits(retire_k), .count(retire_cnt));
  assign ckpt_head_tag_after_ret = ckpt_head_tag_q + retire_cnt;

  always_comb begin
    retire_slot_mask = '0;
    for (int k = 0; k < NK; k++) begin
      if (retire_k[k]) retire_slot_mask[ckpt_head + KW'(k)] = 1'b1;
    end
  end

  // ---- mispredict lookup: sub-free cyclic order compare + direct one-hot ckpt_rd_slot_oh ----
  logic [IW-1:0]  br_age;
  logic [IW-1:0]  slot_age [NK];
  logic           ge_bh;
  logic [NK-1:0]  slot_le_br, slot_eq_br;
  logic [NK-1:0]  usable_k, usable_rev, best_rev_oh, best_k_oh;
  logic [KW-1:0]  best_k;
  logic [IW-1:0]  best_age, hit_slot_ptr;
  logic           slot_hit_eq;
  logic           mis_walk_active;
  logic [IW-1:0]  mis_walk_ptr;
  logic [ICW-1:0] mis_walk_rem;
  logic [KCW-1:0] mis_ckpt_tail_tag;
  logic [NK-1:0]  mis_ckpt_valid;

  assign br_age = dec_redirect_rob_idx - ren_rob_head;
  assign ge_bh  = (dec_redirect_rob_idx >= ren_rob_head);

  for (genvar s = 0; s < NK; s++) begin : g_slot_pre
    logic ge_ch, le_cb;
    assign slot_age[s]   = ckpt_rob_idx_q[s] - ren_rob_head;
    // Sub-free cyclic order: (C - H) mod 256 <= (B - H) mod 256 <=> (ge_ch == ge_bh) ? (C <= B) : ge_ch
    assign ge_ch         = (ckpt_rob_idx_q[s] >= ren_rob_head);
    assign le_cb         = (ckpt_rob_idx_q[s] <= dec_redirect_rob_idx);
    assign slot_le_br[s] = (ge_ch == ge_bh) ? le_cb : ge_ch;
    assign slot_eq_br[s] = (ckpt_rob_idx_q[s] == dec_redirect_rob_idx);
  end

  for (genvar k = 0; k < NK; k++) begin : g_mis_k
    logic [KW-1:0] s;
    assign s             = ckpt_head + KW'(k);
    assign usable_k[k]   = (KCW'(k) < ckpt_count) & ckpt_valid_q[s] & slot_le_br[s];
    assign usable_rev[k] = usable_k[NK - 1 - k];
  end

  ttg_first_set #(.N(NK)) u_mis_pick (.req(usable_rev), .onehot(best_rev_oh), .any(ckpt_rd_hit));
  for (genvar k = 0; k < NK; k++) begin : g_best_oh
    assign best_k_oh[k] = best_rev_oh[NK - 1 - k];
  end
  for (genvar s = 0; s < NK; s++) begin : g_slot_oh
    logic [KW-1:0] k_idx;
    assign k_idx              = KW'(s) - ckpt_head;
    assign ckpt_rd_slot_oh[s] = best_k_oh[k_idx];
  end

  ttg_onehot_to_idx #(.N(NK))            u_best_k_idx (.onehot(best_k_oh),      .idx(best_k));
  ttg_onehot_mux    #(.N(NK), .W(IW))    u_mis_ptr    (.sel(ckpt_rd_slot_oh),   .data(slot_ptr_q), .out(hit_slot_ptr));
  ttg_onehot_mux    #(.N(NK), .W(IW))    u_mis_age    (.sel(ckpt_rd_slot_oh),   .data(slot_age),   .out(best_age));

  assign slot_hit_eq     = |(ckpt_rd_slot_oh & slot_eq_br);
  assign mis_walk_active = ~ckpt_rd_hit | ~slot_hit_eq;
  assign mis_walk_ptr    = ckpt_rd_hit ? hit_slot_ptr : ren_rob_head;
  assign mis_walk_rem    = ckpt_rd_hit ? {1'b0, (br_age - best_age)} : ({1'b0, br_age} + ICW'(1));
  assign mis_ckpt_tail_tag = ckpt_rd_hit ? (ckpt_head_tag_q + KCW'(best_k) + KCW'(1)) : '0;

  logic [NK-1:0] keep_k;
  for (genvar k = 0; k < NK; k++) begin : g_keep_k
    assign keep_k[k] = |best_k_oh[NK-1:k];
  end

  always_comb begin
    mis_ckpt_valid = '0;
    for (int k = 0; k < NK; k++) begin
      if (keep_k[k]) mis_ckpt_valid[ckpt_head + KW'(k)] = 1'b1;
    end
  end

  // ---- walk step ----
  logic [CW-1:0] walk_step;
  assign walk_step = (walk_rem_q > ICW'(N)) ? CW'(N) : CW'(walk_rem_q);
  for (genvar k = 0; k < N; k++) begin : g_walk_en
    assign walk_slot_en[k] = walk_active_q & (CW'(k) < walk_step);
  end

  // ---- Pre-decoded next-cycle RenLog read address (decodes static FF candidates in parallel with mispred select) ----
  function automatic logic [RPK-1:0] pack_log_rd(input logic [IW-1:0] addr);
    logic [NL-1:0] oh;
    logic [NB-1:0] un;
    logic [BW-1:0] bk;
    logic [LW-1:0] ln;
    bk = addr[BW-1:0];
    ln = addr[IW-1:BW];
    for (int l = 0; l < NL; l++) oh[l] = (ln == LW'(l));
    for (int b = 0; b < NB; b++) un[b] = (b == NB - 1) ? 1'b0 : (BW'(b) < bk);
    return {bk, un, oh};
  endfunction

  logic [RPK-1:0] mis_cands [NK+1];
  logic [NK:0]    mis_sel;
  logic [RPK-1:0] mis_pack, norm_pack, rd_pack;
  logic [IW-1:0]  norm_base;

  for (genvar s = 0; s < NK; s++) begin : g_mis_cand
    assign mis_cands[s] = pack_log_rd(slot_ptr_q[s]);
    assign mis_sel[s]   = ckpt_rd_slot_oh[s] & ~slot_eq_br[s];
  end
  assign mis_cands[NK] = pack_log_rd(ren_rob_head);
  assign mis_sel[NK]   = ~ckpt_rd_hit | slot_hit_eq;

  ttg_onehot_mux #(.N(NK + 1), .W(RPK)) u_mis_rd_pack (.sel(mis_sel), .data(mis_cands), .out(mis_pack));

  logic [ICW-1:0] head_norm_d;
  assign head_norm_d = ren_head_tag_q + ICW'(commit_cnt);

  assign norm_base = (walk_active_q && (walk_rem_q > ICW'(walk_step))) ? (walk_ptr_q + IW'(walk_step))
                                                                       : head_norm_d[IW-1:0];
  assign norm_pack = pack_log_rd(norm_base);

  localparam logic [RPK-1:0] FLUSH_RD_PACK = {{BW{1'b0}}, {NB{1'b0}}, {{(NL-1){1'b0}}, 1'b1}};
  assign rd_pack      = flush ? FLUSH_RD_PACK : (mispred ? mis_pack : norm_pack);
  assign rd_base_oh   = rd_pack[NL-1:0];
  assign rd_use_next  = rd_pack[NL +: NB];
  assign rd_base_bank = rd_pack[NL + NB +: BW];

  // ---- next head/tail tags & pre-registered log_ge_q (commit_cnt & dis_ready both pushed late) ----
  logic [ICW-1:0] free_taken_base, free_hold_base, free_taken_d, free_hold_d, free_mis_d;
  logic [N:1]     log_ge_taken, log_ge_hold, log_ge_mis;
  always_comb begin
    // Factor commit_cnt out of the 9-bit tail-head subtraction (exact mod 2^ICW)
    free_taken_base = ICW'(ROB_NUM) - (tail_taken_cand - ren_head_tag_q);
    free_hold_base  = ICW'(ROB_NUM) - (ren_tail_tag_q  - ren_head_tag_q);
    free_taken_d    = free_taken_base + ICW'(commit_cnt);
    free_hold_d     = free_hold_base  + ICW'(commit_cnt);
    free_mis_d      = ICW'(ROB_NUM) - ({1'b0, br_age} + ICW'(1));
    for (int k = 1; k <= N; k++) begin
      log_ge_taken[k] = (free_taken_d >= ICW'(k));
      log_ge_hold[k]  = (free_hold_d  >= ICW'(k));
      log_ge_mis[k]   = (free_mis_d   >= ICW'(k));
    end

    if (flush) begin
      ren_head_tag_d = '0;
      ren_tail_tag_d = '0;
      log_ge_d       = '1;
    end else if (mispred) begin
      ren_head_tag_d = ren_head_tag_q;
      ren_tail_tag_d = ren_head_tag_q + {1'b0, br_age} + ICW'(1);
      log_ge_d       = log_ge_mis;
    end else if (walk_active_q) begin
      ren_head_tag_d = head_norm_d;
      ren_tail_tag_d = ren_tail_tag_q;
      log_ge_d       = log_ge_hold;
    end else begin
      ren_head_tag_d = head_norm_d;
      ren_tail_tag_d = normal_tail_tag_d;
      log_ge_d       = dis_ready ? log_ge_taken : log_ge_hold;
    end
  end

  // ---- next state: flush > mispred > walk > normal ----
  always_ff @(posedge clk) begin
    if (!rst_n || flush) begin
      ren_head_tag_q  <= '0;
      ren_tail_tag_q  <= '0;
      log_ge_q        <= '1;
      ckpt_valid_q    <= '0;
      ckpt_head_tag_q <= '0;
      ckpt_tail_tag_q <= '0;
      walk_active_q   <= 1'b0;
      walk_ptr_q      <= '0;
      walk_rem_q      <= '0;
      for (int s = 0; s < NK; s++) begin
        ckpt_rob_idx_q[s] <= '0;
        slot_ptr_q[s]     <= '0;
      end
    end else if (mispred) begin
      ren_head_tag_q  <= ren_head_tag_d;
      ren_tail_tag_q  <= ren_tail_tag_d;
      log_ge_q        <= log_ge_d;
      ckpt_valid_q    <= mis_ckpt_valid;
      ckpt_head_tag_q <= ckpt_rd_hit ? ckpt_head_tag_q : '0;
      ckpt_tail_tag_q <= mis_ckpt_tail_tag;
      walk_active_q   <= mis_walk_active;
      walk_ptr_q      <= mis_walk_ptr;
      walk_rem_q      <= mis_walk_rem;
    end else if (walk_active_q) begin
      ren_head_tag_q  <= ren_head_tag_d;
      ren_tail_tag_q  <= ren_tail_tag_d;
      log_ge_q        <= log_ge_d;
      ckpt_head_tag_q <= ckpt_head_tag_after_ret;
      ckpt_valid_q    <= ckpt_valid_q & ~retire_slot_mask;
      walk_ptr_q      <= walk_ptr_q + IW'(walk_step);
      walk_rem_q      <= walk_rem_q - ICW'(walk_step);
      walk_active_q   <= (walk_rem_q > ICW'(walk_step));
    end else begin
      ren_head_tag_q  <= ren_head_tag_d;
      ren_tail_tag_q  <= ren_tail_tag_d;
      log_ge_q        <= log_ge_d;
      ckpt_head_tag_q <= ckpt_head_tag_after_ret;
      ckpt_tail_tag_q <= ckpt_tail_tag_q + KCW'(ckpt_wr_en);
      ckpt_valid_q    <= (ckpt_valid_q & ~retire_slot_mask) | (ckpt_wr_en ? (NK'(1) << ckpt_wr_slot) : '0);
      if (ckpt_wr_en) begin
        ckpt_rob_idx_q[ckpt_wr_slot] <= ckpt_wr_rob_idx;
        slot_ptr_q[ckpt_wr_slot]     <= ckpt_wr_rob_idx + IW'(1);
      end
    end
  end

`ifndef SYNTHESIS
  logic [ICW-1:0] sva_log_free;
  logic [IW-1:0]  sva_rd_base_ref;
  logic [RPK-1:0] sva_rd_pack_ref;
  always_comb begin
    sva_log_free = ICW'(ROB_NUM) - (ren_tail_tag_q - ren_head_tag_q);
    if (flush)              sva_rd_base_ref = '0;
    else if (mispred)       sva_rd_base_ref = mis_walk_active ? mis_walk_ptr : ren_rob_head;
    else if (walk_active_q) sva_rd_base_ref = (walk_rem_q > ICW'(walk_step)) ? (walk_ptr_q + IW'(walk_step))
                                                                             : (ren_rob_head + IW'(commit_cnt));
    else                    sva_rd_base_ref = ren_rob_head + IW'(commit_cnt);
    sva_rd_pack_ref = pack_log_rd(sva_rd_base_ref);
  end

  for (genvar k = 1; k <= N; k++) begin : g_sva_lge
    a_ctl_log_ge_eq: assert property (@(posedge clk) disable iff (!rst_n)
      log_ge_q[k] == (sva_log_free >= ICW'(k)))
      else $error("[REN_CTL] log_ge_q[%0d]=%b != (free=%0d >= %0d)", k, log_ge_q[k], sva_log_free, k);
  end

  for (genvar s = 0; s < NK; s++) begin : g_sva_slot
    a_ctl_le_br_eq: assert property (@(posedge clk) disable iff (!rst_n)
      slot_le_br[s] == (slot_age[s] <= br_age))
      else $error("[REN_CTL] slot_le_br[%0d] mismatch", s);
    a_ctl_slot_ptr_eq: assert property (@(posedge clk) disable iff (!rst_n)
      (!ckpt_valid_q[s]) || (slot_ptr_q[s] == (ckpt_rob_idx_q[s] + IW'(1))))
      else $error("[REN_CTL] slot_ptr_q[%0d] mismatch", s);
  end

  a_ctl_rd_pack_eq: assert property (@(posedge clk) disable iff (!rst_n)
    rd_pack == sva_rd_pack_ref)
    else $error("[REN_CTL] pre-decoded rd_pack mismatch");
`endif

endmodule

`default_nettype wire
