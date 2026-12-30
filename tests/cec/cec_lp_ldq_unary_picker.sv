// Formal CEC miter for Wave 7 W7-B2 rtl/backend/lsu/lp_ldq.sv 3x8 unary thermometer 24->4 picker
// Instantiates the ACTUAL production lp_ldq module (expose -evert-dff frees all 24 ldq_ent state FFs, making
// empty_w a completely unconstrained 24-bit vector!) and proves u_dut.rq_free_oh, u_dut.rq_free_ix, and u_dut.rq_free_v
// match lp_pickn #(.N(24), .K(4)) bit-for-bit across ALL 2^24 states!
`default_nettype none

module cec_lp_ldq_unary_picker
  import ttg_cfg_pkg::*;
  import lp_pkg::*;
(
  input  logic clk,
  input  logic rst_n,
  output logic trigger
);
  (* keep *) logic assume_ok;
  lp_pl12_t            pl12    [NLD];
  lp_l2dec_t           l2a_dec [NLD], l2b_dec [NLD];
  lp_pl2b_t            pl2b    [NLD];
  logic [31:0]         dcl_id  [NLD];
  logic [XLEN_BITS-1:0] dcl_d  [NLD];
  logic [1:0]          dcl_rep [NLD];
  logic [RAWQW-1:0]    rawq_s  [NLD];
  lp_agu_ld_t          agl     [NLD];
  lp_ldmeta_t          ag_meta [NLD];
  lp_l1in_t            l1      [NLD];
  lp_tl_t              tl_l    [NLD];
  lp_sta_c1_t          sta_c1  [NST];
  lp_sta_c2_t          sta_c2  [NST];
  lp_std_t             sdw     [NSD];
  lp_c3_act_t          c3_act  [LQ];

  always_comb begin
    for (int p = 0; p < NLD; p++) begin
      pl12[p] = '0; l2a_dec[p] = '0; pl2b[p] = '0; l2b_dec[p] = '0;
      dcl_id[p] = '0; dcl_d[p] = '0; dcl_rep[p] = '0; rawq_s[p] = '0;
      agl[p] = '0; ag_meta[p] = '0; l1[p] = '0; tl_l[p] = '0;
    end
    for (int m = 0; m < NST; m++) begin sta_c1[m] = '0; sta_c2[m] = '0; end
    for (int s = 0; s < NSD; s++) sdw[s]   = '0;
    for (int e = 0; e < LQ; e++) c3_act[e] = '0;
  end

  logic [LQ-1:0]        empty_w, pipe_st, dcw_st, rpw_st, wb3_st, wbp_st, kill_cur, rdy9, fb_v, fb_h;
  logic [WBP_NCLS-1:0][LQ-1:0] wbp_cls_o;
  logic [LQW-1:0]       ag_rq [NLD], mi_idx;
  lp_ldq_t              q_o   [LQ];
  logic [XLEN_BITS-1:0] res_v [LQ];
  logic                 mi_v;
  logic [PA_BITS-1:0]   mi_addr;
  logic [2:0]           mi_f3;

  lp_ldq u_dut (
    .clk(clk), .rst_n(rst_n), .flush(1'b0), .mispred(1'b0),
    .dec_rob_idx('0), .dec_rob_flag(1'b0),
    .mm_go(1'b0), .mm_idx('0), .mm_data('0),
    .pl12(pl12), .l2a_dec(l2a_dec), .pl2b(pl2b), .l2b_dec(l2b_dec),
    .l2b_fwd_data('0), .l2a_ma_wbp('0),
    .dcl_valid('0), .dcl_req_id(dcl_id), .dcl_data(dcl_d), .dcl_replay(dcl_rep),
    .c3_act(c3_act), .dcl_wbf_valid('0), .dcl_wbf_req_id(dcl_id), .dcl_wbf_data(dcl_d),
    .rs_busy('0), .wb_go('0),
    .cam_en('0), .cam_unk('0), .cam_mdp_blk('0), .l2a_rawq_slot(rawq_s),
    .fb_new_v(fb_v), .fb_new_hit(fb_h),
    .agl(agl), .ag_acc('0), .ag_meta(ag_meta), .ag_rq(ag_rq),
    .l1(l1), .tl_l(tl_l), .l1_launch_pre('0),
    .rb_hi_valid(1'b0), .rb_hi_rob_idx('0), .rb_head_valid(1'b0), .rb_head_rob_idx('0),
    .stq_head_tag('0), .unc_busy(1'b0),
    .head_tag('0), .ev_sta('0), .ev_data('0), .ev_sc('0),
    .stq_va_v('0), .stq_data_v('0), .stq_sc_ok('0), .alive_post('0),
    .sta_c1(sta_c1), .sta_c2(sta_c2), .sdw(sdw), .fill_v(1'b0), .fill_line('0),
    .wcb_valid_q('0), .wcb_drain_hit_mask('0), .rp_pick('0),
    .q_o(q_o), .empty_w(empty_w), .res_v(res_v),
    .pipe_st(pipe_st), .dcw_st(dcw_st), .rpw_st(rpw_st), .wb3_st(wb3_st), .wbp_st(wbp_st),
    .wbp_cls_o(wbp_cls_o),
    .kill_cur(kill_cur), .rdy9(rdy9),
    .mi_v(mi_v), .mi_idx(mi_idx), .mi_addr(mi_addr), .mi_func3(mi_f3)
  );

  // Golden reference: lp_pickn #(.N(24), .K(4)) on the EXACT same empty_w vector
  logic [LQ-1:0]  ref_oh [NLD];
  logic [LQW-1:0] ref_ix [NLD];
  logic [NLD-1:0] ref_v;

  lp_pickn #(.N(LQ), .K(NLD)) u_ref (
    .vec(empty_w), .onehot(ref_oh), .idx(ref_ix), .v(ref_v)
  );

  logic mismatch;
  always_comb begin
    mismatch = (u_dut.rq_free_v != ref_v);
    for (int k = 0; k < NLD; k++) begin
      if ((u_dut.rq_free_oh[k] != ref_oh[k]) || (u_dut.rq_free_ix[k] != ref_ix[k])) mismatch = 1'b1;
    end
  end

  assign assume_ok = 1'b1;
  assign trigger   = mismatch;
endmodule

`default_nettype wire
