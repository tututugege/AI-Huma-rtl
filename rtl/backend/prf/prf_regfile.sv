// Ref: back-end/Prf.cpp / back-end/Exu/Exu.cpp (Wave 12 P0-4: Flat 256x64b 4-Bank x 4R x 5W/bank INT PRF)
`default_nettype none

// Flat 256 x 64b 4-Bank INT Physical Register File (bank = preg[1:0], 64 rows/bank):
//   - Write side (5W/bank = 3 direct EXU cluster lanes + 2 compacted {LSU[6..9], F2I[10]} lanes via parallel
//     LSB+MSB ttg_first_set): each FF sees only a 5:1 write mux with factored 8 x 8 row pre-decode.
//   - Read side (4-Bank x 4R/bank = 16 balanced 64:1 muxes: AOI22 -> NAND4 -> AOI22 -> 4x replicated NAND4):
//     replicated NAND4 eliminates the old NAND2 + OR2 (3-gate) tail, saving 2 full CMOS gate stages while
//     preserving N_RD_GRP=4 fanout isolation into prf_bypass.
//   - Flat reg_file_q[NREG] name preserved for core_public.vlt / core_tb.cpp hierarchical probes; p0 hardwired 0.
module prf_regfile import ttg_cfg_pkg::*; #(
  parameter int LANES    = WB_FP_BASE + 1,
  parameter int NREG     = PRF_NUM,
  parameter int NBANK    = PRF_BANK_NUM,
  parameter int BANK_NRD = PRF_BANK_RD_PORTS,
  parameter int N_RD_GRP = 4,
  parameter int ROW_W    = $clog2(NREG / NBANK),
  parameter int ROW_LO_W = ROW_W / 2,
  parameter int ROW_HI_W = ROW_W - ROW_LO_W,
  parameter int ROW_LO_N = 1 << ROW_LO_W,
  parameter int ROW_HI_N = 1 << ROW_HI_W
) (
  input  logic                                         clk,
  input  logic                                         rst_n,
  // Pre-qualified INT write-back enables (wb_int_wen_q from prf_wb_pipe: already < PRF_NUM)
  input  logic [LANES-1:0]                             wb_wen,
  /* verilator lint_off UNUSEDSIGNAL */   // waiver: MSB pre-qualified in prf_wb_pipe (< PRF_NUM)
  input  logic [PRF_IDX_WIDTH-1:0]                     wb_dest_preg [LANES],
  /* verilator lint_on UNUSEDSIGNAL */
  input  logic [XLEN_BITS-1:0]                         wb_result    [LANES],
  // 2D one-hot banked read wordlines from prf_bank_arb (4B x 4R x {8 hi, 8 lo})
  input  logic [NBANK*BANK_NRD*ROW_LO_N-1:0]           bank_rd_lo,
  input  logic [NBANK*BANK_NRD*ROW_HI_N-1:0]           bank_rd_hi,
  output logic [N_RD_GRP*NBANK*BANK_NRD*XLEN_BITS-1:0] bank_rd_data
`ifdef RVFI
`ifndef SYNTHESIS
  ,
  /* verilator lint_off UNUSEDSIGNAL */
  input  logic [PRF_IDX_WIDTH-1:0]                     rvfi_rd_preg  [COMMIT_WIDTH],
  /* verilator lint_on UNUSEDSIGNAL */
  output logic [XLEN_BITS-1:0]                         rvfi_rd_rdata [COMMIT_WIDTH]
`endif
`endif
);

  localparam int INT_W  = $clog2(NREG);
  localparam int BANK_W = $clog2(NBANK);
  localparam int B_NROW = NREG / NBANK;   // 64 rows/bank
  localparam int B_LO_W = 3;
  localparam int B_HI_W = 3;
  localparam int B_LO_N = 1 << B_LO_W;    // 8
  localparam int B_HI_N = 1 << B_HI_W;    // 8
  localparam int LF_N   = 5;              // lanes 6..10 = 4 LSU + 1 F2I

`ifndef SYNTHESIS
  if (NREG != 256 || NBANK != 4 || BANK_NRD != 4 || LANES != 11 ||
      ROW_W != 6 || ROW_LO_N != 8 || ROW_HI_N != 8 ||
      (NREG & (NREG - 1)) != 0 || (NBANK & (NBANK - 1)) != 0 ||
      (FP_TAG_BASE != NREG) || (PRF_IDX_WIDTH != INT_W + 1)) begin : g_cfg_chk
    $error("prf_regfile: requires flat 256x64b 4-Bank x 4R x 5W/bank INT PRF (LANES==11, FP_TAG_BASE==256)");
  end
