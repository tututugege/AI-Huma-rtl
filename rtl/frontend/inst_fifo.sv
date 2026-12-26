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

  // ---- Wave 4 W4-9 + Wave 5 W5-8: Write-side pre-decode (fast pre_kind bypasses rvc_expand & half[i+1]) ----
  // For 32b JALR with rd==0, writes BR_IDIRECT and front_head_fix refines BR_RET from pure-FF pre_inst[i].
  // For RVC (half[1:0] != 2'b11), decodes all branch kinds including C.JR ra -> BR_RET directly from half[15:0].
  function automatic logic [KIND_W-1:0] decode_br_kind_fast(input logic [15:0] h, input logic v);
    logic [KIND_W-1:0] k;
    k = BR_NONCTL;
    if (h[1:0] == 2'b11) begin
      case (h[6:0])
        OPCODE_BRANCH: k = BR_DIRECT;
        OPCODE_JAL:    k = (h[11:7] == 5'd1) ? BR_CALL  : BR_JAL;
        OPCODE_JALR:   k = (h[11:7] == 5'd1) ? BR_ICALL : BR_IDIRECT;
        default:       k = BR_NONCTL;
      endcase
    end else if ((RVC_ENABLE != 0) && v) begin
      if (h[1:0] == 2'b01) begin
        case (h[15:13])
          3'd5:    k = BR_JAL;
          3'd6,
          3'd7:    k = BR_DIRECT;
          default: k = BR_NONCTL;
        endcase
      end else if ((h[1:0] == 2'b10) && (h[15:13] == 3'd4) && (h[6:2] == 5'd0) && (h[11:7] != 5'd0)) begin
        k = h[12] ? BR_ICALL : ((h[11:7] == 5'd1) ? BR_RET : BR_IDIRECT);
      end
    end
    return k;
  endfunction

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
  logic                         w_any_inv, w_has_v, w_up_ok, w_seq_carry;
  logic [15:0]                  w_lo      [FETCH_WIDTH];
  logic [31:0]                  w_win     [FETCH_WIDTH];
  logic [31:0]                  w_inst    [FETCH_WIDTH];
  logic [KIND_W-1:0]            w_kind    [FETCH_WIDTH];
  logic [IC_OFF_W:0]            w_lo7     [FETCH_WIDTH];
  logic [IC_OFF_W:0]            w_last_lo7, w_seq_raw_lo7;
  logic [IC_OFF_W-1:0]          w_seq_lo;
  logic [15:0]                  w_comp_low;
  logic [31:0]                  w_comp_word;
  logic [KIND_W-1:0]            w_comp_kind;

  assign w_v     = wr_entry.valid;
  assign w_has_v = w_v[0];

  for (genvar i = 0; i < FETCH_WIDTH; i++) begin : g_pre
    logic [31:0] ex;
    assign w_lo[i]  = wr_entry.half[i];
    assign w_lo7[i] = {1'b0, wr_entry.base[IC_OFF_W-1:0]} + (IC_OFF_W + 1)'(SLOT_BYTES * i + 2);
    if (i + 1 < FETCH_WIDTH) begin : g_mid
      assign w_win[i] = w_v[i + 1] ? {wr_entry.half[i + 1], wr_entry.half[i]} : {16'h0000, wr_entry.half[i]};
    end else begin : g_end
      assign w_win[i] = {16'h0000, wr_entry.half[i]};
    end
    rvc_expand u_exp (.h(wr_entry.half[i]), .inst(ex));
    assign w_rvc[i]  = (RVC_ENABLE != 0) && w_v[i] && (wr_entry.half[i][1:0] != 2'b11);
    // Preserve original 16-bit RVC encoding on illegal RVC (ex==0) so mtval/stval reports it verbatim.
    assign w_inst[i] = w_rvc[i] ? ((ex != 32'd0) ? ex : {16'h0000, wr_entry.half[i]}) : w_win[i];
    assign w_kind[i] = decode_br_kind_fast(wr_entry.half[i], w_v[i]);
  end

  ttg_first_set #(.N(FETCH_WIDTH)) u_w_inv (.req(~w_v), .onehot(w_inv_oh), .any(w_any_inv));
  assign w_last_oh = w_any_inv ? {1'b0, w_inv_oh[FETCH_WIDTH-1:1]} : {1'b1, {(FETCH_WIDTH-1){1'b0}}};
  ttg_onehot_mux #(.N(FETCH_WIDTH), .W(IC_OFF_W + 1)) u_w_llo7 (.sel(w_last_oh), .data(w_lo7), .out(w_last_lo7));
  ttg_onehot_mux #(.N(FETCH_WIDTH), .W(16))           u_w_clow (.sel(w_last_oh), .data(w_lo),  .out(w_comp_low));

  // Track 5B: pre_seq differs from base[63:6] by at most +1 carry (offset <= 32B); 7b {carry, lo6} is 100% lossless
  // for all 64b addresses (canonical & non-canonical), saving 57b x 5 = 285 FFs + shrinking 16x64b mux -> 16x7b.
  assign w_up_ok       = w_has_v && (!wr_entry.single_word) &&
                         ((w_last_lo7[IC_OFF_W-1:0] != '0) || wr_entry.tail_ok);
  assign w_seq_raw_lo7 = w_has_v ? w_last_lo7 : {1'b0, wr_entry.base[IC_OFF_W-1:0]};
  assign w_seq_carry   = w_seq_raw_lo7[IC_OFF_W];
  assign w_seq_lo      = (!wr_entry.is_straddle && w_seq_raw_lo7[IC_OFF_W])
                         ? {IC_OFF_W{1'b0}} : w_seq_raw_lo7[IC_OFF_W-1:0];
  assign w_comp_word   = {wr_entry.up16, w_comp_low};
  // Wave 5 W5-8: comp_kind decoded in front_head_fix from pure-FF pre_comp_word (removes write-side cone)
  assign w_comp_kind   = BR_NONCTL;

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
    wr_pre.pre_seq_carry = w_seq_carry;
    wr_pre.pre_seq_lo    = w_seq_lo;
    wr_pre.pre_comp_word = w_comp_word;
    wr_pre.pre_comp_kind = w_comp_kind;
    for (int i = 0; i < FETCH_WIDTH; i++) begin
      wr_pre.pre_inst[i] = w_inst[i];
      wr_pre.pre_kind[i] = w_kind[i];
    end
  end

  logic unused_wr_pre;
  assign unused_wr_pre = ^{w_inv_oh[0], wr_entry.pre_inst, wr_entry.pre_rvc, wr_entry.pre_sa, wr_entry.pre_sb,
                           wr_entry.pre_kind, wr_entry.pre_last_oh, wr_entry.pre_up_ok, wr_entry.pre_seq_carry,
                           wr_entry.pre_seq_lo, wr_entry.pre_comp_word, wr_entry.pre_comp_kind};

  // Track 5B: Sv39 38b+1b non-canonical base compaction for mem_q[DEPTH] (-100 FFs + 29b oldest sidecar = -71 FFs),
  // keeping head_q.base pure 64b FF for zero added delay on front_head_fix base_eq/lh_eq/base_hi21.
  localparam int VA_W = 38;
  localparam int HI_W = XLEN_BITS - VA_W - 1; // 25
  localparam int NC_W = HI_W + 1;             // 26: {base[63:39], base[0]}

  typedef struct packed {
    logic                               is_straddle;
    logic                               single_word;
    logic                               tail_ok;
    logic [VA_W-1:0]                    base_va;
    logic                               base_nc;
    logic [FETCH_WIDTH-1:0]             valid;
    logic [FETCH_WIDTH-1:0]             pf;
    logic [FETCH_WIDTH-1:0][15:0]       half;
    logic [15:0]                        up16;
    logic [FETCH_WIDTH-1:0][31:0]       pre_inst;
    logic [FETCH_WIDTH-1:0]             pre_rvc;
    logic [FETCH_WIDTH-1:0]             pre_sa;
    logic [FETCH_WIDTH-1:0]             pre_sb;
    logic [FETCH_WIDTH-1:0][KIND_W-1:0] pre_kind;
    logic [FETCH_WIDTH-1:0]             pre_last_oh;
    logic                               pre_up_ok;
    logic                               pre_seq_carry;
    logic [5:0]                         pre_seq_lo;
    logic [31:0]                        pre_comp_word;
    logic [KIND_W-1:0]                  pre_comp_kind;
  } inst_fifo_mem_t;

  function automatic logic is_noncanon_base(input logic [XLEN_BITS-1:0] pc);
    return (pc[XLEN_BITS-1:VA_W+1] != {HI_W{pc[VA_W]}}) || pc[0];
  endfunction

  function automatic inst_fifo_mem_t pack_mem_ent(input inst_fifo_entry_t e);
    inst_fifo_mem_t m;
    m.is_straddle   = e.is_straddle;
    m.single_word   = e.single_word;
    m.tail_ok       = e.tail_ok;
    m.base_va       = e.base[VA_W:1];
    m.base_nc       = is_noncanon_base(e.base);
    m.valid         = e.valid;
    m.pf            = e.pf;
    m.half          = e.half;
    m.up16          = e.up16;
    m.pre_inst      = e.pre_inst;
    m.pre_rvc       = e.pre_rvc;
    m.pre_sa        = e.pre_sa;
    m.pre_sb        = e.pre_sb;
    m.pre_kind      = e.pre_kind;
    m.pre_last_oh   = e.pre_last_oh;
    m.pre_up_ok     = e.pre_up_ok;
    m.pre_seq_carry = e.pre_seq_carry;
    m.pre_seq_lo    = e.pre_seq_lo;
    m.pre_comp_word = e.pre_comp_word;
    m.pre_comp_kind = e.pre_comp_kind;
    return m;
  endfunction

  function automatic inst_fifo_entry_t unpack_mem_ent(input inst_fifo_mem_t m, input logic [NC_W-1:0] nc_hi);
    inst_fifo_entry_t e;
    e.is_straddle   = m.is_straddle;
    e.single_word   = m.single_word;
    e.tail_ok       = m.tail_ok;
    e.base          = m.base_nc ? {nc_hi[NC_W-1:1], m.base_va, nc_hi[0]}
                                : {{HI_W{m.base_va[VA_W-1]}}, m.base_va, 1'b0};
    e.valid         = m.valid;
    e.pf            = m.pf;
    e.half          = m.half;
    e.up16          = m.up16;
    e.pre_inst      = m.pre_inst;
    e.pre_rvc       = m.pre_rvc;
    e.pre_sa        = m.pre_sa;
    e.pre_sb        = m.pre_sb;
    e.pre_kind      = m.pre_kind;
    e.pre_last_oh   = m.pre_last_oh;
    e.pre_up_ok     = m.pre_up_ok;
    e.pre_seq_carry = m.pre_seq_carry;
    e.pre_seq_lo    = m.pre_seq_lo;
    e.pre_comp_word = m.pre_comp_word;
    e.pre_comp_kind = m.pre_comp_kind;
    return e;
  endfunction

  inst_fifo_mem_t   mem_q [DEPTH];
  inst_fifo_entry_t head_q;
  logic             nc_v_q;
  logic [PTR_W-1:0] nc_ptr_q;
  logic [NC_W-1:0]  nc_hi_q;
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
  logic             head_we, mem_pop_rd, wr_bypass_head, wr_to_mem, w_base_nc, nc_clr;
  logic [PTR_W-1:0] mem_rd_idx;
  inst_fifo_entry_t head_d;
  inst_fifo_mem_t   wr_mem_pre;

  assign wr_mem_pre = pack_mem_ent(wr_pre);
  assign w_base_nc  = wr_mem_pre.base_nc;
  assign nc_clr     = nc_v_q && mem_pop_rd && (nc_ptr_q == mem_rd_idx);

  always_comb begin
    pop            = rd_en && !refetch && !empty;
    count_d        = (refetch ? '0 : count_q) + CNT_W'(wr_en) - CNT_W'(pop);
    wr_ptr_d       = wr_ptr_q + PTR_W'(wr_en);
    // after a clear the queue is empty, so the read pointer meets the write pointer (a push lands on the head)
    rd_ptr_d       = refetch ? wr_ptr_q : rd_ptr_q + PTR_W'(pop);
    mem_rd_idx     = rd_ptr_q + PTR_W'(1);
    mem_pop_rd     = pop && (count_q != CNT_W'(1));
    wr_bypass_head = refetch || empty || (pop && (count_q == CNT_W'(1)));
    wr_to_mem      = wr_en && !wr_bypass_head;
    head_we        = 1'b0;
    head_d         = head_q;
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
        head_d  = unpack_mem_ent(mem_q[mem_rd_idx], nc_hi_q);
      end
    end
  end

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      rd_ptr_q <= '0;
      wr_ptr_q <= '0;
      count_q  <= '0;
      nc_v_q   <= 1'b0;
      nc_ptr_q <= '0;
      nc_hi_q  <= '0;
    end else begin
      rd_ptr_q <= rd_ptr_d;
      wr_ptr_q <= wr_ptr_d;
      count_q  <= count_d;
      if (refetch) begin
        nc_v_q <= 1'b0;
      end else begin
        if (nc_clr) nc_v_q <= 1'b0;
        if (wr_to_mem && w_base_nc && (!nc_v_q || nc_clr)) begin
          nc_v_q   <= 1'b1;
          nc_ptr_q <= wr_ptr_q;
          nc_hi_q  <= {wr_entry.base[XLEN_BITS-1:VA_W+1], wr_entry.base[0]};
        end
      end
    end
  end

  // Storage: written like a memory (no reset: only entries between rd_ptr and wr_ptr are ever read as valid data)
  always_ff @(posedge clk) begin
    if (wr_en)   mem_q[wr_ptr_q] <= wr_mem_pre;
    if (head_we) head_q          <= head_d;
  end

`ifndef SYNTHESIS
  if ((DEPTH & (DEPTH - 1)) != 0) begin : g_pow2_check
    $error("inst_fifo INST_FIFO_DEPTH must be a power of 2 (pointers wrap naturally)");
  end
  // overflow: the C++ model exits on a push into a full queue (after the clear)
  assert property (@(posedge clk) disable iff (!rst_n) !(wr_en && !refetch && count_q == CNT_W'(DEPTH)));

  // Track 5B SVA: verify bit-exact 64b base and pre_seq round-trip across mem_q compaction
  logic [XLEN_BITS-1:0] dbg_base_q [DEPTH];
  logic [XLEN_BITS-1:0] dbg_head_base_q;
  logic [XLEN_BITS-1:0] dbg_seq_ref, dbg_seq_rec;
  logic [XLEN_BITS-7:0] dbg_base_hi_p1;
  always_comb begin
    logic [XLEN_BITS-1:0] pc_p2 [FETCH_WIDTH], last_pc_p2, seq_raw;
    dbg_base_hi_p1 = wr_entry.base[XLEN_BITS-1:6] + (XLEN_BITS - 6)'(1);
    last_pc_p2 = '0;
    for (int i = 0; i < FETCH_WIDTH; i++) begin
      logic [6:0] lo7;
      lo7      = {1'b0, wr_entry.base[5:0]} + 7'(SLOT_BYTES * i + 2);
      pc_p2[i] = {lo7[6] ? dbg_base_hi_p1 : wr_entry.base[XLEN_BITS-1:6], lo7[5:0]};
      if (w_last_oh[i]) last_pc_p2 = pc_p2[i];
    end
    seq_raw     = w_has_v ? last_pc_p2 : wr_entry.base;
    dbg_seq_ref = (!wr_entry.is_straddle && (seq_raw[XLEN_BITS-1:IC_OFF_W] != wr_entry.base[XLEN_BITS-1:IC_OFF_W]))
                  ? {seq_raw[XLEN_BITS-1:IC_OFF_W], {IC_OFF_W{1'b0}}} : seq_raw;
    dbg_seq_rec = {w_seq_carry ? dbg_base_hi_p1 : wr_entry.base[XLEN_BITS-1:6], w_seq_lo};
  end
  always_ff @(posedge clk) begin
    if (wr_en) dbg_base_q[wr_ptr_q] <= wr_entry.base;
    if (head_we) dbg_head_base_q <= wr_bypass_head ? wr_entry.base : dbg_base_q[mem_rd_idx];
  end
  assert property (@(posedge clk) disable iff (!rst_n) wr_en |-> (dbg_seq_rec === dbg_seq_ref));
  assert property (@(posedge clk) disable iff (!rst_n) !empty |-> (head_q.base === dbg_head_base_q));
`endif

endmodule

`default_nettype wire
