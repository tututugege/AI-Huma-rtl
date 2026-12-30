// Directed + 200k randomized equivalence test for flattened ren_bank_alloc_sel.sv (Wave 12 P0-3)
// Compares all outputs (alloc_valid, prefix_ok, alloc_reg, b_need_after, rr_alu_after, rr_ld_after)
// against the exact sequential behavioral specification matching trace-model Ren::comb_rename.
`default_nettype none

module eq_top
  import ttg_cfg_pkg::*;
  import ren_pkg::*;
#(
  parameter int NVEC = 200000
);
  localparam int N     = DECODE_WIDTH;
  localparam int NBANK = PRF_BANK_NUM;
  localparam int SW    = $clog2(N + 1);
  localparam int NP_B  = PRF_NUM / NBANK;
  localparam int PW    = $clog2(NP_B) + 1;
  localparam int BW    = $clog2(N);

  logic [N-1:0]  req, is_csr_div, is_ld;
  preg_t         window       [NBANK][N];
  logic [PW-1:0] b_free_count [NBANK];
  logic [1:0]    rr_alu_in, rr_ld_in;

  logic [N-1:0]  dut_alloc_valid, dut_prefix_ok;
  preg_t         dut_alloc_reg    [N];
  logic [SW-1:0] dut_b_need_after [N][NBANK];
  logic [1:0]    dut_rr_alu_after [N];
  logic [1:0]    dut_rr_ld_after  [N];

  ren_bank_alloc_sel u_dut (
    .req          (req),
    .is_csr_div   (is_csr_div),
    .is_ld        (is_ld),
    .window       (window),
    .b_free_count (b_free_count),
    .rr_alu_in    (rr_alu_in),
    .rr_ld_in     (rr_ld_in),
    .alloc_valid  (dut_alloc_valid),
    .prefix_ok    (dut_prefix_ok),
    .alloc_reg    (dut_alloc_reg),
    .b_need_after (dut_b_need_after),
    .rr_alu_after (dut_rr_alu_after),
    .rr_ld_after  (dut_rr_ld_after)
  );

  // Golden sequential behavioral specification
  logic [N-1:0]  ref_alloc_valid, ref_prefix_ok;
  preg_t         ref_alloc_reg    [N];
  logic [SW-1:0] ref_b_need_after [N][NBANK];
  logic [1:0]    ref_rr_alu_after [N];
  logic [1:0]    ref_rr_ld_after  [N];

  always_comb begin
    logic [SW-1:0]    b_rem  [NBANK];
    logic [SW-1:0]    b_used [NBANK];
    logic [1:0]       r_alu, r_ld;
    logic             stalled;
    logic [NBANK-1:0] amask;
    logic [1:0]       start_b, pick_b, cand;
    logic             found_b;

    for (int b = 0; b < NBANK; b++) begin
      b_rem[b]  = (b_free_count[b] >= PW'(N)) ? SW'(N) : SW'(b_free_count[b][SW-1:0]);
      b_used[b] = '0;
    end
    r_alu   = rr_alu_in;
    r_ld    = rr_ld_in;
    stalled = 1'b0;
    amask   = '0;
    start_b = '0;
    pick_b  = '0;
    cand    = '0;
    found_b = 1'b0;

    for (int i = 0; i < N; i++) begin
      ref_alloc_valid[i] = 1'b0;
      ref_alloc_reg[i]   = '0;
      if (req[i]) begin
        amask   = is_csr_div[i] ? 4'b0011 : 4'b1111;
        start_b = is_ld[i] ? r_ld : r_alu;
        found_b = 1'b0;
        pick_b  = 2'd0;
        for (int k = 0; k < NBANK; k++) begin
          cand = start_b + 2'(k);
          if (!found_b && amask[cand] && (b_rem[cand] != '0)) begin
            found_b = 1'b1;
            pick_b  = cand;
          end
        end
        if (!stalled && found_b) begin
          ref_alloc_valid[i] = 1'b1;
          ref_alloc_reg[i]   = window[pick_b][b_used[pick_b][BW-1:0]];
          b_rem[pick_b]      = b_rem[pick_b] - SW'(1);
          b_used[pick_b]     = b_used[pick_b] + SW'(1);
          if (is_ld[i]) r_ld  = pick_b + 2'd1;
          else          r_alu = pick_b + 2'd1;
        end else begin
          stalled = 1'b1;
        end
      end
      ref_prefix_ok[i]    = !stalled;
      ref_rr_alu_after[i] = r_alu;
      ref_rr_ld_after[i]  = r_ld;
      for (int b = 0; b < NBANK; b++) begin
        ref_b_need_after[i][b] = b_used[b];
      end
    end
  end

  logic [63:0] rng = 64'h1234_5678_9abc_def1;
  function automatic logic [63:0] next_rng();
    logic [63:0] x;
    x = rng;
    x ^= x >> 12;
    x ^= x << 25;
    x ^= x >> 27;
    rng = x;
    return x * 64'h2545_f491_4f6c_dd1d;
  endfunction

  int mismatches = 0;
  int cov_stalls = 0, cov_csr_stall = 0, cov_low_free = 0, cov_all_ge8 = 0;

  task automatic check_vec(input int idx);
    #1;
    if (dut_alloc_valid !== ref_alloc_valid || dut_prefix_ok !== ref_prefix_ok) begin
      if (mismatches < 10)
        $display("FAIL vec=%0d req=%b csr=%b ld=%b fc={%0d,%0d,%0d,%0d} rr=(%0d,%0d) dut_av=%b ref_av=%b dut_ok=%b ref_ok=%b",
                 idx, req, is_csr_div, is_ld, b_free_count[0], b_free_count[1], b_free_count[2], b_free_count[3],
                 rr_alu_in, rr_ld_in, dut_alloc_valid, ref_alloc_valid, dut_prefix_ok, ref_prefix_ok);
      mismatches++;
    end
    for (int i = 0; i < N; i++) begin
      if (dut_alloc_reg[i] !== ref_alloc_reg[i] ||
          dut_rr_alu_after[i] !== ref_rr_alu_after[i] ||
          dut_rr_ld_after[i]  !== ref_rr_ld_after[i]) begin
        if (mismatches < 10)
          $display("FAIL vec=%0d lane=%0d reg=(%0d vs %0d) ra=(%0d vs %0d) rl=(%0d vs %0d)",
                   idx, i, dut_alloc_reg[i], ref_alloc_reg[i],
                   dut_rr_alu_after[i], ref_rr_alu_after[i], dut_rr_ld_after[i], ref_rr_ld_after[i]);
        mismatches++;
      end
      for (int b = 0; b < NBANK; b++) begin
        if (dut_b_need_after[i][b] !== ref_b_need_after[i][b]) begin
          if (mismatches < 10)
            $display("FAIL vec=%0d lane=%0d b=%0d need=(%0d vs %0d)",
                     idx, i, b, dut_b_need_after[i][b], ref_b_need_after[i][b]);
          mismatches++;
        end
      end
    end
    if (~(&ref_prefix_ok)) cov_stalls++;
    if ((b_free_count[0] >= 8) && (b_free_count[1] >= 8) && (b_free_count[2] >= 8) && (b_free_count[3] >= 8))
      cov_all_ge8++;
    else
      cov_low_free++;
    if (~(&ref_prefix_ok) && (|(req & is_csr_div))) cov_csr_stall++;
  endtask

  initial begin
    for (int b = 0; b < NBANK; b++)
      for (int k = 0; k < N; k++)
        window[b][k] = preg_t'({6'(8 + k), 2'(b)});

    // Directed edge cases
    // 1) All 0 free
    req = 8'hFF; is_csr_div = 8'h00; is_ld = 8'h00; rr_alu_in = 2'd0; rr_ld_in = 2'd0;
    for (int b = 0; b < 4; b++) b_free_count[b] = 7'd0;
    check_vec(-1);

    // 2) {1,1,1,1} exhausts all 4 banks across lanes 0..3, stalls at lane 4
    req = 8'hFF; is_csr_div = 8'h00; is_ld = 8'hAA; rr_alu_in = 2'd3; rr_ld_in = 2'd1;
    for (int b = 0; b < 4; b++) b_free_count[b] = 7'd1;
    check_vec(-2);

    // 3) CSR/DIV stalls when banks 0..1 are empty even though banks 2..3 have 56 free
    req = 8'b1111_1111; is_csr_div = 8'b0000_0100; is_ld = 8'b0000_0000; rr_alu_in = 2'd2; rr_ld_in = 2'd0;
    b_free_count[0] = 7'd0; b_free_count[1] = 7'd0; b_free_count[2] = 7'd56; b_free_count[3] = 7'd56;
    check_vec(-3);

    // 4) {2,0,3,1} with mixed CSR/DIV + LD + holes
    req = 8'b1011_0111; is_csr_div = 8'b0010_0010; is_ld = 8'b1001_0100; rr_alu_in = 2'd1; rr_ld_in = 2'd2;
    b_free_count[0] = 7'd2; b_free_count[1] = 7'd0; b_free_count[2] = 7'd3; b_free_count[3] = 7'd1;
    check_vec(-4);

    // 200k randomized stress vectors (heavily biased toward low-free boundary regimes + full 0..64)
    for (int v = 0; v < NVEC; v++) begin
      logic [63:0] r0, r1;
      r0 = next_rng();
      r1 = next_rng();
      req        = r0[7:0];
      is_csr_div = r0[15:8] & r0[23:16];
      is_ld      = r0[31:24];
      rr_alu_in  = r0[33:32];
      rr_ld_in   = r0[35:34];
      for (int b = 0; b < NBANK; b++) begin
        if (v < (NVEC * 3 / 4))
          b_free_count[b] = PW'(r1[b*4 +: 4] % 10);  // 0..9 heavy low-free stress
        else
          b_free_count[b] = PW'(r1[b*7 +: 7] % 65);  // full 0..64
      end
      for (int b = 0; b < NBANK; b++)
        for (int k = 0; k < N; k++)
          window[b][k] = preg_t'({6'(8 + ((v + k) & 32'h37)), 2'(b)});
      check_vec(v);
    end

    if (mismatches == 0) begin
      $display("PASS ren_bank_alloc_sel: 4 directed + %0d random vectors, stalls=%0d csr_stalls=%0d low_free=%0d ge8=%0d, 0 mismatches",
               NVEC, cov_stalls, cov_csr_stall, cov_low_free, cov_all_ge8);
      $finish;
    end else begin
      $display("FAIL ren_bank_alloc_sel: %0d mismatches", mismatches);
      $fatal(1);
    end
  end

endmodule

`default_nettype wire
