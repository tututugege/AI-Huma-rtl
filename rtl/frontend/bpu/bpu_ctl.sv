// Ref: front-end/BPU/BPU_pipe.h  BpuPipe::decide, eff_hold_n, comb (Unified S3 Late-Override 1-Taken BPU)
`default_nettype none

module bpu_ctl import ttg_cfg_pkg::*; import bpu_pkg::*; import bpu_stage_pkg::*; (
  input  logic       refetch,
  input  logic       refetch_pd,
  input  logic       rep_ok_in,          // internal rec_q[256] matched rf_blk / epoch / pc
  input  logic       rf_wb_conflict,     // EXP-118 wbp: u_ftb1 WB bank == refetch_address bank
  input  logic       pd_valid,
  input  logic       pd_flush,
  input  logic       pdq_have,
  input  logic       icache_read_ready,
  /* verilator lint_off UNUSEDSIGNAL */
  input  blk_t       r0,
  input  blk_t       r1,
  input  logic       fin_diff,           // pre-evaluated pred_differs(fin, r1.g) from bpu_eval (Cut A2)
  input  logic       sc_ovr,             // pure-FF S3 override (higher priority than S2 d_valid / s2_ovr)
  /* verilator lint_on UNUSEDSIGNAL */
  output logic       d_valid,
  output logic       s2_ovr,
  output logic       sc_patch,
  output logic       ovr,
  output logic [1:0] squash_n,
  output logic [1:0] hold_n,
  output logic       issue,
  output logic       rf_s0_go,
  output logic       s0_go,
  output logic       pd_restore,
  output logic       rep_ok
);

  // S3 late-override has priority over S2: sc_patch patches FTQ[(s2_ptr-1)&63] & squashes r1+r0 (0..2 blocks);
  // otherwise S2 evaluates r1 and s2_ovr squashes r0 (0..1 block).
  always_comb begin
    sc_patch  = sc_ovr && !refetch;
    d_valid   = r1.valid && !refetch && !sc_patch;
    s2_ovr    = d_valid && fin_diff;
    ovr       = sc_patch || s2_ovr;
    squash_n  = sc_patch ? ({1'b0, r1.valid} + {1'b0, r0.valid}) : {1'b0, s2_ovr && r0.valid};
    // Direct 2-gate hold_n (exact match to max(squash_n, base_hold) on sc_patch; decouples override_squash_n!)
    hold_n[1] = sc_patch && r1.valid && r0.valid;
    hold_n[0] = sc_patch ? (r1.valid ^ r0.valid) : (r0.valid && r0.sq);
  end

  // EXP-118 full_wbp (C2a+ 28b): same-cycle refetch S0 issue whenever !refetch_pd & !rf_wb_conflict & ready
  always_comb begin
    issue    = !refetch && !ovr && icache_read_ready;
    rf_s0_go = refetch && !refetch_pd && !rf_wb_conflict && icache_read_ready;
    s0_go    = issue || rf_s0_go;
  end

  // Refetch priority: pd_restore > backend repair > arch rollback
  always_comb begin
    pd_restore = refetch && refetch_pd && pd_valid && pd_flush && pdq_have;
    rep_ok     = refetch && !pd_restore && rep_ok_in;
  end

endmodule

`default_nettype wire
