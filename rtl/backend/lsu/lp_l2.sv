// Ref: back-end/Lsu/RealLsuPipe.cpp  RealLsu (comb_dcache2lsu_ldq_p: L2a STQ CAM + L2b registered STLF confirm)
`default_nettype none

// L2 of the staged LSU, split into L2a and L2b:
//   - L2a runs 64-entry STQ CAM on purely registered pl12_q and sq in parallel with the DCache response.
//     Non-STLF loads (~93%) complete in 0 extra cycles (L2_DCW -> same-cycle DCache hit);
//     STLF hits (~7%) latch into pl2b_q for next cycle's confirm (leaving LDQ state LS_PIPE).
//   - L2b runs stlf_confirm + extract_data on registered pl2b_q (zero CAM on stlf_confirm / lp_wk / fwd_data).
module lp_l2
  import ttg_cfg_pkg::*;
  import lp_pkg::*;
  import memcpu_pkg::REPLAY_CONFLICT, memcpu_pkg::replay_wait;
(
  input  logic                clk,
  input  logic                rst_n,
  input  lp_pl12_t            pl12 [NLD],
  input  logic [LQ-1:0]       pipe_st,
  input  logic [EPW-1:0]      ldq_ep [LQ],
  input  lp_stq_t             sq [SQ],
  input  logic [SQW-1:0]      head_q,
  input  logic [SQ-1:0]       head_ge_q,
  input  logic                head_flag_q,
  input  logic [SQ-1:0]       alive_w,
  input  logic [NLD-1:0]      can_spec,        // !lrsc && sidecar RawQueue slot available (from lp_rawq)
  // Pure-FF post-commit 4x64B Micro-WCB state (Opt-4B: L2a lookup & L2b forwarding)
  input  logic [NWCB-1:0]       wcb_valid,
  input  logic [LINEW-1:0]      wcb_line  [NWCB],
  input  logic [DST_STRB_W-1:0] wcb_bmask [NWCB],
  input  logic [DST_DATA_W-1:0] wcb_data  [NWCB],
  output lp_pl2b_t            pl2b_o [NLD],
  output logic [NLD-1:0]      cam_en,
  output logic [NLD-1:0]      cam_unk,
  output logic [NLD-1:0]      cam_mdp_blk,
  output logic [SQW:0]        cam_lo_tag [NLD],
  output lp_l2dec_t           dec_a [NLD],
  output lp_l2dec_t           dec_b [NLD],
  output logic [NLD-1:0]      wbd_l2b,
  output logic [XLEN_BITS-1:0] fwd_data [NLD]
);

  // Bundle C F6: drop duplicate pl2b_q.voff (4x12=48 FFs) and consume pl12[p].paddr[11:0] (lets DC prune pl12_q.voff).
  typedef struct packed {
    logic            v;
    logic [LQW-1:0]  ldq;
    logic [EPW-1:0]  epoch;
    logic [SQW-1:0]  cand;
    logic            wcb_fwd;
    logic [WCBW-1:0] wcb_slot;
    logic [PA_BITS-1:0]  paddr;
    logic [PA_ADJ_W-1:0] paddr_p1;
    logic [PA_ADJ_W-1:0] paddr_m1;
    logic [2:0]      func3;
  } lp_pl2b_int_t;
  lp_pl2b_int_t pl2b_int_q [NLD], pl2b_d [NLD];

  // S3a: shared 6-bit XOR-folded PPN hashes over all 64 STQ entries (computed once, shared by all NLD lp_cam ports)
  logic [S3A_PPN_HW-1:0] sq_ppn_h [SQ];
  always_comb begin
    for (int j = 0; j < SQ; j++) begin
      sq_ppn_h[j] = s3a_ppn_h6(sq[j].paddr[PA_BITS-1:12]);
    end
  end

  for (genvar p = 0; p < NLD; p++) begin : g_port
    assign pl2b_o[p].v        = pl2b_int_q[p].v;
    assign pl2b_o[p].ldq      = pl2b_int_q[p].ldq;
    assign pl2b_o[p].epoch    = pl2b_int_q[p].epoch;
    assign pl2b_o[p].cand     = pl2b_int_q[p].cand;
    assign pl2b_o[p].wcb_fwd  = pl2b_int_q[p].wcb_fwd;
    assign pl2b_o[p].wcb_slot = pl2b_int_q[p].wcb_slot;
    assign pl2b_o[p].paddr    = pl2b_int_q[p].paddr;
    assign pl2b_o[p].paddr_p1 = pl2b_int_q[p].paddr_p1;
    assign pl2b_o[p].paddr_m1 = pl2b_int_q[p].paddr_m1;
    assign pl2b_o[p].voff     = pl2b_int_q[p].wcb_fwd ? 12'd0 : pl2b_int_q[p].paddr[11:0];
    assign pl2b_o[p].func3    = pl2b_int_q[p].func3;
    // ---- L2b: registered STLF confirm & Micro-WCB forwarding (zero CAM on this path) ----
    logic        s_supp, s_va, s_pa, s_dv, s_hold;
    logic [11:0] s_voff;
    logic [PA_BITS-1:0] s_paddr;
    logic [XLEN_BITS-1:0] s_data, wcb_dw, fwd_raw;
    logic [2:0]  s_f3;
    lp_conf_t    conf;
    logic [OW-1:0] off, fwd_off;

    assign s_supp  = sq[pl2b_o[p].cand].suppress;
    assign s_va    = sq[pl2b_o[p].cand].va_v;
    assign s_voff  = sq[pl2b_o[p].cand].vaddr[11:0];
    assign s_pa    = sq[pl2b_o[p].cand].pa_v;
    assign s_paddr = sq[pl2b_o[p].cand].paddr;
    assign s_f3    = sq[pl2b_o[p].cand].func3;
    assign s_dv    = sq[pl2b_o[p].cand].data_v;
    assign s_hold  = sq[pl2b_o[p].cand].lrsc && !sq[pl2b_o[p].cand].sc_pass;
    assign s_data  = sq[pl2b_o[p].cand].data;

    always_comb begin
      logic [XLEN_BITS-1:0] dw_k [NWCB];
      for (int k = 0; k < NWCB; k++) begin
        dw_k[k] = '0;
        for (int w = 0; w < 8; w++) begin
          if (pl2b_o[p].paddr[5:3] == 3'(w)) dw_k[k] = wcb_data[k][w * XLEN_BITS +: XLEN_BITS];
        end
      end
      wcb_dw = dw_k[pl2b_o[p].wcb_slot];
    end

    assign conf = stlf_confirm_pre_l(pl2b_o[p].voff, pl2b_o[p].paddr, pl2b_o[p].paddr_p1, pl2b_o[p].paddr_m1,
                                     pl2b_o[p].func3, alive_w[pl2b_o[p].cand], s_supp, s_va, s_voff, s_pa,
                                     s_paddr, s_f3, s_dv, s_hold);
    assign off         = pl2b_o[p].paddr[OW-1:0] - s_paddr[OW-1:0];
    assign fwd_raw     = pl2b_o[p].wcb_fwd ? wcb_dw : s_data;
    assign fwd_off     = pl2b_o[p].wcb_fwd ? pl2b_o[p].paddr[OW-1:0] : off;
    assign fwd_data[p] = extract_data(fwd_raw, fwd_off, pl2b_o[p].func3);

    // S3a Stage-2 alias guard: detect whether a CF_REPLAY candidate would re-collide in Stage 1 on replay
    logic        l2b_s1_ovl, l2b_ppn_hold;
    always_comb begin
      logic [7:0]  lb8;
      logic [14:0] sb15;
      logic        s1_eq0, s1_ls1, s1_c0, s1_cm, s1_heq;
      lb8    = byte_mask8(pl2b_o[p].paddr[2:0], pl2b_o[p].func3);
      sb15   = byte_mask15(s_paddr[2:0], s_f3);
      s1_eq0 = (s_paddr[11:3] == pl2b_o[p].paddr[11:3]);
      s1_ls1 = (s_paddr[11:3] == pl2b_o[p].paddr_m1[8:0]) && (pl2b_o[p].paddr[11:3] != 9'd0);
      s1_c0  = |(lb8 & sb15[7:0]);
      s1_cm  = |(lb8[6:0] & sb15[14:8]);
      s1_heq = (s3a_ppn_h6(s_paddr[PA_BITS-1:12]) == s3a_ppn_h6(pl2b_o[p].paddr[PA_BITS-1:12]));
      l2b_s1_ovl   = (s1_eq0 && s1_c0 && s1_heq) || (s1_ls1 && s1_cm);
      l2b_ppn_hold = alive_w[pl2b_o[p].cand] && !s_supp && s_va && s_pa && l2b_s1_ovl;
    end

    always_comb begin
      dec_b[p]     = '0;
      dec_b[p].act = L2_NONE;
      if (pl2b_o[p].v) begin
        if (pl2b_o[p].wcb_fwd) begin
          dec_b[p].act = L2_WBD;
        end else begin
          case (conf)
            CF_REPLAY: begin
              dec_b[p].fb_false = 1'b1;
              if (l2b_ppn_hold) begin
                dec_b[p].act   = L2_PARK;
                dec_b[p].cause = RC_HOLD;
                dec_b[p].blk   = pl2b_o[p].cand;
              end else begin
                dec_b[p].act = L2_RDY;
              end
            end
            CF_NOADDR: begin
              dec_b[p].act   = L2_PARK;
              dec_b[p].cause = RC_ADDR;
              dec_b[p].blk   = pl2b_o[p].cand;
            end
            CF_HOLD: begin
              dec_b[p].act   = L2_PARK;
              dec_b[p].cause = RC_HOLD;
              dec_b[p].blk   = pl2b_o[p].cand;
            end
            CF_DATA: begin
              dec_b[p].act    = L2_PARK;
              dec_b[p].cause  = RC_DATA;
              dec_b[p].blk    = pl2b_o[p].cand;
              dec_b[p].wait_c = RWW'(off);
            end
            default: dec_b[p].act = L2_WBD;
          endcase
        end
      end
    end
    assign wbd_l2b[p] = (dec_b[p].act == L2_WBD) && pipe_st[pl2b_o[p].ldq] &&
                        (pl2b_o[p].epoch == ldq_ep[pl2b_o[p].ldq]);

    // ---- L2a: STQ CAM + 4-entry Micro-WCB lookup (parallel on pure FFs) ----
    logic           en, cv, cu, cmb, cand_v;
    logic [SQW-1:0] ci;
    logic [SQW:0]   clt;

    logic                 cross_line, wcb_cover, wcb_partial;
    logic [NWCB-1:0]      wcb_m_lo, wcb_m_hi, wcb_ov_lo, wcb_cov_lo, wcb_ov_hi;
    logic [WCBW-1:0]      wcb_slot_idx;
    logic [SQW-1:0]       wcb_blk;
    always_comb begin
      logic [5:0]            off6;
      logic [3:0]            w4;
      logic [2:0]            hi_cnt;
      logic [7:0]            wmask8, ld_mask_hi;
      logic [DST_STRB_W-1:0] ld_mask_lo;
      off6 = pl12[p].paddr[5:0];
      w4   = 4'(ld_width13(pl12[p].func3));
      case (pl12[p].func3[1:0])
        2'b00:   wmask8 = 8'h01;
        2'b01:   wmask8 = 8'h03;
        2'b10:   wmask8 = 8'h0F;
        default: wmask8 = 8'hFF;
      endcase
      ld_mask_lo = DST_STRB_W'(wmask8) << off6;
      cross_line = ({1'b0, off6} + {3'b0, w4}) > 7'd64;
      hi_cnt     = off6[2:0] + w4[2:0];
      ld_mask_hi = (8'd1 << hi_cnt) - 8'd1;
      for (int k = 0; k < NWCB; k++) begin
        wcb_m_lo[k]   = wcb_valid[k] && (wcb_line[k] == pl12[p].paddr[PA_BITS-1:6]);
        wcb_m_hi[k]   = wcb_valid[k] && (wcb_line[k] == pl12[p].paddr_p1[PA_ADJ_W-1:3]);
        wcb_ov_lo[k]  = |(wcb_bmask[k] & ld_mask_lo);
        wcb_cov_lo[k] = ((wcb_bmask[k] & ld_mask_lo) == ld_mask_lo);
        wcb_ov_hi[k]  = |(wcb_bmask[k][7:0] & ld_mask_hi);
      end
      wcb_cover   = !cross_line && (|(wcb_m_lo & wcb_cov_lo));
      wcb_partial = cross_line ? (|((wcb_m_lo & wcb_ov_lo) | (wcb_m_hi & wcb_ov_hi)))
                               : ((|(wcb_m_lo & wcb_ov_lo)) && !wcb_cover);
    end
    ttg_onehot_to_idx #(.N(NWCB), .IDXW(WCBW)) u_wcb_ix (.onehot(wcb_m_lo), .idx(wcb_slot_idx));
    assign wcb_blk = cross_line ? SQW'(NWCB) : SQW'(wcb_slot_idx);

    assign en = pl12[p].v && (pl12[p].tlb == PL12_TLB_HIT) && !pl12[p].mmio;
    lp_cam u_cam (
      .voff(pl12[p].paddr[11:0]), .func3(pl12[p].func3),
      .l_ppn_h(s3a_ppn_h6(pl12[p].paddr[PA_BITS-1:12])),
      .paddr_m1_lo(pl12[p].paddr_m1[8:0]),
      .snap_idx(pl12[p].snap_idx), .snap_flag(pl12[p].snap_flag),
      .head(head_q), .head_ge_q(head_ge_q), .head_flag(head_flag_q), .alive_w(alive_w),
      .sq(sq), .sq_ppn_h(sq_ppn_h),
      .spec_ok(can_spec[p]), .ld_ss_v(pl12[p].ss_v), .ld_ssid(pl12[p].ssid),
      .cand_v(cv), .cand(ci), .unk(cu), .mdp_blk(cmb), .lo_tag(clt)
    );
    assign cam_en[p]      = en;
    assign cam_unk[p]     = cu;
    assign cam_mdp_blk[p] = cmb;
    assign cam_lo_tag[p]  = clt;
    assign cand_v         = en && cv;

`ifndef SYNTHESIS
    // Guard lp_cam zero-adder & natural-alignment invariants (S3a drops c1 on naturally-aligned loads)
    assert property (@(posedge clk) disable iff (!rst_n)
      en |-> (pl12[p].voff == pl12[p].paddr[11:0]) &&
             (pl12[p].paddr_p1 == (pl12[p].paddr[PA_BITS-1:3] + PA_ADJ_W'(1))) &&
             (pl12[p].paddr_m1 == (pl12[p].paddr[PA_BITS-1:3] - PA_ADJ_W'(1))) &&
             !is_addr_misaligned(pl12[p].paddr[2:0], pl12[p].func3[1:0]))
      else $error("lp_l2[%0d]: pl12 voff/paddr_p1/paddr_m1/align invariant violated", p);
    assert property (@(posedge clk) disable iff (!rst_n)
      (en && cross_line) |-> (pl12[p].paddr_p1[PA_ADJ_W-1:3] == (pl12[p].paddr[PA_BITS-1:6] + LINEW'(1))))
      else $error("lp_l2[%0d]: cross_line paddr_p1[PA_ADJ_W-1:3] != line+1", p);
`endif

    // W7-B: precompute dec_a_nocam in parallel with u_cam and mask once with !cand_v at the output.
    lp_l2dec_t dec_a_nocam;
    logic      pl2b_live, wcb_fwd_go;
    always_comb begin
      dec_a_nocam     = '0;
      dec_a_nocam.act = L2_NONE;
      pl2b_live       = pipe_st[pl12[p].ldq] && (pl12[p].epoch == ldq_ep[pl12[p].ldq]);
      wcb_fwd_go      = en && !cand_v && !wcb_partial && wcb_cover;
      if (pl12[p].v) begin
        if (pl12[p].tlb == PL12_TLB_PF) begin
          dec_a_nocam.act = wbd_l2b[p] ? L2_WBP : L2_WBD;
        end else if (pl12[p].tlb == PL12_TLB_MISS) begin
          dec_a_nocam.act   = L2_RDY;
          dec_a_nocam.cause = RC_TLB;
        end else if (pl12[p].mmio) begin
          dec_a_nocam.act = L2_MMW;
        end else if (wcb_partial) begin
          dec_a_nocam.act   = L2_PARK;
          dec_a_nocam.cause = RC_SBUF;
          dec_a_nocam.blk   = wcb_blk;
        end else if (wcb_cover) begin
          dec_a_nocam.act = L2_NONE;
        end else if (pl12[p].dcblk) begin
          dec_a_nocam.act    = L2_PARK;
          dec_a_nocam.cause  = RC_DC;
          dec_a_nocam.wait_c = replay_wait(REPLAY_CONFLICT);
        end else if (pl12[p].bloom) begin
          dec_a_nocam.act   = L2_RDY;
          dec_a_nocam.cause = RC_DC;  // distinguish from PL12_TLB_MISS (which sets no_l1_spec)
        end else begin
          dec_a_nocam.act = L2_DCW;
        end
      end
      dec_a[p] = cand_v ? '0 : dec_a_nocam;

      pl2b_d[p] = '0;
      if (cand_v) begin
        // STLF candidate: latch into pl2b_q for next cycle's confirm
        pl2b_d[p].v        = pl2b_live;
        pl2b_d[p].ldq      = pl12[p].ldq;
        pl2b_d[p].epoch    = pl12[p].epoch;
        pl2b_d[p].cand     = ci;
        pl2b_d[p].paddr    = pl12[p].paddr;
        pl2b_d[p].paddr_p1 = pl12[p].paddr_p1;
        pl2b_d[p].paddr_m1 = pl12[p].paddr_m1;
        pl2b_d[p].func3    = pl12[p].func3;
      end else if (wcb_fwd_go) begin
        pl2b_d[p].v        = pl2b_live;
        pl2b_d[p].ldq      = pl12[p].ldq;
        pl2b_d[p].epoch    = pl12[p].epoch;
        pl2b_d[p].wcb_fwd  = 1'b1;
        pl2b_d[p].wcb_slot = wcb_slot_idx;
        pl2b_d[p].paddr    = pl12[p].paddr;
        pl2b_d[p].func3    = pl12[p].func3;
      end
    end
  end

  always_ff @(posedge clk) begin
    for (int p = 0; p < NLD; p++) begin
      if (!rst_n) pl2b_int_q[p] <= '0;
      else        pl2b_int_q[p] <= pl2b_d[p];
    end
  end

`ifndef SYNTHESIS
  always_ff @(posedge clk) begin
    if (rst_n) begin
      for (int j = 0; j < SQ; j++) begin
        if (alive_w[j] && sq[j].va_v && !(sq[j].pa_v && sq[j].mmio && (sq[j].paddr == PA_BITS'(32'h7fff_ffff)))) begin
          assert (sq[j].vaddr[11:0] == sq[j].paddr[11:0])
            else $error("lp_l2: F6 violated on sq[%0d] voff=%h pa_lo=%h", j, sq[j].vaddr[11:0], sq[j].paddr[11:0]);
        end
      end
    end
  end
`endif

endmodule

`default_nettype wire
