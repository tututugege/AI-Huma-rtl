// Directed + 100k-cycle randomized equivalence & SVA/FI test for S4a 1RW ICache Tag SRAM
// Covers:
//   - icache_tag_bank (2x synchronous 1RW SRAM + FF valid_q + SVA !(re && we))
//   - icache_arr (4-level per-bank 1RW arbiter, F0 pre-launch, dem_tag_rdy self-heal, one-hot Data SRAM)
//   - icache_fdip (P0-launch bank-conflict defer peek, 3-stage FB_RD->FB_CMP->FB_WR fill buffer)
`default_nettype none

module s4a_icache_tag_eq_top import ttg_cfg_pkg::*; import icache_pkg::*; import ttg_sram_pkg::*; ();

  logic                     clk = 1'b0;
  logic                     rst_n_in = 1'b0;
  logic                     rst_n, init_done;
  logic [SRAM_SWEEP_AW-1:0] rst_sw_addr;
  always #5 clk = ~clk;

  ttg_rst_sweep u_rst_sw (
    .clk(clk), .rst_n_i(rst_n_in), .rst_n_o(rst_n), .sw_addr_o(rst_sw_addr), .init_done(init_done)
  );

  // ---- Shared DUT stimuli ----
  logic                    is_idle, kill1, req_valid_reg, ppn_valid, rd_en, data_rd_en, rd_pc_hi, rd_b_need;
  logic                    cmp_valid, pre_rd_valid, inv_all, we;
  logic [IC_IDX_W-1:0]     rd_index, w_index;
  logic [IC_TAG_W-1:0]     cmp_tag, w_tag;
  logic [IC_IDX_W:0]       pre_rd_pc_lo;
  logic [IC_WAY_W-1:0]     w_way;
  logic [IC_LINE_W-1:0]    w_line;

  logic                    refetch, fence_i, demand_mem_req_step0, demand_dc_busy, demand_miss_txv;
  logic [PA_LINE_BITS-1:0] demand_miss_line;
  logic                    mem_req_accepted, mem_resp_valid, dc_resp_valid, dc_resp_retry, dc_resp_miss;
  logic [IC_TXID_W-1:0]    mem_req_accepted_id, mem_resp_id;
  logic [IC_LINE_W-1:0]    mem_resp_line;
  logic                    peek_ok, b_miss_en, s2_en, s2_clear;
  logic [PA_BITS-1:0]      peek_paddr;
  logic [XLEN_BITS-1:0]    b_miss_va, s2_va;

  // DUT interconnections
  logic                    dem_tag_rdy, hit, b_hit, has_invalid;
  logic [IC_WAY_W-1:0]     first_invalid, repl_way;
  logic [IC_LINE_W/2-1:0]  lo_rdata, hi_rdata;
  logic                    fdip_peek_rd_req, fdip_peek_rd_gnt, fdip_peek_cmp_en, fdip_peek_hit;
  logic [IC_IDX_W-1:0]     fdip_peek_rd_index, fdip_peek_index;
  logic [IC_TAG_W-1:0]     fdip_peek_tag;
  logic                    fdip_fb_rd_req, fdip_fb_rd_gnt, fdip_fb_cmp_en, fdip_fb_hit;
  logic                    fdip_fill_we, fdip_probe_busy, fdip_fb_busy, fdip_dc_req_valid;
  logic [PA_BITS-1:0]      fdip_dc_req_addr, fdip_req_addr;
  logic [XLEN_BITS-1:0]    peek_vaddr;
  logic                    fdip_acc, fdip_rsp, fdip_rsp_raw, fdip_busy_req, fdip_req_valid;
  logic [IC_TXID_W-1:0]    fdip_req_id;
  logic [IC_IDX_W-1:0]     fdip_fill_index;
  logic [IC_TAG_W-1:0]     fdip_fill_tag;
  logic [IC_LINE_W-1:0]    fdip_fill_line;

  icache_arr u_arr (
    .clk, .rst_n, .rst_sw_addr, .sram_cfg(DEFAULT_SRAM_CFG),
    .is_idle, .kill1, .ppn_valid,
    .rd_en, .data_rd_en, .rd_index, .rd_pc_hi, .rd_b_need, .cmp_valid, .cmp_tag,
    .pre_rd_valid, .pre_rd_pc_lo, .dem_tag_rdy,
    .hit, .b_hit, .has_invalid, .first_invalid, .repl_way, .lo_rdata, .hi_rdata,
    .fdip_peek_rd_req, .fdip_peek_rd_index, .fdip_peek_rd_gnt,
    .fdip_peek_cmp_en, .fdip_peek_index, .fdip_peek_tag, .fdip_peek_hit,
    .we, .w_index, .w_way, .w_tag, .w_line, .inv_all,
    .fdip_fb_rd_req, .fdip_fb_rd_gnt, .fdip_fb_cmp_en, .fdip_fb_hit,
    .fdip_we(fdip_fill_we), .fdip_w_index(fdip_fill_index),
    .fdip_w_tag(fdip_fill_tag), .fdip_w_line(fdip_fill_line)
  );

  icache_fdip u_fdip (
    .clk, .rst_n, .refetch, .fence_i,
    .demand_mem_req_step0, .demand_dc_busy, .demand_miss_txv, .demand_miss_line,
    .demand_tw_we(we), .demand_idle_req(is_idle && req_valid_reg),
    .mem_req_accepted, .mem_req_accepted_id, .mem_resp_valid, .mem_resp_id, .mem_resp_line,
    .dc_resp_valid, .dc_resp_retry, .dc_resp_miss,
    .fdip_probe_busy, .fdip_fb_busy, .fdip_dc_req_valid, .fdip_dc_req_addr,
    .peek_vaddr, .peek_ok, .peek_paddr,
    .arr_peek_rd_req(fdip_peek_rd_req), .arr_peek_rd_index(fdip_peek_rd_index),
    .arr_peek_rd_gnt(fdip_peek_rd_gnt), .arr_peek_cmp_en(fdip_peek_cmp_en),
    .arr_peek_index(fdip_peek_index), .arr_peek_tag(fdip_peek_tag), .arr_peek_hit(fdip_peek_hit),
    .arr_fb_rd_req(fdip_fb_rd_req), .arr_fb_rd_gnt(fdip_fb_rd_gnt),
    .arr_fb_cmp_en(fdip_fb_cmp_en), .arr_fb_hit(fdip_fb_hit),
    .b_miss_en, .b_miss_va, .s2_en, .s2_va, .s2_clear,
    .fdip_acc, .fdip_rsp, .fdip_rsp_raw, .fdip_busy_req,
    .fdip_req_valid, .fdip_req_addr, .fdip_req_id,
    .fdip_fill_we, .fdip_fill_index, .fdip_fill_tag, .fdip_fill_line
  );

`ifdef FI_ALLOW_RE_WE
  // Standalone icache_tag_bank instance specifically driven with re=1 && we=1 to verify 1RW SVA fires!
  logic                    fi_re, fi_we;
  logic [IC_WAYS*IC_TAG_W-1:0] fi_rd_tags;
  logic                    fi_rd_v;
  logic [6:0]              fi_rd_row;
  logic [IC_WAYS-1:0]      fi_v0, fi_v1, fi_v2;
  icache_tag_bank #(.DEPTH(128), .WAYS(IC_WAYS), .TAG_W(IC_TAG_W)) u_fi_bank (
    .clk, .rst_n, .rst_sw_addr, .sram_cfg(DEFAULT_SRAM_CFG), .inv_all(1'b0),
    .re(fi_re), .r_row(7'd3), .we(fi_we), .w_row(7'd3), .w_way(2'd1), .w_tag(24'hABCDE1),
    .rd_tags(fi_rd_tags), .rd_v(fi_rd_v), .rd_row(fi_rd_row),
    .ab_row(7'd0), .ab_valid(fi_v0), .fp_row(7'd0), .fp_valid(fi_v1), .fw_row(7'd0), .fw_valid(fi_v2)
  );
`endif

  // ---- Golden Reference Model (independent behavioral arrays & 1RW SRAM pipeline) ----
  logic [IC_TAG_W-1:0]  g_tag   [IC_SETS][IC_WAYS];
  logic                 g_valid [IC_SETS][IC_WAYS];
  logic [IC_LINE_W-1:0] g_data  [IC_SETS][IC_WAYS];
  logic [IC_RB-1:0]     g_repl  [IC_SETS];
  logic                 g_bk_v  [2];
  logic [6:0]           g_bk_r  [2];
  logic [IC_TAG_W-1:0]  g_bk_t  [2][IC_WAYS];
  logic [IC_LINE_W/2-1:0] g_lo_q, g_hi_q;

  function automatic logic [IC_WAY_W-1:0] g_srrip_victim(input logic [IC_RB-1:0] row);
    for (int v = 3; v >= 1; v--) begin
      for (int w = 0; w < IC_WAYS; w++) begin
        if (row[2*w +: 2] == 2'(v)) return IC_WAY_W'(w);
      end
    end
    return 2'd0;
  endfunction

  function automatic logic [IC_RB-1:0] g_srrip_fill(input logic [IC_RB-1:0] row, input logic [IC_WAY_W-1:0] wy);
    logic [1:0] mx;
    logic [IC_RB-1:0] nr;
    mx = 2'd0;
    for (int w = 0; w < IC_WAYS; w++) if (row[2*w +: 2] > mx) mx = row[2*w +: 2];
    for (int w = 0; w < IC_WAYS; w++) nr[2*w +: 2] = (wy == IC_WAY_W'(w)) ? 2'd2 : (row[2*w +: 2] + ~mx);
    return nr;
  endfunction

  logic                 g_check_lo = 1'b0, g_check_hi = 1'b0;
  int unsigned errs = 0;
  int unsigned cov_defer = 0, cov_par_peek = 0, cov_we_par = 0, cov_self_heal = 0;
  int unsigned cov_fence = 0, cov_fb_wr = 0, cov_fb_dup = 0, cov_fb_abort = 0, cov_l0_hold = 0;

  task automatic clear_inputs();
    is_idle = 1'b1; kill1 = 1'b0; req_valid_reg = 1'b0; ppn_valid = 1'b1; rd_en = 1'b0; data_rd_en = 1'b0;
    rd_index = '0; rd_pc_hi = 1'b0; rd_b_need = 1'b0; cmp_valid = 1'b0; cmp_tag = '0;
    pre_rd_valid = 1'b0; pre_rd_pc_lo = '0; inv_all = 1'b0;
    we = 1'b0; w_index = '0; w_way = '0; w_tag = '0; w_line = '0;
    refetch = 1'b0; fence_i = 1'b0; demand_mem_req_step0 = 1'b0; demand_dc_busy = 1'b0;
    demand_miss_txv = 1'b0; demand_miss_line = '0;
    mem_req_accepted = 1'b0; mem_req_accepted_id = '0;
    mem_resp_valid = 1'b0; mem_resp_id = '0; mem_resp_line = '0;
    dc_resp_valid = 1'b0; dc_resp_retry = 1'b0; dc_resp_miss = 1'b0;
    peek_ok = 1'b0; peek_paddr = '0;
    b_miss_en = 1'b0; b_miss_va = '0; s2_en = 1'b0; s2_va = '0; s2_clear = 1'b0;
`ifdef FI_ALLOW_RE_WE
    fi_re = 1'b0; fi_we = 1'b0;
`endif
  endtask

  task automatic reset_golden();
    for (int s = 0; s < IC_SETS; s++) begin
      g_repl[s] = '0;
      for (int w = 0; w < IC_WAYS; w++) begin
        g_tag[s][w]   = '0;
        g_valid[s][w] = 1'b0;
        g_data[s][w]  = '0;
      end
    end
    for (int bk = 0; bk < 2; bk++) begin
      g_bk_v[bk] = 1'b0;
      g_bk_r[bk] = '0;
      for (int w = 0; w < IC_WAYS; w++) g_bk_t[bk][w] = '0;
    end
    g_lo_q = '0;
    g_hi_q = '0;
  endtask

  task automatic step_and_check(input int cyc, input bit check_data);
    logic g_a_rdy, g_b_rdy, g_dem_rdy, g_hit, g_bhit, g_has_inv, g_fb_hit, g_pk_hit;
    logic [IC_WAY_W-1:0] g_hit_w, g_bhit_w, g_first_inv, g_repl_w;
    logic [IC_IDX_W-1:0] g_b_idx;
    logic                g_eff_fdip_we, g_eff_we;
    logic [IC_IDX_W-1:0] g_eff_w_idx;
    logic [IC_WAY_W-1:0] g_eff_w_way, g_fw_way;
    logic [IC_TAG_W-1:0] g_eff_w_tag;
    logic [IC_LINE_W-1:0] g_eff_w_line;
    logic                g_tag_we [2], g_cur_bk [2], g_pre_bk [2], g_fdip_blk [2], g_hold_bk [2], g_dem_req [2], g_fb_req [2];
    logic [6:0]          g_dem_row [2];
    logic                g_dem_cur, g_dem_pre, g_dem_en, g_dem_bn, g_pre_bn, g_hold_cur;
    logic [IC_IDX_W-1:0] g_pre_idx, g_dem_idx, g_dem_bidx;
    logic                g_fb_gnt, g_fp_gnt;
    logic                n_bk_v [2];
    logic [6:0]          n_bk_r [2];
    logic [IC_TAG_W-1:0] n_bk_t [2][IC_WAYS];
    logic [IC_LINE_W/2-1:0] n_lo_q, n_hi_q;

    #1;
    // Golden combinational checks matching DUT
    g_b_idx  = rd_index + 8'd1;
    g_a_rdy  = g_bk_v[rd_index[0]] && (g_bk_r[rd_index[0]] == rd_index[7:1]);
    g_b_rdy  = g_bk_v[!rd_index[0]] && (g_bk_r[!rd_index[0]] == g_b_idx[7:1]);
    g_dem_rdy = g_a_rdy && (!rd_b_need || g_b_rdy);

    g_hit = 1'b0; g_hit_w = '0;
    for (int w = IC_WAYS - 1; w >= 0; w--) begin
      if (cmp_valid && rd_en && g_valid[rd_index][w] && (g_bk_t[rd_index[0]][w] == cmp_tag)) begin
        g_hit = 1'b1; g_hit_w = IC_WAY_W'(w);
      end
    end
    g_bhit = 1'b0; g_bhit_w = '0;
    for (int w = IC_WAYS - 1; w >= 0; w--) begin
      if (rd_b_need && cmp_valid && rd_en && g_valid[g_b_idx][w] && (g_bk_t[!rd_index[0]][w] == cmp_tag)) begin
        g_bhit = 1'b1; g_bhit_w = IC_WAY_W'(w);
      end
    end
    g_has_inv = 1'b0; g_first_inv = '0;
    for (int w = IC_WAYS - 1; w >= 0; w--) begin
      if (!g_valid[rd_index][w]) begin g_has_inv = 1'b1; g_first_inv = IC_WAY_W'(w); end
    end
    g_has_inv = rd_en && g_has_inv;
    g_repl_w  = g_srrip_victim(g_repl[rd_index]);

    g_pk_hit = 1'b0;
    for (int w = 0; w < IC_WAYS; w++) begin
      if (g_valid[fdip_peek_index][w] && (g_bk_t[fdip_peek_index[0]][w] == fdip_peek_tag)) g_pk_hit = 1'b1;
    end
    g_fb_hit = 1'b0;
    for (int w = 0; w < IC_WAYS; w++) begin
      if (g_valid[fdip_fill_index][w] && (g_bk_t[fdip_fill_index[0]][w] == fdip_fill_tag)) g_fb_hit = 1'b1;
    end

    g_eff_fdip_we = fdip_fill_we && !we && !inv_all;
    g_fw_way = g_srrip_victim(g_repl[fdip_fill_index]);
    for (int w = IC_WAYS - 1; w >= 0; w--) if (!g_valid[fdip_fill_index][w]) g_fw_way = IC_WAY_W'(w);
    g_eff_we     = we || g_eff_fdip_we;
    g_eff_w_idx  = we ? w_index : fdip_fill_index;
    g_eff_w_way  = we ? w_way   : g_fw_way;
    g_eff_w_tag  = we ? w_tag   : fdip_fill_tag;
    g_eff_w_line = we ? w_line  : fdip_fill_line;

    g_pre_idx  = pre_rd_pc_lo[8:1];
    g_pre_bn   = pre_rd_pc_lo[0] && (pre_rd_pc_lo[6:1] != 6'h3f);
    g_dem_cur  = rd_en && is_idle && !kill1 && !g_dem_rdy;
    g_dem_pre  = !g_dem_cur && is_idle && !kill1 && !fdip_fb_rd_req && pre_rd_valid;
    g_dem_en   = g_dem_cur || g_dem_pre;
    g_dem_idx  = g_dem_cur ? rd_index  : g_pre_idx;
    g_dem_bn   = g_dem_cur ? rd_b_need : g_pre_bn;
    g_dem_bidx = g_dem_idx + 8'd1;
    g_hold_cur = rd_en && is_idle && !kill1 && g_dem_rdy && !ppn_valid;
    for (int bk = 0; bk < 2; bk++) begin
      g_cur_bk[bk]   = rd_en && is_idle && !kill1 && ((rd_index[0] == 1'(bk)) || rd_b_need);
      g_pre_bk[bk]   = is_idle && !kill1 && !fdip_fb_rd_req && pre_rd_valid && ((g_pre_idx[0] == 1'(bk)) || g_pre_bn);
      g_fdip_blk[bk] = g_cur_bk[bk] || g_pre_bk[bk];
      g_hold_bk[bk]  = g_hold_cur && g_cur_bk[bk];
      g_tag_we[bk]   = g_eff_we && (g_eff_w_idx[0] == 1'(bk));
      g_dem_req[bk]  = g_dem_en && ((g_dem_idx[0] == 1'(bk)) || g_dem_bn);
      g_dem_row[bk]  = (g_dem_idx[0] == 1'(bk)) ? g_dem_idx[7:1] : g_dem_bidx[7:1];
      g_fb_req[bk]   = fdip_fb_rd_req && (fdip_fill_index[0] == 1'(bk));
    end
    g_fb_gnt = fdip_fb_rd_req && !g_tag_we[fdip_fill_index[0]] && !g_fdip_blk[fdip_fill_index[0]];
    g_fp_gnt = fdip_peek_rd_req && !g_tag_we[fdip_peek_rd_index[0]] &&
               !g_fdip_blk[fdip_peek_rd_index[0]] && !g_fb_req[fdip_peek_rd_index[0]];

    if (dem_tag_rdy !== g_dem_rdy) begin $display("FAIL cyc=%0d dem_tag_rdy dut=%b exp=%b", cyc, dem_tag_rdy, g_dem_rdy); errs++; end
    if (hit !== g_hit) begin $display("FAIL cyc=%0d hit dut=%b exp=%b", cyc, hit, g_hit); errs++; end
    if (b_hit !== g_bhit) begin $display("FAIL cyc=%0d b_hit dut=%b exp=%b", cyc, b_hit, g_bhit); errs++; end
    if (has_invalid !== g_has_inv) begin $display("FAIL cyc=%0d has_invalid dut=%b exp=%b", cyc, has_invalid, g_has_inv); errs++; end
    if (has_invalid && (first_invalid !== g_first_inv)) begin $display("FAIL cyc=%0d first_invalid dut=%0d exp=%0d", cyc, first_invalid, g_first_inv); errs++; end
    if (repl_way !== g_repl_w) begin $display("FAIL cyc=%0d repl_way dut=%0d exp=%0d", cyc, repl_way, g_repl_w); errs++; end
    if (fdip_fb_rd_gnt !== g_fb_gnt) begin $display("FAIL cyc=%0d fb_rd_gnt dut=%b exp=%b", cyc, fdip_fb_rd_gnt, g_fb_gnt); errs++; end
    if (fdip_peek_rd_gnt !== g_fp_gnt) begin $display("FAIL cyc=%0d peek_rd_gnt dut=%b exp=%b", cyc, fdip_peek_rd_gnt, g_fp_gnt); errs++; end
    if (fdip_peek_cmp_en && (fdip_peek_hit !== g_pk_hit)) begin $display("FAIL cyc=%0d peek_hit dut=%b exp=%b", cyc, fdip_peek_hit, g_pk_hit); errs++; end
    if (fdip_fb_cmp_en && (fdip_fb_hit !== g_fb_hit)) begin $display("FAIL cyc=%0d fb_hit dut=%b exp=%b", cyc, fdip_fb_hit, g_fb_hit); errs++; end
    if (check_data && g_check_lo && (lo_rdata !== g_lo_q)) begin
      $display("FAIL cyc=%0d lo_rdata mismatch dut=%h exp=%h", cyc, lo_rdata, g_lo_q);
      errs++;
    end
    if (check_data && g_check_hi && (hi_rdata !== g_hi_q)) begin
      $display("FAIL cyc=%0d hi_rdata mismatch dut=%h exp=%h", cyc, hi_rdata, g_hi_q);
      errs++;
    end

    // Compute next-cycle golden state BEFORE posedge (matches icache_tag_bank ME=0 Q-hold)
    for (int bk = 0; bk < 2; bk++) begin
      logic re_bk, fb_gnt_bk, fp_gnt_bk;
      logic [6:0] rrow_bk;
      fb_gnt_bk = g_fb_gnt && (fdip_fill_index[0] == 1'(bk));
      fp_gnt_bk = g_fp_gnt && (fdip_peek_rd_index[0] == 1'(bk));
      re_bk     = !g_tag_we[bk] && !g_hold_bk[bk] && (g_dem_req[bk] || fb_gnt_bk || fp_gnt_bk);
      rrow_bk   = g_dem_req[bk] ? g_dem_row[bk] : (fb_gnt_bk ? fdip_fill_index[7:1] : fdip_peek_rd_index[7:1]);
      if (inv_all) begin
        n_bk_v[bk] = 1'b0;
        n_bk_r[bk] = '0;
        for (int w = 0; w < IC_WAYS; w++) n_bk_t[bk][w] = g_bk_t[bk][w];
      end else if (g_tag_we[bk]) begin
        n_bk_v[bk] = 1'b0;
        n_bk_r[bk] = g_bk_r[bk];
        for (int w = 0; w < IC_WAYS; w++) n_bk_t[bk][w] = g_bk_t[bk][w];
      end else if (re_bk) begin
        n_bk_v[bk] = 1'b1;
        n_bk_r[bk] = rrow_bk;
        for (int w = 0; w < IC_WAYS; w++) n_bk_t[bk][w] = g_tag[{rrow_bk, 1'(bk)}][w];
      end else begin
        n_bk_v[bk] = g_bk_v[bk];
        n_bk_r[bk] = g_bk_r[bk];
        for (int w = 0; w < IC_WAYS; w++) n_bk_t[bk][w] = g_bk_t[bk][w];
      end
    end
    n_lo_q = g_lo_q;
    n_hi_q = g_hi_q;
    g_check_hi = !g_eff_we && data_rd_en && g_hit;
    g_check_lo = !g_eff_we && data_rd_en && ((!rd_pc_hi && g_hit) || (rd_pc_hi && g_bhit));
    if (g_check_hi) n_hi_q = g_data[rd_index][g_hit_w][IC_LINE_W-1:IC_LINE_W/2];
    if (!g_eff_we && data_rd_en && !rd_pc_hi && g_hit) n_lo_q = g_data[rd_index][g_hit_w][IC_LINE_W/2-1:0];
    else if (!g_eff_we && data_rd_en && rd_pc_hi && g_bhit) n_lo_q = g_data[g_b_idx][g_bhit_w][IC_LINE_W/2-1:0];

    // Coverage counters
    if (fdip_peek_rd_req && !fdip_peek_rd_gnt) cov_defer++;
    if (fdip_peek_rd_gnt && g_dem_en) cov_par_peek++;
    if (g_eff_we && fdip_peek_rd_gnt) cov_we_par++;
    if (rd_en && is_idle && !kill1 && !dem_tag_rdy) cov_self_heal++;
    if (inv_all) cov_fence++;
    if (g_eff_fdip_we) cov_fb_wr++;
    if (fdip_fb_cmp_en && fdip_fb_hit) cov_fb_dup++;
    if ((fdip_fb_cmp_en || fdip_fill_we) && we) cov_fb_abort++;
    if (g_hold_cur) cov_l0_hold++;

    @(posedge clk);
    #1;
    // Commit golden sequential updates
    for (int bk = 0; bk < 2; bk++) begin
      g_bk_v[bk] = n_bk_v[bk];
      g_bk_r[bk] = n_bk_r[bk];
      for (int w = 0; w < IC_WAYS; w++) g_bk_t[bk][w] = n_bk_t[bk][w];
    end
    g_lo_q = n_lo_q;
    g_hi_q = n_hi_q;
    if (inv_all) begin
      for (int s = 0; s < IC_SETS; s++) for (int w = 0; w < IC_WAYS; w++) g_valid[s][w] = 1'b0;
    end else if (g_eff_we) begin
      g_valid[g_eff_w_idx][g_eff_w_way] = 1'b1;
      g_tag[g_eff_w_idx][g_eff_w_way]   = g_eff_w_tag;
      g_data[g_eff_w_idx][g_eff_w_way]  = g_eff_w_line;
    end
    if (we) g_repl[w_index] = g_srrip_fill(g_repl[w_index], w_way);
    else if (g_hit) g_repl[rd_index][2*g_hit_w +: 2] = 2'd0;
    else if (g_eff_fdip_we) g_repl[fdip_fill_index] = g_srrip_fill(g_repl[fdip_fill_index], g_fw_way);
  endtask

  int unsigned seed = 32'h54A1_CA5E;
  function automatic int unsigned next_rand();
    seed = seed ^ (seed << 13);
    seed = seed ^ (seed >> 17);
    seed = seed ^ (seed << 5);
    return seed;
  endfunction

  initial begin
    clear_inputs();
    reset_golden();
    rst_n_in = 1'b0;
    repeat (4) @(posedge clk);
    @(negedge clk);
    rst_n_in = 1'b1;
    while (!init_done) @(posedge clk);
    @(negedge clk);

`ifdef FI_ALLOW_RE_WE
    $display("=== FI3: driving simultaneous re=1 && we=1 on icache_tag_bank (SVA MUST fire!) ===");
    fi_re = 1'b1; fi_we = 1'b1;
    @(posedge clk);
    #1;
    $display("ERROR: FI3 did not trigger !(re && we) SVA!");
    $fatal(1);
`endif

    // ---- Directed Test D1: Refill + F0 pre-launch + FDIP peek same-bank defer vs opposite-bank parallel ----
    $display("=== D1: Refill, F0 pre-launch, FDIP peek bank-conflict defer vs opposite-bank parallel ===");
    // Populate set 8'h04 (even bank 0) way 0 and set 8'h05 (odd bank 1) way 1
    clear_inputs();
    is_idle = 1'b0; we = 1'b1; w_index = 8'h04; w_way = 2'd0; w_tag = 24'h112233;
    w_line = {256'hAAAA_0004_1111_2222, 256'hBBBB_0004_3333_4444};
    step_and_check(1, 1'b0);

    clear_inputs();
    is_idle = 1'b0; we = 1'b1; w_index = 8'h05; w_way = 2'd1; w_tag = 24'h112233;
    w_line = {256'hCCCC_0005_5555_6666, 256'hDDDD_0005_7777_8888};
    // Enqueue even-bank VA (set 0x04) into FDIP queue via s2_en
    s2_en = 1'b1; s2_va = 64'h0000_0000_8000_0100; // [13:6] = 0x04 (bank 0, opposite to odd bank 1 we!)
    step_and_check(2, 1'b0);

    // Cycle 3: Demand pre-reads even bank 0 (set 0x04, pc5=0 -> single bank!).
    // FDIP queue head is set 0x04 (even bank 0) -> SAME-BANK CONFLICT -> MUST DEFER!
    clear_inputs();
    is_idle = 1'b1; pre_rd_valid = 1'b1; pre_rd_pc_lo = {8'h04, 1'b0};
    peek_ok = 1'b1; peek_paddr = {24'h112233, 12'h100};
    #1;
    if (fdip_peek_rd_gnt !== 1'b0) begin $display("FAIL D1a: expected fdip_peek defer on same bank 0!"); errs++; end
    step_and_check(3, 1'b0);

    // Cycle 4: Demand reads set 0x04 (dem_tag_rdy MUST be 1, hit MUST be 1!), and pre-reads odd bank 1 (set 0x05, pc5=0).
    // FDIP queue head is STILL set 0x04 (bank 0, protected by cur_bk_used[0] for L0-miss Q-hold!) -> MUST DEFER!
    clear_inputs();
    is_idle = 1'b1; rd_en = 1'b1; data_rd_en = 1'b1; rd_index = 8'h04; cmp_valid = 1'b1; cmp_tag = 24'h112233;
    pre_rd_valid = 1'b1; pre_rd_pc_lo = {8'h05, 1'b0};
    peek_ok = 1'b1; peek_paddr = {24'h112233, 12'h100};
    #1;
    if (!dem_tag_rdy || !hit) begin $display("FAIL D1b: F0 pre-launch hit failed!"); errs++; end
    if (fdip_peek_rd_gnt !== 1'b0) begin $display("FAIL D1c_cur: fdip_peek on cur_bk_used bank 0 must defer!"); errs++; end
    step_and_check(4, 1'b0);

    // Cycle 5: Demand reads set 0x05 (odd bank 1) and pre-reads odd bank 1 (set 0x05, pc5=0);
    // bank 0 is free (neither cur_bk_used nor dem_rd_req) -> FDIP queue head set 0x04 (bank 0) MUST GRANT IN PARALLEL!
    clear_inputs();
    is_idle = 1'b1; rd_en = 1'b1; data_rd_en = 1'b1; rd_index = 8'h05; cmp_valid = 1'b1; cmp_tag = 24'h112233;
    pre_rd_valid = 1'b1; pre_rd_pc_lo = {8'h05, 1'b0};
    peek_ok = 1'b1; peek_paddr = {24'h112233, 12'h100};
    #1;
    if (!dem_tag_rdy || !hit) begin $display("FAIL D1c_hit: set 0x05 F0 hit failed!"); errs++; end
    if (fdip_peek_rd_gnt !== 1'b1) begin $display("FAIL D1c: opposite-bank fdip_peek should grant!"); errs++; end
    step_and_check(5, 1'b1);

    // Cycle 6: Verify FDIP P1 compares set 0x04 (MUST HIT!) & pre-read straddle (set 0x04, pc5=1 -> BOTH banks!)
    clear_inputs();
    is_idle = 1'b1; pre_rd_valid = 1'b1; pre_rd_pc_lo = {8'h04, 1'b1};
    #1;
    if (!fdip_peek_cmp_en || !fdip_peek_hit) begin $display("FAIL D1d: FDIP P1 tag hit failed!"); errs++; end
    step_and_check(6, 1'b1);

    // Cycle 7: Verify straddle A+B hit (set 0x04 + set 0x05 BOTH ready in 0 cycles!)
    clear_inputs();
    is_idle = 1'b1; rd_en = 1'b1; data_rd_en = 1'b1; rd_index = 8'h04; rd_pc_hi = 1'b1; rd_b_need = 1'b1;
    cmp_valid = 1'b1; cmp_tag = 24'h112233;
    #1;
    if (!dem_tag_rdy || !hit || !b_hit) begin $display("FAIL D1e: F0 straddle A+B hit failed!"); errs++; end
    step_and_check(7, 1'b0);

    // ---- Directed Test D5: L0 ITLB miss (!ppn_valid) holds Tag SRAM Q across same-bank pre_rd ----
    $display("=== D5: L0 ITLB miss (!ppn_valid) Q-hold & chain-break pre-read ===");
    // Cycle 8: Pre-read set 0x04 (bank 0)
    clear_inputs();
    is_idle = 1'b1; pre_rd_valid = 1'b1; pre_rd_pc_lo = {8'h04, 1'b0};
    step_and_check(8, 1'b0);
    // Cycle 9: Demand fetches set 0x04 with dem_tag_rdy=1, but L0 ITLB misses (ppn_valid=0) while pre_rd targets set 0x06 (same bank 0!).
    // hold_cur_tag MUST hold bank 0 Q at set 0x04 (ME=0) instead of overwriting with set 0x06!
    clear_inputs();
    is_idle = 1'b1; rd_en = 1'b1; ppn_valid = 1'b0; rd_index = 8'h04; cmp_valid = 1'b0;
    pre_rd_valid = 1'b1; pre_rd_pc_lo = {8'h06, 1'b0};
    #1;
    if (!dem_tag_rdy) begin $display("FAIL D5a: expected dem_tag_rdy=1 on cycle 9!"); errs++; end
    step_and_check(9, 1'b0);
    // Cycle 10: L0 ITLB now hits (ppn_valid=1) on registered set 0x04 -> dem_tag_rdy MUST STILL BE 1 (0 extra bubble!),
    // AND pre-read MUST advance to set 0x05 (breaking the req_valid_reg chain!)
    clear_inputs();
    is_idle = 1'b1; req_valid_reg = 1'b1; rd_en = 1'b1; data_rd_en = 1'b1; ppn_valid = 1'b1;
    rd_index = 8'h04; cmp_valid = 1'b1; cmp_tag = 24'h112233;
    pre_rd_valid = 1'b1; pre_rd_pc_lo = {8'h05, 1'b0};
    #1;
    if (!dem_tag_rdy || !hit) begin $display("FAIL D5b: L0 ITLB miss Q-hold failed on cycle 10!"); errs++; end
    step_and_check(10, 1'b0);
    // Cycle 11: Next demand fetch set 0x05 MUST have dem_tag_rdy=1 immediately (chain broken!)
    clear_inputs();
    is_idle = 1'b1; rd_en = 1'b1; data_rd_en = 1'b1; ppn_valid = 1'b1;
    rd_index = 8'h05; cmp_valid = 1'b1; cmp_tag = 24'h112233;
    #1;
    if (!dem_tag_rdy || !hit) begin $display("FAIL D5c: req_valid_reg chain-break pre-read failed on cycle 11!"); errs++; end
    step_and_check(11, 1'b1);

    // ---- Directed Test D2: Same-bank write -> dem_tag_rdy==0 -> 1-cycle self-heal ----
    $display("=== D2: Refill write conflict & 1-cycle dem_tag_rdy self-heal ===");
    clear_inputs();
    is_idle = 1'b0; we = 1'b1; w_index = 8'h08; w_way = 2'd2; w_tag = 24'h445566;
    w_line = {256'h1234_5678_9ABC_DEF0, 256'hFEDC_BA98_7654_3210};
    step_and_check(10, 1'b0);
    // Cycle 11: Demand requests set 0x08 right after bank-0 write -> dem_tag_rdy MUST be 0 -> self-heals at posedge!
    clear_inputs();
    is_idle = 1'b1; rd_en = 1'b1; rd_index = 8'h08; cmp_valid = 1'b0; cmp_tag = 24'h445566;
    #1;
    if (dem_tag_rdy !== 1'b0) begin $display("FAIL D2a: expected dem_tag_rdy=0 after same-bank write!"); errs++; end
    step_and_check(11, 1'b0);
    // Cycle 12: Self-healed! dem_tag_rdy MUST be 1 and HIT!
    clear_inputs();
    is_idle = 1'b1; req_valid_reg = 1'b1; rd_en = 1'b1; data_rd_en = 1'b1;
    rd_index = 8'h08; cmp_valid = 1'b1; cmp_tag = 24'h445566;
    #1;
    if (!dem_tag_rdy || !hit) begin $display("FAIL D2b: 1-cycle self-heal failed!"); errs++; end
    step_and_check(12, 1'b0);

    // ---- Directed Test D3: 1-cycle FENCE.I (inv_all) clears all valid bits ----
    $display("=== D3: 1-cycle FENCE.I (inv_all) full valid clear ===");
    clear_inputs();
    inv_all = 1'b1; fence_i = 1'b1; kill1 = 1'b1;
    step_and_check(20, 1'b0);
    clear_inputs();
    is_idle = 1'b1; pre_rd_valid = 1'b1; pre_rd_pc_lo = {8'h04, 1'b1};
    step_and_check(21, 1'b0);
    clear_inputs();
    is_idle = 1'b1; rd_en = 1'b1; rd_index = 8'h04; rd_pc_hi = 1'b1; rd_b_need = 1'b1;
    cmp_valid = 1'b1; cmp_tag = 24'h112233;
    #1;
    if (hit || b_hit || !has_invalid || (first_invalid != 2'd0)) begin
      $display("FAIL D3: FENCE.I did not clear valid_q! hit=%b b_hit=%b has_inv=%b first_inv=%0d",
               hit, b_hit, has_invalid, first_invalid);
      errs++;
    end
    step_and_check(22, 1'b0);

    // ---- Directed Test D4: Full FDIP pipeline (P0 -> P1 miss -> P2 probe -> AXI -> FB_RD -> FB_CMP -> FB_WR) ----
    $display("=== D4: Full FDIP P0->P1->P2->AXI->FB_RD->FB_CMP->FB_WR + duplicate rejection ===");
    clear_inputs();
    s2_en = 1'b1; s2_va = 64'h0000_0000_8000_0240; // set 0x09 (bank 1)
    step_and_check(30, 1'b0);
    // P0 pop & Tag read on bank 1
    clear_inputs(); peek_ok = 1'b1; peek_paddr = {24'h80000, 12'h240};
    step_and_check(31, 1'b0);
    // P1 compare (miss -> pk_chk_v_q)
    clear_inputs();
    step_and_check(32, 1'b0);
    // P2 launches DCache probe
    clear_inputs();
    step_and_check(33, 1'b0);
    // DCache probe miss -> AXI req slot 8
    clear_inputs(); dc_resp_valid = 1'b1; dc_resp_miss = 1'b1;
    step_and_check(34, 1'b0);
    // AXI accept id=8
    clear_inputs(); mem_req_accepted = 1'b1; mem_req_accepted_id = 4'd8;
    step_and_check(35, 1'b0);
    // AXI resp id=8 -> FB_RD
    clear_inputs(); mem_resp_valid = 1'b1; mem_resp_id = 4'd8;
    mem_resp_line = {256'hCAFE_BABE_0009_1111, 256'hDEAD_BEEF_0009_2222};
    step_and_check(36, 1'b0);
    // FB_RD -> FB_CMP
    clear_inputs();
    step_and_check(37, 1'b0);
    // FB_CMP -> FB_WR
    clear_inputs();
    step_and_check(38, 1'b0);
    // FB_WR -> installs line!
    clear_inputs();
    #1;
    if (!fdip_fill_we || fdip_fill_index != 8'h09) begin $display("FAIL D4: expected FDIP FB_WR on set 0x09!"); errs++; end
    step_and_check(39, 1'b0);
    // Pre-read set 0x09 and verify demand hit!
    clear_inputs(); pre_rd_valid = 1'b1; pre_rd_pc_lo = {8'h09, 1'b0};
    step_and_check(40, 1'b0);
    clear_inputs(); rd_en = 1'b1; data_rd_en = 1'b1; rd_index = 8'h09; cmp_valid = 1'b1; cmp_tag = 24'h80000;
    #1;
    if (!dem_tag_rdy || !hit) begin $display("FAIL D4b: FDIP installed line did not hit!"); errs++; end
    step_and_check(41, 1'b0);

    // ---- Randomized 100,000-cycle equivalence + SVA stress test ----
    $display("=== Random stress: 100,000 cycles ===");
    begin
      logic [IC_IDX_W-1:0] last_pre_idx;
      logic                last_pre_pc5;
      bit                  last_was_hit;
      last_pre_idx = 8'h00;
      last_pre_pc5 = 1'b0;
      last_was_hit = 1'b0;

      for (int c = 100; c < 100100; c++) begin
        int unsigned r0, r1, r2, r3;
        logic do_fence, do_refetch, do_we, do_dem, do_strad;
        r0 = next_rand(); r1 = next_rand(); r2 = next_rand(); r3 = next_rand();
        clear_inputs();

        do_fence   = ((r0 & 32'hFF) == 32'h00);       // ~0.4% FENCE.I
        do_refetch = ((r0 & 32'h3F) == 32'h01);       // ~1.5% refetch
        do_we      = !do_fence && !do_refetch && ((r0 & 32'h1F) == 32'h02); // ~3% demand refill write
        do_dem     = !do_fence && !do_refetch && !do_we && !fdip_fb_busy && ((r0 & 32'h3) != 0);

        refetch = do_refetch;
        fence_i = do_fence;
        inv_all = do_fence;
        kill1   = do_refetch || do_fence;

        if (do_we) begin
          is_idle = 1'b0;
          we      = 1'b1;
          w_index = 8'(r1[4:0]); // Concentrate in 32 sets for heavy bank/set collisions & duplicate hits
          w_way   = r1[6:5];
          w_tag   = 24'(24'h80000 + {21'd0, r1[9:7]});
          w_line  = {16{32'(r2 ^ r3)}};
        end else begin
          is_idle       = ((r0 & 32'h1F) != 32'h03);
          req_valid_reg = is_idle && !fdip_fb_busy && ((r1 & 32'h7) == 32'h0);
          ppn_valid     = ((r2 & 32'hF) != 0);
          rd_en         = !refetch && (do_dem || req_valid_reg);
          rd_index      = (r1[10]) ? last_pre_idx : 8'(r1[4:0]);
          rd_pc_hi      = (r1[10]) ? last_pre_pc5 : r1[11];
          do_strad      = rd_pc_hi && (rd_index[5:0] != 6'h3f);
          rd_b_need     = do_strad;
          data_rd_en    = !kill1 && is_idle && rd_en;
          cmp_tag       = 24'(24'h80000 + {21'd0, r1[14:12]});
          pre_rd_valid  = !kill1 && ((r2 & 32'h7) != 0);
          pre_rd_pc_lo  = {8'(r2[4:0]), r2[5]};
          // Only assert cmp_valid when ppn_valid && dem_tag_rdy (matches icache_ctl.sv!)
          #1;
          cmp_valid = is_idle && !kill1 && rd_en && ppn_valid && dem_tag_rdy;
        end

        // Drive realistic FDIP traffic (S2 enqueues, L0 ITLB peeks, DCache probe responses, AXI accepts/resps)
        s2_clear  = ((r3 & 32'h7F) == 32'h00);
        s2_en     = ((r3 & 32'h3) != 0);
        s2_va     = {50'd0, 8'(r3[12:8]), 6'd0};
        b_miss_en = ((r3 & 32'hF) == 32'h01);
        b_miss_va = {50'd0, 8'(r3[20:16]), 6'd0};
        peek_ok   = ((r3 & 32'h7) != 0);
        peek_paddr = {24'(24'h80000 + {21'd0, r3[23:21]}), 6'(peek_vaddr[11:6]), 6'd0};

        if (fdip_probe_busy && ((r2 & 32'h3) != 0)) begin
          dc_resp_valid = 1'b1;
          dc_resp_retry = ((r2 & 32'hF) == 32'h1);
          dc_resp_miss  = ((r2 & 32'hF) != 32'h1) && ((r2 & 32'h7) != 0);
        end
        if (fdip_req_valid && ((r2 & 32'h1) == 32'h0)) begin
          mem_req_accepted    = 1'b1;
          mem_req_accepted_id = fdip_req_id;
        end
        if ((r2 & 32'h7) == 32'h5) begin
          mem_resp_valid = 1'b1;
          mem_resp_id    = r2[8] ? 4'd9 : 4'd8;
          mem_resp_line  = {16{32'(r1 ^ c)}};
        end

        step_and_check(c, 1'b1);
        last_pre_idx = pre_rd_pc_lo[8:1];
        last_pre_pc5 = pre_rd_pc_lo[0];

        if (errs >= 20) begin
          $display("ABORT: too many errors (%0d)", errs);
          $fatal(1);
        end
      end
    end

    $display("COV defer=%0d par_peek=%0d we_par=%0d self_heal=%0d fence=%0d fb_wr=%0d fb_dup=%0d fb_abort=%0d l0_hold=%0d",
             cov_defer, cov_par_peek, cov_we_par, cov_self_heal, cov_fence, cov_fb_wr, cov_fb_dup, cov_fb_abort, cov_l0_hold);
    if (errs != 0) begin
      $display("FAIL s4a_icache_tag_eq: %0d errors", errs);
      $fatal(1);
    end
    if (cov_defer == 0 || cov_par_peek == 0 || cov_we_par == 0 || cov_self_heal == 0 ||
        cov_fence == 0 || cov_fb_wr == 0 || cov_l0_hold == 0) begin
      $display("FAIL s4a_icache_tag_eq: missing coverage!");
      $fatal(1);
    end
    $display("PASS s4a_icache_tag_eq (D1-D5 + 100,000 random cycles, 0 errors, all SVAs clean)");
    $finish;
  end

endmodule

`default_nettype wire
