// Ref: back-end/Dispatch.cpp  Dispatch::comb_alloc (LDQ / STQ part)
`default_nettype none

// Assigns store-queue and load-queue entries to the loads/stores of the group, in program order.
//   * stores take consecutive STQ entries from stq_tail while STQ/IQ_STA/IQ_STD have free entries (<= 4/cycle);
//   * loads take the LSU-provided free LDQ entries ldq_alloc_idx[0..LDQ_ACTIVE-1], one per load, in order
//     (<= LDQ_ACTIVE = 6/cycle, matching Dispatch::comb_alloc);
//   * every load also records the STQ position of the youngest older store (stq_idx/stq_flag).
// OPT-D1b: pre-fire/pre-grant one-hot port selectors (st_owner_raw[0..3], ld_owner_raw[0..5]) decouple
// fire and ldq_free/stq_free from dispatch_lsu_req data muxes and prune dead high ports.
// Wave 10 H5b:
//   * Fuses IQ_LD0/IQ_LD1 capacity min(rdy_ld0,4)+min(rdy_ld1,4) into ld_ge[1..6] and IQ_STA/IQ_STD
//     capacity into st_ge[1..4], removing is_load/is_store from dispatch_iq_alloc's fit/other_stop cone.
//   * Replaces all 14 ttg_popcount + 3-bit comparators with shared monotone XOR-free threshold trees
//     (dis_mono_pfx_ge8), cutting ld_pfx_ok, st_pfx_ok, ld_owner_raw, st_owner_raw, and ld_rank_oh.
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
  input  logic [IQ_LD_READY_NUM_WIDTH-1:0] rdy_ld0,
  input  logic [IQ_LD_READY_NUM_WIDTH-1:0] rdy_ld1,
  input  logic [IQ_READY_NUM_WIDTH-1:0]    rdy_sta,
  input  logic [IQ_READY_NUM_WIDTH-1:0]    rdy_std,
  output logic [NUM_SLOTS-1:0]           ld_pfx_ok,    // loads 0..i fit in min(ldq_free, c_ld0+c_ld1, LDQ_ACTIVE)
  output logic [NUM_SLOTS-1:0]           st_pfx_ok,    // stores 0..i fit in min(stq_free, rdy_sta, rdy_std, STQ_ACTIVE)
  output logic [STQ_IDX_WIDTH-1:0]       stq_idx       [NUM_SLOTS],
  output logic [NUM_SLOTS-1:0]           stq_flag,
  output logic [LDQ_IDX_WIDTH-1:0]       ldq_idx       [NUM_SLOTS],
  output logic [STQ_ACTIVE*NUM_SLOTS-1:0] st_owner_raw, // [k * NUM_SLOTS + i]: lane i is k-th valid store
  output logic [LDQ_ACTIVE*NUM_SLOTS-1:0] ld_owner_raw, // [k * NUM_SLOTS + i]: lane i is k-th valid load
  output logic [NUM_SLOTS-1:0]           ld_rank_oh    [NUM_SLOTS]  // one-hot count of older valid loads (0..7)
);

`ifndef SYNTHESIS
  if (NUM_SLOTS != 8) begin : g_slots_chk
    $error("dispatch_lsu_alloc: monotone prefix tree expects NUM_SLOTS == 8");
  end
