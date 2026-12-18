// Ref: back-end/Lsu/TlbMmu.cpp  class TlbMmu (tlb_entries_, repl_ptr_, seq, clear_tlb_entries)
`default_nettype none

// TLB array: fully associative, round-robin replacement. Written only by a refill; SFENCE.VMA (fence) clears every
// valid bit
// and the replacement pointer. A refill in the same cycle as a fence is dropped (C++ seq() returns after the flush).
module tlb_mmu_store import tlb_mmu_pkg::*; #(
  parameter int ENTRIES   = 64,
  parameter bit STORE_ADJ = 1'b1   // store precomputed ppn +/- 1 (DTLB=1; ITLB=0 saves 40b * ENTRIES FFs)
) (
  input  logic clk,
  input  logic rst_n,
  input  logic fence,
  input  logic refill_valid,
  input  tlb_mmu_entry_t refill,
  output logic [ENTRIES-1:0] entry_valid,
  output tlb_mmu_entry_t entry [ENTRIES]
);

  localparam int SLOT_W = $clog2(ENTRIES);

`ifndef SYNTHESIS
  // the replacement pointer wraps by itself: depth must be a power of two (C++ uses % capacity)
  if (ENTRIES < 2 || (ENTRIES & (ENTRIES - 1)) != 0) begin : g_check
    $error("tlb_mmu_store: ENTRIES must be a power of two");
  end
`endif

  logic [ENTRIES-1:0]  entry_valid_q, entry_valid_d, overlap, repl_oh;
  tlb_mmu_tag_t        tag_q   [ENTRIES];
  logic [LVL_W-1:0]    level_q [ENTRIES];
  logic [PPN_W-1:0]    ppn_q   [ENTRIES];
  logic [PERM_W-1:0]   perm_q  [ENTRIES];
  logic [SLOT_W-1:0]   repl_q, repl_d;
  logic                write_en;

  assign write_en = refill_valid && !fence;

  // Ref: TlbMmu::seq (flush_pending_ branch, then refill_comb_ commit)
  // overlap[] depends only on tag_q[] and early_refill.tag (walk_q + ptw_resp), computing in parallel with write_en.
  always_comb begin
    repl_oh = ENTRIES'(1) << repl_q;
    for (int i = 0; i < ENTRIES; i++) begin
      overlap[i] = tags_overlap(tag_q[i], refill.tag);
    end
    if (fence) begin
      entry_valid_d = '0;
      repl_d        = '0;
    end else if (write_en) begin
      // Invalidate any stale entry overlapping refill (4K/2M/1G & global/ASID) so lookup matches stay one-hot.
      entry_valid_d = (entry_valid_q & ~overlap) | repl_oh;
      repl_d        = repl_q + SLOT_W'(1);
    end else begin
      entry_valid_d = entry_valid_q;
      repl_d        = repl_q;
    end
  end

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      entry_valid_q <= '0;
      repl_q <= '0;
    end else begin
      entry_valid_q <= entry_valid_d;
      repl_q <= repl_d;
    end
  end

  // Entry payload is a memory: written only by a refill (not in a fence cycle). No reset: an entry is only
  // consumed while its valid bit is set, and valid is reset/cleared above.
  always_ff @(posedge clk) begin
    if (write_en) begin
      tag_q[repl_q]   <= refill.tag;
      level_q[repl_q] <= refill.xlat.level;
      ppn_q[repl_q]   <= refill.xlat.ppn;
      perm_q[repl_q]  <= refill.xlat.perm;
    end
  end

  assign entry_valid = entry_valid_q;
  if (STORE_ADJ) begin : g_adj
    logic [PPN_W-1:0] ppn_p1_q  [ENTRIES];
    logic [PPN_W-1:0] ppn_m1_q  [ENTRIES];
    logic             is_mmio_q [ENTRIES];
    always_ff @(posedge clk) begin
      if (write_en) begin
        ppn_p1_q[repl_q]  <= refill.xlat.ppn_p1;
        ppn_m1_q[repl_q]  <= refill.xlat.ppn_m1;
        is_mmio_q[repl_q] <= refill.xlat.is_mmio;
      end
    end
    for (genvar i = 0; i < ENTRIES; i++) begin : g_entry
      assign entry[i] = '{
        tag:  tag_q[i],
        xlat: '{level: level_q[i], ppn: ppn_q[i], ppn_p1: ppn_p1_q[i], ppn_m1: ppn_m1_q[i],
                perm: perm_q[i], is_mmio: is_mmio_q[i]}
      };
    end
  end else begin : g_noadj
    logic unused_adj;
    assign unused_adj = ^{refill.xlat.ppn_p1, refill.xlat.ppn_m1, refill.xlat.is_mmio};
    for (genvar i = 0; i < ENTRIES; i++) begin : g_entry
      assign entry[i] = '{
        tag:  tag_q[i],
        xlat: '{level: level_q[i], ppn: ppn_q[i], ppn_p1: '0, ppn_m1: '0, perm: perm_q[i], is_mmio: 1'b0}
      };
    end
  end

`ifndef SYNTHESIS
  always_ff @(posedge clk) begin
    if (rst_n && write_en) begin
      for (int i = 0; i < ENTRIES; i++) begin
        if ((i != int'(repl_q)) && entry_valid_d[i] && tags_overlap(tag_q[i], refill.tag))
          $error("tlb_mmu_store: refill dedup invariant violated at slot %0d", i);
      end
    end
  end
`endif

endmodule

`default_nettype wire
