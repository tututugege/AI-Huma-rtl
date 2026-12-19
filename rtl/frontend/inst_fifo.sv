// Ref: front-end/fifo/instruction_FIFO.cpp  instruction_FIFO_comb + model; front-end/front_fifo_ports.h  FrontFifo
`default_nettype none

// instruction_FIFO: queue of predecoded fetch groups (fused A+B + optional intact Block A fallback).
// One cycle, in this order: clear (refetch) -> push wr_entry if wr_en -> pop the head if rd_en.
// The read port shows the head as it was at the START of the cycle (a push this cycle is not visible);
// rd_entry is only meaningful when !empty. full / empty / size are functions of the START-of-cycle occupancy.
// Writing into a completely full queue (without refetch) is illegal (the C++ model exit(1)s on overflow).
module inst_fifo import ttg_cfg_pkg::*; import front_pkg::*; import bpu_pkg::*; (
  input  logic             clk,
  input  logic             rst_n,
  input  logic             refetch,
  input  logic             rd_en,
  input  logic             wr_en,
  input  inst_fifo_entry_t wr_entry,
  output inst_fifo_entry_t rd_entry,
  output logic             full,
  output logic             empty,
  output logic [$clog2(INST_FIFO_DEPTH + 1)-1:0] size
);

  localparam int DEPTH    = INST_FIFO_DEPTH;
  localparam int PTR_W    = $clog2(DEPTH);
  localparam int CNT_W    = $clog2(DEPTH + 1);
  localparam int IC_OFF_W = $clog2(ICACHE_LINE_SIZE);

  // ---- Wave 4 W4-9: Write-side pre-decode (16-lane RVC expand + branch kind + Kogge-Stone start_a/b) ----
  /* verilator lint_off UNUSEDSIGNAL */
  function automatic logic [KIND_W-1:0] decode_br_kind(input logic [31:0] inst);
    logic is_jal, is_branch, is_jalr, rd_ra, is_ret;
    logic [KIND_W-1:0] k;
    is_jal    = (inst[6:0] == OPCODE_JAL);
    is_branch = (inst[6:0] == OPCODE_BRANCH);
    is_jalr   = (inst[6:0] == OPCODE_JALR);
    rd_ra     = (inst[11:7] == 5'd1);
    is_ret    = (inst[19:15] == 5'd1) && (inst[11:7] == 5'd0) && (inst[31:20] == 12'd0);
    k         = BR_NONCTL;
    if (is_branch) k = BR_DIRECT;
    if (is_jal)    k = rd_ra ? BR_CALL : BR_JAL;
    if (is_jalr)   k = is_ret ? BR_RET : rd_ra ? BR_ICALL : BR_IDIRECT;
    return k;
  endfunction
  /* verilator lint_on UNUSEDSIGNAL */

  function automatic logic [FETCH_WIDTH-1:0] scan_starts(input logic [FETCH_WIDTH-1:0] gen,
                                                         input logic [FETCH_WIDTH-1:0] vmask);
    logic [FETCH_WIDTH-1:0] out;
    logic [FETCH_WIDTH-1:0] h0, p0, h1, p1, h2, p2, h3, p3, h4, p4;
    for (int i = 0; i < FETCH_WIDTH; i++) begin
      h0[i] = gen[i];
      p0[i] = 1'(i & 1);
    end
    for (int i = 0; i < FETCH_WIDTH; i++) begin
      h1[i] = (i >= 1) ? (h0[i] || h0[i - 1]) : h0[i];
      p1[i] = (i >= 1) ? (h0[i] ? p0[i] : p0[i - 1]) : p0[i];
    end
    for (int i = 0; i < FETCH_WIDTH; i++) begin
      h2[i] = (i >= 2) ? (h1[i] || h1[i - 2]) : h1[i];
      p2[i] = (i >= 2) ? (h1[i] ? p1[i] : p1[i - 2]) : p1[i];
    end
    for (int i = 0; i < FETCH_WIDTH; i++) begin
      h3[i] = (i >= 4) ? (h2[i] || h2[i - 4]) : h2[i];
      p3[i] = (i >= 4) ? (h2[i] ? p2[i] : p2[i - 4]) : p2[i];
    end
    for (int i = 0; i < FETCH_WIDTH; i++) begin
      h4[i] = (i >= 8) ? (h3[i] || h3[i - 8]) : h3[i];
      p4[i] = (i >= 8) ? (h3[i] ? p3[i] : p3[i - 8]) : p3[i];
      out[i] = vmask[i] && h4[i] && (p4[i] == 1'(i & 1));
    end
    return out;
  endfunction

  logic [FETCH_WIDTH-1:0]       w_v, w_inv_oh, w_last_oh, w_rvc, w_v_pre, w_ga, w_gb, w_sa, w_sb;
  logic                         w_any_inv, w_has_v, w_up_ok;
  logic [15:0]                  w_lo      [FETCH_WIDTH];
  logic [31:0]                  w_win     [FETCH_WIDTH];
  logic [31:0]                  w_inst    [FETCH_WIDTH];
  logic [KIND_W-1:0]            w_kind    [FETCH_WIDTH];
  logic [XLEN_BITS-1:0]         w_pc_p2   [FETCH_WIDTH];
  logic [XLEN_BITS-1:0]         w_last_pc_p2, w_seq_raw, w_seq;
  logic [15:0]                  w_comp_low;
  logic [31:0]                  w_comp_word;
  logic [KIND_W-1:0]            w_comp_kind;
  logic [XLEN_BITS-7:0]         w_base_hi_p1;

  assign w_v          = wr_entry.valid;
  assign w_has_v      = w_v[0];
  assign w_base_hi_p1 = wr_entry.base[XLEN_BITS-1:6] + (XLEN_BITS - 6)'(1);

  for (genvar i = 0; i < FETCH_WIDTH; i++) begin : g_pre
    logic [31:0] ex;
    logic [6:0]  lo7;
    assign w_lo[i]    = wr_entry.half[i];
    assign lo7        = {1'b0, wr_entry.base[5:0]} + 7'(SLOT_BYTES * i + 2);
    assign w_pc_p2[i] = {lo7[6] ? w_base_hi_p1 : wr_entry.base[XLEN_BITS-1:6], lo7[5:0]};
    if (i + 1 < FETCH_WIDTH) begin : g_mid
      assign w_win[i] = w_v[i + 1] ? {wr_entry.half[i + 1], wr_entry.half[i]} : {16'h0000, wr_entry.half[i]};
    end else begin : g_end
      assign w_win[i] = {16'h0000, wr_entry.half[i]};
    end
    rvc_expand u_exp (.h(wr_entry.half[i]), .inst(ex));
    assign w_rvc[i]  = (RVC_ENABLE != 0) && w_v[i] && (wr_entry.half[i][1:0] != 2'b11);
    assign w_inst[i] = w_rvc[i] ? ex : w_win[i];
    assign w_kind[i] = decode_br_kind(w_inst[i]);
  end

  ttg_first_set #(.N(FETCH_WIDTH)) u_w_inv (.req(~w_v), .onehot(w_inv_oh), .any(w_any_inv));
  assign w_last_oh = w_any_inv ? {1'b0, w_inv_oh[FETCH_WIDTH-1:1]} : {1'b1, {(FETCH_WIDTH-1){1'b0}}};
  ttg_onehot_mux #(.N(FETCH_WIDTH), .W(XLEN_BITS)) u_w_lpc2 (.sel(w_last_oh), .data(w_pc_p2), .out(w_last_pc_p2));
  ttg_onehot_mux #(.N(FETCH_WIDTH), .W(16))        u_w_clow (.sel(w_last_oh), .data(w_lo),    .out(w_comp_low));

  assign w_up_ok     = w_has_v && (!wr_entry.single_word) &&
                       ((w_last_pc_p2[IC_OFF_W-1:0] != '0) || wr_entry.tail_ok);
  assign w_seq_raw   = w_has_v ? w_last_pc_p2 : wr_entry.base;
  assign w_seq       = (!wr_entry.is_straddle && (w_seq_raw[XLEN_BITS-1:IC_OFF_W] != wr_entry.base[XLEN_BITS-1:IC_OFF_W]))
                       ? {w_seq_raw[XLEN_BITS-1:IC_OFF_W], {IC_OFF_W{1'b0}}}
                       : w_seq_raw;
  assign w_comp_word = {wr_entry.up16, w_comp_low};
  assign w_comp_kind = decode_br_kind(w_comp_word);

  always_comb begin
    logic [FETCH_WIDTH-1:0] z_pre;
    z_pre   = ~w_v;
    z_pre   = z_pre | (z_pre << 1);
    z_pre   = z_pre | (z_pre << 2);
    z_pre   = z_pre | (z_pre << 4);
    z_pre   = z_pre | (z_pre << 8);
    w_v_pre = ~z_pre;

    w_ga[0] = 1'b1;
    w_gb[0] = 1'b0;
    for (int i = 1; i < FETCH_WIDTH; i++) begin
      w_ga[i] = w_rvc[i - 1];
      w_gb[i] = (i == 1) ? 1'b1 : w_rvc[i - 1];
    end
  end
  assign w_sa = (RVC_ENABLE != 0) ? scan_starts(w_ga, w_v_pre) : '0;
  assign w_sb = (RVC_ENABLE != 0) ? scan_starts(w_gb, w_v_pre) : '0;

  inst_fifo_entry_t wr_pre;
  always_comb begin
    wr_pre               = '0;
    wr_pre.is_straddle   = wr_entry.is_straddle;
    wr_pre.single_word   = wr_entry.single_word;
    wr_pre.tail_ok       = wr_entry.tail_ok;
    wr_pre.base          = wr_entry.base;
    wr_pre.valid         = wr_entry.valid;
    wr_pre.pf            = wr_entry.pf;
    wr_pre.half          = wr_entry.half;
    wr_pre.up16          = wr_entry.up16;
    wr_pre.pre_rvc       = w_rvc;
    wr_pre.pre_sa        = w_sa;
    wr_pre.pre_sb        = w_sb;
    wr_pre.pre_last_oh   = w_last_oh;
    wr_pre.pre_up_ok     = w_up_ok;
    wr_pre.pre_seq       = w_seq;
    wr_pre.pre_comp_word = w_comp_word;
    wr_pre.pre_comp_kind = w_comp_kind;
    for (int i = 0; i < FETCH_WIDTH; i++) begin
      wr_pre.pre_inst[i] = w_inst[i];
      wr_pre.pre_kind[i] = w_kind[i];
    end
  end

  logic unused_wr_pre;
  assign unused_wr_pre = ^{w_inv_oh[0], wr_entry.pre_inst, wr_entry.pre_rvc, wr_entry.pre_sa, wr_entry.pre_sb,
                           wr_entry.pre_kind, wr_entry.pre_last_oh, wr_entry.pre_up_ok, wr_entry.pre_seq,
                           wr_entry.pre_comp_word, wr_entry.pre_comp_kind};

  inst_fifo_entry_t mem_q [DEPTH];
  inst_fifo_entry_t head_q;
  logic [PTR_W-1:0] rd_ptr_q;
  logic [PTR_W-1:0] rd_ptr_d;
  logic [PTR_W-1:0] wr_ptr_q;
  logic [PTR_W-1:0] wr_ptr_d;
  logic [CNT_W-1:0] count_q;
  logic [CNT_W-1:0] count_d;
  logic             pop;

  assign empty    = (count_q == '0);
  assign size     = count_q;
  assign full     = (count_q >= CNT_W'(DEPTH));
  // Registered head prefetch: feeds pre-decoded pure FFs directly to front_head_fix.
  assign rd_entry = head_q;

  // Ref: *_FIFO_comb (do_read) and *_FIFO model seq_write (clear -> push -> pop)
  logic             head_we;
  inst_fifo_entry_t head_d;
  always_comb begin
    pop      = rd_en && !refetch && !empty;
    count_d  = (refetch ? '0 : count_q) + CNT_W'(wr_en) - CNT_W'(pop);
    wr_ptr_d = wr_ptr_q + PTR_W'(wr_en);
    // after a clear the queue is empty, so the read pointer meets the write pointer (a push lands on the head)
    rd_ptr_d = refetch ? wr_ptr_q : rd_ptr_q + PTR_W'(pop);
    head_we  = 1'b0;
    head_d   = head_q;
    if (refetch || empty) begin
      if (wr_en) begin
        head_we = 1'b1;
        head_d  = wr_pre;
      end
    end else if (pop) begin
      if (count_q == CNT_W'(1)) begin
        if (wr_en) begin
          head_we = 1'b1;
          head_d  = wr_pre;
        end
      end else begin
        head_we = 1'b1;
        head_d  = mem_q[rd_ptr_q + PTR_W'(1)];
      end
    end
  end

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      rd_ptr_q <= '0;
      wr_ptr_q <= '0;
      count_q  <= '0;
    end else begin
      rd_ptr_q <= rd_ptr_d;
      wr_ptr_q <= wr_ptr_d;
      count_q  <= count_d;
    end
  end

  // Storage: written like a memory (no reset: only entries between rd_ptr and wr_ptr are ever read as valid data)
  always_ff @(posedge clk) begin
    if (wr_en)   mem_q[wr_ptr_q] <= wr_pre;
    if (head_we) head_q          <= head_d;
  end

`ifndef SYNTHESIS
  if ((DEPTH & (DEPTH - 1)) != 0) begin : g_pow2_check
    $error("inst_fifo INST_FIFO_DEPTH must be a power of 2 (pointers wrap naturally)");
  end
  // overflow: the C++ model exits on a push into a full queue (after the clear)
  assert property (@(posedge clk) disable iff (!rst_n) !(wr_en && !refetch && count_q == CNT_W'(DEPTH)));
`endif

endmodule

`default_nettype wire
