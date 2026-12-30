// Ref: front-end/front_top.cpp  FrontChecker::comb (log-depth parallel PdInfo: up to 1 history symbol & 1 RAS op)
`default_nettype none

module front_pd_info import ttg_cfg_pkg::*; import front_pkg::*; import bpu_pkg::*; import bpu_stage_pkg::*; (
  input  logic                    clk,
  input  logic                    rst_n,
  input  logic                    checked,
  input  logic                    flush,
  input  logic [XLEN_BITS-1:0]    slot_pc    [FETCH_WIDTH],
  input  logic [FETCH_WIDTH-1:0]  is_rvc,
  input  logic [KIND_W-1:0]       kind       [FETCH_WIDTH],   // BR_* (predecode_lane; NONCTL on a faulting slot)
  input  logic [FETCH_WIDTH-1:0]  inst_valid,
  input  logic [1:0]              ptype      [FETCH_WIDTH],
  input  logic [FETCH_WIDTH-1:0]  dir_corrected,
  input  logic [FETCH_WIDTH-1:0]  predict_dir,
  output logic                    pd_valid,
  output logic                    pd_flush,
  output logic                    pd_hn,
  output logic [HSYM_W-1:0]       pd_hbits,
  output logic [1:0]              pd_ras_op,
  output logic [XLEN_BITS-1:0]    pd_ras_val,
  output logic                    pd_nb_valid,
  output logic [XLEN_BITS-1:0]    pd_nb_pc
);

  // ---- False-branch detection (parallel ttg_first_set; gate late flush after u_nb / u_nb_pc) ----
  logic [FETCH_WIDTH-1:0] nb_req, nb_oh;
  logic                   nb_any, nb_flush;
  logic [XLEN_BITS-1:0]   nb_pc_sel, nb_pc_d;

  always_comb begin
    for (int i = 0; i < FETCH_WIDTH; i++)
      nb_req[i] = inst_valid[i] && predict_dir[i] && (ptype[i] == PREDECODE_NON_BRANCH);
  end
  ttg_first_set #(.N(FETCH_WIDTH)) u_nb (.req(nb_req), .onehot(nb_oh), .any(nb_any));
  ttg_onehot_mux #(.N(FETCH_WIDTH), .W(XLEN_BITS)) u_nb_pc (.sel(nb_oh), .data(slot_pc), .out(nb_pc_sel));

  assign nb_flush = flush && nb_any;
  assign nb_pc_d  = nb_flush ? nb_pc_sel : '0;

  // ---- Parallel per-lane symbol & RAS op, then the first taken control lane (ttg_first_set) ----
  logic [FETCH_WIDTH-1:0] ctrl_tk, tk1_oh;
  logic                   tk1_any;
  logic [HSYM_W-1:0]      lane_sym  [FETCH_WIDTH];
  logic [1:0]             lane_rop  [FETCH_WIDTH];
  logic [XLEN_BITS-1:0]   lane_rval [FETCH_WIDTH];

  always_comb begin
    logic [XLEN_BITS-7:0] base_hi, base_hi_p1;
    // P1-7: share a single 58b high-word +1 incrementer across all 16 lanes (-15 x 58b adders):
    //   slot_pc[i] <= slot_pc[0] + 32, so slot_pc[i] + 4 <= H*64 + 63 + 36 = H*64 + 99 < (H+2)*64.
    base_hi    = slot_pc[0][XLEN_BITS-1:6];
    base_hi_p1 = base_hi + (XLEN_BITS - 6)'(1);
    for (int i = 0; i < FETCH_WIDTH; i++) begin
      logic [6:0] sum7;
      logic       use_p1;
      // Do not gate ctrl_tk with late flush; gate tk1_any after u_tk / u_sym1 / u_rop1 / u_rval1
      ctrl_tk[i]   = inst_valid[i] && (ptype[i] != PREDECODE_NON_BRANCH) && dir_corrected[i];
      lane_sym[i]  = hsym_of(slot_pc[i]);
      lane_rop[i]  = 2'd0;
      lane_rval[i] = '0;
      sum7         = {1'b0, slot_pc[i][5:0]} + (is_rvc[i] ? 7'd2 : 7'd4);
      use_p1       = (slot_pc[i][6] != base_hi[0]) || sum7[6];
      // a call pushes its return address, a return pops (an indirect call is not a RAS op here)
      if (kind[i] == BR_CALL) begin
        lane_rop[i]  = 2'd1;
        lane_rval[i] = {use_p1 ? base_hi_p1 : base_hi, sum7[5:0]};
      end else if (kind[i] == BR_RET) begin
        lane_rop[i] = 2'd2;
      end
    end
  end

  ttg_first_set #(.N(FETCH_WIDTH)) u_tk (.req(ctrl_tk), .onehot(tk1_oh), .any(tk1_any));

  logic [HSYM_W-1:0]    sym1;
  logic [1:0]           rop1, ras_op_d;
  logic [XLEN_BITS-1:0] rval1, ras_val_d;

  ttg_onehot_mux #(.N(FETCH_WIDTH), .W(HSYM_W))    u_sym1  (.sel(tk1_oh), .data(lane_sym),  .out(sym1));
  ttg_onehot_mux #(.N(FETCH_WIDTH), .W(2))         u_rop1  (.sel(tk1_oh), .data(lane_rop),  .out(rop1));
  ttg_onehot_mux #(.N(FETCH_WIDTH), .W(XLEN_BITS)) u_rval1 (.sel(tk1_oh), .data(lane_rval), .out(rval1));

  logic tk1_flush;
  assign tk1_flush = flush && tk1_any;

  always_comb begin
    ras_op_d  = 2'd0;
    ras_val_d = '0;
    if (tk1_flush && (rop1 != 2'd0)) begin
      ras_op_d  = rop1;
      ras_val_d = rval1;
    end
  end

  logic                 pd_valid_q, pd_flush_q, pd_nb_valid_q, pd_hn_q;
  logic [1:0]           pd_ras_op_q;
  logic [HSYM_W-1:0]    pd_hbits_q;
  logic [XLEN_BITS-1:0] pd_ras_val_q, pd_nb_pc_q;

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      pd_valid_q    <= 1'b0;
      pd_flush_q    <= 1'b0;
      pd_hn_q       <= 1'b0;
      pd_hbits_q    <= '0;
      pd_ras_op_q   <= 2'd0;
      pd_ras_val_q  <= '0;
      pd_nb_valid_q <= 1'b0;
      pd_nb_pc_q    <= '0;
    end else begin
      pd_valid_q    <= checked;
      pd_flush_q    <= flush;
      pd_hn_q       <= tk1_flush;
      pd_hbits_q    <= tk1_flush ? sym1 : '0;
      pd_ras_op_q   <= ras_op_d;
      pd_ras_val_q  <= ras_val_d;
      pd_nb_valid_q <= nb_flush;
      pd_nb_pc_q    <= nb_pc_d;
    end
  end

  assign pd_valid    = pd_valid_q;
  assign pd_flush    = pd_flush_q;
  assign pd_hn       = pd_hn_q;
  assign pd_hbits    = pd_hbits_q;
  assign pd_ras_op   = pd_ras_op_q;
  assign pd_ras_val  = pd_ras_val_q;
  assign pd_nb_valid = pd_nb_valid_q;
  assign pd_nb_pc    = pd_nb_pc_q;

`ifndef SYNTHESIS
  for (genvar i = 0; i < FETCH_WIDTH; i++) begin : g_pd_rval_chk
    assert property (@(posedge clk) disable iff (!rst_n)
      !(checked && inst_valid[i] && (kind[i] == BR_CALL)) ||
      (lane_rval[i] === (slot_pc[i] + (is_rvc[i] ? XLEN_BITS'(2) : XLEN_BITS'(4)))));
  end
`endif

endmodule

`default_nettype wire
