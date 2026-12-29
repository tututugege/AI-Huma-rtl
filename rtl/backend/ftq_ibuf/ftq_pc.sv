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
  // 1. S0 allocate write port (Wave 7.5 W7.5-C: pure-FF bpu_ptr_oh + ifu_cnt_sat clamping at t=0 + 1-gate s0_raw_sel)
  input  logic                         s0_wr_en,
  input  logic [FTQ_IDX_WIDTH-1:0]     s0_idx,
  input  logic [FTQ_IDX_WIDTH-1:0]     bpu_ptr,
  input  logic [FTQ_SIZE-1:0]          bpu_ptr_oh,
  input  logic [1:0]                   ifu_cnt_sat,
  input  logic                         s0_allow,
  input  logic [3:0]                   s0_raw_sel,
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
  output logic [8:0]                   ifu_next_pc_lo,
  output logic [XLEN_BITS-1:0]         pd_base_pc,
  output logic [BACKEND_FETCH_WIDTH-1:0] pd_out_pred_dir,
  output logic [XLEN_BITS-1:0]         pd_out_next_pc,
  // Oldest uncommitted FTQ index (comm_ptr: flush target for pd_head cache; comm_ptr_nxt for rob_head cache)
  input  logic [FTQ_IDX_WIDTH-1:0]     ftq_head,
  input  logic [FTQ_IDX_WIDTH-1:0]     comm_ptr_nxt,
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

  // Separate 2-entry non-canonical side regs for pc0 and next_pc (supports back-to-back non-canonical blocks,
  // e.g. 0x3ffffffffffffffe -> 0x4000000000000000 crossing 39b boundary; slot 0 retains nc_pc0_hi_q name).
  logic                     nc_pc0_v_q,  nc_next_v_q;
  logic [FTQ_IDX_WIDTH-1:0] nc_pc0_idx_q, nc_next_idx_q;
  logic [NC_W-1:0]          nc_pc0_hi_q, nc_next_hi_q;
  logic                     nc_pc0_v1_q,  nc_next_v1_q;
  logic [FTQ_IDX_WIDTH-1:0] nc_pc0_idx1_q, nc_next_idx1_q;
  logic [NC_W-1:0]          nc_pc0_hi1_q, nc_next_hi1_q;

  function automatic logic [NC_W-1:0] pick_nc_hi(
    input logic [FTQ_IDX_WIDTH-1:0] idx,
    input logic                     v0,
    input logic [FTQ_IDX_WIDTH-1:0] idx0,
    input logic [NC_W-1:0]          hi0,
    input logic                     v1,
    input logic [NC_W-1:0]          hi1
  );
    return (v0 && (idx == idx0)) ? hi0 : (v1 ? hi1 : hi0);
  endfunction

  // 1-entry registered pd_head, ifu_head & rob_head caches (track mem_q[pd_idx/ifu_ptr/ftq_head] 0-cycle exact;
  // removes 64:1 muxes before front_top predecode, icache fetch_address, and ROB head PC [W4-10 + W1-C S6.1]).
  logic [XLEN_BITS-1:0]           pd_head_pc0_q,      pd_head_pc0_d;
  logic [BACKEND_FETCH_WIDTH-1:0] pd_head_pred_dir_q, pd_head_pred_dir_d;
  logic [XLEN_BITS-1:0]           pd_head_next_pc_q,  pd_head_next_pc_d;
  logic [XLEN_BITS-1:0]           ifu_head_pc_q,      ifu_head_pc_d;
  logic [XLEN_BITS-1:0]           rob_head_pc0_q,     rob_head_pc0_d;
  logic                           rob_head_carry_q,   rob_head_carry_d;
  logic [BACKEND_FETCH_WIDTH-1:0] rob_head_is_rvc_q,  rob_head_is_rvc_d;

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
    ifu_next_pc_lo   = ie1.pc0_va[12:4]; // == pc0[13:5]
    pd_base_pc       = pd_head_pc0_q;
    pd_out_pred_dir  = pd_head_pred_dir_q;
    pd_out_next_pc   = pd_head_next_pc_q;
  end

  // Mutually-exclusive S2 fill / S3 in-place SC patch write address
  logic                     s2_wr_any;
  logic [FTQ_IDX_WIDTH-1:0] s2_wr_idx;
  assign s2_wr_any = s2_wr_en || sc_patch_en;
  assign s2_wr_idx = sc_patch_en ? (s2_idx - FTQ_IDX_WIDTH'(1)) : s2_idx;

  // Wave 7.5 W7.5-C: zero-gate wire rotations of pure-FF bpu_ptr_oh + pure-FF clamped masks s0_d_oh[0..3] at t=0.
  // For reg2reg s0_hit_idx(target), compare pure-FF bpu_m[k]==target in parallel with ifu_cnt_sat via s0_eff_en[3:0].
  logic [FTQ_SIZE-1:0]      oh_bpu_m [4], s0_d_oh [4];
  logic [FTQ_IDX_WIDTH-1:0] bpu_m    [4];
  logic [3:0]               s0_eff_en;
  assign oh_bpu_m[0] = bpu_ptr_oh;
  assign oh_bpu_m[1] = {bpu_ptr_oh[0],   bpu_ptr_oh[FTQ_SIZE-1:1]};
  assign oh_bpu_m[2] = {bpu_ptr_oh[1:0], bpu_ptr_oh[FTQ_SIZE-1:2]};
  assign oh_bpu_m[3] = {bpu_ptr_oh[2:0], bpu_ptr_oh[FTQ_SIZE-1:3]};
  always_comb begin
    bpu_m[0] = bpu_ptr;
    bpu_m[1] = bpu_ptr - FTQ_IDX_WIDTH'(1);
    bpu_m[2] = bpu_ptr - FTQ_IDX_WIDTH'(2);
    bpu_m[3] = bpu_ptr - FTQ_IDX_WIDTH'(3);

    s0_d_oh[0]  = s0_allow ? oh_bpu_m[0] : '0;
    s0_d_oh[1]  = s0_allow ? ((ifu_cnt_sat == 2'd0) ? oh_bpu_m[0] : oh_bpu_m[1]) : '0;
    s0_d_oh[2]  = s0_allow ? ((ifu_cnt_sat == 2'd0) ? oh_bpu_m[0]
                            : ((ifu_cnt_sat == 2'd1) ? oh_bpu_m[1] : oh_bpu_m[2])) : '0;
    s0_d_oh[3]  = s0_allow ? ((ifu_cnt_sat == 2'd0) ? oh_bpu_m[0]
                            : ((ifu_cnt_sat == 2'd1) ? oh_bpu_m[1]
                            : ((ifu_cnt_sat == 2'd2) ? oh_bpu_m[2] : oh_bpu_m[3]))) : '0;

    s0_eff_en[0] = s0_allow && (s0_raw_sel[0] || ((ifu_cnt_sat == 2'd0) && (|s0_raw_sel[3:1])));
    s0_eff_en[1] = s0_allow && (((ifu_cnt_sat == 2'd1) && (|s0_raw_sel[3:1]))
                             || ((ifu_cnt_sat >= 2'd2) && s0_raw_sel[1]));
    s0_eff_en[2] = s0_allow && (((ifu_cnt_sat == 2'd2) && (|s0_raw_sel[3:2]))
                             || ((ifu_cnt_sat == 2'd3) && s0_raw_sel[2]));
    s0_eff_en[3] = s0_allow && (ifu_cnt_sat == 2'd3) && s0_raw_sel[3];
  end

  function automatic logic s0_hit_idx(input logic [FTQ_IDX_WIDTH-1:0] target);
    logic [3:0] eq;
    for (int k = 0; k < 4; k++) eq[k] = (bpu_m[k] == target);
    return |(s0_eff_en & eq);
  endfunction

  // Shared head-cache read entries & S0-hit flags (split pd_head and ifu_head into separate always_comb blocks)
  logic [FTQ_IDX_WIDTH-1:0] pd_p1, rec_p1;
  /* verilator lint_off UNUSEDSIGNAL */
  ftq_pc_ent_t              pe_p1, pe_rec, pe_fl, pe_zero;
  /* verilator lint_on UNUSEDSIGNAL */
  logic                     s0_pd, s0_pdp1, s0_recp1, s0_ifu, s0_ifup1;

  assign pd_p1    = pd_idx + FTQ_IDX_WIDTH'(1);
  assign rec_p1   = recover_idx + FTQ_IDX_WIDTH'(1);
  assign pe_p1    = mem_q[pd_p1];
  assign pe_rec   = mem_q[rec_p1];
  assign pe_fl    = mem_q[ftq_head];
  assign pe_zero  = mem_q[0];
  assign s0_pd    = s0_hit_idx(pd_idx);
  assign s0_pdp1  = s0_hit_idx(pd_p1);
  assign s0_recp1 = s0_hit_idx(rec_p1);
  assign s0_ifu   = s0_hit_idx(ifu_ptr);
  assign s0_ifup1 = s0_hit_idx(ifu_p1);

  // Track 5B: hoist unpack_pc out of pd_head / ifu_head mem_q candidate muxes (select compact 38b+1b VA first,
  // unpack once before D-pin; keeps pd_head_pc0_q/pd_head_next_pc_q/ifu_head_pc_q pure-FF outputs for 0 WNS impact).
  // Next-cycle pd_head cache update (late s2_next_pc/s2_pred_dir hoisted to final 2:1 mux)
  always_comb begin
    logic [FTQ_IDX_WIDTH-1:0]       pd_tgt_idx, pd_mem_idx;
    logic [VA_W-1:0]                pd_mem_pc0_va, pd_mem_next_va;
    logic                           pd_mem_pc0_nc, pd_mem_next_nc;
    logic [XLEN_BITS-1:0]           pd_mem_pc0, pd_mem_next, pd_next_no_s2;
    logic [BACKEND_FETCH_WIDTH-1:0] pd_mem_pred, pd_pred_base, pd_pred_no_s2;
    logic                           pd_stay, pd_sel_s0, pd_sel_pd, pd_sel_misp, pd_sel_s2;

    pd_mem_idx     = !rst_n ? '0              : (flush ? ftq_head        : (recover ? rec_p1          : pd_p1));
    pd_mem_pc0_va  = !rst_n ? pe_zero.pc0_va  : (flush ? pe_fl.pc0_va  : (recover ? pe_rec.pc0_va  : pe_p1.pc0_va));
    pd_mem_pc0_nc  = !rst_n ? pe_zero.pc0_nc  : (flush ? pe_fl.pc0_nc  : (recover ? pe_rec.pc0_nc  : pe_p1.pc0_nc));
    pd_mem_next_va = !rst_n ? pe_zero.next_va : (flush ? pe_fl.next_va : (recover ? pe_rec.next_va : pe_p1.next_va));
    pd_mem_next_nc = !rst_n ? pe_zero.next_nc : (flush ? pe_fl.next_nc : (recover ? pe_rec.next_nc : pe_p1.next_nc));
    pd_mem_pred    = !rst_n ? pe_zero.pred_taken
                            : (flush ? pe_fl.pred_taken : (recover ? pe_rec.pred_taken : pe_p1.pred_taken));

    pd_mem_pc0     = unpack_pc(pd_mem_pc0_va,  pd_mem_pc0_nc,
                               pick_nc_hi(pd_mem_idx, nc_pc0_v_q,  nc_pc0_idx_q,  nc_pc0_hi_q,
                                          nc_pc0_v1_q,  nc_pc0_hi1_q));
    pd_mem_next    = unpack_pc(pd_mem_next_va, pd_mem_next_nc,
                               pick_nc_hi(pd_mem_idx, nc_next_v_q, nc_next_idx_q, nc_next_hi_q,
                                          nc_next_v1_q, nc_next_hi1_q));

    pd_tgt_idx     = recover ? rec_p1 : (pd_fire ? pd_p1 : pd_idx);
    pd_stay        = rst_n && !flush && !recover && !pd_fire;
    pd_sel_s0      = rst_n && !flush && !mispred_en && (recover ? s0_recp1 : (pd_fire ? s0_pdp1 : s0_pd));
    pd_sel_pd      = rst_n && !flush && !mispred_en && recover && pd_fire && (pd_idx == rec_p1);
    pd_sel_misp    = rst_n && !flush &&  mispred_en && (mispred_idx == pd_tgt_idx);

    pd_head_pc0_d  = pd_sel_pd ? pd_pc0
                               : (pd_sel_s0 ? s0_addr : (pd_stay ? pd_head_pc0_q : pd_mem_pc0));
    pd_pred_base   = pd_stay ? pd_head_pred_dir_q : pd_mem_pred;
    pd_pred_no_s2  = pd_sel_pd ? pd_pred_dir : (pd_sel_s0 ? '0 : pd_pred_base);
    pd_next_no_s2  = pd_sel_misp ? mispred_target
                                 : (pd_sel_pd ? pd_next_pc
                                              : (pd_sel_s0 ? '0 : (pd_stay ? pd_head_next_pc_q : pd_mem_next)));

    pd_sel_s2          = rst_n && !flush && !mispred_en && s2_wr_any && (s2_wr_idx == pd_tgt_idx) && !pd_sel_pd;
    pd_head_pred_dir_d = pd_sel_s2 ? s2_pred_dir : pd_pred_no_s2;
    pd_head_next_pc_d  = pd_sel_s2 ? s2_next_pc  : pd_next_no_s2;
  end

  // Next-cycle ifu_head_pc_q cache update (late pd_flush strictly on final 2:1 mux, zero AND ahead of pd_flush!)
  always_comb begin
    logic [FTQ_IDX_WIDTH-1:0] ifu_mem_idx;
    logic [VA_W-1:0]      ifu_mem_va;
    logic                 ifu_mem_nc;
    logic [XLEN_BITS-1:0] ifu_mem_pc, ifu_pdfl_pc, ifu_no_pdfl, ifu_with_pdfl;
    logic                 ifu_stay, ifu_sel_s0, ifu_sel_pd, ifu_pdfl_en;

    ifu_mem_idx   = !rst_n ? '0             : (flush ? ftq_head       : (recover ? rec_p1         : ifu_p1));
    ifu_mem_va    = !rst_n ? pe_zero.pc0_va : (flush ? pe_fl.pc0_va : (recover ? pe_rec.pc0_va : ie1.pc0_va));
    ifu_mem_nc    = !rst_n ? pe_zero.pc0_nc : (flush ? pe_fl.pc0_nc : (recover ? pe_rec.pc0_nc : ie1.pc0_nc));
    ifu_mem_pc    = unpack_pc(ifu_mem_va, ifu_mem_nc,
                              pick_nc_hi(ifu_mem_idx, nc_pc0_v_q, nc_pc0_idx_q, nc_pc0_hi_q,
                                         nc_pc0_v1_q, nc_pc0_hi1_q));

    ifu_stay      = rst_n && !flush && !recover && !ifu_pop;
    ifu_sel_s0    = rst_n && !flush && !mispred_en && (recover ? s0_recp1 : (ifu_pop ? s0_ifup1 : s0_ifu));
    ifu_sel_pd    = rst_n && !flush && !mispred_en && pd_fire &&
                    (recover ? (pd_idx == rec_p1) : (ifu_pop ? (pd_idx == ifu_p1) : (pd_idx == ifu_ptr)));

    ifu_no_pdfl   = ifu_sel_pd ? pd_pc0
                               : (ifu_sel_s0 ? s0_addr : (ifu_stay ? ifu_head_pc_q : ifu_mem_pc));

    ifu_pdfl_pc   = (!mispred_en && s0_pdp1) ? s0_addr
                    : unpack_pc(pe_p1.pc0_va, pe_p1.pc0_nc,
                                pick_nc_hi(pd_p1, nc_pc0_v_q, nc_pc0_idx_q, nc_pc0_hi_q,
                                           nc_pc0_v1_q, nc_pc0_hi1_q));
    ifu_pdfl_en   = rst_n && !flush && !recover && pd_fire;
    ifu_with_pdfl = ifu_pdfl_en ? ifu_pdfl_pc : ifu_no_pdfl;
    ifu_head_pc_d = pd_flush ? ifu_with_pdfl : ifu_no_pdfl;
  end

  // Wave 1-C S6.1: 1-entry registered rob_head cache (81 FFs) fed by pure-FF 16-bank 4:1 window [ftq_head+1..+16]
  // At most 8 instructions commit/cycle with no 2 consecutive empty blocks => 0 <= comm_ptr_nxt - ftq_head <= 16.
  localparam int CM_WIN_N = 16;
  localparam int CM_BW    = 4;
  localparam int CM_LW    = FTQ_IDX_WIDTH - CM_BW;

  ftq_pc_ent_t cm_win [CM_WIN_N];
  always_comb begin
    logic [CM_BW-1:0] hb;
    logic [CM_LW-1:0] hl;
    hb = ftq_head[CM_BW-1:0];
    hl = ftq_head[FTQ_IDX_WIDTH-1:CM_BW];
    for (int b = 0; b < CM_WIN_N; b++) begin
      logic [CM_LW-1:0] r;
      r         = (CM_BW'(b) <= hb) ? (hl + CM_LW'(1)) : hl;
      cm_win[b] = mem_q[{r, CM_BW'(b)}];
    end
  end

  always_comb begin
    /* verilator lint_off UNUSEDSIGNAL */
    ftq_pc_ent_t              rob_mem_e;
    /* verilator lint_on UNUSEDSIGNAL */
    logic [FTQ_IDX_WIDTH-1:0] rob_mem_idx;
    logic [XLEN_BITS-1:0]     rob_mem_pc0;
    logic                     rob_stay, rob_sel_pd, rob_sel_s0;

    rob_mem_idx = !rst_n ? '0      : (flush ? ftq_head : comm_ptr_nxt);
    rob_mem_e   = !rst_n ? pe_zero : (flush ? pe_fl    : cm_win[comm_ptr_nxt[CM_BW-1:0]]);
    rob_mem_pc0 = unpack_pc(rob_mem_e.pc0_va, rob_mem_e.pc0_nc,
                            pick_nc_hi(rob_mem_idx, nc_pc0_v_q, nc_pc0_idx_q, nc_pc0_hi_q,
                                       nc_pc0_v1_q, nc_pc0_hi1_q));

    rob_stay   = rst_n && !flush && (comm_ptr_nxt == ftq_head);
    rob_sel_pd = rst_n && !flush && !mispred_en && pd_fire && (pd_idx == comm_ptr_nxt);
    rob_sel_s0 = rst_n && !flush && !mispred_en && s0_hit_idx(comm_ptr_nxt);

    rob_head_pc0_d    = rob_sel_pd ? pd_pc0
                                   : (rob_sel_s0 ? s0_addr : (rob_stay ? rob_head_pc0_q : rob_mem_pc0));
    rob_head_carry_d  = rob_sel_pd ? pd_carry
                                   : (rob_sel_s0 ? 1'b0 : (rob_stay ? rob_head_carry_q : rob_mem_e.carry));
    rob_head_is_rvc_d = rob_sel_pd ? pd_is_rvc
                                   : (rob_sel_s0 ? '0 : (rob_stay ? rob_head_is_rvc_q : rob_mem_e.is_rvc));
  end

  // ---- 1. EXU/PRF 4 random read ports ----
  always_comb begin
    for (int p = 0; p < FTQ_PRF_PC_PORT_NUM; p++) begin
      ftq_pc_ent_t e;
      e                 = mem_q[prf_idx[p]];
      prf_pc[p]         = ent_pc(e, prf_off[p],
                                 pick_nc_hi(prf_idx[p], nc_pc0_v_q, nc_pc0_idx_q, nc_pc0_hi_q,
                                            nc_pc0_v1_q, nc_pc0_hi1_q));
      prf_pred_taken[p] = e.pred_taken[prf_off[p]];
      prf_is_rvc[p]     = e.is_rvc[prf_off[p]];
      prf_next_pc[p]    = unpack_pc(e.next_va, e.next_nc,
                                    pick_nc_hi(prf_idx[p], nc_next_v_q, nc_next_idx_q, nc_next_hi_q,
                                               nc_next_v1_q, nc_next_hi1_q));
    end
  end

  // ---- 2. ROB head (pure-FF rob_head cache, 0 dependence on rob_idx!) + In-place train_ptr (1 port) ----
  // Pre-add rob_head_carry_q onto pure-FF rob_head_pc0_q[5:1] so rob_off traverses a single 6-bit adder.
  logic [XLEN_BITS-7:0] rob_hi6_p1;
  logic [5:0]           rob_base6, rob_sum6;
  logic                 rob_off_nz, rob_hi_sel;
  assign rob_hi6_p1 = rob_head_pc0_q[XLEN_BITS-1:6] + (XLEN_BITS - 6)'(1);
  assign rob_base6  = {1'b0, rob_head_pc0_q[5:1]} + {5'b0, rob_head_carry_q};
  assign rob_sum6   = rob_base6 + {2'b00, rob_off};
  assign rob_off_nz = (rob_off != '0);
  assign rob_hi_sel = rob_off_nz && rob_sum6[5];
  assign rob_pc     = {rob_hi_sel ? rob_hi6_p1 : rob_head_pc0_q[XLEN_BITS-1:6],
                       rob_off_nz ? rob_sum6[4:0] : rob_head_pc0_q[5:1],
                       rob_head_pc0_q[0]};
  assign rob_is_rvc = rob_head_is_rvc_q[rob_off];

  always_comb begin
    /* verilator lint_off UNUSEDSIGNAL */
    ftq_pc_ent_t te;
    /* verilator lint_on UNUSEDSIGNAL */
    te               = mem_q[train_idx];
    train_pc0        = unpack_pc(te.pc0_va, te.pc0_nc,
                                 pick_nc_hi(train_idx, nc_pc0_v_q, nc_pc0_idx_q, nc_pc0_hi_q,
                                            nc_pc0_v1_q, nc_pc0_hi1_q));
    train_carry      = te.carry;
    train_pred_taken = te.pred_taken;
    train_is_rvc     = te.is_rvc;
    train_next_pc    = unpack_pc(te.next_va, te.next_nc,
                                 pick_nc_hi(train_idx, nc_next_v_q, nc_next_idx_q, nc_next_hi_q,
                                            nc_next_v1_q, nc_next_hi1_q));
`ifndef SYNTHESIS
    for (int k = 0; k < COMMIT_WIDTH; k++) begin
      cm_pc[k] = ent_pc(mem_q[cm_idx[k]], cm_off[k],
                        pick_nc_hi(cm_idx[k], nc_pc0_v_q, nc_pc0_idx_q, nc_pc0_hi_q,
                                   nc_pc0_v1_q, nc_pc0_hi1_q));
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
      base32        = {de.pc0_va[30:0], de.pc0_nc
                       ? ((nc_pc0_v_q && (dis_idx[p] == nc_pc0_idx_q))
                          ? nc_pc0_hi_q[0] : (nc_pc0_v1_q ? nc_pc0_hi1_q[0] : nc_pc0_hi_q[0])) : 1'b0};
      step          = (dis_off[p] == '0) ? 5'd0 : ({1'b0, dis_off[p]} + {4'b0, de.carry});
      dis_pc[p]     = base32 + (32'(step) << SLOT_SHIFT);
    end
  end

  // ---- 4. Mutually-exclusive per-entry writes (zero-decode S0 via bpu_ptr_oh + s0_drop_en_oh) ----
  logic s0_nc, pd_pc0_nc, pd_next_nc, s2_next_nc, mispred_nc;
  assign s0_nc      = is_noncanon_pc(s0_addr);
  assign pd_pc0_nc  = is_noncanon_pc(pd_pc0);
  assign pd_next_nc = is_noncanon_pc(pd_next_pc);
  assign s2_next_nc = is_noncanon_pc(s2_next_pc);
  assign mispred_nc = is_noncanon_pc(mispred_target);

  logic s0_hit_nc_pc0, s0_hit_nc_next, s0_hit_nc_pc0_1, s0_hit_nc_next_1;
  assign s0_hit_nc_pc0    = s0_hit_idx(nc_pc0_idx_q);
  assign s0_hit_nc_next   = s0_hit_idx(nc_next_idx_q);
  assign s0_hit_nc_pc0_1  = s0_hit_idx(nc_pc0_idx1_q);
  assign s0_hit_nc_next_1 = s0_hit_idx(nc_next_idx1_q);

  ftq_pc_ent_t mem_d [FTQ_SIZE];
  for (genvar j = 0; j < FTQ_SIZE; j++) begin : g_mem_wr
    logic                           misp_wr, pd_wr, s2_wr;
    logic [3:0]                     s0_m_pc0, s0_m_next;
    logic                           s0_hit_pc0, s0_hit_next;
    logic [BACKEND_FETCH_WIDTH-1:0] pre_pred;
    logic [VA_W-1:0]                pre_next_va;
    logic                           pre_next_nc;

    assign misp_wr = mispred_en && (mispred_idx == FTQ_IDX_WIDTH'(j));
    assign pd_wr   = !mispred_en && pd_fire && (pd_idx == FTQ_IDX_WIDTH'(j));
    assign s2_wr   = !mispred_en && s2_wr_any && (s2_wr_idx == FTQ_IDX_WIDTH'(j)) && !pd_wr;

    for (genvar k = 0; k < 4; k++) begin : g_s0m
      assign s0_m_pc0[k]  = s0_d_oh[k][j] && !mispred_en && !pd_wr;
      assign s0_m_next[k] = s0_d_oh[k][j] && !mispred_en && !pd_wr && !s2_wr;
    end
    assign s0_hit_pc0  = |(s0_raw_sel & s0_m_pc0);
    assign s0_hit_next = |(s0_raw_sel & s0_m_next);

    assign mem_d[j].pc0_va     = s0_hit_pc0 ? s0_addr[VA_W:1]
                                            : (pd_wr ? pd_pc0[VA_W:1] : mem_q[j].pc0_va);
    assign mem_d[j].pc0_nc     = s0_hit_pc0 ? s0_nc
                                            : (pd_wr ? pd_pc0_nc : mem_q[j].pc0_nc);
    assign mem_d[j].carry      = (pd_wr ? pd_carry  : mem_q[j].carry)  & ~s0_hit_pc0;
    assign mem_d[j].is_rvc     = (pd_wr ? pd_is_rvc : mem_q[j].is_rvc) & ~{BACKEND_FETCH_WIDTH{s0_hit_pc0}};

    // s0_hit_next already includes !mispred_en && !pd_wr && !s2_wr: masking outside places s0_hit_next on final gate!
    assign pre_pred            = s2_wr ? s2_pred_dir        : (pd_wr ? pd_pred_dir        : mem_q[j].pred_taken);
    assign pre_next_va         = s2_wr ? s2_next_pc[VA_W:1]
                                       : (misp_wr ? mispred_target[VA_W:1]
                                                  : (pd_wr ? pd_next_pc[VA_W:1] : mem_q[j].next_va));
    assign pre_next_nc         = s2_wr ? s2_next_nc
                                       : (misp_wr ? mispred_nc : (pd_wr ? pd_next_nc : mem_q[j].next_nc));
    assign mem_d[j].pred_taken = pre_pred    & ~{BACKEND_FETCH_WIDTH{s0_hit_next}};
    assign mem_d[j].next_va    = pre_next_va & ~{VA_W{s0_hit_next}};
    assign mem_d[j].next_nc    = pre_next_nc & ~s0_hit_next;
  end

  always_ff @(posedge clk) begin
    if (!rst_n || flush) begin
      nc_pc0_v_q    <= 1'b0;
      nc_next_v_q   <= 1'b0;
      nc_pc0_v1_q   <= 1'b0;
      nc_next_v1_q  <= 1'b0;
      if (!rst_n) begin
        nc_pc0_idx_q   <= '0;
        nc_next_idx_q  <= '0;
        nc_pc0_hi_q    <= '0;
        nc_next_hi_q   <= '0;
        nc_pc0_idx1_q  <= '0;
        nc_next_idx1_q <= '0;
        nc_pc0_hi1_q   <= '0;
        nc_next_hi1_q  <= '0;
      end
    end else begin
      if (recover) begin
        if (nc_pc0_v_q   && ((nc_pc0_idx_q   - ftq_head) > (recover_idx - ftq_head))) nc_pc0_v_q   <= 1'b0;
        if (nc_next_v_q  && ((nc_next_idx_q  - ftq_head) > (recover_idx - ftq_head))) nc_next_v_q  <= 1'b0;
        if (nc_pc0_v1_q  && ((nc_pc0_idx1_q  - ftq_head) > (recover_idx - ftq_head))) nc_pc0_v1_q  <= 1'b0;
        if (nc_next_v1_q && ((nc_next_idx1_q - ftq_head) > (recover_idx - ftq_head))) nc_next_v1_q <= 1'b0;
      end
      if (mispred_en) begin
        if (mispred_nc) begin
          if (!nc_next_v_q || (mispred_idx == nc_next_idx_q)) begin
            nc_next_v_q   <= 1'b1;
            nc_next_idx_q <= mispred_idx;
            nc_next_hi_q  <= {mispred_target[XLEN_BITS-1:VA_W+1], mispred_target[0]};
            if (nc_next_v1_q && (mispred_idx == nc_next_idx1_q)) nc_next_v1_q <= 1'b0;
          end else if (!nc_next_v1_q || (mispred_idx == nc_next_idx1_q)) begin
            nc_next_v1_q   <= 1'b1;
            nc_next_idx1_q <= mispred_idx;
            nc_next_hi1_q  <= {mispred_target[XLEN_BITS-1:VA_W+1], mispred_target[0]};
          end
        end else begin
          if (nc_next_v_q  && (mispred_idx == nc_next_idx_q))  nc_next_v_q  <= 1'b0;
          if (nc_next_v1_q && (mispred_idx == nc_next_idx1_q)) nc_next_v1_q <= 1'b0;
        end
      end else begin
        if (s0_wr_en) begin
          if (s0_nc) begin
            if (!nc_pc0_v_q || s0_hit_nc_pc0) begin
              nc_pc0_v_q   <= 1'b1;
              nc_pc0_idx_q <= s0_idx;
              nc_pc0_hi_q  <= {s0_addr[XLEN_BITS-1:VA_W+1], s0_addr[0]};
              if (nc_pc0_v1_q && s0_hit_nc_pc0_1) nc_pc0_v1_q <= 1'b0;
            end else if (!nc_pc0_v1_q || s0_hit_nc_pc0_1) begin
              nc_pc0_v1_q   <= 1'b1;
              nc_pc0_idx1_q <= s0_idx;
              nc_pc0_hi1_q  <= {s0_addr[XLEN_BITS-1:VA_W+1], s0_addr[0]};
            end
          end else begin
            if (nc_pc0_v_q  && s0_hit_nc_pc0)   nc_pc0_v_q  <= 1'b0;
            if (nc_pc0_v1_q && s0_hit_nc_pc0_1) nc_pc0_v1_q <= 1'b0;
          end
          if (nc_next_v_q  && s0_hit_nc_next)   nc_next_v_q  <= 1'b0;
          if (nc_next_v1_q && s0_hit_nc_next_1) nc_next_v1_q <= 1'b0;
        end
        if (s2_wr_any) begin
          if (s2_next_nc) begin
            if (!nc_next_v_q || (s2_wr_idx == nc_next_idx_q)) begin
              nc_next_v_q   <= 1'b1;
              nc_next_idx_q <= s2_wr_idx;
              nc_next_hi_q  <= {s2_next_pc[XLEN_BITS-1:VA_W+1], s2_next_pc[0]};
              if (nc_next_v1_q && (s2_wr_idx == nc_next_idx1_q)) nc_next_v1_q <= 1'b0;
            end else if (!nc_next_v1_q || (s2_wr_idx == nc_next_idx1_q)) begin
              nc_next_v1_q   <= 1'b1;
              nc_next_idx1_q <= s2_wr_idx;
              nc_next_hi1_q  <= {s2_next_pc[XLEN_BITS-1:VA_W+1], s2_next_pc[0]};
            end
          end else begin
            if (nc_next_v_q  && (s2_wr_idx == nc_next_idx_q))  nc_next_v_q  <= 1'b0;
            if (nc_next_v1_q && (s2_wr_idx == nc_next_idx1_q)) nc_next_v1_q <= 1'b0;
          end
        end
        if (pd_fire) begin
          if (pd_pc0_nc) begin
            if (!nc_pc0_v_q || (pd_idx == nc_pc0_idx_q)) begin
              nc_pc0_v_q   <= 1'b1;
              nc_pc0_idx_q <= pd_idx;
              nc_pc0_hi_q  <= {pd_pc0[XLEN_BITS-1:VA_W+1], pd_pc0[0]};
              if (nc_pc0_v1_q && (pd_idx == nc_pc0_idx1_q)) nc_pc0_v1_q <= 1'b0;
            end else if (!nc_pc0_v1_q || (pd_idx == nc_pc0_idx1_q)) begin
              nc_pc0_v1_q   <= 1'b1;
              nc_pc0_idx1_q <= pd_idx;
              nc_pc0_hi1_q  <= {pd_pc0[XLEN_BITS-1:VA_W+1], pd_pc0[0]};
            end
          end else begin
            if (nc_pc0_v_q  && (pd_idx == nc_pc0_idx_q))  nc_pc0_v_q  <= 1'b0;
            if (nc_pc0_v1_q && (pd_idx == nc_pc0_idx1_q)) nc_pc0_v1_q <= 1'b0;
          end
          if (pd_next_nc) begin
            if (!nc_next_v_q || (pd_idx == nc_next_idx_q)) begin
              nc_next_v_q   <= 1'b1;
              nc_next_idx_q <= pd_idx;
              nc_next_hi_q  <= {pd_next_pc[XLEN_BITS-1:VA_W+1], pd_next_pc[0]};
              if (nc_next_v1_q && (pd_idx == nc_next_idx1_q)) nc_next_v1_q <= 1'b0;
            end else if (!nc_next_v1_q || (pd_idx == nc_next_idx1_q)) begin
              nc_next_v1_q   <= 1'b1;
              nc_next_idx1_q <= pd_idx;
              nc_next_hi1_q  <= {pd_next_pc[XLEN_BITS-1:VA_W+1], pd_next_pc[0]};
            end
          end else begin
            if (nc_next_v_q  && (pd_idx == nc_next_idx_q))  nc_next_v_q  <= 1'b0;
            if (nc_next_v1_q && (pd_idx == nc_next_idx1_q)) nc_next_v1_q <= 1'b0;
          end
        end
      end
    end

    for (int j = 0; j < FTQ_SIZE; j++) mem_q[j] <= mem_d[j];
    pd_head_pc0_q      <= pd_head_pc0_d;
    pd_head_pred_dir_q <= pd_head_pred_dir_d;
    pd_head_next_pc_q  <= pd_head_next_pc_d;
    ifu_head_pc_q      <= ifu_head_pc_d;
    rob_head_pc0_q     <= rob_head_pc0_d;
    rob_head_carry_q   <= rob_head_carry_d;
    rob_head_is_rvc_q  <= rob_head_is_rvc_d;
  end

  logic unused_dis_off;
  assign unused_dis_off = (^dis_off[0][0] ^ (^rob_idx)) & 1'b0;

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
  assert property (@(posedge clk) disable iff (!rst_n) (s0_wr_en === (s0_allow && (|s0_raw_sel))));
  assert property (@(posedge clk) disable iff (!rst_n) !s0_wr_en || s0_hit_idx(s0_idx));
  assert property (@(posedge clk) !(s2_wr_en && sc_patch_en));
  assert property (@(posedge clk) !(s0_wr_en && s2_wr_any && (s0_idx == s2_wr_idx)));
  assert property (@(posedge clk) !(s0_wr_en && pd_fire   && (s0_idx == pd_idx)));
  assert property (@(posedge clk) !(s2_wr_any && pd_fire  && (s2_wr_idx == pd_idx)));
  // When an older non-canonical entry owns nc_pc0_hi_q/nc_next_hi_q, a younger non-canonical entry keeps its exact
  // full 64b PC in the head cache while unpack_pc(mem_q[idx]) shares the older entry's hi bits (guard mismatch).
  assert property (@(posedge clk) disable iff (!rst_n)
    ((mem_q[pd_idx].pc0_nc && nc_pc0_v_q && (nc_pc0_idx_q != pd_idx) && !nc_pc0_v1_q) ||
     (pd_head_pc0_q === unpack_pc(mem_q[pd_idx].pc0_va, mem_q[pd_idx].pc0_nc,
                                  pick_nc_hi(pd_idx, nc_pc0_v_q, nc_pc0_idx_q, nc_pc0_hi_q,
                                             nc_pc0_v1_q, nc_pc0_hi1_q)))) &&
    (pd_head_pred_dir_q === mem_q[pd_idx].pred_taken) &&
    ((mem_q[pd_idx].next_nc && nc_next_v_q && (nc_next_idx_q != pd_idx) && !nc_next_v1_q) ||
     (pd_head_next_pc_q === unpack_pc(mem_q[pd_idx].next_va, mem_q[pd_idx].next_nc,
                                      pick_nc_hi(pd_idx, nc_next_v_q, nc_next_idx_q, nc_next_hi_q,
                                                 nc_next_v1_q, nc_next_hi1_q)))) &&
    ((mem_q[ifu_ptr].pc0_nc && nc_pc0_v_q && (nc_pc0_idx_q != ifu_ptr) && !nc_pc0_v1_q) ||
     (ifu_head_pc_q === unpack_pc(mem_q[ifu_ptr].pc0_va, mem_q[ifu_ptr].pc0_nc,
                                  pick_nc_hi(ifu_ptr, nc_pc0_v_q, nc_pc0_idx_q, nc_pc0_hi_q,
                                             nc_pc0_v1_q, nc_pc0_hi1_q)))))
    else $error("[ftq_pc] pd=%0d ifu=%0d pc0=%h/%h nxt=%h/%h ifup=%h/%h nc0=%0d/%0d nc1=%0d/%0d",
                pd_idx, ifu_ptr,
                pd_head_pc0_q, unpack_pc(mem_q[pd_idx].pc0_va, mem_q[pd_idx].pc0_nc, nc_pc0_hi_q),
                pd_head_next_pc_q, unpack_pc(mem_q[pd_idx].next_va, mem_q[pd_idx].next_nc, nc_next_hi_q),
                ifu_head_pc_q, unpack_pc(mem_q[ifu_ptr].pc0_va, mem_q[ifu_ptr].pc0_nc, nc_pc0_hi_q),
                nc_pc0_v_q, nc_pc0_idx_q, nc_next_v_q, nc_next_idx_q);
  // Verify rob_head cache 16-entry window bound and 0-cycle equivalence to mem_q[ftq_head]
  assert property (@(posedge clk) disable iff (!rst_n)
    (comm_ptr_nxt - ftq_head) <= FTQ_IDX_WIDTH'(CM_WIN_N));
  assert property (@(posedge clk) disable iff (!rst_n)
    ((mem_q[ftq_head].pc0_nc && nc_pc0_v_q && (nc_pc0_idx_q != ftq_head) && !nc_pc0_v1_q) ||
     (rob_head_pc0_q === unpack_pc(mem_q[ftq_head].pc0_va, mem_q[ftq_head].pc0_nc,
                                   pick_nc_hi(ftq_head, nc_pc0_v_q, nc_pc0_idx_q, nc_pc0_hi_q,
                                              nc_pc0_v1_q, nc_pc0_hi1_q)))) &&
    (rob_head_carry_q  === mem_q[ftq_head].carry) &&
    (rob_head_is_rvc_q === mem_q[ftq_head].is_rvc));
  // Verify exact 64b non-canonical round-trip for rob_pc (page_fault_inst sepc/stval) and tracked non-canonical entries
  assert property (@(posedge clk) disable iff (!rst_n)
    (rob_idx == ftq_head) && mem_q[rob_idx].pc0_nc
    |-> (unpack_pc(mem_q[rob_idx].pc0_va, mem_q[rob_idx].pc0_nc,
                   pick_nc_hi(rob_idx, nc_pc0_v_q, nc_pc0_idx_q, nc_pc0_hi_q,
                              nc_pc0_v1_q, nc_pc0_hi1_q)) === dbg_pc0_q[rob_idx]));
  assert property (@(posedge clk) disable iff (!rst_n)
    ((nc_next_v_q && (nc_next_idx_q == pd_idx)) || (nc_next_v1_q && (nc_next_idx1_q == pd_idx))) &&
    mem_q[pd_idx].next_nc
    |-> (unpack_pc(mem_q[pd_idx].next_va, mem_q[pd_idx].next_nc,
                   pick_nc_hi(pd_idx, nc_next_v_q, nc_next_idx_q, nc_next_hi_q,
                              nc_next_v1_q, nc_next_hi1_q)) === dbg_next_q[pd_idx]));
  assert property (@(posedge clk) disable iff (!rst_n)
    ((nc_pc0_v_q && (nc_pc0_idx_q == pd_idx)) || (nc_pc0_v1_q && (nc_pc0_idx1_q == pd_idx))) &&
    mem_q[pd_idx].pc0_nc |->
      (unpack_pc(mem_q[pd_idx].pc0_va, mem_q[pd_idx].pc0_nc,
                 pick_nc_hi(pd_idx, nc_pc0_v_q, nc_pc0_idx_q, nc_pc0_hi_q,
                            nc_pc0_v1_q, nc_pc0_hi1_q)) === dbg_pc0_q[pd_idx]));
`endif

endmodule
`default_nettype wire
