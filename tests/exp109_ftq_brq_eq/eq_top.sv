// EXP-109 unit equivalence & fault-injection test for ftq_ibuf (in-place train_ptr bitmap drain)
// and bpu_ftb_brq (1-entry T0 handoff + 2-bank 1RW u_rec).
`default_nettype none

module eq_top;
  import ttg_cfg_pkg::*;
  import front_pkg::*;
  import bpu_pkg::*;
  import bpu_stage_pkg::*;
  import bpu_types_pkg::*;
  import ftq_ibuf_pkg::*;
  import ttg_sram_pkg::*;

  localparam int NVEC = `ifdef EQ_NVEC `EQ_NVEC `else 50000 `endif;

  logic clk = 1'b0;
  always #5 clk = ~clk;

  logic rst_n = 1'b0;

  // ---- Part 1: ftq_ibuf DUT signals ----
  logic [BACKEND_FETCH_WIDTH-1:0] front2ftq_valid;
  logic [31:0]                    front2ftq_inst [BACKEND_FETCH_WIDTH];
  logic [BACKEND_FETCH_WIDTH-1:0] front2ftq_page_fault_inst;
  logic [BACKEND_FETCH_WIDTH-1:0] front2ftq_pf_inst_hi;
  logic [FTQ_IDX_WIDTH-1:0]       front2ftq_ftq_idx;
  fe_ftq_s0_t                     fe2ftq_s0;
  fe_ftq_s2_t                     fe2ftq_s2;
  fe_ftq_pd_t                     fe2ftq_pd;
  ftq_fe_view_t                   ftq2fe;
  logic [DECODE_WIDTH-1:0]        idu_consume_fire;
  logic                           br_redirect_mispred, br_redirect_taken;
  logic [FTQ_IDX_WIDTH-1:0]       br_redirect_ftq_idx;
  logic [FTQ_OFFSET_WIDTH-1:0]    br_redirect_ftq_offset;
  logic [XLEN_BITS-1:0]           br_redirect_pc;
  logic                           rob_bcast_flush, rob_flush_now;
  logic [COMMIT_WIDTH-1:0]        rob_commit_valid;
  logic [FTQ_IDX_WIDTH-1:0]       rob_commit_uop_ftq_idx [COMMIT_WIDTH];
  logic [FTQ_OFFSET_WIDTH-1:0]    rob_commit_uop_ftq_offset [COMMIT_WIDTH];
  logic [COMMIT_WIDTH-1:0]        rob_commit_uop_ftq_is_last;
  logic [FTQ_IDX_WIDTH-1:0]       ftq_prf_pc_req_ftq_idx [FTQ_PRF_PC_PORT_NUM];
  logic [FTQ_OFFSET_WIDTH-1:0]    ftq_prf_pc_req_ftq_offset [FTQ_PRF_PC_PORT_NUM];
  logic [FTQ_IDX_WIDTH-1:0]       ftq_rob_pc_req_ftq_idx [FTQ_ROB_PC_PORT_NUM];
  logic [FTQ_OFFSET_WIDTH-1:0]    ftq_rob_pc_req_ftq_offset [FTQ_ROB_PC_PORT_NUM];
  logic [FTQ_IDX_WIDTH-1:0]       ftq_dis_req_ftq_idx [DECODE_WIDTH];
  logic [FTQ_OFFSET_WIDTH-1:0]    ftq_dis_req_ftq_offset [DECODE_WIDTH];

  logic [LSU_MDP_BITS-1:0]        ftq_dis_resp_mdp [DECODE_WIDTH];
  logic [31:0]                    ftq_dis_resp_pc [DECODE_WIDTH];
  logic [DECODE_WIDTH-1:0]        ftq_dis_resp_is_rvc;
  logic [FTQ_IDX_WIDTH-1:0]       ftq_head_out;
  logic [FTB_BLK_ID_W-1:0]        out_rf_blk;
  logic [2:0]                     out_rf_type;
  logic                           ftq2front_ready;
  logic [BACKEND_FETCH_WIDTH-1:0] ftq2front_fire;
  logic [DECODE_WIDTH-1:0]        ibuf2idu_valid;
  ib_entry_t                      ibuf2idu_entry [DECODE_WIDTH];
  logic [XLEN_BITS-1:0]           ftq_prf_pc_resp_pc [FTQ_PRF_PC_PORT_NUM];
  logic [FTQ_PRF_PC_PORT_NUM-1:0] ftq_prf_pc_resp_pred_taken;
  logic [FTQ_PRF_PC_PORT_NUM-1:0] ftq_prf_pc_resp_is_rvc;
  logic [XLEN_BITS-1:0]           ftq_prf_pc_resp_next_pc [FTQ_PRF_PC_PORT_NUM];
  logic [XLEN_BITS-1:0]           ftq_rob_pc_resp_pc [FTQ_ROB_PC_PORT_NUM];
  logic [FTQ_ROB_PC_PORT_NUM-1:0] ftq_rob_pc_resp_is_rvc;
  ftq_train_pkt_t                 ftq_train_pkt;
  ftq_arch_blk_t                  ftq_arch_blk;
`ifndef SYNTHESIS
  logic [XLEN_BITS-1:0]           ftq_commit_info_resp_pc [COMMIT_WIDTH];
