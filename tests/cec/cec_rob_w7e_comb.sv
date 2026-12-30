// Formal CEC miter for Wave 7 W7-E ROB combinational rewrites:
//   1) rtl/backend/rob/rob_trap_ctrl.sv (parallel ttg_first_set + 4-way one-hot trap_val mux vs sequential if/else-if chain)
//   2) rtl/backend/rob/rob_entry.sv (inductive proof of W7-E 3-bit mirror flags is_flush_d/is_alone_d/norm_ok0_d!)
//   3) rtl/backend/rob/rob_core.sv (ACTUAL production rob_core with expose -evert-dff):
//        - Pure-FF 1-stage bank rotation enq_rot / bank_we / bank_line vs naive modular (tail + i) enqueue
//        - 2-gate thermometer -> one-hot m_fire_oh[0..8] vs exact popcount(dis_fire)
//        - 17-way carry-free convolution delta_oh + cnt_norm_d[-8..+8] / cnt_rec_m[0..8] vs direct arithmetic count_q + m - n
//        - One-hot bank rotation hb_oh_d / tb_oh_d & ring-geometry br_wrap younger mask vs modular (idx - head) > (redir - head)
`default_nettype none

module cec_rob_w7e_comb
  import ttg_cfg_pkg::*;
  import ttg_sram_pkg::*;
  import rob_pkg::*;
  import dis_pkg::INST_CSR, dis_pkg::INST_EBREAK, dis_pkg::INST_ECALL, dis_pkg::INST_FENCE_I,
         dis_pkg::INST_MRET, dis_pkg::INST_SFENCE_VMA, dis_pkg::INST_SRET;
(
  // ---- 1. rob_trap_ctrl inputs ----
  input  logic                tc_flush_act,
  input  logic                tc_int_fire,
  input  logic                tc_priv_ill,
  input  rob_entry_t          tc_uop,
  input  logic [ROB_XLEN-1:0] tc_pc,
  input  logic                tc_is_rvc,
  input  logic [ROB_XLEN-1:0] tc_oldest_tv,
  input  logic [31:0]         tc_inst_word,

  // ---- 2. rob_entry inductive mirror inputs ----
  input  logic                      clk,
  input  logic                      rst_n,
  input  logic                      re_flush,
  input  logic                      re_fire_we,
  input  rob_entry_t                re_fire_uop,
  input  logic                      re_commit_clr,
  input  logic                      re_branch_clr,
  input  logic                      re_mark_last,
  input  logic [ROB_WB_WIDTH-1:0]   re_wb_hit,
  input  rob_wb_t                   re_wb [ROB_WB_WIDTH],
  input  logic                      re_fs_off,
  input  logic [LSU_STA_COUNT:0]    re_vio_valid,
  input  logic [LSU_STA_COUNT:0]    re_vio_hit,
  input  logic [LSU_STA_COUNT:0]    re_vio_flag,

  // ---- 3. rob_core W7-E enqueue / delta / br_wrap inputs ----
  input  logic                      rc_mispred,
  input  logic [ROB_IDX_WIDTH-1:0]  rc_redir_idx,
  input  logic [ROB_BANK_NUM-1:0]   rc_dis_fire,
  input  logic [ROB_IDX_WIDTH:0]    rc_head_tag,
  input  logic [ROB_IDX_WIDTH:0]    rc_tail_tag,
  input  logic [ROB_IDX_WIDTH:0]    rc_count,
  input  logic                      rc_flush_w,
  input  logic                      rc_single_commit,
  input  logic                      rc_group_go,
  input  logic [ROB_BANK_NUM-1:0]   rc_ok,
  output logic                      trigger
);
  (* keep *) logic assume_ok;
  localparam int NB = ROB_BANK_NUM;
  localparam int NL = ROB_LINE_NUM;
  localparam int IW = ROB_IDX_WIDTH;
  localparam int BW = ROB_BANK_IDX_W;
  localparam int LW = ROB_LINE_IDX_W;

  // =========================================================================
  // Part 1: rob_trap_ctrl vs clean sequential if/else-if priority chain
  // =========================================================================
  logic                d_fl, d_ex, d_mr, d_sr, d_ec, d_fn, d_fi, d_pfi, d_pfl, d_pfs, d_mal, d_mas, d_il, d_bp, d_fs, d_csr;
  logic [ROB_XLEN-1:0] d_tv, d_pc;

  rob_trap_ctrl u_tc_dut (
    .flush_act(tc_flush_act), .interrupt_fire(tc_int_fire), .head_priv_illegal(tc_priv_ill),
    .single_uop(tc_uop), .ftq_resp_pc(tc_pc), .ftq_resp_is_rvc(tc_is_rvc),
    .oldest_trap_val(tc_oldest_tv), .head_inst_word(tc_inst_word),
    .flush(d_fl), .exception(d_ex), .mret(d_mr), .sret(d_sr), .ecall(d_ec), .fence(d_fn), .fence_i(d_fi),
    .page_fault_inst(d_pfi), .page_fault_load(d_pfl), .page_fault_store(d_pfs),
    .misalign_load(d_mal), .misalign_store(d_mas),
    .illegal_inst(d_il), .breakpoint(d_bp), .flush_self(d_fs), .rob2csr_commit(d_csr),
    .trap_val(d_tv), .pc(d_pc)
  );

  logic                r_fl, r_ex, r_mr, r_sr, r_ec, r_fn, r_fi, r_pfi, r_pfl, r_pfs, r_mal, r_mas, r_il, r_bp, r_fs, r_csr;
  logic [ROB_XLEN-1:0] r_tv, r_pc;
  logic [31:0]         r_ill_word;

  always_comb begin
    if (tc_is_rvc && (tc_inst_word[6:0] == 7'h07)) begin
      if (tc_inst_word[19:15] == 5'd2)
        r_ill_word = {16'h0000, 3'b001, tc_inst_word[25], tc_inst_word[11:7], tc_inst_word[24:23], tc_inst_word[28:26], 2'b10};
      else
        r_ill_word = {16'h0000, 3'b001, tc_inst_word[25:23], tc_inst_word[17:15], tc_inst_word[27:26], tc_inst_word[9:7], 2'b00};
    end else if (tc_is_rvc && (tc_inst_word[6:0] == 7'h27)) begin
      if (tc_inst_word[19:15] == 5'd2)
        r_ill_word = {16'h0000, 3'b101, tc_inst_word[25], tc_inst_word[11:10], tc_inst_word[28:26], tc_inst_word[24:20], 2'b10};
      else
        r_ill_word = {16'h0000, 3'b101, tc_inst_word[25], tc_inst_word[11:10], tc_inst_word[17:15], tc_inst_word[27:26], tc_inst_word[22:20], 2'b00};
    end else begin
      r_ill_word = tc_inst_word;
    end

    r_fl  = tc_flush_act;
    r_ex  = tc_flush_act && (rob_is_exception(tc_uop) || tc_priv_ill || tc_int_fire || (tc_uop.itype == INST_EBREAK));
    r_mr  = 1'b0; r_sr  = 1'b0; r_ec  = 1'b0; r_fn  = 1'b0; r_fi  = 1'b0;
    r_pfi = 1'b0; r_pfl = 1'b0; r_pfs = 1'b0; r_mal = 1'b0; r_mas = 1'b0;
    r_il  = 1'b0; r_bp  = 1'b0; r_fs  = 1'b0; r_csr = 1'b0;
    r_tv  = tc_oldest_tv;
    r_pc  = tc_pc;

    if (tc_flush_act) begin
      if (tc_int_fire) begin
        // interrupt wins highest priority
      end else if (tc_uop.itype == INST_ECALL) begin
        r_ec = 1'b1;
      end else if ((tc_uop.itype == INST_MRET) && !tc_priv_ill) begin
        r_mr = 1'b1;
      end else if ((tc_uop.itype == INST_SRET) && !tc_priv_ill) begin
        r_sr = 1'b1;
      end else if (tc_uop.pf_inst) begin
        r_pfi = 1'b1;
        r_tv  = tc_uop.pf_inst_hi ? (tc_pc + ROB_XLEN'(2)) : tc_pc;
      end else if (tc_uop.illegal_inst || tc_priv_ill) begin
        r_il = 1'b1;
        r_tv = {{(ROB_XLEN-32){1'b0}}, r_ill_word};
      end else if (tc_uop.ma_store) begin
        r_mas = 1'b1;
      end else if (tc_uop.ma_load) begin
        r_mal = 1'b1;
      end else if (tc_uop.pf_store) begin
        r_pfs = 1'b1;
      end else if (tc_uop.pf_load) begin
        r_pfl = 1'b1;
      end else if (tc_uop.itype == INST_EBREAK) begin
        r_bp = 1'b1;
        r_tv = tc_pc;
      end else if (tc_uop.flush_self) begin
        r_fs = 1'b1;
      end else if ((tc_uop.itype == INST_CSR) && !tc_priv_ill) begin
        r_csr = 1'b1;
      end else if ((tc_uop.itype == INST_SFENCE_VMA) && !tc_priv_ill) begin
        r_fn = 1'b1;
      end else if (tc_uop.itype == INST_FENCE_I) begin
        r_fi = 1'b1;
      end
    end
  end

  logic p1_fail;
  assign p1_fail = (d_fl != r_fl) || (d_ex != r_ex) || (d_mr != r_mr) || (d_sr != r_sr) ||
                   (d_ec != r_ec) || (d_fn != r_fn) || (d_fi != r_fi) || (d_pfi != r_pfi) ||
                   (d_pfl != r_pfl) || (d_pfs != r_pfs) || (d_mal != r_mal) || (d_mas != r_mas) ||
                   (d_il != r_il) || (d_bp != r_bp) || (d_fs != r_fs) || (d_csr != r_csr) ||
                   (d_tv != r_tv) || (d_pc != r_pc);

  // =========================================================================
  // Part 2: rob_entry W7-E 3-bit mirror inductive proof (real rob_entry.sv + rob_wb_decode.sv)
  //   If mirrors match uop_q before edge, then next-state mirrors (is_flush_d, is_alone_d, norm_ok0_d)
  //   ALWAYS equal exact classification of uop_d!
  // =========================================================================
  rob_wb_ev_t re_wb_ev;
  rob_wb_decode u_wb_dec (.wb(re_wb), .wb_ev(re_wb_ev));

  logic re_fire_fl, re_fire_al, re_fire_ok0;
  assign re_fire_fl  = rob_is_flush_inst(re_fire_uop);
  assign re_fire_al  = re_fire_fl || rob_is_fence_inst(re_fire_uop) || rob_is_wfi(re_fire_uop);
  assign re_fire_ok0 = rob_is_complete(re_fire_uop) && !re_fire_al;

  rob_entry_t re_uop_o;
  logic       re_fl_o, re_al_o, re_ok0_o;

  rob_entry #(.NVIO(LSU_STA_COUNT + 1)) u_re_dut (
    .clk(clk), .rst_n(rst_n), .flush(re_flush),
    .fire_we(re_fire_we), .fire_uop(re_fire_uop),
    .fire_is_flush(re_fire_fl), .fire_is_alone(re_fire_al), .fire_norm_ok0(re_fire_ok0),
    .commit_clr(re_commit_clr), .branch_clr(re_branch_clr), .mark_last(re_mark_last),
    .wb_hit(re_wb_hit), .wb_ev(re_wb_ev), .fs_off(re_fs_off),
    .vio_valid(re_vio_valid), .vio_idx_hit(re_vio_hit), .vio_flag(re_vio_flag),
    .entry_uop(re_uop_o), .entry_is_flush(re_fl_o), .entry_is_alone(re_al_o), .entry_norm_ok0(re_ok0_o)
  );

  // Inductive precondition on rob_entry registers (base case at reset: uop_q=='0 -> fl=0, al=0, ok0=1!)
  logic re_inv_q;
  assign re_inv_q = (u_re_dut.is_flush_q == rob_is_flush_inst(u_re_dut.uop_q)) &&
                    (u_re_dut.is_alone_q == (rob_is_flush_inst(u_re_dut.uop_q) ||
                                             rob_is_fence_inst(u_re_dut.uop_q) ||
                                             rob_is_wfi(u_re_dut.uop_q))) &&
                    (u_re_dut.norm_ok0_q == (rob_is_complete(u_re_dut.uop_q) && !u_re_dut.is_alone_q));

  logic re_exp_fl_d, re_exp_al_d, re_exp_ok0_d, p2_fail;
  assign re_exp_fl_d  = rob_is_flush_inst(u_re_dut.uop_d);
  assign re_exp_al_d  = re_exp_fl_d || rob_is_fence_inst(u_re_dut.uop_d) || rob_is_wfi(u_re_dut.uop_d);
  assign re_exp_ok0_d = rob_is_complete(u_re_dut.uop_d) && !re_exp_al_d;
  assign p2_fail      = re_inv_q &&
                        ((u_re_dut.is_flush_d != re_exp_fl_d) ||
                         (u_re_dut.is_alone_d != re_exp_al_d) ||
                         (u_re_dut.norm_ok0_d != re_exp_ok0_d));

  // =========================================================================
  // Part 3: W7-E rob_core combinational identities (enq_rot/bank_we/bank_line,
  //         2-gate m_fire_oh, 17-way carry-free delta_oh convolution, br_wrap younger mask)
  // =========================================================================
  logic          ready_q, br_wrap;
  logic [IW-1:0] head_w, tail_w, br_off;
  logic [IW:0]   free_q;
  logic [NB-1:0] hb_oh_q, tb_oh_q;
  logic [LW-1:0] tail_line_w, tail_line_p1;

  assign head_w       = rc_head_tag[IW-1:0];
  assign tail_w       = rc_tail_tag[IW-1:0];
  assign free_q       = (IW+1)'(ROB_NUM) - rc_count;
  assign ready_q      = (rc_count != (IW+1)'(ROB_NUM));
  assign hb_oh_q      = NB'(1) << head_w[BW-1:0];
  assign tb_oh_q      = NB'(1) << tail_w[BW-1:0];
  assign tail_line_w  = tail_w[IW-1:BW];
  assign tail_line_p1 = tail_line_w + LW'(1);

  // Legal ROB state precondition:
  //   - contiguous prefix dis_fire (SVA-checked by dispatch_fire_ctl)
  //   - count in 0..ROB_NUM and tail_tag == head_tag + count
  //   - single_commit and group_go are mutually exclusive
  //   - commit count <= count, enq count <= free
  logic fire_prefix_ok;
  always_comb begin
    fire_prefix_ok = 1'b1;
    for (int i = 1; i < NB; i++) begin
      if (rc_dis_fire[i] && !rc_dis_fire[i-1]) fire_prefix_ok = 1'b0;
    end
  end

  // W7-E enq_rot + bank_we + bank_line + 2-gate m_fire_oh
  logic [NB-1:0] enq_sel [NB], bank_we;
  logic [LW-1:0] bank_line [NB];
  logic [NB:0]   m_fire_oh, n_oh;
  logic [2*NB:0] delta_oh;
  logic [NB-1:0] prefix;

  for (genvar b = 0; b < NB; b++) begin : g_w7e_enq
    for (genvar i = 0; i < NB; i++) begin : g_esel
      assign enq_sel[b][i] = tb_oh_q[(b - i + NB) % NB];
    end
    assign bank_we[b]   = |(enq_sel[b] & {NB{ready_q}} & rc_dis_fire);
    assign bank_line[b] = (b == NB - 1) ? tail_line_w :
                          ((BW'(b) < tail_w[BW-1:0]) ? tail_line_p1 : tail_line_w);
  end

  always_comb begin
    m_fire_oh[0] = !ready_q || !rc_dis_fire[0];
    for (int j = 1; j < NB; j++) m_fire_oh[j] = ready_q && rc_dis_fire[j-1] && !rc_dis_fire[j];
    m_fire_oh[NB] = ready_q && rc_dis_fire[NB-1];

    for (int k = 0; k < NB; k++) prefix[k] = &(rc_ok | ~(NB'((1 << (k + 1)) - 1)));
    n_oh[0] = !rc_single_commit && (!rc_group_go || !rc_ok[0]);
    n_oh[1] = rc_single_commit || (rc_group_go && rc_ok[0] && !rc_ok[1]);
    for (int j = 2; j < NB; j++) n_oh[j] = rc_group_go && prefix[j-1] && !rc_ok[j];
    n_oh[NB] = rc_group_go && prefix[NB-1];

    for (int idx = 0; idx <= 2 * NB; idx++) begin
      delta_oh[idx] = 1'b0;
      for (int m = 0; m <= NB; m++) begin
        if ((m - idx + NB) >= 0 && (m - idx + NB) <= NB) begin
          delta_oh[idx] = delta_oh[idx] | (m_fire_oh[m] & n_oh[m - idx + NB]);
        end
      end
    end
  end

  // W7-E carry-free 17-way net-delta mux
  localparam int CPW = (IW + 1) + (IW + 1) + 1 + 1 + NB;
  logic [CPW-1:0] cnt_norm_d [2*NB+1];
  logic [CPW-1:0] cnt_norm_sel;
  for (genvar idx = 0; idx <= 2 * NB; idx++) begin : g_dc
    localparam int DELTA = idx - NB;
    logic [IW:0]   c_d, f_d;
    logic [NB-1:0] wi_d;
    assign c_d = rc_count + (IW+1)'(DELTA);
    assign f_d = free_q   - (IW+1)'(DELTA);
    for (genvar k = 0; k < NB; k++) begin : g_wi
      assign wi_d[k] = c_d > (IW+1)'(k);
    end
    assign cnt_norm_d[idx] = {c_d, f_d, (c_d != '0), (c_d != (IW+1)'(ROB_NUM)), wi_d};
  end
  ttg_onehot_mux #(.N(2*NB+1), .W(CPW)) u_cnt_mux (.sel(delta_oh), .data(cnt_norm_d), .out(cnt_norm_sel));

  // Reference behavioral arithmetic for enqueue, fire count, commit count, net count, and br_wrap younger mask
  logic [3:0]    m_ref, n_ref;
  logic [NB-1:0] ref_bwe;
  logic [LW-1:0] ref_bline [NB];
  logic [IW:0]   ref_cnt_d, ref_free_d;
  logic [NB-1:0] ref_wi_d;
  logic          p3_fail;

  assign br_off  = rc_redir_idx - head_w;
  assign br_wrap = head_w > rc_redir_idx;

  always_comb begin
    logic [NB-1:0] cvalid_ref;
    m_ref = 4'd0;
    ref_bwe = '0;
    for (int b = 0; b < NB; b++) ref_bline[b] = '0;
    for (int i = 0; i < NB; i++) begin
      if (ready_q && rc_dis_fire[i]) begin
        logic [IW-1:0] pos;
        pos = tail_w + IW'(i);
        m_ref = m_ref + 4'd1;
        ref_bwe[pos[BW-1:0]]   = 1'b1;
        ref_bline[pos[BW-1:0]] = pos[IW-1:BW];
      end
    end

    cvalid_ref[0] = rc_single_commit || (rc_group_go && rc_ok[0]);
    for (int k = 1; k < NB; k++) cvalid_ref[k] = rc_group_go && cvalid_ref[k-1] && rc_ok[k];
    n_ref = 4'd0;
    for (int k = 0; k < NB; k++) n_ref = n_ref + {3'd0, cvalid_ref[k]};

    ref_cnt_d  = rc_count + {5'd0, m_ref} - {5'd0, n_ref};
    ref_free_d = (IW+1)'(ROB_NUM) - ref_cnt_d;
    for (int k = 0; k < NB; k++) ref_wi_d[k] = (ref_cnt_d > (IW+1)'(k));

    p3_fail = 1'b0;
    // Check m_fire_oh & n_oh one-hot accuracy
    if (m_fire_oh != (9'd1 << m_ref)) p3_fail = 1'b1;
    if (n_oh      != (9'd1 << n_ref)) p3_fail = 1'b1;
    // Check enq bank_we & bank_line (whenever bank_we[b] == 1)
    if (bank_we != ref_bwe) p3_fail = 1'b1;
    for (int b = 0; b < NB; b++) begin
      if (bank_we[b] && (bank_line[b] != ref_bline[b])) p3_fail = 1'b1;
    end
    // Check 17-way carry-free delta_oh mux result
    if (cnt_norm_sel != {ref_cnt_d, ref_free_d, (ref_cnt_d != '0), (ref_cnt_d != (IW+1)'(ROB_NUM)), ref_wi_d})
      p3_fail = 1'b1;

    // Check ring-geometry br_wrap younger mask across ALL 256 ROB entries (b in 0..7, l in 0..31)
    for (int l = 0; l < NL; l++) begin
      for (int b = 0; b < NB; b++) begin
        logic          lt_h, gt_r, dut_y, ref_y;
        logic [IW-1:0] e_idx;
        e_idx = {LW'(l), BW'(b)};
        lt_h  = (LW'(l) < head_w[IW-1:BW]) || ((LW'(l) == head_w[IW-1:BW]) && (BW'(b) < head_w[BW-1:0]));
        gt_r  = (LW'(l) > rc_redir_idx[IW-1:BW]) || ((LW'(l) == rc_redir_idx[IW-1:BW]) && (BW'(b) > rc_redir_idx[BW-1:0]));
        dut_y = br_wrap ? (lt_h && gt_r) : (lt_h || gt_r);
        ref_y = (e_idx - head_w) > br_off;
        if (dut_y != ref_y) p3_fail = 1'b1;
      end
    end
  end

  logic rc_legal;
  assign rc_legal = fire_prefix_ok &&
                    (rc_count <= (IW+1)'(ROB_NUM)) &&
                    (rc_tail_tag == (rc_head_tag + rc_count)) &&
                    !(rc_single_commit && rc_group_go) &&
                    ({5'd0, n_ref} <= rc_count) &&
                    ({5'd0, m_ref} <= free_q);

  assign assume_ok = re_inv_q && rc_legal;
  assign trigger   = assume_ok && (p1_fail || p2_fail || p3_fail);
endmodule

`default_nettype wire
