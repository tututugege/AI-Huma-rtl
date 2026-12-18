// Ref: MemSubSystem/include/MemPtwBlock.h  select_walk_owner, apply_grant, apply_events, apply_wakeups
`default_nettype none

// The shared walker FSM:  IDLE -> FIRST_REQ -> FIRST_WAIT -> (NEXT_REQ -> NEXT_WAIT) -> IDLE.
// One cycle = select (IDLE only: round robin between the clients, a request latched THIS cycle can win) -> read request
// (issue / addr, combinational from the post-select state) -> grant from the route block (REQ -> WAIT, id kept)
// -> PTE event (id must match the granted request, otherwise it is a stale answer of a flushed walk and is ignored)
// -> wakeup (the read has to be re-issued: WAIT -> REQ) -> flush of the owner client (-> IDLE).
module ptw_walk_engine import memcpu_pkg::*; import ttg_cfg_pkg::*; import ttg_sram_pkg::*; (
  input  logic clk,
  input  logic rst_n,
  input  logic [SRAM_SWEEP_AW-1:0] rst_sw_addr,
`ifdef VERILATOR
  input  sram_cfg_t                sram_cfg = DEFAULT_SRAM_CFG,
`else
  input  sram_cfg_t                sram_cfg,
`endif
  // clients
  input  logic [PT_NCLIENT-1:0]   client_pending_a,
  input  logic [PT_VPN_W-1:0]     client_vpn_a      [PT_NCLIENT],
  input  logic [PT_PPN_W-1:0]     client_root_ppn_a [PT_NCLIENT],
  input  logic [PT_NCLIENT-1:0]   client_flush,
  input  logic                    sfence_flush,
  output logic [PT_NCLIENT-1:0]   client_sel,
  output logic [PT_NCLIENT-1:0]   client_publish,
  output logic                    pub_fault,
  output logic [PT_PPN_W-1:0]     pub_ppn,
  output logic [PT_PERM_W-1:0]    pub_perm,
  output logic [PT_LVL_W-1:0]     pub_level,
  // route block feedback
  input  logic                    grant_valid,
  input  logic [PT_ID_W-1:0]      grant_req_id,
  input  logic                    event_valid,
  input  logic [XLEN_BITS-1:0]    event_data,
  input  logic [PT_ID_W-1:0]      event_req_id,
  input  logic                    wakeup_walk,
  // read request towards the route block
  output logic                    issue_walk_read,
  output logic [31:0]             walk_read_addr
);

  ptw_state_e              state_q;
  logic                    owner_q;       // client of the active walk (meaningful unless IDLE)
  logic                    rr_q;          // client preferred by the next selection
  logic [PT_PPN_W-1:0]     next_ppn_q;    // ppn of the latest pointer PTE / PWC hit: base of the next table read
  logic [PT_ID_W-1:0]      req_id_q;      // id of the granted read (meaningful in *_WAIT)
  logic [PT_LVL_W-1:0]     level_q;       // level of the PTE read in flight (Sv39: 2, 1, 0)
  // Registered active-walk request metadata (loaded on select_any; severs client_vpn_a false paths, 0-cycle)
  logic [PT_VPN_W-1:0]     cur_vpn_q;
  logic [PT_PPN_W-1:0]     cur_root_q;
  logic [PT_STLB_IDX_W-1:0] cur_stlb_idx_q;

  // ---- select (IDLE only; round robin, rr_q first) ----
  wire idle = state_q == PW_IDLE;
  logic pick_first, pick_second;
  wire  first  = rr_q;
  wire  second = !rr_q;
  assign pick_first  = idle && client_pending_a[first];
  assign pick_second = idle && !client_pending_a[first] && client_pending_a[second];
  wire  select_any   = pick_first || pick_second;
  wire  sel_client   = pick_first ? first : second;
  always_comb begin
    client_sel = '0;
    if (select_any) client_sel[sel_client] = 1'b1;
  end

  // state after select
  ptw_state_e state_b;
  logic       owner_b;
  always_comb begin
    state_b = select_any ? PW_STLB_LK : state_q;
    owner_b = select_any ? sel_client : owner_q;
  end

  // ---- read request (only in PW_FIRST_REQ / PW_NEXT_REQ; pure-FF cur_vpn_q/cur_root_q!) ----
  wire [PT_VPN_W-1:0] cur_vpn  = cur_vpn_q;
  wire [PT_PPN_W-1:0] cur_root = cur_root_q;
  logic [PT_VPN_PART_W-1:0] next_vpn_part;
  always_comb begin
    case (level_q)
      PT_LVL_W'(0): next_vpn_part = cur_vpn[0 * PT_VPN_PART_W +: PT_VPN_PART_W];
      PT_LVL_W'(1): next_vpn_part = cur_vpn[1 * PT_VPN_PART_W +: PT_VPN_PART_W];
      default:      next_vpn_part = cur_vpn[(PT_LEVELS - 1) * PT_VPN_PART_W +: PT_VPN_PART_W];
    endcase
  end
  always_comb begin
    issue_walk_read = 1'b0;
    walk_read_addr  = 32'd0;
    // PTE address = table base + VPN[level] * PTE size
    if (state_q == PW_FIRST_REQ) begin
      issue_walk_read = 1'b1;
      walk_read_addr  = {cur_root, cur_vpn[PT_VPN_PART_W * (PT_LEVELS - 1) +: PT_VPN_PART_W], PT_PTE_SHIFT'(0)};
    end else if (state_q == PW_NEXT_REQ) begin
      issue_walk_read = 1'b1;
      walk_read_addr  = {next_ppn_q, next_vpn_part, PT_PTE_SHIFT'(0)};
    end
  end

  // ---- grant (state_q is already PW_FIRST_REQ or PW_NEXT_REQ; independent of select_any) ----
  ptw_state_e state_c;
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

  // ---- PTE event (independent of select_any) ----
  wire in_first_wait = (state_q == PW_FIRST_WAIT) || (grant_valid && (state_q == PW_FIRST_REQ));
  wire in_next_wait  = (state_q == PW_NEXT_WAIT) || (grant_valid && (state_q == PW_NEXT_REQ));
  wire in_wait       = in_first_wait || in_next_wait;
  wire event_hit  = event_valid && in_wait && (event_req_id == req_id_c);
  logic pte_fault, pte_pointer, pte_leaf;
  logic [PT_LVL_W-1:0]  pte_level;
  logic [PT_PPN_W-1:0]  pte_ppn;
  logic [PT_PERM_W-1:0] pte_perm;
  // the first read of a walk is at the top level, the following ones at level_q (one below the previous)
  assign pte_level = in_first_wait ? PT_LVL_W'(PT_LEVELS - 1) : level_q;
  ptw_walk_pte u_pte (
    .pte(event_data), .level(pte_level),
    .fault(pte_fault), .pointer(pte_pointer), .leaf(pte_leaf), .ppn(pte_ppn), .perm(pte_perm)
  );

  // ---- L2 TLB + Superpage CAM + Sv39 PWC ----
  // Pre-hash STLB index per client in parallel with round-robin select, leaving a single 2:1 mux before SRAM ADR.
  wire in_stlb_lk = (state_q == PW_STLB_LK);
  logic [PT_STLB_IDX_W-1:0] client_stlb_idx [PT_NCLIENT];
  for (genvar c = 0; c < PT_NCLIENT; c++) begin : g_stlb_hash
    assign client_stlb_idx[c] =
        client_vpn_a[c][PT_STLB_IDX_W-1:0] ^ client_vpn_a[c][PT_VPN_PART_W +: PT_STLB_IDX_W];
  end
  wire [PT_STLB_IDX_W-1:0] lk_rd_idx = pick_first ? client_stlb_idx[first] : client_stlb_idx[second];
  logic                 l2_hit_leaf, l2_hit_pwc;
  logic [PT_PPN_W-1:0]  l2_hit_ppn, l2_pwc_ppn;
  logic [PT_PERM_W-1:0] l2_hit_perm;
  logic [PT_LVL_W-1:0]  l2_hit_level, l2_pwc_next_level;
  ptw_walk_l2tlb u_l2tlb (
    .clk, .rst_n, .rst_sw_addr, .sram_cfg, .sfence_flush,
    .lk_rd_en       (select_any),
    .lk_rd_idx      (lk_rd_idx),
    .cur_stlb_idx   (cur_stlb_idx_q),
    .lk_en          (in_stlb_lk),
    .lk_vpn         (cur_vpn),
    .lk_root        (cur_root),
    .hit_leaf       (l2_hit_leaf),
    .hit_ppn        (l2_hit_ppn),
    .hit_perm       (l2_hit_perm),
    .hit_level      (l2_hit_level),
    .hit_pwc        (l2_hit_pwc),
    .pwc_ppn        (l2_pwc_ppn),
    .pwc_next_level (l2_pwc_next_level),
    .wr_leaf        (event_hit && pte_leaf),
    .wr_pwc         (event_hit && pte_pointer),
    .wr_vpn         (cur_vpn),
    .wr_root        (cur_root),
    .wr_ppn         (pte_ppn),
    .wr_perm        (pte_perm),
    .wr_level       (pte_level)
  );

  wire stlb_publish = in_stlb_lk && l2_hit_leaf;
  wire stlb_pwc_go  = in_stlb_lk && l2_hit_pwc;
  wire stlb_miss    = in_stlb_lk && !l2_hit_leaf && !l2_hit_pwc;
  wire publish_any  = stlb_publish || (event_hit && (pte_fault || pte_leaf));
  wire go_next      = event_hit && pte_pointer;

  assign pub_fault  = stlb_publish ? 1'b0         : pte_fault;
  assign pub_ppn    = stlb_publish ? l2_hit_ppn   : pte_ppn;
  assign pub_perm   = stlb_publish ? l2_hit_perm  : pte_perm;
  assign pub_level  = stlb_publish ? l2_hit_level : pte_level;

  always_comb begin
    client_publish = '0;
    if (publish_any) client_publish[owner_q] = 1'b1;
  end

  ptw_state_e state_e;
  always_comb begin
    state_e = state_c;
    if (publish_any)                   state_e = PW_IDLE;
    else if (stlb_pwc_go || go_next) state_e = PW_NEXT_REQ;
    else if (stlb_miss)              state_e = PW_FIRST_REQ;
  end

  // ---- wakeup: re-issue the read of an active walk ----
  ptw_state_e state_w;
  always_comb begin
    state_w = state_e;
    if (wakeup_walk) begin
      if (state_e == PW_FIRST_WAIT)     state_w = PW_FIRST_REQ;
      else if (state_e == PW_NEXT_WAIT) state_w = PW_NEXT_REQ;
    end
  end

  // ---- flush of the owner client abandons the walk ----
  wire flush_owner = (state_w != PW_IDLE) && client_flush[owner_b];
  ptw_state_e state_d;
  always_comb state_d = flush_owner ? PW_IDLE : state_w;

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      state_q        <= PW_IDLE;
      owner_q        <= 1'b0;
      rr_q           <= 1'b0;
      next_ppn_q     <= '0;
      req_id_q       <= '0;
      level_q        <= '0;
      cur_vpn_q      <= '0;
      cur_root_q     <= '0;
      cur_stlb_idx_q <= '0;
    end else begin
      state_q  <= state_d;
      owner_q  <= owner_b;
      req_id_q <= req_id_c;
      if (select_any) begin
        rr_q           <= !sel_client;
        cur_vpn_q      <= client_vpn_a[sel_client];
        cur_root_q     <= client_root_ppn_a[sel_client];
        cur_stlb_idx_q <= lk_rd_idx;
      end
      if (stlb_pwc_go) begin
        next_ppn_q <= l2_pwc_ppn;
        level_q  <= l2_pwc_next_level;
      end else if (stlb_miss) begin
        level_q  <= PT_LVL_W'(PT_LEVELS - 1);
      end else if (go_next) begin
        next_ppn_q <= pte_ppn;
        level_q  <= pte_level - PT_LVL_W'(1);
      end
    end
  end

`ifndef SYNTHESIS
  assert property (@(posedge clk) disable iff (!rst_n)
    (state_q != PW_IDLE) |-> (cur_vpn_q == client_vpn_a[owner_q] &&
                              cur_root_q == client_root_ppn_a[owner_q] &&
                              cur_stlb_idx_q == (cur_vpn_q[PT_STLB_IDX_W-1:0] ^
                                                 cur_vpn_q[PT_VPN_PART_W +: PT_STLB_IDX_W])));
`endif

endmodule

`default_nettype wire
