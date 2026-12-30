// Ref: back-end/Rob.cpp  class Rob (compact ROB, EXP-028): comb_ready, comb_ftq_pc_req, comb_commit_compact,
//      comb_branch, comb_fire, comb_flush, seq
`default_nettype none

// Compact ROB (EXP-028).  Entries are allocated one after another: rob_idx is the ring position, entry e lives in
// bank e % 8, line e / 8 (the same storage as the line ROB); a dispatch group no longer takes a whole line.
// State: head entry, number of valid entries, wrap flag of the head.  The 8 oldest entries form the commit window:
// bank b holds window slot (b - head) mod 8 in line head_line or head_line + 1, rotated to the slot order.
// Commit: the head retires alone when it is a flush-type / fence / WFI instruction (or an interrupt is taken);
// otherwise the longest completed prefix of the window that holds no such instruction, cut by the BPU commit
// credits: the control-flow instructions may not exceed the free update-queue entries and the fetch-block ends may
// not exceed the free uBTB train-queue entries, both from the registered BPU occupancy minus what was committed
// last cycle (those commits reach the BPU queues this cycle).  The oldest entry is never held back by the credits.
// A mispredict keeps the entries up to the branch (the tail moves to the entry after it).
module rob_core
  import ttg_cfg_pkg::*;
  import rob_pkg::*;
  import ftq_ibuf_pkg::FTQ_PC_BANKS;
#(
  parameter int NVIO = LSU_STA_COUNT
) (
  input  logic                       clk,
  input  logic                       rst_n,
  // inputs
  input  logic                       dec_mispred,
  input  logic                       ren_walking,      // Ren forward walk in progress (1R1W RenLog: pause commit)
  input  logic [ROB_IDX_WIDTH-1:0]   dec_redirect_rob_idx,
  input  logic                       interrupt_req,
  input  logic                       committed_store_pending,
  input  logic                       fs_off,           // scalar committed mstatus.FS == Off
  input  logic [1:0]                 csr_status_privilege,
  input  logic                       csr_status_mstatus_tvm,
  input  logic                       csr_status_mstatus_tw,
  input  logic                       csr_status_mstatus_tsr,
  input  logic                       csr_status_menvcfg_stce,
  input  logic [2+HPM_NUM:0]         csr_status_mcounteren,
  input  logic [2+HPM_NUM:0]         csr_status_scounteren,
  input  logic [FTQ_IDX_WIDTH-1:0]   ftq_head,         // oldest live FTQ index (8-bank commit window guard)
  input  logic [ROB_XLEN-1:0]        ftq_resp_pc,
  input  logic                       ftq_resp_is_rvc,
  input  logic [ROB_BANK_NUM-1:0]    dis_fire,
  /* verilator lint_off UNUSEDSIGNAL */ // waiver: enqueue derives bank/line from tail_tag_q + fire_en; checked by SVA
  input  logic [ROB_IDX_WIDTH-1:0]   dis_rob_idx [ROB_BANK_NUM],
  /* verilator lint_on UNUSEDSIGNAL */
  input  logic [ROB_XLEN-1:0]        dis_trap_val [ROB_BANK_NUM],
  input  rob_entry_t                 dis_uop [ROB_BANK_NUM],
  input  rob_wb_t                    wb [ROB_WB_WIDTH],
  input  rob_vio_t                   vio_req [NVIO],
  // rob2dis
  output logic                       rob2dis_stall,
  output logic                       rob2dis_empty,
  output logic                       rob2dis_ready,
  output logic [ROB_IDX_WIDTH-1:0]   rob2dis_enq_idx,  // tail entry (the first dispatched instruction goes here)
  output logic                       rob2dis_rob_flag,
  output logic [ROB_IDX_WIDTH:0]     rob2dis_free,     // free entries
  // rob2csr
  output logic                       rob2csr_commit,
  output logic                       rob2csr_interrupt_resp,
  output logic [3:0]                 rob2csr_retire_cnt,
  // rob_commit (slot k = k-th oldest entry)
  output logic [ROB_BANK_NUM-1:0]    commit_valid,
  output logic [ROB_IDX_WIDTH-1:0]   commit_rob_idx [ROB_BANK_NUM],
  output rob_entry_t                 commit_uop [ROB_BANK_NUM],
  output logic                       head_priv_illegal,
  // rob_bcast
  output logic                       bcast_flush,
  output logic                       bcast_mret,
  output logic                       bcast_sret,
  output logic                       bcast_ecall,
  output logic                       bcast_breakpoint,
  output logic                       bcast_exception,
  output logic                       bcast_fence,
  output logic                       bcast_fence_i,
  output logic                       bcast_page_fault_inst,
  output logic                       bcast_page_fault_load,
  output logic                       bcast_page_fault_store,
  output logic                       bcast_misalign_load,
  output logic                       bcast_misalign_store,
  output logic                       bcast_illegal_inst,
  output logic                       bcast_interrupt,
  output logic                       bcast_flush_self,
  output logic [ROB_XLEN-1:0]            bcast_trap_val,
  output logic [ROB_XLEN-1:0]            bcast_pc,
  output logic [ROB_IDX_WIDTH-1:0]   bcast_head_rob_idx,
  output logic                       bcast_head_valid,
  output logic [ROB_IDX_WIDTH-1:0]   bcast_head_tag_idx,
  output logic                       bcast_head_tag_flag,
  output logic [ROB_IDX_WIDTH-1:0]   bcast_head_incomplete_rob_idx,
  output logic                       bcast_head_incomplete_valid,
  // ftq_pc_req
  output logic [FTQ_IDX_WIDTH-1:0]   ftq_req_ftq_idx,
  output logic [FTQ_OFFSET_WIDTH-1:0] ftq_req_ftq_offset
);

  localparam int NB         = ROB_BANK_NUM;
  localparam int NL         = ROB_LINE_NUM;
  localparam int IW         = ROB_IDX_WIDTH;
  localparam int BW         = ROB_BANK_IDX_W;
  localparam int LW         = ROB_LINE_IDX_W;
  localparam int SLOTW      = ROB_ENTRY_W;
  localparam int FTQ_BANK_W   = $clog2(FTQ_PC_BANKS);
  localparam int FTQ_HI_W     = FTQ_IDX_WIDTH - FTQ_BANK_W;
  localparam int COUNT_PACK_W = (IW + 1) + (IW + 1) + 1 + 1 + NB;

`ifndef SYNTHESIS
  // Elaboration static assertions: exact power-of-2 ROB geometry and <=8 oldest-trap candidate table
  if ((ROB_NUM != ROB_BANK_NUM * ROB_LINE_NUM) ||
      (ROB_BANK_NUM != (1 << ROB_BANK_IDX_W)) ||
      (ROB_LINE_NUM != (1 << ROB_LINE_IDX_W)) ||
      (ROB_NUM != (1 << ROB_IDX_WIDTH))) begin : g_rob_pow2_check
    $error("rob_core: ROB_NUM/ROB_BANK_NUM/ROB_LINE_NUM must be exact powers of 2 matching index widths");
  end
  if ((1 + LSU_LOAD_WB_WIDTH + LSU_STA_COUNT) > 8) begin : g_rob_trap_cand_check
    $error("rob_core: oldest-trap tracker supports at most 8 candidates (1 + LD + STA)");
  end
