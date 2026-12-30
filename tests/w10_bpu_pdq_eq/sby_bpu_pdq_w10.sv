// Formal SBY (Unbounded k-induction `mode prove`) proof of Wave 10 T4 bpu_pdq
// (7x 2PRF RF + pure-FF head_q + next_q/sram_re_q) vs behavioral 32-entry FIFO for ALL t >= 0.
`default_nettype none

module sby_bpu_pdq_w10
  import ttg_cfg_pkg::*;
  import bpu_stage_pkg::*;
(
  input  logic        clk,
  input  logic        rst_n,
  input  logic        pop,
  input  logic        push,
  input  logic [15:0] push_tag,
  input  logic        clear
);
  localparam int PTR_W = $clog2(PQ_DEPTH);
  localparam int CNT_W = $clog2(PQ_DEPTH + 1);

  typedef struct packed {
    ck_rf_t                 ck;
    logic [FTB_VA_BITS-1:0] base;
  } ref_ent_t;

  function automatic ck_t tag_to_ck(input logic [15:0] tag);
    ck_t c;
    c         = '0;
    c.h.sym_cnt = tag[SYM_CNT_W-1:0];
    c.r.tosr  = tag[5:0];
    c.sc.cghr = tag[11:0];
    return c;
  endfunction

  function automatic logic [XLEN_BITS-1:0] tag_to_base(input logic [15:0] tag);
    return sv39_unpack({22'd0, tag});
  endfunction

  function automatic ref_ent_t tag_to_ent(input logic [15:0] tag);
    return '{ck: pack_ck_rf(pack_ck_slim(tag_to_ck(tag))), base: sv39_pack(tag_to_base(tag))};
  endfunction

  ck_t                  push_ck;
  logic [XLEN_BITS-1:0] push_base;
  assign push_ck   = tag_to_ck(push_tag);
  assign push_base = tag_to_base(push_tag);

  logic                 d_hv;
  ck_t                  d_ck;
  logic [XLEN_BITS-1:0] d_base;

  bpu_pdq u_dut (
    .clk, .rst_n, .pop, .push, .push_ck, .push_base, .clear,
    .head_valid(d_hv), .head_ck(d_ck), .head_base(d_base)
  );

  // Golden behavioral 32-entry FIFO (exact Wave 9 semantics)
  logic [15:0]      ref_tag_q [PQ_DEPTH];
  logic [PTR_W-1:0] ref_rd_q, ref_wr_q;
  logic [CNT_W-1:0] ref_cnt_q;
  logic [PTR_W-1:0] ghost_off_q;
  logic             ref_hv, ref_do_pop, ref_do_push;
  ck_t              ref_ck;
  logic [XLEN_BITS-1:0] ref_base;

  assign ref_hv      = (ref_cnt_q != '0);
  assign ref_ck      = tag_to_ck(ref_tag_q[ref_rd_q]);
  assign ref_base    = tag_to_base(ref_tag_q[ref_rd_q]);
  assign ref_do_pop  = pop && ref_hv;
  assign ref_do_push = push && ((ref_cnt_q - CNT_W'(ref_do_pop)) < CNT_W'(PQ_DEPTH));

  always_ff @(posedge clk) begin
    if (!rst_n || clear) begin
      ref_rd_q    <= '0;
      ref_wr_q    <= '0;
      ref_cnt_q   <= '0;
      ghost_off_q <= '0;
    end else begin
      if (ref_do_push) ref_tag_q[ref_wr_q] <= push_tag;
      ref_rd_q    <= ref_rd_q + PTR_W'(ref_do_pop);
      ref_wr_q    <= ref_wr_q + PTR_W'(ref_do_push);
      ref_cnt_q   <= ref_cnt_q - CNT_W'(ref_do_pop) + CNT_W'(ref_do_push);
      ghost_off_q <= ghost_off_q + PTR_W'(u_dut.push_to_head) + PTR_W'(u_dut.push_to_next);
    end
  end

  logic past_valid_q = 1'b0;
  always_ff @(posedge clk) begin
    past_valid_q <= 1'b1;
  end

  logic [CNT_W-1:0] sram_occ;
  logic [PTR_W-1:0] ff_cnt;
  assign sram_occ = (ref_cnt_q >= CNT_W'(3)) ? (ref_cnt_q - CNT_W'(2)) : '0;
  assign ff_cnt   = (ref_cnt_q >= CNT_W'(2)) ? PTR_W'(2) : PTR_W'(ref_cnt_q);

  always_comb begin
    if (!past_valid_q) assume(!rst_n);
    if (rst_n) begin
      // 1) Primary observable I/O equivalence + collision/conflict freedom
      assert(d_hv == ref_hv);
      if (ref_hv) begin
        assert(d_ck == ref_ck);
        assert(d_base == ref_base);
      end
      assert(!(u_dut.sram_re && u_dut.sram_we && (u_dut.rd_q == u_dut.wr_q)));
      assert(!(u_dut.push_to_head && u_dut.pop_to_head));
      assert(!(u_dut.push_to_next && u_dut.cap_sram_next));
      assert(!u_dut.sram_re_q || (ref_cnt_q >= CNT_W'(2)));

      // 2) 1-step inductive state invariant (proves ALL t >= 0 unbounded!)
      assert(u_dut.cnt_q == ref_cnt_q);
      assert(ref_cnt_q <= CNT_W'(PQ_DEPTH));
      assert(PTR_W'(ref_wr_q - ref_rd_q) == PTR_W'(ref_cnt_q));
      assert(PTR_W'(u_dut.wr_q + ghost_off_q) == ref_wr_q);
      assert(PTR_W'(u_dut.rd_q + ghost_off_q) == PTR_W'(ref_rd_q + ff_cnt));
      if (ref_cnt_q >= CNT_W'(1)) begin
        assert(u_dut.head_q == tag_to_ent(ref_tag_q[ref_rd_q]));
      end
      if (ref_cnt_q >= CNT_W'(2)) begin
        assert((u_dut.sram_re_q ? u_dut.sram_rdata : u_dut.next_q) ==
               tag_to_ent(ref_tag_q[PTR_W'(ref_rd_q + PTR_W'(1))]));
      end
      for (int i = 0; i < PQ_DEPTH; i++) begin
        if (CNT_W'(PTR_W'(PTR_W'(i) - u_dut.rd_q)) < sram_occ) begin
          assert(u_dut.u_sram.mem_q[i] == tag_to_ent(ref_tag_q[PTR_W'(PTR_W'(i) + ghost_off_q)]));
        end
      end
    end
  end
endmodule
`default_nettype wire
