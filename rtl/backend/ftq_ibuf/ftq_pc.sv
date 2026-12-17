// Ref: back-end/PreIduQueue.cpp  Unified FTQ-64 ftq_lookup_entries[] (S0/S2/PD/Mispred 4-writer ring +
// FE/EXU/ROB/CM/DIS reads)
`default_nettype none

// Compact 8-bank Unified FTQ-64 PC storage:
//   - 4 mutually-exclusive per-entry writers: S0 (bpu_ptr), S2 (s2_ptr), PD (pd_ptr), Mispred (mispred_idx).
//   - Registered frontend read views: ifu_ptr (+ ifu_ptr+1 6b set indices for L1I SRAM pre-launch) and pd_ptr.
//   - 4 random read ports for EXU/PRF (2 PC-ALU + 2 BRU).
//   - 1 shared 8-bank 8:1 sequential window (anchored at comm_ptr) for ROB head + 8 Commit ports.
//   - 1 shared 8-bank 8:1 sequential window (anchored at dis_idx[0]) for 8 Dispatch ports (32-bit PC only).
module ftq_pc import ttg_cfg_pkg::*; import ftq_ibuf_pkg::*; (
  input  logic                         clk,
  input  logic                         rst_n,
  input  logic                         flush,
  input  logic                         recover,
  input  logic [FTQ_IDX_WIDTH-1:0]     recover_idx,
  // 1. S0 allocate write port (at s0_idx)
  input  logic                         s0_wr_en,
  input  logic [FTQ_IDX_WIDTH-1:0]     s0_idx,
  input  logic [XLEN_BITS-1:0]         s0_addr,
  // 2. BPU S2 fill / S3 in-place patch write port (mutually exclusive: s2_idx vs s2_idx-1)
  input  logic                         s2_wr_en,
  input  logic                         sc_patch_en,
  input  logic [FTQ_IDX_WIDTH-1:0]     s2_idx,
  input  logic [BACKEND_FETCH_WIDTH-1:0] s2_pred_dir,
  input  logic [XLEN_BITS-1:0]         s2_next_pc,
  // 3. Predecode in-place update write port (at pd_idx)
  input  logic                         pd_fire,
  input  logic [FTQ_IDX_WIDTH-1:0]     pd_idx,
  input  logic                         pd_carry,
  input  logic [XLEN_BITS-1:0]         pd_pc0,
  input  logic [BACKEND_FETCH_WIDTH-1:0] pd_pred_dir,
  input  logic [BACKEND_FETCH_WIDTH-1:0] pd_is_rvc,
  input  logic [XLEN_BITS-1:0]         pd_next_pc,
  // 4. Branch mispredict target fix-up (mutually exclusive with s0/s2/pd)
  input  logic                         mispred_en,
  input  logic [FTQ_IDX_WIDTH-1:0]     mispred_idx,
  input  logic [XLEN_BITS-1:0]         mispred_target,
  // Frontend registered read pointers & outputs (pure reads of bank_q)
  input  logic [FTQ_IDX_WIDTH-1:0]     ifu_ptr,
  output logic [XLEN_BITS-1:0]         ifu_addr,
  output logic [5:0]                   ifu_next_set_idx,
  output logic [XLEN_BITS-1:0]         pd_base_pc,
  output logic [BACKEND_FETCH_WIDTH-1:0] pd_out_pred_dir,
  output logic [XLEN_BITS-1:0]         pd_out_next_pc,
  // Oldest live FTQ index (anchor for 8-bank commit + ROB window)
  input  logic [FTQ_IDX_WIDTH-1:0]     ftq_head,
  // EXU/PRF random read ports (2 PC-ALU + 2 BRU = 4 ports)
  input  logic [FTQ_IDX_WIDTH-1:0]     prf_idx [FTQ_PRF_PC_PORT_NUM],
  input  logic [FTQ_OFFSET_WIDTH-1:0]  prf_off [FTQ_PRF_PC_PORT_NUM],
  output logic [XLEN_BITS-1:0]         prf_pc [FTQ_PRF_PC_PORT_NUM],
  output logic                         prf_pred_taken [FTQ_PRF_PC_PORT_NUM],
  output logic                         prf_is_rvc [FTQ_PRF_PC_PORT_NUM],
  output logic [XLEN_BITS-1:0]         prf_next_pc [FTQ_PRF_PC_PORT_NUM],
  // ROB head read port (reuses 8-bank commit window)
  /* verilator lint_off UNUSEDSIGNAL */
  input  logic [FTQ_IDX_WIDTH-1:0]     rob_idx,
  /* verilator lint_on UNUSEDSIGNAL */
  input  logic [FTQ_OFFSET_WIDTH-1:0]  rob_off,
  output logic [XLEN_BITS-1:0]         rob_pc,
  output logic                         rob_is_rvc,
  // Commit 8-wide read ports (8-bank 8:1 window)
  input  logic [FTQ_IDX_WIDTH-1:0]     cm_idx [COMMIT_WIDTH],
  input  logic [FTQ_OFFSET_WIDTH-1:0]  cm_off [COMMIT_WIDTH],
  output logic [XLEN_BITS-1:0]         cm_pc [COMMIT_WIDTH],
  output logic                         cm_pred_taken [COMMIT_WIDTH],
  output logic                         cm_is_rvc [COMMIT_WIDTH],
  output logic [XLEN_BITS-1:0]         cm_next_pc [COMMIT_WIDTH],
  // Dispatch 8-wide read ports (8-bank 8:1 window, 32-bit PC for MDP/prefetchers)
  input  logic [FTQ_IDX_WIDTH-1:0]     dis_idx [DECODE_WIDTH],
  input  logic [FTQ_OFFSET_WIDTH-1:0]  dis_off [DECODE_WIDTH],
  output logic [31:0]                  dis_pc [DECODE_WIDTH],
  output logic                         dis_is_rvc [DECODE_WIDTH]
);

  localparam int NB = FTQ_PC_BANKS;
  localparam int NL = FTQ_SIZE / NB;
  localparam int BW = $clog2(NB);
  localparam int LW = $clog2(NL);

  typedef struct packed {
    logic [XLEN_BITS-1:0]           pc0;
    logic                           carry;
    logic [BACKEND_FETCH_WIDTH-1:0] pred_taken;
    logic [BACKEND_FETCH_WIDTH-1:0] is_rvc;
    logic [XLEN_BITS-1:0]           next_pc;
  } ftq_pc_ent_t;

  ftq_pc_ent_t mem_q [FTQ_SIZE];

  // 1-entry registered pd_head cache (tracks mem_q[pd_idx] 0-cycle exact; removes 64:1 mux before front_top predecode)
  logic [XLEN_BITS-1:0]           pd_head_pc0_q,      pd_head_pc0_d;
  logic [BACKEND_FETCH_WIDTH-1:0] pd_head_pred_dir_q, pd_head_pred_dir_d;
  logic [XLEN_BITS-1:0]           pd_head_next_pc_q,  pd_head_next_pc_d;

  /* verilator lint_off UNUSEDSIGNAL */
  function automatic logic [XLEN_BITS-1:0] ent_pc(
    input ftq_pc_ent_t                 e,
    input logic [FTQ_OFFSET_WIDTH-1:0] off
  );
    logic [4:0] step;
    step = (off == '0) ? 5'd0 : ({1'b0, off} + {4'b0, e.carry});
    return e.pc0 + (XLEN_BITS'(step) << SLOT_SHIFT);
  endfunction
  /* verilator lint_on UNUSEDSIGNAL */

  // ---- 0. Frontend registered read views (ifu_ptr, ifu_ptr+1 set indices; pd_ptr from 1-entry pd_head cache) ----
  always_comb begin
    /* verilator lint_off UNUSEDSIGNAL */
    ftq_pc_ent_t ie0, ie1;
    /* verilator lint_on UNUSEDSIGNAL */
    logic [FTQ_IDX_WIDTH-1:0] ifu_p1;
    ifu_p1           = ifu_ptr + FTQ_IDX_WIDTH'(1);
    ie0              = mem_q[ifu_ptr];
    ie1              = mem_q[ifu_p1];
    ifu_addr         = ie0.pc0;
    ifu_next_set_idx = ie1.pc0[11:6];
    pd_base_pc       = pd_head_pc0_q;
    pd_out_pred_dir  = pd_head_pred_dir_q;
    pd_out_next_pc   = pd_head_next_pc_q;
  end

  // Mutually-exclusive S2 fill / S3 in-place SC patch write address
  logic                     s2_wr_any;
  logic [FTQ_IDX_WIDTH-1:0] s2_wr_idx;
  assign s2_wr_any = s2_wr_en || sc_patch_en;
  assign s2_wr_idx = sc_patch_en ? (s2_idx - FTQ_IDX_WIDTH'(1)) : s2_idx;

  // Next-cycle pd_head cache update: compute stay / adv / rec / zero in parallel so pd_fire is a late 2:1 mux.
  always_comb begin
    /* verilator lint_off UNUSEDSIGNAL */
    ftq_pc_ent_t pe_p1, pe_rec, pe_zero;
    /* verilator lint_on UNUSEDSIGNAL */
    logic [FTQ_IDX_WIDTH-1:0]       pd_p1, rec_p1;
    logic [XLEN_BITS-1:0]           stay_pc0, adv_pc0, rec_pc0, zero_pc0;
    logic [BACKEND_FETCH_WIDTH-1:0] stay_pred, adv_pred, rec_pred, zero_pred;
    logic [XLEN_BITS-1:0]           stay_next, adv_next, rec_next, zero_next;

    pd_p1   = pd_idx + FTQ_IDX_WIDTH'(1);
    rec_p1  = recover_idx + FTQ_IDX_WIDTH'(1);
    pe_p1   = mem_q[pd_p1];
    pe_rec  = mem_q[rec_p1];
    pe_zero = mem_q[0];

    // Candidate 1: stay at pd_idx (!flush && !recover && !pd_fire)
    stay_pc0  = pd_head_pc0_q;
    stay_pred = pd_head_pred_dir_q;
    stay_next = pd_head_next_pc_q;
    if (mispred_en) begin
      if (mispred_idx == pd_idx) stay_next = mispred_target;
    end else begin
      if (s0_wr_en && (s0_idx == pd_idx)) begin
        stay_pc0  = s0_addr;
        stay_pred = '0;
        stay_next = '0;
      end
      if (s2_wr_any && (s2_wr_idx == pd_idx)) begin
        stay_pred = s2_pred_dir;
        stay_next = s2_next_pc;
      end
    end

    // Candidate 2: advance to pd_idx + 1 (!flush && !recover && pd_fire; pd_idx != pd_p1)
    adv_pc0  = pe_p1.pc0;
    adv_pred = pe_p1.pred_taken;
    adv_next = pe_p1.next_pc;
    if (mispred_en) begin
      if (mispred_idx == pd_p1) adv_next = mispred_target;
    end else begin
      if (s0_wr_en && (s0_idx == pd_p1)) begin
        adv_pc0  = s0_addr;
        adv_pred = '0;
        adv_next = '0;
      end
      if (s2_wr_any && (s2_wr_idx == pd_p1)) begin
        adv_pred = s2_pred_dir;
        adv_next = s2_next_pc;
      end
    end

    // Candidate 3: recover to recover_idx + 1 (!flush && recover)
    rec_pc0  = pe_rec.pc0;
    rec_pred = pe_rec.pred_taken;
    rec_next = pe_rec.next_pc;
    if (mispred_en) begin
      if (mispred_idx == rec_p1) rec_next = mispred_target;
    end else begin
      if (s0_wr_en && (s0_idx == rec_p1)) begin
        rec_pc0  = s0_addr;
        rec_pred = '0;
        rec_next = '0;
      end
      if (s2_wr_any && (s2_wr_idx == rec_p1)) begin
        rec_pred = s2_pred_dir;
        rec_next = s2_next_pc;
      end
      if (pd_fire && (pd_idx == rec_p1)) begin
        rec_pc0  = pd_pc0;
        rec_pred = pd_pred_dir;
        rec_next = pd_next_pc;
      end
    end

    // Candidate 4: reset / flush to entry 0 (!rst_n || flush)
    zero_pc0  = pe_zero.pc0;
    zero_pred = pe_zero.pred_taken;
    zero_next = pe_zero.next_pc;
    if (mispred_en) begin
      if (mispred_idx == '0) zero_next = mispred_target;
    end else begin
      if (s0_wr_en && (s0_idx == '0)) begin
        zero_pc0  = s0_addr;
        zero_pred = '0;
        zero_next = '0;
      end
      if (s2_wr_any && (s2_wr_idx == '0)) begin
        zero_pred = s2_pred_dir;
        zero_next = s2_next_pc;
      end
      if (pd_fire && (pd_idx == '0)) begin
        zero_pc0  = pd_pc0;
        zero_pred = pd_pred_dir;
        zero_next = pd_next_pc;
      end
    end

    if (!rst_n || flush) begin
      pd_head_pc0_d      = zero_pc0;
      pd_head_pred_dir_d = zero_pred;
      pd_head_next_pc_d  = zero_next;
    end else if (recover) begin
      pd_head_pc0_d      = rec_pc0;
      pd_head_pred_dir_d = rec_pred;
      pd_head_next_pc_d  = rec_next;
    end else if (pd_fire) begin
      pd_head_pc0_d      = adv_pc0;
      pd_head_pred_dir_d = adv_pred;
      pd_head_next_pc_d  = adv_next;
    end else begin
      pd_head_pc0_d      = stay_pc0;
      pd_head_pred_dir_d = stay_pred;
      pd_head_next_pc_d  = stay_next;
    end
  end

  // ---- 1. EXU/PRF 4 random read ports ----
  always_comb begin
    for (int p = 0; p < FTQ_PRF_PC_PORT_NUM; p++) begin
      ftq_pc_ent_t e;
      e                 = mem_q[prf_idx[p]];
      prf_pc[p]         = ent_pc(e, prf_off[p]);
      prf_pred_taken[p] = e.pred_taken[prf_off[p]];
      prf_is_rvc[p]     = e.is_rvc[prf_off[p]];
      prf_next_pc[p]    = e.next_pc;
    end
  end

  // ---- 2. Commit 8 + ROB 1 shared 8-bank 8:1 window (anchored at ftq_head) ----
  ftq_pc_ent_t cm_win [NB];
  always_comb begin
    logic [BW-1:0] hb;
    logic [LW-1:0] hl;
    hb = ftq_head[BW-1:0];
    hl = ftq_head[FTQ_IDX_WIDTH-1:BW];
    for (int b = 0; b < NB; b++) begin
      logic [LW-1:0] r;
      r         = (BW'(b) < hb) ? (hl + LW'(1)) : hl;
      cm_win[b] = mem_q[{r, BW'(b)}];
    end
  end

  always_comb begin
    ftq_pc_ent_t re;
    re         = cm_win[rob_idx[BW-1:0]];
    rob_pc     = ent_pc(re, rob_off);
    rob_is_rvc = re.is_rvc[rob_off];
    for (int k = 0; k < COMMIT_WIDTH; k++) begin
      ftq_pc_ent_t ce;
      ce               = cm_win[cm_idx[k][BW-1:0]];
      cm_pc[k]         = ent_pc(ce, cm_off[k]);
      cm_pred_taken[k] = ce.pred_taken[cm_off[k]];
      cm_is_rvc[k]     = ce.is_rvc[cm_off[k]];
      cm_next_pc[k]    = ce.next_pc;
    end
  end

  // ---- 3. Dispatch 8 shared 8-bank 8:1 window (anchored at dis_idx[0], 32-bit PC only) ----
  ftq_pc_ent_t dis_win [NB];
  always_comb begin
    logic [BW-1:0] db;
    logic [LW-1:0] dl;
    db = dis_idx[0][BW-1:0];
    dl = dis_idx[0][FTQ_IDX_WIDTH-1:BW];
    for (int b = 0; b < NB; b++) begin
      logic [LW-1:0] r;
      r          = (BW'(b) < db) ? (dl + LW'(1)) : dl;
      dis_win[b] = mem_q[{r, BW'(b)}];
    end
  end

  always_comb begin
    for (int p = 0; p < DECODE_WIDTH; p++) begin
      /* verilator lint_off UNUSEDSIGNAL */
      ftq_pc_ent_t de;
      /* verilator lint_on UNUSEDSIGNAL */
      logic [31:0] base32;
      logic [4:0]  step;
      de            = dis_win[dis_idx[p][BW-1:0]];
      dis_is_rvc[p] = de.is_rvc[dis_off[p]];
      base32        = de.pc0[31:0];
      step          = (dis_off[p] == '0) ? 5'd0 : ({1'b0, dis_off[p]} + {4'b0, de.carry});
      dis_pc[p]     = base32 + (32'(step) << SLOT_SHIFT);
    end
  end

  // ---- 4. Mutually-exclusive per-entry writes (S0 / S2 or S3 patch / PD / Mispred) ----
  always_ff @(posedge clk) begin
    if (mispred_en) begin
      mem_q[mispred_idx].next_pc <= mispred_target;
    end else begin
      if (s0_wr_en) begin
        mem_q[s0_idx] <= '{
          pc0:        s0_addr,
          carry:      1'b0,
          pred_taken: '0,
          is_rvc:     '0,
          next_pc:    '0
        };
      end
      if (s2_wr_any) begin
        mem_q[s2_wr_idx].pred_taken <= s2_pred_dir;
        mem_q[s2_wr_idx].next_pc    <= s2_next_pc;
      end
      if (pd_fire) begin
        mem_q[pd_idx].pc0        <= pd_pc0;
        mem_q[pd_idx].carry      <= pd_carry;
        mem_q[pd_idx].pred_taken <= pd_pred_dir;
        mem_q[pd_idx].is_rvc     <= pd_is_rvc;
        mem_q[pd_idx].next_pc    <= pd_next_pc;
      end
    end
    pd_head_pc0_q      <= pd_head_pc0_d;
    pd_head_pred_dir_q <= pd_head_pred_dir_d;
    pd_head_next_pc_q  <= pd_head_next_pc_d;
  end

`ifndef SYNTHESIS
  assert property (@(posedge clk) !(s2_wr_en && sc_patch_en));
  assert property (@(posedge clk) !(s0_wr_en && s2_wr_any && (s0_idx == s2_wr_idx)));
  assert property (@(posedge clk) !(s0_wr_en && pd_fire   && (s0_idx == pd_idx)));
  assert property (@(posedge clk) !(s2_wr_any && pd_fire  && (s2_wr_idx == pd_idx)));
  assert property (@(posedge clk) disable iff (!rst_n)
    (pd_head_pc0_q === mem_q[pd_idx].pc0) &&
    (pd_head_pred_dir_q === mem_q[pd_idx].pred_taken) &&
    (pd_head_next_pc_q === mem_q[pd_idx].next_pc));
`endif

endmodule
`default_nettype wire
