// Ref: back-end/Lsu/TlbMmu.cpp  class TlbMmu (types, check_perm, compose_paddr, entry_matches)
`default_nettype none
package tlb_mmu_pkg;
  import ttg_cfg_pkg::*;

  // Sv39: 3 levels of 9-bit VPNs, 16-bit ASID satp[59:44].
  // Physical address is PA_BITS bits: ppn[PPN_BITS-1:0] of a PTE reaches it.
  localparam bit RV64 = (XLEN_BITS == 64);
  localparam int ASID_W = RV64 ? 16 : 9;
  localparam int LEVELS = RV64 ? 3 : 2;
  localparam int VPN_PART_W = RV64 ? 9 : 10;   // one VPN field
  localparam int VPN_W = LEVELS * VPN_PART_W;  // vaddr[12 +: VPN_W]
  localparam int LVL_W = RV64 ? 2 : 1;         // leaf level: 0 = 4 KiB, 1 = 2/4 MiB, 2 = 1 GiB (Sv39)
  localparam int VLOW_W = 12 + VPN_PART_W * (LEVELS - 1);   // vaddr bits a leaf of the top level keeps (22 / 30)
  localparam int PPN_W = PPN_BITS;
  localparam int PA_ADJ_W = PA_BITS - 3;       // paddr[PA_BITS-1:3] (+/- 1 doubleword address)
  localparam int PERM_W = 8;           // PTE[7:0] = D A G U X W R V
  localparam int PERM_R = 1;
  localparam int PERM_W_BIT = 2;
  localparam int PERM_X = 3;
  localparam int PERM_U = 4;
  localparam int PERM_G = 5;
  localparam int PERM_A = 6;
  localparam int PERM_D = 7;

  // response codes towards the LSU (MMUResultType)
  localparam logic [1:0] RES_MISS = 2'd0;
  localparam logic [1:0] RES_HIT = 2'd1;
  localparam logic [1:0] RES_FAULT = 2'd2;

  localparam logic [1:0] ACC_FETCH = 2'd0;
  localparam logic [1:0] ACC_LOAD = 2'd1;
  localparam logic [1:0] ACC_STORE = 2'd2;

  // what identifies a page (match key)
  typedef struct packed {
    logic                  global_page;
    logic [ASID_W-1:0]     asid;
    logic [LVL_W-1:0]      level;      // leaf level of the page
    logic [VPN_W-1:0]      vpn;        // the VPN fields below `level` are don't care
  } tlb_mmu_tag_t;

  // what a matched entry translates to
  typedef struct packed {
    logic [LVL_W-1:0]  level;
    logic [PPN_W-1:0]  ppn;
    logic [PPN_W-1:0]  ppn_p1;
    logic [PPN_W-1:0]  ppn_m1;
    logic [PERM_W-1:0] perm;
    logic              is_mmio;
  } tlb_mmu_xlat_t;

  // MMIO = every address outside the cacheable windows (matches lp_pkg::is_mmio_addr / mmio_address_map.h)
  function automatic logic is_mmio_paddr(input logic [PA_BITS-1:0] a);
    logic cacheable;
    cacheable = (a >= PA_BITS'(SIM_CACHE_ADDR_1_MIN) && a < PA_BITS'(SIM_CACHE_ADDR_1_MAX)) ||
                (a >= PA_BITS'(SIM_CACHE_ADDR_2_MIN));
    return !cacheable;
  endfunction

  // Build xlat payload at refill time with precomputed ppn +/- 1 at the leaf's page granularity and 1-bit is_mmio
  function automatic tlb_mmu_xlat_t mk_xlat(input logic [LVL_W-1:0] level,
                                            input logic [PPN_W-1:0] ppn,
                                            input logic [PERM_W-1:0] perm);
    tlb_mmu_xlat_t x;
    x.level  = level;
    x.ppn    = ppn;
    x.perm   = perm;
    x.ppn_p1 = ppn + PPN_W'(1);
    x.ppn_m1 = ppn - PPN_W'(1);
    if (RV64) begin
      if (level == LVL_W'(1)) begin
        x.ppn_p1 = {ppn[PPN_W-1:9] + (PPN_W-9)'(1), 9'd0};
        x.ppn_m1 = {ppn[PPN_W-1:9] - (PPN_W-9)'(1), 9'd0};
      end else if (level == LVL_W'(2)) begin
        x.ppn_p1 = {ppn[PPN_W-1:18] + (PPN_W-18)'(1), 18'd0};
        x.ppn_m1 = {ppn[PPN_W-1:18] - (PPN_W-18)'(1), 18'd0};
      end
      // For 4K/2M pages paddr[PA_BITS-1:28] == ppn[PPN_W-1:16]; for 1G superpages ppn[PPN_W-1:18]==0 is always MMIO,
      // ppn[PPN_W-1:18]==1 is qualified by |vaddr[29:28] in tlb_mmu_lane, and >=2 is always cacheable DDR.
      if (level == LVL_W'(2)) x.is_mmio = (ppn[PPN_W-1:18] == '0);
      else                    x.is_mmio = is_mmio_paddr({ppn, 12'd0});
    end else begin
      if (level == LVL_W'(1)) begin
        x.ppn_p1 = {ppn[PPN_W-1:10] + (PPN_W-10)'(1), 10'd0};
        x.ppn_m1 = {ppn[PPN_W-1:10] - (PPN_W-10)'(1), 10'd0};
      end
      x.is_mmio = is_mmio_paddr({ppn, 12'd0});
    end
    return x;
  endfunction

  // one TLB entry (the valid bit lives in the TLB array, not in the entry)
  typedef struct packed {
    tlb_mmu_tag_t  tag;
    tlb_mmu_xlat_t xlat;
  } tlb_mmu_entry_t;

  // in-flight page walk slot (WalkRegs)
  typedef struct packed {
    logic             active;
    logic             req_sent;
    logic             fault_pending;
    logic [VPN_W-1:0] vpn;
    logic [1:0]       access_type;
    logic [XLEN_BITS-1:0]      satp;
    logic [1:0]       eff_priv;
    logic             mxr;
    logic             sum;
  } tlb_mmu_walk_t;

  // PTW walk response as seen by the TLB (PtwWalkResp, only the consumed fields)
  typedef struct packed {
    logic             fault;
    logic [VPN_W-1:0] vpn;
    logic [LVL_W-1:0] level;
    logic [PPN_W-1:0] ppn;
    logic [PERM_W-1:0] perm;
  } tlb_mmu_ptw_resp_t;

  // Ref: TlbMmu::check_perm
  function automatic logic perm_ok(input logic [PERM_W-1:0] perm, input logic [1:0] access_type,
                                   input logic [1:0] eff_priv, input logic sum, input logic mxr);
    logic r, w, x, u, a, d, fail;
    r = perm[PERM_R];
    w = perm[PERM_W_BIT];
    x = perm[PERM_X];
    u = perm[PERM_U];
    a = perm[PERM_A];
    d = perm[PERM_D];
    fail = (access_type == ACC_FETCH && !x)
         || (access_type == ACC_LOAD && !r && !(mxr && x))
         || (access_type == ACC_STORE && !w)
         || (eff_priv == 2'd0 && !u)
         || (eff_priv == 2'd1 && u && (access_type == ACC_FETCH || !sum))
         || !a
         || (access_type == ACC_STORE && !d);
    return !fail;
  endfunction

  // Ref: TlbMmu::entry_matches (VPN part only; ASID/global checked once per cycle in tlb_mmu_core)
  // every VPN field at or above the leaf's level must match (a superpage ignores the lower ones)
  function automatic logic vpn_match(input logic [LVL_W-1:0] level, input logic [VPN_W-1:0] tag_vpn,
                                     input logic [VPN_W-1:0] vpn);
    if (RV64) begin
      logic eq0, eq1, eq2;
      eq0 = (tag_vpn[8:0]   == vpn[8:0]);
      eq1 = (tag_vpn[17:9]  == vpn[17:9]);
      eq2 = (tag_vpn[26:18] == vpn[26:18]);
      return (eq2 || (&level)) && (eq1 || level[1]) && (eq0 || (|level));
    end else begin
      logic m;
      m = 1'b1;
      for (int k = 0; k < LEVELS; k++)
        if (k >= int'(level) && tag_vpn[k*VPN_PART_W +: VPN_PART_W] != vpn[k*VPN_PART_W +: VPN_PART_W]) m = 1'b0;
      return m;
    end
  endfunction

  // Ref: TlbMmu::entry_matches (without the valid bit)
  function automatic logic tag_match(input tlb_mmu_tag_t t, input logic [VPN_W-1:0] vpn,
                                     input logic [ASID_W-1:0] asid);
    return (t.global_page || (t.asid == asid)) && vpn_match(t.level, t.vpn, vpn);
  endfunction

  // True iff two TLB tags can match some common (vpn, asid) lookup (handles 4K/2M/1G superpage overlap
  // and global vs non-global ASID overlap). Used on refill to keep lookup matches strictly one-hot.
  function automatic logic tags_overlap(input tlb_mmu_tag_t a, input tlb_mmu_tag_t b);
    logic ag;
    ag = a.global_page || b.global_page || (a.asid == b.asid);
    if (RV64) begin
      logic eq0, eq1, eq2, ok0, ok1, ok2;
      eq0 = (a.vpn[8:0]   == b.vpn[8:0]);
      eq1 = (a.vpn[17:9]  == b.vpn[17:9]);
      eq2 = (a.vpn[26:18] == b.vpn[26:18]);
      ok0 = eq0 || (|a.level) || (|b.level);
      ok1 = eq1 || a.level[1] || b.level[1];
      ok2 = eq2 || (&a.level) || (&b.level);
      return ag && ok2 && ok1 && ok0;
    end else begin
      logic m;
      logic [LVL_W-1:0] max_lvl;
      m = ag;
      max_lvl = (a.level > b.level) ? a.level : b.level;
      for (int k = 0; k < LEVELS; k++)
        if (k >= int'(max_lvl) && a.vpn[k*VPN_PART_W +: VPN_PART_W] != b.vpn[k*VPN_PART_W +: VPN_PART_W]) m = 1'b0;
      return m;
    end
  endfunction

  // PA_BITS physical address: the offset below a leaf of level L is 12 + VPN_PART_W * L bits, from the virtual address
  function automatic logic [PA_BITS-1:0] compose_paddr(
    input logic [VLOW_W-1:0] vaddr_low,
    input logic [LVL_W-1:0]  level,
    input logic [PPN_W-1:0]  ppn
  );
    if (RV64) begin
      unique case (level)
        LVL_W'(1): return {ppn[PPN_W-1:9],  vaddr_low[20:0]};
        LVL_W'(2): return {ppn[PPN_W-1:18], vaddr_low[29:0]};
        default:   return {ppn[PPN_W-1:0],  vaddr_low[11:0]};
      endcase
    end else begin
      if (level == LVL_W'(1)) return {ppn[PPN_W-1:10], vaddr_low[21:0]};
      else                    return {ppn[PPN_W-1:0],  vaddr_low[11:0]};
    end
  endfunction

  // Compose paddr[PA_BITS-1:3] +/- 1 without any post-CAM adder (using precomputed ppn_adj & va_adj/carry)
  function automatic logic [PA_ADJ_W-1:0] compose_paddr_adj(
    input logic [26:0]      va_adj,
    input logic [LVL_W-1:0] level,
    input logic [PPN_W-1:0] ppn,
    input logic [PPN_W-1:0] ppn_adj,
    input logic c0, input logic c1, input logic c2
  );
    if (RV64) begin
      case (level)
        LVL_W'(1): return {c1 ? ppn_adj[PPN_W-1:9]  : ppn[PPN_W-1:9],  va_adj[17:0]};
        LVL_W'(2): return {c2 ? ppn_adj[PPN_W-1:18] : ppn[PPN_W-1:18], va_adj[26:0]};
        default:   return {c0 ? ppn_adj[PPN_W-1:0]  : ppn[PPN_W-1:0],  va_adj[8:0]};
      endcase
    end else begin
      if (level == LVL_W'(1)) return {c1 ? ppn_adj[PPN_W-1:10] : ppn[PPN_W-1:10], va_adj[18:0]};
      else                    return {c0 ? ppn_adj[PPN_W-1:0]  : ppn[PPN_W-1:0],  va_adj[8:0]};
    end
  endfunction

  // satp: translation enabled (Sv39: MODE = 8) and ASID
  function automatic logic satp_on(input logic [XLEN_BITS-1:0] satp);
    return RV64 ? (satp[XLEN_BITS-1 -: 4] == 4'd8) : satp[XLEN_BITS-1];
  endfunction

  function automatic logic [ASID_W-1:0] satp_asid(input logic [XLEN_BITS-1:0] satp);
    /* verilator lint_off UNUSEDSIGNAL */
    logic [63:0] s;
    /* verilator lint_on UNUSEDSIGNAL */
    s = 64'(satp);
    return RV64 ? s[44 +: ASID_W] : s[22 +: ASID_W];
  endfunction

  // Sv39: a virtual address must be sign-extended from bit 38
  function automatic logic va_canonical(input logic [XLEN_BITS-1:0] v);
    logic signed [XLEN_BITS-1:0] top;
    top = $signed(v) >>> 38;
    return top == '0 || top == '1;
  endfunction

  // D06: mstatus.MPRV applies to data accesses ONLY when current privilege is M-mode (2'd3).
  function automatic logic [1:0] effective_priv(input logic [1:0] access_type, input logic [1:0] privilege,
                                                input logic mprv, input logic [1:0] mpp);
    return (access_type != ACC_FETCH && privilege == 2'd3 && mprv) ? mpp : privilege;
  endfunction

endpackage
`default_nettype wire
