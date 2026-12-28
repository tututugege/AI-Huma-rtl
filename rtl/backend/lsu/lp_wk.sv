// Ref: back-end/Lsu/RealLsuPipe.cpp  RealLsu (comb_check_p wake-up pass: RC_ADDR / RC_HOLD / RC_DATA)
`default_nettype none

// Wake-up of one parked load on the blocking store `blk`: the events of this cycle (STA arrival / retire / SC verdict /
// STD write) decide whether the load moves to RDY or WBP or changes its park cause.  The STLF confirm uses the
// broadcast view of the STQ entry (sta_info) and the STD data (sdw).  Used per LDQ entry (registered park information).
// W7-B2 / W8-C: factor late `ret_pfx` (`b_ret`) out of `stlf_confirm_pre_s` (using pure-FF `alive_post[blk]` directly),
// replace 64:1 `ev_ret[blk]` mux with 2-gate pure-FF `blk_ret_oh & ret_pfx`, and decouple `b_ret` from all
// non-`o.rdy` outputs (`o.wbp/rc_set/rc/wt_set/wt/res_set/res/sta_rdy`) under SBY-proved `(ev_sta_w & ev_ret) == '0`.
module lp_wk
  import ttg_cfg_pkg::*;
  import lp_pkg::*;
(
  input  logic [2:0]          cause,
  input  logic [SQW-1:0]      blk,
  input  logic [11:0]         l_voff,
  input  logic [PA_BITS-1:0]  l_paddr,
  input  logic [2:0]          l_func3,
  input  logic [SQ-1:0]       ev_sta,
  input  logic [SQ-1:0]       ev_data,
  input  logic [NRET-1:0]     ret_pfx,
  input  logic [SQ-1:0]       ev_sc,
  input  logic [SQW:0]        l_stq_tag,
  input  logic [SQW:0]        head_tag,
  input  logic [SQ-1:0]       stq_va_v,
  input  logic [SQ-1:0]       stq_data_v,
  input  logic [SQ-1:0]       stq_sc_ok,
  input  logic [SQ-1:0]       alive_post,
  input  lp_sta_info_t        sta_info [NSTA_EV],
  input  lp_std_t             sdw [NSD],
  output lp_wk_t              o
);

  logic            b_sta, b_ret, b_sc, b_data, blk_older;
  logic [SQW:0]    older_n;
  logic [SQW-1:0]  blk_rank;
  logic [NRET-1:0] blk_ret_oh;
  /* verilator lint_off UNUSEDSIGNAL */  // v / stq already consumed by the match select
  lp_sta_info_t  sel_sta;
  /* verilator lint_on UNUSEDSIGNAL */
  lp_conf_t      conf;
  logic [OW-1:0] off_a;
  logic [XLEN_BITS-1:0]   inf_data, std_d;
  always_comb begin
    b_sta     = ev_sta[blk];
    b_sc      = ev_sc[blk];
    b_data    = ev_data[blk];
    older_n   = l_stq_tag - head_tag;
    blk_rank  = blk - head_tag[SQW-1:0];
    blk_older = ({1'b0, blk_rank} < older_n);
    // W8-C: pure-FF 4-bit match (blk == head_w + k) at t=0 -> 2-gate AOI on late ret_pfx (kills 64:1 ev_ret[blk] mux)
    for (int k = 0; k < NRET; k++) begin
      blk_ret_oh[k] = (blk_rank == SQW'(k));
    end
    b_ret     = |(blk_ret_oh & ret_pfx);
    // Mux the single matching STA broadcast view first (1 copy of stlf_confirm_pre_s per LDQ entry, zero 29b adders!)
    sel_sta = '0;
    for (int k = 0; k < NSTA_EV; k++) begin
      if (sta_info[k].v && (sta_info[k].stq == blk)) sel_sta = sta_info[k];
    end
    // Pure-FF alive_post[blk] (late b_ret always forces CF_REPLAY -> handled explicitly outside stlf_confirm_pre_s)
    conf     = stlf_confirm_pre_s(l_voff, l_paddr, l_func3, alive_post[blk], sel_sta.suppress, sel_sta.va_v,
                                  sel_sta.voff, sel_sta.pa_v, sel_sta.paddr, sel_sta.paddr_p1, sel_sta.paddr_m1,
                                  sel_sta.func3, sel_sta.data_v, sel_sta.hold_sc);
    off_a    = l_paddr[OW-1:0] - sel_sta.paddr[OW-1:0];
    inf_data = sel_sta.data;
    std_d = '0;
    for (int k = 0; k < NSD; k++) if (sdw[k].v && sdw[k].stq == blk) std_d = sdw[k].data;
  end

  always_comb begin
    o = '0;
    case (cause)
      3'(RC_ADDR): begin
        // W8-C: (ev_sta & ev_ret)==0 invariant (SBY lp_wk_w7b2) guarantees b_ret never coincides with b_sta,
        // so b_ret ONLY drives o.rdy; o.wbp/rc_set/rc/wt_set/wt/res_set/res/sta_rdy are 100% b_ret-free.
        if (b_sta) begin
          case (conf)
            CF_REPLAY: begin
              o.rdy     = 1'b1;
              o.sta_rdy = 1'b1;
            end
            CF_HOLD: begin
              o.rc_set = 1'b1;
              o.rc     = 3'(RC_HOLD);
            end
            CF_DATA: begin
              o.rc_set = 1'b1;
              o.rc     = 3'(RC_DATA);
              o.wt_set = 1'b1;
              o.wt     = RWW'(off_a);
            end
            CF_FWD: begin
              o.wbp     = 1'b1;
              o.wt_set  = 1'b1;
              o.wt      = RWW'(off_a);
              o.res_set = 1'b1;
              o.res     = inf_data;
            end
            default: ;
          endcase
        end else if (b_ret || !blk_older || stq_va_v[blk]) begin
          // Retire wake or level fallback for a load that parked on the exact cycle its store's STA/retire pulse fired
          o.rdy = 1'b1;
        end
      end
      3'(RC_HOLD): if (b_ret || b_sc || !blk_older || stq_sc_ok[blk]) o.rdy = 1'b1;
      3'(RC_DATA): begin
        if (b_data) begin
          o.wbp     = 1'b1;
          o.res_set = 1'b1;
          o.res     = std_d;
        end else if (b_ret || !blk_older || stq_data_v[blk]) begin
          o.rdy = 1'b1;
        end
      end
      default: ;
    endcase
  end

endmodule

`default_nettype wire
