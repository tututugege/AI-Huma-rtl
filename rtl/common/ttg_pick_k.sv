// Ref: (new common primitive) parallel K-way lowest-set-bit picker (binary divide-and-conquer prefix tree)
`default_nettype none

// Given an N-bit vector `req`, picks the 1st, 2nd, ..., K-th lowest set bits in parallel:
//   pick_oh[k][i] = 1 iff bit i is the (k+1)-th lowest set bit of req (one-hot per k, or 0 if < k+1 bits set)
//   valid[k]      = 1 iff req has at least (k+1) set bits
// Uses a binary divide-and-conquer (Sklansky) prefix counting tree with small CW-bit adders saturated at K
// (CW = $clog2(K + 1), O(log N) depth, O(N * log N * log K) tree + O(N * K * log K) rank compare).
module ttg_pick_k #(
  parameter int N = 8,
  parameter int K = 4
) (
  input  logic [N-1:0] req,
  output logic [N-1:0] pick_oh [K],
  output logic [K-1:0] valid
);

  localparam int STAGES = (N > 1) ? $clog2(N) : 0;
  localparam int CW     = $clog2(K + 1);

  function automatic logic [CW-1:0] sat_add(input logic [CW-1:0] a, input logic [CW-1:0] b);
    logic [CW:0] s;
    s = {1'b0, a} + {1'b0, b};
    return (s > (CW + 1)'(K)) ? CW'(K) : s[CW-1:0];
  endfunction

  // Inclusive prefix counts saturated at K: pre[s * N + i] holds count over sub-range [blk..i]
  logic [CW-1:0] pre [(STAGES + 1) * N];

  for (genvar i = 0; i < N; i++) begin : g_init
    assign pre[i] = CW'(req[i]);
  end

  for (genvar s = 0; s < STAGES; s++) begin : g_stage
    localparam int HALF = 1 << s;
    for (genvar i = 0; i < N; i++) begin : g_elem
      if ((i & HALF) != 0) begin : g_add
        localparam int LEFT_IDX = (i & ~(HALF - 1)) - 1;
        assign pre[(s + 1) * N + i] = sat_add(pre[s * N + LEFT_IDX], pre[s * N + i]);
      end else begin : g_pass
        assign pre[(s + 1) * N + i] = pre[s * N + i];
      end
    end
  end

  for (genvar k = 0; k < K; k++) begin : g_k
    for (genvar i = 0; i < N; i++) begin : g_i
      if (i < k) begin : g_zero
        assign pick_oh[k][i] = 1'b0;
      end else if (i == 0) begin : g_first
        assign pick_oh[k][i] = req[0];
      end else begin : g_cmp
        assign pick_oh[k][i] = req[i] && (pre[STAGES * N + i - 1] == CW'(k));
      end
    end
    if (k >= N) begin : g_vzero
      assign valid[k] = 1'b0;
    end else begin : g_vcmp
      assign valid[k] = (pre[STAGES * N + N - 1] > CW'(k));
    end
  end

endmodule

`default_nettype wire
