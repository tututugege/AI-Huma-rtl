// Ref: back-end/Dispatch.cpp  Dispatch::comb_fire (step 1: dis_fire and dis2ren.ready)
`default_nettype none

// Decides which lanes dispatch this cycle. Lanes fire in order; the first valid lane that cannot fire
// (resource, IQ full, ROB not ready, flush, serialisation) stalls every younger lane, and so does an
// AMO/WFI that fires (it dispatches alone, in its own cycle).
// DisBuf guarantees a left-aligned hole-free head window (inst_valid[i] -> inst_valid[0..i-1]), so
// CSR/AMO serialisation only ever permits lane 0 (when rob_empty) and always blocks lanes i > 0.
// Late-arriving lsu2dis_ldq_free/stq_free are factored out of stop_here via pre-computed prefix flags
// ld_pfx_ok[i] / st_pfx_ok[i] (mathematically identical to per-lane lsu_ok inside fire_ideal/stop_here,
// cutting 5+ logic levels from lsu2dis_ldq_free -> dis_fire / dis2lsu_alloc_req / dis2iss_req_valid).
// dis2ren_ready is driven directly by dispatch_disbuf's pure FF ready_q (cnt_q <= 8).
module dispatch_fire_ctl
  import ttg_cfg_pkg::*;
  import dis_pkg::*;
(
  input  logic [NUM_SLOTS-1:0] inst_valid,
  input  logic [NUM_SLOTS-1:0] ld_pfx_ok,   // all loads in lanes 0..i fit in min(ldq_free, LDQ_ACTIVE)
  input  logic [NUM_SLOTS-1:0] st_pfx_ok,   // all stores in lanes 0..i fit in min(stq_free, STQ_ACTIVE)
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
  logic [NUM_SLOTS-1:0] other_ok;     // lane meets all non-LSQ conditions
  logic [NUM_SLOTS-1:0] other_stop;   // lane ends the fire group due to non-LSQ stall or AMO/WFI
  logic [NUM_SLOTS-1:0] other_fire;   // lane fires if LSQ prefix is also satisfied

  assign global_flush = rob_flush || dec_mispred || rob_stall;

  for (genvar i = 0; i < NUM_SLOTS; i++) begin : g_lane
    localparam logic [NUM_SLOTS-1:0] OLDER = NUM_SLOTS'((1 << i) - 1);
    logic serialize_block;
    always_comb begin
      if (i == 0)
        serialize_block = (is_csr_like[i] || is_amo[i]) && !rob_empty;
      else
        serialize_block = (is_csr_like[i] || is_amo[i]);
      other_ok[i]   = inst_valid[i] && fit[i] && rob_ready && !global_flush && !serialize_block;
      other_stop[i] = inst_valid[i] && (!other_ok[i] || is_amo[i] || is_wfi[i]);
      other_fire[i] = other_ok[i] && !(|(other_stop & OLDER));
      dis_fire[i]   = other_fire[i] && ld_pfx_ok[i] && st_pfx_ok[i];
    end
  end

endmodule

`default_nettype wire
