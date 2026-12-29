// Ref: back-end/Ren.cpp  class Ren  (comb_alloc / comb_rename / comb_fire / seq + local RenLog + K-ckpt + 8-wide walk)
`default_nettype none

// Rename stage: pipeline register -> free-list allocation -> RAT lookup + same-group bypass -> Dispatch;
// on fire the RAT/free list/local RenLog advance and sparse branches checkpoint; commit reads local RenLog;
// mispredict restores sparse checkpoint (or arch RAT) and runs 8-wide forward walk via RenLog.
module ren_core
  import ttg_cfg_pkg::*;
  import ren_pkg::*;
#(
  parameter int N  = DECODE_WIDTH,
  parameter int C  = COMMIT_WIDTH,
  parameter int NK = REN_CKPT_NUM,
  parameter int KW = (NK > 1) ? $clog2(NK) : 1,
  parameter int CW = $clog2(C + 1)
) (
  input  logic                     clk,
  input  logic                     rst_n,
  // dec2ren
  input  logic [N-1:0]             dec_valid,
  input  ren_inst_t                dec_uop [N],
  // dec_bcast / rob_bcast / dis2ren
  input  logic                     dec_mispred,
  input  logic [ROB_IDX_WIDTH-1:0] dec_redirect_rob_idx,
  input  logic                     dis_ready,
  input  logic                     rob_flush,
  input  logic                     rob_interrupt,
  // rob_commit (only valid/exception/type; rename fields live in local ren_log)
  input  ren_commit_t              commit [C],
  // S6a PRF Hi-pool throttle (pure-FF inputs from u_prf)
`ifdef VERILATOR
  input  logic                     prf2ren_hi_low = 1'b0,
  input  logic [N:1]               prf2ren_hi_ge  = '1,
  input  logic                     rob_hi_ovf_flush = 1'b0,
