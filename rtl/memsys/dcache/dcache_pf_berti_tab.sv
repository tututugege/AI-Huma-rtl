`default_nettype none
// Ref: MemSubSystem/include/BertiHw.h  BertiHw (16x4w set-assoc tab[64] x dl[8], 3b Tree-PLRU, 27b tag)
// Per-PC delta table of hardware Berti: 16 sets x 4 ways (64 entries) x 8 delta slots, invertible RVC XOR hash.
// Accepts 1 search update/cycle (T1a -> T1b -> T2) and serves 1 trigger read/cycle (4-way tag compare).
module dcache_pf_berti_tab
  import ttg_cfg_pkg::PF_BERTI_SETS, ttg_cfg_pkg::PF_BERTI_WAYS, ttg_cfg_pkg::PF_BERTI_DDELTAS;
  import ttg_util_pkg::ttg_plru4_touch, ttg_util_pkg::ttg_plru4_victim;
(
  input  logic                               clk,
  input  logic                               rst_n,
  // search update (1/cycle from dcache_pf_berti_hist)
  input  logic                               srch_v,
  input  logic [31:0]                        srch_pc,
  input  logic [15:0]                        srch_uniq,
  input  logic signed [6:0]                  srch_d [16],
  // trigger read (1/cycle from trn_q[0], reads registered table directly)
  input  logic                               trig_v,
  input  logic [31:0]                        trig_pc,
  output logic                               tab_busy,
  output logic                               trig_go,
  output logic [PF_BERTI_DDELTAS-1:0]        trig_mask,
  output logic signed [6:0]                  trig_d   [PF_BERTI_DDELTAS],
  output logic [1:0]                         trig_st  [PF_BERTI_DDELTAS],
  output logic [4:0]                         trig_cov [PF_BERTI_DDELTAS]
);
  localparam int SETS    = PF_BERTI_SETS;    // 16
  localparam int WAYS    = PF_BERTI_WAYS;    // 4
  localparam int DPCS    = SETS * WAYS;      // 64
  localparam int DDELTAS = PF_BERTI_DDELTAS; // 8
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

  localparam int DL_W = $bits(dl_t); // 20

  function automatic logic [3:0] tab_set(input logic [8:1] pc8);
    return pc8[4:1] ^ pc8[8:5];
  endfunction

  // ---------------- state (compact non-reset payload FF: 64 x 160b dl_q + 64 x 27b pc_tag_q) ----------------
  logic [DPCS-1:0]         pc_v_q;
  logic [26:0]             pc_tag_q [DPCS];
  logic [4:0]              cnt_q    [DPCS];
  logic [2:0]              plru_q   [SETS];
  logic [DDELTAS*DL_W-1:0] dl_q     [DPCS];

  // ---------------- 1. Search PC 4-way set-assoc lookup / Tree-PLRU victim selection ----------------
  logic [3:0]              s_set;
  logic [26:0]             s_tag;
  logic [WAYS-1:0]         hit_vec, hit_oh, inv_vec, inv_oh;
  logic                    hit_any, inv_any, srch_do;
  logic [1:0]              hit_way, inv_way, vic_way, upd_way;
  logic [5:0]              upd_idx;
  logic [DDELTAS*DL_W-1:0] set_dl_rows [WAYS];
  logic [DDELTAS*DL_W-1:0] cur_dl_row;
  dl_t                     cur_dl [DDELTAS];

  assign s_set = tab_set(srch_pc[8:1]);
  assign s_tag = srch_pc[31:5];

  always_comb begin
    for (int w = 0; w < WAYS; w++) begin
      logic [5:0] idx;
      idx            = {s_set, 2'(w)};
      hit_vec[w]     = pc_v_q[idx] && (pc_tag_q[idx] == s_tag);
      inv_vec[w]     = !pc_v_q[idx];
      set_dl_rows[w] = dl_q[idx];
    end
  end
  ttg_first_set #(.N(WAYS)) u_hit (.req(hit_vec), .onehot(hit_oh), .any(hit_any));
  ttg_first_set #(.N(WAYS)) u_inv (.req(inv_vec), .onehot(inv_oh), .any(inv_any));
  ttg_onehot_to_idx #(.N(WAYS), .IDXW(2)) u_hit_i (.onehot(hit_oh), .idx(hit_way));
  ttg_onehot_to_idx #(.N(WAYS), .IDXW(2)) u_inv_i (.onehot(inv_oh), .idx(inv_way));

  always_comb begin
    srch_do = srch_v && (hit_any || (|srch_uniq));
    vic_way = inv_any ? inv_way : ttg_plru4_victim(plru_q[s_set]);
    upd_way = hit_any ? hit_way : vic_way;
    upd_idx = {s_set, upd_way};
  end

  ttg_onehot_mux #(.N(WAYS), .W(DDELTAS * DL_W)) u_dl_rd (.sel(hit_oh), .data(set_dl_rows), .out(cur_dl_row));
  for (genvar m = 0; m < DDELTAS; m++) begin : g_cur_dl
    assign cur_dl[m] = dl_t'(cur_dl_row[m * DL_W +: DL_W]);
  end

  // ---------------- Stage T1a -> T1b pipeline register ----------------
  logic              t1a_v_q;
  logic [26:0]       t1a_tag_q;
  logic [5:0]        t1a_upd_idx_q;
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
      t1a_tag_q     <= s_tag;
      t1a_upd_idx_q <= upd_idx;
      t1a_cnt_q     <= hit_any ? cnt_q[{s_set, hit_way}] : 5'd0;
      t1a_uniq_q    <= srch_uniq;
      for (int m = 0; m < DDELTAS; m++) t1a_cur_dl_q[m] <= cur_dl[m];
      for (int w = 0; w < 16; w++)      t1a_srch_d_q[w] <= srch_d[w];
    end
  end

  // ---------------- 2. Stage T1b: parallel 8x16 hit-increment + pick 2 unmatched ----------------
  dl_t         hit_dl [DDELTAS];
  logic [15:0] matched_w, unm_w;
  logic [15:0] unm_oh [2];
  logic [1:0]  unm_any;
  logic [3:0]  unm0_idx, unm1_idx;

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

  ttg_pick_k #(.N(16), .K(2)) u_unm_pk (.req(unm_w), .pick_oh(unm_oh), .valid(unm_any));
  ttg_onehot_to_idx #(.N(16), .IDXW(4)) u_u0_i (.onehot(unm_oh[0]), .idx(unm0_idx));
  ttg_onehot_to_idx #(.N(16), .IDXW(4)) u_u1_i (.onehot(unm_oh[1]), .idx(unm1_idx));

  // ---------------- Stage T1b -> T2 pipeline register ----------------
  logic              t1_v_q;
  logic [26:0]       t1_tag_q;
  logic [5:0]        t1_upd_idx_q;
  logic [DPCS-1:0]   t1_upd_oh_q;
  logic [4:0]        t1_cnt_q;
  dl_t               t1_hit_dl_q [DDELTAS];
  logic              t1_unm0_any_q, t1_unm1_any_q;
  logic signed [6:0] t1_unm0_d_q, t1_unm1_d_q;

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      t1_v_q <= 1'b0;
    end else begin
      t1_v_q        <= t1a_v_q;
      t1_tag_q      <= t1a_tag_q;
      t1_upd_idx_q  <= t1a_upd_idx_q;
      t1_upd_oh_q   <= DPCS'(1) << t1a_upd_idx_q;
      t1_cnt_q      <= t1a_cnt_q;
      t1_unm0_any_q <= unm_any[0];
      t1_unm1_any_q <= unm_any[1];
      t1_unm0_d_q   <= t1a_srch_d_q[unm0_idx];
      t1_unm1_d_q   <= t1a_srch_d_q[unm1_idx];
      for (int m = 0; m < DDELTAS; m++) t1_hit_dl_q[m] <= hit_dl[m];
    end
  end

  // ---------------- 3. Stage T2: 1-stage 8x8 pairwise tournament + insert up to 2 unmatched deltas ----------------
  logic [DDELTAS-1:0] dl_inv_vec;
  logic [DDELTAS-1:0] inv_pk_oh [2];
  logic [1:0]         inv_pk_v;

  always_comb begin
    for (int m = 0; m < DDELTAS; m++) dl_inv_vec[m] = !t1_hit_dl_q[m].v;
  end
  ttg_pick_k #(.N(DDELTAS), .K(2)) u_dl_inv_pk (.req(dl_inv_vec), .pick_oh(inv_pk_oh), .valid(inv_pk_v));

  function automatic logic exactly_one_8(input logic [7:0] v);
    logic lo_any, hi_any, lo01, lo23, hi01, hi23, lo_ge2, hi_ge2, lo_one, hi_one;
    lo_any = |v[3:0];
    hi_any = |v[7:4];
    lo01   = v[0] | v[1];
    lo23   = v[2] | v[3];
    hi01   = v[4] | v[5];
    hi23   = v[6] | v[7];
    lo_ge2 = (v[0] & v[1]) | (v[2] & v[3]) | (lo01 & lo23);
    hi_ge2 = (v[4] & v[5]) | (v[6] & v[7]) | (hi01 & hi23);
    lo_one = lo_any & ~lo_ge2;
    hi_one = hi_any & ~hi_ge2;
    return (lo_one & ~hi_any) | (hi_one & ~lo_any);
  endfunction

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

    // Strict total-order 8x8 upper-triangular pairwise tournament on 5-bit cov (ties broken by i < j):
    // rank-0 (m0_oh) loses to 0 elements; rank-1 (m1_oh) loses to exactly 1 element (parallel with m0_oh!)
    for (int i = 0; i < DDELTAS; i++) lost_to[i] = '0;
    for (int i = 0; i < DDELTAS; i++) begin
      for (int j = i + 1; j < DDELTAS; j++) begin
        logic i_le_j;
        i_le_j        = (t1_hit_dl_q[i].cov <= t1_hit_dl_q[j].cov);
        lost_to[i][j] = elig[j] && !i_le_j;
        lost_to[j][i] = elig[i] &&  i_le_j;
      end
    end

    for (int i = 0; i < DDELTAS; i++) begin
      m0_oh[i] = elig[i] && !(|lost_to[i]);
      m1_oh[i] = elig[i] && exactly_one_8(lost_to[i]);
    end

    m0_any   = |elig;
    s0_v     = inv_pk_v[0] || m0_any;
    s0_oh    = inv_pk_v[0] ? inv_pk_oh[0] : m0_oh;
    c_old_oh = inv_pk_v[0] ? m0_oh        : m1_oh;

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

  // ---------------- 4. Trigger read (4-way set-assoc tag compare, decoupled from search update) ----------------
  logic [3:0]      t_set;
  logic [26:0]     t_tag;
  logic [WAYS-1:0] t_hit_vec, t_hit_oh;
  logic            t_hit_any;
  logic [1:0]      t_hit_way;

  assign t_set = tab_set(trig_pc[8:1]);
  assign t_tag = trig_pc[31:5];

  always_comb begin
    for (int w = 0; w < WAYS; w++) begin
      logic [5:0] idx;
      idx          = {t_set, 2'(w)};
      t_hit_vec[w] = trig_v && pc_v_q[idx] && (pc_tag_q[idx] == t_tag);
    end
  end
  ttg_first_set #(.N(WAYS)) u_thit (.req(t_hit_vec), .onehot(t_hit_oh), .any(t_hit_any));
  ttg_onehot_to_idx #(.N(WAYS), .IDXW(2)) u_thit_i (.onehot(t_hit_oh), .idx(t_hit_way));

  always_comb begin
    logic [DDELTAS*DL_W-1:0] t_row;
    t_row     = dl_q[{t_set, t_hit_way}];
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
      for (int s = 0; s < SETS; s++) plru_q[s] <= 3'd0;
      for (int i = 0; i < DPCS; i++) cnt_q[i]  <= 5'd0;
    end else if (t1_v_q) begin
      plru_q[t1_upd_idx_q[5:2]] <= ttg_plru4_touch(plru_q[t1_upd_idx_q[5:2]], t1_upd_idx_q[1:0]);
      for (int i = 0; i < DPCS; i++) begin
        if (t1_upd_oh_q[i]) begin
          pc_v_q[i]   <= 1'b1;
          pc_tag_q[i] <= t1_tag_q;
          cnt_q[i]    <= upd_cnt;
          for (int m = 0; m < DDELTAS; m++) dl_q[i][m * DL_W +: DL_W] <= upd_dl[m];
        end
      end
    end
  end

  logic unused_tab;
  assign unused_tab = &{1'b0, srch_pc[0], trig_pc[0]};

`ifndef SYNTHESIS
  assert property (@(posedge clk) disable iff (!rst_n) t1_v_q |-> $onehot(t1_upd_oh_q));
  assert property (@(posedge clk) disable iff (!rst_n) $onehot0({srch_v, t1a_v_q, t1_v_q}));
`endif
endmodule

`default_nettype wire
