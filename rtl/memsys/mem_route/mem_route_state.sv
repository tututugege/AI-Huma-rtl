// Ref: MemSubSystem/MemRouteBlock.cpp  MemRouteBlockState (cur/nxt), MemRouteBlock::seq
`default_nettype none

// State registers of the route block.
// Holds the pure-FF 4-color P3 coherence probe FSM (ICache / PTW), 1-entry ICache pending
// pulse latch, direct PTW -> L2 (MASTER_PTW_R) channel state, and dirty-eviction snoop flags.
module mem_route_state import ttg_cfg_pkg::*; import memcpu_pkg::*; (
  input  logic               clk,
  input  logic               rst_n,
  // next-state inputs from combinational blocks
  input  route_owner_e       owner_d,
  input  logic [PA_BITS-1:0] route_addr_d,
  input  logic [RT_ID_W-1:0] req_id_used,
  input  logic               req_is_cont,
  input  logic [1:0]         req_c0,
  input  logic [1:0]         req_step,
  input  logic               lsu_replay_valid_d,
  input  logic [LD_ID_W-1:0] lsu_replay_id_d,
  input  logic               probe_cont_d,
  input  logic [1:0]         probe_next_step_d,
  input  logic               probe_resp_done,
  input  logic               ic_hint_upd,
  input  logic [1:0]         ic_hint_next,
  input  logic               ic_pend_take,
  input  logic               ic_pend_set,
  input  logic [PA_BITS-1:0] ic_pend_set_addr,
  input  logic [PA_BITS-1:0] icache_req_addr,
  input  logic               dirty_evict_valid,
  input  logic [FILL_LINE_W-1:0] dirty_evict_line,
  input  logic               ic_dirty_snoop,
  input  logic               ic_enter_wait_wb,
  input  logic               ic_wb_done,
  input  logic               ptw_l2_acc,
  input  logic               ptw_l2_done,
  input  logic               ptw_l2_cancel,
  input  logic               ptw_l2_drop_stale,
  input  logic               ptw_l2_start,
  input  logic [PA_BITS-1:0] ptw_l2_start_addr,
  input  logic [RT_ID_W-1:0] ptw_l2_start_id,
  input  logic               ptw_dirty_snoop,
  input  logic               ptw_wb_drained,
  input  logic               ptw_l2_mark_discard,
  input  logic               ptw_event_valid_d,
  input  logic [XLEN_BITS-1:0] ptw_event_data_d,
  input  logic [RT_ID_W-1:0] ptw_event_req_id_d,
  input  logic               ptw_wakeup_walk_d,
  // current state
  output route_owner_e       issued_owner_q,
  output logic [RT_ID_W-1:0] issued_id_q,
  output logic [PA_BITS-1:0] issued_addr_q,
  output logic [RT_ID_W-1:0] next_id_q,
  output logic               lsu_replay_valid_q,
  output logic [LD_ID_W-1:0] lsu_replay_id_q,
  output logic               probe_active_q,
  output logic               probe_cont_q,
  output logic [1:0]         probe_next_step_q,
  output route_owner_e       probe_owner_q,
  output logic [PA_BITS-1:0] probe_addr_q,
  output logic [RT_ID_W-1:0] probe_req_id_q,
  output logic [1:0]         probe_step_q,
  output logic [1:0]         probe_c0_q,
  output logic [1:0]         ic_hint_color_q,
  output logic               ic_pend_valid_q,
  output logic [PA_BITS-1:0] ic_pend_addr_q,
  output logic               ic_dirty_evict_seen_q,
  output logic               ic_wait_wb_q,
  output logic               ptw_l2_busy_q,
  output logic               ptw_l2_sent_q,
  output logic               ptw_l2_discard_q,
  output logic               ptw_dirty_evict_seen_q,
  output logic               ptw_wait_wb_q,
  output logic               ptw_l2_reissue_q,
  output logic [PA_BITS-1:0] ptw_l2_addr_q,
  output logic [RT_ID_W-1:0] ptw_l2_req_id_q,
  output logic [3:0]         ptw_l2_axi_id_q,
  output logic               ptw_event_valid_q,
  output logic [XLEN_BITS-1:0] ptw_event_data_q,
  output logic [RT_ID_W-1:0] ptw_event_req_id_q,
  output logic               ptw_wakeup_walk_q
);

  wire granted      = (owner_d != OWN_NONE);
  wire new_probe    = granted && !req_is_cont;
  wire start_dirty  = dirty_evict_valid && (dirty_evict_line == ptw_l2_start_addr[PA_BITS-1:6]);
  // Dedicated ICache effective line decouples ic_dirty_evict_seen_q from PTW walk_read_addr -> route_addr_d
  wire [FILL_LINE_W-1:0] ic_addr_eff_line =
      ic_pend_valid_q ? ic_pend_addr_q[PA_BITS-1:6] : icache_req_addr[PA_BITS-1:6];
  wire ic_start_de  = dirty_evict_valid && (dirty_evict_line == ic_addr_eff_line);

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      issued_owner_q         <= OWN_NONE;
      issued_id_q            <= '0;
      issued_addr_q          <= '0;
      next_id_q              <= '0;
      lsu_replay_valid_q     <= 1'b0;
      lsu_replay_id_q        <= '0;
      probe_active_q         <= 1'b0;
      probe_cont_q           <= 1'b0;
      probe_next_step_q      <= 2'd0;
      probe_owner_q          <= OWN_NONE;
      probe_addr_q           <= '0;
      probe_req_id_q         <= '0;
      probe_step_q           <= 2'd0;
      probe_c0_q             <= 2'd0;
      ic_hint_color_q        <= 2'd0;
      ic_pend_valid_q        <= 1'b0;
      ic_pend_addr_q         <= '0;
      ic_dirty_evict_seen_q  <= 1'b0;
      ic_wait_wb_q           <= 1'b0;
      ptw_l2_busy_q          <= 1'b0;
      ptw_l2_sent_q          <= 1'b0;
      ptw_l2_discard_q       <= 1'b0;
      ptw_dirty_evict_seen_q <= 1'b0;
      ptw_wait_wb_q          <= 1'b0;
      ptw_l2_reissue_q       <= 1'b0;
      ptw_l2_addr_q          <= '0;
      ptw_l2_req_id_q        <= '0;
      ptw_l2_axi_id_q        <= 4'd0;
      ptw_event_valid_q      <= 1'b0;
      ptw_event_data_q       <= '0;
      ptw_event_req_id_q     <= '0;
      ptw_wakeup_walk_q      <= 1'b0;
    end else begin
      ptw_event_valid_q      <= ptw_event_valid_d;
      ptw_event_data_q       <= ptw_event_data_d;
      ptw_event_req_id_q     <= ptw_event_req_id_d;
      ptw_wakeup_walk_q      <= ptw_wakeup_walk_d;
      issued_owner_q    <= owner_d;
      issued_addr_q     <= route_addr_d;
      issued_id_q       <= req_id_used;
      probe_cont_q      <= probe_cont_d;
      probe_next_step_q <= probe_next_step_d;

      if (granted) begin
        lsu_replay_valid_q <= lsu_replay_valid_d;
        lsu_replay_id_q    <= lsu_replay_id_d;
        probe_active_q     <= 1'b1;
        probe_owner_q      <= owner_d;
        probe_addr_q       <= route_addr_d;
        probe_req_id_q     <= req_id_used;
        probe_step_q       <= req_step;
        probe_c0_q         <= req_c0;
        if (new_probe) begin
          next_id_q <= next_id_q + RT_ID_W'(1);
          if (owner_d == OWN_ICACHE) begin
            ic_dirty_evict_seen_q <= ic_start_de;
          end
        end
      end else if (probe_resp_done) begin
        probe_active_q <= 1'b0;
        probe_owner_q  <= OWN_NONE;
        probe_step_q   <= 2'd0;
        if (!ic_enter_wait_wb) begin
          ic_dirty_evict_seen_q <= 1'b0;
        end
      end

      if (ic_dirty_snoop) begin
        ic_dirty_evict_seen_q <= 1'b1;
      end
      if (ic_enter_wait_wb) begin
        ic_wait_wb_q          <= 1'b1;
        ic_dirty_evict_seen_q <= 1'b1;
      end else if (ic_wb_done) begin
        ic_wait_wb_q          <= 1'b0;
        ic_dirty_evict_seen_q <= 1'b0;
      end

      if (ic_hint_upd)  ic_hint_color_q <= ic_hint_next;
      if (ic_pend_take) ic_pend_valid_q <= 1'b0;
      if (ic_pend_set) begin
        ic_pend_valid_q <= 1'b1;
        ic_pend_addr_q  <= ic_pend_set_addr;
      end

      // Direct PTW -> L2 channel state machine
      if (ptw_l2_done) begin
        ptw_l2_axi_id_q <= ptw_l2_axi_id_q + 4'd1;
        if (ptw_l2_start) begin
          ptw_l2_busy_q          <= 1'b1;
          ptw_l2_sent_q          <= 1'b0;
          ptw_l2_discard_q       <= 1'b0;
          ptw_dirty_evict_seen_q <= start_dirty;
          ptw_wait_wb_q          <= start_dirty;
          ptw_l2_reissue_q       <= 1'b0;
          ptw_l2_addr_q          <= ptw_l2_start_addr;
          ptw_l2_req_id_q        <= ptw_l2_start_id;
        end else begin
          ptw_l2_busy_q          <= 1'b0;
          ptw_l2_sent_q          <= 1'b0;
          ptw_l2_discard_q       <= 1'b0;
          ptw_dirty_evict_seen_q <= 1'b0;
          ptw_wait_wb_q          <= 1'b0;
          ptw_l2_reissue_q       <= 1'b0;
        end
      end else if (ptw_l2_cancel) begin
        if (ptw_l2_start) begin
          ptw_l2_busy_q          <= 1'b1;
          ptw_l2_sent_q          <= 1'b0;
          ptw_l2_discard_q       <= 1'b0;
          ptw_dirty_evict_seen_q <= start_dirty;
          ptw_wait_wb_q          <= start_dirty;
          ptw_l2_reissue_q       <= 1'b0;
          ptw_l2_addr_q          <= ptw_l2_start_addr;
          ptw_l2_req_id_q        <= ptw_l2_start_id;
        end else begin
          ptw_l2_busy_q          <= 1'b0;
          ptw_l2_sent_q          <= 1'b0;
          ptw_l2_discard_q       <= 1'b0;
          ptw_dirty_evict_seen_q <= 1'b0;
          ptw_wait_wb_q          <= 1'b0;
          ptw_l2_reissue_q       <= 1'b0;
        end
      end else if (ptw_l2_drop_stale) begin
        ptw_l2_sent_q          <= 1'b0;
        ptw_l2_reissue_q       <= 1'b0;
        ptw_l2_axi_id_q        <= ptw_l2_axi_id_q + 4'd1;
        ptw_wait_wb_q          <= 1'b1;
        ptw_dirty_evict_seen_q <= 1'b1;
      end else if (ptw_l2_start) begin
        ptw_l2_busy_q          <= 1'b1;
        ptw_l2_sent_q          <= 1'b0;
        ptw_l2_discard_q       <= 1'b0;
        ptw_dirty_evict_seen_q <= start_dirty;
        ptw_wait_wb_q          <= start_dirty;
        ptw_l2_reissue_q       <= 1'b0;
        ptw_l2_addr_q          <= ptw_l2_start_addr;
        ptw_l2_req_id_q        <= ptw_l2_start_id;
      end else begin
        if (ptw_l2_acc) begin
          ptw_l2_sent_q <= 1'b1;
          if (ptw_dirty_evict_seen_q || ptw_wait_wb_q || ptw_dirty_snoop) begin
            ptw_l2_reissue_q <= 1'b1;
          end
        end
        if (ptw_dirty_snoop) begin
          ptw_dirty_evict_seen_q <= 1'b1;
          ptw_wait_wb_q          <= 1'b1;
          if (ptw_l2_sent_q) ptw_l2_reissue_q <= 1'b1;
        end
        if (ptw_wb_drained) begin
          ptw_wait_wb_q          <= 1'b0;
          ptw_dirty_evict_seen_q <= 1'b0;
        end
        if (ptw_l2_mark_discard) ptw_l2_discard_q <= 1'b1;
      end
    end
  end

  logic unused_ok;
  assign unused_ok = &{1'b0, ptw_l2_start_addr[5:0], icache_req_addr[5:0]};

`ifndef SYNTHESIS
  assert property (@(posedge clk) disable iff (!rst_n)
    (new_probe && (owner_d == OWN_ICACHE)) |-> (ic_addr_eff_line == route_addr_d[PA_BITS-1:6]));
`endif

endmodule

`default_nettype wire
