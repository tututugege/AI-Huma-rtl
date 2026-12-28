// Side-by-side 0-cycle equivalence + directed corner-case + FI test for Wave 10 T4 bpu_pdq
// (7x 2PRF RF + pure-FF head_q + next_q/sram_re_q) vs frozen Wave 9 FF FIFO reference.
`default_nettype none

module eq_top #(
  parameter int NCYC      = 100000,
  parameter bit FAULT_INJ = 1'b0
);
  import ttg_cfg_pkg::*;
  import bpu_pkg::*;
  import bpu_stage_pkg::*;

  logic                 clk = 1'b0;
  logic                 rst_n = 1'b0;
  always #5 clk = ~clk;

  logic                 pop, push, clear;
  ck_t                  push_ck;
  logic [XLEN_BITS-1:0] push_base;
  logic                 d_head_valid;
  ck_t                  d_head_ck;
  logic [XLEN_BITS-1:0] d_head_base;

  bpu_pdq u_dut (
    .clk, .rst_n, .pop, .push, .push_ck, .push_base, .clear,
    .head_valid(d_head_valid), .head_ck(d_head_ck), .head_base(d_head_base)
  );

  typedef struct packed {
    ck_rf_t                 ck;
    logic [FTB_VA_BITS-1:0] base;
  } ref_ent_t;

  ref_ent_t ref_mem [PQ_DEPTH];
  int       ref_rd = 0, ref_wr = 0, ref_cnt = 0;

  logic [63:0] rng = 64'hdead_beef_cafe_5678;
  function automatic logic [63:0] next_rng();
    rng = rng ^ (rng >> 12);
    rng = rng ^ (rng << 25);
    rng = rng ^ (rng >> 27);
    return rng * 64'h2545f4914f6cdd1d;
  endfunction

  function automatic ck_t rand_ck();
    ck_t c;
    c = '0;
    c.h.head = next_rng()[HR_PTR_W-1:0];
    for (int k = 0; k < EX_FH_K; k++) begin
      for (int t = 0; t < EX_TN; t++) begin
        logic [EX_FH_W-1:0] msk;
        msk = EX_FH_W'((32'd1 << ex_fh_len(k)) - 32'd1);
        c.h.ex_fh[k][t] = next_rng()[EX_FH_W-1:0] & msk;
      end
    end
    c.h.sc_fh = next_rng()[$bits(sc_fh_t)-1:0];
    c.h.bt_fh = bt_fh_t'({next_rng(), next_rng()});
    c.r.tosr  = next_rng()[RASQ_W-1:0];
    c.r.tosw  = next_rng()[RASQ_W-1:0];
    c.r.cnt   = next_rng()[RAS_CNT_W-1:0];
    c.r.top   = next_rng()[FTB_VA_BITS-1:0]; // intentionally non-zero; dead on output
    c.sc      = next_rng()[$bits(sc_scalar_ck_t)-1:0];
    return c;
  endfunction

  int cnt_empty_push = 0, cnt_cnt1_rw = 0, cnt_cnt2_rw = 0, cnt_cnt3_rw = 0;
  int cnt_full_rw = 0, cnt_full_drop = 0, cnt_clears = 0, cnt_cap_idle = 0;

  task automatic step_and_check(
    input int   tag_cyc,
    input logic i_push,
    input logic i_pop,
    input logic i_clear
  );
    logic                 r_hv, do_pop, do_push;
    ck_t                  r_ck, chk_ck;
    logic [XLEN_BITS-1:0] r_base;
    logic [63:0]          r1;

    @(negedge clk);
    r1        = next_rng();
    push      = i_push;
    pop       = i_pop;
    clear     = i_clear;
    push_ck   = rand_ck();
    push_base = sv39_unpack(r1[FTB_VA_BITS-1:0]);

    #1;
    r_hv   = (ref_cnt != 0);
    r_ck   = unpack_ck_rf(ref_mem[ref_rd].ck);
    r_base = sv39_unpack(ref_mem[ref_rd].base);

    chk_ck = d_head_ck;
    if (FAULT_INJ && r_hv && tag_cyc >= 200) begin
      chk_ck.h.head ^= 10'd1;
    end

    if (d_head_valid !== r_hv) begin
      $display("MISMATCH head_valid cyc=%0d dut=%0b ref=%0b cnt=%0d", tag_cyc, d_head_valid, r_hv, ref_cnt);
      $fatal(1);
    end
    if (r_hv) begin
      if (chk_ck !== r_ck || d_head_base !== r_base) begin
        if (FAULT_INJ) begin
          $display("FAULT_INJ CAUGHT at cyc=%0d (cnt=%0d)", tag_cyc, ref_cnt);
          $fatal(1);
        end
        $display("MISMATCH data cyc=%0d cnt=%0d base_dut=%0h base_ref=%0h head_dut=%0h head_ref=%0h",
                 tag_cyc, ref_cnt, d_head_base, r_base, chk_ck.h.head, r_ck.h.head);
        $fatal(1);
      end
    end

    do_pop  = pop && r_hv;
    do_push = push && ((ref_cnt - int'(do_pop)) < PQ_DEPTH);
    if (!clear && do_push && (ref_cnt == 0))                 cnt_empty_push++;
    if (!clear && do_pop && do_push && (ref_cnt == 1))       cnt_cnt1_rw++;
    if (!clear && do_pop && do_push && (ref_cnt == 2))       cnt_cnt2_rw++;
    if (!clear && do_pop && do_push && (ref_cnt == 3))       cnt_cnt3_rw++;
    if (!clear && do_pop && do_push && (ref_cnt == PQ_DEPTH)) cnt_full_rw++;
    if (!clear && push && !do_push)                          cnt_full_drop++;
    if (clear)                                               cnt_clears++;

    @(posedge clk);
    if (clear) begin
      ref_rd  = 0;
      ref_wr  = 0;
      ref_cnt = 0;
    end else begin
      if (do_push) begin
        ref_mem[ref_wr] = '{ck: pack_ck_rf(pack_ck_slim(push_ck)), base: sv39_pack(push_base)};
        ref_wr = (ref_wr + 1) % PQ_DEPTH;
      end
      if (do_pop) ref_rd = (ref_rd + 1) % PQ_DEPTH;
      ref_cnt = ref_cnt - int'(do_pop) + int'(do_push);
    end
  endtask

  initial begin
    pop = 0; push = 0; clear = 0; push_ck = '0; push_base = '0;
    rst_n = 1'b0;
    repeat (3) @(posedge clk);
    @(negedge clk);
    rst_n = 1'b1;

    // ---- Directed corner cases ----
    // 1) Empty -> push -> immediate pop+push at cnt=1 -> pop to empty
    step_and_check(-1, 1'b1, 1'b0, 1'b0); // 0 -> 1
    step_and_check(-2, 1'b1, 1'b1, 1'b0); // 1 -> 1 (push_to_head)
    step_and_check(-3, 1'b0, 1'b1, 1'b0); // 1 -> 0
    // 2) Push 2 -> pop+push at cnt=2 -> push to 3 -> pop (sram_re=1) -> idle (cap_sram_next=1) -> push -> pop*3
    step_and_check(-4, 1'b1, 1'b0, 1'b0); // 0 -> 1
    step_and_check(-5, 1'b1, 1'b0, 1'b0); // 1 -> 2 (push_to_next)
    step_and_check(-6, 1'b1, 1'b1, 1'b0); // 2 -> 2 (pop_to_head + push_to_next)
    step_and_check(-7, 1'b1, 1'b0, 1'b0); // 2 -> 3 (sram_we)
    step_and_check(-8, 1'b0, 1'b1, 1'b0); // 3 -> 2 (sram_re=1)
    step_and_check(-9, 1'b0, 1'b0, 1'b0); // 2 -> 2 (sram_re_q=1, cap_sram_next=1!)
    cnt_cap_idle++;
    step_and_check(-10, 1'b1, 1'b0, 1'b0); // 2 -> 3 (sram_we while next_q holds captured entry)
    step_and_check(-11, 1'b0, 1'b1, 1'b0); // 3 -> 2 (sram_re=1)
    step_and_check(-12, 1'b1, 1'b1, 1'b0); // 2 -> 2 (sram_re_q=1 + pop_to_head + push_to_next!)
    step_and_check(-13, 1'b0, 1'b1, 1'b0); // 2 -> 1
    step_and_check(-14, 1'b0, 1'b1, 1'b0); // 1 -> 0
    // 3) Fill completely to 32 + 2 full drops + 5 full push+pop + back-to-back drain 32 -> 0
    for (int i = 0; i < PQ_DEPTH + 2; i++) step_and_check(-100 - i, 1'b1, 1'b0, 1'b0);
    for (int i = 0; i < 5; i++)            step_and_check(-200 - i, 1'b1, 1'b1, 1'b0);
    for (int i = 0; i < PQ_DEPTH + 1; i++) step_and_check(-300 - i, 1'b0, 1'b1, 1'b0);
    // 4) Clear right after sram_re=1 & simultaneous clear+push+pop
    for (int i = 0; i < 5; i++) step_and_check(-400 - i, 1'b1, 1'b0, 1'b0);
    step_and_check(-410, 1'b0, 1'b1, 1'b0); // sram_re=1
    step_and_check(-411, 1'b1, 1'b1, 1'b1); // clear while sram_re_q=1!
    step_and_check(-412, 1'b1, 1'b0, 1'b0); // push into cleared empty

    // ---- 100k random stress across 4 traffic regimes ----
    for (int cyc = 0; cyc < NCYC; cyc++) begin
      logic [63:0] r0;
      logic        c_i, p_i, o_i;
      int          phase;
      r0    = next_rng();
      phase = (cyc / 1000) % 4;
      c_i   = (r0[6:0] == 7'd0);
      case (phase)
        0: begin p_i = (r0[9:8] != 2'd0); o_i = (r0[11:10] == 2'd0); end
        1: begin p_i = (r0[9:8] == 2'd0); o_i = (r0[11:10] != 2'd0); end
        2: begin p_i = r0[8];             o_i = r0[9];               end
        default: begin p_i = (r0[10:8] < 3'd5); o_i = (r0[13:11] < 3'd5); end
      endcase
      step_and_check(cyc, p_i, o_i, c_i);
    end

    if (FAULT_INJ) begin
      $display("ERROR: FAULT_INJ=1 was NOT caught!");
      $fatal(1);
    end
    $display("PASS w10_bpu_pdq_eq: %0d cyc, 0 errs | empty_push=%0d cnt1_rw=%0d cnt2_rw=%0d cnt3_rw=%0d full_rw=%0d full_drop=%0d clears=%0d cap_idle=%0d",
             NCYC, cnt_empty_push, cnt_cnt1_rw, cnt_cnt2_rw, cnt_cnt3_rw, cnt_full_rw, cnt_full_drop, cnt_clears, cnt_cap_idle);
    $finish;
  end
endmodule
`default_nettype wire
