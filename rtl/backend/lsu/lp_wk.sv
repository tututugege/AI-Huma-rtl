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
#(
  parameter bit USE_RET_PFX = 1'b1
) (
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
  logic [NST-1:0]  c1_hit, c2_hit;
  logic            c2_any, c1_replay;
  /* verilator lint_off UNUSEDSIGNAL */  // unused fields of split C1/C2 STA views
  lp_sta_info_t    sel_c1, sel_c2;
  /* verilator lint_on UNUSEDSIGNAL */
  lp_conf_t        c2_conf;
  logic [OW-1:0]   off_a;
  logic [XLEN_BITS-1:0] inf_data, std_d;
  always_comb begin
    b_sta     = ev_sta[blk];
    b_sc      = ev_sc[blk];
    b_data    = ev_data[blk];
    older_n   = l_stq_tag - head_tag;
    blk_rank  = blk - head_tag[SQW-1:0];
    blk_older = ({1'b0, blk_rank} < older_n);
    // W8-C: pure-FF 4-bit match (blk == head_w + k) at t=0 -> 2-gate AOI on late ret_pfx (kills 64:1 ev_ret[blk] mux)
    // Fast Track 3: when USE_RET_PFX=0, drop comb ret_pfx wake (pure-FF head_tag_q wakes via !blk_older next cycle)
    for (int k = 0; k < NRET; k++) begin
      blk_ret_oh[k] = (blk_rank == SQW'(k));
    end
    b_ret     = USE_RET_PFX ? |(blk_ret_oh & ret_pfx) : 1'b0;

    // Split C1 sta_info[0..NST-1] (pa_v=0, never forwards data/wt) from C2 sta_info[NST..2*NST-1] (3:1 one-hot mux)
    sel_c1   = '0;
    sel_c2   = '0;
    inf_data = '0;
    for (int k = 0; k < NST; k++) begin
      c1_hit[k] = sta_info[k].v && (sta_info[k].stq == blk);
      c2_hit[k] = sta_info[NST + k].v && (sta_info[NST + k].stq == blk);
      sel_c1    = sel_c1   | ({$bits(lp_sta_info_t){c1_hit[k]}} & sta_info[k]);
      sel_c2    = sel_c2   | ({$bits(lp_sta_info_t){c2_hit[k]}} & sta_info[NST + k]);
      inf_data  = inf_data | ({XLEN_BITS{c2_hit[k]}}            & sta_info[NST + k].data);
    end
    c2_any = |c2_hit;

    // C1 path (pa_v=0): overlap-only zero-adder 12b check (can only yield CF_REPLAY or CF_NOADDR)
    c1_replay = !alive_post[blk] || sel_c1.suppress ||
                (sel_c1.va_v && !rel12_ovl_pre_s(l_voff, l_func3, sel_c1.voff,
                                                 sel_c1.voff_p1, sel_c1.voff_m1, sel_c1.func3));
    // C2 path: zero-adder 12b/36b confirm with byte-mask rel_tail (pure-FF alive_post[blk])
    c2_conf   = stlf_confirm_pre_s_voff(l_voff, l_paddr, l_func3, alive_post[blk], sel_c2.suppress,
                                        sel_c2.va_v, sel_c2.voff, sel_c2.voff_p1, sel_c2.voff_m1,
                                        sel_c2.pa_v, sel_c2.paddr, sel_c2.paddr_p1, sel_c2.paddr_m1,
                                        sel_c2.func3, sel_c2.data_v, sel_c2.hold_sc);
    off_a     = l_paddr[OW-1:0] - sel_c2.paddr[OW-1:0];

    std_d = '0;
    for (int k = 0; k < NSD; k++) begin
      std_d = std_d | ({XLEN_BITS{sdw[k].v && (sdw[k].stq == blk)}} & sdw[k].data);
    end
  end

  if (!USE_RET_PFX) begin : g_unused_ret_pfx
    logic unused_rp;
    assign unused_rp = (^ret_pfx) ^ (^blk_ret_oh);
  end

  always_comb begin
    o = '0;
    // Unconditionally drive 64-bit o.res and 3-bit o.wt (conf/b_sta/b_data gate only 1-bit o.res_set / o.wt_set!)
    o.res = (cause == 3'(RC_DATA)) ? std_d : inf_data;
    o.wt  = RWW'(off_a);
    case (cause)
      3'(RC_ADDR): begin
        // W8-C: (ev_sta & ev_ret)==0 invariant (SBY lp_wk_w7b2) guarantees b_ret never coincides with b_sta,
        // so b_ret ONLY drives o.rdy; o.wbp/rc_set/rc/wt_set/wt/res_set/res/sta_rdy are 100% b_ret-free.
        if (b_sta) begin
          if (!c2_any) begin
            // C1 VA-arrival can only produce CF_REPLAY (or stay CF_NOADDR)
            if (c1_replay) begin
              o.rdy     = 1'b1;
              o.sta_rdy = 1'b1;
            end
          end else begin
            case (c2_conf)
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
              end
              CF_FWD: begin
                o.wbp     = 1'b1;
                o.wt_set  = 1'b1;
                o.res_set = 1'b1;
              end
              default: ;
            endcase
          end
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
        end else if (b_ret || !blk_older || stq_data_v[blk]) begin
          o.rdy = 1'b1;
        end
      end
      default: ;
    endcase
  end

endmodule

`default_nettype wire
