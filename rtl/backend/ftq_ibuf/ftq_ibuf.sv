// Ref: back-end/FtqIbuf.cpp  class FtqIbuf (+ InstructionBuffer.cpp, include/FTQ.h) — Unified FTQ-64 + EXP-109
`default_nettype none

// Unified FTQ-64 + IBuf top:
//   ftq_ibuf_ctrl    front-end ibuf handshake, group compaction ranks, ibuf pop count
//   ibuf             instruction ring buffer (feeds the Idu issue group)
//   ftq_ptr          Unified FTQ-64 6-pointer ring (train_ptr/comm_ptr/pd_ptr/s2_ptr/ifu_ptr/bpu_ptr)
//   ftq_pc           Unified FTQ-64 PC storage (FE + PRF + ROB + single train_ptr + Dispatch)
//   ftq_bpu          Block ID (S2) + slot kind (PD) + in-place train_ptr bitmap drain (EXP-109)
module ftq_ibuf import ttg_cfg_pkg::*; import ftq_ibuf_pkg::*; import front_pkg::*;
  import bpu_types_pkg::FTB_BLK_ID_W; (
  input  logic clk,
  input  logic rst_n,
  // Trimmed instruction payload from core_front2back
  input  logic [BACKEND_FETCH_WIDTH-1:0] front2ftq_valid,
  input  logic [31:0]                    front2ftq_inst [BACKEND_FETCH_WIDTH],
  input  logic [BACKEND_FETCH_WIDTH-1:0] front2ftq_page_fault_inst,
  input  logic [BACKEND_FETCH_WIDTH-1:0] front2ftq_pf_inst_hi,
  input  logic [FTQ_IDX_WIDTH-1:0]       front2ftq_ftq_idx,
  // Unified FTQ-64 frontend write requests (bypass stall hold) + registered view back to front_top
  input  fe_ftq_s0_t                     fe2ftq_s0,
  input  fe_ftq_s2_t                     fe2ftq_s2,
  input  fe_ftq_pd_t                     fe2ftq_pd,
  output ftq_fe_view_t                   ftq2fe,
  // Backend control / commit / lookup ports
  input  logic [DECODE_WIDTH-1:0] idu_consume_fire,
  input  logic br_redirect_mispred,
  input  logic br_redirect_taken,
  input  logic [FTQ_IDX_WIDTH-1:0] br_redirect_ftq_idx,
  input  logic [FTQ_OFFSET_WIDTH-1:0] br_redirect_ftq_offset,
  input  logic [XLEN_BITS-1:0] br_redirect_pc,
  input  logic rob_bcast_flush,
  input  logic rob_flush_now,
  input  logic [COMMIT_WIDTH-1:0] rob_commit_valid,
  input  logic [FTQ_IDX_WIDTH-1:0] rob_commit_uop_ftq_idx [COMMIT_WIDTH],
  input  logic [FTQ_OFFSET_WIDTH-1:0] rob_commit_uop_ftq_offset [COMMIT_WIDTH],
  input  logic [COMMIT_WIDTH-1:0] rob_commit_uop_ftq_is_last,
  input  logic [FTQ_IDX_WIDTH-1:0] ftq_prf_pc_req_ftq_idx [FTQ_PRF_PC_PORT_NUM],
  input  logic [FTQ_OFFSET_WIDTH-1:0] ftq_prf_pc_req_ftq_offset [FTQ_PRF_PC_PORT_NUM],
  input  logic [FTQ_IDX_WIDTH-1:0] ftq_rob_pc_req_ftq_idx [FTQ_ROB_PC_PORT_NUM],
  input  logic [FTQ_OFFSET_WIDTH-1:0] ftq_rob_pc_req_ftq_offset [FTQ_ROB_PC_PORT_NUM],
  input  logic [FTQ_IDX_WIDTH-1:0] ftq_dis_req_ftq_idx [DECODE_WIDTH],
  input  logic [FTQ_OFFSET_WIDTH-1:0] ftq_dis_req_ftq_offset [DECODE_WIDTH],
  output logic [LSU_MDP_BITS-1:0] ftq_dis_resp_mdp [DECODE_WIDTH],
  output logic [31:0] ftq_dis_resp_pc [DECODE_WIDTH],
  output logic [DECODE_WIDTH-1:0] ftq_dis_resp_is_rvc,
  output logic [FTQ_IDX_WIDTH-1:0] ftq_head_out,
  output logic [FTB_BLK_ID_W-1:0] out_rf_blk,
  output logic [2:0] out_rf_type,
  output logic ftq2front_ready,
  output logic [BACKEND_FETCH_WIDTH-1:0] ftq2front_fire,
  output logic [DECODE_WIDTH-1:0] ibuf2idu_valid,
  output ib_entry_t ibuf2idu_entry [DECODE_WIDTH],
  output logic [XLEN_BITS-1:0] ftq_prf_pc_resp_pc [FTQ_PRF_PC_PORT_NUM],
  output logic [FTQ_PRF_PC_PORT_NUM-1:0] ftq_prf_pc_resp_pred_taken,
  output logic [FTQ_PRF_PC_PORT_NUM-1:0] ftq_prf_pc_resp_is_rvc,
  output logic [XLEN_BITS-1:0] ftq_prf_pc_resp_next_pc [FTQ_PRF_PC_PORT_NUM],
  output logic [XLEN_BITS-1:0] ftq_rob_pc_resp_pc [FTQ_ROB_PC_PORT_NUM],
  output logic [FTQ_ROB_PC_PORT_NUM-1:0] ftq_rob_pc_resp_is_rvc,
  // Single-branch/cycle FTQ train_ptr drain & single-block/cycle arch update (EXP-109)
  output ftq_train_pkt_t ftq_train_pkt,
  output ftq_arch_blk_t  ftq_arch_blk
`ifndef SYNTHESIS
  ,output logic [XLEN_BITS-1:0] ftq_commit_info_resp_pc [COMMIT_WIDTH]
