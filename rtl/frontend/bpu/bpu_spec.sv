// Ref: front-end/BPU/BPU_pipe.h  State::spec / arch / sras / aras (1024b ring, 704b arch_sr, ex_fh+sc_fh+bt_fh)
`default_nettype none

module bpu_spec import ttg_cfg_pkg::*; import bpu_pkg::*; import bpu_stage_pkg::*; (
  input  logic                clk,
  input  logic                rst_n,
  // commit stream (architectural copies)
  input  logic [NCOMMIT-1:0]  upd_valid,
  input  logic [XLEN_BITS-1:0] base_pc  [NCOMMIT],
  input  logic [2:0]          br_type  [NCOMMIT],
  input  logic [NCOMMIT-1:0]  actual_dir,
  input  logic [NCOMMIT-1:0]  upd_is_rvc,
  input  logic [XLEN_BITS-1:0] target   [NCOMMIT],
  // !refetch && !issue restore command (S2 or S3 override: 0..1 symbol, 0..1 RAS op)
  input  logic [1:0]          h_mode,
  input  hist_ck_t            h_ck,
  input  logic                h_push_en,
  input  logic [HSYM_W-1:0]   h_push_bits,
  input  logic [1:0]          r_mode,
  input  ras_ck_t             r_ck,
  input  logic [1:0]          r_op,
  input  logic [XLEN_BITS-1:0] r_val,
  // Registered S0 view (always from registered spec_q / rp_q / st_q!)
  input  sc_scalar_ck_t       spec_sc_ck,
  output ck_t                 spec_ck,
  output logic                spec_ras_nonempty,
  output logic [XLEN_BITS-1:0] spec_ras_top,
  output ex_fh_t              spec_ex_fh,
  output sc_fh_t              spec_sc_fh,
  output bt_fh_t              spec_bt_fh,
  // Control + S0 single-block issue push + refetch-only restore command
  input  logic                refetch,
  input  logic                issue,
  input  logic [RASQ_N-1:0]   ck_write_slot_q,
  input  logic                g0_h_en,
  input  logic [HSYM_W-1:0]   g0_h_bits,
  input  logic [1:0]          g0_r_op,
  input  logic [XLEN_BITS-1:0] g0_r_val,
  input  logic [1:0]          hr_mode,
  input  hist_ck_t            hr_ck,
  input  logic                hr_push_n,
  input  logic [HSYM_W-1:0]   hr_push_bits,
  input  logic [1:0]          rr_mode,
  input  ras_ck_t             rr_ck,
  input  logic [1:0]          rr_op,
  input  logic [XLEN_BITS-1:0] rr_val
);

  localparam logic [1:0] M_CK   = 2'd2;
  localparam logic [1:0] M_ARCH = 2'd3;

  // Architectural history never rolls back: 704-bit linear shift register (covers BT_GHR_LEN[3] = 700)
  localparam int ARCH_SR_W = 704;

  hist_t                  spec_q, spec_d;
  logic [ARCH_SR_W-1:0]   arch_sr_q, arch_sr_d;
  ex_fh_t                 arch_ex_fh_q, arch_ex_fh_d;
  sc_fh_t                 arch_sc_fh_q, arch_sc_fh_d;
  bt_fh_t                 arch_bt_fh_q, arch_bt_fh_d;
  rasc_t                  aras_q, aras_d;
  logic [RASQ_N-1:0][FTB_VA_BITS-1:0] st_q, st_d;
  logic [RASQ_N-1:0][RASQ_W-1:0]      nos_q, nos_d;
  rptr_t                  rp_q;

  // ---- Commit stream -> architectural history (0..8 symbols) ----
  logic [23:0] arch_d_bits;
  logic [3:0]  arch_sym_n;

  always_comb begin
    logic [2:0] hs_t;
    arch_d_bits = '0;
    arch_sym_n  = '0;
    hs_t        = '0;
    for (int i = 0; i < NCOMMIT; i++) begin
      hs_t = hsym_of(base_pc[i], target[i]);
      if (upd_valid[i] && (br_type[i] != BR_NONCTL) && actual_dir[i]) begin
        arch_d_bits = {arch_d_bits[20:0], hs_t[0], hs_t[1], hs_t[2]};
        arch_sym_n  = arch_sym_n + 4'd1;
      end
    end
  end

  typedef struct packed {
    logic [ARCH_SR_W-1:0] sr;
    ex_fh_t               ex_fh;
    sc_fh_t               sc_fh;
    bt_fh_t               bt_fh;
  } arch_hist_t;

  function automatic arch_hist_t arch_push_vec(
    input logic [ARCH_SR_W-1:0] sr,
    input ex_fh_t               ex_fh,
    /* verilator lint_off UNUSEDSIGNAL */
    input sc_fh_t               sc_fh,
    /* verilator lint_on UNUSEDSIGNAL */
    input bt_fh_t               bt_fh,
    input logic [3:0]           sn,
    input logic [23:0]          d
  );
    arch_hist_t  res;
    logic [5:0]  nb;
    logic [23:0] keep, din, din_of;
    logic [23:0] ex_outw [EX_TN];
    logic [23:0] sc_outw [SC_GEHL_N];
    logic [23:0] bt_outw [BT_TN];

    nb = {2'b0, sn} + {1'b0, sn, 1'b0}; // 3 * sn (0..24)
    for (int u = 0; u < 24; u++) begin
      keep[u] = (6'(u) < nb);
      din[u]  = d[u] && keep[u];
    end
    din_of = '0;
    for (int c = 1; c <= 8; c++) begin
      if (sn == 4'(c)) begin
        for (int j = 0; j < 3 * c; j++) din_of[j] = d[3 * c - 1 - j];
      end
    end
    res.sr = (sr << nb) | {{(ARCH_SR_W - 24){1'b0}}, din};

    // Exiting bit windows for ExTAGE (6), SC (2: g=1,2), BackTAGE (4)
    for (int i = 0; i < EX_TN; i++) begin
      logic [23:0] raw_o;
      raw_o = '0;
      for (int j = 0; j < 24; j++) begin
        if (j < ex_ghr_len(i)) raw_o[j] = sr[ex_ghr_len(i) - 1 - j];
        else                   raw_o[j] = din_of[j - ex_ghr_len(i)];
      end
      ex_outw[i] = '0;
      for (int c = 1; c <= 8; c++) begin
        if (sn == 4'(c)) begin
          for (int u = 0; u < 3 * c; u++) ex_outw[i][u] = raw_o[3 * c - 1 - u];
        end
      end
    end

    sc_outw[0] = '0;
    for (int g = 1; g < SC_GEHL_N; g++) begin
      logic [23:0] raw_o;
      raw_o = '0;
      for (int j = 0; j < 24; j++) begin
        if (j < sc_ghr_len(g)) raw_o[j] = sr[sc_ghr_len(g) - 1 - j];
        else                   raw_o[j] = din_of[j - sc_ghr_len(g)];
      end
      sc_outw[g] = '0;
      for (int c = 1; c <= 8; c++) begin
        if (sn == 4'(c)) begin
          for (int u = 0; u < 3 * c; u++) sc_outw[g][u] = raw_o[3 * c - 1 - u];
        end
      end
    end

    for (int i = 0; i < BT_TN; i++) begin
      logic [23:0] raw_o;
      raw_o = '0;
      for (int j = 0; j < 24; j++) begin
        // All bt_ghr_len >= 80 > 24, so raw_o always comes from sr
        raw_o[j] = sr[bt_ghr_len(i) - 1 - j];
      end
      bt_outw[i] = '0;
      for (int c = 1; c <= 8; c++) begin
        if (sn == 4'(c)) begin
          for (int u = 0; u < 3 * c; u++) bt_outw[i][u] = raw_o[3 * c - 1 - u];
        end
      end
    end

    // Parallel folded-history updates
    for (int k = 0; k < EX_FH_K; k++) begin
      for (int i = 0; i < EX_TN; i++) begin
        logic [EX_FH_W-1:0] acc;
        acc = rotl_sym_ex(ex_fh[k][i], sn, ex_fh_len(k));
        for (int u = 0; u < 24; u++) begin
          acc = acc ^ rotl_const_ex(EX_FH_W'(din[u]) ^ (EX_FH_W'(ex_outw[i][u]) << (ex_ghr_len(i) % ex_fh_len(k))),
                                    u % ex_fh_len(k), ex_fh_len(k));
        end
        res.ex_fh[k][i] = acc;
      end
    end

    res.sc_fh.f0 = res.sr[3:0];
    begin
      logic [EX_FH_W-1:0] acc1, acc2;
      acc1 = rotl_sym_ex({3'd0, sc_fh.f1}, sn, SC_FH_LEN);
      acc2 = rotl_sym_ex({3'd0, sc_fh.f2}, sn, SC_FH_LEN);
      for (int u = 0; u < 24; u++) begin
        acc1 = acc1 ^ rotl_const_ex(EX_FH_W'(din[u]) ^ (EX_FH_W'(sc_outw[1][u]) << (sc_ghr_len(1) % SC_FH_LEN)),
                                    u % SC_FH_LEN, SC_FH_LEN);
        acc2 = acc2 ^ rotl_const_ex(EX_FH_W'(din[u]) ^ (EX_FH_W'(sc_outw[2][u]) << (sc_ghr_len(2) % SC_FH_LEN)),
                                    u % SC_FH_LEN, SC_FH_LEN);
      end
      res.sc_fh.f1 = acc1[SC_FH_LEN-1:0];
      res.sc_fh.f2 = acc2[SC_FH_LEN-1:0];
    end

    for (int i = 0; i < BT_TN; i++) begin
      logic [EX_FH_W-1:0] a0, a1, a2;
      a0 = rotl_sym_ex({3'd0, bt_fh.f0[i]}, sn, bt_fh_len(0));
      a1 = rotl_sym_ex(bt_fh.f1[i],         sn, bt_fh_len(1));
      a2 = rotl_sym_ex({1'b0, bt_fh.f2[i]}, sn, bt_fh_len(2));
      for (int u = 0; u < 24; u++) begin
        a0 = a0 ^ rotl_const_ex(EX_FH_W'(din[u]) ^ (EX_FH_W'(bt_outw[i][u]) << (bt_ghr_len(i) % bt_fh_len(0))),
                                u % bt_fh_len(0), bt_fh_len(0));
        a1 = a1 ^ rotl_const_ex(EX_FH_W'(din[u]) ^ (EX_FH_W'(bt_outw[i][u]) << (bt_ghr_len(i) % bt_fh_len(1))),
                                u % bt_fh_len(1), bt_fh_len(1));
        a2 = a2 ^ rotl_const_ex(EX_FH_W'(din[u]) ^ (EX_FH_W'(bt_outw[i][u]) << (bt_ghr_len(i) % bt_fh_len(2))),
                                u % bt_fh_len(2), bt_fh_len(2));
      end
      res.bt_fh.f0[i] = a0[8:0];
      res.bt_fh.f1[i] = a1[11:0];
      res.bt_fh.f2[i] = a2[10:0];
    end

    return res;
  endfunction

  function automatic hist_t arch_to_hist(input arch_hist_t a);
    hist_t h;
    h       = '0;
    h.head  = '0;
    h.ex_fh = a.ex_fh;
    h.sc_fh = a.sc_fh;
    h.bt_fh = a.bt_fh;
    for (int k = 0; k < ARCH_SR_W; k++) begin
      h.ring[HR_BITS - 1 - k] = a.sr[k];
    end
    return h;
  endfunction

  arch_hist_t arch_next_st;
  always_comb begin
    arch_next_st = arch_push_vec(arch_sr_q, arch_ex_fh_q, arch_sc_fh_q, arch_bt_fh_q, arch_sym_n, arch_d_bits);
    arch_sr_d    = arch_next_st.sr;
    arch_ex_fh_d = arch_next_st.ex_fh;
    arch_sc_fh_d = arch_next_st.sc_fh;
    arch_bt_fh_d = arch_next_st.bt_fh;
  end

  // ---- Parallel 3-level Kogge-Stone architectural RAS update (8 commit lanes) ----
  typedef struct packed {
    logic signed [4:0]    d;
    logic [RAS_CNT_W-1:0] lo;
    logic [RAS_CNT_W-1:0] hi;
  } ras_op_t;

  function automatic logic [RAS_CNT_W-1:0] ras_clamp_add(input logic [RAS_CNT_W-1:0] x,
                                                         input logic signed [4:0] d,
                                                         input logic [RAS_CNT_W-1:0] lo,
                                                         input logic [RAS_CNT_W-1:0] hi);
    logic signed [RAS_CNT_W+1:0] s;
    s = $signed({2'b00, x}) + $signed({{(RAS_CNT_W-3){d[4]}}, d});
    if (s < $signed({2'b00, lo}))      return lo;
    else if (s > $signed({2'b00, hi})) return hi;
    else                               return s[RAS_CNT_W-1:0];
  endfunction

  function automatic ras_op_t ras_compose(input ras_op_t a, input ras_op_t b);
    ras_op_t c;
    c.d  = a.d + b.d;
    c.lo = ras_clamp_add(a.lo, b.d, b.lo, b.hi);
    c.hi = ras_clamp_add(a.hi, b.d, b.lo, b.hi);
    return c;
  endfunction

  logic [NCOMMIT-1:0]     c_push;
  logic [FTB_VA_BITS-1:0] c_val [NCOMMIT];
  logic [RAS_PTR_W-1:0]   ptr_after [NCOMMIT];

  always_comb begin
    logic [NCOMMIT-1:0]   c_pop, c_eff_pop;
    ras_op_t              p0 [NCOMMIT], p1 [NCOMMIT], p2 [NCOMMIT], p3 [NCOMMIT];
    logic [RAS_CNT_W-1:0] cnt_before [NCOMMIT];

    for (int i = 0; i < NCOMMIT; i++) begin
      c_push[i] = upd_valid[i] && (br_type[i] == BR_CALL || br_type[i] == BR_ICALL);
      c_pop[i]  = upd_valid[i] && (br_type[i] == BR_RET);
      c_val[i]  = sv39_pack(base_pc[i] + (upd_is_rvc[i] ? XLEN_BITS'(2) : XLEN_BITS'(4)));
      if (c_push[i])      p0[i] = '{d:  5'sd1, lo: RAS_CNT_W'(1), hi: RAS_CNT_W'(RAS_DEPTH)};
      else if (c_pop[i])  p0[i] = '{d: -5'sd1, lo: RAS_CNT_W'(0), hi: RAS_CNT_W'(RAS_DEPTH - 1)};
      else                p0[i] = '{d:  5'sd0, lo: RAS_CNT_W'(0), hi: RAS_CNT_W'(RAS_DEPTH)};
    end

    for (int i = 0; i < NCOMMIT; i++) p1[i] = (i >= 1) ? ras_compose(p0[i-1], p0[i]) : p0[i];
    for (int i = 0; i < NCOMMIT; i++) p2[i] = (i >= 2) ? ras_compose(p1[i-2], p1[i]) : p1[i];
    for (int i = 0; i < NCOMMIT; i++) p3[i] = (i >= 4) ? ras_compose(p2[i-4], p2[i]) : p2[i];

    cnt_before[0] = aras_q.cnt;
    for (int i = 1; i < NCOMMIT; i++) begin
      cnt_before[i] = ras_clamp_add(aras_q.cnt, p3[i-1].d, p3[i-1].lo, p3[i-1].hi);
    end
    for (int i = 0; i < NCOMMIT; i++) begin
      c_eff_pop[i] = c_pop[i] && (cnt_before[i] != '0);
    end

    begin
      logic signed [4:0] d0 [NCOMMIT], d1 [NCOMMIT], d2 [NCOMMIT], d3 [NCOMMIT];
      for (int i = 0; i < NCOMMIT; i++) d0[i] = c_push[i] ? 5'sd1 : (c_eff_pop[i] ? -5'sd1 : 5'sd0);
      for (int i = 0; i < NCOMMIT; i++) d1[i] = (i >= 1) ? (d0[i-1] + d0[i]) : d0[i];
      for (int i = 0; i < NCOMMIT; i++) d2[i] = (i >= 2) ? (d1[i-2] + d1[i]) : d1[i];
      for (int i = 0; i < NCOMMIT; i++) d3[i] = (i >= 4) ? (d2[i-4] + d2[i]) : d2[i];
      for (int i = 0; i < NCOMMIT; i++) ptr_after[i] = aras_q.ptr + RAS_PTR_W'(d3[i]);
    end

    aras_d.cnt = ras_clamp_add(aras_q.cnt, p3[NCOMMIT-1].d, p3[NCOMMIT-1].lo, p3[NCOMMIT-1].hi);
    aras_d.ptr = ptr_after[NCOMMIT-1];
    for (int e = 0; e < RAS_DEPTH; e++) begin
      aras_d.st[e] = aras_q.st[e];
      for (int i = 0; i < NCOMMIT; i++) begin
        if (c_push[i] && (ptr_after[i] == RAS_PTR_W'(e))) aras_d.st[e] = c_val[i];
      end
    end
  end

  // ---- Speculative history update (2A+2B: pure registered spec_q / arch_sr_q!) ----
  function automatic logic [23:0] pack_sym(input logic en, input logic [HSYM_W-1:0] b);
    return en ? {21'd0, b[0], b[1], b[2]} : 24'd0;
  endfunction

  // Decouple late h_mode (ovr) & h_push_en from u_n1_ck: restore & fold from FF spec_q/h_ck in parallel
  hist_t spec_n1_ck0, spec_n1_ck1, spec_n1, spec_q1, spec_r1_ck, spec_r1_ar;
  hist_t base_rck;
  always_comb spec_n1_ck0 = hist_restore(spec_q, h_ck);
  always_comb base_rck    = hist_restore(spec_q, hr_ck);

  bpu_hist_vec #(.MAX_SYM(1)) u_n1_ck (.h(spec_n1_ck0), .sym_n(4'd1),
                     .d(pack_sym(1'b1, h_push_bits)), .h_next(spec_n1_ck1));
  assign spec_n1 = (h_mode == M_CK) ? (h_push_en ? spec_n1_ck1 : spec_n1_ck0) : spec_q;

  bpu_hist_vec #(.MAX_SYM(1)) u_q1 (.h(spec_q), .sym_n({3'd0, g0_h_en}),
                     .d(pack_sym(g0_h_en, g0_h_bits)), .h_next(spec_q1));

  bpu_hist_vec #(.MAX_SYM(1)) u_r1_ck (.h(base_rck), .sym_n({3'd0, hr_push_n}),
                     .d(pack_sym(hr_push_n, hr_push_bits)), .h_next(spec_r1_ck));

  always_comb begin
    arch_hist_t a_reg;
    a_reg.sr    = arch_sr_q;
    a_reg.ex_fh = arch_ex_fh_q;
    a_reg.sc_fh = arch_sc_fh_q;
    a_reg.bt_fh = arch_bt_fh_q;
    spec_r1_ar  = arch_to_hist(a_reg);
  end

  // Single final 2:1 mux on late spec_q1 (u_q1) & flat refetch selection right at spec_q/D
  hist_t spec_non_q1;
  assign spec_non_q1 = refetch ? ((hr_mode == M_CK) ? spec_r1_ck : spec_r1_ar) : spec_n1;
  assign spec_d      = (!refetch && issue) ? spec_q1 : spec_non_q1;

  // ---- Speculative RAS: 64-entry queue + 1-push write overlay ----
  function automatic logic [FTB_VA_BITS-1:0] arch_st(input logic [RAS_PTR_W-1:0] j);
    return aras_q.st[aras_q.ptr - aras_q.cnt[RAS_PTR_W-1:0] + RAS_PTR_W'(1) + j];
  endfunction

  /* verilator lint_off UNUSEDSIGNAL */
  function automatic logic [FTB_VA_BITS-1:0] rd_st(input rov_t o, input logic [RASQ_W-1:0] i);
    logic [FTB_VA_BITS-1:0] v;
    v = st_q[i];
    if (o.arch && !i[RASQ_W-1]) v = arch_st(i[RAS_PTR_W-1:0]);
    if (o.w && o.idx == i) v = o.val;
    return v;
  endfunction

  function automatic logic [RASQ_W-1:0] rd_nos(input rov_t o, input logic [RASQ_W-1:0] i);
    logic [RASQ_W-1:0] v;
    v = nos_q[i];
    if (o.arch && !i[RASQ_W-1]) v = (i == '0) ? '0 : i - RASQ_W'(1);
    if (o.w && o.idx == i) v = o.nos;
    return v;
  endfunction

  function automatic rst_t start(input logic [1:0] mode, input ras_ck_t ck);
    rst_t s;
    s = '0;
    s.p = rp_q;
    if (mode == M_CK) begin
      s.p.tosr = ck.tosr; s.p.tosw = ck.tosw; s.p.cnt = ck.cnt;
    end else if (mode == M_ARCH) begin
      s.p.cnt  = aras_q.cnt;
      s.p.tosr = (aras_q.cnt == '0) ? '0 : RASQ_W'(aras_q.cnt - RAS_CNT_W'(1));
      s.p.tosw = RASQ_W'(aras_q.cnt);
      s.o.arch = 1'b1;
    end
    return s;
  endfunction
  /* verilator lint_on UNUSEDSIGNAL */

  function automatic rst_t do_op(input rst_t s0, input logic [1:0] op, input logic [FTB_VA_BITS-1:0] v);
    rst_t s;
    s = s0;
    if (op == 2'd1) begin
      s.o.w         = 1'b1;
      s.o.idx       = s0.p.tosw;
      s.o.val       = v;
      s.o.nos       = s0.p.tosr;
      s.p.tosr      = s0.p.tosw;
      s.p.tosw      = s0.p.tosw + RASQ_W'(1);
      if (s0.p.cnt < RAS_CNT_W'(RAS_DEPTH)) s.p.cnt = s0.p.cnt + RAS_CNT_W'(1);
    end else if (op == 2'd2 && s0.p.cnt != '0) begin
      s.p.tosr = rd_nos(s0.o, s0.p.tosr);
      s.p.cnt  = s0.p.cnt - RAS_CNT_W'(1);
    end
    return s;
  endfunction

  rst_t s_d1_ck, s_d1_ar, s_d1, s_q1;
  rptr_t rp_ck_0, rp_ck_1, rp_ck_2, rp_hd_0, rp_hd_1, rp_hd_2;
  rptr_t s_old_ck_p, s_old_hd_p, s_old_p, next_rp;

  // t=0 pure-FF RAS pointer precomputation for all 3 ops (hold/push/pop) on both M_CK (r_ck) & M_HOLD (rp_q):
  // Late ovr (r_mode/r_op/issue) NEVER touches nos_q 64:1 mux or +/-1 adders — only a shallow final mux!
  always_comb begin
    rst_t ck_base, hd_base;
    /* verilator lint_off UNUSEDSIGNAL */
    rst_t t_ck1, t_ck2, t_hd1, t_hd2;
    /* verilator lint_on UNUSEDSIGNAL */
    ck_base   = '0;
    ck_base.p = '{tosr: r_ck.tosr, tosw: r_ck.tosw, cnt: r_ck.cnt};
    hd_base   = '0;
    hd_base.p = rp_q;

    t_ck1   = do_op(ck_base, 2'd1, '0);
    t_ck2   = do_op(ck_base, 2'd2, '0);
    t_hd1   = do_op(hd_base, 2'd1, '0);
    t_hd2   = do_op(hd_base, 2'd2, '0);

    rp_ck_0 = ck_base.p;
    rp_ck_1 = t_ck1.p;
    rp_ck_2 = t_ck2.p;

    rp_hd_0 = hd_base.p;
    rp_hd_1 = t_hd1.p;
    rp_hd_2 = t_hd2.p;

    s_old_ck_p = (r_op == 2'd1) ? rp_ck_1 : ((r_op == 2'd2) ? rp_ck_2 : rp_ck_0);
    s_old_hd_p = (r_op == 2'd1) ? rp_hd_1 : ((r_op == 2'd2) ? rp_hd_2 : rp_hd_0);
    s_old_p    = (r_mode == M_CK) ? s_old_ck_p : s_old_hd_p;
  end
  // Compute M_CK and M_ARCH refetch RAS paths in parallel so late rr_mode (rep_ok) only drives final 2:1 mux
  always_comb s_d1_ck = do_op(start(M_CK, rr_ck), rr_op, sv39_pack(rr_val));
  always_comb s_d1_ar = do_op(start(M_ARCH, '0), 2'd0, '0);
  assign s_d1    = (rr_mode == M_CK) ? s_d1_ck : s_d1_ar;
  always_comb s_q1 = do_op(start(2'd0, '0), g0_r_op, sv39_pack(g0_r_val));
  assign next_rp = refetch ? s_d1.p : (issue ? s_q1.p : s_old_p);

  always_comb begin
    spec_ck.h.head    = spec_q.head;
    spec_ck.h.ex_fh   = spec_q.ex_fh;
    spec_ck.h.sc_fh   = spec_q.sc_fh;
    spec_ck.h.bt_fh   = spec_q.bt_fh;
    spec_ck.r         = '{tosr: rp_q.tosr, tosw: rp_q.tosw, cnt: rp_q.cnt, top: st_q[rp_q.tosr]};
    spec_ck.sc        = spec_sc_ck;
    spec_ras_nonempty = (rp_q.cnt != '0);
    spec_ras_top      = sv39_unpack(st_q[rp_q.tosr]);
    spec_ex_fh        = spec_q.ex_fh;
    spec_sc_fh        = spec_q.sc_fh;
    spec_bt_fh        = spec_q.bt_fh;
  end

  always_comb begin
    st_d  = st_q;
    nos_d = nos_q;
    for (int j = 0; j < RASQ_N; j++) begin
      if (refetch) begin
        st_d[j]  = (rr_mode == M_CK) ? rd_st(s_d1_ck.o, RASQ_W'(j))  : rd_st(s_d1_ar.o, RASQ_W'(j));
        nos_d[j] = (rr_mode == M_CK) ? rd_nos(s_d1_ck.o, RASQ_W'(j)) : rd_nos(s_d1_ar.o, RASQ_W'(j));
      end else if (issue && (g0_r_op == 2'd1) && (rp_q.tosw == RASQ_W'(j))) begin
        st_d[j]  = sv39_pack(g0_r_val);
        nos_d[j] = rp_q.tosr;
      end else if (!issue && (r_op == 2'd1) &&
                   ((r_mode == M_CK) ? ck_write_slot_q[j] : (rp_q.tosw == RASQ_W'(j)))) begin
        st_d[j]  = sv39_pack(r_val);
        nos_d[j] = (r_mode == M_CK) ? r_ck.tosr : rp_q.tosr;
      end
    end
  end

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      spec_q       <= '0;
      arch_sr_q    <= '0;
      arch_ex_fh_q <= '0;
      arch_sc_fh_q <= '0;
      arch_bt_fh_q <= '0;
      rp_q         <= '0;
      aras_q       <= '0;
      st_q         <= '0;
      nos_q        <= '0;
    end else begin
      spec_q       <= spec_d;
      arch_sr_q    <= arch_sr_d;
      arch_ex_fh_q <= arch_ex_fh_d;
      arch_sc_fh_q <= arch_sc_fh_d;
      arch_bt_fh_q <= arch_bt_fh_d;
      rp_q         <= next_rp;
      aras_q       <= aras_d;
      st_q         <= st_d;
      nos_q        <= nos_d;
    end
  end

  logic unused_ok;
  assign unused_ok = ^{r_ck.top, rr_ck.top, s_d1.o, s_q1.o, r_val, rr_val, g0_r_val};

endmodule

`default_nettype wire
