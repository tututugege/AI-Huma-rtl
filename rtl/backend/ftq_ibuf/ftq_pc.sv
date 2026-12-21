// Ref: back-end/FtqIbuf.cpp  Unified FTQ-64 ftq_lookup_entries[] (EXP-109: 8->1 commit/train read port)
`default_nettype none

// Compact Unified FTQ-64 PC storage:
//   - 4 mutually-exclusive per-entry writers: S0, S2/S3, PD, Mispred.
//   - Registered frontend read views: ifu_ptr (+ ifu_ptr+1 set idx) and pd_ptr (1-entry cache).
//   - 4 random read ports for EXU/PRF (2 PC-ALU + 2 BRU).
//   - 1 direct read port for ROB head (rob_idx).
//   - 1 direct read port for in-place train_ptr drain (EXP-109; replaces 8-bank 8-wide commit read window!).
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
  input  logic                         pd_flush,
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
  // Frontend registered read pointers & outputs (pure reads of pd_head / ifu_head 1-entry caches)
  input  logic                         ifu_pop,
  input  logic [FTQ_IDX_WIDTH-1:0]     ifu_ptr,
  output logic [XLEN_BITS-1:0]         ifu_addr,
  output logic [5:0]                   ifu_next_set_idx,
  output logic [XLEN_BITS-1:0]         pd_base_pc,
  output logic [BACKEND_FETCH_WIDTH-1:0] pd_out_pred_dir,
  output logic [XLEN_BITS-1:0]         pd_out_next_pc,
  // Oldest uncommitted FTQ index (comm_ptr: flush target for pd_head cache)
  input  logic [FTQ_IDX_WIDTH-1:0]     ftq_head,
  // EXU/PRF random read ports (2 PC-ALU + 2 BRU = 4 ports)
  input  logic [FTQ_IDX_WIDTH-1:0]     prf_idx [FTQ_PRF_PC_PORT_NUM],
  input  logic [FTQ_OFFSET_WIDTH-1:0]  prf_off [FTQ_PRF_PC_PORT_NUM],
  output logic [XLEN_BITS-1:0]         prf_pc [FTQ_PRF_PC_PORT_NUM],
  output logic                         prf_pred_taken [FTQ_PRF_PC_PORT_NUM],
  output logic                         prf_is_rvc [FTQ_PRF_PC_PORT_NUM],
  output logic [XLEN_BITS-1:0]         prf_next_pc [FTQ_PRF_PC_PORT_NUM],
  // ROB head single read port
  input  logic [FTQ_IDX_WIDTH-1:0]     rob_idx,
  input  logic [FTQ_OFFSET_WIDTH-1:0]  rob_off,
  output logic [XLEN_BITS-1:0]         rob_pc,
  output logic                         rob_is_rvc,
  // Single train_ptr read port (EXP-109: replaces 8-wide commit read ports!)
  input  logic [FTQ_IDX_WIDTH-1:0]     train_idx,
  output logic [XLEN_BITS-1:0]         train_pc0,
  output logic                         train_carry,
  output logic [BACKEND_FETCH_WIDTH-1:0] train_pred_taken,
  output logic [BACKEND_FETCH_WIDTH-1:0] train_is_rvc,
  output logic [XLEN_BITS-1:0]         train_next_pc,
`ifndef SYNTHESIS
  // Simulation-only difftest PC observation (0 synthesis hardware)
  input  logic [FTQ_IDX_WIDTH-1:0]     cm_idx [COMMIT_WIDTH],
  input  logic [FTQ_OFFSET_WIDTH-1:0]  cm_off [COMMIT_WIDTH],
  output logic [XLEN_BITS-1:0]         cm_pc [COMMIT_WIDTH],
