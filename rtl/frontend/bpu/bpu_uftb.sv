// Ref: front-end/BPU/BPU_pipe.h (uFTB btbx_u256_opt: 64x4 BTB-X FF, W0/C0 pre-decoded, clear-only-valid/carried)
`default_nettype none

module bpu_uftb import ttg_cfg_pkg::*; import bpu_pkg::*; import bpu_stage_pkg::*; import bpu_types_pkg::*; (
  input  logic                 clk,
  input  logic                 rst_n,
  // 0-cycle combinational S0 lookup (raw 94b compressed BTB-X payload + 18b W0 pre-folded hbits)
  input  logic [FTB_S0_TAG_W+$clog2(FTB_S0_SETS)-1:0] rd_w18,
  output logic                                        rd_hit,
  output btbx_pay_t                                   rd_pay,
  output ftb0_pre_t                                   rd_pre,
  // Registered W0 write input (from bpu_ftb_arrays uftb_wr_*_q; priority: commit mirror > S2 FastFill)
  input  logic                                        wr_en,
  input  logic [FTB_S0_TAG_W+$clog2(FTB_S0_SETS)-1:0] wr_w18,
  input  btbx_pay_t                                   wr_pay,
  input  logic                                        wr_has_taken,
  // Registered C0 predecode false-branch slot clear input (from bpu_ftb_arrays uftb_clr_*_q)
  input  logic                                        clr_en,
  input  logic [FTB_S0_TAG_W+$clog2(FTB_S0_SETS)-1:0] clr_w18,
  input  logic [3:0]                                  clr_off
);

  localparam int SETS  = FTB_S0_SETS;   // 64
  localparam int WAYS  = FTB_S0_WAYS;   // 4
  localparam int TAG_W = FTB_S0_TAG_W;  // 12
  localparam int SET_W = $clog2(SETS);  // 6
  localparam int WAY_W = $clog2(WAYS);  // 2

  // Separated FF arrays (1D unpacked only; tag/valid/plru small for fast W0/C0 & S0 tag match)
  btbx_pay_t [WAYS-1:0]          pay_q   [SETS];
  ftb0_pre_t [WAYS-1:0]          pre_q   [SETS];
  logic [WAYS-1:0][TAG_W-1:0]    tag_q   [SETS];
  logic [SETS-1:0][WAYS-1:0]     valid_q;
  logic [SETS-1:0][2:0]          plru_q;

  // Stage W0 -> W1 & C0 -> C1 pre-decoded pipeline registers (pure FF drives 64-set array)
  logic                 w1_fire_q, w1_fire_d;
  logic [SET_W-1:0]     w1_set_q;
  logic [WAYS-1:0]      w1_woh_q, w1_woh_d;
  logic [TAG_W-1:0]     w1_tag_q;
  btbx_pay_t            w1_pay_q, w1_pay_d;
  ftb0_pre_t            w1_pre_q, w1_pre_d;
  logic [2:0]           w1_plru_q, w1_plru_d;

  logic                 c1_fire_q, c1_fire_d;
  logic [SET_W-1:0]     c1_set_q;
  logic [WAYS-1:0]      c1_woh_q, c1_woh_d;
  logic [FTB_SLOTS-1:0] c1_smask_q, c1_smask_d;
  logic                 c1_kill_way_q, c1_kill_way_d;
  logic                 c1_kill_car_q, c1_kill_car_d;

  logic [SET_W-1:0] rd_s, wr_s, clr_s;
  logic [TAG_W-1:0] rd_tg, wr_tg, clr_tg;

  assign rd_s   = rd_w18[SET_W-1:0] ^ rd_w18[2*SET_W-1:SET_W];
  assign wr_s   = wr_w18[SET_W-1:0] ^ wr_w18[2*SET_W-1:SET_W];
  assign clr_s  = clr_w18[SET_W-1:0] ^ clr_w18[2*SET_W-1:SET_W];
  assign rd_tg  = rd_w18[SET_W +: TAG_W];
  assign wr_tg  = wr_w18[SET_W +: TAG_W];
  assign clr_tg = clr_w18[SET_W +: TAG_W];

  // ---- Stage W0: pre-decode write set/way/PLRU (with C1->W0 then W1->W0 bypass; W1 wins over C1) ----
  always_comb begin
    logic [WAYS-1:0]            v_cur, m_wr, m_inv;
    logic [WAYS-1:0][TAG_W-1:0] t_cur;
    logic [2:0]                 pb, pn;
    logic [WAY_W-1:0]           vic, sel_w;
    logic                       hit_f, inv_f, any_v, has_off0;

    v_cur = valid_q[wr_s];
    t_cur = tag_q[wr_s];
    pb    = plru_q[wr_s];
    if (c1_fire_q && c1_kill_way_q && (c1_set_q == wr_s)) begin
      v_cur = v_cur & ~c1_woh_q;
    end
    if (w1_fire_q && (w1_set_q == wr_s)) begin
      for (int w = 0; w < WAYS; w++) begin
        if (w1_woh_q[w]) begin
          v_cur[w] = 1'b1;
          t_cur[w] = w1_tag_q;
        end
      end
      pb = w1_plru_q;
    end

    vic   = !pb[0] ? (pb[1] ? 2'd1 : 2'd0) : (pb[2] ? 2'd3 : 2'd2);
    hit_f = 1'b0; inv_f = 1'b0; sel_w = vic;
    m_wr  = '0; m_inv = '0;
    for (int w = 0; w < WAYS; w++) begin
      m_wr[w]  = v_cur[w] && (t_cur[w] == wr_tg);
      m_inv[w] = !v_cur[w];
    end
    for (int w = 0; w < WAYS; w++) if (!inv_f && m_inv[w]) begin inv_f = 1'b1; sel_w = WAY_W'(w); end
    for (int w = 0; w < WAYS; w++) if (!hit_f && m_wr[w])  begin hit_f = 1'b1; sel_w = WAY_W'(w); end

    any_v    = wr_pay.ts.valid;
    has_off0 = wr_pay.ts.valid && (wr_pay.ts.offset == 4'd0);
    for (int k = 0; k < 3; k++) begin
      if (wr_pay.cs[k].valid) begin
        any_v = 1'b1;
        if (wr_pay.cs[k].offset == 4'd0) has_off0 = 1'b1;
      end
    end
    w1_pay_d         = wr_pay;
    w1_pay_d.carried = has_off0 && wr_pay.carried;
    // Bijective w18[11:0] == base[12:1] guarantees sum14/fold3/carry are 100% exact at W0 write time!
    w1_pre_d         = make_ftb0_pre(wr_w18[11:0], w1_pay_d);

    w1_fire_d = wr_en && any_v && (hit_f || wr_has_taken);
    w1_woh_d  = WAYS'(1) << sel_w;
    pn        = pb;
    if (sel_w < 2'd2) begin pn[0] = 1'b1; pn[1] = (sel_w == 2'd0); end
    else              begin pn[0] = 1'b0; pn[2] = (sel_w == 2'd2); end
    w1_plru_d = pn;
  end

  // ---- Stage C0: pre-decode clear way & 4b slot mask (reads only small tag/valid/offset, zero payload RMW) ----
  always_comb begin
    logic [WAYS-1:0]         m_clr;
    logic [WAY_W-1:0]        clr_w;
    logic                    clr_f, any_rem;
    logic [FTB_SLOTS-1:0]    smask;
    logic [2:0]              c_cv;
    logic [2:0][3:0]         c_co;
    logic                    c_tv;
    logic [3:0]              c_to;

    m_clr = '0; clr_f = 1'b0; clr_w = 2'd0;
    for (int w = 0; w < WAYS; w++) begin
      m_clr[w] = valid_q[clr_s][w] && (tag_q[clr_s][w] == clr_tg);
      if (!clr_f && m_clr[w]) begin clr_f = 1'b1; clr_w = WAY_W'(w); end
    end
    for (int k = 0; k < 3; k++) begin
      c_cv[k] = pay_q[clr_s][clr_w].cs[k].valid;
      c_co[k] = pay_q[clr_s][clr_w].cs[k].offset;
    end
    c_tv = pay_q[clr_s][clr_w].ts.valid;
    c_to = pay_q[clr_s][clr_w].ts.offset;
    smask = 4'd0; any_rem = 1'b0;
    for (int k = 0; k < 3; k++) begin
      if (c_cv[k] && (c_co[k] == clr_off)) smask[k] = 1'b1;
      else if (c_cv[k]) any_rem = 1'b1;
    end
    if (c_tv && (c_to == clr_off)) smask[3] = 1'b1;
    else if (c_tv) any_rem = 1'b1;

    c1_fire_d     = clr_en && clr_f && (|smask);
    c1_woh_d      = WAYS'(1) << clr_w;
    c1_smask_d    = smask;
    c1_kill_way_d = !any_rem;
    c1_kill_car_d = !any_rem || (clr_off == 4'd0);
  end

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      w1_fire_q     <= 1'b0; w1_set_q <= '0; w1_woh_q <= '0; w1_tag_q <= '0;
      w1_pay_q      <= '0; w1_pre_q <= '0; w1_plru_q <= '0;
      c1_fire_q     <= 1'b0; c1_set_q <= '0; c1_woh_q <= '0; c1_smask_q <= '0;
      c1_kill_way_q <= 1'b0; c1_kill_car_q <= 1'b0;
    end else begin
      w1_fire_q <= w1_fire_d;
      if (w1_fire_d) begin
        w1_set_q  <= wr_s;
        w1_woh_q  <= w1_woh_d;
        w1_tag_q  <= wr_tg;
        w1_pay_q  <= w1_pay_d;
        w1_pre_q  <= w1_pre_d;
        w1_plru_q <= w1_plru_d;
      end
      c1_fire_q <= c1_fire_d;
      if (c1_fire_d) begin
        c1_set_q      <= clr_s;
        c1_woh_q      <= c1_woh_d;
        c1_smask_q    <= c1_smask_d;
        c1_kill_way_q <= c1_kill_way_d;
        c1_kill_car_q <= c1_kill_car_d;
      end
    end
  end

  // ---- Stage W1 / C1: array updates (W1 wins over C1 on exact same set & way; C1 touches ONLY valid + carried!) ----
  always_ff @(posedge clk) begin
    if (!rst_n) begin
      valid_q <= '0;
      plru_q  <= '0;
    end else begin
      if (c1_fire_q && c1_kill_way_q) begin
        for (int w = 0; w < WAYS; w++) begin
          if (c1_woh_q[w]) valid_q[c1_set_q][w] <= 1'b0;
        end
      end
      if (w1_fire_q) begin
        plru_q[w1_set_q] <= w1_plru_q;
        for (int w = 0; w < WAYS; w++) begin
          if (w1_woh_q[w]) valid_q[w1_set_q][w] <= 1'b1;
        end
      end
    end
  end

  always_ff @(posedge clk) begin
    if (rst_n) begin
      if (c1_fire_q) begin
        for (int w = 0; w < WAYS; w++) begin
          if (c1_woh_q[w]) begin
            for (int k = 0; k < 3; k++) begin
              if (c1_smask_q[k]) pay_q[c1_set_q][w].cs[k].valid <= 1'b0;
            end
            if (c1_smask_q[3]) pay_q[c1_set_q][w].ts.valid <= 1'b0;
            if (c1_kill_car_q) pay_q[c1_set_q][w].carried  <= 1'b0;
          end
        end
      end
      if (w1_fire_q) begin
        for (int w = 0; w < WAYS; w++) begin
          if (w1_woh_q[w]) begin
            tag_q[w1_set_q][w] <= w1_tag_q;
            pay_q[w1_set_q][w] <= w1_pay_q;
            pre_q[w1_set_q][w] <= w1_pre_q;
          end
        end
      end
    end
  end

  // ---- Combinational S0 lookup (parallel 4-way tag compare + ttg_first_set + ttg_onehot_mux) ----
  logic [WAYS-1:0]                 rd_s0_valid, rd_w_match, rd_w_oh;
  logic [WAYS-1:0][TAG_W-1:0]      rd_s0_tag;
  btbx_pay_t [WAYS-1:0]            rd_s0_pay;
  ftb0_pre_t [WAYS-1:0]            rd_s0_pre;
  logic [$bits(btbx_pay_t)-1:0]    rd_way_bits [WAYS];
  logic [$bits(ftb0_pre_t)-1:0]    rd_pre_bits [WAYS];
  logic [$bits(btbx_pay_t)-1:0]    rd_m_bits;
  logic [$bits(ftb0_pre_t)-1:0]    rd_pre_m_bits;

  assign rd_s0_valid = valid_q[rd_s];
  assign rd_s0_tag   = tag_q[rd_s];
  assign rd_s0_pay   = pay_q[rd_s];
  assign rd_s0_pre   = pre_q[rd_s];
  for (genvar w = 0; w < WAYS; w++) begin : g_rd_way
    assign rd_w_match[w]  = rd_s0_valid[w] && (rd_s0_tag[w] == rd_tg);
    assign rd_way_bits[w] = rd_s0_pay[w];
    assign rd_pre_bits[w] = rd_s0_pre[w];
  end
  ttg_first_set #(.N(WAYS)) u_rd_hit_fs (
    .req(rd_w_match), .any(rd_hit), .onehot(rd_w_oh)
  );
  ttg_onehot_mux #(.N(WAYS), .W($bits(btbx_pay_t))) u_rd_way_mux (
    .sel(rd_w_oh), .data(rd_way_bits), .out(rd_m_bits)
  );
  ttg_onehot_mux #(.N(WAYS), .W($bits(ftb0_pre_t))) u_rd_pre_mux (
    .sel(rd_w_oh), .data(rd_pre_bits), .out(rd_pre_m_bits)
  );
  assign rd_pay = btbx_pay_t'(rd_m_bits);
  assign rd_pre = ftb0_pre_t'(rd_pre_m_bits);

endmodule
`default_nettype wire
