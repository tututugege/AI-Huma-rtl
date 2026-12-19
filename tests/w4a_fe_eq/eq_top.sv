// Wave 4 Track W4-A equivalence & fault-injection testbench:
//   - W4-1 : ftq_ptr (precomputed bpu_m/clr_pd_cand & decoupled comm_ptr skip_empty) vs golden reference
//   - W4-2 : bpu_sc_hist (parallel S2/S3 push_scalar_blk) & bpu_eval S2 pre-sorted s2_blk_hist vs sc_make_blk_hist
//   - W4-9 : inst_fifo (write-side pre-decode) + front_head_fix vs raw un-predecoded reference
//   - W4-10: ftq_pc (1-entry ifu_head_pc_q cache) vs golden mem_q[ifu_ptr].pc0
`default_nettype none

module eq_top import ttg_cfg_pkg::*; import ftq_ibuf_pkg::*; import front_pkg::*;
  import bpu_pkg::*; import bpu_stage_pkg::*; import bpu_types_pkg::*; ();

  localparam int NCYC = 50000;
  localparam int W    = FTQ_IDX_WIDTH;

  logic clk = 1'b0;
  logic rst_n = 1'b0;
  always #5 clk = ~clk;

  // ---- Shared PRNG ----
  logic [63:0] rng = 64'h9e37_79b9_7f4a_7c15;
  function automatic logic [63:0] next_rng(input logic [63:0] x);
    logic [63:0] y;
    y = x ^ (x << 13);
    y = y ^ (y >> 7);
    y = y ^ (y << 17);
    return y;
  endfunction

  // =========================================================================
  // 1. W4-1 (ftq_ptr) + W4-10 (ftq_pc) golden lockstep test
  // =========================================================================
  logic                         p_flush, p_flush_now, p_recover;
  logic [W-1:0]                 p_recover_idx;
  logic                         p_s0_wr_en, p_s0_ifu_pop, p_s2_wr_en, p_pd_fire, p_pd_flush, p_pd_empty_blk;
  logic [1:0]                   p_s0_drop_tail_n;
  logic [COMMIT_WIDTH-1:0]      p_commit_valid, p_commit_is_last;
  logic [W-1:0]                 p_commit_ftq_idx [COMMIT_WIDTH];
  logic [FTQ_OFFSET_WIDTH-1:0]  p_commit_trap_off;
  logic                         p_train_adv;

  logic [W-1:0]                 d_train_ptr, d_comm_ptr, d_pd_ptr, d_s2_ptr, d_ifu_ptr, d_bpu_ptr, d_s0_wr_idx;
  logic                         d_ftq_full, d_ifu_empty, d_s2_empty, d_pd_at_s2_m1, d_train_active, d_train_force_evict;
  logic [1:0]                   d_ifu_cnt_sat;

  ftq_ptr u_dut_ptr (
    .clk, .rst_n,
    .flush           (p_flush),
    .flush_now       (p_flush_now),
    .recover         (p_recover),
    .recover_idx     (p_recover_idx),
    .s0_wr_en        (p_s0_wr_en),
    .s0_drop_tail_n  (p_s0_drop_tail_n),
    .s0_ifu_pop      (p_s0_ifu_pop),
    .s2_wr_en        (p_s2_wr_en),
    .pd_fire         (p_pd_fire),
    .pd_flush        (p_pd_flush),
    .pd_empty_blk    (p_pd_empty_blk),
    .commit_valid    (p_commit_valid),
    .commit_is_last  (p_commit_is_last),
    .commit_ftq_idx  (p_commit_ftq_idx),
    .commit_trap_off (p_commit_trap_off),
    .train_adv       (p_train_adv),
    .train_ptr       (d_train_ptr),
    .comm_ptr        (d_comm_ptr),
    .pd_ptr          (d_pd_ptr),
    .s2_ptr          (d_s2_ptr),
    .ifu_ptr         (d_ifu_ptr),
    .bpu_ptr         (d_bpu_ptr),
    .s0_wr_idx       (d_s0_wr_idx),
    .ftq_full        (d_ftq_full),
    .ifu_empty       (d_ifu_empty),
    .ifu_cnt_sat     (d_ifu_cnt_sat),
    .s2_empty        (d_s2_empty),
    .pd_at_s2_m1     (d_pd_at_s2_m1),
    .train_active    (d_train_active),
    .train_force_evict(d_train_force_evict)
  );

  // Golden serial reference for ftq_ptr
  logic [W-1:0]        g_train_ptr, g_comm_ptr, g_pd_ptr, g_s2_ptr, g_ifu_ptr, g_bpu_ptr;
  logic [FTQ_SIZE-1:0] g_empty_blk;

  // ftq_pc DUT + golden pc0[64]
  logic                         pc_mispred_eff, pc_s0_wr_eff, pc_s2_wr_eff, pc_pd_fire_eff;
  logic [XLEN_BITS-1:0]         pc_s0_addr, pc_pd_pc0, pc_ifu_addr, pc_pd_base_pc, pc_pd_next_pc;
  logic [5:0]                   pc_ifu_next_set_idx;
  logic [BACKEND_FETCH_WIDTH-1:0] pc_pd_pred_dir;
  logic [W-1:0]                 z_prf_idx [FTQ_PRF_PC_PORT_NUM];
  logic [FTQ_OFFSET_WIDTH-1:0]  z_prf_off [FTQ_PRF_PC_PORT_NUM];
  logic [XLEN_BITS-1:0]         z_prf_pc  [FTQ_PRF_PC_PORT_NUM];
  logic                         z_prf_pt  [FTQ_PRF_PC_PORT_NUM];
  logic                         z_prf_rvc [FTQ_PRF_PC_PORT_NUM];
  logic [XLEN_BITS-1:0]         z_prf_npc [FTQ_PRF_PC_PORT_NUM];
  logic [XLEN_BITS-1:0]         z_rob_pc, z_tr_pc0, z_tr_npc;
  logic                         z_rob_rvc, z_tr_car;
  logic [BACKEND_FETCH_WIDTH-1:0] z_tr_pt, z_tr_rvc;
  logic [W-1:0]                 z_dis_idx [DECODE_WIDTH];
  logic [FTQ_OFFSET_WIDTH-1:0]  z_dis_off [DECODE_WIDTH];
  logic [31:0]                  z_dis_pc  [DECODE_WIDTH];
  logic                         z_dis_rvc [DECODE_WIDTH];
`ifndef SYNTHESIS
  logic [W-1:0]                 z_cm_idx  [COMMIT_WIDTH];
  logic [FTQ_OFFSET_WIDTH-1:0]  z_cm_off  [COMMIT_WIDTH];
  logic [XLEN_BITS-1:0]         z_cm_pc   [COMMIT_WIDTH];
