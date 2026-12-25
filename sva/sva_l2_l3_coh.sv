// SVA checkers for L2 banks (sva_l2_bank), L3 slices (sva_l3_slice), and L2<->L3 coherence/credit
// conservation (sva_l2_l3_coh). Strictly guarded by `ifndef SYNTHESIS for zero synthesis impact.
`default_nettype none
`ifndef SYNTHESIS
/* verilator lint_off DECLFILENAME */ // multi-checker SVA file: sva_l2_bank + sva_l3_slice + sva_l2_l3_coh

// =========================================================================
// 1. L2 Bank Checker (bound to l2_bank, 4 instances)
// =========================================================================
module sva_l2_bank
  import l2_pkg::*;
#(
  parameter int WATCHDOG_CYC = 16384
) (
  input logic                                  clk,
  input logic                                  rst_n,
  input logic [L2_BANK_W-1:0]                  bank_id_i,
  // S2 tag compare
  input logic                                  s2_exec,
  input l2_op_e                                s2_kind,
  input logic [L2_MSHR_W-1:0]                  s2_mshr_slot,
  input logic [L2_WAYS-1:0]                    s2_hit_vec,
  // MSHR state arrays
  input l2_mshr_st_e [L2_MSHR_N-1:0]           mshr_state,
  input logic [L2_MSHR_N-1:0][L2_LINE_W-1:0]   mshr_line,
  input logic [L2_MSHR_N-1:0]                  mshr_stale_drop,
  input logic [L2_MSHR_N-1:0]                  mshr_is_bypass,
  input logic [L2_MSHR_N-1:0][3:0]             mshr_waiter_cnt,
  input logic [L2_MSHR_N-1:0][1:0]             mshr_beats_done,
  // VQD state arrays
  input l2_vqd_st_e [L2_VQD_N-1:0]             vqd_state,
  // Alloc & downstream handshakes
  input logic                                  s3_mshr_alloc_v,
  input logic [L2_MSHR_W-1:0]                  s3_mshr_alloc_idx,
  input logic                                  s3_vqd_alloc_v,
  input logic [L2_VQD_W-1:0]                   s3_vqd_alloc_idx,
  input logic                                  dn_r_hs,
  input logic [L2_MSHR_W-1:0]                  dn_r_slot,
  input logic                                  dn_b_hs,
  input logic [L2_VQD_W-1:0]                   dn_b_slot,
  // Queue occupancies
  input logic [3:0]                            ptw_cnt_q,
  input logic [3:0]                            rd_cnt_q,
  input logic [2:0]                            wr_cnt_q,
  input logic [3:0]                            pf_cnt_q,
  input logic [4:0]                            rout_cnt_q
);

  // ---- L2 Tag way-hit $onehot0 (skip bypass refill where tag_re was 0) ----
  wire s2_tag_valid = s2_exec && !((s2_kind == OP_REFILL) && mshr_is_bypass[s2_mshr_slot]);

  a_l2_tag_hit_oh0: assert property (@(posedge clk) disable iff (!rst_n)
    s2_tag_valid |-> $onehot0(s2_hit_vec))
    else $error("[SVA_L2] bank=%0d duplicate tag way hit: %b (kind=%0d)", bank_id_i, s2_hit_vec, s2_kind);

  // ---- L2 MSHR active-line uniqueness (non-stale MSHRs never share a 64B line) ----
  logic mshr_dup_line;
  always_comb begin
    mshr_dup_line = 1'b0;
    for (int i = 0; i < L2_MSHR_N; i++) begin
      for (int j = i + 1; j < L2_MSHR_N; j++) begin
        if ((mshr_state[i] != MS_FREE) && !mshr_stale_drop[i] &&
            (mshr_state[j] != MS_FREE) && !mshr_stale_drop[j] &&
            (mshr_line[i] == mshr_line[j])) begin
          mshr_dup_line = 1'b1;
        end
      end
    end
  end

  a_l2_mshr_unique_line: assert property (@(posedge clk) disable iff (!rst_n)
    !mshr_dup_line)
    else $error("[SVA_L2] bank=%0d duplicate active MSHR line", bank_id_i);

  // ---- MSHR / VQD allocation & handshake integrity ----
  a_l2_mshr_alloc_free: assert property (@(posedge clk) disable iff (!rst_n)
    s3_mshr_alloc_v |-> (mshr_state[s3_mshr_alloc_idx] == MS_FREE))
    else $error("[SVA_L2] bank=%0d MSHR alloc into non-free slot %0d (state=%0d)",
                bank_id_i, s3_mshr_alloc_idx, mshr_state[s3_mshr_alloc_idx]);

  a_l2_vqd_alloc_free: assert property (@(posedge clk) disable iff (!rst_n)
    s3_vqd_alloc_v |-> (vqd_state[s3_vqd_alloc_idx] == VQ_FREE))
    else $error("[SVA_L2] bank=%0d VQD alloc into non-free slot %0d (state=%0d)",
                bank_id_i, s3_vqd_alloc_idx, vqd_state[s3_vqd_alloc_idx]);

  a_l2_dn_r_wait: assert property (@(posedge clk) disable iff (!rst_n)
    dn_r_hs |-> ((int'(dn_r_slot) < L2_MSHR_N) && (mshr_state[dn_r_slot] == MS_WAIT_R)))
    else $error("[SVA_L2] bank=%0d downstream R beat for slot %0d not in MS_WAIT_R", bank_id_i, dn_r_slot);

  a_l2_dn_b_wait: assert property (@(posedge clk) disable iff (!rst_n)
    dn_b_hs |-> (vqd_state[dn_b_slot] == VQ_WAIT_B))
    else $error("[SVA_L2] bank=%0d downstream B resp for VQD slot %0d not in VQ_WAIT_B", bank_id_i, dn_b_slot);

  // ---- Queue & per-MSHR field bounds ----
  a_l2_queue_bounds: assert property (@(posedge clk) disable iff (!rst_n)
    (int'(ptw_cnt_q) <= L2_RDQ_N) && (int'(rd_cnt_q) <= L2_RDQ_N) &&
    (int'(wr_cnt_q)  <= L2_WRQ_N) && (int'(pf_cnt_q) <= L2_PFQ_N) &&
    (int'(rout_cnt_q) <= L2_ROUT_N))
    else $error("[SVA_L2] bank=%0d queue overflow ptw=%0d rd=%0d wr=%0d pf=%0d rout=%0d",
                bank_id_i, ptw_cnt_q, rd_cnt_q, wr_cnt_q, pf_cnt_q, rout_cnt_q);

  for (genvar i = 0; i < L2_MSHR_N; i++) begin : g_mshr_chk
    a_l2_mshr_bounds: assert property (@(posedge clk) disable iff (!rst_n)
      (mshr_state[i] != MS_FREE) |-> ((int'(mshr_waiter_cnt[i]) <= L2_WAIT_N) && (mshr_beats_done[i] <= 2'd2)))
      else $error("[SVA_L2] bank=%0d MSHR[%0d] waiter_cnt=%0d beats=%0d out of bounds",
                  bank_id_i, i, mshr_waiter_cnt[i], mshr_beats_done[i]);
  end

  // ---- Liveness / progress watchdog (no active MSHR or VQD stuck indefinitely) ----
  l2_mshr_st_e mshr_st_prev_q [L2_MSHR_N];
  int unsigned mshr_age_q     [L2_MSHR_N];
  l2_vqd_st_e  vqd_st_prev_q  [L2_VQD_N];
  int unsigned vqd_age_q      [L2_VQD_N];

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      for (int i = 0; i < L2_MSHR_N; i++) begin
        mshr_st_prev_q[i] <= MS_FREE;
        mshr_age_q[i]     <= 0;
      end
      for (int v = 0; v < L2_VQD_N; v++) begin
        vqd_st_prev_q[v] <= VQ_FREE;
        vqd_age_q[v]     <= 0;
      end
    end else begin
      for (int i = 0; i < L2_MSHR_N; i++) begin
        mshr_st_prev_q[i] <= mshr_state[i];
        if ((mshr_state[i] == MS_FREE) || (mshr_state[i] != mshr_st_prev_q[i]) ||
            (dn_r_hs && (dn_r_slot == L2_MSHR_W'(i)))) begin
          mshr_age_q[i] <= 0;
        end else if (mshr_age_q[i] <= WATCHDOG_CYC) begin
          mshr_age_q[i] <= mshr_age_q[i] + 1;
        end
      end
      for (int v = 0; v < L2_VQD_N; v++) begin
        vqd_st_prev_q[v] <= vqd_state[v];
        if ((vqd_state[v] == VQ_FREE) || (vqd_state[v] != vqd_st_prev_q[v])) begin
          vqd_age_q[v] <= 0;
        end else if (vqd_age_q[v] <= WATCHDOG_CYC) begin
          vqd_age_q[v] <= vqd_age_q[v] + 1;
        end
      end
    end
  end

  for (genvar i = 0; i < L2_MSHR_N; i++) begin : g_l2_mshr_wd
    a_l2_mshr_liveness: assert property (@(posedge clk) disable iff (!rst_n)
      mshr_age_q[i] < WATCHDOG_CYC)
      else $error("[SVA_L2] bank=%0d MSHR[%0d] stuck in state=%0d line=%0h for >=%0d cycles",
                  bank_id_i, i, mshr_state[i], mshr_line[i], WATCHDOG_CYC);
  end
  for (genvar v = 0; v < L2_VQD_N; v++) begin : g_l2_vqd_wd
    a_l2_vqd_liveness: assert property (@(posedge clk) disable iff (!rst_n)
      vqd_age_q[v] < WATCHDOG_CYC)
      else $error("[SVA_L2] bank=%0d VQD[%0d] stuck in state=%0d for >=%0d cycles",
                  bank_id_i, v, vqd_state[v], WATCHDOG_CYC);
  end

  c_l2_refill: cover property (@(posedge clk) disable iff (!rst_n) s2_exec && (s2_kind == OP_REFILL));
  c_l2_mshr_alloc: cover property (@(posedge clk) disable iff (!rst_n) s3_mshr_alloc_v);
  c_l2_vqd_alloc:  cover property (@(posedge clk) disable iff (!rst_n) s3_vqd_alloc_v);

endmodule

// =========================================================================
// 2. L3 Slice Checker (bound to l3_slice, 4 instances)
// =========================================================================
module sva_l3_slice
  import l3_pkg::*;
#(
  parameter int WATCHDOG_CYC = 16384
) (
  input logic                                  clk,
  input logic                                  rst_n,
  input logic [L3_SLICE_W-1:0]                 slice_id_i,
  // S3 tag compare
  input logic                                  s3_exec,
  input l3_op_e                                s3_kind,
  input logic [L3_MSHR_W-1:0]                  s3_mshr_slot,
  input logic [L3_WAYS-1:0]                    s3_hit_vec,
  // MSHR state arrays
  input l3_mshr_st_e [L3_MSHR_N-1:0]           mshr_state,
  input logic [L3_MSHR_N-1:0][L3_LINE_W-1:0]   mshr_line,
  input logic [L3_MSHR_N-1:0]                  mshr_stale_drop,
  input logic [L3_MSHR_N-1:0]                  mshr_is_bypass,
  input logic [L3_MSHR_N-1:0][2:0]             mshr_waiter_cnt,
  input logic [L3_MSHR_N-1:0][1:0]             mshr_beats_done,
  // VQD state arrays
  input l3_vqd_st_e [L3_VQD_N-1:0]             vqd_state,
  // Alloc & downstream handshakes
  input logic                                  s3_mshr_alloc_v,
  input logic [L3_MSHR_W-1:0]                  s3_mshr_alloc_idx,
  input logic                                  s3_vqd_alloc_v,
  input logic [L3_VQD_W-1:0]                   s3_vqd_alloc_idx,
  input logic                                  dn_r_hs,
  input logic [L3_MSHR_W-1:0]                  dn_r_slot,
  input logic                                  dn_b_hs,
  input logic [L3_VQD_W-1:0]                   dn_b_slot,
  // Queue occupancies
  input logic [3:0]                            rd_cnt_q,
  input logic [3:0]                            wr_cnt_q,
  input logic [3:0]                            pf_cnt_q,
  input logic [4:0]                            rout_cnt_q
);

  // ---- L3 Tag way-hit $onehot0 (skip bypass refill where tag_re was 0) ----
  wire s3_tag_valid = s3_exec && !((s3_kind == L3_OP_REFILL) && mshr_is_bypass[s3_mshr_slot]);

  a_l3_tag_hit_oh0: assert property (@(posedge clk) disable iff (!rst_n)
    s3_tag_valid |-> $onehot0(s3_hit_vec))
    else $error("[SVA_L3] slice=%0d duplicate tag way hit: %b (kind=%0d)", slice_id_i, s3_hit_vec, s3_kind);

  // ---- L3 MSHR active-line uniqueness ----
  logic mshr_dup_line;
  always_comb begin
    mshr_dup_line = 1'b0;
    for (int i = 0; i < L3_MSHR_N; i++) begin
      for (int j = i + 1; j < L3_MSHR_N; j++) begin
        if ((mshr_state[i] != L3_MS_FREE) && !mshr_stale_drop[i] &&
            (mshr_state[j] != L3_MS_FREE) && !mshr_stale_drop[j] &&
            (mshr_line[i] == mshr_line[j])) begin
          mshr_dup_line = 1'b1;
        end
      end
    end
  end

  a_l3_mshr_unique_line: assert property (@(posedge clk) disable iff (!rst_n)
    !mshr_dup_line)
    else $error("[SVA_L3] slice=%0d duplicate active MSHR line", slice_id_i);

  // ---- MSHR / VQD allocation & downstream handshake integrity ----
  a_l3_mshr_alloc_free: assert property (@(posedge clk) disable iff (!rst_n)
    s3_mshr_alloc_v |-> (mshr_state[s3_mshr_alloc_idx] == L3_MS_FREE))
    else $error("[SVA_L3] slice=%0d MSHR alloc into non-free slot %0d (state=%0d)",
                slice_id_i, s3_mshr_alloc_idx, mshr_state[s3_mshr_alloc_idx]);

  a_l3_vqd_alloc_free: assert property (@(posedge clk) disable iff (!rst_n)
    s3_vqd_alloc_v |-> (vqd_state[s3_vqd_alloc_idx] == L3_VQ_FREE))
    else $error("[SVA_L3] slice=%0d VQD alloc into non-free slot %0d (state=%0d)",
                slice_id_i, s3_vqd_alloc_idx, vqd_state[s3_vqd_alloc_idx]);

  a_l3_dn_r_wait: assert property (@(posedge clk) disable iff (!rst_n)
    dn_r_hs |-> (mshr_state[dn_r_slot] == L3_MS_WAIT_R))
    else $error("[SVA_L3] slice=%0d downstream R beat for slot %0d not in L3_MS_WAIT_R", slice_id_i, dn_r_slot);

  a_l3_dn_b_wait: assert property (@(posedge clk) disable iff (!rst_n)
    dn_b_hs |-> (vqd_state[dn_b_slot] == L3_VQ_WAIT_B))
    else $error("[SVA_L3] slice=%0d downstream B resp for VQD slot %0d not in L3_VQ_WAIT_B", slice_id_i, dn_b_slot);

  // ---- Queue & per-MSHR bounds ----
  a_l3_queue_bounds: assert property (@(posedge clk) disable iff (!rst_n)
    (int'(rd_cnt_q) <= L3_RDQ_N) && (int'(wr_cnt_q) <= L3_WRQ_N) &&
    (int'(pf_cnt_q) <= L3_PFQ_N) && (int'(rout_cnt_q) <= L3_ROUT_N))
    else $error("[SVA_L3] slice=%0d queue overflow rd=%0d wr=%0d pf=%0d rout=%0d",
                slice_id_i, rd_cnt_q, wr_cnt_q, pf_cnt_q, rout_cnt_q);

  for (genvar i = 0; i < L3_MSHR_N; i++) begin : g_l3_mshr_chk
    a_l3_mshr_bounds: assert property (@(posedge clk) disable iff (!rst_n)
      (mshr_state[i] != L3_MS_FREE) |-> ((int'(mshr_waiter_cnt[i]) <= L3_WAIT_N) && (mshr_beats_done[i] <= 2'd2)))
      else $error("[SVA_L3] slice=%0d MSHR[%0d] waiter_cnt=%0d beats=%0d out of bounds",
                  slice_id_i, i, mshr_waiter_cnt[i], mshr_beats_done[i]);
  end

  // ---- Liveness / progress watchdog ----
  l3_mshr_st_e mshr_st_prev_q [L3_MSHR_N];
  int unsigned mshr_age_q     [L3_MSHR_N];
  l3_vqd_st_e  vqd_st_prev_q  [L3_VQD_N];
  int unsigned vqd_age_q      [L3_VQD_N];

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      for (int i = 0; i < L3_MSHR_N; i++) begin
        mshr_st_prev_q[i] <= L3_MS_FREE;
        mshr_age_q[i]     <= 0;
      end
      for (int v = 0; v < L3_VQD_N; v++) begin
        vqd_st_prev_q[v] <= L3_VQ_FREE;
        vqd_age_q[v]     <= 0;
      end
    end else begin
      for (int i = 0; i < L3_MSHR_N; i++) begin
        mshr_st_prev_q[i] <= mshr_state[i];
        if ((mshr_state[i] == L3_MS_FREE) || (mshr_state[i] != mshr_st_prev_q[i]) ||
            (dn_r_hs && (dn_r_slot == L3_MSHR_W'(i)))) begin
          mshr_age_q[i] <= 0;
        end else if (mshr_age_q[i] <= WATCHDOG_CYC) begin
          mshr_age_q[i] <= mshr_age_q[i] + 1;
        end
      end
      for (int v = 0; v < L3_VQD_N; v++) begin
        vqd_st_prev_q[v] <= vqd_state[v];
        if ((vqd_state[v] == L3_VQ_FREE) || (vqd_state[v] != vqd_st_prev_q[v])) begin
          vqd_age_q[v] <= 0;
        end else if (vqd_age_q[v] <= WATCHDOG_CYC) begin
          vqd_age_q[v] <= vqd_age_q[v] + 1;
        end
      end
    end
  end

  for (genvar i = 0; i < L3_MSHR_N; i++) begin : g_l3_mshr_wd
    a_l3_mshr_liveness: assert property (@(posedge clk) disable iff (!rst_n)
      mshr_age_q[i] < WATCHDOG_CYC)
      else $error("[SVA_L3] slice=%0d MSHR[%0d] stuck in state=%0d line=%0h for >=%0d cycles",
                  slice_id_i, i, mshr_state[i], mshr_line[i], WATCHDOG_CYC);
  end
  for (genvar v = 0; v < L3_VQD_N; v++) begin : g_l3_vqd_wd
    a_l3_vqd_liveness: assert property (@(posedge clk) disable iff (!rst_n)
      vqd_age_q[v] < WATCHDOG_CYC)
      else $error("[SVA_L3] slice=%0d VQD[%0d] stuck in state=%0d for >=%0d cycles",
                  slice_id_i, v, vqd_state[v], WATCHDOG_CYC);
  end

  c_l3_refill:     cover property (@(posedge clk) disable iff (!rst_n) s3_exec && (s3_kind == L3_OP_REFILL));
  c_l3_mshr_alloc: cover property (@(posedge clk) disable iff (!rst_n) s3_mshr_alloc_v);
  c_l3_vqd_alloc:  cover property (@(posedge clk) disable iff (!rst_n) s3_vqd_alloc_v);

endmodule

// =========================================================================
// 3. L2 <-> L3 Credit & Outstanding Transaction Conservation (bound to l3_cache)
// =========================================================================
module sva_l2_l3_coh
  import l2_pkg::L2_BANKS, l2_pkg::L2_MSHR_N, l2_pkg::L2_VQD_N;
  import l3_pkg::*;
(
  input logic       clk,
  input logic       rst_n,
  // Upstream L2 <-> L3 AXI4
  input logic       up_arvalid,
  input logic       up_arready,
  input logic [5:0] up_arid,
  input logic       up_rvalid,
  input logic       up_rready,
  input logic [5:0] up_rid,
  input logic       up_rlast,
  input logic       up_awvalid,
  input logic       up_awready,
  input logic [5:0] up_awid,
  input logic       up_bvalid,
  input logic       up_bready,
  input logic [5:0] up_bid,
  // L3 internal queue counts
  input logic [3:0] up_ar_cnt_q,
  input logic [3:0] up_aw_cnt_q,
  input logic [4:0] up_w_cnt_q,
  input logic [4:0] up_r_cnt_q,
  input logic [4:0] up_b_cnt_q,
  // Downstream L3 -> DDR AXI4
  input logic       d_arvalid,
  input logic       d_arready,
  input logic [5:0] d_arid,
  input logic [7:0] d_arlen,
  input logic       d_rvalid,
  input logic       d_rready,
  input logic [5:0] d_rid,
  input logic       d_awvalid,
  input logic       d_awready,
  input logic [5:0] d_awid,
  input logic       d_bvalid,
  input logic       d_bready,
  input logic [5:0] d_bid
);

  localparam int MAX_L2_RD = L2_BANKS * L2_MSHR_N; // 24
  localparam int MAX_L2_WR = L2_BANKS * L2_VQD_N;  // 16
  localparam int MAX_L3_RD = L3_SLICES * L3_MSHR_N; // 32
  localparam int MAX_L3_WR = L3_SLICES * L3_VQD_N;  // 32

  wire up_ar_hs   = up_arvalid && up_arready;
  wire up_r_hs    = up_rvalid  && up_rready;
  wire up_rl_hs   = up_r_hs    && up_rlast;
  wire up_aw_hs   = up_awvalid && up_awready;
  wire up_b_hs    = up_bvalid  && up_bready;

  wire dn_ar_hs   = d_arvalid  && d_arready;
  wire dn_r_hs    = d_rvalid   && d_rready;
  wire dn_aw_hs   = d_awvalid  && d_awready;
  wire dn_b_hs    = d_bvalid   && d_bready;

  logic [5:0]  up_rd_out_q, up_wr_out_q;
  logic [63:0] up_rd_id_act_q, up_wr_id_act_q;

  logic [6:0]  dn_rd_out_q, dn_wr_out_q;
  logic [63:0] dn_rd_id_act_q, dn_wr_id_act_q;
  logic [8:0]  dn_rd_rem_q [64];

  wire dn_r_last_int = dn_r_hs && dn_rd_id_act_q[d_rid] && (dn_rd_rem_q[d_rid] == 9'd1);

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      up_rd_out_q    <= '0;
      up_wr_out_q    <= '0;
      up_rd_id_act_q <= '0;
      up_wr_id_act_q <= '0;
      dn_rd_out_q    <= '0;
      dn_wr_out_q    <= '0;
      dn_rd_id_act_q <= '0;
      dn_wr_id_act_q <= '0;
      for (int i = 0; i < 64; i++) dn_rd_rem_q[i] <= 9'd0;
    end else begin
      up_rd_out_q <= up_rd_out_q + 6'(up_ar_hs) - 6'(up_rl_hs);
      up_wr_out_q <= up_wr_out_q + 6'(up_aw_hs) - 6'(up_b_hs);
      if (up_rl_hs) up_rd_id_act_q[up_rid]  <= 1'b0;
      if (up_ar_hs) up_rd_id_act_q[up_arid] <= 1'b1;
      if (up_b_hs)  up_wr_id_act_q[up_bid]  <= 1'b0;
      if (up_aw_hs) up_wr_id_act_q[up_awid] <= 1'b1;

      dn_rd_out_q <= dn_rd_out_q + 7'(dn_ar_hs) - 7'(dn_r_last_int);
      dn_wr_out_q <= dn_wr_out_q + 7'(dn_aw_hs) - 7'(dn_b_hs);
      if (dn_r_hs && dn_rd_id_act_q[d_rid]) begin
        if (dn_rd_rem_q[d_rid] == 9'd1) begin
          dn_rd_id_act_q[d_rid] <= 1'b0;
          dn_rd_rem_q[d_rid]    <= 9'd0;
        end else begin
          dn_rd_rem_q[d_rid] <= dn_rd_rem_q[d_rid] - 9'd1;
        end
      end
      if (dn_ar_hs) begin
        dn_rd_id_act_q[d_arid] <= 1'b1;
        dn_rd_rem_q[d_arid]    <= 9'(d_arlen) + 9'd1;
      end
      if (dn_b_hs)  dn_wr_id_act_q[d_bid]  <= 1'b0;
      if (dn_aw_hs) dn_wr_id_act_q[d_awid] <= 1'b1;
    end
  end

  // ---- L2 <-> L3 upstream outstanding conservation & ID uniqueness ----
  a_l2l3_rd_no_underflow: assert property (@(posedge clk) disable iff (!rst_n)
    up_r_hs |-> ((up_rd_out_q != '0) && up_rd_id_act_q[up_rid]))
    else $error("[SVA_L2L3] orphan/unmatched L3->L2 R beat rid=%0d rd_out=%0d", up_rid, up_rd_out_q);

  a_l2l3_rd_id_unique: assert property (@(posedge clk) disable iff (!rst_n)
    up_ar_hs |-> !up_rd_id_act_q[up_arid])
    else $error("[SVA_L2L3] L2->L3 duplicate in-flight ARID=%0d", up_arid);

  a_l2l3_rd_bounds: assert property (@(posedge clk) disable iff (!rst_n)
    int'(up_rd_out_q) <= MAX_L2_RD)
    else $error("[SVA_L2L3] L2->L3 outstanding reads %0d exceeds max %0d", up_rd_out_q, MAX_L2_RD);

  a_l2l3_wr_no_underflow: assert property (@(posedge clk) disable iff (!rst_n)
    up_b_hs |-> ((up_wr_out_q != '0) && up_wr_id_act_q[up_bid]))
    else $error("[SVA_L2L3] orphan/unmatched L3->L2 B resp bid=%0d wr_out=%0d", up_bid, up_wr_out_q);

  a_l2l3_wr_id_unique: assert property (@(posedge clk) disable iff (!rst_n)
    up_aw_hs |-> !up_wr_id_act_q[up_awid])
    else $error("[SVA_L2L3] L2->L3 duplicate in-flight AWID=%0d", up_awid);

  a_l2l3_wr_bounds: assert property (@(posedge clk) disable iff (!rst_n)
    int'(up_wr_out_q) <= MAX_L2_WR)
    else $error("[SVA_L2L3] L2->L3 outstanding writes %0d exceeds max %0d", up_wr_out_q, MAX_L2_WR);

  // ---- L3 top-level queue count bounds ----
  a_l3_top_q_bounds: assert property (@(posedge clk) disable iff (!rst_n)
    (int'(up_ar_cnt_q) <= L3_UP_ARQ_N) && (int'(up_aw_cnt_q) <= L3_UP_AWQ_N) &&
    (int'(up_w_cnt_q)  <= L3_UP_WQ_N)  && (int'(up_r_cnt_q)  <= L3_UP_RQ_N)  &&
    (int'(up_b_cnt_q)  <= L3_UP_BQ_N))
    else $error("[SVA_L2L3] L3 top queue overflow ar=%0d aw=%0d w=%0d r=%0d b=%0d",
                up_ar_cnt_q, up_aw_cnt_q, up_w_cnt_q, up_r_cnt_q, up_b_cnt_q);

  // ---- L3 -> DDR downstream outstanding conservation ----
  a_l3ddr_rd_no_underflow: assert property (@(posedge clk) disable iff (!rst_n)
    dn_r_hs |-> ((dn_rd_out_q != '0) && dn_rd_id_act_q[d_rid]))
    else $error("[SVA_L2L3] orphan/unmatched DDR->L3 R beat rid=%0d rd_out=%0d", d_rid, dn_rd_out_q);

  a_l3ddr_rd_bounds: assert property (@(posedge clk) disable iff (!rst_n)
    int'(dn_rd_out_q) <= MAX_L3_RD)
    else $error("[SVA_L2L3] L3->DDR outstanding reads %0d exceeds max %0d", dn_rd_out_q, MAX_L3_RD);

  a_l3ddr_wr_no_underflow: assert property (@(posedge clk) disable iff (!rst_n)
    dn_b_hs |-> ((dn_wr_out_q != '0) && dn_wr_id_act_q[d_bid]))
    else $error("[SVA_L2L3] orphan/unmatched DDR->L3 B resp bid=%0d wr_out=%0d", d_bid, dn_wr_out_q);

  a_l3ddr_wr_bounds: assert property (@(posedge clk) disable iff (!rst_n)
    int'(dn_wr_out_q) <= MAX_L3_WR)
    else $error("[SVA_L2L3] L3->DDR outstanding writes %0d exceeds max %0d", dn_wr_out_q, MAX_L3_WR);

  c_l2l3_rd_hs: cover property (@(posedge clk) disable iff (!rst_n) up_ar_hs);
  c_l2l3_wr_hs: cover property (@(posedge clk) disable iff (!rst_n) up_aw_hs);
  c_l2l3_multi: cover property (@(posedge clk) disable iff (!rst_n) up_rd_out_q >= 6'd4);

endmodule

/* verilator lint_on DECLFILENAME */
`endif
`default_nettype wire
