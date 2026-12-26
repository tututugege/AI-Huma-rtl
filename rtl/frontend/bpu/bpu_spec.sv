// Ref: front-end/BPU/BPU_pipe.h  State::spec / arch / sras / aras (1024b ring, 704b arch_sr, ex_fh+sc_fh+bt_fh)
`default_nettype none

module bpu_spec import ttg_cfg_pkg::*; import bpu_pkg::*; import bpu_stage_pkg::*; (
  input  logic                clk,
  input  logic                rst_n,
  // Single-block/cycle architectural history & RAS update from FTQ train_ptr (EXP-109)
  input  logic                arch_taken_valid,
  input  logic [HSYM_W-1:0]   arch_hsym,
  input  logic [1:0]          arch_ras_op,
  input  logic [XLEN_BITS-1:0] arch_ras_val,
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
  input  sc_scalar_ck_t       rf_post_sc_ck,
  output ck_t                 spec_ck,
  output logic                spec_ras_nonempty,
  output logic [XLEN_BITS-1:0] spec_ras_top,
  output ex_fh_t              spec_ex_fh,
  output sc_fh_t              spec_sc_fh,
  output bt_fh_t              spec_bt_fh,
  output logic [HR_BITS-1:0]  spec_ring_o,
  // Post-restore S0 view for EXP-118 full_wbp same-cycle refetch S0 issue (rf_s0_go)
  output ck_t                 rf_post_ck,
  output logic                rf_post_ras_nonempty,
  output logic [XLEN_BITS-1:0] rf_post_ras_top,
  output ex_fh_t              rf_post_ex_fh,
  output sc_fh_t              rf_post_sc_fh,
  output bt_fh_t              rf_post_bt_fh,
  // E1-V2.2 decoupled pre-folded CK & AR RAS top + A0 ex_fh0 (ZERO rep_ok & ZERO u_pdq false path!)
  output logic                rf_ck_ras_ne,
  output logic [HSYM_W-1:0]   rf_ck_ras_fold,
  output logic                rf_ar_ras_ne,
  output logic [HSYM_W-1:0]   rf_ar_ras_fold,
  output ex_fh0_t             rf_ck_ex_fh0,
  output ex_fh0_t             rf_ar_ex_fh0,
  // Control + S0 single-block issue push + refetch-only restore command
  input  logic                refetch,
  input  logic                issue,
  input  logic                rf_s0_go,
  input  logic [RASQ_N-1:0]   ck_write_slot_q,
  input  logic                g0_h_en,
  input  logic [HSYM_W-1:0]   g0_h_bits,
  input  logic [1:0]          g0_r_op,
  input  logic [XLEN_BITS-1:0] g0_r_val,
  input  logic [HSYM_W-1:0]   g0_r_fold,
  input  logic                rf_g0_ck_h_en,
  input  logic [HSYM_W-1:0]   rf_g0_ck_h_bits,
  input  logic                rf_g0_ar_h_en,
  input  logic [HSYM_W-1:0]   rf_g0_ar_h_bits,
  input  logic [1:0]          rf_g0_r_op,
  input  logic [XLEN_BITS-1:0] rf_g0_r_val,
  input  logic [HSYM_W-1:0]   rf_g0_r_fold,
  input  logic [RASQ_W-1:0]   rf_s0_tosr,
  input  logic [RAS_CNT_W-1:0] rf_s0_cnt,
  input  logic [1:0]          rf_s0_rop,
  input  logic [XLEN_BITS-1:0] rf_s0_rval,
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
  rasc_t                                  aras_q, aras_d;
  logic [RAS_DEPTH-1:0][HSYM_W-1:0]       aras_fold_q, aras_fold_d;
  logic [RASQ_N-1:0][FTB_VA_BITS-1:0]     st_q, st_d;
  logic [RASQ_N-1:0][HSYM_W-1:0]          st_fold_q, st_fold_d;
  logic [RASQ_N-1:0][RASQ_W-1:0]          nos_q, nos_d;
  rptr_t                                  rp_q;

  // ---- Single-block/cycle architectural history update (0 or 1 symbol = 3 bits!) ----
  typedef struct packed {
    logic [ARCH_SR_W-1:0] sr;
    ex_fh_t               ex_fh;
    sc_fh_t               sc_fh;
    bt_fh_t               bt_fh;
  } arch_hist_t;

  function automatic arch_hist_t arch_push_one(
    input logic [ARCH_SR_W-1:0] sr,
    input ex_fh_t               ex_fh,
    /* verilator lint_off UNUSEDSIGNAL */
    input sc_fh_t               sc_fh,
    /* verilator lint_on UNUSEDSIGNAL */
    input bt_fh_t               bt_fh,
    input logic                 en,
    input logic [HSYM_W-1:0]    sym
  );
    arch_hist_t res;
    logic [2:0] d;
    res.sr    = sr;
    res.ex_fh = ex_fh;
    res.sc_fh = sc_fh;
    res.bt_fh = bt_fh;
    if (!en) return res;

    // Push bit 0, then bit 1, then bit 2 (d[2]=sym[0] oldest, d[0]=sym[2] newest)
    d = {sym[0], sym[1], sym[2]};
    res.sr = {sr[ARCH_SR_W-4:0], d};

    for (int k = 0; k < EX_FH_K; k++) begin
      for (int i = 0; i < EX_TN; i++) begin
        logic [EX_FH_W-1:0] acc;
        logic [2:0]         out3;
        out3 = {sr[ex_ghr_len(i)-1], sr[ex_ghr_len(i)-2], sr[ex_ghr_len(i)-3]};
        acc  = rotl_sym_ex(ex_fh[k][i], 4'd1, ex_fh_len(k));
        for (int u = 0; u < 3; u++) begin
          acc = acc ^ rotl_const_ex(EX_FH_W'(d[u]) ^ (EX_FH_W'(out3[u]) << (ex_ghr_len(i) % ex_fh_len(k))),
                                    u % ex_fh_len(k), ex_fh_len(k));
        end
        res.ex_fh[k][i] = acc;
      end
    end

    res.sc_fh.f0 = res.sr[3:0];
    begin
      logic [EX_FH_W-1:0] acc1, acc2;
      logic [2:0]         o1, o2;
      o1   = {sr[sc_ghr_len(1)-1], sr[sc_ghr_len(1)-2], sr[sc_ghr_len(1)-3]};
      o2   = {sr[sc_ghr_len(2)-1], sr[sc_ghr_len(2)-2], sr[sc_ghr_len(2)-3]};
      acc1 = rotl_sym_ex({3'd0, sc_fh.f1}, 4'd1, SC_FH_LEN);
      acc2 = rotl_sym_ex({3'd0, sc_fh.f2}, 4'd1, SC_FH_LEN);
      for (int u = 0; u < 3; u++) begin
        acc1 = acc1 ^ rotl_const_ex(EX_FH_W'(d[u]) ^ (EX_FH_W'(o1[u]) << (sc_ghr_len(1) % SC_FH_LEN)),
                                    u % SC_FH_LEN, SC_FH_LEN);
        acc2 = acc2 ^ rotl_const_ex(EX_FH_W'(d[u]) ^ (EX_FH_W'(o2[u]) << (sc_ghr_len(2) % SC_FH_LEN)),
                                    u % SC_FH_LEN, SC_FH_LEN);
      end
      res.sc_fh.f1 = acc1[SC_FH_LEN-1:0];
      res.sc_fh.f2 = acc2[SC_FH_LEN-1:0];
    end

    for (int i = 0; i < BT_TN; i++) begin
      logic [EX_FH_W-1:0] a0, a1, a2;
      logic [2:0]         ob;
      ob = {sr[bt_ghr_len(i)-1], sr[bt_ghr_len(i)-2], sr[bt_ghr_len(i)-3]};
      a0 = rotl_sym_ex({3'd0, bt_fh.f0[i]}, 4'd1, bt_fh_len(0));
      a1 = rotl_sym_ex(bt_fh.f1[i],         4'd1, bt_fh_len(1));
      a2 = rotl_sym_ex({1'b0, bt_fh.f2[i]}, 4'd1, bt_fh_len(2));
      for (int u = 0; u < 3; u++) begin
        a0 = a0 ^ rotl_const_ex(EX_FH_W'(d[u]) ^ (EX_FH_W'(ob[u]) << (bt_ghr_len(i) % bt_fh_len(0))),
                                u % bt_fh_len(0), bt_fh_len(0));
        a1 = a1 ^ rotl_const_ex(EX_FH_W'(d[u]) ^ (EX_FH_W'(ob[u]) << (bt_ghr_len(i) % bt_fh_len(1))),
                                u % bt_fh_len(1), bt_fh_len(1));
        a2 = a2 ^ rotl_const_ex(EX_FH_W'(d[u]) ^ (EX_FH_W'(ob[u]) << (bt_ghr_len(i) % bt_fh_len(2))),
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
    arch_next_st = arch_push_one(arch_sr_q, arch_ex_fh_q, arch_sc_fh_q, arch_bt_fh_q, arch_taken_valid, arch_hsym);
    arch_sr_d    = arch_next_st.sr;
    arch_ex_fh_d = arch_next_st.ex_fh;
    arch_sc_fh_d = arch_next_st.sc_fh;
    arch_bt_fh_d = arch_next_st.bt_fh;
  end

  // ---- Single-op architectural RAS update (replaces 3-level Kogge-Stone 8-lane prefix tree!) ----
  always_comb begin
    logic [RAS_PTR_W-1:0] next_ptr;
    aras_d      = aras_q;
    aras_fold_d = aras_fold_q;
    next_ptr    = aras_q.ptr + RAS_PTR_W'(1);
    if (arch_ras_op == 2'd1) begin
      aras_d.ptr            = next_ptr;
      aras_d.st[next_ptr]   = sv39_pack(arch_ras_val);
      aras_fold_d[next_ptr] = fold3_u32(arch_ras_val[32:1]);
      if (aras_q.cnt < RAS_CNT_W'(RAS_DEPTH)) aras_d.cnt = aras_q.cnt + RAS_CNT_W'(1);
    end else if (arch_ras_op == 2'd2 && aras_q.cnt != '0) begin
      aras_d.ptr = aras_q.ptr - RAS_PTR_W'(1);
      aras_d.cnt = aras_q.cnt - RAS_CNT_W'(1);
    end
  end

  // ---- Speculative history update (2A+2B: pure registered spec_q / arch_sr_q!) ----
  function automatic logic [23:0] pack_sym(input logic en, input logic [HSYM_W-1:0] b);
    return en ? {21'd0, b[0], b[1], b[2]} : 24'd0;
  endfunction

  // Decouple late h_mode (ovr) & h_push_en from u_n1_ck: restore & fold from FF spec_q/h_ck in parallel
  hist_t    spec_n1_ck0, spec_n1_ck1, spec_q1, spec_r1_ck, spec_r1_ar;
  hist_t    spec_rf_g0_ck, spec_rf_g0_ar, spec_rf_ck_fin, spec_rf_ar_fin, spec_rf_fin;
  hist_ck_t spec_rf_post;
  hist_t    base_rck;
  always_comb spec_n1_ck0 = hist_restore(spec_q, h_ck);
  always_comb base_rck    = hist_restore(spec_q, hr_ck);

  bpu_hist_vec #(.MAX_SYM(1)) u_n1_ck (.h(spec_n1_ck0), .sym_n(4'd1),
                     .d(pack_sym(1'b1, h_push_bits)), .h_next(spec_n1_ck1));

  // Wave 8 C2b: hardwire u_q1 sym_n=1 and hoist late g0_h_en directly to the final spec_d mux
  // (invariant: issue==1 => !refetch && h_mode!=M_CK => spec_early===spec_q, SVA-checked below).
  bpu_hist_vec #(.MAX_SYM(1)) u_q1 (.h(spec_q), .sym_n(4'd1),
                     .d(pack_sym(1'b1, g0_h_bits)), .h_next(spec_q1));

  // E1-V2.1 unified refetch history engine: single shared MUX4 bank produces BOTH spec_r1_ck (0/1 push)
  // and spec_rf_g0_ck (1/2 push directly from spec_q.ring, eliminating serial u_r1_ck -> u_rf_g0!).
  bpu_hist_vec_rf u_r1_ck (
    .h(base_rck), .en1(hr_push_n), .sym1(hr_push_bits), .sym2(rf_g0_ck_h_bits),
    .h_next1(spec_r1_ck), .h_next2(spec_rf_g0_ck)
  );

  always_comb begin
    arch_hist_t a_reg;
    /* verilator lint_off UNUSEDSIGNAL */
    arch_hist_t a_g0;
    /* verilator lint_on UNUSEDSIGNAL */
    a_reg.sr    = arch_sr_q;
    a_reg.ex_fh = arch_ex_fh_q;
    a_reg.sc_fh = arch_sc_fh_q;
    a_reg.bt_fh = arch_bt_fh_q;
    spec_r1_ar  = arch_to_hist(a_reg);

    // E1-V2.1 parallel M_ARCH + rf_g0_ar push (ZERO 1024b MUX4, ZERO u_rf_rec & ZERO rep_ok!)
    a_g0                  = arch_push_one(arch_sr_q, arch_ex_fh_q, arch_sc_fh_q, arch_bt_fh_q, 1'b1, rf_g0_ar_h_bits);
    spec_rf_g0_ar         = spec_r1_ar;
    spec_rf_g0_ar.head    = HR_PTR_W'(3);
    spec_rf_g0_ar.ex_fh   = a_g0.ex_fh;
    spec_rf_g0_ar.sc_fh   = a_g0.sc_fh;
    spec_rf_g0_ar.bt_fh   = a_g0.bt_fh;
    spec_rf_g0_ar.ring[0] = rf_g0_ar_h_bits[0];
    spec_rf_g0_ar.ring[1] = rf_g0_ar_h_bits[1];
    spec_rf_g0_ar.ring[2] = rf_g0_ar_h_bits[2];
  end

  // Late hr_mode (rep_ok from u_rf_rec) hits ONLY the final 2:1 refetch mux AFTER u_r1_ck & arch_push_one!
  always_comb begin
    spec_rf_post.head  = (hr_mode == M_CK) ? spec_r1_ck.head  : spec_r1_ar.head;
    spec_rf_post.ex_fh = (hr_mode == M_CK) ? spec_r1_ck.ex_fh : spec_r1_ar.ex_fh;
    spec_rf_post.sc_fh = (hr_mode == M_CK) ? spec_r1_ck.sc_fh : spec_r1_ar.sc_fh;
    spec_rf_post.bt_fh = (hr_mode == M_CK) ? spec_r1_ck.bt_fh : spec_r1_ar.bt_fh;
  end
  assign spec_rf_ck_fin = (rf_s0_go && rf_g0_ck_h_en) ? spec_rf_g0_ck : spec_r1_ck;
  assign spec_rf_ar_fin = (rf_s0_go && rf_g0_ar_h_en) ? spec_rf_g0_ar : spec_r1_ar;
  assign spec_rf_fin    = (hr_mode == M_CK) ? spec_rf_ck_fin : spec_rf_ar_fin;

  // Wave 4 W4-2 + Wave 8 C2b: flatten spec_d so late spec_n1_ck1 & use_q1 (g0_h_en) only hit 1 final mux!
  logic  use_n1_ck1, use_q1;
  hist_t spec_early;
  assign use_n1_ck1 = !refetch && !issue && (h_mode == M_CK) && h_push_en;
  assign use_q1     = !refetch &&  issue && g0_h_en;
  assign spec_early = refetch ? spec_rf_fin : ((h_mode == M_CK) ? spec_n1_ck0 : spec_q);
  assign spec_d     = use_n1_ck1 ? spec_n1_ck1 : (use_q1 ? spec_q1 : spec_early);

  // ---- Speculative RAS: 64-entry queue + 1-push write overlay ----
  function automatic logic [FTB_VA_BITS-1:0] arch_st(input logic [RAS_PTR_W-1:0] j);
    return aras_q.st[aras_q.ptr - aras_q.cnt[RAS_PTR_W-1:0] + RAS_PTR_W'(1) + j];
  endfunction

  function automatic logic [HSYM_W-1:0] arch_st_fold(input logic [RAS_PTR_W-1:0] j);
    return aras_fold_q[aras_q.ptr - aras_q.cnt[RAS_PTR_W-1:0] + RAS_PTR_W'(1) + j];
  endfunction

  /* verilator lint_off UNUSEDSIGNAL */
  function automatic logic [FTB_VA_BITS-1:0] rd_st(input rov_t o, input logic [RASQ_W-1:0] i);
    logic [FTB_VA_BITS-1:0] v;
    v = st_q[i];
    if (o.arch && !i[RASQ_W-1]) v = arch_st(i[RAS_PTR_W-1:0]);
    if (o.w && o.idx == i) v = o.val;
    return v;
  endfunction

  function automatic logic [HSYM_W-1:0] rd_st_fold(
    input rov_t o, input logic [HSYM_W-1:0] w_fold, input logic [RASQ_W-1:0] i
  );
    logic [HSYM_W-1:0] v;
    v = st_fold_q[i];
    if (o.arch && !i[RASQ_W-1]) v = arch_st_fold(i[RAS_PTR_W-1:0]);
    if (o.w && o.idx == i) v = w_fold;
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

  rst_t s_d1_ck, s_d1_ar, s_d1, s_d2, s_q1;
  logic [FTB_VA_BITS-1:0] rf_post_ras_top_va;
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
  assign s_d1 = (rr_mode == M_CK) ? s_d1_ck : s_d1_ar;
  always_comb s_d2 = do_op(s_d1, rf_g0_r_op, sv39_pack(rf_g0_r_val));
  always_comb s_q1 = do_op(start(2'd0, '0), g0_r_op, sv39_pack(g0_r_val));
  assign next_rp = refetch ? (rf_s0_go ? s_d2.p : s_d1.p) : (issue ? s_q1.p : s_old_p);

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
    spec_ring_o       = spec_q.ring;

    rf_post_ras_top_va   = (rr_mode == M_CK) ? rd_st(s_d1_ck.o, s_d1_ck.p.tosr)
                                             : ((aras_q.cnt != '0) ? aras_q.st[aras_q.ptr] : '0);
    rf_post_ras_nonempty = (s_d1.p.cnt != '0);
    rf_post_ras_top      = sv39_unpack(rf_post_ras_top_va);
    rf_post_ck.h.head    = spec_rf_post.head;
    rf_post_ck.h.ex_fh   = spec_rf_post.ex_fh;
    rf_post_ck.h.sc_fh   = spec_rf_post.sc_fh;
    rf_post_ck.h.bt_fh   = spec_rf_post.bt_fh;
    rf_post_ck.r         = '{tosr: s_d1.p.tosr, tosw: s_d1.p.tosw, cnt: s_d1.p.cnt, top: rf_post_ras_top_va};
    rf_post_ck.sc        = rf_post_sc_ck;
    rf_post_ex_fh        = spec_rf_post.ex_fh;
    rf_post_sc_fh        = spec_rf_post.sc_fh;
    rf_post_bt_fh        = spec_rf_post.bt_fh;
    rf_ck_ex_fh0         = spec_r1_ck.ex_fh[0];
    rf_ar_ex_fh0         = spec_r1_ar.ex_fh[0];

    // E1-V2.3 pre-folded st_fold_q[64] + aras_fold_q[32] (ZERO fold3_u32 & 3b-wide 64:1 mux on rf_ck_ras_fold!)
    begin
      logic [HSYM_W-1:0] f_hold, f_pop, f_push;
      f_hold         = st_fold_q[rf_s0_tosr];
      f_pop          = st_fold_q[nos_q[rf_s0_tosr]];
      f_push         = fold3_u32(rf_s0_rval[32:1]);
      rf_ck_ras_ne   = (rf_s0_rop == 2'd1) ? 1'b1
                     : ((rf_s0_rop == 2'd2) ? (rf_s0_cnt > RAS_CNT_W'(1)) : (rf_s0_cnt != '0));
      rf_ck_ras_fold = (rf_s0_rop == 2'd1) ? f_push
                     : (((rf_s0_rop == 2'd2) && (rf_s0_cnt != '0)) ? f_pop : f_hold);
      rf_ar_ras_ne   = (aras_q.cnt != '0);
      rf_ar_ras_fold = (aras_q.cnt != '0) ? aras_fold_q[aras_q.ptr] : '0;
    end
  end

  always_comb begin
    logic [HSYM_W-1:0] f_rr_val, f_r_val;
    f_rr_val    = fold3_u32(rr_val[32:1]);
    f_r_val     = fold3_u32(r_val[32:1]);
    st_d        = st_q;
    st_fold_d   = st_fold_q;
    nos_d       = nos_q;
    for (int j = 0; j < RASQ_N; j++) begin
      if (refetch) begin
        if (rf_s0_go && (rf_g0_r_op == 2'd1) && (s_d1.p.tosw == RASQ_W'(j))) begin
          st_d[j]      = sv39_pack(rf_g0_r_val);
          st_fold_d[j] = rf_g0_r_fold;
          nos_d[j]     = s_d1.p.tosr;
        end else begin
          st_d[j]      = (rr_mode == M_CK) ? rd_st(s_d1_ck.o, RASQ_W'(j))
                                           : rd_st(s_d1_ar.o, RASQ_W'(j));
          st_fold_d[j] = (rr_mode == M_CK) ? rd_st_fold(s_d1_ck.o, f_rr_val, RASQ_W'(j))
                                           : rd_st_fold(s_d1_ar.o, '0, RASQ_W'(j));
          nos_d[j]     = (rr_mode == M_CK) ? rd_nos(s_d1_ck.o, RASQ_W'(j)) : rd_nos(s_d1_ar.o, RASQ_W'(j));
        end
      end else if (issue && (g0_r_op == 2'd1) && (rp_q.tosw == RASQ_W'(j))) begin
        st_d[j]      = sv39_pack(g0_r_val);
        st_fold_d[j] = g0_r_fold;
        nos_d[j]     = rp_q.tosr;
      end else if (!issue && (r_op == 2'd1) &&
                   ((r_mode == M_CK) ? ck_write_slot_q[j] : (rp_q.tosw == RASQ_W'(j)))) begin
        st_d[j]      = sv39_pack(r_val);
        st_fold_d[j] = f_r_val;
        nos_d[j]     = (r_mode == M_CK) ? r_ck.tosr : rp_q.tosr;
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
      aras_fold_q  <= '0;
      st_q         <= '0;
      st_fold_q    <= '0;
      nos_q        <= '0;
    end else begin
      spec_q       <= spec_d;
      arch_sr_q    <= arch_sr_d;
      arch_ex_fh_q <= arch_ex_fh_d;
      arch_sc_fh_q <= arch_sc_fh_d;
      arch_bt_fh_q <= arch_bt_fh_d;
      rp_q         <= next_rp;
      aras_q       <= aras_d;
      aras_fold_q  <= aras_fold_d;
      st_q         <= st_d;
      st_fold_q    <= st_fold_d;
      nos_q        <= nos_d;
    end
  end

`ifndef SYNTHESIS
  assert property (@(posedge clk) disable iff (!rst_n) !(issue && (refetch || (h_mode == M_CK))));
  assert property (@(posedge clk) disable iff (!rst_n)
    !(rf_s0_go && (rr_mode == M_CK)) ||
    ((rf_ck_ras_ne === rf_post_ras_nonempty) &&
     (!rf_post_ras_nonempty || (rf_ck_ras_fold === fold3_u32(rf_post_ras_top[32:1])))));
  assert property (@(posedge clk) disable iff (!rst_n)
    !(rf_s0_go && (rr_mode == M_ARCH)) ||
    ((rf_ar_ras_ne === rf_post_ras_nonempty) &&
     (!rf_post_ras_nonempty || (rf_ar_ras_fold === fold3_u32(rf_post_ras_top[32:1])))));
  for (genvar j = 0; j < RASQ_N; j++) begin : g_st_fold_chk
    assert property (@(posedge clk) disable iff (!rst_n) st_fold_q[j] === fold3_u32(st_q[j][31:0]));
  end
  for (genvar j = 0; j < RAS_DEPTH; j++) begin : g_aras_fold_chk
    assert property (@(posedge clk) disable iff (!rst_n) aras_fold_q[j] === fold3_u32(aras_q.st[j][31:0]));
  end
`endif

  logic unused_ok;
  assign unused_ok = ^{r_ck.top, rr_ck.top, s_d1.o, s_d2.o, s_q1.o, r_val, rr_val, g0_r_val, rf_g0_r_val, rf_s0_rval};

endmodule

`default_nettype wire
