// Ref: back-end/include/IssueQueue.h  IssueQueue::schedule  (IQ_SLOT_PRIORITY: lowest slot first, port-centric)
`default_nettype none

// Issue-queue port selector:
//   - Split memory sub-IQs (IQ_LD0(20), IQ_LD1(20), IQ_STA(24), AGE_EN=1, NP=2):
//     100% parallel zero-collision select: O = oldest(N) || L = first_low(N) || H = first_high(N),
//     p0 = O, p1 = has_two ? (O == L ? H : L) : 0 (has_two = l_v && !|(l_oh & h_oh)).
//     IQ_LD0/LD1 apply pre-select per-bank ld_budget (0..2) and local ld_head_bypass -> port 0.
//   - IQ_STD(24) (NP=2): pure parallel dual-ended select (p0 = first_low, p1 = first_high),
//     1-gate same-slot kill (both ports are symmetric; AMO.RMW runs post-STQ in LSU lp_amo).
//   - IQ_INT0(32) / IQ_INT1(32) / IQ_FP(32) (NP=3): stateless Q4_MOD4 4-group mod-4 interleaved
//     dual-ended parallel 3-port select (ZERO serial taken chain, ZERO color FFs, 0% 2-slot collision,
//     100% 0-collision on slots 0..7; Port 4/5 keeps parallel oldest-BR priority).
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
  output logic [NP-1:0]   sel_valid,            // port found a slot
  // Q4_MOD4 Stage-A group one-hots & Stage-B picks exported for parallel 19-bit fast-wake/cancel pre-mux in isu_iq
  output logic [7:0]      q4_p0_goh    [4],
  output logic [7:0]      q4_p1_goh    [4],
  output logic [7:0]      q4_p2_lo_goh [4],
  output logic [7:0]      q4_p2_hi_goh [4],
  output logic [3:0]      q4_p0_gsel,
  output logic [3:0]      q4_p1_gsel,
  output logic [7:0]      q4_pick8,
  output logic            q4_br_v,
  output logic [SIZE-1:0] q4_br_oh
);

  // Flat 2-gate 8-bit priority encoder (NOR4 + AND3) replacing 4-gate Kogge-Stone in Q4_MOD4 Stage A & pick8
  function automatic logic [7:0] first_set8_oh(input logic [7:0] r);
    logic [7:0] oh;
    logic       z01, z02, z03, z4, z45, z46;
    z01 = ~(r[0] | r[1]);
    z02 = ~(r[0] | r[1] | r[2]);
    z03 = ~(r[0] | r[1] | r[2] | r[3]);
    z4  = ~r[4];
    z45 = ~(r[4] | r[5]);
    z46 = ~(r[4] | r[5] | r[6]);
    oh[0] = r[0];
    oh[1] = r[1] & ~r[0];
    oh[2] = r[2] & z01;
    oh[3] = r[3] & z02;
    oh[4] = r[4] & z03;
    oh[5] = r[5] & z03 & z4;
    oh[6] = r[6] & z03 & z45;
    oh[7] = r[7] & z03 & z46;
    return oh;
  endfunction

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
    for (genvar k = 0; k < 4; k++) begin : g_q4z
      assign q4_p0_goh[k]    = '0;
      assign q4_p1_goh[k]    = '0;
      assign q4_p2_lo_goh[k] = '0;
      assign q4_p2_hi_goh[k] = '0;
    end
    assign q4_p0_gsel = '0;
    assign q4_p1_gsel = '0;
    assign q4_pick8   = '0;
    assign q4_br_v    = 1'b0;
    assign q4_br_oh   = '0;
  end else if (QID == IQ_STD && NP == 2) begin : g_std_dual
    // IQ_STD(24): pure parallel dual-ended select (p0 = low->high, p1 = high->low)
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
    for (genvar k = 0; k < 4; k++) begin : g_q4z
      assign q4_p0_goh[k]    = '0;
      assign q4_p1_goh[k]    = '0;
      assign q4_p2_lo_goh[k] = '0;
      assign q4_p2_hi_goh[k] = '0;
    end
    assign q4_p0_gsel = '0;
    assign q4_p1_gsel = '0;
    assign q4_pick8   = '0;
    assign q4_br_v    = 1'b0;
    assign q4_br_oh   = '0;
  end else if ((QID == IQ_INT0 || QID == IQ_INT1 || QID == IQ_FP) && NP == 3 && SIZE == 32) begin : g_q4_mod4
    // Stateless Q4_MOD4: partition 32 slots into 4 mod-4 interleaved 8-bit groups G_k = {4*b + k : b=0..7}.
    //   Stage A (parallel 8-bit first_set): per-group p0_lo, p1_hi, p2_lo, p2_hi + 4-bit p0_gsel/p1_gsel.
    //   Stage B (local 8-bit overlap checks): p1 same_slot kill; p2 free8 = {hi_free, lo_free} -> ttg_first_set(8).
    //   BR-capable Port 4/5 (AGE_EN && HAS_BR) runs parallel oldest-BR and muxes over alu2_oh.
    localparam op_set_t CAP2 = port_cap(iq_port(QID, 2));
    localparam bit      HAS_BR = ((CAP2 & MASK_BR) != '0);

    logic [31:0] cand0, cand1, cand2;
    logic [7:0]  c0_g [4], c1_grev [4], c2_g [4], c2_grev [4];
    logic [7:0]  p0_goh [4], p1_goh_rev [4], p1_goh [4];
    logic [7:0]  p2_lo_goh [4], p2_hi_goh_rev [4], p2_hi_goh [4];
    logic [3:0]  p0_gv, p1_gv, p2_gv, p2_gv_hi_unused;
    logic [3:0]  p0_gsel, p1_gv_rev, p1_gsel_rev, p1_gsel;
    logic        p0_v, p1_v;
    logic [3:0]  g_same01;
    logic        same_slot;
    logic [3:0]  lo_eq0, lo_eq1, hi_eq0, hi_eq1;
    logic [3:0]  lo_free, hi_free;
    logic [7:0]  free8, pick8;
    logic        alu2_v;
    logic [31:0] alu2_oh;

    assign cand0 = ready & port_ok[0];
    assign cand1 = ready & port_ok[1];
    assign cand2 = ready & port_ok[2];

    for (genvar k = 0; k < 4; k++) begin : g_grp
      for (genvar b = 0; b < 8; b++) begin : g_bit
        assign c0_g[k][b]    = cand0[4 * b + k];
        assign c1_grev[k][b] = cand1[4 * (7 - b) + k];
        assign c2_g[k][b]    = cand2[4 * b + k];
        assign c2_grev[k][b] = cand2[4 * (7 - b) + k];
        assign p1_goh[k][b]    = p1_goh_rev[k][7 - b];
        assign p2_hi_goh[k][b] = p2_hi_goh_rev[k][7 - b];
      end
      assign p0_goh[k]        = first_set8_oh(c0_g[k]);
      assign p0_gv[k]         = |c0_g[k];
      assign p1_goh_rev[k]    = first_set8_oh(c1_grev[k]);
      assign p1_gv[k]         = |c1_grev[k];
      assign p2_lo_goh[k]     = first_set8_oh(c2_g[k]);
      assign p2_gv[k]         = |c2_g[k];
      assign p2_hi_goh_rev[k] = first_set8_oh(c2_grev[k]);
      assign p2_gv_hi_unused[k] = 1'b0;
      assign p1_gv_rev[k] = p1_gv[3 - k];
      assign p1_gsel[k]   = p1_gsel_rev[3 - k];
    end

    ttg_first_set #(.N(4)) u_p0_gsel (.req(p0_gv),     .onehot(p0_gsel),     .any(p0_v));
    ttg_first_set #(.N(4)) u_p1_gsel (.req(p1_gv_rev), .onehot(p1_gsel_rev), .any(p1_v));

    for (genvar k = 0; k < 4; k++) begin : g_ov
      logic [3:0] l0_n, l1_n, h0_n, h1_n;
      for (genvar j = 0; j < 4; j++) begin : g_eq
        assign l0_n[j] = ~((p2_lo_goh[k][2*j] & p0_goh[k][2*j]) | (p2_lo_goh[k][2*j+1] & p0_goh[k][2*j+1]));
        assign l1_n[j] = ~((p2_lo_goh[k][2*j] & p1_goh[k][2*j]) | (p2_lo_goh[k][2*j+1] & p1_goh[k][2*j+1]));
        assign h0_n[j] = ~((p2_hi_goh[k][2*j] & p0_goh[k][2*j]) | (p2_hi_goh[k][2*j+1] & p0_goh[k][2*j+1]));
        assign h1_n[j] = ~((p2_hi_goh[k][2*j] & p1_goh[k][2*j]) | (p2_hi_goh[k][2*j+1] & p1_goh[k][2*j+1]));
      end
      assign g_same01[k] = p0_gsel[k] && p1_gsel[k] && (|(p0_goh[k] & p1_goh[k]));
      assign lo_eq0[k]   = ~(&l0_n);
      assign lo_eq1[k]   = ~(&l1_n);
      assign hi_eq0[k]   = ~(&h0_n);
      assign hi_eq1[k]   = ~(&h1_n);
      // Note: when same_slot==1, p1_raw == p0 so lo_eq1/hi_eq1 is strictly implied by lo_eq0/hi_eq0;
      // omitting !same_slot keeps p2 completely off the same_slot chain.
      assign lo_free[k]  = p2_gv[k] && !(p0_gsel[k] && lo_eq0[k]) && !(p1_gsel[k] && lo_eq1[k]);
      assign hi_free[k]  = p2_gv[k] && !(p0_gsel[k] && hi_eq0[k]) && !(p1_gsel[k] && hi_eq1[k]);
    end
    assign same_slot = |g_same01;

    logic        br_v_eff;
    logic [31:0] br_oh_eff;
    if (AGE_EN && HAS_BR) begin : g_p2_br_pre
      logic [31:0] br_cand;
      assign br_cand = cand2 & br_mask;
      for (genvar i = 0; i < 32; i++) begin : g_old
        assign br_oh_eff[i] = br_cand[i] && !(|(older[i] & br_cand));
      end
      assign br_v_eff = |br_cand;
    end else begin : g_p2_nobr_pre
      assign br_v_eff  = 1'b0;
      assign br_oh_eff = '0;
    end

    // Gate free8 with early !br_v_eff so pick8 == 0 whenever BR wins (eliminates post-pick8 2:1 br_v mux in isu_iq!)
    assign free8  = {hi_free, lo_free} & {8{!br_v_eff}};
    assign pick8  = first_set8_oh(free8);
    assign alu2_v = |free8;

    for (genvar k = 0; k < 4; k++) begin : g_out
      assign q4_p0_goh[k]    = p0_goh[k];
      assign q4_p1_goh[k]    = p1_goh[k];
      assign q4_p2_lo_goh[k] = p2_lo_goh[k];
      assign q4_p2_hi_goh[k] = p2_hi_goh[k];
      for (genvar b = 0; b < 8; b++) begin : g_b
        assign sel_onehot[0][4 * b + k] = p0_gsel[k] && p0_goh[k][b];
        assign sel_onehot[1][4 * b + k] = p1_gsel[k] && !same_slot && p1_goh[k][b];
        assign alu2_oh[4 * b + k]       = (pick8[k] && p2_lo_goh[k][b]) || (pick8[4 + k] && p2_hi_goh[k][b]);
      end
    end
    assign q4_p0_gsel   = p0_gsel;
    assign q4_p1_gsel   = p1_gsel;
    assign q4_pick8     = pick8;
    assign sel_valid[0] = p0_v;
    assign sel_valid[1] = p1_v && !same_slot;

    assign sel_onehot[2] = br_oh_eff | alu2_oh;
    assign sel_valid[2]  = br_v_eff || alu2_v;
    assign q4_br_v       = br_v_eff;
    assign q4_br_oh      = br_oh_eff;

    /* verilator lint_off UNUSEDSIGNAL */  // waiver: p2_gv_hi_unused[k] == p2_gv[k]
    logic unused_q4;
    assign unused_q4 = ^p2_gv_hi_unused;
    /* verilator lint_on UNUSEDSIGNAL */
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
    for (genvar k = 0; k < 4; k++) begin : g_q4z
      assign q4_p0_goh[k]    = '0;
      assign q4_p1_goh[k]    = '0;
      assign q4_p2_lo_goh[k] = '0;
      assign q4_p2_hi_goh[k] = '0;
    end
    assign q4_p0_gsel = '0;
    assign q4_p1_gsel = '0;
    assign q4_pick8   = '0;
    assign q4_br_v    = 1'b0;
    assign q4_br_oh   = '0;
  end

endmodule

`default_nettype wire
