// Ref: back-end/Dispatch.cpp  class Dispatch  (16-entry ring DisBuf: head_q/tail_q/cnt_q)
`default_nettype none

// 16-entry 8-bank x 2-entry ring dispatch buffer between Rename and Dispatch:
//   - Zero extra latency: newly enqueued instructions become visible at head on the next cycle.
//   - Pure FF backpressure: dis2ren_ready = (DISBUF_SIZE - cnt_q >= DECODE_WIDTH) = (cnt_q <= 8),
//     pre-registered as ready_q to sever the 5-module dis_fire -> dis2ren_ready -> ren -> idu chain.
//   - Hole-free left-aligned head window: valid_q[i] = (i < cnt_q), pre-registered as 0-level FFs.
//   - Banked 8x2 storage avoids 16x200b shift/compact arrays and cuts write/read muxes in half:
//       * Enqueue: 8 shared 8:1 one-hot muxes (1 per bank) selected by ren_valid prefix rank == tail_k_q[b],
//         driving per-half write enables (we_lo / we_hi) via pure FF tail_hi_q[b].
//       * Split readout: wide payload uses 8 x 2:1 half-bank muxes (pure FF bank_hi_q[b]) +
//         8 x 8:1 one-hot rotate (pure FF head_oh_q), keeping late ren2dis_uop_mdp off any second mux;
//         narrow static decode head_dec_q[0..7] (dis_dec_t only) is pre-registered from next-cycle
//         bank_hi_d / head_oh_d so dispatch_core control/steering reads 0-level FFs at t=0.
//   - Flush/mispredict (kill = rob_flush | dec_mispred) clears head_q/tail_q/cnt_q and derived FFs.
module dispatch_disbuf
  import ttg_cfg_pkg::*;
  import dis_pkg::*;
(
  input  logic                       clk,
  input  logic                       rst_n,
  input  logic                       kill,          // rob_bcast.flush | dec_bcast.mispred
  input  logic [NUM_SLOTS-1:0]       ren_valid,
  input  dis_inst_t                  ren_inst  [NUM_SLOTS],
  input  logic [NUM_SLOTS-1:0]       fire,
  output logic                       dis2ren_ready, // pure FF: cnt_q <= DISBUF_SIZE - NUM_SLOTS
  output logic [NUM_SLOTS-1:0]       valid_q,       // pure FF: left-aligned prefix (i < cnt_q)
  output dis_inst_t                  head_inst [NUM_SLOTS],
  output logic [$clog2(DISBUF_SIZE+1)-1:0] cnt_q
);

  localparam int DEPTH  = DISBUF_SIZE;
  localparam int PTR_W  = $clog2(DEPTH);            // 4 bits (0..15)
  localparam int CNT_W  = $clog2(DEPTH + 1);        // 5 bits (0..16)
  localparam int BNK_W  = $clog2(NUM_SLOTS);        // 3 bits (8 banks)
  localparam int N_CW   = $clog2(NUM_SLOTS + 1);    // 4 bits (0..8)
  localparam int INST_W = $bits(dis_inst_t);
  localparam int DEC_W  = $bits(dis_dec_t);
  // H5a: narrow hot fields bypassed around 2-stage bank_hi_q+head_oh_q via flat 16:1 head_16_oh_q mux
  localparam int FAST_W = 4 * PRF_IDX_WIDTH + LSU_MDP_BITS;

`ifndef SYNTHESIS
  if (DEPTH != 2 * NUM_SLOTS) begin : g_depth_chk
    $error("dispatch_disbuf: requires DISBUF_SIZE == 2 * NUM_SLOTS");
  end
