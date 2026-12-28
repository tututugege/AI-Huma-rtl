// Ref: front-end/icache/icache_top.cpp  ICacheTop (S2 FDIP + 3-stage 1RW fill buffer + defer peek)
`default_nettype none

module icache_fdip import ttg_cfg_pkg::*; import icache_pkg::*; (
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
  output logic                    fdip_probe_busy,
  output logic                    fdip_fb_busy,
  output logic                    fdip_dc_req_valid,
  output logic [PA_BITS-1:0]      fdip_dc_req_addr,
  output logic [XLEN_BITS-1:0]    peek_vaddr,
  input  logic                    peek_ok,
  input  logic [PA_BITS-1:0]      peek_paddr,
  // S4a: 1RW Tag SRAM P0 read request/grant (defer on conflict) & P1 compare
  output logic                    arr_peek_rd_req,
  output logic [IC_IDX_W-1:0]     arr_peek_rd_index,
  input  logic                    arr_peek_rd_gnt,
  output logic                    arr_peek_cmp_en,
  output logic [IC_IDX_W-1:0]     arr_peek_index,
  output logic [IC_TAG_W-1:0]     arr_peek_tag,
  input  logic                    arr_peek_hit,
  // S4a: 3-stage 1RW Fill Buffer Tag check (FB_RD -> FB_CMP -> FB_WR)
  output logic                    arr_fb_rd_req,
  input  logic                    arr_fb_rd_gnt,
  output logic                    arr_fb_cmp_en,
  input  logic                    arr_fb_hit,
  input  logic                    b_miss_en,
  input  logic [XLEN_BITS-1:0]    b_miss_va,
  input  logic                    s2_en,
  input  logic [XLEN_BITS-1:0]    s2_va,
  input  logic                    s2_clear,
  output logic                    fdip_acc,
  output logic                    fdip_rsp,
  output logic                    fdip_rsp_raw,
  output logic                    fdip_busy_req,
  output logic                    fdip_req_valid,
  output logic [PA_BITS-1:0]      fdip_req_addr,
  output logic [IC_TXID_W-1:0]    fdip_req_id,
  output logic                    fdip_fill_we,
  output logic [IC_IDX_W-1:0]     fdip_fill_index,
  output logic [IC_TAG_W-1:0]     fdip_fill_tag,
  output logic [IC_LINE_W-1:0]    fdip_fill_line
);

  localparam int FDIP_N    = 2;
  localparam int FDIP_Q    = 8;
  localparam int FDIP_QP_W = $clog2(FDIP_Q);
  localparam int FDIP_QN_W = $clog2(FDIP_Q + 1);
  localparam int VA_BITS   = 39; // Sv39 canonical VA [38:0]
  localparam int LINE_W    = VA_BITS - IC_OFF_W; // 33 bits: va[38:6]
  localparam logic [IC_TXID_W-1:0] FDIP_TX_BASE = 4'd8;

  typedef enum logic [1:0] {
    FB_IDLE = 2'd0,
    FB_RD   = 2'd1,
    FB_CMP  = 2'd2,
    FB_WR   = 2'd3
  } fb_state_e;

  typedef struct packed {
    logic                 active;
    logic                 issued;
    logic                 canceled;
    logic [PA_BITS-1:0]   paddr;
    logic [IC_IDX_W-1:0]  index;
    logic [IC_TAG_W-1:0]  ptag;
  } fdip_slot_t;

  fdip_slot_t           slots_q [FDIP_N], slots_d [FDIP_N], slots_m [FDIP_N];
  logic                 sending_v_q, sending_v_d, sending_v_m;
  logic                 sending_id_q, sending_id_d, sending_id_m;
  logic [LINE_W-1:0]    q_va_q [FDIP_Q], q_va_d [FDIP_Q];
  logic [FDIP_QP_W-1:0] qh_q, qh_d;
  logic [FDIP_QN_W-1:0] qn_q, qn_d;
  logic                 probe_v_q, probe_v_d;
  logic                 probe_retry_q, probe_retry_d, probe_retry_m;
  logic                 probe_cancel_q, probe_cancel_d, probe_cancel_m;
  logic [PA_BITS-1:0]   probe_pa_q, probe_pa_d;
  logic [IC_IDX_W-1:0]  probe_idx_q, probe_idx_d;
  // Stage P0 -> P1: 1-cycle L0 ITLB peek translation + 1RW Tag SRAM read stage
  logic                 pk_v_q, pk_v_d;
  logic                 pk_checked_q, pk_checked_d;
  logic [PA_BITS-1:0]   pk_pa_q, pk_pa_d;
  logic [IC_IDX_W-1:0]  pk_idx_q, pk_idx_d;
  // Stage P1 -> P2 (W12): 1-cycle ICache tag-array pre-filter register before DCache probe launch
  logic                 pk_chk_v_q, pk_chk_v_d;
  logic [PA_BITS-1:0]   pk_chk_pa_q, pk_chk_pa_d;
  logic [IC_IDX_W-1:0]  pk_chk_idx_q, pk_chk_idx_d;
  fb_state_e            fb_state_q, fb_state_d;
  logic                 fb_v;
  logic [IC_IDX_W-1:0]  fb_idx_q, fb_idx_d;
  logic [IC_TAG_W-1:0]  fb_tag_q, fb_tag_d;
  logic [IC_LINE_W-1:0] fb_line_q, fb_line_d;

  assign fb_v            = (fb_state_q != FB_IDLE);
  assign fdip_acc        = mem_req_accepted && (mem_req_accepted_id >= FDIP_TX_BASE) &&
                           (mem_req_accepted_id < FDIP_TX_BASE + IC_TXID_W'(FDIP_N));
  assign fdip_rsp_raw    = mem_resp_valid && (mem_resp_id >= FDIP_TX_BASE) &&
                           (mem_resp_id < FDIP_TX_BASE + IC_TXID_W'(FDIP_N));
  assign fdip_rsp        = fdip_rsp_raw && slots_q[mem_resp_id[0]].active &&
                           slots_q[mem_resp_id[0]].issued && !fb_v;
  assign fdip_busy_req   = sending_v_q && !fdip_acc;
  assign fdip_probe_busy = probe_v_q;
  assign fdip_fb_busy    = fb_v;

  logic [PA_BITS-1:0]  pk_pa_line;
  logic [IC_IDX_W-1:0] pk_vidx;
  assign peek_vaddr        = {{(XLEN_BITS - VA_BITS){q_va_q[qh_q][LINE_W-1]}}, q_va_q[qh_q], {IC_OFF_W{1'b0}}};
  assign pk_vidx           = q_va_q[qh_q][IC_IDX_W-1:0];
  assign pk_pa_line        = {peek_paddr[PA_BITS-1:IC_OFF_W], {IC_OFF_W{1'b0}}};
  assign arr_peek_rd_req   = !refetch && !fence_i && (!pk_v_q || !pk_chk_v_q) && (qn_q != '0);
  assign arr_peek_rd_index = pk_vidx;
  assign arr_peek_cmp_en   = !refetch && !fence_i && pk_v_q && !pk_checked_q;
  assign arr_peek_index    = pk_idx_q;
  assign arr_peek_tag      = pk_pa_q[PA_BITS-1:12];
  assign arr_fb_rd_req     = (fb_state_q == FB_RD)  && !fence_i && !demand_tw_we && !demand_idle_req;
  assign arr_fb_cmp_en     = (fb_state_q == FB_CMP) && !fence_i && !demand_tw_we;

  // Stage 1a: 3-stage 1RW fill buffer FSM (FB_RD -> FB_CMP -> FB_WR), fence cancel, AXI accept & resp
  always_comb begin
    logic acc_s, rsp_s;
    for (int s = 0; s < FDIP_N; s++) slots_m[s] = slots_q[s];
    sending_v_m    = sending_v_q;
    sending_id_m   = sending_id_q;
    probe_retry_m  = probe_retry_q;
    probe_cancel_m = probe_cancel_q;
    fb_state_d      = fb_state_q;
    fb_idx_d        = fb_idx_q;
    fb_tag_d        = fb_tag_q;
    fb_line_d       = fb_line_q;
    fdip_fill_we    = 1'b0;
    fdip_fill_index = fb_idx_q;
    fdip_fill_tag   = fb_tag_q;
    fdip_fill_line  = fb_line_q;
    acc_s           = mem_req_accepted_id[0];
    rsp_s           = mem_resp_id[0];
    if (fence_i) begin
      fb_state_d     = FB_IDLE;
      probe_retry_m  = 1'b0;
      if (probe_v_q) probe_cancel_m = 1'b1;
      for (int s = 0; s < FDIP_N; s++) begin
        if (slots_m[s].active) begin
          if (slots_m[s].issued || (sending_v_m && (sending_id_m == 1'(s)))) slots_m[s].canceled = 1'b1;
          else                                                                slots_m[s].active   = 1'b0;
        end
      end
    end else if (fb_state_q == FB_RD) begin
      if (arr_fb_rd_gnt) fb_state_d = FB_CMP;
    end else if (fb_state_q == FB_CMP) begin
      if (demand_tw_we) fb_state_d = FB_RD;
      else              fb_state_d = arr_fb_hit ? FB_IDLE : FB_WR;
    end else if (fb_state_q == FB_WR) begin
      if (demand_tw_we) begin
        fb_state_d = FB_RD;
      end else if (!demand_idle_req) begin
        fdip_fill_we = 1'b1;
        fb_state_d   = FB_IDLE;
      end
    end
    if (fdip_acc) begin
      slots_m[acc_s].issued = 1'b1;
      if (sending_v_m && (sending_id_m == acc_s)) sending_v_m = 1'b0;
    end
    if (fdip_rsp) begin
      if (slots_m[rsp_s].active && !slots_m[rsp_s].canceled && !fence_i) begin
        fb_state_d = FB_RD;
        fb_idx_d   = slots_m[rsp_s].index;
        fb_tag_d   = slots_m[rsp_s].ptag;
        fb_line_d  = mem_resp_line;
      end
      slots_m[rsp_s] = '0;
      if (sending_v_m && (sending_id_m == rsp_s)) sending_v_m = 1'b0;
    end
  end

  // Stage 1b: 1-beat DCache probe completion & decoupled P2/P1/P0 probe launch pipeline (with 1RW defer peek)
  always_comb begin
    logic free_v, free_id, dup_probe_pa, dup_pk_chk_pa, canc;
    for (int s = 0; s < FDIP_N; s++) slots_d[s] = slots_m[s];
    sending_v_d       = sending_v_m;
    sending_id_d      = sending_id_m;
    probe_v_d         = probe_v_q;
    probe_retry_d     = probe_retry_m;
    probe_cancel_d    = probe_cancel_m;
    probe_pa_d        = probe_pa_q;
    probe_idx_d       = probe_idx_q;
    pk_v_d            = pk_v_q;
    pk_checked_d      = pk_checked_q;
    pk_pa_d           = pk_pa_q;
    pk_idx_d          = pk_idx_q;
    pk_chk_v_d        = pk_chk_v_q;
    pk_chk_pa_d       = pk_chk_pa_q;
    pk_chk_idx_d      = pk_chk_idx_q;
    fdip_dc_req_valid = 1'b0;
    fdip_dc_req_addr  = '0;
    canc              = 1'b0;
    dup_pk_chk_pa     = 1'b0;
    free_v       = !slots_d[0].active || !slots_d[1].active;
    free_id      = !slots_d[0].active ? 1'b0 : 1'b1;
    dup_probe_pa = (demand_miss_txv && (demand_miss_line == probe_pa_q[PA_BITS-1:IC_OFF_W])) ||
                   (slots_d[0].active && (slots_d[0].paddr == probe_pa_q)) ||
                   (slots_d[1].active && (slots_d[1].paddr == probe_pa_q)) ||
                   (fb_v && ({fb_tag_q, fb_idx_q[5:0]} == probe_pa_q[PA_BITS-1:IC_OFF_W]));
    if (probe_v_d) begin
      if (refetch || fence_i) probe_cancel_d = 1'b1;
      if (dc_resp_valid) begin
        canc           = probe_cancel_d || refetch || fence_i;
        probe_v_d      = 1'b0;
        probe_cancel_d = 1'b0;
        if (!canc && dc_resp_retry && !demand_dc_busy) probe_retry_d = 1'b1;
        else if (!canc && !dc_resp_retry && dc_resp_miss &&
                 !sending_v_d && !demand_mem_req_step0 && free_v && !dup_probe_pa) begin
          slots_d[free_id] = '{
            active: 1'b1, issued: 1'b0, canceled: 1'b0,
            paddr: probe_pa_q, index: probe_idx_q, ptag: probe_pa_q[PA_BITS-1:12]
          };
          sending_v_d  = 1'b1;
          sending_id_d = free_id;
        end
      end
    end
    free_v        = !slots_d[0].active || !slots_d[1].active;
    dup_pk_chk_pa = (demand_miss_txv && (demand_miss_line == pk_chk_pa_q[PA_BITS-1:IC_OFF_W])) ||
                    (slots_d[0].active && (slots_d[0].paddr == pk_chk_pa_q)) ||
                    (slots_d[1].active && (slots_d[1].paddr == pk_chk_pa_q)) ||
                    (fb_v && ({fb_tag_q, fb_idx_q[5:0]} == pk_chk_pa_q[PA_BITS-1:IC_OFF_W]));
    if (refetch || fence_i) begin
      pk_v_d       = 1'b0;
      pk_checked_d = 1'b0;
      pk_chk_v_d   = 1'b0;
    end
    // Stage P2: launch DCache probe from tag-filtered pk_chk_*_q (zero arr_peek_hit path!)
    if (refetch || fence_i || demand_dc_busy) begin
      probe_retry_d = 1'b0;
    end else if (!probe_v_q && probe_retry_d) begin
      probe_retry_d = 1'b0; probe_v_d = 1'b1; probe_cancel_d = 1'b0;
      fdip_dc_req_valid = 1'b1; fdip_dc_req_addr = probe_pa_q;
    end else if (!probe_v_q && !sending_v_d && !demand_mem_req_step0 && free_v && pk_chk_v_q) begin
      pk_chk_v_d = 1'b0;
      if (!dup_pk_chk_pa) begin
        probe_v_d = 1'b1; probe_cancel_d = 1'b0; probe_pa_d = pk_chk_pa_q; probe_idx_d = pk_chk_idx_q;
        fdip_dc_req_valid = 1'b1; fdip_dc_req_addr = pk_chk_pa_q;
      end
    end
    // Stage P1: compare 1RW Tag SRAM output from previous cycle's P0 read (pk_v_q -> pk_chk_v_q).
    // Unconditionally forward pk_pa_q/pk_idx_q when !pk_chk_v_q so arr_peek_hit only fans out to 1-bit flags.
    if (!refetch && !fence_i && pk_v_q) begin
      if (!pk_chk_v_q) begin
        pk_chk_pa_d  = pk_pa_q;
        pk_chk_idx_d = pk_idx_q;
      end
      if (!pk_checked_q) begin
        if (arr_peek_hit) begin
          pk_v_d       = 1'b0;
          pk_checked_d = 1'b0;
        end else if (!pk_chk_v_q) begin
          pk_v_d       = 1'b0;
          pk_checked_d = 1'b0;
          pk_chk_v_d   = 1'b1;
        end else begin
          pk_v_d       = 1'b1;
          pk_checked_d = 1'b1;
        end
      end else if (!pk_chk_v_q) begin
        pk_v_d       = 1'b0;
        pk_checked_d = 1'b0;
        pk_chk_v_d   = 1'b1;
      end
    end
    // Stage P0: 1-pop/cycle VA queue + L0 ITLB translate + 1RW Tag SRAM read (defers 1 cycle on bank conflict!)
    // Queue head/count update is speculated in Stage 2 (g=0/1) to push late 1-bit arr_peek_rd_gnt to root mux.
    if (arr_peek_rd_gnt) begin
      if (peek_ok && (|pk_pa_line[PA_BITS-1:31])) begin
        pk_v_d       = 1'b1;
        pk_checked_d = 1'b0;
        pk_pa_d      = pk_pa_line;
        pk_idx_d     = pk_vidx;
      end
    end
  end

  // Stage 2: AXI req outputs & clock-edge queue enqueues (straddle Block B miss -> S2 clear & S2 next PC)
  // H1: Precompute pure-FF line-VA comparisons once, evaluate b_miss_en & s2_en dedup in parallel for
  // arr_peek_rd_gnt = 0/1 (zero serial Step A -> Step C chain, zero 33-bit data mux duplication),
  // then late-select control bits with 1-bit arr_peek_rd_gnt at root.
  logic [LINE_W-1:0]    lva_bm, lva_s2;
  logic [FDIP_Q-1:0]    eq_bm_c, eq_s2_c;
  logic                 bm_eq_s2;
  logic [FDIP_QP_W-1:0] qh_spec [2];
  logic [FDIP_QN_W-1:0] qn_spec [2];
  logic [FDIP_Q-1:0]    w_bm_spec [2], w_s2_spec [2];

  assign lva_bm   = b_miss_va[VA_BITS-1:IC_OFF_W];
  assign lva_s2   = s2_va[VA_BITS-1:IC_OFF_W];
  assign bm_eq_s2 = (lva_bm == lva_s2);
  for (genvar k = 0; k < FDIP_Q; k++) begin : g_q_eq
    assign eq_bm_c[k] = (q_va_q[k] == lva_bm);
    assign eq_s2_c[k] = (q_va_q[k] == lva_s2);
  end

  for (genvar g = 0; g < 2; g++) begin : g_fdip_spec
    always_comb begin
      logic [FDIP_QP_W-1:0] qh0, qh_b1, qh_mid0, qh_mid1, qh_end01, qh_end11;
      logic [FDIP_QP_W-1:0] widx_bm, widx_s2_b0, widx_s2_b1;
      logic [FDIP_QN_W-1:0] qn0, qn_b1, qn_mid0, qn_mid1, qn_end01, qn_end11;
      logic [FDIP_Q-1:0]    valid0, valid_b1, eq_s2_b1, oh_wbm, oh_ws2_b0, oh_ws2_b1;
      logic                 full0, dup_bm, dup_s2_b0, dup_s2_b1, dup_s2, bm_push, s2_push;

      qh0   = (fence_i ? '0 : qh_q) + FDIP_QP_W'(g);
      qn0   = (fence_i ? '0 : qn_q) - FDIP_QN_W'(g);
      full0 = (qn0 >= FDIP_QN_W'(FDIP_Q));
      // Identity: (qh0 + 1) + (qn0 - 1)[2:0] == qh0 + qn0[2:0] for all qn0
      widx_bm = qh0 + FDIP_QP_W'(qn0[FDIP_QP_W-1:0]);
      qh_b1   = full0 ? (qh0 + FDIP_QP_W'(1)) : qh0;
      qn_b1   = full0 ? qn0                   : (qn0 + FDIP_QN_W'(1));

      for (int k = 0; k < FDIP_Q; k++) begin
        logic [FDIP_QP_W-1:0] d0, d1;
        d0          = FDIP_QP_W'(k) - qh0;
        d1          = FDIP_QP_W'(k) - qh_b1;
        valid0[k]   = ({1'b0, d0} < qn0);
        valid_b1[k] = ({1'b0, d1} < qn_b1);
        eq_s2_b1[k] = (FDIP_QP_W'(k) == widx_bm) ? bm_eq_s2 : eq_s2_c[k];
      end

      // Parallel dedup for b_miss_en and s2_en (bm_push = 0 vs 1)
      dup_bm    = |(valid0   & eq_bm_c);
      dup_s2_b0 = |(valid0   & eq_s2_c);
      dup_s2_b1 = |(valid_b1 & eq_s2_b1);
      bm_push   = b_miss_en && !dup_bm;
      dup_s2    = s2_clear ? 1'b0 : (bm_push ? dup_s2_b1 : dup_s2_b0);
      s2_push   = s2_en && !dup_s2;

      // Pure-FF precomputed next-states for all 4 (bm_push, s2_push) outcomes
      qh_mid0    = s2_clear ? '0 : qh0;
      qn_mid0    = s2_clear ? '0 : qn0;
      qh_mid1    = s2_clear ? '0 : qh_b1;
      qn_mid1    = s2_clear ? '0 : qn_b1;

      widx_s2_b0 = qh_mid0 + FDIP_QP_W'(qn_mid0[FDIP_QP_W-1:0]);
      qh_end01   = (qn_mid0 >= FDIP_QN_W'(FDIP_Q)) ? (qh_mid0 + FDIP_QP_W'(1)) : qh_mid0;
      qn_end01   = (qn_mid0 >= FDIP_QN_W'(FDIP_Q)) ? qn_mid0                   : (qn_mid0 + FDIP_QN_W'(1));

      widx_s2_b1 = qh_mid1 + FDIP_QP_W'(qn_mid1[FDIP_QP_W-1:0]);
      qh_end11   = (qn_mid1 >= FDIP_QN_W'(FDIP_Q)) ? (qh_mid1 + FDIP_QP_W'(1)) : qh_mid1;
      qn_end11   = (qn_mid1 >= FDIP_QN_W'(FDIP_Q)) ? qn_mid1                   : (qn_mid1 + FDIP_QN_W'(1));

      oh_wbm    = FDIP_Q'(1) << widx_bm;
      oh_ws2_b0 = FDIP_Q'(1) << widx_s2_b0;
      oh_ws2_b1 = FDIP_Q'(1) << widx_s2_b1;

      qh_spec[g]   = s2_push ? (bm_push ? qh_end11 : qh_end01) : (bm_push ? qh_mid1 : qh_mid0);
      qn_spec[g]   = s2_push ? (bm_push ? qn_end11 : qn_end01) : (bm_push ? qn_mid1 : qn_mid0);
      w_s2_spec[g] = s2_push ? (bm_push ? oh_ws2_b1 : oh_ws2_b0) : '0;
      w_bm_spec[g] = bm_push ? (oh_wbm & ~w_s2_spec[g]) : '0;
    end
  end

  always_comb begin
    fdip_req_valid = sending_v_d;
    fdip_req_addr  = slots_d[sending_id_d].paddr;
    fdip_req_id    = FDIP_TX_BASE + IC_TXID_W'(sending_id_d);
    qh_d = arr_peek_rd_gnt ? qh_spec[1] : qh_spec[0];
    qn_d = arr_peek_rd_gnt ? qn_spec[1] : qn_spec[0];
    for (int k = 0; k < FDIP_Q; k++) begin
      logic sel_bm, sel_s2;
      sel_bm    = arr_peek_rd_gnt ? w_bm_spec[1][k] : w_bm_spec[0][k];
      sel_s2    = arr_peek_rd_gnt ? w_s2_spec[1][k] : w_s2_spec[0][k];
      q_va_d[k] = sel_s2 ? lva_s2 : (sel_bm ? lva_bm : q_va_q[k]);
    end
  end

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      for (int s = 0; s < FDIP_N; s++) slots_q[s] <= '0;
      sending_v_q <= 1'b0; sending_id_q <= 1'b0;
      probe_v_q <= 1'b0; probe_retry_q <= 1'b0; probe_cancel_q <= 1'b0;
      probe_pa_q <= '0; probe_idx_q <= '0;
      pk_v_q <= 1'b0; pk_checked_q <= 1'b0; pk_pa_q <= '0; pk_idx_q <= '0;
      pk_chk_v_q <= 1'b0; pk_chk_pa_q <= '0; pk_chk_idx_q <= '0;
      fb_state_q <= FB_IDLE; fb_idx_q <= '0; fb_tag_q <= '0; fb_line_q <= '0;
      for (int k = 0; k < FDIP_Q; k++) q_va_q[k] <= '0;
      qh_q <= '0; qn_q <= '0;
    end else begin
      for (int s = 0; s < FDIP_N; s++) slots_q[s] <= slots_d[s];
      sending_v_q <= sending_v_d; sending_id_q <= sending_id_d;
      probe_v_q <= probe_v_d; probe_retry_q <= probe_retry_d; probe_cancel_q <= probe_cancel_d;
      probe_pa_q <= probe_pa_d; probe_idx_q <= probe_idx_d;
      pk_v_q <= pk_v_d; pk_checked_q <= pk_checked_d; pk_pa_q <= pk_pa_d; pk_idx_q <= pk_idx_d;
      pk_chk_v_q <= pk_chk_v_d; pk_chk_pa_q <= pk_chk_pa_d; pk_chk_idx_q <= pk_chk_idx_d;
      fb_state_q <= fb_state_d; fb_idx_q <= fb_idx_d; fb_tag_q <= fb_tag_d; fb_line_q <= fb_line_d;
      for (int k = 0; k < FDIP_Q; k++) q_va_q[k] <= q_va_d[k];
      qh_q <= qh_d; qn_q <= qn_d;
    end
  end

  logic unused_fdip;
  assign unused_fdip = ^{peek_paddr[IC_OFF_W-1:0],
                         b_miss_va[XLEN_BITS-1:VA_BITS], b_miss_va[IC_OFF_W-1:0],
                         s2_va[XLEN_BITS-1:VA_BITS], s2_va[IC_OFF_W-1:0], probe_pa_q[IC_OFF_W-1:0]};

endmodule
`default_nettype wire
