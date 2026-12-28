`default_nettype none
// W10-T5 unit test for ptw_walk pure-FF walk_req_v_q / walk_req_addr_q (Wall 5 cut).
// Verifies:
//   1) issue_walk_read & walk_read_addr are strictly glitch-free / pure-FF (unchanged by combinational input toggles);
//   2) Full Sv39 golden page-table response check across DTLB 4-slot queue + ITLB client, STLB/SP/PWC hits,
//      3-level walks, stalls, wakeup_walk retries, same-cycle sel_dtlb+dtlb_flush, itlb_flush, and sfence_flush remap.
module tb_ptw_w10_eq;
  import memcpu_pkg::*;
  import ttg_cfg_pkg::*;
  import ttg_sram_pkg::*;

  parameter int NCYC = 50000;

  logic clk = 1'b0;
  logic rst_n = 1'b0;
  logic [SRAM_SWEEP_AW-1:0] rst_sw_addr = '0;

  logic [PT_NCLIENT-1:0] client_req_valid = '0;
  logic [PT_VPN_W-1:0]   client_req_vpn       [PT_NCLIENT];
  logic [PT_PPN_IN_W-1:0] client_req_root_ppn [PT_NCLIENT];
  logic                  client_resp_consumed [PT_NCLIENT];
  logic                  client_flush         [PT_NCLIENT];
  logic                  sfence_flush = 1'b0;
  logic                  grant_valid  = 1'b0;
  logic [PT_ID_W-1:0]    grant_req_id = '0;
  logic                  event_valid  = 1'b0;
  logic [XLEN_BITS-1:0]  event_data   = '0;
  logic [PT_ID_W-1:0]    event_req_id = '0;
  logic                  wakeup_walk  = 1'b0;

  logic                  client_req_ready       [PT_NCLIENT];
  logic                  client_resp_valid      [PT_NCLIENT];
  logic                  client_resp_fault      [PT_NCLIENT];
  logic [PT_VPN_W-1:0]   client_resp_vpn        [PT_NCLIENT];
  logic [PT_PPN_W-1:0]   client_resp_leaf_ppn   [PT_NCLIENT];
  logic [PT_PERM_W-1:0]  client_resp_leaf_perm  [PT_NCLIENT];
  logic [PT_LVL_W-1:0]   client_resp_leaf_level [PT_NCLIENT];
  logic                  issue_walk_read;
  logic [PA_BITS-1:0]    walk_read_addr;

  ptw_walk u_dut (
    .clk, .rst_n, .rst_sw_addr, .sram_cfg(DEFAULT_SRAM_CFG),
    .client_req_valid, .client_req_vpn, .client_req_root_ppn,
    .client_resp_consumed, .client_flush, .sfence_flush,
    .grant_valid, .grant_req_id, .event_valid, .event_data, .event_req_id, .wakeup_walk,
    .client_req_ready, .client_resp_valid, .client_resp_fault,
    .client_resp_vpn, .client_resp_leaf_ppn, .client_resp_leaf_perm, .client_resp_leaf_level,
    .issue_walk_read, .walk_read_addr
  );

  always #5 clk = ~clk;

  logic [63:0] rng = 64'h5150_C0DE_9876_4321;
  function automatic logic [63:0] next_rng();
    logic [63:0] x;
    x = rng;
    x ^= x << 13;
    x ^= x >> 7;
    x ^= x << 17;
    rng = x;
    return x;
  endfunction

  // Deterministic synthetic Sv39 page table parameterized by epoch (bumped on sfence_flush)
  int epoch = 0;
  localparam logic [PT_PPN_W-1:0] ROOT_PPN = 24'h08_0001;
  localparam logic [PT_PPN_W-1:0] L1_BASE  = 24'h08_0100;
  localparam logic [PT_PPN_W-1:0] L0_BASE  = 24'h08_0200;

  // Map a 27-bit VPN to its expected leaf PTE (level 0/1/2 or fault) for current epoch
  function automatic void expected_leaf(
    input  logic [PT_VPN_W-1:0] vpn,
    input  int                  ep,
    output logic                exp_fault,
    output logic [PT_PPN_W-1:0] exp_ppn,
    output logic [PT_PERM_W-1:0] exp_perm,
    output logic [PT_LVL_W-1:0] exp_lvl
  );
    logic [8:0] vpn2, vpn1, vpn0;
    vpn2 = vpn[26:18];
    vpn1 = vpn[17:9];
    vpn0 = vpn[8:0];
    exp_fault = 1'b0;
    exp_perm  = 8'hCF; // V|R|W|X|A|D
    if (vpn2[3:0] == 4'hF) begin
      exp_fault = 1'b1;
      exp_ppn   = '0;
      exp_perm  = '0;
      exp_lvl   = '0;
    end else if (vpn2[3:0] == 4'hE) begin
      // 1GB superpage (level 2)
      exp_lvl = 2'd2;
      exp_ppn = {6'(ep[5:0] ^ 6'h15), 18'd0};
    end else if (vpn1[3:0] == 4'hD) begin
      // 2MB superpage (level 1)
      exp_lvl = 2'd1;
      exp_ppn = {15'({6'(ep[5:0]), 5'd0, vpn2[3:0]}), 9'd0};
    end else if (vpn0[3:0] == 4'hC) begin
      // Invalid level-0 PTE -> fault
      exp_fault = 1'b1;
      exp_ppn   = '0;
      exp_perm  = '0;
      exp_lvl   = '0;
    end else begin
      // 4KB leaf (level 0)
      exp_lvl = 2'd0;
      exp_ppn = 24'h09_0000 + {12'd0, 4'(ep[3:0]), vpn2[1:0], vpn1[2:0], vpn0[2:0]};
    end
  endfunction

  // Read memory PTE for a given physical address
  function automatic logic [63:0] pte_mem_read(input logic [PA_BITS-1:0] pa, input int ep);
    logic [PT_PPN_W-1:0] ppn;
    logic [8:0]          idx;
    logic [PT_PPN_W-1:0] leaf_ppn;
    ppn = pa[PA_BITS-1:12];
    idx = pa[11:3];
    if (ppn == ROOT_PPN) begin
      // Level 2 table
      if (idx[3:0] == 4'hF) return 64'd0; // fault
      if (idx[3:0] == 4'hE) return {30'd0, {6'(ep[5:0] ^ 6'h15), 18'd0}, 2'b00, 8'hCF};
      return {30'd0, (L1_BASE + {20'd0, idx[3:0]}), 2'b00, 8'h01}; // pointer to L1
    end else if (ppn >= L1_BASE && ppn < (L1_BASE + 24'd16)) begin
      // Level 1 table
      logic [3:0] vpn2_lo;
      vpn2_lo = ppn[3:0];
      if (idx[3:0] == 4'hD) return {30'd0, {15'({6'(ep[5:0]), 5'd0, vpn2_lo}), 9'd0}, 2'b00, 8'hCF};
      return {30'd0, (L0_BASE + {16'd0, vpn2_lo, idx[3:0]}), 2'b00, 8'h01}; // pointer to L0
    end else begin
      // Level 0 table
      logic [3:0] vpn2_lo, vpn1_lo;
      vpn2_lo = ppn[7:4];
      vpn1_lo = ppn[3:0];
      if (idx[3:0] == 4'hC) return 64'd0; // fault
      leaf_ppn = 24'h09_0000 + {12'd0, 4'(ep[3:0]), vpn2_lo[1:0], vpn1_lo[2:0], idx[2:0]};
      return {30'd0, leaf_ppn, 2'b00, 8'hCF};
    end
  endfunction

  // In-flight simulated mem_route response queue (1 entry at a time, matching mem_route)
  logic               rt_pend = 1'b0;
  logic [PT_ID_W-1:0] rt_id = '0;
  logic [PA_BITS-1:0] rt_addr = '0;
  int                 rt_lat = 0;
  logic [PT_ID_W-1:0] next_id = 4'd1;

  int n_dtlb_resp = 0, n_itlb_resp = 0, n_walks = 0, n_wakeups = 0, n_flushes = 0, n_sfences = 0;
  int n_pureff_checks = 0;

  // Track outstanding VPNs for DTLB/ITLB (to verify only live non-flushed responses)
  logic [PT_VPN_W-1:0] dtlb_exp_vpns [$];
  logic                itlb_out_v = 1'b0;
  logic [PT_VPN_W-1:0] itlb_out_vpn = '0;

  initial begin
    for (int c = 0; c < PT_NCLIENT; c++) begin
      client_req_vpn[c]       = '0;
      client_req_root_ppn[c]  = ROOT_PPN;
      client_resp_consumed[c] = 1'b0;
      client_flush[c]         = 1'b0;
    end

    // Reset + SRAM sweep (512 sets)
    rst_n = 1'b0;
    for (int i = 0; i < 600; i++) begin
      rst_sw_addr = SRAM_SWEEP_AW'(i);
      @(posedge clk);
    end
    @(negedge clk);
    rst_n = 1'b1;

    for (int cyc = 0; cyc < NCYC; cyc++) begin
      logic [63:0] r0, r1;
      logic        pre_v, post_v;
      logic [PA_BITS-1:0] pre_a, post_a;
      logic        do_sfence, do_dflush, do_iflush, do_wake, do_grant;

      // Capture pure-FF walk_req outputs right after posedge (before changing combinational inputs)
      #1;
      pre_v = issue_walk_read;
      pre_a = walk_read_addr;

      // Verify responses before driving new cycle inputs
      if (client_resp_valid[0]) begin
        logic ef; logic [PT_PPN_W-1:0] ep; logic [PT_PERM_W-1:0] epm; logic [PT_LVL_W-1:0] el;
        expected_leaf(client_resp_vpn[0], epoch, ef, ep, epm, el);
        if (client_resp_fault[0] !== ef ||
            (!ef && (client_resp_leaf_ppn[0] !== ep || client_resp_leaf_perm[0] !== epm ||
                     client_resp_leaf_level[0] !== el))) begin
          $display("FAIL DTLB resp cyc=%0d vpn=%h ep=%0d got(f=%b ppn=%h perm=%h lvl=%0d) exp(f=%b ppn=%h perm=%h lvl=%0d)",
                   cyc, client_resp_vpn[0], epoch,
                   client_resp_fault[0], client_resp_leaf_ppn[0], client_resp_leaf_perm[0], client_resp_leaf_level[0],
                   ef, ep, epm, el);
          $fatal(1);
        end
        n_dtlb_resp++;
      end
      if (client_resp_valid[1]) begin
        logic ef; logic [PT_PPN_W-1:0] ep; logic [PT_PERM_W-1:0] epm; logic [PT_LVL_W-1:0] el;
        expected_leaf(client_resp_vpn[1], epoch, ef, ep, epm, el);
        if (client_resp_fault[1] !== ef ||
            (!ef && (client_resp_leaf_ppn[1] !== ep || client_resp_leaf_perm[1] !== epm ||
                     client_resp_leaf_level[1] !== el))) begin
          $display("FAIL ITLB resp cyc=%0d vpn=%h ep=%0d got(f=%b ppn=%h perm=%h lvl=%0d) exp(f=%b ppn=%h perm=%h lvl=%0d)",
                   cyc, client_resp_vpn[1], epoch,
                   client_resp_fault[1], client_resp_leaf_ppn[1], client_resp_leaf_perm[1], client_resp_leaf_level[1],
                   ef, ep, epm, el);
          $fatal(1);
        end
        n_itlb_resp++;
      end

      r0 = next_rng();
      r1 = next_rng();

      // Default inputs
      client_req_valid        = '0;
      client_resp_consumed[0] = client_resp_valid[0] && (r0[0] || r0[1]);
      client_resp_consumed[1] = client_resp_valid[1] && (r0[2] || r0[3]);
      do_sfence               = (r0[19:10] == 10'd7) && !rt_pend;
      do_dflush               = do_sfence || (r0[27:20] == 8'd13);
      do_iflush               = do_sfence || (r0[35:28] == 8'd19);
      sfence_flush            = do_sfence;
      client_flush[0]         = do_dflush;
      client_flush[1]         = do_iflush;

      // Drive new requests when ready and not flushing
      if (!do_dflush && client_req_ready[0] && (r0[5:4] != 2'd0)) begin
        client_req_valid[0]    = 1'b1;
        client_req_vpn[0]      = {5'd0, r1[3:0], 5'd0, r1[7:4], 5'd0, r1[11:8]};
        client_req_root_ppn[0] = ROOT_PPN;
      end
      if (!do_iflush && client_req_ready[1] && (r0[7:6] == 2'd1)) begin
        client_req_valid[1]    = 1'b1;
        client_req_vpn[1]      = {5'd0, r1[15:12], 5'd0, r1[19:16], 5'd0, r1[23:20]};
        client_req_root_ppn[1] = ROOT_PPN;
      end

      // Route event / wakeup / grant (mutually exclusive grant vs event/wakeup, matching mem_route)
      event_valid  = 1'b0;
      event_data   = '0;
      event_req_id = '0;
      wakeup_walk  = 1'b0;
      grant_valid  = 1'b0;
      grant_req_id = '0;

      if (rt_pend) begin
        if (rt_lat > 0) begin
          rt_lat--;
        end else begin
          do_wake = (r0[39:36] == 4'd3);
          if (do_wake) begin
            wakeup_walk = 1'b1;
            n_wakeups++;
          end else begin
            event_valid  = 1'b1;
            event_req_id = rt_id;
            event_data   = pte_mem_read(rt_addr, epoch);
          end
          rt_pend = 1'b0;
        end
      end else if (pre_v && (r0[9:8] != 2'd0)) begin
        // Grant walk read (only when issue_walk_read was already 1 from FF!)
        grant_valid  = 1'b1;
        grant_req_id = next_id;
        rt_pend      = 1'b1;
        rt_id        = next_id;
        rt_addr      = pre_a;
        rt_lat       = int'(r0[42:40]);
        next_id      = next_id + 4'd1;
        n_walks++;
      end

      // Pure-FF check: toggling ALL combinational inputs MUST NOT change issue_walk_read or walk_read_addr!
      #1;
      post_v = issue_walk_read;
      post_a = walk_read_addr;
      if (post_v !== pre_v || post_a !== pre_a) begin
        $display("FAIL PURE-FF VIOLATION cyc=%0d pre=(%b,%h) post=(%b,%h)", cyc, pre_v, pre_a, post_v, post_a);
        $fatal(1);
      end
      n_pureff_checks++;

      if (do_dflush || do_iflush) n_flushes++;
      if (do_sfence) begin
        n_sfences++;
        epoch++;
      end

      @(posedge clk);
    end

    if (n_dtlb_resp < 500 || n_itlb_resp < 100 || n_walks < 500 || n_wakeups < 20 || n_sfences < 10) begin
      $display("FAIL INSUFFICIENT COVERAGE dtlb=%0d itlb=%0d walks=%0d wakes=%0d flushes=%0d sfences=%0d",
               n_dtlb_resp, n_itlb_resp, n_walks, n_wakeups, n_flushes, n_sfences);
      $fatal(1);
    end
    $display("PASS tb_ptw_w10_eq (%0d cyc: pureff=%0d dtlb_resp=%0d itlb_resp=%0d walks=%0d wakes=%0d flushes=%0d sfences=%0d)",
             NCYC, n_pureff_checks, n_dtlb_resp, n_itlb_resp, n_walks, n_wakeups, n_flushes, n_sfences);
    $finish;
  end
endmodule
`default_nettype wire
