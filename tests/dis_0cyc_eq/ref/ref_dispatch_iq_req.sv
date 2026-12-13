// Ref: back-end/Dispatch.cpp  Dispatch::comb_dispatch (req write) + comb_fire step 2 (rollback)
`default_nettype none

// Builds the per-IQ request ports: port s of IQ q carries the uop of the lane that was assigned that port
// and actually fired. (The C++ writes the requests in comb_dispatch and withdraws the ones whose lane
// did not fire in comb_fire; here only fired lanes ever drive a request.)
module ref_dispatch_iq_req
  import ttg_cfg_pkg::*;
  import ref_dis_pkg::*;
(
  input  logic [NUM_SLOTS-1:0]                     inst_valid,
  input  logic [NUM_SLOTS-1:0]                     fire,
  input  logic [NUM_SLOTS*IQ_NUM*2-1:0]            cnt_iq,
  input  logic [NUM_SLOTS*IQ_NUM*IQ_POS_W-1:0]     used_pos,
  input  logic [NUM_SLOTS*IQ_NUM*DIS_ISS_UOP_W-1:0] uop_iq,
  // the second memory-queue uop (the STA of an AMO's LD + STA)
  input  dis_iss_uop_t                             uop_mem2 [NUM_SLOTS],
  output logic [IQ_NUM*IQ_PORTS-1:0]               req_valid,
  output logic [IQ_NUM*IQ_PORTS*DIS_ISS_UOP_W-1:0] req_uop
);

  localparam int UOP_W = DIS_ISS_UOP_W;

  for (genvar q = 0; q < IQ_NUM; q++) begin : g_iq
    logic [UOP_W-1:0] lane_uop  [NUM_SLOTS];   // this IQ's (first) uop of every lane
    logic [UOP_W-1:0] lane_uop2 [NUM_SLOTS];   // its second uop (only the memory queue: the STA of an AMO's LD + STA)
    always_comb begin
      for (int i = 0; i < NUM_SLOTS; i++) begin
        lane_uop[i]  = uop_iq[(i * IQ_NUM + q) * UOP_W +: UOP_W];
        lane_uop2[i] = (q == IQ_MEM) ? uop_mem2[i] : lane_uop[i];
      end
    end

    for (genvar s = 0; s < IQ_PORTS; s++) begin : g_port
      logic [NUM_SLOTS-1:0] owner_raw;    // pre-fire lane whose first uop maps to port s (at most one)
      logic [NUM_SLOTS-1:0] owner2_raw;   // pre-fire lane whose second uop maps to port s (at most one)
      logic [UOP_W-1:0]     owner_uop, owner_uop2;
      always_comb begin
        for (int i = 0; i < NUM_SLOTS; i++) begin
          logic [1:0]          c_iq;
          logic [IQ_POS_W-1:0] u_pos;
          c_iq          = cnt_iq[(i * IQ_NUM + q) * 2 +: 2];
          u_pos         = used_pos[(i * IQ_NUM + q) * IQ_POS_W +: IQ_POS_W];
          owner_raw[i]  = inst_valid[i] && (c_iq != 2'd0) && (u_pos == IQ_POS_W'(s));
          owner2_raw[i] = inst_valid[i] && (c_iq == 2'd2) && ((u_pos + IQ_POS_W'(1)) == IQ_POS_W'(s));
        end
        req_valid[q * IQ_PORTS + s] = |((owner_raw | owner2_raw) & fire);
      end
      ttg_onehot_mux #(.N(NUM_SLOTS), .W(UOP_W)) u_mux (.sel(owner_raw), .data(lane_uop), .out(owner_uop));
      ttg_onehot_mux #(.N(NUM_SLOTS), .W(UOP_W)) u_mux2 (.sel(owner2_raw), .data(lane_uop2), .out(owner_uop2));
      always_comb req_uop[(q * IQ_PORTS + s) * UOP_W +: UOP_W] = (|owner2_raw) ? owner_uop2 : owner_uop;
    end
  end

endmodule

`default_nettype wire
