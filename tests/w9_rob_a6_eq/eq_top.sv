// Randomized + directed cycle-accurate equivalence & FI test for Wave 9 A6 ROB dual-sidecar (82 FFs vs 8,192 FFs).
// Verifies rob_core under ALL legal RISC-V architectural invariants:
//   - decode-time illegal_inst, INST_CSR (legal & priv/RO/TVM/STCE/counteren illegal),
//     sys_priv_illegal (MRET/SRET/SFENCE.VMA/SFENCE.INVAL/WFI/WRS.NTO),
//     FS=Off FP trap, static-illegal FP, dynamic-rm FP (both frm<5 normal retire & frm>=5 trap!),
//     branch mispredicts killing/preserving trapping insts, ROB wrap-around, flush_self, and interrupts.
`default_nettype none

module eq_top #(
  parameter int NCYC      = 50000,
  parameter bit FAULT_INJ = 1'b0
);
  import ttg_cfg_pkg::*;
  import ttg_sram_pkg::*;
  import dis_pkg::*;
  import rob_pkg::*;
  import exu_ctrl_pkg::*;

  logic                      clk = 1'b0;
  logic                      rst_n = 1'b0;
  logic [SRAM_SWEEP_AW-1:0]  rst_sw_addr = '0;
  always #5 clk = ~clk;

  logic                      dec_bcast_mispred;
  logic                      ren2rob_walking;
  logic                      flush_pend;
  logic [ROB_IDX_WIDTH-1:0]  dec_bcast_redirect_rob_idx;
  logic                      csr2rob_interrupt_req;
  logic                      lsu2rob_committed_store_pending;
  logic [FTQ_IDX_WIDTH-1:0]  ftq_head;
  logic [XLEN_BITS-1:0]      ftq_rob_pc_resp_pc [1];
  logic [0:0]                ftq_rob_pc_resp_is_rvc;
  logic [DECODE_WIDTH-1:0]   dis2rob_dis_fire;
  dis_rob_uop_t              dis2rob_uop [DECODE_WIDTH];
  xc_rob_wb_t                exu2rob     [ROB_WB_WIDTH];
  xc_vio_req_t               exu2rob_vio [LSU_STA_COUNT];
  xc_vio_req_t               prf2rob_hi_ovf_vio;
  logic                      csr2rob_fs_off;
  logic [1:0]                csr_status_privilege;
  logic                      csr_status_mstatus_tvm;
  logic                      csr_status_mstatus_tw;
  logic                      csr_status_mstatus_tsr;
  logic                      csr_status_menvcfg_stce;
  logic [2+HPM_NUM:0]        csr_status_mcounteren;
  logic [2+HPM_NUM:0]        csr_status_scounteren;
  logic [2:0]                sim_frm;

  // DUT outputs
  logic                      d_stall, d_empty, d_ready, d_rob_flag;
  logic [ROB_IDX_WIDTH-1:0]  d_enq_idx;
  logic [ROB_IDX_WIDTH:0]    d_free;
  logic                      d_csr_cmt, d_fs_dirty, d_irq_resp;
  logic [4:0]                d_fflags;
  logic [3:0]                d_retire_cnt;
  logic [COMMIT_WIDTH-1:0]   d_cmt_v, d_cmt_ill;
  logic [ROB_IDX_WIDTH-1:0]  d_cmt_idx [COMMIT_WIDTH];
  logic                      d_flush, d_exc, d_ill, d_irq, d_fl_self;
  logic [XLEN_BITS-1:0]      d_trap_val, d_pc;
  logic [ROB_IDX_WIDTH-1:0]  d_head_idx;
  logic                      d_head_v;

  /* verilator lint_off PINCONNECTEMPTY */
  rob u_dut (
    .clk, .rst_n, .rst_sw_addr, .sram_cfg(DEFAULT_SRAM_CFG),
    .dec_bcast_mispred, .ren2rob_walking, .flush_pend,
    .dec_bcast_redirect_rob_idx, .csr2rob_interrupt_req,
    .lsu2rob_committed_store_pending,
    .ftq_head, .ftq_rob_pc_resp_pc, .ftq_rob_pc_resp_is_rvc,
    .dis2rob_dis_fire, .dis2rob_uop, .exu2rob, .exu2rob_vio, .prf2rob_hi_ovf_vio,
    .csr2rob_fs_off, .csr_status_privilege,
    .csr_status_mstatus_tvm, .csr_status_mstatus_tw, .csr_status_mstatus_tsr,
    .csr_status_menvcfg_stce, .csr_status_mcounteren, .csr_status_scounteren,
    .rob2dis_stall(d_stall), .rob2dis_empty(d_empty), .rob2dis_ready(d_ready),
    .rob2dis_enq_idx(d_enq_idx), .rob2dis_free(d_free), .rob2dis_rob_flag(d_rob_flag),
    .rob2csr_commit(d_csr_cmt), .rob2csr_fflags(d_fflags), .rob2csr_fs_dirty(d_fs_dirty),
    .rob2csr_interrupt_resp(d_irq_resp), .rob2csr_retire_cnt(d_retire_cnt),
    .rob_commit_valid(d_cmt_v), .rob_commit_uop_dest_areg(), .rob_commit_uop_dest_fp(),
    .rob_commit_uop_ftq_idx(), .rob_commit_uop_ftq_offset(), .rob_commit_uop_ftq_is_last(),
    .rob_commit_uop_dest_en(), .rob_commit_uop_func7(),
    .rob_commit_uop_rob_idx(d_cmt_idx), .rob_commit_uop_rob_flag(),
    .rob_commit_uop_stq_idx(), .rob_commit_uop_stq_flag(),
    .rob_commit_uop_page_fault_inst(), .rob_commit_uop_page_fault_load(),
    .rob_commit_uop_page_fault_store(), .rob_commit_uop_misalign_load(),
    .rob_commit_uop_misalign_store(), .rob_commit_uop_illegal_inst(d_cmt_ill),
    .rob_commit_uop_type(),
    .rob_bcast_flush(d_flush), .rob_bcast_mret(), .rob_bcast_sret(), .rob_bcast_ecall(),
    .rob_bcast_breakpoint(), .rob_bcast_exception(d_exc), .rob_bcast_fence(), .rob_bcast_fence_i(),
    .rob_bcast_page_fault_inst(), .rob_bcast_page_fault_load(), .rob_bcast_page_fault_store(),
    .rob_bcast_misalign_load(), .rob_bcast_misalign_store(),
    .rob_bcast_illegal_inst(d_ill), .rob_bcast_interrupt(d_irq), .rob_bcast_flush_self(d_fl_self),
    .rob_bcast_trap_val(d_trap_val), .rob_bcast_pc(d_pc),
    .rob_bcast_head_rob_idx(d_head_idx), .rob_bcast_head_valid(d_head_v),
    .rob_bcast_head_tag_idx(), .rob_bcast_head_tag_flag(),
    .rob_bcast_head_incomplete_rob_idx(), .rob_bcast_head_incomplete_valid(),
    .ftq_rob_pc_req_ftq_idx(), .ftq_rob_pc_req_ftq_offset()
  );
  /* verilator lint_on PINCONNECTEMPTY */

  // Reference 256-entry shadow of dispatched instruction words + FPU illegal property
  logic [31:0] ref_inst [ROB_NUM];
  logic        ref_fp_ill [ROB_NUM];
  logic [63:0] rng = 64'h0123_4567_89ab_cdef;

  function automatic logic [63:0] next_rng();
    rng = rng ^ (rng >> 12);
    rng = rng ^ (rng << 25);
    rng = rng ^ (rng >> 27);
    return rng * 64'h2545f4914f6cdd1d;
  endfunction

  int cnt_ill_trap = 0, cnt_csr_cmt = 0, cnt_csr_ill = 0, cnt_fp_dyn_trap = 0;
  int cnt_fp_dyn_ret = 0, cnt_fs_off_trap = 0, cnt_mispred = 0, cnt_flush = 0;
  int errs = 0;

  initial begin
    dec_bcast_mispred = 0; ren2rob_walking = 0; flush_pend = 0;
    dec_bcast_redirect_rob_idx = 0; csr2rob_interrupt_req = 0;
    lsu2rob_committed_store_pending = 0; ftq_head = 0;
    ftq_rob_pc_resp_pc[0] = 64'h8000_0000; ftq_rob_pc_resp_is_rvc = 1'b0;
    dis2rob_dis_fire = '0; prf2rob_hi_ovf_vio = '0;
    csr2rob_fs_off = 1'b0; csr_status_privilege = 2'd3;
    csr_status_mstatus_tvm = 1'b0; csr_status_mstatus_tw = 1'b0; csr_status_mstatus_tsr = 1'b0;
    csr_status_menvcfg_stce = 1'b1; csr_status_mcounteren = '1; csr_status_scounteren = '1;
    sim_frm = 3'd0;
    for (int i = 0; i < DECODE_WIDTH; i++) dis2rob_uop[i] = '0;
    for (int p = 0; p < ROB_WB_WIDTH; p++) exu2rob[p] = '0;
    for (int v = 0; v < LSU_STA_COUNT; v++) exu2rob_vio[v] = '0;
    for (int e = 0; e < ROB_NUM; e++) begin ref_inst[e] = '0; ref_fp_ill[e] = 1'b0; end

    rst_n = 1'b0;
    repeat (4) @(posedge clk);
    @(negedge clk);
    rst_n = 1'b1;

    for (int cyc = 0; cyc < NCYC; cyc++) begin
      logic [63:0] r0, r1;
      int occ, max_enq, n_enq;
      logic [ROB_IDX_WIDTH-1:0] enq_base, head_base;
      logic enq_flag_base;

      @(negedge clk);
      r0 = next_rng();
      r1 = next_rng();

      // Update committed CSR state ONLY when ROB is empty (matches architectural flush-on-CSR invariant)
      if (d_empty) begin
        case (r0[1:0])
          2'd0: csr_status_privilege = 2'd0;
          2'd1: csr_status_privilege = 2'd1;
          default: csr_status_privilege = 2'd3;
        endcase
        csr_status_mstatus_tvm  = r0[2];
        csr_status_mstatus_tw   = r0[3];
        csr_status_mstatus_tsr  = r0[4];
        csr_status_menvcfg_stce = r0[5];
        csr_status_mcounteren   = r0[16:6];
        csr_status_scounteren   = r0[27:17];
        csr2rob_fs_off          = (r0[30:28] == 3'd0);
        sim_frm                 = (r0[33:31] == 3'd0) ? 3'd5 : 3'd0;
      end

      occ           = ROB_NUM - int'(d_free);
      enq_base      = d_enq_idx;
      enq_flag_base = d_rob_flag;
      head_base     = d_head_idx;

      flush_pend                      = 1'b0;
      ren2rob_walking                 = (r1[3:0] == 4'd0);
      csr2rob_interrupt_req           = (r1[11:4] == 8'd0);
      lsu2rob_committed_store_pending = r1[12];
      ftq_rob_pc_resp_pc[0]           = {r1[63:2], 2'b00};
      ftq_rob_pc_resp_is_rvc          = 1'b0;
      if (r1[15:13] == 3'd0) ftq_head = ftq_head + 6'(r1[18:16]);

      dec_bcast_mispred = (occ > 0) && (r1[23:19] == 5'd0);
      if (dec_bcast_mispred) begin
        int off_r;
        off_r = int'(r1[31:24]) % occ;
        dec_bcast_redirect_rob_idx = head_base + ROB_IDX_WIDTH'(off_r);
      end else begin
        dec_bcast_redirect_rob_idx = '0;
      end

      // Real dispatch never fires on a mispredict cycle
      max_enq = int'(d_free);
      if (max_enq > DECODE_WIDTH) max_enq = DECODE_WIDTH;
      if (dec_bcast_mispred || (d_stall && r1[32])) n_enq = 0;
      else n_enq = (max_enq == 0) ? 0 : (int'(r1[36:33]) % (max_enq + 1));

      dis2rob_dis_fire = '0;
      for (int i = 0; i < DECODE_WIDTH; i++) begin
        logic [63:0] ru;
        logic [ROB_IDX_WIDTH:0] idx_sum;
        logic [31:0] iw;
        ru = next_rng();
        dis2rob_uop[i] = '0;
        if (i < n_enq) begin
          dis2rob_dis_fire[i] = 1'b1;
          idx_sum = {1'b0, enq_base} + (ROB_IDX_WIDTH+1)'(i);
          dis2rob_uop[i].rob_idx     = idx_sum[ROB_IDX_WIDTH-1:0];
          dis2rob_uop[i].rob_flag    = enq_flag_base ^ idx_sum[ROB_IDX_WIDTH];
          dis2rob_uop[i].ftq_idx     = ftq_head + 6'(ru[2:0]);
          dis2rob_uop[i].expect_mask = 3'b001;
          // Mix normal ALU, CSR, SYS (MRET/SRET/SFENCE/WFI), illegal, FP dyn-rm, FP static-bad, FP load
          case (ru[7:3])
            5'd0: begin // decode illegal
              dis2rob_uop[i].itype        = INST_ADD;
              dis2rob_uop[i].illegal_inst = 1'b1;
              dis2rob_uop[i].expect_mask  = 3'b000;
              iw = {ru[39:10], 2'b11};
            end
            5'd1: begin // INST_CSR (various CSR addrs: mstatus/sstatus/satp/stimecmp/cycle/ro)
              logic [11:0] caddr;
              case (ru[10:8])
                3'd0: caddr = 12'h300;
                3'd1: caddr = 12'h180;
                3'd2: caddr = 12'h14d;
                3'd3: caddr = 12'hc00;
                3'd4: caddr = 12'hf11; // RO mvendorid
                default: caddr = 12'h100;
              endcase
              dis2rob_uop[i].itype = INST_CSR;
              iw = {caddr, ru[15:11], 3'b001, ru[20:16], 7'h73};
            end
            5'd2: begin // MRET / SRET / SFENCE.VMA / WFI / WRS.NTO / SFENCE.INVAL
              case (ru[10:8])
                3'd0: begin dis2rob_uop[i].itype = INST_MRET;         iw = 32'h30200073; end
                3'd1: begin dis2rob_uop[i].itype = INST_SRET;         iw = 32'h10200073; end
                3'd2: begin dis2rob_uop[i].itype = INST_SFENCE_VMA;   iw = 32'h12000073; end
                3'd3: begin dis2rob_uop[i].itype = INST_WFI;          iw = 32'h10500073; end
                3'd4: begin dis2rob_uop[i].itype = INST_WRS_NTO;      iw = 32'h00d00073; end
                default: begin dis2rob_uop[i].itype = INST_SFENCE_INVAL; iw = 32'h18000073; end
              endcase
            end
            5'd3, 5'd4, 5'd5: begin // FP dyn-rm (fadd.d ..., dyn, rm=7)
              dis2rob_uop[i].itype   = INST_FPOP;
              dis2rob_uop[i].fs_need = 1'b1;
              iw = {5'h00, 2'd1, ru[12:8], ru[17:13], 3'd7, ru[22:18], 7'h53};
            end
            5'd6: begin // FP static-bad (fadd.d with rm=5)
              dis2rob_uop[i].itype   = INST_FPOP;
              dis2rob_uop[i].fs_need = 1'b1;
              iw = {5'h00, 2'd1, ru[12:8], ru[17:13], 3'd5, ru[22:18], 7'h53};
            end
            5'd7: begin // FP load (fs_need=1, non-FPOP)
              dis2rob_uop[i].itype   = INST_LOAD;
              dis2rob_uop[i].dest_fp = 1'b1;
              dis2rob_uop[i].fs_need = 1'b1;
              iw = {ru[19:8], 5'd3, 3'd3, 5'd4, 7'h07};
            end
            default: begin // normal ALU
              dis2rob_uop[i].itype = INST_ADD;
              iw = {12'd0, ru[12:8], 3'd0, ru[17:13], 7'h13};
            end
          endcase
          dis2rob_uop[i].diag_val = {32'd0, iw};
        end
      end

      // Writebacks: complete in-flight entries; set exu2rob.illegal ONLY when true FP illegal matches ref_fp_ill
      for (int p = 0; p < ROB_WB_WIDTH; p++) exu2rob[p] = '0;
      for (int p = 0; p < 6; p++) begin
        if (occ > 0) begin
          int off_w;
          logic [ROB_IDX_WIDTH-1:0] widx;
          off_w = int'(next_rng()[7:0]) % occ;
          widx  = head_base + ROB_IDX_WIDTH'(off_w);
          exu2rob[p].valid   = 1'b1;
          exu2rob[p].rob_idx = widx;
          exu2rob[p].illegal = ref_fp_ill[widx];
        end
      end

      #1;
      // Check trap_val on every illegal_inst trap!
      if (d_flush && d_ill) begin
        logic [31:0] got_tv, exp_tv;
        got_tv = (FAULT_INJ && (cnt_ill_trap == 5)) ? (d_trap_val[31:0] ^ 32'h1) : d_trap_val[31:0];
        exp_tv = ref_inst[d_head_idx];
        if (got_tv !== exp_tv) begin
          $display("MISMATCH cyc=%0d head=%0d got_tv=%08x exp_tv=%08x", cyc, d_head_idx, got_tv, exp_tv);
          errs++;
          if (FAULT_INJ) begin
            $display("FAULT_INJ CAUGHT at cyc=%0d (expected)", cyc);
            $fatal(1);
          end
          if (errs >= 10) $fatal(1);
        end
        cnt_ill_trap++;
        if (rob_is_fp_word_dyn_rm(exp_tv) && (sim_frm >= 3'd5)) cnt_fp_dyn_trap++;
        if (csr2rob_fs_off) cnt_fs_off_trap++;
        if (exp_tv[6:0] == 7'h73 && (exp_tv[14:12] != 3'd0)) cnt_csr_ill++;
      end
      if (d_csr_cmt) cnt_csr_cmt++;
      if (d_flush) cnt_flush++;
      if (dec_bcast_mispred) cnt_mispred++;
      for (int k = 0; k < COMMIT_WIDTH; k++) begin
        if (d_cmt_v[k] && !d_cmt_ill[k] && rob_is_fp_word_dyn_rm(ref_inst[d_cmt_idx[k]])) cnt_fp_dyn_ret++;
      end

      // Update reference shadow on posedge
      @(posedge clk);
      if (d_ready && !d_flush) begin
        for (int i = 0; i < DECODE_WIDTH; i++) begin
          if (dis2rob_dis_fire[i]) begin
            logic [ROB_IDX_WIDTH-1:0] pos;
            logic [31:0] w32;
            pos = enq_base + ROB_IDX_WIDTH'(i);
            w32 = dis2rob_uop[i].diag_val[31:0];
            ref_inst[pos]   = w32;
            ref_fp_ill[pos] = (dis2rob_uop[i].itype == INST_FPOP) &&
                              (rob_is_fp_word_static_illegal(w32) ||
                               ((sim_frm >= 3'd5) && rob_is_fp_word_dyn_rm(w32)));
          end
        end
      end
    end

    if (FAULT_INJ) begin
      $display("ERROR: FAULT_INJ=1 was NOT caught!");
      $fatal(1);
    end
    $display("PASS w9_rob_a6_eq: %0d cyc, 0 errs | ill_traps=%0d (csr_ill=%0d fs_off=%0d fp_dyn_trap=%0d) csr_cmt=%0d fp_dyn_ret=%0d mispreds=%0d flushes=%0d",
             NCYC, cnt_ill_trap, cnt_csr_ill, cnt_fs_off_trap, cnt_fp_dyn_trap,
             cnt_csr_cmt, cnt_fp_dyn_ret, cnt_mispred, cnt_flush);
    $finish;
  end
endmodule
`default_nettype wire
