// Ref: front-end/front_top.cpp  BPU + Unified FTQ-64 S2/PD path (no PTAB, no ptab_bypass, no front2back_fifo)
`default_nettype none

module front_pred_path import ttg_cfg_pkg::*; import front_pkg::*; import bpu_pkg::*; import bpu_stage_pkg::*;
  import bpu_types_pkg::FTB_BLK_ID_W; import ttg_sram_pkg::*; (
  input  logic                     clk,
  input  logic                     rst_n,
  input  logic [SRAM_SWEEP_AW-1:0] rst_sw_addr,
`ifdef VERILATOR
  input  sram_cfg_t                sram_cfg = DEFAULT_SRAM_CFG,
`else
  input  sram_cfg_t                sram_cfg,
`endif
  // control (front_ctrl)
  input  logic                global_refetch,
  input  logic [XLEN_BITS-1:0] refetch_address,
  input  logic                be_refetch,
  input  logic                bpu_icache_read_ready,
  input  logic                s2_wr_en,
  input  logic                s2_sc_patch_en,
  input  logic                predecode_can_run,
  input  logic                refetch_pd,
  // Unified FTQ-64 registered s2_ptr & pd_ptr prediction view (from ftq_ibuf)
  input  logic [FTQ_IDX_WIDTH-1:0] ftq_s2_idx,
  input  logic [FTQ_IDX_WIDTH-1:0] ftq_pd_idx,
  input  logic [XLEN_BITS-1:0]     ftq_pd_base_pc,
  input  logic [FETCH_WIDTH-1:0]   ftq_pd_pred_dir,
  input  logic [XLEN_BITS-1:0]     ftq_pd_next_pc,
  // repair information of a back-end branch mispredict (uses internal BPU rec_q[256])
  input  logic                rf_valid,
  input  logic [FTB_BLK_ID_W-1:0] rf_blk,
  input  logic                next_rf_valid,
  input  logic [FTB_BLK_ID_W-1:0] next_rf_blk,
  input  logic [2:0]          rf_type,
  input  logic [XLEN_BITS-1:0] rf_pc,
  input  logic                rf_is_rvc,
  // Single-branch/cycle FTQ train_ptr drain & single-block/cycle arch update (EXP-109)
  input  ftq_train_pkt_t      train_pkt,
  input  ftq_arch_blk_t       arch_blk,
  // instruction queue head
  input  inst_fifo_entry_t    inst_rd,
  // to control / fetch / icache FDIP
  output logic                bpu_icache_read_valid,
  output logic [XLEN_BITS-1:0] bpu_fetch_address,
  output logic                bpu_s2_wr_req,
  output logic                bpu_sc_patch,
  output logic [1:0]          bpu_override_squash_n,
  output logic [1:0]          bpu_hold_n,
  output logic                fdip_s2_en,
  output logic [XLEN_BITS-1:0] fdip_s2_va,
  output logic                fdip_s2_clear,
  output logic                checker_flush_enable,
  output logic [XLEN_BITS-1:0] checker_flush_address,
  // Unified FTQ-64 S2 and PD write bundles
  output fe_ftq_s2_t          fe2ftq_s2,
  output fe_ftq_pd_t          fe2ftq_pd,
  // front.out -> core_front2back (trimmed: instructions + ftq_idx only)
  output logic [FETCH_WIDTH-1:0] out_lane_valid,
  output logic [31:0]         out_instructions    [FETCH_WIDTH],
  output logic [FETCH_WIDTH-1:0] out_page_fault_inst,
  output logic [FETCH_WIDTH-1:0] out_pf_inst_hi,
  output logic [FTQ_IDX_WIDTH-1:0] out_ftq_idx
);

  // ---- BPU ----
  logic [XLEN_BITS-1:0]   bpu_predict_next_fetch_address, bpu_s2_base_pc;
  logic                   bpu_override_valid, bpu_s3_valid;
  logic [FETCH_WIDTH-1:0] bpu_pred_dir, bpu_s3_can_skip_mask;
  logic [FTB_BLK_ID_W-1:0] bpu_blk_id;

  logic                 pd_valid, pd_flush, pd_nb_valid, pd_hn;
  logic [1:0]           pd_ras_op;
  logic [HSYM_W-1:0]    pd_hbits;
  logic [XLEN_BITS-1:0] pd_ras_val, pd_nb_pc;

  // Cut B1: 1-cycle register decoupling BPU S2 (ovr / fin.next) & global_refetch from icache_fdip 8-entry dedup CAM
  logic                 fdip_s2_en_q, fdip_s2_clear_q;
  logic [XLEN_BITS-1:0] fdip_s2_va_q;
  always_ff @(posedge clk) begin
    if (!rst_n) begin
      fdip_s2_en_q    <= 1'b0;
      fdip_s2_va_q    <= '0;
      fdip_s2_clear_q <= 1'b0;
    end else begin
      fdip_s2_en_q    <= bpu_s2_wr_req;
      fdip_s2_va_q    <= bpu_predict_next_fetch_address;
      fdip_s2_clear_q <= global_refetch || bpu_override_valid;
    end
  end
  assign fdip_s2_en    = fdip_s2_en_q;
  assign fdip_s2_va    = fdip_s2_va_q;
  assign fdip_s2_clear = fdip_s2_clear_q;

  bpu u_bpu (
    .clk, .rst_n, .rst_sw_addr, .sram_cfg,
    .refetch                    (global_refetch),
    .refetch_address,
    .refetch_pd,
    .icache_read_ready          (bpu_icache_read_ready),
    .ftq_s2_idx                 (ftq_s2_idx),
    .rf_valid, .rf_blk, .next_rf_valid, .next_rf_blk, .rf_type, .rf_pc, .rf_is_rvc,
    .pd_valid, .pd_flush, .pd_hn, .pd_hbits, .pd_ras_op, .pd_ras_val,
    .pd_nb_valid, .pd_nb_pc,
    .train_valid                (train_pkt.valid),
    .train_pc                   (train_pkt.base_pc),
    .train_actual_dir           (train_pkt.actual_dir),
    .train_is_rvc               (train_pkt.is_rvc),
    .train_br_type              (train_pkt.br_type),
    .train_target               (train_pkt.target),
    .train_pred_dir             (train_pkt.pred_dir),
    .train_blk_id               (train_pkt.blk_id),
    .arch_taken_valid           (arch_blk.taken_valid),
    .arch_hsym                  (arch_blk.hsym),
    .arch_ras_op                (arch_blk.ras_op),
    .arch_ras_val               (arch_blk.ras_val),
    .icache_read_valid          (bpu_icache_read_valid),
    .fetch_address              (bpu_fetch_address),
    .override_valid             (bpu_override_valid),
    .override_squash_n          (bpu_override_squash_n),
    .hold_n                     (bpu_hold_n),
    .s2_wr_req                  (bpu_s2_wr_req),
    .sc_patch_en                (bpu_sc_patch),
    .s3_valid                   (bpu_s3_valid),
    .s3_can_skip_mask           (bpu_s3_can_skip_mask),
    .s2_base_pc                 (bpu_s2_base_pc),
    .predict_next_fetch_address (bpu_predict_next_fetch_address),
    .out_pred_dir               (bpu_pred_dir),
    .out_blk_id                 (bpu_blk_id)
  );

  // ---- S2 write / S3 in-place patch & can_skip_mask request to Unified FTQ-64 ----
  always_comb begin
    fe2ftq_s2                  = '0;
    fe2ftq_s2.wr_en            = s2_wr_en;
    fe2ftq_s2.sc_patch_en      = s2_sc_patch_en;
    fe2ftq_s2.base_pc          = bpu_s2_base_pc;
    fe2ftq_s2.pred_dir         = bpu_pred_dir;
    fe2ftq_s2.next_pc          = bpu_predict_next_fetch_address;
    fe2ftq_s2.blk_id           = bpu_blk_id;
    fe2ftq_s2.s3_valid         = bpu_s3_valid;
    fe2ftq_s2.s3_can_skip_mask = bpu_s3_can_skip_mask;
  end

  // ---- Head fix (line-straddle A/B merge + FTQ pd_ptr PC cut + RVC carry/straddler) ----
  logic                   lh_valid_q;
  logic [XLEN_BITS-1:0]   lh_pc_q;
  logic [15:0]            lh_data_q;
  logic [31:0]            hf_insts   [FETCH_WIDTH];
  logic [FETCH_WIDTH-1:0] hf_valid, hf_pf, hf_pf_hi, hf_rvc;
  logic [1:0]             hf_type    [FETCH_WIDTH];
  logic [KIND_W-1:0]      hf_kind    [FETCH_WIDTH];
  logic [XLEN_BITS-1:0]   hf_target  [FETCH_WIDTH], hf_slot_pc [FETCH_WIDTH], hf_pd_pc [FETCH_WIDTH];
  logic                   hf_carry, hf_straddle;
  logic [XLEN_BITS-1:0]   hf_end, hf_seq_next;
  logic [15:0]            hf_low;

  front_head_fix u_head_fix (
    .inst_e       (inst_rd),
    .pd_base_pc   (ftq_pd_base_pc),
    .predict_dir  (ftq_pd_pred_dir),
    .lh_valid     (lh_valid_q),
    .lh_pc        (lh_pc_q),
    .lh_data      (lh_data_q),
    .insts_o      (hf_insts),
    .valid_o      (hf_valid),
    .pf_o         (hf_pf),
    .pf_hi_o      (hf_pf_hi),
    .ptype_o      (hf_type),
    .kind_o       (hf_kind),
    .ptarget_o    (hf_target),
    .is_rvc_o     (hf_rvc),
    .slot_pc_o    (hf_slot_pc),
    .pd_pc_o      (hf_pd_pc),
    .carry        (hf_carry),
    .straddle     (hf_straddle),
    .carry_low    (hf_low),
    .group_end_pc (hf_end),
    .seq_next_o   (hf_seq_next)
  );

  // ---- Predecode checker ----
  logic [FETCH_WIDTH-1:0] checker_dir_corrected, pd_cut_valid;
  logic [XLEN_BITS-1:0]   checker_next_corrected;

  predecode_checker u_checker (
    .predict_dir                          (ftq_pd_pred_dir),
    .predict_next_fetch_address           (ftq_pd_next_pc),
    .predecode_type                       (hf_type),
    .predecode_target_address             (hf_target),
    .seq_next_pc                          (hf_seq_next),
    .predict_dir_corrected                (checker_dir_corrected),
    .predict_next_fetch_address_corrected (checker_next_corrected),
    .predecode_flush_enable               (checker_flush_enable)
  );
  assign checker_flush_address = checker_next_corrected;

  // Cut after the first predicted-taken lane, matching FrontControl::finish:
  // Wave 7 W7-D: speculate both carry=0 (a) and carry=1 (b) valid/taken/prefix-OR cones from pure FFs
  // (inst_rd, ftq_pd_pred_dir, lh_data_q) so out_lane_valid only adds 1 MUX2+AND after carry_raw & base_eq.
  function automatic logic kind_is_taken(input logic [KIND_W-1:0] k, input logic pred);
    case (ptype_of_kind(k))
      PREDECODE_BRANCH: return pred;
      PREDECODE_JAL,
      PREDECODE_JALR:   return 1'b1;
      default:          return 1'b0;
    endcase
  endfunction

  logic base_eq_f, carry_raw_f;
  logic [FETCH_WIDTH-1:0] pd_cut_valid_a, pd_cut_valid_b;

  always_comb begin
    logic                   b0, b1, b2, b3, l0, l1, l2, l3;
    logic                   asm_is_br, asm_is_j, comp_is_br, comp_is_j;
    logic [FETCH_WIDTH-1:0] va, vb, tka, tkb, tba, tbb;

    b0          = (inst_rd.base[15:0]  == ftq_pd_base_pc[15:0]);
    b1          = (inst_rd.base[31:16] == ftq_pd_base_pc[31:16]);
    b2          = (inst_rd.base[47:32] == ftq_pd_base_pc[47:32]);
    b3          = (inst_rd.base[63:48] == ftq_pd_base_pc[63:48]);
    base_eq_f   = (b0 && b1) && (b2 && b3);

    l0          = (lh_pc_q[15:0]  == inst_rd.base[15:0]);
    l1          = (lh_pc_q[31:16] == inst_rd.base[31:16]);
    l2          = (lh_pc_q[47:32] == inst_rd.base[47:32]);
    l3          = (lh_pc_q[63:48] == inst_rd.base[63:48]);
    carry_raw_f = (RVC_ENABLE != 0) && lh_valid_q && inst_rd.valid[0] && ((l0 && l1) && (l2 && l3));

    // asm_word[6:0] === lh_data_q[6:0]; comp_word[6:0] === inst_rd.pre_comp_word[6:0]
    asm_is_br   = (lh_data_q[6:0] == OPCODE_BRANCH);
    asm_is_j    = (lh_data_q[6:0] == OPCODE_JAL) || (lh_data_q[6:0] == OPCODE_JALR);
    comp_is_br  = (inst_rd.pre_comp_word[6:0] == OPCODE_BRANCH);
    comp_is_j   = (inst_rd.pre_comp_word[6:0] == OPCODE_JAL) || (inst_rd.pre_comp_word[6:0] == OPCODE_JALR);

    for (int i = 0; i < FETCH_WIDTH; i++) begin
      logic str_base, comp_base, comp_a, comp_b, str_a, str_b;
      logic s1_tk, comp_tk, asm_tk;
      str_base  = (RVC_ENABLE != 0) && inst_rd.pre_last_oh[i] && inst_rd.valid[0] &&
                  !inst_rd.pre_rvc[i] && !inst_rd.pf[i];
      comp_base = str_base && ftq_pd_pred_dir[i] && inst_rd.pre_up_ok;
      comp_a    = comp_base && inst_rd.pre_sa[i];
      comp_b    = comp_base && inst_rd.pre_sb[i];
      str_a     = str_base && inst_rd.pre_sa[i] && !comp_a;
      str_b     = str_base && inst_rd.pre_sb[i] && !comp_b;

      va[i]     = ((RVC_ENABLE != 0) ? (inst_rd.valid[i] && inst_rd.pre_sa[i]) : inst_rd.valid[i]) && !str_a;
      vb[i]     = ((RVC_ENABLE != 0) ? (inst_rd.valid[i] && (inst_rd.pre_sb[i] || (i == 0))) : inst_rd.valid[i]) &&
                  !str_b;

      s1_tk     = kind_is_taken(inst_rd.pre_kind[i], ftq_pd_pred_dir[i]);
      comp_tk   = comp_is_j || (comp_is_br && ftq_pd_pred_dir[i]);
      asm_tk    = asm_is_j  || (asm_is_br  && ftq_pd_pred_dir[0]);

      tka[i]    = va[i] && (comp_a ? comp_tk : s1_tk);
      tkb[i]    = vb[i] && ((i == 0) ? asm_tk : (comp_b ? comp_tk : s1_tk));
    end

    tba            = tka << 1;
    tba            = tba | (tba << 1);
    tba            = tba | (tba << 2);
    tba            = tba | (tba << 4);
    tba            = tba | (tba << 8);
    pd_cut_valid_a = va & ~tba;

    tbb            = tkb << 1;
    tbb            = tbb | (tbb << 1);
    tbb            = tbb | (tbb << 2);
    tbb            = tbb | (tbb << 4);
    tbb            = tbb | (tbb << 8);
    pd_cut_valid_b = vb & ~tbb;

    pd_cut_valid   = base_eq_f ? (carry_raw_f ? pd_cut_valid_b : pd_cut_valid_a) : '0;
  end

