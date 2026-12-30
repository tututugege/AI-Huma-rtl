`default_nettype none
// Cycle-exact & bit-exact unit equivalence testbench for Wave 10 H4b l2_pfq.sv vs frozen eee98e6 ref_l2_pfq.
// Tests N=8/NCAND=1 (BOP), N=16/NCAND=1 (Bingo), and N=8/NCAND=3 (multi-candidate) over NCYC cycles.
module tb_l2_pfq_eq;
  parameter int NCYC = 100000;
  localparam int W = 30;

  logic clk = 1'b0;
  logic rst_n = 1'b0;
  always #5 clk = ~clk;

  // Instance 1: N=8, NCAND=1 (BOP)
  logic         pop8, push8;
  logic [W-1:0] cand8 [1];
  logic         ref_e8, dut_e8;
  logic [W-1:0] ref_h8, dut_h8;
  ref_l2_pfq #(.N(8), .NCAND(1), .W(W)) u_ref8 (
    .clk, .rst_n, .pop(pop8), .push_v(push8), .cand_line(cand8), .cand_sel(1'b0),
    .empty(ref_e8), .head(ref_h8)
  );
  l2_pfq #(.N(8), .NCAND(1), .W(W)) u_dut8 (
    .clk, .rst_n, .pop(pop8), .push_v(push8), .cand_line(cand8), .cand_sel(1'b0),
    .empty(dut_e8), .head(dut_h8), .near_full()
  );

  // Instance 2: N=16, NCAND=1 (Bingo)
  logic         pop16, push16;
  logic [W-1:0] cand16 [1];
  logic         ref_e16, dut_e16;
  logic [W-1:0] ref_h16, dut_h16;
  ref_l2_pfq #(.N(16), .NCAND(1), .W(W)) u_ref16 (
    .clk, .rst_n, .pop(pop16), .push_v(push16), .cand_line(cand16), .cand_sel(1'b0),
    .empty(ref_e16), .head(ref_h16)
  );
  l2_pfq #(.N(16), .NCAND(1), .W(W)) u_dut16 (
    .clk, .rst_n, .pop(pop16), .push_v(push16), .cand_line(cand16), .cand_sel(1'b0),
    .empty(dut_e16), .head(dut_h16), .near_full()
  );

  // Instance 3: N=8, NCAND=3 (general multi-candidate)
  logic         pop3, push3;
  logic [W-1:0] cand3 [3];
  logic [1:0]   sel3;
  logic         ref_e3, dut_e3;
  logic [W-1:0] ref_h3, dut_h3;
  ref_l2_pfq #(.N(8), .NCAND(3), .W(W)) u_ref3 (
    .clk, .rst_n, .pop(pop3), .push_v(push3), .cand_line(cand3), .cand_sel(sel3),
    .empty(ref_e3), .head(ref_h3)
  );
  l2_pfq #(.N(8), .NCAND(3), .W(W)) u_dut3 (
    .clk, .rst_n, .pop(pop3), .push_v(push3), .cand_line(cand3), .cand_sel(sel3),
    .empty(dut_e3), .head(dut_h3), .near_full()
  );

  logic [63:0] rng = 64'hCAFE_BABE_1234_5678;
  function automatic logic [63:0] next_rng();
    logic [63:0] x;
    x = rng;
    x ^= x << 13;
    x ^= x >> 7;
    x ^= x << 17;
    rng = x;
    return x;
  endfunction

  int n_pop8 = 0, n_pop16 = 0, n_dup_head_pop = 0, n_full_drop = 0;

  initial begin
    pop8 = 1'b0; push8 = 1'b0; cand8[0] = '0;
    pop16 = 1'b0; push16 = 1'b0; cand16[0] = '0;
    pop3 = 1'b0; push3 = 1'b0; cand3[0] = '0; cand3[1] = '0; cand3[2] = '0; sel3 = 2'd0;

    rst_n = 1'b0;
    repeat (4) @(posedge clk);
    @(negedge clk);
    rst_n = 1'b1;

    for (int cyc = 0; cyc < NCYC; cyc++) begin
      logic [63:0] r0, r1;
      @(negedge clk);
      r0 = next_rng();
      r1 = next_rng();

      // Phase-modulated traffic to hit empty, 1-entry, full+drop-oldest, full+pop+push, dup-at-head+pop!
      if (cyc[6:4] == 3'd0) begin
        // Burst fill (no pop) -> hits full & drop-oldest!
        pop8  = 1'b0;
        pop16 = 1'b0;
        pop3  = 1'b0;
        push8 = 1'b1;
        push16= 1'b1;
        push3 = 1'b1;
      end else if (cyc[6:4] == 3'd1) begin
        // Burst drain -> hits 1-entry -> empty
        pop8  = !ref_e8;
        pop16 = !ref_e16;
        pop3  = !ref_e3;
        push8 = r0[0] && r0[1];
        push16= r0[2] && r0[3];
        push3 = r0[4] && r0[5];
      end else if (cyc[6:4] == 3'd2) begin
        // Targeted dup-at-head + simultaneous pop (tests ~head_oh_q mask!)
        pop8  = !ref_e8  && r0[0];
        pop16 = !ref_e16 && r0[1];
        pop3  = !ref_e3  && r0[2];
        push8 = 1'b1;
        push16= 1'b1;
        push3 = 1'b1;
      end else begin
        // General random
        pop8  = !ref_e8  && r0[0];
        pop16 = !ref_e16 && r0[1];
        pop3  = !ref_e3  && r0[2];
        push8 = r0[3];
        push16= r0[4];
        push3 = r0[5];
      end

      // Mix small working set (heavy dedup) + exact head value (tests head-dup-on-pop!) + wide PA36 lines
      if (cyc[6:4] == 3'd2 && !ref_e8 && r0[6]) begin
        cand8[0] = ref_h8;
        if (pop8) n_dup_head_pop++;
      end else begin
        cand8[0] = {26'h0200_000, r0[11:8]};
      end

      if (cyc[6:4] == 3'd2 && !ref_e16 && r0[7]) begin
        cand16[0] = ref_h16;
      end else begin
        cand16[0] = {25'h0100_000, r0[16:12]};
      end

      cand3[0] = (!ref_e3 && r1[0]) ? ref_h3 : {26'h0200_000, r1[4:1]};
      cand3[1] = {26'h0200_000, r1[8:5]};
      cand3[2] = {26'h0200_000, r1[12:9]};
      sel3     = (r1[14:13] == 2'd3) ? 2'd2 : r1[14:13];

      #1;
      if (dut_e8 !== ref_e8 || (!ref_e8 && (dut_h8 !== ref_h8))) begin
        $display("MISMATCH tb_l2_pfq_eq N=8 cyc=%0d: empty=%b/%b head=%h/%h",
                 cyc, dut_e8, ref_e8, dut_h8, ref_h8);
        $fatal(1);
      end
      if (dut_e16 !== ref_e16 || (!ref_e16 && (dut_h16 !== ref_h16))) begin
        $display("MISMATCH tb_l2_pfq_eq N=16 cyc=%0d: empty=%b/%b head=%h/%h",
                 cyc, dut_e16, ref_e16, dut_h16, ref_h16);
        $fatal(1);
      end
      if (dut_e3 !== ref_e3 || (!ref_e3 && (dut_h3 !== ref_h3))) begin
        $display("MISMATCH tb_l2_pfq_eq NCAND=3 cyc=%0d: empty=%b/%b head=%h/%h",
                 cyc, dut_e3, ref_e3, dut_h3, ref_h3);
        $fatal(1);
      end

      if (pop8) n_pop8++;
      if (pop16) n_pop16++;
      if (!pop8 && push8 && !ref_e8) n_full_drop++;

      @(posedge clk);
    end

    $display("PASS tb_l2_pfq_eq: %0d cyc x 3 configs (N=8, N=16, NCAND=3), 0 mismatches (pop8=%0d pop16=%0d dup_head_pop=%0d)",
             NCYC, n_pop8, n_pop16, n_dup_head_pop);
    $finish;
  end
endmodule
`default_nettype wire
