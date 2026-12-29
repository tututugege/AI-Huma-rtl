// Ref: back-end/Lsu/RealLsuPipe.cpp  RealLsu (PLdq[24]: ReplayQueue entry; L1 AGU alloc -> first WB free)
`default_nettype none

// One ReplayQueue entry of the staged LSU (LSU_RQ_SIZE = 24).  Allocated at L1 AGU arrival and freed on first
// write-back (RAW violation tracking lives in decoupled sidecar lp_rawq[64]).
module lp_ldq_ent
  import ttg_cfg_pkg::*;
  import lp_pkg::*;
  import ttg_util_pkg::ttg_rob_younger;
  import memcpu_pkg::REPLAY_HIT, memcpu_pkg::REPLAY_MSHR_HIT, memcpu_pkg::REPLAY_MSHR_FULL,
         memcpu_pkg::REPLAY_CONFLICT;
  import memcpu_pkg::replay_wait;
#(
  parameter bit USE_PRE_L2B_WBP = 1'b0,
  parameter bit PRE_MATCHED_EP  = 1'b0,
  parameter bit INT_WB_CAP2     = 1'b0,
  localparam int WBP_NCLS       = INT_WB_CAP2 ? (FPRF_WR_BANK_NUM + PRF_BANK_NUM + 1) : (FPRF_WR_BANK_NUM + 1)
) (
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
`ifdef VERILATOR
  input  logic [XLEN_BITS-1:0] l2_fwd_data = '0,   // EXP-121: L2b forward data on FP-bank L2_WBP defer
  input  logic                l2b_wbp = 1'b0,      // W10-T2: decoupled L2b FP-defer WBP flag (severs u_cam -> result)
  input  logic                l2a_ma_wbp = 1'b0,   // decoupled L2a MA->WBP flag (u_cam-free!)
  input  logic                l2b_rdy = 1'b0,      // decoupled L2b RDY flag (u_cam-free!)
