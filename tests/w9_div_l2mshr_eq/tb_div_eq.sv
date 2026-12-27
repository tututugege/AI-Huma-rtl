`default_nettype none
// Cycle-exact & bit-exact equivalence testbench for Wave 9 T6 (div_core.sv vs frozen 8add1a7 ref_div_core + RV64M golden).
module tb_div_eq;
  import ttg_cfg_pkg::*;

  parameter int NRAND = 500000;

  logic                 clk = 1'b0;
  logic                 rst_n = 1'b0;
  logic                 accept = 1'b0;
  logic                 run    = 1'b0;
  logic [1:0]           func3  = 2'd0;
  logic                 is_word = 1'b0;
  logic [XLEN_BITS-1:0] src1 = '0, src2 = '0;

  logic [5:0]           ref_lat, dut_lat;
  logic [XLEN_BITS-1:0] ref_res, dut_res;

  ref_div_core u_ref (
    .clk, .rst_n, .accept, .run, .func3, .is_word,
    .src1_rdata(src1), .src2_rdata(src2),
    .lat_m1(ref_lat), .result(ref_res)
  );

  div_core u_dut (
    .clk, .rst_n, .accept, .run, .func3, .is_word,
    .src1_rdata(src1), .src2_rdata(src2),
    .lat_m1(dut_lat), .result(dut_res)
  );

  always #5 clk = ~clk;

  // Independent RV64M golden reference
  function automatic logic [63:0] rv64m_golden(
    input logic [1:0]  f3,
    input logic        w,
    input logic [63:0] a,
    input logic [63:0] b
  );
    logic signed [63:0] sa, sb, sq, sr;
    logic signed [31:0] wa, wb, wq, wr;
    logic [31:0]        uwa, uwb, uwq, uwr;
    if (w) begin
      wa  = $signed(a[31:0]);
      wb  = $signed(b[31:0]);
      uwa = a[31:0];
      uwb = b[31:0];
      unique case (f3)
        2'd0: begin // divw
          if (wb == 32'sd0)                          wq = -32'sd1;
          else if (wa == -32'sd2147483648 && wb == -32'sd1) wq = wa;
          else                                       wq = wa / wb;
          return {{32{wq[31]}}, wq};
        end
        2'd1: begin // divuw
          uwq = (uwb == 32'd0) ? 32'hFFFF_FFFF : (uwa / uwb);
          return {{32{uwq[31]}}, uwq};
        end
        2'd2: begin // remw
          if (wb == 32'sd0)                          wr = wa;
          else if (wa == -32'sd2147483648 && wb == -32'sd1) wr = 32'sd0;
          else                                       wr = wa % wb;
          return {{32{wr[31]}}, wr};
        end
        default: begin // remuw
          uwr = (uwb == 32'd0) ? uwa : (uwa % uwb);
          return {{32{uwr[31]}}, uwr};
        end
      endcase
    end else begin
      sa = $signed(a);
      sb = $signed(b);
      unique case (f3)
        2'd0: begin // div
          if (sb == 64'sd0)                                        sq = -64'sd1;
          else if (a == 64'h8000_0000_0000_0000 && sb == -64'sd1)  sq = sa;
          else                                                     sq = sa / sb;
          return 64'(sq);
        end
        2'd1: begin // divu
          return (b == 64'd0) ? 64'hFFFF_FFFF_FFFF_FFFF : (a / b);
        end
        2'd2: begin // rem
          if (sb == 64'sd0)                                        sr = sa;
          else if (a == 64'h8000_0000_0000_0000 && sb == -64'sd1)  sr = 64'sd0;
          else                                                     sr = sa % sb;
          return 64'(sr);
        end
        default: begin // remu
          return (b == 64'd0) ? a : (a % b);
        end
      endcase
    end
  endfunction

  logic [63:0] rng = 64'h9E37_79B9_7F4A_7C15;
  function automatic logic [63:0] next_rng();
    logic [63:0] x;
    x = rng;
    x ^= x << 13;
    x ^= x >> 7;
    x ^= x << 17;
    rng = x;
    return x;
  endfunction

  function automatic logic [63:0] gen_interesting(input int mode);
    logic [63:0] r;
    int sh;
    r = next_rng();
    case (mode & 7)
      0: return r;
      1: return r >> (r[5:0]);
      2: return - (r >> (r[5:0]));
      3: begin sh = int'(r[5:0]); return (64'd1 << sh); end
      4: begin sh = int'(r[5:0]); return -(64'd1 << sh); end
      5: begin sh = int'(r[5:0]); return (64'd1 << sh) - 64'd1; end
      6: return {{32{r[31]}}, r[31:0]};
      default: return {r[63], 31'd0, r[31:0]};
    endcase
  endfunction

  longint unsigned n_ops = 0;
  longint unsigned n_neg_rem = 0;

  task automatic run_one(input logic [1:0] f3, input logic w, input logic [63:0] a, input logic [63:0] b);
    logic [5:0]  lat;
    logic [63:0] gold;
    int          c;
    // Drive accept on negedge so inputs settle cleanly before posedge
    @(negedge clk);
    accept  = 1'b1;
    run     = 1'b0;
    func3   = f3;
    is_word = w;
    src1    = a;
    src2    = b;
    #1;
    if (dut_lat !== ref_lat) begin
      $display("MISMATCH lat_m1 op=%0d w=%0d a=%h b=%h dut=%0d ref=%0d", f3, w, a, b, dut_lat, ref_lat);
      $fatal(1);
    end
    lat = dut_lat;
    @(posedge clk);

    for (c = 0; c < int'(lat); c++) begin
      @(negedge clk);
      accept = 1'b0;
      run    = 1'b1;
      @(posedge clk);
    end

    @(negedge clk);
    accept = 1'b0;
    run    = 1'b0;
    #1;
    gold = rv64m_golden(f3, w, a, b);
    if (dut_res !== ref_res || dut_res !== gold) begin
      $display("MISMATCH result op=%0d w=%0d a=%h b=%h lat=%0d dut=%h ref=%h gold=%h",
               f3, w, a, b, lat, dut_res, ref_res, gold);
      $fatal(1);
    end
    n_ops++;
    if (f3[1] && ((w && a[31]) || (!w && a[63]))) n_neg_rem++;
  endtask

  localparam int NC = 22;
  logic [63:0] corners [NC];

  initial begin
    corners[0]  = 64'h0000_0000_0000_0000;
    corners[1]  = 64'h0000_0000_0000_0001;
    corners[2]  = 64'hFFFF_FFFF_FFFF_FFFF;
    corners[3]  = 64'h0000_0000_0000_0002;
    corners[4]  = 64'hFFFF_FFFF_FFFF_FFFE;
    corners[5]  = 64'h0000_0000_0000_0003;
    corners[6]  = 64'hFFFF_FFFF_FFFF_FFFD;
    corners[7]  = 64'h8000_0000_0000_0000; // INT64_MIN
    corners[8]  = 64'h7FFF_FFFF_FFFF_FFFF; // INT64_MAX
    corners[9]  = 64'h0000_0000_8000_0000; // INT32_MIN (unsigned)
    corners[10] = 64'hFFFF_FFFF_8000_0000; // INT32_MIN (sext)
    corners[11] = 64'h0000_0000_7FFF_FFFF; // INT32_MAX
    corners[12] = 64'h0000_0000_FFFF_FFFF;
    corners[13] = 64'h8000_0000_0000_0001;
    corners[14] = 64'h4000_0000_0000_0000;
    corners[15] = 64'hC000_0000_0000_0000;
    corners[16] = 64'hFFFF_FFFF_8000_0001;
    corners[17] = 64'h0000_0000_0000_0007;
    corners[18] = 64'hFFFF_FFFF_FFFF_FFF9;
    corners[19] = 64'h5555_5555_5555_5555;
    corners[20] = 64'hAAAA_AAAA_AAAA_AAAA;
    corners[21] = 64'h0000_0001_0000_0000;

    // Reset
    rst_n = 1'b0;
    repeat (4) @(posedge clk);
    @(negedge clk);
    rst_n = 1'b1;

    // 1) Exhaustive corner x corner x all 8 ops (22 * 22 * 8 = 3,872 ops)
    for (int i = 0; i < NC; i++) begin
      for (int j = 0; j < NC; j++) begin
        for (int op = 0; op < 8; op++) begin
          run_one(op[1:0], op[2], corners[i], corners[j]);
        end
      end
    end

    // 2) Exact multiples & near-multiples (k*d, k*d-1, k*d+1) across signed/unsigned W/D (4,000 ops)
    for (int t = 0; t < 500; t++) begin
      logic [63:0] d, k, a;
      d = gen_interesting(t);
      if (d == 64'd0) d = 64'd3;
      k = next_rng() >> (next_rng() & 6'd63);
      for (int delta = -1; delta <= 1; delta++) begin
        a = k * d + 64'(delta);
        run_one(2'd0, 1'b0, a, d);
        run_one(2'd2, 1'b0, a, d);
        run_one(2'd2, 1'b0, -a, d);
        run_one(2'd2, 1'b1, -a, d);
      end
    end

    // 3) Randomized vectors (NRAND ops across all 8 ops)
    for (int t = 0; t < NRAND; t++) begin
      logic [63:0] r1, r2, m;
      m  = next_rng();
      r1 = gen_interesting(int'(m[2:0]));
      r2 = gen_interesting(int'(m[5:3]));
      run_one(m[7:6], m[8], r1, r2);
    end

    $display("PASS tb_div_eq: %0d ops (neg_rem=%0d), 0 mismatches (lat_m1 + result vs ref & RV64M golden)",
             n_ops, n_neg_rem);
    $finish;
  end
endmodule
`default_nettype wire
