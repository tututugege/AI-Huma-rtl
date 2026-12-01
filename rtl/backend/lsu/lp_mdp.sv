// Ref: back-end/Lsu/RealLsu.h  RealLsu::MemDepPred  (LSU Store Sets + 4-bit confidence, EXP-077)
`default_nettype none

// Memory-dependence predictor of the staged LSU (EXP-077): LSU-only Store Sets with 4-bit dynamic confidence.
//   ssit_ld : 2^MDPW entries of {v(1b), ssid(SSIDW), conf(CONFW)}; load is active iff v && conf[CONFW-1] (conf >= 8)
//   ssit_st : 2^MDPW entries of {v(1b), ssid(SSIDW)}
//   lookup  : at dispatch, purely combinational from registered tables (zero write bypass), gated by valid bits
//   update  : single registered write port per cycle from pending LDQ flag registers (priority: train > feedback):
//             1. trn_q   : lowest live violating LDQ entry links (ld.mdp, ld.vio_smdp) and saturates conf +8
//             2. fb_v_q  : lowest live feedback LDQ entry updates ld.conf (+3 on true overlap, -1 on false wait)
//             No periodic bulk clear (false-wait decay self-ages stale entries).
module lp_mdp
  import ttg_cfg_pkg::*;
  import lp_pkg::*;
(
  input  logic                clk,
  input  logic                rst_n,
  /* verilator lint_off UNUSEDSIGNAL */  // only mdp index is read from the dispatch structs
  input  lp_dis_ld_t          dis_ld [NDIS],
  input  lp_dis_st_t          dis_st [NDIS],
  /* verilator lint_on UNUSEDSIGNAL */
  input  logic [LQ-1:0]       vio_new,
  input  logic [LQ-1:0]       fb_new_v,
  input  logic [LQ-1:0]       fb_new_hit,
  input  logic [LQ-1:0]       empty_w,
  /* verilator lint_off UNUSEDSIGNAL */  // only mdp / vio_smdp are read from the LDQ entries
  input  lp_ldq_t             ldq_q [LQ],
  /* verilator lint_on UNUSEDSIGNAL */
  output logic [NDIS-1:0]     dis_ld_ss_v,
  output logic [SSIDW-1:0]    dis_ld_ssid [NDIS],
  output logic [NDIS-1:0]     dis_st_ss_v,
  output logic [SSIDW-1:0]    dis_st_ssid [NDIS]
);

  localparam int SSIT_N = 1 << MDPW;
  localparam logic [CONFW-1:0] CONF_MAX = {CONFW{1'b1}};
  localparam logic [CONFW-1:0] CONF_INC = CONFW'(8);
  localparam logic [CONFW-1:0] CONF_HIT = CONFW'(3);
  localparam logic [CONFW-1:0] CONF_DEC = CONFW'(1);

  // Storage arrays: only valid bit-vectors are reset; data arrays update via single write port and are gated by v.
  logic [SSIT_N-1:0] ssit_ld_v_q, ssit_st_v_q;
  logic [SSIDW-1:0]  ssit_ld_id_q [SSIT_N];
  logic [CONFW-1:0]  ssit_ld_conf_q [SSIT_N];
  logic [SSIDW-1:0]  ssit_st_id_q [SSIT_N];
  logic [SSIDW-1:0]  next_ssid_q, next_ssid_d;

  // Dispatch lookups (purely from registered state; gated by valid bits to avoid X propagation on random power-up).
  // Ref: RealLsu::dis2lsu
  always_comb begin
    for (int i = 0; i < NDIS; i++) begin
      logic [MDPW-1:0] lx, sx;
      logic            l_act, s_act;
      lx = dis_ld[i].mdp;
      sx = dis_st[i].mdp;
      l_act = ssit_ld_v_q[lx] && ssit_ld_conf_q[lx][CONFW-1];
      s_act = ssit_st_v_q[sx];
      dis_ld_ss_v[i] = l_act;
      dis_ld_ssid[i] = l_act ? ssit_ld_id_q[lx] : '0;
      dis_st_ss_v[i] = s_act;
      dis_st_ssid[i] = s_act ? ssit_st_id_q[sx] : '0;
    end
  end

  // Pending violation training and confidence feedback flags (one bit per LDQ entry; dead entries are dropped).
  logic [LQ-1:0]  trn_q, trn_d, trn_live, tr_oh;
  logic [LQ-1:0]  fb_v_q, fb_v_d, fb_hit_q, fb_hit_d, fb_live, fb_oh, fb_clr;
  logic [LQW-1:0] tr_ix, fb_ix;
  logic           tr_v, fb_v;

  assign trn_live = trn_q & ~empty_w;
  assign fb_live  = fb_v_q & ~empty_w;
  ttg_first_set #(.N(LQ)) u_tr (.req(trn_live), .onehot(tr_oh), .any(tr_v));
  ttg_onehot_to_idx #(.N(LQ)) u_trx (.onehot(tr_oh), .idx(tr_ix));
  ttg_first_set #(.N(LQ)) u_fb (.req(fb_live), .onehot(fb_oh), .any(fb_v));
  ttg_onehot_to_idx #(.N(LQ)) u_fbx (.onehot(fb_oh), .idx(fb_ix));

  // Single-port registered update (priority: violation train > confidence feedback).
  // Ref: RealLsu::cal / MemDepPred::apply_pending
  logic            ld_we, st_we;
  logic [MDPW-1:0] ld_waddr, st_waddr;
  logic [SSIDW-1:0] ld_wid, st_wid;
  logic [CONFW-1:0] ld_wconf;

  always_comb begin
    logic [MDPW-1:0]  tr_lx, tr_sx, fb_lx;
    logic             lv, sv, hit;
    logic [SSIDW-1:0] lid, sid, new_id;
    logic [CONFW-1:0] old_c;
    logic [CONFW:0]   sum_c;

    ld_we       = 1'b0;
    st_we       = 1'b0;
    ld_waddr    = '0;
    st_waddr    = '0;
    ld_wid      = '0;
    st_wid      = '0;
    ld_wconf    = '0;
    next_ssid_d = next_ssid_q;
    lv          = 1'b0;
    sv          = 1'b0;
    lid         = '0;
    sid         = '0;
    new_id      = '0;
    old_c       = '0;
    sum_c       = '0;

    tr_lx = ldq_q[tr_ix].mdp;
    tr_sx = ldq_q[tr_ix].vio_smdp;
    fb_lx = ldq_q[fb_ix].mdp;
    hit   = fb_hit_q[fb_ix];

    if (tr_v) begin
      lv    = ssit_ld_v_q[tr_lx];
      sv    = ssit_st_v_q[tr_sx];
      lid   = lv ? ssit_ld_id_q[tr_lx] : '0;
      sid   = sv ? ssit_st_id_q[tr_sx] : '0;
      old_c = lv ? ssit_ld_conf_q[tr_lx] : '0;
      if (!lv && !sv) begin
        new_id      = next_ssid_q;
        next_ssid_d = next_ssid_q + SSIDW'(1);
      end else if (sv) begin
        new_id = sid;
      end else begin
        new_id = lid;
      end
      sum_c    = {1'b0, old_c} + {1'b0, CONF_INC};
      ld_we    = 1'b1;
      ld_waddr = tr_lx;
      ld_wid   = new_id;
      ld_wconf = sum_c[CONFW] ? CONF_MAX : sum_c[CONFW-1:0];
      st_we    = 1'b1;
      st_waddr = tr_sx;
      st_wid   = new_id;
    end else if (fb_v && ssit_ld_v_q[fb_lx]) begin
      old_c = ssit_ld_conf_q[fb_lx];
      sum_c = {1'b0, old_c} + {1'b0, CONF_HIT};
      ld_we    = 1'b1;
      ld_waddr = fb_lx;
      ld_wid   = ssit_ld_id_q[fb_lx];
      if (hit) ld_wconf = sum_c[CONFW] ? CONF_MAX : sum_c[CONFW-1:0];
      else     ld_wconf = (old_c > CONF_DEC) ? (old_c - CONF_DEC) : '0;
    end

    trn_d  = (trn_live & ~tr_oh) | vio_new;
    fb_clr = (!tr_v && fb_v) ? fb_oh : '0;
    fb_v_d = (fb_live & ~fb_clr) | fb_new_v;
    for (int e = 0; e < LQ; e++) begin
      fb_hit_d[e] = fb_new_v[e] ? fb_new_hit[e] : fb_hit_q[e];
    end
  end

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      ssit_ld_v_q <= '0;
      ssit_st_v_q <= '0;
      next_ssid_q <= '0;
      trn_q       <= '0;
      fb_v_q      <= '0;
      fb_hit_q    <= '0;
    end else begin
      next_ssid_q <= next_ssid_d;
      trn_q       <= trn_d;
      fb_v_q      <= fb_v_d;
      fb_hit_q    <= fb_hit_d;
      if (ld_we) begin
        ssit_ld_v_q[ld_waddr]    <= 1'b1;
        ssit_ld_id_q[ld_waddr]   <= ld_wid;
        ssit_ld_conf_q[ld_waddr] <= ld_wconf;
      end
      if (st_we) begin
        ssit_st_v_q[st_waddr]  <= 1'b1;
        ssit_st_id_q[st_waddr] <= st_wid;
      end
    end
  end

endmodule

`default_nettype wire
