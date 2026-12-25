`default_nettype none
// Ref: (new common primitive) single-port synchronous 1RW SRAM; the model keeps plain arrays
// Single-port synchronous 1RW SRAM primitive (no reset on memory array).
// - INIT_SWEEP=1 (default): while rst_n is low the array is cleared to INIT_VAL, one address per cycle
//   (docs/modules/common.md 4.1); the reset must last DEPTH + 1 cycles (ttg_rst_sweep). No `initial` values:
//   simulation, synthesis and silicon start the same.
// - Default (Verilator sim / Yosys SYNTH_MEM=1): clean 1D array inferred as $mem_v2.
// - `ifdef SYNTH_SMIC12_SRAM: direct instantiation of real 12nm PDK SFe LVT-periphery 1RW macros
//   (HS RF 1p11sasrl128s, HS SRAM 1p11sassl01ms, HD&P SRAM 1p11sadcl02ms, Extreme HD SRAM 1p11sadel02ms).
module ttg_sram_1rw import ttg_sram_pkg::*; #(
  parameter int    DEPTH  = 256,
  parameter int    WIDTH  = 64,
  parameter int    MASK_W = 1,
  /* verilator lint_off UNUSEDPARAM */
  parameter logic [WIDTH-1:0] INIT_VAL = '0,
  parameter bit    INIT_SWEEP = 1'b1,
  parameter [255:0] TAG   = "GENERIC"
  /* verilator lint_on UNUSEDPARAM */
) (
  input  logic                     clk,
  input  logic                     rst_n,
  /* verilator lint_off UNUSEDSIGNAL */  // waiver: upper bits unused when DEPTH < 4096 or INIT_SWEEP=0
  input  logic [SRAM_SWEEP_AW-1:0] rst_sw_addr,
  /* verilator lint_on UNUSEDSIGNAL */
  input  logic                     en,
  input  logic                     we,
  input  logic [$clog2(DEPTH)-1:0] addr,
  input  logic [WIDTH-1:0]         wdata,
  input  logic [MASK_W-1:0]        wmask,
  output logic [WIDTH-1:0]         rdata,
`ifdef VERILATOR
  input  sram_cfg_t                sram_cfg = DEFAULT_SRAM_CFG
`else
  input  sram_cfg_t                sram_cfg
`endif
);

  /* verilator lint_off UNUSEDPARAM */
  localparam int SEG_W = WIDTH / MASK_W;
  /* verilator lint_on UNUSEDPARAM */

  // ---- reset sweep: INIT_VAL -> mem[rst_sw_addr] while !rst_n (4-state safe, zero local counter) ----
  localparam int AW = $clog2(DEPTH);
  logic          sweep;
  logic          en_i, we_i;
  logic [AW-1:0] addr_i;
  logic [WIDTH-1:0]  wdata_i;
  logic [MASK_W-1:0] wmask_i;
  assign sweep   = INIT_SWEEP && !rst_n && (rst_sw_addr < SRAM_SWEEP_AW'(DEPTH));
  assign en_i    = sweep ? 1'b1 : en;
  assign we_i    = sweep ? 1'b1 : we;
  assign addr_i  = sweep ? rst_sw_addr[AW-1:0] : addr;
  assign wdata_i = sweep ? INIT_VAL : wdata;
  assign wmask_i = sweep ? {MASK_W{1'b1}} : wmask;
  if (INIT_SWEEP) begin : g_sweep_chk
    if (DEPTH + 1 > SRAM_SWEEP_CYCLES) begin : g_too_deep
      $error("ttg_sram_1rw %0s: DEPTH %0d needs DEPTH + 1 reset cycles > SRAM_SWEEP_CYCLES %0d",
             TAG, DEPTH, SRAM_SWEEP_CYCLES);
    end
  end

`ifdef SYNTH_SMIC12_SRAM
  /* verilator lint_off UNUSEDSIGNAL */  // waiver: 12nm-PDK macro width padding (q_p/q_hi) & unmasked bit_wmask
  // Expand segment write mask to per-bit active-high WEM for 12nm PDK SFe 1RW macros
  logic [WIDTH-1:0] bit_wmask;
  always_comb begin
    for (int m = 0; m < MASK_W; m++) begin
      bit_wmask[m * SEG_W +: SEG_W] = {SEG_W{wmask_i[m]}};
    end
  end

  if (DEPTH <= 16) begin : g_small_ff
    logic [WIDTH-1:0] mem_q [DEPTH];
    logic [WIDTH-1:0] rdata_q;
    always_ff @(posedge clk) begin
      if (en_i) begin
        if (we_i) begin
          mem_q[addr_i] <= (mem_q[addr_i] & ~bit_wmask) | (wdata_i & bit_wmask);
        end else begin
          rdata_q <= mem_q[addr_i];
        end
      end
    end
    assign rdata = rdata_q;
    logic unused_sram_cfg;
    assign unused_sram_cfg = ^sram_cfg;

  end else if ((DEPTH == 4096) && (WIDTH == 272) && (MASK_W == 1)) begin : g_4096x272
    // L3 Tag+Meta: single 12nm-PDK HD&P 1RW SRAM (1p11sadcl02ms, LVT periphery)
    sm12_hdsram_4096x272 u_macro (
      .CLK(clk), .ME(en_i), .WE(we_i && wmask_i[0]), .ADR(addr_i), .D(wdata_i), .Q(rdata),
      .TEST1(sram_cfg.test1), .TEST_RNM(1'b0), .RME(sram_cfg.rme), .RM(sram_cfg.rm), .LS(1'b0), .BC1(1'b0), .BC2(1'b0)
    );

  end else if (DEPTH == 4096) begin : g_4096x256_wm
    // L3 Data (4096x512, MASK_W=1 or 64): 2x 12nm-PDK Extreme-HD 1RW SRAM (1p11sadel02ms, LVT periphery).
    // When MASK_W==1, .WEM is tied high locally at macro pins (eliminating 8,192 slice WEM wires).
    localparam int NT = (WIDTH + 255) / 256;
    for (genvar t = 0; t < NT; t++) begin : g_t
      localparam int LO = t * 256;
      localparam int SW = ((LO + 256) <= WIDTH) ? 256 : (WIDTH - LO);
      logic [255:0] d_p, wem_p, q_p;
      always_comb begin
        d_p   = '0;
        d_p[SW-1:0] = wdata_i[LO +: SW];
        if (MASK_W == 1) begin
          wem_p = {256{1'b1}};
        end else begin
          wem_p = '0;
          wem_p[SW-1:0] = bit_wmask[LO +: SW];
        end
      end
      sm12_ehdsram_4096x256_wm u_macro (
        .CLK(clk), .ME(en_i), .WE((MASK_W == 1) ? (we_i && wmask_i[0]) : we_i),
        .ADR(addr_i), .D(d_p), .WEM(wem_p), .Q(q_p),
        .TEST1(sram_cfg.test1), .TEST_RNM(1'b0), .RME(sram_cfg.rme), .RM(sram_cfg.rm),
        .WA(3'd0), .WPULSE(3'd0), .LS(1'b0), .BC1(1'b0), .BC2(1'b0)
      );
      assign rdata[LO +: SW] = q_p[SW-1:0];
    end

  end else if ((DEPTH == 1024) && (WIDTH == 256) && (MASK_W == 1)) begin : g_1024x256
    // L1I Data (1024x256): single 12nm-PDK HS 1RW SRAM (1p11sassl01ms, LVT periphery)
    sm12_hssram_1024x256 u_macro (
      .CLK(clk), .ME(en_i), .WE(we_i && wmask_i[0]), .ADR(addr_i), .D(wdata_i), .Q(rdata),
      .TEST1(sram_cfg.test1), .TEST_RNM(1'b0), .RME(sram_cfg.rme), .RM(sram_cfg.rm), .LS(1'b0), .BC1(1'b0), .BC2(1'b0)
    );

  end else if ((DEPTH == 1024) && (WIDTH <= 32)) begin : g_1024x32_wm
    logic [31:0] d_p, wem_p, q_p;
    always_comb begin
      d_p   = '0;
      wem_p = '0;
      d_p[WIDTH-1:0]   = wdata_i;
      wem_p[WIDTH-1:0] = bit_wmask;
    end
    sm12_hssram_1024x32_wm u_macro (
      .CLK(clk), .ME(en_i), .WE(we_i), .ADR(addr_i), .D(d_p), .WEM(wem_p), .Q(q_p),
      .TEST1(sram_cfg.test1), .TEST_RNM(1'b0), .RME(sram_cfg.rme), .RM(sram_cfg.rm), .LS(1'b0), .BC1(1'b0), .BC2(1'b0)
    );
    assign rdata = q_p[WIDTH-1:0];

  end else if (DEPTH == 1024) begin : g_1024x64_wm
    localparam int NT = (WIDTH + 63) / 64;
    for (genvar t = 0; t < NT; t++) begin : g_t
      localparam int LO = t * 64;
      localparam int SW = ((LO + 64) <= WIDTH) ? 64 : (WIDTH - LO);
      logic [63:0] d_p, wem_p, q_p;
      always_comb begin
        d_p   = '0;
        wem_p = '0;
        d_p[SW-1:0]   = wdata_i[LO +: SW];
        wem_p[SW-1:0] = bit_wmask[LO +: SW];
      end
      sm12_hssram_1024x64_wm u_macro (
        .CLK(clk), .ME(en_i), .WE(we_i), .ADR(addr_i), .D(d_p), .WEM(wem_p), .Q(q_p),
        .TEST1(sram_cfg.test1), .TEST_RNM(1'b0), .RME(sram_cfg.rme), .RM(sram_cfg.rm), .LS(1'b0), .BC1(1'b0), .BC2(1'b0)
      );
      assign rdata[LO +: SW] = q_p[SW-1:0];
    end

  end else if ((DEPTH == 512) && (WIDTH <= 8)) begin : g_512x8_wm
    logic [7:0] d_p, wem_p, q_p;
    always_comb begin
      d_p   = '0;
      wem_p = '0;
      d_p[WIDTH-1:0]   = wdata_i;
      wem_p[WIDTH-1:0] = bit_wmask;
    end
    sm12_hsrf_512x8_wm u_macro (
      .CLK(clk), .ME(en_i), .WE(we_i), .ADR(addr_i), .D(d_p), .WEM(wem_p), .Q(q_p),
      .TEST1(sram_cfg.test1), .TEST_RNM(1'b0), .RME(sram_cfg.rme), .RM(sram_cfg.rm), .LS(1'b0), .BC1(1'b0), .BC2(1'b0)
    );
    assign rdata = q_p[WIDTH-1:0];

  end else if ((DEPTH == 512) && (WIDTH == 168) && (MASK_W == 1)) begin : g_512x168
    // L2 Tag+Meta (PA32): single 12nm-PDK HS 1RW RF (1p11sasrl128s, LVT periphery)
    sm12_hsrf_512x168 u_macro (
      .CLK(clk), .ME(en_i), .WE(we_i && wmask_i[0]), .ADR(addr_i), .D(wdata_i), .Q(rdata),
      .TEST1(sram_cfg.test1), .TEST_RNM(1'b0), .RME(sram_cfg.rme), .RM(sram_cfg.rm), .LS(1'b0), .BC1(1'b0), .BC2(1'b0)
    );

  end else if ((DEPTH == 512) && (WIDTH > 168) && (WIDTH <= 240) && (MASK_W == 1)) begin : g_512x168_72
    // L2 Tag+Meta (512x200 under PA36, 1-cycle path): 1x sm12_hsrf_512x168 + 1x sm12_hsrf_512x72_wm (240b >= 200b)
    // Saves -18.35k um^2 (-19.9%) and recovers +115 ps t_CK2Q (0.520 -> 0.405 ns) vs sm12_hssram_512x256.
    localparam int HI_W = WIDTH - 168;
    logic [167:0] q_lo;
    logic [71:0]  d_hi, wem_hi, q_hi;
    always_comb begin
      d_hi           = '0;
      wem_hi         = '0;
      d_hi[HI_W-1:0] = wdata_i[168 +: HI_W];
      wem_hi[HI_W-1:0] = {HI_W{1'b1}};
    end
    sm12_hsrf_512x168 u_macro_lo (
      .CLK(clk), .ME(en_i), .WE(we_i && wmask_i[0]), .ADR(addr_i), .D(wdata_i[167:0]), .Q(q_lo),
      .TEST1(sram_cfg.test1), .TEST_RNM(1'b0), .RME(sram_cfg.rme), .RM(sram_cfg.rm), .LS(1'b0), .BC1(1'b0), .BC2(1'b0)
    );
    sm12_hsrf_512x72_wm u_macro_hi (
      .CLK(clk), .ME(en_i), .WE(we_i && wmask_i[0]), .ADR(addr_i), .D(d_hi), .WEM(wem_hi), .Q(q_hi),
      .TEST1(sram_cfg.test1), .TEST_RNM(1'b0), .RME(sram_cfg.rme), .RM(sram_cfg.rm), .LS(1'b0), .BC1(1'b0), .BC2(1'b0)
    );
    assign rdata = {q_hi[HI_W-1:0], q_lo};

  end else if ((DEPTH == 512) && (WIDTH > 240) && (MASK_W == 1)) begin : g_512x256
    // L2 Data (512x512: 2x): 12nm-PDK HS 1RW SRAM (1p11sassl01ms, LVT periphery)
    localparam int NT = (WIDTH + 255) / 256;
    for (genvar t = 0; t < NT; t++) begin : g_t
      localparam int LO = t * 256;
      localparam int SW = ((LO + 256) <= WIDTH) ? 256 : (WIDTH - LO);
      logic [255:0] d_p, q_p;
      always_comb begin
        d_p = '0;
        d_p[SW-1:0] = wdata_i[LO +: SW];
      end
      sm12_hssram_512x256 u_macro (
        .CLK(clk), .ME(en_i), .WE(we_i && wmask_i[0]), .ADR(addr_i), .D(d_p), .Q(q_p),
        .TEST1(sram_cfg.test1), .TEST_RNM(1'b0), .RME(sram_cfg.rme), .RM(sram_cfg.rm), .LS(1'b0), .BC1(1'b0), .BC2(1'b0)
      );
      assign rdata[LO +: SW] = q_p[SW-1:0];
    end

  end else if ((DEPTH == 512) && (WIDTH > 72) && (WIDTH <= 80)) begin : g_512x72_8_wm
    // L2TLB 4KB STLB (512x74 under PA36): 1x sm12_hsrf_512x72_wm + 1x sm12_hsrf_512x8_wm (80b >= 74b)
    localparam int HI_W = WIDTH - 72;
    logic [71:0] q_lo;
    logic [7:0]  d_hi, wem_hi, q_hi;
    always_comb begin
      d_hi            = '0;
      wem_hi          = '0;
      d_hi[HI_W-1:0]  = wdata_i[72 +: HI_W];
      wem_hi[HI_W-1:0] = bit_wmask[72 +: HI_W];
    end
    sm12_hsrf_512x72_wm u_macro_lo (
      .CLK(clk), .ME(en_i), .WE(we_i), .ADR(addr_i), .D(wdata_i[71:0]), .WEM(bit_wmask[71:0]), .Q(q_lo),
      .TEST1(sram_cfg.test1), .TEST_RNM(1'b0), .RME(sram_cfg.rme), .RM(sram_cfg.rm), .LS(1'b0), .BC1(1'b0), .BC2(1'b0)
    );
    sm12_hsrf_512x8_wm u_macro_hi (
      .CLK(clk), .ME(en_i), .WE(we_i), .ADR(addr_i), .D(d_hi), .WEM(wem_hi), .Q(q_hi),
      .TEST1(sram_cfg.test1), .TEST_RNM(1'b0), .RME(sram_cfg.rme), .RM(sram_cfg.rm), .LS(1'b0), .BC1(1'b0), .BC2(1'b0)
    );
    assign rdata = {q_hi[HI_W-1:0], q_lo};

  end else if (DEPTH == 512) begin : g_512x72_wm
    localparam int NT = (WIDTH + 71) / 72;
    for (genvar t = 0; t < NT; t++) begin : g_t
      localparam int LO = t * 72;
      localparam int SW = ((LO + 72) <= WIDTH) ? 72 : (WIDTH - LO);
      logic [71:0] d_p, wem_p, q_p;
      always_comb begin
        d_p   = '0;
        wem_p = '0;
        d_p[SW-1:0]   = wdata_i[LO +: SW];
        wem_p[SW-1:0] = bit_wmask[LO +: SW];
      end
      sm12_hsrf_512x72_wm u_macro (
        .CLK(clk), .ME(en_i), .WE(we_i), .ADR(addr_i), .D(d_p), .WEM(wem_p), .Q(q_p),
        .TEST1(sram_cfg.test1), .TEST_RNM(1'b0), .RME(sram_cfg.rme), .RM(sram_cfg.rm), .LS(1'b0), .BC1(1'b0), .BC2(1'b0)
      );
      assign rdata[LO +: SW] = q_p[SW-1:0];
    end

  end else if ((DEPTH == 256) && (WIDTH > 72) && (MASK_W == 1)) begin : g_256x140_tile
    // L1I Data (256x256: 2x), L2 Bingo PHT-L (256x138: 1x), BPU u_rf_rec (256x337: 3x), BPU u_rec bank (256x839: 6x):
    // 12nm-PDK HS 1RW RF (256x140, ~0.28ns Taa)
    localparam int NT = (WIDTH + 139) / 140;
    for (genvar t = 0; t < NT; t++) begin : g_t
      localparam int LO = t * 140;
      localparam int SW = ((LO + 140) <= WIDTH) ? 140 : (WIDTH - LO);
      logic [139:0] d_p, q_p;
      always_comb begin
        d_p = '0;
        d_p[SW-1:0] = wdata_i[LO +: SW];
      end
      sm12_hsrf_256x140 u_macro (
        .CLK(clk), .ME(en_i), .WE(we_i && wmask_i[0]), .ADR(addr_i), .D(d_p), .Q(q_p),
        .TEST1(sram_cfg.test1), .TEST_RNM(1'b0), .RME(sram_cfg.rme), .RM(sram_cfg.rm), .LS(1'b0), .BC1(1'b0), .BC2(1'b0)
      );
      assign rdata[LO +: SW] = q_p[SW-1:0];
    end

  end else if ((DEPTH == 256) && (WIDTH > 80) && (WIDTH <= 128)) begin : g_256x64_wm_2x
    // L1D VIPT 24-bit Full-PPN Tag (256x96 under PA36, MASK_W=4): 2x sm12_hsrf_256x64_wm (128b >= 96b)
    for (genvar t = 0; t < 2; t++) begin : g_t
      localparam int LO = t * 64;
      localparam int SW = ((LO + 64) <= WIDTH) ? 64 : (WIDTH - LO);
      logic [63:0] d_p, wem_p, q_p;
      always_comb begin
        d_p   = '0;
        wem_p = '0;
        d_p[SW-1:0]   = wdata_i[LO +: SW];
        wem_p[SW-1:0] = bit_wmask[LO +: SW];
      end
      sm12_hsrf_256x64_wm u_macro (
        .CLK(clk), .ME(en_i), .WE(we_i), .ADR(addr_i), .D(d_p), .WEM(wem_p), .Q(q_p),
        .TEST1(sram_cfg.test1), .TEST_RNM(1'b0), .RME(sram_cfg.rme), .RM(sram_cfg.rm), .LS(1'b0), .BC1(1'b0), .BC2(1'b0)
      );
      assign rdata[LO +: SW] = q_p[SW-1:0];
    end

  end else if ((DEPTH == 256) && (WIDTH > 72)) begin : g_256x80_wm
    // L1D VIPT 20-bit Full-PPN Tag (256x80, MASK_W=4): 12nm-PDK HS 1RW RF (sm12_hsrf_256x80_wm)
    localparam int NT = (WIDTH + 79) / 80;
    for (genvar t = 0; t < NT; t++) begin : g_t
      localparam int LO = t * 80;
      localparam int SW = ((LO + 80) <= WIDTH) ? 80 : (WIDTH - LO);
      logic [79:0] d_p, wem_p, q_p;
      always_comb begin
        d_p   = '0;
        wem_p = '0;
        d_p[SW-1:0]   = wdata_i[LO +: SW];
        wem_p[SW-1:0] = bit_wmask[LO +: SW];
      end
      sm12_hsrf_256x80_wm u_macro (
        .CLK(clk), .ME(en_i), .WE(we_i), .ADR(addr_i), .D(d_p), .WEM(wem_p), .Q(q_p),
        .TEST1(sram_cfg.test1), .TEST_RNM(1'b0), .RME(sram_cfg.rme), .RM(sram_cfg.rm), .LS(1'b0), .BC1(1'b0), .BC2(1'b0)
      );
      assign rdata[LO +: SW] = q_p[SW-1:0];
    end

  end else if ((DEPTH == 256) && (WIDTH > 64)) begin : g_256x72_wm
    // L1D Tag (256x72, MASK_W=4): 12nm-PDK HS 1RW RF
    localparam int NT = (WIDTH + 71) / 72;
    for (genvar t = 0; t < NT; t++) begin : g_t
      localparam int LO = t * 72;
      localparam int SW = ((LO + 72) <= WIDTH) ? 72 : (WIDTH - LO);
      logic [71:0] d_p, wem_p, q_p;
      always_comb begin
        d_p   = '0;
        wem_p = '0;
        d_p[SW-1:0]   = wdata_i[LO +: SW];
        wem_p[SW-1:0] = bit_wmask[LO +: SW];
      end
      sm12_hsrf_256x72_wm u_macro (
        .CLK(clk), .ME(en_i), .WE(we_i), .ADR(addr_i), .D(d_p), .WEM(wem_p), .Q(q_p),
        .TEST1(sram_cfg.test1), .TEST_RNM(1'b0), .RME(sram_cfg.rme), .RM(sram_cfg.rm), .LS(1'b0), .BC1(1'b0), .BC2(1'b0)
      );
      assign rdata[LO +: SW] = q_p[SW-1:0];
    end

  end else if (DEPTH == 256) begin : g_256x64_wm
    // L1D Data (256x64, MASK_W=8): 12nm-PDK HS 1RW RF
    localparam int NT = (WIDTH + 63) / 64;
    for (genvar t = 0; t < NT; t++) begin : g_t
      localparam int LO = t * 64;
      localparam int SW = ((LO + 64) <= WIDTH) ? 64 : (WIDTH - LO);
      logic [63:0] d_p, wem_p, q_p;
      always_comb begin
        d_p   = '0;
        wem_p = '0;
        d_p[SW-1:0]   = wdata_i[LO +: SW];
        wem_p[SW-1:0] = bit_wmask[LO +: SW];
      end
      sm12_hsrf_256x64_wm u_macro (
        .CLK(clk), .ME(en_i), .WE(we_i), .ADR(addr_i), .D(d_p), .WEM(wem_p), .Q(q_p),
        .TEST1(sram_cfg.test1), .TEST_RNM(1'b0), .RME(sram_cfg.rme), .RM(sram_cfg.rm), .LS(1'b0), .BC1(1'b0), .BC2(1'b0)
      );
      assign rdata[LO +: SW] = q_p[SW-1:0];
    end

  end else if ((DEPTH == 128) && (WIDTH > 64) && (WIDTH <= 136) && (MASK_W == 1)) begin : g_128x136
    // L2 Bingo PHT-S (128x133): single 12nm-PDK HS 1RW RF
    logic [135:0] d_p, q_p;
    always_comb begin
      d_p = '0;
      d_p[WIDTH-1:0] = wdata_i;
    end
    sm12_hsrf_128x136 u_macro (
      .CLK(clk), .ME(en_i), .WE(we_i && wmask_i[0]), .ADR(addr_i), .D(d_p), .Q(q_p),
      .TEST1(sram_cfg.test1), .TEST_RNM(1'b0), .RME(sram_cfg.rme), .RM(sram_cfg.rm), .LS(1'b0), .BC1(1'b0), .BC2(1'b0)
    );
    assign rdata = q_p[WIDTH-1:0];

  end else if (DEPTH == 128) begin : g_128x64_wm
    localparam int NT = (WIDTH + 63) / 64;
    for (genvar t = 0; t < NT; t++) begin : g_t
      localparam int LO = t * 64;
      localparam int SW = ((LO + 64) <= WIDTH) ? 64 : (WIDTH - LO);
      logic [63:0] d_p, wem_p, q_p;
      always_comb begin
        d_p   = '0;
        wem_p = '0;
        d_p[SW-1:0]   = wdata_i[LO +: SW];
        wem_p[SW-1:0] = bit_wmask[LO +: SW];
      end
      sm12_hsrf_128x64_wm u_macro (
        .CLK(clk), .ME(en_i), .WE(we_i), .ADR(addr_i), .D(d_p), .WEM(wem_p), .Q(q_p),
        .TEST1(sram_cfg.test1), .TEST_RNM(1'b0), .RME(sram_cfg.rme), .RM(sram_cfg.rm), .LS(1'b0), .BC1(1'b0), .BC2(1'b0)
      );
      assign rdata[LO +: SW] = q_p[SW-1:0];
    end

  end else if ((DEPTH <= 64) && (WIDTH <= 32)) begin : g_64x32_wm
    logic [5:0]  a_p;
    logic [31:0] d_p, wem_p, q_p;
    always_comb begin
      a_p   = '0;
      a_p[$clog2(DEPTH)-1:0] = addr_i;
      d_p   = '0;
      wem_p = '0;
      d_p[WIDTH-1:0]   = wdata_i;
      wem_p[WIDTH-1:0] = bit_wmask;
    end
    sm12_hsrf_64x32_wm u_macro (
      .CLK(clk), .ME(en_i), .WE(we_i), .ADR(a_p), .D(d_p), .WEM(wem_p), .Q(q_p),
      .TEST1(sram_cfg.test1), .TEST_RNM(1'b0), .RME(sram_cfg.rme), .RM(sram_cfg.rm), .LS(1'b0), .BC1(1'b0), .BC2(1'b0)
    );
    assign rdata = q_p[WIDTH-1:0];

  end else if (DEPTH <= 64) begin : g_64x64_wm
    localparam int NT = (WIDTH + 63) / 64;
    logic [5:0] a_p;
    always_comb begin
      a_p = '0;
      a_p[$clog2(DEPTH)-1:0] = addr_i;
    end
    for (genvar t = 0; t < NT; t++) begin : g_t
      localparam int LO = t * 64;
      localparam int SW = ((LO + 64) <= WIDTH) ? 64 : (WIDTH - LO);
      logic [63:0] d_p, wem_p, q_p;
      always_comb begin
        d_p   = '0;
        wem_p = '0;
        d_p[SW-1:0]   = wdata_i[LO +: SW];
        wem_p[SW-1:0] = bit_wmask[LO +: SW];
      end
      sm12_hsrf_64x64_wm u_macro (
        .CLK(clk), .ME(en_i), .WE(we_i), .ADR(a_p), .D(d_p), .WEM(wem_p), .Q(q_p),
        .TEST1(sram_cfg.test1), .TEST_RNM(1'b0), .RME(sram_cfg.rme), .RM(sram_cfg.rm), .LS(1'b0), .BC1(1'b0), .BC2(1'b0)
      );
      assign rdata[LO +: SW] = q_p[SW-1:0];
    end

  end else begin : g_tiled_1024x64_wm
    // Deep fallback (e.g., SOC_SRAM_64KB 8192x64): bank-tiled 12nm-PDK HS 1RW 1024x64 macros
    localparam int NB  = (DEPTH + 1023) / 1024;
    localparam int NT  = (WIDTH + 63) / 64;
    localparam int BKW = (NB > 1) ? $clog2(NB) : 1;
    logic [9:0]       sub_a;
    logic [BKW-1:0]   bk_sel, bk_q;
    logic [WIDTH-1:0] q_bk [NB];
    always_comb begin
      sub_a  = 10'(addr_i);
      bk_sel = (NB > 1) ? BKW'(addr_i >> 10) : BKW'(0);
    end
    for (genvar b = 0; b < NB; b++) begin : g_b
      logic bank_en;
      assign bank_en = en_i && (bk_sel == BKW'(b));
      for (genvar t = 0; t < NT; t++) begin : g_t
        localparam int LO = t * 64;
        localparam int SW = ((LO + 64) <= WIDTH) ? 64 : (WIDTH - LO);
        logic [63:0] d_p, wem_p, q_p;
        always_comb begin
          d_p   = '0;
          wem_p = '0;
          d_p[SW-1:0]   = wdata_i[LO +: SW];
          wem_p[SW-1:0] = bit_wmask[LO +: SW];
        end
        sm12_hssram_1024x64_wm u_macro (
          .CLK(clk), .ME(bank_en), .WE(we_i), .ADR(sub_a), .D(d_p), .WEM(wem_p), .Q(q_p),
          .TEST1(sram_cfg.test1), .TEST_RNM(1'b0), .RME(sram_cfg.rme), .RM(sram_cfg.rm),
          .LS(1'b0), .BC1(1'b0), .BC2(1'b0)
        );
        assign q_bk[b][LO +: SW] = q_p[SW-1:0];
      end
    end
    always_ff @(posedge clk) begin
      if (!rst_n)          bk_q <= '0;
      else if (en_i && !we_i) bk_q <= bk_sel;
    end
    assign rdata = q_bk[bk_q];
  end
  /* verilator lint_on UNUSEDSIGNAL */
`else
  logic [WIDTH-1:0] mem_q [DEPTH];
  logic [WIDTH-1:0] rdata_q;

  if (MASK_W == 1) begin : g_whole
    always_ff @(posedge clk) begin
      if (en_i) begin
        if (we_i) begin
          if (wmask_i[0]) mem_q[addr_i] <= wdata_i;
        end else begin
          rdata_q <= mem_q[addr_i];
        end
      end
    end
  end else begin : g_masked
    logic [WIDTH-1:0] bit_mask;
    always_comb begin
      for (int m = 0; m < MASK_W; m++) begin
        bit_mask[m * SEG_W +: SEG_W] = {SEG_W{wmask_i[m]}};
      end
    end
    always_ff @(posedge clk) begin
      if (en_i) begin
        if (we_i) begin
          mem_q[addr_i] <= (mem_q[addr_i] & ~bit_mask) | (wdata_i & bit_mask);
        end else begin
          rdata_q <= mem_q[addr_i];
        end
      end
    end
  end

  assign rdata = rdata_q;
  logic unused_sram_cfg;
  assign unused_sram_cfg = ^sram_cfg;
`endif

endmodule
`default_nettype wire
