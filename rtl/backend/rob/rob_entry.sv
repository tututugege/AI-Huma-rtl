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
  input  rob_wb_ev_t                wb_ev,            // factored subset WB events (LD=4, STA=3, FP/I2F=5)
  input  logic                      fs_off,           // scalar committed mstatus.FS == Off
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
  // Factored by actual producer subsets (commutative OR/AND-NOT semantics):
  //   - pend_mask[0/1/2]: G0 (ALU/LD/FP), G1 (STA), G2 (STD)
  //   - pf_load/ma_load:   LD ports only (4)
  //   - pf_store/ma_store: LD + STA ports only (7)
  //   - illegal/fflags:    FP + I2F ports only (5)
  //   - fs_off illegal:    single scalar fs_off gated by (uop_q.fs_need & |wb_hit)
  always_comb begin
    logic [NVIO-1:0]              vio_pre_hit;
    logic                         vio_hit_any;
    logic [CPLT_W-1:0]            clr_mask;
    logic [LSU_LOAD_WB_WIDTH-1:0] ld_hit;
    logic [LSU_STA_COUNT-1:0]     sta_hit;
    logic [ROB_FP_EV_NUM-1:0]     fp_hit;
    logic                         wb_pf_load, wb_pf_store, wb_ma_load, wb_ma_store;
    logic                         wb_fp_ill, wb_fs_ill, wb_sets_flush;
    logic [4:0]                   wb_fflags;
    logic                         is_flush_wb, is_alone_wb;
    rob_entry_t                   uop_wb;

    clr_mask = '0;
    for (int p = 0; p < ROB_WB_WIDTH; p++) begin
      if (wb_hit[p]) clr_mask = clr_mask | rob_port_cplt_bit(p);
    end

    ld_hit  = wb_hit[ROB_WB_LD_BASE  +: LSU_LOAD_WB_WIDTH];
    sta_hit = wb_hit[ROB_WB_STA_BASE +: LSU_STA_COUNT];
    for (int k = 0; k < ROB_FP_EV_NUM; k++) begin
      fp_hit[k] = wb_hit[rob_fp_ev_port(k)];
    end

    wb_pf_load  = |(ld_hit  & wb_ev.ld_pf_load);
    wb_ma_load  = |(ld_hit  & wb_ev.ld_ma_load);
    wb_pf_store = |(ld_hit  & wb_ev.ld_pf_store) | |(sta_hit & wb_ev.sta_pf_store);
    wb_ma_store = |(ld_hit  & wb_ev.ld_ma_store) | |(sta_hit & wb_ev.sta_ma_store);
    wb_fp_ill   = |(fp_hit  & wb_ev.fp_illegal);
    wb_fs_ill   = (|wb_hit) & uop_q.fs_need & fs_off;
    wb_fflags   = '0;
    for (int k = 0; k < ROB_FP_EV_NUM; k++) begin
      if (fp_hit[k]) wb_fflags = wb_fflags | wb_ev.fp_fflags[k];
    end
    wb_sets_flush = wb_pf_load | wb_pf_store | wb_ma_load | wb_ma_store | wb_fp_ill | wb_fs_ill;

    uop_wb              = uop_q;
    uop_wb.pend_mask    = uop_q.pend_mask & ~clr_mask;
    uop_wb.pf_load      = uop_q.pf_load | wb_pf_load;
    uop_wb.pf_store     = uop_q.pf_store | wb_pf_store;
    uop_wb.ma_load      = uop_q.ma_load | wb_ma_load;
    uop_wb.ma_store     = uop_q.ma_store | wb_ma_store;
    uop_wb.illegal_inst = uop_q.illegal_inst | wb_fp_ill | wb_fs_ill;
    uop_wb.fflags       = uop_q.fflags | wb_fflags;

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
