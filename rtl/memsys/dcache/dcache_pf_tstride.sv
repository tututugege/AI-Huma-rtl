`default_nettype none
// Ref: MemSubSystem/include/DataPrefetcher.h  TimelyStrideHw (Timely-Berti unified prefetcher)
// 32-entry UniTab[32] with hazard-free 3-stage pipeline:
//   S1: PC CAM + stride/period EWMA + UniTab metadata commit + 1-bit ts_locked gate
//   S2: zero-divider leading-one exponent + 3-bit mantissa 8-entry reciprocal LUT (tSteps) + stride offsets
//   S3: L1 Near / L2 Far NOOVL high-water-mark check + streaming burst launch (2-entry L1 + 2-entry L2 queues)
module dcache_pf_tstride
  import dcache_pkg::*;
(
  input  logic                 clk,
  input  logic                 rst_n,
  input  logic [19:0]          cyc_q,
  // 1 training event per cycle (shared trnq head)
  input  logic                 trn_v,
  input  logic [31:0]          trn_pc,
  input  logic [31:0]          trn_vline,
  input  logic [LINE_W-1:0]    trn_pline,
  input  logic                 trn_vaneg,
  // 1-cycle registered latency feedback from dcache_pf_berti_hist (pure FF)
  input  logic                 lat_fb_v,
  input  logic [31:0]          lat_fb_pc,
  input  logic [11:0]          lat_fb_lat,
  // L1 Near streaming head candidate + ack
  output logic                 ts_l1_v,
  output logic                 ts_l1_same_page,
  output logic [LINE_W-1:0]    ts_l1_sp_line,
  output logic [1:0]           ts_l1_vcolor,
  output logic [38:0]          ts_l1_xp_va,
  input  logic                 ts_l1_ack,
  // L2 Far streaming head candidate + ack
  output logic                 ts_l2_v,
  output logic                 ts_l2_same_page,
  output logic [LINE_W-1:0]    ts_l2_sp_line,
  output logic [38:0]          ts_l2_xp_va,
  input  logic                 ts_l2_ack
);
  localparam int UNIS   = 32;
  localparam int IDXW   = 5;
  localparam int DEG_L1 = 4;
  localparam int MAX_LA = 32;
  localparam int STRM_N = 2;

  typedef struct packed {
    logic              v;
    logic [IDXW-1:0]   idx;
    logic [UNIS-1:0]   idx_oh;
    logic [31:0]       vline;
    logic [LINE_W-1:0] pline;
    logic              vaneg;
    logic [19:0]       cyc;
  } pipe1a_t;

  typedef struct packed {
    logic              v;
    logic [IDXW-1:0]   idx;
    logic [31:0]       vline;
    logic [LINE_W-1:0] pline;
    logic              vaneg;
    logic signed [7:0] stride;
    logic [10:0]       lat;
    logic [11:0]       per;
  } pipe1_t;

  typedef struct packed {
    logic               v;
    logic [IDXW-1:0]    idx;
    logic [31:0]        vline;
    logic [LINE_W-1:0]  pline;
    logic               vaneg;
    logic signed [7:0]  stride;
    logic signed [12:0] ts_off;
    logic [2:0]         pre;
    logic signed [9:0]  pre_off;
    logic [3:0]         l2_cap_j;
    logic signed [10:0] l2_cold_off;
  } pipe2_t;

  typedef struct packed {
    logic [31:0]       cur;
    logic [31:0]       end_v;
    logic signed [7:0] stride;
    logic [25:0]       trig_vpage;
    logic [LINE_W-7:0] trig_ppn;
    logic              vaneg;
    logic [5:0]        left;
  } stream_e_t;

  // ---------------- UniTab[32] state (pure FF, ~760 B) ----------------
  logic [UNIS-1:0]   u_v_q;
  logic [31:0]       u_pc_q         [UNIS];
  logic [IDXW-1:0]   u_lru_q        [UNIS];
  logic [31:0]       u_last_vline_q [UNIS];
  logic signed [7:0] u_stride_q     [UNIS];
  logic [2:0]        u_conf_q       [UNIS];
  logic [19:0]       u_last_t_q     [UNIS];
  logic [11:0]       u_per_q4_q     [UNIS];
  logic [10:0]       u_lat_ewma_q   [UNIS];
  logic [UNIS-1:0]   u_l1_hwm_v_q;
  logic [31:0]       u_last_l1_q    [UNIS];
  logic [UNIS-1:0]   u_l2_hwm_v_q;
  logic [31:0]       u_last_l2_q    [UNIS];

  logic [10:0]       lat_avg_q;
  pipe1a_t           p1a_q;
  pipe1_t            p1_q;
  pipe2_t            p2_q;

  // ---------------- 2-slot L1 Near & 2-slot L2 Far streaming queues ----------------
  stream_e_t         l1_q [STRM_N];
  logic              l1_head_q;
  logic [1:0]        l1_cnt_q;
  stream_e_t         l2_q [STRM_N];
  logic              l2_head_q;
  logic [1:0]        l2_cnt_q;

  // =========================================================================
  // Stream head combinational outputs (pure FF -> minimal mux)
  // =========================================================================
  always_comb begin
    ts_l1_v         = (l1_cnt_q != 2'd0);
    ts_l1_same_page = (l1_q[l1_head_q].cur[31:6] == l1_q[l1_head_q].trig_vpage);
    ts_l1_sp_line   = {l1_q[l1_head_q].trig_ppn, l1_q[l1_head_q].cur[5:0]};
    ts_l1_vcolor    = l1_q[l1_head_q].trig_vpage[1:0];
    ts_l1_xp_va     = {l1_q[l1_head_q].vaneg, l1_q[l1_head_q].cur, 6'b0};

    ts_l2_v         = (l2_cnt_q != 2'd0);
    ts_l2_same_page = (l2_q[l2_head_q].cur[31:6] == l2_q[l2_head_q].trig_vpage);
    ts_l2_sp_line   = {l2_q[l2_head_q].trig_ppn, l2_q[l2_head_q].cur[5:0]};
    ts_l2_xp_va     = {l2_q[l2_head_q].vaneg, l2_q[l2_head_q].cur, 6'b0};
  end

  // =========================================================================
  // Stage 1a: UniTab[32] PC CAM + alloc/LRU commit -> p1a_q (W5-D 1-cycle cut)
  // On miss (s1a_alloc_new), initializes UniTab[s1a_e] immediately (p1a_q.v=0).
  // On hit, passes registered one-hot idx_oh to Stage 1b with zero back-to-back hazard.
  // =========================================================================
  logic [UNIS-1:0] s1a_hit_vec, s1a_hit_oh, s1a_inv_oh, s1a_lru_vec, s1a_lru_oh;
  logic            s1a_hit_any, s1a_inv_any, s1_lru_any_unused;
  logic [IDXW-1:0] s1a_hit_idx, s1a_inv_idx, s1a_lru_idx, s1a_e, s1a_old_lru, s1a_cur_lru;
  logic            s1a_alloc_new;
  pipe1a_t         next_p1a;

  always_comb begin
    for (int i = 0; i < UNIS; i++) begin
      s1a_hit_vec[i] = u_v_q[i] && (u_pc_q[i] == trn_pc);
      s1a_lru_vec[i] = (u_lru_q[i] == IDXW'(UNIS - 1));
    end
  end
  ttg_first_set #(.N(UNIS)) u_s1_hit (.req(s1a_hit_vec), .onehot(s1a_hit_oh), .any(s1a_hit_any));
  ttg_onehot_to_idx #(.N(UNIS), .IDXW(IDXW)) u_s1_hit_i (.onehot(s1a_hit_oh), .idx(s1a_hit_idx));
  ttg_first_set #(.N(UNIS)) u_s1_inv (.req(~u_v_q), .onehot(s1a_inv_oh), .any(s1a_inv_any));
  ttg_onehot_to_idx #(.N(UNIS), .IDXW(IDXW)) u_s1_inv_i (.onehot(s1a_inv_oh), .idx(s1a_inv_idx));
  ttg_first_set #(.N(UNIS)) u_s1_lru (.req(s1a_lru_vec), .onehot(s1a_lru_oh), .any(s1_lru_any_unused));
  ttg_onehot_to_idx #(.N(UNIS), .IDXW(IDXW)) u_s1_lru_i (.onehot(s1a_lru_oh), .idx(s1a_lru_idx));
  ttg_onehot_mux #(.N(UNIS), .W(IDXW)) u_m_lru (.sel(s1a_hit_oh), .data(u_lru_q), .out(s1a_cur_lru));

  always_comb begin
    logic [IDXW-1:0] vic_idx;
    vic_idx       = s1a_inv_any ? s1a_inv_idx : (|s1a_lru_vec ? s1a_lru_idx : 5'd0);
    s1a_e         = s1a_hit_any ? s1a_hit_idx : vic_idx;
    s1a_old_lru   = s1a_hit_any ? s1a_cur_lru : IDXW'(UNIS - 1);
    s1a_alloc_new = trn_v && !s1a_hit_any;
    next_p1a      = '0;
    if (trn_v && s1a_hit_any) begin
      next_p1a = '{
        v:      1'b1,
        idx:    s1a_hit_idx,
        idx_oh: s1a_hit_oh,
        vline:  trn_vline,
        pline:  trn_pline,
        vaneg:  trn_vaneg,
        cyc:    cyc_q
      };
    end
  end

`ifndef SYNTHESIS
  // S1a allocates only invalid or LRU-31 slots; p1a_q.idx became valid with LRU=0 on the previous cycle.
  assert property (@(posedge clk) disable iff (!rst_n) !(s1a_alloc_new && p1a_q.v && (s1a_e == p1a_q.idx)));
