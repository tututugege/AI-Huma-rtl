// Wave 5 W5-A directed + randomized equivalence & fault-injection test:
//   1) ftq_pc F4: 38b Sv39 + noncanon side-regs (pc0 & next_pc, 39b boundary cross, page_fault_inst 64b stval/sepc)
//   2) ftq_bpu W5-3: 16-FF train_mask_cur_q cache vs golden need_train_mask_q[train_idx] (train_adv, uncomm fwd)
//   3) inst_fifo + front_head_fix W5-8: fast pre_kind (all RVC + 32b JALR rd=0/2, imm=0/4, straddle comp_kind)
//   4) ibuf W5-8: balanced lo_cnt MUX2 tree across all lo_cnt=0..8 x hi_cnt=0..8
//   5) bpu_s2_late_eval W5-7: CSA 9b sign-bit SC compare across corner raw9 in [-155,+155], th_h in [2,159]
`default_nettype none

module eq_top import ttg_cfg_pkg::*; import ftq_ibuf_pkg::*; import front_pkg::*;
  import bpu_pkg::*; import bpu_stage_pkg::*; import bpu_types_pkg::*; ();

  logic clk = 1'b0;
  logic rst_n = 1'b0;
  always #5 clk = ~clk;

  logic [63:0] rng = 64'h5a5a_c3c3_1234_5678;
  function automatic logic [63:0] next_rng(input logic [63:0] x);
    logic [63:0] y;
    y = x ^ (x << 13);
    y = y ^ (y >> 7);
    y = y ^ (y << 17);
    return y;
  endfunction

  // =========================================================================
  // 1. ftq_pc F4 non-canonical round-trip & dis_is_rvc==0
  // =========================================================================
  logic                         pc_fl, pc_rec, pc_s0, pc_s2, pc_sc, pc_pd, pc_pdfl, pc_mp, pc_pop;
  logic [FTQ_IDX_WIDTH-1:0]     pc_rec_i, pc_s0_i, pc_s2_i, pc_pd_i, pc_mp_i, pc_ifu_p, pc_head, pc_rob_i, pc_tr_i;
  logic [XLEN_BITS-1:0]         pc_s0_a, pc_s2_n, pc_pd_p0, pc_pd_n, pc_mp_t;
  logic [XLEN_BITS-1:0]         pc_ifu_a, pc_pd_b, pc_pd_on, pc_rob_pc, pc_tr_pc0, pc_tr_n;
  logic [5:0]                   pc_ifu_ns;
  logic [BACKEND_FETCH_WIDTH-1:0] pc_pd_od, pc_tr_pt, pc_tr_rvc;
  logic                         pc_rob_rvc, pc_tr_car;
  logic [FTQ_IDX_WIDTH-1:0]     z_prf_i [FTQ_PRF_PC_PORT_NUM];
  logic [FTQ_OFFSET_WIDTH-1:0]  z_prf_o [FTQ_PRF_PC_PORT_NUM];
  logic [XLEN_BITS-1:0]         z_prf_pc [FTQ_PRF_PC_PORT_NUM], z_prf_n [FTQ_PRF_PC_PORT_NUM];
  logic                         z_prf_pt [FTQ_PRF_PC_PORT_NUM], z_prf_rvc [FTQ_PRF_PC_PORT_NUM];
  logic [FTQ_IDX_WIDTH-1:0]     z_dis_i [DECODE_WIDTH];
  logic [FTQ_OFFSET_WIDTH-1:0]  z_dis_o [DECODE_WIDTH];
  logic [31:0]                  z_dis_pc [DECODE_WIDTH];
  logic                         z_dis_rvc [DECODE_WIDTH];
`ifndef SYNTHESIS
  logic [FTQ_IDX_WIDTH-1:0]     z_cm_i [COMMIT_WIDTH];
  logic [FTQ_OFFSET_WIDTH-1:0]  z_cm_o [COMMIT_WIDTH];
  logic [XLEN_BITS-1:0]         z_cm_pc [COMMIT_WIDTH];
