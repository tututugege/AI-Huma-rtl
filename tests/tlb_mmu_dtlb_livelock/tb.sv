// Directed regression test for Wave 4E DTLB multi-slot fault_pending livelock fixes:
//   1. Hard PTW fault (ptw_resp.fault=1) allocated by LOAD on lane 0 -> STORE on lane 4 immediately gets RES_FAULT
//      even when lane 0 simultaneously misses on another page (s19 regression).
//   2. Permission fault (ptw_resp.fault=0, U=0 in U-mode) allocated by LOAD -> STORE on lane 4 gets RES_FAULT
//      (Sv39 W=>R guarantees !perm_ok(LOAD) => !perm_ok(STORE)).
//   3. COW/dirty-bit STORE-only permission fault (R=1, W=0, A=1, U=1) allocated by STORE -> LOAD on lane 0 does NOT
//      steal or drop STORE's fault_pending slot (403.gcc regression).
//   4. Fresh fault_pending slot is protected from immediate Pass-2 eviction for 63 cycles (prevents ping-pong livelock
//      when >4 faulting pages rotate in RQ/STQ), then reclaimed at age=63 if orphaned.
//   5. Multiple concurrent pf_page_set prefetch walks drop their faults via per-slot slot_is_pf_q without creating
//      orphaned fault_pending slots even when pf_page_q is overwritten by a newer prefetch.
`default_nettype none

module tb import tlb_mmu_pkg::*; import ttg_cfg_pkg::*; ();
  logic clk = 1'b0;
  always #5 clk = ~clk;

  logic rst_n, fence, cancel;
  logic [XLEN_BITS-1:0] satp;
  logic [1:0] privilege, mpp;
  logic mxr, sum, mprv;
  logic req_valid [5];
  logic [XLEN_BITS-1:0] req_vaddr [5];
  logic req_is_store [5];
  logic ptw_req_ready, ptw_resp_valid;
  tlb_mmu_ptw_resp_t ptw_resp;
  logic pf_page_set;
  logic [VPN_W-1:0] pf_page_vpn;
  logic [XLEN_BITS-1:0] peek_vaddr [1];
  logic peek_ok [1];
  logic [PA_BITS-1:0] peek_paddr [1];
  logic resp_valid [5];
  logic [1:0] resp_result [5];
  logic [PA_BITS-1:0] resp_paddr [5];
  logic [PA_ADJ_W-1:0] resp_paddr_p1 [5], resp_paddr_m1 [5];
  logic resp_mmio [5];
  logic ptw_req_valid, ptw_resp_consumed, ptw_flush, walk_next_v;
  logic [VPN_W-1:0] ptw_req_vpn, walk_next_vpn;
  logic [PPN_W-1:0] ptw_req_root_ppn;

  tlb_mmu_core #(.LANES(5), .FETCH(1'b0), .ENTRIES(64), .NPEEK(0)) dut (
    .clk, .rst_n, .fence, .cancel, .satp, .privilege, .mxr, .sum, .mprv, .mpp,
    .req_valid, .req_vaddr, .req_is_store,
    .ptw_req_ready, .ptw_resp_valid, .ptw_resp,
    .pf_page_set, .pf_page_vpn, .peek_vaddr, .peek_ok, .peek_paddr,
    .resp_valid, .resp_result, .resp_paddr, .resp_paddr_p1, .resp_paddr_m1, .resp_mmio,
    .ptw_req_valid, .ptw_req_vpn, .ptw_req_root_ppn,
    .ptw_resp_consumed, .ptw_flush, .walk_next_v, .walk_next_vpn
  );

  int errs = 0;

  task automatic clear_inputs();
    fence = 1'b0; cancel = 1'b0;
    satp = 64'h8003_6000_0008_1524; // Sv39, ASID=0x36
    privilege = 2'd0; // U-mode
    mxr = 1'b0; sum = 1'b0; mprv = 1'b0; mpp = 2'd0;
    for (int i = 0; i < 5; i++) begin
      req_valid[i] = 1'b0; req_vaddr[i] = '0; req_is_store[i] = 1'b0;
    end
    ptw_req_ready = 1'b1;
    ptw_resp_valid = 1'b0;
    ptw_resp = '0;
    pf_page_set = 1'b0;
    pf_page_vpn = '0;
    peek_vaddr[0] = '0;
  endtask

  task automatic step();
    @(posedge clk);
    #1;
  endtask

  task automatic check_eq(input string name, input logic [31:0] got, input logic [31:0] exp);
    if (got !== exp) begin
      $display("FAIL [%s]: got=%0d exp=%0d", name, got, exp);
      errs++;
    end
  endtask

  initial begin
    clear_inputs();
    rst_n = 1'b0;
    step(); step();
    rst_n = 1'b1;
    step();

    // ---- Test 1: s19 hard PTW fault (LOAD allocates, STORE on lane 4 consumes even with lane 0 miss) ----
    clear_inputs();
    req_valid[0] = 1'b1; req_vaddr[0] = 64'h0000_003f_fa97_1e18; req_is_store[0] = 1'b0; // LOAD
    #1;
    check_eq("t1_alloc_miss", resp_result[0], RES_MISS);
    step(); // slot 0 allocated (LOAD, req_sent=0)
    clear_inputs();
    #1;
    check_eq("t1_ptw_issue", ptw_req_valid, 1'b1);
    step(); // slot 0 req_sent=1

    // PTW returns hard fault (fault=1), while lane 0 misses on another page and lane 4 is STORE on 3ffa971
    clear_inputs();
    ptw_resp_valid = 1'b1;
    ptw_resp = '{fault: 1'b1, vpn: 27'h3ffa971, level: 2'd0, ppn: 20'd0, perm: 8'd0};
    req_valid[0] = 1'b1; req_vaddr[0] = 64'h0000_0000_7f46_8218; req_is_store[0] = 1'b0; // other LOAD
    req_valid[4] = 1'b1; req_vaddr[4] = 64'h0000_003f_fa97_1e10; req_is_store[4] = 1'b1; // STORE on 3ffa971
    #1;
    check_eq("t1_store_gets_hard_fault", resp_result[4], RES_FAULT);
    check_eq("t1_ptw_consumed", ptw_resp_consumed, 1'b1);
    step();

    // Flush via cancel before Test 2
    clear_inputs(); cancel = 1'b1; step();

    // ---- Test 2: LOAD perm fault (U=0 in U-mode) -> STORE on lane 4 gets RES_FAULT ----
    clear_inputs();
    req_valid[0] = 1'b1; req_vaddr[0] = 64'h0000_0000_1234_5000; req_is_store[0] = 1'b0; // LOAD
    step();
    clear_inputs(); step(); // issued to PTW
    clear_inputs();
    ptw_resp_valid = 1'b1;
    // V=1 R=1 W=1 U=0 A=1 D=1 (kernel page accessed in U-mode)
    ptw_resp = '{fault: 1'b0, vpn: 27'h0012345, level: 2'd0, ppn: 20'h80010, perm: 8'b1100_0111};
    req_valid[4] = 1'b1; req_vaddr[4] = 64'h0000_0000_1234_5008; req_is_store[4] = 1'b1; // STORE
    #1;
    check_eq("t2_store_gets_load_perm_fault", resp_result[4], RES_FAULT);
    step();

    clear_inputs(); cancel = 1'b1; step();

    // ---- Test 3: 403.gcc guard — STORE perm fault (W=0, R=1) NOT stolen by LOAD on lane 0 ----
    clear_inputs();
    req_valid[4] = 1'b1; req_vaddr[4] = 64'h0000_0000_2222_2000; req_is_store[4] = 1'b1; // STORE
    step();
    clear_inputs(); step(); // issued to PTW
    clear_inputs();
    ptw_resp_valid = 1'b1;
    // V=1 R=1 W=0 U=1 A=1 D=0 (read-only COW page)
    ptw_resp = '{fault: 1'b0, vpn: 27'h0022222, level: 2'd0, ppn: 20'h80020, perm: 8'b0101_0011};
    req_valid[0] = 1'b1; req_vaddr[0] = 64'h0000_0000_2222_2000; req_is_store[0] = 1'b0; // LOAD on lane 0
    req_valid[4] = 1'b1; req_vaddr[4] = 64'h0000_0000_2222_2008; req_is_store[4] = 1'b1; // STORE on lane 4
    #1;
    check_eq("t3_load_does_not_fault", resp_result[0], RES_MISS);
    check_eq("t3_store_gets_fault", resp_result[4], RES_FAULT);
    step();

    clear_inputs(); cancel = 1'b1; step();

    // ---- Test 4: fault_pending 63-cycle grace window protects against immediate Pass-2 eviction ----
    // Fill all 4 slots with 4 different pages (0x101..0x104)
    for (int s = 0; s < 4; s++) begin
      clear_inputs();
      req_valid[0] = 1'b1; req_vaddr[0] = (64'h101 + 64'(s)) << 12; req_is_store[0] = 1'b1;
      step();
    end
    // Issue all 4 to PTW (slot 0 already sent on cycle 1, wait 2 more cycles so all 4 have req_sent=1)
    clear_inputs(); step(); step();
    // Complete slot 0 (0x101) with hard fault while lane 0 misses on 5th page (0x105)
    clear_inputs();
    ptw_resp_valid = 1'b1;
    ptw_resp = '{fault: 1'b1, vpn: 27'h101, level: 2'd0, ppn: 20'd0, perm: 8'd0};
    req_valid[0] = 1'b1; req_vaddr[0] = 64'h105 << 12; req_is_store[0] = 1'b0;
    #1;
    check_eq("t4_fresh_fp_not_evicted", walk_next_v, 1'b0);
    step(); // slot 0 now fault_pending=1, age=0

    // Hold for 63 cycles (age 0..62) trying to allocate 0x105 -> must NOT evict before age==63
    for (int c = 0; c < 63; c++) begin
      clear_inputs();
      req_valid[0] = 1'b1; req_vaddr[0] = 64'h105 << 12; req_is_store[0] = 1'b0;
      #1;
      if (walk_next_v !== 1'b0) begin
        $display("FAIL [t4_premature_evict at c=%0d]", c);
        errs++;
      end
      step();
    end
    // On cycle 63 (age==63), check if 0x101 still works OR if 0x105 can now evict it:
    // First test 0x105 allocates into aged slot 0!
    clear_inputs();
    req_valid[0] = 1'b1; req_vaddr[0] = 64'h105 << 12; req_is_store[0] = 1'b0;
    #1;
    check_eq("t4_aged_fp_evicted", walk_next_v, 1'b1);
    check_eq("t4_aged_fp_evict_vpn", walk_next_vpn, 27'h105);
    step();

    clear_inputs(); cancel = 1'b1; step();

    // ---- Test 5: two concurrent prefetch allocations both drop faults via slot_is_pf_q ----
    clear_inputs();
    req_valid[0] = 1'b1; req_vaddr[0] = 64'h201 << 12; req_is_store[0] = 1'b0;
    pf_page_set = 1'b1; pf_page_vpn = 27'h201;
    step(); // slot 0 is_pf=1, pf_page_q=0x201

    clear_inputs();
    req_valid[0] = 1'b1; req_vaddr[0] = 64'h202 << 12; req_is_store[0] = 1'b0;
    pf_page_set = 1'b1; pf_page_vpn = 27'h202;
    step(); // slot 1 is_pf=1, pf_page_q overwritten with 0x202! (slot 0 also issued)
    clear_inputs(); step(); // slot 1 issued

    // Now slot 0 (0x201) faults even though pf_page_q==0x202 -> must drop immediately (not set fault_pending)
    clear_inputs();
    ptw_resp_valid = 1'b1;
    ptw_resp = '{fault: 1'b1, vpn: 27'h201, level: 2'd0, ppn: 20'd0, perm: 8'd0};
    step();
    // Query 0x201 as a demand load -> must MISS (re-allocate), NOT get stale fault_pending
    clear_inputs();
    req_valid[0] = 1'b1; req_vaddr[0] = 64'h201 << 12; req_is_store[0] = 1'b0;
    #1;
    check_eq("t5_pf1_dropped_cleanly", resp_result[0], RES_MISS);
    check_eq("t5_pf1_reallocates", walk_next_v, 1'b1);
    step();

    if (errs == 0) $display("PASS: tlb_mmu_dtlb_livelock (5/5 scenarios)");
    else begin
      $display("FAIL: tlb_mmu_dtlb_livelock (%0d errors)", errs);
      $fatal(1);
    end
    $finish;
  end
endmodule
`default_nettype wire
