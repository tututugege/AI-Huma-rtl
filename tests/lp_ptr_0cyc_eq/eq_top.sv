// Side-by-side cycle-exact equivalence test: golden 5f18feb ref_lp_ptr vs refactored lp_ptr.
`default_nettype none
module eq_top
  import ttg_cfg_pkg::*;
  import lp_pkg::*;
  import dis_pkg::AMO_LR;
#(
  parameter int NVEC = 200000
);

  logic                clk;
  logic                rst_n;
  logic                flush;
  logic                mispred;
  logic [ROBW-1:0]     dec_rob_idx;
  logic                dec_rob_flag;
  logic [NCM-1:0]      cm_valid;
  logic [4:0]          cm_type    [NCM];
  logic [4:0]          cm_amo_op  [NCM];
  logic [SQW-1:0]      cm_stq_idx [NCM];
  logic [SQ-1:0]       wbd_vec;
  logic [NDIS_ST-1:0]  al_req;
  logic [ROBW-1:0]     sq_rob_idx [SQ];
  logic [SQ-1:0]       sq_rob_flag;
  logic [SQ-1:0]       done_q_vec;

  // Reference outputs
  logic [SQ-1:0]         r_cm_go, r_al_v, r_ev_ret;
  logic [SQ*NDIS_ST-1:0] r_al_slot;
  logic [SQW-1:0]        r_head_w;
  logic [SQ-1:0]         r_head_ge_q;
  logic                  r_head_flag_w;
  logic [CNTW-1:0]       r_tail_tag_w, r_stq_free_w, r_count_w, r_ccount_w;
  logic [SQ-1:0]         r_alive_w, r_win4, r_win13, r_alive_post, r_alive_flushed, r_alive_fl;

  // DUT outputs
  logic [SQ-1:0]         d_cm_go, d_al_v, d_ev_ret;
  logic [SQ*NDIS_ST-1:0] d_al_slot;
  logic [SQW-1:0]        d_head_w;
  logic [SQ-1:0]         d_head_ge_q;
  logic                  d_head_flag_w;
  logic [CNTW-1:0]       d_tail_tag_w, d_stq_free_w, d_count_w, d_ccount_w;
  logic [SQ-1:0]         d_alive_w, d_win4, d_win13, d_alive_post, d_alive_flushed, d_alive_fl;

  ref_lp_ptr u_ref (
    .clk, .rst_n, .flush, .mispred, .dec_rob_idx, .dec_rob_flag,
    .cm_valid, .cm_type, .cm_amo_op, .cm_stq_idx, .wbd_vec,
    .cm_go(r_cm_go), .al_req, .al_v(r_al_v), .al_slot(r_al_slot),
    .sq_rob_idx, .sq_rob_flag, .done_q_vec, .ev_ret(r_ev_ret),
    .head_w(r_head_w), .head_ge_q(r_head_ge_q), .head_flag_w(r_head_flag_w),
    .tail_tag_w(r_tail_tag_w), .stq_free_w(r_stq_free_w), .count_w(r_count_w), .ccount_w(r_ccount_w),
    .alive_w(r_alive_w), .win4(r_win4), .win13(r_win13),
    .alive_post(r_alive_post), .alive_flushed(r_alive_flushed), .alive_fl(r_alive_fl)
  );

  lp_ptr u_dut (
    .clk, .rst_n, .flush, .mispred, .dec_rob_idx, .dec_rob_flag,
    .cm_valid, .cm_type, .cm_amo_op, .cm_stq_idx, .wbd_vec,
    .cm_go(d_cm_go), .al_req, .al_v(d_al_v), .al_slot(d_al_slot),
    .sq_rob_idx, .sq_rob_flag, .done_q_vec, .ev_ret(d_ev_ret),
    .head_w(d_head_w), .head_ge_q(d_head_ge_q), .head_flag_w(d_head_flag_w),
    .tail_tag_w(d_tail_tag_w), .stq_free_w(d_stq_free_w), .count_w(d_count_w), .ccount_w(d_ccount_w),
    .alive_w(d_alive_w), .win4(d_win4), .win13(d_win13),
    .alive_post(d_alive_post), .alive_flushed(d_alive_flushed), .alive_fl(d_alive_fl)
  );

  initial begin
    clk = 1'b0;
    forever #5 clk = ~clk;
  end

  // Deterministic xorshift64* PRNG
  logic [63:0] rng;
  function automatic logic [63:0] next_rng();
    logic [63:0] x;
    x = rng;
    x ^= x >> 12;
    x ^= x << 25;
    x ^= x >> 27;
    rng = x;
    return x * 64'h2545F4914F6CDD1D;
  endfunction

  // Shadow ROB tags per STQ slot (monotonic 9-bit {flag, idx} in program order)
  logic [ROBW:0] next_rob_tag;
  logic [ROBW:0] slot_rob_tag [SQ];
  int            n_flush, n_mispred, n_both, n_commit_hi, n_wrap, n_full, n_empty, n_first_miss;

  task automatic check_eq(input int cyc);
    if (r_cm_go         !== d_cm_go         ||
        r_al_v          !== d_al_v          ||
        r_al_slot       !== d_al_slot       ||
        r_ev_ret        !== d_ev_ret        ||
        r_head_w        !== d_head_w        ||
        r_head_ge_q     !== d_head_ge_q     ||
        r_head_flag_w   !== d_head_flag_w   ||
        r_tail_tag_w    !== d_tail_tag_w    ||
        r_stq_free_w    !== d_stq_free_w    ||
        r_count_w       !== d_count_w       ||
        r_ccount_w      !== d_ccount_w      ||
        r_alive_w       !== d_alive_w       ||
        r_win4          !== d_win4          ||
        r_win13         !== d_win13         ||
        r_alive_post    !== d_alive_post    ||
        r_alive_flushed !== d_alive_flushed ||
        r_alive_fl      !== d_alive_fl) begin
      $display("FAIL lp_ptr_0cyc_eq at cyc=%0d flush=%b mispred=%b al_req=%b cm_valid=%b",
               cyc, flush, mispred, al_req, cm_valid);
      $display("  cm_go:         ref=%h dut=%h", r_cm_go, d_cm_go);
      $display("  al_v:          ref=%h dut=%h", r_al_v, d_al_v);
      $display("  ev_ret:        ref=%h dut=%h", r_ev_ret, d_ev_ret);
      $display("  head/tail:     ref=(%0d,%0d) dut=(%0d,%0d)", r_head_w, r_tail_tag_w, d_head_w, d_tail_tag_w);
      $display("  stq_free:      ref=%0d dut=%0d", r_stq_free_w, d_stq_free_w);
      $display("  count/ccount:  ref=(%0d,%0d) dut=(%0d,%0d)", r_count_w, r_ccount_w, d_count_w, d_ccount_w);
      $display("  alive/post/fl: ref=(%h,%h,%h) dut=(%h,%h,%h)",
               r_alive_w, r_alive_post, r_alive_fl, d_alive_w, d_alive_post, d_alive_fl);
      $fatal(1, "lp_ptr_0cyc_eq MISMATCH");
    end
  endtask

  initial begin
    rng          = 64'h1234_5678_9abc_def1;
    rst_n        = 1'b0;
    flush        = 1'b0;
    mispred      = 1'b0;
    dec_rob_idx  = '0;
    dec_rob_flag = 1'b0;
    cm_valid     = '0;
    wbd_vec      = '0;
    al_req       = '0;
    done_q_vec   = '0;
    next_rob_tag = '0;
    n_flush      = 0;
    n_mispred    = 0;
    n_both       = 0;
    n_commit_hi  = 0;
    n_wrap       = 0;
    n_full       = 0;
    n_empty      = 0;
    n_first_miss = 0;
    for (int i = 0; i < NCM; i++) begin
      cm_type[i]    = '0;
      cm_amo_op[i]  = '0;
      cm_stq_idx[i] = '0;
    end
    for (int s = 0; s < SQ; s++) begin
      slot_rob_tag[s] = '0;
      sq_rob_idx[s]   = '0;
      sq_rob_flag[s]  = 1'b0;
    end

    // Hold reset for 3 cycles
    repeat (3) begin
      @(negedge clk);
      @(posedge clk);
      #1;
      check_eq(-1);
    end
    rst_n = 1'b1;

    for (int cyc = 0; cyc < NVEC; cyc++) begin
      logic [63:0] r0, r1, r2;
      int          free_now, cnt_now, ccnt_now, uncmt_now;
      int          want_al, max_cm, cm_cnt, placed;
      logic [SQW-1:0] cptr, tptr;
      logic        force_miss;
      logic [ROBW:0] min_cut_tag;

      @(negedge clk);
      r0 = next_rng();
      r1 = next_rng();
      r2 = next_rng();

      cnt_now   = int'(r_count_w);
      ccnt_now  = int'(r_ccount_w);
      free_now  = int'(r_stq_free_w);
      uncmt_now = cnt_now - ccnt_now;
      cptr      = r_head_w + r_ccount_w[SQW-1:0];
      tptr      = r_tail_tag_w[SQW-1:0];

      if (cnt_now == SQ) n_full++;
      if (cnt_now == 0)  n_empty++;
      if (r_head_w > tptr && cnt_now > 0) n_wrap++;

      // 1. Randomly set wbd_vec and done_q_vec on active/committed slots (with partial holes)
      //    Periodically pause retire (cyc[7:0] < 32) to drive STQ all the way to full (count == 64)!
      for (int s = 0; s < SQ; s++) begin
        if (r_alive_w[s]) begin
          if ((next_rng() & 64'h3) != 0) wbd_vec[s] = 1'b1;
        end else begin
          wbd_vec[s] = 1'b0;
        end
        if (r_win4[s] && (cyc[7:0] >= 8'd32)) begin
          if ((next_rng() & 64'h3) != 0) done_q_vec[s] = 1'b1;
        end else begin
          done_q_vec[s] = 1'b0;
        end
      end
      // Occasionally clear a wbd bit in the commit window to stress mid-group wbd_pfx breaks
      if (r0[3:0] == 4'h0) begin
        automatic int hole = int'(r0[6:4]);
        wbd_vec[cptr + SQW'(hole)] = 1'b0;
      end

      // 2. Drive commit ports (mix of stores, AMO_SC, AMO_LR, non-stores; consecutive stq_idx or deliberate miss)
      cm_valid   = '0;
      force_miss = (r0[11:8] == 4'hF);  // ~6% test first_ok == 0
      max_cm     = (uncmt_now < NCM) ? uncmt_now : NCM;
      cm_cnt     = (max_cm > 0) ? (int'(r0[15:12]) % (max_cm + 1)) : 0;
      if (force_miss) begin
        cm_cnt = 1 + (int'(r0[14:12]) % 4);
        n_first_miss++;
      end
      placed = 0;
      for (int i = 0; i < NCM; i++) begin
        cm_type[i]    = 5'd1; // non-store default
        cm_amo_op[i]  = 5'd0;
        cm_stq_idx[i] = SQW'(r1[i*6 +: 6]);
        if ((r1[56+i] || (NCM - i <= cm_cnt - placed)) && placed < cm_cnt) begin
          cm_valid[i] = 1'b1;
          if (r2[i]) begin
            cm_type[i]   = 5'd18; // AMO store (non-LR)
            cm_amo_op[i] = 5'd3;  // AMO_SC / AMOADD
          end else begin
            cm_type[i]   = 5'd6;  // regular store
            cm_amo_op[i] = 5'd0;
          end
          if (force_miss && placed == 0) begin
            cm_stq_idx[i] = cptr + SQW'(1 + (int'(r2[15:12]) % (SQ - 1)));
          end else begin
            cm_stq_idx[i] = cptr + SQW'(placed);
          end
          placed++;
        end else if (r2[16+i]) begin
          // Valid non-store or AMO_LR interleaved
          cm_valid[i] = 1'b1;
          if (r2[24+i]) begin
            cm_type[i]   = 5'd18;
            cm_amo_op[i] = AMO_LR;
          end else begin
            cm_type[i]   = 5'd2;
            cm_amo_op[i] = 5'd0;
          end
        end
      end
      if (!force_miss && placed >= 4) n_commit_hi++;

      // 3. Drive prefix-compact al_req (0..min(NDIS_ST, free_now))
      want_al = int'(r0[19:16]) % (NDIS_ST + 1);
      if (want_al > free_now) want_al = free_now;
      al_req = '0;
      for (int i = 0; i < NDIS_ST; i++) begin
        if (i < want_al) al_req[i] = 1'b1;
      end

      // 4. Drive flush / mispred (including simultaneous flush && mispred!)
      flush   = (r0[25:20] == 6'h01) || (r0[27:20] == 8'hFF);
      mispred = (r0[31:26] == 6'h02) || (r0[27:20] == 8'hFF);
      if (flush && mispred) n_both++;
      else if (flush)       n_flush++;
      else if (mispred)     n_mispred++;

      // Choose dec_rob_idx/flag >= all committing stores (and >= committed stores) so SVA invariant holds
      min_cut_tag = next_rob_tag;
      if (uncmt_now > 0) begin
        // Pick an uncommitted slot strictly after any committing stores in this cycle
        automatic int start_off = force_miss ? 0 : placed;
        if (start_off < uncmt_now) begin
          automatic int pick_off = start_off + (int'(r0[39:32]) % (uncmt_now - start_off + 1));
          if (pick_off < uncmt_now) begin
            automatic logic [SQW-1:0] pick_s = cptr + SQW'(pick_off);
            // Cut either right before pick_s (if pick_off > start_off) or right at pick_s
            min_cut_tag = slot_rob_tag[pick_s] - ((r0[40] && pick_off > start_off) ? (ROBW+1)'(1) : '0);
          end else begin
            min_cut_tag = next_rob_tag; // miss all entries
          end
        end
      end
      dec_rob_idx  = min_cut_tag[ROBW-1:0];
      dec_rob_flag = min_cut_tag[ROBW];

      // Present current sq_rob_idx/flag
      for (int s = 0; s < SQ; s++) begin
        sq_rob_idx[s]  = slot_rob_tag[s][ROBW-1:0];
        sq_rob_flag[s] = slot_rob_tag[s][ROBW];
      end

      // Check combinational outputs before clock edge
      #1;
      check_eq(cyc);

      // Update shadow ROB tags for newly allocated slots (when !flush && !mispred)
      if (!flush && !mispred) begin
        for (int i = 0; i < NDIS_ST; i++) begin
          if (al_req[i]) begin
            automatic logic [SQW-1:0] aslot = tptr + SQW'(i);
            slot_rob_tag[aslot] = next_rob_tag;
            next_rob_tag        = next_rob_tag + (ROBW+1)'(1);
          end
        end
      end

      @(posedge clk);
      #1;
      check_eq(cyc);
    end

    $display("PASS lp_ptr_0cyc_eq: %0d cycles 0 mismatches (flush=%0d mispred=%0d both=%0d cm>=4=%0d first_miss=%0d wrap=%0d full=%0d empty=%0d)",
             NVEC, n_flush, n_mispred, n_both, n_commit_hi, n_first_miss, n_wrap, n_full, n_empty);
    $finish;
  end

endmodule
`default_nettype wire
