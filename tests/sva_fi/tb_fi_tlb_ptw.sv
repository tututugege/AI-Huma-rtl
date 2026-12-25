`default_nettype none

module fi_tb
  import ttg_cfg_pkg::*;
  import tlb_mmu_pkg::*;
  import memcpu_pkg::*;
(
  input logic clk,
  input logic rst_n
);
  int fault_id;
  initial begin
    fault_id = 0;
    void'($value$plusargs("FAULT=%d", fault_id));
  end

  int cyc;
  always_ff @(posedge clk) begin
    if (!rst_n) cyc <= 0;
    else        cyc <= cyc + 1;
  end

  // 1. sva_tlb_core
  localparam int LANES   = 2;
  localparam int ENTRIES = 8;
  logic                 fence, cancel, ptw_flush;
  logic [ENTRIES-1:0]   entry_valid, entry_asid_ok;
  logic [LVL_W-1:0]     entry_level [ENTRIES];
  logic [VPN_W-1:0]     entry_vpn   [ENTRIES];
  tlb_mmu_entry_t       entry       [ENTRIES];
  logic                 req_valid   [LANES];
  logic [XLEN_BITS-1:0] req_vaddr   [LANES];
  logic                 resp_valid  [LANES];
  logic                 refill_valid_end;
  tlb_mmu_entry_t       refill_end;

  sva_tlb_core #(.LANES(LANES), .FETCH(1'b0), .ENTRIES(ENTRIES)) u_tlb (.*);

  // 2. sva_ptw
  ptw_state_e                 state_q;
  logic                       owner_q;
  logic [DTLB_WALK_SLOTS-1:0] dtlb_valid_v, dtlb_stlb_rd_v, dtlb_stlb_chk_v, dtlb_in_ptw_v, dtlb_resp_rdy_v;
  logic                       dtlb_resp_v_q, dtlb_flush, dtlb_req_valid, dtlb_req_ready, dtlb_resp_consumed;
  logic                       sfence_flush, stlb_any_valid, stlb_wr_pend_v;
  logic [PT_SP_N-1:0]         sp_valid_q;
  logic [PT_PWC_N-1:0]        pwc_valid_q;
  logic                       lk_rd_en, wr_stlb, in_itlb_stlb_lk, dtlb_chk_en;
  logic                       event_hit, pte_fault, pte_pointer, pte_leaf;
  logic [XLEN_BITS-1:0]       event_data;
  logic [PT_LVL_W-1:0]        pte_level;
  logic [PT_PPN_W-1:0]        pte_ppn;

  sva_ptw #(.WATCHDOG_CYC(12)) u_ptw (.*);

  always_comb begin
    fence         = 1'b0;
    cancel        = 1'b0;
    ptw_flush     = 1'b0;
    entry_valid   = '0;
    entry_asid_ok = '0;
    for (int i = 0; i < ENTRIES; i++) begin
      entry_level[i] = '0;
      entry_vpn[i]   = VPN_W'(i + 1);
      entry[i]       = '0;
    end
    for (int l = 0; l < LANES; l++) begin
      req_valid[l]  = 1'b0;
      req_vaddr[l]  = 64'h0000_0000_8000_1000;
      resp_valid[l] = 1'b0;
    end
    refill_valid_end = 1'b0;
    refill_end       = '0;

    state_q            = PW_IDLE;
    owner_q            = 1'b0;
    dtlb_valid_v       = '0;
    dtlb_stlb_rd_v     = '0;
    dtlb_stlb_chk_v    = '0;
    dtlb_in_ptw_v      = '0;
    dtlb_resp_rdy_v    = '0;
    dtlb_resp_v_q      = 1'b0;
    dtlb_flush         = 1'b0;
    dtlb_req_valid     = 1'b0;
    dtlb_req_ready     = 1'b1;
    dtlb_resp_consumed = 1'b0;
    sfence_flush       = 1'b0;
    stlb_any_valid     = 1'b0;
    sp_valid_q         = '0;
    pwc_valid_q        = '0;
    stlb_wr_pend_v     = 1'b0;
    lk_rd_en           = 1'b0;
    wr_stlb            = 1'b0;
    in_itlb_stlb_lk    = 1'b0;
    dtlb_chk_en        = 1'b0;
    event_hit          = 1'b0;
    event_data         = 64'd0;
    pte_level          = '0;
    pte_fault          = 1'b0;
    pte_pointer        = 1'b0;
    pte_leaf           = 1'b0;
    pte_ppn            = '0;

    // Clean baseline sfence at cyc 4 -> entry_valid cleared at cyc 5
    if (cyc == 4) begin
      fence       = 1'b1;
      ptw_flush   = 1'b1;
      entry_valid = 8'h03;
    end

    if (fault_id == 1) begin
      // FAULT 1: stale TLB entry survives sfence.vma
      if (cyc == 7) begin
        fence       = 1'b1;
        ptw_flush   = 1'b1;
        entry_valid = 8'h05;
      end else if (cyc == 8) begin
        entry_valid = 8'h01; // FAULT: entry 0 survived!
      end
    end else if (fault_id == 2 && cyc == 7) begin
      // FAULT 2: Multi-way TLB hit on lane 0
      entry_valid[0]   = 1'b1; entry_asid_ok[0] = 1'b1; entry_vpn[0] = VPN_W'(27'h80001);
      entry_valid[1]   = 1'b1; entry_asid_ok[1] = 1'b1; entry_vpn[1] = VPN_W'(27'h80001);
      req_valid[0]     = 1'b1;
      req_vaddr[0]     = 64'h0000_0000_8000_1000;
    end else if (fault_id == 3 && cyc == 7) begin
      // FAULT 3: Sv39 leaf PTE with PA >= 4 GiB (bit 30 set => PPN[20]=1) accepted without fault
      event_hit  = 1'b1;
      event_data = 64'h0000_0000_4000_00CF; // bit 30 = 1 (PA = 4 GiB), V=1 R=1 W=1 X=1 A=1 D=1
      pte_level  = '0;
      pte_fault  = 1'b0;
      pte_pointer = 1'b0;
      pte_leaf   = 1'b1;
    end
  end

  always_ff @(posedge clk) begin
    if (rst_n && cyc == 15) $finish;
  end
endmodule
`default_nettype wire
