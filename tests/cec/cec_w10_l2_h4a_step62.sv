// Formal CEC miter for Wave 10 Group B H4a rtl/memsys/l2_cache/l2_cache.sv Step 6.2
// Instantiates the REAL production l2_cache.sv (with lightweight stub banks/prefetchers) and
// proves 100% exhaustive bit-exact equivalence of Step 6.2 parallel hoist + 4-bit monotone prefix
// against the frozen pre-H4a 4-iteration serial loop across ALL symbolic states.
`default_nettype none

// Lightweight stubs for child modules of l2_cache so Yosys/Bitwuzla verifies production l2_cache.sv directly
module l2_bank
  import l2_pkg::*;
  import ttg_sram_pkg::*;
(
  input  logic                     clk,
  input  logic                     rst_n,
  input  logic [SRAM_SWEEP_AW-1:0] rst_sw_addr,
  input  sram_cfg_t                sram_cfg,
  input  logic [L2_BANK_W-1:0]     bank_id_i,
  input  logic                 egress_pop,
  output logic                 rout_valid,
  output l2_rout_t             rout_head,
  input  logic                 dn_ar_hs,
  input  logic [L2_MSHR_W-1:0] dn_ar_hs_slot,
  input  logic                 dn_ar_cur_v,
  input  logic [L2_MSHR_W-1:0] dn_ar_cur_slot,
  input  logic                 dn_r_hs,
  input  logic [L2_MSHR_W-1:0] dn_r_slot,
  input  logic [255:0]         dn_r_data,
  input  logic                 dn_w_last_hs,
  input  logic [L2_VQD_W-1:0]  dn_w_slot,
  input  logic                 dn_w_beat,
  input  logic                 dn_b_hs,
  input  logic [L2_VQD_W-1:0]  dn_b_slot,
  output logic                 ar_cand_v,
  output logic [1:0]           ar_cand_prio,
  output logic [L2_MSHR_W-1:0] ar_cand_slot,
  output logic [L2_PA_W-1:0]   ar_cand_addr,
  output logic                 ar_cand_len,
  output logic                 ar_cand_byp,
  output logic                 aw_cand_v,
  output logic [L2_VQD_W-1:0]  aw_cand_slot,
  output logic [L2_PA_W-1:0]   aw_cand_addr,
  output logic                 aw_cand_len,
  output logic                 aw_cand_byp,
  output logic                 dn_b_is_byp,
  output logic [1:0]           dn_b_master,
  output logic [3:0]           dn_b_up_id,
  output logic [255:0]         dn_w_data,
  output logic [31:0]          dn_w_strb,
  output logic                 pf_s3_trig_v,
  output logic                 pf_s3_trig_pf,
  output logic [L2_LINE_W-1:0] pf_s3_trig_line,
  output logic [11:0]          pf_s3_trig_pch,
  output logic                 pf_s4_trig_v,
  output logic                 pf_s4_trig_pf,
  output logic [L2_LINE_W-1:0] pf_s4_trig_line,
  output logic [11:0]          pf_s4_trig_pch,
  output logic                 pf_fill_v,
  output logic                 pf_fill_pf,
  output logic [L2_LINE_W-1:0] pf_fill_line,
  output logic                 pf_evict_v,
  output logic [L2_LINE_W-1:0] pf_evict_line,
  output logic                 pf_bingo_sent,
  output logic                 pf_q_has_room,
  input  logic                 pf_push_v,
  input  l2_pf_req_t           pf_push_req,
  output logic [2:0]           wr_q_cnt_p,
  output logic [3:0]           ptw_q_cnt_p,
  output logic [3:0]           rd_q_cnt_p,
  input  logic [L2_NW-1:0]     wr_push_v,
  input  l2_wr_req_t           wr_push_req   [L2_NW],
  input  logic                 ptw_push_v,
  input  l2_rd_req_t           ptw_push_req,
  input  logic [L2_NR-1:0]     rd_push_v,
  input  l2_rd_req_t           rd_push_req   [L2_NR]
);
  // Keep bank occupancy counts as genuine state DFFs (exposed as symbolic vars by EVERT_DFF=1)
  logic [2:0] wr_cnt_q;
  logic [3:0] ptw_cnt_q, rd_cnt_q;
  always_ff @(posedge clk) begin
    if (!rst_n) begin
      wr_cnt_q  <= 3'd0;
      ptw_cnt_q <= 4'd0;
      rd_cnt_q  <= 4'd0;
    end else begin
      wr_cnt_q  <= wr_cnt_q  + {2'd0, |wr_push_v};
      ptw_cnt_q <= ptw_cnt_q + {3'd0, ptw_push_v};
      rd_cnt_q  <= rd_cnt_q  + {3'd0, |rd_push_v};
    end
  end
  assign wr_q_cnt_p       = wr_cnt_q;
  assign ptw_q_cnt_p      = ptw_cnt_q;
  assign rd_q_cnt_p       = rd_cnt_q;

  assign rout_valid       = 1'b0;
  assign rout_head        = '0;
  assign ar_cand_v        = 1'b0;
  assign ar_cand_prio     = 2'd0;
  assign ar_cand_slot     = '0;
  assign ar_cand_addr     = '0;
  assign ar_cand_len      = 1'b0;
  assign ar_cand_byp      = 1'b0;
  assign aw_cand_v        = 1'b0;
  assign aw_cand_slot     = '0;
  assign aw_cand_addr     = '0;
  assign aw_cand_len      = 1'b0;
  assign aw_cand_byp      = 1'b0;
  assign dn_b_is_byp      = 1'b0;
  assign dn_b_master      = 2'd0;
  assign dn_b_up_id       = 4'd0;
  assign dn_w_data        = 256'd0;
  assign dn_w_strb        = 32'd0;
  assign pf_s3_trig_v     = 1'b0;
  assign pf_s3_trig_pf    = 1'b0;
  assign pf_s3_trig_line  = '0;
  assign pf_s3_trig_pch   = 12'd0;
  assign pf_s4_trig_v     = 1'b0;
  assign pf_s4_trig_pf    = 1'b0;
  assign pf_s4_trig_line  = '0;
  assign pf_s4_trig_pch   = 12'd0;
  assign pf_fill_v        = 1'b0;
  assign pf_fill_pf       = 1'b0;
  assign pf_fill_line     = '0;
  assign pf_evict_v       = 1'b0;
  assign pf_evict_line    = '0;
  assign pf_bingo_sent    = 1'b0;
  assign pf_q_has_room    = 1'b0;
endmodule

module l2_bop
  import l2_pkg::*;
(
  input  logic                 clk,
  input  logic                 rst_n,
  input  logic                 pop_head,
  input  logic                 fill_v,
  input  logic                 fill_pf,
  input  logic [L2_LINE_W-1:0] fill_line,
  input  logic                 trig_v,
  input  logic [L2_LINE_W-1:0] trig_line,
  output logic                 q_empty,
  output logic [L2_LINE_W-1:0] q_head_line
);
  assign q_empty     = 1'b1;
  assign q_head_line = '0;
endmodule

module l2_bingo
  import l2_pkg::*;
  import ttg_sram_pkg::*;
(
  input  logic                     clk,
  input  logic                     rst_n,
  input  logic [SRAM_SWEEP_AW-1:0] rst_sw_addr,
  input  sram_cfg_t                sram_cfg,
  input  logic                 pop_head,
  input  logic                 pf_sent,
  input  logic                 trig_v,
  input  logic                 trig_pf,
  input  logic [L2_LINE_W-1:0] trig_line,
  input  logic [11:0]          trig_pch,
  input  logic                 evict_v,
  input  logic [L2_LINE_W-7:0] evict_reg,
  output logic                 q_empty,
  output logic [L2_LINE_W-1:0] q_head_line
);
  assign q_empty     = 1'b1;
  assign q_head_line = '0;
endmodule

module l2_pfq #(
  parameter int N         = 8,
  parameter int NCAND     = 1,
  parameter int W         = 26,
  parameter int BP_THR    = N,
  parameter int SELW      = (NCAND > 1) ? $clog2(NCAND) : 1
) (
  input  logic            clk,
  input  logic            rst_n,
  input  logic            pop,
  input  logic            push_v,
  input  logic [W-1:0]    cand_line [NCAND],
  input  logic [SELW-1:0] cand_sel,
  output logic            empty,
  output logic [W-1:0]    head,
  output logic            near_full
);
  assign empty     = 1'b1;
  assign head      = '0;
  assign near_full = 1'b0;
endmodule

module cec_w10_l2_h4a_step62
  import l2_pkg::*;
  import ttg_sram_pkg::*;
(
  input  logic                     clk,
  input  logic                     rst_n,
  input  logic [L2_NR-1:0]         m_rd_valid_v,
  input  logic [L2_NR*L2_PA_W-1:0] m_rd_addr_flat,
  input  logic [L2_NR*8-1:0]       m_rd_size_flat,
  input  logic [L2_NR*4-1:0]       m_rd_id_flat,
  input  logic [L2_NR-1:0]         m_rd_bypass_v,
  input  logic [11:0]              m_rd_dcache_pc_hash,
  output logic                     trigger
);
  (* keep *) logic assume_ok;

  logic               m_rd_valid      [L2_NR];
  logic [L2_PA_W-1:0] m_rd_addr       [L2_NR];
  logic [7:0]         m_rd_size       [L2_NR];
  logic [3:0]         m_rd_id         [L2_NR];
  logic               m_rd_bypass     [L2_NR];
  logic               m_rd_resp_ready [L2_NR];
  logic               m_wr_valid      [L2_NW];
  logic [L2_PA_W-1:0] m_wr_addr       [L2_NW];
  logic [511:0]       m_wr_data       [L2_NW];
  logic [63:0]        m_wr_strb       [L2_NW];
  logic [7:0]         m_wr_size       [L2_NW];
  logic [3:0]         m_wr_id         [L2_NW];
  logic               m_wr_bypass     [L2_NW];
  logic               m_wr_resp_ready [L2_NW];

  for (genvar m = 0; m < L2_NR; m++) begin : g_unp_rd
    assign m_rd_valid[m]      = m_rd_valid_v[m];
    assign m_rd_addr[m]       = m_rd_addr_flat[m*L2_PA_W +: L2_PA_W];
    assign m_rd_size[m]       = m_rd_size_flat[m*8 +: 8];
    assign m_rd_id[m]         = m_rd_id_flat[m*4 +: 4];
    assign m_rd_bypass[m]     = m_rd_bypass_v[m];
    assign m_rd_resp_ready[m] = 1'b1;
  end
  for (genvar w = 0; w < L2_NW; w++) begin : g_unp_wr
    assign m_wr_valid[w]      = 1'b0;
    assign m_wr_addr[w]       = '0;
    assign m_wr_data[w]       = 512'd0;
    assign m_wr_strb[w]       = 64'd0;
    assign m_wr_size[w]       = 8'd0;
    assign m_wr_id[w]         = 4'd0;
    assign m_wr_bypass[w]     = 1'b0;
    assign m_wr_resp_ready[w] = 1'b1;
  end

  logic         dut_ext_nf;
  logic         dut_rd_rdy [L2_NR], dut_rd_acc [L2_NR], dut_rd_an [L2_NR], dut_rd_rv [L2_NR];
  logic [3:0]   dut_rd_aid [L2_NR], dut_rd_ani [L2_NR], dut_rd_rid [L2_NR];
  logic [511:0] dut_rd_dat [L2_NR];
  logic         dut_wr_rdy [L2_NW], dut_wr_acc [L2_NW], dut_wr_an [L2_NW], dut_wr_rv [L2_NW];
  logic [3:0]   dut_wr_rid [L2_NW];
  logic [1:0]   dut_wr_rsp [L2_NW];
  logic         dut_d_arv, dut_d_rr, dut_d_awv, dut_d_wv, dut_d_wl, dut_d_br;
  logic [5:0]   dut_d_arid, dut_d_awid;
  logic [L2_PA_W-1:0] dut_d_ara, dut_d_awa;
  logic [7:0]   dut_d_arl, dut_d_awl;
  logic [255:0] dut_d_wd;
  logic [31:0]  dut_d_ws;

  l2_cache u_dut (
    .clk, .rst_n, .rst_sw_addr('0), .sram_cfg(DEFAULT_SRAM_CFG),
    .m_rd_valid, .m_rd_addr, .m_rd_size, .m_rd_id, .m_rd_bypass, .m_rd_resp_ready,
    .m_rd_dcache_pc_hash, .ext_pf_valid(1'b0), .ext_pf_line('0), .ext_pf_near_full(dut_ext_nf),
    .m_rd_req_ready(dut_rd_rdy), .m_rd_accepted(dut_rd_acc), .m_rd_accepted_id(dut_rd_aid),
    .m_rd_acc_new(dut_rd_an), .m_rd_acc_new_id(dut_rd_ani),
    .m_rd_resp_valid(dut_rd_rv), .m_rd_resp_id(dut_rd_rid), .m_rd_resp_data(dut_rd_dat),
    .m_wr_valid, .m_wr_addr, .m_wr_data, .m_wr_strb, .m_wr_size, .m_wr_id, .m_wr_bypass, .m_wr_resp_ready,
    .m_wr_req_ready(dut_wr_rdy), .m_wr_accepted(dut_wr_acc), .m_wr_acc_new(dut_wr_an),
    .m_wr_resp_valid(dut_wr_rv), .m_wr_resp_id(dut_wr_rid), .m_wr_resp_resp(dut_wr_rsp),
    .d_arready(1'b1), .d_rvalid(1'b0), .d_rid(6'd0), .d_rdata(256'd0),
    .d_awready(1'b1), .d_wready(1'b1), .d_bvalid(1'b0), .d_bid(6'd0), .d_bresp(2'd0),
    .d_arvalid(dut_d_arv), .d_arid(dut_d_arid), .d_araddr(dut_d_ara), .d_arlen(dut_d_arl), .d_rready(dut_d_rr),
    .d_awvalid(dut_d_awv), .d_awid(dut_d_awid), .d_awaddr(dut_d_awa), .d_awlen(dut_d_awl),
    .d_wvalid(dut_d_wv), .d_wdata(dut_d_wd), .d_wstrb(dut_d_ws), .d_wlast(dut_d_wl), .d_bready(dut_d_br)
  );

  // Frozen pre-H4a serial Step 6.2 + Step 6.3 reference
  logic                 ref_ptw_push_v   [L2_BANKS];
  l2_rd_req_t           ref_ptw_push_req [L2_BANKS];
  logic [L2_NR-1:0]     ref_rd_push_v    [L2_BANKS];
  l2_rd_req_t           ref_rd_push_req  [L2_BANKS * L2_NR];
  logic                 ref_up_rd_v_d    [L2_NR];
  logic                 ref_rd_acc_new   [L2_NR];
  logic [3:0]           ref_rd_acc_id    [L2_NR];
  logic [1:0]           ref_up_rd_rr_d;

  always_comb begin
    logic [3:0]           ptw_cnt_cur [L2_BANKS];
    logic [3:0]           rd_cnt_cur  [L2_BANKS];
    logic [L2_BANK_W-1:0] rb;
    logic [1:0]           m_rr;
    logic                 wr_haz, cacheable, same_cyc, can_acc;

    for (int b = 0; b < L2_BANKS; b++) begin
      ptw_cnt_cur[b]      = u_dut.bk_ptw_cnt_p[b];
      rd_cnt_cur[b]       = u_dut.bk_rd_cnt_p[b];
      ref_ptw_push_v[b]   = 1'b0;
      ref_ptw_push_req[b] = '0;
      ref_rd_push_v[b]    = '0;
      for (int k = 0; k < L2_NR; k++) ref_rd_push_req[b * L2_NR + k] = '0;
    end
    for (int m = 0; m < L2_NR; m++) ref_up_rd_v_d[m] = u_dut.up_rd_q[m].v;

    // Exact frozen pre-H4a serial 4-iteration loop
    for (int k = 0; k < L2_NR; k++) begin
      m_rr = u_dut.up_rd_rr_q + 2'(k);
      if (u_dut.up_rd_q[m_rr].v) begin
        wr_haz = 1'b0;
        for (int w = 0; w < L2_NW; w++) begin
          if (u_dut.up_wr_q[w].v &&
              (u_dut.up_wr_q[w].addr[L2_PA_W-1:6] == u_dut.up_rd_q[m_rr].addr[L2_PA_W-1:6]))
            wr_haz = 1'b1;
        end
        cacheable = !u_dut.up_rd_q[m_rr].bypass && (u_dut.up_rd_q[m_rr].total_size == 8'd63) &&
                    (u_dut.up_rd_q[m_rr].addr[5:0] == 6'd0) &&
                    l2_ram_line_ok(u_dut.up_rd_q[m_rr].addr[L2_PA_W-1:6]);
        rb = l2_bank_of(u_dut.up_rd_q[m_rr].addr);
        if (!wr_haz) begin
          if ((m_rr == 2'(L2_M_PTW_R)) && cacheable) begin
            if (ptw_cnt_cur[rb] < 4'(L2_RDQ_N)) begin
              ref_ptw_push_v[rb]   = 1'b1;
              ref_ptw_push_req[rb] = '{master: m_rr, addr: u_dut.up_rd_q[m_rr].addr,
                                       total_size: u_dut.up_rd_q[m_rr].total_size,
                                       id: u_dut.up_rd_q[m_rr].id, is_bypass: 1'b0,
                                       pc_hash: u_dut.up_rd_q[m_rr].pc_hash};
              ptw_cnt_cur[rb]     = ptw_cnt_cur[rb] + 4'd1;
              ref_up_rd_v_d[m_rr] = 1'b0;
            end
          end else if (rd_cnt_cur[rb] < 4'(L2_RDQ_N)) begin
            ref_rd_push_v[rb][k]         = 1'b1;
            ref_rd_push_req[rb * L2_NR + k] = '{
              master: m_rr, addr: u_dut.up_rd_q[m_rr].addr, total_size: u_dut.up_rd_q[m_rr].total_size,
              id: u_dut.up_rd_q[m_rr].id, is_bypass: !cacheable, pc_hash: u_dut.up_rd_q[m_rr].pc_hash
            };
            rd_cnt_cur[rb]      = rd_cnt_cur[rb] + 4'd1;
            ref_up_rd_v_d[m_rr] = 1'b0;
          end
        end
      end
    end
    ref_up_rd_rr_d = u_dut.up_rd_rr_q + 2'd1;

    // Step 6.3 read acceptance
    for (int m = 0; m < L2_NR; m++) begin
      same_cyc = (m == L2_M_DCACHE_R);
      can_acc  = !ref_up_rd_v_d[m] && (same_cyc || !u_dut.rd_acc_q[m]);
      if (can_acc && m_rd_valid[m]) begin
        ref_up_rd_v_d[m] = 1'b1;
        ref_rd_acc_new[m]= 1'b1;
        ref_rd_acc_id[m] = m_rd_id[m];
      end else begin
        ref_rd_acc_new[m]= 1'b0;
        ref_rd_acc_id[m] = 4'd0;
      end
    end
  end

  // Legal bank queue counts: 0..L2_RDQ_N (8)
  logic cnts_ok;
  always_comb begin
    cnts_ok = 1'b1;
    for (int b = 0; b < L2_BANKS; b++) begin
      if (u_dut.bk_ptw_cnt_p[b] > 4'(L2_RDQ_N)) cnts_ok = 1'b0;
      if (u_dut.bk_rd_cnt_p[b]  > 4'(L2_RDQ_N)) cnts_ok = 1'b0;
    end
  end
  assign assume_ok = rst_n && cnts_ok;

  logic mismatch;
  always_comb begin
    mismatch = 1'b0;
    if (u_dut.up_rd_rr_d !== ref_up_rd_rr_d) mismatch = 1'b1;
    for (int b = 0; b < L2_BANKS; b++) begin
      if (u_dut.bk_ptw_push_v[b]   !== ref_ptw_push_v[b])   mismatch = 1'b1;
      if (u_dut.bk_ptw_push_req[b] !== ref_ptw_push_req[b]) mismatch = 1'b1;
      if (u_dut.bk_rd_push_v[b]    !== ref_rd_push_v[b])    mismatch = 1'b1;
      for (int k = 0; k < L2_NR; k++) begin
        if (ref_rd_push_v[b][k] &&
            (u_dut.bk_rd_push_req[b * L2_NR + k] !== ref_rd_push_req[b * L2_NR + k]))
          mismatch = 1'b1;
      end
    end
    for (int m = 0; m < L2_NR; m++) begin
      if (u_dut.up_rd_d[m].v !== ref_up_rd_v_d[m]) mismatch = 1'b1;
      if (dut_rd_an[m]       !== ref_rd_acc_new[m]) mismatch = 1'b1;
      if (dut_rd_ani[m]      !== ref_rd_acc_id[m])  mismatch = 1'b1;
    end
  end

  assign trigger = assume_ok && mismatch;
endmodule
`default_nettype wire
