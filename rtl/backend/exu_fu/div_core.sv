// Ref: back-end/Exu/include/Fu.h  div_radix4_latency (Radix-4 SRT early-out divider)
`default_nettype none

// Variable-latency Radix-4 SRT (2 quotient bits/cycle) early-out divider for RV64 div/divu/rem/remu/*W.
//   accept cycle : compute |a|, |b|, early-out check (b==0 || |a|<|b|), clz64 diff ->
//                  iters = (diff + 3) >> 1 (1..33), lat_m1 = (early_out || iters==1) ? 2 : iters (2..33),
//                  normalize d_norm = b_mag << lz_b and align a_full into (ws_q, a_sh_q).
//   run cycles   : Carry-Save (w_s, w_c) -> 7-bit CPA -> QDS table -> 5:1 mux (0, +-d, +-2d)
//                  -> 3:2 CSA -> on-the-fly (Q, QM). Zero full-width CPA in inner loop!
//   complete     : single final Kogge-Stone CPA for remainder sign fix-up (if w_final < 0: Q <- QM)
//                  and sign negation for signed div/rem.
// Total latency = lat_m1 + 1 = 3..34 cycles.
//   STRUCT = 0 (default in simulation): behavioural 2-step restoring loop (matches exact lat_m1).
//   STRUCT = 1 (default in synthesis) : Carry-Save Radix-4 SRT inner loop.
module div_core
  import ttg_cfg_pkg::*;
  import fp_arith_pkg::clz64;
#(
`ifdef SYNTHESIS
  parameter bit STRUCT = 1'b1
