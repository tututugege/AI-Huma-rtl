`default_nettype none
// Ref: MemSubSystem/DcacheConfig.cpp  Dcache_Read/Dcache_Write/write_dcache_line
// L1D Cache Arrays (EXP-076 / Opt-4B): TRUE 6T 1RW 8-bank word-interleaved Data + 6 replicated TRUE 1RW Tag + ctrl FFs.
// - Data: 8 word-banks (addr[5:3]) x 4 ways = 32 x ttg_sram_1rw(256, 64, MASK_W=8).
// - Tag : 6 replicated copies (4 Load + 1 Store + 1 Fill = NSLOT + 1) x ttg_sram_1rw(256, 96, MASK_W=4).
// - Control: 256 x 4 valid/dirty/pf FFs + 256 x 3 PLRU FFs (supports multi-slot same-set updates in slot order).
// - Strict TRUE 1RW invariant !(re && we) on all 42 SRAM macros (32 Data + 6 Tag + 4 uTag), checked by SVAs.
module dcache_arr
  import dcache_pkg::*;
  import ttg_sram_pkg::*;
  import ttg_util_pkg::ttg_plru4_touch;
(
  input  logic                 clk,
  input  logic                 rst_n,
  input  logic [SRAM_SWEEP_AW-1:0] rst_sw_addr,
`ifdef VERILATOR
  input  sram_cfg_t            sram_cfg = DEFAULT_SRAM_CFG,
