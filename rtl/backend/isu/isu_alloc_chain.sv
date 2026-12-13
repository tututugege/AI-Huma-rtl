// Ref: back-end/include/IssueQueue.h  IssueQueue::enqueue  (also Isu::comb_calc_latency_next alloc_*_slot)
`default_nettype none

// In-order slot allocation: the k-th asserted request takes the k-th lowest free slot (an idle request takes nothing).
// More requests than free slots cannot happen (the producer is flow-controlled); excess requests get no slot.
// When CONTIGUOUS_REQ == 1 (dispatch_iq_req left-aligned prefix contract: req[r] |-> req[r-1]), request r always maps
// directly to free_oh[r], removing u_req and the NREQ x NSLOT rank-match matrix from the late req path, and exporting
// registered-state free_onehot so downstream write-data muxes pre-select before req arrives.
module isu_alloc_chain #(
  parameter int NREQ           = 8,
  parameter int NSLOT          = 64,
  parameter bit CONTIGUOUS_REQ = 1'b0
) (
  /* verilator lint_off UNUSEDSIGNAL */  // waiver: clk only clocks assertions (unread under -DSYNTHESIS)
  input  logic             clk,
  /* verilator lint_on UNUSEDSIGNAL */
  input  logic [NREQ-1:0]  req,
  input  logic [NSLOT-1:0] free,
  output logic [NSLOT-1:0] free_onehot [NREQ],  // r-th lowest free slot (independent of req)
  output logic [NSLOT-1:0] slot_onehot [NREQ]   // slot taken by each request (all zero when it gets none)
);

  logic [NSLOT-1:0] free_oh [NREQ];
  // waiver: total free count is checked by the producer and assertion below
  /* verilator lint_off UNUSEDSIGNAL */
  logic [NREQ-1:0]  free_valid;
  /* verilator lint_on UNUSEDSIGNAL */

  ttg_pick_k #(.N(NSLOT), .K(NREQ)) u_free (.req(free), .pick_oh(free_oh), .valid(free_valid));
  assign free_onehot = free_oh;

  if (CONTIGUOUS_REQ) begin : g_contig
    for (genvar r = 0; r < NREQ; r++) begin : g_req
      assign slot_onehot[r] = req[r] ? free_oh[r] : '0;
`ifndef SYNTHESIS
      assert property (@(posedge clk) !req[r] || (|slot_onehot[r]));
      if (r > 0) begin : g_pfx
        assert property (@(posedge clk) req[r] |-> req[r - 1]);
      end
`endif
    end
  end else begin : g_general
    // Match the m-th asserted request to the m-th lowest free slot via two parallel ttg_pick_k trees.
    logic [NREQ-1:0] req_oh [NREQ];
    /* verilator lint_off UNUSEDSIGNAL */ // waiver: request count checked by producer
    logic [NREQ-1:0] req_valid;
    /* verilator lint_on UNUSEDSIGNAL */

    ttg_pick_k #(.N(NREQ), .K(NREQ)) u_req (.req(req), .pick_oh(req_oh), .valid(req_valid));

    for (genvar r = 0; r < NREQ; r++) begin : g_req
      for (genvar i = 0; i < NSLOT; i++) begin : g_slot
        logic [NREQ-1:0] match_m;
        for (genvar m = 0; m < NREQ; m++) begin : g_m
          assign match_m[m] = req_oh[m][r] & free_oh[m][i];
        end
        assign slot_onehot[r][i] = |match_m;
      end
`ifndef SYNTHESIS
      // C++ asserts on queue overflow / delayed wake-up slot shortage (unreachable when flow-controlled)
      assert property (@(posedge clk) !req[r] || (|slot_onehot[r]));
`endif
    end
  end

endmodule

`default_nettype wire
