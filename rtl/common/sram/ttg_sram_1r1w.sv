`default_nettype none
// Ref: (new common primitive) pseudo dual-port synchronous 1R1W SRAM; the model keeps plain arrays
// Pseudo dual-port synchronous 1R1W SRAM primitive (no reset on memory array).
// - INIT_SWEEP=1 (default): while rst_n is low the array is cleared to INIT_VAL through the write port, one
//   address per cycle (docs/modules/common.md 4.1); the reset must last DEPTH + 1 cycles (ttg_rst_sweep).
// - Write-first: a same-cycle R/W to the same address forwards the newly written segments to rdata (every
//   instance needs this; the read-first variant was removed on 2026-11-28).
// - Default (Verilator sim / Yosys SYNTH_MEM=1): clean 1D array inferred as $mem_v2.
// - `ifdef SYNTH_SMIC12_SRAM: real SMIC 12nm SFe 2-port 1R1W RF macro (2p11sacul128s, LVT periphery).
module ttg_sram_1r1w import ttg_sram_pkg::*; #(
  parameter int    DEPTH       = 256,
  parameter int    WIDTH       = 64,
  parameter int    MASK_W      = 1,
  /* verilator lint_off UNUSEDPARAM */
  parameter logic [WIDTH-1:0] INIT_VAL = '0,
  parameter bit    INIT_SWEEP  = 1'b1,
  parameter [255:0] TAG        = "GENERIC"
  /* verilator lint_on UNUSEDPARAM */
) (
  input  logic                     clk,
  input  logic                     rst_n,
  /* verilator lint_off UNUSEDSIGNAL */  // waiver: upper bits unused when DEPTH < 4096 or INIT_SWEEP=0
  input  logic [SRAM_SWEEP_AW-1:0] rst_sw_addr,
  /* verilator lint_on UNUSEDSIGNAL */
  input  logic                     re,
  input  logic [$clog2(DEPTH)-1:0] raddr,
  output logic [WIDTH-1:0]         rdata,
  input  logic                     we,
  input  logic [$clog2(DEPTH)-1:0] waddr,
  input  logic [WIDTH-1:0]         wdata,
  input  logic [MASK_W-1:0]        wmask,
`ifdef VERILATOR
  input  sram_cfg_t                sram_cfg = DEFAULT_SRAM_CFG
`else
  input  sram_cfg_t                sram_cfg
`endif
);

  /* verilator lint_off UNUSEDPARAM */
  localparam int SEG_W = WIDTH / MASK_W;
  /* verilator lint_on UNUSEDPARAM */

  // ---- reset sweep: INIT_VAL -> mem[rst_sw_addr] via write port while !rst_n (4-state safe) ----
  localparam int AW = $clog2(DEPTH);
  logic          sweep;
  logic          re_i, we_i;
  logic [AW-1:0] raddr_i, waddr_i;
  logic [WIDTH-1:0]  wdata_i;
  logic [MASK_W-1:0] wmask_i;
  assign sweep   = INIT_SWEEP && !rst_n && (rst_sw_addr < SRAM_SWEEP_AW'(DEPTH));
  assign re_i    = sweep ? 1'b0 : re;
  assign raddr_i = raddr;
  assign we_i    = sweep ? 1'b1 : we;
  assign waddr_i = sweep ? rst_sw_addr[AW-1:0] : waddr;
  assign wdata_i = sweep ? INIT_VAL : wdata;
  assign wmask_i = sweep ? {MASK_W{1'b1}} : wmask;
  if (INIT_SWEEP) begin : g_sweep_chk
    if (DEPTH + 1 > SRAM_SWEEP_CYCLES) begin : g_too_deep
      $error("ttg_sram_1r1w %0s: DEPTH %0d needs DEPTH + 1 reset cycles > SRAM_SWEEP_CYCLES %0d",
             TAG, DEPTH, SRAM_SWEEP_CYCLES);
    end
  end

`ifdef SYNTH_SMIC12_SRAM
  // Real SMIC 12nm SFe 2-port 1R1W RF macro mapping (2p11sacul128s, LVT periphery, ZERO blackbox).
  if ((DEPTH * WIDTH) <= 1024) begin : g_small_ff
    logic [WIDTH-1:0] mem_q [DEPTH];
    logic [WIDTH-1:0] rdata_q;
    logic [WIDTH-1:0] bit_mask;
    logic             same_addr;
    assign same_addr = re_i && we_i && (raddr_i == waddr_i);
    always_comb begin
      for (int m = 0; m < MASK_W; m++) begin
        bit_mask[m * SEG_W +: SEG_W] = {SEG_W{wmask_i[m]}};
      end
    end
    always_ff @(posedge clk) begin
      if (we_i) begin
        mem_q[waddr_i] <= (mem_q[waddr_i] & ~bit_mask) | (wdata_i & bit_mask);
      end
      if (re_i) begin
        if (same_addr)
          rdata_q <= (mem_q[raddr_i] & ~bit_mask) | (wdata_i & bit_mask);
        else
          rdata_q <= mem_q[raddr_i];
      end
    end
    assign rdata = rdata_q;
    logic unused_sram_cfg;
    assign unused_sram_cfg = ^sram_cfg;
  end else if (DEPTH <= 64) begin : g_2prf_64x64_wm
    localparam int NT = (WIDTH + 63) / 64;
    logic [WIDTH-1:0] bit_wmask, m_rdata;
    logic [5:0]       ra_p, wa_p;
    always_comb begin
      for (int m = 0; m < MASK_W; m++) begin
        bit_wmask[m * SEG_W +: SEG_W] = {SEG_W{wmask_i[m]}};
      end
      ra_p = '0;
      wa_p = '0;
      ra_p[AW-1:0] = raddr_i;
      wa_p[AW-1:0] = waddr_i;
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
      sm12_2prf_64x64_wm u_macro (
        .CLK(clk), .MEA(we_i), .WEA(we_i), .ADRA(wa_p), .DA(d_p), .WEMA(wem_p),
        .MEB(re_i), .ADRB(ra_p), .QB(q_p),
        .RME(sram_cfg.rme), .RM(sram_cfg.rm), .TEST_RNM(1'b0), .LS(1'b0), .BC1(1'b0), .BC2(1'b0),
        .TEST1(sram_cfg.test1), .TESTRWM(1'b0)
      );
      assign m_rdata[LO +: SW] = q_p[SW-1:0];
    end
    logic              same_q;
    logic [MASK_W-1:0] wmask_q;
    logic [WIDTH-1:0]  wdata_q;
    always_ff @(posedge clk) begin
      if (!rst_n) begin
        same_q  <= 1'b0;
        wmask_q <= '0;
        wdata_q <= '0;
      end else begin
        same_q <= re_i && we_i && (raddr_i == waddr_i);
        if (re_i && we_i && (raddr_i == waddr_i)) begin
          wmask_q <= wmask_i;
          wdata_q <= wdata_i;
        end
      end
    end
    always_comb begin
      rdata = m_rdata;
      if (same_q) begin
        for (int m = 0; m < MASK_W; m++) begin
          if (wmask_q[m]) rdata[m * SEG_W +: SEG_W] = wdata_q[m * SEG_W +: SEG_W];
        end
      end
    end
  end else begin : g_2prf_tiled
    // Depth-tiled true 2-port 1R1W using sm12_2prf_64x64_wm (never degrade 1R1W to single-port 1RW).
    if ((DEPTH % 64) != 0) begin : g_bad_depth
      $error("ttg_sram_1r1w %0s: DEPTH %0d > 64 must be a multiple of 64 for 2PRF tiling", TAG, DEPTH);
    end
    localparam int NB = DEPTH / 64;
    localparam int BW = $clog2(NB);
    localparam int NT = (WIDTH + 63) / 64;
    logic [WIDTH-1:0] bit_wmask;
    logic [WIDTH-1:0] bk_rdata [NB];
    logic [BW-1:0]    r_bk, w_bk, r_bk_q;
    always_comb begin
      for (int m = 0; m < MASK_W; m++) begin
        bit_wmask[m * SEG_W +: SEG_W] = {SEG_W{wmask_i[m]}};
      end
      r_bk = raddr_i[AW-1:6];
      w_bk = waddr_i[AW-1:6];
    end
    for (genvar b = 0; b < NB; b++) begin : g_b
      logic b_we, b_re;
      assign b_we = we_i && (w_bk == BW'(b));
      assign b_re = re_i && (r_bk == BW'(b));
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
        sm12_2prf_64x64_wm u_macro (
          .CLK(clk), .MEA(b_we), .WEA(b_we), .ADRA(waddr_i[5:0]), .DA(d_p), .WEMA(wem_p),
          .MEB(b_re), .ADRB(raddr_i[5:0]), .QB(q_p),
          .RME(sram_cfg.rme), .RM(sram_cfg.rm), .TEST_RNM(1'b0), .LS(1'b0), .BC1(1'b0), .BC2(1'b0),
          .TEST1(sram_cfg.test1), .TESTRWM(1'b0)
        );
        assign bk_rdata[b][LO +: SW] = q_p[SW-1:0];
      end
    end
    logic              same_q;
    logic [MASK_W-1:0] wmask_q;
    logic [WIDTH-1:0]  wdata_q;
    always_ff @(posedge clk) begin
      if (!rst_n) begin
        r_bk_q  <= '0;
        same_q  <= 1'b0;
        wmask_q <= '0;
        wdata_q <= '0;
      end else begin
        if (re_i) r_bk_q <= r_bk;
        same_q <= re_i && we_i && (raddr_i == waddr_i);
        if (re_i && we_i && (raddr_i == waddr_i)) begin
          wmask_q <= wmask_i;
          wdata_q <= wdata_i;
        end
      end
    end
    always_comb begin
      rdata = bk_rdata[r_bk_q];
      if (same_q) begin
        for (int m = 0; m < MASK_W; m++) begin
          if (wmask_q[m]) rdata[m * SEG_W +: SEG_W] = wdata_q[m * SEG_W +: SEG_W];
        end
      end
    end
  end
`else
  logic [WIDTH-1:0] mem_q [DEPTH];
  logic [WIDTH-1:0] rdata_q;
  logic             same_addr;
  assign same_addr = re_i && we_i && (raddr_i == waddr_i);

  if (MASK_W == 1) begin : g_whole
    always_ff @(posedge clk) begin
      if (we_i && wmask_i[0]) mem_q[waddr_i] <= wdata_i;
      if (re_i) begin
        if (same_addr && wmask_i[0]) rdata_q <= wdata_i;
        else                         rdata_q <= mem_q[raddr_i];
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
      if (we_i) begin
        mem_q[waddr_i] <= (mem_q[waddr_i] & ~bit_mask) | (wdata_i & bit_mask);
      end
      if (re_i) begin
        if (same_addr)
          rdata_q <= (mem_q[raddr_i] & ~bit_mask) | (wdata_i & bit_mask);
        else
          rdata_q <= mem_q[raddr_i];
      end
    end
  end

  assign rdata = rdata_q;
  logic unused_sram_cfg;
  assign unused_sram_cfg = ^sram_cfg;
`endif

endmodule
`default_nettype wire
