`default_nettype none
// Ref: MemSubSystem/DcacheConfig.cpp  Dcache_Read/Dcache_Write/write_dcache_line
// L1D Cache Arrays (EXP-076): TRUE 6T 1RW 8-bank word-interleaved Data + 8 replicated TRUE 1RW Tag + control FFs.
// - Data: 8 word-banks (addr[5:3]) x 4 ways = 32 x ttg_sram_1rw(256, 64, MASK_W=8) -> TEM5N28HPCPLVTA256X64M4SWSO.
// - Tag : 8 replicated copies (NSLOT slots + 1 fill snapshot) x ttg_sram_1rw(256, 72, MASK_W=4) -> 256X72M4SWSO.
// - Control: 256 x 4 valid/dirty/pf FFs + 256 x 3 PLRU FFs (supports multi-slot same-set updates in slot order).
// - Strict TRUE 1RW invariant !(re && we) on all 40 SRAM macros, checked by simulation SVAs.
module dcache_arr
  import dcache_pkg::*;
  import ttg_sram_pkg::SRAM_SWEEP_AW;
  import ttg_util_pkg::ttg_plru4_touch;
(
  input  logic                 clk,
  input  logic                 rst_n,
  input  logic [SRAM_SWEEP_AW-1:0] rst_sw_addr,
  // S1 synchronous SRAM read launch (for next cycle's S2 lookup)
  input  logic [NSLOT-1:0]     s1_rd_en,                  // Tag SRAM read launch (all granted slots + pf)
  input  logic [SET_W-1:0]     s1_rd_set     [NSLOT],
  input  logic [NLD-1:0]       s1_ld_data_re,             // Data SRAM read launch (demand/retry loads only)
  input  logic [WBANK_W-1:0]   s1_rd_wbank   [NLD],
  input  logic                 s1_fs_en,
  input  logic [SET_W-1:0]     s1_fs_set,
  // S2 slot read outputs (control FFs + Tag SRAM + Data SRAM)
  input  logic [31:0]          rd_addr       [NSLOT],
  output logic [WAYS-1:0]      rd_valid      [NSLOT],
  output logic [WAYS-1:0]      rd_pf         [NSLOT],
  output logic [NSLOT*WAYS*TAG_W-1:0] rd_tag,
  output logic [NLD*WAYS*DW-1:0]      rd_data,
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
  // Line fill write (broadcast to all 8 Tag SRAMs + all 8 word-banks of fw_way)
  input  logic                 fw_en,
  input  logic [SET_W-1:0]     fw_set,
  input  logic [1:0]           fw_way,
  input  logic [TAG_W-1:0]     fw_tag,
  input  logic                 fw_dirty,
  input  logic                 fw_pf,
  input  logic [LINE_BITS-1:0] fw_data
);

  // ------------------------------------------------------------------ control FFs (256 sets x 4 ways, packed)
  logic [SETS-1:0][WAYS-1:0] valid_q;
  logic [SETS-1:0][WAYS-1:0] dirty_q;
  logic [SETS-1:0][WAYS-1:0] pf_q;
  logic [SETS-1:0][2:0]      plru_q;

  // S1-registered per-slot valid/pf read (aligned with synchronous u_tag_sram read; eliminates 7x 256:1 muxes in S2)
  logic [WAYS-1:0] rd_valid_q [NSLOT];
  logic [WAYS-1:0] rd_pf_q    [NSLOT];
  logic [WAYS-1:0] s1_pf_fwd  [NSLOT];
  always_comb begin
    for (int k = 0; k < NSLOT; k++) begin
      s1_pf_fwd[k] = pf_q[s1_rd_set[k]];
      for (int j = 0; j < NLD; j++) begin
        if (pfc_en[j] && (rd_addr[j][OFF_W +: SET_W] == s1_rd_set[k])) s1_pf_fwd[k][pfc_way[j]] = 1'b0;
      end
    end
  end
  for (genvar k = 0; k < NSLOT; k++) begin : g_ctrl_rd
    assign rd_valid[k] = rd_valid_q[k];
    assign rd_pf[k]    = rd_pf_q[k];
  end
  assign fs_valid = valid_q[fs_set];
  assign fs_dirty = dirty_q[fs_set];
  assign fs_plru  = plru_q[fs_set];

  // Targeted <=8-port same-set merged PLRU update (slot order 0..NSLOT-1 then fw_en, matching Dcache_Write)
  localparam int NPLRU = NSLOT + 1;
  logic [NPLRU-1:0] plru_en, plru_last;
  logic [SET_W-1:0] plru_set [NPLRU];
  logic [1:0]       plru_way [NPLRU];
  logic [2:0]       plru_val [NPLRU];
  always_comb begin
    for (int k = 0; k < NSLOT; k++) begin
      plru_en[k]  = lu_en[k];
      plru_set[k] = rd_addr[k][OFF_W +: SET_W];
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

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      valid_q <= '0;
      dirty_q <= '0;
      pf_q    <= '0;
      plru_q  <= '0;
      for (int k = 0; k < NSLOT; k++) begin
        rd_valid_q[k] <= '0;
        rd_pf_q[k]    <= '0;
      end
    end else begin
      for (int k = 0; k < NLD; k++) begin
        if (pfc_en[k]) pf_q[rd_addr[k][OFF_W +: SET_W]][pfc_way[k]] <= 1'b0;
      end
      for (int p = 0; p < NST; p++) begin
        if (st_dirty_en[p]) dirty_q[st_dirty_set[p]][st_dirty_way[p]] <= 1'b1;
      end
      if (fw_en) begin
        valid_q[fw_set][fw_way] <= 1'b1;
        dirty_q[fw_set][fw_way] <= fw_dirty;
        pf_q[fw_set][fw_way]    <= fw_pf;
      end
      for (int p = 0; p < NPLRU; p++) begin
        if (plru_last[p]) plru_q[plru_set[p]] <= plru_val[p];
      end
      for (int k = 0; k < NSLOT; k++) begin
        if (s1_rd_en[k]) begin
          rd_valid_q[k] <= valid_q[s1_rd_set[k]];
          rd_pf_q[k]    <= s1_pf_fwd[k];
        end
      end
    end
  end

`ifndef SYNTHESIS
  logic [NSLOT-1:0] s1_rd_en_q;
  always_ff @(posedge clk) s1_rd_en_q <= rst_n ? s1_rd_en : '0;
  for (genvar k = 0; k < NSLOT; k++) begin : g_sva_rv
    assert property (@(posedge clk) disable iff (!rst_n)
      s1_rd_en_q[k] |-> (rd_valid_q[k] == valid_q[rd_addr[k][OFF_W +: SET_W]] &&
                         rd_pf_q[k]    == pf_q[rd_addr[k][OFF_W +: SET_W]]));
  end
