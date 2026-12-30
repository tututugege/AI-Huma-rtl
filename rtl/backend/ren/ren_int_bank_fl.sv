// Ref: back-end/Ren.cpp  class Ren (v4a_2p2_lsu2: 4-bank balanced INT free list, RenBankFl<64> xb[4])
`default_nettype none

// 4-bank circular INT free list (4 x 64 entries = 256 INT pregs, bank b = preg[1:0]):
//   - Each bank stores only the 6-bit upper tag preg[7:2] in 8 sub-banks x 8 lines (1R1W, 7-bit wrap pointers).
//   - Pre-registers 4 x 8 head windows win_tag_q[b][0..7] and 7-bit free_count_q[b] (0..64) so S2 allocation
//     starts directly from FFs (0-cycle window & count availability, matching ren_free_list timing architecture).
//   - Late dis_ready (shift_en = walk_active | dis_ready) is factored to the final 2:1 mux before win_tag_q,
//     head_q, and free_count_q.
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
  input  logic [SW-1:0]    shift_raw          [NBANK], // candidate pop count per bank (0..N, indep. of dis_ready)
  input  logic             shift_en,                   // late commit enable (walk_active | dis_ready)
  input  logic             walk_active,                // forward walk active (window refilled next non-walk cycle)
  input  logic [C-1:0]     reclaim,                    // pipelined INT free_q
  input  preg_t            reclaim_preg       [C],     // pipelined INT reclaim_preg_q
  input  logic [CW-1:0]    alloc_commit_b     [NBANK], // retiring INT allocations per bank (head_commit advance)
  input  logic             flush,
  input  logic             mispred,
  input  logic             ckpt_hit,
  input  logic [PW-1:0]    ckpt_head          [NBANK], // sparse checkpoint per-bank heads
  output preg_t            window             [NBANK][N],
  output logic [PW-1:0]    free_count_b       [NBANK],
  output logic [PW-1:0]    head_b             [NBANK]
);

  localparam int BANK_W      = $clog2(NBANK);
  localparam int SUB_NB      = N;
  localparam int NL          = NP_B / SUB_NB;
  localparam int TAG_W       = $clog2(NP_B);           // 6-bit upper tag preg[7:2]
`ifndef SYNTHESIS
  localparam int RING_W      = $clog2(NP_B);           // 6-bit ring index (0..63), SVA only
`endif
  localparam int BW          = $clog2(SUB_NB);         // 3-bit sub-bank index
  localparam int LW          = $clog2(NL);             // 3-bit line index
  localparam int SUMW        = BW + 2;                 // 5 bits (max 7 + 15 = 22)
  localparam int RESV_B      = RESV / NBANK;           // 8 reserved tags per bank (p0..p31)
  localparam int INIT_FREE_B = NP_B - RESV_B;          // 56 initially free tags per bank

`ifndef SYNTHESIS
  if ((NBANK & (NBANK - 1)) != 0 || (NP_B & (NP_B - 1)) != 0 ||
      (SUB_NB & (SUB_NB - 1)) != 0 || (NL & (NL - 1)) != 0 ||
      (NUM != NBANK * NP_B) || (NP_B != SUB_NB * NL) || ((RESV % NBANK) != 0) ||
      (FP_TAG_BASE != NUM) || (PRF_IDX_WIDTH != ($clog2(NUM) + 1))) begin : g_cfg_chk
    $error("ren_int_bank_fl: requires power-of-2 ring params and FP_TAG_BASE == PRF_NUM");
  end
