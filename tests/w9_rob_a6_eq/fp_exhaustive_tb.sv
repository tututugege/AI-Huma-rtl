// Exhaustive formal-grade verification of Wave 9 A6 rob_is_fp_word_static_illegal & rob_is_fp_word_dyn_rm
// against idu_ctrl_decode and ALL 5 real FPU cores (fp_fma_core, fp_misc_core, fp_fcvt_core, fp_i2f_core, fp_div_core).
`default_nettype none

module fp_exhaustive_tb;
  import ttg_cfg_pkg::*;
  import dis_pkg::*;
  import rob_pkg::*;

  logic        clk = 1'b0;
  logic        rst_n = 1'b1;
  always #5 clk = ~clk;

  logic [31:0] inst;
  logic [4:0]  uop_type;
  logic        dest_en, src1_en, src2_en, src1_is_pc, src2_is_imm, is_word, is_atomic;
  logic [2:0]  func3;
  logic [AREG_IDX_WIDTH-1:0] dest_areg, src1_areg, src2_areg, src3_areg;
  logic        dec_illegal;
  logic [6:0]  imm_sel;
  logic        dest_fp, src1_fp, src2_fp, src3_en;
  logic [2:0]  fp_cls;
  logic [31:0] imm;

  idu_ctrl_decode u_dec (
    .inst, .uop_type, .dest_en, .src1_en, .src2_en, .src1_is_pc, .src2_is_imm, .is_word, .is_atomic,
    .func3, .dest_areg, .src1_areg, .src2_areg, .illegal_inst(dec_illegal), .imm_sel,
    .dest_fp, .src1_fp, .src2_fp, .src3_en, .src3_areg, .fp_cls
  );
  idu_imm_gen u_imm (.inst(inst[31:2]), .imm_sel, .imm);

  // Real FPU cores (combinational/pipelined illegal outputs)
  logic [2:0]  frm_v;
  logic [63:0] res_fma, res_misc, res_fcvt, res_i2f, res_div;
  logic [4:0]  flg_fma, flg_misc, flg_fcvt, flg_i2f, flg_div;
  logic        ill_fma, ill_misc, ill_fcvt, ill_i2f, ill_div;
  logic        div_acc;

  fp_fma_core  u_fma  (.clk, .func3, .imm, .fsrc1(64'd0), .fsrc2(64'd0), .fsrc3(64'd0), .frm(frm_v),
                       .result(res_fma),  .fflags(flg_fma),  .illegal(ill_fma));
  fp_misc_core u_misc (.func3, .imm, .fsrc1(64'd0), .fsrc2(64'd0),
                       .result(res_misc), .fflags(flg_misc), .illegal(ill_misc));
  fp_fcvt_core u_fcvt (.clk, .func3, .imm, .fsrc1(64'd0), .frm(frm_v),
                       .result(res_fcvt), .fflags(flg_fcvt), .illegal(ill_fcvt));
  fp_i2f_core  u_i2f  (.clk, .func3, .imm, .int_src(64'd0), .frm(frm_v),
                       .result(res_i2f),  .fflags(flg_i2f),  .illegal(ill_i2f));
  fp_div_core  u_div  (.clk, .rst_n, .accept(div_acc), .run(1'b0), .func3, .imm, .fsrc1(64'd0), .fsrc2(64'd0), .frm(frm_v),
                       .result(res_div),  .fflags(flg_div),  .illegal(ill_div));

  function automatic logic eval_fpu_ill_s0(
    input logic [2:0]  cls_i,
    input logic [2:0]  f3_i,
    input logic [31:0] imm_i,
    input logic [2:0]  frm_i,
    input logic        misc_ill_i
  );
    // Route exactly as dispatch.sv + exu.sv + fp_pipe_unit.sv + fp_div_unit.sv
    logic [6:0] f7;
    logic [4:0] op5, f5, rs2;
    logic [1:0] fmt;
    logic [2:0] rm;
    logic       is_fcvt;
    op5 = imm_i[16:12];
    f7  = imm_i[11:5];
    f5  = f7[6:2];
    fmt = f7[1:0];
    rs2 = imm_i[4:0];
    rm  = (f3_i == 3'd7) ? frm_i : f3_i;
    case (cls_i)
      FPC_FDIV: begin
        return (fmt > 2'd1) || (rm > 3'd4) || !((f5 == 5'h03) || (f5 == 5'h0b && rs2 == 5'd0));
      end
      FPC_MISC: begin
        is_fcvt = (f5 == 5'h08) || (f5 == 5'h18);
        if (!is_fcvt) return misc_ill_i;
        if (fmt > 2'd2) return 1'b1;
        if (f5 == 5'h08) begin
          if (rm > 3'd4) return 1'b1;
          if (fmt == 2'd2) return (rs2 > 5'd1);
          if ((rs2 == 5'd2) || (rs2 == 5'd4) || (rs2 == 5'd5)) return 1'b0;
          if (fmt == 2'd1) return (rs2 != 5'd0);
          return (rs2 != 5'd1);
        end else begin
          if (fmt == 2'd2) return 1'b1;
          if ((fmt == 2'd1) && (rs2 == 5'd8)) return (f3_i != 3'd1);
          return (rs2 > 5'd3) || (rm > 3'd4);
        end
      end
      FPC_I2F: begin
        if (fmt > 2'd2) return 1'b1;
        if (f5 == 5'h1e) begin
          if (f3_i != 3'd0) return 1'b1;
          if (rs2 == 5'd0) return 1'b0;
          if ((rs2 == 5'd1) && (fmt <= 2'd1)) return 1'b0;
          return 1'b1;
        end else if (f5 == 5'h1a) begin
          return (fmt == 2'd2) || (rs2 > 5'd3) || (rm > 3'd4);
        end else begin
          return 1'b1;
        end
      end
      default: begin // FPC_FMA
        return (fmt > 2'd1) || (rm > 3'd4) ||
               !((op5 >= 5'h10 && op5 <= 5'h13) ||
                 ((op5 == 5'h14) && (f5 <= 5'h02)));
      end
    endcase
  endfunction

  localparam logic [6:0] OPS [5] = '{7'h43, 7'h47, 7'h4b, 7'h4f, 7'h53};

  int n_total = 0, n_fpop = 0, n_stat = 0, n_dyn = 0, errs = 0;

  initial begin
    inst    = 32'd0;
    frm_v   = 3'd0;
    div_acc = 1'b0;

    // 1) Exhaustive sweep over ALL {op, f5, fmt, rs2, f3} = 5 * 32 * 4 * 32 * 8 = 163,840 encodings
    for (int oi = 0; oi < 5; oi++) begin
      for (int f5 = 0; f5 < 32; f5++) begin
        for (int fmt = 0; fmt < 4; fmt++) begin
          for (int rs2 = 0; rs2 < 32; rs2++) begin
            for (int f3 = 0; f3 < 8; f3++) begin
              logic ill_frm0, ill_frm5, got_stat, got_dyn;
              inst = {5'(f5), 2'(fmt), 5'(rs2), 5'd1, 3'(f3), 5'd2, OPS[oi]};
              #1;
              n_total++;
              if (!dec_illegal && (uop_type == INST_FPOP)) begin
                n_fpop++;
                ill_frm0 = eval_fpu_ill_s0(fp_cls, func3, imm, 3'd0, ill_misc);
                ill_frm5 = eval_fpu_ill_s0(fp_cls, func3, imm, 3'd5, ill_misc);
                got_stat = rob_is_fp_word_static_illegal(inst);
                got_dyn  = rob_is_fp_word_dyn_rm(inst);
                if (got_stat) n_stat++;
                if (got_dyn)  n_dyn++;

                // Required soundness invariants:
                //   a) If FPU raises illegal under valid frm=0, MUST be classified static_illegal
                //   b) If FPU does NOT raise under frm=0, MUST NOT be classified static_illegal (else false gflush!)
                //   c) If FPU raises illegal under invalid frm=5 (and not frm=0), MUST be classified dyn_rm
                //   d) If FPU does NOT raise under frm=5, MUST NOT be classified dyn_rm
                if (got_stat !== ill_frm0) begin
                  $display("FAIL static_illegal mismatch inst=%08x op=%02x f5=%02x fmt=%0d rs2=%0d f3=%0d cls=%0d got=%b exp=%b",
                           inst, OPS[oi], f5, fmt, rs2, f3, fp_cls, got_stat, ill_frm0);
                  errs++;
                end
                if ((got_dyn && !got_stat) !== (ill_frm5 && !ill_frm0)) begin
                  $display("FAIL dyn_rm mismatch inst=%08x op=%02x f5=%02x fmt=%0d rs2=%0d f3=%0d cls=%0d got=%b exp=%b",
                           inst, OPS[oi], f5, fmt, rs2, f3, fp_cls, (got_dyn && !got_stat), (ill_frm5 && !ill_frm0));
                  errs++;
                end
                if (errs >= 20) $fatal(1);
              end
            end
          end
        end
      end
    end

    // 2) Cross-check live clocked FPU cores (fp_fma_core, fp_fcvt_core, fp_i2f_core, fp_div_core) on 512 sampled vectors
    for (int s = 0; s < 512; s++) begin
      logic [6:0] op_s;
      logic [4:0] f5_s, rs2_s;
      logic [1:0] fmt_s;
      logic [2:0] f3_s;
      logic       exp_ill, rtl_ill;
      op_s  = OPS[s % 5];
      f5_s  = 5'((s * 7) % 32);
      fmt_s = 2'((s * 3) % 4);
      rs2_s = 5'((s * 5) % 32);
      f3_s  = 3'((s * 11) % 8);
      frm_v = (s[8]) ? 3'd5 : 3'd0;
      inst  = {f5_s, fmt_s, rs2_s, 5'd1, f3_s, 5'd2, op_s};
      #1;
      if (!dec_illegal && (uop_type == INST_FPOP)) begin
        div_acc = (fp_cls == FPC_FDIV);
        @(posedge clk); #1;
        div_acc = 1'b0;
        if (fp_cls == FPC_FMA) begin
          repeat (5) @(posedge clk); #1;
          rtl_ill = ill_fma;
        end else if (fp_cls == FPC_FDIV) begin
          rtl_ill = ill_div;
        end else if (fp_cls == FPC_I2F) begin
          rtl_ill = ill_i2f;
        end else begin
          rtl_ill = ((imm[11:7] == 5'h08) || (imm[11:7] == 5'h18)) ? ill_fcvt : ill_misc;
        end
        exp_ill = rob_is_fp_word_static_illegal(inst) || ((frm_v >= 3'd5) && rob_is_fp_word_dyn_rm(inst));
        if (rtl_ill !== exp_ill) begin
          $display("FAIL live FPU core mismatch inst=%08x frm=%0d cls=%0d rtl_ill=%b exp_ill=%b",
                   inst, frm_v, fp_cls, rtl_ill, exp_ill);
          errs++;
        end
      end
    end

    if (errs != 0) $fatal(1);
    $display("PASS fp_exhaustive_tb: total=%0d fpop=%0d static_ill=%0d dyn_rm=%0d + 512 live FPU core checks, 0 errors",
             n_total, n_fpop, n_stat, n_dyn);
    $finish;
  end
endmodule
`default_nettype wire
