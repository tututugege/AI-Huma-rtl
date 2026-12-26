// Ref: docs/PRIV_SPEC_HARDENING.md Wave 4 (8-wide standard RVFI observation interface)
`default_nettype none

`ifdef RVFI
`ifndef SYNTHESIS
// Purely observational 8-wide RISC-V Formal Interface (RVFI, NRET = COMMIT_WIDTH = 8, XLEN = 64, ILEN = 32).
// Compiled and instantiated ONLY under `ifdef RVFI (zero impact on default / synthesis builds).
// Uses a 1-cycle registered retirement observation stage so u_prf.reg_file_q and u_csr.regs are settled.
module back_rvfi
  import ttg_cfg_pkg::*;
  import csr_pkg::*;
  import dis_pkg::dis_rob_uop_t;
(
  input  logic                                   clk,
  input  logic                                   rst_n,
  // Dispatch shadow capture (insn word indexed by rob_idx) + FTQ predecode is_rvc shadow
  input  logic [DECODE_WIDTH-1:0]                dis2rob_dis_fire,
  /* verilator lint_off UNUSEDSIGNAL */
  input  dis_rob_uop_t                           dis2rob_uop [DECODE_WIDTH],
  /* verilator lint_on UNUSEDSIGNAL */
  input  logic                                   pd_fire,
  input  logic [FTQ_IDX_WIDTH-1:0]               pd_idx,
  input  logic [BACKEND_FETCH_WIDTH-1:0]         pd_is_rvc,
  input  logic [FTQ_IDX_WIDTH-1:0]               rob_commit_uop_ftq_idx    [COMMIT_WIDTH],
  input  logic [FTQ_OFFSET_WIDTH-1:0]            rob_commit_uop_ftq_offset [COMMIT_WIDTH],
  // Load / Store data shadow capture (indexed by rob_idx)
  input  logic [LSU_LOAD_WB_WIDTH-1:0]           lsu2exe_wb_valid,
  input  logic [ROB_IDX_WIDTH-1:0]               lsu2exe_wb_uop_rob_idx [LSU_LOAD_WB_WIDTH],
  input  logic [XLEN_BITS-1:0]                   lsu2exe_wb_uop_result  [LSU_LOAD_WB_WIDTH],
  input  logic [LSU_SDU_COUNT-1:0]               exe2lsu_sdu_req_valid,
  input  logic [ROB_IDX_WIDTH-1:0]               exe2lsu_sdu_req_uop_rob_idx [LSU_SDU_COUNT],
  input  logic [XLEN_BITS-1:0]                   exe2lsu_sdu_req_uop_result  [LSU_SDU_COUNT],
  input  logic                                   amo_stq_wr_v,
  input  logic [ROB_IDX_WIDTH-1:0]               amo_stq_rob_idx,
  input  logic [XLEN_BITS-1:0]                   amo_stq_wdata,
  // ROB commit & broadcast inputs (cycle T)
  input  logic [COMMIT_WIDTH-1:0]                rob_commit_valid,
  input  logic [ROB_IDX_WIDTH-1:0]               rob_commit_uop_rob_idx   [COMMIT_WIDTH],
  input  logic [5:0]                             rob_commit_uop_dest_areg [COMMIT_WIDTH],
  input  logic [COMMIT_WIDTH-1:0]                rob_commit_uop_dest_en,
  input  logic [COMMIT_WIDTH-1:0]                rob_commit_uop_dest_fp,
  input  logic [PRF_IDX_WIDTH-1:0]               ren_commit_dest_preg     [COMMIT_WIDTH],
  input  logic [XLEN_BITS-1:0]                   ftq_commit_info_resp_pc  [COMMIT_WIDTH],
  input  logic                                   rob_bcast_exception,
  input  logic                                   rob_bcast_interrupt,
  input  logic                                   rob_bcast_flush_self,
  input  logic                                   rob_bcast_mret,
  input  logic                                   rob_bcast_sret,
  // CSR state (cycle T = pre-commit, cycle T+1 = post-commit)
  input  logic [1:0]                             csr_status_privilege,
  input  logic [XLEN_BITS-1:0]                   csr2front_trap_pc,
  input  logic [XLEN_BITS-1:0]                   csr2front_epc,
  input  logic [XLEN_BITS-1:0]                   csr_regs [NREG],
  // PRF read port (read on cycle T+1 after wb_pipe -> reg_file_q write)
  output logic [PRF_IDX_WIDTH-1:0]               rvfi_rd_preg  [COMMIT_WIDTH],
  input  logic [XLEN_BITS-1:0]                   rvfi_rd_rdata [COMMIT_WIDTH],
  // Standard 8-wide RVFI outputs (cycle T+1)
  output logic [COMMIT_WIDTH-1:0]                rvfi_valid,
  output logic [COMMIT_WIDTH*64-1:0]             rvfi_order,
  output logic [COMMIT_WIDTH*32-1:0]             rvfi_insn,
  output logic [COMMIT_WIDTH-1:0]                rvfi_trap,
  output logic [COMMIT_WIDTH-1:0]                rvfi_halt,
  output logic [COMMIT_WIDTH-1:0]                rvfi_intr,
  output logic [COMMIT_WIDTH*2-1:0]              rvfi_mode,
  output logic [COMMIT_WIDTH*2-1:0]              rvfi_ixl,
  output logic [COMMIT_WIDTH*5-1:0]              rvfi_rs1_addr,
  output logic [COMMIT_WIDTH*5-1:0]              rvfi_rs2_addr,
  output logic [COMMIT_WIDTH*XLEN_BITS-1:0]      rvfi_rs1_rdata,
  output logic [COMMIT_WIDTH*XLEN_BITS-1:0]      rvfi_rs2_rdata,
  output logic [COMMIT_WIDTH*5-1:0]              rvfi_rd_addr,
  output logic [COMMIT_WIDTH*XLEN_BITS-1:0]      rvfi_rd_wdata,
  output logic [COMMIT_WIDTH*XLEN_BITS-1:0]      rvfi_pc_rdata,
  output logic [COMMIT_WIDTH*XLEN_BITS-1:0]      rvfi_pc_wdata,
  output logic [COMMIT_WIDTH*XLEN_BITS-1:0]      rvfi_mem_addr,
  output logic [COMMIT_WIDTH*(XLEN_BITS/8)-1:0]  rvfi_mem_rmask,
  output logic [COMMIT_WIDTH*(XLEN_BITS/8)-1:0]  rvfi_mem_wmask,
  output logic [COMMIT_WIDTH*XLEN_BITS-1:0]      rvfi_mem_rdata,
  output logic [COMMIT_WIDTH*XLEN_BITS-1:0]      rvfi_mem_wdata,
  // Standard RVFI CSR channels for key architectural CSRs
  output logic [COMMIT_WIDTH*XLEN_BITS-1:0]      rvfi_csr_mstatus_rmask,
  output logic [COMMIT_WIDTH*XLEN_BITS-1:0]      rvfi_csr_mstatus_wmask,
  output logic [COMMIT_WIDTH*XLEN_BITS-1:0]      rvfi_csr_mstatus_rdata,
  output logic [COMMIT_WIDTH*XLEN_BITS-1:0]      rvfi_csr_mstatus_wdata,
  output logic [COMMIT_WIDTH*XLEN_BITS-1:0]      rvfi_csr_misa_rmask,
  output logic [COMMIT_WIDTH*XLEN_BITS-1:0]      rvfi_csr_misa_wmask,
  output logic [COMMIT_WIDTH*XLEN_BITS-1:0]      rvfi_csr_misa_rdata,
  output logic [COMMIT_WIDTH*XLEN_BITS-1:0]      rvfi_csr_misa_wdata,
  output logic [COMMIT_WIDTH*XLEN_BITS-1:0]      rvfi_csr_medeleg_rmask,
  output logic [COMMIT_WIDTH*XLEN_BITS-1:0]      rvfi_csr_medeleg_wmask,
  output logic [COMMIT_WIDTH*XLEN_BITS-1:0]      rvfi_csr_medeleg_rdata,
  output logic [COMMIT_WIDTH*XLEN_BITS-1:0]      rvfi_csr_medeleg_wdata,
  output logic [COMMIT_WIDTH*XLEN_BITS-1:0]      rvfi_csr_mideleg_rmask,
  output logic [COMMIT_WIDTH*XLEN_BITS-1:0]      rvfi_csr_mideleg_wmask,
  output logic [COMMIT_WIDTH*XLEN_BITS-1:0]      rvfi_csr_mideleg_rdata,
  output logic [COMMIT_WIDTH*XLEN_BITS-1:0]      rvfi_csr_mideleg_wdata,
  output logic [COMMIT_WIDTH*XLEN_BITS-1:0]      rvfi_csr_mie_rmask,
  output logic [COMMIT_WIDTH*XLEN_BITS-1:0]      rvfi_csr_mie_wmask,
  output logic [COMMIT_WIDTH*XLEN_BITS-1:0]      rvfi_csr_mie_rdata,
  output logic [COMMIT_WIDTH*XLEN_BITS-1:0]      rvfi_csr_mie_wdata,
  output logic [COMMIT_WIDTH*XLEN_BITS-1:0]      rvfi_csr_mtvec_rmask,
  output logic [COMMIT_WIDTH*XLEN_BITS-1:0]      rvfi_csr_mtvec_wmask,
  output logic [COMMIT_WIDTH*XLEN_BITS-1:0]      rvfi_csr_mtvec_rdata,
  output logic [COMMIT_WIDTH*XLEN_BITS-1:0]      rvfi_csr_mtvec_wdata,
  output logic [COMMIT_WIDTH*XLEN_BITS-1:0]      rvfi_csr_mepc_rmask,
  output logic [COMMIT_WIDTH*XLEN_BITS-1:0]      rvfi_csr_mepc_wmask,
  output logic [COMMIT_WIDTH*XLEN_BITS-1:0]      rvfi_csr_mepc_rdata,
  output logic [COMMIT_WIDTH*XLEN_BITS-1:0]      rvfi_csr_mepc_wdata,
  output logic [COMMIT_WIDTH*XLEN_BITS-1:0]      rvfi_csr_mcause_rmask,
  output logic [COMMIT_WIDTH*XLEN_BITS-1:0]      rvfi_csr_mcause_wmask,
  output logic [COMMIT_WIDTH*XLEN_BITS-1:0]      rvfi_csr_mcause_rdata,
  output logic [COMMIT_WIDTH*XLEN_BITS-1:0]      rvfi_csr_mcause_wdata,
  output logic [COMMIT_WIDTH*XLEN_BITS-1:0]      rvfi_csr_mtval_rmask,
  output logic [COMMIT_WIDTH*XLEN_BITS-1:0]      rvfi_csr_mtval_wmask,
  output logic [COMMIT_WIDTH*XLEN_BITS-1:0]      rvfi_csr_mtval_rdata,
  output logic [COMMIT_WIDTH*XLEN_BITS-1:0]      rvfi_csr_mtval_wdata,
  output logic [COMMIT_WIDTH*XLEN_BITS-1:0]      rvfi_csr_mip_rmask,
  output logic [COMMIT_WIDTH*XLEN_BITS-1:0]      rvfi_csr_mip_wmask,
  output logic [COMMIT_WIDTH*XLEN_BITS-1:0]      rvfi_csr_mip_rdata,
  output logic [COMMIT_WIDTH*XLEN_BITS-1:0]      rvfi_csr_mip_wdata,
  output logic [COMMIT_WIDTH*XLEN_BITS-1:0]      rvfi_csr_stvec_rmask,
  output logic [COMMIT_WIDTH*XLEN_BITS-1:0]      rvfi_csr_stvec_wmask,
  output logic [COMMIT_WIDTH*XLEN_BITS-1:0]      rvfi_csr_stvec_rdata,
  output logic [COMMIT_WIDTH*XLEN_BITS-1:0]      rvfi_csr_stvec_wdata,
  output logic [COMMIT_WIDTH*XLEN_BITS-1:0]      rvfi_csr_sepc_rmask,
  output logic [COMMIT_WIDTH*XLEN_BITS-1:0]      rvfi_csr_sepc_wmask,
  output logic [COMMIT_WIDTH*XLEN_BITS-1:0]      rvfi_csr_sepc_rdata,
  output logic [COMMIT_WIDTH*XLEN_BITS-1:0]      rvfi_csr_sepc_wdata,
  output logic [COMMIT_WIDTH*XLEN_BITS-1:0]      rvfi_csr_scause_rmask,
  output logic [COMMIT_WIDTH*XLEN_BITS-1:0]      rvfi_csr_scause_wmask,
  output logic [COMMIT_WIDTH*XLEN_BITS-1:0]      rvfi_csr_scause_rdata,
  output logic [COMMIT_WIDTH*XLEN_BITS-1:0]      rvfi_csr_scause_wdata,
  output logic [COMMIT_WIDTH*XLEN_BITS-1:0]      rvfi_csr_stval_rmask,
  output logic [COMMIT_WIDTH*XLEN_BITS-1:0]      rvfi_csr_stval_wmask,
  output logic [COMMIT_WIDTH*XLEN_BITS-1:0]      rvfi_csr_stval_rdata,
  output logic [COMMIT_WIDTH*XLEN_BITS-1:0]      rvfi_csr_stval_wdata,
  output logic [COMMIT_WIDTH*XLEN_BITS-1:0]      rvfi_csr_satp_rmask,
  output logic [COMMIT_WIDTH*XLEN_BITS-1:0]      rvfi_csr_satp_wmask,
  output logic [COMMIT_WIDTH*XLEN_BITS-1:0]      rvfi_csr_satp_rdata,
  output logic [COMMIT_WIDTH*XLEN_BITS-1:0]      rvfi_csr_satp_wdata,
  output logic [COMMIT_WIDTH*XLEN_BITS-1:0]      rvfi_csr_fcsr_rmask,
  output logic [COMMIT_WIDTH*XLEN_BITS-1:0]      rvfi_csr_fcsr_wmask,
  output logic [COMMIT_WIDTH*XLEN_BITS-1:0]      rvfi_csr_fcsr_rdata,
  output logic [COMMIT_WIDTH*XLEN_BITS-1:0]      rvfi_csr_fcsr_wdata
);

  localparam int MB_W = XLEN_BITS / 8;

  // ---- Per-ROB-entry & per-FTQ-entry shadow tables (populated at predecode / dispatch / WB / SDU) ----
  logic [31:0]                    sh_insn_q    [ROB_NUM];
  logic [BACKEND_FETCH_WIDTH-1:0] sh_ftq_rvc_q [FTQ_SIZE];
  logic [XLEN_BITS-1:0]           sh_ld_data_q [ROB_NUM];
  logic [XLEN_BITS-1:0]           sh_st_data_q [ROB_NUM];

  // ---- Cycle T -> T+1 registered retirement packet ----
  logic [COMMIT_WIDTH-1:0]  st_valid_q;
  logic [COMMIT_WIDTH-1:0]  st_trap_q;
  logic [COMMIT_WIDTH-1:0]  st_intr_q;
  logic [COMMIT_WIDTH-1:0]  st_mret_q;
  logic [COMMIT_WIDTH-1:0]  st_sret_q;
  logic [COMMIT_WIDTH-1:0]  st_is_rvc_q;
  logic [COMMIT_WIDTH-1:0]  st_dest_en_q;
  logic [COMMIT_WIDTH-1:0]  st_dest_fp_q;
  logic [5:0]               st_dest_areg_q [COMMIT_WIDTH];
  logic [PRF_IDX_WIDTH-1:0] st_dest_preg_q [COMMIT_WIDTH];
  logic [XLEN_BITS-1:0]     st_pc_q        [COMMIT_WIDTH];
  logic [31:0]              st_insn_q      [COMMIT_WIDTH];
  logic [XLEN_BITS-1:0]     st_ld_data_q   [COMMIT_WIDTH];
  logic [XLEN_BITS-1:0]     st_st_data_q   [COMMIT_WIDTH];
  logic [1:0]               st_mode_q;
  logic [XLEN_BITS-1:0]     st_trap_pc_q;
  logic [XLEN_BITS-1:0]     st_epc_q;
  logic [XLEN_BITS-1:0]     st_csr_pre_q   [NREG];
  logic                     irq_pend_q;

  // ---- Architectural shadow GPRs & monotonic retire order counter ----
  logic [XLEN_BITS-1:0] arch_gpr_q [32];
  logic [XLEN_BITS-1:0] arch_gpr_d [32];
  logic [63:0]          order_q, order_d;

  assign rvfi_rd_preg = st_dest_preg_q;

  function automatic logic [XLEN_BITS-1:0] mstatus_with_sd(input logic [XLEN_BITS-1:0] raw_mstatus);
    logic [XLEN_BITS-1:0] v;
    v = raw_mstatus;
    v[XLEN_BITS-1] = (raw_mstatus[MSTATUS_FS +: 2] == 2'b11);
    return v;
  endfunction

  // ---- Cycle T capture & shadow table updates ----
  logic [COMMIT_WIDTH-1:0] c_valid;
  logic                    c_any_valid;
  always_comb begin
    for (int k = 0; k < COMMIT_WIDTH; k++) begin
      c_valid[k] = rob_commit_valid[k] && !rob_bcast_interrupt && !rob_bcast_flush_self;
    end
    c_any_valid = |c_valid;
  end

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      st_valid_q   <= '0;
      st_trap_q    <= '0;
      st_intr_q    <= '0;
      st_mret_q    <= '0;
      st_sret_q    <= '0;
      st_is_rvc_q  <= '0;
      st_dest_en_q <= '0;
      st_dest_fp_q <= '0;
      st_mode_q    <= PRV_M;
      st_trap_pc_q <= '0;
      st_epc_q     <= '0;
      irq_pend_q   <= 1'b0;
      for (int k = 0; k < COMMIT_WIDTH; k++) begin
        st_dest_areg_q[k] <= '0;
        st_dest_preg_q[k] <= '0;
        st_pc_q[k]        <= '0;
        st_insn_q[k]      <= '0;
        st_ld_data_q[k]   <= '0;
        st_st_data_q[k]   <= '0;
      end
      /* verilator lint_off UNUSEDLOOP */
      for (int r = 0; r < NREG; r++) st_csr_pre_q[r] <= '0;
      for (int f = 0; f < FTQ_SIZE; f++) sh_ftq_rvc_q[f] <= '0;
      for (int e = 0; e < ROB_NUM; e++) begin
        sh_insn_q[e]    <= '0;
        sh_ld_data_q[e] <= '0;
        sh_st_data_q[e] <= '0;
      end
      /* verilator lint_on UNUSEDLOOP */
    end else begin
      // Update shadow tables from predecode / dispatch / load WB / SDU
      if (pd_fire) sh_ftq_rvc_q[pd_idx] <= pd_is_rvc;
      for (int i = 0; i < DECODE_WIDTH; i++) begin
        if (dis2rob_dis_fire[i]) begin
          sh_insn_q[dis2rob_uop[i].rob_idx] <= dis2rob_uop[i].diag_val[31:0];
        end
      end
      for (int p = 0; p < LSU_LOAD_WB_WIDTH; p++) begin
        if (lsu2exe_wb_valid[p]) begin
          sh_ld_data_q[lsu2exe_wb_uop_rob_idx[p]] <= lsu2exe_wb_uop_result[p];
        end
      end
      for (int p = 0; p < LSU_SDU_COUNT; p++) begin
        if (exe2lsu_sdu_req_valid[p]) begin
          sh_st_data_q[exe2lsu_sdu_req_uop_rob_idx[p]] <= exe2lsu_sdu_req_uop_result[p];
        end
      end
      if (amo_stq_wr_v) begin
        sh_st_data_q[amo_stq_rob_idx] <= amo_stq_wdata;
      end

      // Capture retirement packet for cycle T+1 output
      st_valid_q   <= c_valid;
      st_mode_q    <= csr_status_privilege;
      st_trap_pc_q <= csr2front_trap_pc;
      st_epc_q     <= csr2front_epc;
      for (int r = 0; r < NREG; r++) st_csr_pre_q[r] <= csr_regs[r];

      if (rob_bcast_interrupt) irq_pend_q <= 1'b1;
      else if (c_any_valid)    irq_pend_q <= 1'b0;

      for (int k = 0; k < COMMIT_WIDTH; k++) begin
        st_trap_q[k]      <= c_valid[k] && (k == 0) && rob_bcast_exception;
        st_intr_q[k]      <= c_valid[k] && (k == 0) && irq_pend_q;
        st_mret_q[k]      <= c_valid[k] && (k == 0) && rob_bcast_mret;
        st_sret_q[k]      <= c_valid[k] && (k == 0) && rob_bcast_sret;
        st_dest_en_q[k]   <= rob_commit_uop_dest_en[k];
        st_dest_fp_q[k]   <= rob_commit_uop_dest_fp[k];
        st_dest_areg_q[k] <= rob_commit_uop_dest_areg[k];
        st_dest_preg_q[k] <= ren_commit_dest_preg[k];
        st_pc_q[k]        <= ftq_commit_info_resp_pc[k];
        st_insn_q[k]      <= sh_insn_q[rob_commit_uop_rob_idx[k]];
        st_is_rvc_q[k]    <= sh_ftq_rvc_q[rob_commit_uop_ftq_idx[k]][rob_commit_uop_ftq_offset[k]];
        st_ld_data_q[k]   <= sh_ld_data_q[rob_commit_uop_rob_idx[k]];
        st_st_data_q[k]   <= sh_st_data_q[rob_commit_uop_rob_idx[k]];
      end
    end
  end

  // ---- Cycle T+1 combinational RVFI packet assembly ----
  always_comb begin
    logic [XLEN_BITS-1:0] gpr_cur [32];
    logic [63:0]          ord_cur;
    logic [XLEN_BITS-1:0] mstatus_pre, mstatus_post;

    for (int r = 0; r < 32; r++) gpr_cur[r] = arch_gpr_q[r];
    ord_cur = order_q;

    rvfi_valid     = st_valid_q;
    rvfi_halt      = '0;
    rvfi_trap      = st_trap_q;
    rvfi_intr      = st_intr_q;
    rvfi_order     = '0;
    rvfi_insn      = '0;
    rvfi_mode      = '0;
    rvfi_ixl       = '0;
    rvfi_rs1_addr  = '0;
    rvfi_rs2_addr  = '0;
    rvfi_rs1_rdata = '0;
    rvfi_rs2_rdata = '0;
    rvfi_rd_addr   = '0;
    rvfi_rd_wdata  = '0;
    rvfi_pc_rdata  = '0;
    rvfi_pc_wdata  = '0;
    rvfi_mem_addr  = '0;
    rvfi_mem_rmask = '0;
    rvfi_mem_wmask = '0;
    rvfi_mem_rdata = '0;
    rvfi_mem_wdata = '0;

    mstatus_pre  = mstatus_with_sd(st_csr_pre_q[R_MSTATUS]);
    mstatus_post = mstatus_with_sd(csr_regs[R_MSTATUS]);

    rvfi_csr_mstatus_rmask = '0; rvfi_csr_mstatus_wmask = '0;
    rvfi_csr_mstatus_rdata = '0; rvfi_csr_mstatus_wdata = '0;
    rvfi_csr_misa_rmask    = '0; rvfi_csr_misa_wmask    = '0;
    rvfi_csr_misa_rdata    = '0; rvfi_csr_misa_wdata    = '0;
    rvfi_csr_medeleg_rmask = '0; rvfi_csr_medeleg_wmask = '0;
    rvfi_csr_medeleg_rdata = '0; rvfi_csr_medeleg_wdata = '0;
    rvfi_csr_mideleg_rmask = '0; rvfi_csr_mideleg_wmask = '0;
    rvfi_csr_mideleg_rdata = '0; rvfi_csr_mideleg_wdata = '0;
    rvfi_csr_mie_rmask     = '0; rvfi_csr_mie_wmask     = '0;
    rvfi_csr_mie_rdata     = '0; rvfi_csr_mie_wdata     = '0;
    rvfi_csr_mtvec_rmask   = '0; rvfi_csr_mtvec_wmask   = '0;
    rvfi_csr_mtvec_rdata   = '0; rvfi_csr_mtvec_wdata   = '0;
    rvfi_csr_mepc_rmask    = '0; rvfi_csr_mepc_wmask    = '0;
    rvfi_csr_mepc_rdata    = '0; rvfi_csr_mepc_wdata    = '0;
    rvfi_csr_mcause_rmask  = '0; rvfi_csr_mcause_wmask  = '0;
    rvfi_csr_mcause_rdata  = '0; rvfi_csr_mcause_wdata  = '0;
    rvfi_csr_mtval_rmask   = '0; rvfi_csr_mtval_wmask   = '0;
    rvfi_csr_mtval_rdata   = '0; rvfi_csr_mtval_wdata   = '0;
    rvfi_csr_mip_rmask     = '0; rvfi_csr_mip_wmask     = '0;
    rvfi_csr_mip_rdata     = '0; rvfi_csr_mip_wdata     = '0;
    rvfi_csr_stvec_rmask   = '0; rvfi_csr_stvec_wmask   = '0;
    rvfi_csr_stvec_rdata   = '0; rvfi_csr_stvec_wdata   = '0;
    rvfi_csr_sepc_rmask    = '0; rvfi_csr_sepc_wmask    = '0;
    rvfi_csr_sepc_rdata    = '0; rvfi_csr_sepc_wdata    = '0;
    rvfi_csr_scause_rmask  = '0; rvfi_csr_scause_wmask  = '0;
    rvfi_csr_scause_rdata  = '0; rvfi_csr_scause_wdata  = '0;
    rvfi_csr_stval_rmask   = '0; rvfi_csr_stval_wmask   = '0;
    rvfi_csr_stval_rdata   = '0; rvfi_csr_stval_wdata   = '0;
    rvfi_csr_satp_rmask    = '0; rvfi_csr_satp_wmask    = '0;
    rvfi_csr_satp_rdata    = '0; rvfi_csr_satp_wdata    = '0;
    rvfi_csr_fcsr_rmask    = '0; rvfi_csr_fcsr_wmask    = '0;
    rvfi_csr_fcsr_rdata    = '0; rvfi_csr_fcsr_wdata    = '0;

    for (int k = 0; k < COMMIT_WIDTH; k++) begin
      logic [31:0]          ins;
      logic [6:0]           opc, f7;
      logic [2:0]           f3;
      logic [4:0]           f5, rs1_a, rs2_a, rd_a;
      logic                 has_rs1, has_rs2, br_tkn;
      logic [XLEN_BITS-1:0] rs1_v, rs2_v, rd_v, pc_r, pc_w, imm_i, imm_s, imm_b, imm_j, va;
      logic [XLEN_BITS-1:0] wmask_val, m_addr, m_rdata, m_wdata;
      logic [MB_W-1:0]      bmask_base, m_rmask, m_wmask;
      logic [2:0]           byte_off;

      if (st_valid_q[k]) begin
        ins = st_insn_q[k];
        opc = ins[6:0];
        f3  = ins[14:12];
        f7  = ins[31:25];
        f5  = ins[31:27];
        pc_r = st_pc_q[k];

        // Source register address decode (expanded 32-bit RISC-V encoding)
        has_rs1 = 1'b0;
        has_rs2 = 1'b0;
        if (!st_trap_q[k]) begin
          case (opc)
            7'h67, 7'h03, 7'h07, 7'h13, 7'h1b, 7'h27: has_rs1 = 1'b1;
            7'h63, 7'h23, 7'h33, 7'h3b:               begin has_rs1 = 1'b1; has_rs2 = 1'b1; end
            7'h2f:                                    begin has_rs1 = 1'b1; has_rs2 = (f5 != 5'b00010); end
            7'h73: begin
              if (f3 == 3'd1 || f3 == 3'd2 || f3 == 3'd3) has_rs1 = 1'b1;
              else if (f3 == 3'd0 && f7 == 7'h09)         begin has_rs1 = 1'b1; has_rs2 = 1'b1; end
            end
            7'h53: begin
              if (f5 == 5'h1a || f5 == 5'h1e) has_rs1 = 1'b1;
            end
            default: ;
          endcase
        end
        rs1_a = has_rs1 ? ins[19:15] : 5'd0;
        rs2_a = has_rs2 ? ins[24:20] : 5'd0;
        rs1_v = (rs1_a != 5'd0) ? gpr_cur[rs1_a] : '0;
        rs2_v = (rs2_a != 5'd0) ? gpr_cur[rs2_a] : '0;

        // Destination register & value (trapping or x0 or FP dest -> rd_addr=0, rd_wdata=0)
        if (!st_trap_q[k] && st_dest_en_q[k] && !st_dest_fp_q[k] && (st_dest_areg_q[k] < 6'd32)) begin
          rd_a = st_dest_areg_q[k][4:0];
        end else begin
          rd_a = 5'd0;
        end
        rd_v = (rd_a != 5'd0) ? rvfi_rd_rdata[k] : '0;

        // Next architectural PC calculation
        imm_i = {{52{ins[31]}}, ins[31:20]};
        imm_s = {{52{ins[31]}}, ins[31:25], ins[11:7]};
        imm_b = {{51{ins[31]}}, ins[31], ins[7], ins[30:25], ins[11:8], 1'b0};
        imm_j = {{43{ins[31]}}, ins[31], ins[19:12], ins[20], ins[30:21], 1'b0};
        br_tkn = 1'b0;
        case (f3)
          3'b000: br_tkn = (rs1_v == rs2_v);
          3'b001: br_tkn = (rs1_v != rs2_v);
          3'b100: br_tkn = ($signed(rs1_v) < $signed(rs2_v));
          3'b101: br_tkn = ($signed(rs1_v) >= $signed(rs2_v));
          3'b110: br_tkn = (rs1_v < rs2_v);
          3'b111: br_tkn = (rs1_v >= rs2_v);
          default: br_tkn = 1'b0;
        endcase
        if (st_trap_q[k])                      pc_w = st_trap_pc_q;
        else if (st_mret_q[k] || st_sret_q[k]) pc_w = st_epc_q;
        else if (opc == 7'h6f)                 pc_w = pc_r + imm_j;
        else if (opc == 7'h67)                 pc_w = (rs1_v + imm_i) & ~XLEN_BITS'(1);
        else if (opc == 7'h63 && br_tkn)       pc_w = pc_r + imm_b;
        else                                   pc_w = pc_r + (st_is_rvc_q[k] ? XLEN_BITS'(2) : XLEN_BITS'(4));

        // Memory access observation (aligned 64-bit word address + byte masks + shifted data)
        m_addr  = '0;
        m_rmask = '0;
        m_wmask = '0;
        m_rdata = '0;
        m_wdata = '0;
        if (!st_trap_q[k]) begin
          case (f3[1:0])
            2'b00:   begin bmask_base = 8'h01; wmask_val = 64'h0000_0000_0000_00FF; end
            2'b01:   begin bmask_base = 8'h03; wmask_val = 64'h0000_0000_0000_FFFF; end
            2'b10:   begin bmask_base = 8'h0F; wmask_val = 64'h0000_0000_FFFF_FFFF; end
            default: begin bmask_base = 8'hFF; wmask_val = 64'hFFFF_FFFF_FFFF_FFFF; end
          endcase
          if (opc == 7'h03 || opc == 7'h07) begin
            va       = rs1_v + imm_i;
            byte_off = va[2:0];
            m_addr   = {va[XLEN_BITS-1:3], 3'b000};
            m_rmask  = bmask_base << byte_off;
            m_rdata  = (st_ld_data_q[k] & wmask_val) << {byte_off, 3'b000};
          end else if (opc == 7'h23 || opc == 7'h27) begin
            va       = rs1_v + imm_s;
            byte_off = va[2:0];
            m_addr   = {va[XLEN_BITS-1:3], 3'b000};
            m_wmask  = bmask_base << byte_off;
            m_wdata  = (st_st_data_q[k] & wmask_val) << {byte_off, 3'b000};
          end else if (opc == 7'h2f) begin
            va       = rs1_v;
            byte_off = va[2:0];
            m_addr   = {va[XLEN_BITS-1:3], 3'b000};
            if (f5 != 5'b00011) begin
              m_rmask = bmask_base << byte_off;
              m_rdata = (st_ld_data_q[k] & wmask_val) << {byte_off, 3'b000};
            end
            if ((f5 != 5'b00010) && ((f5 != 5'b00011) || (rd_v == '0))) begin
              m_wmask = bmask_base << byte_off;
              m_wdata = (st_st_data_q[k] & wmask_val) << {byte_off, 3'b000};
            end
          end
        end

        // Pack into flat RVFI output buses
        rvfi_order[k*64 +: 64]                 = ord_cur;
        rvfi_insn[k*32 +: 32]                  = ins;
        rvfi_mode[k*2 +: 2]                    = st_mode_q;
        rvfi_ixl[k*2 +: 2]                     = 2'd2;   // RV64
        rvfi_rs1_addr[k*5 +: 5]                = rs1_a;
        rvfi_rs2_addr[k*5 +: 5]                = rs2_a;
        rvfi_rs1_rdata[k*XLEN_BITS +: XLEN_BITS] = rs1_v;
        rvfi_rs2_rdata[k*XLEN_BITS +: XLEN_BITS] = rs2_v;
        rvfi_rd_addr[k*5 +: 5]                 = rd_a;
        rvfi_rd_wdata[k*XLEN_BITS +: XLEN_BITS]  = rd_v;
        rvfi_pc_rdata[k*XLEN_BITS +: XLEN_BITS]  = pc_r;
        rvfi_pc_wdata[k*XLEN_BITS +: XLEN_BITS]  = pc_w;
        rvfi_mem_addr[k*XLEN_BITS +: XLEN_BITS]  = m_addr;
        rvfi_mem_rmask[k*MB_W +: MB_W]         = m_rmask;
        rvfi_mem_wmask[k*MB_W +: MB_W]         = m_wmask;
        rvfi_mem_rdata[k*XLEN_BITS +: XLEN_BITS] = m_rdata;
        rvfi_mem_wdata[k*XLEN_BITS +: XLEN_BITS] = m_wdata;

        // CSR channels (slot 0 carries pre -> post transition; slots >0 carry post -> post)
        rvfi_csr_mstatus_rmask[k*XLEN_BITS +: XLEN_BITS] = ALL_ONES;
        rvfi_csr_mstatus_wmask[k*XLEN_BITS +: XLEN_BITS] = ALL_ONES;
        rvfi_csr_mstatus_rdata[k*XLEN_BITS +: XLEN_BITS] = (k == 0) ? mstatus_pre : mstatus_post;
        rvfi_csr_mstatus_wdata[k*XLEN_BITS +: XLEN_BITS] = mstatus_post;

        rvfi_csr_misa_rmask[k*XLEN_BITS +: XLEN_BITS]    = ALL_ONES;
        rvfi_csr_misa_wmask[k*XLEN_BITS +: XLEN_BITS]    = ALL_ONES;
        rvfi_csr_misa_rdata[k*XLEN_BITS +: XLEN_BITS]    = (k == 0) ? st_csr_pre_q[R_MISA] : csr_regs[R_MISA];
        rvfi_csr_misa_wdata[k*XLEN_BITS +: XLEN_BITS]    = csr_regs[R_MISA];

        rvfi_csr_medeleg_rmask[k*XLEN_BITS +: XLEN_BITS] = ALL_ONES;
        rvfi_csr_medeleg_wmask[k*XLEN_BITS +: XLEN_BITS] = ALL_ONES;
        rvfi_csr_medeleg_rdata[k*XLEN_BITS +: XLEN_BITS] = (k == 0) ? st_csr_pre_q[R_MEDELEG] : csr_regs[R_MEDELEG];
        rvfi_csr_medeleg_wdata[k*XLEN_BITS +: XLEN_BITS] = csr_regs[R_MEDELEG];

        rvfi_csr_mideleg_rmask[k*XLEN_BITS +: XLEN_BITS] = ALL_ONES;
        rvfi_csr_mideleg_wmask[k*XLEN_BITS +: XLEN_BITS] = ALL_ONES;
        rvfi_csr_mideleg_rdata[k*XLEN_BITS +: XLEN_BITS] = (k == 0) ? st_csr_pre_q[R_MIDELEG] : csr_regs[R_MIDELEG];
        rvfi_csr_mideleg_wdata[k*XLEN_BITS +: XLEN_BITS] = csr_regs[R_MIDELEG];

        rvfi_csr_mie_rmask[k*XLEN_BITS +: XLEN_BITS]     = ALL_ONES;
        rvfi_csr_mie_wmask[k*XLEN_BITS +: XLEN_BITS]     = ALL_ONES;
        rvfi_csr_mie_rdata[k*XLEN_BITS +: XLEN_BITS]     = (k == 0) ? st_csr_pre_q[R_MIE] : csr_regs[R_MIE];
        rvfi_csr_mie_wdata[k*XLEN_BITS +: XLEN_BITS]     = csr_regs[R_MIE];

        rvfi_csr_mtvec_rmask[k*XLEN_BITS +: XLEN_BITS]   = ALL_ONES;
        rvfi_csr_mtvec_wmask[k*XLEN_BITS +: XLEN_BITS]   = ALL_ONES;
        rvfi_csr_mtvec_rdata[k*XLEN_BITS +: XLEN_BITS]   = (k == 0) ? st_csr_pre_q[R_MTVEC] : csr_regs[R_MTVEC];
        rvfi_csr_mtvec_wdata[k*XLEN_BITS +: XLEN_BITS]   = csr_regs[R_MTVEC];

        rvfi_csr_mepc_rmask[k*XLEN_BITS +: XLEN_BITS]    = ALL_ONES;
        rvfi_csr_mepc_wmask[k*XLEN_BITS +: XLEN_BITS]    = ALL_ONES;
        rvfi_csr_mepc_rdata[k*XLEN_BITS +: XLEN_BITS]    = (k == 0) ? st_csr_pre_q[R_MEPC] : csr_regs[R_MEPC];
        rvfi_csr_mepc_wdata[k*XLEN_BITS +: XLEN_BITS]    = csr_regs[R_MEPC];

        rvfi_csr_mcause_rmask[k*XLEN_BITS +: XLEN_BITS]  = ALL_ONES;
        rvfi_csr_mcause_wmask[k*XLEN_BITS +: XLEN_BITS]  = ALL_ONES;
        rvfi_csr_mcause_rdata[k*XLEN_BITS +: XLEN_BITS]  = (k == 0) ? st_csr_pre_q[R_MCAUSE] : csr_regs[R_MCAUSE];
        rvfi_csr_mcause_wdata[k*XLEN_BITS +: XLEN_BITS]  = csr_regs[R_MCAUSE];

        rvfi_csr_mtval_rmask[k*XLEN_BITS +: XLEN_BITS]   = ALL_ONES;
        rvfi_csr_mtval_wmask[k*XLEN_BITS +: XLEN_BITS]   = ALL_ONES;
        rvfi_csr_mtval_rdata[k*XLEN_BITS +: XLEN_BITS]   = (k == 0) ? st_csr_pre_q[R_MTVAL] : csr_regs[R_MTVAL];
        rvfi_csr_mtval_wdata[k*XLEN_BITS +: XLEN_BITS]   = csr_regs[R_MTVAL];

        rvfi_csr_mip_rmask[k*XLEN_BITS +: XLEN_BITS]     = ALL_ONES;
        rvfi_csr_mip_wmask[k*XLEN_BITS +: XLEN_BITS]     = ALL_ONES;
        rvfi_csr_mip_rdata[k*XLEN_BITS +: XLEN_BITS]     = (k == 0) ? st_csr_pre_q[R_MIP] : csr_regs[R_MIP];
        rvfi_csr_mip_wdata[k*XLEN_BITS +: XLEN_BITS]     = csr_regs[R_MIP];

        rvfi_csr_stvec_rmask[k*XLEN_BITS +: XLEN_BITS]   = ALL_ONES;
        rvfi_csr_stvec_wmask[k*XLEN_BITS +: XLEN_BITS]   = ALL_ONES;
        rvfi_csr_stvec_rdata[k*XLEN_BITS +: XLEN_BITS]   = (k == 0) ? st_csr_pre_q[R_STVEC] : csr_regs[R_STVEC];
        rvfi_csr_stvec_wdata[k*XLEN_BITS +: XLEN_BITS]   = csr_regs[R_STVEC];

        rvfi_csr_sepc_rmask[k*XLEN_BITS +: XLEN_BITS]    = ALL_ONES;
        rvfi_csr_sepc_wmask[k*XLEN_BITS +: XLEN_BITS]    = ALL_ONES;
        rvfi_csr_sepc_rdata[k*XLEN_BITS +: XLEN_BITS]    = (k == 0) ? st_csr_pre_q[R_SEPC] : csr_regs[R_SEPC];
        rvfi_csr_sepc_wdata[k*XLEN_BITS +: XLEN_BITS]    = csr_regs[R_SEPC];

        rvfi_csr_scause_rmask[k*XLEN_BITS +: XLEN_BITS]  = ALL_ONES;
        rvfi_csr_scause_wmask[k*XLEN_BITS +: XLEN_BITS]  = ALL_ONES;
        rvfi_csr_scause_rdata[k*XLEN_BITS +: XLEN_BITS]  = (k == 0) ? st_csr_pre_q[R_SCAUSE] : csr_regs[R_SCAUSE];
        rvfi_csr_scause_wdata[k*XLEN_BITS +: XLEN_BITS]  = csr_regs[R_SCAUSE];

        rvfi_csr_stval_rmask[k*XLEN_BITS +: XLEN_BITS]   = ALL_ONES;
        rvfi_csr_stval_wmask[k*XLEN_BITS +: XLEN_BITS]   = ALL_ONES;
        rvfi_csr_stval_rdata[k*XLEN_BITS +: XLEN_BITS]   = (k == 0) ? st_csr_pre_q[R_STVAL] : csr_regs[R_STVAL];
        rvfi_csr_stval_wdata[k*XLEN_BITS +: XLEN_BITS]   = csr_regs[R_STVAL];

        rvfi_csr_satp_rmask[k*XLEN_BITS +: XLEN_BITS]    = ALL_ONES;
        rvfi_csr_satp_wmask[k*XLEN_BITS +: XLEN_BITS]    = ALL_ONES;
        rvfi_csr_satp_rdata[k*XLEN_BITS +: XLEN_BITS]    = (k == 0) ? st_csr_pre_q[R_SATP] : csr_regs[R_SATP];
        rvfi_csr_satp_wdata[k*XLEN_BITS +: XLEN_BITS]    = csr_regs[R_SATP];

        rvfi_csr_fcsr_rmask[k*XLEN_BITS +: XLEN_BITS]    = ALL_ONES;
        rvfi_csr_fcsr_wmask[k*XLEN_BITS +: XLEN_BITS]    = ALL_ONES;
        rvfi_csr_fcsr_rdata[k*XLEN_BITS +: XLEN_BITS]    = (k == 0) ? st_csr_pre_q[R_FCSR] : csr_regs[R_FCSR];
        rvfi_csr_fcsr_wdata[k*XLEN_BITS +: XLEN_BITS]    = csr_regs[R_FCSR];

        // Advance sequential architectural shadow state for subsequent slots
        if (rd_a != 5'd0) gpr_cur[rd_a] = rd_v;
        ord_cur = ord_cur + 64'd1;
      end
    end

    for (int r = 0; r < 32; r++) arch_gpr_d[r] = gpr_cur[r];
    order_d = ord_cur;
  end

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      order_q <= 64'd0;
      for (int r = 0; r < 32; r++) arch_gpr_q[r] <= '0;
    end else begin
      order_q <= order_d;
      for (int r = 0; r < 32; r++) arch_gpr_q[r] <= arch_gpr_d[r];
    end
  end

  // Sink unused CSR indices (mscratch/sscratch/mhartid not in the 16-CSR port subset)
  logic unused_ok;
  assign unused_ok = &{1'b0, st_csr_pre_q[R_MSCRATCH], st_csr_pre_q[R_SSCRATCH], st_csr_pre_q[R_MHARTID],
                       csr_regs[R_MSCRATCH], csr_regs[R_SSCRATCH], csr_regs[R_MHARTID]};

endmodule
`endif
`endif

`default_nettype wire
