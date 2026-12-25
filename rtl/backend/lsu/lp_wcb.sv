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
  // Pure-FF state views for L2a/L2b forwarding, RC_SBUF wakeup, and ROB committed_store_pending
  output logic [NWCB-1:0]        wcb_valid,
  output logic [LINEW-1:0]       wcb_line    [NWCB],
  output logic [DST_STRB_W-1:0]  wcb_bmask   [NWCB],
  output logic [DST_DATA_W-1:0]  wcb_data    [NWCB],
  output logic                   wcb_any_valid,
  output logic [NWCB-1:0]        wcb_drain_hit_mask
);

  // ------------------------------------------------------------------ registered WCB state
  lp_wcb_st_t             st_q     [NWCB];
  logic [LINEW-1:0]       line_q   [NWCB];
  logic [1:0]             vcolor_q [NWCB];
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
  logic [DST_DATA_W-1:0] dr_data;
  logic [DST_STRB_W-1:0] dr_bmask;
  ttg_onehot_mux #(.N(NWCB), .W(LINEW))      u_dr_ln (.sel(drain_oh), .data(line_q),   .out(dr_line));
  ttg_onehot_mux #(.N(NWCB), .W(2))          u_dr_vc (.sel(drain_oh), .data(vcolor_q), .out(dr_vcolor));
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
    end
    req_valid[0]  = !retry_busy[0] && (|drain_oh);
    req_addr[0]   = {dr_line, 6'd0};
    req_vcolor[0] = dr_vcolor;
    req_data[0]   = dr_data;
    req_strb[0]   = dr_bmask;
    req_id[0]     = SQW'(drain_idx);
  end

  // ------------------------------------------------------------------ 3. Pure-FF Enqueue from STQ head (ENQ_W = 4)
  // W7-B2: use pre-registered head_oh_q (wire-rotated per rank r=0..3) for control/tag extraction (eliminates
  // 6->64 decode + BUFV8/CLKBUFV5 tree on head_q -> enq_pop); keep wide data path separate on head_q so it does
  // not load head_oh_q.
  logic [WCB_ENQ_W-1:0]  rk_in_win, rk_done, rk_mmio, rk_lrsc;
  logic [LINEW-1:0]      rk_line   [WCB_ENQ_W];
  logic [1:0]            rk_vcolor [WCB_ENQ_W];
  logic [5:0]            rk_off    [WCB_ENQ_W];
  logic [1:0]            rk_f3     [WCB_ENQ_W];
  logic [XLEN_BITS-1:0]  rk_data   [WCB_ENQ_W];
  logic [DST_STRB_W-1:0] rk_smask  [WCB_ENQ_W];
  logic [XLEN_BITS-1:0]  rk_rot_d  [WCB_ENQ_W];  // 8-byte rotated dword (replicated across all 8 dwords!)

  logic [SQ-1:0]         sq_done_v, sq_mmio_v, sq_lrsc_v;
  logic [LINEW-1:0]      sq_line_v   [SQ];
  logic [1:0]            sq_vcolor_v [SQ];
  always_comb begin
    for (int j = 0; j < SQ; j++) begin
      sq_done_v[j]   = sq[j].done;
      sq_mmio_v[j]   = sq[j].mmio;
      sq_lrsc_v[j]   = sq[j].lrsc;
      sq_line_v[j]   = sq[j].paddr[PA_BITS-1:6];
      sq_vcolor_v[j] = sq[j].vaddr[13:12];
    end
  end

  for (genvar r = 0; r < WCB_ENQ_W; r++) begin : g_rk_ctrl
    logic [SQ-1:0] sel_oh;
    for (genvar j = 0; j < SQ; j++) begin : g_rot
      assign sel_oh[j] = head_oh_q[(j - r) & (SQ - 1)];
    end
    assign rk_in_win[r] = |(sel_oh & win13);
    assign rk_done[r]   = |(sel_oh & sq_done_v);
    assign rk_mmio[r]   = |(sel_oh & sq_mmio_v);
    assign rk_lrsc[r]   = |(sel_oh & sq_lrsc_v);
    ttg_onehot_mux #(.N(SQ), .W(LINEW)) u_rk_ln (.sel(sel_oh), .data(sq_line_v),   .out(rk_line[r]));
    ttg_onehot_mux #(.N(SQ), .W(2))     u_rk_vc (.sel(sel_oh), .data(sq_vcolor_v), .out(rk_vcolor[r]));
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

  // Precompute all 4x4 line/vcolor matches against pcur WCB and 6 pairwise rank matches in parallel
  logic [NWCB-1:0]      hit_pcur_oh [WCB_ENQ_W];
  logic [WCB_ENQ_W-1:0] hit_pcur_any, hit_pcur_merge;
  logic [WCB_ENQ_W-1:0] pair_line_eq [WCB_ENQ_W];
  logic [WCB_ENQ_W-1:0] pair_vc_eq   [WCB_ENQ_W];

  always_comb begin
    for (int r = 0; r < WCB_ENQ_W; r++) begin
      logic [NWCB-1:0] can_m;
      for (int k = 0; k < NWCB; k++) begin
        hit_pcur_oh[r][k] = !is_inv[k] && (line_q[k] == rk_line[r]);
        can_m[k]          = hit_pcur_oh[r][k] && is_val[k] && !drain_issued[k] &&
                            (vcolor_q[k] == rk_vcolor[r]) && !rk_lrsc[r];
      end
      hit_pcur_any[r]   = |hit_pcur_oh[r];
      hit_pcur_merge[r] = |can_m;
      pair_line_eq[r]   = '0;
      pair_vc_eq[r]     = '0;
      for (int a = 0; a < r; a++) begin
        pair_line_eq[r][a] = (rk_line[a] == rk_line[r]);
        pair_vc_eq[r][a]   = (rk_vcolor[a] == rk_vcolor[r]);
      end
    end
  end

  // 4-rank sequential control plan (MAX_ALLOC = 1, NO_DUP_LINE = 1, pure control bits only)
  logic [NWCB-1:0]      enq_tgt_oh [WCB_ENQ_W];
  logic [WCB_ENQ_W-1:0] enq_alloc_rk;
  logic                 alloc_any;
  logic [LINEW-1:0]     alloc_line_val;
  logic [1:0]           alloc_vc_val;

  always_comb begin
    logic stopped;
    logic alloc_v;
    logic [WCB_ENQ_W-1:0] alloc_rk_oh;
    stopped     = 1'b0;
    alloc_v     = 1'b0;
    alloc_rk_oh = '0;
    enq_pop     = '0;
    for (int r = 0; r < WCB_ENQ_W; r++) enq_tgt_oh[r] = '0;

    for (int r = 0; r < WCB_ENQ_W; r++) begin
      if (!stopped) begin
        if (!rk_in_win[r]) begin
          stopped = 1'b1;
        end else if (rk_done[r]) begin
          // Suppressed / failed SC / completed MMIO: retires directly from STQ without entering WCB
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
    alloc_any    = alloc_v;
    enq_alloc_rk = alloc_rk_oh;
  end

  ttg_onehot_mux #(.N(WCB_ENQ_W), .W(LINEW)) u_al_ln (.sel(enq_alloc_rk), .data(rk_line),   .out(alloc_line_val));
  ttg_onehot_mux #(.N(WCB_ENQ_W), .W(2))     u_al_vc (.sel(enq_alloc_rk), .data(rk_vcolor), .out(alloc_vc_val));

  // ------------------------------------------------------------------ 4. Next-state computation per WCB slot
  lp_wcb_st_t                st_d     [NWCB];
  logic [LINEW-1:0]          line_d   [NWCB];
  logic [1:0]                vcolor_d [NWCB];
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
      rtype_d[k]  = rtype_q[k];
      rwait_d[k]  = rwait_q[k];

      if (slot_alloc) begin
        st_d[k]     = WCB_VALID;
        line_d[k]   = alloc_line_val;
        vcolor_d[k] = alloc_vc_val;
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

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      for (int k = 0; k < NWCB; k++) begin
        st_q[k]     <= WCB_INVALID;
        line_q[k]   <= '0;
        vcolor_q[k] <= '0;
        rtype_q[k]  <= '0;
        rwait_q[k]  <= '0;
        bmask_q[k]  <= '0;
      end
      age_lt_q <= '0;
    end else begin
      for (int k = 0; k < NWCB; k++) begin
        st_q[k]     <= st_d[k];
        line_q[k]   <= line_d[k];
        vcolor_q[k] <= vcolor_d[k];
        rtype_q[k]  <= rtype_d[k];
        rwait_q[k]  <= rwait_d[k];
        bmask_q[k]  <= bmask_d[k];
      end
      age_lt_q <= age_lt_d;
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
  assert property (@(posedge clk) disable iff (!rst_n) $onehot0(enq_alloc_rk));
  for (genvar r = 0; r < WCB_ENQ_W; r++) begin : g_sva_hit
    assert property (@(posedge clk) disable iff (!rst_n) $onehot0(hit_pcur_oh[r]));
  end
`endif

endmodule

`default_nettype wire
