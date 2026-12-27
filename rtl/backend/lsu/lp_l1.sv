// Ref: back-end/Lsu/RealLsuPipe.cpp  RealLsu (comb_exe2lsu_p slot compaction, comb_tlb_out_p, comb_tlb_in_ldq_p / co
`default_nettype none

// L1 slot formation of the staged LSU: the accepted AGU loads are compacted into the first load slots, the replay
// registers fill the next free slots (a register is consumed whenever a slot is free); the same for the STA slots
// and the STA replay register.  Produces the DTLB requests and decodes the DTLB responses of the slots.
module lp_l1
  import ttg_cfg_pkg::*;
  import lp_pkg::*;
  import tlb_mmu_pkg::RES_MISS, tlb_mmu_pkg::RES_HIT, tlb_mmu_pkg::RES_FAULT;
#(
  parameter bit USE_PRE_RP_RANK = 1'b0
) (
  // new arrivals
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
  // replay registers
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
  input  logic [XLEN_BITS-1:0]         srp_vaddr,
  input  logic                amo_want_dcl0,    // lp_amo wants idle DCache load slot 0 (blocks replays from slot 0)
  // DTLB: one port per physical AGU (LSU_AGU_COUNT); a request is on the port of its AGU, a replay on the free port it
  // took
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
  output logic [LSU_AGU_COUNT-1:0] mmu_req_st,       // the request is a store address (the port type is per request)
  output logic [LSU_AGU_COUNT-1:0] mmu_req_is_pf,    // Wave 9 T3: forward prefetch-translation tag (replaces boomerang)
  // load slots
  output lp_l1in_t            l1 [NLD],
  output logic [NLD-1:0]      l1_kill,          // precomputed flush/mispred kill of slot k
  output lp_tl_t              tl_l [NLD],       // writes into the LDQ entry
  output logic [1:0]          l_tlb [NLD],      // 0 hit, 1 miss, 2 page fault
  output logic                l_hit [NLD],      // physical address usable (hit or replay with a known address)
  output logic [PA_BITS-1:0]  l_paddr [NLD],
  output logic [PA_ADJ_W-1:0] l_paddr_p1 [NLD],
  output logic [PA_ADJ_W-1:0] l_paddr_m1 [NLD],
  output logic                l_mmio [NLD],
  output logic [NRP-1:0]      rp_cons,          // replay register consumed this cycle
  // STA slots
  output logic [NST-1:0]      s1_v,
  output logic [NST-1:0]      s1_replay,
  output logic [SQW-1:0]      s1_stq [NST],
  output lp_tl_t              tl_s [NST],
  output logic [PA_ADJ_W-1:0] tl_s_p1 [NST],
  output logic [PA_ADJ_W-1:0] tl_s_m1 [NST],
  output logic [NST-1:0]      tl_s_miss,
  output logic                srp_cons,
  output logic                pf_any,           // a load or store page fault (clears the LR/SC reservation)
  // EXP-048 M3: Berti cross-page VA translation on free load-capable DTLB ports
  input  logic [NLD-1:0]      pf_xq_v,
  input  logic [38:0]         pf_xq_va [NLD],
  input  logic [NLD-1:0]      pf_xq_llc,
  output logic [2:0]          pf_xq_pop,
  output logic [NLD-1:0]      pf_xans_v,
  output logic [LINEW-1:0]    pf_xans_line [NLD],
  output logic [NLD-1:0]      pf_xans_llc,
  output logic [1:0]          pf_xans_vcolor [NLD]
);

  // Slot-level view of the DTLB responses: slot k reads the response of its DTLB port (its tag).  The requests are
  // built per
  // port, not per slot: no slot-to-port selection sits between the AGU and the DTLB.
  logic [2:0]          mmu_l_req_port [NLD];
  logic [2:0]          mmu_s_req_port [NST];
  logic [NLD-1:0]      mmu_l_valid;
  logic [PA_BITS-1:0]  mmu_l_paddr [NLD];
  logic [PA_ADJ_W-1:0] mmu_l_paddr_p1 [NLD];
  logic [PA_ADJ_W-1:0] mmu_l_paddr_m1 [NLD];
  logic [1:0]          mmu_l_result [NLD];
  logic [LQW-1:0]      mmu_l_entry [NLD];
  logic [NST-1:0]      mmu_s_valid;
  logic [PA_BITS-1:0]  mmu_s_paddr [NST];
  logic [PA_ADJ_W-1:0] mmu_s_paddr_p1 [NST];
  logic [PA_ADJ_W-1:0] mmu_s_paddr_m1 [NST];
  logic [1:0]          mmu_s_result [NST];
  logic [SQW-1:0]      mmu_s_entry [NST];

  // ---- shared AGUs / DTLB ports (LSU_AGU_SHARED, docs/TLB_PORTS.md in trace-model) ----
  // NPH physical ports: 0 .. NLD-1 serve the loads (the last NM of them are shared), NL .. NPH-1 serve the STAs (the
  // first NM of
  // them are shared). A new load of AGU i holds port i, a new STA of AGU k holds port st_phys(k). A replay that needs
  // the DTLB
  // takes a free port it may use (the load replays first, in register order, then the STA replay); with none it stays
  // in its
  // register. NM = 0: every pipe has its own port, nothing is ever refused.
  localparam int NM  = LSU_AGU_SHARED;
  localparam int NL  = NLD - NM;
  localparam int NS  = NST - NM;
  localparam int NPH = NLD + NS;
  function automatic int st_phys(input int k);
    return (k < NS) ? NLD + k : NL + NM - 1 - (k - NS);
  endfunction

  // ---- Wave 9 T4: Pure-FF pre-registered replay ranks + flat 4-input LUT port_r_oh / picked ----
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

  // ---- load slots (flat 4-way one-hot replay payload mux + 2:1 select with ag[k]) ----
  lp_l1in_t        rp_l1_ent [NRP];
  logic [NLD-1:0]  slot_rp_v, slot_rp_need;
  lp_l1in_t        slot_rp_l1 [NLD];
  logic [NLD-1:0]  slot_rp_kill;
  always_comb begin
    for (int r = 0; r < NRP; r++) begin
      rp_l1_ent[r] = '{
        v:          1'b1,
        replay:     1'b1,
        need_tlb:   !rp_f[r].pa_v,
        ldq:        rp_ldq[r],
        vaddr:      rp_f[r].vaddr,
        func3:      rp_f[r].func3,
        snap_idx:   rp_f[r].snap_idx,
        snap_flag:  rp_f[r].snap_flag,
        pa_v:       rp_f[r].pa_v,
        paddr_reg:  rp_f[r].paddr,
        mmio_reg:   rp_f[r].mmio,
        lrsc:       rp_f[r].lrsc,
        epoch:      rp_f[r].epoch,
        ss_v:       rp_f[r].ss_v,
        ssid:       rp_f[r].ssid,
        dest:       rp_f[r].dest_preg,
        rob_idx:    rp_f[r].rob_idx,
        rob_flag:   rp_f[r].rob_flag,
        no_l1_spec: rp_f[r].no_l1_spec,
        pc8:        8'd0,
        mdp:        rp_f[r].mdp,
        rawq_v:     rp_f[r].rawq_v,
        rawq_idx:   rp_f[r].rawq_idx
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
      l1[k]             = '0;
      l1_kill[k]        = 1'b0;
      mmu_l_req_port[k] = '0;
      if (ag_acc[k]) begin
        mmu_l_req_port[k] = 3'(k);   // a new load sits in the slot and holds the port of its AGU
        l1_kill[k]        = ag_kill[k];
        l1[k].v           = 1'b1;
        l1[k].need_tlb    = 1'b1;
        l1[k].ldq         = ag_rq[k];
        l1[k].vaddr       = ag[k].vaddr;
        l1[k].func3       = ag[k].func3;
        l1[k].snap_idx    = ag[k].snap_idx;
        l1[k].snap_flag   = ag[k].snap_flag;
        l1[k].lrsc        = ag[k].lr;
        l1[k].epoch       = ag_epoch[k];
        l1[k].ss_v        = ag_ss_v[k];
        l1[k].ssid        = ag_ssid[k];
        l1[k].dest        = ag[k].dest;
        l1[k].rob_idx     = ag[k].rob_idx;
        l1[k].rob_flag    = ag[k].rob_flag;
        l1[k].no_l1_spec  = 1'b0;
        l1[k].pc8         = ag_pc8[k];
        l1[k].mdp         = ag_mdp[k];
        l1[k].rawq_v      = 1'b0;
        l1[k].rawq_idx    = '0;
      end else if (slot_rp_v[k]) begin
        mmu_l_req_port[k] = slot_rp_need[k] ? port_of[slot_prank[k]] : 3'd0;
        l1_kill[k]        = slot_rp_kill[k];
        l1[k]             = slot_rp_l1[k];
      end
    end
  end

  // ---- AGU natural alignment check (cause=4 load / cause=6 store/AMO before DTLB translation) ----
  logic [NLD-1:0] l_ma;
  logic [NST-1:0] s_ma;
  always_comb begin
    for (int k = 0; k < NLD; k++) l_ma[k] = ag_acc[k] && is_addr_misaligned(ag[k].vaddr[2:0], ag[k].func3[1:0]);
    for (int k = 0; k < NST; k++) s_ma[k] = sa_acc[k] && is_addr_misaligned(sa[k].vaddr[2:0], sa[k].func3[1:0]);
  end

  // ---- DTLB responses of the load slots (W9b: direct pre-stored mmu_mmio, zero 32b range compare) ----
  always_comb begin
    for (int k = 0; k < NLD; k++) begin
      logic resp_ok, r_hit, r_pf, ma_k;
      mmu_l_valid[k]    = mmu_valid[mmu_l_req_port[k]];
      mmu_l_paddr[k]    = mmu_paddr[mmu_l_req_port[k]];
      mmu_l_paddr_p1[k] = mmu_paddr_p1[mmu_l_req_port[k]];
      mmu_l_paddr_m1[k] = mmu_paddr_m1[mmu_l_req_port[k]];
      mmu_l_result[k]   = mmu_result[mmu_l_req_port[k]];
      mmu_l_entry[k]    = LQW'(mmu_entry[mmu_l_req_port[k]]);
      ma_k    = !l1[k].replay && l_ma[k];
      resp_ok = mmu_l_valid[k] && mmu_l_entry[k] == l1[k].ldq;
      r_hit   = resp_ok && mmu_l_result[k] == RES_HIT;
      r_pf    = resp_ok && mmu_l_result[k] == RES_FAULT;
      tl_l[k] = '0;
      tl_l[k].hit = l1[k].v && l1[k].need_tlb && !ma_k && r_hit;
      // W6A: compute tl_l[k].pf directly from mmu_l_result[k] to avoid sharing l_tlb[k][1] fanout-22 buffer
      tl_l[k].pf = l1[k].v && l1[k].need_tlb && !ma_k && mmu_l_valid[k] &&
                   (mmu_l_entry[k] == l1[k].ldq) && (mmu_l_result[k] == RES_FAULT);
      tl_l[k].ma = l1[k].v && ma_k;
      tl_l[k].paddr  = mmu_l_paddr[k];
      tl_l[k].mmio   = mmu_mmio[mmu_l_req_port[k]];
      tl_l[k].pa_ovf = mmu_pa_ovf[mmu_l_req_port[k]];
      if (l1[k].need_tlb) begin
        l_hit[k]      = !ma_k && r_hit;
        l_tlb[k]      = ma_k ? PL12_TLB_PF : (r_hit ? PL12_TLB_HIT : (r_pf ? PL12_TLB_PF : PL12_TLB_MISS));
        l_paddr[k]    = mmu_l_paddr[k];
        l_paddr_p1[k] = mmu_l_paddr_p1[k];
        l_paddr_m1[k] = mmu_l_paddr_m1[k];
        l_mmio[k]     = !ma_k && r_hit && tl_l[k].mmio;
      end else begin
        l_hit[k]      = 1'b1;
        l_tlb[k]      = PL12_TLB_HIT;
        l_paddr[k]    = l1[k].paddr_reg;
        l_paddr_p1[k] = l1[k].paddr_reg[PA_BITS-1:3] + PA_ADJ_W'(1);
        l_paddr_m1[k] = l1[k].paddr_reg[PA_BITS-1:3] - PA_ADJ_W'(1);
        l_mmio[k]     = l1[k].mmio_reg;
      end
    end
  end

  // ---- STA slots ----
  logic       s_free;             // some STA slot has no valid request
  logic [2:0] s_slot;             // the lowest free STA slot (the STA replay takes it)
  logic       srp_free;
  logic [2:0] srp_phys;           // port of the STA replay
  logic       srp_req;            // the STA replay is a DTLB request
  always_comb begin
    s_free = 1'b0;
    s_slot = '0;
    for (int i = NST - 1; i >= 0; i--) if (!sa[i].occ) begin s_free = 1'b1; s_slot = 3'(i); end
    srp_free = 1'b0;
    srp_phys = '0;
    // lowest free port a STA may use
    for (int q = NPH - 1; q >= NL; q--) if (!used_new[q] && !picked[q]) begin srp_free = 1'b1; srp_phys = 3'(q); end
    srp_cons = srp_v && s_free && srp_free;
    srp_req = srp_cons && srp_ok;
    for (int k = 0; k < NST; k++) begin
      s1_v[k] = 1'b0;
      s1_replay[k] = 1'b0;
      s1_stq[k] = '0;
      mmu_s_req_port[k] = '0;
      if (sa_acc[k]) begin
        mmu_s_req_port[k] = 3'(st_phys(k));   // a new STA sits in the slot and holds the port of its AGU
        s1_v[k] = 1'b1;
        s1_stq[k] = sa[k].stq;
      end
      if (srp_req && s_slot == 3'(k)) begin
        mmu_s_req_port[k] = srp_phys;
        s1_v[k] = 1'b1;
        s1_replay[k] = 1'b1;
        s1_stq[k] = srp_stq;
      end
    end
  end

  // ---- Wave 9 T3+T4: Parallel pf_p_en one-hot rank + decoupled STA port q=4 + flat DTLB request mux ----
  logic [NLD-1:0] pf_free, xq_ok, pf_p_en, pf_p_llc;
  logic [NLD-1:0] pf_oh [NLD];
  logic [38:0]    pf_p_va [NLD];

  assign xq_ok[0] = pf_xq_v[0];
  for (genvar k = 1; k < NLD; k++) begin : g_xq_ok
    assign xq_ok[k] = xq_ok[k - 1] && pf_xq_v[k];
  end

  always_comb begin
    for (int q = 0; q < NLD; q++) begin
      pf_free[q] = free_l[q] && !picked[q] && !(srp_req && (srp_phys == 3'(q)));
    end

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
      if (q >= NLD) begin
        // Dedicated STA port(s) (q=4 for NLD=4, NS=1): completely decoupled from load picked[0..3]!
        logic [NST-1:0] sa_hit_p;
        logic           sa_occ_p, sa_acc_p;
        logic [XLEN_BITS-1:0] sa_va_p;
        logic [5:0]     sa_idx_p;
        sa_hit_p = '0;
        sa_acc_p = 1'b0;
        sa_va_p  = '0;
        sa_idx_p = '0;
        for (int k = 0; k < NST; k++) begin
          if (st_phys(k) == q) begin
            sa_hit_p[k] = sa[k].occ;
            sa_acc_p    = sa_acc_p || (sa_acc[k] && !s_ma[k]);
            sa_va_p     = sa[k].vaddr;
            sa_idx_p    = 6'(sa[k].stq);
          end
        end
        sa_occ_p         = |sa_hit_p;
        mmu_req_valid[q] = sa_occ_p ? sa_acc_p : (srp_req && (srp_phys == 3'(q)));
        mmu_req_vaddr[q] = sa_occ_p ? sa_va_p  : srp_vaddr;
        mmu_req_idx[q]   = sa_occ_p ? sa_idx_p : 6'(srp_stq);
        mmu_req_st[q]    = 1'b1;
        mmu_req_is_pf[q] = 1'b0;
      end else begin
        logic           sa_occ_p, sa_acc_p, sel_srp_p;
        logic [XLEN_BITS-1:0] sa_va_p, rp_va_p, pf_va64_p, idle_va_p;
        logic [5:0]     sa_idx_p, rp_idx_p, idle_idx_p;
        sa_occ_p = 1'b0;
        sa_acc_p = 1'b0;
        sa_va_p  = '0;
        sa_idx_p = '0;
        for (int k = 0; k < NST; k++) begin
          if (st_phys(k) == q) begin
            if (sa[k].occ) begin
              sa_occ_p = 1'b1;
              sa_va_p  = sa[k].vaddr;
              sa_idx_p = 6'(sa[k].stq);
            end
            if (sa_acc[k] && !s_ma[k]) sa_acc_p = 1'b1;
          end
        end
        rp_va_p  = '0;
        rp_idx_p = '0;
        for (int r = 0; r < NRP; r++) begin
          rp_va_p  = rp_va_p  | ({XLEN_BITS{port_r_oh[q][r]}} & rp_f[r].vaddr);
          rp_idx_p = rp_idx_p | ({6{port_r_oh[q][r]}}         & 6'(rp_ldq[r]));
        end
        sel_srp_p  = srp_cons && !pf_p_en[q] && (srp_phys == 3'(q));
        pf_va64_p  = {{(XLEN_BITS-39){pf_p_va[q][38]}}, pf_p_va[q]};
        idle_va_p  = rp_va_p  | ({XLEN_BITS{sel_srp_p}} & srp_vaddr)   | ({XLEN_BITS{pf_p_en[q]}} & pf_va64_p);
        idle_idx_p = rp_idx_p | ({6{sel_srp_p}}         & 6'(srp_stq));

        mmu_req_valid[q] = (ag_acc[q] && !l_ma[q]) || sa_acc_p || picked[q] ||
                           (srp_req && (srp_phys == 3'(q))) || pf_p_en[q];
        mmu_req_vaddr[q] = ag[q].occ ? ag[q].vaddr   : (sa_occ_p ? sa_va_p  : idle_va_p);
        mmu_req_idx[q]   = ag[q].occ ? 6'(ag_rq[q])  : (sa_occ_p ? sa_idx_p : idle_idx_p);
        mmu_req_st[q]    = ag[q].occ ? 1'b0          : (sa_occ_p ? 1'b1     : sel_srp_p);
        mmu_req_is_pf[q] = pf_p_en[q];
      end
    end
  end

  always_comb begin
    for (int q = 0; q < NLD; q++) begin
      pf_xans_v[q]      = pf_p_en[q] && mmu_valid[q] && (mmu_result[q] == RES_HIT);
      pf_xans_line[q]   = mmu_paddr[q][PA_BITS-1:6];
      pf_xans_llc[q]    = pf_p_llc[q];
      pf_xans_vcolor[q] = pf_p_va[q][13:12];
    end
  end

  always_comb begin
    for (int k = 0; k < NST; k++) begin
      logic resp_ok, ma_k;
      mmu_s_valid[k]    = mmu_valid[mmu_s_req_port[k]];
      mmu_s_paddr[k]    = mmu_paddr[mmu_s_req_port[k]];
      mmu_s_paddr_p1[k] = mmu_paddr_p1[mmu_s_req_port[k]];
      mmu_s_paddr_m1[k] = mmu_paddr_m1[mmu_s_req_port[k]];
      mmu_s_result[k]   = mmu_result[mmu_s_req_port[k]];
      mmu_s_entry[k]    = SQW'(mmu_entry[mmu_s_req_port[k]]);
      ma_k    = !s1_replay[k] && s_ma[k];
      resp_ok = mmu_s_valid[k] && mmu_s_entry[k] == s1_stq[k];
      tl_s[k] = '0;
      tl_s[k].hit   = s1_v[k] && !ma_k && resp_ok && mmu_s_result[k] == RES_HIT;
      tl_s[k].pf    = s1_v[k] && !ma_k && resp_ok && mmu_s_result[k] == RES_FAULT;
      tl_s[k].ma    = s1_v[k] && ma_k;
      tl_s[k].paddr  = mmu_s_paddr[k];
      tl_s[k].mmio   = mmu_mmio[mmu_s_req_port[k]];
      tl_s[k].pa_ovf = mmu_pa_ovf[mmu_s_req_port[k]];
      tl_s_p1[k]    = mmu_s_paddr_p1[k];
      tl_s_m1[k]    = mmu_s_paddr_m1[k];
      tl_s_miss[k]  = s1_v[k] && !(tl_s[k].hit || tl_s[k].pf || tl_s[k].ma);
    end
  end

  logic [NLD-1:0] pf_l;
  logic [NST-1:0] pf_s;
  always_comb begin
    for (int k = 0; k < NLD; k++) pf_l[k] = tl_l[k].pf || tl_l[k].ma;
    for (int k = 0; k < NST; k++) pf_s[k] = tl_s[k].pf || tl_s[k].ma;
  end
  assign pf_any = (|pf_l) | (|pf_s);

endmodule

`default_nettype wire