`endif

  assign pc_mispred_eff = p_recover && !p_flush && !p_flush_now;
  assign pc_s0_wr_eff   = p_s0_wr_en && !p_flush && !pc_mispred_eff;
  assign pc_s2_wr_eff   = p_s2_wr_en && !p_flush && !pc_mispred_eff;
  assign pc_pd_fire_eff = p_pd_fire  && !p_flush && !pc_mispred_eff;

  ftq_pc u_dut_pc (
    .clk, .rst_n,
    .flush           (p_flush),
    .recover         (pc_mispred_eff),
    .recover_idx     (p_recover_idx),
    .s0_wr_en        (pc_s0_wr_eff),
    .s0_idx          (d_s0_wr_idx),
    .s0_addr         (pc_s0_addr),
    .s2_wr_en        (pc_s2_wr_eff),
    .sc_patch_en     (1'b0),
    .s2_idx          (d_s2_ptr),
    .s2_pred_dir     ('0),
    .s2_next_pc      ('0),
    .pd_fire         (pc_pd_fire_eff),
    .pd_flush        (p_pd_flush),
    .pd_idx          (d_pd_ptr),
    .pd_carry        (1'b0),
    .pd_pc0          (pc_pd_pc0),
    .pd_pred_dir     ('0),
    .pd_is_rvc       ('0),
    .pd_next_pc      ('0),
    .mispred_en      (pc_mispred_eff),
    .mispred_idx     (p_recover_idx),
    .mispred_target  (64'h8000_1234),
    .ifu_pop         (p_s0_ifu_pop),
    .ifu_ptr         (d_ifu_ptr),
    .ifu_addr        (pc_ifu_addr),
    .ifu_next_set_idx(pc_ifu_next_set_idx),
    .pd_base_pc      (pc_pd_base_pc),
    .pd_out_pred_dir (pc_pd_pred_dir),
    .pd_out_next_pc  (pc_pd_next_pc),
    .ftq_head        (d_comm_ptr),
    .prf_idx         (z_prf_idx), .prf_off(z_prf_off),
    .prf_pc          (z_prf_pc),  .prf_pred_taken(z_prf_pt), .prf_is_rvc(z_prf_rvc), .prf_next_pc(z_prf_npc),
    .rob_idx         ('0), .rob_off('0), .rob_pc(z_rob_pc), .rob_is_rvc(z_rob_rvc),
    .train_idx       (d_train_ptr),
    .train_pc0       (z_tr_pc0), .train_carry(z_tr_car), .train_pred_taken(z_tr_pt),
    .train_is_rvc    (z_tr_rvc), .train_next_pc(z_tr_npc),
`ifndef SYNTHESIS
    .cm_idx          (z_cm_idx), .cm_off(z_cm_off), .cm_pc(z_cm_pc),
