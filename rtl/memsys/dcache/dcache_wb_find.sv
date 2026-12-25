`default_nettype none
// Ref: MemSubSystem/WriteBuffer.cpp  find_wb_entry
// Youngest WriteBuffer entry (ring: head = oldest, count entries) holding a line: the C++ scans from head and keeps
// the LAST match. Uses a pure-FF 8x8 strict-younger age matrix `younger[a][b]` (b strictly younger than a) to collapse
// the old dual ttg_first_set + lt_head mux into a single age-filter level, and decouples `hit = |raw_m` from age logic.
module dcache_wb_find
  import dcache_pkg::*;
(
  input  logic [LINE_W-1:0]         ent_line  [WB_N],
  input  logic [WB_N-1:0]           ent_valid,
  input  logic [WB_N-1:0][WB_N-1:0] younger,
  input  logic [LINE_W-1:0]         line,
  output logic                      hit,
  output logic [WB_N-1:0]           idx_oh,
  output logic [WB_IDW-1:0]         idx
);

  logic [WB_N-1:0] raw_m;
  always_comb begin
    for (int e = 0; e < WB_N; e++) begin
      raw_m[e] = ent_valid[e] && (ent_line[e] == line);
    end
    hit = |raw_m;
    for (int e = 0; e < WB_N; e++) begin
      logic [WB_N-1:0] y_mask;
      y_mask    = younger[e];
      y_mask[e] = 1'b0;
      idx_oh[e] = raw_m[e] && !(|(raw_m & y_mask));
    end
  end
  ttg_onehot_to_idx #(.N(WB_N), .IDXW(WB_IDW)) u_idx (.onehot(idx_oh), .idx(idx));

endmodule
`default_nettype wire