`else
  input  logic [XLEN_BITS-1:0] l2_fwd_data,        // EXP-121: L2b forward data on FP-bank L2_WBP defer
  input  logic                l2b_wbp,             // W10-T2: decoupled L2b FP-defer WBP flag (severs u_cam -> result)
  input  logic                l2a_ma_wbp,          // decoupled L2a MA->WBP flag (u_cam-free!)
  input  logic                l2b_rdy,             // decoupled L2b RDY flag (u_cam-free!)
`endif
  // P3b DCache response that targets this entry
  input  logic                rs_v,
  input  logic [EPW-1:0]      rs_ep,
  input  logic                rs_hit,
  input  logic [1:0]          rs_rep,
  input  logic [XLEN_BITS-1:0] rs_raw,
  input  logic                rs_busy,             // L2b/L2a already claimed this load port (stays LS_DCW until C3)
  // A1-v2: Cycle-3 pure-FF override action (from lp_l3 / s3_pend / dcache_s3_ld)
  input  lp_c3_act_t          c3_act,
  // A1-v2: Cycle-4 registered WriteBuffer / fr_word bypass forwarding sideband
  input  logic                wbf_v,
  input  logic [EPW-1:0]      wbf_ep,
  input  logic [XLEN_BITS-1:0] wbf_raw,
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
  /* verilator lint_off UNUSEDSIGNAL */  // paddr[11:0] checked in SVA only; synthesis uses tl.pa_ovf
  input  lp_tl_t              tl [NLD],
  /* verilator lint_on UNUSEDSIGNAL */
  // P9 MMIO load issue
  input  logic                rb_hi_valid,
  input  logic [ROBW-1:0]     rb_hi_rob_idx,
  input  logic                rb_head_valid,
  input  logic [ROBW-1:0]     rb_head_rob_idx,
  input  logic [SQW:0]        stq_head_tag,
  input  logic                unc_busy,
  output logic                mmw_ok,
  input  logic                mi_pick,
  // P12 launch (A1 Scheme A: unconditional pre-DTLB epoch bump on DCache launch)
  input  logic [NLD-1:0]      l1_tgt,
  input  logic [NLD-1:0]      l1_launch_pre,
  output logic                pipe_st,             // registered state == PIPE
  output logic                dcw_st,              // registered state == DCW
  output logic                rpw_st,              // registered state == RPW
  output logic                wb3_st,              // registered state == WB3
  output logic                wbp_st,              // registered state == WBP
  output logic                kill_cur,            // registered entry killed by flush / mispredict
  // P13 wake-up
  input  logic [SQW:0]        head_tag,
  input  logic [SQ-1:0]       ev_sta,
  input  logic [SQ-1:0]       ev_data,
  input  logic [NRET-1:0]     ret_pfx,
  input  logic [SQ-1:0]       ev_sc,
  input  logic [SQ-1:0]       stq_va_v,
  input  logic [SQ-1:0]       stq_data_v,
  input  logic [SQ-1:0]       stq_sc_ok,
  input  logic [SQ-1:0]       alive_post,
  input  lp_sta_info_t        sta_info [NSTA_EV],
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
  output logic                empty_w,
  output logic [WBP_NCLS-1:0] wbp_cls_o            // W10-T2 / v4a: pre-registered onehot0 WBP class
);

  if (!USE_PRE_L2B_WBP) begin : g_unused_l2b_wbp
    logic unused_l2b_wbp;
    assign unused_l2b_wbp = l2b_wbp ^ l2a_ma_wbp ^ l2b_rdy;
  end
  if (PRE_MATCHED_EP) begin : g_unused_ep
    logic unused_ep;
    assign unused_ep = (^l2_ep) ^ (^rs_ep) ^ (^wbf_ep);
  end

  // W5-1 + Bundle C F6: internal state drops canonical vaddr[63:39] (25b) and dedups vaddr[11:0] == paddr[11:0] (12b).
  // Non-canonical faulting VAs are preserved verbatim in f_q.result[63:0] (protected by !pf_q on rs_raw_we).
  typedef struct packed {
    logic [ROBW-1:0]      rob_idx;
    logic                 rob_flag;
    logic [PRFW-1:0]      dest_preg;
    logic [2:0]           func3;
    logic                 pa_v;
    logic                 mmio, pf, ma, lrsc;
    logic [XLEN_BITS-1:0] result;
    logic [SQW-1:0]       snap_idx;
    logic                 snap_flag;
    logic [2:0]           rcause;
    logic [SQW-1:0]       blk;
    logic [RWW-1:0]       rwait;
    logic [1:0]           rtype;
    logic [EPW-1:0]       epoch;
    logic                 ss_v;
    logic [SSIDW-1:0]     ssid;
    logic                 mdp_blk;
    logic                 rawq_v;
    logic [RAWQW-1:0]     rawq_idx;
    logic [MDPW-1:0]      mdp;
    logic [31:0]          pc;
    logic                 no_l1_spec;
    logic                 utag_replayed;
    logic                 res_raw;
  } lp_ldq_int_t;

  lp_ld_st_t   st_q;
  lp_ldq_int_t f_q;
  logic [26:0]         va_hi_q;   // vaddr[38:12]
  logic [PPN_BITS-1:0] pa_hi_q;   // paddr[PA_BITS-1:12]
  logic [11:0]         off_q;     // shared page offset: vaddr[11:0] == paddr[11:0]
  logic                pa_ovf_q;  // 1 when BARE-mode va_hi_nz clamped paddr to PA_BITS'(32'h7fff_ffff) (mmio=1)
  logic                is_empty_q, is_wb_q, is_rdy_q;
  logic [WBP_NCLS-1:0] wbp_cls_q;

  logic [XLEN_BITS-1:0] ent_vaddr;
  logic [PA_BITS-1:0]   ent_paddr;
  // Preserve raw vaddr[63:39] in f_q.result[63:39] while !pa_v (cancelled/fenced/replayed loads) or pf/ma (fault VA)
  assign ent_vaddr = {(!f_q.pa_v || f_q.pf || f_q.ma) ? f_q.result[XLEN_BITS-1:39] : {25{va_hi_q[26]}}, va_hi_q, off_q};
  assign ent_paddr = {pa_hi_q, pa_ovf_q ? 12'hfff : off_q};

  always_comb begin
    q_o.rob_idx    = f_q.rob_idx;
    q_o.rob_flag   = f_q.rob_flag;
    q_o.dest_preg  = f_q.dest_preg;
    q_o.func3      = f_q.func3;
    q_o.vaddr      = ent_vaddr;
    q_o.pa_v       = f_q.pa_v;
    q_o.paddr      = ent_paddr;
    q_o.mmio       = f_q.mmio;
    q_o.pf         = f_q.pf;
    q_o.ma         = f_q.ma;
    q_o.lrsc       = f_q.lrsc;
    q_o.result     = f_q.result;
    q_o.snap_idx   = f_q.snap_idx;
    q_o.snap_flag  = f_q.snap_flag;
    q_o.rcause     = f_q.rcause;
    q_o.blk        = f_q.blk;
    q_o.rwait      = f_q.rwait;
    q_o.rtype      = f_q.rtype;
    q_o.epoch      = f_q.epoch;
    q_o.ss_v       = f_q.ss_v;
    q_o.ssid       = f_q.ssid;
    q_o.mdp_blk    = f_q.mdp_blk;
    q_o.rawq_v     = f_q.rawq_v;
    q_o.rawq_idx   = f_q.rawq_idx;
    q_o.mdp        = f_q.mdp;
    q_o.pc         = f_q.pc;
    q_o.no_l1_spec    = f_q.no_l1_spec;
    q_o.utag_replayed = f_q.utag_replayed;
    q_o.res_raw       = f_q.res_raw;
  end
  assign empty_w = is_empty_q;

  // ---- state chain P2 .. P3 (A1-v2 + Track B: pure-FF st_q partition, zero duplicate epoch compares) ----
  lp_ld_st_t st2_pipe;
  logic      l2_ep_ok, rs_ep_ok, wbf_ep_ok;
  logic      l2_ok, l2a_dcw, rs_ok, rs_ok_l3, wbf_ok, rs_raw_we_nodtlb, park_a, park_b;
  logic      tl_hit, tl_pf, tl_ma, tl_mmio;
  always_comb begin
    l2_ep_ok  = PRE_MATCHED_EP ? 1'b1 : (f_q.epoch == l2_ep);
    rs_ep_ok  = PRE_MATCHED_EP ? 1'b1 : (f_q.epoch == rs_ep);
    wbf_ep_ok = PRE_MATCHED_EP ? 1'b1 : (f_q.epoch == wbf_ep);
    l2_ok     = l2_v && (st_q == LS_PIPE) && l2_ep_ok;
    l2a_dcw   = l2_ok && !l2_is_b && (l2_dec.act == L2_DCW);
    park_a    = l2_ok && (l2_dec.act == L2_PARK);
    st2_pipe  = LS_PIPE;
    if (l2_ok) begin
      case (l2_dec.act)
        L2_PARK: st2_pipe = LS_RPW;
        L2_MMW:  st2_pipe = LS_MMW;
        L2_DCW:  st2_pipe = LS_DCW;
        L2_RDY:  st2_pipe = LS_RDY;
        L2_WBP:  st2_pipe = LS_WBP;
        L2_WBD:  st2_pipe = LS_WB3;
        default: st2_pipe = LS_PIPE;
      endcase
    end
    // Decoupled from l2b_dec (l2_is_b never emits L2_DCW, and C4 wbf never arrives on C2 LS_PIPE)
    rs_ok    = rs_v && ((st_q == LS_DCW) || l2a_dcw) && rs_ep_ok;
    rs_ok_l3 = rs_ok && rs_hit && !rs_busy;
    // Wave 9 T2 + A1-v2: drop rs_busy and DTLB from rs_raw_we_nodtlb (DTLB gates ONLY f_q.result/res_raw FF D-pin!)
    // Preserves raw DCache word for both L2b-collided fast hits (rs_busy==1) and C2 FP-bank-deferred loads!
    rs_raw_we_nodtlb = rs_v && rs_hit && !f_q.pf && !f_q.ma && rs_ep_ok &&
                       ((st_q == LS_DCW) || (l2_ok && !l2_is_b));
    park_b = rs_ok && !rs_hit;
    // Fast Track 3 (WCB_1C): accept Cycle-4 wb_fwd on LS_WB3 when registered c3_act holds st == LS_DCW
    wbf_ok = wbf_v &&
             (((st_q == LS_DCW) && !park_b && !(c3_act.en && (c3_act.st != LS_DCW))) ||
              ((st_q == LS_WB3) && c3_act.en && (c3_act.st == LS_DCW))) && wbf_ep_ok;
  end

  logic c3_eff;
  assign c3_eff = c3_act.en && !park_b && !rs_ok_l3 && !wbf_ok;

  // ---- fields after P3 (park information, rtype) ----
  logic [2:0]           rc3;
  logic [SQW-1:0]       blk3;
  logic [RWW-1:0]       wt3;
  logic [1:0]           rt3;
  logic [XLEN_BITS-1:0] res_pre;
  logic                 raw_pre;
  always_comb begin
    rc3     = f_q.rcause;
    blk3    = f_q.blk;
    wt3     = f_q.rwait;
    rt3     = f_q.rtype;
    res_pre = f_q.result;
    raw_pre = f_q.res_raw;
    if (mm_go && st_q == LS_MMR) begin
      res_pre = mm_data;
      raw_pre = 1'b0;
    end
    if (USE_PRE_L2B_WBP ? (l2b_wbp && (st_q == LS_PIPE))
                        : (l2_ok && l2_is_b && (l2_dec.act == L2_WBP))) begin
      res_pre = l2_fwd_data;
      raw_pre = 1'b0;
    end
    if (rs_raw_we_nodtlb || wbf_ok) begin
      wt3 = RWW'(off_q[OW-1:0]);
    end
    // park_a retains priority on f_q.rwait (RC_DATA borrows rwait for store byte offset)
    if (park_a) begin
      rc3  = l2_dec.cause;
      blk3 = l2_dec.blk;
      wt3  = l2_dec.wait_c;
    end
    if (rs_ok && !rs_hit) rt3 = rs_rep;
    if (park_b) begin
      rc3  = 3'(RC_DC);
      blk3 = '0;
      wt3  = replay_wait(rs_rep);
    end
    if (c3_eff) begin
      if (c3_act.set_park) begin
        rc3  = 3'(c3_act.rcause);
        blk3 = c3_act.blk;
        wt3  = c3_act.rwait;
      end
      if (c3_act.set_rtype) rt3 = c3_act.rtype;
      if (c3_act.set_res) begin
        // A1-v2: store raw 64b WCB word with res_raw=1 (lp_wb runs extract_data next cycle -> ZERO extract_data in C3!)
        res_pre = c3_act.res;
        raw_pre = 1'b1;
        wt3     = RWW'(off_q[OW-1:0]);
      end
    end
    if (wbf_ok) rt3 = REPLAY_HIT;
    // Purely registered result (MMIO response writes back next cycle; cuts lp_unc -> lp_wb)
    res_v = f_q.result;
  end

  // ---- P5 .. P11: WB free, AGU allocation, DTLB result, MMIO issue, flush / mispred ----
  logic                 sp_we_eff, tl_pa_ovf, tl_ok_e, kill;
  logic [PPN_BITS-1:0]  tl_pa_hi;
  logic [NLD-1:0]       tl_hit_v, tl_pf_v, tl_ma_v, tl_mmio_v, tl_pa_ovf_v;
  logic [ROBW-1:0]      ridx7;
  logic                 rflg7;
  logic [EPW-1:0]       epoch_p1, epoch_nx;
  logic [NLD-1:0]       ep_pre;
  logic                 ep_bump;

  assign sp_we_eff = l2_ok && !l2_is_b && sp_we;
  assign epoch_p1  = f_q.epoch + EPW'(1);

  always_comb begin
    tl_pa_hi = '0;
    for (int k = 0; k < NLD; k++) begin
      tl_hit_v[k]    = tl[k].hit;
      tl_pf_v[k]     = tl[k].pf;
      tl_ma_v[k]     = tl[k].ma;
      tl_mmio_v[k]   = tl[k].mmio;
      tl_pa_ovf_v[k] = tl[k].pa_ovf;
      tl_pa_hi       = tl_pa_hi | ({PPN_BITS{tl_tgt[k]}} & tl[k].paddr[PA_BITS-1:12]);
    end
    // W6A / W8-C: flat one-hot AND-OR for DTLB hit/pf/ma/mmio/pa_ovf (eliminates 36b tl_pa==32'h7fff_ffff compare)
    tl_hit    = |(tl_tgt & tl_hit_v);
    tl_pf     = |(tl_tgt & tl_pf_v);
    tl_ma     = |(tl_tgt & tl_ma_v);
    tl_mmio   = |(tl_tgt & tl_mmio_v);
    tl_pa_ovf = |(tl_tgt & tl_pa_ovf_v);
    tl_ok_e   = f_q.pa_v ? !f_q.mmio : (tl_hit && !tl_mmio);
    pipe_st = (st_q == LS_PIPE);
    dcw_st  = (st_q == LS_DCW);
    rpw_st  = (st_q == LS_RPW);
    wb3_st  = (st_q == LS_WB3);
    wbp_st  = is_wb_q;
    mmw_ok  = (st_q == LS_MMW) &&
              (rb_hi_valid ? (rb_hi_rob_idx == f_q.rob_idx)
                           : (rb_head_valid && (rb_head_rob_idx == f_q.rob_idx))) &&
              ({f_q.snap_flag, f_q.snap_idx} == stq_head_tag) && !unc_busy;
    ridx7    = ag_we ? ag_s.rob_idx  : f_q.rob_idx;
    rflg7    = ag_we ? ag_s.rob_flag : f_q.rob_flag;
    kill     = flush || (mispred && (ag_we || st_q != LS_EMPTY) &&
                         ttg_rob_younger(ridx7, rflg7, dec_rob_idx, dec_rob_flag));
    kill_cur = flush || (mispred && (st_q != LS_EMPTY) &&
                         ttg_rob_younger(f_q.rob_idx, f_q.rob_flag, dec_rob_idx, dec_rob_flag));
    // A1 Scheme A: unconditional pre-DTLB epoch bump on Cycle-1 DCache launch
    ep_pre   = kill ? '0 : (l1_tgt & l1_launch_pre);
    ep_bump  = |ep_pre;
    epoch_nx = ep_bump ? epoch_p1 : f_q.epoch;
  end

  // ---- P13 wake-up ----
  logic [2:0]           rc9;
  logic [RWW-1:0]       wt9;
  logic                 raw9, fill_hit, wake_dc, rpw_a, c3_rpw_ov, sbuf_wake, rpw_to_rdy, rpw_to_wbp;
  logic                 no_l1_spec_p3, no_l1_spec_p13;
  lp_wk_t               ew;

  lp_wk #(.USE_RET_PFX(1'b0)) u_wk (
    .cause(f_q.rcause), .blk(f_q.blk),
    .l_voff(off_q), .l_paddr(ent_paddr),
    .l_func3(f_q.func3), .ev_sta(ev_sta), .ev_data(ev_data), .ret_pfx(ret_pfx), .ev_sc(ev_sc),
    .l_stq_tag({f_q.snap_flag, f_q.snap_idx}), .head_tag(head_tag),
    .stq_va_v(stq_va_v), .stq_data_v(stq_data_v), .stq_sc_ok(stq_sc_ok),
    .alive_post(alive_post), .sta_info(sta_info), .sdw(sdw), .o(ew)
  );

  always_comb begin
    // Gate rpw_a if C3 s3_pend(from_dcblk) already moved this entry out of LS_RPW
    c3_rpw_ov      = c3_act.en && (c3_act.st != LS_RPW);
    rpw_a          = (st_q == LS_RPW) && !c3_rpw_ov && !kill_cur;
    fill_hit       = fill_v && (f_q.rtype == REPLAY_MSHR_HIT) && (fill_line == {pa_hi_q, off_q[11:6]});
    wake_dc        = fill_hit || (fill_v && (f_q.rtype == REPLAY_MSHR_FULL) && full_ok);
    full_cand      = rpw_a && (f_q.rcause == 3'(RC_DC)) &&
                     fill_v && (f_q.rtype == REPLAY_MSHR_FULL);
    sbuf_wake      = (f_q.blk < SQW'(NWCB))
                     ? (wcb_drain_hit_mask[f_q.blk[WCBW-1:0]] || !wcb_valid_q[f_q.blk[WCBW-1:0]])
                     : ((|wcb_drain_hit_mask) || !(|wcb_valid_q));
    rpw_to_wbp     = ((f_q.rcause == 3'(RC_ADDR)) || (f_q.rcause == 3'(RC_DATA))) && ew.wbp;
    rpw_to_rdy     = ((f_q.rcause == 3'(RC_TLB))  && (f_q.rwait[RWW-1:1] == '0)) ||
                     ((f_q.rcause == 3'(RC_DC))   && (wake_dc || (f_q.rwait[RWW-1:1] == '0))) ||
                     (((f_q.rcause == 3'(RC_ADDR)) || (f_q.rcause == 3'(RC_HOLD)) || (f_q.rcause == 3'(RC_DATA))) &&
                      ew.rdy) ||
                     ((f_q.rcause == 3'(RC_SBUF)) && sbuf_wake);
    no_l1_spec_p3  = ((l2_ok && (l2_dec.act == L2_RDY) && l2_dec.fb_skip && (l2_dec.cause == RC_TLB)) ||
                      (c3_eff && c3_act.set_no_l1_spec) ||
                      (rs_ok && !rs_hit && (rs_rep != REPLAY_CONFLICT))) ? 1'b1 : f_q.no_l1_spec;
    no_l1_spec_p13 = (rpw_a && (f_q.rcause == 3'(RC_DC)) && fill_hit) ? 1'b0 : no_l1_spec_p3;
  end

  logic [XLEN_BITS-1:39] res_no_rs_hi;
  logic [XLEN_BITS-1:0]  res_with_rs_w;
  logic                  raw_no_rs_w;
  always_comb begin
    logic [XLEN_BITS-1:0] res_no_rs;
    logic                 raw_no_rs;
    rc9       = rc3;
    wt9       = wt3;
    res_no_rs = res_pre;
    raw_no_rs = raw_pre;
    if (rpw_a) begin
      case (f_q.rcause)
        3'(RC_TLB), 3'(RC_DC): begin
          if (f_q.rcause == 3'(RC_DC) && wake_dc) wt9 = '0;
          else if (f_q.rwait != '0) wt9 = f_q.rwait - RWW'(1);
        end
        3'(RC_ADDR), 3'(RC_HOLD), 3'(RC_DATA): begin
          if (ew.rc_set) rc9 = ew.rc;
          if (ew.wt_set) wt9 = ew.wt;
          if (ew.res_set) begin
            res_no_rs = ew.res;
            raw_no_rs = 1'b1;
          end
        end
        default: ;
      endcase
    end
    // Cycle-3 WCB cover (c3_act.set_res) beats rs_raw_we_nodtlb on LS_DCW (matches TM dcache2lsu -> s3_pend order).
    res_no_rs_hi  = wbf_ok ? wbf_raw[XLEN_BITS-1:39] : res_no_rs[XLEN_BITS-1:39];
    res_with_rs_w = wbf_ok ? wbf_raw : ((rs_raw_we_nodtlb && !(c3_eff && c3_act.set_res)) ? rs_raw : res_no_rs);
    raw_no_rs_w   = raw_no_rs;
    raw9          = (wbf_ok || (rs_raw_we_nodtlb && (f_q.pa_v || tl_hit))) ? 1'b1 : raw_no_rs_w;
    // W10C: pure-FF replay eligibility decoupled from combinational mispred (lp_rp gates take with !flush && !mispred)
    rdy9 = is_rdy_q;
  end

  // Store Set confidence feedback: triggered when an MDP-blocked load resolves in L2b or RC_ADDR wake.
  // A1-v2: skip feedback when L2b aborted on C2 DTLB pf/miss/mmio (l2_dec.fb_skip).
  logic l2b_resolved, rc_resolved, rc_sta_resolved;
  always_comb begin
    l2b_resolved    = l2_ok && l2_is_b && !l2_dec.fb_skip && f_q.mdp_blk &&
                      !(l2_dec.act == L2_PARK && l2_dec.cause == RC_ADDR);
    rc_resolved     = rpw_a && (f_q.rcause == 3'(RC_ADDR)) && f_q.mdp_blk && (ew.rdy || ew.rc_set || ew.wbp);
    rc_sta_resolved = rpw_a && (f_q.rcause == 3'(RC_ADDR)) && f_q.mdp_blk && (ew.sta_rdy || ew.rc_set || ew.wbp);
    fb_new_v        = l2b_resolved || rc_sta_resolved;
    fb_new_hit      = l2b_resolved ? !l2_dec.fb_false : (ew.rc_set || ew.wbp);
  end

  // ---- Track B: Parallel pure-FF st_q partition for st_d + direct boolean is_empty_d / is_wb_d / is_rdy_d ----
  // Severs false leaks from u_cam, dcl_req_id (rs_ok), and ret_pfx into is_empty_q / wbp_cls_q / is_rdy_q!
  lp_ld_st_t           st_d;
  logic                is_empty_d, is_wb_d, is_rdy_d, cur_is_fp, cur_is_int;
  logic [WBP_NCLS-1:0] wbp_cls_d;
  assign cur_is_fp  = !f_q.pf && !f_q.ma && (f_q.dest_preg >= PRFW'(FP_TAG_BASE));
  assign cur_is_int = !f_q.pf && !f_q.ma && (f_q.dest_preg != PRFW'(0)) && (f_q.dest_preg < PRFW'(PRF_NUM));
  always_comb begin
    logic dcw_rs_block;
    dcw_rs_block = rs_v && rs_ep_ok && (!rs_hit || !rs_busy);
    unique case (st_q)
      LS_EMPTY: st_d = (!kill && ag_we) ? LS_PIPE : LS_EMPTY;
      LS_PIPE:  st_d = kill_cur ? LS_EMPTY
                     : (rs_ok ? (rs_hit ? (rs_busy ? LS_DCW : LS_WB3) : LS_RPW) : st2_pipe);
      LS_DCW:   st_d = kill_cur ? LS_EMPTY
                     : (rs_ok_l3 ? LS_WB3
                     : (park_b ? LS_RPW
                     : (wbf_ok ? LS_WBP
                     : (c3_act.en ? c3_act.st : LS_DCW))));
      LS_RPW:   st_d = kill_cur ? LS_EMPTY
                     : (c3_rpw_ov ? c3_act.st
                     : (rpw_to_wbp ? LS_WBP : (rpw_to_rdy ? LS_RDY : LS_RPW)));
      LS_RDY:   st_d = kill_cur ? LS_EMPTY : (rp_pick ? LS_PIPE : LS_RDY);
      LS_WBP:   st_d = (kill_cur || wb_go) ? LS_EMPTY : LS_WBP;
      LS_MMW:   st_d = kill_cur ? LS_EMPTY : (mi_pick ? LS_MMR : LS_MMW);
      LS_MMR:   st_d = kill_cur ? LS_EMPTY : (mm_go ? LS_WBP : LS_MMR);
      LS_WB3:   st_d = (kill_cur || wb_go) ? LS_EMPTY
                     : (wbf_ok ? LS_WBP
                     : (c3_act.en ? c3_act.st : LS_WB3));
      default:  st_d = LS_EMPTY;
    endcase

    // 100% u_cam-free, dcl_req_id-free, ret_pfx-free direct boolean is_empty_d!
    is_empty_d = is_empty_q ? (kill || !ag_we)
                            : (kill_cur || ((is_wb_q || (st_q == LS_WB3)) && wb_go));

    // 100% u_cam-free, ret_pfx-free direct boolean is_wb_d (drives wbp_cls_d directly!)
    // Fast Track 3: on LS_WB3, wb_go and c3_act_q/wbf_ok are strictly mutually exclusive (SVA-guarded),
    // decoupling wbp_cls_d / is_wb_q / is_rdy_q completely from wb_go / s3_fail!
    unique case (st_q)
      LS_WBP:  is_wb_d = !kill_cur && !wb_go;
      LS_MMR:  is_wb_d = !kill_cur && mm_go;
      LS_PIPE: is_wb_d = !kill_cur && (USE_PRE_L2B_WBP ? (l2b_wbp || l2a_ma_wbp)
                                                       : (l2_ok && (l2_dec.act == L2_WBP)));
      LS_DCW:  is_wb_d = !kill_cur && !dcw_rs_block &&
                         ((c3_act.en && (c3_act.st == LS_WBP)) ||
                          (wbf_v && wbf_ep_ok && !(c3_act.en && (c3_act.st != LS_DCW))));
      LS_WB3:  is_wb_d = !kill_cur && (wbf_ok || (c3_act.en && (c3_act.st == LS_WBP)));
      LS_RPW:  is_wb_d = !kill_cur && (c3_rpw_ov ? (c3_act.st == LS_WBP) : rpw_to_wbp);
      default: is_wb_d = 1'b0;
    endcase

    // 100% u_cam-free direct boolean is_rdy_d!
    unique case (st_q)
      LS_RDY:  is_rdy_d = !kill_cur && !rp_pick;
      LS_PIPE: is_rdy_d = !kill_cur && (USE_PRE_L2B_WBP ? l2b_rdy : (l2_ok && (l2_dec.act == L2_RDY)));
      LS_DCW:  is_rdy_d = !kill_cur && !dcw_rs_block && c3_act.en && (c3_act.st == LS_RDY);
      LS_WB3:  is_rdy_d = !kill_cur && !wbf_ok && c3_act.en && (c3_act.st == LS_RDY);
      LS_RPW:  is_rdy_d = !kill_cur && (c3_rpw_ov ? (c3_act.st == LS_RDY) : rpw_to_rdy);
      default: is_rdy_d = 1'b0;
    endcase

    // On is_wb_d == 1, ag_we == 0 and tl_pf == 0 and tl_ma == 0 (guarded by SVA below -> 0 impact on DTLB!)
    wbp_cls_d = '0;
    if (is_wb_d) begin
      if (cur_is_fp) begin
        wbp_cls_d[int'(f_q.dest_preg[1:0])] = 1'b1;
      end else if (INT_WB_CAP2 && cur_is_int) begin
        wbp_cls_d[FPRF_WR_BANK_NUM + int'(f_q.dest_preg[1:0])] = 1'b1;
      end else begin
        wbp_cls_d[WBP_NCLS - 1] = 1'b1;
      end
    end
  end
  assign wbp_cls_o = wbp_cls_q;

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      st_q       <= LS_EMPTY;
      is_empty_q <= 1'b1;
      is_wb_q    <= 1'b0;
      is_rdy_q   <= 1'b0;
      wbp_cls_q  <= '0;
    end else begin
      st_q       <= st_d;
      is_empty_q <= is_empty_d;
      is_wb_q    <= is_wb_d;
      is_rdy_q   <= is_rdy_d;
      wbp_cls_q  <= wbp_cls_d;
    end
  end

`ifndef SYNTHESIS
  assert property (@(posedge clk) disable iff (!rst_n)
    (is_empty_q == (st_q == LS_EMPTY)) && (is_wb_q == (st_q == LS_WBP)) && (is_rdy_q == (st_q == LS_RDY)))
    else $error("[lp_ldq_ent] state shadow FF mismatch");
  assert property (@(posedge clk) disable iff (!rst_n)
    (is_empty_d == (st_d == LS_EMPTY)) && (is_wb_d == (st_d == LS_WBP)) && (is_rdy_d == (st_d == LS_RDY)))
    else $error("[lp_ldq_ent] Track B direct boolean next-state mismatch vs st_d=%0d", st_d);
  assert property (@(posedge clk) disable iff (!rst_n)
    !(c3_act.en && (c3_act.st == LS_EMPTY)) &&
    (!ag_we || (st_q == LS_EMPTY)) &&
    (!wb_go || ((st_q == LS_WBP) || (st_q == LS_WB3))) &&
    (!mi_pick || (st_q == LS_MMW)) &&
    (!rp_pick || (st_q == LS_RDY)) &&
    (!(tl_pf || tl_ma) || !f_q.pa_v) &&
    (!PRE_MATCHED_EP || ((!rs_v || (f_q.epoch == rs_ep)) &&
                         (!wbf_v || (f_q.epoch == wbf_ep)) &&
                         (!l2_v || (f_q.epoch == l2_ep)))))
    else $error("[lp_ldq_ent] Track B state-partition / epoch-match invariant violated");
  assert property (@(posedge clk) disable iff (!rst_n)
    (st_d == LS_WBP) |-> (!ag_we && (!tl_pf || f_q.pf) && (!tl_ma || f_q.ma)))
    else $error("[lp_ldq_ent] W10-T2 st_d==LS_WBP collided with ag_we/new tl_pf/new tl_ma");
  if (INT_WB_CAP2) begin : g_wbp_cls_sva9
    assert property (@(posedge clk) disable iff (!rst_n)
      wbp_cls_q == {is_wb_q && !cur_is_fp && !cur_is_int,
                    is_wb_q && cur_is_int && (f_q.dest_preg[1:0] == 2'd3),
                    is_wb_q && cur_is_int && (f_q.dest_preg[1:0] == 2'd2),
                    is_wb_q && cur_is_int && (f_q.dest_preg[1:0] == 2'd1),
                    is_wb_q && cur_is_int && (f_q.dest_preg[1:0] == 2'd0),
                    is_wb_q && cur_is_fp  && (f_q.dest_preg[1:0] == 2'd3),
                    is_wb_q && cur_is_fp  && (f_q.dest_preg[1:0] == 2'd2),
                    is_wb_q && cur_is_fp  && (f_q.dest_preg[1:0] == 2'd1),
                    is_wb_q && cur_is_fp  && (f_q.dest_preg[1:0] == 2'd0)})
      else $error("[lp_ldq_ent] v4a wbp_cls_q=%b mismatch (is_wb=%b fp=%b int=%b bank=%0d)",
                  wbp_cls_q, is_wb_q, cur_is_fp, cur_is_int, f_q.dest_preg[1:0]);
  end else begin : g_wbp_cls_sva5
    assert property (@(posedge clk) disable iff (!rst_n)
      wbp_cls_q == {is_wb_q && !cur_is_fp,
                    is_wb_q && cur_is_fp && (f_q.dest_preg[1:0] == 2'd3),
                    is_wb_q && cur_is_fp && (f_q.dest_preg[1:0] == 2'd2),
                    is_wb_q && cur_is_fp && (f_q.dest_preg[1:0] == 2'd1),
                    is_wb_q && cur_is_fp && (f_q.dest_preg[1:0] == 2'd0)})
      else $error("[lp_ldq_ent] W10-T2 wbp_cls_q=%b mismatch (is_wb=%b fp=%b bank=%0d)",
                  wbp_cls_q, is_wb_q, cur_is_fp, f_q.dest_preg[1:0]);
  end
  assert property (@(posedge clk) disable iff (!rst_n)
    USE_PRE_L2B_WBP |-> (((l2b_wbp && (st_q == LS_PIPE)) == (l2_ok && l2_is_b && (l2_dec.act == L2_WBP))) &&
                         ((l2a_ma_wbp && (st_q == LS_PIPE)) == (l2_ok && !l2_is_b && (l2_dec.act == L2_WBP))) &&
                         ((l2b_rdy && (st_q == LS_PIPE)) == (l2_ok && (l2_dec.act == L2_RDY)))))
    else $error("[lp_ldq_ent] Track B decoupled l2b_wbp/l2a_ma_wbp/l2b_rdy mismatch");
  // W5-1 guards: decoupled rs_raw_we never hits mm_go/rpw_a, never clobbers PF VA, and l2a WBD/WBP always has ma
  assert property (@(posedge clk) disable iff (!rst_n)
    !(rs_raw_we_nodtlb && (mm_go && st_q == LS_MMR)) && !(rs_raw_we_nodtlb && rpw_a))
    else $error("[lp_ldq_ent] rs_raw_we_nodtlb collided with mm_go or rpw_a");
  assert property (@(posedge clk) disable iff (!rst_n)
    (l2_ok && !l2_is_b && (l2_dec.act == L2_WBD || l2_dec.act == L2_WBP)) |-> (f_q.pf || f_q.ma))
    else $error("[lp_ldq_ent] l2a WBD/WBP without f_q.pf/ma");
  assert property (@(posedge clk) disable iff (!rst_n)
    (l2_ok && l2_is_b && !l2_dec.fb_skip && (l2_dec.act == L2_WBP)) |-> (f_q.pa_v && !f_q.pf && !f_q.ma))
    else $error("[lp_ldq_ent] l2b FP-bank WBP defer on invalid/faulting entry");
  assert property (@(posedge clk) disable iff (!rst_n)
    !(rs_ok && rs_hit && rs_busy && f_q.ma))
    else $error("[lp_ldq_ent] rs_ok hit+busy on misaligned entry");
  assert property (@(posedge clk) disable iff (!rst_n)
    (rs_ok && rs_hit && rs_busy && f_q.pf) |-> !rs_raw_we_nodtlb)
    else $error("[lp_ldq_ent] pf_rs clobbered f_q.result st=%0d st2=%0d ep=%0d rs_ep=%0d",
                st_q, st2_pipe, f_q.epoch, rs_ep);
  assert property (@(posedge clk) disable iff (!rst_n)
    !((st_q == LS_WBP || st_q == LS_WB3) && f_q.res_raw && (f_q.pf || f_q.ma)))
    else $error("[lp_ldq_ent] res_raw set on faulting WB entry");
  // W5-1 guard: f_q.result holds raw vaddr[63:39] while !pa_v, so no data write may fire before pa_v/tl_hit
  assert property (@(posedge clk) disable iff (!rst_n)
    !f_q.pa_v |-> (!wbf_ok && !(mm_go && st_q == LS_MMR) &&
                   !(rpw_a && (f_q.rcause == 3'(RC_DATA)) && ew.res_set)))
    else $error("[lp_ldq_ent] f_q.result overwritten !pa_v st=%0d wbf=%0d mm=%0d rpw=%0d rc=%0d",
                st_q, wbf_ok, mm_go, rpw_a, f_q.rcause);
  // A1-v2 invariants: anti-ping-pong zero-livelock + C1/C2 separation
  assert property (@(posedge clk) disable iff (!rst_n)
    !(c3_act.en && c3_act.set_utag_rep && f_q.utag_replayed))
    else $error("[lp_ldq_ent] A1-v2 livelock guard violated: utag_misp on utag_replayed==1!");
  assert property (@(posedge clk) disable iff (!rst_n)
    !(ag_we && (tl_hit || tl_pf || tl_ma)))
    else $error("[lp_ldq_ent] A1-v2 Cycle-1 ag_we collided with Cycle-2 DTLB update!");
  assert property (@(posedge clk) disable iff (!rst_n)
    !(l2_ok && l2_is_b && (l2_dec.act == L2_DCW)))
    else $error("[lp_ldq_ent] l2b emitted unexpected L2_DCW!");
  assert property (@(posedge clk) disable iff (!rst_n)
    !(wbf_v && (f_q.epoch == wbf_ep) && (st_q == LS_PIPE) && l2a_dcw))
    else $error("[lp_ldq_ent] C4 wbf collided with C2 LS_PIPE!");
  assert property (@(posedge clk) disable iff (!rst_n)
    c3_act.en |-> ((st_q == LS_WB3) || (st_q == LS_DCW) || (st_q == LS_RPW)))
    else $error("[lp_ldq_ent] c3_act fired on unexpected state st_q=%0d!", st_q);
  assert property (@(posedge clk) disable iff (!rst_n)
    !((st_q == LS_WB3) && wb_go && (c3_act.en || wbf_ok)))
    else $error("[lp_ldq_ent] WCB_1C LS_WB3 wb_go collided with c3_act_q or wbf_ok");
  // Bundle C F6 / W8-C C3d guards: outside BARE va_hi_nz clamp (tl_pa_ovf), VA is Sv39 canonical & offset matches
  logic [11:0] tl_pa_lo_sva;
  always_comb begin
    tl_pa_lo_sva = '0;
    for (int k = 0; k < NLD; k++) tl_pa_lo_sva = tl_pa_lo_sva | ({12{tl_tgt[k]}} & tl[k].paddr[11:0]);
  end
  assert property (@(posedge clk) disable iff (!rst_n)
    (tl_hit && !tl_pa_ovf) |->
      ((ent_vaddr[XLEN_BITS-1:39] == {25{ent_vaddr[38]}}) && (tl_pa_lo_sva == ent_vaddr[11:0])))
    else $error("[lp_ldq_ent] F6 invariant violated on tl_hit: va=%h pa=%h ovf=%b",
                ent_vaddr, {tl_pa_hi, tl_pa_lo_sva}, tl_pa_ovf);
  assert property (@(posedge clk) disable iff (!rst_n)
    (tl_hit && tl_pa_ovf) |-> (tl_mmio && ({tl_pa_hi, tl_pa_lo_sva} == PA_BITS'(32'h7fff_ffff))))
    else $error("[lp_ldq_ent] pa_ovf=1 without clamped PA: va=%h pa=%h mmio=%b",
                ent_vaddr, {tl_pa_hi, tl_pa_lo_sva}, tl_mmio);
  assert property (@(posedge clk) disable iff (!rst_n)
    $onehot0(tl_tgt))
    else $error("[lp_ldq_ent] tl_tgt not onehot0: %b", tl_tgt);
`endif

  // Track B: Split f_q.result D-pin so late DTLB drives ONLY a single 2:1 mux per slice:
  //   - [63:39] protected by tl_hit only (on tl_pf/tl_ma, !f_q.pa_v holds so res_no_rs_w[63:39] === ent_vaddr[63:39]!)
  //   - [38:0]  folds pure-FF tl_ma before D-pin, gated by tl_pf only (never needs tl_hit!)
  logic [XLEN_BITS-1:39] res_hi_no_tl;
  logic [38:0]           res_lo_no_pf;
  assign res_hi_no_tl = ag_we ? ag_s.vaddr[XLEN_BITS-1:39]
                              : (f_q.pa_v ? res_with_rs_w[XLEN_BITS-1:39] : res_no_rs_hi);
  assign res_lo_no_pf = tl_ma ? {va_hi_q, off_q}
                              : (ag_we ? 39'd0 : res_with_rs_w[38:0]);

  always_ff @(posedge clk) begin
    f_q.epoch <= epoch_nx;
    if (ag_we) begin
      f_q.rob_idx    <= ag_s.rob_idx;
      f_q.rob_flag   <= ag_s.rob_flag;
      f_q.dest_preg  <= ag_s.dest;
      f_q.func3      <= ag_s.func3;
      va_hi_q        <= ag_s.vaddr[38:12];
      off_q          <= ag_s.vaddr[11:0];
      f_q.pa_v       <= 1'b0;
      pa_hi_q        <= '0;
      pa_ovf_q       <= 1'b0;
      f_q.mmio          <= 1'b0;
      f_q.pf            <= 1'b0;
      f_q.ma            <= is_addr_misaligned(ag_s.vaddr[2:0], ag_s.func3[1:0]);
      f_q.lrsc          <= ag_s.lr;
      f_q.snap_idx      <= ag_s.snap_idx;
      f_q.snap_flag     <= ag_s.snap_flag;
      f_q.rcause        <= '0;
      f_q.blk           <= '0;
      f_q.rwait         <= '0;
      f_q.rtype         <= '0;
      f_q.ss_v          <= ag_m.ss_v;
      f_q.ssid          <= ag_m.ssid;
      f_q.mdp_blk       <= 1'b0;
      f_q.rawq_v        <= 1'b0;
      f_q.rawq_idx      <= '0;
      f_q.mdp           <= ag_m.mdp;
      f_q.pc            <= ag_m.pc;
      f_q.no_l1_spec    <= 1'b0;
      f_q.utag_replayed <= 1'b0;
      f_q.res_raw       <= 1'b0;
    end else begin
      f_q.rcause        <= rc9;
      f_q.blk           <= blk3;
      f_q.rwait         <= wt9;
      f_q.rtype         <= rt3;
      f_q.res_raw       <= raw9;
      f_q.no_l1_spec    <= no_l1_spec_p13;
      if (c3_eff && c3_act.set_utag_rep) f_q.utag_replayed <= 1'b1;
      if (sp_we_eff) begin
        f_q.rawq_v  <= sp_unk && tl_ok_e;
        if (sp_unk && tl_ok_e) f_q.rawq_idx <= sp_rawq_slot;
        f_q.mdp_blk <= sp_mdp_blk;
      end else if (l2b_resolved || rc_resolved) begin
        f_q.mdp_blk <= 1'b0;
      end
    end
    if (tl_hit) begin
      f_q.pa_v  <= 1'b1;
      pa_hi_q   <= tl_pa_hi;
      pa_ovf_q  <= tl_pa_ovf;
      f_q.mmio  <= tl_mmio;
    end
    f_q.result[XLEN_BITS-1:39] <= tl_hit ? res_with_rs_w[XLEN_BITS-1:39] : res_hi_no_tl;
    f_q.result[38:0]           <= tl_pf  ? {va_hi_q, off_q}              : res_lo_no_pf;
    if (tl_pf) begin
      f_q.pf      <= 1'b1;
      f_q.res_raw <= 1'b0;
    end
    if (tl_ma) begin
      f_q.ma      <= 1'b1;
      f_q.res_raw <= 1'b0;
    end
  end

endmodule

`default_nettype wire
