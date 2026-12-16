// Ref: back-end/Dispatch.cpp  Dispatch::comb_alloc (LDQ / STQ part)
`default_nettype none

// Assigns store-queue and load-queue entries to the loads/stores of the group, in program order.
//   * stores take consecutive STQ entries from stq_tail while the queue has free entries (<= STQ_ACTIVE = 4/cycle);
//   * loads take the LSU-provided free LDQ entries ldq_alloc_idx[0..LDQ_ACTIVE-1], one per load, in order
//     (<= LDQ_ACTIVE = 6/cycle, matching Dispatch::comb_alloc);
//   * every load also records the STQ position of the youngest older store (stq_idx/stq_flag).
// OPT-D1b: pre-fire/pre-grant one-hot port selectors (st_owner_raw[0..3], ld_owner_raw[0..5]) decouple
// fire and ldq_free/stq_free from dispatch_lsu_req data muxes and prune dead high ports.
// Prefix-cap factorization: ld_ge[1..LDQ_ACTIVE] / st_ge[1..STQ_ACTIVE] pre-decode late ldq_free/stq_free
// once, and per-lane registered prefix counts select ld_pfx_ok[i] / st_pfx_ok[i] directly so late
// lsu2dis_ldq_free bypasses dispatch_fire_ctl's older-stop prefix chain.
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
  output logic [NUM_SLOTS-1:0]           ld_pfx_ok,    // all loads in lanes 0..i fit in min(ldq_free, LDQ_ACTIVE)
  output logic [NUM_SLOTS-1:0]           st_pfx_ok,    // all stores in lanes 0..i fit in min(stq_free, STQ_ACTIVE)
  output logic [STQ_IDX_WIDTH-1:0]       stq_idx       [NUM_SLOTS],
  output logic [NUM_SLOTS-1:0]           stq_flag,
  output logic [LDQ_IDX_WIDTH-1:0]       ldq_idx       [NUM_SLOTS],
  output logic [STQ_ACTIVE*NUM_SLOTS-1:0] st_owner_raw, // [k * NUM_SLOTS + i]: lane i is k-th valid store
  output logic [LDQ_ACTIVE*NUM_SLOTS-1:0] ld_owner_raw, // [k * NUM_SLOTS + i]: lane i is k-th valid load
  output logic [IQ_POS_W-1:0]            ld_rank       [NUM_SLOTS], // older valid loads (0..7)
  output logic [IQ_POS_W-1:0]            st_rank       [NUM_SLOTS]  // older valid stores (0..7)
);

  logic [NUM_SLOTS-1:0] want_ld;               // valid load-type lanes
  logic [NUM_SLOTS-1:0] want_st;               // valid store-type lanes

  assign want_ld = inst_valid & is_load;
  assign want_st = inst_valid & is_store;

  assign ld_rank[0] = '0;
  assign st_rank[0] = '0;
  for (genvar i = 1; i < NUM_SLOTS; i++) begin : g_rank
    ttg_popcount #(.N(i), .CW(IQ_POS_W)) u_ld_rank (.bits(want_ld[i-1:0]), .count(ld_rank[i]));
    ttg_popcount #(.N(i), .CW(IQ_POS_W)) u_st_rank (.bits(want_st[i-1:0]), .count(st_rank[i]));
  end

  // Pre-decode late ldq_free / stq_free thresholds once (2 logic levels: high-bit OR + 3-bit constant compare)
  logic                  ldq_ge8, stq_ge8;
  logic [LDQ_ACTIVE:0]   ld_ge;  // ld_ge[k] = (ldq_free >= k), k = 0..LDQ_ACTIVE (6)
  logic [STQ_ACTIVE:0]   st_ge;  // st_ge[k] = (stq_free >= k), k = 0..STQ_ACTIVE (4)

  assign ldq_ge8 = |ldq_free[LDQ_FREE_W-1:3];
  assign stq_ge8 = |stq_free[STQ_FREE_W-1:3];
  always_comb begin
    ld_ge[0] = 1'b1;
    for (int k = 1; k <= LDQ_ACTIVE; k++) begin
      ld_ge[k] = ldq_ge8 || (ldq_free[2:0] >= 3'(k));
    end
    st_ge[0] = 1'b1;
    for (int k = 1; k <= STQ_ACTIVE; k++) begin
      st_ge[k] = stq_ge8 || (stq_free[2:0] >= 3'(k));
    end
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
    logic [IQ_POS_W:0]       ld_cnt_inc;   // loads in lanes 0..i (0..8), purely from registered inst_q
    logic [IQ_POS_W:0]       st_cnt_inc;   // stores in lanes 0..i (0..8), purely from registered inst_q
    logic [LDQ_ACTIVE:0]     ld_cnt_oh;    // one-hot-0 for 0..LDQ_ACTIVE (all 0 when > LDQ_ACTIVE -> ld_pfx_ok=0)
    logic [STQ_ACTIVE:0]     st_cnt_oh;    // one-hot-0 for 0..STQ_ACTIVE (all 0 when > STQ_ACTIVE -> st_pfx_ok=0)
    logic [STQ_POS_W-1:0]    stq_pos;
    logic [LDQ_ACTIVE-1:0]   ld_rank_oh;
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
      ld_cnt_inc = {1'b0, ld_rank[i]} + {{IQ_POS_W{1'b0}}, want_ld[i]};
      st_cnt_inc = {1'b0, st_rank[i]} + {{IQ_POS_W{1'b0}}, want_st[i]};
      for (int k = 0; k <= LDQ_ACTIVE; k++) begin
        ld_cnt_oh[k] = (ld_cnt_inc == (IQ_POS_W + 1)'(k));
      end
      for (int k = 0; k <= STQ_ACTIVE; k++) begin
        st_cnt_oh[k] = (st_cnt_inc == (IQ_POS_W + 1)'(k));
      end
      ld_pfx_ok[i] = |(ld_cnt_oh & ld_ge);
      st_pfx_ok[i] = |(st_cnt_oh & st_ge);
      stq_pos      = {stq_tail_flag, stq_tail} + STQ_POS_W'(st_rank[i]);
      // memory ops record their STQ position (loads: youngest older store); other ops carry 0
      stq_idx[i]   = (is_load[i] || is_store[i]) ? stq_pos[STQ_IDX_WIDTH-1:0] : '0;
      stq_flag[i]  = (is_load[i] || is_store[i]) && stq_pos[STQ_IDX_WIDTH];
      ldq_idx[i]   = ldq_idx_mux;
    end
  end

endmodule

`default_nettype wire
