// Ref: back-end/Dispatch.cpp  class Dispatch
`default_nettype none

// Top-level wrapper for dispatch_core: adapts packed ren2dis / dis2rob / dis2iss structs and LSU ports.
// Pre-decodes static instruction attributes (dis_dec_t) from early 0.05ns ren2dis fields before inst_stage
// and splits wakeup / cancel vectors into INT (256) and FP (96) domains.
module dispatch
  import ttg_cfg_pkg::*;
  import dis_pkg::*;
  import ren_pkg::ren_out_uop_t;
(
  input  logic                          clk,
  input  logic                          rst_n,
  input  logic [DECODE_WIDTH-1:0]       ren2dis_valid,
  /* verilator lint_off UNUSEDSIGNAL */  // OPT-D4: diag_val[63:32] is always 0 (checked by SVA)
  input  ren_out_uop_t                  ren2dis_uop [DECODE_WIDTH],
  input  logic [DECODE_WIDTH-1:0]       ren2dis_uop_is_rvc, // unused since EXP-092 single-uop JAL/JALR
  /* verilator lint_on UNUSEDSIGNAL */
  input  logic                          csr2rob_fs_off,     // 0-level FF from u_csr: mstatus.FS == Off
  input  logic [LSU_MDP_BITS-1:0]       ren2dis_uop_mdp [DECODE_WIDTH],
  input  logic [31:0]                   ren2dis_uop_pc [DECODE_WIDTH],
  input  logic                          rob2dis_ready,
  input  logic                          rob2dis_empty,
  input  logic                          rob2dis_stall,
  input  logic [ROB_IDX_WIDTH-1:0]      rob2dis_enq_idx,
  input  logic [ROB_IDX_WIDTH:0]        rob2dis_free,
  input  logic                          rob2dis_rob_flag,
  input  logic [IQ_READY_NUM_WIDTH-1:0] iss2dis_ready_num [IQ_NUM],
  input  logic [5:0]                    lsu2dis_stq_tail,
  input  logic                          lsu2dis_stq_tail_flag,
  input  logic [6:0]                    lsu2dis_stq_free,
  input  logic [6:0]                    lsu2dis_ldq_free,
  /* verilator lint_off UNUSEDSIGNAL */  // OPT-D1b: only [0..LDQ_ACTIVE-1] (6 loads) can ever fire
  input  logic [5:0]                    lsu2dis_ldq_alloc_idx [DECODE_WIDTH],
  /* verilator lint_on UNUSEDSIGNAL */
  input  logic [MAX_WAKEUP_PORTS-1:0]   iss_awake_wake_valid,
  /* verilator lint_off UNUSEDSIGNAL */  // OPT-D3b: INT-only channels [WAKE_MUL_BASE..WAKE_FP_BASE-1] ignore preg[8]
  input  logic [PRF_IDX_WIDTH-1:0]      iss_awake_wake_preg [MAX_WAKEUP_PORTS],
  input  logic [ALU_NUM-1:0]            iss_awake_cancel_valid,
  input  logic [PRF_IDX_WIDTH-1:0]      iss_awake_cancel_preg [ALU_NUM],
  /* verilator lint_on UNUSEDSIGNAL */
  input  logic [NUM_LSU_WAKE-1:0]       lsu2iss_wake_valid,
  input  logic [PRF_IDX_WIDTH-1:0]      lsu2iss_wake_preg [NUM_LSU_WAKE],
  input  logic [LSU_LDU_COUNT-1:0]      lsu2iss_cancel_valid,
  input  logic [PRF_IDX_WIDTH-1:0]      lsu2iss_cancel_preg [LSU_LDU_COUNT],
  input  logic                          rob_bcast_flush,
  input  logic                          dec_bcast_mispred,
  output logic                          dis2ren_ready,
  output logic [DECODE_WIDTH-1:0]       dis2rob_dis_fire,
  output logic                          pmu_slot_valid [DECODE_WIDTH],
  output dis_rob_uop_t                  dis2rob_uop [DECODE_WIDTH],
  output logic [IQ_NUM*IQ_PORTS-1:0]               dis2iss_req_valid,
  output logic [IQ_NUM*IQ_PORTS*DIS_ISS_UOP_W-1:0] dis2iss_req_uop,
  output logic [DECODE_WIDTH-1:0]       dis2lsu_alloc_req,
  output logic [ROB_IDX_WIDTH-1:0]      dis2lsu_rob_idx [DECODE_WIDTH],
  output logic [DECODE_WIDTH-1:0]       dis2lsu_rob_flag,
  output logic [LSU_MDP_BITS-1:0]       dis2lsu_stq_mdp [DECODE_WIDTH],
  output logic                          dis2lsu_amo_rmw,
  output logic [4:0]                    dis2lsu_amo_op,
  output logic [DECODE_WIDTH-1:0]       dis2lsu_ldq_alloc_req,
  output logic [5:0]                    dis2lsu_ldq_idx [DECODE_WIDTH],
  output logic [ROB_IDX_WIDTH-1:0]      dis2lsu_ldq_rob_idx [DECODE_WIDTH],
  output logic [DECODE_WIDTH-1:0]       dis2lsu_ldq_rob_flag,
  output logic [LSU_MDP_BITS-1:0]       dis2lsu_ldq_mdp [DECODE_WIDTH],
  output logic [31:0]                   dis2lsu_ldq_pc [DECODE_WIDTH]
);

  dis_inst_t                ren_inst [NUM_SLOTS];
  logic [NUM_SLOTS-1:0]     slot_valid_vec;
  dis_inst_t                rob_inst [NUM_SLOTS];
  dis_res_t                 rob_res  [NUM_SLOTS];
  logic [CPLT_MASK_W-1:0]   rob_expect_mask [NUM_SLOTS];
  logic [LDQ_IDX_WIDTH-1:0] ldq_alloc_idx_act [LDQ_ACTIVE];

  // Domain-split wakeups (INT: 35 ch x 8b; FP: 26 ch x 7b, dropping 9 INT-only MUL/DIV/ALU channels)
  logic [NUM_WAKE-1:0]      wk_int_valid;
  logic [INT_IDX_W-1:0]     wk_int_preg [NUM_WAKE];
  logic [NUM_WAKE_FP-1:0]   wk_fp_valid;
  logic [FP_IDX_W-1:0]      wk_fp_preg  [NUM_WAKE_FP];

  always_comb begin
    for (int i = 0; i < NUM_SLOTS; i++) begin
      inst_type_e  itype_raw, itype_i;
      logic        fp_mem_fs_off;
      logic        dest_en_i, src1_en_i, src2_en_i, dest_fp_i, src2_fp_i, illegal_i;
      dis_dec_t    dec_raw, dec_i;
      itype_raw     = inst_type_e'(ren2dis_uop[i].inst_type);
      fp_mem_fs_off = csr2rob_fs_off &&
                      (((itype_raw == INST_LOAD)  && ren2dis_uop[i].dest_fp) ||
                       ((itype_raw == INST_STORE) && ren2dis_uop[i].src2_fp));
      itype_i       = fp_mem_fs_off ? INST_NOP : itype_raw;
      dest_en_i     = fp_mem_fs_off ? 1'b0 : ren2dis_uop[i].dest_en;
      src1_en_i     = fp_mem_fs_off ? 1'b0 : ren2dis_uop[i].src1_en;
      src2_en_i     = fp_mem_fs_off ? 1'b0 : ren2dis_uop[i].src2_en;
      dest_fp_i     = fp_mem_fs_off ? 1'b0 : ren2dis_uop[i].dest_fp;
      src2_fp_i     = fp_mem_fs_off ? 1'b0 : ren2dis_uop[i].src2_fp;
      illegal_i     = fp_mem_fs_off ? 1'b1 : ren2dis_uop[i].illegal_inst;
      // H5c: predecode directly from early itype_raw in parallel with fp_mem_fs_off,
      // then apply the 1-gate FS=Off FP-mem -> INST_NOP override on the few affected bits.
      dec_raw = dis_predecode(
        itype_raw, ren2dis_uop[i].func7[6:2], ren2dis_uop[i].fp_cls,
        ren2dis_uop[i].me_elim, ren2dis_uop[i].dest_en, ren2dis_uop[i].dest_areg,
        ren2dis_uop[i].dest_fp, ren2dis_uop[i].src1_en, ren2dis_uop[i].src2_en,
        ren2dis_uop[i].src2_fp, ren2dis_uop[i].csr_idx
      );
      dec_i              = dec_raw;
      dec_i.cls.is_load  = dec_raw.cls.is_load  && !fp_mem_fs_off;
      dec_i.cls.is_store = dec_raw.cls.is_store && !fp_mem_fs_off;
      dec_i.cls.to_int   = dec_raw.cls.to_int   ||  fp_mem_fs_off;
      dec_i.is_plain_st  = dec_raw.is_plain_st  && !fp_mem_fs_off;
      dec_i.has_int      = (dec_raw.cls.to_int  ||  fp_mem_fs_off) && !ren2dis_uop[i].me_elim;
      dec_i.is_int_steer = (dec_raw.is_int_steer || (fp_mem_fs_off && !ren2dis_uop[i].me_elim));
      dec_i.br_src1_en   = dec_raw.br_src1_en   && !fp_mem_fs_off;
      dec_i.br_src2_en   = dec_raw.br_src2_en   && !fp_mem_fs_off;
      dec_i.dest_written = dec_raw.dest_written && !fp_mem_fs_off;
      dec_i.busy_set_en  = dec_raw.busy_set_en  && !fp_mem_fs_off;
      dec_i.fs_need      = dec_raw.fs_need      && !fp_mem_fs_off;
      dec_i.expect_mask  = fp_mem_fs_off ? (ren2dis_uop[i].me_elim ? '0 : CPLT_G0) : dec_raw.expect_mask;
      ren_inst[i] = '{
        diag_val:        ren2dis_uop[i].diag_val[31:0],
        dest_areg:       ren2dis_uop[i].dest_areg,
        src1_areg:       ren2dis_uop[i].src1_areg,
        dest_preg:       ren2dis_uop[i].dest_preg,
        src1_preg:       ren2dis_uop[i].src1_preg,
        src2_preg:       ren2dis_uop[i].src2_preg,
        src3_preg:       ren2dis_uop[i].src3_preg,
        dest_fp:         dest_fp_i,
        src1_fp:         ren2dis_uop[i].src1_fp,
        src2_fp:         src2_fp_i,
        src3_en:         ren2dis_uop[i].src3_en,
        ftq_idx:         ren2dis_uop[i].ftq_idx,
        ftq_offset:      ren2dis_uop[i].ftq_offset,
        ftq_is_last:     ren2dis_uop[i].ftq_is_last,
        itype:           itype_i,
        dest_en:         dest_en_i,
        src1_en:         src1_en_i,
        src2_en:         src2_en_i,
        is_atomic:       ren2dis_uop[i].is_atomic,
        src1_is_pc:      ren2dis_uop[i].src1_is_pc,
        src2_is_imm:     ren2dis_uop[i].src2_is_imm,
        is_word:         ren2dis_uop[i].is_word,
        func3:           ren2dis_uop[i].func3,
        func7:           ren2dis_uop[i].func7,
        imm:             ren2dis_uop[i].imm,
        csr_idx:         ren2dis_uop[i].csr_idx,
        page_fault_inst: ren2dis_uop[i].page_fault_inst,
        pf_inst_hi:      ren2dis_uop[i].pf_inst_hi,
        illegal_inst:    illegal_i,
        mdp:             ren2dis_uop_mdp[i],
        pc:              ren2dis_uop_pc[i],
        dec:             dec_i
      };
    end
    for (int k = 0; k < LDQ_ACTIVE; k++) begin
      ldq_alloc_idx_act[k] = lsu2dis_ldq_alloc_idx[k];
    end

    // INT wakeup channels: [0..20] iss_awake (MUL/DIV/FAST at [WAKE_MUL_BASE..WAKE_FP_BASE-1] are INT-only)
    //                      + [21..34] lsu2iss_wake
    for (int w = 0; w < MAX_WAKEUP_PORTS; w++) begin
      if (w >= WAKE_MUL_BASE && w < WAKE_FP_BASE)
        wk_int_valid[w] = iss_awake_wake_valid[w];
      else
        wk_int_valid[w] = iss_awake_wake_valid[w] && !iss_awake_wake_preg[w][INT_IDX_W];
      wk_int_preg[w] = iss_awake_wake_preg[w][INT_IDX_W-1:0];
    end
    for (int w = 0; w < NUM_LSU_WAKE; w++) begin
      wk_int_valid[MAX_WAKEUP_PORTS + w] = lsu2iss_wake_valid[w] && !lsu2iss_wake_preg[w][INT_IDX_W];
      wk_int_preg[MAX_WAKEUP_PORTS + w]  = lsu2iss_wake_preg[w][INT_IDX_W-1:0];
    end

    // FP wakeup channels (26): [0..3] PRF LD + [4..11] FPW + [12..25] LSU
    for (int w = 0; w < LSU_LOAD_WB_WIDTH; w++) begin
      wk_fp_valid[w] = iss_awake_wake_valid[w] && iss_awake_wake_preg[w][INT_IDX_W];
      wk_fp_preg[w]  = iss_awake_wake_preg[w][FP_IDX_W-1:0];
    end
    for (int w = 0; w < FPW_CH; w++) begin
      wk_fp_valid[LSU_LOAD_WB_WIDTH + w] = iss_awake_wake_valid[WAKE_FP_BASE + w] &&
                                           iss_awake_wake_preg[WAKE_FP_BASE + w][INT_IDX_W];
      wk_fp_preg[LSU_LOAD_WB_WIDTH + w]  = iss_awake_wake_preg[WAKE_FP_BASE + w][FP_IDX_W-1:0];
    end
    for (int w = 0; w < NUM_LSU_WAKE; w++) begin
      wk_fp_valid[LSU_LOAD_WB_WIDTH + FPW_CH + w] = lsu2iss_wake_valid[w] && lsu2iss_wake_preg[w][INT_IDX_W];
      wk_fp_preg[LSU_LOAD_WB_WIDTH + FPW_CH + w]  = lsu2iss_wake_preg[w][FP_IDX_W-1:0];
    end
  end

  // Domain-split cancels: cancel_fp isolates 0.64ns ALU iss_awake_cancel from FP busy table & src3
  logic [PRF_NUM-1:0]  cancel_int;
  logic [FPRF_NUM-1:0] cancel_fp;
  always_comb begin
    cancel_int = '0;
    cancel_fp  = '0;
    for (int k = 0; k < LSU_LDU_COUNT; k++) begin
      if (lsu2iss_cancel_valid[k]) begin
        if (lsu2iss_cancel_preg[k][INT_IDX_W]) begin
          if (lsu2iss_cancel_preg[k][FP_IDX_W-1:0] < FP_IDX_W'(FPRF_NUM))
            cancel_fp[lsu2iss_cancel_preg[k][FP_IDX_W-1:0]] = 1'b1;
        end else begin
          cancel_int[lsu2iss_cancel_preg[k][INT_IDX_W-1:0]] = 1'b1;
        end
      end
    end
    for (int a = 0; a < ALU_NUM; a++) begin
      if (iss_awake_cancel_valid[a])
        cancel_int[iss_awake_cancel_preg[a][INT_IDX_W-1:0]] = 1'b1;
    end
  end

  dispatch_core u_core (
    .clk(clk), .rst_n(rst_n),
    .ren_valid(ren2dis_valid), .ren_inst(ren_inst), .dis2ren_ready(dis2ren_ready),
    .rob_ready(rob2dis_ready), .rob_empty(rob2dis_empty), .rob_stall(rob2dis_stall),
    .rob_enq_idx(rob2dis_enq_idx), .rob_free(rob2dis_free), .rob_enq_flag(rob2dis_rob_flag),
    .dis_fire(dis2rob_dis_fire), .slot_valid(slot_valid_vec), .rob_inst(rob_inst), .rob_res(rob_res),
    .rob_expect_mask(rob_expect_mask), .ready_num(iss2dis_ready_num),
    .req_valid(dis2iss_req_valid), .req_uop(dis2iss_req_uop),
    .stq_tail(lsu2dis_stq_tail), .stq_tail_flag(lsu2dis_stq_tail_flag), .stq_free(lsu2dis_stq_free),
    .ldq_free(lsu2dis_ldq_free), .ldq_alloc_idx(ldq_alloc_idx_act),
    .st_req(dis2lsu_alloc_req), .st_rob_idx(dis2lsu_rob_idx),
    .st_rob_flag(dis2lsu_rob_flag), .st_mdp(dis2lsu_stq_mdp),
    .st_amo_rmw(dis2lsu_amo_rmw), .st_amo_op(dis2lsu_amo_op),
    .ld_req(dis2lsu_ldq_alloc_req), .ld_idx(dis2lsu_ldq_idx),
    .ld_rob_idx(dis2lsu_ldq_rob_idx), .ld_rob_flag(dis2lsu_ldq_rob_flag),
    .ld_mdp(dis2lsu_ldq_mdp), .ld_pc(dis2lsu_ldq_pc),
    .cancel_int(cancel_int), .cancel_fp(cancel_fp),
    .wk_int_valid(wk_int_valid), .wk_int_preg(wk_int_preg),
    .wk_fp_valid(wk_fp_valid), .wk_fp_preg(wk_fp_preg),
    .rob_flush(rob_bcast_flush), .dec_mispred(dec_bcast_mispred)
  );

  always_comb begin
    for (int i = 0; i < NUM_SLOTS; i++) begin
      pmu_slot_valid[i] = slot_valid_vec[i];
      dis2rob_uop[i] = '{
        diag_val:        {{(XLEN_BITS-32){1'b0}}, rob_inst[i].diag_val},
        dest_areg:       rob_inst[i].dest_areg,
        src1_areg:       rob_inst[i].src1_areg,
        dest_fp:         rob_inst[i].dest_fp,
        fs_need:         rob_inst[i].dec.fs_need,
        ftq_idx:         rob_inst[i].ftq_idx,
        ftq_offset:      rob_inst[i].ftq_offset,
        ftq_is_last:     rob_inst[i].ftq_is_last,
        itype:           rob_inst[i].itype,
        dest_en:         rob_inst[i].dest_en,
        is_amo_lr:       rob_inst[i].dec.is_amo_lr,
        imm:             rob_inst[i].imm,
        rob_idx:         rob_res[i].rob_idx,
        stq_idx:         rob_res[i].stq_idx,
        stq_flag:        rob_res[i].stq_flag,
        expect_mask:     rob_expect_mask[i],
        rob_flag:        rob_res[i].rob_flag,
        page_fault_inst: rob_inst[i].page_fault_inst,
        pf_inst_hi:      rob_inst[i].pf_inst_hi,
        illegal_inst:    rob_inst[i].illegal_inst
      };
    end
  end

`ifndef SYNTHESIS
  always_ff @(posedge clk) begin
    if (rst_n) begin
      for (int i = 0; i < NUM_SLOTS; i++) begin
        if (ren2dis_valid[i]) begin
          assert (ren2dis_uop[i].diag_val[XLEN_BITS-1:32] == '0)
            else $error("[dispatch] ren2dis_uop[%0d].diag_val[63:32]=%h != 0",
                        i, ren2dis_uop[i].diag_val[XLEN_BITS-1:32]);
        end
      end
      for (int w = WAKE_MUL_BASE; w < WAKE_FP_BASE; w++) begin
        if (iss_awake_wake_valid[w]) begin
          assert (!iss_awake_wake_preg[w][INT_IDX_W])
            else $error("[dispatch] INT-only wake ch %0d woke FP preg %0d", w, iss_awake_wake_preg[w]);
        end
      end
      for (int a = 0; a < ALU_NUM; a++) begin
        if (iss_awake_cancel_valid[a]) begin
          assert (!iss_awake_cancel_preg[a][INT_IDX_W])
            else $error("[dispatch] ALU cancel %0d cancelled FP preg %0d", a, iss_awake_cancel_preg[a]);
        end
      end
    end
  end
`endif

endmodule

`default_nettype wire
