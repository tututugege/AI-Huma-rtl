// Ref: back-end/Dispatch.cpp  Dispatch::comb_dispatch (req write) + comb_fire step 2 (rollback)
`default_nettype none

// Builds the per-IQ request ports for all 7 physical IQs (uniform EW = 4 -> 28 active ports, zero dead ports):
//   - Consumes pre-decoded one-hot port selectors iq_owner_raw directly from dispatch_iq_alloc
//     (zero fire gating on data muxes, zero 3-bit u_pos == s comparators).
module dispatch_iq_req
  import ttg_cfg_pkg::*;
  import dis_pkg::*;
(
  input  logic [NUM_SLOTS-1:0]                      inst_valid,
  input  logic [NUM_SLOTS-1:0]                      fire,
  input  logic [IQ_NUM*IQ_PORTS*NUM_SLOTS-1:0]      iq_owner_raw,
  input  logic [NUM_SLOTS*IQ_NUM*DIS_ISS_UOP_W-1:0] uop_iq,
  output logic [IQ_NUM*IQ_PORTS-1:0]                req_valid,
  output logic [IQ_NUM*IQ_PORTS*DIS_ISS_UOP_W-1:0]  req_uop
);

  localparam int UOP_W = DIS_ISS_UOP_W;

  for (genvar q = 0; q < IQ_NUM; q++) begin : g_iq
    localparam int EW_Q = dis_iq_enq_w(q);
    logic [UOP_W-1:0] lane_uop [NUM_SLOTS];
    always_comb begin
      for (int i = 0; i < NUM_SLOTS; i++) begin
        lane_uop[i] = uop_iq[(i * IQ_NUM + q) * UOP_W +: UOP_W];
      end
    end

    for (genvar s = 0; s < IQ_PORTS; s++) begin : g_port
      if (s < EW_Q) begin : g_act
        logic [NUM_SLOTS-1:0] owner_raw;
        logic [UOP_W-1:0]     owner_uop;
        assign owner_raw = inst_valid & iq_owner_raw[(q * IQ_PORTS + s) * NUM_SLOTS +: NUM_SLOTS];
        ttg_onehot_mux #(.N(NUM_SLOTS), .W(UOP_W)) u_mux (
          .sel(owner_raw), .data(lane_uop), .out(owner_uop)
        );
        assign req_valid[q * IQ_PORTS + s] = |(owner_raw & fire);
        assign req_uop[(q * IQ_PORTS + s) * UOP_W +: UOP_W] = owner_uop;
      end else begin : g_unused
        assign req_valid[q * IQ_PORTS + s] = 1'b0;
        assign req_uop[(q * IQ_PORTS + s) * UOP_W +: UOP_W] = '0;
      end
    end
  end

endmodule

`default_nettype wire
