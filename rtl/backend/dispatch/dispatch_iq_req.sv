// Ref: back-end/Dispatch.cpp  Dispatch::comb_dispatch (req write) + comb_fire step 2 (rollback)
`default_nettype none

// Builds the per-IQ request ports (0-cycle OPT-D2):
//   - Only the 22 active enqueue ports EW = {4, 6, 4, 4, 4} are muxed; unused high ports are tied to 0.
//   - Pre-fire 1-bit rank matching selects req_uop without fire gating (Wall #5).
//   - Eliminates all 40 u_mux2 instances; only IQ_MEM port 1 has a single 2:1 mux for head-exclusive AMO.RMW STA.
module dispatch_iq_req
  import ttg_cfg_pkg::*;
  import dis_pkg::*;
(
  input  logic [NUM_SLOTS-1:0]                     inst_valid,
  input  logic [NUM_SLOTS-1:0]                     fire,
  input  logic [IQ_NUM*NUM_SLOTS-1:0]              has_iq_flat,
  input  logic [NUM_SLOTS-1:0]                     is_amo_rmw,
  input  logic [IQ_NUM*NUM_SLOTS*IQ_POS_W-1:0]     used_pos,
  input  logic [NUM_SLOTS*IQ_NUM*DIS_ISS_UOP_W-1:0] uop_iq,
  // the second memory-queue uop (the STA of an AMO.RMW's LD + STA)
  input  dis_iss_uop_t                             uop_mem2 [NUM_SLOTS],
  output logic [IQ_NUM*IQ_PORTS-1:0]               req_valid,
  output logic [IQ_NUM*IQ_PORTS*DIS_ISS_UOP_W-1:0] req_uop
);

  localparam int UOP_W = DIS_ISS_UOP_W;

  // Head-exclusive AMO.RMW detection: an AMO.RMW can only fire if it is the first valid lane in inst_valid
  logic [NUM_SLOTS-1:0] first_oh;
  /* verilator lint_off UNUSEDSIGNAL */
  logic                 first_any;
  /* verilator lint_on UNUSEDSIGNAL */
  logic                 first_is_amo_rmw;
  logic                 first_amo_fire;
  logic [UOP_W-1:0]     uop_mem2_bits [NUM_SLOTS];
  logic [UOP_W-1:0]     uop_mem2_first;

  ttg_first_set #(.N(NUM_SLOTS)) u_first (.req(inst_valid), .onehot(first_oh), .any(first_any));
  always_comb begin
    first_is_amo_rmw = |(first_oh & is_amo_rmw);
    first_amo_fire   = first_is_amo_rmw && |(first_oh & fire);
    for (int i = 0; i < NUM_SLOTS; i++) uop_mem2_bits[i] = uop_mem2[i];
  end
  ttg_onehot_mux #(.N(NUM_SLOTS), .W(UOP_W)) u_mux_amo2 (
    .sel(first_oh), .data(uop_mem2_bits), .out(uop_mem2_first)
  );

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
        always_comb begin
          for (int i = 0; i < NUM_SLOTS; i++) begin
            logic [IQ_POS_W-1:0] u_pos;
            u_pos        = used_pos[(q * NUM_SLOTS + i) * IQ_POS_W +: IQ_POS_W];
            owner_raw[i] = inst_valid[i] && has_iq_flat[q * NUM_SLOTS + i] && (u_pos == IQ_POS_W'(s));
          end
        end
        ttg_onehot_mux #(.N(NUM_SLOTS), .W(UOP_W)) u_mux (
          .sel(owner_raw), .data(lane_uop), .out(owner_uop)
        );
        if (q == IQ_MEM && s == 1) begin : g_mem_p1
          assign req_valid[q * IQ_PORTS + s] = first_is_amo_rmw ? first_amo_fire : |(owner_raw & fire);
          assign req_uop[(q * IQ_PORTS + s) * UOP_W +: UOP_W] = first_is_amo_rmw ? uop_mem2_first : owner_uop;
        end else begin : g_norm
          assign req_valid[q * IQ_PORTS + s] = |(owner_raw & fire);
          assign req_uop[(q * IQ_PORTS + s) * UOP_W +: UOP_W] = owner_uop;
        end
      end else begin : g_unused
        assign req_valid[q * IQ_PORTS + s] = 1'b0;
        assign req_uop[(q * IQ_PORTS + s) * UOP_W +: UOP_W] = '0;
      end
    end
  end

endmodule

`default_nettype wire
