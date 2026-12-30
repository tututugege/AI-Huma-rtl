// Ref: back-end/Lsu/RealLsuPipe.cpp  RealLsu (W6A 16x8 unary Kogge-Stone STA completion picker + Track 5B sidecar)
`default_nettype none

// STA write-back picker of the staged LSU: selects the oldest NST ready stores (`st_hi` >= head, then `st_lo` < head)
// via a 16x8 unary thermometer-coded Kogge-Stone prefix and unpacks 64-bit VA once via the 1-entry `sq_nc` sidecar.
module lp_wb_sta
  import ttg_cfg_pkg::*;
  import lp_pkg::*;
(
  /* verilator lint_off UNUSEDSIGNAL */  // only rob_idx/rob_flag/pf/ma/vaddr[40:0] read from sq
  input  lp_stq_t              sq [SQ],
  /* verilator lint_on UNUSEDSIGNAL */
  input  lp_stq_nc_t           sq_nc,
  input  logic [SQ-1:0]        st_hi,
  input  logic [SQ-1:0]        st_lo,
  output logic [SQ-1:0]        st_wb_go_vec,
  output logic [NST-1:0]       sta_valid,
  output logic [XLEN_BITS-1:0] sta_vaddr [NST],
  output logic [ROBW-1:0]      sta_rob [NST],
  output logic [NST-1:0]       sta_rob_flag,
  output logic [NST-1:0]       sta_pf,
  output logic [NST-1:0]       sta_ma
);

  localparam int STGW     = 8;
  localparam int STG_HALF = SQ / STGW;      // 8
  localparam int STG      = 2 * STG_HALF;   // 16
  localparam int STAVW    = SQW + 41;

  typedef struct packed {
    logic [ROBW-1:0] rob_idx;
    logic            rob_flag;
    logic            pf;
    logic            ma;
  } lp_sta_ctrl_t;
  localparam int STACW = $bits(lp_sta_ctrl_t);

  function automatic logic [3:0] unary_add4(input logic [3:0] a, input logic [3:0] b);
    logic [3:0] c;
    c[0] = a[0] | b[0];
    c[1] = a[1] | b[1] | (a[0] & b[0]);
    c[2] = a[2] | b[2] | (a[1] & b[0]) | (a[0] & b[1]);
    c[3] = a[3] | b[3] | (a[2] & b[0]) | (a[1] & b[1]) | (a[0] & b[2]);
    return c;
  endfunction

  function automatic logic [3:0] unary4(input logic [3:0] x);
    logic p01, p23, g01, g23;
    p01 = x[0] | x[1];
    p23 = x[2] | x[3];
    g01 = x[0] & x[1];
    g23 = x[2] & x[3];
    return {g01 & g23, (g01 & p23) | (g23 & p01), g01 | g23 | (p01 & p23), p01 | p23};
  endfunction

  function automatic logic unary_eq4(input logic [3:0] u, input int k);
    case (k)
      0:       return !u[0];
      1:       return u[0] && !u[1];
      2:       return u[1] && !u[2];
      3:       return u[2] && !u[3];
      default: return 1'b0;
    endcase
  endfunction

  logic [3:0]                   st_gc      [STG];
  logic [STG-1:0][NST-1:0][7:0] st_loc_oh;
  logic [STG-1:0][3:0]          st_inc0, st_inc1, st_inc2, st_inc3, st_inc4;
  logic [3:0]                   st_pre_in  [STG];
  logic [3:0]                   st_pre_tot;

  always_comb begin
    logic [2*SQ-1:0] st_ord;
    st_ord = {st_lo, st_hi};
    for (int g = 0; g < STG; g++) begin
      logic [7:0] x;
      logic [3:0] lo, hi, u_lo, u_hi;
      logic [3:0] lo_pre [4];
      logic [3:0] hi_pre [4];
      logic [3:0] lo_oh  [NST];
      logic [3:0] hi_oh  [NST];
      x    = st_ord[g*STGW +: STGW];
      lo   = x[3:0];
      hi   = x[7:4];
      u_lo = unary4(lo);
      u_hi = unary4(hi);
      st_gc[g] = unary_add4(u_lo, u_hi);

      lo_pre[0] = 4'b0000;
      lo_pre[1] = {3'b000, lo[0]};
      lo_pre[2] = {2'b00, lo[0] & lo[1], lo[0] | lo[1]};
      lo_pre[3] = {1'b0, lo[0] & lo[1] & lo[2],
                   (lo[0] & lo[1]) | (lo[0] & lo[2]) | (lo[1] & lo[2]),
                   lo[0] | lo[1] | lo[2]};
      hi_pre[0] = 4'b0000;
      hi_pre[1] = {3'b000, hi[0]};
      hi_pre[2] = {2'b00, hi[0] & hi[1], hi[0] | hi[1]};
      hi_pre[3] = {1'b0, hi[0] & hi[1] & hi[2],
                   (hi[0] & hi[1]) | (hi[0] & hi[2]) | (hi[1] & hi[2]),
                   hi[0] | hi[1] | hi[2]};
      for (int r = 0; r < NST; r++) begin
        logic [3:0] hi_r;
        hi_r = 4'b0000;
        for (int b = 0; b < 4; b++) begin
          lo_oh[r][b] = lo[b] && unary_eq4(lo_pre[b], r);
          hi_oh[r][b] = hi[b] && unary_eq4(hi_pre[b], r);
        end
        for (int q = 0; q <= r; q++) begin
          if (unary_eq4(u_lo, r - q)) hi_r = hi_r | hi_oh[q];
        end
        st_loc_oh[g][r] = {hi_r, lo_oh[r]};
      end
      st_inc0[g] = st_gc[g];
    end
    for (int g = 0; g < STG; g++) st_inc1[g] = (g >= 1) ? unary_add4(st_inc0[g - 1], st_inc0[g]) : st_inc0[g];
    for (int g = 0; g < STG; g++) st_inc2[g] = (g >= 2) ? unary_add4(st_inc1[g - 2], st_inc1[g]) : st_inc1[g];
    for (int g = 0; g < STG; g++) st_inc3[g] = (g >= 4) ? unary_add4(st_inc2[g - 4], st_inc2[g]) : st_inc2[g];
    for (int g = 0; g < STG; g++) st_inc4[g] = (g >= 8) ? unary_add4(st_inc3[g - 8], st_inc3[g]) : st_inc3[g];
    st_pre_in[0] = 4'b0000;
    for (int g = 1; g < STG; g++) st_pre_in[g] = st_inc4[g - 1];
    st_pre_tot = st_inc4[STG - 1];

    st_wb_go_vec = '0;
    for (int g = 0; g < STG_HALF; g++) begin
      for (int b = 0; b < STGW; b++) begin
        logic go_hi, go_lo;
        go_hi = 1'b0;
        go_lo = 1'b0;
        for (int r = 0; r < NST; r++) begin
          go_hi = go_hi | (st_loc_oh[g][r][b]            && !st_pre_in[g][NST - 1 - r]);
          go_lo = go_lo | (st_loc_oh[g + STG_HALF][r][b] && !st_pre_in[g + STG_HALF][NST - 1 - r]);
        end
        st_wb_go_vec[g*STGW + b] = go_hi | go_lo;
      end
    end
  end

  // W6A + Track 5B: parallel 8:1 group pre-mux + split ctrl/vaddr selects (47b {idx, va41})
  lp_sta_ctrl_t [STG-1:0][NST-1:0]    g_sta_ctrl;
  logic [STG-1:0][NST-1:0][STAVW-1:0] g_sta_va;
  always_comb begin
    for (int g = 0; g < STG; g++) begin
      int base_g;
      base_g = ((g < STG_HALF) ? g : (g - STG_HALF)) * STGW;
      for (int r = 0; r < NST; r++) begin
        logic [STACW-1:0] c_acc;
        logic [STAVW-1:0] v_acc;
        c_acc = '0;
        v_acc = '0;
        for (int b = 0; b < STGW; b++) begin
          lp_sta_ctrl_t     c_b;
          logic [STAVW-1:0] v_b;
          c_b = '{rob_idx: sq[base_g + b].rob_idx,
                  rob_flag: sq[base_g + b].rob_flag,
                  pf: sq[base_g + b].pf,
                  ma: sq[base_g + b].ma};
          v_b = STAVW'({SQW'(base_g + b), sq[base_g + b].vaddr[40:0]});
          c_acc = c_acc | ({STACW{st_loc_oh[g][r][b]}} & STACW'(c_b));
          v_acc = v_acc | ({STAVW{st_loc_oh[g][r][b]}} & v_b);
        end
        g_sta_ctrl[g][r] = lp_sta_ctrl_t'(c_acc);
        g_sta_va[g][r]   = v_acc;
      end
    end
  end

  always_comb begin
    for (int m = 0; m < NST; m++) begin
      logic [STACW-1:0] c_out;
      logic [STAVW-1:0] v_out;
      lp_sta_ctrl_t     c_sel;
      c_out = '0;
      v_out = '0;
      for (int g = 0; g < STG; g++) begin
        for (int r = 0; r <= m; r++) begin
          logic sel_c, sel_v;
          sel_c = unary_eq4(st_pre_in[g], m - r) && st_gc[g][r];
          sel_v = unary_eq4(st_pre_in[g], m - r) && st_gc[g][r];
          c_out = c_out | ({STACW{sel_c}} & STACW'(g_sta_ctrl[g][r]));
          v_out = v_out | ({STAVW{sel_v}} & g_sta_va[g][r]);
        end
      end
      c_sel           = lp_sta_ctrl_t'(c_out);
      sta_valid[m]    = st_pre_tot[m];
      sta_vaddr[m]    = stq_unpack_va(v_out[40:0], v_out[41 +: SQW], sq_nc);
      sta_rob[m]      = c_sel.rob_idx;
      sta_rob_flag[m] = c_sel.rob_flag;
      sta_pf[m]       = c_sel.pf;
      sta_ma[m]       = c_sel.ma;
    end
  end

endmodule

`default_nettype wire