`endif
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

  // Wave 5 F4: compact 38b Sv39 PCs (pc[38:1]) + 1b noncanon + 26b side regs ({pc[63:39], pc[0]}).
  // Canonical Sv39: pc[63:39]=={25{pc[38]}} && !pc[0]. Drops 50b/entry (161b->111b; -3,200 FFs @ F64 / -6,400 @ F128
  // minus 52b side regs) while preserving exact 64b page_fault_inst sepc/stval round-trip.
  localparam int VA_W = 38;
  localparam int HI_W = XLEN_BITS - VA_W - 1; // 25
  localparam int NC_W = HI_W + 1;             // 26: {pc[63:39], pc[0]}

  typedef struct packed {
    logic [VA_W-1:0]                pc0_va;
    logic                           pc0_nc;
    logic                           carry;
    logic [BACKEND_FETCH_WIDTH-1:0] pred_taken;
    logic [BACKEND_FETCH_WIDTH-1:0] is_rvc;
    logic [VA_W-1:0]                next_va;
    logic                           next_nc;
  } ftq_pc_ent_t;

  ftq_pc_ent_t mem_q [FTQ_SIZE];

  // Separate non-canonical side regs for pc0 and next_pc (each tracks oldest active non-canonical entry in flight)
  logic                     nc_pc0_v_q,  nc_next_v_q;
  logic [FTQ_IDX_WIDTH-1:0] nc_pc0_idx_q, nc_next_idx_q;
  logic [NC_W-1:0]          nc_pc0_hi_q, nc_next_hi_q;

  // 1-entry registered pd_head & ifu_head caches (track mem_q[pd_idx] & mem_q[ifu_ptr].pc0 0-cycle exact;
  // removes 64:1 muxes before front_top predecode and icache fetch_address [Wave 4 W4-10]).
  logic [XLEN_BITS-1:0]           pd_head_pc0_q,      pd_head_pc0_d;
  logic [BACKEND_FETCH_WIDTH-1:0] pd_head_pred_dir_q, pd_head_pred_dir_d;
  logic [XLEN_BITS-1:0]           pd_head_next_pc_q,  pd_head_next_pc_d;
  logic [XLEN_BITS-1:0]           ifu_head_pc_q,      ifu_head_pc_d;

  function automatic logic is_noncanon_pc(input logic [XLEN_BITS-1:0] pc);
    return (pc[XLEN_BITS-1:VA_W+1] != {HI_W{pc[VA_W]}}) || pc[0];
  endfunction

  function automatic logic [XLEN_BITS-1:0] unpack_pc(
    input logic [VA_W-1:0] va,
    input logic            nc,
    input logic [NC_W-1:0] nc_hi
  );
    return nc ? {nc_hi[NC_W-1:1], va, nc_hi[0]}
              : {{HI_W{va[VA_W-1]}}, va, 1'b0};
  endfunction

  /* verilator lint_off UNUSEDSIGNAL */
  function automatic logic [XLEN_BITS-1:0] ent_pc(
    input ftq_pc_ent_t                 e,
    input logic [FTQ_OFFSET_WIDTH-1:0] off,
    input logic [NC_W-1:0]             pc0_nc_hi
  );
    logic [4:0] step;
    step = (off == '0) ? 5'd0 : ({1'b0, off} + {4'b0, e.carry});
    return unpack_pc(e.pc0_va, e.pc0_nc, pc0_nc_hi) + (XLEN_BITS'(step) << SLOT_SHIFT);
  endfunction
  /* verilator lint_on UNUSEDSIGNAL */

  // ---- 0. Frontend registered read views (ifu_ptr from ifu_head cache; pd_ptr from pd_head cache) ----
  logic [FTQ_IDX_WIDTH-1:0] ifu_p1;
  /* verilator lint_off UNUSEDSIGNAL */
  ftq_pc_ent_t              ie1;
  /* verilator lint_on UNUSEDSIGNAL */
  always_comb begin
    ifu_p1           = ifu_ptr + FTQ_IDX_WIDTH'(1);
    ie1              = mem_q[ifu_p1];
    ifu_addr         = ifu_head_pc_q;
    ifu_next_set_idx = ie1.pc0_va[10:5]; // == pc0[11:6]
    pd_base_pc       = pd_head_pc0_q;
    pd_out_pred_dir  = pd_head_pred_dir_q;
    pd_out_next_pc   = pd_head_next_pc_q;
  end

  // Mutually-exclusive S2 fill / S3 in-place SC patch write address
  logic                     s2_wr_any;
  logic [FTQ_IDX_WIDTH-1:0] s2_wr_idx;
  assign s2_wr_any = s2_wr_en || sc_patch_en;
  assign s2_wr_idx = sc_patch_en ? (s2_idx - FTQ_IDX_WIDTH'(1)) : s2_idx;

  // Next-cycle pd_head cache update: compute stay / adv / rec / fl / zero in parallel so pd_fire is a late 2:1 mux.
  always_comb begin
    /* verilator lint_off UNUSEDSIGNAL */
    ftq_pc_ent_t pe_p1, pe_rec, pe_fl, pe_zero;
    /* verilator lint_on UNUSEDSIGNAL */
    logic [FTQ_IDX_WIDTH-1:0]       pd_p1, rec_p1;
    logic [XLEN_BITS-1:0]           stay_pc0, adv_pc0, rec_pc0, fl_pc0, zero_pc0;
    logic [BACKEND_FETCH_WIDTH-1:0] stay_pred, adv_pred, rec_pred, fl_pred, zero_pred;
    logic [XLEN_BITS-1:0]           stay_next, adv_next, rec_next, fl_next, zero_next;

    pd_p1   = pd_idx + FTQ_IDX_WIDTH'(1);
    rec_p1  = recover_idx + FTQ_IDX_WIDTH'(1);
    pe_p1   = mem_q[pd_p1];
    pe_rec  = mem_q[rec_p1];
    pe_fl   = mem_q[ftq_head];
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
    adv_pc0  = unpack_pc(pe_p1.pc0_va, pe_p1.pc0_nc, nc_pc0_hi_q);
    adv_pred = pe_p1.pred_taken;
    adv_next = unpack_pc(pe_p1.next_va, pe_p1.next_nc, nc_next_hi_q);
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
    rec_pc0  = unpack_pc(pe_rec.pc0_va, pe_rec.pc0_nc, nc_pc0_hi_q);
    rec_pred = pe_rec.pred_taken;
    rec_next = unpack_pc(pe_rec.next_va, pe_rec.next_nc, nc_next_hi_q);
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

    // Candidate 4: flush to ftq_head (comm_ptr; flush gates all writes)
    fl_pc0  = unpack_pc(pe_fl.pc0_va, pe_fl.pc0_nc, nc_pc0_hi_q);
    fl_pred = pe_fl.pred_taken;
    fl_next = unpack_pc(pe_fl.next_va, pe_fl.next_nc, nc_next_hi_q);

    // Candidate 5: reset to entry 0 (!rst_n)
    zero_pc0  = unpack_pc(pe_zero.pc0_va, pe_zero.pc0_nc, nc_pc0_hi_q);
    zero_pred = pe_zero.pred_taken;
    zero_next = unpack_pc(pe_zero.next_va, pe_zero.next_nc, nc_next_hi_q);

    if (!rst_n) begin
      pd_head_pc0_d      = zero_pc0;
      pd_head_pred_dir_d = zero_pred;
      pd_head_next_pc_d  = zero_next;
    end else if (flush) begin
      pd_head_pc0_d      = fl_pc0;
      pd_head_pred_dir_d = fl_pred;
      pd_head_next_pc_d  = fl_next;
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

    // Next-cycle ifu_head_pc_q cache update (tracks mem_q[ifu_ptr].pc0 0-cycle exact; reuses ie1/pe_*)
    begin
      logic [XLEN_BITS-1:0] ifu_stay_pc, ifu_adv_pc, ifu_pdfl_pc, ifu_rec_pc;
      ifu_stay_pc = ifu_head_pc_q;
      ifu_adv_pc  = unpack_pc(ie1.pc0_va, ie1.pc0_nc, nc_pc0_hi_q);
      ifu_pdfl_pc = unpack_pc(pe_p1.pc0_va, pe_p1.pc0_nc, nc_pc0_hi_q);
      ifu_rec_pc  = unpack_pc(pe_rec.pc0_va, pe_rec.pc0_nc, nc_pc0_hi_q);
      if (!mispred_en) begin
        if (s0_wr_en && (s0_idx == ifu_ptr)) ifu_stay_pc = s0_addr;
        if (pd_fire  && (pd_idx == ifu_ptr)) ifu_stay_pc = pd_pc0;
        if (s0_wr_en && (s0_idx == ifu_p1))  ifu_adv_pc  = s0_addr;
        if (pd_fire  && (pd_idx == ifu_p1))  ifu_adv_pc  = pd_pc0;
        if (s0_wr_en && (s0_idx == pd_p1))   ifu_pdfl_pc = s0_addr;
        if (s0_wr_en && (s0_idx == rec_p1))  ifu_rec_pc  = s0_addr;
        if (pd_fire  && (pd_idx == rec_p1))  ifu_rec_pc  = pd_pc0;
      end
      if (!rst_n)                   ifu_head_pc_d = zero_pc0;
      else if (flush)               ifu_head_pc_d = fl_pc0;
      else if (recover)             ifu_head_pc_d = ifu_rec_pc;
      else if (pd_fire && pd_flush) ifu_head_pc_d = ifu_pdfl_pc;
      else if (ifu_pop)             ifu_head_pc_d = ifu_adv_pc;
      else                          ifu_head_pc_d = ifu_stay_pc;
    end
  end

  // ---- 1. EXU/PRF 4 random read ports ----
  always_comb begin
    for (int p = 0; p < FTQ_PRF_PC_PORT_NUM; p++) begin
      ftq_pc_ent_t e;
      e                 = mem_q[prf_idx[p]];
      prf_pc[p]         = ent_pc(e, prf_off[p], nc_pc0_hi_q);
      prf_pred_taken[p] = e.pred_taken[prf_off[p]];
      prf_is_rvc[p]     = e.is_rvc[prf_off[p]];
      prf_next_pc[p]    = unpack_pc(e.next_va, e.next_nc, nc_next_hi_q);
    end
  end

  // ---- 2. ROB head (1 port) + In-place train_ptr (1 port) ----
  always_comb begin
    /* verilator lint_off UNUSEDSIGNAL */
    ftq_pc_ent_t re, te;
    /* verilator lint_on UNUSEDSIGNAL */
    re               = mem_q[rob_idx];
    rob_pc           = ent_pc(re, rob_off, nc_pc0_hi_q);
    rob_is_rvc       = re.is_rvc[rob_off];

    te               = mem_q[train_idx];
    train_pc0        = unpack_pc(te.pc0_va, te.pc0_nc, nc_pc0_hi_q);
    train_carry      = te.carry;
    train_pred_taken = te.pred_taken;
    train_is_rvc     = te.is_rvc;
    train_next_pc    = unpack_pc(te.next_va, te.next_nc, nc_next_hi_q);
`ifndef SYNTHESIS
    for (int k = 0; k < COMMIT_WIDTH; k++) begin
      cm_pc[k] = ent_pc(mem_q[cm_idx[k]], cm_off[k], nc_pc0_hi_q);
    end
