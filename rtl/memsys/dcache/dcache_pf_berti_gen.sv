`default_nettype none
// Ref: MemSubSystem/include/BertiHw.h  BertiHw (peek_gen, ack_gen, start_gen)
// Burst generator (8-to-1 priority tournament over learned deltas, DEG=12).
// Exposes 1-cycle registered same-page / cross-page candidate; top-level dcache_pf arbitrates reqq / ext_pf / xq.
module dcache_pf_berti_gen
  import ttg_cfg_pkg::PF_BERTI_DDELTAS;
  import dcache_pkg::*;
(
  input  logic                               clk,
  input  logic                               rst_n,
  // new burst load from trigger (trn_q[0] -> dcache_pf_berti_tab)
  input  logic                               trig_go,
  input  logic [PF_BERTI_DDELTAS-1:0]        trig_mask,
  input  logic signed [6:0]                  trig_d   [PF_BERTI_DDELTAS],
  input  logic [1:0]                         trig_st  [PF_BERTI_DDELTAS],
  input  logic [4:0]                         trig_cov [PF_BERTI_DDELTAS],
  input  logic [31:0]                        trig_vline,
  input  logic [LINE_W-7:0]                  trig_ppn,
  input  logic                               trig_vaneg,
  // registered head candidate + precomputed +/-1 page tags + step ack from dcache_pf arbitration
  output logic                               gen_v,
  output logic                               gen_same_page,
  output logic                               gen_llc,
  output logic [LINE_W-1:0]                  gen_sp_line,
  output logic [1:0]                         gen_vcolor,
  output logic [38:0]                        gen_xp_va,
  output logic [26:0]                        gen_pg_p1,
  output logic [26:0]                        gen_pg_m1,
  output logic                               gen_xp_neg,
  input  logic                               gen_ack
);
  localparam int DDELTAS = PF_BERTI_DDELTAS; // 8
  localparam int DEG     = 12;

  // ---------------- state ----------------
  logic [DDELTAS-1:0] gen_mask_q;
  logic signed [6:0]  gen_d_q   [DDELTAS];
  logic [1:0]         gen_st_q  [DDELTAS];
  logic [4:0]         gen_cov_q [DDELTAS];
  logic [31:0]        gen_vline_q;
  logic [LINE_W-7:0]  gen_ppn_q;
  logic               gen_vaneg_q;
  logic [3:0]         gen_left_q;

  // W4-4: 1-cycle registered output buffer (decouples 8->1 tournament from dcache_pf arb & xq dedup)
  logic               gen_best_v_q;
  logic               gen_best_sp_q;
  logic               gen_best_llc_q;
  logic [LINE_W-1:0]  gen_best_sp_line_q;
  logic [1:0]         gen_best_vcolor_q;
  logic [38:0]        gen_best_xp_va_q;
  logic               gen_best_xp_neg_q;
  logic [26:0]        gen_best_pg_p1_q;
  logic [26:0]        gen_best_pg_m1_q;

  assign gen_v         = gen_best_v_q;
  assign gen_same_page = gen_best_sp_q;
  assign gen_llc       = gen_best_llc_q;
  assign gen_sp_line   = gen_best_sp_line_q;
  assign gen_vcolor    = gen_best_vcolor_q;
  assign gen_xp_va     = gen_best_xp_va_q;
  assign gen_xp_neg    = gen_best_xp_neg_q;
  assign gen_pg_p1     = gen_best_pg_p1_q;
  assign gen_pg_m1     = gen_best_pg_m1_q;

  // ---------------- 8->1 priority tournament (3-level binary tree) ----------------
  typedef struct packed {
    logic       v;
    logic [5:0] key;
    logic [2:0] idx;
    logic [6:0] d;
    logic [1:0] st;
  } gen_cand_t;

  function automatic gen_cand_t max_gen(input gen_cand_t a, input gen_cand_t b);
    // Left (lower index) wins ties, matching `key > best_key` scan order 0..7
    if (a.v && (!b.v || (a.key >= b.key))) return a;
    else                                   return b;
  endfunction

  logic              cand_v, cand_same_page, cand_llc, cand_xp_neg;
  logic [LINE_W-1:0] cand_sp_line;
  logic [1:0]        cand_vcolor;
  logic [38:0]       cand_xp_va;
  logic [26:0]       cand_pg_p1, cand_pg_m1;
  logic [2:0]        best_m;
  logic [6:0]        best_d;
  logic [1:0]        best_st;
  logic [25:0]       vline_hi_p1, vline_hi_m1;
  logic [6:0]        gen_lo_sum;
  logic [31:0]       gen_t;

  // Precompute upper page +/- 1 from registered gen_vline_q in parallel with the tournament tree
  assign vline_hi_p1 = gen_vline_q[31:6] + 26'd1;
  assign vline_hi_m1 = gen_vline_q[31:6] - 26'd1;
  assign cand_pg_p1  = {gen_vaneg_q, vline_hi_p1};
  assign cand_pg_m1  = {gen_vaneg_q, vline_hi_m1};

  always_comb begin
    gen_cand_t t0 [8], t1 [4], t2 [2];
    /* verilator lint_off UNUSEDSIGNAL */
    gen_cand_t t3;
    /* verilator lint_on UNUSEDSIGNAL */
    cand_v = (gen_left_q != 4'd0) && (|gen_mask_q);
    for (int m = 0; m < DDELTAS; m++) begin
      t0[m] = '{v: gen_mask_q[m], key: {(gen_st_q[m] == 2'd1), gen_cov_q[m]},
                idx: 3'(m), d: gen_d_q[m], st: gen_st_q[m]};
    end
    for (int i = 0; i < 4; i++) t1[i] = max_gen(t0[2*i], t0[2*i+1]);
    for (int i = 0; i < 2; i++) t2[i] = max_gen(t1[2*i], t1[2*i+1]);
    t3      = max_gen(t2[0], t2[1]);
    best_m  = t3.v ? t3.idx : 3'd0;
    best_d  = t3.v ? t3.d   : gen_d_q[0];
    best_st = t3.v ? t3.st  : gen_st_q[0];

    // Fast 7-bit low sum: best_d is signed 7-bit [-64..+63], gen_vline_q[5:0] is unsigned [0..63].
    gen_lo_sum     = {1'b0, gen_vline_q[5:0]} + best_d;
    cand_same_page = !gen_lo_sum[6];
    gen_t          = {cand_same_page ? gen_vline_q[31:6] : (best_d[6] ? vline_hi_m1 : vline_hi_p1),
                      gen_lo_sum[5:0]};
    cand_llc       = (best_st == 2'd2);
    cand_sp_line   = {gen_ppn_q, gen_lo_sum[5:0]};
    cand_vcolor    = gen_vline_q[7:6];
    cand_xp_va     = {gen_vaneg_q, gen_t, 6'b0};
    cand_xp_neg    = best_d[6];
  end

  // ---------------- Registers ----------------
  always_ff @(posedge clk) begin
    if (!rst_n) begin
      gen_mask_q   <= '0;
      gen_left_q   <= '0;
      gen_best_v_q <= 1'b0;
    end else if (trig_go) begin
      gen_mask_q   <= trig_mask;
      gen_left_q   <= 4'(DEG);
      gen_vline_q  <= trig_vline;
      gen_ppn_q    <= trig_ppn;
      gen_vaneg_q  <= trig_vaneg;
      gen_best_v_q <= 1'b0;
      for (int m = 0; m < DDELTAS; m++) begin
        gen_d_q[m]   <= trig_d[m];
        gen_st_q[m]  <= trig_st[m];
        gen_cov_q[m] <= trig_cov[m];
      end
    end else if (!gen_best_v_q || gen_ack) begin
      if (cand_v) begin
        gen_best_v_q       <= 1'b1;
        gen_best_sp_q      <= cand_same_page;
        gen_best_llc_q     <= cand_llc;
        gen_best_sp_line_q <= cand_sp_line;
        gen_best_vcolor_q  <= cand_vcolor;
        gen_best_xp_va_q   <= cand_xp_va;
        gen_best_xp_neg_q  <= cand_xp_neg;
        gen_best_pg_p1_q   <= cand_pg_p1;
        gen_best_pg_m1_q   <= cand_pg_m1;
        gen_mask_q[best_m] <= 1'b0;
        gen_left_q         <= gen_left_q - 4'd1;
      end else begin
        gen_best_v_q <= 1'b0;
      end
    end
  end
endmodule

`default_nettype wire
