// Formal CEC miter for Wave 8 W8-A C8 (ptw_walk_l2tlb + ptw_walk_engine):
// Instantiates ACTUAL production ptw_walk_engine (which instantiates production ptw_walk_l2tlb;
// EVERT_DFF=1 exposes all state FFs as unconstrained symbolic inputs; STLB SRAMs are pruned by opt_clean
// when comparing PWC/engine comb logic). Proves:
//   1) ptw_walk_l2tlb parallel 1-hot PWC lookup + wr_pwc_oh match original 32-deep reverse loops
//      under the wr_pwc uniqueness invariant ($onehot0 on L1/L2/wr matches).
//   2) ptw_walk_engine pure-FF dtlb_q dtlb_cand_*, idle-selected pwc_lk_*, walk_read_addr, and
//      pure-FF state_q event_hit/pte_level/state_d match original dtlb_a & state_c logic under
//      !(grant_valid && event_valid) and legal state_q enum encoding.
`default_nettype none

module cec_w8a_ptw_walk
  import memcpu_pkg::*;
  import ttg_cfg_pkg::*;
  import ttg_sram_pkg::*;
(
  input  logic                    clk,
  input  logic                    rst_n,
  input  logic                    dtlb_req_valid,
  input  logic [PT_VPN_W-1:0]     dtlb_req_vpn,
  input  logic [PT_PPN_IN_W-1:0]  dtlb_req_root_ppn,
  input  logic                    dtlb_resp_consumed,
  input  logic                    dtlb_flush,
  input  logic                    itlb_pending_a,
  input  logic [PT_VPN_W-1:0]     itlb_vpn_a,
  input  logic [PT_PPN_W-1:0]     itlb_root_ppn_a,
  input  logic                    itlb_flush,
  input  logic                    sfence_flush,
  input  logic                    grant_valid,
  input  logic [PT_ID_W-1:0]      grant_req_id,
  input  logic                    event_valid,
  input  logic [XLEN_BITS-1:0]    event_data,
  input  logic [PT_ID_W-1:0]      event_req_id,
  input  logic                    wakeup_walk,
  output logic                    trigger
);
  (* keep *) logic assume_ok;

  logic                 dtlb_req_ready, dtlb_resp_valid, dtlb_resp_fault;
  logic [PT_VPN_W-1:0]  dtlb_resp_vpn;
  logic [PT_PPN_W-1:0]  dtlb_resp_leaf_ppn;
  logic [PT_PERM_W-1:0] dtlb_resp_leaf_perm;
  logic [PT_LVL_W-1:0]  dtlb_resp_leaf_level;
  logic                 itlb_sel, itlb_publish, pub_fault;
  logic [PT_PPN_W-1:0]  pub_ppn;
  logic [PT_PERM_W-1:0] pub_perm;
  logic [PT_LVL_W-1:0]  pub_level;
  logic                 issue_walk_read;
  logic [PA_BITS-1:0]   walk_read_addr;

  ptw_walk_engine u_dut (
    .clk                  (clk),
    .rst_n                (rst_n),
    .rst_sw_addr          ('0),
    .sram_cfg             (DEFAULT_SRAM_CFG),
    .dtlb_req_valid       (dtlb_req_valid),
    .dtlb_req_vpn         (dtlb_req_vpn),
    .dtlb_req_root_ppn    (dtlb_req_root_ppn),
    .dtlb_resp_consumed   (dtlb_resp_consumed),
    .dtlb_flush           (dtlb_flush),
    .dtlb_req_ready       (dtlb_req_ready),
    .dtlb_resp_valid      (dtlb_resp_valid),
    .dtlb_resp_fault      (dtlb_resp_fault),
    .dtlb_resp_vpn        (dtlb_resp_vpn),
    .dtlb_resp_leaf_ppn   (dtlb_resp_leaf_ppn),
    .dtlb_resp_leaf_perm  (dtlb_resp_leaf_perm),
    .dtlb_resp_leaf_level (dtlb_resp_leaf_level),
    .itlb_pending_a       (itlb_pending_a),
    .itlb_vpn_a           (itlb_vpn_a),
    .itlb_root_ppn_a      (itlb_root_ppn_a),
    .itlb_flush           (itlb_flush),
    .itlb_sel             (itlb_sel),
    .itlb_publish         (itlb_publish),
    .pub_fault            (pub_fault),
    .pub_ppn              (pub_ppn),
    .pub_perm             (pub_perm),
    .pub_level            (pub_level),
    .sfence_flush         (sfence_flush),
    .grant_valid          (grant_valid),
    .grant_req_id         (grant_req_id),
    .event_valid          (event_valid),
    .event_data           (event_data),
    .event_req_id         (event_req_id),
    .wakeup_walk          (wakeup_walk),
    .issue_walk_read      (issue_walk_read),
    .walk_read_addr       (walk_read_addr)
  );

  // ---- Structural invariants enforced by mem_route SVA + wr_pwc in-place overwrite ----
  wire pwc_l1_oh0 = ((u_dut.u_l2tlb.pwc_l1_oh & (u_dut.u_l2tlb.pwc_l1_oh - PT_PWC_N'(1))) == '0);
  wire pwc_l2_oh0 = ((u_dut.u_l2tlb.pwc_l2_oh & (u_dut.u_l2tlb.pwc_l2_oh - PT_PWC_N'(1))) == '0);
  wire pwc_wr_oh0 = ((u_dut.u_l2tlb.pwc_wr_match_vec &
                      (u_dut.u_l2tlb.pwc_wr_match_vec - PT_PWC_N'(1))) == '0);
  wire legal_st   = (u_dut.state_q == PW_IDLE)       || (u_dut.state_q == PW_STLB_LK)    ||
                    (u_dut.state_q == PW_FIRST_REQ)  || (u_dut.state_q == PW_FIRST_WAIT) ||
                    (u_dut.state_q == PW_NEXT_REQ)   || (u_dut.state_q == PW_NEXT_WAIT);
  assign assume_ok = legal_st && !(grant_valid && event_valid) && pwc_l1_oh0 && pwc_l2_oh0 && pwc_wr_oh0;

  // ---- Frozen pre-Wave-8 golden reference on u_dut's exact exposed FF state ----
  localparam int NSLOTS = DTLB_WALK_SLOTS;
  localparam int SLOT_W = $clog2(NSLOTS);

  // 1) Frozen dtlb_cand_v / dtlb_cand_slot from post-insertion u_dut.dtlb_a
  logic              ref_dtlb_cand_v;
  logic [SLOT_W-1:0] ref_dtlb_cand_slot;
  always_comb begin
    logic [SLOT_W-1:0] s;
    ref_dtlb_cand_v    = 1'b0;
    ref_dtlb_cand_slot = '0;
    s                  = '0;
    for (int k = 0; k < NSLOTS; k++) begin
      s = SLOT_W'(u_dut.dtlb_ptw_rr_q + SLOT_W'(k));
      if (!ref_dtlb_cand_v && u_dut.dtlb_a[s].valid && u_dut.dtlb_a[s].stlb_checked &&
          !u_dut.dtlb_a[s].in_ptw && !u_dut.dtlb_a[s].resp_ready) begin
        ref_dtlb_cand_v    = 1'b1;
        ref_dtlb_cand_slot = s;
      end
    end
  end

  wire ref_idle     = (u_dut.state_q == PW_IDLE);
  wire ref_sel_dtlb = ref_idle && (u_dut.rr_q == 1'b0 ? ref_dtlb_cand_v : (!u_dut.itlb_cand_v && ref_dtlb_cand_v));
  wire ref_sel_itlb = ref_idle && (u_dut.rr_q == 1'b1 ? u_dut.itlb_cand_v : (!ref_dtlb_cand_v && u_dut.itlb_cand_v));
  wire ref_pwc_en   = ref_sel_dtlb || u_dut.in_itlb_stlb_lk;
  wire [PT_VPN_W-1:0] ref_pwc_vpn  = ref_sel_dtlb ? u_dut.dtlb_a[ref_dtlb_cand_slot].vpn  : u_dut.cur_vpn_q;
  wire [PT_PPN_W-1:0] ref_pwc_root = ref_sel_dtlb ? u_dut.dtlb_a[ref_dtlb_cand_slot].root : u_dut.cur_root_q;

  // 2) Frozen 32-deep reverse loop PWC lookup
  wire [PT_VPN_PART_W-1:0] ref_vpn2 = ref_pwc_vpn[2 * PT_VPN_PART_W +: PT_VPN_PART_W];
  wire [PT_VPN_PART_W-1:0] ref_vpn1 = ref_pwc_vpn[1 * PT_VPN_PART_W +: PT_VPN_PART_W];
  logic                ref_l1_hit, ref_l2_hit, ref_hit_pwc;
  logic [PT_PPN_W-1:0] ref_l1_ppn, ref_l2_ppn, ref_pwc_ppn;
  logic [PT_LVL_W-1:0] ref_pwc_nlvl;
  always_comb begin
    ref_l1_hit = 1'b0; ref_l1_ppn = '0;
    ref_l2_hit = 1'b0; ref_l2_ppn = '0;
    for (int i = PT_PWC_N - 1; i >= 0; i--) begin
      if (ref_pwc_en && u_dut.u_l2tlb.pwc_valid_q[i] && u_dut.u_l2tlb.pwc_isl1_q[i] &&
          (u_dut.u_l2tlb.pwc_root_q[i] == ref_pwc_root) &&
          (u_dut.u_l2tlb.pwc_vpn2_q[i] == ref_vpn2) && (u_dut.u_l2tlb.pwc_vpn1_q[i] == ref_vpn1)) begin
        ref_l1_hit = 1'b1;
        ref_l1_ppn = u_dut.u_l2tlb.pwc_ppn_q[i];
      end
      if (ref_pwc_en && u_dut.u_l2tlb.pwc_valid_q[i] && !u_dut.u_l2tlb.pwc_isl1_q[i] &&
          (u_dut.u_l2tlb.pwc_root_q[i] == ref_pwc_root) &&
          (u_dut.u_l2tlb.pwc_vpn2_q[i] == ref_vpn2)) begin
        ref_l2_hit = 1'b1;
        ref_l2_ppn = u_dut.u_l2tlb.pwc_ppn_q[i];
      end
    end
  end
  assign ref_hit_pwc  = ref_l1_hit || ref_l2_hit;
  assign ref_pwc_ppn  = ref_l1_hit ? ref_l1_ppn : ref_l2_ppn;
  assign ref_pwc_nlvl = ref_l1_hit ? PT_LVL_W'(0) : PT_LVL_W'(1);

  // 3) Frozen walk_read_addr + state_b/c + event_hit + pte_level
  logic               ref_issue_rd;
  logic [PA_BITS-1:0] ref_rd_addr;
  always_comb begin
    logic [PT_VPN_PART_W-1:0] svp;
    ref_issue_rd = 1'b0;
    ref_rd_addr  = '0;
    svp = (ref_pwc_nlvl == PT_LVL_W'(0))
          ? u_dut.dtlb_a[ref_dtlb_cand_slot].vpn[0 * PT_VPN_PART_W +: PT_VPN_PART_W]
          : u_dut.dtlb_a[ref_dtlb_cand_slot].vpn[1 * PT_VPN_PART_W +: PT_VPN_PART_W];
    if (ref_sel_dtlb) begin
      ref_issue_rd = 1'b1;
      if (ref_hit_pwc) begin
        ref_rd_addr = {ref_pwc_ppn, svp, PT_PTE_SHIFT'(0)};
      end else begin
        ref_rd_addr = {u_dut.dtlb_a[ref_dtlb_cand_slot].root,
                       u_dut.dtlb_a[ref_dtlb_cand_slot].vpn[PT_VPN_PART_W * (PT_LEVELS - 1) +: PT_VPN_PART_W],
                       PT_PTE_SHIFT'(0)};
      end
    end else if (u_dut.state_q == PW_FIRST_REQ) begin
      ref_issue_rd = 1'b1;
      ref_rd_addr  = {u_dut.cur_root_q,
                      u_dut.cur_vpn_q[PT_VPN_PART_W * (PT_LEVELS - 1) +: PT_VPN_PART_W], PT_PTE_SHIFT'(0)};
    end else if (u_dut.state_q == PW_NEXT_REQ) begin
      ref_issue_rd = 1'b1;
      ref_rd_addr  = {u_dut.next_ppn_q, u_dut.next_vpn_part, PT_PTE_SHIFT'(0)};
    end
  end

  ptw_state_e ref_state_b, ref_state_c;
  logic [PT_ID_W-1:0] ref_req_id_c;
  always_comb begin
    ref_state_b = u_dut.state_q;
    if (ref_sel_dtlb)      ref_state_b = ref_hit_pwc ? PW_NEXT_REQ : PW_FIRST_REQ;
    else if (ref_sel_itlb) ref_state_b = PW_STLB_LK;
    ref_state_c  = ref_state_b;
    ref_req_id_c = u_dut.req_id_q;
    if (grant_valid) begin
      ref_req_id_c = grant_req_id;
      if (ref_state_b == PW_FIRST_REQ)     ref_state_c = PW_FIRST_WAIT;
      else if (ref_state_b == PW_NEXT_REQ) ref_state_c = PW_NEXT_WAIT;
    end
  end
  wire ref_in_fw     = (ref_state_c == PW_FIRST_WAIT);
  wire ref_in_nw     = (ref_state_c == PW_NEXT_WAIT);
  wire ref_event_hit = event_valid && (ref_in_fw || ref_in_nw) && (event_req_id == ref_req_id_c);
  wire [PT_LVL_W-1:0] ref_pte_level = ref_in_fw ? PT_LVL_W'(PT_LEVELS - 1) : u_dut.level_q;

  // 4) Frozen 32-deep reverse loop wr_pwc_slot
  wire ref_wr_isl1 = (ref_pte_level == PT_LVL_W'(1));
  wire [PT_VPN_PART_W-1:0] ref_wr_vpn2 = u_dut.cur_vpn_q[2 * PT_VPN_PART_W +: PT_VPN_PART_W];
  wire [PT_VPN_PART_W-1:0] ref_wr_vpn1 = u_dut.cur_vpn_q[1 * PT_VPN_PART_W +: PT_VPN_PART_W];
  logic                    ref_wr_has_m, ref_wr_has_i, ref_wr_evict;
  logic [PT_PWC_IDX_W-1:0] ref_wr_mslot, ref_wr_islot, ref_wr_slot;
  always_comb begin
    ref_wr_has_m = 1'b0; ref_wr_mslot = '0;
    ref_wr_has_i = 1'b0; ref_wr_islot = '0;
    for (int i = PT_PWC_N - 1; i >= 0; i--) begin
      if (u_dut.u_l2tlb.pwc_valid_q[i] && (u_dut.u_l2tlb.pwc_isl1_q[i] == ref_wr_isl1) &&
          (u_dut.u_l2tlb.pwc_root_q[i] == u_dut.cur_root_q) &&
          (u_dut.u_l2tlb.pwc_vpn2_q[i] == ref_wr_vpn2) &&
          (!ref_wr_isl1 || (u_dut.u_l2tlb.pwc_vpn1_q[i] == ref_wr_vpn1))) begin
        ref_wr_has_m = 1'b1;
        ref_wr_mslot = PT_PWC_IDX_W'(i);
      end
      if (!u_dut.u_l2tlb.pwc_valid_q[i]) begin
        ref_wr_has_i = 1'b1;
        ref_wr_islot = PT_PWC_IDX_W'(i);
      end
    end
    ref_wr_evict = !ref_wr_has_m && !ref_wr_has_i;
    ref_wr_slot  = ref_wr_has_m ? ref_wr_mslot : (ref_wr_has_i ? ref_wr_islot : u_dut.u_l2tlb.pwc_rr_q);
  end
  wire [PT_PWC_N-1:0] ref_wr_oh = PT_PWC_N'(1) << ref_wr_slot;

  // Compare EVERY refactored output and internal decision bit-for-bit!
  wire mismatch =
    (u_dut.dtlb_cand_v != ref_dtlb_cand_v) ||
    (ref_dtlb_cand_v && (u_dut.dtlb_cand_slot != ref_dtlb_cand_slot)) ||
    (u_dut.sel_dtlb != ref_sel_dtlb) ||
    (u_dut.sel_itlb != ref_sel_itlb) ||
    (ref_sel_dtlb && ((u_dut.dtlb_cand_vpn != u_dut.dtlb_a[ref_dtlb_cand_slot].vpn) ||
                      (u_dut.dtlb_cand_root != u_dut.dtlb_a[ref_dtlb_cand_slot].root))) ||
    (u_dut.l2_hit_pwc != ref_hit_pwc) ||
    (u_dut.l2_pwc_ppn != ref_pwc_ppn) ||
    (u_dut.l2_pwc_next_level != ref_pwc_nlvl) ||
    (issue_walk_read != ref_issue_rd) ||
    (walk_read_addr != ref_rd_addr) ||
    (u_dut.state_b != ref_state_b) ||
    (u_dut.state_c != ref_state_c) ||
    (u_dut.event_hit != ref_event_hit) ||
    (ref_event_hit && (u_dut.pte_level != ref_pte_level)) ||
    (u_dut.ev_wr_pwc && ((u_dut.u_l2tlb.pwc_evict != ref_wr_evict) ||
                         (u_dut.u_l2tlb.wr_pwc_oh != ref_wr_oh)));

  assign trigger = assume_ok && mismatch;
endmodule

`default_nettype wire
