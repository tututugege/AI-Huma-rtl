`default_nettype none
// Equivalence test: refactored dcache_wb (8x8 age matrix + 4x16b sliced bypass mux) vs golden WriteBuffer ring model.
// Covers >=150k random cycles: wrap-around, duplicate lines in WB, simultaneous pop+accept+mrg+push, all NLD ports.
module tb_wb_eq;
  import dcache_pkg::*;

  logic                  clk = 1'b0;
  logic                  rst_n = 1'b0;
  logic                  ax_req_accepted;
  logic                  ax_resp_valid;
  logic [NLD-1:0]        byp_en;
  logic [LINE_W-1:0]     byp_line  [NLD];
  logic [WORD_W-1:0]     byp_word  [NLD];
  logic [NST-1:0]        mrg_en;
  logic [LINE_W-1:0]     mrg_line  [NST];
  logic [LINE_BITS-1:0]  mrg_data  [NST];
  logic [LINE_BYTES-1:0] mrg_strb  [NST];
  logic                  push_valid;
  logic [LINE_W-1:0]     push_line;
  logic [LINE_BITS-1:0]  push_data;

  // DUT outputs
  logic [CNT_W-1:0]      dut_free;
  logic                  dut_has_room;
  logic [WB_N-1:0]       dut_wb_valid_mask;
  logic [LINE_W-1:0]     dut_wb_line_addr [WB_N];
  logic [NLD-1:0]        dut_byp_hit;
  logic [DW-1:0]         dut_byp_data [NLD];
  logic [NST-1:0]        dut_mrg_ok;
  logic [NST-1:0]        dut_mrg_busy;
  logic                  dut_ax_req_valid;
  logic [LINE_W-1:0]     dut_ax_req_line;
  logic [LINE_BITS-1:0]  dut_ax_req_data;

  dcache_wb dut (
    .clk             (clk),
    .rst_n           (rst_n),
    .ax_req_accepted (ax_req_accepted),
    .ax_resp_valid   (ax_resp_valid),
    .byp_en          (byp_en),
    .byp_line        (byp_line),
    .byp_word        (byp_word),
    .mrg_en          (mrg_en),
    .mrg_line        (mrg_line),
    .mrg_data        (mrg_data),
    .mrg_strb        (mrg_strb),
    .push_valid      (push_valid),
    .push_line       (push_line),
    .push_data       (push_data),
    .free            (dut_free),
    .has_room        (dut_has_room),
    .wb_valid_mask   (dut_wb_valid_mask),
    .wb_line_addr    (dut_wb_line_addr),
    .byp_hit         (dut_byp_hit),
    .byp_data        (dut_byp_data),
    .mrg_ok          (dut_mrg_ok),
    .mrg_busy        (dut_mrg_busy),
    .ax_req_valid    (dut_ax_req_valid),
    .ax_req_line     (dut_ax_req_line),
    .ax_req_data     (dut_ax_req_data)
  );

  // Golden behavioral reference (exact WriteBuffer.cpp ring scan from head keeping LAST match)
  logic [LINE_W-1:0]     ref_line  [WB_N];
  logic [LINE_BITS-1:0]  ref_data  [WB_N];
  int unsigned           ref_head, ref_count;
  logic                  ref_send;

  // PRNG (xorshift64*)
  logic [63:0] rng;
  function automatic logic [63:0] next_rng();
    logic [63:0] x;
    x = rng;
    x = x ^ (x >> 12);
    x = x ^ (x << 25);
    x = x ^ (x >> 27);
    rng = x;
    return x * 64'h2545F4914F6CDD1D;
  endfunction

  function automatic logic [LINE_W-1:0] pick_line(input logic [63:0] r, input int phase);
    // Hot small pool to force frequent duplicate lines in WB + occasional wide random lines
    if (phase == 0 || (r[3:0] < 4'd13)) begin
      return LINE_W'({22'h15a3c, r[7:4]} & 26'h3ff_ffff) ^ LINE_W'(r[6:4]); // 8-16 hot lines
    end else begin
      return r[LINE_W-1:0];
    end
  endfunction

  // Golden step check & update
  int unsigned cov_wrap = 0;
  int unsigned cov_dup_hit = 0;
  int unsigned cov_full_pop_push = 0;
  int unsigned cov_all4_simul = 0;
  int unsigned cov_mrg_ok = 0;
  int unsigned cov_mrg_busy = 0;
  int unsigned cov_byp_port [NLD];

  task automatic check_and_step(input int cyc);
    logic                  pop, send_a, has_room_r, push_ok_r;
    int unsigned           head_a, count_a, count_b, tail_a;
    logic [WB_N-1:0]       vmask_r;
    logic [NLD-1:0]        byp_hit_r;
    logic [DW-1:0]         byp_data_r [NLD];
    logic [NST-1:0]        mrg_ok_r, mrg_busy_r;
    int                    mrg_idx_r [NST];
    logic                  ax_v_r;
    logic [LINE_W-1:0]     ax_line_r;
    logic [LINE_BITS-1:0]  ax_data_r;
    logic [LINE_BITS-1:0]  nxt_data [WB_N];
    logic [LINE_W-1:0]     nxt_line [WB_N];

    // Phase A: AXI
    pop     = ax_resp_valid && (ref_count > 0);
    send_a  = ax_resp_valid ? 1'b0 : (ax_req_accepted ? 1'b1 : ref_send);
    count_a = ref_count - (pop ? 1 : 0);
    head_a  = (ref_head + (pop ? 1 : 0)) % WB_N;
    has_room_r = (count_a < WB_N);

    vmask_r = '0;
    for (int c = 0; c < int'(count_a); c++) begin
      int idx;
      idx = (int'(head_a) + c) % WB_N;
      vmask_r[idx] = 1'b1;
    end
    if (count_a > 1 && (head_a + count_a > WB_N)) cov_wrap++;

    // Phase A: load bypasses (scan oldest -> youngest, keep LAST match)
    for (int i = 0; i < NLD; i++) begin
      int match_cnt, best_idx;
      match_cnt = 0;
      best_idx  = -1;
      for (int c = 0; c < int'(count_a); c++) begin
        int idx;
        idx = (int'(head_a) + c) % WB_N;
        if (ref_line[idx] == byp_line[i]) begin
          match_cnt++;
          best_idx = idx;
        end
      end
      byp_hit_r[i]  = byp_en[i] && (best_idx >= 0);
      byp_data_r[i] = (best_idx >= 0) ? line_word(ref_data[best_idx], byp_word[i]) : '0;
      if (byp_hit_r[i]) begin
        cov_byp_port[i]++;
        if (match_cnt >= 2) cov_dup_hit++;
      end
    end

    // Phase A: store merges
    for (int i = 0; i < NST; i++) begin
      int best_idx;
      best_idx = -1;
      for (int c = 0; c < int'(count_a); c++) begin
        int idx;
        idx = (int'(head_a) + c) % WB_N;
        if (ref_line[idx] == mrg_line[i]) best_idx = idx;
      end
      mrg_idx_r[i]  = best_idx;
      mrg_busy_r[i] = mrg_en[i] && (best_idx >= 0) && (best_idx == int'(head_a)) && send_a;
      mrg_ok_r[i]   = mrg_en[i] && (best_idx >= 0) && !mrg_busy_r[i];
      if (mrg_ok_r[i])   cov_mrg_ok++;
      if (mrg_busy_r[i]) cov_mrg_busy++;
    end

    // Phase B: append + AXI head output
    push_ok_r = push_valid && has_room_r;
    tail_a    = (head_a + count_a) % WB_N;
    count_b   = count_a + (push_ok_r ? 1 : 0);

    if (ref_count == WB_N && pop && push_ok_r) cov_full_pop_push++;
    if (pop && ax_req_accepted && (|mrg_ok_r) && push_ok_r) cov_all4_simul++;

    for (int e = 0; e < WB_N; e++) begin
      nxt_line[e] = ref_line[e];
      nxt_data[e] = ref_data[e];
    end
    for (int p = 0; p < NST; p++) begin
      if (mrg_ok_r[p]) begin
        for (int b = 0; b < LINE_BYTES; b++) begin
          if (mrg_strb[p][b]) nxt_data[mrg_idx_r[p]][8*b +: 8] = mrg_data[p][8*b +: 8];
        end
      end
    end
    ax_v_r    = !send_a && (count_a > 0);
    ax_line_r = ref_line[head_a];
    ax_data_r = nxt_data[head_a];
    if (push_ok_r) begin
      nxt_line[tail_a] = push_line;
      nxt_data[tail_a] = push_data;
    end

    // Compare ALL DUT outputs against golden
    if (dut_free !== CNT_W'(WB_N - count_a)) begin
      $fatal(1, "cyc=%0d MISMATCH free dut=%0d ref=%0d", cyc, dut_free, WB_N - count_a);
    end
    if (dut_has_room !== has_room_r) begin
      $fatal(1, "cyc=%0d MISMATCH has_room dut=%0b ref=%0b", cyc, dut_has_room, has_room_r);
    end
    if (dut_wb_valid_mask !== vmask_r) begin
      $fatal(1, "cyc=%0d MISMATCH wb_valid_mask dut=%b ref=%b", cyc, dut_wb_valid_mask, vmask_r);
    end
    for (int e = 0; e < WB_N; e++) begin
      if (vmask_r[e] && (dut_wb_line_addr[e] !== ref_line[e])) begin
        $fatal(1, "cyc=%0d MISMATCH wb_line_addr[%0d] dut=%h ref=%h", cyc, e, dut_wb_line_addr[e], ref_line[e]);
      end
    end
    for (int i = 0; i < NLD; i++) begin
      if (dut_byp_hit[i] !== byp_hit_r[i]) begin
        $fatal(1, "cyc=%0d MISMATCH byp_hit[%0d] dut=%0b ref=%0b", cyc, i, dut_byp_hit[i], byp_hit_r[i]);
      end
      if (dut_byp_data[i] !== byp_data_r[i]) begin
        $fatal(1, "cyc=%0d MISMATCH byp_data[%0d] hit=%0b dut=%h ref=%h",
               cyc, i, byp_hit_r[i], dut_byp_data[i], byp_data_r[i]);
      end
    end
    for (int i = 0; i < NST; i++) begin
      if (dut_mrg_ok[i] !== mrg_ok_r[i] || dut_mrg_busy[i] !== mrg_busy_r[i]) begin
        $fatal(1, "cyc=%0d MISMATCH mrg[%0d] dut=(ok=%0b,busy=%0b) ref=(ok=%0b,busy=%0b)",
               cyc, i, dut_mrg_ok[i], dut_mrg_busy[i], mrg_ok_r[i], mrg_busy_r[i]);
      end
    end
    if (dut_ax_req_valid !== ax_v_r) begin
      $fatal(1, "cyc=%0d MISMATCH ax_req_valid dut=%0b ref=%0b", cyc, dut_ax_req_valid, ax_v_r);
    end
    if (ax_v_r) begin
      if (dut_ax_req_line !== ax_line_r || dut_ax_req_data !== ax_data_r) begin
        $fatal(1, "cyc=%0d MISMATCH ax_req line/data dut=(%h,%h) ref=(%h,%h)",
               cyc, dut_ax_req_line, dut_ax_req_data, ax_line_r, ax_data_r);
      end
    end

    // Clock edge + update golden registers
    @(posedge clk);
    #1;
    if (!rst_n) begin
      ref_head  = 0;
      ref_count = 0;
      ref_send  = 1'b0;
    end else begin
      ref_head  = head_a;
      ref_count = count_b;
      ref_send  = send_a;
      for (int e = 0; e < WB_N; e++) begin
        ref_line[e] = nxt_line[e];
        ref_data[e] = nxt_data[e];
      end
    end
  endtask

  always #5 clk = ~clk;

  initial begin
    rng       = 64'hCAFE_BABE_1234_5678;
    ref_head  = 0;
    ref_count = 0;
    ref_send  = 1'b0;
    for (int e = 0; e < WB_N; e++) begin
      ref_line[e] = '0;
      ref_data[e] = '0;
    end
    for (int i = 0; i < NLD; i++) cov_byp_port[i] = 0;

    // Reset
    rst_n           = 1'b0;
    ax_req_accepted = 1'b0;
    ax_resp_valid   = 1'b0;
    byp_en          = '0;
    mrg_en          = '0;
    push_valid      = 1'b0;
    push_line       = '0;
    push_data       = '0;
    for (int i = 0; i < NLD; i++) begin byp_line[i] = '0; byp_word[i] = '0; end
    for (int i = 0; i < NST; i++) begin mrg_line[i] = '0; mrg_data[i] = '0; mrg_strb[i] = '0; end
    repeat (4) @(posedge clk);
    #1;
    rst_n = 1'b1;

    for (int cyc = 0; cyc < 150000; cyc++) begin
      logic [63:0] r0, r1;
      int phase;
      phase = (cyc / 30000) % 5;
      r0 = next_rng();
      r1 = next_rng();

      // Occasional mid-run reset
      if (cyc == 50000 || cyc == 110000) begin
        rst_n = 1'b0;
        @(posedge clk);
        #1;
        ref_head  = 0;
        ref_count = 0;
        ref_send  = 1'b0;
        rst_n     = 1'b1;
        continue;
      end

      // Vary push/pop pressure across phases to thoroughly exercise empty, partial, full, and wrap-around
      case (phase)
        0: begin // high push + high pop + duplicate lines
          push_valid      = (r0[2:0] < 3'd6);
          ax_resp_valid   = (ref_count > 0) && (r0[5:3] < 3'd5);
          ax_req_accepted = (r0[7:6] != 2'd0);
        end
        1: begin // fill to full, then pop+push simultaneously
          push_valid      = (r0[2:0] < 3'd7);
          ax_resp_valid   = (ref_count > 0) && (r0[5:3] < 3'd4);
          ax_req_accepted = r0[6];
        end
        2: begin // drain-heavy
          push_valid      = (r0[2:0] < 3'd3);
          ax_resp_valid   = (ref_count > 0) && (r0[5:3] < 3'd6);
          ax_req_accepted = r0[6];
        end
        3: begin // simultaneous pop + accept + mrg + push burst
          push_valid      = 1'b1;
          ax_resp_valid   = (ref_count > 0) && r0[0];
          ax_req_accepted = r0[1];
        end
        default: begin // wide random + occasional empty ax_resp_valid
          push_valid      = r0[0];
          ax_resp_valid   = (ref_count > 0) ? r0[1] : (r0[7:2] == 6'd0);
          ax_req_accepted = r0[8];
        end
      endcase

      // Construct line addresses (3-bit pool in phases 0,1,3 for intense duplicate-line stress)
      if (phase == 0 || phase == 1 || phase == 3) begin
        push_line = {23'h2A55AA, r0[11:9]};
      end else begin
        push_line = pick_line(next_rng(), phase);
      end
      for (int w = 0; w < DWORDS; w++) begin
        push_data[w * DW +: DW] = next_rng();
      end

      for (int i = 0; i < NLD; i++) begin
        logic [63:0] rl;
        rl = next_rng();
        byp_en[i]   = rl[0];
        byp_word[i] = rl[3:1];
        if (phase == 0 || phase == 1 || phase == 3) begin
          byp_line[i] = {23'h2A55AA, rl[6:4]};
        end else begin
          byp_line[i] = pick_line(rl >> 8, phase);
        end
      end

      for (int i = 0; i < NST; i++) begin
        logic [63:0] rs;
        rs = next_rng();
        mrg_en[i] = (phase == 3) ? 1'b1 : rs[0];
        if (phase == 0 || phase == 1 || phase == 3) begin
          mrg_line[i] = {23'h2A55AA, rs[3:1]};
        end else begin
          mrg_line[i] = pick_line(rs >> 8, phase);
        end
        mrg_strb[i] = next_rng();
        for (int w = 0; w < DWORDS; w++) begin
          mrg_data[i][w * DW +: DW] = next_rng();
        end
      end

      #1; // settle comb outputs before checking
      check_and_step(cyc);
    end

    if (cov_wrap < 1000 || cov_dup_hit < 1000 || cov_full_pop_push < 1000 ||
        cov_all4_simul < 500 || cov_mrg_ok < 1000 || cov_mrg_busy < 500) begin
      $fatal(1, "INSUFFICIENT COVERAGE wrap=%0d dup=%0d full_pp=%0d all4=%0d mrg_ok=%0d mrg_busy=%0d",
             cov_wrap, cov_dup_hit, cov_full_pop_push, cov_all4_simul, cov_mrg_ok, cov_mrg_busy);
    end
    for (int i = 0; i < NLD; i++) begin
      if (cov_byp_port[i] < 1000) $fatal(1, "INSUFFICIENT COVERAGE byp_port[%0d]=%0d", i, cov_byp_port[i]);
    end

    $display("PASS tb_wb_eq: 150000 cyc | wrap=%0d dup_hit=%0d full_pop_push=%0d all4_simul=%0d mrg_ok=%0d mrg_busy=%0d byp=[%0d,%0d,%0d,%0d]",
             cov_wrap, cov_dup_hit, cov_full_pop_push, cov_all4_simul, cov_mrg_ok, cov_mrg_busy,
             cov_byp_port[0], cov_byp_port[1], cov_byp_port[2], cov_byp_port[3]);
    $finish;
  end
endmodule
`default_nettype wire
