// Formal CEC miter for Wave 8 W8-A C1: rtl/memsys/dcache/dcache_pf_berti_tab.sv Stage T2
// Instantiates the ACTUAL production dcache_pf_berti_tab (EVERT_DFF=1 exposes all t1_*_q FFs as
// unconstrained symbolic inputs) and proves u_dut.upd_cnt and u_dut.upd_dl[0..15] are 100% bit-exact
// against the frozen pre-Wave-8 4-level merge_min2 binary tree across ALL possible FF states!
`default_nettype none

module cec_w8a_berti_tab_t2 (
  input  logic               clk,
  input  logic               rst_n,
  input  logic               srch_v,
  input  logic [31:0]        srch_pc,
  input  logic [15:0]        srch_uniq,
  input  logic signed [6:0]  srch_d [16],
  input  logic               trig_v,
  input  logic [31:0]        trig_pc,
  output logic               trigger
);
  (* keep *) logic assume_ok;

  logic              tab_busy, trig_go;
  logic [15:0]       trig_mask;
  logic signed [6:0] trig_d   [16];
  logic [1:0]        trig_st  [16];
  logic [4:0]        trig_cov [16];

  dcache_pf_berti_tab u_dut (
    .clk       (clk),
    .rst_n     (rst_n),
    .srch_v    (srch_v),
    .srch_pc   (srch_pc),
    .srch_uniq (srch_uniq),
    .srch_d    (srch_d),
    .trig_v    (trig_v),
    .trig_pc   (trig_pc),
    .tab_busy  (tab_busy),
    .trig_go   (trig_go),
    .trig_mask (trig_mask),
    .trig_d    (trig_d),
    .trig_st   (trig_st),
    .trig_cov  (trig_cov)
  );

  // ---- Frozen pre-Wave-8 Stage T2 golden specification driven by u_dut's exact t1_*_q FFs ----
  localparam int DDELTAS = 16;
  localparam int ROUND   = 16;
  localparam int HI_COV  = 11;
  localparam int LO_COV  = 6;

  typedef struct packed {
    logic              v;
    logic signed [6:0] d;
    logic [4:0]        cov;
    logic [4:0]        last_cov;
    logic [1:0]        st;
  } ref_dl_t;

  typedef struct packed {
    logic       v;
    logic [4:0] cov;
    logic [3:0] idx;
  } ref_cand_t;

  typedef struct packed {
    ref_cand_t m0;
    ref_cand_t m1;
  } ref_pair_t;

  function automatic logic ref_cand_lt(input ref_cand_t a, input ref_cand_t b);
    return a.v && (!b.v || (a.cov < b.cov) || ((a.cov == b.cov) && (a.idx < b.idx)));
  endfunction

  function automatic ref_pair_t ref_merge_min2(input ref_pair_t a, input ref_pair_t b);
    ref_pair_t r;
    ref_cand_t c0, c1;
    if (ref_cand_lt(a.m0, b.m0)) begin
      r.m0 = a.m0; c0 = a.m1; c1 = b.m0;
    end else begin
      r.m0 = b.m0; c0 = a.m0; c1 = b.m1;
    end
    r.m1 = ref_cand_lt(c0, c1) ? c0 : c1;
    return r;
  endfunction

  logic [DDELTAS-1:0] ref_inv_vec;
  logic [DDELTAS-1:0] ref_inv_oh [2];
  logic [1:0]         ref_inv_v;
  logic [3:0]         ref_inv0_idx, ref_inv1_idx;
  always_comb begin
    for (int m = 0; m < DDELTAS; m++) ref_inv_vec[m] = !u_dut.t1_hit_dl_q[m].v;
  end
  ttg_pick_k #(.N(DDELTAS), .K(2)) u_ref_inv (.req(ref_inv_vec), .pick_oh(ref_inv_oh), .valid(ref_inv_v));
  ttg_onehot_to_idx #(.N(DDELTAS), .IDXW(4)) u_ref_i0 (.onehot(ref_inv_oh[0]), .idx(ref_inv0_idx));
  ttg_onehot_to_idx #(.N(DDELTAS), .IDXW(4)) u_ref_i1 (.onehot(ref_inv_oh[1]), .idx(ref_inv1_idx));

  ref_dl_t    ref_upd_dl [DDELTAS];
  logic [4:0] ref_upd_cnt;

  always_comb begin
    ref_pair_t  l0 [16], l1 [8], l2 [4], l3 [2], l4;
    logic [4:0] s0, s1;
    ref_cand_t  c_new, c_old;
    logic       do_ins0, do_ins1;
    logic [4:0] next_cnt;

    for (int m = 0; m < 16; m++) begin
      l0[m].m0 = '{v: (u_dut.t1_hit_dl_q[m].v && (u_dut.t1_hit_dl_q[m].st == 2'd0)),
                   cov: u_dut.t1_hit_dl_q[m].cov, idx: 4'(m)};
      l0[m].m1 = '{v: 1'b0, cov: 5'd31, idx: 4'd0};
    end
    for (int i = 0; i < 8; i++) l1[i] = ref_merge_min2(l0[2*i], l0[2*i+1]);
    for (int i = 0; i < 4; i++) l2[i] = ref_merge_min2(l1[2*i], l1[2*i+1]);
    for (int i = 0; i < 2; i++) l3[i] = ref_merge_min2(l2[2*i], l2[2*i+1]);
    l4 = ref_merge_min2(l3[0], l3[1]);

    if (ref_inv_v[0]) s0 = {1'b1, ref_inv0_idx};
    else if (l4.m0.v) s0 = {1'b1, l4.m0.idx};
    else              s0 = 5'd0;

    c_new = '{v: 1'b1, cov: 5'd1, idx: s0[3:0]};
    c_old = ref_inv_v[0] ? l4.m0 : l4.m1;
    if (ref_inv_v[1])                   s1 = {1'b1, ref_inv1_idx};
    else if (ref_cand_lt(c_old, c_new)) s1 = {1'b1, c_old.idx};
    else                                s1 = {1'b1, c_new.idx};

    do_ins0 = u_dut.t1_unm0_any_q && s0[4];
    do_ins1 = u_dut.t1_unm1_any_q && s0[4] && s1[4];

    next_cnt    = u_dut.t1_cnt_q + 5'd1;
    ref_upd_cnt = (next_cnt >= 5'(ROUND)) ? 5'd0 : next_cnt;
    for (int m = 0; m < DDELTAS; m++) begin
      ref_dl_t e_ins;
      if (do_ins1 && (s1[3:0] == 4'(m)))
        e_ins = '{v: 1'b1, d: u_dut.t1_unm1_d_q, cov: 5'd1, last_cov: 5'd0, st: 2'd0};
      else if (do_ins0 && (s0[3:0] == 4'(m)))
        e_ins = '{v: 1'b1, d: u_dut.t1_unm0_d_q, cov: 5'd1, last_cov: 5'd0, st: 2'd0};
      else
        e_ins = ref_dl_t'(u_dut.t1_hit_dl_q[m]);

      ref_upd_dl[m] = e_ins;
      if ((next_cnt >= 5'(ROUND)) && e_ins.v) begin
        ref_upd_dl[m].st       = (e_ins.cov >= 5'(HI_COV)) ? 2'd1 :
                                 (e_ins.cov >= 5'(LO_COV)) ? 2'd2 : 2'd0;
        ref_upd_dl[m].last_cov = e_ins.cov;
        ref_upd_dl[m].cov      = 5'd0;
      end
    end
  end

  logic mismatch;
  always_comb begin
    mismatch = (u_dut.upd_cnt != ref_upd_cnt);
    for (int m = 0; m < DDELTAS; m++) begin
      if (u_dut.upd_dl[m] != ref_upd_dl[m]) mismatch = 1'b1;
    end
  end

  assign assume_ok = 1'b1;
  assign trigger   = assume_ok && mismatch;
endmodule

`default_nettype wire
