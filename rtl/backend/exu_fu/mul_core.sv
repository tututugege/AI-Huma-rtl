// Ref: back-end/Exu/include/Fu.h  MulUnit::impl_compute (mul / mulh / mulhsu / mulhu, and rv64 mulw)
`default_nettype none

// XLENxXLEN multiplier spread over MUL_MAX_LATENCY = 3 cycles from the accept cycle to the result:
//   accept cycle t : (!STRUCT) operand ext -> a_q, b_q; (STRUCT) operand ext + Booth + first half Wallace -> mid_q
//   t + 1          : (!STRUCT) a_q * b_q / (STRUCT) second half Wallace -> carry-save (sum_q + car_q)
//   t + 2 (result) : carry-propagate add and half select (mul / mulh* / mulw), comb to output
// The result is valid in cycle t + 2 only: mul_pipe completes the entry exactly then, and the
// write-back reservation of ISU guarantees consumption in that cycle (checked in sim by mul_unit).
//   func3[1:0]: 0 mul (low half) 1 mulh (signed x signed) 2 mulhsu (signed x unsigned) 3 mulhu (unsigned x unsigned).
//   rv64 mulw (is_word, func3 = 0): the low word of the product, sign-extended.
// STRUCT = 0: `a * b` (fast sim); STRUCT = 1: Radix-4 Booth (33 partial products + 1 sign/hot-1 row = 34 rows,
// halved from 68) + explicit Wallace 3:2 compressor tree + Kogge-Stone final adder.
// Default: structural for synthesis (SYNTHESIS defined), behavioural for sim (scripts/mul_check.sh compares them).
module mul_core
  import ttg_cfg_pkg::*;
#(
`ifdef SYNTHESIS
  parameter bit STRUCT = 1'b1
