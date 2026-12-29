// Ref: back-end/Prf.cpp / back-end/Exu/Exu.cpp (EXP-121 flagship: FPRF=160, 2B x 4R read, 4B x 2W_sh_2fpu write)
`default_nettype none

// Banked FP physical register file (FPRF_NUM = 160 x 64b):
//   - Flat reg_file_q[FPRF_NUM] preserved for TB probes (core_public.vlt / core_tb.cpp).
//   - Read side (2-Bank x 4R/bank = 8 physical 80:1 muxes, bank = fp_idx[0]): driven by RR-stage
//     prf_fp_bank_arb 2D one-hot wordlines (8 x 10 per bank), launching at t=0 from pure FFs in prf.
//   - Write side (4-Bank x 2W/bank = 8 banked write lanes, bank = fp_idx[1:0], 40 regs/bank): each FF sees
//     only a 2:1 write mux with factored 8 x 5 row pre-decode (saves write area & improves write timing).
//   - Bypass: per-write-bank 2-lane WB bypass (20x 6-bit comparators total vs 60x 9-bit) + 5-lane live bypass
//     (FDIV + 4 LSU loads), explicit priority: fu_hits > wb_hits > rf_data.
module prf_fp
  import ttg_cfg_pkg::*;
  import fp_pkg::*;
#(
  parameter int NRD      = 10,
  parameter int RD_NBANK = FPRF_RD_BANK_NUM,
  parameter int RD_K     = FPRF_RD_BANK_PORTS,
  parameter int WR_NBANK = FPRF_WR_BANK_NUM,
  parameter int WR_K     = FPRF_WR_BANK_PORTS,
  parameter int BYP_NUM  = 1 + LSU_LOAD_WB_WIDTH,
  parameter int FP_W     = $clog2(FPRF_NUM),
  parameter int RD_ROW_N  = FPRF_NUM / RD_NBANK,
  parameter int RD_LO_W   = 3,
  parameter int RD_LO_N   = 1 << RD_LO_W,
  parameter int RD_HI_N   = (RD_ROW_N + RD_LO_N - 1) / RD_LO_N,
  parameter int WR_BANK_W = $clog2(WR_NBANK),
  parameter int WR_ROW_W  = FP_W - WR_BANK_W
) (
  input  logic                                   clk,
  input  logic                                   rst_n,
  // 4-Bank x 2W/bank compacted WB-stage writes (lane b*WR_K + k targets write bank b = fp_idx[1:0])
  input  logic [WR_NBANK*WR_K-1:0]               wr_wen,
  input  logic [WR_ROW_W-1:0]                    wr_row       [WR_NBANK*WR_K],
  input  logic [FW-1:0]                          wr_data      [WR_NBANK*WR_K],
  // Registered ISS pre-arbitrated 2B x 4R read wordlines & port selects
  input  logic [RD_NBANK*RD_K*RD_LO_N-1:0]       bank_rd_lo,
  input  logic [RD_NBANK*RD_K*RD_HI_N-1:0]       bank_rd_hi,
  input  logic [RD_NBANK*RD_K-1:0]               rd_sel       [NRD],
  // Live bypass sources (FDIV EX completion + 4 LSU load writebacks)
  input  logic [BYP_NUM-1:0]                     byp_wen,
  input  logic [PRF_IDX_WIDTH-1:0]               byp_dest_preg [BYP_NUM],
  input  logic [FW-1:0]                          byp_fresult   [BYP_NUM],
  // Operand read ports (10R: FP0 x3, FP1 x3, FP2 x2, STD0 x1, STD1 x1)
  input  logic [NRD-1:0]                         rd_en,
  input  logic [PRF_IDX_WIDTH-1:0]               rd_preg       [NRD],
  output logic [FW-1:0]                          rd_data       [NRD]
);

  localparam int RD_TOT   = RD_NBANK * RD_K;
  localparam int WR_TOT   = WR_NBANK * WR_K;
  localparam int WR_ROW_N = FPRF_NUM / WR_NBANK;
  localparam int WR_LO_W  = 3;
  localparam int WR_HI_W  = WR_ROW_W - WR_LO_W;
  localparam int WR_LO_N  = 1 << WR_LO_W;
  localparam int WR_HI_N  = (WR_ROW_N + WR_LO_N - 1) / WR_LO_N;

  // Flat storage preserved for core_public.vlt / core_tb.cpp hierarchical FP register probes
  logic [FW-1:0] reg_file_q [FPRF_NUM];

  // ---- Factored 8 x 5 row pre-decode per banked write lane (40 rows/bank) ----
  logic [WR_TOT-1:0][WR_LO_N-1:0] wr_dec_lo;
  logic [WR_TOT-1:0][WR_HI_N-1:0] wr_dec_hi;
  for (genvar bk = 0; bk < WR_TOT; bk++) begin : g_wdec
    for (genvar d = 0; d < WR_LO_N; d++) begin : g_lo
      assign wr_dec_lo[bk][d] = wr_wen[bk] && (wr_row[bk][WR_LO_W-1:0] == WR_LO_W'(d));
    end
    for (genvar d = 0; d < WR_HI_N; d++) begin : g_hi
      assign wr_dec_hi[bk][d] = (wr_row[bk][WR_LO_W +: WR_HI_W] == WR_HI_W'(d));
    end
  end

  // ---- 4-Bank x 2W/bank write ports: 2:1 write mux per FF (at most one lane hits each register) ----
  for (genvar p = 0; p < FPRF_NUM; p++) begin : g_reg
    localparam int WB   = p & (WR_NBANK - 1);
    localparam int WROW = p >> WR_BANK_W;
    localparam int WLO  = WROW & (WR_LO_N - 1);
    localparam int WHI  = WROW >> WR_LO_W;

    logic [WR_K-1:0] lane_hits;
    logic [FW-1:0]   bank_wdata [WR_K];
    logic [FW-1:0]   wdata;
    for (genvar k = 0; k < WR_K; k++) begin : g_hit
      assign lane_hits[k]  = wr_dec_lo[WB * WR_K + k][WLO] & wr_dec_hi[WB * WR_K + k][WHI];
      assign bank_wdata[k] = wr_data[WB * WR_K + k];
    end
    if (WR_K == 2) begin : g_mux2
      assign wdata = lane_hits[1] ? bank_wdata[1] : bank_wdata[0];
    end else begin : g_muxn
      ttg_onehot_mux #(.N(WR_K), .W(FW)) u_wdata (.sel(lane_hits), .data(bank_wdata), .out(wdata));
    end
    always_ff @(posedge clk) begin
      if (!rst_n)          reg_file_q[p] <= '0;
      else if (|lane_hits) reg_file_q[p] <= wdata;
    end
  end

  // ---- 2-Bank x 4R/bank banked read (8 x 80:1 balanced inverting AOI22->NAND4->AOI22->NAND3/2->replicated NOR2) ----
  localparam int N_RD_GRP = 2;
  logic [FW-1:0] bank_rd_data_n [N_RD_GRP][RD_TOT];
  for (genvar b = 0; b < RD_NBANK; b++) begin : g_rbank
    for (genvar k = 0; k < RD_K; k++) begin : g_rport
      localparam int BK = b * RD_K + k;
      logic [RD_LO_N-1:0] lo_oh;
      logic [RD_HI_N-1:0] hi_oh;
      logic [FW-1:0]      grp_out [RD_HI_N];
      assign lo_oh = bank_rd_lo[BK * RD_LO_N +: RD_LO_N];
      assign hi_oh = bank_rd_hi[BK * RD_HI_N +: RD_HI_N];
      if ((RD_LO_N == 8) && (RD_HI_N == 10)) begin : g_bal80
        logic [FW-1:0] hp0_n, hp1_n, hp2_n, hp3_n, hp4_n;
        (* dont_touch = "true" *) logic [FW-1:0] hq0, hq1;
        for (genvar g = 0; g < 10; g++) begin : g_grp
          logic [FW-1:0] grp_regs [8];
          logic [FW-1:0] lp0_n, lp1_n, lp2_n, lp3_n;
          for (genvar j = 0; j < 8; j++) begin : g_el
            localparam int ROW = g * 8 + j;
            localparam int PID = ROW * RD_NBANK + b;
            if (PID < FPRF_NUM) begin : g_in
              assign grp_regs[j] = reg_file_q[PID];
            end else begin : g_pad
              assign grp_regs[j] = '0;
            end
          end
          assign lp0_n      = ~((grp_regs[0] & {FW{lo_oh[0]}}) | (grp_regs[1] & {FW{lo_oh[1]}}));
          assign lp1_n      = ~((grp_regs[2] & {FW{lo_oh[2]}}) | (grp_regs[3] & {FW{lo_oh[3]}}));
          assign lp2_n      = ~((grp_regs[4] & {FW{lo_oh[4]}}) | (grp_regs[5] & {FW{lo_oh[5]}}));
          assign lp3_n      = ~((grp_regs[6] & {FW{lo_oh[6]}}) | (grp_regs[7] & {FW{lo_oh[7]}}));
          assign grp_out[g] = ~(lp0_n & lp1_n & lp2_n & lp3_n);
        end
        assign hp0_n = ~((grp_out[0] & {FW{hi_oh[0]}}) | (grp_out[1] & {FW{hi_oh[1]}}));
        assign hp1_n = ~((grp_out[2] & {FW{hi_oh[2]}}) | (grp_out[3] & {FW{hi_oh[3]}}));
        assign hp2_n = ~((grp_out[4] & {FW{hi_oh[4]}}) | (grp_out[5] & {FW{hi_oh[5]}}));
        assign hp3_n = ~((grp_out[6] & {FW{hi_oh[6]}}) | (grp_out[7] & {FW{hi_oh[7]}}));
        assign hp4_n = ~((grp_out[8] & {FW{hi_oh[8]}}) | (grp_out[9] & {FW{hi_oh[9]}}));
        assign hq0   = ~(hp0_n & hp1_n & hp2_n);
        assign hq1   = ~(hp3_n & hp4_n);
        for (genvar rg = 0; rg < N_RD_GRP; rg++) begin : g_rg
          (* dont_touch = "true" *) logic [FW-1:0] rd_n_g;
          assign rd_n_g                 = ~(hq0 | hq1);
          assign bank_rd_data_n[rg][BK] = rd_n_g;
        end
      end else begin : g_gen80
        logic [FW-1:0] rd_pos;
        for (genvar g = 0; g < RD_HI_N; g++) begin : g_grp
          logic [FW-1:0] grp_regs [RD_LO_N];
          for (genvar j = 0; j < RD_LO_N; j++) begin : g_el
            localparam int ROW = g * RD_LO_N + j;
            localparam int PID = ROW * RD_NBANK + b;
            if (PID < FPRF_NUM) begin : g_in
              assign grp_regs[j] = reg_file_q[PID];
            end else begin : g_pad
              assign grp_regs[j] = '0;
            end
          end
          ttg_onehot_mux #(.N(RD_LO_N), .W(FW)) u_lo (.sel(lo_oh), .data(grp_regs), .out(grp_out[g]));
        end
        ttg_onehot_mux #(.N(RD_HI_N), .W(FW)) u_hi (.sel(hi_oh), .data(grp_out), .out(rd_pos));
        for (genvar rg = 0; rg < N_RD_GRP; rg++) begin : g_rg_gen
          assign bank_rd_data_n[rg][BK] = ~rd_pos;
        end
      end
    end
  end

  // ---- 10 read ports with per-write-bank 2-lane WB bypass + 5-lane live bypass (fu > wb > rf) ----
  for (genvar r = 0; r < NRD; r++) begin : g_rd
    localparam int RG = (r < (NRD / 2)) ? 0 : 1;
    logic [FW-1:0]        wb_data, fu_data;
    logic [WR_BANK_W-1:0] rd_wb;
    logic [WR_ROW_W-1:0]  rd_wrow;
    logic                 rd_in_fp;
    logic [WR_K-1:0]      wb_hits;
    logic [WR_K-1:0]      sel_wb_wen;
    logic [WR_ROW_W-1:0]  sel_wb_row  [WR_K];
    logic [FW-1:0]        sel_wb_data [WR_K];
    logic [BYP_NUM-1:0]   fu_hits;

    assign rd_in_fp = rd_preg[r][PRF_IDX_WIDTH-1];  // FP_TAG_BASE == 256, FPRF_NUM <= 256
    assign rd_wb    = rd_preg[r][WR_BANK_W-1:0];
    assign rd_wrow  = rd_preg[r][WR_BANK_W +: WR_ROW_W];

    // Select the 2 write lanes of rd_preg[r]'s own write bank (t=0 pure FF select -> only 2x 6b comps/port)
    for (genvar k = 0; k < WR_K; k++) begin : g_wb_sel
      logic [WR_NBANK-1:0] wb_b_oh;
      logic [WR_ROW_W-1:0] b_rows  [WR_NBANK];
      logic [FW-1:0]       b_datas [WR_NBANK];
      logic [WR_NBANK-1:0] b_wens;
      for (genvar b = 0; b < WR_NBANK; b++) begin : g_b
        assign wb_b_oh[b] = (rd_wb == WR_BANK_W'(b));
        assign b_wens[b]  = wr_wen[b * WR_K + k];
        assign b_rows[b]  = wr_row[b * WR_K + k];
        assign b_datas[b] = wr_data[b * WR_K + k];
      end
      assign sel_wb_wen[k] = |(wb_b_oh & b_wens);
      ttg_onehot_mux #(.N(WR_NBANK), .W(WR_ROW_W)) u_wrow  (.sel(wb_b_oh), .data(b_rows),  .out(sel_wb_row[k]));
      ttg_onehot_mux #(.N(WR_NBANK), .W(FW))       u_wdata (.sel(wb_b_oh), .data(b_datas), .out(sel_wb_data[k]));
      assign wb_hits[k] = rd_in_fp && sel_wb_wen[k] && (sel_wb_row[k] == rd_wrow);
    end
    if (WR_K == 2) begin : g_wbm2
      assign wb_data = wb_hits[1] ? sel_wb_data[1] : sel_wb_data[0];
    end else begin : g_wbmn
      ttg_onehot_mux #(.N(WR_K), .W(FW)) u_wb (.sel(wb_hits), .data(sel_wb_data), .out(wb_data));
    end

    always_comb begin
      for (int k = 0; k < BYP_NUM; k++)
        fu_hits[k] = byp_wen[k] && (byp_dest_preg[k] == rd_preg[r]);
    end
    ttg_onehot_mux #(.N(BYP_NUM), .W(FW)) u_fu (.sel(fu_hits), .data(byp_fresult), .out(fu_data));

    // Fused 3-stage inverting RF+bypass merge: OAI22 (2B bank sel) -> AOI22 (4R k sel) -> NAND3 (root).
    logic          byp_hit;
    logic [FW-1:0] byp_data;
    (* dont_touch = "true" *) logic [FW-1:0] byp_data_n;
    assign byp_hit    = !rd_en[r] || (|fu_hits) || (|wb_hits);
    assign byp_data   = !rd_en[r] ? '0 : ((|fu_hits) ? fu_data : wb_data);
    assign byp_data_n = ~({FW{byp_hit}} & byp_data);

    if ((RD_NBANK == 2) && (RD_K == 4)) begin : g_fused2x4
      logic          rd_bank_b;
      logic [3:0]    rf_k_sel, rf_k_eff;
      logic [FW-1:0] bank_grp [4];
      logic [FW-1:0] kp0_n, kp1_n;
      assign rd_bank_b = rd_preg[r][0];
      for (genvar k = 0; k < 4; k++) begin : g_k
        assign rf_k_sel[k] = rd_sel[r][k] | rd_sel[r][4 + k];
        assign rf_k_eff[k] = rf_k_sel[k] & !byp_hit;
        assign bank_grp[k] = ~((bank_rd_data_n[RG][k]     | {FW{ rd_bank_b}}) &
                               (bank_rd_data_n[RG][4 + k] | {FW{!rd_bank_b}}));
      end
      assign kp0_n      = ~((bank_grp[0] & {FW{rf_k_eff[0]}}) | (bank_grp[1] & {FW{rf_k_eff[1]}}));
      assign kp1_n      = ~((bank_grp[2] & {FW{rf_k_eff[2]}}) | (bank_grp[3] & {FW{rf_k_eff[3]}}));
      assign rd_data[r] = ~(kp0_n & kp1_n & byp_data_n);
`ifndef SYNTHESIS
      always_comb begin
        if (|rd_sel[r]) begin
          for (int k = 0; k < 4; k++) begin
            assert (rf_k_sel[k] == rd_sel[r][int'(rd_bank_b) * 4 + k])
              else $error("prf_fp: rd_sel bank mismatch r=%0d preg=%0d rd_sel=%b", r, rd_preg[r], rd_sel[r]);
          end
        end
      end
`endif
    end else begin : g_gen_rd
      logic [FW-1:0] bank_rd_pos [RD_TOT];
      logic [FW-1:0] rf_data;
      for (genvar bk = 0; bk < RD_TOT; bk++) begin : g_inv
        assign bank_rd_pos[bk] = ~bank_rd_data_n[RG][bk];
      end
      ttg_onehot_mux #(.N(RD_TOT), .W(FW)) u_rf (.sel(rd_sel[r]), .data(bank_rd_pos), .out(rf_data));
      assign rd_data[r] = byp_hit ? byp_data : rf_data;
    end
  end

endmodule

`default_nettype wire
