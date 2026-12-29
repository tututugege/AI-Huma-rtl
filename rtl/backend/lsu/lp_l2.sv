// Ref: back-end/Lsu/LsuPipeWriteback.cpp  RealLsu (A1-v2: ZERO-DTLB L2a STQ CAM + C3 pure-FF L2b STLF confirm)
`default_nettype none

// L2 of the staged LSU (A1-v2):
//   - L2a runs 100% pure-FF 64-entry STQ CAM (`va_h6` + 32b Sv39 synonym guard on pass 1, S3a on known-PA replay)
//     with ZERO DTLB dependency and ZERO WCB lookup (WCB moved cleanly to Cycle 3!).
//   - DTLB outputs (`l2_tlb`, `l2_mmio`, `l2_paddr`, `l2_paddr_p1`, `l2_paddr_m1`) ONLY touch `pl2b_int_q` FF D-pins!
//   - L2b checks pure-FF `tlb_pf/miss/mmio` first, then runs full 24-bit PPN STLF confirm + `extract_data`.
module lp_l2
  import ttg_cfg_pkg::*;
  import lp_pkg::*;
  import memcpu_pkg::REPLAY_CONFLICT, memcpu_pkg::replay_wait;
#(
  parameter bit USE_PRE_SQ_HASH = 1'b0
) (
  input  logic                clk,
  input  logic                rst_n,
  input  lp_pl12_t            pl12 [NLD],
  // A1-v2: Cycle-2 DTLB results — latched STRICTLY at pl2b_int_q FF D-pins (ZERO comb in L2a!)
  input  logic [1:0]          l2_tlb [NLD],
  input  logic [NLD-1:0]      l2_mmio,
  input  logic [PA_BITS-1:0]  l2_paddr [NLD],
  input  logic [PA_ADJ_W-1:0] l2_paddr_p1 [NLD],
  input  logic [PA_ADJ_W-1:0] l2_paddr_m1 [NLD],
  input  logic [LQ-1:0]       pipe_st,
  input  logic [EPW-1:0]      ldq_ep [LQ],
  input  lp_stq_t             sq [SQ],
`ifdef VERILATOR
  input  logic [S3A_PPN_HW-1:0]  sq_ppn_h_in  [SQ] = '{default: '0},
  input  logic [S3A_PPN_HW-1:0]  sq_va_h6_in  [SQ] = '{default: '0},
  input  logic [S3A_PPN_H5W-1:0] sq_ppn_h5_in [SQ] = '{default: '0},
