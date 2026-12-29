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

  if ((N == 32) && (K == 4)) begin : g_u32x4
    // Zero-XOR 4x8 4-bit unary thermometer picker (replaces 5-stage binary sat_add tree; ~6 lv vs 14 lv)
    function automatic logic [3:0] unary4(input logic [3:0] x);
      logic p01, p23, g01, g23;
      p01 = x[0] | x[1];
      p23 = x[2] | x[3];
      g01 = x[0] & x[1];
      g23 = x[2] & x[3];
      return {g01 & g23, (g01 & p23) | (g23 & p01), g01 | g23 | (p01 & p23), p01 | p23};
    endfunction

    function automatic logic [3:0] unary_add4(input logic [3:0] a, input logic [3:0] b);
      logic [3:0] c;
      c[0] = a[0] | b[0];
      c[1] = a[1] | b[1] | (a[0] & b[0]);
      c[2] = a[2] | b[2] | (a[1] & b[0]) | (a[0] & b[1]);
      c[3] = a[3] | b[3] | (a[2] & b[0]) | (a[1] & b[1]) | (a[0] & b[2]);
      return c;
    endfunction

    function automatic logic [3:0][3:0] nibble_oh4(input logic [3:0] n);
      logic [3:0][3:0] oh;
      logic            s01, c01, one02, two02;
      s01   = (n[0] & !n[1]) | (!n[0] & n[1]);
      c01   = n[0] & n[1];
      one02 = (n[0] & !n[1] & !n[2]) | (!n[0] & n[1] & !n[2]) | (!n[0] & !n[1] & n[2]);
      two02 = (n[0] & n[1] & !n[2]) | (n[0] & !n[1] & n[2]) | (!n[0] & n[1] & n[2]);
      oh = '0;
      oh[0][0] = n[0];
      oh[0][1] = n[1] & !n[0];
      oh[0][2] = n[2] & !n[1] & !n[0];
      oh[0][3] = n[3] & !n[2] & !n[1] & !n[0];
      oh[1][1] = n[1] & n[0];
      oh[1][2] = n[2] & s01;
      oh[1][3] = n[3] & one02;
      oh[2][2] = n[2] & c01;
      oh[2][3] = n[3] & two02;
      oh[3][3] = n[3] & n[2] & n[1] & n[0];
      return oh;
    endfunction

    logic [3:0][3:0]      gc, pre, pre_eq;
    logic [3:0]           g01, g23;
    logic [3:0][3:0][7:0] loc_oh;

    always_comb begin
      for (int g = 0; g < 4; g++) begin
        logic [7:0]      x;
        logic [3:0]      lo, hi, u_lo, u_hi;
        logic [4:0]      lo_eq;
        logic [3:0][3:0] lo_oh, hi_oh;
        x     = req[g * 8 +: 8];
        lo    = x[3:0];
        hi    = x[7:4];
        u_lo  = unary4(lo);
        u_hi  = unary4(hi);
        gc[g] = unary_add4(u_lo, u_hi);
        lo_oh = nibble_oh4(lo);
        hi_oh = nibble_oh4(hi);

        lo_eq[0] = !u_lo[0];
        lo_eq[1] =  u_lo[0] && !u_lo[1];
        lo_eq[2] =  u_lo[1] && !u_lo[2];
        lo_eq[3] =  u_lo[2] && !u_lo[3];
        lo_eq[4] =  u_lo[3];

        for (int r = 0; r < 4; r++) begin
          logic [3:0] hi_sel;
          hi_sel = 4'b0000;
          for (int c = 0; c <= r; c++) begin
            hi_sel = hi_sel | ({4{lo_eq[c]}} & hi_oh[r - c]);
          end
          loc_oh[g][r] = {hi_sel, lo_oh[r]};
        end
      end

      g01    = unary_add4(gc[0], gc[1]);
      g23    = unary_add4(gc[2], gc[3]);
      pre[0] = 4'b0000;
      pre[1] = gc[0];
      pre[2] = g01;
      pre[3] = unary_add4(g01, gc[2]);
      valid  = unary_add4(g01, g23);

      for (int g = 0; g < 4; g++) begin
        pre_eq[g][0] = !pre[g][0];
        for (int c = 1; c < 4; c++) pre_eq[g][c] = pre[g][c - 1] && !pre[g][c];
      end

      for (int k = 0; k < 4; k++) begin
        logic [3:0][7:0] goh;
        goh[0] = loc_oh[0][k];
        for (int g = 1; g < 4; g++) begin
          logic [7:0] oh_g;
          oh_g = 8'd0;
          for (int c = 0; c <= k; c++) begin
            oh_g = oh_g | ({8{pre_eq[g][c]}} & loc_oh[g][k - c]);
          end
          goh[g] = oh_g;
        end
        pick_oh[k] = {goh[3], goh[2], goh[1], goh[0]};
      end
    end
  end else begin : g_gen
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
  end

endmodule

`default_nettype wire