`endif

  // Flat storage array preserved for core_public.vlt / core_tb.cpp hierarchical probes
  logic [XLEN_BITS-1:0] reg_file_q [NREG];

  // Filter out x0 writes (preg == 0)
  logic [LANES-1:0] wb_en;
  for (genvar l = 0; l < LANES; l++) begin : g_wen
    assign wb_en[l] = wb_wen[l] && (wb_dest_preg[l][INT_W-1:0] != '0);
  end

  // Shared LSU[6..9] + F2I[10] row/data views
  logic [ROW_W-1:0]     lf_row  [LF_N];
  logic [XLEN_BITS-1:0] lf_data [LF_N];
  for (genvar m = 0; m < LF_N; m++) begin : g_lf_in
    assign lf_row[m]  = wb_dest_preg[6 + m][BANK_W +: ROW_W];
    assign lf_data[m] = wb_result[6 + m];
  end

  // ---- 4-Bank x 5W/bank writes (3 direct EXU cluster lanes + 2 compacted {LSU, F2I} lanes) ----
  for (genvar b = 0; b < NBANK; b++) begin : g_wr_b
    localparam logic [BANK_W-1:0] B_IDX = BANK_W'(b);
    localparam int EXU_L [3] = (b < 2) ? '{0, 1, 4} : '{2, 3, 5};

    logic [LF_N-1:0]        lf_req, lf_req_rev, lf_lsb_oh, lf_msb_rev, lf_msb_oh;
    logic [LF_N-1:0]        lf_oh [2];
    logic                   lf_lsb_v, lf_msb_v;
    logic [4:0]             bp_wen;
    logic [ROW_W-1:0]       bp_row  [5];
    logic [XLEN_BITS-1:0]   bp_data [5];
    logic [4:0][B_LO_N-1:0] bp_dec_lo;
    logic [4:0][B_HI_N-1:0] bp_dec_hi;

    // 3 direct EXU cluster write ports for bank b (IQ_INT0 -> b0..1, IQ_INT1 -> b2..3)
    for (genvar e = 0; e < 3; e++) begin : g_exu_bp
      localparam int EL = EXU_L[e];
      assign bp_wen[e]  = wb_en[EL] && (wb_dest_preg[EL][BANK_W-1:0] == B_IDX);
      assign bp_row[e]  = wb_dest_preg[EL][BANK_W +: ROW_W];
      assign bp_data[e] = wb_result[EL];
    end

    // 2 compacted {LSU[6..9], F2I[10]} write ports for bank b via parallel LSB + MSB first_set5
    for (genvar m = 0; m < LF_N; m++) begin : g_lf_req
      assign lf_req[m]     = wb_en[6 + m] && (wb_dest_preg[6 + m][BANK_W-1:0] == B_IDX);
      assign lf_req_rev[m] = lf_req[LF_N - 1 - m];
      assign lf_msb_oh[m]  = lf_msb_rev[LF_N - 1 - m];
    end
    ttg_first_set #(.N(LF_N)) u_lf_lsb (.req(lf_req),     .onehot(lf_lsb_oh),  .any(lf_lsb_v));
    ttg_first_set #(.N(LF_N)) u_lf_msb (.req(lf_req_rev), .onehot(lf_msb_rev), .any(lf_msb_v));
    assign lf_oh[0]  = lf_lsb_oh;
    assign lf_oh[1]  = lf_msb_oh & ~lf_lsb_oh;
    assign bp_wen[3] = lf_lsb_v & lf_msb_v;
    assign bp_wen[4] = |(lf_req & ~lf_lsb_oh);

    for (genvar k = 0; k < 2; k++) begin : g_lf_mux
      ttg_onehot_mux #(.N(LF_N), .W(ROW_W))     u_lfr (.sel(lf_oh[k]), .data(lf_row),  .out(bp_row[3 + k]));
      ttg_onehot_mux #(.N(LF_N), .W(XLEN_BITS)) u_lfd (.sel(lf_oh[k]), .data(lf_data), .out(bp_data[3 + k]));
    end

    // Factored 2 x (3->8) row pre-decode for the 5 bank-local write ports
    for (genvar bp = 0; bp < 5; bp++) begin : g_bdec
      for (genvar d = 0; d < B_LO_N; d++) begin : g_lo
        assign bp_dec_lo[bp][d] = bp_wen[bp] && (bp_row[bp][B_LO_W-1:0] == B_LO_W'(d));
      end
      for (genvar d = 0; d < B_HI_N; d++) begin : g_hi
        assign bp_dec_hi[bp][d] = (bp_row[bp][B_LO_W +: B_HI_W] == B_HI_W'(d));
      end
    end

    // 64 rows in bank b, each with a 5:1 write mux (p0 hardwired zero)
    for (genvar r = 0; r < B_NROW; r++) begin : g_row
      localparam int P_ID = r * NBANK + b;
      localparam int R_LO = r & (B_LO_N - 1);
      localparam int R_HI = r >> B_LO_W;
      if (P_ID == 0) begin : g_p0
        always_ff @(posedge clk) begin
          reg_file_q[0] <= '0;
        end
      end else begin : g_pn
        logic [4:0]           bhits;
        logic [XLEN_BITS-1:0] wdata;
        for (genvar bp = 0; bp < 5; bp++) begin : g_bhit
          assign bhits[bp] = bp_dec_lo[bp][R_LO] & bp_dec_hi[bp][R_HI];
        end
        ttg_onehot_mux #(.N(5), .W(XLEN_BITS)) u_wdata (
          .sel  (bhits),
          .data (bp_data),
          .out  (wdata)
        );
        always_ff @(posedge clk) begin
          if (!rst_n)      reg_file_q[P_ID] <= '0;
          else if (|bhits) reg_file_q[P_ID] <= wdata;
        end
`ifndef SYNTHESIS
        always_ff @(posedge clk) if (rst_n) begin
          assert ($onehot0(bhits))
            else $error("prf_regfile: bank %0d row %0d (p%0d) multi-write bhits=%b", b, r, P_ID, bhits);
        end
