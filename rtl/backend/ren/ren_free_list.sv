// Ref: back-end/Ren.cpp  class Ren  (free_list, free_head, free_head_commit, free_tail; F/D: the fp_* copies)
`default_nettype none

// 8-bank 1R1W circular free list of physical registers, one instance per register domain:
//   INT (defaults): NUM = PRF_NUM = 256, RING_NUM = 256 (8 banks x 32 rows, POW2=1, 8-bit wrap),
//                   ports ckpt_head / head / free_count are preg_t wide (PORT_W = PRF_IDX_WIDTH);
//   FP  (ren_fp):   NUM = FPRF_NUM = 160, RESV = 32, RING_NUM = 128 (8 banks x 16 rows, POW2=1, WRAP_RING=1,
//                   8-bit wrap pointers {wrap, idx[6:0]} and 8-bit local tags 0..159), PORT_W = FP_PTR_W.
// The banks hold the local tag (preg - TAG_BASE); the read side adds TAG_BASE back (INT: TAG_BASE = 0).
// Timing architecture (0-cycle):
//   - Pre-registers the 8-entry head window win_tag_q[0..7], free_count_q, and threshold bitmap free_ge_q[1..N]
//     so S2 allocation & handshake start directly from FFs (cuts 32:1 bank read, 8:1 rotate, and mod-96 sub).
//   - Write side derives each bank's unique rank offset r_of_b = (b - tail_bank) mod NB and target write line
//     bank_wline[b] = (b < tail_bank) ? tail_next_line : tail_line directly from tail_q FF, eliminating 8x
//     ring_add adders and 8x 8:1 bank_wline muxes off the rob_commit_valid -> reclaim critical cone.
//   - Late-arriving dis_ready (shift_en = walk_active | dis_ready) is factored to the final 2:1 mux before
//     win_tag_q, head_q, free_count_q, and free_ge_q: taken (shift_raw) and hold (shift=0 / win_dirty_q refill)
//     candidates including same-cycle reclaim write bypass are precomputed in parallel without shift_en.
//   - Recovery / walk cycle (flush | mispred | walk_active): sets win_dirty_q = 1 (in ren, kill/walk guarantees
//     S2 valid_q == 0 and shift_raw == 0 on the next non-walk cycle); on that cycle win_dirty_q refills
//     win_tag_q[0..7] directly from bank_d[head_q + 0..7] via the hold/refill path and clears win_dirty_q.
module ren_free_list
  import ttg_cfg_pkg::*;
  import ren_pkg::*;
#(
  parameter int N        = DECODE_WIDTH,
  parameter int C        = COMMIT_WIDTH,
  parameter int CW       = $clog2(C + 1),
  parameter int SW       = $clog2(N + 1),
  parameter int NUM      = PRF_NUM,          // registers of the domain (local tags 0..NUM-1)
  parameter int RESV     = RAT_NUM,          // registers held by the architectural RAT at reset (not in the list)
  parameter int RING_NUM = NUM,              // physical ring slots (FP160: 128 = 2^7 with 8-bit wrap pointers)
  parameter int TAG_BASE = 0,                // first preg tag of the domain (FP: FP_TAG_BASE)
  parameter int PORT_W   = PRF_IDX_WIDTH     // width of the ring-position ports (>= PW)
) (
  input  logic                 clk,
  input  logic                 rst_n,
  input  logic [SW-1:0]        shift_raw,         // candidate pop count (independent of dis_ready; 0..N)
  input  logic                 shift_en,          // late commit enable (walk_active | dis_ready) -> final 2:1 mux
  input  logic                 walk_active,       // forward walk active (window not consumed; refill after walk)
  input  logic [C-1:0]         reclaim,
  input  logic [CW-1:0]        reclaim_rank [C],
  input  logic [CW-1:0]        reclaim_total,
  input  logic [CW-1:0]        alloc_commit_total,  // committing slots that took a register (head_commit advance)
  input  preg_t                reclaim_preg [C],  // old_dest_preg of committing slots
  input  logic                 flush,
  input  logic                 mispred,
  input  logic                 ckpt_hit,
  /* verilator lint_off UNUSEDSIGNAL */   // waiver: ring positions are log2(NUM) bits, the INT ports are preg_t wide
  input  logic [PORT_W-1:0]    ckpt_head,         // sparse checkpoint head (a ring position)
  /* verilator lint_on UNUSEDSIGNAL */
  output preg_t                window [N],        // free_list[head + k] (full preg tags, directly from win_tag_q)
  output logic [PORT_W-1:0]    free_count,        // directly from free_count_q
  output logic [N:0]           free_ge,           // free_ge[k] = (free_count >= k), bit 0 is const 1'b1
  output logic [PORT_W-1:0]    head
);

  localparam int NB        = N;
  localparam int NL        = RING_NUM / NB;
  localparam int TAG_W     = $clog2(NUM);              // stored local tag width (0..NUM-1)
  localparam int RING_W    = $clog2(RING_NUM);         // ring slot index width (0..RING_NUM-1)
  // 1: extra MSB wrap bit distinguishes empty (0) vs full (RING_NUM)
  localparam bit WRAP_RING = (RING_NUM < NUM);
  localparam int PW        = WRAP_RING ? (RING_W + 1) : RING_W; // pointer & free_count width
  localparam int BW        = $clog2(NB);
  localparam int LW        = $clog2(NL);
  localparam int SUMW      = BW + 2;                   // covers max base_bank(7) + 2*NB-1(15) = 22
  localparam bit POW2      = (RING_NUM == (1 << RING_W));       // ring wraps for free at 2^PW
  typedef logic [PW-1:0] ptr_t;

  // ring position p + n (n <= RING_NUM): free binary wrap when POW2, else mod RING_NUM
  function automatic ptr_t ring_add(input ptr_t p, input ptr_t n);
    logic [PW:0] sum;
    sum = {1'b0, p} + {1'b0, n};
    if (POW2) return sum[PW-1:0];
    return (sum >= (PW+1)'(RING_NUM)) ? ptr_t'(sum - (PW+1)'(RING_NUM)) : ptr_t'(sum);
  endfunction

  // circular distance (t - h) mod (2^PW if POW2 else RING_NUM)
  function automatic ptr_t ring_diff(input ptr_t t, input ptr_t h);
    if (POW2) return t - h;
    return (t >= h) ? (t - h) : ptr_t'(t + ptr_t'(RING_NUM) - h);
  endfunction

  ptr_t head_q, head_d, head_commit_q, head_commit_d, tail_q, tail_d;
  ptr_t free_count_q, free_count_d;
  logic [N:1] free_ge_q, free_ge_d;
  logic [TAG_W-1:0] win_tag_q [NB];
  logic [TAG_W-1:0] win_tag_d [NB];
  logic             win_dirty_q, win_dirty_d;

  assign head       = PORT_W'(head_q);
  assign free_count = PORT_W'(free_count_q);
  assign free_ge    = {free_ge_q, 1'b1};

  for (genvar k = 0; k < NB; k++) begin : g_win_out
    assign window[k] = preg_t'(TAG_BASE) + preg_t'(win_tag_q[k]);
  end

  // ---- write side: bank_wline[b] and rank offset r_of_b depend ONLY on tail_q FF (no mod-NUM adders!) ----
  logic [LW-1:0]    tail_line, tail_next_line;
  logic [BW-1:0]    tail_bank;
  logic [NB-1:0]    bank_we;
  logic [LW-1:0]    bank_wline [NB];
  logic [TAG_W-1:0] bank_wdata [NB];
  logic [TAG_W-1:0] local_reclaim [C];

  assign tail_line = tail_q[BW +: LW];
  assign tail_bank = tail_q[BW-1:0];
  if (POW2) begin : g_tline_pow2
    assign tail_next_line = tail_line + LW'(1);
  end else begin : g_tline_mod
    assign tail_next_line = (tail_line == LW'(NL - 1)) ? LW'(0) : (tail_line + LW'(1));
  end

  for (genvar k = 0; k < C; k++) begin : g_ltag
    /* verilator lint_off UNUSEDSIGNAL */   // waiver: the bits above the local tag are 0 inside the domain
    preg_t local_tag;
    /* verilator lint_on UNUSEDSIGNAL */
    assign local_tag        = reclaim_preg[k] - preg_t'(TAG_BASE);
    assign local_reclaim[k] = local_tag[TAG_W-1:0];
  end

  // ---- read line decode (from head_q FF): reads head_q + 0..7 when win_dirty_q, else head_q + 8..15 ----
  logic [LW-1:0]    base_line, next_line, next2_line;
  logic [BW-1:0]    base_bank;
  logic [NL-1:0]    base_oh, next_oh, next2_oh;
  logic [NB-1:0]    bb_oh;
  logic [TAG_W-1:0] bank_rd [NB];
  logic [TAG_W-1:0] bank_rot [NB];

  assign base_line = head_q[BW +: LW];
  if (POW2) begin : g_line_pow2
    assign next_line  = base_line + LW'(1);
    assign next2_line = base_line + LW'(2);
  end else begin : g_line_mod
    assign next_line  = (base_line == LW'(NL - 1)) ? LW'(0) : (base_line + LW'(1));
    assign next2_line = (base_line == LW'(NL - 2)) ? LW'(0)
                      : (base_line == LW'(NL - 1)) ? LW'(1)
                      : (base_line + LW'(2));
  end
  assign base_bank = head_q[BW-1:0];

  for (genvar l = 0; l < NL; l++) begin : g_line_dec
    assign base_oh[l]  = (base_line == LW'(l));
    // next_oh / next2_oh are 0-gate cyclic shifts of base_oh (exact for both power-of-2 and mod-12 NL)
    assign next_oh[l]  = base_oh[(l + NL - 1) % NL];
    assign next2_oh[l] = base_oh[(l + NL - 2) % NL];
  end
  for (genvar b = 0; b < NB; b++) begin : g_bank_dec
    assign bb_oh[b] = (base_bank == BW'(b));
  end

`ifndef SYNTHESIS
  logic [TAG_W-1:0] sva_flat [NB * NL];
