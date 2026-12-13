// Ref: back-end/Dispatch.cpp  Dispatch::comb_fire (step 1: dis_fire and dis2ren.ready)
`default_nettype none

// Decides which lanes dispatch this cycle. Lanes fire in order; the first valid lane that cannot fire
// (resource, IQ full, ROB not ready, flush, serialisation) stalls every younger lane, and so does an
// AMO/WFI that fires (it dispatches alone, in its own cycle).
// DisBuf guarantees a left-aligned hole-free head window (inst_valid[i] -> inst_valid[0..i-1]), so
// CSR/AMO serialisation only ever permits lane 0 (when rob_empty) and always blocks lanes i > 0.
// dis2ren_ready is driven directly by dispatch_disbuf's pure FF ready_q (cnt_q <= 8).
module dispatch_fire_ctl
  import ttg_cfg_pkg::*;
  import dis_pkg::*;
(
  input  logic [NUM_SLOTS-1:0] inst_valid,
  input  logic [NUM_SLOTS-1:0] lsu_ok,      // LSU entries granted
  input  logic [NUM_SLOTS-1:0] fit,         // IQ ports available
  input  logic [NUM_SLOTS-1:0] is_csr_like,
  input  logic [NUM_SLOTS-1:0] is_amo,
  input  logic [NUM_SLOTS-1:0] is_wfi,
  input  logic                 rob_ready,
  input  logic                 rob_empty,
  input  logic                 rob_stall,
  input  logic                 rob_flush,
  input  logic                 dec_mispred,
  output logic [NUM_SLOTS-1:0] dis_fire
);

  logic                 global_flush;
  logic [NUM_SLOTS-1:0] fire_ideal;   // lane fires provided no older lane stalled
  logic [NUM_SLOTS-1:0] stop_here;    // lane ends the fire group if reached un-stalled

  assign global_flush = rob_flush || dec_mispred || rob_stall;

  for (genvar i = 0; i < NUM_SLOTS; i++) begin : g_lane
    localparam logic [NUM_SLOTS-1:0] OLDER = NUM_SLOTS'((1 << i) - 1);
    logic serialize_block;
    always_comb begin
      if (i == 0)
        serialize_block = (is_csr_like[i] || is_amo[i]) && !rob_empty;
      else
        serialize_block = (is_csr_like[i] || is_amo[i]);
      fire_ideal[i] = inst_valid[i] && lsu_ok[i] && fit[i] && rob_ready && !global_flush && !serialize_block;
      stop_here[i]  = inst_valid[i] && (!fire_ideal[i] || is_amo[i] || is_wfi[i]);
      dis_fire[i]   = fire_ideal[i] && !(|(stop_here & OLDER));
    end
  end

endmodule

`default_nettype wire