`endif
      end
    end

`ifndef SYNTHESIS
    always_ff @(posedge clk) if (rst_n) begin : g_5w_sva
      assert ($countones(lf_req) <= 2)
        else $error("prf_regfile: bank %0d LSU+F2I write overflow lf_req=%b", b, lf_req);
      for (int el = 0; el < 6; el++) begin
        if (wb_en[el] && (wb_dest_preg[el][BANK_W-1:0] == B_IDX)) begin
          assert ((b < 2) ? (el == 0 || el == 1 || el == 4) : (el == 2 || el == 3 || el == 5))
            else $error("prf_regfile: EXU lane %0d violated 2+2 bank partition targeting bank %0d", el, b);
        end
      end
    end
`endif
  end

  // ---- 4-Bank x 4R/bank balanced 64:1 read (AOI22 -> NAND4 -> AOI22 -> 4x replicated NAND4) ----
  for (genvar b = 0; b < NBANK; b++) begin : g_rd_bank
    for (genvar k = 0; k < BANK_NRD; k++) begin : g_rd_port
      localparam int BK = b * BANK_NRD + k;
      logic [ROW_LO_N-1:0]  lo_sel;
      logic [ROW_HI_N-1:0]  hi_sel;
      logic [XLEN_BITS-1:0] grp_lo [ROW_HI_N];
      (* dont_touch = "true" *) logic [XLEN_BITS-1:0] hp0_n, hp1_n, hp2_n, hp3_n;

      assign lo_sel = bank_rd_lo[BK * ROW_LO_N +: ROW_LO_N];
      assign hi_sel = bank_rd_hi[BK * ROW_HI_N +: ROW_HI_N];

      for (genvar hi = 0; hi < ROW_HI_N; hi++) begin : g_hi
        logic [XLEN_BITS-1:0] grp_in [ROW_LO_N];
        logic [XLEN_BITS-1:0] lp0_n, lp1_n, lp2_n, lp3_n;
        for (genvar lo = 0; lo < ROW_LO_N; lo++) begin : g_lo
          localparam int PID = (hi * ROW_LO_N + lo) * NBANK + b;
          assign grp_in[lo] = reg_file_q[PID];
        end
        assign lp0_n      = ~((grp_in[0] & {XLEN_BITS{lo_sel[0]}}) | (grp_in[1] & {XLEN_BITS{lo_sel[1]}}));
        assign lp1_n      = ~((grp_in[2] & {XLEN_BITS{lo_sel[2]}}) | (grp_in[3] & {XLEN_BITS{lo_sel[3]}}));
        assign lp2_n      = ~((grp_in[4] & {XLEN_BITS{lo_sel[4]}}) | (grp_in[5] & {XLEN_BITS{lo_sel[5]}}));
        assign lp3_n      = ~((grp_in[6] & {XLEN_BITS{lo_sel[6]}}) | (grp_in[7] & {XLEN_BITS{lo_sel[7]}}));
        assign grp_lo[hi] = ~(lp0_n & lp1_n & lp2_n & lp3_n);
      end

      assign hp0_n = ~((grp_lo[0] & {XLEN_BITS{hi_sel[0]}}) | (grp_lo[1] & {XLEN_BITS{hi_sel[1]}}));
      assign hp1_n = ~((grp_lo[2] & {XLEN_BITS{hi_sel[2]}}) | (grp_lo[3] & {XLEN_BITS{hi_sel[3]}}));
      assign hp2_n = ~((grp_lo[4] & {XLEN_BITS{hi_sel[4]}}) | (grp_lo[5] & {XLEN_BITS{hi_sel[5]}}));
      assign hp3_n = ~((grp_lo[6] & {XLEN_BITS{hi_sel[6]}}) | (grp_lo[7] & {XLEN_BITS{hi_sel[7]}}));

      // Replicated 4x NAND4 drivers (fo=4 on hp*_n, fo<=5 per bypass group; 4 inverting stages total)
      for (genvar g = 0; g < N_RD_GRP; g++) begin : g_rd_grp
        localparam int G_OFF = (g * NBANK * BANK_NRD + BK) * XLEN_BITS;
        (* dont_touch = "true" *) logic [XLEN_BITS-1:0] rd_g;
        assign rd_g = ~(hp0_n & hp1_n & hp2_n & hp3_n);
        assign bank_rd_data[G_OFF +: XLEN_BITS] = rd_g;
      end
    end
  end

`ifdef RVFI
`ifndef SYNTHESIS
  always_comb begin
    for (int k = 0; k < COMMIT_WIDTH; k++) begin
      rvfi_rd_rdata[k] = (rvfi_rd_preg[k] < PRF_IDX_WIDTH'(NREG)) ? reg_file_q[rvfi_rd_preg[k][INT_W-1:0]] : '0;
    end
  end
`endif
`endif

`ifndef SYNTHESIS
  always_ff @(posedge clk) if (rst_n) begin
    assert (reg_file_q[0] == '0)
      else $error("prf_regfile: p0 must remain zero");
  end
`endif

endmodule

`default_nettype wire
