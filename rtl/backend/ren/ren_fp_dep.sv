// Ref: back-end/Ren.cpp  class Ren  Ren::comb_rename (F/D: same-cycle bypass inside the FP domain)
`default_nettype none

// FP version of ren_dep_check: four lookups per slot (src1, src2, src3, old destination) take the destination register
// of the nearest older slot of the group that writes the same FP register. f0 is a register: no special case.
module ren_fp_dep
  import ttg_cfg_pkg::*;
  import ren_pkg::*;
#(
  parameter int N      = DECODE_WIDTH,
  parameter int AREG_W = $bits(areg_t),
  parameter int PREG_W = $bits(preg_t)
) (
  input  logic [N-2:0]          producer,    // older slot is valid and writes an FP register (youngest: nobody's older)
  input  areg_t                 dest_areg [N],
  input  logic [N*4*AREG_W-1:0] look_areg,   // flattened [N][4]: src1, src2, src3, old destination
  input  preg_t                 alloc_reg [N], // FP register newly allocated to slot j
  input  logic [N*4*PREG_W-1:0] look_rat,    // flattened [N][4]: FP RAT lookups
  output logic [N*4*PREG_W-1:0] look_preg
);

  for (genvar i = 0; i < N; i++) begin : g_slot
    for (genvar q = 0; q < 4; q++) begin : g_look
      localparam int LK = i * 4 + q;
      if (i == 0) begin : g_first
        /* verilator lint_off UNUSEDSIGNAL */
        areg_t unused_areg0;
        /* verilator lint_on UNUSEDSIGNAL */
        assign unused_areg0 = areg_t'(look_areg[LK * AREG_W +: AREG_W]);
        assign look_preg[LK * PREG_W +: PREG_W] = look_rat[LK * PREG_W +: PREG_W];
      end else begin : g_later
        logic [N-1:0] hit;
        logic         any_hit;
        preg_t        older [N];
        preg_t        value;
        areg_t        cur_areg;
        preg_t        cur_rat;
        assign cur_areg = areg_t'(look_areg[LK * AREG_W +: AREG_W]);
        assign cur_rat  = preg_t'(look_rat[LK * PREG_W +: PREG_W]);
        for (genvar j = 0; j < N; j++) begin : g_older
          if (j < i) begin : g_yes
            assign older[j] = alloc_reg[j];
            assign hit[j]   = producer[j] & (cur_areg == dest_areg[j]);
          end else begin : g_no
            assign older[j] = '0;
            assign hit[j]   = 1'b0;
          end
        end
        ren_last_write #(.N(N), .W(PRF_IDX_WIDTH)) u_lw (.hit(hit), .data(older), .any(any_hit), .value(value));
        assign look_preg[LK * PREG_W +: PREG_W] = any_hit ? value : cur_rat;
      end
    end
  end

endmodule

`default_nettype wire
