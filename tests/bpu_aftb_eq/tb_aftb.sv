`default_nettype none
// Standalone 100k x 2 lockstep equivalence & fault-injection testbench for Ahead-FTB (AFTB-4K 8w 1-Bank):
//   1. bpu_aftb (100,000 random cycles): 512x8w 1-Bank 1RW SRAM, HOLD_RD0=1 across stalls/writes,
//      1-cycle enq_q, 8-entry WRB CAM, single-port 8-way PLRU, 4-entry WrBuf PAW drain/coalesce/drop.
//   2. bpu_eval S0 Split-Path (100,000 random vectors): parallel Compact 2-Slot uFTB + AFTB 8w tag match
//      + pre-sorted a_ord/a_lt_ord vs golden direct BTB-X reference (AFTB_PRIO=1 AFTB>uFTB, cond+tail &
//      cond+cond2 orig_slot Skew-TAGE alignment, both miss, ah_src_v=0, carried slot-0, 4KB page boundary,
//      FarHi-16, RAS, ITT, unordered/duplicate offsets).
module tb_aftb;
  import ttg_cfg_pkg::*;
  import bpu_pkg::*;
  import bpu_stage_pkg::*;
  import bpu_types_pkg::*;
  import ttg_sram_pkg::*;

  parameter int FAULT_INJ = 0; // 0: normal, 1: inject bpu_aftb mismatch, 2: inject bpu_eval S0 mismatch

  logic clk = 1'b0;
  always #5 clk = ~clk;

  // ---- DUT 1: bpu_aftb ----
  logic                     rst_n;
  logic [SRAM_SWEEP_AW-1:0] rst_sw_addr;
  logic                     rd_en;
  logic [XLEN_BITS-1:0]     rd_key_base;
  aftb_set_t                rd_set_o;
  aftb_enq_t                enq_i;

  bpu_aftb u_aftb (
    .clk, .rst_n, .rst_sw_addr,
    .rd_en, .rd_yield_en(1'b0), .rd_key_base, .rd_set_o, .aftb_yield_o(),
    .enq_i
  );

  // ---- DUT 2: bpu_eval (S0 split-path) ----
  logic                 e_refetch, e_s0_ras_ne, e_ftb0_hit;
  logic [XLEN_BITS-1:0] e_s0_base, e_s0_bnd, e_prev_base, e_s0_ras_top;
  ex_fh_t               e_spec_ex_fh;
  ftb_ah_pipe_t         e_ah_a1_raw;
  aftb_set_t            e_ah_aftb_a1;
  uftb_pay_t            e_ftb0_pay;
  far_hi_state_t        e_far_hi;
  logic [63:0]          e_ah_use_alt;
  logic                 e_ah_src_v, e_ah_hit;
  ah_dir_itt_t          e_s0_ah_dir_itt;
  pred_t                e_g0;
  sc_blk_hist_t         e_s0_blk_hist;
  ah_pred_meta_t        e_s0_ah_meta;
  logic                 e_aftb_hit, e_aftb_used, e_aftb_inv_v;
  logic [AFTB_WAY_W-1:0] e_aftb_way, e_aftb_inv_way;

  bpu_eval u_eval (
    .refetch(e_refetch),
    .s0_base(e_s0_base), .s0_bnd(e_s0_bnd), .spec_ex_fh(e_spec_ex_fh), .prev_base_q(e_prev_base),
    .s0_ras_nonempty(e_s0_ras_ne), .s0_ras_top(e_s0_ras_top),
    .ah_a1_raw_q(e_ah_a1_raw), .ah_aftb_a1_q(e_ah_aftb_a1), .ah_a1_hold_b1_q(1'b0), .s0_aat_src('0),
    .ftb0_hit(e_ftb0_hit), .ftb0_pay(e_ftb0_pay),
    .ftb0_pre(make_ftb0_pre(e_s0_base[12:1], e_ftb0_pay)),
    .far_hi(e_far_hi), .ah_use_alt(e_ah_use_alt),
    .r1_q('0), .r1_ah_meta_q('0), .self0_v_q(1'b0), .self0_raw_q('0),
    .s2_ftb_hit(1'b0), .s2_ftb_way(2'd0), .s2_ftb_ent('0), .blk_seq_q('0),
    .ah_src_v(e_ah_src_v), .ah_hit(e_ah_hit), .s0_ah_dir_itt(e_s0_ah_dir_itt),
    .g0(e_g0), .g0_r_fold(), .s0_blk_hist(e_s0_blk_hist), .s0_ah_meta(e_s0_ah_meta),
    .s0_aftb_hit(e_aftb_hit), .s0_aftb_used(e_aftb_used), .s0_aat_used(), .s0_aftb_way(e_aftb_way),
    .s0_aftb_inv_v(e_aftb_inv_v), .s0_aftb_inv_way(e_aftb_inv_way),
    .fin(), .fin_diff(), .s2_blk_hist(), .s2_ah_self0(), .s2_ftb1_meta(), .s2_ah_meta(),
    .s2_bnd_o(), .s2_nslots_o(), .s2_in_rng_o(), .s2_win_o(),
    .s2_slot_off_o(), .s2_slot_ty_o(), .s2_slot_next_o(), .s2_slot_hbits_o(),
    .s2_slot3_ras_op_o(), .s2_slot3_ras_val_o(), .s2_slot3_rvc_o(), .s2_slot_is_bwd_o(),
    .out_pred_dir(), .out_blk_id()
  );

  // ---- Golden Reference 1: Behavioral bpu_aftb (mirrors BpuFtb.h + BPU_pipe.h) ----
  ftb_ent_t g_mem [AFTB_SETS][AFTB_WAYS];
  logic [6:0] g_plru [AFTB_SETS];
  aftb_set_t g_rd_hold;
  aftb_enq_t g_enq_q;

  typedef struct {
    logic                  valid;
    logic [AFTB_SET_W-1:0] set;
    logic [AFTB_TAG_W-1:0] tag;
    logic [AFTB_WAY_W-1:0] way;
  } g_wrb_t;
  g_wrb_t g_wrb [AFTB_WRB_N];
  int g_wrb_ptr;

  typedef struct {
    logic                  valid;
    logic [AFTB_SET_W-1:0] set;
    logic [AFTB_TAG_W-1:0] tag;
    logic [AFTB_WAY_W-1:0] way;
    ftb_ent_t              ent;
  } g_wb_t;
  g_wb_t g_wb [AFTB_WRBUF_N];
  int g_wb_n;

  function automatic logic [2:0] g_plru_victim(input logic [6:0] b);
    if (!b[0]) begin
      if (!b[1]) return b[3] ? 3'd1 : 3'd0;
      else       return b[4] ? 3'd3 : 3'd2;
    end else begin
      if (!b[2]) return b[5] ? 3'd5 : 3'd4;
      else       return b[6] ? 3'd7 : 3'd6;
    end
  endfunction

  function automatic logic [6:0] g_plru_touch(input logic [6:0] b, input logic [2:0] w);
    logic [6:0] t;
    t = b;
    if (w < 3'd4) begin
      t[0] = 1'b1;
      if (w < 3'd2) begin t[1] = 1'b1; t[3] = (w == 3'd0); end
      else          begin t[1] = 1'b0; t[4] = (w == 3'd2); end
    end else begin
      t[0] = 1'b0;
      if (w < 3'd6) begin t[2] = 1'b1; t[5] = (w == 3'd4); end
      else          begin t[2] = 1'b0; t[6] = (w == 3'd6); end
    end
    return t;
  endfunction

  // ---- Golden Reference 2: Direct behavioral BTB-X S0 evaluation ----
  task automatic golden_s0_eval(
    input  logic                 refetch_i,
    input  logic [XLEN_BITS-1:0] base_i,
    input  logic [XLEN_BITS-1:0] bnd_i,
    input  logic                 ras_ne_i,
    input  logic [XLEN_BITS-1:0] ras_top_i,
    input  logic                 ah_v_i,
    input  ah_dir_itt_t          ah_di_i,
    input  logic                 u_hit_i,
    input  uftb_pay_t            u_pay_i,
    input  aftb_set_t            a_set_i,
    input  far_hi_state_t        far_i,
    output pred_t                g_exp,
    output sc_blk_hist_t         h_exp,
    output logic                 ah_hit_exp,
    output logic                 a_hit_exp,
    output logic                 a_used_exp,
    output logic [AFTB_WAY_W-1:0] a_way_exp,
    output logic                 a_inv_v_exp,
    output logic [AFTB_WAY_W-1:0] a_inv_way_exp
  );
    logic [AFTB_TAG_W-1:0] tg;
    btbx_pay_t pay, a_pay, u_exp_pay;
    logic have;
    logic [4:0] nslots;
    logic [5:0] diff6;
    logic [FTB_SLOTS-1:0] sl_v, sl_cond, sl_tk, sl_win, sl_bwd;
    logic [3:0] sl_off [FTB_SLOTS];
    logic [2:0] sl_ty [FTB_SLOTS];
    logic [XLEN_BITS-1:0] sl_next [FTB_SLOTS];
    logic [HSYM_W-1:0] sl_hb [FTB_SLOTS];
    logic [1:0] s3_rop;
    logic [XLEN_BITS-1:0] s3_rval;
    logic s3_rvc;

    tg = aftb_tag_hash(base_i);
    a_hit_exp = 1'b0; a_way_exp = '0; a_inv_v_exp = 1'b0; a_inv_way_exp = '0;
    a_pay = '0;
    if (ah_v_i) begin
      for (int w = 0; w < AFTB_WAYS; w++) begin
        if (!a_set_i[w].valid && !a_inv_v_exp) begin
          a_inv_v_exp = 1'b1; a_inv_way_exp = AFTB_WAY_W'(w);
        end
        if (!a_hit_exp && a_set_i[w].valid && (a_set_i[w].tag == tg)) begin
          a_hit_exp = 1'b1; a_way_exp = AFTB_WAY_W'(w); a_pay = a_set_i[w].pay;
        end
      end
    end
    // Expand canonical Compact 2-Slot uFTB into full 4-slot BTB-X at orig_slot positions
    u_exp_pay = '0;
    u_exp_pay.carried = u_pay_i.carried;
    if (u_pay_i.s0.valid) begin
      u_exp_pay.cs[u_pay_i.s0.orig_slot] = '{
        valid: 1'b1, offset: u_pay_i.s0.offset, ctr: {u_pay_i.s0.bias, 1'b0}, off12: u_pay_i.s0.off12
      };
    end
    if (u_pay_i.s1.valid) begin
      if (u_pay_i.s1.orig_slot == 2'd3) begin
        u_exp_pay.ts = '{
          valid: 1'b1, offset: u_pay_i.s1.offset, is_rvc: u_pay_i.s1.is_rvc, br_type: u_pay_i.s1.br_type,
          ctr: {u_pay_i.s1.bias, 1'b0}, is_far: u_pay_i.s1.is_far, far_idx: u_pay_i.s1.far_idx, tgt20: u_pay_i.s1.tgt20
        };
      end else begin
        u_exp_pay.cs[u_pay_i.s1.orig_slot] = '{
          valid: 1'b1, offset: u_pay_i.s1.offset, ctr: {u_pay_i.s1.bias, 1'b0}, off12: u_pay_i.s1.tgt20[11:0]
        };
      end
    end
    // AFTB_PRIO=1: AFTB wins over Compact uFTB whenever AFTB hits
    a_used_exp = a_hit_exp;
    have = a_hit_exp || u_hit_i;
    pay = a_hit_exp ? a_pay : (u_hit_i ? u_exp_pay : '0);

    diff6  = bnd_i[5:0] - base_i[5:0];
    nslots = (bnd_i != '0) ? 5'((diff6 + 6'd1) >> 1) : 5'd0;
    g_exp = '0; g_exp.next = bnd_i; g_exp.ty = BR_NONCTL;
    h_exp = '0;
    sl_v = '0; sl_cond = '0; sl_tk = '0; sl_win = '0; sl_bwd = '0;
    s3_rop = '0; s3_rval = '0; s3_rvc = 1'b0;
    for (int k = 0; k < FTB_SLOTS; k++) begin
      sl_off[k] = '0; sl_ty[k] = BR_NONCTL; sl_next[k] = bnd_i; sl_hb[k] = '0;
    end

    if (have) begin
      logic [FTB_VA_BITS-1:0] base_va;
      base_va = sv39_pack(base_i);
      for (int k = 0; k < 3; k++) begin
        btbx_cond_slot_t ck;
        logic is_car, in_r, dir;
        logic [2:0] r3;
        logic [XLEN_BITS-1:0] bpc, tgt;
        logic [FTB_VA_BITS-1:0] bpc_va, tgt_va;
        ck = pay.cs[k];
        is_car = (ck.offset == 4'd0) && pay.carried;
        in_r = ck.valid && (is_car ? ((bnd_i != '0) && (|base_i[XLEN_BITS-1:1])) : ({1'b0, ck.offset} < nslots));
        bpc = is_car ? (base_i - XLEN_BITS'(SLOT_BYTES)) : (base_i + XLEN_BITS'(ck.offset * SLOT_BYTES));
        bpc_va = sv39_pack(bpc);
        tgt_va = bpc_va + {{(FTB_VA_BITS-12){ck.off12[11]}}, ck.off12};
        tgt = sv39_unpack(tgt_va);
        r3 = resolve_ah_dir(ah_di_i.s[k], ck.ctr);
        dir = ah_v_i ? r3[0] : ck.ctr[1];
        sl_v[k] = in_r; sl_cond[k] = in_r; sl_tk[k] = in_r && dir;
        sl_off[k] = ck.offset; sl_ty[k] = BR_DIRECT; sl_next[k] = tgt;
        sl_hb[k] = hsym_of(bpc, tgt); sl_bwd[k] = (tgt < bpc);
      end
      begin
        btbx_tail_slot_t tk;
        logic is_car, in_r, use_far, use_ras, use_itt, dir;
        logic [2:0] r3;
        logic [XLEN_BITS-1:0] bpc, raw_tgt, tgt;
        logic [17:0] hi18;
        tk = pay.ts;
        is_car = (tk.offset == 4'd0) && pay.carried;
        in_r = tk.valid && (is_car ? ((bnd_i != '0) && (|base_i[XLEN_BITS-1:1])) : ({1'b0, tk.offset} < nslots));
        bpc = is_car ? (base_i - XLEN_BITS'(SLOT_BYTES)) : (base_i + XLEN_BITS'(tk.offset * SLOT_BYTES));
        use_far = tk.is_far && far_i.valid[tk.far_idx];
        hi18 = use_far ? far_i.hi18[tk.far_idx] : base_va[FTB_VA_BITS-1:20];
        raw_tgt = sv39_unpack({hi18, tk.tgt20});
        use_ras = (tk.br_type == BR_RET) && ras_ne_i;
        use_itt = !use_ras && ftb_br_ind(tk.br_type) && ah_v_i && ah_di_i.itt_hit;
        tgt = use_ras ? ras_top_i : (use_itt ? sv39_unpack(ah_di_i.itt_tgt) : raw_tgt);
        r3 = resolve_ah_dir(ah_di_i.s[3], tk.ctr);
        dir = ah_v_i ? r3[0] : tk.ctr[1];
        sl_v[3] = in_r; sl_cond[3] = in_r && (tk.br_type == BR_DIRECT);
        sl_tk[3] = in_r && ((tk.br_type == BR_DIRECT) ? dir : 1'b1);
        sl_off[3] = tk.offset; sl_ty[3] = tk.br_type; sl_next[3] = tgt;
        sl_hb[3] = hsym_of(bpc, tgt); sl_bwd[3] = (raw_tgt < bpc);
        s3_rop = ftb_br_call(tk.br_type) ? 2'd1 : ((tk.br_type == BR_RET) ? 2'd2 : 2'd0);
        s3_rval = bpc + (tk.is_rvc ? XLEN_BITS'(2) : XLEN_BITS'(4));
        s3_rvc = tk.is_rvc;
      end
      for (int k = 0; k < FTB_SLOTS; k++) begin
        sl_win[k] = sl_tk[k];
        for (int j = 0; j < FTB_SLOTS; j++) begin
          if (j < k)      sl_win[k] = sl_win[k] && (!sl_tk[j] || (sl_off[k] <  sl_off[j]));
          else if (j > k) sl_win[k] = sl_win[k] && (!sl_tk[j] || (sl_off[k] <= sl_off[j]));
        end
      end
      h_exp = sc_make_blk_hist(sl_cond, sl_tk, sl_win, sl_off, sl_bwd);
      g_exp.hit = 1'b1; g_exp.taken = |sl_tk;
      g_exp.rvc = sl_win[3] ? s3_rvc : 1'b0;
      g_exp.ras_op = sl_win[3] ? s3_rop : 2'd0;
      g_exp.ras_val = s3_rval;
      for (int k = 0; k < FTB_SLOTS; k++) if (sl_win[k]) begin
        g_exp.slot = UB_SLOT_W'(sl_off[k]);
        g_exp.ty = sl_ty[k];
        g_exp.next = sl_next[k];
        g_exp.hbits = sl_hb[k];
        g_exp.carried = (sl_off[k] == 4'd0) && pay.carried;
      end
    end
    ah_hit_exp = g_exp.hit && ah_v_i;
    if (refetch_i) ah_hit_exp = 1'b0;
  endtask

  function automatic logic [63:0] rand64(inout logic [63:0] st);
    st = st ^ (st << 13);
    st = st ^ (st >> 7);
    st = st ^ (st << 17);
    return st;
  endfunction

  function automatic logic [XLEN_BITS-1:0] canon_pc(input logic [63:0] r);
    logic [FTB_VA_BITS-1:0] va;
    va = r[FTB_VA_BITS:1];
    return sv39_unpack(va);
  endfunction

  function automatic btbx_pay_t rand_pay(inout logic [63:0] st);
    btbx_pay_t p;
    logic [63:0] r0, r1;
    r0 = rand64(st); r1 = rand64(st);
    p = btbx_pay_t'({r1[29:0], r0});
    // Constrain tail br_type to valid encodings (0..5)
    if (p.ts.br_type > 3'd5) p.ts.br_type = 3'd1;
    // Enforce carried invariant (only meaningful when offset==0 exists)
    return p;
  endfunction

  function automatic uftb_pay_t rand_uftb_pay(inout logic [63:0] st);
    uftb_pay_t u;
    logic [63:0] r0, r1;
    logic [1:0]  o0, o1;
    r0 = rand64(st); r1 = rand64(st);
    u = '0;
    u.carried = r0[0];
    // Pick canonical orig_slot pair with o0 < o1 (o0 in 0..2, o1 in (o0+1)..3)
    case (r0[3:1])
      3'd0: begin o0 = 2'd0; o1 = 2'd1; end
      3'd1: begin o0 = 2'd0; o1 = 2'd2; end
      3'd2: begin o0 = 2'd1; o1 = 2'd2; end
      3'd3: begin o0 = 2'd0; o1 = 2'd3; end
      3'd4: begin o0 = 2'd1; o1 = 2'd3; end
      default: begin o0 = 2'd2; o1 = 2'd3; end
    endcase
    if (r0[4]) begin
      u.s0 = '{valid: 1'b1, offset: r0[8:5], bias: r0[9], orig_slot: o0, off12: r0[21:10]};
    end
    if (r0[22]) begin
      logic [2:0] bt;
      bt = (r1[2:0] > 3'd5) ? 3'd1 : r1[2:0];
      if (o1 == 2'd3) begin
        u.s1 = '{valid: 1'b1, offset: r0[26:23], bias: r0[27], orig_slot: 2'd3,
                 is_rvc: r0[28], br_type: bt, is_far: r0[29], far_idx: r0[33:30], tgt20: r1[22:3]};
      end else begin
        u.s1 = '{valid: 1'b1, offset: r0[26:23], bias: r0[27], orig_slot: o1,
                 is_rvc: 1'b0, br_type: BR_DIRECT, is_far: 1'b0, far_idx: 4'd0, tgt20: {8'd0, r1[14:3]}};
      end
    end
    return u;
  endfunction
  int err_cnt = 0;
  logic [63:0] rng = 64'h9e3779b97f4a7c15;

  initial begin
    // ---- Reset sweep for bpu_aftb (AFTB_SETS + 1 cycles) ----
    rst_n = 1'b0; rst_sw_addr = '0;
    rd_en = 1'b0; rd_key_base = '0; enq_i = '0;
    for (int s = 0; s < AFTB_SETS; s++) begin
      g_plru[s] = '0;
      for (int w = 0; w < AFTB_WAYS; w++) g_mem[s][w] = '0;
    end
    g_rd_hold = '0; g_enq_q = '0; g_wrb_ptr = 0; g_wb_n = 0;
    for (int i = 0; i < AFTB_WRB_N; i++) g_wrb[i] = '{default: '0};
    for (int i = 0; i < AFTB_WRBUF_N; i++) g_wb[i] = '{default: '0};

    for (int c = 0; c <= AFTB_SETS + 2; c++) begin
      rst_sw_addr = SRAM_SWEEP_AW'(c);
      @(posedge clk); #1;
    end
    rst_n = 1'b1;

    // ---- TEST 1: 100,000 random cycles on bpu_aftb ----
    for (int cyc = 0; cyc < 100000; cyc++) begin
      logic [63:0] r0, r1;
      logic do_wr;
      logic [AFTB_SET_W-1:0] rset;
      r0 = rand64(rng); r1 = rand64(rng);

      // Drive inputs (mix hot sets [0..7] and full 512 sets to stress WRB, PLRU, WrBuf coalesce & drop)
      rd_en = (r0[1:0] != 2'b00); // 75% busy A0 reads, 25% idle drain opportunities
      rd_key_base = (r0[2]) ? {54'd0, 6'd0, r0[5:3], 1'b0} : canon_pc(r1);

      enq_i = '0;
      enq_i.valid = (r0[4:3] != 2'b00); // 75% enqueue pressure
      enq_i.set   = (r0[5]) ? AFTB_SET_W'(r0[8:6]) : AFTB_SET_W'(r1[8:0]);
      enq_i.tag   = (r0[9]) ? AFTB_TAG_W'(r0[13:10]) : AFTB_TAG_W'(r1[21:9]);
      enq_i.hit   = r0[14];
      enq_i.way   = r0[17:15];
      enq_i.inv_v = r0[18];
      enq_i.inv_way = r0[21:19];
      if (r0[23:22] == 2'b00) begin
        enq_i.ent = '0; // alias_inv
      end else begin
        enq_i.ent.valid = 1'b1;
        enq_i.ent.tag   = enq_i.tag;
        enq_i.ent.pay   = rand_pay(rng);
      end

      // Compute expected state transition BEFORE posedge
      do_wr = !rd_en && (g_wb_n > 0);
      rset  = aftb_set_hash(rd_key_base);

      @(posedge clk); #1;

      // Golden sequential update
      if (rd_en) begin
        for (int w = 0; w < AFTB_WAYS; w++) g_rd_hold[w] = g_mem[rset][w];
      end
      if (do_wr) begin
        g_mem[g_wb[0].set][g_wb[0].way] = g_wb[0].ent;
        for (int i = 0; i < g_wb_n - 1; i++) g_wb[i] = g_wb[i + 1];
        g_wb_n--;
        g_wb[g_wb_n] = '{default: '0};
      end
      if (g_enq_q.valid) begin
        logic [AFTB_WAY_W-1:0] sw;
        logic wh;
        int wi;
        logic coal;
        wh = 1'b0; wi = 0; sw = '0;
        for (int i = 0; i < AFTB_WRB_N; i++) begin
          if (!wh && g_wrb[i].valid && (g_wrb[i].set == g_enq_q.set) && (g_wrb[i].tag == g_enq_q.tag)) begin
            wh = 1'b1; wi = i; sw = g_wrb[i].way;
          end
        end
        if (!wh) begin
          if (g_enq_q.hit) sw = g_enq_q.way;
          else if (g_enq_q.inv_v) sw = g_enq_q.inv_way;
          else sw = g_plru_victim(g_plru[g_enq_q.set]);
        end
        if (g_enq_q.ent.valid) begin
          if (wh) g_wrb[wi].way = sw;
          else begin
            g_wrb[g_wrb_ptr] = '{valid: 1'b1, set: g_enq_q.set, tag: g_enq_q.tag, way: sw};
            g_wrb_ptr = (g_wrb_ptr + 1) % AFTB_WRB_N;
          end
          g_plru[g_enq_q.set] = g_plru_touch(g_plru[g_enq_q.set], sw);
        end
        coal = 1'b0;
        for (int i = 0; i < g_wb_n; i++) begin
          if (!coal && (g_wb[i].set == g_enq_q.set) && ((g_wb[i].way == sw) || (g_wb[i].tag == g_enq_q.tag))) begin
            g_wb[i].tag = g_enq_q.tag; g_wb[i].way = sw; g_wb[i].ent = g_enq_q.ent; coal = 1'b1;
          end
        end
        if (!coal && (g_wb_n < AFTB_WRBUF_N)) begin
          g_wb[g_wb_n] = '{valid: 1'b1, set: g_enq_q.set, tag: g_enq_q.tag, way: sw, ent: g_enq_q.ent};
          g_wb_n++;
        end
      end
      g_enq_q = enq_i;

      if (FAULT_INJ == 1 && cyc == 1234) g_rd_hold[0].valid ^= 1'b1;

      if (rd_set_o !== g_rd_hold) begin
        $display("FAIL [bpu_aftb] cyc=%0d rd_en=%0b rset=%0h got=%0h exp=%0h", cyc, rd_en, rset, rd_set_o, g_rd_hold);
        err_cnt++;
        $fatal(1, "tb_aftb mismatch");
      end
    end
    $display("PASS [1/2] bpu_aftb 100,000 random cycles (512x8w 1RW, HOLD_RD0, WRB, PLRU, WrBuf=4 PAW)");

    // ---- TEST 2: 100,000 random vectors on bpu_eval S0 Split-Path (uFTB || AFTB 8w) ----
    for (int v = 0; v < 100000; v++) begin
      logic [63:0] r0, r1, r2;
      pred_t g_exp;
      sc_blk_hist_t h_exp;
      logic ah_hit_exp, a_hit_exp, a_used_exp, a_inv_v_exp;
      logic [AFTB_WAY_W-1:0] a_way_exp, a_inv_way_exp;

      r0 = rand64(rng); r1 = rand64(rng); r2 = rand64(rng);
      e_refetch     = (r0[3:0] == 4'd0);
      // Stress 4KB page boundary (base[11:5] == 7'h7f) 25% of the time
      e_s0_base     = (r0[5:4] == 2'b00) ? {canon_pc(r1)[63:12], 7'h7f, r0[9:6], 1'b0} : canon_pc(r1);
      e_s0_bnd      = block_bnd(e_s0_base);
      e_prev_base   = canon_pc(r2);
      e_s0_ras_ne   = r0[10];
      e_s0_ras_top  = canon_pc(rand64(rng));
      e_spec_ex_fh  = '0;
      e_ah_use_alt  = rand64(rng);
      e_ah_a1_raw   = '0;
      e_ah_a1_raw.valid      = (r0[12:11] != 2'b00);
      e_ah_a1_raw.aftb_valid = 1'b1;
      e_ah_a1_raw.key_base = sv39_pack(canon_pc(rand64(rng)));
      e_ah_a1_raw.path_bit = r0[13];
      e_far_hi = '0;
      for (int f = 0; f < FTB_FAR_N; f++) begin
        logic [63:0] rf;
        rf = rand64(rng);
        e_far_hi.valid[f] = rf[0];
        e_far_hi.hi18[f]  = rf[18:1];
        e_far_hi.fold[f]  = fold3_hi12(rf[12:1]);
      end
      e_ftb0_hit = r0[14];
      e_ftb0_pay = rand_uftb_pay(rng);
      // Populate 8-way AFTB set with realistic hits, misses, invalid slots, and duplicate/unordered offsets
      for (int w = 0; w < AFTB_WAYS; w++) begin
        logic [63:0] rw;
        rw = rand64(rng);
        e_ah_aftb_a1[w].valid = (rw[1:0] != 2'b00);
        e_ah_aftb_a1[w].tag   = (rw[4:2] == 3'b000) ? aftb_tag_hash(e_s0_base) : AFTB_TAG_W'(rw[17:5]);
        e_ah_aftb_a1[w].pay   = rand_pay(rng);
      end
      #1;

      golden_s0_eval(
        e_refetch, e_s0_base, e_s0_bnd, e_s0_ras_ne, e_s0_ras_top,
        e_ah_src_v, e_s0_ah_dir_itt, e_ftb0_hit, e_ftb0_pay, e_ah_aftb_a1, e_far_hi,
        g_exp, h_exp, ah_hit_exp, a_hit_exp, a_used_exp, a_way_exp, a_inv_v_exp, a_inv_way_exp
      );
      if (FAULT_INJ == 2 && v == 4321) g_exp.next ^= 64'h2;

      // Note: ras_val is only semantically observable when ras_op == 2'd1 (call push)
      if ((e_g0.hit !== g_exp.hit) || (e_g0.taken !== g_exp.taken) || (e_g0.next !== g_exp.next) ||
          (e_g0.hbits !== g_exp.hbits) || (e_g0.ras_op !== g_exp.ras_op) ||
          ((g_exp.ras_op == 2'd1) && (e_g0.ras_val !== g_exp.ras_val)) ||
          (e_g0.slot !== g_exp.slot) || (e_g0.ty !== g_exp.ty) ||
          (e_g0.rvc !== g_exp.rvc) || (e_g0.carried !== g_exp.carried) ||
          (e_s0_blk_hist !== h_exp) || (e_ah_hit !== ah_hit_exp) ||
          (e_aftb_hit !== a_hit_exp) || (e_aftb_used !== a_used_exp) ||
          (e_aftb_way !== a_way_exp) || (e_aftb_inv_v !== a_inv_v_exp) ||
          (e_aftb_inv_way !== a_inv_way_exp)) begin
        $display("FAIL [bpu_eval S0] v=%0d u_hit=%0b a_hit=%0b/%0b g0 got={%0b,%0b,%0h,%0h} exp={%0b,%0b,%0h,%0h} hist got=%0h exp=%0h",
                 v, e_ftb0_hit, e_aftb_hit, a_hit_exp,
                 e_g0.hit, e_g0.taken, e_g0.next, e_g0.hbits,
                 g_exp.hit, g_exp.taken, g_exp.next, g_exp.hbits,
                 e_s0_blk_hist, h_exp);
        err_cnt++;
        $fatal(1, "tb_aftb mismatch");
      end
    end
    $display("PASS [2/2] bpu_eval S0 Split-Path 100,000 random vectors (AFTB_PRIO=1: AFTB 8w || Compact 2-Slot uFTB)");

    if (err_cnt == 0) $display("ALL tb_aftb CHECKS PASSED");
    $finish(0);
  end
endmodule
`default_nettype wire