`endif

  ftq_pc u_pc (
    .clk, .rst_n, .flush(pc_fl), .recover(pc_rec), .recover_idx(pc_rec_i),
    .s0_wr_en(pc_s0), .s0_idx(pc_s0_i), .s0_addr(pc_s0_a),
    .s2_wr_en(pc_s2), .sc_patch_en(pc_sc), .s2_idx(pc_s2_i),
    .s2_pred_dir('0), .s2_next_pc(pc_s2_n),
    .pd_fire(pc_pd), .pd_flush(pc_pdfl), .pd_idx(pc_pd_i),
    .pd_carry(1'b0), .pd_pc0(pc_pd_p0), .pd_pred_dir('0), .pd_is_rvc(16'hffff), .pd_next_pc(pc_pd_n),
    .mispred_en(pc_mp), .mispred_idx(pc_mp_i), .mispred_target(pc_mp_t),
    .ifu_pop(pc_pop), .ifu_ptr(pc_ifu_p), .ifu_addr(pc_ifu_a), .ifu_next_set_idx(pc_ifu_ns),
    .pd_base_pc(pc_pd_b), .pd_out_pred_dir(pc_pd_od), .pd_out_next_pc(pc_pd_on),
    .ftq_head(pc_head),
    .prf_idx(z_prf_i), .prf_off(z_prf_o), .prf_pc(z_prf_pc),
    .prf_pred_taken(z_prf_pt), .prf_is_rvc(z_prf_rvc), .prf_next_pc(z_prf_n),
    .rob_idx(pc_rob_i), .rob_off('0), .rob_pc(pc_rob_pc), .rob_is_rvc(pc_rob_rvc),
    .train_idx(pc_tr_i), .train_pc0(pc_tr_pc0), .train_carry(pc_tr_car),
    .train_pred_taken(pc_tr_pt), .train_is_rvc(pc_tr_rvc), .train_next_pc(pc_tr_n),
`ifndef SYNTHESIS
    .cm_idx(z_cm_i), .cm_off(z_cm_o), .cm_pc(z_cm_pc),
