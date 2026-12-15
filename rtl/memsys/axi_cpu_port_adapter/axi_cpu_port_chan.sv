// Ref: rv_simu_mmu_v2.cpp  capture/accumulate/restore_axi_cpu_boundary_state (per master channel)
`default_nettype none

// One non-DCache AXI master channel CPU-side registered view (AXI_SUBSYSTEM_FREQ_DIV == 1;
// algebraically identical to the legacy TICKS=16 adapter with phase0 === phase_last === 1'b1).
module axi_cpu_port_chan import memcpu_pkg::*; #(
  parameter bit EXPORT_ID    = 1'b1, // the write channel's accepted id is internal only
  parameter bit CLEAR_ON_POP = 1'b0  // clear registered resp_valid on pop (TICKS=1 stale-echo fix for ICache)
) (
  input  logic clk,
  input  logic rst_n,
  input  logic                 raw_ready,
  input  logic                 raw_accepted,
  input  logic [AX_ID_W-1:0]   raw_accepted_id,
  input  logic                 raw_resp_valid,
  input  logic [AX_ID_W-1:0]   raw_resp_id,
  input  logic                 raw_resp_ready,
  output logic                 cpu_ready,
  output logic                 cpu_accepted,
  output logic [AX_ID_W-1:0]   cpu_accepted_id,
  output logic                 cpu_resp_valid,
  output logic [AX_ID_W-1:0]   cpu_resp_id,
  output logic                 cpu_resp_ready
);

  // The answer of a request accepted in this very cycle is hidden.
  wire hide_resp = raw_accepted && raw_resp_valid && (raw_resp_id == raw_accepted_id);
  logic view_resp_valid_n, view_resp_ready_n;
  always_comb begin
    view_resp_valid_n = raw_resp_valid && !hide_resp && !(CLEAR_ON_POP && raw_resp_ready);
    view_resp_ready_n = raw_resp_ready && !hide_resp;
  end

  logic                 view_ready_q, view_accepted_q, view_resp_valid_q, view_resp_ready_q;
  logic [AX_ID_W-1:0]   view_accepted_id_q, view_resp_id_q;

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      view_ready_q       <= 1'b0;
      view_accepted_q    <= 1'b0;
      view_accepted_id_q <= '0;
      view_resp_valid_q  <= 1'b0;
      view_resp_id_q     <= '0;
      view_resp_ready_q  <= 1'b0;
    end else begin
      view_ready_q      <= raw_ready;
      view_accepted_q   <= raw_accepted;
      if (EXPORT_ID && raw_accepted) view_accepted_id_q <= raw_accepted_id;
      view_resp_valid_q <= view_resp_valid_n;
      view_resp_id_q    <= raw_resp_id;
      view_resp_ready_q <= view_resp_ready_n;
    end
  end

  assign cpu_ready       = view_ready_q;
  assign cpu_accepted    = view_accepted_q;
  assign cpu_accepted_id = view_accepted_id_q;
  assign cpu_resp_valid  = view_resp_valid_q;
  assign cpu_resp_id     = view_resp_id_q;
  assign cpu_resp_ready  = view_resp_ready_q;

endmodule

`default_nettype wire
