// Ref: back-end/include/IssueQueue.h  IssueQueue::schedule  (IQ_SLOT_PRIORITY: lowest slot first, port-centric)
`default_nettype none

// Issue-queue port selector:
//   - Split memory sub-IQs (IQ_LD0(20), IQ_LD1(20), IQ_STA(24), AGE_EN=1, NP=2):
//     100% parallel zero-collision select: O = oldest(N) || L = first_low(N) || H = first_high(N),
//     p0 = O, p1 = has_two ? (O == L ? H : L) : 0 (has_two = l_v && !|(l_oh & h_oh)).
//     IQ_LD0/LD1 apply pre-select per-bank ld_budget (0..2) and local ld_head_bypass -> port 0.
//   - IQ_STD(24) (NP=2): pure parallel dual-ended select (p0 = first_low, p1 = first_high with PORT_NO_AMO
//     in port_ok[1]), 1-gate same-slot kill (AMO src1_en mutex is applied in isu_iq).
//   - IQ_INT0 / IQ_INT1 / IQ_FP: unchanged port-by-port select (BR-capable Port 4/5 oldest BR, fallback ALU).
module isu_iq_select
  import ttg_cfg_pkg::*;
  import isu_pkg::*;
#(
  parameter int SIZE      = 64,
  parameter int NP        = 4,
  parameter int QID       = 0,                  // issue queue number (its ports: isu_pkg iq_port)
  parameter bit AGE_EN    = 1'b0
) (
  input  logic [SIZE-1:0] ready,
  /* verilator lint_off UNUSEDSIGNAL */   // waiver: read only by a queue with AGE_EN
  input  logic [SIZE-1:0] older [SIZE],         // age matrix: older[i][j] = slot j is older than slot i
  /* verilator lint_on UNUSEDSIGNAL */
  input  logic [SIZE-1:0] port_ok [NP],         // slots port p may take this cycle (cap_match & completion cycle free)
  /* verilator lint_off UNUSEDSIGNAL */   // waiver: br_mask read only by INT0/INT1; ld_* read only by IQ_LD0/IQ_LD1
  input  logic [SIZE-1:0] br_mask,              // per-slot OP_MASK_BR flag (registered in isu_iq)
  input  logic [1:0]      ld_budget,            // pre-select per-bank ReplayQueue load credit (0..2)
  input  logic            ld_head_bypass,       // allow 1 emergency load matching head_incomplete_rob_idx
  input  logic [SIZE-1:0] ld_head_hit,          // slot_uop[i].rob_idx == head_incomplete_rob_idx
  /* verilator lint_on UNUSEDSIGNAL */
  output logic [SIZE-1:0] sel_onehot [NP],      // slot chosen by each port (all zero when none)
  output logic [NP-1:0]   sel_valid             // port found a slot
);

  if ((QID == IQ_LD0 || QID == IQ_LD1 || QID == IQ_STA) && AGE_EN && NP == 2) begin : g_mem_split
    localparam bit IS_LD_BANK = (QID == IQ_LD0) || (QID == IQ_LD1);

    logic [SIZE-1:0] cand, cand_rev;
    logic [SIZE-1:0] o_oh, l_oh, h_oh_rev, h_oh;
    logic [SIZE-1:0] l_oh_g, h_oh_g, p1_oh;
    logic            o_v, l_v, h_v_unused, has_two, o_eq_l;

    assign cand = ready & port_ok[0];
    for (genvar i = 0; i < SIZE; i++) begin : g_old
      assign o_oh[i]     = cand[i] && !(|(older[i] & cand));
      assign cand_rev[i] = cand[SIZE - 1 - i];
      assign h_oh[i]     = h_oh_rev[SIZE - 1 - i];
    end
    assign o_v = |cand;

    ttg_first_set #(.N(SIZE)) u_first_low  (.req(cand),     .onehot(l_oh),     .any(l_v));
    ttg_first_set #(.N(SIZE)) u_first_high (.req(cand_rev), .onehot(h_oh_rev), .any(h_v_unused));

    // has_two = (|cand| >= 2) depends solely on early L and H (~85ps), ready ~60ps before O (~150ps).
    // Pre-gating l_oh/h_oh leaves a single 2:1 mux controlled by o_eq_l = |(o_oh & l_oh).
    assign has_two = l_v && !(|(l_oh & h_oh));
    assign o_eq_l  = |(o_oh & l_oh);
    assign l_oh_g  = has_two ? l_oh : '0;
    assign h_oh_g  = has_two ? h_oh : '0;
    assign p1_oh   = o_eq_l ? h_oh_g : l_oh_g;

    if (IS_LD_BANK) begin : g_ld_bank
      logic [SIZE-1:0] bp_oh;
      logic            bp_v;
      ttg_first_set #(.N(SIZE)) u_ld_bp (.req(cand & ld_head_hit), .onehot(bp_oh), .any(bp_v));

      assign sel_valid[0]  = (ld_budget != 2'd0) ? o_v : (ld_head_bypass && bp_v);
      assign sel_onehot[0] = (ld_budget != 2'd0) ? (o_v ? o_oh : '0)
                                                 : (ld_head_bypass ? bp_oh : '0);
      assign sel_valid[1]  = has_two && (ld_budget >= 2'd2);
      assign sel_onehot[1] = sel_valid[1] ? p1_oh : '0;
    end else begin : g_sta_bank
      assign sel_valid[0]  = o_v;
      assign sel_onehot[0] = o_v ? o_oh : '0;
      assign sel_valid[1]  = has_two;
      assign sel_onehot[1] = p1_oh;
    end

    /* verilator lint_off UNUSEDSIGNAL */  // waiver: port_ok[1] == port_ok[0] and h_v_unused == l_v
    logic unused_mem;
    assign unused_mem = (^port_ok[1]) ^ h_v_unused;
    /* verilator lint_on UNUSEDSIGNAL */
  end else if (QID == IQ_STD && NP == 2) begin : g_std_dual
    // IQ_STD(24): pure parallel dual-ended select (p0 = low->high, p1 = high->low with PORT_NO_AMO in port_ok[1])
    logic [SIZE-1:0] cand0, cand1, cand1_rev;
    logic [SIZE-1:0] oh0, oh1_rev, oh1;
    logic            v0, v1, same_slot;

    assign cand0 = ready & port_ok[0];
    assign cand1 = ready & port_ok[1];
    for (genvar i = 0; i < SIZE; i++) begin : g_rev
      assign cand1_rev[i] = cand1[SIZE - 1 - i];
      assign oh1[i]       = oh1_rev[SIZE - 1 - i];
    end
    ttg_first_set #(.N(SIZE)) u_std0 (.req(cand0),     .onehot(oh0),     .any(v0));
    ttg_first_set #(.N(SIZE)) u_std1 (.req(cand1_rev), .onehot(oh1_rev), .any(v1));

    assign same_slot     = |(oh0 & oh1);
    assign sel_onehot[0] = oh0;
    assign sel_valid[0]  = v0;
    assign sel_onehot[1] = same_slot ? '0 : oh1;
    assign sel_valid[1]  = v1 && !same_slot;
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
