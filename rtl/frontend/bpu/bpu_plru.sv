// Ref: front-end/BPU/BpuFtb.h  struct PlruArray (per-set 4-way 3b / 8-way 7b tree-PLRU FF array, 1-write-port sweep)
`default_nettype none

module bpu_plru import ttg_sram_pkg::*; #(
  parameter int SETS = 1024,
  parameter int WAYS = 4
) (
  input  logic                     clk,
  input  logic                     rst_n,
  /* verilator lint_off UNUSEDSIGNAL */  // waiver: upper bits unused when SETS < 4096
  input  logic [SRAM_SWEEP_AW-1:0] rst_sw_addr,
  /* verilator lint_on UNUSEDSIGNAL */
  input  logic [$clog2(SETS)-1:0]  rd_set,
  output logic [$clog2(WAYS)-1:0]  victim_way,
  input  logic                     touch_en,
  input  logic [$clog2(SETS)-1:0]  touch_set,
  input  logic [$clog2(WAYS)-1:0]  touch_way
);

  localparam int BITS  = WAYS - 1;  // 3 for 4-way, 7 for 8-way
  localparam int SET_W = $clog2(SETS);

  if (SETS + 1 > SRAM_SWEEP_CYCLES) begin : g_too_deep
    $error("bpu_plru: SETS %0d needs SETS + 1 reset cycles > SRAM_SWEEP_CYCLES %0d",
           SETS, SRAM_SWEEP_CYCLES);
  end

  logic [BITS-1:0]  plru_q [SETS];
  logic             sweep, wr_en;
  logic [SET_W-1:0] wr_addr;
  logic [BITS-1:0]  upd_touch, wr_data;

  assign sweep   = !rst_n && (rst_sw_addr < SRAM_SWEEP_AW'(SETS));
  assign wr_en   = sweep || (rst_n && touch_en);
  assign wr_addr = sweep ? rst_sw_addr[SET_W-1:0] : touch_set;
  assign wr_data = sweep ? {BITS{1'b0}} : upd_touch;

  generate
    if (WAYS == 4) begin : g_w4
      always_comb begin
        logic [2:0] b, upd_t;
        b = plru_q[rd_set];
        if (!b[0]) victim_way = b[1] ? 2'd1 : 2'd0;
        else       victim_way = b[2] ? 2'd3 : 2'd2;

        upd_t = plru_q[touch_set];
        if (touch_way < 2'd2) begin
          upd_t[0] = 1'b1;
          upd_t[1] = (touch_way == 2'd0);
        end else begin
          upd_t[0] = 1'b0;
          upd_t[2] = (touch_way == 2'd2);
        end
        upd_touch = upd_t;
      end
    end else begin : g_w8
      always_comb begin
        logic [6:0] b, upd_t;
        b = plru_q[rd_set];
        if (!b[0]) begin
          if (!b[1]) victim_way = b[3] ? 3'd1 : 3'd0;
          else       victim_way = b[4] ? 3'd3 : 3'd2;
        end else begin
          if (!b[2]) victim_way = b[5] ? 3'd5 : 3'd4;
          else       victim_way = b[6] ? 3'd7 : 3'd6;
        end

        upd_t = plru_q[touch_set];
        if (touch_way < 3'd4) begin
          upd_t[0] = 1'b1;
          if (touch_way < 3'd2) begin
            upd_t[1] = 1'b1;
            upd_t[3] = (touch_way == 3'd0);
          end else begin
            upd_t[1] = 1'b0;
            upd_t[4] = (touch_way == 3'd2);
          end
        end else begin
          upd_t[0] = 1'b0;
          if (touch_way < 3'd6) begin
            upd_t[2] = 1'b1;
            upd_t[5] = (touch_way == 3'd4);
          end else begin
            upd_t[2] = 1'b0;
            upd_t[6] = (touch_way == 3'd6);
          end
        end
        upd_touch = upd_t;
      end
    end
  endgenerate

  always_ff @(posedge clk) begin
    if (wr_en) plru_q[wr_addr] <= wr_data;
  end

endmodule

`default_nettype wire
