// Ref: front-end/BPU/BpuBackTage.h  struct BackTage (4t L={80,180,360,700}, 512x2w, 8x 512x72_wm 1RW, WrBuf=4)
`default_nettype none

// Long-History Exact-Index Backing TAGE (BackTAGE 4t):
//   - 8 x sm12_hsrf_512x72_wm pure 1-bank 1RW SRAMs (4 tables x 2 ways x 512 sets x 68b = 4 slots x 17b)
//   - S0: Predict-Always-Wins synchronous 1RW read from pure FFs (s0_base, spec_bt_fh)
//   - S1: 12b tag match + 4-table 2-way longest-history provider select -> pure FF latch s2_bt_pre_q
//   - T2: 8-entry FF WRBypass per table + 4-entry bounded WrBuf FIFO draining on idle S0 cycles + deferred uhi reset
module bpu_back_tage import ttg_cfg_pkg::*; import bpu_pkg::*; import bpu_stage_pkg::*; import bpu_types_pkg::*;
  import ttg_sram_pkg::*; (
  input  logic                     clk,
  input  logic                     rst_n,
  input  logic [SRAM_SWEEP_AW-1:0] rst_sw_addr,
`ifdef VERILATOR
  input  sram_cfg_t                sram_cfg = DEFAULT_SRAM_CFG,
