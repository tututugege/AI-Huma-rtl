// Ref: back-end/Prf.cpp  class Prf  inst_r[] / comb_pipeline / seq
`default_nettype none

module prf_wb_pipe import ttg_cfg_pkg::*; import ttg_util_pkg::ttg_rob_younger; #(
  parameter int               LANES       = WB_LANES,
  parameter logic [LANES-1:0] HAS_INT_RES = '1,
  parameter logic [LANES-1:0] HAS_LD_ROB  = '1
) (
  input  logic                     clk,
  input  logic                     rst_n,
  input  logic                     flush,
  input  logic                     bcast_mispred,
  input  logic [ROB_IDX_WIDTH-1:0] bcast_rob_idx,
  input  logic                     bcast_rob_flag,
  input  logic [LANES-1:0]         exe_valid,
  input  logic [LANES-1:0]         exe_dest_en,
  input  logic [LANES-1:0]         exe_is_load,
  /* verilator lint_off UNUSEDSIGNAL */   // waiver: non-INT_RES/non-LD_ROB lanes pruned by parameter mask (F14b/c)
  input  logic [LANES-1:0]         exe_use_fres,
  input  logic [PRF_IDX_WIDTH-1:0] exe_dest_preg [LANES],
  input  logic [XLEN_BITS-1:0]     exe_result    [LANES],
  input  logic [XLEN_BITS-1:0]     exe_fresult   [LANES],
  input  logic [ROB_IDX_WIDTH-1:0] exe_rob_idx   [LANES],
  input  logic [LANES-1:0]         exe_rob_flag,
  /* verilator lint_on UNUSEDSIGNAL */
  output logic [LANES-1:0]         wb_wen_q,
  output logic [LANES-1:0]         wb_int_wen_q,
  output logic [LANES-1:0]         wb_is_wide,
  output logic [LANES-1:0]         wb_is_load_q,
  output logic [PRF_IDX_WIDTH-1:0] wb_dest_preg_q [LANES],
  output logic [XLEN_BITS-1:0]     wb_result      [LANES],
  output logic [ROB_IDX_WIDTH-1:0] wb_rob_idx     [LANES],
  output logic [LANES-1:0]         wb_rob_flag
);

  logic [LANES-1:0] wb_wen_d;
  logic [LANES-1:0] wb_int_wen_d;

  always_comb begin
    for (int i = 0; i < LANES; i++) begin
      wb_wen_d[i]     = !flush && exe_valid[i] && exe_dest_en[i] &&
                        !(bcast_mispred &&
                          ttg_rob_younger(exe_rob_idx[i], exe_rob_flag[i], bcast_rob_idx, bcast_rob_flag));
      wb_int_wen_d[i] = wb_wen_d[i] && (exe_dest_preg[i] < PRF_IDX_WIDTH'(PRF_NUM));
    end
  end

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      wb_wen_q     <= '0;
      wb_int_wen_q <= '0;
      wb_is_load_q <= '0;
      for (int i = 0; i < LANES; i++) wb_dest_preg_q[i] <= '0;
    end else begin
      wb_wen_q     <= wb_wen_d;
      wb_int_wen_q <= wb_int_wen_d;
      wb_is_load_q <= exe_is_load;
      for (int i = 0; i < LANES; i++) wb_dest_preg_q[i] <= exe_dest_preg[i];
    end
  end

  localparam int HI_W = XLEN_BITS - PRF_LO_BITS;

  for (genvar i = 0; i < LANES; i++) begin : g_lane_pay
    if (HAS_INT_RES[i]) begin : g_res
      logic [XLEN_BITS-1:0] res_d, res_q;
      logic                 wide_d, wide_q;
      assign res_d  = exe_use_fres[i] ? exe_fresult[i] : exe_result[i];
      assign wide_d = (res_d[XLEN_BITS-1:PRF_LO_BITS] != {HI_W{res_d[PRF_LO_BITS-1]}});
      always_ff @(posedge clk) begin
        if (!rst_n) begin
          res_q  <= '0;
          wide_q <= 1'b0;
        end else begin
          res_q  <= res_d;
          wide_q <= wide_d;
        end
      end
      assign wb_result[i]  = res_q;
      assign wb_is_wide[i] = wide_q;
    end else begin : g_no_res
      assign wb_result[i]  = '0;
      assign wb_is_wide[i] = 1'b0;
    end

    if (HAS_LD_ROB[i]) begin : g_rob
      logic [ROB_IDX_WIDTH-1:0] ridx_q;
      logic                     rflg_q;
      always_ff @(posedge clk) begin
        if (!rst_n) begin
          ridx_q <= '0;
          rflg_q <= 1'b0;
        end else begin
          ridx_q <= exe_rob_idx[i];
          rflg_q <= exe_rob_flag[i];
        end
      end
      assign wb_rob_idx[i]  = ridx_q;
      assign wb_rob_flag[i] = rflg_q;
    end else begin : g_no_rob
      assign wb_rob_idx[i]  = '0;
      assign wb_rob_flag[i] = 1'b0;
    end
  end

endmodule

`default_nettype wire