`endif
    .dis_idx         (z_dis_idx), .dis_off(z_dis_off), .dis_pc(z_dis_pc), .dis_is_rvc(z_dis_rvc)
  );

  logic [XLEN_BITS-1:0] g_pc0 [FTQ_SIZE];

  // =========================================================================
  // 2. W4-2 (bpu_sc_hist) golden lockstep test
  // =========================================================================
  logic                   sc_refetch, sc_pd_restore, sc_rep_ok, sc_ovr, sc_sc_ovr, sc_issue;
  logic                   sc_r0_v, sc_r1_v, sc_rf_rvc;
  logic [2:0]             sc_rf_type;
  logic [FTB_VA_BITS-1:0] sc_rf_rec_base;
  logic [XLEN_BITS-1:0]   sc_rf_pc, sc_rf_addr, sc_s0_base, sc_r0_base, sc_r1_base, sc_s3_base;
  logic [SC_BLKLHT_B-1:0] sc_r0_lht, sc_r1_lht, sc_s3_lht;
  sc_scalar_ck_t          sc_pd_ck, sc_rf_ck, sc_r1_ck, sc_s3_ck, d_spec_sc, g_spec_sc;
  sc_blk_hist_t           sc_s0_bh, sc_s2_bh, sc_s3_bh;
  logic [SC_BLKLHT_B-1:0] d_s0_lht;
  logic [SC_BLKLHT_N-1:0][SC_BLKLHT_B-1:0] g_spec_lht, g_arch_lht;
  sc_scalar_ck_t          g_arch_sc;

  bpu_sc_hist u_dut_sc (
    .clk, .rst_n,
    .refetch(sc_refetch), .pd_restore(sc_pd_restore), .rep_ok(sc_rep_ok),
    .pd_sc_ck(sc_pd_ck), .rf_sc_ck(sc_rf_ck), .rf_rec_base(sc_rf_rec_base),
    .rf_type(sc_rf_type), .rf_pc(sc_rf_pc), .rf_is_rvc(sc_rf_rvc), .refetch_address(sc_rf_addr),
    .ovr(sc_ovr), .sc_ovr(sc_sc_ovr), .issue(sc_issue),
    .s0_base(sc_s0_base), .s0_blk_hist(sc_s0_bh),
    .r0_valid(sc_r0_v), .r0_base(sc_r0_base), .r0_s0_blk_lht(sc_r0_lht),
    .r1_valid(sc_r1_v), .r1_base(sc_r1_base), .r1_s0_blk_lht(sc_r1_lht), .r1_sc_ck(sc_r1_ck),
    .s2_blk_hist(sc_s2_bh),
    .s3_base(sc_s3_base), .s3_s0_blk_lht(sc_s3_lht), .s3_sc_ck(sc_s3_ck), .s3_blk_hist(sc_s3_bh),
    .train_valid(1'b0), .train_pc('0), .train_br_type('0), .train_actual_dir(1'b0), .train_target('0),
    .t0_pop_cond(1'b0), .t0_pop_base('0), .t0_pop_dir(1'b0),
    .spec_sc_ck(d_spec_sc), .s0_blk_lht(d_s0_lht)
  );

  function automatic sc_scalar_ck_t ref_push_scalar_one(input sc_scalar_ck_t cur, input logic tk, input logic bwd);
    sc_scalar_ck_t n;
    n.cghr    = {cur.cghr[SC_CGHR_W-2:0], tk};
    n.bw_hist = {cur.bw_hist[SC_BW_W-2:0], tk && bwd};
    n.imli    = cur.imli;
    if (bwd) begin
      if (!tk)                  n.imli = 8'd0;
      else if (cur.imli < 8'hff) n.imli = cur.imli + 8'd1;
    end
    return n;
  endfunction

  function automatic sc_scalar_ck_t ref_push_scalar_blk(input sc_scalar_ck_t cur, input sc_blk_hist_t bh);
    sc_scalar_ck_t s;
    s = cur;
    for (int i = 0; i < 4; i++) begin
      if (3'(i) < bh.n) s = ref_push_scalar_one(s, bh.dirs[i], bh.bwd[i]);
    end
    return s;
  endfunction

  function automatic logic [SC_BLKLHT_B-1:0] ref_push_lht_blk(input logic [SC_BLKLHT_B-1:0] cur, input sc_blk_hist_t bh);
    logic [SC_BLKLHT_B-1:0] v;
    v = cur;
    for (int i = 0; i < 4; i++) if (3'(i) < bh.n) v = {v[SC_BLKLHT_B-2:0], bh.dirs[i]};
    return v;
  endfunction

  // =========================================================================
  // 3. W4-9 (inst_fifo + front_head_fix) golden lockstep test
  // =========================================================================
  logic                   f_refetch, f_rd_en, f_wr_en, f_full, f_empty;
  logic [$clog2(INST_FIFO_DEPTH+1)-1:0] f_size;
  inst_fifo_entry_t       f_wr_entry, f_rd_entry;

  inst_fifo u_dut_fifo (
    .clk, .rst_n, .refetch(f_refetch), .rd_en(f_rd_en), .wr_en(f_wr_en),
    .wr_entry(f_wr_entry), .rd_entry(f_rd_entry), .full(f_full), .empty(f_empty), .size(f_size)
  );

  logic [XLEN_BITS-1:0]   hf_pd_base_pc, hf_lh_pc;
  logic [FETCH_WIDTH-1:0] hf_pred_dir;
  logic                   hf_lh_valid;
  logic [15:0]            hf_lh_data;
  logic [31:0]            d_hf_insts   [FETCH_WIDTH];
  logic [FETCH_WIDTH-1:0] d_hf_valid, d_hf_pf, d_hf_pf_hi, d_hf_rvc;
  logic [1:0]             d_hf_ptype   [FETCH_WIDTH];
  logic [KIND_W-1:0]      d_hf_kind    [FETCH_WIDTH];
  logic [XLEN_BITS-1:0]   d_hf_ptarget [FETCH_WIDTH], d_hf_slot_pc [FETCH_WIDTH], d_hf_pd_pc [FETCH_WIDTH];
  logic                   d_hf_carry, d_hf_straddle;
  logic [15:0]            d_hf_carry_low;
  logic [XLEN_BITS-1:0]   d_hf_group_end, d_hf_seq_next;

  front_head_fix u_dut_hf (
    .inst_e(f_rd_entry), .pd_base_pc(hf_pd_base_pc), .predict_dir(hf_pred_dir),
    .lh_valid(hf_lh_valid), .lh_pc(hf_lh_pc), .lh_data(hf_lh_data),
    .insts_o(d_hf_insts), .valid_o(d_hf_valid), .pf_o(d_hf_pf), .pf_hi_o(d_hf_pf_hi),
    .ptype_o(d_hf_ptype), .kind_o(d_hf_kind), .ptarget_o(d_hf_ptarget), .is_rvc_o(d_hf_rvc),
    .slot_pc_o(d_hf_slot_pc), .pd_pc_o(d_hf_pd_pc), .carry(d_hf_carry), .straddle(d_hf_straddle),
    .carry_low(d_hf_carry_low), .group_end_pc(d_hf_group_end), .seq_next_o(d_hf_seq_next)
  );

  // Reference raw RVC expanders for W4-9 golden check
  logic [31:0] ref_rvc_ex [FETCH_WIDTH];
  for (genvar i = 0; i < FETCH_WIDTH; i++) begin : g_ref_exp
    rvc_expand u_rexp (.h(f_rd_entry.half[i]), .inst(ref_rvc_ex[i]));
  end

  function automatic logic [KIND_W-1:0] ref_kind(input logic [31:0] inst);
    logic is_jal, is_br, is_jalr, rd_ra, is_ret;
    logic [KIND_W-1:0] k;
    is_jal  = (inst[6:0] == OPCODE_JAL);
    is_br   = (inst[6:0] == OPCODE_BRANCH);
    is_jalr = (inst[6:0] == OPCODE_JALR);
    rd_ra   = (inst[11:7] == 5'd1);
    is_ret  = (inst[19:15] == 5'd1) && (inst[11:7] == 5'd0) && (inst[31:20] == 12'd0);
    k       = BR_NONCTL;
    if (is_br)   k = BR_DIRECT;
    if (is_jal)  k = rd_ra ? BR_CALL : BR_JAL;
    if (is_jalr) k = is_ret ? BR_RET : rd_ra ? BR_ICALL : BR_IDIRECT;
    return k;
  endfunction

  // =========================================================================
  // Main test loop
  // =========================================================================
  initial begin
    // Zero unused arrays
    for (int i = 0; i < FTQ_PRF_PC_PORT_NUM; i++) begin z_prf_idx[i] = '0; z_prf_off[i] = '0; end
    for (int i = 0; i < DECODE_WIDTH; i++) begin z_dis_idx[i] = '0; z_dis_off[i] = '0; end
`ifndef SYNTHESIS
    for (int i = 0; i < COMMIT_WIDTH; i++) begin z_cm_idx[i] = '0; z_cm_off[i] = '0; end