`else
  input  logic [S3A_PPN_HW-1:0]  sq_ppn_h_in  [SQ],
  input  logic [S3A_PPN_HW-1:0]  sq_va_h6_in  [SQ],
  input  logic [S3A_PPN_H5W-1:0] sq_ppn_h5_in [SQ],
`endif
  input  logic [SQW-1:0]      head_q,
  input  logic [SQ-1:0]       head_ge_q,
  input  logic                head_flag_q,
  input  logic [SQ-1:0]       alive_w,
  input  logic [NLD-1:0]      can_spec,        // !lrsc && sidecar RawQueue slot available (from lp_rawq)
  output lp_pl2b_t            pl2b_o [NLD],
  output logic [NLD-1:0]      cam_en,
  output logic [NLD-1:0]      cam_unk,
  output logic [NLD-1:0]      cam_mdp_blk,
  output logic [SQW:0]        cam_lo_tag [NLD],
  output logic [NLD-1:0]      cam_syn_nopa,
  output logic [31:0]         cam_syn_mask [NLD],
  output lp_l2dec_t           dec_a [NLD],
  output lp_l2dec_t           dec_b [NLD],
  output logic [NLD-1:0]      wbd_l2b,
  output logic [XLEN_BITS-1:0] fwd_data [NLD]
);

  typedef struct packed {
    logic            v;
    logic [LQW-1:0]  ldq;
    logic [EPW-1:0]  epoch;
    logic [SQW-1:0]  cand;
    logic            tlb_pf;
    logic            tlb_miss;
    logic            tlb_mmio;
    logic [PA_BITS-1:0]  paddr;
    logic [PA_ADJ_W-1:0] paddr_p1;
    logic [PA_ADJ_W-1:0] paddr_m1;
    logic [2:0]      func3;
  } lp_pl2b_int_t;
  lp_pl2b_int_t pl2b_int_q [NLD], pl2b_d [NLD];

  // Shared 6b PPN, 6b VA, and 5b PPN-synonym hashes over all 64 STQ entries (0-gate pure-FF when USE_PRE_SQ_HASH=1)
  logic [S3A_PPN_HW-1:0]  sq_ppn_h  [SQ];
  logic [S3A_PPN_HW-1:0]  sq_va_h6  [SQ];
  logic [S3A_PPN_H5W-1:0] sq_ppn_h5 [SQ];
  if (USE_PRE_SQ_HASH) begin : g_pre_sq_h
    always_comb begin
      for (int j = 0; j < SQ; j++) begin
        sq_ppn_h[j]  = sq_ppn_h_in[j];
        sq_va_h6[j]  = sq_va_h6_in[j];
        sq_ppn_h5[j] = sq_ppn_h5_in[j];
      end
    end
  end else begin : g_comb_sq_h
    logic unused_sq_h;
    always_comb begin
      unused_sq_h = 1'b0;
      for (int j = 0; j < SQ; j++) begin
        unused_sq_h  = unused_sq_h ^ (^sq_ppn_h_in[j]) ^ (^sq_va_h6_in[j]) ^ (^sq_ppn_h5_in[j]);
        sq_ppn_h[j]  = s3a_ppn_h6(sq[j].paddr[PA_BITS-1:12]);
        sq_va_h6[j]  = s3a_ppn_h6(sq[j].vaddr[PA_BITS-1:12]);
        sq_ppn_h5[j] = s3a_ppn_h5(sq[j].paddr[PA_BITS-1:12]);
      end
    end
  end

  for (genvar p = 0; p < NLD; p++) begin : g_port
    assign pl2b_o[p].v        = pl2b_int_q[p].v;
    assign pl2b_o[p].ldq      = pl2b_int_q[p].ldq;
    assign pl2b_o[p].epoch    = pl2b_int_q[p].epoch;
    assign pl2b_o[p].cand     = pl2b_int_q[p].cand;
    assign pl2b_o[p].wcb_fwd  = 1'b0;
    assign pl2b_o[p].wcb_slot = '0;
    assign pl2b_o[p].paddr    = pl2b_int_q[p].paddr;
    assign pl2b_o[p].paddr_p1 = pl2b_int_q[p].paddr_p1;
    assign pl2b_o[p].paddr_m1 = pl2b_int_q[p].paddr_m1;
    assign pl2b_o[p].voff     = pl2b_int_q[p].paddr[11:0];
    assign pl2b_o[p].func3    = pl2b_int_q[p].func3;

    // ---- L2b: pure-FF DTLB check + registered STLF confirm (zero CAM on this path) ----
    logic        s_supp, s_va, s_pa, s_dv, s_hold;
    logic [11:0] s_voff;
    logic [PA_BITS-1:0] s_paddr;
    logic [XLEN_BITS-1:0] s_data;
    logic [2:0]  s_f3;
    lp_conf_t    conf;
    logic [OW-1:0] off;

    assign s_supp  = sq[pl2b_o[p].cand].suppress;
    assign s_va    = sq[pl2b_o[p].cand].va_v;
    assign s_voff  = sq[pl2b_o[p].cand].vaddr[11:0];
    assign s_pa    = sq[pl2b_o[p].cand].pa_v;
    assign s_paddr = sq[pl2b_o[p].cand].paddr;
    assign s_f3    = sq[pl2b_o[p].cand].func3;
    assign s_dv    = sq[pl2b_o[p].cand].data_v;
    assign s_hold  = sq[pl2b_o[p].cand].lrsc && !sq[pl2b_o[p].cand].sc_pass;
    assign s_data  = sq[pl2b_o[p].cand].data;

    assign conf = stlf_confirm_pre_l(pl2b_o[p].voff, pl2b_o[p].paddr, pl2b_o[p].paddr_p1, pl2b_o[p].paddr_m1,
                                     pl2b_o[p].func3, alive_w[pl2b_o[p].cand], s_supp, s_va, s_voff, s_pa,
                                     s_paddr, s_f3, s_dv, s_hold);
    assign off         = pl2b_o[p].paddr[OW-1:0] - s_paddr[OW-1:0];
    assign fwd_data[p] = extract_data(s_data, off, pl2b_o[p].func3);

    // S3a Stage-2 alias guard: detect whether a CF_REPLAY candidate would re-collide in Stage 1 on replay
    logic l2b_s1_ovl, l2b_ppn_hold;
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
      s1_heq = (sq_ppn_h[pl2b_o[p].cand] == s3a_ppn_h6(pl2b_o[p].paddr[PA_BITS-1:12]));
      l2b_s1_ovl   = (s1_eq0 && s1_c0 && s1_heq) || (s1_ls1 && s1_cm);
      l2b_ppn_hold = alive_w[pl2b_o[p].cand] && !s_supp && s_va && s_pa && l2b_s1_ovl;
    end

    always_comb begin
      dec_b[p]     = '0;
      dec_b[p].act = L2_NONE;
      if (pl2b_int_q[p].v) begin
        if (pl2b_int_q[p].tlb_pf) begin
          dec_b[p].act     = L2_WBP;
          dec_b[p].fb_skip = 1'b1;
        end else if (pl2b_int_q[p].tlb_miss) begin
          dec_b[p].act     = L2_RDY;
          dec_b[p].cause   = RC_TLB;
          dec_b[p].fb_skip = 1'b1;
        end else if (pl2b_int_q[p].tlb_mmio) begin
          dec_b[p].act     = L2_MMW;
          dec_b[p].fb_skip = 1'b1;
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

    // ---- L2a: 100% pure-FF STQ CAM (ZERO DTLB, ZERO WCB!) ----
    logic           en, cv, cu, cmb, cand_v, csyn_np;
    logic [SQW-1:0] ci;
    logic [SQW:0]   clt;
    logic [31:0]    csyn_m;

    assign en = pl12[p].v && !pl12[p].ma;
    lp_cam u_cam (
      .voff(pl12[p].vaddr[11:0]), .func3(pl12[p].func3),
      .ld_pa_v(pl12[p].pa_v),
      .l_ppn_h(USE_PRE_SQ_HASH ? pl12[p].l_ppn_h : s3a_ppn_h6(pl12[p].paddr_reg[PA_BITS-1:12])),
      .l_va_h6(USE_PRE_SQ_HASH ? pl12[p].l_va_h6 : s3a_ppn_h6(pl12[p].vaddr[PA_BITS-1:12])),
      .paddr_m1_lo(USE_PRE_SQ_HASH ? pl12[p].voff_m1 : (pl12[p].vaddr[11:3] - 9'd1)),
      .snap_idx(pl12[p].snap_idx), .snap_flag(pl12[p].snap_flag),
      .head(head_q), .head_ge_q(head_ge_q), .head_flag(head_flag_q), .alive_w(alive_w),
      .sq(sq), .sq_ppn_h(sq_ppn_h), .sq_va_h6(sq_va_h6), .sq_ppn_h5(sq_ppn_h5),
      .spec_ok(can_spec[p]), .ld_ss_v(pl12[p].ss_v), .ld_ssid(pl12[p].ssid),
      .cand_v(cv), .cand(ci), .unk(cu), .mdp_blk(cmb), .lo_tag(clt),
      .syn_nopa(csyn_np), .syn_ppnh5_mask(csyn_m)
    );
    assign cam_en[p]       = en;
    assign cam_unk[p]      = cu;
    assign cam_mdp_blk[p]  = cmb;
    assign cam_lo_tag[p]   = clt;
    assign cam_syn_nopa[p] = csyn_np;
    assign cam_syn_mask[p] = csyn_m;
    assign cand_v          = en && cv;

    // Pure-FF L2a decision (ZERO DTLB, ZERO WCB!)
    lp_l2dec_t dec_a_nocam;
    logic      pl2b_live;
    always_comb begin
      dec_a_nocam     = '0;
      dec_a_nocam.act = L2_NONE;
      pl2b_live       = pipe_st[pl12[p].ldq] && (pl12[p].epoch == ldq_ep[pl12[p].ldq]);
      if (pl12[p].v) begin
        if (pl12[p].ma) begin
          dec_a_nocam.act = wbd_l2b[p] ? L2_WBP : L2_WBD;
        end else if (pl12[p].dcblk) begin
          dec_a_nocam.act    = L2_PARK;
          dec_a_nocam.cause  = RC_DC;
          dec_a_nocam.wait_c = replay_wait(REPLAY_CONFLICT);
        end else begin
          dec_a_nocam.act = L2_DCW;
        end
      end
      dec_a[p] = cand_v ? '0 : dec_a_nocam;

      pl2b_d[p] = '0;
      if (cand_v) begin
        // STLF candidate: latch into pl2b_int_q; DTLB outputs ONLY enter FF D-pins!
        pl2b_d[p].v        = pl2b_live;
        pl2b_d[p].ldq      = pl12[p].ldq;
        pl2b_d[p].epoch    = pl12[p].epoch;
        pl2b_d[p].cand     = ci;
        pl2b_d[p].tlb_pf   = (l2_tlb[p] == PL12_TLB_PF);
        pl2b_d[p].tlb_miss = (l2_tlb[p] == PL12_TLB_MISS);
        pl2b_d[p].tlb_mmio = l2_mmio[p];
        pl2b_d[p].paddr    = l2_paddr[p];
        pl2b_d[p].paddr_p1 = l2_paddr_p1[p];
        pl2b_d[p].paddr_m1 = l2_paddr_m1[p];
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
