`default_nettype none
// Ref: MemSubSystem/MemSubsystem.cpp  AxiLlcTableRuntime (data/meta/valid/repl tables, lookup_latency = 3); repl =
// SRRIP state
// Hardware memories: synchronous 1R1W SRAMs (ttg_sram_1r1w, write-first). Read index launches at p1_q
// (tick t+1) so SRAM outputs arrive at tick t+2, get bypassed with any stage-2/4 write (tw_s24) targeting p2_q,
// and are registered into lk_*_q for tick t+3 (lookup_latency = 3, zero cycle diff, removes SRAM Q from stage 3).
module axi_llc_tables
  import axi_llc_pkg::*;
(
  input  logic clk,
  input  logic rst_n,
  input  logic rd_req,
  input  logic [SB-1:0] rd_set,
  input  tw_t tw,
  input  tw_t tw_s24,                          // stage 2/4 write only (stage 3 is idle whenever pv_q[1] == 1)
  output logic lk_ok,
  output logic [WAYS-1:0] lk_v,
  output logic [WAYS-1:0] lk_d,
  output logic [WAYS-1:0] lk_pf,
  output logic [WAYS-1:0][TAGW-1:0] lk_t,
  output logic [WAYS-1:0][511:0] lk_line,
  output logic [RB-1:0] lk_repl
);
  // read index pipeline: p1 launches sync SRAM read (t+1) -> p2 captures+bypasses (t+2) -> lk_*_q valid at t+3
  logic [2:0]    pv_q;
  logic [SB-1:0] p1_q, p2_q;

  always_ff @(posedge clk) begin
    if (!rst_n) pv_q <= '0;
    else        pv_q <= {pv_q[1:0], rd_req};
    p1_q <= rd_set;
    p2_q <= p1_q;
  end

  // 1-cycle write pipeline register (tw_q): drives all SRAM write ports from pure FFs (0 cycle diff via t+2 bypass)
  tw_t              tw_q;
  logic [WAYS-1:0]  way_we_q, way_mask_q;
  logic             pf_we_q;
  always_ff @(posedge clk) begin
    if (!rst_n) begin
      tw_q.line_en <= 1'b0;
      tw_q.pf_clr  <= 1'b0;
      tw_q.repl_en <= 1'b0;
      way_we_q     <= '0;
      way_mask_q   <= '0;
      pf_we_q      <= 1'b0;
    end else begin
      tw_q.line_en <= tw.line_en;
      tw_q.pf_clr  <= tw.pf_clr;
      tw_q.repl_en <= tw.repl_en;
      way_mask_q   <= WAYS'(1) << tw.way;
      way_we_q     <= tw.line_en ? (WAYS'(1) << tw.way) : '0;
      pf_we_q      <= tw.line_en || tw.pf_clr;
    end
    if (tw.line_en || tw.pf_clr || tw.repl_en) begin
      tw_q.set   <= tw.set;
      tw_q.way   <= tw.way;
      tw_q.dirty <= tw.dirty;
      tw_q.pf    <= tw.pf;
      tw_q.tag   <= tw.tag;
      tw_q.repl  <= tw.repl;
    end
    if (tw.line_en) tw_q.data <= tw.data;
  end

  logic [WAYS-1:0] s_v, s_d, s_pf;
  logic [WAYS-1:0][TAGW-1:0] s_t;
  logic [WAYS-1:0][511:0] s_line;
  logic [RB-1:0] s_repl;

  // Data & tag SRAM banks: one 1R1W SRAM per way (all write pins driven directly by FFs)
  for (genvar w = 0; w < WAYS; w++) begin : g_way
    ttg_sram_1r1w #(
      .DEPTH      (SETS),
      .WIDTH      (512),
      .MASK_W     (1),
      .TAG        ("LLC_DATA")
    ) u_data_sram (
      .clk  (clk), .rst_n(rst_n),
      .re   (pv_q[0]),
      .raddr(p1_q),
      .rdata(s_line[w]),
      .we   (way_we_q[w]),
      .waddr(tw_q.set),
      .wdata(tw_q.data),
      .wmask(1'b1)
    );

    ttg_sram_1r1w #(
      .DEPTH      (SETS),
      .WIDTH      (TAGW),
      .MASK_W     (1),
      .TAG        ("LLC_TAG")
    ) u_tag_sram (
      .clk  (clk), .rst_n(rst_n),
      .re   (pv_q[0]),
      .raddr(p1_q),
      .rdata(s_t[w]),
      .we   (way_we_q[w]),
      .waddr(tw_q.set),
      .wdata(tw_q.tag),
      .wmask(1'b1)
    );
  end

  // Per-set metadata SRAMs (valid / dirty / pf with per-way bit mask, plus SRRIP repl)
  ttg_sram_1r1w #(
    .DEPTH      (SETS),
    .WIDTH      (WAYS),
    .MASK_W     (WAYS),
    .TAG        ("LLC_VALID")
  ) u_valid_sram (
    .clk  (clk), .rst_n(rst_n),
    .re   (pv_q[0]),
    .raddr(p1_q),
    .rdata(s_v),
    .we   (tw_q.line_en),
    .waddr(tw_q.set),
    .wdata({WAYS{1'b1}}),
    .wmask(way_mask_q)
  );

  ttg_sram_1r1w #(
    .DEPTH      (SETS),
    .WIDTH      (WAYS),
    .MASK_W     (WAYS),
    .TAG        ("LLC_DIRTY")
  ) u_dirty_sram (
    .clk  (clk), .rst_n(rst_n),
    .re   (pv_q[0]),
    .raddr(p1_q),
    .rdata(s_d),
    .we   (tw_q.line_en),
    .waddr(tw_q.set),
    .wdata({WAYS{tw_q.dirty}}),
    .wmask(way_mask_q)
  );

  ttg_sram_1r1w #(
    .DEPTH      (SETS),
    .WIDTH      (WAYS),
    .MASK_W     (WAYS),
    .TAG        ("LLC_PF")
  ) u_pf_sram (
    .clk  (clk), .rst_n(rst_n),
    .re   (pv_q[0]),
    .raddr(p1_q),
    .rdata(s_pf),
    .we   (pf_we_q),
    .waddr(tw_q.set),
    .wdata({WAYS{tw_q.line_en ? tw_q.pf : 1'b0}}),
    .wmask(way_mask_q)
  );

  ttg_sram_1r1w #(
    .DEPTH      (SETS),
    .WIDTH      (RB),
    .MASK_W     (1),
    .TAG        ("LLC_REPL")
  ) u_repl_sram (
    .clk  (clk), .rst_n(rst_n),
    .re   (pv_q[0]),
    .raddr(p1_q),
    .rdata(s_repl),
    .we   (tw_q.repl_en),
    .waddr(tw_q.set),
    .wdata(tw_q.repl),
    .wmask(1'b1)
  );

  // Stage t+2 capture + tw_q (t+1 write) & tw_s24 (t+2 write) bypass -> pure FF outputs for stage 3 (tick t+3)
  logic [WAYS-1:0]           lk_v_q, lk_d_q, lk_pf_q;
  logic [WAYS-1:0][TAGW-1:0] lk_t_q;
  logic [WAYS-1:0][511:0]    lk_line_q;
  logic [RB-1:0]             lk_repl_q;
  logic                      q_same, q_line, q_pf_clr, q_repl;
  logic                      byp_same_set, byp_line, byp_pf_clr, byp_repl;

  assign q_same       = (tw_q.set == p2_q);
  assign q_line       = tw_q.line_en && q_same;
  assign q_pf_clr     = tw_q.pf_clr  && q_same;
  assign q_repl       = tw_q.repl_en && q_same;
  assign byp_same_set = (tw_s24.set == p2_q);
  assign byp_line     = tw_s24.line_en && byp_same_set;
  assign byp_pf_clr   = tw_s24.pf_clr  && byp_same_set;
  assign byp_repl     = tw_s24.repl_en && byp_same_set;

  always_ff @(posedge clk) begin
    if (pv_q[1]) begin
      for (int w = 0; w < WAYS; w++) begin
        if (byp_line && (tw_s24.way == WB'(w))) begin
          lk_v_q[w]    <= 1'b1;
          lk_d_q[w]    <= tw_s24.dirty;
          lk_pf_q[w]   <= tw_s24.pf;
          lk_t_q[w]    <= tw_s24.tag;
          lk_line_q[w] <= tw_s24.data;
        end else if (q_line && (tw_q.way == WB'(w))) begin
          lk_v_q[w]    <= 1'b1;
          lk_d_q[w]    <= tw_q.dirty;
          lk_pf_q[w]   <= (byp_pf_clr && (tw_s24.way == WB'(w))) ? 1'b0 : tw_q.pf;
          lk_t_q[w]    <= tw_q.tag;
          lk_line_q[w] <= tw_q.data;
        end else begin
          lk_v_q[w]    <= s_v[w];
          lk_d_q[w]    <= s_d[w];
          lk_pf_q[w]   <= ((byp_pf_clr && (tw_s24.way == WB'(w))) ||
                           (q_pf_clr && (tw_q.way == WB'(w)))) ? 1'b0 : s_pf[w];
          lk_t_q[w]    <= s_t[w];
          lk_line_q[w] <= s_line[w];
        end
      end
      lk_repl_q <= byp_repl ? tw_s24.repl : (q_repl ? tw_q.repl : s_repl);
    end
  end

  assign lk_ok   = pv_q[2];
  assign lk_v    = lk_v_q;
  assign lk_d    = lk_d_q;
  assign lk_pf   = lk_pf_q;
  assign lk_t    = lk_t_q;
  assign lk_line = lk_line_q;
  assign lk_repl = lk_repl_q;
endmodule

`default_nettype wire