`endif

  // ------------------------------------------------------------------ 8 replicated TRUE 1RW Tag SRAMs (256 x 72)
  logic [WAYS-1:0]            tag_wmask;
  logic [WAYS*TAG_W-1:0]      tag_wdata;
  assign tag_wmask = WAYS'(1) << fw_way;
  assign tag_wdata = {WAYS{fw_tag}};

  for (genvar k = 0; k < NSLOT; k++) begin : g_tag_slot
    logic                  t_en, t_we;
    logic [SET_W-1:0]      t_addr;
    logic [WAYS*TAG_W-1:0] t_rdata;
    assign t_en   = s1_rd_en[k] || fw_en;
    assign t_we   = fw_en;
    assign t_addr = fw_en ? fw_set : s1_rd_set[k];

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
      .rdata(t_rdata)
    );

    assign rd_tag[k * WAYS * TAG_W +: WAYS * TAG_W] = t_rdata;

`ifndef SYNTHESIS
    assert property (@(posedge clk) disable iff (!rst_n) !(s1_rd_en[k] && fw_en));
`endif
  end

  logic                  fs_t_en, fs_t_we;
  logic [SET_W-1:0]      fs_t_addr;
  logic [WAYS*TAG_W-1:0] fs_t_rdata;
  assign fs_t_en   = s1_fs_en || fw_en;
  assign fs_t_we   = fw_en;
  assign fs_t_addr = fw_en ? fw_set : s1_fs_set;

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
    .rdata(fs_t_rdata)
  );
  for (genvar w = 0; w < WAYS; w++) begin : g_fs_tw
    assign fs_tag[w] = fs_t_rdata[w * TAG_W +: TAG_W];
  end
`ifndef SYNTHESIS
  assert property (@(posedge clk) disable iff (!rst_n) !(s1_fs_en && fw_en));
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
          ld_rset_b = ld_rset_b | s1_rd_set[i];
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
`endif

    for (genvar w = 0; w < WAYS; w++) begin : g_dway
      logic             fw_we_bw, swb_we_bw, d_we, d_en;
      logic [SET_W-1:0] d_addr;
      logic [DW-1:0]    d_wdata;
      logic [SBW-1:0]   d_wmask;

      assign fw_we_bw  = fw_en && (fw_way == 2'(w));
      assign swb_we_bw = swb_wr_en[b] && (swb_wr_way[b] == 2'(w));
      assign d_we      = fw_we_bw || swb_we_bw;
      assign d_en      = data_re_b || d_we;
      assign d_addr    = d_we ? (fw_we_bw ? fw_set : swb_wr_set[b]) : data_rset_b;
      assign d_wdata   = fw_we_bw ? fw_data[b * DW +: DW] : swb_wr_data[b];
      assign d_wmask   = fw_we_bw ? {SBW{1'b1}} : swb_wr_strb[b];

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
        .rdata(dbank_rdata[b * WAYS + w])
      );

      assign fs_line[w][b * DW +: DW] = dbank_rdata[b * WAYS + w];

`ifndef SYNTHESIS
      // Strict TRUE 1RW mutual exclusion on every Data SRAM macro
      assert property (@(posedge clk) disable iff (!rst_n) !(data_re_b && d_we));
      assert property (@(posedge clk) disable iff (!rst_n) !(fw_we_bw && swb_we_bw));
`endif
    end
  end

  // ---- word-bank outputs -> S2 load slots (8:1 64-bit mux per way) ----
  for (genvar i = 0; i < NLD; i++) begin : g_ld_out
    logic [WBANK_W-1:0] wb;
    assign wb = rd_addr[i][SB_OFF +: WBANK_W];
    for (genvar w = 0; w < WAYS; w++) begin : g_ld_w
      assign rd_data[(i * WAYS + w) * DW +: DW] = dbank_rdata[{wb, 2'(w)}];
    end
  end

endmodule
`default_nettype wire
