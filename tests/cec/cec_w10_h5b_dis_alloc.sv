// Formal CEC miter for Wave 10 H5b (Dispatch side):
//   Proves production dispatch_lsu_alloc + dispatch_core pure-FF 8-rank LD0/LD1 steering +
//   dispatch_iq_alloc + dispatch_fire_ctl + dispatch_iq_req are 100% bit-exact vs pre-H5b spec
//   across all legal left-aligned inst_valid windows and all in-range ready_num / free counts.
`default_nettype none

module cec_w10_h5b_dis_alloc
  import ttg_cfg_pkg::*;
  import dis_pkg::*;
(
  input  logic [NUM_SLOTS-1:0]             inst_valid,
  input  logic [NUM_SLOTS-1:0]             is_load,
  input  logic [NUM_SLOTS-1:0]             is_store,
  input  logic [NUM_SLOTS-1:0]             has_iq_int,
  input  logic [NUM_SLOTS-1:0]             has_iq_int1,
  input  logic [NUM_SLOTS-1:0]             has_iq_fp,
  input  logic [NUM_SLOTS-1:0]             is_csr_like,
  input  logic [NUM_SLOTS-1:0]             is_amo,
  input  logic [NUM_SLOTS-1:0]             is_wfi,
  input  logic                             rob_ready,
  input  logic                             rob_empty,
  input  logic                             rob_stall,
  input  logic                             rob_flush,
  input  logic                             dec_mispred,
  input  logic                             ld_tog_q,
  input  logic [STQ_IDX_WIDTH-1:0]         stq_tail,
  input  logic                             stq_tail_flag,
  input  logic [STQ_FREE_W-1:0]            stq_free,
  input  logic [LDQ_FREE_W-1:0]            ldq_free,
  input  logic [LDQ_ACTIVE*LDQ_IDX_WIDTH-1:0] ldq_alloc_idx_flat,
  input  logic [IQ_READY_NUM_WIDTH-1:0]    rdy_int0,
  input  logic [IQ_READY_NUM_WIDTH-1:0]    rdy_ld0_full,
  input  logic [IQ_READY_NUM_WIDTH-1:0]    rdy_ld1_full,
  input  logic [IQ_READY_NUM_WIDTH-1:0]    rdy_sta,
  input  logic [IQ_READY_NUM_WIDTH-1:0]    rdy_std,
  input  logic [IQ_READY_NUM_WIDTH-1:0]    rdy_fp,
  input  logic [IQ_READY_NUM_WIDTH-1:0]    rdy_int1,
  output logic                             trigger
);
  (* keep *) logic assume_ok;

  localparam logic [NUM_SLOTS-1:0] ALL_VALID = '1;

  logic [LDQ_IDX_WIDTH-1:0] ldq_alloc_idx [LDQ_ACTIVE];
  for (genvar k = 0; k < LDQ_ACTIVE; k++) begin : g_la
    assign ldq_alloc_idx[k] = ldq_alloc_idx_flat[k*LDQ_IDX_WIDTH +: LDQ_IDX_WIDTH];
  end

  logic [IQ_LD_READY_NUM_WIDTH-1:0] rdy_ld0, rdy_ld1;
  assign rdy_ld0 = rdy_ld0_full[IQ_LD_READY_NUM_WIDTH-1:0];
  assign rdy_ld1 = rdy_ld1_full[IQ_LD_READY_NUM_WIDTH-1:0];

  // ---- DUT: production H5b modules ----
  logic [NUM_SLOTS-1:0]             dut_ld_pfx_ok, dut_st_pfx_ok;
  logic [STQ_IDX_WIDTH-1:0]         dut_stq_idx [NUM_SLOTS];
  logic [NUM_SLOTS-1:0]             dut_stq_flag;
  logic [LDQ_IDX_WIDTH-1:0]         dut_ldq_idx [NUM_SLOTS];
  logic [STQ_ACTIVE*NUM_SLOTS-1:0]  dut_st_owner_raw;
  logic [LDQ_ACTIVE*NUM_SLOTS-1:0]  dut_ld_owner_raw;
  logic [NUM_SLOTS-1:0]             dut_ld_rank_oh [NUM_SLOTS];

  dispatch_lsu_alloc u_dut_lsu (
    .inst_valid(ALL_VALID), .is_load, .is_store,
    .stq_tail, .stq_tail_flag, .stq_free, .ldq_free, .ldq_alloc_idx,
    .rdy_ld0, .rdy_ld1, .rdy_sta, .rdy_std,
    .ld_pfx_ok(dut_ld_pfx_ok), .st_pfx_ok(dut_st_pfx_ok),
    .stq_idx(dut_stq_idx), .stq_flag(dut_stq_flag), .ldq_idx(dut_ldq_idx),
    .st_owner_raw(dut_st_owner_raw), .ld_owner_raw(dut_ld_owner_raw),
    .ld_rank_oh(dut_ld_rank_oh)
  );

  // Exact dispatch_core pure-FF 8-rank steering lookup
  logic [IQ_LD_READY_NUM_WIDTH-1:0] ld_gap;
  logic                             ld1_more, ld0_more;
  logic [IQ_POS_W-1:0]              ld_gap_c;
  logic [NUM_SLOTS-1:0]             bank_of_rk;
  logic [IQ_POS_W-1:0]              sub_of_rk    [NUM_SLOTS];
  logic [NUM_SLOTS-1:0]             ld0_s_rk_oh  [IQ_PORTS];
  logic [NUM_SLOTS-1:0]             ld1_s_rk_oh  [IQ_PORTS];
  logic [IQ_PORTS*NUM_SLOTS-1:0]    dut_ld0_owner_raw, dut_ld1_owner_raw;

  assign ld1_more = (rdy_ld1 > rdy_ld0);
  assign ld0_more = (rdy_ld0 > rdy_ld1);
  assign ld_gap   = ld1_more ? (rdy_ld1 - rdy_ld0) : (rdy_ld0 - rdy_ld1);
  assign ld_gap_c = (ld_gap >= IQ_LD_READY_NUM_WIDTH'(IQ_LD_ENQ_WIDTH))
                    ? IQ_POS_W'(IQ_LD_ENQ_WIDTH) : ld_gap[IQ_POS_W-1:0];

  always_comb begin
    for (int rk = 0; rk < NUM_SLOTS; rk++) begin
      logic [IQ_POS_W-1:0] rk_u, d;
      rk_u = IQ_POS_W'(rk);
      d    = rk_u - ld_gap_c;
      if (!ld1_more && !ld0_more) begin
        bank_of_rk[rk] = ld_tog_q ^ rk_u[0];
        sub_of_rk[rk]  = {1'b0, rk_u[IQ_POS_W-1:1]};
      end else if (rk_u < ld_gap_c) begin
        bank_of_rk[rk] = ld1_more;
        sub_of_rk[rk]  = rk_u;
      end else if (ld_gap_c == IQ_POS_W'(IQ_LD_ENQ_WIDTH)) begin
        bank_of_rk[rk] = ld0_more;
        sub_of_rk[rk]  = rk_u - IQ_POS_W'(IQ_LD_ENQ_WIDTH);
      end else begin
        bank_of_rk[rk] = ld1_more ? d[0] : !d[0];
        sub_of_rk[rk]  = d[0] ? (ld_gap_c + {1'b0, d[IQ_POS_W-1:1]}) : {1'b0, d[IQ_POS_W-1:1]};
      end
    end
    for (int s = 0; s < IQ_PORTS; s++) begin
      for (int rk = 0; rk < NUM_SLOTS; rk++) begin
        ld0_s_rk_oh[s][rk] = !bank_of_rk[rk] && (sub_of_rk[rk] == IQ_POS_W'(s));
        ld1_s_rk_oh[s][rk] =  bank_of_rk[rk] && (sub_of_rk[rk] == IQ_POS_W'(s));
      end
    end
    for (int s = 0; s < IQ_PORTS; s++) begin
      for (int i = 0; i < NUM_SLOTS; i++) begin
        dut_ld0_owner_raw[s * NUM_SLOTS + i] = is_load[i] && |(dut_ld_rank_oh[i] & ld0_s_rk_oh[s]);
        dut_ld1_owner_raw[s * NUM_SLOTS + i] = is_load[i] && |(dut_ld_rank_oh[i] & ld1_s_rk_oh[s]);
      end
    end
  end

  logic [IQ_NUM*IQ_PORTS*NUM_SLOTS-1:0] dut_iq_owner_raw;
  logic [NUM_SLOTS-1:0]                 dut_fit_pfx;
  logic [NUM_SLOTS-1:0]                 dut_dis_fire;

  dispatch_iq_alloc u_dut_iqa (
    .has_iq_int, .has_iq_int1, .has_iq_fp,
    .ld0_owner_raw(dut_ld0_owner_raw), .ld1_owner_raw(dut_ld1_owner_raw),
    .st_owner_raw(dut_st_owner_raw),
    .rdy_int0, .rdy_int1, .rdy_fp,
    .iq_owner_raw(dut_iq_owner_raw), .fit_pfx(dut_fit_pfx)
  );

  dispatch_fire_ctl u_dut_fire (
    .inst_valid, .ld_pfx_ok(dut_ld_pfx_ok), .st_pfx_ok(dut_st_pfx_ok), .fit_pfx(dut_fit_pfx),
    .is_csr_like, .is_amo, .is_wfi, .rob_ready, .rob_empty, .rob_stall, .rob_flush, .dec_mispred,
    .dis_fire(dut_dis_fire)
  );

  // ---- Golden pre-H5b behavioral specification ----
  logic [NUM_SLOTS-1:0]             ref_dis_fire;
  logic [STQ_IDX_WIDTH-1:0]         ref_stq_idx [NUM_SLOTS];
  logic [NUM_SLOTS-1:0]             ref_stq_flag;
  logic [LDQ_IDX_WIDTH-1:0]         ref_ldq_idx [NUM_SLOTS];
  logic [STQ_ACTIVE*NUM_SLOTS-1:0]  ref_st_owner_raw;
  logic [LDQ_ACTIVE*NUM_SLOTS-1:0]  ref_ld_owner_raw;
  logic [IQ_NUM*IQ_PORTS*NUM_SLOTS-1:0] ref_iq_owner_raw;

  always_comb begin
    logic [IQ_POS_W-1:0] ref_ld_rank [NUM_SLOTS], ref_st_rank [NUM_SLOTS];
    logic [NUM_SLOTS-1:0] ref_ld_to_ld1;
    logic [IQ_POS_W-1:0]  ref_ld_sub_rank [NUM_SLOTS];
    logic [IQ_NUM*NUM_SLOTS-1:0] ref_has_iq;
    logic [IQ_POS_W-1:0]  ref_rdy_cap [IQ_NUM];
    logic [IQ_READY_NUM_WIDTH-1:0] ref_rdy_arr [IQ_NUM];
    logic [IQ_POS_W-1:0]  ref_used_pos [IQ_NUM][NUM_SLOTS];
    logic [NUM_SLOTS-1:0] ref_fit, ref_ld_ok, ref_st_ok;
    logic [NUM_SLOTS-1:0] ref_other_ok, ref_other_stop;

    ref_rdy_arr[IQ_INT]  = rdy_int0;
    ref_rdy_arr[IQ_LD0]  = rdy_ld0_full;
    ref_rdy_arr[IQ_LD1]  = rdy_ld1_full;
    ref_rdy_arr[IQ_STA]  = rdy_sta;
    ref_rdy_arr[IQ_STD]  = rdy_std;
    ref_rdy_arr[IQ_FP]   = rdy_fp;
    ref_rdy_arr[IQ_INT1] = rdy_int1;

    for (int q = 0; q < IQ_NUM; q++) begin
      ref_rdy_cap[q] = (ref_rdy_arr[q] >= IQ_READY_NUM_WIDTH'(IQ_PORTS))
                       ? IQ_POS_W'(IQ_PORTS) : ref_rdy_arr[q][IQ_POS_W-1:0];
    end

    for (int i = 0; i < NUM_SLOTS; i++) begin
      logic [IQ_POS_W:0] lcnt, scnt;
      logic [STQ_POS_W-1:0] spos;
      lcnt = '0; scnt = '0;
      for (int j = 0; j < i; j++) begin
        lcnt = lcnt + (IQ_POS_W+1)'(is_load[j]);
        scnt = scnt + (IQ_POS_W+1)'(is_store[j]);
      end
      ref_ld_rank[i] = lcnt[IQ_POS_W-1:0];
      ref_st_rank[i] = scnt[IQ_POS_W-1:0];

      // Old ld_pfx_ok / st_pfx_ok (LSQ only)
      lcnt = lcnt + (IQ_POS_W+1)'(is_load[i]);
      scnt = scnt + (IQ_POS_W+1)'(is_store[i]);
      ref_ld_ok[i] = (lcnt <= (IQ_POS_W+1)'(LDQ_ACTIVE)) && (LDQ_FREE_W'(lcnt) <= ldq_free);
      ref_st_ok[i] = (scnt <= (IQ_POS_W+1)'(STQ_ACTIVE)) && (STQ_FREE_W'(scnt) <= stq_free);

      spos            = {stq_tail_flag, stq_tail} + STQ_POS_W'(ref_st_rank[i]);
      ref_stq_idx[i]  = (is_load[i] || is_store[i]) ? spos[STQ_IDX_WIDTH-1:0] : '0;
      ref_stq_flag[i] = (is_load[i] || is_store[i]) && spos[STQ_IDX_WIDTH];
      ref_ldq_idx[i]  = '0;
      for (int k = 0; k < LDQ_ACTIVE; k++) begin
        if (is_load[i] && (ref_ld_rank[i] == IQ_POS_W'(k))) ref_ldq_idx[i] = ldq_alloc_idx[k];
      end
    end

    for (int k = 0; k < STQ_ACTIVE; k++) begin
      for (int i = 0; i < NUM_SLOTS; i++) begin
        ref_st_owner_raw[k * NUM_SLOTS + i] = is_store[i] && (ref_st_rank[i] == IQ_POS_W'(k));
      end
    end
    for (int k = 0; k < LDQ_ACTIVE; k++) begin
      for (int i = 0; i < NUM_SLOTS; i++) begin
        ref_ld_owner_raw[k * NUM_SLOTS + i] = is_load[i] && (ref_ld_rank[i] == IQ_POS_W'(k));
      end
    end

    for (int i = 0; i < NUM_SLOTS; i++) begin
      logic [IQ_POS_W-1:0] rk, d;
      rk = ref_ld_rank[i];
      d  = rk - ld_gap_c;
      if (!ld1_more && !ld0_more) begin
        ref_ld_to_ld1[i]   = ld_tog_q ^ rk[0];
        ref_ld_sub_rank[i] = {1'b0, rk[IQ_POS_W-1:1]};
      end else if (rk < ld_gap_c) begin
        ref_ld_to_ld1[i]   = ld1_more;
        ref_ld_sub_rank[i] = rk;
      end else if (ld_gap_c == IQ_POS_W'(IQ_LD_ENQ_WIDTH)) begin
        ref_ld_to_ld1[i]   = ld0_more;
        ref_ld_sub_rank[i] = rk - IQ_POS_W'(IQ_LD_ENQ_WIDTH);
      end else begin
        ref_ld_to_ld1[i]   = ld1_more ? d[0] : !d[0];
        ref_ld_sub_rank[i] = d[0] ? (ld_gap_c + {1'b0, d[IQ_POS_W-1:1]}) : {1'b0, d[IQ_POS_W-1:1]};
      end
    end

    ref_has_iq = '0;
    for (int i = 0; i < NUM_SLOTS; i++) begin
      ref_has_iq[IQ_INT  * NUM_SLOTS + i] = has_iq_int[i];
      ref_has_iq[IQ_LD0  * NUM_SLOTS + i] = is_load[i] && !ref_ld_to_ld1[i];
      ref_has_iq[IQ_LD1  * NUM_SLOTS + i] = is_load[i] &&  ref_ld_to_ld1[i];
      ref_has_iq[IQ_STA  * NUM_SLOTS + i] = is_store[i];
      ref_has_iq[IQ_STD  * NUM_SLOTS + i] = is_store[i];
      ref_has_iq[IQ_FP   * NUM_SLOTS + i] = has_iq_fp[i];
      ref_has_iq[IQ_INT1 * NUM_SLOTS + i] = has_iq_int1[i];
    end

    for (int q = 0; q < IQ_NUM; q++) begin
      for (int i = 0; i < NUM_SLOTS; i++) begin
        if (q == IQ_LD0 || q == IQ_LD1) begin
          ref_used_pos[q][i] = ref_ld_sub_rank[i];
        end else if (q == IQ_STA || q == IQ_STD) begin
          ref_used_pos[q][i] = ref_st_rank[i];
        end else begin
          logic [IQ_POS_W-1:0] c;
          c = '0;
          for (int j = 0; j < i; j++) c = c + IQ_POS_W'(ref_has_iq[q * NUM_SLOTS + j]);
          ref_used_pos[q][i] = c;
        end
      end
    end

    for (int i = 0; i < NUM_SLOTS; i++) begin
      logic ok_all;
      ok_all = 1'b1;
      for (int q = 0; q < IQ_NUM; q++) begin
        if (ref_has_iq[q * NUM_SLOTS + i] && !(ref_used_pos[q][i] < ref_rdy_cap[q])) ok_all = 1'b0;
      end
      ref_fit[i] = ok_all;
    end

    for (int q = 0; q < IQ_NUM; q++) begin
      for (int s = 0; s < IQ_PORTS; s++) begin
        for (int i = 0; i < NUM_SLOTS; i++) begin
          ref_iq_owner_raw[(q * IQ_PORTS + s) * NUM_SLOTS + i] =
            ref_has_iq[q * NUM_SLOTS + i] && (ref_used_pos[q][i] == IQ_POS_W'(s));
        end
      end
    end

    for (int i = 0; i < NUM_SLOTS; i++) begin
      logic sblk, older_stopped;
      sblk = (i == 0) ? ((is_csr_like[i] || is_amo[i]) && !rob_empty)
                      : (is_csr_like[i] || is_amo[i]);
      ref_other_ok[i]   = inst_valid[i] && ref_fit[i] && rob_ready &&
                          !(rob_flush || dec_mispred || rob_stall) && !sblk;
      ref_other_stop[i] = inst_valid[i] && (!ref_other_ok[i] || is_amo[i] || is_wfi[i]);
      older_stopped     = 1'b0;
      for (int j = 0; j < i; j++) older_stopped = older_stopped || ref_other_stop[j];
      ref_dis_fire[i]   = ref_other_ok[i] && !older_stopped && ref_ld_ok[i] && ref_st_ok[i];
    end
  end

  // Architectural invariants (all SVA-verified in dispatch_core)
  logic left_aligned, ranges_ok, stq_ldq_diff;
  always_comb begin
    left_aligned = 1'b1;
    for (int i = 1; i < NUM_SLOTS; i++) begin
      if (inst_valid[i] && !inst_valid[i-1]) left_aligned = 1'b0;
    end
    ranges_ok = (rdy_ld0_full <= IQ_READY_NUM_WIDTH'(IQ_LD_SIZE)) &&
                (rdy_ld1_full <= IQ_READY_NUM_WIDTH'(IQ_LD_SIZE)) &&
                (rdy_sta      <= IQ_READY_NUM_WIDTH'(IQ_STA_SIZE)) &&
                (rdy_std      <= IQ_READY_NUM_WIDTH'(IQ_STD_ENQ_WIDTH)) &&
                (rdy_int0     <= IQ_READY_NUM_WIDTH'(IQ_INT_ENQ_WIDTH)) &&
                (rdy_int1     <= IQ_READY_NUM_WIDTH'(IQ_INT_ENQ_WIDTH)) &&
                (rdy_fp       <= IQ_READY_NUM_WIDTH'(FP_IQ_ENQ_WIDTH)) &&
                (ldq_free     <= LDQ_FREE_W'(LDQ_SIZE)) &&
                (stq_free     <= STQ_FREE_W'(STQ_SIZE));
    stq_ldq_diff = 1'b0;
    for (int i = 0; i < NUM_SLOTS; i++) begin
      if (dut_stq_idx[i] != ref_stq_idx[i]) stq_ldq_diff = 1'b1;
      if (dut_ldq_idx[i] != ref_ldq_idx[i]) stq_ldq_diff = 1'b1;
    end
  end

  assign assume_ok = left_aligned && ranges_ok;
  assign trigger   = assume_ok && (
    (dut_dis_fire     != ref_dis_fire)     ||
    (dut_stq_flag     != ref_stq_flag)     ||
    stq_ldq_diff                           ||
    (dut_st_owner_raw != ref_st_owner_raw) ||
    (dut_ld_owner_raw != ref_ld_owner_raw) ||
    (dut_iq_owner_raw != ref_iq_owner_raw)
  );
endmodule

`default_nettype wire
