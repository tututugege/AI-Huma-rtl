// Ref: back-end/FtqIbuf.cpp  Block ID (S2) + slot kind (PD) + EXP-109 in-place training bitmap & train_ptr drain
`default_nettype none

module ftq_bpu import ttg_cfg_pkg::*; import front_pkg::*; import bpu_pkg::*;
  import bpu_types_pkg::FTB_BLK_ID_W; (
  input  logic                          clk,
  // S0 allocate write port (Wave 7.5 W7.5-C: pure-FF bpu_ptr_oh + ifu_cnt_sat clamping at t=0 + 1-gate s0_raw_sel)
  input  logic [FTQ_IDX_WIDTH-1:0]      bpu_ptr,
  input  logic [FTQ_SIZE-1:0]           bpu_ptr_oh,
  input  logic [1:0]                    ifu_cnt_sat,
  input  logic                          s0_allow,
  input  logic [3:0]                    s0_raw_sel,
  // S2 write port (at s2_idx) & S3 can_skip_mask write port (at s2_idx - 1)
  input  logic                          s2_wr_en,
  input  logic [FTQ_IDX_WIDTH-1:0]      s2_idx,
  input  logic [FTB_BLK_ID_W-1:0]       s2_blk_id,
  input  logic                          s3_valid,
  input  logic [BACKEND_FETCH_WIDTH-1:0] s3_can_skip_mask,
  // PD write port (at pd_idx)
  input  logic                          pd_fire,
  input  logic                          pd_flush,
  input  logic [FTQ_IDX_WIDTH-1:0]      pd_idx,
  input  logic [FETCH_WIDTH*KIND_W-1:0] pd_kind,
  input  logic [BACKEND_FETCH_WIDTH-1:0] pd_br_mask,
  input  logic [FTQ_OFFSET_WIDTH-1:0]   pd_end_off,
  input  logic                          pd_end_taken,
  // Branch mispredict in-place truncation/mark port (mutually exclusive with s0/s2/s3/pd)
  input  logic                          mispred_en,
  input  logic [FTQ_IDX_WIDTH-1:0]      mispred_idx,
  input  logic [FTQ_OFFSET_WIDTH-1:0]   mispred_off,
  input  logic                          mispred_taken,
  // ROB flush_now (Cycle T) trapping-block truncation port
  input  logic                          trap_trunc_en,
  input  logic [FTQ_IDX_WIDTH-1:0]      trap_idx,
  input  logic [FTQ_OFFSET_WIDTH-1:0]   trap_off,
  // Mispredict lookup port (for BPU history repair)
  input  logic [FTQ_IDX_WIDTH-1:0]      rd_idx,
  input  logic [FTQ_OFFSET_WIDTH-1:0]   rd_offset,
  output logic [FTB_BLK_ID_W-1:0]       rd_blk,
  output logic [2:0]                    rd_type,
  // Single train_ptr drain port (EXP-109: reads 1 FTQ entry/cycle, emits <=1 train_pkt + <=1 arch_blk)
  input  logic                          train_active,
  input  logic                          train_force_evict,
  input  logic [FTQ_IDX_WIDTH-1:0]      train_idx,
  input  logic [XLEN_BITS-1:0]          train_pc0,
  input  logic                          train_carry,
  input  logic [BACKEND_FETCH_WIDTH-1:0] train_pred_taken,
  input  logic [BACKEND_FETCH_WIDTH-1:0] train_is_rvc,
  input  logic [XLEN_BITS-1:0]          train_next_pc,
  output logic                          train_adv,
  output ftq_train_pkt_t                train_pkt,
  output ftq_arch_blk_t                 arch_blk
);

  logic [FTB_BLK_ID_W-1:0]          id_q              [FTQ_SIZE];
  logic [FETCH_WIDTH*KIND_W-1:0]    kind_q            [FTQ_SIZE];
  // EXP-109 in-place training metadata: +21 bit/entry (1,344 FFs total)
  logic [BACKEND_FETCH_WIDTH-1:0]   need_train_mask_q [FTQ_SIZE];
  // Wave 10 H2b: 23-FF 1-cycle deferred pd_flush patch (severs late 0.82ns fe2ftq_pd[flush] -> 1,024-FF fanout!)
  logic                             pdfl_v_q, pdfl_v_d;
  logic [FTQ_IDX_WIDTH-1:0]         pdfl_idx_q, pdfl_idx_d;
  logic [BACKEND_FETCH_WIDTH-1:0]   pdfl_mask_q, pdfl_mask_d;
  // Wave 5 W5-3: 16-FF cache of need_train_mask_q[train_idx] (breaks train_ptr_q -> 64:1 mux -> 64x16 D-pins!)
  logic [BACKEND_FETCH_WIDTH-1:0]   train_mask_cur_q, train_mask_cur_d;
  logic [FTQ_OFFSET_WIDTH-1:0]      end_off_q         [FTQ_SIZE];
  logic [FTQ_SIZE-1:0]              end_taken_q;

  // Helper: slot PC from (pc0, carry, off)
  function automatic logic [XLEN_BITS-1:0] slot_pc_of(
    input logic [XLEN_BITS-1:0]        pc0,
    input logic                        carry,
    input logic [FTQ_OFFSET_WIDTH-1:0] off
  );
    logic [4:0] step;
    step = (off == '0) ? 5'd0 : ({1'b0, off} + {4'b0, carry});
    return pc0 + (XLEN_BITS'(step) << SLOT_SHIFT);
  endfunction

  // Helper: 3-bit history symbol (exact match to bpu_stage_pkg::hsym_of / bpuf::hist_sym)
  function automatic logic [2:0] fold3_hsym(
    input logic [31:0] bpc_w,
    input logic [31:0] tgt_w
  );
    logic [31:0] v;
    logic [2:0]  r;
    v = bpc_w ^ tgt_w ^ {7'd0, bpc_w[31:7]};
    r = '0;
    for (int i = 0; i < 32; i += 3) r = r ^ 3'(v >> i);
    return r;
  endfunction

  // Helper: lower_mask(off) = (1 << off) - 1
  function automatic logic [BACKEND_FETCH_WIDTH-1:0] lower_mask_of(
    input logic [FTQ_OFFSET_WIDTH-1:0] off
  );
    logic [BACKEND_FETCH_WIDTH-1:0] m;
    for (int i = 0; i < BACKEND_FETCH_WIDTH; i++) m[i] = (FTQ_OFFSET_WIDTH'(i) < off);
    return m;
  endfunction

  // ---- 1. Mispredict repair lookup ----
  logic [FETCH_WIDTH*KIND_W-1:0] kind_r;
  always_comb begin
    kind_r  = kind_q[rd_idx];
    rd_blk  = id_q[rd_idx];
    rd_type = kind_r[rd_offset * KIND_W +: KIND_W];
  end

  // ---- 2. In-place train_ptr single-port bitmap drain ----
  logic [BACKEND_FETCH_WIDTH-1:0] tr_mask, tr_oh, tr_rem;
  logic                           tr_any;

  assign tr_mask = train_mask_cur_q;

  ttg_first_set #(.N(BACKEND_FETCH_WIDTH)) u_tr_ffs (
    .req    (tr_mask),
    .onehot (tr_oh),
    .any    (tr_any)
  );

  assign tr_rem    = tr_mask & ~tr_oh;
  assign train_adv = train_active && ((tr_rem == '0) || train_force_evict);

  always_comb begin
    logic [FTQ_OFFSET_WIDTH-1:0]    tr_off, e_off;
    logic [FETCH_WIDTH*KIND_W-1:0]  tr_kind_v;
    logic [KIND_W-1:0]              tr_ty, e_ty;
    logic                           tr_act_dir, tr_rvc, e_taken, e_rvc;
    logic [XLEN_BITS-1:0]           tr_pc, e_pc;

    tr_off = '0;
    for (int i = 0; i < BACKEND_FETCH_WIDTH; i++) begin
      if (tr_oh[i]) tr_off = FTQ_OFFSET_WIDTH'(i);
    end

    tr_kind_v  = kind_q[train_idx];
    tr_ty      = tr_kind_v[tr_off * KIND_W +: KIND_W];
    e_off      = end_off_q[train_idx];
    e_taken    = end_taken_q[train_idx];
    e_ty       = tr_kind_v[e_off * KIND_W +: KIND_W];

    tr_pc      = slot_pc_of(train_pc0, train_carry, tr_off);
    tr_rvc     = train_is_rvc[tr_off];
    tr_act_dir = e_taken && (tr_off == e_off);

    train_pkt = '0;
    if (train_active && tr_any && (tr_ty != BR_NONCTL)) begin
      train_pkt.valid      = 1'b1;
      train_pkt.base_pc    = tr_pc;
      train_pkt.is_rvc     = tr_rvc;
      train_pkt.pred_dir   = train_pred_taken[tr_off];
      train_pkt.actual_dir = tr_act_dir;
      train_pkt.br_type    = tr_ty;
      train_pkt.target     = tr_act_dir ? train_next_pc : (tr_pc + (tr_rvc ? XLEN_BITS'(2) : XLEN_BITS'(4)));
      train_pkt.blk_id     = id_q[train_idx];
    end

    e_pc     = slot_pc_of(train_pc0, train_carry, e_off);
    e_rvc    = train_is_rvc[e_off];
    arch_blk = '0;
    if (train_adv && e_taken && (e_ty != BR_NONCTL)) begin
      arch_blk.taken_valid = 1'b1;
      arch_blk.hsym        = fold3_hsym(e_pc[32:1], train_next_pc[32:1]);
      if (e_ty == BR_CALL || e_ty == BR_ICALL) begin
        arch_blk.ras_op  = 2'd1;
        arch_blk.ras_val = e_pc + (e_rvc ? XLEN_BITS'(2) : XLEN_BITS'(4));
      end else if (e_ty == BR_RET) begin
        arch_blk.ras_op  = 2'd2;
      end
    end
  end

  // Helper: forward mutually-exclusive uncommitted mask writes onto an index (used for train_mask_cur_d)
  function automatic logic [BACKEND_FETCH_WIDTH-1:0] fwd_uncomm_mask(
    input logic [FTQ_IDX_WIDTH-1:0]       idx,
    input logic [BACKEND_FETCH_WIDTH-1:0] base_m,
    input logic                           m_en,
    input logic [FTQ_IDX_WIDTH-1:0]       m_idx,
    input logic [BACKEND_FETCH_WIDTH-1:0] m_val,
    input logic                           s0_hit,
    input logic                           s3_en,
    input logic [FTQ_IDX_WIDTH-1:0]       s3_i,
    input logic [BACKEND_FETCH_WIDTH-1:0] s3_val,
    input logic                           p_en,
    input logic [FTQ_IDX_WIDTH-1:0]       p_i,
    input logic [BACKEND_FETCH_WIDTH-1:0] p_val,
    input logic                           t_en,
    input logic [FTQ_IDX_WIDTH-1:0]       t_i,
    input logic [BACKEND_FETCH_WIDTH-1:0] t_val
  );
    logic [BACKEND_FETCH_WIDTH-1:0] r;
    r = base_m;
    if (m_en) begin
      if (m_idx == idx) r = m_val;
    end else begin
      if (s0_hit) r = '0;
      if (s3_en && !(p_en && (p_i == s3_i)) && (s3_i == idx)) r = s3_val;
      if (p_en && (p_i == idx)) r = p_val;
      if (t_en && (t_i == idx)) r = t_val;
    end
    return r;
  endfunction

  // ---- 3. Zero-decode S0 (pure-FF clamped s0_d_oh + 1-gate s0_raw_sel) + late pd_flush OR factoring ----
  // For reg2reg s0_hit_idx(target), compare pure-FF bpu_m[k]==target in parallel with ifu_cnt_sat via s0_eff_en[3:0].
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

    s0_d_oh[0]  = s0_allow ? oh_bpu_m[0] : '0;
    s0_d_oh[1]  = s0_allow ? ((ifu_cnt_sat == 2'd0) ? oh_bpu_m[0] : oh_bpu_m[1]) : '0;
    s0_d_oh[2]  = s0_allow ? ((ifu_cnt_sat == 2'd0) ? oh_bpu_m[0]
                            : ((ifu_cnt_sat == 2'd1) ? oh_bpu_m[1] : oh_bpu_m[2])) : '0;
    s0_d_oh[3]  = s0_allow ? ((ifu_cnt_sat == 2'd0) ? oh_bpu_m[0]
                            : ((ifu_cnt_sat == 2'd1) ? oh_bpu_m[1]
                            : ((ifu_cnt_sat == 2'd2) ? oh_bpu_m[2] : oh_bpu_m[3]))) : '0;

    s0_eff_en[0] = s0_allow && (s0_raw_sel[0] || ((ifu_cnt_sat == 2'd0) && (|s0_raw_sel[3:1])));
    s0_eff_en[1] = s0_allow && (((ifu_cnt_sat == 2'd1) && (|s0_raw_sel[3:1]))
                             || ((ifu_cnt_sat >= 2'd2) && s0_raw_sel[1]));
    s0_eff_en[2] = s0_allow && (((ifu_cnt_sat == 2'd2) && (|s0_raw_sel[3:2]))
                             || ((ifu_cnt_sat == 2'd3) && s0_raw_sel[2]));
    s0_eff_en[3] = s0_allow && (ifu_cnt_sat == 2'd3) && s0_raw_sel[3];
  end

  function automatic logic s0_hit_idx(input logic [FTQ_IDX_WIDTH-1:0] target);
    logic [3:0] eq;
    for (int k = 0; k < 4; k++) eq[k] = (bpu_m[k] == target);
    return |(s0_eff_en & eq);
  endfunction

  logic [FTQ_IDX_WIDTH-1:0]       s3_idx, tr_p1;
  logic [BACKEND_FETCH_WIDTH-1:0] ntm_eff [FTQ_SIZE];
  logic [BACKEND_FETCH_WIDTH-1:0] pd_cskip_nofl, pd_mask_nofl, mispred_mask_val, trap_mask_val;
  logic [BACKEND_FETCH_WIDTH-1:0] tr_cur_nofl, tr_p1_nofl, cur_pd_set, p1_pd_set;
  logic [BACKEND_FETCH_WIDTH-1:0] tmc_nofl, tmc_pd_set;
  logic                           pd_flush_n, pd_ntm_en_global;
  logic                           s0_hit_tr_cur, s0_hit_tr_p1;

  // Materialize Cycle T-1 deferred pd_flush patch onto pure-FF ntm_eff[0..63] at t=0.05ns
  for (genvar j = 0; j < FTQ_SIZE; j++) begin : g_ntm_eff
    assign ntm_eff[j] = need_train_mask_q[j] |
                        ((pdfl_v_q && (pdfl_idx_q == FTQ_IDX_WIDTH'(j))) ? pdfl_mask_q : '0);
  end

  assign s3_idx           = s2_idx - FTQ_IDX_WIDTH'(1);
  assign tr_p1            = train_idx + FTQ_IDX_WIDTH'(1);
  // H2b: Factor late pd_flush to a single 1-bit FF (pdfl_v_d) + 16-bit train_mask_cur_d (zero 1,024-FF fanout!)
  assign pd_flush_n       = pd_flush ? '0 : '1;
  assign pd_ntm_en_global = !mispred_en && pd_fire && !(trap_trunc_en && (trap_idx == pd_idx));
  assign pdfl_v_d         = pd_ntm_en_global && !pd_flush_n;
  assign pdfl_idx_d       = pd_idx;
  assign pdfl_mask_d      = pd_br_mask;

  assign pd_cskip_nofl    = (s3_valid && (pd_idx == s3_idx)) ? s3_can_skip_mask : ntm_eff[pd_idx];
  assign pd_mask_nofl     = pd_br_mask & ~pd_cskip_nofl;
  assign mispred_mask_val = (ntm_eff[mispred_idx] & lower_mask_of(mispred_off))
                          | (BACKEND_FETCH_WIDTH'(1) << mispred_off);
  assign trap_mask_val    = ntm_eff[trap_idx] & lower_mask_of(trap_off);
  assign s0_hit_tr_cur    = s0_hit_idx(train_idx);
  assign s0_hit_tr_p1     = s0_hit_idx(tr_p1);

  always_comb begin
    tr_cur_nofl = fwd_uncomm_mask(
      train_idx, ntm_eff[train_idx],
      mispred_en, mispred_idx, mispred_mask_val,
      s0_hit_tr_cur,
      s3_valid, s3_idx, s3_can_skip_mask,
      pd_fire, pd_idx, pd_mask_nofl,
      trap_trunc_en, trap_idx, trap_mask_val
    );
    tr_p1_nofl = fwd_uncomm_mask(
      tr_p1, ntm_eff[tr_p1],
      mispred_en, mispred_idx, mispred_mask_val,
      s0_hit_tr_p1,
      s3_valid, s3_idx, s3_can_skip_mask,
      pd_fire, pd_idx, pd_mask_nofl,
      trap_trunc_en, trap_idx, trap_mask_val
    );
    cur_pd_set = (!mispred_en && pd_fire && (pd_idx == train_idx) &&
                  !(trap_trunc_en && (trap_idx == train_idx))) ? pd_br_mask : '0;
    p1_pd_set  = (!mispred_en && pd_fire && (pd_idx == tr_p1) &&
                  !(trap_trunc_en && (trap_idx == tr_p1))) ? pd_br_mask : '0;
    tmc_nofl         = !train_active ? tr_cur_nofl : (train_adv ? tr_p1_nofl : tr_rem);
    tmc_pd_set       = !train_active ? cur_pd_set  : (train_adv ? p1_pd_set  : '0);
    train_mask_cur_d = tmc_nofl | ({BACKEND_FETCH_WIDTH{~pd_flush_n}} & tmc_pd_set);
  end

  // Per-entry next-state with zero-decode S0 clear (100% free of late pd_flush!)
  logic [BACKEND_FETCH_WIDTH-1:0] ntm_d [FTQ_SIZE];
  logic [FTQ_OFFSET_WIDTH-1:0]    eo_d  [FTQ_SIZE];
  logic [FTQ_SIZE-1:0]            et_d;

  for (genvar j = 0; j < FTQ_SIZE; j++) begin : g_bpu_wr
    logic tr_wr, misp_wr, trap_wr, pd_wr, pd_ntm_wr, s3_wr;
    logic [3:0] s0_m_ntm, s0_m_eo, s0_m_et;
    logic s0_clr_ntm, s0_clr_eo, s0_clr_et;
    logic [BACKEND_FETCH_WIDTH-1:0] ntm_pre;
    logic [FTQ_OFFSET_WIDTH-1:0]    eo_pre;
    logic                           et_pre;

    assign tr_wr     = train_active && (train_idx == FTQ_IDX_WIDTH'(j));
    assign misp_wr   = mispred_en && (mispred_idx == FTQ_IDX_WIDTH'(j));
    assign trap_wr   = !mispred_en && trap_trunc_en && (trap_idx == FTQ_IDX_WIDTH'(j));
    assign pd_wr     = !mispred_en && pd_fire && (pd_idx == FTQ_IDX_WIDTH'(j));
    assign pd_ntm_wr = pd_wr && !trap_wr;
    assign s3_wr     = !mispred_en && s3_valid && (s3_idx == FTQ_IDX_WIDTH'(j)) && !pd_wr && !trap_wr;

    for (genvar k = 0; k < 4; k++) begin : g_s0m
      assign s0_m_ntm[k] = s0_d_oh[k][j] && !mispred_en && !trap_wr && !pd_wr && !s3_wr;
      assign s0_m_eo[k]  = s0_d_oh[k][j] && !mispred_en && !pd_wr;
      assign s0_m_et[k]  = s0_d_oh[k][j] && !mispred_en && !trap_wr && !pd_wr;
    end
    assign s0_clr_ntm = |(s0_raw_sel & s0_m_ntm);
    assign s0_clr_eo  = |(s0_raw_sel & s0_m_eo);
    assign s0_clr_et  = |(s0_raw_sel & s0_m_et);

    always_comb begin
      if (misp_wr)        ntm_pre = mispred_mask_val;
      else if (trap_wr)   ntm_pre = trap_mask_val;
      else if (pd_ntm_wr) ntm_pre = pd_mask_nofl;
      else if (s3_wr)     ntm_pre = s3_can_skip_mask;
      else if (tr_wr)     ntm_pre = train_force_evict ? '0 : tr_rem;
      else                ntm_pre = ntm_eff[j];
    end
    assign ntm_d[j]    = ntm_pre & ~{BACKEND_FETCH_WIDTH{s0_clr_ntm}};

    assign eo_pre      = misp_wr ? mispred_off : (pd_wr ? pd_end_off : end_off_q[j]);
    assign eo_d[j]     = eo_pre & ~{FTQ_OFFSET_WIDTH{s0_clr_eo}};

    assign et_pre      = misp_wr ? mispred_taken
                                 : (trap_wr ? 1'b0 : (pd_wr ? pd_end_taken : end_taken_q[j]));
    assign et_d[j]     = et_pre & ~s0_clr_et;
  end

  always_ff @(posedge clk) begin
    if (s2_wr_en) id_q[s2_idx]   <= s2_blk_id;
    if (pd_fire)  kind_q[pd_idx] <= pd_kind;

    pdfl_v_q <= pdfl_v_d;
    if (pd_fire) begin
      pdfl_idx_q  <= pdfl_idx_d;
      pdfl_mask_q <= pdfl_mask_d;
    end
    train_mask_cur_q <= train_mask_cur_d;
    for (int j = 0; j < FTQ_SIZE; j++) begin
      need_train_mask_q[j] <= ntm_d[j];
      end_off_q[j]         <= eo_d[j];
      end_taken_q[j]       <= et_d[j];
    end
  end

`ifndef SYNTHESIS
  assert property (@(posedge clk)
    !(train_active && (
      (mispred_en && (mispred_idx == train_idx)) ||
      (!mispred_en && (
        s0_hit_tr_cur ||
        (s3_valid && !(pd_fire && (pd_idx == s3_idx)) && (s3_idx == train_idx)) ||
        (pd_fire && (pd_idx == train_idx)) ||
        (trap_trunc_en && (trap_idx == train_idx))
      ))
    )));
  assert property (@(posedge clk) !train_active || (train_mask_cur_q === ntm_eff[train_idx]));
`endif

endmodule

`default_nettype wire
