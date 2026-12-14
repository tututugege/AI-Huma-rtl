// Ref: front-end/BPU/BpuExTage.h & BpuFtb.h (8-entry FF WRBypass CAM+Mem, matches XiangShan WRBypass)
// Eliminates commit-side T0 SRAM reads by forwarding recent updates to back-to-back commits of the same entry.
`default_nettype none

module bpu_wrbypass #(
  parameter int N      = 8,
  parameter bit PARALLEL_READ = 0,
  parameter int KEY_W  = 16,
  parameter int DATA_W = 8
) (
  input  logic              clk,
  input  logic              rst_n,
  // Combinational lookup (up to 1 primary lookup port; secondary lookups use extra instances or direct ports)
  input  logic [KEY_W-1:0]  rd_key,
  output logic              rd_hit,
  output logic [DATA_W-1:0] rd_data,
  // Dual-source synchronous insert (wr0_en reuses rd_key & pre-resolved rd_match; wr1_en uses wr1_key; wr0 wins)
  input  logic              wr0_en,
  input  logic [DATA_W-1:0] wr0_data,
  input  logic              wr1_en,
  input  logic [KEY_W-1:0]  wr1_key,
  input  logic [DATA_W-1:0] wr1_data
);

  localparam int PTR_W = $clog2(N);

  logic [N-1:0]      valid_q;
  logic [KEY_W-1:0]  key_q   [N];
  logic [DATA_W-1:0] data_q  [N];
  logic [PTR_W-1:0]  ptr_q;

  logic [N-1:0] rd_match, wr1_match, ptr_oh, wr0_we, wr1_we;
  logic         wr1_hit;

  for (genvar i = 0; i < N; i++) begin : g_key_match
    assign rd_match[i]  = valid_q[i] && (key_q[i] == rd_key);
    assign wr1_match[i] = valid_q[i] && (key_q[i] == wr1_key);
    assign ptr_oh[i]    = (ptr_q == PTR_W'(i));
  end

  if (PARALLEL_READ) begin : g_parallel_read
    assign rd_hit = |rd_match;
    always_comb begin
      rd_data = '0;
      for (int i = 0; i < N; i++) rd_data |= data_q[i] & {DATA_W{rd_match[i]}};
    end
  end else begin : g_priority_read
    always_comb begin
      rd_hit  = 1'b0;
      rd_data = '0;
      for (int i = 0; i < N; i++) begin
        if (!rd_hit && rd_match[i]) begin
          rd_hit  = 1'b1;
          rd_data = data_q[i];
        end
      end
    end
  end

  assign wr1_hit = |wr1_match;
  // Pre-resolved one-hot write masks (ready from FF/rd_key/wr1_key before late wr0_en arrives!)
  assign wr0_we  = rd_hit  ? rd_match  : ptr_oh;
  assign wr1_we  = wr1_hit ? wr1_match : ptr_oh;

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      valid_q <= '0;
      ptr_q   <= '0;
      for (int i = 0; i < N; i++) begin
        key_q[i]  <= '0;
        data_q[i] <= '0;
      end
    end else begin
      for (int i = 0; i < N; i++) begin
        if (wr0_en && wr0_we[i]) begin
          data_q[i] <= wr0_data;
          if (!rd_hit) begin
            valid_q[i] <= 1'b1;
            key_q[i]   <= rd_key;
          end
        end else if (!wr0_en && wr1_en && wr1_we[i]) begin
          data_q[i] <= wr1_data;
          if (!wr1_hit) begin
            valid_q[i] <= 1'b1;
            key_q[i]   <= wr1_key;
          end
        end
      end
      if ((wr0_en && !rd_hit) || (!wr0_en && wr1_en && !wr1_hit))
        ptr_q <= ptr_q + PTR_W'(1);
    end
  end

`ifndef SYNTHESIS
  always_ff @(posedge clk) begin
    if (rst_n) begin
      if (!$onehot0(rd_match))
        $error("bpu_wrbypass: duplicate rd_match=%b", rd_match);
      if (wr1_en && !$onehot0(wr1_match))
        $error("bpu_wrbypass: duplicate wr1_match=%b", wr1_match);
    end
  end
`endif

endmodule

`default_nettype wire
