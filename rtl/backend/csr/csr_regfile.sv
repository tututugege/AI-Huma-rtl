// Ref: back-end/Exu/Csr.cpp  Csr::comb_exception / comb_csr_write / comb_interrupt_inject / seq
`default_nettype none

// The CSR registers. Per-register write merge, lowest to highest priority:
// hold < trap/xRET < committed CSR write < interrupt inject (mip only).
module csr_regfile
  import csr_pkg::*;
  import ttg_cfg_pkg::*;
(
  input  logic        clk,
  input  logic        rst_n,
  // trap / xRET write requests
  input  logic        trap_wr_en  [NREG],
  input  logic [XLEN_BITS-1:0] trap_wr_val [NREG],
  input  logic        tval_en,
  // committed CSR write
  input  logic        commit_fire,
  input  logic [11:0] commit_idx,
  input  logic [XLEN_BITS-1:0] commit_wdata,
  // F/D: exception flags accrued by the committing instructions, and "an instruction made FS Dirty"
  input  logic [4:0]  fflags_acc,
  input  logic        fs_dirty,
  // Zicntr + Sstc + Sscofpmf: non-trapping retire count (0..8), CLINT live mtime, HPM overflow pulse
  input  logic [3:0]  retire_cnt,
  input  logic [63:0] clint_mtime,
  input  logic        lcofi_pulse,
  // interrupt inject (peripheral model / CLINT / PLIC)
  input  logic        inj_software_valid,
  input  logic        inj_software,
  input  logic        inj_external_valid,
  input  logic        inj_external,
  input  logic        inj_supervisor_external_valid,
  input  logic        inj_supervisor_external,
  input  logic        inj_timer_valid,
  input  logic        inj_timer,
  output logic [XLEN_BITS-1:0] regs     [NREG],  // effective view (mip.SEIP == seip_sw | seip_ext_q)
  output logic [XLEN_BITS-1:0] regs_raw [NREG]   // raw stored view (mip.SEIP == seip_sw only, for RMW, D12)
);

  // satp: rv64 implements Bare (0) and Sv39 (8) only; a write of any other mode has no effect
  logic satp_wr_ok;
  assign satp_wr_ok = (commit_wdata[XLEN_BITS-1 -: 4] == 4'd0)
                    | (commit_wdata[XLEN_BITS-1 -: 4] == 4'd8);

  logic [NENT-1:0] hit;
  for (genvar e = 0; e < NENT; e++) begin : g_hit
    assign hit[e] = commit_fire & (commit_idx == ENT_ADDR[e]);
  end

  // a committed write of fflags / frm / fcsr, and Sstc STCE-set transition on menvcfg
  logic fcsr_wr, menvcfg_stce_set;
  always_comb begin
    fcsr_wr          = 1'b0;
    menvcfg_stce_set = 1'b0;
    for (int e = 0; e < NENT; e++) begin
      if (ENT_REG[e] == R_FCSR)    fcsr_wr          = fcsr_wr | hit[e];
      if (ENT_REG[e] == R_MENVCFG) menvcfg_stce_set = menvcfg_stce_set | (hit[e] & commit_wdata[MENVCFG_STCE]);
    end
  end
  logic [XLEN_BITS-1:0] regs_q [NREG];
  logic [XLEN_BITS-1:0] regs_d [NREG];
  logic                 seip_ext_q;   // D12: external SEIP line (PLIC/XPS_INTC), separate from sw bit regs_q[R_MIP][9]
  logic                 stip_hw_q;    // Sstc: 1-cycle registered (regs_q[R_MTIME] >= regs_q[R_STIMECMP])

  // Zero-FF 8x8b carry-select incrementers (max 8b carry chain -> <0.48 ns reg2reg even under RVT area opt)
  function automatic logic [63:0] inc64_csel(input logic [63:0] x);
    logic [6:0]  all1;
    logic [7:0]  cin;
    logic [63:0] y;
    for (int k = 0; k < 7; k++) all1[k] = &x[k*8 +: 8];
    cin[0] = 1'b1;
    for (int k = 1; k < 8; k++) cin[k] = cin[k-1] & all1[k-1];
    for (int k = 0; k < 8; k++) y[k*8 +: 8] = cin[k] ? (x[k*8 +: 8] + 8'd1) : x[k*8 +: 8];
    return y;
  endfunction

  function automatic logic [59:0] inc60_csel(input logic [59:0] x);
    logic [6:0]  all1;
    logic [7:0]  cin;
    logic [59:0] y;
    for (int k = 0; k < 7; k++) all1[k] = &x[k*8 +: 8];
    cin[0] = 1'b1;
    for (int k = 1; k < 8; k++) cin[k] = cin[k-1] & all1[k-1];
    for (int k = 0; k < 7; k++) y[k*8 +: 8] = cin[k] ? (x[k*8 +: 8] + 8'd1) : x[k*8 +: 8];
    y[59:56] = cin[7] ? (x[59:56] + 4'd1) : x[59:56];
    return y;
  endfunction

  logic [XLEN_BITS-1:0] mcycle_inc;
  logic [4:0]           minstret_lo_sum;
  logic [XLEN_BITS-5:0] minstret_hi_p1;
  logic [XLEN_BITS-1:0] minstret_inc;
  assign mcycle_inc      = inc64_csel(regs_q[R_MCYCLE]);
  assign minstret_hi_p1  = inc60_csel(regs_q[R_MINSTRET][XLEN_BITS-1:4]);
  assign minstret_lo_sum = {1'b0, regs_q[R_MINSTRET][3:0]} + {1'b0, retire_cnt};
  assign minstret_inc    = {minstret_lo_sum[4] ? minstret_hi_p1 : regs_q[R_MINSTRET][XLEN_BITS-1:4],
                            minstret_lo_sum[3:0]};

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      seip_ext_q <= 1'b0;
      stip_hw_q  <= 1'b0;
    end else begin
      if (inj_supervisor_external_valid) seip_ext_q <= inj_supervisor_external;
      stip_hw_q <= (regs_q[R_MTIME] >= regs_q[R_STIMECMP]);
    end
  end

  assign regs_raw = regs_q;
  for (genvar ro = 0; ro < NREG; ro++) begin : g_out
    if (ro == R_MIP) begin : g_mip_out
      always_comb begin
        regs[ro] = regs_q[ro] | (XLEN_BITS'(seip_ext_q) << MIP_SEIP);
        if (regs_q[R_MENVCFG][MENVCFG_STCE]) regs[ro][MIP_STIP] = stip_hw_q;
      end
    end else begin : g_norm_out
      assign regs[ro] = regs_q[ro];
    end
  end

  for (genvar r = 0; r < NREG; r++) begin : g_reg
    if (r == R_MTIME) begin : g_mtime
      // 1-cycle registered mirror of external clint_mtime (0 combinational input path into csr)
      assign regs_d[r] = XLEN_BITS'(clint_mtime);
      always_ff @(posedge clk) begin
        if (!rst_n) regs_q[r] <= '0;
        else        regs_q[r] <= regs_d[r];
      end
    end else begin : g_std
      // committed write: the matching table entries that target this register supply the write mask
      logic        commit_hit;
      logic [XLEN_BITS-1:0] commit_mask;
      logic [XLEN_BITS-1:0] commit_bits;   // the written value positioned inside the register (frm: shifted)
      always_comb begin
        commit_hit  = 1'b0;
        commit_mask = '0;
        commit_bits = '0;
        for (int e = 0; e < NENT; e++) begin
          if (ENT_REG[e] == r) begin
            commit_hit  = commit_hit | (hit[e] & ((r != R_SATP) | satp_wr_ok));
            // sie / sip: only the delegated bits are writable
            commit_mask = commit_mask
                        | (((ENT_WMASK[e] & (ENT_DELEG[e] ? regs_q[R_MIDELEG] : ALL_ONES)) << ENT_SHIFT[e])
                           & {XLEN_BITS{hit[e]}});
            commit_bits = commit_bits | ((commit_wdata << ENT_SHIFT[e]) & {XLEN_BITS{hit[e]}});
          end
        end
        // Sstc: when menvcfg.STCE == 1, mip.STIP is read-only to software
        if (r == R_MIP && regs_q[R_MENVCFG][MENVCFG_STCE]) commit_mask[MIP_STIP] = 1'b0;
      end

      logic        regs_we;
      logic [XLEN_BITS-1:0] merged;
      always_comb begin
        if (r == R_MTVAL || r == R_STVAL) begin
          // Fold tval_en into D-pin mux so late rob_bcast_trap_val avoids a cross-hierarchy AND2 gate.
          merged = ({XLEN_BITS{trap_wr_en[r] & ~commit_hit & tval_en}} & trap_wr_val[r])
                 | ({XLEN_BITS{commit_hit}}                            & commit_bits)
                 | ({XLEN_BITS{~trap_wr_en[r] & ~commit_hit}}          & regs_q[r]);
        end else begin
          merged = regs_q[r];
          if (trap_wr_en[r]) merged = trap_wr_val[r];
          if (commit_hit)    merged = (regs_q[r] & ~commit_mask) | (commit_bits & commit_mask);
        end
        // F/D: flags accrue into fcsr (never in the cycle of a CSR write: a CSR instruction commits alone);
        // an FP instruction, or a write of fflags / frm / fcsr, leaves FS Dirty
        if (r == R_FCSR)    merged[4:0] = merged[4:0] | fflags_acc;
        if (r == R_MSTATUS && (fs_dirty || fcsr_wr)) merged[MSTATUS_FS +: 2] = 2'b11;
        // D14: mstatus.MPP == 2'b10 (reserved) always legalizes to 2'b00 (U), matching native Spike
        if (r == R_MSTATUS && (merged[MSTATUS_MPP +: 2] == 2'b10)) merged[MSTATUS_MPP +: 2] = PRV_U;
      end

      if (r == R_MIP) begin : g_mip
        // D12 + Sstc + Sscofpmf: seip_ext_q separate; STCE=1 clears sw stip; lcofi_pulse latches LCOFIP(13)
        assign regs_we = trap_wr_en[r] | commit_hit | menvcfg_stce_set | lcofi_pulse |
                         inj_software_valid | inj_external_valid | inj_timer_valid;
        always_comb begin
          regs_d[r] = merged;
          if (menvcfg_stce_set || regs_q[R_MENVCFG][MENVCFG_STCE]) regs_d[r][MIP_STIP] = 1'b0;
          if (inj_software_valid) regs_d[r][MIP_MSIP] = inj_software;
          if (inj_external_valid) regs_d[r][MIP_MEIP] = inj_external;
          if (inj_timer_valid)    regs_d[r][MIP_MTIP] = inj_timer;
          if (lcofi_pulse)        regs_d[r][MIP_LCOFIP] = 1'b1;
        end
      end else if (r == R_MCYCLE) begin : g_mcycle
        assign regs_we   = commit_hit | !regs_q[R_MCOUNTINHIBIT][0];
        assign regs_d[r] = commit_hit ? merged : mcycle_inc;
      end else if (r == R_MINSTRET) begin : g_minstret
        assign regs_we   = commit_hit | (!regs_q[R_MCOUNTINHIBIT][2] && (|retire_cnt));
        assign regs_d[r] = commit_hit ? merged : minstret_inc;
      end else begin : g_other
        assign regs_we   = trap_wr_en[r] | commit_hit | (r == R_FCSR && (|fflags_acc))
                         | (r == R_MSTATUS && (fs_dirty || fcsr_wr));
        assign regs_d[r] = merged;
      end

      always_ff @(posedge clk) begin
        if (!rst_n) regs_q[r] <= (r == R_MISA) ? MISA_RESET : (r == R_MSTATUS) ? MSTATUS_RESET : '0;
        else if (regs_we) regs_q[r] <= regs_d[r];
      end
    end
  end

endmodule

`default_nettype wire
