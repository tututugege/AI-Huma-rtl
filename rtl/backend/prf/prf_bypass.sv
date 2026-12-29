// Ref: back-end/Prf.cpp  read_operand_with_bypass()
`default_nettype none

// One operand read port: the EXU-stage bypass is selected directly by a wakeup-driven one-hot mask (fu_sel,
// zero tag comparators on the EXU hot path); the registered write-back stage uses tag compare against wb_dest_preg.
// The LSU write-back requests of this cycle (speculative load wake-up) are a further tag-compared bypass source.
module prf_bypass import ttg_cfg_pkg::*; #(
  parameter int WBL         = WB_LANES,          // register write-back lanes (EXP-046)
  parameter int EXU_N       = ALU_NUM,           // wakeup-driven one-hot EXU bypass lanes (6 ALU-port winners)
  parameter int LSUB_N      = LSU_LOAD_WB_WIDTH,
  parameter int NBANK       = PRF_BANK_NUM,
  parameter int K           = PRF_BANK_RD_PORTS,
  parameter int RF_N        = NBANK * K,
  parameter int W           = XLEN_BITS          // data width
) (
  input  logic                     src_en,
  input  logic [PRF_IDX_WIDTH-1:0] src_preg,
  input  logic [RF_N-1:0]          rf_sel,
  input  logic [W-1:0]             rf_bank_data   [RF_N],
  input  logic [WBL-1:0]           wb_hits,
  input  logic [W-1:0]             wb_result      [WBL],
  input  logic [EXU_N-1:0]         fu_sel,
  input  logic [W-1:0]             fu_result      [EXU_N],
  input  logic [LSUB_N-1:0]        lsu_byp_valid,
  input  logic [PRF_IDX_WIDTH-1:0] lsu_byp_preg   [LSUB_N],
  input  logic [W-1:0]             lsu_byp_result [LSUB_N],
  output logic [W-1:0]             rdata
);

  localparam int BANK_W = (NBANK > 1) ? $clog2(NBANK) : 1;

  logic [NBANK-1:0]  b_src_oh;
  logic [K-1:0]      rf_k_sel, rf_k_en, rf_k_eff;
  logic [WBL-1:0]    wb_en;
  logic [W-1:0]      wb_data;
  logic [W-1:0]      fu_data;
  logic [LSUB_N-1:0] lsu_tag_ok;
  logic [LSUB_N-1:0] lsu_en;
  logic [EXU_N-1:0]  fu_en;
  logic [W-1:0]      lsu_data;
  logic [W-1:0]      early_fw_data;
  (* dont_touch = "true" *) logic [W-1:0] byp_data_n;
  logic              src_ok, use_fu, non_fu_en, wb_any, lsu_any, any_byp;

  assign src_ok    = src_en && (src_preg != '0);
  assign use_fu    = |fu_sel;
  assign non_fu_en = src_ok && !use_fu;
  assign wb_any    = |wb_hits;

  // Early t=0 src_preg[1:0] bank decode & per-k read-port select reduction
  for (genvar b = 0; b < NBANK; b++) begin : g_b_oh
    assign b_src_oh[b] = (src_preg[BANK_W-1:0] == BANK_W'(b));
  end
  for (genvar k = 0; k < K; k++) begin : g_rf_ksel
    logic [NBANK-1:0] k_b_sel;
    for (genvar b = 0; b < NBANK; b++) begin : g_b
      assign k_b_sel[b] = rf_sel[b * K + k];
    end
    assign rf_k_sel[k] = |k_b_sel;
  end

  assign rf_k_en = non_fu_en ? rf_k_sel : '0;
  assign wb_en   = non_fu_en ? wb_hits  : '0;

  ttg_onehot_mux #(.N(WBL), .W(W)) u_wb_data (.sel(wb_en), .data(wb_result), .out(wb_data));

  // Tag compare starts from earlier lsu_byp_preg (0.52 ns) in parallel with lsu_byp_valid (0.57 ns);
  // lsu_byp_valid enters only the final AND2 gate per lane, and src_preg < PRF_NUM guarantees INT domain.
  always_comb begin
    for (int i = 0; i < LSUB_N; i++) begin
      lsu_tag_ok[i] = non_fu_en && (src_preg < PRF_IDX_WIDTH'(PRF_NUM)) && (lsu_byp_preg[i] == src_preg);
      lsu_en[i]     = lsu_byp_valid[i] && lsu_tag_ok[i];
    end
  end

  assign fu_en   = src_ok ? fu_sel : '0;
  assign lsu_any = |lsu_en;

  ttg_onehot_mux #(.N(EXU_N),  .W(W)) u_fu_data  (.sel(fu_en),  .data(fu_result),      .out(fu_data));
  ttg_onehot_mux #(.N(LSUB_N), .W(W)) u_lsu_data (.sel(lsu_en), .data(lsu_byp_result), .out(lsu_data));

  // Parallel bypass reduction (priority: fu > lsu > wb > rf; when !any_byp, wb_en==0 -> byp_data_n=='1).
  assign early_fw_data = use_fu ? fu_data : wb_data;
  assign byp_data_n    = ~((lsu_data & {W{lsu_any}}) | (early_fw_data & {W{!lsu_any}}));
  assign any_byp       = use_fu | lsu_any | wb_any;
  assign rf_k_eff      = rf_k_en & {K{!any_byp}};

  // Fused 4-stage inverting RF+bypass merge: AOI22 (bank pair) -> NAND2 (bank 4:1) -> AOI22 (k pair) -> NAND3 (root).
  if ((NBANK == 4) && (K == 4)) begin : g_fused4x4
    logic [W-1:0] bank_grp_data [4];
    logic [W-1:0] kp0_n, kp1_n;
    for (genvar k = 0; k < 4; k++) begin : g_k
      logic [W-1:0] bp0_n, bp1_n;
      assign bp0_n            = ~((rf_bank_data[0 * 4 + k] & {W{b_src_oh[0]}}) |
                                  (rf_bank_data[1 * 4 + k] & {W{b_src_oh[1]}}));
      assign bp1_n            = ~((rf_bank_data[2 * 4 + k] & {W{b_src_oh[2]}}) |
                                  (rf_bank_data[3 * 4 + k] & {W{b_src_oh[3]}}));
      assign bank_grp_data[k] = ~(bp0_n & bp1_n);
    end
    assign kp0_n = ~((bank_grp_data[0] & {W{rf_k_eff[0]}}) | (bank_grp_data[1] & {W{rf_k_eff[1]}}));
    assign kp1_n = ~((bank_grp_data[2] & {W{rf_k_eff[2]}}) | (bank_grp_data[3] & {W{rf_k_eff[3]}}));
    assign rdata = ~(kp0_n & kp1_n & byp_data_n);
  end else begin : g_gen_rf
    logic [W-1:0] bank_grp_data [K];
    logic [W-1:0] rf_data;
    for (genvar k = 0; k < K; k++) begin : g_rf_grp
      logic [W-1:0] grp_in [NBANK];
      for (genvar b = 0; b < NBANK; b++) begin : g_b
        assign grp_in[b] = rf_bank_data[b * K + k];
      end
      ttg_onehot_mux #(.N(NBANK), .W(W)) u_rf_bank (.sel(b_src_oh), .data(grp_in), .out(bank_grp_data[k]));
    end
    ttg_onehot_mux #(.N(K), .W(W)) u_rf_data (.sel(rf_k_eff), .data(bank_grp_data), .out(rf_data));
    assign rdata = any_byp ? ~byp_data_n : rf_data;
  end

`ifndef SYNTHESIS
  always_comb begin
    if (!any_byp) begin
      assert (byp_data_n == {W{1'b1}})
        else $error("prf_bypass: byp_data_n=%h not all-1 when !any_byp", byp_data_n);
    end
    if (|rf_sel) begin
      assert ($onehot(b_src_oh));
      for (int k = 0; k < K; k++) begin
        assert (rf_k_sel[k] == rf_sel[int'(src_preg[BANK_W-1:0]) * K + k])
          else $error("prf_bypass: rf_sel bank mismatch preg=%0d rf_sel=%b", src_preg, rf_sel);
      end
    end
  end
`endif

endmodule

`default_nettype wire
