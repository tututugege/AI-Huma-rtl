// Ref: back-end/PreIduQueue.cpp  class PreIduQueue  comb_accept_front / comb_fire (control part)
`default_nettype none

// Front-end handshake and ibuf-update control (FTQ entry already allocated at BPU S0 in Unified FTQ-64).
module ftq_ibuf_ctrl import ttg_cfg_pkg::*; import ftq_ibuf_pkg::*; (
  input  logic                           clk,
  input  logic                           rst_n,
  input  logic [BACKEND_FETCH_WIDTH-1:0] front_valid,
  input  logic                           br_mispred,    // back_br_redirect.mispred (registered in back_top)
  input  logic                           rob_flush,     // rob_bcast.flush of THIS cycle
  input  logic [IB_COUNT_W-1:0]          ib_count,
  input  logic [DECODE_WIDTH-1:0]        idu_fire,
  output logic                           ready,
  output logic                           ready_empty,   // ready when ibuf is empty (ib_free == 64 >= 16, pure FF)
  output logic [BACKEND_FETCH_WIDTH-1:0] fire,
  output logic [LANE_CNT_W-1:0]          incoming,
  output logic [HALF_CNT_W-1:0]          lo_cnt,
  output logic [HALF_RANK_W-1:0]         lo_rank [HALF_W],
  output logic [HALF_RANK_W-1:0]         hi_rank [HALF_W],
  output logic [LANE_CNT_W-1:0]          lane_rank [BACKEND_FETCH_WIDTH],  // valid lanes below this one
  output logic [BACKEND_FETCH_WIDTH-1:0] lane_is_last,  // highest valid lane of the group
  output logic [LANE_CNT_W-1:0]          push_cnt,
  output logic                           queue_clear,   // flush or mispredict: drop the whole InstructionBuffer
  output logic [DECODE_WIDTH:0]          pop_oh         // one-hot count of leading ones in idu_fire (0..DECODE_WIDTH)
);

  logic flush_prev_q;
  logic flush_prev_d;

  logic [HALF_W-1:0]     fv_lo, fv_hi;
  logic [HALF_CNT_W-1:0] hi_cnt;
  logic [IB_COUNT_W-1:0] ib_free;
  logic                  ib_has_room;

  // Split 8+8 half popcounts: reuse lo_rank/hi_rank and lo_cnt/hi_cnt for both empty bypass and full lane_rank.
  assign fv_lo = front_valid[HALF_W-1:0];
  assign fv_hi = front_valid[BACKEND_FETCH_WIDTH-1:HALF_W];

  ttg_popcount #(.N(HALF_W)) u_lo_cnt (.bits(fv_lo), .count(lo_cnt));
  ttg_popcount #(.N(HALF_W)) u_hi_cnt (.bits(fv_hi), .count(hi_cnt));
  assign incoming = LANE_CNT_W'(lo_cnt) + LANE_CNT_W'(hi_cnt);

  assign flush_prev_d = rob_flush;
  assign ib_free      = IB_COUNT_W'(IDU_INST_BUFFER_SIZE) - ib_count;
  assign ib_has_room  = IB_COUNT_W'(incoming) <= ib_free;
  assign ready_empty  = !br_mispred && !flush_prev_q;
  assign ready        = ready_empty && ib_has_room;
  assign fire         = front_valid & {BACKEND_FETCH_WIDTH{ready}};
  assign push_cnt     = ready ? incoming : '0;
  assign queue_clear  = rob_flush || br_mispred;

  for (genvar i = 0; i < HALF_W; i++) begin : g_half_rank
    if (i == 0) begin : g_zero
      assign lo_rank[0] = '0;
      assign hi_rank[0] = '0;
    end else begin : g_pc
      logic [$clog2(i + 1)-1:0] lo_r_w, hi_r_w;
      ttg_popcount #(.N(i)) u_lo_r (.bits(fv_lo[i-1:0]), .count(lo_r_w));
      ttg_popcount #(.N(i)) u_hi_r (.bits(fv_hi[i-1:0]), .count(hi_r_w));
      assign lo_rank[i] = HALF_RANK_W'(lo_r_w);
      assign hi_rank[i] = HALF_RANK_W'(hi_r_w);
    end
    assign lane_rank[i]          = LANE_CNT_W'(lo_rank[i]);
    assign lane_rank[HALF_W + i] = LANE_CNT_W'(lo_cnt) + LANE_CNT_W'(hi_rank[i]);
  end

  // Last valid lane of the group: pure suffix mask of front_valid.
  for (genvar i = 0; i < BACKEND_FETCH_WIDTH; i++) begin : g_last
    localparam logic [BACKEND_FETCH_WIDTH-1:0] BELOW = BACKEND_FETCH_WIDTH'((64'd1 << i) - 64'd1);
    localparam logic [BACKEND_FETCH_WIDTH-1:0] ABOVE = ~BELOW & ~(BACKEND_FETCH_WIDTH'(64'd1) << i);
    assign lane_is_last[i] = front_valid[i] && ((front_valid & ABOVE) == '0);
  end

  // One-hot leading-ones count of idu_fire (0..DECODE_WIDTH) directly drives speculative head_tag_q + k mux in ibuf.
  assign pop_oh[0] = !idu_fire[0];
  for (genvar k = 1; k < DECODE_WIDTH; k++) begin : g_pop_oh
    assign pop_oh[k] = (&idu_fire[k-1:0]) && !idu_fire[k];
  end
  assign pop_oh[DECODE_WIDTH] = &idu_fire[DECODE_WIDTH-1:0];

  always_ff @(posedge clk) begin
    if (!rst_n) flush_prev_q <= 1'b0;
    else        flush_prev_q <= flush_prev_d;
  end

`ifndef SYNTHESIS
  if (BACKEND_FETCH_WIDTH != 2 * HALF_W) begin : g_even_check
    $error("BACKEND_FETCH_WIDTH must be even");
  end
  if (IDU_INST_BUFFER_SIZE < BACKEND_FETCH_WIDTH) begin : g_room_check
    $error("IDU_INST_BUFFER_SIZE must be >= BACKEND_FETCH_WIDTH for ready_empty invariant");
  end
`endif

endmodule

`default_nettype wire