`ifndef SYNTHESIS
  logic [FETCH_WIDTH-1:0] pd_cut_valid_ref;
  always_comb begin
    logic [FETCH_WIDTH-1:0] tk_below_ref;
    tk_below_ref     = (hf_valid & checker_dir_corrected) << 1;
    tk_below_ref     = tk_below_ref | (tk_below_ref << 1);
    tk_below_ref     = tk_below_ref | (tk_below_ref << 2);
    tk_below_ref     = tk_below_ref | (tk_below_ref << 4);
    tk_below_ref     = tk_below_ref | (tk_below_ref << 8);
    pd_cut_valid_ref = hf_valid & ~tk_below_ref;
  end
  assert property (@(posedge clk) disable iff (!rst_n) (pd_cut_valid === pd_cut_valid_ref));
`endif

  front_pd_info u_pd (
    .clk, .rst_n, .checked(predecode_can_run), .flush(predecode_can_run && checker_flush_enable),
    .slot_pc(hf_slot_pc), .is_rvc(hf_rvc), .kind(hf_kind), .inst_valid(hf_valid),
    .ptype(hf_type), .pre_target(hf_target),
    .dir_corrected(checker_dir_corrected), .predict_dir(ftq_pd_pred_dir),
    .pd_next_pc(ftq_pd_next_pc),
    .pd_valid, .pd_flush, .pd_hn, .pd_hbits, .pd_ras_op, .pd_ras_val,
    .pd_nb_valid, .pd_nb_pc
  );

  // RVC carry state (a taken branch in the group inhibits sequential continuation)
  logic [XLEN_BITS-1:0] lh_new_pc;
  logic                 lh_new_valid, any_taken;
  always_comb begin
    any_taken    = |(hf_valid & checker_dir_corrected);
    lh_new_pc    = hf_end;
    lh_new_valid = hf_straddle && !any_taken &&
                   (!checker_flush_enable || (checker_next_corrected == lh_new_pc));
  end

  always_ff @(posedge clk) begin
    if (!rst_n || be_refetch)   lh_valid_q <= 1'b0;
    else if (predecode_can_run) lh_valid_q <= lh_new_valid;
    if (predecode_can_run) begin
      lh_pc_q   <= lh_new_pc;
      lh_data_q <= hf_low;
    end
  end

  // ---- Unified FTQ-64 PD write request + direct delivery to core_front2back ----
  always_comb begin
    logic [FETCH_WIDTH-1:0]      pd_br_m;
    logic [FTQ_OFFSET_WIDTH-1:0] pd_eoff;
    pd_br_m = '0;
    pd_eoff = '0;
    for (int i = 0; i < FETCH_WIDTH; i++) begin
      pd_br_m[i] = pd_cut_valid[i] && (hf_kind[i] != BR_NONCTL);
      if (pd_cut_valid[i]) pd_eoff = FTQ_OFFSET_WIDTH'(i);
    end
    fe2ftq_pd           = '0;
    fe2ftq_pd.fire      = predecode_can_run;
    fe2ftq_pd.flush     = predecode_can_run && checker_flush_enable;
    fe2ftq_pd.empty_blk = !(|pd_cut_valid);
    fe2ftq_pd.carry     = hf_carry;
    fe2ftq_pd.pc0       = hf_pd_pc[0];
    fe2ftq_pd.pred_dir  = pd_cut_valid & checker_dir_corrected;
    fe2ftq_pd.is_rvc    = hf_rvc;
    fe2ftq_pd.next_pc   = checker_next_corrected;
    for (int i = 0; i < FETCH_WIDTH; i++) fe2ftq_pd.slot_kind[i] = hf_kind[i];
    fe2ftq_pd.br_mask   = pd_br_m;
    fe2ftq_pd.end_off   = pd_eoff;
    fe2ftq_pd.end_taken = |(pd_cut_valid & checker_dir_corrected);

    out_lane_valid      = predecode_can_run ? pd_cut_valid : '0;
    out_instructions    = hf_insts;
    out_page_fault_inst = hf_pf;
    out_pf_inst_hi      = hf_pf_hi;
    out_ftq_idx         = ftq_pd_idx;
  end

endmodule

`default_nettype wire
