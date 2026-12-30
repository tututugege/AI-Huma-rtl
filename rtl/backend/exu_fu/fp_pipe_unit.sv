// Ref: back-end/Exu/include/Fu.h  FuKind::FMA / FMISC / I2F (PIPE: fully pipelined, fixed latency)
`default_nettype none

// A pipelined F/D unit:
//   SYNTH_FPU = 1 (default): synthesizable RV64FD datapath:
//     MODE = 0 (FMA, LAT=6)   : 6-stage pipelined fp_fma_core + payload
//     MODE = 1 (FMISC, LAT=2) : fp_misc_core + fp_fcvt_core + mul_pipe
//     MODE = 2 (I2F, LAT=2)   : fp_i2f_core + mul_pipe
//   SYNTH_FPU = 0 (-DFAST_DPI_FPU, sim only): DPI SoftFloat via fp_core at accept + mul_pipe delay queue.
module fp_pipe_unit
  import ttg_cfg_pkg::*;
  import exu_fu_pkg::*;
#(
  parameter int LAT  = FP_FMA_LAT,
  parameter int MODE = 0,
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
  // Pure-FF un-killed FP / F2I writeback due flags & write bank (EXP-121 + v4a_2p2_lsu2)
  output logic                       due_now_fp,
  output logic                       due_now_f2i,
  output logic [1:0]                 due_now_bank,
  output logic                       due_next_fp,
  output logic                       due_next_f2i,
  output logic [1:0]                 due_next_bank
);

  localparam int NATIVE_LAT = (MODE == 0) ? 6 : 2;
  localparam int EXTRA      = LAT - NATIVE_LAT;

`ifndef SYNTHESIS
  if (SYNTH_FPU) begin : g_lat_check
    if ((MODE == 0) && ((LAT < 6) || (FP_FMA_LAT < 6))) begin : g_lat_fma
      $error("fp_pipe_unit(FMA): LAT=%0d / FP_FMA_LAT=%0d < native 6", LAT, FP_FMA_LAT);
    end
    if ((MODE == 1) && ((LAT < 2) || (FP_MISC_LAT < 2))) begin : g_lat_misc
      $error("fp_pipe_unit(FMISC): LAT=%0d / FP_MISC_LAT=%0d < native 2", LAT, FP_MISC_LAT);
    end
    if ((MODE == 2) && ((LAT < 2) || (FP_I2F_LAT < 2))) begin : g_lat_i2f
      $error("fp_pipe_unit(I2F): LAT=%0d / FP_I2F_LAT=%0d < native 2", LAT, FP_I2F_LAT);
    end
  end
