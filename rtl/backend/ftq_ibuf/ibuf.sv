// Ref: back-end/InstructionBuffer.cpp  class InstructionBuffer; PreIduQueue::comb_begin (issue group), comb_fire
`default_nettype none

// Instruction ring buffer: a fetch group is written compacted at the tail, Idu reads the oldest DECODE_WIDTH slots.
// Slot j is written by the lane i with push_en[i] && tail + rank[i] == j (ranks are unique, so one-hot).
module ibuf import ttg_cfg_pkg::*; import ftq_ibuf_pkg::*; (
  input  logic                           clk,
  input  logic                           rst_n,
  input  logic                           clear,
  input  logic [DECODE_WIDTH:0]          pop_oh,        // one-hot pop count 0..DECODE_WIDTH
  input  logic [LANE_CNT_W-1:0]          push_cnt,
  input  logic [LANE_CNT_W-1:0]          incoming,
  input  logic                           ready_empty,   // ready when count == 0 (pure FF, decoupled from incoming)
  input  logic [BACKEND_FETCH_WIDTH-1:0] front_valid,
  input  logic [FTQ_IDX_WIDTH-1:0]       front_ftq_idx,
  input  logic [HALF_CNT_W-1:0]          lo_cnt,
  input  logic [HALF_RANK_W-1:0]         lo_rank [HALF_W],
  input  logic [HALF_RANK_W-1:0]         hi_rank [HALF_W],
  input  logic [BACKEND_FETCH_WIDTH-1:0] push_en,
  input  logic [LANE_CNT_W-1:0]          push_rank [BACKEND_FETCH_WIDTH],
  input  ib_entry_t                      push_entry [BACKEND_FETCH_WIDTH],
  output logic [IB_COUNT_W-1:0]          count,
  output logic [DECODE_WIDTH-1:0]        issue_valid,
  output ib_entry_t                      issue_entry [DECODE_WIDTH]
);

  typedef struct packed {
    logic [31:0]                 inst;
    logic                        page_fault_inst;
    logic                        pf_inst_hi;
    logic [FTQ_OFFSET_WIDTH-1:0] ftq_offset;
    logic                        ftq_is_last;
  } bp_pay_t;

  // Independent wrap-bit head/tail tags; count derived as tail - head (decouples pop from push)
  logic [IB_COUNT_W-1:0]  head_tag_q, head_tag_d;
  logic [IB_COUNT_W-1:0]  tail_tag_q, tail_tag_d;
  logic [IB_IDX_W-1:0]    head_w, tail_w;
  logic [IB_COUNT_W-1:0]  count_w;
  logic                   is_empty;
  ib_entry_t              entry_q [IDU_INST_BUFFER_SIZE];

  assign head_w   = head_tag_q[IB_IDX_W-1:0];
  assign tail_w   = tail_tag_q[IB_IDX_W-1:0];
  assign count_w  = tail_tag_q - head_tag_q;
  assign is_empty = (count_w == '0);

  logic [IB_IDX_W-1:0]            lane_slot [BACKEND_FETCH_WIDTH];  // slot each lane would write
  logic [BACKEND_FETCH_WIDTH-1:0] slot_hit [IDU_INST_BUFFER_SIZE];
  logic                           slot_wr_en [IDU_INST_BUFFER_SIZE];
  ib_entry_t                      slot_wr_data [IDU_INST_BUFFER_SIZE];

  assign count = count_w;

  // Ref: InstructionBuffer::push_back (one write port per lane, compacted by rank)
  always_comb begin
    for (int i = 0; i < BACKEND_FETCH_WIDTH; i++) lane_slot[i] = tail_w + IB_IDX_W'(push_rank[i]);
  end

  for (genvar j = 0; j < IDU_INST_BUFFER_SIZE; j++) begin : g_slot
    always_comb begin
      for (int i = 0; i < BACKEND_FETCH_WIDTH; i++) slot_hit[j][i] = push_en[i] && (lane_slot[i] == IB_IDX_W'(j));
    end
    ttg_onehot_mux #(.N(BACKEND_FETCH_WIDTH), .W($bits(ib_entry_t))) u_wdata (
      .sel(slot_hit[j]), .data(push_entry), .out(slot_wr_data[j]));
    assign slot_wr_en[j] = |slot_hit[j];
  end

  // Speculative head_tag_q + k (k = 0..DECODE_WIDTH) selected directly by pop_oh (removes adder from idu_fire path)
  logic [IB_COUNT_W-1:0] head_plus [DECODE_WIDTH+1];
  logic [IB_COUNT_W-1:0] head_next_mux;
  for (genvar k = 0; k <= DECODE_WIDTH; k++) begin : g_hplus
    assign head_plus[k] = head_tag_q + IB_COUNT_W'(k);
  end
  ttg_onehot_mux #(.N(DECODE_WIDTH + 1), .W(IB_COUNT_W)) u_head_mux (
    .sel(pop_oh), .data(head_plus), .out(head_next_mux));

  // Ref: PreIduQueue::comb_fire (clear on flush/mispredict, else pop then push) + InstructionBuffer::pop_front
  assign head_tag_d = clear ? '0 : head_next_mux;
  assign tail_tag_d = clear ? '0 : (tail_tag_q + IB_COUNT_W'(push_cnt));

  // Ref: PreIduQueue::comb_begin (issue->entries[i] = ibuf.peek(i) for i < count)
  logic      buf_valid [DECODE_WIDTH];
  ib_entry_t buf_entry [DECODE_WIDTH];
  always_comb begin
    for (int i = 0; i < DECODE_WIDTH; i++) begin
      buf_valid[i] = count_w > IB_COUNT_W'(i);
      buf_entry[i] = entry_q[head_w + IB_IDX_W'(i)];
    end
  end

  // Empty-IBuf 0-cycle bypass:
  //   - ftq_idx is identical across all 16 lanes -> bypass front_ftq_idx directly (cuts 16:1 mux off IDU window check).
  //   - issue_valid[i] uses ready_empty && (incoming > i) (decoupled from ib_free compare).
  //   - Payload (inst/pf/offset/is_last) uses parallel 8+8 half compaction merged by lo_cnt.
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
          lo_sel[k][m] = front_valid[m]          && (lo_rank[m] == HALF_RANK_W'(k));
          hi_sel[k][m] = front_valid[HALF_W + m] && (hi_rank[m] == HALF_RANK_W'(k));
        end
      end
    end
    ttg_onehot_mux #(.N(HALF_W), .W($bits(bp_pay_t))) u_bp_lo (
      .sel(lo_sel[k]), .data(lo_in), .out(lo_pay[k]));
    ttg_onehot_mux #(.N(HALF_W), .W($bits(bp_pay_t))) u_bp_hi (
      .sel(hi_sel[k]), .data(hi_in), .out(hi_pay[k]));
  end

  // Wave 5 W5-8: balanced binary MUX2 tree keyed directly on lo_cnt bits (lo_cnt[0] earliest -> lo_cnt[2]/gt latest)
  // eliminates repeated (lo_cnt == c) comparators and reduces lo_cnt fanout on the empty-IBuf bypass path.
  logic [DECODE_WIDTH-1:0] lo_gt;
  assign lo_gt[0] = (lo_cnt != '0);
  assign lo_gt[1] = |lo_cnt[3:1];
  assign lo_gt[2] = |lo_cnt[3:2] || (&lo_cnt[1:0]);
  assign lo_gt[3] = |lo_cnt[3:2];
  assign lo_gt[4] = lo_cnt[3] || (lo_cnt[2] && (|lo_cnt[1:0]));
  assign lo_gt[5] = lo_cnt[3] || (lo_cnt[2] && lo_cnt[1]);
  assign lo_gt[6] = lo_cnt[3] || (&lo_cnt[2:0]);
  assign lo_gt[7] = lo_cnt[3];

  bp_pay_t bp_pay [DECODE_WIDTH];
  for (genvar i = 0; i < DECODE_WIDTH; i++) begin : g_bp_merge
    always_comb begin
      bp_pay_t s0_0, s0_1, s0_2, s0_3;
      bp_pay_t s1_0, s1_1, s2_0;
      s0_0 = lo_cnt[0] ? ((i >= 1) ? hi_pay[i - 1] : hi_pay[0]) : hi_pay[i];
      s0_1 = lo_cnt[0] ? ((i >= 3) ? hi_pay[i - 3] : hi_pay[0]) : ((i >= 2) ? hi_pay[i - 2] : hi_pay[0]);
      s0_2 = lo_cnt[0] ? ((i >= 5) ? hi_pay[i - 5] : hi_pay[0]) : ((i >= 4) ? hi_pay[i - 4] : hi_pay[0]);
      s0_3 = lo_cnt[0] ? ((i >= 7) ? hi_pay[i - 7] : hi_pay[0]) : ((i >= 6) ? hi_pay[i - 6] : hi_pay[0]);
      s1_0 = (i >= 2) ? (lo_cnt[1] ? s0_1 : s0_0) : s0_0;
      s1_1 = (i >= 6) ? (lo_cnt[1] ? s0_3 : s0_2) : s0_2;
      s2_0 = (i >= 4) ? (lo_cnt[2] ? s1_1 : s1_0) : s1_0;
      bp_pay[i] = lo_gt[i] ? lo_pay[i] : s2_0;
    end

    assign issue_valid[i] = is_empty ? (ready_empty && (incoming > LANE_CNT_W'(i))) : buf_valid[i];
    always_comb begin
      if (is_empty) begin
        issue_entry[i].inst            = bp_pay[i].inst;
        issue_entry[i].page_fault_inst = bp_pay[i].page_fault_inst;
        issue_entry[i].pf_inst_hi      = bp_pay[i].pf_inst_hi;
        issue_entry[i].ftq_idx         = front_ftq_idx;
        issue_entry[i].ftq_offset      = bp_pay[i].ftq_offset;
        issue_entry[i].ftq_is_last     = bp_pay[i].ftq_is_last;
      end else begin
        issue_entry[i] = buf_entry[i];
      end
    end
  end

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      head_tag_q <= '0;
      tail_tag_q <= '0;
    end else begin
      head_tag_q <= head_tag_d;
      tail_tag_q <= tail_tag_d;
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
  if (DECODE_WIDTH != HALF_W) begin : g_half_check
    $error("ibuf split 8+8 compaction expects DECODE_WIDTH == BACKEND_FETCH_WIDTH / 2");
  end
`endif

endmodule

`default_nettype wire
