// Ref: back-end/PreIduQueue.cpp  ftq_train_meta_fifo[] (8-bank FF window anchored at registered comm_ptr)
`default_nettype none

// FTQ training-metadata storage: 8 x (8 x 74b) flip-flop array, matching ftq_pc.sv.
// Written once at BPU S2 (s2_ptr); read combinationally from the 8-bank commit window [comm_ptr .. comm_ptr+7].
module ftq_meta import ttg_cfg_pkg::*; import ftq_ibuf_pkg::*; (
  input  logic                        clk,
  input  logic                        wr_en,
  input  logic [FTQ_IDX_WIDTH-1:0]    wr_idx,
  input  logic [BLK_ID_W-1:0]         wr_blk_id,
  input  ftq_meta_t                   wr_meta [BACKEND_FETCH_WIDTH],
  input  logic [FTQ_IDX_WIDTH-1:0]    comm_ptr,
  input  logic [FTQ_IDX_WIDTH-1:0]    rd_idx [COMMIT_WIDTH],
  input  logic [FTQ_OFFSET_WIDTH-1:0] rd_offset [COMMIT_WIDTH],
  output ftq_meta_t                   rd_meta [COMMIT_WIDTH],
  output logic [BLK_ID_W-1:0]         rd_blk_id [COMMIT_WIDTH]
);

  localparam int NB = 8;
  localparam int NL = FTQ_SIZE / NB;
  localparam int BW = $clog2(NB);
  localparam int LW = $clog2(NL);

  ftq_meta_entry_t wr_entry;
  always_comb begin
    wr_entry.blk_id = wr_blk_id;
    for (int s = 0; s < BACKEND_FETCH_WIDTH; s++) wr_entry.slots[s] = wr_meta[s];
  end

  ftq_meta_entry_t bank_q [NB][NL];
  always_ff @(posedge clk) begin
    if (wr_en) begin
      bank_q[wr_idx[BW-1:0]][wr_idx[FTQ_IDX_WIDTH-1:BW]] <= wr_entry;
    end
  end

  // 8-bank commit window anchored at registered comm_ptr (decouples from ROB commit_valid -> comm_ptr_d)
  ftq_meta_entry_t win [NB];
  always_comb begin
    logic [BW-1:0] hb;
    logic [LW-1:0] hl;
    hb = comm_ptr[BW-1:0];
    hl = comm_ptr[FTQ_IDX_WIDTH-1:BW];
    for (int b = 0; b < NB; b++) begin
      logic [LW-1:0] r;
      r      = (BW'(b) < hb) ? (hl + LW'(1)) : hl;
      win[b] = bank_q[b][r];
    end
  end

  // Ref: comb_commit_info (8-bank commit window guaranteed by Rob 8-bank guard)
  always_comb begin
    for (int p = 0; p < COMMIT_WIDTH; p++) begin
      ftq_meta_entry_t e;
      e            = win[rd_idx[p][BW-1:0]];
      rd_meta[p]   = e.slots[rd_offset[p]];
      rd_blk_id[p] = e.blk_id;
    end
  end

endmodule

`default_nettype wire
