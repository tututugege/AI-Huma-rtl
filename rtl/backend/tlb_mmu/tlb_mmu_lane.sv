// Ref: back-end/Lsu/TlbMmu.cpp  TlbMmu::core_comb (one port of top_comb)
`default_nettype none

// One translation port, evaluated in parallel with the others. The port-to-port dependence of the reference (each
// port sees the walk / refill / PTW response left by the lower-numbered ports) is resolved in tlb_mmu_core by two
// find-first picks; this module computes table and refill translations in parallel and selects at the output:
//   bare mode            -> HIT, paddr = vaddr
//   refill / table hit   -> permission check -> HIT or FAULT
//   miss                 -> MISS, or HIT/FAULT if this port retires the in-flight walk
module tlb_mmu_lane import tlb_mmu_pkg::*; import ttg_cfg_pkg::*; #(
  parameter bit HAS_ADJ = 1'b1   // compute paddr +/- 1 (DTLB=1; ITLB=0 outputs 0)
) (
  input  logic                valid,
  input  logic [1:0]          access_type,   // ACC_LOAD / ACC_STORE (a shared AGU port serves both) / ACC_FETCH
  input  logic [XLEN_BITS-1:0] vaddr,
  // shared translation context (pre-decoded once in tlb_mmu_core)
  input  logic [1:0]          eff_priv,
  input  logic                bare,
  input  logic                mxr,
  input  logic                sum,
  // table lookup of this port
  input  logic                table_hit,
  input  tlb_mmu_xlat_t       table_xlat,
  // single refill payload (early_refill === refill1 whenever a_ok is asserted)
  input  logic                refill0_valid,
  input  logic                refill_asid_ok, // precomputed global || (refill.asid == cur_asid) from pure-FF walks_q
  /* verilator lint_off UNUSEDSIGNAL */
  input  tlb_mmu_entry_t      refill,
  /* verilator lint_on UNUSEDSIGNAL */
  // in-flight walk VPN (direct from walk_q.vpn) and PTW fault flag
  input  logic [VPN_W-1:0]    walk_vpn,
  input  logic                ptw_resp_fault,
  // ---- port-local facts (to the core) ----
  output logic                live,          // valid && !bare && canonical
  output logic                walk_vpn_match,// req vpn == walk_q.vpn
  output logic                miss0,         // needs the walk, seeing refill view 0
  output logic                miss1,         // needs the walk, seeing refill view 1
  output logic                resp_perm_ok,  // the PTW response passes this port's permission check
  // ---- picks (from the core) ----
  input  logic                use_refill1,   // a lower port retired the walk with a refill: see view 1
  input  logic                retire,        // this port consumes the response of its walk
  output logic [1:0]          result,
  output logic [PA_BITS-1:0]  paddr,
  output logic [PA_ADJ_W-1:0] paddr_p1,
  output logic [PA_ADJ_W-1:0] paddr_m1,
  output logic                mmio
);

  logic               noncanon, rf_tag_match, rm0, rf_hit, use_rf_xlat;
  logic               tbl_perm_ok, va_hi_nz;
  logic [VPN_W-1:0]   vpn;
  logic [PA_BITS-1:0] bare_pa, pa_tbl, pa_rf;

  always_comb begin
    vpn            = vaddr[12 +: VPN_W];
    noncanon       = !va_canonical(vaddr);
    live           = valid && !bare && !noncanon;
    rf_tag_match   = refill_asid_ok && vpn_match(refill.tag.level, refill.tag.vpn, vpn);
    rm0            = refill0_valid && rf_tag_match;
    miss0          = live && !rm0 && !table_hit;
    miss1          = live && !rf_tag_match && !table_hit;
    walk_vpn_match = (walk_vpn == vpn);
    resp_perm_ok   = perm_ok(refill.xlat.perm, access_type, eff_priv, sum, mxr);
    tbl_perm_ok    = perm_ok(table_xlat.perm, access_type, eff_priv, sum, mxr);
    va_hi_nz       = RV64 && ((64'(vaddr) >> PA_BITS) != 64'd0);

    // Note: pa / pa_p1 / pa_m1 are decoupled from valid / perm_ok (downstream qualifies with resp_valid && RES_HIT).
    bare_pa        = va_hi_nz ? PA_BITS'(32'h7fffffff) : vaddr[PA_BITS-1:0];
    pa_tbl         = bare ? bare_pa : compose_paddr(vaddr[VLOW_W-1:0], table_xlat.level, table_xlat.ppn);
    pa_rf          = bare ? bare_pa : compose_paddr(vaddr[VLOW_W-1:0], refill.xlat.level, refill.xlat.ppn);
    rf_hit         = rf_tag_match && (use_refill1 || refill0_valid);
    use_rf_xlat    = retire || rf_hit;
    paddr          = use_rf_xlat ? pa_rf : pa_tbl;

    if (!valid)          result = RES_MISS;
    else if (bare)       result = RES_HIT;
    else if (noncanon)   result = RES_FAULT;
    else if (retire)     result = (ptw_resp_fault || !resp_perm_ok) ? RES_FAULT : RES_HIT;
    else if (rf_hit)     result = resp_perm_ok ? RES_HIT : RES_FAULT;
    else if (table_hit)  result = tbl_perm_ok ? RES_HIT : RES_FAULT;
    else                 result = RES_MISS;
  end

  if (HAS_ADJ) begin : g_adj
    logic [PA_ADJ_W-1:0] va_p1, va_m1;
    logic                va_c0, va_b0, va_c1, va_b1, va_c2, va_b2;
    logic [PA_ADJ_W-1:0] pa_tbl_p1, pa_tbl_m1, pa_rf_p1, pa_rf_m1;
    logic                bare_mmio, va_1g_hi, mmio_tbl, mmio_rf;
    always_comb begin
      // Computed in parallel with TLB CAM so paddr +/- 1 and mmio need only a final 2:1 mux after lookup
      va_p1 = vaddr[PA_BITS-1:3] + PA_ADJ_W'(1);
      va_m1 = vaddr[PA_BITS-1:3] - PA_ADJ_W'(1);
      va_c0 = &vaddr[11:3];
      va_b0 = (vaddr[11:3] == 9'd0);
      va_c1 = &vaddr[20:3];
      va_b1 = (vaddr[20:3] == 18'd0);
      va_c2 = &vaddr[29:3];
      va_b2 = (vaddr[29:3] == 27'd0);
      bare_mmio = is_mmio_paddr(bare_pa);
      va_1g_hi  = |vaddr[29:28];
      if (bare) begin
        pa_tbl_p1 = va_hi_nz ? PA_ADJ_W'(29'h10000000) : va_p1;
        pa_tbl_m1 = va_hi_nz ? PA_ADJ_W'(29'h0ffffffe) : va_m1;
        pa_rf_p1  = pa_tbl_p1;
        pa_rf_m1  = pa_tbl_m1;
        mmio_tbl  = bare_mmio;
        mmio_rf   = bare_mmio;
      end else begin
        pa_tbl_p1 = compose_paddr_adj(va_p1[26:0], table_xlat.level, table_xlat.ppn, table_xlat.ppn_p1,
            va_c0, va_c1, va_c2);
        pa_tbl_m1 = compose_paddr_adj(va_m1[26:0], table_xlat.level, table_xlat.ppn, table_xlat.ppn_m1,
            va_b0, va_b1, va_b2);
        pa_rf_p1  = compose_paddr_adj(va_p1[26:0], refill.xlat.level, refill.xlat.ppn, refill.xlat.ppn_p1,
            va_c0, va_c1, va_c2);
        pa_rf_m1  = compose_paddr_adj(va_m1[26:0], refill.xlat.level, refill.xlat.ppn, refill.xlat.ppn_m1,
            va_b0, va_b1, va_b2);
        mmio_tbl  = table_xlat.is_mmio ||
                    (RV64 && va_1g_hi && (table_xlat.level == LVL_W'(2)) &&
                     (table_xlat.ppn[PPN_W-1:18] == (PPN_W-18)'(1)));
        mmio_rf   = refill.xlat.is_mmio ||
                    (RV64 && va_1g_hi && (refill.xlat.level == LVL_W'(2)) &&
                     (refill.xlat.ppn[PPN_W-1:18] == (PPN_W-18)'(1)));
      end
      paddr_p1 = use_rf_xlat ? pa_rf_p1 : pa_tbl_p1;
      paddr_m1 = use_rf_xlat ? pa_rf_m1 : pa_tbl_m1;
      mmio     = use_rf_xlat ? mmio_rf  : mmio_tbl;
    end
  end else begin : g_noadj
    logic unused_adj;
    assign unused_adj = ^{table_xlat.ppn_p1, table_xlat.ppn_m1, table_xlat.is_mmio,
                          refill.xlat.ppn_p1, refill.xlat.ppn_m1, refill.xlat.is_mmio};
    assign paddr_p1 = '0;
    assign paddr_m1 = '0;
    assign mmio     = 1'b0;
  end

endmodule

`default_nettype wire
