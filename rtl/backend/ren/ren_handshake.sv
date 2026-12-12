// Ref: back-end/Ren.cpp  class Ren  Ren::comb_alloc (stall chain) and Ren::comb_fire (fire, ren2dec.ready)
`default_nettype none

// In-order stall using direct monotonic prefix feasibility (int_prefix_ok, fp_prefix_ok, log_prefix_ok):
// each prefix_ok[i] is monotonic non-increasing (1..10..0), so their bitwise AND directly yields unblocked[i]
// without ttg_first_set or binary subtraction, and first_blocked[k] = blocked[k] & ~blocked[k-1] is one-hot.
module ren_handshake
  import ttg_cfg_pkg::*;
  import ren_pkg::*;
#(
  parameter int N = DECODE_WIDTH
) (
  input  logic [N-1:0] inst_valid,
  input  logic [N-1:0] int_prefix_ok, // monotonic: popcount(int_req[i:0]) <= int_free_count
  input  logic [N-1:0] fp_prefix_ok,  // monotonic: popcount(fp_req[i:0])  <= fp_free_count
  input  logic [N-1:0] log_prefix_ok, // monotonic: popcount(inst_valid[i:0]) <= ren_log_free
  input  logic         walk_active,
  input  logic         s1_empty,
  input  logic         dis_ready,
  input  logic         flush,
  input  logic         mispred,
  output logic [N-1:0] out_valid,     // ren2dis.valid
  output logic [N-1:0] fire,
  output logic [N-1:0] first_blocked, // one-hot index of first blocked lane (0 if none blocked)
  output logic         s2_take_new,   // advance S1 -> S2
  output logic         ren2dec_ready  // accept next group from decode into S1
);

  logic [N-1:0] unblocked;
  logic [N-1:0] blocked;
  logic         s2_empty, all_unblocked;

  assign unblocked     = int_prefix_ok & fp_prefix_ok & log_prefix_ok;
  assign blocked       = ~unblocked;
  assign s2_empty      = (inst_valid == '0);
  assign all_unblocked = &(unblocked | ~inst_valid);

  assign first_blocked[0] = blocked[0];
  for (genvar i = 1; i < N; i++) begin : g_fb
    assign first_blocked[i] = blocked[i] & ~blocked[i-1];
  end

  for (genvar i = 0; i < N; i++) begin : g_slot
    assign out_valid[i] = inst_valid[i] & unblocked[i] & ~walk_active;
    assign fire[i]      = out_valid[i] & dis_ready;
  end

  // Late dis_ready factored past 8-bit prefix reduction
  assign s2_take_new   = (s2_empty | (dis_ready & all_unblocked)) & ~flush & ~mispred & ~walk_active;
  assign ren2dec_ready = (s1_empty | s2_take_new) & ~flush & ~mispred;

endmodule

`default_nettype wire