`endif
    for (int i = 0; i < FTQ_SIZE; i++) g_pc0[i] = '0;

    p_flush = 0; p_flush_now = 0; p_recover = 0; p_recover_idx = '0;
    p_s0_wr_en = 0; p_s0_drop_tail_n = 0; p_s0_ifu_pop = 0; p_s2_wr_en = 0;
    p_pd_fire = 0; p_pd_flush = 0; p_pd_empty_blk = 0;
    p_commit_valid = '0; p_commit_is_last = '0; p_commit_trap_off = '0; p_train_adv = 0;
    for (int i = 0; i < COMMIT_WIDTH; i++) p_commit_ftq_idx[i] = '0;
    pc_s0_addr = '0; pc_pd_pc0 = '0;

    sc_refetch = 0; sc_pd_restore = 0; sc_rep_ok = 0; sc_ovr = 0; sc_sc_ovr = 0; sc_issue = 0;
    sc_r0_v = 0; sc_r1_v = 0; sc_rf_rvc = 0; sc_rf_type = '0; sc_rf_rec_base = '0;
    sc_rf_pc = '0; sc_rf_addr = '0; sc_s0_base = '0; sc_r0_base = '0; sc_r1_base = '0; sc_s3_base = '0;
    sc_r0_lht = '0; sc_r1_lht = '0; sc_s3_lht = '0;
    sc_pd_ck = '0; sc_rf_ck = '0; sc_r1_ck = '0; sc_s3_ck = '0;
    sc_s0_bh = '0; sc_s2_bh = '0; sc_s3_bh = '0;

    f_refetch = 0; f_rd_en = 0; f_wr_en = 0; f_wr_entry = '0;
    hf_pd_base_pc = '0; hf_lh_pc = '0; hf_pred_dir = '0; hf_lh_valid = 0; hf_lh_data = '0;

    g_train_ptr = '0; g_comm_ptr = '0; g_pd_ptr = '0; g_s2_ptr = '0; g_ifu_ptr = '0; g_bpu_ptr = '0;
    g_empty_blk = '0;
    g_spec_sc = '0; g_arch_sc = '0; g_spec_lht = '0; g_arch_lht = '0;

    // Reset
    rst_n = 1'b0;
    repeat (4) @(posedge clk);
    rst_n = 1'b1;
    // Initialize mem_q[0] so ifu_head_pc_q / pd_head_pc0_q match known 0
    @(negedge clk);
    p_s0_wr_en = 1'b1; pc_s0_addr = 64'h8000_0000;
    @(posedge clk);
    g_pc0[0] = 64'h8000_0000;
    g_bpu_ptr = 6'd1;
    @(negedge clk);
    p_s0_wr_en = 1'b0;

    for (int cyc = 0; cyc < NCYC; cyc++) begin
      logic [63:0] r0, r1, r2;
      logic [W-1:0] tot, ifu_c, s2_c, pd_c, cm_c;
      logic [1:0] drop_eff;
      logic [W-1:0] bpu_ad, bpu_as0;

      rng = next_rng(rng); r0 = rng;
      rng = next_rng(rng); r1 = rng;
      rng = next_rng(rng); r2 = rng;

      // ---- Drive valid FTQ ring ops ----
      tot   = g_bpu_ptr - g_comm_ptr;
      ifu_c = g_bpu_ptr - g_ifu_ptr;
      s2_c  = g_bpu_ptr - g_s2_ptr;
      pd_c  = g_s2_ptr  - g_pd_ptr;
      cm_c  = g_pd_ptr  - g_comm_ptr;

      p_flush          = (r0[7:0] < 8'd4);
      p_flush_now      = !p_flush && (cm_c != 0) && (r0[15:8] < 8'd5);
      p_recover        = !p_flush && !p_flush_now && (cm_c != 0) && (r0[23:16] < 8'd8);
      p_recover_idx    = g_comm_ptr + (r0[29:24] % cm_c);
      p_s0_drop_tail_n = (r0[31:30] == 2'd3) ? 2'd2 : r0[31:30];
      drop_eff         = (W'(p_s0_drop_tail_n) < ifu_c) ? p_s0_drop_tail_n : ifu_c[1:0];
      bpu_ad           = g_bpu_ptr - W'(drop_eff);
      p_s0_wr_en       = !p_flush && !p_recover && (tot < W'(FTQ_SIZE - 2)) && (ifu_c < 6'd14) && r0[32];
      p_s0_ifu_pop     = !p_flush && !p_recover && (ifu_c > W'(drop_eff)) && r0[33];
      p_s2_wr_en       = !p_flush && !p_recover && (s2_c > W'(drop_eff)) && r0[34];
      p_pd_fire        = !p_flush && !p_recover && (pd_c != 0) && r0[35] && (!p_s0_wr_en || (bpu_ad != g_pd_ptr)) && (!p_s2_wr_en || (g_s2_ptr != g_pd_ptr));
      p_pd_flush       = p_pd_fire && (r0[39:36] == 4'd0);
      // Real frontend never emits two consecutive empty blocks (ftq_ptr SVA forbids empty_blk_d[comm_ptr_d]==1)
      p_pd_empty_blk   = p_pd_fire && (r0[42:40] == 3'd0) && !g_empty_blk[g_pd_ptr - 6'd1];
      p_train_adv      = (g_comm_ptr != g_train_ptr) && r0[43];
      pc_s0_addr       = {25'd0, r1[38:1], 1'b0};
      pc_pd_pc0        = {25'd0, r2[38:1], 1'b0};

      // Avoid S0/S2 write index collision in ftq_pc
      if (p_s0_wr_en && p_s2_wr_en && (bpu_ad == g_s2_ptr)) p_s2_wr_en = 1'b0;

      p_commit_valid    = '0;
      p_commit_is_last  = '0;
      p_commit_trap_off = r0[47:44];
      for (int k = 0; k < COMMIT_WIDTH; k++) p_commit_ftq_idx[k] = g_comm_ptr;
      if (p_flush_now && (cm_c != 0)) begin
        p_commit_valid[0]   = 1'b1;
        p_commit_ftq_idx[0] = g_comm_ptr;
      end else if (!p_flush && !p_recover && (cm_c != 0) && r0[48]) begin
        logic [W-1:0] adv_k;
        adv_k = (cm_c > 6'd3) ? W'(r0[50:49]) : W'(r0[49] % cm_c);
        p_commit_valid[0]    = 1'b1;
        p_commit_is_last[0]  = 1'b1;
        p_commit_ftq_idx[0]  = g_comm_ptr + adv_k;
      end

      // ---- Drive bpu_sc_hist ----
      sc_refetch    = (r1[3:0] == 4'd0);
      sc_pd_restore = r1[4];
      sc_rep_ok     = r1[5];
      sc_ovr        = !sc_refetch && (r1[7:6] == 2'd0);
      sc_sc_ovr     = sc_ovr && r1[8];
      sc_issue      = !sc_refetch && !sc_ovr && r1[9];
      sc_r0_v       = r1[10];
      sc_r1_v       = r1[11];
      sc_rf_rvc     = r1[12];
      sc_rf_type    = r1[13] ? BR_DIRECT : BR_JAL;
      sc_rf_rec_base= r1[51:14];
      sc_rf_pc      = {24'd0, r2[39:0]};
      sc_rf_addr    = {24'd0, r1[39:0]};
      sc_s0_base    = {24'd0, r0[39:0]};
      sc_r0_base    = {24'd0, r1[47:8]};
      sc_r1_base    = {24'd0, r2[47:8]};
      sc_s3_base    = {24'd0, r0[47:8]};
      sc_r0_lht     = r1[57:48];
      sc_r1_lht     = r2[57:48];
      sc_s3_lht     = r0[57:48];
      sc_pd_ck      = r1[29:0];
      sc_rf_ck      = r2[29:0];
      sc_r1_ck      = r0[29:0];
      sc_s3_ck      = r1[59:30];
      sc_s0_bh      = '{n: (r0[62:60] > 3'd4 ? 3'd4 : r0[62:60]), dirs: r1[63:60], bwd: r2[63:60]};
      sc_s2_bh      = '{n: (r1[62:60] > 3'd4 ? 3'd4 : r1[62:60]), dirs: r2[59:56], bwd: r0[59:56]};
      sc_s3_bh      = '{n: (r2[62:60] > 3'd4 ? 3'd4 : r2[62:60]), dirs: r0[55:52], bwd: r1[55:52]};

      // ---- Drive inst_fifo + front_head_fix ----
      f_refetch = (r2[4:0] == 5'd0);
      f_rd_en   = !f_empty && r2[5];
      f_wr_en   = (f_refetch || !f_full) && r2[6];
      f_wr_entry = '0;
      f_wr_entry.is_straddle = r2[7];
      f_wr_entry.single_word = r2[8];
      f_wr_entry.tail_ok     = r2[9];
      f_wr_entry.base        = {25'd0, r0[38:1], 1'b0};
      begin
        int nval;
        nval = int'(r2[13:10]) + 1;
        f_wr_entry.valid = '0;
        for (int i = 0; i < FETCH_WIDTH; i++) if (i < nval) f_wr_entry.valid[i] = 1'b1;
      end
      f_wr_entry.pf   = (r2[17:14] == 4'd0) ? f_wr_entry.valid : '0;
      f_wr_entry.up16 = r2[33:18];
      for (int i = 0; i < FETCH_WIDTH; i++) begin
        rng = next_rng(rng);
        f_wr_entry.half[i] = f_wr_entry.pf[i] ? 16'h0013 : rng[15:0];
      end
      hf_pd_base_pc = r2[34] ? f_rd_entry.base : {25'd0, r1[38:1], 1'b0};
      hf_pred_dir   = r2[50:35];
      hf_lh_valid   = r2[51];
      hf_lh_pc      = r2[52] ? f_rd_entry.base : {25'd0, r0[38:1], 1'b0};
      hf_lh_data    = r1[15:0];

      #1;

      // ---- Check W4-10 (ftq_pc ifu_addr === g_pc0[d_ifu_ptr]) ----
      begin
        logic [XLEN_BITS-1:0] chk_ifu_addr;
        chk_ifu_addr = pc_ifu_addr;
`ifdef FAULT_W4_10
        if (cyc == 100) chk_ifu_addr ^= 64'h4;
