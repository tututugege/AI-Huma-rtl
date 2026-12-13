// Ref: back-end/Dispatch.cpp  Dispatch::comb_alloc (LDQ / STQ part)
`default_nettype none

// Assigns store-queue and load-queue entries to the loads/stores of the group, in program order.
//   * stores take consecutive STQ entries from stq_tail while the queue has free entries;
//   * loads take the LSU-provided free LDQ entries ldq_alloc_idx[0..LDQ_ACTIVE-1], one per load, in order;
//   * every load also records the STQ position of the youngest older store (stq_idx/stq_flag).
// OPT-D1b: pre-fire/pre-grant one-hot port selectors (st_owner_raw[0..3], ld_owner_raw[0..5]) decouple
// fire and ldq_free/stq_free from dispatch_lsu_req data muxes and prune dead high ports.
module dispatch_lsu_alloc
  import ttg_cfg_pkg::*;
  import dis_pkg::*;
(
  input  logic [NUM_SLOTS-1:0]           inst_valid,
  input  logic [NUM_SLOTS-1:0]           is_load,
  input  logic [NUM_SLOTS-1:0]           is_store,
  input  logic [STQ_IDX_WIDTH-1:0]       stq_tail,
  input  logic                           stq_tail_flag,
  input  logic [STQ_FREE_W-1:0]          stq_free,
  input  logic [LDQ_FREE_W-1:0]          ldq_free,
  input  logic [LDQ_IDX_WIDTH-1:0]       ldq_alloc_idx [LDQ_ACTIVE],
  output logic [NUM_SLOTS-1:0]           lsu_ok,
  output logic [STQ_IDX_WIDTH-1:0]       stq_idx       [NUM_SLOTS],
  output logic [NUM_SLOTS-1:0]           stq_flag,
  output logic [LDQ_IDX_WIDTH-1:0]       ldq_idx       [NUM_SLOTS],
  output logic [STQ_ACTIVE*NUM_SLOTS-1:0] st_owner_raw, // [k * NUM_SLOTS + i]: lane i is k-th valid store
  output logic [LDQ_ACTIVE*NUM_SLOTS-1:0] ld_owner_raw  // [k * NUM_SLOTS + i]: lane i is k-th valid load
);

  logic [NUM_SLOTS-1:0] want_ld;               // valid load-type lanes
  logic [NUM_SLOTS-1:0] want_st;               // valid store-type lanes
  logic [IQ_POS_W-1:0]  ld_rank [NUM_SLOTS];   // number of older load-type lanes (0..7)
  logic [IQ_POS_W-1:0]  st_rank [NUM_SLOTS];   // number of older store-type lanes (0..7)

  assign want_ld = inst_valid & is_load;
  assign want_st = inst_valid & is_store;

  assign ld_rank[0] = '0;
  assign st_rank[0] = '0;
  for (genvar i = 1; i < NUM_SLOTS; i++) begin : g_rank
    ttg_popcount #(.N(i), .CW(IQ_POS_W)) u_ld_rank (.bits(want_ld[i-1:0]), .count(ld_rank[i]));
    ttg_popcount #(.N(i), .CW(IQ_POS_W)) u_st_rank (.bits(want_st[i-1:0]), .count(st_rank[i]));
  end

  // Pre-fire, pre-grant one-hot selectors for active LSU dispatch ports (4 ST, 6 LD)
  always_comb begin
    for (int k = 0; k < STQ_ACTIVE; k++) begin
      for (int i = 0; i < NUM_SLOTS; i++) begin
        st_owner_raw[k * NUM_SLOTS + i] = want_st[i] && (st_rank[i] == IQ_POS_W'(k));
      end
    end
    for (int k = 0; k < LDQ_ACTIVE; k++) begin
      for (int i = 0; i < NUM_SLOTS; i++) begin
        ld_owner_raw[k * NUM_SLOTS + i] = want_ld[i] && (ld_rank[i] == IQ_POS_W'(k));
      end
    end
  end

  // ---- per-lane results ----
  for (genvar i = 0; i < NUM_SLOTS; i++) begin : g_lane
    logic                  ld_granted;
    logic                  st_granted;
    logic [STQ_POS_W-1:0]  stq_pos;
    logic [LDQ_ACTIVE-1:0] ld_rank_oh;
    logic [LDQ_IDX_WIDTH-1:0] ldq_idx_mux;

    always_comb begin
      for (int k = 0; k < LDQ_ACTIVE; k++) begin
        ld_rank_oh[k] = ld_owner_raw[k * NUM_SLOTS + i];
      end
    end
    ttg_onehot_mux #(.N(LDQ_ACTIVE), .W(LDQ_IDX_WIDTH)) u_ldq_ix (
      .sel(ld_rank_oh), .data(ldq_alloc_idx), .out(ldq_idx_mux)
    );

    // Ref: Dispatch::comb_alloc (load_alloc_count / store_alloc_count conditions)
    always_comb begin
      ld_granted  = want_ld[i] && ({{(LDQ_FREE_W-IQ_POS_W){1'b0}}, ld_rank[i]} < ldq_free);
      st_granted  = want_st[i] && ({{(STQ_FREE_W-IQ_POS_W){1'b0}}, st_rank[i]} < stq_free);
      stq_pos     = {stq_tail_flag, stq_tail} + STQ_POS_W'(st_rank[i]);
      lsu_ok[i]   = (!want_ld[i] || ld_granted) && (!want_st[i] || st_granted);
      // memory ops record their STQ position (loads: youngest older store); other ops carry 0
      stq_idx[i]  = (is_load[i] || is_store[i]) ? stq_pos[STQ_IDX_WIDTH-1:0] : '0;
      stq_flag[i] = (is_load[i] || is_store[i]) && stq_pos[STQ_IDX_WIDTH];
      ldq_idx[i]  = ldq_idx_mux;
    end
  end

endmodule

`default_nettype wire