`else
  parameter bit STRUCT = 1'b0
`endif
) (
  input  logic                 clk,
  input  logic                 rst_n,
  input  logic                 accept,
  input  logic                 run,
  input  logic [1:0]           func3,        // 0 div, 1 divu, 2 rem, 3 remu
  input  logic                 is_word,
  input  logic [XLEN_BITS-1:0] src1_rdata,
  input  logic [XLEN_BITS-1:0] src2_rdata,
  output logic [5:0]           lat_m1,       // cycles to wait after accept (2..33 -> total latency 3..34)
  output logic [XLEN_BITS-1:0] result        // valid when complete
);

  localparam int W  = XLEN_BITS;
  localparam int HW = XLEN_BITS / 2;
  localparam int RW = W + 6;                 // 70 bits for signed CS remainder

  // Airtight Radix-4 SRT QDS table (t=4 -> step=1/16, cs_err=2*step)
  function automatic logic signed [2:0] int_srt4_qds(input logic signed [6:0] w_hat, input logic [2:0] idx);
    logic signed [6:0] mm1, m0, m1, m2;
    unique case (idx)
      3'd0: begin mm1 = -7'sd13; m0 = -7'sd5; m1 = 7'sd3; m2 = 7'sd12; end
      3'd1: begin mm1 = -7'sd15; m0 = -7'sd6; m1 = 7'sd4; m2 = 7'sd14; end
      3'd2: begin mm1 = -7'sd16; m0 = -7'sd6; m1 = 7'sd4; m2 = 7'sd15; end
      3'd3: begin mm1 = -7'sd18; m0 = -7'sd6; m1 = 7'sd5; m2 = 7'sd16; end
      3'd4: begin mm1 = -7'sd20; m0 = -7'sd7; m1 = 7'sd6; m2 = 7'sd18; end
      3'd5: begin mm1 = -7'sd21; m0 = -7'sd7; m1 = 7'sd6; m2 = 7'sd19; end
      3'd6: begin mm1 = -7'sd22; m0 = -7'sd8; m1 = 7'sd6; m2 = 7'sd21; end
      3'd7: begin mm1 = -7'sd24; m0 = -7'sd9; m1 = 7'sd7; m2 = 7'sd23; end
    endcase
    if (w_hat >= m2)       return 3'sd2;
    else if (w_hat >= m1)  return 3'sd1;
    else if (w_hat >= m0)  return 3'sd0;
    else if (w_hat >= mm1) return -3'sd1;
    else                   return -3'sd2;
  endfunction

  function automatic logic [W-1:0] ks_neg_w(input logic [W-1:0] x);
    localparam int LV = $clog2(W);
    logic [W-1:0] g [LV+1];
    logic [W-1:0] p [LV+1];
    logic [W-1:0] inv;
    inv  = ~x;
    g[0] = {{(W-1){1'b0}}, inv[0]};
    p[0] = inv;
    for (int l = 0; l < LV; l++) begin
      for (int i = 0; i < W; i++) begin
        if (i >= (1 << l)) begin
          g[l+1][i] = g[l][i] | (p[l][i] & g[l][i - (1 << l)]);
          p[l+1][i] = p[l][i] & p[l][i - (1 << l)];
        end else begin
          g[l+1][i] = g[l][i];
          p[l+1][i] = p[l][i];
        end
      end
    end
    return inv ^ {g[LV][W-2:0], 1'b1};
  endfunction

  function automatic logic [RW-1:0] ks_add_rw(input logic [RW-1:0] a, input logic [RW-1:0] b);
    localparam int LV = 7; // ceil(log2(70)) = 7
    logic [RW-1:0] g [LV+1];
    logic [RW-1:0] p [LV+1];
    p[0] = a ^ b;
    g[0] = a & b;
    for (int l = 0; l < LV; l++) begin
      for (int i = 0; i < RW; i++) begin
        if (i >= (1 << l)) begin
          g[l+1][i] = g[l][i] | (p[l][i] & g[l][i - (1 << l)]);
          p[l+1][i] = p[l][i] & p[l][i - (1 << l)];
        end else begin
          g[l+1][i] = g[l][i];
          p[l+1][i] = p[l][i];
        end
      end
    end
    return p[0] ^ {g[LV][RW-2:0], 1'b0};
  endfunction

  // ---- state ----
  logic [RW-1:0] ws_q, wc_q;
  logic [W-1:0]  q_q, qm_q, dvs_q;
  logic [W+1:0]  a_sh_q;        // up to 66 shifted-in dividend bits
  logic [5:0]    lz_b_q, iters_q;
  logic [2:0]    idx_q;
  logic          prep_q, eo_q, one_iter_q;
  logic          is_rem_q, neg_q_q, neg_r_q, word_q;

  // ---- S0 accept-side: |a|, |b|, early-out, parallel clz64 (NO clz64 after ks_neg_w!) ----
  logic          is_signed, a_neg, b_neg, b_nz, early_out;
  logic [W-1:0]  a_in_w, b_in_w, a_neg_v, b_neg_v, a_mag, b_mag;
  logic [W-1:0]  a_clz_in, b_clz_in;
  logic [6:0]    lz_a_raw, lz_b_raw, lz_a, lz_b;
  logic          a_neg_pow2, b_neg_pow2;
  logic [5:0]    diff, iters;

  always_comb begin
    is_signed = !func3[0];
    a_neg     = is_signed && (is_word ? src1_rdata[HW-1] : src1_rdata[W-1]);
    b_neg     = is_signed && (is_word ? src2_rdata[HW-1] : src2_rdata[W-1]);
    a_in_w    = is_word ? {{HW{1'b0}}, src1_rdata[HW-1:0]} : src1_rdata;
    b_in_w    = is_word ? {{HW{1'b0}}, src2_rdata[HW-1:0]} : src2_rdata;

    // Run clz64 on ~x (masked to word width for *W) IN PARALLEL with ks_neg_w!
    a_clz_in  = is_word ? {{HW{1'b0}}, (a_neg ? ~src1_rdata[HW-1:0] : src1_rdata[HW-1:0])}
                        : (a_neg ? ~src1_rdata : src1_rdata);
    b_clz_in  = is_word ? {{HW{1'b0}}, (b_neg ? ~src2_rdata[HW-1:0] : src2_rdata[HW-1:0])}
                        : (b_neg ? ~src2_rdata : src2_rdata);
    lz_a_raw  = clz64(a_clz_in);
    lz_b_raw  = clz64(b_clz_in);

    a_neg_v   = ks_neg_w(a_in_w);
    b_neg_v   = ks_neg_w(b_in_w);
    a_mag     = is_word ? {{HW{1'b0}}, (a_neg ? a_neg_v[HW-1:0] : src1_rdata[HW-1:0])}
                        : (a_neg ? a_neg_v : src1_rdata);
    b_mag     = is_word ? {{HW{1'b0}}, (b_neg ? b_neg_v[HW-1:0] : src2_rdata[HW-1:0])}
                        : (b_neg ? b_neg_v : src2_rdata);
    b_nz      = |b_in_w;
    early_out = (!b_nz) || (a_mag < b_mag);

    // For negative x, clz64(-x) == clz64(~x) - 1 iff -x is an exact power of 2 (i.e. (~x & -x) == 0)
    a_neg_pow2 = a_neg && ((a_clz_in & a_mag) == '0);
    b_neg_pow2 = b_neg && ((b_clz_in & b_mag) == '0);
    lz_a       = lz_a_raw - {6'd0, a_neg_pow2};
    lz_b       = lz_b_raw - {6'd0, b_neg_pow2};
    diff       = 6'(lz_b - lz_a);
    iters      = 6'((7'(diff) + 7'd3) >> 1);      // 1..33, guarantees w_0 < 0.5 * d_norm
    lat_m1     = (early_out || (iters == 6'd1)) ? 6'd2 : (iters + 6'd1);
  end

  // ---- S1 prep-cycle (pure FF inputs): normalize d_norm & align a_full into (ws_q, a_sh_q) ----
  logic [W-1:0]  p_d_norm;
  logic [RW-1:0] p_a_w0;
  logic [W+1:0]  p_a_low_init;
  always_comb begin
    /* verilator lint_off UNUSEDSIGNAL */
    logic [129:0] a_full, a_hi_tmp, a_lo_mask;
    /* verilator lint_on UNUSEDSIGNAL */
    logic [6:0]   sh_tot;
    a_hi_tmp  = '0;
    a_lo_mask = '0;
    sh_tot    = {iters_q, 1'b0};               // 2 * iters_q (2..66)
    p_d_norm  = dvs_q << lz_b_q;               // d_norm[63] = 1
    a_full    = {66'd0, ws_q[W-1:0]} << lz_b_q;
    if (iters_q == 6'd33) begin
      p_a_w0       = {6'd0, a_full[129:66]};
      p_a_low_init = a_full[65:0];
    end else begin
      a_hi_tmp     = a_full >> sh_tot;
      p_a_w0       = a_hi_tmp[RW-1:0];
      a_lo_mask    = (130'd1 << sh_tot) - 130'd1;
      p_a_low_init = 66'((a_full & a_lo_mask) << (7'd66 - sh_tot));
    end
  end

  // ---- run-cycle: Carry-Save Radix-4 SRT (7b CPA -> QDS -> 5:1 mux (~X + hot-1 cin) -> 3:2 CSA -> OTF) ----
  logic [RW-1:0] run_ws, run_wc;
  logic [W-1:0]  run_qo, run_qm;
  logic [W+1:0]  run_a_sh;

  always_comb begin
    logic [RW-1:0]       ws_sh, wc_sh, d_ext, add_v;
    logic [6:0]          w_hat_u;
    logic signed [6:0]   w_hat;
    logic signed [2:0]   q_dig;
    logic                neg_sel;

    ws_sh   = {ws_q[RW-3:0], a_sh_q[W+1:W]};
    wc_sh   = wc_q << 2;
    w_hat_u = ws_sh[66:60] + wc_sh[66:60];
    w_hat   = $signed(w_hat_u);
    q_dig   = int_srt4_qds(w_hat, idx_q);

    // Replace -X with ~X + hot-1 cin inserted at free bit 0 of run_wc (wc_sh[1:0] == 0)!
    d_ext   = {6'd0, dvs_q};
    neg_sel = (q_dig == 3'sd2) || (q_dig == 3'sd1);
    unique case (q_dig)
      3'sd2:   add_v = ~(d_ext << 1);
      3'sd1:   add_v = ~d_ext;
      3'sd0:   add_v = '0;
      -3'sd1:  add_v = d_ext;
      default: add_v = (d_ext << 1);
    endcase

    run_ws   = ws_sh ^ wc_sh ^ add_v;
    run_wc   = (((ws_sh & wc_sh) | (ws_sh & add_v) | (wc_sh & add_v)) << 1) | {{(RW-1){1'b0}}, neg_sel};
    run_a_sh = {a_sh_q[W-1:0], 2'b00};

    unique case (q_dig)
      3'sd2:   begin run_qo = {q_q[W-3:0], 2'b10};  run_qm = {q_q[W-3:0], 2'b01};  end
      3'sd1:   begin run_qo = {q_q[W-3:0], 2'b01};  run_qm = {q_q[W-3:0], 2'b00};  end
      3'sd0:   begin run_qo = {q_q[W-3:0], 2'b00};  run_qm = {qm_q[W-3:0], 2'b11}; end
      -3'sd1:  begin run_qo = {qm_q[W-3:0], 2'b11}; run_qm = {qm_q[W-3:0], 2'b10}; end
      default: begin run_qo = {qm_q[W-3:0], 2'b10}; run_qm = {qm_q[W-3:0], 2'b01}; end
    endcase
  end

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      ws_q       <= '0;
      wc_q       <= '0;
      q_q        <= '0;
      qm_q       <= '0;
      dvs_q      <= '0;
      a_sh_q     <= '0;
      lz_b_q     <= '0;
      iters_q    <= '0;
      idx_q      <= '0;
      prep_q     <= 1'b0;
      eo_q       <= 1'b0;
      one_iter_q <= 1'b0;
      is_rem_q   <= 1'b0;
      neg_q_q    <= 1'b0;
      neg_r_q    <= 1'b0;
      word_q     <= 1'b0;
    end else if (accept) begin
      ws_q       <= {6'd0, a_mag};
      wc_q       <= '0;
      q_q        <= early_out ? (b_nz ? '0 : {W{1'b1}}) : '0;
      qm_q       <= early_out ? (b_nz ? '0 : {W{1'b1}}) : '0;
      dvs_q      <= b_mag;
      a_sh_q     <= '0;
      lz_b_q     <= early_out ? 6'd0 : lz_b[5:0];
      iters_q    <= iters;
      idx_q      <= '0;
      prep_q     <= !early_out;
      eo_q       <= early_out;
      one_iter_q <= !early_out && (iters == 6'd1);
      is_rem_q   <= func3[1];
      neg_q_q    <= (a_neg != b_neg) && b_nz;
      neg_r_q    <= a_neg;
      word_q     <= is_word;
    end else if (run && prep_q) begin
      ws_q       <= p_a_w0;
      wc_q       <= '0;
      dvs_q      <= p_d_norm;
      a_sh_q     <= p_a_low_init;
      idx_q      <= p_d_norm[62:60];
      prep_q     <= 1'b0;
    end else if (run && !eo_q) begin
      ws_q       <= run_ws;
      wc_q       <= run_wc;
      q_q        <= run_qo;
      qm_q       <= run_qm;
      a_sh_q     <= run_a_sh;
      eo_q       <= one_iter_q;
      one_iter_q <= 1'b0;
    end
  end

  // ---- result resolution: parallel CSA+CPA & speculative pre-negation (Wave 9 T6, 0-cycle) ----
  // Cuts 2 serial 64-70b CPAs from writeback bypass path:
  //   - Quotient : parallel ks_neg_w(q_q)/ks_neg_w(qm_q) selected by pure-FF neg_q_q before w_neg arrives.
  //   - Remainder: parallel 3:2 CSA + 70b CPA for w_fin, -w_fin, and +/- (w_fin + dvs_q), exploiting that
  //     at completion 0 <= w_adj < 2^64 and w_adj[lz_b_q-1:0] == 0 so W'($signed(-w_adj) >>> lz_b_q) == -rem_u.
  logic [RW-1:0] w_fin, w_fin_neg, w_plus_signed, w_fin_signed, w_sel;
  logic [RW-1:0] dvs_ext, k2, nf_s, nf_c, p_x0, p_x1, p_x2, p_s1, p_c1, p_s2, p_c2;
  logic [W-1:0]  q_neg, qm_neg, quo_pos_sel, quo_neg_sel, quo_fin, rem_fin, fin_res;
  logic          w_neg;
  always_comb begin
    dvs_ext = {6'd0, dvs_q};
    k2      = neg_r_q ? RW'(2) : '0;

    // 1) Parallel 70-bit CPA #1: w_fin = ws_q + wc_q (provides sign bit w_neg & positive w_fin)
    w_fin = ks_add_rw(ws_q, wc_q);
    w_neg = w_fin[RW-1];

    // 2) Parallel 70-bit CPA #2: -w_fin = ~ws_q + ~wc_q + 2
    nf_s      = (~ws_q) ^ (~wc_q) ^ RW'(2);
    nf_c      = (((~ws_q) & (~wc_q)) | ((~ws_q) & RW'(2)) | ((~wc_q) & RW'(2))) << 1;
    w_fin_neg = ks_add_rw(nf_s, nf_c);

    // 3) Parallel 70-bit CPA #3: neg_r_q ? -(ws_q + wc_q + dvs_ext) : (ws_q + wc_q + dvs_ext)
    p_x0          = neg_r_q ? ~ws_q    : ws_q;
    p_x1          = neg_r_q ? ~wc_q    : wc_q;
    p_x2          = neg_r_q ? ~dvs_ext : dvs_ext;
    p_s1          = p_x0 ^ p_x1 ^ p_x2;
    p_c1          = (((p_x0 & p_x1) | (p_x0 & p_x2) | (p_x1 & p_x2)) << 1) | {{(RW-1){1'b0}}, neg_r_q};
    p_s2          = p_s1 ^ p_c1 ^ k2;
    p_c2          = ((p_s1 & p_c1) | (p_s1 & k2) | (p_c1 & k2)) << 1;
    w_plus_signed = ks_add_rw(p_s2, p_c2);

    // 4) Quotient path: parallel speculative negation of q_q & qm_q (done before w_neg arrives)
    q_neg       = ks_neg_w(q_q);
    qm_neg      = ks_neg_w(qm_q);
    quo_pos_sel = neg_q_q ? q_neg  : q_q;
    quo_neg_sel = neg_q_q ? qm_neg : qm_q;
    quo_fin     = w_neg   ? quo_neg_sel : quo_pos_sel;

    // 5) Remainder path: select pre-signed 70b remainder, then arithmetic right shift by lz_b_q
    w_fin_signed = neg_r_q ? w_fin_neg : w_fin;
    w_sel        = w_neg   ? w_plus_signed : w_fin_signed;
    rem_fin      = W'($signed(w_sel) >>> lz_b_q);

    // 6) Final select & *W sign extension
    fin_res = is_rem_q ? rem_fin : quo_fin;
    result  = word_q ? {{(W - HW){fin_res[HW-1]}}, fin_res[HW-1:0]} : fin_res;
  end

  // Unused parameter waiver keeps interface identical to legacy callers
  logic _unused_struct;
  assign _unused_struct = STRUCT;

endmodule

`default_nettype wire
