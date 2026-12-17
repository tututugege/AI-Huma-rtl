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
  logic [31:0]                        reset_cnt_q, reset_cnt_d;
  logic [BT_TN-1:0]                   rst_pend_q, rst_pend_d;
  logic [BT_IDX_W-1:0]                rst_row_q, rst_row_d;
  logic [1:0]                         rst_sl_q, rst_sl_d;

  bt_wrb_ent_t [BT_TN-1:0][BT_WRB_N-1:0] wrb_q, wrb_d;
  logic [BT_TN-1:0][WRB_PW-1:0]          wrb_ptr_q, wrb_ptr_d;

  bt_wb_item_t [BT_WRBUF_N-1:0]       wb_q, wb_d;
  logic [WB_PW-1:0]                   wb_h_q, wb_h_d;
  logic [WB_CW-1:0]                   wb_n_q, wb_n_d;

  // ---- S0 index computation (pure FF) ----
  bt_ix_t s0_ix;
  assign s0_ix = make_btage_index(s0_base, s0_bt_fh);

  // ---- T2 WRBypass lookup + compute_plan (Ref: BackTage::compute_plan) ----
  logic [BT_TN-1:0][BT_WAYS-1:0]       wrb_hit;
  logic [BT_TN-1:0][BT_WAYS-1:0][2:0]  wrb_cnt;
  logic [BT_TN-1:0][BT_WAYS-1:0][1:0]  wrb_u;
  logic [BT_TN-1:0][BT_WRB_N-1:0]      wrb_upd_hit_oh;

  always_comb begin
    for (int t = 0; t < BT_TN; t++) begin
      for (int w = 0; w < BT_WAYS; w++) begin
        logic [BT_WRB_N-1:0] oh;
        logic [2:0]          c_or;
        logic [1:0]          u_or;
        c_or = 3'd0;
        u_or = 2'd0;
        for (int i = 0; i < BT_WRB_N; i++) begin
          oh[i] = wrb_q[t][i].valid && (wrb_q[t][i].sl == upd_i.slot) &&
                  (wrb_q[t][i].way == 1'(w)) && (wrb_q[t][i].idx == upd_i.ix.idx[t]);
          if (oh[i]) begin
            c_or |= wrb_q[t][i].cnt;
            u_or |= wrb_q[t][i].u;
          end
        end
        wrb_hit[t][w] = |oh;
        wrb_cnt[t][w] = c_or;
        wrb_u[t][w]   = u_or;
      end
    end
  end

  bt_wb_item_t                 wp;
  logic [BT_TN-1:0]            cand_free, free_w, chosen_oh;
  logic [BT_TN-1:0]            free_pick_oh [2];
  logic [1:0]                  free_pick_v;
  logic [BT_TN-1:0][BT_WAYS-1:0][1:0] u_eff;

  always_comb begin
    logic [2:0] start_t;
    start_t = upd_i.m.hit ? ({1'b0, upd_i.m.pcpn} + 3'd1) : 3'd0;
    for (int t = 0; t < BT_TN; t++) begin
      logic [1:0] nz;
      nz = 2'b00;
      for (int w = 0; w < BT_WAYS; w++) begin
        u_eff[t][w] = wrb_hit[t][w] ? wrb_u[t][w] : upd_i.m.useful[t][w];
        nz[w]       = (u_eff[t][w] == 2'd0);
      end
      free_w[t]    = (nz == 2'b11) ? lsfr_q[0] : (nz[0] ? 1'b0 : 1'b1);
      cand_free[t] = (3'(t) >= start_t) && (|nz);
    end
  end

  ttg_pick_k #(.N(BT_TN), .K(2)) u_bt_free_pick (
    .req    (cand_free),
    .pick_oh(free_pick_oh),
    .valid  (free_pick_v)
  );
  assign chosen_oh = (free_pick_v[1] && (lsfr_q[1:0] == 2'b00)) ? free_pick_oh[1] : free_pick_oh[0];

  always_comb begin
    logic       prov_wr, need_alloc, do_alloc, do_dec_u;
    logic [1:0] pt, pu, nu;
    logic       pw, pdir;
    logic [2:0] pc, nc, start_t;

    wp       = '0;
    pt       = upd_i.m.pcpn;
    pw       = upd_i.m.prov_way;
    pc       = wrb_hit[pt][pw] ? wrb_cnt[pt][pw] : upd_i.m.prov_cnt;
    pu       = wrb_hit[pt][pw] ? wrb_u[pt][pw]   : upd_i.m.useful[pt][pw];
    pdir     = pc[2];
    nc       = upd_i.real_dir ? ((pc < 3'd7) ? (pc + 3'd1) : 3'd7)
                              : ((pc > 3'd0) ? (pc - 3'd1) : 3'd0);
    nu       = pu;
    if (pdir != upd_i.main_dir) begin
      if (pdir == upd_i.real_dir) nu = (pu < 2'd3) ? (pu + 2'd1) : 2'd3;
      else                        nu = (pu > 2'd0) ? (pu - 2'd1) : 2'd0;
    end
    prov_wr = upd_i.valid && upd_i.m.hit && ((nc != pc) || (nu != pu));

    need_alloc = upd_i.valid && ((upd_i.final_pred != upd_i.real_dir) ||
                                 (!upd_i.m.hit && (upd_i.main_dir != upd_i.real_dir))) &&
                 (!upd_i.m.hit || (upd_i.m.pcpn < 2'd3));
    do_alloc   = need_alloc &&  free_pick_v[0];
    do_dec_u   = need_alloc && !free_pick_v[0];
    start_t    = upd_i.m.hit ? ({1'b0, upd_i.m.pcpn} + 3'd1) : 3'd0;

    for (int t = 0; t < BT_TN; t++) begin
      logic dw;
      dw = (u_eff[t][1] < u_eff[t][0]) ? 1'b1 : 1'b0;
      if (u_eff[t][dw] == 2'd0) dw = ~dw;

      if (prov_wr && (pt == 2'(t))) begin
        wp.wr_mask[t] = 1'b1;
        wp.ent[t]     = '{is_alloc: 1'b0, u_only: 1'b0, sl: upd_i.slot, way: pw,
                          idx: upd_i.ix.idx[t], tag: upd_i.ix.tag[t], cnt: nc, u: nu};
      end else if (do_alloc && chosen_oh[t]) begin
        wp.wr_mask[t] = 1'b1;
        wp.ent[t]     = '{is_alloc: 1'b1, u_only: 1'b0, sl: upd_i.slot, way: free_w[t],
                          idx: upd_i.ix.idx[t], tag: upd_i.ix.tag[t],
                          cnt: upd_i.real_dir ? 3'd4 : 3'd3, u: 2'd0};
      end else if (do_dec_u && (3'(t) >= start_t) && (u_eff[t][dw] != 2'd0)) begin
        wp.wr_mask[t] = 1'b1;
        wp.ent[t]     = '{is_alloc: 1'b0, u_only: 1'b1, sl: upd_i.slot, way: dw,
                          idx: upd_i.ix.idx[t], tag: '0, cnt: '0, u: u_eff[t][dw] - 2'd1};
      end
    end
  end

  // ---- T2 apply_plan_1bank: WRBypass + 1RW PAW arbitration + WrBuf=4 + deferred uhi reset ----
  logic              do_commit_item, do_rst_fire;
  bt_wb_item_t       commit_it;
  logic [BT_TN-1:0]  rst_pend_eff;
  logic [BT_IDX_W-1:0] rst_row_eff;
  logic [1:0]        rst_sl_eff;

  always_comb begin
    logic [3:0]        lsfr_nxt;
    logic              rst_trig, has_new, port_used;
    logic [WB_PW-1:0]  h_mid;
    logic [WB_CW-1:0]  n_mid;

    lsfr_nxt     = {lsfr_q[2:0], lsfr_q[3] ^ lsfr_q[2]};
    lsfr_d       = upd_i.valid ? ((lsfr_nxt == 4'd0) ? 4'd1 : lsfr_nxt) : lsfr_q;
    reset_cnt_d  = upd_i.valid ? (reset_cnt_q + 32'd1) : reset_cnt_q;
    rst_trig     = upd_i.valid && (reset_cnt_d[BT_URST-1:0] == '0);
    rst_pend_eff = rst_trig ? {BT_TN{1'b1}} : rst_pend_q;
    rst_row_eff  = rst_trig ? reset_cnt_d[BT_URST +: BT_IDX_W] : rst_row_q;
    rst_sl_eff   = rst_trig ? upd_i.slot : rst_sl_q;

    // Update WRBypass immediately BEFORE WrBuf full-drop check (matches BpuBackTage.h:355-359)
    wrb_d     = wrb_q;
    wrb_ptr_d = wrb_ptr_q;
    for (int t = 0; t < BT_TN; t++) begin
      wrb_upd_hit_oh[t] = '0;
      if (upd_i.valid && wp.wr_mask[t] && !wp.ent[t].u_only) begin
        for (int i = 0; i < BT_WRB_N; i++) begin
          wrb_upd_hit_oh[t][i] = wrb_q[t][i].valid &&
                                 (wrb_q[t][i].sl  == wp.ent[t].sl) &&
                                 (wrb_q[t][i].way == wp.ent[t].way) &&
                                 (wrb_q[t][i].idx == wp.ent[t].idx);
        end
        if (|wrb_upd_hit_oh[t]) begin
          for (int i = 0; i < BT_WRB_N; i++) begin
            if (wrb_upd_hit_oh[t][i]) begin
              wrb_d[t][i].cnt = wp.ent[t].cnt;
              wrb_d[t][i].u   = wp.ent[t].u;
            end
          end
        end else begin
          wrb_d[t][wrb_ptr_q[t]] = '{valid: 1'b1, sl: wp.ent[t].sl, way: wp.ent[t].way,
                                     idx: wp.ent[t].idx, cnt: wp.ent[t].cnt, u: wp.ent[t].u};
          wrb_ptr_d[t]           = wrb_ptr_q[t] + WRB_PW'(1);
        end
      end
    end

    // Strict 1-Bank 1RW Predict-Always-Wins arbitration
    has_new        = upd_i.valid && (|wp.wr_mask);
    port_used      = s0_late_rd;
    do_commit_item = 1'b0;
    commit_it      = '0;
    do_rst_fire    = 1'b0;
    wb_d           = wb_q;
    h_mid          = wb_h_q;
    n_mid          = wb_n_q;

    // Priority 1: drain oldest WrBuf entry on idle S0
    if (!port_used && (wb_n_q != '0)) begin
      do_commit_item = 1'b1;
      commit_it      = wb_q[wb_h_q];
      h_mid          = wb_h_q + WB_PW'(1);
      n_mid          = wb_n_q - WB_CW'(1);
      port_used      = 1'b1;
    end

    // Priority 2: new T2 write (direct write if port still free, else enqueue into post-pop WrBuf)
    if (has_new) begin
      if (!port_used) begin
        do_commit_item = 1'b1;
        commit_it      = wp;
        port_used      = 1'b1;
      end else if (n_mid < WB_CW'(BT_WRBUF_N)) begin
        wb_d[WB_PW'(h_mid + WB_PW'(n_mid))] = wp;
        n_mid = n_mid + WB_CW'(1);
      end
    end

    // Priority 3: deferred 1RW useful reset on completely idle S0 cycle
    rst_pend_d = rst_pend_eff;
    rst_row_d  = rst_row_eff;
    rst_sl_d   = rst_sl_eff;
    if (!port_used && (|rst_pend_eff)) begin
      do_rst_fire = 1'b1;
      rst_pend_d  = '0;
    end

    wb_h_d = h_mid;
    wb_n_d = n_mid;
  end

  // ---- 8 x sm12_hsrf_512x72_wm Pure 1RW SRAMs (4 tables x 2 ways, 512 x 68b, MASK_W=68) ----
  logic [WORD_W-1:0] sram_rdata [BT_TN * BT_WAYS];

  for (genvar t = 0; t < BT_TN; t++) begin : g_bt_t
    for (genvar w = 0; w < BT_WAYS; w++) begin : g_bt_w
      logic                tw_wr, tw_rst, tw_en, tw_we;
      logic [BT_IDX_W-1:0] tw_addr;
      logic [WORD_W-1:0]   tw_wdata, tw_wmask;
      bt_wr_tbl_t          we_t;

      assign we_t  = commit_it.ent[t];
      assign tw_wr = do_commit_item && commit_it.wr_mask[t] && (we_t.way == 1'(w));
      assign tw_rst = do_rst_fire && rst_pend_eff[t];
      assign tw_en = s0_late_rd || tw_wr || tw_rst;
      assign tw_we = !s0_late_rd && (tw_wr || tw_rst);

      always_comb begin
        logic [16:0] lane_d, lane_m;
        logic [1:0]  wr_sl;
        tw_addr  = s0_ix.idx[t];
        lane_d   = 17'd0;
        lane_m   = 17'd0;
        wr_sl    = 2'd0;
        if (!s0_late_rd) begin
          if (tw_wr) begin
            tw_addr = we_t.idx;
            wr_sl   = we_t.sl;
            if (we_t.is_alloc) begin
              lane_d = {we_t.u, we_t.tag, we_t.cnt};
              lane_m = 17'h1ffff;
            end else if (we_t.u_only) begin
              lane_d = {we_t.u, 15'd0};
              lane_m = 17'h18000;
            end else begin
              lane_d = {we_t.u, 12'd0, we_t.cnt};
              lane_m = 17'h18007;
            end
          end else if (tw_rst) begin
            tw_addr = rst_row_eff;
            wr_sl   = rst_sl_eff;
            lane_d  = 17'd0;
            lane_m  = 17'h10000; // clears useful[1] (useful &= 1)
          end
        end
        tw_wdata = {4{lane_d}};
        tw_wmask = '0;
        case (wr_sl)
          2'd0:    tw_wmask[16:0]  = lane_m;
          2'd1:    tw_wmask[33:17] = lane_m;
          2'd2:    tw_wmask[50:34] = lane_m;
          default: tw_wmask[67:51] = lane_m;
        endcase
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
      logic [BT_TN-1:0]      thit, tway;
      logic [BT_TN-1:0][2:0] tcnt;
      logic [BT_TN-1:0][1:0] tu;
      for (int t = 0; t < BT_TN; t++) begin
        logic [16:0] e0, e1;
        logic        h0, h1;
        e0 = sram_rdata[t * BT_WAYS + 0][sl * 17 +: 17];
        e1 = sram_rdata[t * BT_WAYS + 1][sl * 17 +: 17];
        s2_pre_d.s[sl].useful[t][0] = e0[16:15];
        s2_pre_d.s[sl].useful[t][1] = e1[16:15];
        h0      = (e0[14:3] == s1_ix.tag[t]);
        h1      = (e1[14:3] == s1_ix.tag[t]);
        thit[t] = h0 || h1;
        tway[t] = h0 ? 1'b0 : 1'b1;
        tcnt[t] = h0 ? e0[2:0]   : e1[2:0];
        tu[t]   = h0 ? e0[16:15] : e1[16:15];
      end
      s2_pre_d.s[sl].hit = |thit;
      if (thit[3]) begin
        s2_pre_d.s[sl].pcpn     = 2'd3;
        s2_pre_d.s[sl].prov_way = tway[3];
        s2_pre_d.s[sl].prov_cnt = tcnt[3];
        s2_pre_d.s[sl].prov_u   = tu[3];
      end else if (thit[2]) begin
        s2_pre_d.s[sl].pcpn     = 2'd2;
        s2_pre_d.s[sl].prov_way = tway[2];
        s2_pre_d.s[sl].prov_cnt = tcnt[2];
        s2_pre_d.s[sl].prov_u   = tu[2];
      end else if (thit[1]) begin
        s2_pre_d.s[sl].pcpn     = 2'd1;
        s2_pre_d.s[sl].prov_way = tway[1];
        s2_pre_d.s[sl].prov_cnt = tcnt[1];
        s2_pre_d.s[sl].prov_u   = tu[1];
      end else if (thit[0]) begin
        s2_pre_d.s[sl].pcpn     = 2'd0;
        s2_pre_d.s[sl].prov_way = tway[0];
        s2_pre_d.s[sl].prov_cnt = tcnt[0];
        s2_pre_d.s[sl].prov_u   = tu[0];
      end else begin
        s2_pre_d.s[sl].pcpn     = 2'd0;
        s2_pre_d.s[sl].prov_way = 1'b0;
        s2_pre_d.s[sl].prov_cnt = 3'd4;
        s2_pre_d.s[sl].prov_u   = 2'd0;
      end
    end
  end

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      s1_rd_v_q   <= 1'b0;
      s1_idx_q    <= '0;
      s2_pre_q    <= '0;
      lsfr_q      <= 4'd8;
      reset_cnt_q <= 32'd0;
      rst_pend_q  <= '0;
      rst_row_q   <= '0;
      rst_sl_q    <= '0;
      wrb_q       <= '0;
      wrb_ptr_q   <= '0;
      wb_q        <= '0;
      wb_h_q      <= '0;
      wb_n_q      <= '0;
    end else begin
      s1_rd_v_q   <= s0_late_rd;
      if (s0_late_rd) s1_idx_q <= s0_ix.idx;
      s2_pre_q.valid <= s2_pre_d.valid;
      if (s2_pre_d.valid) begin
        s2_pre_q.ix <= s2_pre_d.ix;
        s2_pre_q.s  <= s2_pre_d.s;
      end
      lsfr_q      <= lsfr_d;
      reset_cnt_q <= reset_cnt_d;
      rst_pend_q  <= rst_pend_d;
      rst_row_q   <= rst_row_d;
      rst_sl_q    <= rst_sl_d;
      wrb_q       <= wrb_d;
      wrb_ptr_q   <= wrb_ptr_d;
      wb_q        <= wb_d;
      wb_h_q      <= wb_h_d;
      wb_n_q      <= wb_n_d;
    end
  end

  assign s2_bt_pre_o = s2_pre_q;

`ifndef SYNTHESIS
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