`endif

  // =========================================================================
  // Stage 1b: One-hot payload read (p1a_q.idx_oh) + stride match + Q4 period EWMA
  // =========================================================================
  logic [31:0]       cur_last_vline;
  logic [7:0]        cur_stride_u;
  logic signed [7:0] cur_stride;
  logic [2:0]        cur_conf;
  logic [19:0]       cur_last_t;
  logic [11:0]       cur_per_q4;
  logic [10:0]       cur_lat_ewma;
  logic [7:0]        u_stride_u [UNIS];

  for (genvar i = 0; i < UNIS; i++) begin : g_su
    assign u_stride_u[i] = u_stride_q[i];
  end

  ttg_onehot_mux #(.N(UNIS), .W(32)) u_m_lv (.sel(p1a_q.idx_oh), .data(u_last_vline_q), .out(cur_last_vline));
  ttg_onehot_mux #(.N(UNIS), .W(8))  u_m_st (.sel(p1a_q.idx_oh), .data(u_stride_u),     .out(cur_stride_u));
  ttg_onehot_mux #(.N(UNIS), .W(3))  u_m_cf (.sel(p1a_q.idx_oh), .data(u_conf_q),       .out(cur_conf));
  ttg_onehot_mux #(.N(UNIS), .W(20)) u_m_lt (.sel(p1a_q.idx_oh), .data(u_last_t_q),     .out(cur_last_t));
  ttg_onehot_mux #(.N(UNIS), .W(12)) u_m_pq (.sel(p1a_q.idx_oh), .data(u_per_q4_q),     .out(cur_per_q4));
  ttg_onehot_mux #(.N(UNIS), .W(11)) u_m_le (.sel(p1a_q.idx_oh), .data(u_lat_ewma_q),   .out(cur_lat_ewma));

  assign cur_stride = $signed(cur_stride_u);

  logic              s1b_reset_hwm, s1b_step_hit, s1b_per_we, s1b_mismatch;
  logic signed [7:0] s1b_new_stride;
  logic [2:0]        s1b_new_conf;
  logic [11:0]       s1b_np;
  pipe1_t            next_p1;

  always_comb begin
    logic signed [31:0] d32, s32, s2x, s3x, s4x;
    logic               is_k1, is_k2, is_k3, is_k4, is_strag, d_in_range;
    logic [19:0]        dt;
    logic [7:0]         dt8;
    logic [12:0]        sq4_k1, sq4_k2, sq4_k3, sq4_k4, sq4_raw, np_raw;
    logic [11:0]        sq4, np, new_per;
    logic [10:0]        lat_use;
    logic [11:0]        per_use;

    s1b_reset_hwm  = 1'b0;
    s1b_step_hit   = 1'b0;
    s1b_per_we     = 1'b0;
    s1b_mismatch   = 1'b0;
    s1b_new_stride = 8'sd0;
    s1b_new_conf   = 3'd0;
    s1b_np         = 12'd0;
    new_per        = cur_per_q4;
    per_use        = 12'd64;
    next_p1        = '0;

    d32        = $signed(p1a_q.vline - cur_last_vline);
    s32        = {{24{cur_stride[7]}}, cur_stride};
    s2x        = s32 <<< 1;
    s3x        = s2x + s32;
    s4x        = s32 <<< 2;
    is_k1      = (cur_stride != 8'sd0) && (d32 == s32);
    is_k2      = (cur_stride != 8'sd0) && (cur_conf >= 3'd2) && (d32 == s2x);
    is_k3      = (cur_stride != 8'sd0) && (cur_conf >= 3'd2) && (d32 == s3x);
    is_k4      = (cur_stride != 8'sd0) && (cur_conf >= 3'd2) && (d32 == s4x);
    is_strag   = (cur_stride != 8'sd0) && (cur_conf >= 3'd3) && ((d32 == -s32) || (d32 == -s2x));
    d_in_range = (d32 >= -32'sd64) && (d32 <= 32'sd64);

    // Compute dt and all 4 sq4 candidates in parallel with d32 / is_k1..k4
    dt     = p1a_q.cyc - cur_last_t;
    dt8    = dt[7:0];
    sq4_k1 = {1'b0, dt8, 4'b0};
    sq4_k2 = {2'b0, dt8, 3'b0};
    sq4_k3 = ({1'b0, dt8, 4'b0} + {3'b0, dt8, 2'b0} + {5'b0, dt8}) >> 2;
    sq4_k4 = {3'b0, dt8, 2'b0};
    if (is_k1)      sq4_raw = sq4_k1;
    else if (is_k2) sq4_raw = sq4_k2;
    else if (is_k3) sq4_raw = sq4_k3;
    else            sq4_raw = sq4_k4;
    sq4 = (sq4_raw < 13'd4) ? 12'd4 : (sq4_raw > 13'd4095) ? 12'd4095 : sq4_raw[11:0];

    np_raw = (cur_per_q4 == 12'd0)
        ? {1'b0, sq4}
        : ({1'b0, cur_per_q4} - {4'b0, cur_per_q4[11:3]} + {4'b0, sq4[11:3]});
    np     = (np_raw < 13'd4) ? 12'd4 : (np_raw > 13'd4095) ? 12'd4095 : np_raw[11:0];
    s1b_np = np;

    lat_use = (cur_lat_ewma != 11'd0) ? cur_lat_ewma : lat_avg_q;
    if (lat_use < 11'd8)    lat_use = 11'd8;
    if (lat_use > 11'd1024) lat_use = 11'd1024;

    if (p1a_q.v) begin
      if (is_k1 || is_k2 || is_k3 || is_k4) begin
        s1b_step_hit = 1'b1;
        s1b_per_we   = (dt <= 20'd255);
        s1b_new_conf = (cur_conf < 3'd7) ? (cur_conf + 3'd1) : 3'd7;
        new_per      = s1b_per_we ? np : cur_per_q4;
        per_use      = (new_per != 12'd0) ? new_per : 12'd64;
        if (per_use < 12'd4) per_use = 12'd4;
        if (s1b_new_conf >= 3'd3) begin
          next_p1 = '{
            v:      1'b1,
            idx:    p1a_q.idx,
            vline:  p1a_q.vline,
            pline:  p1a_q.pline,
            vaneg:  p1a_q.vaneg,
            stride: cur_stride,
            lat:    lat_use,
            per:    per_use
          };
        end
      end else if ((d32 != 32'sd0) && !is_strag) begin
        s1b_mismatch = 1'b1;
        s1b_new_conf = (cur_conf > 3'd0) ? (cur_conf - 3'd1) : 3'd0;
        if (s1b_new_conf == 3'd0) begin
          s1b_reset_hwm  = 1'b1;
          s1b_new_stride = d_in_range ? $signed(d32[7:0]) : 8'sd0;
        end else begin
          s1b_new_stride = cur_stride;
        end
      end
    end
  end

  // =========================================================================
  // Stage 2: Zero-Divider Analytical tSteps + Stride Offsets (pure FF p1_q, 0-cycle exact)
  // Decouples p1_q[per] -> p2_q[ts_off]:
  //   1) Parallel leading-one prefix tree s2_e_oh (no ripple seen_hi chain).
  //   2) Per-exponent b=2..11 selects 8b {hi_ovf, q6, lo_any} directly via wire bits m_b = per_ext[b -: 3]
  //      in parallel with s2_e_oh (breaks s2_e_oh -> s2_m -> s2_prod -> s2_sh_cand serialization).
  //   3) Carry-select clamp ts_c0/ts_c1 selects directly from precomputed pure-FF mult_s[2..32]
  //      (eliminates the late 13-bit ts_hi + ts_lo adder at the end of Stage 2).
  // =========================================================================
  logic [9:0]       s2_e_oh;
  logic [11:0]      s2_per_ext;
  logic [6:0][14:0] s2_p;       // packed 7 products for recip_lut = {16,14,13,12,11,10,9}
  logic [6:0][16:2] s2_p_pad;
  logic [7:0]       s2_sh_cand [10]; // {hi_ovf, q6[5:0], lo_any} per exponent b=2..11
  logic [7:0]       s2_sh_sel;

  assign s2_per_ext = {p1_q.per[10:0], 1'b0};

  // Parallel leading-one one-hot exponent (b=2..11, zero ripple chain)
  for (genvar b = 2; b <= 11; b++) begin : g_s2_eoh
    if (b == 11) begin : g_top
      assign s2_e_oh[9] = p1_q.per[11];
    end else begin : g_lo
      assign s2_e_oh[b - 2] = p1_q.per[b] && !(|p1_q.per[11 : b + 1]);
    end
  end

  // Parallel constant shift-adds of pure-FF p1_q.lat (3-operand forms let DC use CSA+CPA)
  always_comb begin
    logic [10:0] lat;
    lat     = p1_q.lat;
    s2_p[0] = {lat, 4'b0};                                              // 16 * lat
    s2_p[1] = {lat, 4'b0} - {3'b0, lat, 1'b0};                          // 14 * lat
    s2_p[2] = {lat, 4'b0} - {3'b0, lat, 1'b0} - {4'b0, lat};            // 13 * lat
    s2_p[3] = {1'b0, lat, 3'b0} + {2'b0, lat, 2'b0};                    // 12 * lat
    s2_p[4] = {1'b0, lat, 3'b0} + {3'b0, lat, 1'b0} + {4'b0, lat};      // 11 * lat
    s2_p[5] = {1'b0, lat, 3'b0} + {3'b0, lat, 1'b0};                    // 10 * lat
    s2_p[6] = {1'b0, lat, 3'b0} + {4'b0, lat};                          //  9 * lat
  end
  for (genvar k = 0; k < 7; k++) begin : g_s2_pad
    assign s2_p_pad[k] = {2'b0, s2_p[k][14:2]};
  end

  // Per-exponent shift-ceil tuple {hi_ovf, q6[5:0], lo_any} selected by wire bits m_b in parallel with s2_e_oh
  for (genvar b = 2; b <= 11; b++) begin : g_s2_sh
    wire [2:0] m_b = s2_per_ext[b -: 3];
    logic [6:0][7:0] tup_k;
    for (genvar k = 0; k < 7; k++) begin : g_k
      wire [5:0] q6_k = s2_p_pad[k][b +: 6];
      wire       hi_k = (b <= 8) ? (|s2_p[k][14 -: ((b <= 8) ? (9 - b) : 1)]) : 1'b0;
      wire       lo_k = |s2_p[k][b - 1 : 0];
      assign tup_k[k] = {hi_k, q6_k, lo_k};
    end
    always_comb begin
      case (m_b)
        3'd0:    s2_sh_cand[b - 2] = tup_k[0];
        3'd1:    s2_sh_cand[b - 2] = tup_k[1];
        3'd2:    s2_sh_cand[b - 2] = tup_k[2];
        3'd3:    s2_sh_cand[b - 2] = tup_k[3];
        3'd4:    s2_sh_cand[b - 2] = tup_k[4];
        3'd5:    s2_sh_cand[b - 2] = tup_k[5];
        default: s2_sh_cand[b - 2] = tup_k[6];
      endcase
    end
  end

  ttg_onehot_mux #(.N(10), .W(8)) u_s2_sh (.sel(s2_e_oh), .data(s2_sh_cand), .out(s2_sh_sel));

  pipe2_t next_p2;
  always_comb begin
    logic               hi_ovf, lo_any;
    logic [5:0]         q6, ts_c0, ts_c1, ts;
    logic [2:0]         pre_v;
    logic [3:0]         l2cap;
    // Precompute all 31 signed multiples mult_s[2..32] from pure-FF p1_q.stride (ready ~0.25ns, zero late adder!)
    logic signed [12:0] s1, s2, s3, s4, s5, s7, s8, s9, s11, s13, s15, s16, s24, s32;
    logic signed [12:0] mult_s [32];
    logic signed [12:0] ts_off_v;
    logic signed [9:0]  pre_off_v;
    logic signed [10:0] l2_off_v;

    s1  = {{5{p1_q.stride[7]}}, p1_q.stride};
    s2  = s1 <<< 1;
    s3  = s2 + s1;
    s4  = s1 <<< 2;
    s5  = s4 + s1;
    s8  = s1 <<< 3;
    s7  = s8 - s1;
    s9  = s8 + s1;
    s11 = s8 + s3;
    s16 = s1 <<< 4;
    s13 = s16 - s3;
    s15 = s16 - s1;
    s24 = s3 <<< 3;
    s32 = s1 <<< 5;

    mult_s[0]  = 13'sd0;
    mult_s[1]  = s1;
    mult_s[2]  = s2;
    mult_s[3]  = s3;
    mult_s[4]  = s4;
    mult_s[5]  = s5;
    mult_s[6]  = s3 <<< 1;
    mult_s[7]  = s7;
    mult_s[8]  = s8;
    mult_s[9]  = s9;
    mult_s[10] = s5 <<< 1;
    mult_s[11] = s11;
    mult_s[12] = s3 <<< 2;
    mult_s[13] = s13;
    mult_s[14] = s7 <<< 1;
    mult_s[15] = s15;
    mult_s[16] = s16;
    mult_s[17] = s16 + s1;
    mult_s[18] = s9 <<< 1;
    mult_s[19] = s16 + s3;
    mult_s[20] = s5 <<< 2;
    mult_s[21] = s16 + s5;
    mult_s[22] = s11 <<< 1;
    mult_s[23] = s24 - s1;
    mult_s[24] = s24;
    mult_s[25] = s24 + s1;
    mult_s[26] = s13 <<< 1;
    mult_s[27] = s24 + s3;
    mult_s[28] = s7 <<< 2;
    mult_s[29] = s32 - s3;
    mult_s[30] = s15 <<< 1;
    mult_s[31] = s32 - s1;

    next_p2 = '0;
    hi_ovf  = s2_sh_sel[7];
    q6      = s2_sh_sel[6:1];
    lo_any  = s2_sh_sel[0];
    // Carry-select ceiling increment + clamp to [2..MAX_LA] (MAX_LA == 32)
    ts_c0   = (q6 > 6'(MAX_LA)) ? 6'(MAX_LA) : (q6 < 6'd2) ? 6'd2 : q6;
    ts_c1   = q6[5] ? 6'(MAX_LA) : (q6 == 6'd0) ? 6'd2 : (q6 + 6'd1);
    ts      = hi_ovf ? 6'(MAX_LA) : (lo_any ? ts_c1 : ts_c0);
    pre_v   = (ts < 6'd5) ? (ts[2:0] - 3'd1) : 3'd4;
    l2cap   = (ts < 6'd8) ? ts[3:0] : 4'd8;

    ts_off_v  = ts[5] ? s32 : mult_s[ts[4:0]];
    pre_off_v = mult_s[{2'b0, pre_v}][9:0];
    l2_off_v  = mult_s[{1'b0, l2cap}][10:0];

    if (p1_q.v && !(s1b_reset_hwm && (p1_q.idx == p1a_q.idx)) && !(s1a_alloc_new && (p1_q.idx == s1a_e))) begin
      next_p2 = '{
        v:           1'b1,
        idx:         p1_q.idx,
        vline:       p1_q.vline,
        pline:       p1_q.pline,
        vaneg:       p1_q.vaneg,
        stride:      p1_q.stride,
        ts_off:      ts_off_v,
        pre:         pre_v,
        pre_off:     pre_off_v,
        l2_cap_j:    l2cap,
        l2_cold_off: l2_off_v
      };
    end
  end

  // =========================================================================
  // Stage 3: High-Water-Mark (NOOVL) Check + L1 Near / L2 Far Launch
  // =========================================================================
  logic      s3_act, l1_launch, l2_launch, s3_upd_l1_hwm, s3_upd_l2_hwm;
  logic [31:0] s3_new_l1_hwm, s3_new_l2_hwm;
  stream_e_t l1_new, l2_new;

  always_comb begin
    logic signed [31:0] s32, win_lim, d_hi, f_hi;
    /* verilator lint_off UNUSEDSIGNAL */
    logic signed [31:0] d_lo, f_lo;
    /* verilator lint_on UNUSEDSIGNAL */
    logic               s_neg, in_win, f_in;
    logic [7:0]         abs_s;
    logic [31:0]        base1, end1, hi2, hi2_cold, lo1, last_l1, last_l2;

    s3_act        = p2_q.v && !(s1b_reset_hwm && (p2_q.idx == p1a_q.idx)) && !(s1a_alloc_new && (p2_q.idx == s1a_e));
    l1_launch     = 1'b0;
    l2_launch     = 1'b0;
    s3_upd_l1_hwm = 1'b0;
    s3_upd_l2_hwm = 1'b0;
    s3_new_l1_hwm = '0;
    s3_new_l2_hwm = '0;
    l1_new        = '0;
    l2_new        = '0;

    s32      = {{24{p2_q.stride[7]}}, p2_q.stride};
    s_neg    = p2_q.stride[7];
    abs_s    = s_neg ? (8'd0 - p2_q.stride) : p2_q.stride;
    win_lim  = $signed({19'd0, abs_s, 5'd0}); // 32 * |s|
    base1    = p2_q.vline + {{19{p2_q.ts_off[12]}}, p2_q.ts_off};
    end1     = base1 + (s32 <<< 1) + s32;     // base1 + 3*s (DEG_L1=4)
    hi2      = end1  + {{19{p2_q.ts_off[12]}}, p2_q.ts_off};
    hi2_cold = end1  + {{21{p2_q.l2_cold_off[10]}}, p2_q.l2_cold_off};
    lo1      = base1 - s32;

    last_l1 = u_last_l1_q[p2_q.idx];
    last_l2 = u_last_l2_q[p2_q.idx];

    d_lo   = s_neg ? $signed(lo1  - last_l1) : $signed(last_l1 - lo1);
    d_hi   = s_neg ? $signed(end1 - last_l1) : $signed(last_l1 - end1);
    in_win = u_l1_hwm_v_q[p2_q.idx] && !d_lo[31] && (d_hi <= win_lim);

    f_lo = s_neg ? $signed(end1 - last_l2) : $signed(last_l2 - end1);
    f_hi = s_neg ? $signed(hi2  - last_l2) : $signed(last_l2 - hi2);
    f_in = u_l2_hwm_v_q[p2_q.idx] && !f_lo[31] && (f_hi <= win_lim);

    if (s3_act) begin
      if (in_win) begin
        if (d_hi[31]) begin
          l1_launch     = 1'b1;
          l1_new        = '{cur: last_l1 + s32, end_v: end1, stride: p2_q.stride,
                            trig_vpage: p2_q.vline[31:6], trig_ppn: p2_q.pline[LINE_W-1:6],
                            vaneg: p2_q.vaneg, left: 6'd8};
          s3_upd_l1_hwm = 1'b1;
          s3_new_l1_hwm = end1;
        end
      end else begin
        l1_launch     = 1'b1;
        l1_new        = '{cur: base1 - {{22{p2_q.pre_off[9]}}, p2_q.pre_off}, end_v: end1,
                          stride: p2_q.stride, trig_vpage: p2_q.vline[31:6],
                          trig_ppn: p2_q.pline[LINE_W-1:6], vaneg: p2_q.vaneg,
                          left: {3'd0, p2_q.pre} + 6'(DEG_L1)};
        s3_upd_l1_hwm = 1'b1;
        s3_new_l1_hwm = end1;
      end

      if (f_in) begin
        if (f_hi[31]) begin
          l2_launch     = 1'b1;
          l2_new        = '{cur: last_l2 + s32, end_v: hi2, stride: p2_q.stride,
                            trig_vpage: p2_q.vline[31:6], trig_ppn: p2_q.pline[LINE_W-1:6],
                            vaneg: p2_q.vaneg, left: 6'd32};
          s3_upd_l2_hwm = 1'b1;
          s3_new_l2_hwm = hi2;
        end
      end else begin
        l2_launch     = 1'b1;
        l2_new        = '{cur: end1 + s32, end_v: hi2_cold, stride: p2_q.stride,
                          trig_vpage: p2_q.vline[31:6], trig_ppn: p2_q.pline[LINE_W-1:6],
                          vaneg: p2_q.vaneg, left: {2'd0, p2_q.l2_cap_j}};
        s3_upd_l2_hwm = 1'b1;
        s3_new_l2_hwm = hi2_cold;
      end
    end
  end

  // =========================================================================
  // Latency Feedback Clamping & Stream Next-State
  // =========================================================================
  logic [10:0] lat_fb_c, lat_avg_d;
  always_comb begin
    logic [11:0] na_raw;
    lat_fb_c = (lat_fb_lat < 12'd4) ? 11'd4 : (lat_fb_lat > 12'd1024) ? 11'd1024 : lat_fb_lat[10:0];
    na_raw   = {1'b0, lat_avg_q} - {4'b0, lat_avg_q[10:3]} + {4'b0, lat_fb_c[10:3]};
    lat_avg_d = (na_raw < 12'd8) ? 11'd8 : na_raw[10:0];
  end

  stream_e_t  l1_d [STRM_N], l2_d [STRM_N];
  logic       l1_head_d, l2_head_d;
  logic [1:0] l1_cnt_d, l2_cnt_d;

  always_comb begin
    logic               h1_hd, h2_hd, p1_end, p2_end;
    logic [1:0]         c1, c2;
    logic [31:0]        n1_cur, n2_cur;
    logic signed [31:0] s1_ext, s2_ext;
    /* verilator lint_off UNUSEDSIGNAL */
    logic signed [31:0] d1_end, d2_end;
    /* verilator lint_on UNUSEDSIGNAL */

    for (int i = 0; i < STRM_N; i++) begin
      l1_d[i] = l1_q[i];
      l2_d[i] = l2_q[i];
    end
    h1_hd  = l1_head_q;
    c1     = l1_cnt_q;
    s1_ext = {{24{l1_q[h1_hd].stride[7]}}, l1_q[h1_hd].stride};
    n1_cur = l1_q[h1_hd].cur + s1_ext;
    d1_end = l1_q[h1_hd].stride[7] ? $signed(n1_cur - l1_q[h1_hd].end_v)
                                   : $signed(l1_q[h1_hd].end_v - n1_cur);
    p1_end = d1_end[31];
    if (ts_l1_ack && (c1 != 2'd0)) begin
      if ((l1_q[h1_hd].left <= 6'd1) || p1_end) begin
        h1_hd = ~h1_hd;
        c1    = c1 - 2'd1;
      end else begin
        l1_d[h1_hd].cur  = n1_cur;
        l1_d[h1_hd].left = l1_q[h1_hd].left - 6'd1;
      end
    end
    if (l1_launch) begin
      if (c1 == 2'(STRM_N)) begin
        h1_hd = ~h1_hd;
        c1    = c1 - 2'd1;
      end
      l1_d[h1_hd ^ c1[0]] = l1_new;
      c1                  = c1 + 2'd1;
    end
    l1_head_d = h1_hd;
    l1_cnt_d  = c1;

    h2_hd  = l2_head_q;
    c2     = l2_cnt_q;
    s2_ext = {{24{l2_q[h2_hd].stride[7]}}, l2_q[h2_hd].stride};
    n2_cur = l2_q[h2_hd].cur + s2_ext;
    d2_end = l2_q[h2_hd].stride[7] ? $signed(n2_cur - l2_q[h2_hd].end_v)
                                   : $signed(l2_q[h2_hd].end_v - n2_cur);
    p2_end = d2_end[31];
    if (ts_l2_ack && (c2 != 2'd0)) begin
      if ((l2_q[h2_hd].left <= 6'd1) || p2_end) begin
        h2_hd = ~h2_hd;
        c2    = c2 - 2'd1;
      end else begin
        l2_d[h2_hd].cur  = n2_cur;
        l2_d[h2_hd].left = l2_q[h2_hd].left - 6'd1;
      end
    end
    if (l2_launch) begin
      if (c2 == 2'(STRM_N)) begin
        h2_hd = ~h2_hd;
        c2    = c2 - 2'd1;
      end
      l2_d[h2_hd ^ c2[0]] = l2_new;
      c2                  = c2 + 2'd1;
    end
    l2_head_d = h2_hd;
    l2_cnt_d  = c2;
  end

  // =========================================================================
  // Registers
  // =========================================================================
  always_ff @(posedge clk) begin
    if (!rst_n) begin
      u_v_q        <= '0;
      u_l1_hwm_v_q <= '0;
      u_l2_hwm_v_q <= '0;
      lat_avg_q    <= 11'd64;
      p1a_q        <= '0;
      p1_q         <= '0;
      p2_q         <= '0;
      l1_head_q    <= 1'b0;
      l1_cnt_q     <= 2'd0;
      l2_head_q    <= 1'b0;
      l2_cnt_q     <= 2'd0;
      for (int i = 0; i < UNIS; i++) begin
        u_lru_q[i] <= IDXW'(i);
      end
    end else begin
      // 1. Latency feedback EWMA (from registered lat_fb)
      if (lat_fb_v) begin
        lat_avg_q <= lat_avg_d;
        for (int i = 0; i < UNIS; i++) begin
          if (u_v_q[i] && (u_pc_q[i] == lat_fb_pc)) begin
            if (u_lat_ewma_q[i] == 11'd0) begin
              u_lat_ewma_q[i] <= lat_fb_c;
            end else begin
              u_lat_ewma_q[i] <= u_lat_ewma_q[i] - {2'b0, u_lat_ewma_q[i][10:2]} + {2'b0, lat_fb_c[10:2]};
            end
          end
        end
      end

      // 2. Stage 3 HWM writeback
      if (s3_upd_l1_hwm) begin
        u_l1_hwm_v_q[p2_q.idx] <= 1'b1;
        u_last_l1_q[p2_q.idx]  <= s3_new_l1_hwm;
      end
      if (s3_upd_l2_hwm) begin
        u_l2_hwm_v_q[p2_q.idx] <= 1'b1;
        u_last_l2_q[p2_q.idx]  <= s3_new_l2_hwm;
      end

      // 3. Stage 1b UniTab commit via registered one-hot p1a_q.idx_oh (overrides S3 HWM on s1b_reset_hwm)
      if (s1b_step_hit) begin
        for (int i = 0; i < UNIS; i++) begin
          if (p1a_q.idx_oh[i]) begin
            u_conf_q[i]       <= s1b_new_conf;
            if (s1b_per_we) u_per_q4_q[i] <= s1b_np;
            u_last_vline_q[i] <= p1a_q.vline;
            u_last_t_q[i]     <= p1a_q.cyc;
          end
        end
      end else if (s1b_mismatch) begin
        for (int i = 0; i < UNIS; i++) begin
          if (p1a_q.idx_oh[i]) begin
            u_conf_q[i]       <= s1b_new_conf;
            u_stride_q[i]     <= s1b_new_stride;
            if (s1b_reset_hwm) begin
              u_per_q4_q[i]   <= 12'd0;
              u_l1_hwm_v_q[i] <= 1'b0;
              u_l2_hwm_v_q[i] <= 1'b0;
            end
            u_last_vline_q[i] <= p1a_q.vline;
            u_last_t_q[i]     <= p1a_q.cyc;
          end
        end
      end

      // 4. Stage 1a LRU & alloc commit (overrides lat_ewma/hwm/S1b on s1a_alloc_new)
      if (trn_v) begin
        for (int i = 0; i < UNIS; i++) begin
          if (u_v_q[i] && (IDXW'(i) != s1a_e) && (u_lru_q[i] < s1a_old_lru)) begin
            u_lru_q[i] <= u_lru_q[i] + IDXW'(1);
          end
        end
        u_lru_q[s1a_e] <= '0;
        if (s1a_alloc_new) begin
          u_v_q[s1a_e]          <= 1'b1;
          u_pc_q[s1a_e]         <= trn_pc;
          u_last_vline_q[s1a_e] <= trn_vline;
          u_stride_q[s1a_e]     <= 8'sd0;
          u_conf_q[s1a_e]       <= 3'd0;
          u_last_t_q[s1a_e]     <= cyc_q;
          u_per_q4_q[s1a_e]     <= 12'd0;
          u_lat_ewma_q[s1a_e]   <= 11'd0;
          u_l1_hwm_v_q[s1a_e]   <= 1'b0;
          u_l2_hwm_v_q[s1a_e]   <= 1'b0;
        end
      end

      // 5. Advance pipeline regs & stream queues
      p1a_q     <= next_p1a;
      p1_q      <= next_p1;
      p2_q      <= next_p2;
      l1_head_q <= l1_head_d;
      l1_cnt_q  <= l1_cnt_d;
      l2_head_q <= l2_head_d;
      l2_cnt_q  <= l2_cnt_d;
      for (int i = 0; i < STRM_N; i++) begin
        l1_q[i] <= l1_d[i];
        l2_q[i] <= l2_d[i];
      end
    end
  end

  logic unused_ts;
  assign unused_ts = &{1'b0, s1_lru_any_unused};
endmodule

`default_nettype wire
