// Ref: MemSubSystem/include/MemPtwBlock.h  comb_begin / comb_finish / select_walk_owner / apply_dtlb_stlb_and_resp
`default_nettype none

// Shared Sv39 page-table walker engine with decoupled 4-slot DTLB STLB queue + 1-cycle 1RW STLB write buffer.
module ptw_walk_engine import memcpu_pkg::*; import ttg_cfg_pkg::*; import ttg_sram_pkg::*; (
  input  logic clk,
  input  logic rst_n,
  input  logic [SRAM_SWEEP_AW-1:0] rst_sw_addr,
`ifdef VERILATOR
  input  sram_cfg_t                sram_cfg = DEFAULT_SRAM_CFG,
`else
  input  sram_cfg_t                sram_cfg,
`endif
  // DTLB (client 0): 4-slot decoupled STLB queue
  input  logic                    dtlb_req_valid,
  input  logic [PT_VPN_W-1:0]     dtlb_req_vpn,
  input  logic [PT_PPN_IN_W-1:0]  dtlb_req_root_ppn,
  input  logic                    dtlb_resp_consumed,
  input  logic                    dtlb_flush,
  output logic                    dtlb_req_ready,
  output logic                    dtlb_resp_valid,
  output logic                    dtlb_resp_fault,
  output logic [PT_VPN_W-1:0]     dtlb_resp_vpn,
  output logic [PT_PPN_W-1:0]     dtlb_resp_leaf_ppn,
  output logic [PT_PERM_W-1:0]    dtlb_resp_leaf_perm,
  output logic [PT_LVL_W-1:0]     dtlb_resp_leaf_level,
  // ITLB (client 1): standard 1-slot client
  input  logic                    itlb_pending_a,
  input  logic [PT_VPN_W-1:0]     itlb_vpn_a,
  input  logic [PT_PPN_W-1:0]     itlb_root_ppn_a,
  input  logic                    itlb_flush,
  output logic                    itlb_sel,
  output logic                    itlb_publish,
  output logic                    pub_fault,
  output logic [PT_PPN_W-1:0]     pub_ppn,
  output logic [PT_PERM_W-1:0]    pub_perm,
  output logic [PT_LVL_W-1:0]     pub_level,
  input  logic                    sfence_flush,
  // route block feedback
  input  logic                    grant_valid,
  input  logic [PT_ID_W-1:0]      grant_req_id,
  input  logic                    event_valid,
  input  logic [XLEN_BITS-1:0]    event_data,
  input  logic [PT_ID_W-1:0]      event_req_id,
  input  logic                    wakeup_walk,
  // read request towards the route block
  output logic                    issue_walk_read,
  output logic [PA_BITS-1:0]      walk_read_addr
);

  localparam int NSLOTS = DTLB_WALK_SLOTS;
  localparam int SLOT_W = $clog2(NSLOTS);

  typedef struct packed {
    logic                 valid;
    logic                 stlb_rd_issued;
    logic                 stlb_checked;
    logic                 in_ptw;
    logic                 resp_ready;
    logic [PT_VPN_W-1:0]  vpn;
    logic [PT_PPN_W-1:0]  root;
    logic                 resp_fault;
    logic [PT_PPN_W-1:0]  resp_ppn;
    logic [PT_PERM_W-1:0] resp_perm;
    logic [PT_LVL_W-1:0]  resp_level;
  } dtlb_q_ent_t;

  typedef struct packed {
    logic                     valid;
    logic [PT_STLB_IDX_W-1:0] idx;
    logic [PT_VPN_W-1:0]      vpn;
    logic [PT_PPN_W-1:0]      root;
    logic [PT_PPN_W-1:0]      ppn;
    logic [PT_PERM_W-1:0]     perm;
  } stlb_wr_pend_t;

  function automatic logic [PT_STLB_IDX_W-1:0] stlb_hash(input logic [PT_VPN_W-1:0] v);
    logic unused_hi;
    unused_hi = ^v[PT_VPN_W-1:2*PT_VPN_PART_W];
    return (v[PT_STLB_IDX_W-1:0] ^ v[PT_VPN_PART_W +: PT_STLB_IDX_W]) ^ {PT_STLB_IDX_W{1'b0 & unused_hi}};
  endfunction

  // ---- Shared walker FSM registers ----
  ptw_state_e                     state_q;
  logic                           owner_q;          // 0 = DTLB, 1 = ITLB
  logic                           rr_q;             // client preferred by next selection (0 = DTLB, 1 = ITLB)
  logic                           walk_req_v_q;     // W10-T5: 0-gate pure-FF issue_walk_read output
  logic [PA_BITS-1:PT_PTE_SHIFT]  walk_req_addr_q;  // W10-T5: 0-gate pure-FF walk_read_addr[PA_BITS-1:3]
  logic [PT_ID_W-1:0]             req_id_q;
  logic [PT_LVL_W-1:0]            level_q;
  logic [PT_VPN_W-1:0]            cur_vpn_q;
  logic [PT_PPN_W-1:0]            cur_root_q;
  logic [PT_STLB_IDX_W-1:0]       cur_stlb_idx_q;
  logic [SLOT_W-1:0]              walk_dtlb_slot_q;

  // ---- DTLB 4-slot queue + registered response + RR pointers + 1-cycle STLB write buffer ----
  dtlb_q_ent_t              dtlb_q [NSLOTS];
  logic [SLOT_W-1:0]        dtlb_ptw_rr_q;
  logic [SLOT_W-1:0]        dtlb_resp_rr_q;
  logic                     dtlb_resp_v_q;
  logic                     dtlb_resp_fault_q;
  logic [PT_VPN_W-1:0]      dtlb_resp_vpn_q;
  logic [PT_PPN_W-1:0]      dtlb_resp_ppn_q;
  logic [PT_PERM_W-1:0]     dtlb_resp_perm_q;
  logic [PT_LVL_W-1:0]      dtlb_resp_lvl_q;
  stlb_wr_pend_t            stlb_wr_pend_q;

  // Registered DTLB client outputs
  always_comb begin
    logic [SLOT_W:0] used;
    logic            has_unrd;
    used     = '0;
    has_unrd = 1'b0;
    for (int s = 0; s < NSLOTS; s++) begin
      if (dtlb_q[s].valid) begin
        used = used + (SLOT_W + 1)'(1);
        if (!dtlb_q[s].stlb_rd_issued) has_unrd = 1'b1;
      end
    end
    dtlb_req_ready       = (used < (SLOT_W + 1)'(NSLOTS)) && !has_unrd;
    dtlb_resp_valid      = dtlb_resp_v_q;
    dtlb_resp_fault      = dtlb_resp_fault_q;
    dtlb_resp_vpn        = dtlb_resp_vpn_q;
    dtlb_resp_leaf_ppn   = dtlb_resp_ppn_q;
    dtlb_resp_leaf_perm  = dtlb_resp_perm_q;
    dtlb_resp_leaf_level = dtlb_resp_lvl_q;
  end

  // ---- Step 1: DTLB port input latch (comb_begin) ----
  dtlb_q_ent_t dtlb_a [NSLOTS];
  logic        dtlb_resp_v_a;
  always_comb begin
    logic ins_done;
    for (int s = 0; s < NSLOTS; s++) dtlb_a[s] = dtlb_q[s];
    dtlb_resp_v_a = dtlb_resp_consumed ? 1'b0 : dtlb_resp_v_q;
    ins_done      = 1'b0;
    if (dtlb_req_valid) begin
      for (int s = 0; s < NSLOTS; s++) begin
        if (!ins_done && !dtlb_a[s].valid) begin
          ins_done      = 1'b1;
          dtlb_a[s]     = '0;
          dtlb_a[s].valid = 1'b1;
          dtlb_a[s].vpn   = dtlb_req_vpn;
          dtlb_a[s].root  = dtlb_req_root_ppn[PT_PPN_W-1:0];
        end
      end
    end
  end

  // ---- Step 2: select_walk_owner (PW_IDLE only; pure-FF dtlb_q since new inserts have stlb_checked==0) ----
  wire idle = (state_q == PW_IDLE);
  logic [NSLOTS-1:0]   dtlb_elig, dtlb_cand_oh;
  logic                dtlb_cand_v;
  logic [SLOT_W-1:0]   dtlb_cand_slot;
  logic [PT_VPN_W-1:0] dtlb_cand_vpn;
  logic [PT_PPN_W-1:0] dtlb_cand_root;
  always_comb begin
    logic [SLOT_W-1:0] s;
    for (int i = 0; i < NSLOTS; i++) begin
      dtlb_elig[i] = dtlb_q[i].valid && dtlb_q[i].stlb_checked && !dtlb_q[i].in_ptw && !dtlb_q[i].resp_ready;
    end
    dtlb_cand_v    = |dtlb_elig;
    dtlb_cand_oh   = '0;
    dtlb_cand_slot = '0;
    s              = '0;
    for (int k = 0; k < NSLOTS; k++) begin
      s = SLOT_W'(dtlb_ptw_rr_q + SLOT_W'(k));
      if ((dtlb_cand_oh == '0) && dtlb_elig[s]) begin
        dtlb_cand_oh[s] = 1'b1;
        dtlb_cand_slot  = s;
      end
    end
    dtlb_cand_vpn  = '0;
    dtlb_cand_root = '0;
    for (int i = 0; i < NSLOTS; i++) begin
      if (dtlb_cand_oh[i]) begin
        dtlb_cand_vpn  = dtlb_cand_vpn  | dtlb_q[i].vpn;
        dtlb_cand_root = dtlb_cand_root | dtlb_q[i].root;
      end
    end
  end

  wire itlb_cand_v = itlb_pending_a && !stlb_wr_pend_q.valid;
  wire sel_dtlb    = idle && (rr_q == 1'b0 ? dtlb_cand_v : (!itlb_cand_v && dtlb_cand_v));
  wire sel_itlb    = idle && (rr_q == 1'b1 ? itlb_cand_v : (!dtlb_cand_v && itlb_cand_v));
  assign itlb_sel  = sel_itlb;

  // ---- Step 3: schedule_dtlb_stlb_rd (1RW SRAM mutually exclusive with wr_pend and ITLB STLB rd) ----
  logic              dtlb_has_pending_rd;
  logic              dtlb_stlb_rd_en;
  logic [SLOT_W-1:0] dtlb_stlb_rd_slot;
  logic [PT_STLB_IDX_W-1:0] dtlb_stlb_rd_idx;
  always_comb begin
    dtlb_has_pending_rd = 1'b0;
    for (int s = 0; s < NSLOTS; s++) begin
      if (dtlb_q[s].valid && dtlb_q[s].stlb_rd_issued && !dtlb_q[s].stlb_checked)
        dtlb_has_pending_rd = 1'b1;
    end
    dtlb_stlb_rd_en   = 1'b0;
    dtlb_stlb_rd_slot = '0;
    dtlb_stlb_rd_idx  = '0;
    if (!stlb_wr_pend_q.valid && !sel_itlb && !dtlb_has_pending_rd) begin
      for (int s = 0; s < NSLOTS; s++) begin
        if (!dtlb_stlb_rd_en && dtlb_a[s].valid && !dtlb_a[s].stlb_rd_issued && !dtlb_a[s].stlb_checked) begin
          dtlb_stlb_rd_en   = 1'b1;
          dtlb_stlb_rd_slot = SLOT_W'(s);
          dtlb_stlb_rd_idx  = stlb_hash(dtlb_a[s].vpn);
        end
      end
    end
  end

  // ---- Step 4: STLB / SP / PWC lookup wiring ----
  // DTLB STLB check (Cycle T+1 after stlb_rd_issued) is mutually exclusive with ITLB PW_STLB_LK.
  logic              dtlb_chk_en;
  logic [SLOT_W-1:0] dtlb_chk_slot;
  always_comb begin
    dtlb_chk_en   = 1'b0;
    dtlb_chk_slot = '0;
    for (int s = 0; s < NSLOTS; s++) begin
      if (!dtlb_chk_en && dtlb_q[s].valid && dtlb_q[s].stlb_rd_issued && !dtlb_q[s].stlb_checked) begin
        dtlb_chk_en   = 1'b1;
        dtlb_chk_slot = SLOT_W'(s);
      end
    end
  end

  wire in_itlb_stlb_lk = (state_q == PW_STLB_LK);
  wire lk_rd_en        = sel_itlb || dtlb_stlb_rd_en;
  wire [PT_STLB_IDX_W-1:0] lk_rd_idx = sel_itlb ? stlb_hash(itlb_vpn_a) : dtlb_stlb_rd_idx;

  wire                      lk_en   = in_itlb_stlb_lk || dtlb_chk_en;
  wire [PT_STLB_IDX_W-1:0]  lk_idx  = in_itlb_stlb_lk ? cur_stlb_idx_q : stlb_hash(dtlb_q[dtlb_chk_slot].vpn);
  wire [PT_VPN_W-1:0]       lk_vpn  = in_itlb_stlb_lk ? cur_vpn_q      : dtlb_q[dtlb_chk_slot].vpn;
  wire [PT_PPN_W-1:0]       lk_root = in_itlb_stlb_lk ? cur_root_q     : dtlb_q[dtlb_chk_slot].root;

  // PWC lookup: sel_dtlb only fires when idle (state_q == PW_IDLE), while in_itlb_stlb_lk only fires
  // when !idle (state_q == PW_STLB_LK). Selecting on pure-FF `idle` decouples PWC CAM from itlb_pending_a/sel_dtlb.
  wire                 pwc_lk_en   = sel_dtlb || in_itlb_stlb_lk;
  wire [PT_VPN_W-1:0]  pwc_lk_vpn  = idle ? dtlb_cand_vpn  : cur_vpn_q;
  wire [PT_PPN_W-1:0]  pwc_lk_root = idle ? dtlb_cand_root : cur_root_q;

  // ---- Step 5: read request (0-gate pure-FF), grant, PTE event ----
  // W10-T5 (Wall 5 cut): issue_walk_read and walk_read_addr are driven directly from pure-FF registers,
  // completely severing u_ptw/u_engine/dtlb_ptw_rr_q -> u_l2tlb -> u_route -> u_dcache/u_swb.
  assign issue_walk_read = walk_req_v_q;
  assign walk_read_addr  = {walk_req_addr_q, PT_PTE_SHIFT'(0)};

  // State after select_walk_owner
  logic                 l2_hit_leaf, l2_hit_pwc;
  logic [PT_PPN_W-1:0]  l2_hit_ppn, l2_pwc_ppn;
  logic [PT_PERM_W-1:0] l2_hit_perm;
  logic [PT_LVL_W-1:0]  l2_hit_level, l2_pwc_next_level;

  ptw_state_e state_b;
  logic       owner_b;
  always_comb begin
    state_b = state_q;
    owner_b = owner_q;
    if (sel_dtlb) begin
      owner_b = 1'b0;
      state_b = l2_hit_pwc ? PW_NEXT_REQ : PW_FIRST_REQ;
    end else if (sel_itlb) begin
      owner_b = 1'b1;
      state_b = PW_STLB_LK;
    end
  end

  // Grant (only fires when issue_walk_read == 1, i.e., state_q is already PW_FIRST_REQ or PW_NEXT_REQ)
  ptw_state_e         state_c;
  logic [PT_ID_W-1:0] req_id_c;
  always_comb begin
    state_c  = state_b;
    req_id_c = req_id_q;
    if (grant_valid) begin
      req_id_c = grant_req_id;
      if (state_q == PW_FIRST_REQ)     state_c = PW_FIRST_WAIT;
      else if (state_q == PW_NEXT_REQ) state_c = PW_NEXT_WAIT;
    end
  end

  // PTE event: grant_valid and event_valid never coincide (enforced by mem_route SVA and checked below);
  // reading pure-FF state_q/req_id_q breaks the sel_dtlb -> u_l2tlb(PWC) -> state_b/c -> ev_wr_pwc double-pass loop.
  wire in_first_wait = (state_q == PW_FIRST_WAIT);
  wire in_next_wait  = (state_q == PW_NEXT_WAIT);
  wire in_wait       = in_first_wait || in_next_wait;
  wire event_hit     = event_valid && in_wait && (event_req_id == req_id_q);
  logic                 pte_fault, pte_pointer, pte_leaf;
  logic [PT_LVL_W-1:0]  pte_level;
  logic [PT_PPN_W-1:0]  pte_ppn;
  logic [PT_PERM_W-1:0] pte_perm;
  assign pte_level = in_first_wait ? PT_LVL_W'(PT_LEVELS - 1) : level_q;

  ptw_walk_pte u_pte (
    .pte(event_data), .level(pte_level),
    .fault(pte_fault), .pointer(pte_pointer), .leaf(pte_leaf), .ppn(pte_ppn), .perm(pte_perm)
  );

  // L2 TLB + SP CAM + PWC (event_hit only fires in *_WAIT, never on sel_dtlb cycle -> pure-FF cur_vpn_q/cur_root_q!)
  wire ev_wr_4k_leaf = event_hit && pte_leaf && (pte_level == PT_LVL_W'(0));
  wire ev_wr_sp_leaf = event_hit && pte_leaf && (pte_level != PT_LVL_W'(0));
  wire ev_wr_pwc     = event_hit && pte_pointer;
  wire [PT_VPN_W-1:0] ev_vpn  = cur_vpn_q;
  wire [PT_PPN_W-1:0] ev_root = cur_root_q;

  ptw_walk_l2tlb u_l2tlb (
    .clk, .rst_n, .rst_sw_addr, .sram_cfg, .sfence_flush,
    .lk_rd_en       (lk_rd_en),
    .lk_rd_idx      (lk_rd_idx),
    .lk_en          (lk_en),
    .lk_idx         (lk_idx),
    .lk_vpn         (lk_vpn),
    .lk_root        (lk_root),
    .hit_leaf       (l2_hit_leaf),
    .hit_ppn        (l2_hit_ppn),
    .hit_perm       (l2_hit_perm),
    .hit_level      (l2_hit_level),
    .pwc_lk_en      (pwc_lk_en),
    .pwc_lk_vpn     (pwc_lk_vpn),
    .pwc_lk_root    (pwc_lk_root),
    .hit_pwc        (l2_hit_pwc),
    .pwc_ppn        (l2_pwc_ppn),
    .pwc_next_level (l2_pwc_next_level),
    .wr_stlb        (stlb_wr_pend_q.valid),
    .wr_stlb_idx    (stlb_wr_pend_q.idx),
    .wr_stlb_vpn    (stlb_wr_pend_q.vpn),
    .wr_stlb_root   (stlb_wr_pend_q.root),
    .wr_stlb_ppn    (stlb_wr_pend_q.ppn),
    .wr_stlb_perm   (stlb_wr_pend_q.perm),
    .wr_sp          (ev_wr_sp_leaf),
    .wr_pwc         (ev_wr_pwc),
    .wr_vpn         (ev_vpn),
    .wr_root        (ev_root),
    .wr_ppn         (pte_ppn),
    .wr_perm        (pte_perm),
    .wr_level       (pte_level)
  );

  // ITLB publish & walker state transition
  wire itlb_stlb_pub  = in_itlb_stlb_lk && l2_hit_leaf;
  wire itlb_stlb_pwc  = in_itlb_stlb_lk && !l2_hit_leaf && l2_hit_pwc;
  wire itlb_stlb_miss = in_itlb_stlb_lk && !l2_hit_leaf && !l2_hit_pwc;
  wire ev_pub         = event_hit && (pte_fault || pte_leaf);
  wire go_next        = event_hit && pte_pointer;
  wire publish_any    = itlb_stlb_pub || ev_pub;

  assign itlb_publish = itlb_stlb_pub || (ev_pub && (owner_b == 1'b1));
  assign pub_fault    = itlb_stlb_pub ? 1'b0         : pte_fault;
  assign pub_ppn      = itlb_stlb_pub ? l2_hit_ppn   : pte_ppn;
  assign pub_perm     = itlb_stlb_pub ? l2_hit_perm  : pte_perm;
  assign pub_level    = itlb_stlb_pub ? l2_hit_level : pte_level;

  ptw_state_e state_e, state_w, state_d;
  always_comb begin
    state_e = state_c;
    if (publish_any)                        state_e = PW_IDLE;
    else if (itlb_stlb_pwc || go_next)      state_e = PW_NEXT_REQ;
    else if (itlb_stlb_miss)                state_e = PW_FIRST_REQ;

    state_w = state_e;
    if (wakeup_walk) begin
      if (state_e == PW_FIRST_WAIT)     state_w = PW_FIRST_REQ;
      else if (state_e == PW_NEXT_WAIT) state_w = PW_NEXT_REQ;
    end

    state_d = ((state_w != PW_IDLE) && (owner_b ? itlb_flush : dtlb_flush)) ? PW_IDLE : state_w;
  end

  // Next-cycle pure-FF walk_req_v_q / walk_req_addr_q (retains prior address across stall / wakeup_walk retry)
  wire walk_req_v_d = (state_d == PW_FIRST_REQ) || (state_d == PW_NEXT_REQ);
  wire [PT_VPN_PART_W-1:0] sel_vpn_part = (l2_pwc_next_level == PT_LVL_W'(0))
      ? dtlb_cand_vpn[0 * PT_VPN_PART_W +: PT_VPN_PART_W]
      : dtlb_cand_vpn[1 * PT_VPN_PART_W +: PT_VPN_PART_W];
  wire [PT_VPN_PART_W-1:0] itlb_pwc_vpn_part = (l2_pwc_next_level == PT_LVL_W'(0))
      ? cur_vpn_q[0 * PT_VPN_PART_W +: PT_VPN_PART_W]
      : cur_vpn_q[1 * PT_VPN_PART_W +: PT_VPN_PART_W];
  wire [PT_VPN_PART_W-1:0] go_next_vpn_part = (pte_level == PT_LVL_W'(1))
      ? cur_vpn_q[0 * PT_VPN_PART_W +: PT_VPN_PART_W]
      : cur_vpn_q[1 * PT_VPN_PART_W +: PT_VPN_PART_W];
  logic [PA_BITS-1:PT_PTE_SHIFT] walk_req_addr_d;
  always_comb begin
    walk_req_addr_d = walk_req_addr_q;
    if (sel_dtlb) begin
      walk_req_addr_d = l2_hit_pwc
          ? {l2_pwc_ppn, sel_vpn_part}
          : {dtlb_cand_root, dtlb_cand_vpn[PT_VPN_PART_W * (PT_LEVELS - 1) +: PT_VPN_PART_W]};
    end else if (itlb_stlb_pwc) begin
      walk_req_addr_d = {l2_pwc_ppn, itlb_pwc_vpn_part};
    end else if (itlb_stlb_miss) begin
      walk_req_addr_d = {cur_root_q, cur_vpn_q[PT_VPN_PART_W * (PT_LEVELS - 1) +: PT_VPN_PART_W]};
    end else if (go_next) begin
      walk_req_addr_d = {pte_ppn, go_next_vpn_part};
    end
  end

  // ---- Step 6: DTLB queue next state + response delivery ----
  dtlb_q_ent_t        dtlb_d [NSLOTS];
  logic               dtlb_resp_v_d, dtlb_resp_fault_d;
  logic [PT_VPN_W-1:0]  dtlb_resp_vpn_d;
  logic [PT_PPN_W-1:0]  dtlb_resp_ppn_d;
  logic [PT_PERM_W-1:0] dtlb_resp_perm_d;
  logic [PT_LVL_W-1:0]  dtlb_resp_lvl_d;
  logic [SLOT_W-1:0]    dtlb_resp_rr_d;

  always_comb begin
    dtlb_q_ent_t       cur [NSLOTS];
    logic              sent;
    logic [SLOT_W-1:0] s_idx, walk_slot_eff;

    for (int s = 0; s < NSLOTS; s++) cur[s] = dtlb_a[s];
    walk_slot_eff = sel_dtlb ? dtlb_cand_slot : walk_dtlb_slot_q;

    if (sel_dtlb)        cur[dtlb_cand_slot].in_ptw = 1'b1;
    if (dtlb_stlb_rd_en) cur[dtlb_stlb_rd_slot].stlb_rd_issued = 1'b1;

    // PTW memory walk completion for DTLB
    if (ev_pub && (owner_b == 1'b0)) begin
      cur[walk_slot_eff].in_ptw     = 1'b0;
      cur[walk_slot_eff].resp_ready = 1'b1;
      cur[walk_slot_eff].resp_fault = pte_fault;
      cur[walk_slot_eff].resp_ppn   = pte_ppn;
      cur[walk_slot_eff].resp_perm  = pte_perm;
      cur[walk_slot_eff].resp_level = pte_level;
    end

    // Decoupled DTLB STLB/SP lookup completion
    if (dtlb_chk_en) begin
      cur[dtlb_chk_slot].stlb_checked = 1'b1;
      if (l2_hit_leaf) begin
        cur[dtlb_chk_slot].resp_ready = 1'b1;
        cur[dtlb_chk_slot].resp_fault = 1'b0;
        cur[dtlb_chk_slot].resp_ppn   = l2_hit_ppn;
        cur[dtlb_chk_slot].resp_perm  = l2_hit_perm;
        cur[dtlb_chk_slot].resp_level = l2_hit_level;
      end
    end

    // Deliver one ready response to DTLB if output port is free (round-robin)
    dtlb_resp_v_d     = dtlb_resp_v_a;
    dtlb_resp_fault_d = dtlb_resp_fault_q;
    dtlb_resp_vpn_d   = dtlb_resp_vpn_q;
    dtlb_resp_ppn_d   = dtlb_resp_ppn_q;
    dtlb_resp_perm_d  = dtlb_resp_perm_q;
    dtlb_resp_lvl_d   = dtlb_resp_lvl_q;
    dtlb_resp_rr_d    = dtlb_resp_rr_q;
    sent              = 1'b0;
    s_idx             = '0;

    if (!dtlb_resp_v_a) begin
      for (int k = 0; k < NSLOTS; k++) begin
        s_idx = SLOT_W'(dtlb_resp_rr_q + SLOT_W'(k));
        if (!sent && cur[s_idx].valid && cur[s_idx].resp_ready) begin
          sent              = 1'b1;
          dtlb_resp_rr_d    = SLOT_W'(s_idx + SLOT_W'(1));
          dtlb_resp_v_d     = 1'b1;
          dtlb_resp_fault_d = cur[s_idx].resp_fault;
          dtlb_resp_vpn_d   = cur[s_idx].vpn;
          dtlb_resp_ppn_d   = cur[s_idx].resp_ppn;
          dtlb_resp_perm_d  = cur[s_idx].resp_perm;
          dtlb_resp_lvl_d   = cur[s_idx].resp_level;
          cur[s_idx]        = '0;
        end
      end
    end

    if (dtlb_flush) begin
      dtlb_resp_v_d = 1'b0;
      for (int s = 0; s < NSLOTS; s++) dtlb_d[s] = '0;
    end else begin
      for (int s = 0; s < NSLOTS; s++) dtlb_d[s] = cur[s];
    end
  end

  // ---- Step 7: sequential state update ----
  always_ff @(posedge clk) begin
    if (!rst_n) begin
      state_q           <= PW_IDLE;
      owner_q           <= 1'b0;
      rr_q              <= 1'b0;
      walk_req_v_q      <= 1'b0;
      walk_req_addr_q   <= '0;
      req_id_q          <= '0;
      level_q           <= '0;
      cur_vpn_q         <= '0;
      cur_root_q        <= '0;
      cur_stlb_idx_q    <= '0;
      walk_dtlb_slot_q  <= '0;
      for (int s = 0; s < NSLOTS; s++) dtlb_q[s] <= '0;
      dtlb_ptw_rr_q     <= '0;
      dtlb_resp_rr_q    <= '0;
      dtlb_resp_v_q     <= 1'b0;
      dtlb_resp_fault_q <= 1'b0;
      dtlb_resp_vpn_q   <= '0;
      dtlb_resp_ppn_q   <= '0;
      dtlb_resp_perm_q  <= '0;
      dtlb_resp_lvl_q   <= '0;
      stlb_wr_pend_q    <= '0;
    end else begin
      state_q           <= state_d;
      owner_q           <= owner_b;
      walk_req_v_q      <= walk_req_v_d;
      walk_req_addr_q   <= walk_req_addr_d;
      req_id_q          <= req_id_c;
      for (int s = 0; s < NSLOTS; s++) dtlb_q[s] <= dtlb_d[s];
      dtlb_resp_rr_q    <= dtlb_resp_rr_d;
      dtlb_resp_v_q     <= dtlb_resp_v_d;
      dtlb_resp_fault_q <= dtlb_resp_fault_d;
      dtlb_resp_vpn_q   <= dtlb_resp_vpn_d;
      dtlb_resp_ppn_q   <= dtlb_resp_ppn_d;
      dtlb_resp_perm_q  <= dtlb_resp_perm_d;
      dtlb_resp_lvl_q   <= dtlb_resp_lvl_d;

      if (sel_dtlb) begin
        rr_q             <= 1'b1;
        dtlb_ptw_rr_q    <= SLOT_W'(dtlb_cand_slot + SLOT_W'(1));
        walk_dtlb_slot_q <= dtlb_cand_slot;
        cur_vpn_q        <= dtlb_cand_vpn;
        cur_root_q       <= dtlb_cand_root;
        cur_stlb_idx_q   <= stlb_hash(dtlb_cand_vpn);
        if (l2_hit_pwc) begin
          level_q    <= l2_pwc_next_level;
        end else begin
          level_q    <= PT_LVL_W'(PT_LEVELS - 1);
        end
      end else if (sel_itlb) begin
        rr_q           <= 1'b0;
        cur_vpn_q      <= itlb_vpn_a;
        cur_root_q     <= itlb_root_ppn_a;
        cur_stlb_idx_q <= stlb_hash(itlb_vpn_a);
      end

      if (itlb_stlb_pwc) begin
        level_q    <= l2_pwc_next_level;
      end else if (itlb_stlb_miss) begin
        level_q    <= PT_LVL_W'(PT_LEVELS - 1);
      end else if (go_next) begin
        level_q    <= pte_level - PT_LVL_W'(1);
      end

      // 1-cycle STLB 4KB write buffer (strictly 1RW conflict-free)
      if (sfence_flush) begin
        stlb_wr_pend_q.valid <= 1'b0;
      end else if (ev_wr_4k_leaf) begin
        stlb_wr_pend_q <= '{
          valid: 1'b1,
          idx:   stlb_hash(ev_vpn),
          vpn:   ev_vpn,
          root:  ev_root,
          ppn:   pte_ppn,
          perm:  pte_perm
        };
      end else begin
        stlb_wr_pend_q.valid <= 1'b0;
      end
    end
  end

`ifndef SYNTHESIS
  logic              chk_dtlb_cand_v;
  logic [SLOT_W-1:0] chk_dtlb_cand_slot;
  always_comb begin
    logic [SLOT_W-1:0] s;
    chk_dtlb_cand_v    = 1'b0;
    chk_dtlb_cand_slot = '0;
    s                  = '0;
    for (int k = 0; k < NSLOTS; k++) begin
      s = SLOT_W'(dtlb_ptw_rr_q + SLOT_W'(k));
      if (!chk_dtlb_cand_v && dtlb_a[s].valid && dtlb_a[s].stlb_checked &&
          !dtlb_a[s].in_ptw && !dtlb_a[s].resp_ready) begin
        chk_dtlb_cand_v    = 1'b1;
        chk_dtlb_cand_slot = s;
      end
    end
  end
  assert property (@(posedge clk) disable iff (!rst_n)
    (dtlb_cand_v == chk_dtlb_cand_v) && (!dtlb_cand_v || (dtlb_cand_slot == chk_dtlb_cand_slot)));
  assert property (@(posedge clk) disable iff (!rst_n)
    !sel_dtlb || ((dtlb_cand_vpn == dtlb_a[dtlb_cand_slot].vpn) && (dtlb_cand_root == dtlb_a[dtlb_cand_slot].root)));
  assert property (@(posedge clk) disable iff (!rst_n) !(grant_valid && event_valid));
  assert property (@(posedge clk) disable iff (!rst_n) !(in_itlb_stlb_lk && dtlb_chk_en));
  assert property (@(posedge clk) disable iff (!rst_n) !(lk_rd_en && stlb_wr_pend_q.valid));
  // W10-T5 SVA: pure-FF walk_req_v_q/walk_req_addr_q exactly track state_q & PTE address
  logic [PT_PPN_W-1:0]      _sva_next_ppn_q;
  logic [PT_VPN_PART_W-1:0] _sva_next_vpn_part;
  always_ff @(posedge clk) begin
    if (!rst_n) _sva_next_ppn_q <= '0;
    else if (sel_dtlb && l2_hit_pwc) _sva_next_ppn_q <= l2_pwc_ppn;
    else if (itlb_stlb_pwc)          _sva_next_ppn_q <= l2_pwc_ppn;
    else if (go_next)                _sva_next_ppn_q <= pte_ppn;
  end
  always_comb begin
    case (level_q)
      PT_LVL_W'(0): _sva_next_vpn_part = cur_vpn_q[0 * PT_VPN_PART_W +: PT_VPN_PART_W];
      PT_LVL_W'(1): _sva_next_vpn_part = cur_vpn_q[1 * PT_VPN_PART_W +: PT_VPN_PART_W];
      default:      _sva_next_vpn_part = cur_vpn_q[(PT_LEVELS - 1) * PT_VPN_PART_W +: PT_VPN_PART_W];
    endcase
  end
  assert property (@(posedge clk) disable iff (!rst_n)
    walk_req_v_q == ((state_q == PW_FIRST_REQ) || (state_q == PW_NEXT_REQ)));
  assert property (@(posedge clk) disable iff (!rst_n)
    (state_q == PW_FIRST_REQ) |->
      (walk_read_addr == {cur_root_q, cur_vpn_q[PT_VPN_PART_W * (PT_LEVELS - 1) +: PT_VPN_PART_W], PT_PTE_SHIFT'(0)}));
  assert property (@(posedge clk) disable iff (!rst_n)
    (state_q == PW_NEXT_REQ) |->
      (walk_read_addr == {_sva_next_ppn_q, _sva_next_vpn_part, PT_PTE_SHIFT'(0)}));
  assert property (@(posedge clk) disable iff (!rst_n)
    grant_valid |-> issue_walk_read);
`endif

endmodule

`default_nettype wire
