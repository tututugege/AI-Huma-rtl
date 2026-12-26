`default_nettype none
// Ref: MemSubSystem/include/BertiHw.h  BertiHw (S4b 2-bank 1RW RF hist[8][16], infl[16], pfi[16], pfl[64], srchq[4])
// History table (2 x 64x64b 1RW RF, 2-way/cycle pipelined scan, per-set last_rec dedup, write-priority),
// latency measurement CAMs, and 16-way timely-delta search with deduplication for hardware Berti.
module dcache_pf_berti_hist
  import ttg_cfg_pkg::PF_BERTI_HSETS, ttg_cfg_pkg::PF_BERTI_HWAYS;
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
  input  logic [19:0]              cyc_q,
  // prefetch issue timing (reqq head taken & !llc)
  input  logic                     pfi_en,
  input  logic [LINE_W-1:0]        pfi_pline,
  // cache fill timing (dcache_s2_fill)
  input  logic                     fill_valid,
  input  logic [LINE_W-1:0]        fill_pline,
  input  logic                     fill_is_pf,
  // 1 training event per cycle (popped from trn_q)
  input  logic                     trn_v,
  input  logic                     trn_miss,
  input  logic [31:0]              trn_pc,
  input  logic [31:0]              trn_vline,
  input  logic [LINE_W-1:0]        trn_pline,
  // 1 search output per cycle (head of srch_q -> dcache_pf_berti_tab; gated by srch_stall for 2-stage tab)
  input  logic                     srch_stall,
  output logic                     srch_v,
  output logic [31:0]              srch_pc,
  output logic [15:0]              srch_uniq,
  output logic signed [6:0]        srch_d [16],
  // 1-cycle registered latency feedback shared with dcache_pf_tstride (pure FF outputs)
  output logic                     lat_fb_v,
  output logic [31:0]              lat_fb_pc,
  output logic [11:0]              lat_fb_lat
);
  localparam int HSETS    = PF_BERTI_HSETS; // 8
  localparam int HWAYS    = PF_BERTI_HWAYS; // 16
  localparam int RF_DEPTH = HSETS * (HWAYS / 2); // 64 per bank (2 banks x 64x64b 1RW RF)
  localparam int INFL_N   = 16;
  localparam int PFI_N    = 16;
  localparam int PFL_N    = 64;
  localparam int SRCHQ_N  = 4;

  // Compact 64-bit history entry (fits 1 x sm12_hsrf_64x64_wm per bank)
  typedef struct packed {
    logic [15:0] pc_h;
    logic [27:0] line;
    logic [19:0] t;
  } hist_e_t;

  typedef struct packed {
    logic [LINE_W-1:0] pline;
    logic [31:0]       vline;
    logic [31:0]       pc;
    logic [19:0]       t;
  } infl_e_t;

  typedef struct packed {
    logic [31:0] pc;
    logic [31:0] line;
    logic [19:0] t_dem;
    logic [11:0] lat;
    logic [2:0]  sset;
  } srch_e_t;

  localparam int HIST_W = $bits(hist_e_t); // 64

  // ---------------- state ----------------
  logic [HSETS-1:0][HWAYS-1:0] hist_v_q;
  logic [HSETS-1:0][3:0]       hptr_q;
  logic [HSETS-1:0]            last_rec_v_q;
  logic [15:0]                 last_rec_pch_q  [HSETS];
  logic [27:0]                 last_rec_line_q [HSETS];

  // S4b 2-way/cycle pipelined 1RW RF scan state
  logic                        scan_active_q;
  logic [2:0]                  scan_step_q;
  srch_e_t                     scan_ev_q;
  logic                        rd_v_q;
  logic [2:0]                  rd_step_q;
  logic                        rd_last_q;
  logic [1:0]                  rd_way_v_q;

  logic [INFL_N-1:0] infl_v_q;
  infl_e_t           infl_q   [INFL_N];
  logic [3:0]        infl_ptr_q;

  logic [PFI_N-1:0]  pfi_v_q;
  logic [LINE_W-1:0] pfi_line_q [PFI_N];
  logic [19:0]       pfi_t_q    [PFI_N];
  logic [3:0]        pfi_ptr_q;

  logic [PFL_N-1:0]  pfl_v_q;
  logic [LINE_W-1:0] pfl_line_q [PFL_N];
  logic [11:0]       pfl_lat_q  [PFL_N];
  logic [5:0]        pfl_ptr_q;

  srch_e_t           srchq_q [SRCHQ_N];
  logic [2:0]        srchq_n_q;

  // Stage H1 -> H2 output accumulator (populated 2 ways/cycle during scan; h1_v_q pulses after step 7)
  logic              h1_v_q;
  logic [31:0]       h1_pc_q;
  logic [HWAYS-1:0]  h1_ok_q;
  logic signed [6:0] h1_d_q [HWAYS];

  function automatic logic [2:0] hset(input logic [8:0] pc9);
    return pc9[2:0] ^ pc9[5:3] ^ pc9[8:6];
  endfunction

  function automatic logic [15:0] norm_pc(input logic [31:1] pc31);
    return pc31[16:1] ^ {1'b0, pc31[31:17]};
  endfunction

  function automatic logic [11:0] clamp12(input logic [19:0] diff);
    return (diff > 20'd4095) ? 12'd4095 : diff[11:0];
  endfunction

  // ---------------- 1. S4b 2-bank 1RW RF History (write-priority + 2-way/cyc pipelined scan) ----------------
  srch_e_t           srch_head;
  logic [2:0]        tset;
  logic [15:0]       trn_pch;
  logic [27:0]       trn_nl;
  logic              hist_dup, hist_we;
  logic              scan_start, scan_cont, scan_rd_go;
  logic [2:0]        rd_set, rd_step;
  logic [1:0]        rf_en, rf_we, rf_re;
  logic [5:0]        rf_addr  [2];
  logic [HIST_W-1:0] rf_rdata [2];
  hist_e_t           new_he;

  assign srch_head  = srchq_q[0];
  assign tset       = hset(trn_pc[9:1]);
  assign trn_pch    = norm_pc(trn_pc[31:1]);
  assign trn_nl     = trn_vline[27:0];
  assign new_he     = '{pc_h: trn_pch, line: trn_nl, t: cyc_q};
  assign hist_dup   = last_rec_v_q[tset] && (last_rec_pch_q[tset] == trn_pch) && (last_rec_line_q[tset] == trn_nl);
  assign hist_we    = trn_v && !hist_dup;

  assign scan_start = !scan_active_q && !rd_v_q && !h1_v_q && !srch_stall && (srchq_n_q != 3'd0) && !hist_we;
  assign scan_cont  = scan_active_q && !hist_we;
  assign scan_rd_go = scan_start || scan_cont;
  assign rd_set     = scan_start ? srch_head.sset : scan_ev_q.sset;
  assign rd_step    = scan_start ? 3'd0           : scan_step_q;

  always_comb begin
    for (int b = 0; b < 2; b++) begin
      rf_we[b]   = hist_we && (hptr_q[tset][0] == 1'(b));
      rf_re[b]   = scan_rd_go;
      rf_en[b]   = rf_we[b] || rf_re[b];
      rf_addr[b] = rf_we[b] ? {tset, hptr_q[tset][3:1]} : {rd_set, rd_step};
    end
  end

  for (genvar b = 0; b < 2; b++) begin : g_hist_rf
    ttg_sram_1rw #(
      .DEPTH(RF_DEPTH),
      .WIDTH(HIST_W),
      .MASK_W(1),
      .INIT_SWEEP(1'b0),
      .TAG("DCACHE_PF_HIST")
    ) u_hist_rf (
      .clk, .rst_n, .rst_sw_addr, .sram_cfg,
      .en(rf_en[b]),
      .we(rf_we[b]),
      .addr(rf_addr[b]),
      .wdata(new_he),
      .wmask(1'b1),
      .rdata(rf_rdata[b])
    );
  end

  // Stage S2: 2-way timely-delta compare on synchronous RF read output (gated by rd_v_q & rd_way_v_q)
  logic [15:0]       ev_pch;
  logic [21:0]       q_hi, q_hi_p1, q_hi_m1;
  logic [5:0]        q_lo;
  logic [19:0]       q_t_cut;
  logic [1:0]        pair_ok;
  logic signed [6:0] pair_d [2];

  always_comb begin
    ev_pch  = norm_pc(scan_ev_q.pc[31:1]);
    q_hi    = scan_ev_q.line[27:6];
    q_lo    = scan_ev_q.line[5:0];
    q_hi_p1 = q_hi + 22'd1;
    q_hi_m1 = q_hi - 22'd1;
    q_t_cut = scan_ev_q.t_dem - {8'b0, scan_ev_q.lat};
    for (int b = 0; b < 2; b++) begin
      /* verilator lint_off UNUSEDSIGNAL */
      logic [19:0] age, age2;
      /* verilator lint_on UNUSEDSIGNAL */
      hist_e_t     he;
      logic [21:0] h_hi;
      logic [5:0]  h_lo;
      logic [6:0]  dlo;
      logic        hi_eq, hi_m1, hi_p1, lo_lt, lo_gt, in_rng;
      logic [6:0]  d7;
      he    = hist_e_t'(rf_rdata[b]);
      age   = scan_ev_q.t_dem - he.t;
      age2  = q_t_cut - he.t;
      h_hi  = he.line[27:6];
      h_lo  = he.line[5:0];
      dlo   = {1'b0, q_lo} - {1'b0, h_lo};
      hi_eq = (h_hi == q_hi);
      hi_m1 = (h_hi == q_hi_m1);
      hi_p1 = (h_hi == q_hi_p1);
      lo_lt = dlo[6];
      lo_gt = !dlo[6] && (dlo[5:0] != 6'd0);
      in_rng = (hi_eq && (dlo[5:0] != 6'd0)) || (hi_m1 && lo_lt) || (hi_p1 && lo_gt);
      d7     = hi_eq ? dlo : {hi_p1, dlo[5:0]};
      pair_ok[b] = rd_v_q && rd_way_v_q[b] && (he.pc_h == ev_pch) &&
                   !age[19] && !age2[19] && in_rng;
      pair_d[b]  = pair_ok[b] ? $signed(d7) : 7'sd0;
    end
  end

  // Stage H2: 16x16 pairwise delta dedup -> (srch_v, srch_pc, srch_uniq, srch_d)
  always_comb begin
    srch_v  = h1_v_q;
    srch_pc = h1_pc_q;
    for (int w = 0; w < HWAYS; w++) begin
      logic dup;
      dup = 1'b0;
      for (int j = 0; j < w; j++) begin
        if (h1_ok_q[j] && (h1_d_q[j] == h1_d_q[w])) dup = 1'b1;
      end
      srch_uniq[w] = h1_v_q && h1_ok_q[w] && !dup;
      srch_d[w]    = h1_d_q[w];
    end
  end

  // ---------------- 2. Stage F1: pfi + infl fill CAM match & onehot payload read (pure FF -> f1_*_q) ----------------
  logic [PFI_N-1:0]  pfi_hit_iss, pfi_hit_iss_oh, pfi_inv_oh, pfi_hit_fill, pfi_hit_fill_oh;
  logic              pfi_iss_any, pfi_inv_any, pfi_fill_any;
  logic [3:0]        pfi_iss_idx, pfi_inv_idx;
  logic [19:0]       pfi_t_fill;

  always_comb begin
    for (int i = 0; i < PFI_N; i++) begin
      pfi_hit_iss[i]  = pfi_en && pfi_v_q[i] && (pfi_line_q[i] == pfi_pline);
      pfi_hit_fill[i] = fill_valid && pfi_v_q[i] && (pfi_line_q[i] == fill_pline);
    end
  end
  ttg_first_set #(.N(PFI_N)) u_pfi_iss (.req(pfi_hit_iss), .onehot(pfi_hit_iss_oh), .any(pfi_iss_any));
  ttg_onehot_to_idx #(.N(PFI_N), .IDXW(4)) u_pfi_iss_i (.onehot(pfi_hit_iss_oh), .idx(pfi_iss_idx));
  ttg_first_set #(.N(PFI_N)) u_pfi_inv (.req(~pfi_v_q), .onehot(pfi_inv_oh), .any(pfi_inv_any));
  ttg_onehot_to_idx #(.N(PFI_N), .IDXW(4)) u_pfi_inv_i (.onehot(pfi_inv_oh), .idx(pfi_inv_idx));
  ttg_first_set #(.N(PFI_N)) u_pfi_fl (.req(pfi_hit_fill), .onehot(pfi_hit_fill_oh), .any(pfi_fill_any));
  ttg_onehot_mux #(.N(PFI_N), .W(20)) u_pfi_t_fl (.sel(pfi_hit_fill_oh), .data(pfi_t_q), .out(pfi_t_fill));

  logic [INFL_N-1:0] infl_hit_fl, infl_hit_fl_oh, infl_v_post_fl;
  logic              infl_fl_any, infl_have_trn;
  logic [31:0]       infl_pc_a [INFL_N];
  logic [31:0]       infl_vl_a [INFL_N];
  logic [19:0]       infl_t_a  [INFL_N];
  logic [31:0]       infl_fl_pc, infl_fl_vline;
  logic [19:0]       infl_fl_t;

  for (genvar i = 0; i < INFL_N; i++) begin : g_infl_u
    assign infl_pc_a[i] = infl_q[i].pc;
    assign infl_vl_a[i] = infl_q[i].vline;
    assign infl_t_a[i]  = infl_q[i].t;
  end

  always_comb begin
    for (int i = 0; i < INFL_N; i++) begin
      infl_hit_fl[i] = fill_valid && !fill_is_pf && infl_v_q[i] && (infl_q[i].pline == fill_pline);
    end
  end
  ttg_first_set #(.N(INFL_N)) u_infl_fl (.req(infl_hit_fl), .onehot(infl_hit_fl_oh), .any(infl_fl_any));
  ttg_onehot_mux #(.N(INFL_N), .W(32)) u_infl_pc (.sel(infl_hit_fl_oh), .data(infl_pc_a), .out(infl_fl_pc));
  ttg_onehot_mux #(.N(INFL_N), .W(32)) u_infl_vl (.sel(infl_hit_fl_oh), .data(infl_vl_a), .out(infl_fl_vline));
  ttg_onehot_mux #(.N(INFL_N), .W(20)) u_infl_t  (.sel(infl_hit_fl_oh), .data(infl_t_a),  .out(infl_fl_t));

  // W5-D 1-cycle F1->F2 pipeline register isolating CAM match from latency subtract/compare/srchq/lat_fb
  logic              f1_infl_v_q;
  logic [31:0]       f1_infl_pc_q;
  logic [31:0]       f1_infl_vline_q;
  logic [19:0]       f1_infl_t_q;
  logic              f1_pfi_v_q;
  logic              f1_pfi_is_pf_q;
  logic [LINE_W-1:0] f1_pfi_pline_q;
  logic [19:0]       f1_pfi_t_q;
  logic [19:0]       f1_cyc_q;

  // ---------------- 3. Stage F2: latency arithmetic, LATEFIX compare, pfl CAM, srchq push & lat_fb ----------------
  logic [19:0]       f2_pfi_diff;
  logic [11:0]       f2_pf_fill_lat, f2_dem_lat, f2_fl_lat;
  logic              f2_use_pfi_lat;
  logic [PFL_N-1:0]  pfl_hit_wr, pfl_hit_wr_oh, pfl_hit_rd, pfl_hit_rd_oh;
  logic              pfl_wr_any, pfl_rd_any;
  logic [5:0]        pfl_wr_idx, pfl_rd_idx;
  logic [11:0]       pfl_rd_lat;
  srch_e_t           srch_fl, srch_ph;

  logic              lat_fb_v_q;
  logic [31:0]       lat_fb_pc_q;
  logic [11:0]       lat_fb_lat_q;

  assign lat_fb_v   = lat_fb_v_q;
  assign lat_fb_pc  = lat_fb_pc_q;
  assign lat_fb_lat = lat_fb_lat_q;

  always_comb begin
    f2_pfi_diff    = f1_cyc_q - f1_pfi_t_q;
    f2_pf_fill_lat = clamp12(f2_pfi_diff);
    f2_dem_lat     = clamp12(f1_cyc_q - f1_infl_t_q);
    f2_use_pfi_lat = f1_pfi_v_q && (f2_pfi_diff <= 20'd4000) && (f2_pf_fill_lat > f2_dem_lat);
    f2_fl_lat      = f2_use_pfi_lat ? f2_pf_fill_lat : f2_dem_lat;

    for (int k = 0; k < PFL_N; k++) begin
      pfl_hit_wr[k] = f1_pfi_is_pf_q && f1_pfi_v_q && pfl_v_q[k] && (pfl_line_q[k] == f1_pfi_pline_q);
      pfl_hit_rd[k] = trn_v && !trn_miss && pfl_v_q[k] && (pfl_line_q[k] == trn_pline);
    end
  end
  ttg_first_set #(.N(PFL_N)) u_pfl_wr (.req(pfl_hit_wr), .onehot(pfl_hit_wr_oh), .any(pfl_wr_any));
  ttg_onehot_to_idx #(.N(PFL_N), .IDXW(6)) u_pfl_wr_i (.onehot(pfl_hit_wr_oh), .idx(pfl_wr_idx));
  ttg_first_set #(.N(PFL_N)) u_pfl_rd (.req(pfl_hit_rd), .onehot(pfl_hit_rd_oh), .any(pfl_rd_any));
  ttg_onehot_to_idx #(.N(PFL_N), .IDXW(6)) u_pfl_rd_i (.onehot(pfl_hit_rd_oh), .idx(pfl_rd_idx));
  ttg_onehot_mux #(.N(PFL_N), .W(12)) u_pfl_rd_lat (.sel(pfl_hit_rd_oh), .data(pfl_lat_q), .out(pfl_rd_lat));

  always_comb begin
    infl_v_post_fl = infl_v_q & ~infl_hit_fl_oh;
    infl_have_trn = 1'b0;
    for (int i = 0; i < INFL_N; i++) begin
      if (infl_v_post_fl[i] && (infl_q[i].pline == trn_pline)) infl_have_trn = 1'b1;
    end
    srch_fl = '{pc: f1_infl_pc_q, line: f1_infl_vline_q,
                t_dem: f1_infl_t_q, lat: f2_fl_lat, sset: hset(f1_infl_pc_q[9:1])};
    srch_ph = '{pc: trn_pc, line: trn_vline, t_dem: cyc_q, lat: pfl_rd_lat, sset: tset};
  end

  // ---------------- 4. srchq shift-register FIFO control (pop 1 on scan_start, push F2 fill / pf_hit) ----------------
  srch_e_t    srchq_d [SRCHQ_N];
  logic [2:0] srchq_n_d;

  always_comb begin
    logic [2:0] n;
    for (int i = 0; i < SRCHQ_N; i++) srchq_d[i] = srchq_q[i];
    n = srchq_n_q;
    if (scan_start) begin
      for (int i = 0; i < SRCHQ_N - 1; i++) srchq_d[i] = srchq_q[i + 1];
      n = n - 3'd1;
    end
    if (f1_infl_v_q && (n < 3'(SRCHQ_N))) begin
      srchq_d[n[1:0]] = srch_fl;
      n = n + 3'd1;
    end
    if (pfl_rd_any && (n < 3'(SRCHQ_N))) begin
      srchq_d[n[1:0]] = srch_ph;
      n = n + 3'd1;
    end
    srchq_n_d = n;
  end

  // ---------------- 5. Registers ----------------
  always_ff @(posedge clk) begin
    if (!rst_n) begin
      hist_v_q        <= '0;
      hptr_q          <= '0;
      last_rec_v_q    <= '0;
      scan_active_q   <= 1'b0;
      scan_step_q     <= 3'd0;
      scan_ev_q       <= '0;
      rd_v_q          <= 1'b0;
      rd_step_q       <= 3'd0;
      rd_last_q       <= 1'b0;
      rd_way_v_q      <= 2'b0;
      infl_v_q        <= '0;
      infl_ptr_q      <= '0;
      pfi_v_q         <= '0;
      pfi_ptr_q       <= '0;
      pfl_v_q         <= '0;
      pfl_ptr_q       <= '0;
      srchq_n_q       <= '0;
      h1_v_q          <= 1'b0;
      h1_pc_q         <= '0;
      h1_ok_q         <= '0;
      for (int w = 0; w < HWAYS; w++) h1_d_q[w] <= '0;
      f1_infl_v_q     <= 1'b0;
      f1_infl_pc_q    <= '0;
      f1_infl_vline_q <= '0;
      f1_infl_t_q     <= '0;
      f1_pfi_v_q      <= 1'b0;
      f1_pfi_is_pf_q  <= 1'b0;
      f1_pfi_pline_q  <= '0;
      f1_pfi_t_q      <= '0;
      f1_cyc_q        <= '0;
      lat_fb_v_q      <= 1'b0;
      lat_fb_pc_q     <= '0;
      lat_fb_lat_q    <= '0;
    end else begin
      // pfi update (prefer matching slot, else first invalid slot, else FIFO ptr)
      if (pfi_en) begin
        if (pfi_iss_any) begin
          pfi_t_q[pfi_iss_idx] <= cyc_q;
        end else if (pfi_inv_any) begin
          pfi_v_q[pfi_inv_idx]    <= 1'b1;
          pfi_line_q[pfi_inv_idx] <= pfi_pline;
          pfi_t_q[pfi_inv_idx]    <= cyc_q;
        end else begin
          pfi_v_q[pfi_ptr_q]    <= 1'b1;
          pfi_line_q[pfi_ptr_q] <= pfi_pline;
          pfi_t_q[pfi_ptr_q]    <= cyc_q;
          pfi_ptr_q             <= pfi_ptr_q + 4'd1;
        end
      end
      for (int i = 0; i < PFI_N; i++) begin
        if (pfi_hit_fill_oh[i]) pfi_v_q[i] <= 1'b0;
      end

      // F1 -> F2 pipeline registers
      f1_infl_v_q     <= infl_fl_any;
      f1_infl_pc_q    <= infl_fl_pc;
      f1_infl_vline_q <= infl_fl_vline;
      f1_infl_t_q     <= infl_fl_t;
      f1_pfi_v_q      <= pfi_fill_any;
      f1_pfi_is_pf_q  <= fill_is_pf;
      f1_pfi_pline_q  <= fill_pline;
      f1_pfi_t_q      <= pfi_t_fill;
      f1_cyc_q        <= cyc_q;

      // pfl update (F2 prefetch fill write; pf_hit read-clear takes priority)
      if (f1_pfi_is_pf_q && f1_pfi_v_q) begin
        if (pfl_wr_any) begin
          pfl_lat_q[pfl_wr_idx] <= f2_pf_fill_lat;
        end else begin
          pfl_v_q[pfl_ptr_q]    <= 1'b1;
          pfl_line_q[pfl_ptr_q] <= f1_pfi_pline_q;
          pfl_lat_q[pfl_ptr_q]  <= f2_pf_fill_lat;
          pfl_ptr_q             <= pfl_ptr_q + 6'd1;
        end
      end
      if (pfl_rd_any) pfl_v_q[pfl_rd_idx] <= 1'b0;

      // Shared latency feedback register (F2 demand fill > pf_hit)
      if (f1_infl_v_q) begin
        lat_fb_v_q   <= 1'b1;
        lat_fb_pc_q  <= f1_infl_pc_q;
        lat_fb_lat_q <= f2_fl_lat;
      end else if (pfl_rd_any) begin
        lat_fb_v_q   <= 1'b1;
        lat_fb_pc_q  <= trn_pc;
        lat_fb_lat_q <= pfl_rd_lat;
      end else begin
        lat_fb_v_q   <= 1'b0;
        lat_fb_pc_q  <= '0;
        lat_fb_lat_q <= '0;
      end

      // infl update (clear immediately in F1)
      for (int i = 0; i < INFL_N; i++) begin
        if (infl_hit_fl_oh[i]) infl_v_q[i] <= 1'b0;
      end
      if (trn_v && trn_miss && !infl_have_trn) begin
        infl_v_q[infl_ptr_q] <= 1'b1;
        infl_q[infl_ptr_q]   <= '{pline: trn_pline, vline: trn_vline, pc: trn_pc, t: cyc_q};
        infl_ptr_q           <= infl_ptr_q + 4'd1;
      end

      // hist record (1-entry per-set last_rec dedup; payload writes to 2-bank 1RW RF)
      if (hist_we) begin
        last_rec_v_q[tset]           <= 1'b1;
        last_rec_pch_q[tset]         <= trn_pch;
        last_rec_line_q[tset]        <= trn_nl;
        hist_v_q[tset][hptr_q[tset]] <= 1'b1;
        hptr_q[tset]                 <= hptr_q[tset] + 4'd1;
      end

      // srchq shift-register FIFO & S4b 2-bank 1RW RF scan FSM
      srchq_n_q <= srchq_n_d;
      for (int i = 0; i < SRCHQ_N; i++) srchq_q[i] <= srchq_d[i];

      if (scan_start) begin
        scan_ev_q     <= srch_head;
        scan_active_q <= 1'b1;
        scan_step_q   <= 3'd1;
        rd_v_q        <= 1'b1;
        rd_step_q     <= 3'd0;
        rd_last_q     <= 1'b0;
        rd_way_v_q    <= {hist_v_q[srch_head.sset][1], hist_v_q[srch_head.sset][0]};
        h1_ok_q       <= '0;
      end else if (scan_cont) begin
        rd_v_q     <= 1'b1;
        rd_step_q  <= scan_step_q;
        rd_last_q  <= (scan_step_q == 3'd7);
        rd_way_v_q <= {hist_v_q[scan_ev_q.sset][{scan_step_q, 1'b1}],
                       hist_v_q[scan_ev_q.sset][{scan_step_q, 1'b0}]};
        if (scan_step_q == 3'd7) begin
          scan_active_q <= 1'b0;
        end else begin
          scan_step_q <= scan_step_q + 3'd1;
        end
      end else begin
        rd_v_q     <= 1'b0;
        rd_step_q  <= 3'd0;
        rd_last_q  <= 1'b0;
        rd_way_v_q <= 2'b0;
      end

      // Stage S2: accumulate 2 ways/cycle into H1 buffer; pulse h1_v_q on rd_last_q
      if (rd_v_q) begin
        h1_ok_q[{rd_step_q, 1'b0}] <= pair_ok[0];
        h1_ok_q[{rd_step_q, 1'b1}] <= pair_ok[1];
        h1_d_q[{rd_step_q, 1'b0}]  <= pair_d[0];
        h1_d_q[{rd_step_q, 1'b1}]  <= pair_d[1];
        h1_v_q                     <= rd_last_q;
        h1_pc_q                    <= scan_ev_q.pc;
      end else begin
        h1_v_q <= 1'b0;
      end
    end
  end

  logic unused_hist_bits;
  assign unused_hist_bits = &{1'b0, scan_ev_q.pc[0], scan_ev_q.line[31:28], trn_pc[0], trn_vline[31:28]};

`ifndef SYNTHESIS
  // 1RW mutual exclusion: neither bank may read and write in the same cycle
  for (genvar b = 0; b < 2; b++) begin : g_sva_1rw
    assert property (@(posedge clk) disable iff (!rst_n) !(rf_re[b] && rf_we[b]));
  end
  // scan_start and rd_v_q are strictly mutually exclusive (h1_ok_q clear never collides with S2 write)
  assert property (@(posedge clk) disable iff (!rst_n) !(scan_start && rd_v_q));
  // h1_v_q never pulses while downstream tab pipeline is stalled
  assert property (@(posedge clk) disable iff (!rst_n) h1_v_q |-> !srch_stall);
`endif
endmodule

`default_nettype wire
