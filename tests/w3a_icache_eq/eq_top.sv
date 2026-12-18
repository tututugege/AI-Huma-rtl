// Dedicated unit equivalence + fault-injection test for Wave 3A (W1, W11, W12):
//   1) icache_ctl: W11 pure-FF mem_resp_ready + SVA + W1 dc_req kill/invalidate suppression
//   2) icache_fdip: W12 3-stage P0/P1(pk_chk_q)/P2 pipeline + pure-FF arr_peek_index/tag
//   3) Registered dc_req_v_q/dc_req_addr_q output channel invariant !(dc_req_v_q && dc_req_v_d)
`default_nettype none

module eq_top;
  import ttg_cfg_pkg::*;
  import icache_pkg::*;

  logic clk = 1'b0;
  always #5 clk = ~clk;

  // =========================================================================
  // Part 1: icache_ctl DUT + Golden Reference
  // =========================================================================
  logic                    c_rst_n;
  logic                    c_refetch, c_itlb_flush, c_fence_i, c_invalidate;
  logic                    c_req_valid_in, c_ppn_valid, c_page_fault;
  logic [XLEN_BITS-1:0]    c_pc;
  logic [IC_TAG_W-1:0]     c_ppn;
  logic                    c_mem_req_ready, c_mem_req_accepted, c_mem_resp_valid;
  logic [IC_TXID_W-1:0]    c_mem_req_accepted_id, c_mem_resp_id;
  logic [IC_LINE_W-1:0]    c_mem_resp_data;
  logic                    c_dc_resp_valid, c_dc_resp_retry, c_dc_resp_miss, c_dc_resp_l2_stale;
  logic [IC_WORD_W-1:0]    c_dc_resp_data;
  logic                    c_dc_probe_busy, c_fdip_fb_busy;
  logic                    c_hit, c_has_invalid;
  logic [IC_WAY_W-1:0]     c_first_invalid, c_repl_way;

  logic                    c_arr_rd_en, c_arr_data_rd_en, c_arr_cmp_valid, c_tw_we, c_inv_all;
  logic [IC_IDX_W-1:0]     c_arr_rd_index, c_tw_index;
  logic [XLEN_BITS-1:0]    c_arr_rd_pc, c_resp_pc;
  logic [IC_WAY_W-1:0]     c_tw_way;
  logic [IC_TAG_W-1:0]     c_tw_tag, c_resp_ppn;
  logic [IC_LINE_W-1:0]    c_tw_line, c_resp_line;
  logic                    c_mmu_req_valid, c_resp_valid, c_f0_from_sram, c_resp_page_fault;
  logic                    c_resp_single_word, c_icache_ready, c_r_req_valid_o, c_demand_idle_req;
  logic                    c_demand_mem_req_step0, c_demand_dc_busy, c_ctl_probe_inflight, c_demand_miss_txv;
  logic [25:0]             c_demand_miss_line;
  logic [XLEN_BITS-13:0]   c_mmu_req_vtag;
  logic                    c_mem_req_valid, c_mem_req_bypass, c_mem_resp_ready, c_dc_req_valid;
  logic [31:0]             c_mem_req_addr, c_dc_req_addr;
  logic [7:0]              c_mem_req_total_size;
  logic [IC_TXID_W-1:0]    c_mem_req_id;

  icache_ctl u_ctl_dut (
    .clk(clk), .rst_n(c_rst_n),
    .refetch(c_refetch), .itlb_flush(c_itlb_flush), .fence_i(c_fence_i), .invalidate(c_invalidate),
    .req_valid_in(c_req_valid_in), .pc(c_pc),
    .ppn_valid(c_ppn_valid), .page_fault(c_page_fault), .ppn(c_ppn),
    .mem_req_ready(c_mem_req_ready), .mem_req_accepted(c_mem_req_accepted),
    .mem_req_accepted_id(c_mem_req_accepted_id),
    .mem_resp_valid(c_mem_resp_valid), .mem_resp_id(c_mem_resp_id), .mem_resp_data(c_mem_resp_data),
    .dc_resp_valid(c_dc_resp_valid), .dc_resp_retry(c_dc_resp_retry),
    .dc_resp_miss(c_dc_resp_miss), .dc_resp_l2_stale(c_dc_resp_l2_stale), .dc_resp_data(c_dc_resp_data),
    .dc_probe_busy(c_dc_probe_busy), .fdip_fb_busy(c_fdip_fb_busy),
    .hit(c_hit), .has_invalid(c_has_invalid), .first_invalid(c_first_invalid), .repl_way(c_repl_way),
    .arr_rd_en(c_arr_rd_en), .arr_data_rd_en(c_arr_data_rd_en),
    .arr_rd_index(c_arr_rd_index), .arr_rd_pc(c_arr_rd_pc), .arr_cmp_valid(c_arr_cmp_valid),
    .tw_we(c_tw_we), .tw_index(c_tw_index), .tw_way(c_tw_way), .tw_tag(c_tw_tag), .tw_line(c_tw_line),
    .inv_all(c_inv_all), .mmu_req_valid(c_mmu_req_valid), .mmu_req_vtag(c_mmu_req_vtag),
    .resp_valid(c_resp_valid), .f0_from_sram(c_f0_from_sram), .resp_pc(c_resp_pc),
    .resp_ppn(c_resp_ppn), .resp_page_fault(c_resp_page_fault),
    .resp_single_word(c_resp_single_word), .resp_line(c_resp_line),
    .icache_ready(c_icache_ready), .r_req_valid_o(c_r_req_valid_o),
    .demand_idle_req(c_demand_idle_req), .demand_mem_req_step0(c_demand_mem_req_step0),
    .demand_dc_busy(c_demand_dc_busy), .ctl_probe_inflight(c_ctl_probe_inflight),
    .demand_miss_txv(c_demand_miss_txv),
    .demand_miss_line(c_demand_miss_line),
    .mem_req_valid(c_mem_req_valid), .mem_req_addr(c_mem_req_addr),
    .mem_req_total_size(c_mem_req_total_size), .mem_req_bypass(c_mem_req_bypass),
    .mem_req_id(c_mem_req_id), .mem_resp_ready(c_mem_resp_ready),
    .dc_req_valid(c_dc_req_valid), .dc_req_addr(c_dc_req_addr)
  );

  // =========================================================================
  // Part 2: icache_fdip DUT + Golden Reference
  // =========================================================================
  logic                    f_rst_n;
  logic                    f_refetch, f_fence_i;
  logic                    f_demand_mem_req_step0, f_demand_dc_busy, f_demand_miss_txv;
  logic [25:0]             f_demand_miss_line;
  logic                    f_demand_tw_we, f_demand_idle_req;
  logic                    f_mem_req_accepted, f_mem_resp_valid;
  logic [IC_TXID_W-1:0]    f_mem_req_accepted_id, f_mem_resp_id;
  logic [IC_LINE_W-1:0]    f_mem_resp_line;
  logic                    f_dc_resp_valid, f_dc_resp_retry, f_dc_resp_miss;
  logic                    f_peek_ok, f_arr_peek_hit;
  logic [31:0]             f_peek_paddr;
  logic                    f_b_miss_en, f_s2_en, f_s2_clear;
  logic [XLEN_BITS-1:0]    f_b_miss_va, f_s2_va;

  logic                    f_fdip_probe_busy, f_fdip_fb_busy, f_fdip_dc_req_valid;
  logic [31:0]             f_fdip_dc_req_addr;
  logic [XLEN_BITS-1:0]    f_peek_vaddr;
  logic [IC_IDX_W-1:0]     f_arr_peek_index;
  logic [IC_TAG_W-1:0]     f_arr_peek_tag;
  logic                    f_fdip_acc, f_fdip_rsp, f_fdip_rsp_raw, f_fdip_busy_req;
  logic                    f_fdip_req_valid;
  logic [31:0]             f_fdip_req_addr;
  logic [IC_TXID_W-1:0]    f_fdip_req_id;
  logic                    f_fdip_fill_we;
  logic [IC_IDX_W-1:0]     f_fdip_fill_index;
  logic [IC_TAG_W-1:0]     f_fdip_fill_tag;
  logic [IC_LINE_W-1:0]    f_fdip_fill_line;

  icache_fdip u_fdip_dut (
    .clk(clk), .rst_n(f_rst_n),
    .refetch(f_refetch), .fence_i(f_fence_i),
    .demand_mem_req_step0(f_demand_mem_req_step0), .demand_dc_busy(f_demand_dc_busy),
    .demand_miss_txv(f_demand_miss_txv), .demand_miss_line(f_demand_miss_line),
    .demand_tw_we(f_demand_tw_we), .demand_idle_req(f_demand_idle_req),
    .mem_req_accepted(f_mem_req_accepted), .mem_req_accepted_id(f_mem_req_accepted_id),
    .mem_resp_valid(f_mem_resp_valid), .mem_resp_id(f_mem_resp_id), .mem_resp_line(f_mem_resp_line),
    .dc_resp_valid(f_dc_resp_valid), .dc_resp_retry(f_dc_resp_retry), .dc_resp_miss(f_dc_resp_miss),
    .fdip_probe_busy(f_fdip_probe_busy), .fdip_fb_busy(f_fdip_fb_busy),
    .fdip_dc_req_valid(f_fdip_dc_req_valid), .fdip_dc_req_addr(f_fdip_dc_req_addr),
    .peek_vaddr(f_peek_vaddr), .peek_ok(f_peek_ok), .peek_paddr(f_peek_paddr),
    .arr_peek_index(f_arr_peek_index), .arr_peek_tag(f_arr_peek_tag), .arr_peek_hit(f_arr_peek_hit),
    .b_miss_en(f_b_miss_en), .b_miss_va(f_b_miss_va),
    .s2_en(f_s2_en), .s2_va(f_s2_va), .s2_clear(f_s2_clear),
    .fdip_acc(f_fdip_acc), .fdip_rsp(f_fdip_rsp), .fdip_rsp_raw(f_fdip_rsp_raw),
    .fdip_busy_req(f_fdip_busy_req), .fdip_req_valid(f_fdip_req_valid),
    .fdip_req_addr(f_fdip_req_addr), .fdip_req_id(f_fdip_req_id),
    .fdip_fill_we(f_fdip_fill_we), .fdip_fill_index(f_fdip_fill_index),
    .fdip_fill_tag(f_fdip_fill_tag), .fdip_fill_line(f_fdip_fill_line)
  );

  // =========================================================================
  // Golden Behavioral Models
  // =========================================================================
  // ---- 1. icache_ctl golden ----
  ic_regs_t g_r;
  logic [IC_LINE_W-1:0] g_resp_line, g_probe_line;
  logic g_dc_req_v_q;
  logic [31:0] g_dc_req_addr_q;

  function automatic ic_regs_t golden_kill(
    input ic_regs_t r,
    input logic mr_ready, input logic mr_acc, input logic [IC_TXID_W-1:0] mr_acc_id,
    input logic mr_rsp_v, input logic [IC_TXID_W-1:0] mr_rsp_id,
    output logic mrr
  );
    ic_regs_t rn;
    logic swap_in, ready_seen_now, acc_now, already_inf, wait_acc, cw_acc;
    logic resp_is_miss, resp_inf, canc_resp, same_cyc, act_resp, orph_resp, drp;
    logic [IC_TXID_N-1:0] dmask, tmask, setb;
    resp_is_miss = mr_rsp_v && r.miss_txv && (mr_rsp_id == r.miss_txid);
    resp_inf     = r.inflight[mr_rsp_id];
    canc_resp    = mr_rsp_v && r.canceled[mr_rsp_id];
    same_cyc     = resp_is_miss && (r.state == IC_SWAP_REQ) && mr_acc && (mr_acc_id == r.miss_txid);
    act_resp     = resp_is_miss && (resp_inf || same_cyc) && !canc_resp;
    orph_resp    = mr_rsp_v && !act_resp && !canc_resp && !resp_inf;
    drp          = canc_resp || orph_resp;
    dmask        = drp ? ic_txid_onehot(mr_rsp_id) : '0;
    mrr          = drp;
    swap_in      = (r.state == IC_SWAP_REQ || r.state == IC_SWAP_WAIT);
    ready_seen_now = (r.state == IC_SWAP_REQ) && mr_ready && r.miss_txv;
    acc_now      = (r.state == IC_SWAP_REQ) && mr_acc && (mr_acc_id == r.miss_txid) && r.miss_txv;
    already_inf  = r.miss_txv && (r.state == IC_SWAP_WAIT || acc_now);
    wait_acc     = r.miss_txv && !already_inf && (r.ready_seen || ready_seen_now);
    cw_acc       = (r.state == IC_CANCEL_WAIT) && mr_acc && r.miss_txv && (mr_acc_id == r.miss_txid);
    tmask        = ic_txid_onehot(r.miss_txid);
    setb         = ((swap_in && already_inf) || cw_acc) ? tmask : '0;
    rn           = r;
    rn.req_valid = 1'b0;
    rn.stale_reissue = 1'b0;
    rn.inflight  = (r.inflight & ~dmask) | setb;
    rn.canceled  = (r.canceled & ~dmask) | setb;
    if (swap_in) begin
      rn.state      = wait_acc ? IC_CANCEL_WAIT : IC_IDLE;
      rn.miss_txv   = wait_acc ? r.miss_txv : 1'b0;
      rn.ready_seen = wait_acc ? (r.ready_seen || ready_seen_now) : 1'b0;
      rn.probe_inflight = 1'b0; rn.probe_done = 1'b0; rn.probe_hit = 1'b0; rn.probe_word = '0;
    end else if (r.state == IC_WAIT_DC || r.state == IC_CANCEL_WAIT) begin
      rn.state = IC_IDLE; rn.miss_txv = 1'b0; rn.ready_seen = 1'b0;
      rn.probe_inflight = 1'b0; rn.probe_done = 1'b0; rn.probe_hit = 1'b0; rn.probe_word = '0;
    end else begin
      rn.state = IC_IDLE;
    end
    rn.ifu_ready = (rn.state == IC_IDLE);
    return rn;
  endfunction

  task automatic check_ctl_step(input int cyc);
    logic kill1, is_idle, unc;
    logic resp_is_miss, resp_inf, canc_resp, same_cyc, act_resp, orph_resp, drp;
    logic [IC_TXID_N-1:0] dmask;
    logic early_done, p_issue, p_take, p_miss, p_hit, p_last, p_step_done, p_step_hit, p_word_we;
    logic p_inf_d, p_done_d, p_hit_d;
    logic [IC_WORD_IDX_W-1:0] p_word_d;
    logic [IC_LINE_W-1:0] probe_line_eff;
    ic_regs_t r_step1, r_next;
    logic exp_mrr, exp_dc_v, exp_mem_req_v, exp_resp_v, exp_tw_we, exp_ic_rdy, exp_demand_dc_busy;
    logic [31:0] exp_dc_a;
    logic req_ready_n, fast_fire_n, slot_rv_d, slot_ifu_d, swap_mrr, swap_mr_v, swap_resp_v, swap_tw_we;
    logic [XLEN_BITS-1:0] slot_pc_d;
    logic swap_line_we;
    logic [IC_LINE_W-1:0] swap_line_d;
    logic unused_mrr;

    kill1   = c_refetch || c_fence_i;
    is_idle = (g_r.state == IC_IDLE);
    unc     = ic_is_uncache(g_r.ppn[IC_TAG_W-1 -: 2]);

    resp_is_miss = c_mem_resp_valid && g_r.miss_txv && (c_mem_resp_id == g_r.miss_txid);
    resp_inf     = g_r.inflight[c_mem_resp_id];
    canc_resp    = c_mem_resp_valid && g_r.canceled[c_mem_resp_id];
    same_cyc     = resp_is_miss && (g_r.state == IC_SWAP_REQ) && c_mem_req_accepted && (c_mem_req_accepted_id == g_r.miss_txid);
    act_resp     = resp_is_miss && (resp_inf || same_cyc) && !canc_resp;
    orph_resp    = c_mem_resp_valid && !act_resp && !canc_resp && !resp_inf;
    drp          = canc_resp || orph_resp;
    dmask        = drp ? ic_txid_onehot(c_mem_resp_id) : '0;

    early_done = g_r.req_valid && unc;
    p_issue    = !early_done && !g_r.probe_done && !g_r.probe_inflight && !c_dc_probe_busy && g_r.req_valid;
    p_take     = !early_done && g_r.probe_inflight && c_dc_resp_valid;
    p_miss     = p_take && !c_dc_resp_retry && c_dc_resp_miss;
    p_hit      = p_take && !c_dc_resp_retry && !c_dc_resp_miss;
    p_last     = (g_r.probe_word == IC_WORD_IDX_W'(IC_WORDS - 1));
    p_word_we  = p_hit;
    p_step_done = early_done ? 1'b1 : (p_miss ? 1'b1 : (p_hit && p_last ? 1'b1 : g_r.probe_done));
    p_step_hit  = early_done ? 1'b0 : (p_miss ? 1'b0 : (p_hit ? 1'b1 : g_r.probe_hit));
    p_inf_d     = early_done ? 1'b0 : (p_take ? 1'b0 : (p_issue ? 1'b1 : g_r.probe_inflight));
    p_done_d    = p_step_done;
    p_hit_d     = p_step_hit;
    p_word_d    = early_done ? '0 : ((p_hit && !p_last) ? (g_r.probe_word + IC_WORD_IDX_W'(1)) : g_r.probe_word);

    probe_line_eff = g_probe_line;
    if (p_word_we) probe_line_eff[IC_WORD_W * g_r.probe_word +: IC_WORD_W] = c_dc_resp_data;

    swap_mrr = 1'b0; swap_mr_v = 1'b0; swap_resp_v = 1'b0; swap_tw_we = 1'b0;
    swap_line_we = 1'b0; swap_line_d = '0;

    if (is_idle) begin
      logic fast, regp, answer, miss_reg, free_any;
      logic [IC_TXID_W-1:0] free_id, alloc_id;
      fast     = !g_r.req_valid && c_req_valid_in && c_ppn_valid;
      regp     = g_r.req_valid && c_ppn_valid;
      answer   = (fast || regp) && (c_page_fault || c_hit);
      miss_reg = regp && !c_page_fault && !c_hit;
      free_any = 1'b0; free_id = '0;
      for (int i = 7; i >= 0; i--) if (!g_r.inflight[i]) begin free_any = 1'b1; free_id = IC_TXID_W'(i); end
      alloc_id = g_r.miss_txv ? g_r.miss_txid : free_id;
      req_ready_n = !g_r.req_valid || (c_ppn_valid && (c_page_fault || c_hit));
      fast_fire_n = fast && answer;
      r_step1 = g_r;
      if (regp && !c_page_fault) r_step1.ppn = c_ppn;
      if (miss_reg && (g_r.miss_txv || free_any)) begin
        r_step1.state = IC_SWAP_REQ; r_step1.miss_txv = 1'b1; r_step1.miss_txid = alloc_id;
        r_step1.ready_seen = 1'b0;
        r_step1.probe_inflight = 1'b0; r_step1.probe_done = 1'b0; r_step1.probe_hit = 1'b0; r_step1.probe_word = '0;
      end
      r_step1.inflight = r_step1.inflight & ~dmask;
      r_step1.canceled = r_step1.canceled & ~dmask;
      exp_resp_v = !kill1 && answer;
      exp_tw_we  = 1'b0;
    end else begin
      logic sw_req, sw_wait, wdc, cw, acc_sel, rsn, stale_r, stale_sw, stale_w, st_inf, st_wa, gnt, to_wdc, fin, cw_acc;
      logic [IC_TXID_N-1:0] tmask;
      logic [IC_WAY_W-1:0] rnext;
      sw_req  = (g_r.state == IC_SWAP_REQ); sw_wait = (g_r.state == IC_SWAP_WAIT);
      wdc     = (g_r.state == IC_WAIT_DC);  cw      = (g_r.state == IC_CANCEL_WAIT);
      acc_sel = c_mem_req_accepted && (c_mem_req_accepted_id == g_r.miss_txid);
      rsn     = sw_req && c_mem_req_ready && g_r.miss_txv;
      stale_r = g_r.probe_inflight && c_dc_resp_valid && c_dc_resp_l2_stale;
      stale_sw = (sw_req || sw_wait) && stale_r;
      stale_w  = wdc && stale_r;
      st_inf   = g_r.miss_txv && (sw_wait || (sw_req && acc_sel));
      st_wa    = g_r.miss_txv && !st_inf && (g_r.ready_seen || rsn);
      gnt      = !stale_sw && ((sw_req && acc_sel && act_resp) || (sw_wait && act_resp));
      to_wdc   = gnt && !p_step_done;
      fin      = (gnt && p_step_done) || (wdc && !stale_w && p_step_done);
      cw_acc   = cw && c_mem_req_accepted && g_r.miss_txv && acc_sel;
      tmask    = ic_txid_onehot(g_r.miss_txid);
      swap_mr_v = sw_req && !acc_sel && !stale_sw;
      swap_mrr  = gnt;
      swap_resp_v = fin;
      swap_tw_we  = fin && !unc;
      rnext = unc ? g_r.replace_idx :
              c_has_invalid ? c_first_invalid :
              (!c_refetch && (c_req_valid_in || g_r.req_valid)) ? c_repl_way : g_r.replace_idx + IC_WAY_W'(1);
      swap_line_we = gnt;
      swap_line_d  = '0;
      if (unc) swap_line_d[IC_WORD_W * g_r.req_pc[IC_OFF_W-1:2] +: IC_WORD_W] = c_mem_resp_data[IC_WORD_W-1:0];
      else     swap_line_d = c_mem_resp_data;

      r_step1 = g_r;
      if (sw_req || sw_wait || wdc) begin
        r_step1.probe_inflight = p_inf_d; r_step1.probe_done = p_done_d;
        r_step1.probe_hit = p_hit_d;      r_step1.probe_word = p_word_d;
      end
      if (rsn) r_step1.ready_seen = 1'b1;
      r_step1.inflight = g_r.inflight & ~dmask;
      r_step1.canceled = g_r.canceled & ~dmask;
      req_ready_n = 1'b0;
      fast_fire_n = 1'b0;
      if (stale_sw) begin
        r_step1.probe_inflight = 1'b0; r_step1.probe_done = 1'b0; r_step1.probe_hit = 1'b0; r_step1.probe_word = '0;
        if (st_inf) begin
          r_step1.inflight = (g_r.inflight & ~dmask) | tmask;
          r_step1.canceled = (g_r.canceled & ~dmask) | tmask;
          r_step1.state = IC_IDLE; r_step1.miss_txv = 1'b0; r_step1.ready_seen = 1'b0;
        end else if (st_wa) begin
          r_step1.state = IC_CANCEL_WAIT; r_step1.stale_reissue = 1'b1;
        end else begin
          r_step1.state = IC_IDLE; r_step1.miss_txv = 1'b0; r_step1.ready_seen = 1'b0;
        end
      end else if (stale_w) begin
        r_step1.state = IC_IDLE; r_step1.miss_txv = 1'b0; r_step1.ready_seen = 1'b0;
        r_step1.probe_inflight = 1'b0; r_step1.probe_done = 1'b0; r_step1.probe_hit = 1'b0; r_step1.probe_word = '0;
      end else begin
        if (sw_req && acc_sel && !act_resp) begin
          r_step1.state = IC_SWAP_WAIT;
          r_step1.inflight = (g_r.inflight & ~dmask) | tmask;
        end
        if (gnt) r_step1.replace_idx = rnext;
        if (to_wdc) begin
          r_step1.state = IC_WAIT_DC; r_step1.miss_txv = 1'b0; r_step1.ready_seen = 1'b0;
          r_step1.inflight = (g_r.inflight & ~dmask) & ~tmask;
        end
        if (fin) begin
          r_step1.state = IC_IDLE; r_step1.miss_txv = 1'b0; r_step1.ready_seen = 1'b0;
          r_step1.probe_inflight = 1'b0; r_step1.probe_done = 1'b0; r_step1.probe_hit = 1'b0; r_step1.probe_word = '0;
          if (g_r.miss_txv) r_step1.inflight = (g_r.inflight & ~dmask) & ~tmask;
          req_ready_n = 1'b1;
        end
        if (cw) begin
          r_step1.state = IC_IDLE; r_step1.miss_txv = 1'b0; r_step1.ready_seen = 1'b0;
          r_step1.probe_inflight = 1'b0; r_step1.probe_done = 1'b0; r_step1.probe_hit = 1'b0; r_step1.probe_word = '0;
          if (cw_acc) begin
            r_step1.inflight = (g_r.inflight & ~dmask) | tmask;
            r_step1.canceled = (g_r.canceled & ~dmask) | tmask;
          end
          req_ready_n = !g_r.stale_reissue;
          r_step1.stale_reissue = 1'b0;
        end
      end
      exp_resp_v = !kill1 && swap_resp_v;
      exp_tw_we  = !kill1 && swap_tw_we;
    end

    // slot step
    if (kill1) begin
      slot_rv_d = 1'b0; slot_pc_d = g_r.req_pc; slot_ifu_d = 1'b0;
    end else if (fast_fire_n) begin
      slot_rv_d = 1'b0; slot_pc_d = g_r.req_pc; slot_ifu_d = 1'b1;
    end else begin
      logic can_acc;
      can_acc = c_req_valid_in && req_ready_n && !g_r.req_valid && is_idle && !g_r.miss_txv;
      slot_rv_d  = can_acc ? 1'b1 : (req_ready_n ? 1'b0 : g_r.req_valid);
      slot_pc_d  = can_acc ? c_pc : g_r.req_pc;
      slot_ifu_d = req_ready_n && !slot_rv_d;
    end
    r_step1.req_valid = slot_rv_d;
    r_step1.req_pc    = slot_pc_d;
    r_step1.ifu_ready = slot_ifu_d;

    if (kill1) r_step1 = golden_kill(g_r, c_mem_req_ready, c_mem_req_accepted, c_mem_req_accepted_id,
                                     c_mem_resp_valid, c_mem_resp_id, unused_mrr);
    if (c_invalidate) r_next = golden_kill(r_step1, c_mem_req_ready, c_mem_req_accepted, c_mem_req_accepted_id,
                                           1'b0, c_mem_resp_id, unused_mrr);
    else              r_next = r_step1;

    exp_mrr = drp || (!kill1 && !is_idle && swap_mrr);
`ifdef FAULT_W11_MRR
    exp_mrr = ~exp_mrr;
