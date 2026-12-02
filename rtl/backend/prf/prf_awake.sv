// Ref: back-end/Prf.cpp  Prf::comb_awake
`default_nettype none

// Direct LSU_LOAD_WB_WIDTH-lane load wake-up filter: lanes are pre-bound to [WB_LD_BASE +: LSU_LOAD_WB_WIDTH].
module prf_awake import ttg_cfg_pkg::*; import ttg_util_pkg::ttg_rob_younger; #(
  parameter int WAKE_NUM = LSU_LOAD_WB_WIDTH
) (
  input  logic [WAKE_NUM-1:0]      wb_wen,
  input  logic [WAKE_NUM-1:0]      wb_is_load,
  input  logic [PRF_IDX_WIDTH-1:0] wb_dest_preg [WAKE_NUM],
  input  logic [ROB_IDX_WIDTH-1:0] wb_rob_idx   [WAKE_NUM],
  input  logic [WAKE_NUM-1:0]      wb_rob_flag,
  input  logic                     bcast_mispred,
  input  logic [ROB_IDX_WIDTH-1:0] bcast_rob_idx,
  input  logic                     bcast_rob_flag,
  output logic [WAKE_NUM-1:0]      wake_valid,
  output logic [PRF_IDX_WIDTH-1:0] wake_preg    [WAKE_NUM]
);

  always_comb begin
    for (int k = 0; k < WAKE_NUM; k++) begin
      wake_valid[k] = wb_wen[k] && wb_is_load[k] &&
                      !(bcast_mispred &&
                        ttg_rob_younger(wb_rob_idx[k], wb_rob_flag[k], bcast_rob_idx, bcast_rob_flag));
      wake_preg[k]  = wb_dest_preg[k];
    end
  end

endmodule

`default_nettype wire
