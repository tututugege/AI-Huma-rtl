// Side-by-side cycle-accurate equivalence test: new rob (DUT) vs golden 8bd7caf rob_ref
`default_nettype none

module eq_top #(
  parameter int NCYC = 50000
);
  import ttg_cfg_pkg::*;
  import dis_pkg::*;
  import exu_ctrl_pkg::*;

  logic                      clk = 1'b0;
  logic                      rst_n = 1'b0;
  always #5 clk = ~clk;

  // Shared inputs
  logic                      dec_bcast_mispred;
  logic                      ren2rob_walking;
  logic                      flush_pend;
  logic [ROB_IDX_WIDTH-1:0]  dec_bcast_redirect_rob_idx;
  logic                      csr2rob_interrupt_req;
  logic                      lsu2rob_committed_store_pending;
  logic [FTQ_IDX_WIDTH-1:0]  ftq_head;
  logic [XLEN_BITS-1:0]      ftq_rob_pc_resp_pc [1];
  logic [DECODE_WIDTH-1:0]   dis2rob_dis_fire;
  dis_rob_uop_t              dis2rob_uop [DECODE_WIDTH];
  xc_rob_wb_t                exu2rob     [ROB_WB_WIDTH];
  xc_vio_req_t               exu2rob_vio [LSU_STA_COUNT];
  logic                      csr2rob_fs_off;

  // DUT outputs
  logic                      d_rob2dis_stall, d_rob2dis_empty, d_rob2dis_ready, d_rob2dis_rob_flag;
  logic [ROB_IDX_WIDTH-1:0]  d_rob2dis_enq_idx;
  logic [ROB_IDX_WIDTH:0]    d_rob2dis_free;
  logic                      d_rob2csr_commit, d_rob2csr_fs_dirty, d_rob2csr_interrupt_resp;
  logic [4:0]                d_rob2csr_fflags;
  logic [COMMIT_WIDTH-1:0]   d_commit_valid, d_commit_dest_fp, d_commit_ftq_is_last, d_commit_br_taken;
  logic [COMMIT_WIDTH-1:0]   d_commit_dest_en, d_commit_rob_flag, d_commit_stq_flag;
  logic [COMMIT_WIDTH-1:0]   d_commit_pf_inst, d_commit_pf_load, d_commit_pf_store, d_commit_illegal;
  logic [COMMIT_WIDTH-1:0]   d_commit_extra_is_ret;
  logic [5:0]                d_commit_dest_areg [COMMIT_WIDTH];
  logic [5:0]                d_commit_ftq_idx   [COMMIT_WIDTH];
  logic [FTQ_OFFSET_WIDTH-1:0] d_commit_ftq_off [COMMIT_WIDTH];
  logic [6:0]                d_commit_func7     [COMMIT_WIDTH];
  logic [ROB_IDX_WIDTH-1:0]  d_commit_rob_idx   [COMMIT_WIDTH];
  logic [5:0]                d_commit_stq_idx   [COMMIT_WIDTH];
  logic [4:0]                d_commit_type      [COMMIT_WIDTH];
  logic                      d_bcast_flush, d_bcast_mret, d_bcast_sret, d_bcast_ecall, d_bcast_bp;
  logic                      d_bcast_exc, d_bcast_fence, d_bcast_fence_i, d_bcast_pf_i, d_bcast_pf_l;
  logic                      d_bcast_pf_s, d_bcast_ill, d_bcast_irq, d_bcast_flush_self;
  logic [XLEN_BITS-1:0]      d_bcast_trap_val, d_bcast_pc;
  logic [ROB_IDX_WIDTH-1:0]  d_bcast_head_idx, d_bcast_head_inc_idx;
  logic                      d_bcast_head_v, d_bcast_head_inc_v;
  logic [5:0]                d_ftq_req_idx [1];
  logic [FTQ_OFFSET_WIDTH-1:0] d_ftq_req_off [1];

  // REF outputs
  logic                      r_rob2dis_stall, r_rob2dis_empty, r_rob2dis_ready, r_rob2dis_rob_flag;
  logic [ROB_IDX_WIDTH-1:0]  r_rob2dis_enq_idx;
  logic [ROB_IDX_WIDTH:0]    r_rob2dis_free;
  logic                      r_rob2csr_commit, r_rob2csr_fs_dirty, r_rob2csr_interrupt_resp;
  logic [4:0]                r_rob2csr_fflags;
  logic [COMMIT_WIDTH-1:0]   r_commit_valid, r_commit_dest_fp, r_commit_ftq_is_last, r_commit_br_taken;
  logic [COMMIT_WIDTH-1:0]   r_commit_dest_en, r_commit_rob_flag, r_commit_stq_flag;
  logic [COMMIT_WIDTH-1:0]   r_commit_pf_inst, r_commit_pf_load, r_commit_pf_store, r_commit_illegal;
  logic [COMMIT_WIDTH-1:0]   r_commit_extra_is_ret;
  logic [5:0]                r_commit_dest_areg [COMMIT_WIDTH];
  logic [5:0]                r_commit_ftq_idx   [COMMIT_WIDTH];
  logic [FTQ_OFFSET_WIDTH-1:0] r_commit_ftq_off [COMMIT_WIDTH];
  logic [6:0]                r_commit_func7     [COMMIT_WIDTH];
  logic [ROB_IDX_WIDTH-1:0]  r_commit_rob_idx   [COMMIT_WIDTH];
  logic [5:0]                r_commit_stq_idx   [COMMIT_WIDTH];
  logic [4:0]                r_commit_type      [COMMIT_WIDTH];
  logic                      r_bcast_flush, r_bcast_mret, r_bcast_sret, r_bcast_ecall, r_bcast_bp;
  logic                      r_bcast_exc, r_bcast_fence, r_bcast_fence_i, r_bcast_pf_i, r_bcast_pf_l;
  logic                      r_bcast_pf_s, r_bcast_ill, r_bcast_irq, r_bcast_flush_self;
  logic [XLEN_BITS-1:0]      r_bcast_trap_val, r_bcast_pc;
  logic [ROB_IDX_WIDTH-1:0]  r_bcast_head_idx, r_bcast_head_inc_idx;
  logic                      r_bcast_head_v, r_bcast_head_inc_v;
  logic [5:0]                r_ftq_req_idx [1];
  logic [FTQ_OFFSET_WIDTH-1:0] r_ftq_req_off [1];

  rob u_dut (
    .clk(clk), .rst_n(rst_n), .rst_sw_addr('0),
    .dec_bcast_mispred(dec_bcast_mispred), .ren2rob_walking(ren2rob_walking), .flush_pend(flush_pend),
    .dec_bcast_redirect_rob_idx(dec_bcast_redirect_rob_idx), .csr2rob_interrupt_req(csr2rob_interrupt_req),
    .lsu2rob_committed_store_pending(lsu2rob_committed_store_pending),
    .ftq_head(ftq_head), .ftq_rob_pc_resp_pc(ftq_rob_pc_resp_pc),
    .dis2rob_dis_fire(dis2rob_dis_fire), .dis2rob_uop(dis2rob_uop),
    .exu2rob(exu2rob), .exu2rob_vio(exu2rob_vio), .csr2rob_fs_off(csr2rob_fs_off),
    .csr_status_privilege(2'd3), .csr_status_mstatus_tvm(1'b0), .csr_status_mstatus_tw(1'b0), .csr_status_mstatus_tsr(1'b0),
    .rob2dis_stall(d_rob2dis_stall), .rob2dis_empty(d_rob2dis_empty), .rob2dis_ready(d_rob2dis_ready),
    .rob2dis_enq_idx(d_rob2dis_enq_idx), .rob2dis_free(d_rob2dis_free), .rob2dis_rob_flag(d_rob2dis_rob_flag),
    .rob2csr_commit(d_rob2csr_commit), .rob2csr_fflags(d_rob2csr_fflags),
    .rob2csr_fs_dirty(d_rob2csr_fs_dirty), .rob2csr_interrupt_resp(d_rob2csr_interrupt_resp),
    .rob_commit_valid(d_commit_valid), .rob_commit_uop_dest_areg(d_commit_dest_areg),
    .rob_commit_uop_dest_fp(d_commit_dest_fp), .rob_commit_uop_ftq_idx(d_commit_ftq_idx),
    .rob_commit_uop_ftq_offset(d_commit_ftq_off), .rob_commit_uop_ftq_is_last(d_commit_ftq_is_last),
    .rob_commit_uop_br_taken(d_commit_br_taken), .rob_commit_uop_dest_en(d_commit_dest_en),
    .rob_commit_uop_func7(d_commit_func7), .rob_commit_uop_rob_idx(d_commit_rob_idx),
    .rob_commit_uop_rob_flag(d_commit_rob_flag), .rob_commit_uop_stq_idx(d_commit_stq_idx),
    .rob_commit_uop_stq_flag(d_commit_stq_flag), .rob_commit_uop_page_fault_inst(d_commit_pf_inst),
    .rob_commit_uop_page_fault_load(d_commit_pf_load), .rob_commit_uop_page_fault_store(d_commit_pf_store),
    .rob_commit_uop_illegal_inst(d_commit_illegal), .rob_commit_uop_type(d_commit_type),
    .commit_extra_is_ret(d_commit_extra_is_ret),
    .rob_bcast_flush(d_bcast_flush), .rob_bcast_mret(d_bcast_mret), .rob_bcast_sret(d_bcast_sret),
    .rob_bcast_ecall(d_bcast_ecall), .rob_bcast_breakpoint(d_bcast_bp), .rob_bcast_exception(d_bcast_exc),
    .rob_bcast_fence(d_bcast_fence), .rob_bcast_fence_i(d_bcast_fence_i),
    .rob_bcast_page_fault_inst(d_bcast_pf_i), .rob_bcast_page_fault_load(d_bcast_pf_l),
    .rob_bcast_page_fault_store(d_bcast_pf_s), .rob_bcast_illegal_inst(d_bcast_ill),
    .rob_bcast_interrupt(d_bcast_irq), .rob_bcast_flush_self(d_bcast_flush_self),
    .rob_bcast_trap_val(d_bcast_trap_val), .rob_bcast_pc(d_bcast_pc),
    .rob_bcast_head_rob_idx(d_bcast_head_idx), .rob_bcast_head_valid(d_bcast_head_v),
    .rob_bcast_head_incomplete_rob_idx(d_bcast_head_inc_idx),
    .rob_bcast_head_incomplete_valid(d_bcast_head_inc_v),
    .ftq_rob_pc_req_ftq_idx(d_ftq_req_idx), .ftq_rob_pc_req_ftq_offset(d_ftq_req_off)
  );

  rob_ref u_ref (
    .clk(clk), .rst_n(rst_n),
    .dec_bcast_mispred(dec_bcast_mispred), .ren2rob_walking(ren2rob_walking), .flush_pend(flush_pend),
    .dec_bcast_redirect_rob_idx(dec_bcast_redirect_rob_idx), .csr2rob_interrupt_req(csr2rob_interrupt_req),
    .lsu2rob_committed_store_pending(lsu2rob_committed_store_pending),
    .ftq_head(ftq_head), .ftq_rob_pc_resp_pc(ftq_rob_pc_resp_pc),
    .dis2rob_dis_fire(dis2rob_dis_fire), .dis2rob_uop(dis2rob_uop),
    .exu2rob(exu2rob), .exu2rob_vio(exu2rob_vio), .csr2rob_fs_off(csr2rob_fs_off),
    .rob2dis_stall(r_rob2dis_stall), .rob2dis_empty(r_rob2dis_empty), .rob2dis_ready(r_rob2dis_ready),
    .rob2dis_enq_idx(r_rob2dis_enq_idx), .rob2dis_free(r_rob2dis_free), .rob2dis_rob_flag(r_rob2dis_rob_flag),
    .rob2csr_commit(r_rob2csr_commit), .rob2csr_fflags(r_rob2csr_fflags),
    .rob2csr_fs_dirty(r_rob2csr_fs_dirty), .rob2csr_interrupt_resp(r_rob2csr_interrupt_resp),
    .rob_commit_valid(r_commit_valid), .rob_commit_uop_dest_areg(r_commit_dest_areg),
    .rob_commit_uop_dest_fp(r_commit_dest_fp), .rob_commit_uop_ftq_idx(r_commit_ftq_idx),
    .rob_commit_uop_ftq_offset(r_commit_ftq_off), .rob_commit_uop_ftq_is_last(r_commit_ftq_is_last),
    .rob_commit_uop_br_taken(r_commit_br_taken), .rob_commit_uop_dest_en(r_commit_dest_en),
    .rob_commit_uop_func7(r_commit_func7), .rob_commit_uop_rob_idx(r_commit_rob_idx),
    .rob_commit_uop_rob_flag(r_commit_rob_flag), .rob_commit_uop_stq_idx(r_commit_stq_idx),
    .rob_commit_uop_stq_flag(r_commit_stq_flag), .rob_commit_uop_page_fault_inst(r_commit_pf_inst),
    .rob_commit_uop_page_fault_load(r_commit_pf_load), .rob_commit_uop_page_fault_store(r_commit_pf_store),
    .rob_commit_uop_illegal_inst(r_commit_illegal), .rob_commit_uop_type(r_commit_type),
    .commit_extra_is_ret(r_commit_extra_is_ret),
    .rob_bcast_flush(r_bcast_flush), .rob_bcast_mret(r_bcast_mret), .rob_bcast_sret(r_bcast_sret),
    .rob_bcast_ecall(r_bcast_ecall), .rob_bcast_breakpoint(r_bcast_bp), .rob_bcast_exception(r_bcast_exc),
    .rob_bcast_fence(r_bcast_fence), .rob_bcast_fence_i(r_bcast_fence_i),
    .rob_bcast_page_fault_inst(r_bcast_pf_i), .rob_bcast_page_fault_load(r_bcast_pf_l),
    .rob_bcast_page_fault_store(r_bcast_pf_s), .rob_bcast_illegal_inst(r_bcast_ill),
    .rob_bcast_interrupt(r_bcast_irq), .rob_bcast_flush_self(r_bcast_flush_self),
    .rob_bcast_trap_val(r_bcast_trap_val), .rob_bcast_pc(r_bcast_pc),
    .rob_bcast_head_rob_idx(r_bcast_head_idx), .rob_bcast_head_valid(r_bcast_head_v),
    .rob_bcast_head_incomplete_rob_idx(r_bcast_head_inc_idx),
    .rob_bcast_head_incomplete_valid(r_bcast_head_inc_v),
    .ftq_rob_pc_req_ftq_idx(r_ftq_req_idx), .ftq_rob_pc_req_ftq_offset(r_ftq_req_off)
  );

  // Deterministic PRNG (xorshift64*)
  logic [63:0] rng = 64'h9e3779b97f4a7c15;
  function automatic logic [63:0] next_rng();
    rng = rng ^ (rng >> 12);
    rng = rng ^ (rng << 25);
    rng = rng ^ (rng >> 27);
    return rng * 64'h2545f4914f6cdd1d;
  endfunction

  function automatic logic [4:0] pick_itype(input logic [7:0] r);
    case (r % 32)
      0:  return INST_CSR;
      1:  return INST_ECALL;
      2:  return INST_MRET;
      3:  return INST_SRET;
      4:  return INST_SFENCE_VMA;
      5:  return INST_FENCE_I;
      6:  return INST_EBREAK;
      7:  return INST_FENCE;
      8:  return INST_WFI;
      9:  return INST_JALR;
      10: return INST_BR;
      default: return 5'(r[4:0]);
    endcase
  endfunction

  // Counters for coverage summary
  int cnt_commits = 0, cnt_flushes = 0, cnt_mispreds = 0, cnt_mispred_flushpend = 0;
  int cnt_irqs = 0, cnt_flush_self = 0, cnt_illegal = 0, cnt_pf_load = 0, cnt_pf_store = 0;
  int cnt_pf_inst_hi = 0, cnt_full = 0, cnt_wrap = 0, cnt_br_wrap = 0, cnt_trap_tie = 0;
  int errs = 0;

  task automatic check_eq(input int cyc);
    logic mismatch;
    mismatch = 1'b0;
    if (d_rob2dis_stall !== r_rob2dis_stall || d_rob2dis_empty !== r_rob2dis_empty ||
        d_rob2dis_ready !== r_rob2dis_ready || d_rob2dis_enq_idx !== r_rob2dis_enq_idx ||
        d_rob2dis_free !== r_rob2dis_free || d_rob2dis_rob_flag !== r_rob2dis_rob_flag) begin
      $display("MISMATCH cyc=%0d rob2dis: dut=(%b,%b,%b,%0d,%0d,%b) ref=(%b,%b,%b,%0d,%0d,%b)",
               cyc, d_rob2dis_stall, d_rob2dis_empty, d_rob2dis_ready, d_rob2dis_enq_idx, d_rob2dis_free, d_rob2dis_rob_flag,
               r_rob2dis_stall, r_rob2dis_empty, r_rob2dis_ready, r_rob2dis_enq_idx, r_rob2dis_free, r_rob2dis_rob_flag);
      mismatch = 1'b1;
    end
    if (d_rob2csr_commit !== r_rob2csr_commit || d_rob2csr_fflags !== r_rob2csr_fflags ||
        d_rob2csr_fs_dirty !== r_rob2csr_fs_dirty || d_rob2csr_interrupt_resp !== r_rob2csr_interrupt_resp) begin
      $display("MISMATCH cyc=%0d rob2csr: dut=(%b,%h,%b,%b) ref=(%b,%h,%b,%b)",
               cyc, d_rob2csr_commit, d_rob2csr_fflags, d_rob2csr_fs_dirty, d_rob2csr_interrupt_resp,
               r_rob2csr_commit, r_rob2csr_fflags, r_rob2csr_fs_dirty, r_rob2csr_interrupt_resp);
      mismatch = 1'b1;
    end
    if (d_commit_valid !== r_commit_valid || d_commit_dest_fp !== r_commit_dest_fp ||
        d_commit_ftq_is_last !== r_commit_ftq_is_last || d_commit_br_taken !== r_commit_br_taken ||
        d_commit_dest_en !== r_commit_dest_en || d_commit_rob_flag !== r_commit_rob_flag ||
        d_commit_stq_flag !== r_commit_stq_flag || d_commit_pf_inst !== r_commit_pf_inst ||
        d_commit_pf_load !== r_commit_pf_load || d_commit_pf_store !== r_commit_pf_store ||
        d_commit_illegal !== r_commit_illegal || d_commit_extra_is_ret !== r_commit_extra_is_ret) begin
      $display("MISMATCH cyc=%0d commit_bits: dut_v=%b ref_v=%b dut_ill=%b ref_ill=%b dut_pfl=%b ref_pfl=%b",
               cyc, d_commit_valid, r_commit_valid, d_commit_illegal, r_commit_illegal, d_commit_pf_load, r_commit_pf_load);
      mismatch = 1'b1;
    end
    for (int k = 0; k < COMMIT_WIDTH; k++) begin
      if (d_commit_dest_areg[k] !== r_commit_dest_areg[k] || d_commit_ftq_idx[k] !== r_commit_ftq_idx[k] ||
          d_commit_ftq_off[k] !== r_commit_ftq_off[k] || d_commit_func7[k] !== r_commit_func7[k] ||
          d_commit_rob_idx[k] !== r_commit_rob_idx[k] || d_commit_stq_idx[k] !== r_commit_stq_idx[k] ||
          d_commit_type[k] !== r_commit_type[k]) begin
        $display("MISMATCH cyc=%0d commit[%0d]: dut_idx=%0d ref_idx=%0d dut_ftq=%0d ref_ftq=%0d",
                 cyc, k, d_commit_rob_idx[k], r_commit_rob_idx[k], d_commit_ftq_idx[k], r_commit_ftq_idx[k]);
        mismatch = 1'b1;
      end
    end
    if (d_bcast_flush !== r_bcast_flush || d_bcast_mret !== r_bcast_mret || d_bcast_sret !== r_bcast_sret ||
        d_bcast_ecall !== r_bcast_ecall || d_bcast_bp !== r_bcast_bp || d_bcast_exc !== r_bcast_exc ||
        d_bcast_fence !== r_bcast_fence || d_bcast_fence_i !== r_bcast_fence_i ||
        d_bcast_pf_i !== r_bcast_pf_i || d_bcast_pf_l !== r_bcast_pf_l || d_bcast_pf_s !== r_bcast_pf_s ||
        d_bcast_ill !== r_bcast_ill || d_bcast_irq !== r_bcast_irq || d_bcast_flush_self !== r_bcast_flush_self ||
        d_bcast_trap_val !== r_bcast_trap_val || d_bcast_pc !== r_bcast_pc ||
        d_bcast_head_idx !== r_bcast_head_idx || d_bcast_head_v !== r_bcast_head_v ||
        d_bcast_head_inc_idx !== r_bcast_head_inc_idx || d_bcast_head_inc_v !== r_bcast_head_inc_v ||
        d_ftq_req_idx[0] !== r_ftq_req_idx[0] || d_ftq_req_off[0] !== r_ftq_req_off[0]) begin
      $display("MISMATCH cyc=%0d bcast: dut=(fl=%b exc=%b ill=%b pfl=%b pfs=%b pfi=%b fs=%b tv=%h pc=%h inc=%b/%0d) ref=(fl=%b exc=%b ill=%b pfl=%b pfs=%b pfi=%b fs=%b tv=%h pc=%h inc=%b/%0d)",
               cyc, d_bcast_flush, d_bcast_exc, d_bcast_ill, d_bcast_pf_l, d_bcast_pf_s, d_bcast_pf_i, d_bcast_flush_self,
               d_bcast_trap_val, d_bcast_pc, d_bcast_head_inc_v, d_bcast_head_inc_idx,
               r_bcast_flush, r_bcast_exc, r_bcast_ill, r_bcast_pf_l, r_bcast_pf_s, r_bcast_pf_i, r_bcast_flush_self,
               r_bcast_trap_val, r_bcast_pc, r_bcast_head_inc_v, r_bcast_head_inc_idx);
      mismatch = 1'b1;
    end
    if (mismatch) begin
      errs++;
      if (errs >= 10) begin
        $display("FAIL: too many mismatches (%0d) at cyc=%0d", errs, cyc);
        $fatal(1);
      end
    end
  endtask

  initial begin
    // Initialize all inputs to 0
    dec_bcast_mispred = 0; ren2rob_walking = 0; flush_pend = 0;
    dec_bcast_redirect_rob_idx = 0; csr2rob_interrupt_req = 0;
    lsu2rob_committed_store_pending = 0; ftq_head = 0; ftq_rob_pc_resp_pc[0] = 0;
    dis2rob_dis_fire = 0; csr2rob_fs_off = 0;
    for (int i = 0; i < DECODE_WIDTH; i++) dis2rob_uop[i] = '0;
    for (int p = 0; p < ROB_WB_WIDTH; p++) exu2rob[p] = '0;
    for (int v = 0; v < LSU_STA_COUNT; v++) exu2rob_vio[v] = '0;

    // Hold reset long enough for ROB_INST_WORD 32-entry SRAM sweep
    rst_n = 1'b0;
    repeat (40) @(posedge clk);
    @(negedge clk);
    rst_n = 1'b1;

    for (int cyc = 0; cyc < NCYC; cyc++) begin
      logic [63:0] r0, r1;
      int occ, max_enq, n_enq;
      logic [ROB_IDX_WIDTH-1:0] enq_base, head_base;
      logic enq_flag_base, wrap_phase;

      @(negedge clk);
      r0 = next_rng();
      r1 = next_rng();
      // Alternate between trap-heavy phase and high-throughput wrap/full phase (every 2500 cycles)
      wrap_phase = ((cyc / 2500) % 2) == 1;

      occ           = ROB_NUM - int'(r_rob2dis_free);
      enq_base      = r_rob2dis_enq_idx;
      enq_flag_base = r_rob2dis_rob_flag;
      head_base     = r_bcast_head_idx;

      // Drive control signals (with high stress on corner races)
      flush_pend                      = (r0[3:0] == 4'd0);
      ren2rob_walking                 = wrap_phase ? (r0[7:2] == 6'd0) : (r0[7:4] == 4'd0);
      csr2rob_interrupt_req           = wrap_phase ? (r0[17:8] == 10'd0) : (r0[13:8] == 6'd0);
      lsu2rob_committed_store_pending = r0[14];
      csr2rob_fs_off                  = wrap_phase ? 1'b0 : (r0[19:15] == 5'd0);
      ftq_rob_pc_resp_pc[0]           = {next_rng()[63:2], 2'b00};
      // Keep ftq_head close to head entry's ftq_idx, sometimes wrapping around 63->0
      if (r0[21:20] == 2'b00) ftq_head = ftq_head + 6'(r0[24:22]);
      else if (r0[21:20] == 2'b01) ftq_head = 6'd60 + 6'(r0[24:22]); // stress 63->0 wrap

      // Branch mispred redirect (valid in-flight entry when occ > 0, including wrapped head > redirect!)
      dec_bcast_mispred = (occ > 0) && (wrap_phase ? (r0[30:25] == 6'd0) : (r0[29:25] == 5'd0));
      if (dec_bcast_mispred) begin
        int off_r;
        off_r = int'(r1[7:0]) % occ;
        dec_bcast_redirect_rob_idx = head_base + ROB_IDX_WIDTH'(off_r);
      end else begin
        dec_bcast_redirect_rob_idx = r1[7:0];
      end

      // Legal sequential dispatch (never overflow ROB; test full=256 and wrap-around!)
      max_enq = int'(r_rob2dis_free);
      if (max_enq > DECODE_WIDTH) max_enq = DECODE_WIDTH;
      if (dec_bcast_mispred) begin
        int keep_est;
        keep_est = int'(ROB_IDX_WIDTH'(dec_bcast_redirect_rob_idx - head_base)) + 1;
        if (ROB_NUM - keep_est < max_enq) max_enq = ROB_NUM - keep_est;
      end
      if (r_rob2dis_stall && (r0[31:30] != 2'b11)) n_enq = 0;
      else if (wrap_phase) n_enq = max_enq; // push hard to fill ROB=256 and wrap around repeatedly
      else n_enq = (max_enq == 0) ? 0 : (int'(r1[11:8]) % (max_enq + 1));

      dis2rob_dis_fire = '0;
      begin
        int enq_rank;
        logic [DECODE_WIDTH-1:0] fire_mask;
        enq_rank = 0;
        if (!wrap_phase && r1[15]) begin
          // Sparse/gapped fire mask (stresses 3-stage butterfly left-compactor across all gap patterns)
          fire_mask = r1[23:16];
        end else begin
          fire_mask = (n_enq >= DECODE_WIDTH) ? {DECODE_WIDTH{1'b1}} : DECODE_WIDTH'((1 << n_enq) - 1);
        end
        for (int i = 0; i < DECODE_WIDTH; i++) begin
          logic [63:0] ru;
          logic [ROB_IDX_WIDTH:0] idx_sum;
          ru = next_rng();
          dis2rob_uop[i] = '0;
          if (fire_mask[i] && enq_rank < max_enq && !(r_rob2dis_stall && (r0[31:30] != 2'b11))) begin
            dis2rob_dis_fire[i] = 1'b1;
            idx_sum = {1'b0, enq_base} + (ROB_IDX_WIDTH+1)'(enq_rank);
            enq_rank++;
            dis2rob_uop[i].rob_idx         = idx_sum[ROB_IDX_WIDTH-1:0];
            dis2rob_uop[i].rob_flag        = enq_flag_base ^ idx_sum[ROB_IDX_WIDTH];
            dis2rob_uop[i].dest_areg       = ru[5:0];
            dis2rob_uop[i].dest_fp         = ru[6];
            dis2rob_uop[i].dest_en         = ru[7];
            // Biased near ftq_head so both in-window (0..7) and out-of-window (8..15) hit often
            dis2rob_uop[i].ftq_idx         = ftq_head + (wrap_phase ? 6'(ru[10:8]) : 6'(ru[11:8]));
            dis2rob_uop[i].ftq_offset      = ru[15:12];
            dis2rob_uop[i].ftq_is_last     = ru[16];
            dis2rob_uop[i].is_amo_lr       = ru[17];
            dis2rob_uop[i].stq_idx         = ru[23:18];
            dis2rob_uop[i].stq_flag        = ru[24];
            dis2rob_uop[i].expect_mask     = wrap_phase ? ((ru[27:25] == 3'd0) ? 3'b001 : 3'b000)
                                                        : ((ru[26:25] == 2'b00) ? 3'b000 : ru[27:25]);
            dis2rob_uop[i].page_fault_inst = wrap_phase ? 1'b0 : (ru[33:28] == 6'd0);
            dis2rob_uop[i].pf_inst_hi      = ru[34];
            dis2rob_uop[i].illegal_inst    = wrap_phase ? 1'b0 : (ru[40:35] == 6'd0);
            dis2rob_uop[i].fs_need         = ru[41];
            dis2rob_uop[i].itype           = wrap_phase ? INST_ADD : pick_itype(ru[49:42]);
            dis2rob_uop[i].src1_areg       = (ru[51:50] == 2'b00) ? 6'd1 : ru[55:50];
            dis2rob_uop[i].imm             = (ru[51:50] == 2'b00) ? 32'd0 : ru[63:32];
            dis2rob_uop[i].diag_val        = next_rng();
          end
        end
      end

      // Writebacks across all 18 ports (including intentional same-idx collisions & AMO pf_store/pf_load ties!)
      begin
        logic [ROB_IDX_WIDTH-1:0] tie_idx;
        tie_idx = (occ > 0) ? (head_base + ROB_IDX_WIDTH'(int'(r1[23:16]) % occ)) : r1[23:16];
        for (int p = 0; p < ROB_WB_WIDTH; p++) begin
          logic [63:0] rw;
          rw = next_rng();
          exu2rob[p] = '0;
          if (occ > 0 && (wrap_phase ? (rw[2:0] == 3'd0) : (rw[1:0] != 2'b00))) begin
            exu2rob[p].valid = 1'b1;
            // In wrap_phase, bias WB toward head+0..15 so ROB both fills to 256 and drains/wraps
            if (wrap_phase && (cyc % 100 >= 40)) exu2rob[p].rob_idx = head_base + ROB_IDX_WIDTH'(rw[6:4]);
            else if (rw[3:2] == 2'b00) exu2rob[p].rob_idx = tie_idx;
            else exu2rob[p].rob_idx = head_base + ROB_IDX_WIDTH'(int'(rw[11:4]) % occ);
            exu2rob[p].result           = next_rng();
            exu2rob[p].br_taken         = rw[12];
            exu2rob[p].page_fault_load  = wrap_phase ? 1'b0 : (rw[17:13] == 5'd0);
            exu2rob[p].page_fault_store = wrap_phase ? 1'b0 : (rw[22:18] == 5'd0);
            exu2rob[p].illegal          = wrap_phase ? 1'b0 : (rw[28:23] == 6'd0);
            exu2rob[p].fflags           = rw[33:29];
            exu2rob[p].op               = (rw[35:34] == 2'b00) ? UOP_BR :
                                          (rw[35:34] == 2'b01) ? UOP_JUMP : rw[38:34];
          end
        end
      end

      // RAW violation requests (test matching & mismatching rob_flag and valid/invalid slots)
      for (int v = 0; v < LSU_STA_COUNT; v++) begin
        logic [63:0] rv;
        rv = next_rng();
        exu2rob_vio[v] = '0;
        if (rv[4:0] == 5'd0 && !wrap_phase) begin
          exu2rob_vio[v].valid    = 1'b1;
          exu2rob_vio[v].rob_idx  = (occ > 0 && rv[5]) ? (head_base + ROB_IDX_WIDTH'(int'(rv[13:6]) % occ)) : rv[13:6];
          exu2rob_vio[v].rob_flag = rv[14];
        end
      end

      #1; // settle combinational logic before rising edge
      check_eq(cyc);

      // Track coverage
      cnt_commits += $countones(d_commit_valid);
      if (d_bcast_flush) cnt_flushes++;
      if (dec_bcast_mispred && !flush_pend) begin
        cnt_mispreds++;
        if (head_base > dec_bcast_redirect_rob_idx) cnt_br_wrap++;
      end
      if (d_bcast_flush && dec_bcast_mispred && flush_pend) cnt_mispred_flushpend++;
      if (d_bcast_irq) cnt_irqs++;
      if (d_bcast_flush_self) cnt_flush_self++;
      if (d_bcast_ill) cnt_illegal++;
      if (d_bcast_pf_l) cnt_pf_load++;
      if (d_bcast_pf_s) cnt_pf_store++;
      if (d_bcast_pf_i && d_bcast_trap_val != d_bcast_pc) cnt_pf_inst_hi++;
      if (!d_rob2dis_ready) cnt_full++;
      if (d_rob2dis_rob_flag) cnt_wrap++;
      if (exu2rob[ROB_WB_LD_BASE].valid && exu2rob[ROB_WB_STA_BASE].valid &&
          (exu2rob[ROB_WB_LD_BASE].page_fault_load || exu2rob[ROB_WB_LD_BASE].page_fault_store) &&
          (exu2rob[ROB_WB_STA_BASE].page_fault_load || exu2rob[ROB_WB_STA_BASE].page_fault_store))
        cnt_trap_tie++;

      @(posedge clk);
    end

    $display("rob_0cyc_eq PASS: %0d cycles, 0 mismatches (commits=%0d flushes=%0d mispreds=%0d br_wrap=%0d flush+mispred_pend=%0d irqs=%0d flush_self=%0d ill=%0d pf_l=%0d pf_s=%0d pf_i_hi=%0d full_cyc=%0d wrap_cyc=%0d trap_ties=%0d)",
             NCYC, cnt_commits, cnt_flushes, cnt_mispreds, cnt_br_wrap, cnt_mispred_flushpend,
             cnt_irqs, cnt_flush_self, cnt_illegal, cnt_pf_load, cnt_pf_store,
             cnt_pf_inst_hi, cnt_full, cnt_wrap, cnt_trap_tie);
    $finish;
  end

endmodule

`default_nettype wire
