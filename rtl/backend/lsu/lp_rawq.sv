// Ref: back-end/Lsu/LsuPipeWriteback.cpp  RealLsu::l2_decide / lsu2exe (RawQueue[64] sidecar RAW violation check)
`default_nettype none

// 64-entry decoupled sidecar RAW violation check queue:
//   - Allocates at L2a (64->4 lp_pickn on ~v_vec, or reuses owned slot on replay) when load passes an
//     unknown-address older store (cam_unk). Exports fast saturated-popcount can_spec[NLD] to lp_l2 before CAM.
//   - Runs pure FF->FF post-DTLB 18-bit hashed-PA + 8-bit byte-mask overlap check against registered sta_chk_q[NST]
//     (skipping L2a-reused slots). Splits the 64->1 8-bit age tournament tree across two pipeline registers as
//     (64->8 | FF s3_q | 8->1 | FF vio_req_q -> exu_ctrl -> ROB flush_self; W10A pure-FF output).
//   - Releases non-violated entries directly via lp_ms prefix-OR has_older_unk[snap_idx], violated entries
//     once lp_mdp consumes their training bit (!mdp_trn_keep[r]), and kills on flush / younger mispredict.
module lp_rawq
  import ttg_cfg_pkg::*;
  import lp_pkg::*;
  import ttg_util_pkg::ttg_rob_younger;
(
  input  logic                clk,
  input  logic                rst_n,
  input  logic                flush,
  input  logic                mispred,
  input  logic [ROBW-1:0]     dec_rob_idx,
  input  logic                dec_rob_flag,
  input  logic [ROBW-1:0]     rb_head_rob_idx,
  // Registered STQ views & post-DTLB STA check
  input  logic [SQW:0]        head_tag,
  input  logic                unk_any,
  input  logic [SQ-1:0]       has_older_unk,
  input  logic [NST-1:0]      sc_v,
  input  logic [SQW-1:0]      sc_rank [NST],
  /* verilator lint_off UNUSEDSIGNAL */  // only pa_h / bmask / mdp read from sta_chk_q
  input  lp_sta_chk_t         sta_chk_q [NST],
  /* verilator lint_on UNUSEDSIGNAL */
  // Registered L2a / RQ views & L2a CAM outcomes
  /* verilator lint_off UNUSEDSIGNAL */  // only relevant L2a / RQ fields read
  input  lp_pl12_t            pl12 [NLD],
  input  logic [1:0]          l2_tlb [NLD],
  input  logic [NLD-1:0]      l2_mmio,
  input  logic [PA_BITS-1:0]  l2_paddr [NLD],
  input  logic [LQ-1:0]       pipe_st,
  input  lp_ldq_t             ldq_q [LQ],
  /* verilator lint_on UNUSEDSIGNAL */
  input  logic [NLD-1:0]      cam_unk,
  input  logic [SQW:0]        cam_lo_tag [NLD],
  // Registered MDP violation training keep mask (trn_live & ~tr_oh; zero dependency on vio_new)
  input  logic [RAWQ-1:0]     mdp_trn_keep,
  // Outputs to lp_l2, lp_ldq, lp_mdp, and exu_ctrl/ROB
  output logic [NLD-1:0]      can_spec,
  output logic [RAWQW-1:0]    l2a_rawq_slot [NLD],
  output lp_rawq_t            rawq_o [RAWQ],
  output logic [RAWQ-1:0]     rawq_v_o,
  output logic [RAWQ-1:0]     vio_new,
  output lp_vio_req_t         vio_req [NST]
);

  // S3b + Bundle C F15: compress 36b PA + 2b f3 -> 18b rotated PA hash ({s3b_ppn_h9_rot, PA[11:3]}) + 8b byte mask
  // (-12 FFs/ent x 64 = -768 FFs, plus -237 FFs in sta_chk_q; overlays vio_smdp on pa_h[MDPW-1:0] when vio==1).
  typedef struct packed {
    logic                   v;
    logic [ROBW-1:0]        rob_idx;
    logic                   rob_flag;
    logic [S3B_RAWQ_HW-1:0] pa_h;     // when vio==1, low MDPW bits store vio_smdp (pa_h is never read once vio==1)
    logic [7:0]             bmask;    // pre-decoded 8-bit byte mask inside 8B doubleword
    logic [SQW-1:0]         snap_idx;
    logic                   snap_flag;
    logic [SQW:0]           spec_lo_tag;
    logic [MDPW-1:0]        mdp;
    logic                   vio;
  } rawq_ent_t;

  rawq_ent_t [RAWQ-1:0] q_q, q_d;
  logic [RAWQ-1:0] v_vec, free_vec;
  for (genvar r = 0; r < RAWQ; r++) begin : g_out
    assign rawq_o[r].v           = q_q[r].v;
    assign rawq_o[r].rob_idx     = q_q[r].rob_idx;
    assign rawq_o[r].rob_flag    = q_q[r].rob_flag;
    assign rawq_o[r].pa_h        = q_q[r].pa_h;
    assign rawq_o[r].bmask       = q_q[r].bmask;
    assign rawq_o[r].snap_idx    = q_q[r].snap_idx;
    assign rawq_o[r].snap_flag   = q_q[r].snap_flag;
    assign rawq_o[r].spec_lo_tag = q_q[r].spec_lo_tag;
    assign rawq_o[r].mdp         = q_q[r].mdp;
    assign rawq_o[r].vio         = q_q[r].vio;
    assign rawq_o[r].vio_smdp    = q_q[r].pa_h[MDPW-1:0];
    assign v_vec[r]              = q_q[r].v;
    assign rawq_v_o[r]           = q_q[r].v;
  end
  assign free_vec = ~v_vec;

  // ---- Track B: Shared 16x4 unary thermometer Kogge-Stone 64->4 picker for fast_free_v, free_oh, free_idx ----
  // Replaces BOTH 3-level 4-bit saturating adders (fc_l1/fc_l2/fc_tot) AND 4-stage serial lp_pickn(64,4)!
  function automatic logic [3:0] rq_unary4(input logic [3:0] x);
    logic p01, p23, g01, g23;
    p01 = x[0] | x[1];
    p23 = x[2] | x[3];
    g01 = x[0] & x[1];
    g23 = x[2] & x[3];
    return {g01 & g23, (g01 & p23) | (g23 & p01), g01 | g23 | (p01 & p23), p01 | p23};
  endfunction

  function automatic logic [3:0] rq_unary_add4(input logic [3:0] a, input logic [3:0] b);
    logic [3:0] c;
    c[0] = a[0] | b[0];
    c[1] = a[1] | b[1] | (a[0] & b[0]);
    c[2] = a[2] | b[2] | (a[1] & b[0]) | (a[0] & b[1]);
    c[3] = a[3] | b[3] | (a[2] & b[0]) | (a[1] & b[1]) | (a[0] & b[2]);
    return c;
  endfunction

  function automatic logic rq_unary_eq4(input logic [3:0] u, input int k);
    case (k)
      0:       return !u[0];
      1:       return u[0] && !u[1];
      2:       return u[1] && !u[2];
      3:       return u[2] && !u[3];
      default: return 1'b0;
    endcase
  endfunction

  logic [NLD-1:0]   fast_free_v;
  logic [RAWQ-1:0]  free_oh [NLD];
  logic [RAWQW-1:0] free_idx [NLD];

  if ((RAWQ == 64) && (NLD == 4)) begin : g_free_ks64
    logic [3:0]             fr_gc     [16];
    logic [15:0][3:0][3:0]  fr_loc_oh;
    logic [15:0][3:0]       fr_inc0, fr_inc1, fr_inc2, fr_inc3, fr_inc4;
    logic [3:0]             fr_pre_in [16];

    always_comb begin
      for (int g = 0; g < 16; g++) begin
        logic [3:0] x;
        logic [3:0] pre_b [4];
        x        = free_vec[4*g +: 4];
        fr_gc[g] = rq_unary4(x);
        pre_b[0] = 4'b0000;
        pre_b[1] = {3'b000, x[0]};
        pre_b[2] = {2'b00, x[0] & x[1], x[0] | x[1]};
        pre_b[3] = {1'b0, x[0] & x[1] & x[2],
                    (x[0] & x[1]) | (x[0] & x[2]) | (x[1] & x[2]),
                    x[0] | x[1] | x[2]};
        for (int r = 0; r < 4; r++) begin
          for (int b = 0; b < 4; b++) begin
            fr_loc_oh[g][r][b] = x[b] && rq_unary_eq4(pre_b[b], r);
          end
        end
        fr_inc0[g] = fr_gc[g];
      end
      for (int g = 0; g < 16; g++) fr_inc1[g] = (g >= 1) ? rq_unary_add4(fr_inc0[g - 1], fr_inc0[g]) : fr_inc0[g];
      for (int g = 0; g < 16; g++) fr_inc2[g] = (g >= 2) ? rq_unary_add4(fr_inc1[g - 2], fr_inc1[g]) : fr_inc1[g];
      for (int g = 0; g < 16; g++) fr_inc3[g] = (g >= 4) ? rq_unary_add4(fr_inc2[g - 4], fr_inc2[g]) : fr_inc2[g];
      for (int g = 0; g < 16; g++) fr_inc4[g] = (g >= 8) ? rq_unary_add4(fr_inc3[g - 8], fr_inc3[g]) : fr_inc3[g];
      fr_pre_in[0] = 4'b0000;
      for (int g = 1; g < 16; g++) fr_pre_in[g] = fr_inc4[g - 1];
      fast_free_v = fr_inc4[15];

      for (int p = 0; p < 4; p++) begin
        free_oh[p] = '0;
        for (int g = 0; g < 16; g++) begin
          logic [3:0] g_oh;
          g_oh = 4'b0000;
          for (int r = 0; r <= p; r++) begin
            if (rq_unary_eq4(fr_pre_in[g], p - r)) g_oh = g_oh | fr_loc_oh[g][r];
          end
          free_oh[p][4*g +: 4] = g_oh;
        end
      end
    end
    for (genvar p = 0; p < NLD; p++) begin : g_fr_ix
      ttg_onehot_to_idx #(.N(RAWQ)) u_ix (.onehot(free_oh[p]), .idx(free_idx[p]));
    end
  end else begin : g_free_gen
    lp_pickn #(.N(RAWQ), .K(NLD)) u_free (.vec(free_vec), .onehot(free_oh), .idx(free_idx), .v(fast_free_v));
  end

  // ---- Pure FF L2a ownership, slot one-hot, can_spec (to lp_l2), port_kill, and l2a_reuse mask ----
  logic [NLD-1:0]   l2a_cam_fire, owns_rawq, owns_vio, port_kill;
  logic [RAWQ-1:0]  slot_oh [NLD];
  logic [RAWQ-1:0]  l2a_reuse;
  typedef struct packed {
    logic [ROBW-1:0]        rob_idx;
    logic                   rob_flag;
    logic [S3B_RAWQ_HW-1:0] pa_h;
    logic [7:0]             bmask;
    logic [SQW-1:0]         snap_idx;
    logic                   snap_flag;
    logic [SQW:0]           spec_lo_tag;
    logic [MDPW-1:0]        mdp;
  } rawq_wr_t;
  rawq_wr_t port_din [NLD];

  always_comb begin
    l2a_reuse = '0;
    for (int p = 0; p < NLD; p++) begin
      logic [LQW-1:0]   l_ix;
      logic [RAWQW-1:0] r_ix;
      logic             alive_p, owns_raw;
      logic [RAWQ-1:0]  own_oh;
      l_ix             = pl12[p].ldq;
      r_ix             = pl12[p].rawq_idx;
      alive_p          = pl12[p].v && pipe_st[l_ix] && (pl12[p].epoch == ldq_q[l_ix].epoch);
      // A1-v2: ZERO DTLB in l2a_cam_fire/owns_rawq/l2a_reuse; DTLB gates ONLY 1-bit next_v_r at FF D-pin!
      l2a_cam_fire[p]  = alive_p && !pl12[p].ma;
      owns_raw         = pl12[p].rawq_v && q_q[r_ix].v &&
                         (q_q[r_ix].rob_idx  == pl12[p].rob_idx) &&
                         (q_q[r_ix].rob_flag == pl12[p].rob_flag);
      owns_rawq[p]     = l2a_cam_fire[p] && owns_raw;
      owns_vio[p]      = owns_rawq[p] && q_q[r_ix].vio;
      port_kill[p]     = flush || (mispred && ttg_rob_younger(pl12[p].rob_idx, pl12[p].rob_flag,
                                                              dec_rob_idx, dec_rob_flag));
      own_oh           = '0;
      own_oh[r_ix]     = 1'b1;
      slot_oh[p]       = owns_rawq[p] ? own_oh : free_oh[p];
      can_spec[p]      = !pl12[p].lrsc && (owns_raw || fast_free_v[p]);
      l2a_rawq_slot[p] = owns_rawq[p] ? r_ix : free_idx[p];
      if (owns_rawq[p]) l2a_reuse[r_ix] = 1'b1;
    end
  end

  // Separate always_comb for port_din (reads cam_lo_tag from lp_l2, which depends on can_spec above)
  always_comb begin
    for (int p = 0; p < NLD; p++) begin
      port_din[p] = '{
        rob_idx:     pl12[p].rob_idx,
        rob_flag:    pl12[p].rob_flag,
        pa_h:        s3b_rawq_hash18(l2_paddr[p]),
        bmask:       byte_mask8(pl12[p].vaddr[2:0], pl12[p].func3),
        snap_idx:    pl12[p].snap_idx,
        snap_flag:   pl12[p].snap_flag,
        spec_lo_tag: cam_lo_tag[p],
        mdp:         pl12[p].mdp
      };
    end
  end

  // ---- Pure FF -> FF 64-entry post-DTLB 18-bit hashed-PA + 8-bit byte-mask violation check ----
  logic [RAWQ-1:0]  d_raw_hi, kill_exist;
  logic [MDPW-1:0]  vio_smdp_e [RAWQ];
  logic [RAWQ-1:0]  vio_k_hit [NST];
  logic [NST-1:0]   vio_k_oh [RAWQ];

  for (genvar r = 0; r < RAWQ; r++) begin : g_chk
    logic [NST-1:0] ov_h, ovl_raw, ovl_oh_raw;
    logic           ovl_any_raw, chk_en_raw;
    logic [SQW:0]   d_raw, lo_diff;

    for (genvar k = 0; k < NST; k++) begin : g_ov
      assign ov_h[k] = (q_q[r].pa_h == sta_chk_q[k].pa_h) && |(q_q[r].bmask & sta_chk_q[k].bmask);
    end
    // W4-6B: run ttg_first_set on pure-FF ovl_raw in parallel with l2a_reuse, then gate by !l2a_reuse[r]
    ttg_first_set #(.N(NST)) u_first (.req(ovl_raw), .onehot(ovl_oh_raw), .any(ovl_any_raw));

    always_comb begin
      d_raw         = {q_q[r].snap_flag, q_q[r].snap_idx} - head_tag;
      d_raw_hi[r]   = d_raw[SQW];
      lo_diff       = q_q[r].spec_lo_tag - head_tag;
      chk_en_raw    = q_q[r].v && !q_q[r].vio;
      kill_exist[r] = flush || (mispred && ttg_rob_younger(q_q[r].rob_idx, q_q[r].rob_flag,
                                                           dec_rob_idx, dec_rob_flag));
      // sc_v[k] guarantees sc_rank[k] < count_q, so sc_rank[k] < older_r[r] iff sc_rank[k] < d_raw.
      // W8-C: hoist MSB sign/overflow bits lo_diff[SQW] and d_raw[SQW] out of 6-bit rank comparisons.
      for (int k = 0; k < NST; k++) begin
        ovl_raw[k] = chk_en_raw && sc_v[k] &&
                     (lo_diff[SQW] || (sc_rank[k] >= lo_diff[SQW-1:0])) &&
                     (d_raw[SQW]   || (sc_rank[k] <  d_raw[SQW-1:0])) && ov_h[k];
      end
      vio_new[r]    = ovl_any_raw && !l2a_reuse[r];
      vio_k_oh[r]   = ovl_oh_raw & {NST{!l2a_reuse[r]}};
      vio_smdp_e[r] = '0;
      for (int k = 0; k < NST; k++) begin
        if (ovl_oh_raw[k]) vio_smdp_e[r] = sta_chk_q[k].mdp;
      end
    end
  end

  always_comb begin
    for (int k = 0; k < NST; k++) begin
      for (int r = 0; r < RAWQ; r++) vio_k_hit[k][r] = vio_k_oh[r][k];
    end
  end

  // ---- W8-C: t=0 pure-FF 4-entry pairwise age tournament (64->16 | FF s2_q | 16->1 | FF vio_req_q) ----
  // Precomputes all 16x6 8-bit age comparisons once at t=0 (shared across all NST trees: 96 vs 144 comparators).
  // Late vio_k_hit selects the 4-bit one-hot winner in 2 gates + 4:1 one-hot mux and gates s2_q.v with pure-FF
  // kill_exist (100% unconditionally identical to serial pick_older + s2_kill, zero hold mux on s2_q payload).
  typedef struct packed {
    logic            v;
    logic [ROBW-1:0] age;
    logic [ROBW-1:0] rob_idx;
    logic            rob_flag;
  } rq_age_t;

  logic [ROBW-1:0] ent_age [RAWQ];
  logic [3:0]      grp_beaten_by [16][4];
  always_comb begin
    for (int r = 0; r < RAWQ; r++) ent_age[r] = q_q[r].rob_idx - rb_head_rob_idx;
    for (int i = 0; i < 16; i++) begin
      logic le01, le02, le03, le12, le13, le23;
      le01 = (ent_age[4*i + 0] <= ent_age[4*i + 1]);
      le02 = (ent_age[4*i + 0] <= ent_age[4*i + 2]);
      le03 = (ent_age[4*i + 0] <= ent_age[4*i + 3]);
      le12 = (ent_age[4*i + 1] <= ent_age[4*i + 2]);
      le13 = (ent_age[4*i + 1] <= ent_age[4*i + 3]);
      le23 = (ent_age[4*i + 2] <= ent_age[4*i + 3]);
      grp_beaten_by[i][0] = {!le03, !le02, !le01,  1'b0};
      grp_beaten_by[i][1] = {!le13, !le12,  1'b0,  le01};
      grp_beaten_by[i][2] = {!le23,  1'b0,  le12,  le02};
      grp_beaten_by[i][3] = { 1'b0,  le23,  le13,  le03};
    end
  end

  for (genvar k = 0; k < NST; k++) begin : g_tree
    rq_age_t         s2 [16];
    rq_age_t [15:0]  s2_q;
    logic [15:0]     s2_win, kill_s2;
    logic [ROBW-1:0] s6_rob_idx;
    logic            s6_rob_flag, vio_d_v;
    lp_vio_req_t     vio_req_q;

    always_comb begin
      for (int i = 0; i < 16; i++) begin
        logic [3:0] v_i, win_i;
        v_i = vio_k_hit[k][4*i +: 4];
        for (int m = 0; m < 4; m++) begin
          win_i[m] = v_i[m] && !(|(v_i & grp_beaten_by[i][m]));
        end
        s2[i].v        = |(win_i & ~kill_exist[4*i +: 4]);
        s2[i].age      = ({ROBW{win_i[0]}} & ent_age[4*i + 0]) |
                         ({ROBW{win_i[1]}} & ent_age[4*i + 1]) |
                         ({ROBW{win_i[2]}} & ent_age[4*i + 2]) |
                         ({ROBW{win_i[3]}} & ent_age[4*i + 3]);
        s2[i].rob_idx  = ({ROBW{win_i[0]}} & q_q[4*i + 0].rob_idx) |
                         ({ROBW{win_i[1]}} & q_q[4*i + 1].rob_idx) |
                         ({ROBW{win_i[2]}} & q_q[4*i + 2].rob_idx) |
                         ({ROBW{win_i[3]}} & q_q[4*i + 3].rob_idx);
        s2[i].rob_flag = |(win_i & {q_q[4*i + 3].rob_flag, q_q[4*i + 2].rob_flag,
                                    q_q[4*i + 1].rob_flag, q_q[4*i + 0].rob_flag});
      end
    end

    always_ff @(posedge clk) begin
      for (int i = 0; i < 16; i++) begin
        if (!rst_n) begin
          s2_q[i].v <= 1'b0;
        end else begin
          s2_q[i].v        <= s2[i].v;
          s2_q[i].age      <= s2[i].age;
          s2_q[i].rob_idx  <= s2[i].rob_idx;
          s2_q[i].rob_flag <= s2[i].rob_flag;
        end
      end
    end

    // 1-stage parallel 16x16 pairwise age matrix + parallel per-entry kill_s2 at t=0 (cuts 4-stage pick_older!)
    always_comb begin
      logic [15:0] le_m [16];
      for (int i = 0; i < 16; i++) begin
        le_m[i]    = '0;
        kill_s2[i] = flush || (mispred && ttg_rob_younger(s2_q[i].rob_idx, s2_q[i].rob_flag,
                                                          dec_rob_idx, dec_rob_flag));
      end
      for (int i = 0; i < 16; i++) begin
        for (int j = i + 1; j < 16; j++) begin
          logic le_ij;
          le_ij      = (s2_q[i].age <= s2_q[j].age);
          le_m[i][j] = le_ij;
          le_m[j][i] = !le_ij;
        end
      end
      s6_rob_idx  = '0;
      s6_rob_flag = 1'b0;
      for (int i = 0; i < 16; i++) begin
        logic [15:0] beaten_v;
        for (int j = 0; j < 16; j++) begin
          beaten_v[j] = (j != i) && s2_q[j].v && le_m[j][i];
        end
        s2_win[i]   = s2_q[i].v && !(|beaten_v);
        s6_rob_idx  = s6_rob_idx  | ({ROBW{s2_win[i]}} & s2_q[i].rob_idx);
        s6_rob_flag = s6_rob_flag | (s2_win[i] && s2_q[i].rob_flag);
      end
      vio_d_v = |(s2_win & ~kill_s2);
    end

    always_ff @(posedge clk) begin
      if (!rst_n) begin
        vio_req_q <= '0;
      end else begin
        vio_req_q.valid    <= vio_d_v;
        vio_req_q.rob_idx  <= s6_rob_idx;
        vio_req_q.rob_flag <= s6_rob_flag;
      end
    end

`ifndef SYNTHESIS
    assert property (@(posedge clk) disable iff (!rst_n) $onehot0(s2_win))
      else $error("[lp_rawq] tree %0d s2_win not onehot0: %b", k, s2_win);