`endif

  logic [63:0] res;
  logic [4:0]  flags;
  logic        bad;
  fp_uop_t     en_uop;
  /* verilator lint_off UNUSEDSIGNAL */
  fp_uop_t     done_uop, due_now_uop, due_next_uop;
  /* verilator lint_on UNUSEDSIGNAL */
  logic        due_now_v, due_next_v;

  if (!SYNTH_FPU) begin : g_dpi
    fp_core u_core (
      .func3(func3), .imm(imm), .int_src(src1_rdata), .fsrc1(fsrc1), .fsrc2(fsrc2), .fsrc3(fsrc3), .frm(frm),
      .result(res), .fflags(flags), .illegal(bad)
    );
    always_comb begin
      en_uop  = '{fresult: res, fflags: flags, illegal: bad, rob_idx: rob_idx, rob_flag: rob_flag, dest_preg: dest_preg,
          dest_en: dest_en};
      fresult = done_uop.fresult;
      fflags  = done_uop.fflags;
      illegal = done_uop.illegal;
    end
  end else if (MODE == 0) begin : g_fma
    logic unused_ok;
    assign unused_ok = ^src1_rdata;
    logic [63:0] res_out;
    logic [4:0]  flags_out;
    logic        bad_out;
    // 6-stage pipelined FMA: result arrives matching mul_pipe completion (guaranteed consumed by wb_gate)
    fp_fma_core u_fma (
      .clk(clk), .func3(func3), .imm(imm), .fsrc1(fsrc1), .fsrc2(fsrc2), .fsrc3(fsrc3), .frm(frm),
      .result(res), .fflags(flags), .illegal(bad)
    );
    if (EXTRA == 0) begin : g_no_extra
      assign res_out   = res;
      assign flags_out = flags;
      assign bad_out   = bad;
    end else begin : g_extra
      localparam int EX_N = (EXTRA > 0) ? EXTRA : 1;
      logic [63:0] r_q [EX_N];
      logic [4:0]  f_q [EX_N];
      logic        b_q [EX_N];
      always_ff @(posedge clk) begin
        r_q[0] <= res;   f_q[0] <= flags;   b_q[0] <= bad;
        for (int s = 1; s < EX_N; s++) begin
          r_q[s] <= r_q[s-1]; f_q[s] <= f_q[s-1]; b_q[s] <= b_q[s-1];
        end
      end
      assign res_out   = r_q[EX_N-1];
      assign flags_out = f_q[EX_N-1];
      assign bad_out   = b_q[EX_N-1];
    end
    always_comb begin
      en_uop  = '{fresult: '0, fflags: '0, illegal: 1'b0, rob_idx: rob_idx, rob_flag: rob_flag, dest_preg: dest_preg,
          dest_en: dest_en};
      fresult = res_out;
      fflags  = flags_out;
      illegal = bad_out;
    end
  end else if (MODE == 1) begin : g_misc
    logic unused_ok;
    assign unused_ok = ^{src1_rdata, fsrc3};
    logic [63:0] m_res, c_res, c_res_out;
    logic [4:0]  m_flg, c_flg, c_flg_out;
    logic        m_bad, c_bad, c_bad_out, is_fcvt, is_fcvt_q, is_fcvt_out;
    fp_misc_core u_misc (
      .func3(func3), .imm(imm), .fsrc1(fsrc1), .fsrc2(fsrc2),
      .result(m_res), .fflags(m_flg), .illegal(m_bad)
    );
    // 2-stage pipelined FCVT: result arrives at t+1 matching mul_pipe (LAT=2) completion
    fp_fcvt_core u_fcvt (
      .clk(clk), .func3(func3), .imm(imm), .fsrc1(fsrc1), .frm(frm),
      .result(c_res), .fflags(c_flg), .illegal(c_bad)
    );
    assign is_fcvt = (imm[11:7] == 5'h08) || (imm[11:7] == 5'h18);
    always_ff @(posedge clk) is_fcvt_q <= is_fcvt;
    if (EXTRA == 0) begin : g_no_extra
      assign c_res_out   = c_res;
      assign c_flg_out   = c_flg;
      assign c_bad_out   = c_bad;
      assign is_fcvt_out = is_fcvt_q;
    end else begin : g_extra
      localparam int EX_N = (EXTRA > 0) ? EXTRA : 1;
      logic [63:0] r_q [EX_N];
      logic [4:0]  f_q [EX_N];
      logic        b_q [EX_N];
      logic        v_q [EX_N];
      always_ff @(posedge clk) begin
        r_q[0] <= c_res; f_q[0] <= c_flg; b_q[0] <= c_bad; v_q[0] <= is_fcvt_q;
        for (int s = 1; s < EX_N; s++) begin
          r_q[s] <= r_q[s-1]; f_q[s] <= f_q[s-1]; b_q[s] <= b_q[s-1]; v_q[s] <= v_q[s-1];
        end
      end
      assign c_res_out   = r_q[EX_N-1];
      assign c_flg_out   = f_q[EX_N-1];
      assign c_bad_out   = b_q[EX_N-1];
      assign is_fcvt_out = v_q[EX_N-1];
    end
    always_comb begin
      res     = m_res;
      flags   = m_flg;
      bad     = m_bad;
      en_uop  = '{fresult: res, fflags: flags, illegal: bad, rob_idx: rob_idx, rob_flag: rob_flag, dest_preg: dest_preg,
          dest_en: dest_en};
      fresult = is_fcvt_out ? c_res_out : done_uop.fresult;
      fflags  = is_fcvt_out ? c_flg_out : done_uop.fflags;
      illegal = is_fcvt_out ? c_bad_out : done_uop.illegal;
    end
  end else begin : g_i2f
    logic unused_ok;
    assign unused_ok = ^{fsrc1, fsrc2, fsrc3};
    logic [63:0] res_out;
    logic [4:0]  flags_out;
    logic        bad_out;
    // 2-stage pipelined I2F: result arrives at t+1 matching mul_pipe completion
    fp_i2f_core u_i2f (
      .clk(clk), .func3(func3), .imm(imm), .int_src(src1_rdata), .frm(frm),
      .result(res), .fflags(flags), .illegal(bad)
    );
    if (EXTRA == 0) begin : g_no_extra
      assign res_out   = res;
      assign flags_out = flags;
      assign bad_out   = bad;
    end else begin : g_extra
      localparam int EX_N = (EXTRA > 0) ? EXTRA : 1;
      logic [63:0] r_q [EX_N];
      logic [4:0]  f_q [EX_N];
      logic        b_q [EX_N];
      always_ff @(posedge clk) begin
        r_q[0] <= res;   f_q[0] <= flags;   b_q[0] <= bad;
        for (int s = 1; s < EX_N; s++) begin
          r_q[s] <= r_q[s-1]; f_q[s] <= f_q[s-1]; b_q[s] <= b_q[s-1];
        end
      end
      assign res_out   = r_q[EX_N-1];
      assign flags_out = f_q[EX_N-1];
      assign bad_out   = b_q[EX_N-1];
    end
    always_comb begin
      en_uop  = '{fresult: '0, fflags: '0, illegal: 1'b0, rob_idx: rob_idx, rob_flag: rob_flag, dest_preg: dest_preg,
          dest_en: dest_en};
      fresult = res_out;
      fflags  = flags_out;
      illegal = bad_out;
    end
  end

  always_comb begin
    done_rob_idx   = done_uop.rob_idx;
    done_rob_flag  = done_uop.rob_flag;
    done_dest_preg = done_uop.dest_preg;
    done_dest_en   = done_uop.dest_en;
    due_now_fp     = due_now_v && due_now_uop.dest_en &&
                     (due_now_uop.dest_preg >= PRF_IDX_WIDTH'(FP_TAG_BASE));
    due_now_f2i    = due_now_v && due_now_uop.dest_en &&
                     (due_now_uop.dest_preg != '0) && (due_now_uop.dest_preg < PRF_IDX_WIDTH'(PRF_NUM));
    due_now_bank   = due_now_uop.dest_preg[1:0];
    due_next_fp    = due_next_v && due_next_uop.dest_en &&
                     (due_next_uop.dest_preg >= PRF_IDX_WIDTH'(FP_TAG_BASE));
    due_next_f2i   = due_next_v && due_next_uop.dest_en &&
                     (due_next_uop.dest_preg != '0) && (due_next_uop.dest_preg < PRF_IDX_WIDTH'(PRF_NUM));
    due_next_bank  = due_next_uop.dest_preg[1:0];
  end

  mul_pipe #(.DEPTH(LAT), .UOP_T(fp_uop_t)) u_pipe (
    .clk(clk), .rst_n(rst_n), .flush_all(flush_all), .flush_br(flush_br),
    .flush_rob_idx(flush_rob_idx), .flush_rob_flag(flush_rob_flag),
    .en(en), .en_uop(en_uop), .complete(complete), .done_uop(done_uop),
    .due_now_v(due_now_v), .due_now_uop(due_now_uop),
    .due_next_v(due_next_v), .due_next_uop(due_next_uop)
  );

endmodule

`default_nettype wire