`endif
        if (chk_ifu_addr !== g_pc0[d_ifu_ptr]) begin
          $display("FAIL W4-10 cyc=%0d ifu_ptr=%0d dut=%h ref=%h", cyc, d_ifu_ptr, chk_ifu_addr, g_pc0[d_ifu_ptr]);
          $fatal(1);
        end
        if (pc_pd_base_pc !== g_pc0[d_pd_ptr]) begin
          $display("FAIL W4-10 pd_base_pc cyc=%0d pd_ptr=%0d dut=%h ref=%h", cyc, d_pd_ptr, pc_pd_base_pc, g_pc0[d_pd_ptr]);
          $fatal(1);
        end
      end

      // ---- Check W4-9 (inst_fifo + front_head_fix) when !f_empty ----
      if (!f_empty) begin
        logic [FETCH_WIDTH-1:0] rv, r_rvc, r_sa, r_sb, r_last_oh, r_keep, r_sraw, r_comp, r_strad, r_val;
        logic [31:0]            r_inst [FETCH_WIDTH];
        logic [KIND_W-1:0]      r_kind [FETCH_WIDTH];
        logic                   r_base_eq, r_carry;
        int                     last_i;
        rv = f_rd_entry.valid;
        last_i = 0;
        r_last_oh = '0;
        for (int i = 0; i < FETCH_WIDTH; i++) if (rv[i]) last_i = i;
        if (rv[0]) r_last_oh[last_i] = 1'b1;
        for (int i = 0; i < FETCH_WIDTH; i++) begin
          logic [31:0] w32;
          w32 = (i + 1 < FETCH_WIDTH && rv[i + 1]) ? {f_rd_entry.half[i + 1], f_rd_entry.half[i]} : {16'h0, f_rd_entry.half[i]};
          r_rvc[i]  = rv[i] && (f_rd_entry.half[i][1:0] != 2'b11);
          r_inst[i] = r_rvc[i] ? ref_rvc_ex[i] : w32;
          r_kind[i] = ref_kind(r_inst[i]);
        end
        // Sequential start scan
        r_sa = '0; r_sb = '0;
        begin
          int pos;
          pos = 0;
          while (pos < FETCH_WIDTH && rv[pos]) begin
            r_sa[pos] = 1'b1;
            pos += r_rvc[pos] ? 1 : 2;
          end
          pos = 1;
          while (pos < FETCH_WIDTH && rv[pos]) begin
            r_sb[pos] = 1'b1;
            pos += r_rvc[pos] ? 1 : 2;
          end
        end
        r_base_eq = (f_rd_entry.base == hf_pd_base_pc);
        r_carry   = hf_lh_valid && (hf_lh_pc == f_rd_entry.base) && (r_base_eq && rv[0]);
        for (int i = 0; i < FETCH_WIDTH; i++) begin
          logic ch;
          logic [XLEN_BITS-1:0] lp2;
          logic up_ok;
          ch = r_carry ? r_sb[i] : r_sa[i];
          lp2 = f_rd_entry.base + XLEN_BITS'(last_i * 2 + 2);
          up_ok = r_base_eq && rv[0] && !f_rd_entry.single_word && ((lp2[5:0] != 6'd0) || f_rd_entry.tail_ok);
          r_sraw[i]  = r_last_oh[i] && (r_base_eq && rv[0]) && ch && !r_rvc[i] && !f_rd_entry.pf[i];
          r_comp[i]  = r_sraw[i] && hf_pred_dir[i] && up_ok;
          r_strad[i] = r_sraw[i] && !r_comp[i];
          r_keep[i]  = (r_base_eq ? rv[i] : 1'b0) && (ch || (r_carry && (i == 0)));
          r_val[i]   = r_keep[i] && !r_strad[i];
        end
        begin
          logic [FETCH_WIDTH-1:0] chk_val;
          chk_val = d_hf_valid;
`ifdef FAULT_W4_9
          if (cyc == 100) chk_val ^= 16'h1;
