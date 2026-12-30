// Ref: back-end/Exu/include/Fu.h  FuKind::FDIV (ITER: one instruction at a time, latency by operation and format)
`default_nettype none

// The F/D divide / square-root unit:
//   SYNTH_FPU = 1 (default): iterative synthesizable fp_div_core (3 bits/cycle).
//   SYNTH_FPU = 0 (-DFAST_DPI_FPU, sim only): DPI SoftFloat via fp_core at accept + held result registers.
module fp_div_unit
  import ttg_cfg_pkg::*;
  import fp_pkg::*;
#(
`ifdef SYNTHESIS
  parameter bit SYNTH_FPU = 1'b1
`elsif FAST_DPI_FPU
  parameter bit SYNTH_FPU = 1'b0
`else
  parameter bit SYNTH_FPU = 1'b1
`endif
) (
  input  logic                       clk,
  input  logic                       rst_n,
  input  logic                       en,
  input  logic                       flush_all,
  input  logic                       flush_br,
  input  logic [ROB_IDX_WIDTH-1:0]   flush_rob_idx,
  input  logic                       flush_rob_flag,
  input  logic [2:0]                 func3,
  input  logic [6:0]                 func7,
  input  logic [31:0]                imm,
  input  logic [XLEN_BITS-1:0]       src1_rdata,
  input  logic [63:0]                fsrc1,
  input  logic [63:0]                fsrc2,
  input  logic [63:0]                fsrc3,
  input  logic [2:0]                 frm,
  input  logic [ROB_IDX_WIDTH-1:0]   rob_idx,
  input  logic                       rob_flag,
  input  logic [PRF_IDX_WIDTH-1:0]   dest_preg,
  input  logic                       dest_en,
  output logic                       complete,
  output logic [63:0]                fresult,
  output logic [4:0]                 fflags,
  output logic                       illegal,
  output logic [ROB_IDX_WIDTH-1:0]   done_rob_idx,
  output logic                       done_rob_flag,
  output logic [PRF_IDX_WIDTH-1:0]   done_dest_preg,
  output logic                       done_dest_en,
  // EXP-121: FDIV next-cycle live bypass & pure-FF bank write accounting
  output logic                       wb_next,
  output logic                       due_now_fp,
  output logic [1:0]                 due_now_bank,
  output logic                       due_next_fp,
  output logic [1:0]                 due_next_bank
);

  localparam int EXTRA_MIN_S = ((FP_FDIV_S_LAT - 16) < (FP_FSQRT_S_LAT - 13))
                               ? (FP_FDIV_S_LAT - 16) : (FP_FSQRT_S_LAT - 13);
  localparam int EXTRA_MIN_D = ((FP_FDIV_D_LAT - 31) < (FP_FSQRT_D_LAT - 27))
                               ? (FP_FDIV_D_LAT - 31) : (FP_FSQRT_D_LAT - 27);
  localparam int EXTRA       = (EXTRA_MIN_S < EXTRA_MIN_D) ? EXTRA_MIN_S : EXTRA_MIN_D;

`ifndef SYNTHESIS
  if (SYNTH_FPU) begin : g_lat_check
    if (FP_FDIV_S_LAT < 16) begin : g_lat_fdiv_s
      $error("fp_div_unit: FP_FDIV_S_LAT=%0d < native 16", FP_FDIV_S_LAT);
    end
    if (FP_FSQRT_S_LAT < 13) begin : g_lat_fsqrt_s
      $error("fp_div_unit: FP_FSQRT_S_LAT=%0d < native 13", FP_FSQRT_S_LAT);
    end
    if (FP_FDIV_D_LAT < 31) begin : g_lat_fdiv_d
      $error("fp_div_unit: FP_FDIV_D_LAT=%0d < native 31", FP_FDIV_D_LAT);
    end
    if (FP_FSQRT_D_LAT < 27) begin : g_lat_fsqrt_d
      $error("fp_div_unit: FP_FSQRT_D_LAT=%0d < native 27", FP_FSQRT_D_LAT);
    end
  end
