// Ref: back-end/Lsu/RealLsuPipe.cpp  RealLsu (Track B + v4a_2p2_lsu2 direct-vector 9-class WBP 2-picker)
`default_nettype none

// Bank-aware direct-vector WBP 2-picker of the staged LSU (WBP_NBANK = 8, WBP_NCLS = 9):
//   - Primary 24 -> (first, second) picker on E = elig0_vec + 8 parallel 24 -> first-only pickers on E & ~cls[b]
//   - 3x8 parallel pre-mux of dest/de, res/extract_data, and LR payload -> single 9:1 one-hot selection for Pick 1
module lp_wb_wbp
  import ttg_cfg_pkg::*;
  import lp_pkg::*;
(
  input  logic [WBP_NCLS-1:0][LQ-1:0]  wbp_cls_in,
  input  logic [WBP_NBANK-1:0]         rem_ge1_all,
  input  logic [WBP_NBANK-1:0]         rem_ge2_all,
  /* verilator lint_off UNUSEDSIGNAL */  // only WB payload fields read from ldq_q
  input  lp_ldq_t                      ldq_q [LQ],
  /* verilator lint_on UNUSEDSIGNAL */
  input  logic [XLEN_BITS-1:0]         ldq_res [LQ],
  output logic                         wp_pv0,
  output logic [LQ-1:0]                wp_oh0,
  output logic                         wp_pv1,
  output logic [LQ-1:0]                wp_oh1,
  output logic                         sec_pv,
  output logic [WBP_NBANK-1:0]         nob_pv,
  output logic [PRFW-1:0]              p0_dest,
  output logic                         p0_de,
  output logic [XLEN_BITS-1:0]         p0_val,
  output logic                         p0_isw,
  output logic                         p0_ish,
  output lp_wb_lr_t                    p0_lr,
  output logic [PRFW-1:0]              sec_dest,
  output logic                         sec_de,
  output logic [XLEN_BITS-1:0]         sec_val,
  output logic                         sec_isw,
  output logic                         sec_ish,
  output lp_wb_lr_t                    sec_lr,
  output logic [PRFW-1:0]              nob_dest [WBP_NBANK],
  output logic [WBP_NBANK-1:0]         nob_de,
  output logic [XLEN_BITS-1:0]         nob_val  [WBP_NBANK],
  output logic [WBP_NBANK-1:0]         nob_isw,
  output logic [WBP_NBANK-1:0]         nob_ish,
  output lp_wb_lr_t                    nob_lr   [WBP_NBANK],
  output logic [WBP_NBANK-1:0]         win0_in_b,
  output logic [WBP_NBANK-1:0]         exh_b,
  output logic                         no_exh
);

  localparam int NBANK = WBP_NBANK;
  localparam int NCLS  = WBP_NCLS;
  localparam int WBDW  = $bits(lp_wb_dst_t);
  localparam int WBRW  = $bits(lp_wb_res_t);
  localparam int WBLW  = $bits(lp_wb_lr_t);

  logic [LQ-1:0] elig0_vec;
  logic [LQ-1:0] elig_nob [NBANK];
  always_comb begin
    // Build E = elig0_vec and NBANK x E_no[b] = E & ~cls[b] in parallel (2 gates from pure-FF wbp_cls_in & rem_ge1)
    elig0_vec = wbp_cls_in[NCLS - 1];
    for (int b = 0; b < NBANK; b++) begin
      elig0_vec = elig0_vec | ({LQ{rem_ge1_all[b]}} & wbp_cls_in[b]);
    end
    for (int b = 0; b < NBANK; b++) begin
      logic [LQ-1:0] v_nb;
      v_nb = wbp_cls_in[NCLS - 1];
      for (int c = 0; c < NBANK; c++) begin
        if (c != b) v_nb = v_nb | ({LQ{rem_ge1_all[c]}} & wbp_cls_in[c]);
      end
      elig_nob[b] = v_nb;
    end
  end

  logic [WBDW-1:0] ldq_dst_v [LQ];
  logic [WBRW-1:0] ldq_res_v [LQ];
  logic [WBLW-1:0] ldq_lr_v  [LQ];

  always_comb begin
    for (int e = 0; e < LQ; e++) begin
      logic       flt_e;
      lp_wb_dst_t d_e;
      lp_wb_res_t r_e;
      lp_wb_lr_t  l_e;
      flt_e = ldq_q[e].pf || ldq_q[e].ma;
      d_e   = '{dest: flt_e ? PRFW'(0) : ldq_q[e].dest_preg,
                de:   !flt_e && (ldq_q[e].dest_preg != '0)};
      r_e   = '{res:     flt_e ? ldq_q[e].vaddr : ldq_res[e],
                func3:   ldq_q[e].func3,
                raw_off: ldq_q[e].rwait[OW-1:0],
                res_raw: flt_e ? 1'b0 : ldq_q[e].res_raw};
      l_e   = '{lr_ok:    ldq_q[e].lrsc && !flt_e,
                paddr:    ldq_q[e].paddr,
                rob_idx:  ldq_q[e].rob_idx,
                rob_flag: ldq_q[e].rob_flag};
      ldq_dst_v[e] = WBDW'(d_e);
      ldq_res_v[e] = WBRW'(r_e);
      ldq_lr_v[e]  = WBLW'(l_e);
    end
  end

  logic [LQ-1:0]    sec_oh;
  logic [LQ-1:0]    nob_oh [NBANK];
  logic [NBANK-1:0] win0_is_b;

  if (LQ == 24) begin : g_wbp_dir24
    // 1) Primary 24 -> (first, second) picker on E = elig0_vec + parallel 3x8 pre-muxes + group win0_in_b/exh
    logic [2:0]             e_gv1, e_gv2;
    logic [2:0][7:0]        e_goh1, e_goh2;
    logic [2:0][NBANK-1:0]  e_gwin0_raw, e_gwin0_b;
    logic [WBDW-1:0]        e_gd1 [3], e_gd2 [3];
    logic [WBRW-1:0]        e_gr1 [3], e_gr2 [3];
    logic [WBLW-1:0]        e_gl1 [3], e_gl2 [3];

    always_comb begin
      for (int g = 0; g < 3; g++) begin
        logic [7:0] x, oh1_g, oh2_g;
        logic [3:0] lo, hi, lo1, lo2, hi1, hi2;
        logic       lo_v1, lo_v2, hi_v1, hi_v2;
        x  = elig0_vec[g*8 +: 8];
        lo = x[3:0];
        hi = x[7:4];
        lo_v1  = |lo;
        lo_v2  = (lo[0] & (|lo[3:1])) | (lo[1] & (|lo[3:2])) | (lo[2] & lo[3]);
        lo1[0] = lo[0];
        lo1[1] = lo[1] & !lo[0];
        lo1[2] = lo[2] & !lo[1] & !lo[0];
        lo1[3] = lo[3] & !lo[2] & !lo[1] & !lo[0];
        lo2[0] = 1'b0;
        lo2[1] = lo[1] & lo[0];
        lo2[2] = lo[2] & (lo[0] ^ lo[1]);
        lo2[3] = lo[3] & ((lo[0] & !lo[1] & !lo[2]) | (!lo[0] & lo[1] & !lo[2]) | (!lo[0] & !lo[1] & lo[2]));

        hi_v1  = |hi;
        hi_v2  = (hi[0] & (|hi[3:1])) | (hi[1] & (|hi[3:2])) | (hi[2] & hi[3]);
        hi1[0] = hi[0];
        hi1[1] = hi[1] & !hi[0];
        hi1[2] = hi[2] & !hi[1] & !hi[0];
        hi1[3] = hi[3] & !hi[2] & !hi[1] & !hi[0];
        hi2[0] = 1'b0;
        hi2[1] = hi[1] & hi[0];
        hi2[2] = hi[2] & (hi[0] ^ hi[1]);
        hi2[3] = hi[3] & ((hi[0] & !hi[1] & !hi[2]) | (!hi[0] & hi[1] & !hi[2]) | (!hi[0] & !hi[1] & hi[2]));

        e_gv1[g]  = lo_v1 | hi_v1;
        e_gv2[g]  = lo_v2 | (lo_v1 & hi_v1) | hi_v2;
        oh1_g     = lo_v1 ? {4'd0, lo1} : {hi1, 4'd0};
        oh2_g     = lo_v2 ? {4'd0, lo2} : (lo_v1 ? {hi1, 4'd0} : {hi2, 4'd0});
        e_goh1[g] = oh1_g;
        e_goh2[g] = oh2_g;
        for (int b = 0; b < NBANK; b++) begin
          logic lo_wb, hi_wb, raw_wb;
          lo_wb             = |(lo1 & wbp_cls_in[b][g*8 +: 4]);
          hi_wb             = |(hi1 & wbp_cls_in[b][g*8 + 4 +: 4]);
          raw_wb            = lo_v1 ? lo_wb : hi_wb;
          e_gwin0_raw[g][b] = raw_wb;
          e_gwin0_b[g][b]   = raw_wb && !rem_ge2_all[b];
        end
      end
    end

    for (genvar g = 0; g < 3; g++) begin : g_e_grp
      logic [WBDW-1:0] gd_vec [8];
      logic [WBRW-1:0] gr_vec [8];
      logic [WBLW-1:0] gl_vec [8];
      always_comb begin
        for (int i = 0; i < 8; i++) begin
          gd_vec[i] = ldq_dst_v[g*8 + i];
          gr_vec[i] = ldq_res_v[g*8 + i];
          gl_vec[i] = ldq_lr_v[g*8 + i];
        end
      end
      ttg_onehot_mux #(.N(8), .W(WBDW)) u_ed1 (.sel(e_goh1[g]), .data(gd_vec), .out(e_gd1[g]));
      ttg_onehot_mux #(.N(8), .W(WBDW)) u_ed2 (.sel(e_goh2[g]), .data(gd_vec), .out(e_gd2[g]));
      ttg_onehot_mux #(.N(8), .W(WBRW)) u_er1 (.sel(e_goh1[g]), .data(gr_vec), .out(e_gr1[g]));
      ttg_onehot_mux #(.N(8), .W(WBRW)) u_er2 (.sel(e_goh2[g]), .data(gr_vec), .out(e_gr2[g]));
      ttg_onehot_mux #(.N(8), .W(WBLW)) u_el1 (.sel(e_goh1[g]), .data(gl_vec), .out(e_gl1[g]));
      ttg_onehot_mux #(.N(8), .W(WBLW)) u_el2 (.sel(e_goh2[g]), .data(gl_vec), .out(e_gl2[g]));
    end

    always_comb begin
      logic            s1_0, s1_1, s1_2;
      logic            s2_g0_2, s2_g1_1, s2_g1_2, s2_g2_1, s2_g2_2;
      logic [WBDW-1:0] d1_b, d2_b;
      logic [WBRW-1:0] r1_b, r2_b;
      logic [WBLW-1:0] l1_b, l2_b;
      lp_wb_dst_t      d1_s, d2_s;
      lp_wb_res_t      r1_s, r2_s;
      s1_0    = e_gv1[0];
      s1_1    = !e_gv1[0] & e_gv1[1];
      s1_2    = !e_gv1[0] & !e_gv1[1] & e_gv1[2];
      s2_g0_2 = e_gv2[0];
      s2_g1_1 = !e_gv2[0] & e_gv1[0] & e_gv1[1];
      s2_g1_2 = !e_gv1[0] & e_gv2[1];
      s2_g2_1 = ((!e_gv2[0] & e_gv1[0] & !e_gv1[1]) | (!e_gv1[0] & !e_gv2[1] & e_gv1[1])) & e_gv1[2];
      s2_g2_2 = !e_gv1[0] & !e_gv1[1] & e_gv2[2];

      wp_pv0  = |e_gv1;
      sec_pv  = e_gv2[0] | (e_gv1[0] & (e_gv1[1] | e_gv1[2])) | e_gv2[1] | (e_gv1[1] & e_gv1[2]) | e_gv2[2];
      wp_oh0  = s1_0 ? {16'd0, e_goh1[0]} : (s1_1 ? {8'd0, e_goh1[1], 8'd0} : {e_goh1[2], 16'd0});
      sec_oh  = s2_g0_2 ? {16'd0, e_goh2[0]}
              : (s2_g1_1 ? {8'd0, e_goh1[1], 8'd0}
              : (s2_g1_2 ? {8'd0, e_goh2[1], 8'd0}
              : (s2_g2_1 ? {e_goh1[2], 16'd0} : {e_goh2[2], 16'd0})));

      win0_in_b = ({NBANK{s1_0}} & e_gwin0_raw[0]) |
                  ({NBANK{s1_1}} & e_gwin0_raw[1]) |
                  ({NBANK{s1_2}} & e_gwin0_raw[2]);
      win0_is_b = ({NBANK{s1_0}} & e_gwin0_b[0]) |
                  ({NBANK{s1_1}} & e_gwin0_b[1]) |
                  ({NBANK{s1_2}} & e_gwin0_b[2]);

      d1_b    = ({WBDW{s1_0}} & e_gd1[0]) | ({WBDW{s1_1}} & e_gd1[1]) | ({WBDW{s1_2}} & e_gd1[2]);
      d2_b    = ({WBDW{s2_g0_2}} & e_gd2[0]) | ({WBDW{s2_g1_1}} & e_gd1[1]) | ({WBDW{s2_g1_2}} & e_gd2[1]) |
                ({WBDW{s2_g2_1}} & e_gd1[2]) | ({WBDW{s2_g2_2}} & e_gd2[2]);
      r1_b    = ({WBRW{s1_0}} & e_gr1[0]) | ({WBRW{s1_1}} & e_gr1[1]) | ({WBRW{s1_2}} & e_gr1[2]);
      r2_b    = ({WBRW{s2_g0_2}} & e_gr2[0]) | ({WBRW{s2_g1_1}} & e_gr1[1]) | ({WBRW{s2_g1_2}} & e_gr2[1]) |
                ({WBRW{s2_g2_1}} & e_gr1[2]) | ({WBRW{s2_g2_2}} & e_gr2[2]);
      l1_b    = ({WBLW{s1_0}} & e_gl1[0]) | ({WBLW{s1_1}} & e_gl1[1]) | ({WBLW{s1_2}} & e_gl1[2]);
      l2_b    = ({WBLW{s2_g0_2}} & e_gl2[0]) | ({WBLW{s2_g1_1}} & e_gl1[1]) | ({WBLW{s2_g1_2}} & e_gl2[1]) |
                ({WBLW{s2_g2_1}} & e_gl1[2]) | ({WBLW{s2_g2_2}} & e_gl2[2]);

      d1_s     = lp_wb_dst_t'(d1_b);
      d2_s     = lp_wb_dst_t'(d2_b);
      r1_s     = lp_wb_res_t'(r1_b);
      r2_s     = lp_wb_res_t'(r2_b);
      p0_dest  = d1_s.dest;
      p0_de    = d1_s.de;
      sec_dest = d2_s.dest;
      sec_de   = d2_s.de;
      p0_val   = r1_s.res_raw ? extract_data(r1_s.res, r1_s.raw_off, r1_s.func3) : r1_s.res;
      sec_val  = r2_s.res_raw ? extract_data(r2_s.res, r2_s.raw_off, r2_s.func3) : r2_s.res;
      p0_isw   = (r1_s.func3[1:0] == 2'd2);
      sec_isw  = (r2_s.func3[1:0] == 2'd2);
      p0_ish   = (r1_s.func3[1:0] == 2'd1);
      sec_ish  = (r2_s.func3[1:0] == 2'd1);
      p0_lr    = lp_wb_lr_t'(l1_b);
      sec_lr   = lp_wb_lr_t'(l2_b);
    end

    // 2) NBANK lightweight 24 -> first-only pickers on E_no[b] = E & ~cls[b] (parallel with primary picker!)
    for (genvar b = 0; b < NBANK; b++) begin : g_nob
      logic [2:0]      nb_gv1;
      logic [2:0][7:0] nb_goh1;
      logic [WBDW-1:0] nb_gd [3];
      logic [WBRW-1:0] nb_gr [3];
      logic [WBLW-1:0] nb_gl [3];

      always_comb begin
        for (int g = 0; g < 3; g++) begin
          logic [7:0] x;
          logic [3:0] lo, hi, lo1, hi1;
          logic       lo_v1, hi_v1;
          x  = elig_nob[b][g*8 +: 8];
          lo = x[3:0];
          hi = x[7:4];
          lo_v1  = |lo;
          lo1[0] = lo[0];
          lo1[1] = lo[1] & !lo[0];
          lo1[2] = lo[2] & !lo[1] & !lo[0];
          lo1[3] = lo[3] & !lo[2] & !lo[1] & !lo[0];
          hi_v1  = |hi;
          hi1[0] = hi[0];
          hi1[1] = hi[1] & !hi[0];
          hi1[2] = hi[2] & !hi[1] & !hi[0];
          hi1[3] = hi[3] & !hi[2] & !hi[1] & !hi[0];
          nb_gv1[g]  = lo_v1 | hi_v1;
          nb_goh1[g] = lo_v1 ? {4'd0, lo1} : {hi1, 4'd0};
        end
      end

      for (genvar g = 0; g < 3; g++) begin : g_nb_grp
        logic [WBDW-1:0] gd_vec [8];
        logic [WBRW-1:0] gr_vec [8];
        logic [WBLW-1:0] gl_vec [8];
        always_comb begin
          for (int i = 0; i < 8; i++) begin
            gd_vec[i] = ldq_dst_v[g*8 + i];
            gr_vec[i] = ldq_res_v[g*8 + i];
            gl_vec[i] = ldq_lr_v[g*8 + i];
          end
        end
        ttg_onehot_mux #(.N(8), .W(WBDW)) u_nbd (.sel(nb_goh1[g]), .data(gd_vec), .out(nb_gd[g]));
        ttg_onehot_mux #(.N(8), .W(WBRW)) u_nbr (.sel(nb_goh1[g]), .data(gr_vec), .out(nb_gr[g]));
        ttg_onehot_mux #(.N(8), .W(WBLW)) u_nbl (.sel(nb_goh1[g]), .data(gl_vec), .out(nb_gl[g]));
      end

      always_comb begin
        logic            s0, s1, s2;
        logic [WBDW-1:0] d_b;
        logic [WBRW-1:0] r_b;
        logic [WBLW-1:0] l_b;
        lp_wb_dst_t      d_s;
        lp_wb_res_t      r_s;
        s0 = nb_gv1[0];
        s1 = !nb_gv1[0] & nb_gv1[1];
        s2 = !nb_gv1[0] & !nb_gv1[1] & nb_gv1[2];
        nob_pv[b]   = |nb_gv1;
        nob_oh[b]   = s0 ? {16'd0, nb_goh1[0]} : (s1 ? {8'd0, nb_goh1[1], 8'd0} : {nb_goh1[2], 16'd0});
        d_b         = ({WBDW{s0}} & nb_gd[0]) | ({WBDW{s1}} & nb_gd[1]) | ({WBDW{s2}} & nb_gd[2]);
        r_b         = ({WBRW{s0}} & nb_gr[0]) | ({WBRW{s1}} & nb_gr[1]) | ({WBRW{s2}} & nb_gr[2]);
        l_b         = ({WBLW{s0}} & nb_gl[0]) | ({WBLW{s1}} & nb_gl[1]) | ({WBLW{s2}} & nb_gl[2]);
        d_s         = lp_wb_dst_t'(d_b);
        r_s         = lp_wb_res_t'(r_b);
        nob_dest[b] = d_s.dest;
        nob_de[b]   = d_s.de;
        nob_val[b]  = r_s.res_raw ? extract_data(r_s.res, r_s.raw_off, r_s.func3) : r_s.res;
        nob_isw[b]  = (r_s.func3[1:0] == 2'd2);
        nob_ish[b]  = (r_s.func3[1:0] == 2'd1);
        nob_lr[b]   = lp_wb_lr_t'(l_b);
      end
    end
  end else begin : g_wbp_dir_gen
    logic [LQ-1:0]   rem_e;
    logic [WBDW-1:0] d0_b, d1_b;
    logic [WBRW-1:0] r0_b, r1_b;
    logic [WBLW-1:0] l0_b, l1_b;
    ttg_first_set #(.N(LQ)) u_e0 (.req(elig0_vec), .onehot(wp_oh0), .any(wp_pv0));
    assign rem_e = elig0_vec & ~wp_oh0;
    ttg_first_set #(.N(LQ)) u_e1 (.req(rem_e),     .onehot(sec_oh), .any(sec_pv));
    ttg_onehot_mux #(.N(LQ), .W(WBDW)) u_d0 (.sel(wp_oh0), .data(ldq_dst_v), .out(d0_b));
    ttg_onehot_mux #(.N(LQ), .W(WBDW)) u_d1 (.sel(sec_oh), .data(ldq_dst_v), .out(d1_b));
    ttg_onehot_mux #(.N(LQ), .W(WBRW)) u_r0 (.sel(wp_oh0), .data(ldq_res_v), .out(r0_b));
    ttg_onehot_mux #(.N(LQ), .W(WBRW)) u_r1 (.sel(sec_oh), .data(ldq_res_v), .out(r1_b));
    ttg_onehot_mux #(.N(LQ), .W(WBLW)) u_l0 (.sel(wp_oh0), .data(ldq_lr_v),  .out(l0_b));
    ttg_onehot_mux #(.N(LQ), .W(WBLW)) u_l1 (.sel(sec_oh), .data(ldq_lr_v),  .out(l1_b));
    always_comb begin
      lp_wb_dst_t d0_s, d1_s;
      lp_wb_res_t r0_s, r1_s;
      d0_s = lp_wb_dst_t'(d0_b); d1_s = lp_wb_dst_t'(d1_b);
      r0_s = lp_wb_res_t'(r0_b); r1_s = lp_wb_res_t'(r1_b);
      p0_dest = d0_s.dest; p0_de = d0_s.de; sec_dest = d1_s.dest; sec_de = d1_s.de;
      p0_val  = r0_s.res_raw ? extract_data(r0_s.res, r0_s.raw_off, r0_s.func3) : r0_s.res;
      sec_val = r1_s.res_raw ? extract_data(r1_s.res, r1_s.raw_off, r1_s.func3) : r1_s.res;
      p0_isw  = (r0_s.func3[1:0] == 2'd2); sec_isw = (r1_s.func3[1:0] == 2'd2);
      p0_ish  = (r0_s.func3[1:0] == 2'd1); sec_ish = (r1_s.func3[1:0] == 2'd1);
      p0_lr   = lp_wb_lr_t'(l0_b); sec_lr = lp_wb_lr_t'(l1_b);
      for (int b = 0; b < NBANK; b++) begin
        win0_in_b[b] = |(wp_oh0 & wbp_cls_in[b]);
        win0_is_b[b] = win0_in_b[b];
      end
    end
    for (genvar b = 0; b < NBANK; b++) begin : g_nob_gen
      logic [WBDW-1:0] db_b;
      logic [WBRW-1:0] rb_b;
      logic [WBLW-1:0] lb_b;
      ttg_first_set #(.N(LQ)) u_nb (.req(elig_nob[b]), .onehot(nob_oh[b]), .any(nob_pv[b]));
      ttg_onehot_mux #(.N(LQ), .W(WBDW)) u_nbd (.sel(nob_oh[b]), .data(ldq_dst_v), .out(db_b));
      ttg_onehot_mux #(.N(LQ), .W(WBRW)) u_nbr (.sel(nob_oh[b]), .data(ldq_res_v), .out(rb_b));
      ttg_onehot_mux #(.N(LQ), .W(WBLW)) u_nbl (.sel(nob_oh[b]), .data(ldq_lr_v),  .out(lb_b));
      always_comb begin
        lp_wb_dst_t ds;
        lp_wb_res_t rs;
        ds = lp_wb_dst_t'(db_b); rs = lp_wb_res_t'(rb_b);
        nob_dest[b] = ds.dest; nob_de[b] = ds.de;
        nob_val[b]  = rs.res_raw ? extract_data(rs.res, rs.raw_off, rs.func3) : rs.res;
        nob_isw[b]  = (rs.func3[1:0] == 2'd2);
        nob_ish[b]  = (rs.func3[1:0] == 2'd1);
        nob_lr[b]   = lp_wb_lr_t'(lb_b);
      end
    end
  end

  // Single (NBANK+1):1 one-hot selection for Pick 1: no_exh -> sec_*, exh_b[b] -> nob_*[b]
  // Note: when LQ==24, win0_is_b already includes && !rem_ge2_all[b] pre-folded inside each 4-bit half-group!
  always_comb begin
    for (int b = 0; b < NBANK; b++) begin
      exh_b[b] = (LQ == 24) ? win0_is_b[b] : (win0_is_b[b] && !rem_ge2_all[b]);
    end
    no_exh = ~(|exh_b);
    wp_pv1 = (no_exh && sec_pv) || (|(exh_b & nob_pv));
    wp_oh1 = {LQ{no_exh}} & sec_oh;
    for (int b = 0; b < NBANK; b++) begin
      wp_oh1 = wp_oh1 | ({LQ{exh_b[b]}} & nob_oh[b]);
    end
  end

endmodule

`default_nettype wire
