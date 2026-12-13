// Ref: back-end/Dispatch.cpp  Dispatch::comb_dispatch (IQ capacity check and 1-bit parallel rank assignment)
`default_nettype none

// Issue-queue port allocation (0-cycle OPT-D2):
// Exploits the AMO.RMW head-of-group exclusivity invariant (dispatch_fire_ctl):
//   - Any valid older AMO sets stop_here=1, blocking all younger lanes regardless of fit[].
//   - Any firing AMO.RMW has zero valid older lanes (used_pos==0) and only needs ready_num[IQ_MEM] >= 2.
// Therefore per-IQ prefix counts are strictly 1-bit (0..7) via parallel ttg_popcount, eliminating the
// 2-bit 7-stage serial half-adder chain.
module dispatch_iq_alloc
  import ttg_cfg_pkg::*;
  import dis_pkg::*;
(
  input  logic [NUM_SLOTS-1:0]             inst_valid,
  input  logic [IQ_NUM*NUM_SLOTS-1:0]      has_iq_flat, // flattened [q * NUM_SLOTS + i]: lane i targets IQ q
  input  logic [NUM_SLOTS-1:0]             is_amo_rmw,  // lane i sends LD+STA (2 uops) to IQ_MEM
  input  logic [IQ_READY_NUM_WIDTH-1:0]    ready_num [IQ_NUM],
  output logic [IQ_NUM*NUM_SLOTS*IQ_POS_W-1:0] used_pos, // flattened [q * NUM_SLOTS + i]: 1-bit rank (0..7)
  output logic [NUM_SLOTS-1:0]             fit          // every targeted IQ has room
);

  logic [NUM_SLOTS-1:0] req_iq  [IQ_NUM];
  logic [IQ_POS_W-1:0]  iq_rank [IQ_NUM][NUM_SLOTS];

  for (genvar q = 0; q < IQ_NUM; q++) begin : g_iq
    assign req_iq[q] = inst_valid & has_iq_flat[q * NUM_SLOTS +: NUM_SLOTS];
    assign iq_rank[q][0] = '0;
    assign used_pos[(q * NUM_SLOTS + 0) * IQ_POS_W +: IQ_POS_W] = '0;
    for (genvar i = 1; i < NUM_SLOTS; i++) begin : g_rank
      ttg_popcount #(.N(i), .CW(IQ_POS_W)) u_pc (
        .bits(req_iq[q][i-1:0]),
        .count(iq_rank[q][i])
      );
      assign used_pos[(q * NUM_SLOTS + i) * IQ_POS_W +: IQ_POS_W] = iq_rank[q][i];
    end
  end

  for (genvar i = 0; i < NUM_SLOTS; i++) begin : g_lane
    logic [IQ_NUM-1:0] room;
    for (genvar q = 0; q < IQ_NUM; q++) begin : g_iq_room
      logic has_v;
      logic [IQ_READY_NUM_WIDTH-1:0] rank_ext;
      assign has_v    = has_iq_flat[q * NUM_SLOTS + i];
      assign rank_ext = {{(IQ_READY_NUM_WIDTH-IQ_POS_W){1'b0}}, iq_rank[q][i]};
      if (q == IQ_MEM) begin : g_mem
        always_comb begin
          room[q] = !has_v ||
                    (is_amo_rmw[i] ? (ready_num[q] >= IQ_READY_NUM_WIDTH'(2))
                                   : (rank_ext < ready_num[q]));
        end
      end else begin : g_std
        always_comb begin
          room[q] = !has_v || (rank_ext < ready_num[q]);
        end
      end
    end
    assign fit[i] = &room;
  end

endmodule

`default_nettype wire
