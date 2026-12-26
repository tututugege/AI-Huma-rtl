`default_nettype none
// Wave 7 W7-A unit equivalence test for dcache_pf reqq dedup + late head_taken decouple
// Drives dcache_pf via pf_xans_* with a small 6-line pool so reqq hits full-queue simultaneous
// pop+push, head-equality on head_taken=0 vs head_taken=1, and wrap-around thousands of times.
module tb_pf_reqq_eq;
  import dcache_pkg::*;

  logic clk = 1'b0;
  always #5 clk = ~clk;

  logic                 rst_n;
  logic                 head_valid, head_llc, head_taken;
  logic [LINE_W-1:0]    head_line;
  logic [1:0]           head_vcolor;
  logic                 s2_pf_alloc_v;
  logic [LINE_W-1:0]    s2_pf_alloc_line;
  logic                 ext_pf_valid;
  logic [LINE_W-1:0]    ext_pf_line;
  logic                 fill_valid, fill_is_pf;
  logic [LINE_W-1:0]    fill_line;
  logic [NLD-1:0]       acc_valid, acc_miss, acc_pf_hit;
  logic [LINE_W-1:0]    acc_line [NLD];
  logic [31:0]          acc_pc   [NLD];
  logic [38:0]          acc_va   [NLD];
  logic [NLD-1:0]       pf_xq_v, pf_xq_llc;
  logic [38:0]          pf_xq_va [NLD];
  logic [2:0]           pf_xq_pop;
  logic [NLD-1:0]       pf_xans_v, pf_xans_llc;
  logic [LINE_W-1:0]    pf_xans_line   [NLD];
  logic [1:0]           pf_xans_vcolor [NLD];

  dcache_pf dut (
    .clk, .rst_n, .rst_sw_addr('0),
    .head_valid, .head_line, .head_llc, .head_vcolor, .head_taken,
    .s2_pf_alloc_v, .s2_pf_alloc_line,
    .ext_pf_valid, .ext_pf_line, .ext_pf_near_full(1'b0),
    .fill_valid, .fill_line, .fill_is_pf,
    .acc_valid, .acc_line, .acc_pc, .acc_va, .acc_miss, .acc_pf_hit,
    .pf_xq_v, .pf_xq_va, .pf_xq_llc, .pf_xq_pop,
    .pf_xans_v, .pf_xans_line, .pf_xans_llc, .pf_xans_vcolor
  );

  // Golden reference mirroring xans_r_q -> xa_q -> push_r_q -> original reqq dedup spec
  localparam int QD  = 8;
  localparam int QW  = 3;
  localparam int XAN = 8;

  logic [NLD-1:0]    r_xr_v;
  logic [LINE_W-1:0] r_xr_line [NLD];
  logic [1:0]        r_xr_vc   [NLD];

  logic [LINE_W-1:0] r_xa_line [XAN];
  logic [1:0]        r_xa_vc   [XAN];
  logic [3:0]        r_xa_cnt;

  logic              r_pr_v;
  logic [LINE_W-1:0] r_pr_line;
  logic [1:0]        r_pr_vc;

  logic [LINE_W-1:0] r_q_line [QD];
  logic [1:0]        r_q_vc   [QD];
  logic [QW-1:0]     r_q_head;
  logic [QW:0]       r_q_cnt;

  logic [63:0] rng = 64'hcafe_babe_dead_beef;
  function automatic logic [31:0] next_rand();
    logic [63:0] x;
    x = rng;
    x ^= x << 13;
    x ^= x >> 7;
    x ^= x << 17;
    rng = x;
    return x[31:0];
  endfunction

  int head_dup_t1_hits = 0;
  int full_pop_push_hits = 0;
  int head_taken_cnt = 0;

  initial begin
    rst_n = 1'b0;
    head_taken = 1'b0;
    s2_pf_alloc_v = 1'b0;
    s2_pf_alloc_line = '0;
    fill_valid = 1'b0;
    fill_line = '0;
    fill_is_pf = 1'b0;
    acc_valid = '0;
    acc_miss = '0;
    acc_pf_hit = '0;
    pf_xq_pop = '0;
    pf_xans_v = '0;
    pf_xans_llc = '0;
    for (int i = 0; i < NLD; i++) begin
      acc_line[i] = '0; acc_pc[i] = '0; acc_va[i] = '0;
      pf_xans_line[i] = '0; pf_xans_vcolor[i] = '0;
      r_xr_line[i] = '0; r_xr_vc[i] = '0;
    end
    r_xr_v = '0;
    r_xa_cnt = '0;
    for (int i = 0; i < XAN; i++) begin r_xa_line[i] = '0; r_xa_vc[i] = '0; end
    r_pr_v = 1'b0; r_pr_line = '0; r_pr_vc = '0;
    r_q_head = '0; r_q_cnt = '0;
    for (int i = 0; i < QD; i++) begin r_q_line[i] = '0; r_q_vc[i] = '0; end

    repeat (4) @(posedge clk);
    @(negedge clk);
    rst_n = 1'b1;

    for (int cyc = 0; cyc < 50000; cyc++) begin
      logic [31:0] r0, r1;
      logic        ref_hv;
      logic [LINE_W-1:0] ref_hl;
      logic [1:0]  ref_hvc;
      logic        take;

      #1;
      ref_hv  = (r_q_cnt != '0);
      ref_hl  = r_q_line[r_q_head];
      ref_hvc = r_q_vc[r_q_head];

      if (head_valid !== ref_hv) begin
        $fatal(1, "FAIL cyc=%0d head_valid dut=%b ref=%b (ref_cnt=%0d)", cyc, head_valid, ref_hv, r_q_cnt);
      end
      if (ref_hv && (head_line !== ref_hl || head_vcolor !== ref_hvc)) begin
        $fatal(1, "FAIL cyc=%0d head payload dut=(%0h,%0d) ref=(%0h,%0d)",
               cyc, head_line, head_vcolor, ref_hl, ref_hvc);
      end

      @(negedge clk);
      r0 = next_rand();
      r1 = next_rand();

      // Vary drain rate across bursts so queue alternates between empty, half-full, and full (cnt==8)
      if ((cyc & 63) < 20)      take = ref_hv && (r0[2:0] == 3'd0); // fill up to 8
      else if ((cyc & 63) < 44) take = ref_hv && r0[0];             // 50% pop
      else                      take = ref_hv && (r0[1:0] != 2'd0); // 75% pop
      head_taken = take;
      if (take) head_taken_cnt++;

      // Push 0..2 L1 candidates per cycle from a tiny 10-line pool (heavily collides with head_line & fills to 8)
      pf_xans_v   = '0;
      pf_xans_llc = '0;
      for (int i = 0; i < NLD; i++) begin
        pf_xans_line[i]   = '0;
        pf_xans_vcolor[i] = '0;
      end
      if (r1[1:0] != 2'd0) begin
        logic [LINE_W-1:0] ln0;
        // 30% chance to inject current head_line directly so dup_t1 (~head_oh) is heavily stressed!
        if (ref_hv && (r1[5:2] < 4'd5)) ln0 = ref_hl;
        else                            ln0 = LINE_W'(26'h1000 + {22'd0, r1[9:6]});
        pf_xans_v[0]      = 1'b1;
        pf_xans_line[0]   = ln0;
        pf_xans_vcolor[0] = r1[11:10];
      end
      if (r1[13:12] == 2'd3) begin
        pf_xans_v[1]      = 1'b1;
        pf_xans_line[1]   = LINE_W'(26'h1000 + {22'd0, r1[17:14]});
        pf_xans_vcolor[1] = r1[19:18];
      end

      @(posedge clk);
      begin
        // Original golden reqq step
        logic [QW:0]       cnt_a;
        logic [QW-1:0]     head_a;
        logic              dup, do_push, dup_with_head;
        logic [LINE_W-1:0] xa_p_l [XAN];
        logic [1:0]        xa_p_v [XAN];
        logic [3:0]        xa_p_n;
        logic              xa_pop;

        cnt_a  = r_q_cnt - (QW+1)'(take);
        head_a = r_q_head + QW'(take);
        dup    = 1'b0;
        for (int e = 0; e < QD; e++) begin
          logic [QW-1:0] pos;
          pos = QW'(e) - head_a;
          if (((QW+1)'(pos) < cnt_a) && (r_q_line[e] == r_pr_line)) dup = 1'b1;
        end
        dup_with_head = (r_q_cnt != '0) && (r_q_line[r_q_head] == r_pr_line);
        do_push = r_pr_v && !dup && (cnt_a != (QW+1)'(QD));

        if (take && r_pr_v && dup_with_head && !dup) head_dup_t1_hits++;
        if (take && (r_q_cnt == (QW+1)'(QD)) && do_push) full_pop_push_hits++;

        r_q_head <= head_a;
        r_q_cnt  <= cnt_a + (QW+1)'(do_push);
        if (do_push) begin
          r_q_line[QW'(head_a + QW'(cnt_a))] <= r_pr_line;
          r_q_vc[QW'(head_a + QW'(cnt_a))]   <= r_pr_vc;
        end

        // Mirror xans_r_q -> xa_q -> push_r_q
        for (int i = 0; i < XAN; i++) begin
          xa_p_l[i] = r_xa_line[i];
          xa_p_v[i] = r_xa_vc[i];
        end
        xa_p_n = r_xa_cnt;
        for (int q = 0; q < NLD; q++) begin
          if (r_xr_v[q] && (xa_p_n < 4'(XAN))) begin
            xa_p_l[xa_p_n[2:0]] = r_xr_line[q];
            xa_p_v[xa_p_n[2:0]] = r_xr_vc[q];
            xa_p_n = xa_p_n + 4'd1;
          end
        end
        xa_pop = (xa_p_n != 4'd0);
        r_pr_v    <= xa_pop;
        r_pr_line <= xa_pop ? xa_p_l[0] : '0;
        r_pr_vc   <= xa_pop ? xa_p_v[0] : 2'd0;
        if (xa_pop) begin
          r_xa_cnt <= xa_p_n - 4'd1;
          for (int i = 0; i < XAN - 1; i++) begin
            r_xa_line[i] <= xa_p_l[i + 1];
            r_xa_vc[i]   <= xa_p_v[i + 1];
          end
        end else begin
          r_xa_cnt <= xa_p_n;
          for (int i = 0; i < XAN; i++) begin
            r_xa_line[i] <= xa_p_l[i];
            r_xa_vc[i]   <= xa_p_v[i];
          end
        end
        r_xr_v <= pf_xans_v;
        for (int q = 0; q < NLD; q++) begin
          r_xr_line[q] <= pf_xans_line[q];
          r_xr_vc[q]   <= pf_xans_vcolor[q];
        end
      end
    end

    if (head_dup_t1_hits < 100 || full_pop_push_hits < 100) begin
      $fatal(1, "FAIL tb_pf_reqq_eq: insufficient corner coverage (head_dup_t1=%0d full_pop_push=%0d)",
             head_dup_t1_hits, full_pop_push_hits);
    end
    $display("PASS tb_pf_reqq_eq: 50000 cycles, 0 mismatches (taken=%0d head_dup_t1=%0d full_pop_push=%0d)",
             head_taken_cnt, head_dup_t1_hits, full_pop_push_hits);
    $finish;
  end
endmodule
`default_nettype wire
