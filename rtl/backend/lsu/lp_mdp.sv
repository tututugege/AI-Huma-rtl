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
  input  logic [RAWQ-1:0]     vio_new,
  input  logic [RAWQ-1:0]     rawq_v_q,
  /* verilator lint_off UNUSEDSIGNAL */  // only mdp / vio_smdp are read from RawQueue entries
  input  lp_rawq_t            rawq_q [RAWQ],
  /* verilator lint_on UNUSEDSIGNAL */
  input  logic [LQ-1:0]       fb_new_v,
  input  logic [LQ-1:0]       fb_new_hit,
  input  logic [LQ-1:0]       empty_w,
  /* verilator lint_off UNUSEDSIGNAL */  // only mdp is read from ReplayQueue entries
  input  lp_ldq_t             ldq_q [LQ],
  /* verilator lint_on UNUSEDSIGNAL */
  output logic [RAWQ-1:0]     trn_keep_o,
  output logic [NDIS-1:0]     dis_ld_ss_v,
  output logic [SSIDW-1:0]    dis_ld_ssid [NDIS],
  output logic [NDIS-1:0]     dis_st_ss_v,
  output logic [SSIDW-1:0]    dis_st_ssid [NDIS]
);

  localparam int SSIT_N    = 1 << MDPW;
  // dispatch_lsu_req compacts loads to 0..IQ_MEM_ENQ_WIDTH-1 (6) and stores to 0..IQ_STD_ENQ_WIDTH-1 (4),
  // so only 6 load + 4 store 512:1 read muxes are needed (saves 6x 512:1 muxes, 0-cycle change).
  localparam int LD_RPORTS = (IQ_MEM_ENQ_WIDTH < NDIS) ? IQ_MEM_ENQ_WIDTH : NDIS;
  localparam int ST_RPORTS = (IQ_STD_ENQ_WIDTH < NDIS) ? IQ_STD_ENQ_WIDTH : NDIS;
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
      dis_ld_ss_v[i] = 1'b0;
      dis_ld_ssid[i] = '0;
      dis_st_ss_v[i] = 1'b0;
      dis_st_ssid[i] = '0;
    end
    for (int i = 0; i < LD_RPORTS; i++) begin
      logic [MDPW-1:0] lx;
      logic            l_act;
      lx             = dis_ld[i].mdp;
      l_act          = ssit_ld_v_q[lx] && ssit_ld_conf_q[lx][CONFW-1];
      dis_ld_ss_v[i] = l_act;
      dis_ld_ssid[i] = l_act ? ssit_ld_id_q[lx] : '0;
    end
    for (int i = 0; i < ST_RPORTS; i++) begin
      logic [MDPW-1:0] sx;
      logic            s_act;
      sx             = dis_st[i].mdp;
      s_act          = ssit_st_v_q[sx];
      dis_st_ss_v[i] = s_act;
      dis_st_ssid[i] = s_act ? ssit_st_id_q[sx] : '0;
    end
  end

  // Pending violation training (RawQueue[64]) and confidence feedback (ReplayQueue[24]); dead entries dropped.
  logic [RAWQ-1:0]  trn_q, trn_d, trn_live, tr_oh;
  logic [LQ-1:0]    fb_v_q, fb_v_d, fb_hit_q, fb_hit_d, fb_live, fb_oh, fb_clr;
  logic [RAWQW-1:0] tr_ix;
  logic [LQW-1:0]   fb_ix;
  logic             tr_v, fb_v;

  assign trn_live = trn_q & rawq_v_q;
  assign fb_live  = fb_v_q & ~empty_w;
  ttg_first_set #(.N(RAWQ)) u_tr (.req(trn_live), .onehot(tr_oh), .any(tr_v));
  ttg_onehot_to_idx #(.N(RAWQ)) u_trx (.onehot(tr_oh), .idx(tr_ix));
  ttg_first_set #(.N(LQ)) u_fb (.req(fb_live), .onehot(fb_oh), .any(fb_v));
  ttg_onehot_to_idx #(.N(LQ)) u_fbx (.onehot(fb_oh), .idx(fb_ix));

  // Stage 1: pick 1 pending update from RawQueue / ReplayQueue flags and register {v, is_trn, lx, sx, hit}
  logic            upd_v_q, upd_is_trn_q, upd_hit_q;
  logic [MDPW-1:0] upd_lx_q, upd_sx_q;
  logic            upd_v_d, upd_is_trn_d, upd_hit_d;
  logic [MDPW-1:0] upd_lx_d, upd_sx_d;

  always_comb begin
    upd_v_d      = tr_v || fb_v;
    upd_is_trn_d = tr_v;
    upd_lx_d     = tr_v ? rawq_q[tr_ix].mdp : ldq_q[fb_ix].mdp;
    upd_sx_d     = rawq_q[tr_ix].vio_smdp;
    upd_hit_d    = fb_hit_q[fb_ix];

    trn_d  = (trn_live & ~tr_oh) | vio_new;
    fb_clr = (!tr_v && fb_v) ? fb_oh : '0;
    fb_v_d = (fb_live & ~fb_clr) | fb_new_v;
    for (int e = 0; e < LQ; e++) begin
      fb_hit_d[e] = fb_new_v[e] ? fb_new_hit[e] : fb_hit_q[e];
    end
  end
  assign trn_keep_o = trn_live & ~tr_oh;

  // Stage 2: single-port registered update to 512-entry SSIT tables purely from upd_*_q
  // Ref: RealLsu::cal / MemDepPred::apply_pending
  logic            ld_we, st_we;
  logic [MDPW-1:0] ld_waddr, st_waddr;
  logic [SSIDW-1:0] ld_wid, st_wid;
  logic [CONFW-1:0] ld_wconf;

  always_comb begin
    logic             lv, sv;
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

    if (upd_v_q && upd_is_trn_q) begin
      lv    = ssit_ld_v_q[upd_lx_q];
      sv    = ssit_st_v_q[upd_sx_q];
      lid   = lv ? ssit_ld_id_q[upd_lx_q] : '0;
      sid   = sv ? ssit_st_id_q[upd_sx_q] : '0;
      old_c = lv ? ssit_ld_conf_q[upd_lx_q] : '0;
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
      ld_waddr = upd_lx_q;
      ld_wid   = new_id;
      ld_wconf = sum_c[CONFW] ? CONF_MAX : sum_c[CONFW-1:0];
      st_we    = 1'b1;
      st_waddr = upd_sx_q;
      st_wid   = new_id;
    end else if (upd_v_q && ssit_ld_v_q[upd_lx_q]) begin
      old_c = ssit_ld_conf_q[upd_lx_q];
      sum_c = {1'b0, old_c} + {1'b0, CONF_HIT};
      ld_we    = 1'b1;
      ld_waddr = upd_lx_q;
      ld_wid   = ssit_ld_id_q[upd_lx_q];
      if (upd_hit_q) ld_wconf = sum_c[CONFW] ? CONF_MAX : sum_c[CONFW-1:0];
      else           ld_wconf = (old_c > CONF_DEC) ? (old_c - CONF_DEC) : '0;
    end
  end

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      ssit_ld_v_q  <= '0;
      ssit_st_v_q  <= '0;
      next_ssid_q  <= '0;
      trn_q        <= '0;
      fb_v_q       <= '0;
      fb_hit_q     <= '0;
      upd_v_q      <= 1'b0;
      upd_is_trn_q <= 1'b0;
      upd_hit_q    <= 1'b0;
      upd_lx_q     <= '0;
      upd_sx_q     <= '0;
    end else begin
      next_ssid_q  <= next_ssid_d;
      trn_q        <= trn_d;
      fb_v_q       <= fb_v_d;
      fb_hit_q     <= fb_hit_d;
      upd_v_q      <= upd_v_d;
      upd_is_trn_q <= upd_is_trn_d;
      upd_hit_q    <= upd_hit_d;
      upd_lx_q     <= upd_lx_d;
      upd_sx_q     <= upd_sx_d;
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

`ifndef SYNTHESIS
  always_ff @(posedge clk) begin
    if (rst_n) begin
      for (int i = LD_RPORTS; i < NDIS; i++) begin
        if (dis_ld[i].v) $error("lp_mdp: unexpected load dispatch on port %0d (>= LD_RPORTS=%0d)", i, LD_RPORTS);
      end
      for (int i = ST_RPORTS; i < NDIS; i++) begin
        if (dis_st[i].v) $error("lp_mdp: unexpected store dispatch on port %0d (>= ST_RPORTS=%0d)", i, ST_RPORTS);
      end
    end
  end
`endif

endmodule

`default_nettype wire
