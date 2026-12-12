// Ref: back-end/Ren.cpp  class Ren  (free_list, free_head, free_head_commit, free_tail; F/D: the fp_* copies)
`default_nettype none

// 8-bank 1R1W circular free list of physical registers, one instance per register domain:
//   INT (defaults): NUM = PRF_NUM = 256 = 8 banks x 32 rows, ring positions wrap at 2^8 (power of two),
//                   ports ckpt_head / head / free_count are preg_t wide (PORT_W = PRF_IDX_WIDTH);
//   FP  (ren_fp):   NUM = FPRF_NUM = 96 = 8 banks x 12 rows, positions wrap mod 96, PORT_W = FP_PTR_W.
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
  parameter int NUM      = PRF_NUM,          // ring slots = registers of the domain
  parameter int RESV     = RAT_NUM,          // registers held by the architectural RAT at reset (not in the list)
  parameter int TAG_BASE = 0,                // first preg tag of the domain (FP: FP_TAG_BASE)
  parameter int PORT_W   = PRF_IDX_WIDTH     // width of the ring-position ports (>= log2(NUM))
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

  localparam int NB    = N;
  localparam int NL    = NUM / NB;
  localparam int PW    = $clog2(NUM);           // ring position = stored local tag width
  localparam int BW    = $clog2(NB);
  localparam int LW    = $clog2(NL);
  localparam int SUMW  = BW + 2;                // covers max base_bank(7) + shift_raw(8) + k(7) = 22
  localparam int HSUMW = BW + 1;                // covers max base_bank(7) + k(7) = 14
  localparam bit POW2  = (NUM == (1 << PW));    // the ring wraps for free at 2^PW
  typedef logic [PW-1:0] ptr_t;

  // ring position p + n (n < NUM): free wrap for a power of two, else mod NUM (ren_pkg::fp_ptr_add for the FP ring)
  function automatic ptr_t ring_add(input ptr_t p, input ptr_t n);
    logic [PW:0] sum;
    sum = {1'b0, p} + {1'b0, n};
    if (POW2) return sum[PW-1:0];
    return (sum >= (PW+1)'(NUM)) ? ptr_t'(sum - (PW+1)'(NUM)) : ptr_t'(sum);
  endfunction

  // circular distance (t - h) mod NUM
  function automatic ptr_t ring_diff(input ptr_t t, input ptr_t h);
    if (POW2) return t - h;
    return (t >= h) ? (t - h) : ptr_t'(t + ptr_t'(NUM) - h);
  endfunction

  ptr_t head_q, head_d, head_commit_q, head_commit_d, tail_q, tail_d;
  ptr_t free_count_q, free_count_d;
  logic [N:1] free_ge_q, free_ge_d;
  logic [PW-1:0] win_tag_q [NB];
  logic [PW-1:0] win_tag_d [NB];
  logic          win_dirty_q, win_dirty_d;

  assign head       = PORT_W'(head_q);
  assign free_count = PORT_W'(free_count_q);
  assign free_ge    = {free_ge_q, 1'b1};

  for (genvar k = 0; k < NB; k++) begin : g_win_out
    assign window[k] = preg_t'(TAG_BASE) + preg_t'(win_tag_q[k]);
  end

  // ---- write side: bank_wline[b] and rank offset r_of_b depend ONLY on tail_q FF (no mod-NUM adders!) ----
  logic [LW-1:0] tail_line, tail_next_line;
  logic [BW-1:0] tail_bank;
  logic [NB-1:0] bank_we;
  logic [LW-1:0] bank_wline [NB];
  logic [PW-1:0] bank_wdata [NB];
  logic [PW-1:0] local_reclaim [C];

  assign tail_line = tail_q[PW-1:BW];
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
    assign local_reclaim[k] = local_tag[PW-1:0];
  end

  // ---- read line decode (from head_q FF): reads head_q + 0..7 when win_dirty_q, else head_q + 8..15 ----
  logic [LW-1:0] base_line, next_line, next2_line;
  logic [BW-1:0] base_bank;
  logic [NL-1:0] base_oh, next_oh, next2_oh;
  logic [NB-1:0] bb_oh;
  logic [PW-1:0] bank_rd [NB];
  logic [PW-1:0] bank_rot [NB];

  assign base_line = head_q[PW-1:BW];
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
  logic [PW-1:0] sva_flat [NB * NL];
`endif

  for (genvar b = 0; b < NB; b++) begin : g_bank
    logic [PW-1:0] mem_q [NL];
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
    ttg_onehot_mux #(.N(C), .W(PW)) u_wdata (.sel(hit), .data(local_reclaim), .out(bank_wdata[b]));

    always_ff @(posedge clk) begin
      if (!rst_n) begin
        for (int l = 0; l < NL; l++) begin
          mem_q[l] <= ((l * NB + b) < (NUM - RESV)) ? PW'(RESV + l * NB + b) : '0;
        end
      end else if (bank_we[b]) begin
        mem_q[bank_wline[b]] <= bank_wdata[b];
      end
    end

    assign cur_oh = use_next ? next_oh  : base_oh;
    assign nxt_oh = use_next ? next2_oh : next_oh;
    assign rd_oh  = win_dirty_q ? cur_oh : nxt_oh;
    ttg_onehot_mux #(.N(NL), .W(PW)) u_rd (.sel(rd_oh), .data(mem_q), .out(bank_rd[b]));
  end

  for (genvar k = 0; k < NB; k++) begin : g_rot
    logic [NB-1:0] slot_sel;
    for (genvar b = 0; b < NB; b++) begin : g_sel
      assign slot_sel[b] = bb_oh[(b - k + NB) % NB];
    end
    ttg_onehot_mux #(.N(NB), .W(PW)) u_rot (.sel(slot_sel), .data(bank_rd), .out(bank_rot[k]));
  end

  // ---- 16-entry sliding window + post-shift write bypass: taken (shift_raw) vs hold/refill (shift=0) ----
  // bank_wline is pure FF (tail_q), so line comparisons are completely off the rob_commit_valid cone!
  // Late shift_en (dis_ready | walk_active) enters ONLY at the final 2:1 mux before win_tag_q.
  logic [PW-1:0] win16 [2*NB];
  logic [N:0]    shift_oh;
  logic          win_take_sel;

  for (genvar k = 0; k < NB; k++) begin : g_win16
    assign win16[k]      = win_tag_q[k];
    assign win16[NB + k] = bank_rot[k];
  end
  for (genvar s = 0; s <= N; s++) begin : g_sh_oh
    assign shift_oh[s] = (shift_raw == SW'(s));
  end
  assign win_take_sel = ~win_dirty_q & shift_en;

  for (genvar k = 0; k < NB; k++) begin : g_win_d
    logic [PW-1:0]    cand [N+1];
    logic [PW-1:0]    win_shift, win_taken, win_hold_pre, win_hold;
    logic [SUMW-1:0]  sum_t;
    logic [HSUMW-1:0] sum_h;
    logic [BW-1:0]    b_t, b_h;
    logic [LW-1:0]    line_t, line_h;
    logic             byp_t, byp_h;

    for (genvar s = 0; s <= N; s++) begin : g_cand
      assign cand[s] = win16[k + s];
    end
    ttg_onehot_mux #(.N(N + 1), .W(PW)) u_shift (.sel(shift_oh), .data(cand), .out(win_shift));

    // Taken candidate (shift_raw): post-shift reclaim write bypass at head_q + shift_raw + k
    assign sum_t     = SUMW'(base_bank) + SUMW'(shift_raw) + SUMW'(k);
    assign b_t       = sum_t[BW-1:0];
    assign line_t    = sum_t[BW+1] ? next2_line : (sum_t[BW] ? next_line : base_line);
    assign byp_t     = bank_we[b_t] & (bank_wline[b_t] == line_t);
    assign win_taken = byp_t ? bank_wdata[b_t] : win_shift;

    // Hold / dirty-refill candidate (shift=0): reclaim write bypass at head_q + k (b_h, line_h, bank_wline are FFs)
    assign win_hold_pre = win_dirty_q ? bank_rot[k] : win_tag_q[k];
    assign sum_h        = HSUMW'(base_bank) + HSUMW'(k);
    assign b_h          = sum_h[BW-1:0];
    assign line_h       = sum_h[BW] ? next_line : base_line;
    assign byp_h        = bank_we[b_h] & (bank_wline[b_h] == line_h);
    assign win_hold     = byp_h ? bank_wdata[b_h] : win_hold_pre;

    // Final 2:1 mux on late shift_en
    assign win_tag_d[k] = win_take_sel ? win_taken : win_hold;
  end

  // ---- pointers & pre-registered free_count / free_ge (reclaim_total & shift_en both pushed late) ----
  ptr_t       rec_head, head_taken, free_after_pop, free_taken, free_hold;
  ptr_t       free_commit_rec, free_ckpt_rec, free_ptrs_rec;
  logic [N:1] free_ge_rec, free_ge_taken, free_ge_hold;

  always_comb begin
    head_commit_d  = ring_add(head_commit_q, ptr_t'(alloc_commit_total));
    tail_d         = ring_add(tail_q, ptr_t'(reclaim_total));
    rec_head       = flush ? head_commit_d : (ckpt_hit ? ptr_t'(ckpt_head) : head_commit_d);
    head_taken     = ring_add(head_q, ptr_t'(shift_raw));

    // Push reclaim_total / alloc_commit_total late to minimize rob_commit_valid critical cone & pin load:
    //   - free_after_pop = free_count_q - shift_raw is independent of reclaim_total (mod 2^PW exact)
    //   - FP (reclaim_total == alloc_commit_total) constant-folds free_commit_rec to ring_diff(tail_q, head_commit_q)
    free_after_pop  = free_count_q - ptr_t'(shift_raw);
    free_taken      = free_after_pop + ptr_t'(reclaim_total);
    free_hold       = free_count_q   + ptr_t'(reclaim_total);
    free_ckpt_rec   = ring_diff(tail_d, ptr_t'(ckpt_head));
    if (POW2) begin
      free_commit_rec = (tail_d - head_commit_q) - ptr_t'(alloc_commit_total);
    end else begin
      free_commit_rec = (reclaim_total == alloc_commit_total) ? ring_diff(tail_q, head_commit_q)
                                                              : ring_diff(tail_d, head_commit_d);
    end
    free_ptrs_rec = (flush || !ckpt_hit) ? free_commit_rec : free_ckpt_rec;

    for (int k = 1; k <= N; k++) begin
      free_ge_rec[k]   = (free_ptrs_rec >= ptr_t'(k));
      free_ge_taken[k] = (free_taken    >= ptr_t'(k));
      free_ge_hold[k]  = (free_hold     >= ptr_t'(k));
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
        win_tag_q[k] <= (k < (NUM - RESV)) ? PW'(RESV + k) : '0;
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
  ptr_t          sva_free_ref;
  logic [PW-1:0] sva_win_ref [NB];
  always_comb begin
    sva_free_ref = ring_diff(tail_q, head_q);
    for (int k = 0; k < NB; k++) begin
      ptr_t p;
      p = ring_add(head_q, ptr_t'(k));
      sva_win_ref[k] = sva_flat[p];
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
`endif

endmodule

`default_nettype wire
