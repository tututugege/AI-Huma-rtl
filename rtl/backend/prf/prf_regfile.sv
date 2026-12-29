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
  parameter bit BANKED_5W    = 1'b0,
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

  // 4-gate zero-XOR carry-out-only unsigned 8-bit magnitude compare (a > b)
  function automatic logic u_gt8(input logic [7:0] a, input logic [7:0] b);
    logic [7:0] g0;
    logic [7:1] p0;
    logic [3:0] g1;
    logic [3:1] p1;
    logic [1:0] g2;
    logic       p2_1;
    for (int i = 0; i < 8; i++) g0[i] = a[i] & ~b[i];
    for (int i = 1; i < 8; i++) p0[i] = a[i] | ~b[i];
    for (int j = 0; j < 4; j++) g1[j] = g0[2*j + 1] | (p0[2*j + 1] & g0[2*j]);
    for (int j = 1; j < 4; j++) p1[j] = p0[2*j + 1] & p0[2*j];
    g2[0] = g1[1] | (p1[1] & g1[0]);
    g2[1] = g1[3] | (p1[3] & g1[2]);
    p2_1  = p1[3] & p1[2];
    return g2[1] | (p2_1 & g2[0]);
  endfunction

  // 5-gate zero-XOR ROB age compare: (a_flag == b_flag) ? (a_idx > b_idx) : (a_idx < b_idx)
  function automatic logic rob_younger_fast(
    input logic [ROB_IDX_WIDTH-1:0] a_idx, input logic a_flag,
    input logic [ROB_IDX_WIDTH-1:0] b_idx, input logic b_flag
  );
    if (ROB_IDX_WIDTH == 8) begin
      logic gt8, lt8, same_flag;
      gt8       = u_gt8(a_idx, b_idx);
      lt8       = u_gt8(b_idx, a_idx);
      same_flag = ~(a_flag ^ b_flag);
      return (same_flag & gt8) | (~same_flag & lt8);
    end else begin
      return ttg_rob_younger(a_idx, a_flag, b_idx, b_flag);
    end
  endfunction

  // ---- Write-lane qualification & pre-decoded WB payloads ----
  logic [LANES-1:0]     wb_in_range;
  logic [LANES-1:0]     wb_base_en;
  logic [LANES-1:0]     wb_kill;
  logic [LANES-1:0]     wb_surv;
  logic [LANES-1:0]     wb_wide_req;
  logic [HI_W-1:0]      wb_hi_data [LANES];
  logic [ROB_TAG_W-1:0] wb_rob_tag [LANES];
  logic [LANES-1:0][WR_LO_N-1:0] wb_dec_lo_raw;
  logic [LANES-1:0][WR_HI_N-1:0] wb_dec_hi;

  for (genvar l = 0; l < LANES; l++) begin : g_wqual
    if (PRE_IN_RANGE) begin : g_pre
      assign wb_in_range[l] = wb_wen[l];
    end else begin : g_chk
      assign wb_in_range[l] = wb_wen[l] && (wb_dest_preg[l] < PRF_IDX_WIDTH'(NREG));
    end
    assign wb_base_en[l]  = !rob_flush_q && wb_in_range[l] && (wb_dest_preg[l][INT_W-1:0] != '0);
    assign wb_kill[l]     = dec_bcast_mispred &&
                            rob_younger_fast(wb_rob_idx[l], wb_rob_flag[l],
                                             dec_bcast_redirect_rob_idx, dec_bcast_redirect_rob_flag);
    assign wb_surv[l]     = wb_base_en[l] & ~wb_kill[l];
    assign wb_wide_req[l] = wb_base_en[l] & wb_is_wide[l] & ~wb_kill[l];
    assign wb_hi_data[l]  = wb_result[l][XLEN_BITS-1:LO_W];
    assign wb_rob_tag[l]  = {wb_rob_flag[l], wb_rob_idx[l]};
    for (genvar d = 0; d < WR_LO_N; d++) begin : g_lo_raw
      localparam logic [WR_LO_W-1:0] D_LO = WR_LO_W'(d);
      assign wb_dec_lo_raw[l][d] = (wb_dest_preg[l][WR_LO_W-1:0] == D_LO);
    end
    for (genvar d = 0; d < WR_HI_N; d++) begin : g_hi_raw
      localparam logic [WR_HI_W-1:0] D_HI = WR_HI_W'(d);
      assign wb_dec_hi[l][d] = (wb_dest_preg[l][WR_LO_W +: WR_HI_W] == D_HI);
    end
  end
`ifndef SYNTHESIS
  always_ff @(posedge clk) if (rst_n) begin
    for (int l = 0; l < LANES; l++) begin
      assert (rob_younger_fast(wb_rob_idx[l], wb_rob_flag[l],
                               dec_bcast_redirect_rob_idx, dec_bcast_redirect_rob_flag) ==
              ttg_rob_younger(wb_rob_idx[l], wb_rob_flag[l],
                              dec_bcast_redirect_rob_idx, dec_bcast_redirect_rob_flag))
        else $error("prf_regfile: rob_younger_fast mismatch on lane %0d", l);
    end
  end
`endif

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
  localparam bit USE_FAST_META_WR = (HI_BWR_K == 2) && (HI_SWR_K == 2) &&
                                    (NBANK == 4) && (WR_LO_W == 4);
  logic [LANES-1:0]     loc_granted  [NBANK];
  logic [LANES-1:0]     loc_spill    [NBANK];
  /* verilator lint_off UNUSEDSIGNAL */ // waiver: used selectively under USE_FAST_META_WR / USE_FAST_THERM8
  logic [HI_IDX_W-1:0]  loc_lane_idx [NBANK][LANES];
  logic [DECODE_WIDTH:1] reach_ge_b  [NBANK];
  logic [CNT_W-1:0]     reach_free_cnt [NBANK];
  logic [LANES-1:0]     loc_b_req    [NBANK];
  logic [HI_BWR_K-1:0]  loc_sp_v     [NBANK];
  logic [LANES-1:0]     loc_lp_oh    [NBANK][HI_BWR_K];
  logic [HI_IDX_W-1:0]  loc_sidx_out [NBANK][HI_BWR_K];
  /* verilator lint_on UNUSEDSIGNAL */
`ifndef SYNTHESIS
  logic [HI_LOCAL-1:0] loc_amask_dbg  [NBANK];
  logic [HI_LOCAL-1:0] loc_smask_dbg  [NBANK];
`endif

  // Zero-XOR saturating thermometer helpers for 32-bit reach_free_cnt >= 1..8 (cuts hi_ge_q 23 -> ~12 lv)
  function automatic logic [4:1] therm4(input logic [3:0] x);
    logic p01_1, p01_2, p23_1, p23_2;
    logic [4:1] t;
    p01_1 = x[0] | x[1];
    p01_2 = x[0] & x[1];
    p23_1 = x[2] | x[3];
    p23_2 = x[2] & x[3];
    t[1]  = p01_1 | p23_1;
    t[2]  = p01_2 | p23_2 | (p01_1 & p23_1);
    t[3]  = (p01_2 & p23_1) | (p01_1 & p23_2);
    t[4]  = p01_2 & p23_2;
    return t;
  endfunction

  function automatic logic [8:1] therm4_merge(input logic [4:1] a, input logic [4:1] b);
    logic [8:1] c;
    c[1] = a[1] | b[1];
    c[2] = a[2] | b[2] | (a[1] & b[1]);
    c[3] = a[3] | b[3] | (a[2] & b[1]) | (a[1] & b[2]);
    c[4] = a[4] | b[4] | (a[3] & b[1]) | (a[2] & b[2]) | (a[1] & b[3]);
    c[5] = (a[4] & b[1]) | (a[3] & b[2]) | (a[2] & b[3]) | (a[1] & b[4]);
    c[6] = (a[4] & b[2]) | (a[3] & b[3]) | (a[2] & b[4]);
    c[7] = (a[4] & b[3]) | (a[3] & b[4]);
    c[8] = a[4] & b[4];
    return c;
  endfunction

  function automatic logic [8:1] therm8_merge(input logic [8:1] a, input logic [8:1] b);
    logic [8:1] c;
    for (int k = 1; k <= 8; k++) begin
      c[k] = a[k] | b[k];
      for (int i = 1; i < k; i++) c[k] = c[k] | (a[i] & b[k - i]);
    end
    return c;
  endfunction

  // 2-level 4-bit block priority encoders (3 lv vs 10 lv for 5-stage ttg_first_set #(.N(20)))
  function automatic logic [3:0] fs4(input logic [3:0] x);
    logic [3:0] o;
    o[0] = x[0];
    o[1] = x[1] & ~x[0];
    o[2] = x[2] & ~x[0] & ~x[1];
    o[3] = x[3] & ~x[0] & ~x[1] & ~x[2];
    return o;
  endfunction

  function automatic logic [2:1] therm4_ge2(input logic [3:0] x);
    logic p01_1, p01_2, p23_1, p23_2;
    logic [2:1] t;
    p01_1 = x[0] | x[1];
    p01_2 = x[0] & x[1];
    p23_1 = x[2] | x[3];
    p23_2 = x[2] & x[3];
    t[1]  = p01_1 | p23_1;
    t[2]  = p01_2 | p23_2 | (p01_1 & p23_1);
    return t;
  endfunction

  function automatic logic [1:0] therm20_ge2(input logic [19:0] x);
    logic [2:1] sn0, sn1, sn2, sn3, sn4;
    logic [1:0] s01, s23, r;
    sn0    = therm4_ge2(x[3:0]);
    sn1    = therm4_ge2(x[7:4]);
    sn2    = therm4_ge2(x[11:8]);
    sn3    = therm4_ge2(x[15:12]);
    sn4    = therm4_ge2(x[19:16]);
    s01[0] = sn0[1] | sn1[1];
    s01[1] = sn0[2] | sn1[2] | (sn0[1] & sn1[1]);
    s23[0] = sn2[1] | sn3[1];
    s23[1] = sn2[2] | sn3[2] | (sn2[1] & sn3[1]);
    r[0]   = s01[0] | s23[0] | sn4[1];
    r[1]   = s01[1] | s23[1] | sn4[2] | (s01[0] & s23[0]) | (s01[0] & sn4[1]) | (s23[0] & sn4[1]);
    return r;
  endfunction

  function automatic logic [1:0] therm12_ge2(input logic [11:0] x);
    logic [2:1] tn0, tn1, tn2;
    logic [1:0] t01, r;
    tn0    = therm4_ge2(x[3:0]);
    tn1    = therm4_ge2(x[7:4]);
    tn2    = therm4_ge2(x[11:8]);
    t01[0] = tn0[1] | tn1[1];
    t01[1] = tn0[2] | tn1[2] | (tn0[1] & tn1[1]);
    r[0]   = t01[0] | tn2[1];
    r[1]   = t01[1] | tn2[2] | (t01[0] & tn2[1]);
    return r;
  endfunction

  function automatic logic [19:0] first_set20(input logic [19:0] x);
    logic [3:0]  bany;
    logic [4:0]  bfirst;
    logic [19:0] o;
    for (int j = 0; j < 4; j++) bany[j] = |x[4*j +: 4];
    bfirst[0] = 1'b1;
    bfirst[1] = ~bany[0];
    bfirst[2] = ~bany[0] & ~bany[1];
    bfirst[3] = ~bany[0] & ~bany[1] & ~bany[2];
    bfirst[4] = ~bany[0] & ~bany[1] & ~bany[2] & ~bany[3];
    for (int j = 0; j < 5; j++) o[4*j +: 4] = fs4(x[4*j +: 4]) & {4{bfirst[j]}};
    return o;
  endfunction

  function automatic logic [11:0] first_set12(input logic [11:0] x);
    logic [1:0]  bany;
    logic [2:0]  bfirst;
    logic [11:0] o;
    for (int j = 0; j < 2; j++) bany[j] = |x[4*j +: 4];
    bfirst[0] = 1'b1;
    bfirst[1] = ~bany[0];
    bfirst[2] = ~bany[0] & ~bany[1];
    for (int j = 0; j < 3; j++) o[4*j +: 4] = fs4(x[4*j +: 4]) & {4{bfirst[j]}};
    return o;
  endfunction

  localparam bit USE_FAST_THERM8 = (HI_LOCAL == 20) && (HI_SHARED == 12) &&
                                   (DECODE_WIDTH == 8) && (HI_THRESH == 8);
  /* verilator lint_off UNUSEDSIGNAL */ // waiver: used only when USE_FAST_THERM8 == 1
  logic [4:1] sh_n0, sh_n1, sh_n2;
  logic [8:1] sh_q01;
  /* verilator lint_on UNUSEDSIGNAL */
  if (USE_FAST_THERM8) begin : g_sh_therm
    assign sh_n0  = therm4(sh_free_q[3:0]);
    assign sh_n1  = therm4(sh_free_q[7:4]);
    assign sh_n2  = therm4(sh_free_q[11:8]);
    assign sh_q01 = therm4_merge(sh_n0, sh_n1);
  end else begin : g_sh_therm_z
    assign sh_n0  = '0;
    assign sh_n1  = '0;
    assign sh_n2  = '0;
    assign sh_q01 = '0;
  end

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
    logic [HI_LOCAL-1:0]  amask, smask, pmask, free_d;

    for (genvar l = 0; l < LANES; l++) begin : g_breq
      localparam bit IMPOSSIBLE_EXU = BANKED_5W && (LANES == 11) && (NBANK == 4) &&
                                      (((b < 2) && (l == 2 || l == 3 || l == 5)) ||
                                       ((b >= 2) && (l == 0 || l == 1 || l == 4)));
      if (IMPOSSIBLE_EXU) begin : g_zero_exu
        assign b_req[l] = 1'b0;
      end else begin : g_chk_b
        logic wb_base_wide_b;
        assign wb_base_wide_b = wb_base_en[l] && wb_is_wide[l] && (wb_dest_preg[l][BANK_W-1:0] == B_IDX);
        assign b_req[l]       = wb_base_wide_b & ~wb_kill[l];
      end
    end
    assign loc_b_req[b] = b_req;

    // 2-stage 3-block ([3:0],[6:4],[10:7]) zero-XOR thermometer-2 prefix for lane pick (4 gates to t2_f!)
    if ((HI_BWR_K == 2) && (LANES == 11)) begin : g_lp2_11
      logic        p01_1, p01_2, p23_1, p23_2, p45_1, p45_2, p78_1, p78_2, p9a_1, p9a_2;
      logic [3:0]  b0_1, b0_2, b2_1, b2_2;
      logic [2:0]  b1_1, b1_2;
      logic [10:0] t1_f, t2_f;

      assign p01_1   = b_req[0] | b_req[1];
      assign p01_2   = b_req[0] & b_req[1];
      assign p23_1   = b_req[2] | b_req[3];
      assign p23_2   = b_req[2] & b_req[3];
      assign b0_1[0] = b_req[0];
      assign b0_2[0] = 1'b0;
      assign b0_1[1] = p01_1;
      assign b0_2[1] = p01_2;
      assign b0_1[2] = p01_1 | b_req[2];
      assign b0_2[2] = p01_2 | (p01_1 & b_req[2]);
      assign b0_1[3] = p01_1 | p23_1;
      assign b0_2[3] = p01_2 | p23_2 | (p01_1 & p23_1);

      assign p45_1   = b_req[4] | b_req[5];
      assign p45_2   = b_req[4] & b_req[5];
      assign b1_1[0] = b_req[4];
      assign b1_2[0] = 1'b0;
      assign b1_1[1] = p45_1;
      assign b1_2[1] = p45_2;
      assign b1_1[2] = p45_1 | b_req[6];
      assign b1_2[2] = p45_2 | (p45_1 & b_req[6]);

      assign p78_1   = b_req[7] | b_req[8];
      assign p78_2   = b_req[7] & b_req[8];
      assign p9a_1   = b_req[9] | b_req[10];
      assign p9a_2   = b_req[9] & b_req[10];
      assign b2_1[0] = b_req[7];
      assign b2_2[0] = 1'b0;
      assign b2_1[1] = p78_1;
      assign b2_2[1] = p78_2;
      assign b2_1[2] = p78_1 | b_req[9];
      assign b2_2[2] = p78_2 | (p78_1 & b_req[9]);
      assign b2_1[3] = p78_1 | p9a_1;
      assign b2_2[3] = p78_2 | p9a_2 | (p78_1 & p9a_1);

      assign t1_f[3:0] = b0_1;
      assign t2_f[3:0] = b0_2;
      for (genvar m = 0; m < 3; m++) begin : g_m1
        assign t1_f[4 + m] = b0_1[3] | b1_1[m];
        assign t2_f[4 + m] = b0_2[3] | b1_2[m] | (b0_1[3] & b1_1[m]);
      end
      for (genvar m = 0; m < 4; m++) begin : g_m2
        assign t1_f[7 + m] = b0_1[3] | b1_1[2] | b2_1[m];
        assign t2_f[7 + m] = b0_2[3] | b1_2[2] | b2_2[m] |
                             (b0_1[3] & b1_1[2]) | (b0_1[3] & b2_1[m]) | (b1_1[2] & b2_1[m]);
      end

      assign lp_oh[0][0] = b_req[0];
      assign lp_oh[1][0] = 1'b0;
      for (genvar i = 1; i < LANES; i++) begin : g_p
        assign lp_oh[0][i] = b_req[i] & ~t1_f[i - 1];
        assign lp_oh[1][i] = b_req[i] &  t1_f[i - 1] & ~t2_f[i - 1];
      end
      assign lp_v[0] = t1_f[LANES - 1];
      assign lp_v[1] = t2_f[LANES - 1];

      // Direct local spill (bypasses lp_v -> gk -> lp_oh -> any_loc_granted chain to sh_req!)
      assign loc_spill[b][0] = b_req[0] & ~sp_v[0];
      assign loc_spill[b][1] = b_req[1] & (sp_v[1] ? 1'b0 : (sp_v[0] ? t1_f[0] : 1'b1));
      for (genvar i = 2; i < LANES; i++) begin : g_sp
        assign loc_spill[b][i] = b_req[i] & (sp_v[1] ? t2_f[i - 1] : (sp_v[0] ? t1_f[i - 1] : 1'b1));
      end
    end else if (HI_BWR_K == 2) begin : g_lp2
      localparam int LP_ST = (LANES > 1) ? $clog2(LANES) : 1;
      logic [LANES-1:0] t1 [LP_ST + 1];
      logic [LANES-1:0] t2 [LP_ST + 1];
      assign t1[0] = b_req;
      assign t2[0] = '0;
      for (genvar s = 0; s < LP_ST; s++) begin : g_s
        localparam int HALF = 1 << s;
        for (genvar i = 0; i < LANES; i++) begin : g_e
          if ((i & HALF) != 0) begin : g_comb
            localparam int L = (i & ~(HALF - 1)) - 1;
            assign t1[s + 1][i] = t1[s][L] | t1[s][i];
            assign t2[s + 1][i] = t2[s][L] | t2[s][i] | (t1[s][L] & t1[s][i]);
          end else begin : g_pass
            assign t1[s + 1][i] = t1[s][i];
            assign t2[s + 1][i] = t2[s][i];
          end
        end
      end
      assign lp_oh[0][0] = b_req[0];
      assign lp_oh[1][0] = 1'b0;
      for (genvar i = 1; i < LANES; i++) begin : g_p
        assign lp_oh[0][i] = b_req[i] & ~t1[LP_ST][i - 1];
        assign lp_oh[1][i] = b_req[i] &  t1[LP_ST][i - 1] & ~t2[LP_ST][i - 1];
      end
      assign lp_v[0] = t1[LP_ST][LANES - 1];
      assign lp_v[1] = t2[LP_ST][LANES - 1];
      assign loc_spill[b] = b_req & ~loc_granted[b];
    end else begin : g_lpk
      ttg_pick_k #(.N(LANES), .K(HI_BWR_K)) u_lp (.req(b_req), .pick_oh(lp_oh), .valid(lp_v));
      assign loc_spill[b] = b_req & ~loc_granted[b];
    end

    // Fast 2-level block LSB + MSB first_set & pure-FF sp_v_q (0-gate launch from FF Q vs 8 lv!)
    if ((HI_BWR_K == 2) && (HI_LOCAL == 20)) begin : g_sp2_20
      logic [HI_LOCAL-1:0] rev_in, rev_oh, msb_oh, lsb_oh;
      logic [1:0]          sp_v_q, sp_v_d;
      for (genvar h = 0; h < HI_LOCAL; h++) begin : g_rev
        assign rev_in[h] = loc_free_q[b][HI_LOCAL - 1 - h];
        assign msb_oh[h] = rev_oh[HI_LOCAL - 1 - h];
      end
      assign lsb_oh   = first_set20(loc_free_q[b]);
      assign rev_oh   = first_set20(rev_in);
      assign sp_oh[0] = lsb_oh;
      assign sp_oh[1] = msb_oh & ~lsb_oh;
      assign sp_v_d   = therm20_ge2(free_d);
      always_ff @(posedge clk) begin
        if (!rst_n) sp_v_q <= 2'b11;
        else        sp_v_q <= sp_v_d;
      end
      assign sp_v = sp_v_q;
`ifndef SYNTHESIS
      always_ff @(posedge clk) if (rst_n) begin
        assert (sp_v_q === therm20_ge2(loc_free_q[b]))
          else $error("prf_regfile: sp_v_q[%0d]=%b != therm20_ge2(loc_free_q)=%b",
                      b, sp_v_q, therm20_ge2(loc_free_q[b]));
      end
`endif
    end else if (HI_BWR_K == 2) begin : g_sp2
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
    assign loc_sp_v[b] = sp_v;

    for (genvar k = 0; k < HI_BWR_K; k++) begin : g_k
      assign gk[k] = lp_v[k] && sp_v[k];
      ttg_onehot_to_idx #(.N(HI_LOCAL))                   u_si (.onehot(sp_oh[k]), .idx(sidx[k]));
      ttg_onehot_mux    #(.N(LANES), .W(HI_W))            u_hd (.sel(lp_oh[k]), .data(wb_hi_data), .out(gdata[k]));
      ttg_onehot_mux    #(.N(LANES), .W(ROB_TAG_W))       u_hr (.sel(lp_oh[k]), .data(wb_rob_tag), .out(grob[k]));
      assign loc_lp_oh[b][k]    = lp_oh[k];
      assign loc_sidx_out[b][k] = HI_IDX_W'(sidx[k]);
    end

    // lp_oh[k][l]==1 strictly implies lp_v[k]==1, so use pure-FF sp_v[k] directly (cuts lp_v off lane_hi_idx!)
    always_comb begin
      loc_granted[b] = '0;
      for (int l = 0; l < LANES; l++) begin
        loc_lane_idx[b][l] = '0;
        for (int k = 0; k < HI_BWR_K; k++) begin
          if (sp_v[k] && lp_oh[k][l]) begin
            loc_granted[b][l]  = 1'b1;
            loc_lane_idx[b][l] |= HI_IDX_W'(sidx[k]);
          end
        end
      end
    end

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

    // Zero-XOR 4-stage saturating thermometer tree for reach_free[b] >= 1..8 (cuts hi_ge_q 23 -> ~12 lv)
    if (USE_FAST_THERM8) begin : g_rfc_therm
      logic [4:1] ln0, ln1, ln2, ln3, ln4;
      logic [8:1] lq01, lq23, lq4s, lh0, lh1;
      assign ln0  = therm4(loc_free_q[b][3:0]);
      assign ln1  = therm4(loc_free_q[b][7:4]);
      assign ln2  = therm4(loc_free_q[b][11:8]);
      assign ln3  = therm4(loc_free_q[b][15:12]);
      assign ln4  = therm4(loc_free_q[b][19:16]);
      assign lq01 = therm4_merge(ln0, ln1);
      assign lq23 = therm4_merge(ln2, ln3);
      assign lq4s = therm4_merge(ln4, sh_n2);
      assign lh0  = therm8_merge(lq01, lq23);
      assign lh1  = therm8_merge(lq4s, sh_q01);
      assign reach_ge_b[b]     = therm8_merge(lh0, lh1);
      assign reach_free_cnt[b] = '0;
`ifndef SYNTHESIS
      int ref_cnt_chk;
      always_comb ref_cnt_chk = $countones({sh_free_q, loc_free_q[b]});
      always_ff @(posedge clk) if (rst_n) begin
        for (int i = 1; i <= DECODE_WIDTH; i++) begin
          assert (reach_ge_b[b][i] == (ref_cnt_chk >= i))
            else $error("prf_regfile: therm8 reach_ge_b[%0d][%0d]=%0b != (cnt=%0d >= %0d)",
                        b, i, reach_ge_b[b][i], ref_cnt_chk, i);
        end
      end
`endif
    end else begin : g_rfc_pop
      ttg_popcount #(.N(HI_LOCAL + HI_SHARED), .CW(CNT_W)) u_rfc (
        .bits  ({sh_free_q, loc_free_q[b]}),
        .count (reach_free_cnt[b])
      );
      for (genvar i = 1; i <= DECODE_WIDTH; i++) begin : g_ge
        assign reach_ge_b[b][i] = (reach_free_cnt[b] >= CNT_W'(i));
      end
    end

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
  logic [HI_SHARED-1:0] samask, ssmask, spmask, sh_free_d;

  always_comb begin
    any_loc_granted = '0;
    sh_req          = '0;
    for (int b = 0; b < NBANK; b++) begin
      any_loc_granted |= loc_granted[b];
      sh_req          |= loc_spill[b];
    end
  end
`ifndef SYNTHESIS
  always_ff @(posedge clk) if (rst_n) begin
    assert (sh_req === (wb_wide_req & ~any_loc_granted))
      else $error("prf_regfile: direct sh_req=%b != (wb_wide_req & ~any_loc_granted)=%b",
                  sh_req, wb_wide_req & ~any_loc_granted);
  end
`endif

  logic [LANES-1:0]     sh_ovf_fast;
  if ((HI_SWR_K == 2) && (LANES == 11)) begin : g_slp2_11
    logic        sp01_1, sp01_2, sp23_1, sp23_2, sp45_1, sp45_2, sp78_1, sp78_2, sp9a_1, sp9a_2;
    logic [3:0]  sb0_1, sb0_2, sb2_1, sb2_2;
    logic [2:0]  sb1_1, sb1_2;
    logic [10:0] st1_f, st2_f;

    assign sp01_1   = sh_req[0] | sh_req[1];
    assign sp01_2   = sh_req[0] & sh_req[1];
    assign sp23_1   = sh_req[2] | sh_req[3];
    assign sp23_2   = sh_req[2] & sh_req[3];
    assign sb0_1[0] = sh_req[0];
    assign sb0_2[0] = 1'b0;
    assign sb0_1[1] = sp01_1;
    assign sb0_2[1] = sp01_2;
    assign sb0_1[2] = sp01_1 | sh_req[2];
    assign sb0_2[2] = sp01_2 | (sp01_1 & sh_req[2]);
    assign sb0_1[3] = sp01_1 | sp23_1;
    assign sb0_2[3] = sp01_2 | sp23_2 | (sp01_1 & sp23_1);

    assign sp45_1   = sh_req[4] | sh_req[5];
    assign sp45_2   = sh_req[4] & sh_req[5];
    assign sb1_1[0] = sh_req[4];
    assign sb1_2[0] = 1'b0;
    assign sb1_1[1] = sp45_1;
    assign sb1_2[1] = sp45_2;
    assign sb1_1[2] = sp45_1 | sh_req[6];
    assign sb1_2[2] = sp45_2 | (sp45_1 & sh_req[6]);

    assign sp78_1   = sh_req[7] | sh_req[8];
    assign sp78_2   = sh_req[7] & sh_req[8];
    assign sp9a_1   = sh_req[9] | sh_req[10];
    assign sp9a_2   = sh_req[9] & sh_req[10];
    assign sb2_1[0] = sh_req[7];
    assign sb2_2[0] = 1'b0;
    assign sb2_1[1] = sp78_1;
    assign sb2_2[1] = sp78_2;
    assign sb2_1[2] = sp78_1 | sh_req[9];
    assign sb2_2[2] = sp78_2 | (sp78_1 & sh_req[9]);
    assign sb2_1[3] = sp78_1 | sp9a_1;
    assign sb2_2[3] = sp78_2 | sp9a_2 | (sp78_1 & sp9a_1);

    assign st1_f[3:0] = sb0_1;
    assign st2_f[3:0] = sb0_2;
    for (genvar m = 0; m < 3; m++) begin : g_sm1
      assign st1_f[4 + m] = sb0_1[3] | sb1_1[m];
      assign st2_f[4 + m] = sb0_2[3] | sb1_2[m] | (sb0_1[3] & sb1_1[m]);
    end
    for (genvar m = 0; m < 4; m++) begin : g_sm2
      assign st1_f[7 + m] = sb0_1[3] | sb1_1[2] | sb2_1[m];
      assign st2_f[7 + m] = sb0_2[3] | sb1_2[2] | sb2_2[m] |
                            (sb0_1[3] & sb1_1[2]) | (sb0_1[3] & sb2_1[m]) | (sb1_1[2] & sb2_1[m]);
    end

    assign slp_oh[0][0] = sh_req[0];
    assign slp_oh[1][0] = 1'b0;
    for (genvar i = 1; i < LANES; i++) begin : g_sp
      assign slp_oh[0][i] = sh_req[i] & ~st1_f[i - 1];
      assign slp_oh[1][i] = sh_req[i] &  st1_f[i - 1] & ~st2_f[i - 1];
    end
    assign slp_v[0] = st1_f[LANES - 1];
    assign slp_v[1] = st2_f[LANES - 1];
    // Direct lane_ovf from sh_req + st1_f/st2_f (bypasses slp_oh -> sg -> lane_granted chain!)
    assign sh_ovf_fast[0] = sh_req[0] & ~ssp_v[0];
    assign sh_ovf_fast[1] = sh_req[1] & (ssp_v[1] ? 1'b0 : (ssp_v[0] ? st1_f[0] : 1'b1));
    for (genvar i = 2; i < LANES; i++) begin : g_ovf_d
      assign sh_ovf_fast[i] = sh_req[i] & (ssp_v[1] ? st2_f[i - 1] : (ssp_v[0] ? st1_f[i - 1] : 1'b1));
    end
  end else if (HI_SWR_K == 2) begin : g_slp2
    localparam int SLP_ST = (LANES > 1) ? $clog2(LANES) : 1;
    logic [LANES-1:0] st1 [SLP_ST + 1];
    logic [LANES-1:0] st2 [SLP_ST + 1];
    assign st1[0] = sh_req;
    assign st2[0] = '0;
    for (genvar s = 0; s < SLP_ST; s++) begin : g_s
      localparam int HALF = 1 << s;
      for (genvar i = 0; i < LANES; i++) begin : g_e
        if ((i & HALF) != 0) begin : g_comb
          localparam int L = (i & ~(HALF - 1)) - 1;
          assign st1[s + 1][i] = st1[s][L] | st1[s][i];
          assign st2[s + 1][i] = st2[s][L] | st2[s][i] | (st1[s][L] & st1[s][i]);
        end else begin : g_pass
          assign st1[s + 1][i] = st1[s][i];
          assign st2[s + 1][i] = st2[s][i];
        end
      end
    end
    assign slp_oh[0][0] = sh_req[0];
    assign slp_oh[1][0] = 1'b0;
    for (genvar i = 1; i < LANES; i++) begin : g_sp
      assign slp_oh[0][i] = sh_req[i] & ~st1[SLP_ST][i - 1];
      assign slp_oh[1][i] = sh_req[i] &  st1[SLP_ST][i - 1] & ~st2[SLP_ST][i - 1];
    end
    assign slp_v[0]    = st1[SLP_ST][LANES - 1];
    assign slp_v[1]    = st2[SLP_ST][LANES - 1];
    assign sh_ovf_fast[0] = sh_req[0] & ~ssp_v[0];
    if (LANES > 1) begin : g_ovf1
      assign sh_ovf_fast[1] = sh_req[1] & (ssp_v[1] ? 1'b0 : (ssp_v[0] ? st1[SLP_ST][0] : 1'b1));
    end
    for (genvar i = 2; i < LANES; i++) begin : g_ovf_d
      assign sh_ovf_fast[i] = sh_req[i] & (ssp_v[1] ? st2[SLP_ST][i - 1] : (ssp_v[0] ? st1[SLP_ST][i - 1] : 1'b1));
    end
  end else begin : g_slpk
    ttg_pick_k #(.N(LANES), .K(HI_SWR_K)) u_slp (.req(sh_req), .pick_oh(slp_oh), .valid(slp_v));
    assign sh_ovf_fast = '0;
  end

  if ((HI_SWR_K == 2) && (HI_SHARED == 12)) begin : g_ssp2_12
    logic [HI_SHARED-1:0] srev_in, srev_oh, smsb_oh, slsb_oh;
    logic [1:0]           ssp_v_q, ssp_v_d;
    for (genvar h = 0; h < HI_SHARED; h++) begin : g_srev
      assign srev_in[h] = sh_free_q[HI_SHARED - 1 - h];
      assign smsb_oh[h] = srev_oh[HI_SHARED - 1 - h];
    end
    assign slsb_oh   = first_set12(sh_free_q);
    assign srev_oh   = first_set12(srev_in);
    assign ssp_oh[0] = slsb_oh;
    assign ssp_oh[1] = smsb_oh & ~slsb_oh;
    assign ssp_v_d   = therm12_ge2(sh_free_d);
    always_ff @(posedge clk) begin
      if (!rst_n) ssp_v_q <= 2'b11;
      else        ssp_v_q <= ssp_v_d;
    end
    assign ssp_v = ssp_v_q;
`ifndef SYNTHESIS
    always_ff @(posedge clk) if (rst_n) begin
      assert (ssp_v_q === therm12_ge2(sh_free_q))
        else $error("prf_regfile: ssp_v_q=%b != therm12_ge2(sh_free_q)=%b",
                    ssp_v_q, therm12_ge2(sh_free_q));
    end
`endif
  end else if (HI_SWR_K == 2) begin : g_ssp2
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

  // Direct per-bank threshold AND: min_b(loc[b] + sh) >= i  <==>  AND_b(reach_ge_b[b][i])
  logic [DECODE_WIDTH:1] hi_ge_d;
  logic                  hi_low_d;
  for (genvar i = 1; i <= DECODE_WIDTH; i++) begin : g_ge_i
    logic [NBANK-1:0] ge_b;
    for (genvar b = 0; b < NBANK; b++) begin : g_b
      assign ge_b[b] = reach_ge_b[b][i];
    end
    assign hi_ge_d[i] = &ge_b;
  end
  if (USE_FAST_THERM8) begin : g_hl_fast
    assign hi_low_d = !hi_ge_d[HI_THRESH];
  end else begin : g_hl_gen
    logic [NBANK-1:0] ge_thresh_b;
    for (genvar b = 0; b < NBANK; b++) begin : g_ge_th
      assign ge_thresh_b[b] = (reach_free_cnt[b] >= CNT_W'(HI_THRESH));
    end
    assign hi_low_d = !(&ge_thresh_b);
  end

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      sh_free_q <= '1;
      sh_spec_q <= '0;
      hi_low_q  <= 1'b0;
      hi_ge_q   <= '1;
      for (int h = 0; h < HI_SHARED; h++) sh_rob_q[h] <= '0;
    end else begin
      sh_free_q <= sh_free_d;
      hi_low_q  <= hi_low_d;
      hi_ge_q   <= hi_ge_d;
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
        if (ssp_v[k] && slp_oh[k][l]) begin
          sg     = 1'b1;
          sidx_l |= HI_IDX_W'(HI_LOCAL) + HI_IDX_W'(ssidx[k]);
        end
      end
      lane_granted[l] = any_loc_granted[l] | sg;
      lane_hi_idx[l]  = sidx_l;
      for (int b = 0; b < NBANK; b++) lane_hi_idx[l] |= loc_lane_idx[b][l];
      lane_ovf[l] = (HI_SWR_K == 2) ? sh_ovf_fast[l] : (wb_wide_req[l] & ~lane_granted[l]);
    end
  end
`ifndef SYNTHESIS
  always_ff @(posedge clk) if (rst_n) begin
    assert (lane_ovf === (wb_wide_req & ~lane_granted))
      else $error("prf_regfile: direct lane_ovf=%b != (wb_wide_req & ~lane_granted)=%b",
                  lane_ovf, wb_wide_req & ~lane_granted);
  end
`endif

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

  // ---- Primary array write (256 x 40b Lo + 256 x 6b hi_meta):
  //   BANKED_5W=1 (v4a_2p2_lsu2, LANES=11, NBANK=4): 3 direct cluster EXU lanes + 2 compacted {LSU,F2I} lanes
  //     per bank -> 5W/bank (11:1 -> 5:1 write mux per FF, -55% primary write muxes!).
  //   USE_FAST_META_WR=1 (prf-fp-25lv): 4-slot direct decode for hi_meta_q (eliminates lane_hi_idx -> hi_meta_q path).
  //   BANKED_5W=0 (legacy/unit test): flat 11:1 write mux across all lanes. ----
  /* verilator lint_off UNUSEDSIGNAL */ // waiver: wb_entry_data / wb_lo_data used selectively under USE_FAST_META_WR
  logic [ENTRY_W-1:0] wb_entry_data [LANES];
  logic [LO_W-1:0]    wb_lo_data    [LANES];
  /* verilator lint_on UNUSEDSIGNAL */

  for (genvar l = 0; l < LANES; l++) begin : g_wdata_pack
    assign wb_entry_data[l] = {lane_granted[l], lane_hi_idx[l], wb_result[l][LO_W-1:0]};
    assign wb_lo_data[l]    = wb_result[l][LO_W-1:0];
  end

  // Pre-decode target preg (lo/hi) for the 4x2 local slots + 2 shared slots (cuts 11:1 high-fanout
  // lane_hi_idx -> hi_meta_q mux from 8-9 lv to 5-6 lv and eliminates 1,312 1-bit 11:1 muxes!).
  /* verilator lint_off UNUSEDSIGNAL */ // waiver: used only when USE_FAST_META_WR == 1
  logic [3:0]            loc_dec_lo2 [NBANK][HI_BWR_K];
  logic [WR_HI_N-1:0]    loc_dec_hi  [NBANK][HI_BWR_K];
  logic [WR_LO_N-1:0]    sh_dec_lo   [HI_SWR_K];
  logic [WR_HI_N-1:0]    sh_dec_hi   [HI_SWR_K];
  logic [HI_IDX_W-1:0]   sh_sidx_out [HI_SWR_K];
  /* verilator lint_on UNUSEDSIGNAL */

  if (USE_FAST_META_WR) begin : g_slot_dec
    logic [WR_LO_N-1:0] wb_lo_arr [LANES];
    logic [WR_HI_N-1:0] wb_hi_arr [LANES];
    for (genvar l = 0; l < LANES; l++) begin : g_arr
      assign wb_lo_arr[l] = wb_dec_lo_raw[l];
      assign wb_hi_arr[l] = wb_dec_hi[l];
    end
    for (genvar b = 0; b < NBANK; b++) begin : g_lb
      logic [3:0] wb_lo2_b [LANES];
      for (genvar l = 0; l < LANES; l++) begin : g_l2
        for (genvar q = 0; q < 4; q++) begin : g_q
          assign wb_lo2_b[l][q] = wb_dec_lo_raw[l][q * 4 + b];
        end
      end
      for (genvar k = 0; k < HI_BWR_K; k++) begin : g_lk
        ttg_onehot_mux #(.N(LANES), .W(4))       u_ldl (
          .sel(loc_lp_oh[b][k]), .data(wb_lo2_b), .out(loc_dec_lo2[b][k]));
        ttg_onehot_mux #(.N(LANES), .W(WR_HI_N)) u_ldh (
          .sel(loc_lp_oh[b][k]), .data(wb_hi_arr), .out(loc_dec_hi[b][k]));
      end
    end
    for (genvar k = 0; k < HI_SWR_K; k++) begin : g_sk_dec
      ttg_onehot_mux #(.N(LANES), .W(WR_LO_N)) u_sdl (.sel(slp_oh[k]), .data(wb_lo_arr), .out(sh_dec_lo[k]));
      ttg_onehot_mux #(.N(LANES), .W(WR_HI_N)) u_sdh (.sel(slp_oh[k]), .data(wb_hi_arr), .out(sh_dec_hi[k]));
      assign sh_sidx_out[k] = HI_IDX_W'(HI_LOCAL) + HI_IDX_W'(ssidx[k]);
    end
  end else begin : g_slot_dec_z
    for (genvar b = 0; b < NBANK; b++) begin : g_lb
      for (genvar k = 0; k < HI_BWR_K; k++) begin : g_lk
        assign loc_dec_lo2[b][k] = '0;
        assign loc_dec_hi[b][k]  = '0;
      end
    end
    for (genvar k = 0; k < HI_SWR_K; k++) begin : g_sk_dec
      assign sh_dec_lo[k]   = '0;
      assign sh_dec_hi[k]   = '0;
      assign sh_sidx_out[k] = '0;
    end
  end

  if (BANKED_5W && (LANES == 11) && (NBANK == 4) && (ROW_W == 6)) begin : g_wr_5w
    localparam int B_NROW = NREG / NBANK;  // 64
    localparam int B_LO_W = 3;
    localparam int B_HI_W = 3;
    localparam int B_LO_N = 8;
    localparam int B_HI_N = 8;
    localparam int LF_N   = 5;  // lanes 6..10 = 4 LSU + 1 F2I

    logic [ROW_W-1:0]   lf_row [LF_N];
    /* verilator lint_off UNUSEDSIGNAL */ // waiver: lf_lo/lf_data used selectively under USE_FAST_META_WR
    logic [LO_W-1:0]    lf_lo   [LF_N];
    logic [ENTRY_W-1:0] lf_data [LF_N];
    /* verilator lint_on UNUSEDSIGNAL */
    for (genvar m = 0; m < LF_N; m++) begin : g_lf_in
      assign lf_row[m]  = wb_dest_preg[6 + m][BANK_W +: ROW_W];
      assign lf_lo[m]   = wb_lo_data[6 + m];
      assign lf_data[m] = wb_entry_data[6 + m];
    end

    for (genvar b = 0; b < NBANK; b++) begin : g_wr_b
      localparam logic [BANK_W-1:0] B_IDX = BANK_W'(b);
      localparam int EXU_L [3] = (b < 2) ? '{0, 1, 4} : '{2, 3, 5};

      logic [LF_N-1:0]        lf_req, lf_req_rev, lf_lsb_oh, lf_msb_rev, lf_msb_oh;
      logic [LF_N-1:0]        lf_oh [2];
      logic                   lf_lsb_v, lf_msb_v;
      logic [4:0]             bp_wen;
      logic [ROW_W-1:0]       bp_row [5];
      /* verilator lint_off UNUSEDSIGNAL */
      logic [LO_W-1:0]        bp_lo   [5];
      logic [ENTRY_W-1:0]     bp_data [5];
      /* verilator lint_on UNUSEDSIGNAL */
      logic [4:0][B_LO_N-1:0] bp_dec_lo;
      logic [4:0][B_HI_N-1:0] bp_dec_hi;

      // 3 direct EXU cluster write ports for bank b
      for (genvar e = 0; e < 3; e++) begin : g_exu_bp
        localparam int EL = EXU_L[e];
        assign bp_wen[e]  = wb_surv[EL] && (wb_dest_preg[EL][BANK_W-1:0] == B_IDX);
        assign bp_row[e]  = wb_dest_preg[EL][BANK_W +: ROW_W];
        assign bp_lo[e]   = wb_lo_data[EL];
        assign bp_data[e] = wb_entry_data[EL];
      end

      // 2 compacted {LSU[6..9], F2I[10]} write ports for bank b via parallel LSB + MSB first_set5
      for (genvar m = 0; m < LF_N; m++) begin : g_lf_req
        assign lf_req[m]     = wb_surv[6 + m] && (wb_dest_preg[6 + m][BANK_W-1:0] == B_IDX);
        assign lf_req_rev[m] = lf_req[LF_N - 1 - m];
        assign lf_msb_oh[m]  = lf_msb_rev[LF_N - 1 - m];
      end
      ttg_first_set #(.N(LF_N)) u_lf_lsb (.req(lf_req),     .onehot(lf_lsb_oh),  .any(lf_lsb_v));
      ttg_first_set #(.N(LF_N)) u_lf_msb (.req(lf_req_rev), .onehot(lf_msb_rev), .any(lf_msb_v));
      assign lf_oh[0]  = lf_lsb_oh;
      assign lf_oh[1]  = lf_msb_oh & ~lf_lsb_oh;
      assign bp_wen[3] = lf_lsb_v & lf_msb_v;
      assign bp_wen[4] = |(lf_req & ~lf_lsb_oh);

      for (genvar k = 0; k < 2; k++) begin : g_lf_mux
        ttg_onehot_mux #(.N(LF_N), .W(ROW_W))   u_lfr (.sel(lf_oh[k]), .data(lf_row),  .out(bp_row[3 + k]));
        if (USE_FAST_META_WR) begin : g_lflo
          ttg_onehot_mux #(.N(LF_N), .W(LO_W))  u_lfl (.sel(lf_oh[k]), .data(lf_lo),   .out(bp_lo[3 + k]));
          assign bp_data[3 + k] = '0;
        end else begin : g_lfd_full
          ttg_onehot_mux #(.N(LF_N), .W(ENTRY_W)) u_lfd (.sel(lf_oh[k]), .data(lf_data), .out(bp_data[3 + k]));
          assign bp_lo[3 + k] = '0;
        end
      end

      // Factored 2x(3->8) row decode for the 5 bank-local write ports
      for (genvar bp = 0; bp < 5; bp++) begin : g_bdec
        for (genvar d = 0; d < B_LO_N; d++) begin : g_lo
          assign bp_dec_lo[bp][d] = bp_wen[bp] && (bp_row[bp][B_LO_W-1:0] == B_LO_W'(d));
        end
        for (genvar d = 0; d < B_HI_N; d++) begin : g_hi
          assign bp_dec_hi[bp][d] = (bp_row[bp][B_LO_W +: B_HI_W] == B_HI_W'(d));
        end
      end

      // 64 rows in bank b, each with a 5:1 Lo write mux + 4-slot direct hi_meta_q write!
      for (genvar r = 0; r < B_NROW; r++) begin : g_row
        localparam int               P_ID  = r * NBANK + b;
        localparam logic [INT_W-1:0] P_IDX = INT_W'(P_ID);
        localparam int               P_LO  = int'(P_IDX[WR_LO_W-1:0]);
        localparam int               P_HI  = int'(P_IDX[WR_LO_W +: WR_HI_W]);
        localparam int               P_LO2 = int'(P_IDX[WR_LO_W-1:BANK_W]);
        localparam int               R_LO  = r & (B_LO_N - 1);
        localparam int               R_HI  = r >> B_LO_W;
        logic [4:0] bhits;
        for (genvar bp = 0; bp < 5; bp++) begin : g_bhit
          assign bhits[bp] = bp_dec_lo[bp][R_LO] & bp_dec_hi[bp][R_HI];
        end
        if (USE_FAST_META_WR) begin : g_fast_wr_5w
          logic [LO_W-1:0]   wlo;
          logic [META_W-1:0] wmeta;
          logic              hl0, hl1, hs0, hs1;
          ttg_onehot_mux #(.N(5), .W(LO_W)) u_wlo (
            .sel  (bhits),
            .data (bp_lo),
            .out  (wlo)
          );
          assign hl0   = loc_sp_v[b][0] & loc_dec_lo2[b][0][P_LO2] & loc_dec_hi[b][0][P_HI];
          assign hl1   = loc_sp_v[b][1] & loc_dec_lo2[b][1][P_LO2] & loc_dec_hi[b][1][P_HI];
          assign hs0   = ssp_v[0]       & sh_dec_lo[0][P_LO]       & sh_dec_hi[0][P_HI];
          assign hs1   = ssp_v[1]       & sh_dec_lo[1][P_LO]       & sh_dec_hi[1][P_HI];
          assign wmeta = ({META_W{hl0}} & {1'b1, loc_sidx_out[b][0]}) |
                         ({META_W{hl1}} & {1'b1, loc_sidx_out[b][1]}) |
                         ({META_W{hs0}} & {1'b1, sh_sidx_out[0]})     |
                         ({META_W{hs1}} & {1'b1, sh_sidx_out[1]});
`ifndef SYNTHESIS
          logic [LANES-1:0]  sva_lhits;
          logic [META_W-1:0] wb_meta_chk [LANES];
          logic [META_W-1:0] wmeta_ref;
          for (genvar l = 0; l < LANES; l++) begin : g_mchk
            assign sva_lhits[l]   = wb_surv[l] && wb_dec_lo_raw[l][P_LO] && wb_dec_hi[l][P_HI];
            assign wb_meta_chk[l] = {lane_granted[l], lane_hi_idx[l]};
          end
          ttg_onehot_mux #(.N(LANES), .W(META_W)) u_wmeta_chk (
            .sel  (sva_lhits),
            .data (wb_meta_chk),
            .out  (wmeta_ref)
          );
          always_ff @(posedge clk) if (rst_n && (P_ID != 0) && (|bhits)) begin
            assert (wmeta === wmeta_ref)
              else $error("prf_regfile: fast 5W wmeta=%b != ref=%b on preg=%0d", wmeta, wmeta_ref, P_ID);
          end
`endif
          always_ff @(posedge clk) begin
            if (!rst_n || P_ID == 0) begin
              reg_file_q[P_ID] <= '0;
              hi_meta_q[P_ID]  <= '0;
            end else if (|bhits) begin
              reg_file_q[P_ID] <= wlo;
              hi_meta_q[P_ID]  <= wmeta;
            end
          end
        end else begin : g_gen_wr_5w
          logic [ENTRY_W-1:0] wdata;
          ttg_onehot_mux #(.N(5), .W(ENTRY_W)) u_wdata (
            .sel  (bhits),
            .data (bp_data),
            .out  (wdata)
          );
          always_ff @(posedge clk) begin
            if (!rst_n || P_ID == 0) begin
              reg_file_q[P_ID] <= '0;
              hi_meta_q[P_ID]  <= '0;
            end else if (|bhits) begin
              reg_file_q[P_ID] <= wdata[LO_W-1:0];
              hi_meta_q[P_ID]  <= wdata[LO_W +: META_W];
            end
          end
        end
      end

`ifndef SYNTHESIS
      localparam int BAD_EXU_L [3] = (b < 2) ? '{2, 3, 5} : '{0, 1, 4};
      logic [LANES-1:0] sva_all_b_req;
      for (genvar l = 0; l < LANES; l++) begin : g_sva_br
        assign sva_all_b_req[l] = wb_surv[l] && (wb_dest_preg[l][BANK_W-1:0] == B_IDX);
      end
      always_ff @(posedge clk) if (rst_n) begin
        for (int e = 0; e < 3; e++) begin
          assert (!(wb_surv[BAD_EXU_L[e]] && (wb_dest_preg[BAD_EXU_L[e]][BANK_W-1:0] == B_IDX)))
            else $error("prf_regfile: v4a_2p2_lsu2 cross-cluster EXU lane %0d wrote bank %0d (preg=%0d)",
                        BAD_EXU_L[e], b, wb_dest_preg[BAD_EXU_L[e]]);
        end
        assert ($countones(lf_req) <= 2)
          else $error("prf_regfile: v4a_2p2_lsu2 bank %0d LSU+F2I overflow: %0d > 2 (lf_req=%b)",
                      b, $countones(lf_req), lf_req);
        assert ($countones(sva_all_b_req) <= 5)
          else $error("prf_regfile: v4a_2p2_lsu2 bank %0d total writes %0d > 5 (req=%b)",
                      b, $countones(sva_all_b_req), sva_all_b_req);
      end
`endif
    end
  end else begin : g_wr_full
    logic [LANES-1:0][WR_LO_N-1:0] wb_dec_lo;
    for (genvar l = 0; l < LANES; l++) begin : g_wdec
      assign wb_dec_lo[l] = wb_dec_lo_raw[l] & {WR_LO_N{wb_surv[l]}};
    end

    for (genvar p = 0; p < NREG; p++) begin : g_reg
      localparam logic [INT_W-1:0] P_IDX  = INT_W'(p);
      localparam int               P_LO   = int'(P_IDX[WR_LO_W-1:0]);
      localparam int               P_HI   = int'(P_IDX[WR_LO_W +: WR_HI_W]);
      localparam int               P_BANK = int'(P_IDX[BANK_W-1:0]);
      localparam int               P_LO2  = int'(P_IDX[WR_LO_W-1:BANK_W]);
      logic [LANES-1:0] lane_hits;
      for (genvar l = 0; l < LANES; l++) begin : g_hit
        assign lane_hits[l] = wb_dec_lo[l][P_LO] & wb_dec_hi[l][P_HI];
      end
      if (USE_FAST_META_WR) begin : g_fast_wr
        logic [LO_W-1:0]   wlo;
        logic [META_W-1:0] wmeta;
        logic              hl0, hl1, hs0, hs1;
        ttg_onehot_mux #(.N(LANES), .W(LO_W)) u_wlo (
          .sel  (lane_hits),
          .data (wb_lo_data),
          .out  (wlo)
        );
        assign hl0   = loc_sp_v[P_BANK][0] & loc_dec_lo2[P_BANK][0][P_LO2] & loc_dec_hi[P_BANK][0][P_HI];
        assign hl1   = loc_sp_v[P_BANK][1] & loc_dec_lo2[P_BANK][1][P_LO2] & loc_dec_hi[P_BANK][1][P_HI];
        assign hs0   = ssp_v[0]            & sh_dec_lo[0][P_LO]            & sh_dec_hi[0][P_HI];
        assign hs1   = ssp_v[1]            & sh_dec_lo[1][P_LO]            & sh_dec_hi[1][P_HI];
        assign wmeta = ({META_W{hl0}} & {1'b1, loc_sidx_out[P_BANK][0]}) |
                       ({META_W{hl1}} & {1'b1, loc_sidx_out[P_BANK][1]}) |
                       ({META_W{hs0}} & {1'b1, sh_sidx_out[0]})          |
                       ({META_W{hs1}} & {1'b1, sh_sidx_out[1]});
`ifndef SYNTHESIS
        logic [META_W-1:0] wb_meta_chk [LANES];
        logic [META_W-1:0] wmeta_ref;
        for (genvar l = 0; l < LANES; l++) begin : g_mchk
          assign wb_meta_chk[l] = {lane_granted[l], lane_hi_idx[l]};
        end
        ttg_onehot_mux #(.N(LANES), .W(META_W)) u_wmeta_chk (
          .sel  (lane_hits),
          .data (wb_meta_chk),
          .out  (wmeta_ref)
        );
        always_ff @(posedge clk) if (rst_n && (p != 0) && (|lane_hits)) begin
          assert (wmeta === wmeta_ref)
            else $error("prf_regfile: fast wmeta=%b != ref=%b on preg=%0d", wmeta, wmeta_ref, p);
        end
`endif
        always_ff @(posedge clk) begin
          if (!rst_n || p == 0) begin
            reg_file_q[p] <= '0;
            hi_meta_q[p]  <= '0;
          end else if (|lane_hits) begin
            reg_file_q[p] <= wlo;
            hi_meta_q[p]  <= wmeta;
          end
        end
      end else begin : g_gen_wr
        logic [ENTRY_W-1:0] wdata;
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
    end
  end

  // ---- Banked 4B x 4R Read ----
  // When PRE_HI_SEL == 1:
  //   - Primary 8:1->8:1 banked read is 40b (reg_file_q ONLY).
  //   - Because bank b's bk_grant[r]==1 strictly implies req_preg[r][1:0]==b, pre-decode bank-local
  //     req_hi_sel_b[b][r] = {rm_sext, rm_h1_8[7:0], rm_h0[3:0]} directly from {reg_file_q[39], hi_meta_q}
  //     via per-bank 2D AOI22->NAND4->AOI22->NAND4 (decouples sext_one from bank_rd_hi -> lo_half0[39],
  //     cuts r_lo_oh fanout 4x from 192 -> 48, and replicates h0_oh/sext_one root drivers).
  localparam int HI_SEL_W = 1 + 8 + 4; // {rd_sext_one, h1_oh8[7:0], h0_oh[3:0]}
  localparam int META_S_W = META_W + 1;
  /* verilator lint_off UNUSEDSIGNAL */ // waiver: unused when PRE_HI_SEL == 0
  logic [HI_SEL_W-1:0] req_hi_sel_b [NBANK][NREQ];
  /* verilator lint_on UNUSEDSIGNAL */

  if (PRE_HI_SEL) begin : g_pre_hi_meta
    for (genvar r = 0; r < NREQ; r++) begin : g_req_hm
      logic [ROW_LO_W-1:0] r_lo;
      logic [ROW_HI_W-1:0] r_hi;
      assign r_lo = req_preg[r][BANK_W +: ROW_LO_W];
      assign r_hi = req_preg[r][BANK_W + ROW_LO_W +: ROW_HI_W];

      for (genvar b = 0; b < NBANK; b++) begin : g_rb
        logic [ROW_LO_N-1:0] r_lo_oh;
        logic [ROW_HI_N-1:0] r_hi_oh;
        logic [META_S_W-1:0] rm_s;
        logic [META_W-1:0]   rm;
        logic                rm_v, rm_sign, rm_sext;
        logic [3:0]          rm_h0;
        logic [7:0]          rm_h1_8;
        for (genvar j = 0; j < ROW_LO_N; j++) begin : g_lo_dec
          assign r_lo_oh[j] = (r_lo == ROW_LO_W'(j));
        end
        for (genvar j = 0; j < ROW_HI_N; j++) begin : g_hi_dec
          assign r_hi_oh[j] = (r_hi == ROW_HI_W'(j));
        end
        if ((ROW_LO_N == 8) && (ROW_HI_N == 8)) begin : g_bal64
          logic [META_S_W-1:0] grp_m [8];
          logic [META_S_W-1:0] hp0_n, hp1_n, hp2_n, hp3_n;
          for (genvar hi = 0; hi < 8; hi++) begin : g_hi
            logic [META_S_W-1:0] m_in [8];
            logic [META_S_W-1:0] lp0_n, lp1_n, lp2_n, lp3_n;
            for (genvar lo = 0; lo < 8; lo++) begin : g_lo
              localparam int PID = (hi * 8 + lo) * NBANK + b;
              assign m_in[lo] = {reg_file_q[PID][LO_W-1], hi_meta_q[PID]};
            end
            assign lp0_n     = ~((m_in[0] & {META_S_W{r_lo_oh[0]}}) | (m_in[1] & {META_S_W{r_lo_oh[1]}}));
            assign lp1_n     = ~((m_in[2] & {META_S_W{r_lo_oh[2]}}) | (m_in[3] & {META_S_W{r_lo_oh[3]}}));
            assign lp2_n     = ~((m_in[4] & {META_S_W{r_lo_oh[4]}}) | (m_in[5] & {META_S_W{r_lo_oh[5]}}));
            assign lp3_n     = ~((m_in[6] & {META_S_W{r_lo_oh[6]}}) | (m_in[7] & {META_S_W{r_lo_oh[7]}}));
            assign grp_m[hi] = ~(lp0_n & lp1_n & lp2_n & lp3_n);
          end
          assign hp0_n = ~((grp_m[0] & {META_S_W{r_hi_oh[0]}}) | (grp_m[1] & {META_S_W{r_hi_oh[1]}}));
          assign hp1_n = ~((grp_m[2] & {META_S_W{r_hi_oh[2]}}) | (grp_m[3] & {META_S_W{r_hi_oh[3]}}));
          assign hp2_n = ~((grp_m[4] & {META_S_W{r_hi_oh[4]}}) | (grp_m[5] & {META_S_W{r_hi_oh[5]}}));
          assign hp3_n = ~((grp_m[6] & {META_S_W{r_hi_oh[6]}}) | (grp_m[7] & {META_S_W{r_hi_oh[7]}}));
          assign rm_s  = ~(hp0_n & hp1_n & hp2_n & hp3_n);
        end else begin : g_gen64
          logic [META_S_W-1:0] grp_m [ROW_HI_N];
          for (genvar hi = 0; hi < ROW_HI_N; hi++) begin : g_hi
            logic [META_S_W-1:0] m_in [ROW_LO_N];
            for (genvar lo = 0; lo < ROW_LO_N; lo++) begin : g_lo
              localparam int PID = (hi * ROW_LO_N + lo) * NBANK + b;
              assign m_in[lo] = {reg_file_q[PID][LO_W-1], hi_meta_q[PID]};
            end
            ttg_onehot_mux #(.N(ROW_LO_N), .W(META_S_W)) u_mlo (.sel(r_lo_oh), .data(m_in), .out(grp_m[hi]));
          end
          ttg_onehot_mux #(.N(ROW_HI_N), .W(META_S_W)) u_mhi (.sel(r_hi_oh), .data(grp_m), .out(rm_s));
        end
        assign rm      = rm_s[META_W-1:0];
        assign rm_sign = rm_s[META_W];
        assign rm_v    = rm[HI_IDX_W];
        assign rm_sext = !rm_v && rm_sign;
        for (genvar i = 0; i < 4; i++) begin : g_rh0
          assign rm_h0[i] = (rm[1:0] == 2'(i));
        end
        for (genvar i = 0; i < 8; i++) begin : g_rh1
          assign rm_h1_8[i] = rm_v && (rm[4:2] == 3'(i));
        end
        assign req_hi_sel_b[b][r] = {rm_sext, rm_h1_8, rm_h0};
      end
    end
  end else begin : g_no_pre_hi_meta
    for (genvar b = 0; b < NBANK; b++) begin : g_zb
      for (genvar r = 0; r < NREQ; r++) begin : g_zero
        assign req_hi_sel_b[b][r] = '0;
      end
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
        logic [3:0]          h0_oh_lo, h0_oh_hi;
        logic [7:0]          h1_oh8;
        logic [HI_W-1:0]     hgrp8 [8];
        logic [HI_W-1:0]     hhp0_n, hhp1_n, hhp2_n, hhp3_n;
        logic [N_RD_GRP-1:0] sext_one_g;
        (* dont_touch = "true" *) logic [LO_W-1:0] lo_half0, lo_half1;
        (* dont_touch = "true" *) logic [HI_W-1:0] hi_pool;

        // 5-level balanced inverting Lo readout: AOI22->NAND4 (8:1 lo) -> AOI22->NAND2 (half 4:1 hi) -> replicated OR2.
        if ((ROW_LO_N == 8) && (ROW_HI_N == 8)) begin : g_lo_bal8
          logic [ROW_LO_N-1:0] lo_sel;
          logic [ROW_HI_N-1:0] hi_sel;
          logic [LO_W-1:0]     grp_lo [ROW_HI_N];
          logic [LO_W-1:0]     hp0_n, hp1_n, hp2_n, hp3_n;
          assign lo_sel = bank_rd_lo[BK * ROW_LO_N +: ROW_LO_N];
          assign hi_sel = bank_rd_hi[BK * ROW_HI_N +: ROW_HI_N];
          for (genvar hi = 0; hi < ROW_HI_N; hi++) begin : g_hi
            logic [LO_W-1:0] grp_in [ROW_LO_N];
            logic [LO_W-1:0] lp0_n, lp1_n, lp2_n, lp3_n;
            for (genvar lo = 0; lo < ROW_LO_N; lo++) begin : g_lo
              localparam int PID = (hi * ROW_LO_N + lo) * NBANK + b;
              assign grp_in[lo] = reg_file_q[PID];
            end
            assign lp0_n      = ~((grp_in[0] & {LO_W{lo_sel[0]}}) | (grp_in[1] & {LO_W{lo_sel[1]}}));
            assign lp1_n      = ~((grp_in[2] & {LO_W{lo_sel[2]}}) | (grp_in[3] & {LO_W{lo_sel[3]}}));
            assign lp2_n      = ~((grp_in[4] & {LO_W{lo_sel[4]}}) | (grp_in[5] & {LO_W{lo_sel[5]}}));
            assign lp3_n      = ~((grp_in[6] & {LO_W{lo_sel[6]}}) | (grp_in[7] & {LO_W{lo_sel[7]}}));
            assign grp_lo[hi] = ~(lp0_n & lp1_n & lp2_n & lp3_n);
          end
          assign hp0_n    = ~((grp_lo[0] & {LO_W{hi_sel[0]}}) | (grp_lo[1] & {LO_W{hi_sel[1]}}));
          assign hp1_n    = ~((grp_lo[2] & {LO_W{hi_sel[2]}}) | (grp_lo[3] & {LO_W{hi_sel[3]}}));
          assign hp2_n    = ~((grp_lo[4] & {LO_W{hi_sel[4]}}) | (grp_lo[5] & {LO_W{hi_sel[5]}}));
          assign hp3_n    = ~((grp_lo[6] & {LO_W{hi_sel[6]}}) | (grp_lo[7] & {LO_W{hi_sel[7]}}));
          assign lo_half0 = ~(hp0_n & hp1_n);
          assign lo_half1 = ~(hp2_n & hp3_n);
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
          assign lo_half0 = rd_lo_g0;
          assign lo_half1 = '0;
        end

        // Arrival-aware 2-level inverting root 19:1 Hi select mux (replicated h0_oh[lo/hi] & sext_one_g)
        assign bk_grant = bank_rd_grant[BK * NREQ +: NREQ];
        if (NREQ == 19) begin : g_hsel19
          (* dont_touch = "true" *) logic [HI_SEL_W-1:0] hearly_n;
          logic [HI_SEL_W-1:0] hp_n [8];
          logic [HI_SEL_W-1:0] hq0, hq1, hp16_17_n, hp18_n;
          for (genvar j = 0; j < 8; j++) begin : g_hp
            assign hp_n[j] = ~((req_hi_sel_b[b][2*j]     & {HI_SEL_W{bk_grant[2*j]}}) |
                               (req_hi_sel_b[b][2*j + 1] & {HI_SEL_W{bk_grant[2*j + 1]}}));
          end
          assign hq0       = ~(hp_n[0] & hp_n[1] & hp_n[2] & hp_n[3]);
          assign hq1       = ~(hp_n[4] & hp_n[5] & hp_n[6] & hp_n[7]);
          assign hearly_n  = ~(hq0 | hq1);
          assign hp16_17_n = ~((req_hi_sel_b[b][16] & {HI_SEL_W{bk_grant[16]}}) |
                               (req_hi_sel_b[b][17] & {HI_SEL_W{bk_grant[17]}}));
          assign hp18_n    = ~(req_hi_sel_b[b][18] & {HI_SEL_W{bk_grant[18]}});
          assign h1_oh8    = ~(hearly_n[11:4] & hp16_17_n[11:4] & hp18_n[11:4]);
          (* dont_touch = "true" *) logic [3:0] h0_lo_r, h0_hi_r;
          assign h0_lo_r   = ~(hearly_n[3:0] & hp16_17_n[3:0] & hp18_n[3:0]);
          assign h0_hi_r   = ~(hearly_n[3:0] & hp16_17_n[3:0] & hp18_n[3:0]);
          assign h0_oh_lo  = h0_lo_r;
          assign h0_oh_hi  = h0_hi_r;
          for (genvar g = 0; g < N_RD_GRP; g++) begin : g_sg
            (* dont_touch = "true" *) logic sx_g;
            assign sx_g          = ~(hearly_n[12] & hp16_17_n[12] & hp18_n[12]);
            assign sext_one_g[g] = sx_g;
          end
        end else begin : g_hsel_gen
          logic [HI_SEL_W-1:0] rd_hi_sel;
          ttg_onehot_mux #(.N(NREQ), .W(HI_SEL_W)) u_hsel (
            .sel  (bk_grant),
            .data (req_hi_sel_b[b]),
            .out  (rd_hi_sel)
          );
          assign h0_oh_lo = rd_hi_sel[3:0];
          assign h0_oh_hi = rd_hi_sel[3:0];
          assign h1_oh8   = rd_hi_sel[11:4];
          for (genvar g = 0; g < N_RD_GRP; g++) begin : g_sg_gen
            assign sext_one_g[g] = rd_hi_sel[12];
          end
        end

        // 5-level balanced inverting Hi readout: 4:1 AOI22->NAND2 (replicated h0_oh) -> 8:1 AOI22->NAND4 -> OR2.
        for (genvar q = 0; q < 8; q++) begin : g_hq
          logic [3:0]      h0_blk;
          logic [HI_W-1:0] hin [4];
          logic [HI_W-1:0] p0_n, p1_n;
          assign h0_blk = (q < 4) ? h0_oh_lo : h0_oh_hi;
          for (genvar i = 0; i < 4; i++) begin : g_in
            assign hin[i] = bank_hi_view[q * 4 + i];
          end
          assign p0_n     = ~((hin[0] & {HI_W{h0_blk[0]}}) | (hin[1] & {HI_W{h0_blk[1]}}));
          assign p1_n     = ~((hin[2] & {HI_W{h0_blk[2]}}) | (hin[3] & {HI_W{h0_blk[3]}}));
          assign hgrp8[q] = ~(p0_n & p1_n);
        end
        assign hhp0_n   = ~((hgrp8[0] & {HI_W{h1_oh8[0]}}) | (hgrp8[1] & {HI_W{h1_oh8[1]}}));
        assign hhp1_n   = ~((hgrp8[2] & {HI_W{h1_oh8[2]}}) | (hgrp8[3] & {HI_W{h1_oh8[3]}}));
        assign hhp2_n   = ~((hgrp8[4] & {HI_W{h1_oh8[4]}}) | (hgrp8[5] & {HI_W{h1_oh8[5]}}));
        assign hhp3_n   = ~((hgrp8[6] & {HI_W{h1_oh8[6]}}) | (hgrp8[7] & {HI_W{h1_oh8[7]}}));
        assign hi_pool  = ~(hhp0_n & hhp1_n & hhp2_n & hhp3_n);

        for (genvar g = 0; g < N_RD_GRP; g++) begin : g_rd_grp
          localparam int G_OFF = (g * NBANK * BANK_NRD + BK) * XLEN_BITS;
          (* dont_touch = "true" *) logic [LO_W-1:0] rd_lo_g;
          (* dont_touch = "true" *) logic [HI_W-1:0] rd_hi_g;
          assign rd_lo_g = lo_half0 | lo_half1;
          assign rd_hi_g = hi_pool  | {HI_W{sext_one_g[g]}};
          assign bank_rd_data[G_OFF +: XLEN_BITS] = {rd_hi_g, rd_lo_g};
        end

`ifndef SYNTHESIS
        // SVA equivalence oracle: PRE_HI_SEL must match 64:1 hi_meta_q + lo[39] sign-ext on every active bank port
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
          for (int r = 0; r < NREQ; r++) begin
            if (bk_grant[r]) begin
              assert (req_preg[r][BANK_W-1:0] == BANK_W'(b))
                else $error("prf_regfile: bk_grant bank mismatch b=%0d k=%0d r=%0d preg=%0d", b, k, r, req_preg[r]);
            end
          end
          if (|bk_grant) begin
            assert (sext_one_g[0] === (!ref_meta[HI_IDX_W] && (lo_half0[LO_W-1] | lo_half1[LO_W-1])))
              else $error("prf_regfile: PRE_HI_SEL sext_one mismatch b=%0d k=%0d got=%0b ref_v=%0b sign=%0b",
                          b, k, sext_one_g[0], ref_meta[HI_IDX_W], lo_half0[LO_W-1] | lo_half1[LO_W-1]);
            assert (h0_oh_lo === (4'd1 << ref_meta[1:0]))
              else $error("prf_regfile: PRE_HI_SEL h0_oh mismatch b=%0d k=%0d got=%b ref=%b",
                          b, k, h0_oh_lo, 4'd1 << ref_meta[1:0]);
            assert (h1_oh8 === (ref_meta[HI_IDX_W] ? (8'd1 << ref_meta[4:2]) : 8'd0))
              else $error("prf_regfile: PRE_HI_SEL h1_oh8 mismatch b=%0d k=%0d got=%b ref=%b",
                          b, k, h1_oh8, ref_meta[HI_IDX_W] ? (8'd1 << ref_meta[4:2]) : 8'd0);
          end else begin
            assert (sext_one_g[0] === 1'b0)
              else $error("prf_regfile: PRE_HI_SEL sext_one nonzero when bk_grant=0 b=%0d k=%0d", b, k);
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
