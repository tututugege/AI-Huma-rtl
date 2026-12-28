// Ref: back-end/Dispatch.cpp  Dispatch::comb_fire (step 1: dis_fire and dis2ren.ready)
`default_nettype none

// Decides which lanes dispatch this cycle. Lanes fire in order; the first valid lane that cannot fire
// (resource, IQ full, ROB not ready, flush, serialisation) stalls every younger lane, and so does an
// AMO/WFI that fires (it dispatches alone, in its own cycle).
// DisBuf guarantees a left-aligned hole-free head window (inst_valid[i] -> inst_valid[0..i-1]), so
// CSR/AMO serialisation only ever permits lane 0 (when rob_empty) and always blocks lanes i > 0.
// Wave 10 H5b:
//   * All capacity prefix flags (fit_pfx, ld_pfx_ok, st_pfx_ok) are monotone decreasing prefixes,
//     and global_go = rob_ready && !rob_flush && !dec_mispred && !rob_stall is a global scalar.
//   * Factoring global_go and fit_pfx out of the older-stop chain leaves lane_allow 100% pure-FF
//     and places late rob2dis_stall at a single final AND2 before dis_fire[0..7].
module dispatch_fire_ctl
  import ttg_cfg_pkg::*;
  import dis_pkg::*;
(
  input  logic [NUM_SLOTS-1:0] inst_valid,
  input  logic [NUM_SLOTS-1:0] ld_pfx_ok,   // loads 0..i fit in min(ldq_free, c_ld0+c_ld1, LDQ_ACTIVE)
  input  logic [NUM_SLOTS-1:0] st_pfx_ok,   // stores 0..i fit in min(stq_free, rdy_sta, rdy_std, STQ_ACTIVE)
  input  logic [NUM_SLOTS-1:0] fit_pfx,     // INT0/INT1/FP fit for all lanes 0..i (monotone decreasing prefix)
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

  logic                 global_go;
  logic [NUM_SLOTS-1:0] ff_stop;      // pure-FF stop (serialization or AMO/WFI)
  logic [NUM_SLOTS-1:0] lane_allow;   // pure-FF lane eligibility before capacity prefixes & global_go
  logic [NUM_SLOTS-1:0] pre_fire;

  assign global_go = rob_ready && !rob_flush && !dec_mispred && !rob_stall;

  for (genvar i = 0; i < NUM_SLOTS; i++) begin : g_lane
    localparam logic [NUM_SLOTS-1:0] OLDER = NUM_SLOTS'((1 << i) - 1);
    logic serialize_block;
    always_comb begin
      if (i == 0)
        serialize_block = (is_csr_like[i] || is_amo[i]) && !rob_empty;
      else
        serialize_block = (is_csr_like[i] || is_amo[i]);
      ff_stop[i]    = inst_valid[i] && (serialize_block || is_amo[i] || is_wfi[i]);
      lane_allow[i] = inst_valid[i] && !serialize_block && !(|(ff_stop & OLDER));
      pre_fire[i]   = lane_allow[i] && fit_pfx[i] && ld_pfx_ok[i] && st_pfx_ok[i];
      dis_fire[i]   = pre_fire[i] && global_go;
    end
  end

endmodule

`default_nettype wire
