// Ref: back-end/Lsu/LsuPipeRequests.cpp (wcb_drain / wcb_enq_from_stq), LsuPipeWriteback.cpp (dcache2lsu_stq)
`default_nettype none

// Post-commit 4x64B VIPT-safe Micro-WCB (Opt-4B):
//   - THRESH = 0 (aggressive drain of oldest ready WCB_VALID entry on DCache store port 0, DRAIN = 1).
//   - ENQ_W = 4 contiguous STQ head stores enqueued/coalesced per cycle (MAX_ALLOC = 1, NO_DUP_LINE = 1).
//   - VIPT 2-bit vcolor isolation: same PA line with different vcolor never merges and stalls enqueue until
//     the older color drains and receives REPLAY_HIT.
//   - Enqueue inspects purely cycle-start registered state (st_q / line_q / vcolor_q / sq / drain_issued),
//     completely decoupled from dcs_valid / dcs_replay / fill_v (cuts dcache_s2_st -> lp_wcb -> lp_ptr).
//   - Atomic STQ retire: accepted ranks assert enq_pop[0..3] so lp_ptr frees them from STQ in the same cycle.
//   - Exports pure-FF state (wcb_valid_q, wcb_line_q, wcb_bmask_q, wcb_data_q) for L2a lookup & L2b forwarding.
module lp_wcb
  import ttg_cfg_pkg::*;
  import lp_pkg::*;
  import memcpu_pkg::REPLAY_HIT, memcpu_pkg::REPLAY_MSHR_HIT, memcpu_pkg::REPLAY_MSHR_FULL, memcpu_pkg::replay_wait;
(
  input  logic                   clk,
  input  logic                   rst_n,
  input  logic [15:0]            eff_asid,
  // STQ committed head window (pure FF)
  input  lp_stq_t                sq [SQ],
  input  logic [SQ-1:0]          win13,
  input  logic [SQW-1:0]         head_q,
  input  logic [SQ-1:0]          head_oh_q,
  // DCache store response, MSHR fill wake & hidden retry busy (NST_DC = 1)
  input  logic [NST_DC-1:0]      retry_busy,
  input  logic [NST_DC-1:0]      dcs_valid,
  input  logic [31:0]            dcs_req_id  [NST_DC],
  input  logic [1:0]             dcs_replay  [NST_DC],
  input  logic                   fill_v,
  input  logic [LINEW-1:0]       fill_line,
  // Atomic STQ retire mask for head_q + 0..WCB_ENQ_W-1 (pure FF decoupled from dcs_replay)
  output logic [WCB_ENQ_W-1:0]   enq_pop,
  // DCache 64B line-write store port (NST_DC = 1)
  output logic [NST_DC-1:0]      req_valid,
  output logic [PA_BITS-1:0]     req_addr    [NST_DC],
  output logic [1:0]             req_vcolor  [NST_DC],
  output logic [DST_DATA_W-1:0]  req_data    [NST_DC],
  output logic [DST_STRB_W-1:0]  req_strb    [NST_DC],
  output logic [SQW-1:0]         req_id      [NST_DC],
  output logic [UTAGW-1:0]       req_utag    [NST_DC],
  output logic [NST_DC-1:0]      req_utag_v,
  // Pure-FF state views for L2a/L2b forwarding, RC_SBUF wakeup, and ROB committed_store_pending
  output logic [NWCB-1:0]        wcb_valid,
  output logic [LINEW-1:0]       wcb_line    [NWCB],
  output logic [DST_STRB_W-1:0]  wcb_bmask   [NWCB],
  output logic [DST_DATA_W-1:0]  wcb_data    [NWCB],
  output logic                   wcb_any_valid,
  output logic [NWCB-1:0]        wcb_drain_hit_mask,
  output lp_wcb_prev_t           wcb_drain_prev
);

  // ------------------------------------------------------------------ registered WCB state
  lp_wcb_st_t             st_q     [NWCB];
  logic [LINEW-1:0]       line_q   [NWCB];
  logic [1:0]             vcolor_q [NWCB];
  logic [UTAGW-1:0]       utag_q   [NWCB];
  logic [NWCB-1:0]        utag_v_q;
  logic [1:0]             rtype_q  [NWCB];
  logic [RWW-1:0]         rwait_q  [NWCB];
  logic [DST_STRB_W-1:0]  bmask_q  [NWCB];
  logic [DST_DATA_W-1:0]  data_q   [NWCB];
  // 4x4 antisymmetric strict age matrix (age_lt_q[a][b] == 1 iff slot a is older than slot b; diagonal = 0)
  logic [NWCB-1:0][NWCB-1:0] age_lt_q;

  logic [NWCB-1:0] is_inv, is_val, is_inf;
  always_comb begin
    for (int k = 0; k < NWCB; k++) begin
      is_inv[k]    = (st_q[k] == WCB_INVALID);
      is_val[k]    = (st_q[k] == WCB_VALID);
      is_inf[k]    = (st_q[k] == WCB_INFLIGHT);
      wcb_valid[k] = !is_inv[k];
    end
  end
  assign wcb_line      = line_q;
  assign wcb_bmask     = bmask_q;
  assign wcb_data      = data_q;
  assign wcb_any_valid = |wcb_valid;

  // ------------------------------------------------------------------ 1. MSHR fill wake + DCache store response
  logic [NWCB-1:0] full_cand, full_ok, hit_wake, full_wake;
  logic [NWCB-1:0] rsp_hit, rsp_rep;
  logic [1:0]      rsp_rep_code [NWCB];
  /* verilator lint_off UNUSEDSIGNAL */
  logic            unused_full_any;
  /* verilator lint_on UNUSEDSIGNAL */

  always_comb begin
    for (int k = 0; k < NWCB; k++) begin
      logic fl_elig;
      fl_elig      = is_val[k] && (rwait_q[k] != '0);
      full_cand[k] = fl_elig && (rtype_q[k] == REPLAY_MSHR_FULL);
      hit_wake[k]  = fill_v && fl_elig && (rtype_q[k] == REPLAY_MSHR_HIT) && (line_q[k] == fill_line);
    end
  end
  // NST_DC = 1 -> wake at most 1 lowest-index MSHR_FULL waiter per fill
  ttg_first_set #(.N(NWCB)) u_full_wake (.req(full_cand), .onehot(full_ok), .any(unused_full_any));
  assign full_wake = {NWCB{fill_v}} & full_ok;

  always_comb begin
    rsp_hit = '0;
    rsp_rep = '0;
    for (int k = 0; k < NWCB; k++) rsp_rep_code[k] = '0;
    for (int p = 0; p < NST_DC; p++) begin
      for (int k = 0; k < NWCB; k++) begin
        if (dcs_valid[p] && is_inf[k] && (dcs_req_id[p] == 32'(k))) begin
          if (dcs_replay[p] == REPLAY_HIT) begin
            rsp_hit[k] = 1'b1;
          end else begin
            rsp_rep[k]      = 1'b1;
            rsp_rep_code[k] = dcs_replay[p];
          end
        end
      end
    end
  end
  assign wcb_drain_hit_mask = rsp_hit;

  // ------------------------------------------------------------------ 2. Drain: oldest ready WCB_VALID (THRESH=0)
  logic [NWCB-1:0] rdy, drain_oh, drain_issued;
  logic [WCBW-1:0] drain_idx;
  always_comb begin
    for (int k = 0; k < NWCB; k++) begin
      rdy[k] = is_val[k] && (rwait_q[k][RWW-1:1] == '0);
    end
    for (int k = 0; k < NWCB; k++) begin
      logic older_rdy;
      older_rdy = 1'b0;
      for (int m = 0; m < NWCB; m++) begin
        if ((m != k) && rdy[m] && age_lt_q[m][k]) older_rdy = 1'b1;
      end
      drain_oh[k] = rdy[k] && !older_rdy;
    end
    drain_issued = retry_busy[0] ? '0 : drain_oh;
  end
  ttg_onehot_to_idx #(.N(NWCB), .IDXW(WCBW)) u_dr_idx (.onehot(drain_oh), .idx(drain_idx));

  logic [LINEW-1:0]      dr_line;
  logic [1:0]            dr_vcolor;
  logic [UTAGW-1:0]      dr_utag;
  logic                  dr_utag_v;
  logic [DST_DATA_W-1:0] dr_data;
  logic [DST_STRB_W-1:0] dr_bmask;
  ttg_onehot_mux #(.N(NWCB), .W(LINEW))      u_dr_ln (.sel(drain_oh), .data(line_q),   .out(dr_line));
  ttg_onehot_mux #(.N(NWCB), .W(2))          u_dr_vc (.sel(drain_oh), .data(vcolor_q), .out(dr_vcolor));
  ttg_onehot_mux #(.N(NWCB), .W(UTAGW))      u_dr_ut (.sel(drain_oh), .data(utag_q),   .out(dr_utag));
  assign dr_utag_v = |(drain_oh & utag_v_q);
  ttg_onehot_mux #(.N(NWCB), .W(DST_DATA_W)) u_dr_da (.sel(drain_oh), .data(data_q),   .out(dr_data));
  ttg_onehot_mux #(.N(NWCB), .W(DST_STRB_W)) u_dr_bm (.sel(drain_oh), .data(bmask_q),  .out(dr_bmask));

  always_comb begin
    for (int p = 0; p < NST_DC; p++) begin
      req_valid[p]  = 1'b0;
      req_addr[p]   = '0;
      req_vcolor[p] = '0;
      req_data[p]   = '0;
      req_strb[p]   = '0;
      req_id[p]     = '0;
      req_utag[p]   = '0;
      req_utag_v[p] = 1'b0;
    end
    req_valid[0]  = !retry_busy[0] && (|drain_oh);
    req_addr[0]   = {dr_line, 6'd0};
    req_vcolor[0] = dr_vcolor;
    req_data[0]   = dr_data;
    req_strb[0]   = dr_bmask;
    req_id[0]     = SQW'(drain_idx);
    req_utag[0]   = dr_utag;
    req_utag_v[0] = dr_utag_v;
  end

  // ------------------------------------------------------------------ 3. Pure-FF Enqueue from STQ head (ENQ_W = 4)
  // W8-C: 4 consecutive STQ head entries always occupy 4 distinct mod-4 banks (1 entry per 16-entry bank).
  // Factoring head_oh_q into 4x16-bit bank_oh[b] cuts head_oh_q fanout 144->4, shrinks 4x64:1->4x16:1 tag/ctrl
  // muxes (-2 tree levels, -75% area), and runs 30b PA line + 2b vcolor compares in bank domain before a 4:1
  // 1-bit rotate by pure-FF head_q[1:0]. Wide data path stays separate on head_q.
  localparam int BK_N = SQ / WCB_ENQ_W;  // 16 entries per mod-4 bank

  logic [WCB_ENQ_W-1:0]  bk_in_win, bk_done, bk_mmio, bk_lrsc;
  logic [LINEW-1:0]      bk_line   [WCB_ENQ_W];
  logic [1:0]            bk_vcolor [WCB_ENQ_W];
  logic [24:0]           bk_va_hi  [WCB_ENQ_W];
  logic [WCB_ENQ_W-1:0]  rk_in_win, rk_done, rk_mmio, rk_lrsc;
  logic [5:0]            rk_off    [WCB_ENQ_W];
  logic [1:0]            rk_f3     [WCB_ENQ_W];
  logic [XLEN_BITS-1:0]  rk_data   [WCB_ENQ_W];
  logic [DST_STRB_W-1:0] rk_smask  [WCB_ENQ_W];
  logic [XLEN_BITS-1:0]  rk_rot_d  [WCB_ENQ_W];  // 8-byte rotated dword (replicated across all 8 dwords!)

  for (genvar b = 0; b < WCB_ENQ_W; b++) begin : g_bk_ctrl
    logic [BK_N-1:0]  bank_oh;
    logic [BK_N-1:0]  bk_win_v, bk_done_v, bk_mmio_v, bk_lrsc_v;
    logic [LINEW-1:0] bk_line_v [BK_N];
    logic [1:0]       bk_vc_v   [BK_N];
    logic [24:0]      bk_va_v   [BK_N];
    for (genvar g = 0; g < BK_N; g++) begin : g_ent
      localparam int S = WCB_ENQ_W * g + b;
      assign bank_oh[g]   = head_oh_q[S]                   | head_oh_q[(S - 1) & (SQ - 1)] |
                            head_oh_q[(S - 2) & (SQ - 1)]  | head_oh_q[(S - 3) & (SQ - 1)];
      assign bk_win_v[g]  = win13[S];
      assign bk_done_v[g] = sq[S].done;
      assign bk_mmio_v[g] = sq[S].mmio;
      assign bk_lrsc_v[g] = sq[S].lrsc;
      assign bk_line_v[g] = sq[S].paddr[PA_BITS-1:6];
      assign bk_vc_v[g]   = sq[S].vaddr[13:12];
      assign bk_va_v[g]   = sq[S].vaddr[38:14];
    end
    assign bk_in_win[b] = |(bank_oh & bk_win_v);
    assign bk_done[b]   = |(bank_oh & bk_done_v);
    assign bk_mmio[b]   = |(bank_oh & bk_mmio_v);
    assign bk_lrsc[b]   = |(bank_oh & bk_lrsc_v);
    ttg_onehot_mux #(.N(BK_N), .W(LINEW)) u_bk_ln (.sel(bank_oh), .data(bk_line_v), .out(bk_line[b]));
    ttg_onehot_mux #(.N(BK_N), .W(2))     u_bk_vc (.sel(bank_oh), .data(bk_vc_v),   .out(bk_vcolor[b]));
    ttg_onehot_mux #(.N(BK_N), .W(25))    u_bk_va (.sel(bank_oh), .data(bk_va_v),   .out(bk_va_hi[b]));
  end

  always_comb begin
    for (int r = 0; r < WCB_ENQ_W; r++) begin
      logic [SQW-1:0] j;
      logic [7:0]     wmask8;
      j          = head_q + SQW'(r);
      rk_off[r]  = sq[j].paddr[5:0];
      rk_f3[r]   = sq[j].func3[1:0];
      rk_data[r] = sq[j].data;
      case (rk_f3[r])
        2'b00:   wmask8 = 8'h01;
        2'b01:   wmask8 = 8'h03;
        2'b10:   wmask8 = 8'h0F;
        default: wmask8 = 8'hFF;
      endcase
      rk_smask[r] = DST_STRB_W'(wmask8) << rk_off[r];
      // Algebraic identity: for any byte bi in [off, off+width) with width<=8, (bi - off) == 3'(bi[2:0] - off[2:0]).
      for (int b = 0; b < 8; b++) begin
        logic [2:0] src_b;
        src_b = 3'(b) - rk_off[r][2:0];
        rk_rot_d[r][8*b +: 8] = rk_data[r][{src_b, 3'b000} +: 8];
      end
    end
  end

  // Lowest free WCB slot from pure cycle-start is_inv
  logic [NWCB-1:0] free_oh;
  logic            free_any;
  ttg_first_set #(.N(NWCB)) u_free_slot (.req(is_inv), .onehot(free_oh), .any(free_any));

  // Precompute all 4x4 line/vcolor matches against pcur WCB and 6 unordered bank-pair matches in bank domain,
  // then 4:1 rotate only 1-bit/4-bit flags to rank order by pure-FF head_q[1:0].
  logic [NWCB-1:0]      bk_hit_pcur_oh [WCB_ENQ_W];
  logic [WCB_ENQ_W-1:0] bk_hit_pcur_any, bk_hit_pcur_merge;
  logic [WCB_ENQ_W-1:0] bk_pair_ln_eq  [WCB_ENQ_W];
  logic [WCB_ENQ_W-1:0] bk_pair_vc_eq  [WCB_ENQ_W];
  logic [NWCB-1:0]      hit_pcur_oh    [WCB_ENQ_W];
  logic [WCB_ENQ_W-1:0] hit_pcur_any, hit_pcur_merge;
  logic [WCB_ENQ_W-1:0] pair_line_eq   [WCB_ENQ_W];
  logic [WCB_ENQ_W-1:0] pair_vc_eq     [WCB_ENQ_W];

  always_comb begin
    for (int b = 0; b < WCB_ENQ_W; b++) begin
      logic [NWCB-1:0] can_m;
      for (int k = 0; k < NWCB; k++) begin
        bk_hit_pcur_oh[b][k] = !is_inv[k] && (line_q[k] == bk_line[b]);
        can_m[k]             = bk_hit_pcur_oh[b][k] && is_val[k] && !drain_issued[k] &&
                               (vcolor_q[k] == bk_vcolor[b]) && !bk_lrsc[b];
      end
      bk_hit_pcur_any[b]   = |bk_hit_pcur_oh[b];
      bk_hit_pcur_merge[b] = |can_m;
      bk_pair_ln_eq[b][b]  = 1'b1;
      bk_pair_vc_eq[b][b]  = 1'b1;
    end
    for (int x = 0; x < WCB_ENQ_W; x++) begin
      for (int y = x + 1; y < WCB_ENQ_W; y++) begin
        logic leq, veq;
        leq = (bk_line[x]   == bk_line[y]);
        veq = (bk_vcolor[x] == bk_vcolor[y]);
        bk_pair_ln_eq[x][y] = leq;
        bk_pair_ln_eq[y][x] = leq;
        bk_pair_vc_eq[x][y] = veq;
        bk_pair_vc_eq[y][x] = veq;
      end
    end
    for (int r = 0; r < WCB_ENQ_W; r++) begin
      logic [1:0] br;
      br                = head_q[1:0] + 2'(r);
      rk_in_win[r]      = bk_in_win[br];
      rk_done[r]        = bk_done[br];
      rk_mmio[r]        = bk_mmio[br];
      rk_lrsc[r]        = bk_lrsc[br];
      hit_pcur_oh[r]    = bk_hit_pcur_oh[br];
      hit_pcur_any[r]   = bk_hit_pcur_any[br];
      hit_pcur_merge[r] = bk_hit_pcur_merge[br];
      pair_line_eq[r]   = '0;
      pair_vc_eq[r]     = '0;
      for (int a = 0; a < r; a++) begin
        logic [1:0] ba;
        ba                = head_q[1:0] + 2'(a);
        pair_line_eq[r][a] = bk_pair_ln_eq[ba][br];
        pair_vc_eq[r][a]   = bk_pair_vc_eq[ba][br];
      end
    end
  end

  // Parallel 2-level SOP prefix for 4-rank enqueue plan (MAX_ALLOC = 1, NO_DUP_LINE = 1; cuts serial stopped/alloc_v!)
  logic [NWCB-1:0]      enq_tgt_oh [WCB_ENQ_W];
  /* verilator lint_off UNUSEDSIGNAL */  // enq_alloc_rk is read by lp_wcb_formal & ifndef SYNTHESIS SVA
  logic [WCB_ENQ_W-1:0] enq_alloc_rk;
  /* verilator lint_on UNUSEDSIGNAL */
  logic [WCB_ENQ_W-1:0] enq_alloc_bk;
  logic                 alloc_any;
  logic [LINEW-1:0]     alloc_line_val;
  logic [1:0]           alloc_vc_val;
  logic [24:0]          alloc_va_hi;
  logic [UTAGW-1:0]     alloc_utag_val;

  always_comb begin
    logic [WCB_ENQ_W-1:0] alloc_rk_oh;
    enq_pop     = '0;
    alloc_rk_oh = '0;
    for (int r = 0; r < WCB_ENQ_W; r++) enq_tgt_oh[r] = '0;

    if (WCB_ENQ_W == 4) begin
      logic [3:0] rk_is_done, rk_is_pcur, rk_is_miss, ok_loc, fmiss;
      logic [3:0] can_mrg [4];
      logic [3:0] post_ok [4];
      logic [3:0] reach_noal, reach_any, merge_al;
      logic [3:0] reach_al [4];

      for (int r = 0; r < 4; r++) begin
        rk_is_done[r] = rk_in_win[r] && rk_done[r];
        rk_is_pcur[r] = rk_in_win[r] && !rk_done[r] && !rk_mmio[r] && hit_pcur_any[r] && hit_pcur_merge[r];
        rk_is_miss[r] = rk_in_win[r] && !rk_done[r] && !rk_mmio[r] && !hit_pcur_any[r];
        ok_loc[r]     = rk_is_done[r] || rk_is_pcur[r];
        can_mrg[r]    = '0;
        post_ok[r]    = '0;
        reach_al[r]   = '0;
      end
      for (int r = 0; r < 4; r++) begin
        for (int a = 0; a < r; a++) begin
          can_mrg[r][a] = pair_line_eq[r][a] && pair_vc_eq[r][a] && !rk_lrsc[r];
          post_ok[a][r] = ok_loc[r] || (rk_is_miss[r] && can_mrg[r][a]);
        end
      end

      fmiss[0] = rk_is_miss[0];
      fmiss[1] = ok_loc[0] && rk_is_miss[1];
      fmiss[2] = ok_loc[0] && ok_loc[1] && rk_is_miss[2];
      fmiss[3] = ok_loc[0] && ok_loc[1] && ok_loc[2] && rk_is_miss[3];
      alloc_rk_oh = {4{free_any}} & fmiss;

      reach_noal[0] = 1'b1;
      reach_noal[1] = ok_loc[0];
      reach_noal[2] = ok_loc[0] && ok_loc[1];
      reach_noal[3] = ok_loc[0] && ok_loc[1] && ok_loc[2];

      reach_al[0][1] = alloc_rk_oh[0];
      reach_al[0][2] = alloc_rk_oh[0] && post_ok[0][1];
      reach_al[1][2] = alloc_rk_oh[1];
      reach_al[0][3] = alloc_rk_oh[0] && post_ok[0][1] && post_ok[0][2];
      reach_al[1][3] = alloc_rk_oh[1] && post_ok[1][2];
      reach_al[2][3] = alloc_rk_oh[2];

      for (int r = 0; r < 4; r++) begin
        logic r_al_any, m_al_r, p_hit_r, f_hit_r;
        r_al_any = 1'b0;
        m_al_r   = 1'b0;
        for (int a = 0; a < r; a++) begin
          r_al_any = r_al_any | reach_al[a][r];
          m_al_r   = m_al_r   | (reach_al[a][r] && can_mrg[r][a]);
        end
        reach_any[r]  = reach_noal[r] || r_al_any;
        merge_al[r]   = rk_is_miss[r] && m_al_r;
        p_hit_r       = reach_any[r] && rk_is_pcur[r];
        f_hit_r       = alloc_rk_oh[r] || merge_al[r];
        enq_pop[r]    = p_hit_r || f_hit_r;
        enq_tgt_oh[r] = p_hit_r ? hit_pcur_oh[r] : (f_hit_r ? free_oh : '0);
      end
    end else begin
      logic stopped, alloc_v;
      stopped = 1'b0;
      alloc_v = 1'b0;
      for (int r = 0; r < WCB_ENQ_W; r++) begin
        if (!stopped) begin
          if (!rk_in_win[r]) begin
            stopped = 1'b1;
          end else if (rk_done[r]) begin
          end else if (rk_mmio[r]) begin
            stopped = 1'b1;
          end else if (hit_pcur_any[r]) begin
            if (hit_pcur_merge[r]) begin
              enq_pop[r]    = 1'b1;
              enq_tgt_oh[r] = hit_pcur_oh[r];
            end else begin
              stopped = 1'b1;
            end
          end else if (alloc_v && (|(alloc_rk_oh & pair_line_eq[r]))) begin
            if ((|(alloc_rk_oh & pair_vc_eq[r])) && !rk_lrsc[r]) begin
              enq_pop[r]    = 1'b1;
              enq_tgt_oh[r] = free_oh;
            end else begin
              stopped = 1'b1;
            end
          end else if (!alloc_v && free_any) begin
            alloc_v        = 1'b1;
            alloc_rk_oh[r] = 1'b1;
            enq_pop[r]     = 1'b1;
            enq_tgt_oh[r]  = free_oh;
          end else begin
            stopped = 1'b1;
          end
        end
      end
    end
    alloc_any    = |alloc_rk_oh;
    enq_alloc_rk = alloc_rk_oh;
    for (int b = 0; b < WCB_ENQ_W; b++) begin
      enq_alloc_bk[b] = alloc_rk_oh[2'(b) - head_q[1:0]];
    end
  end

  ttg_onehot_mux #(.N(WCB_ENQ_W), .W(LINEW)) u_al_ln (.sel(enq_alloc_bk), .data(bk_line),   .out(alloc_line_val));
  ttg_onehot_mux #(.N(WCB_ENQ_W), .W(2))     u_al_vc (.sel(enq_alloc_bk), .data(bk_vcolor), .out(alloc_vc_val));
  ttg_onehot_mux #(.N(WCB_ENQ_W), .W(25))    u_al_va (.sel(enq_alloc_bk), .data(bk_va_hi),  .out(alloc_va_hi));
  assign alloc_utag_val = lp_utag_hash10(alloc_va_hi, eff_asid);

  // ------------------------------------------------------------------ 4. Next-state computation per WCB slot
  lp_wcb_st_t                st_d     [NWCB];
  logic [LINEW-1:0]          line_d   [NWCB];
  logic [1:0]                vcolor_d [NWCB];
  logic [UTAGW-1:0]          utag_d   [NWCB];
  logic [NWCB-1:0]           utag_v_d;
  logic [1:0]                rtype_d  [NWCB];
  logic [RWW-1:0]            rwait_d  [NWCB];
  logic [DST_STRB_W-1:0]     bmask_d  [NWCB];
  logic [DST_DATA_W-1:0]     data_d   [NWCB];
  logic [NWCB-1:0][NWCB-1:0] age_lt_d;

  always_comb begin
    age_lt_d = age_lt_q;
    for (int k = 0; k < NWCB; k++) begin
      logic                 slot_alloc, slot_mrg;
      logic [RWW-1:0]       rw_after_fill, rw_dec;
      logic [DST_STRB_W-1:0] bm_next;
      logic [DST_DATA_W-1:0] da_next;

      slot_alloc = alloc_any && free_oh[k];
      slot_mrg   = 1'b0;
      for (int r = 0; r < WCB_ENQ_W; r++) slot_mrg = slot_mrg | enq_tgt_oh[r][k];

      rw_after_fill = (hit_wake[k] || full_wake[k]) ? RWW'(0) : rwait_q[k];
      rw_dec        = (rw_after_fill != '0) ? (rw_after_fill - RWW'(1)) : RWW'(0);

      // Default hold
      st_d[k]     = st_q[k];
      line_d[k]   = line_q[k];
      vcolor_d[k] = vcolor_q[k];
      utag_d[k]   = utag_q[k];
      utag_v_d[k] = utag_v_q[k];
      rtype_d[k]  = rtype_q[k];
      rwait_d[k]  = rwait_q[k];

      if (slot_alloc) begin
        st_d[k]     = WCB_VALID;
        line_d[k]   = alloc_line_val;
        vcolor_d[k] = alloc_vc_val;
        utag_d[k]   = alloc_utag_val;
        utag_v_d[k] = 1'b1;
        rtype_d[k]  = REPLAY_HIT;
        rwait_d[k]  = RWW'(0);
      end else if (is_inf[k]) begin
        if (rsp_hit[k]) begin
          st_d[k]    = WCB_INVALID;
          rtype_d[k] = REPLAY_HIT;
          rwait_d[k] = RWW'(0);
        end else if (rsp_rep[k]) begin
          st_d[k]    = WCB_VALID;
          rtype_d[k] = rsp_rep_code[k];
          rwait_d[k] = replay_wait(rsp_rep_code[k]);
        end
      end else if (is_val[k]) begin
        rwait_d[k] = rw_dec;
        if (drain_issued[k]) st_d[k] = WCB_INFLIGHT;
      end

      // Byte mask & 512b data merge (younger rank r overwrites older rank; alloc clears base bmask)
      // Note: freeing on rsp_hit does NOT overwrite data_q[k], guaranteeing L2b WCB forwarding safety!
      bm_next = slot_alloc ? '0 : bmask_q[k];
      da_next = data_q[k];
      if (slot_mrg) begin
        for (int r = 0; r < WCB_ENQ_W; r++) begin
          if (enq_tgt_oh[r][k]) begin
            bm_next = bm_next | rk_smask[r];
            for (int bi = 0; bi < DST_STRB_W; bi++) begin
              if (rk_smask[r][bi]) da_next[8*bi +: 8] = rk_rot_d[r][8*(bi & 7) +: 8];
            end
          end
        end
      end
      bmask_d[k] = bm_next;
      data_d[k]  = da_next;

      // Update antisymmetric age matrix on allocation (new slot is youngest)
      if (slot_alloc) begin
        for (int m = 0; m < NWCB; m++) begin
          if (m != k) begin
            age_lt_d[m][k] = 1'b1;
            age_lt_d[k][m] = 1'b0;
          end
        end
      end
    end
  end

  // A1-v2: 1-entry shadow of WCB slot drained on rsp_hit (guards C3 WCB lookup vs C2 drain race)
  lp_wcb_prev_t drain_prev_q, drain_prev_d;
  always_comb begin
    drain_prev_d = '0;
    for (int k = 0; k < NWCB; k++) begin
      if (rsp_hit[k]) begin
        drain_prev_d.v     = 1'b1;
        drain_prev_d.line  = line_q[k];
        drain_prev_d.bmask = bmask_q[k];
      end
    end
  end
  assign wcb_drain_prev = drain_prev_q;

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      for (int k = 0; k < NWCB; k++) begin
        st_q[k]     <= WCB_INVALID;
        line_q[k]   <= '0;
        vcolor_q[k] <= '0;
        utag_q[k]   <= '0;
        utag_v_q[k] <= 1'b0;
        rtype_q[k]  <= '0;
        rwait_q[k]  <= '0;
        bmask_q[k]  <= '0;
      end
      age_lt_q     <= '0;
      drain_prev_q <= '0;
    end else begin
      for (int k = 0; k < NWCB; k++) begin
        st_q[k]     <= st_d[k];
        line_q[k]   <= line_d[k];
        vcolor_q[k] <= vcolor_d[k];
        utag_q[k]   <= utag_d[k];
        utag_v_q[k] <= utag_v_d[k];
        rtype_q[k]  <= rtype_d[k];
        rwait_q[k]  <= rwait_d[k];
        bmask_q[k]  <= bmask_d[k];
      end
      age_lt_q     <= age_lt_d;
      drain_prev_q <= drain_prev_d;
    end
  end

  // Data payload (no reset: bytes are only read where bmask_q[k][bi] == 1)
  always_ff @(posedge clk) begin
    for (int k = 0; k < NWCB; k++) data_q[k] <= data_d[k];
  end

`ifndef SYNTHESIS
  // NO_DUP_LINE invariant: no two valid WCB entries ever hold the same 64B PA line
  always_ff @(posedge clk) begin
    if (rst_n) begin
      for (int i = 0; i < NWCB; i++) begin
        for (int j = i + 1; j < NWCB; j++) begin
          if (wcb_valid[i] && wcb_valid[j] && (line_q[i] == line_q[j]))
            $error("[lp_wcb] duplicate PA line %0h in slots %0d and %0d", line_q[i], i, j);
        end
      end
    end
  end
  assert property (@(posedge clk) disable iff (!rst_n) $onehot0(drain_oh));
  assert property (@(posedge clk) disable iff (!rst_n) $onehot0(enq_alloc_bk));
  for (genvar r = 0; r < WCB_ENQ_W; r++) begin : g_sva_hit
    assert property (@(posedge clk) disable iff (!rst_n) $onehot0(hit_pcur_oh[r]));
  end
`endif

endmodule

`default_nettype wire
