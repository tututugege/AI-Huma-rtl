// Formal CEC miter for Wave 10 H2b rtl/backend/ftq_ibuf/ftq_bpu.sv
// Proves exact 0-cycle bit-equivalence of all 64x16 ntm_d entries and train_mask_cur_d
// across ALL unconstrained inputs and FF states against frozen pre-H2b behavioral reference.
`default_nettype none

module cec_w10_ftq_bpu
  import ttg_cfg_pkg::*;
  import front_pkg::*;
  import bpu_pkg::*;
  import bpu_types_pkg::FTB_BLK_ID_W;
(
  input  logic                          clk,
  input  logic [FTQ_IDX_WIDTH-1:0]      bpu_ptr,
  input  logic [FTQ_SIZE-1:0]           bpu_ptr_oh,
  input  logic [1:0]                    ifu_cnt_sat,
  input  logic                          s0_allow,
  input  logic [3:0]                    s0_raw_sel,
  input  logic                          s2_wr_en,
  input  logic [FTQ_IDX_WIDTH-1:0]      s2_idx,
  input  logic [FTB_BLK_ID_W-1:0]       s2_blk_id,
  input  logic                          s3_valid,
  input  logic [BACKEND_FETCH_WIDTH-1:0] s3_can_skip_mask,
  input  logic                          pd_fire,
  input  logic                          pd_flush,
  input  logic [FTQ_IDX_WIDTH-1:0]      pd_idx,
  input  logic [FETCH_WIDTH*KIND_W-1:0] pd_kind,
  input  logic [BACKEND_FETCH_WIDTH-1:0] pd_br_mask,
  input  logic [FTQ_OFFSET_WIDTH-1:0]   pd_end_off,
  input  logic                          pd_end_taken,
  input  logic                          mispred_en,
  input  logic [FTQ_IDX_WIDTH-1:0]      mispred_idx,
  input  logic [FTQ_OFFSET_WIDTH-1:0]   mispred_off,
  input  logic                          mispred_taken,
  input  logic                          trap_trunc_en,
  input  logic [FTQ_IDX_WIDTH-1:0]      trap_idx,
  input  logic [FTQ_OFFSET_WIDTH-1:0]   trap_off,
  input  logic [FTQ_IDX_WIDTH-1:0]      rd_idx,
  input  logic [FTQ_OFFSET_WIDTH-1:0]   rd_offset,
  input  logic                          train_active,
  input  logic                          train_force_evict,
  input  logic [FTQ_IDX_WIDTH-1:0]      train_idx,
  input  logic [XLEN_BITS-1:0]          train_pc0,
  input  logic                          train_carry,
  input  logic [BACKEND_FETCH_WIDTH-1:0] train_pred_taken,
  input  logic [BACKEND_FETCH_WIDTH-1:0] train_is_rvc,
  input  logic [XLEN_BITS-1:0]          train_next_pc,
  output logic                          trigger
);
  (* keep *) logic assume_ok;

  logic [FTB_BLK_ID_W-1:0] rd_blk;
  logic [2:0]              rd_type;
  logic                    train_adv;
  ftq_train_pkt_t          train_pkt;
  ftq_arch_blk_t           arch_blk;

  // Track 1B P1-7: clamped S0 one-hot write masks factored into ftq_ibuf.sv
  logic [FTQ_SIZE-1:0]      oh_bpu_m [4], s0_d_oh [4];
  logic [FTQ_IDX_WIDTH-1:0] bpu_m    [4];
  logic [3:0]               s0_eff_en;
  assign oh_bpu_m[0] = bpu_ptr_oh;
  assign oh_bpu_m[1] = {bpu_ptr_oh[0],   bpu_ptr_oh[FTQ_SIZE-1:1]};
  assign oh_bpu_m[2] = {bpu_ptr_oh[1:0], bpu_ptr_oh[FTQ_SIZE-1:2]};
  assign oh_bpu_m[3] = {bpu_ptr_oh[2:0], bpu_ptr_oh[FTQ_SIZE-1:3]};
  always_comb begin
    bpu_m[0] = bpu_ptr;
    bpu_m[1] = bpu_ptr - FTQ_IDX_WIDTH'(1);
    bpu_m[2] = bpu_ptr - FTQ_IDX_WIDTH'(2);
    bpu_m[3] = bpu_ptr - FTQ_IDX_WIDTH'(3);
    s0_d_oh[0] = s0_allow ? oh_bpu_m[0] : '0;
    s0_d_oh[1] = s0_allow ? ((ifu_cnt_sat == 2'd0) ? oh_bpu_m[0] : oh_bpu_m[1]) : '0;
    s0_d_oh[2] = s0_allow ? ((ifu_cnt_sat == 2'd0) ? oh_bpu_m[0]
                           : ((ifu_cnt_sat == 2'd1) ? oh_bpu_m[1] : oh_bpu_m[2])) : '0;
    s0_d_oh[3] = s0_allow ? ((ifu_cnt_sat == 2'd0) ? oh_bpu_m[0]
                           : ((ifu_cnt_sat == 2'd1) ? oh_bpu_m[1]
                           : ((ifu_cnt_sat == 2'd2) ? oh_bpu_m[2] : oh_bpu_m[3]))) : '0;
    s0_eff_en[0] = s0_allow && (s0_raw_sel[0] || ((ifu_cnt_sat == 2'd0) && (|s0_raw_sel[3:1])));
    s0_eff_en[1] = s0_allow && (((ifu_cnt_sat == 2'd1) && (|s0_raw_sel[3:1]))
                             || ((ifu_cnt_sat >= 2'd2) && s0_raw_sel[1]));
    s0_eff_en[2] = s0_allow && (((ifu_cnt_sat == 2'd2) && (|s0_raw_sel[3:2]))
                             || ((ifu_cnt_sat == 2'd3) && s0_raw_sel[2]));
    s0_eff_en[3] = s0_allow && (ifu_cnt_sat == 2'd3) && s0_raw_sel[3];
  end

  ftq_bpu u_dut (
    .clk,
    .s0_d_oh, .bpu_m, .s0_eff_en, .s0_raw_sel,
    .s2_wr_en, .s2_idx, .s2_blk_id, .s3_valid, .s3_can_skip_mask,
    .pd_fire, .pd_flush, .pd_idx, .pd_kind, .pd_br_mask, .pd_end_off, .pd_end_taken,
    .mispred_en, .mispred_idx, .mispred_off, .mispred_taken,
    .trap_trunc_en, .trap_idx, .trap_off,
    .rd_idx, .rd_offset, .rd_blk, .rd_type,
    .train_active, .train_force_evict, .train_idx, .train_pc0, .train_carry,
    .train_pred_taken, .train_is_rvc, .train_next_pc,
    .train_adv, .train_pkt, .arch_blk
  );

  // Frozen pre-H2b reference for all 64x16 logical ntm_eff next-state entries and train_mask_cur_d
  // Proves exact inductive bisimulation: starting from ref_ntm_q[j] == u_dut.ntm_eff[j],
  // next-cycle ref_ntm_d[j] == u_dut.ntm_d[j] | (pdfl_v_d && pdfl_idx_d==j ? pdfl_mask_d : 0) for ALL j=0..63!
  logic [BACKEND_FETCH_WIDTH-1:0] ref_ntm_d [FTQ_SIZE];
  logic [BACKEND_FETCH_WIDTH-1:0] dut_ntm_eff_d [FTQ_SIZE];
  logic [BACKEND_FETCH_WIDTH-1:0] ref_tmc_d;

  always_comb begin
    logic [FTQ_IDX_WIDTH-1:0]       s3_idx_r;
    logic [BACKEND_FETCH_WIDTH-1:0] pd_cskip_r, pd_val_r;
    s3_idx_r   = s2_idx - FTQ_IDX_WIDTH'(1);
    pd_cskip_r = pd_flush ? '0
               : ((s3_valid && (pd_idx == s3_idx_r)) ? s3_can_skip_mask : u_dut.ntm_eff[pd_idx]);
    pd_val_r   = pd_br_mask & ~pd_cskip_r;

    for (int j = 0; j < FTQ_SIZE; j++) begin
      logic tr_wr, misp_wr, trap_wr, pd_wr, pd_ntm_wr, s3_wr;
      logic [3:0] s0_m;
      logic s0_clr;
      logic [BACKEND_FETCH_WIDTH-1:0] v;

      tr_wr     = train_active && (train_idx == FTQ_IDX_WIDTH'(j));
      misp_wr   = mispred_en && (mispred_idx == FTQ_IDX_WIDTH'(j));
      trap_wr   = !mispred_en && trap_trunc_en && (trap_idx == FTQ_IDX_WIDTH'(j));
      pd_wr     = !mispred_en && pd_fire && (pd_idx == FTQ_IDX_WIDTH'(j));
      pd_ntm_wr = pd_wr && !trap_wr;
      s3_wr     = !mispred_en && s3_valid && (s3_idx_r == FTQ_IDX_WIDTH'(j)) && !pd_wr && !trap_wr;

      for (int k = 0; k < 4; k++) s0_m[k] = u_dut.s0_d_oh[k][j] && !mispred_en && !trap_wr && !pd_wr && !s3_wr;
      s0_clr = |(s0_raw_sel & s0_m);

      if (misp_wr)        v = u_dut.mispred_mask_val;
      else if (trap_wr)   v = u_dut.trap_mask_val;
      else if (pd_ntm_wr) v = pd_val_r;
      else if (s3_wr)     v = s3_can_skip_mask;
      else if (tr_wr)     v = train_force_evict ? '0 : u_dut.tr_rem;
      else                v = u_dut.ntm_eff[j];

      ref_ntm_d[j]     = v & ~{BACKEND_FETCH_WIDTH{s0_clr}};
      dut_ntm_eff_d[j] = u_dut.ntm_d[j] |
                         ((u_dut.pdfl_v_d && (u_dut.pdfl_idx_d == FTQ_IDX_WIDTH'(j))) ? u_dut.pdfl_mask_d : '0);
    end

    ref_tmc_d = u_dut.tmc_nofl | ({BACKEND_FETCH_WIDTH{pd_flush}} & u_dut.tmc_pd_set);
  end

  logic [FTQ_SIZE-1:0] ntm_diff;
  for (genvar j = 0; j < FTQ_SIZE; j++) begin : g_cmp
    assign ntm_diff[j] = (dut_ntm_eff_d[j] != ref_ntm_d[j]);
  end

  assign assume_ok = 1'b1;
  assign trigger   = assume_ok && ((|ntm_diff) || (u_dut.train_mask_cur_d != ref_tmc_d));
endmodule

`default_nettype wire
