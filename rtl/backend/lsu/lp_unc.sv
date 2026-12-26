// Ref: back-end/Lsu/RealLsuPipe.cpp  RealLsu (uncached_unit: comb_mmio_in_p / comb_stlf_p / comb_flush_p / comb_lsu2
`default_nettype none

// The uncached unit holds the one outstanding MMIO request.  Value chain of a cycle:
//   MMIO response clears it (valid_post_resp) -> an MMIO load takes it (P9) -> rob flush / mispredict kill (P11)
//   -> the head MMIO store takes it (P13).
module lp_unc
  import ttg_cfg_pkg::*;
  import lp_pkg::*;
(
  input  logic                clk,
  input  logic                rst_n,
  input  logic                resp_fire,         // peripheral response && unit valid
  output logic                valid_q,
  output logic                is_load_q,
  output logic                is_amo_q,
  output logic [SQW-1:0]      idx_q,             // LDQ index for a load, STQ index for a store
  output logic [PA_BITS-1:0]  addr_q,
  output logic [XLEN_BITS-1:0] wdata_q,
  output logic [2:0]          func3_q,
  output logic                valid_post_resp,   // after the response (value seen by the MMIO load issue)
  input  logic                ld_set,
  input  logic                ld_is_amo,
  input  logic [PA_BITS-1:0]  ld_addr,
  input  logic [2:0]          ld_func3,
  input  logic [SQW-1:0]      ld_idx,
  input  logic                flush,
  input  logic                mispred,
  input  logic [LQ-1:0]       ld_empty,          // LDQ entry empty after P11
  input  logic [SQ-1:0]       st_mmw,            // STQ entry on the MMIO bus
  input  logic [SQ-1:0]       alive_flushed,     // inside the window after the rob-flush step
  input  logic [SQ-1:0]       alive_final,       // inside the window after the mispredict step
  input  logic                st_set,
  input  logic [PA_BITS-1:0]  st_addr,
  input  logic [XLEN_BITS-1:0]         st_wdata,
  input  logic [2:0]          st_func3,
  input  logic [SQW-1:0]      st_idx
);

  logic               v2, is_load2, is_amo2, v_flush, v_kill, valid_pre_st;
  logic [PA_BITS-1:0] addr2;
  logic [2:0]         func32;
  logic [SQW-1:0]     idx2;
  logic               valid_d, is_load_d, is_amo_d;     // next register values
  logic [PA_BITS-1:0] addr_d;
  logic [XLEN_BITS-1:0] wdata_d;
  logic [2:0]  func3_d;

  assign valid_post_resp = valid_q && !resp_fire;
  assign v2       = valid_post_resp || ld_set;
  assign is_load2 = ld_set ? 1'b1 : is_load_q;
  assign is_amo2  = ld_set ? ld_is_amo : (valid_post_resp ? is_amo_q : 1'b0);
  assign addr2    = ld_set ? ld_addr : addr_q;
  assign func32   = ld_set ? ld_func3 : func3_q;
  assign idx2     = ld_set ? ld_idx : idx_q;

  // rob flush keeps only a store that is still in the committed window and waits for its MMIO response;
  // mispred never kills serialized lp_amo MMIO reads (only rb_flush does).
  assign v_flush = flush ? (v2 && !is_load2 && alive_flushed[idx2] && st_mmw[idx2]) : v2;
  assign v_kill  = mispred && v_flush && (is_load2 ? (!is_amo2 && ld_empty[idx2[LQW-1:0]]) : !alive_final[idx2]);
  assign valid_pre_st = v_flush && !v_kill;

  assign valid_d   = valid_pre_st || st_set;
  assign is_load_d = st_set ? 1'b0 : is_load2;
  assign is_amo_d  = st_set ? 1'b0 : (valid_pre_st ? is_amo2 : 1'b0);
  assign addr_d    = st_set ? st_addr : addr2;
  assign wdata_d   = st_set ? st_wdata : wdata_q;
  assign func3_d   = st_set ? st_func3 : func32;

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      valid_q  <= 1'b0;
      is_amo_q <= 1'b0;
    end else begin
      valid_q  <= valid_d;
      is_amo_q <= is_amo_d;
    end
    if (ld_set || st_set) begin
      is_load_q <= is_load_d;
      addr_q    <= addr_d;
      wdata_q   <= wdata_d;
      func3_q   <= func3_d;
      idx_q     <= st_set ? st_idx : idx2;
    end
  end

endmodule

`default_nettype wire
