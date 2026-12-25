// Ref: back-end/Exu/Csr.cpp  Csr::comb_exception / comb_csr_write / comb_interrupt_inject / seq
`default_nettype none

// The CSR registers. Per-register write merge, lowest to highest priority:
// hold < trap/xRET < committed CSR write < interrupt inject (mip only).
// Unified D12.1 / D13.1 / D13.2 / G06 semantics:
//   - Standard CSRs (D12.1): WCMD_S/WCMD_C RMW operates on stored software state regs_q (excluding ext SEIP pin).
//   - mstatus/sstatus (D13.1/D13.2/Zfinx): WPRI bits 0/4, hardwired-0 FS[14:13] (Zfinx), RO-0 XS[16:15], and RO-0
//     VS[10:9] are masked out; SD (bit 31) is always 0.
//   - 64-bit machine counters (G06):
//       * mcycle/mcycleh increment by 1 every cycle unless an explicit CSR write targets mcycle or mcycleh.
//       * minstret/minstreth increment by retire_cnt (0..8) unless an explicit CSR write targets minstret or minstreth.
//         Invariant: ROB commits CSR instructions alone via single_commit (rob2csr_commit fires in the same cycle),
//         so suppressing the entire retire_cnt on wr_minstret | wr_minstreth exactly suppresses the writing CSR's +1.
//       * Counter CSRRS/CSRRC(I) RMW uses commit_old_val (execute-time csr2exe_rdata staged in csr_wbuf), ensuring
//         atomic Zicsr RMW semantics on free-running mcycle/mcycleh (rd and RMW base use the identical snapshot X).
module csr_regfile
  import csr_pkg::*;
(
  input  logic                    clk,
  input  logic                    rst_n,
  // trap / xRET write requests
  input  logic                    trap_wr_en  [NREG],
  input  logic [31:0]             trap_wr_val [NREG],
  // committed CSR write (raw operand + cmd + execute-time read snapshot for atomic counter RMW)
  input  logic                    commit_fire,
  input  logic [11:0]             commit_idx,
  input  logic [31:0]             commit_wdata,
  input  logic [1:0]              commit_wcmd,
  input  logic [31:0]             commit_old_val,
  // retired non-trapping instruction count from ROB (0..COMMIT_WIDTH)
  input  logic [RETIRE_CNT_W-1:0] retire_cnt,
  // interrupt inject (peripheral model)
  input  logic                    inj_external_valid,
  input  logic                    inj_external,
  input  logic                    inj_supervisor_external_valid,
  input  logic                    inj_supervisor_external,
  input  logic                    inj_timer_valid,
  input  logic                    inj_timer,
  output logic [31:0]             regs [NREG]
);

  logic [NENT-1:0] hit;
  for (genvar e = 0; e < NENT; e++) begin : g_hit
    assign hit[e] = commit_fire & (commit_idx == ENT_ADDR[e]);
  end

  logic [31:0] regs_q [NREG];
  logic [31:0] regs_d [NREG];

  // ---- 64-bit machine counters: mcycle/mcycleh (0xB00/0xB80) and minstret/minstreth (0xB02/0xB82) ----
  logic        wr_mcycle, wr_mcycleh, wr_minstret, wr_minstreth;
  logic [31:0] ctr_rmw_wdata;
  logic [63:0] mcycle_full, mcycle_inc, mcycle_nxt;
  logic [63:0] minstret_full, minstret_inc, minstret_nxt;

  always_comb begin
    wr_mcycle    = hit[E_MCYCLE];
    wr_mcycleh   = hit[E_MCYCLEH];
    wr_minstret  = hit[E_MINSTRET];
    wr_minstreth = hit[E_MINSTRETH];

    // Atomic Zicsr RMW for counters using the execute-time snapshot (commit_old_val == rd value)
    ctr_rmw_wdata = commit_wdata;
    case (commit_wcmd)
      WCMD_S:  ctr_rmw_wdata = commit_old_val | commit_wdata;
      WCMD_C:  ctr_rmw_wdata = commit_old_val & ~commit_wdata;
      default: ctr_rmw_wdata = commit_wdata;
    endcase

    mcycle_full = {regs_q[R_MCYCLEH], regs_q[R_MCYCLE]};
    mcycle_inc  = mcycle_full + 64'd1;
    if (wr_mcycle) begin
      mcycle_nxt = {regs_q[R_MCYCLEH], ctr_rmw_wdata};
    end else if (wr_mcycleh) begin
      mcycle_nxt = {ctr_rmw_wdata, regs_q[R_MCYCLE]};
    end else begin
      mcycle_nxt = mcycle_inc;
    end

    minstret_full = {regs_q[R_MINSTRETH], regs_q[R_MINSTRET]};
    minstret_inc  = minstret_full + {{(64 - RETIRE_CNT_W){1'b0}}, retire_cnt};
    if (wr_minstret) begin
      minstret_nxt = {regs_q[R_MINSTRETH], ctr_rmw_wdata};
    end else if (wr_minstreth) begin
      minstret_nxt = {ctr_rmw_wdata, regs_q[R_MINSTRET]};
    end else begin
      minstret_nxt = minstret_inc;
    end
  end

  for (genvar r = 0; r < NREG; r++) begin : g_reg
    logic regs_we;

    if (r == R_MCYCLE) begin : g_mcycle
      assign regs_we   = 1'b1;
      assign regs_d[r] = mcycle_nxt[31:0];
      assign regs[r]   = regs_q[r];
    end else if (r == R_MCYCLEH) begin : g_mcycleh
      assign regs_we   = wr_mcycleh | (~wr_mcycle & (&regs_q[R_MCYCLE]));
      assign regs_d[r] = mcycle_nxt[63:32];
      assign regs[r]   = regs_q[r];
    end else if (r == R_MINSTRET) begin : g_minstret
      assign regs_we   = wr_minstret | (~wr_minstreth & (|retire_cnt));
      assign regs_d[r] = minstret_nxt[31:0];
      assign regs[r]   = regs_q[r];
    end else if (r == R_MINSTRETH) begin : g_minstreth
      assign regs_we   = wr_minstreth | (~wr_minstret & (|retire_cnt));
      assign regs_d[r] = minstret_nxt[63:32];
      assign regs[r]   = regs_q[r];
    end else begin : g_std_csr
      // committed write: the matching table entries that target this register supply the write mask
      logic        commit_hit;
      logic [31:0] commit_mask;
      always_comb begin
        commit_hit  = 1'b0;
        commit_mask = 32'd0;
        for (int e = 0; e < NENT; e++) begin
          if (ENT_REG[e] == r) begin
            commit_hit  = commit_hit | hit[e];
            // sie / sip: only the delegated bits are writable
            commit_mask = commit_mask
                        | (ENT_WMASK[e] & (ENT_DELEG[e] ? regs_q[R_MIDELEG] : ALL_ONES) & {32{hit[e]}});
          end
        end
      end

      logic [31:0] rmw_wdata;
      logic [31:0] merged;
      always_comb begin
        rmw_wdata = commit_wdata;
        case (commit_wcmd)
          WCMD_S:  rmw_wdata = regs_q[r] | commit_wdata;
          WCMD_C:  rmw_wdata = regs_q[r] & ~commit_wdata;
          default: rmw_wdata = commit_wdata;
        endcase
        merged = regs_q[r];
        if (trap_wr_en[r]) merged = trap_wr_val[r];
        if (commit_hit)    merged = (regs_q[r] & ~commit_mask) | (rmw_wdata & commit_mask);
      end

      if (r == R_MIP) begin : g_mip
        logic seip_ext_q;
        always_ff @(posedge clk) begin
          if (!rst_n)                             seip_ext_q <= 1'b0;
          else if (inj_supervisor_external_valid) seip_ext_q <= inj_supervisor_external;
        end
        assign regs_we = trap_wr_en[r] | commit_hit | inj_external_valid | inj_timer_valid;
        always_comb begin
          regs_d[r] = merged;
          if (inj_external_valid) regs_d[r][MIP_MEIP] = inj_external;
          if (inj_timer_valid)    regs_d[r][MIP_MTIP] = inj_timer;
        end
        assign regs[r] = regs_q[r] | (seip_ext_q ? (32'd1 << MIP_SEIP) : 32'd0);
      end else if (r == R_MTVEC || r == R_STVEC) begin : g_tvec
        assign regs_we = trap_wr_en[r] | commit_hit;
        always_comb begin
          regs_d[r] = merged;
          if (commit_hit && merged[1]) regs_d[r][1:0] = 2'b00;
        end
        assign regs[r] = regs_q[r];
      end else if (r == R_MSTATUS) begin : g_mstatus
        assign regs_we = trap_wr_en[r] | commit_hit;
        always_comb begin
          regs_d[r] = merged;
          if (commit_hit && (merged[MSTATUS_MPP +: 2] == 2'b10)) regs_d[r][MSTATUS_MPP +: 2] = PRV_U;
          // FS/XS/VS are all hardwired 2'b00 under Zfinx (MISA.F=0), so SD is always 0.
          regs_d[r][MSTATUS_SD] = 1'b0;
        end
        assign regs[r] = regs_q[r];
      end else begin : g_other
        assign regs_we   = trap_wr_en[r] | commit_hit;
        assign regs_d[r] = merged;
        assign regs[r]   = regs_q[r];
      end
    end

    always_ff @(posedge clk) begin
      if (!rst_n) regs_q[r] <= (r == R_MISA) ? MISA_RESET : 32'd0;
      else if (regs_we) regs_q[r] <= regs_d[r];
    end
  end

endmodule

`default_nettype wire