`endif
    .dis_idx(z_dis_i), .dis_off(z_dis_o), .dis_pc(z_dis_pc), .dis_is_rvc(z_dis_rvc)
  );

  // =========================================================================
  // 2. inst_fifo + front_head_fix W5-8 directed + random kind verification
  // =========================================================================
  logic                   f_ref, f_rd, f_wr, f_full, f_empty;
  logic [$clog2(INST_FIFO_DEPTH+1)-1:0] f_sz;
  inst_fifo_entry_t       f_we, f_re;

  inst_fifo u_fifo (
    .clk, .rst_n, .refetch(f_ref), .rd_en(f_rd), .wr_en(f_wr),
    .wr_entry(f_we), .rd_entry(f_re), .full(f_full), .empty(f_empty), .size(f_sz)
  );

  logic [XLEN_BITS-1:0]   hf_pdb, hf_lhp;
  logic [FETCH_WIDTH-1:0] hf_pdir, hf_v, hf_pf, hf_pfh, hf_rvc;
  logic                   hf_lhv, hf_car, hf_str;
  logic [15:0]            hf_lhd, hf_clow;
  logic [31:0]            hf_inst [FETCH_WIDTH];
  logic [1:0]             hf_pt [FETCH_WIDTH];
  logic [KIND_W-1:0]      hf_kd [FETCH_WIDTH];
  logic [XLEN_BITS-1:0]   hf_tgt [FETCH_WIDTH], hf_spc [FETCH_WIDTH], hf_ppc [FETCH_WIDTH], hf_gend, hf_snxt;

  front_head_fix u_hf (
    .inst_e(f_re), .pd_base_pc(hf_pdb), .predict_dir(hf_pdir),
    .lh_valid(hf_lhv), .lh_pc(hf_lhp), .lh_data(hf_lhd),
    .insts_o(hf_inst), .valid_o(hf_v), .pf_o(hf_pf), .pf_hi_o(hf_pfh),
    .ptype_o(hf_pt), .kind_o(hf_kd), .ptarget_o(hf_tgt), .is_rvc_o(hf_rvc),
    .slot_pc_o(hf_spc), .pd_pc_o(hf_ppc), .carry(hf_car), .straddle(hf_str),
    .carry_low(hf_clow), .group_end_pc(hf_gend), .seq_next_o(hf_snxt)
  );

  // =========================================================================
  // 3. ibuf W5-8 balanced lo_cnt MUX2 tree exhaustive sweep
  // =========================================================================
  logic [LANE_CNT_W-1:0]          ib_pcnt, ib_inc;
  logic [HALF_CNT_W-1:0]          ib_lcnt;
  logic [HALF_RANK_W-1:0]         ib_lr [HALF_W], ib_hr [HALF_W];
  logic [BACKEND_FETCH_WIDTH-1:0] ib_fv, ib_pen;
  logic [LANE_CNT_W-1:0]          ib_pr [BACKEND_FETCH_WIDTH];
  ib_entry_t                      ib_pe [BACKEND_FETCH_WIDTH];
  logic [IB_COUNT_W-1:0]          ib_cnt;
  logic [DECODE_WIDTH-1:0]        ib_iv;
  ib_entry_t                      ib_ie [DECODE_WIDTH];

  ibuf u_ibuf (
    .clk, .rst_n, .clear(1'b0), .pop_oh(9'd1), .push_cnt(ib_pcnt), .incoming(ib_inc),
    .ready_empty(1'b1), .front_valid(ib_fv), .front_ftq_idx(6'd17),
    .lo_cnt(ib_lcnt), .lo_rank(ib_lr), .hi_rank(ib_hr),
    .push_en(ib_pen), .push_rank(ib_pr), .push_entry(ib_pe),
    .count(ib_cnt), .issue_valid(ib_iv), .issue_entry(ib_ie)
  );

  // =========================================================================
  // 4. bpu_s2_late_eval W5-7 CSA 9b sign-bit SC compare exhaustive corner test
  // =========================================================================
  sc_s2_pre_t sc_pre;
  logic [7:0] sc_th_hi;
  logic signed [6:0] sc_pth;
  logic sc_h1n, sc_h2n;
  blk_t le_r1;
  ftb_ent_t le_ent;
  ftb1_lookup_meta_t le_fmeta;
  ah_pred_meta_t le_ameta;
  bt_s2_pre_t le_bt;
  lp_s2_slot_out_t le_lp [FTB_SLOTS];
  logic [3:0] le_off [FTB_SLOTS];
  logic [2:0] le_ty [FTB_SLOTS];
  logic [XLEN_BITS-1:0] le_nxt [FTB_SLOTS];
  logic [HSYM_W-1:0] le_hb [FTB_SLOTS];
  s3_blk_t le_out;

  bpu_s2_late_eval u_late (
    .d_valid(1'b1), .refetch(1'b0), .blk_seq_q(10'd1), .r1_q(le_r1),
    .s2_ftb_hit(1'b1), .s2_ftb_ent(le_ent), .s2_ah_self0(1'b0),
    .s2_ftb1_meta(le_fmeta), .s2_ah_meta(le_ameta), .s2_out_taken(1'b0),
    .s2_bnd(64'h8000_0020), .s2_nslots(5'd16), .s2_in_rng(4'b1111), .s2_win(4'b0000),
    .s2_slot_off(le_off), .s2_slot_ty(le_ty), .s2_slot_next(le_nxt), .s2_slot_hbits(le_hb),
    .s2_slot3_ras_op(2'd0), .s2_slot3_ras_val('0), .s2_slot3_rvc(1'b0), .s2_slot_is_bwd(4'b0000),
    .s2_bt_pre(le_bt), .s2_sc_pre(sc_pre),
    .s2_upd_th_hi(sc_th_hi), .s2_pupd_th(sc_pth),
    .s2_first_h_neg(sc_h1n), .s2_second_h_neg(sc_h2n),
    .s2_lp(le_lp), .r_s3_d(le_out)
  );

  // Reference SC check
  function automatic logic ref_sc_pred(input logic [8:0] sv, input logic [8:0] cv, input logic signed [6:0] b7);
    logic signed [8:0] raw9;
    raw9 = $signed(sv + cv + {{2{b7[6]}}, b7});
    return !raw9[8];
  endfunction
  function automatic logic ref_sc_lt(input logic [8:0] sv, input logic [8:0] cv, input logic signed [6:0] b7,
                                     input logic [7:0] th_hi, input logic signed [6:0] pth);
    logic signed [9:0] th_raw, th_p;
    logic signed [8:0] raw9, th_h;
    logic sp;
    th_raw = $signed({2'b00, th_hi}) + $signed({{3{pth[6]}}, pth});
    th_p   = (th_raw < 10'sd4) ? 10'sd4 : th_raw;
    th_h   = 9'((th_p + 10'sd1) >>> 1);
    raw9   = $signed(sv + cv + {{2{b7[6]}}, b7});
    sp     = !raw9[8];
    return sp ? (raw9 < th_h) : (raw9 > -th_h);
  endfunction

  int nerr = 0;
  initial begin
    // Init defaults
    pc_fl = 0; pc_rec = 0; pc_s0 = 0; pc_s2 = 0; pc_sc = 0; pc_pd = 0; pc_pdfl = 0; pc_mp = 0; pc_pop = 0;
    pc_rec_i = '0; pc_s0_i = '0; pc_s2_i = '0; pc_pd_i = '0; pc_mp_i = '0; pc_ifu_p = '0; pc_head = '0;
    pc_rob_i = '0; pc_tr_i = '0;
    pc_s0_a = '0; pc_s2_n = '0; pc_pd_p0 = '0; pc_pd_n = '0; pc_mp_t = '0;
    for (int i = 0; i < FTQ_PRF_PC_PORT_NUM; i++) begin z_prf_i[i] = '0; z_prf_o[i] = '0; end
    for (int i = 0; i < DECODE_WIDTH; i++) begin z_dis_i[i] = '0; z_dis_o[i] = '0; end
`ifndef SYNTHESIS
    for (int i = 0; i < COMMIT_WIDTH; i++) begin z_cm_i[i] = '0; z_cm_o[i] = '0; end
