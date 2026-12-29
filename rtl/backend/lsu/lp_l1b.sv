// Ref: back-end/Lsu/LsuPipeRequests.cpp  RealLsu::lsu2dcache_ldq (Scheme A VIPT C1 launch + pl12_q / ps12_q)
`default_nettype none

// Second half of L1 (A1 Scheme A):
//   - Launches VIPT DCache reads in Cycle 1 with ZERO DTLB dependency (carries 10-bit ASID-mixed utag +
//     pa_known + utag_byp); bumps epoch unconditionally on launch (!dcblk && !ma).
//   - Latches pl12_q[NLD] and ps12_q[NST] (with pre-assigned collision-free phys DTLB port) for Cycle-2 pure-FF
//     5-port DTLB lookup and L2a STQ CAM.
module lp_l1b
  import ttg_cfg_pkg::*;
  import lp_pkg::*;
(
  input  logic                clk,
  input  logic                rst_n,
  input  logic [15:0]         eff_asid,
  // Cycle 1 load slots
  input  lp_l1in_t            l1 [NLD],
  input  logic [NLD-1:0]      l1_kill,
  input  logic [NLD-1:0]      ld_retry_busy,
  input  logic [NLD-1:0]      l1_spec_w,
  // Cycle 1 STA slots (for ps12_q)
  input  logic [NST-1:0]      s1_v,
  input  logic [NST-1:0]      s1_replay,
  input  logic [SQW-1:0]      s1_stq [NST],
  input  logic [2:0]          s1_phys [NST],
  input  logic [NST-1:0]      s1_ma,
  input  logic [XLEN_BITS-1:0] s1_vaddr [NST],
  input  logic [2:0]          s1_func3 [NST],
  input  logic [ROBW-1:0]     s1_rob_idx [NST],
  input  logic [NST-1:0]      s1_rob_flag,
  input  logic [SQ-1:0]       alive_fl,
  // Outputs to lp_ldq & DCache S1
  output logic [NLD-1:0]      l1_launch_pre,
  output logic [NLD-1:0]      dcl_req_valid,
  output logic [NLD-1:0]      dcl_req_pa_known,
  output logic [PA_BITS-1:0]  dcl_req_addr [NLD],
  output logic [30:0]         dcl_req_id_o [NLD],
  output logic [UTAGW-1:0]    dcl_req_utag [NLD],
  output logic [NLD-1:0]      dcl_req_utag_v,
  output logic [NLD-1:0]      dcl_req_utag_byp,
  // Cycle 1 -> Cycle 2 pipeline registers
  output lp_pl12_t            pl12_q [NLD],
  output lp_ps12_t            ps12_q [NST],
  // Pre-registered 5 physical DTLB port FFs (0-gate port 4, 3-4 gate ports 0..3 with pf_xq)
  output logic [LSU_AGU_COUNT-1:0] c2_lsu_v_q,
  output logic [XLEN_BITS-1:0]     c2_lsu_va_q  [LSU_AGU_COUNT],
  output logic [5:0]               c2_lsu_idx_q [LSU_AGU_COUNT],
  output logic [LSU_AGU_COUNT-1:0] c2_lsu_st_q
);

  localparam int NM  = LSU_AGU_SHARED;
  localparam int NL  = NLD - NM;
  localparam int NPH = LSU_AGU_COUNT;

  logic [NLD-1:0] ok8, dcblk;
  logic [EPW-1:0] ep_p1 [NLD];

  always_comb begin
    for (int k = 0; k < NLD; k++) begin
      ok8[k]              = l1[k].v && !l1_kill[k];
      // A1-v2 Lever 2: allow DTLB-miss replays to launch VIPT DCache in parallel with C2 DTLB re-lookup!
      dcblk[k]            = ld_retry_busy[k];
      l1_launch_pre[k]    = l1[k].v && !dcblk[k] && !l1[k].ma;
      dcl_req_valid[k]    = ok8[k] && !dcblk[k] && !l1[k].ma;
      dcl_req_pa_known[k] = l1[k].pa_v;
      dcl_req_addr[k]     = l1[k].pa_v ? l1[k].paddr_reg : '0;
      ep_p1[k]            = l1[k].epoch + EPW'(1);
      dcl_req_id_o[k]     = 31'({ep_p1[k], LMW'(l1[k].ldq)});
      dcl_req_utag[k]     = lp_utag_hash(l1[k].vaddr[38:14], eff_asid);
      dcl_req_utag_v[k]   = 1'b1;
      dcl_req_utag_byp[k] = l1[k].utag_replayed;
    end
  end

  lp_pl12_t pl12_d [NLD];
  lp_ps12_t ps12_d [NST];
  always_comb begin
    for (int k = 0; k < NLD; k++) begin
      pl12_d[k]           = '0;
      pl12_d[k].v         = ok8[k];
      pl12_d[k].ldq       = l1[k].ldq;
      pl12_d[k].epoch     = dcl_req_valid[k] ? ep_p1[k] : l1[k].epoch;
      pl12_d[k].need_tlb  = l1[k].need_tlb;
      pl12_d[k].phys      = l1[k].phys;
      pl12_d[k].vaddr     = l1[k].vaddr;
      pl12_d[k].pa_v      = l1[k].pa_v;
      pl12_d[k].paddr_reg = l1[k].paddr_reg;
      pl12_d[k].mmio_reg  = l1[k].mmio_reg;
      pl12_d[k].l_ppn_h   = s3a_ppn_h6(l1[k].paddr_reg[PA_BITS-1:12]);
      pl12_d[k].l_va_h6   = s3a_ppn_h6(l1[k].vaddr[PA_BITS-1:12]);
      pl12_d[k].voff_m1   = l1[k].vaddr[11:3] - 9'd1;
      pl12_d[k].ma        = l1[k].ma;
      pl12_d[k].dcblk     = dcblk[k];
      pl12_d[k].func3     = l1[k].func3;
      pl12_d[k].snap_idx  = l1[k].snap_idx;
      pl12_d[k].snap_flag = l1[k].snap_flag;
      pl12_d[k].lrsc      = l1[k].lrsc;
      pl12_d[k].ss_v      = l1[k].ss_v;
      pl12_d[k].ssid      = l1[k].ssid;
      pl12_d[k].replay    = l1[k].replay;
      pl12_d[k].spec_w    = ok8[k] && l1_spec_w[k];
      pl12_d[k].spec_preg = l1[k].dest;
      pl12_d[k].pc8       = l1[k].pc8;
      pl12_d[k].rob_idx   = l1[k].rob_idx;
      pl12_d[k].rob_flag  = l1[k].rob_flag;
      pl12_d[k].mdp       = l1[k].mdp;
      pl12_d[k].rawq_v    = l1[k].rawq_v;
      pl12_d[k].rawq_idx  = l1[k].rawq_idx;
    end
    for (int k = 0; k < NST; k++) begin
      logic s_ok;
      s_ok               = s1_v[k] && alive_fl[s1_stq[k]];
      ps12_d[k]          = '0;
      ps12_d[k].v        = s_ok;
      ps12_d[k].stq      = s1_stq[k];
      ps12_d[k].phys     = s1_phys[k];
      ps12_d[k].replay   = s1_replay[k];
      ps12_d[k].vaddr    = s1_vaddr[k];
      ps12_d[k].ma       = s1_ma[k];
      ps12_d[k].func3    = s1_func3[k];
      ps12_d[k].rob_idx  = s1_rob_idx[k];
      ps12_d[k].rob_flag = s1_rob_flag[k];
    end
  end

  // Pre-build 5 physical DTLB ports at Cycle 1->2 (loads only on q<NLD, STAs only on q>=NL; collision-free!)
  logic [NPH-1:0]       c2_lsu_v_d, c2_lsu_st_d;
  logic [XLEN_BITS-1:0] c2_lsu_va_d  [NPH];
  logic [5:0]           c2_lsu_idx_d [NPH];
  always_comb begin
    logic [NLD-1:0] ld_tlb_en;
    logic [NST-1:0] st_tlb_en;
    for (int k = 0; k < NLD; k++) ld_tlb_en[k] = pl12_d[k].v && pl12_d[k].need_tlb && !pl12_d[k].ma;
    for (int k = 0; k < NST; k++) st_tlb_en[k] = ps12_d[k].v && !ps12_d[k].ma;
    for (int q = 0; q < NPH; q++) begin
      logic [NLD-1:0] l_oh;
      logic [NST-1:0] s_oh;
      logic [XLEN_BITS-1:0] va_p;
      logic [5:0]           ix_p;
      l_oh = '0;
      s_oh = '0;
      va_p = '0;
      ix_p = '0;
      if (q < NLD) begin
        for (int k = 0; k < NLD; k++) begin
          l_oh[k] = ld_tlb_en[k] && (pl12_d[k].phys == 3'(q));
          va_p    = va_p | ({XLEN_BITS{l_oh[k]}} & pl12_d[k].vaddr);
          ix_p    = ix_p | ({6{l_oh[k]}}         & 6'(pl12_d[k].ldq));
        end
      end
      if (q >= NL) begin
        for (int k = 0; k < NST; k++) begin
          s_oh[k] = st_tlb_en[k] && (ps12_d[k].phys == 3'(q));
          va_p    = va_p | ({XLEN_BITS{s_oh[k]}} & ps12_d[k].vaddr);
          ix_p    = ix_p | ({6{s_oh[k]}}         & 6'(ps12_d[k].stq));
        end
      end
      c2_lsu_v_d[q]   = (|l_oh) || (|s_oh);
      c2_lsu_st_d[q]  = (|s_oh);
      c2_lsu_va_d[q]  = va_p;
      c2_lsu_idx_d[q] = ix_p;
    end
  end

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      for (int k = 0; k < NLD; k++) pl12_q[k] <= '0;
      for (int k = 0; k < NST; k++) ps12_q[k] <= '0;
      c2_lsu_v_q  <= '0;
      c2_lsu_st_q <= '0;
      for (int q = 0; q < NPH; q++) begin
        c2_lsu_va_q[q]  <= '0;
        c2_lsu_idx_q[q] <= '0;
      end
    end else begin
      for (int k = 0; k < NLD; k++) pl12_q[k] <= pl12_d[k];
      for (int k = 0; k < NST; k++) ps12_q[k] <= ps12_d[k];
      c2_lsu_v_q  <= c2_lsu_v_d;
      c2_lsu_st_q <= c2_lsu_st_d;
      for (int q = 0; q < NPH; q++) begin
        c2_lsu_va_q[q]  <= c2_lsu_va_d[q];
        c2_lsu_idx_q[q] <= c2_lsu_idx_d[q];
      end
    end
  end

endmodule

`default_nettype wire
