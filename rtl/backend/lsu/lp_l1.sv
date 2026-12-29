// Ref: back-end/Lsu/LsuPipeTranslate.cpp  RealLsu (l1_slot_select Cycle-1 + tlb Cycle-2 pure-FF 5-port DTLB)
`default_nettype none

// A1 Scheme A L1/L2 translation unit:
//   - Cycle 1 (ZERO DTLB): compacts accepted AGU loads and replay registers into NLD slots, assigns collision-free
//     physical DTLB ports [0..LSU_AGU_COUNT-1] to loads and STAs, and checks natural address alignment.
//   - Cycle 2 (100% pure-FF DTLB): drives the 5 physical DTLB ports strictly from registered pl12_q + ps12_q + pf_xq,
//     decodes Cycle-2 load/STA/prefetch translations, and exports dtlb2dc_ok/pa to DCache/WB/MSHR Stage 2.
module lp_l1
  import ttg_cfg_pkg::*;
  import lp_pkg::*;
  import tlb_mmu_pkg::RES_MISS, tlb_mmu_pkg::RES_HIT, tlb_mmu_pkg::RES_FAULT;
#(
  parameter bit USE_PRE_RP_RANK = 1'b0,
  parameter bit USE_PRE_C2_DTLB = 1'b0
) (
  /* verilator lint_off UNUSEDSIGNAL */  // used only by !SYNTHESIS A1-v2 C2 DTLB port collision SVA
  input  logic                clk,
  input  logic                rst_n,
  /* verilator lint_on UNUSEDSIGNAL */
  input  logic [15:0]         eff_asid,         // A1-v2: effective Sv39 ASID (0 in M-mode / bare)
  // Cycle 1: new arrivals
  input  lp_agu_ld_t          ag [NLD],
  input  logic [NLD-1:0]      ag_acc,
  input  logic [NLD-1:0]      ag_kill,
  input  logic [LQW-1:0]      ag_rq [NLD],
  input  logic [EPW-1:0]      ag_epoch [NLD],
  input  logic [NLD-1:0]      ag_ss_v,
  input  logic [SSIDW-1:0]    ag_ssid [NLD],
  input  logic [7:0]          ag_pc8 [NLD],
  input  logic [MDPW-1:0]     ag_mdp [NLD],
  input  lp_agu_st_t          sa [NST],
  input  logic [NST-1:0]      sa_acc,
  // Cycle 1: replay registers
  input  logic [NRP-1:0]      rp_v,
  input  logic [LQW-1:0]      rp_ldq [NRP],
  input  logic [NRP-1:0]      rp_pipe,          // the entry of rp[r] is still PIPE
  input  logic [NRP-1:0]      rp_kill,          // precomputed flush/mispred kill of rp_f[r]
  input  lp_rp_ent_t          rp_f [NRP],       // pre-registered immutable LDQ fields of rp[r]
`ifdef VERILATOR
  input  logic [NRP-1:0]      rp_need_pre = '0,
  input  logic [2:0]          rp_s_rank_pre  [NRP] = '{default: '0},
  input  logic [2:0]          rp_p_rank_pre  [NRP] = '{default: '0},
  input  logic [2:0]          rp_np_rank_pre [NRP] = '{default: '0},
  input  logic [NRP-1:0]      rp_s_rank_oh_pre [NRP] = '{default: '0},
  input  logic [NRP-1:0]      rp_p_rank_oh_pre [NRP] = '{default: '0},
`else
  input  logic [NRP-1:0]      rp_need_pre,
  input  logic [2:0]          rp_s_rank_pre  [NRP],
  input  logic [2:0]          rp_p_rank_pre  [NRP],
  input  logic [2:0]          rp_np_rank_pre [NRP],
  input  logic [NRP-1:0]      rp_s_rank_oh_pre [NRP],
  input  logic [NRP-1:0]      rp_p_rank_oh_pre [NRP],
`endif
  input  logic                srp_v,
  input  logic [SQW-1:0]      srp_stq,
  input  logic                srp_ok,           // the srp store is alive, has an address, no translation and no fault
  input  logic                amo_want_dcl0,    // lp_amo wants idle DCache load slot 0 (blocks replays from slot 0)
  // Cycle 2: purely registered L1->L2 load & STA pipeline registers + live status
  input  lp_pl12_t            pl12 [NLD],
  input  logic [NLD-1:0]      l2_alive,
  input  lp_ps12_t            ps12 [NST],
  input  logic [NST-1:0]      s2_alive,