`endif

  typedef logic [PW-1:0] ptr_t;

  logic win_dirty_q, win_dirty_d;
  assign win_dirty_d = flush | mispred | walk_active;
  always_ff @(posedge clk) begin
    if (!rst_n) win_dirty_q <= 1'b0;
    else        win_dirty_q <= win_dirty_d;
  end

  logic [TAG_W-1:0] local_recl_hi [C];
  for (genvar k = 0; k < C; k++) begin : g_lhi
    assign local_recl_hi[k] = reclaim_preg[k][BANK_W +: TAG_W];
  end

  for (genvar b = 0; b < NBANK; b++) begin : g_bank
    ptr_t             head_q, head_d, head_commit_q, head_commit_d, tail_q, tail_d;
    ptr_t             free_count_q, free_count_d;
    logic [TAG_W-1:0] win_tag_q [SUB_NB];
    logic [TAG_W-1:0] win_tag_d [SUB_NB];

    assign head_b[b]       = head_q;
    assign free_count_b[b] = free_count_q;
    for (genvar k = 0; k < SUB_NB; k++) begin : g_wout
      assign window[b][k] = preg_t'({win_tag_q[k], BANK_W'(b)});
    end

    // ---- per-bank reclaim filter & rank ----
    logic [C-1:0]  b_recl;
    logic [CW-1:0] b_recl_rank [C];
    logic [CW-1:0] b_recl_total;
    for (genvar k = 0; k < C; k++) begin : g_brecl
      assign b_recl[k] = reclaim[k] && (reclaim_preg[k][BANK_W-1:0] == BANK_W'(b));
    end
    ren_rank u_brank (.sel(b_recl), .rank(b_recl_rank), .total(b_recl_total));

    // ---- 8 sub-banks x 8 lines storage ----
    logic [LW-1:0]    tail_line, tail_next_line;
    logic [BW-1:0]    tail_sub;
    logic [SUB_NB-1:0] sub_we;
    logic [LW-1:0]    sub_wline [SUB_NB];
    logic [TAG_W-1:0] sub_wdata [SUB_NB];

    assign tail_line      = tail_q[BW +: LW];
    assign tail_sub       = tail_q[BW-1:0];
    assign tail_next_line = tail_line + LW'(1);

    logic [LW-1:0]    base_line, next_line, next2_line;
    logic [BW-1:0]    base_sub;
    logic [NL-1:0]    base_oh, next_oh, next2_oh;
    logic [SUB_NB-1:0] bs_oh;
    logic [TAG_W-1:0] sub_rd [SUB_NB];
    logic [TAG_W-1:0] sub_rot [SUB_NB];

    assign base_line  = head_q[BW +: LW];
    assign next_line  = base_line + LW'(1);
    assign next2_line = base_line + LW'(2);
    assign base_sub   = head_q[BW-1:0];

    for (genvar l = 0; l < NL; l++) begin : g_ldec
      assign base_oh[l]  = (base_line == LW'(l));
      assign next_oh[l]  = base_oh[(l + NL - 1) % NL];
      assign next2_oh[l] = base_oh[(l + NL - 2) % NL];
    end
    for (genvar s = 0; s < SUB_NB; s++) begin : g_sdec
      assign bs_oh[s] = (base_sub == BW'(s));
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
      logic          use_next;
      logic [NL-1:0] cur_oh, nxt_oh, rd_oh;

      assign r_of_s = BW'(s) - tail_sub;
      if (s == SUB_NB - 1) begin : g_slast
        assign sub_wline[s] = tail_line;
        assign use_next     = 1'b0;
      end else begin : g_soth
        assign sub_wline[s] = (BW'(s) < tail_sub) ? tail_next_line : tail_line;
        assign use_next     = (BW'(s) < base_sub);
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

      assign cur_oh = use_next ? next_oh  : base_oh;
      assign nxt_oh = use_next ? next2_oh : next_oh;
      assign rd_oh  = win_dirty_q ? cur_oh : nxt_oh;
      ttg_onehot_mux #(.N(NL), .W(TAG_W)) u_rd (.sel(rd_oh), .data(mem_q), .out(sub_rd[s]));
    end

    for (genvar k = 0; k < SUB_NB; k++) begin : g_rot
      logic [SUB_NB-1:0] slot_sel;
      for (genvar s = 0; s < SUB_NB; s++) begin : g_sel
        assign slot_sel[s] = bs_oh[(s - k + SUB_NB) % SUB_NB];
      end
      ttg_onehot_mux #(.N(SUB_NB), .W(TAG_W)) u_rot (.sel(slot_sel), .data(sub_rd), .out(sub_rot[k]));
    end

    // ---- 16-entry sliding window with shift_raw-independent reclaim write bypass ----
    logic [TAG_W-1:0]  win16     [2*SUB_NB];
    logic [TAG_W-1:0]  win16_byp [2*SUB_NB];
    logic [SUB_NB-1:0] byp_hold;
    logic [BW-1:0]     s_hold    [SUB_NB];
    logic [N:0]        shift_oh;
    logic              win_take_sel;

    for (genvar k = 0; k < SUB_NB; k++) begin : g_w16
      assign win16[k]          = win_tag_q[k];
      assign win16[SUB_NB + k] = sub_rot[k];
    end
    for (genvar m = 0; m < 2*SUB_NB; m++) begin : g_w16_byp
      logic [SUMW-1:0] sum_m;
      logic [BW-1:0]   s_m;
      logic [LW-1:0]   line_m;
      logic            byp_m;
      assign sum_m        = SUMW'(base_sub) + SUMW'(m);
      assign s_m          = sum_m[BW-1:0];
      assign line_m       = sum_m[BW+1] ? next2_line : (sum_m[BW] ? next_line : base_line);
      assign byp_m        = sub_we[s_m] & (sub_wline[s_m] == line_m);
      assign win16_byp[m] = byp_m ? sub_wdata[s_m] : win16[m];
      if (m < SUB_NB) begin : g_hmeta
        assign byp_hold[m] = byp_m;
        assign s_hold[m]   = s_m;
      end
    end

    for (genvar s = 0; s <= N; s++) begin : g_sh_oh
      assign shift_oh[s] = (shift_raw[b] == SW'(s));
    end
    assign win_take_sel = ~win_dirty_q & shift_en;

    for (genvar k = 0; k < SUB_NB; k++) begin : g_wd
      logic [TAG_W-1:0] cand [N+1];
      logic [TAG_W-1:0] win_taken, win_hold;
      for (genvar s = 0; s <= N; s++) begin : g_c
        assign cand[s] = win16_byp[k + s];
      end
      ttg_onehot_mux #(.N(N + 1), .W(TAG_W)) u_shift (.sel(shift_oh), .data(cand), .out(win_taken));
      assign win_hold     = win_dirty_q ? (byp_hold[k] ? sub_wdata[s_hold[k]] : sub_rot[k]) : win16_byp[k];
      assign win_tag_d[k] = win_take_sel ? win_taken : win_hold;
    end

    // ---- pointers & pre-registered free_count_q ----
    ptr_t rec_head, head_taken, free_taken, free_hold, free_rec;
    always_comb begin
      head_commit_d = head_commit_q + ptr_t'(alloc_commit_b[b]);
      tail_d        = tail_q + ptr_t'(b_recl_total);
      rec_head      = (flush || !ckpt_hit) ? head_commit_d : ckpt_head[b];
      head_taken    = head_q + ptr_t'(shift_raw[b]);
      free_taken    = free_count_q - ptr_t'(shift_raw[b]) + ptr_t'(b_recl_total);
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
        for (int k = 0; k < SUB_NB; k++) begin
          win_tag_q[k] <= TAG_W'(RESV_B + k);
        end
      end else begin
        head_q        <= head_d;
        head_commit_q <= head_commit_d;
        tail_q        <= tail_d;
        free_count_q  <= free_count_d;
        if (!(flush || mispred || walk_active)) begin
          for (int k = 0; k < SUB_NB; k++) begin
            win_tag_q[k] <= win_tag_d[k];
          end
        end
      end
    end

`ifndef SYNTHESIS
    ptr_t             sva_free_ref;
    logic [TAG_W-1:0] sva_win_ref [SUB_NB];
    always_comb begin
      sva_free_ref = tail_q - head_q;
      for (int k = 0; k < SUB_NB; k++) begin
        logic [RING_W-1:0] idx_k;
        idx_k          = head_q[RING_W-1:0] + RING_W'(k);
        sva_win_ref[k] = sva_flat[idx_k];
      end
    end
    a_bfl_freecnt_eq: assert property (@(posedge clk) disable iff (!rst_n)
      (free_count_q == sva_free_ref) && (free_count_q <= ptr_t'(NP_B)))
      else $error("[REN_BFL] bank %0d free_count_q=%0d != ref=%0d (head=%0d tail=%0d)",
                  b, free_count_q, sva_free_ref, head_q, tail_q);
    for (genvar k = 0; k < SUB_NB; k++) begin : g_sva_win
      a_bfl_win_eq: assert property (@(posedge clk) disable iff (!rst_n)
        win_dirty_q || (win_tag_q[k] == sva_win_ref[k]))
        else $error("[REN_BFL] bank %0d win_tag_q[%0d]=%0d != ref=%0d (head=%0d)",
                    b, k, win_tag_q[k], sva_win_ref[k], head_q);
    end
    a_bfl_dirty_noshift: assert property (@(posedge clk) disable iff (!rst_n)
      (!win_dirty_q) || flush || mispred || walk_active || (!shift_en) || (shift_raw[b] == '0))
      else $error("[REN_BFL] bank %0d non-zero shift_raw=%0d while win_dirty_q=1", b, shift_raw[b]);
`endif
  end

endmodule

`default_nettype wire
