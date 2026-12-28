// Ref: back-end/Exu/Exu.cpp  S6a Hybrid Bit-Partitioned INT PRF (256x40b Lo + 4B x 20 Local + 12 Shared = 92x24b Hi)
`default_nettype none

// RV64+Sv39 Bit-Partitioned INT Physical Register File:
//   - Primary array: NREG (256) x (LO_W (40b) + META_W (6b = {hi_valid, hi_idx[4:0]})), partitioned into NBANK=4 banks.
//     40-bit signed values cover all 32b signed/unsigned integers and all legal Sv39 user/kernel virtual addresses
//     (~97.4% SPEC06 / ~95.7% SPEC17 dynamic INT writebacks).
//   - Hybrid Hi pool (4 x HI_LOCAL (20) + HI_SHARED (12) = 92 x 24b):
//     * Every bank reaches HI_LOCAL + HI_SHARED = 32 > 31 architectural GPRs -> 5b hi_idx & zero deadlock.
//     * Lazy WB allocation (pre-registered wb_is_wide_q from prf_wb_pipe): up to HI_BWR_K=2 local wide/bank +
//       HI_SWR_K=2 shared overflow wide/cycle (low-lane priority). Overflow triggers ROB flush_self on oldest lane.
//     * Exact speculative + architectural lifecycle: commit promotion via rob_head_idx/flag_q, mispred/flush
//       squash (honoring rob_flush_keep_head_q), and architectural old_dest_preg reclaim from Ren reclaim_q.
//     * Balanced 2 x (4:1 -> 4:1) -> 3:1 Hi read mux (32:1 per bank) matching 16:1 banked RR timing.
// Keeps flat reg_file_q[NREG], hi_meta_q[NREG], hi_loc_q[NBANK][HI_LOCAL], hi_sh_q[HI_SHARED] names for TB probes.
module prf_regfile import ttg_cfg_pkg::*; import ttg_util_pkg::ttg_rob_younger; #(
  parameter int LANES        = WB_LANES,
  parameter int NREG         = PRF_NUM,
  parameter int NBANK        = PRF_BANK_NUM,
  parameter int BANK_NRD     = PRF_BANK_RD_PORTS,
  parameter bit PRE_IN_RANGE = 1'b0,
  parameter bit PRE_HI_SEL   = 1'b0,
  parameter int NREQ         = 19,
  parameter int N_RD_GRP     = 1,
  parameter int LO_W         = PRF_LO_BITS,
  parameter int HI_LOCAL     = PRF_HI_LOCAL_NUM,
  parameter int HI_SHARED    = PRF_HI_SHARED_NUM,
  parameter int HI_BWR_K     = PRF_HI_BWR_PORTS,
  parameter int HI_SWR_K     = PRF_HI_SWR_PORTS,
  parameter int HI_THRESH    = PRF_HI_THRESH,
  parameter int ROW_W        = $clog2(NREG / NBANK),
  parameter int ROW_LO_W     = ROW_W / 2,
  parameter int ROW_HI_W     = ROW_W - ROW_LO_W,
  parameter int ROW_LO_N     = 1 << ROW_LO_W,
  parameter int ROW_HI_N     = 1 << ROW_HI_W
) (
  input  logic                                clk,
  input  logic                                rst_n,
  input  logic                                rob_flush_q,
  input  logic                                rob_flush_keep_head_q,
  input  logic [ROB_IDX_WIDTH-1:0]            rob_flush_head_idx_q,
  input  logic                                rob_flush_head_flag_q,
  input  logic [ROB_IDX_WIDTH-1:0]            rob_head_idx_q,
  input  logic                                rob_head_flag_q,
  input  logic                                dec_bcast_mispred,
  input  logic [ROB_IDX_WIDTH-1:0]            dec_bcast_redirect_rob_idx,
  input  logic                                dec_bcast_redirect_rob_flag,
  input  logic [COMMIT_WIDTH-1:0]             reclaim_valid,
  /* verilator lint_off UNUSEDSIGNAL */   // waiver: MSB unused for INT pregs (< PRF_NUM)
  input  logic [PRF_IDX_WIDTH-1:0]            reclaim_preg [COMMIT_WIDTH],
  /* verilator lint_on UNUSEDSIGNAL */
  input  logic [LANES-1:0]                    wb_wen,
  input  logic [LANES-1:0]                    wb_is_wide,
  /* verilator lint_off UNUSEDSIGNAL */   // waiver: MSB unused when PRE_IN_RANGE == 1 (pre-qualified in prf_wb_pipe)
  input  logic [PRF_IDX_WIDTH-1:0]            wb_dest_preg [LANES],
  /* verilator lint_on UNUSEDSIGNAL */
  input  logic [XLEN_BITS-1:0]                wb_result    [LANES],
  input  logic [ROB_IDX_WIDTH-1:0]            wb_rob_idx   [LANES],
  input  logic [LANES-1:0]                    wb_rob_flag,
  input  logic [NBANK*BANK_NRD*ROW_LO_N-1:0]  bank_rd_lo,
  input  logic [NBANK*BANK_NRD*ROW_HI_N-1:0]  bank_rd_hi,
  /* verilator lint_off UNUSEDSIGNAL */   // waiver: used only when PRE_HI_SEL == 1
  input  logic [$clog2(NREG)-1:0]             req_preg [NREQ],
  input  logic [NBANK*BANK_NRD*NREQ-1:0]               bank_rd_grant,
  /* verilator lint_on UNUSEDSIGNAL */
  output logic [N_RD_GRP*NBANK*BANK_NRD*XLEN_BITS-1:0] bank_rd_data,
  output logic                                hi_low_q,
  output logic [DECODE_WIDTH:1]               hi_ge_q,
  output logic                                hi_ovf_valid,
  output logic [ROB_IDX_WIDTH-1:0]            hi_ovf_rob_idx,
  output logic                                hi_ovf_rob_flag
`ifdef RVFI
`ifndef SYNTHESIS
  ,
  /* verilator lint_off UNUSEDSIGNAL */
  input  logic [PRF_IDX_WIDTH-1:0]            rvfi_rd_preg  [COMMIT_WIDTH],
  /* verilator lint_on UNUSEDSIGNAL */
  output logic [XLEN_BITS-1:0]                rvfi_rd_rdata [COMMIT_WIDTH]
`endif
`endif
);

  localparam int INT_W     = $clog2(NREG);
  localparam int BANK_W    = $clog2(NBANK);
  localparam int WR_LO_W   = INT_W / 2;
  localparam int WR_HI_W   = INT_W - WR_LO_W;
  localparam int WR_LO_N   = 1 << WR_LO_W;
  localparam int WR_HI_N   = (NREG + WR_LO_N - 1) / WR_LO_N;

  localparam int HI_W      = XLEN_BITS - LO_W;
  localparam int HI_REACH  = HI_LOCAL + HI_SHARED;  // 32
  localparam int HI_IDX_W  = $clog2(HI_REACH);      // 5
  localparam int LOC_IDX_W = $clog2(HI_LOCAL);      // 5
  localparam int SH_IDX_W  = $clog2(HI_SHARED);     // 4
  localparam int CNT_W     = HI_IDX_W + 1;          // 6 (holds 0..32)
  localparam int META_W    = 1 + HI_IDX_W;          // 6: {hi_valid, hi_idx[4:0]}
  localparam int ENTRY_W   = LO_W + META_W;         // 46
  localparam int ROB_TAG_W = ROB_IDX_WIDTH + 1;     // {rob_flag, rob_idx}
`ifndef SYNTHESIS
  localparam int HI_TOT    = NBANK * HI_LOCAL + HI_SHARED;
