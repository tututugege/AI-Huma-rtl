// Golden behavioral reference for isu_iq_select (exact match to trace-model IssueQueue::schedule):
//   - IQ_LD0(20), IQ_LD1(20), IQ_STA(24): O = oldest, L = first_low, H = first_high, p1 = (O==L) ? H : L,
//     plus per-bank ld_budget (0..2) and local ld_head_bypass on IQ_LD0/IQ_LD1.
//   - IQ_STD(24): pure parallel dual-ended select (p0 = low->high, p1 = high->low, kill p1 if p1 == p0).
//   - IQ_INT0/IQ_INT1/IQ_FP(32): Q4_MOD4 4-group mod-4 interleaved dual-ended parallel 3-port select
//     (Port 4/5 keeps oldest BR priority, fallback to first free mod-4 endpoint in {lo[0..3], hi[0..3]}).
`default_nettype none

module isu_iq_select_ref
  import ttg_cfg_pkg::*;
  import isu_pkg::*;
#(
  parameter int SIZE      = 64,
  parameter int NP        = 4,
  parameter int QID       = 0,
  parameter bit AGE_EN    = 1'b0
) (
  input  logic [SIZE-1:0] ready,
  /* verilator lint_off UNUSEDSIGNAL */
  input  logic [SIZE-1:0] older [SIZE],
  input  logic [SIZE-1:0] port_ok [NP],
  input  logic [SIZE-1:0] br_mask,
  input  logic [1:0]      ld_budget,
  input  logic            ld_head_bypass,
  input  logic [SIZE-1:0] ld_head_hit,
  /* verilator lint_on UNUSEDSIGNAL */
  output logic [SIZE-1:0] sel_onehot [NP],
  output logic [NP-1:0]   sel_valid
);

  if ((QID == IQ_LD0 || QID == IQ_LD1 || QID == IQ_STA) && AGE_EN && NP == 2) begin : g_mem_split_ref
    localparam bit IS_LD_BANK = (QID == IQ_LD0) || (QID == IQ_LD1);
    always_comb begin
      int o, l, h, p0, p1, bp;
      logic [SIZE-1:0] cand;
      cand = ready & port_ok[0];
      o = -1; l = -1; h = -1; bp = -1;
      for (int i = 0; i < SIZE; i++) begin
        if (cand[i]) begin
          if (l < 0) l = i;
          h = i;
          if (o < 0 || older[o][i]) o = i;
          if (bp < 0 && ld_head_hit[i]) bp = i;
        end
      end
      p0 = o;
      p1 = (o >= 0 && o == l) ? ((h >= 0 && h != o) ? h : -1) : l;

      sel_onehot[0] = '0;
      sel_onehot[1] = '0;
      sel_valid     = '0;
      if (IS_LD_BANK) begin
        if (ld_budget != 2'd0) begin
          if (p0 >= 0) begin
            sel_onehot[0][p0] = 1'b1;
            sel_valid[0]      = 1'b1;
          end
          if (ld_budget >= 2'd2 && p1 >= 0) begin
            sel_onehot[1][p1] = 1'b1;
            sel_valid[1]      = 1'b1;
          end
        end else if (ld_head_bypass && bp >= 0) begin
          sel_onehot[0][bp] = 1'b1;
          sel_valid[0]      = 1'b1;
        end
      end else begin
        if (p0 >= 0) begin
          sel_onehot[0][p0] = 1'b1;
          sel_valid[0]      = 1'b1;
        end
        if (p1 >= 0) begin
          sel_onehot[1][p1] = 1'b1;
          sel_valid[1]      = 1'b1;
        end
      end
    end
  end else if (QID == IQ_STD && NP == 2) begin : g_std_dual_ref
    always_comb begin
      int p0, p1;
      logic [SIZE-1:0] c0, c1;
      c0 = ready & port_ok[0];
      c1 = ready & port_ok[1];
      p0 = -1; p1 = -1;
      for (int i = 0; i < SIZE; i++) begin
        if (p0 < 0 && c0[i]) p0 = i;
      end
      for (int i = SIZE - 1; i >= 0; i--) begin
        if (p1 < 0 && c1[i]) p1 = i;
      end
      if (p1 >= 0 && p1 == p0) p1 = -1;
      sel_onehot[0] = '0;
      sel_onehot[1] = '0;
      sel_valid     = '0;
      if (p0 >= 0) begin sel_onehot[0][p0] = 1'b1; sel_valid[0] = 1'b1; end
      if (p1 >= 0) begin sel_onehot[1][p1] = 1'b1; sel_valid[1] = 1'b1; end
    end
  end else if ((QID == IQ_INT0 || QID == IQ_INT1 || QID == IQ_FP) && NP == 3 && SIZE == 32) begin : g_q4_mod4_ref
    localparam op_set_t CAP2 = port_cap(iq_port(QID, 2));
    localparam bit      HAS_BR = ((CAP2 & MASK_BR) != '0);
    always_comb begin
      int p0, p1, p2;
      int cands [8];
      logic [31:0] c0, c1, c2;
      c0 = ready & port_ok[0];
      c1 = ready & port_ok[1];
      c2 = ready & port_ok[2];
      p0 = -1;
      for (int k = 0; k < 4 && p0 < 0; k++) begin
        for (int b = 0; b < 8 && p0 < 0; b++) begin
          if (c0[4 * b + k]) p0 = 4 * b + k;
        end
      end
      p1 = -1;
      for (int k = 3; k >= 0 && p1 < 0; k--) begin
        for (int b = 7; b >= 0 && p1 < 0; b--) begin
          if (c1[4 * b + k]) p1 = 4 * b + k;
        end
      end
      if (p1 >= 0 && p1 == p0) p1 = -1;

      p2 = -1;
      if (AGE_EN && HAS_BR) begin
        for (int i = 0; i < 32; i++) begin
          if (c2[i] && br_mask[i]) begin
            if (p2 < 0 || older[p2][i]) p2 = i;
          end
        end
      end
      if (p2 < 0) begin
        for (int k = 0; k < 4; k++) begin
          cands[k]     = -1;
          cands[4 + k] = -1;
          for (int b = 0; b < 8; b++) begin
            if (c2[4 * b + k]) begin
              if (cands[k] < 0) cands[k] = 4 * b + k;
              cands[4 + k] = 4 * b + k;
            end
          end
        end
        for (int j = 0; j < 8 && p2 < 0; j++) begin
          if (cands[j] >= 0 && cands[j] != p0 && cands[j] != p1) p2 = cands[j];
        end
      end

      sel_onehot[0] = '0;
      sel_onehot[1] = '0;
      sel_onehot[2] = '0;
      sel_valid     = '0;
      if (p0 >= 0) begin sel_onehot[0][p0] = 1'b1; sel_valid[0] = 1'b1; end
      if (p1 >= 0) begin sel_onehot[1][p1] = 1'b1; sel_valid[1] = 1'b1; end
      if (p2 >= 0) begin sel_onehot[2][p2] = 1'b1; sel_valid[2] = 1'b1; end
    end
  end else begin : g_serial_ref
    logic [SIZE-1:0] taken [NP];
    for (genvar p = 0; p < NP; p++) begin : g_port
      localparam op_set_t CAP = port_cap(iq_port(QID, p));
      logic [SIZE-1:0] candidate;
      always_comb begin
        taken[p] = '0;
        for (int q = 0; q < p; q++)
          if ((port_cap(iq_port(QID, q)) & CAP) != '0) taken[p] = taken[p] | sel_onehot[q];
      end
      assign candidate = ready & port_ok[p] & ~taken[p];
      localparam bit HAS_BR = ((CAP & MASK_BR) != '0);
      if (AGE_EN && HAS_BR) begin : g_br_age
        logic [SIZE-1:0] br_cand, br_oh, alu_oh;
        logic            br_v, alu_v;
        assign br_cand = candidate & br_mask;
        for (genvar i = 0; i < SIZE; i++) begin : g_old
          assign br_oh[i] = br_cand[i] && !(|(older[i] & br_cand));
        end
        assign br_v = |br_cand;
        ttg_first_set #(.N(SIZE)) u_pick (.req(candidate), .onehot(alu_oh), .any(alu_v));
        assign sel_onehot[p] = br_v ? br_oh : alu_oh;
        assign sel_valid[p]  = br_v || alu_v;
      end else begin : g_slot_prio
        ttg_first_set #(.N(SIZE)) u_pick (.req(candidate), .onehot(sel_onehot[p]), .any(sel_valid[p]));
      end
    end
  end

endmodule

`default_nettype wire
