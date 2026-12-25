// Direct RTL Formal Proof Harness for ACTUAL production rtl/backend/ren/ren_free_list.sv
// Proves unboundedly via k-induction (for BOTH power-of-2 INT ring NUM=32 and mod-24 FP ring NUM=24!):
//   1. free_count_q == ring_diff(tail_q, head_q)
//   2. free_ge_q[k] == (free_count_q >= k) for all k = 1..N
//   3. win_dirty_q || (win_tag_q[k] == bank[head_q + k]) for all k = 0..N-1
//   4. free_commit_rec == ring_diff(tail_d, head_commit_d)
//   5. Exact trap recovery (flush): head_q' == head_commit_d && free_count_q' == ring_diff(tail_d, head_commit_d)
//   6. Exact checkpoint restore (mispred && ckpt_hit): head_q' == ckpt_head && free_count_q' == ring_diff(tail_d, ckpt_head)
`default_nettype none

module ren_free_list_formal
  import ttg_cfg_pkg::*;
  import ren_pkg::*;
#(
  parameter int N        = 8,
  parameter int C        = 8,
  parameter int NUM      = 32,   // 32 (POW2=1 INT), 24 (POW2=0 mod-24), or 12/RING_NUM=8 (FP160 WRAP_RING POW2=1)
  parameter int RESV     = 8,
  parameter int RING_NUM = NUM
) (
  input  logic                      clk,
  input  logic                      rst_n,
  input  logic [$clog2(N+1)-1:0]    shift_raw,
  input  logic                      shift_en,
  input  logic                      walk_active,
  input  logic [C-1:0]              reclaim,
  input  logic [$clog2(C+1)-1:0]    alloc_commit_total,
  input  preg_t                     reclaim_preg [C],
  input  logic                      flush,
  input  logic                      mispred,
  input  logic                      ckpt_hit,
  input  logic [PRF_IDX_WIDTH-1:0]  ckpt_head
);

  localparam int CW        = $clog2(C + 1);
  localparam int SW        = $clog2(N + 1);
  localparam int TAG_W     = $clog2(NUM);
  localparam int RING_W    = $clog2(RING_NUM);
  localparam bit WRAP_RING = (RING_NUM < NUM);
  localparam int PW        = WRAP_RING ? (RING_W + 1) : RING_W;
  localparam int NL        = RING_NUM / N;
  localparam bit POW2      = (RING_NUM == (1 << RING_W));
  typedef logic [PW-1:0] ptr_t;

  function automatic ptr_t ring_add(input ptr_t p, input ptr_t n);
    logic [PW:0] sum;
    sum = {1'b0, p} + {1'b0, n};
    if (POW2) return sum[PW-1:0];
    return (sum >= (PW+1)'(RING_NUM)) ? ptr_t'(sum - (PW+1)'(RING_NUM)) : ptr_t'(sum);
  endfunction

  function automatic ptr_t ring_diff(input ptr_t t, input ptr_t h);
    if (POW2) return t - h;
    return (t >= h) ? (t - h) : ptr_t'(t + ptr_t'(RING_NUM) - h);
  endfunction

  logic [CW-1:0] reclaim_rank [C];
  logic [CW-1:0] reclaim_total;

  ren_rank #(.C(C)) u_rank (
    .sel   (reclaim),
    .rank  (reclaim_rank),
    .total (reclaim_total)
  );

  preg_t                     window [N];
  logic [PRF_IDX_WIDTH-1:0]  free_count, head;
  logic [N:0]                free_ge;

  ren_free_list #(
    .N        (N),
    .C        (C),
    .NUM      (NUM),
    .RESV     (RESV),
    .RING_NUM (RING_NUM),
    .TAG_BASE (0),
    .PORT_W   (PRF_IDX_WIDTH)
  ) u_dut (
    .clk                (clk),
    .rst_n              (rst_n),
    .shift_raw          (shift_raw),
    .shift_en           (shift_en),
    .walk_active        (walk_active),
    .reclaim            (reclaim),
    .reclaim_rank       (reclaim_rank),
    .reclaim_total      (reclaim_total),
    .alloc_commit_total (alloc_commit_total),
    .reclaim_preg       (reclaim_preg),
    .flush              (flush),
    .mispred            (mispred),
    .ckpt_hit           (ckpt_hit),
    .ckpt_head          (ckpt_head),
    .window             (window),
    .free_count         (free_count),
    .free_ge            (free_ge),
    .head               (head)
  );

`ifdef FORMAL
  logic f_past_valid = 1'b0;
  always_ff @(posedge clk) f_past_valid <= 1'b1;

  // Flat reference memory (synchronized identically to banks, for proving sliding window equivalence!)
  logic [TAG_W-1:0] ref_mem [RING_NUM];
  always_ff @(posedge clk) begin
    if (!rst_n) begin
      for (int i = 0; i < RING_NUM; i++) begin
        ref_mem[i] <= (i < (NUM - RESV)) ? TAG_W'(RESV + i) : '0;
      end
    end else begin
      for (int k = 0; k < C; k++) begin
        if (reclaim[k]) begin
          ptr_t wp;
          wp = ring_add(u_dut.tail_q, ptr_t'(reclaim_rank[k]));
          ref_mem[wp[RING_W-1:0]] <= reclaim_preg[k][TAG_W-1:0];
        end
      end
    end
  end

  ptr_t ref_free, ref_tail_d, ref_hcmt_d, ref_free_cmt_d, ref_ckpt_head;
  assign ref_free       = ring_diff(u_dut.tail_q, u_dut.head_q);
  assign ref_tail_d     = ring_add(u_dut.tail_q, ptr_t'(reclaim_total));
  assign ref_hcmt_d     = ring_add(u_dut.head_commit_q, ptr_t'(alloc_commit_total));
  assign ref_free_cmt_d = ring_diff(ref_tail_d, ref_hcmt_d);
  assign ref_ckpt_head  = ckpt_head[PW-1:0];

  // Protocol preconditions enforced by ren_core / ren_alloc_sel / ren_ckpt_ctl / ren_inst_pipe:
  always_comb begin
    if (!f_past_valid) assume (!rst_n);
    assume (shift_raw <= SW'(N));
    assume (alloc_commit_total <= CW'(C));
    // Valid domain tags for reclaim_preg
    for (int k = 0; k < C; k++) begin
      assume (reclaim_preg[k] < preg_t'(NUM));
    end
    // Non-power-of-2 ring pointer bounds
    if (!POW2) begin
      assume (ref_ckpt_head < ptr_t'(RING_NUM));
    end
    // Handshake: never pop more than free_count; win_dirty_q guarantees shift_raw==0 on refill cycle
    assume (flush || mispred || walk_active || !shift_en || ({1'b0, shift_raw} <= {1'b0, u_dut.free_count_q}));
    assume (!u_dut.win_dirty_q || flush || mispred || walk_active || !shift_en || (shift_raw == '0));
    // Ring never overflows RING_NUM (WRAP_RING allows full == RING_NUM; non-wrap requires < RING_NUM)
    if (WRAP_RING) begin
      assume (({1'b0, u_dut.free_count_q} + (PW+1)'(reclaim_total)) <= (PW+1)'(RING_NUM));
      assume (({1'b0, ring_diff(u_dut.tail_q, u_dut.head_commit_q)} + (PW+1)'(reclaim_total)) <= (PW+1)'(RING_NUM));
      assume (!mispred || !ckpt_hit || (ring_diff(ref_tail_d, ref_ckpt_head) <= ptr_t'(RING_NUM)));
    end else begin
      assume (({1'b0, u_dut.free_count_q} + (PW+1)'(reclaim_total)) < (PW+1)'(RING_NUM));
      assume (({1'b0, ring_diff(u_dut.tail_q, u_dut.head_commit_q)} + (PW+1)'(reclaim_total)) < (PW+1)'(RING_NUM));
    end
    // On walk_active, shift_raw <= free_count (walk replays live ROB entries <= NUM - RESV)
    assume (!walk_active || ({1'b0, shift_raw} <= {1'b0, u_dut.free_count_q}));
    // Head-commit pointer never overtakes tail (in-flight allocs <= NUM - RESV)
    assume ((PW+1)'(alloc_commit_total) <= {1'b0, ring_diff(ref_tail_d, u_dut.head_commit_q)});
  end

  // Previous-cycle control registers for 1-cycle recovery assertions
  logic p_rst_n, p_flush, p_mispred, p_ckpt_hit;
  ptr_t p_hcmt_d, p_tail_d, p_ckpt_head;
  always_ff @(posedge clk) begin
    p_rst_n     <= rst_n;
    p_flush     <= flush;
    p_mispred   <= mispred;
    p_ckpt_hit  <= ckpt_hit;
    p_hcmt_d    <= ref_hcmt_d;
    p_tail_d    <= ref_tail_d;
    p_ckpt_head <= ref_ckpt_head;
  end

  // ---- Machine-Checked Unbounded Inductive Assertions on ACTUAL ren_free_list.sv ----
  always_ff @(posedge clk) begin
    if (rst_n) begin
      if (!POW2) begin
        a_fl_ptrs_in_range: assert (u_dut.head_q < ptr_t'(RING_NUM) && u_dut.tail_q < ptr_t'(RING_NUM) &&
                                    u_dut.head_commit_q < ptr_t'(RING_NUM));
      end
      a_fl_freecnt_eq:    assert (u_dut.free_count_q == ref_free);
      a_fl_commit_rec_eq: assert (u_dut.free_commit_rec == ref_free_cmt_d);
      a_fl_ge0_const:     assert (free_ge[0] == 1'b1);
      for (int k = 1; k <= N; k++) begin
        assert (u_dut.free_ge_q[k] == (ref_free >= ptr_t'(k)));
      end
      for (int k = 0; k < N; k++) begin
        ptr_t rp;
        rp = ring_add(u_dut.head_q, ptr_t'(k));
        assert (u_dut.win_dirty_q || (u_dut.win_tag_q[k] == ref_mem[rp[RING_W-1:0]]));
      end
      // Exact 1-cycle recovery theorems
      if (f_past_valid && p_rst_n) begin
        if (p_flush) begin
          a_fl_flush_head: assert (u_dut.head_q == p_hcmt_d);
          a_fl_flush_cnt:  assert (u_dut.free_count_q == ring_diff(p_tail_d, p_hcmt_d));
        end else if (p_mispred && p_ckpt_hit) begin
          a_fl_ckpt_head:  assert (u_dut.head_q == p_ckpt_head);
          a_fl_ckpt_cnt:   assert (u_dut.free_count_q == ring_diff(p_tail_d, p_ckpt_head));
        end
      end
    end
  end

  // Exact bank-to-ref_mem structural correspondence via genvar (needed to close k-induction!)
  for (genvar b = 0; b < N; b++) begin : g_chk_bank
    for (genvar l = 0; l < NL; l++) begin : g_chk_line
      always_ff @(posedge clk) begin
        if (rst_n) begin
          a_fl_bank_eq: assert (u_dut.g_bank[b].mem_q[l] == ref_mem[l * N + b]);
        end
      end
    end
  end
`endif

endmodule
`default_nettype wire
