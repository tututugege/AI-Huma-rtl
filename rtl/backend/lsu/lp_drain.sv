// Ref: back-end/Lsu/LsuPipeRequests.cpp  RealLsu::lsu2dcache_stq (MMIO head store + 4x64B Micro-WCB drain/enq)
`default_nettype none

// Committed-store drain of the staged LSU (Opt-4B): committed cacheable stores coalesce into the post-commit
// 4x64B Micro-WCB (lp_wcb) and retire atomically from STQ via enq_pop. The head store, when MMIO, takes the
// uncached unit.
module lp_drain
  import ttg_cfg_pkg::*;
  import lp_pkg::*;
(
  input  logic                   clk,
  input  logic                   rst_n,
  input  logic [15:0]            eff_asid,
  input  lp_stq_t                sq [SQ],
  input  logic [SQ-1:0]          d_elig,
  input  logic [SQ-1:0]          win13,
  input  logic [SQW-1:0]         head_q,
  input  logic [SQ-1:0]          head_oh_q,
  input  logic [NST_DC-1:0]      retry_busy,
  input  logic                   unc_busy,
  input  logic [NST_DC-1:0]      dcs_valid,
  input  logic [31:0]            dcs_req_id  [NST_DC],
  input  logic [1:0]             dcs_replay  [NST_DC],
  input  logic                   fill_v,
  input  logic [LINEW-1:0]       fill_line,
  output logic [WCB_ENQ_W-1:0]   enq_pop,
  output logic [SQ-1:0]          dr_mmio,
  output logic [NST_DC-1:0]      req_valid,
  output logic [PA_BITS-1:0]     req_addr    [NST_DC],
  output logic [1:0]             req_vcolor  [NST_DC],
  output logic [DST_DATA_W-1:0]  req_data    [NST_DC],
  output logic [DST_STRB_W-1:0]  req_strb    [NST_DC],
  output logic [SQW-1:0]         req_id      [NST_DC],
  output logic [UTAGW-1:0]       req_utag    [NST_DC],
  output logic [NST_DC-1:0]      req_utag_v,
  output logic [NWCB-1:0]        wcb_valid,
  output logic [LINEW-1:0]       wcb_line    [NWCB],
  output logic [DST_STRB_W-1:0]  wcb_bmask   [NWCB],
  output logic [DST_DATA_W-1:0]  wcb_data    [NWCB],
  output logic                   wcb_any_valid,
  output logic [NWCB-1:0]        wcb_drain_hit_mask,
  output lp_wcb_prev_t           wcb_drain_prev,
  output logic                   st_set,
  output logic [PA_BITS-1:0]     st_addr,
  output logic [XLEN_BITS-1:0]   st_wdata,
  output logic [2:0]             st_func3,
  output logic [SQW-1:0]         st_idx
);

  lp_wcb u_wcb (
    .clk(clk), .rst_n(rst_n), .eff_asid(eff_asid),
    .sq(sq), .win13(win13), .head_q(head_q), .head_oh_q(head_oh_q),
    .retry_busy(retry_busy),
    .dcs_valid(dcs_valid), .dcs_req_id(dcs_req_id), .dcs_replay(dcs_replay),
    .fill_v(fill_v), .fill_line(fill_line),
    .enq_pop(enq_pop),
    .req_valid(req_valid), .req_addr(req_addr), .req_vcolor(req_vcolor),
    .req_data(req_data), .req_strb(req_strb), .req_id(req_id),
    .req_utag(req_utag), .req_utag_v(req_utag_v),
    .wcb_valid(wcb_valid), .wcb_line(wcb_line), .wcb_bmask(wcb_bmask), .wcb_data(wcb_data),
    .wcb_any_valid(wcb_any_valid), .wcb_drain_hit_mask(wcb_drain_hit_mask), .wcb_drain_prev(wcb_drain_prev)
  );

  // ---- MMIO store: only the head, uncached unit free ----
  always_comb begin
    dr_mmio = '0;
    st_set = d_elig[head_q] && sq[head_q].mmio && !unc_busy;
    dr_mmio[head_q] = st_set;
    st_addr = sq[head_q].paddr;
    st_wdata = sq[head_q].data;
    st_func3 = sq[head_q].func3;
    st_idx = head_q;
  end

endmodule

`default_nettype wire
