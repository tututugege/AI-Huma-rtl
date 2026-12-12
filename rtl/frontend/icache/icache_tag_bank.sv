// Ref: front-end/icache/icache_top.cpp  ICacheTop (single-bank 1D tag/valid FF storage leaf)
`default_nettype none

// Pure 1D tag + valid storage bank for icache_arr (one of Even/Odd banks).
// All ports are flat 1D packed vectors; internal arrays are 1D [DEPTH] so formal / LEC tools
// can abstract this leaf as a word-level memory without bit-blasting multi-dimensional arrays.
module icache_tag_bank #(
  parameter int DEPTH = 128,
  parameter int WAYS  = 4,
  parameter int TAG_W = 20,
  parameter int ROW_W = $clog2(DEPTH),
  parameter int WAY_W = $clog2(WAYS)
) (
  input  logic                    clk,
  input  logic                    rst_n,
  input  logic                    inv_all,
  input  logic [ROW_W-1:0]        ab_row,
  output logic [WAYS*TAG_W-1:0]   ab_tags,
  output logic [WAYS-1:0]         ab_valid,
  input  logic [ROW_W-1:0]        fp_row,
  output logic [WAYS*TAG_W-1:0]   fp_tags,
  output logic [WAYS-1:0]         fp_valid,
  input  logic [ROW_W-1:0]        fw_row,
  output logic [WAYS*TAG_W-1:0]   fw_tags,
  output logic [WAYS-1:0]         fw_valid,
  input  logic                    we,
  input  logic [ROW_W-1:0]        w_row,
  input  logic [WAY_W-1:0]        w_way,
  input  logic [TAG_W-1:0]        w_tag
);

  logic [WAYS*TAG_W-1:0]      tag_q [DEPTH];
  logic [DEPTH-1:0][WAYS-1:0] valid_q;
  logic [WAYS*TAG_W-1:0]      tag_wr_mask, tag_wr_data;

  assign ab_tags  = tag_q[ab_row];
  assign ab_valid = valid_q[ab_row];
  assign fp_tags  = tag_q[fp_row];
  assign fp_valid = valid_q[fp_row];
  assign fw_tags  = tag_q[fw_row];
  assign fw_valid = valid_q[fw_row];

  always_comb begin
    tag_wr_mask = '0;
    tag_wr_data = '0;
    for (int w = 0; w < WAYS; w++) begin
      if (w_way == WAY_W'(w)) begin
        tag_wr_mask[w * TAG_W +: TAG_W] = {TAG_W{1'b1}};
        tag_wr_data[w * TAG_W +: TAG_W] = w_tag;
      end
    end
  end

  // Tag array has no reset (every read is guarded by valid_q); single masked write port
  always_ff @(posedge clk) begin
    if (we) begin
      tag_q[w_row] <= (tag_q[w_row] & ~tag_wr_mask) | (tag_wr_data & tag_wr_mask);
    end
  end

  // Packed valid_q resets / invalidates all entries in 1 cycle without inferring a 128-write-port $mem_v2
  always_ff @(posedge clk) begin
    if (!rst_n || inv_all) begin
      valid_q <= '0;
    end else if (we) begin
      valid_q[w_row][w_way] <= 1'b1;
    end
  end

endmodule

`default_nettype wire