`endif

  logic [NUM_SLOTS-1:0] want_ld;               // valid load-type lanes
  logic [NUM_SLOTS-1:0] want_st;               // valid store-type lanes
  dis_mono_ge8_t        ld_ge_pfx;             // ld_ge_pfx[m][k] = ($countones(want_ld[m:0]) >= k)
  dis_mono_ge8_t        st_ge_pfx;             // st_ge_pfx[m][k] = ($countones(want_st[m:0]) >= k)
  logic [NUM_SLOTS-1:0] st_rank_oh [NUM_SLOTS];

  assign want_ld   = inst_valid & is_load;
  assign want_st   = inst_valid & is_store;
  assign ld_ge_pfx = dis_mono_pfx_ge8(want_ld);
  assign st_ge_pfx = dis_mono_pfx_ge8(want_st);

  // Pre-decode fused LSQ + IQ thresholds once from registered ready_num & lsu2dis_*_free:
  //   * ld_ge[k]: (ldq_free >= k) && (min(rdy_ld0,4) + min(rdy_ld1,4) >= k), k = 1..LDQ_ACTIVE (6)
  //   * st_ge[k]: (stq_free >= k) && (rdy_sta >= k) && (rdy_std >= k),       k = 1..STQ_ACTIVE (4)
  logic                ldq_ge8, stq_ge8;
  logic [3:0]          c_ld0, c_ld1, ld_iq_cap;
  logic [LDQ_ACTIVE:1] ld_ge;
  logic [STQ_ACTIVE:1] st_ge;

  assign ldq_ge8   = |ldq_free[LDQ_FREE_W-1:3];
  assign stq_ge8   = |stq_free[STQ_FREE_W-1:3];
  assign c_ld0     = (|rdy_ld0[IQ_LD_READY_NUM_WIDTH-1:2]) ? 4'd4 : {2'b00, rdy_ld0[1:0]};
  assign c_ld1     = (|rdy_ld1[IQ_LD_READY_NUM_WIDTH-1:2]) ? 4'd4 : {2'b00, rdy_ld1[1:0]};
  assign ld_iq_cap = c_ld0 + c_ld1;

  always_comb begin
    for (int k = 1; k <= LDQ_ACTIVE; k++) begin
      ld_ge[k] = (ldq_ge8 || (ldq_free[2:0] >= 3'(k))) && (ld_iq_cap >= 4'(k));
    end
    for (int k = 1; k <= STQ_ACTIVE; k++) begin
      st_ge[k] = (stq_ge8 || (stq_free[2:0] >= 3'(k))) &&
                 (rdy_sta >= IQ_READY_NUM_WIDTH'(k)) &&
                 (rdy_std >= IQ_READY_NUM_WIDTH'(k));
    end
  end

  // One-hot older-load / older-store rank directly from shared monotone prefix thresholds
  always_comb begin
    ld_rank_oh[0] = NUM_SLOTS'(1);
    st_rank_oh[0] = NUM_SLOTS'(1);
    for (int i = 1; i < NUM_SLOTS; i++) begin
      ld_rank_oh[i][0] = !ld_ge_pfx[i-1][1];
      st_rank_oh[i][0] = !st_ge_pfx[i-1][1];
      for (int k = 1; k < NUM_SLOTS - 1; k++) begin
        ld_rank_oh[i][k] = ld_ge_pfx[i-1][k] && !ld_ge_pfx[i-1][k+1];
        st_rank_oh[i][k] = st_ge_pfx[i-1][k] && !st_ge_pfx[i-1][k+1];
      end
      ld_rank_oh[i][NUM_SLOTS-1] = ld_ge_pfx[i-1][NUM_SLOTS-1];
      st_rank_oh[i][NUM_SLOTS-1] = st_ge_pfx[i-1][NUM_SLOTS-1];
    end
  end

  // Pre-fire, pre-grant one-hot selectors for active LSU dispatch ports (4 ST, 6 LD)
  always_comb begin
    for (int k = 0; k < STQ_ACTIVE; k++) begin
      for (int i = 0; i < NUM_SLOTS; i++) begin
        st_owner_raw[k * NUM_SLOTS + i] = want_st[i] && st_rank_oh[i][k];
      end
    end
    for (int k = 0; k < LDQ_ACTIVE; k++) begin
      for (int i = 0; i < NUM_SLOTS; i++) begin
        ld_owner_raw[k * NUM_SLOTS + i] = want_ld[i] && ld_rank_oh[i][k];
      end
    end
  end

  // ---- per-lane results ----
  for (genvar i = 0; i < NUM_SLOTS; i++) begin : g_lane
    logic [IQ_POS_W-1:0]      st_rank_i;
    logic [STQ_POS_W-1:0]     stq_pos;
    logic [LDQ_ACTIVE-1:0]    ld_port_oh;
    logic [LDQ_IDX_WIDTH-1:0] ldq_idx_mux;

    always_comb begin
      for (int k = 0; k < LDQ_ACTIVE; k++) begin
        ld_port_oh[k] = ld_owner_raw[k * NUM_SLOTS + i];
      end
    end
    ttg_onehot_mux #(.N(LDQ_ACTIVE), .W(LDQ_IDX_WIDTH)) u_ldq_ix (
      .sel(ld_port_oh), .data(ldq_alloc_idx), .out(ldq_idx_mux)
    );

    // Ref: Dispatch::comb_alloc (monotone threshold prefix check: no XOR, no one-hot conversion)
    always_comb begin
      ld_pfx_ok[i] = !(|(ld_ge_pfx[i][LDQ_ACTIVE+1:1] & {1'b1, ~ld_ge[LDQ_ACTIVE:1]}));
      st_pfx_ok[i] = !(|(st_ge_pfx[i][STQ_ACTIVE+1:1] & {1'b1, ~st_ge[STQ_ACTIVE:1]}));
      st_rank_i[0] = st_rank_oh[i][1] | st_rank_oh[i][3] | st_rank_oh[i][5] | st_rank_oh[i][7];
      st_rank_i[1] = st_rank_oh[i][2] | st_rank_oh[i][3] | st_rank_oh[i][6] | st_rank_oh[i][7];
      st_rank_i[2] = (i == 0) ? 1'b0 : st_ge_pfx[i-1][4];
      stq_pos      = {stq_tail_flag, stq_tail} + STQ_POS_W'(st_rank_i);
      // memory ops record their STQ position (loads: youngest older store); other ops carry 0
      stq_idx[i]   = (is_load[i] || is_store[i]) ? stq_pos[STQ_IDX_WIDTH-1:0] : '0;
      stq_flag[i]  = (is_load[i] || is_store[i]) && stq_pos[STQ_IDX_WIDTH];
      ldq_idx[i]   = ldq_idx_mux;
    end
  end

endmodule

`default_nettype wire
