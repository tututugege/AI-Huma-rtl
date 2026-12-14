`default_nettype none
// Ref: MemSubSystem/WriteBuffer.cpp  class WriteBuffer (comb_inputs_axi, comb_outputs_dcache, comb_inputs_dcache, ...)
// 8-entry ring of evicted dirty lines (head = oldest, count, `send` while a write is outstanding).  Tick order (merged
// from the C++ in-place `nxt` updates):
//   A: an AXI accept sets send, the B response pops the head and clears send (a response wins over a same-tick
//      accept); free = 8 - count; load bypass (youngest same-line entry, data as before this tick's merges); store
//      merge into the youngest same-line entry (busy when it is the head and a write is outstanding), ports in order,
//      later wins.
//   B: the evicted line from stage 2 is appended at head+count; the AXI write request is the head when no write is
//      outstanding (its data already contains this tick's merges / append).
module dcache_wb
  import dcache_pkg::*;
(
  input  logic                 clk,
  input  logic                 rst_n,
  input  logic                 ax_req_accepted,
  input  logic                 ax_resp_valid,
  // load bypass lookups (granted load slots)
  input  logic [NLD-1:0]       byp_en,
  input  logic [LINE_W-1:0]    byp_line  [NLD],
  input  logic [WORD_W-1:0]    byp_word  [NLD],
  // store merge (granted store slots)
  input  logic [NST-1:0]       mrg_en,
  input  logic [LINE_W-1:0]    mrg_line  [NST],
  input  logic [WORD_W-1:0]    mrg_word  [NST],
  input  logic [DW-1:0]          mrg_data  [NST],
  input  logic [SBW-1:0]           mrg_strb  [NST],
  input  st2_t                 mrg_l2    [NST],
  // evicted dirty line from stage 2
  input  logic                 push_valid,
  input  logic [LINE_W-1:0]    push_line,
  input  logic [LINE_BITS-1:0] push_data,
  output logic [CNT_W-1:0]     free,
  output logic                 has_room,
  output logic [WB_N-1:0]      wb_valid_mask,
  output logic [LINE_W-1:0]    wb_line_addr [WB_N],
  output logic [NLD-1:0]       byp_hit,
  output logic [DW-1:0]          byp_data  [NLD],
  output logic [NST-1:0]       mrg_ok,
  output logic [NST-1:0]       mrg_busy,
  // AXI write master outputs (after the whole tick; write response ready is constant 1)
  output logic                 ax_req_valid,
  output logic [LINE_W-1:0]    ax_req_line,
  output logic [LINE_BITS-1:0] ax_req_data
);

  logic [LINE_W-1:0]    line_q [WB_N];
  logic [LINE_BITS-1:0] data_q [WB_N];
  logic [CNT_W-1:0]     count_q;
  logic [WB_IDW-1:0]    head_q, tail_q;
  logic [WB_N-1:0]      head_oh_q, tail_oh_q, valid_q, lt_head_q;
  logic                 send_q;

  // ---- A: AXI ----
  logic              pop, send_a;
  logic [CNT_W-1:0]  count_a;
  logic [WB_IDW-1:0] head_a;
  logic [WB_N-1:0]   head_a_oh, valid_a, lt_head_a;
  always_comb begin
    pop       = ax_resp_valid && (|valid_q);
    send_a    = ax_resp_valid ? 1'b0 : (ax_req_accepted ? 1'b1 : send_q);
    count_a   = count_q - CNT_W'(pop);
    head_a    = head_q + WB_IDW'(pop);
    head_a_oh = pop ? {head_oh_q[WB_N-2:0], head_oh_q[WB_N-1]} : head_oh_q;
    valid_a   = valid_q & ~({WB_N{pop}} & head_oh_q);
    lt_head_a = pop ? (head_oh_q[WB_N-1] ? '0 : {lt_head_q[WB_N-2:0], 1'b1}) : lt_head_q;
  end
  assign free          = CNT_W'(WB_N) - count_a;
  assign has_room      = ~(&valid_a);
  assign wb_valid_mask = valid_a;
  assign wb_line_addr  = line_q;

  // ---- A: lookups ----
  logic [WB_IDW-1:0] byp_idx [NLD];
  logic [WB_N-1:0]   byp_oh  [NLD];
  logic [NLD-1:0]    byp_found;
  logic [WB_IDW-1:0] mrg_idx [NST];
  logic [WB_N-1:0]   mrg_oh  [NST];
  logic [NST-1:0]    mrg_found;
  for (genvar i = 0; i < NLD; i++) begin : g_byp
    logic [DW-1:0] ent_word [WB_N];
    /* verilator lint_off UNUSEDSIGNAL */
    logic [WB_IDW-1:0] unused_byp_idx;
    /* verilator lint_on UNUSEDSIGNAL */
    dcache_wb_find u_find (.ent_line(line_q), .ent_valid(valid_a), .lt_head(lt_head_a), .line(byp_line[i]),
                           .hit(byp_found[i]), .idx_oh(byp_oh[i]), .idx(byp_idx[i]));
    assign unused_byp_idx = byp_idx[i];
    assign byp_hit[i]     = byp_en[i] && byp_found[i];
    for (genvar e = 0; e < WB_N; e++) begin : g_ew
      assign ent_word[e] = line_word(data_q[e], byp_word[i]);
    end
    ttg_onehot_mux #(.N(WB_N), .W(DW)) u_byp_mux (.sel(byp_oh[i]), .data(ent_word), .out(byp_data[i]));
  end
  for (genvar i = 0; i < NST; i++) begin : g_mrg
    dcache_wb_find u_find (.ent_line(line_q), .ent_valid(valid_a), .lt_head(lt_head_a), .line(mrg_line[i]),
                           .hit(mrg_found[i]), .idx_oh(mrg_oh[i]), .idx(mrg_idx[i]));
    assign mrg_busy[i] = mrg_en[i] && |(mrg_oh[i] & head_a_oh) && send_a;
    assign mrg_ok[i]   = mrg_en[i] && mrg_found[i] && !mrg_busy[i];
  end

  // ---- B: append, AXI request ----
  logic              push_ok;
  logic [WB_IDW-1:0] tail_d;
  logic [WB_N-1:0]   tail_oh_d, valid_b;
  assign push_ok   = push_valid && has_room;
  assign valid_b   = valid_a | ({WB_N{push_ok}} & tail_oh_q);
  assign tail_d    = push_ok ? (tail_q + WB_IDW'(1)) : tail_q;
  assign tail_oh_d = push_ok ? {tail_oh_q[WB_N-2:0], tail_oh_q[WB_N-1]} : tail_oh_q;

  logic [CNT_W-1:0] count_b;
  assign count_b = count_a + CNT_W'(push_ok);

  // head entry as seen by the AXI request: registered head (with same-tick store merges), decoupled from s2_fill push
  logic [LINE_BITS-1:0] head_data_raw, head_data;
  logic [LINE_W-1:0]    head_line;
  logic [NST-1:0]       en_h;
  logic [NST-1:0][WORD_W-1:0] qw1, qw2;
  logic [NST-1:0][DW-1:0]       qd1, qd2;
  logic [NST-1:0][SBW-1:0]        qs1, qs2;
  ttg_onehot_mux #(.N(WB_N), .W(LINE_W))    u_hline (.sel(head_a_oh), .data(line_q), .out(head_line));
  ttg_onehot_mux #(.N(WB_N), .W(LINE_BITS)) u_hdata (.sel(head_a_oh), .data(data_q), .out(head_data_raw));
  always_comb begin
    for (int p = 0; p < NST; p++) begin
      qw1[p] = mrg_word[p];  qd1[p] = mrg_data[p];  qs1[p] = mrg_strb[p];
      qw2[p] = mrg_l2[p].word;  qd2[p] = mrg_l2[p].data;  qs2[p] = mrg_l2[p].strb;
    end
  end
  always_comb begin
    for (int p = 0; p < NST; p++) en_h[p] = mrg_ok[p] && |(mrg_oh[p] & head_a_oh);
    head_data = line_merge_n(head_data_raw, en_h, qw1, qd1, qs1, qw2, qd2, qs2);
  end
  assign ax_req_valid = !send_a && (|valid_a);
  assign ax_req_line  = head_line;
  assign ax_req_data  = head_data;

  // ---- registers ----
  always_ff @(posedge clk) begin
    if (!rst_n) begin
      count_q   <= '0;
      head_q    <= '0;
      tail_q    <= '0;
      head_oh_q <= WB_N'(1);
      tail_oh_q <= WB_N'(1);
      valid_q   <= '0;
      lt_head_q <= '0;
      send_q    <= 1'b0;
    end else begin
      count_q   <= count_b;
      head_q    <= head_a;
      tail_q    <= tail_d;
      head_oh_q <= head_a_oh;
      tail_oh_q <= tail_oh_d;
      valid_q   <= valid_b;
      lt_head_q <= lt_head_a;
      send_q    <= send_a;
    end
  end

  // Pre-expand each store port into full-line data + bit mask, then merge same-entry ports (later port wins)
  // so entry storage needs only <= NST+1 flat masked writes with zero nested loops or $shift/$shiftx.
  logic [LINE_BITS-1:0] mrg_line_data [NST];
  logic [LINE_BITS-1:0] mrg_line_mask [NST];
  logic [NST-1:0]       mrg_fin_we;
  logic [LINE_BITS-1:0] mrg_fin_data  [NST];
  logic [LINE_BITS-1:0] mrg_fin_mask  [NST];

  always_comb begin
    for (int p = 0; p < NST; p++) begin
      mrg_line_data[p] = '0;
      mrg_line_mask[p] = '0;
      for (int w = 0; w < DWORDS; w++) begin
        if (mrg_word[p] == WORD_W'(w)) begin
          for (int b = 0; b < SBW; b++) begin
            if (mrg_strb[p][b]) begin
              mrg_line_data[p][(w * SBW + b) * 8 +: 8] = mrg_data[p][8 * b +: 8];
              mrg_line_mask[p][(w * SBW + b) * 8 +: 8] = 8'hff;
            end
          end
        end
        if (mrg_l2[p].word == WORD_W'(w)) begin
          for (int b = 0; b < SBW; b++) begin
            if (mrg_l2[p].strb[b]) begin
              mrg_line_data[p][(w * SBW + b) * 8 +: 8] = mrg_l2[p].data[8 * b +: 8];
              mrg_line_mask[p][(w * SBW + b) * 8 +: 8] = 8'hff;
            end
          end
        end
      end
    end
    for (int p = 0; p < NST; p++) begin
      logic                 later_same;
      logic [LINE_BITS-1:0] acc_d, acc_m;
      later_same = 1'b0;
      acc_d      = '0;
      acc_m      = '0;
      for (int q = 0; q < NST; q++) begin
        if ((q <= p) && mrg_ok[q] && (mrg_idx[q] == mrg_idx[p])) begin
          acc_d = (acc_d & ~mrg_line_mask[q]) | (mrg_line_data[q] & mrg_line_mask[q]);
          acc_m = acc_m | mrg_line_mask[q];
        end
        if ((q > p) && mrg_ok[q] && (mrg_idx[q] == mrg_idx[p])) begin
          later_same = 1'b1;
        end
      end
      mrg_fin_we[p]   = mrg_ok[p] && !later_same;
      mrg_fin_data[p] = acc_d;
      mrg_fin_mask[p] = acc_m;
    end
  end

  // entry storage (no reset: entries are only read inside [head, head+count))
  always_ff @(posedge clk) begin
    for (int p = 0; p < NST; p++) begin
      if (mrg_fin_we[p]) begin
        data_q[mrg_idx[p]] <= (data_q[mrg_idx[p]] & ~mrg_fin_mask[p]) |
                              (mrg_fin_data[p] & mrg_fin_mask[p]);
      end
    end
    if (push_ok) begin
      line_q[tail_q] <= push_line;
      data_q[tail_q] <= push_data;
    end
  end

`ifndef SYNTHESIS
  assert property (@(posedge clk) disable iff (!rst_n) head_oh_q == (WB_N'(1) << head_q));
  assert property (@(posedge clk) disable iff (!rst_n) tail_q == WB_IDW'(head_q + WB_IDW'(count_q)));
  assert property (@(posedge clk) disable iff (!rst_n) tail_oh_q == (WB_N'(1) << tail_q));
  assert property (@(posedge clk) disable iff (!rst_n) CNT_W'($countones(valid_q)) == count_q);
`endif

endmodule
`default_nettype wire
