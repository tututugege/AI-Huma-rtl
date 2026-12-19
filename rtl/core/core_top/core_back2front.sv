// Ref: Back2Front.cpp  Back2Front::seq / comb_front (EXP-109: 1-branch/cycle FTQ train_ptr drain + 1-block/cycle arch)
`default_nettype none

// The register between the back end and the front end: what the back end decided at the end of cycle t (redirect,
// fence flushes, the stall flag and the single-branch/cycle FTQ train_ptr drain + single-block/cycle arch update)
// is seen by the front end in cycle t+1.
module core_back2front import ttg_cfg_pkg::*; import front_pkg::*; import bpu_types_pkg::FTB_BLK_ID_W; (
  input  logic        clk,
  input  logic        rst_n,
  // back end outputs (cycle t)
  input  logic        out_mispred,
  input  logic        out_stall,
  input  logic [XLEN_BITS-1:0] out_redirect_pc,
  input  logic        out_rf_valid,
  input  logic [FTB_BLK_ID_W-1:0] out_rf_blk,
  input  logic [2:0]  out_rf_type,
  input  logic [XLEN_BITS-1:0] out_rf_pc,
  input  logic        out_rf_is_rvc,
  input  logic        rob_bcast_fence,
  input  logic        rob_bcast_fence_i,
  input  ftq_train_pkt_t ftq_train_pkt,
  input  ftq_arch_blk_t  ftq_arch_blk,
  // registered: front end inputs (cycle t+1)
  output logic        refetch_q,
  output logic [XLEN_BITS-1:0] refetch_address_q,
  output logic        rf_valid_q,
  output logic [FTB_BLK_ID_W-1:0] rf_blk_q,
  output logic [2:0]  rf_type_q,
  output logic [XLEN_BITS-1:0] rf_pc_q,
  output logic        rf_is_rvc_q,
  output logic        itlb_flush_q,
  output logic        fence_i_q,
  output logic        stall_q,
  output ftq_train_pkt_t train_pkt_q,
  output ftq_arch_blk_t  arch_blk_q
);

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      refetch_q         <= 1'b0;
      refetch_address_q <= '0;
      rf_valid_q        <= 1'b0;
      rf_blk_q          <= '0;
      rf_type_q         <= '0;
      rf_pc_q           <= '0;
      rf_is_rvc_q       <= 1'b0;
      itlb_flush_q      <= 1'b0;
      fence_i_q         <= 1'b0;
      stall_q           <= 1'b0;
      train_pkt_q       <= '0;
      arch_blk_q        <= '0;
    end else begin
      refetch_q         <= out_mispred;
      refetch_address_q <= out_redirect_pc;
      rf_valid_q        <= out_rf_valid;
      rf_blk_q          <= out_rf_blk;
      rf_type_q         <= out_rf_type;
      rf_pc_q           <= out_rf_pc;
      rf_is_rvc_q       <= out_rf_is_rvc;
      itlb_flush_q      <= rob_bcast_fence;
      fence_i_q         <= rob_bcast_fence_i;
      stall_q           <= out_stall;
      train_pkt_q       <= ftq_train_pkt;
      arch_blk_q        <= ftq_arch_blk;
    end
  end

endmodule

`default_nettype wire