`endif
    exp_dc_v = !c_invalidate && !kill1 &&
               (g_r.state == IC_SWAP_REQ || g_r.state == IC_SWAP_WAIT || g_r.state == IC_WAIT_DC) && p_issue;
`ifdef FAULT_W1_DCREQ
    if (c_invalidate) exp_dc_v = (g_r.state == IC_SWAP_REQ || g_r.state == IC_SWAP_WAIT);
`endif
    exp_dc_a = ic_probe_addr(g_r.ppn, g_r.req_pc[11:IC_OFF_W], g_r.probe_word);
    exp_mem_req_v = !c_invalidate && !kill1 && swap_mr_v;
    exp_ic_rdy = !(c_itlb_flush || c_fence_i) && g_r.ifu_ready &&
                 !g_r.req_valid && !g_r.miss_txv && is_idle && !c_fdip_fb_busy;
    exp_demand_dc_busy = ((g_r.state != IC_IDLE) && !g_r.probe_done) || g_r.probe_inflight;

    if (c_mem_resp_ready !== exp_mrr) begin
      $display("FAIL ctl cyc=%0d mem_resp_ready got=%0b exp=%0b", cyc, c_mem_resp_ready, exp_mrr); $fatal(1);
    end
    if (c_dc_req_valid !== exp_dc_v) begin
      $display("FAIL ctl cyc=%0d dc_req_valid got=%0b exp=%0b", cyc, c_dc_req_valid, exp_dc_v); $fatal(1);
    end
    if (c_dc_req_addr !== exp_dc_a) begin
      $display("FAIL ctl cyc=%0d dc_req_addr got=%h exp=%h", cyc, c_dc_req_addr, exp_dc_a); $fatal(1);
    end
    if (c_mem_req_valid !== exp_mem_req_v) begin
      $display("FAIL ctl cyc=%0d mem_req_valid got=%0b exp=%0b", cyc, c_mem_req_valid, exp_mem_req_v); $fatal(1);
    end
    if (c_resp_valid !== exp_resp_v) begin
      $display("FAIL ctl cyc=%0d resp_valid got=%0b exp=%0b", cyc, c_resp_valid, exp_resp_v); $fatal(1);
    end
    if (c_tw_we !== exp_tw_we) begin
      $display("FAIL ctl cyc=%0d tw_we got=%0b exp=%0b", cyc, c_tw_we, exp_tw_we); $fatal(1);
    end
    if (c_icache_ready !== exp_ic_rdy) begin
      $display("FAIL ctl cyc=%0d icache_ready got=%0b exp=%0b", cyc, c_icache_ready, exp_ic_rdy); $fatal(1);
    end
    if (c_demand_dc_busy !== exp_demand_dc_busy || c_ctl_probe_inflight !== g_r.probe_inflight) begin
      $display("FAIL ctl cyc=%0d demand_dc_busy/probe_inflight mismatch", cyc); $fatal(1);
    end
    // Check registered dc_req channel invariant: never back-to-back pulses!
    if (g_dc_req_v_q && exp_dc_v) begin
      $display("FAIL ctl cyc=%0d back-to-back dc_req_valid!", cyc); $fatal(1);
    end

    // Advance golden state on posedge
    @(posedge clk);
    if (!c_rst_n) begin
      g_r = IC_REGS_RESET;
      g_dc_req_v_q = 1'b0; g_dc_req_addr_q = 32'd0;
    end else begin
      if (!kill1 && swap_line_we) g_resp_line = swap_line_d;
      if (!kill1 && p_word_we && (g_r.state != IC_IDLE) && (g_r.state != IC_CANCEL_WAIT))
        g_probe_line[IC_WORD_W * g_r.probe_word +: IC_WORD_W] = c_dc_resp_data;
      g_r = r_next;
      g_dc_req_v_q = exp_dc_v;
      g_dc_req_addr_q = exp_dc_a;
    end
  endtask

  // ---- 2. icache_fdip golden ----
  localparam int FDIP_N = 2;
  localparam int FDIP_Q = 8;
  localparam int VA_BITS = 39;
  localparam int LINE_W = VA_BITS - IC_OFF_W;
  localparam logic [IC_TXID_W-1:0] FDIP_TX_BASE = 4'd8;

  typedef struct {
    logic active, issued, canceled;
    logic [31:0] paddr;
    logic [IC_IDX_W-1:0] index;
    logic [IC_TAG_W-1:0] ptag;
  } g_fslot_t;

  g_fslot_t gf_slots[FDIP_N];
  logic gf_send_v, gf_send_id;
  logic [LINE_W-1:0] gf_q[FDIP_Q];
  logic [2:0] gf_qh;
  logic [3:0] gf_qn;
  logic gf_probe_v, gf_probe_retry, gf_probe_cancel;
  logic [31:0] gf_probe_pa, gf_pk_pa, gf_pk_chk_pa;
  logic [IC_IDX_W-1:0] gf_probe_idx, gf_pk_idx, gf_pk_chk_idx, gf_fb_idx;
  logic gf_pk_v, gf_pk_chk_v, gf_fb_v;
  logic [IC_TAG_W-1:0] gf_fb_tag;
  logic [IC_LINE_W-1:0] gf_fb_line;

  task automatic reset_fdip_golden();
    for (int s = 0; s < FDIP_N; s++) gf_slots[s] = '{default: '0};
    gf_send_v = 0; gf_send_id = 0;
    for (int k = 0; k < FDIP_Q; k++) gf_q[k] = '0;
    gf_qh = 0; gf_qn = 0;
    gf_probe_v = 0; gf_probe_retry = 0; gf_probe_cancel = 0;
    gf_probe_pa = 0; gf_probe_idx = 0;
    gf_pk_v = 0; gf_pk_pa = 0; gf_pk_idx = 0;
    gf_pk_chk_v = 0; gf_pk_chk_pa = 0; gf_pk_chk_idx = 0;
    gf_fb_v = 0; gf_fb_idx = 0; gf_fb_tag = 0; gf_fb_line = 0;
  endtask

  task automatic check_fdip_step(input int cyc);
    g_fslot_t ns[FDIP_N];
    logic n_sv, n_sid, n_pv, n_pr, n_pc, n_pkv, n_chkv, n_fbv;
    logic [31:0] n_ppa, n_pkpa, n_chkpa;
    logic [IC_IDX_W-1:0] n_pidx, n_pkidx, n_chkidx, n_fbidx;
    logic [IC_TAG_W-1:0] n_fbtag;
    logic [IC_LINE_W-1:0] n_fbline;
    logic [LINE_W-1:0] nq[FDIP_Q];
    logic [2:0] nqh;
    logic [3:0] nqn;
    logic exp_acc, exp_rsp_raw, exp_rsp, exp_busy_req, exp_fill_we;
    logic exp_dc_v, exp_req_v;
    logic [31:0] exp_dc_a, exp_req_a;
    logic [IC_TXID_W-1:0] exp_req_id;
    logic [IC_IDX_W-1:0] exp_arr_idx;
    logic [IC_TAG_W-1:0] exp_arr_tag;
    logic free_v, free_id, dup_p, dup_c, canc, acc_s, rsp_s, fb_drain;
    logic [31:0] pk_pa_line;
    logic [IC_IDX_W-1:0] pk_vidx;

    exp_acc = f_mem_req_accepted && (f_mem_req_accepted_id >= FDIP_TX_BASE) &&
              (f_mem_req_accepted_id < FDIP_TX_BASE + IC_TXID_W'(FDIP_N));
    exp_rsp_raw = f_mem_resp_valid && (f_mem_resp_id >= FDIP_TX_BASE) &&
                  (f_mem_resp_id < FDIP_TX_BASE + IC_TXID_W'(FDIP_N));
    exp_rsp = exp_rsp_raw && gf_slots[f_mem_resp_id[0]].active &&
              gf_slots[f_mem_resp_id[0]].issued && !gf_fb_v;
    exp_busy_req = gf_send_v && !exp_acc;
    exp_arr_idx = gf_pk_idx;
    exp_arr_tag = gf_pk_pa[31:12];
`ifdef FAULT_W12_ARR
    if (gf_probe_v) exp_arr_idx = gf_probe_idx;