`endif
          if (chk_val !== r_val) begin
            $display("FAIL W4-9 valid_o cyc=%0d dut=%h ref=%h", cyc, chk_val, r_val);
            $fatal(1);
          end
          for (int i = 0; i < FETCH_WIDTH; i++) begin
            logic [31:0] exp_inst;
            logic [KIND_W-1:0] exp_kind;
            if (i == 0 && r_carry) begin
              exp_inst = {f_rd_entry.half[0], hf_lh_data};
              exp_kind = ref_kind(exp_inst);
            end else if (r_comp[i]) begin
              exp_inst = {f_rd_entry.up16, f_rd_entry.half[last_i]};
              exp_kind = ref_kind(exp_inst);
            end else begin
              exp_inst = r_inst[i];
              exp_kind = r_kind[i];
            end
            if (f_rd_entry.pf[i]) begin
              exp_inst = 32'h00000013;
              exp_kind = BR_NONCTL;
            end
            if (d_hf_insts[i] !== exp_inst || d_hf_kind[i] !== exp_kind) begin
              $display("FAIL W4-9 lane %0d cyc=%0d inst dut=%h ref=%h kind dut=%0d ref=%0d",
                       i, cyc, d_hf_insts[i], exp_inst, d_hf_kind[i], exp_kind);
              $fatal(1);
            end
          end
        end
      end

      // ---- Advance clock & update golden models ----
      @(posedge clk);
      // Golden ftq_ptr update (exact original serial logic)
      begin
        logic [W-1:0]        rec_tail, d_rec, d_fl, d_pd, l_idx, c_s1, c_sp;
        logic                l_v, sk;
        logic [FTQ_SIZE-1:0] eb;
        logic [W-1:0]        n_tr, n_cm, n_pd, n_s2, n_if, n_bp;
        n_tr = ((g_train_ptr != g_comm_ptr) && p_train_adv) ? (g_train_ptr + 6'd1) : g_train_ptr;
        n_cm = g_comm_ptr; n_pd = g_pd_ptr; n_s2 = g_s2_ptr; n_if = g_ifu_ptr; n_bp = g_bpu_ptr;
        eb   = g_empty_blk;
        rec_tail = p_recover_idx + 6'd1;
        d_rec = g_bpu_ptr - rec_tail;
        d_fl  = g_bpu_ptr - g_comm_ptr;
        if (p_flush) begin
          n_pd = g_comm_ptr; n_s2 = g_comm_ptr; n_if = g_comm_ptr; n_bp = g_comm_ptr;
          for (int i = 0; i < FTQ_SIZE; i++) if ((W'(i) - g_comm_ptr) < d_fl) eb[i] = 1'b0;
        end else if (p_recover && !p_flush_now) begin
          n_pd = rec_tail; n_s2 = rec_tail; n_if = rec_tail; n_bp = rec_tail;
          for (int i = 0; i < FTQ_SIZE; i++) if ((W'(i) - rec_tail) < d_rec) eb[i] = 1'b0;
        end else begin
          if (drop_eff >= 2'd1) eb[g_bpu_ptr - 6'd1] = 1'b0;
          if (drop_eff >= 2'd2) eb[g_bpu_ptr - 6'd2] = 1'b0;
          bpu_as0 = bpu_ad + W'(p_s0_wr_en);
          n_bp = bpu_as0;
          if (p_s0_wr_en) eb[bpu_ad] = 1'b0;
          n_if = g_ifu_ptr + W'(p_s0_ifu_pop);
          n_s2 = g_s2_ptr  + W'(p_s2_wr_en);
          n_pd = g_pd_ptr  + W'(p_pd_fire);
          if (p_pd_fire) begin
            eb[g_pd_ptr] = p_pd_empty_blk;
            if (p_pd_flush) begin
              d_pd = bpu_as0 - n_pd;
              for (int i = 0; i < FTQ_SIZE; i++) if ((W'(i) - n_pd) < d_pd) eb[i] = 1'b0;
              n_bp = n_pd; n_if = n_pd; n_s2 = n_pd;
            end
          end
          if (p_flush_now) begin
            if (p_commit_valid[0]) begin
              c_s1 = (p_commit_trap_off != '0) ? (p_commit_ftq_idx[0] + 6'd1) : p_commit_ftq_idx[0];
              c_sp = c_s1 - g_comm_ptr;
              for (int i = 0; i < FTQ_SIZE; i++) if ((W'(i) - g_comm_ptr) < c_sp) eb[i] = 1'b0;
              n_cm = c_s1;
            end
          end else begin
            l_v = 1'b0; l_idx = g_comm_ptr;
            for (int k = 0; k < COMMIT_WIDTH; k++) if (p_commit_valid[k] && p_commit_is_last[k]) begin
              l_v = 1'b1; l_idx = p_commit_ftq_idx[k];
            end
            c_s1 = l_v ? (l_idx + 6'd1) : g_comm_ptr;
            c_sp = c_s1 - g_comm_ptr;
            for (int i = 0; i < FTQ_SIZE; i++) if ((W'(i) - g_comm_ptr) < c_sp) eb[i] = 1'b0;
            sk = (c_s1 != n_pd) && eb[c_s1];
            if (sk) eb[c_s1] = 1'b0;
            n_cm = c_s1 + W'(sk);
          end
        end
        // Golden ftq_pc memory update
        if (!pc_mispred_eff) begin
          if (pc_s0_wr_eff)   g_pc0[bpu_ad]   = pc_s0_addr;
          if (pc_pd_fire_eff) g_pc0[g_pd_ptr] = pc_pd_pc0;
        end
        g_train_ptr = n_tr; g_comm_ptr = n_cm; g_pd_ptr = n_pd;
        g_s2_ptr = n_s2; g_ifu_ptr = n_if; g_bpu_ptr = n_bp; g_empty_blk = eb;
      end

      // Golden bpu_sc_hist update
      begin
        logic [XLEN_BITS-1:0] rf_pc_n;
        logic rf_ic, rf_tk, rf_bwd;
        logic [SC_BLKLHT_W-1:0] s0_i, r0_i, r1_i, s3_i, rf_i, ob_i;
        rf_pc_n = sc_rf_pc + (sc_rf_rvc ? 64'd2 : 64'd4);
        rf_ic   = (sc_rf_type == BR_DIRECT);
        rf_tk   = (sc_rf_addr != rf_pc_n);
        rf_bwd  = (sc_rf_addr < sc_rf_pc);
        s0_i    = blk_lht_idx(32'(sc_s0_base >> SLOT_SHIFT));
        r0_i    = blk_lht_idx(32'(sc_r0_base >> SLOT_SHIFT));
        r1_i    = blk_lht_idx(32'(sc_r1_base >> SLOT_SHIFT));
        s3_i    = blk_lht_idx(32'(sc_s3_base >> SLOT_SHIFT));
        rf_i    = blk_lht_idx(sc_rf_rec_base[31:0]);
        if (sc_refetch) begin
          if (sc_pd_restore) begin
            g_spec_sc  = sc_pd_ck;
            g_spec_lht = g_arch_lht;
          end else if (sc_rep_ok) begin
            g_spec_sc  = rf_ic ? ref_push_scalar_one(sc_rf_ck, rf_tk, rf_bwd) : sc_rf_ck;
            g_spec_lht = g_arch_lht;
            if (rf_ic) g_spec_lht[rf_i] = {g_arch_lht[rf_i][SC_BLKLHT_B-2:0], rf_tk};
          end else begin
            g_spec_sc  = g_arch_sc;
            g_spec_lht = g_arch_lht;
          end
        end else if (sc_ovr) begin
          g_spec_sc = ref_push_scalar_blk(sc_sc_ovr ? sc_s3_ck : sc_r1_ck, sc_sc_ovr ? sc_s3_bh : sc_s2_bh);
          if (sc_r0_v)            g_spec_lht[r0_i] = sc_r0_lht;
          if (sc_sc_ovr && sc_r1_v) g_spec_lht[r1_i] = sc_r1_lht;
          ob_i = sc_sc_ovr ? s3_i : r1_i;
          g_spec_lht[ob_i] = ref_push_lht_blk(sc_sc_ovr ? sc_s3_lht : sc_r1_lht, sc_sc_ovr ? sc_s3_bh : sc_s2_bh);
        end else if (sc_issue) begin
          g_spec_sc        = ref_push_scalar_blk(g_spec_sc, sc_s0_bh);
          g_spec_lht[s0_i] = ref_push_lht_blk(g_spec_lht[s0_i], sc_s0_bh);
        end
      end

      #1;
      // ---- Compare W4-1 (ftq_ptr) & W4-2 (bpu_sc_hist) post-edge ----
      begin
        logic [W-1:0] chk_comm;
        sc_scalar_ck_t chk_sc;
        chk_comm = d_comm_ptr;
        chk_sc   = d_spec_sc;
`ifdef FAULT_W4_1
        if (cyc == 100) chk_comm ^= 6'd1;