`endif
);

  logic [DECODE_WIDTH-1:0]        idu_fire;
  logic [COMMIT_WIDTH-1:0]        commit_valid;
  logic [COMMIT_WIDTH-1:0]        commit_is_last;
  ib_entry_t                      push_entry [BACKEND_FETCH_WIDTH];
  ib_entry_t                      issue_entry [DECODE_WIDTH];
  logic [DECODE_WIDTH-1:0]        issue_valid;

  logic [XLEN_BITS-1:0]           prf_rd_pc [FTQ_PRF_PC_PORT_NUM];
  logic                           prf_rd_pred_taken [FTQ_PRF_PC_PORT_NUM];
  logic                           prf_rd_is_rvc [FTQ_PRF_PC_PORT_NUM];
  logic [XLEN_BITS-1:0]           prf_rd_next_pc [FTQ_PRF_PC_PORT_NUM];
  logic [XLEN_BITS-1:0]           rob_rd_pc;
  logic                           rob_rd_is_rvc;
  logic [XLEN_BITS-1:0]           tr_pc0, tr_next_pc;
  logic                           tr_carry;
  logic [BACKEND_FETCH_WIDTH-1:0] tr_pred_taken, tr_is_rvc;

  logic                           ready;
  logic                           ready_empty;
  logic [BACKEND_FETCH_WIDTH-1:0] fire;
  logic [LANE_CNT_W-1:0]          lane_rank [BACKEND_FETCH_WIDTH];
  logic [BACKEND_FETCH_WIDTH-1:0] lane_is_last;
  logic [LANE_CNT_W-1:0]          push_cnt;
  logic                           queue_clear;
  logic [IB_COUNT_W-1:0]          ib_count;

  // Unified FTQ-64 pointers & frontend feedback
  logic [FTQ_IDX_WIDTH-1:0]       train_ptr, comm_ptr, comm_ptr_nxt, pd_ptr, s2_ptr, ifu_ptr, bpu_ptr, s0_wr_idx;
  logic [FTQ_SIZE-1:0]            bpu_ptr_oh;
  logic                           ftq_full, ifu_empty, s2_empty, pd_at_s2_m1;
  logic                           train_active, train_force_evict, train_adv;
  logic [1:0]                     ifu_cnt_sat;
  logic [XLEN_BITS-1:0]           ifu_addr, pd_base_pc, pd_out_next_pc;
  logic [8:0]                     ifu_next_pc_lo;
  logic [BACKEND_FETCH_WIDTH-1:0] pd_out_pred_dir;

  // Gate frontend writes against backend flush/mispred (matches FtqIbuf::seq early return)
  // Wave 7.5 W7.5-C: 1-gate raw decode s0_raw_sel[3:0] directly on top-level (s0.wr_en, s0.drop_tail_n) bypasses
  // u_ptr completely; clamping min(drop_tail_n, ifu_cnt_sat) & s0_allow gating happen at t=0 on pure-FF bpu_ptr_oh.
  logic       mispred_eff, s0_allow, s0_wr_eff, s2_wr_eff, sc_patch_eff, s3_valid_eff, pd_fire_eff, trap_trunc_eff;
  logic [3:0] s0_raw_sel;
  assign mispred_eff    = br_redirect_mispred && !rob_bcast_flush && !rob_flush_now;
  assign s0_allow       = !rob_bcast_flush && !mispred_eff;
  assign s0_wr_eff      = fe2ftq_s0.wr_en       && s0_allow;
  assign s0_raw_sel[0]  = fe2ftq_s0.wr_en && !fe2ftq_s0.drop_tail_n[1] && !fe2ftq_s0.drop_tail_n[0];
  assign s0_raw_sel[1]  = fe2ftq_s0.wr_en && !fe2ftq_s0.drop_tail_n[1] &&  fe2ftq_s0.drop_tail_n[0];
  assign s0_raw_sel[2]  = fe2ftq_s0.wr_en &&  fe2ftq_s0.drop_tail_n[1] && !fe2ftq_s0.drop_tail_n[0];
  assign s0_raw_sel[3]  = fe2ftq_s0.wr_en &&  fe2ftq_s0.drop_tail_n[1] &&  fe2ftq_s0.drop_tail_n[0];
  assign s2_wr_eff      = fe2ftq_s2.wr_en       && s0_allow;
  assign sc_patch_eff   = fe2ftq_s2.sc_patch_en && s0_allow;
  assign s3_valid_eff   = fe2ftq_s2.s3_valid    && s0_allow;
  assign pd_fire_eff    = fe2ftq_pd.fire        && s0_allow;
  assign trap_trunc_eff = rob_flush_now && !rob_bcast_flush && rob_commit_valid[0];

  logic unused_s2_base_bpu;
  assign unused_s2_base_bpu = ^{fe2ftq_s2.base_pc, rob_commit_uop_ftq_offset[1]};
  logic [FTQ_OFFSET_WIDTH-1:0] unused_cm_off_hi;
  always_comb begin
    unused_cm_off_hi = '0;
    for (int k = 1; k < COMMIT_WIDTH; k++) unused_cm_off_hi ^= rob_commit_uop_ftq_offset[k];
  end
  logic unused_cm_off_red;
  assign unused_cm_off_red = ^unused_cm_off_hi;

  always_comb begin
    for (int i = 0; i < BACKEND_FETCH_WIDTH; i++) begin
      push_entry[i].inst            = front2ftq_inst[i];
      push_entry[i].page_fault_inst = front2ftq_page_fault_inst[i];
      push_entry[i].pf_inst_hi      = front2ftq_pf_inst_hi[i];
      push_entry[i].ftq_idx         = front2ftq_ftq_idx;
      push_entry[i].ftq_offset      = FTQ_OFFSET_WIDTH'(i);
      push_entry[i].ftq_is_last     = lane_is_last[i];
    end
    for (int i = 0; i < DECODE_WIDTH; i++) idu_fire[i] = idu_consume_fire[i];
    for (int i = 0; i < COMMIT_WIDTH; i++) begin
      commit_valid[i]   = rob_commit_valid[i];
      commit_is_last[i] = rob_commit_uop_ftq_is_last[i];
    end
  end

  logic [31:0] dis_pc [DECODE_WIDTH];
  always_comb begin
    for (int p = 0; p < DECODE_WIDTH; p++) begin
      // dis_is_rvc is unused since EXP-092 single-uop JAL/JALR; tie 0 at top boundary.
      ftq_dis_resp_is_rvc[p] = 1'b0;
      ftq_dis_resp_pc[p]     = dis_pc[p];
    end
  end

  // P1-7: compute clamped S0 one-hot write masks once and share across ftq_pc and ftq_bpu
  logic [FTQ_SIZE-1:0]      oh_bpu_m [4], s0_d_oh [4];
  logic [FTQ_IDX_WIDTH-1:0] bpu_m    [4];
  logic [3:0]               s0_eff_en;
  assign oh_bpu_m[0] = bpu_ptr_oh;
  assign oh_bpu_m[1] = {bpu_ptr_oh[0],   bpu_ptr_oh[FTQ_SIZE-1:1]};
  assign oh_bpu_m[2] = {bpu_ptr_oh[1:0], bpu_ptr_oh[FTQ_SIZE-1:2]};
  assign oh_bpu_m[3] = {bpu_ptr_oh[2:0], bpu_ptr_oh[FTQ_SIZE-1:3]};
  always_comb begin
    bpu_m[0] = bpu_ptr;
    bpu_m[1] = bpu_ptr - FTQ_IDX_WIDTH'(1);
    bpu_m[2] = bpu_ptr - FTQ_IDX_WIDTH'(2);
    bpu_m[3] = bpu_ptr - FTQ_IDX_WIDTH'(3);

    s0_d_oh[0]  = s0_allow ? oh_bpu_m[0] : '0;
    s0_d_oh[1]  = s0_allow ? ((ifu_cnt_sat == 2'd0) ? oh_bpu_m[0] : oh_bpu_m[1]) : '0;
    s0_d_oh[2]  = s0_allow ? ((ifu_cnt_sat == 2'd0) ? oh_bpu_m[0]
                            : ((ifu_cnt_sat == 2'd1) ? oh_bpu_m[1] : oh_bpu_m[2])) : '0;
    s0_d_oh[3]  = s0_allow ? ((ifu_cnt_sat == 2'd0) ? oh_bpu_m[0]
                            : ((ifu_cnt_sat == 2'd1) ? oh_bpu_m[1]
                            : ((ifu_cnt_sat == 2'd2) ? oh_bpu_m[2] : oh_bpu_m[3]))) : '0;

    s0_eff_en[0] = s0_allow && (s0_raw_sel[0] || ((ifu_cnt_sat == 2'd0) && (|s0_raw_sel[3:1])));
    s0_eff_en[1] = s0_allow && (((ifu_cnt_sat == 2'd1) && (|s0_raw_sel[3:1]))
                             || ((ifu_cnt_sat >= 2'd2) && s0_raw_sel[1]));
    s0_eff_en[2] = s0_allow && (((ifu_cnt_sat == 2'd2) && (|s0_raw_sel[3:2]))
                             || ((ifu_cnt_sat == 2'd3) && s0_raw_sel[2]));
    s0_eff_en[3] = s0_allow && (ifu_cnt_sat == 2'd3) && s0_raw_sel[3];
  end
  // wait-table index of a load (memory-dependence prediction): two folded PC fields above the slot offset
  for (genvar p = 0; p < DECODE_WIDTH; p++) begin : g_dis_pc
    assign ftq_dis_resp_mdp[p] = dis_pc[p][SLOT_SHIFT +: LSU_MDP_BITS] ^
                                 dis_pc[p][SLOT_SHIFT + LSU_MDP_BITS +: LSU_MDP_BITS];
  end

  ftq_ibuf_ctrl u_ctrl (
    .clk, .rst_n,
    .front_valid (front2ftq_valid),
    .br_mispred  (br_redirect_mispred),
    .rob_flush   (rob_bcast_flush),
    .ib_count,
    .ready, .ready_empty, .fire,
    .lane_rank, .lane_is_last, .push_cnt, .queue_clear
  );

  ibuf u_ibuf (
    .clk, .rst_n, .clear(queue_clear),
    .idu_fire,
    .push_cnt, .ready_empty,
    .front_valid(front2ftq_valid), .front_ftq_idx(front2ftq_ftq_idx),
    .push_en(fire), .push_rank(lane_rank),
    .push_entry, .count(ib_count), .issue_valid, .issue_entry
  );

  ftq_ptr u_ptr (
    .clk, .rst_n,
    .flush           (rob_bcast_flush),
    .flush_now       (rob_flush_now),
    .recover         (br_redirect_mispred),
    .recover_idx     (br_redirect_ftq_idx),
    .s0_wr_en        (fe2ftq_s0.wr_en),
    .s0_drop_tail_n  (fe2ftq_s0.drop_tail_n),
    .s0_ifu_pop      (fe2ftq_s0.ifu_pop),
    .s2_wr_en        (fe2ftq_s2.wr_en),
    .pd_fire         (fe2ftq_pd.fire),
    .pd_flush        (fe2ftq_pd.flush),
    .pd_empty_blk    (fe2ftq_pd.empty_blk),
    .commit_valid, .commit_is_last,
    .commit_ftq_idx  (rob_commit_uop_ftq_idx),
    .commit_trap_off (rob_commit_uop_ftq_offset[0]),
    .train_adv,
    .train_ptr, .comm_ptr, .comm_ptr_nxt, .pd_ptr, .s2_ptr, .ifu_ptr,
    .bpu_ptr,
    .s0_wr_idx,
    .bpu_ptr_oh,
    .ftq_full, .ifu_empty, .ifu_cnt_sat, .s2_empty, .pd_at_s2_m1,
    .train_active, .train_force_evict
  );

  ftq_pc u_pc (
    .clk, .rst_n,
    .flush          (rob_bcast_flush),
    .recover        (mispred_eff),
    .recover_idx    (br_redirect_ftq_idx),
    .s0_wr_en       (s0_wr_eff),
    .s0_idx         (s0_wr_idx),
    .s0_d_oh, .bpu_m, .s0_eff_en, .s0_allow, .s0_raw_sel,
    .s0_addr        (fe2ftq_s0.addr),
    .s2_wr_en       (s2_wr_eff),
    .sc_patch_en    (sc_patch_eff),
    .s2_idx         (s2_ptr),
    .s2_pred_dir    (fe2ftq_s2.pred_dir),
    .s2_next_pc     (fe2ftq_s2.next_pc),
    .pd_fire        (pd_fire_eff),
    .pd_flush       (fe2ftq_pd.flush),
    .pd_idx         (pd_ptr),
    .pd_carry       (fe2ftq_pd.carry),
    .pd_pc0         (fe2ftq_pd.pc0),
    .pd_pred_dir    (fe2ftq_pd.pred_dir),
    .pd_is_rvc      (fe2ftq_pd.is_rvc),
    .pd_next_pc     (fe2ftq_pd.next_pc),
    .mispred_en     (mispred_eff),
    .mispred_idx    (br_redirect_ftq_idx),
    .mispred_target (br_redirect_pc),
    .ifu_pop        (fe2ftq_s0.ifu_pop),
    .ifu_ptr, .ifu_addr, .ifu_next_pc_lo,
    .pd_base_pc, .pd_out_pred_dir, .pd_out_next_pc,
    .ftq_head       (comm_ptr),
    .comm_ptr_nxt   (comm_ptr_nxt),
    .prf_idx(ftq_prf_pc_req_ftq_idx), .prf_off(ftq_prf_pc_req_ftq_offset),
    .prf_pc(prf_rd_pc), .prf_pred_taken(prf_rd_pred_taken), .prf_is_rvc(prf_rd_is_rvc), .prf_next_pc(prf_rd_next_pc),
    .rob_idx(ftq_rob_pc_req_ftq_idx[0]), .rob_off(ftq_rob_pc_req_ftq_offset[0]),
    .rob_pc(rob_rd_pc), .rob_is_rvc(rob_rd_is_rvc),
    .train_idx      (train_ptr),
    .train_pc0      (tr_pc0),
    .train_carry    (tr_carry),
    .train_pred_taken(tr_pred_taken),
    .train_is_rvc   (tr_is_rvc),
    .train_next_pc  (tr_next_pc),
`ifndef SYNTHESIS
    .cm_idx(rob_commit_uop_ftq_idx), .cm_off(rob_commit_uop_ftq_offset),
    .cm_pc(ftq_commit_info_resp_pc),