`endif

    for (int s = 0; s < FDIP_N; s++) ns[s] = gf_slots[s];
    n_sv = gf_send_v; n_sid = gf_send_id;
    n_pv = gf_probe_v; n_pr = gf_probe_retry; n_pc = gf_probe_cancel;
    n_ppa = gf_probe_pa; n_pidx = gf_probe_idx;
    n_pkv = gf_pk_v; n_pkpa = gf_pk_pa; n_pkidx = gf_pk_idx;
    n_chkv = gf_pk_chk_v; n_chkpa = gf_pk_chk_pa; n_chkidx = gf_pk_chk_idx;
    n_fbv = gf_fb_v; n_fbidx = gf_fb_idx; n_fbtag = gf_fb_tag; n_fbline = gf_fb_line;
    exp_fill_we = 1'b0;
    fb_drain = gf_fb_v && !f_fence_i && !f_demand_tw_we && !f_demand_idle_req;
    acc_s = f_mem_req_accepted_id[0];
    rsp_s = f_mem_resp_id[0];

    if (f_fence_i) begin
      n_fbv = 1'b0; n_pr = 1'b0;
      if (gf_probe_v) n_pc = 1'b1;
      for (int s = 0; s < FDIP_N; s++) begin
        if (ns[s].active) begin
          if (ns[s].issued || (n_sv && (n_sid == 1'(s)))) ns[s].canceled = 1'b1;
          else ns[s].active = 1'b0;
        end
      end
    end else if (fb_drain) begin
      exp_fill_we = 1'b1; n_fbv = 1'b0;
    end
    if (exp_acc) begin
      ns[acc_s].issued = 1'b1;
      if (n_sv && (n_sid == acc_s)) n_sv = 1'b0;
    end
    if (exp_rsp) begin
      if (ns[rsp_s].active && !ns[rsp_s].canceled && !f_fence_i) begin
        n_fbv = 1'b1; n_fbidx = ns[rsp_s].index; n_fbtag = ns[rsp_s].ptag; n_fbline = f_mem_resp_line;
      end
      ns[rsp_s] = '{default: '0};
      if (n_sv && (n_sid == rsp_s)) n_sv = 1'b0;
    end

    for (int k = 0; k < FDIP_Q; k++) nq[k] = gf_q[k];
    nqh = f_fence_i ? 3'd0 : gf_qh;
    nqn = f_fence_i ? 4'd0 : gf_qn;
    exp_dc_v = 1'b0; exp_dc_a = 32'd0;

    free_v = !ns[0].active || !ns[1].active;
    free_id = !ns[0].active ? 1'b0 : 1'b1;
    dup_p = (f_demand_miss_txv && (f_demand_miss_line == gf_probe_pa[31:IC_OFF_W])) ||
            (ns[0].active && (ns[0].paddr == gf_probe_pa)) ||
            (ns[1].active && (ns[1].paddr == gf_probe_pa)) ||
            (gf_fb_v && ({gf_fb_tag, gf_fb_idx[5:0]} == gf_probe_pa[31:IC_OFF_W]));

    if (n_pv) begin
      if (f_refetch || f_fence_i) n_pc = 1'b1;
      if (f_dc_resp_valid) begin
        canc = n_pc || f_refetch || f_fence_i;
        n_pv = 1'b0; n_pc = 1'b0;
        if (!canc && f_dc_resp_retry && !f_demand_dc_busy) n_pr = 1'b1;
        else if (!canc && !f_dc_resp_retry && f_dc_resp_miss &&
                 !n_sv && !f_demand_mem_req_step0 && free_v && !dup_p) begin
          ns[free_id] = '{active: 1'b1, issued: 1'b0, canceled: 1'b0,
                          paddr: gf_probe_pa, index: gf_probe_idx, ptag: gf_probe_pa[31:12]};
          n_sv = 1'b1; n_sid = free_id;
        end
      end
    end

    free_v = !ns[0].active || !ns[1].active;
    dup_c = (f_demand_miss_txv && (f_demand_miss_line == gf_pk_chk_pa[31:IC_OFF_W])) ||
            (ns[0].active && (ns[0].paddr == gf_pk_chk_pa)) ||
            (ns[1].active && (ns[1].paddr == gf_pk_chk_pa)) ||
            (gf_fb_v && ({gf_fb_tag, gf_fb_idx[5:0]} == gf_pk_chk_pa[31:IC_OFF_W]));
    if (f_refetch || f_fence_i) begin n_pkv = 1'b0; n_chkv = 1'b0; end
    if (f_refetch || f_fence_i || f_demand_dc_busy) begin
      n_pr = 1'b0;
    end else if (!gf_probe_v && n_pr) begin
      n_pr = 1'b0; n_pv = 1'b1; n_pc = 1'b0;
      exp_dc_v = 1'b1; exp_dc_a = gf_probe_pa;
    end else if (!gf_probe_v && !n_sv && !f_demand_mem_req_step0 && free_v && gf_pk_chk_v) begin
      n_chkv = 1'b0;
      if (!dup_c) begin
        n_pv = 1'b1; n_pc = 1'b0; n_ppa = gf_pk_chk_pa; n_pidx = gf_pk_chk_idx;
        exp_dc_v = 1'b1; exp_dc_a = gf_pk_chk_pa;
      end
    end
    // Stage P1
    if (!f_refetch && !f_fence_i && !gf_pk_chk_v && gf_pk_v) begin
      n_pkv = 1'b0;
`ifdef FAULT_W12_PKCHK
      if (1'b1) begin
`else
      if (!f_arr_peek_hit) begin
`endif
        n_chkv = 1'b1; n_chkpa = gf_pk_pa; n_chkidx = gf_pk_idx;
      end
    end
    // Stage P0
    pk_pa_line = {f_peek_paddr[31:IC_OFF_W], {IC_OFF_W{1'b0}}};
    pk_vidx = gf_q[gf_qh][IC_IDX_W-1:0];
    if (!f_refetch && !f_fence_i && (!gf_pk_v || !gf_pk_chk_v) && (nqn != 4'd0)) begin
      nqh = nqh + 3'd1; nqn = nqn - 4'd1;
      if (f_peek_ok && pk_pa_line[31]) begin
        n_pkv = 1'b1; n_pkpa = pk_pa_line; n_pkidx = pk_vidx;
      end
    end

    exp_req_v = n_sv;
    exp_req_a = ns[n_sid].paddr;
    exp_req_id = FDIP_TX_BASE + IC_TXID_W'(n_sid);

    // Stage 2 queue enqueues
    if (f_b_miss_en) begin
      logic [LINE_W-1:0] lv; logic dup; logic [2:0] idx_t;
      lv = f_b_miss_va[VA_BITS-1:IC_OFF_W]; dup = 1'b0;
      for (int k = 0; k < FDIP_Q; k++) begin
        idx_t = 3'(k) - nqh;
        if (4'(idx_t) < nqn && nq[k] == lv) dup = 1'b1;
      end
      if (!dup) begin
        if (nqn >= 4'd8) begin nqh = nqh + 3'd1; nqn = nqn - 4'd1; end
        nq[nqh + nqn[2:0]] = lv; nqn = nqn + 4'd1;
      end
    end
    if (f_s2_clear) begin nqh = 3'd0; nqn = 4'd0; end
    if (f_s2_en) begin
      logic [LINE_W-1:0] lv; logic dup; logic [2:0] idx_t;
      lv = f_s2_va[VA_BITS-1:IC_OFF_W]; dup = 1'b0;
      for (int k = 0; k < FDIP_Q; k++) begin
        idx_t = 3'(k) - nqh;
        if (4'(idx_t) < nqn && nq[k] == lv) dup = 1'b1;
      end
      if (!dup) begin
        if (nqn >= 4'd8) begin nqh = nqh + 3'd1; nqn = nqn - 4'd1; end
        nq[nqh + nqn[2:0]] = lv; nqn = nqn + 4'd1;
      end
    end

    if (f_arr_peek_index !== exp_arr_idx || f_arr_peek_tag !== exp_arr_tag) begin
      $display("FAIL fdip cyc=%0d arr_peek got=(%h,%h) exp=(%h,%h)", cyc, f_arr_peek_index, f_arr_peek_tag, exp_arr_idx, exp_arr_tag); $fatal(1);
    end
    if (f_fdip_dc_req_valid !== exp_dc_v || f_fdip_dc_req_addr !== exp_dc_a) begin
      $display("FAIL fdip cyc=%0d dc_req got=(%0b,%h) exp=(%0b,%h)", cyc, f_fdip_dc_req_valid, f_fdip_dc_req_addr, exp_dc_v, exp_dc_a); $fatal(1);
    end
    if (f_fdip_req_valid !== exp_req_v || f_fdip_req_addr !== exp_req_a || f_fdip_req_id !== exp_req_id) begin
      $display("FAIL fdip cyc=%0d mem_req got=(%0b,%h,%h) exp=(%0b,%h,%h)", cyc, f_fdip_req_valid, f_fdip_req_addr, f_fdip_req_id, exp_req_v, exp_req_a, exp_req_id); $fatal(1);
    end
    if (f_fdip_fill_we !== exp_fill_we || f_fdip_acc !== exp_acc || f_fdip_rsp !== exp_rsp ||
        f_fdip_rsp_raw !== exp_rsp_raw || f_fdip_busy_req !== exp_busy_req ||
        f_fdip_probe_busy !== gf_probe_v || f_fdip_fb_busy !== gf_fb_v) begin
      $display("FAIL fdip cyc=%0d ctrl mismatch", cyc); $fatal(1);
    end

    @(posedge clk);
    if (!f_rst_n) begin
      reset_fdip_golden();
    end else begin
      for (int s = 0; s < FDIP_N; s++) gf_slots[s] = ns[s];
      gf_send_v = n_sv; gf_send_id = n_sid;
      gf_probe_v = n_pv; gf_probe_retry = n_pr; gf_probe_cancel = n_pc;
      gf_probe_pa = n_ppa; gf_probe_idx = n_pidx;
      gf_pk_v = n_pkv; gf_pk_pa = n_pkpa; gf_pk_idx = n_pkidx;
      gf_pk_chk_v = n_chkv; gf_pk_chk_pa = n_chkpa; gf_pk_chk_idx = n_chkidx;
      gf_fb_v = n_fbv; gf_fb_idx = n_fbidx; gf_fb_tag = n_fbtag; gf_fb_line = n_fbline;
      for (int k = 0; k < FDIP_Q; k++) gf_q[k] = nq[k];
      gf_qh = nqh; gf_qn = nqn;
    end
  endtask

  // =========================================================================
  // Test Driver
  // =========================================================================
  int unsigned rng = 32'h5A3C_91E7;
  int unsigned cov_ctl_swap = 0, cov_ctl_inv_swap = 0, cov_ctl_w11_idle_inv = 0;
  int unsigned cov_fdip_p0 = 0, cov_fdip_p1 = 0, cov_fdip_p2 = 0, cov_fdip_fill = 0;
  function automatic int unsigned next_rng();
    rng ^= rng << 13; rng ^= rng >> 17; rng ^= rng << 5;
    return rng;
  endfunction

  initial begin
    int unsigned r0, r1, r2;
    // Reset both DUTs
    c_rst_n = 0; f_rst_n = 0;
    c_refetch = 0; c_itlb_flush = 0; c_fence_i = 0; c_invalidate = 0;
    c_req_valid_in = 0; c_pc = 0; c_ppn_valid = 0; c_page_fault = 0; c_ppn = 0;
    c_mem_req_ready = 0; c_mem_req_accepted = 0; c_mem_req_accepted_id = 0;
    c_mem_resp_valid = 0; c_mem_resp_id = 0; c_mem_resp_data = '0;
    c_dc_resp_valid = 0; c_dc_resp_retry = 0; c_dc_resp_miss = 0; c_dc_resp_l2_stale = 0; c_dc_resp_data = 0;
    c_dc_probe_busy = 0; c_fdip_fb_busy = 0;
    c_hit = 0; c_has_invalid = 0; c_first_invalid = 0; c_repl_way = 0;

    f_refetch = 0; f_fence_i = 0;
    f_demand_mem_req_step0 = 0; f_demand_dc_busy = 0; f_demand_miss_txv = 0; f_demand_miss_line = 0;
    f_demand_tw_we = 0; f_demand_idle_req = 0;
    f_mem_req_accepted = 0; f_mem_req_accepted_id = 0;
    f_mem_resp_valid = 0; f_mem_resp_id = 0; f_mem_resp_line = '0;
    f_dc_resp_valid = 0; f_dc_resp_retry = 0; f_dc_resp_miss = 0;
    f_peek_ok = 0; f_peek_paddr = 0; f_arr_peek_hit = 0;
    f_b_miss_en = 0; f_b_miss_va = 0; f_s2_en = 0; f_s2_va = 0; f_s2_clear = 0;

    g_r = IC_REGS_RESET; g_resp_line = '0; g_probe_line = '0;
    g_dc_req_v_q = 0; g_dc_req_addr_q = 0;
    reset_fdip_golden();

    repeat (3) @(posedge clk);
    #1;
    c_rst_n = 1; f_rst_n = 1;

    // ---- 1. Directed W11/W1 checks on icache_ctl ----
    // Verify hit/invalidate independence of mem_resp_ready, and invalidate/kill1 suppression of dc_req_valid
    for (int cyc = 0; cyc < 50000; cyc++) begin
      r0 = next_rng();
      r1 = next_rng();
      r2 = next_rng();
      @(negedge clk);
      c_refetch      = (r0[3:0] == 4'd0);
      c_fence_i      = (r0[7:4] == 4'd1);
      c_itlb_flush   = c_refetch && r0[8];
      c_invalidate   = !c_refetch && (r0[11:9] == 3'd0); // predecode flush
      c_req_valid_in = r0[12];
      c_pc           = {32'd0, 12'h800, r1[19:0]};
      c_ppn_valid    = (r0[14:13] != 2'd0);
      c_page_fault   = (r0[17:15] == 3'd0);
      c_ppn          = (r0[18] ? 20'h80000 : 20'h00001) | {16'd0, r1[23:20]};
      c_hit          = r0[19];
      c_has_invalid  = r0[20];
      c_first_invalid = r0[22:21];
      c_repl_way     = r0[24:23];
      c_dc_probe_busy = (r0[26:25] == 2'd0);
      c_fdip_fb_busy  = (r0[28:27] == 2'd0);
      c_mem_req_ready = r1[0];
      // Protocol-valid AXI accept: only accept an actual demand request in IC_SWAP_REQ or IC_CANCEL_WAIT
      c_mem_req_accepted = r1[1] && (g_r.state == IC_SWAP_REQ || g_r.state == IC_CANCEL_WAIT) && g_r.miss_txv;
      c_mem_req_accepted_id = g_r.miss_txid;
      // Protocol-valid AXI resp: return an inflight txid or an occasional orphan (never a brand-new idle_alloc_id)
      c_mem_resp_valid = r1[2] && (|g_r.inflight);
      c_mem_resp_id    = r1[6:3] & 4'h7;
      if (c_mem_resp_valid && !g_r.inflight[c_mem_resp_id]) begin
        for (int i = 0; i < 8; i++) if (g_r.inflight[i]) c_mem_resp_id = IC_TXID_W'(i);
      end
      c_mem_resp_data = {16{r2}};
      c_dc_resp_valid = r1[7] && g_r.probe_inflight;
      c_dc_resp_retry = r1[8];
      c_dc_resp_miss  = r1[9];
      c_dc_resp_l2_stale = (r1[13:10] == 4'd0) && !c_dc_resp_retry;
      c_dc_resp_data  = r2;
      #1;
      if (g_r.state == IC_SWAP_REQ || g_r.state == IC_SWAP_WAIT) cov_ctl_swap++;
      if ((g_r.state == IC_SWAP_REQ || g_r.state == IC_SWAP_WAIT) && c_invalidate) cov_ctl_inv_swap++;
      if ((g_r.state == IC_IDLE) && !(c_refetch || c_fence_i) && c_invalidate) cov_ctl_w11_idle_inv++;
      check_ctl_step(cyc);
    end

    // ---- 2. Directed + Random W12 checks on icache_fdip (50,000 cycles) ----
    for (int cyc = 0; cyc < 50000; cyc++) begin
      r0 = next_rng();
      r1 = next_rng();
      r2 = next_rng();
      @(negedge clk);
      f_refetch = (r0[4:0] == 5'd0);
      f_fence_i = (r0[9:5] == 5'd1);
      f_demand_mem_req_step0 = (r0[11:10] == 2'd0);
      f_demand_dc_busy       = (r0[13:12] == 2'd0);
      f_demand_miss_txv      = r0[14];
      f_demand_miss_line     = {20'h80000, r1[5:0]};
      f_demand_tw_we         = (r0[16:15] == 2'd0);
      f_demand_idle_req      = r0[17];
      f_mem_req_accepted     = r0[18];
      f_mem_req_accepted_id  = r0[19] ? 4'd8 : (r0[20] ? 4'd9 : 4'd2);
      f_mem_resp_valid       = r0[21];
      f_mem_resp_id          = r0[22] ? 4'd8 : (r0[23] ? 4'd9 : 4'd3);
      f_mem_resp_line        = {16{r2}};
      f_dc_resp_valid        = r0[24];
      f_dc_resp_retry        = r0[25];
      f_dc_resp_miss         = r0[26];
      f_peek_ok              = (r0[28:27] != 2'd0);
      f_peek_paddr           = {1'b1, 19'd0, r1[11:6], 6'd0};
      f_arr_peek_hit         = r0[29];
      f_b_miss_en            = (r1[13:12] == 2'd0);
      f_b_miss_va            = {25'd0, 20'h80000, r1[19:14], 6'd0};
      f_s2_en                = (r1[21:20] == 2'd0);
      f_s2_va                = {25'd0, 20'h80000, r1[27:22], 6'd0};
      f_s2_clear             = (r1[31:28] == 4'd0);
      #1;
      if (gf_pk_v) cov_fdip_p0++;
      if (gf_pk_chk_v) cov_fdip_p1++;
      if (f_fdip_dc_req_valid) cov_fdip_p2++;
      if (f_fdip_fill_we) cov_fdip_fill++;
      check_fdip_step(cyc);
    end

    if (cov_ctl_swap < 100 || cov_ctl_inv_swap < 10 || cov_ctl_w11_idle_inv < 100 ||
        cov_fdip_p0 < 100 || cov_fdip_p1 < 100 || cov_fdip_p2 < 100 || cov_fdip_fill < 50) begin
      $display("FAIL coverage too low: swap=%0d inv_swap=%0d idle_inv=%0d p0=%0d p1=%0d p2=%0d fill=%0d",
               cov_ctl_swap, cov_ctl_inv_swap, cov_ctl_w11_idle_inv, cov_fdip_p0, cov_fdip_p1, cov_fdip_p2, cov_fdip_fill);
      $fatal(1);
    end
    $display("PASS w3a_icache_eq: ctl 50k (swap=%0d inv_swap=%0d idle_inv=%0d) + fdip 50k (p0=%0d p1=%0d p2=%0d fill=%0d)",
             cov_ctl_swap, cov_ctl_inv_swap, cov_ctl_w11_idle_inv, cov_fdip_p0, cov_fdip_p1, cov_fdip_p2, cov_fdip_fill);
    $finish;
  end
endmodule
`default_nettype wire
