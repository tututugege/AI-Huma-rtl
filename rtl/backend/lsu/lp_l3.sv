// Ref: back-end/Lsu/LsuPipeWriteback.cpp  RealLsu (PL3 register + A1-v2 Cycle-3 extract_data & verify metadata)
`default_nettype none

// L3 register of the staged LSU (Wave 9 T1/T8 + A1-v2 + W12):
//   - Pre-registers `l3_is_fp_q`, `l3_is_int_q`, `l3_dest_q`, `l3_dest_en_q`, `l3_rob_idx_q`, `l3_rob_flag_q`,
//     `l3_ma_q`, `l3_lrsc_q` (eliminates 4x24:1 g_l3_mux in lp_wb!) and latch-kills `l3_v_q` on `!wbd_kill`.
//   - Latches raw 64b DCache word (`l3_raw_q`/`l3_off_q`/`l3_f3_q`) and runs `extract_data` in Cycle 3 Track 1.
//   - Pre-registers 5b `l3_lh5_q = s3a_ppn_h5(wbd_paddr[PA_BITS-1:12])` for 0-gate Cycle-3 Sv39 synonym verify.
module lp_l3
  import ttg_cfg_pkg::*;
  import lp_pkg::*;
(
  input  logic                clk,
  input  logic                rst_n,
  input  logic [NLD-1:0]      wbd_v,
  input  logic [NLD-1:0]      wbd_kill,
  input  logic [LQW-1:0]      wbd_idx      [NLD],
  input  logic [EPW-1:0]      wbd_ep       [NLD],
  input  logic [NLD-1:0]      wbd_hasdata,
  input  logic [NLD-1:0]      wbd_raw,          // 1 = raw 64b DCache word, extract_data runs in Cycle 3
  input  logic [OW-1:0]       wbd_off      [NLD],
  input  logic [2:0]          wbd_f3       [NLD],
  input  logic [XLEN_BITS-1:0] wbd_data    [NLD],
  input  logic [NLD-1:0]      wbd_is_fp,
  input  logic [NLD-1:0]      wbd_is_int,
  input  logic [PRFW-1:0]     wbd_dest     [NLD],
  input  logic [NLD-1:0]      wbd_dest_en,
  input  logic [ROBW-1:0]     wbd_rob_idx  [NLD],
  input  logic [NLD-1:0]      wbd_rob_flag,
  input  logic [NLD-1:0]      wbd_from_dc,      // A1-v2: 1 = speculative 3c DCache load requiring C3 verify
  input  logic [NLD-1:0]      wbd_fp_defer,     // A1-v2: 1 = FP/INT bank throttled in C2 -> L_WBP if C3 verify passes
  input  logic [LQ-1:0]       wbd_idx_oh   [NLD],
  input  logic [NLD-1:0]      wbd_pf,
  input  logic [NLD-1:0]      wbd_ma,
  input  logic [NLD-1:0]      wbd_lrsc,
  input  logic [NLD-1:0]      wbd_pa_v,
  input  logic [NLD-1:0]      wbd_mmio,
  input  logic [PA_BITS-1:0]  wbd_paddr    [NLD],
  input  logic [7:0]          wbd_bmask8   [NLD],
  input  logic [NLD-1:0]      wbd_syn_nopa,
  input  logic [31:0]         wbd_syn_mask [NLD],
  /* verilator lint_off UNUSEDSIGNAL */  // wb3_st is checked by SVA only
  input  logic [LQ-1:0]       wb3_st,
  /* verilator lint_on UNUSEDSIGNAL */
  output logic [NLD-1:0]      wbw_v,
  output logic [LQW-1:0]      wbw_idx      [NLD],
  output logic [LQ-1:0]       wbw_idx_oh   [NLD],
  output logic [EPW-1:0]      wbw_ep       [NLD],
  output logic [NLD-1:0]      wbw_hd,
  output logic [XLEN_BITS-1:0] wbw_data    [NLD],
  output logic [NLD-1:0]      wbw_is_fp,
  output logic [NLD-1:0]      wbw_is_int,
  output logic [1:0]          wbw_fp_bank  [NLD],
  output logic [PRFW-1:0]     wbw_dest     [NLD],
  output logic [NLD-1:0]      wbw_dest_en,
  output logic [NLD-1:0]      wbw_isw,
  output logic [NLD-1:0]      wbw_ish,
  output logic [ROBW-1:0]     wbw_rob_idx  [NLD],
  output logic [NLD-1:0]      wbw_rob_flag,
  output logic [NLD-1:0]      wbw_from_dc,
  output logic [NLD-1:0]      wbw_fp_defer,
  output logic [NLD-1:0]      wbw_pf,
  output logic [NLD-1:0]      wbw_ma,
  output logic [NLD-1:0]      wbw_lrsc,
  output logic [NLD-1:0]      wbw_pa_v,
  output logic [NLD-1:0]      wbw_mmio,
  output logic [PA_BITS-1:0]  wbw_paddr    [NLD],
  output logic [S3A_PPN_H5W-1:0] wbw_lh5   [NLD],
  output logic [7:0]          wbw_bmask8   [NLD],
  output logic [NLD-1:0]      wbw_syn_nopa,
  output logic [31:0]         wbw_syn_mask [NLD]
);

  logic [NLD-1:0]         l3_v_q, l3_hd_q, l3_raw_q;
  logic [NLD-1:0]         l3_is_fp_q, l3_is_int_q, l3_dest_en_q, l3_rob_flag_q;
  logic [NLD-1:0]         l3_from_dc_q, l3_fp_defer_q, l3_pf_q, l3_ma_q, l3_lrsc_q;
  logic [NLD-1:0]         l3_pa_v_q, l3_mmio_q, l3_syn_nopa_q;
  logic [LQW-1:0]         l3_idx_q      [NLD];
  logic [LQ-1:0]          l3_idx_oh_q   [NLD];
  logic [EPW-1:0]         l3_ep_q       [NLD];
  logic [OW-1:0]          l3_off_q      [NLD];
  logic [2:0]             l3_f3_q       [NLD];
  logic [XLEN_BITS-1:0]   l3_data_q     [NLD];
  logic [PRFW-1:0]        l3_dest_q     [NLD];
  logic [ROBW-1:0]        l3_rob_idx_q  [NLD];
  logic [PA_BITS-1:0]     l3_paddr_q    [NLD];
  logic [S3A_PPN_H5W-1:0] l3_lh5_q      [NLD];
  logic [7:0]             l3_bmask8_q   [NLD];
  logic [31:0]            l3_syn_mask_q [NLD];

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      l3_v_q        <= '0;
      l3_from_dc_q  <= '0;
      l3_fp_defer_q <= '0;
    end else begin
      l3_v_q        <= wbd_v & ~wbd_kill;
      l3_from_dc_q  <= wbd_from_dc;
      l3_fp_defer_q <= wbd_fp_defer;
    end
    for (int p = 0; p < NLD; p++) begin
      l3_idx_q[p]      <= wbd_idx[p];
      l3_idx_oh_q[p]   <= wbd_idx_oh[p];
      l3_ep_q[p]       <= wbd_ep[p];
      l3_off_q[p]      <= wbd_off[p];
      l3_f3_q[p]       <= wbd_f3[p];
      l3_data_q[p]     <= wbd_data[p];
      l3_dest_q[p]     <= wbd_dest[p];
      l3_rob_idx_q[p]  <= wbd_rob_idx[p];
      l3_paddr_q[p]    <= wbd_paddr[p];
      l3_lh5_q[p]      <= s3a_ppn_h5(wbd_paddr[p][PA_BITS-1:12]);
      l3_bmask8_q[p]   <= wbd_bmask8[p];
      l3_syn_mask_q[p] <= wbd_syn_mask[p];
    end
    l3_hd_q       <= wbd_hasdata;
    l3_raw_q      <= wbd_raw;
    l3_is_fp_q    <= wbd_is_fp;
    l3_is_int_q   <= wbd_is_int;
    l3_dest_en_q  <= wbd_dest_en;
    l3_rob_flag_q <= wbd_rob_flag;
    l3_pf_q       <= wbd_pf;
    l3_ma_q       <= wbd_ma;
    l3_lrsc_q     <= wbd_lrsc;
    l3_pa_v_q     <= wbd_pa_v;
    l3_mmio_q     <= wbd_mmio;
    l3_syn_nopa_q <= wbd_syn_nopa;
  end

  always_comb begin
    for (int p = 0; p < NLD; p++) begin
      wbw_v[p]        = l3_v_q[p];
      wbw_idx[p]      = l3_idx_q[p];
      wbw_idx_oh[p]   = l3_idx_oh_q[p];
      wbw_ep[p]       = l3_ep_q[p];
      wbw_hd[p]       = l3_hd_q[p];
      wbw_data[p]     = l3_raw_q[p] ? extract_data(l3_data_q[p], l3_off_q[p], l3_f3_q[p]) : l3_data_q[p];
      wbw_is_fp[p]    = l3_is_fp_q[p];
      wbw_is_int[p]   = l3_is_int_q[p];
      wbw_fp_bank[p]  = l3_dest_q[p][1:0];
      wbw_dest[p]     = l3_dest_q[p];
      wbw_dest_en[p]  = l3_dest_en_q[p];
      wbw_isw[p]      = (l3_f3_q[p][1:0] == 2'd2);
      wbw_ish[p]      = (l3_f3_q[p][1:0] == 2'd1);
      wbw_rob_idx[p]  = l3_rob_idx_q[p];
      wbw_rob_flag[p] = l3_rob_flag_q[p];
      wbw_from_dc[p]  = l3_from_dc_q[p];
      wbw_fp_defer[p] = l3_fp_defer_q[p];
      wbw_pf[p]       = l3_pf_q[p];
      wbw_ma[p]       = l3_ma_q[p];
      wbw_lrsc[p]     = l3_lrsc_q[p];
      wbw_pa_v[p]     = l3_pa_v_q[p];
      wbw_mmio[p]     = l3_mmio_q[p];
      wbw_paddr[p]    = l3_paddr_q[p];
      wbw_lh5[p]      = l3_lh5_q[p];
      wbw_bmask8[p]   = l3_bmask8_q[p];
      wbw_syn_nopa[p] = l3_syn_nopa_q[p];
      wbw_syn_mask[p] = l3_syn_mask_q[p];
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
      l3_v_q[p] == (l3_raw_v_q[p] && wb3_st[l3_idx_q[p]]))
      else $error("[lp_l3] W10-T2 port %0d: l3_v_q=%b != l3_raw_v_q&&wb3_st=%b (idx=%0d)",
                  p, l3_v_q[p], l3_raw_v_q[p] && wb3_st[l3_idx_q[p]], l3_idx_q[p]);
  end
`endif

endmodule

`default_nettype wire
