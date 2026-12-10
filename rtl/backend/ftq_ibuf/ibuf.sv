// Ref: back-end/InstructionBuffer.cpp  class InstructionBuffer; PreIduQueue::comb_begin (issue group), comb_fire
`default_nettype none

// Instruction ring buffer: a fetch group is written compacted at the tail, Idu reads the oldest DECODE_WIDTH slots.
// Slot j is written by the lane i with push_en[i] && tail + rank[i] == j (ranks are unique, so one-hot).
module ibuf import ttg_cfg_pkg::*; import ftq_ibuf_pkg::*; (
  input  logic                           clk,
  input  logic                           rst_n,
  input  logic                           clear,
  input  logic [DECODE_CNT_W-1:0]        pop_cnt,
  input  logic [LANE_CNT_W-1:0]          push_cnt,
  input  logic [BACKEND_FETCH_WIDTH-1:0] push_en,
  input  logic [LANE_CNT_W-1:0]          push_rank [BACKEND_FETCH_WIDTH],
  input  ib_entry_t                      push_entry [BACKEND_FETCH_WIDTH],
  output logic [IB_COUNT_W-1:0]          count,
  output logic [DECODE_WIDTH-1:0]        issue_valid,
  output ib_entry_t                      issue_entry [DECODE_WIDTH]
);

  // Independent wrap-bit head/tail tags; count derived as tail - head (decouples pop_cnt from push_cnt)
  logic [IB_COUNT_W-1:0]  head_tag_q, head_tag_d;
  logic [IB_COUNT_W-1:0]  tail_tag_q, tail_tag_d;
  logic [IB_IDX_W-1:0]    head_w, tail_w;
  logic [IB_COUNT_W-1:0]  count_w;
  ib_entry_t              entry_q [IDU_INST_BUFFER_SIZE];

  assign head_w  = head_tag_q[IB_IDX_W-1:0];
  assign tail_w  = tail_tag_q[IB_IDX_W-1:0];
  assign count_w = tail_tag_q - head_tag_q;

  logic [IB_IDX_W-1:0]    lane_slot [BACKEND_FETCH_WIDTH];  // slot each lane would write
  logic [BACKEND_FETCH_WIDTH-1:0] slot_hit [IDU_INST_BUFFER_SIZE];
  logic                   slot_wr_en [IDU_INST_BUFFER_SIZE];
  ib_entry_t              slot_wr_data [IDU_INST_BUFFER_SIZE];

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

  // Ref: PreIduQueue::comb_fire (clear on flush/mispredict, else pop then push) + InstructionBuffer::pop_front
  always_comb begin
    if (clear) begin
      head_tag_d = '0;
      tail_tag_d = '0;
    end else begin
      head_tag_d = head_tag_q + IB_COUNT_W'(pop_cnt);
      tail_tag_d = tail_tag_q + IB_COUNT_W'(push_cnt);
    end
  end

  // Ref: PreIduQueue::comb_begin (issue->entries[i] = ibuf.peek(i) for i < count)
  logic      buf_valid [DECODE_WIDTH];
  ib_entry_t buf_entry [DECODE_WIDTH];
  always_comb begin
    for (int i = 0; i < DECODE_WIDTH; i++) begin
      buf_valid[i] = count_w > IB_COUNT_W'(i);
      buf_entry[i] = entry_q[head_w + IB_IDX_W'(i)];
    end
  end

  // With an empty buffer the group accepted this cycle (compacted by rank) is bypassed straight to issue.
  logic [BACKEND_FETCH_WIDTH-1:0] bp_sel [DECODE_WIDTH];
  ib_entry_t                      bp_entry [DECODE_WIDTH];
  for (genvar i = 0; i < DECODE_WIDTH; i++) begin : g_bp
    always_comb begin
      for (int l = 0; l < BACKEND_FETCH_WIDTH; l++) bp_sel[i][l] = push_en[l] && (push_rank[l] == LANE_CNT_W'(i));
    end
    ttg_onehot_mux #(.N(BACKEND_FETCH_WIDTH), .W($bits(ib_entry_t))) u_bp (
      .sel(bp_sel[i]), .data(push_entry), .out(bp_entry[i]));
    assign issue_valid[i] = (count_w == '0) ? (|bp_sel[i]) : buf_valid[i];
    assign issue_entry[i] = (count_w == '0) ? bp_entry[i] : buf_entry[i];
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
`endif

endmodule

`default_nettype wire
