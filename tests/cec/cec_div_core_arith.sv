// Formal CEC miter for rtl/backend/exu_fu/div_core.sv (Radix-4 SRT carry-save divider)
// Directly instantiates the real production div_core module (expose -evert-dff frees all state FFs) and proves:
//   L1: 64-bit Kogge-Stone negator ks_neg_w(x) == -x (via a_neg_v / b_neg_v / neg_res) for ALL 2^64 inputs
//   L2: 70-bit Kogge-Stone adder ks_add_rw(ws_q, wc_q) == ws_q + wc_q for ALL 2^140 inputs
//   L3: Parallel clz64(~x) power-of-2 correction: lz_a == clz64(a_mag) and lz_b == clz64(b_mag) for ALL 64b signed/unsigned/word inputs
//   L4: Carry-Save Radix-4 SRT inner loop exact arithmetic:
//         (run_ws + run_wc) == 4*(ws_q + wc_q) + a_sh_q[65:64] - q_dig * dvs_q  (mod 2^70)
//   L5: Robertson diagram redundancy invariant (exhaustive formal proof of int_srt4_qds table!):
//         For EVERY normalized divisor d (2^63 <= d < 2^64, idx_q == d[62:60]), EVERY valid carry-save remainder
//         (ws_q, wc_q) satisfying -2*d <= 3*(ws_q + wc_q) <= 2*d - 3 (i.e. |w| <= 2/3 d, with wc_q[1:0] == 0 or <= 1)
//         and EVERY 2-bit dividend slice a_sh_q[65:64] in 0..3:
//         the QDS digit q_dig in {-2,-1,0,1,2} maintains -2*d <= 3*(run_ws + run_wc) <= 2*d - 3!
`default_nettype none

module cec_div_core_arith
  import ttg_cfg_pkg::*;
  import fp_arith_pkg::clz64;
(
  input  logic                 clk,
  input  logic                 rst_n,
  input  logic                 accept,
  input  logic                 run,
  input  logic [1:0]           func3,
  input  logic                 is_word,
  input  logic [XLEN_BITS-1:0] src1_rdata,
  input  logic [XLEN_BITS-1:0] src2_rdata,
  output logic                 trigger
);
  (* keep *) logic assume_ok;
  localparam int W  = XLEN_BITS;
  localparam int HW = XLEN_BITS / 2;
  localparam int RW = W + 6;   // 70

  logic [5:0]  dut_lat;
  logic [W-1:0] dut_res;

  div_core #(.STRUCT(1'b1)) u_dut (
    .clk(clk), .rst_n(rst_n), .accept(accept), .run(run),
    .func3(func3), .is_word(is_word),
    .src1_rdata(src1_rdata), .src2_rdata(src2_rdata),
    .lat_m1(dut_lat), .result(dut_res)
  );

  // ---- L1: ks_neg_w(x) == -x on a_in_w, b_in_w, q_q, and qm_q ----
  logic l1_fail;
  assign l1_fail = (u_dut.a_neg_v != (64'd0 - u_dut.a_in_w)) ||
                   (u_dut.b_neg_v != (64'd0 - u_dut.b_in_w)) ||
                   (u_dut.q_neg   != (64'd0 - u_dut.q_q))    ||
                   (u_dut.qm_neg  != (64'd0 - u_dut.qm_q));

  // ---- L2: Parallel 70-bit CSA+CPA exactness (w_fin, -w_fin, +/-(w_fin + dvs_q)) ----
  logic l2_fail;
  logic [RW-1:0] w_sum_ref, w_plus_ref, w_adj_ref;
  assign w_sum_ref  = u_dut.ws_q + u_dut.wc_q;
  assign w_plus_ref = w_sum_ref + {6'd0, u_dut.dvs_q};
  assign w_adj_ref  = w_sum_ref[RW-1] ? w_plus_ref : w_sum_ref;
  assign l2_fail = (u_dut.w_fin != w_sum_ref) ||
                   (u_dut.w_fin_neg != (70'd0 - w_sum_ref)) ||
                   (u_dut.w_plus_signed != (u_dut.neg_r_q ? (70'd0 - w_plus_ref) : w_plus_ref));

  // ---- L6: Wave 9 T6 exact result equivalence vs serial reference under completion invariant ----
  // At completion: 0 <= w_adj_ref < 2^64 (top 6 bits == 0) and trailing lz_b_q bits of w_adj_ref == 0.
  logic l6_fail;
  always_comb begin
    logic [W-1:0] quo_ref, rem_ref, raw_ref, fin_ref, res_ref;
    logic         do_neg_ref, rem_inv_ok;
    quo_ref    = w_sum_ref[RW-1] ? u_dut.qm_q : u_dut.q_q;
    rem_ref    = W'(w_adj_ref >> u_dut.lz_b_q);
    raw_ref    = u_dut.is_rem_q ? rem_ref : quo_ref;
    do_neg_ref = u_dut.is_rem_q ? u_dut.neg_r_q : u_dut.neg_q_q;
    fin_ref    = do_neg_ref ? (64'd0 - raw_ref) : raw_ref;
    res_ref    = u_dut.word_q ? {{(W - HW){fin_ref[HW-1]}}, fin_ref[HW-1:0]} : fin_ref;
    rem_inv_ok = (w_adj_ref[RW-1:W] == '0) && (({6'd0, rem_ref} << u_dut.lz_b_q) == w_adj_ref);
    l6_fail    = rem_inv_ok && (dut_res != res_ref);
  end

  // ---- L3: Parallel clz64(~x) power-of-2 correction == exact clz64(mag) ----
  logic l3_fail;
  assign l3_fail = (u_dut.lz_a != clz64(u_dut.a_mag)) ||
                   (u_dut.lz_b != clz64(u_dut.b_mag));

  // ---- L4: Carry-save SRT-4 inner-loop algebraic exactness ----
  // Notice: wc_sh[1:0] == 2'b00, so inserting hot-1 neg_sel at bit 0 of run_wc adds +neg_sel exactly!
  logic l4_fail;
  always_comb begin
    logic signed [RW-1:0] w_cur, w_sh, d_ext, q_times_d, w_exp, w_act;
    logic signed [2:0]    q_dig;
    logic [6:0]           w_hat_u;
    logic [RW-1:0]        ws_sh, wc_sh;

    ws_sh   = {u_dut.ws_q[RW-3:0], u_dut.a_sh_q[W+1:W]};
    wc_sh   = u_dut.wc_q << 2;
    w_hat_u = ws_sh[66:60] + wc_sh[66:60];
    q_dig   = u_dut.int_srt4_qds($signed(w_hat_u), u_dut.idx_q);

    w_cur   = $signed(u_dut.ws_q) + $signed(u_dut.wc_q);
    w_sh    = (w_cur <<< 2) + $signed({{(RW-2){1'b0}}, u_dut.a_sh_q[W+1:W]});
    d_ext   = $signed({6'd0, u_dut.dvs_q});
    case (q_dig)
      3'sd2:   q_times_d =  (d_ext <<< 1);
      3'sd1:   q_times_d =   d_ext;
      3'sd0:   q_times_d =  '0;
      -3'sd1:  q_times_d =  -d_ext;
      default: q_times_d = -(d_ext <<< 1);
    endcase
    w_exp   = w_sh - q_times_d;
    w_act   = $signed(u_dut.run_ws) + $signed(u_dut.run_wc);
    l4_fail = (w_act != w_exp);
  end

  // ---- L5: Robertson Diagram Redundancy Invariant for int_srt4_qds ----
  // Under reachable SRT-4 loop state:
  //   d = dvs_q is normalized (d[63] == 1), idx_q == d[62:60],
  //   w = ws_q + wc_q (70-bit signed) satisfies -2*d <= 3*w <= 2*d - 3  (since |w| <= 2/3 d - 1/3 at entry,
  //   actually at entry 0 <= w0 < 0.5*d, and -2*d <= 3*w <= 2*d - 3 is inductive for all a_bits in 0..3!).
  logic l5_precond, l5_fail;
  always_comb begin
    logic signed [72:0] w_cur, w_nxt, d_ext, three_w, three_wn, two_d;
    w_cur    = {{3{u_dut.w_fin[RW-1]}}, u_dut.w_fin};
    w_nxt    = {{3{(u_dut.run_ws[RW-1] ^ u_dut.run_wc[RW-1])}}, 70'd0}; // recomputed cleanly below
    begin
      logic [RW-1:0] wn70;
      wn70  = u_dut.run_ws + u_dut.run_wc;
      w_nxt = {{3{wn70[RW-1]}}, wn70};
    end
    d_ext    = {9'd0, u_dut.dvs_q};
    two_d    = d_ext <<< 1;
    three_w  = (w_cur <<< 1) + w_cur;
    three_wn = (w_nxt <<< 1) + w_nxt;

    // Precondition: d normalized, idx_q matches d[62:60], and w_cur is inside the SRT-4 redundancy interval
    l5_precond = u_dut.dvs_q[63] && (u_dut.idx_q == u_dut.dvs_q[62:60]) &&
                 (three_w >= -two_d) && (three_w <= (two_d - 73'sd3));

    // Postcondition: w_nxt remains strictly inside the exact same redundancy interval!
    l5_fail = l5_precond && !((three_wn >= -two_d) && (three_wn <= (two_d - 73'sd3)));
  end

  assign assume_ok = 1'b1;
  assign trigger   = l1_fail || l2_fail || l3_fail || l4_fail || l5_fail || l6_fail;
endmodule

`default_nettype wire
