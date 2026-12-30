// Ref: back-end/Ren.cpp  class Ren (INT_WB_REN_BAL=11: 4-bank INT free list -> single 8-entry pre-interleaved window)
`default_nettype none

// 4-bank circular INT free list (4 x 64 entries = 256 INT pregs, bank b = preg[1:0]) feeding a single
// 8-entry pre-interleaved window window[0..7] = [B(r), B(r+1), B(r+2), B(r+3), B(r)', B(r+1)', B(r+2)', B(r+3)']:
//   - Rename S2 uses standard 5-level ren_alloc_sel directly on window[0..7] & free_ge[0..8] (zero ren_bank_alloc_sel).
//   - Each bank pops at most 2 entries/cycle (0/1/2) on normal fire -> 2-entry win_tag_q[b][0..1] & 3:1 shift mux
//     (75% smaller window storage & muxing vs 8-entry 9:1 per-bank window).
//   - Strictly FIFO per bank -> circular head / head_commit / ckpt_head recovery is 100% exact with zero leakage.
//   - Late dis_ready (shift_en = walk_active | dis_ready) is factored to the final 2:1 mux before all state FFs.
module ren_int_bank_fl
  import ttg_cfg_pkg::*;
  import ren_pkg::*;
#(
  parameter int N     = DECODE_WIDTH,
  parameter int C     = COMMIT_WIDTH,
  parameter int NBANK = PRF_BANK_NUM,
  parameter int NUM   = PRF_NUM,
  parameter int RESV  = RAT_NUM,
  parameter int CW    = $clog2(C + 1),
  parameter int SW    = $clog2(N + 1),
  parameter int NP_B  = NUM / NBANK,
  parameter int PW    = $clog2(NP_B) + 1
) (
  input  logic             clk,
  input  logic             rst_n,
  input  logic [SW-1:0]    total_shift_raw,             // candidate total INT pop count (0..N, indep. of dis_ready)
  input  logic [SW-1:0]    walk_b_cnt         [NBANK],  // per-bank walk pop counts (0..N, used only on walk_active)
  input  logic             csr_rr_flip,                 // rank-0 CSR/DIV hit B2/B3 -> align rr_q[1]=0 when no pop
  input  logic             shift_en,                    // late commit enable (walk_active | dis_ready)
  input  logic             walk_active,                 // forward walk active (window refilled next non-walk cycle)
  input  logic [C-1:0]     reclaim,                     // pipelined INT free_q
  input  preg_t            reclaim_preg       [C],      // pipelined INT reclaim_preg_q
  input  logic [CW-1:0]    alloc_commit_b     [NBANK],  // retiring INT allocations per bank (head_commit advance)
  input  logic             flush,
  input  logic             mispred,
  input  logic             ckpt_hit,
  input  logic [PW-1:0]    ckpt_head          [NBANK],  // sparse checkpoint per-bank heads
  output preg_t            window             [N],      // pre-interleaved 8-entry window for ren_alloc_sel
  output logic [N:0]       free_ge,                     // monotonic prefix availability for window[0..7]
  output logic [PW-1:0]    head_b             [NBANK],
  output logic [1:0]       rr_out,                      // current global round-robin bank pointer
  output preg_t            free_count_tot               // total INT free count (for sva_ren)
);

  localparam int BANK_W      = $clog2(NBANK);
  localparam int SUB_NB      = C;                       // 8 sub-banks for 8-wide commit reclaim
  localparam int NL          = NP_B / SUB_NB;           // 8 lines per sub-bank
  localparam int TAG_W       = $clog2(NP_B);            // 6-bit upper tag preg[7:2]
  localparam int RING_W      = $clog2(NP_B);            // 6-bit ring index (0..63)
  localparam int BW          = $clog2(SUB_NB);          // 3-bit sub-bank index
  localparam int LW          = $clog2(NL);              // 3-bit line index
  localparam int RESV_B      = RESV / NBANK;            // 8 reserved tags per bank (p0..p31)
  localparam int INIT_FREE_B = NP_B - RESV_B;           // 56 initially free tags per bank

  typedef logic [PW-1:0] ptr_t;

`ifndef SYNTHESIS
  // Mathematical deadlock-freedom guard: each bank (64) strictly exceeds max architectural GPRs (31)
  a_bfl_cfg_nodeadlock: assert property (@(posedge clk) disable iff (!rst_n) (NP_B > RESV));
