// Ref: front-end/icache/icache_module.cpp  class ICache (F0 control, 1RW miss/probe FSM, kill merge)
`default_nettype none

module icache_ctl import ttg_cfg_pkg::*; import icache_pkg::*; (
  input  logic                    clk,
  input  logic                    rst_n,
  input  logic                    refetch,
  input  logic                    itlb_flush,
  input  logic                    fence_i,
  input  logic                    invalidate,
  input  logic                    req_valid_in,
  input  logic [XLEN_BITS-1:0]    pc,
  input  logic                    ppn_valid,
  input  logic                    page_fault,
  input  logic [IC_TAG_W-1:0]     ppn,
  input  logic                    mem_req_ready,
  input  logic                    mem_req_accepted,
  input  logic [IC_TXID_W-1:0]    mem_req_accepted_id,
  input  logic                    mem_resp_valid,
  input  logic [IC_TXID_W-1:0]    mem_resp_id,
  input  logic [IC_LINE_W-1:0]    mem_resp_data,
  input  logic                    dc_resp_valid,
  input  logic                    dc_resp_retry,
  input  logic                    dc_resp_miss,
  input  logic                    dc_resp_l2_stale,
  input  logic [IC_WORD_W-1:0]    dc_resp_data,
  input  logic                    dc_probe_busy,
  input  logic                    fdip_fb_busy,
  input  logic                    tag_rdy,
  input  logic                    hit,
  input  logic                    has_invalid,
  input  logic [IC_WAY_W-1:0]     first_invalid,
  input  logic [IC_WAY_W-1:0]     repl_way,
  output logic                    arr_rd_en,
  output logic                    arr_data_rd_en,
  output logic [IC_IDX_W-1:0]     arr_rd_index,
  output logic [XLEN_BITS-1:0]    arr_rd_pc,
  output logic                    arr_cmp_valid,
  output logic                    tw_we,
  output logic [IC_IDX_W-1:0]     tw_index,
  output logic [IC_WAY_W-1:0]     tw_way,
  output logic [IC_TAG_W-1:0]     tw_tag,
  output logic [IC_LINE_W-1:0]    tw_line,
  output logic                    inv_all,
  output logic                    mmu_req_valid,
  output logic [XLEN_BITS-13:0]   mmu_req_vtag,
  output logic                    resp_valid,
  output logic                    f0_from_sram,
  output logic [XLEN_BITS-1:0]    resp_pc,
  output logic [IC_TAG_W-1:0]     resp_ppn,
  output logic                    resp_page_fault,
  output logic                    resp_single_word,
  output logic [IC_LINE_W-1:0]    resp_line,
  output logic                    icache_ready,
  output logic                    is_idle_o,
  output logic                    r_req_valid_o,
  output logic                    demand_idle_req,
  output logic                    demand_mem_req_step0,
  output logic                    demand_dc_busy,
  output logic                    ctl_probe_inflight,
  output logic                    demand_miss_txv,
  output logic [PA_LINE_BITS-1:0] demand_miss_line,
  output logic                    mem_req_valid,
  output logic [PA_BITS-1:0]      mem_req_addr,
  output logic [7:0]              mem_req_total_size,
  output logic                    mem_req_bypass,
  output logic [IC_TXID_W-1:0]    mem_req_id,
  output logic                    mem_resp_ready,
  output logic                    dc_req_valid,
  output logic [PA_BITS-1:0]      dc_req_addr
);

  ic_regs_t r_q, r_d;
  logic [IC_LINE_W-1:0] resp_line_q, probe_line_q;
  logic kill1;
  assign kill1 = refetch || fence_i;

  logic active_resp, drop_resp;
  logic [IC_TXID_N-1:0] drop_mask;
  icache_txn u_txn (
    .resp_valid(mem_resp_valid), .resp_id(mem_resp_id), .inflight(r_q.inflight), .canceled(r_q.canceled),
    .miss_txv(r_q.miss_txv), .miss_txid(r_q.miss_txid), .state_swap_req(r_q.state == IC_SWAP_REQ),
    .req_accepted(mem_req_accepted), .req_accepted_id(mem_req_accepted_id),
    .active_resp, .drop_resp, .drop_mask
  );

  logic p_dc_req_valid, p_step_done, p_step_hit, p_word_we, p_infl_d, p_done_d, p_hit_d;
  logic [PA_BITS-1:0] p_dc_req_addr;
  logic [IC_WORD_IDX_W-1:0] p_word_d;
  icache_probe u_probe (
    .req_valid(r_q.req_valid), .ppn(r_q.ppn), .req_pg_idx(r_q.req_pc[11:IC_OFF_W]),
    .probe_inflight(r_q.probe_inflight), .probe_done(r_q.probe_done),
    .probe_hit(r_q.probe_hit), .probe_word(r_q.probe_word),
    .dc_probe_busy, .dc_resp_valid, .dc_resp_retry, .dc_resp_miss,
    .dc_req_valid(p_dc_req_valid), .dc_req_addr(p_dc_req_addr),
    .step_done(p_step_done), .step_hit(p_step_hit), .word_we(p_word_we),
    .probe_inflight_d(p_infl_d), .probe_done_d(p_done_d), .probe_hit_d(p_hit_d), .probe_word_d(p_word_d)
  );

  logic [IC_LINE_W-1:0] probe_line_eff;
  always_comb begin
    probe_line_eff = probe_line_q;
    for (int w = 0; w < IC_WORDS; w++) begin
      if (p_word_we && (r_q.probe_word == IC_WORD_IDX_W'(w))) begin
        probe_line_eff[IC_WORD_W * w +: IC_WORD_W] = dc_resp_data;
      end
    end
  end

  ic_regs_t idle_r_n;
  logic idle_resp_valid, idle_resp_pf, idle_req_ready, idle_fast_fire;
  logic [XLEN_BITS-1:0] idle_resp_pc;
  icache_idle u_idle (
    .r(r_q), .req_valid_in, .pc, .ppn_valid, .page_fault, .ppn, .tag_rdy, .hit,
    .r_n(idle_r_n), .resp_valid(idle_resp_valid), .resp_pc(idle_resp_pc),
    .resp_page_fault(idle_resp_pf), .req_ready(idle_req_ready), .fast_fire(idle_fast_fire)
  );

  ic_regs_t swap_r_n;
  logic swap_req_ready, swap_mem_req_valid, swap_mem_resp_ready, swap_resp_valid, swap_single, swap_line_we, swap_tw_we;
  logic [IC_LINE_W-1:0] swap_resp_line, swap_line_d, swap_tw_line;
  logic [IC_WAY_W-1:0] swap_tw_way;
  icache_swap u_swap (
    .r(r_q), .mem_req_ready, .mem_req_accepted, .mem_req_accepted_id, .mem_resp_data, .active_resp, .drop_mask,
    .step_done(p_step_done), .step_hit(p_step_hit), .probe_inflight_d(p_infl_d), .probe_done_d(p_done_d),
    .probe_hit_d(p_hit_d), .probe_word_d(p_word_d), .dc_resp_valid, .dc_resp_l2_stale,
    .probe_line_eff, .resp_line_q, .has_invalid, .first_invalid,
    .rd_valid(arr_rd_en), .repl_way,
    .r_n(swap_r_n), .req_ready(swap_req_ready), .mem_req_valid(swap_mem_req_valid),
    .mem_resp_ready(swap_mem_resp_ready), .resp_valid(swap_resp_valid), .resp_single_word(swap_single),
    .resp_line(swap_resp_line), .resp_line_we(swap_line_we), .resp_line_d(swap_line_d),
    .tw_we(swap_tw_we), .tw_way(swap_tw_way), .tw_line(swap_tw_line)
  );

  logic is_idle, req_ready_n, fast_fire_n, slot_rv_d, slot_ifu_d;
  logic [XLEN_BITS-1:0] slot_pc_d;
  assign is_idle     = (r_q.state == IC_IDLE);
  assign req_ready_n = is_idle ? idle_req_ready : swap_req_ready;
  assign fast_fire_n = is_idle && idle_fast_fire;
  icache_slot u_slot (
    .r_req_valid(r_q.req_valid), .r_req_pc(r_q.req_pc), .r_state(r_q.state), .r_miss_txv(r_q.miss_txv),
    .kill(kill1), .req_valid_in, .pc, .req_ready(req_ready_n), .fast_fire(fast_fire_n),
    .req_valid_d(slot_rv_d), .req_pc_d(slot_pc_d), .ifu_ready_d(slot_ifu_d), .mmu_req_valid, .mmu_req_vtag
  );

  // Parallelize u_k1 (invalidate kill) off the ITLB -> icache_arr/u_hit -> u_idle critical path:
  // When is_idle && !kill1, u_idle can only leave state=IC_IDLE or enter IC_SWAP_REQ with alloc_id
  // (which depends solely on registered r_q.inflight). Run k1 on both registered-only candidates in
  // parallel with ITLB/Tag lookup and mux at the end using the 1-bit idle_enter_swap flag.
  logic [IC_TXID_N-1:0] idle_free_oh;
  logic [IC_TXID_W-1:0] idle_free_id, idle_alloc_id;
  logic                 unused_idle_free_any, idle_enter_swap;
  ttg_first_set #(.N(IC_TXID_N)) u_idle_free (
    .req(~r_q.inflight & 16'h00FF), .onehot(idle_free_oh), .any(unused_idle_free_any)
  );
  ttg_onehot_to_idx #(.N(IC_TXID_N)) u_idle_free_idx (.onehot(idle_free_oh), .idx(idle_free_id));
  assign idle_alloc_id   = r_q.miss_txv ? r_q.miss_txid : idle_free_id;
  assign idle_enter_swap = is_idle && (idle_r_n.state == IC_SWAP_REQ);

  ic_regs_t k0_r_n, k1_a_in, k1_b_in, k1_a_r_n, k1_b_r_n, k1_r_n, n_regs, r1;
  logic unused_k0_mrr, unused_k1_a_mrr, unused_k1_b_mrr;
  icache_kill u_k0 (
    .r(r_q), .mem_req_ready, .mem_req_accepted, .mem_req_accepted_id, .mem_resp_valid, .mem_resp_id,
    .r_n(k0_r_n), .mem_resp_ready(unused_k0_mrr)
  );
  always_comb begin
    ic_regs_t idle_base, swap_base;
    idle_base          = r_q;
    idle_base.inflight = r_q.inflight & ~drop_mask;
    idle_base.canceled = r_q.canceled & ~drop_mask;
    swap_base          = swap_r_n;
    swap_base.req_valid = slot_rv_d;
    swap_base.req_pc    = slot_pc_d;
    swap_base.ifu_ready = slot_ifu_d;

    k1_a_in            = kill1 ? k0_r_n : (is_idle ? idle_base : swap_base);
    k1_b_in            = idle_base;
    k1_b_in.state      = IC_SWAP_REQ;
    k1_b_in.miss_txv   = 1'b1;
    k1_b_in.miss_txid  = idle_alloc_id;
    k1_b_in.ready_seen = 1'b0;
    k1_b_in.probe_inflight = 1'b0; k1_b_in.probe_done = 1'b0; k1_b_in.probe_hit = 1'b0; k1_b_in.probe_word = '0;
  end
  // W11: mem_resp_ready is decided purely by Step-1 (pure FF r_q + mem_resp_id, independent of invalidate and
  // idle_enter_swap / icache_arr hit). Step-1 already cleared inflight/canceled on accepted responses, so u_k1_a/b
  // see mem_resp_valid = 1'b0 and preserve any unaccepted canceled txid until next cycle.
  icache_kill u_k1_a (
    .r(k1_a_in), .mem_req_ready, .mem_req_accepted, .mem_req_accepted_id,
    .mem_resp_valid(1'b0), .mem_resp_id(mem_resp_id),
    .r_n(k1_a_r_n), .mem_resp_ready(unused_k1_a_mrr)
  );
  icache_kill u_k1_b (
    .r(k1_b_in), .mem_req_ready, .mem_req_accepted, .mem_req_accepted_id,
    .mem_resp_valid(1'b0), .mem_resp_id(mem_resp_id),
    .r_n(k1_b_r_n), .mem_resp_ready(unused_k1_b_mrr)
  );

  always_comb begin
    n_regs = is_idle ? idle_r_n : swap_r_n;
    if (is_idle) begin
      n_regs.inflight = idle_r_n.inflight & ~drop_mask;
      n_regs.canceled = idle_r_n.canceled & ~drop_mask;
    end
    n_regs.req_valid = slot_rv_d;
    n_regs.req_pc    = slot_pc_d;
    n_regs.ifu_ready = slot_ifu_d;
    r1     = kill1 ? k0_r_n : n_regs;
    k1_r_n = (!kill1 && idle_enter_swap) ? k1_b_r_n : k1_a_r_n;
    if (!kill1 && is_idle) begin
      k1_r_n.req_pc = slot_pc_d;
      k1_r_n.ppn    = r1.ppn;
    end
    r_d    = invalidate ? k1_r_n : r1;
  end

`ifndef SYNTHESIS
  ic_regs_t ref_k1_r_n, unused_ref_a_r_n, unused_ref_b_r_n;
  logic     unused_ref_k1_mrr, ref_k1_a_mrr, ref_k1_b_mrr;
  icache_kill u_k1_ref (
    .r(r1), .mem_req_ready, .mem_req_accepted, .mem_req_accepted_id,
    .mem_resp_valid(1'b0), .mem_resp_id(mem_resp_id),
    .r_n(ref_k1_r_n), .mem_resp_ready(unused_ref_k1_mrr)
  );
  // W11 invariant check: even with live mem_resp_valid, a newly allocated idle_alloc_id cannot have an
  // in-flight response returning in the same cycle, so k1_b_mrr == k1_a_mrr holds unconditionally.
  icache_kill u_k1_a_mrr_chk (
    .r(k1_a_in), .mem_req_ready, .mem_req_accepted, .mem_req_accepted_id, .mem_resp_valid, .mem_resp_id,
    .r_n(unused_ref_a_r_n), .mem_resp_ready(ref_k1_a_mrr)
  );
  icache_kill u_k1_b_mrr_chk (
    .r(k1_b_in), .mem_req_ready, .mem_req_accepted, .mem_req_accepted_id, .mem_resp_valid, .mem_resp_id,
    .r_n(unused_ref_b_r_n), .mem_resp_ready(ref_k1_b_mrr)
  );
  assert property (@(posedge clk) disable iff (!rst_n)
    invalidate |-> (k1_r_n == ref_k1_r_n));
  assert property (@(posedge clk) disable iff (!rst_n)
    (is_idle && !kill1 && invalidate) |-> (ref_k1_b_mrr == ref_k1_a_mrr));
  assert property (@(posedge clk) disable iff (!rst_n)
    (unused_k0_mrr == drop_resp));
`endif

  always_ff @(posedge clk) begin
    if (!rst_n) r_q <= IC_REGS_RESET;
    else        r_q <= r_d;
  end

  logic resp_line_we, probe_we;
  assign resp_line_we = !kill1 && swap_line_we;
  assign probe_we     = !kill1 && p_word_we && (r_q.state != IC_IDLE) && (r_q.state != IC_CANCEL_WAIT);

  always_ff @(posedge clk) begin
    if (resp_line_we) resp_line_q <= swap_line_d;
  end
  for (genvar w = 0; w < IC_WORDS; w++) begin : g_probe_word
    always_ff @(posedge clk) begin
      if (probe_we && (r_q.probe_word == IC_WORD_IDX_W'(w))) probe_line_q[IC_WORD_W * w +: IC_WORD_W] <= dc_resp_data;
    end
  end

  logic unc;
  assign unc = ic_is_uncache(r_q.ppn[IC_TAG_W-1:18]);

  always_comb begin
    arr_rd_pc            = r_q.req_valid ? r_q.req_pc : pc;
    arr_rd_en            = !refetch && (req_valid_in || r_q.req_valid);
    arr_data_rd_en       = !kill1 && is_idle && (req_valid_in || r_q.req_valid);
    arr_rd_index         = arr_rd_pc[IC_OFF_W +: IC_IDX_W];
    arr_cmp_valid        = is_idle && !kill1 && ppn_valid && !page_fault && (r_q.req_valid || req_valid_in) && tag_rdy;
    inv_all              = fence_i;
    tw_we                = !kill1 && swap_tw_we;
    tw_index             = r_q.req_pc[IC_OFF_W +: IC_IDX_W];
    tw_way               = swap_tw_way;
    tw_tag               = r_q.ppn;
    tw_line              = swap_tw_line;
    f0_from_sram         = !kill1 && is_idle && idle_resp_valid && !idle_resp_pf;
    resp_valid           = !kill1 && (is_idle ? idle_resp_valid : swap_resp_valid);
    resp_pc              = is_idle ? idle_resp_pc : r_q.req_pc;
    resp_ppn             = is_idle ? ppn : r_q.ppn;
    resp_page_fault      = is_idle && idle_resp_pf;
    resp_single_word     = !is_idle && swap_single;
    resp_line            = swap_resp_line;
    is_idle_o            = is_idle;
    r_req_valid_o        = r_q.req_valid;
    demand_idle_req      = is_idle && r_q.req_valid;
    icache_ready         = !(itlb_flush || fence_i) && r_q.ifu_ready &&
                           !r_q.req_valid && !r_q.miss_txv && is_idle && !fdip_fb_busy;
    demand_mem_req_step0 = !kill1 && swap_mem_req_valid;
    demand_miss_txv      = r_q.miss_txv;
    demand_miss_line     = {r_q.ppn, r_q.req_pc[11:IC_OFF_W]};
  end

  logic n_dc_v;
  always_comb begin
    n_dc_v             = (r_q.state == IC_SWAP_REQ || r_q.state == IC_SWAP_WAIT || r_q.state == IC_WAIT_DC) &&
                         p_dc_req_valid;
    demand_dc_busy     = ((r_q.state != IC_IDLE) && !r_q.probe_done) || r_q.probe_inflight;
    ctl_probe_inflight = r_q.probe_inflight;
    mem_req_valid      = !invalidate && !kill1 && swap_mem_req_valid;
    mem_req_addr       = ic_req_mem_addr(r_q.ppn, r_q.req_pc[11:0]);
    mem_req_total_size = unc ? 8'd3 : 8'(IC_LINE_W / 8 - 1);
    mem_req_bypass     = unc;
    mem_req_id         = r_q.miss_txid;
    // W11: pure-FF r_q + mem_resp_id/mem_req_accepted/dc_resp_l2_stale/kill1 (zero hit/u_arr/invalidate path!)
    mem_resp_ready     = drop_resp || (!kill1 && !is_idle && swap_mem_resp_ready);
    // W1: no dead-on-arrival probe on kill1/invalidate; dc_req_addr is pure-FF (registered at icache.sv output)
    dc_req_valid       = !invalidate && !kill1 && n_dc_v;
    dc_req_addr        = p_dc_req_addr;
  end

  logic unused_ctl;
  assign unused_ctl = ^{unused_k0_mrr, unused_k1_a_mrr, unused_k1_b_mrr};

endmodule

`default_nettype wire