`else
  input  sram_cfg_t                sram_cfg,
`endif
  // S0 synchronous 1RW read launch (Predict-Always-Wins)
  input  logic                     s0_late_rd,
  input  logic [XLEN_BITS-1:0]     s0_base,
  input  bt_fh_t                   s0_bt_fh,
  // S1 tag-match & latch into S2 pure FF
  input  logic                     s1_valid,
  input  logic [XLEN_BITS-1:0]     s1_base,
  input  bt_fh_t                   s1_bt_fh,
  output bt_s2_pre_t               s2_bt_pre_o,
  // T2 registered commit update (from T1->T2 bt_upd_q)
  input  bt_upd_t                  upd_i
);

  localparam int WORD_W = FTB_SLOTS * 17; // 68b <= 72b -> 1 x sm12_hsrf_512x72_wm per (table, way)
  localparam int WRB_PW = $clog2(BT_WRB_N);
  localparam int WB_PW  = $clog2(BT_WRBUF_N);
  localparam int WB_CW  = $clog2(BT_WRBUF_N + 1);

  typedef struct packed {
    logic                valid;
    logic [1:0]          sl;
    logic                way;
    logic [BT_IDX_W-1:0] idx;
    logic [2:0]          cnt;
    logic [1:0]          u;
  } bt_wrb_ent_t;

  typedef struct packed {
    logic                is_alloc;
    logic                u_only;
    logic [1:0]          sl;
    logic                way;
    logic [BT_IDX_W-1:0] idx;
    logic [BT_TAG_W-1:0] tag;
    logic [2:0]          cnt;
    logic [1:0]          u;
  } bt_wr_tbl_t;

  typedef struct packed {
    logic [BT_TN-1:0]          wr_mask;
    bt_wr_tbl_t [BT_TN-1:0]    ent;
  } bt_wb_item_t;

  // ---- Control & pipeline state registers ----
  logic                               s1_rd_v_q;
  logic [BT_TN-1:0][BT_IDX_W-1:0]     s1_idx_q;
  bt_s2_pre_t                         s2_pre_q, s2_pre_d;

  logic [3:0]                         lsfr_q, lsfr_d;
  logic [BT_URST-1:0]                 rst_lo_q, rst_lo_d;
  logic                               rst_lo_all1_q, rst_lo_all1_d;
  logic [BT_IDX_W-1:0]                rst_hi_next_q, rst_hi_next_d;
  logic                               rst_pend_q, rst_pend_d;
  logic [BT_IDX_W-1:0]                rst_row_q, rst_row_d;
  logic [1:0]                         rst_sl_q, rst_sl_d;

  bt_wrb_ent_t [BT_TN-1:0][BT_WRB_N-1:0] wrb_q, wrb_d;
  logic [BT_TN-1:0][WRB_PW-1:0]          wrb_ptr_q, wrb_ptr_d;

  bt_wb_item_t [BT_WRBUF_N-1:0]       wb_q, wb_d;
  logic [WB_PW-1:0]                   wb_h_q, wb_h_d;
  logic [WB_CW-1:0]                   wb_n_q, wb_n_d;
  logic                               wb_nonempty_q, wb_nonempty_d;

  // ---- S0 index computation (pure FF) ----
  bt_ix_t s0_ix;
  assign s0_ix = make_btage_index(s0_base, s0_bt_fh);

  // ---- T2 WRBypass lookup + t=0 precomputed prov inc/dec/chg (Ref: BackTage::compute_plan) ----
  logic [BT_TN-1:0][BT_WAYS-1:0][BT_WRB_N-1:0] wrb_oh;
  logic [BT_TN-1:0][BT_WAYS-1:0]               wrb_hit, wrb_nz;
  logic [BT_TN-1:0][BT_WAYS-1:0][1:0]          wrb_u;
  logic [BT_TN-1:0]                            t_p_hit, t_p_chg;
  logic [BT_TN-1:0][2:0]                       t_p_nc;
  logic [BT_TN-1:0][1:0]                       t_p_nu;

  always_comb begin
    logic pw_c;
    pw_c = upd_i.m.prov_way;
    for (int t = 0; t < BT_TN; t++) begin
      logic [BT_WRB_N-1:0]      key_eq, u_zero_v, p_oh_t, e_chg_t;
      logic [BT_WRB_N-1:0][2:0] e_nc_t;
      logic [BT_WRB_N-1:0][1:0] e_nu_t;
      // Balanced 3xNOR4+AND3 12-bit key compare + t=0 precomputed per-entry (nc, nu, chg)!
      for (int i = 0; i < BT_WRB_N; i++) begin
        logic [10:0] kd;
        logic        k_g0, k_g1, k_g2;
        logic [2:0]  ec, enc;
        logic [1:0]  eu, enu;
        logic        epdir, enc_chg, enu_chg;
        kd          = {wrb_q[t][i].sl, wrb_q[t][i].idx} ^ {upd_i.slot, upd_i.ix.idx[t]};
        k_g0        = ~(|kd[3:0]);
        k_g1        = ~(|kd[7:4]);
        k_g2        = ~(|{~wrb_q[t][i].valid, kd[10:8]});
        key_eq[i]   = k_g0 & k_g1 & k_g2;
        u_zero_v[i] = (wrb_q[t][i].u == 2'd0);

        ec          = wrb_q[t][i].cnt;
        eu          = wrb_q[t][i].u;
        epdir       = ec[2];
        enc         = upd_i.real_dir ? ((ec < 3'd7) ? (ec + 3'd1) : 3'd7)
                                     : ((ec > 3'd0) ? (ec - 3'd1) : 3'd0);
        enu         = (epdir != upd_i.main_dir)
                      ? ((epdir == upd_i.real_dir) ? ((eu < 2'd3) ? (eu + 2'd1) : 2'd3)
                                                   : ((eu > 2'd0) ? (eu - 2'd1) : 2'd0))
                      : eu;
        enc_chg     = upd_i.real_dir ? (ec != 3'd7) : (ec != 3'd0);
        enu_chg     = (epdir != upd_i.main_dir) && ((epdir == upd_i.real_dir) ? (eu != 2'd3) : (eu != 2'd0));
        e_nc_t[i]   = enc;
        e_nu_t[i]   = enu;
        e_chg_t[i]  = enc_chg || enu_chg;
        p_oh_t[i]   = key_eq[i] && (wrb_q[t][i].way == pw_c);
      end
      t_p_hit[t] = |p_oh_t;
      t_p_chg[t] = |(p_oh_t & e_chg_t);
      for (int b = 0; b < 3; b++) begin
        logic [BT_WRB_N-1:0] bm;
        for (int i = 0; i < BT_WRB_N; i++) bm[i] = p_oh_t[i] & e_nc_t[i][b];
        t_p_nc[t][b] = |bm;
      end
      for (int b = 0; b < 2; b++) begin
        logic [BT_WRB_N-1:0] bm;
        for (int i = 0; i < BT_WRB_N; i++) bm[i] = p_oh_t[i] & e_nu_t[i][b];
        t_p_nu[t][b] = |bm;
      end

      for (int w = 0; w < BT_WAYS; w++) begin
        logic [BT_WRB_N-1:0] oh;
        logic                m_uz_w;
        for (int i = 0; i < BT_WRB_N; i++) begin
          oh[i] = key_eq[i] && (wrb_q[t][i].way == 1'(w));
        end
        // Single-stage nz[w]: if meta u==0, nz = !|(oh & ~u_zero_v); else nz = |(oh & u_zero_v)!
        m_uz_w       = (upd_i.m.useful[t][w] == 2'd0);
        wrb_oh[t][w] = oh;
        wrb_hit[t][w] = |oh;
        wrb_nz[t][w] = m_uz_w ? !(|(oh & ~u_zero_v)) : (|(oh & u_zero_v));
        for (int b = 0; b < 2; b++) begin
          logic [BT_WRB_N-1:0] bm;
          for (int i = 0; i < BT_WRB_N; i++) bm[i] = oh[i] & wrb_q[t][i].u[b];
          wrb_u[t][w][b] = |bm;
        end
      end
    end
  end

  bt_wb_item_t                       wp;
  logic                              has_new_fast;
  logic [BT_TN-1:0]                  cand_free, free_w, chosen_oh, ge_start;
  logic [BT_TN-1:0]                  wrb_prov_en, wrb_alloc_en;
  logic [2:0]                        prov_nc;
  logic [1:0]                        prov_nu;
  logic                              any_free;
  logic [BT_TN-1:0][BT_WAYS-1:0][1:0] u_eff;

  always_comb begin
    logic [2:0] start_t;
    logic       lsfr_z;
    logic [3:0] c;
    start_t = upd_i.m.hit ? ({1'b0, upd_i.m.pcpn} + 3'd1) : 3'd0;
    lsfr_z  = (lsfr_q[1:0] == 2'b00);
    for (int t = 0; t < BT_TN; t++) begin
      logic [1:0] nz;
      ge_start[t] = (3'(t) >= start_t);
      nz          = wrb_nz[t];
      for (int w = 0; w < BT_WAYS; w++) begin
        u_eff[t][w] = wrb_hit[t][w] ? wrb_u[t][w] : upd_i.m.useful[t][w];
      end
      // 1-gate AOI21 free_w (exact for all nz != 2'b00!)
      free_w[t]    = ~nz[0] | (nz[1] & lsfr_q[0]);
      cand_free[t] = ge_start[t] && (nz[0] || nz[1]);
    end
    // Direct 2-gate 5-input Boolean chosen_oh from (cand_free[3:0], lsfr_z)
    begin
      logic maj3, pick0_3, pick1_3;
      c            = cand_free;
      any_free     = |c;
      chosen_oh[0] = c[0] & (~lsfr_z | (~c[1] & ~c[2] & ~c[3]));
      chosen_oh[1] = c[1] & (lsfr_z ? (c[0] | (~c[2] & ~c[3])) : ~c[0]);
      chosen_oh[2] = c[2] & (lsfr_z ? ((c[1] ^ c[0]) | (~c[1] & ~c[0] & ~c[3])) : (~c[1] & ~c[0]));
      maj3         = (c[2] & (c[1] | c[0])) | (c[1] & c[0]);
      pick0_3      = c[3] & ~c[2] & ~c[1] & ~c[0];
      pick1_3      = c[3] & ~maj3;
      chosen_oh[3] = lsfr_z ? pick1_3 : pick0_3;
    end
  end

  always_comb begin
    logic             prov_wr, need_alloc, do_dec_u;
    logic [1:0]       pt, m_pu, m_nu, pt_p_nu;
    logic             pw, m_pdir, m_nc_chg, m_nu_chg, m_chg;
    logic [2:0]       m_pc, m_nc, pt_p_nc;
    logic [BT_TN-1:0] pt_oh;
    logic             pt_wrb_hit, pt_p_chg;

    wp = '0;
    pt = upd_i.m.pcpn;
    pw = upd_i.m.prov_way;
    for (int t = 0; t < BT_TN; t++) pt_oh[t] = (pt == 2'(t));

    // Miss-case provider (m_nc, m_nu, m_chg) computed at t=0 in parallel with WRBypass CAM!
    m_pu     = ({2{pt_oh[0]}} & (pw ? upd_i.m.useful[0][1] : upd_i.m.useful[0][0])) |
               ({2{pt_oh[1]}} & (pw ? upd_i.m.useful[1][1] : upd_i.m.useful[1][0])) |
               ({2{pt_oh[2]}} & (pw ? upd_i.m.useful[2][1] : upd_i.m.useful[2][0])) |
               ({2{pt_oh[3]}} & (pw ? upd_i.m.useful[3][1] : upd_i.m.useful[3][0]));
    m_pc     = upd_i.m.prov_cnt;
    m_pdir   = m_pc[2];
    m_nc     = upd_i.real_dir ? ((m_pc < 3'd7) ? (m_pc + 3'd1) : 3'd7)
                              : ((m_pc > 3'd0) ? (m_pc - 3'd1) : 3'd0);
    m_nu     = (m_pdir != upd_i.main_dir)
               ? ((m_pdir == upd_i.real_dir) ? ((m_pu < 2'd3) ? (m_pu + 2'd1) : 2'd3)
                                             : ((m_pu > 2'd0) ? (m_pu - 2'd1) : 2'd0))
               : m_pu;
    m_nc_chg = upd_i.real_dir ? (m_pc != 3'd7) : (m_pc != 3'd0);
    m_nu_chg = (m_pdir != upd_i.main_dir) && ((m_pdir == upd_i.real_dir) ? (m_pu != 2'd3) : (m_pu != 2'd0));
    m_chg    = m_nc_chg || m_nu_chg;

    // Single flat 4-way pt_oh mux selects precomputed (hit, chg, nc, nu) -> 1 gate to prov_nc/prov_nu/prov_wr!
    pt_wrb_hit = |(pt_oh & t_p_hit);
    pt_p_chg   = |(pt_oh & t_p_chg);
    pt_p_nc    = ({3{pt_oh[0]}} & t_p_nc[0]) | ({3{pt_oh[1]}} & t_p_nc[1]) |
                 ({3{pt_oh[2]}} & t_p_nc[2]) | ({3{pt_oh[3]}} & t_p_nc[3]);
    pt_p_nu    = ({2{pt_oh[0]}} & t_p_nu[0]) | ({2{pt_oh[1]}} & t_p_nu[1]) |
                 ({2{pt_oh[2]}} & t_p_nu[2]) | ({2{pt_oh[3]}} & t_p_nu[3]);

    prov_nc    = pt_wrb_hit ? pt_p_nc : m_nc;
    prov_nu    = pt_wrb_hit ? pt_p_nu : m_nu;
    prov_wr    = upd_i.valid && upd_i.m.hit && (pt_p_chg || (!pt_wrb_hit && m_chg));

    need_alloc   = upd_i.valid && ((upd_i.final_pred != upd_i.real_dir) ||
                                   (!upd_i.m.hit && (upd_i.main_dir != upd_i.real_dir))) &&
                   (!upd_i.m.hit || (upd_i.m.pcpn < 2'd3));
    // Exact theorem: need_alloc => either do_alloc (1 bit in chosen_oh) or do_dec_u (t=3 has u!=0)
    has_new_fast = prov_wr || need_alloc;
    do_dec_u     = need_alloc && !any_free;

    // Flat mutually-exclusive 1-hot wp construction (chosen_oh => any_free, zero any_free on alloc!)
    for (int t = 0; t < BT_TN; t++) begin
      logic is_prov_t, is_alloc_t, is_decu_t, dw;
      logic [1:0] dec_u;
      is_prov_t       = prov_wr && pt_oh[t];
      is_alloc_t      = need_alloc && chosen_oh[t];
      is_decu_t       = do_dec_u && ge_start[t];
      wrb_prov_en[t]  = is_prov_t;
      wrb_alloc_en[t] = is_alloc_t;

      dw    = (u_eff[t][1] < u_eff[t][0]);
      dec_u = (dw ? u_eff[t][1] : u_eff[t][0]) - 2'd1;

      wp.wr_mask[t]      = is_prov_t || is_alloc_t || is_decu_t;
      wp.ent[t].is_alloc = is_alloc_t;
      wp.ent[t].u_only   = is_decu_t;
      wp.ent[t].sl       = upd_i.slot;
      wp.ent[t].way      = (is_prov_t & pw) | (is_alloc_t & free_w[t]) | (is_decu_t & dw);
      wp.ent[t].idx      = upd_i.ix.idx[t];
      wp.ent[t].tag      = ({BT_TAG_W{is_prov_t | is_alloc_t}} & upd_i.ix.tag[t]);
      wp.ent[t].cnt      = ({3{is_prov_t}}  & prov_nc) |
                           ({3{is_alloc_t}} & (upd_i.real_dir ? 3'd4 : 3'd3));
      wp.ent[t].u        = ({2{is_prov_t}}  & prov_nu) |
                           ({2{is_decu_t}}  & dec_u);
    end
  end

  // ---- T2 apply_plan_1bank: WRBypass + 1RW PAW arbitration + WrBuf=4 + deferred uhi reset ----
  logic              do_commit_item, do_rst_fire;
  bt_wb_item_t       commit_it;
  logic              rst_pend_eff;
  logic [BT_IDX_W-1:0] rst_row_eff;
  logic [1:0]        rst_sl_eff;

  always_comb begin
    logic [3:0]        lsfr_nxt;
    logic              rst_trig, has_new, port_used;
    logic [WB_PW-1:0]  h_mid;
    logic [WB_CW-1:0]  n_mid;

    lsfr_nxt     = {lsfr_q[2:0], lsfr_q[3] ^ lsfr_q[2]};
    lsfr_d       = upd_i.valid ? ((lsfr_nxt == 4'd0) ? 4'd1 : lsfr_nxt) : lsfr_q;
    // Pure-FF pre-decoded uhi reset trigger & row (cuts 32b adder completely out of SRAM WEM/ADR path!)
    rst_trig     = upd_i.valid && rst_lo_all1_q;
    if (upd_i.valid) begin
      if (rst_lo_all1_q) begin
        rst_lo_d      = '0;
        rst_lo_all1_d = 1'b0;
        rst_hi_next_d = rst_hi_next_q + BT_IDX_W'(1);
      end else begin
        rst_lo_d      = rst_lo_q + BT_URST'(1);
        rst_lo_all1_d = (&rst_lo_q[BT_URST-1:1]) && !rst_lo_q[0];
        rst_hi_next_d = rst_hi_next_q;
      end
    end else begin
      rst_lo_d      = rst_lo_q;
      rst_lo_all1_d = rst_lo_all1_q;
      rst_hi_next_d = rst_hi_next_q;
    end
    rst_pend_eff = rst_trig || rst_pend_q;
    rst_row_eff  = rst_trig ? rst_hi_next_q : rst_row_q;
    rst_sl_eff   = rst_trig ? upd_i.slot    : rst_sl_q;

    // Update WRBypass immediately BEFORE WrBuf full-drop check (matches BpuBackTage.h:355-359)
    // Speculative per-table wrb_if_alloc/wrb_if_prov BEFORE chosen_oh -> chosen_oh drives ONLY 1 final 2:1 mux!
    wrb_d     = wrb_q;
    wrb_ptr_d = wrb_ptr_q;
    for (int t = 0; t < BT_TN; t++) begin
      logic                p_en, a_en, p_hit_any, a_hit_any, do_ptr_inc;
      logic [BT_WRB_N-1:0] p_hit_oh, a_hit_oh, ptr_oh;
      logic [2:0]          a_cnt;
      bt_wrb_ent_t         p_ent, a_ent;
      p_en       = wrb_prov_en[t];
      a_en       = wrb_alloc_en[t];
      p_hit_oh   = upd_i.m.prov_way ? wrb_oh[t][1]  : wrb_oh[t][0];
      p_hit_any  = upd_i.m.prov_way ? wrb_hit[t][1] : wrb_hit[t][0];
      a_hit_oh   = free_w[t]        ? wrb_oh[t][1]  : wrb_oh[t][0];
      a_hit_any  = free_w[t]        ? wrb_hit[t][1] : wrb_hit[t][0];
      a_cnt      = upd_i.real_dir ? 3'd4 : 3'd3;
      p_ent      = '{valid: 1'b1, sl: upd_i.slot, way: upd_i.m.prov_way,
                     idx: upd_i.ix.idx[t], cnt: prov_nc, u: prov_nu};
      a_ent      = '{valid: 1'b1, sl: upd_i.slot, way: free_w[t],
                     idx: upd_i.ix.idx[t], cnt: a_cnt, u: 2'd0};
      do_ptr_inc = (p_en && !p_hit_any) || (a_en && !a_hit_any);
      for (int i = 0; i < BT_WRB_N; i++) begin
        logic        p_slot_i, a_slot_i;
        bt_wrb_ent_t wrb_if_a, wrb_base;
        ptr_oh[i]   = (wrb_ptr_q[t] == WRB_PW'(i));
        p_slot_i    = p_hit_oh[i] | (~p_hit_any & ptr_oh[i]);
        a_slot_i    = a_hit_oh[i] | (~a_hit_any & ptr_oh[i]);
        wrb_if_a    = a_slot_i ? a_ent : wrb_q[t][i];
        wrb_base    = (p_en && p_slot_i) ? p_ent : wrb_q[t][i];
        wrb_d[t][i] = a_en ? wrb_if_a : wrb_base;
      end
      if (do_ptr_inc) wrb_ptr_d[t] = wrb_ptr_q[t] + WRB_PW'(1);
    end

    // Strict 1-Bank 1RW Predict-Always-Wins arbitration
    has_new        = has_new_fast;
    port_used      = s0_late_rd;
    do_commit_item = 1'b0;
    commit_it      = wb_q[wb_h_q];
    do_rst_fire    = 1'b0;
    wb_d           = wb_q;
    h_mid          = wb_h_q;
    n_mid          = wb_n_q;

    // Priority 1: drain oldest WrBuf entry on idle S0 (pure FF wb_q[wb_h_q] + wb_nonempty_q!)
    if (!port_used && wb_nonempty_q) begin
      do_commit_item = 1'b1;
      h_mid          = wb_h_q + WB_PW'(1);
      n_mid          = wb_n_q - WB_CW'(1);
      port_used      = 1'b1;
    end

    // Priority 2 (BT_NO_DIRECT_WR): speculative write to free tail slot enq_oh[i] (cuts has_new off 480 FFs)
    begin
      logic                  can_enq;
      logic [WB_PW-1:0]      enq_idx;
      logic [BT_WRBUF_N-1:0] enq_oh;
      can_enq = (n_mid < WB_CW'(BT_WRBUF_N));
      enq_idx = WB_PW'(h_mid + WB_PW'(n_mid));
      for (int i = 0; i < BT_WRBUF_N; i++) begin
        enq_oh[i] = can_enq && (enq_idx == WB_PW'(i));
        if (enq_oh[i]) wb_d[i] = wp;
      end
      if (can_enq && has_new) n_mid = n_mid + WB_CW'(1);
    end

    // Priority 3: deferred 1RW useful reset on completely idle S0 cycle
    rst_pend_d = rst_pend_eff;
    rst_row_d  = rst_row_eff;
    rst_sl_d   = rst_sl_eff;
    if (!port_used && rst_pend_eff) begin
      do_rst_fire = 1'b1;
      rst_pend_d  = 1'b0;
    end

    wb_h_d        = h_mid;
    wb_n_d        = n_mid;
    wb_nonempty_d = (n_mid != '0);
  end

  // ---- 8 x sm12_hsrf_512x72_wm Pure 1RW SRAMs (4 tables x 2 ways, 512 x 68b, MASK_W=68) ----
  logic [WORD_W-1:0] sram_rdata [BT_TN * BT_WAYS];
  logic [FTB_SLOTS-1:0] rst_sl_oh;
  always_comb begin
    for (int sl = 0; sl < FTB_SLOTS; sl++) rst_sl_oh[sl] = (rst_sl_eff == 2'(sl));
  end

  for (genvar t = 0; t < BT_TN; t++) begin : g_bt_t
    for (genvar w = 0; w < BT_WAYS; w++) begin : g_bt_w
      logic                 tw_wr, tw_rst, tw_en, tw_we;
      logic [BT_IDX_W-1:0]  tw_addr;
      logic [WORD_W-1:0]    tw_wdata, tw_wmask;
      logic [FTB_SLOTS-1:0] wr_sl_oh;
      bt_wr_tbl_t           we_t;

      assign we_t   = commit_it.ent[t];
      assign tw_wr  = do_commit_item && commit_it.wr_mask[t] && (we_t.way == 1'(w));
      assign tw_rst = do_rst_fire;
      assign tw_en  = s0_late_rd || tw_wr || tw_rst;
      assign tw_we  = !s0_late_rd && (tw_wr || tw_rst);

      always_comb begin
        logic [16:0] lane_d;
        tw_addr = s0_late_rd ? s0_ix.idx[t] : (tw_wr ? we_t.idx : rst_row_eff);
        // Decouple wdata & non-u[1] wmask completely from tw_rst (rst only writes 0 to useful[1] bit 16!)
        lane_d  = tw_wr ? {we_t.u, we_t.tag, we_t.cnt} : 17'd0;
        tw_wdata = {4{lane_d}};
        tw_wmask = '0;
        for (int sl = 0; sl < FTB_SLOTS; sl++) begin
          logic m_u1, m_u0, m_tag, m_cnt;
          wr_sl_oh[sl] = (we_t.sl == 2'(sl));
          m_u1  = (tw_wr && wr_sl_oh[sl]) || (tw_rst && rst_sl_oh[sl]);
          m_u0  = tw_wr && wr_sl_oh[sl];
          m_tag = tw_wr && we_t.is_alloc && wr_sl_oh[sl];
          m_cnt = tw_wr && !we_t.u_only && wr_sl_oh[sl];
          tw_wmask[sl * 17 +: 17] = {m_u1, m_u0, {12{m_tag}}, {3{m_cnt}}};
        end
      end

      ttg_sram_1rw #(
        .DEPTH   (BT_SETS),
        .WIDTH   (WORD_W),
        .MASK_W  (WORD_W),
        .INIT_VAL({WORD_W{1'b0}}),
        .TAG     ("BPU_BTAGE")
      ) u_sram (
        .clk         (clk),
        .rst_n       (rst_n),
        .rst_sw_addr (rst_sw_addr),
        .en          (tw_en),
        .we          (tw_we),
        .addr        (tw_addr),
        .wdata       (tw_wdata),
        .wmask       (tw_wmask),
        .rdata       (sram_rdata[t * BT_WAYS + w]),
        .sram_cfg    (sram_cfg)
      );
    end
  end

  // ---- S1: 12b tag compare & 4-table 2-way longest-history select -> latch s2_bt_pre_q ----
  always_comb begin
    /* verilator lint_off UNUSEDSIGNAL */
    bt_ix_t s1_ix;
    /* verilator lint_on UNUSEDSIGNAL */
    s1_ix          = make_btage_index(s1_base, s1_bt_fh);
    s2_pre_d       = '0;
    s2_pre_d.valid = s1_valid && s1_rd_v_q;
    s2_pre_d.ix    = '{idx: s1_idx_q, tag: s1_ix.tag};

    for (int sl = 0; sl < FTB_SLOTS; sl++) begin
      logic [BT_TN-1:0]       h0_v, h1_v, thit;
      logic [BT_TN-1:0][2:0]  t_cnt;
      logic [BT_TN-1:0][1:0]  t_u;
      logic                   h_hit, l_hit, h_way, l_way;
      logic [2:0]             h_cnt, l_cnt;
      logic [1:0]             h_u, l_u;
      for (int t = 0; t < BT_TN; t++) begin
        logic [16:0] e0, e1;
        logic [11:0] d0, d1;
        e0 = sram_rdata[t * BT_WAYS + 0][sl * 17 +: 17];
        e1 = sram_rdata[t * BT_WAYS + 1][sl * 17 +: 17];
        s2_pre_d.s[sl].useful[t][0] = e0[16:15];
        s2_pre_d.s[sl].useful[t][1] = e1[16:15];
        // Explicit 3xNOR4+AND3 12-bit tag compare (3 gates from SRAM Q -> h0/h1!)
        d0      = e0[14:3] ^ s1_ix.tag[t];
        d1      = e1[14:3] ^ s1_ix.tag[t];
        h0_v[t] = ~(|d0[3:0]) & ~(|d0[7:4]) & ~(|d0[11:8]);
        h1_v[t] = ~(|d1[3:0]) & ~(|d1[7:4]) & ~(|d1[11:8]);
        thit[t] = h0_v[t] || h1_v[t];
        t_cnt[t] = h0_v[t] ? e0[2:0]   : e1[2:0];
        t_u[t]   = h0_v[t] ? e0[16:15] : e1[16:15];
      end
      // Balanced 2-level pair tree H={3,2} || L={1,0} (0.71ns reg->reg vs 0.76ns!)
      h_hit    = thit[3] | thit[2];
      l_hit    = thit[1] | thit[0];
      h_way    = thit[3] ? !h0_v[3] : !h0_v[2];
      l_way    = thit[1] ? !h0_v[1] : (thit[0] ? !h0_v[0] : 1'b0);
      h_cnt    = thit[3] ? t_cnt[3] : t_cnt[2];
      l_cnt[2] = thit[1] ? t_cnt[1][2] : (!thit[0] | t_cnt[0][2]);
      l_cnt[1] = thit[1] ? t_cnt[1][1] : ( thit[0] & t_cnt[0][1]);
      l_cnt[0] = thit[1] ? t_cnt[1][0] : ( thit[0] & t_cnt[0][0]);
      h_u      = thit[3] ? t_u[3] : t_u[2];
      l_u      = thit[1] ? t_u[1] : (thit[0] ? t_u[0] : 2'd0);

      s2_pre_d.s[sl].hit      = h_hit | l_hit;
      s2_pre_d.s[sl].pcpn     = {h_hit, h_hit ? thit[3] : thit[1]};
      s2_pre_d.s[sl].prov_way = h_hit ? h_way : l_way;
      s2_pre_d.s[sl].prov_cnt = h_hit ? h_cnt : l_cnt;
      s2_pre_d.s[sl].prov_u   = h_hit ? h_u   : l_u;
    end
  end

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      s1_rd_v_q     <= 1'b0;
      s1_idx_q      <= '0;
      s2_pre_q      <= '0;
      lsfr_q        <= 4'd8;
      rst_lo_q      <= '0;
      rst_lo_all1_q <= 1'b0;
      rst_hi_next_q <= BT_IDX_W'(1);
      rst_pend_q    <= 1'b0;
      rst_row_q     <= '0;
      rst_sl_q      <= '0;
      wrb_q         <= '0;
      wrb_ptr_q     <= '0;
      wb_q          <= '0;
      wb_h_q        <= '0;
      wb_n_q        <= '0;
      wb_nonempty_q <= 1'b0;
    end else begin
      s1_rd_v_q     <= s0_late_rd;
      if (s0_late_rd) s1_idx_q <= s0_ix.idx;
      s2_pre_q.valid <= s2_pre_d.valid;
      if (s2_pre_d.valid) begin
        s2_pre_q.ix <= s2_pre_d.ix;
        s2_pre_q.s  <= s2_pre_d.s;
      end
      lsfr_q        <= lsfr_d;
      rst_lo_q      <= rst_lo_d;
      rst_lo_all1_q <= rst_lo_all1_d;
      rst_hi_next_q <= rst_hi_next_d;
      rst_pend_q    <= rst_pend_d;
      rst_row_q     <= rst_row_d;
      rst_sl_q      <= rst_sl_d;
      wrb_q         <= wrb_d;
      wrb_ptr_q     <= wrb_ptr_d;
      wb_q          <= wb_d;
      wb_h_q        <= wb_h_d;
      wb_n_q        <= wb_n_d;
      wb_nonempty_q <= wb_nonempty_d;
    end
  end

  assign s2_bt_pre_o = s2_pre_q;

`ifndef SYNTHESIS
  logic [BT_URST+BT_IDX_W-1:0] dbg_reset_cnt_q;
  always_ff @(posedge clk) begin
    if (!rst_n) dbg_reset_cnt_q <= '0;
    else if (upd_i.valid) dbg_reset_cnt_q <= dbg_reset_cnt_q + (BT_URST + BT_IDX_W)'(1);
  end
  assert property (@(posedge clk) disable iff (!rst_n) rst_lo_q === dbg_reset_cnt_q[BT_URST-1:0]);
  assert property (@(posedge clk) disable iff (!rst_n) rst_lo_all1_q === (&dbg_reset_cnt_q[BT_URST-1:0]));
  assert property (@(posedge clk) disable iff (!rst_n)
    rst_hi_next_q === (dbg_reset_cnt_q[BT_URST +: BT_IDX_W] + BT_IDX_W'(1)));
  assert property (@(posedge clk) disable iff (!rst_n) wb_nonempty_q === (wb_n_q != '0));
  assert property (@(posedge clk) disable iff (!rst_n) has_new_fast === (upd_i.valid && (|wp.wr_mask)));
  assert property (@(posedge clk) disable iff (!rst_n) !(s0_late_rd && (do_commit_item || do_rst_fire)));
  assert property (@(posedge clk) disable iff (!rst_n) !(do_commit_item && do_rst_fire));
  assert property (@(posedge clk) disable iff (!rst_n) wb_n_q <= WB_CW'(BT_WRBUF_N));
  always_ff @(posedge clk) begin
    if (rst_n) begin
      for (int t = 0; t < BT_TN; t++) begin
        for (int i = 0; i < BT_WRB_N; i++) begin
          for (int j = i + 1; j < BT_WRB_N; j++) begin
            if (wrb_q[t][i].valid && wrb_q[t][j].valid &&
                (wrb_q[t][i].sl == wrb_q[t][j].sl) &&
                (wrb_q[t][i].way == wrb_q[t][j].way) &&
                (wrb_q[t][i].idx == wrb_q[t][j].idx))
              $error("bpu_back_tage: duplicate wrb key tbl=%0d slots %0d,%0d", t, i, j);
          end
        end
      end
    end
  end
`endif

  logic unused_ok;
  assign unused_ok = ^{s0_ix.tag, upd_i.m.used, s0_base[XLEN_BITS-1:33], s0_base[0],
                       s1_base[XLEN_BITS-1:33], s1_base[0]};

endmodule
`default_nettype wire