`endif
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
      // dis_is_rvc is unused since EXP-092 single-uop JAL/JALR; tie 0 to eliminate 8x 16:1 muxes.
      dis_is_rvc[p] = 1'b0;
      base32        = {de.pc0_va[30:0], de.pc0_nc ? nc_pc0_hi_q[0] : 1'b0};
      step          = (dis_off[p] == '0) ? 5'd0 : ({1'b0, dis_off[p]} + {4'b0, de.carry});
      dis_pc[p]     = base32 + (32'(step) << SLOT_SHIFT);
    end
  end

  // ---- 4. Mutually-exclusive per-entry writes (S0 / S2 or S3 patch / PD / Mispred) ----
  logic s0_nc, pd_pc0_nc, pd_next_nc, s2_next_nc, mispred_nc;
  assign s0_nc      = is_noncanon_pc(s0_addr);
  assign pd_pc0_nc  = is_noncanon_pc(pd_pc0);
  assign pd_next_nc = is_noncanon_pc(pd_next_pc);
  assign s2_next_nc = is_noncanon_pc(s2_next_pc);
  assign mispred_nc = is_noncanon_pc(mispred_target);

  always_ff @(posedge clk) begin
    if (!rst_n || flush) begin
      nc_pc0_v_q    <= 1'b0;
      nc_next_v_q   <= 1'b0;
      if (!rst_n) begin
        nc_pc0_idx_q  <= '0;
        nc_next_idx_q <= '0;
        nc_pc0_hi_q   <= '0;
        nc_next_hi_q  <= '0;
      end
    end else begin
      if (recover) begin
        if (nc_pc0_v_q  && ((nc_pc0_idx_q  - ftq_head) > (recover_idx - ftq_head))) nc_pc0_v_q  <= 1'b0;
        if (nc_next_v_q && ((nc_next_idx_q - ftq_head) > (recover_idx - ftq_head))) nc_next_v_q <= 1'b0;
      end
      if (mispred_en) begin
        if (mispred_nc) begin
          if (!nc_next_v_q || (mispred_idx == nc_next_idx_q)) begin
            nc_next_v_q   <= 1'b1;
            nc_next_idx_q <= mispred_idx;
            nc_next_hi_q  <= {mispred_target[XLEN_BITS-1:VA_W+1], mispred_target[0]};
          end
        end else if (nc_next_v_q && (mispred_idx == nc_next_idx_q)) begin
          nc_next_v_q <= 1'b0;
        end
      end else begin
        if (s0_wr_en) begin
          if (s0_nc) begin
            if (!nc_pc0_v_q || (s0_idx == nc_pc0_idx_q)) begin
              nc_pc0_v_q   <= 1'b1;
              nc_pc0_idx_q <= s0_idx;
              nc_pc0_hi_q  <= {s0_addr[XLEN_BITS-1:VA_W+1], s0_addr[0]};
            end
          end else if (nc_pc0_v_q && (s0_idx == nc_pc0_idx_q)) begin
            nc_pc0_v_q <= 1'b0;
          end
          if (nc_next_v_q && (s0_idx == nc_next_idx_q)) nc_next_v_q <= 1'b0;
        end
        if (s2_wr_any) begin
          if (s2_next_nc) begin
            if (!nc_next_v_q || (s2_wr_idx == nc_next_idx_q)) begin
              nc_next_v_q   <= 1'b1;
              nc_next_idx_q <= s2_wr_idx;
              nc_next_hi_q  <= {s2_next_pc[XLEN_BITS-1:VA_W+1], s2_next_pc[0]};
            end
          end else if (nc_next_v_q && (s2_wr_idx == nc_next_idx_q)) begin
            nc_next_v_q <= 1'b0;
          end
        end
        if (pd_fire) begin
          if (pd_pc0_nc) begin
            if (!nc_pc0_v_q || (pd_idx == nc_pc0_idx_q)) begin
              nc_pc0_v_q   <= 1'b1;
              nc_pc0_idx_q <= pd_idx;
              nc_pc0_hi_q  <= {pd_pc0[XLEN_BITS-1:VA_W+1], pd_pc0[0]};
            end
          end else if (nc_pc0_v_q && (pd_idx == nc_pc0_idx_q)) begin
            nc_pc0_v_q <= 1'b0;
          end
          if (pd_next_nc) begin
            if (!nc_next_v_q || (pd_idx == nc_next_idx_q)) begin
              nc_next_v_q   <= 1'b1;
              nc_next_idx_q <= pd_idx;
              nc_next_hi_q  <= {pd_next_pc[XLEN_BITS-1:VA_W+1], pd_next_pc[0]};
            end
          end else if (nc_next_v_q && (pd_idx == nc_next_idx_q)) begin
            nc_next_v_q <= 1'b0;
          end
        end
      end
    end

    if (mispred_en) begin
      mem_q[mispred_idx].next_va <= mispred_target[VA_W:1];
      mem_q[mispred_idx].next_nc <= mispred_nc;
    end else begin
      if (s0_wr_en) begin
        mem_q[s0_idx] <= '{
          pc0_va:     s0_addr[VA_W:1],
          pc0_nc:     s0_nc,
          carry:      1'b0,
          pred_taken: '0,
          is_rvc:     '0,
          next_va:    '0,
          next_nc:    1'b0
        };
      end
      if (s2_wr_any) begin
        mem_q[s2_wr_idx].pred_taken <= s2_pred_dir;
        mem_q[s2_wr_idx].next_va    <= s2_next_pc[VA_W:1];
        mem_q[s2_wr_idx].next_nc    <= s2_next_nc;
      end
      if (pd_fire) begin
        mem_q[pd_idx].pc0_va     <= pd_pc0[VA_W:1];
        mem_q[pd_idx].pc0_nc     <= pd_pc0_nc;
        mem_q[pd_idx].carry      <= pd_carry;
        mem_q[pd_idx].pred_taken <= pd_pred_dir;
        mem_q[pd_idx].is_rvc     <= pd_is_rvc;
        mem_q[pd_idx].next_va    <= pd_next_pc[VA_W:1];
        mem_q[pd_idx].next_nc    <= pd_next_nc;
      end
    end
    pd_head_pc0_q      <= pd_head_pc0_d;
    pd_head_pred_dir_q <= pd_head_pred_dir_d;
    pd_head_next_pc_q  <= pd_head_next_pc_d;
    ifu_head_pc_q      <= ifu_head_pc_d;
  end

  logic unused_dis_off;
  assign unused_dis_off = ^dis_off[0][0] & 1'b0;

`ifndef SYNTHESIS
  logic [XLEN_BITS-1:0] dbg_pc0_q  [FTQ_SIZE];
  logic [XLEN_BITS-1:0] dbg_next_q [FTQ_SIZE];
  always_ff @(posedge clk) begin
    if (mispred_en) begin
      dbg_next_q[mispred_idx] <= mispred_target;
    end else begin
      if (s0_wr_en) begin
        dbg_pc0_q[s0_idx]  <= s0_addr;
        dbg_next_q[s0_idx] <= '0;
      end
      if (s2_wr_any) dbg_next_q[s2_wr_idx] <= s2_next_pc;
      if (pd_fire) begin
        dbg_pc0_q[pd_idx]  <= pd_pc0;
        dbg_next_q[pd_idx] <= pd_next_pc;
      end
    end
  end
  assert property (@(posedge clk) !(s2_wr_en && sc_patch_en));
  assert property (@(posedge clk) !(s0_wr_en && s2_wr_any && (s0_idx == s2_wr_idx)));
  assert property (@(posedge clk) !(s0_wr_en && pd_fire   && (s0_idx == pd_idx)));
  assert property (@(posedge clk) !(s2_wr_any && pd_fire  && (s2_wr_idx == pd_idx)));
  assert property (@(posedge clk) disable iff (!rst_n)
    (pd_head_pc0_q === unpack_pc(mem_q[pd_idx].pc0_va, mem_q[pd_idx].pc0_nc, nc_pc0_hi_q)) &&
    (pd_head_pred_dir_q === mem_q[pd_idx].pred_taken) &&
    (pd_head_next_pc_q === unpack_pc(mem_q[pd_idx].next_va, mem_q[pd_idx].next_nc, nc_next_hi_q)) &&
    (ifu_head_pc_q === unpack_pc(mem_q[ifu_ptr].pc0_va, mem_q[ifu_ptr].pc0_nc, nc_pc0_hi_q)));
  // Verify exact 64b non-canonical round-trip for rob_pc (page_fault_inst sepc/stval) and oldest next_pc
  assert property (@(posedge clk) disable iff (!rst_n)
    (rob_idx == ftq_head) && mem_q[rob_idx].pc0_nc
    |-> (unpack_pc(mem_q[rob_idx].pc0_va, mem_q[rob_idx].pc0_nc, nc_pc0_hi_q) === dbg_pc0_q[rob_idx]));
  assert property (@(posedge clk) disable iff (!rst_n)
    nc_next_v_q && (nc_next_idx_q == pd_idx) && mem_q[pd_idx].next_nc
    |-> (unpack_pc(mem_q[pd_idx].next_va, mem_q[pd_idx].next_nc, nc_next_hi_q) === dbg_next_q[pd_idx]));
  assert property (@(posedge clk) disable iff (!rst_n)
    mem_q[pd_idx].pc0_nc |->
      (unpack_pc(mem_q[pd_idx].pc0_va, mem_q[pd_idx].pc0_nc, nc_pc0_hi_q) === dbg_pc0_q[pd_idx]));
  assert property (@(posedge clk) disable iff (!rst_n)
    mem_q[pd_idx].next_nc |->
      (unpack_pc(mem_q[pd_idx].next_va, mem_q[pd_idx].next_nc, nc_next_hi_q) === dbg_next_q[pd_idx]));
`endif

endmodule
`default_nettype wire