`else
  input  sram_cfg_t            sram_cfg,
`endif
  // S1 synchronous SRAM read launch (for next cycle's S2 lookup)
  input  logic [NSLOT-1:0]     s1_rd_en,                  // Tag SRAM read launch (all granted slots + pf)
  input  logic [SET_W-1:0]     s1_rd_set     [NSLOT],
  input  logic [NLD-1:0]       s1_ld_data_re,             // Data SRAM read launch (demand/retry loads only)
  input  logic [SET_W-1:0]     s1_ld_data_set[NLD],       // blocked-free & pf-free Data SRAM load set
  input  logic [WBANK_W-1:0]   s1_rd_wbank   [NLD],
  input  logic                 s1_fs_en,
  input  logic                 s1_fs_utag_re,             // s2f_valid_d read on u_utag_sram[0] (excl. w/ writes)
  input  logic [SET_W-1:0]     s1_fs_set,
  // VIPT Scheme B 3-Color Burst Tag Probe (reuses idle u_tag_fs_sram & u_tag_st_sram[0]; 0 touch on Load Tag SRAMs)
  input  logic [PROBE_PORTS-1:0] probe_rd_en,
  input  logic [SET_W-1:0]       probe_rd_set   [PROBE_PORTS],
  output logic [SETS-1:0]        set_any_valid,           // pure FF per-set OR(valid_q) for P0 empty-set pre-skip
  output logic [PROBE_PORTS-1:0] probe_snap_valid,
  output logic [SET_W-1:0]       probe_snap_set [PROBE_PORTS],
  output logic [WAYS-1:0]        probe_snap_way_valid [PROBE_PORTS],
  output logic [WAYS*TAG_W-1:0]  probe_snap_tag [PROBE_PORTS],
  // S2 slot read outputs (control FFs + Tag SRAM + Data SRAM) + C3 live pf_q check
  input  logic [SET_W-1:0]     rd_set        [NSLOT],
  input  logic [SET_W-1:0]     s3_set        [NLD],       // A1-v2: C3 load set for live pf_q / pfc / PLRU
  input  logic [WBANK_W-1:0]   ld_rd_wbank   [NLD],
  output logic [WAYS-1:0]      rd_valid      [NSLOT],
  output logic [WAYS-1:0]      rd_pf         [NSLOT],
  output logic [WAYS-1:0]      s3_live_pf    [NLD],
  output logic [NSLOT*WAYS*TAG_W-1:0] rd_tag,
  output logic [NLD*WAYS*DW-1:0]      rd_data,
  output logic [WAYS-1:0]             ld_rd_uvalid [NLD],
  output logic [NLD*WAYS*UTAG_W-1:0]  ld_rd_utag,
  // S2 fill snapshot outputs (whole set, 4 ways x 512b)
  input  logic [SET_W-1:0]     fs_set,
  output logic [WAYS-1:0]      fs_valid,
  output logic [WAYS-1:0]      fs_dirty,
  output logic [2:0]           fs_plru,
  output logic [TAG_W-1:0]     fs_tag        [WAYS],
  output logic [LINE_BITS-1:0] fs_line       [WAYS],
  // Control-bit writes (take effect at posedge clk)
  input  logic [NLD-1:0]       pfc_en,                    // clear pf bit of hit way (load slots)
  input  logic [1:0]           pfc_way       [NLD],
  input  logic [NST-1:0]       st_dirty_en,               // S2 store hit sets dirty immediately
  input  logic [SET_W-1:0]     st_dirty_set  [NST],
  input  logic [1:0]           st_dirty_way  [NST],
  input  logic [NSLOT-1:0]     lu_en,                     // PLRU touch (slot order 0..NSLOT-1)
  input  logic [1:0]           lu_way        [NSLOT],
  // SWB 1RW Data SRAM drain writes (one per word bank b=0..7)
  input  logic [WBANKS-1:0]    swb_wr_en,
  input  logic [SET_W-1:0]     swb_wr_set    [WBANKS],
  input  logic [1:0]           swb_wr_way    [WBANKS],
  input  logic [DW-1:0]        swb_wr_data   [WBANKS],
  input  logic [SBW-1:0]       swb_wr_strb   [WBANKS],
  // Synonym invalidation (SYN_EVICT_S2 clean or dirty synonym eviction)
  input  logic                 syn_inval_en,
  input  logic [SET_W-1:0]     syn_inval_set,
  input  logic [1:0]           syn_inval_way,
  // Line fill write (broadcast to all 6 Tag SRAMs + 4 uTag SRAMs + all 8 word-banks of fw_way)
  input  logic                 fw_en,
  input  logic [SET_W-1:0]     fw_set,
  input  logic [1:0]           fw_way,
  input  logic [WAYS-1:0]      fw_way_oh,
  input  logic [TAG_W-1:0]     fw_tag,
  input  logic [UTAG_W-1:0]    fw_utag,
  input  logic                 fw_utag_v,
  input  logic                 fw_dirty,
  input  logic                 fw_pf,
  input  logic [LINE_BITS-1:0] fw_data,
  // A1 Scheme A: 1RW u_utag_sram repair write (mutually exclusive with fw_en, syn_inval_en, load/fs reads)
  input  logic                 utag_rep_fire,
  input  utag_rep_t            utag_rep
);

  // ------------------------------------------------------------------ control FFs (256 sets x 4 ways, packed)
  logic [SETS-1:0][WAYS-1:0] valid_q;
  logic [SETS-1:0][WAYS-1:0] dirty_q;
  logic [SETS-1:0][WAYS-1:0] pf_q;
  logic [SETS-1:0][2:0]      plru_q;

  // Per-set any-valid summary from pure valid_q FFs (for Stage P0 empty-set pre-skip)
  always_comb begin
    for (int s = 0; s < SETS; s++) set_any_valid[s] = |valid_q[s];
  end

  // S2 direct per-slot valid/pf read from pure-FF rd_set[k] (slot_va_q/slot_addr_q) and valid_q/pf_q.
  // Eliminates late S1 exu->lsu->s1_rd_set -> 256:1 mux -> {rd_valid_q, rd_pf_q} walls (~410 ps cut)
  // and 20x 8b pfc_clr comparators; balanced 4-color x 64:1 read in S2 arrives ~250 ps before Tag SRAM + 24b cmp.
  for (genvar k = 0; k < NSLOT; k++) begin : g_ctrl_rd
    wire [COLOR_W-1:0]    rc = rd_set[k][SET_W-1:PAGE_SET_W];
    wire [PAGE_SET_W-1:0] rp = rd_set[k][PAGE_SET_W-1:0];
    always_comb begin
      logic [WAYS-1:0] v_by_c [4];
      for (int c = 0; c < 4; c++) v_by_c[c] = valid_q[{2'(c), rp}];
      rd_valid[k] = v_by_c[rc];
    end
    if (k < NLD) begin : g_ld_pf_rd
      always_comb begin
        logic [WAYS-1:0] p_by_c [4];
        for (int c = 0; c < 4; c++) p_by_c[c] = pf_q[{2'(c), rp}];
        rd_pf[k] = p_by_c[rc];
      end
    end else begin : g_st_pf_rd
      assign rd_pf[k] = '0;
    end
  end
  for (genvar k = 0; k < NLD; k++) begin : g_s3_pf_rd
    wire [COLOR_W-1:0]    sc = s3_set[k][SET_W-1:PAGE_SET_W];
    wire [PAGE_SET_W-1:0] sp = s3_set[k][PAGE_SET_W-1:0];
    always_comb begin
      logic [WAYS-1:0] p_by_c [4];
      for (int c = 0; c < 4; c++) p_by_c[c] = pf_q[{2'(c), sp}];
      s3_live_pf[k] = p_by_c[sc];
    end
  end
  assign fs_valid = valid_q[fs_set];
  assign fs_dirty = dirty_q[fs_set];
  assign fs_plru  = plru_q[fs_set];

  // Targeted <=8-port same-set merged PLRU update (C3 loads 0..NLD-1, C2 store, then fw_en)
  localparam int NPLRU = NSLOT + 1;
  logic [NPLRU-1:0] plru_en, plru_last;
  logic [SET_W-1:0] plru_set [NPLRU];
  logic [1:0]       plru_way [NPLRU];
  logic [2:0]       plru_val [NPLRU];
  always_comb begin
    for (int k = 0; k < NSLOT; k++) begin
      plru_en[k]  = lu_en[k];
      plru_set[k] = (k < NLD) ? s3_set[k < NLD ? k : 0] : rd_set[k];
      plru_way[k] = lu_way[k];
    end
    plru_en[NSLOT]  = fw_en;
    plru_set[NSLOT] = fw_set;
    plru_way[NSLOT] = fw_way;

    for (int p = 0; p < NPLRU; p++) plru_val[p] = '0;
    for (int p = 0; p < NPLRU; p++) begin
      logic [2:0] base;
      logic       later;
      base = plru_q[plru_set[p]];
      for (int j = 0; j < p; j++) begin
        if (plru_en[j] && (plru_set[j] == plru_set[p])) base = plru_val[j];
      end
      plru_val[p] = ttg_plru4_touch(base, plru_way[p]);
      later = 1'b0;
      for (int j = p + 1; j < NPLRU; j++) begin
        if (plru_en[j] && (plru_set[j] == plru_set[p])) later = 1'b1;
      end
      plru_last[p] = plru_en[p] && !later;
    end
  end

  logic [PROBE_PORTS-1:0] probe_snap_v_q;
  logic [SET_W-1:0]       probe_snap_set_q [PROBE_PORTS];
  logic [WAYS-1:0]        probe_snap_wv_q  [PROBE_PORTS];
  assign probe_snap_valid     = probe_snap_v_q;
  assign probe_snap_set       = probe_snap_set_q;
  assign probe_snap_way_valid = probe_snap_wv_q;

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      valid_q        <= '0;
      dirty_q        <= '0;
      pf_q           <= '0;
      plru_q         <= '0;
      probe_snap_v_q <= '0;
      for (int p = 0; p < PROBE_PORTS; p++) begin
        probe_snap_set_q[p] <= '0;
        probe_snap_wv_q[p]  <= '0;
      end
    end else begin
      for (int k = 0; k < NLD; k++) begin
        if (pfc_en[k]) pf_q[s3_set[k]][pfc_way[k]] <= 1'b0;
      end
      for (int p = 0; p < NST; p++) begin
        if (st_dirty_en[p]) dirty_q[st_dirty_set[p]][st_dirty_way[p]] <= 1'b1;
      end
      if (fw_en) begin
        valid_q[fw_set][fw_way] <= 1'b1;
        dirty_q[fw_set][fw_way] <= fw_dirty;
        pf_q[fw_set][fw_way]    <= fw_pf;
      end
      if (syn_inval_en) begin
        valid_q[syn_inval_set][syn_inval_way] <= 1'b0;
        dirty_q[syn_inval_set][syn_inval_way] <= 1'b0;
        pf_q[syn_inval_set][syn_inval_way]    <= 1'b0;
      end
      for (int p = 0; p < NPLRU; p++) begin
        if (plru_last[p]) plru_q[plru_set[p]] <= plru_val[p];
      end
      probe_snap_v_q <= probe_rd_en;
      for (int p = 0; p < PROBE_PORTS; p++) begin
        if (probe_rd_en[p]) begin
          probe_snap_set_q[p] <= probe_rd_set[p];
          probe_snap_wv_q[p]  <= valid_q[probe_rd_set[p]];
        end
      end
    end
  end

`ifndef SYNTHESIS
  logic [NSLOT-1:0] s1_rd_en_q;
  logic [WAYS-1:0]  dbg_rd_valid_q [NSLOT];
  logic [WAYS-1:0]  dbg_rd_pf_q    [NSLOT];
  logic [WAYS-1:0]  dbg_pfc_clr    [NSLOT];
  always_comb begin
    for (int k = 0; k < NSLOT; k++) begin
      dbg_pfc_clr[k] = '0;
      for (int j = 0; j < NLD; j++) begin
        if (pfc_en[j] && (s3_set[j] == s1_rd_set[k])) dbg_pfc_clr[k][pfc_way[j]] = 1'b1;
      end
    end
  end
  always_ff @(posedge clk) begin
    if (!rst_n) begin
      s1_rd_en_q <= '0;
      for (int k = 0; k < NSLOT; k++) begin
        dbg_rd_valid_q[k] <= '0;
        dbg_rd_pf_q[k]    <= '0;
      end
    end else begin
      s1_rd_en_q <= s1_rd_en;
      for (int k = 0; k < NSLOT; k++) begin
        if (s1_rd_en[k]) begin
          dbg_rd_valid_q[k] <= valid_q[s1_rd_set[k]];
          dbg_rd_pf_q[k]    <= pf_q[s1_rd_set[k]] & ~dbg_pfc_clr[k];
        end
      end
    end
  end
  for (genvar k = 0; k < NSLOT; k++) begin : g_sva_rv
    assert property (@(posedge clk) disable iff (!rst_n)
      s1_rd_en_q[k] |-> (rd_valid[k] == dbg_rd_valid_q[k]));
    if (k < NLD) begin : g_sva_pf
      assert property (@(posedge clk) disable iff (!rst_n)
        s1_rd_en_q[k] |-> (rd_pf[k] == dbg_rd_pf_q[k]));
    end
  end
  assert property (@(posedge clk) disable iff (!rst_n) !(fw_en && syn_inval_en));
`endif

  // ------------------------------------------------------------------ 6 replicated TRUE 1RW Tag SRAMs (256 x 80)
  logic [WAYS-1:0]            tag_wmask;
  logic [WAYS*TAG_W-1:0]      tag_wdata;
  assign tag_wmask = fw_way_oh;
  assign tag_wdata = {WAYS{fw_tag}};

  for (genvar k = 0; k < NSLOT; k++) begin : g_tag_slot
    logic                  t_en, t_we;
    logic [SET_W-1:0]      t_addr;
    logic [WAYS*TAG_W-1:0] t_rdata;
    if ((k >= NLD) && ((k - NLD + 1) < PROBE_PORTS)) begin : g_st_probe_mux
      localparam int P = k - NLD + 1;
      assign t_en   = s1_rd_en[k] || probe_rd_en[P] || fw_en;
      assign t_we   = fw_en;
      assign t_addr = fw_en ? fw_set : (probe_rd_en[P] ? probe_rd_set[P] : s1_rd_set[k]);
      assign probe_snap_tag[P] = t_rdata;
`ifndef SYNTHESIS
      assert property (@(posedge clk) disable iff (!rst_n) !(probe_rd_en[P] && (s1_rd_en[k] || fw_en)));
`endif
    end else begin : g_plain_tag
      // Load Tag SRAMs (k=0..3): ZERO probe mux added!
      assign t_en   = s1_rd_en[k] || fw_en;
      assign t_we   = fw_en;
      assign t_addr = fw_en ? fw_set : s1_rd_set[k];
    end

    ttg_sram_1rw #(
      .DEPTH (SETS),
      .WIDTH (WAYS * TAG_W),
      .MASK_W(WAYS),
      .TAG   ("DCACHE_TAG")
    ) u_tag_sram (
      .clk  (clk),
      .rst_n(rst_n),
      .rst_sw_addr(rst_sw_addr),
      .en   (t_en),
      .we   (t_we),
      .addr (t_addr),
      .wdata(tag_wdata),
      .wmask(tag_wmask),
      .rdata(t_rdata),
      .sram_cfg(sram_cfg)
    );

    assign rd_tag[k * WAYS * TAG_W +: WAYS * TAG_W] = t_rdata;

`ifndef SYNTHESIS
    assert property (@(posedge clk) disable iff (!rst_n) !(s1_rd_en[k] && fw_en));
`endif
  end

  logic                  fs_t_en, fs_t_we;
  logic [SET_W-1:0]      fs_t_addr;
  logic [WAYS*TAG_W-1:0] fs_t_rdata;
  assign fs_t_en   = s1_fs_en || probe_rd_en[0] || fw_en;
  assign fs_t_we   = fw_en;
  assign fs_t_addr = fw_en ? fw_set : (probe_rd_en[0] ? probe_rd_set[0] : s1_fs_set);
  assign probe_snap_tag[0] = fs_t_rdata;

  ttg_sram_1rw #(
    .DEPTH (SETS),
    .WIDTH (WAYS * TAG_W),
    .MASK_W(WAYS),
    .TAG   ("DCACHE_TAG")
  ) u_tag_fs_sram (
    .clk  (clk),
    .rst_n(rst_n),
    .rst_sw_addr(rst_sw_addr),
    .en   (fs_t_en),
    .we   (fs_t_we),
    .addr (fs_t_addr),
    .wdata(tag_wdata),
    .wmask(tag_wmask),
    .rdata(fs_t_rdata),
    .sram_cfg(sram_cfg)
  );
  for (genvar w = 0; w < WAYS; w++) begin : g_fs_tw
    assign fs_tag[w] = fs_t_rdata[w * TAG_W +: TAG_W];
  end
`ifndef SYNTHESIS
  assert property (@(posedge clk) disable iff (!rst_n) !(s1_fs_en && fw_en));
  assert property (@(posedge clk) disable iff (!rst_n) !(probe_rd_en[0] && (s1_fs_en || fw_en)));
  // Shadow tag mirror for simulation-only VIPT Single-Color Residency Invariant check on every fill
  logic [TAG_W-1:0] dbg_tag_q [SETS][WAYS];
  always_ff @(posedge clk) begin
    if (fw_en) dbg_tag_q[fw_set][fw_way] <= fw_tag;
  end
  always_ff @(posedge clk) begin
    if (rst_n && fw_en) begin
      for (int c = 0; c < 4; c++) begin
        if (2'(c) != fw_set[SET_W-1:PAGE_SET_W]) begin
          for (int w = 0; w < WAYS; w++) begin
            if (valid_q[{2'(c), fw_set[PAGE_SET_W-1:0]}][w] &&
                dbg_tag_q[{2'(c), fw_set[PAGE_SET_W-1:0]}][w] == fw_tag) begin
              $error("dcache_arr: VIPT Single-Color Residency violated! tag=%0h fw_set=%0h dup_c=%0d w=%0d",
                     fw_tag, fw_set, c, w);
            end
          end
        end
      end
    end
  end
`endif

  // ------------------------------------------------------------------ 8 word-banks x 4 ways 1RW Data SRAMs (256 x 64)
  logic [DW-1:0] dbank_rdata [WBANKS * WAYS];

  for (genvar b = 0; b < WBANKS; b++) begin : g_dbank
    logic             ld_re_b;
    logic [SET_W-1:0] ld_rset_b;
    logic             data_re_b;
    logic [SET_W-1:0] data_rset_b;
`ifndef SYNTHESIS
    logic [NLD-1:0]   ld_hit_b_dbg;
`endif

    always_comb begin
      ld_re_b   = 1'b0;
      ld_rset_b = '0;
`ifndef SYNTHESIS
      ld_hit_b_dbg = '0;
`endif
      for (int i = 0; i < NLD; i++) begin
        if (s1_ld_data_re[i] && (s1_rd_wbank[i] == WBANK_W'(b))) begin
          ld_re_b   = 1'b1;
          ld_rset_b = ld_rset_b | s1_ld_data_set[i];
`ifndef SYNTHESIS
          ld_hit_b_dbg[i] = 1'b1;
`endif
        end
      end
      data_re_b   = s1_fs_en || ld_re_b;
      data_rset_b = s1_fs_en ? s1_fs_set : ld_rset_b;
    end

`ifndef SYNTHESIS
    // At most one load may read word-bank b per cycle; fill read and load read never overlap
    assert property (@(posedge clk) disable iff (!rst_n) ((ld_hit_b_dbg & (ld_hit_b_dbg - NLD'(1))) == '0));
    assert property (@(posedge clk) disable iff (!rst_n) !(s1_fs_en && ld_re_b));
    for (genvar i = 0; i < NLD; i++) begin : g_chk_dset
      assert property (@(posedge clk) disable iff (!rst_n)
        s1_ld_data_re[i] |-> (s1_ld_data_set[i] == s1_rd_set[i]));
    end
`endif

    for (genvar w = 0; w < WAYS; w++) begin : g_dway
      logic             fw_we_bw, swb_we_bw, d_we, d_en;
      logic [SET_W-1:0] d_addr;
      logic [DW-1:0]    d_wdata;
      logic [SBW-1:0]   d_wmask;

      // Decouple Data SRAM ADR/D/WEM from u_tag_fs_sram (fw_way_oh): when fw_en == 1, fill_occupies_bank
      // guarantees data_re_b == 0 and swb_wr_en[b] == 0, so inactive ways have ME=0/WE=0 (SVA-verified).
      assign fw_we_bw  = fw_en && fw_way_oh[w];
      assign swb_we_bw = swb_wr_en[b] && (swb_wr_way[b] == 2'(w));
      assign d_we      = fw_we_bw || swb_we_bw;
      assign d_en      = data_re_b || d_we;
      assign d_addr    = fw_en ? fw_set : (swb_we_bw ? swb_wr_set[b] : data_rset_b);
      assign d_wdata   = fw_en ? fw_data[b * DW +: DW] : swb_wr_data[b];
      assign d_wmask   = fw_en ? {SBW{1'b1}} : swb_wr_strb[b];

      ttg_sram_1rw #(
        .DEPTH (SETS),
        .WIDTH (DW),
        .MASK_W(SBW),
        .TAG   ("DCACHE_DATA")
      ) u_data_sram (
        .clk  (clk),
        .rst_n(rst_n),
        .rst_sw_addr(rst_sw_addr),
        .en   (d_en),
        .we   (d_we),
        .addr (d_addr),
        .wdata(d_wdata),
        .wmask(d_wmask),
        .rdata(dbank_rdata[b * WAYS + w]),
        .sram_cfg(sram_cfg)
      );

      assign fs_line[w][b * DW +: DW] = dbank_rdata[b * WAYS + w];

`ifndef SYNTHESIS
      // Strict TRUE 1RW mutual exclusion & fw_en decoupling invariant on every Data SRAM macro
      assert property (@(posedge clk) disable iff (!rst_n) !(data_re_b && d_we));
      assert property (@(posedge clk) disable iff (!rst_n) !(fw_we_bw && swb_we_bw));
      assert property (@(posedge clk) disable iff (!rst_n) fw_en |-> (!data_re_b && !swb_wr_en[b]));
      assert property (@(posedge clk) disable iff (!rst_n) fw_en |-> (fw_way_oh == (WAYS'(1) << fw_way)));
`endif
    end
  end

  // ---- word-bank outputs -> S2 load slots (8:1 64-bit mux per way) ----
  for (genvar i = 0; i < NLD; i++) begin : g_ld_out
    logic [WBANK_W-1:0] wb;
    assign wb = ld_rd_wbank[i];
    for (genvar w = 0; w < WAYS; w++) begin : g_ld_w
      assign rd_data[(i * WAYS + w) * DW +: DW] = dbank_rdata[{wb, 2'(w)}];
    end
  end

  // ------------------------------------------------------------------ 4 replicated TRUE 1RW uTag SRAMs (256 x 64)
  // Each 16-bit lane stores {uvalid, utag[14:0]} (exact 16b/way = 64b/set, MASK_W=4 -> 1 write-mask bit per way).
  // u_utag_sram[0] doubles as the fill-snapshot reader on s1_fs_utag_re (== s2f_valid_d) so fw_en atomically
  // enforces the Zen utag_install_unique invariant with ZERO 5th macro and ZERO extra ports!
  logic [63:0]        ut_rdata_vec [NLD];
  logic [WAYS-1:0]    fs_uvalid;
  logic [UTAG_W-1:0]  fs_utag [WAYS];
  logic [WAYS-1:0]    fw_utag_dup, ut_wmask;
  logic [63:0]        ut_wdata;
  logic               ut_we;
  logic [SET_W-1:0]   ut_waddr;

  always_comb begin
    for (int w = 0; w < WAYS; w++) begin
      fs_uvalid[w]   = ut_rdata_vec[0][w * 16 + UTAG_W];
      fs_utag[w]     = ut_rdata_vec[0][w * 16 +: UTAG_W];
      fw_utag_dup[w] = fw_utag_v && !fw_way_oh[w] && fs_uvalid[w] && (fs_utag[w] == fw_utag);
    end
    ut_we    = fw_en || syn_inval_en || utag_rep_fire;
    ut_waddr = fw_en ? fw_set : (syn_inval_en ? syn_inval_set : utag_rep.set_idx);
    ut_wmask = '0;
    ut_wdata = 64'd0;
    if (fw_en) begin
      ut_wmask = fw_way_oh | fw_utag_dup;
      for (int w = 0; w < WAYS; w++) begin
        if (fw_way_oh[w]) ut_wdata[w * 16 +: 16] = {fw_utag_v, fw_utag};
      end
    end else if (syn_inval_en) begin
      ut_wmask = WAYS'(1) << syn_inval_way;
      ut_wdata = 64'd0;
    end else if (utag_rep_fire && utag_rep.valid) begin
      ut_wmask = utag_rep.way_oh | utag_rep.clr_oh;
      for (int w = 0; w < WAYS; w++) begin
        if (utag_rep.way_oh[w]) ut_wdata[w * 16 +: 16] = {1'b1, utag_rep.utag};
      end
    end
  end

  for (genvar i = 0; i < NLD; i++) begin : g_utag_ld
    logic             u_re, u_en;
    logic [SET_W-1:0] u_addr;
    logic [63:0]      u_rdata;

    if (i == 0) begin : g_u0
      assign u_re   = s1_rd_en[0] || s1_fs_utag_re;
      assign u_addr = ut_we ? ut_waddr : (s1_fs_utag_re ? s1_fs_set : s1_rd_set[0]);
    end else begin : g_un
      assign u_re   = s1_rd_en[i];
      assign u_addr = ut_we ? ut_waddr : s1_rd_set[i];
    end
    assign u_en = u_re || ut_we;

    ttg_sram_1rw #(
      .DEPTH     (SETS),
      .WIDTH     (64),
      .MASK_W    (WAYS),
      .INIT_SWEEP(1'b1),
      .TAG       ("DCACHE_UTAG")
    ) u_utag_sram (
      .clk  (clk),
      .rst_n(rst_n),
      .rst_sw_addr(rst_sw_addr),
      .en   (u_en),
      .we   (ut_we),
      .addr (u_addr),
      .wdata(ut_wdata),
      .wmask(ut_wmask),
      .rdata(u_rdata),
      .sram_cfg(sram_cfg)
    );

    assign ut_rdata_vec[i] = u_rdata;
    for (genvar w = 0; w < WAYS; w++) begin : g_uw
      assign ld_rd_uvalid[i][w]                        = u_rdata[w * 16 + UTAG_W];
      assign ld_rd_utag[(i * WAYS + w) * UTAG_W +: UTAG_W] = u_rdata[w * 16 +: UTAG_W];
    end

`ifndef SYNTHESIS
    // Strict TRUE 1RW invariant !(re && we) on all 4 u_utag_sram macros
    assert property (@(posedge clk) disable iff (!rst_n) !(u_re && ut_we))
      else $error("[dcache_arr] u_utag_sram[%0d] 1RW violation! u_re=%b ut_we=%b", i, u_re, ut_we);
`endif
  end

`ifndef SYNTHESIS
  // Pairwise write-source exclusion & full 256x4 shadow mirror verifying Zen utag uniqueness invariant every cycle
  assert property (@(posedge clk) disable iff (!rst_n) $onehot0({fw_en, syn_inval_en, utag_rep_fire}))
    else $error("[dcache_arr] overlapping u_utag_sram write sources: fw=%b syn=%b rep=%b",
                fw_en, syn_inval_en, utag_rep_fire);
  assert property (@(posedge clk) disable iff (!rst_n) !(s1_rd_en[0] && s1_fs_utag_re))
    else $error("[dcache_arr] s1_rd_en[0] collided with s1_fs_utag_re");

  logic [SETS-1:0][WAYS-1:0]         dbg_uvalid_q;
  logic [UTAG_W-1:0]                 dbg_utag_q [SETS][WAYS];
  always_ff @(posedge clk) begin
    if (!rst_n) begin
      dbg_uvalid_q <= '0;
      for (int s = 0; s < SETS; s++) for (int w = 0; w < WAYS; w++) dbg_utag_q[s][w] <= '0;
    end else if (ut_we) begin
      for (int w = 0; w < WAYS; w++) begin
        if (ut_wmask[w]) begin
          dbg_uvalid_q[ut_waddr][w] <= ut_wdata[w * 16 + UTAG_W];
          dbg_utag_q[ut_waddr][w]   <= ut_wdata[w * 16 +: UTAG_W];
        end
      end
    end
  end
  always_ff @(posedge clk) begin
    if (rst_n) begin
      for (int s = 0; s < SETS; s++) begin
        for (int w1 = 0; w1 < WAYS; w1++) begin
          if (dbg_uvalid_q[s][w1]) begin
            for (int w2 = w1 + 1; w2 < WAYS; w2++) begin
              if (dbg_uvalid_q[s][w2] && (dbg_utag_q[s][w1] == dbg_utag_q[s][w2])) begin
                $error("[dcache_arr] Zen utag uniqueness invariant violated! set=%0d w1=%0d w2=%0d utag=%0h",
                       s, w1, w2, dbg_utag_q[s][w1]);
              end
            end
          end
        end
      end
    end
  end
`endif

endmodule
`default_nettype wire
