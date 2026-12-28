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
  // load bypass lookups (A1-v2 pure-FF C3 s2s3_q) + 1-cycle LSU wb_fwd_q sideband (WB + fr_word)
  input  logic [NLD-1:0]       byp_en,
  input  logic [LINE_W-1:0]    byp_line       [NLD],
  input  logic [WORD_W-1:0]    byp_word       [NLD],
  input  logic [NLD-1:0]       wb_fwd_en,
  input  logic [NLD-1:0]       wb_fwd_from_fr,
  input  logic [31:0]          wb_fwd_id_in   [NLD],
  input  logic [LINE_BITS-1:0] fr_data,
  // Cycle-2 pure-FF P3 ICache/PTW coherent probe WB bypass lookup
  input  logic                 p3_byp_en,
  input  logic [LINE_W-1:0]    p3_byp_line,
  input  logic [WORD_W-1:0]    p3_byp_word,
  // store merge (granted store slots, 64B line-write interface)
  input  logic [NST-1:0]        mrg_en,
  input  logic [LINE_W-1:0]     mrg_line  [NST],
  input  logic [LINE_BITS-1:0]  mrg_data  [NST],
  input  logic [LINE_BYTES-1:0] mrg_strb  [NST],
  // evicted dirty line from stage 2
  input  logic                 push_valid,
  input  logic [LINE_W-1:0]    push_line,
  input  logic [LINE_BITS-1:0] push_data,
  output logic [CNT_W-1:0]     free,
  output logic                 has_room,
  output logic [WB_N-1:0]      wb_valid_mask,
  output logic [LINE_W-1:0]    wb_line_addr [WB_N],
  output logic [NLD-1:0]       byp_hit,
  output logic                 p3_byp_hit,
  output logic [DW-1:0]        p3_byp_data,
  output logic [NLD-1:0]       wb_fwd_valid,
  output logic [31:0]          wb_fwd_id   [NLD],
  output logic [DW-1:0]        wb_fwd_data [NLD],
  output logic [NST-1:0]       mrg_ok,
  output logic [NST-1:0]       mrg_busy,
  // AXI write master outputs (after the whole tick; write response ready is constant 1)
  output logic                 ax_req_valid,
  output logic [LINE_W-1:0]    ax_req_line,
  output logic [LINE_BITS-1:0] ax_req_data
);

  logic [LINE_W-1:0]           line_q [WB_N];
  logic [LINE_BITS-1:0]        data_q [WB_N];
  logic [CNT_W-1:0]            count_q;
  logic [WB_IDW-1:0]           head_q, tail_q;
  logic [WB_N-1:0]             head_oh_q, tail_oh_q, valid_q;
  // Pure-FF 8x8 strict-younger age matrix: younger_q[a][b] == 1 iff valid slot b was pushed after valid slot a.
  // Diagonal bits [a][a] are tied to 0 (synthesizes to 56 FFs, replacing lt_head_q + dual ttg_first_set).
  logic [WB_N-1:0][WB_N-1:0]   younger_q;
  logic                        send_q;

  // ---- A: AXI ----
  logic              pop, send_a;
  logic [CNT_W-1:0]  count_a;
  logic [WB_IDW-1:0] head_a;
  logic [WB_N-1:0]   head_a_oh, valid_a;
  always_comb begin
    pop       = ax_resp_valid && (|valid_q);
    send_a    = ax_resp_valid ? 1'b0 : (ax_req_accepted ? 1'b1 : send_q);
    count_a   = count_q - CNT_W'(pop);
    head_a    = head_q + WB_IDW'(pop);
    head_a_oh = pop ? {head_oh_q[WB_N-2:0], head_oh_q[WB_N-1]} : head_oh_q;
    valid_a   = valid_q & ~({WB_N{pop}} & head_oh_q);
  end
  assign free          = CNT_W'(WB_N) - count_a;
  assign has_room      = ~(&valid_a);
  assign wb_valid_mask = valid_a;
  assign wb_line_addr  = line_q;

  // ---- A: lookups ----
  logic [WB_IDW-1:0] byp_idx [NLD];
  logic [WB_N-1:0]   byp_oh  [NLD];
  logic [NLD-1:0]    byp_found;
  logic [DW-1:0]     byp_data [NLD];
  logic [WB_IDW-1:0] mrg_idx [NST];
  logic [WB_N-1:0]   mrg_oh  [NST];
  logic [NST-1:0]    mrg_found;
  for (genvar i = 0; i < NLD; i++) begin : g_byp
    logic [DW-1:0]     ent_word [WB_N];
    /* verilator lint_off UNUSEDSIGNAL */
    logic [WB_IDW-1:0] unused_byp_idx;
    /* verilator lint_on UNUSEDSIGNAL */
    dcache_wb_find u_find (.ent_line(line_q), .ent_valid(valid_a), .younger(younger_q), .line(byp_line[i]),
                           .hit(byp_found[i]), .idx_oh(byp_oh[i]), .idx(byp_idx[i]));
    assign unused_byp_idx = byp_idx[i];
    assign byp_hit[i]     = byp_en[i] && byp_found[i];
    // Parallel per-entry 64b word-extract via 3b byp_word (avoids 512-fanout word_oh decode), then 4x16b sliced mux
    for (genvar e = 0; e < WB_N; e++) begin : g_ew
      assign ent_word[e] = line_word(data_q[e], byp_word[i]);
    end
    for (genvar s = 0; s < 4; s++) begin : g_byp_sl
      logic [15:0] sl_word [WB_N];
      for (genvar e = 0; e < WB_N; e++) begin : g_se
        assign sl_word[e] = ent_word[e][s * 16 +: 16];
      end
      ttg_onehot_mux #(.N(WB_N), .W(16)) u_byp_mux (.sel(byp_oh[i]), .data(sl_word), .out(byp_data[i][s * 16 +: 16]));
    end
  end
  // Dedicated pure-FF Cycle-2 P3 ICache/PTW probe lookup
  logic [WB_IDW-1:0] p3_idx;
  logic [WB_N-1:0]   p3_oh;
  logic              p3_found;
  /* verilator lint_off UNUSEDSIGNAL */
  logic [WB_IDW-1:0] unused_p3_idx;
  /* verilator lint_on UNUSEDSIGNAL */
  dcache_wb_find u_find_p3 (.ent_line(line_q), .ent_valid(valid_a), .younger(younger_q), .line(p3_byp_line),
                            .hit(p3_found), .idx_oh(p3_oh), .idx(p3_idx));
  assign unused_p3_idx = p3_idx;
  assign p3_byp_hit    = p3_byp_en && p3_found;
  logic [DW-1:0] p3_ent_word [WB_N];
  for (genvar e = 0; e < WB_N; e++) begin : g_p3_ew
    assign p3_ent_word[e] = line_word(data_q[e], p3_byp_word);
  end
  for (genvar s = 0; s < 4; s++) begin : g_p3_sl
    logic [15:0] sl_word [WB_N];
    for (genvar e = 0; e < WB_N; e++) begin : g_p3_se
      assign sl_word[e] = p3_ent_word[e][s * 16 +: 16];
    end
    ttg_onehot_mux #(.N(WB_N), .W(16)) u_p3_mux (.sel(p3_oh), .data(sl_word), .out(p3_byp_data[s * 16 +: 16]));
  end

  // A1-v2: 1-cycle registered LSU WB / fr_word forward sideband (off 3c fast load data path)
  logic [NLD-1:0] wb_fwd_v_q;
  logic [31:0]    wb_fwd_id_q   [NLD];
  logic [DW-1:0]  wb_fwd_data_q [NLD];
  always_ff @(posedge clk) begin
    if (!rst_n) begin
      wb_fwd_v_q <= '0;
    end else begin
      wb_fwd_v_q <= wb_fwd_en;
    end
    for (int i = 0; i < NLD; i++) begin
      if (wb_fwd_en[i]) begin
        wb_fwd_id_q[i]   <= wb_fwd_id_in[i];
        wb_fwd_data_q[i] <= wb_fwd_from_fr[i] ? line_word(fr_data, byp_word[i]) : byp_data[i];
      end
    end
  end
  assign wb_fwd_valid = wb_fwd_v_q;
  assign wb_fwd_id    = wb_fwd_id_q;
  assign wb_fwd_data  = wb_fwd_data_q;
  for (genvar i = 0; i < NST; i++) begin : g_mrg
    dcache_wb_find u_find (.ent_line(line_q), .ent_valid(valid_a), .younger(younger_q), .line(mrg_line[i]),
                           .hit(mrg_found[i]), .idx_oh(mrg_oh[i]), .idx(mrg_idx[i]));
    assign mrg_busy[i] = mrg_en[i] && |(mrg_oh[i] & head_a_oh) && send_a;
    assign mrg_ok[i]   = mrg_en[i] && mrg_found[i] && !mrg_busy[i];
  end

  // ---- B: append, AXI request ----
  logic                      push_ok;
  logic [WB_IDW-1:0]         tail_d;
  logic [WB_N-1:0]           tail_oh_d, valid_b;
  logic [WB_N-1:0][WB_N-1:0] younger_d;
  assign push_ok   = push_valid && has_room;
  assign valid_b   = valid_a | ({WB_N{push_ok}} & tail_oh_q);
  assign tail_d    = push_ok ? (tail_q + WB_IDW'(1)) : tail_q;
  assign tail_oh_d = push_ok ? {tail_oh_q[WB_N-2:0], tail_oh_q[WB_N-1]} : tail_oh_q;
  always_comb begin
    younger_d = younger_q;
    for (int a = 0; a < WB_N; a++) begin
      for (int b = 0; b < WB_N; b++) begin
        if (a == b) begin
          younger_d[a][b] = 1'b0;
        end else if (push_ok) begin
          if (tail_oh_q[a])      younger_d[a][b] = 1'b0;
          else if (tail_oh_q[b]) younger_d[a][b] = 1'b1;
        end
      end
    end
  end

  logic [CNT_W-1:0] count_b;
  assign count_b = count_a + CNT_W'(push_ok);

  // head entry as seen by the AXI request: registered head (with same-tick store merges), decoupled from s2_fill push
  logic [LINE_BITS-1:0] head_data_raw, head_data;
  logic [LINE_W-1:0]    head_line;
  logic [NST-1:0]       en_h;
  logic [NST-1:0][LINE_BITS-1:0]  qd_line;
  logic [NST-1:0][LINE_BYTES-1:0] qs_line;
  ttg_onehot_mux #(.N(WB_N), .W(LINE_W))    u_hline (.sel(head_a_oh), .data(line_q), .out(head_line));
  ttg_onehot_mux #(.N(WB_N), .W(LINE_BITS)) u_hdata (.sel(head_a_oh), .data(data_q), .out(head_data_raw));
  always_comb begin
    for (int p = 0; p < NST; p++) begin
      qd_line[p] = mrg_data[p];
      qs_line[p] = mrg_strb[p];
      en_h[p]    = mrg_ok[p] && |(mrg_oh[p] & head_a_oh);
    end
    head_data = line_merge_n(head_data_raw, en_h, qd_line, qs_line);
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
      younger_q <= '0;
      send_q    <= 1'b0;
    end else begin
      count_q   <= count_b;
      head_q    <= head_a;
      tail_q    <= tail_d;
      head_oh_q <= head_a_oh;
      tail_oh_q <= tail_oh_d;
      valid_q   <= valid_b;
      younger_q <= younger_d;
      send_q    <= send_a;
    end
  end

  // Direct 64B line-store byte merge into WB entries (single port when NST == 1)
  logic [NST-1:0]        mrg_fin_we;
  logic [LINE_BITS-1:0]  mrg_fin_data  [NST];
  logic [LINE_BYTES-1:0] mrg_fin_strb  [NST];

  always_comb begin
    for (int p = 0; p < NST; p++) begin
      logic                  later_same;
      logic [LINE_BITS-1:0]  acc_d;
      logic [LINE_BYTES-1:0] acc_s;
      later_same = 1'b0;
      acc_d      = '0;
      acc_s      = '0;
      for (int q = 0; q < NST; q++) begin
        if ((q <= p) && mrg_ok[q] && (mrg_idx[q] == mrg_idx[p])) begin
          for (int b = 0; b < LINE_BYTES; b++) begin
            if (mrg_strb[q][b]) begin
              acc_d[8*b +: 8] = mrg_data[q][8*b +: 8];
              acc_s[b]        = 1'b1;
            end
          end
        end
        if ((q > p) && mrg_ok[q] && (mrg_idx[q] == mrg_idx[p])) begin
          later_same = 1'b1;
        end
      end
      mrg_fin_we[p]   = mrg_ok[p] && !later_same;
      mrg_fin_data[p] = acc_d;
      mrg_fin_strb[p] = acc_s;
    end
  end

  // entry storage (no reset: entries are only read inside [head, head+count))
  always_ff @(posedge clk) begin
    for (int p = 0; p < NST; p++) begin
      if (mrg_fin_we[p]) begin
        for (int b = 0; b < LINE_BYTES; b++) begin
          if (mrg_fin_strb[p][b]) data_q[mrg_idx[p]][8*b +: 8] <= mrg_fin_data[p][8*b +: 8];
        end
      end
    end
    if (push_ok) begin
      line_q[tail_q] <= push_line;
      data_q[tail_q] <= push_data;
    end
  end

`ifndef SYNTHESIS
  logic younger_ok;
  always_comb begin
    logic [WB_IDW-1:0] oa, ob;
    younger_ok = 1'b1;
    oa         = '0;
    ob         = '0;
    for (int a = 0; a < WB_N; a++) begin
      if (younger_q[a][a]) younger_ok = 1'b0;
      for (int b = 0; b < WB_N; b++) begin
        if ((a != b) && valid_q[a] && valid_q[b]) begin
          oa = WB_IDW'(a) - head_q;
          ob = WB_IDW'(b) - head_q;
          if (younger_q[a][b] != (ob > oa)) younger_ok = 1'b0;
        end
      end
    end
  end
  assert property (@(posedge clk) disable iff (!rst_n) head_oh_q == (WB_N'(1) << head_q));
  assert property (@(posedge clk) disable iff (!rst_n) tail_q == WB_IDW'(head_q + WB_IDW'(count_q)));
  assert property (@(posedge clk) disable iff (!rst_n) tail_oh_q == (WB_N'(1) << tail_q));
  assert property (@(posedge clk) disable iff (!rst_n) CNT_W'($countones(valid_q)) == count_q);
  assert property (@(posedge clk) disable iff (!rst_n) younger_ok);
  for (genvar i = 0; i < NLD; i++) begin : g_sva_byp
    assert property (@(posedge clk) disable iff (!rst_n) $onehot0(byp_oh[i]));
  end
  for (genvar i = 0; i < NST; i++) begin : g_sva_mrg
    assert property (@(posedge clk) disable iff (!rst_n) $onehot0(mrg_oh[i]));
  end
`endif

endmodule
`default_nettype wire
