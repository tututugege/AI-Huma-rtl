// Ref: back-end/InstructionBuffer.cpp  class InstructionBuffer; PreIduQueue::comb_begin (issue group), comb_fire
`default_nettype none

// Instruction ring buffer: a fetch group is written compacted at the tail, Idu reads the oldest DECODE_WIDTH slots.
// Wave 7.5 W7.5-C (0-cycle):
//   - Pre-registered is_empty_q (1 FF), buf_valid_q[8] (8 FFs), head_rot_oh_q[8] (8 FFs), head_line_oh_q[8] (8 FFs):
//     replaces 8x 64:1 muxes on buf_entry[0..7] (incl. ftq_idx) with flat 8-bank x 8-line 8:1 one-hot read + 8:1 rotate
//     (Wall 1 launch: head_tag_q -> ftq_idx drops ~360 ps, while keeping idu_fire[7] fanout minimal at <=23 loads!).
//   - Direct 1-gate contiguous-prefix pop select on idu_fire[7:0] (verified by SVA) + mod-8 invariance on pop==8
//     (head_tag[6:3] and head_line_oh share 1-bit line_adv; head_tag[2:0] and head_rot_oh wrap mod 8; unified sync
//     !rst_n || clear prevents DC from folding rst_n into late idu_fire[7] — Wall 1 return).
//   - Zero-adder tail push compaction: dist_j = j - tail_w (pure FF) replaces 16x 6-bit adders on push_rank[i].
//   - Monotone XOR-free threshold trees (lo_ge/hi_ge/inc_ge/push_ge) drive both empty-bypass merge and next-cycle
//     buf_valid/is_empty push-forwarding without waiting for binary popcount / tail_tag_d adder.
module ibuf import ttg_cfg_pkg::*; import ftq_ibuf_pkg::*; (
  input  logic                           clk,
  input  logic                           rst_n,
  input  logic                           clear,
  input  logic [DECODE_WIDTH-1:0]        idu_fire,
  input  logic [LANE_CNT_W-1:0]          push_cnt,
  input  logic                           ready_empty,   // ready when count == 0 (pure FF, decoupled from incoming)
  input  logic [BACKEND_FETCH_WIDTH-1:0] front_valid,
  input  logic [FTQ_IDX_WIDTH-1:0]       front_ftq_idx,
  input  logic [BACKEND_FETCH_WIDTH-1:0] push_en,
  input  logic [LANE_CNT_W-1:0]          push_rank [BACKEND_FETCH_WIDTH],
  input  ib_entry_t                      push_entry [BACKEND_FETCH_WIDTH],
  output logic [IB_COUNT_W-1:0]          count,
  output logic [DECODE_WIDTH-1:0]        issue_valid,
  output ib_entry_t                      issue_entry [DECODE_WIDTH]
);

  localparam int NB = DECODE_WIDTH;                 // 8 banks
  localparam int NL = IDU_INST_BUFFER_SIZE / NB;    // 8 lines per bank

  typedef struct packed {
    logic [31:0]                 inst;
    logic                        page_fault_inst;
    logic                        pf_inst_hi;
    logic [FTQ_OFFSET_WIDTH-1:0] ftq_offset;
    logic                        ftq_is_last;
  } bp_pay_t;

  // Compact 9-bit bundle for count-dependent pop FFs (is_empty + buf_valid[8])
  typedef struct packed {
    logic                    is_empty;
    logic [DECODE_WIDTH-1:0] buf_valid;
  } bv_state_t;

  // Compact 11-bit bundle for mod-8 invariant pop FFs (head_tag[2:0] + head_rot_oh[8])
  typedef struct packed {
    logic [2:0]    head_lo;
    logic [NB-1:0] head_rot_oh;
  } rot_state_t;

  // ---- Core ring pointers + compact pre-registered read-window state (32 pop-driven FFs total) ----
  logic [IB_COUNT_W-1:0]   head_tag_q, head_tag_nxt;
  logic [IB_COUNT_W-1:0]   tail_tag_q, tail_tag_nxt;
  logic                    is_empty_q, is_empty_nxt;
  logic [DECODE_WIDTH-1:0] buf_valid_q, buf_valid_nxt;
  logic [NB-1:0]           head_rot_oh_q, head_rot_oh_nxt;
  logic [NL-1:0]           head_line_oh_q, head_line_oh_nxt;
  ib_entry_t               entry_q [IDU_INST_BUFFER_SIZE];

  logic [IB_IDX_W-1:0]   tail_w;
  logic [IB_COUNT_W-1:0] count_w, ib_free;
  assign tail_w  = tail_tag_q[IB_IDX_W-1:0];
  assign count_w = tail_tag_q - head_tag_q;
  assign ib_free = IB_COUNT_W'(IDU_INST_BUFFER_SIZE) - count_w;
  assign count   = count_w;

  // ---- 1. Zero-adder tail push compaction write ports (dist_j = j - tail_w is pure FF at t=0!) ----
  logic [BACKEND_FETCH_WIDTH-1:0] slot_hit [IDU_INST_BUFFER_SIZE];
  logic                           slot_wr_en [IDU_INST_BUFFER_SIZE];
  ib_entry_t                      slot_wr_data [IDU_INST_BUFFER_SIZE];

  for (genvar j = 0; j < IDU_INST_BUFFER_SIZE; j++) begin : g_slot
    logic [IB_IDX_W-1:0] dist_j;
    logic                in_push_win;
    assign dist_j      = IB_IDX_W'(j) - tail_w;
    assign in_push_win = (dist_j[IB_IDX_W-1:4] == '0);
    always_comb begin
      for (int i = 0; i < BACKEND_FETCH_WIDTH; i++) begin
        slot_hit[j][i] = push_en[i] && in_push_win && (push_rank[i][3:0] == dist_j[3:0]);
      end
    end
    ttg_onehot_mux #(.N(BACKEND_FETCH_WIDTH), .W($bits(ib_entry_t))) u_wdata (
      .sel(slot_hit[j]), .data(push_entry), .out(slot_wr_data[j]));
    assign slot_wr_en[j] = |slot_hit[j];
  end

  assign tail_tag_nxt = tail_tag_q + IB_COUNT_W'(push_cnt);

  // ---- 2. Non-empty 8-bank x 8-line read via compact 8-FF head_line_oh_q + 8-FF head_rot_oh_q ----
  logic [NL-1:0]            head_line_p1_oh;
  logic [NB-1:0]            bank_wrap;
  logic [NL-1:0]            bank_line_oh [NB];
  bp_pay_t                  bank_pay [NB];
  bp_pay_t                  buf_pay  [DECODE_WIDTH];
  logic [FTQ_IDX_WIDTH-1:0] bank_ftq [NB];
  logic [FTQ_IDX_WIDTH-1:0] buf_ftq  [DECODE_WIDTH];

  assign head_line_p1_oh = {head_line_oh_q[NL-2:0], head_line_oh_q[NL-1]};

  for (genvar b = 0; b < NB; b++) begin : g_bank_rd
    bp_pay_t                  col_pay [NL];
    logic [FTQ_IDX_WIDTH-1:0] col_ftq [NL];
    if (b == NB - 1) begin : g_wrap_last
      assign bank_wrap[b] = 1'b0;
    end else begin : g_wrap_n
      assign bank_wrap[b] = |head_rot_oh_q[NB-1:b+1];
    end
    assign bank_line_oh[b] = bank_wrap[b] ? head_line_p1_oh : head_line_oh_q;
    for (genvar l = 0; l < NL; l++) begin : g_l
      assign col_pay[l].inst            = entry_q[l * NB + b].inst;
      assign col_pay[l].page_fault_inst = entry_q[l * NB + b].page_fault_inst;
      assign col_pay[l].pf_inst_hi      = entry_q[l * NB + b].pf_inst_hi;
      assign col_pay[l].ftq_offset      = entry_q[l * NB + b].ftq_offset;
      assign col_pay[l].ftq_is_last     = entry_q[l * NB + b].ftq_is_last;
      assign col_ftq[l]                 = entry_q[l * NB + b].ftq_idx;
    end
    ttg_onehot_mux #(.N(NL), .W($bits(bp_pay_t))) u_bpay (
      .sel(bank_line_oh[b]), .data(col_pay), .out(bank_pay[b]));
    ttg_onehot_mux #(.N(NL), .W(FTQ_IDX_WIDTH)) u_bftq (
      .sel(bank_line_oh[b]), .data(col_ftq), .out(bank_ftq[b]));
  end

  for (genvar i = 0; i < DECODE_WIDTH; i++) begin : g_rot_rd
    bp_pay_t                  rot_pay_in [NB];
    logic [FTQ_IDX_WIDTH-1:0] rot_ftq_in [NB];
    for (genvar h = 0; h < NB; h++) begin : g_h
      assign rot_pay_in[h] = bank_pay[(h + i) % NB];
      assign rot_ftq_in[h] = bank_ftq[(h + i) % NB];
    end
    ttg_onehot_mux #(.N(NB), .W($bits(bp_pay_t))) u_rpay (
      .sel(head_rot_oh_q), .data(rot_pay_in), .out(buf_pay[i]));
    ttg_onehot_mux #(.N(NB), .W(FTQ_IDX_WIDTH)) u_rftq (
      .sel(head_rot_oh_q), .data(rot_ftq_in), .out(buf_ftq[i]));
  end

  // ---- 3. Monotone XOR-free threshold trees for front_valid (shared by empty bypass & fast next-state) ----
  function automatic logic [8:1] mono_ge8(input logic [7:0] v);
    logic [2:1] g01, g23, g45, g67;
    logic [4:1] g0123, g4567;
    logic [8:1] r;
    g01[1]   = v[0] | v[1];
    g01[2]   = v[0] & v[1];
    g23[1]   = v[2] | v[3];
    g23[2]   = v[2] & v[3];
    g45[1]   = v[4] | v[5];
    g45[2]   = v[4] & v[5];
    g67[1]   = v[6] | v[7];
    g67[2]   = v[6] & v[7];

    g0123[1] = g01[1] | g23[1];
    g0123[2] = g01[2] | g23[2] | (g01[1] & g23[1]);
    g0123[3] = (g01[2] & g23[1]) | (g01[1] & g23[2]);
    g0123[4] = g01[2] & g23[2];

    g4567[1] = g45[1] | g67[1];
    g4567[2] = g45[2] | g67[2] | (g45[1] & g67[1]);
    g4567[3] = (g45[2] & g67[1]) | (g45[1] & g67[2]);
    g4567[4] = g45[2] & g67[2];

    r[1] = g0123[1] | g4567[1];
    r[2] = g0123[2] | (g0123[1] & g4567[1]) | g4567[2];
    r[3] = g0123[3] | (g0123[2] & g4567[1]) | (g0123[1] & g4567[2]) | g4567[3];
    r[4] = g0123[4] | (g0123[3] & g4567[1]) | (g0123[2] & g4567[2]) | (g0123[1] & g4567[3]) | g4567[4];
    r[5] = (g0123[4] & g4567[1]) | (g0123[3] & g4567[2]) | (g0123[2] & g4567[3]) | (g0123[1] & g4567[4]);
    r[6] = (g0123[4] & g4567[2]) | (g0123[3] & g4567[3]) | (g0123[2] & g4567[4]);
    r[7] = (g0123[4] & g4567[3]) | (g0123[3] & g4567[4]);
    r[8] = g0123[4] & g4567[4];
    return r;
  endfunction

  function automatic logic [HALF_W-1:0] mono_rank_oh(input logic [HALF_W-2:0] v, input int m);
    logic [2:1] g01, g23, g45;
    logic [3:1] g012, g456;
    logic [4:1] g0123;
    logic [HALF_W:0] ge;
    logic [HALF_W-1:0] oh;
    g01[1]   = v[0] | v[1];
    g01[2]   = v[0] & v[1];
    g23[1]   = v[2] | v[3];
    g23[2]   = v[2] & v[3];
    g45[1]   = v[4] | v[5];
    g45[2]   = v[4] & v[5];

    g012[1]  = g01[1] | v[2];
    g012[2]  = g01[2] | (g01[1] & v[2]);
    g012[3]  = g01[2] & v[2];

    g0123[1] = g01[1] | g23[1];
    g0123[2] = g01[2] | g23[2] | (g01[1] & g23[1]);
    g0123[3] = (g01[2] & g23[1]) | (g01[1] & g23[2]);
    g0123[4] = g01[2] & g23[2];

    g456[1]  = g45[1] | v[6];
    g456[2]  = g45[2] | (g45[1] & v[6]);
    g456[3]  = g45[2] & v[6];

    ge = '0;
    ge[0] = 1'b1;
    case (m)
      0: ;
      1: ge[1] = v[0];
      2: begin
        ge[1] = g01[1]; ge[2] = g01[2];
      end
      3: begin
        ge[1] = g012[1]; ge[2] = g012[2]; ge[3] = g012[3];
      end
      4: begin
        ge[1] = g0123[1]; ge[2] = g0123[2]; ge[3] = g0123[3]; ge[4] = g0123[4];
      end
      5: begin
        ge[1] = g0123[1] | v[4];
        ge[2] = g0123[2] | (g0123[1] & v[4]);
        ge[3] = g0123[3] | (g0123[2] & v[4]);
        ge[4] = g0123[4] | (g0123[3] & v[4]);
        ge[5] = g0123[4] & v[4];
      end
      6: begin
        ge[1] = g0123[1] | g45[1];
        ge[2] = g0123[2] | (g0123[1] & g45[1]) | g45[2];
        ge[3] = g0123[3] | (g0123[2] & g45[1]) | (g0123[1] & g45[2]);
        ge[4] = g0123[4] | (g0123[3] & g45[1]) | (g0123[2] & g45[2]);
        ge[5] = (g0123[4] & g45[1]) | (g0123[3] & g45[2]);
        ge[6] = g0123[4] & g45[2];
      end
      default: begin
        ge[1] = g0123[1] | g456[1];
        ge[2] = g0123[2] | (g0123[1] & g456[1]) | g456[2];
        ge[3] = g0123[3] | (g0123[2] & g456[1]) | (g0123[1] & g456[2]) | g456[3];
        ge[4] = g0123[4] | (g0123[3] & g456[1]) | (g0123[2] & g456[2]) | (g0123[1] & g456[3]);
        ge[5] = (g0123[4] & g456[1]) | (g0123[3] & g456[2]) | (g0123[2] & g456[3]);
        ge[6] = (g0123[4] & g456[2]) | (g0123[3] & g456[3]);
        ge[7] = g0123[4] & g456[3];
      end
    endcase
    for (int k = 0; k < HALF_W; k++) oh[k] = ge[k] & ~ge[k + 1];
    return oh;
  endfunction

  logic [HALF_W-1:0] fv_lo, fv_hi;
  logic [HALF_W-1:0] lo_roh [HALF_W], hi_roh [HALF_W];
  logic [8:1]        lo_ge, hi_ge;
  logic [HALF_W-1:0] lo_cnt_oh;   // lo_cnt == c (c = 0..7)
  logic [16:1]       inc_ge;      // inc_ge[n] = (incoming >= n), n = 1..16
  logic [15:0]       room_ok;
  logic              ib_has_room_fast, ready_fast;
  logic [16:0]       push_ge;     // push_ge[n] = (push_cnt >= n), n = 0..16
  logic [31:0]       push_ge_pad;
  logic [15:0]       push_eq_pad; // push_eq_pad[d] = (push_cnt == d), d = 0..8

  assign fv_lo = front_valid[HALF_W-1:0];
  assign fv_hi = front_valid[BACKEND_FETCH_WIDTH-1:HALF_W];
  assign lo_ge = mono_ge8(fv_lo);
  assign hi_ge = mono_ge8(fv_hi);

  assign lo_cnt_oh[0] = ~lo_ge[1];
  for (genvar c = 1; c < HALF_W; c++) begin : g_lo_oh
    assign lo_cnt_oh[c] = lo_ge[c] & ~lo_ge[c + 1];
  end

  always_comb begin
    for (int m = 0; m < HALF_W; m++) begin
      lo_roh[m] = mono_rank_oh(fv_lo[HALF_W-2:0], m);
      hi_roh[m] = mono_rank_oh(fv_hi[HALF_W-2:0], m);
    end
    for (int n = 1; n <= 8; n++) begin
      logic t;
      t = lo_ge[n] | hi_ge[n];
      for (int k = 1; k < n; k++) t = t | (lo_ge[k] & hi_ge[n - k]);
      inc_ge[n] = t;
    end
    for (int n = 9; n <= 16; n++) begin
      logic t;
      t = 1'b0;
      for (int k = n - 8; k <= 8; k++) t = t | (lo_ge[k] & hi_ge[n - k]);
      inc_ge[n] = t;
    end
  end

  for (genvar f = 0; f < BACKEND_FETCH_WIDTH; f++) begin : g_room_ok
    assign room_ok[f] = !inc_ge[f + 1];
  end
  assign ib_has_room_fast = (|ib_free[IB_COUNT_W-1:4]) || room_ok[ib_free[3:0]];
  assign ready_fast       = ready_empty && ib_has_room_fast;
  assign push_ge[0]       = 1'b1;
  assign push_ge[16:1]    = {16{ready_fast}} & inc_ge[16:1];
  assign push_ge_pad      = {15'd0, push_ge};

  always_comb begin
    push_eq_pad = '0;
    push_eq_pad[0] = !push_ge[1];
    for (int d = 1; d <= DECODE_WIDTH; d++) push_eq_pad[d] = push_ge[d] && !push_ge[d + 1];
  end

  // ---- 4. Ultra-low-fanout contiguous-prefix pop select (32 FFs total; mod-8 invariance on pop==8!) ----
  // Since idu_fire[7:0] is a contiguous prefix 11..100..0 (from idu.sv, verified by SVA):
  //   - line_adv = ((head_w[2:0] + pop_cnt) >= 8) = idu_fire[7] || (|(rot_rev_17 & idu_fire[6:0]))
  //     drives BOTH head_tag_nxt[6:3] (4 FFs) and head_line_oh_nxt (8 FFs) via 1 MUX2 on idu_fire[7]!
  //   - head_tag_nxt[2:0] (3 FFs) and head_rot_oh_nxt (8 FFs) wrap mod 8 (pop==8 equals pop==0),
  //     so 1-gate rot_oh[7:0] selects them directly in a single balanced 8:1 one-hot mux!
  //   - is_empty_nxt (1 FF) and buf_valid_nxt (8 FFs) = ONLY 9 bits on pop07_oh + final idu_fire[7] MUX2!
  bv_state_t bv_cand [DECODE_WIDTH+1];
  for (genvar k = 0; k <= DECODE_WIDTH; k++) begin : g_bv_cand
    logic [3:0] eq_idx;
    assign eq_idx            = 4'(k) - count_w[3:0];
    assign bv_cand[k].is_empty = (count_w <= IB_COUNT_W'(k)) ? push_eq_pad[eq_idx] : 1'b0;
    for (genvar i = 0; i < DECODE_WIDTH; i++) begin : g_lane_bv
      localparam int REQ = k + i + 1;
      logic [4:0] need_req;
      assign need_req = 5'(REQ) - {1'b0, count_w[3:0]};
      assign bv_cand[k].buf_valid[i] = (count_w >= IB_COUNT_W'(REQ)) ? 1'b1 : push_ge_pad[need_req];
    end
  end

  rot_state_t rot_cand [NB];
  for (genvar k = 0; k < NB; k++) begin : g_rot_cand
    assign rot_cand[k].head_lo = head_tag_q[2:0] + 3'(k);
    if (k == 0) begin : g_rot0
      assign rot_cand[k].head_rot_oh = head_rot_oh_q;
    end else begin : g_rotn
      assign rot_cand[k].head_rot_oh = {head_rot_oh_q[NB-1-k:0], head_rot_oh_q[NB-1:NB-k]};
    end
  end

  // 1-gate one-hot selects directly from contiguous-prefix idu_fire[7:0]
  logic [7:0] pop07_oh, rot_oh;
  assign pop07_oh[0] = !idu_fire[0];
  assign rot_oh[0]   = !idu_fire[0] || idu_fire[7]; // pop==0 or pop==8 (mod 8 identical!)
  for (genvar k = 1; k < 7; k++) begin : g_pop_oh
    assign pop07_oh[k] = idu_fire[k - 1] && !idu_fire[k];
    assign rot_oh[k]   = pop07_oh[k];
  end
  assign pop07_oh[7] = idu_fire[6];
  assign rot_oh[7]   = idu_fire[6] && !idu_fire[7];

  bv_state_t bv_cand07 [8];
  for (genvar k = 0; k < 8; k++) begin : g_bvc07
    assign bv_cand07[k] = bv_cand[k];
  end
  bv_state_t  bv_07, bv_nxt;
  rot_state_t rot_nxt;
  ttg_onehot_mux #(.N(8), .W($bits(bv_state_t))) u_bv_07 (
    .sel(pop07_oh), .data(bv_cand07), .out(bv_07));
  assign bv_nxt = idu_fire[7] ? bv_cand[8] : bv_07;

  ttg_onehot_mux #(.N(NB), .W($bits(rot_state_t))) u_rot_nxt (
    .sel(rot_oh), .data(rot_cand), .out(rot_nxt));

  // Shared 1-bit line_adv drives head_tag_nxt[6:3] (4b) + head_line_oh_nxt (8b) with idu_fire[7] on final MUX2!
  logic [6:0]              rot_rev_17;
  logic                    line_adv_0;
  logic [IB_COUNT_W-4:0]   head_hi_p1, head_hi_0;
  logic [NL-1:0]           head_line_0;
  for (genvar d = 0; d < 7; d++) begin : g_ladv
    assign rot_rev_17[d] = head_rot_oh_q[7 - d];
  end
  assign line_adv_0       = |(rot_rev_17 & idu_fire[6:0]);
  assign head_hi_p1       = head_tag_q[IB_COUNT_W-1:3] + (IB_COUNT_W - 3)'(1);
  assign head_hi_0        = line_adv_0 ? head_hi_p1      : head_tag_q[IB_COUNT_W-1:3];
  assign head_line_0      = line_adv_0 ? head_line_p1_oh : head_line_oh_q;

  assign head_tag_nxt     = {idu_fire[7] ? head_hi_p1 : head_hi_0, rot_nxt.head_lo};
  assign head_line_oh_nxt = idu_fire[7] ? head_line_p1_oh : head_line_0;
  assign head_rot_oh_nxt  = rot_nxt.head_rot_oh;
  assign is_empty_nxt     = bv_nxt.is_empty;
  assign buf_valid_nxt    = bv_nxt.buf_valid;

  // ---- 5. Empty-IBuf 0-cycle bypass (monotone zero-XOR ranks + hoisted is_empty_q + hi_merge) ----
  bp_pay_t lo_in [HALF_W], hi_in [HALF_W];
  always_comb begin
    for (int m = 0; m < HALF_W; m++) begin
      lo_in[m].inst            = push_entry[m].inst;
      lo_in[m].page_fault_inst = push_entry[m].page_fault_inst;
      lo_in[m].pf_inst_hi      = push_entry[m].pf_inst_hi;
      lo_in[m].ftq_offset      = push_entry[m].ftq_offset;
      lo_in[m].ftq_is_last     = push_entry[m].ftq_is_last;
      hi_in[m].inst            = push_entry[HALF_W + m].inst;
      hi_in[m].page_fault_inst = push_entry[HALF_W + m].page_fault_inst;
      hi_in[m].pf_inst_hi      = push_entry[HALF_W + m].pf_inst_hi;
      hi_in[m].ftq_offset      = push_entry[HALF_W + m].ftq_offset;
      hi_in[m].ftq_is_last     = push_entry[HALF_W + m].ftq_is_last;
    end
  end

  logic [HALF_W-1:0] lo_sel [HALF_W], hi_sel [HALF_W];
  bp_pay_t           lo_pay [HALF_W], hi_pay [HALF_W];
  for (genvar k = 0; k < HALF_W; k++) begin : g_half_bp
    always_comb begin
      for (int m = 0; m < HALF_W; m++) begin
        if (m < k) begin
          lo_sel[k][m] = 1'b0;
          hi_sel[k][m] = 1'b0;
        end else begin
          lo_sel[k][m] = fv_lo[m] && lo_roh[m][k];
          hi_sel[k][m] = fv_hi[m] && hi_roh[m][k];
        end
      end
    end
    ttg_onehot_mux #(.N(HALF_W), .W($bits(bp_pay_t))) u_bp_lo (
      .sel(lo_sel[k]), .data(lo_in), .out(lo_pay[k]));
    ttg_onehot_mux #(.N(HALF_W), .W($bits(bp_pay_t))) u_bp_hi (
      .sel(hi_sel[k]), .data(hi_in), .out(hi_pay[k]));
  end

  for (genvar i = 0; i < DECODE_WIDTH; i++) begin : g_issue
    bp_pay_t hi_m, lo_or_buf, out_pay;
    logic    use_hi;
    if (i == 0) begin : g_hi0
      assign hi_m = hi_pay[0];
    end else begin : g_hin
      logic [i:0] hi_sel_i;
      bp_pay_t    hi_data_i [i+1];
      for (genvar c = 0; c <= i; c++) begin : g_c
        assign hi_sel_i[c]  = lo_cnt_oh[c];
        assign hi_data_i[c] = hi_pay[i - c];
      end
      ttg_onehot_mux #(.N(i + 1), .W($bits(bp_pay_t))) u_hi_m (
        .sel(hi_sel_i), .data(hi_data_i), .out(hi_m));
    end
    assign lo_or_buf = is_empty_q ? lo_pay[i] : buf_pay[i];
    assign use_hi    = is_empty_q && !lo_ge[i + 1];
    assign out_pay   = use_hi ? hi_m : lo_or_buf;

    assign issue_valid[i]                 = is_empty_q ? (ready_empty && inc_ge[i + 1]) : buf_valid_q[i];
    assign issue_entry[i].inst            = out_pay.inst;
    assign issue_entry[i].page_fault_inst = out_pay.page_fault_inst;
    assign issue_entry[i].pf_inst_hi      = out_pay.pf_inst_hi;
    assign issue_entry[i].ftq_idx         = is_empty_q ? front_ftq_idx : buf_ftq[i];
    assign issue_entry[i].ftq_offset      = out_pay.ftq_offset;
    assign issue_entry[i].ftq_is_last     = out_pay.ftq_is_last;
  end

  // ---- 6. Sequential state updates (unified sync !rst_n || clear keeps rst_n off late idu_fire[7]!) ----
  always_ff @(posedge clk) begin
    if (!rst_n || clear) begin
      head_tag_q     <= '0;
      tail_tag_q     <= '0;
      is_empty_q     <= 1'b1;
      buf_valid_q    <= '0;
      head_rot_oh_q  <= NB'(1);
      head_line_oh_q <= NL'(1);
    end else begin
      head_tag_q     <= head_tag_nxt;
      tail_tag_q     <= tail_tag_nxt;
      is_empty_q     <= is_empty_nxt;
      buf_valid_q    <= buf_valid_nxt;
      head_rot_oh_q  <= head_rot_oh_nxt;
      head_line_oh_q <= head_line_oh_nxt;
    end
  end

  // Entry storage is a memory: per-slot write enable (also written in a clear cycle, as the reference does); no reset:
  // slots are only consumed while below count (count/head/tail are reset).
  for (genvar j = 0; j < IDU_INST_BUFFER_SIZE; j++) begin : g_entry
    always_ff @(posedge clk) begin
      if (slot_wr_en[j]) entry_q[j] <= slot_wr_data[j];
    end
  end

`ifndef SYNTHESIS
  if ((IDU_INST_BUFFER_SIZE & (IDU_INST_BUFFER_SIZE - 1)) != 0) begin : g_pow2_check
    $error("IDU_INST_BUFFER_SIZE must be a power of 2");
  end
  if (DECODE_WIDTH != HALF_W || DECODE_WIDTH != 8) begin : g_half_check
    $error("ibuf expects DECODE_WIDTH == 8 == BACKEND_FETCH_WIDTH / 2");
  end

  logic [IB_IDX_W-1:0]   sva_head_w;
  logic [LANE_CNT_W-1:0] sva_inc_ref;
  assign sva_head_w = head_tag_q[IB_IDX_W-1:0];
  always_comb begin
    sva_inc_ref = '0;
    for (int i = 0; i < BACKEND_FETCH_WIDTH; i++) sva_inc_ref = sva_inc_ref + LANE_CNT_W'(front_valid[i]);
  end

  assert property (@(posedge clk) disable iff (!rst_n)
    (idu_fire & (idu_fire >> 1)) === (idu_fire >> 1));
  assert property (@(posedge clk) disable iff (!rst_n) is_empty_q === (count_w == '0));
  assert property (@(posedge clk) disable iff (!rst_n) head_rot_oh_q === (NB'(1) << sva_head_w[2:0]));
  assert property (@(posedge clk) disable iff (!rst_n) head_line_oh_q === (NL'(1) << sva_head_w[IB_IDX_W-1:3]));
  assert property (@(posedge clk) disable iff (!rst_n)
    ready_fast === (ready_empty && (IB_COUNT_W'(sva_inc_ref) <= ib_free)));
  for (genvar n = 1; n <= BACKEND_FETCH_WIDTH; n++) begin : g_sva_pge
    assert property (@(posedge clk) disable iff (!rst_n)
      push_ge[n] === (push_cnt >= LANE_CNT_W'(n)));
  end
  for (genvar i = 0; i < BACKEND_FETCH_WIDTH; i++) begin : g_sva_rank
    assert property (@(posedge clk) disable iff (!rst_n) push_rank[i] <= LANE_CNT_W'(BACKEND_FETCH_WIDTH - 1));
  end
  for (genvar i = 0; i < DECODE_WIDTH; i++) begin : g_sva_lane
    assert property (@(posedge clk) disable iff (!rst_n)
      buf_valid_q[i] === (count_w > IB_COUNT_W'(i)));
    assert property (@(posedge clk) disable iff (!rst_n)
      inc_ge[i + 1] === (sva_inc_ref > LANE_CNT_W'(i)));
    assert property (@(posedge clk) disable iff (!rst_n)
      !buf_valid_q[i] || (buf_ftq[i] === entry_q[sva_head_w + IB_IDX_W'(i)].ftq_idx));
    assert property (@(posedge clk) disable iff (!rst_n)
      !buf_valid_q[i] || (buf_pay[i].inst === entry_q[sva_head_w + IB_IDX_W'(i)].inst));
  end
`endif

endmodule

`default_nettype wire
