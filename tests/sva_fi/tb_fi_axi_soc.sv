`default_nettype none

module fi_tb (
  input logic clk,
  input logic rst_n
);
  int fault_id;
  initial begin
    fault_id = 0;
    void'($value$plusargs("FAULT=%d", fault_id));
  end

  int cyc;
  always_ff @(posedge clk) begin
    if (!rst_n) cyc <= 0;
    else        cyc <= cyc + 1;
  end

  logic        arvalid, arready, rvalid, rready, rlast;
  logic [3:0]  arid, rid;
  logic [31:0] araddr;
  logic [7:0]  arlen;
  logic [63:0] rdata;
  logic        awvalid, awready, wvalid, wready, wlast, bvalid, bready;
  logic [3:0]  awid, bid;
  logic [31:0] awaddr;
  logic [7:0]  awlen;
  logic [63:0] wdata;
  logic [7:0]  wstrb;
  logic [1:0]  bresp;

  sva_axi_soc #(
    .DATA_W    (64),
    .ADDR_W    (32),
    .ID_W      (4),
    .MAX_OUT   (8),
    .HAS_RLAST (1'b1),
    .NAME      ("fi_axi4")
  ) u_axi (.*);

  always_comb begin
    arvalid = 1'b0; arready = 1'b1; arid = 4'd0; araddr = 32'h8000_0000; arlen = 8'd0;
    rvalid  = 1'b0; rready  = 1'b1; rid  = 4'd0; rdata  = 64'h0;        rlast = 1'b0;
    awvalid = 1'b0; awready = 1'b1; awid = 4'd0; awaddr = 32'h8000_1000; awlen = 8'd0;
    wvalid  = 1'b0; wready  = 1'b1; wdata = 64'h0; wstrb = 8'hFF;       wlast = 1'b0;
    bvalid  = 1'b0; bready  = 1'b1; bid  = 4'd0; bresp  = 2'b00;

    if (fault_id == 0) begin
      // Clean 2-beat read (AR cyc 2, stalled cyc 2->3) + 2-beat write (AW cyc 2, W cyc 2..3, B cyc 4)
      if (cyc == 2) begin
        arvalid = 1'b1; arready = 1'b0; arid = 4'd1; araddr = 32'h8000_0040; arlen = 8'd1;
        awvalid = 1'b1; awready = 1'b1; awid = 4'd2; awaddr = 32'h8000_0080; awlen = 8'd1;
        wvalid  = 1'b1; wready  = 1'b1; wdata = 64'h11; wlast = 1'b0;
      end else if (cyc == 3) begin
        arvalid = 1'b1; arready = 1'b1; arid = 4'd1; araddr = 32'h8000_0040; arlen = 8'd1;
        wvalid  = 1'b1; wready  = 1'b1; wdata = 64'h22; wlast = 1'b1;
      end else if (cyc == 4) begin
        rvalid  = 1'b1; rready  = 1'b1; rid  = 4'd1; rdata = 64'hAA; rlast = 1'b0;
        bvalid  = 1'b1; bready  = 1'b1; bid  = 4'd2; bresp = 2'b00;
      end else if (cyc == 5) begin
        rvalid  = 1'b1; rready  = 1'b1; rid  = 4'd1; rdata = 64'hBB; rlast = 1'b1;
      end
    end else if (fault_id == 1) begin
      // FAULT 1: AWADDR changes while AWVALID=1 && AWREADY=0
      if (cyc == 4) begin
        awvalid = 1'b1; awready = 1'b0; awid = 4'd1; awaddr = 32'h8000_1000; awlen = 8'd0;
      end else if (cyc == 5) begin
        awvalid = 1'b1; awready = 1'b1; awid = 4'd1; awaddr = 32'h8000_2000; awlen = 8'd0;
      end
    end else if (fault_id == 2) begin
      // FAULT 2: WLAST asserted on beat 2 when AWLEN=3 (4 beats expected)
      if (cyc == 4) begin
        awvalid = 1'b1; awready = 1'b1; awid = 4'd2; awaddr = 32'h8000_1000; awlen = 8'd3;
        wvalid  = 1'b1; wready  = 1'b1; wdata = 64'h1; wlast = 1'b0;
      end else if (cyc == 5) begin
        wvalid  = 1'b1; wready  = 1'b1; wdata = 64'h2; wlast = 1'b1; // early WLAST!
      end
    end else if (fault_id == 3) begin
      // FAULT 3: RLAST asserted on beat 2 when ARLEN=3 (4 beats expected)
      if (cyc == 4) begin
        arvalid = 1'b1; arready = 1'b1; arid = 4'd3; araddr = 32'h8000_0000; arlen = 8'd3;
      end else if (cyc == 5) begin
        rvalid  = 1'b1; rready  = 1'b1; rid  = 4'd3; rdata = 64'h1; rlast = 1'b0;
      end else if (cyc == 6) begin
        rvalid  = 1'b1; rready  = 1'b1; rid  = 4'd3; rdata = 64'h2; rlast = 1'b1; // early RLAST!
      end
    end else if (fault_id == 4) begin
      // FAULT 4: Orphan BVALID with 0 outstanding writes
      if (cyc == 4) begin
        bvalid = 1'b1; bready = 1'b1; bid = 4'd5; bresp = 2'b00;
      end
    end
  end

  always_ff @(posedge clk) begin
    if (rst_n && cyc == 15) $finish;
  end
endmodule
`default_nettype wire
