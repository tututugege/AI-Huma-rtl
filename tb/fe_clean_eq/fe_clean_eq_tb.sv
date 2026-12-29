`default_nettype none
// Permanent combinational equivalence testbench for front-end parallel refactors:
//   - front_head_fix 4-round Kogge-Stone start_a/start_b scan vs serial RVC chain across all 65,536 patterns
module fe_clean_eq_tb;

  function automatic logic [15:0] scan_starts_ks(input logic [15:0] gen, input logic [15:0] vmask);
    logic [15:0] h0, p0, h1, p1, h2, p2, h3, p3, h4, p4, out;
    for (int i = 0; i < 16; i++) begin h0[i] = gen[i]; p0[i] = 1'(i & 1); end
    for (int i = 0; i < 16; i++) begin
      h1[i] = (i >= 1) ? (h0[i] || h0[i - 1]) : h0[i];
      p1[i] = (i >= 1) ? (h0[i] ? p0[i] : p0[i - 1]) : p0[i];
    end
    for (int i = 0; i < 16; i++) begin
      h2[i] = (i >= 2) ? (h1[i] || h1[i - 2]) : h1[i];
      p2[i] = (i >= 2) ? (h1[i] ? p1[i] : p1[i - 2]) : p1[i];
    end
    for (int i = 0; i < 16; i++) begin
      h3[i] = (i >= 4) ? (h2[i] || h2[i - 4]) : h2[i];
      p3[i] = (i >= 4) ? (h2[i] ? p2[i] : p2[i - 4]) : p2[i];
    end
    for (int i = 0; i < 16; i++) begin
      h4[i] = (i >= 8) ? (h3[i] || h3[i - 8]) : h3[i];
      p4[i] = (i >= 8) ? (h3[i] ? p3[i] : p3[i - 8]) : p3[i];
      out[i] = vmask[i] && h4[i] && (p4[i] == 1'(i & 1));
    end
    return out;
  endfunction

  int errs;

  initial begin
    errs = 0;

    // Exhaustive 65,536 RVC patterns x boundary positions for Kogge-Stone scan_starts
    for (int pat = 0; pat < 65536; pat++) begin
      logic [15:0] rvc, vmask, bnd, ga, gb, ks_a, ks_b, ref_a, ref_b;
      int vlen, bpos;
      rvc   = 16'(pat);
      vlen  = (pat % 16) + 1;
      bpos  = (pat / 16) % 16;
      vmask = (vlen == 16) ? 16'hffff : ((16'd1 << vlen) - 16'd1);
      bnd   = (bpos > 0) ? (16'd1 << bpos) : 16'd0;

      ga[0] = 1'b1; gb[0] = 1'b0;
      for (int i = 1; i < 16; i++) begin
        ga[i] = bnd[i] || rvc[i - 1];
        gb[i] = (i == 1) ? 1'b1 : (bnd[i] || rvc[i - 1]);
      end
      ks_a = scan_starts_ks(ga, vmask);
      ks_b = scan_starts_ks(gb, vmask);

      ref_a = '0; ref_b = '0;
      ref_a[0] = vmask[0];
      ref_b[0] = 1'b0;
      for (int i = 1; i < 16; i++) begin
        ref_a[i] = vmask[i] && (bnd[i] ? 1'b1 : (!ref_a[i - 1] || rvc[i - 1]));
        ref_b[i] = vmask[i] && ((i == 1 || bnd[i]) ? 1'b1 : (!ref_b[i - 1] || rvc[i - 1]));
      end
      if (ks_a !== ref_a || ks_b !== ref_b) begin
        $display("FAIL KS pat=%h vlen=%0d bpos=%0d ks_a=%h ref_a=%h ks_b=%h ref_b=%h",
                 pat, vlen, bpos, ks_a, ref_a, ks_b, ref_b);
        errs++;
        if (errs > 10) $fatal(1, "Too many KS errors");
      end
    end

    if (errs == 0) $display("FE_CLEAN_EQ PASS (65536 KS patterns, 0 errs)");
    else           $fatal(1, "FE_CLEAN_EQ FAIL errs=%0d", errs);
    $finish;
  end
endmodule
`default_nettype wire