`endif
    .dis_idx(ftq_dis_req_ftq_idx), .dis_off(ftq_dis_req_ftq_offset),
    .dis_pc(dis_pc)
  );

  ftq_bpu u_bpu (
    .clk,
    .s0_d_oh, .bpu_m, .s0_eff_en, .s0_raw_sel,
    .s2_wr_en        (s2_wr_eff),
    .s2_idx          (s2_ptr),
    .s2_blk_id       (fe2ftq_s2.blk_id),
    .s3_valid        (s3_valid_eff),
    .s3_can_skip_mask(fe2ftq_s2.s3_can_skip_mask),
    .pd_fire         (pd_fire_eff),
    .pd_flush        (fe2ftq_pd.flush),
    .pd_idx          (pd_ptr),
    .pd_kind         (fe2ftq_pd.slot_kind),
    .pd_br_mask      (fe2ftq_pd.br_mask),
    .pd_end_off      (fe2ftq_pd.end_off),
    .pd_end_taken    (fe2ftq_pd.end_taken),
    .mispred_en      (mispred_eff),
    .mispred_idx     (br_redirect_ftq_idx),
    .mispred_off     (br_redirect_ftq_offset),
    .mispred_taken   (br_redirect_taken),
    .trap_trunc_en   (trap_trunc_eff),
    .trap_idx        (rob_commit_uop_ftq_idx[0]),
    .trap_off        (rob_commit_uop_ftq_offset[0]),
    .rd_idx          (br_redirect_ftq_idx),
    .rd_offset       (br_redirect_ftq_offset),
    .rd_blk          (out_rf_blk),
    .rd_type         (out_rf_type),
    .train_active,
    .train_force_evict,
    .train_idx       (train_ptr),
    .train_pc0       (tr_pc0),
    .train_carry     (tr_carry),
    .train_pred_taken(tr_pred_taken),
    .train_is_rvc    (tr_is_rvc),
    .train_next_pc   (tr_next_pc),
    .train_adv,
    .train_pkt       (ftq_train_pkt),
    .arch_blk        (ftq_arch_blk)
  );

  // ---- registered frontend feedback bundle ----
  always_comb begin
    ftq2fe.ftq_full        = ftq_full;
    ftq2fe.ifu_empty       = ifu_empty;
    ftq2fe.ifu_cnt_sat     = ifu_cnt_sat;
    ftq2fe.s2_empty        = s2_empty;
    ftq2fe.pd_at_s2_m1     = pd_at_s2_m1;
    ftq2fe.ifu_addr        = ifu_addr;
    ftq2fe.ifu_next_pc_lo  = ifu_next_pc_lo;
    ftq2fe.s2_idx          = s2_ptr;
    ftq2fe.pd_idx          = pd_ptr;
    ftq2fe.pd_base_pc      = pd_base_pc;
    ftq2fe.pd_pred_dir     = pd_out_pred_dir;
    ftq2fe.pd_next_pc      = pd_out_next_pc;
  end

  // ---- outputs ----
  assign ftq_head_out    = comm_ptr;
  assign ftq2front_ready = ready;
  always_comb begin
    for (int i = 0; i < BACKEND_FETCH_WIDTH; i++) ftq2front_fire[i] = fire[i];
    for (int i = 0; i < DECODE_WIDTH; i++) begin
      ibuf2idu_valid[i] = issue_valid[i];
      ibuf2idu_entry[i] = issue_entry[i];
    end
    for (int p = 0; p < FTQ_PRF_PC_PORT_NUM; p++) begin
      ftq_prf_pc_resp_pc[p]         = prf_rd_pc[p];
      ftq_prf_pc_resp_pred_taken[p] = prf_rd_pred_taken[p];
      ftq_prf_pc_resp_is_rvc[p]     = prf_rd_is_rvc[p];
      ftq_prf_pc_resp_next_pc[p]    = prf_rd_next_pc[p];
    end
    for (int p = 0; p < FTQ_ROB_PC_PORT_NUM; p++) begin
      ftq_rob_pc_resp_pc[p]     = rob_rd_pc;
      ftq_rob_pc_resp_is_rvc[p] = rob_rd_is_rvc;
    end
  end

`ifndef SYNTHESIS
  // Wave 1-C S6.1: ROB head PC port always queries comm_ptr (ftq_head) whenever ROB head is active/committing
  // (allow tied-0 ftq_rob_pc_req_ftq_idx in standalone unit tests that do not drive the ROB PC read port).
  assert property (@(posedge clk) disable iff (!rst_n)
    (rob_commit_valid[0] || rob_flush_now) |->
      ((rob_commit_uop_ftq_idx[0] === comm_ptr) &&
       ((ftq_rob_pc_req_ftq_idx[0] === comm_ptr) || (ftq_rob_pc_req_ftq_idx[0] === '0))));
`endif

endmodule

`default_nettype wire
