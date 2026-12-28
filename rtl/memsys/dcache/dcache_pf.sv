`default_nettype none
// Ref: MemSubSystem/include/DataPrefetcher.h  Timely-Berti (BertiHw + LATEFIX + TimelyStrideHw + QOPT + ext_pf)
// Unified L1D/L2 data prefetcher:
//   - Shared berti_hist latency measurement + S4b 2-bank 1RW RF 8x16 history (2w/cyc scan, last_rec dedup)
//   - Separate 16x4w set-assoc Berti PC delta table (DDELTAS=8, 3b Tree-PLRU) + 8->1 tournament burst gen
//   - Separate 16x4w set-assoc Timely-Stride (UniTab[64], 3b Tree-PLRU, MAX_LA=64, L2_MULT=3, L1 Near + L2 Far)
//   - Shared trnq[4], QOPT xq[16] (L2 stall at >=14) / xans[8], L1 reqq[8], and ext_pf_r_q <-> ext_pf_near_full
module dcache_pf
  import ttg_cfg_pkg::PF_BERTI_DDELTAS, ttg_cfg_pkg::PF_XQ_N, ttg_cfg_pkg::PF_XQ_L2_LIM;
  import dcache_pkg::*;
  import ttg_sram_pkg::*;
(
  input  logic                     clk,
  input  logic                     rst_n,
  input  logic [SRAM_SWEEP_AW-1:0] rst_sw_addr,
`ifdef VERILATOR
  input  sram_cfg_t                sram_cfg = DEFAULT_SRAM_CFG,
