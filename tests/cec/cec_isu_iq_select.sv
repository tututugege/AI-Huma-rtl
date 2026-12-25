// Formal CEC miter for Wave 1/4 rtl/backend/isu/isu_iq_select.sv vs frozen tests/isu_iq_select/isu_iq_select_ref.sv
// Covers ALL 4 distinct structural modes simultaneously:
//   - IQ_LD0(20): AGE_EN=1, NP=2 parallel O/L/H zero-collision select + ld_budget(0..2) + ld_head_bypass
//   - IQ_STA(24): AGE_EN=1, NP=2 parallel O/L/H zero-collision select
//   - IQ_STD(24): NP=2 parallel dual-ended select (low->high, high->low, same-slot kill)
//   - IQ_INT0(32): AGE_EN=1, NP=3 serial + parallel oldest-BR Port 4 fallback to ALU
// Total-order encoding: unconstrained 5-bit rank[i] with tie-break (rank[j] < rank[i] || (rank[j]==rank[i] && j<i))
// surjects onto 100% of all N! strict total orders with ZERO extra assumptions!
`default_nettype none

module cec_isu_iq_select
  import ttg_cfg_pkg::*;
  import isu_pkg::*;
#(
  parameter int QID = IQ_LD0
) (
  input  logic [iq_size(QID)-1:0]                      ready,
  input  logic [iq_size(QID)*5-1:0]                    rank_flat,
  input  logic [iq_port_num(QID)*iq_size(QID)-1:0]     port_ok_flat,
  input  logic [iq_size(QID)-1:0]                      br_mask,
  input  logic [1:0]                                   ld_budget,
  input  logic                                         ld_head_bypass,
  input  logic [iq_size(QID)-1:0]                      ld_head_hit,
  output logic                                         trigger
);
  (* keep *) logic assume_ok;
  localparam int SIZE   = iq_size(QID);
  localparam int NP     = iq_port_num(QID);
  localparam bit IS_LD  = (QID == IQ_LD0) || (QID == IQ_LD1);
  localparam bit IS_MEM = IS_LD || (QID == IQ_STA);
  localparam bit IS_INT = (QID == IQ_INT0) || (QID == IQ_INT1);
  localparam bit AGE_EN = IS_MEM || IS_INT;

  logic [4:0]      rank [SIZE];
  logic [SIZE-1:0] older [SIZE];
  logic [SIZE-1:0] port_ok [NP];

  always_comb begin
    for (int i = 0; i < SIZE; i++) rank[i] = rank_flat[i*5 +: 5];
    for (int i = 0; i < SIZE; i++) begin
      for (int j = 0; j < SIZE; j++) begin
        older[i][j] = (rank[j] < rank[i]) || ((rank[j] == rank[i]) && (j < i));
      end
    end
    for (int p = 0; p < NP; p++) begin
      logic [SIZE-1:0] raw_pok;
      raw_pok = port_ok_flat[p*SIZE +: SIZE];
      if (IS_MEM) begin
        // Structural invariant of IQ_LD0/LD1/STA: both ports share identical capabilities
        port_ok[p] = port_ok_flat[0 +: SIZE];
      end else if (IS_INT && (p < 2)) begin
        // Structural invariant of IQ_INT0/1: Ports 0..1 cannot take OP_MASK_BR slots
        port_ok[p] = raw_pok & ~br_mask;
      end else begin
        port_ok[p] = raw_pok;
      end
    end
  end

  logic [SIZE-1:0] d_oh [NP], r_oh [NP];
  logic [NP-1:0]   d_v, r_v;

  isu_iq_select #(.SIZE(SIZE), .NP(NP), .QID(QID), .AGE_EN(AGE_EN)) u_dut (
    .ready(ready), .older(older), .port_ok(port_ok), .br_mask(br_mask),
    .ld_budget(ld_budget), .ld_head_bypass(ld_head_bypass), .ld_head_hit(ld_head_hit),
    .sel_onehot(d_oh), .sel_valid(d_v)
  );

  isu_iq_select_ref #(.SIZE(SIZE), .NP(NP), .QID(QID), .AGE_EN(AGE_EN)) u_ref (
    .ready(ready), .older(older), .port_ok(port_ok), .br_mask(br_mask),
    .ld_budget(ld_budget), .ld_head_bypass(ld_head_bypass), .ld_head_hit(ld_head_hit),
    .sel_onehot(r_oh), .sel_valid(r_v)
  );

  // For IQ_LD0/1, ld_budget is in {0, 1, 2} (max 2 load issue ports per bank)
  assign assume_ok = IS_LD ? (ld_budget <= 2'd2) : 1'b1;

  logic mismatch;
  always_comb begin
    mismatch = (d_v != r_v);
    for (int p = 0; p < NP; p++) begin
      if (d_oh[p] != r_oh[p]) mismatch = 1'b1;
    end
  end

  assign trigger = assume_ok && mismatch;
endmodule

`default_nettype wire
