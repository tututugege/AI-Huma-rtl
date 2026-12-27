// Randomized + directed equivalence test for Unified S3 Late-Override BPU components:
//   1. bpu_hist_vec (1024b ring + ex_fh/sc_fh/bt_fh t=0 decoupled update vs bit-by-bit HistRing::push)
//   2. bpu_sc (8x 1RW SRAM + S1 psum/16x bsum + BW0 parity init + Q=4 RMW vs behavioral CompactSc)
//   3. bpu_back_tage (8x 1RW SRAM + S1 tag-match + WRBypass + WrBuf=4 + uhi rst vs behavioral BackTage)
//   4. bpu_loop_hw (64e 16x4 + ovl16 CAM + 8-lane commit + apply_s2 + refetch vs behavioral LoopPredHw)
//   5. bpu_s2_late_eval + bpu_ctl + bpu_cmd (L_hw > SC > BackTAGE > S2 + slot_diff_s2 + S3 patch arbitration)
// Supports FAULT_INJ = 1..4 to verify mismatch detection catches bugs in each subsystem!
`default_nettype none

module tb_bpu_s3_late
  import ttg_cfg_pkg::*;
  import bpu_pkg::*;
  import bpu_stage_pkg::*;
  import bpu_types_pkg::*;
  import ttg_sram_pkg::*;
#(
  parameter int NCYC      = 100000,
  parameter int FAULT_INJ = 0
) ();

  logic clk = 1'b0;
  logic rst_n = 1'b0;
  logic [SRAM_SWEEP_AW-1:0] rst_sw_addr = '0;
  sram_cfg_t sram_cfg = DEFAULT_SRAM_CFG;

  longint unsigned rng = 64'h9e3779b97f4a7c15;
  function automatic longint unsigned rnd();
    rng ^= rng << 13;
    rng ^= rng >> 7;
    rng ^= rng << 17;
    return rng;
  endfunction

  // =========================================================================
  // 1. DUT: bpu_hist_vec (1024b ring + ex_fh + sc_fh + bt_fh)
  // =========================================================================
  hist_t       hv_in, hv_out;
  logic [3:0]  hv_sym_n;
  logic [23:0] hv_d;

  bpu_hist_vec #(.MAX_SYM(1)) u_dut_hv (
    .h     (hv_in),
    .sym_n (hv_sym_n),
    .d     (hv_d),
    .h_next(hv_out)
  );

  function automatic hist_t ref_hist_push_bit(input hist_t h, input logic dir);
    hist_t n;
    n = h;
    for (int i = 0; i < EX_TN; i++) begin
      logic [HR_PTR_W-1:0] p;
      logic ob;
      p  = h.head - HR_PTR_W'(ex_ghr_len(i));
      ob = h.ring[p];
      for (int k = 0; k < EX_FH_K; k++) begin
        int unsigned fl;
        logic [EX_FH_W-1:0] v, msk;
        logic hi;
        fl  = ex_fh_len(k);
        msk = EX_FH_W'((32'd1 << fl) - 32'd1);
        v   = h.ex_fh[k][i];
        hi  = v[fl - 1];
        v   = ((v << 1) & msk) | EX_FH_W'(dir ^ hi);
        v   = v ^ (EX_FH_W'(ob) << (ex_ghr_len(i) % fl));
        n.ex_fh[k][i] = v;
      end
    end
    // SC f0 (L=4), f1 (L=10), f2 (L=40)
    begin
      logic ob0, ob1, ob2;
      logic [8:0] v0, v1, v2;
      ob0 = h.ring[h.head - HR_PTR_W'(4)];
      ob1 = h.ring[h.head - HR_PTR_W'(10)];
      ob2 = h.ring[h.head - HR_PTR_W'(40)];
      v0  = {5'd0, h.sc_fh.f0};
      v0  = {v0[7:0], dir ^ v0[8]} ^ (9'(ob0) << (4 % 9));
      v1  = {h.sc_fh.f1[7:0], dir ^ h.sc_fh.f1[8]} ^ (9'(ob1) << (10 % 9));
      v2  = {h.sc_fh.f2[7:0], dir ^ h.sc_fh.f2[8]} ^ (9'(ob2) << (40 % 9));
      n.sc_fh.f0 = v0[3:0];
      n.sc_fh.f1 = v1;
      n.sc_fh.f2 = v2;
    end
    // BackTAGE f0(9b), f1(12b), f2(11b)
    for (int i = 0; i < BT_TN; i++) begin
      logic ob;
      int unsigned gl;
      gl = bt_ghr_len(i);
      ob = h.ring[h.head - HR_PTR_W'(gl)];
      n.bt_fh.f0[i] = {h.bt_fh.f0[i][7:0],  dir ^ h.bt_fh.f0[i][8]}  ^ (9'(ob)  << (gl % 9));
      n.bt_fh.f1[i] = {h.bt_fh.f1[i][10:0], dir ^ h.bt_fh.f1[i][11]} ^ (12'(ob) << (gl % 12));
      n.bt_fh.f2[i] = {h.bt_fh.f2[i][9:0],  dir ^ h.bt_fh.f2[i][10]} ^ (11'(ob) << (gl % 11));
    end
    n.ring[h.head] = dir;
    n.head         = h.head + HR_PTR_W'(1);
    return n;
  endfunction

  // =========================================================================
  // 2. DUT: bpu_sc (8x 1RW SRAM + RMW Q=4 + dynamic thresholds)
  // =========================================================================
  logic                   sc_s0_rd, sc_s1_v;
  logic [XLEN_BITS-1:0]   sc_s0_base, sc_s1_base, sc_s2_base;
  sc_fh_t                 sc_s0_fh;
  sc_scalar_ck_t          sc_s0_ck;
  logic [SC_BLKLHT_B-1:0] sc_s0_lht;
  sc_s2_pre_t             sc_s2_pre;
  logic [7:0]             sc_upd_th_hi;
  logic signed [6:0]      sc_pupd_th;
  logic                   sc_fh_neg, sc_sh_neg;
  sc_upd_req_t            sc_upd_req;

  bpu_sc u_dut_sc (
    .clk, .rst_n, .rst_sw_addr, .sram_cfg,
    .s0_late_rd(sc_s0_rd), .s0_base(sc_s0_base), .s0_sc_fh(sc_s0_fh), .s0_sc_ck(sc_s0_ck), .s0_blk_lht(sc_s0_lht),
    .s1_valid(sc_s1_v), .s1_base(sc_s1_base), .s2_base(sc_s2_base),
    .s2_sc_pre_o(sc_s2_pre), .s2_upd_th_hi_o(sc_upd_th_hi), .s2_pupd_th_o(sc_pupd_th),
    .s2_first_h_neg_o(sc_fh_neg), .s2_second_h_neg_o(sc_sh_neg),
    .upd_req_i(sc_upd_req)
  );

  // Behavioral reference for CompactSc
  byte signed ref_sc_tbl [SC_TBL_N][FTB_SLOTS][4][512];
  int         ref_sc_upd_th;
  int         ref_sc_pupd [SC_UPD_N];
  int         ref_sc_fh, ref_sc_sh;
  sc_upd_req_t ref_sc_q [SC_RMW_Q_N];
  int         ref_sc_qh, ref_sc_qn;
  logic       ref_sc_rd_v, ref_sc_cmp_v, ref_sc_wb_v;
  sc_upd_req_t ref_sc_rd_req, ref_sc_cmp_req;
  byte signed ref_sc_rd_w [SC_TBL_N];
  byte signed ref_sc_cmp_w [SC_TBL_N];
  int         ref_sc_wb_slot;
  logic       ref_sc_wb_tp;
  logic [9:0] ref_sc_wb_mask;
  sc_ix_t     ref_sc_wb_ix;
  logic [2:0][1:0] ref_sc_wb_bway;
  byte signed ref_sc_wb_nv [SC_TBL_N];
  sc_s2_pre_t ref_sc_s1_pre, ref_sc_s2_pre;

  function automatic int ref_sc_tbl_rd(input int t, input int sl, input int way, input int idx);
    return int'(ref_sc_tbl[t][sl][way][idx]);
  endfunction

  task automatic ref_sc_init();
    int iv_b [4]  = '{-16, 15, -1, 0};
    int iv_sk [4] = '{-4, 3, -16, 15};
    int iv_bk [4] = '{-8, 7, -1, 0};
    for (int t = 0; t < SC_TBL_N; t++)
      for (int sl = 0; sl < FTB_SLOTS; sl++)
        for (int w = 0; w < 4; w++)
          for (int j = 0; j < 512; j++) begin
            if (t == 0)      ref_sc_tbl[t][sl][w][j] = byte'(iv_b[w]);
            else if (t == 1) ref_sc_tbl[t][sl][w][j] = byte'(iv_sk[w]);
            else if (t == 2) ref_sc_tbl[t][sl][w][j] = byte'(iv_bk[w]);
            else             ref_sc_tbl[t][sl][w][j] = ((j & 1) != 0) ? 8'sd0 : -8'sd1;
          end
    ref_sc_upd_th = 16 << 3;
    for (int i = 0; i < SC_UPD_N; i++) ref_sc_pupd[i] = 0;
    ref_sc_fh = 0; ref_sc_sh = 0;
    ref_sc_qh = 0; ref_sc_qn = 0;
    ref_sc_rd_v = 1'b0; ref_sc_cmp_v = 1'b0; ref_sc_wb_v = 1'b0;
    ref_sc_s1_pre = '0; ref_sc_s2_pre = '0;
  endtask

  task automatic ref_sc_step(
    input logic s0_rd, input sc_ix_t s0_ix, input logic s1_v, input sc_upd_req_t new_req
  );
    sc_s2_pre_t next_s1, next_s2;
    // 1. S1 latch from previous S0 read
    next_s2 = '0;
    if (s1_v && ref_sc_s1_pre.valid) next_s2 = ref_sc_s1_pre;
    // 2. S0 read (pre-write values!)
    next_s1 = '0;
    if (s0_rd) begin
      next_s1.valid = 1'b1;
      for (int idx = 0; idx < 16; idx++) begin
        int tp, b0, b1, b2, w0, w1, w2;
        tp = (idx >> 3) & 1; b0 = (idx >> 2) & 1; b1 = (idx >> 1) & 1; b2 = idx & 1;
        w0 = (b0 << 1) | tp; w1 = (b1 << 1) | tp; w2 = (b2 << 1) | tp;
        next_s1.b7[idx] = 7'(ref_sc_tbl_rd(0, 0, w0, int'(s0_ix.brow)) +
                             ref_sc_tbl_rd(1, 0, w1, int'(s0_ix.brow)) +
                             ref_sc_tbl_rd(2, 0, w2, int'(s0_ix.brow)) + 5);
      end
      for (int sl = 0; sl < FTB_SLOTS; sl++) begin
        int s6;
        s6 = ref_sc_tbl_rd(3, sl, 0, int'(s0_ix.feat[0])) +
             ref_sc_tbl_rd(4, sl, 0, int'(s0_ix.feat[1])) +
             ref_sc_tbl_rd(5, sl, 0, int'(s0_ix.feat[2])) +
             ref_sc_tbl_rd(6, sl, 0, int'(s0_ix.feat[3])) +
             ref_sc_tbl_rd(8, sl, 0, int'(s0_ix.feat[4])) +
             ref_sc_tbl_rd(9, sl, 0, int'(s0_ix.feat[5]));
        next_s1.ps0_s[sl] = 9'(s6 + ref_sc_tbl_rd(7, sl, 0, int'(s0_ix.bw0)));
        next_s1.ps0_c[sl] = 9'd0;
        next_s1.ps1_s[sl] = 9'(s6 + ref_sc_tbl_rd(7, sl, 1, int'(s0_ix.bw0)));
        next_s1.ps1_c[sl] = 9'd0;
      end
    end
    // 3. RMW step_rmw (strict 1-hot 3-stage pipeline: Read -> Latch 50b -> Compute -> Write)
    begin
      logic prev_wb_v, prev_cmp_v, prev_rd_v;
      int prev_wb_slot;
      logic prev_wb_tp;
      logic [9:0] prev_wb_mask;
      sc_ix_t prev_wb_ix;
      logic [2:0][1:0] prev_wb_bway;
      byte signed prev_wb_nv [SC_TBL_N];
      sc_upd_req_t prev_cmp_req, prev_rd_req;
      byte signed prev_cmp_w [SC_TBL_N];
      byte signed prev_rd_w [SC_TBL_N];

      prev_wb_v    = ref_sc_wb_v;
      prev_cmp_v   = ref_sc_cmp_v;
      prev_rd_v    = ref_sc_rd_v;
      prev_wb_slot = ref_sc_wb_slot;
      prev_wb_tp   = ref_sc_wb_tp;
      prev_wb_mask = ref_sc_wb_mask;
      prev_wb_ix   = ref_sc_wb_ix;
      prev_wb_bway = ref_sc_wb_bway;
      for (int t = 0; t < SC_TBL_N; t++) prev_wb_nv[t] = ref_sc_wb_nv[t];
      prev_cmp_req = ref_sc_cmp_req;
      for (int t = 0; t < SC_TBL_N; t++) prev_cmp_w[t] = ref_sc_cmp_w[t];
      prev_rd_req  = ref_sc_rd_req;
      for (int t = 0; t < SC_TBL_N; t++) prev_rd_w[t]  = ref_sc_rd_w[t];

      if (!s0_rd) begin
        if (prev_wb_v) begin
          for (int t = 0; t < SC_TBL_N; t++) begin
            if (prev_wb_mask[t]) begin
              int sl, wy, st;
              sl = (t <= 2) ? 0 : prev_wb_slot;
              wy = (t <= 2) ? int'(prev_wb_bway[t]) : ((t == 7) ? int'(prev_wb_tp) : 0);
              if (t <= 2)      st = int'(prev_wb_ix.brow);
              else if (t <= 6) st = int'(prev_wb_ix.feat[t - 3]);
              else if (t == 7) st = int'(prev_wb_ix.bw0);
              else             st = int'(prev_wb_ix.feat[t - 4]);
              ref_sc_tbl[t][sl][wy][st] = prev_wb_nv[t];
            end
          end
          ref_sc_wb_v = 1'b0;
        end else if (!prev_cmp_v && !prev_rd_v && (ref_sc_qn > 0)) begin
          sc_upd_req_t hd;
          hd = ref_sc_q[ref_sc_qh];
          ref_sc_rd_v   = 1'b1;
          ref_sc_rd_req = hd;
          for (int t = 0; t < SC_TBL_N; t++) begin
            int sl, wy, st;
            sl = (t <= 2) ? 0 : int'(hd.slot);
            wy = (t <= 2) ? int'(hd.bway[t]) : ((t == 7) ? int'(hd.tage_pred) : 0);
            if (t <= 2)      st = int'(hd.ix.brow);
            else if (t <= 6) st = int'(hd.ix.feat[t - 3]);
            else if (t == 7) st = int'(hd.ix.bw0);
            else             st = int'(hd.ix.feat[t - 4]);
            ref_sc_rd_w[t] = ref_sc_tbl[t][sl][wy][st];
          end
          ref_sc_qh = (ref_sc_qh + 1) % SC_RMW_Q_N;
          ref_sc_qn--;
        end
      end

      if (prev_rd_v) begin
        ref_sc_cmp_v   = 1'b1;
        ref_sc_cmp_req = prev_rd_req;
        for (int t = 0; t < SC_TBL_N; t++) ref_sc_cmp_w[t] = prev_rd_w[t];
        ref_sc_rd_v    = 1'b0;
      end

      if (prev_cmp_v) begin
        int lsum, al, th, iupd;
        logic sc_pred, lo, med, hi;
        logic [9:0] wm;
        byte signed nv_arr [SC_TBL_N];
        lsum = 0;
        for (int t = 0; t < SC_TBL_N; t++) lsum += 2 * int'(prev_cmp_w[t]) + 1;
        iupd = int'((prev_cmp_req.ix.w ^ (prev_cmp_req.ix.w >> 2)) & 32'd127);
        th   = (ref_sc_upd_th >> 3) + ref_sc_pupd[iupd];
        if (th < 4) th = 4;
        sc_pred = (lsum >= 0);
        al      = (lsum < 0) ? -lsum : lsum;
        if (prev_cmp_req.prov_hit) begin
          lo  = (prev_cmp_req.prov_cnt == 3'd3) || (prev_cmp_req.prov_cnt == 3'd4);
          med = (prev_cmp_req.prov_cnt == 3'd1) || (prev_cmp_req.prov_cnt == 3'd6);
          hi  = (prev_cmp_req.prov_cnt == 3'd0) || (prev_cmp_req.prov_cnt == 3'd7);
        end else begin
          lo  = (prev_cmp_req.base_cnt == 2'd1) || (prev_cmp_req.base_cnt == 2'd2);
          med = !lo; hi = 1'b0;
        end
        if ((prev_cmp_req.tage_pred != sc_pred) && (al < th)) begin
          if (hi && (al >= (th >> 2)) && (al < (th >> 1))) begin
            if (prev_cmp_req.tage_pred == prev_cmp_req.real_dir) begin if (ref_sc_sh < 63) ref_sc_sh++; end
            else begin if (ref_sc_sh > -64) ref_sc_sh--; end
          end
          if (med && (al < (th >> 2))) begin
            if (prev_cmp_req.tage_pred == prev_cmp_req.real_dir) begin if (ref_sc_fh < 63) ref_sc_fh++; end
            else begin if (ref_sc_fh > -64) ref_sc_fh--; end
          end
        end
        wm = '0;
        if ((sc_pred != prev_cmp_req.real_dir) || (al < th)) begin
          if (sc_pred != prev_cmp_req.real_dir) begin
            if (ref_sc_upd_th < 2047) ref_sc_upd_th++;
            if (ref_sc_pupd[iupd] < 63) ref_sc_pupd[iupd]++;
          end else begin
            if (ref_sc_upd_th > 0) ref_sc_upd_th--;
            if (ref_sc_pupd[iupd] > -64) ref_sc_pupd[iupd]--;
          end
          for (int t = 0; t < SC_TBL_N; t++) begin
            int nv;
            nv = int'(prev_cmp_w[t]) + (prev_cmp_req.real_dir ? 1 : -1);
            if (nv > 15) nv = 15;
            if (nv < -16) nv = -16;
            nv_arr[t] = byte'(nv);
            if (nv != int'(prev_cmp_w[t])) wm[t] = 1'b1;
          end
        end
        if (wm != 10'd0) begin
          ref_sc_wb_v    = 1'b1;
          ref_sc_wb_slot = int'(prev_cmp_req.slot);
          ref_sc_wb_tp   = prev_cmp_req.tage_pred;
          ref_sc_wb_mask = wm;
          ref_sc_wb_ix   = prev_cmp_req.ix;
          ref_sc_wb_bway = prev_cmp_req.bway;
          for (int t = 0; t < SC_TBL_N; t++) ref_sc_wb_nv[t] = nv_arr[t];
        end
        ref_sc_cmp_v = 1'b0;
      end
    end
    if (new_req.valid && (ref_sc_qn < SC_RMW_Q_N)) begin
      ref_sc_q[(ref_sc_qh + ref_sc_qn) % SC_RMW_Q_N] = new_req;
      ref_sc_qn++;
    end
    ref_sc_s1_pre = next_s1;
    ref_sc_s2_pre = next_s2;
  endtask

  // =========================================================================
  // 3. DUT: bpu_back_tage (8x 1RW SRAM + WRBypass + WrBuf=4 + uhi reset)
  // =========================================================================
  logic                 bt_s0_rd, bt_s1_v;
  logic [XLEN_BITS-1:0] bt_s0_base, bt_s1_base;
  bt_fh_t               bt_s0_fh, bt_s1_fh;
  bt_s2_pre_t           bt_s2_pre;
  bt_upd_t              bt_upd;

  bpu_back_tage u_dut_bt (
    .clk, .rst_n, .rst_sw_addr, .sram_cfg,
    .s0_late_rd(bt_s0_rd), .s0_base(bt_s0_base), .s0_bt_fh(bt_s0_fh),
    .s1_valid(bt_s1_v), .s1_base(bt_s1_base), .s1_bt_fh(bt_s1_fh),
    .s2_bt_pre_o(bt_s2_pre),
    .upd_i(bt_upd)
  );

  // Behavioral reference for BackTage
  logic [11:0] ref_bt_tag [BT_TN][FTB_SLOTS][BT_WAYS][BT_SETS];
  logic [2:0]  ref_bt_cnt [BT_TN][FTB_SLOTS][BT_WAYS][BT_SETS];
  logic [1:0]  ref_bt_u   [BT_TN][FTB_SLOTS][BT_WAYS][BT_SETS];
  logic [3:0]  ref_bt_lsfr;
  int unsigned ref_bt_rst_cnt;
  logic [3:0]  ref_bt_rst_pend;
  logic [8:0]  ref_bt_rst_row;
  logic [1:0]  ref_bt_rst_sl;
  logic        ref_bt_wrb_v   [BT_TN][BT_WRB_N];
  logic [1:0]  ref_bt_wrb_sl  [BT_TN][BT_WRB_N];
  logic        ref_bt_wrb_way [BT_TN][BT_WRB_N];
  logic [8:0]  ref_bt_wrb_idx [BT_TN][BT_WRB_N];
  logic [2:0]  ref_bt_wrb_cnt [BT_TN][BT_WRB_N];
  logic [1:0]  ref_bt_wrb_u   [BT_TN][BT_WRB_N];
  int          ref_bt_wrb_ptr [BT_TN];
  logic [3:0]  ref_bt_wb_mask [BT_WRBUF_N];
  logic        ref_bt_wb_al   [BT_WRBUF_N][BT_TN];
  logic        ref_bt_wb_uo   [BT_WRBUF_N][BT_TN];
  logic [1:0]  ref_bt_wb_sl   [BT_WRBUF_N][BT_TN];
  logic        ref_bt_wb_way  [BT_WRBUF_N][BT_TN];
  logic [8:0]  ref_bt_wb_idx  [BT_WRBUF_N][BT_TN];
  logic [11:0] ref_bt_wb_tag  [BT_WRBUF_N][BT_TN];
  logic [2:0]  ref_bt_wb_cnt  [BT_WRBUF_N][BT_TN];
  logic [1:0]  ref_bt_wb_u    [BT_WRBUF_N][BT_TN];
  int          ref_bt_wb_h, ref_bt_wb_n;
  logic        ref_bt_s1_v;
  logic [BT_TN-1:0][8:0] ref_bt_s1_idx;
  logic [11:0] ref_bt_s1_tag [BT_TN][FTB_SLOTS][BT_WAYS];
  logic [2:0]  ref_bt_s1_cnt [BT_TN][FTB_SLOTS][BT_WAYS];
  logic [1:0]  ref_bt_s1_u   [BT_TN][FTB_SLOTS][BT_WAYS];
  bt_s2_pre_t  ref_bt_s2_pre;

  task automatic ref_bt_init();
    for (int t = 0; t < BT_TN; t++) begin
      ref_bt_wrb_ptr[t] = 0;
      for (int i = 0; i < BT_WRB_N; i++) ref_bt_wrb_v[t][i] = 1'b0;
      for (int sl = 0; sl < FTB_SLOTS; sl++)
        for (int w = 0; w < BT_WAYS; w++)
          for (int s = 0; s < BT_SETS; s++) begin
            ref_bt_tag[t][sl][w][s] = '0;
            ref_bt_cnt[t][sl][w][s] = '0;
            ref_bt_u[t][sl][w][s]   = '0;
          end
    end
    ref_bt_lsfr = 4'd8; ref_bt_rst_cnt = 0; ref_bt_rst_pend = '0; ref_bt_rst_row = '0; ref_bt_rst_sl = '0;
    ref_bt_wb_h = 0; ref_bt_wb_n = 0;
    ref_bt_s1_v = 1'b0; ref_bt_s2_pre = '0;
  endtask

  task automatic ref_bt_step(
    input logic s0_rd, input logic [XLEN_BITS-1:0] s0_b, input bt_fh_t s0_f,
    input logic s1_v, input logic [XLEN_BITS-1:0] s1_b, input bt_fh_t s1_f,
    input bt_upd_t u
  );
    bt_ix_t s0_ix, s1_ix;
    bt_s2_pre_t nxt_s2;
    logic [3:0] wp_mask;
    logic       wp_al [BT_TN], wp_uo [BT_TN], wp_way [BT_TN];
    logic [1:0] wp_sl [BT_TN], wp_u [BT_TN];
    logic [8:0] wp_idx [BT_TN];
    logic [11:0] wp_tag [BT_TN];
    logic [2:0] wp_cnt [BT_TN];
    logic       port_used;

    // 1. S1 select from previous cycle's S0 raw read
    s1_ix  = make_btage_index(s1_b, s1_f);
    nxt_s2 = '0;
    if (s1_v && ref_bt_s1_v) begin
      nxt_s2.valid = 1'b1;
      nxt_s2.ix    = '{idx: ref_bt_s1_idx, tag: s1_ix.tag};
      for (int sl = 0; sl < FTB_SLOTS; sl++) begin
        int ht, hw;
        ht = BT_TN; hw = 0;
        for (int t = 0; t < BT_TN; t++) begin
          nxt_s2.s[sl].useful[t][0] = ref_bt_s1_u[t][sl][0];
          nxt_s2.s[sl].useful[t][1] = ref_bt_s1_u[t][sl][1];
          if (ref_bt_s1_tag[t][sl][0] == s1_ix.tag[t]) begin
            ht = t; hw = 0;
          end else if (ref_bt_s1_tag[t][sl][1] == s1_ix.tag[t]) begin
            ht = t; hw = 1;
          end
        end
        if (ht < BT_TN) begin
          nxt_s2.s[sl].hit      = 1'b1;
          nxt_s2.s[sl].pcpn     = 2'(ht);
          nxt_s2.s[sl].prov_way = 1'(hw);
          nxt_s2.s[sl].prov_cnt = ref_bt_s1_cnt[ht][sl][hw];
          nxt_s2.s[sl].prov_u   = ref_bt_s1_u[ht][sl][hw];
        end else begin
          nxt_s2.s[sl].prov_cnt = 3'd4;
        end
      end
    end

    // 2. S0 read (pre-write values!)
    s0_ix = make_btage_index(s0_b, s0_f);
    if (s0_rd) begin
      ref_bt_s1_v   = 1'b1;
      ref_bt_s1_idx = s0_ix.idx;
      for (int t = 0; t < BT_TN; t++)
        for (int sl = 0; sl < FTB_SLOTS; sl++)
          for (int w = 0; w < BT_WAYS; w++) begin
            ref_bt_s1_tag[t][sl][w] = ref_bt_tag[t][sl][w][s0_ix.idx[t]];
            ref_bt_s1_cnt[t][sl][w] = ref_bt_cnt[t][sl][w][s0_ix.idx[t]];
            ref_bt_s1_u[t][sl][w]   = ref_bt_u[t][sl][w][s0_ix.idx[t]];
          end
    end else begin
      ref_bt_s1_v = 1'b0;
    end

    // 3. compute_plan + apply_plan_1bank
    wp_mask = '0;
    if (u.valid) begin
      int pcpn;
      logic [1:0] u_eff [BT_TN][BT_WAYS];
      pcpn = u.m.hit ? int'(u.m.pcpn) : BT_TN;
      if (pcpn < BT_TN) begin
        logic [2:0] c, nc;
        logic [1:0] pu, nu;
        logic pdir;
        c  = u.m.prov_cnt;
        pu = u.m.useful[pcpn][u.m.prov_way];
        for (int i = 0; i < BT_WRB_N; i++)
          if (ref_bt_wrb_v[pcpn][i] && (ref_bt_wrb_sl[pcpn][i] == u.slot) &&
              (ref_bt_wrb_way[pcpn][i] == u.m.prov_way) && (ref_bt_wrb_idx[pcpn][i] == u.ix.idx[pcpn])) begin
            c = ref_bt_wrb_cnt[pcpn][i]; pu = ref_bt_wrb_u[pcpn][i];
          end
        pdir = c[2];
        nc   = u.real_dir ? ((c < 3'd7) ? c + 3'd1 : 3'd7) : ((c > 3'd0) ? c - 3'd1 : 3'd0);
        nu   = (pdir != u.main_dir) ? ((pdir == u.real_dir) ? ((pu < 2'd3) ? pu + 2'd1 : 2'd3)
                                                            : ((pu > 2'd0) ? pu - 2'd1 : 2'd0)) : pu;
        if ((nc != c) || (nu != pu)) begin
          wp_mask[pcpn] = 1'b1; wp_al[pcpn] = 1'b0; wp_uo[pcpn] = 1'b0;
          wp_sl[pcpn] = u.slot; wp_way[pcpn] = u.m.prov_way; wp_idx[pcpn] = u.ix.idx[pcpn];
          wp_tag[pcpn] = u.ix.tag[pcpn]; wp_cnt[pcpn] = nc; wp_u[pcpn] = nu;
        end
      end
      if (((u.final_pred != u.real_dir) || (!u.m.hit && (u.main_dir != u.real_dir))) && (pcpn == BT_TN || pcpn < 3)) begin
        int start_t, nf, ft [BT_TN];
        logic fw [BT_TN];
        start_t = (pcpn == BT_TN) ? 0 : (pcpn + 1);
        nf = 0;
        for (int t = start_t; t < BT_TN; t++) begin
          int cw, nz;
          cw = -1; nz = 0;
          for (int w = 0; w < BT_WAYS; w++) begin
            logic [1:0] ut;
            ut = u.m.useful[t][w];
            for (int i = 0; i < BT_WRB_N; i++)
              if (ref_bt_wrb_v[t][i] && (ref_bt_wrb_sl[t][i] == u.slot) &&
                  (ref_bt_wrb_way[t][i] == 1'(w)) && (ref_bt_wrb_idx[t][i] == u.ix.idx[t]))
                ut = ref_bt_wrb_u[t][i];
            u_eff[t][w] = ut;
            if (ut == 2'd0) begin nz++; if (cw < 0) cw = w; end
          end
          if (nz > 0) begin
            if (nz == 2) cw = int'(ref_bt_lsfr[0]);
            ft[nf] = t; fw[nf] = 1'(cw); nf++;
          end
        end
        if (nf > 0) begin
          int pick, ch;
          pick = (nf > 1 && (ref_bt_lsfr[1:0] == 2'd0)) ? 1 : 0;
          ch   = ft[pick];
          wp_mask[ch] = 1'b1; wp_al[ch] = 1'b1; wp_uo[ch] = 1'b0;
          wp_sl[ch] = u.slot; wp_way[ch] = fw[pick]; wp_idx[ch] = u.ix.idx[ch];
          wp_tag[ch] = u.ix.tag[ch]; wp_cnt[ch] = u.real_dir ? 3'd4 : 3'd3; wp_u[ch] = 2'd0;
        end else begin
          for (int t = start_t; t < BT_TN; t++) begin
            logic dw;
            dw = (u_eff[t][1] < u_eff[t][0]) ? 1'b1 : 1'b0;
            if (u_eff[t][dw] == 2'd0) dw = ~dw;
            if (u_eff[t][dw] > 2'd0) begin
              wp_mask[t] = 1'b1; wp_al[t] = 1'b0; wp_uo[t] = 1'b1;
              wp_sl[t] = u.slot; wp_way[t] = dw; wp_idx[t] = u.ix.idx[t];
              wp_tag[t] = '0; wp_cnt[t] = '0; wp_u[t] = u_eff[t][dw] - 2'd1;
            end
          end
        end
      end

      // LFSR, reset_cnt, WRBypass
      begin
        logic fb;
        fb = ref_bt_lsfr[3] ^ ref_bt_lsfr[2];
        ref_bt_lsfr = {ref_bt_lsfr[2:0], fb};
        if (ref_bt_lsfr == 4'd0) ref_bt_lsfr = 4'd1;
        ref_bt_rst_cnt++;
        if ((ref_bt_rst_cnt & ((1 << BT_URST) - 1)) == 0) begin
          ref_bt_rst_pend = 4'hf;
          ref_bt_rst_row  = 9'(ref_bt_rst_cnt >> BT_URST);
          ref_bt_rst_sl   = u.slot;
        end
        for (int t = 0; t < BT_TN; t++) begin
          if (wp_mask[t] && !wp_uo[t]) begin
            logic found;
            found = 1'b0;
            for (int i = 0; i < BT_WRB_N; i++) begin
              if (ref_bt_wrb_v[t][i] && (ref_bt_wrb_sl[t][i] == wp_sl[t]) &&
                  (ref_bt_wrb_way[t][i] == wp_way[t]) && (ref_bt_wrb_idx[t][i] == wp_idx[t])) begin
                ref_bt_wrb_cnt[t][i] = wp_cnt[t]; ref_bt_wrb_u[t][i] = wp_u[t]; found = 1'b1;
              end
            end
            if (!found) begin
              int p;
              p = ref_bt_wrb_ptr[t];
              ref_bt_wrb_v[t][p] = 1'b1; ref_bt_wrb_sl[t][p] = wp_sl[t]; ref_bt_wrb_way[t][p] = wp_way[t];
              ref_bt_wrb_idx[t][p] = wp_idx[t]; ref_bt_wrb_cnt[t][p] = wp_cnt[t]; ref_bt_wrb_u[t][p] = wp_u[t];
              ref_bt_wrb_ptr[t] = (p + 1) % BT_WRB_N;
            end
          end
        end
      end
    end

    port_used = s0_rd;
    if (!port_used && (ref_bt_wb_n > 0)) begin
      int h;
      h = ref_bt_wb_h;
      for (int t = 0; t < BT_TN; t++) if (ref_bt_wb_mask[h][t]) begin
        if (ref_bt_wb_al[h][t]) begin
          ref_bt_tag[t][ref_bt_wb_sl[h][t]][ref_bt_wb_way[h][t]][ref_bt_wb_idx[h][t]] = ref_bt_wb_tag[h][t];
          ref_bt_cnt[t][ref_bt_wb_sl[h][t]][ref_bt_wb_way[h][t]][ref_bt_wb_idx[h][t]] = ref_bt_wb_cnt[h][t];
          ref_bt_u  [t][ref_bt_wb_sl[h][t]][ref_bt_wb_way[h][t]][ref_bt_wb_idx[h][t]] = ref_bt_wb_u[h][t];
        end else if (ref_bt_wb_uo[h][t]) begin
          ref_bt_u  [t][ref_bt_wb_sl[h][t]][ref_bt_wb_way[h][t]][ref_bt_wb_idx[h][t]] = ref_bt_wb_u[h][t];
        end else begin
          ref_bt_cnt[t][ref_bt_wb_sl[h][t]][ref_bt_wb_way[h][t]][ref_bt_wb_idx[h][t]] = ref_bt_wb_cnt[h][t];
          ref_bt_u  [t][ref_bt_wb_sl[h][t]][ref_bt_wb_way[h][t]][ref_bt_wb_idx[h][t]] = ref_bt_wb_u[h][t];
        end
      end
      ref_bt_wb_h = (ref_bt_wb_h + 1) % BT_WRBUF_N;
      ref_bt_wb_n--;
      port_used = 1'b1;
    end
    if (u.valid && (wp_mask != 4'd0)) begin
      if (!port_used) begin
        for (int t = 0; t < BT_TN; t++) if (wp_mask[t]) begin
          if (wp_al[t]) begin
            ref_bt_tag[t][wp_sl[t]][wp_way[t]][wp_idx[t]] = wp_tag[t];
            ref_bt_cnt[t][wp_sl[t]][wp_way[t]][wp_idx[t]] = wp_cnt[t];
            ref_bt_u  [t][wp_sl[t]][wp_way[t]][wp_idx[t]] = wp_u[t];
          end else if (wp_uo[t]) begin
            ref_bt_u  [t][wp_sl[t]][wp_way[t]][wp_idx[t]] = wp_u[t];
          end else begin
            ref_bt_cnt[t][wp_sl[t]][wp_way[t]][wp_idx[t]] = wp_cnt[t];
            ref_bt_u  [t][wp_sl[t]][wp_way[t]][wp_idx[t]] = wp_u[t];
          end
        end
        port_used = 1'b1;
      end else if (ref_bt_wb_n < BT_WRBUF_N) begin
        int dst;
        dst = (ref_bt_wb_h + ref_bt_wb_n) % BT_WRBUF_N;
        ref_bt_wb_mask[dst] = wp_mask;
        for (int t = 0; t < BT_TN; t++) begin
          ref_bt_wb_al[dst][t] = wp_al[t]; ref_bt_wb_uo[dst][t] = wp_uo[t];
          ref_bt_wb_sl[dst][t] = wp_sl[t]; ref_bt_wb_way[dst][t] = wp_way[t];
          ref_bt_wb_idx[dst][t] = wp_idx[t]; ref_bt_wb_tag[dst][t] = wp_tag[t];
          ref_bt_wb_cnt[dst][t] = wp_cnt[t]; ref_bt_wb_u[dst][t] = wp_u[t];
        end
        ref_bt_wb_n++;
      end
    end
    if (!port_used && (ref_bt_rst_pend != 4'd0)) begin
      for (int t = 0; t < BT_TN; t++)
        if (ref_bt_rst_pend[t])
          for (int w = 0; w < BT_WAYS; w++) ref_bt_u[t][ref_bt_rst_sl][w][ref_bt_rst_row] &= 2'd1;
      ref_bt_rst_pend = '0;
    end
    ref_bt_s2_pre = nxt_s2;
  endtask

  // =========================================================================
  // 4. DUT: bpu_loop_hw (64e 16x4 + direct-indexed 64e overlay + S1 tag pre-match + pure-FF S3 apply & T1 commit)
  // =========================================================================
  logic                 lp_refetch, lp_s1_valid, lp_s2_car, lp_s3_v;
  logic [XLEN_BITS-1:0] lp_s1_base, lp_s2_base;
  logic [FTB_SLOTS-1:0] lp_s2_cond_v;
  logic [3:0]           lp_s2_off [FTB_SLOTS];
  lp_s2_slot_out_t      lp_s2_out [FTB_SLOTS];
  lp_s2_upd_t           lp_s3_upd;
  logic                 lp_cm_v, lp_cm_adir, lp_cm_pdir;
  logic [XLEN_BITS-1:0] lp_cm_pc;

  bpu_loop_hw u_dut_lp (
    .clk, .rst_n, .refetch(lp_refetch),
    .s1_valid(lp_s1_valid), .s1_base(lp_s1_base),
    .s2_base(lp_s2_base), .s2_sl_cond_v(lp_s2_cond_v), .s2_sl_off(lp_s2_off), .s2_sl_carried(lp_s2_car),
    .s2_lp_o(lp_s2_out),
    .s3_upd_v(lp_s3_v), .s3_upd_i(lp_s3_upd),
    .cm_valid(lp_cm_v), .cm_pc(lp_cm_pc), .cm_actual_dir(lp_cm_adir), .cm_pred_dir(lp_cm_pdir)
  );

  // Behavioral reference for LoopPredHw (verbatim direct-indexed BpuLoopHw.h)
  logic        ref_lp_v [LP_N];
  logic [13:0] ref_lp_tag [LP_N], ref_lp_past [LP_N], ref_lp_arch [LP_N];
  logic [2:0]  ref_lp_conf [LP_N], ref_lp_age [LP_N];
  logic        ref_lp_dir [LP_N];
  logic        ref_ovl_v [LP_N];
  logic [13:0] ref_ovl_iter [LP_N];
  logic [5:0]  ref_ovl_inf [LP_N];

  task automatic ref_lp_init();
    for (int i = 0; i < LP_N; i++) begin
      ref_lp_v[i] = 1'b0; ref_lp_tag[i] = '0; ref_lp_past[i] = '0; ref_lp_arch[i] = '0;
      ref_lp_conf[i] = '0; ref_lp_age[i] = '0; ref_lp_dir[i] = 1'b0;
      ref_ovl_v[i] = 1'b0; ref_ovl_iter[i] = '0; ref_ovl_inf[i] = '0;
    end
  endtask

  function automatic int ref_lp_find(input logic [XLEN_BITS-1:0] bpc);
    logic [31:0] w;
    logic [3:0]  s;
    logic [13:0] tg;
    w  = 32'(bpc >> SLOT_SHIFT);
    s  = w[3:0];
    tg = w[17:4] ^ w[31:18];
    for (int wy = 0; wy < 4; wy++) begin
      int idx;
      idx = int'(s) * 4 + wy;
      if (ref_lp_v[idx] && (ref_lp_tag[idx] == tg)) return idx;
    end
    return -1;
  endfunction

  task automatic ref_lp_step();
    if (lp_cm_v) begin
      int idx;
      idx = ref_lp_find(lp_cm_pc);
      if (idx >= 0) begin
        logic killed;
        killed = 1'b0;
        if (lp_cm_adir == ref_lp_dir[idx]) begin
          if (ref_lp_arch[idx] < 14'h3fff) begin
            ref_lp_arch[idx]++;
            if ((ref_lp_past[idx] != 14'd0) && (ref_lp_arch[idx] > ref_lp_past[idx])) begin
              ref_lp_conf[idx] = 3'd0;
              if (ref_lp_age[idx] > 3'd0) ref_lp_age[idx]--;
            end
          end else begin
            ref_lp_v[idx] = 1'b0; ref_lp_tag[idx] = '0; ref_lp_past[idx] = '0; ref_lp_arch[idx] = '0;
            ref_lp_conf[idx] = '0; ref_lp_age[idx] = '0; ref_lp_dir[idx] = 1'b0;
            ref_ovl_v[idx] = 1'b0; ref_ovl_inf[idx] = '0;
            killed = 1'b1;
          end
        end else begin
          if (ref_lp_past[idx] == 14'd0) begin
            if (ref_lp_arch[idx] >= 14'd3) begin ref_lp_past[idx] = ref_lp_arch[idx]; ref_lp_conf[idx] = 3'd1; end
            else killed = 1'b1;
          end else if (ref_lp_arch[idx] == ref_lp_past[idx]) begin
            if (ref_lp_conf[idx] < 3'd7) ref_lp_conf[idx]++;
            if (ref_lp_age[idx]  < 3'd7) ref_lp_age[idx]++;
          end else begin
            if (ref_lp_arch[idx] >= 14'd3) begin
              ref_lp_past[idx] = ref_lp_arch[idx]; ref_lp_conf[idx] = 3'd0;
              if (ref_lp_age[idx] > 3'd0) ref_lp_age[idx]--;
            end else killed = 1'b1;
          end
          if (killed) begin
            ref_lp_v[idx] = 1'b0; ref_lp_tag[idx] = '0; ref_lp_past[idx] = '0; ref_lp_arch[idx] = '0;
            ref_lp_conf[idx] = '0; ref_lp_age[idx] = '0; ref_lp_dir[idx] = 1'b0;
            ref_ovl_v[idx] = 1'b0; ref_ovl_inf[idx] = '0;
          end else begin
            ref_lp_arch[idx] = 14'd0;
          end
        end
        if (!killed && ref_ovl_v[idx]) begin
          if (ref_ovl_inf[idx] > 6'd0) ref_ovl_inf[idx]--;
          if (ref_ovl_inf[idx] == 6'd0) ref_ovl_v[idx] = 1'b0;
        end
      end else if (lp_cm_pdir != lp_cm_adir) begin
        logic [31:0] w;
        int s, vic;
        w = 32'(lp_cm_pc >> SLOT_SHIFT);
        s = int'(w[3:0]);
        vic = -1;
        for (int wy = 0; wy < 4; wy++) if (!ref_lp_v[s * 4 + wy]) begin vic = s * 4 + wy; break; end
        if (vic < 0) for (int wy = 0; wy < 4; wy++) if (ref_lp_age[s * 4 + wy] == 3'd0) begin vic = s * 4 + wy; break; end
        if (vic >= 0) begin
          ref_ovl_v[vic] = 1'b0; ref_ovl_inf[vic] = '0;
          ref_lp_v[vic] = 1'b1; ref_lp_tag[vic] = w[17:4] ^ w[31:18];
          ref_lp_past[vic] = '0; ref_lp_arch[vic] = '0; ref_lp_conf[vic] = '0;
          ref_lp_age[vic] = 3'd7; ref_lp_dir[vic] = !lp_cm_adir;
        end else begin
          for (int wy = 0; wy < 4; wy++) if (ref_lp_age[s * 4 + wy] > 3'd0) ref_lp_age[s * 4 + wy]--;
        end
      end
    end
    if (lp_refetch) begin
      for (int i = 0; i < LP_N; i++) begin ref_ovl_v[i] = 1'b0; ref_ovl_inf[i] = '0; end
    end else if (lp_s3_v) begin
      for (int i = 0; i < FTB_SLOTS; i++) begin
        if (lp_s3_upd.t[i].valid) begin
          int idx;
          idx = int'(lp_s3_upd.t[i].idx);
          if (!ref_ovl_v[idx]) begin
            ref_ovl_v[idx]    = 1'b1;
            ref_ovl_iter[idx] = lp_s3_upd.t[i].post_iter;
            ref_ovl_inf[idx]  = 6'd1;
          end else begin
            ref_ovl_iter[idx] = lp_s3_upd.t[i].post_iter;
            if (ref_ovl_inf[idx] < 6'd63) ref_ovl_inf[idx]++;
          end
        end
      end
    end
  endtask

  // =========================================================================
  // 5. DUT: bpu_s2_late_eval + bpu_ctl (end-to-end S2->S3 merge & patch arb)
  // =========================================================================
  logic                    le_d_valid, le_refetch, le_ftb_hit, le_self0, le_sl3_rvc;
  logic [FTB_BLK_ID_W-1:0] le_seq;
  blk_t                    le_r1;
  ftb_ent_t                le_ftb_ent;
  ftb1_lookup_meta_t       le_ftb1_meta;
  ah_pred_meta_t           le_ah_meta;
  pred_t                   le_s2_fin;
  logic [NLANE-1:0]        le_s2_pdir;
  sc_blk_hist_t            le_s2_bh;
  logic [XLEN_BITS-1:0]    le_bnd, le_sl3_rval;
  logic [4:0]              le_nslots;
  logic [FTB_SLOTS-1:0]    le_in_rng, le_s2_win, le_is_bwd;
  logic [3:0]              le_off [FTB_SLOTS];
  logic [2:0]              le_ty  [FTB_SLOTS];
  logic [XLEN_BITS-1:0]    le_next [FTB_SLOTS];
  logic [HSYM_W-1:0]       le_hbits [FTB_SLOTS];
  logic [1:0]              le_sl3_rop;
  s3_blk_t                 le_r_s3_d, le_r_s3_q;

  bpu_s2_late_eval u_dut_le (
    .d_valid(le_d_valid), .refetch(le_refetch), .blk_seq_q(le_seq), .epoch_q('0),
    .s2_use_r0_aat(1'b0), .s2_r0_aat('0), .r1_q(le_r1),
    .s2_ftb_hit(le_ftb_hit), .s2_ftb_ent(le_ftb_ent), .s2_ah_self0(le_self0),
    .s2_ftb1_meta(le_ftb1_meta), .s2_ah_meta(le_ah_meta),
    .s2_out_taken(le_s2_fin.taken),
    .s2_bnd(le_bnd), .s2_nslots(le_nslots), .s2_in_rng(le_in_rng), .s2_win(le_s2_win),
    .s2_slot_off(le_off), .s2_slot_ty(le_ty), .s2_slot_next(le_next), .s2_slot_hbits(le_hbits),
    .s2_slot3_ras_op(le_sl3_rop), .s2_slot3_ras_val(le_sl3_rval), .s2_slot3_rvc(le_sl3_rvc),
    .s2_slot_is_bwd(le_is_bwd),
    .s2_bt_pre(bt_s2_pre), .s2_sc_pre(sc_s2_pre),
    .s2_upd_th_hi(sc_upd_th_hi), .s2_pupd_th(sc_pupd_th),
    .s2_first_h_neg(sc_fh_neg), .s2_second_h_neg(sc_sh_neg),
    .s2_lp(lp_s2_out),
    .r_s3_d(le_r_s3_d)
  );

  // bpu_ctl arbitration check
  logic       ctl_refetch, ctl_rf_pd, ctl_rep_in, ctl_pd_v, ctl_pd_fl, ctl_pdq_h, ctl_ic_rdy, ctl_fin_diff, ctl_sc_ovr;
  blk_t       ctl_r0, ctl_r1;
  logic       ctl_d_valid, ctl_s2_ovr, ctl_sc_patch, ctl_ovr, ctl_issue, ctl_s0_go, ctl_pd_rest, ctl_rep_ok;
  logic [1:0] ctl_sq_n, ctl_hold_n;

  bpu_ctl u_dut_ctl (
    .refetch(ctl_refetch), .refetch_pd(ctl_rf_pd), .rep_ok_in(ctl_rep_in),
    .rf_wb_conflict(1'b0),
    .pd_valid(ctl_pd_v), .pd_flush(ctl_pd_fl), .pdq_have(ctl_pdq_h), .icache_read_ready(ctl_ic_rdy),
    .r0(ctl_r0), .r1(ctl_r1), .fin_diff(ctl_fin_diff), .sc_ovr(ctl_sc_ovr),
    .d_valid(ctl_d_valid), .s2_ovr(ctl_s2_ovr), .sc_patch(ctl_sc_patch), .ovr(ctl_ovr),
    .squash_n(ctl_sq_n), .hold_n(ctl_hold_n), .issue(ctl_issue), .rf_s0_go(), .s0_go(ctl_s0_go),
    .pd_restore(ctl_pd_rest), .rep_ok(ctl_rep_ok)
  );

  // =========================================================================
  // Main randomized + directed test driver
  // =========================================================================
  int nerr = 0;
  int n_s3_ovr = 0, n_bt_hit = 0, n_lp_exit = 0, n_sc_upd = 0;

  task automatic tick();
    #1 clk = 1'b1;
    #1 clk = 1'b0;
  endtask

  initial begin
    // Initialize all inputs
    hv_in = '0; hv_sym_n = '0; hv_d = '0;
    sc_s0_rd = 1'b0; sc_s1_v = 1'b0; sc_s0_base = '0; sc_s1_base = '0; sc_s2_base = '0;
    sc_s0_fh = '0; sc_s0_ck = '0; sc_s0_lht = '0; sc_upd_req = '0;
    bt_s0_rd = 1'b0; bt_s1_v = 1'b0; bt_s0_base = '0; bt_s1_base = '0;
    bt_s0_fh = '0; bt_s1_fh = '0; bt_upd = '0;
    lp_refetch = 1'b0; lp_s1_valid = 1'b0; lp_s1_base = '0; lp_s2_car = 1'b0; lp_s3_v = 1'b0; lp_s2_base = '0;
    lp_s2_cond_v = '0; lp_s3_upd = '0; lp_cm_v = 1'b0; lp_cm_adir = 1'b0; lp_cm_pdir = 1'b0; lp_cm_pc = '0;
    for (int k = 0; k < FTB_SLOTS; k++) lp_s2_off[k] = '0;
    le_d_valid = 1'b0; le_refetch = 1'b0; le_ftb_hit = 1'b0; le_self0 = 1'b0; le_sl3_rvc = 1'b0;
    le_seq = '0; le_r1 = '0; le_ftb_ent = '0; le_ftb1_meta = '0; le_ah_meta = '0;
    le_s2_fin = '0; le_s2_pdir = '0; le_s2_bh = '0; le_bnd = '0; le_sl3_rval = '0;
    le_nslots = '0; le_in_rng = '0; le_s2_win = '0; le_is_bwd = '0; le_sl3_rop = '0;
    for (int k = 0; k < FTB_SLOTS; k++) begin le_off[k] = '0; le_ty[k] = BR_DIRECT; le_next[k] = '0; le_hbits[k] = '0; end
    ctl_refetch = 1'b0; ctl_rf_pd = 1'b0; ctl_rep_in = 1'b0; ctl_pd_v = 1'b0; ctl_pd_fl = 1'b0;
    ctl_pdq_h = 1'b0; ctl_ic_rdy = 1'b0; ctl_fin_diff = 1'b0; ctl_sc_ovr = 1'b0;
    ctl_r0 = '0; ctl_r1 = '0;

    // Reset sweep for 513 cycles (covers DEPTH=512 SRAMs cleanly!)
    rst_n = 1'b0;
    for (int c = 0; c < 520; c++) begin
      rst_sw_addr = SRAM_SWEEP_AW'(c);
      tick();
    end
    rst_n = 1'b1;
    le_r_s3_q = '0;
    ref_sc_init();
    ref_bt_init();
    ref_lp_init();

    // Small hot PC pool to induce heavy collisions, WRBypass hits, WrBuf drops, RMW drops, & Loop exits
    begin
      logic [XLEN_BITS-1:0] hot_pc [16];
      for (int i = 0; i < 16; i++) hot_pc[i] = 64'h0000_0000_8000_1000 + XLEN_BITS'(i * 32);
      // Prime 1 cycle of S1 tag pre-match for cyc=0 (lp_s2_base = hot_pc[0])
      lp_s1_valid = 1'b1;
      lp_s1_base  = hot_pc[0];
      tick();

      for (int cyc = 0; cyc < NCYC; cyc++) begin
        longint unsigned r0, r1, r2, r3;
        r0 = rnd(); r1 = rnd(); r2 = rnd(); r3 = rnd();

        // --- 1. Check bpu_hist_vec (1024b ring) ---
        hv_sym_n = (r0[0]) ? 4'd1 : 4'd0;
        hv_d     = {21'd0, r0[3:1]};
        #1;
        begin
          hist_t ref_hv;
          ref_hv = hv_in;
          if (hv_sym_n != 4'd0) begin
            ref_hv = ref_hist_push_bit(ref_hv, hv_d[2]);
            ref_hv = ref_hist_push_bit(ref_hv, hv_d[1]);
            ref_hv = ref_hist_push_bit(ref_hv, hv_d[0]);
          end
          if (FAULT_INJ == 4 && cyc == 500) ref_hv.bt_fh.f1[2][0] ^= 1'b1;
          if (hv_out !== ref_hv) begin
            $display("FAIL [hist_vec] cyc=%0d mismatch head=%0d", cyc, hv_in.head);
            nerr++;
          end
          hv_in = ref_hv;
        end

        // --- 2. Drive SC, BackTAGE, LoopPredHw ---
        sc_s0_rd   = r0[4];
        sc_s1_v    = r0[5];
        sc_s0_base = hot_pc[r0[9:6]];
        sc_s1_base = hot_pc[r0[13:10]];
        sc_s0_fh   = hv_in.sc_fh;
        sc_s0_ck   = '{cghr: r0[25:14], bw_hist: r0[35:26], imli: r0[43:36]};
        sc_s0_lht  = r0[53:44];

        sc_upd_req = '0;
        if (r0[54]) begin
          sc_upd_req.valid     = 1'b1;
          sc_upd_req.real_dir  = r0[55];
          sc_upd_req.tage_pred = r0[56];
          sc_upd_req.prov_hit  = r0[57];
          sc_upd_req.alt_pred  = r0[58];
          sc_upd_req.slot      = r0[60:59];
          sc_upd_req.prov_cnt  = r0[63:61];
          sc_upd_req.base_cnt  = r1[1:0];
          sc_upd_req.bway      = sc_bias_ways_of(sc_upd_req.tage_pred, sc_upd_req.prov_hit,
                                                 sc_upd_req.prov_cnt, sc_upd_req.base_cnt, sc_upd_req.alt_pred);
          sc_upd_req.ix        = make_sc_index(32'(hot_pc[r1[5:2]] >> SLOT_SHIFT), sc_s0_fh, sc_s0_ck, sc_s0_lht);
          n_sc_upd++;
        end

        bt_s0_rd   = r0[4];
        bt_s1_v    = r0[5];
        bt_s0_base = hot_pc[r1[9:6]];
        bt_s1_base = hot_pc[r1[13:10]];
        bt_s0_fh   = hv_in.bt_fh;
        bt_s1_fh   = hv_in.bt_fh;
        bt_upd     = '0;
        if (r1[14]) begin
          bt_upd.valid      = 1'b1;
          bt_upd.ix         = make_btage_index(hot_pc[r1[18:15]], hv_in.bt_fh);
          bt_upd.slot       = r1[20:19];
          bt_upd.real_dir   = r1[21];
          bt_upd.final_pred = r1[22];
          bt_upd.main_dir   = r1[23];
          bt_upd.m.hit      = bt_s2_pre.valid ? bt_s2_pre.s[bt_upd.slot].hit : r1[24];
          bt_upd.m.pcpn     = bt_s2_pre.valid ? bt_s2_pre.s[bt_upd.slot].pcpn : r1[26:25];
          bt_upd.m.prov_way = bt_s2_pre.valid ? bt_s2_pre.s[bt_upd.slot].prov_way : r1[27];
          bt_upd.m.prov_cnt = bt_s2_pre.valid ? bt_s2_pre.s[bt_upd.slot].prov_cnt : r1[30:28];
          bt_upd.m.useful   = bt_s2_pre.valid ? bt_s2_pre.s[bt_upd.slot].useful : r2[15:0];
        end

        // LoopPredHw: drive hot periodic loop commits + random stress + refetch (S1 base pipelined 1 cycle -> S2!)
        lp_refetch   = (r1[35:31] == 5'd0);
        lp_s1_valid  = 1'b1;
        lp_s2_base   = lp_s1_base;
        lp_s1_base   = ((cyc + 1) < 2000) ? hot_pc[0] : hot_pc[r1[39:36]];
        lp_s2_car    = r1[40];
        lp_s2_cond_v = r1[44:41];
        for (int k = 0; k < FTB_SLOTS; k++) lp_s2_off[k] = 4'((r1[48:45] + 4'(k * 3)) & 4'hf);

        lp_cm_v    = 1'b0;
        lp_cm_pc   = hot_pc[0];
        lp_cm_adir = 1'b0;
        lp_cm_pdir = 1'b0;
        if (cyc < 2000) begin
          // Deterministic periodic 5-iter loop on hot_pc[0] to guarantee high-conf loop exits & ovl16 hits
          lp_cm_v    = 1'b1;
          lp_cm_pc   = hot_pc[0];
          lp_cm_adir = ((cyc % 6) != 5);
          lp_cm_pdir = 1'b1;
          lp_s2_car  = 1'b0;
          lp_s2_cond_v = 4'b0001;
          lp_s2_off[0] = 4'd0;
        end else if (r2[16]) begin
          lp_cm_v    = 1'b1;
          lp_cm_pc   = hot_pc[r2[27:24]] + XLEN_BITS'({r2[19:18], 1'b0});
          lp_cm_adir = ((cyc % 7) != 0);
          lp_cm_pdir = r2[32];
        end

        // Drive bpu_s2_late_eval & verify against behavioral reference!
        le_d_valid   = 1'b1;
        le_refetch   = 1'b0;
        le_seq       = FTB_BLK_ID_W'(cyc);
        le_r1        = '0;
        le_r1.valid  = 1'b1;
        le_r1.base   = sc_s2_base;
        le_r1.ah_v   = r3[0];
        le_self0     = !r3[0] && r3[1];
        le_ftb_hit   = 1'b1;
        le_ftb_ent   = '0;
        le_ftb_ent.valid = 1'b1;
        le_ftb_ent.pay.carried = lp_s2_car;
        le_bnd       = block_bnd(le_r1.base);
        le_nslots    = 5'd16;
        le_in_rng    = r3[5:2];
        le_s2_win    = '0;
        le_ah_meta   = '0;
        le_sl3_rop   = r3[7:6];
        le_sl3_rval  = le_r1.base + 64'd4;
        le_sl3_rvc   = r3[8];
        for (int k = 0; k < FTB_SLOTS; k++) begin
          le_off[k]   = lp_s2_off[k];
          le_ty[k]    = (k < 3) ? BR_DIRECT : (r3[9] ? BR_DIRECT : BR_JAL);
          le_next[k]  = hot_pc[r3[13 + k*2 -: 2]];
          le_hbits[k] = r3[24 + k*3 -: 3];
          le_is_bwd[k] = (le_next[k] < le_r1.base);
          if (k < 3) begin
            le_ftb_ent.pay.cs[k].valid  = le_in_rng[k];
            le_ftb_ent.pay.cs[k].offset = le_off[k];
            le_ftb_ent.pay.cs[k].ctr    = r2[52 + k*2 +: 2];
          end else begin
            le_ftb_ent.pay.ts.valid   = le_in_rng[k];
            le_ftb_ent.pay.ts.offset  = le_off[k];
            le_ftb_ent.pay.ts.br_type = le_ty[k];
            le_ftb_ent.pay.ts.ctr     = r2[58 +: 2];
          end
          le_ah_meta.ex_tage[k].pcpn     = {1'b0, r3[36 + k*3 -: 3]};
          le_ah_meta.ex_tage[k].pred     = r3[48 + k];
          le_ah_meta.ex_tage[k].alt      = r3[52 + k];
          le_ah_meta.ex_tage[k].prov_cnt = r3[56 + k] ? 3'd3 : 3'd7;
          le_ah_meta.ex_tage[k].prov_u   = r2[60 +: 2];
          le_ah_meta.ex_tage[k].base_cnt = r3[61:60];
        end
        le_ftb1_meta = '{hit: le_ftb_hit, way: 2'd0, ent: le_ftb_hit ? le_ftb_ent : '0};
        // Build consistent S2 winner (le_s2_win, le_s2_fin) from le_ah_meta.pred
        begin
          logic [3:0] s2_tk;
          s2_tk = '0;
          for (int k = 0; k < FTB_SLOTS; k++)
            s2_tk[k] = le_in_rng[k] && ((le_ty[k] == BR_DIRECT) ? le_ah_meta.ex_tage[k].pred : 1'b1);
          for (int k = 0; k < FTB_SLOTS; k++) begin
            le_s2_win[k] = s2_tk[k];
            for (int j = 0; j < FTB_SLOTS; j++) begin
              if (j < k)      le_s2_win[k] &= (!s2_tk[j] || (le_off[k] <  le_off[j]));
              else if (j > k) le_s2_win[k] &= (!s2_tk[j] || (le_off[k] <= le_off[j]));
            end
          end
          le_s2_fin = '0;
          le_s2_fin.hit     = 1'b1;
          le_s2_fin.taken   = |le_s2_win;
          le_s2_fin.next    = le_bnd;
          le_s2_fin.ty      = BR_NONCTL;
          le_s2_fin.rvc     = le_s2_win[3] ? le_sl3_rvc : 1'b0;
          le_s2_fin.ras_op  = le_s2_win[3] ? le_sl3_rop : 2'd0;
          le_s2_fin.ras_val = le_sl3_rval;
          for (int k = 0; k < FTB_SLOTS; k++) if (le_s2_win[k]) begin
            le_s2_fin.slot    = UB_SLOT_W'(le_off[k]);
            le_s2_fin.ty      = le_ty[k];
            le_s2_fin.next    = le_next[k];
            le_s2_fin.hbits   = le_hbits[k];
            le_s2_fin.carried = (le_off[k] == 4'd0) && lp_s2_car;
          end
        end

        // Drive bpu_loop_hw S3 graduation update & S3->S2 bypass from registered previous cycle le_r_s3_q!
        lp_s3_v   = le_r_s3_q.valid && !lp_refetch;
        lp_s3_upd = le_r_s3_q.lp_upd;

        // Drive bpu_ctl arbitration check
        ctl_refetch  = r2[40];
        ctl_rf_pd    = r2[41];
        ctl_rep_in   = r2[42];
        ctl_pd_v     = r2[43];
        ctl_pd_fl    = r2[44];
        ctl_pdq_h    = r2[45];
        ctl_ic_rdy   = r2[46];
        ctl_fin_diff = r2[47];
        ctl_sc_ovr   = r2[48];
        ctl_r0.valid = r2[49];
        ctl_r0.sq    = r2[50];
        ctl_r1.valid = r2[51];
        #1;

        // ---- Check combinational outputs BEFORE posedge ----
        // Check SC S2 pre-sums & thresholds
        begin
          logic [7:0] exp_th_hi;
          logic signed [6:0] exp_pupd;
          int s2_iupd;
          sc_s2_pre_t exp_sc_pre;
          logic sc_pre_mis;
          exp_sc_pre = ref_sc_s2_pre;
          s2_iupd    = int'(((32'(sc_s2_base >> SLOT_SHIFT)) ^ (32'(sc_s2_base >> SLOT_SHIFT) >> 2)) & 32'd127);
          exp_th_hi  = 8'(ref_sc_upd_th >> 3);
          exp_pupd   = 7'(ref_sc_pupd[s2_iupd]);
          sc_pre_mis = 1'b0;
          if (FAULT_INJ == 1 && cyc >= 500 && exp_sc_pre.valid) exp_sc_pre.ps0_s[0] = exp_sc_pre.ps0_s[0] + 9'd1;
          if (exp_sc_pre.valid) begin
            if (sc_s2_pre.b7 !== exp_sc_pre.b7) sc_pre_mis = 1'b1;
            for (int sl = 0; sl < FTB_SLOTS; sl++) begin
              if ((9'(sc_s2_pre.ps0_s[sl] + sc_s2_pre.ps0_c[sl]) !== exp_sc_pre.ps0_s[sl]) ||
                  (9'(sc_s2_pre.ps1_s[sl] + sc_s2_pre.ps1_c[sl]) !== exp_sc_pre.ps1_s[sl]))
                sc_pre_mis = 1'b1;
            end
          end
          if (sc_s2_pre.valid !== exp_sc_pre.valid || sc_pre_mis ||
              sc_upd_th_hi !== exp_th_hi || sc_pupd_th !== exp_pupd ||
              sc_fh_neg !== (ref_sc_fh < 0) || sc_sh_neg !== (ref_sc_sh < 0)) begin
            $display("FAIL [bpu_sc] cyc=%0d v=%0b/%0b th=%0d/%0d pupd=%0d/%0d",
                     cyc, sc_s2_pre.valid, exp_sc_pre.valid, sc_upd_th_hi, exp_th_hi, sc_pupd_th, exp_pupd);
            nerr++;
          end
        end

        // Check BackTAGE S2 pre-select
        begin
          bt_s2_pre_t exp_bt;
          exp_bt = ref_bt_s2_pre;
          if (FAULT_INJ == 2 && cyc >= 500) exp_bt.valid = !exp_bt.valid;
          if (bt_s2_pre.valid !== exp_bt.valid || (exp_bt.valid && bt_s2_pre !== exp_bt)) begin
            $display("FAIL [bpu_back_tage] cyc=%0d v=%0b/%0b", cyc, bt_s2_pre.valid, exp_bt.valid);
            nerr++;
          end
          if (bt_s2_pre.valid && (bt_s2_pre.s[0].hit || bt_s2_pre.s[1].hit)) n_bt_hit++;
        end

        // Check LoopPredHw S2 lookup (including 1-cycle S3->S2 bypass & precomputed next_iter!)
        for (int k = 0; k < FTB_SLOTS; k++) begin
          logic [XLEN_BITS-1:0] bpc;
          int idx;
          logic [13:0] cur, exp_next;
          logic exp_hit, exp_exit;
          bpc = (lp_s2_car && (lp_s2_off[k] == 4'd0))
                ? (lp_s2_base - 64'd2) : (lp_s2_base + XLEN_BITS'(lp_s2_off[k] * 2));
          idx = lp_s2_cond_v[k] ? ref_lp_find(bpc) : -1;
          exp_hit  = (idx >= 0);
          exp_exit = 1'b0;
          cur      = '0;
          exp_next = '0;
          if (exp_hit) begin
            cur = ref_ovl_v[idx] ? ref_ovl_iter[idx] : ref_lp_arch[idx];
            if (lp_s3_v) begin
              for (int m = 0; m < FTB_SLOTS; m++)
                if (lp_s3_upd.t[m].valid && (int'(lp_s3_upd.t[m].idx) == idx))
                  cur = lp_s3_upd.t[m].post_iter;
            end
            exp_exit = (ref_lp_conf[idx] == 3'd7) && (ref_lp_past[idx] >= 14'd3) && (cur == ref_lp_past[idx]);
            exp_next = (cur == 14'h3fff) ? 14'h3fff : (cur + 14'd1);
          end
          if (FAULT_INJ == 3 && cyc >= 500 && k == 0) exp_hit = !exp_hit;
          if (lp_s2_out[k].hit !== exp_hit ||
              (exp_hit && (lp_s2_out[k].exit_ready !== exp_exit ||
                           lp_s2_out[k].dir !== ref_lp_dir[idx] ||
                           int'(lp_s2_out[k].idx) !== idx ||
                           lp_s2_out[k].next_iter !== exp_next))) begin
            $display("FAIL [bpu_loop_hw] cyc=%0d k=%0d hit=%0b/%0b exit=%0b/%0b",
                     cyc, k, lp_s2_out[k].hit, exp_hit, lp_s2_out[k].exit_ready, exp_exit);
            nerr++;
          end
          if (exp_exit) n_lp_exit++;
        end

        // Check bpu_s2_late_eval s3_ovr exact disagree invariant & S3 bpu_s3_can_skip_mask
        begin
          logic exp_dis;
          logic [NLANE-1:0] got_cskip, exp_cskip;
          exp_dis = pred_differs(unpack_s3_pred(le_r_s3_d.s3_fin), le_s2_fin);
          if (le_r_s3_d.s3_ovr && !exp_dis) begin
            $display("FAIL [s2_late_eval] cyc=%0d s3_ovr=1 but pred_differs=0", cyc);
            nerr++;
          end
          if (le_ftb_hit && bt_s2_pre.valid && sc_s2_pre.valid && !le_r_s3_d.s3_ovr && exp_dis) begin
            $display("FAIL [s2_late_eval] cyc=%0d s3_ovr=0 but pred_differs=1", cyc);
            nerr++;
          end
          got_cskip = bpu_s3_can_skip_mask(le_r_s3_d);
          exp_cskip = '0;
          if (le_ftb_hit && bt_s2_pre.valid && sc_s2_pre.valid) begin
            logic eff_ah;
            eff_ah = le_r1.ah_v || le_self0;
            for (int k = 0; k < FTB_SLOTS; k++) begin
              logic [1:0] sc_c;
              logic       pd_c, fs_c, es_c, bs_c, ss_c, is_c, sk_c;
              ex_tage_slot_meta_t am_c;
              sc_c = (k < 3) ? le_ftb_ent.pay.cs[k].ctr : le_ftb_ent.pay.ts.ctr;
              pd_c = le_r_s3_d.s3_final_dir[k];
              am_c = le_ah_meta.ex_tage[k];
              fs_c = pd_c ? (sc_c == 2'd3) : (sc_c == 2'd0);
              es_c = !eff_ah || ((am_c.pred == pd_c) &&
                     ((am_c.pcpn >= 4'(EX_TN)) ||
                      ((pd_c ? (am_c.prov_cnt == 3'd7) : (am_c.prov_cnt == 3'd0)) &&
                       ((pd_c == am_c.alt) || (am_c.prov_u == 2'd3)))));
              bs_c = !le_r_s3_d.bt_meta.s[k].hit ||
                     (pd_c ? (le_r_s3_d.bt_meta.s[k].prov_cnt == 3'd7) : (le_r_s3_d.bt_meta.s[k].prov_cnt == 3'd0));
              ss_c = !le_r_s3_d.sc_low_conf_mask[k] && (le_r_s3_d.sc_pred_mask[k] == pd_c);
              is_c = !eff_ah || (le_ah_meta.itt.hit && (le_ah_meta.itt.conf == 2'd3) &&
                                 le_ah_meta.itt.u_mask[le_ah_meta.itt.hit_k]);
              if (!le_in_rng[k])             sk_c = 1'b0;
              else if (le_ty[k] == BR_DIRECT) sk_c = fs_c && es_c && bs_c && ss_c && !le_r_s3_d.lp_upd.t[k].valid;
              else if (ftb_br_ind(le_ty[k])) sk_c = (sc_c == 2'd3) && is_c;
              else                           sk_c = (sc_c == 2'd3);
              if (sk_c) exp_cskip[le_off[k]] = 1'b1;
            end
          end
          if (got_cskip !== exp_cskip) begin
            $display("FAIL [s3_can_skip_mask] cyc=%0d got=%04h exp=%04h", cyc, got_cskip, exp_cskip);
            nerr++;
          end
          if (le_r_s3_d.s3_ovr) n_s3_ovr++;
        end

        // Check bpu_ctl arbitration invariants (S3 > S2, refetch overrides all)
        begin
          logic exp_scp, exp_dv, exp_s2o, exp_ovr;
          logic [1:0] exp_sq, exp_hn, base_h;
          exp_scp = ctl_sc_ovr && !ctl_refetch;
          exp_dv  = ctl_r1.valid && !ctl_refetch && !exp_scp;
          exp_s2o = exp_dv && ctl_fin_diff;
          exp_ovr = exp_scp || exp_s2o;
          exp_sq  = exp_scp ? ({1'b0, ctl_r1.valid} + {1'b0, ctl_r0.valid}) : {1'b0, exp_s2o && ctl_r0.valid};
          base_h  = {1'b0, ctl_r0.valid && ctl_r0.sq};
          exp_hn  = (exp_scp && (exp_sq > base_h)) ? exp_sq : base_h;
          if ({ctl_sc_patch, ctl_d_valid, ctl_s2_ovr, ctl_ovr, ctl_sq_n, ctl_hold_n} !==
              {exp_scp, exp_dv, exp_s2o, exp_ovr, exp_sq, exp_hn}) begin
            $display("FAIL [bpu_ctl] cyc=%0d arb mismatch", cyc);
            nerr++;
          end
        end

        if (nerr >= 10) begin
          $display("FAIL tb_bpu_s3_late: aborting after %0d errors at cyc=%0d", nerr, cyc);
          $fatal(1);
        end

        // Clock edge & advance behavioral reference models
        begin
          s3_blk_t nxt_s3;
          nxt_s3 = le_r_s3_d;
          tick();
          sc_s2_base = sc_s1_base;
          ref_sc_step(sc_s0_rd, make_sc_index(32'(sc_s0_base >> SLOT_SHIFT), sc_s0_fh, sc_s0_ck, sc_s0_lht),
                      sc_s1_v, sc_upd_req);
          ref_bt_step(bt_s0_rd, bt_s0_base, bt_s0_fh, bt_s1_v, bt_s1_base, bt_s1_fh, bt_upd);
          ref_lp_step();
          le_r_s3_q = nxt_s3;
        end
      end
    end

    if (nerr == 0) begin
      $display("PASS tb_bpu_s3_late: %0d cycles, 0 mismatches (s3_ovr=%0d bt_hit=%0d lp_exit=%0d sc_upd=%0d)",
               NCYC, n_s3_ovr, n_bt_hit, n_lp_exit, n_sc_upd);
      $finish;
    end else begin
      $display("FAIL tb_bpu_s3_late: %0d mismatches", nerr);
      $fatal(1);
    end
  end

endmodule
`default_nettype wire
