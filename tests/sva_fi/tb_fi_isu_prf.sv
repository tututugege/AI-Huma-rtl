`default_nettype none

module fi_tb
  import ttg_cfg_pkg::*;
  import isu_pkg::*;
(
  input logic clk,
  input logic rst_n
);
  int fault_id;
  initial begin
    fault_id = 0;
    void'($value$plusargs("FAULT=%d", fault_id));
  end

  int cyc;
  always_ff @(posedge clk) begin
    if (!rst_n) cyc <= 0;
    else        cyc <= cyc + 1;
  end

  // 1. sva_isu_iq (SIZE=16, NP=2)
  localparam int QSIZE = 16;
  localparam int QNP   = 2;
  logic [QSIZE-1:0]            slot_valid, write_slot, granted_slot;
  logic [QSIZE-1:0]            granted_by_port [QNP];
  logic [$clog2(QSIZE+1)-1:0]  used_q;
  logic [$clog2(QNP+1)-1:0]    grant_free_cnt_q;
  logic                        flush_br_q, flush_all, issue_block;
  logic [READY_NUM_W-1:0]      ready_num;
  logic [QNP-1:0]              grant_valid;

  sva_isu_iq #(.SIZE(QSIZE), .DW(IQ_DISPATCH_WIDTH), .NP(QNP), .QID(0), .CAP_READY(1'b1)) u_iq (
    .clk, .rst_n, .slot_valid, .used_q, .grant_free_cnt_q, .flush_br_q, .flush_all,
    .issue_block, .ready_num, .write_slot, .grant_valid, .granted_slot, .granted_by_port
  );

  // 2. sva_isu_fp_gate
  localparam int FP_NC = 5;
  localparam int DEPTH = ((FP_FDIV_D_LAT > FP_FSQRT_D_LAT) ? FP_FDIV_D_LAT : FP_FSQRT_D_LAT) + 1;
  localparam int CNT_W = $clog2(FP_WB_PORTS + 2);
  logic [DEPTH-1:0][CNT_W-1:0] busy_q, eff_busy;
  logic [FP_NC-1:0]            cand_valid, cand_fpw, gate_ok;
  logic [DEPTH-1:0]            lat_1h [FP_NC];

  sva_isu_fp_gate #(.NC(FP_NC)) u_fp_gate (
    .clk, .rst_n, .flush_all, .busy_q, .eff_busy, .cand_valid, .cand_fpw, .gate_ok, .lat_1h
  );

  // 3. sva_prf
  localparam int N_INT_RD = 19;
  localparam int INT_WL   = WB_FP_BASE + 1;
  localparam int WL       = WB_LANES;
  localparam int FPL      = LSU_LOAD_WB_WIDTH + FP_WB_PORTS;
  localparam int NU       = port_count(MASK_FPD);
  localparam int NC       = FP_WB_PORTS;
  localparam int INT_W    = $clog2(PRF_NUM);
  localparam int BANK_W   = $clog2(PRF_BANK_NUM);
  localparam int ROW_W    = INT_W - BANK_W;
  localparam int ROW_LO_W = ROW_W / 2;
  localparam int ROW_HI_W = ROW_W - ROW_LO_W;
  localparam int ROW_LO_N = 1 << ROW_LO_W;
  localparam int ROW_HI_N = 1 << ROW_HI_W;
  localparam int BANK_TOT = PRF_BANK_NUM * PRF_BANK_RD_PORTS;

  logic [N_INT_RD-1:0]            rf_req_valid, rf_req_ok;
  logic [INT_W-1:0]               int_rd_preg_lo [N_INT_RD];
  logic [BANK_TOT-1:0]            rf_rd_sel [N_INT_RD];
  logic [BANK_TOT*ROW_LO_N-1:0]   bank_rd_lo;
  logic [BANK_TOT*ROW_HI_N-1:0]   bank_rd_hi;
  logic [INT_WL-1:0]              int_wb_wen;
  logic [PRF_IDX_WIDTH-1:0]       int_wb_dest_preg [INT_WL];
  logic [FPL-1:0]                 fw_wen;
  logic [PRF_IDX_WIDTH-1:0]       fw_dest [FPL];
  logic [NU-1:0]                  u_w, u_left_rem;
  logic [WL-1:0]                  wb_wen_q;
  logic [PRF_IDX_WIDTH-1:0]       wb_dest_preg_q [WL];

  sva_prf #(.N_INT_RD(N_INT_RD), .INT_WL(INT_WL), .WL(WL), .FPL(FPL), .NU(NU), .NC(NC)) u_prf (
    .clk, .rst_n, .rf_req_valid, .int_rd_preg_lo, .rf_rd_sel, .rf_req_ok,
    .bank_rd_lo, .bank_rd_hi, .int_wb_wen, .int_wb_dest_preg,
    .fw_wen, .fw_dest, .u_w, .u_left_rem, .wb_wen_q, .wb_dest_preg_q
  );

  always_comb begin
    // Defaults: all clean
    slot_valid       = 16'h0003;
    used_q           = 5'd2;
    grant_free_cnt_q = '0;
    flush_br_q       = 1'b0;
    flush_all        = 1'b0;
    issue_block      = 1'b0;
    ready_num        = READY_NUM_W'(IQ_DISPATCH_WIDTH);
    write_slot       = '0;
    grant_valid      = '0;
    granted_slot     = '0;
    for (int p = 0; p < QNP; p++) granted_by_port[p] = '0;

    busy_q     = '0;
    eff_busy   = '0;
    cand_valid = '0;
    cand_fpw   = '0;
    gate_ok    = '0;
    for (int k = 0; k < FP_NC; k++) lat_1h[k] = '0;

    rf_req_valid = '0;
    rf_req_ok    = '0;
    for (int r = 0; r < N_INT_RD; r++) begin
      int_rd_preg_lo[r] = '0;
      rf_rd_sel[r]      = '0;
    end
    bank_rd_lo = '0;
    bank_rd_hi = '0;
    int_wb_wen = '0;
    for (int i = 0; i < INT_WL; i++) int_wb_dest_preg[i] = '0;
    fw_wen     = '0;
    for (int i = 0; i < FPL; i++) fw_dest[i] = '0;
    u_w        = '0;
    u_left_rem = '0;
    wb_wen_q   = '0;
    for (int i = 0; i < WL; i++) wb_dest_preg_q[i] = '0;

    if (fault_id == 1 && cyc == 6) begin
      // FAULT 1: IQ slot leak / count mismatch (popcount=2, used_q=5)
      used_q = 5'd5;
    end else if (fault_id == 2 && cyc == 6) begin
      // FAULT 2: isu_fp_gate offset 1 reservation collision (eff_busy=2 + 1 new grant > 2)
      busy_q[1]    = CNT_W'(2);
      eff_busy[1]  = CNT_W'(2);
      cand_valid[0] = 1'b1;
      cand_fpw[0]   = 1'b1;
      gate_ok[0]    = 1'b1;
      lat_1h[0][1]  = 1'b1;
    end else if (fault_id == 3 && cyc == 6) begin
      // FAULT 3: PRF 4Bx4R bank 0 port 0 serves two DIFFERENT pregs simultaneously
      rf_req_valid[0]   = 1'b1;
      rf_req_ok[0]      = 1'b1;
      int_rd_preg_lo[0] = INT_W'(4); // bank 0, row 1
      rf_rd_sel[0][0]   = 1'b1;      // bank 0 port 0
      rf_req_valid[1]   = 1'b1;
      rf_req_ok[1]      = 1'b1;
      int_rd_preg_lo[1] = INT_W'(8); // bank 0, row 2 (DIFFERENT preg on same bank port!)
      rf_rd_sel[1][0]   = 1'b1;      // bank 0 port 0
      bank_rd_lo[1]     = 1'b1;
      bank_rd_hi[0]     = 1'b1;
    end else if (fault_id == 4 && cyc == 6) begin
      // FAULT 4: INT writeback port conflict on non-zero preg 7
      int_wb_wen[0]       = 1'b1;
      int_wb_dest_preg[0] = PRF_IDX_WIDTH'(7);
      int_wb_wen[1]       = 1'b1;
      int_wb_dest_preg[1] = PRF_IDX_WIDTH'(7);
    end
  end

  always_ff @(posedge clk) begin
    if (rst_n && cyc == 15) $finish;
  end
endmodule
`default_nettype wire
