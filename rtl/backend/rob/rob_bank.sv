// Ref: back-end/Rob.cpp  class Rob  (one bank of ROB_LINE_NUM entries + local 32:1 one-hot read mux)
`default_nettype none

module rob_bank
  import ttg_cfg_pkg::*;
  import rob_pkg::*;
  import ftq_ibuf_pkg::FTQ_PC_BANKS;
#(
  parameter int NVIO = LSU_STA_COUNT
) (
  input  logic                       clk,
  input  logic                       rst_n,
  input  logic                       flush,
  // enqueue
  input  logic                       bank_we,
  input  logic [ROB_LINE_IDX_W-1:0]  bank_line,
  input  rob_entry_t                 bank_uop,
  input  logic                       bank_fire_is_flush,
  input  logic                       bank_fire_is_alone,
  input  logic                       bank_fire_norm_ok0,
  // commit / read
  input  logic                       bank_clr,
  input  logic [ROB_LINE_NUM-1:0]    rd_onehot,
  input  logic [$clog2(FTQ_PC_BANKS)-1:0]                ftq_head_lo,
  input  logic [FTQ_IDX_WIDTH-$clog2(FTQ_PC_BANKS)-1:0]  ftq_head_hi,
  input  logic [FTQ_IDX_WIDTH-$clog2(FTQ_PC_BANKS)-1:0]  ftq_head_hi_p1,
  // branch recovery
  input  logic                       dec_mispred,
  input  logic                       recover,
  input  logic                       br_wrap,
  input  logic                       head_bank_lt,
  input  logic                       redir_bank_gt,
  input  logic                       redir_bank_eq,
  input  logic [ROB_LINE_NUM-1:0]    head_line_lt,
  input  logic [ROB_LINE_NUM-1:0]    head_line_eq,
  input  logic [ROB_LINE_NUM-1:0]    redir_line_gt,
  input  logic [ROB_LINE_NUM-1:0]    redir_line_eq,
  // write-back & RAW violation
  input  logic [ROB_WB_WIDTH-1:0]    wb_bank_hit,
  input  logic [ROB_LINE_NUM-1:0]    wb_line_oh [ROB_WB_WIDTH],
  input  rob_wb_ev_t                 wb_ev,
  input  logic                       fs_off,
  input  logic [NVIO-1:0]            vio_valid,
  input  logic [NVIO-1:0]            vio_bank_hit,
  input  logic [ROB_LINE_NUM-1:0]    vio_line_oh [NVIO],
  input  logic [NVIO-1:0]            vio_flag,
  // read output (selected window entry of this bank + 1-bit fast commit/stall flags)
  output logic [ROB_ENTRY_W-1:0]     bank_bits,
  output logic                       bank_flush,
  output logic                       bank_alone,
  output logic                       bank_norm_ok0,
  output logic                       bank_norm_ok
);

  localparam int NL         = ROB_LINE_NUM;
  localparam int LW         = ROB_LINE_IDX_W;
  localparam int SLOTW      = ROB_ENTRY_W;
  localparam int FTQ_BANK_W = $clog2(FTQ_PC_BANKS);

  logic [SLOTW-1:0] slot_bits [NL];
  logic [NL-1:0]    bank_line_oh;
  logic [NL-1:0]    slot_is_flush, slot_is_alone, slot_norm_ok0, slot_ftq_ok;

  // Pre-decode bank_line (pure FF from tail_tag_q) so late bank_we only gates a single AND2 per line
  always_comb begin
    for (int l = 0; l < NL; l++) bank_line_oh[l] = (bank_line == LW'(l));
  end

  for (genvar l = 0; l < NL; l++) begin : g_line
    logic                     lt_h, gt_r, is_younger;
    logic                     clr_commit, clr_branch, mark;
    logic [ROB_WB_WIDTH-1:0]  wb_hit;
    logic [NVIO-1:0]          vio_hit;
    rob_entry_t               slot_uop;

    // committed: window slot (b - head) mod 8 of the line that this bank reads
    assign clr_commit = bank_clr && rd_onehot[l];
    assign lt_h       = head_line_lt[l] || (head_line_eq[l] && head_bank_lt);
    assign gt_r       = redir_line_gt[l] || (redir_line_eq[l] && redir_bank_gt);
    assign is_younger = br_wrap ? (lt_h && gt_r) : (lt_h || gt_r);
    // flush overrides branch_clr inside rob_entry, so gating with dec_mispred alone is bit-exact
    assign clr_branch = dec_mispred && is_younger;
    assign mark       = recover && redir_bank_eq && redir_line_eq[l];

    for (genvar p = 0; p < ROB_WB_WIDTH; p++) begin : g_wbh
      assign wb_hit[p] = wb_bank_hit[p] && wb_line_oh[p][l];
    end
    for (genvar v = 0; v < NVIO; v++) begin : g_vioh
      assign vio_hit[v] = vio_bank_hit[v] && vio_line_oh[v][l];
    end

    rob_entry #(.NVIO(NVIO)) u_entry (
      .clk(clk), .rst_n(rst_n), .flush(flush),
      .fire_we(bank_we && bank_line_oh[l]), .fire_uop(bank_uop),
      .fire_is_flush(bank_fire_is_flush), .fire_is_alone(bank_fire_is_alone),
      .fire_norm_ok0(bank_fire_norm_ok0),
      .commit_clr(clr_commit), .branch_clr(clr_branch), .mark_last(mark),
      .wb_hit(wb_hit), .wb_ev(wb_ev), .fs_off(fs_off),
      .vio_valid(vio_valid), .vio_idx_hit(vio_hit), .vio_flag(vio_flag),
      .entry_uop(slot_uop),
      .entry_is_flush(slot_is_flush[l]),
      .entry_is_alone(slot_is_alone[l]),
      .entry_norm_ok0(slot_norm_ok0[l])
    );
    assign slot_bits[l]   = slot_uop;
    // Compute 6-bit FTQ window check per slot in parallel with rd_onehot_q (cuts 4-5 lv off rd_onehot_q -> ok[k])
    assign slot_ftq_ok[l] = (slot_uop.ftq_idx[FTQ_BANK_W-1:0] < ftq_head_lo)
                          ? (slot_uop.ftq_idx[FTQ_IDX_WIDTH-1:FTQ_BANK_W] == ftq_head_hi_p1)
                          : (slot_uop.ftq_idx[FTQ_IDX_WIDTH-1:FTQ_BANK_W] == ftq_head_hi);
  end

  ttg_onehot_mux #(.N(NL), .W(SLOTW)) u_rd_mux (.sel(rd_onehot), .data(slot_bits), .out(bank_bits));
  assign bank_flush    = |(rd_onehot & slot_is_flush);
  assign bank_alone    = |(rd_onehot & slot_is_alone);
  assign bank_norm_ok0 = |(rd_onehot & slot_norm_ok0);
  assign bank_norm_ok  = |(rd_onehot & slot_norm_ok0 & slot_ftq_ok);

endmodule

`default_nettype wire
