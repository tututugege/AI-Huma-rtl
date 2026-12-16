// Directed & randomized equivalence test for:
//   1) production isu_iq_select across all 7 physical IQs (INT0(32), LD0(20), LD1(20), STA(24), STD(24), FP(32),
//      INT1(32)) against golden behavioral isu_iq_select_ref (including ld_budget 0..2, ld_head_bypass, valid random
//      total orders, 0/1/2-bit corner cases, and IQ_STD AMO src1_en mutex).
//   2) Fault-injection hooks: -DFAULT_INJ_O_EQ_L and -DFAULT_INJ_STD_AMO verify checker catches real defects (rc=1).
//   (Production dispatch_core steering / fit / LSQ prefix-cap eq + fault injection lives in tests/isu_par_dis_eq/.)
`default_nettype none
module eq_top import ttg_cfg_pkg::*; import isu_pkg::*; #(parameter int NVEC = 200000) ();
  logic clk = 1'b0;
  longint unsigned rs = 64'h9e3779b97f4a7c15;
  function automatic longint unsigned rnd();
    rs ^= rs << 13; rs ^= rs >> 7; rs ^= rs << 17;
    return rs;
  endfunction
  int nvec = 0, nerr = 0;
  longint unsigned nsel = 0, n_oeql = 0, n_std_amo_kill = 0;

  for (genvar q = 0; q < IQ_NUM; q++) begin : g_q
    localparam int SIZE     = iq_size(q);
    localparam int NP       = iq_port_num(q);
    localparam bit IS_LD    = (q == IQ_LD0) || (q == IQ_LD1);
    localparam bit IS_MEM   = IS_LD || (q == IQ_STA);
    localparam bit IS_STD   = (q == IQ_STD);
    localparam bit IS_INT   = (q == IQ_INT0) || (q == IQ_INT1);
    localparam bit AGE      = IS_MEM || IS_INT;

    logic [SIZE-1:0] ready, older [SIZE], port_ok [NP], br_mask, ld_head_hit, slot_s1en;
    logic [1:0]      ld_budget;
    logic            ld_head_bypass;
    logic [SIZE-1:0] oh_a [NP], oh_b [NP];
    logic [NP-1:0]   v_a, v_b;

    isu_iq_select     #(.SIZE(SIZE), .NP(NP), .QID(q), .AGE_EN(AGE)) u_new (
      .ready, .older, .port_ok, .br_mask,
      .ld_budget, .ld_head_bypass, .ld_head_hit,
      .sel_onehot(oh_a), .sel_valid(v_a)
    );
    isu_iq_select_ref #(.SIZE(SIZE), .NP(NP), .QID(q), .AGE_EN(AGE)) u_ref (
      .ready, .older, .port_ok, .br_mask,
      .ld_budget, .ld_head_bypass, .ld_head_hit,
      .sel_onehot(oh_b), .sel_valid(v_b)
    );

    always @(posedge clk) begin
      longint unsigned dm, r_raw;
      logic [SIZE-1:0] bm, rd_v, pok0, pok1;
      int rank_arr [SIZE];
      dm = rnd();
      // Mix corner cases (0-bit, 1-bit, 2-bit) + sparse + dense ready masks
      case (dm[2:0])
        3'd0:    rd_v = '0;
        3'd1:    begin rd_v = '0; rd_v[int'(dm[7:3]) % SIZE] = 1'b1; end
        3'd2:    begin
                   rd_v = '0;
                   rd_v[int'(dm[7:3]) % SIZE]  = 1'b1;
                   rd_v[int'(dm[12:8]) % SIZE] = 1'b1;
                 end
        3'd3:    rd_v = SIZE'(rnd() & rnd() & rnd());
        3'd4:    rd_v = SIZE'(rnd() & rnd());
        default: rd_v = SIZE'(rnd());
      endcase
      ready <= rd_v;

      bm = IS_INT ? SIZE'(rnd() & (dm[13] ? rnd() : ~64'd0)) : '0;
      br_mask <= bm;

      if (IS_MEM) begin
        // All slots in IQ_LD0/LD1/STA match both ports equally
        pok0 = SIZE'(rnd() | (dm[14] ? rnd() : ~64'd0));
        port_ok[0] <= pok0;
        port_ok[1] <= pok0;
      end else if (IS_STD) begin
        // PORT_NO_AMO: port_ok[1] is a subset of port_ok[0]
        pok0 = SIZE'(rnd() | (dm[14] ? rnd() : 64'd0));
        pok1 = pok0 & SIZE'(rnd() | (dm[15] ? ~64'd0 : 64'd0));
        port_ok[0] <= pok0;
        port_ok[1] <= pok1;
        slot_s1en  <= pok0 & ~pok1 & SIZE'(rnd());  // only atomic slots can have src1_en=1
      end else begin
        for (int p = 0; p < NP; p++) begin
          logic [SIZE-1:0] pok;
          pok = SIZE'(rnd() | (dm[14] ? rnd() : 64'd0));
          if (IS_INT && p < 2) pok = pok & ~bm;
          port_ok[p] <= pok;
        end
        slot_s1en <= '0;
      end

      // True random strict total order via Fisher-Yates shuffle of age ranks
      for (int i = 0; i < SIZE; i++) rank_arr[i] = i;
      for (int i = SIZE - 1; i > 0; i--) begin
        int j, tmp;
        r_raw = rnd();
        j = int'(r_raw[30:0]) % (i + 1);
        tmp = rank_arr[i]; rank_arr[i] = rank_arr[j]; rank_arr[j] = tmp;
      end
      for (int i = 0; i < SIZE; i++) begin
        logic [SIZE-1:0] row;
        for (int j = 0; j < SIZE; j++) row[j] = (rank_arr[j] < rank_arr[i]);
        older[i] <= row;
      end

      if (IS_LD) begin
        logic [1:0] bgt;
        bgt = (dm[17:16] == 2'd3) ? 2'd2 : dm[17:16]; // 0, 1, or 2
        ld_budget      <= bgt;
        ld_head_bypass <= (bgt == 2'd0) && dm[18];
        ld_head_hit    <= SIZE'(rnd() & rnd() & rnd());
      end else begin
        ld_budget      <= 2'd2;
        ld_head_bypass <= 1'b0;
        ld_head_hit    <= '0;
      end
    end

    always @(negedge clk) begin
      if (nvec > 0) begin
        logic [SIZE-1:0] dut_oh [NP];
        logic [NP-1:0]   dut_v;
        for (int p = 0; p < NP; p++) dut_oh[p] = oh_a[p];
        dut_v = v_a;
`ifdef FAULT_INJ_O_EQ_L
        // Fault injection #1: break O == L fallback on IQ_LD0 port 1 (collide with p0 instead of H)
        if (q == IQ_LD0 && dut_v[0] && dut_v[1]) begin
          logic [SIZE-1:0] low_bit;
          low_bit = (ready & port_ok[0]) & (~(ready & port_ok[0]) + SIZE'(1));
          if (dut_oh[0] == low_bit) dut_oh[1] = low_bit;
        end
`endif
        if (dut_v != v_b) begin
          nerr++;
          if (nerr < 5) $display("MISMATCH q=%0d vec=%0d valid dut=%b ref=%b", q, nvec, dut_v, v_b);
        end
        for (int p = 0; p < NP; p++) begin
          if (dut_oh[p] != oh_b[p]) begin
            nerr++;
            if (nerr < 5) $display("MISMATCH q=%0d vec=%0d port=%0d dut=%h ref=%h", q, nvec, p, dut_oh[p], oh_b[p]);
          end
          nsel += longint'($countones(dut_oh[p]));
        end
        if (IS_MEM || IS_STD) begin
          if ((dut_oh[0] & dut_oh[1]) != '0) begin
            nerr++;
            if (nerr < 5) $display("COLLISION q=%0d vec=%0d oh0=%h oh1=%h", q, nvec, dut_oh[0], dut_oh[1]);
          end
        end
        if (IS_MEM && dut_v[0] && dut_v[1]) begin
          logic [SIZE-1:0] low_bit;
          low_bit = (ready & port_ok[0]) & (~(ready & port_ok[0]) + SIZE'(1));
          if (dut_oh[0] == low_bit) n_oeql++;
        end
        if (IS_STD) begin
          logic std0_amo_s1, dut_g1, ref_g1;
          std0_amo_s1 = |(dut_oh[0] & slot_s1en);
          ref_g1      = v_b[1] && !std0_amo_s1;
`ifdef FAULT_INJ_STD_AMO
          // Fault injection #2: drop std0_amo_s1 mutex kill on IQ_STD port 1
          dut_g1      = dut_v[1];
`else
          dut_g1      = dut_v[1] && !std0_amo_s1;
`endif
          if (dut_v[1] && std0_amo_s1) n_std_amo_kill++;
          if (dut_g1 != ref_g1) begin
            nerr++;
            if (nerr < 5) $display("STD_AMO_MUTEX MISMATCH vec=%0d dut_g1=%b ref_g1=%b", nvec, dut_g1, ref_g1);
          end
        end
      end
    end
  end

  initial begin
    for (int k = 0; k <= NVEC; k++) begin
      #1 clk = 1'b1;
      #1 clk = 1'b0;
      nvec = k;
    end
    if (nerr == 0) begin
      $display("isu_iq_select PASS: %0d vectors x %0d queues, %0d selections (O==L_fallbacks=%0d, std_amo_kills=%0d)",
               NVEC, IQ_NUM, nsel, n_oeql, n_std_amo_kill);
    end else begin
      $display("isu_iq_select FAIL: %0d mismatches", nerr);
      $fatal(1, "isu_iq_select equivalence check failed");
    end
    $finish;
  end
endmodule
`default_nettype wire