`endif

  // Per-bank pop count (0, 1, or 2) from total_shift_raw (0..8) starting at rr_q
  function automatic logic [1:0] bank_pops(input logic [SW-1:0] k, input logic [1:0] rr, input logic [1:0] b);
    logic [1:0] dist_b;
    dist_b = b - rr;
    return {1'b0, (k > SW'({2'b0, dist_b}))} + {1'b0, (k > SW'({1'b0, 1'b1, dist_b}))};
  endfunction

  logic       win_dirty_q, win_dirty_d;
  logic [1:0] rr_q, rr_d;
  assign win_dirty_d = flush | mispred | walk_active;
  assign rr_out      = rr_q;

  always_comb begin
    logic [1:0] rr_cand;
    if (shift_en && (total_shift_raw != '0))
      rr_cand = rr_q + total_shift_raw[1:0];
    else if (csr_rr_flip && rr_q[1])
      rr_cand = {1'b0, rr_q[0]};
    else
      rr_cand = rr_q;
    rr_d = (!flush && !mispred && !walk_active) ? rr_cand : rr_q;
  end

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      win_dirty_q <= 1'b0;
      rr_q        <= 2'd0;
    end else begin
      win_dirty_q <= win_dirty_d;
      rr_q        <= rr_d;
    end
  end

  logic [TAG_W-1:0] local_recl_hi [C];
  for (genvar k = 0; k < C; k++) begin : g_lhi
    assign local_recl_hi[k] = reclaim_preg[k][BANK_W +: TAG_W];
  end

  preg_t            b_win2     [NBANK][2];
  logic [NBANK-1:0] b_ge1_q, b_ge2_q;
  ptr_t             b_fc       [NBANK];

  for (genvar b = 0; b < NBANK; b++) begin : g_bank
    ptr_t             head_q, head_d, head_commit_q, head_commit_d, tail_q, tail_d;
    ptr_t             free_count_q, free_count_d;
    logic [TAG_W-1:0] win_tag_q [2];
    logic [TAG_W-1:0] win_tag_d [2];

    assign head_b[b]    = head_q;
    assign b_fc[b]      = free_count_q;
    assign b_win2[b][0] = preg_t'({win_tag_q[0], BANK_W'(b)});
    assign b_win2[b][1] = preg_t'({win_tag_q[1], BANK_W'(b)});

    // ---- per-bank reclaim filter & rank ----
    logic [C-1:0]  b_recl;
    logic [CW-1:0] b_recl_rank [C];
    logic [CW-1:0] b_recl_total;
    for (genvar k = 0; k < C; k++) begin : g_brecl
      assign b_recl[k] = reclaim[k] && (reclaim_preg[k][BANK_W-1:0] == BANK_W'(b));
    end
    ren_rank u_brank (.sel(b_recl), .rank(b_recl_rank), .total(b_recl_total));

    // ---- 8 sub-banks x 8 lines storage (2-entry ahead read: head_q + 2..3 normal, head_q + 0..1 dirty) ----
    logic [LW-1:0]     tail_line, tail_next_line;
    logic [BW-1:0]     tail_sub;
    logic [SUB_NB-1:0] sub_we;
    logic [LW-1:0]     sub_wline [SUB_NB];
    logic [TAG_W-1:0]  sub_wdata [SUB_NB];

    assign tail_line      = tail_q[BW +: LW];
    assign tail_sub       = tail_q[BW-1:0];
    assign tail_next_line = tail_line + LW'(1);

    logic [RING_W-1:0] rd_ptr;
    logic [LW-1:0]     rd_base_line;
    logic [BW-1:0]     rd_base_sub;
    logic [NL-1:0]     rd_base_oh, rd_next_oh;
    logic [SUB_NB-1:0] rd_bs_oh;
    logic [TAG_W-1:0]  sub_rd  [SUB_NB];
    logic [TAG_W-1:0]  sub_rot [2];

    assign rd_ptr       = win_dirty_q ? head_q[RING_W-1:0] : (head_q[RING_W-1:0] + RING_W'(2));
    assign rd_base_line = rd_ptr[BW +: LW];
    assign rd_base_sub  = rd_ptr[BW-1:0];

    for (genvar l = 0; l < NL; l++) begin : g_ldec
      assign rd_base_oh[l] = (rd_base_line == LW'(l));
      assign rd_next_oh[l] = rd_base_oh[(l + NL - 1) % NL];
    end
    for (genvar s = 0; s < SUB_NB; s++) begin : g_sdec
      assign rd_bs_oh[s] = (rd_base_sub == BW'(s));
    end

`ifndef SYNTHESIS
    logic [TAG_W-1:0] sva_flat [NP_B];
`endif

    for (genvar s = 0; s < SUB_NB; s++) begin : g_sub
      logic [TAG_W-1:0] mem_q [NL];
`ifndef SYNTHESIS
      for (genvar sl = 0; sl < NL; sl++) begin : g_sf
        assign sva_flat[sl * SUB_NB + s] = mem_q[sl];
      end
