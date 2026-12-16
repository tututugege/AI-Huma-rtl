// Side-by-side cycle-exact & bit-exact equivalence test: golden 5f18feb ref_fp_div_core vs refactored fp_div_core.
// Drives both cores with identical accept/run/cancel/back-to-back handshakes across normal, subnormal, extreme
// exponent, tie-to-even/tininess rounding, NaN/Inf/0, unboxed S, illegal opcodes, and mid-flight flush/cancel.
`default_nettype none
module eq_top
  import ttg_cfg_pkg::*;
  import fp_arith_pkg::*;
#(
  parameter int NOPS = 40000
);

  logic        clk;
  logic        rst_n;
  logic        accept, run;
  logic [2:0]  func3, frm;
  logic [31:0] imm;
  logic [63:0] fsrc1, fsrc2;

  logic [63:0] r_res, d_res;
  logic [4:0]  r_flg, d_flg;
  logic        r_ill, d_ill;

  ref_fp_div_core u_ref (
    .clk, .rst_n, .accept, .run, .func3, .imm, .fsrc1, .fsrc2, .frm,
    .result(r_res), .fflags(r_flg), .illegal(r_ill)
  );

  fp_div_core u_dut (
    .clk, .rst_n, .accept, .run, .func3, .imm, .fsrc1, .fsrc2, .frm,
    .result(d_res), .fflags(d_flg), .illegal(d_ill)
  );

  initial begin
    clk = 1'b0;
    forever #5 clk = ~clk;
  end

  logic [63:0] rng;
  function automatic logic [63:0] next_rng();
    logic [63:0] x;
    x = rng;
    x ^= x >> 12;
    x ^= x << 25;
    x ^= x >> 27;
    rng = x;
    return x * 64'h2545F4914F6CDD1D;
  endfunction

  localparam int NC64 = 24;
  localparam logic [63:0] C64 [NC64] = '{
    64'h0000_0000_0000_0000, 64'h8000_0000_0000_0000, // +0, -0
    64'h0000_0000_0000_0001, 64'h8000_0000_0000_0001, // min subnormal
    64'h0000_0000_0000_0003, 64'h0000_0001_0000_0001, // low subnormals
    64'h0008_0000_0000_0000, 64'h000f_ffff_ffff_ffff, // mid/max subnormal
    64'h800f_ffff_ffff_ffff, 64'h0010_0000_0000_0000, // -max subnormal, min normal
    64'h0010_0000_0000_0001, 64'h001f_ffff_ffff_ffff, // near min normal
    64'h3fe0_0000_0000_0000, 64'h3ff0_0000_0000_0000, // 0.5, 1.0
    64'h3ff0_0000_0000_0001, 64'h3ff8_0000_0000_0000, // 1+ulp, 1.5
    64'h4000_0000_0000_0000, 64'h4008_0000_0000_0000, // 2.0, 3.0
    64'h7fef_ffff_ffff_ffff, 64'hffef_ffff_ffff_ffff, // max finite
    64'h7ff0_0000_0000_0000, 64'hfff0_0000_0000_0000, // +inf, -inf
    64'h7ff0_0000_0000_0001, 64'h7ff8_0000_0000_0001  // sNaN, qNaN
  };

  localparam int NC32 = 20;
  localparam logic [31:0] C32 [NC32] = '{
    32'h0000_0000, 32'h8000_0000, // +0, -0
    32'h0000_0001, 32'h8000_0001, // min subnormal
    32'h0000_0007, 32'h0040_0000, // subnormals
    32'h007f_ffff, 32'h807f_ffff, // max subnormal
    32'h0080_0000, 32'h0080_0001, // min normal
    32'h3f00_0000, 32'h3f80_0000, // 0.5, 1.0
    32'h3f80_0001, 32'h4000_0000, // 1+ulp, 2.0
    32'h4040_0000, 32'h7f7f_ffff, // 3.0, max finite
    32'h7f80_0000, 32'hff80_0000, // +inf, -inf
    32'h7f80_0001, 32'h7fc0_0001  // sNaN, qNaN
  };

  function automatic logic [63:0] gen_fp(input logic is_d);
    logic [63:0] r;
    r = next_rng();
    if (is_d) begin
      if (r[2:0] == 3'd0) return C64[int'(r[15:8]) % NC64];
      if (r[2:0] == 3'd1) begin
        // Stress subnormal operands heavily (all lz 0..51)
        int sh = int'(r[13:8]) % 52;
        logic [51:0] m = (52'd1 << sh) | (next_rng()[51:0] & ((52'd1 << sh) - 52'd1));
        return {r[63], 11'd0, m};
      end
      if (r[2:0] == 3'd2) begin
        // Stress tininess / overflow boundary exponents
        logic [10:0] e = r[3] ? (11'd1 + {6'd0, r[12:8]}) : (11'd2046 - {6'd0, r[12:8]});
        return {r[63], e, next_rng()[51:0]};
      end
      return next_rng();
    end else begin
      logic [31:0] v;
      if (r[2:0] == 3'd0)      v = C32[int'(r[15:8]) % NC32];
      else if (r[2:0] == 3'd1) begin
        int sh = int'(r[12:8]) % 23;
        logic [22:0] m = (23'd1 << sh) | (next_rng()[22:0] & ((23'd1 << sh) - 23'd1));
        v = {r[63], 8'd0, m};
      end else begin
        v = next_rng()[31:0];
      end
      // 10% unboxed NaN-box test
      return (r[7:4] == 4'hF) ? {next_rng()[31:0], v} : {32'hffff_ffff, v};
    end
  endfunction

  int n_checked, n_aborted, n_subnorm, n_fdiv_s, n_fsqrt_s, n_fdiv_d, n_fsqrt_d;

  task automatic run_one(
    input logic        is_sq,
    input logic [1:0]  fmt,
    input logic [4:0]  rs2,
    input logic [2:0]  f3,
    input logic [2:0]  rm_dyn,
    input logic [63:0] a,
    input logic [63:0] b,
    input int          abort_after  // 0 = run to completion; >0 = abort after K run cycles
  );
    int lat;
    logic [4:0] f5;
    f5  = is_sq ? 5'h0b : 5'h03;
    lat = is_sq ? ((fmt == 2'd1) ? FP_FSQRT_D_LAT : FP_FSQRT_S_LAT)
                : ((fmt == 2'd1) ? FP_FDIV_D_LAT  : FP_FDIV_S_LAT);

    @(negedge clk);
    func3  = f3;
    frm    = rm_dyn;
    imm    = {20'd0, f5, fmt, rs2};
    fsrc1  = a;
    fsrc2  = b;
    accept = 1'b1;
    run    = 1'b0;
    @(posedge clk);

    // Clear inputs after accept to ensure core doesn't combinational-depend on live inputs during run
    for (int c = 1; c < lat; c++) begin
      @(negedge clk);
      accept = 1'b0;
      run    = 1'b1;
      func3  = 3'd0;
      frm    = 3'd0;
      imm    = 32'd0;
      fsrc1  = 64'hdead_beef_cafe_babe;
      fsrc2  = 64'hbaad_f00d_1234_5678;
      @(posedge clk);
      if (abort_after > 0 && c == abort_after) begin
        n_aborted++;
        return; // Immediately follow with next accept (back-to-back flush/cancel test!)
      end
    end

    // Completion cycle: run=0, sample outputs (exact same timing as fp_div_unit & fp_synth_check)
    @(negedge clk);
    accept = 1'b0;
    run    = 1'b0;
    #1;
    if (r_ill !== d_ill || (!r_ill && (r_res !== d_res || r_flg !== d_flg))) begin
      $display("FAIL fp_div_0cyc_eq op#%0d is_sq=%b fmt=%0d rs2=%0d f3=%0d frm=%0d a=%016h b=%016h",
               n_checked, is_sq, fmt, rs2, f3, rm_dyn, a, b);
      $display("  ref: res=%016h flg=%05b ill=%b", r_res, r_flg, r_ill);
      $display("  dut: res=%016h flg=%05b ill=%b", d_res, d_flg, d_ill);
      $fatal(1, "fp_div_0cyc_eq MISMATCH");
    end
    n_checked++;
    if (fmt == 2'd1) begin
      if (is_sq) n_fsqrt_d++; else n_fdiv_d++;
      if ((a[62:52] == 11'd0 && a[51:0] != 0) || (!is_sq && b[62:52] == 11'd0 && b[51:0] != 0)) n_subnorm++;
    end else if (fmt == 2'd0) begin
      if (is_sq) n_fsqrt_s++; else n_fdiv_s++;
      if ((a[30:23] == 8'd0 && a[22:0] != 0) || (!is_sq && b[30:23] == 8'd0 && b[22:0] != 0)) n_subnorm++;
    end
  endtask

  initial begin
    rng       = 64'hfeed_face_cafe_0123;
    n_checked = 0;
    n_aborted = 0;
    n_subnorm = 0;
    n_fdiv_s  = 0;
    n_fsqrt_s = 0;
    n_fdiv_d  = 0;
    n_fsqrt_d = 0;
    rst_n     = 1'b0;
    accept = 1'b0;
    run    = 1'b0;
    func3  = 3'd0;
    frm    = 3'd0;
    imm    = 32'd0;
    fsrc1  = 64'd0;
    fsrc2  = 64'd0;

    repeat (3) begin
      @(negedge clk);
      @(posedge clk);
    end
    rst_n = 1'b1;

    // 1. Exhaustive directed matrix over C64 x C64 for fdiv.d / fsqrt.d (all 5 RMs)
    for (int ia = 0; ia < NC64; ia++) begin
      for (int rm = 0; rm < 5; rm++) begin
        run_one(1'b1, 2'd1, 5'd0, 3'(rm), 3'd0, C64[ia], 64'd0, 0);
      end
      for (int ib = 0; ib < NC64; ib++) begin
        run_one(1'b0, 2'd1, 5'd0, 3'((ia + ib) % 5), 3'd0, C64[ia], C64[ib], 0);
      end
    end

    // 2. Exhaustive directed matrix over C32 x C32 for fdiv.s / fsqrt.s (all 5 RMs)
    for (int ia = 0; ia < NC32; ia++) begin
      for (int rm = 0; rm < 5; rm++) begin
        run_one(1'b1, 2'd0, 5'd0, 3'(rm), 3'd0, {32'hffff_ffff, C32[ia]}, 64'd0, 0);
      end
      for (int ib = 0; ib < NC32; ib++) begin
        run_one(1'b0, 2'd0, 5'd0, 3'((ia + ib) % 5), 3'd0,
                {32'hffff_ffff, C32[ia]}, {32'hffff_ffff, C32[ib]}, 0);
      end
    end

    // 3. Targeted IEEE-754 sticky/exact/tininess-after-rounding edge vectors for fdiv.d
    for (int rm = 0; rm < 5; rm++) begin
      // Exact division (rem == 0 -> NX == 0)
      run_one(1'b0, 2'd1, 5'd0, 3'(rm), 3'd0, 64'h4018_0000_0000_0000, 64'h4008_0000_0000_0000, 0); // 6/3=2
      // 1-ulp above exact halfway tie (tests exact sticky bit from rem_q != 0 after 53b!)
      run_one(1'b0, 2'd1, 5'd0, 3'(rm), 3'd0, 64'h3ff0_0000_0000_0001, 64'h3ff0_0000_0000_0002, 0);
      run_one(1'b0, 2'd1, 5'd0, 3'(rm), 3'd0, 64'h3ff0_0000_0000_0003, 64'h3ff0_0000_0000_0002, 0);
      // Subnormal / subnormal -> normal near 1.0 and < 1.0
      run_one(1'b0, 2'd1, 5'd0, 3'(rm), 3'd0, 64'h0000_0000_0000_0001, 64'h000f_ffff_ffff_ffff, 0);
      run_one(1'b0, 2'd1, 5'd0, 3'(rm), 3'd0, 64'h000f_ffff_ffff_ffff, 64'h0000_0000_0000_0001, 0);
      // Tininess-after-rounding boundary (result rounds up from max subnormal to min normal!)
      run_one(1'b0, 2'd1, 5'd0, 3'(rm), 3'd0, 64'h001f_ffff_ffff_ffff, 64'h4000_0000_0000_0000, 0);
      // Mid-flight cancel right during S1 prep (abort_after=1) and mid-iteration (abort_after=5)
      run_one(1'b0, 2'd1, 5'd0, 3'(rm), 3'd0, 64'h0000_0000_0000_0007, 64'h3ff0_0000_0000_0003, 1);
      run_one(1'b1, 2'd1, 5'd0, 3'(rm), 3'd0, 64'h0000_0000_0000_0005, 64'd0, 1);
      run_one(1'b0, 2'd1, 5'd0, 3'(rm), 3'd0, 64'h3ff0_0000_0000_0001, 64'h3ff0_0000_0000_0003, 5);
    end

    // 4. Large randomized stress (with random mid-flight flushes, illegal opcodes, dynamic frm, back-to-back)
    for (int i = 0; i < NOPS; i++) begin
      automatic logic [63:0] r = next_rng();
      automatic logic        is_sq = r[0];
      automatic logic [1:0]  fmt   = (r[6:3] == 4'hF) ? r[2:1] : {1'b0, r[1]};
      automatic logic [4:0]  rs2   = (is_sq && (r[11:8] != 4'hF)) ? 5'd0 : r[16:12];
      automatic logic [2:0]  f3    = (r[19:17] == 3'd7) ? 3'd7 : ((r[23:20] == 4'hF) ? r[19:17] : 3'(int'(r[19:17]) % 5));
      automatic logic [2:0]  rm_d  = (r[27:24] == 4'hF) ? r[30:28] : 3'(int'(r[30:28]) % 5);
      automatic logic [63:0] a     = gen_fp(fmt == 2'd1);
      automatic logic [63:0] b     = gen_fp(fmt == 2'd1);
      automatic int          ab    = (r[35:32] == 4'h0) ? (1 + (int'(r[39:36]) % 8)) : 0;
      run_one(is_sq, fmt, rs2, f3, rm_d, a, b, ab);
    end

    $display("PASS fp_div_0cyc_eq: %0d ops checked, %0d mid-flight aborts, 0 mismatches (fdiv.s=%0d fsqrt.s=%0d fdiv.d=%0d fsqrt.d=%0d subnorm=%0d)",
             n_checked, n_aborted, n_fdiv_s, n_fsqrt_s, n_fdiv_d, n_fsqrt_d, n_subnorm);
    $finish;
  end

endmodule
`default_nettype wire