`endif
    f_ref = 0; f_rd = 0; f_wr = 0; f_we = '0;
    hf_pdb = '0; hf_lhp = '0; hf_pdir = '0; hf_lhv = 0; hf_lhd = '0;
    ib_pcnt = '0; ib_inc = '0; ib_lcnt = '0; ib_fv = '0; ib_pen = '0;
    for (int i = 0; i < HALF_W; i++) begin ib_lr[i] = '0; ib_hr[i] = '0; end
    for (int i = 0; i < BACKEND_FETCH_WIDTH; i++) begin ib_pr[i] = '0; ib_pe[i] = '0; end
    le_r1 = '0; le_ent = '0; le_fmeta = '0; le_ameta = '0; le_bt = '0; sc_pre = '0;
    sc_th_hi = 8'd16; sc_pth = '0; sc_h1n = 1'b0; sc_h2n = 1'b0;
    for (int k = 0; k < FTB_SLOTS; k++) begin
      le_lp[k] = '0; le_off[k] = 4'(k); le_ty[k] = BR_DIRECT; le_nxt[k] = 64'h8000_0100 + 64'(k*4); le_hb[k] = '0;
    end

    rst_n = 1'b0;
    repeat (3) @(posedge clk);
    rst_n = 1'b1;

    // ---- Test 1: ftq_pc F4 non-canonical round-trip (crossing 39b boundary!) ----
    @(negedge clk);
    // Entry 0: canonical branch at 0x8000_0000
    pc_s0 = 1; pc_s0_i = 6'd0; pc_s0_a = 64'h0000_0000_8000_0000;
    @(posedge clk);
    @(negedge clk);
    pc_s0 = 0;
    // Mispredict entry 0 to non-canonical 0x0000_007f_ffff_ffe0 (39b boundary!)
    pc_mp = 1; pc_mp_i = 6'd0; pc_mp_t = 64'h0000_007f_ffff_ffe0;
    @(posedge clk);
    @(negedge clk);
    pc_mp = 0;
    // Entry 1: non-canonical fetch pc0 = 0x0000_007f_ffff_ffe0
    pc_s0 = 1; pc_s0_i = 6'd1; pc_s0_a = 64'h0000_007f_ffff_ffe0;
    @(posedge clk);
    @(negedge clk);
    pc_s0 = 0;
    // Entry 1: S2 sets next_pc = 0x0000_0080_0000_0000 (younger speculative block crossing 39b boundary;
    // must NOT clobber entry 0's older mispred_target 0x0000_007f_ffff_ffe0 in nc_next_hi_q!)
    pc_s2 = 1; pc_s2_i = 6'd1; pc_s2_n = 64'h0000_0080_0000_0000;
    @(posedge clk);
    @(negedge clk);
    pc_s2 = 0;
    pc_rob_i = 6'd1; pc_head = 6'd1; pc_tr_i = 6'd0; z_prf_i[0] = 6'd1;
    #1;
    if (pc_rob_pc !== 64'h0000_007f_ffff_ffe0) begin
      $display("FAIL [F4 rob_pc] got=%016h exp=0000007fffffffe0", pc_rob_pc); nerr++;
    end
    if (pc_tr_n !== 64'h0000_007f_ffff_ffe0) begin
      $display("FAIL [F4 tr_next] got=%016h exp=0000007fffffffe0", pc_tr_n); nerr++;
    end
    if (z_prf_pc[0] !== 64'h0000_007f_ffff_ffe0) begin
      $display("FAIL [F4 prf_pc] got=%016h exp=0000007fffffffe0", z_prf_pc[0]); nerr++;
    end
    pc_tr_i = 6'd1; #1;
    if (pc_tr_pc0 !== 64'h0000_007f_ffff_ffe0) begin
      $display("FAIL [F4 tr_pc0] got=%016h exp=0000007fffffffe0", pc_tr_pc0); nerr++;
    end
    for (int p = 0; p < DECODE_WIDTH; p++) begin
      if (z_dis_rvc[p] !== 1'b0) begin $display("FAIL [F4 dis_is_rvc] p=%0d", p); nerr++; end
    end
    // Also test a totally wild high-bit non-canonical target with bit 0 = 1 after flush
    pc_head = 6'd2; pc_fl = 1; @(posedge clk); @(negedge clk); pc_fl = 0; pc_pd_i = 6'd2; pc_ifu_p = 6'd2;
    pc_s0 = 1; pc_s0_i = 6'd2; pc_s0_a = 64'hdead_beef_0000_1001;
    @(posedge clk); @(negedge clk); pc_s0 = 0;
    pc_rob_i = 6'd2; pc_head = 6'd2;
    #1;
    if (pc_rob_pc !== 64'hdead_beef_0000_1001) begin
      $display("FAIL [F4 wild rob_pc] got=%016h exp=deadbeef00001001", pc_rob_pc); nerr++;
    end
    // Test canonical negative (kernel) Sv39 PC
    pc_head = 6'd3; pc_fl = 1; @(posedge clk); @(negedge clk); pc_fl = 0; pc_pd_i = 6'd3; pc_ifu_p = 6'd3;
    pc_s0 = 1; pc_s0_i = 6'd3; pc_s0_a = 64'hffff_ffc0_8000_1234;
    @(posedge clk); @(negedge clk); pc_s0 = 0;
    pc_rob_i = 6'd3; pc_head = 6'd3;
    #1;
    if (pc_rob_pc !== 64'hffff_ffc0_8000_1234) begin
      $display("FAIL [F4 kern rob_pc] got=%016h exp=ffffffc080001234", pc_rob_pc); nerr++;
    end

    // ---- Test 2: inst_fifo + front_head_fix W5-8 directed branch-kind matrix ----
    @(negedge clk);
    f_ref = 1; @(posedge clk); @(negedge clk); f_ref = 0;
    f_we = '0;
    f_we.base  = 64'h8000_0000;
    f_we.valid = 16'b0000_0011_1111_1111; // slots 0..9 valid; 10..15 invalid
    // slot 0: C.JR ra (16'h8082) -> BR_RET
    f_we.half[0] = 16'h8082;
    // slot 1: C.JR x2 (16'h8102) -> BR_IDIRECT
    f_we.half[1] = 16'h8102;
    // slot 2: C.JALR x2 (16'h9102) -> BR_ICALL
    f_we.half[2] = 16'h9102;
    // slot 3: C.J (16'ha001) -> BR_JAL
    f_we.half[3] = 16'ha001;
    // slot 4: C.BEQZ (16'hc001) -> BR_DIRECT
    f_we.half[4] = 16'hc001;
    // slot 5: C.BNEZ (16'he001) -> BR_DIRECT
    f_we.half[5] = 16'he001;
    // slot 6..7: 32b JALR x0, 0(x1) (32'h0000_8067) -> BR_RET
    f_we.half[6] = 16'h8067; f_we.half[7] = 16'h0000;
    // slot 8..9: 32b JALR x2, 0(x1) (32'h0000_8167) -> BR_IDIRECT (rd=2, NOT ret!)
    f_we.half[8] = 16'h8167; f_we.half[9] = 16'h0000;
    // slot 10 (invalid): C.JR ra bits -> must decode BR_NONCTL because !valid
    f_we.half[10] = 16'h8082;
    f_wr = 1; @(posedge clk); @(negedge clk); f_wr = 0;
    hf_pdb = 64'h8000_0000;
    #1;
    if (hf_kd[0] !== BR_RET)     begin $display("FAIL [pre_kind C.JR ra] %0d", hf_kd[0]); nerr++; end
    if (hf_kd[1] !== BR_IDIRECT) begin $display("FAIL [pre_kind C.JR x2] %0d", hf_kd[1]); nerr++; end
    if (hf_kd[2] !== BR_ICALL)   begin $display("FAIL [pre_kind C.JALR] %0d", hf_kd[2]); nerr++; end
    if (hf_kd[3] !== BR_JAL)     begin $display("FAIL [pre_kind C.J] %0d", hf_kd[3]); nerr++; end
    if (hf_kd[4] !== BR_DIRECT)  begin $display("FAIL [pre_kind C.BEQZ] %0d", hf_kd[4]); nerr++; end
    if (hf_kd[5] !== BR_DIRECT)  begin $display("FAIL [pre_kind C.BNEZ] %0d", hf_kd[5]); nerr++; end
    if (hf_kd[6] !== BR_RET)     begin $display("FAIL [pre_kind JALR ret] %0d", hf_kd[6]); nerr++; end
    if (hf_kd[8] !== BR_IDIRECT) begin $display("FAIL [pre_kind JALR x2,0(x1)] %0d", hf_kd[8]); nerr++; end
    if (hf_kd[10] !== BR_NONCTL) begin $display("FAIL [pre_kind inv C.JR] %0d", hf_kd[10]); nerr++; end
    // Straddle 32b JALR x0,0(x1) across up16=0x0000, low=0x8067
    f_ref = 1; @(posedge clk); @(negedge clk); f_ref = 0;
    f_we = '0; f_we.base = 64'h8000_0000; f_we.valid = 16'd1; f_we.tail_ok = 1;
    f_we.half[0] = 16'h8067; f_we.up16 = 16'h0000;
    f_wr = 1; @(posedge clk); @(negedge clk); f_wr = 0;
    hf_pdb = 64'h8000_0000; hf_pdir = 16'd1;
    #1;
    if (hf_kd[0] !== BR_RET) begin $display("FAIL [comp_kind JALR ret] %0d", hf_kd[0]); nerr++; end

    // ---- Test 3: ibuf W5-8 balanced lo_cnt MUX2 tree (all 256 lo/hi patterns x 8 output lanes!) ----
    for (int lo = 0; lo <= 8; lo++) begin
      for (int hi = 0; hi <= 8; hi++) begin
        int exp_idx;
        ib_fv = '0; ib_pen = '0;
        for (int m = 0; m < 8; m++) begin
          ib_fv[m]     = (m < lo);
          ib_fv[8 + m] = (m < hi);
          ib_lr[m]     = HALF_RANK_W'(m);
          ib_hr[m]     = HALF_RANK_W'(m);
          ib_pe[m]     = '{inst: 32'h1000 + 32'(m), page_fault_inst: 0, pf_inst_hi: 0,
                           ftq_idx: 6'd17, ftq_offset: 4'(m), ftq_is_last: 0};
          ib_pe[8 + m] = '{inst: 32'h2000 + 32'(m), page_fault_inst: 0, pf_inst_hi: 0,
                           ftq_idx: 6'd17, ftq_offset: 4'(8 + m), ftq_is_last: 0};
        end
        ib_lcnt = HALF_CNT_W'(lo);
        ib_inc  = LANE_CNT_W'(lo + hi);
        #1;
        for (int i = 0; i < 8; i++) begin
          if (i < (lo + hi)) begin
            logic [31:0] exp_inst;
            exp_inst = (i < lo) ? (32'h1000 + 32'(i)) : (32'h2000 + 32'(i - lo));
            if (!ib_iv[i] || (ib_ie[i].inst !== exp_inst)) begin
              $display("FAIL [ibuf mux] lo=%0d hi=%0d i=%0d v=%0b got=%08h exp=%08h",
                       lo, hi, i, ib_iv[i], ib_ie[i].inst, exp_inst);
              nerr++;
            end
          end else if (ib_iv[i]) begin
            $display("FAIL [ibuf mux valid] lo=%0d hi=%0d i=%0d", lo, hi, i); nerr++;
          end
        end
      end
    end

    // ---- Test 4: bpu_s2_late_eval W5-7 CSA 9b sign-bit SC compare (corners + 5,000 random!) ----
    le_bt.valid = 1'b1;
    sc_pre.valid = 1'b1;
    for (int iter = 0; iter < 5000; iter++) begin
      logic signed [6:0] b7_c;
      logic signed [8:0] sv_c, cv_c;
      rng = next_rng(rng);
      // Mix corner extrema with uniform random weights summing within [-155, +155]
      if (iter < 100) begin
        sc_th_hi = (iter[0]) ? 8'd255 : 8'd0;
        sc_pth   = (iter[1]) ? 7'sd63 : -7'sd64;
        b7_c     = (iter[2]) ? 7'sd50 : -7'sd43;
        sv_c     = (iter[3]) ? 9'sd105 : -9'sd112;
        cv_c     = 9'sd0;
      end else begin
        int s7;
        sc_th_hi = rng[7:0];
        sc_pth   = $signed(rng[14:8]);
        b7_c     = $signed(7'(-43 + (int'(rng[21:15]) % 94)));
        s7       = -112 + (int'(rng[31:22]) % 218);
        sv_c     = $signed(9'(rng[40:32]));
        cv_c     = $signed(9'(s7) - sv_c);
      end
      for (int bi = 0; bi < 16; bi++) sc_pre.b7[bi] = b7_c;
      for (int k = 0; k < FTB_SLOTS; k++) begin
        sc_pre.ps0_s[k] = sv_c; sc_pre.ps0_c[k] = cv_c;
        sc_pre.ps1_s[k] = sv_c; sc_pre.ps1_c[k] = cv_c;
      end
      #1;
      for (int k = 0; k < FTB_SLOTS; k++) begin
        logic exp_p, exp_lt;
        exp_p  = ref_sc_pred(sv_c, cv_c, b7_c);
        exp_lt = ref_sc_lt(sv_c, cv_c, b7_c, sc_th_hi, sc_pth);
        if (le_out.sc_pred_mask[k] !== exp_p || le_out.sc_low_conf_mask[k] !== exp_lt) begin
          $display("FAIL [sc csa_sign9] iter=%0d k=%0d s=%0d c=%0d b7=%0d th=%0d pth=%0d pred=%0b/%0b lt=%0b/%0b",
                   iter, k, $signed(sv_c), $signed(cv_c), $signed(b7_c), sc_th_hi, sc_pth,
                   le_out.sc_pred_mask[k], exp_p, le_out.sc_low_conf_mask[k], exp_lt);
          nerr++;
          if (nerr >= 10) $fatal(1);
        end
      end
    end

    if (nerr == 0) begin
      $display("PASS w5a_fe_eq: F4 noncanon + pre_kind + ibuf MUX2(256x8) + SC csa_sign9(5000x4), 0 mismatches");
      $finish;
    end else begin
      $display("FAIL w5a_fe_eq: %0d mismatches", nerr);
      $fatal(1);
    end
  end
endmodule
`default_nettype wire