`ifdef VERILATOR
  input  logic [LSU_AGU_COUNT-1:0] c2_lsu_v_in = '0,
  input  logic [XLEN_BITS-1:0]     c2_lsu_va_in  [LSU_AGU_COUNT] = '{default: '0},
  input  logic [5:0]               c2_lsu_idx_in [LSU_AGU_COUNT] = '{default: '0},
  input  logic [LSU_AGU_COUNT-1:0] c2_lsu_st_in = '0,
`else
  input  logic [LSU_AGU_COUNT-1:0] c2_lsu_v_in,
  input  logic [XLEN_BITS-1:0]     c2_lsu_va_in  [LSU_AGU_COUNT],
  input  logic [5:0]               c2_lsu_idx_in [LSU_AGU_COUNT],
  input  logic [LSU_AGU_COUNT-1:0] c2_lsu_st_in,
`endif
  // Cycle 2: 5-port DTLB interface (strictly driven from registered pl12 / ps12 / pf_xq)
  input  logic [LSU_AGU_COUNT-1:0] mmu_valid,
  input  logic [PA_BITS-1:0]       mmu_paddr [LSU_AGU_COUNT],
  input  logic [PA_ADJ_W-1:0]      mmu_paddr_p1 [LSU_AGU_COUNT],
  input  logic [PA_ADJ_W-1:0]      mmu_paddr_m1 [LSU_AGU_COUNT],
  input  logic [LSU_AGU_COUNT-1:0] mmu_mmio,
  input  logic [LSU_AGU_COUNT-1:0] mmu_pa_ovf,
  input  logic [1:0]               mmu_result [LSU_AGU_COUNT],
  input  logic [5:0]               mmu_entry [LSU_AGU_COUNT],
  output logic [LSU_AGU_COUNT-1:0] mmu_req_valid,
  output logic [XLEN_BITS-1:0]     mmu_req_vaddr [LSU_AGU_COUNT],
  output logic [5:0]               mmu_req_idx [LSU_AGU_COUNT],
  output logic [LSU_AGU_COUNT-1:0] mmu_req_st,
  output logic [LSU_AGU_COUNT-1:0] mmu_req_is_pf,    // Wave 9 T3: forward prefetch-translation tag
  // Cycle 1 outputs: load & STA slots
  output lp_l1in_t            l1 [NLD],
  output logic [NLD-1:0]      l1_kill,          // precomputed flush/mispred kill of slot k
  output logic [NRP-1:0]      rp_cons,          // replay register consumed this cycle
  output logic [NST-1:0]      s1_v,
  output logic [NST-1:0]      s1_replay,
  output logic [SQW-1:0]      s1_stq [NST],
  output logic [2:0]          s1_phys [NST],
  output logic [NST-1:0]      s1_ma,
  output logic                srp_cons,
  // Cycle 2 outputs: decoded DTLB results for pl12, ps12, and DCache S2 sideband
  output lp_tl_t              tl_l [NLD],
  output logic [1:0]          l2_tlb [NLD],     // 0 hit, 1 miss, 2 page fault / misaligned
  output logic [NLD-1:0]      l2_mmio,
  output logic [PA_BITS-1:0]  l2_paddr [NLD],
  output logic [PA_ADJ_W-1:0] l2_paddr_p1 [NLD],
  output logic [PA_ADJ_W-1:0] l2_paddr_m1 [NLD],
  output logic [NLD-1:0]      dtlb2dc_ok,
  output logic [PA_BITS-1:0]  dtlb2dc_pa [NLD],
  output lp_tl_t              tl_s [NST],
  output logic [PA_ADJ_W-1:0] tl_s_p1 [NST],
  output logic [PA_ADJ_W-1:0] tl_s_m1 [NST],
  output logic [NST-1:0]      tl_s_miss,
  output logic                pf_ld_any,        // Cycle-2 load PF/MA (clears LR/SC before lsu2exe, matches tlb_in_ldq)
  output logic                pf_st_any,        // Cycle-2 STA PF/MA (clears LR/SC after lsu2exe, matches tlb_in_stq)
  // EXP-048 M3 + A1 Scheme A: Berti cross-page VA translation on free Cycle-2 load-capable DTLB ports
  input  logic [NLD-1:0]      pf_xq_v,
  input  logic [38:0]         pf_xq_va [NLD],
  input  logic [NLD-1:0]      pf_xq_llc,
  output logic [2:0]          pf_xq_pop,
  output logic [NLD-1:0]      pf_xans_v,
  output logic [LINEW-1:0]    pf_xans_line [NLD],
  output logic [NLD-1:0]      pf_xans_llc,
  output logic [1:0]          pf_xans_vcolor [NLD],
  output logic [UTAGW-1:0]    pf_xans_utag [NLD],
  output logic [NLD-1:0]      pf_xans_utag_v
);

  // ---- shared AGUs / DTLB ports (LSU_AGU_SHARED) ----
  localparam int NM  = LSU_AGU_SHARED;
  localparam int NL  = NLD - NM;
  localparam int NS  = NST - NM;
  localparam int NPH = NLD + NS;
  function automatic int st_phys(input int k);
    return (k < NS) ? NLD + k : NL + NM - 1 - (k - NS);
  endfunction

  // ---- Wave 9 T4 + A1-v2 Cycle 1: Pure-FF pre-registered replay ranks + flat port allocation (ZERO DTLB!) ----
  logic [NRP-1:0] rp_need;
  logic [2:0]     s_rank_r  [NRP];
  logic [2:0]     np_rank_r [NRP];
  logic [2:0]     p_rank_r  [NRP];
  logic [NRP-1:0] s_rank_oh_r [NRP];
  logic [NRP-1:0] p_rank_oh_r [NRP];

  if (USE_PRE_RP_RANK) begin : g_pre_rank
    always_comb begin
      rp_need = rp_need_pre;
      for (int r = 0; r < NRP; r++) begin
        s_rank_r[r]    = rp_s_rank_pre[r];
        np_rank_r[r]   = rp_np_rank_pre[r];
        p_rank_r[r]    = rp_p_rank_pre[r];
        s_rank_oh_r[r] = rp_s_rank_oh_pre[r];
        p_rank_oh_r[r] = rp_p_rank_oh_pre[r];
      end
    end
  end else begin : g_comb_rank
    logic unused_pre_rp;
    always_comb begin
      logic [2:0] sr, npr, pr;
      unused_pre_rp = ^rp_need_pre;
      sr  = 3'd0;
      npr = 3'd0;
      pr  = 3'd0;
      for (int r = 0; r < NRP; r++) begin
        unused_pre_rp  = unused_pre_rp ^ (^rp_s_rank_pre[r]) ^ (^rp_p_rank_pre[r]) ^ (^rp_np_rank_pre[r]) ^
                         (^rp_s_rank_oh_pre[r]) ^ (^rp_p_rank_oh_pre[r]);
        rp_need[r]     = rp_pipe[r] && !rp_f[r].pa_v;
        s_rank_r[r]    = sr;
        np_rank_r[r]   = npr;
        p_rank_r[r]    = pr;
        s_rank_oh_r[r] = (NRP'(1) << sr[1:0]);
        p_rank_oh_r[r] = (rp_v[r] && rp_pipe[r] && rp_need[r]) ? (NRP'(1) << pr[1:0]) : '0;
        if (rp_v[r] && rp_pipe[r]) begin
          sr = sr + 3'd1;
          if (rp_need[r]) pr  = pr  + 3'd1;
          else            npr = npr + 3'd1;
        end
      end
    end
  end

  function automatic logic [3:0] unary_ge4(input logic [3:0] x);
    logic p01, p23, g01, g23;
    p01 = x[0] | x[1];
    p23 = x[2] | x[3];
    g01 = x[0] & x[1];
    g23 = x[2] & x[3];
    return {g01 & g23, (g01 & p23) | (g23 & p01), g01 | g23 | (p01 & p23), p01 | p23};
  endfunction

  logic [NPH-1:0] used_new, picked;
  logic [NLD-1:0] free_l, free_s;
  logic [3:0]     s_ge, p_ge;
  logic [2:0]     nf_cnt;
  logic [1:0]     srank [NLD];
  logic [NLD-1:0] prank_oh [NLD];
  logic [NRP-1:0] rp_s_ok;
  logic [2:0]     port_of [NLD];
  logic [2:0]     s_used_r [NRP];
  logic [NRP-1:0] slot_r_oh [NLD];
  logic [1:0]     slot_prank [NLD];
  logic [NRP-1:0] port_r_oh [NLD];

  always_comb begin
    used_new = '0;
    for (int i = 0; i < NLD; i++) used_new[i] = ag[i].occ;
    for (int k = 0; k < NST; k++) if (sa[k].occ) used_new[st_phys(k)] = 1'b1;
    free_l = ~used_new[NLD-1:0];
    for (int i = 0; i < NLD; i++) free_s[i] = !ag[i].occ && !((i == 0) && amo_want_dcl0);

    s_ge   = unary_ge4(free_s);
    p_ge   = unary_ge4(free_l);
    nf_cnt = 3'(p_ge[0]) + 3'(p_ge[1]) + 3'(p_ge[2]) + 3'(p_ge[3]);
    srank[0] = 2'd0;
    srank[1] = 2'(free_s[0]);
    srank[2] = 2'(free_s[0]) + 2'(free_s[1]);
    srank[3] = 2'(free_s[0]) + 2'(free_s[1]) + 2'(free_s[2]);

    // Flat 4-input LUT one-hot prank_oh[q] = free_l[q] ? (1 << prank[q]) : 0
    prank_oh[0] = {3'b000, free_l[0]};
    prank_oh[1] = {2'b00, free_l[1] & free_l[0], free_l[1] & !free_l[0]};
    prank_oh[2] = {1'b0,
                   free_l[2] &  free_l[0] &  free_l[1],
                   free_l[2] & (free_l[0] ^  free_l[1]),
                   free_l[2] & !free_l[0] & !free_l[1]};
    prank_oh[3] = {free_l[3] &  free_l[0] &  free_l[1] &  free_l[2],
                   free_l[3] & ((free_l[0] & free_l[1] & !free_l[2]) |
                                (free_l[0] & !free_l[1] & free_l[2]) |
                                (!free_l[0] & free_l[1] & free_l[2])),
                   free_l[3] & ((free_l[0] & !free_l[1] & !free_l[2]) |
                                (!free_l[0] & free_l[1] & !free_l[2]) |
                                (!free_l[0] & !free_l[1] & free_l[2])),
                   free_l[3] & !free_l[0] & !free_l[1] & !free_l[2]};

    for (int j = 0; j < NLD; j++) begin
      port_of[j] = '0;
      for (int q = 0; q < NLD; q++) if (prank_oh[q][j]) port_of[j] = 3'(q);
    end

    for (int r = 0; r < NRP; r++) begin
      logic [2:0] p_used_b;
      logic       s_ok_r, p_ok_r;
      rp_s_ok[r]  = |(s_rank_oh_r[r] & s_ge);
      p_used_b    = (p_rank_r[r] < nf_cnt) ? p_rank_r[r] : nf_cnt;
      s_used_r[r] = rp_need[r] ? s_rank_r[r] : (np_rank_r[r] + p_used_b);
      s_ok_r      = s_ge[s_used_r[r][1:0]];
      p_ok_r      = !rp_need[r] || p_ge[p_rank_r[r][1:0]];
      rp_cons[r]  = rp_v[r] && s_ok_r && p_ok_r;
    end

    for (int k = 0; k < NLD; k++) begin
      slot_r_oh[k]  = '0;
      slot_prank[k] = 2'd0;
      for (int r = 0; r < NRP; r++) begin
        logic hit_kr;
        hit_kr = rp_cons[r] && rp_pipe[r] && free_s[k] && (srank[k] == s_used_r[r][1:0]);
        slot_r_oh[k][r] = hit_kr;
        if (hit_kr && rp_need[r]) slot_prank[k] = slot_prank[k] | p_rank_r[r][1:0];
      end
    end

    picked = '0;
    for (int q = 0; q < NLD; q++) begin
      port_r_oh[q] = '0;
      for (int r = 0; r < NRP; r++) begin
        port_r_oh[q][r] = rp_s_ok[r] && |(p_rank_oh_r[r] & prank_oh[q]);
      end
      picked[q] = |port_r_oh[q];
    end
  end

  // ---- Cycle 1: AGU natural alignment check ----
  logic [NLD-1:0] l_ma;
  logic [NST-1:0] st_ma;
  always_comb begin
    for (int k = 0; k < NLD; k++) l_ma[k]  = ag_acc[k] && is_addr_misaligned(ag[k].vaddr[2:0], ag[k].func3[1:0]);
    for (int k = 0; k < NST; k++) st_ma[k] = sa_acc[k] && is_addr_misaligned(sa[k].vaddr[2:0], sa[k].func3[1:0]);
  end

  // ---- Cycle 1: load slots (flat 4-way one-hot replay payload mux + 2:1 select with ag[k]) ----
  lp_l1in_t        rp_l1_ent [NRP];
  logic [NLD-1:0]  slot_rp_v, slot_rp_need;
  lp_l1in_t        slot_rp_l1 [NLD];
  logic [NLD-1:0]  slot_rp_kill;
  always_comb begin
    for (int r = 0; r < NRP; r++) begin
      rp_l1_ent[r] = '{
        v:             1'b1,
        replay:        1'b1,
        need_tlb:      !rp_f[r].pa_v,
        phys:          3'd0,
        ma:            1'b0,
        utag_replayed: rp_f[r].utag_replayed,
        ldq:           rp_ldq[r],
        vaddr:         rp_f[r].vaddr,
        func3:         rp_f[r].func3,
        snap_idx:      rp_f[r].snap_idx,
        snap_flag:     rp_f[r].snap_flag,
        pa_v:          rp_f[r].pa_v,
        paddr_reg:     rp_f[r].paddr,
        mmio_reg:      rp_f[r].mmio,
        lrsc:          rp_f[r].lrsc,
        epoch:         rp_f[r].epoch,
        ss_v:          rp_f[r].ss_v,
        ssid:          rp_f[r].ssid,
        dest:          rp_f[r].dest_preg,
        rob_idx:       rp_f[r].rob_idx,
        rob_flag:      rp_f[r].rob_flag,
        no_l1_spec:    rp_f[r].no_l1_spec,
        pc8:           8'd0,
        mdp:           rp_f[r].mdp,
        rawq_v:        rp_f[r].rawq_v,
        rawq_idx:      rp_f[r].rawq_idx
      };
    end
    for (int k = 0; k < NLD; k++) begin
      slot_rp_v[k]    = |slot_r_oh[k];
      slot_rp_need[k] = |(slot_r_oh[k] & rp_need);
      slot_rp_kill[k] = |(slot_r_oh[k] & rp_kill);
      slot_rp_l1[k]   = '0;
      for (int r = 0; r < NRP; r++) begin
        slot_rp_l1[k] = slot_rp_l1[k] | ({$bits(lp_l1in_t){slot_r_oh[k][r]}} & rp_l1_ent[r]);
      end
      l1[k]      = '0;
      l1_kill[k] = 1'b0;
      if (ag_acc[k]) begin
        l1_kill[k]          = ag_kill[k];
        l1[k].v             = 1'b1;
        l1[k].need_tlb      = 1'b1;
        l1[k].phys          = 3'(k);
        l1[k].ma            = l_ma[k];
        l1[k].utag_replayed = 1'b0;
        l1[k].ldq           = ag_rq[k];
        l1[k].vaddr         = ag[k].vaddr;
        l1[k].func3         = ag[k].func3;
        l1[k].snap_idx      = ag[k].snap_idx;
        l1[k].snap_flag     = ag[k].snap_flag;
        l1[k].lrsc          = ag[k].lr;
        l1[k].epoch         = ag_epoch[k];
        l1[k].ss_v          = ag_ss_v[k];
        l1[k].ssid          = ag_ssid[k];
        l1[k].dest          = ag[k].dest;
        l1[k].rob_idx       = ag[k].rob_idx;
        l1[k].rob_flag      = ag[k].rob_flag;
        l1[k].no_l1_spec    = 1'b0;
        l1[k].pc8           = ag_pc8[k];
        l1[k].mdp           = ag_mdp[k];
        l1[k].rawq_v        = 1'b0;
        l1[k].rawq_idx      = '0;
      end else if (slot_rp_v[k]) begin
        l1_kill[k] = slot_rp_kill[k];
        l1[k]      = slot_rp_l1[k];
        l1[k].phys = slot_rp_need[k] ? port_of[slot_prank[k]] : 3'd0;
      end
    end
  end

  // ---- Cycle 1: STA slots ----
  logic       s_free;
  logic [2:0] s_slot;
  logic       srp_free;
  logic [2:0] srp_phys;
  logic       srp_req;
  always_comb begin
    s_free = 1'b0;
    s_slot = '0;
    for (int i = NST - 1; i >= 0; i--) if (!sa[i].occ) begin s_free = 1'b1; s_slot = 3'(i); end
    srp_free = 1'b0;
    srp_phys = '0;
    for (int q = NPH - 1; q >= NL; q--) if (!used_new[q] && !picked[q]) begin srp_free = 1'b1; srp_phys = 3'(q); end
    srp_cons = srp_v && s_free && srp_free;
    srp_req  = srp_cons && srp_ok;
    for (int k = 0; k < NST; k++) begin
      s1_v[k]      = 1'b0;
      s1_replay[k] = 1'b0;
      s1_stq[k]    = '0;
      s1_phys[k]   = '0;
      s1_ma[k]     = 1'b0;
      if (sa_acc[k]) begin
        s1_v[k]    = 1'b1;
        s1_stq[k]  = sa[k].stq;
        s1_phys[k] = 3'(st_phys(k));
        s1_ma[k]   = st_ma[k];
      end
      if (srp_req && s_slot == 3'(k)) begin
        s1_v[k]      = 1'b1;
        s1_replay[k] = 1'b1;
        s1_stq[k]    = srp_stq;
        s1_phys[k]   = srp_phys;
        s1_ma[k]     = 1'b0;
      end
    end
  end

  // ---- Cycle 2: Pure-FF 5-port DTLB request builder (pre-registered c2_lsu_*_in + pf_xq -> tlb_mmu) ----
  logic [NPH-1:0]           c2_lsu_v;
  logic [XLEN_BITS-1:0]     c2_lsu_va  [NPH];
  logic [5:0]               c2_lsu_idx [NPH];
  logic [NPH-1:0]           c2_lsu_st;
  logic [NLD-1:0]           pf_free, xq_ok, pf_p_en, pf_p_llc;
  logic [NLD-1:0]           pf_oh [NLD];
  logic [38:0]              pf_p_va [NLD];

  assign xq_ok[0] = pf_xq_v[0];
  for (genvar k = 1; k < NLD; k++) begin : g_xq_ok
    assign xq_ok[k] = xq_ok[k - 1] && pf_xq_v[k];
  end

  if (USE_PRE_C2_DTLB) begin : g_pre_c2_dtlb
    always_comb begin
      c2_lsu_v  = c2_lsu_v_in;
      c2_lsu_st = c2_lsu_st_in;
      for (int q = 0; q < NPH; q++) begin
        c2_lsu_va[q]  = c2_lsu_va_in[q];
        c2_lsu_idx[q] = c2_lsu_idx_in[q];
      end
    end
  end else begin : g_comb_c2_dtlb
    logic unused_pre_c2;
    always_comb begin
      unused_pre_c2 = (^c2_lsu_v_in) ^ (^c2_lsu_st_in);
      for (int q = 0; q < NPH; q++) begin
        unused_pre_c2 = unused_pre_c2 ^ (^c2_lsu_va_in[q]) ^ (^c2_lsu_idx_in[q]);
        c2_lsu_v[q]   = 1'b0;
        c2_lsu_va[q]  = '0;
        c2_lsu_idx[q] = '0;
        c2_lsu_st[q]  = 1'b0;
        for (int k = 0; k < NLD; k++) begin
          if (pl12[k].v && pl12[k].need_tlb && !pl12[k].ma && (pl12[k].phys == 3'(q))) begin
            c2_lsu_v[q]   = 1'b1;
            c2_lsu_va[q]  = pl12[k].vaddr;
            c2_lsu_idx[q] = 6'(pl12[k].ldq);
            c2_lsu_st[q]  = 1'b0;
          end
        end
        for (int k = 0; k < NST; k++) begin
          if (ps12[k].v && !ps12[k].ma && (ps12[k].phys == 3'(q))) begin
            c2_lsu_v[q]   = 1'b1;
            c2_lsu_va[q]  = ps12[k].vaddr;
            c2_lsu_idx[q] = 6'(ps12[k].stq);
            c2_lsu_st[q]  = 1'b1;
          end
        end
      end
    end
  end

  always_comb begin
    // Wave 9 T4 parallel one-hot pf_oh LUT driven strictly by pure-FF !c2_lsu_v[0..3]
    for (int q = 0; q < NLD; q++) pf_free[q] = !c2_lsu_v[q];
    if (NLD == 4) begin
      pf_oh[0] = {3'b000, pf_free[0] & xq_ok[0]};
      pf_oh[1] = {2'b00,
                  pf_free[1] &  pf_free[0] & xq_ok[1],
                  pf_free[1] & !pf_free[0] & xq_ok[0]};
      pf_oh[2] = {1'b0,
                  pf_free[2] &  pf_free[0] &  pf_free[1] & xq_ok[2],
                  pf_free[2] & (pf_free[0] ^  pf_free[1]) & xq_ok[1],
                  pf_free[2] & !pf_free[0] & !pf_free[1] & xq_ok[0]};
      pf_oh[3] = {pf_free[3] &  pf_free[0] &  pf_free[1] &  pf_free[2] & xq_ok[3],
                  pf_free[3] & ((pf_free[0] & pf_free[1] & !pf_free[2]) |
                                (pf_free[0] & !pf_free[1] & pf_free[2]) |
                                (!pf_free[0] & pf_free[1] & pf_free[2])) & xq_ok[2],
                  pf_free[3] & ((pf_free[0] & !pf_free[1] & !pf_free[2]) |
                                (!pf_free[0] & pf_free[1] & !pf_free[2]) |
                                (!pf_free[0] & !pf_free[1] & pf_free[2])) & xq_ok[1],
                  pf_free[3] & !pf_free[0] & !pf_free[1] & !pf_free[2] & xq_ok[0]};
    end else begin
      logic [2:0] jj;
      jj = 3'd0;
      for (int q = 0; q < NLD; q++) begin
        pf_oh[q] = '0;
        if (pf_free[q] && (jj < 3'(NLD)) && xq_ok[jj[1:0]]) begin
          pf_oh[q][jj[1:0]] = 1'b1;
          jj = jj + 3'd1;
        end
      end
    end

    pf_xq_pop = 3'd0;
    for (int q = 0; q < NLD; q++) begin
      pf_p_en[q]  = |pf_oh[q];
      pf_p_llc[q] = |(pf_oh[q] & pf_xq_llc);
      pf_p_va[q]  = '0;
      for (int k = 0; k < NLD; k++) begin
        pf_p_va[q] = pf_p_va[q] | ({39{pf_oh[q][k]}} & pf_xq_va[k]);
      end
      pf_xq_pop = pf_xq_pop + 3'(pf_p_en[q]);
    end

    for (int q = 0; q < NPH; q++) begin
      if (q < NLD) begin
        // Flat 5-way one-hot OR-of-ANDs: c2_lsu_v[q] and pf_oh[q] are strictly mutually exclusive!
        logic [XLEN_BITS-1:0] va_out;
        va_out = {XLEN_BITS{c2_lsu_v[q]}} & c2_lsu_va[q];
        for (int k = 0; k < NLD; k++) begin
          logic [XLEN_BITS-1:0] xq_va64;
          xq_va64 = {{(XLEN_BITS-39){pf_xq_va[k][38]}}, pf_xq_va[k]};
          va_out  = va_out | ({XLEN_BITS{pf_oh[q][k]}} & xq_va64);
        end
        mmu_req_valid[q] = c2_lsu_v[q] || pf_p_en[q];
        mmu_req_vaddr[q] = va_out;
        mmu_req_idx[q]   = {6{c2_lsu_v[q]}} & c2_lsu_idx[q];
        mmu_req_st[q]    = c2_lsu_v[q] && c2_lsu_st[q];
        mmu_req_is_pf[q] = pf_p_en[q];
      end else begin
        // Dedicated STA port q=4: 0-gate pure-FF direct output!
        mmu_req_valid[q] = c2_lsu_v[q];
        mmu_req_vaddr[q] = c2_lsu_va[q];
        mmu_req_idx[q]   = c2_lsu_idx[q];
        mmu_req_st[q]    = c2_lsu_st[q];
        mmu_req_is_pf[q] = 1'b0;
      end
    end
  end

  // ---- Cycle 2: Prefetch xq responses (includes 15-bit ASID-mixed utag for cross-page prefetches) ----
  always_comb begin
    for (int q = 0; q < NLD; q++) begin
      pf_xans_v[q]      = pf_p_en[q] && mmu_valid[q] && (mmu_result[q] == RES_HIT);
      pf_xans_line[q]   = mmu_paddr[q][PA_BITS-1:6];
      pf_xans_llc[q]    = pf_p_llc[q];
      pf_xans_vcolor[q] = pf_p_va[q][13:12];
      pf_xans_utag[q]   = lp_utag_hash(pf_p_va[q][38:14], eff_asid);
      pf_xans_utag_v[q] = pf_xans_v[q];
    end
  end

  // ---- Cycle 2: DTLB responses for pl12_q loads + DCache S2 sideband (4:1 mux on {0,phys[1:0]}, pre-qualified!) ----
  always_comb begin
    for (int k = 0; k < NLD; k++) begin
      logic [2:0] ph;
      logic       req_en, resp_ok, r_hit, r_pf;
      ph      = {1'b0, pl12[k].phys[1:0]};
      req_en  = pl12[k].v && pl12[k].need_tlb && !pl12[k].ma;
      resp_ok = req_en && mmu_valid[ph] && (LQW'(mmu_entry[ph]) == pl12[k].ldq);
      r_hit   = resp_ok && (mmu_result[ph] == RES_HIT);
      r_pf    = resp_ok && (mmu_result[ph] == RES_FAULT);
      tl_l[k]        = '0;
      tl_l[k].hit    = r_hit;
      tl_l[k].pf     = r_pf;
      tl_l[k].ma     = pl12[k].v && pl12[k].ma;
      tl_l[k].paddr  = mmu_paddr[ph];
      tl_l[k].mmio   = mmu_mmio[ph];
      tl_l[k].pa_ovf = mmu_pa_ovf[ph];

      l2_tlb[k]      = PL12_TLB_HIT;
      l2_mmio[k]     = 1'b0;
      l2_paddr[k]    = '0;
      l2_paddr_p1[k] = '0;
      l2_paddr_m1[k] = '0;
      dtlb2dc_ok[k]  = 1'b0;
      dtlb2dc_pa[k]  = '0;
      if (pl12[k].v) begin
        if (pl12[k].ma) begin
          l2_tlb[k] = PL12_TLB_PF;
        end else if (!pl12[k].need_tlb) begin
          l2_tlb[k]      = PL12_TLB_HIT;
          l2_mmio[k]     = pl12[k].mmio_reg;
          l2_paddr[k]    = pl12[k].paddr_reg;
          l2_paddr_p1[k] = pl12[k].paddr_reg[PA_BITS-1:3] + PA_ADJ_W'(1);
          l2_paddr_m1[k] = pl12[k].paddr_reg[PA_BITS-1:3] - PA_ADJ_W'(1);
          dtlb2dc_ok[k]  = !pl12[k].mmio_reg;
          dtlb2dc_pa[k]  = pl12[k].paddr_reg;
        end else begin
          l2_tlb[k]      = r_hit ? PL12_TLB_HIT : (r_pf ? PL12_TLB_PF : PL12_TLB_MISS);
          l2_mmio[k]     = r_hit && mmu_mmio[ph];
          l2_paddr[k]    = mmu_paddr[ph];
          l2_paddr_p1[k] = mmu_paddr_p1[ph];
          l2_paddr_m1[k] = mmu_paddr_m1[ph];
          dtlb2dc_ok[k]  = r_hit && !mmu_mmio[ph];
          dtlb2dc_pa[k]  = mmu_paddr[ph];
        end
      end
    end
  end

  // ---- Cycle 2: DTLB responses for ps12_q STAs (3:1 mux on phys in [NL..NPH-1]) ----
  always_comb begin
    for (int k = 0; k < NST; k++) begin
      logic [2:0] ph;
      logic       resp_ok, live_k;
      ph      = ps12[k].phys;
      live_k  = s2_alive[k];
      resp_ok = live_k && !ps12[k].ma && mmu_valid[ph] && (SQW'(mmu_entry[ph]) == ps12[k].stq);
      tl_s[k]        = '0;
      tl_s[k].hit    = resp_ok && (mmu_result[ph] == RES_HIT);
      tl_s[k].pf     = resp_ok && (mmu_result[ph] == RES_FAULT);
      tl_s[k].ma     = live_k && ps12[k].ma;
      tl_s[k].paddr  = mmu_paddr[ph];
      tl_s[k].mmio   = mmu_mmio[ph];
      tl_s[k].pa_ovf = mmu_pa_ovf[ph];
      tl_s_p1[k]     = mmu_paddr_p1[ph];
      tl_s_m1[k]     = mmu_paddr_m1[ph];
      tl_s_miss[k]   = live_k && !(tl_s[k].hit || tl_s[k].pf || tl_s[k].ma);
    end
  end

  // LR/SC reservation clear split to match RealLsu::comb_writeback() order: tlb_in_ldq -> lsu2exe -> tlb_in_stq
  logic [NLD-1:0] pf_l;
  logic [NST-1:0] pf_s;
  always_comb begin
    for (int k = 0; k < NLD; k++) pf_l[k] = l2_alive[k] && (tl_l[k].pf || tl_l[k].ma);
    for (int k = 0; k < NST; k++) pf_s[k] = s2_alive[k] && (tl_s[k].pf || tl_s[k].ma);
  end
  assign pf_ld_any = |pf_l;
  assign pf_st_any = |pf_s;

`ifndef SYNTHESIS
  // Scheme A Cycle-2 DTLB port collision check + pre-registered c2_lsu_*_in equivalence SVA
  logic c2_port_ok, c2_pre_eq_ok;
  always_comb begin
    logic [NPH-1:0]       seen_c2, ref_v, ref_st;
    logic [XLEN_BITS-1:0] ref_va  [NPH];
    logic [5:0]           ref_idx [NPH];
    seen_c2      = '0;
    c2_port_ok   = 1'b1;
    ref_v        = '0;
    ref_st       = '0;
    for (int q = 0; q < NPH; q++) begin
      ref_va[q]  = '0;
      ref_idx[q] = '0;
    end
    for (int k = 0; k < NLD; k++) begin
      if (pl12[k].v && pl12[k].need_tlb && !pl12[k].ma) begin
        if ((pl12[k].phys >= 3'(NLD)) || seen_c2[pl12[k].phys]) c2_port_ok = 1'b0;
        if (pl12[k].phys < 3'(NPH)) begin
          seen_c2[pl12[k].phys] = 1'b1;
          ref_v[pl12[k].phys]   = 1'b1;
          ref_va[pl12[k].phys]  = pl12[k].vaddr;
          ref_idx[pl12[k].phys] = 6'(pl12[k].ldq);
          ref_st[pl12[k].phys]  = 1'b0;
        end
      end
    end
    for (int k = 0; k < NST; k++) begin
      if (ps12[k].v && !ps12[k].ma) begin
        if ((ps12[k].phys < 3'(NL)) || (ps12[k].phys >= 3'(NPH)) || seen_c2[ps12[k].phys]) c2_port_ok = 1'b0;
        if (ps12[k].phys < 3'(NPH)) begin
          seen_c2[ps12[k].phys] = 1'b1;
          ref_v[ps12[k].phys]   = 1'b1;
          ref_va[ps12[k].phys]  = ps12[k].vaddr;
          ref_idx[ps12[k].phys] = 6'(ps12[k].stq);
          ref_st[ps12[k].phys]  = 1'b1;
        end
      end
    end
    c2_pre_eq_ok = (c2_lsu_v == ref_v) && (c2_lsu_st == ref_st);
    for (int q = 0; q < NPH; q++) begin
      if (ref_v[q] && ((c2_lsu_va[q] != ref_va[q]) || (c2_lsu_idx[q] != ref_idx[q]))) c2_pre_eq_ok = 1'b0;
    end
  end
  assert property (@(posedge clk) disable iff (!rst_n) c2_port_ok)
    else $error("[lp_l1] Scheme A C2 DTLB port collision or out-of-range phys!");
  assert property (@(posedge clk) disable iff (!rst_n) c2_pre_eq_ok)
    else $error("[lp_l1] pre-registered c2_lsu_*_in mismatch vs pl12/ps12!");
`endif

endmodule

`default_nettype wire
