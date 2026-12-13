`default_nettype none
// Ref: docs/modules/l3_async_cdc.md  Cummings dual-clock Gray-code asynchronous FIFO
// Parameterized dual-clock asynchronous FIFO with registered Gray-code pointers, 2+ stage
// async_reg synchronizers, 1D unpacked payload storage (no payload reset), and peer-reset interlock.
module ttg_async_fifo #(
  parameter int WIDTH       = 32,
  parameter int DEPTH       = 8,
  parameter int SYNC_STAGES = 2
) (
  // Write clock domain
  input  logic             wr_clk,
  input  logic             wr_rst_n,
  input  logic             wr_valid,
  output logic             wr_ready,
  input  logic [WIDTH-1:0] wr_data,
  // Read clock domain
  input  logic             rd_clk,
  input  logic             rd_rst_n,
  output logic             rd_valid,
  input  logic             rd_ready,
  output logic [WIDTH-1:0] rd_data
);

`ifndef SYNTHESIS
  if (WIDTH < 1) begin : g_err_width
    $error("ttg_async_fifo: WIDTH (%0d) must be >= 1", WIDTH);
  end
  if ((DEPTH < 2) || ((DEPTH & (DEPTH - 1)) != 0)) begin : g_err_depth
    $error("ttg_async_fifo: DEPTH (%0d) must be a power of 2 and >= 2", DEPTH);
  end
  if (SYNC_STAGES < 2) begin : g_err_sync
    $error("ttg_async_fifo: SYNC_STAGES (%0d) must be >= 2", SYNC_STAGES);
  end
`endif

  localparam int ADDR_W = $clog2(DEPTH);
  localparam int PTR_W  = ADDR_W + 1;
  localparam logic [PTR_W-1:0] FULL_XOR_MASK = (PTR_W'(2'b11) << (PTR_W - 2));

  // 1D unpacked storage array (P0-2 / EXP-094: single write port, no payload reset)
  logic [WIDTH-1:0] mem_q [DEPTH];

  // Write-domain registers
  logic [PTR_W-1:0] wptr_bin_q,  wptr_bin_d;
  logic [PTR_W-1:0] wptr_gray_q, wptr_gray_d;
  logic             full_q,      full_d;
  logic             wr_active_q;
  (* async_reg = "true" *) logic [PTR_W-1:0]       wq_rptr_sync_q [SYNC_STAGES];
  (* async_reg = "true" *) logic [SYNC_STAGES-1:0] wq_rd_active_sync_q;

  // Read-domain registers
  logic [PTR_W-1:0] rptr_bin_q,  rptr_bin_d;
  logic [PTR_W-1:0] rptr_gray_q, rptr_gray_d;
  logic             empty_q,     empty_d;
  logic             rd_active_q;
  (* async_reg = "true" *) logic [PTR_W-1:0]       rq_wptr_sync_q [SYNC_STAGES];
  (* async_reg = "true" *) logic [SYNC_STAGES-1:0] rq_wr_active_sync_q;

  // =========================================================================
  // Write Clock Domain (wr_clk / wr_rst_n)
  // =========================================================================
  logic              wr_fire;
  logic [ADDR_W-1:0] waddr;
  logic [PTR_W-1:0]  wq_rptr_gray;
  logic              wq_rd_rst_ok;

  assign wr_ready     = !full_q;
  assign wr_fire      = wr_valid && !full_q;
  assign waddr        = wptr_bin_q[ADDR_W-1:0];
  assign wq_rptr_gray = wq_rptr_sync_q[SYNC_STAGES-1];
  assign wq_rd_rst_ok = wq_rd_active_sync_q[SYNC_STAGES-1];

  always_comb begin
    wptr_bin_d  = wptr_bin_q + {{(PTR_W-1){1'b0}}, wr_fire};
    wptr_gray_d = (wptr_bin_d >> 1) ^ wptr_bin_d;
    full_d      = (!wq_rd_rst_ok) || (wptr_gray_d == (wq_rptr_gray ^ FULL_XOR_MASK));
  end

  always_ff @(posedge wr_clk) begin
    if (!wr_rst_n) begin
      wptr_bin_q          <= '0;
      wptr_gray_q         <= '0;
      full_q              <= 1'b1;
      wr_active_q         <= 1'b0;
      wq_rd_active_sync_q <= '0;
      for (int s = 0; s < SYNC_STAGES; s++) begin
        wq_rptr_sync_q[s] <= '0;
      end
    end else begin
      wptr_bin_q          <= wptr_bin_d;
      wptr_gray_q         <= wptr_gray_d;
      full_q              <= full_d;
      wr_active_q         <= 1'b1;
      wq_rd_active_sync_q <= {wq_rd_active_sync_q[SYNC_STAGES-2:0], rd_active_q};
      wq_rptr_sync_q[0]   <= rptr_gray_q;
      for (int s = 1; s < SYNC_STAGES; s++) begin
        wq_rptr_sync_q[s] <= wq_rptr_sync_q[s-1];
      end
    end
  end

  always_ff @(posedge wr_clk) begin
    if (wr_fire) begin
      mem_q[waddr] <= wr_data;
    end
  end

  // =========================================================================
  // Read Clock Domain (rd_clk / rd_rst_n)
  // =========================================================================
  logic              rd_fire;
  logic [ADDR_W-1:0] raddr;
  logic [PTR_W-1:0]  rq_wptr_gray;
  logic              rq_wr_rst_ok;

  assign rq_wptr_gray = rq_wptr_sync_q[SYNC_STAGES-1];
  assign rq_wr_rst_ok = rq_wr_active_sync_q[SYNC_STAGES-1];
  assign rd_valid     = (!empty_q) && rq_wr_rst_ok;
  assign rd_fire      = rd_ready && rd_valid;
  assign raddr        = rptr_bin_q[ADDR_W-1:0];
  assign rd_data      = rd_valid ? mem_q[raddr] : '0;

  always_comb begin
    rptr_bin_d  = rptr_bin_q + {{(PTR_W-1){1'b0}}, rd_fire};
    rptr_gray_d = (rptr_bin_d >> 1) ^ rptr_bin_d;
    empty_d     = (!rq_wr_rst_ok) || (rptr_gray_d == rq_wptr_gray);
  end

  always_ff @(posedge rd_clk) begin
    if (!rd_rst_n) begin
      rptr_bin_q          <= '0;
      rptr_gray_q         <= '0;
      empty_q             <= 1'b1;
      rd_active_q         <= 1'b0;
      rq_wr_active_sync_q <= '0;
      for (int s = 0; s < SYNC_STAGES; s++) begin
        rq_wptr_sync_q[s] <= '0;
      end
    end else begin
      rptr_bin_q          <= rptr_bin_d;
      rptr_gray_q         <= rptr_gray_d;
      empty_q             <= empty_d;
      rd_active_q         <= 1'b1;
      rq_wr_active_sync_q <= {rq_wr_active_sync_q[SYNC_STAGES-2:0], wr_active_q};
      rq_wptr_sync_q[0]   <= wptr_gray_q;
      for (int s = 1; s < SYNC_STAGES; s++) begin
        rq_wptr_sync_q[s] <= rq_wptr_sync_q[s-1];
      end
    end
  end

endmodule
`default_nettype wire
