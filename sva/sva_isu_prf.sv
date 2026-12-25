// SVA checkers for all 7 Issue Queues (sva_isu_iq), FP WB reservation gate (sva_isu_fp_gate),
// and Banked 4Bx4R INT + FP PRF (sva_prf). Strictly guarded by `ifndef SYNTHESIS.
`default_nettype none
`ifndef SYNTHESIS
/* verilator lint_off DECLFILENAME */ // multi-checker SVA file: sva_isu_iq + sva_isu_fp_gate + sva_prf

// =========================================================================
// 1. Issue Queue Checker (bound to isu_iq -> covers all 7 physical IQs!)
// =========================================================================
module sva_isu_iq
  import ttg_cfg_pkg::*;
  import isu_pkg::*;
#(
  parameter int SIZE      = 64,
  parameter int DW        = IQ_DISPATCH_WIDTH,
  parameter int NP        = 4,
  parameter int QID       = 0,
  parameter bit CAP_READY = 1'b1
) (
  input logic                       clk,
  input logic                       rst_n,
  input logic [SIZE-1:0]            slot_valid,
  input logic [$clog2(SIZE+1)-1:0]  used_q,
  input logic [$clog2(NP+1)-1:0]    grant_free_cnt_q,
  input logic                       flush_br_q,
  input logic                       flush_all,
  input logic                       issue_block,
  input logic [READY_NUM_W-1:0]     ready_num,
  input logic [SIZE-1:0]            write_slot,
  input logic [NP-1:0]              grant_valid,
  input logic [SIZE-1:0]            granted_slot,
  input logic [SIZE-1:0]            granted_by_port [NP]
);

  localparam int CW        = $clog2(SIZE + 1);
  localparam int READY_MAX = CAP_READY ? ((SIZE > DW) ? DW : SIZE) : SIZE;

  wire [CW-1:0] valid_pop = CW'($countones(slot_valid));

  a_iq_used_bounds: assert property (@(posedge clk) disable iff (!rst_n)
    int'(used_q) <= SIZE)
    else $error("[SVA_ISU] IQ[%0d] used_q=%0d exceeds SIZE=%0d", QID, used_q, SIZE);

  a_iq_count_mask_consistent: assert property (@(posedge clk) disable iff (!rst_n)
    flush_br_q || (used_q == (valid_pop + CW'(grant_free_cnt_q))))
    else $error("[SVA_ISU] IQ[%0d] slot leak/count mismatch: used_q=%0d != pop=%0d + gfree=%0d",
                QID, used_q, valid_pop, grant_free_cnt_q);

  a_iq_ready_num_bounds: assert property (@(posedge clk) disable iff (!rst_n)
    int'(ready_num) <= READY_MAX)
    else $error("[SVA_ISU] IQ[%0d] ready_num=%0d exceeds max %0d", QID, ready_num, READY_MAX);

  a_iq_flush_clears_all: assert property (@(posedge clk) disable iff (!rst_n)
    flush_all |=> ((slot_valid == '0) && (used_q == '0)))
    else $error("[SVA_ISU] IQ[%0d] flush_all did not clear all slots (valid=%b used=%0d)",
                QID, slot_valid, used_q);

  a_iq_enq_no_overwrite: assert property (@(posedge clk) disable iff (!rst_n)
    (write_slot & slot_valid) == '0)
    else $error("[SVA_ISU] IQ[%0d] enqueue overwrote valid slot (wr=%b v=%b)", QID, write_slot, slot_valid);

  a_iq_grant_valid_slot: assert property (@(posedge clk) disable iff (!rst_n)
    (granted_slot & ~slot_valid) == '0)
    else $error("[SVA_ISU] IQ[%0d] granted invalid slot (g=%b v=%b)", QID, granted_slot, slot_valid);

  a_iq_no_grant_on_block: assert property (@(posedge clk) disable iff (!rst_n)
    issue_block |-> (grant_valid == '0))
    else $error("[SVA_ISU] IQ[%0d] grant_valid=%b during issue_block", QID, grant_valid);

  logic grant_port_collision;
  always_comb begin
    grant_port_collision = 1'b0;
    for (int p1 = 0; p1 < NP; p1++) begin
      for (int p2 = p1 + 1; p2 < NP; p2++) begin
        if ((granted_by_port[p1] & granted_by_port[p2]) != '0) grant_port_collision = 1'b1;
      end
    end
  end

  a_iq_grant_ports_disjoint: assert property (@(posedge clk) disable iff (!rst_n)
    !grant_port_collision)
    else $error("[SVA_ISU] IQ[%0d] two issue ports granted the same slot", QID);

  c_iq_full:      cover property (@(posedge clk) disable iff (!rst_n) int'(valid_pop) == SIZE);
  c_iq_grant_any: cover property (@(posedge clk) disable iff (!rst_n) |grant_valid);

endmodule

// =========================================================================
// 2. FP Writeback Port Reservation Gate Checker (bound to isu_fp_gate)
// =========================================================================
module sva_isu_fp_gate
  import ttg_cfg_pkg::*;
  import isu_pkg::*;
#(
  parameter int NC = 5
) (
  input logic                                                             clk,
  input logic                                                             rst_n,
  input logic                                                             flush_all,
  input logic [((((FP_FDIV_D_LAT > FP_FSQRT_D_LAT) ? FP_FDIV_D_LAT : FP_FSQRT_D_LAT) + 1))-1:0]
              [$clog2(FP_WB_PORTS + 2)-1:0]                               busy_q,
  input logic [((((FP_FDIV_D_LAT > FP_FSQRT_D_LAT) ? FP_FDIV_D_LAT : FP_FSQRT_D_LAT) + 1))-1:0]
              [$clog2(FP_WB_PORTS + 2)-1:0]                               eff_busy,
  input logic [NC-1:0]                                                    cand_valid,
  input logic [NC-1:0]                                                    cand_fpw,
  input logic [NC-1:0]                                                    gate_ok,
  input logic [((((FP_FDIV_D_LAT > FP_FSQRT_D_LAT) ? FP_FDIV_D_LAT : FP_FSQRT_D_LAT) + 1))-1:0]
                                                                          lat_1h [NC]
);

  localparam int DEPTH = ((FP_FDIV_D_LAT > FP_FSQRT_D_LAT) ? FP_FDIV_D_LAT : FP_FSQRT_D_LAT) + 1;
  localparam int CNT_W = $clog2(FP_WB_PORTS + 2);

  for (genvar d = 0; d < DEPTH; d++) begin : g_fp_depth
    logic [NC-1:0] grant_lat_d;
    for (genvar k = 0; k < NC; k++) begin : g_k
      assign grant_lat_d[k] = cand_valid[k] && cand_fpw[k] && gate_ok[k] && lat_1h[k][d];
    end

    a_fp_gate_busy_bound: assert property (@(posedge clk) disable iff (!rst_n)
      (int'(busy_q[d]) <= FP_WB_PORTS) && (int'(eff_busy[d]) <= FP_WB_PORTS))
      else $error("[SVA_ISU] isu_fp_gate offset %0d exceeded FP_WB_PORTS=%0d: busy_q=%0d eff_busy=%0d",
                  d, FP_WB_PORTS, busy_q[d], eff_busy[d]);

    a_fp_gate_resv_bound: assert property (@(posedge clk) disable iff (!rst_n)
      (int'(eff_busy[d]) + int'($countones(grant_lat_d))) <= FP_WB_PORTS)
      else $error("[SVA_ISU] isu_fp_gate offset %0d reservation collision: eff=%0d + new=%0d > %0d",
                  d, eff_busy[d], $countones(grant_lat_d), FP_WB_PORTS);
  end

  a_fp_gate_flush_clr: assert property (@(posedge clk) disable iff (!rst_n)
    flush_all |=> (busy_q == '0))
    else $error("[SVA_ISU] isu_fp_gate busy_q not cleared after flush_all");

  c_fp_gate_sat2: cover property (@(posedge clk) disable iff (!rst_n)
    (busy_q[0] == CNT_W'(FP_WB_PORTS)) || (busy_q[1] == CNT_W'(FP_WB_PORTS)));

endmodule

// =========================================================================
// 3. Banked 4Bx4R INT PRF Arbiter + INT/FP WB No-Conflict Checker (bound to prf)
// =========================================================================
module sva_prf
  import ttg_cfg_pkg::*;
#(
  parameter int N_INT_RD = 19,
  parameter int INT_WL   = WB_FP_BASE + 1,
  parameter int WL       = WB_LANES,
  parameter int FPL      = LSU_LOAD_WB_WIDTH + isu_pkg::FP_WB_PORTS,
  parameter int NU       = isu_pkg::port_count(isu_pkg::MASK_FPD),
  parameter int NC       = isu_pkg::FP_WB_PORTS
) (
  input logic                                                              clk,
  input logic                                                              rst_n,
  // Banked INT PRF arbiter (4B x 4R)
  input logic [N_INT_RD-1:0]                                               rf_req_valid,
  input logic [$clog2(PRF_NUM)-1:0]                                        int_rd_preg_lo [N_INT_RD],
  input logic [PRF_BANK_NUM*PRF_BANK_RD_PORTS-1:0]                         rf_rd_sel      [N_INT_RD],
  input logic [N_INT_RD-1:0]                                               rf_req_ok,
  input logic [PRF_BANK_NUM*PRF_BANK_RD_PORTS*(1 << (($clog2(PRF_NUM)-$clog2(PRF_BANK_NUM))/2))-1:0]
                                                                           bank_rd_lo,
  input logic [PRF_BANK_NUM*PRF_BANK_RD_PORTS*(1 << (($clog2(PRF_NUM)-$clog2(PRF_BANK_NUM)) - (($clog2(PRF_NUM)-$clog2(PRF_BANK_NUM))/2)))-1:0]
                                                                           bank_rd_hi,
  // INT WB ports
  input logic [INT_WL-1:0]                                                 int_wb_wen,
  input logic [PRF_IDX_WIDTH-1:0]                                          int_wb_dest_preg [INT_WL],
  // FP WB ports (compacted u_fp inputs & FPU pre-compaction)
  input logic [FPL-1:0]                                                    fw_wen,
  input logic [PRF_IDX_WIDTH-1:0]                                          fw_dest          [FPL],
  input logic [NU-1:0]                                                     u_w,
  input logic [NU-1:0]                                                     u_left_rem,
  // Full WB stage (for FPU WB count verification)
  input logic [WL-1:0]                                                     wb_wen_q,
  input logic [PRF_IDX_WIDTH-1:0]                                          wb_dest_preg_q   [WL]
);

  localparam int NBANK    = PRF_BANK_NUM;
  localparam int K        = PRF_BANK_RD_PORTS;
  localparam int INT_W    = $clog2(PRF_NUM);
  localparam int BANK_W   = $clog2(NBANK);
  localparam int ROW_W    = INT_W - BANK_W;
  localparam int ROW_LO_W = ROW_W / 2;
  localparam int ROW_HI_W = ROW_W - ROW_LO_W;
  localparam int ROW_LO_N = 1 << ROW_LO_W;
  localparam int ROW_HI_N = 1 << ROW_HI_W;

  // ---- 1. 4B x 4R bank arbiter port decode & per-bank <= 4 reads/cycle ----
  for (genvar b = 0; b < NBANK; b++) begin : g_bank_chk
    logic [K-1:0] port_act;
    for (genvar k = 0; k < K; k++) begin : g_port_chk
      localparam int BK = b * K + k;
      wire [ROW_LO_N-1:0] lo_v = bank_rd_lo[BK * ROW_LO_N +: ROW_LO_N];
      wire [ROW_HI_N-1:0] hi_v = bank_rd_hi[BK * ROW_HI_N +: ROW_HI_N];
      assign port_act[k] = |lo_v;

      a_prf_bank_row_oh0: assert property (@(posedge clk) disable iff (!rst_n)
        $onehot0(lo_v) && $onehot0(hi_v) && ((|lo_v) == (|hi_v)))
        else $error("[SVA_PRF] bank=%0d port=%0d invalid 2D row decode lo=%b hi=%b", b, k, lo_v, hi_v);
    end

    // Every physical port (b, k) must serve at most 1 distinct preg (dedup sharing only on identical preg)
    logic bank_port_preg_clash;
    int   bank_distinct_grants;
    always_comb begin
      bank_port_preg_clash = 1'b0;
      bank_distinct_grants = 0;
      for (int k = 0; k < K; k++) begin
        logic             seen_k;
        logic [INT_W-1:0] first_p;
        seen_k  = 1'b0;
        first_p = '0;
        for (int r = 0; r < N_INT_RD; r++) begin
          if (rf_rd_sel[r][b * K + k]) begin
            if (!seen_k) begin
              seen_k  = 1'b1;
              first_p = int_rd_preg_lo[r];
              bank_distinct_grants++;
            end else if (int_rd_preg_lo[r] != first_p) begin
              bank_port_preg_clash = 1'b1;
            end
          end
        end
      end
    end

    a_prf_bank_max_4r: assert property (@(posedge clk) disable iff (!rst_n)
      (bank_distinct_grants <= K) && !bank_port_preg_clash && (int'($countones(port_act)) <= K))
      else $error("[SVA_PRF] bank=%0d grant violation: distinct=%0d clash=%0b act=%b",
                  b, bank_distinct_grants, bank_port_preg_clash, port_act);
  end

  for (genvar r = 0; r < N_INT_RD; r++) begin : g_req_chk
    logic sel_bank_ok;
    always_comb begin
      sel_bank_ok = 1'b1;
      for (int b = 0; b < NBANK; b++) begin
        for (int k = 0; k < K; k++) begin
          if (rf_rd_sel[r][b * K + k]) begin
            if (int_rd_preg_lo[r][BANK_W-1:0] != BANK_W'(b)) sel_bank_ok = 1'b0;
            if (!bank_rd_lo[(b * K + k) * ROW_LO_N + int'(int_rd_preg_lo[r][BANK_W +: ROW_LO_W])]) sel_bank_ok = 1'b0;
            if (!bank_rd_hi[(b * K + k) * ROW_HI_N + int'(int_rd_preg_lo[r][BANK_W + ROW_LO_W +: ROW_HI_W])]) sel_bank_ok = 1'b0;
          end
        end
      end
    end

    a_prf_req_sel_valid: assert property (@(posedge clk) disable iff (!rst_n)
      $onehot0(rf_rd_sel[r]) &&
      (!(rf_req_valid[r] && rf_req_ok[r]) || ($onehot(rf_rd_sel[r]) && sel_bank_ok)) &&
      (rf_req_valid[r] || (rf_rd_sel[r] == '0)))
      else $error("[SVA_PRF] req[%0d] bad bank grant: v=%0b ok=%0b sel=%b preg=%0d bank_ok=%0b",
                  r, rf_req_valid[r], rf_req_ok[r], rf_rd_sel[r], int_rd_preg_lo[r], sel_bank_ok);
  end

  // ---- 2. INT writeback port no-conflict on same non-zero preg in same cycle ----
  logic int_wb_conflict;
  logic [PRF_IDX_WIDTH-1:0] int_wb_conflict_preg;
  always_comb begin
    int_wb_conflict      = 1'b0;
    int_wb_conflict_preg = '0;
    for (int i = 0; i < INT_WL; i++) begin
      for (int j = i + 1; j < INT_WL; j++) begin
        if (int_wb_wen[i] && int_wb_wen[j] &&
            (int_wb_dest_preg[i] != '0) && (int_wb_dest_preg[i] == int_wb_dest_preg[j])) begin
          int_wb_conflict      = 1'b1;
          int_wb_conflict_preg = int_wb_dest_preg[i];
        end
      end
    end
  end

  a_prf_int_wb_no_conflict: assert property (@(posedge clk) disable iff (!rst_n)
    !int_wb_conflict)
    else $error("[SVA_PRF] INT writeback port conflict on non-zero preg=%0d", int_wb_conflict_preg);

  // ---- 3. FP writeback port no-conflict + FPU WB <= 2/cycle ----
  logic fp_wb_conflict, all_fp_wb_conflict;
  logic [PRF_IDX_WIDTH-1:0] fp_wb_conflict_preg;
  always_comb begin
    fp_wb_conflict      = 1'b0;
    all_fp_wb_conflict  = 1'b0;
    fp_wb_conflict_preg = '0;
    for (int i = 0; i < FPL; i++) begin
      for (int j = i + 1; j < FPL; j++) begin
        if (fw_wen[i] && fw_wen[j] &&
            (fw_dest[i] >= PRF_IDX_WIDTH'(FP_TAG_BASE)) && (fw_dest[i] == fw_dest[j])) begin
          fp_wb_conflict      = 1'b1;
          fp_wb_conflict_preg = fw_dest[i];
        end
      end
    end
    for (int i = 0; i < WL; i++) begin
      for (int j = i + 1; j < WL; j++) begin
        if (wb_wen_q[i] && wb_wen_q[j] &&
            (wb_dest_preg_q[i] >= PRF_IDX_WIDTH'(FP_TAG_BASE)) &&
            (wb_dest_preg_q[i] == wb_dest_preg_q[j])) begin
          all_fp_wb_conflict  = 1'b1;
          fp_wb_conflict_preg = wb_dest_preg_q[i];
        end
      end
    end
  end

  a_prf_fp_wb_no_conflict: assert property (@(posedge clk) disable iff (!rst_n)
    !fp_wb_conflict && !all_fp_wb_conflict)
    else $error("[SVA_PRF] FP writeback port conflict on fpreg=%0d", fp_wb_conflict_preg);

  a_prf_fpu_wb_limit2: assert property (@(posedge clk) disable iff (!rst_n)
    (int'($countones(u_w)) <= NC) && (u_left_rem == '0))
    else $error("[SVA_PRF] FPU writeback collision: %0d FPU writes > %0d ports (u_w=%b rem=%b)",
                $countones(u_w), NC, u_w, u_left_rem);

  c_prf_bank_cancel: cover property (@(posedge clk) disable iff (!rst_n) |(rf_req_valid & ~rf_req_ok));
  c_prf_fpu_wb2:     cover property (@(posedge clk) disable iff (!rst_n) int'($countones(u_w)) == NC);

endmodule

/* verilator lint_on DECLFILENAME */
`endif
`default_nettype wire
