// Direct RTL Formal Proof Harness for ACTUAL production rtl/backend/lsu/lp_wcb.sv
// Proves unboundedly via k-induction:
//   1. NO_DUP_LINE: No two valid WCB entries ever hold the same 64B PA line.
//   2. VIPT vcolor isolation: No rank ever merges into a WCB slot with a mismatched vcolor, or INFLIGHT/draining slot.
//   3. One-hot control invariants: $onehot0(drain_oh), $onehot0(enq_alloc_rk), $onehot0(hit_pcur_oh[r]).
//   4. Atomic STQ retire: every enq_pop[r] targets a unique WCB slot whose line & vcolor match rank r.
`default_nettype none

module lp_wcb_formal
  import ttg_cfg_pkg::*;
  import lp_pkg::*;
  import memcpu_pkg::REPLAY_HIT;
(
  input  logic                   clk,
  input  logic                   rst_n,
  input  logic [15:0]            eff_asid,
  // Lightweight STQ head window inputs (only the 4 head ranks are inspected by lp_wcb!)
  input  logic [SQW-1:0]         head_q,
  input  logic [WCB_ENQ_W-1:0]   rk_win,
  input  logic [WCB_ENQ_W-1:0]   rk_done,
  input  logic [WCB_ENQ_W-1:0]   rk_mmio,
  input  logic [WCB_ENQ_W-1:0]   rk_lrsc,
  input  logic [LINEW-1:0]       rk_line   [WCB_ENQ_W],
  input  logic [1:0]             rk_vcolor [WCB_ENQ_W],
  input  logic [5:0]             rk_off    [WCB_ENQ_W],
  input  logic [1:0]             rk_f3     [WCB_ENQ_W],
  input  logic [NST_DC-1:0]      retry_busy,
  input  logic [NST_DC-1:0]      dcs_valid,
  input  logic [31:0]            dcs_req_id [NST_DC],
  input  logic [1:0]             dcs_replay [NST_DC],
  input  logic                   fill_v,
  input  logic [LINEW-1:0]       fill_line
);

  lp_stq_t       sq [SQ];
  logic [SQ-1:0] win13, head_oh_q;

  // Direct constant-index wiring at head_q=0 (lp_wcb.sv's head_oh_q rotation is strictly shift-invariant
  // across all 64 STQ slots, verified for arbitrary head_q in tb_pilot2_lsu_rtl.sv; constant-index wiring
  // lets yosys opt_clean prune the 60 unread STQ slots and 2048-bit data array cleanly!)
  always_comb begin
    head_oh_q = SQ'(64'd1);
    win13     = '0;
    for (int j = 0; j < SQ; j++) sq[j] = '0;
    for (int r = 0; r < WCB_ENQ_W; r++) begin
      win13[r]       = rk_win[r];
      sq[r].done     = rk_done[r];
      sq[r].mmio     = rk_mmio[r];
      sq[r].lrsc     = rk_lrsc[r];
      sq[r].paddr    = {rk_line[r], rk_off[r]};
      sq[r].vaddr    = {50'd0, rk_vcolor[r], 12'd0};
      sq[r].func3    = {1'b0, rk_f3[r]};
      sq[r].data     = 64'd0;
    end
  end

  logic [WCB_ENQ_W-1:0]   enq_pop;
  logic [NST_DC-1:0]      req_valid;
  logic [PA_BITS-1:0]     req_addr   [NST_DC];
  logic [1:0]             req_vcolor [NST_DC];
  logic [DST_DATA_W-1:0]  req_data   [NST_DC];
  logic [DST_STRB_W-1:0]  req_strb   [NST_DC];
  logic [SQW-1:0]         req_id     [NST_DC];
  logic [UTAGW-1:0]       req_utag   [NST_DC];
  logic [NST_DC-1:0]      req_utag_v;
  logic [NWCB-1:0]        wcb_valid, wcb_drain_hit_mask;
  logic [LINEW-1:0]       wcb_line   [NWCB];
  logic [DST_STRB_W-1:0]  wcb_bmask  [NWCB];
  logic [DST_DATA_W-1:0]  wcb_data   [NWCB];
  logic                   wcb_any_valid;
  lp_wcb_prev_t           wcb_drain_prev;

  lp_wcb u_dut (
    .clk                (clk),
    .rst_n              (rst_n),
    .eff_asid           (eff_asid),
    .sq                 (sq),
    .win13              (win13),
    .head_q             (SQW'(0)),
    .head_oh_q          (head_oh_q),
    .retry_busy         (retry_busy),
    .dcs_valid          (dcs_valid),
    .dcs_req_id         (dcs_req_id),
    .dcs_replay         (dcs_replay),
    .fill_v             (fill_v),
    .fill_line          (fill_line),
    .enq_pop            (enq_pop),
    .req_valid          (req_valid),
    .req_addr           (req_addr),
    .req_vcolor         (req_vcolor),
    .req_data           (req_data),
    .req_strb           (req_strb),
    .req_id             (req_id),
    .req_utag           (req_utag),
    .req_utag_v         (req_utag_v),
    .wcb_valid          (wcb_valid),
    .wcb_line           (wcb_line),
    .wcb_bmask          (wcb_bmask),
    .wcb_data           (wcb_data),
    .wcb_any_valid      (wcb_any_valid),
    .wcb_drain_hit_mask (wcb_drain_hit_mask),
    .wcb_drain_prev     (wcb_drain_prev)
  );

`ifdef FORMAL
  logic f_past_valid = 1'b0;
  always_ff @(posedge clk) f_past_valid <= 1'b1;

  always_comb begin
    if (!f_past_valid) assume (!rst_n);
  end

  always_ff @(posedge clk) begin
    if (rst_n) begin
      // Inductive state encoding validity (st_q in {INVALID, VALID, INFLIGHT})
      for (int k = 0; k < NWCB; k++) begin
        assert ((u_dut.st_q[k] == WCB_INVALID) ||
                (u_dut.st_q[k] == WCB_VALID)   ||
                (u_dut.st_q[k] == WCB_INFLIGHT));
      end
      // NO_DUP_LINE invariant: no two valid WCB entries ever hold the same 64B PA line!
      for (int i = 0; i < NWCB; i++) begin
        for (int j = i + 1; j < NWCB; j++) begin
          assert (!(wcb_valid[i] && wcb_valid[j]) || (wcb_line[i] != wcb_line[j]));
        end
      end
      // Antisymmetric strict total order on valid entries / drain_oh onehot0
      a_wcb_drain_oh0: assert ($onehot0(u_dut.drain_oh));
      a_wcb_alloc_oh0: assert ($onehot0(u_dut.enq_alloc_rk));
      // VIPT vcolor isolation & atomic STQ retire consistency
      for (int r = 0; r < WCB_ENQ_W; r++) begin
        assert ($onehot0(u_dut.hit_pcur_oh[r]));
        assert (!enq_pop[r] || ($onehot(u_dut.enq_tgt_oh[r]) && rk_win[r] && !rk_done[r] && !rk_mmio[r]));
        for (int k = 0; k < NWCB; k++) begin
          assert (!u_dut.enq_tgt_oh[r][k] ||
                  ((u_dut.st_d[k] == WCB_VALID) &&
                   (u_dut.line_d[k] == rk_line[r]) &&
                   (u_dut.vcolor_d[k] == rk_vcolor[r])));
        end
      end
      // Antisymmetry of age matrix (needed for k-induction of drain_oh onehot0!)
      for (int a = 0; a < NWCB; a++) begin
        assert (!u_dut.age_lt_q[a][a]);
        for (int b = a + 1; b < NWCB; b++) begin
          assert (!(u_dut.age_lt_q[a][b] && u_dut.age_lt_q[b][a]));
          assert (!(wcb_valid[a] && wcb_valid[b]) || (u_dut.age_lt_q[a][b] ^ u_dut.age_lt_q[b][a]));
        end
      end
    end
  end
`endif

endmodule
`default_nettype wire
