`default_nettype none
// Ref: MemSubSystem/include/DataPrefetcher.h  BertiHw (hist[8][16] dedup, infl[16], pfi[16], pfl[64], srchq[4])
// History table, latency measurement CAMs, and 16-way timely-delta search with deduplication for hardware Berti.
module dcache_pf_berti_hist
  import dcache_pkg::*;
(
  input  logic                 clk,
  input  logic                 rst_n,
  input  logic [19:0]          cyc_q,
  // prefetch issue timing (reqq head taken & !llc)
  input  logic                 pfi_en,
  input  logic [LINE_W-1:0]    pfi_pline,
  // cache fill timing (dcache_s2_fill)
  input  logic                 fill_valid,
  input  logic [LINE_W-1:0]    fill_pline,
  input  logic                 fill_is_pf,
  // 1 training event per cycle (popped from trn_q)
  input  logic                 trn_v,
  input  logic                 trn_miss,
  input  logic [31:0]          trn_pc,
  input  logic [31:0]          trn_vline,
  input  logic [LINE_W-1:0]    trn_pline,
  // 1 search output per cycle (head of srch_q -> dcache_pf_berti_tab; gated by srch_stall for 2-stage tab)
  input  logic                 srch_stall,
  output logic                 srch_v,
  output logic [31:0]          srch_pc,
  output logic [15:0]          srch_uniq,
  output logic signed [6:0]    srch_d [16],
  // 1-cycle registered latency feedback shared with dcache_pf_tstride (pure FF outputs)
  output logic                 lat_fb_v,
  output logic [31:0]          lat_fb_pc,
  output logic [11:0]          lat_fb_lat
);
  localparam int HSETS   = 8;
  localparam int HWAYS   = 16;
  localparam int INFL_N  = 16;
  localparam int PFI_N   = 16;
  localparam int PFL_N   = 64;
  localparam int SRCHQ_N = 4;

  typedef struct packed {
    logic [31:0] pc;
    logic [31:0] line;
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
  } srch_e_t;

  localparam int HIST_W = $bits(hist_e_t);

  // ---------------- state ----------------
  logic [HSETS-1:0][HWAYS-1:0] hist_v_q;
  logic [HWAYS*HIST_W-1:0]     hist_q   [HSETS];
  logic [HSETS-1:0][3:0]       hptr_q;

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
  logic [1:0]        srchq_head_q, srchq_tail_q;
  logic [2:0]        srchq_n_q;

  function automatic logic [2:0] hset(input logic [8:0] pc9);
    return pc9[2:0] ^ pc9[5:3] ^ pc9[8:6];
  endfunction

  function automatic logic [11:0] clamp12(input logic [19:0] diff);
    return (diff > 20'd4095) ? 12'd4095 : diff[11:0];
  endfunction

  // ---------------- 1. 2-stage pipelined 16-way history search on srchq_q[srchq_head_q] ----------------
  // Stage H1: shared single 1344-bit hist_q read port (training dedup tset has priority over search sset).
  // Stage H2: 16x16 pairwise delta dedup -> (srch_v, srch_pc, srch_uniq, srch_d).
  logic                    h1_v_q, h1_go;
  logic [31:0]             h1_pc_q;
  logic [HWAYS-1:0]        h1_ok_q;
  logic signed [6:0]       h1_d_q [HWAYS];

  srch_e_t                 srch_head;
  logic [2:0]              tset, sset, hist_rset;
  logic [HWAYS*HIST_W-1:0] hist_row;
  logic [HWAYS-1:0]        hist_vrow;
  logic [25:0]             q_hi, q_hi_p1, q_hi_m1;
  logic [5:0]              q_lo;
  logic [19:0]             q_t_cut;
  logic [HWAYS-1:0]        w_ok;
  logic signed [6:0]       w_d [HWAYS];

  always_comb begin
    srch_head = srchq_q[srchq_head_q];
    tset      = hset(trn_pc[9:1]);
    sset      = hset(srch_head.pc[9:1]);
    hist_rset = trn_v ? tset : sset;
    hist_row  = hist_q[hist_rset];
    hist_vrow = hist_v_q[hist_rset];
    h1_go     = !srch_stall && !h1_v_q && (srchq_n_q != 3'd0) && (!trn_v || (sset == tset));
    q_hi      = srch_head.line[31:6];
    q_lo      = srch_head.line[5:0];
    q_hi_p1   = q_hi + 26'd1;
    q_hi_m1   = q_hi - 26'd1;
    q_t_cut   = srch_head.t_dem - {8'b0, srch_head.lat};
    for (int w = 0; w < HWAYS; w++) begin
      /* verilator lint_off UNUSEDSIGNAL */
      logic [19:0] age, age2;
      /* verilator lint_on UNUSEDSIGNAL */
      hist_e_t     he;
      logic [25:0] h_hi;
      logic [5:0]  h_lo;
      logic [6:0]  dlo;
      logic        hi_eq, hi_m1, hi_p1, lo_lt, lo_gt, in_rng;
      logic [6:0]  d7;
      he    = hist_e_t'(hist_row[w * HIST_W +: HIST_W]);
      age   = srch_head.t_dem - he.t;
      age2  = q_t_cut - he.t;
      h_hi  = he.line[31:6];
      h_lo  = he.line[5:0];
      dlo   = {1'b0, q_lo} - {1'b0, h_lo};
      hi_eq = (h_hi == q_hi);
      hi_m1 = (h_hi == q_hi_m1);
      hi_p1 = (h_hi == q_hi_p1);
      lo_lt = dlo[6];
      lo_gt = !dlo[6] && (dlo[5:0] != 6'd0);
      in_rng = (hi_eq && (dlo[5:0] != 6'd0)) || (hi_m1 && lo_lt) || (hi_p1 && lo_gt);
      d7     = hi_eq ? dlo : {hi_p1, dlo[5:0]};
      w_ok[w]   = h1_go && hist_vrow[w] && (he.pc == srch_head.pc) &&
                  !age[19] && !age2[19] && in_rng;
      w_d[w]    = $signed(d7);
    end
  end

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

  // ---------------- 2. pf_issue + pf_lat + infl CAM lookups (with LATEFIX: pfi matches both pf & demand fills)
  // ----------------
  logic [PFI_N-1:0]  pfi_hit_iss, pfi_hit_iss_oh, pfi_inv_oh, pfi_hit_fill, pfi_hit_fill_oh;
  logic              pfi_iss_any, pfi_inv_any, pfi_fill_any;
  logic [3:0]        pfi_iss_idx, pfi_inv_idx, pfi_fill_idx;
  logic [19:0]       pfi_t_fill, pfi_fill_diff;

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
  ttg_onehot_to_idx #(.N(PFI_N), .IDXW(4)) u_pfi_fl_i (.onehot(pfi_hit_fill_oh), .idx(pfi_fill_idx));

  logic [11:0]       pf_fill_lat;
  logic [PFL_N-1:0]  pfl_hit_wr, pfl_hit_wr_oh, pfl_hit_rd, pfl_hit_rd_oh;
  logic              pfl_wr_any, pfl_rd_any;
  logic [5:0]        pfl_wr_idx, pfl_rd_idx;
  logic [11:0]       pfl_rd_lat;

  always_comb begin
    pfi_t_fill    = pfi_t_q[pfi_fill_idx];
    pfi_fill_diff = cyc_q - pfi_t_fill;
    pf_fill_lat   = clamp12(pfi_fill_diff);
    for (int k = 0; k < PFL_N; k++) begin
      pfl_hit_wr[k] = fill_is_pf && pfi_fill_any && pfl_v_q[k] && (pfl_line_q[k] == fill_pline);
      pfl_hit_rd[k] = trn_v && !trn_miss && pfl_v_q[k] && (pfl_line_q[k] == trn_pline);
    end
  end
  ttg_first_set #(.N(PFL_N)) u_pfl_wr (.req(pfl_hit_wr), .onehot(pfl_hit_wr_oh), .any(pfl_wr_any));
  ttg_onehot_to_idx #(.N(PFL_N), .IDXW(6)) u_pfl_wr_i (.onehot(pfl_hit_wr_oh), .idx(pfl_wr_idx));
  ttg_first_set #(.N(PFL_N)) u_pfl_rd (.req(pfl_hit_rd), .onehot(pfl_hit_rd_oh), .any(pfl_rd_any));
  ttg_onehot_to_idx #(.N(PFL_N), .IDXW(6)) u_pfl_rd_i (.onehot(pfl_hit_rd_oh), .idx(pfl_rd_idx));
  ttg_onehot_mux #(.N(PFL_N), .W(12)) u_pfl_rd_lat (.sel(pfl_hit_rd_oh), .data(pfl_lat_q), .out(pfl_rd_lat));

  // ---------------- 3. infl demand fill CAM + miss insert + history dedup ----------------
  logic [INFL_N-1:0] infl_hit_fl, infl_hit_fl_oh, infl_v_post_fl;
  logic              infl_fl_any, infl_have_trn, hist_dup;
  logic [3:0]        infl_fl_idx;
  srch_e_t           srch_fl, srch_ph;

  always_comb begin
    for (int i = 0; i < INFL_N; i++) begin
      infl_hit_fl[i] = fill_valid && !fill_is_pf && infl_v_q[i] && (infl_q[i].pline == fill_pline);
    end
  end
  ttg_first_set #(.N(INFL_N)) u_infl_fl (.req(infl_hit_fl), .onehot(infl_hit_fl_oh), .any(infl_fl_any));
  ttg_onehot_to_idx #(.N(INFL_N), .IDXW(4)) u_infl_fl_i (.onehot(infl_hit_fl_oh), .idx(infl_fl_idx));

  logic [11:0]       dem_lat, fl_lat;
  logic              use_pfi_lat;
  logic              lat_fb_v_q;
  logic [31:0]       lat_fb_pc_q;
  logic [11:0]       lat_fb_lat_q;

  assign lat_fb_v   = lat_fb_v_q;
  assign lat_fb_pc  = lat_fb_pc_q;
  assign lat_fb_lat = lat_fb_lat_q;

  always_comb begin
    infl_v_post_fl = infl_v_q & ~infl_hit_fl_oh;
    infl_have_trn = 1'b0;
    for (int i = 0; i < INFL_N; i++) begin
      if (infl_v_post_fl[i] && (infl_q[i].pline == trn_pline)) infl_have_trn = 1'b1;
    end
    hist_dup = 1'b0;
    for (int w = 0; w < HWAYS; w++) begin
      /* verilator lint_off UNUSEDSIGNAL */
      hist_e_t he;
      /* verilator lint_on UNUSEDSIGNAL */
      he = hist_e_t'(hist_row[w * HIST_W +: HIST_W]);
      if (hist_vrow[w] && (he.pc == trn_pc) && (he.line == trn_vline)) hist_dup = 1'b1;
    end
    dem_lat     = clamp12(cyc_q - infl_q[infl_fl_idx].t);
    use_pfi_lat = pfi_fill_any && (pfi_fill_diff <= 20'd4000) && (pf_fill_lat > dem_lat);
    fl_lat      = use_pfi_lat ? pf_fill_lat : dem_lat;
    srch_fl     = '{pc: infl_q[infl_fl_idx].pc, line: infl_q[infl_fl_idx].vline,
                    t_dem: infl_q[infl_fl_idx].t, lat: fl_lat};
    srch_ph     = '{pc: trn_pc, line: trn_vline, t_dem: cyc_q, lat: pfl_rd_lat};
  end

  // ---------------- 4. srchq ring buffer control (pop 1, push fill search, push pf_hit search) ----------------
  logic [2:0] srchq_n_pop, srchq_n_fl, srchq_n_d;
  logic       push_fl, push_ph;
  logic [1:0] srchq_head_d, srchq_tail_fl, srchq_tail_d;

  always_comb begin
    srchq_n_pop   = srchq_n_q - (h1_go ? 3'd1 : 3'd0);
    srchq_head_d  = srchq_head_q + (h1_go ? 2'd1 : 2'd0);
    push_fl       = infl_fl_any && (srchq_n_pop < 3'(SRCHQ_N));
    srchq_n_fl    = srchq_n_pop + (push_fl ? 3'd1 : 3'd0);
    srchq_tail_fl = srchq_tail_q + (push_fl ? 2'd1 : 2'd0);
    push_ph       = pfl_rd_any && (srchq_n_fl < 3'(SRCHQ_N));
    srchq_n_d     = srchq_n_fl + (push_ph ? 3'd1 : 3'd0);
    srchq_tail_d  = srchq_tail_fl + (push_ph ? 2'd1 : 2'd0);
  end

  // ---------------- 5. Registers ----------------
  hist_e_t new_he;
  assign new_he = '{pc: trn_pc, line: trn_vline, t: cyc_q};

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      hist_v_q     <= '0;
      hptr_q       <= '0;
      infl_v_q     <= '0;
      infl_ptr_q   <= '0;
      pfi_v_q      <= '0;
      pfi_ptr_q    <= '0;
      pfl_v_q      <= '0;
      pfl_ptr_q    <= '0;
      srchq_head_q <= '0;
      srchq_tail_q <= '0;
      srchq_n_q    <= '0;
      h1_v_q       <= 1'b0;
      h1_pc_q      <= '0;
      h1_ok_q      <= '0;
      for (int w = 0; w < HWAYS; w++) h1_d_q[w] <= '0;
      lat_fb_v_q   <= 1'b0;
      lat_fb_pc_q  <= '0;
      lat_fb_lat_q <= '0;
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
      if (pfi_fill_any) pfi_v_q[pfi_fill_idx] <= 1'b0;

      // pfl update (only on prefetch fills)
      if (fill_is_pf && pfi_fill_any) begin
        if (pfl_wr_any) begin
          pfl_lat_q[pfl_wr_idx] <= pf_fill_lat;
        end else begin
          pfl_v_q[pfl_ptr_q]    <= 1'b1;
          pfl_line_q[pfl_ptr_q] <= fill_pline;
          pfl_lat_q[pfl_ptr_q]  <= pf_fill_lat;
          pfl_ptr_q             <= pfl_ptr_q + 6'd1;
        end
      end
      if (pfl_rd_any) pfl_v_q[pfl_rd_idx] <= 1'b0;

      // Shared latency feedback register (demand fill > pf_hit)
      if (infl_fl_any) begin
        lat_fb_v_q   <= 1'b1;
        lat_fb_pc_q  <= infl_q[infl_fl_idx].pc;
        lat_fb_lat_q <= fl_lat;
      end else if (pfl_rd_any) begin
        lat_fb_v_q   <= 1'b1;
        lat_fb_pc_q  <= trn_pc;
        lat_fb_lat_q <= pfl_rd_lat;
      end else begin
        lat_fb_v_q   <= 1'b0;
        lat_fb_pc_q  <= '0;
        lat_fb_lat_q <= '0;
      end

      // infl update
      if (infl_fl_any) infl_v_q[infl_fl_idx] <= 1'b0;
      if (trn_v && trn_miss && !infl_have_trn) begin
        infl_v_q[infl_ptr_q] <= 1'b1;
        infl_q[infl_ptr_q]   <= '{pline: trn_pline, vline: trn_vline, pc: trn_pc, t: cyc_q};
        infl_ptr_q           <= infl_ptr_q + 4'd1;
      end

      // hist record (set-wide dedup)
      if (trn_v && !hist_dup) begin
        hist_v_q[tset][hptr_q[tset]] <= 1'b1;
        for (int w = 0; w < HWAYS; w++) begin
          if (hptr_q[tset] == 4'(w)) hist_q[tset][w * HIST_W +: HIST_W] <= new_he;
        end
        hptr_q[tset]                 <= hptr_q[tset] + 4'd1;
      end

      // srchq ring buffer & H1 pipeline update
      srchq_head_q <= srchq_head_d;
      srchq_tail_q <= srchq_tail_d;
      srchq_n_q    <= srchq_n_d;
      if (push_fl) srchq_q[srchq_tail_q]  <= srch_fl;
      if (push_ph) srchq_q[srchq_tail_fl] <= srch_ph;
      h1_v_q  <= h1_go;
      h1_pc_q <= srch_head.pc;
      h1_ok_q <= w_ok;
      for (int w = 0; w < HWAYS; w++) h1_d_q[w] <= w_d[w];
    end
  end
endmodule

`default_nettype wire
