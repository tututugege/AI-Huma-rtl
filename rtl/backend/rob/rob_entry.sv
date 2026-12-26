// Ref: back-end/Rob.cpp  class Rob  (one slot of entry[bank][line]; next-state of entry_1 over comb_commit..comb_flush)
`default_nettype none

module rob_entry
  import ttg_cfg_pkg::*;
  import rob_pkg::*;
#(
  parameter int NVIO = LSU_STA_COUNT
) (
  input  logic                      clk,
  input  logic                      rst_n,
  input  logic                      flush,            // Rob::comb_flush
  input  logic                      fire_we,          // Rob::comb_fire writes this slot
  input  rob_entry_t                fire_uop,
  input  logic                      fire_is_flush,    // pre-decoded rob_is_flush_inst(fire_uop)
  input  logic                      fire_is_alone,    // pre-decoded flush | fence | wfi of fire_uop
  input  logic                      fire_norm_ok0,    // pre-decoded complete && !alone of fire_uop
  input  logic                      commit_clr,       // Rob::comb_commit retires this slot
  input  logic                      branch_clr,       // Rob::comb_branch kills this slot (younger than redirect)
  input  logic                      mark_last,        // Rob::comb_branch: redirecting branch, set ftq_is_last
  input  logic [ROB_WB_WIDTH-1:0]   wb_hit,           // pre-decoded bank*line match per write-back port
  input  rob_event_t                wb_ev [ROB_WB_WIDTH],
  input  logic [NVIO-1:0]           vio_valid,        // late valid bit per RAW / S6a Hi-ovf violation port
  input  logic [NVIO-1:0]           vio_idx_hit,      // pre-decoded bank*line match per violation port
  input  logic [NVIO-1:0]           vio_flag,         // rob_flag per violation port
  output rob_entry_t                entry_uop,
  output logic                      entry_is_flush,
  output logic                      entry_is_alone,
  output logic                      entry_norm_ok0
);

  logic       valid_q, valid_d;
  logic       is_flush_q, is_flush_d;
  logic       is_alone_q, is_alone_d;
  logic       norm_ok0_q, norm_ok0_d;
  rob_entry_t uop_q, uop_d;

  // Ref: Rob::comb_complete / comb_branch / comb_fire (uop payload + 3-bit pre-decoded commit/stall mirrors)
  always_comb begin
    logic [NVIO-1:0]          vio_pre_hit;
    logic                     vio_hit_any;
    logic                     wb_sets_flush;
    logic                     is_flush_wb, is_alone_wb;
    rob_entry_t               uop_wb;
    uop_wb        = uop_q;
    wb_sets_flush = 1'b0;
    // write-backs are applied in ascending port order, like the for (i < ROB_WB_WIDTH) loop; no valid check on purpose
    for (int p = 0; p < ROB_WB_WIDTH; p++) begin
      if (wb_hit[p]) begin
        uop_wb        = rob_apply_event(uop_wb, wb_ev[p]);
        wb_sets_flush = wb_sets_flush | wb_ev[p].sets_flush | (uop_q.fs_need & wb_ev[p].fs_off);
      end
    end
    for (int v = 0; v < NVIO; v++) begin
      vio_pre_hit[v] = vio_idx_hit[v] && valid_q && (vio_flag[v] == uop_q.rob_flag);
    end
    vio_hit_any = |(vio_valid & vio_pre_hit);
    if (vio_hit_any) uop_wb.flush_self  = 1'b1;
    if (mark_last)   uop_wb.ftq_is_last = 1'b1;
    is_flush_wb = is_flush_q | wb_sets_flush | vio_hit_any;
    is_alone_wb = is_alone_q | wb_sets_flush | vio_hit_any;
    if (fire_we) begin
      uop_d      = fire_uop;
      is_flush_d = fire_is_flush;
      is_alone_d = fire_is_alone;
      norm_ok0_d = fire_norm_ok0;
    end else begin
      uop_d      = uop_wb;
      is_flush_d = is_flush_wb;
      is_alone_d = is_alone_wb;
      norm_ok0_d = (uop_wb.pend_mask == '0) && !is_alone_wb;
    end
  end

  // Ref: Rob::comb_commit (clear) -> comb_branch (clear) -> comb_fire (set) -> comb_flush (clear): last writer wins
  always_comb begin
    valid_d = valid_q;
    if (commit_clr) valid_d = 1'b0;
    if (branch_clr) valid_d = 1'b0;
    if (fire_we) valid_d = 1'b1;
    if (flush) valid_d = 1'b0;
  end

  // Ref: Rob::seq
  always_ff @(posedge clk) begin
    if (!rst_n) begin
      valid_q    <= 1'b0;
      is_flush_q <= 1'b0;
      is_alone_q <= 1'b0;
      norm_ok0_q <= 1'b1;
      uop_q      <= '0;
    end else begin
      valid_q    <= valid_d;
      is_flush_q <= is_flush_d;
      is_alone_q <= is_alone_d;
      norm_ok0_q <= norm_ok0_d;
      uop_q      <= uop_d;
    end
  end

  assign entry_uop      = uop_q;
  assign entry_is_flush = is_flush_q;
  assign entry_is_alone = is_alone_q;
  assign entry_norm_ok0 = norm_ok0_q;

`ifndef SYNTHESIS
  assert property (@(posedge clk) disable iff (!rst_n)
    is_flush_q == rob_is_flush_inst(uop_q));
  assert property (@(posedge clk) disable iff (!rst_n)
    is_alone_q == (rob_is_flush_inst(uop_q) || rob_is_fence_inst(uop_q) || rob_is_wfi(uop_q)));
  assert property (@(posedge clk) disable iff (!rst_n)
    norm_ok0_q == (rob_is_complete(uop_q) && !is_alone_q));
`endif

endmodule

`default_nettype wire