`endif

  // ---- state (head/tail wrap tags + registered occupancy/window boundary mirrors for 0-level outputs) ----
  logic [IW:0]   head_tag_q, tail_tag_q;
  logic [IW:0]   count_q, free_q;
  logic          nonempty_q, ready_q;
  logic [NB-1:0] w_in_q;
  logic [IW-1:0] head_w, tail_w;
  logic          hflag_w;
  logic [IW:0]   count_w;
  assign {hflag_w, head_w} = head_tag_q;
  assign tail_w            = tail_tag_q[IW-1:0];
  assign count_w           = count_q;
  // registered one-hot views of head/tail banks & per-bank read lines (0-level FF pointers)
  logic [NL-1:0] rd_onehot_q [NB]; // one-hot line of bank b that holds a window slot
  logic [NB-1:0] hb_oh_q;          // one-hot head bank
  logic [NB-1:0] tb_oh_q;          // one-hot tail bank (decouples enqueue rotation from dis_fire)
  // unified oldest-trap tval register (pf_load / pf_store vaddr)
  logic          trap_v_q, trap_v_d;
  logic [IW-1:0] trap_idx_q, trap_idx_d;
  logic [ROB_XLEN-1:0] trap_val_q, trap_val_d;
  // Wave 9 A6: dual 1-entry oldest-alive instruction-word sidecars (82 FFs, replaces 8x32x32b g_inst_sram)
  logic          gflush_v_q, gflush_v_d;
  logic [IW-1:0] gflush_idx_q, gflush_idx_d;
  logic [31:0]   gflush_word_q, gflush_word_d;
  logic          fpdyn_v_q, fpdyn_v_d;
  logic [IW-1:0] fpdyn_idx_q, fpdyn_idx_d;
  logic [31:0]   fpdyn_word_q, fpdyn_word_d;
  logic          head_inst_valid_q;   // 1-cycle head-settle flag (preserved for strict 0-cycle timing)
  logic [31:0]   head_inst_word;      // 32-bit instruction word at head_w from sidecar
  logic          head_incomplete_valid_q;   // W4-8B: 1-cycle registered head_incomplete broadcast
  logic [IW-1:0] head_incomplete_rob_idx_q;
  // next state
  logic [IW:0]   head_tag_d, tail_tag_d, count_d, free_d;
  logic          nonempty_d, ready_d;
  logic [NB-1:0] w_in_d;

  // ---- per-bank views ----
  logic [NB-1:0]    slot_sel [NB];         // slot_sel[k][b]: window slot k is in bank b ((head + k) mod 8)
  logic [NB-1:0]    slot_sel_in [NB];      // slot_sel[k] pre-gated with registered w_in_q[k]
  logic [NB-1:0]    bank_clr, bank_in;     // bank_clr: retiring this cycle; bank_in: bank holds a valid window slot
  logic [SLOTW-1:0] bank_bits  [NB];
  rob_entry_t       bank_uop_rd [NB];
  logic [NB-1:0]    bank_complete, bank_flush, bank_fence, bank_alone, bank_sys_priv_illegal, bank_is_csr;
  logic [NB-1:0]    bank_norm_ok0, bank_norm_ok, bank_single_base, bank_single_fbase;
  // ---- commit window (slot order) ----
  logic [NB-1:0]    w_in, w_complete;
  rob_entry_t       w_uop [NB];
  logic [SLOTW-1:0] w_bits [NB];
  // ---- decisions ----
  logic          nonempty, mispred_any, recover, flush_w;
  logic          h_alone, h_fence, h_sys_priv_illegal, h_is_csr, h_csr_priv_illegal, h_priv_illegal;
  logic          h_single_base, h_single_fbase, fence_block, can_norm_commit;
  logic          single_commit, interrupt_fire, group_go;
  logic [NB-1:0] ok, prefix;
  // ---- enqueue ----
  logic [NB-1:0]   bank_we;
  logic [NB-1:0]   bank_fire_is_flush, bank_fire_is_alone, bank_fire_norm_ok0;
  rob_entry_t      bank_uop  [NB];
  logic [LW-1:0]   bank_line [NB];
  // ---- branch recovery ----
  logic [IW-1:0]   br_off;
  logic            br_wrap;
  logic [NL-1:0]   head_line_lt, head_line_eq, redir_line_gt, redir_line_eq;
  logic [NB-1:0]   head_bank_lt, redir_bank_gt, redir_bank_eq;
  // ---- write-back events & factored bank*line decode ----
  rob_wb_ev_t      wb_ev;
  logic [NB-1:0]   wb_bank_oh  [ROB_WB_WIDTH];
  logic [NL-1:0]   wb_line_oh  [ROB_WB_WIDTH];
  logic [NB-1:0]   vio_bank_oh [NVIO];
  logic [NL-1:0]   vio_line_oh [NVIO];
  logic [NVIO-1:0] vio_valid, vio_flag;

  rob_wb_decode u_wb_decode (.wb(wb), .wb_ev(wb_ev));

  always_comb begin
    for (int p = 0; p < ROB_WB_WIDTH; p++) begin
      for (int b = 0; b < NB; b++) wb_bank_oh[p][b] = wb[p].valid && (wb[p].rob_idx[BW-1:0] == BW'(b));
      for (int l = 0; l < NL; l++) wb_line_oh[p][l] = (wb[p].rob_idx[IW-1:BW] == LW'(l));
    end
    for (int v = 0; v < NVIO; v++) begin
      vio_valid[v] = vio_req[v].valid;
      vio_flag[v]  = vio_req[v].rob_flag;
      for (int b = 0; b < NB; b++) vio_bank_oh[v][b] = (vio_req[v].rob_idx[BW-1:0] == BW'(b));
      for (int l = 0; l < NL; l++) vio_line_oh[v][l] = (vio_req[v].rob_idx[IW-1:BW] == LW'(l));
    end
  end

  assign nonempty    = nonempty_q;
  assign mispred_any = dec_mispred;
  assign recover     = dec_mispred && !flush_w;
  // ---- read: bank b holds window slot (b - head) mod 8; bank_flush/alone/norm_ok0 are 1-bit pre-stored mirrors ----
  for (genvar b = 0; b < NB; b++) begin : g_rd
    assign bank_uop_rd[b]           = bank_bits[b];
    assign bank_complete[b]         = rob_is_complete(bank_uop_rd[b]);
    assign bank_fence[b]            = rob_is_fence_inst(bank_uop_rd[b]);
    assign bank_sys_priv_illegal[b] = rob_is_sys_priv_illegal(bank_uop_rd[b], csr_status_privilege,
                                                              csr_status_mstatus_tvm, csr_status_mstatus_tw,
                                                              csr_status_mstatus_tsr);
    assign bank_is_csr[b]           = (bank_uop_rd[b].itype == dis_pkg::INST_CSR);
  end

  // rotate banks to window slots: slot k is bank (head + k) mod 8, i.e. bank b when the head bank is (b - k) mod 8
  for (genvar k = 0; k < NB; k++) begin : g_rot
    for (genvar b = 0; b < NB; b++) begin : g_sel
      assign slot_sel[k][b]    = hb_oh_q[(b - k + NB) % NB];
      assign slot_sel_in[k][b] = w_in_q[k] && slot_sel[k][b];
    end
    ttg_onehot_mux #(.N(NB), .W(SLOTW)) u_rot (.sel(slot_sel[k]), .data(bank_bits), .out(w_bits[k]));
  end
  always_comb begin
    for (int b = 0; b < NB; b++) begin
      bank_clr[b] = 1'b0;
      bank_in[b]  = 1'b0;
      for (int k = 0; k < NB; k++) begin
        bank_clr[b] = bank_clr[b] | (slot_sel[k][b] & commit_valid[k]);
        bank_in[b]  = bank_in[b]  | slot_sel_in[k][b];
      end
    end
  end

  // Split high/low ftq_head fed into rob_bank (per-slot FTQ check runs in parallel with rd_onehot_q);
  // single-commit base stays per-bank with committed_store_pending gated post-rotation.
  logic [FTQ_BANK_W-1:0] ftq_head_lo;
  logic [FTQ_HI_W-1:0]   ftq_head_hi, ftq_head_hi_p1;
  assign ftq_head_lo    = ftq_head[FTQ_BANK_W-1:0];
  assign ftq_head_hi    = ftq_head[FTQ_IDX_WIDTH-1:FTQ_BANK_W];
  assign ftq_head_hi_p1 = ftq_head_hi + FTQ_HI_W'(1);

  always_comb begin
    for (int b = 0; b < NB; b++) begin
      bank_single_base[b]  = bank_alone[b] &&
                             (bank_complete[b] || bank_uop_rd[b].flush_self) &&
                             !((bank_uop_rd[b].illegal_inst || bank_sys_priv_illegal[b] || bank_is_csr[b]) &&
                               !head_inst_valid_q);
      bank_single_fbase[b] = bank_single_base[b] && (bank_flush[b] || bank_sys_priv_illegal[b]);
    end
  end

  for (genvar k = 0; k < NB; k++) begin : g_win
    assign w_uop[k]          = w_bits[k];
    assign w_in[k]           = w_in_q[k];
    assign commit_rob_idx[k] = head_w + IW'(k);
    assign commit_uop[k]     = w_uop[k];
  end

  // ---- commit (Rob::comb_commit_compact): lightweight 1-bit flag rotation -> prefix / single / flush ----
  always_comb begin
    for (int k = 0; k < NB; k++) begin
      w_complete[k] = |(slot_sel[k] & bank_complete);
      ok[k]         = (k == 0) ? |(slot_sel_in[0] & bank_norm_ok0) : |(slot_sel_in[k] & bank_norm_ok);
    end
    h_alone            = |(hb_oh_q & bank_alone);
    h_fence            = |(hb_oh_q & bank_fence);
    h_sys_priv_illegal = |(hb_oh_q & bank_sys_priv_illegal);
    h_is_csr           = |(hb_oh_q & bank_is_csr);
    h_csr_priv_illegal = head_inst_valid_q && h_is_csr &&
                         rob_is_csr_word_illegal(head_inst_word, csr_status_privilege, csr_status_mstatus_tvm,
                                                 csr_status_menvcfg_stce, csr_status_mcounteren, csr_status_scounteren);
    h_priv_illegal     = h_sys_priv_illegal || h_csr_priv_illegal;
    h_single_base      = |(hb_oh_q & bank_single_base);
    h_single_fbase     = |(hb_oh_q & bank_single_fbase);
    fence_block     = h_fence && committed_store_pending;
    // W10A: pause normal/single commit 1 cycle when pure-FF vio_req_q is arriving so flush_self latches first
    can_norm_commit = !mispred_any && !ren_walking && nonempty && !interrupt_req && !(|vio_valid);
    interrupt_fire  = !mispred_any && !ren_walking && nonempty && interrupt_req;
    single_commit   = interrupt_fire || (can_norm_commit && h_single_base && !fence_block);
    flush_w         = interrupt_fire || (can_norm_commit && h_single_fbase && !fence_block);
    group_go        = can_norm_commit && !h_alone;
    for (int k = 0; k < NB; k++) prefix[k] = &(ok | ~(NB'((1 << (k + 1)) - 1)));
    // single_commit & group_go are strictly disjoint; keep single_commit/committed_store_pending off commit_valid[1..7]
    commit_valid[0] = single_commit || (group_go && ok[0]);
    for (int k = 1; k < NB; k++) commit_valid[k] = group_go && prefix[k];
  end

  // ---- head information (Rob::comb_ready / comb_ftq_pc_req / comb_commit_compact) ----
  // first incomplete slot in window (registered 1 cycle at head_incomplete_*_q to cut rob -> isu/iss_rr)
  logic [NB-1:0] incpl_oh;
  logic          incpl_valid_w;
  logic [IW-1:0] incpl_rob_idx_w;
  ttg_first_set #(.N(NB)) u_incpl (.req(w_in & ~w_complete), .onehot(incpl_oh), .any(incpl_valid_w));
  ttg_onehot_mux #(.N(NB), .W(IW)) u_incpl_idx (
    .sel(incpl_oh), .data(commit_rob_idx), .out(incpl_rob_idx_w)
  );
  assign bcast_head_incomplete_valid   = head_incomplete_valid_q;
  assign bcast_head_incomplete_rob_idx = head_incomplete_rob_idx_q;
  assign bcast_head_tag_idx  = head_w;
  assign bcast_head_tag_flag = hflag_w;
  always_comb begin
    rob2dis_stall      = |(bank_in & bank_flush);
    ftq_req_ftq_idx    = w_uop[0].ftq_idx;
    ftq_req_ftq_offset = w_uop[0].ftq_offset;
    bcast_head_valid   = nonempty_q;
    bcast_head_rob_idx = nonempty_q ? head_w : '0;
  end

  // ---- dispatch side (0-level direct FF outputs) ----
  assign rob2dis_enq_idx  = tail_tag_q[IW-1:0];
  assign rob2dis_rob_flag = tail_tag_q[IW];
  assign rob2dis_free     = free_q;
  assign rob2dis_empty    = !nonempty_q;
  assign rob2dis_ready    = ready_q;

  // ---- enqueue (Rob::comb_fire): pure-FF 1-stage bank rotation (zero dis_fire dependence on data path) ----
  // Dispatch guarantees a contiguous left-aligned prefix fire mask (fire_en[i] -> fire_en[0..i-1], SVA-checked),
  // so lane i always maps to bank (tail_w + i) mod 8 regardless of dis_fire.  Data rotation is driven purely by
  // registered tb_oh_q, while late dis_fire drives only 2-gate bank_we[b] and 2-gate one-hot m_fire_oh[0..8].
  localparam int ENQW = SLOTW + 3;
  logic [LW-1:0]    tail_line_w, tail_line_p1;
  logic [NB-1:0]    enq_sel     [NB];
  logic [NB-1:0]    enq_sel_rdy [NB];
  logic [ENQW-1:0]  dis_enq_d   [NB], bank_enq_d [NB];
  logic [NB:0]      m_fire_oh;

  assign tail_line_w  = tail_w[IW-1:BW];
  assign tail_line_p1 = tail_line_w + LW'(1);

  for (genvar i = 0; i < NB; i++) begin : g_enq_in
    logic dis_is_flush, dis_is_alone, dis_norm_ok0;
    assign dis_is_flush = rob_is_flush_inst(dis_uop[i]);
    assign dis_is_alone = dis_is_flush || rob_is_fence_inst(dis_uop[i]) || rob_is_wfi(dis_uop[i]);
    assign dis_norm_ok0 = rob_is_complete(dis_uop[i]) && !dis_is_alone;
    assign dis_enq_d[i] = {dis_uop[i], dis_is_flush, dis_is_alone, dis_norm_ok0};
  end

  for (genvar b = 0; b < NB; b++) begin : g_enq_rot
    for (genvar i = 0; i < NB; i++) begin : g_esel
      assign enq_sel[b][i]     = tb_oh_q[(b - i + NB) % NB];
      assign enq_sel_rdy[b][i] = ready_q && enq_sel[b][i];
    end
    ttg_onehot_mux #(.N(NB), .W(ENQW)) u_enq_rot (
      .sel(enq_sel[b]), .data(dis_enq_d), .out(bank_enq_d[b])
    );
    assign bank_we[b]            = |(enq_sel_rdy[b] & dis_fire);
    assign bank_line[b]          = (b == NB - 1) ? tail_line_w :
                                   ((BW'(b) < tail_w[BW-1:0]) ? tail_line_p1 : tail_line_w);
    assign bank_uop[b]           = bank_enq_d[b][ENQW-1:3];
    assign bank_fire_is_flush[b] = bank_enq_d[b][2];
    assign bank_fire_is_alone[b] = bank_enq_d[b][1];
    assign bank_fire_norm_ok0[b] = bank_enq_d[b][0];
  end

  // Contiguous-prefix thermometer -> one-hot fire count (0..8) in 2 gates (replaces ttg_popcount)
  always_comb begin
    m_fire_oh[0] = !ready_q || !dis_fire[0];
    for (int j = 1; j < NB; j++) m_fire_oh[j] = ready_q && dis_fire[j-1] && !dis_fire[j];
    m_fire_oh[NB] = ready_q && dis_fire[NB-1];
  end

  // Wave 9 A6 + Wave 10 H5b: Dual 1-entry oldest-alive instruction-word sidecars (82 FFs).
  //   1) gflush_q: oldest alive guaranteed-flush/trap inst (illegal, CSR, sys priv illegal, FS=Off FP, static-bad FP)
  //   2) fpdyn_q : oldest alive dynamic-rm (rm==7) FP inst (guaranteed trap whenever committed fcsr.frm >= 5)
  // Contiguous-prefix dis_fire (SVA-verified in g_sva_pfx) is factored OUT of u_gf_fs / u_fd_fs and
  // u_gf_{idx,word} / u_fd_{idx,word}: the first raw candidate at index k is fired iff ready_q && dis_fire[k],
  // cutting ttg_first_set + 8:1 mux off the dis2rob_dis_fire seam and isolating all 80 data FFs from dis_fire.
  logic [NB-1:0] need_gflush_raw, need_fpdyn_raw, gf_oh, fd_oh, fpdyn_cmt_hit;
  /* verilator lint_off UNUSEDSIGNAL */  // raw .any superseded by contiguous-prefix dis_fire gated gf_any/fd_any
  logic          gf_raw_any, fd_raw_any;
  /* verilator lint_on UNUSEDSIGNAL */
  logic          gf_any, fd_any;
  logic [IW-1:0] dis_idx_cand [NB], gf_idx, fd_idx, gflush_off, fpdyn_off;
  logic [31:0]   dis_word32   [NB], gf_word, fd_word;
  logic          gflush_killed, gflush_alive, fpdyn_killed, fpdyn_retiring, fpdyn_alive;

  always_comb begin
    for (int i = 0; i < NB; i++) begin
      logic lane_is_fpop, lane_fp_stat_ill, lane_fp_dyn_rm, lane_sys_ill;
      lane_is_fpop       = (dis_uop[i].itype == dis_pkg::INST_FPOP);
      lane_fp_stat_ill   = lane_is_fpop && rob_is_fp_word_static_illegal(dis_trap_val[i][31:0]);
      lane_fp_dyn_rm     = lane_is_fpop && rob_is_fp_word_dyn_rm(dis_trap_val[i][31:0]);
      lane_sys_ill       = rob_is_sys_priv_illegal(dis_uop[i], csr_status_privilege,
                                                   csr_status_mstatus_tvm, csr_status_mstatus_tw,
                                                   csr_status_mstatus_tsr);
      need_gflush_raw[i] = dis_uop[i].illegal_inst ||
                           (dis_uop[i].itype == dis_pkg::INST_CSR) ||
                           lane_sys_ill ||
                           (dis_uop[i].fs_need && fs_off) ||
                           lane_fp_stat_ill;
      need_fpdyn_raw[i]  = lane_fp_dyn_rm && !need_gflush_raw[i];
      dis_idx_cand[i]    = tail_w + IW'(i);
      dis_word32[i]      = dis_trap_val[i][31:0];
    end
  end

  ttg_first_set  #(.N(NB))         u_gf_fs   (.req(need_gflush_raw), .onehot(gf_oh), .any(gf_raw_any));
  ttg_onehot_mux #(.N(NB), .W(IW)) u_gf_idx  (.sel(gf_oh), .data(dis_idx_cand), .out(gf_idx));
  ttg_onehot_mux #(.N(NB), .W(32)) u_gf_word (.sel(gf_oh), .data(dis_word32),   .out(gf_word));
  assign gf_any = ready_q && |(gf_oh & dis_fire);

  ttg_first_set  #(.N(NB))         u_fd_fs   (.req(need_fpdyn_raw), .onehot(fd_oh), .any(fd_raw_any));
  ttg_onehot_mux #(.N(NB), .W(IW)) u_fd_idx  (.sel(fd_oh), .data(dis_idx_cand), .out(fd_idx));
  ttg_onehot_mux #(.N(NB), .W(32)) u_fd_word (.sel(fd_oh), .data(dis_word32),   .out(fd_word));
  assign fd_any = ready_q && |(fd_oh & dis_fire);

  assign gflush_off     = gflush_idx_q - head_w;
  assign fpdyn_off      = fpdyn_idx_q  - head_w;
  assign gflush_killed  = dec_mispred && (gflush_off > br_off);
  assign gflush_alive   = gflush_v_q && !gflush_killed;
  always_comb begin
    for (int k = 0; k < NB; k++) fpdyn_cmt_hit[k] = (fpdyn_off == IW'(k));
  end
  assign fpdyn_killed   = dec_mispred && (fpdyn_off > br_off);
  assign fpdyn_retiring = |(commit_valid & fpdyn_cmt_hit);
  assign fpdyn_alive    = fpdyn_v_q && !fpdyn_killed && !fpdyn_retiring;

  always_comb begin
    if (flush_w) begin
      gflush_v_d    = 1'b0;
      gflush_idx_d  = '0;
      gflush_word_d = '0;
      fpdyn_v_d     = 1'b0;
      fpdyn_idx_d   = '0;
      fpdyn_word_d  = '0;
    end else begin
      gflush_v_d    = gflush_alive ? 1'b1          : gf_any;
      gflush_idx_d  = gflush_alive ? gflush_idx_q  : gf_idx;
      gflush_word_d = gflush_alive ? gflush_word_q : gf_word;
      fpdyn_v_d     = fpdyn_alive  ? 1'b1          : fd_any;
      fpdyn_idx_d   = fpdyn_alive  ? fpdyn_idx_q   : fd_idx;
      fpdyn_word_d  = fpdyn_alive  ? fpdyn_word_q  : fd_word;
    end
  end

  assign head_inst_word = (gflush_v_q && (gflush_idx_q == head_w)) ? gflush_word_q :
                          (fpdyn_v_q  && (fpdyn_idx_q  == head_w)) ? fpdyn_word_q  : 32'd0;

  // ---- branch recovery (Rob::comb_branch): ring-geometry younger mask (no per-entry subtractors) ----
  assign br_off  = dec_redirect_rob_idx - head_w;
  assign br_wrap = head_w > dec_redirect_rob_idx;
  always_comb begin
    for (int l = 0; l < NL; l++) begin
      head_line_lt[l]  = LW'(l) <  head_w[IW-1:BW];
      head_line_eq[l]  = LW'(l) == head_w[IW-1:BW];
      redir_line_gt[l] = LW'(l) >  dec_redirect_rob_idx[IW-1:BW];
      redir_line_eq[l] = LW'(l) == dec_redirect_rob_idx[IW-1:BW];
    end
    for (int b = 0; b < NB; b++) begin
      head_bank_lt[b]  = BW'(b) <  head_w[BW-1:0];
      redir_bank_gt[b] = BW'(b) >  dec_redirect_rob_idx[BW-1:0];
      redir_bank_eq[b] = BW'(b) == dec_redirect_rob_idx[BW-1:0];
    end
  end

  // ---- storage (8 dedicated rob_bank modules, each holding 32 rob_entry + local 32:1 one-hot read mux) ----
  for (genvar b = 0; b < NB; b++) begin : g_bank
    logic [ROB_WB_WIDTH-1:0] wb_bhit;
    logic [NVIO-1:0]         vio_bhit;
    for (genvar p = 0; p < ROB_WB_WIDTH; p++) begin : g_wbh
      assign wb_bhit[p] = wb_bank_oh[p][b];
    end
    for (genvar v = 0; v < NVIO; v++) begin : g_vioh
      assign vio_bhit[v] = vio_bank_oh[v][b];
    end
    rob_bank #(.NVIO(NVIO)) u_bank (
      .clk(clk), .rst_n(rst_n), .flush(flush_w),
      .bank_we(bank_we[b]), .bank_line(bank_line[b]), .bank_uop(bank_uop[b]),
      .bank_fire_is_flush(bank_fire_is_flush[b]), .bank_fire_is_alone(bank_fire_is_alone[b]),
      .bank_fire_norm_ok0(bank_fire_norm_ok0[b]),
      .bank_clr(bank_clr[b]), .rd_onehot(rd_onehot_q[b]),
      .ftq_head_lo(ftq_head_lo), .ftq_head_hi(ftq_head_hi), .ftq_head_hi_p1(ftq_head_hi_p1),
      .dec_mispred(dec_mispred), .recover(recover), .br_wrap(br_wrap),
      .head_bank_lt(head_bank_lt[b]), .redir_bank_gt(redir_bank_gt[b]), .redir_bank_eq(redir_bank_eq[b]),
      .head_line_lt(head_line_lt), .head_line_eq(head_line_eq),
      .redir_line_gt(redir_line_gt), .redir_line_eq(redir_line_eq),
      .wb_bank_hit(wb_bhit), .wb_line_oh(wb_line_oh), .wb_ev(wb_ev), .fs_off(fs_off),
      .vio_valid(vio_valid), .vio_bank_hit(vio_bhit), .vio_line_oh(vio_line_oh), .vio_flag(vio_flag),
      .bank_bits(bank_bits[b]),
      .bank_flush(bank_flush[b]), .bank_alone(bank_alone[b]),
      .bank_norm_ok0(bank_norm_ok0[b]), .bank_norm_ok(bank_norm_ok[b])
    );
  end

  // ---- oldest pf_load / pf_store faulting-vaddr tracker (1-stage 8x8 age matrix + 8:1 one-hot mux) ----
  // Uses dec_mispred directly (not recover = dec_mispred && !flush_w): when flush_w == 1, trap_*_d are cleared
  // at the final gate anyway, decoupling the critical rd_onehot_q -> flush_w path from the tracker.
  logic [7:0]          trap_cand_v;
  logic [IW-1:0]       trap_cand_off [8];
  logic [7:0]          trap_win_oh;
  logic [IW-1:0]       trap_cand_idx [8], trap_win_idx;
  logic [ROB_XLEN-1:0] trap_cand_val [8], trap_win_val;
  logic                trap_win_v;

  always_comb begin
    logic [7:0] trap_beat [8];

    trap_cand_v = '0;
    for (int k = 0; k < 8; k++) begin
      trap_cand_off[k] = '0;
      trap_cand_idx[k] = '0;
      trap_cand_val[k] = '0;
    end

    trap_cand_off[0] = trap_idx_q - head_w;
    trap_cand_v[0]   = trap_v_q && !(dec_mispred && (trap_cand_off[0] > br_off));
    trap_cand_idx[0] = trap_idx_q;
    trap_cand_val[0] = trap_val_q;

    for (int k = 0; k < LSU_LOAD_WB_WIDTH; k++) begin
      logic [IW-1:0] off_p;
      off_p = wb[ROB_WB_LD_BASE + k].rob_idx - head_w;
      trap_cand_v[1 + k]   = wb[ROB_WB_LD_BASE + k].valid &&
                             (wb_ev.ld_pf_load[k] || wb_ev.ld_pf_store[k] ||
                              wb_ev.ld_ma_load[k] || wb_ev.ld_ma_store[k]) &&
                             (!dec_mispred || (off_p <= br_off));
      trap_cand_off[1 + k] = off_p;
      trap_cand_idx[1 + k] = wb[ROB_WB_LD_BASE + k].rob_idx;
      trap_cand_val[1 + k] = wb[ROB_WB_LD_BASE + k].result;
    end
    for (int k = 0; k < LSU_STA_COUNT; k++) begin
      logic [IW-1:0] off_p;
      off_p = wb[ROB_WB_STA_BASE + k].rob_idx - head_w;
      trap_cand_v[1 + LSU_LOAD_WB_WIDTH + k] =
        wb[ROB_WB_STA_BASE + k].valid &&
        (wb_ev.sta_pf_store[k] || wb_ev.sta_ma_store[k]) &&
        (!dec_mispred || (off_p <= br_off));
      trap_cand_off[1 + LSU_LOAD_WB_WIDTH + k] = off_p;
      trap_cand_idx[1 + LSU_LOAD_WB_WIDTH + k] = wb[ROB_WB_STA_BASE + k].rob_idx;
      trap_cand_val[1 + LSU_LOAD_WB_WIDTH + k] = wb[ROB_WB_STA_BASE + k].result;
    end

    // Strict total order on (off, -index): higher port index (STA > LD > cur) wins ties (AMO pf_store over pf_load)
    for (int i = 0; i < 8; i++) trap_beat[i][i] = trap_cand_v[i];
    for (int i = 0; i < 8; i++) begin
      for (int j = i + 1; j < 8; j++) begin
        logic lt_ij;
        lt_ij           = trap_cand_off[i] < trap_cand_off[j];
        trap_beat[i][j] = !trap_cand_v[j] ||  lt_ij;
        trap_beat[j][i] = !trap_cand_v[i] || !lt_ij;
      end
    end
    for (int i = 0; i < 8; i++) trap_win_oh[i] = &trap_beat[i];
    trap_win_v = |trap_cand_v;
  end

  ttg_onehot_mux #(.N(8), .W(IW))       u_trap_idx_mux (.sel(trap_win_oh), .data(trap_cand_idx), .out(trap_win_idx));
  ttg_onehot_mux #(.N(8), .W(ROB_XLEN)) u_trap_val_mux (.sel(trap_win_oh), .data(trap_cand_val), .out(trap_win_val));

  // When !trap_win_v, trap_win_oh == '0 so trap_win_idx/trap_win_val are already '0; flush_w is a single final gate.
  always_comb begin
    if (flush_w) begin
      trap_v_d   = 1'b0;
      trap_idx_d = '0;
      trap_val_d = '0;
    end else begin
      trap_v_d   = trap_win_v;
      trap_idx_d = trap_win_idx;
      trap_val_d = trap_win_val;
    end
  end

  // ---- trap / flush of the single-retired head ----
  rob_trap_ctrl u_trap (
    .flush_act(flush_w), .interrupt_fire(interrupt_fire),
    .head_priv_illegal(h_priv_illegal),
    .single_uop(w_uop[0]), .ftq_resp_pc(ftq_resp_pc), .ftq_resp_is_rvc(ftq_resp_is_rvc),
    .oldest_trap_val((trap_v_q && (trap_idx_q == head_w)) ? trap_val_q : '0),
    .head_inst_word(head_inst_word),
    .flush(bcast_flush), .exception(bcast_exception), .mret(bcast_mret), .sret(bcast_sret), .ecall(bcast_ecall),
    .fence(bcast_fence), .fence_i(bcast_fence_i),
    .page_fault_inst(bcast_page_fault_inst), .page_fault_load(bcast_page_fault_load),
    .page_fault_store(bcast_page_fault_store),
    .misalign_load(bcast_misalign_load), .misalign_store(bcast_misalign_store),
    .illegal_inst(bcast_illegal_inst), .breakpoint(bcast_breakpoint),
    .flush_self(bcast_flush_self),
    .rob2csr_commit(rob2csr_commit), .trap_val(bcast_trap_val), .pc(bcast_pc)
  );
  assign bcast_interrupt        = interrupt_fire;
  assign rob2csr_interrupt_resp = interrupt_fire;
  assign head_priv_illegal      = h_priv_illegal;

  // ---- next state (Rob::seq): flush > recovery > commit + enqueue ----
  // Factored 2-stage 9:1 x 9:1 carry-free count/free next-state:
  //   Stage 1 (parallel with rd_onehot_q -> n_oh): select cnt_by_n[n] by m_fire_oh from pure-FF count_q + m - n
  //   (with dec_mispred recovery folded into n==0, since dec_mispred forces n_oh == 9'b1).
  //   Stage 2 (from late n_oh): single 9:1 onehot mux (4 lv vs 10 lv delta_oh + 17:1 + mispred mux).
  logic [NB:0]             n_oh;
  logic [IW:0]             head_cand   [NB+1];
  logic [IW:0]             head_sel, br_keep, redir_p1, tail_pre;
  logic [NB-1:0]           hb_oh_noflush, tb_oh_pre, tb_oh_noflush;
  logic [IW:0]             tail_m      [NB+1];
  logic [COUNT_PACK_W-1:0] cnt_norm_d  [2*NB+1];
  logic [COUNT_PACK_W-1:0] cnt_rec_m   [NB+1];
  logic [COUNT_PACK_W-1:0] cnt_by_n    [NB+1];
  logic [IW:0]             tail_sel;
  logic [COUNT_PACK_W-1:0] cnt_noflush, cnt_flush_pack, cnt_d_pack;
  logic [NL-1:0]           rd_onehot_d [NB];
  logic [NB-1:0]           hb_oh_d, tb_oh_d, n_rot_oh, m_rot_oh;

  for (genvar j = 0; j <= NB; j++) begin : g_head_cand
    assign head_cand[j] = head_tag_q + (IW+1)'(j);   // the flag flips when the head wraps
  end

  // Compute one-hot commit count directly in parallel with commit_valid (single_commit & group_go are disjoint).
  logic [3:0] n_cnt_raw;
  always_comb begin
    n_oh[0] = !single_commit && (!group_go || !ok[0]);
    n_oh[1] = single_commit || (group_go && ok[0] && !ok[1]);
    for (int j = 2; j < NB; j++) n_oh[j] = group_go && prefix[j-1] && !ok[j];
    n_oh[NB] = group_go && prefix[NB-1];
    n_cnt_raw = 4'd0;
    for (int j = 1; j <= NB; j++) if (n_oh[j]) n_cnt_raw = 4'(j);
  end
  assign rob2csr_retire_cnt = (bcast_exception || bcast_flush_self) ? 4'd0 : n_cnt_raw;

  ttg_onehot_mux #(.N(NB + 1), .W(IW + 1)) u_head_sel (.sel(n_oh), .data(head_cand), .out(head_sel));

  // Pure-FF precomputation of all 17 possible (count_q + d, free_q - d) for d = m_fire - n_commit in [-NB..+NB]
  for (genvar idx = 0; idx <= 2 * NB; idx++) begin : g_delta_cand
    localparam int DELTA = idx - NB;
    logic [IW:0]   c_d, f_d;
    logic [NB-1:0] wi_d;
    assign c_d = count_w + (IW+1)'(DELTA);
    assign f_d = free_q  - (IW+1)'(DELTA);
    for (genvar k = 0; k < NB; k++) begin : g_wi
      assign wi_d[k] = c_d > (IW+1)'(k);
    end
    assign cnt_norm_d[idx] = {c_d, f_d, (c_d != '0), (c_d != (IW+1)'(ROB_NUM)), wi_d};
  end

  // Recovery & tail next-state precomputation (depends only on early mispred/redirect, ready before m_fire_oh)
  assign br_keep   = {1'b0, br_off} + (IW+1)'(1);
  assign redir_p1  = {1'b0, dec_redirect_rob_idx} + (IW+1)'(1);
  assign tail_pre  = dec_mispred ? {hflag_w ^ br_wrap ^ redir_p1[IW], redir_p1[IW-1:0]} : tail_tag_q;
  assign tb_oh_pre = dec_mispred ? (NB'(1) << redir_p1[BW-1:0]) : tb_oh_q;

  for (genvar m = 0; m <= NB; m++) begin : g_enq_cand
    logic [IW:0]   c_r, f_r;
    logic [NB-1:0] wi_r;
    assign tail_m[m] = tail_pre + (IW+1)'(m);
    assign c_r       = br_keep  + (IW+1)'(m);
    assign f_r       = (IW+1)'(ROB_NUM) - c_r;
    for (genvar k = 0; k < NB; k++) begin : g_wir
      assign wi_r[k] = c_r > (IW+1)'(k);
    end
    assign cnt_rec_m[m] = {c_r, f_r, (c_r != '0), (c_r != (IW+1)'(ROB_NUM)), wi_r};
  end

  for (genvar n = 0; n <= NB; n++) begin : g_cnt_by_n
    logic [COUNT_PACK_W-1:0] cands_m [NB+1];
    for (genvar m = 0; m <= NB; m++) begin : g_cm
      if (n == 0) begin : g_n0
        assign cands_m[m] = dec_mispred ? cnt_rec_m[m] : cnt_norm_d[NB + m];
      end else begin : g_npos
        assign cands_m[m] = cnt_norm_d[NB + m - n];
      end
    end
    ttg_onehot_mux #(.N(NB + 1), .W(COUNT_PACK_W)) u_cnt_m_sel (
      .sel(m_fire_oh), .data(cands_m), .out(cnt_by_n[n])
    );
  end

  ttg_onehot_mux #(.N(NB + 1), .W(IW + 1))       u_tail_sel (.sel(m_fire_oh), .data(tail_m),   .out(tail_sel));
  ttg_onehot_mux #(.N(NB + 1), .W(COUNT_PACK_W)) u_cnt_sel  (.sel(n_oh),      .data(cnt_by_n), .out(cnt_noflush));

  always_comb begin
    n_rot_oh[0] = n_oh[0] | n_oh[NB];
    for (int j = 1; j < NB; j++) n_rot_oh[j] = n_oh[j];
    for (int b = 0; b < NB; b++) begin
      hb_oh_noflush[b] = 1'b0;
      for (int j = 0; j < NB; j++) hb_oh_noflush[b] = hb_oh_noflush[b] | (n_rot_oh[j] & hb_oh_q[(b - j + NB) % NB]);
    end
    m_rot_oh[0] = m_fire_oh[0] | m_fire_oh[NB];
    for (int j = 1; j < NB; j++) m_rot_oh[j] = m_fire_oh[j];
    for (int b = 0; b < NB; b++) begin
      tb_oh_noflush[b] = 1'b0;
      for (int j = 0; j < NB; j++) tb_oh_noflush[b] = tb_oh_noflush[b] | (m_rot_oh[j] & tb_oh_pre[(b - j + NB) % NB]);
    end
    cnt_flush_pack = {(IW+1)'(0), (IW+1)'(ROB_NUM), 1'b0, 1'b1, {NB{1'b0}}};
    if (flush_w) begin
      head_tag_d = '0;
      tail_tag_d = '0;
      hb_oh_d    = NB'(1);
      tb_oh_d    = NB'(1);
      cnt_d_pack = cnt_flush_pack;
    end else begin
      head_tag_d = head_sel;
      tail_tag_d = tail_sel;
      hb_oh_d    = hb_oh_noflush;
      tb_oh_d    = tb_oh_noflush;
      cnt_d_pack = cnt_noflush;
    end
  end
  assign {count_d, free_d, nonempty_d, ready_d, w_in_d} = cnt_d_pack;

  // Incremental 1-level one-hot pointer updates (at most 1 entry retires per bank each cycle).
  always_comb begin
    for (int b = 0; b < NB; b++) begin
      if (flush_w)          rd_onehot_d[b] = NL'(1);
      else if (bank_clr[b]) rd_onehot_d[b] = {rd_onehot_q[b][NL-2:0], rd_onehot_q[b][NL-1]};
      else                  rd_onehot_d[b] = rd_onehot_q[b];
    end
  end

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      head_tag_q        <= '0;
      tail_tag_q        <= '0;
      count_q           <= '0;
      free_q            <= (IW+1)'(ROB_NUM);
      nonempty_q        <= 1'b0;
      ready_q           <= 1'b1;
      w_in_q            <= '0;
      for (int b = 0; b < NB; b++) rd_onehot_q[b] <= NL'(1);
      hb_oh_q           <= NB'(1);
      tb_oh_q           <= NB'(1);
      trap_v_q          <= 1'b0;
      trap_idx_q        <= '0;
      trap_val_q        <= '0;
      gflush_v_q        <= 1'b0;
      gflush_idx_q      <= '0;
      gflush_word_q     <= '0;
      fpdyn_v_q         <= 1'b0;
      fpdyn_idx_q       <= '0;
      fpdyn_word_q      <= '0;
      head_inst_valid_q <= 1'b0;
      head_incomplete_valid_q   <= 1'b0;
      head_incomplete_rob_idx_q <= '0;
    end else begin
      head_tag_q        <= head_tag_d;
      tail_tag_q        <= tail_tag_d;
      count_q           <= count_d;
      free_q            <= free_d;
      nonempty_q        <= nonempty_d;
      ready_q           <= ready_d;
      w_in_q            <= w_in_d;
      for (int b = 0; b < NB; b++) rd_onehot_q[b] <= rd_onehot_d[b];
      hb_oh_q           <= hb_oh_d;
      tb_oh_q           <= tb_oh_d;
      trap_v_q          <= trap_v_d;
      trap_idx_q        <= trap_idx_d;
      trap_val_q        <= trap_val_d;
      gflush_v_q        <= gflush_v_d;
      gflush_idx_q      <= gflush_idx_d;
      gflush_word_q     <= gflush_word_d;
      fpdyn_v_q         <= fpdyn_v_d;
      fpdyn_idx_q       <= fpdyn_idx_d;
      fpdyn_word_q      <= fpdyn_word_d;
      head_inst_valid_q <= nonempty && !flush_w && !commit_valid[0];
      if (flush_w || dec_mispred) begin
        head_incomplete_valid_q   <= 1'b0;
        head_incomplete_rob_idx_q <= '0;
      end else begin
        head_incomplete_valid_q   <= incpl_valid_w;
        head_incomplete_rob_idx_q <= incpl_rob_idx_w;
      end
    end
  end

`ifndef SYNTHESIS
  logic [NB-1:0] sva_fire_en;
  assign sva_fire_en = dis_fire & {NB{ready_q}};
  for (genvar b = 0; b < NB; b++) begin : g_sva_rd
    assert property (@(posedge clk) disable iff (!rst_n)
      rd_onehot_q[b] == (NL'(1) << (head_w[IW-1:BW] + LW'({1'b0, head_w[BW-1:0]} > (BW + 1)'(b)))));
  end
  assert property (@(posedge clk) disable iff (!rst_n) hb_oh_q == (NB'(1) << head_w[BW-1:0]));
  assert property (@(posedge clk) disable iff (!rst_n) tb_oh_q == (NB'(1) << tail_w[BW-1:0]));
  assert property (@(posedge clk) disable iff (!rst_n) count_q == (tail_tag_q - head_tag_q));
  assert property (@(posedge clk) disable iff (!rst_n) free_q == ((IW+1)'(ROB_NUM) - count_q));
  assert property (@(posedge clk) disable iff (!rst_n) nonempty_q == (count_q != '0));
  assert property (@(posedge clk) disable iff (!rst_n) ready_q == (count_q != (IW+1)'(ROB_NUM)));
  assert property (@(posedge clk) disable iff (!rst_n) $onehot(m_fire_oh));
  assert property (@(posedge clk) disable iff (!rst_n) $onehot(n_oh));
  assert property (@(posedge clk) disable iff (!rst_n) dec_mispred |-> (n_oh == (NB+1)'(1)));
  // Verify factored WB producer subsets never miss any active fault/fflags/illegal signal
  for (genvar p = 0; p < ROB_WB_WIDTH; p++) begin : g_sva_wb_sub
    if (!rob_port_is_ld(p)) begin : g_no_ld_flt
      assert property (@(posedge clk) disable iff (!rst_n)
        wb[p].valid |-> (!wb[p].pf_load && !wb[p].ma_load));
    end
    if (!rob_port_is_ld(p) && !rob_port_is_sta(p)) begin : g_no_st_flt
      assert property (@(posedge clk) disable iff (!rst_n)
        wb[p].valid |-> (!wb[p].pf_store && !wb[p].ma_store));
    end
    if (!rob_port_is_fp_ev(p)) begin : g_no_fp_ev
      assert property (@(posedge clk) disable iff (!rst_n)
        wb[p].valid |-> (!wb[p].illegal && (wb[p].fflags == '0)));
    end
  end
  for (genvar k = 0; k < NB; k++) begin : g_sva_win
    assert property (@(posedge clk) disable iff (!rst_n) w_in_q[k] == (count_q > (IW+1)'(k)));
  end
  for (genvar i = 1; i < NB; i++) begin : g_sva_pfx
    assert property (@(posedge clk) disable iff (!rst_n) sva_fire_en[i] |-> sva_fire_en[i-1]);
  end
  for (genvar i = 0; i < NB; i++) begin : g_sva_enq
    assert property (@(posedge clk) disable iff (!rst_n)
      sva_fire_en[i] |-> (dis_rob_idx[i] == (tail_w + IW'(i))));
  end
  assert property (@(posedge clk) disable iff (!rst_n) $onehot0(trap_win_oh) && ((|trap_win_oh) == trap_win_v));

  // Wave 9 A6 SVA shadow array: verifies head_inst_word matches full 256x32b instruction history whenever read.
  logic [31:0] sva_inst_shadow_q [ROB_NUM];
  always_ff @(posedge clk) begin
    if (!rst_n) begin
      for (int e = 0; e < ROB_NUM; e++) sva_inst_shadow_q[e] <= 32'd0;
    end else begin
      for (int i = 0; i < NB; i++) begin
        if (sva_fire_en[i]) sva_inst_shadow_q[tail_w + IW'(i)] <= dis_trap_val[i][31:0];
      end
    end
  end
  assert property (@(posedge clk) disable iff (!rst_n)
    (nonempty_q && head_inst_valid_q && (w_uop[0].illegal_inst || h_sys_priv_illegal || h_is_csr)) |->
    (head_inst_word == sva_inst_shadow_q[head_w]))
    else $error("[rob_core A6] head_inst_word mismatch head=%0d got=%08x exp=%08x gf=(%b,%0d) fd=(%b,%0d)",
                head_w, head_inst_word, sva_inst_shadow_q[head_w],
                gflush_v_q, gflush_idx_q, fpdyn_v_q, fpdyn_idx_q);
`endif

  // lint sink (Verilator ignores unused_* names)
  logic unused_ok;
  always_comb begin
    unused_ok = 1'b0;
    for (int i = 0; i < NB; i++) unused_ok = unused_ok ^ (^dis_trap_val[i][ROB_XLEN-1:32]);
  end

endmodule

`default_nettype wire