`else
  parameter bit STRUCT = 1'b0
`endif
) (
  input  logic        clk,
  input  logic [1:0]  func3,
  input  logic        is_word,
  input  logic        is_clmul,
  input  logic [XLEN_BITS-1:0] src1_rdata,
  input  logic [XLEN_BITS-1:0] src2_rdata,
  output logic [XLEN_BITS-1:0] result          // the result of the operands given 2 cycles ago
);

  localparam int W  = XLEN_BITS;
  localparam int HW = XLEN_BITS / 2;
  localparam int PW = 2 * W;               // product bits that are used
  localparam int AW = W + 1;               // operand width with the sign / zero extension bit
  localparam int NB = (AW + 1) / 2;        // Radix-4 Booth groups: 33 for 65-bit operands
  localparam int MW = AW + 2;              // signed width of +/-2*a (67 bits: no overflow for any AW-bit signed a)
  localparam int NC = NB + 1;              // rows of the tree: NB Booth partial products + 1 (CONST_FIX | hot-1 negs)

  function automatic int rows_next(input int n);
    return 2 * (n / 3) + (n % 3);
  endfunction
  function automatic int num_levels();
    int n = NC, l = 0;
    for (int i = 0; i < NC; i++) if (n > 2) begin n = rows_next(n); l++; end
    return l;
  endfunction
  function automatic int rows_at(input int level);
    int n = NC;
    for (int i = 0; i < level; i++) n = rows_next(n);
    return n;
  endfunction
  localparam int NL = num_levels();

  function automatic logic [PW-1:0] booth_const_fix();
    logic [PW-1:0] c;
    c = '0;
    for (int j = 0; j < NB; j++) begin
      if (MW + 2 * j < PW) c = c - (PW'(1) << (MW + 2 * j));
    end
    return c;
  endfunction
  localparam logic [PW-1:0] CONST_FIX = booth_const_fix();

  // ---- t: operand extension, registered ----
  logic               a_signed, b_signed;
  logic [AW-1:0]      a_ext, b_ext;
  always_comb begin
    a_signed = (func3 == 2'd1) || (func3 == 2'd2);   // mulh, mulhsu: signed rs1 (mul: low half is sign agnostic)
    b_signed = (func3 == 2'd1);                      // mulh: signed rs2
    a_ext    = {a_signed && src1_rdata[W-1], src1_rdata};
    b_ext    = {b_signed && src2_rdata[W-1], src2_rdata};
  end

  logic [1:0]    f3_q, f3_s2_q;
  logic          wd_q, wd_s2_q;
  logic          clmul_q, clmul_s2_q;
  always_ff @(posedge clk) begin
    f3_q    <= func3;
    wd_q    <= is_word;
    clmul_q <= is_clmul;
  end

  // ---- 3-stage pipelined Zbc carry-less multiply (clmul / clmulr / clmulh) ----
  // Stage 0 (t): 4 parallel 16x64 partial XOR sums -> clmul_p_q[0..3]
  // Stage 1 (t+1): 4-way XOR reduction -> clmul_prod_q
  // Stage 2 (t+2): slice select muxed with MUL result (~5 logic levels/stage)
  localparam int CL_CHUNKS = 4;
  localparam int CL_STEP   = W / CL_CHUNKS;
  logic [PW-1:0] clmul_p_d [CL_CHUNKS], clmul_p_q [CL_CHUNKS];
  logic [PW-1:0] clmul_prod_d, clmul_prod_q;
  always_comb begin
    for (int c = 0; c < CL_CHUNKS; c++) begin
      clmul_p_d[c] = '0;
      for (int j = 0; j < CL_STEP; j++) begin
        if (src2_rdata[c * CL_STEP + j]) clmul_p_d[c] = clmul_p_d[c] ^ (PW'(src1_rdata) << (c * CL_STEP + j));
      end
    end
    clmul_prod_d = clmul_p_q[0] ^ clmul_p_q[1] ^ clmul_p_q[2] ^ clmul_p_q[3];
  end
  always_ff @(posedge clk) begin
    for (int c = 0; c < CL_CHUNKS; c++) clmul_p_q[c] <= clmul_p_d[c];
    clmul_prod_q <= clmul_prod_d;
    clmul_s2_q   <= clmul_q;
  end

  // ---- t -> t+1 -> t+2: balanced carry-save multiplier + 8x16b Kogge-Stone Carry-Select CPA ----
  logic [PW-1:0] prod_w;
  always_ff @(posedge clk) begin
    f3_s2_q  <= f3_q;
    wd_s2_q  <= wd_q;
  end

  if (!STRUCT) begin : g_beh
    logic [AW-1:0] a_q, b_q;
    logic [PW-1:0] sum_q;
    always_ff @(posedge clk) begin
      a_q <= a_ext;
      b_q <= b_ext;
    end
    logic signed [PW-1:0] prod;
    always_comb begin
      prod = $signed(a_q) * $signed(b_q);            // signed x signed, extended to 2*XLEN bits by context
    end
    always_ff @(posedge clk) begin
      sum_q <= prod;
    end
    assign prod_w = sum_q;
  end else begin : g_tree
    // Modified Radix-4 Booth encoding over AW-bit signed multiplier b_ext (sign-extended + 0 at LSB).
    // Each of the NB groups selects d_j in {-2,-1,0,+1,+2} * a_ext as an MW-bit signed partial product pp
    // (inverted when neg=1, with +1 collected into s_vec at bit 2*j). Sign extension mod 2^PW uses:
    //   sext(pp) === {~pp[MW-1], pp} - 2^MW  (mod 2^PW)
    // All -2^(MW+2*j) terms fold into CONST_FIX (bits MW..PW-1), disjoint from s_vec (bits 0..2*(NB-1)).
    // Stage 0 (t)  : Booth + first NL1 Wallace levels -> mid_q
    // Stage 1 (t+1): remaining NL2 Wallace levels + 8x16b Kogge-Stone Carry-Select -> s0_q/s1_q/bg_q/bp_q
    // Stage 2 (t+2): 3-level 7b carry prefix + 16b MUX2 select + output mux (~9 levels total, cuts W16d)
    localparam int NL1   = NL / 2;
    localparam int NL2   = NL - NL1;
    localparam int NMID  = rows_at(NL1);
    localparam int BW_CS = 16;
    localparam int NB_CS = PW / BW_CS;               // 8 blocks for 128-bit product
    localparam int LV_CS = $clog2(BW_CS);            // 4 Kogge-Stone levels per 16b block
    localparam int LV_HI = $clog2(NB_CS);            // 3 Kogge-Stone levels across 8 blocks

    logic [PW-1:0] rows1 [(NL1+1)*NC];
    logic [PW-1:0] mid_d [NMID], mid_q [NMID];
    logic [PW-1:0] rows2 [(NL2+1)*NMID];
    logic [PW-1:0] sum_d, car_d;

    always_comb begin
      logic [AW+1:0] b_pad;
      logic [MW-1:0] a1, a2, mag, pp;
      logic [PW-1:0] s_vec;
      logic [2:0]    win;
      logic          neg;
      int n;
      for (int idx = 0; idx < (NL1 + 1) * NC; idx++) rows1[idx] = '0;
      b_pad = {b_ext[AW-1], b_ext, 1'b0};
      a1    = {{(MW - AW){a_ext[AW-1]}}, a_ext};
      a2    = {{(MW - AW - 1){a_ext[AW-1]}}, a_ext, 1'b0};
      s_vec = '0;
      for (int j = 0; j < NB; j++) begin
        win = b_pad[2*j +: 3];
        unique case (win)
          3'b000, 3'b111: begin neg = 1'b0; mag = '0; end
          3'b001, 3'b010: begin neg = 1'b0; mag = a1; end
          3'b011:         begin neg = 1'b0; mag = a2; end
          3'b100:         begin neg = 1'b1; mag = a2; end
          3'b101, 3'b110: begin neg = 1'b1; mag = a1; end
        endcase
        pp = neg ? ~mag : mag;
        rows1[j]   = PW'({~pp[MW-1], pp}) << (2 * j);
        s_vec[2*j] = neg;
      end
      rows1[NB] = CONST_FIX | s_vec;
      n = NC;
      for (int l = 0; l < NL1; l++) begin            // first half of 3:2 compressors in stage t
        for (int g = 0; g < n / 3; g++) begin
          rows1[(l + 1) * NC + 2 * g]     = rows1[l * NC + 3 * g] ^ rows1[l * NC + 3 * g + 1] ^
                                            rows1[l * NC + 3 * g + 2];
          rows1[(l + 1) * NC + 2 * g + 1] = ((rows1[l * NC + 3 * g] & rows1[l * NC + 3 * g + 1]) |
                                             (rows1[l * NC + 3 * g] & rows1[l * NC + 3 * g + 2]) |
                                             (rows1[l * NC + 3 * g + 1] & rows1[l * NC + 3 * g + 2])) << 1;
        end
        for (int k = 0; k < n % 3; k++) begin
          rows1[(l + 1) * NC + 2 * (n / 3) + k] = rows1[l * NC + 3 * (n / 3) + k];
        end
        n = rows_next(n);
      end
      for (int r = 0; r < NMID; r++) mid_d[r] = rows1[NL1 * NC + r];
    end

    always_ff @(posedge clk) begin
      for (int r = 0; r < NMID; r++) mid_q[r] <= mid_d[r];
    end

    always_comb begin
      int n;
      for (int idx = 0; idx < (NL2 + 1) * NMID; idx++) rows2[idx] = '0;
      for (int r = 0; r < NMID; r++) rows2[r] = mid_q[r];
      n = NMID;
      for (int l = 0; l < NL2; l++) begin            // second half of 3:2 compressors in stage t + 1
        for (int g = 0; g < n / 3; g++) begin
          rows2[(l + 1) * NMID + 2 * g]     = rows2[l * NMID + 3 * g] ^ rows2[l * NMID + 3 * g + 1] ^
                                              rows2[l * NMID + 3 * g + 2];
          rows2[(l + 1) * NMID + 2 * g + 1] = ((rows2[l * NMID + 3 * g] & rows2[l * NMID + 3 * g + 1]) |
                                               (rows2[l * NMID + 3 * g] & rows2[l * NMID + 3 * g + 2]) |
                                               (rows2[l * NMID + 3 * g + 1] & rows2[l * NMID + 3 * g + 2])) << 1;
        end
        for (int k = 0; k < n % 3; k++) begin
          rows2[(l + 1) * NMID + 2 * (n / 3) + k] = rows2[l * NMID + 3 * (n / 3) + k];
        end
        n = rows_next(n);
      end
    end
    assign sum_d = rows2[NL2 * NMID];
    assign car_d = rows2[NL2 * NMID + 1];

    // Stage 1 tail: 8 parallel 16-bit Kogge-Stone Carry-Select pre-sums (s0 for cin=0, s1 for cin=1) + block G/P
    logic [BW_CS-1:0] s0_d [NB_CS], s0_q [NB_CS];
    logic [BW_CS-1:0] s1_d [NB_CS-1], s1_q [NB_CS-1];
    logic [NB_CS-2:0] bg_d, bg_q;
    logic [NB_CS-2:1] bp_d, bp_q;

    for (genvar b = 0; b < NB_CS; b++) begin : g_blk
      logic [BW_CS-1:0] a_b, c_b;
      logic [BW_CS-1:0] gg [LV_CS+1];
      logic [BW_CS-1:0] pp [LV_CS+1];
      always_comb begin
        a_b   = sum_d[b * BW_CS +: BW_CS];
        c_b   = car_d[b * BW_CS +: BW_CS];
        gg[0] = a_b & c_b;
        pp[0] = a_b ^ c_b;
        for (int l = 0; l < LV_CS; l++) begin
          for (int i = 0; i < BW_CS; i++) begin
            if (i >= (1 << l)) begin
              gg[l+1][i] = gg[l][i] | (pp[l][i] & gg[l][i - (1 << l)]);
              pp[l+1][i] = pp[l][i] & pp[l][i - (1 << l)];
            end else begin
              gg[l+1][i] = gg[l][i];
              pp[l+1][i] = pp[l][i];
            end
          end
        end
        s0_d[b] = pp[0] ^ {gg[LV_CS][BW_CS-2:0], 1'b0};
      end
      if (b > 0) begin : g_s1
        assign s1_d[b - 1] = pp[0] ^ {(gg[LV_CS][BW_CS-2:0] | pp[LV_CS][BW_CS-2:0]), 1'b1};
      end
      if (b < NB_CS - 1) begin : g_bg
        assign bg_d[b] = gg[LV_CS][BW_CS-1];
      end
      if (b > 0 && b < NB_CS - 1) begin : g_bp
        assign bp_d[b] = pp[LV_CS][BW_CS-1];
      end
      if (b == 0) begin : g_un0
        logic unused_p0;
        assign unused_p0 = pp[LV_CS][BW_CS-1];
      end
      if (b == NB_CS - 1) begin : g_un_hi
        logic unused_hi;
        assign unused_hi = ^{gg[LV_CS][BW_CS-1], pp[LV_CS][BW_CS-1]};
      end
    end

    always_ff @(posedge clk) begin
      for (int b = 0; b < NB_CS; b++)     s0_q[b] <= s0_d[b];
      for (int b = 0; b < NB_CS - 1; b++) s1_q[b] <= s1_d[b];
      bg_q <= bg_d;
      bp_q <= bp_d;
    end

    // Stage 2 (t+2): 3-level Kogge-Stone block-carry prefix + final 16-bit carry-select MUX2
    logic [NB_CS-2:0] hi_g [LV_HI+1];
    logic [NB_CS-2:0] hi_p [LV_HI+1];
    always_comb begin
      hi_g[0] = bg_q;
      hi_p[0] = {bp_q, 1'b0};
      for (int l = 0; l < LV_HI; l++) begin
        for (int i = 0; i < NB_CS - 1; i++) begin
          if (i >= (1 << l)) begin
            hi_g[l+1][i] = hi_g[l][i] | (hi_p[l][i] & hi_g[l][i - (1 << l)]);
            hi_p[l+1][i] = hi_p[l][i] & hi_p[l][i - (1 << l)];
          end else begin
            hi_g[l+1][i] = hi_g[l][i];
            hi_p[l+1][i] = hi_p[l][i];
          end
        end
      end
      prod_w[0 +: BW_CS] = s0_q[0];
      for (int b = 1; b < NB_CS; b++) begin
        prod_w[b * BW_CS +: BW_CS] = hi_g[LV_HI][b - 1] ? s1_q[b - 1] : s0_q[b];
      end
    end
  end

  always_comb begin
    if (clmul_s2_q) begin
      case (f3_s2_q)
        2'd1:    result = clmul_prod_q[W-1:0];       // clmul
        2'd2:    result = clmul_prod_q[PW-2:W-1];    // clmulr
        default: result = clmul_prod_q[PW-1:W];      // clmulh (f3=3)
      endcase
    end else if (wd_s2_q)      result = {{(W - HW){prod_w[HW-1]}}, prod_w[HW-1:0]};
    else if (f3_s2_q == 2'd0)  result = prod_w[W-1:0];
    else                       result = prod_w[PW-1:W];
  end

endmodule

`default_nettype wire
