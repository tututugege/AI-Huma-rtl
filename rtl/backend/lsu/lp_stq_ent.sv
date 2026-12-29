// Ref: back-end/Lsu/RealLsuPipe.cpp  RealLsu (PStq: staged STQ entry; comb_*_p phases applied in the BackTop order)
`default_nettype none

// One STQ entry of the staged LSU (events decoded by the glue, applied in the model's phase order):
//   P1 commit, P2 MMIO response, P4 DCache store response + fill wake, P5 STA / SC write-back, P6 STD + STA arrival,
//   P8 DTLB result, P10 allocation, P13 drain, P14 STA replay register.
module lp_stq_ent
  import ttg_cfg_pkg::*;
  import lp_pkg::*;
#(
  parameter int IDX = 0,
  parameter bit USE_EXT_SIDECAR = 1'b0,
  parameter bit USE_PRE_HASH = 1'b0
) (
  input  logic                clk,
  input  logic                rst_n,
  input  logic                rb_flush,
  // P1 commit
  input  logic                cm_go,
  // P2 MMIO store response
  input  logic                mm_done,
  // P5 write-back
  input  logic                wb_go,
  input  logic                sc_go,             // an SC (not faulting) is written back: verdict from the reservation
  input  logic                rsv_valid,
  input  logic [PA_BITS-1:0]  rsv_addr,
  // P6 STD / STA + lp_amo mask / post-ALU data write
  input  lp_std_t             sdw [NSD],
  input  lp_agu_st_t          sta [NST],
  input  logic                amo_mask,          // active lp_amo entry: suppress raw STD capture and normal wbp
  input  logic                amo_wr_v,          // lp_amo AMO_COMP writes post-ALU new_val into data_q/data_v_q
  input  logic [XLEN_BITS-1:0] amo_wr_data,
  output logic                sd_acc,
  output logic [NST-1:0]      sa_acc,
  // P8 DTLB result of the STA slots
  input  logic [NST-1:0]      tl_tgt,
  input  logic [NST-1:0]      tl_miss,
  /* verilator lint_off UNUSEDSIGNAL */  // paddr[11:0] checked in SVA only; synthesis uses tl.pa_ovf
  input  lp_tl_t              tl [NST],
  /* verilator lint_on UNUSEDSIGNAL */
`ifdef VERILATOR
  input  logic [S3A_PPN_HW-1:0]  sta_va_h6_in [NST] = '{default: '0},
  input  logic [S3A_PPN_HW-1:0]  tl_ppn_h6_in [NST] = '{default: '0},
  input  logic [S3A_PPN_H5W-1:0] tl_ppn_h5_in [NST] = '{default: '0},
