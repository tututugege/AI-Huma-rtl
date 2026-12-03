`default_nettype none
// Ref: MemSubSystem/WriteBuffer.cpp  find_wb_entry
// Youngest WriteBuffer entry (ring: head = oldest, count entries) holding a line: the C++ scans from head and keeps
// the LAST match.
module dcache_wb_find
  import dcache_pkg::*;
(
  input  logic [LINE_W-1:0]   ent_line  [WB_N],
  input  logic [WB_N-1:0]     ent_valid,
  input  logic [WB_N-1:0]     lt_head,
  input  logic [LINE_W-1:0]   line,
  output logic                hit,
  output logic [WB_N-1:0]     idx_oh,
  output logic [WB_IDW-1:0]   idx
);

  // Direct parallel line compare (no head+j rotation or j<count compare):
  // slots with e < head wrapped around and are strictly younger than slots with e >= head;
  // within each half, higher physical index is younger.
  logic [WB_N-1:0] raw_m, m_young_rev, m_old_rev;
  logic [WB_N-1:0] y_oh_rev, o_oh_rev, y_oh, o_oh;
  logic            any_y, any_o;
  always_comb begin
    for (int e = 0; e < WB_N; e++) begin
      raw_m[e]              = ent_valid[e] && (ent_line[e] == line);
      m_young_rev[WB_N-1-e] = raw_m[e] &&  lt_head[e];
      m_old_rev[WB_N-1-e]   = raw_m[e] && !lt_head[e];
    end
  end
  ttg_first_set #(.N(WB_N)) u_young (.req(m_young_rev), .onehot(y_oh_rev), .any(any_y));
  ttg_first_set #(.N(WB_N)) u_old   (.req(m_old_rev),   .onehot(o_oh_rev), .any(any_o));
  always_comb begin
    for (int e = 0; e < WB_N; e++) begin
      y_oh[e] = y_oh_rev[WB_N-1-e];
      o_oh[e] = o_oh_rev[WB_N-1-e];
    end
    hit    = any_y || any_o;
    idx_oh = any_y ? y_oh : o_oh;
  end
  ttg_onehot_to_idx #(.N(WB_N), .IDXW(WB_IDW)) u_idx (.onehot(idx_oh), .idx(idx));

endmodule
`default_nettype wire
