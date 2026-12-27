// Ref: back-end/Isu.cpp  Isu::comb_calc_latency_next / comb_flush (fp_wake_slots)
`default_nettype none

// Countdown wake-up slots of one FP-capable issue port: at most one request per cycle goes into the first free slot.
module isu_wake_iter
  import ttg_cfg_pkg::*;
  import isu_pkg::*, ttg_util_pkg::ttg_rob_younger;
#(
  parameter int SLOTS = 2,
  parameter int CW    = COUNT_W,
  parameter int CN_W  = LSU_LDU_COUNT
) (
  input  logic                     clk,
  input  logic                     rst_n,
  input  logic                     req_valid,
  input  logic [PRF_IDX_WIDTH-1:0] req_preg,
  input  logic [ROB_IDX_WIDTH-1:0] req_rob_idx,
  input  logic                     req_rob_flag,
  input  logic [CW-1:0]            req_countdown,
  input  logic [CN_W-1:0]          req_spec_mask,
  input  logic [CN_W-1:0]          cn_port_mask,
  input  logic                     flush_all,
  input  logic                     flush_br,
  input  logic [ROB_IDX_WIDTH-1:0] flush_rob_idx,
  input  logic                     flush_rob_flag,
  output logic [SLOTS-1:0]         wake_valid,
  output logic [PRF_IDX_WIDTH-1:0] wake_preg [SLOTS],
  // T-1 lookahead signals for pre-decoded registered wakeup bitmap (strictly 0-cycle):
  // due_mask/due_rf_park/wake_preg (= preg_q) are pure FF; due_early_ok excludes late rf_cancel.
  output logic [SLOTS-1:0]         due_mask,
  output logic [SLOTS-1:0]         due_early_ok,
  output logic [SLOTS-1:0]         due_rf_park
);

  localparam int RPW = 1 + ROB_IDX_WIDTH;

  logic [SLOTS-1:0] slot_free;
  logic [SLOTS-1:0] alloc_slot;
  logic             req_killed;

  assign req_killed = flush_br && ttg_rob_younger(req_rob_idx, req_rob_flag, flush_rob_idx, flush_rob_flag);

  logic [SLOTS-1:0] first_free;
  /* verilator lint_off UNUSEDSIGNAL */   // waiver: the slots cannot overflow (isu_wake_src sizes them)
  logic             any_free;
  /* verilator lint_on UNUSEDSIGNAL */
  ttg_first_set #(.N(SLOTS)) u_first (.req(slot_free), .onehot(first_free), .any(any_free));
  assign alloc_slot = req_valid ? first_free : '0;

  for (genvar j = 0; j < SLOTS; j++) begin : g_slot
    logic                     valid_q, valid_d;
    logic                     wake_v_q, wake_v_d;
    logic [CW-1:0]            count_q, count_d;
    logic [PRF_IDX_WIDTH-1:0] preg_q, preg_d;
    logic [RPW-1:0]           rptr_q, rptr_d;
    logic [CN_W-1:0]          spec_mask_q, spec_mask_d;
    logic                     counting;
    logic                     old_killed, lsu_cancelled, rf_cancelled, spec_cancelled;
    logic                     slot_due, slot_early_ok;

    assign counting       = valid_q && (count_q != '0);
    assign slot_free[j]   = !counting;
    assign old_killed     = flush_br && ttg_rob_younger(rptr_q[ROB_IDX_WIDTH-1:0], rptr_q[ROB_IDX_WIDTH],
                                                        flush_rob_idx, flush_rob_flag);
    assign lsu_cancelled  = |(spec_mask_q[CN_W-2:0] & cn_port_mask[CN_W-2:0]);
    assign rf_cancelled   = spec_mask_q[CN_W-1] && cn_port_mask[CN_W-1];
    assign spec_cancelled = lsu_cancelled || rf_cancelled;
    assign slot_due       = counting && (count_q == CW'(1));
    assign slot_early_ok  = slot_due && !old_killed && !lsu_cancelled && !flush_all;

    always_comb begin
      valid_d     = (req_valid && !req_killed && !flush_all && alloc_slot[j]) ||
                    (counting && !old_killed && !spec_cancelled && !flush_all);
      wake_v_d    = slot_early_ok && !rf_cancelled;
      count_d     = slot_free[j] ? req_countdown : (count_q - CW'(1));
      preg_d      = slot_free[j] ? req_preg : preg_q;
      rptr_d      = slot_free[j] ? {req_rob_flag, req_rob_idx} : rptr_q;
      spec_mask_d = slot_free[j] ? req_spec_mask : '0;
    end

    always_ff @(posedge clk) begin
      if (!rst_n) begin
        valid_q     <= 1'b0;
        wake_v_q    <= 1'b0;
        count_q     <= '0;
        preg_q      <= '0;
        rptr_q      <= '0;
        spec_mask_q <= '0;
      end else begin
        valid_q     <= valid_d;
        wake_v_q    <= wake_v_d;
        count_q     <= count_d;
        preg_q      <= preg_d;
        rptr_q      <= rptr_d;
        spec_mask_q <= spec_mask_d;
      end
    end

    assign wake_valid[j]   = wake_v_q;
    assign wake_preg[j]    = preg_q;
    assign due_mask[j]     = slot_due;
    assign due_early_ok[j] = slot_early_ok;
    assign due_rf_park[j]  = spec_mask_q[CN_W-1];
  end

`ifndef SYNTHESIS
  always_ff @(posedge clk) begin
    if (rst_n && req_valid && (req_countdown == '0))
      $error("[isu_wake_iter] req_countdown == 0 unsupported with registered wake_v_q");
  end
`endif

endmodule

`default_nettype wire
