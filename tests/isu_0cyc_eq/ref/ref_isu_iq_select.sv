// Ref: back-end/include/IssueQueue.h  IssueQueue::schedule  (IQ_SLOT_PRIORITY: lowest slot first, port-centric)
`default_nettype none

// Port-by-port select: port p takes the lowest ready slot whose op class it supports and that no earlier port took.
// A slot taken by a port stays taken even when that port is not granted later (FU busy / issue blocked).
module ref_isu_iq_select
  import ttg_cfg_pkg::*;
  import isu_pkg::*;
#(
  parameter int SIZE      = 64,
  parameter int NP        = 4,
  parameter int QID       = 0,                  // issue queue number (its ports: isu_pkg iq_port)
  // AGE_EN: the first port of each capability (no earlier port shares a capability bit with it) takes the oldest ready
  // uop it can
  // serve (isu_oldest_pick), the other ports the lowest slot (the memory queue; docs/MEM_IQ.md in trace-model)
  parameter bit AGE_EN    = 1'b0
) (
  input  logic [SIZE-1:0] ready,
  /* verilator lint_off UNUSEDSIGNAL */   // waiver: read only by a queue with AGE_EN
  input  logic [SIZE-1:0] older [SIZE],         // age matrix: older[i][j] = slot j is older than slot i
  /* verilator lint_on UNUSEDSIGNAL */
  input  logic [SIZE-1:0] port_ok [NP],         // slots port p may take this cycle (cap_match & completion cycle free)
  /* verilator lint_off UNUSEDSIGNAL */   // waiver: br_mask read only by INT0/INT1; ld_* read only by IQ_MEM
  input  logic [SIZE-1:0] br_mask,              // per-slot OP_MASK_BR flag (registered in ref_isu_iq)
  input  logic [2:0]      ld_budget,            // max normal loads IQ_MEM may issue this cycle (0..LSU_LDU_COUNT)
  input  logic            ld_head_bypass,       // allow 1 emergency load matching head_incomplete_rob_idx
  input  logic [SIZE-1:0] ld_head_hit,          // slot_uop[i].rob_idx == head_incomplete_rob_idx
  /* verilator lint_on UNUSEDSIGNAL */
  output logic [SIZE-1:0] sel_onehot [NP],      // slot chosen by each port (all zero when none)
  output logic [NP-1:0]   sel_valid             // port found a slot
);

  if (QID == IQ_MEM && AGE_EN && NP == LSU_AGU_COUNT) begin : g_mem_par
    localparam int NLD  = LSU_LDU_COUNT;
    localparam int NSTA = LSU_STA_COUNT;
    localparam int NM   = LSU_AGU_SHARED;
    localparam int NL   = NLD - NM;
    localparam int NS   = NSTA - NM;

    logic [SIZE-1:0] ld_oh [NLD];
    logic [NLD-1:0]  ld_v;
    logic [SIZE-1:0] sta_oh [NSTA];
    logic [NSTA-1:0] sta_v;

    // ---- Load group: ld[0] = oldest, ld[1..NLD-1] = lowest remaining ----
    logic [SIZE-1:0] ld_cand, ld_rem;
    assign ld_cand = ready & port_ok[0];
    for (genvar i = 0; i < SIZE; i++) begin : g_ld0
      assign ld_oh[0][i] = ld_cand[i] && !(|(older[i] & ld_cand));
    end
    assign ld_v[0] = |ld_cand;
    assign ld_rem  = ld_cand & ~ld_oh[0];

    if (NLD > 1) begin : g_ld_rest
      localparam int K = NLD - 1;
      logic [SIZE-1:0] ld_rest_oh [K];
      logic [K-1:0]    ld_rest_v;
      ttg_pick_k #(.N(SIZE), .K(K)) u_ld_rest (.req(ld_rem), .pick_oh(ld_rest_oh), .valid(ld_rest_v));
      for (genvar k = 0; k < K; k++) begin : g_k
        assign ld_oh[1 + k] = ld_rest_oh[k];
        assign ld_v[1 + k]  = ld_rest_v[k];
      end
    end

    // ---- STA group: sta[0] = oldest, sta[1..NSTA-1] = lowest remaining ----
    logic [SIZE-1:0] sta_cand, sta_rem;
    assign sta_cand = ready & port_ok[NLD];
    for (genvar i = 0; i < SIZE; i++) begin : g_sta0
      assign sta_oh[0][i] = sta_cand[i] && !(|(older[i] & sta_cand));
    end
    assign sta_v[0] = |sta_cand;
    assign sta_rem  = sta_cand & ~sta_oh[0];

    if (NSTA > 1) begin : g_sta_rest
      localparam int K = NSTA - 1;
      logic [SIZE-1:0] sta_rest_oh [K];
      logic [K-1:0]    sta_rest_v;
      ttg_pick_k #(.N(SIZE), .K(K)) u_sta_rest (.req(sta_rem), .pick_oh(sta_rest_oh), .valid(sta_rest_v));
      for (genvar k = 0; k < K; k++) begin : g_k
        assign sta_oh[1 + k] = sta_rest_oh[k];
        assign sta_v[1 + k]  = sta_rest_v[k];
      end
    end

    // Apply ReplayQueue[LSU_RQ_SIZE] load credit budget (with 1-slot head_incomplete emergency bypass)
    logic [SIZE-1:0] ld_bp_oh;
    logic            ld_bp_v;
    ttg_first_set #(.N(SIZE)) u_ld_bp (.req(ld_cand & ld_head_hit), .onehot(ld_bp_oh), .any(ld_bp_v));

    logic [SIZE-1:0] ld_oh_eff [NLD];
    logic [NLD-1:0]  ld_v_eff;
    for (genvar p = 0; p < NLD; p++) begin : g_ld_eff
      if (p == 0) begin : g_p0
        assign ld_v_eff[0]  = (ld_budget != 3'd0) ? ld_v[0] : (ld_head_bypass && ld_bp_v);
        assign ld_oh_eff[0] = (ld_budget != 3'd0) ? (ld_v[0] ? ld_oh[0] : '0)
                                                  : (ld_head_bypass ? ld_bp_oh : '0);
      end else begin : g_pn
        assign ld_v_eff[p]  = ld_v[p] && (3'(p) < ld_budget);
        assign ld_oh_eff[p] = ld_v_eff[p] ? ld_oh[p] : '0;
      end
    end

    // Map onto NP physical AGUs: 0..NL-1 dedicated LD, NL..NLD-1 shared LD>STA (top-down sta[4,3,2]), NLD..NP-1
    // dedicated STA
    for (genvar p = 0; p < NL; p++) begin : g_map_ld
      assign sel_onehot[p] = ld_oh_eff[p];
      assign sel_valid[p]  = ld_v_eff[p];
    end
    for (genvar i = 0; i < NM; i++) begin : g_map_sh
      localparam int P  = NL + i;
      localparam int SK = NS + (NM - 1 - i);
      assign sel_onehot[P] = ld_v_eff[P] ? ld_oh_eff[P] : sta_oh[SK];
      assign sel_valid[P]  = ld_v_eff[P] || sta_v[SK];
    end
    for (genvar k = 0; k < NS; k++) begin : g_map_sta
      assign sel_onehot[NLD + k] = sta_oh[k];
      assign sel_valid[NLD + k]  = sta_v[k];
    end

    logic unused_pok;
    always_comb begin
      unused_pok = 1'b0;
      for (int p = 0; p < NP; p++) unused_pok ^= ^port_ok[p];
    end
  end else begin : g_serial
    // Port p takes the lowest ready slot it can serve that no earlier port took. A slot taken by a port whose
    // capabilities do not
    // overlap port p's could not be p's candidate anyway, so the chain only runs over ports with overlapping
    // capabilities.
    // Each port has its own taken / oh signals (g_port[p]) and reads only earlier ports' oh: no signal-level loop
    // (a [NP] array taken / sel_onehot would be one signal read and written across ports, a false UNOPTFLAT loop).
    for (genvar p = 0; p < NP; p++) begin : g_port
      localparam op_set_t CAP = port_cap(iq_port(QID, p));
      logic [SIZE-1:0] candidate, oh;
      logic [SIZE-1:0] taken_c [p + 1];             // taken_c[q]: slots taken by the overlapping ports 0..q-1
      assign taken_c[0] = '0;
      for (genvar q = 0; q < p; q++) begin : g_tk
        if ((port_cap(iq_port(QID, q)) & CAP) != '0) begin : g_ov
          assign taken_c[q + 1] = taken_c[q] | g_port[q].oh;
        end else begin : g_no
          assign taken_c[q + 1] = taken_c[q];
        end
      end
      assign candidate = ready & port_ok[p] & ~taken_c[p];
      assign sel_onehot[p] = oh;
      localparam bit HAS_BR = ((CAP & MASK_BR) != '0);
      if (AGE_EN && HAS_BR) begin : g_br_age
        // BR-capable INT port (Port 4/5): oldest ready BR/JUMP in parallel with ports 0..1, fallback to ALU.
        // Earlier ports in IQ_INT0/1 cannot take OP_MASK_BR slots, so br_cand is independent of taken_c[p].
        logic [SIZE-1:0] br_cand, br_oh, alu_oh;
        logic            br_v, alu_v;
        assign br_cand = ready & port_ok[p] & br_mask;
        for (genvar i = 0; i < SIZE; i++) begin : g_old
          assign br_oh[i] = br_cand[i] && !(|(older[i] & br_cand));
        end
        assign br_v = |br_cand;
        ttg_first_set #(.N(SIZE)) u_pick (.req(candidate), .onehot(alu_oh), .any(alu_v));
        assign oh           = br_v ? br_oh : alu_oh;
        assign sel_valid[p] = br_v || alu_v;
      end else begin : g_slot_prio
        ttg_first_set #(.N(SIZE)) u_pick (.req(candidate), .onehot(oh), .any(sel_valid[p]));
      end
    end
  end

endmodule

`default_nettype wire
