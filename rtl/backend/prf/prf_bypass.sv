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
  logic [W-1:0]      bank_grp_data [K];
  logic [K-1:0]      rf_k_sel;
  logic [W-1:0]      rf_data;
  logic [W-1:0]      wb_data;
  logic [W-1:0]      fu_data;
  logic [LSUB_N-1:0] lsu_hits;
  logic [LSUB_N-1:0] lsu_en;
  logic [EXU_N-1:0]  fu_en;
  logic [W-1:0]      lsu_data;
  logic [W-1:0]      early_data;
  logic [W-1:0]      non_fu_data;
  logic              src_ok, use_fu, early_en;

  // Two-stage banked RF read mux: t=0 src_preg[1:0] picks 1 bank per read port k (4 x 4:1),
  // leaving only a single 4:1 k-select mux driven by collapsed rf_k_sel from prf_bank_arb.
  for (genvar b = 0; b < NBANK; b++) begin : g_b_oh
    assign b_src_oh[b] = (src_preg[BANK_W-1:0] == BANK_W'(b));
  end
  for (genvar k = 0; k < K; k++) begin : g_rf_grp
    logic [W-1:0]     grp_in [NBANK];
    logic [NBANK-1:0] k_b_sel;
    for (genvar b = 0; b < NBANK; b++) begin : g_b
      assign grp_in[b]  = rf_bank_data[b * K + k];
      assign k_b_sel[b] = rf_sel[b * K + k];
    end
    ttg_onehot_mux #(.N(NBANK), .W(W)) u_rf_bank (.sel(b_src_oh), .data(grp_in), .out(bank_grp_data[k]));
    assign rf_k_sel[k] = |k_b_sel;
  end

  ttg_onehot_mux #(.N(K),     .W(W)) u_rf_data (.sel(rf_k_sel), .data(bank_grp_data), .out(rf_data));
  ttg_onehot_mux #(.N(WBL),   .W(W)) u_wb_data (.sel(wb_hits),  .data(wb_result),     .out(wb_data));

  assign src_ok = src_en && (src_preg != '0);
  assign use_fu = |fu_sel;

  always_comb begin
    for (int i = 0; i < LSUB_N; i++) lsu_hits[i] = lsu_byp_valid[i] && (lsu_byp_preg[i] == src_preg);
  end

  // Keep both late external bypass buses (exe2prf ~0.87..0.97 ns, lsu_byp_result ~0.85..0.87 ns)
  // in flat, independent balanced one-hot OR trees outside the wb_data/rf_data mux so neither
  // merges into a deep ripple chain; fu_data enters the final OR2 directly as the latest source.
  assign fu_en    = src_ok ? fu_sel : '0;
  assign lsu_en   = (src_ok && !use_fu) ? lsu_hits : '0;
  assign early_en = src_ok && !use_fu && !(|lsu_hits);

  ttg_onehot_mux #(.N(EXU_N),  .W(W)) u_fu_data  (.sel(fu_en),  .data(fu_result),      .out(fu_data));
  ttg_onehot_mux #(.N(LSUB_N), .W(W)) u_lsu_data (.sel(lsu_en), .data(lsu_byp_result), .out(lsu_data));

  assign early_data  = (|wb_hits) ? wb_data : rf_data;
  assign non_fu_data = lsu_data | (early_en ? early_data : '0);
  assign rdata       = fu_data | non_fu_data;

`ifndef SYNTHESIS
  always_comb begin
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
