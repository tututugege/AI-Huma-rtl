// Ref: back-end/Dispatch.cpp  class Dispatch (comb_begin/alloc/wake/ref_dispatch/fire/pipeline/seq)
`default_nettype none

// Dispatch core, structured by hardware function (see docs/modules/ref_dispatch.md):
//   inst_stage -> lsu_alloc -> wake_match/src_busy -> decompose -> iq_alloc -> fire_ctl -> iq_req/lsu_req
//   busy_table (state) feeds src_busy and is updated by fire_ctl + wakeups.
module ref_dispatch_core
  import ttg_cfg_pkg::*;
  import ref_dis_pkg::*;
(
  input  logic                          clk,
  input  logic                          rst_n,
  // rename
  input  logic [NUM_SLOTS-1:0] ren_valid,
  input  dis_inst_t                     ren_inst  [NUM_SLOTS],
  output logic                          dis2ren_ready,
  // rob
  input  logic                          rob_ready,
  input  logic                          rob_empty,
  input  logic                          rob_stall,
  input  logic [ROB_IDX_WIDTH-1:0]      rob_enq_idx,    // ROB tail entry (the first dispatched instruction goes here)
  input  logic [ROB_IDX_WIDTH:0]        rob_free,       // free ROB entries
  input  logic                          rob_enq_flag,
  output logic [NUM_SLOTS-1:0] dis_fire,
  output logic [NUM_SLOTS-1:0] slot_valid,  // PMU: the ref_dispatch stage register holds an instruction in this slot
  output dis_inst_t                     rob_inst  [NUM_SLOTS],
  output dis_res_t                      rob_res   [NUM_SLOTS],
  output logic [CPLT_MASK_W-1:0]        rob_expect_mask [NUM_SLOTS],
  // issue queues
  input  logic [IQ_READY_NUM_WIDTH-1:0]            ready_num [IQ_NUM],
  output logic [IQ_NUM*IQ_PORTS-1:0]               req_valid,
  output logic [IQ_NUM*IQ_PORTS*DIS_ISS_UOP_W-1:0] req_uop,
  // lsu
  input  logic [STQ_IDX_WIDTH-1:0]      stq_tail,
  input  logic                          stq_tail_flag,
  input  logic [STQ_FREE_W-1:0]         stq_free,
  input  logic [LDQ_FREE_W-1:0]         ldq_free,
  input  logic [LDQ_IDX_WIDTH-1:0]      ldq_alloc_idx   [LDQ_PORTS],
  output logic [STQ_PORTS-1:0] st_req,
  output logic [2:0]                    st_func3    [STQ_PORTS],
  output logic [ROB_IDX_WIDTH-1:0]      st_rob_idx  [STQ_PORTS],
  output logic [STQ_PORTS-1:0] st_rob_flag,
  output logic [STQ_PORTS-1:0] st_stq_flag,
  output logic [LSU_MDP_BITS-1:0]       st_mdp      [STQ_PORTS],
  output logic [LDQ_PORTS-1:0] ld_req,
  output logic [LDQ_IDX_WIDTH-1:0]      ld_idx      [LDQ_PORTS],
  output logic [ROB_IDX_WIDTH-1:0]      ld_rob_idx  [LDQ_PORTS],
  output logic [LDQ_PORTS-1:0] ld_rob_flag,
  output logic [LSU_MDP_BITS-1:0]       ld_mdp      [LDQ_PORTS],
  output logic [31:0]                   ld_pc       [LDQ_PORTS],
  // wakeups (prf_awake ports first, then iss_awake ports) and branch / flush broadcasts
  input  logic [TAG_NUM-1:0] cancel_v,
  input  logic [NUM_WAKE-1:0] wake_valid,
  input  logic [PRF_IDX_WIDTH-1:0]      wake_preg  [NUM_WAKE],
  input  logic                          rob_flush,
  input  logic                          dec_mispred
);

  // ---- register stage and static classification ----
  logic [NUM_SLOTS-1:0] inst_valid;
  dis_inst_t  inst_q     [NUM_SLOTS];
  dis_inst_t  alloc_inst [NUM_SLOTS];
  dis_class_t cls        [NUM_SLOTS];
  logic [NUM_SLOTS-1:0] is_load;
  logic [NUM_SLOTS-1:0] is_store;
  logic [NUM_SLOTS-1:0] is_csr_like;
  logic [NUM_SLOTS-1:0] is_amo;
  logic [NUM_SLOTS-1:0] is_wfi;

  always_comb begin
    for (int i = 0; i < NUM_SLOTS; i++) begin
      alloc_inst[i]  = inst_q[i];
      cls[i]         = dis_classify(inst_q[i].itype, inst_q[i].func7[6:2], inst_q[i].fp_cls);
      is_load[i]     = cls[i].is_load;
      is_store[i]    = cls[i].is_store;
      is_csr_like[i] = dis_is_csr_like(inst_q[i].itype);
      is_amo[i]      = cls[i].is_amo;
      is_wfi[i]      = (inst_q[i].itype == INST_WFI);
    end
  end

  // ---- comb_alloc: ROB slot + LSU entries ----
  logic [STQ_IDX_WIDTH-1:0] stq_idx [NUM_SLOTS];
  logic [NUM_SLOTS-1:0] stq_flag;
  logic [LDQ_IDX_WIDTH-1:0] ldq_idx [NUM_SLOTS];
  logic [STQ_PORTS-1:0]     st_port_sel [NUM_SLOTS];
  logic [LDQ_PORTS-1:0]     ld_port_sel [NUM_SLOTS];
  dis_res_t                 res [NUM_SLOTS];
  logic [NUM_SLOTS-1:0] lsu_ok;   // load/store got its LSU entry

  ref_dispatch_lsu_alloc u_lsu_alloc (
    .inst_valid(inst_valid), .is_load(is_load), .is_store(is_store), .stq_tail(stq_tail),
    .stq_tail_flag(stq_tail_flag), .stq_free(stq_free), .ldq_free(ldq_free),
    .ldq_alloc_idx(ldq_alloc_idx), .lsu_ok(lsu_ok),
    .stq_idx(stq_idx), .stq_flag(stq_flag), .ldq_idx(ldq_idx),
    .st_port_sel(st_port_sel), .ld_port_sel(ld_port_sel));

  // Ref: Dispatch::comb_alloc make_rob_idx(enq_idx, i): the ROB tail + rank of
  // the lane among the valid lanes (the lanes that fire are the first valid ones), the flag flips past the ring end
  always_comb begin
    int unsigned rank;
    logic [ROB_IDX_WIDTH:0] pos;
    rank = 0;
    for (int i = 0; i < NUM_SLOTS; i++) begin
      pos = {1'b0, rob_enq_idx} + (ROB_IDX_WIDTH+1)'(rank);
      res[i].rob_idx  = pos[ROB_IDX_WIDTH-1:0];
      res[i].rob_flag = rob_enq_flag ^ pos[ROB_IDX_WIDTH];
      rank = rank + (inst_valid[i] ? 1 : 0);
      res[i].stq_idx  = stq_idx[i];
      res[i].stq_flag = stq_flag[i];
      res[i].ldq_idx  = ldq_idx[i];
    end
  end

  // ---- comb_wake: source busy bits ----
  logic [TAG_NUM-1:0]      busy_table;
  logic [NUM_SLOTS-1:0] busy1;
  logic [NUM_SLOTS-1:0] busy2;
  logic [NUM_SLOTS-1:0] busy3;

  ref_dispatch_src_busy u_src_busy (
    .busy_table(busy_table | cancel_v), .inst(alloc_inst), .inst_valid(inst_valid),
    .busy1(busy1), .busy2(busy2), .busy3(busy3));

  // ---- comb_dispatch: uop split and IQ port allocation ----
  logic                    br_tog_q, br_tog_d;          // 1-FF alternating cluster toggle (BR vs steerable INT)
  logic [NUM_SLOTS-1:0]    lane_is_br;
  logic [NUM_SLOTS-1:0]    lane_is_int_steer;
  logic [NUM_SLOTS-1:0]    br_par;
  logic [NUM_SLOTS-1:0]    int_par;
  logic [K_NUM-1:0]                         lane_has_all [NUM_SLOTS];
  dis_iss_uop_t                             lane_uop_all [NUM_SLOTS * K_NUM];
  logic [IQ_NUM-1:0]                        has_iq [NUM_SLOTS];          // the lane has a uop for queue q
  logic [NUM_SLOTS*IQ_NUM*DIS_ISS_UOP_W-1:0] uop_iq;                     // flattened [NUM_SLOTS][IQ_NUM]
  dis_iss_uop_t                             uop_mem2 [NUM_SLOTS];        // second memory-queue uop (AMO STA)
  // memory-queue uops of the lane: the load and / or the store address
  logic [1:0]                               cnt_mem [NUM_SLOTS];
  logic [CPLT_MASK_W-1:0]                   expect_mask [NUM_SLOTS];
  logic [NUM_SLOTS*IQ_NUM*IQ_POS_W-1:0]     used_pos;
  logic [NUM_SLOTS-1:0]                     fit;

  for (genvar i = 0; i < NUM_SLOTS; i++) begin : g_decompose
    dis_iss_uop_t base_uop;
    dis_iss_uop_t uop_k_loc [K_NUM];
    // Ref: Dispatch::make_dis_iss_uop
    always_comb begin
      base_uop = '{dest_preg: alloc_inst[i].dest_preg, src1_preg: alloc_inst[i].src1_preg,
                   src2_preg: alloc_inst[i].src2_preg, src3_preg: alloc_inst[i].src3_preg,
                   ftq_idx: alloc_inst[i].ftq_idx,
                   ftq_offset: alloc_inst[i].ftq_offset, is_atomic: alloc_inst[i].is_atomic,
                   dest_en: alloc_inst[i].dest_en, src1_en: alloc_inst[i].src1_en,
                   src2_en: alloc_inst[i].src2_en, src3_en: alloc_inst[i].src3_en,
                   src1_busy: busy1[i], src2_busy: busy2[i], src3_busy: busy3[i],
                   dest_fp: alloc_inst[i].dest_fp, src1_fp: alloc_inst[i].src1_fp, src2_fp: alloc_inst[i].src2_fp,
                   src1_is_pc: alloc_inst[i].src1_is_pc, src2_is_imm: alloc_inst[i].src2_is_imm,
                   is_word: alloc_inst[i].is_word,
                   func3: alloc_inst[i].func3, func7: alloc_inst[i].func7, imm: alloc_inst[i].imm,
                   csr_idx: alloc_inst[i].csr_idx, rob_idx: res[i].rob_idx, stq_idx: res[i].stq_idx,
                   stq_flag: res[i].stq_flag, ldq_idx: res[i].ldq_idx, rob_flag: res[i].rob_flag,
                   op: UOP_ADD};
    end
    ref_dispatch_decompose u_decompose (
      .base(base_uop), .itype(alloc_inst[i].itype), .cls(cls[i]), .fp_cls(alloc_inst[i].fp_cls),
      .me_elim(alloc_inst[i].me_elim),
      .has_k(lane_has_all[i]), .uop_k(uop_k_loc), .expect_mask(expect_mask[i]));
    for (genvar k = 0; k < K_NUM; k++) begin : g_uk
      assign lane_uop_all[i * K_NUM + k] = uop_k_loc[k];
    end
    always_comb begin
      lane_is_br[i]        = inst_valid[i] && lane_has_all[i][K_BR];
      lane_is_int_steer[i] = inst_valid[i] && lane_has_all[i][K_INT] &&
                             (uop_k_loc[K_INT].op != UOP_CSR) &&
                             (uop_k_loc[K_INT].op != UOP_DIV) &&
                             (uop_k_loc[K_INT].op != UOP_I2F);
    end
  end

  // Parallel XOR prefix parities for balanced alternating steering of K_BR and steerable K_INT across IQ_INT / IQ_INT1.
  assign br_par[0]  = 1'b0;
  assign int_par[0] = 1'b0;
  for (genvar i = 1; i < NUM_SLOTS; i++) begin : g_par
    assign br_par[i]  = ^(lane_is_br[i-1:0]);
    assign int_par[i] = ^(lane_is_int_steer[i-1:0]);
  end
  always_comb begin
    for (int i = 0; i < NUM_SLOTS; i++) begin
      logic br_to_int1, int_to_int1;
      dis_iss_uop_t u_int, u_br, u_ld, u_sta, u_std, u_fp;
      u_int = lane_uop_all[i * K_NUM + K_INT];
      u_br  = lane_uop_all[i * K_NUM + K_BR];
      u_ld  = lane_uop_all[i * K_NUM + K_LD];
      u_sta = lane_uop_all[i * K_NUM + K_STA];
      u_std = lane_uop_all[i * K_NUM + K_STD];
      u_fp  = lane_uop_all[i * K_NUM + K_FP];
      br_to_int1 = br_tog_q ^ br_par[i];
      if (u_int.op == UOP_CSR || u_int.op == UOP_DIV)
        int_to_int1 = 1'b0;
      else if (u_int.op == UOP_I2F)
        int_to_int1 = 1'b1;
      else
        int_to_int1 = (~br_tog_q) ^ int_par[i];
      has_iq[i] = '0;
      has_iq[i][IQ_INT]  = (lane_has_all[i][K_INT] && !int_to_int1) || (lane_has_all[i][K_BR] && !br_to_int1);
      has_iq[i][IQ_INT1] = (lane_has_all[i][K_INT] &&  int_to_int1) || (lane_has_all[i][K_BR] &&  br_to_int1);
      has_iq[i][IQ_MEM]  = lane_has_all[i][K_LD] || lane_has_all[i][K_STA];
      has_iq[i][IQ_STD]  = lane_has_all[i][K_STD];
      has_iq[i][IQ_FP]   = lane_has_all[i][K_FP];
      uop_iq[(i * IQ_NUM + IQ_INT)  * DIS_ISS_UOP_W +: DIS_ISS_UOP_W] = lane_has_all[i][K_BR] ? u_br : u_int;
      uop_iq[(i * IQ_NUM + IQ_INT1) * DIS_ISS_UOP_W +: DIS_ISS_UOP_W] = lane_has_all[i][K_BR] ? u_br : u_int;
      uop_iq[(i * IQ_NUM + IQ_MEM)  * DIS_ISS_UOP_W +: DIS_ISS_UOP_W] = lane_has_all[i][K_LD] ? u_ld : u_sta;
      uop_iq[(i * IQ_NUM + IQ_STD)  * DIS_ISS_UOP_W +: DIS_ISS_UOP_W] = u_std;
      uop_iq[(i * IQ_NUM + IQ_FP)   * DIS_ISS_UOP_W +: DIS_ISS_UOP_W] = u_fp;
      uop_mem2[i]        = u_sta;
      cnt_mem[i]         = 2'(lane_has_all[i][K_LD]) + 2'(lane_has_all[i][K_STA]);
    end
  end

  assign br_tog_d = br_tog_q ^ ((^(dis_fire & lane_is_br)) | (^(dis_fire & lane_is_int_steer)));
  always_ff @(posedge clk) begin
    if (!rst_n) br_tog_q <= 1'b0;
    else        br_tog_q <= br_tog_d;
  end

  // uops a lane sends to each queue: the memory queue takes the load and the store address (an AMO sends two)
  logic [NUM_SLOTS*IQ_NUM*2-1:0] cnt_iq;
  always_comb begin
    for (int i = 0; i < NUM_SLOTS; i++) begin
      for (int q = 0; q < IQ_NUM; q++) cnt_iq[(i * IQ_NUM + q) * 2 +: 2] = 2'(has_iq[i][q]);
      cnt_iq[(i * IQ_NUM + IQ_MEM) * 2 +: 2] = cnt_mem[i];
    end
  end

  ref_dispatch_iq_alloc u_iq_alloc (
    .inst_valid(inst_valid), .cnt_iq(cnt_iq), .ready_num(ready_num),
    .used_pos(used_pos), .fit(fit));

  // ---- comb_fire ----
  ref_dispatch_fire_ctl u_fire_ctl (
    .inst_valid(inst_valid), .lsu_ok(lsu_ok), .fit(fit), .is_csr_like(is_csr_like),
    .is_amo(is_amo), .is_wfi(is_wfi), .rob_ready(rob_ready), .rob_free(rob_free), .rob_empty(rob_empty),
    .rob_stall(rob_stall), .rob_flush(rob_flush), .dec_mispred(dec_mispred),
    .dis_fire(dis_fire), .dis2ren_ready(dis2ren_ready));

  ref_dispatch_iq_req u_iq_req (
    .inst_valid(inst_valid), .fire(dis_fire), .cnt_iq(cnt_iq), .used_pos(used_pos),
    .uop_iq(uop_iq), .uop_mem2(uop_mem2), .req_valid(req_valid), .req_uop(req_uop));

  logic [LSU_MDP_BITS-1:0] inst_mdp [NUM_SLOTS];
  logic [31:0]             inst_pc  [NUM_SLOTS];
  always_comb begin
    for (int i = 0; i < NUM_SLOTS; i++) begin inst_mdp[i] = inst_q[i].mdp; inst_pc[i] = inst_q[i].pc; end
  end
  ref_dispatch_lsu_req u_lsu_req (
    .fire(dis_fire), .st_port_sel(st_port_sel), .ld_port_sel(ld_port_sel), .inst(alloc_inst), .res(res), .mdp(inst_mdp),
        .pc(inst_pc),
    .st_req(st_req), .st_func3(st_func3), .st_rob_idx(st_rob_idx),
    .st_rob_flag(st_rob_flag), .st_stq_flag(st_stq_flag), .st_mdp(st_mdp), .ld_req(ld_req), .ld_idx(ld_idx),
    .ld_rob_idx(ld_rob_idx), .ld_rob_flag(ld_rob_flag), .ld_mdp(ld_mdp), .ld_pc(ld_pc));

  logic [NUM_SLOTS-1:0] busy_set_valid;
  logic [PRF_IDX_WIDTH-1:0] busy_set_preg  [NUM_SLOTS];
  always_comb begin
    for (int i = 0; i < NUM_SLOTS; i++) begin
      // an eliminated move owns no register: its destination is its source's
      busy_set_valid[i] = dis_fire[i] && inst_q[i].dest_en && !inst_q[i].me_elim;
      busy_set_preg[i]  = inst_q[i].dest_preg;
    end
  end

  ref_dispatch_busy_table u_busy_table (
    .clk(clk), .rst_n(rst_n), .cancel_v(cancel_v), .wake_valid(wake_valid), .wake_preg(wake_preg),
    .set_valid(busy_set_valid), .set_preg(busy_set_preg), .busy_q(busy_table));

  // ---- outputs towards the ROB (consumed only for lanes that fire) ----
  always_comb begin
    for (int i = 0; i < NUM_SLOTS; i++) begin
      rob_inst[i] = alloc_inst[i];
      rob_res[i]  = res[i];
      rob_expect_mask[i] = expect_mask[i];
    end
  end

  // ---- comb_pipeline / seq ----
  assign slot_valid = inst_valid;

  ref_dispatch_inst_stage u_inst_stage (
    .clk(clk), .rst_n(rst_n), .kill(rob_flush || dec_mispred), .ready(dis2ren_ready),
    .ren_valid(ren_valid), .ren_inst(ren_inst), .fire(dis_fire),
    .valid_q(inst_valid), .inst_q(inst_q));

endmodule

`default_nettype wire