`endif

  logic accept, due_now_raw, due_next_raw;
  /* verilator lint_off UNUSEDSIGNAL */   // waiver: run used when SYNTH_FPU=1; wb_in2 unused by FDIV
  logic run, unused_wb_in2;
  /* verilator lint_on UNUSEDSIGNAL */

  exu_iter_ctl #(.CW(FP_LAT_W)) u_ctl (
    .clk(clk), .rst_n(rst_n), .flush_all(flush_all), .flush_br(flush_br),
    .flush_rob_idx(flush_rob_idx), .flush_rob_flag(flush_rob_flag),
    .en(en), .en_rob_idx(rob_idx), .en_rob_flag(rob_flag),
    .lat_m1(FP_LAT_W'(fp_div_latency(func7) - 1)),
    .accept(accept), .run(run), .complete(complete), .wb_next(wb_next), .wb_in2(unused_wb_in2),
    .due_now_raw(due_now_raw), .due_next_raw(due_next_raw), .done_rob_flag(done_rob_flag)
  );

  if (!SYNTH_FPU) begin : g_dpi
    logic [63:0] res, res_q;
    logic [4:0]  flags, flags_q;
    logic        bad, bad_q;
    fp_core u_core (
      .func3(func3), .imm(imm), .int_src(src1_rdata), .fsrc1(fsrc1), .fsrc2(fsrc2), .fsrc3(fsrc3), .frm(frm),
      .result(res), .fflags(flags), .illegal(bad)
    );
    always_comb begin
      fresult = res_q;
      fflags  = flags_q;
      illegal = bad_q;
    end
    always_ff @(posedge clk) begin
      if (!rst_n) begin
        res_q   <= '0;
        flags_q <= '0;
        bad_q   <= 1'b0;
      end else if (accept) begin
        res_q   <= res;
        flags_q <= flags;
        bad_q   <= bad;
      end
    end
  end else begin : g_synth
    logic unused_ok;
    assign unused_ok = ^{src1_rdata, fsrc3};
    logic [63:0] core_res;
    logic [4:0]  core_flg;
    logic        core_bad;
    fp_div_core u_core (
      .clk(clk), .rst_n(rst_n), .accept(accept), .run(run),
      .func3(func3), .imm(imm), .fsrc1(fsrc1), .fsrc2(fsrc2), .frm(frm),
      .result(core_res), .fflags(core_flg), .illegal(core_bad)
    );
    if (EXTRA == 0) begin : g_no_extra
      assign fresult = core_res;
      assign fflags  = core_flg;
      assign illegal = core_bad;
    end else begin : g_extra
      localparam int EX_N = (EXTRA > 0) ? EXTRA : 1;
      logic [63:0] r_q [EX_N];
      logic [4:0]  f_q [EX_N];
      logic        b_q [EX_N];
      always_ff @(posedge clk) begin
        r_q[0] <= core_res; f_q[0] <= core_flg; b_q[0] <= core_bad;
        for (int s = 1; s < EX_N; s++) begin
          r_q[s] <= r_q[s-1]; f_q[s] <= f_q[s-1]; b_q[s] <= b_q[s-1];
        end
      end
      assign fresult = r_q[EX_N-1];
      assign fflags  = f_q[EX_N-1];
      assign illegal = b_q[EX_N-1];
    end
  end

  // payload of the uop in flight, captured when it is accepted
  logic [ROB_IDX_WIDTH-1:0] rob_idx_q;
  logic [PRF_IDX_WIDTH-1:0] dest_preg_q;
  logic                     dest_en_q;
  always_comb begin
    done_rob_idx   = rob_idx_q;
    done_dest_preg = dest_preg_q;
    done_dest_en   = dest_en_q;
    due_now_fp     = due_now_raw && dest_en_q && (dest_preg_q >= PRF_IDX_WIDTH'(FP_TAG_BASE));
    due_now_bank   = dest_preg_q[1:0];
    due_next_fp    = due_next_raw && dest_en_q && (dest_preg_q >= PRF_IDX_WIDTH'(FP_TAG_BASE));
    due_next_bank  = dest_preg_q[1:0];
  end
  always_ff @(posedge clk) begin
    if (!rst_n) begin
      rob_idx_q   <= '0;
      dest_preg_q <= '0;
      dest_en_q   <= 1'b0;
    end else if (accept) begin
      rob_idx_q   <= rob_idx;
      dest_preg_q <= dest_preg;
      dest_en_q   <= dest_en;
    end
  end

endmodule

`default_nettype wire
