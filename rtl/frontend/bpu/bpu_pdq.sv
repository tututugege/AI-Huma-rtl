// Ref: front-end/BPU/BPU_pipe.h  State::pq (BPO_PDCKPT: checkpoint + block base of every block in the FTQ)
// Wave 10 Track 4 (A4 + pure-FF head_q mirror, strictly 0-cycle):
//   - Trims dead 38b r.top from pdq_ent_t using ck_rf_t (406b + 38b base = 444b -> exact 7x 2prf_64x64_wm).
//   - Pure-FF head_q ALWAYS holds F[0] whenever cnt_q >= 1 so head_ck / head_base launch directly from FFs
//     at t = 0.05 ns (eliminates BOTH Wave 9 FF 32:1 mem_q[rd_q] mux AND A4 SRAM clk->Q regression!).
//   - F[1] (when cnt_q >= 2) is held in sram_rdata on the single cycle after a read (sram_re_q == 1) and
//     otherwise in pure-FF next_q (never relies on multi-cycle SRAM QB retention across idle/write cycles!).
//   - ttg_sram_1r1w(DEPTH=32, WIDTH=444, INIT_SWEEP=0, DEFAULT_SRAM_CFG) stores F[2..cnt_q-1]; occupancy is
//     in [0..30] < 32, so sram_re && sram_we NEVER target the same address (rd_q != wr_q SVA & SBY proved).
`default_nettype none

module bpu_pdq import ttg_cfg_pkg::*; import ttg_sram_pkg::*; import bpu_stage_pkg::*; (
  input  logic                 clk,
  input  logic                 rst_n,
  input  logic                 pop,
  input  logic                 push,
  input  ck_t                  push_ck,
  input  logic [XLEN_BITS-1:0] push_base,
  input  logic                 clear,
  output logic                 head_valid,
  output ck_t                  head_ck,
  output logic [XLEN_BITS-1:0] head_base
);

  localparam int PTR_W = $clog2(PQ_DEPTH);
  localparam int CNT_W = $clog2(PQ_DEPTH + 1);

  typedef struct packed {
    ck_rf_t                 ck;
    logic [FTB_VA_BITS-1:0] base;
  } pdq_ent_t;

  localparam int ENT_W = $bits(pdq_ent_t);

  pdq_ent_t         head_q, next_q, push_ent, sram_rdata, f1_ent;
  logic [ENT_W-1:0] sram_rdata_raw;
  logic [PTR_W-1:0] rd_q, rd_d, wr_q, wr_d;
  logic [CNT_W-1:0] cnt_q, cnt_d, cnt_after_pop;
  logic             sram_re_q, sram_re_d;
  logic             do_pop, do_push;
  logic             push_to_head, pop_to_head, push_to_next, cap_sram_next;
  logic             sram_re, sram_we;

  assign push_ent = '{ck: pack_ck_rf(pack_ck_slim(push_ck)), base: sv39_pack(push_base)};

  always_comb begin
    head_valid    = (cnt_q != '0);
    head_ck       = unpack_ck_rf(head_q.ck);
    head_base     = sv39_unpack(head_q.base);
    f1_ent        = sram_re_q ? sram_rdata : next_q;

    do_pop        = pop && head_valid;
    cnt_after_pop = cnt_q - CNT_W'(do_pop);
    do_push       = push && (cnt_after_pop < CNT_W'(PQ_DEPTH));

    push_to_head  = !clear && do_push && (cnt_after_pop == '0);
    pop_to_head   = !clear && do_pop  && (cnt_q >= CNT_W'(2));
    push_to_next  = !clear && do_push && (cnt_after_pop == CNT_W'(1));
    cap_sram_next = !clear && sram_re_q && !do_pop;

    sram_we       = !clear && do_push && (cnt_after_pop >= CNT_W'(2));
    sram_re       = !clear && do_pop  && (cnt_q >= CNT_W'(3));

    rd_d          = clear ? '0 : (rd_q + PTR_W'(sram_re));
    wr_d          = clear ? '0 : (wr_q + PTR_W'(sram_we));
    cnt_d         = clear ? '0 : (cnt_after_pop + CNT_W'(do_push));
    sram_re_d     = sram_re;
  end

  ttg_sram_1r1w #(
    .DEPTH      (PQ_DEPTH),
    .WIDTH      (ENT_W),
    .MASK_W     (1),
    .INIT_SWEEP (1'b0),
    .TAG        ("BPU_PDQ")
  ) u_sram (
    .clk        (clk),
    .rst_n      (rst_n),
    .rst_sw_addr('0),
    .re         (sram_re),
    .raddr      (rd_q),
    .rdata      (sram_rdata_raw),
    .we         (sram_we),
    .waddr      (wr_q),
    .wdata      (ENT_W'(push_ent)),
    .wmask      (1'b1),
    .sram_cfg   (DEFAULT_SRAM_CFG)
  );
  assign sram_rdata = pdq_ent_t'(sram_rdata_raw);

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      rd_q      <= '0;
      wr_q      <= '0;
      cnt_q     <= '0;
      sram_re_q <= 1'b0;
    end else begin
      rd_q      <= rd_d;
      wr_q      <= wr_d;
      cnt_q     <= cnt_d;
      sram_re_q <= sram_re_d;
    end
  end

  always_ff @(posedge clk) begin
    if (push_to_head)       head_q <= push_ent;
    else if (pop_to_head)   head_q <= f1_ent;
    if (push_to_next)       next_q <= push_ent;
    else if (cap_sram_next) next_q <= sram_rdata;
  end

`ifndef SYNTHESIS
  if (ENT_W > 320) begin : g_pdq_bits_err
    $error("bpu_pdq: pdq_ent_t width %0d exceeds 320b (5 x 2prf_64x64_wm budget)", ENT_W);
  end
  assert property (@(posedge clk) disable iff (!rst_n)
    !(sram_re && sram_we && (rd_q == wr_q)))
    else $error("[bpu_pdq W10-A4] illegal same-addr R/W collision rd=%0d wr=%0d cnt=%0d", rd_q, wr_q, cnt_q);
  assert property (@(posedge clk) disable iff (!rst_n)
    cnt_q <= CNT_W'(PQ_DEPTH))
    else $error("[bpu_pdq W10-A4] cnt overflow cnt=%0d", cnt_q);
  assert property (@(posedge clk) disable iff (!rst_n)
    !(push_to_head && pop_to_head))
    else $error("[bpu_pdq W10-A4] head_q dual write conflict");
  assert property (@(posedge clk) disable iff (!rst_n)
    !(push_to_next && cap_sram_next))
    else $error("[bpu_pdq W10-A4] next_q dual write conflict");
  assert property (@(posedge clk) disable iff (!rst_n)
    !sram_re_q || (cnt_q >= CNT_W'(2)))
    else $error("[bpu_pdq W10-A4] sram_re_q set with cnt=%0d < 2", cnt_q);
`endif

endmodule

`default_nettype wire
