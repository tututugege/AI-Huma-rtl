// Ref: MemSubSystem/MemRouteBlock.cpp  MemRouteBlockState (cur/nxt), MemRouteBlock::seq
`default_nettype none

// State registers of the route block; they update only on cpu_en (CPU-phase tick 0).
// Holds the 1-cycle P3 probe context (ICache or PTW lookup-only L1D probe) and the
// direct PTW -> L2 (MASTER_PTW_R) in-flight read context (EXP-076).
module mem_route_state import ttg_cfg_pkg::*; import memcpu_pkg::*; (
  input  logic               clk,
  input  logic               rst_n,
  input  logic               cpu_en,
  // next-state inputs from the combinational blocks
  input  route_owner_e       owner_d,
  input  logic [31:0]        route_addr_d,
  input  logic               lsu_replay_valid_d,
  input  logic [LD_ID_W-1:0] lsu_replay_id_d,
  input  logic               ptw_l2_acc,
  input  logic               ptw_l2_done,
  input  logic               ptw_l2_start,
  input  logic [31:0]        ptw_l2_start_addr,
  input  logic [RT_ID_W-1:0] ptw_l2_start_id,
  // current state
  output route_owner_e       issued_owner_q,
  output logic [RT_ID_W-1:0] issued_id_q,
  output logic [31:0]        issued_addr_q,
  output logic [RT_ID_W-1:0] next_id_q,
  output logic               lsu_replay_valid_q,
  output logic [LD_ID_W-1:0] lsu_replay_id_q,
  output logic               ptw_l2_busy_q,
  output logic               ptw_l2_sent_q,
  output logic [31:0]        ptw_l2_addr_q,
  output logic [RT_ID_W-1:0] ptw_l2_req_id_q,
  output logic [3:0]         ptw_l2_axi_id_q
);

  wire granted = owner_d != OWN_NONE;

  logic [RT_ID_W-1:0] issued_id_d;
  logic [RT_ID_W-1:0] next_id_d;
  logic               lsu_replay_valid_n;
  logic [LD_ID_W-1:0] lsu_replay_id_n;

  always_comb begin
    issued_id_d        = granted ? next_id_q : issued_id_q;
    next_id_d          = granted ? (next_id_q + RT_ID_W'(1)) : next_id_q;
    lsu_replay_valid_n = granted ? lsu_replay_valid_d : lsu_replay_valid_q;
    lsu_replay_id_n    = granted ? lsu_replay_id_d : lsu_replay_id_q;
  end

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      issued_owner_q     <= OWN_NONE;
      issued_id_q        <= '0;
      issued_addr_q      <= 32'd0;
      next_id_q          <= '0;
      lsu_replay_valid_q <= 1'b0;
      lsu_replay_id_q    <= '0;
      ptw_l2_busy_q      <= 1'b0;
      ptw_l2_sent_q      <= 1'b0;
      ptw_l2_addr_q      <= 32'd0;
      ptw_l2_req_id_q    <= '0;
      ptw_l2_axi_id_q    <= 4'd0;
    end else if (cpu_en) begin
      issued_owner_q     <= owner_d;
      issued_id_q        <= issued_id_d;
      issued_addr_q      <= granted ? route_addr_d : issued_addr_q;
      next_id_q          <= next_id_d;
      lsu_replay_valid_q <= lsu_replay_valid_n;
      lsu_replay_id_q    <= lsu_replay_id_n;
      if (ptw_l2_done) begin
        ptw_l2_busy_q   <= 1'b0;
        ptw_l2_sent_q   <= 1'b0;
        ptw_l2_axi_id_q <= ptw_l2_axi_id_q + 4'd1;
      end else if (ptw_l2_start) begin
        ptw_l2_busy_q   <= 1'b1;
        ptw_l2_sent_q   <= 1'b0;
        ptw_l2_addr_q   <= ptw_l2_start_addr;
        ptw_l2_req_id_q <= ptw_l2_start_id;
      end else if (ptw_l2_acc) begin
        ptw_l2_sent_q   <= 1'b1;
      end
    end
  end

endmodule

`default_nettype wire
