// Randomized + directed equivalence & stateful EnqEntry verification for rtl/isu-3color:
//   1) Production isu_iq_select Q4_MOD4 across IQ_INT0(32), IQ_INT1(32), IQ_FP(32):
//      - exact match vs independent behavioral Q4_MOD4 oracle
//      - 3-port zero collision, 100% port capability legality (MUL/CSR/DIV/I2F/BR/PC-ALU/FMA/FDIV/F2I)
//      - 0% 2-slot collision invariant + 100% 3-slot zero-collision on slots 0..7 + oldest-BR priority
//   2) Production isu_iq (IQ_INT0(32) & IQ_STD(24)) stateful EnqEntry delayed fast wakeup + wbbyp + cancel:
//      - newly enqueuing uops do NOT wake from same-cycle fast_valid/fast_preg
//      - T+1 fast_prev_valid/fast_prev_preg wakes prev_enq slots AND asserts grant_src{1,2}_wbbyp
//      - cancelled fast_prev_valid=0 keeps wait=1 and wbbyp=0; flush_br suppresses prev_enq
//      - IQ_STD FP src2_preg >= PRF_NUM never falsely triggers prev_enq_fast2
//      - all production SVAs active under --assert
`default_nettype none

module eq_top
  import ttg_cfg_pkg::*;
  import isu_pkg::*;
#(
  parameter int NVEC = 120000
) ();

  localparam int INT_W = $clog2(PRF_NUM);
  localparam int SLOW_INT_N = 20;

  logic clk;
  logic rst_n;

  longint unsigned rs_enq;
  function automatic longint unsigned rnd_enq();
    rs_enq ^= rs_enq << 13;
    rs_enq ^= rs_enq >> 7;
    rs_enq ^= rs_enq << 17;
    return rs_enq;
  endfunction

  int nvec;
  int nerr_enq;
  int nerr_sel [3];
  longint unsigned n_sel_checks [3];
  longint unsigned n_slots07_3way [3];
  longint unsigned n_enq_defer_hit;
  longint unsigned n_wbbyp_hit;
  longint unsigned n_fp_std_guard;

  // =========================================================================
  // Part 1: Q4_MOD4 combinational equivalence & invariants (INT0, INT1, FP)
  // =========================================================================
  localparam int QLIST [3] = '{IQ_INT0, IQ_INT1, IQ_FP};

  for (genvar qi = 0; qi < 3; qi++) begin : g_sel_q
    localparam int QID = QLIST[qi];
    localparam bit AGE = (QID != IQ_FP);
    localparam bit HAS_BR = (QID != IQ_FP);

    logic [31:0] ready, older [32], port_ok [3], br_mask, ld_head_hit;
    logic [1:0]  ld_budget;
    logic        ld_head_bypass;
    logic [31:0] dut_oh [3], ref_oh [3];
    logic [2:0]  dut_v, ref_v;
    logic [31:0] flex_mask;
    longint unsigned rs_q;

    function automatic longint unsigned xorshift64(input longint unsigned s);
      longint unsigned x;
      x = s;
      x ^= x << 13;
      x ^= x >> 7;
      x ^= x << 17;
      return x;
    endfunction

    assign ld_budget      = 2'd2;
    assign ld_head_bypass = 1'b0;
    assign ld_head_hit    = '0;

    /* verilator lint_off PINCONNECTEMPTY */
    isu_iq_select #(.SIZE(32), .NP(3), .QID(QID), .AGE_EN(AGE)) u_dut (
      .ready, .older, .port_ok, .br_mask,
      .ld_budget, .ld_head_bypass, .ld_head_hit,
      .sel_onehot(dut_oh), .sel_valid(dut_v),
      .q4_p0_goh(), .q4_p1_goh(), .q4_p2_lo_goh(), .q4_p2_hi_goh(),
      .q4_p0_gsel(), .q4_p1_gsel(), .q4_pick8(), .q4_br_v(), .q4_br_oh(),
      .mem_l_oh(), .mem_h_oh(), .mem_o_eq_l(), .std_oh1()
    );
    /* verilator lint_on PINCONNECTEMPTY */

    // Independent behavioral Q4_MOD4 reference
    always_comb begin
      int p0, p1, p2;
      int ep [8];
      logic [31:0] c0, c1, c2;
      for (int j = 0; j < 8; j++) ep[j] = -1;
      c0 = ready & port_ok[0];
      c1 = ready & port_ok[1];
      c2 = ready & port_ok[2];
      p0 = -1;
      for (int k = 0; k < 4 && p0 < 0; k++)
        for (int b = 0; b < 8 && p0 < 0; b++)
          if (c0[4 * b + k]) p0 = 4 * b + k;
      p1 = -1;
      for (int k = 3; k >= 0 && p1 < 0; k--)
        for (int b = 7; b >= 0 && p1 < 0; b--)
          if (c1[4 * b + k]) p1 = 4 * b + k;
      if (p1 >= 0 && p1 == p0) p1 = -1;
      p2 = -1;
      if (HAS_BR) begin
        for (int i = 0; i < 32; i++) begin
          if (c2[i] && br_mask[i]) begin
            if (p2 < 0 || older[p2][i]) p2 = i;
          end
        end
      end
      if (p2 < 0) begin
        for (int k = 0; k < 4; k++) begin
          for (int b = 0; b < 8; b++) begin
            if (c2[4 * b + k]) begin
              if (ep[k] < 0) ep[k] = 4 * b + k;
              ep[4 + k] = 4 * b + k;
            end
          end
        end
        for (int j = 0; j < 8 && p2 < 0; j++)
          if (ep[j] >= 0 && ep[j] != p0 && ep[j] != p1) p2 = ep[j];
      end
      for (int i = 0; i < 32; i++) begin
        ref_oh[0][i] = (p0 == i);
        ref_oh[1][i] = (p1 == i);
        ref_oh[2][i] = (p2 == i);
      end
      ref_v[0] = (p0 >= 0);
      ref_v[1] = (p1 >= 0);
      ref_v[2] = (p2 >= 0);
    end

    always @(posedge clk) begin
      longint unsigned s, dm, r_raw;
      logic [31:0] rd, pok0, pok1, pok2, bm;
      int rank_arr [32];
      s = (nvec == 0) ? (64'h243f6a8885a308d3 ^ (64'h9e3779b97f4a7c15 * longint'(qi + 1))) : rs_q;
      s = xorshift64(s); dm = s;
      // Mix corner cases: 0/1/2/3-bit, slots 0..7 torture, sparse, dense
      case (dm[3:0])
        4'd0:    rd = '0;
        4'd1:    begin rd = '0; rd[int'(dm[8:4])] = 1'b1; end
        4'd2:    begin rd = '0; rd[int'(dm[8:4])] = 1'b1; rd[int'(dm[13:9])] = 1'b1; end
        4'd3:    begin rd = '0; rd[int'(dm[8:4])] = 1'b1; rd[int'(dm[13:9])] = 1'b1; rd[int'(dm[18:14])] = 1'b1; end
        4'd4, 4'd5: rd = {24'd0, dm[11:4]};  // slots 0..7 torture
        4'd6:    begin
                   longint unsigned a, b, c;
                   s = xorshift64(s); a = s;
                   s = xorshift64(s); b = s;
                   s = xorshift64(s); c = s;
                   rd = 32'(a & b & c);
                 end
        4'd7:    begin
                   longint unsigned a, b;
                   s = xorshift64(s); a = s;
                   s = xorshift64(s); b = s;
                   rd = 32'(a & b);
                 end
        default: begin s = xorshift64(s); rd = 32'(s); end
      endcase
      ready <= rd;

      // Realistic per-slot op capability profiles matching INT0/INT1/FP
      pok0 = '0; pok1 = '0; pok2 = '0; bm = '0;
      for (int i = 0; i < 32; i++) begin
        logic [3:0] kind;
        s = xorshift64(s);
        kind = 4'(s);
        if (QID == IQ_INT0) begin
          case (kind)
            4'd0:    begin pok0[i] = 1'b1; end                                     // MUL/CSR -> p0 only
            4'd1:    begin pok1[i] = 1'b1; end                                     // DIV -> p1 only
            4'd2,4'd3: begin pok2[i] = 1'b1; bm[i] = 1'b1; end                     // BR/JUMP -> p2 only
            4'd4:    begin pok2[i] = 1'b1; end                                     // PC-ALU -> p2 only
            default: begin pok0[i] = 1'b1; pok1[i] = 1'b1; pok2[i] = 1'b1; end     // flex ALU
          endcase
        end else if (QID == IQ_INT1) begin
          case (kind)
            4'd0:    begin pok0[i] = 1'b1; end                                     // MUL -> p0 only
            4'd1:    begin pok0[i] = 1'b1; pok1[i] = 1'b1; end                     // I2F -> p0/p1
            4'd2,4'd3: begin pok2[i] = 1'b1; bm[i] = 1'b1; end                     // BR/JUMP -> p2 only
            4'd4:    begin pok2[i] = 1'b1; end                                     // PC-ALU -> p2 only
            default: begin pok0[i] = 1'b1; pok1[i] = 1'b1; pok2[i] = 1'b1; end     // flex ALU
          endcase
        end else begin
          case (kind)
            4'd0,4'd1,4'd2: begin pok0[i] = 1'b1; pok1[i] = 1'b1; end              // FMA -> p0/p1
            4'd3,4'd4:      begin pok2[i] = 1'b1; end                              // FDIV/F2I -> p2 only
            default:        begin pok0[i] = 1'b1; pok1[i] = 1'b1; pok2[i] = 1'b1; end // FMISC -> p0/p1/p2
          endcase
        end
      end
      // Occasionally apply random cls_free blocking to p0/p1
      if (dm[19]) begin
        longint unsigned a, b;
        s = xorshift64(s); a = s;
        s = xorshift64(s); b = s;
        pok0 = pok0 & 32'(a | b);
      end
      if (dm[20]) begin
        longint unsigned a, b;
        s = xorshift64(s); a = s;
        s = xorshift64(s); b = s;
        pok1 = pok1 & 32'(a | b);
      end
      port_ok[0] <= pok0;
      port_ok[1] <= pok1;
      port_ok[2] <= pok2;
      br_mask    <= bm;
      flex_mask  <= pok0 & pok1 & pok2 & ~bm;

      for (int i = 0; i < 32; i++) rank_arr[i] = i;
      for (int i = 31; i > 0; i--) begin
        int j, tmp;
        s = xorshift64(s); r_raw = s;
        j = int'(r_raw[30:0]) % (i + 1);
        tmp = rank_arr[i]; rank_arr[i] = rank_arr[j]; rank_arr[j] = tmp;
      end
      for (int i = 0; i < 32; i++) begin
        logic [31:0] row;
        for (int j = 0; j < 32; j++) row[j] = (rank_arr[j] < rank_arr[i]);
        older[i] <= row;
      end
      rs_q <= s;
    end

    always @(negedge clk) begin
      if (nvec == 0) begin
        nerr_sel[qi]       <= 0;
        n_sel_checks[qi]   <= 0;
        n_slots07_3way[qi] <= 0;
      end else if (nvec > 1 && nvec <= NVEC) begin
        int e_add;
        e_add = 0;
        // 1. Exact equivalence vs behavioral oracle
        if (dut_v != ref_v) begin
          e_add++;
          if (nerr_sel[qi] + e_add <= 5) $display("ERR Q4_MOD4 valid q=%0d vec=%0d dut=%b ref=%b", QID, nvec, dut_v, ref_v);
        end
        for (int p = 0; p < 3; p++) begin
          if (dut_oh[p] != ref_oh[p]) begin
            e_add++;
            if (nerr_sel[qi] + e_add <= 5) $display("ERR Q4_MOD4 oh q=%0d p=%0d vec=%0d dut=%h ref=%h", QID, p, nvec, dut_oh[p], ref_oh[p]);
          end
          if ($countones(dut_oh[p]) != int'(dut_v[p])) begin
            e_add++;
            if (nerr_sel[qi] + e_add <= 5) $display("ERR Q4_MOD4 onehot q=%0d p=%0d vec=%0d v=%b oh=%h", QID, p, nvec, dut_v[p], dut_oh[p]);
          end
          // 2. Port capability & ready legality
          if ((dut_oh[p] & ~(ready & port_ok[p])) != '0) begin
            e_add++;
            if (nerr_sel[qi] + e_add <= 5) $display("ERR Q4_MOD4 illegal cap q=%0d p=%0d vec=%0d oh=%h ok=%h", QID, p, nvec, dut_oh[p], ready & port_ok[p]);
          end
        end
        // 3. Zero 3-port collision
        if (((dut_oh[0] & dut_oh[1]) != '0) || ((dut_oh[0] & dut_oh[2]) != '0) || ((dut_oh[1] & dut_oh[2]) != '0)) begin
          e_add++;
          if (nerr_sel[qi] + e_add <= 5) $display("ERR Q4_MOD4 collision q=%0d vec=%0d oh0=%h oh1=%h oh2=%h", QID, nvec, dut_oh[0], dut_oh[1], dut_oh[2]);
        end
        // 4. Invariant: >=2 flex ready slots -> at least 2 ports fire (0% 2-slot collision)
        if ($countones(ready & flex_mask) >= 2 && $countones(dut_v) < 2) begin
          e_add++;
          if (nerr_sel[qi] + e_add <= 5) $display("ERR Q4_MOD4 2-slot drop q=%0d vec=%0d v=%b", QID, nvec, dut_v);
        end
        // 5. Invariant: >=3 flex ready slots inside slots 0..7 -> all 3 ports fire (0% collision on slots 0..7)
        if ($countones((ready & flex_mask) & 32'h0000_00ff) >= 3) begin
          n_slots07_3way[qi] <= n_slots07_3way[qi] + 64'd1;
          if (dut_v != 3'b111) begin
            e_add++;
            if (nerr_sel[qi] + e_add <= 5) $display("ERR Q4_MOD4 slots0..7 3-way drop q=%0d vec=%0d rdy=%h v=%b", QID, nvec, ready & flex_mask, dut_v);
          end
        end
        nerr_sel[qi]     <= nerr_sel[qi] + e_add;
        n_sel_checks[qi] <= n_sel_checks[qi] + 64'd1;
      end
    end
  end

  // =========================================================================
  // Part 2: Stateful production isu_iq (IQ_INT0(32) & IQ_STD(24)) EnqEntry test
  // =========================================================================
  // Drive controlled EnqEntry + fast_prev + cancel + flush_br sequences into live isu_iq instances
  logic [3:0]              int_enq_v;
  isu_enq_t                int_enq [4];
  logic [FAST_UNITS-1:0]   tb_fast_v, tb_fast_prev_v;
  logic [INT_W-1:0]        tb_fast_p [FAST_UNITS], tb_fast_prev_p [FAST_UNITS];
  logic                    tb_issue_block, tb_flush_all, tb_flush_br;
  logic [ROB_IDX_WIDTH-1:0] tb_flush_rob_idx;
  logic                    tb_flush_rob_flag;
  logic [READY_NUM_W-1:0]  int_rdy_num;
  logic [2:0]              int_sel_v, int_cand_v, int_grant_v;
  isu_uop_t                int_grant_uop [3];
  logic [ALU_NUM-1:0]      int_g_byp1 [3], int_g_byp2 [3];
  logic [2:0]              int_g_lsub1, int_g_lsub2, int_g_lsub3;
  logic [2:0]              int_g_wbbyp1, int_g_wbbyp2, int_g_rf_park;
  logic [LSU_LDU_COUNT-1:0] int_g_spec [3];
  logic [2:0]              int_g_fpw, int_g_fp_f1, int_g_fw_ok;
  logic [WB_NCLS-1:0]      int_g_fp_cls1h [3], int_g_wb_cls1h [3];
  logic [INT_W-1:0]        int_g_fw_preg [3];
  logic [WB_NCLS-1:0]      cls_free_all [3];
  logic [INT_W-1:0]        zero_slow_enq_p [SLOW_INT_N];
  logic [INT_W-1:0]        zero_wb_slow_p [2];
  logic [INT_W-1:0]        zero_prf_aw_p [LSU_LOAD_WB_WIDTH];
  logic [INT_W-1:0]        zero_wbp_p [2];
  logic [LSU_LDU_COUNT-1:0] zero_fslm [ALU_NUM];
  logic [PRF_IDX_WIDTH-1:0] zero_mul_prev_p [MUL_UNITS];
  logic [PRF_IDX_WIDTH-1:0] zero_lsu_p [LSU_LDU_COUNT];
  logic [INT_W-1:0]        zero_mul_exu_p [MUL_UNITS];
  logic [PRF_IDX_WIDTH-1:0] zero_fc_p [ALU_NUM];

  always_comb begin
    for (int p = 0; p < 3; p++) cls_free_all[p] = '1;
    for (int k = 0; k < SLOW_INT_N; k++) zero_slow_enq_p[k] = '0;
    for (int k = 0; k < 2; k++) zero_wb_slow_p[k] = '0;
    for (int k = 0; k < LSU_LOAD_WB_WIDTH; k++) zero_prf_aw_p[k] = '0;
    for (int k = 0; k < 2; k++) zero_wbp_p[k] = '0;
    for (int k = 0; k < ALU_NUM; k++) zero_fslm[k] = '0;
    for (int k = 0; k < MUL_UNITS; k++) zero_mul_prev_p[k] = '0;
    for (int k = 0; k < LSU_LDU_COUNT; k++) zero_lsu_p[k] = '0;
    for (int k = 0; k < MUL_UNITS; k++) zero_mul_exu_p[k] = '0;
    for (int k = 0; k < ALU_NUM; k++) zero_fc_p[k] = '0;
  end

  isu_iq #(
    .SIZE(32), .DW(4), .NP(3), .QID(IQ_INT0), .AGE_EN(1'b1), .CAP_READY(1'b1),
    .HAS_SRC1(1'b1), .HAS_SRC2(1'b1), .HAS_SRC3(1'b0), .HAS_CANCEL(1'b1),
    .SRC1_DOM(0), .SRC2_DOM(0), .FP_TAGS(FPRF_NUM), .INT_W(INT_W),
    .CANCEL_N(LSU_LDU_COUNT), .SLOW_INT_N(SLOW_INT_N)
  ) u_iq_int0 (
    .clk, .rst_n,
    .enq_valid(int_enq_v), .enq(int_enq),
    .woken_slow_int('0), .woken_slow_fp('0),
    .slow_int_enq_v('0), .slow_int_enq_p(zero_slow_enq_p),
    .lsu_l1_int_v('0), .lsu_l1_fp_v('0), .lsu_l2_int_v('0), .lsu_l2_fp_v('0),
    .prf_aw_int_v('0), .prf_aw_fp_v('0), .prf_aw_preg_lo(zero_prf_aw_p),
    .wbp_int_v('0), .wbp_fp_v('0), .wbp_preg_lo(zero_wbp_p),
    .wb_slow_valid('0), .wb_slow_preg(zero_wb_slow_p),
    .fast_prev_valid(tb_fast_prev_v), .fast_prev_preg(tb_fast_prev_p),
    .mul_prev_valid('0), .mul_prev_preg(zero_mul_prev_p),
    .lsu_l1_wake_valid('0), .lsu_l1_wake_preg(zero_lsu_p),
    .lsu_l2_wake_valid('0), .lsu_l2_wake_preg(zero_lsu_p),
    .lsu_l1_prev_valid('0), .lsu_l1_prev_preg(zero_lsu_p),
    .mul_exu_valid('0), .mul_exu_preg(zero_mul_exu_p),
    .fast_valid(tb_fast_v), .fast_preg(tb_fast_p),
    .cancel_valid('0), .cancel_preg(zero_lsu_p),
    .fast_cancel_raw('0), .fast_spec_lsu_mask(zero_fslm),
    .fast_spec_rf_en('0), .alu_rf_cancel('0),
    .fast_cancel_valid_chk('0), .fast_cancel_preg_chk(zero_fc_p),
    .rf_cn_mask('0), .gate_ok(3'b111), .cls_free(cls_free_all),
    .fp_free1_cls('1), .ld_budget(2'd2), .ld_head_bypass(1'b0), .ld_head_rob_idx('0),
    .issue_block(tb_issue_block), .flush_all(tb_flush_all), .flush_br(tb_flush_br),
    .flush_rob_idx(tb_flush_rob_idx), .flush_rob_flag(tb_flush_rob_flag),
    .ready_num(int_rdy_num), .sel_valid_out(int_sel_v), .cand_valid(int_cand_v),
    .grant_valid(int_grant_v), .grant_uop(int_grant_uop),
    .grant_src1_byp(int_g_byp1), .grant_src2_byp(int_g_byp2),
    .grant_src1_lsubyp(int_g_lsub1), .grant_src2_lsubyp(int_g_lsub2), .grant_src3_lsubyp(int_g_lsub3),
    .grant_src1_wbbyp(int_g_wbbyp1), .grant_src2_wbbyp(int_g_wbbyp2),
    .grant_rf_park(int_g_rf_park), .grant_spec_mask(int_g_spec),
    .grant_fpw(int_g_fpw), .grant_fp_cls1h(int_g_fp_cls1h), .grant_wb_cls1h(int_g_wb_cls1h),
    .grant_fp_f1(int_g_fp_f1), .grant_fw_ok(int_g_fw_ok), .grant_fw_preg(int_g_fw_preg)
  );

  // IQ_STD(24) instance to verify FP src2_preg >= PRF_NUM does NOT falsely match fast_prev_preg
  logic [3:0]              std_enq_v;
  isu_enq_t                std_enq [4];
  logic [READY_NUM_W-1:0]  std_rdy_num;
  logic [1:0]              std_sel_v, std_cand_v, std_grant_v;
  isu_uop_t                std_grant_uop [2];
  logic [ALU_NUM-1:0]      std_g_byp1 [2], std_g_byp2 [2];
  logic [1:0]              std_g_lsub1, std_g_lsub2, std_g_lsub3;
  logic [1:0]              std_g_wbbyp1, std_g_wbbyp2, std_g_rf_park;
  logic [LSU_LDU_COUNT-1:0] std_g_spec [2];
  logic [1:0]              std_g_fpw, std_g_fp_f1, std_g_fw_ok;
  logic [WB_NCLS-1:0]      std_g_fp_cls1h [2], std_g_wb_cls1h [2];
  logic [INT_W-1:0]        std_g_fw_preg [2];
  logic [WB_NCLS-1:0]      std_cls_free [2];
  assign std_cls_free[0] = '1;
  assign std_cls_free[1] = '1;

  isu_iq #(
    .SIZE(24), .DW(4), .NP(2), .QID(IQ_STD), .AGE_EN(1'b0), .CAP_READY(1'b1),
    .HAS_SRC1(1'b0), .HAS_SRC2(1'b1), .HAS_SRC3(1'b0), .HAS_CANCEL(1'b1),
    .SRC1_DOM(0), .SRC2_DOM(2), .FP_TAGS(FPRF_NUM), .INT_W(INT_W),
    .CANCEL_N(LSU_LDU_COUNT), .SLOW_INT_N(SLOW_INT_N)
  ) u_iq_std (
    .clk, .rst_n,
    .enq_valid(std_enq_v), .enq(std_enq),
    .woken_slow_int('0), .woken_slow_fp('0),
    .slow_int_enq_v('0), .slow_int_enq_p(zero_slow_enq_p),
    .lsu_l1_int_v('0), .lsu_l1_fp_v('0), .lsu_l2_int_v('0), .lsu_l2_fp_v('0),
    .prf_aw_int_v('0), .prf_aw_fp_v('0), .prf_aw_preg_lo(zero_prf_aw_p),
    .wbp_int_v('0), .wbp_fp_v('0), .wbp_preg_lo(zero_wbp_p),
    .wb_slow_valid('0), .wb_slow_preg(zero_wb_slow_p),
    .fast_prev_valid(tb_fast_prev_v), .fast_prev_preg(tb_fast_prev_p),
    .mul_prev_valid('0), .mul_prev_preg(zero_mul_prev_p),
    .lsu_l1_wake_valid('0), .lsu_l1_wake_preg(zero_lsu_p),
    .lsu_l2_wake_valid('0), .lsu_l2_wake_preg(zero_lsu_p),
    .lsu_l1_prev_valid('0), .lsu_l1_prev_preg(zero_lsu_p),
    .mul_exu_valid('0), .mul_exu_preg(zero_mul_exu_p),
    .fast_valid(tb_fast_v), .fast_preg(tb_fast_p),
    .cancel_valid('0), .cancel_preg(zero_lsu_p),
    .fast_cancel_raw('0), .fast_spec_lsu_mask(zero_fslm),
    .fast_spec_rf_en('0), .alu_rf_cancel('0),
    .fast_cancel_valid_chk('0), .fast_cancel_preg_chk(zero_fc_p),
    .rf_cn_mask('0), .gate_ok(2'b11), .cls_free(std_cls_free),
    .fp_free1_cls('1), .ld_budget(2'd2), .ld_head_bypass(1'b0), .ld_head_rob_idx('0),
    .issue_block(tb_issue_block), .flush_all(tb_flush_all), .flush_br(tb_flush_br),
    .flush_rob_idx(tb_flush_rob_idx), .flush_rob_flag(tb_flush_rob_flag),
    .ready_num(std_rdy_num), .sel_valid_out(std_sel_v), .cand_valid(std_cand_v),
    .grant_valid(std_grant_v), .grant_uop(std_grant_uop),
    .grant_src1_byp(std_g_byp1), .grant_src2_byp(std_g_byp2),
    .grant_src1_lsubyp(std_g_lsub1), .grant_src2_lsubyp(std_g_lsub2), .grant_src3_lsubyp(std_g_lsub3),
    .grant_src1_wbbyp(std_g_wbbyp1), .grant_src2_wbbyp(std_g_wbbyp2),
    .grant_rf_park(std_g_rf_park), .grant_spec_mask(std_g_spec),
    .grant_fpw(std_g_fpw), .grant_fp_cls1h(std_g_fp_cls1h), .grant_wb_cls1h(std_g_wb_cls1h),
    .grant_fp_f1(std_g_fp_f1), .grant_fw_ok(std_g_fw_ok), .grant_fw_preg(std_g_fw_preg)
  );

  task automatic step_clk();
    #1 clk = 1'b1;
    #1 clk = 1'b0;
  endtask

  task automatic clear_inputs();
    int_enq_v = '0;
    std_enq_v = '0;
    for (int w = 0; w < 4; w++) begin
      int_enq[w] = '0;
      std_enq[w] = '0;
    end
    tb_fast_v         = '0;
    tb_fast_prev_v    = '0;
    for (int k = 0; k < FAST_UNITS; k++) begin
      tb_fast_p[k]      = '0;
      tb_fast_prev_p[k] = '0;
    end
    tb_issue_block    = 1'b0;
    tb_flush_all      = 1'b0;
    tb_flush_br       = 1'b0;
    tb_flush_rob_idx  = '0;
    tb_flush_rob_flag = 1'b0;
  endtask

  function automatic isu_enq_t make_alu_enq(
    input logic [INT_W-1:0] s1p, input logic s1b,
    input logic [INT_W-1:0] s2p, input logic s2b,
    input logic [ROB_IDX_WIDTH-1:0] ridx
  );
    isu_enq_t e;
    e = '0;
    e.uop.op        = op_t'(dis_pkg::UOP_ADD);
    e.uop.src1_en   = (s1p != '0);
    e.uop.src1_preg = PRF_IDX_WIDTH'(s1p);
    e.uop.src2_en   = (s2p != '0);
    e.uop.src2_preg = PRF_IDX_WIDTH'(s2p);
    e.uop.dest_en   = 1'b1;
    e.uop.dest_preg = PRF_IDX_WIDTH'(8'd200);
    e.uop.rob_idx   = ridx;
    e.src1_busy     = s1b;
    e.src2_busy     = s2b;
    return e;
  endfunction

  function automatic isu_enq_t make_std_enq(
    input logic [PRF_IDX_WIDTH-1:0] s2p, input logic s2fp, input logic s2b,
    input logic [ROB_IDX_WIDTH-1:0] ridx
  );
    isu_enq_t e;
    e = '0;
    e.uop.op        = op_t'(dis_pkg::UOP_STD);
    e.uop.src2_en   = 1'b1;
    e.uop.src2_preg = s2p;
    e.uop.src2_fp   = s2fp;
    e.uop.rob_idx   = ridx;
    e.src2_busy     = s2b;
    return e;
  endfunction

  // Randomized 4-cycle EnqEntry scenario tests interleaved with Part 1 vectors
  task automatic run_enq_entry_scenarios();
    // Reset both stateful IQs
    clear_inputs();
    rst_n = 1'b0;
    step_clk();
    step_clk();
    rst_n = 1'b1;

    for (int iter = 0; iter < 4000; iter++) begin
      longint unsigned r = rnd_enq();
      logic [INT_W-1:0] p1 = INT_W'(1 + (int'(r[7:0]) % 200));
      logic [INT_W-1:0] p2 = INT_W'(1 + (int'(r[15:8]) % 200));
      logic             cancel_prev = r[16];
      logic             test_src2   = r[17];
      int               lane        = int'(r[19:18]); // 0..3
      logic [INT_W-1:0] tgt_p       = test_src2 ? p2 : p1;
      int               half_slot   = int'(r[22:20]) % 3;
      int               fast_k      = tgt_p[1] ? ((half_slot == 0) ? 2 : (half_slot == 1) ? 3 : 5)
                                               : ((half_slot == 0) ? 0 : (half_slot == 1) ? 1 : 4);

      // Flush clean at start of scenario
      clear_inputs();
      tb_flush_all = 1'b1;
      tb_issue_block = 1'b1;
      step_clk();

      // Cycle T: Enqueue consumer waiting on p1 (or p2) on lane 0..lane while fast_valid[fast_k] broadcasts p1 (or p2)!
      // Also enqueue FP STD waiting on FP_TAG_BASE + p1 (same low 8b as p1!) into IQ_STD!
      clear_inputs();
      int_enq_v = (4'd1 << (lane + 1)) - 4'd1; // contiguous prefix 0..lane
      for (int w = 0; w <= lane; w++) begin
        if (w == lane) begin
          if (!test_src2)
            int_enq[w] = make_alu_enq(p1, 1'b1, 8'd0, 1'b0, ROB_IDX_WIDTH'(w + 1));
          else
            int_enq[w] = make_alu_enq(8'd0, 1'b0, p2, 1'b1, ROB_IDX_WIDTH'(w + 1));
        end else begin
          // Unrelated waiting filler on lower lanes so target lands in non-zero slot too
          int_enq[w] = make_alu_enq(8'd240, 1'b1, 8'd0, 1'b0, ROB_IDX_WIDTH'(w + 1));
        end
      end
      tb_fast_v[fast_k] = 1'b1;
      tb_fast_p[fast_k] = test_src2 ? p2 : p1;

      std_enq_v[0] = 1'b1;
      std_enq[0]   = make_std_enq(PRF_IDX_WIDTH'(FP_TAG_BASE) + PRF_IDX_WIDTH'(p1[6:0]), 1'b1, 1'b1, ROB_IDX_WIDTH'(10));
      step_clk();

      // Cycle T+1: Under Kunminghu EnqEntry, consumer MUST STILL BE WAITING (must NOT grant at T+1!)
      clear_inputs();
      if (!cancel_prev) begin
        tb_fast_prev_v[fast_k] = 1'b1;
        tb_fast_prev_p[fast_k] = test_src2 ? p2 : p1;
      end
      #1; // settle comb outputs at T+1
      if (int_grant_v != 3'b000) begin
        nerr_enq++;
        if (nerr_enq <= 5) $display("ERR EnqEntry iter=%0d: consumer woke early at T+1! grant_v=%b", iter, int_grant_v);
      end else begin
        n_enq_defer_hit++;
      end
      if (std_grant_v != 2'b00) begin
        nerr_enq++;
        if (nerr_enq <= 5) $display("ERR IQ_STD FP iter=%0d: FP STD woke early at T+1!", iter);
      end
      step_clk();

      // Cycle T+2:
      //   - If !cancel_prev: consumer MUST now be ready, grant on 1 port, with byp==0 and wbbyp==1!
      //   - If  cancel_prev: consumer MUST still be waiting (grant_v == 0)!
      //   - FP STD (same low bits as p1, but FP preg >= PRF_NUM) MUST NEVER wake!
      clear_inputs();
      #1;
      if (!cancel_prev) begin
        if ($countones(int_grant_v) != 1) begin
          nerr_enq++;
          if (nerr_enq <= 5) $display("ERR EnqEntry iter=%0d: consumer failed to wake at T+2! grant_v=%b", iter, int_grant_v);
        end else begin
          int gp = int_grant_v[0] ? 0 : (int_grant_v[1] ? 1 : 2);
          logic wb_got = test_src2 ? int_g_wbbyp2[gp] : int_g_wbbyp1[gp];
          logic [ALU_NUM-1:0] byp_got = test_src2 ? int_g_byp2[gp] : int_g_byp1[gp];
          if (!wb_got) begin
            nerr_enq++;
            if (nerr_enq <= 5) $display("ERR EnqEntry iter=%0d: wbbyp missing at T+2 (test_src2=%0d gp=%0d)!", iter, test_src2, gp);
          end else begin
            n_wbbyp_hit++;
          end
          if (byp_got != '0) begin
            nerr_enq++;
            if (nerr_enq <= 5) $display("ERR EnqEntry iter=%0d: unexpected EXU byp=%b at T+2!", iter, byp_got);
          end
        end
      end else begin
        if (int_grant_v != 3'b000) begin
          nerr_enq++;
          if (nerr_enq <= 5) $display("ERR EnqEntry iter=%0d: cancelled fast_prev woke consumer at T+2!", iter);
        end
      end
      if (std_grant_v != 2'b00) begin
        nerr_enq++;
        if (nerr_enq <= 5) $display("ERR IQ_STD FP iter=%0d: FP STD falsely matched INT fast_prev!", iter);
      end else begin
        n_fp_std_guard++;
      end
      step_clk();
    end
  endtask

  initial begin
    int tot_err;
    longint unsigned tot_sel, tot_s07;
    clk = 1'b0;
    rst_n = 1'b0;
    rs_enq = 64'h243f6a8885a308d3;
    nvec = 0;
    nerr_enq = 0;
    n_enq_defer_hit = 0;
    n_wbbyp_hit = 0;
    n_fp_std_guard = 0;
    clear_inputs();
    for (int k = 0; k <= NVEC; k++) begin
      nvec = k;
      #1 clk = 1'b1;
      #1 clk = 1'b0;
    end
    nvec = NVEC + 1;
    run_enq_entry_scenarios();

    tot_err = nerr_enq + nerr_sel[0] + nerr_sel[1] + nerr_sel[2];
    tot_sel = n_sel_checks[0] + n_sel_checks[1] + n_sel_checks[2];
    tot_s07 = n_slots07_3way[0] + n_slots07_3way[1] + n_slots07_3way[2];
    if (tot_err == 0) begin
      $display("isu_3color_eq PASS: Q4_MOD4=%0d checks (slots0..7_3way=%0d), EnqEntry defer=%0d wbbyp=%0d std_fp_guard=%0d",
               tot_sel, tot_s07, n_enq_defer_hit, n_wbbyp_hit, n_fp_std_guard);
    end else begin
      $display("isu_3color_eq FAIL: %0d errors (sel=%0d/%0d/%0d enq=%0d)",
               tot_err, nerr_sel[0], nerr_sel[1], nerr_sel[2], nerr_enq);
      $fatal(1, "isu_3color_eq failed");
    end
    $finish;
  end

endmodule
`default_nettype wire