`endif

  // ---- state registers ----
  dis_inst_t               buf_q      [DEPTH];
  dis_dec_t                head_dec_q [NUM_SLOTS];
  dis_dec_t                head_dec_d [NUM_SLOTS];
  logic [PTR_W-1:0]        head_q, head_d;
  logic [PTR_W-1:0]        tail_q, tail_d;
  logic [CNT_W-1:0]        cnt_d;
  logic                    ready_q, ready_d;
  logic [NUM_SLOTS-1:0]    valid_d;
  logic [NUM_SLOTS-1:0]    head_oh_q, head_oh_d;
  logic [DEPTH-1:0]        head_16_oh_q, head_16_oh_d;
  logic [NUM_SLOTS-1:0]    bank_hi_q, bank_hi_d;
  logic [NUM_SLOTS-1:0]    tail_hi_q, tail_hi_d;
  logic [BNK_W-1:0]        tail_k_q [NUM_SLOTS];
  logic [BNK_W-1:0]        tail_k_d [NUM_SLOTS];

  assign dis2ren_ready = ready_q;

  // ---- banked readout of wide payload + flat 16:1 head_16_oh_q mux for hot preg/mdp fields ----
  logic [INST_W-1:0] bank_rd  [NUM_SLOTS];
  logic [FAST_W-1:0] buf_fast [DEPTH];
  always_comb begin
    for (int b = 0; b < NUM_SLOTS; b++) begin
      bank_rd[b] = bank_hi_q[b] ? buf_q[NUM_SLOTS + b] : buf_q[b];
    end
    for (int e = 0; e < DEPTH; e++) begin
      buf_fast[e] = {buf_q[e].dest_preg, buf_q[e].src1_preg, buf_q[e].src2_preg,
                     buf_q[e].src3_preg, buf_q[e].mdp};
    end
  end

  for (genvar i = 0; i < NUM_SLOTS; i++) begin : g_rd_lane
    logic [INST_W-1:0] rot_in [NUM_SLOTS];
    logic [INST_W-1:0] lane_bits;
    logic [FAST_W-1:0] fast_in [DEPTH];
    logic [FAST_W-1:0] fast_bits;
    dis_inst_t         lane_raw;
    for (genvar h = 0; h < NUM_SLOTS; h++) begin : g_rot
      localparam int B_IDX = (h + i) & (NUM_SLOTS - 1);
      assign rot_in[h] = bank_rd[B_IDX];
    end
    for (genvar h = 0; h < DEPTH; h++) begin : g_fast_rot
      localparam int E_IDX = (h + i) & (DEPTH - 1);
      assign fast_in[h] = buf_fast[E_IDX];
    end
    ttg_onehot_mux #(.N(NUM_SLOTS), .W(INST_W)) u_rd_rot (
      .sel(head_oh_q), .data(rot_in), .out(lane_bits)
    );
    ttg_onehot_mux #(.N(DEPTH), .W(FAST_W)) u_rd_fast (
      .sel(head_16_oh_q), .data(fast_in), .out(fast_bits)
    );
    always_comb begin
      lane_raw     = dis_inst_t'(lane_bits);
      head_inst[i] = lane_raw;
      {head_inst[i].dest_preg, head_inst[i].src1_preg, head_inst[i].src2_preg,
       head_inst[i].src3_preg, head_inst[i].mdp} = fast_bits;
      head_inst[i].dec = head_dec_q[i];
    end
  end

  // ---- banked sparse enqueue compaction: 8 shared 8:1 one-hot muxes + per-half WE ----
  logic [INST_W-1:0] ren_inst_bits [NUM_SLOTS];
  always_comb begin
    for (int j = 0; j < NUM_SLOTS; j++) ren_inst_bits[j] = ren_inst[j];
  end

  logic [BNK_W-1:0] enq_rank [NUM_SLOTS];
  assign enq_rank[0] = '0;
  for (genvar j = 1; j < NUM_SLOTS; j++) begin : g_enq_rank
    ttg_popcount #(.N(j), .CW(BNK_W)) u_er (
      .bits(ren_valid[j-1:0]), .count(enq_rank[j])
    );
  end

  logic [NUM_SLOTS-1:0] we_lo, we_hi;
  logic [INST_W-1:0]    bank_wdata [NUM_SLOTS];
  for (genvar b = 0; b < NUM_SLOTS; b++) begin : g_wr_bank
    logic [NUM_SLOTS-1:0] wr_lane_oh;
    logic                 bank_we;
    always_comb begin
      for (int j = 0; j < NUM_SLOTS; j++) begin
        wr_lane_oh[j] = ren_valid[j] && (enq_rank[j] == tail_k_q[b]);
      end
      bank_we  = ready_q && !kill && (|wr_lane_oh);
      we_lo[b] = bank_we && !tail_hi_q[b];
      we_hi[b] = bank_we &&  tail_hi_q[b];
    end
    ttg_onehot_mux #(.N(NUM_SLOTS), .W(INST_W)) u_wr_mux (
      .sel(wr_lane_oh), .data(ren_inst_bits), .out(bank_wdata[b])
    );
  end

  // ---- pointer, count, and pre-registered control next-state ----
  logic [N_CW-1:0] pop_n, enq_n_raw, enq_n;
  ttg_popcount #(.N(NUM_SLOTS), .CW(N_CW)) u_pop_cnt (.bits(fire),      .count(pop_n));
  ttg_popcount #(.N(NUM_SLOTS), .CW(N_CW)) u_enq_cnt (.bits(ren_valid), .count(enq_n_raw));

  always_comb begin
    enq_n   = ready_q ? enq_n_raw : '0;
    head_d  = kill ? '0 : (head_q + PTR_W'(pop_n));
    tail_d  = kill ? '0 : (tail_q + PTR_W'(enq_n));
    cnt_d   = kill ? '0 : (cnt_q + CNT_W'(enq_n) - CNT_W'(pop_n));
    ready_d = (cnt_d <= CNT_W'(DEPTH - NUM_SLOTS));
    for (int i = 0; i < NUM_SLOTS; i++) begin
      valid_d[i] = (cnt_d > CNT_W'(i));
    end
    for (int b = 0; b < NUM_SLOTS; b++) begin
      head_oh_d[b] = (head_d[BNK_W-1:0] == BNK_W'(b));
      bank_hi_d[b] = head_d[PTR_W-1] ^ (BNK_W'(b) < head_d[BNK_W-1:0]);
      tail_hi_d[b] = tail_d[PTR_W-1] ^ (BNK_W'(b) < tail_d[BNK_W-1:0]);
      tail_k_d[b]  = BNK_W'(b) - tail_d[BNK_W-1:0];
    end
    for (int e = 0; e < DEPTH; e++) begin
      head_16_oh_d[e] = (head_d == PTR_W'(e));
    end
  end

  // ---- pre-registered narrow head_dec_q[0..7]: pure-FF buf_win_dec + tail_dec + monotonic binary mux ----
  // Occupied slots (m < cnt_q) read pure-FF buf_q directly, severing late ren_valid / we_lo / we_hi.
  // Only empty tail slots (m >= cnt_q) select from enq_rank-compacted ren_inst[*].dec.
  // Monotonic left-aligned fire[0..7] selects shift_in[0..8] via a 3-stage binary MUX2 tree (fire[7] = 1 MUX2),
  // eliminating the fanout-~232 fire_oh INV/NAND buffer chain before head_dec_q D-pins.
  logic [DEC_W-1:0] ren_dec_bits [NUM_SLOTS];
  always_comb begin
    for (int j = 0; j < NUM_SLOTS; j++) ren_dec_bits[j] = ren_inst[j].dec;
  end

  logic [DEC_W-1:0] tail_dec [NUM_SLOTS];
  for (genvar r = 0; r < NUM_SLOTS; r++) begin : g_tail_dec
    logic [NUM_SLOTS-1:0] t_sel;
    always_comb begin
      for (int j = 0; j < NUM_SLOTS; j++) begin
        t_sel[j] = ren_valid[j] && (enq_rank[j] == BNK_W'(r));
      end
    end
    ttg_onehot_mux #(.N(NUM_SLOTS), .W(DEC_W)) u_tdec_mux (
      .sel(t_sel), .data(ren_dec_bits), .out(tail_dec[r])
    );
  end

  logic [DEC_W-1:0] buf_win_dec [DEPTH];
  logic [DEC_W-1:0] win_dec     [DEPTH];
  always_comb begin
    for (int m = 0; m < DEPTH; m++) begin
      logic [BNK_W-1:0] t_off;
      buf_win_dec[m] = buf_q[head_q + PTR_W'(m)].dec;
      t_off          = BNK_W'(m) - cnt_q[BNK_W-1:0];
      win_dec[m]     = (CNT_W'(m) < cnt_q) ? buf_win_dec[m] : tail_dec[t_off];
    end
  end

  for (genvar i = 0; i < NUM_SLOTS; i++) begin : g_dec_lane
    logic [DEC_W-1:0] shift_in [NUM_SLOTS + 1];
    logic [DEC_W-1:0] dec_bits;
    for (genvar k = 0; k <= NUM_SLOTS; k++) begin : g_sh
      assign shift_in[k] = win_dec[i + k];
    end
    if (NUM_SLOTS == 8) begin : g_bin8
      logic [DEC_W-1:0] w01, w23, w45, w67, w03, w47, w07;
      assign w01      = fire[0] ? shift_in[1] : shift_in[0];
      assign w23      = fire[2] ? shift_in[3] : shift_in[2];
      assign w45      = fire[4] ? shift_in[5] : shift_in[4];
      assign w67      = fire[6] ? shift_in[7] : shift_in[6];
      assign w03      = fire[1] ? w23 : w01;
      assign w47      = fire[5] ? w67 : w45;
      assign w07      = fire[3] ? w47 : w03;
      assign dec_bits = fire[7] ? shift_in[8] : w07;
    end else begin : g_gen_sh
      logic [NUM_SLOTS:0] fire_oh;
      assign fire_oh[0] = !fire[0];
      for (genvar k = 1; k < NUM_SLOTS; k++) begin : g_foh
        assign fire_oh[k] = fire[k - 1] && !fire[k];
      end
      assign fire_oh[NUM_SLOTS] = fire[NUM_SLOTS - 1];
      ttg_onehot_mux #(.N(NUM_SLOTS + 1), .W(DEC_W)) u_dec_sh (
        .sel(fire_oh), .data(shift_in), .out(dec_bits)
      );
    end
    assign head_dec_d[i] = dis_dec_t'(dec_bits);
  end

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      head_q    <= '0;
      tail_q    <= '0;
      cnt_q     <= '0;
      ready_q   <= 1'b1;
      valid_q   <= '0;
      head_oh_q    <= {{(NUM_SLOTS-1){1'b0}}, 1'b1};
      head_16_oh_q <= {{(DEPTH-1){1'b0}}, 1'b1};
      bank_hi_q    <= '0;
      tail_hi_q <= '0;
      for (int b = 0; b < NUM_SLOTS; b++) tail_k_q[b]   <= BNK_W'(b);
      for (int i = 0; i < NUM_SLOTS; i++) head_dec_q[i] <= '0;
      for (int e = 0; e < DEPTH; e++)     buf_q[e]      <= '0;
    end else begin
      head_q    <= head_d;
      tail_q    <= tail_d;
      cnt_q     <= cnt_d;
      ready_q   <= ready_d;
      valid_q   <= valid_d;
      head_oh_q    <= head_oh_d;
      head_16_oh_q <= head_16_oh_d;
      bank_hi_q    <= bank_hi_d;
      tail_hi_q <= tail_hi_d;
      for (int b = 0; b < NUM_SLOTS; b++) begin
        tail_k_q[b] <= tail_k_d[b];
        if (we_lo[b]) buf_q[b]             <= dis_inst_t'(bank_wdata[b]);
        if (we_hi[b]) buf_q[NUM_SLOTS + b] <= dis_inst_t'(bank_wdata[b]);
      end
      for (int i = 0; i < NUM_SLOTS; i++) begin
        head_dec_q[i] <= head_dec_d[i];
      end
    end
  end

`ifndef SYNTHESIS
  always_ff @(posedge clk) begin
    if (rst_n) begin
      assert (cnt_q <= CNT_W'(DEPTH))
        else $error("[dispatch_disbuf] cnt_q=%0d > DEPTH=%0d", cnt_q, DEPTH);
      assert ((head_q + PTR_W'(cnt_q)) == tail_q)
        else $error("[dispatch_disbuf] ring ptr mismatch head=%0d cnt=%0d tail=%0d", head_q, cnt_q, tail_q);
      assert (ready_q == (cnt_q <= CNT_W'(DEPTH - NUM_SLOTS)))
        else $error("[dispatch_disbuf] ready_q=%b mismatch cnt_q=%0d", ready_q, cnt_q);
      assert ($onehot(head_oh_q))
        else $error("[dispatch_disbuf] head_oh_q=%b not onehot", head_oh_q);
      assert ($onehot(head_16_oh_q) && head_16_oh_q[head_q])
        else $error("[dispatch_disbuf] head_16_oh_q=%b mismatch head_q=%0d", head_16_oh_q, head_q);
      assert (CNT_W'(pop_n) <= cnt_q)
        else $error("[dispatch_disbuf] pop_n=%0d > cnt_q=%0d", pop_n, cnt_q);
      if (!kill) begin
        assert ((cnt_q + CNT_W'(enq_n) - CNT_W'(pop_n)) <= CNT_W'(DEPTH))
          else $error("[dispatch_disbuf] overflow cnt=%0d enq=%0d pop=%0d", cnt_q, enq_n, pop_n);
      end
      for (int i = 0; i < NUM_SLOTS; i++) begin
        assert (valid_q[i] == (cnt_q > CNT_W'(i)))
          else $error("[dispatch_disbuf] valid_q[%0d]=%b mismatch cnt_q=%0d", i, valid_q[i], cnt_q);
        assert (!valid_q[i] || (head_dec_q[i] == buf_q[head_q + PTR_W'(i)].dec))
          else $error("[dispatch_disbuf] head_dec_q[%0d] != buf_q[%0d].dec", i, head_q + PTR_W'(i));
        assert (!fire[i] || valid_q[i])
          else $error("[dispatch_disbuf] fire[%0d] without valid_q", i);
        if (i > 0) begin
          assert (!fire[i] || fire[i-1])
            else $error("[dispatch_disbuf] non-contiguous fire=%b", fire);
        end
      end
    end
  end
`endif

endmodule

`default_nettype wire