`endif

  // Primary Lo (256 x 40b) + Hi metadata (256 x 6b)
  logic [LO_W-1:0]      reg_file_q [NREG];
  logic [META_W-1:0]    hi_meta_q  [NREG];

  // Bank-local Hi pool (4 x 20 x 24b) + lifecycle metadata
  logic [HI_W-1:0]      hi_loc_q   [NBANK][HI_LOCAL];
  logic [HI_LOCAL-1:0]  loc_free_q [NBANK];
  logic [HI_LOCAL-1:0]  loc_spec_q [NBANK];
  logic [ROB_TAG_W-1:0] loc_rob_q  [NBANK][HI_LOCAL];

  // Shared overflow spill Hi pool (12 x 24b) + lifecycle metadata
  logic [HI_W-1:0]      hi_sh_q    [HI_SHARED];
  logic [HI_SHARED-1:0] sh_free_q;
  logic [HI_SHARED-1:0] sh_spec_q;
  logic [ROB_TAG_W-1:0] sh_rob_q   [HI_SHARED];

  // ---- Write-lane qualification & pre-decoded WB payloads ----
  logic [LANES-1:0]     wb_in_range;
  logic [LANES-1:0]     wb_surv;
  logic [LANES-1:0]     wb_wide_req;
  logic [HI_W-1:0]      wb_hi_data [LANES];
  logic [ROB_TAG_W-1:0] wb_rob_tag [LANES];

  for (genvar l = 0; l < LANES; l++) begin : g_wqual
    if (PRE_IN_RANGE) begin : g_pre
      assign wb_in_range[l] = wb_wen[l];
    end else begin : g_chk
      assign wb_in_range[l] = wb_wen[l] && (wb_dest_preg[l] < PRF_IDX_WIDTH'(NREG));
    end
    assign wb_surv[l]     = !rob_flush_q && wb_in_range[l] && (wb_dest_preg[l][INT_W-1:0] != '0) &&
                            !(dec_bcast_mispred && ttg_rob_younger(wb_rob_idx[l], wb_rob_flag[l],
                                                                   dec_bcast_redirect_rob_idx,
                                                                   dec_bcast_redirect_rob_flag));
    assign wb_wide_req[l] = wb_surv[l] && wb_is_wide[l];
    assign wb_hi_data[l]  = wb_result[l][XLEN_BITS-1:LO_W];
    assign wb_rob_tag[l]  = {wb_rob_flag[l], wb_rob_idx[l]};
  end

  // ---- Architectural old_dest_preg reclaim from Ren's pure-FF reclaim_q (runs even during flush_q) ----
  // Split 256:1 meta lookup by bank into 4 x 64:1 muxes for lower delay & area.
  logic [HI_LOCAL-1:0]  recl_loc [NBANK];
  logic [HI_SHARED-1:0] recl_sh;
  logic [META_W-1:0]    recl_meta [COMMIT_WIDTH];

  for (genvar c = 0; c < COMMIT_WIDTH; c++) begin : g_recl_rd
    logic [META_W-1:0] b_meta [NBANK];
    logic [ROW_W-1:0]  c_row;
    logic [BANK_W-1:0] c_bk;
    assign c_row = reclaim_preg[c][BANK_W +: ROW_W];
    assign c_bk  = reclaim_preg[c][BANK_W-1:0];
    for (genvar b = 0; b < NBANK; b++) begin : g_rb
      logic [META_W-1:0] bank_m [NREG / NBANK];
      for (genvar r = 0; r < NREG / NBANK; r++) begin : g_rm
        assign bank_m[r] = hi_meta_q[r * NBANK + b];
      end
      assign b_meta[b] = bank_m[c_row];
    end
    assign recl_meta[c] = b_meta[c_bk];
  end

  always_comb begin
    logic [META_W-1:0]   m;
    logic [HI_IDX_W-1:0] idx;
    logic [BANK_W-1:0]   bk;
    logic [SH_IDX_W-1:0] sh_i;
    for (int b = 0; b < NBANK; b++) recl_loc[b] = '0;
    recl_sh = '0;
    for (int c = 0; c < COMMIT_WIDTH; c++) begin
      m    = recl_meta[c];
      idx  = m[HI_IDX_W-1:0];
      bk   = reclaim_preg[c][BANK_W-1:0];
      sh_i = SH_IDX_W'(idx - HI_IDX_W'(HI_LOCAL));
      if (reclaim_valid[c] && (reclaim_preg[c] < PRF_IDX_WIDTH'(NREG)) &&
          (reclaim_preg[c][INT_W-1:0] != '0) && m[HI_IDX_W]) begin
        if (idx < HI_IDX_W'(HI_LOCAL)) recl_loc[bk][idx] = 1'b1;
        else                           recl_sh[sh_i]     = 1'b1;
      end
    end
  end

  // ---- Per-bank local Hi pool allocation, lifecycle update & storage ----
  logic [LANES-1:0]    loc_granted  [NBANK];
  logic [HI_IDX_W-1:0] loc_lane_idx [NBANK][LANES];
  logic [CNT_W-1:0]    loc_free_cnt [NBANK];
`ifndef SYNTHESIS
  logic [HI_LOCAL-1:0] loc_amask_dbg  [NBANK];
  logic [HI_LOCAL-1:0] loc_smask_dbg  [NBANK];
