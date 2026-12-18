// Standalone cycle-accurate directed + random equivalence test for tlb_mmu_core.
// Compares RTL tlb_mmu_core against an independent sequential lane-by-lane golden reference
// (matching TlbMmu.cpp semantics) across 3 instantiations:
//   1. DTLB (LANES=5, FETCH=0, ENTRIES=64, NPEEK=0)
//   2. ITLB (LANES=1, FETCH=1, ENTRIES=64, NPEEK=0)
//   3. PEEK (LANES=1, FETCH=1, ENTRIES=64, NPEEK=2)
`default_nettype none

module tlb_mmu_ref import tlb_mmu_pkg::*; import ttg_cfg_pkg::*; #(
  parameter int LANES = 5,
  parameter bit FETCH = 1'b0,
  parameter int ENTRIES = 64,
  parameter int NPEEK = 0
) (
  input  logic clk,
  input  logic rst_n,
  input  logic fence,
  input  logic cancel,
  input  logic [XLEN_BITS-1:0] satp,
  input  logic [1:0]  privilege,
  input  logic        mxr,
  input  logic        sum,
  input  logic        mprv,
  input  logic [1:0]  mpp,
  input  logic        req_valid [LANES],
  input  logic [XLEN_BITS-1:0] req_vaddr [LANES],
  input  logic        req_is_store [LANES],
  input  logic        ptw_req_ready,
  input  logic        ptw_resp_valid,
  input  tlb_mmu_ptw_resp_t ptw_resp,
  input  logic        pf_page_set,
  input  logic [VPN_W-1:0] pf_page_vpn,
  input  logic [XLEN_BITS-1:0] peek_vaddr [(NPEEK > 0) ? NPEEK : 1],
  output logic        peek_ok    [(NPEEK > 0) ? NPEEK : 1],
  output logic [31:0] peek_paddr [(NPEEK > 0) ? NPEEK : 1],
  output logic        resp_valid [LANES],
  output logic [1:0]  resp_result [LANES],
  output logic [31:0] resp_paddr [LANES],
  output logic [28:0] resp_paddr_p1 [LANES],
  output logic [28:0] resp_paddr_m1 [LANES],
  output logic        resp_mmio [LANES],
  output logic        ptw_req_valid,
  output logic [VPN_W-1:0] ptw_req_vpn,
  output logic [21:0] ptw_req_root_ppn,
  output logic        ptw_resp_consumed,
  output logic        ptw_flush,
  output logic        walk_next_v,
  output logic [VPN_W-1:0] walk_next_vpn
);

  localparam int SLOT_W = $clog2(ENTRIES);

  logic [ENTRIES-1:0] ref_valid_q;
  tlb_mmu_entry_t     ref_entry_q [ENTRIES];
  logic [SLOT_W-1:0]  ref_repl_q;
  tlb_mmu_walk_t      ref_walk_q;
  logic               ref_pf_v_q;
  logic [VPN_W-1:0]   ref_pf_vpn_q;

  // Next-state signals
  logic               ref_refill_v;
  tlb_mmu_entry_t     ref_refill_e;
  tlb_mmu_walk_t      ref_walk_d;
  logic               ref_early_pf_drop;

  // Independent reference helpers (explicit loops, no bit tricks)
  function automatic logic ref_tag_match(input tlb_mmu_tag_t t, input logic [VPN_W-1:0] vpn,
                                         input logic [ASID_W-1:0] asid);
    logic m;
    m = t.global_page || (t.asid == asid);
    for (int k = 0; k < LEVELS; k++) begin
      if (k >= int'(t.level) && t.vpn[k*VPN_PART_W +: VPN_PART_W] != vpn[k*VPN_PART_W +: VPN_PART_W])
        m = 1'b0;
    end
    return m;
  endfunction

  function automatic logic ref_tags_overlap(input tlb_mmu_tag_t a, input tlb_mmu_tag_t b);
    logic m;
    logic [LVL_W-1:0] max_lvl;
    m = a.global_page || b.global_page || (a.asid == b.asid);
    max_lvl = (a.level > b.level) ? a.level : b.level;
    for (int k = 0; k < LEVELS; k++) begin
      if (k >= int'(max_lvl) && a.vpn[k*VPN_PART_W +: VPN_PART_W] != b.vpn[k*VPN_PART_W +: VPN_PART_W])
        m = 1'b0;
    end
    return m;
  endfunction

  always_comb begin
    tlb_mmu_walk_t  w;
    logic           rv;
    logic           rf_v;
    tlb_mmu_entry_t rf_e;
    logic           req_v;
    logic           consumed;
    logic           started_this_cyc;
    logic           translate;
    logic           req_sent_was;
    logic           early_done, early_ok, early_pf, early_c;
    tlb_mmu_entry_t early_e;

    translate = !fence && !cancel;
    req_sent_was = ref_walk_q.req_sent;
    w         = ref_walk_q;
    rv        = ptw_resp_valid;
    rf_v      = 1'b0;
    rf_e      = '0;
    req_v     = 1'b0;
    consumed  = 1'b0;
    started_this_cyc = 1'b0;

    // 1. Early walk retirement
    early_done = w.active && w.req_sent && rv && (ptw_resp.vpn == w.vpn);
    early_ok   = early_done && !ptw_resp.fault &&
                 perm_ok(ptw_resp.perm, w.access_type, w.eff_priv, w.sum, w.mxr);
    early_e.tag.global_page = ptw_resp.perm[PERM_G];
    early_e.tag.asid        = satp_asid(w.satp);
    early_e.tag.level       = ptw_resp.level;
    early_e.tag.vpn         = w.vpn;
    early_e.xlat            = mk_xlat(ptw_resp.level, ptw_resp.ppn, ptw_resp.perm);

    early_pf = !FETCH && translate && !early_ok && ref_pf_v_q && early_done && (w.vpn == ref_pf_vpn_q);
    ref_early_pf_drop = early_pf;
    early_c  = fence ? 1'b0 : (cancel ? early_done : (FETCH ? 1'b0 : (early_ok || early_pf)));

    if (early_ok && (cancel || !FETCH)) begin
      rf_v = 1'b1;
      rf_e = early_e;
    end
    if (early_c) begin
      w        = '0;
      rv       = 1'b0;
      consumed = 1'b1;
    end

    // 1b. W3a: issue pending walk purely from registered ref_walk_q
    if (translate && ref_walk_q.active && !ref_walk_q.req_sent && ptw_req_ready) begin
      req_v      = 1'b1;
      w.req_sent = 1'b1;
    end

    // 2. Sequential lane-by-lane translation (exact TlbMmu.cpp order: lane 0 .. LANES-1)
    for (int l = 0; l < LANES; l++) begin
      logic [1:0]        acc, ep;
      logic              bare, noncanon, hit_rf, hit_tbl;
      logic [VPN_W-1:0]  vpn;
      logic [ASID_W-1:0] asid;
      tlb_mmu_xlat_t     xl;
      logic [31:0]       pa;
      logic [28:0]       pa_p1, pa_m1;
      logic              va_hi_nz;

      resp_valid[l]    = req_valid[l] && translate;
      resp_result[l]   = RES_MISS;
      resp_paddr[l]    = '0;
      resp_paddr_p1[l] = '0;
      resp_paddr_m1[l] = '0;
      resp_mmio[l]     = 1'b0;

      if (req_valid[l] && translate) begin
        acc      = FETCH ? ACC_FETCH : (req_is_store[l] ? ACC_STORE : ACC_LOAD);
        ep       = effective_priv(acc, privilege, mprv, mpp);
        bare     = (ep == 2'd3) || !satp_on(satp);
        noncanon = !va_canonical(req_vaddr[l]);
        vpn      = req_vaddr[l][12 +: VPN_W];
        asid     = satp_asid(satp);
        va_hi_nz = RV64 && ((64'(req_vaddr[l]) >> 32) != 64'd0);

        if (bare) begin
          resp_result[l] = RES_HIT;
          pa    = va_hi_nz ? 32'h7fffffff : req_vaddr[l][31:0];
          pa_p1 = va_hi_nz ? 29'h10000000 : (req_vaddr[l][31:3] + 29'd1);
          pa_m1 = va_hi_nz ? 29'h0ffffffe : (req_vaddr[l][31:3] - 29'd1);
          resp_paddr[l]    = pa;
          resp_paddr_p1[l] = FETCH ? 29'd0 : pa_p1;
          resp_paddr_m1[l] = FETCH ? 29'd0 : pa_m1;
          resp_mmio[l]     = FETCH ? 1'b0 : is_mmio_paddr(pa);
        end else if (noncanon) begin
          resp_result[l] = RES_FAULT;
        end else begin
          // Check current refill first, then TLB table
          hit_rf  = rf_v && ref_tag_match(rf_e.tag, vpn, asid);
          hit_tbl = 1'b0;
          xl      = '0;
          if (hit_rf) begin
            xl = rf_e.xlat;
          end else begin
            for (int i = 0; i < ENTRIES; i++) begin
              if (ref_valid_q[i] && ref_tag_match(ref_entry_q[i].tag, vpn, asid)) begin
                hit_tbl = 1'b1;
                xl      = ref_entry_q[i].xlat;
              end
            end
          end

          if (hit_rf || hit_tbl) begin
            pa = compose_paddr(req_vaddr[l][VLOW_W-1:0], xl.level, xl.ppn);
            resp_result[l]   = perm_ok(xl.perm, acc, ep, sum, mxr) ? RES_HIT : RES_FAULT;
            resp_paddr[l]    = pa;
            resp_paddr_p1[l] = FETCH ? 29'd0 : (pa[31:3] + 29'd1);
            resp_paddr_m1[l] = FETCH ? 29'd0 : (pa[31:3] - 29'd1);
            resp_mmio[l]     = FETCH ? 1'b0 : is_mmio_paddr(pa);
          end else begin
            // Miss: interact with walk register
            if (w.active) begin
              if (!started_this_cyc && w.vpn == vpn && w.satp == satp) begin
                if (req_sent_was && rv) begin
                  consumed = 1'b1;
                  rv       = 1'b0;
                  if (ptw_resp.vpn == w.vpn) begin
                    w = '0;
                    if (ptw_resp.fault || !perm_ok(ptw_resp.perm, acc, ep, sum, mxr)) begin
                      resp_result[l] = RES_FAULT;
                    end else begin
                      rf_v                  = 1'b1;
                      rf_e.tag.global_page  = ptw_resp.perm[PERM_G];
                      rf_e.tag.asid         = asid;
                      rf_e.tag.level        = ptw_resp.level;
                      rf_e.tag.vpn          = vpn;
                      rf_e.xlat             = mk_xlat(ptw_resp.level, ptw_resp.ppn, ptw_resp.perm);
                      pa = compose_paddr(req_vaddr[l][VLOW_W-1:0], ptw_resp.level, ptw_resp.ppn);
                      resp_result[l]   = RES_HIT;
                      resp_paddr[l]    = pa;
                      resp_paddr_p1[l] = FETCH ? 29'd0 : (pa[31:3] + 29'd1);
                      resp_paddr_m1[l] = FETCH ? 29'd0 : (pa[31:3] - 29'd1);
                      resp_mmio[l]     = FETCH ? 1'b0 : is_mmio_paddr(pa);
                    end
                  end
                end
              end
            end else begin
              // W3a: Start new walk (registered with req_sent=0; PTW issued on next cycle)
              w = '{active: 1'b1, req_sent: 1'b0, vpn: vpn, access_type: acc,
                    satp: satp, eff_priv: ep, mxr: mxr, sum: sum};
              started_this_cyc = 1'b1;
            end
          end
        end
      end
    end

    ref_walk_d        = (fence || cancel) ? '0 : w;
    ref_refill_v      = rf_v;
    ref_refill_e      = rf_e;
    ptw_req_valid     = req_v;
    ptw_req_vpn       = ref_walk_q.vpn;
    ptw_req_root_ppn  = ref_walk_q.satp[21:0];
    ptw_resp_consumed = consumed;
    ptw_flush         = fence || cancel;
    walk_next_v       = ref_walk_d.active;
    walk_next_vpn     = ref_walk_d.vpn;

    // 3. Peek ports
    if (NPEEK > 0) begin
      logic [1:0]        pk_ep;
      logic              pk_pass;
      logic [ASID_W-1:0] pk_asid;
      pk_ep   = effective_priv(ACC_FETCH, privilege, mprv, mpp);
      pk_pass = (pk_ep == 2'd3) || !satp_on(satp);
      pk_asid = satp_asid(satp);
      for (int p = 0; p < NPEEK; p++) begin
        logic          pk_rf_h, pk_tb_h;
        tlb_mmu_xlat_t pk_xl;
        logic [31:0]   pk_id;
        pk_id   = (RV64 && (peek_vaddr[p][XLEN_BITS-1:32] != '0)) ? 32'h7fff_ffff : peek_vaddr[p][31:0];
        pk_rf_h = rf_v && !fence && ref_tag_match(rf_e.tag, peek_vaddr[p][12 +: VPN_W], pk_asid);
        pk_tb_h = 1'b0;
        pk_xl   = '0;
        if (pk_rf_h) begin
          pk_xl = rf_e.xlat;
        end else begin
          for (int i = 0; i < ENTRIES; i++) begin
            if (ref_valid_q[i] && ref_tag_match(ref_entry_q[i].tag, peek_vaddr[p][12 +: VPN_W], pk_asid)) begin
              pk_tb_h = 1'b1;
              pk_xl   = ref_entry_q[i].xlat;
            end
          end
        end
        if (pk_pass) begin
          peek_ok[p]    = 1'b1;
          peek_paddr[p] = pk_id;
        end else if (va_canonical(peek_vaddr[p]) && (pk_rf_h || pk_tb_h) &&
                     perm_ok(pk_xl.perm, ACC_FETCH, pk_ep, sum, mxr)) begin
          peek_ok[p]    = 1'b1;
          peek_paddr[p] = compose_paddr(peek_vaddr[p][VLOW_W-1:0], pk_xl.level, pk_xl.ppn);
        end else begin
          peek_ok[p]    = 1'b0;
          peek_paddr[p] = '0;
        end
      end
    end else begin
      peek_ok[0]    = 1'b0;
      peek_paddr[0] = '0;
    end
  end

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      ref_valid_q  <= '0;
      ref_repl_q   <= '0;
      ref_walk_q   <= '0;
      ref_pf_v_q   <= 1'b0;
      ref_pf_vpn_q <= '0;
    end else begin
      ref_walk_q <= ref_walk_d;
      if (pf_page_set) begin
        ref_pf_v_q   <= 1'b1;
        ref_pf_vpn_q <= pf_page_vpn;
      end else if (ref_early_pf_drop) begin
        ref_pf_v_q <= 1'b0;
      end
      if (fence) begin
        ref_valid_q <= '0;
        ref_repl_q  <= '0;
      end else if (ref_refill_v) begin
        for (int i = 0; i < ENTRIES; i++) begin
          if (ref_valid_q[i] && ref_tags_overlap(ref_entry_q[i].tag, ref_refill_e.tag))
            ref_valid_q[i] <= 1'b0;
        end
        ref_valid_q[ref_repl_q] <= 1'b1;
        ref_entry_q[ref_repl_q] <= ref_refill_e;
        ref_repl_q              <= ref_repl_q + SLOT_W'(1);
      end
    end
  end

endmodule


module eq_top import tlb_mmu_pkg::*; import ttg_cfg_pkg::*; #(
  parameter int NVEC = 200000
);

  logic clk = 1'b0;
  always #5 clk = ~clk;

  // Shared stimulus bus (driven per test phase)
  logic rst_n;
  logic fence, cancel;
  logic [XLEN_BITS-1:0] satp;
  logic [1:0]  privilege, mpp;
  logic        mxr, sum, mprv;
  logic        req_valid [5];
  logic [XLEN_BITS-1:0] req_vaddr [5];
  logic        req_is_store [5];
  logic        ptw_req_ready, ptw_resp_valid;
  tlb_mmu_ptw_resp_t ptw_resp;
  logic        pf_page_set;
  logic [VPN_W-1:0] pf_page_vpn;
  logic [XLEN_BITS-1:0] peek_vaddr [2];

  // ---- Instance 1: DTLB (LANES=5, FETCH=0, ENTRIES=64, NPEEK=0) ----
  logic        d_dut_rv [5], d_ref_rv [5];
  logic [1:0]  d_dut_res [5], d_ref_res [5];
  logic [31:0] d_dut_pa [5], d_ref_pa [5];
  logic [28:0] d_dut_p1 [5], d_ref_p1 [5], d_dut_m1 [5], d_ref_m1 [5];
  logic        d_dut_mmio [5], d_ref_mmio [5];
  logic        d_dut_pqv, d_ref_pqv, d_dut_pc, d_ref_pc, d_dut_pf, d_ref_pf, d_dut_wnv, d_ref_wnv;
  logic [VPN_W-1:0] d_dut_pqvpn, d_ref_pqvpn, d_dut_wnvpn, d_ref_wnvpn;
  logic [21:0] d_dut_pqppn, d_ref_pqppn;
  logic        d_dut_pko [1], d_ref_pko [1];
  logic [31:0] d_dut_pkp [1], d_ref_pkp [1];

  tlb_mmu_core #(.LANES(5), .FETCH(1'b0), .ENTRIES(64), .NPEEK(0)) u_dtlb_dut (
    .clk, .rst_n, .fence, .cancel, .satp, .privilege, .mxr, .sum, .mprv, .mpp,
    .req_valid, .req_vaddr, .req_is_store,
    .ptw_req_ready, .ptw_resp_valid, .ptw_resp,
    .pf_page_set, .pf_page_vpn,
    .peek_vaddr('{default: '0}), .peek_ok(d_dut_pko), .peek_paddr(d_dut_pkp),
    .resp_valid(d_dut_rv), .resp_result(d_dut_res), .resp_paddr(d_dut_pa),
    .resp_paddr_p1(d_dut_p1), .resp_paddr_m1(d_dut_m1), .resp_mmio(d_dut_mmio),
    .ptw_req_valid(d_dut_pqv), .ptw_req_vpn(d_dut_pqvpn), .ptw_req_root_ppn(d_dut_pqppn),
    .ptw_resp_consumed(d_dut_pc), .ptw_flush(d_dut_pf),
    .walk_next_v(d_dut_wnv), .walk_next_vpn(d_dut_wnvpn)
  );
  tlb_mmu_ref #(.LANES(5), .FETCH(1'b0), .ENTRIES(64), .NPEEK(0)) u_dtlb_ref (
    .clk, .rst_n, .fence, .cancel, .satp, .privilege, .mxr, .sum, .mprv, .mpp,
    .req_valid, .req_vaddr, .req_is_store,
    .ptw_req_ready, .ptw_resp_valid, .ptw_resp,
    .pf_page_set, .pf_page_vpn,
    .peek_vaddr('{default: '0}), .peek_ok(d_ref_pko), .peek_paddr(d_ref_pkp),
    .resp_valid(d_ref_rv), .resp_result(d_ref_res), .resp_paddr(d_ref_pa),
    .resp_paddr_p1(d_ref_p1), .resp_paddr_m1(d_ref_m1), .resp_mmio(d_ref_mmio),
    .ptw_req_valid(d_ref_pqv), .ptw_req_vpn(d_ref_pqvpn), .ptw_req_root_ppn(d_ref_pqppn),
    .ptw_resp_consumed(d_ref_pc), .ptw_flush(d_ref_pf),
    .walk_next_v(d_ref_wnv), .walk_next_vpn(d_ref_wnvpn)
  );

  // ---- Instance 2: ITLB (LANES=1, FETCH=1, ENTRIES=64, NPEEK=2) ----
  logic        i_req_v [1], i_req_st [1];
  logic [XLEN_BITS-1:0] i_req_va [1];
  assign i_req_v[0]  = req_valid[0];
  assign i_req_va[0] = req_vaddr[0];
  assign i_req_st[0] = 1'b0;

  logic        i_dut_rv [1], i_ref_rv [1];
  logic [1:0]  i_dut_res [1], i_ref_res [1];
  logic [31:0] i_dut_pa [1], i_ref_pa [1];
  logic [28:0] i_dut_p1 [1], i_ref_p1 [1], i_dut_m1 [1], i_ref_m1 [1];
  logic        i_dut_mmio [1], i_ref_mmio [1];
  logic        i_dut_pqv, i_ref_pqv, i_dut_pc, i_ref_pc, i_dut_pf, i_ref_pf, i_dut_wnv, i_ref_wnv;
  logic [VPN_W-1:0] i_dut_pqvpn, i_ref_pqvpn, i_dut_wnvpn, i_ref_wnvpn;
  logic [21:0] i_dut_pqppn, i_ref_pqppn;
  logic        i_dut_pko [2], i_ref_pko [2];
  logic [31:0] i_dut_pkp [2], i_ref_pkp [2];

  tlb_mmu_core #(.LANES(1), .FETCH(1'b1), .ENTRIES(64), .NPEEK(2)) u_itlb_dut (
    .clk, .rst_n, .fence, .cancel, .satp, .privilege, .mxr, .sum, .mprv, .mpp,
    .req_valid(i_req_v), .req_vaddr(i_req_va), .req_is_store(i_req_st),
    .ptw_req_ready, .ptw_resp_valid, .ptw_resp,
    .pf_page_set(1'b0), .pf_page_vpn('0),
    .peek_vaddr, .peek_ok(i_dut_pko), .peek_paddr(i_dut_pkp),
    .resp_valid(i_dut_rv), .resp_result(i_dut_res), .resp_paddr(i_dut_pa),
    .resp_paddr_p1(i_dut_p1), .resp_paddr_m1(i_dut_m1), .resp_mmio(i_dut_mmio),
    .ptw_req_valid(i_dut_pqv), .ptw_req_vpn(i_dut_pqvpn), .ptw_req_root_ppn(i_dut_pqppn),
    .ptw_resp_consumed(i_dut_pc), .ptw_flush(i_dut_pf),
    .walk_next_v(i_dut_wnv), .walk_next_vpn(i_dut_wnvpn)
  );
  tlb_mmu_ref #(.LANES(1), .FETCH(1'b1), .ENTRIES(64), .NPEEK(2)) u_itlb_ref (
    .clk, .rst_n, .fence, .cancel, .satp, .privilege, .mxr, .sum, .mprv, .mpp,
    .req_valid(i_req_v), .req_vaddr(i_req_va), .req_is_store(i_req_st),
    .ptw_req_ready, .ptw_resp_valid, .ptw_resp,
    .pf_page_set(1'b0), .pf_page_vpn('0),
    .peek_vaddr, .peek_ok(i_ref_pko), .peek_paddr(i_ref_pkp),
    .resp_valid(i_ref_rv), .resp_result(i_ref_res), .resp_paddr(i_ref_pa),
    .resp_paddr_p1(i_ref_p1), .resp_paddr_m1(i_ref_m1), .resp_mmio(i_ref_mmio),
    .ptw_req_valid(i_ref_pqv), .ptw_req_vpn(i_ref_pqvpn), .ptw_req_root_ppn(i_ref_pqppn),
    .ptw_resp_consumed(i_ref_pc), .ptw_flush(i_ref_pf),
    .walk_next_v(i_ref_wnv), .walk_next_vpn(i_ref_wnvpn)
  );

  // Coverage counters
  int errs = 0;
  int cyc = 0;
  int cov_early_refill = 0, cov_a_ok = 0, cov_a_fault = 0, cov_a_ok_and_b = 0;
  int cov_superpage_2m = 0, cov_superpage_1g = 0, cov_global = 0;
  int cov_fence = 0, cov_cancel_refill = 0, cov_pf_drop = 0, cov_wrap = 0;

  task automatic check_outputs(input string tag);
    #1;
    // Check DTLB
    for (int l = 0; l < 5; l++) begin
      if (d_dut_rv[l] !== d_ref_rv[l] || d_dut_res[l] !== d_ref_res[l]) begin
        $display("FAIL [%s] cyc=%0d DTLB lane=%0d rv=%b/%b res=%0d/%0d",
                 tag, cyc, l, d_dut_rv[l], d_ref_rv[l], d_dut_res[l], d_ref_res[l]);
        errs++;
      end
      if (d_ref_rv[l] && d_ref_res[l] == RES_HIT) begin
        if (d_dut_pa[l] !== d_ref_pa[l] || d_dut_p1[l] !== d_ref_p1[l] ||
            d_dut_m1[l] !== d_ref_m1[l] || d_dut_mmio[l] !== d_ref_mmio[l]) begin
          $display("FAIL [%s] cyc=%0d DTLB lane=%0d pa=%h/%h p1=%h/%h m1=%h/%h mmio=%b/%b",
                   tag, cyc, l, d_dut_pa[l], d_ref_pa[l], d_dut_p1[l], d_ref_p1[l],
                   d_dut_m1[l], d_ref_m1[l], d_dut_mmio[l], d_ref_mmio[l]);
          errs++;
        end
      end
    end
    if (d_dut_pqv !== d_ref_pqv || d_dut_pc !== d_ref_pc || d_dut_pf !== d_ref_pf ||
        d_dut_wnv !== d_ref_wnv || (d_ref_wnv && d_dut_wnvpn !== d_ref_wnvpn)) begin
      $display("FAIL [%s] cyc=%0d DTLB ptw/walk pqv=%b/%b pc=%b/%b pf=%b/%b wnv=%b/%b wnvpn=%h/%h",
               tag, cyc, d_dut_pqv, d_ref_pqv, d_dut_pc, d_ref_pc, d_dut_pf, d_ref_pf,
               d_dut_wnv, d_ref_wnv, d_dut_wnvpn, d_ref_wnvpn);
      $display("  DBG fence=%b cancel=%b satp=%h priv=%0d mprv=%b mpp=%0d ptw_rdy=%b ptw_rv=%b ptw_vpn=%h fault=%b perm=%b",
               fence, cancel, satp, privilege, mprv, mpp, ptw_req_ready, ptw_resp_valid, ptw_resp.vpn, ptw_resp.fault, ptw_resp.perm);
      $display("  DBG dut_walk_q: act=%b sent=%b vpn=%h satp=%h acc=%0d ep=%0d",
               u_dtlb_dut.walk_q.active, u_dtlb_dut.walk_q.req_sent, u_dtlb_dut.walk_q.vpn, u_dtlb_dut.walk_q.satp, u_dtlb_dut.walk_q.access_type, u_dtlb_dut.walk_q.eff_priv);
      $display("  DBG ref_walk_q: act=%b sent=%b vpn=%h satp=%h acc=%0d ep=%0d",
               u_dtlb_ref.ref_walk_q.active, u_dtlb_ref.ref_walk_q.req_sent, u_dtlb_ref.ref_walk_q.vpn, u_dtlb_ref.ref_walk_q.satp, u_dtlb_ref.ref_walk_q.access_type, u_dtlb_ref.ref_walk_q.eff_priv);
      $display("  DBG dut early_done=%b early_ok=%b early_c=%b a_any=%b a_c=%b a_ret=%b a_ok=%b b_any=%b",
               u_dtlb_dut.early_done, u_dtlb_dut.early_refill_ok, u_dtlb_dut.early_consume,
               u_dtlb_dut.a_any, u_dtlb_dut.a_consume, u_dtlb_dut.a_retire, u_dtlb_dut.a_ok, u_dtlb_dut.b_any);
      for (int l = 0; l < 5; l++) begin
        $display("  DBG lane[%0d] rv=%b st=%b va=%h live=%b miss0=%b miss1=%b wvm=%b",
                 l, req_valid[l], req_is_store[l], req_vaddr[l], u_dtlb_dut.lane_live[l],
                 u_dtlb_dut.miss0[l], u_dtlb_dut.miss1[l], u_dtlb_dut.walk_vpn_match[l]);
      end
      errs++;
    end
    if (d_ref_pqv && (d_dut_pqvpn !== d_ref_pqvpn || d_dut_pqppn !== d_ref_pqppn)) begin
      $display("FAIL [%s] cyc=%0d DTLB ptw_req vpn=%h/%h ppn=%h/%h",
               tag, cyc, d_dut_pqvpn, d_ref_pqvpn, d_dut_pqppn, d_ref_pqppn);
      errs++;
    end
    // Check ITLB + PEEK
    if (i_dut_rv[0] !== i_ref_rv[0] || i_dut_res[0] !== i_ref_res[0]) begin
      $display("FAIL [%s] cyc=%0d ITLB rv=%b/%b res=%0d/%0d",
               tag, cyc, i_dut_rv[0], i_ref_rv[0], i_dut_res[0], i_ref_res[0]);
      errs++;
    end
    if (i_ref_rv[0] && i_ref_res[0] == RES_HIT && i_dut_pa[0] !== i_ref_pa[0]) begin
      $display("FAIL [%s] cyc=%0d ITLB pa=%h/%h", tag, cyc, i_dut_pa[0], i_ref_pa[0]);
      errs++;
    end
    if (i_dut_pqv !== i_ref_pqv || i_dut_pc !== i_ref_pc || i_dut_pf !== i_ref_pf ||
        i_dut_wnv !== i_ref_wnv || (i_ref_wnv && i_dut_wnvpn !== i_ref_wnvpn)) begin
      $display("FAIL [%s] cyc=%0d ITLB ptw/walk pqv=%b/%b pc=%b/%b pf=%b/%b wnv=%b/%b",
               tag, cyc, i_dut_pqv, i_ref_pqv, i_dut_pc, i_ref_pc, i_dut_pf, i_ref_pf, i_dut_wnv, i_ref_wnv);
      errs++;
    end
    if (i_ref_pqv && (i_dut_pqvpn !== i_ref_pqvpn || i_dut_pqppn !== i_ref_pqppn)) begin
      $display("FAIL [%s] cyc=%0d ITLB ptw_req vpn=%h/%h ppn=%h/%h",
               tag, cyc, i_dut_pqvpn, i_ref_pqvpn, i_dut_pqppn, i_ref_pqppn);
      errs++;
    end
    for (int p = 0; p < 2; p++) begin
      if (i_dut_pko[p] !== i_ref_pko[p] || (i_ref_pko[p] && i_dut_pkp[p] !== i_ref_pkp[p])) begin
        $display("FAIL [%s] cyc=%0d PEEK[%0d] ok=%b/%b pa=%h/%h",
                 tag, cyc, p, i_dut_pko[p], i_ref_pko[p], i_dut_pkp[p], i_ref_pkp[p]);
        errs++;
      end
    end
    if (errs >= 10) begin
      $display("ABORT: too many errors (%0d)", errs);
      $fatal(1);
    end
  endtask

  task automatic clear_inputs();
    fence          = 1'b0;
    cancel         = 1'b0;
    satp           = {4'd8, 16'h0001, 44'h00000_008000};
    privilege      = 2'd1; // S-mode
    mxr            = 1'b0;
    sum            = 1'b0;
    mprv           = 1'b0;
    mpp            = 2'd0;
    ptw_req_ready  = 1'b1;
    ptw_resp_valid = 1'b0;
    ptw_resp       = '0;
    pf_page_set    = 1'b0;
    pf_page_vpn    = '0;
    for (int l = 0; l < 5; l++) begin
      req_valid[l]    = 1'b0;
      req_vaddr[l]    = '0;
      req_is_store[l] = 1'b0;
    end
    peek_vaddr[0] = '0;
    peek_vaddr[1] = '0;
  endtask

  task automatic step(input string tag);
    check_outputs(tag);
    @(posedge clk);
    #1;
    cyc++;
  endtask

  function automatic logic [63:0] mk_va(input logic [26:0] vpn, input logic [11:0] off);
    return {{25{vpn[26]}}, vpn, off};
  endfunction

  // Simple deterministic PRNG (xorshift64*)
  logic [63:0] rng = 64'h9e3779b97f4a7c15;
  function automatic logic [63:0] next_rng();
    logic [63:0] x;
    x = rng;
    x = x ^ (x >> 12);
    x = x ^ (x << 25);
    x = x ^ (x >> 27);
    rng = x;
    return x * 64'h2545F4914F6CDD1D;
  endfunction

  initial begin
    clear_inputs();
    rst_n = 1'b0;
    repeat (3) begin
      @(posedge clk);
      #1;
    end
    rst_n = 1'b1;

    // =========================================================================
    // Directed Test 1: Store initiates walk on RO page -> next cycle pure-FF issue ->
    //                  then lane 1 LOAD retires walk (a_ok=1), lane 2 hits view 1,
    //                  lane 3 misses and starts walk_b in the SAME cycle!
    // =========================================================================
    clear_inputs();
    req_valid[0]    = 1'b1;
    req_is_store[0] = 1'b1;
    req_vaddr[0]    = mk_va(27'h001_0010, 12'hff8); // boundary +1 carry
    step("dir1_start_store_walk");
    clear_inputs();
    step("dir1_issue_store_walk");

    // Next cycle: PTW responds with R=1, W=0, A=1, D=0 (fails STORE, passes LOAD!)
    clear_inputs();
    ptw_resp_valid = 1'b1;
    ptw_resp       = '{fault: 1'b0, vpn: 27'h001_0010, level: 2'd0, ppn: 20'h80010, perm: 8'b0100_0011};
    // lane 0: different page (should NOT be A)
    req_valid[0] = 1'b1; req_is_store[0] = 1'b0; req_vaddr[0] = mk_va(27'h001_0020, 12'h000);
    // lane 1: same page as walk, LOAD -> A retires with a_ok=1!
    req_valid[1] = 1'b1; req_is_store[1] = 1'b0; req_vaddr[1] = mk_va(27'h001_0010, 12'hff8);
    // lane 2: same page as walk, LOAD -> sees refill1 (view 1) HIT!
    req_valid[2] = 1'b1; req_is_store[2] = 1'b0; req_vaddr[2] = mk_va(27'h001_0010, 12'h000);
    // lane 3: new missing page -> starts walk_b in same cycle!
    req_valid[3] = 1'b1; req_is_store[3] = 1'b0; req_vaddr[3] = mk_va(27'h001_0030, 12'h008);
    cov_a_ok++; cov_a_ok_and_b++;
    step("dir1_a_ok_view1_walkb");
    clear_inputs();
    step("dir1_issue_walkb");

    // =========================================================================
    // Directed Test 2: Superpage 4K -> 2M -> 1G -> 4K dedup & global ASID overlap
    // =========================================================================
    // Refill 2M superpage covering 27'h001_0010 (which is already in table as 4K!)
    clear_inputs();
    ptw_resp_valid = 1'b1;
    ptw_resp       = '{fault: 1'b0, vpn: 27'h001_0030, level: 2'd1, ppn: 20'h80200, perm: 8'b1100_0111};
    cov_superpage_2m++;
    step("dir2_refill_2m_dedup_4k");

    // Lookup old 4K page -> must hit the NEW 2M entry (unique one-hot!)
    clear_inputs();
    req_valid[0] = 1'b1; req_vaddr[0] = mk_va(27'h001_0010, 12'hff8); // 2M boundary check
    req_valid[1] = 1'b1; req_vaddr[1] = mk_va(27'h001_01ff, 12'hff8); // 2M top carry
    req_valid[2] = 1'b1; req_vaddr[2] = mk_va(27'h001_0000, 12'h000); // 2M bottom borrow
    step("dir2_lookup_2m_boundaries");

    // Switch ASID=2, miss on different VPN in same 1G region, refill 1G GLOBAL page -> must dedup ASID=1 2M!
    clear_inputs();
    satp = {4'd8, 16'h0002, 44'h00000_008000};
    req_valid[0] = 1'b1; req_vaddr[0] = mk_va(27'h001_0200, 12'h000);
    step("dir2_start_1g_global");
    clear_inputs();
    satp = {4'd8, 16'h0002, 44'h00000_008000};
    step("dir2_issue_1g_global");

    clear_inputs();
    satp = {4'd8, 16'h0002, 44'h00000_008000};
    ptw_resp_valid = 1'b1;
    ptw_resp       = '{fault: 1'b0, vpn: 27'h001_0200, level: 2'd2, ppn: 20'h40000, perm: 8'b1110_1111}; // G=1
    cov_superpage_1g++; cov_global++;
    step("dir2_refill_1g_global_dedup");

    // Switch back to ASID=1 -> must hit 1G global page (old ASID=1 2M was deduped!)
    // Also tests 1G superpage MMIO boundary: ppn=0x40000 -> vaddr[29:28]=00 cacheable, 01/10/11 MMIO!
    clear_inputs();
    satp = {4'd8, 16'h0001, 44'h00000_008000};
    req_valid[0] = 1'b1; req_vaddr[0] = mk_va(27'h001_0010, 12'h000); // vaddr[29:28]=00 -> cacheable
    req_valid[1] = 1'b1; req_vaddr[1] = mk_va(27'h003_ffff, 12'hff8); // vaddr[29:28]=11 -> MMIO!
    req_valid[2] = 1'b1; req_vaddr[2] = mk_va(27'h000_0000, 12'h000); // 1G bottom borrow
    req_valid[3] = 1'b1; req_vaddr[3] = mk_va(27'h001_0000, 12'h000); // vaddr[29:28]=01 -> MMIO!
    step("dir2_lookup_1g_global_asid1");

    // =========================================================================
    // Directed Test 3: Same-cycle fence / cancel / satp-switch / pf_page_drop races
    // =========================================================================
    // Start a walk, then cancel on same cycle as usable PTW response (must STILL refill!)
    clear_inputs();
    req_valid[0] = 1'b1; req_vaddr[0] = mk_va(27'h010_0005, 12'h000);
    step("dir3_start_for_cancel");
    clear_inputs();
    step("dir3_issue_for_cancel");

    clear_inputs();
    cancel         = 1'b1;
    ptw_resp_valid = 1'b1;
    ptw_resp       = '{fault: 1'b0, vpn: 27'h010_0005, level: 2'd0, ppn: 20'h80555, perm: 8'b1100_0111};
    cov_cancel_refill++;
    step("dir3_cancel_with_valid_refill");

    // Verify it WAS refilled into table
    clear_inputs();
    req_valid[0] = 1'b1; req_vaddr[0] = mk_va(27'h010_0005, 12'h123);
    step("dir3_verify_cancel_refill");

    // Start walk with pf_page_set, respond with fault -> early_pf_drop!
    clear_inputs();
    req_valid[0] = 1'b1; req_vaddr[0] = mk_va(27'h010_0099, 12'h000);
    pf_page_set  = 1'b1; pf_page_vpn  = 27'h010_0099;
    step("dir3_start_pf_walk");
    clear_inputs();
    step("dir3_issue_pf_walk");

    clear_inputs();
    ptw_resp_valid = 1'b1;
    ptw_resp       = '{fault: 1'b1, vpn: 27'h010_0099, level: 2'd0, ppn: 20'h0, perm: 8'h0};
    cov_pf_drop++;
    step("dir3_pf_drop");

    // Start walk, then fence on same cycle as usable PTW response (must DROP refill & clear table!)
    clear_inputs();
    req_valid[0] = 1'b1; req_vaddr[0] = mk_va(27'h010_00aa, 12'h000);
    step("dir3_start_for_fence");
    clear_inputs();
    step("dir3_issue_for_fence");

    clear_inputs();
    fence          = 1'b1;
    ptw_resp_valid = 1'b1;
    ptw_resp       = '{fault: 1'b0, vpn: 27'h010_00aa, level: 2'd0, ppn: 20'h80aaa, perm: 8'b1100_0111};
    cov_fence++;
    step("dir3_fence_drops_refill");

    // =========================================================================
    // Directed Test 4: Full 64-entry fill + wraparound (repl_q 0 -> 63 -> 0)
    // =========================================================================
    for (int k = 0; k < 72; k++) begin
      clear_inputs();
      req_valid[0] = 1'b1;
      req_vaddr[0] = mk_va(27'h020_0000 + 27'(k), 12'h000);
      step("dir4_wrap_req");
      clear_inputs();
      step("dir4_wrap_issue");

      clear_inputs();
      ptw_resp_valid = 1'b1;
      ptw_resp = '{fault: 1'b0, vpn: 27'h020_0000 + 27'(k), level: 2'd0, ppn: 20'h90000 + 20'(k), perm: 8'b1100_0111};
      cov_early_refill++;
      if (k >= 64) cov_wrap++;
      step("dir4_wrap_refill");
    end

    // =========================================================================
    // Randomized Stress Test: NVEC cycles with realistic PTW + edge-case bias
    // =========================================================================
    begin
      logic             ptw_busy_d = 1'b0;
      int               ptw_lat_d  = 0;
      tlb_mmu_ptw_resp_t ptw_pend_d = '0;

      for (int v = 0; v < NVEC; v++) begin
        logic [63:0] r0, r1, r2;
        r0 = next_rng();
        r1 = next_rng();
        r2 = next_rng();

        clear_inputs();
        // Control signals
        fence     = (r0[7:0] < 8'd4);                  // ~1.5% fence
        cancel    = (r0[15:8] < 8'd10);                // ~4% cancel
        // Keep satp stable most cycles, occasionally switch ASID or bare mode
        if (r0[23:16] < 8'd12)
          satp = {4'd0, 16'h0, 44'h0};                 // bare mode
        else
          satp = {4'd8, 14'h0, r0[25:24], 44'h00000_008000 + {42'd0, r0[27:26]}};
        privilege = (r0[31:28] == 4'd0) ? 2'd3 : (r0[28] ? 2'd1 : 2'd0);
        mxr       = r0[32];
        sum       = r0[33];
        mprv      = (r0[37:34] == 4'd0);
        mpp       = r0[39:38];
        ptw_req_ready = (r0[43:40] != 4'd0);           // 93.75% ready

        // Generate 5 lane requests from a small hot pool to trigger heavy aliasing / superpage / A+B races
        for (int l = 0; l < 5; l++) begin
          logic [63:0] rl;
          logic [26:0] vpn_l;
          logic [11:0] off_l;
          rl = next_rng();
          req_valid[l]    = (rl[3:0] < 4'd11);         // ~69% valid
          req_is_store[l] = rl[4];
          // Biased VPN pool: 2 top-level 1G regions x 4 2M regions x 16 4K pages (128 hot pages)
          vpn_l = {8'd0, rl[5], 7'd0, rl[7:6], 5'd0, rl[11:8]};
          if (rl[15:12] == 4'd0 && d_ref_wnv) vpn_l = d_ref_wnvpn; // target active walk VPN!
          case (rl[18:16])
            3'd0: off_l = 12'h000;                     // page start (borrow)
            3'd1: off_l = 12'hff8;                     // page end (carry)
            default: off_l = rl[30:19];
          endcase
          if (rl[23:20] == 4'd0)
            req_vaddr[l] = {16'h1234, rl[47:0]};       // non-canonical or >32b bare
          else
            req_vaddr[l] = mk_va(vpn_l, off_l);
        end

        // Peek addresses
        peek_vaddr[0] = req_vaddr[0];
        peek_vaddr[1] = (r1[3:0] == 4'd0) ? {16'h5555, r1[47:0]} : mk_va({8'd0, r1[5], 7'd0, r1[7:6], 5'd0, r1[11:8]}, r1[23:12]);

        // Prefetch page drop stimulus
        if (r1[31:24] < 8'd6) begin
          pf_page_set = 1'b1;
          pf_page_vpn = d_ref_wnv ? d_ref_wnvpn : req_vaddr[0][12 +: VPN_W];
        end

        // Drive PTW response (either from simulated PTW model or random response for active walk)
        if (ptw_busy_d && ptw_lat_d == 0) begin
          ptw_resp_valid = 1'b1;
          ptw_resp       = ptw_pend_d;
        end else if (r2[7:0] < 8'd8) begin
          // Occasional stale/unsolicited PTW response with mismatched VPN
          ptw_resp_valid = 1'b1;
          ptw_resp       = '{fault: r2[8], vpn: {8'd0, r2[9], 7'd0, r2[11:10], 5'd0, r2[15:12]},
                             level: (r2[17:16] == 2'd3) ? 2'd0 : r2[17:16], ppn: r2[37:18], perm: r2[45:38]};
        end

        check_outputs("rand");

        // Update simple PTW model from reference handshake (identical to DUT handshake)
        if (d_ref_pf) begin
          ptw_busy_d = 1'b0;
        end else begin
          if (d_ref_pc) ptw_busy_d = 1'b0;
          if (ptw_busy_d && ptw_lat_d > 0) ptw_lat_d--;
          if (d_ref_pqv) begin
            logic [63:0] rp;
            logic [1:0]  lvl;
            rp = next_rng();
            ptw_busy_d = 1'b1;
            ptw_lat_d  = int'(rp[1:0]);                // 0..3 cycles (0 = 1-cycle L2TLB hit!)
            lvl        = (rp[5:4] == 2'd0) ? 2'd1 : ((rp[7:4] == 4'd1) ? 2'd2 : 2'd0);
            ptw_pend_d = '{
              fault: (rp[11:8] == 4'd0),
              vpn:   d_ref_pqvpn,
              level: lvl,
              ppn:   rp[31:12],
              perm:  {rp[39], (rp[38:36] != 3'd0), (rp[35:33] == 3'd0), rp[32], rp[43:40]}
            };
          end
        end

        @(posedge clk);
        #1;
        cyc++;
      end
    end

    if (errs != 0) begin
      $display("FAIL tlb_mmu_eq: %0d errors in %0d cycles", errs, cyc);
      $fatal(1);
    end
    $display("PASS tlb_mmu_eq: %0d cycles checked (DTLB 5-lane + ITLB 1-lane + 2-peek), 0 errors", cyc);
    $display("  directed cov: early_refill=%0d a_ok=%0d a_ok_and_b=%0d 2M=%0d 1G=%0d global=%0d fence=%0d cancel_rf=%0d pf_drop=%0d wrap=%0d",
             cov_early_refill, cov_a_ok, cov_a_ok_and_b, cov_superpage_2m, cov_superpage_1g,
             cov_global, cov_fence, cov_cancel_refill, cov_pf_drop, cov_wrap);
    $finish;
  end

endmodule
`default_nettype wire