`endif

  ftq_ibuf u_dut (
    .clk, .rst_n,
    .front2ftq_valid, .front2ftq_inst, .front2ftq_page_fault_inst, .front2ftq_pf_inst_hi, .front2ftq_ftq_idx,
    .fe2ftq_s0, .fe2ftq_s2, .fe2ftq_pd, .ftq2fe,
    .idu_consume_fire, .br_redirect_mispred, .br_redirect_taken,
    .br_redirect_ftq_idx, .br_redirect_ftq_offset, .br_redirect_pc,
    .rob_bcast_flush, .rob_flush_now,
    .rob_commit_valid, .rob_commit_uop_ftq_idx, .rob_commit_uop_ftq_offset, .rob_commit_uop_ftq_is_last,
    .ftq_prf_pc_req_ftq_idx, .ftq_prf_pc_req_ftq_offset,
    .ftq_rob_pc_req_ftq_idx, .ftq_rob_pc_req_ftq_offset,
    .ftq_dis_req_ftq_idx, .ftq_dis_req_ftq_offset,
    .ftq_dis_resp_mdp, .ftq_dis_resp_pc, .ftq_dis_resp_is_rvc,
    .ftq_head_out, .out_rf_blk, .out_rf_type, .ftq2front_ready, .ftq2front_fire,
    .ibuf2idu_valid, .ibuf2idu_entry,
    .ftq_prf_pc_resp_pc, .ftq_prf_pc_resp_pred_taken, .ftq_prf_pc_resp_is_rvc, .ftq_prf_pc_resp_next_pc,
    .ftq_rob_pc_resp_pc, .ftq_rob_pc_resp_is_rvc,
    .ftq_train_pkt, .ftq_arch_blk
`ifndef SYNTHESIS
    ,.ftq_commit_info_resp_pc
