// Ref: front-end/BPU/BPU_pipe.h  BpuPipe::comb (Unified S3 Late-Override history/RAS/PC command)
`default_nettype none

module bpu_cmd import ttg_cfg_pkg::*; import bpu_pkg::*; import bpu_stage_pkg::*; (
  input  logic                 refetch,
  input  logic                 pd_restore,
  input  logic                 rep_ok,
  input  logic                 ovr,
  input  logic                 sc_ovr,
  /* verilator lint_off UNUSEDSIGNAL */
  input  ck_t                  r1_ck,
  input  ck_t                  s3_ck,
  /* verilator lint_on UNUSEDSIGNAL */
  input  logic                 issue,
  input  logic                 rf_s0_go,
  input  logic [XLEN_BITS-1:0] pc,
  input  logic [XLEN_BITS-1:0] refetch_address,
  /* verilator lint_off UNUSEDSIGNAL */
  input  pred_t                g0,
  input  pred_t                g0_rf,
  input  pred_t                fin,
  input  pred_t                sc_fin,
  input  ck_t                  pd_ck,
  /* verilator lint_on UNUSEDSIGNAL */
  input  logic                 pd_hn,
  input  logic [HSYM_W-1:0]    pd_hbits,
  input  logic [1:0]           pd_ras_op,
  input  logic [XLEN_BITS-1:0] pd_ras_val,
  /* verilator lint_off UNUSEDSIGNAL */
  input  ck_t                  rf_ck_rec,
  /* verilator lint_on UNUSEDSIGNAL */
  input  logic [2:0]           rf_type,
  input  logic [XLEN_BITS-1:0] rf_pc,
  input  logic                 rf_is_rvc,
  // !refetch && !issue restore command (S3 or S2 override: ob checkpoint + corrected prediction)
  output logic [1:0]           h_mode,
  output hist_ck_t             h_ck,
  output logic                 h_push_en,
  output logic [HSYM_W-1:0]    h_push_bits,
  output logic [1:0]           r_mode,
  output ras_ck_t              r_ck,
  output logic [1:0]           r_op,
  output logic [XLEN_BITS-1:0] r_val,
  output logic [XLEN_BITS-1:0] pc_d,
  // refetch-only restore command
  output logic [1:0]           hr_mode,
  output hist_ck_t             hr_ck,
  output logic                 hr_push_n,
  output logic [HSYM_W-1:0]    hr_push_bits,
  output logic [1:0]           rr_mode,
  output ras_ck_t              rr_ck,
  output logic [1:0]           rr_op,
  output logic [XLEN_BITS-1:0] rr_val
);

  localparam logic [1:0] M_HOLD = 2'd0;
  localparam logic [1:0] M_CK   = 2'd2;
  localparam logic [1:0] M_ARCH = 2'd3;

  logic                 rf_taken;
  logic [XLEN_BITS-1:0] rf_pc_next;

  always_comb begin
    rf_pc_next = rf_pc + (rf_is_rvc ? XLEN_BITS'(2) : XLEN_BITS'(4));
    rf_taken   = (rf_type == BR_DIRECT) ? (refetch_address != rf_pc_next) : 1'b1;
  end

  always_comb begin
    /* verilator lint_off UNUSEDSIGNAL */
    ck_t   ob_ck;
    pred_t ovr_pred;
    /* verilator lint_on UNUSEDSIGNAL */
    ob_ck       = sc_ovr ? s3_ck  : r1_ck;
    ovr_pred    = sc_ovr ? sc_fin : fin;

    h_mode      = ovr ? M_CK : M_HOLD;
    h_ck        = ob_ck.h;
    h_push_en   = ovr && ovr_pred.taken;
    h_push_bits = ovr_pred.hbits;

    r_mode      = ovr ? M_CK : M_HOLD;
    r_ck        = ob_ck.r;
    r_op        = ovr ? ovr_pred.ras_op : 2'd0;
    r_val       = ovr_pred.ras_val;
  end

  always_comb begin
    if (rf_s0_go)     pc_d = g0_rf.next;
    else if (refetch) pc_d = refetch_address;
    else if (ovr)     pc_d = sc_ovr ? sc_fin.next : fin.next;
    else if (issue)   pc_d = g0.next;
    else              pc_d = pc;
  end

  // Decouple rep_ok from hr_ck/rr_ck/payload: u_r1_ck and s_d1_ck run in parallel with rep_ok;
  // rep_ok only selects M_CK vs M_ARCH at the final mux inside bpu_spec.
  always_comb begin
    hr_mode      = (pd_restore || rep_ok) ? M_CK : M_ARCH;
    rr_mode      = (pd_restore || rep_ok) ? M_CK : M_ARCH;
    hr_ck        = pd_restore ? pd_ck.h : rf_ck_rec.h;
    hr_push_n    = pd_restore ? pd_hn : rf_taken;
    hr_push_bits = pd_restore ? pd_hbits : hsym_of(rf_pc, refetch_address);
    rr_ck        = pd_restore ? pd_ck.r : rf_ck_rec.r;
    rr_op        = pd_restore ? pd_ras_op
                              : ((rf_type == BR_CALL || rf_type == BR_ICALL) ? 2'd1
                                 : (rf_type == BR_RET) ? 2'd2 : 2'd0);
    rr_val       = pd_restore ? pd_ras_val : rf_pc_next;
  end

endmodule
`default_nettype wire