`else
  input  logic [S3A_PPN_HW-1:0]  sta_va_h6_in [NST],
  input  logic [S3A_PPN_HW-1:0]  tl_ppn_h6_in [NST],
  input  logic [S3A_PPN_H5W-1:0] tl_ppn_h5_in [NST],
`endif
  // P10 allocation
  input  logic                al_v,
  /* verilator lint_off UNUSEDSIGNAL */  // only some fields are used
  input  lp_dis_st_t          al_d,
  /* verilator lint_on UNUSEDSIGNAL */
  // P13 drain (MMIO head only; cacheable stores enqueue into lp_wcb & retire atomically)
  input  logic                win13,             // rank < min(ccount, count) at drain time
  input  logic                dr_mmio,
  output logic                d_elig,
  // P14
  input  logic                srp_take,
  // views
  output lp_stq_t                q_o,
  output lp_sta_info_t           vw,             // broadcast view with an STA event (after P8)
  output logic                   trp_v,          // STA DTLB retry pending (after P8)
  output logic [S3A_PPN_HW-1:0]  ppn_h6_o,       // pre-registered s3a_ppn_h6(pa_hi_q) for 0-gate lp_cam
  output logic [S3A_PPN_HW-1:0]  va_h6_o,        // pre-registered s3a_ppn_h6(va_hi_q[23:0]) for 0-gate lp_cam
  output logic [S3A_PPN_H5W-1:0] ppn_h5_o        // pre-registered s3a_ppn_h5(pa_hi_q) for 0-gate lp_cam
);

  // W5-11 + Bundle C F6/F15 + Track 5B: dedup vaddr[11:0]==paddr[11:0] into shared off_q (12b) and drop dead store
  // func3[2] (1b). When USE_EXT_SIDECAR=1 (set in lp_stq), drops 25b va_ext_q (-1,600 FFs across STQ[64]) in favor of
  // 2b (va_nc_q, va_hi_nz_q) carried in q_o.vaddr[40:39] + shared 4-entry age-preserving sidecar in lp_stq.
  logic                 ss_v_q, va_v_q, pa_v_q, data_v_q, pf_q, ma_q, mmio_q, lrsc_q, sc_pass_q, suppress_q;
  logic                 trp_q, wbp_q, wbd_q, cmt_q, mmw_q, done_q;
  logic [SSIDW-1:0]     ssid_q;
  logic [MDPW-1:0]      mdp_q;
  logic [26:0]          va_hi_q;     // vaddr[38:12]
  logic [PPN_BITS-1:0]  pa_hi_q;     // paddr[PA_BITS-1:12]
  logic [11:0]          off_q;       // vaddr[11:0] (dedicated fanout for vaddr/bloom/STA WB)
  logic [11:0]          pa_off_q;    // W10-T2: dedicated paddr[11:0] = pa_ovf ? 12'hfff : off (0-gate direct to u_cam!)
  logic [S3A_PPN_HW-1:0]  ppn_h6_q;  // pre-registered 6b XOR-folded PPN hash (0-gate direct to u_cam!)
  logic [S3A_PPN_HW-1:0]  va_h6_q;   // pre-registered 6b XOR-folded VA[35:12] hash (0-gate direct to u_cam!)
  logic [S3A_PPN_H5W-1:0] ppn_h5_q;  // pre-registered 5b XOR-folded PPN synonym hash (0-gate direct to u_cam!)
  logic [XLEN_BITS-1:0] data_q;
  logic [1:0]           f3_q;        // func3[1:0] (store/AMO width; func3[2] is unused)
  logic [PRFW-1:0]      dest_preg_q;
  logic [ROBW-1:0]      rob_idx_q;
  logic                 rob_flag_q;

  logic [XLEN_BITS-1:0] ent_vaddr;
  logic [PA_BITS-1:0]   ent_paddr;
  assign ent_paddr = {pa_hi_q, pa_off_q};
  assign ppn_h6_o  = ppn_h6_q;
  assign va_h6_o   = va_h6_q;
  assign ppn_h5_o  = ppn_h5_q;

  if (!USE_PRE_HASH) begin : g_unused_pre_hash
    logic unused_ph;
    always_comb begin
      unused_ph = 1'b0;
      for (int k = 0; k < NST; k++)
        unused_ph = unused_ph ^ (^sta_va_h6_in[k]) ^ (^tl_ppn_h6_in[k]) ^ (^tl_ppn_h5_in[k]);
    end
  end

  always_comb begin
    q_o.ma        = ma_q;
    q_o.ss_v      = ss_v_q;
    q_o.ssid      = ssid_q;
    q_o.mdp       = mdp_q;
    q_o.va_v      = va_v_q;
    q_o.pa_v      = pa_v_q;
    q_o.data_v    = data_v_q;
    q_o.pf        = pf_q;
    q_o.mmio      = mmio_q;
    q_o.lrsc      = lrsc_q;
    q_o.sc_pass   = sc_pass_q;
    q_o.suppress  = suppress_q;
    q_o.trp       = trp_q;
    q_o.wbp       = wbp_q;
    q_o.wbd       = wbd_q;
    q_o.cmt       = cmt_q;
    q_o.mmw       = mmw_q;
    q_o.done      = done_q;
    q_o.vaddr     = ent_vaddr;
    q_o.paddr     = ent_paddr;
    q_o.data      = data_q;
    q_o.func3     = {1'b0, f3_q};
    q_o.dest_preg = dest_preg_q;
    q_o.rob_idx   = rob_idx_q;
    q_o.rob_flag  = rob_flag_q;
  end

  // ---- P1 .. P5 ----
  logic cmt1, sup1, done1, mmw2, done2;
  logic wbp5, wbd5, pass5, sc_pass5, sup5;
  always_comb begin
    cmt1     = cmt_q | cm_go;
    sup1     = suppress_q | (cm_go && (rb_flush || (lrsc_q && !sc_pass_q)));
    done1    = done_q | (cm_go && (rb_flush || (lrsc_q && !sc_pass_q)));
    mmw2     = mmw_q & !mm_done;
    done2    = done1 | (mm_done & mmw_q);
    wbp5     = wbp_q & !wb_go;
    wbd5     = wbd_q | wb_go;
    pass5    = rsv_valid && rsv_addr == ent_paddr;
    sc_pass5 = sc_go ? pass5 : sc_pass_q;
    sup5     = sc_go ? !pass5 : sup1;
  end

  // ---- P6 STD / STA arrival, P8 DTLB (W4-5 + W5-11: pre-selected tl_pa_hi_mux, single 2:1 hit mux at pa_hi_q/D) ----
  logic [NSD-1:0] sd_hit;
  logic [NST-1:0] sa_hit;
  /* verilator lint_off UNUSEDSIGNAL */  // only the fields used by this entry are read
  lp_std_t std_s;
  lp_agu_st_t sta_s;
  /* verilator lint_on UNUSEDSIGNAL */
  logic [NST-1:0]       tl_hit_v, tl_pf_v, tl_ma_v, tl_mmio_v, tl_pa_ovf_v;
  logic [NST-1:0]       en_wbp_hit, en_wbp_pf, tl_hit_sel;
  logic                 can_wbp_hit, can_wbp_pf, any_tl_hit, any_tl_pf, any_tl_ma, any_tl_miss;
  logic [PPN_BITS-1:0]    tl_pa_hi_mux, pa_hi6, pa_hi8;
  logic [S3A_PPN_HW-1:0]  tl_ppn_h6_mux, sta_va_h6_mux, ppn_h6_6, ppn_h6_8, va_h6_6;
  logic [S3A_PPN_H5W-1:0] tl_ppn_h5_mux, ppn_h5_6, ppn_h5_8;
  logic                   tl_mmio_mux, tl_pa_ovf_mux;
  logic [11:0]          pa_off6, pa_off8;
  logic                 data_v6, wbp6, va6, pa6, pa8, trp8, wbp8, pf8, ma6, ma8, sa_any;
  logic [XLEN_BITS-1:0] data6;
  logic [26:0]          va_hi6;
  logic [11:0]          voff6;
  logic [1:0]           f3_6;
  logic                 lrsc6, mmio8;
  always_comb begin
    std_s = '0;
    sta_s = '0;
    for (int k = 0; k < NSD; k++) begin
      sd_hit[k] = !amo_mask && sdw[k].v && sdw[k].stq == SQW'(IDX) && sdw[k].rob_idx == rob_idx_q &&
                  sdw[k].rob_flag == rob_flag_q;
      if (sd_hit[k]) std_s = sdw[k];
    end
    for (int k = 0; k < NST; k++) begin
      sa_hit[k] = sta[k].v && sta[k].stq == SQW'(IDX) && sta[k].rob_idx == rob_idx_q &&
                  sta[k].rob_flag == rob_flag_q;
      if (sa_hit[k]) sta_s = sta[k];
      tl_hit_v[k]    = tl[k].hit;
      tl_pf_v[k]     = tl[k].pf;
      tl_ma_v[k]     = tl[k].ma;
      tl_mmio_v[k]   = tl[k].mmio;
      tl_pa_ovf_v[k] = tl[k].pa_ovf;
    end
    sd_acc = |sd_hit;
    sa_acc = sa_hit;
    sa_any = |sa_hit;
  end

  always_comb begin
    data_v6 = data_v_q | sd_acc | amo_wr_v;
    data6   = amo_wr_v ? amo_wr_data : (sd_acc ? std_s.data : data_q);
    wbp6    = wbp5 | (!amo_mask && sd_acc && pa_v_q && !wbp5 && !wbd5);
    va6     = va_v_q | sa_any;
    va_hi6  = sa_any ? sta_s.vaddr[38:12] : va_hi_q;
    sta_va_h6_mux = '0;
    for (int k = 0; k < NST; k++) begin
      sta_va_h6_mux = sta_va_h6_mux | ({S3A_PPN_HW{sa_hit[k]}} & sta_va_h6_in[k]);
    end
    va_h6_6   = sa_any ? (USE_PRE_HASH ? sta_va_h6_mux : s3a_ppn_h6(sta_s.vaddr[35:12])) : va_h6_q;
    voff6     = sa_any ? sta_s.vaddr[11:0]  : off_q;
    f3_6      = sa_any ? sta_s.func3[1:0]   : f3_q;
    lrsc6     = sa_any ? sta_s.sc           : lrsc_q;
    pa6       = sa_any ? 1'b0               : pa_v_q;
    pa_hi6    = sa_any ? PPN_BITS'(0)       : pa_hi_q;
    ppn_h6_6  = sa_any ? S3A_PPN_HW'(0)     : ppn_h6_q;
    ppn_h5_6  = sa_any ? S3A_PPN_H5W'(0)    : ppn_h5_q;
    pa_off6   = sa_any ? sta_s.vaddr[11:0]  : pa_off_q;
    ma6       = sa_any ? is_addr_misaligned(sta_s.vaddr[2:0], sta_s.func3[1:0]) : ma_q;

    // Pre-DTLB enables & tl_tgt-selected PPN (early from s2_stq_oh & local FF state)
    can_wbp_hit   = !amo_mask && data_v6 && !wbp6 && !wbd5;
    can_wbp_pf    = !amo_mask && !wbp6 && !wbd5;
    en_wbp_hit    = tl_tgt & {NST{can_wbp_hit}};
    en_wbp_pf     = tl_tgt & {NST{can_wbp_pf}};
    tl_pa_hi_mux  = '0;
    tl_ppn_h6_mux = '0;
    tl_ppn_h5_mux = '0;
    for (int k = 0; k < NST; k++) begin
      tl_pa_hi_mux  = tl_pa_hi_mux  | ({PPN_BITS{tl_tgt[k]}}    & tl[k].paddr[PA_BITS-1:12]);
      tl_ppn_h6_mux = tl_ppn_h6_mux | ({S3A_PPN_HW{tl_tgt[k]}}  & tl_ppn_h6_in[k]);
      tl_ppn_h5_mux = tl_ppn_h5_mux | ({S3A_PPN_H5W{tl_tgt[k]}} & tl_ppn_h5_in[k]);
    end
    tl_mmio_mux   = |(tl_tgt & tl_mmio_v);
    tl_pa_ovf_mux = |(tl_tgt & tl_pa_ovf_v);

    // Late DTLB 1-level AND-OR gating (tl_tgt is guaranteed onehot0 by lp_stq)
    tl_hit_sel  = tl_tgt & tl_hit_v;
    any_tl_hit  = |tl_hit_sel;
    any_tl_pf   = |(tl_tgt & tl_pf_v);
    any_tl_ma   = |(tl_tgt & tl_ma_v);
    any_tl_miss = |(tl_tgt & tl_miss);

    trp8     = (sa_any ? 1'b0 : trp_q) | any_tl_miss;
    pa8      = pa6 | any_tl_hit;
    pa_hi8   = any_tl_hit ? tl_pa_hi_mux : pa_hi6;
    ppn_h6_8 = any_tl_hit ? (USE_PRE_HASH ? tl_ppn_h6_mux : s3a_ppn_h6(tl_pa_hi_mux)) : ppn_h6_6;
    ppn_h5_8 = any_tl_hit ? (USE_PRE_HASH ? tl_ppn_h5_mux : s3a_ppn_h5(tl_pa_hi_mux)) : ppn_h5_6;
    pa_off8  = any_tl_hit ? (tl_pa_ovf_mux ? 12'hfff : voff6) : pa_off6;
    mmio8   = any_tl_hit ? tl_mmio_mux   : mmio_q;
    pf8     = pf_q | any_tl_pf;
    ma8     = ma6 | any_tl_ma;
    wbp8    = wbp6 | (|(en_wbp_hit & tl_hit_v)) | (|(en_wbp_pf & (tl_pf_v | tl_ma_v)));
  end

  // Pre-DTLB view: lp_core overlays tl_s[k].hit / paddr / paddr_p1 / paddr_m1 directly (cuts u_dtlb -> u_stq/vw 64:1
  // mux)
  always_comb begin
    vw          = '0;
    vw.va_v     = va6;
    vw.voff     = voff6;
    vw.func3    = {1'b0, f3_6};
    vw.pa_v     = pa6;
    vw.paddr    = {pa_hi6, pa_off6};
    vw.data_v   = data_v6;
    vw.hold_sc  = lrsc6 && !sc_pass5;
    vw.suppress = sup5;
    vw.data     = data6;
  end

  // ---- P13 drain view (MMIO head eligibility) ----
  always_comb begin
    d_elig = win13 && cmt_q && !done_q && !mmw_q;
    // OPT-D1a + A1-v2: an STQ entry receives STA at most once in its lifetime, so trp_q && sa_any is always 0
    // (SVA-verified below). Pure-FF trp_v cuts exe2lsu_agu -> sa_acc -> trp_v -> u_rp/srp_vaddr_q (~600 ps!).
    trp_v  = trp_q;
  end

  // ---- registers ----
  always_ff @(posedge clk) begin
    if (!rst_n) begin
      cmt_q  <= 1'b0;
      done_q <= 1'b0;
      wbp_q  <= 1'b0;
      wbd_q  <= 1'b0;
      mmw_q  <= 1'b0;
      trp_q  <= 1'b0;
    end else if (al_v) begin
      cmt_q  <= 1'b0;
      done_q <= 1'b0;
      wbp_q  <= 1'b0;
      wbd_q  <= 1'b0;
      mmw_q  <= 1'b0;
      trp_q  <= 1'b0;
    end else begin
      cmt_q  <= cmt1;
      done_q <= done2;
      wbp_q  <= wbp8;
      wbd_q  <= wbd5;
      mmw_q  <= mmw2 | dr_mmio;
      trp_q  <= trp8 & !srp_take;
    end
  end

  always_ff @(posedge clk) begin
    if (al_v) begin
      va_v_q      <= 1'b0;
      pa_v_q      <= 1'b0;
      data_v_q    <= 1'b0;
      pf_q        <= 1'b0;
      ma_q        <= 1'b0;
      mmio_q      <= 1'b0;
      lrsc_q      <= 1'b0;
      sc_pass_q   <= 1'b0;
      suppress_q  <= 1'b0;
      va_hi_q     <= '0;
      pa_hi_q     <= '0;
      ppn_h6_q    <= '0;
      va_h6_q     <= '0;
      ppn_h5_q    <= '0;
      off_q       <= '0;
      pa_off_q    <= '0;
      data_q      <= '0;
      f3_q        <= al_d.func3[1:0];
      dest_preg_q <= '0;
      rob_idx_q   <= al_d.rob_idx;
      rob_flag_q  <= al_d.rob_flag;
      ss_v_q      <= al_d.ss_v;
      ssid_q      <= al_d.ssid;
      mdp_q       <= al_d.mdp;
    end else begin
      va_v_q     <= va6;
      pa_v_q     <= pa8;
      data_v_q   <= data_v6;
      pf_q       <= pf8;
      ma_q       <= ma8;
      mmio_q     <= mmio8;
      lrsc_q     <= lrsc6;
      sc_pass_q  <= sc_pass5;
      suppress_q <= sup5;
      va_hi_q    <= va_hi6;
      pa_hi_q    <= pa_hi8;
      ppn_h6_q   <= ppn_h6_8;
      va_h6_q    <= va_h6_6;
      ppn_h5_q   <= ppn_h5_8;
      off_q      <= voff6;
      pa_off_q   <= pa_off8;
      data_q     <= data6;
      f3_q       <= f3_6;
      if (sa_any) dest_preg_q <= sta_s.dest;
    end
  end

  if (USE_EXT_SIDECAR) begin : g_va_sc
    logic va_nc_q, va_hi_nz_q;
    always_ff @(posedge clk) begin
      if (al_v) begin
        va_nc_q    <= 1'b0;
        va_hi_nz_q <= 1'b0;
      end else if (sa_any) begin
        va_nc_q    <= (sta_s.vaddr[XLEN_BITS-1:39] != {25{sta_s.vaddr[38]}});
        va_hi_nz_q <= (sta_s.vaddr[XLEN_BITS-1:39] != 25'd0);
      end
    end
    assign ent_vaddr = {23'd0, va_hi_nz_q, va_nc_q, va_hi_q, off_q};
  end else begin : g_va_full
    logic [XLEN_BITS-1:39] va_ext_q;
    always_ff @(posedge clk) begin
      if (al_v)        va_ext_q <= '0;
      else if (sa_any) va_ext_q <= sta_s.vaddr[XLEN_BITS-1:39];
    end
    assign ent_vaddr = {va_ext_q, va_hi_q, off_q};
  end

`ifndef SYNTHESIS
  logic [XLEN_BITS-1:39] dbg_va_ext_q;
  logic                  dbg_pa_ovf_q;
  logic [XLEN_BITS-1:0]  vaddr6;
  logic [11:0]           tl_pa_lo_sva;
  always_ff @(posedge clk) begin
    if (al_v) begin
      dbg_va_ext_q <= '0;
      dbg_pa_ovf_q <= 1'b0;
    end else begin
      if (sa_any) dbg_va_ext_q <= sta_s.vaddr[XLEN_BITS-1:39];
      dbg_pa_ovf_q <= any_tl_hit ? tl_pa_ovf_mux : (sa_any ? 1'b0 : dbg_pa_ovf_q);
    end
  end
  assert property (@(posedge clk) disable iff (!rst_n)
    pa_off_q == (dbg_pa_ovf_q ? 12'hfff : off_q))
    else $error("[lp_stq_ent %0d] W10-T2 pa_off_q=%h != expected (ovf=%b off=%h)",
                IDX, pa_off_q, dbg_pa_ovf_q, off_q);
  assert property (@(posedge clk) disable iff (!rst_n)
    (!va_v_q || (va_h6_q == s3a_ppn_h6(va_hi_q[23:0]))) &&
    (!pa_v_q || ((ppn_h6_q == s3a_ppn_h6(pa_hi_q)) && (ppn_h5_q == s3a_ppn_h5(pa_hi_q)))))
    else $error("[lp_stq_ent %0d] pre-registered hash mismatch", IDX);
  assign vaddr6 = {sa_any ? sta_s.vaddr[XLEN_BITS-1:39] : dbg_va_ext_q, va_hi6, voff6};
  always_comb begin
    tl_pa_lo_sva = '0;
    for (int k = 0; k < NST; k++) tl_pa_lo_sva = tl_pa_lo_sva | ({12{tl_tgt[k]}} & tl[k].paddr[11:0]);
  end
  assert property (@(posedge clk) disable iff (!rst_n)
    (!al_v && any_tl_hit && !tl_pa_ovf_mux) |->
      ((vaddr6[XLEN_BITS-1:39] == {25{vaddr6[38]}}) && (tl_pa_lo_sva == voff6)))
    else $error("[lp_stq_ent %0d] F6 invariant violated on tl_hit: va=%h pa_lo=%h ovf=%b",
                IDX, vaddr6, tl_pa_lo_sva, tl_pa_ovf_mux);
  assert property (@(posedge clk) disable iff (!rst_n)
    (!al_v && any_tl_hit && tl_pa_ovf_mux) |->
      (tl_mmio_mux && ({tl_pa_hi_mux, tl_pa_lo_sva} == PA_BITS'(32'h7fff_ffff))))
    else $error("[lp_stq_ent %0d] pa_ovf=1 without clamped PA: va=%h pa=%h mmio=%b",
                IDX, vaddr6, {tl_pa_hi_mux, tl_pa_lo_sva}, tl_mmio_mux);
  assert property (@(posedge clk) disable iff (!rst_n)
    (!al_v && sa_any) |-> !sta_s.func3[2])
    else $error("[lp_stq_ent %0d] F15 STA store func3[2] != 0", IDX);
  assert property (@(posedge clk) disable iff (!rst_n)
    al_v |-> !al_d.func3[2])
    else $error("[lp_stq_ent %0d] F15 alloc store func3[2] != 0", IDX);
  assert property (@(posedge clk) disable iff (!rst_n)
    !al_v && (any_tl_pf || any_tl_ma) |-> !any_tl_hit)
    else $error("[lp_stq_ent %0d] F6 tl_pf/ma collided with tl_hit", IDX);
`endif

`ifndef SYNTHESIS
  assert property (@(posedge clk) disable iff (!rst_n) !(trp_q && sa_any))
    else $error("[lp_stq_ent] trp_q && sa_any both 1 on entry %0d", IDX);
`endif
endmodule

`default_nettype wire
