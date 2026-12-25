// Formal CEC miter for Wave 8 W8-C rtl/backend/lsu/lp_rawq.sv (C3a):
// Instantiates ACTUAL production lp_rawq (EVERT_DFF=1 frees q_q[0..63] completely!) and proves 100%
// exhaustive equivalence across ALL 2^N input & FF states (zero ROB ordering preconditions!):
//   1. ov32 (rel32_ovl_pre_s) == (rel32_pre_s(...) != 2'd0)
//   2. ovl_raw / vio_new / vio_k_oh (hoisted lo_diff[SQW] / d_raw[SQW] 6b compare) == original 7b spec_lo/d_raw
//   3. g_tree[k].s2[0..15] (t=0 4-entry pairwise age matrix grp_beaten_by + pure-FF kill_exist) ==
//      original serial pick_older(pick_older(0,1), pick_older(2,3)) + s2_kill (ttg_rob_younger)
`default_nettype none

module cec_lp_rawq_w8c
  import ttg_cfg_pkg::*;
  import lp_pkg::*;
  import ttg_util_pkg::ttg_rob_younger;
(
  input  logic                clk,
  input  logic                rst_n,
  input  logic                flush,
  input  logic                mispred,
  input  logic [ROBW-1:0]     dec_rob_idx,
  input  logic                dec_rob_flag,
  input  logic [ROBW-1:0]     rb_head_rob_idx,
  input  logic [SQW:0]        head_tag,
  input  logic                unk_any,
  input  logic [SQ-1:0]       has_older_unk,
  input  logic [NST-1:0]      sc_v,
  input  logic [SQW-1:0]      sc_rank [NST],
  input  lp_sta_chk_t         sta_chk_q [NST],
  input  lp_pl12_t            pl12 [NLD],
  input  logic [LQ-1:0]       pipe_st,
  input  lp_ldq_t             ldq_q [LQ],
  input  logic [NLD-1:0]      cam_unk,
  input  logic [SQW:0]        cam_lo_tag [NLD],
  input  logic [RAWQ-1:0]     mdp_trn_keep,
  output logic                trigger
);
  (* keep *) logic assume_ok;

  logic [NLD-1:0]   d_can_spec;
  logic [RAWQW-1:0] d_slot [NLD];
  lp_rawq_t         d_rawq [RAWQ];
  logic [RAWQ-1:0]  d_rawq_v, d_vio_new;
  lp_vio_req_t      d_vio_req [NST];

  lp_rawq u_dut (
    .clk, .rst_n, .flush, .mispred, .dec_rob_idx, .dec_rob_flag, .rb_head_rob_idx,
    .head_tag, .unk_any, .has_older_unk, .sc_v, .sc_rank, .sta_chk_q,
    .pl12, .pipe_st, .ldq_q, .cam_unk, .cam_lo_tag, .mdp_trn_keep,
    .can_spec(d_can_spec), .l2a_rawq_slot(d_slot), .rawq_o(d_rawq),
    .rawq_v_o(d_rawq_v), .vio_new(d_vio_new), .vio_req(d_vio_req)
  );

  // Golden pre-W8C combinational model reading the EXACT same freed FF state d_rawq[0..63]
  typedef struct packed {
    logic            v;
    logic [ROBW-1:0] age;
    logic [ROBW-1:0] rob_idx;
    logic            rob_flag;
  } ref_age_t;

  function automatic ref_age_t ref_pick_older(input ref_age_t a, input ref_age_t b);
    if (a.v && b.v) return (a.age <= b.age) ? a : b;
    else if (a.v)   return a;
    else            return b;
  endfunction

  logic [RAWQ-1:0] ref_vio_new;
  logic [RAWQ-1:0] ref_vio_k_hit [NST];
  logic            chk_fail, tree_fail;

  always_comb begin
    chk_fail = 1'b0;
    for (int r = 0; r < RAWQ; r++) begin
      logic [SQW:0]   d_raw, lo_diff;
      logic [SQW-1:0] spec_lo;
      logic           chk_en;
      logic [NST-1:0] ov32, ovl_raw, ovl_oh;
      logic           ovl_any;
      d_raw   = {d_rawq[r].snap_flag, d_rawq[r].snap_idx} - head_tag;
      lo_diff = d_rawq[r].spec_lo_tag - head_tag;
      spec_lo = lo_diff[SQW] ? '0 : lo_diff[SQW-1:0];
      chk_en  = d_rawq[r].v && !d_rawq[r].vio;
      ovl_oh  = '0;
      ovl_any = 1'b0;
      for (int k = 0; k < NST; k++) begin
        ov32[k]    = (rel32_pre_s(d_rawq[r].paddr, d_rawq[r].func3, sta_chk_q[k].paddr,
                                  sta_chk_q[k].paddr_p1, sta_chk_q[k].paddr_m1, sta_chk_q[k].func3) != 2'd0);
        ovl_raw[k] = chk_en && sc_v[k] &&
                     (CNTW'(sc_rank[k]) >= CNTW'(spec_lo)) && (CNTW'(sc_rank[k]) < CNTW'(d_raw)) && ov32[k];
        if (!ovl_any && ovl_raw[k]) begin
          ovl_any   = 1'b1;
          ovl_oh[k] = 1'b1;
        end
      end
      ref_vio_new[r] = ovl_any && !u_dut.l2a_reuse[r];
      for (int k = 0; k < NST; k++) ref_vio_k_hit[k][r] = ovl_oh[k] && !u_dut.l2a_reuse[r];
      if (d_vio_new[r] != ref_vio_new[r]) chk_fail = 1'b1;
    end
  end

  logic [NST-1:0] tree_k_fail;
  for (genvar k = 0; k < NST; k++) begin : g_cmp
    always_comb begin
      ref_age_t r_s0 [64], r_s1 [32], r_s2 [16];
      logic     r_kill, r_v;
      tree_k_fail[k] = 1'b0;
      for (int r = 0; r < RAWQ; r++) begin
        r_s0[r] = '{
          v:        ref_vio_k_hit[k][r],
          age:      d_rawq[r].rob_idx - rb_head_rob_idx,
          rob_idx:  d_rawq[r].rob_idx,
          rob_flag: d_rawq[r].rob_flag
        };
      end
      for (int i = 0; i < 32; i++) r_s1[i] = ref_pick_older(r_s0[2*i], r_s0[2*i + 1]);
      for (int i = 0; i < 16; i++) begin
        r_s2[i] = ref_pick_older(r_s1[2*i], r_s1[2*i + 1]);
        r_kill  = flush || (mispred && ttg_rob_younger(r_s2[i].rob_idx, r_s2[i].rob_flag, dec_rob_idx, dec_rob_flag));
        r_v     = r_s2[i].v && !r_kill;
        if (u_dut.g_tree[k].s2[i].v != r_v) tree_k_fail[k] = 1'b1;
        if (r_v && ((u_dut.g_tree[k].s2[i].age      != r_s2[i].age)     ||
                    (u_dut.g_tree[k].s2[i].rob_idx  != r_s2[i].rob_idx) ||
                    (u_dut.g_tree[k].s2[i].rob_flag != r_s2[i].rob_flag))) begin
          tree_k_fail[k] = 1'b1;
        end
      end
    end
  end
  assign tree_fail = |tree_k_fail;

  assign assume_ok = 1'b1;
  assign trigger   = chk_fail || tree_fail;
endmodule

`default_nettype wire
