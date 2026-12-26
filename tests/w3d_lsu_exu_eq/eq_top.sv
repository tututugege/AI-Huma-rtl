// Standalone equivalence + directed corner test for Wave 3D LSU & EXU_FU timing optimizations:
//   1. lp_l1 + lp_l1b (W2 + W9b): parallel (nfs, nf) replay selection, precomputed ag_bloom & kill_k,
//      pre-stored mmu_mmio, l1_launch_pre + late tlb_ok D-pin mux -> strict 0-cycle match vs pre-W3D ref.
//   2. lp_wb (W10B): hierarchical 4x6+4->1 one-hot WBP mux + parallel L3/SC -> strict 0-cycle match vs pre-W3D ref.
//   3. div_core (W16a): single-Radix-4 (2 bits/cycle, 3..33 cyc) STRUCT=0 vs STRUCT=1 vs golden RV64 div/rem.
//   4. mul_core (W16d): 8x16-bit Kogge-Stone Carry-Select CPA STRUCT=1 vs STRUCT=0 vs golden 128-bit mul + clmul.
`default_nettype none

module eq_top;
  import ttg_cfg_pkg::*;
  import ttg_util_pkg::ttg_rob_younger;
  import lp_pkg::*;
  import tlb_mmu_pkg::RES_MISS, tlb_mmu_pkg::RES_HIT, tlb_mmu_pkg::RES_FAULT, tlb_mmu_pkg::is_mmio_paddr;
  import fp_arith_pkg::clz64;

  parameter int NVEC = 100000;

  logic clk;
  logic rst_n;
  initial begin
    clk = 1'b0;
    forever #5 clk = ~clk;
  end

  // ===========================================================================
  // 1. lp_l1 + lp_l1b (DUT vs pre-W3D ref_lp_l1 + ref_lp_l1b)
  // ===========================================================================
  logic                 l1_flush, l1_mispred, l1_dec_rob_flag;
  logic [ROBW-1:0]      l1_dec_rob_idx;
  lp_agu_ld_t           l1_ag [NLD];
  logic [NLD-1:0]       l1_ag_acc, l1_ag_ss_v;
  logic [LQW-1:0]       l1_ag_rq [NLD];
  logic [EPW-1:0]       l1_ag_epoch [NLD];
  logic [SSIDW-1:0]     l1_ag_ssid [NLD];
  logic [7:0]           l1_ag_pc8 [NLD];
  logic [MDPW-1:0]      l1_ag_mdp [NLD];
  lp_agu_st_t           l1_sa [NST];
  logic [NST-1:0]       l1_sa_acc;
  logic [NRP-1:0]       l1_rp_v, l1_rp_pipe;
  logic [LQW-1:0]       l1_rp_ldq [NRP];
  lp_rp_ent_t           l1_rp_f [NRP];
  logic                 l1_srp_v, l1_srp_ok;
  logic [SQW-1:0]       l1_srp_stq;
  logic [XLEN_BITS-1:0] l1_srp_vaddr;
  logic [LSU_AGU_COUNT-1:0] l1_mmu_valid, l1_mmu_mmio;
  logic [31:0]          l1_mmu_paddr [LSU_AGU_COUNT];
  logic [28:0]          l1_mmu_p1 [LSU_AGU_COUNT], l1_mmu_m1 [LSU_AGU_COUNT];
  logic [1:0]           l1_mmu_result [LSU_AGU_COUNT];
  logic [5:0]           l1_mmu_entry [LSU_AGU_COUNT];
  logic [NLD-1:0]       l1_pf_xq_v, l1_pf_xq_llc;
  logic [38:0]          l1_pf_xq_va [NLD];
  logic                 l1_dtlb_walk_v;
  logic [26:0]          l1_dtlb_walk_vpn;
  logic [NLD-1:0]       l1_ld_retry_busy, l1_spec_w;
  logic [255:0]         l1_stq_bloom_q;

  logic [NLD-1:0]       l1_ag_kill, l1_ag_bloom;
  logic [NRP-1:0]       l1_rp_kill;
  always_comb begin
    for (int k = 0; k < NLD; k++) begin
      l1_ag_kill[k]  = l1_flush || (l1_mispred && ttg_rob_younger(l1_ag[k].rob_idx, l1_ag[k].rob_flag,
                                                                   l1_dec_rob_idx, l1_dec_rob_flag));
      l1_ag_bloom[k] = l1_stq_bloom_q[l1_ag[k].vaddr[10:3]];
    end
    for (int r = 0; r < NRP; r++) begin
      l1_rp_kill[r]  = l1_flush || (l1_mispred && ttg_rob_younger(l1_rp_f[r].rob_idx, l1_rp_f[r].rob_flag,
                                                                   l1_dec_rob_idx, l1_dec_rob_flag));
    end
    for (int p = 0; p < LSU_AGU_COUNT; p++) begin
      l1_mmu_mmio[p] = is_mmio_paddr(l1_mmu_paddr[p]);
    end
  end

  // DUT lp_l1 + lp_l1b outputs
  logic [LSU_AGU_COUNT-1:0] dut_mreq_v, ref_mreq_v, dut_mreq_st, ref_mreq_st;
  logic [XLEN_BITS-1:0]     dut_mreq_va [LSU_AGU_COUNT], ref_mreq_va [LSU_AGU_COUNT];
  logic [5:0]               dut_mreq_idx [LSU_AGU_COUNT], ref_mreq_idx [LSU_AGU_COUNT];
  lp_l1in_t                 dut_l1 [NLD], ref_l1 [NLD];
  logic [NLD-1:0]           dut_l1_kill;
  lp_tl_t                   dut_tl_l [NLD], ref_tl_l [NLD];
  logic [1:0]               dut_l_tlb [NLD], ref_l_tlb [NLD];
  logic                     dut_l_hit [NLD], ref_l_hit [NLD], dut_l_mmio [NLD], ref_l_mmio [NLD];
  logic [31:0]              dut_l_pa [NLD], ref_l_pa [NLD];
  logic [28:0]              dut_l_p1 [NLD], ref_l_p1 [NLD], dut_l_m1 [NLD], ref_l_m1 [NLD];
  logic [NRP-1:0]           dut_rp_cons, ref_rp_cons;
  logic [NST-1:0]           dut_s1_v, ref_s1_v, dut_s1_rp, ref_s1_rp, dut_tls_miss, ref_tls_miss;
  logic [SQW-1:0]           dut_s1_stq [NST], ref_s1_stq [NST];
  lp_tl_t                   dut_tl_s [NST], ref_tl_s [NST];
  logic [28:0]              dut_tls_p1 [NST], ref_tls_p1 [NST], dut_tls_m1 [NST], ref_tls_m1 [NST];
  logic                     dut_srp_cons, ref_srp_cons, dut_pf_any, ref_pf_any;
  logic [2:0]               dut_pf_pop, ref_pf_pop;
  logic [NLD-1:0]           dut_pf_av, ref_pf_av, dut_pf_allc, ref_pf_allc;
  logic [25:0]              dut_pf_aline [NLD], ref_pf_aline [NLD];
  logic [1:0]               dut_pf_avc [NLD], ref_pf_avc [NLD];
  logic                     dut_pf_pset, ref_pf_pset;
  logic [26:0]              dut_pf_pvpn, ref_pf_pvpn;
  logic [NLD-1:0]           dut_launch_pre, ref_launch, dut_dcl_v, ref_dcl_v, dut_dcl_ok, ref_dcl_ok;
  logic [31:0]              dut_dcl_a [NLD], ref_dcl_a [NLD];
  logic [30:0]              dut_dcl_id [NLD], ref_dcl_id [NLD];
  lp_pl12_t                 dut_pl12_q [NLD], ref_pl12_q [NLD];

  lp_l1 u_dut_l1 (
    .ag(l1_ag), .ag_acc(l1_ag_acc), .ag_kill(l1_ag_kill), .ag_rq(l1_ag_rq), .ag_epoch(l1_ag_epoch),
    .ag_ss_v(l1_ag_ss_v), .ag_ssid(l1_ag_ssid), .ag_pc8(l1_ag_pc8), .ag_mdp(l1_ag_mdp),
    .sa(l1_sa), .sa_acc(l1_sa_acc),
    .rp_v(l1_rp_v), .rp_ldq(l1_rp_ldq), .rp_pipe(l1_rp_pipe), .rp_kill(l1_rp_kill), .rp_f(l1_rp_f),
    .srp_v(l1_srp_v), .srp_stq(l1_srp_stq), .srp_ok(l1_srp_ok), .srp_vaddr(l1_srp_vaddr),
    .mmu_valid(l1_mmu_valid), .mmu_paddr(l1_mmu_paddr), .mmu_paddr_p1(l1_mmu_p1), .mmu_paddr_m1(l1_mmu_m1),
    .mmu_mmio(l1_mmu_mmio), .mmu_result(l1_mmu_result), .mmu_entry(l1_mmu_entry),
    .mmu_req_valid(dut_mreq_v), .mmu_req_vaddr(dut_mreq_va), .mmu_req_idx(dut_mreq_idx), .mmu_req_st(dut_mreq_st),
    .l1(dut_l1), .l1_kill(dut_l1_kill), .tl_l(dut_tl_l), .l_tlb(dut_l_tlb), .l_hit(dut_l_hit),
    .l_paddr(dut_l_pa), .l_paddr_p1(dut_l_p1), .l_paddr_m1(dut_l_m1), .l_mmio(dut_l_mmio),
    .rp_cons(dut_rp_cons), .s1_v(dut_s1_v), .s1_replay(dut_s1_rp), .s1_stq(dut_s1_stq),
    .tl_s(dut_tl_s), .tl_s_p1(dut_tls_p1), .tl_s_m1(dut_tls_m1), .tl_s_miss(dut_tls_miss),
    .srp_cons(dut_srp_cons), .pf_any(dut_pf_any),
    .pf_xq_v(l1_pf_xq_v), .pf_xq_va(l1_pf_xq_va), .pf_xq_llc(l1_pf_xq_llc),
    .dtlb_walk_next_v(l1_dtlb_walk_v), .dtlb_walk_next_vpn(l1_dtlb_walk_vpn),
    .pf_xq_pop(dut_pf_pop), .pf_xans_v(dut_pf_av), .pf_xans_line(dut_pf_aline),
    .pf_xans_llc(dut_pf_allc), .pf_xans_vcolor(dut_pf_avc),
    .dtlb_pf_page_set(dut_pf_pset), .dtlb_pf_page_vpn(dut_pf_pvpn)
  );
  lp_l1b u_dut_l1b (
    .clk(clk), .l1(dut_l1), .l1_kill(dut_l1_kill), .ag_bloom(l1_ag_bloom),
    .l_hit(dut_l_hit), .l_mmio(dut_l_mmio), .l_paddr(dut_l_pa), .l_paddr_p1(dut_l_p1), .l_paddr_m1(dut_l_m1),
    .l_tlb(dut_l_tlb), .ld_retry_busy(l1_ld_retry_busy), .l1_spec_w(l1_spec_w),
    .l1_launch_pre(dut_launch_pre), .dcl_req_valid(dut_dcl_v), .dcl_req_tlb_ok(dut_dcl_ok),
    .dcl_req_addr(dut_dcl_a), .dcl_req_id_o(dut_dcl_id), .pl12_q(dut_pl12_q)
  );

  ref_lp_l1 u_ref_l1 (
    .ag(l1_ag), .ag_acc(l1_ag_acc), .ag_rq(l1_ag_rq), .ag_epoch(l1_ag_epoch),
    .ag_ss_v(l1_ag_ss_v), .ag_ssid(l1_ag_ssid), .ag_pc8(l1_ag_pc8), .ag_mdp(l1_ag_mdp),
    .sa(l1_sa), .sa_acc(l1_sa_acc),
    .rp_v(l1_rp_v), .rp_ldq(l1_rp_ldq), .rp_pipe(l1_rp_pipe), .rp_f(l1_rp_f),
    .srp_v(l1_srp_v), .srp_stq(l1_srp_stq), .srp_ok(l1_srp_ok), .srp_vaddr(l1_srp_vaddr),
    .mmu_valid(l1_mmu_valid), .mmu_paddr(l1_mmu_paddr), .mmu_paddr_p1(l1_mmu_p1), .mmu_paddr_m1(l1_mmu_m1),
    .mmu_result(l1_mmu_result), .mmu_entry(l1_mmu_entry),
    .mmu_req_valid(ref_mreq_v), .mmu_req_vaddr(ref_mreq_va), .mmu_req_idx(ref_mreq_idx), .mmu_req_st(ref_mreq_st),
    .l1(ref_l1), .tl_l(ref_tl_l), .l_tlb(ref_l_tlb), .l_hit(ref_l_hit),
    .l_paddr(ref_l_pa), .l_paddr_p1(ref_l_p1), .l_paddr_m1(ref_l_m1), .l_mmio(ref_l_mmio),
    .rp_cons(ref_rp_cons), .s1_v(ref_s1_v), .s1_replay(ref_s1_rp), .s1_stq(ref_s1_stq),
    .tl_s(ref_tl_s), .tl_s_p1(ref_tls_p1), .tl_s_m1(ref_tls_m1), .tl_s_miss(ref_tls_miss),
    .srp_cons(ref_srp_cons), .pf_any(ref_pf_any),
    .pf_xq_v(l1_pf_xq_v), .pf_xq_va(l1_pf_xq_va), .pf_xq_llc(l1_pf_xq_llc),
    .dtlb_walk_next_v(l1_dtlb_walk_v), .dtlb_walk_next_vpn(l1_dtlb_walk_vpn),
    .pf_xq_pop(ref_pf_pop), .pf_xans_v(ref_pf_av), .pf_xans_line(ref_pf_aline),
    .pf_xans_llc(ref_pf_allc), .pf_xans_vcolor(ref_pf_avc),
    .dtlb_pf_page_set(ref_pf_pset), .dtlb_pf_page_vpn(ref_pf_pvpn)
  );
  ref_lp_l1b u_ref_l1b (
    .clk(clk), .flush(l1_flush), .mispred(l1_mispred),
    .dec_rob_idx(l1_dec_rob_idx), .dec_rob_flag(l1_dec_rob_flag),
    .l1(ref_l1), .l_hit(ref_l_hit), .l_mmio(ref_l_mmio),
    .l_paddr(ref_l_pa), .l_paddr_p1(ref_l_p1), .l_paddr_m1(ref_l_m1),
    .l_tlb(ref_l_tlb), .ld_retry_busy(l1_ld_retry_busy), .stq_bloom_q(l1_stq_bloom_q),
    .l1_spec_w(l1_spec_w),
    .l1_launch(ref_launch), .dcl_req_valid(ref_dcl_v), .dcl_req_tlb_ok(ref_dcl_ok),
    .dcl_req_addr(ref_dcl_a), .dcl_req_id_o(ref_dcl_id), .pl12_q(ref_pl12_q)
  );

  // ===========================================================================
  // 2. lp_wb (DUT vs pre-W3D ref_lp_wb)
  // ===========================================================================
  logic                 wb_flush, wb_mispred, wb_rsv_valid;
  logic [NLD-1:0]       wb_wbd_v, wb_wbd_hasdata;
  logic [LQW-1:0]       wb_wbd_idx [NLD];
  logic [XLEN_BITS-1:0] wb_wbd_data [NLD];
  lp_ldq_t              wb_ldq_q [LQ];
  logic [XLEN_BITS-1:0] wb_ldq_res [LQ];
  logic [LQ-1:0]        wb_wbp_vec;
  lp_stq_t              wb_sq [SQ];
  logic [SQ-1:0]        wb_alive_w, wb_head_ge_q;
  logic [31:0]          wb_rsv_addr;

  logic [LQ-1:0]        dut_wb_go, ref_wb_go;
  logic [SQ-1:0]        dut_wb_go_s, ref_wb_go_s, dut_sc_go, ref_sc_go;
  logic [NWBP-1:0]      dut_wp_acc, ref_wp_acc;
  logic [LQ-1:0]        dut_wp_oh [NWBP], ref_wp_oh [NWBP];
  logic [NLD-1:0]       dut_wb_v, ref_wb_v, dut_wb_rf, ref_wb_rf, dut_wb_de, ref_wb_de;
  logic [NLD-1:0]       dut_wb_pfl, ref_wb_pfl, dut_wb_pfs, ref_wb_pfs, dut_wb_isw, ref_wb_isw, dut_wb_ish, ref_wb_ish;
  logic [XLEN_BITS-1:0] dut_wb_diag [NLD], ref_wb_diag [NLD], dut_wb_res [NLD], ref_wb_res [NLD];
  logic [PRFW-1:0]      dut_wb_dest [NLD], ref_wb_dest [NLD];
  logic [ROBW-1:0]      dut_wb_rob [NLD], ref_wb_rob [NLD];
  logic [NST-1:0]       dut_sta_v, ref_sta_v, dut_sta_rf, ref_sta_rf, dut_sta_pf, ref_sta_pf;
  logic [XLEN_BITS-1:0] dut_sta_va [NST], ref_sta_va [NST];
  logic [ROBW-1:0]      dut_sta_rob [NST], ref_sta_rob [NST];
  logic                 dut_lr1_v, ref_lr1_v, dut_lr1_rf, ref_lr1_rf, dut_sc_clr, ref_sc_clr;
  logic                 dut_lr2_v, ref_lr2_v, dut_lr2_rf, ref_lr2_rf;
  logic [31:0]          dut_lr1_a, ref_lr1_a, dut_lr2_a, ref_lr2_a;
  logic [ROBW-1:0]      dut_lr1_rob, ref_lr1_rob, dut_lr2_rob, ref_lr2_rob;

  lp_wb u_dut_wb (
    .clk(clk), .rst_n(rst_n), .flush(wb_flush), .mispred(wb_mispred),
    .wbd_v(wb_wbd_v), .wbd_idx(wb_wbd_idx), .wbd_hasdata(wb_wbd_hasdata), .wbd_data(wb_wbd_data),
    .ldq_q(wb_ldq_q), .ldq_res(wb_ldq_res), .wbp_vec(wb_wbp_vec),
    .sq(wb_sq), .alive_w(wb_alive_w), .head_ge_q(wb_head_ge_q),
    .rsv_valid(wb_rsv_valid), .rsv_addr(wb_rsv_addr),
    .wb_go(dut_wb_go), .wb_go_s(dut_wb_go_s), .sc_go(dut_sc_go),
    .wp_acc(dut_wp_acc), .wp_oh(dut_wp_oh),
    .wb_valid(dut_wb_v), .wb_diag(dut_wb_diag), .wb_result(dut_wb_res),
    .wb_dest(dut_wb_dest), .wb_rob(dut_wb_rob), .wb_rob_flag(dut_wb_rf),
    .wb_dest_en(dut_wb_de), .wb_pf_load(dut_wb_pfl), .wb_pf_store(dut_wb_pfs), .wb_isw(dut_wb_isw), .wb_ish(dut_wb_ish),
    .sta_valid(dut_sta_v), .sta_vaddr(dut_sta_va), .sta_rob(dut_sta_rob),
    .sta_rob_flag(dut_sta_rf), .sta_pf(dut_sta_pf),
    .lr1_v(dut_lr1_v), .lr1_addr(dut_lr1_a), .lr1_rob_idx(dut_lr1_rob), .lr1_rob_flag(dut_lr1_rf),
    .sc_clr(dut_sc_clr),
    .lr2_v(dut_lr2_v), .lr2_addr(dut_lr2_a), .lr2_rob_idx(dut_lr2_rob), .lr2_rob_flag(dut_lr2_rf)
  );
  ref_lp_wb u_ref_wb (
    .clk(clk), .rst_n(rst_n), .flush(wb_flush), .mispred(wb_mispred),
    .wbd_v(wb_wbd_v), .wbd_idx(wb_wbd_idx), .wbd_hasdata(wb_wbd_hasdata), .wbd_data(wb_wbd_data),
    .ldq_q(wb_ldq_q), .ldq_res(wb_ldq_res), .wbp_vec(wb_wbp_vec),
    .sq(wb_sq), .alive_w(wb_alive_w), .head_ge_q(wb_head_ge_q),
    .rsv_valid(wb_rsv_valid), .rsv_addr(wb_rsv_addr),
    .wb_go(ref_wb_go), .wb_go_s(ref_wb_go_s), .sc_go(ref_sc_go),
    .wp_acc(ref_wp_acc), .wp_oh(ref_wp_oh),
    .wb_valid(ref_wb_v), .wb_diag(ref_wb_diag), .wb_result(ref_wb_res),
    .wb_dest(ref_wb_dest), .wb_rob(ref_wb_rob), .wb_rob_flag(ref_wb_rf),
    .wb_dest_en(ref_wb_de), .wb_pf_load(ref_wb_pfl), .wb_pf_store(ref_wb_pfs), .wb_isw(ref_wb_isw), .wb_ish(ref_wb_ish),
    .sta_valid(ref_sta_v), .sta_vaddr(ref_sta_va), .sta_rob(ref_sta_rob),
    .sta_rob_flag(ref_sta_rf), .sta_pf(ref_sta_pf),
    .lr1_v(ref_lr1_v), .lr1_addr(ref_lr1_a), .lr1_rob_idx(ref_lr1_rob), .lr1_rob_flag(ref_lr1_rf),
    .sc_clr(ref_sc_clr),
    .lr2_v(ref_lr2_v), .lr2_addr(ref_lr2_a), .lr2_rob_idx(ref_lr2_rob), .lr2_rob_flag(ref_lr2_rf)
  );

  // ===========================================================================
  // 3. div_core (STRUCT=0 vs STRUCT=1 vs golden RV64 div/rem + latency)
  // ===========================================================================
  logic                 div_accept, div_run, div_is_word;
  logic [1:0]           div_func3;
  logic [XLEN_BITS-1:0] div_a, div_b;
  logic [5:0]           div_lat_beh, div_lat_str;
  logic [XLEN_BITS-1:0] div_res_beh, div_res_str;

  div_core #(.STRUCT(1'b0)) u_div_beh (
    .clk(clk), .rst_n(rst_n), .accept(div_accept), .run(div_run),
    .func3(div_func3), .is_word(div_is_word), .src1_rdata(div_a), .src2_rdata(div_b),
    .lat_m1(div_lat_beh), .result(div_res_beh)
  );
  div_core #(.STRUCT(1'b1)) u_div_str (
    .clk(clk), .rst_n(rst_n), .accept(div_accept), .run(div_run),
    .func3(div_func3), .is_word(div_is_word), .src1_rdata(div_a), .src2_rdata(div_b),
    .lat_m1(div_lat_str), .result(div_res_str)
  );

  // ===========================================================================
  // 4. mul_core (STRUCT=0 vs STRUCT=1 vs golden 128-bit mul + clmul)
  // ===========================================================================
  logic [1:0]           mul_func3;
  logic                 mul_is_word, mul_is_clmul;
  logic [XLEN_BITS-1:0] mul_a, mul_b;
  logic [XLEN_BITS-1:0] mul_res_beh, mul_res_str;

  mul_core #(.STRUCT(1'b0)) u_mul_beh (
    .clk(clk), .func3(mul_func3), .is_word(mul_is_word), .is_clmul(mul_is_clmul),
    .src1_rdata(mul_a), .src2_rdata(mul_b), .result(mul_res_beh)
  );
  mul_core #(.STRUCT(1'b1)) u_mul_str (
    .clk(clk), .func3(mul_func3), .is_word(mul_is_word), .is_clmul(mul_is_clmul),
    .src1_rdata(mul_a), .src2_rdata(mul_b), .result(mul_res_str)
  );

  // ===========================================================================
  // Golden reference functions for DIV and MUL/CLMUL
  // ===========================================================================
  function automatic logic [63:0] golden_div(
    input logic [1:0] f3, input logic iw, input logic [63:0] a, input logic [63:0] b
  );
    if (iw) begin
      logic signed [31:0] sa, sb, sq, sr;
      logic [31:0]        ua, ub, uq, ur;
      sa = $signed(a[31:0]); sb = $signed(b[31:0]);
      ua = a[31:0];          ub = b[31:0];
      case (f3)
        2'd0: begin
          if (sb == 32'sd0)                          sq = -32'sd1;
          else if (sa == 32'sh8000_0000 && sb == -32'sd1) sq = 32'sh8000_0000;
          else                                       sq = sa / sb;
          return {{32{sq[31]}}, sq};
        end
        2'd1: begin
          uq = (ub == 32'd0) ? 32'hFFFF_FFFF : (ua / ub);
          return {{32{uq[31]}}, uq};
        end
        2'd2: begin
          if (sb == 32'sd0)                          sr = sa;
          else if (sa == 32'sh8000_0000 && sb == -32'sd1) sr = 32'sd0;
          else                                       sr = sa % sb;
          return {{32{sr[31]}}, sr};
        end
        default: begin
          ur = (ub == 32'd0) ? ua : (ua % ub);
          return {{32{ur[31]}}, ur};
        end
      endcase
    end else begin
      logic signed [63:0] sa, sb, sq, sr;
      sa = $signed(a); sb = $signed(b);
      case (f3)
        2'd0: begin
          if (sb == 64'sd0)                                      return 64'hFFFF_FFFF_FFFF_FFFF;
          else if (sa == 64'sh8000_0000_0000_0000 && sb == -64'sd1) return 64'h8000_0000_0000_0000;
          else                                                   return sa / sb;
        end
        2'd1: return (b == 64'd0) ? 64'hFFFF_FFFF_FFFF_FFFF : (a / b);
        2'd2: begin
          if (sb == 64'sd0)                                      return a;
          else if (sa == 64'sh8000_0000_0000_0000 && sb == -64'sd1) return 64'd0;
          else                                                   return sa % sb;
        end
        default: return (b == 64'd0) ? a : (a % b);
      endcase
    end
  endfunction

  function automatic logic [5:0] golden_div_lat_m1(
    input logic [1:0] f3, input logic iw, input logic [63:0] a, input logic [63:0] b
  );
    logic        is_s, an, bn;
    logic [63:0] am, bm;
    logic [6:0]  lza, lzb;
    logic [5:0]  diff, iters;
    is_s = !f3[0];
    an   = is_s && (iw ? a[31] : a[63]);
    bn   = is_s && (iw ? b[31] : b[63]);
    am   = iw ? {32'd0, an ? (32'd0 - a[31:0]) : a[31:0]} : (an ? (64'd0 - a) : a);
    bm   = iw ? {32'd0, bn ? (32'd0 - b[31:0]) : b[31:0]} : (bn ? (64'd0 - b) : b);
    if (bm == 64'd0 || am < bm) return 6'd2;
    lza   = clz64(am);
    lzb   = clz64(bm);
    diff  = 6'(lzb - lza);
    iters = {1'b0, diff[5:1]} + 6'd1;
    return (iters == 6'd1) ? 6'd2 : iters;
  endfunction

  function automatic logic [63:0] golden_mul(
    input logic [1:0] f3, input logic iw, input logic ic, input logic [63:0] a, input logic [63:0] b
  );
    if (ic) begin
      logic [127:0] p;
      p = '0;
      for (int i = 0; i < 64; i++) begin
        if (b[i]) p ^= ({64'd0, a} << i);
      end
      case (f3)
        2'd1:    return p[63:0];    // clmul
        2'd2:    return p[126:63];  // clmulr
        default: return p[127:64];  // clmulh
      endcase
    end else begin
      logic signed [127:0] sa, sb, prod;
      sa = (f3 == 2'd1 || f3 == 2'd2) ? {{64{a[63]}}, a} : {64'd0, a};
      sb = (f3 == 2'd1)               ? {{64{b[63]}}, b} : {64'd0, b};
      prod = sa * sb;
      if (iw) return {{32{prod[31]}}, prod[31:0]};
      return (f3 == 2'd0) ? prod[63:0] : prod[127:64];
    end
  endfunction

  // Deterministic PRNG
  logic [63:0] rng = 64'h3D10_A55A_C0DE_BEEF;
  function automatic logic [63:0] next_rng();
    logic [63:0] x;
    x = rng;
    x ^= x >> 12;
    x ^= x << 25;
    x ^= x >> 27;
    rng = x;
    return x * 64'h2545_F491_4F6C_DD1D;
  endfunction

  task automatic run_div_case(input string tag, input logic [1:0] f3, input logic iw,
                              input logic [63:0] a, input logic [63:0] b);
    logic [5:0]  exp_lm1;
    logic [63:0] exp_res;
    exp_lm1 = golden_div_lat_m1(f3, iw, a, b);
    exp_res = golden_div(f3, iw, a, b);

    @(negedge clk);
    div_accept  = 1'b1;
    div_run     = 1'b0;
    div_func3   = f3;
    div_is_word = iw;
    div_a       = a;
    div_b       = b;
    #1;
    if (div_lat_beh !== exp_lm1 || div_lat_str !== exp_lm1) begin
      $display("FAIL div_core [%s] lat_m1 mismatch: f3=%0d iw=%b a=%h b=%h beh=%0d str=%0d exp=%0d",
               tag, f3, iw, a, b, div_lat_beh, div_lat_str, exp_lm1);
      $fatal(1);
    end
    @(posedge clk);

    // Run for exp_lm1 rising edges with run=1 (matching exu_iter_ctl: cnt_q=lat_m1..1), then check at cnt_q==0
    for (int step = 0; step < int'(exp_lm1); step++) begin
      @(negedge clk);
      div_accept = 1'b0;
      div_run    = 1'b1;
      @(posedge clk);
    end
    @(negedge clk);
    div_accept = 1'b0;
    div_run    = 1'b0;
    #1;
    if (div_res_beh !== exp_res || div_res_str !== exp_res) begin
      $display("FAIL div_core [%s] result mismatch: f3=%0d iw=%b a=%h b=%h lm1=%0d beh=%h str=%h exp=%h",
               tag, f3, iw, a, b, exp_lm1, div_res_beh, div_res_str, exp_res);
      $fatal(1);
    end
  endtask

  task automatic clear_lsu();
    l1_flush = 1'b0; l1_mispred = 1'b0; l1_dec_rob_idx = '0; l1_dec_rob_flag = 1'b0;
    l1_ag_acc = '0; l1_ag_ss_v = '0; l1_sa_acc = '0;
    l1_rp_v = '0; l1_rp_pipe = '0; l1_srp_v = 1'b0; l1_srp_ok = 1'b0; l1_srp_stq = '0; l1_srp_vaddr = '0;
    l1_mmu_valid = '0; l1_pf_xq_v = '0; l1_pf_xq_llc = '0; l1_dtlb_walk_v = 1'b0; l1_dtlb_walk_vpn = '0;
    l1_ld_retry_busy = '0; l1_spec_w = '0; l1_stq_bloom_q = '0;
    for (int k = 0; k < NLD; k++) begin
      l1_ag[k] = '0; l1_ag_rq[k] = '0; l1_ag_epoch[k] = '0; l1_ag_ssid[k] = '0;
      l1_ag_pc8[k] = '0; l1_ag_mdp[k] = '0; l1_pf_xq_va[k] = '0;
    end
    for (int k = 0; k < NST; k++) l1_sa[k] = '0;
    for (int r = 0; r < NRP; r++) begin l1_rp_ldq[r] = '0; l1_rp_f[r] = '0; end
    for (int p = 0; p < LSU_AGU_COUNT; p++) begin
      l1_mmu_paddr[p] = '0; l1_mmu_p1[p] = '0; l1_mmu_m1[p] = '0;
      l1_mmu_result[p] = '0; l1_mmu_entry[p] = '0;
    end

    wb_flush = 1'b0; wb_mispred = 1'b0; wb_rsv_valid = 1'b0; wb_rsv_addr = '0;
    wb_wbd_v = '0; wb_wbd_hasdata = '0; wb_wbp_vec = '0; wb_alive_w = '0; wb_head_ge_q = '1;
    for (int p = 0; p < NLD; p++) begin wb_wbd_idx[p] = '0; wb_wbd_data[p] = '0; end
    for (int i = 0; i < LQ; i++) begin wb_ldq_q[i] = '0; wb_ldq_res[i] = '0; end
    for (int j = 0; j < SQ; j++) wb_sq[j] = '0;

    div_accept = 1'b0; div_run = 1'b0; div_func3 = '0; div_is_word = 1'b0; div_a = '0; div_b = '0;
    mul_func3 = '0; mul_is_word = 1'b0; mul_is_clmul = 1'b0; mul_a = '0; mul_b = '0;
  endtask

  int l1_replays = 0, l1_blooms = 0, wb_wbp_hits = 0, wb_sc_hits = 0, div_tests = 0, mul_tests = 0;

  initial begin
    clear_lsu();
    rst_n = 1'b0;
    repeat (4) @(posedge clk);
    @(negedge clk);
    rst_n = 1'b1;

    // =========================================================================
    // Phase A: Directed & Randomized Equivalence for div_core (W16a, 1x Radix-4)
    // =========================================================================
    // Directed edge cases
    for (int f3 = 0; f3 < 4; f3++) begin
      for (int iw = 0; iw < 2; iw++) begin
        run_div_case("div_by_0",     f3[1:0], iw[0], 64'h1234_5678_9ABC_DEF0, 64'd0);
        run_div_case("zero_by_0",    f3[1:0], iw[0], 64'd0,                   64'd0);
        run_div_case("int64_min_m1", f3[1:0], iw[0], 64'h8000_0000_0000_0000, 64'hFFFF_FFFF_FFFF_FFFF);
        run_div_case("int32_min_m1", f3[1:0], iw[0], 64'hFFFF_FFFF_8000_0000, 64'hFFFF_FFFF_FFFF_FFFF);
        run_div_case("max_by_1",     f3[1:0], iw[0], 64'hFFFF_FFFF_FFFF_FFFF, 64'd1);
        run_div_case("max_by_2",     f3[1:0], iw[0], 64'hFFFF_FFFF_FFFF_FFFF, 64'd2);
        run_div_case("max_by_3",     f3[1:0], iw[0], 64'hFFFF_FFFF_FFFF_FFFF, 64'd3);
        run_div_case("equal",        f3[1:0], iw[0], 64'h7FFF_FFFF_FFFF_FFFF, 64'h7FFF_FFFF_FFFF_FFFF);
        run_div_case("a_lt_b",       f3[1:0], iw[0], 64'h0000_0000_0000_0005, 64'h0000_0000_0000_0006);
        div_tests += 9;
      end
    end
    // Sweep every exact diff = 0..63 (covering iters = 1..32, lat_m1 = 2..32)
    for (int d = 0; d < 64; d++) begin
      logic [63:0] va, vb;
      va = (64'd1 << d) | (next_rng() & ((64'd1 << d) - 64'd1));
      vb = 64'd1;
      run_div_case("diff_sweep_u", 2'd1, 1'b0, va, vb);
      run_div_case("diff_sweep_r", 2'd3, 1'b0, va, 64'd3);
      run_div_case("diff_sweep_s", 2'd0, 1'b0, -va, 64'd3);
      div_tests += 3;
    end
    // 3,000 random DIV operations with varied bit-widths
    for (int i = 0; i < 3000; i++) begin
      logic [63:0] r0, r1, r2, va, vb;
      int sh_a, sh_b;
      r0 = next_rng(); r1 = next_rng(); r2 = next_rng();
      sh_a = int'(r0[5:0]);
      sh_b = int'(r0[11:6]);
      va = r1 >> sh_a;
      vb = r2 >> sh_b;
      if (r0[12]) va = -va;
      if (r0[13]) vb = -vb;
      run_div_case("div_rand", r0[15:14], r0[16], va, vb);
      div_tests++;
    end
    $display("  [div_core] PASS %0d directed + diff-sweep + random ops (STRUCT=0 == STRUCT=1 == golden)", div_tests);

    // =========================================================================
    // Phase B: Directed Carry-Chain & Randomized Equivalence for mul_core (W16d)
    // =========================================================================
    begin
      logic [63:0] exp_pipe [3];
      logic        v_pipe [3];
      logic [63:0] corners [12];
      corners[0]  = 64'h0000_0000_0000_0000;
      corners[1]  = 64'h0000_0000_0000_0001;
      corners[2]  = 64'hFFFF_FFFF_FFFF_FFFF;
      corners[3]  = 64'h8000_0000_0000_0000;
      corners[4]  = 64'h7FFF_FFFF_FFFF_FFFF;
      corners[5]  = 64'h0000_FFFF_FFFF_FFFF;
      corners[6]  = 64'hFFFF_0000_FFFF_0001;
      corners[7]  = 64'h0001_0001_0001_0001;
      corners[8]  = 64'hFFFF_FFFF_0000_0001;
      corners[9]  = 64'h8000_0000_8000_0000;
      corners[10] = 64'h5555_5555_5555_5555;
      corners[11] = 64'hAAAA_AAAA_AAAA_AAAA;
      v_pipe[0] = 1'b0; v_pipe[1] = 1'b0; v_pipe[2] = 1'b0;
      exp_pipe[0] = '0; exp_pipe[1] = '0; exp_pipe[2] = '0;

      // Exhaustive 12x12 corner matrix across all func3/word/clmul + 50,000 random vectors
      for (int idx = 0; idx < (12 * 12 * 8) + 50000 + 3; idx++) begin
        logic [1:0]  f3;
        logic        iw, ic;
        logic [63:0] va, vb;
        if (idx < 12 * 12 * 8) begin
          int ci, cj, cm;
          ci = (idx / (12 * 8)) % 12;
          cj = (idx / 8) % 12;
          cm = idx % 8;
          va = corners[ci];
          vb = corners[cj];
          if (cm < 4) begin
            f3 = cm[1:0]; iw = 1'b0; ic = 1'b0;
          end else if (cm == 4) begin
            f3 = 2'd0; iw = 1'b1; ic = 1'b0;
          end else begin
            f3 = 2'(cm - 4); iw = 1'b0; ic = 1'b1; // clmul/clmulr/clmulh (f3=1,2,3)
          end
        end else begin
          logic [63:0] rm;
          rm = next_rng();
          va = next_rng();
          vb = next_rng();
          ic = (rm[3:0] == 4'd0);
          iw = !ic && (rm[4]);
          f3 = ic ? ((rm[6:5] == 2'd0) ? 2'd1 : rm[6:5]) : (iw ? 2'd0 : rm[6:5]);
        end

        @(negedge clk);
        mul_func3    = f3;
        mul_is_word  = iw;
        mul_is_clmul = ic;
        mul_a        = va;
        mul_b        = vb;
        #1;
        if (v_pipe[1]) begin
          if (mul_res_beh !== exp_pipe[1] || mul_res_str !== exp_pipe[1]) begin
            $display("FAIL mul_core idx=%0d mismatch: beh=%h str=%h exp=%h",
                     idx, mul_res_beh, mul_res_str, exp_pipe[1]);
            $fatal(1);
          end
          mul_tests++;
        end
        v_pipe[1]   = v_pipe[0];   exp_pipe[1] = exp_pipe[0];
        v_pipe[0]   = 1'b1;        exp_pipe[0] = golden_mul(f3, iw, ic, va, vb);
        @(posedge clk);
      end
    end
    $display("  [mul_core] PASS %0d corner + random ops (STRUCT=1 8x16 KS == STRUCT=0 == golden)", mul_tests);

    // =========================================================================
    // Phase C: 100,000-cycle Side-by-Side 0-Cycle Equivalence for lp_l1+lp_l1b & lp_wb
    // =========================================================================
    for (int cyc = 0; cyc < NVEC; cyc++) begin
      logic [63:0] r0, r1, r2, r3;
      r0 = next_rng(); r1 = next_rng(); r2 = next_rng(); r3 = next_rng();

      @(negedge clk);
      // --- 1. Drive lp_l1 + lp_l1b ---
      l1_flush        = (r0[4:0] == 5'd0);
      l1_mispred      = (r0[8:5] == 4'd0);
      l1_dec_rob_idx  = r0[16:9];
      l1_dec_rob_flag = r0[17];
      l1_ag_acc       = r0[21:18];
      l1_ag_ss_v      = r0[25:22];
      l1_sa_acc       = r0[27:26];
      l1_rp_v         = r0[31:28];
      l1_rp_pipe      = r0[35:32];
      l1_srp_v        = r0[36];
      l1_srp_ok       = r0[37];
      l1_srp_stq      = r0[43:38];
      l1_srp_vaddr    = {24'd0, r0[63:44], 20'h01234};
      l1_mmu_valid    = r1[LSU_AGU_COUNT-1:0];
      l1_pf_xq_v      = r1[11:8];
      l1_pf_xq_llc    = r1[15:12];
      l1_dtlb_walk_v  = r1[16];
      l1_dtlb_walk_vpn = r1[43:17];
      l1_ld_retry_busy = r1[47:44];
      l1_spec_w       = r1[51:48];
      l1_stq_bloom_q  = {next_rng(), next_rng(), next_rng(), next_rng()};

      for (int k = 0; k < NLD; k++) begin
        logic [63:0] ra;
        ra = next_rng();
        l1_ag[k]          = '0;
        l1_ag[k].v        = ra[0];
        l1_ag[k].occ      = ra[0] || ra[60];
        l1_ag_acc[k]      = l1_ag[k].v && r0[18+k];
        l1_ag[k].ldq      = ra[6:1];
        l1_ag[k].rob_idx  = ra[14:7];
        l1_ag[k].rob_flag = ra[15];
        l1_ag[k].vaddr    = {25'd0, ra[54:16]};
        l1_ag[k].func3    = ra[57:55];
        l1_ag[k].dest     = ra[52 +: PRFW];
        l1_ag[k].snap_idx = ra[45:40];
        l1_ag[k].snap_flag = ra[46];
        l1_ag[k].lr       = (ra[63:61] == 3'd0);
        l1_ag_rq[k]       = LQW'(ra[5:1]);
        l1_ag_epoch[k]    = ra[13:10];
        l1_ag_ssid[k]     = ra[18:14];
        l1_ag_pc8[k]      = ra[26:19];
        l1_ag_mdp[k]      = ra[27+MDPW-1:27];
        l1_pf_xq_va[k]    = ra[38:0];
      end
      for (int k = 0; k < NST; k++) begin
        logic [63:0] rs;
        rs = next_rng();
        l1_sa[k]       = '0;
        l1_sa[k].v     = rs[0];
        l1_sa[k].occ   = rs[0] || rs[46];
        l1_sa_acc[k]   = l1_sa[k].v && r0[26+k];
        l1_sa[k].stq   = rs[6:1];
        l1_sa[k].vaddr = {25'd0, rs[45:7]};
      end
      for (int r = 0; r < NRP; r++) begin
        logic [63:0] rr;
        rr = next_rng();
        l1_rp_ldq[r]         = LQW'((r * 6) + int'(rr[1:0]));
        l1_rp_f[r]           = '0;
        l1_rp_f[r].rob_idx   = rr[9:2];
        l1_rp_f[r].rob_flag  = rr[10];
        l1_rp_f[r].vaddr     = {25'd0, rr[49:11]};
        l1_rp_f[r].func3     = rr[52:50];
        l1_rp_f[r].dest_preg = rr[53+PRFW-1:53];
        l1_rp_f[r].no_l1_spec = rr[61];
        l1_rp_f[r].lrsc      = rr[62];
        l1_rp_f[r].pa_v      = rr[63];
        l1_rp_f[r].paddr     = {rr[31:28], rr[27:0]};
        l1_rp_f[r].mmio      = is_mmio_paddr(l1_rp_f[r].paddr);
        l1_rp_f[r].epoch     = rr[14:11];
        l1_rp_f[r].snap_idx  = rr[20:15];
        l1_rp_f[r].snap_flag = rr[21];
        l1_rp_f[r].ss_v      = rr[22];
        l1_rp_f[r].ssid      = rr[27:23];
        l1_rp_f[r].mdp       = rr[36+MDPW-1:36];
        l1_rp_f[r].rawq_v    = rr[45];
        l1_rp_f[r].rawq_idx  = rr[51:46];
      end
      for (int p = 0; p < LSU_AGU_COUNT; p++) begin
        logic [63:0] rm;
        rm = next_rng();
        // Mix cacheable (0x4xxx / 0x8xxx..0xFxxx) and MMIO (0x0xxx..0x3xxx, 0x5xxx..0x7xxx) physical addresses
        l1_mmu_paddr[p]  = {rm[3:0], rm[31:4]};
        l1_mmu_p1[p]     = l1_mmu_paddr[p][31:3] + 29'd1;
        l1_mmu_m1[p]     = l1_mmu_paddr[p][31:3] - 29'd1;
        l1_mmu_result[p] = (rm[33:32] == 2'd3) ? RES_HIT : rm[33:32];
        l1_mmu_entry[p]  = rm[39:34];
      end

      // --- 2. Drive lp_wb ---
      wb_flush     = (r2[4:0] == 5'd0);
      wb_mispred   = (r2[8:5] == 4'd0);
      wb_rsv_valid = r2[9];
      wb_rsv_addr  = {20'h80000, r2[21:10]};
      wb_wbd_v     = r2[25:22];
      wb_wbd_hasdata = r2[29:26];
      wb_wbp_vec   = next_rng()[LQ-1:0] & next_rng()[LQ-1:0]; // rich sparse & dense WBP patterns across all 4 banks
      if (cyc % 16 == 0) wb_wbp_vec = next_rng()[LQ-1:0];      // dense burst
      wb_alive_w   = next_rng();
      begin
        int hi;
        hi = int'(r2[35:30]);
        for (int j = 0; j < SQ; j++) wb_head_ge_q[j] = (j >= hi);
      end
      for (int p = 0; p < NLD; p++) begin
        wb_wbd_idx[p]  = LQW'((p * 6 + int'(r2[38 + p*2 +: 2])) % LQ);
        wb_wbd_data[p] = next_rng();
      end
      for (int i = 0; i < LQ; i++) begin
        logic [63:0] rl;
        rl = next_rng();
        wb_ldq_q[i]          = '0;
        wb_ldq_q[i].vaddr    = {25'd0, rl[38:0]};
        wb_ldq_q[i].paddr    = {4'h8, rl[27:0]};
        wb_ldq_q[i].dest_preg = rl[39+PRFW-1:39];
        wb_ldq_q[i].rob_idx  = rl[55:48];
        wb_ldq_q[i].rob_flag = rl[56];
        wb_ldq_q[i].res_raw  = rl[57];
        wb_ldq_q[i].rwait    = rl[31:29];
        wb_ldq_q[i].pf       = (rl[59:58] == 2'd0);
        wb_ldq_q[i].func3    = rl[62:60];
        wb_ldq_q[i].lrsc     = (rl[63] && (rl[59:58] == 2'd1));
        wb_ldq_res[i]        = next_rng();
      end
      for (int j = 0; j < SQ; j++) begin
        logic [63:0] rq;
        rq = next_rng();
        wb_sq[j]          = '0;
        wb_sq[j].wbp      = (rq[2:0] == 3'd0);
        wb_sq[j].lrsc     = (rq[4:3] == 2'd0);
        wb_sq[j].pf       = (rq[6:5] == 2'd0);
        wb_sq[j].vaddr    = {25'd0, rq[45:7]};
        wb_sq[j].paddr    = {20'h80000, rq[18:7]};
        wb_sq[j].dest_preg = rq[46+PRFW-1:46];
        wb_sq[j].rob_idx  = rq[54:47];
        wb_sq[j].rob_flag = rq[55];
      end

      #1;
      // --- Check lp_l1 + lp_l1b combinational outputs ---
      if (dut_rp_cons != '0) l1_replays++;
      if ((dut_dcl_v != '0) || (l1_ag_bloom != '0)) l1_blooms++;
      if (dut_mreq_v !== ref_mreq_v || dut_mreq_st !== ref_mreq_st ||
          dut_rp_cons !== ref_rp_cons || dut_s1_v !== ref_s1_v || dut_s1_rp !== ref_s1_rp ||
          dut_tls_miss !== ref_tls_miss || dut_srp_cons !== ref_srp_cons || dut_pf_any !== ref_pf_any ||
          dut_pf_pop !== ref_pf_pop || dut_pf_av !== ref_pf_av || dut_pf_allc !== ref_pf_allc ||
          dut_pf_pset !== ref_pf_pset || (ref_pf_pset && dut_pf_pvpn !== ref_pf_pvpn)) begin
        $display("FAIL cyc=%0d lp_l1 scalar/vec mismatch: mreq_v=%b/%b rp_cons=%b/%b s1_v=%b/%b pf_any=%b/%b",
                 cyc, dut_mreq_v, ref_mreq_v, dut_rp_cons, ref_rp_cons, dut_s1_v, ref_s1_v, dut_pf_any, ref_pf_any);
        $fatal(1);
      end
      for (int p = 0; p < LSU_AGU_COUNT; p++) begin
        if (dut_mreq_v[p] && (dut_mreq_va[p] !== ref_mreq_va[p] || dut_mreq_idx[p] !== ref_mreq_idx[p])) begin
          $display("FAIL cyc=%0d lp_l1 mreq[%0d] mismatch", cyc, p);
          $fatal(1);
        end
      end
      for (int k = 0; k < NLD; k++) begin
        if ($bits(lp_l1in_t)'(dut_l1[k]) !== $bits(lp_l1in_t)'(ref_l1[k]) ||
            $bits(lp_tl_t)'(dut_tl_l[k]) !== $bits(lp_tl_t)'(ref_tl_l[k]) ||
            dut_l_tlb[k] !== ref_l_tlb[k] || dut_l_hit[k] !== ref_l_hit[k] ||
            dut_l_mmio[k] !== ref_l_mmio[k] || dut_l_pa[k] !== ref_l_pa[k] ||
            dut_l_p1[k] !== ref_l_p1[k] || dut_l_m1[k] !== ref_l_m1[k] ||
            dut_pf_aline[k] !== ref_pf_aline[k] || dut_pf_avc[k] !== ref_pf_avc[k]) begin
          $display("FAIL cyc=%0d lp_l1 slot[%0d] mismatch: l1_v=%b/%b hit=%b/%b mmio=%b/%b tlb=%0d/%0d",
                   cyc, k, dut_l1[k].v, ref_l1[k].v, dut_l_hit[k], ref_l_hit[k],
                   dut_l_mmio[k], ref_l_mmio[k], dut_l_tlb[k], ref_l_tlb[k]);
          $fatal(1);
        end
      end
      for (int k = 0; k < NST; k++) begin
        if (dut_s1_stq[k] !== ref_s1_stq[k] || $bits(lp_tl_t)'(dut_tl_s[k]) !== $bits(lp_tl_t)'(ref_tl_s[k]) ||
            dut_tls_p1[k] !== ref_tls_p1[k] || dut_tls_m1[k] !== ref_tls_m1[k]) begin
          $display("FAIL cyc=%0d lp_l1 STA[%0d] mismatch", cyc, k);
          $fatal(1);
        end
      end
      if ((dut_launch_pre & dut_dcl_ok) !== ref_launch ||
          dut_dcl_v !== ref_dcl_v || dut_dcl_ok !== ref_dcl_ok) begin
        $display("FAIL cyc=%0d lp_l1b launch/dcl mismatch: launch=%b/%b dcl_v=%b/%b dcl_ok=%b/%b",
                 cyc, (dut_launch_pre & dut_dcl_ok), ref_launch, dut_dcl_v, ref_dcl_v, dut_dcl_ok, ref_dcl_ok);
        $fatal(1);
      end
      for (int k = 0; k < NLD; k++) begin
        if (dut_dcl_a[k] !== ref_dcl_a[k] || dut_dcl_id[k] !== ref_dcl_id[k]) begin
          $display("FAIL cyc=%0d lp_l1b dcl[%0d] addr/id mismatch", cyc, k);
          $fatal(1);
        end
      end

      // --- Check lp_wb combinational outputs ---
      if (dut_wp_acc != '0) wb_wbp_hits++;
      if (dut_sc_go != '0)  wb_sc_hits++;
      if (dut_wb_go !== ref_wb_go || dut_wb_go_s !== ref_wb_go_s || dut_sc_go !== ref_sc_go ||
          dut_wp_acc !== ref_wp_acc || dut_wb_v !== ref_wb_v || dut_wb_rf !== ref_wb_rf ||
          dut_wb_de !== ref_wb_de || dut_wb_pfl !== ref_wb_pfl || dut_wb_pfs !== ref_wb_pfs ||
          dut_wb_isw !== ref_wb_isw || dut_wb_ish !== ref_wb_ish || dut_sta_v !== ref_sta_v || dut_sta_rf !== ref_sta_rf ||
          dut_sta_pf !== ref_sta_pf || dut_lr1_v !== ref_lr1_v || dut_lr1_a !== ref_lr1_a ||
          dut_lr1_rob !== ref_lr1_rob || dut_lr1_rf !== ref_lr1_rf || dut_sc_clr !== ref_sc_clr ||
          dut_lr2_v !== ref_lr2_v || dut_lr2_a !== ref_lr2_a ||
          dut_lr2_rob !== ref_lr2_rob || dut_lr2_rf !== ref_lr2_rf) begin
        $display("FAIL cyc=%0d lp_wb vec/ctrl mismatch: wb_go=%h/%h wb_v=%b/%b wp_acc=%b/%b sc_go=%h/%h",
                 cyc, dut_wb_go, ref_wb_go, dut_wb_v, ref_wb_v, dut_wp_acc, ref_wp_acc, dut_sc_go, ref_sc_go);
        $fatal(1);
      end
      for (int w = 0; w < NWBP; w++) begin
        if (dut_wp_oh[w] !== ref_wp_oh[w]) begin
          $display("FAIL cyc=%0d lp_wb wp_oh[%0d] mismatch: %h vs %h", cyc, w, dut_wp_oh[w], ref_wp_oh[w]);
          $fatal(1);
        end
      end
      for (int p = 0; p < NLD; p++) begin
        if (dut_wb_v[p] && (dut_wb_diag[p] !== ref_wb_diag[p] || dut_wb_res[p] !== ref_wb_res[p] ||
                            dut_wb_dest[p] !== ref_wb_dest[p] || dut_wb_rob[p] !== ref_wb_rob[p])) begin
          $display("FAIL cyc=%0d lp_wb port[%0d] payload mismatch: res=%h/%h dest=%0d/%0d rob=%0d/%0d diag=%h/%h",
                   cyc, p, dut_wb_res[p], ref_wb_res[p], dut_wb_dest[p], ref_wb_dest[p],
                   dut_wb_rob[p], ref_wb_rob[p], dut_wb_diag[p], ref_wb_diag[p]);
          $fatal(1);
        end
      end
      for (int k = 0; k < NST; k++) begin
        if (dut_sta_v[k] && (dut_sta_va[k] !== ref_sta_va[k] || dut_sta_rob[k] !== ref_sta_rob[k])) begin
          $display("FAIL cyc=%0d lp_wb sta[%0d] mismatch", cyc, k);
          $fatal(1);
        end
      end

      // Clock edge: check registered pl12_q
      @(posedge clk);
      #1;
      for (int k = 0; k < NLD; k++) begin
        if (dut_pl12_q[k].v !== ref_pl12_q[k].v ||
            (ref_pl12_q[k].v && ($bits(lp_pl12_t)'(dut_pl12_q[k]) !== $bits(lp_pl12_t)'(ref_pl12_q[k])))) begin
          $display("FAIL cyc=%0d lp_l1b pl12_q[%0d] mismatch: dut.v=%b/%b ep=%0d/%0d bloom=%b/%b",
                   cyc, k, dut_pl12_q[k].v, ref_pl12_q[k].v,
                   dut_pl12_q[k].epoch, ref_pl12_q[k].epoch,
                   dut_pl12_q[k].bloom, ref_pl12_q[k].bloom);
          $fatal(1);
        end
      end
    end

    $display("PASS w3d_lsu_exu_eq: lp_l1+lp_l1b & lp_wb (%0d cyc, replays=%0d wbp=%0d sc=%0d) + div_core (%0d ops) + mul_core (%0d ops) — 0 errors",
             NVEC, l1_replays, wb_wbp_hits, wb_sc_hits, div_tests, mul_tests);
    $finish;
  end

endmodule

`default_nettype wire