`else
  input  sram_cfg_t                sram_cfg,
`endif
  // FIFO head (L1 probe candidate -> dcache_s1)
  output logic                     head_valid,
  output logic [LINE_W-1:0]        head_line,
  output logic                     head_llc,
  output logic [1:0]               head_vcolor,
  output logic [UTAG_W-1:0]        head_utag,
  output logic                     head_utag_v,
  input  logic                     head_taken,
  // A1 Scheme A: effective Sv39 ASID (0 in bare/M-mode) for same-page utag hash
  input  logic [15:0]              eff_asid,
  // S2 real L1 prefetch MSHR allocation (!no_fill) -> registered into pfi_r_q
  input  logic                     s2_pf_alloc_v,
  input  logic [LINE_W-1:0]        s2_pf_alloc_line,
  // Pure-FF direct-to-L2 prefetch sideband (Berti st==2 & Timely-Stride L2 Far -> l2_cache ext_pf_q[32])
  output logic                     ext_pf_valid,
  output logic [LINE_W-1:0]        ext_pf_line,
  input  logic                     ext_pf_near_full,
  // cache fill event (dcache_s2_fill)
  input  logic                     fill_valid,
  input  logic [LINE_W-1:0]        fill_line,
  input  logic                     fill_is_pf,
  // access events of this cycle (dcache_s2_ld)
  input  logic [NLD-1:0]           acc_valid,
  input  logic [LINE_W-1:0]        acc_line   [NLD],
  input  logic [31:0]              acc_pc     [NLD],
  input  logic [38:0]              acc_va     [NLD],
  input  logic [NLD-1:0]           acc_miss,
  input  logic [NLD-1:0]           acc_pf_hit,
  // cross-page DTLB translation interface (<-> LSU lp_l1)
  output logic [NLD-1:0]           pf_xq_v,
  output logic [38:0]              pf_xq_va   [NLD],
  output logic [NLD-1:0]           pf_xq_llc,
  input  logic [2:0]               pf_xq_pop,
  input  logic [NLD-1:0]           pf_xans_v,
  input  logic [LINE_W-1:0]        pf_xans_line   [NLD],
  input  logic [NLD-1:0]           pf_xans_llc,
  input  logic [1:0]               pf_xans_vcolor [NLD],
  input  logic [UTAG_W-1:0]        pf_xans_utag   [NLD],
  input  logic [NLD-1:0]           pf_xans_utag_v
);
  localparam int QD        = 8;
  localparam int QW        = 3;
  localparam int TRNQ_N    = 4;
  localparam int XQN       = PF_XQ_N;          // 16
  localparam int XQ_L2_LIM = PF_XQ_L2_LIM;     // 14
  localparam int XAN       = 8;
  localparam int DDELTAS   = PF_BERTI_DDELTAS; // 8

  typedef struct packed {
    logic [31:0]       pc;
    logic [31:0]       vline;
    logic [LINE_W-1:0] pline;
    logic              vaneg;
    logic              miss;
  } trn_e_t;

  // ---------------- state: cycle counter, reqq FIFO, train FIFO, shared xq/xans, output regs ----------------
  logic [19:0]       cyc_q;
  logic [LINE_W-1:0] q_line_q   [QD];
  logic [1:0]        q_vcolor_q [QD];
  logic [UTAG_W-1:0] q_utag_q   [QD];
  logic [QD-1:0]     q_utag_v_q;
  logic [QW-1:0]     q_head_q;
  logic [QW:0]       q_cnt_q;
  trn_e_t            trnq_q [TRNQ_N];
  logic [2:0]        trnq_n_q;

  logic [38:0]       xq_va_q  [XQN];
  logic [XQN-1:0]    xq_llc_q;
  logic [4:0]        xq_cnt_q;

  logic [LINE_W-1:0] xa_line_q   [XAN];
  logic [XAN-1:0]    xa_llc_q;
  logic [1:0]        xa_vcolor_q [XAN];
  logic [UTAG_W-1:0] xa_utag_q   [XAN];
  logic [XAN-1:0]    xa_utag_v_q;
  logic [3:0]        xa_cnt_q;

  // W4-4: 1-cycle input register for late pf_xans_* from LSU DTLB
  logic [NLD-1:0]    xans_r_v_q;
  logic [LINE_W-1:0] xans_r_line_q   [NLD];
  logic [NLD-1:0]    xans_r_llc_q;
  logic [1:0]        xans_r_vcolor_q [NLD];
  logic [UTAG_W-1:0] xans_r_utag_q   [NLD];
  logic [NLD-1:0]    xans_r_utag_v_q;

  logic              pfi_r_v_q;
  logic [LINE_W-1:0] pfi_r_line_q;
  logic              fill_r_v_q;
  logic [LINE_W-1:0] fill_r_line_q;
  logic              fill_r_is_pf_q;
  logic              push_r_v_q;
  logic [LINE_W-1:0] push_r_line_q;
  logic [1:0]        push_r_vcolor_q;
  logic [UTAG_W-1:0] push_r_utag_q;
  logic              push_r_utag_v_q;
  logic              ext_pf_r_v_q;
  logic [LINE_W-1:0] ext_pf_r_line_q;

  assign head_valid   = (q_cnt_q != '0);
  assign head_line    = q_line_q[q_head_q];
  assign head_llc     = 1'b0; // All L2-only prefetches route via ext_pf directly to l2_cache
  assign head_vcolor  = q_vcolor_q[q_head_q];
  assign head_utag    = q_utag_q[q_head_q];
  assign head_utag_v  = q_utag_v_q[q_head_q];
  assign ext_pf_valid = ext_pf_r_v_q;
  assign ext_pf_line  = ext_pf_r_line_q;

  // Expose up to NLD head entries of shared xq_q to LSU DTLB ports
  always_comb begin
    for (int i = 0; i < NLD; i++) begin
      pf_xq_v[i]   = (5'(i) < xq_cnt_q);
      pf_xq_va[i]  = xq_va_q[i];
      pf_xq_llc[i] = xq_llc_q[i];
    end
  end

  // ---------------- Submodules: Berti (hist + tab + gen) + Timely-Stride (tstride) ----------------
  logic               srch_v, srch_r_v_q, tab_busy, trig_go;
  logic [31:0]        srch_pc, srch_r_pc_q;
  logic [15:0]        srch_uniq, srch_r_uniq_q;
  logic signed [6:0]  srch_d [16], srch_r_d_q [16];
  logic [DDELTAS-1:0] trig_mask;
  logic signed [6:0]  trig_d   [DDELTAS];
  logic [1:0]         trig_st  [DDELTAS];
  logic [4:0]         trig_cov [DDELTAS];
  logic               lat_fb_v;
  logic [31:0]        lat_fb_pc;
  logic [11:0]        lat_fb_lat;
  logic               trn_pop;

  logic               gen_v, gen_same_page, gen_llc, gen_ack, gen_xp_neg;
  logic [LINE_W-1:0]  gen_sp_line;
  logic [1:0]         gen_vcolor;
  logic [38:0]        gen_xp_va;
  logic [26:0]        gen_pg_p1, gen_pg_m1;

  logic               ts_l1_v, ts_l1_same_page, ts_l1_ack;
  logic [LINE_W-1:0]  ts_l1_sp_line;
  logic [1:0]         ts_l1_vcolor;
  logic [38:0]        ts_l1_xp_va;

  logic               ts_l2_v, ts_l2_same_page, ts_l2_ack;
  logic [LINE_W-1:0]  ts_l2_sp_line;
  logic [38:0]        ts_l2_xp_va;

  assign trn_pop = (trnq_n_q != 3'd0);

  dcache_pf_berti_hist u_hist (
    .clk, .rst_n, .rst_sw_addr, .sram_cfg, .cyc_q,
    .pfi_en(pfi_r_v_q), .pfi_pline(pfi_r_line_q),
    .fill_valid(fill_r_v_q), .fill_pline(fill_r_line_q), .fill_is_pf(fill_r_is_pf_q),
    .trn_v(trn_pop), .trn_miss(trnq_q[0].miss), .trn_pc(trnq_q[0].pc),
    .trn_vline(trnq_q[0].vline), .trn_pline(trnq_q[0].pline),
    .srch_stall(srch_r_v_q || tab_busy),
    .srch_v, .srch_pc, .srch_uniq, .srch_d,
    .lat_fb_v, .lat_fb_pc, .lat_fb_lat
  );

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      srch_r_v_q    <= 1'b0;
      srch_r_pc_q   <= '0;
      srch_r_uniq_q <= '0;
      for (int w = 0; w < 16; w++) srch_r_d_q[w] <= '0;
    end else begin
      srch_r_v_q    <= srch_v;
      srch_r_pc_q   <= srch_pc;
      srch_r_uniq_q <= srch_uniq;
      for (int w = 0; w < 16; w++) srch_r_d_q[w] <= srch_d[w];
    end
  end

  dcache_pf_berti_tab u_tab (
    .clk, .rst_n,
    .srch_v(srch_r_v_q), .srch_pc(srch_r_pc_q), .srch_uniq(srch_r_uniq_q), .srch_d(srch_r_d_q),
    .trig_v(trn_pop), .trig_pc(trnq_q[0].pc),
    .tab_busy, .trig_go, .trig_mask, .trig_d, .trig_st, .trig_cov
  );

  dcache_pf_berti_gen u_gen (
    .clk, .rst_n,
    .trig_go, .trig_mask, .trig_d, .trig_st, .trig_cov,
    .trig_vline(trnq_q[0].vline), .trig_ppn(trnq_q[0].pline[LINE_W-1:6]), .trig_vaneg(trnq_q[0].vaneg),
    .gen_v, .gen_same_page, .gen_llc, .gen_sp_line, .gen_vcolor, .gen_xp_va,
    .gen_pg_p1, .gen_pg_m1, .gen_xp_neg, .gen_ack
  );

  dcache_pf_tstride u_tstride (
    .clk, .rst_n, .cyc_q,
    .trn_v(trn_pop), .trn_pc(trnq_q[0].pc), .trn_vline(trnq_q[0].vline),
    .trn_pline(trnq_q[0].pline), .trn_vaneg(trnq_q[0].vaneg),
    .lat_fb_v, .lat_fb_pc, .lat_fb_lat,
    .ts_l1_v, .ts_l1_same_page, .ts_l1_sp_line, .ts_l1_vcolor, .ts_l1_xp_va, .ts_l1_ack,
    .ts_l2_v, .ts_l2_same_page, .ts_l2_sp_line, .ts_l2_xp_va, .ts_l2_ack
  );

  // ---------------- 1. Shared xans_q: append pf_xans_*, pop 1 per cycle ----------------
  logic [LINE_W-1:0] xa_p_line   [XAN];
  logic [XAN-1:0]    xa_p_llc;
  logic [1:0]        xa_p_vcolor [XAN];
  logic [UTAG_W-1:0] xa_p_utag   [XAN];
  logic [XAN-1:0]    xa_p_utag_v;
  logic [3:0]        xa_p_cnt;
  logic              xa_pop;

  always_comb begin
    logic [3:0] n;
    for (int i = 0; i < XAN; i++) begin
      xa_p_line[i]   = xa_line_q[i];
      xa_p_llc[i]    = xa_llc_q[i];
      xa_p_vcolor[i] = xa_vcolor_q[i];
      xa_p_utag[i]   = xa_utag_q[i];
      xa_p_utag_v[i] = xa_utag_v_q[i];
    end
    n = xa_cnt_q;
    for (int q = 0; q < NLD; q++) begin
      if (xans_r_v_q[q] && (n < 4'(XAN))) begin
        xa_p_line[n[2:0]]   = xans_r_line_q[q];
        xa_p_llc[n[2:0]]    = xans_r_llc_q[q];
        xa_p_vcolor[n[2:0]] = xans_r_vcolor_q[q];
        xa_p_utag[n[2:0]]   = xans_r_utag_q[q];
        xa_p_utag_v[n[2:0]] = xans_r_utag_v_q[q];
        n = n + 4'd1;
      end
    end
    xa_p_cnt = n;
    xa_pop   = (xa_p_cnt != 4'd0);
  end

  // ---------------- 2. Unified 3-channel arbitration (L1 reqq, L2 ext_pf, cross-page xq) ----------------
  logic              next_push_v, next_push_utag_v, next_ext_v, xq_push_v, xq_push_llc;
  logic              xq_src_l1, xq_src_gen;
  logic [LINE_W-1:0] next_push_line, next_ext_line;
  logic [1:0]        next_push_vcolor;
  logic [UTAG_W-1:0] next_push_utag;
  logic [38:0]       xq_push_va;
  logic [4:0]        xq_n_p;

  assign xq_n_p = (xq_cnt_q > {2'b0, pf_xq_pop}) ? (xq_cnt_q - {2'b0, pf_xq_pop}) : 5'd0;

  always_comb begin
    logic ts_l1_sp_win, gen_l1_sp_win;
    logic ts_l2_sp_win, gen_l2_sp_win;
    logic ts_l1_xp_win, gen_xp_win, ts_l2_xp_win;

    // Channel A: L1 reqq (xans[!llc] > ts_l1[sp] > gen[sp & !llc])
    next_push_v      = 1'b0;
    next_push_line   = '0;
    next_push_vcolor = 2'd0;
    next_push_utag   = '0;
    next_push_utag_v = 1'b0;
    ts_l1_sp_win     = 1'b0;
    gen_l1_sp_win    = 1'b0;
    if (xa_pop && !xa_p_llc[0]) begin
      next_push_v      = 1'b1;
      next_push_line   = xa_p_line[0];
      next_push_vcolor = xa_p_vcolor[0];
      next_push_utag   = xa_p_utag[0];
      next_push_utag_v = xa_p_utag_v[0];
    end else if (ts_l1_v && ts_l1_same_page) begin
      next_push_v      = 1'b1;
      next_push_line   = ts_l1_sp_line;
      next_push_vcolor = ts_l1_vcolor;
      next_push_utag   = dcache_utag_hash10(ts_l1_xp_va[38:14], eff_asid);
      next_push_utag_v = 1'b1;
      ts_l1_sp_win     = 1'b1;
    end else if (gen_v && gen_same_page && !gen_llc) begin
      next_push_v      = 1'b1;
      next_push_line   = gen_sp_line;
      next_push_vcolor = gen_vcolor;
      next_push_utag   = dcache_utag_hash10(gen_xp_va[38:14], eff_asid);
      next_push_utag_v = 1'b1;
      gen_l1_sp_win    = 1'b1;
    end

    // Channel B: L2 direct ext_pf (xans[llc] > ts_l2[sp] > gen[sp & llc], gated by !ext_pf_near_full)
    next_ext_v    = 1'b0;
    next_ext_line = '0;
    ts_l2_sp_win  = 1'b0;
    gen_l2_sp_win = 1'b0;
    if (xa_pop && xa_p_llc[0]) begin
      next_ext_v    = 1'b1;
      next_ext_line = xa_p_line[0];
    end else if (!ext_pf_near_full && ts_l2_v && ts_l2_same_page) begin
      next_ext_v    = 1'b1;
      next_ext_line = ts_l2_sp_line;
      ts_l2_sp_win  = 1'b1;
    end else if (!ext_pf_near_full && gen_v && gen_same_page && gen_llc) begin
      next_ext_v    = 1'b1;
      next_ext_line = gen_sp_line;
      gen_l2_sp_win = 1'b1;
    end

    // Channel C: Cross-page xq (ts_l1[xp] > gen[xp] > ts_l2[xp, stall without drop if xq_n_p >= XQ_L2_LIM])
    xq_push_v    = 1'b0;
    xq_push_va   = '0;
    xq_push_llc  = 1'b0;
    ts_l1_xp_win = 1'b0;
    gen_xp_win   = 1'b0;
    ts_l2_xp_win = 1'b0;
    if (ts_l1_v && !ts_l1_same_page) begin
      xq_push_v    = 1'b1;
      xq_push_va   = ts_l1_xp_va;
      xq_push_llc  = 1'b0;
      ts_l1_xp_win = 1'b1;
    end else if (gen_v && !gen_same_page) begin
      xq_push_v   = 1'b1;
      xq_push_va  = gen_xp_va;
      xq_push_llc = gen_llc;
      gen_xp_win  = 1'b1;
    end else if (ts_l2_v && !ts_l2_same_page) begin
      if (xq_n_p < 5'(XQ_L2_LIM)) begin
        xq_push_v    = 1'b1;
        xq_push_va   = ts_l2_xp_va;
        xq_push_llc  = 1'b1;
        ts_l2_xp_win = 1'b1;
      end
    end

    ts_l1_ack  = ts_l1_sp_win || ts_l1_xp_win;
    ts_l2_ack  = ts_l2_sp_win || ts_l2_xp_win;
    gen_ack    = gen_l1_sp_win || gen_l2_sp_win || gen_xp_win;
    xq_src_l1  = ts_l1_xp_win;
    xq_src_gen = gen_xp_win;
  end

  // ---------------- 3. Shared xq[16] next state: parallel 27-bit page-tag pre-compare + 6-bit dedup ----------------
  logic [XQN-1:0] xq_m_gp1, xq_m_gm1, xq_m_l1, xq_m_l2;
  always_comb begin
    for (int i = 0; i < XQN; i++) begin
      xq_m_gp1[i] = (xq_va_q[i][38:12] == gen_pg_p1);
      xq_m_gm1[i] = (xq_va_q[i][38:12] == gen_pg_m1);
      xq_m_l1[i]  = (xq_va_q[i][38:12] == ts_l1_xp_va[38:12]);
      xq_m_l2[i]  = (xq_va_q[i][38:12] == ts_l2_xp_va[38:12]);
    end
  end

  logic [38:0]    xq_d_va [XQN];
  logic [XQN-1:0] xq_d_llc;
  logic [4:0]     xq_d_cnt;

  always_comb begin
    logic [38:0]    xp_va [XQN];
    logic [XQN-1:0] xp_llc, xp_gp1, xp_gm1, xp_l1, xp_l2;
    logic           dup;
    for (int i = 0; i < XQN; i++) begin
      logic [4:0] src;
      src       = 5'(i) + {2'b0, pf_xq_pop};
      xp_va[i]  = (src < 5'(XQN)) ? xq_va_q[src[3:0]]  : 39'd0;
      xp_llc[i] = (src < 5'(XQN)) ? xq_llc_q[src[3:0]] : 1'b0;
      xp_gp1[i] = (src < 5'(XQN)) ? xq_m_gp1[src[3:0]] : 1'b0;
      xp_gm1[i] = (src < 5'(XQN)) ? xq_m_gm1[src[3:0]] : 1'b0;
      xp_l1[i]  = (src < 5'(XQN)) ? xq_m_l1[src[3:0]]  : 1'b0;
      xp_l2[i]  = (src < 5'(XQN)) ? xq_m_l2[src[3:0]]  : 1'b0;
    end
    dup = 1'b0;
    for (int i = 0; i < XQN; i++) begin
      logic pg_m;
      pg_m = xq_src_l1 ? xp_l1[i] : xq_src_gen ? (gen_xp_neg ? xp_gm1[i] : xp_gp1[i]) : xp_l2[i];
      if ((5'(i) < xq_n_p) && pg_m && (xp_va[i][11:6] == xq_push_va[11:6])) dup = 1'b1;
    end
    for (int i = 0; i < XQN; i++) begin
      xq_d_va[i]  = xp_va[i];
      xq_d_llc[i] = xp_llc[i];
    end
    xq_d_cnt = xq_n_p;
    if (xq_push_v && !dup) begin
      if (xq_n_p == 5'(XQN)) begin
        for (int i = 0; i < XQN - 1; i++) begin
          xq_d_va[i]  = xp_va[i + 1];
          xq_d_llc[i] = xp_llc[i + 1];
        end
        xq_d_va[XQN - 1]  = xq_push_va;
        xq_d_llc[XQN - 1] = xq_push_llc;
      end else begin
        xq_d_va[xq_n_p[3:0]]  = xq_push_va;
        xq_d_llc[xq_n_p[3:0]] = xq_push_llc;
        xq_d_cnt              = xq_n_p + 5'd1;
      end
    end
  end

  // ---------------- 4. reqq dedup + next state (0-cycle late-head_taken decouple) ----------------
  logic [QD-1:0] eq_line, occ_t0, head_oh, tail_oh, wr_t0, wr_t1, q_wr_en;
  logic [QW-1:0] tail_idx, head_p1, head_d;
  logic [QW:0]   cnt_d_t0, cnt_d_t1, cnt_d;
  logic          dup_t0, dup_t1, do_push_t0, do_push_t1;

  always_comb begin
    head_oh  = QD'(1) << q_head_q;
    tail_idx = q_head_q + QW'(q_cnt_q);
    tail_oh  = QD'(1) << tail_idx;
    for (int e = 0; e < QD; e++) begin
      logic [QW-1:0] pos0;
      pos0       = QW'(e) - q_head_q;
      occ_t0[e]  = ((QW+1)'(pos0) < q_cnt_q);
      eq_line[e] = (q_line_q[e] == push_r_line_q);
    end
    dup_t0     = |(occ_t0 & eq_line);
    dup_t1     = |(occ_t0 & ~head_oh & eq_line);
    do_push_t0 = push_r_v_q && !dup_t0 && (q_cnt_q != (QW+1)'(QD));
    do_push_t1 = push_r_v_q && !dup_t1;
    wr_t0      = do_push_t0 ? tail_oh : '0;
    wr_t1      = do_push_t1 ? tail_oh : '0;
    q_wr_en    = wr_t0 | ({QD{head_taken}} & wr_t1);

    head_p1    = q_head_q + QW'(1);
    head_d     = head_taken ? head_p1 : q_head_q;
    cnt_d_t0   = q_cnt_q + (QW+1)'(do_push_t0);
    cnt_d_t1   = q_cnt_q - (QW+1)'(!do_push_t1);
    cnt_d      = head_taken ? cnt_d_t1 : cnt_d_t0;
  end

`ifndef SYNTHESIS
  assert property (@(posedge clk) disable iff (!rst_n) head_taken |-> (q_cnt_q != '0));
  assert property (@(posedge clk) disable iff (!rst_n) q_cnt_q <= (QW+1)'(QD));
`endif

  // ---------------- 5. train FIFO next state: pop 1, push up to 2 load events ----------------
  logic [NLD-1:0] ev_cand, ev0_oh, ev1_oh;
  logic           ev0_any, ev1_any;
  logic [1:0]     ev0_idx, ev1_idx;
  trn_e_t         trnq_d [TRNQ_N];
  logic [2:0]     trnq_n_d;

  assign ev_cand = acc_valid & (acc_miss | acc_pf_hit);
  ttg_first_set #(.N(NLD)) u_ev0 (.req(ev_cand), .onehot(ev0_oh), .any(ev0_any));
  ttg_first_set #(.N(NLD)) u_ev1 (.req(ev_cand & ~ev0_oh), .onehot(ev1_oh), .any(ev1_any));
  ttg_onehot_to_idx #(.N(NLD), .IDXW(2)) u_ev0_i (.onehot(ev0_oh), .idx(ev0_idx));
  ttg_onehot_to_idx #(.N(NLD), .IDXW(2)) u_ev1_i (.onehot(ev1_oh), .idx(ev1_idx));

  always_comb begin
    logic [2:0] n;
    for (int i = 0; i < TRNQ_N; i++) trnq_d[i] = trnq_q[i];
    n = trnq_n_q;
    if (n != 3'd0) begin
      for (int i = 0; i < TRNQ_N - 1; i++) trnq_d[i] = trnq_q[i + 1];
      n = n - 3'd1;
    end
    if (ev0_any && (n < 3'(TRNQ_N))) begin
      trnq_d[n[1:0]] = '{pc: acc_pc[ev0_idx], vline: acc_va[ev0_idx][37:6], pline: acc_line[ev0_idx],
                         vaneg: acc_va[ev0_idx][38], miss: acc_miss[ev0_idx]};
      n = n + 3'd1;
    end
    if (ev1_any && (n < 3'(TRNQ_N))) begin
      trnq_d[n[1:0]] = '{pc: acc_pc[ev1_idx], vline: acc_va[ev1_idx][37:6], pline: acc_line[ev1_idx],
                         vaneg: acc_va[ev1_idx][38], miss: acc_miss[ev1_idx]};
      n = n + 3'd1;
    end
    trnq_n_d = n;
  end

  // ---------------- 6. Registers ----------------
  always_ff @(posedge clk) begin
    if (!rst_n) begin
      cyc_q           <= '0;
      q_head_q        <= '0;
      q_cnt_q         <= '0;
      trnq_n_q        <= '0;
      xq_cnt_q        <= '0;
      xa_cnt_q        <= '0;
      xans_r_v_q      <= '0;
      xans_r_utag_v_q <= '0;
      pfi_r_v_q       <= 1'b0;
      pfi_r_line_q    <= '0;
      fill_r_v_q      <= 1'b0;
      fill_r_line_q   <= '0;
      fill_r_is_pf_q  <= 1'b0;
      push_r_v_q      <= 1'b0;
      push_r_line_q   <= '0;
      push_r_vcolor_q <= 2'd0;
      push_r_utag_q   <= '0;
      push_r_utag_v_q <= 1'b0;
      ext_pf_r_v_q    <= 1'b0;
      ext_pf_r_line_q <= '0;
      xa_utag_v_q     <= '0;
      q_utag_v_q      <= '0;
    end else begin
      cyc_q           <= cyc_q + 20'd1;
      q_head_q        <= head_d;
      q_cnt_q         <= cnt_d;
      trnq_n_q        <= trnq_n_d;
      for (int i = 0; i < TRNQ_N; i++) trnq_q[i] <= trnq_d[i];
      pfi_r_v_q       <= s2_pf_alloc_v;
      pfi_r_line_q    <= s2_pf_alloc_line;
      xans_r_v_q      <= pf_xans_v;
      xans_r_llc_q    <= pf_xans_llc;
      xans_r_utag_v_q <= pf_xans_utag_v;
      for (int q = 0; q < NLD; q++) begin
        xans_r_line_q[q]   <= pf_xans_line[q];
        xans_r_vcolor_q[q] <= pf_xans_vcolor[q];
        xans_r_utag_q[q]   <= pf_xans_utag[q];
      end
      fill_r_v_q      <= fill_valid;
      fill_r_line_q   <= fill_line;
      fill_r_is_pf_q  <= fill_is_pf;
      push_r_v_q      <= next_push_v;
      push_r_line_q   <= next_push_line;
      push_r_vcolor_q <= next_push_vcolor;
      push_r_utag_q   <= next_push_utag;
      push_r_utag_v_q <= next_push_utag_v;
      ext_pf_r_v_q    <= next_ext_v;
      ext_pf_r_line_q <= next_ext_line;

      xq_cnt_q <= xq_d_cnt;
      for (int i = 0; i < XQN; i++) begin
        xq_va_q[i]  <= xq_d_va[i];
        xq_llc_q[i] <= xq_d_llc[i];
      end

      if (xa_pop) begin
        xa_cnt_q <= xa_p_cnt - 4'd1;
        for (int i = 0; i < XAN - 1; i++) begin
          xa_line_q[i]   <= xa_p_line[i + 1];
          xa_llc_q[i]    <= xa_p_llc[i + 1];
          xa_vcolor_q[i] <= xa_p_vcolor[i + 1];
          xa_utag_q[i]   <= xa_p_utag[i + 1];
          xa_utag_v_q[i] <= xa_p_utag_v[i + 1];
        end
      end else begin
        xa_cnt_q <= xa_p_cnt;
        for (int i = 0; i < XAN; i++) begin
          xa_line_q[i]   <= xa_p_line[i];
          xa_llc_q[i]    <= xa_p_llc[i];
          xa_vcolor_q[i] <= xa_p_vcolor[i];
          xa_utag_q[i]   <= xa_p_utag[i];
          xa_utag_v_q[i] <= xa_p_utag_v[i];
        end
      end
    end
    for (int e = 0; e < QD; e++) begin
      if (q_wr_en[e]) begin
        q_line_q[e]   <= push_r_line_q;
        q_vcolor_q[e] <= push_r_vcolor_q;
        q_utag_q[e]   <= push_r_utag_q;
        q_utag_v_q[e] <= push_r_utag_v_q;
      end
    end
  end
endmodule

`default_nettype wire
