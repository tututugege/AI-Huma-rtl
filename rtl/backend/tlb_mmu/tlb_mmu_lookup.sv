// Ref: back-end/Lsu/TlbMmu.cpp  TlbMmu::lookup_table_comb / entry_matches
`default_nettype none

// One lookup port: compare all entries in parallel and select the matching translation with a one-hot mux.
// ASID/global/valid filtering is shared across all ports in tlb_mmu_core (entry_asid_ok).
// tlb_mmu_store deduplicates overlapping entries on refill, guaranteeing that match is at most one-hot.
module tlb_mmu_lookup import tlb_mmu_pkg::*; #(
  parameter int ENTRIES = 64,
  parameter bit HAS_ADJ = 1'b1   // mux ppn_p1/ppn_m1 (DTLB=1; ITLB & peek=0 shrinks mux from 70b to 30b)
) (
  input  logic [ENTRIES-1:0]     entry_asid_ok,
  input  logic [LVL_W-1:0]       entry_level [ENTRIES],
  input  logic [VPN_W-1:0]       entry_vpn   [ENTRIES],
  input  tlb_mmu_xlat_t          entry_xlat  [ENTRIES],
  input  logic [VPN_W-1:0]       vpn,
  output logic                   hit,
  output tlb_mmu_xlat_t          xlat
);

  localparam int XLAT_W = $bits(tlb_mmu_xlat_t);
  localparam int BASE_W = LVL_W + PPN_W + PERM_W;

  logic [ENTRIES-1:0] match;

  always_comb begin
    for (int i = 0; i < ENTRIES; i++) begin
      match[i] = entry_asid_ok[i] && vpn_match(entry_level[i], entry_vpn[i], vpn);
    end
  end

  assign hit = |match;

  if (HAS_ADJ) begin : g_adj
    logic [XLAT_W-1:0] xlat_vec [ENTRIES];
    logic [XLAT_W-1:0] xlat_bits;
    always_comb begin
      for (int i = 0; i < ENTRIES; i++) xlat_vec[i] = XLAT_W'(entry_xlat[i]);
    end
    ttg_onehot_mux #(.N(ENTRIES), .W(XLAT_W)) u_mux (.sel(match), .data(xlat_vec), .out(xlat_bits));
    assign xlat = tlb_mmu_xlat_t'(xlat_bits);
  end else begin : g_noadj
    logic [BASE_W-1:0]  entry_base [ENTRIES];
    logic [BASE_W-1:0]  base_bits;
    logic [ENTRIES-1:0] unused_adj;
    always_comb begin
      for (int i = 0; i < ENTRIES; i++) begin
        entry_base[i] = {entry_xlat[i].level, entry_xlat[i].ppn, entry_xlat[i].perm};
        unused_adj[i] = ^{entry_xlat[i].ppn_p1, entry_xlat[i].ppn_m1};
      end
    end
    ttg_onehot_mux #(.N(ENTRIES), .W(BASE_W)) u_mux (.sel(match), .data(entry_base), .out(base_bits));
    assign xlat = '{
      level:  base_bits[PPN_W + PERM_W +: LVL_W],
      ppn:    base_bits[PERM_W +: PPN_W],
      ppn_p1: '0,
      ppn_m1: '0,
      perm:   base_bits[0 +: PERM_W]
    };
  end

endmodule

`default_nettype wire