`else
  input  logic                     prf2ren_hi_low,
  input  logic [N:1]               prf2ren_hi_ge,
  input  logic                     rob_hi_ovf_flush,
`endif
  // ren2dec / ren2dis / ren2rob
  output logic                     ren2dec_ready,
  output logic                     ren2rob_walking,
  output logic [N-1:0]             ren2dis_valid,
  output ren_out_uop_t             ren2dis_uop [N],
  // commit-side dest_preg from local ren_log (for soc_tb difftest probe)
  output preg_t                    commit_dest_preg [C],
  // S6a PRF architectural old_dest_preg reclaim (pure-FF outputs from free_q / reclaim_preg_q)
  output logic [C-1:0]             ren2prf_reclaim_valid,
  output preg_t                    ren2prf_reclaim_preg [C]
);

  localparam int NR      = 3 * N;
  localparam int INT_TW  = $clog2(PRF_NUM);
  localparam int SW      = $clog2(N + 1);
  localparam int NBANK   = PRF_BANK_NUM;
  localparam int B_PW    = $clog2(PRF_NUM / NBANK) + 1;       // 7-bit per-bank wrap pointer
  localparam int CKPT_HW = NBANK * B_PW;                      // 28-bit packed 4-bank checkpoint head
  localparam int B_LW_W  = NBANK * SW + 4;                    // {rr_ld, rr_alu, b_need[3..0]}

  logic [N-1:0] inst_valid, alloc_req, alloc_valid, fire, rat_cand, is_branch;
  logic [N-1:0] int_prefix_ok, fp_prefix_ok, log_prefix_ok, first_blocked;
  logic [N-1:0] elim;                           // move elimination: renamed away (registered in u_pipe)
  logic [N-1:0] is_csr_div, is_ld_alloc;
  ren_inst_t    inst [N];
  preg_t        b_window [NBANK][N], alloc_reg [N], free_count;
  logic [B_PW-1:0] b_free_count [NBANK], b_head [NBANK], ckpt_b_head [NBANK];
  logic [N:1]   hi_ge;
  logic         log_empty, hi_replay_1_q;
  logic [N-1:0] ren_log_ok;
  logic [SW-1:0] b_need_after [N][NBANK], b_shift_raw [NBANK], b_shift_last [NBANK];
  logic [1:0]   rr_alu_q, rr_ld_q, rr_alu_d, rr_ld_d;
  logic [1:0]   rr_alu_after [N], rr_ld_after [N], rr_alu_last, rr_ld_last;
  logic [B_LW_W-1:0] b_lw_in [N], b_lw_out;
  // rename
  areg_t        rd_areg [NR];
  preg_t        rd_preg [NR];
  preg_t        dest_normal [N], src1_normal [N], src2_normal [N];
  preg_t        old_dest_preg [N], src1_preg [N], src2_preg [N], dest_preg [N];
  areg_t        dest_areg [N];
  preg_t        fp_dest [N], fp_src1 [N], fp_src2 [N], fp_src3 [N], fp_old [N];
  logic [RAT_NUM*INT_TW-1:0] ckpt_wr_rat, ckpt_rat;
  // sparse checkpoint & local ren_log & walk
  logic                     walk_active;
  logic [N-1:0]             walk_slot_en;
  logic [ROB_IDX_WIDTH-1:0] lane_rob_idx [N];
  logic [ROB_LINE_NUM-1:0]  log_rd_base_oh, log_rd_cur_base_oh;
  logic [ROB_BANK_NUM-1:0]  log_rd_use_next, log_rd_cur_use_next, log_rd_bank_adv;
  logic [$clog2(ROB_BANK_NUM)-1:0] log_rd_base_bank;
  logic                     ckpt_wr_en, ckpt_rd_hit;
  logic [KW-1:0]            ckpt_wr_slot;
  logic [NK-1:0]            ckpt_rd_slot_oh;
  logic [N-1:0]             ckpt_wr_lane_oh;
  ren_log_entry_t           log_wr_entry [N];
  ren_log_entry_t           log_rd_slot [N];
  logic [CKPT_HW-1:0]       b_head_after_pack [N], ckpt_wr_head, ckpt_rd_head;
  logic         any_out;
  // walk muxed INT RAT / free-list inputs
  logic [N-1:0] rat_alloc_cand, rat_lane_valid, walk_int_rat, walk_int_alloc;
  areg_t        rat_alloc_areg [N];
  preg_t        rat_alloc_preg [N];
  logic [SW-1:0] walk_b_cnt [NBANK];
  // commit
  logic [C-1:0] reclaim_all;      // every retiring destination (either domain)
  logic [C-1:0] reclaim;          // ... INT domain
  logic [C-1:0] c_fp;
  logic [CW-1:0] alloc_commit_total;
  logic [CW-1:0] alloc_commit_b [NBANK];
  logic [C-1:0] free;             // commit slot returns its old register to the free list
  logic [C-1:0] c_elim;
  logic [C-1:0] c_valid, c_dest_en, c_pf_inst, c_pf_load, c_pf_store, c_illegal;
  logic [dis_pkg::INST_TYPE_W-1:0] c_type [C];
  areg_t        c_dest_areg [C];
  preg_t        c_dest_preg [C];
  preg_t        c_old_dest_preg [C];

  assign ren2rob_walking = walk_active;

  logic                s1_empty, s2_take_new;
  logic [RAT_NUM-1:0]  pipe_rd_oh_q [3*N];
  logic [RAT_NUM-1:0]  pipe_wr_oh_q [N];
  logic [N-1:0]        pipe_is_branch_q;
  logic [N-1:0]        pipe_hit_dest_q [N], pipe_hit_src1_q [N], pipe_hit_src2_q [N];

  ren_inst_pipe u_pipe (
    .clk(clk), .rst_n(rst_n), .dec_valid(dec_valid), .dec_uop(dec_uop),
    .s1_take_new(ren2dec_ready), .s2_take_new(s2_take_new),
    .kill(rob_flush | dec_mispred), .fire(fire),
    .first_blocked(first_blocked), .dis_ready(dis_ready), .walk_active(walk_active),
    .s1_empty(s1_empty), .valid(inst_valid), .inst(inst),
    .rd_oh_q(pipe_rd_oh_q), .wr_oh_q(pipe_wr_oh_q),
    .elim_q(elim), .is_branch_q(pipe_is_branch_q),
    .raw_hit_dest_q(pipe_hit_dest_q), .raw_hit_src1_q(pipe_hit_src1_q), .raw_hit_src2_q(pipe_hit_src2_q)
  );

  // ---- field views of the pipeline register / commit entries ----
  for (genvar i = 0; i < N; i++) begin : g_view
    assign dest_areg[i]     = inst[i].dest_areg;
    assign rd_areg[i]       = inst[i].dest_areg;
    assign rd_areg[N+i]     = inst[i].src1_areg;
    assign rd_areg[2*N+i]   = inst[i].src2_areg;
    assign dest_normal[i]   = rd_preg[i];
    assign src1_normal[i]   = rd_preg[N+i];
    assign src2_normal[i]   = rd_preg[2*N+i];
    assign alloc_req[i]     = inst_valid[i] & inst[i].dest_en & ~inst[i].dest_fp & ~elim[i];
    assign rat_cand[i]      = inst_valid[i] & inst[i].dest_en & ~inst[i].dest_fp;
    assign is_branch[i]     = pipe_is_branch_q[i];
    assign is_csr_div[i]    = (inst[i].inst_type == dis_pkg::INST_CSR) ||
                              (inst[i].inst_type == dis_pkg::INST_DIV);
    assign is_ld_alloc[i]   = (inst[i].inst_type == dis_pkg::INST_LOAD) ||
                              (inst[i].inst_type == dis_pkg::INST_AMO);

    assign log_wr_entry[i] = '{
      dest_en:       inst[i].dest_en,
      dest_fp:       inst[i].dest_fp,
      dest_areg:     inst[i].dest_areg,
      dest_preg:     inst[i].dest_fp ? fp_dest[i] : dest_preg[i],
      old_dest_preg: inst[i].dest_fp ? fp_old[i]  : old_dest_preg[i],
      me_elim:       elim[i]
    };

    assign walk_int_rat[i]   = walk_slot_en[i] & log_rd_slot[i].dest_en & ~log_rd_slot[i].dest_fp;
    assign walk_int_alloc[i] = walk_int_rat[i] & ~log_rd_slot[i].me_elim;
    assign rat_alloc_cand[i] = walk_active ? walk_int_rat[i]           : rat_cand[i];
    assign rat_lane_valid[i] = walk_active ? walk_slot_en[i]           : ren2dis_valid[i];
    assign rat_alloc_areg[i] = walk_active ? log_rd_slot[i].dest_areg  : dest_areg[i];
    assign rat_alloc_preg[i] = walk_active ? log_rd_slot[i].dest_preg  : dest_preg[i];
  end
  for (genvar k = 0; k < C; k++) begin : g_commit_view
    assign c_valid[k]          = commit[k].valid;
    assign c_pf_inst[k]        = commit[k].page_fault_inst;
    assign c_pf_load[k]        = commit[k].page_fault_load;
    assign c_pf_store[k]       = commit[k].page_fault_store;
    assign c_illegal[k]        = commit[k].illegal_inst;
    assign c_type[k]           = commit[k].inst_type;
    // rename fields come from local ren_log (1R1W: normal cycles read at ren_rob_head)
    assign c_dest_en[k]        = log_rd_slot[k].dest_en;
    assign c_elim[k]           = log_rd_slot[k].me_elim;
    assign c_fp[k]             = log_rd_slot[k].dest_fp;
    assign c_dest_areg[k]      = log_rd_slot[k].dest_areg;
    assign c_dest_preg[k]      = log_rd_slot[k].dest_preg;
    assign c_old_dest_preg[k]  = log_rd_slot[k].old_dest_preg;
    assign commit_dest_preg[k] = log_rd_slot[k].dest_preg;
  end

  // ---- sparse K-checkpoint & walk controller + local ROB-indexed RenLog ----
  ren_ckpt_ctl u_ckpt_ctl (
    .clk(clk), .rst_n(rst_n),
    .inst_valid(inst_valid), .out_valid(ren2dis_valid), .dis_ready(dis_ready),
    .is_branch(is_branch),
    .commit_valid(c_valid), .flush(rob_flush), .mispred(dec_mispred),
    .dec_redirect_rob_idx(dec_redirect_rob_idx),
    .walk_active(walk_active), .log_empty(log_empty), .log_prefix_ok(log_prefix_ok), .lane_rob_idx(lane_rob_idx),
    .rd_base_oh(log_rd_base_oh), .rd_use_next(log_rd_use_next),
    .rd_cur_base_oh(log_rd_cur_base_oh), .rd_cur_use_next(log_rd_cur_use_next),
    .rd_bank_adv(log_rd_bank_adv), .rd_base_bank(log_rd_base_bank),
    .walk_slot_en(walk_slot_en),
    .ckpt_wr_en(ckpt_wr_en), .ckpt_wr_slot(ckpt_wr_slot), .ckpt_wr_lane_oh(ckpt_wr_lane_oh),
    .ckpt_rd_hit(ckpt_rd_hit), .ckpt_rd_slot_oh(ckpt_rd_slot_oh)
  );

  ren_log u_log (
    .clk(clk), .wr_valid(ren2dis_valid), .wr_en(dis_ready), .wr_rob_idx(lane_rob_idx), .wr_entry(log_wr_entry),
    .rd_base_oh(log_rd_base_oh), .rd_use_next(log_rd_use_next),
    .rd_cur_base_oh(log_rd_cur_base_oh), .rd_cur_use_next(log_rd_cur_use_next),
    .rd_bank_adv(log_rd_bank_adv), .rd_base_bank(log_rd_base_bank),
    .rd_slot(log_rd_slot)
  );

  for (genvar b = 0; b < NBANK; b++) begin : g_walk_b
    logic [N-1:0] walk_b_hit;
    for (genvar i = 0; i < N; i++) begin : g_wi
      assign walk_b_hit[i] = walk_int_alloc[i] && (log_rd_slot[i].dest_preg[1:0] == 2'(b));
    end
    ttg_popcount #(.N(N)) u_walk_b_pc (.bits(walk_b_hit), .count(walk_b_cnt[b]));
  end

  // ---- allocation (comb_alloc): v4a_2p2_lsu2 4-bank balanced allocator + S6a Hi-pool throttle ----
  always_ff @(posedge clk) begin
    if (!rst_n)
      hi_replay_1_q <= 1'b0;
    else if (rob_hi_ovf_flush)
      hi_replay_1_q <= 1'b1;
    else if (rob_flush || ((|c_valid) && !rob_interrupt))
      hi_replay_1_q <= 1'b0;
  end

  assign hi_ge      = !prf2ren_hi_low ? {N{1'b1}} : (log_empty ? prf2ren_hi_ge : '0);
  assign ren_log_ok = hi_replay_1_q ? {{(N-1){1'b0}}, log_empty} : log_prefix_ok;

  ren_bank_alloc_sel u_alloc (
    .req(alloc_req), .is_csr_div(is_csr_div), .is_ld(is_ld_alloc),
    .window(b_window), .b_free_count(b_free_count), .hi_ge(hi_ge),
    .rr_alu_in(rr_alu_q), .rr_ld_in(rr_ld_q),
    .alloc_valid(alloc_valid), .prefix_ok(int_prefix_ok), .alloc_reg(alloc_reg),
    .b_need_after(b_need_after), .rr_alu_after(rr_alu_after), .rr_ld_after(rr_ld_after)
  );

  ren_handshake u_hs (
    .inst_valid(inst_valid), .int_prefix_ok(int_prefix_ok), .fp_prefix_ok(fp_prefix_ok),
    .log_prefix_ok(ren_log_ok), .walk_active(walk_active), .s1_empty(s1_empty), .dis_ready(dis_ready),
    .flush(rob_flush), .mispred(dec_mispred), .out_valid(ren2dis_valid), .fire(fire),
    .first_blocked(first_blocked), .s2_take_new(s2_take_new), .ren2dec_ready(ren2dec_ready)
  );

  // ---- rename (comb_rename) ----
  ren_dep_check u_dep (
    .inst_valid(inst_valid[N-2:0]),
    .raw_hit_dest(pipe_hit_dest_q), .raw_hit_src1(pipe_hit_src1_q), .raw_hit_src2(pipe_hit_src2_q),
    .alloc_reg(alloc_reg), .elim(elim), .dest_normal(dest_normal), .src1_normal(src1_normal), .src2_normal(src2_normal),
    .old_dest_preg(old_dest_preg), .src1_preg(src1_preg), .src2_preg(src2_preg), .dest_preg_out(dest_preg)
  );

  // ---- F/D domain ----
  logic [C-1:0] reclaim_fp;   // retiring FP destinations: ren_fp's arch RAT / free list
  assign reclaim_fp = reclaim_all & c_fp;
  ren_fp u_fp (
    .clk(clk), .rst_n(rst_n), .inst_valid(inst_valid), .inst(inst),
    .out_valid(ren2dis_valid), .dis_ready(dis_ready),
    .dec_mispred(dec_mispred), .rob_flush(rob_flush),
    .ckpt_wr_en(ckpt_wr_en), .ckpt_wr_slot(ckpt_wr_slot), .ckpt_wr_lane_oh(ckpt_wr_lane_oh),
    .ckpt_rd_hit(ckpt_rd_hit), .ckpt_rd_slot_oh(ckpt_rd_slot_oh),
    .walk_active(walk_active), .walk_slot_en(walk_slot_en), .walk_entry(log_rd_slot),
    .reclaim(reclaim_fp), .c_dest_areg(c_dest_areg),
    .c_dest_preg(c_dest_preg), .c_old_dest_preg(c_old_dest_preg), .prefix_ok(fp_prefix_ok),
    .dest_preg(fp_dest), .src1_preg(fp_src1), .src2_preg(fp_src2),
    .src3_preg(fp_src3), .old_dest_preg(fp_old)
  );

  for (genvar i = 0; i < N; i++) begin : g_out
    assign ren2dis_uop[i] = '{diag_val: inst[i].diag_val, dest_areg: inst[i].dest_areg,
                              src1_areg: inst[i].src1_areg, ftq_idx: inst[i].ftq_idx,
                              ftq_offset: inst[i].ftq_offset, ftq_is_last: inst[i].ftq_is_last,
                              inst_type: inst[i].inst_type, dest_en: inst[i].dest_en, src1_en: inst[i].src1_en,
                              src2_en: inst[i].src2_en, is_atomic: inst[i].is_atomic,
                              src1_is_pc: inst[i].src1_is_pc, src2_is_imm: inst[i].src2_is_imm,
                              is_word: inst[i].is_word,
                              func3: inst[i].func3, func7: inst[i].func7, imm: inst[i].imm,
                              csr_idx: inst[i].csr_idx,
                              page_fault_inst: inst[i].page_fault_inst, pf_inst_hi: inst[i].pf_inst_hi,
                              illegal_inst: inst[i].illegal_inst,
                              dest_preg: inst[i].dest_fp ? fp_dest[i] : dest_preg[i],
                              src1_preg: inst[i].src1_fp ? fp_src1[i] : src1_preg[i],
                              src2_preg: inst[i].src2_fp ? fp_src2[i] : src2_preg[i],
                              me_elim: elim[i],
                              dest_fp: inst[i].dest_fp, src1_fp: inst[i].src1_fp, src2_fp: inst[i].src2_fp,
                              src3_en: inst[i].src3_en, src3_preg: fp_src3[i], fp_cls: inst[i].fp_cls};
  end

  // ---- commit side ----
  ren_commit_filter u_cf (
    .commit_valid(c_valid), .commit_dest_en(c_dest_en), .commit_page_fault_inst(c_pf_inst),
    .commit_page_fault_load(c_pf_load), .commit_page_fault_store(c_pf_store), .commit_illegal_inst(c_illegal),
    .commit_inst_type(c_type), .commit_elim(c_elim | c_fp), .rob_interrupt(rob_interrupt),
    .reclaim(reclaim_all), .alloc_total(alloc_commit_total)
  );
  // the FP domain has its own free list / arch RAT (ren_fp); alloc_total above counts INT registers only
  assign reclaim = reclaim_all & ~c_fp;

  // 1-cycle pipelined commit -> ren_arch_cnt (cuts u_rob/rd_onehot_q -> u_ren/u_cnt/cnt_q, -0.03% SPEC06 IPC)
  logic [C-1:0] cnt_reclaim_q;
  preg_t        cnt_dest_preg_q [C];
  preg_t        cnt_old_preg_q [C];
  always_ff @(posedge clk) begin
    if (!rst_n) begin
      cnt_reclaim_q <= '0;
    end else begin
      cnt_reclaim_q   <= reclaim;
      cnt_dest_preg_q <= c_dest_preg;
      cnt_old_preg_q  <= c_old_dest_preg;
    end
  end

  // free-list returns (move elimination): a retiring destination frees its old register only when no architectural
  // RAT entry names the register any more
  ren_arch_cnt u_cnt (
    .clk(clk), .rst_n(rst_n), .reclaim(cnt_reclaim_q), .dest_preg(cnt_dest_preg_q), .old_preg(cnt_old_preg_q),
    .free(free)
  );
  // 1-cycle pipelined INT free-list reclaim (decouples ren_arch_cnt from ren_free_list write)
  logic [C-1:0] free_q;
  preg_t        reclaim_preg_q [C];
  always_ff @(posedge clk) begin
    if (!rst_n) begin
      free_q <= '0;
    end else begin
      free_q         <= free;
      reclaim_preg_q <= cnt_old_preg_q;
    end
  end
  assign ren2prf_reclaim_valid = free_q;
  assign ren2prf_reclaim_preg  = reclaim_preg_q;

  for (genvar b = 0; b < NBANK; b++) begin : g_cmt_b
    logic [C-1:0] c_b_alloc;
    for (genvar k = 0; k < C; k++) begin : g_ck
      assign c_b_alloc[k] = reclaim[k] && !c_elim[k] && (c_dest_preg[k][1:0] == 2'(b));
    end
    ttg_popcount #(.N(C)) u_cmt_b_pc (.bits(c_b_alloc), .count(alloc_commit_b[b]));
  end

  ren_rat #(.PRE_OH(1'b1)) u_rat (
    .clk(clk), .rst_n(rst_n), .rd_areg(rd_areg), .rd_oh_in(pipe_rd_oh_q), .rd_preg(rd_preg),
    .alloc_cand(rat_alloc_cand), .lane_valid(rat_lane_valid), .fire_en(walk_active | dis_ready),
    .alloc_areg(rat_alloc_areg), .wr_oh_in(pipe_wr_oh_q), .use_wr_oh(~walk_active), .alloc_preg(rat_alloc_preg),
    .ckpt_wr_en(ckpt_wr_en), .ckpt_wr_lane_oh(ckpt_wr_lane_oh),
    .reclaim(reclaim), .commit_areg(c_dest_areg), .commit_preg(c_dest_preg),
    .flush(rob_flush), .mispred(dec_mispred), .ckpt_hit(ckpt_rd_hit), .ckpt_rat(ckpt_rat),
    .ckpt_wr_rat(ckpt_wr_rat)
  );

  // Keep dis_ready off shift_raw; ren_int_bank_fl applies shift_en = walk_active | dis_ready at final 2:1 mux
  for (genvar i = 0; i < N; i++) begin : g_blw_in
    assign b_lw_in[i] = {rr_ld_after[i], rr_alu_after[i],
                         b_need_after[i][3], b_need_after[i][2], b_need_after[i][1], b_need_after[i][0]};
  end
  ren_last_write #(.N(N), .W(B_LW_W)) u_shift_next (
    .hit(ren2dis_valid), .data(b_lw_in), .any(any_out), .value(b_lw_out)
  );
  assign rr_alu_last = b_lw_out[NBANK * SW +: 2];
  assign rr_ld_last  = b_lw_out[NBANK * SW + 2 +: 2];
  for (genvar b = 0; b < NBANK; b++) begin : g_bshift
    assign b_shift_last[b] = b_lw_out[b * SW +: SW];
    assign b_shift_raw[b]  = walk_active ? walk_b_cnt[b] : (any_out ? b_shift_last[b] : '0);
  end

  // Split ALU/LD round-robin bank pointers (updated ONLY on normal fire; preserved across flush/mispred/walk)
  assign rr_alu_d = (!rob_flush && !dec_mispred && !walk_active && dis_ready && any_out) ? rr_alu_last : rr_alu_q;
  assign rr_ld_d  = (!rob_flush && !dec_mispred && !walk_active && dis_ready && any_out) ? rr_ld_last  : rr_ld_q;
  always_ff @(posedge clk) begin
    if (!rst_n) begin
      rr_alu_q <= 2'd0;
      rr_ld_q  <= 2'd0;
    end else begin
      rr_alu_q <= rr_alu_d;
      rr_ld_q  <= rr_ld_d;
    end
  end

  ren_int_bank_fl u_fl (
    .clk(clk), .rst_n(rst_n), .shift_raw(b_shift_raw), .shift_en(walk_active | dis_ready), .walk_active(walk_active),
    .reclaim(free_q), .reclaim_preg(reclaim_preg_q), .alloc_commit_b(alloc_commit_b),
    .flush(rob_flush), .mispred(dec_mispred), .ckpt_hit(ckpt_rd_hit),
    .ckpt_head(ckpt_b_head), .window(b_window), .free_count_b(b_free_count), .head_b(b_head)
  );

  // Total INT free count for sva_ren bind
  assign free_count = preg_t'(b_free_count[0]) + preg_t'(b_free_count[1]) +
                      preg_t'(b_free_count[2]) + preg_t'(b_free_count[3]);

  // ---- branch checkpoints: pack all 4 per-bank 7-bit heads (28b) ----
  for (genvar i = 0; i < N; i++) begin : g_head_after
    for (genvar b = 0; b < NBANK; b++) begin : g_hb
      assign b_head_after_pack[i][b * B_PW +: B_PW] = b_head[b] + B_PW'(b_need_after[i][b]);
    end
  end

  ttg_onehot_mux #(.N(N), .W(CKPT_HW)) u_ckpt_head_sel (
    .sel(ckpt_wr_lane_oh), .data(b_head_after_pack), .out(ckpt_wr_head)
  );

  // 1-cycle pipelined checkpoint write (matches ren_rat's 1-cycle ckpt_wr_rat)
  logic               ckpt_wr_en_q;
  logic [KW-1:0]      ckpt_wr_slot_q;
  logic [CKPT_HW-1:0] ckpt_wr_head_q;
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

  ren_ckpt #(.RW(RAT_NUM * INT_TW), .HW(CKPT_HW)) u_ckpt (
    .clk(clk), .rst_n(rst_n),
    .wr_en(ckpt_wr_en_q), .wr_slot(ckpt_wr_slot_q),
    .wr_rat(ckpt_wr_rat), .wr_head(ckpt_wr_head_q),
    .rd_slot_oh(ckpt_rd_slot_oh), .rd_rat(ckpt_rat), .rd_head(ckpt_rd_head)
  );
  for (genvar b = 0; b < NBANK; b++) begin : g_ckpt_b
    assign ckpt_b_head[b] = ckpt_rd_head[b * B_PW +: B_PW];
  end

  // lint sink: alloc_valid and free_count are bound by sva_ren (SOC_SVA=1)
  logic unused_sva_sigs;
  assign unused_sva_sigs = (^alloc_valid) ^ (^free_count) ^ (^alloc_commit_total);

endmodule

`default_nettype wire