`endif

  for (genvar b = 0; b < NBANK; b++) begin : g_loc_b
    localparam logic [BANK_W-1:0] B_IDX = BANK_W'(b);
    logic [LANES-1:0]     b_req;
    logic [LANES-1:0]     lp_oh [HI_BWR_K];
    logic [HI_BWR_K-1:0]  lp_v;
    logic [HI_LOCAL-1:0]  sp_oh [HI_BWR_K];
    logic [HI_BWR_K-1:0]  sp_v;
    logic [HI_BWR_K-1:0]  gk;
    logic [LOC_IDX_W-1:0] sidx  [HI_BWR_K];
    logic [HI_W-1:0]      gdata [HI_BWR_K];
    logic [ROB_TAG_W-1:0] grob  [HI_BWR_K];

    for (genvar l = 0; l < LANES; l++) begin : g_breq
      assign b_req[l] = wb_wide_req[l] && (wb_dest_preg[l][BANK_W-1:0] == B_IDX);
    end

    // Zero-XOR monotonic thermometer prefix-2 for lane pick (strict low-lane priority)
    if (HI_BWR_K == 2) begin : g_lp2
      logic [LANES-1:0] p1, p2;
      assign p1[0] = 1'b0;
      assign p2[0] = 1'b0;
      for (genvar i = 1; i < LANES; i++) begin : g_p
        assign p1[i] = |b_req[i-1:0];
        assign p2[i] = |(b_req[i-1:0] & p1[i-1:0]);
      end
      assign lp_oh[0] = b_req & ~p1;
      assign lp_oh[1] = b_req & p1 & ~p2;
      assign lp_v[0]  = |b_req;
      assign lp_v[1]  = |(b_req & p1);
    end else begin : g_lpk
      ttg_pick_k #(.N(LANES), .K(HI_BWR_K)) u_lp (.req(b_req), .pick_oh(lp_oh), .valid(lp_v));
    end

    // Parallel LSB + MSB first_set for slot pick (0-XOR, ready from pure FF loc_free_q in ~80 ps)
    if (HI_BWR_K == 2) begin : g_sp2
      logic [HI_LOCAL-1:0] rev_in, rev_oh, msb_oh, lsb_oh;
      logic                lsb_any, msb_any;
      for (genvar h = 0; h < HI_LOCAL; h++) begin : g_rev
        assign rev_in[h] = loc_free_q[b][HI_LOCAL - 1 - h];
        assign msb_oh[h] = rev_oh[HI_LOCAL - 1 - h];
      end
      ttg_first_set #(.N(HI_LOCAL)) u_sp_lsb (.req(loc_free_q[b]), .onehot(lsb_oh), .any(lsb_any));
      ttg_first_set #(.N(HI_LOCAL)) u_sp_msb (.req(rev_in),        .onehot(rev_oh), .any(msb_any));
      assign sp_oh[0] = lsb_oh;
      assign sp_oh[1] = msb_oh & ~lsb_oh;
      assign sp_v[0]  = lsb_any & msb_any;
      assign sp_v[1]  = |(loc_free_q[b] & ~lsb_oh);
    end else begin : g_spk
      ttg_pick_k #(.N(HI_LOCAL), .K(HI_BWR_K)) u_sp (.req(loc_free_q[b]), .pick_oh(sp_oh), .valid(sp_v));
    end

    for (genvar k = 0; k < HI_BWR_K; k++) begin : g_k
      assign gk[k] = lp_v[k] && sp_v[k];
      ttg_onehot_to_idx #(.N(HI_LOCAL))                   u_si (.onehot(sp_oh[k]), .idx(sidx[k]));
      ttg_onehot_mux    #(.N(LANES), .W(HI_W))            u_hd (.sel(lp_oh[k]), .data(wb_hi_data), .out(gdata[k]));
      ttg_onehot_mux    #(.N(LANES), .W(ROB_TAG_W))       u_hr (.sel(lp_oh[k]), .data(wb_rob_tag), .out(grob[k]));
    end

    always_comb begin
      loc_granted[b] = '0;
      for (int l = 0; l < LANES; l++) begin
        loc_lane_idx[b][l] = '0;
        for (int k = 0; k < HI_BWR_K; k++) begin
          if (gk[k] && lp_oh[k][l]) begin
            loc_granted[b][l]  = 1'b1;
            loc_lane_idx[b][l] |= HI_IDX_W'(sidx[k]);
          end
        end
      end
    end

    logic [HI_LOCAL-1:0] amask, smask, pmask, free_d;
    always_comb begin
      amask = '0;
      for (int k = 0; k < HI_BWR_K; k++) if (gk[k]) amask |= sp_oh[k];
      smask = '0;
      pmask = '0;
      for (int h = 0; h < HI_LOCAL; h++) begin
        if (!loc_free_q[b][h] && loc_spec_q[b][h]) begin
          if (rob_flush_q) begin
            if (rob_flush_keep_head_q && (loc_rob_q[b][h] == {rob_flush_head_flag_q, rob_flush_head_idx_q}))
              pmask[h] = 1'b1;
            else
              smask[h] = 1'b1;
          end else if (dec_bcast_mispred &&
                       ttg_rob_younger(loc_rob_q[b][h][ROB_IDX_WIDTH-1:0], loc_rob_q[b][h][ROB_IDX_WIDTH],
                                       dec_bcast_redirect_rob_idx, dec_bcast_redirect_rob_flag)) begin
            smask[h] = 1'b1;
          end else if (ttg_rob_younger(rob_head_idx_q, rob_head_flag_q,
                                       loc_rob_q[b][h][ROB_IDX_WIDTH-1:0], loc_rob_q[b][h][ROB_IDX_WIDTH])) begin
            pmask[h] = 1'b1;
          end
        end
      end
      free_d = (loc_free_q[b] & ~amask) | smask | recl_loc[b];
    end
`ifndef SYNTHESIS
    assign loc_amask_dbg[b] = amask;
    assign loc_smask_dbg[b] = smask;
