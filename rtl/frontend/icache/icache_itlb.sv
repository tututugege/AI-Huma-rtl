// Ref: front-end/icache/ICacheTop.cpp  comb_mmu_view;  back-end/Lsu/TlbMmu.cpp  TlbMmu (Kind::ITLB)
`default_nettype none

// Instruction TLB with page-table-walk client: the shared tlb_mmu_core with one fetch port.  The I-cache asks
// for the page of
// the fetch ({vtag, 12'b0}, access type fetch); the answer is (ppn_valid, ppn) for a hit, (ppn_valid, page_fault) for a
// permission/translation fault, nothing for a miss (the I-cache simply asks again next cycle).
// Modes per cycle (fence > cancel > translate): SFENCE.VMA flush, refetch cancels the walk.  Assumption
// (docs/modules/icache.md):
// itlb_flush always comes together with refetch, as in BackTop (SFENCE.VMA also flushes the pipe).
module icache_itlb import ttg_cfg_pkg::*; import icache_pkg::*; import tlb_mmu_pkg::*; #(
  parameter int ENTRIES    = 64,
  parameter int L0_ENTRIES = 8
) (
  input  logic        clk,
  input  logic        rst_n,
  input  logic        itlb_flush,
  input  logic        refetch,
  input  logic        mmu_req_valid,
  input  logic [XLEN_BITS-13:0] mmu_req_vtag,
  input  logic [XLEN_BITS-1:0] csr_satp,
  input  logic [1:0]  csr_privilege,
  input  logic        csr_mxr,
  input  logic        csr_sum,
  input  logic        csr_mprv,
  input  logic [1:0]  csr_mpp,
  input  logic        ptw_req_ready,
  input  logic        ptw_resp_valid,
  input  logic        ptw_resp_fault,
  input  logic [VPN_W-1:0] ptw_resp_vpn,
  input  logic [LVL_W-1:0]        ptw_resp_leaf_level,
  input  logic [PPN_W-1:0] ptw_resp_leaf_ppn,
  input  logic [PERM_W-1:0] ptw_resp_leaf_perm,
  // 1 read-only CAM peek port (FDIP head; Block B is always same-page -> zero ITLB lookup!)
  input  logic [XLEN_BITS-1:0] peek_fdip_vaddr,
  output logic                 peek_fdip_ok,
  output logic [PA_BITS-1:0]   peek_fdip_paddr,
  output logic                 ppn_valid,
  output logic                 page_fault,
  output logic [PPN_W-1:0]     ppn,
  output logic                 ptw_req_valid,
  output logic [VPN_W-1:0]     ptw_req_vpn,
  output logic [PPN_W-1:0]     ptw_req_root_ppn,
  output logic        ptw_resp_consumed,
  output logic        ptw_flush
);

  // 1-cycle boundary register on PTW response: cuts ptw_walk_resp_* input port from ITLB/ICache/dc_req_addr.
  tlb_mmu_ptw_resp_t ptw_resp_in, ptw_r_q;
  logic              ptw_r_v_q, ptw_r_v_d, ptw_take, core_ptw_consumed, core_ptw_req_ready;
  assign ptw_resp_in = '{fault: ptw_resp_fault, vpn: ptw_resp_vpn, level: ptw_resp_leaf_level,
                         ppn: ptw_resp_leaf_ppn, perm: ptw_resp_leaf_perm};
  assign ptw_take           = ptw_resp_valid && !ptw_r_v_q && !refetch && !itlb_flush && !ptw_req_valid;
  assign ptw_resp_consumed  = ptw_take;
  assign core_ptw_req_ready = ptw_req_ready && !ptw_r_v_q;
  assign ptw_r_v_d          = (refetch || itlb_flush) ? 1'b0
                            : (ptw_take ? 1'b1 : (ptw_r_v_q && !core_ptw_consumed && !ptw_req_valid));

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      ptw_r_v_q <= 1'b0;
      ptw_r_q   <= '0;
    end else begin
      ptw_r_v_q <= ptw_r_v_d;
      if (ptw_take) ptw_r_q <= ptw_resp_in;
    end
  end

  // ---------------------------------------------------------------- 8-entry PLRU L0 ITLB (0-cyc hit, 1-cyc miss -> L1)
  localparam int L0_IDXW = $clog2(L0_ENTRIES);
  logic [L0_ENTRIES-1:0]     l0_v_q;
  logic [VPN_W-1:0]          l0_vpn_q  [L0_ENTRIES];
  logic [PPN_W-1:0]          l0_ppn_q  [L0_ENTRIES];
  logic [L0_ENTRIES-2:0]     l0_plru_q;
  logic [XLEN_BITS-1:0]      l0_satp_q;
  logic [1:0]                l0_priv_q;
  logic                      l0_fault_v_q;
  logic [XLEN_BITS-13:0]     l0_fault_vtag_q;

  logic                      sv_en, ctx_match, l0_clear, translate, va_canon;
  logic [L0_ENTRIES-1:0]     l0_hit_oh;
  logic [L0_IDXW-1:0]        l0_hit_idx;
  logic [PPN_W-1:0]          l0_hit_ppn, bare_ppn;
  logic                      l0_hit, l0_fault_hit, l1_req_valid;

  always_comb begin
    sv_en        = satp_on(csr_satp) && (csr_privilege != 2'd3);
    ctx_match    = (csr_satp == l0_satp_q) && (csr_privilege == l0_priv_q);
    l0_clear     = itlb_flush || !ctx_match;
    translate    = !itlb_flush && !refetch && mmu_req_valid;
    va_canon     = va_canonical({mmu_req_vtag, 12'b0});
    bare_ppn     = (mmu_req_vtag[XLEN_BITS-13:PPN_W] != '0) ? PPN_W'(20'h7ffff) : mmu_req_vtag[PPN_W-1:0];
    for (int i = 0; i < L0_ENTRIES; i++) begin
      l0_hit_oh[i] = !l0_clear && l0_v_q[i] && (l0_vpn_q[i] == mmu_req_vtag[VPN_W-1:0]);
    end
    l0_hit       = translate && sv_en && va_canon && (|l0_hit_oh);
    l0_fault_hit = translate && sv_en && !l0_clear && l0_fault_v_q && (l0_fault_vtag_q == mmu_req_vtag);
    l1_req_valid = translate && sv_en && !l0_hit && !l0_fault_hit;
  end

  ttg_onehot_mux    #(.N(L0_ENTRIES), .W(PPN_W))   u_l0_ppn (.sel(l0_hit_oh), .data(l0_ppn_q), .out(l0_hit_ppn));
  ttg_onehot_to_idx #(.N(L0_ENTRIES), .IDXW(L0_IDXW)) u_l0_idx (.onehot(l0_hit_oh), .idx(l0_hit_idx));

  // Output path completely decoupled from 64-entry L1 tlb_mmu_core!
  always_comb begin
    if (!sv_en) begin
      ppn_valid  = translate;
      page_fault = 1'b0;
      ppn        = translate ? bare_ppn : '0;
    end else begin
      ppn_valid  = l0_hit || l0_fault_hit;
      page_fault = l0_fault_hit;
      ppn        = l0_hit ? l0_hit_ppn : '0;
    end
  end

  // FDIP read-only peek: 8-entry L0 ITLB under Sv39, bare/M-mode identity bypass.
  // Eliminates the 64-entry L1 ITLB peek CAM/mux (u_core NPEEK=0).
  logic [L0_ENTRIES-1:0] pk_l0_oh;
  logic [PPN_W-1:0]      pk_l0_ppn;
  logic                  pk_l0_hit, pk_va_canon;
  logic [PA_BITS-1:0]    pk_id_pa;
  always_comb begin
    pk_va_canon = va_canonical(peek_fdip_vaddr);
    pk_id_pa    = (peek_fdip_vaddr[XLEN_BITS-1:PA_BITS] != '0) ? PA_BITS'(32'h7fff_ffff) : peek_fdip_vaddr[PA_BITS-1:0];
    for (int i = 0; i < L0_ENTRIES; i++) begin
      pk_l0_oh[i] = !l0_clear && l0_v_q[i] && (l0_vpn_q[i] == peek_fdip_vaddr[12 +: VPN_W]);
    end
    pk_l0_hit = pk_va_canon && (|pk_l0_oh);
  end
  ttg_onehot_mux #(.N(L0_ENTRIES), .W(PPN_W)) u_pk_l0_ppn (
    .sel(pk_l0_oh), .data(l0_ppn_q), .out(pk_l0_ppn)
  );
  always_comb begin
    if (!sv_en) begin
      peek_fdip_ok    = 1'b1;
      peek_fdip_paddr = pk_id_pa;
    end else if (pk_l0_hit) begin
      peek_fdip_ok    = 1'b1;
      peek_fdip_paddr = {pk_l0_ppn, peek_fdip_vaddr[11:0]};
    end else begin
      peek_fdip_ok    = 1'b0;
      peek_fdip_paddr = '0;
    end
  end

  // ---------------------------------------------------------------- 64-entry L1 ITLB (queried only on L0 miss)
  logic                 lane_req_valid [1];
  logic [XLEN_BITS-1:0] lane_req_vaddr [1];
  logic                 lane_resp_valid [1];
  logic [1:0]           lane_resp_result [1];
  logic [PA_BITS-1:0]   lane_resp_paddr [1];

  assign lane_req_valid[0] = l1_req_valid;
  assign lane_req_vaddr[0] = {mmu_req_vtag, 12'b0};

  /* verilator lint_off UNUSEDSIGNAL */
  logic                nc_walk_v;
  logic [VPN_W-1:0]    nc_walk_vpn;
  logic [PA_ADJ_W-1:0] nc_resp_paddr_p1 [1];
  logic [PA_ADJ_W-1:0] nc_resp_paddr_m1 [1];
  logic                nc_resp_mmio [1];
  logic                nc_peek_ok    [1];
  logic [PA_BITS-1:0]  nc_peek_paddr [1];
  /* verilator lint_on UNUSEDSIGNAL */

  tlb_mmu_core #(.LANES(1), .FETCH(1'b1), .ENTRIES(ENTRIES), .NPEEK(0)) u_core (
    .req_is_store('{default: 1'b0}),
    .clk, .rst_n, .fence(itlb_flush), .cancel(refetch),
    .satp(csr_satp), .privilege(csr_privilege), .mxr(csr_mxr), .sum(csr_sum), .mprv(csr_mprv), .mpp(csr_mpp),
    .req_valid(lane_req_valid), .req_vaddr(lane_req_vaddr),
    .ptw_req_ready(core_ptw_req_ready), .ptw_resp_valid(ptw_r_v_q), .ptw_resp(ptw_r_q),
    .pf_page_set(1'b0), .pf_page_vpn('0),
    .peek_vaddr('{default: '0}), .peek_ok(nc_peek_ok), .peek_paddr(nc_peek_paddr),
    .resp_valid(lane_resp_valid), .resp_result(lane_resp_result), .resp_paddr(lane_resp_paddr),
    .resp_paddr_p1(nc_resp_paddr_p1), .resp_paddr_m1(nc_resp_paddr_m1), .resp_mmio(nc_resp_mmio),
    .ptw_req_valid, .ptw_req_vpn, .ptw_req_root_ppn, .ptw_resp_consumed(core_ptw_consumed), .ptw_flush,
    .walk_next_v(nc_walk_v), .walk_next_vpn(nc_walk_vpn)
  );

  // L0 ITLB refill & 8-entry tree PLRU update (only driven by L1 response -> FF, off the lookup path)
  function automatic logic [6:0] plru8_touch(input logic [6:0] st, input logic [2:0] s);
    logic [6:0] nx;
    nx = st;
    nx[0] = ~s[2];
    if (s[2]) nx[2] = ~s[1];
    else      nx[1] = ~s[1];
    nx[3 + {s[2], s[1]}] = ~s[0];
    return nx;
  endfunction

  function automatic logic [2:0] plru8_victim(input logic [7:0] v, input logic [6:0] st);
    logic v2, v1, v0;
    for (int i = 0; i < 8; i++) begin
      if (!v[i]) return 3'(i);
    end
    v2 = st[0];
    v1 = v2 ? st[2] : st[1];
    v0 = st[3 + {v2, v1}];
    return {v2, v1, v0};
  endfunction

  logic                  l0_install_ok, l0_install_fault;
  logic [L0_ENTRIES-1:0] l0_v_base, l0_v_d;
  logic [L0_ENTRIES-2:0] l0_plru_base, l0_plru_d;
  logic [L0_IDXW-1:0]    l0_inst_slot;
  logic                  l0_fault_v_d;
  always_comb begin
    l0_install_ok    = l1_req_valid && lane_resp_valid[0] && (lane_resp_result[0] == RES_HIT);
    l0_install_fault = l1_req_valid && lane_resp_valid[0] && (lane_resp_result[0] == RES_FAULT);
    l0_v_base        = l0_clear ? '0 : l0_v_q;
    l0_plru_base     = l0_clear ? '0 : l0_plru_q;
    l0_inst_slot     = plru8_victim(l0_v_base, l0_plru_base);
    l0_v_d           = l0_v_base;
    l0_plru_d        = l0_plru_base;
    if (l0_hit) begin
      l0_plru_d = plru8_touch(l0_plru_base, l0_hit_idx);
    end else if (l0_install_ok) begin
      l0_v_d[l0_inst_slot] = 1'b1;
      l0_plru_d            = plru8_touch(l0_plru_base, l0_inst_slot);
    end
    if (itlb_flush || refetch || !ctx_match) l0_fault_v_d = l0_install_fault;
    else if (l0_fault_hit)                   l0_fault_v_d = 1'b0;
    else if (l0_install_fault)               l0_fault_v_d = 1'b1;
    else                                     l0_fault_v_d = l0_fault_v_q;
  end

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      l0_v_q       <= '0;
      l0_plru_q    <= '0;
      l0_satp_q    <= '0;
      l0_priv_q    <= '0;
      l0_fault_v_q <= 1'b0;
    end else begin
      l0_v_q       <= l0_v_d;
      l0_plru_q    <= l0_plru_d;
      l0_satp_q    <= csr_satp;
      l0_priv_q    <= csr_privilege;
      l0_fault_v_q <= l0_fault_v_d;
    end
  end

  always_ff @(posedge clk) begin
    if (l0_install_ok) begin
      l0_vpn_q[l0_inst_slot] <= mmu_req_vtag[VPN_W-1:0];
      l0_ppn_q[l0_inst_slot] <= lane_resp_paddr[0][PA_BITS-1:12];
    end
    if (l0_install_fault) begin
      l0_fault_vtag_q <= mmu_req_vtag;
    end
  end

  // lane_resp_paddr[11:0] and the page-fault paddr are not consumed
`ifndef SYNTHESIS
  assert property (@(posedge clk) disable iff (!rst_n) !(itlb_flush && !refetch))
    else $error("icache_itlb: itlb_flush without refetch (assumption of the ITLB mode selection)");
`endif

endmodule

`default_nettype wire
