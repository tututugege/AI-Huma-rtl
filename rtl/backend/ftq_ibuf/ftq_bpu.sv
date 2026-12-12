// Ref: back-end/PreIduQueue.cpp  ftq_train_meta_fifo[].meta.blk_id (block ID written at S2 + branch kind written at PD)
`default_nettype none

module ftq_bpu import ttg_cfg_pkg::*; import front_pkg::KIND_W; import bpu_types_pkg::FTB_BLK_ID_W; (
  input  logic                        clk,
  // S2 write port (at s2_idx)
  input  logic                        s2_wr_en,
  input  logic [FTQ_IDX_WIDTH-1:0]    s2_idx,
  input  logic [FTB_BLK_ID_W-1:0]     s2_blk_id,
  // PD write port (at pd_idx)
  input  logic                        pd_fire,
  input  logic [FTQ_IDX_WIDTH-1:0]    pd_idx,
  input  logic [FETCH_WIDTH*KIND_W-1:0] pd_kind,
  // Mispredict lookup port
  input  logic [FTQ_IDX_WIDTH-1:0]    rd_idx,
  input  logic [FTQ_OFFSET_WIDTH-1:0] rd_offset,
  output logic [FTB_BLK_ID_W-1:0]     rd_blk,
  output logic [2:0]                  rd_type
);

  logic [FTB_BLK_ID_W-1:0]          id_q   [FTQ_SIZE];
  logic [FETCH_WIDTH*KIND_W-1:0]    kind_q [FTQ_SIZE];

  logic [FETCH_WIDTH*KIND_W-1:0]    kind_r;

  always_comb begin
    kind_r  = kind_q[rd_idx];
    rd_blk  = id_q[rd_idx];
    rd_type = '0;
    for (int s = 0; s < FETCH_WIDTH; s++) begin
      if (rd_offset == FTQ_OFFSET_WIDTH'(s)) rd_type = kind_r[s * KIND_W +: KIND_W];
    end
  end

  always_ff @(posedge clk) begin
    if (s2_wr_en) id_q[s2_idx]   <= s2_blk_id;
    if (pd_fire)  kind_q[pd_idx] <= pd_kind;
  end

endmodule

`default_nettype wire