`endif

    // Popcount from pure FF loc_free_q[b] (decouples hi_low_q/hi_ge_q from WB/reclaim/mispred critical paths)
    ttg_popcount #(.N(HI_LOCAL), .CW(CNT_W)) u_lfc (.bits(loc_free_q[b]), .count(loc_free_cnt[b]));

    always_ff @(posedge clk) begin
      if (!rst_n) begin
        loc_free_q[b] <= '1;
        loc_spec_q[b] <= '0;
        for (int h = 0; h < HI_LOCAL; h++) loc_rob_q[b][h] <= '0;
      end else begin
        loc_free_q[b] <= free_d;
        for (int h = 0; h < HI_LOCAL; h++) begin
          if (amask[h])                             loc_spec_q[b][h] <= 1'b1;
          else if (smask[h] || pmask[h] || recl_loc[b][h]) loc_spec_q[b][h] <= 1'b0;
          for (int k = 0; k < HI_BWR_K; k++)
            if (gk[k] && sp_oh[k][h]) loc_rob_q[b][h] <= grob[k];
        end
      end
    end

    for (genvar h = 0; h < HI_LOCAL; h++) begin : g_le
      logic [HI_BWR_K-1:0] hh;
      logic [HI_W-1:0]     hw;
      for (genvar k = 0; k < HI_BWR_K; k++) begin : g_hh
        assign hh[k] = gk[k] && sp_oh[k][h];
      end
      ttg_onehot_mux #(.N(HI_BWR_K), .W(HI_W)) u_hw (.sel(hh), .data(gdata), .out(hw));
      always_ff @(posedge clk) begin
        if (!rst_n)    hi_loc_q[b][h] <= '0;
        else if (|hh)  hi_loc_q[b][h] <= hw;
      end
    end
  end

  // ---- Shared overflow spill pool allocation, lifecycle update & storage ----
  logic [LANES-1:0]     any_loc_granted;
  logic [LANES-1:0]     sh_req;
  logic [LANES-1:0]     slp_oh [HI_SWR_K];
  logic [HI_SWR_K-1:0]  slp_v;
  logic [HI_SHARED-1:0] ssp_oh [HI_SWR_K];
  logic [HI_SWR_K-1:0]  ssp_v;
  logic [HI_SWR_K-1:0]  sgk;
  logic [SH_IDX_W-1:0]  ssidx  [HI_SWR_K];
  logic [HI_W-1:0]      sgdata [HI_SWR_K];
  logic [ROB_TAG_W-1:0] sgrob  [HI_SWR_K];

  always_comb begin
    any_loc_granted = '0;
    for (int b = 0; b < NBANK; b++) any_loc_granted |= loc_granted[b];
    sh_req = wb_wide_req & ~any_loc_granted;
  end

  if (HI_SWR_K == 2) begin : g_slp2
    logic [LANES-1:0] sp1, sp2;
    assign sp1[0] = 1'b0;
    assign sp2[0] = 1'b0;
    for (genvar i = 1; i < LANES; i++) begin : g_sp
      assign sp1[i] = |sh_req[i-1:0];
      assign sp2[i] = |(sh_req[i-1:0] & sp1[i-1:0]);
    end
    assign slp_oh[0] = sh_req & ~sp1;
    assign slp_oh[1] = sh_req & sp1 & ~sp2;
    assign slp_v[0]  = |sh_req;
    assign slp_v[1]  = |(sh_req & sp1);
  end else begin : g_slpk
    ttg_pick_k #(.N(LANES), .K(HI_SWR_K)) u_slp (.req(sh_req), .pick_oh(slp_oh), .valid(slp_v));
  end

  if (HI_SWR_K == 2) begin : g_ssp2
    logic [HI_SHARED-1:0] srev_in, srev_oh, smsb_oh, slsb_oh;
    logic                 slsb_any, smsb_any;
    for (genvar h = 0; h < HI_SHARED; h++) begin : g_srev
      assign srev_in[h] = sh_free_q[HI_SHARED - 1 - h];
      assign smsb_oh[h] = srev_oh[HI_SHARED - 1 - h];
    end
    ttg_first_set #(.N(HI_SHARED)) u_ssp_lsb (.req(sh_free_q), .onehot(slsb_oh), .any(slsb_any));
    ttg_first_set #(.N(HI_SHARED)) u_ssp_msb (.req(srev_in),   .onehot(srev_oh), .any(smsb_any));
    assign ssp_oh[0] = slsb_oh;
    assign ssp_oh[1] = smsb_oh & ~slsb_oh;
    assign ssp_v[0]  = slsb_any & smsb_any;
    assign ssp_v[1]  = |(sh_free_q & ~slsb_oh);
  end else begin : g_sspk
    ttg_pick_k #(.N(HI_SHARED), .K(HI_SWR_K)) u_ssp (.req(sh_free_q), .pick_oh(ssp_oh), .valid(ssp_v));
  end

  for (genvar k = 0; k < HI_SWR_K; k++) begin : g_sk
    assign sgk[k] = slp_v[k] && ssp_v[k];
    ttg_onehot_to_idx #(.N(HI_SHARED))            u_ssi (.onehot(ssp_oh[k]), .idx(ssidx[k]));
    ttg_onehot_mux    #(.N(LANES), .W(HI_W))      u_shd (.sel(slp_oh[k]), .data(wb_hi_data), .out(sgdata[k]));
    ttg_onehot_mux    #(.N(LANES), .W(ROB_TAG_W)) u_shr (.sel(slp_oh[k]), .data(wb_rob_tag), .out(sgrob[k]));
  end

  logic [HI_SHARED-1:0] samask, ssmask, spmask, sh_free_d;
  logic [CNT_W-1:0]     sh_free_cnt;
  always_comb begin
    samask = '0;
    for (int k = 0; k < HI_SWR_K; k++) if (sgk[k]) samask |= ssp_oh[k];
    ssmask = '0;
    spmask = '0;
    for (int h = 0; h < HI_SHARED; h++) begin
      if (!sh_free_q[h] && sh_spec_q[h]) begin
        if (rob_flush_q) begin
          if (rob_flush_keep_head_q && (sh_rob_q[h] == {rob_flush_head_flag_q, rob_flush_head_idx_q}))
            spmask[h] = 1'b1;
          else
            ssmask[h] = 1'b1;
        end else if (dec_bcast_mispred &&
                     ttg_rob_younger(sh_rob_q[h][ROB_IDX_WIDTH-1:0], sh_rob_q[h][ROB_IDX_WIDTH],
                                     dec_bcast_redirect_rob_idx, dec_bcast_redirect_rob_flag)) begin
          ssmask[h] = 1'b1;
        end else if (ttg_rob_younger(rob_head_idx_q, rob_head_flag_q,
                                     sh_rob_q[h][ROB_IDX_WIDTH-1:0], sh_rob_q[h][ROB_IDX_WIDTH])) begin
          spmask[h] = 1'b1;
        end
      end
    end
    sh_free_d = (sh_free_q & ~samask) | ssmask | recl_sh;
  end

  // Popcount from pure FF sh_free_q (decouples hi_low_q/hi_ge_q from WB/reclaim/mispred critical paths)
  ttg_popcount #(.N(HI_SHARED), .CW(CNT_W)) u_sfc (.bits(sh_free_q), .count(sh_free_cnt));

  // Balanced 2-level min across 4 banks: min_b(loc[b] + sh) == min_b(loc[b]) + sh
  logic [CNT_W-1:0] min_loc_01, min_loc_23, min_loc, min_reach_free;
  assign min_loc_01     = (loc_free_cnt[0] < loc_free_cnt[1]) ? loc_free_cnt[0] : loc_free_cnt[1];
  assign min_loc_23     = (loc_free_cnt[2] < loc_free_cnt[3]) ? loc_free_cnt[2] : loc_free_cnt[3];
  assign min_loc        = (min_loc_01 < min_loc_23) ? min_loc_01 : min_loc_23;
  assign min_reach_free = min_loc + sh_free_cnt;

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      sh_free_q <= '1;
      sh_spec_q <= '0;
      hi_low_q  <= 1'b0;
      hi_ge_q   <= '1;
      for (int h = 0; h < HI_SHARED; h++) sh_rob_q[h] <= '0;
    end else begin
      sh_free_q <= sh_free_d;
      hi_low_q  <= (min_reach_free < CNT_W'(HI_THRESH));
      for (int i = 1; i <= DECODE_WIDTH; i++) hi_ge_q[i] <= (min_reach_free >= CNT_W'(i));
      for (int h = 0; h < HI_SHARED; h++) begin
        if (samask[h])                             sh_spec_q[h] <= 1'b1;
        else if (ssmask[h] || spmask[h] || recl_sh[h]) sh_spec_q[h] <= 1'b0;
        for (int k = 0; k < HI_SWR_K; k++)
          if (sgk[k] && ssp_oh[k][h]) sh_rob_q[h] <= sgrob[k];
      end
    end
  end

  for (genvar h = 0; h < HI_SHARED; h++) begin : g_se
    logic [HI_SWR_K-1:0] hh;
    logic [HI_W-1:0]     hw;
    for (genvar k = 0; k < HI_SWR_K; k++) begin : g_shh
      assign hh[k] = sgk[k] && ssp_oh[k][h];
    end
    ttg_onehot_mux #(.N(HI_SWR_K), .W(HI_W)) u_shw (.sel(hh), .data(sgdata), .out(hw));
    always_ff @(posedge clk) begin
      if (!rst_n)   hi_sh_q[h] <= '0;
      else if (|hh) hi_sh_q[h] <= hw;
    end
  end

  // ---- Per-lane grant assembly & 1-stage parallel pairwise ROB-oldest overflow selection ----
  logic [LANES-1:0]    lane_granted;
  logic [LANES-1:0]    lane_ovf;
  logic [HI_IDX_W-1:0] lane_hi_idx [LANES];

  always_comb begin
    logic                sg;
    logic [HI_IDX_W-1:0] sidx_l;
    for (int l = 0; l < LANES; l++) begin
      sg     = 1'b0;
      sidx_l = '0;
      for (int k = 0; k < HI_SWR_K; k++) begin
        if (sgk[k] && slp_oh[k][l]) begin
          sg     = 1'b1;
          sidx_l |= HI_IDX_W'(HI_LOCAL) + HI_IDX_W'(ssidx[k]);
        end
      end
      lane_granted[l] = any_loc_granted[l] | sg;
      lane_hi_idx[l]  = sidx_l;
      for (int b = 0; b < NBANK; b++) lane_hi_idx[l] |= loc_lane_idx[b][l];
      lane_ovf[l] = wb_wide_req[l] && !lane_granted[l];
    end
  end

  // Pairwise age matrix computed at t=0 from pure FF wb_rob_tag[0..LANES-1] (eliminates 4-stage serial tree)
  logic [LANES-1:0]     age_beats [LANES];
  logic [LANES-1:0]     oldest_ovf_oh;
  logic [ROB_TAG_W-1:0] ovf_tag;

  for (genvar i = 0; i < LANES; i++) begin : g_age_i
    assign age_beats[i][i] = 1'b1;
    for (genvar j = i + 1; j < LANES; j++) begin : g_age_j
      logic i_older_j;
      // Strict total order: older ROB wins; equal tags tie-break to lower lane i < j
      assign i_older_j       = (wb_rob_tag[i] == wb_rob_tag[j]) ||
                               ttg_rob_younger(wb_rob_idx[j], wb_rob_flag[j], wb_rob_idx[i], wb_rob_flag[i]);
      assign age_beats[i][j] = i_older_j;
      assign age_beats[j][i] = !i_older_j;
    end
  end

  for (genvar i = 0; i < LANES; i++) begin : g_ovf_oh
    assign oldest_ovf_oh[i] = lane_ovf[i] && (&(~lane_ovf | age_beats[i]));
  end

  ttg_onehot_mux #(.N(LANES), .W(ROB_TAG_W)) u_ovf_tag (
    .sel  (oldest_ovf_oh),
    .data (wb_rob_tag),
    .out  (ovf_tag)
  );

  assign hi_ovf_valid    = |lane_ovf;
  assign hi_ovf_rob_idx  = ovf_tag[ROB_IDX_WIDTH-1:0];
  assign hi_ovf_rob_flag = ovf_tag[ROB_IDX_WIDTH];

  // ---- Primary array write (256 x 46b via 2x(4->16) factored decode + 11:1 one-hot mux) ----
  logic [LANES-1:0][WR_LO_N-1:0] wb_dec_lo;
  logic [LANES-1:0][WR_HI_N-1:0] wb_dec_hi;
  logic [ENTRY_W-1:0]            wb_entry_data [LANES];

  for (genvar l = 0; l < LANES; l++) begin : g_wdec
    for (genvar d = 0; d < WR_LO_N; d++) begin : g_lo
      localparam logic [WR_LO_W-1:0] D_LO = WR_LO_W'(d);
      assign wb_dec_lo[l][d] = wb_surv[l] && (wb_dest_preg[l][WR_LO_W-1:0] == D_LO);
    end
    for (genvar d = 0; d < WR_HI_N; d++) begin : g_hi
      localparam logic [WR_HI_W-1:0] D_HI = WR_HI_W'(d);
      assign wb_dec_hi[l][d] = (wb_dest_preg[l][WR_LO_W +: WR_HI_W] == D_HI);
    end
    assign wb_entry_data[l] = {lane_granted[l], lane_hi_idx[l], wb_result[l][LO_W-1:0]};
  end

  for (genvar p = 0; p < NREG; p++) begin : g_reg
    localparam logic [INT_W-1:0] P_IDX = INT_W'(p);
    localparam int P_LO = int'(P_IDX[WR_LO_W-1:0]);
    localparam int P_HI = int'(P_IDX[WR_LO_W +: WR_HI_W]);
    logic [LANES-1:0]   lane_hits;
    logic [ENTRY_W-1:0] wdata;
    for (genvar l = 0; l < LANES; l++) begin : g_hit
      assign lane_hits[l] = wb_dec_lo[l][P_LO] & wb_dec_hi[l][P_HI];
    end
    ttg_onehot_mux #(.N(LANES), .W(ENTRY_W)) u_wdata (
      .sel  (lane_hits),
      .data (wb_entry_data),
      .out  (wdata)
    );
    always_ff @(posedge clk) begin
      if (!rst_n || p == 0) begin
        reg_file_q[p] <= '0;
        hi_meta_q[p]  <= '0;
      end else if (|lane_hits) begin
        reg_file_q[p] <= wdata[LO_W-1:0];
        hi_meta_q[p]  <= wdata[LO_W +: META_W];
      end
    end
  end

  // ---- Banked 4B x 4R Read ----
  // When PRE_HI_SEL == 1 (Wave 9 Track 6 #22):
  //   - Primary 8:1->8:1 banked read drops from 46b -> 40b (reg_file_q ONLY, -13% load on bank_rd_lo/hi).
  //   - At t=0 from pure-FF req_preg[0..NREQ-1] + hi_meta_q[0..NREG-1], pre-read & pre-decode 13b Hi select
  //     {hi_valid, h1_oh8[7:0], h0_oh[3:0]} (~0.25 ns, ready well before bank_rd_grant arrives at ~0.43 ns).
  //   - Each (b, k) bank read port muxes the 13b pre-decoded Hi select via a 4-chunk balanced 19:1 mux in
  //     parallel with u_bank_arb's g_addr19, then drives a flat 1-stage 4:1 (h0_oh) -> 8:1 (h1_oh8) 24b Hi
  //     pool mux + single OR2 sign-ext merge -> Hi[63:40] arrives <= Lo[39:0] (-240 ps vs 2-stage indirection!).
  localparam int HI_SEL_W = 1 + 8 + 4; // {rd_hi_valid, h1_oh8[7:0], h0_oh[3:0]}
  /* verilator lint_off UNUSEDSIGNAL */ // waiver: unused when PRE_HI_SEL == 0
  logic [HI_SEL_W-1:0] req_hi_sel [NREQ];
  /* verilator lint_on UNUSEDSIGNAL */

  if (PRE_HI_SEL) begin : g_pre_hi_meta
    for (genvar r = 0; r < NREQ; r++) begin : g_req_hm
      logic [META_W-1:0] b_meta [NBANK];
      logic [META_W-1:0] rm;
      logic [ROW_W-1:0]  r_row;
      logic [BANK_W-1:0] r_bk;
      logic              rm_v;
      logic [3:0]        rm_h0;
      logic [7:0]        rm_h1_8;
      assign r_row = req_preg[r][BANK_W +: ROW_W];
      assign r_bk  = req_preg[r][BANK_W-1:0];
      for (genvar b = 0; b < NBANK; b++) begin : g_rb
        logic [META_W-1:0] bank_m [NREG / NBANK];
        for (genvar rw = 0; rw < NREG / NBANK; rw++) begin : g_rm
          assign bank_m[rw] = hi_meta_q[rw * NBANK + b];
        end
        assign b_meta[b] = bank_m[r_row];
      end
      assign rm   = b_meta[r_bk];
      assign rm_v = rm[HI_IDX_W];
      for (genvar i = 0; i < 4; i++) begin : g_rh0
        assign rm_h0[i] = (rm[1:0] == 2'(i));
      end
      for (genvar i = 0; i < 8; i++) begin : g_rh1
        assign rm_h1_8[i] = rm_v && (rm[4:2] == 3'(i));
      end
      assign req_hi_sel[r] = {rm_v, rm_h1_8, rm_h0};
    end
  end else begin : g_no_pre_hi_meta
    for (genvar r = 0; r < NREQ; r++) begin : g_zero
      assign req_hi_sel[r] = '0;
    end
  end

  for (genvar b = 0; b < NBANK; b++) begin : g_bank
    logic [HI_W-1:0] bank_hi_view [HI_REACH];
    for (genvar i = 0; i < HI_LOCAL; i++) begin : g_vloc
      assign bank_hi_view[i] = hi_loc_q[b][i];
    end
    for (genvar i = 0; i < HI_SHARED; i++) begin : g_vsh
      assign bank_hi_view[HI_LOCAL + i] = hi_sh_q[i];
    end

    for (genvar k = 0; k < BANK_NRD; k++) begin : g_rd
      localparam int BK = b * BANK_NRD + k;

      if (PRE_HI_SEL) begin : g_rd_pre
        logic [NREQ-1:0]     bk_grant;
        logic [HI_SEL_W-1:0] rd_hi_sel;
        logic                rd_hi_valid;
        logic [3:0]          h0_oh;
        logic [7:0]          h1_oh8;
        logic [HI_W-1:0]     hgrp8 [8];
        logic [HI_W-1:0]     hhp0_n, hhp1_n, hhp2_n, hhp3_n, hhq0, hhq1;
        logic                rd_lo_sign;
        logic                sext_one_n;
        (* dont_touch = "true" *) logic [LO_W-1:0] lo_half0_n, lo_half1_n;
        (* dont_touch = "true" *) logic [HI_W-1:0] hi_pool_n;

        // W10-T3: balanced 2-level inverting AOI22/OAI22 -> NOR2 readout reduction (eliminates slow
        // OR4V1 stacking) feeding N_RD_GRP replicated final NAND2 output drivers (fo=16 -> 4-5).
        if ((ROW_LO_N == 8) && (ROW_HI_N == 8)) begin : g_lo_bal8
          logic [ROW_LO_N-1:0] lo_sel;
          logic [ROW_HI_N-1:0] hi_sel_n;
          logic [LO_W-1:0]     grp_lo_n [ROW_HI_N];
          logic [LO_W-1:0]     hp0, hp1, hp2, hp3;
          assign lo_sel   = bank_rd_lo[BK * ROW_LO_N +: ROW_LO_N];
          assign hi_sel_n = ~bank_rd_hi[BK * ROW_HI_N +: ROW_HI_N];
          for (genvar hi = 0; hi < ROW_HI_N; hi++) begin : g_hi
            logic [LO_W-1:0] grp_in [ROW_LO_N];
            logic [LO_W-1:0] lp0_n, lp1_n, lp2_n, lp3_n, lq0, lq1;
            for (genvar lo = 0; lo < ROW_LO_N; lo++) begin : g_lo
              localparam int PID = (hi * ROW_LO_N + lo) * NBANK + b;
              assign grp_in[lo] = reg_file_q[PID];
            end
            assign lp0_n = ~((grp_in[0] & {LO_W{lo_sel[0]}}) | (grp_in[1] & {LO_W{lo_sel[1]}}));
            assign lp1_n = ~((grp_in[2] & {LO_W{lo_sel[2]}}) | (grp_in[3] & {LO_W{lo_sel[3]}}));
            assign lp2_n = ~((grp_in[4] & {LO_W{lo_sel[4]}}) | (grp_in[5] & {LO_W{lo_sel[5]}}));
            assign lp3_n = ~((grp_in[6] & {LO_W{lo_sel[6]}}) | (grp_in[7] & {LO_W{lo_sel[7]}}));
            assign lq0   = ~(lp0_n & lp1_n);
            assign lq1   = ~(lp2_n & lp3_n);
            assign grp_lo_n[hi] = ~(lq0 | lq1);
          end
          assign hp0        = ~((grp_lo_n[0] | {LO_W{hi_sel_n[0]}}) & (grp_lo_n[1] | {LO_W{hi_sel_n[1]}}));
          assign hp1        = ~((grp_lo_n[2] | {LO_W{hi_sel_n[2]}}) & (grp_lo_n[3] | {LO_W{hi_sel_n[3]}}));
          assign hp2        = ~((grp_lo_n[4] | {LO_W{hi_sel_n[4]}}) & (grp_lo_n[5] | {LO_W{hi_sel_n[5]}}));
          assign hp3        = ~((grp_lo_n[6] | {LO_W{hi_sel_n[6]}}) & (grp_lo_n[7] | {LO_W{hi_sel_n[7]}}));
          assign lo_half0_n = ~(hp0 | hp1);
          assign lo_half1_n = ~(hp2 | hp3);
        end else begin : g_lo_gen
          logic [LO_W-1:0] grp_lo [ROW_HI_N];
          logic [LO_W-1:0] rd_lo_g0;
          for (genvar hi = 0; hi < ROW_HI_N; hi++) begin : g_hi
            logic [LO_W-1:0] grp_in [ROW_LO_N];
            for (genvar lo = 0; lo < ROW_LO_N; lo++) begin : g_lo
              localparam int PID = (hi * ROW_LO_N + lo) * NBANK + b;
              assign grp_in[lo] = reg_file_q[PID];
            end
            ttg_onehot_mux #(.N(ROW_LO_N), .W(LO_W)) u_lo (
              .sel  (bank_rd_lo[BK * ROW_LO_N +: ROW_LO_N]),
              .data (grp_in),
              .out  (grp_lo[hi])
            );
          end
          ttg_onehot_mux #(.N(ROW_HI_N), .W(LO_W)) u_hi (
            .sel  (bank_rd_hi[BK * ROW_HI_N +: ROW_HI_N]),
            .data (grp_lo),
            .out  (rd_lo_g0)
          );
          assign lo_half0_n = ~rd_lo_g0;
          assign lo_half1_n = '1;
        end

        // Balanced 4-chunk 19:1 pre-decoded Hi select mux (runs in parallel with u_bank_arb g_addr19)
        assign bk_grant = bank_rd_grant[BK * NREQ +: NREQ];
        if (NREQ == 19) begin : g_hsel19
          (* dont_touch = "true" *) logic [HI_SEL_W-1:0] hch0, hch1, hch2, hch3;
          logic [HI_SEL_W-1:0] hg0 [5], hg1 [5], hg2 [5], hg3 [4];
          for (genvar j = 0; j < 5; j++) begin : g_hc012
            assign hg0[j] = req_hi_sel[j]      & {HI_SEL_W{bk_grant[j]}};
            assign hg1[j] = req_hi_sel[5 + j]  & {HI_SEL_W{bk_grant[5 + j]}};
            assign hg2[j] = req_hi_sel[10 + j] & {HI_SEL_W{bk_grant[10 + j]}};
          end
          for (genvar j = 0; j < 4; j++) begin : g_hc3
            assign hg3[j] = req_hi_sel[15 + j] & {HI_SEL_W{bk_grant[15 + j]}};
          end
          assign hch0 = (hg0[0] | hg0[1]) | ((hg0[2] | hg0[3]) | hg0[4]);
          assign hch1 = (hg1[0] | hg1[1]) | ((hg1[2] | hg1[3]) | hg1[4]);
          assign hch2 = (hg2[0] | hg2[1]) | ((hg2[2] | hg2[3]) | hg2[4]);
          assign hch3 = (hg3[0] | hg3[1]) |  (hg3[2] | hg3[3]);
          assign rd_hi_sel = (hch0 | hch1) | (hch2 | hch3);
        end else begin : g_hsel_gen
          ttg_onehot_mux #(.N(NREQ), .W(HI_SEL_W)) u_hsel (
            .sel  (bk_grant),
            .data (req_hi_sel),
            .out  (rd_hi_sel)
          );
        end

        assign h0_oh       = rd_hi_sel[3:0];
        assign h1_oh8      = rd_hi_sel[11:4];
        assign rd_hi_valid = rd_hi_sel[12];

        // Flat 4:1 (h0_oh) -> balanced 2-level AOI22/NAND2/NOR2 8:1 (h1_oh8) 24-bit Hi read;
        // h1_oh8==0 when !rd_hi_valid -> hi_pool_n=='1. Final NAND2 fuses sign-ext per consumer group.
        for (genvar q = 0; q < 8; q++) begin : g_hq
          logic [HI_W-1:0] hin [4];
          for (genvar i = 0; i < 4; i++) begin : g_in
            assign hin[i] = bank_hi_view[q * 4 + i];
          end
          ttg_onehot_mux #(.N(4), .W(HI_W)) u_h0 (.sel(h0_oh), .data(hin), .out(hgrp8[q]));
        end
        assign hhp0_n    = ~((hgrp8[0] & {HI_W{h1_oh8[0]}}) | (hgrp8[1] & {HI_W{h1_oh8[1]}}));
        assign hhp1_n    = ~((hgrp8[2] & {HI_W{h1_oh8[2]}}) | (hgrp8[3] & {HI_W{h1_oh8[3]}}));
        assign hhp2_n    = ~((hgrp8[4] & {HI_W{h1_oh8[4]}}) | (hgrp8[5] & {HI_W{h1_oh8[5]}}));
        assign hhp3_n    = ~((hgrp8[6] & {HI_W{h1_oh8[6]}}) | (hgrp8[7] & {HI_W{h1_oh8[7]}}));
        assign hhq0      = ~(hhp0_n & hhp1_n);
        assign hhq1      = ~(hhp2_n & hhp3_n);
        assign hi_pool_n = ~(hhq0 | hhq1);

        assign rd_lo_sign = ~(lo_half0_n[LO_W-1] & lo_half1_n[LO_W-1]);
        assign sext_one_n = ~(!rd_hi_valid && rd_lo_sign);

        for (genvar g = 0; g < N_RD_GRP; g++) begin : g_rd_grp
          localparam int G_OFF = (g * NBANK * BANK_NRD + BK) * XLEN_BITS;
          (* dont_touch = "true" *) logic [LO_W-1:0] rd_lo_g;
          (* dont_touch = "true" *) logic [HI_W-1:0] rd_hi_g;
          assign rd_lo_g = ~(lo_half0_n & lo_half1_n);
          assign rd_hi_g = ~(hi_pool_n  & {HI_W{sext_one_n}});
          assign bank_rd_data[G_OFF +: XLEN_BITS] = {rd_hi_g, rd_lo_g};
        end

`ifndef SYNTHESIS
        // SVA equivalence oracle: PRE_HI_SEL must match 64:1 hi_meta_q lookup on every active bank read port
        logic [META_W-1:0] ref_m_grp [ROW_HI_N];
        logic [META_W-1:0] ref_meta;
        for (genvar hi = 0; hi < ROW_HI_N; hi++) begin : g_sva_hi
          logic [META_W-1:0] m_in [ROW_LO_N];
          for (genvar lo = 0; lo < ROW_LO_N; lo++) begin : g_sva_lo
            localparam int PID = (hi * ROW_LO_N + lo) * NBANK + b;
            assign m_in[lo] = hi_meta_q[PID];
          end
          ttg_onehot_mux #(.N(ROW_LO_N), .W(META_W)) u_sva_lo (
            .sel  (bank_rd_lo[BK * ROW_LO_N +: ROW_LO_N]),
            .data (m_in),
            .out  (ref_m_grp[hi])
          );
        end
        ttg_onehot_mux #(.N(ROW_HI_N), .W(META_W)) u_sva_hi (
          .sel  (bank_rd_hi[BK * ROW_HI_N +: ROW_HI_N]),
          .data (ref_m_grp),
          .out  (ref_meta)
        );
        always_ff @(posedge clk) if (rst_n) begin
          assert ($onehot0(bk_grant))
            else $error("prf_regfile: non-onehot0 bank_rd_grant bank=%0d k=%0d g=%b", b, k, bk_grant);
          if (|bk_grant) begin
            assert (rd_hi_valid === ref_meta[HI_IDX_W])
              else $error("prf_regfile: PRE_HI_SEL hi_valid mismatch b=%0d k=%0d got=%0b ref=%0b",
                          b, k, rd_hi_valid, ref_meta[HI_IDX_W]);
            assert (h0_oh === (4'd1 << ref_meta[1:0]))
              else $error("prf_regfile: PRE_HI_SEL h0_oh mismatch b=%0d k=%0d got=%b ref=%b",
                          b, k, h0_oh, 4'd1 << ref_meta[1:0]);
            assert (h1_oh8 === (ref_meta[HI_IDX_W] ? (8'd1 << ref_meta[4:2]) : 8'd0))
              else $error("prf_regfile: PRE_HI_SEL h1_oh8 mismatch b=%0d k=%0d got=%b ref=%b",
                          b, k, h1_oh8, ref_meta[HI_IDX_W] ? (8'd1 << ref_meta[4:2]) : 8'd0);
          end else begin
            assert ((bank_rd_lo[BK * ROW_LO_N +: ROW_LO_N] == '0) &&
                    (bank_rd_hi[BK * ROW_HI_N +: ROW_HI_N] == '0))
              else $error("prf_regfile: PRE_HI_SEL bk_grant=0 while bank_rd_lo/hi nonzero b=%0d k=%0d", b, k);
          end
        end
`endif
      end else begin : g_rd_legacy
        logic [LO_W-1:0]     rd_lo;
        logic [HI_W-1:0]     rd_hi_final;
        logic [ENTRY_W-1:0]  grp_data [ROW_HI_N];
        logic [ENTRY_W-1:0]  rd_entry;
        logic                rd_hi_valid;
        logic [HI_IDX_W-1:0] rd_hi_idx;
        logic [3:0]          h0_oh, h1_oh;
        logic [HI_W-1:0]     half_out [2];

        for (genvar hi = 0; hi < ROW_HI_N; hi++) begin : g_hi
          logic [ENTRY_W-1:0] grp_in [ROW_LO_N];
          for (genvar lo = 0; lo < ROW_LO_N; lo++) begin : g_lo
            localparam int PID = (hi * ROW_LO_N + lo) * NBANK + b;
            assign grp_in[lo] = {hi_meta_q[PID], reg_file_q[PID]};
          end
          ttg_onehot_mux #(.N(ROW_LO_N), .W(ENTRY_W)) u_lo (
            .sel  (bank_rd_lo[BK * ROW_LO_N +: ROW_LO_N]),
            .data (grp_in),
            .out  (grp_data[hi])
          );
        end
        ttg_onehot_mux #(.N(ROW_HI_N), .W(ENTRY_W)) u_hi (
          .sel  (bank_rd_hi[BK * ROW_HI_N +: ROW_HI_N]),
          .data (grp_data),
          .out  (rd_entry)
        );

        assign rd_lo       = rd_entry[LO_W-1:0];
        assign rd_hi_valid = rd_entry[LO_W + HI_IDX_W];
        assign rd_hi_idx   = rd_entry[LO_W +: HI_IDX_W];

        for (genvar i = 0; i < 4; i++) begin : g_hdec
          assign h0_oh[i] = (rd_hi_idx[1:0] == 2'(i));
          assign h1_oh[i] = (rd_hi_idx[3:2] == 2'(i));
        end

        for (genvar half = 0; half < 2; half++) begin : g_half
          logic [HI_W-1:0] hgrp [4];
          for (genvar q = 0; q < 4; q++) begin : g_q
            logic [HI_W-1:0] hin [4];
            for (genvar i = 0; i < 4; i++) begin : g_in
              assign hin[i] = bank_hi_view[half * 16 + q * 4 + i];
            end
            ttg_onehot_mux #(.N(4), .W(HI_W)) u_h0 (.sel(h0_oh), .data(hin), .out(hgrp[q]));
          end
          ttg_onehot_mux #(.N(4), .W(HI_W)) u_h1 (.sel(h1_oh), .data(hgrp), .out(half_out[half]));
        end

        assign rd_hi_final = !rd_hi_valid ? {HI_W{rd_lo[LO_W-1]}} :
                             rd_hi_idx[4] ? half_out[1] : half_out[0];
        for (genvar g = 0; g < N_RD_GRP; g++) begin : g_rd_grp_leg
          localparam int G_OFF = (g * NBANK * BANK_NRD + BK) * XLEN_BITS;
          assign bank_rd_data[G_OFF +: XLEN_BITS] = {rd_hi_final, rd_lo};
        end
      end
    end
  end

`ifdef RVFI
`ifndef SYNTHESIS
  always_comb begin
    for (int k = 0; k < COMMIT_WIDTH; k++) begin
      if (rvfi_rd_preg[k] < PRF_IDX_WIDTH'(NREG)) begin
        logic [INT_W-1:0]    rp;
        logic [LO_W-1:0]     rlo;
        logic [META_W-1:0]   rmeta;
        logic [HI_IDX_W-1:0] ridx;
        logic [HI_W-1:0]     rhi;
        rp    = rvfi_rd_preg[k][INT_W-1:0];
        rlo   = reg_file_q[rp];
        rmeta = hi_meta_q[rp];
        ridx  = rmeta[HI_IDX_W-1:0];
        if (!rmeta[HI_IDX_W])              rhi = {HI_W{rlo[LO_W-1]}};
        else if (ridx < HI_IDX_W'(HI_LOCAL)) rhi = hi_loc_q[rp[BANK_W-1:0]][ridx];
        else                               rhi = hi_sh_q[ridx - HI_IDX_W'(HI_LOCAL)];
        rvfi_rd_rdata[k] = {rhi, rlo};
      end else begin
        rvfi_rd_rdata[k] = '0;
      end
    end
  end
`endif
`endif

`ifndef SYNTHESIS
  // ---- S6a Formal/Simulation Conservation & Lifecycle SVA (0 synthesis cost) ----
  // Shadow owner tracking proves:
  //   1) popcount(all_free_masks) + live_hi_count == HI_TOT (92) every cycle;
  //   2) hi_idx uniqueness across all live wide physical registers;
  //   3) zero double-free, zero reclaim of free/speculative slots, zero alloc-on-occupied;
  //   4) p0 permanently narrow zero.
  logic [INT_W-1:0] loc_owner_q [NBANK][HI_LOCAL];
  logic [INT_W-1:0] sh_owner_q  [HI_SHARED];
  logic [INT_W-1:0] loc_owner_d [NBANK][HI_LOCAL];
  logic [INT_W-1:0] sh_owner_d  [HI_SHARED];

  always_comb begin
    for (int b = 0; b < NBANK; b++) begin
      for (int h = 0; h < HI_LOCAL; h++) begin
        loc_owner_d[b][h] = (loc_smask_dbg[b][h] || recl_loc[b][h]) ? '0 : loc_owner_q[b][h];
      end
    end
    for (int h = 0; h < HI_SHARED; h++) begin
      sh_owner_d[h] = (ssmask[h] || recl_sh[h]) ? '0 : sh_owner_q[h];
    end
    for (int l = 0; l < LANES; l++) begin
      if (lane_granted[l]) begin
        if (lane_hi_idx[l] < HI_IDX_W'(HI_LOCAL))
          loc_owner_d[wb_dest_preg[l][BANK_W-1:0]][lane_hi_idx[l]] = wb_dest_preg[l][INT_W-1:0];
        else
          sh_owner_d[SH_IDX_W'(lane_hi_idx[l] - HI_IDX_W'(HI_LOCAL))] = wb_dest_preg[l][INT_W-1:0];
      end
    end
  end

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      for (int b = 0; b < NBANK; b++)
        for (int h = 0; h < HI_LOCAL; h++) loc_owner_q[b][h] <= '0;
      for (int h = 0; h < HI_SHARED; h++) sh_owner_q[h] <= '0;
    end else begin
      for (int b = 0; b < NBANK; b++)
        for (int h = 0; h < HI_LOCAL; h++) loc_owner_q[b][h] <= loc_owner_d[b][h];
      for (int h = 0; h < HI_SHARED; h++) sh_owner_q[h] <= sh_owner_d[h];
    end
  end

  logic sva_recl_err, sva_biject_err, sva_cons_err;
  int   sva_free_sum, sva_live_sum;
  always_comb begin
    logic [NREG-1:0]      seen_owner;
    logic [HI_LOCAL-1:0]  recl_loc_seen [NBANK];
    logic [HI_SHARED-1:0] recl_sh_seen;
    logic [HI_IDX_W-1:0]  ri;
    logic [BANK_W-1:0]    rb;
    logic [INT_W-1:0]     rp, op;
    logic [SH_IDX_W-1:0]  rsi;
    sva_recl_err   = 1'b0;
    sva_biject_err = 1'b0;
    sva_cons_err   = 1'b0;
    sva_free_sum   = 0;
    sva_live_sum   = 0;
    seen_owner     = '0;
    ri             = '0;
    rb             = '0;
    rp             = '0;
    op             = '0;
    rsi            = '0;
    for (int b = 0; b < NBANK; b++) recl_loc_seen[b] = '0;
    recl_sh_seen = '0;

    for (int c = 0; c < COMMIT_WIDTH; c++) begin
      if (reclaim_valid[c] && (reclaim_preg[c] < PRF_IDX_WIDTH'(NREG)) &&
          (reclaim_preg[c][INT_W-1:0] != '0) && recl_meta[c][HI_IDX_W]) begin
        ri = recl_meta[c][HI_IDX_W-1:0];
        rb = reclaim_preg[c][BANK_W-1:0];
        rp = reclaim_preg[c][INT_W-1:0];
        if (ri < HI_IDX_W'(HI_LOCAL)) begin
          if (loc_free_q[rb][ri] || loc_spec_q[rb][ri] ||
              loc_owner_q[rb][ri] != rp || recl_loc_seen[rb][ri])
            sva_recl_err = 1'b1;
          recl_loc_seen[rb][ri] = 1'b1;
        end else begin
          rsi = SH_IDX_W'(ri - HI_IDX_W'(HI_LOCAL));
          if (sh_free_q[rsi] || sh_spec_q[rsi] ||
              sh_owner_q[rsi] != rp || recl_sh_seen[rsi])
            sva_recl_err = 1'b1;
          recl_sh_seen[rsi] = 1'b1;
        end
      end
    end

    for (int b = 0; b < NBANK; b++) begin
      for (int h = 0; h < HI_LOCAL; h++) begin
        if (loc_free_q[b][h]) begin
          sva_free_sum++;
          if (loc_owner_q[b][h] != '0) sva_biject_err = 1'b1;
        end else begin
          op = loc_owner_q[b][h];
          sva_live_sum++;
          if (op == '0 || op[BANK_W-1:0] != BANK_W'(b) || seen_owner[op] ||
              hi_meta_q[op] != {1'b1, HI_IDX_W'(h)})
            sva_biject_err = 1'b1;
          seen_owner[op] = 1'b1;
        end
      end
    end
    for (int h = 0; h < HI_SHARED; h++) begin
      if (sh_free_q[h]) begin
        sva_free_sum++;
        if (sh_owner_q[h] != '0) sva_biject_err = 1'b1;
      end else begin
        op = sh_owner_q[h];
        sva_live_sum++;
        if (op == '0 || seen_owner[op] ||
            hi_meta_q[op] != {1'b1, HI_IDX_W'(HI_LOCAL + h)})
          sva_biject_err = 1'b1;
        seen_owner[op] = 1'b1;
      end
    end
    sva_cons_err = (sva_free_sum + sva_live_sum != HI_TOT);
  end

  always_ff @(posedge clk) if (rst_n) begin : g_s6a_sva
    assert (reg_file_q[0] == '0 && hi_meta_q[0] == '0)
      else $error("prf_regfile: p0 must remain narrow zero");
    for (int b = 0; b < NBANK; b++) begin
      assert ((loc_amask_dbg[b] & ~loc_free_q[b]) == '0)
        else $error("prf_regfile: local alloc on occupied slot bank=%0d", b);
      assert ((loc_amask_dbg[b] & (loc_smask_dbg[b] | recl_loc[b])) == '0)
        else $error("prf_regfile: local alloc overlaps free bank=%0d", b);
      assert ((loc_smask_dbg[b] & recl_loc[b]) == '0)
        else $error("prf_regfile: local squash overlaps reclaim bank=%0d", b);
      assert ((loc_free_q[b] & loc_spec_q[b]) == '0)
        else $error("prf_regfile: local free slot still marked spec bank=%0d", b);
    end
    assert ((samask & ~sh_free_q) == '0)
      else $error("prf_regfile: shared alloc on occupied slot");
    assert ((samask & (ssmask | recl_sh)) == '0)
      else $error("prf_regfile: shared alloc overlaps free");
    assert ((ssmask & recl_sh) == '0)
      else $error("prf_regfile: shared squash overlaps reclaim");
    assert ((sh_free_q & sh_spec_q) == '0)
      else $error("prf_regfile: shared free slot still marked spec");
    assert (!sva_recl_err)
      else $error("prf_regfile: illegal/double/speculative Hi reclaim");
    assert (!sva_biject_err)
      else $error("prf_regfile: Hi slot owner bijection/uniqueness broken");
    assert (!sva_cons_err)
      else $error("prf_regfile: Hi conservation broken free=%0d live=%0d != %0d",
                  sva_free_sum, sva_live_sum, HI_TOT);
  end
`endif

endmodule

`default_nettype wire