`endif
  );

  // ---- Part 2: bpu_ftb_brq DUT signals ----
  logic [SRAM_SWEEP_AW-1:0] rst_sw_addr = '0;
  logic                    rec_wr_en;
  logic [FTB_REC_W-1:0]    rec_wr_addr;
  ftb_rec_t                rec_wr_data;
  logic                    brq_upd_en, brq_t0_pop_cond, brq_t0_pop_dir;
  logic [XLEN_BITS-1:0]    brq_upd_start, brq_upd_ah_key_base, brq_upd_prev_base, brq_upd_pc;
  ex_fh_tag_t              brq_upd_ex_fh_tag;
  logic                    brq_upd_ah_v, brq_upd_ah_self0;
  logic [EX_TN*EX_TAGE_IDX_W-1:0] brq_train_idx;
  ftb1_lookup_meta_t       brq_upd_ftb1_meta;
  ah_pred_meta_t           brq_upd_ah_meta;
  sc_fh_t                  brq_upd_sc_fh;
  sc_scalar_ck_t           brq_upd_sc_sc;
  logic [SC_BLKLHT_B-1:0]  brq_upd_sc_blk_lht;
  logic [FTB_SLOTS-1:0]    brq_upd_sc_pred_mask, brq_upd_sc_low_conf_mask;
  bt_meta_t                brq_upd_bt_meta;
  ftb_br_upd_t             brq_upd_br;
  ftb_upd_pre_t            brq_upd_pre;
  logic [FTB_VA_BITS-1:0]  brq_t0_pop_base;

  bpu_ftb_brq u_brq (
    .clk, .rst_n, .rst_sw_addr, .sram_cfg(DEFAULT_SRAM_CFG),
    .rec_wr_en, .rec_wr_addr, .rec_wr_data,
    .train_valid     (ftq_train_pkt.valid),
    .train_pc        (ftq_train_pkt.base_pc),
    .train_actual_dir(ftq_train_pkt.actual_dir),
    .train_is_rvc    (ftq_train_pkt.is_rvc),
    .train_br_type   (ftq_train_pkt.br_type),
    .train_target    (ftq_train_pkt.target),
    .train_pred_dir  (ftq_train_pkt.pred_dir),
    .train_blk_id    (ftq_train_pkt.blk_id),
    .upd_en          (brq_upd_en),
    .upd_start       (brq_upd_start),
    .upd_ex_fh_tag   (brq_upd_ex_fh_tag),
    .upd_ah_v        (brq_upd_ah_v),
    .upd_ah_self0    (brq_upd_ah_self0),
    .upd_ah_key_base (brq_upd_ah_key_base),
    .upd_prev_base   (brq_upd_prev_base),
    .train_idx       (brq_train_idx),
    .upd_ftb1_meta   (brq_upd_ftb1_meta),
    .upd_ah_meta     (brq_upd_ah_meta),
    .upd_sc_fh       (brq_upd_sc_fh),
    .upd_sc_sc       (brq_upd_sc_sc),
    .upd_sc_blk_lht  (brq_upd_sc_blk_lht),
    .upd_sc_pred_mask(brq_upd_sc_pred_mask),
    .upd_sc_low_conf_mask(brq_upd_sc_low_conf_mask),
    .upd_bt_meta     (brq_upd_bt_meta),
    .upd_br          (brq_upd_br),
    .upd_pre         (brq_upd_pre),
    .upd_pc          (brq_upd_pc),
    .t0_pop_cond     (brq_t0_pop_cond),
    .t0_pop_base     (brq_t0_pop_base),
    .t0_pop_dir      (brq_t0_pop_dir)
  );

  // ---- Golden Reference Model for ftq_ibuf EXP-109 + bpu_ftb_brq ----
  logic [5:0]  ref_train_ptr, ref_comm_ptr, ref_pd_ptr, ref_s2_ptr, ref_ifu_ptr, ref_bpu_ptr;
  logic [63:0] ref_pc0       [FTQ_SIZE];
  logic        ref_carry     [FTQ_SIZE];
  logic [15:0] ref_pred      [FTQ_SIZE];
  logic [15:0] ref_rvc       [FTQ_SIZE];
  logic [63:0] ref_next_pc   [FTQ_SIZE];
  logic [9:0]  ref_blk_id    [FTQ_SIZE];
  logic [2:0]  ref_kind      [FTQ_SIZE][16];
  logic [15:0] ref_mask      [FTQ_SIZE];
  logic [3:0]  ref_end_off   [FTQ_SIZE];
  logic        ref_end_taken [FTQ_SIZE];
  logic        ref_empty_blk [FTQ_SIZE];

  // Golden bpu_ftb_brq state (4-entry 1-lane FIFO)
  ftb_rec_t        ref_rec [FTB_REC_N];
  ftq_train_pkt_t  ref_brq [4];
  int              ref_brq_h, ref_brq_n;
  logic            ref_rd_v;
  logic            ref_t1_v;
  logic [63:0]     ref_t1_pc, ref_t1_target;
  logic            ref_t1_act_dir, ref_t1_pred_dir;
  logic [2:0]      ref_t1_br_type;
  logic [3:0]      a2_gen = 4'd0;
  logic [9:0]      pend_s3_id = 10'd0;

  function automatic logic [63:0] ref_slot_pc(input int idx, input int off);
    logic [4:0] step;
    step = (off == 0) ? 5'd0 : (5'(off) + {4'b0, ref_carry[idx]});
    return ref_pc0[idx] + ({59'd0, step} << SLOT_SHIFT);
  endfunction

  function automatic logic [2:0] ref_hsym(input logic [63:0] bpc, input logic [63:0] tgt);
    logic [31:0] v;
    logic [2:0]  r;
    v = bpc[32:1] ^ tgt[32:1] ^ {7'd0, bpc[32:8]};
    r = '0;
    for (int i = 0; i < 32; i += 3) r = r ^ 3'(v >> i);
    return r;
  endfunction

  int unsigned rng = 32'h1090_c0de;
  function automatic int unsigned next_rng();
    rng = rng ^ (rng << 13);
    rng = rng ^ (rng >> 17);
    rng = rng ^ (rng << 5);
    return rng;
  endfunction

  int stat_train_pkts = 0, stat_arch_taken = 0, stat_evicts = 0, stat_mispreds = 0, stat_flushes = 0, stat_brq_pops = 0;

  initial begin : g_main
    automatic logic pend_flush_next = 1'b0;
    automatic logic pend_s3_v = 1'b0;
    automatic logic [9:0] blk_seq = 10'd1;
    automatic logic [63:0] pend_s3_base = '0;
    front2ftq_valid = '0;
    for (int i = 0; i < BACKEND_FETCH_WIDTH; i++) front2ftq_inst[i] = 32'h13;
    front2ftq_page_fault_inst = '0;
    front2ftq_pf_inst_hi = '0;
    front2ftq_ftq_idx = '0;
    fe2ftq_s0 = '0; fe2ftq_s2 = '0; fe2ftq_pd = '0;
    idu_consume_fire = '0;
    br_redirect_mispred = 1'b0; br_redirect_taken = 1'b0;
    br_redirect_ftq_idx = '0; br_redirect_ftq_offset = '0; br_redirect_pc = '0;
    rob_bcast_flush = 1'b0; rob_flush_now = 1'b0;
    rob_commit_valid = '0; rob_commit_uop_ftq_is_last = '0;
    for (int i = 0; i < COMMIT_WIDTH; i++) begin
      rob_commit_uop_ftq_idx[i] = '0;
      rob_commit_uop_ftq_offset[i] = '0;
    end
    for (int p = 0; p < FTQ_PRF_PC_PORT_NUM; p++) begin
      ftq_prf_pc_req_ftq_idx[p] = '0; ftq_prf_pc_req_ftq_offset[p] = '0;
    end
    ftq_rob_pc_req_ftq_idx[0] = '0; ftq_rob_pc_req_ftq_offset[0] = '0;
    for (int p = 0; p < DECODE_WIDTH; p++) begin
      ftq_dis_req_ftq_idx[p] = '0; ftq_dis_req_ftq_offset[p] = '0;
    end
    rec_wr_en = 1'b0; rec_wr_addr = '0; rec_wr_data = '0;

    // Reset sweep
    rst_n = 1'b0;
    for (int i = 0; i < 260; i++) begin
      rst_sw_addr = SRAM_SWEEP_AW'(i);
      @(posedge clk);
    end
    ref_train_ptr = '0; ref_comm_ptr = '0; ref_pd_ptr = '0;
    ref_s2_ptr = '0; ref_ifu_ptr = '0; ref_bpu_ptr = '0;
    for (int i = 0; i < FTQ_SIZE; i++) begin
      ref_pc0[i] = '0; ref_carry[i] = 1'b0; ref_pred[i] = '0; ref_rvc[i] = '0;
      ref_next_pc[i] = '0; ref_blk_id[i] = '0; ref_mask[i] = '0;
      ref_end_off[i] = '0; ref_end_taken[i] = 1'b0; ref_empty_blk[i] = 1'b0;
      for (int k = 0; k < 16; k++) ref_kind[i][k] = BR_NONCTL;
    end
    for (int i = 0; i < FTB_REC_N; i++) ref_rec[i] = '0;
    for (int i = 0; i < 4; i++) ref_brq[i] = '0;
    ref_brq_h = 0; ref_brq_n = 0; ref_rd_v = 1'b0;
    ref_t1_v = 1'b0; ref_t1_pc = '0; ref_t1_target = '0;
    ref_t1_act_dir = 1'b0; ref_t1_pred_dir = 1'b0; ref_t1_br_type = BR_NONCTL;
    @(negedge clk);
    rst_n = 1'b1;

    begin : g_loop
      for (int cyc = 0; cyc < NVEC; cyc++) begin
        logic [5:0] tot_cnt, ifu_cnt, s2_cnt, pd_cnt, cm_avail, lag_c, tot_tr_c;
        logic       do_flush, do_flush_now, do_mispred;
        logic       do_s0, do_s2, do_s3, do_pd, do_pd_flush, do_cm;
        logic [5:0] midx, tidx;
        logic [3:0] moff, toff;
        logic       mtk;
        logic [63:0] mtgt;
        ftq_train_pkt_t exp_pkt;
        ftq_arch_blk_t  exp_arch;
        logic           exp_adv;

        @(negedge clk);

        // Compute current pointer spans
        tot_cnt  = ref_bpu_ptr - ref_comm_ptr;
        ifu_cnt  = ref_bpu_ptr - ref_ifu_ptr;
        s2_cnt   = ref_bpu_ptr - ref_s2_ptr;
        pd_cnt   = ref_s2_ptr  - ref_pd_ptr;
        cm_avail = ref_pd_ptr  - ref_comm_ptr;
        lag_c    = ref_comm_ptr - ref_train_ptr;
        tot_tr_c = ref_bpu_ptr  - ref_train_ptr;

        // Default inputs
        fe2ftq_s0 = '0; fe2ftq_s2 = '0; fe2ftq_pd = '0;
        br_redirect_mispred = 1'b0; br_redirect_taken = 1'b0;
        br_redirect_ftq_idx = '0; br_redirect_ftq_offset = '0; br_redirect_pc = '0;
        rob_bcast_flush = pend_flush_next;
        rob_flush_now   = 1'b0;
        rob_commit_valid = '0; rob_commit_uop_ftq_is_last = '0;
        rec_wr_en = 1'b0;

        do_flush     = pend_flush_next;
        pend_flush_next = 1'b0;
        do_flush_now = !do_flush && (cm_avail > 0) && ((next_rng() & 63) == 0);
        do_mispred   = !do_flush && !do_flush_now && (cm_avail > 0) && ((next_rng() & 15) == 0);

        if (do_flush_now) begin
          tidx = ref_comm_ptr;
          toff = 4'(next_rng() & 15);
          rob_flush_now = 1'b1;
          rob_commit_valid[0] = 1'b1;
          rob_commit_uop_ftq_idx[0] = tidx;
          rob_commit_uop_ftq_offset[0] = toff;
          rob_commit_uop_ftq_is_last[0] = (next_rng() & 1) != 0;
          pend_flush_next = 1'b1;
          stat_flushes++;
        end else if (do_mispred) begin
          midx = ref_comm_ptr + 6'(next_rng() % cm_avail);
          moff = 4'(next_rng() & 15);
          mtk  = (next_rng() & 1) != 0;
          mtgt = {25'd0, next_rng(), 6'd0, 1'b0};
          br_redirect_mispred    = 1'b1;
          br_redirect_taken      = mtk;
          br_redirect_ftq_idx    = midx;
          br_redirect_ftq_offset = moff;
          br_redirect_pc         = mtgt;
          stat_mispreds++;
        end

        // Normal frontend S0 / S2 / S3 / PD & commit
        do_s0 = !do_flush && !do_mispred && (tot_cnt < 6'd62) && (ifu_cnt < 6'd14) && ((next_rng() & 3) != 0);
        if (do_s0) begin
          fe2ftq_s0.wr_en = 1'b1;
          fe2ftq_s0.addr  = {32'h0000_0000, 20'h80000 + 20'(next_rng() & 32'hffff), 7'd0, 4'(next_rng() & 15), 1'b0};
        end
        if (!do_flush && !do_mispred && (ifu_cnt > 0) && ((next_rng() & 1) != 0)) begin
          fe2ftq_s0.ifu_pop = 1'b1;
        end

        do_s3 = !do_flush && !do_mispred && pend_s3_v;
        if (do_s3) begin
          fe2ftq_s2.s3_valid = 1'b1;
          fe2ftq_s2.s3_can_skip_mask = 16'(next_rng());
          rec_wr_en   = 1'b1;
          rec_wr_addr = pend_s3_id[FTB_REC_W-1:0];
          rec_wr_data = '0;
          rec_wr_data.valid = 1'b1;
          rec_wr_data.id    = pend_s3_id;
          rec_wr_data.base  = sv39_pack(pend_s3_base);
        end
        pend_s3_v = 1'b0;

        do_s2 = !do_flush && !do_mispred && (s2_cnt > 0) && ((next_rng() & 3) != 0);
        if (do_s2) begin
          fe2ftq_s2.wr_en    = 1'b1;
          fe2ftq_s2.base_pc  = ref_pc0[ref_s2_ptr];
          fe2ftq_s2.pred_dir = 16'(next_rng());
          fe2ftq_s2.next_pc  = ref_pc0[ref_s2_ptr] + 64'd32;
          fe2ftq_s2.blk_id   = {a2_gen, ref_s2_ptr};
          pend_s3_v    = 1'b1;
          pend_s3_id   = {a2_gen, ref_s2_ptr};
          pend_s3_base = ref_pc0[ref_s2_ptr];
          if (ref_s2_ptr == 6'd63) a2_gen = a2_gen + 4'd1;
        end
        if (do_flush || do_mispred) a2_gen = a2_gen + 4'd1;

        do_pd = !do_flush && !do_mispred && (pd_cnt > 0) && ((next_rng() & 3) != 0);
        do_pd_flush = do_pd && ((next_rng() & 15) == 0);
        if (do_pd) begin
          logic [15:0] bm;
          logic [3:0]  eo;
          logic        et;
          bm = '0;
          eo = 4'(next_rng() & 15);
          et = (next_rng() & 1) != 0;
          fe2ftq_pd.fire      = 1'b1;
          fe2ftq_pd.flush     = do_pd_flush;
          fe2ftq_pd.empty_blk = 1'b0;
          fe2ftq_pd.carry     = 1'b0;
          fe2ftq_pd.pc0       = ref_pc0[ref_pd_ptr];
          fe2ftq_pd.is_rvc    = 16'(next_rng());
          fe2ftq_pd.next_pc   = ref_pc0[ref_pd_ptr] + 64'd64;
          for (int k = 0; k < 16; k++) begin
            logic [2:0] sk;
            int r;
            r = int'(next_rng() & 7);
            sk = (r < 4) ? BR_NONCTL : (r == 4 ? BR_DIRECT : (r == 5 ? BR_CALL : (r == 6 ? BR_RET : BR_JAL)));
            fe2ftq_pd.slot_kind[k] = sk;
            if (k <= int'(eo) && sk != BR_NONCTL) bm[k] = 1'b1;
          end
          fe2ftq_pd.br_mask   = bm;
          fe2ftq_pd.end_off   = eo;
          fe2ftq_pd.end_taken = et;
          fe2ftq_pd.pred_dir  = et ? (16'd1 << eo) : 16'd0;
          if (do_pd_flush) begin
            pend_s3_v = 1'b0;
            a2_gen    = a2_gen + 4'd1;
          end
        end

        do_cm = !do_flush && !do_flush_now && !do_mispred && (cm_avail > 0) && ((next_rng() & 1) != 0);
        if (do_cm) begin
          int nblk;
          nblk = 1 + int'(next_rng() % ((int'(cm_avail) > 4) ? 4 : int'(cm_avail)));
          for (int c = 0; c < nblk; c++) begin
            rob_commit_valid[c]          = 1'b1;
            rob_commit_uop_ftq_idx[c]    = ref_comm_ptr + 6'(c);
            rob_commit_uop_ftq_is_last[c] = 1'b1;
          end
        end

        #1; // Settle combinational outputs and compare against golden model!

        // Check ftq_train_pkt & ftq_arch_blk
        exp_pkt  = '0;
        exp_arch = '0;
        exp_adv  = 1'b0;
        if (ref_train_ptr != ref_comm_ptr) begin
          logic [15:0] m, rem;
          int foff;
          m = ref_mask[ref_train_ptr];
          foff = -1;
          for (int k = 15; k >= 0; k--) if (m[k]) foff = k;
          rem = (foff >= 0) ? (m & ~(16'd1 << foff)) : 16'd0;
          if (foff >= 0 && ref_kind[ref_train_ptr][foff] != BR_NONCTL) begin
            logic act_d, rvc_d;
            logic [63:0] pc_d;
            act_d = ref_end_taken[ref_train_ptr] && (foff == int'(ref_end_off[ref_train_ptr]));
            pc_d  = ref_slot_pc(int'(ref_train_ptr), foff);
            rvc_d = ref_rvc[ref_train_ptr][foff];
            exp_pkt.valid      = 1'b1;
            exp_pkt.base_pc    = pc_d;
            exp_pkt.is_rvc     = rvc_d;
            exp_pkt.pred_dir   = ref_pred[ref_train_ptr][foff];
            exp_pkt.actual_dir = act_d;
            exp_pkt.br_type    = ref_kind[ref_train_ptr][foff];
            exp_pkt.target     = act_d ? ref_next_pc[ref_train_ptr] : (pc_d + (rvc_d ? 64'd2 : 64'd4));
            exp_pkt.blk_id     = ref_blk_id[ref_train_ptr];
            stat_train_pkts++;
          end
          exp_adv = (rem == 16'd0) || (lag_c > 6'(FTQ_TRAIN_LAG)) || (tot_tr_c >= 6'(FTQ_SIZE - 2));
          if (exp_adv && (rem != 16'd0)) stat_evicts++;
          if (exp_adv && ref_end_taken[ref_train_ptr]) begin
            int eo_i;
            logic [2:0] ety;
            eo_i = int'(ref_end_off[ref_train_ptr]);
            ety  = ref_kind[ref_train_ptr][eo_i];
            if (ety != BR_NONCTL) begin
              logic [63:0] epc;
              logic ervc;
              epc  = ref_slot_pc(int'(ref_train_ptr), eo_i);
              ervc = ref_rvc[ref_train_ptr][eo_i];
              exp_arch.taken_valid = 1'b1;
              exp_arch.hsym        = ref_hsym(epc, ref_next_pc[ref_train_ptr]);
              if (ety == BR_CALL || ety == BR_ICALL) begin
                exp_arch.ras_op  = 2'd1;
                exp_arch.ras_val = epc + (ervc ? 64'd2 : 64'd4);
              end else if (ety == BR_RET) begin
                exp_arch.ras_op  = 2'd2;
              end
              stat_arch_taken++;
            end
          end
        end

        if (ftq_train_pkt !== exp_pkt) begin
          $display("FAIL cyc=%0d ftq_train_pkt mismatch!\n  got=%p\n  exp=%p\n  dut_tr=%0d dut_cm=%0d ref_tr=%0d ref_cm=%0d dut_mask=%04h ref_mask=%04h", cyc, ftq_train_pkt, exp_pkt, u_dut.u_ptr.train_ptr_q, u_dut.u_ptr.comm_ptr_q, ref_train_ptr, ref_comm_ptr, u_dut.u_bpu.need_train_mask_q[u_dut.u_ptr.train_ptr_q], ref_mask[ref_train_ptr]);
          $fatal(1);
        end
        if (ftq_arch_blk !== exp_arch) begin
          $display("FAIL cyc=%0d ftq_arch_blk mismatch!\n  got=%p\n  exp=%p", cyc, ftq_arch_blk, exp_arch);
          $fatal(1);
        end
        if (brq_upd_en !== ref_t1_v) begin
          $display("FAIL cyc=%0d brq_upd_en got=%0b exp=%0b", cyc, brq_upd_en, ref_t1_v);
          $fatal(1);
        end
        if (ref_t1_v && ((brq_upd_pc !== ref_t1_pc) || (brq_upd_br.actual_dir !== ref_t1_act_dir) ||
                         (brq_upd_br.pred_dir !== ref_t1_pred_dir) || (brq_upd_br.br_type !== ref_t1_br_type) ||
                         (brq_upd_br.target !== ref_t1_target))) begin
          $display("FAIL cyc=%0d brq T1 payload mismatch!", cyc);
          $fatal(1);
        end

        // Step golden models on posedge clk
        @(posedge clk);

        // 1. Golden bpu_ftb_brq step (4-entry 1-lane FIFO)
        begin
          logic do_pop_g, enq_g, enq_f, need_rd_g, rd_conf_g;
          logic [FTB_REC_W-1:0] nrid_g;
          ftb_rec_t rc_g;
          ftq_train_pkt_t h_pkt;
          do_pop_g = (ref_brq_n > 0) && ref_rd_v;
          h_pkt    = ref_brq[ref_brq_h];
          enq_g    = exp_pkt.valid && (exp_pkt.br_type != BR_NONCTL);

          ref_t1_v = 1'b0;
          if (do_pop_g) begin
            rc_g = ref_rec[h_pkt.blk_id[FTB_REC_W-1:0]];
            if (rc_g.valid && (rc_g.id == h_pkt.blk_id)) begin
              logic [FTB_VA_BITS-1:0] p_va, b_va;
              p_va = sv39_pack(h_pkt.base_pc);
              b_va = rc_g.base;
              if ((b_va == (p_va + FTB_VA_BITS'(1))) ||
                  ((p_va[FTB_VA_BITS-1:11] == b_va[FTB_VA_BITS-1:11]) && (p_va[10:0] >= b_va[10:0]) &&
                   ((p_va[10:0] - b_va[10:0]) < 11'd16))) begin
                ref_t1_v        = 1'b1;
                ref_t1_pc       = sv39_unpack(p_va);
                ref_t1_target   = sv39_unpack(sv39_pack(h_pkt.target));
                ref_t1_act_dir  = h_pkt.actual_dir;
                ref_t1_pred_dir = h_pkt.pred_dir;
                ref_t1_br_type  = h_pkt.br_type;
                stat_brq_pops++;
              end
            end
            ref_brq_h = (ref_brq_h + 1) & 3;
            ref_brq_n = ref_brq_n - 1;
          end
          enq_f = enq_g && (ref_brq_n < 4);
          if (enq_f) begin
            ref_brq[(ref_brq_h + ref_brq_n) & 3] = exp_pkt;
            ref_brq_n = ref_brq_n + 1;
          end
          if (rec_wr_en) ref_rec[rec_wr_addr] = rec_wr_data;
          need_rd_g = (ref_brq_n > 0);
          nrid_g    = need_rd_g ? ref_brq[ref_brq_h].blk_id[FTB_REC_W-1:0] : '0;
          rd_conf_g = 1'b0;
          ref_rd_v  = need_rd_g;
        end

        // 2. Golden ftq_ibuf step
        if (ref_train_ptr != ref_comm_ptr) begin
          logic [15:0] m, rem;
          int foff;
          m = ref_mask[ref_train_ptr];
          foff = -1;
          for (int k = 15; k >= 0; k--) if (m[k]) foff = k;
          rem = (foff >= 0) ? (m & ~(16'd1 << foff)) : 16'd0;
          if (exp_adv) begin
            ref_mask[ref_train_ptr] = 16'd0;
            ref_empty_blk[ref_train_ptr] = 1'b0;
            ref_train_ptr = ref_train_ptr + 6'd1;
          end else begin
            ref_mask[ref_train_ptr] = rem;
          end
        end

        if (do_flush) begin
          ref_pd_ptr  = ref_comm_ptr;
          ref_s2_ptr  = ref_comm_ptr;
          ref_ifu_ptr = ref_comm_ptr;
          ref_bpu_ptr = ref_comm_ptr;
        end else if (do_mispred) begin
          logic [15:0] lm;
          lm = '0;
          for (int k = 0; k < 16; k++) lm[k] = (k < int'(moff));
          ref_next_pc[midx]   = mtgt;
          ref_end_off[midx]   = moff;
          ref_end_taken[midx] = mtk;
          ref_mask[midx]      = (ref_mask[midx] & lm) | (16'd1 << moff);
          ref_pd_ptr  = midx + 6'd1;
          ref_s2_ptr  = midx + 6'd1;
          ref_ifu_ptr = midx + 6'd1;
          ref_bpu_ptr = midx + 6'd1;
        end else begin
          logic [5:0] s3_idx_g;
          s3_idx_g = ref_s2_ptr - 6'd1;
          if (fe2ftq_s0.wr_en) begin
            ref_pc0[ref_bpu_ptr]       = fe2ftq_s0.addr;
            ref_carry[ref_bpu_ptr]     = 1'b0;
            ref_pred[ref_bpu_ptr]      = '0;
            ref_rvc[ref_bpu_ptr]       = '0;
            ref_next_pc[ref_bpu_ptr]   = '0;
            ref_mask[ref_bpu_ptr]      = '0;
            ref_end_off[ref_bpu_ptr]   = '0;
            ref_end_taken[ref_bpu_ptr] = 1'b0;
            ref_bpu_ptr = ref_bpu_ptr + 6'd1;
          end
          if (fe2ftq_s0.ifu_pop) ref_ifu_ptr = ref_ifu_ptr + 6'd1;
          if (fe2ftq_s2.s3_valid && !(fe2ftq_pd.fire && (ref_pd_ptr == s3_idx_g))) begin
            ref_mask[s3_idx_g] = fe2ftq_s2.s3_can_skip_mask;
          end
          if (fe2ftq_s2.wr_en) begin
            ref_pred[ref_s2_ptr]    = fe2ftq_s2.pred_dir;
            ref_next_pc[ref_s2_ptr] = fe2ftq_s2.next_pc;
            ref_blk_id[ref_s2_ptr]  = fe2ftq_s2.blk_id;
            ref_s2_ptr = ref_s2_ptr + 6'd1;
          end
          if (fe2ftq_pd.fire) begin
            logic [15:0] cs;
            cs = fe2ftq_pd.flush ? 16'd0
               : ((fe2ftq_s2.s3_valid && (ref_pd_ptr == s3_idx_g))
                  ? fe2ftq_s2.s3_can_skip_mask : ref_mask[ref_pd_ptr]);
            ref_pc0[ref_pd_ptr]       = fe2ftq_pd.pc0;
            ref_carry[ref_pd_ptr]     = fe2ftq_pd.carry;
            ref_pred[ref_pd_ptr]      = fe2ftq_pd.pred_dir;
            ref_rvc[ref_pd_ptr]       = fe2ftq_pd.is_rvc;
            ref_next_pc[ref_pd_ptr]   = fe2ftq_pd.next_pc;
            ref_mask[ref_pd_ptr]      = fe2ftq_pd.br_mask & ~cs;
            ref_end_off[ref_pd_ptr]   = fe2ftq_pd.end_off;
            ref_end_taken[ref_pd_ptr] = fe2ftq_pd.end_taken;
            for (int k = 0; k < 16; k++) ref_kind[ref_pd_ptr][k] = fe2ftq_pd.slot_kind[k];
            ref_pd_ptr = ref_pd_ptr + 6'd1;
            if (fe2ftq_pd.flush) begin
              ref_bpu_ptr = ref_pd_ptr;
              ref_ifu_ptr = ref_pd_ptr;
              ref_s2_ptr  = ref_pd_ptr;
            end
          end
          if (do_flush_now) begin
            logic [15:0] lm;
            lm = '0;
            for (int k = 0; k < 16; k++) lm[k] = (k < int'(toff));
            ref_mask[tidx]      = ref_mask[tidx] & lm;
            ref_end_taken[tidx] = 1'b0;
            ref_comm_ptr        = (toff != 4'd0) ? (tidx + 6'd1) : tidx;
          end else if (do_cm) begin
            logic [5:0] lidx;
            lidx = ref_comm_ptr;
            for (int c = 0; c < COMMIT_WIDTH; c++) begin
              if (rob_commit_valid[c] && rob_commit_uop_ftq_is_last[c]) lidx = rob_commit_uop_ftq_idx[c] + 6'd1;
            end
            ref_comm_ptr = lidx;
          end
        end
      end
    end

    $display("PASS exp109_ftq_brq_eq: %0d cycles, train_pkts=%0d arch_taken=%0d evicts=%0d mispreds=%0d flushes=%0d brq_pops=%0d",
             NVEC, stat_train_pkts, stat_arch_taken, stat_evicts, stat_mispreds, stat_flushes, stat_brq_pops);
    $finish;
  end

endmodule
`default_nettype wire
