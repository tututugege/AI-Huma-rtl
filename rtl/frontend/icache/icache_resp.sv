// Ref: front-end/icache/ICacheTop.cpp  eval_true_glue
`default_nettype none

// Cuts the fetch group out of the 64-byte line answered by the I-cache (RVC: halfword slots).  Lane i is the halfword
// (pc[5:1] + i) of the line; a lane is on while that halfword is inside the line.  The 32-bit window of lane i is
// {lane i+1, lane i} (the front end assembles it), so only one upper halfword is given: the one above lane 15
// (0 when lane 15 is off, i.e. the group ends at the end of the line).  An uncached answer is one word = two lanes.
// A page fault marks every lane on + faulting with the low half of a NOP; an off lane is the low half of a NOP too.
// Wave 1-C A4-part1: predecode pure-FF resp_pc[5:1] into a 32-bit one-hot base_oh once at t=0, zero-gate wire-rotate
// into per-lane balanced one-hot muxes (trimmed to (32-i):1 for lanes 2..15, 16:1 for fetch_up16) to minimize late
// Data SRAM Q (resp_line) -> fetch_half / fetch_up16 delay with zero 5-bit adders.
module icache_resp import icache_pkg::*; import ttg_cfg_pkg::*; (
  input  logic                   resp_valid,
  input  logic [XLEN_BITS-1:0]   resp_pc,
  input  logic                   resp_page_fault,
  input  logic                   resp_single_word,
  input  logic [IC_LINE_W-1:0]   resp_line,
  output logic [XLEN_BITS-1:0]   fetch_pc,
  output logic [15:0]            fetch_half [FETCH_WIDTH],
  output logic [15:0]            fetch_up16,       // halfword above lane 15 (0 unless lane 15 is on, no fault)
  output logic [FETCH_WIDTH-1:0] page_fault_inst,
  output logic [FETCH_WIDTH-1:0] inst_valid
);

  localparam logic [15:0] INST_NOP_LO = 16'h0013;
  localparam int          IC_HALVES   = IC_LINE_W / 16;

  assign fetch_pc = resp_valid ? resp_pc : '0;

  logic [15:0]          half [IC_HALVES];
  logic [IC_OFF_W-2:0]  base;
  logic [IC_HALVES-1:0] base_oh, any_oh;
  logic [IC_HALVES-3:0] norm_oh;
  logic                 norm_data_en, sw_data_en, any_data_en;

  for (genvar h = 0; h < IC_HALVES; h++) begin : g_h
    assign half[h] = resp_line[16 * h +: 16];
  end
  assign base         = resp_pc[IC_OFF_W-1:1];
  assign base_oh      = IC_HALVES'(1) << base;
  assign norm_data_en = resp_valid && !resp_single_word && !resp_page_fault;
  assign sw_data_en   = resp_valid &&  resp_single_word && !resp_page_fault;
  assign any_data_en  = resp_valid && !resp_page_fault;
  assign norm_oh      = norm_data_en ? base_oh[IC_HALVES-3:0] : '0;
  assign any_oh       = any_data_en  ? base_oh : '0;

  for (genvar i = 0; i < FETCH_WIDTH; i++) begin : g_lane
    logic        in_line, lane_on, data_en;
    logic [15:0] raw_half;

    if (i == 0) begin : g_inl0
      assign in_line = 1'b1;
    end else begin : g_inl
      assign in_line = (base <= (IC_OFF_W - 1)'(IC_HALVES - 1 - i));
    end
    assign lane_on            = resp_valid && (resp_single_word ? (i < 2) : in_line);
    assign inst_valid[i]      = lane_on;
    assign page_fault_inst[i] = lane_on && resp_page_fault;
    assign data_en            = lane_on && !resp_page_fault;

    if (i < 2) begin : g_full
      // Lanes 0..1 may wrap on resp_single_word (base==31, i==1 -> half[0]); select across all 32 halfwords.
      logic [IC_HALVES-1:0] sel_oh;
      for (genvar h = 0; h < IC_HALVES; h++) begin : g_sel
        localparam int B = (h - i + IC_HALVES) % IC_HALVES;
        assign sel_oh[h] = (h >= i) ? any_oh[B] : (sw_data_en && base_oh[B]);
      end
      ttg_onehot_mux #(.N(IC_HALVES), .W(16)) u_mux (.sel(sel_oh), .data(half), .out(raw_half));
    end else begin : g_tri
      // Lanes 2..15 are active only on !resp_single_word && base <= 31-i => half[i..31] directly (no wrap, no adder).
      localparam int M = IC_HALVES - i;
      logic [M-1:0] sel_oh;
      logic [15:0]  sub_half [M];
      for (genvar k = 0; k < M; k++) begin : g_sel
        assign sel_oh[k]   = norm_oh[k];
        assign sub_half[k] = half[i + k];
      end
      ttg_onehot_mux #(.N(M), .W(16)) u_mux (.sel(sel_oh), .data(sub_half), .out(raw_half));
    end

    // When data_en == 0, sel_oh == '0 so raw_half == 16'h0; OR in INST_NOP_LO (only 3 bits set: 0, 1, 4).
    assign fetch_half[i] = raw_half | (data_en ? 16'h0 : INST_NOP_LO);
  end

  // lane 15 on => !resp_single_word && base <= 16; base == 16 maps to 0 above line, so base[4]==0 reads half[16..31].
  logic [FETCH_WIDTH-1:0] up_sel_oh;
  logic [15:0]            hi_half [FETCH_WIDTH];
  for (genvar k = 0; k < FETCH_WIDTH; k++) begin : g_up
    assign up_sel_oh[k] = norm_oh[k];
    assign hi_half[k]   = half[FETCH_WIDTH + k];
  end
  ttg_onehot_mux #(.N(FETCH_WIDTH), .W(16)) u_up_mux (.sel(up_sel_oh), .data(hi_half), .out(fetch_up16));

endmodule

`default_nettype wire
