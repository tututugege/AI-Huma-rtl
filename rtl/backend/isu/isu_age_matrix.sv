// Ref: back-end/include/IssueQueue.h  IssueQueue::schedule (OLDEST_ON_FIRST_PORT: the oldest ready uop by ROB order,
// ties: lowest slot)
`default_nettype none

// Age matrix of an issue queue: older[i][j] = slot j holds an older uop than slot i. Uops enter in program order, so a
// new slot is younger than every valid slot; slots written in the same cycle take the free slots lowest first in lane
// order, so among them the lower slot is the older one.
// Upper-triangular antisymmetric storage: stores only i < j (SIZE*(SIZE-1)/2 bits in 1D packed u_q); for any two valid
// slots i != j, older[j][i] == ~older[i][j]. Diagonal is constant 0.
module isu_age_matrix #(
  parameter int SIZE = 64
) (
  input  logic            clk,
  input  logic [SIZE-1:0] write,        // slots written this cycle
  /* verilator lint_off UNUSEDSIGNAL */ // waiver: slot_valid used only by `ifndef SYNTHESIS shadow SVA
  input  logic [SIZE-1:0] slot_valid,   // registered valid bits (before this cycle's issue / enqueue)
  /* verilator lint_on UNUSEDSIGNAL */
  output logic [SIZE-1:0] older [SIZE]  // older[i][j]: j is older than i
);

  localparam int NUM_PAIRS = (SIZE * (SIZE - 1)) / 2;

  function automatic int pair_idx(int i, int j);
    return i * SIZE - (i * (i + 1)) / 2 + (j - i - 1);
  endfunction

  logic [NUM_PAIRS-1:0] u_q, u_d;

  for (genvar i = 0; i < SIZE; i++) begin : g_row
    for (genvar j = 0; j < SIZE; j++) begin : g_col
      if (i == j) begin : g_diag
        assign older[i][j] = 1'b0;
      end else if (i < j) begin : g_upper
        localparam int PIDX = pair_idx(i, j);
        // write[j] makes j younger than i (even if write[i] also fires, since i < j);
        // write[i] alone makes i younger than any older valid j.
        assign u_d[PIDX]   = write[j] ? 1'b0 : (write[i] ? 1'b1 : u_q[PIDX]);
        assign older[i][j] = u_q[PIDX];
      end else begin : g_lower
        localparam int PIDX = pair_idx(j, i);
        assign older[i][j] = ~u_q[PIDX];
      end
    end
  end

  always_ff @(posedge clk) u_q <= u_d;

`ifndef SYNTHESIS
  logic [SIZE-1:0] m_ref_q [SIZE];
  logic [SIZE-1:0] m_ref_d [SIZE];
  always_comb begin
    for (int i = 0; i < SIZE; i++) begin
      for (int j = 0; j < SIZE; j++) begin
        if (i == j)
          m_ref_d[i][j] = 1'b0;
        else
          m_ref_d[i][j] = write[i] ? ((slot_valid[j] && !write[j]) || (write[j] && (j < i)))
                                   : (write[j] ? 1'b0 : m_ref_q[i][j]);
      end
    end
  end
  always_ff @(posedge clk) begin
    for (int i = 0; i < SIZE; i++) m_ref_q[i] <= m_ref_d[i];
  end
  logic tri_eq_ok;
  always_comb begin
    tri_eq_ok = 1'b1;
    for (int i = 0; i < SIZE; i++) begin
      for (int j = 0; j < SIZE; j++) begin
        if (slot_valid[i] && slot_valid[j] && (older[i][j] != m_ref_q[i][j]))
          tri_eq_ok = 1'b0;
      end
    end
  end
  assert property (@(posedge clk) tri_eq_ok)
    else $error("[isu_age_matrix] upper-triangular antisymmetric matrix diverged from full shadow matrix");
`endif

endmodule

`default_nettype wire
