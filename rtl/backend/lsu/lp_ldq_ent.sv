// Ref: back-end/Lsu/RealLsuPipe.cpp  RealLsu (PLdq[24]: ReplayQueue entry; L1 AGU alloc -> first WB free)
`default_nettype none

// One ReplayQueue entry of the staged LSU (LSU_RQ_SIZE = 24).  Allocated at L1 AGU arrival and freed on first
// write-back (RAW violation tracking lives in decoupled sidecar lp_rawq[64]).
module lp_ldq_ent
  import ttg_cfg_pkg::*;
  import lp_pkg::*;
  import ttg_util_pkg::ttg_rob_younger;
  import memcpu_pkg::REPLAY_MSHR_HIT, memcpu_pkg::REPLAY_MSHR_FULL, memcpu_pkg::REPLAY_CONFLICT;
  import memcpu_pkg::replay_wait;
(
  input  logic                clk,
  input  logic                rst_n,
  input  logic                flush,
  input  logic                mispred,
  input  logic [ROBW-1:0]     dec_rob_idx,
  input  logic                dec_rob_flag,
  // P2 MMIO response
  input  logic                mm_go,
  input  logic [XLEN_BITS-1:0] mm_data,
  // P3a L2 decision of the port that targets this entry
  input  logic                l2_v,
  input  logic                l2_is_b,             // decision comes from L2b (STLF confirm), not L2a
  input  logic [EPW-1:0]      l2_ep,
  input  lp_l2dec_t           l2_dec,
  // P3b DCache response that targets this entry
  input  logic                rs_v,
  input  logic [EPW-1:0]      rs_ep,
  input  logic                rs_hit,
  input  logic [1:0]          rs_rep,
  input  logic [XLEN_BITS-1:0] rs_raw,
  input  logic                rs_busy,             // the response port already carries an L2 write-back
  // P5 write-back
  input  logic                wb_go,
  output logic [XLEN_BITS-1:0] res_v,              // registered result as seen by write-back
  // L2a CAM sidecar / MDP updates
  input  logic                sp_we,               // L2a CAM ran on this entry
  input  logic                sp_unk,              // L2a CAM saw an unknown-address older store
  input  logic                sp_mdp_blk,          // L2a CAM blocked on Store Set match
  input  logic [RAWQW-1:0]    sp_rawq_slot,        // assigned sidecar RawQueue slot
  output logic                fb_new_v,            // Store Set confidence feedback valid
  output logic                fb_new_hit,          // 1 = true overlap (+3), 0 = false wait (-1)
  // P6 AGU allocation into this ReplayQueue slot (from lp_ldq + lp_ldmeta)
  input  logic                ag_we,
  /* verilator lint_off UNUSEDSIGNAL */  // only payload fields are read from ag_s / ag_m
  input  lp_agu_ld_t          ag_s,
  input  lp_ldmeta_t          ag_m,
  /* verilator lint_on UNUSEDSIGNAL */
  // P8 DTLB result of the L1 slots
  input  logic [NLD-1:0]      tl_tgt,              // slot k targets this entry and asked the DTLB
  input  lp_tl_t              tl [NLD],
  // P9 MMIO load issue
  input  logic                rb_hi_valid,
  input  logic [ROBW-1:0]     rb_hi_rob_idx,
  input  logic                rb_head_valid,
  input  logic [ROBW-1:0]     rb_head_rob_idx,
  input  logic [SQW:0]        stq_head_tag,
  input  logic                unc_busy,
  output logic                mmw_ok,
  input  logic                mi_pick,
  // P12 launch (split into pre-DTLB l1_launch_pre and late 1-bit l1_tlb_ok to push tlb_ok to epoch D-pin)
  input  logic [NLD-1:0]      l1_tgt,
  input  logic [NLD-1:0]      l1_launch_pre,
  input  logic [NLD-1:0]      l1_tlb_ok,
  output logic                pipe_st,             // registered state == PIPE
  output logic                dcw_st,              // registered state == DCW
  output logic                wb3_st,              // registered state == WB3
  output logic                wbp_st,              // registered state == WBP
  output logic                kill_cur,            // registered entry killed by flush / mispredict
  // P13 wake-up
  input  logic [SQW:0]        head_tag,
  input  logic [SQ-1:0]       ev_sta,
  input  logic [SQ-1:0]       ev_data,
  input  logic [SQ-1:0]       ev_ret,
  input  logic [SQ-1:0]       ev_sc,
  input  logic [SQ-1:0]       stq_va_v,
  input  logic [SQ-1:0]       stq_data_v,
  input  logic [SQ-1:0]       stq_sc_ok,
  input  logic [SQ-1:0]       alive_post,
  input  lp_sta_info_t        sta_info [NST],
  input  lp_std_t             sdw [NSD],
  input  logic                fill_v,
  input  logic [LINEW-1:0]    fill_line,
  input  logic [NWCB-1:0]     wcb_valid_q,
  input  logic [NWCB-1:0]     wcb_drain_hit_mask,
  input  logic                full_ok,
  output logic                full_cand,
  // P14 replay register pick
  output logic                rdy9,
  input  logic                rp_pick,
  // state
  output lp_ldq_t             q_o,
  output logic                empty_w
);

  lp_ld_st_t st_q;
  lp_ldq_t   f_q;
  logic      is_wb_q, is_rdy_q;

  assign q_o     = f_q;
  assign empty_w = (st_q == LS_EMPTY);

  // ---- state chain P2 .. P3 ----
  lp_ld_st_t st1, st2, st3;
  logic      l2_ok, rs_ok, park_a, park_b;
  always_comb begin
    st1 = st_q;
    if (mm_go && st_q == LS_MMR) st1 = LS_WBP;
    l2_ok  = l2_v && (st1 == LS_PIPE) && (f_q.epoch == l2_ep);
    park_a = l2_ok && (l2_dec.act == L2_PARK);
    st2    = st1;
    if (l2_ok) begin
      case (l2_dec.act)
        L2_PARK: st2 = LS_RPW;
        L2_MMW:  st2 = LS_MMW;
        L2_DCW:  st2 = LS_DCW;
        L2_RDY:  st2 = LS_RDY;
        L2_WBP:  st2 = LS_WBP;
        L2_WBD:  st2 = LS_WB3;
        default: st2 = st1;
      endcase
    end
    rs_ok  = rs_v && (st2 == LS_DCW) && (f_q.epoch == rs_ep);
    park_b = rs_ok && !rs_hit;
    st3    = st2;
    if (rs_ok && rs_hit && rs_busy) st3 = LS_WBP;
    else if (rs_ok && rs_hit)       st3 = LS_WB3;
    if (park_b) st3 = LS_RPW;
  end

  // ---- fields after P3 (park information, rtype) ----
  logic [2:0]           rc3;
  logic [SQW-1:0]       blk3;
  logic [RWW-1:0]       wt3;
  logic [1:0]           rt3;
  logic [XLEN_BITS-1:0] res3;
  logic                 raw3;
  always_comb begin
    rc3  = f_q.rcause;
    blk3 = f_q.blk;
    wt3  = f_q.rwait;
    rt3  = f_q.rtype;
    res3 = f_q.result;
    raw3 = f_q.res_raw;
    if (mm_go && st_q == LS_MMR) begin
      res3 = mm_data;
      raw3 = 1'b0;
    end
    if (park_a) begin
      rc3  = l2_dec.cause;
      blk3 = l2_dec.blk;
      wt3  = l2_dec.wait_c;
    end
    if (rs_ok) rt3 = rs_rep;
    if (rs_ok && rs_hit && rs_busy) begin
      res3 = rs_raw;
      wt3  = RWW'(f_q.paddr[OW-1:0]);
      raw3 = 1'b1;
    end
    if (park_b) begin
      rc3  = 3'(RC_DC);
      blk3 = '0;
      wt3  = replay_wait(rs_rep);
    end
    // Purely registered result (MMIO response writes back next cycle; cuts lp_unc -> lp_wb)
    res_v = f_q.result;
  end

  // ---- P5 .. P11: WB free, AGU allocation, DTLB result, MMIO issue, flush / mispred ----
  lp_ld_st_t            st4, st5, st6, st8;
  logic                 sp_we_eff, tl_hit, tl_pf, kill;
  logic [31:0]          tl_pa;
  logic [XLEN_BITS-1:0] vaddr6;
  lp_tl_t               tl_s;
  logic [ROBW-1:0]      ridx7;
  logic                 rflg7;
  logic [EPW-1:0]       epoch_p1, epoch_nx;
  logic [NLD-1:0]       ep_pre;
  logic                 ep_bump;

  assign sp_we_eff = l2_ok && !l2_is_b && sp_we;
  assign epoch_p1  = f_q.epoch + EPW'(1);

  always_comb begin
    tl_s = '0;
    for (int k = 0; k < NLD; k++) if (tl_tgt[k]) tl_s = tl[k];
    st4     = wb_go ? LS_EMPTY : st3;
    st5     = ag_we ? LS_PIPE  : st4;
    pipe_st = (st_q == LS_PIPE);
    dcw_st  = (st_q == LS_DCW);
    wb3_st  = (st_q == LS_WB3);
    wbp_st  = is_wb_q;
    vaddr6  = ag_we ? ag_s.vaddr : f_q.vaddr;
    tl_hit  = tl_s.hit;
    tl_pf   = tl_s.pf;
    tl_pa   = tl_s.paddr;
    mmw_ok  = (st_q == LS_MMW) &&
              (rb_hi_valid ? (rb_hi_rob_idx == f_q.rob_idx)
                           : (rb_head_valid && (rb_head_rob_idx == f_q.rob_idx))) &&
              ({f_q.snap_flag, f_q.snap_idx} == stq_head_tag) && !unc_busy;
    st6      = mi_pick ? LS_MMR : st5;
    ridx7    = ag_we ? ag_s.rob_idx  : f_q.rob_idx;
    rflg7    = ag_we ? ag_s.rob_flag : f_q.rob_flag;
    kill     = flush || (mispred && (ag_we || st_q != LS_EMPTY) &&
                         ttg_rob_younger(ridx7, rflg7, dec_rob_idx, dec_rob_flag));
    st8      = kill ? LS_EMPTY : st6;
    kill_cur = flush || (mispred && (st_q != LS_EMPTY) &&
                         ttg_rob_younger(f_q.rob_idx, f_q.rob_flag, dec_rob_idx, dec_rob_flag));
    // W9b: precompute pre-DTLB target mask & epoch+1 at t=0; push late l1_tlb_ok to single 2:1 mux at D-pin
    ep_pre   = kill ? '0 : (l1_tgt & l1_launch_pre);
    ep_bump  = |(ep_pre & l1_tlb_ok);
    epoch_nx = ep_bump ? epoch_p1 : f_q.epoch;
  end

  // ---- P13 wake-up ----
  lp_ld_st_t            st9;
  logic [2:0]           rc9;
  logic [RWW-1:0]       wt9;
  logic [XLEN_BITS-1:0] res9;
  logic                 raw9, fill_hit, wake_dc, rpw_a;
  logic                 no_l1_spec_p3, no_l1_spec_p13;
  lp_wk_t               ew;

  lp_wk u_wk (
    .cause(f_q.rcause), .blk(f_q.blk),
    .l_voff(f_q.vaddr[11:0]), .l_paddr(f_q.paddr),
    .l_func3(f_q.func3), .ev_sta(ev_sta), .ev_data(ev_data), .ev_ret(ev_ret), .ev_sc(ev_sc),
    .l_stq_tag({f_q.snap_flag, f_q.snap_idx}), .head_tag(head_tag),
    .stq_va_v(stq_va_v), .stq_data_v(stq_data_v), .stq_sc_ok(stq_sc_ok),
    .alive_post(alive_post), .sta_info(sta_info), .sdw(sdw), .o(ew)
  );

  always_comb begin
    rpw_a          = (st_q == LS_RPW) && !kill_cur;
    fill_hit       = fill_v && (f_q.rtype == REPLAY_MSHR_HIT) && (fill_line == f_q.paddr[31 -: LINEW]);
    wake_dc        = fill_hit || (fill_v && (f_q.rtype == REPLAY_MSHR_FULL) && full_ok);
    full_cand      = (st_q == LS_RPW) && !kill_cur && (f_q.rcause == 3'(RC_DC)) &&
                     fill_v && (f_q.rtype == REPLAY_MSHR_FULL);
    no_l1_spec_p3  = (l2_ok && !l2_is_b && (l2_dec.act == L2_RDY) && (l2_dec.cause == RC_TLB)) ? 1'b1 :
                     ((rs_ok && !rs_hit && (rs_rep != REPLAY_CONFLICT)) ? 1'b1 : f_q.no_l1_spec);
    no_l1_spec_p13 = (rpw_a && (f_q.rcause == 3'(RC_DC)) && fill_hit) ? 1'b0 : no_l1_spec_p3;
  end

  always_comb begin
    st9  = st8;
    rc9  = rc3;
    wt9  = wt3;
    res9 = res3;
    raw9 = raw3;
    if (rpw_a) begin
      case (f_q.rcause)
        3'(RC_TLB), 3'(RC_DC): begin
          if (f_q.rcause == 3'(RC_DC) && wake_dc) wt9 = '0;
          else if (f_q.rwait != '0) wt9 = f_q.rwait - RWW'(1);
          if (wt9 == '0) st9 = LS_RDY;
        end
        3'(RC_ADDR), 3'(RC_HOLD), 3'(RC_DATA): begin
          if (ew.rdy) st9 = LS_RDY;
          if (ew.wbp) st9 = LS_WBP;
          if (ew.rc_set) rc9 = ew.rc;
          if (ew.wt_set) wt9 = ew.wt;
          if (ew.res_set) begin
            res9 = ew.res;
            raw9 = 1'b1;
          end
        end
        3'(RC_SBUF): begin
          if (f_q.blk < SQW'(NWCB)) begin
            if (wcb_drain_hit_mask[f_q.blk[WCBW-1:0]] || !wcb_valid_q[f_q.blk[WCBW-1:0]]) st9 = LS_RDY;
          end else begin
            if ((|wcb_drain_hit_mask) || !(|wcb_valid_q)) st9 = LS_RDY;
          end
        end
        default: st9 = st8;
      endcase
    end
    // W10C: pure-FF replay eligibility decoupled from combinational mispred (lp_rp gates take with !flush && !mispred)
    rdy9 = is_rdy_q;
  end

  // Store Set confidence feedback: triggered when an MDP-blocked load resolves in L2b or RC_ADDR wake.
  logic l2b_resolved, rc_resolved;
  always_comb begin
    l2b_resolved = l2_ok && l2_is_b && f_q.mdp_blk && !(l2_dec.act == L2_PARK && l2_dec.cause == RC_ADDR);
    rc_resolved  = rpw_a && (f_q.rcause == 3'(RC_ADDR)) && f_q.mdp_blk && (ew.rdy || ew.rc_set || ew.wbp);
    fb_new_v     = l2b_resolved || (rc_resolved && ev_sta[f_q.blk]);
    fb_new_hit   = l2b_resolved ? (l2_dec.act != L2_RDY) : !ew.rdy;
  end

  // ---- registers ----
  lp_ld_st_t st_d;
  assign st_d = rp_pick ? LS_PIPE : st9;

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      st_q     <= LS_EMPTY;
      is_wb_q  <= 1'b0;
      is_rdy_q <= 1'b0;
    end else begin
      st_q     <= st_d;
      is_wb_q  <= (st_d == LS_WBP);
      is_rdy_q <= (st_d == LS_RDY);
    end
  end

`ifndef SYNTHESIS
  assert property (@(posedge clk) disable iff (!rst_n)
    (is_wb_q == (st_q == LS_WBP)) && (is_rdy_q == (st_q == LS_RDY)))
    else $error("[lp_ldq_ent] state shadow FF mismatch");
