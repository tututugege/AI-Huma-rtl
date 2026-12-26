// Ref: front-end/BPU/BpuFtb.h (AftbTab + AftbWayWrb) & BPU_pipe.h (1-Bank 1RW AFTB WrBuf=4 PAW + 1-cyc aftb_enq_q)
// 3-Block Ahead 1-Bank 1RW SRAM FTB (512 sets x 8 ways = 4096 entries, 108b/way = 864b/row -> 12x sm12_hsrf_512x72_wm)
`default_nettype none

module bpu_aftb import ttg_cfg_pkg::*; import bpu_pkg::*; import bpu_stage_pkg::*; import bpu_types_pkg::*;
  import ttg_sram_pkg::*; #(
  parameter int SETS  = AFTB_SETS,
  parameter int WAYS  = AFTB_WAYS,
  parameter int BANKS = AFTB_BANKS,
  parameter int WRBUF = AFTB_WRBUF_N,
  parameter int WRB_N = AFTB_WRB_N
) (
  input  logic                     clk,
  input  logic                     rst_n,
  input  logic [SRAM_SWEEP_AW-1:0] rst_sw_addr,
`ifdef VERILATOR
  input  sram_cfg_t                sram_cfg = DEFAULT_SRAM_CFG,
`else
  input  sram_cfg_t                sram_cfg,
`endif
  // A0 synchronous 1RW read (Prediction Always Wins; HOLD_RD0=1 holds set across stall/write cycles)
  // EXP-122: rd_yield_en (pure-FF sc_patch) yields 1-bank u_aftb read port to drain WrBuf when non-empty.
  input  logic                     rd_en,
  input  logic                     rd_yield_en,
  input  logic [XLEN_BITS-1:0]     rd_key_base,
  output aftb_set_t                rd_set_o,
  output logic                     aftb_yield_o,
  // S2 FastFill enqueue (registered internally by 1 cycle into enq_q to cut S2 bpu_eval -> bpu_aftb)
  input  aftb_enq_t                enq_i
);

  localparam int SET_W    = $clog2(SETS);
  localparam int WAY_W    = $clog2(WAYS);
  localparam int WRB_PW   = $clog2(WRB_N);
  localparam int WB_IW    = $clog2(WRBUF);
  localparam int WB_CW    = $clog2(WRBUF + 1);
  localparam int STORED_W = $bits(ftb_ent_t); // 108b
  localparam int SET_BITS = WAYS * STORED_W;  // 864b -> exact 12 x sm12_hsrf_512x72_wm

  // 1-cycle input pipeline register (S2 -> S3 enqueue; pure FF drives WRB CAM, PLRU, and WrBuf coalesce)
  aftb_enq_t enq_q;

  logic [SET_W-1:0] rd_set;
  assign rd_set = aftb_set_hash(rd_key_base);

  // 8-entry tag-only WRBypass CAM (valid, set, tag, way) preventing duplicate tags on back-to-back fills
  typedef struct packed {
    logic                  valid;
    logic [SET_W-1:0]      set;
    logic [AFTB_TAG_W-1:0] tag;
    logic [WAY_W-1:0]      way;
  } wrb_e_t;
  wrb_e_t [WRB_N-1:0] wrb_q;
  logic [WRB_PW-1:0]  wrb_ptr_q;

  logic [WRB_N-1:0] wrb_m, wrb_oh;
  logic             wrb_hit;
  logic [WAY_W-1:0] wrb_way_arr [WRB_N];
  logic [WAY_W-1:0] wrb_way;

  for (genvar i = 0; i < WRB_N; i++) begin : g_wrb
    assign wrb_m[i]       = wrb_q[i].valid && (wrb_q[i].set == enq_q.set) && (wrb_q[i].tag == enq_q.tag);
    assign wrb_way_arr[i] = wrb_q[i].way;
  end
  ttg_first_set #(.N(WRB_N)) u_wrb_fs (
    .req(wrb_m), .any(wrb_hit), .onehot(wrb_oh)
  );
  ttg_onehot_mux #(.N(WRB_N), .W(WAY_W)) u_wrb_mux (
    .sel(wrb_oh), .data(wrb_way_arr), .out(wrb_way)
  );

  // Single-port per-set 8-way tree-PLRU (512 x 7b; touched at enqueue time only)
  logic [WAY_W-1:0] plru_vic, sel_way;
  logic             enq_touch;

  assign sel_way   = wrb_hit ? wrb_way : (enq_q.hit ? enq_q.way : (enq_q.inv_v ? enq_q.inv_way : plru_vic));
  assign enq_touch = enq_q.valid && enq_q.ent.valid;

  bpu_plru #(.SETS(SETS), .WAYS(WAYS)) u_plru (
    .clk, .rst_n, .rst_sw_addr,
    .rd_set(enq_q.set), .victim_way(plru_vic),
    .touch_en(enq_touch), .touch_set(enq_q.set), .touch_way(sel_way)
  );

  // 4-entry 1RW WrBuf FIFO (Prediction Always Wins: drain head when !rd_en)
  typedef struct packed {
    logic                  valid;
    logic [SET_W-1:0]      set;
    logic [AFTB_TAG_W-1:0] tag;
    logic [WAY_W-1:0]      way;
    ftb_ent_t              ent;
  } wb_e_t;
  wb_e_t [WRBUF-1:0] wb_q, wb_d;
  logic [WB_CW-1:0]  wb_n_q, wb_n_d;

  logic             aftb_yield, sram_rd_en, do_sram_wr;
  logic [SET_W-1:0] wb_wr_set;
  logic [WAY_W-1:0] wb_wr_way;
  ftb_ent_t         wb_wr_ent;

  assign aftb_yield   = rd_en && rd_yield_en && (wb_n_q != '0);
  assign aftb_yield_o = aftb_yield;
  assign sram_rd_en   = rd_en && !aftb_yield;
  assign do_sram_wr   = !sram_rd_en && (wb_n_q != '0);
  assign wb_wr_set    = wb_q[0].set;
  assign wb_wr_way    = wb_q[0].way;
  assign wb_wr_ent    = wb_q[0].ent;

  always_comb begin
    logic coalesced;
    wb_d   = wb_q;
    wb_n_d = wb_n_q;
    if (do_sram_wr) begin
      for (int i = 0; i < WRBUF - 1; i++) wb_d[i] = wb_q[i + 1];
      wb_d[WRBUF - 1] = '0;
      wb_n_d = wb_n_q - WB_CW'(1);
    end
    coalesced = 1'b0;
    if (enq_q.valid) begin
      for (int i = 0; i < WRBUF; i++) begin
        if (!coalesced && (i < int'(wb_n_d)) && (wb_d[i].set == enq_q.set) &&
            ((wb_d[i].way == sel_way) || (wb_d[i].tag == enq_q.tag))) begin
          wb_d[i].tag = enq_q.tag;
          wb_d[i].way = sel_way;
          wb_d[i].ent = enq_q.ent;
          coalesced   = 1'b1;
        end
      end
      if (!coalesced && (int'(wb_n_d) < WRBUF)) begin
        wb_d[wb_n_d[WB_IW-1:0]] = '{valid: 1'b1, set: enq_q.set, tag: enq_q.tag, way: sel_way, ent: enq_q.ent};
        wb_n_d = wb_n_d + WB_CW'(1);
      end
    end
  end

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      enq_q     <= '0;
      wrb_q     <= '0;
      wrb_ptr_q <= '0;
      wb_q      <= '0;
      wb_n_q    <= '0;
    end else begin
      enq_q.valid <= enq_i.valid;
      if (enq_i.valid) begin
        enq_q.set     <= enq_i.set;
        enq_q.tag     <= enq_i.tag;
        enq_q.hit     <= enq_i.hit;
        enq_q.way     <= enq_i.way;
        enq_q.inv_v   <= enq_i.inv_v;
        enq_q.inv_way <= enq_i.inv_way;
        enq_q.ent     <= enq_i.ent;
      end

      if (enq_q.valid && enq_q.ent.valid) begin
        if (wrb_hit) begin
          for (int i = 0; i < WRB_N; i++) if (wrb_oh[i]) wrb_q[i].way <= sel_way;
        end else begin
          wrb_q[wrb_ptr_q] <= '{valid: 1'b1, set: enq_q.set, tag: enq_q.tag, way: sel_way};
          wrb_ptr_q        <= wrb_ptr_q + WRB_PW'(1);
        end
      end

      wb_q   <= wb_d;
      wb_n_q <= wb_n_d;
    end
  end

  // Pure 1-Bank 1RW SRAM with HOLD_RD0=1 (512 x 864b, MASK_W=8 -> exact 12 x sm12_hsrf_512x72_wm)
  logic [SET_BITS-1:0] sram_rdata, unused_clr_rd;
  bpu_sram_1rw_banked #(
    .W(SET_BITS), .DEPTH(SETS), .NB(BANKS), .MASK_W(WAYS),
    .HAS_RST(1'b0), .HAS_CLR_RD(1'b0), .HOLD_RD0(1'b1), .TAG("BPU_AFTB")
  ) u_mem (
    .bank_ce('0), .bank_read('0),
    .clk, .rst_n, .rst_sw_addr, .sram_cfg,
    .rd0_en(sram_rd_en), .rd0_addr(rd_set), .rd0_data(sram_rdata),
    .clr_rd_en(1'b0), .clr_rd_addr('0), .clr_rd_data(unused_clr_rd),
    .wr_en(do_sram_wr), .wr_addr(wb_wr_set), .wr_data({WAYS{STORED_W'(wb_wr_ent)}}), .wr_wmask(WAYS'(1) << wb_wr_way),
    .rst_wr_en(1'b0), .rst_wr_addr('0), .rst_wr_data('0), .rst_wr_wmask('0)
  );

  for (genvar w = 0; w < WAYS; w++) begin : g_unpack
    assign rd_set_o[w] = ftb_ent_t'(sram_rdata[w * STORED_W +: STORED_W]);
  end

  logic unused_ok;
  assign unused_ok = ^unused_clr_rd;

endmodule
`default_nettype wire