`endif

    assign vio_req[k] = vio_req_q;
  end

  // ---- Per-entry pure-FF pre-write payload mux + decoupled 1-bit valid update ----
  // pre_wr_port[p] is 100% pure FF (no cam_unk or DTLB dependency). DTLB (tlb_ok_ff_d) and cam_unk only drive
  // 1-bit next_ent.v at the FF D-pin (plus 2-XOR s3b_rawq_hash18 on l2_paddr -> pa_h D-pin).
  logic [NLD-1:0] pre_wr_port, tlb_ok_ff_d;
  always_comb begin
    for (int p = 0; p < NLD; p++) begin
      pre_wr_port[p] = l2a_cam_fire[p] && !owns_vio[p] && !port_kill[p];
      tlb_ok_ff_d[p] = (l2_tlb[p] == PL12_TLB_HIT) && !l2_mmio[p];
    end
  end

  for (genvar r = 0; r < RAWQ; r++) begin : g_reg
    logic [NLD-1:0] pre_wr_oh;
    logic           pre_wr_r, keep_base_r, next_v_r;
    rawq_wr_t       din_r;
    rawq_ent_t      next_ent;

    always_comb begin
      for (int p = 0; p < NLD; p++) begin
        pre_wr_oh[p] = pre_wr_port[p] && slot_oh[p][r];
      end
      pre_wr_r = |pre_wr_oh;
      // Flat one-hot OR-of-ANDs mux (pre_wr_oh is guaranteed onehot0; zero priority chain on cam_lo_tag)
      din_r    = '0;
      for (int p = 0; p < NLD; p++) begin
        din_r = din_r | ({$bits(rawq_wr_t){pre_wr_oh[p]}} & port_din[p]);
      end

      keep_base_r = !kill_exist[r] && q_q[r].v &&
                    (q_q[r].vio ? mdp_trn_keep[r]
                                : (vio_new[r] || (d_raw_hi[r] ? unk_any : has_older_unk[q_q[r].snap_idx])));
      next_v_r    = pre_wr_r ? |(pre_wr_oh & cam_unk & tlb_ok_ff_d) : keep_base_r;

      next_ent   = q_q[r];
      next_ent.v = next_v_r;
      if (pre_wr_r) begin
        next_ent.rob_idx     = din_r.rob_idx;
        next_ent.rob_flag    = din_r.rob_flag;
        next_ent.pa_h        = din_r.pa_h;
        next_ent.bmask       = din_r.bmask;
        next_ent.snap_idx    = din_r.snap_idx;
        next_ent.snap_flag   = din_r.snap_flag;
        next_ent.spec_lo_tag = din_r.spec_lo_tag;
        next_ent.mdp         = din_r.mdp;
        next_ent.vio         = 1'b0;
      end else if (vio_new[r]) begin
        next_ent.vio             = 1'b1;
        next_ent.pa_h[MDPW-1:0]  = vio_smdp_e[r];
      end
    end

`ifndef SYNTHESIS
    assert property (@(posedge clk) disable iff (!rst_n) $onehot0(pre_wr_oh))
      else $error("lp_rawq[%0d]: multiple ports writing same slot pre_wr_oh=%b", r, pre_wr_oh);
`endif

    assign q_d[r] = next_ent;
  end

`ifndef SYNTHESIS
  for (genvar p = 0; p < NLD; p++) begin : g_s3b_align_sva
    assert property (@(posedge clk) disable iff (!rst_n)
      (l2a_cam_fire[p] && tlb_ok_ff_d[p]) |-> !is_addr_misaligned(l2_paddr[p][2:0], pl12[p].func3[1:0]))
      else $error("lp_rawq: S3b natural-alignment violated on load port %0d pa=%h f3=%b",
                  p, l2_paddr[p], pl12[p].func3);
  end
`endif

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      for (int r = 0; r < RAWQ; r++) q_q[r].v <= 1'b0;
    end else begin
      q_q <= q_d;
    end
  end

endmodule

`default_nettype wire
