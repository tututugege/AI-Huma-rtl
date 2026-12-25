`default_nettype none
// Ref: MemSubSystem/include/DataPrefetcher.h  BertiHw (tab[16] x dl[16], 4-bit exact LRU, parallel hit + 2 allocs)
// Per-PC delta table of hardware Berti: 16 fully-associative PC entries x 16 delta slots.
// Accepts 1 search update/cycle and serves 1 trigger read/cycle (forwarding the post-search entry for exact match).
module dcache_pf_berti_tab (
  input  logic               clk,
  input  logic               rst_n,
  // search update (1/cycle from dcache_pf_berti_hist)
  input  logic               srch_v,
  input  logic [31:0]        srch_pc,
  input  logic [15:0]        srch_uniq,
  input  logic signed [6:0]  srch_d [16],
  // trigger read (1/cycle from trn_q[0], sees post-search table)
  input  logic               trig_v,
  input  logic [31:0]        trig_pc,
  output logic               tab_busy,
  output logic               trig_go,
  output logic [15:0]        trig_mask,
  output logic signed [6:0]  trig_d   [16],
  output logic [1:0]         trig_st  [16],
  output logic [4:0]         trig_cov [16]
);
  localparam int DPCS    = 16;
  localparam int DDELTAS = 16;
  localparam int ROUND   = 16;
  localparam int HI_COV  = 11;
  localparam int LO_COV  = 6;

  typedef struct packed {
    logic              v;
    logic signed [6:0] d;
    logic [4:0]        cov;
    logic [4:0]        last_cov;
    logic [1:0]        st;
  } dl_t;

  localparam int DL_W = $bits(dl_t);

  // ---------------- state ----------------
  logic [DPCS-1:0]           pc_v_q;
  logic [31:0]               pc_q   [DPCS];
  logic [4:0]                cnt_q  [DPCS];
  logic [3:0]                lru_q  [DPCS];
  logic [DDELTAS*DL_W-1:0]   dl_q   [DPCS];

  // ---------------- 1. Search PC lookup / victim selection ----------------
  logic [DPCS-1:0]  hit_vec, hit_oh, inv_oh, lru_vec, lru_oh;
  logic             hit_any, inv_any, lru_any, srch_do;
  logic [3:0]       hit_idx, inv_idx, lru_idx, upd_idx, old_lru;

  always_comb begin
    for (int i = 0; i < DPCS; i++) begin
      hit_vec[i] = pc_v_q[i] && (pc_q[i] == srch_pc);
      lru_vec[i] = (lru_q[i] == 4'd15);
    end
  end
  ttg_first_set #(.N(DPCS)) u_hit (.req(hit_vec), .onehot(hit_oh), .any(hit_any));
  ttg_first_set #(.N(DPCS)) u_inv (.req(~pc_v_q), .onehot(inv_oh), .any(inv_any));
  ttg_first_set #(.N(DPCS)) u_lru (.req(lru_vec), .onehot(lru_oh), .any(lru_any));
  ttg_onehot_to_idx #(.N(DPCS), .IDXW(4)) u_hit_i (.onehot(hit_oh), .idx(hit_idx));
  ttg_onehot_to_idx #(.N(DPCS), .IDXW(4)) u_inv_i (.onehot(inv_oh), .idx(inv_idx));
  ttg_onehot_to_idx #(.N(DPCS), .IDXW(4)) u_lru_i (.onehot(lru_oh), .idx(lru_idx));

  logic unused_lru_any;
  assign unused_lru_any = lru_any;

  always_comb begin
    srch_do = srch_v && (hit_any || (|srch_uniq));
    upd_idx = hit_any ? hit_idx : (inv_any ? inv_idx : lru_idx);
    old_lru = hit_any ? lru_q[hit_idx] : 4'd15;
  end

  // ---------------- 2. Parallel hit-increment on selected PC entry ----------------
  // Read cur_dl directly via hit_oh (skips inv/lru/upd_idx dependency!)
  dl_t              cur_dl [DDELTAS];
  dl_t              hit_dl [DDELTAS];
  logic [15:0]      matched_w, unm_w;
  logic [15:0]      unm0_oh, unm1_oh;
  logic             unm0_any, unm1_any;
  logic [3:0]       unm0_idx, unm1_idx;

  logic [DDELTAS*DL_W-1:0] cur_dl_row;
  ttg_onehot_mux #(.N(DPCS), .W(DDELTAS * DL_W)) u_dl_rd (.sel(hit_oh), .data(dl_q), .out(cur_dl_row));
  for (genvar m = 0; m < DDELTAS; m++) begin : g_cur_dl
    assign cur_dl[m] = dl_t'(cur_dl_row[m * DL_W +: DL_W]);
  end

  // ---------------- Stage T1a -> T1b pipeline register (breaks PC CAM + cur_dl read from 16x16 match + pick_k)
  // ----------------
  logic              t1a_v_q;
  logic [31:0]       t1a_pc_q;
  logic [3:0]        t1a_upd_idx_q, t1a_old_lru_q;
  logic [4:0]        t1a_cnt_q;
  dl_t               t1a_cur_dl_q [DDELTAS];
  logic [15:0]       t1a_uniq_q;
  logic signed [6:0] t1a_srch_d_q [16];

  assign tab_busy = t1a_v_q;

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      t1a_v_q <= 1'b0;
    end else begin
      t1a_v_q       <= srch_do;
      t1a_pc_q      <= srch_pc;
      t1a_upd_idx_q <= upd_idx;
      t1a_old_lru_q <= old_lru;
      t1a_cnt_q     <= hit_any ? cnt_q[hit_idx] : 5'd0;
      t1a_uniq_q    <= srch_uniq;
      for (int m = 0; m < DDELTAS; m++) t1a_cur_dl_q[m] <= cur_dl[m];
      for (int w = 0; w < 16; w++)      t1a_srch_d_q[w] <= srch_d[w];
    end
  end

  always_comb begin
    matched_w = '0;
    for (int m = 0; m < DDELTAS; m++) begin
      logic hit_m;
      hit_m = 1'b0;
      for (int w = 0; w < 16; w++) begin
        if (t1a_cur_dl_q[m].v && t1a_uniq_q[w] && (t1a_srch_d_q[w] == t1a_cur_dl_q[m].d)) begin
          hit_m = 1'b1;
          matched_w[w] = 1'b1;
        end
      end
      hit_dl[m] = t1a_cur_dl_q[m];
      if (hit_m) hit_dl[m].cov = t1a_cur_dl_q[m].cov + 5'd1;
    end
    unm_w = t1a_uniq_q & ~matched_w;
  end

  logic [15:0] unm_oh [2];
  logic [1:0]  unm_any;
  ttg_pick_k #(.N(16), .K(2)) u_unm_pk (.req(unm_w), .pick_oh(unm_oh), .valid(unm_any));
  assign unm0_oh  = unm_oh[0];
  assign unm1_oh  = unm_oh[1];
  assign unm0_any = unm_any[0];
  assign unm1_any = unm_any[1];
  ttg_onehot_to_idx #(.N(16), .IDXW(4)) u_u0_i (.onehot(unm0_oh), .idx(unm0_idx));
  ttg_onehot_to_idx #(.N(16), .IDXW(4)) u_u1_i (.onehot(unm1_oh), .idx(unm1_idx));

  // ---------------- Stage T1b -> T2 pipeline register (breaks 16x16 match + pick_k from Top-2 + write)
  // ----------------
  logic              t1_v_q;
  logic [31:0]       t1_pc_q;
  logic [DPCS-1:0]   t1_upd_oh_q;
  logic [3:0]        t1_old_lru_q;
  logic [4:0]        t1_cnt_q;
  dl_t               t1_hit_dl_q [DDELTAS];
  logic              t1_unm0_any_q, t1_unm1_any_q;
  logic signed [6:0] t1_unm0_d_q, t1_unm1_d_q;

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      t1_v_q <= 1'b0;
    end else begin
      t1_v_q        <= t1a_v_q;
      t1_pc_q       <= t1a_pc_q;
      t1_upd_oh_q   <= DPCS'(1) << t1a_upd_idx_q;
      t1_old_lru_q  <= t1a_old_lru_q;
      t1_cnt_q      <= t1a_cnt_q;
      t1_unm0_any_q <= unm0_any;
      t1_unm1_any_q <= unm1_any;
      t1_unm0_d_q   <= t1a_srch_d_q[unm0_idx];
      t1_unm1_d_q   <= t1a_srch_d_q[unm1_idx];
      for (int m = 0; m < DDELTAS; m++) t1_hit_dl_q[m] <= hit_dl[m];
    end
  end

  // ---------------- 3. Stage T2: 1-stage 16x16 pairwise tournament + insert up to 2 unmatched deltas
  // ----------------
  logic [DDELTAS-1:0] dl_inv_vec;
  logic [DDELTAS-1:0] inv_pk_oh [2];
  logic [1:0]         inv_pk_v;

  always_comb begin
    for (int m = 0; m < DDELTAS; m++) dl_inv_vec[m] = !t1_hit_dl_q[m].v;
  end
  ttg_pick_k #(.N(DDELTAS), .K(2)) u_dl_inv_pk (.req(dl_inv_vec), .pick_oh(inv_pk_oh), .valid(inv_pk_v));

  dl_t        upd_dl [DDELTAS];
  logic [4:0] upd_cnt;

  always_comb begin
    logic [DDELTAS-1:0] elig, cov_eq0, cov_eq1;
    logic [DDELTAS-1:0] lost_to [DDELTAS];
    logic [DDELTAS-1:0] m0_oh, m1_oh, s0_oh, c_old_oh, s0_gt_mask, s1_oh;
    logic               m0_any, s0_v, c_old_lt_cnew, do_ins0, do_ins1, round_end;
    logic [4:0]         next_cnt;
    dl_t                ins0_dl, ins1_dl;
    dl_t                kept_dl [DDELTAS];

    for (int m = 0; m < DDELTAS; m++) begin
      elig[m]    = t1_hit_dl_q[m].v && (t1_hit_dl_q[m].st == 2'd0);
      cov_eq0[m] = (t1_hit_dl_q[m].cov == 5'd0);
      cov_eq1[m] = (t1_hit_dl_q[m].cov == 5'd1);
    end

    // Strict total-order 16x16 upper-triangular pairwise tournament on 5-bit cov (ties broken by i < j):
    // For i < j: i beats j iff cov[i] <= cov[j], else j beats i.
    for (int i = 0; i < DDELTAS; i++) lost_to[i] = '0;
    for (int i = 0; i < DDELTAS; i++) begin
      for (int j = i + 1; j < DDELTAS; j++) begin
        logic i_le_j;
        i_le_j        = (t1_hit_dl_q[i].cov <= t1_hit_dl_q[j].cov);
        lost_to[i][j] = elig[j] && !i_le_j;
        lost_to[j][i] = elig[i] &&  i_le_j;
      end
    end

    // 1st minimum (m0_oh) and 2nd minimum (m1_oh) directly as 16-bit one-hot masks
    for (int i = 0; i < DDELTAS; i++) begin
      m0_oh[i] = elig[i] && !(|lost_to[i]);
    end
    for (int i = 0; i < DDELTAS; i++) begin
      m1_oh[i] = elig[i] && !m0_oh[i] && !(|(lost_to[i] & ~m0_oh));
    end

    m0_any   = |elig;
    s0_v     = inv_pk_v[0] || m0_any;
    s0_oh    = inv_pk_v[0] ? inv_pk_oh[0] : m0_oh;
    c_old_oh = inv_pk_v[0] ? m0_oh        : m1_oh;

    // s0_gt_mask[m] == 1 iff m < idx(s0_oh), evaluating cand_lt(c_old, c_new={v:1, cov:1, idx:s0})
    s0_gt_mask = '0;
    for (int m = 0; m < DDELTAS - 1; m++) begin
      for (int k = m + 1; k < DDELTAS; k++) begin
        if (s0_oh[k]) s0_gt_mask[m] = 1'b1;
      end
    end
    c_old_lt_cnew = |(c_old_oh & (cov_eq0 | (cov_eq1 & s0_gt_mask)));

    s1_oh   = inv_pk_v[1] ? inv_pk_oh[1] : (c_old_lt_cnew ? c_old_oh : s0_oh);
    do_ins0 = t1_unm0_any_q && s0_v;
    do_ins1 = t1_unm1_any_q && s0_v;

    // Pre-apply round-end settlement on pure FFs in parallel with tournament selection
    next_cnt  = t1_cnt_q + 5'd1;
    round_end = (next_cnt >= 5'(ROUND));
    upd_cnt   = round_end ? 5'd0 : next_cnt;

    ins0_dl = '{v: 1'b1, d: t1_unm0_d_q, cov: round_end ? 5'd0 : 5'd1,
                last_cov: round_end ? 5'd1 : 5'd0, st: 2'd0};
    ins1_dl = '{v: 1'b1, d: t1_unm1_d_q, cov: round_end ? 5'd0 : 5'd1,
                last_cov: round_end ? 5'd1 : 5'd0, st: 2'd0};
    for (int m = 0; m < DDELTAS; m++) begin
      kept_dl[m] = t1_hit_dl_q[m];
      if (round_end && t1_hit_dl_q[m].v) begin
        kept_dl[m].st       = (t1_hit_dl_q[m].cov >= 5'(HI_COV)) ? 2'd1 :
                              (t1_hit_dl_q[m].cov >= 5'(LO_COV)) ? 2'd2 : 2'd0;
        kept_dl[m].last_cov = t1_hit_dl_q[m].cov;
        kept_dl[m].cov      = 5'd0;
      end
      if (do_ins1 && s1_oh[m])      upd_dl[m] = ins1_dl;
      else if (do_ins0 && s0_oh[m]) upd_dl[m] = ins0_dl;
      else                          upd_dl[m] = kept_dl[m];
    end
  end

  // ---------------- 4. Trigger read (decoupled from search update: reads registered table directly!) ----------------
  logic [DPCS-1:0]  t_hit_vec, t_hit_oh;
  logic             t_hit_any;
  logic [3:0]       t_hit_idx;

  always_comb begin
    for (int i = 0; i < DPCS; i++) begin
      t_hit_vec[i] = trig_v && pc_v_q[i] && (pc_q[i] == trig_pc);
    end
  end
  ttg_first_set #(.N(DPCS)) u_thit (.req(t_hit_vec), .onehot(t_hit_oh), .any(t_hit_any));
  ttg_onehot_to_idx #(.N(DPCS), .IDXW(4)) u_thit_i (.onehot(t_hit_oh), .idx(t_hit_idx));

  always_comb begin
    logic [DDELTAS*DL_W-1:0] t_row;
    t_row     = dl_q[t_hit_idx];
    trig_mask = '0;
    for (int m = 0; m < DDELTAS; m++) begin
      /* verilator lint_off UNUSEDSIGNAL */
      dl_t de;
      /* verilator lint_on UNUSEDSIGNAL */
      de           = dl_t'(t_row[m * DL_W +: DL_W]);
      trig_mask[m] = t_hit_any && de.v && (de.st != 2'd0);
      trig_d[m]    = de.d;
      trig_st[m]   = de.st;
      trig_cov[m]  = de.last_cov;
    end
    trig_go = t_hit_any && (|trig_mask);
  end

  // ---------------- 5. Registers ----------------
  always_ff @(posedge clk) begin
    if (!rst_n) begin
      pc_v_q <= '0;
      for (int i = 0; i < DPCS; i++) begin
        cnt_q[i] <= '0;
        lru_q[i] <= 4'(i);
      end
    end else if (t1_v_q) begin
      for (int i = 0; i < DPCS; i++) begin
        if (t1_upd_oh_q[i]) begin
          pc_v_q[i] <= 1'b1;
          pc_q[i]   <= t1_pc_q;
          cnt_q[i]  <= upd_cnt;
          for (int m = 0; m < DDELTAS; m++) dl_q[i][m * DL_W +: DL_W] <= upd_dl[m];
          lru_q[i]  <= 4'd0;
        end else if (pc_v_q[i] && (lru_q[i] < t1_old_lru_q)) begin
          lru_q[i]  <= lru_q[i] + 4'd1;
        end
      end
    end
  end

`ifndef SYNTHESIS
  assert property (@(posedge clk) disable iff (!rst_n) t1_v_q |-> $onehot(t1_upd_oh_q));
`endif
endmodule

`default_nettype wire
