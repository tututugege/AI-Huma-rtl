// Equivalence test of rtl/backend/ren/ren_free_list.sv against copies of the two pre-merge modules
// (ren_free_list_ref_int = INT ren_free_list, ren_free_list_ref_fp = ren_fp_free_list), in both parameterisations
// (INT defaults; FP as ren_fp.sv instantiates it). Drives legal shift_amt (<= free_count, 0 on the refill cycle
// right after flush/mispred/walk), random reclaim/flush/mispred/walk/reset, and verifies head, free_count, free_ge
// every cycle plus window on every clean cycle (including same-cycle reclaim write bypass on empty/near-empty ring).
`default_nettype none
module eq_top import ttg_cfg_pkg::*; import ren_pkg::*; #(parameter int NVEC = 1000000) ();
  localparam int N = DECODE_WIDTH, C = COMMIT_WIDTH, CW = $clog2(C + 1), SW = $clog2(N + 1);
  logic clk = 1'b0;
  longint unsigned rs = 64'h9e3779b97f4a7c15;
  function automatic longint unsigned rnd();
    rs ^= rs << 13; rs ^= rs >> 7; rs ^= rs << 17;
    return rs;
  endfunction
  int nvec = 0, nerr = 0;

  // ---- shared random inputs ----
  logic rst_n, flush, mispred, ckpt_hit, walk_active;
  logic [C-1:0] reclaim;
  logic [CW-1:0] reclaim_rank [C];
  logic [CW-1:0] reclaim_total, alloc_commit_total;
  preg_t reclaim_preg_i [C], reclaim_preg_f [C];
  preg_t ckpt_head_i;
  fp_ptr_t ckpt_head_f;
  logic [SW-1:0] shift_i, shift_f;
  logic          shift_en;
  logic          dirty_q;

  // ---- INT: new module (defaults) vs the old ren_free_list ----
  preg_t win_ia [N], win_ib [N], cnt_ia, cnt_ib, head_ia, head_ib, head_next_i;
  logic [N:0] ge_ia;
  assign head_next_i = (head_ib + preg_t'(shift_en ? shift_i : SW'(0))) & preg_t'(PRF_NUM - 1);

  ren_free_list u_int_new (
    .clk, .rst_n, .shift_raw(shift_i), .shift_en(shift_en), .walk_active, .reclaim, .reclaim_rank, .reclaim_total, .alloc_commit_total,
    .reclaim_preg(reclaim_preg_i), .flush, .mispred, .ckpt_hit, .ckpt_head(ckpt_head_i),
    .window(win_ia), .free_count(cnt_ia), .free_ge(ge_ia), .head(head_ia));
  ren_free_list_ref_int u_int_ref (
    .clk, .rst_n, .head_next(head_next_i), .reclaim, .reclaim_rank, .reclaim_total, .alloc_commit_total,
    .reclaim_preg(reclaim_preg_i), .flush, .mispred, .ckpt_hit, .ckpt_head(ckpt_head_i),
    .window(win_ib), .free_count(cnt_ib), .head(head_ib));

  // ---- FP: new module with ren_fp.sv's parameters vs the old ren_fp_free_list ----
  preg_t win_fa [N], win_fb [N];
  fp_ptr_t cnt_fa, cnt_fb, head_fa, head_fb, head_next_f;
  logic [N:0] ge_fa;
  assign head_next_f = fp_ptr_add(head_fb, fp_ptr_t'(shift_en ? shift_f : SW'(0)));

  ren_free_list #(.NUM(FPN), .RESV(FP_ARF_NUM), .TAG_BASE(FP_TAG_BASE), .PORT_W(FP_PTR_W)) u_fp_new (
    .clk, .rst_n, .shift_raw(shift_f), .shift_en(shift_en), .walk_active, .reclaim, .reclaim_rank, .reclaim_total,
    .alloc_commit_total(reclaim_total),
    .reclaim_preg(reclaim_preg_f), .flush, .mispred, .ckpt_hit, .ckpt_head(ckpt_head_f),
    .window(win_fa), .free_count(cnt_fa), .free_ge(ge_fa), .head(head_fa));
  ren_free_list_ref_fp u_fp_ref (
    .clk, .rst_n, .head_next(head_next_f), .reclaim, .reclaim_rank, .reclaim_total,
    .reclaim_preg(reclaim_preg_f), .flush, .mispred, .ckpt_hit, .ckpt_head(ckpt_head_f),
    .window(win_fb), .free_count(cnt_fb), .head(head_fb));

  always @(posedge clk) begin
    if (!rst_n) dirty_q <= 1'b0;
    else        dirty_q <= flush | mispred | walk_active;
  end

  // Drive next-cycle stimulus on negedge (after checking current cycle) using exact legal bounds
  always @(negedge clk) begin
    if (nvec > 3 && rst_n) begin
      if (cnt_ia != cnt_ib || head_ia != head_ib) begin
        nerr++; if (nerr < 6) $display("MISMATCH INT cyc %0d count %0d/%0d head %0d/%0d", nvec, cnt_ia, cnt_ib, head_ia, head_ib);
      end
      if (cnt_fa != cnt_fb || head_fa != head_fb) begin
        nerr++; if (nerr < 6) $display("MISMATCH FP cyc %0d count %0d/%0d head %0d/%0d", nvec, cnt_fa, cnt_fb, head_fa, head_fb);
      end
      for (int k = 0; k <= N; k++) begin
        if (ge_ia[k] != (cnt_ib >= preg_t'(k))) begin nerr++; if (nerr < 6) $display("MISMATCH INT ge[%0d] cyc %0d", k, nvec); end
        if (ge_fa[k] != (cnt_fb >= fp_ptr_t'(k))) begin nerr++; if (nerr < 6) $display("MISMATCH FP ge[%0d] cyc %0d", k, nvec); end
      end
      if (!dirty_q) begin
        for (int k = 0; k < N; k++) begin
          if (win_ia[k] != win_ib[k]) begin nerr++; if (nerr < 6) $display("MISMATCH INT cyc %0d window[%0d] %0d/%0d", nvec, k, win_ia[k], win_ib[k]); end
          if (win_fa[k] != win_fb[k]) begin nerr++; if (nerr < 6) $display("MISMATCH FP cyc %0d window[%0d] %0d/%0d", nvec, k, win_fa[k], win_fb[k]); end
        end
      end
    end

    begin
      longint unsigned m;
      int max_si, max_sf, max_ri, max_rf, max_r, rcnt, si, sf;
      logic [C-1:0] rec_mask;
      m = rnd();
      rst_n = (nvec < 3) ? 1'b0 : (m[10:0] != 11'd0);
      flush       = (m[15:11] == 5'd0);
      mispred     = (m[19:16] == 4'd0);
      ckpt_hit    = m[20];
      walk_active = dirty_q && (m[22:21] == 2'd0); // walk only right after recovery/walk
      shift_en    = walk_active || (m[24:23] != 2'd0); // exercise both shift_en=1 (taken) and shift_en=0 (hold)

      // Keep free_count within legal ring bounds (< NUM) so ring_diff never wraps past NUM
      max_ri = (PRF_NUM - RAT_NUM - int'(cnt_ib));
      max_rf = (FPRF_NUM - FP_ARF_NUM - int'(cnt_fb));
      max_r  = (max_ri < max_rf) ? max_ri : max_rf;
      if (max_r < 0) max_r = 0;
      if (max_r > C) max_r = C;

      rec_mask = C'(rnd());
      rcnt = 0;
      for (int k = 0; k < C; k++) begin
        if (rec_mask[k] && rcnt < max_r) begin
          reclaim[k]      = 1'b1;
          reclaim_rank[k] = CW'(rcnt);
          rcnt++;
        end else begin
          reclaim[k]      = 1'b0;
          reclaim_rank[k] = '0;
        end
        reclaim_preg_i[k] = preg_t'(rnd() % PRF_NUM);
        reclaim_preg_f[k] = preg_t'(FP_TAG_BASE + rnd() % FPRF_NUM);
      end
      reclaim_total      = CW'(rcnt);
      alloc_commit_total = CW'(rnd() % (rcnt + 1));

      max_si = (int'(cnt_ib) < N) ? int'(cnt_ib) : N;
      max_sf = (int'(cnt_fb) < N) ? int'(cnt_fb) : N;
      si = (dirty_q && !walk_active) ? 0 : int'(rnd() % (max_si + 1));
      sf = (dirty_q && !walk_active) ? 0 : int'(rnd() % (max_sf + 1));
      shift_i = SW'(si);
      shift_f = SW'(sf);

      ckpt_head_i = preg_t'(rnd() % PRF_NUM);
      ckpt_head_f = fp_ptr_t'(rnd() % FPRF_NUM);
    end
  end

  initial begin
    rst_n = 1'b0; flush = 1'b0; mispred = 1'b0; ckpt_hit = 1'b0; walk_active = 1'b0;
    reclaim = '0; reclaim_total = '0; alloc_commit_total = '0;
    shift_i = '0; shift_f = '0; shift_en = 1'b1; ckpt_head_i = '0; ckpt_head_f = '0; dirty_q = 1'b0;
    for (int k = 0; k < C; k++) begin
      reclaim_rank[k] = '0; reclaim_preg_i[k] = '0; reclaim_preg_f[k] = '0;
    end
    for (int k = 0; k <= NVEC; k++) begin
      #1 clk = 1'b1;
      #1 clk = 1'b0;
      nvec = k;
    end
    if (nerr == 0) $display("PASS ren_free_list: %0d cycles, INT and FP parameterisations equal to the old modules", NVEC);
    else $display("FAIL ren_free_list: %0d mismatches", nerr);
    $finish;
  end
endmodule
`default_nettype wire
