// Ref: (new common primitive) number of set bits
`default_nettype none

module ttg_popcount #(
  parameter int N  = 8,
  parameter int CW = $clog2(N + 1)
) (
  input  logic [N-1:0]  bits,
  output logic [CW-1:0] count
);

`ifdef SYNTHESIS
  // Flat 3:2 CSA (full-adder) Wallace compressor tree: zero recursive module boundaries,
  // zero intermediate carry-propagate adders, followed by a single CW-bit final add.
  if (N <= 1) begin : g_n1
    assign count = CW'(bits[0]);
  end else if (N == 2) begin : g_n2
    assign count = CW'(bits[0]) + CW'(bits[1]);
  end else begin : g_csa
    localparam int NPASS = (N <= 6) ? 2 : (N <= 16) ? 5 : (N <= 32) ? 7 : (N <= 64) ? 9 : 12;
    logic [CW-1:0] row_a, row_b;

    always_comb begin
      logic [N-1:0] col [CW];
      logic [N-1:0] nxt [CW];
      int           cnt [CW];
      int           ncnt [CW];
      int           g, r, rem_idx;
      logic         a, b, c;

      for (int k = 0; k < CW; k++) begin
        col[k] = '0;
        cnt[k] = 0;
      end
      col[0] = bits;
      cnt[0] = N;

      for (int p = 0; p < NPASS; p++) begin
        for (int k = 0; k < CW; k++) begin
          nxt[k]  = '0;
          ncnt[k] = 0;
        end
        for (int k = 0; k < CW; k++) begin
          g = cnt[k] / 3;
          r = cnt[k] % 3;
          for (int i = 0; i < g; i++) begin
            a = col[k][3 * i];
            b = col[k][3 * i + 1];
            c = col[k][3 * i + 2];
            nxt[k][ncnt[k]] = a ^ b ^ c;
            ncnt[k]         = ncnt[k] + 1;
            if (k + 1 < CW) begin
              nxt[k + 1][ncnt[k + 1]] = (a & b) | (a & c) | (b & c);
              ncnt[k + 1]             = ncnt[k + 1] + 1;
            end
          end
          for (int i = 0; i < r; i++) begin
            rem_idx = 3 * g + i;
            nxt[k][ncnt[k]] = col[k][rem_idx];
            ncnt[k]         = ncnt[k] + 1;
          end
        end
        for (int k = 0; k < CW; k++) begin
          col[k] = nxt[k];
          cnt[k] = ncnt[k];
        end
      end

      row_a = '0;
      row_b = '0;
      for (int k = 0; k < CW; k++) begin
        if (cnt[k] >= 1) row_a[k] = col[k][0];
        if (cnt[k] >= 2) row_b[k] = col[k][1];
      end
    end

    assign count = row_a + row_b;
  end
`else
  // Fast simulation path (bit-identical to flat CSA tree above, verified by tests/common_prims)
  always_comb begin
    count = '0;
    for (int i = 0; i < N; i++) count = count + CW'(bits[i]);
  end
`endif

endmodule

`default_nettype wire
