// Formal CEC miter for Wave 10 H1 rtl/frontend/icache/icache_fdip.sv
// Proves exact 0-cycle bit-equivalence of Stage 2 queue next-states (qh_d, qn_d, q_va_d[0..7])
// across ALL unconstrained FF states and inputs against frozen pre-H1 behavioral reference.
`default_nettype none

module cec_w10_icache_fdip
  import ttg_cfg_pkg::*;
  import icache_pkg::*;
(
  input  logic                    clk,
  input  logic                    rst_n,
  input  logic                    refetch,
  input  logic                    fence_i,
  input  logic                    demand_mem_req_step0,
  input  logic                    demand_dc_busy,
  input  logic                    demand_miss_txv,
  input  logic [PA_LINE_BITS-1:0] demand_miss_line,
  input  logic                    demand_tw_we,
  input  logic                    demand_idle_req,
  input  logic                    mem_req_accepted,
  input  logic [IC_TXID_W-1:0]    mem_req_accepted_id,
  input  logic                    mem_resp_valid,
  input  logic [IC_TXID_W-1:0]    mem_resp_id,
  input  logic [IC_LINE_W-1:0]    mem_resp_line,
  input  logic                    dc_resp_valid,
  input  logic                    dc_resp_retry,
  input  logic                    dc_resp_miss,
  input  logic                    peek_ok,
  input  logic [PA_BITS-1:0]      peek_paddr,
  input  logic                    arr_peek_rd_gnt,
  input  logic                    arr_peek_hit,
  input  logic                    arr_fb_rd_gnt,
  input  logic                    arr_fb_hit,
  input  logic                    b_miss_en,
  input  logic [XLEN_BITS-1:0]    b_miss_va,
  input  logic                    s2_en,
  input  logic [XLEN_BITS-1:0]    s2_va,
  input  logic                    s2_clear,
  output logic                    trigger
);
  (* keep *) logic assume_ok;

  localparam int FDIP_Q    = 8;
  localparam int FDIP_QP_W = $clog2(FDIP_Q);
  localparam int FDIP_QN_W = $clog2(FDIP_Q + 1);
  localparam int VA_BITS   = 39;
  localparam int LINE_W    = VA_BITS - IC_OFF_W;

  logic                    fdip_probe_busy, fdip_fb_busy, fdip_dc_req_valid;
  logic [PA_BITS-1:0]      fdip_dc_req_addr;
  logic [XLEN_BITS-1:0]    peek_vaddr;
  logic                    arr_peek_rd_req, arr_peek_cmp_en, arr_fb_rd_req, arr_fb_cmp_en;
  logic [IC_IDX_W-1:0]     arr_peek_rd_index, arr_peek_index;
  logic [IC_TAG_W-1:0]     arr_peek_tag;
  logic                    fdip_acc, fdip_rsp, fdip_rsp_raw, fdip_busy_req, fdip_req_valid, fdip_fill_we;
  logic [PA_BITS-1:0]      fdip_req_addr;
  logic [IC_TXID_W-1:0]    fdip_req_id;
  logic [IC_IDX_W-1:0]     fdip_fill_index;
  logic [IC_TAG_W-1:0]     fdip_fill_tag;
  logic [IC_LINE_W-1:0]    fdip_fill_line;

  icache_fdip u_dut (
    .clk, .rst_n, .refetch, .fence_i,
    .demand_mem_req_step0, .demand_dc_busy, .demand_miss_txv, .demand_miss_line,
    .demand_tw_we, .demand_idle_req,
    .mem_req_accepted, .mem_req_accepted_id, .mem_resp_valid, .mem_resp_id, .mem_resp_line,
    .dc_resp_valid, .dc_resp_retry, .dc_resp_miss,
    .fdip_probe_busy, .fdip_fb_busy, .fdip_dc_req_valid, .fdip_dc_req_addr,
    .peek_vaddr, .peek_ok, .peek_paddr,
    .arr_peek_rd_req, .arr_peek_rd_index, .arr_peek_rd_gnt,
    .arr_peek_cmp_en, .arr_peek_index, .arr_peek_tag, .arr_peek_hit,
    .arr_fb_rd_req, .arr_fb_rd_gnt, .arr_fb_cmp_en, .arr_fb_hit,
    .b_miss_en, .b_miss_va, .s2_en, .s2_va, .s2_clear,
    .fdip_acc, .fdip_rsp, .fdip_rsp_raw, .fdip_busy_req,
    .fdip_req_valid, .fdip_req_addr, .fdip_req_id,
    .fdip_fill_we, .fdip_fill_index, .fdip_fill_tag, .fdip_fill_line
  );

  // Frozen pre-H1 behavioral reference for Stage 1b/2 queue next-state
  logic [LINE_W-1:0]    ref_q_va_d [FDIP_Q];
  logic [FDIP_QP_W-1:0] ref_qh_d;
  logic [FDIP_QN_W-1:0] ref_qn_d;

  always_comb begin
    logic [LINE_W-1:0]    q_tmp [FDIP_Q];
    logic [FDIP_QP_W-1:0] qh_tmp, idx_tmp;
    logic [FDIP_QN_W-1:0] qn_tmp;
    logic                 dup_tmp;
    logic [LINE_W-1:0]    lva_bm, lva_s2;

    for (int k = 0; k < FDIP_Q; k++) q_tmp[k] = u_dut.q_va_q[k];
    qh_tmp = fence_i ? '0 : u_dut.qh_q;
    qn_tmp = fence_i ? '0 : u_dut.qn_q;
    if (arr_peek_rd_gnt) begin
      qh_tmp = qh_tmp + FDIP_QP_W'(1);
      qn_tmp = qn_tmp - FDIP_QN_W'(1);
    end
    lva_bm  = b_miss_va[VA_BITS-1:IC_OFF_W];
    lva_s2  = s2_va[VA_BITS-1:IC_OFF_W];
    dup_tmp = 1'b0;
    idx_tmp = '0;
    if (b_miss_en) begin
      for (int k = 0; k < FDIP_Q; k++) begin
        idx_tmp = FDIP_QP_W'(k) - qh_tmp;
        if ((FDIP_QN_W'(idx_tmp) < qn_tmp) && (q_tmp[k] == lva_bm)) dup_tmp = 1'b1;
      end
      if (!dup_tmp) begin
        if (qn_tmp >= FDIP_QN_W'(FDIP_Q)) begin
          qh_tmp = qh_tmp + FDIP_QP_W'(1);
          qn_tmp = qn_tmp - FDIP_QN_W'(1);
        end
        q_tmp[qh_tmp + FDIP_QP_W'(qn_tmp[FDIP_QP_W-1:0])] = lva_bm;
        qn_tmp = qn_tmp + FDIP_QN_W'(1);
      end
    end
    if (s2_clear) begin
      qh_tmp = '0;
      qn_tmp = '0;
    end
    if (s2_en) begin
      dup_tmp = 1'b0;
      for (int k = 0; k < FDIP_Q; k++) begin
        idx_tmp = FDIP_QP_W'(k) - qh_tmp;
        if ((FDIP_QN_W'(idx_tmp) < qn_tmp) && (q_tmp[k] == lva_s2)) dup_tmp = 1'b1;
      end
      if (!dup_tmp) begin
        if (qn_tmp >= FDIP_QN_W'(FDIP_Q)) begin
          qh_tmp = qh_tmp + FDIP_QP_W'(1);
          qn_tmp = qn_tmp - FDIP_QN_W'(1);
        end
        q_tmp[qh_tmp + FDIP_QP_W'(qn_tmp[FDIP_QP_W-1:0])] = lva_s2;
        qn_tmp = qn_tmp + FDIP_QN_W'(1);
      end
    end
    for (int k = 0; k < FDIP_Q; k++) ref_q_va_d[k] = q_tmp[k];
    ref_qh_d = qh_tmp;
    ref_qn_d = qn_tmp;
  end

  logic [FDIP_Q-1:0] q_diff;
  for (genvar k = 0; k < FDIP_Q; k++) begin : g_cmp
    assign q_diff[k] = (u_dut.q_va_d[k] != ref_q_va_d[k]);
  end

  assign assume_ok = 1'b1;
  assign trigger   = assume_ok && (
                       (u_dut.qh_d != ref_qh_d) ||
                       (u_dut.qn_d != ref_qn_d) ||
                       (|q_diff)
                     );
endmodule

`default_nettype wire
