// Ref: back-end/Lsu/RealLsuPipe.cpp  RealLsu (PL3 register, comb_lsu2exe_p step 1)
`default_nettype none

// L3 register of the staged LSU (always present; it was bit 0 of the removed LP_L2 switch).
// The direct completion decided at L2 (forward / page fault / DCache hit)
// is registered; the write-back port allocation, the LDQ free and the reservation update run one cycle later from
// registers only.  A load killed in between is dropped by the state check (its LDQ entry is no longer WB3).
module lp_l3
  import ttg_cfg_pkg::*;
  import lp_pkg::*;
#(
  parameter bit USE_PRE_LIVE = 1'b0
) (
  input  logic                clk,
  input  logic                rst_n,
  input  logic [NLD-1:0]      wbd_v,
`ifdef VERILATOR
  input  logic [NLD-1:0]      wbd_kill = '0,
`else
  input  logic [NLD-1:0]      wbd_kill,
`endif
  input  logic [LQW-1:0]      wbd_idx [NLD],
  input  logic [NLD-1:0]      wbd_hasdata,
  input  logic [XLEN_BITS-1:0]         wbd_data [NLD],
  input  logic [NLD-1:0]      wbd_is_fp,
  input  logic [PRFW-1:0]     wbd_dest [NLD],
  input  logic [NLD-1:0]      wbd_dest_en,
  /* verilator lint_off UNUSEDSIGNAL */  // wb3_st is checked by SVA when USE_PRE_LIVE=1
  input  logic [LQ-1:0]       wb3_st,
  /* verilator lint_on UNUSEDSIGNAL */
  output logic [NLD-1:0]      wbw_v,
  output logic [LQW-1:0]      wbw_idx [NLD],
  output logic [NLD-1:0]      wbw_hd,
  output logic [XLEN_BITS-1:0]         wbw_data [NLD],
  output logic [NLD-1:0]      wbw_is_fp,
  output logic [1:0]          wbw_fp_bank [NLD],
  output logic [PRFW-1:0]     wbw_dest [NLD],
  output logic [NLD-1:0]      wbw_dest_en
);

  logic [NLD-1:0]  l3_v_q;
  logic [LQW-1:0]  l3_idx_q [NLD];
  logic [NLD-1:0]  l3_hd_q;
  logic [XLEN_BITS-1:0]     l3_data_q [NLD];
  logic [NLD-1:0]  l3_is_fp_q;
  logic [PRFW-1:0] l3_dest_q [NLD];
  logic [NLD-1:0]  l3_dest_en_q;

  if (!USE_PRE_LIVE) begin : g_unused_wbd_kill
    logic unused_wk;
    assign unused_wk = ^wbd_kill;
  end

  always_ff @(posedge clk) begin
    if (!rst_n) l3_v_q <= '0;
    else        l3_v_q <= USE_PRE_LIVE ? (wbd_v & ~wbd_kill) : wbd_v;
    for (int p = 0; p < NLD; p++) begin
      l3_idx_q[p]  <= wbd_idx[p];
      l3_data_q[p] <= wbd_data[p];
      l3_dest_q[p] <= wbd_dest[p];
    end
    l3_hd_q      <= wbd_hasdata;
    l3_is_fp_q   <= wbd_is_fp;
    l3_dest_en_q <= wbd_dest_en;
  end

  always_comb begin
    for (int p = 0; p < NLD; p++) begin
      wbw_v[p]       = USE_PRE_LIVE ? l3_v_q[p] : (l3_v_q[p] && wb3_st[l3_idx_q[p]]);
      wbw_idx[p]     = l3_idx_q[p];
      wbw_hd[p]      = l3_hd_q[p];
      wbw_data[p]    = l3_data_q[p];
      wbw_is_fp[p]   = l3_is_fp_q[p];
      wbw_fp_bank[p] = l3_dest_q[p][1:0];
      wbw_dest[p]    = l3_dest_q[p];
      wbw_dest_en[p] = l3_dest_en_q[p];
    end
  end

`ifndef SYNTHESIS
  logic [NLD-1:0] l3_raw_v_q;
  always_ff @(posedge clk) begin
    if (!rst_n) l3_raw_v_q <= '0;
    else        l3_raw_v_q <= wbd_v;
  end
  for (genvar p = 0; p < NLD; p++) begin : g_l3_live_sva
    assert property (@(posedge clk) disable iff (!rst_n)
      USE_PRE_LIVE |-> (l3_v_q[p] == (l3_raw_v_q[p] && wb3_st[l3_idx_q[p]])))
      else $error("[lp_l3] W10-T2 port %0d: l3_v_q=%b != l3_raw_v_q&&wb3_st=%b (idx=%0d)",
                  p, l3_v_q[p], l3_raw_v_q[p] && wb3_st[l3_idx_q[p]], l3_idx_q[p]);
  end
`endif

endmodule

`default_nettype wire