`endif
      logic [BW-1:0] r_of_s;
      logic [C-1:0]  hit;
      logic          rd_use_next;
      logic [NL-1:0] rd_oh;

      assign r_of_s = BW'(s) - tail_sub;
      if (s == SUB_NB - 1) begin : g_slast
        assign sub_wline[s] = tail_line;
        assign rd_use_next  = 1'b0;
      end else begin : g_soth
        assign sub_wline[s] = (BW'(s) < tail_sub) ? tail_next_line : tail_line;
        assign rd_use_next  = (BW'(s) < rd_base_sub);
      end
      for (genvar k = 0; k < C; k++) begin : g_hit
        assign hit[k] = b_recl[k] && (b_recl_rank[k] == CW'(r_of_s));
      end
      assign sub_we[s] = |hit;
      ttg_onehot_mux #(.N(C), .W(TAG_W)) u_wdata (.sel(hit), .data(local_recl_hi), .out(sub_wdata[s]));

      always_ff @(posedge clk) begin
        if (!rst_n) begin
          for (int l = 0; l < NL; l++) begin
            mem_q[l] <= ((l * SUB_NB + s) < INIT_FREE_B) ? TAG_W'(RESV_B + l * SUB_NB + s) : '0;
          end
        end else if (sub_we[s]) begin
          mem_q[sub_wline[s]] <= sub_wdata[s];
        end
      end

      assign rd_oh = rd_use_next ? rd_next_oh : rd_base_oh;
      ttg_onehot_mux #(.N(NL), .W(TAG_W)) u_rd (.sel(rd_oh), .data(mem_q), .out(sub_rd[s]));
    end

    for (genvar k = 0; k < 2; k++) begin : g_rot
      logic [SUB_NB-1:0] slot_sel;
      for (genvar s = 0; s < SUB_NB; s++) begin : g_sel
        assign slot_sel[s] = rd_bs_oh[(s - k + SUB_NB) % SUB_NB];
      end
      ttg_onehot_mux #(.N(SUB_NB), .W(TAG_W)) u_rot (.sel(slot_sel), .data(sub_rd), .out(sub_rot[k]));
    end

    // ---- 4-entry sliding window with shift-independent reclaim bypass & 3:1 shift mux (0/1/2 pops) ----
    logic [TAG_W-1:0] win4 [4], win4_byp [4];
    logic [1:0]       byp_hold;
    logic [BW-1:0]    s_hold [2];
    logic [1:0]       norm_pop_b;
    logic [2:0]       pop_oh;
    logic [SW-1:0]    shift_raw_b;
    logic             win_take_sel;

    assign norm_pop_b  = bank_pops(total_shift_raw, rr_q, 2'(b));
    assign shift_raw_b = walk_active ? walk_b_cnt[b] : SW'(norm_pop_b);
    assign pop_oh[0]   = (norm_pop_b == 2'd0);
    assign pop_oh[1]   = (norm_pop_b == 2'd1);
    assign pop_oh[2]   = (norm_pop_b == 2'd2);

    assign win4[0] = win_tag_q[0];
    assign win4[1] = win_tag_q[1];
    assign win4[2] = sub_rot[0];
    assign win4[3] = sub_rot[1];

    for (genvar m = 0; m < 4; m++) begin : g_w4_byp
      logic [RING_W-1:0] idx_m;
      logic [BW-1:0]     s_m;
      logic [LW-1:0]     line_m;
      logic              byp_m;
      assign idx_m       = head_q[RING_W-1:0] + RING_W'(m);
      assign s_m         = idx_m[BW-1:0];
      assign line_m      = idx_m[BW +: LW];
      assign byp_m       = sub_we[s_m] & (sub_wline[s_m] == line_m);
      assign win4_byp[m] = byp_m ? sub_wdata[s_m] : win4[m];
      if (m < 2) begin : g_hmeta
        assign byp_hold[m] = byp_m;
        assign s_hold[m]   = s_m;
      end
    end

    assign win_take_sel = ~win_dirty_q & shift_en;
    for (genvar k = 0; k < 2; k++) begin : g_wd
      logic [TAG_W-1:0] cand [3];
      logic [TAG_W-1:0] win_taken, win_hold;
      for (genvar s = 0; s < 3; s++) begin : g_c
        assign cand[s] = win4_byp[k + s];
      end
      ttg_onehot_mux #(.N(3), .W(TAG_W)) u_shift (.sel(pop_oh), .data(cand), .out(win_taken));
      assign win_hold     = win_dirty_q ? (byp_hold[k] ? sub_wdata[s_hold[k]] : sub_rot[k]) : win4_byp[k];
      assign win_tag_d[k] = win_take_sel ? win_taken : win_hold;
    end

    // ---- pointers & pre-registered free_count_q / b_ge1_q / b_ge2_q ----
    ptr_t rec_head, head_taken, free_taken, free_hold, free_rec;
    always_comb begin
      head_commit_d = head_commit_q + ptr_t'(alloc_commit_b[b]);
      tail_d        = tail_q + ptr_t'(b_recl_total);
      rec_head      = (flush || !ckpt_hit) ? head_commit_d : ckpt_head[b];
      head_taken    = head_q + ptr_t'(shift_raw_b);
      free_taken    = free_count_q - ptr_t'(shift_raw_b) + ptr_t'(b_recl_total);
      free_hold     = free_count_q + ptr_t'(b_recl_total);
      free_rec      = tail_d - rec_head;
      head_d        = (flush || mispred) ? rec_head : (shift_en ? head_taken : head_q);
      free_count_d  = (flush || mispred) ? free_rec : (shift_en ? free_taken : free_hold);
    end

    always_ff @(posedge clk) begin
      if (!rst_n) begin
        head_q        <= '0;
        head_commit_q <= '0;
        tail_q        <= ptr_t'(INIT_FREE_B);
        free_count_q  <= ptr_t'(INIT_FREE_B);
        b_ge1_q[b]    <= 1'b1;
        b_ge2_q[b]    <= 1'b1;
        win_tag_q[0]  <= TAG_W'(RESV_B + 0);
        win_tag_q[1]  <= TAG_W'(RESV_B + 1);
      end else begin
        head_q        <= head_d;
        head_commit_q <= head_commit_d;
        tail_q        <= tail_d;
        free_count_q  <= free_count_d;
        b_ge1_q[b]    <= (free_count_d >= ptr_t'(1));
        b_ge2_q[b]    <= (free_count_d >= ptr_t'(2));
        if (!(flush || mispred || walk_active)) begin
          win_tag_q[0] <= win_tag_d[0];
          win_tag_q[1] <= win_tag_d[1];
        end
      end
    end

`ifndef SYNTHESIS
    ptr_t             sva_free_ref;
    logic [TAG_W-1:0] sva_win_ref [2];
    always_comb begin
      sva_free_ref = tail_q - head_q;
      for (int k = 0; k < 2; k++) begin
        logic [RING_W-1:0] idx_k;
        idx_k          = head_q[RING_W-1:0] + RING_W'(k);
        sva_win_ref[k] = sva_flat[idx_k];
      end
    end
    a_bfl_freecnt_eq: assert property (@(posedge clk) disable iff (!rst_n)
      (free_count_q == sva_free_ref) && (free_count_q <= ptr_t'(NP_B)))
      else $error("[REN_BFL] bank %0d free_count_q=%0d != ref=%0d (head=%0d tail=%0d)",
                  b, free_count_q, sva_free_ref, head_q, tail_q);
    for (genvar k = 0; k < 2; k++) begin : g_sva_win
      a_bfl_win_eq: assert property (@(posedge clk) disable iff (!rst_n)
        win_dirty_q || (win_tag_q[k] == sva_win_ref[k]))
        else $error("[REN_BFL] bank %0d win_tag_q[%0d]=%0d != ref=%0d (head=%0d)",
                    b, k, win_tag_q[k], sva_win_ref[k], head_q);
    end
    a_bfl_dirty_noshift: assert property (@(posedge clk) disable iff (!rst_n)
      (!win_dirty_q) || flush || mispred || walk_active || (!shift_en) || (shift_raw_b == '0))
      else $error("[REN_BFL] bank %0d non-zero shift_raw=%0d while win_dirty_q=1", b, shift_raw_b);
`endif
  end

  // ---- Assemble 8-entry pre-interleaved window[0..7] & monotonic free_ge[0..8] from pure FFs ----
  logic [N-1:0] slot_ok;
  for (genvar m = 0; m < N; m++) begin : g_prelist
    logic [1:0] mb;
    assign mb         = rr_q + 2'(m);
    assign window[m]  = b_win2[mb][m >> 2];
    assign slot_ok[m] = (m < 4) ? b_ge1_q[mb] : b_ge2_q[mb];
  end
  assign free_ge[0] = 1'b1;
  for (genvar k = 1; k <= N; k++) begin : g_fge
    assign free_ge[k] = &slot_ok[k-1:0];
  end

  assign free_count_tot = preg_t'(b_fc[0]) + preg_t'(b_fc[1]) +
                          preg_t'(b_fc[2]) + preg_t'(b_fc[3]);

endmodule

`default_nettype wire
