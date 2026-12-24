// Ref: back-end/Lsu/LsuPipeOutputs.cpp  RealLsu::cal / lsu2dis / lsu2rob (free ldmeta, RQ active, STQ tail/free)
`default_nettype none

// Views of the LSU queues for dispatch (free ldmeta[64] slots, STQ tail / free count), ISU (RQ[24] active count),
// and the ROB (committed store pending).
// OPT-D1c: o_ldq_free, o_stq_tail, o_stq_tail_flag, o_stq_free are 0-level registered FFs from lp_ldmeta/lp_ptr;
// W7-B: replaces 6-stage binary-adder ttg_pick_k(64,6) + 64-way onehot_to_idx with an 8x8 6-bit unary thermometer
// 3-stage Kogge-Stone prefix picker + parallel per-group local 3b index pre-encode (strictly 0-cycle bit-exact).
module lp_out
  import ttg_cfg_pkg::*;
  import lp_pkg::*;
(
  input  logic [LM-1:0]       meta_empty,
  input  logic [CNTW-1:0]     meta_free_cnt_q,
  input  logic [LQ-1:0]       rq_empty,
  input  logic [CNTW-1:0]     tail_tag_q,
  input  logic [CNTW-1:0]     stq_free_q,
  input  logic [CNTW-1:0]     ccount_q,
  input  logic                wcb_any_valid,
  output logic [SQW-1:0]      o_stq_tail,
  output logic                o_stq_tail_flag,
  output logic [CNTW-1:0]     o_stq_free,
  output logic [CNTW-1:0]     o_ldq_free,
  output logic [NDIS-1:0]     o_ldq_alloc_valid,
  output logic [LMW-1:0]      o_ldq_alloc_idx [NDIS],
  output logic [RQCW-1:0]     o_rq_active,
  output logic                o_committed_store_pending
);

  logic [LMW-1:0]     ld_free_ix [NDIS_LD];
  logic [NDIS_LD-1:0] ld_free_v;

  // W7-B: 8x8 unary thermometer-coded (6b >=1..>=6) Kogge-Stone 64->6 picker (EXP-094 safe: all packed stage vectors)
  if ((LM == 64) && (NDIS_LD == 6)) begin : g_unary64x6
    function automatic logic [3:0] unary4(input logic [3:0] x);
      logic p01, p23, g01, g23;
      p01 = x[0] | x[1];
      p23 = x[2] | x[3];
      g01 = x[0] & x[1];
      g23 = x[2] & x[3];
      return {g01 & g23, (g01 & p23) | (g23 & p01), g01 | g23 | (p01 & p23), p01 | p23};
    endfunction

    function automatic logic [5:0] unary_add4_to6(input logic [3:0] a, input logic [3:0] b);
      logic [5:0] c;
      c[0] = a[0] | b[0];
      c[1] = a[1] | b[1] | (a[0] & b[0]);
      c[2] = a[2] | b[2] | (a[1] & b[0]) | (a[0] & b[1]);
      c[3] = a[3] | b[3] | (a[2] & b[0]) | (a[1] & b[1]) | (a[0] & b[2]);
      c[4] = (a[3] & b[0]) | (a[2] & b[1]) | (a[1] & b[2]) | (a[0] & b[3]);
      c[5] = (a[3] & b[1]) | (a[2] & b[2]) | (a[1] & b[3]);
      return c;
    endfunction

    function automatic logic [5:0] unary_add6(input logic [5:0] a, input logic [5:0] b);
      logic [5:0] c;
      c[0] = a[0] | b[0];
      c[1] = a[1] | b[1] | (a[0] & b[0]);
      c[2] = a[2] | b[2] | (a[1] & b[0]) | (a[0] & b[1]);
      c[3] = a[3] | b[3] | (a[2] & b[0]) | (a[1] & b[1]) | (a[0] & b[2]);
      c[4] = a[4] | b[4] | (a[3] & b[0]) | (a[2] & b[1]) | (a[1] & b[2]) | (a[0] & b[3]);
      c[5] = a[5] | b[5] | (a[4] & b[0]) | (a[3] & b[1]) | (a[2] & b[2]) | (a[1] & b[3]) | (a[0] & b[4]);
      return c;
    endfunction

    // Exact 2-bit index of rank r = 0..3 inside a 4-bit nibble (0 if fewer than r+1 bits set)
    function automatic logic [3:0][1:0] nibble_pick4(input logic [3:0] n);
      logic [3:0][3:0] oh;
      logic [3:0][1:0] ix;
      logic            s01, c01, one02, two02;
      s01   = n[0] ^ n[1];
      c01   = n[0] & n[1];
      one02 = (n[0] & !n[1] & !n[2]) | (!n[0] & n[1] & !n[2]) | (!n[0] & !n[1] & n[2]);
      two02 = (n[0] & n[1] & !n[2]) | (n[0] & !n[1] & n[2]) | (!n[0] & n[1] & n[2]);

      oh = '0;
      oh[0][0] = n[0];
      oh[0][1] = n[1] & !n[0];
      oh[0][2] = n[2] & !n[1] & !n[0];
      oh[0][3] = n[3] & !n[2] & !n[1] & !n[0];

      oh[1][1] = n[1] & n[0];
      oh[1][2] = n[2] & s01;
      oh[1][3] = n[3] & one02;

      oh[2][2] = n[2] & c01;
      oh[2][3] = n[3] & two02;

      oh[3][3] = n[3] & n[2] & n[1] & n[0];

      for (int r = 0; r < 4; r++) begin
        ix[r][0] = oh[r][1] | oh[r][3];
        ix[r][1] = oh[r][2] | oh[r][3];
      end
      return ix;
    endfunction

    logic [7:0][5:0]      gc, inc0, inc1, inc2, inc3, pre, pre_eq;
    logic [7:0][5:0][2:0] loc_idx_qual;

    always_comb begin
      for (int g = 0; g < 8; g++) begin
        logic [7:0]      x;
        logic [3:0]      lo, hi, u_lo, u_hi;
        logic [4:0]      lo_eq;
        logic [3:0][1:0] lo_ix, hi_ix;
        x     = meta_empty[g * 8 +: 8];
        lo    = x[3:0];
        hi    = x[7:4];
        u_lo  = unary4(lo);
        u_hi  = unary4(hi);
        gc[g] = unary_add4_to6(u_lo, u_hi);
        lo_ix = nibble_pick4(lo);
        hi_ix = nibble_pick4(hi);

        lo_eq[0] = !u_lo[0];
        lo_eq[1] =  u_lo[0] && !u_lo[1];
        lo_eq[2] =  u_lo[1] && !u_lo[2];
        lo_eq[3] =  u_lo[2] && !u_lo[3];
        lo_eq[4] =  u_lo[3];

        // Pre-qualified local 3-bit index for ranks r = 0..5 (guaranteed 0 when gc[g][r] == 0)
        for (int r = 0; r < 6; r++) begin
          logic [2:0] hi_sel;
          hi_sel = 3'd0;
          for (int c = 0; c <= 4; c++) begin
            if ((r >= c) && ((r - c) < 4)) begin
              if (lo_eq[c] && u_hi[r - c]) hi_sel = hi_sel | {1'b1, hi_ix[r - c]};
            end
          end
          if (r < 4) loc_idx_qual[g][r] = u_lo[r] ? {1'b0, lo_ix[r]} : hi_sel;
          else       loc_idx_qual[g][r] = hi_sel;
        end
        inc0[g] = gc[g];
      end

      // 3-stage Kogge-Stone unary prefix over 8 groups (separate stage vars: 0 ALWCOMBORDER)
      for (int g = 0; g < 8; g++) inc1[g] = (g >= 1) ? unary_add6(inc0[g - 1], inc0[g]) : inc0[g];
      for (int g = 0; g < 8; g++) inc2[g] = (g >= 2) ? unary_add6(inc1[g - 2], inc1[g]) : inc1[g];
      for (int g = 0; g < 8; g++) inc3[g] = (g >= 4) ? unary_add6(inc2[g - 4], inc2[g]) : inc2[g];

      pre[0] = 6'b000000;
      for (int g = 1; g < 8; g++) pre[g] = inc3[g - 1];
      ld_free_v = inc3[7];

      for (int g = 0; g < 8; g++) begin
        pre_eq[g][0] = !pre[g][0];
        for (int c = 1; c < 6; c++) pre_eq[g][c] = pre[g][c - 1] && !pre[g][c];
      end

      for (int k = 0; k < 6; k++) begin
        logic [2:0] hi3, lo3;
        hi3 = 3'd0;
        lo3 = 3'd0;
        for (int g = 0; g < 8; g++) begin
          logic       ghit;
          logic [2:0] glo;
          ghit = !pre[g][k] && inc3[g][k];
          hi3  = hi3 | ({3{ghit}} & 3'(g));
          glo  = 3'd0;
          for (int c = 0; c <= k; c++) begin
            glo = glo | ({3{pre_eq[g][c]}} & loc_idx_qual[g][k - c]);
          end
          lo3 = lo3 | glo;
        end
        ld_free_ix[k] = {hi3, lo3};
      end
    end
  end else begin : g_generic
    /* verilator lint_off UNUSEDSIGNAL */  // primitive output not needed here
    logic [LM-1:0] ld_free_oh [NDIS_LD];
    /* verilator lint_on UNUSEDSIGNAL */
    lp_pickn #(.N(LM), .K(NDIS_LD)) u_alloc (.vec(meta_empty), .onehot(ld_free_oh), .idx(ld_free_ix), .v(ld_free_v));
  end

  // Active ReplayQueue[24] occupancy for IQ_MEM load admission credit flow
  ttg_popcount #(.N(LQ), .CW(RQCW)) u_rqact (.bits(~rq_empty), .count(o_rq_active));

  assign o_ldq_free      = meta_free_cnt_q;
  assign o_stq_tail      = tail_tag_q[SQW-1:0];
  assign o_stq_tail_flag = tail_tag_q[SQW];
  assign o_stq_free      = stq_free_q;
  assign o_committed_store_pending = (ccount_q != '0) || wcb_any_valid;

  always_comb begin
    o_ldq_alloc_valid = '0;
    for (int i = 0; i < NDIS; i++) o_ldq_alloc_idx[i] = '0;
    for (int i = 0; i < NDIS_LD; i++) begin
      o_ldq_alloc_valid[i] = ld_free_v[i];
      o_ldq_alloc_idx[i]   = ld_free_ix[i];
    end
  end

endmodule

`default_nettype wire
