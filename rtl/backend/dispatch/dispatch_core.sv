// Ref: back-end/Dispatch.cpp  class Dispatch (comb_begin/alloc/wake/dispatch/fire/pipeline/seq)
`default_nettype none

// Dispatch core, structured by hardware function (see docs/modules/dispatch.md):
//   disbuf (16-entry ring, pure FF dis2ren_ready, pre-decoded dis_dec_t) -> lsu_alloc (exports ld_rank/st_rank)
//   -> src_busy (INT/FP split) -> decompose -> O(1) LD0/LD1 steering -> iq_alloc (7 physical IQs)
//   -> fire_ctl -> iq_req (28 active ports, zero dead ports) / lsu_req (4 ST / 6 LD)
//   busy_table (INT/FP split state) feeds src_busy and is updated by fire_ctl + wakeups.
module dispatch_core
  import ttg_cfg_pkg::*;
  import dis_pkg::*;
(
  input  logic                          clk,
  input  logic                          rst_n,
  // rename
  input  logic [NUM_SLOTS-1:0]          ren_valid,
  input  dis_inst_t                     ren_inst  [NUM_SLOTS],
  output logic                          dis2ren_ready,
  // rob
  input  logic                          rob_ready,
  input  logic                          rob_empty,
  input  logic                          rob_stall,
  input  logic [ROB_IDX_WIDTH-1:0]      rob_enq_idx,    // ROB tail entry (the first dispatched instruction goes here)
  /* verilator lint_off UNUSEDSIGNAL */  // OPT-D4: SVA-checked; RenLog ensures $countones(inst_valid)<=rob_free
  input  logic [ROB_IDX_WIDTH:0]        rob_free,
  /* verilator lint_on UNUSEDSIGNAL */
  input  logic                          rob_enq_flag,
  output logic [NUM_SLOTS-1:0]          dis_fire,
  output logic [NUM_SLOTS-1:0]          slot_valid,     // PMU: dispatch stage holds an instruction in this slot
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
  input  logic [LDQ_IDX_WIDTH-1:0]      ldq_alloc_idx   [LDQ_ACTIVE],
  output logic [STQ_PORTS-1:0]          st_req,
  output logic [ROB_IDX_WIDTH-1:0]      st_rob_idx  [STQ_PORTS],
  output logic [STQ_PORTS-1:0]          st_rob_flag,
  output logic [LSU_MDP_BITS-1:0]       st_mdp      [STQ_PORTS],
  output logic                          st_amo_rmw,
  output logic [4:0]                    st_amo_op,
  output logic [LDQ_PORTS-1:0]          ld_req,
  output logic [LDQ_IDX_WIDTH-1:0]      ld_idx      [LDQ_PORTS],
  output logic [ROB_IDX_WIDTH-1:0]      ld_rob_idx  [LDQ_PORTS],
  output logic [LDQ_PORTS-1:0]          ld_rob_flag,
  output logic [LSU_MDP_BITS-1:0]       ld_mdp      [LDQ_PORTS],
  output logic [31:0]                   ld_pc       [LDQ_PORTS],
  // domain-split wakeups and cancels, plus branch / flush broadcasts
  input  logic [PRF_NUM-1:0]            cancel_int,
  input  logic [FPRF_NUM-1:0]           cancel_fp,
  input  logic [NUM_WAKE-1:0]           wk_int_valid,
  input  logic [INT_IDX_W-1:0]          wk_int_preg [NUM_WAKE],
  input  logic [NUM_WAKE_FP-1:0]        wk_fp_valid,
  input  logic [FP_IDX_W-1:0]           wk_fp_preg  [NUM_WAKE_FP],
  input  logic                          rob_flush,
  input  logic                          dec_mispred
);

  // ---- register stage (16-entry ring DisBuf) and registered static classification ----
  localparam int DB_CNT_W = $clog2(DISBUF_SIZE + 1);
  logic [NUM_SLOTS-1:0] inst_valid;
  dis_inst_t            inst_q      [NUM_SLOTS];
  /* verilator lint_off UNUSEDSIGNAL */  // used by SVA RenLog conservation check
  logic [DB_CNT_W-1:0]  disbuf_cnt_q;
  /* verilator lint_on UNUSEDSIGNAL */
  logic [NUM_SLOTS-1:0] is_load;
  logic [NUM_SLOTS-1:0] is_store;
  logic [NUM_SLOTS-1:0] is_csr_like;
  logic [NUM_SLOTS-1:0] is_amo;
  logic [NUM_SLOTS-1:0] is_wfi;

  always_comb begin
    for (int i = 0; i < NUM_SLOTS; i++) begin
      is_load[i]     = inst_q[i].dec.cls.is_load;
      is_store[i]    = inst_q[i].dec.cls.is_store;
      is_csr_like[i] = inst_q[i].dec.is_csr_like;
      is_amo[i]      = inst_q[i].dec.cls.is_amo;
      is_wfi[i]      = inst_q[i].dec.is_wfi;
    end
  end

  // ---- comb_alloc: ROB slot + LSU entries ----
  logic [STQ_IDX_WIDTH-1:0]         stq_idx [NUM_SLOTS];
  logic [NUM_SLOTS-1:0]             stq_flag;
  logic [LDQ_IDX_WIDTH-1:0]         ldq_idx [NUM_SLOTS];
  logic [STQ_ACTIVE*NUM_SLOTS-1:0]  st_owner_raw;
  logic [LDQ_ACTIVE*NUM_SLOTS-1:0]  ld_owner_raw;
  logic [NUM_SLOTS-1:0]             ld_rank_oh [NUM_SLOTS];
  dis_res_t                         res [NUM_SLOTS];
  logic [NUM_SLOTS-1:0]             ld_pfx_ok;
  logic [NUM_SLOTS-1:0]             st_pfx_ok;
  logic [IQ_LD_READY_NUM_WIDTH-1:0] rdy_ld0, rdy_ld1;

  assign rdy_ld0 = ready_num[IQ_LD0][IQ_LD_READY_NUM_WIDTH-1:0];
  assign rdy_ld1 = ready_num[IQ_LD1][IQ_LD_READY_NUM_WIDTH-1:0];

  // Left-aligned head window invariant: for any valid lane i, lanes 0..i-1 are guaranteed valid.
  // Passing ALL_VALID to prefix allocators and parity generators keeps valid_q strictly off the
  // monotone threshold -> dis_fire cone (dispatch_fire_ctl and dis_fire still mask every output).
  localparam logic [NUM_SLOTS-1:0] ALL_VALID = '1;

  dispatch_lsu_alloc u_lsu_alloc (
    .inst_valid(ALL_VALID), .is_load(is_load), .is_store(is_store), .stq_tail(stq_tail),
    .stq_tail_flag(stq_tail_flag), .stq_free(stq_free), .ldq_free(ldq_free),
    .ldq_alloc_idx(ldq_alloc_idx),
    .rdy_ld0(rdy_ld0), .rdy_ld1(rdy_ld1),
    .rdy_sta(ready_num[IQ_STA]), .rdy_std(ready_num[IQ_STD]),
    .ld_pfx_ok(ld_pfx_ok), .st_pfx_ok(st_pfx_ok),
    .stq_idx(stq_idx), .stq_flag(stq_flag), .ldq_idx(ldq_idx),
    .st_owner_raw(st_owner_raw), .ld_owner_raw(ld_owner_raw),
    .ld_rank_oh(ld_rank_oh));

  // Ref: Dispatch::comb_alloc make_rob_idx(enq_idx, i): DisBuf head window is hole-free left-aligned,
  // so valid lane i always has rank == constant i (eliminates 7 rob_rank ttg_popcount instances).
  always_comb begin
    for (int i = 0; i < NUM_SLOTS; i++) begin
      logic [ROB_IDX_WIDTH:0] pos;
      pos             = {rob_enq_flag, rob_enq_idx} + (ROB_IDX_WIDTH+1)'(i);
      res[i].rob_idx  = pos[ROB_IDX_WIDTH-1:0];
      res[i].rob_flag = pos[ROB_IDX_WIDTH];
      res[i].stq_idx  = stq_idx[i];
      res[i].stq_flag = stq_flag[i];
      res[i].ldq_idx  = ldq_idx[i];
    end
  end

  // ---- comb_wake: domain-split source busy bits (OPT-D3b) ----
  logic [PRF_NUM-1:0]   busy_int_q;
  logic [FPRF_NUM-1:0]  busy_fp_q;
  logic [NUM_SLOTS-1:0] busy1;
  logic [NUM_SLOTS-1:0] busy2;
  logic [NUM_SLOTS-1:0] busy3;

  // Decouple same-cycle cancel_int/cancel_fp from dispatch_src_busy (u_busy_table still absorbs them on clk;
  // isu_iq folds same-cycle LSU/ALU cancels directly at enqueue for strict 0-cycle equivalence).
  dispatch_src_busy u_src_busy (
    .busy_int(busy_int_q), .busy_fp(busy_fp_q),
    .inst(inst_q), .inst_valid(inst_valid),
    .busy1(busy1), .busy2(busy2), .busy3(busy3));

  // ---- comb_dispatch: uop split and IQ port allocation ----
  logic                                     br_tog_q, br_tog_d;
  logic                                     ld_tog_q, ld_tog_d;
  logic [NUM_SLOTS-1:0]                     lane_is_br;
  logic [NUM_SLOTS-1:0]                     lane_is_int_steer;
  logic [NUM_SLOTS-1:0]                     br_par;
  logic [NUM_SLOTS-1:0]                     int_par;
  logic [IQ_LD_READY_NUM_WIDTH-1:0]         ld_gap;
  logic                                     ld1_more, ld0_more;
  logic [IQ_POS_W-1:0]                      ld_gap_c;
  logic [NUM_SLOTS-1:0]                     bank_of_rk;
  logic [IQ_POS_W-1:0]                      sub_of_rk    [NUM_SLOTS];
  logic [NUM_SLOTS-1:0]                     ld0_s_rk_oh  [IQ_PORTS];
  logic [NUM_SLOTS-1:0]                     ld1_s_rk_oh  [IQ_PORTS];
  logic [IQ_PORTS*NUM_SLOTS-1:0]            ld0_owner_raw;
  logic [IQ_PORTS*NUM_SLOTS-1:0]            ld1_owner_raw;
  dis_iss_uop_t                             lane_uop_all [NUM_SLOTS * K_NUM];
  logic [NUM_SLOTS-1:0]                     has_iq_int, has_iq_int1, has_iq_fp;
  logic [NUM_SLOTS*IQ_NUM*DIS_ISS_UOP_W-1:0] uop_iq;
  logic [IQ_NUM*IQ_PORTS*NUM_SLOTS-1:0]     iq_owner_raw;
  logic [NUM_SLOTS-1:0]                     fit_pfx;

  for (genvar i = 0; i < NUM_SLOTS; i++) begin : g_decompose
    dis_iss_uop_t base_uop;
    dis_iss_uop_t uop_k_loc [K_NUM];
    always_comb begin
      base_uop = '{dest_preg: inst_q[i].dest_preg, src1_preg: inst_q[i].src1_preg,
                   src2_preg: inst_q[i].src2_preg, src3_preg: inst_q[i].src3_preg,
                   ftq_idx: inst_q[i].ftq_idx,
                   ftq_offset: inst_q[i].ftq_offset, is_atomic: inst_q[i].is_atomic,
                   dest_en: inst_q[i].dest_en, src1_en: inst_q[i].src1_en,
                   src2_en: inst_q[i].src2_en, src3_en: inst_q[i].src3_en,
                   src1_busy: busy1[i], src2_busy: busy2[i], src3_busy: busy3[i],
                   dest_fp: inst_q[i].dest_fp, src1_fp: inst_q[i].src1_fp, src2_fp: inst_q[i].src2_fp,
                   src1_is_pc: inst_q[i].src1_is_pc, src2_is_imm: inst_q[i].src2_is_imm,
                   is_word: inst_q[i].is_word,
                   func3: inst_q[i].func3, func7: inst_q[i].func7, imm: inst_q[i].imm,
                   csr_idx: inst_q[i].csr_idx, rob_idx: res[i].rob_idx, stq_idx: res[i].stq_idx,
                   stq_flag: res[i].stq_flag, ldq_idx: res[i].ldq_idx, rob_flag: res[i].rob_flag,
                   op: UOP_ADD};
    end
    dispatch_decompose u_decompose (
      .base(base_uop), .dec(inst_q[i].dec), .uop_k(uop_k_loc));
    for (genvar k = 0; k < K_NUM; k++) begin : g_uk
      assign lane_uop_all[i * K_NUM + k] = uop_k_loc[k];
    end
    assign lane_is_br[i]        = inst_q[i].dec.cls.to_br;
    assign lane_is_int_steer[i] = inst_q[i].dec.is_int_steer;
  end

  // Parallel XOR prefix parities for balanced alternating steering of K_BR and steerable K_INT across IQ_INT / IQ_INT1.
  assign br_par[0]  = 1'b0;
  assign int_par[0] = 1'b0;
  for (genvar i = 1; i < NUM_SLOTS; i++) begin : g_par
    assign br_par[i]  = ^(lane_is_br[i-1:0]);
    assign int_par[i] = ^(lane_is_int_steer[i-1:0]);
  end

  // Pure-FF 8-rank occupancy-balanced LD steering table across IQ_LD0 / IQ_LD1 (Wave 10 H5b):
  // computes bank_of_rk[0..7] and sub_of_rk[0..7] ONCE from registered rdy_ld0/rdy_ld1/ld_tog_q,
  // then maps each port s=0..3 to a one-hot rank mask ld{0,1}_s_rk_oh[s] combined in 1 AND-OR
  // level with monotone ld_rank_oh[i] (eliminating 8-lane subtractor/mux + 3-bit comparators).
  assign ld1_more = (rdy_ld1 > rdy_ld0);
  assign ld0_more = (rdy_ld0 > rdy_ld1);
  assign ld_gap   = ld1_more ? (rdy_ld1 - rdy_ld0) : (rdy_ld0 - rdy_ld1);
  assign ld_gap_c = (ld_gap >= IQ_LD_READY_NUM_WIDTH'(IQ_LD_ENQ_WIDTH))
                    ? IQ_POS_W'(IQ_LD_ENQ_WIDTH) : ld_gap[IQ_POS_W-1:0];

  always_comb begin
    for (int rk = 0; rk < NUM_SLOTS; rk++) begin
      logic [IQ_POS_W-1:0] rk_u, d;
      rk_u = IQ_POS_W'(rk);
      d    = rk_u - ld_gap_c;
      if (!ld1_more && !ld0_more) begin
        bank_of_rk[rk] = ld_tog_q ^ rk_u[0];
        sub_of_rk[rk]  = {1'b0, rk_u[IQ_POS_W-1:1]};
      end else if (rk_u < ld_gap_c) begin
        bank_of_rk[rk] = ld1_more;
        sub_of_rk[rk]  = rk_u;
      end else if (ld_gap_c == IQ_POS_W'(IQ_LD_ENQ_WIDTH)) begin
        bank_of_rk[rk] = ld0_more;
        sub_of_rk[rk]  = rk_u - IQ_POS_W'(IQ_LD_ENQ_WIDTH);
      end else begin
        bank_of_rk[rk] = ld1_more ? d[0] : !d[0];
        sub_of_rk[rk]  = d[0] ? (ld_gap_c + {1'b0, d[IQ_POS_W-1:1]}) : {1'b0, d[IQ_POS_W-1:1]};
      end
    end
    for (int s = 0; s < IQ_PORTS; s++) begin
      for (int rk = 0; rk < NUM_SLOTS; rk++) begin
        ld0_s_rk_oh[s][rk] = !bank_of_rk[rk] && (sub_of_rk[rk] == IQ_POS_W'(s));
        ld1_s_rk_oh[s][rk] =  bank_of_rk[rk] && (sub_of_rk[rk] == IQ_POS_W'(s));
      end
    end
    for (int s = 0; s < IQ_PORTS; s++) begin
      for (int i = 0; i < NUM_SLOTS; i++) begin
        ld0_owner_raw[s * NUM_SLOTS + i] = is_load[i] && |(ld_rank_oh[i] & ld0_s_rk_oh[s]);
        ld1_owner_raw[s * NUM_SLOTS + i] = is_load[i] && |(ld_rank_oh[i] & ld1_s_rk_oh[s]);
      end
    end
  end

  always_comb begin
    has_iq_int  = '0;
    has_iq_int1 = '0;
    has_iq_fp   = '0;
    for (int i = 0; i < NUM_SLOTS; i++) begin
      logic br_to_int1, int_to_int1, bank_steer_en;
      logic has_int_i, has_br_i, has_fp_i;
      dis_iss_uop_t u_int, u_br, u_ld, u_sta, u_std, u_fp, u_int_br;
      has_int_i = inst_q[i].dec.has_int;
      has_br_i  = inst_q[i].dec.cls.to_br;
      has_fp_i  = inst_q[i].dec.cls.to_fp;
      u_int     = lane_uop_all[i * K_NUM + K_INT];
      u_br      = lane_uop_all[i * K_NUM + K_BR];
      u_ld      = lane_uop_all[i * K_NUM + K_LD];
      u_sta     = lane_uop_all[i * K_NUM + K_STA];
      u_std     = lane_uop_all[i * K_NUM + K_STD];
      u_fp      = lane_uop_all[i * K_NUM + K_FP];
      u_int_br  = has_br_i ? u_br : u_int;
      // v4a_2p2_lsu2 (INT_WB_IQ_MODE=1): 2+2 half-binding by dest_preg[1] (Bank 0/1 -> IQ_INT0, Bank 2/3 -> IQ_INT1)
      bank_steer_en = inst_q[i].dest_en && !inst_q[i].dest_fp && (inst_q[i].dest_preg != '0);
      br_to_int1 = bank_steer_en ? inst_q[i].dest_preg[1] : (br_tog_q ^ br_par[i]);
      if (inst_q[i].dec.int_fixed_q0)
        int_to_int1 = 1'b0;
      else if (inst_q[i].dec.int_fixed_q1)
        int_to_int1 = 1'b1;
      else if (bank_steer_en)
        int_to_int1 = inst_q[i].dest_preg[1];
      else
        int_to_int1 = (~br_tog_q) ^ int_par[i];
      has_iq_int[i]  = (has_int_i && !int_to_int1) || (has_br_i && !br_to_int1);
      has_iq_fp[i]   = has_fp_i;
      has_iq_int1[i] = (has_int_i &&  int_to_int1) || (has_br_i &&  br_to_int1);
      uop_iq[(i * IQ_NUM + IQ_INT)  * DIS_ISS_UOP_W +: DIS_ISS_UOP_W] = u_int_br;
      uop_iq[(i * IQ_NUM + IQ_LD0)  * DIS_ISS_UOP_W +: DIS_ISS_UOP_W] = u_ld;
      uop_iq[(i * IQ_NUM + IQ_LD1)  * DIS_ISS_UOP_W +: DIS_ISS_UOP_W] = u_ld;
      uop_iq[(i * IQ_NUM + IQ_STA)  * DIS_ISS_UOP_W +: DIS_ISS_UOP_W] = u_sta;
      uop_iq[(i * IQ_NUM + IQ_STD)  * DIS_ISS_UOP_W +: DIS_ISS_UOP_W] = u_std;
      uop_iq[(i * IQ_NUM + IQ_FP)   * DIS_ISS_UOP_W +: DIS_ISS_UOP_W] = u_fp;
      uop_iq[(i * IQ_NUM + IQ_INT1) * DIS_ISS_UOP_W +: DIS_ISS_UOP_W] = u_int_br;
    end
  end

  assign br_tog_d = br_tog_q ^ ((^(dis_fire & lane_is_br)) | (^(dis_fire & lane_is_int_steer)));
  assign ld_tog_d = ld_tog_q ^ (^(dis_fire & is_load));
  always_ff @(posedge clk) begin
    if (!rst_n) begin
      br_tog_q <= 1'b0;
      ld_tog_q <= 1'b0;
    end else begin
      br_tog_q <= br_tog_d;
      ld_tog_q <= ld_tog_d;
    end
  end

  dispatch_iq_alloc u_iq_alloc (
    .has_iq_int(has_iq_int), .has_iq_int1(has_iq_int1), .has_iq_fp(has_iq_fp),
    .ld0_owner_raw(ld0_owner_raw), .ld1_owner_raw(ld1_owner_raw), .st_owner_raw(st_owner_raw),
    .rdy_int0(ready_num[IQ_INT]), .rdy_int1(ready_num[IQ_INT1]), .rdy_fp(ready_num[IQ_FP]),
    .iq_owner_raw(iq_owner_raw), .fit_pfx(fit_pfx));

  // ---- comb_fire ----
  dispatch_fire_ctl u_fire_ctl (
    .inst_valid(inst_valid), .ld_pfx_ok(ld_pfx_ok), .st_pfx_ok(st_pfx_ok), .fit_pfx(fit_pfx),
    .is_csr_like(is_csr_like), .is_amo(is_amo), .is_wfi(is_wfi), .rob_ready(rob_ready),
    .rob_empty(rob_empty), .rob_stall(rob_stall), .rob_flush(rob_flush), .dec_mispred(dec_mispred),
    .dis_fire(dis_fire));

  dispatch_iq_req u_iq_req (
    .inst_valid(inst_valid), .fire(dis_fire), .iq_owner_raw(iq_owner_raw),
    .uop_iq(uop_iq), .req_valid(req_valid), .req_uop(req_uop));

  logic [LSU_MDP_BITS-1:0] inst_mdp [NUM_SLOTS];
  logic [31:0]             inst_pc  [NUM_SLOTS];
  always_comb begin
    for (int i = 0; i < NUM_SLOTS; i++) begin
      inst_mdp[i] = inst_q[i].mdp;
      inst_pc[i]  = inst_q[i].pc;
    end
  end
  // AMO.RMW fires exclusively on lane 0 (st_req[0] == 1); pass scalar rmw/op to LSU lp_amo
  assign st_amo_rmw = dis_fire[0] && inst_q[0].dec.is_amo_rmw;
  assign st_amo_op  = inst_q[0].func7[6:2];

  dispatch_lsu_req u_lsu_req (
    .fire(dis_fire), .st_owner_raw(st_owner_raw), .ld_owner_raw(ld_owner_raw),
    .ldq_alloc_idx(ldq_alloc_idx), .res(res), .mdp(inst_mdp), .pc(inst_pc),
    .st_req(st_req), .st_rob_idx(st_rob_idx), .st_rob_flag(st_rob_flag), .st_mdp(st_mdp),
    .ld_req(ld_req), .ld_idx(ld_idx), .ld_rob_idx(ld_rob_idx), .ld_rob_flag(ld_rob_flag),
    .ld_mdp(ld_mdp), .ld_pc(ld_pc));

  logic [NUM_SLOTS-1:0] busy_set_int_v, busy_set_fp_v;
  logic [INT_IDX_W-1:0] busy_set_int_p [NUM_SLOTS];
  logic [FP_IDX_W-1:0]  busy_set_fp_p  [NUM_SLOTS];
  always_comb begin
    for (int i = 0; i < NUM_SLOTS; i++) begin
      logic set_en;
      set_en           = dis_fire[i] && inst_q[i].dec.busy_set_en;
      busy_set_int_v[i] = set_en && !inst_q[i].dest_fp;
      busy_set_fp_v[i]  = set_en &&  inst_q[i].dest_fp;
      busy_set_int_p[i] = inst_q[i].dest_preg[INT_IDX_W-1:0];
      busy_set_fp_p[i]  = inst_q[i].dest_preg[FP_IDX_W-1:0];
    end
  end

  dispatch_busy_table u_busy_table (
    .clk(clk), .rst_n(rst_n), .cancel_int(cancel_int), .cancel_fp(cancel_fp),
    .wk_int_valid(wk_int_valid), .wk_int_preg(wk_int_preg),
    .wk_fp_valid(wk_fp_valid), .wk_fp_preg(wk_fp_preg),
    .set_int_valid(busy_set_int_v), .set_int_preg(busy_set_int_p),
    .set_fp_valid(busy_set_fp_v), .set_fp_preg(busy_set_fp_p),
    .busy_int_q(busy_int_q), .busy_fp_q(busy_fp_q));

  // ---- outputs towards the ROB (consumed only for lanes that fire) ----
  always_comb begin
    for (int i = 0; i < NUM_SLOTS; i++) begin
      rob_inst[i]        = inst_q[i];
      rob_res[i]         = res[i];
      rob_expect_mask[i] = inst_q[i].dec.expect_mask;
    end
  end

  // ---- comb_pipeline / seq (16-entry ring DisBuf) ----
  assign slot_valid = inst_valid;

  dispatch_disbuf u_disbuf (
    .clk(clk), .rst_n(rst_n), .kill(rob_flush || dec_mispred),
    .ren_valid(ren_valid), .ren_inst(ren_inst), .fire(dis_fire),
    .dis2ren_ready(dis2ren_ready), .valid_q(inst_valid), .head_inst(inst_q),
    .cnt_q(disbuf_cnt_q));

`ifndef SYNTHESIS
  logic ld_sub_rank_ok;
  always_comb begin
    int c0, c1, rk_i;
    ld_sub_rank_ok = 1'b1;
    c0 = 0;
    c1 = 0;
    rk_i = 0;
    for (int i = 0; i < NUM_SLOTS; i++) begin
      if (inst_valid[i] && is_load[i]) begin
        if (!ld_rank_oh[i][rk_i]) ld_sub_rank_ok = 1'b0;
        if (!bank_of_rk[rk_i]) begin
          if (int'(sub_of_rk[rk_i]) != c0) ld_sub_rank_ok = 1'b0;
          if (c0 < IQ_PORTS && !ld0_owner_raw[c0 * NUM_SLOTS + i]) ld_sub_rank_ok = 1'b0;
          c0++;
        end else begin
          if (int'(sub_of_rk[rk_i]) != c1) ld_sub_rank_ok = 1'b0;
          if (c1 < IQ_PORTS && !ld1_owner_raw[c1 * NUM_SLOTS + i]) ld_sub_rank_ok = 1'b0;
          c1++;
        end
        rk_i++;
      end
    end
  end
  assert property (@(posedge clk) disable iff (!rst_n) ld_sub_rank_ok)
    else $error("[dispatch_core] O(1) closed-form ld_sub_rank / ld_owner_raw mismatch");

  always_ff @(posedge clk) begin
    if (rst_n) begin
      // RenLog (depth ROB_NUM) reserves ROB slots ahead of DisBuf: rob_used + disbuf_cnt <= ROB_NUM
      assert ((ROB_IDX_WIDTH+1)'(disbuf_cnt_q) <= rob_free)
        else $error("[dispatch_core] disbuf_cnt_q (%0d) > rob_free (%0d)", disbuf_cnt_q, rob_free);
      assert ((ROB_IDX_WIDTH+1)'($countones(inst_valid)) <= rob_free)
        else $error("[dispatch_core] inst_valid count (%0d) > rob_free (%0d)", $countones(inst_valid), rob_free);
      // Fired loads/stores must strictly obey LDQ_ACTIVE(6) / STQ_ACTIVE(4) and 1:1 match LSU alloc_req
      assert ($countones(dis_fire & is_load) <= LDQ_ACTIVE)
        else $error("[dispatch_core] fired loads (%0d) > LDQ_ACTIVE (%0d)",
                    $countones(dis_fire & is_load), LDQ_ACTIVE);
      assert ($countones(dis_fire & is_store) <= STQ_ACTIVE)
        else $error("[dispatch_core] fired stores (%0d) > STQ_ACTIVE (%0d)",
                    $countones(dis_fire & is_store), STQ_ACTIVE);
      assert ($countones(ld_req) == $countones(dis_fire & is_load))
        else $error("[dispatch_core] ld_req count (%0d) != fired loads (%0d)",
                    $countones(ld_req), $countones(dis_fire & is_load));
      assert ($countones(st_req) == $countones(dis_fire & is_store))
        else $error("[dispatch_core] st_req count (%0d) != fired stores (%0d)",
                    $countones(st_req), $countones(dis_fire & is_store));
      // ISU ready_num range invariants: LD0/LD1 uncapped (0..20), STA uncapped (0..24), others capped at EW (0..4)
      for (int q = 0; q < IQ_NUM; q++) begin
        if (q == IQ_LD0 || q == IQ_LD1) begin
          assert (ready_num[q] <= IQ_READY_NUM_WIDTH'(IQ_LD_SIZE))
            else $error("[dispatch_core] ready_num[%0d]=%0d > IQ_LD_SIZE=%0d", q, ready_num[q], IQ_LD_SIZE);
        end else if (q == IQ_STA) begin
          assert (ready_num[q] <= IQ_READY_NUM_WIDTH'(IQ_STA_SIZE))
            else $error("[dispatch_core] ready_num[%0d]=%0d > IQ_STA_SIZE=%0d", q, ready_num[q], IQ_STA_SIZE);
        end else begin
          assert (ready_num[q] <= IQ_READY_NUM_WIDTH'(dis_iq_enq_w(q)))
            else $error("[dispatch_core] ready_num[%0d]=%0d > EW=%0d", q, ready_num[q], dis_iq_enq_w(q));
        end
      end
      // Left-aligned head window and AMO.RMW lane-0 exclusivity
      for (int i = 0; i < NUM_SLOTS; i++) begin
        if (i > 0) begin
          assert (!inst_valid[i] || inst_valid[i-1])
            else $error("[dispatch_core] non-left-aligned inst_valid=%b", inst_valid);
        end
        if (dis_fire[i] && inst_q[i].dec.is_amo_rmw) begin
          assert (i == 0 && dis_fire == NUM_SLOTS'(1) && st_req == STQ_PORTS'(1))
            else $error("[dispatch_core] AMO.RMW lane %0d fired with dis_fire=%b st_req=%b", i, dis_fire, st_req);
        end
        // OPT-D3b domain invariants
        if (inst_valid[i] && inst_q[i].src3_en) begin
          assert (inst_q[i].src3_preg[INT_IDX_W] && (inst_q[i].src3_preg[FP_IDX_W-1:0] < FP_IDX_W'(FPRF_NUM)))
            else $error("[dispatch_core] lane %0d src3_preg=%0d not in FP domain", i, inst_q[i].src3_preg);
        end
        if (inst_valid[i] && inst_q[i].dest_en) begin
          assert (inst_q[i].dest_fp == inst_q[i].dest_preg[INT_IDX_W])
            else $error("[dispatch_core] lane %0d dest_fp=%b != dest_preg[8]=%b",
                        i, inst_q[i].dest_fp, inst_q[i].dest_preg[INT_IDX_W]);
        end
      end
    end
  end
`endif

endmodule

`default_nettype wire