`endif

  for (genvar b = 0; b < NB; b++) begin : g_bank
    logic [TAG_W-1:0] mem_q [NL];
`ifndef SYNTHESIS
    for (genvar sl = 0; sl < NL; sl++) begin : g_sva_flat
      assign sva_flat[sl * NB + b] = mem_q[sl];
    end
`endif
    logic [BW-1:0] r_of_b;
    logic [C-1:0]  hit;
    logic          use_next;
    logic [NL-1:0] cur_oh, nxt_oh, rd_oh;

    assign r_of_b = BW'(b) - tail_bank;
    if (b == NB - 1) begin : g_wlast
      assign bank_wline[b] = tail_line;
      assign use_next      = 1'b0;
    end else begin : g_wother
      assign bank_wline[b] = (BW'(b) < tail_bank) ? tail_next_line : tail_line;
      assign use_next      = (BW'(b) < base_bank);
    end
    for (genvar k = 0; k < C; k++) begin : g_port
      assign hit[k] = reclaim[k] & (reclaim_rank[k] == CW'(r_of_b));
    end
    assign bank_we[b] = |hit;
    ttg_onehot_mux #(.N(C), .W(TAG_W)) u_wdata (.sel(hit), .data(local_reclaim), .out(bank_wdata[b]));

    always_ff @(posedge clk) begin
      if (!rst_n) begin
        for (int l = 0; l < NL; l++) begin
          mem_q[l] <= ((l * NB + b) < (NUM - RESV)) ? TAG_W'(RESV + l * NB + b) : '0;
        end
      end else if (bank_we[b]) begin
        mem_q[bank_wline[b]] <= bank_wdata[b];
      end
    end

    assign cur_oh = use_next ? next_oh  : base_oh;
    assign nxt_oh = use_next ? next2_oh : next_oh;
    assign rd_oh  = win_dirty_q ? cur_oh : nxt_oh;
    ttg_onehot_mux #(.N(NL), .W(TAG_W)) u_rd (.sel(rd_oh), .data(mem_q), .out(bank_rd[b]));
  end

  for (genvar k = 0; k < NB; k++) begin : g_rot
    logic [NB-1:0] slot_sel;
    for (genvar b = 0; b < NB; b++) begin : g_sel
      assign slot_sel[b] = bb_oh[(b - k + NB) % NB];
    end
    ttg_onehot_mux #(.N(NB), .W(TAG_W)) u_rot (.sel(slot_sel), .data(bank_rd), .out(bank_rot[k]));
  end

  // ---- 16-entry sliding window with shift_raw-independent reclaim write bypass ----
  // Precompute write bypass for all 2*NB ring offsets m = 0..15 purely from head_q/tail_q FFs and bank_we/bank_wdata.
  // After late shift_raw -> shift_oh arrives, win_taken is a single 9:1 one-hot mux followed by the final 2:1 mux.
  logic [TAG_W-1:0] win16     [2*NB];
  logic [TAG_W-1:0] win16_byp [2*NB];
  logic [NB-1:0]    byp_hold;
  logic [BW-1:0]    b_hold    [NB];
  logic [N:0]       shift_oh;
  logic             win_take_sel;

  for (genvar k = 0; k < NB; k++) begin : g_win16
    assign win16[k]      = win_tag_q[k];
    assign win16[NB + k] = bank_rot[k];
  end
  for (genvar m = 0; m < 2*NB; m++) begin : g_win16_byp
    logic [SUMW-1:0] sum_m;
    logic [BW-1:0]   b_m;
    logic [LW-1:0]   line_m;
    logic            byp_m;
    assign sum_m        = SUMW'(base_bank) + SUMW'(m);
    assign b_m          = sum_m[BW-1:0];
    assign line_m       = sum_m[BW+1] ? next2_line : (sum_m[BW] ? next_line : base_line);
    assign byp_m        = bank_we[b_m] & (bank_wline[b_m] == line_m);
    assign win16_byp[m] = byp_m ? bank_wdata[b_m] : win16[m];
    if (m < NB) begin : g_hold_meta
      assign byp_hold[m] = byp_m;
      assign b_hold[m]   = b_m;
    end
  end

  for (genvar s = 0; s <= N; s++) begin : g_sh_oh
    assign shift_oh[s] = (shift_raw == SW'(s));
  end
  assign win_take_sel = ~win_dirty_q & shift_en;

  for (genvar k = 0; k < NB; k++) begin : g_win_d
    logic [TAG_W-1:0] cand [N+1];
    logic [TAG_W-1:0] win_taken, win_hold;
    for (genvar s = 0; s <= N; s++) begin : g_cand
      assign cand[s] = win16_byp[k + s];
    end
    ttg_onehot_mux #(.N(N + 1), .W(TAG_W)) u_shift (.sel(shift_oh), .data(cand), .out(win_taken));
    assign win_hold     = win_dirty_q ? (byp_hold[k] ? bank_wdata[b_hold[k]] : bank_rot[k]) : win16_byp[k];
    assign win_tag_d[k] = win_take_sel ? win_taken : win_hold;
  end

  // ---- pointers & pre-registered free_count / free_ge ----
  // Precompute 2*N-bit thermometer ge_hold[m] = (free_hold >= m) independently of shift_raw (free_hold <= NUM-RESV
  // never wraps modulo NUM); free_ge_taken[k] = ge_hold[k + shift_raw] selects straight off 1-hot shift_oh.
  // Wave 6 W6-C: similarly decouple late alloc_commit_total (from rob_bcast_interrupt) off the mod-NUM
  // commit-recovery path: precompute free_commit_base = ring_diff(tail_d, head_commit_q) and its thermometer
  // ge_commit_base[1..N+C] purely from FFs (for FP), then select free_ge_commit[k] via 1-hot alloc_commit_oh.
  ptr_t         rec_head, head_taken, free_after_pop, free_taken, free_hold;
  ptr_t         free_commit_base, free_commit_rec, free_ckpt_rec, free_ptrs_rec;
  logic [2*N:1] ge_hold;
  logic [N+C:0] ge_commit_base;
  logic [C:0]   alloc_commit_oh;
  logic [N:1]   free_ge_commit, free_ge_ckpt, free_ge_rec, free_ge_taken, free_ge_hold;

  for (genvar a = 0; a <= C; a++) begin : g_ac_oh
    assign alloc_commit_oh[a] = (alloc_commit_total == CW'(a));
  end

  always_comb begin
    head_commit_d  = ring_add(head_commit_q, ptr_t'(alloc_commit_total));
    tail_d         = ring_add(tail_q, ptr_t'(reclaim_total));
    rec_head       = flush ? head_commit_d : (ckpt_hit ? ptr_t'(ckpt_head) : head_commit_d);
    head_taken     = ring_add(head_q, ptr_t'(shift_raw));

    free_after_pop   = free_count_q - ptr_t'(shift_raw);
    free_taken       = free_after_pop + ptr_t'(reclaim_total);
    free_hold        = free_count_q   + ptr_t'(reclaim_total);
    free_ckpt_rec    = ring_diff(tail_d, ptr_t'(ckpt_head));
    free_commit_base = ring_diff(tail_d, head_commit_q);
    free_commit_rec  = ring_diff(free_commit_base, ptr_t'(alloc_commit_total));
    free_ptrs_rec    = (flush || !ckpt_hit) ? free_commit_rec : free_ckpt_rec;

    for (int m = 1; m <= 2*N; m++) begin
      ge_hold[m] = (free_hold >= ptr_t'(m));
    end
    ge_commit_base[0] = 1'b1;
    for (int m = 1; m <= N + C; m++) begin
      ge_commit_base[m] = (free_commit_base >= ptr_t'(m));
    end
    for (int k = 1; k <= N; k++) begin
      logic [C:0] term_k;
      for (int a = 0; a <= C; a++) begin
        term_k[a] = ge_commit_base[k + a] | ~ge_commit_base[a];
      end
      free_ge_commit[k] = |(alloc_commit_oh & term_k);
      free_ge_ckpt[k]   = (free_ckpt_rec >= ptr_t'(k));
      free_ge_rec[k]    = (flush || !ckpt_hit) ? free_ge_commit[k] : free_ge_ckpt[k];
      free_ge_hold[k]   = ge_hold[k];
      free_ge_taken[k]  = |(shift_oh & ge_hold[k +: N+1]);
    end

    // Final 2:1 muxes on shift_en (recovery flush/mispred overrides)
    head_d       = (flush || mispred) ? rec_head      : (shift_en ? head_taken    : head_q);
    free_count_d = (flush || mispred) ? free_ptrs_rec : (shift_en ? free_taken    : free_hold);
    free_ge_d    = (flush || mispred) ? free_ge_rec   : (shift_en ? free_ge_taken : free_ge_hold);
    win_dirty_d  = flush | mispred | walk_active;
  end

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      head_q        <= '0;
      head_commit_q <= '0;
      tail_q        <= ptr_t'(NUM - RESV);
      free_count_q  <= ptr_t'(NUM - RESV);
      free_ge_q     <= '1;
      win_dirty_q   <= 1'b0;
      for (int k = 0; k < NB; k++) begin
        win_tag_q[k] <= (k < (NUM - RESV)) ? TAG_W'(RESV + k) : '0;
      end
    end else begin
      head_q        <= head_d;
      head_commit_q <= head_commit_d;
      tail_q        <= tail_d;
      free_count_q  <= free_count_d;
      free_ge_q     <= free_ge_d;
      win_dirty_q   <= win_dirty_d;
      if (!(flush || mispred || walk_active)) begin
        for (int k = 0; k < NB; k++) begin
          win_tag_q[k] <= win_tag_d[k];
        end
      end
    end
  end

`ifndef SYNTHESIS
  // Equivalence assertions against direct combinational head_q / tail_q / bank_q views
  ptr_t             sva_free_ref;
  logic [TAG_W-1:0] sva_win_ref [NB];
  always_comb begin
    sva_free_ref = ring_diff(tail_q, head_q);
    for (int k = 0; k < NB; k++) begin
      /* verilator lint_off UNUSEDSIGNAL */  // waiver: MSB wrap bit is unused when indexing RING_W slots
      ptr_t p;
      /* verilator lint_on UNUSEDSIGNAL */
      p = ring_add(head_q, ptr_t'(k));
      sva_win_ref[k] = sva_flat[p[RING_W-1:0]];
    end
  end

  a_fl_freecnt_eq: assert property (@(posedge clk) disable iff (!rst_n)
    free_count_q == sva_free_ref)
    else $error("[REN_FL] free_count_q=%0d != ref=%0d (head=%0d tail=%0d)",
                free_count_q, sva_free_ref, head_q, tail_q);

  for (genvar k = 1; k <= N; k++) begin : g_sva_ge
    a_fl_ge_eq: assert property (@(posedge clk) disable iff (!rst_n)
      free_ge_q[k] == (sva_free_ref >= ptr_t'(k)))
      else $error("[REN_FL] free_ge_q[%0d]=%b != (ref=%0d >= %0d)", k, free_ge_q[k], sva_free_ref, k);
  end

  for (genvar k = 0; k < NB; k++) begin : g_sva_win
    a_fl_win_eq: assert property (@(posedge clk) disable iff (!rst_n)
      win_dirty_q || (win_tag_q[k] == sva_win_ref[k]))
      else $error("[REN_FL] win_tag_q[%0d]=%0d != bank_q ref=%0d (head=%0d)",
                  k, win_tag_q[k], sva_win_ref[k], head_q);
  end

  a_fl_dirty_no_shift: assert property (@(posedge clk) disable iff (!rst_n)
    (!win_dirty_q) || flush || mispred || walk_active || (!shift_en) || (shift_raw == '0))
    else $error("[REN_FL] non-zero shift_raw=%0d while win_dirty_q=1 and shift_en=1", shift_raw);

  a_fl_hold_nowrap: assert property (@(posedge clk) disable iff (!rst_n)
    WRAP_RING ? (((PW + 1)'(free_count_q) + (PW + 1)'(reclaim_total)) <= (PW + 1)'(RING_NUM))
              : (((PW + 1)'(free_count_q) + (PW + 1)'(reclaim_total)) <  (PW + 1)'(RING_NUM)))
    else $error("[REN_FL] free_hold wrap: free_count_q=%0d reclaim_total=%0d RING_NUM=%0d",
                free_count_q, reclaim_total, RING_NUM);

  a_fl_commit_rec_eq: assert property (@(posedge clk) disable iff (!rst_n)
    free_commit_rec == ring_diff(tail_d, head_commit_d))
    else $error("[REN_FL] free_commit_rec=%0d != ring_diff(tail_d=%0d, head_commit_d=%0d)=%0d",
                free_commit_rec, tail_d, head_commit_d, ring_diff(tail_d, head_commit_d));
`endif

endmodule

`default_nettype wire