`endif
`ifdef FAULT_W4_2
        if (cyc == 100) chk_sc.imli ^= 8'd1;
`endif
        if (d_train_ptr !== g_train_ptr || chk_comm !== g_comm_ptr || d_pd_ptr !== g_pd_ptr ||
            d_s2_ptr !== g_s2_ptr || d_ifu_ptr !== g_ifu_ptr || d_bpu_ptr !== g_bpu_ptr) begin
          $display("FAIL W4-1 cyc=%0d ptrs dut=(%0d,%0d,%0d,%0d,%0d,%0d) ref=(%0d,%0d,%0d,%0d,%0d,%0d)",
                   cyc, d_train_ptr, chk_comm, d_pd_ptr, d_s2_ptr, d_ifu_ptr, d_bpu_ptr,
                   g_train_ptr, g_comm_ptr, g_pd_ptr, g_s2_ptr, g_ifu_ptr, g_bpu_ptr);
          $fatal(1);
        end
        if (chk_sc !== g_spec_sc) begin
          $display("FAIL W4-2 cyc=%0d spec_sc dut=%h ref=%h", cyc, chk_sc, g_spec_sc);
          $fatal(1);
        end
      end

      @(negedge clk);
    end

    $display("PASS w4a_fe_eq: %0d cycles (W4-1 ftq_ptr, W4-2 bpu_sc_hist, W4-9 inst_fifo+head_fix, W4-10 ftq_pc)", NCYC);
    $finish;
  end

endmodule
`default_nettype wire