`endif

  always_ff @(posedge clk) begin
    f_q.epoch <= epoch_nx;
    if (ag_we) begin
      f_q.rob_idx    <= ag_s.rob_idx;
      f_q.rob_flag   <= ag_s.rob_flag;
      f_q.dest_preg  <= ag_s.dest;
      f_q.func3      <= ag_s.func3;
      f_q.vaddr      <= ag_s.vaddr;
      f_q.pa_v       <= 1'b0;
      f_q.paddr      <= '0;
      f_q.mmio       <= 1'b0;
      f_q.pf         <= 1'b0;
      f_q.lrsc       <= ag_s.lr;
      f_q.result     <= '0;
      f_q.snap_idx   <= ag_s.snap_idx;
      f_q.snap_flag  <= ag_s.snap_flag;
      f_q.rcause     <= '0;
      f_q.blk        <= '0;
      f_q.rwait      <= '0;
      f_q.rtype      <= '0;
      f_q.ss_v       <= ag_m.ss_v;
      f_q.ssid       <= ag_m.ssid;
      f_q.mdp_blk    <= 1'b0;
      f_q.rawq_v     <= 1'b0;
      f_q.rawq_idx   <= '0;
      f_q.mdp        <= ag_m.mdp;
      f_q.pc         <= ag_m.pc;
      f_q.no_l1_spec <= 1'b0;
      f_q.res_raw    <= 1'b0;
    end else begin
      f_q.rcause     <= rc9;
      f_q.blk        <= blk3;
      f_q.rwait      <= wt9;
      f_q.rtype      <= rt3;
      f_q.result     <= res9;
      f_q.res_raw    <= raw9;
      f_q.no_l1_spec <= no_l1_spec_p13;
      if (sp_we_eff) begin
        f_q.rawq_v  <= sp_unk;
        if (sp_unk) f_q.rawq_idx <= sp_rawq_slot;
        f_q.mdp_blk <= sp_mdp_blk;
      end else if (l2b_resolved || rc_resolved) begin
        f_q.mdp_blk <= 1'b0;
      end
    end
    if (tl_hit) begin
      f_q.pa_v  <= 1'b1;
      f_q.paddr <= tl_pa;
      f_q.mmio  <= tl_s.mmio;
    end
    if (tl_pf) begin
      f_q.pf      <= 1'b1;
      f_q.result  <= vaddr6;
      f_q.res_raw <= 1'b0;
    end
  end

endmodule

`default_nettype wire
