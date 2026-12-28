// Direct RTL Formal Proof Harness for ACTUAL production rtl/backend/lsu/lp_wk.sv + lp_stq_ent.sv!
// Proves TWO things simultaneously on REAL production RTL:
//   1. Unbounded k-induction on ACTUAL `lp_stq_ent.sv` proving the W7-B2 structural invariant:
//      `(ev_sta_w & ev_ret) == 0` ALWAYS holds across all reachable states (ev_sta_w finishes >= 2 cycles
//      before ev_ret can assert)!
//   2. Exhaustive bit-exact equivalence of ACTUAL `lp_wk.sv` (with W7-B2 b_ret decoupled from stlf_confirm
//      and o.res_set/o.res) against the pre-W7-B2 unoptimized reference under `(ev_sta & ev_ret) == 0`!
`default_nettype none

module lp_wk_w7b2_formal
  import ttg_cfg_pkg::*;
  import lp_pkg::*;
(
  input  logic                 clk,
  input  logic                 rst_n,
  // Inputs for ACTUAL lp_stq_ent.sv lifecycle induction (slot 0)
  input  logic                 rb_flush_now,
  input  logic                 cm_go_req,
  input  logic                 mm_done,
  input  logic                 wb_go_req,
  input  logic                 sc_go_req,
  input  logic                 rsv_valid,
  input  logic [PA_BITS-1:0]   rsv_addr,
  input  lp_std_t              sdw_in [NSD],
  input  lp_agu_st_t           sta_in [NST],
  input  logic [NST-1:0]       tl_tgt,
  input  logic [NST-1:0]       tl_miss,
  input  lp_tl_t               tl_in [NST],
  input  logic                 al_v,
  input  lp_dis_st_t           al_d,
  input  logic                 ret_req,
  input  logic                 flush_kill,
  input  logic                 srp_take_req,
  input  logic                 srp_fire_req,
  // Inputs for ACTUAL lp_wk.sv exhaustive W7-B2 equivalence proof
  input  logic [2:0]           wk_cause,
  input  logic [SQW-1:0]       wk_blk,
  input  logic [11:0]          wk_l_voff,
  input  logic [PA_BITS-1:0]   wk_l_paddr,
  input  logic [2:0]           wk_l_func3,
  input  logic [SQ-1:0]        wk_ev_sta,
  input  logic [SQ-1:0]        wk_ev_data,
  input  logic [NRET-1:0]      wk_ret_pfx,
  input  logic [SQ-1:0]        wk_ev_sc,
  input  logic [SQW:0]         wk_l_stq_tag,
  input  logic [SQW:0]         wk_head_tag,
  input  logic [SQ-1:0]        wk_stq_va_v,
  input  logic [SQ-1:0]        wk_stq_data_v,
  input  logic [SQ-1:0]        wk_stq_sc_ok,
  input  logic [SQ-1:0]        wk_alive_post,
  input  lp_sta_info_t         wk_sta_info [NSTA_EV],
  input  lp_std_t              wk_sdw [NSD]
);

  // =========================================================================
  // Part 1: Unbounded k-induction of (ev_sta_w & ev_ret == 0) on ACTUAL lp_stq_ent.sv
  // =========================================================================
  logic         alive_q, srp_v_q, ev_sta_q;
  lp_stq_t      sq0;
  lp_sta_info_t vw0;
  logic         trp_v0, d_elig0, sd_acc0;
  logic [NST-1:0] sa_acc0;

  lp_stq_ent #(.IDX(0)) u_stq0 (
    .clk       (clk),
    .rst_n     (rst_n),
    .rb_flush  (rb_flush_now),
    .cm_go     (cm_go_req),
    .mm_done   (mm_done),
    .wb_go     (wb_go_req),
    .sc_go     (sc_go_req),
    .rsv_valid (rsv_valid),
    .rsv_addr  (rsv_addr),
    .sdw       (sdw_in),
    .sta       (sta_in),
    .amo_mask  (1'b0),
    .amo_wr_v  (1'b0),
    .amo_wr_data('0),
    .sd_acc    (sd_acc0),
    .sa_acc    (sa_acc0),
    .tl_tgt    (tl_tgt),
    .tl_miss   (tl_miss),
    .tl        (tl_in),
    .al_v      (al_v),
    .al_d      (al_d),
    .win13     (alive_q && sq0.cmt),
    .dr_mmio   (1'b0),
    .d_elig    (d_elig0),
    .srp_take  (srp_take_req),
    .q_o       (sq0),
    .vw        (vw0),
    .trp_v     (trp_v0)
  );

  logic sa_any0, any_tl_hit0, any_tl_pf0, any_tl_miss0, ev_sta0;
  logic [NST-1:0] tl_hit_vec0, tl_pf_vec0;
  always_comb begin
    for (int k = 0; k < NST; k++) begin
      tl_hit_vec0[k] = tl_in[k].hit;
      tl_pf_vec0[k]  = tl_in[k].pf;
    end
  end
  assign sa_any0      = |sa_acc0;
  assign any_tl_hit0  = |(tl_tgt & tl_hit_vec0);
  assign any_tl_pf0   = |(tl_tgt & tl_pf_vec0);
  assign any_tl_miss0 = |(tl_tgt & tl_miss);
  // Exact lp_core.sv line 476: sta_info.v = s1_v && (!s1_replay || tl_hit || tl_pf)
  assign ev_sta0      = sa_any0 || (srp_fire_req && (any_tl_hit0 || any_tl_pf0));

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      alive_q  <= 1'b0;
      srp_v_q  <= 1'b0;
      ev_sta_q <= 1'b0;
    end else begin
      alive_q  <= al_v ? 1'b1 : (alive_q && !ret_req && !flush_kill);
      srp_v_q  <= (al_v || ret_req || flush_kill) ? 1'b0
                : (srp_take_req ? 1'b1 : (srp_v_q && !srp_fire_req));
      ev_sta_q <= ev_sta0;
    end
  end

  // =========================================================================
  // Part 2: Exhaustive Equivalence of ACTUAL lp_wk.sv vs Pre-W7-B2 Reference
  // =========================================================================
  logic [SQ-1:0] wk_ev_ret;
  always_comb begin
    wk_ev_ret = '0;
    for (int k = 0; k < NRET; k++) begin
      if (wk_ret_pfx[k]) wk_ev_ret[wk_head_tag[SQW-1:0] + SQW'(k)] = 1'b1;
    end
  end

  lp_wk_t dut_o, ref_o;

  lp_wk u_wk_dut (
    .cause      (wk_cause),
    .blk        (wk_blk),
    .l_voff     (wk_l_voff),
    .l_paddr    (wk_l_paddr),
    .l_func3    (wk_l_func3),
    .ev_sta     (wk_ev_sta),
    .ev_data    (wk_ev_data),
    .ret_pfx    (wk_ret_pfx),
    .ev_sc      (wk_ev_sc),
    .l_stq_tag  (wk_l_stq_tag),
    .head_tag   (wk_head_tag),
    .stq_va_v   (wk_stq_va_v),
    .stq_data_v (wk_stq_data_v),
    .stq_sc_ok  (wk_stq_sc_ok),
    .alive_post (wk_alive_post),
    .sta_info   (wk_sta_info),
    .sdw        (wk_sdw),
    .o          (dut_o)
  );

  // Pre-W7-B2 reference (passes alive_post & ~ev_ret into stlf_confirm AND gates res_set/res with !b_ret)
  always_comb begin
    logic          b_sta, b_ret, b_sc, b_data, blk_older;
    logic [SQW:0]  older_n;
    logic [SQW-1:0] blk_rank;
    lp_sta_info_t  sel_sta;
    lp_conf_t      conf_ref;
    logic [OW-1:0] off_a;
    logic [XLEN_BITS-1:0] std_d;

    b_sta     = wk_ev_sta[wk_blk];
    b_ret     = wk_ev_ret[wk_blk];
    b_sc      = wk_ev_sc[wk_blk];
    b_data    = wk_ev_data[wk_blk];
    older_n   = wk_l_stq_tag - wk_head_tag;
    blk_rank  = wk_blk - wk_head_tag[SQW-1:0];
    blk_older = ({1'b0, blk_rank} < older_n);
    sel_sta   = '0;
    for (int k = 0; k < NSTA_EV; k++) begin
      if (wk_sta_info[k].v && (wk_sta_info[k].stq == wk_blk)) sel_sta = wk_sta_info[k];
    end
    conf_ref = stlf_confirm_pre_s(wk_l_voff, wk_l_paddr, wk_l_func3,
                                  wk_alive_post[wk_blk] && !b_ret, sel_sta.suppress, sel_sta.va_v,
                                  sel_sta.voff, sel_sta.pa_v, sel_sta.paddr, sel_sta.paddr_p1, sel_sta.paddr_m1,
                                  sel_sta.func3, sel_sta.data_v, sel_sta.hold_sc);
    off_a = wk_l_paddr[OW-1:0] - sel_sta.paddr[OW-1:0];
    std_d = '0;
    for (int k = 0; k < NSD; k++) if (wk_sdw[k].v && wk_sdw[k].stq == wk_blk) std_d = wk_sdw[k].data;

    ref_o = '0;
    case (wk_cause)
      3'(RC_ADDR): begin
        if (b_ret) begin
          ref_o.rdy = 1'b1;
        end else if (b_sta) begin
          case (conf_ref)
            CF_REPLAY: begin ref_o.rdy = 1'b1; ref_o.sta_rdy = 1'b1; end
            CF_HOLD: begin ref_o.rc_set = 1'b1; ref_o.rc = 3'(RC_HOLD); end
            CF_DATA: begin ref_o.rc_set = 1'b1; ref_o.rc = 3'(RC_DATA); ref_o.wt_set = 1'b1; ref_o.wt = RWW'(off_a); end
            CF_FWD:  begin ref_o.wbp = 1'b1; ref_o.wt_set = 1'b1; ref_o.wt = RWW'(off_a); ref_o.res_set = 1'b1; ref_o.res = sel_sta.data; end
            default: ;
          endcase
        end else if (!blk_older || wk_stq_va_v[wk_blk]) begin
          ref_o.rdy = 1'b1;
        end
      end
      3'(RC_HOLD): if (b_ret || b_sc || !blk_older || wk_stq_sc_ok[wk_blk]) ref_o.rdy = 1'b1;
      3'(RC_DATA): begin
        if (b_data) begin
          ref_o.wbp = 1'b1; ref_o.res_set = 1'b1; ref_o.res = std_d;
        end else if (b_ret || !blk_older || wk_stq_data_v[wk_blk]) begin
          ref_o.rdy = 1'b1;
        end
      end
      default: ;
    endcase
  end

`ifdef FORMAL
  logic f_past_valid = 1'b0;
  always_ff @(posedge clk) f_past_valid <= 1'b1;

  always_comb begin
    if (!f_past_valid) assume (!rst_n);

    // ---- Structural preconditions on STQ slot 0 (enforced by lp_ptr / lp_wb / lp_l1 / ISU) ----
    assume (!al_v || !alive_q);                                // (al_v & alive_w) == 0
    assume (!sa_any0 || (alive_q && !sq0.va_v));               // ISU issues at most 1 STA per STQ entry
    assume (!srp_fire_req || srp_v_q);                         // srp fires only when srp_v_q == 1
    assume (!wb_go_req || (alive_q && sq0.wbp));               // lp_wb only picks wbp == 1
    assume (!sc_go_req || wb_go_req);                          // sc_go implies wb_go_s
    assume (!cm_go_req || (alive_q && sq0.wbd));               // lp_ptr P1 gates cm_go on registered wbd_q!
    assume (!ret_req || (alive_q && sq0.cmt));                 // lp_ptr P14 gates ev_ret on ccount_w (cmt_q)!
    assume (!flush_kill || (alive_q && !sq0.cmt && !cm_go_req));
    assume (!srp_take_req || (alive_q && trp_v0 && !srp_v_q && !ret_req && !flush_kill));
    // DTLB response only when STA/srp active; tl_tgt onehot0; hit/pf/miss mutually exclusive;
    // Scheme A: misaligned STA sets ma_q on C1 (sa_any0) and traps on C2 without ever producing tl_miss!
    assume ($onehot0(tl_tgt));
    assume (!(|tl_tgt) || sa_any0 || srp_fire_req);
    for (int k = 0; k < NST; k++) begin
      assume (!(tl_in[k].hit && tl_in[k].pf));
      assume (!(tl_in[k].hit && tl_in[k].ma));
      assume (!(tl_in[k].pf  && tl_in[k].ma));
      assume (!(tl_in[k].hit && tl_miss[k]));
      assume (!(tl_in[k].pf  && tl_miss[k]));
      assume (!(tl_in[k].ma  && tl_miss[k]));
      assume (!(tl_in[k].ma  && srp_fire_req));
      assume (!(sa_acc0[k] && is_addr_misaligned(sta_in[k].vaddr[2:0], sta_in[k].func3[1:0]) && any_tl_miss0));
    end
    assume (!(sq0.ma && any_tl_miss0));

    // ---- Part 2 assumption: the proved W7-B2 invariant (ev_sta & ev_ret == 0)! ----
    assume ((wk_ev_sta & wk_ev_ret) == '0);
    // Exhaustive bit-exact equivalence of ACTUAL lp_wk.sv!
    a_wk_w7b2_exact: assert (dut_o == ref_o);
  end

  // ---- Part 1: Unbounded k-induction assertions on ACTUAL lp_stq_ent.sv! ----
  always_ff @(posedge clk) begin
    if (rst_n) begin
      // Inductive phase invariants
      a_stq_evsta_no_wbd: assert (!ev_sta_q || (!sq0.wbd && !sq0.cmt));
      a_stq_cmt_has_wbd:  assert (!(alive_q && sq0.cmt) || sq0.wbd);
      a_stq_wbd_no_trp:   assert (!(alive_q && sq0.wbd) || (!sq0.trp && sq0.va_v && (sq0.pa_v || sq0.pf || sq0.ma)));
      a_stq_wbp_no_trp:   assert (!(alive_q && sq0.wbp) || (!sq0.trp && sq0.va_v && (sq0.pa_v || sq0.pf || sq0.ma)));
      a_stq_wbp_no_wbd:   assert (!(alive_q && sq0.wbp) || (!sq0.wbd && !sq0.cmt));
      a_stq_trp_phase:    assert (!(alive_q && sq0.trp) || (sq0.va_v && !sq0.pa_v && !sq0.pf && !sq0.ma && !sq0.wbp && !sq0.wbd && !sq0.cmt && !srp_v_q));
      a_stq_srp_phase:    assert (!srp_v_q || (alive_q && sq0.va_v && !sq0.pa_v && !sq0.pf && !sq0.ma && !sq0.wbp && !sq0.wbd && !sq0.cmt));
      a_stq_pa_has_va:    assert (!(alive_q && sq0.pa_v) || sq0.va_v);
      a_stq_pf_has_va:    assert (!(alive_q && sq0.pf)   || sq0.va_v);
      a_stq_ma_has_va:    assert (!(alive_q && sq0.ma)   || sq0.va_v);
      // MAIN THEOREM W7-B2: ev_sta_w & ev_ret == 0 ALWAYS!
      a_w7b2_mutex:       assert (!(ev_sta_q && ret_req));
      // W8-C C5b SC immutability: once alive_q && wbp, until wb_go/flush_kill, entry stays alive/wbp and payload is immutable!
      if ($past(rst_n && alive_q && sq0.wbp && !wb_go_req && !flush_kill)) begin
        a_w8c_sc_live:    assert (alive_q && sq0.wbp && (sq0.lrsc == $past(sq0.lrsc)));
        a_w8c_sc_immut:   assert ((sq0.pf == $past(sq0.pf)) && (sq0.ma == $past(sq0.ma)) &&
                                  (sq0.dest_preg == $past(sq0.dest_preg)) &&
                                  (sq0.rob_idx == $past(sq0.rob_idx)) && (sq0.rob_flag == $past(sq0.rob_flag)) &&
                                  (sq0.vaddr == $past(sq0.vaddr)) && (sq0.paddr == $past(sq0.paddr)));
      end
    end
  end
`endif

endmodule
`default_nettype wire
