// Ref: back-end/Lsu/LsuPipeWriteback.cpp  RealLsu::lsu2exe (post-DTLB 32-bit PA violation check, SPD defer / release)
`default_nettype none

// Memory-dependence speculation of one LDQ entry (EXP-077), ordered identically to RealLsu::lsu2exe:
//   1. Post-DTLB 32-bit PA violation check (pure FF -> FF): compares registered f_q.paddr against registered
//      sta_chk_q[NST] (with precomputed paddr_p1/m1, zero 29b adders) for older stores in [spec_lo, older_e).
//      Runs before write-back frees so a violating WB3/WBP load defers straight to RDY and an SPD load re-executes.
//   2. Write-back defer: a spec load keeps its entry as SPD (or RDY/second if violated).
//   3. SPD release: when no older store lacks a PA (older_e <= unk_rank), SPD moves to WBP (second=1).
module lp_ent_ms
  import ttg_cfg_pkg::*;
  import lp_pkg::*;
(
  input  lp_ld_st_t           st3,       // state after P2/P3 (before write-back frees)
  input  logic                wb_go,
  input  logic                wb_go_d,   // write-back comes from direct / L3 path (not a WBP pick)
  /* verilator lint_off UNUSEDSIGNAL */  // only speculation / address fields are read from f_q & sta_chk_q
  input  lp_ldq_t             f_q,
  input  lp_sta_chk_t         sta_chk_q [NST],
  /* verilator lint_on UNUSEDSIGNAL */
  input  logic                sp_we_eff, // L2a CAM ran on this entry this cycle (already saw sta_chk_q's PA)
  input  logic [SQW:0]        head_tag,
  input  logic [CNTW-1:0]     count_q,
  input  logic                unk_any,   // some store of the STQ ring lacks a translated PA
  input  logic [SQW-1:0]      unk_rank,  // rank (from the head) of the oldest such store
  input  logic [NST-1:0]      sc_v,      // qualified post-DTLB STA check entries
  input  logic [SQW-1:0]      sc_rank [NST],
  output lp_ld_st_t           st4v,
  output logic                dfr,       // this write-back is deferred (the entry stays)
  output logic                sec4v,     // next value of `second`
  output logic                vio_n,     // next value of `vio`
  output logic                vio_new,   // the entry became a violator in this cycle
  output logic [MDPW-1:0]     vio_smdp   // Store Set index of the lowest matching violating STA port
);

  logic [NST-1:0]  ov32, ovl, ovl_oh;
  /* verilator lint_off UNUSEDSIGNAL */  // any is unused (vio_new uses |ovl directly)
  logic            ovl_any;
  /* verilator lint_on UNUSEDSIGNAL */
  for (genvar k = 0; k < NST; k++) begin : g_ov
    assign ov32[k] = (rel32_pre_s(f_q.paddr, f_q.func3, sta_chk_q[k].paddr, sta_chk_q[k].paddr_p1,
                                  sta_chk_q[k].paddr_m1, sta_chk_q[k].func3) != 2'd0);
  end
  ttg_first_set #(.N(NST)) u_ovl_first (.req(ovl), .onehot(ovl_oh), .any(ovl_any));

  logic [CNTW-1:0] older_e;
  logic [SQW:0]    lo_diff;
  logic [SQW-1:0]  spec_lo;
  lp_ld_st_t       st3v, st4;
  logic            v_elig, vio_pre, sec3v, sec4, rel;

  // Ref: RealLsu::lsu2exe
  always_comb begin
    older_e = older_cnt(f_q.snap_flag, f_q.snap_idx, head_tag[SQW], head_tag[SQW-1:0], count_q);
    lo_diff = f_q.spec_lo_tag - head_tag;
    spec_lo = lo_diff[SQW] ? '0 : lo_diff[SQW-1:0];

    v_elig = f_q.spec && !f_q.vio && !f_q.second && !sp_we_eff &&
             (st3 == LS_PIPE || st3 == LS_DCW || st3 == LS_WBP || st3 == LS_WB3 || st3 == LS_SPD ||
              st3 == LS_RPW);
    for (int k = 0; k < NST; k++) begin
      ovl[k] = sc_v[k] && (CNTW'(sc_rank[k]) >= CNTW'(spec_lo)) && (CNTW'(sc_rank[k]) < older_e) && ov32[k];
    end
    vio_new  = v_elig && (|ovl);
    vio_smdp = '0;
    for (int k = 0; k < NST; k++) begin
      if (ovl_oh[k]) vio_smdp = sta_chk_q[k].mdp;
    end
    vio_pre = f_q.vio || vio_new;

    // 1. Violation on an already-SPD load immediately forces re-execution
    st3v  = (vio_new && st3 == LS_SPD) ? LS_RDY : st3;
    sec3v = f_q.second || (vio_new && st3 == LS_SPD);

    // 2. Write-back defer (sees vio_pre from step 1)
    dfr  = wb_go && !f_q.second && f_q.spec && !f_q.pf && !f_q.mmio && !f_q.lrsc;
    st4  = wb_go ? (dfr ? (vio_pre ? LS_RDY : LS_SPD) : LS_EMPTY) : st3v;
    sec4 = sec3v || (dfr && vio_pre);

    // 3. SPD release (L3 direct write-backs may release in the same cycle; WBP picks wait one cycle)
    rel   = (st4 == LS_SPD) && !(wb_go && !wb_go_d) && (!unk_any || older_e <= CNTW'(unk_rank));
    st4v  = rel ? LS_WBP : st4;
    sec4v = sec4 || rel;
    vio_n = vio_pre;
  end

endmodule

`default_nettype wire
