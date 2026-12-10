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
  import dis_pkg::INST_BR, dis_pkg::INST_JAL, dis_pkg::INST_JALR;
  import ftq_ibuf_pkg::ftq_in_window;
(
  input  logic                       clk,
  input  logic                       rst_n,
  // inputs
  input  logic                       dec_mispred,
  input  logic                       ren_walking,      // Ren forward walk in progress (1R1W RenLog: pause commit)
  input  logic [ROB_IDX_WIDTH-1:0]   dec_redirect_rob_idx,
  input  logic                       interrupt_req,
  input  logic                       committed_store_pending,
  input  logic                       front_stall,
  input  logic [3:0]                 bpu_upd_free,     // BPU update queue: free entries at the start of the cycle
  input  logic [3:0]                 bpu_tq_free,      // uBTB train queue: free entries at the start of the cycle
  input  logic [FTQ_IDX_WIDTH-1:0]   ftq_head,         // oldest live FTQ index (8-bank commit window guard)
  input  logic [ROB_XLEN-1:0]            ftq_resp_pc,
  input  logic [ROB_BANK_NUM-1:0]    dis_fire,
  input  logic [ROB_IDX_WIDTH-1:0]   dis_rob_idx [ROB_BANK_NUM],
  input  logic [ROB_XLEN-1:0]        dis_trap_val [ROB_BANK_NUM],
  input  rob_entry_t                 dis_uop [ROB_BANK_NUM],
  input  rob_wb_t                    wb [ROB_WB_WIDTH],
  input  rob_vio_t                   vio_req [LSU_STA_COUNT],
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
  // rob_commit (slot k = k-th oldest entry)
  output logic [ROB_BANK_NUM-1:0]    commit_valid,
  output logic [ROB_IDX_WIDTH-1:0]   commit_rob_idx [ROB_BANK_NUM],
  output rob_entry_t                 commit_uop [ROB_BANK_NUM],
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
  output logic                       bcast_illegal_inst,
  output logic                       bcast_interrupt,
  output logic                       bcast_flush_self,
  output logic [ROB_XLEN-1:0]            bcast_trap_val,
  output logic [ROB_XLEN-1:0]            bcast_pc,
  output logic [ROB_IDX_WIDTH-1:0]   bcast_head_rob_idx,
  output logic                       bcast_head_valid,
  output logic [ROB_IDX_WIDTH-1:0]   bcast_head_incomplete_rob_idx,
  output logic                       bcast_head_incomplete_valid,
  // ftq_pc_req
  output logic [FTQ_IDX_WIDTH-1:0]   ftq_req_ftq_idx,
  output logic [FTQ_OFFSET_WIDTH-1:0] ftq_req_ftq_offset
);

  localparam int NB    = ROB_BANK_NUM;
  localparam int NL    = ROB_LINE_NUM;
  localparam int IW    = ROB_IDX_WIDTH;
  localparam int BW    = ROB_BANK_IDX_W;
  localparam int LW    = ROB_LINE_IDX_W;
  localparam int SLOTW = 1 + ROB_ENTRY_W;
  localparam int CW    = $clog2(NB + 1);   // 0 .. 8

  // ---- state (independent wrap-bit head/tail tags; count_w derived as tail - head) ----
  logic [IW:0]   head_tag_q, tail_tag_q;
  logic [IW-1:0] head_w;
  logic          hflag_w;
  logic [IW:0]   count_w;
  assign {hflag_w, head_w} = head_tag_q;
  assign count_w           = tail_tag_q - head_tag_q;
  logic [CW-1:0] prev_ctl_q, prev_blk_q;   // control-flow instructions / fetch-block ends committed last cycle
  // registered views of the head (kept in step with head_w, so the read does not decode the pointer every cycle)
  logic [NL-1:0] rd_onehot_q [NB]; // one-hot line of bank b that holds a window slot
  logic [NB-1:0] hb_oh_q;          // one-hot head bank
  // unified oldest-trap tval register (pf_load / pf_store vaddr or illegal instruction word)
  logic          trap_v_q, trap_v_d;
  logic [IW-1:0] trap_idx_q, trap_idx_d;
  logic [ROB_XLEN-1:0] trap_val_q, trap_val_d;
  logic          head_inst_valid_q;   // ROB_INST_WORD SRAM read at head_w has settled
  // next state
  logic [IW:0]   head_tag_d, tail_tag_d;
  logic [IW-1:0] head_d;
  assign head_d = head_tag_d[IW-1:0];

  // ---- storage ----
  logic       slot_valid [NB][NL];
  rob_entry_t slot_uop   [NB][NL];
  logic [SLOTW-1:0] slot_bits [NB][NL];

  // ---- per-bank views ----
  logic [NB-1:0]   slot_sel  [NB];          // slot_sel[k][b]: window slot k is in bank b ((head + k) mod 8)
  logic [NB-1:0]   bank_clr;                // the window slot held by bank b retires this cycle
  logic [SLOTW-1:0] bank_bits [NB];
  // ---- commit window (slot order) ----
  logic [NB-1:0]   w_valid, w_in, w_complete, w_flush, w_fence, w_wfi, w_ctl, w_last;
  rob_entry_t      w_uop [NB];
  logic [SLOTW-1:0] w_bits [NB];
  // ---- decisions ----
  logic          nonempty, mispred_any, recover, flush_w;
  logic          h_alone, single_commit, interrupt_fire, group_go;
  logic [NB-1:0] ok, prefix;
  logic [CW-1:0] m_fire, ctl_c, blk_c;
  logic signed [5:0] upd_free, tq_free;
  // ---- enqueue ----
  logic [NB-1:0]   bank_we;
  rob_entry_t      bank_uop  [NB];
  logic [LW-1:0]   bank_line [NB];
  // ---- branch recovery ----
  logic [IW-1:0]   br_off;
  logic [IW:0]     keep;
  // ---- write-back events ----
  rob_event_t      wb_ev [ROB_WB_WIDTH];

  rob_wb_decode u_wb_decode (.wb(wb), .wb_ev(wb_ev));

  assign nonempty    = count_w != '0;
  assign mispred_any = dec_mispred;
  assign recover     = dec_mispred && !flush_w;
  // ---- read: bank b holds window slot (b - head) mod 8, in the head line or the next one ----
  for (genvar b = 0; b < NB; b++) begin : g_rd
    ttg_onehot_mux #(.N(NL), .W(SLOTW)) u_rd_mux (.sel(rd_onehot_q[b]), .data(slot_bits[b]), .out(bank_bits[b]));
  end

  // rotate banks to window slots: slot k is bank (head + k) mod 8, i.e. bank b when the head bank is (b - k) mod 8
  for (genvar k = 0; k < NB; k++) begin : g_rot
    for (genvar b = 0; b < NB; b++) begin : g_sel
      assign slot_sel[k][b] = hb_oh_q[(b - k + NB) % NB];
    end
    ttg_onehot_mux #(.N(NB), .W(SLOTW)) u_rot (.sel(slot_sel[k]), .data(bank_bits), .out(w_bits[k]));
  end
  always_comb begin
    for (int b = 0; b < NB; b++) begin
      bank_clr[b] = 1'b0;
      for (int k = 0; k < NB; k++) bank_clr[b] = bank_clr[b] | (slot_sel[k][b] & commit_valid[k]);
    end
  end

  for (genvar k = 0; k < NB; k++) begin : g_win
    assign w_valid[k]    = w_bits[k][ROB_ENTRY_W];
    assign w_uop[k]      = w_bits[k][ROB_ENTRY_W-1:0];
    assign w_in[k]       = count_w > (IW+1)'(k);        // the slot holds a valid entry
    assign w_complete[k] = rob_is_complete(w_uop[k]);
    assign w_flush[k]    = rob_is_flush_inst(w_uop[k]);
    assign w_fence[k]    = rob_is_fence_inst(w_uop[k]);
    assign w_wfi[k]      = rob_is_wfi(w_uop[k]);
    assign w_ctl[k]      = (w_uop[k].itype == INST_BR) | (w_uop[k].itype == INST_JAL) |
                           (w_uop[k].itype == INST_JALR);
    assign w_last[k]         = w_uop[k].ftq_is_last;
    assign commit_rob_idx[k] = head_w + IW'(k);
    assign commit_uop[k]     = w_uop[k];
  end

  // ---- commit (Rob::comb_commit_compact) ----
  // every slot counts the older control-flow instructions / block ends on its own (parallel, no running sum)
  logic [CW-1:0] ctl_before [NB], blk_before [NB];
  for (genvar k = 0; k < NB; k++) begin : g_before
    ttg_popcount #(.N(NB), .CW(CW)) u_ctl (.bits(w_ctl & NB'((1 << k) - 1)), .count(ctl_before[k]));
    ttg_popcount #(.N(NB), .CW(CW)) u_blk (.bits(w_last & NB'((1 << k) - 1)), .count(blk_before[k]));
  end
  ttg_popcount #(.N(NB), .CW(CW)) u_ctl_c (.bits(commit_valid & w_ctl), .count(ctl_c));
  ttg_popcount #(.N(NB), .CW(CW)) u_blk_c (.bits(commit_valid & w_last), .count(blk_c));

  always_comb begin
    upd_free = $signed({2'b0, bpu_upd_free}) - $signed({2'b0, prev_ctl_q});
    tq_free  = $signed({2'b0, bpu_tq_free}) - $signed({2'b0, prev_blk_q});
    h_alone = w_flush[0] | w_fence[0] | w_wfi[0];
    interrupt_fire = !mispred_any && !ren_walking && nonempty && interrupt_req;
    single_commit  = interrupt_fire ||
                     (!mispred_any && !ren_walking && nonempty && !interrupt_req && h_alone &&
                      (w_complete[0] || w_uop[0].flush_self) &&
                      !(w_fence[0] && committed_store_pending) &&
                      !(w_uop[0].illegal_inst && !head_inst_valid_q));
    group_go = !mispred_any && !ren_walking && nonempty && !interrupt_req && !h_alone;
    for (int k = 0; k < NB; k++) begin
      ok[k] = w_in[k] && w_complete[k] && !w_flush[k] && !w_fence[k] && !w_wfi[k] && !(front_stall && k > 0);
      if (k > 0) begin
        if (!ftq_in_window(w_uop[k].ftq_idx, ftq_head)) ok[k] = 1'b0;
        if (w_ctl[k] && $signed({2'b0, ctl_before[k]}) >= upd_free) ok[k] = 1'b0;
        if (w_last[k] && $signed({2'b0, blk_before[k]}) >= tq_free) ok[k] = 1'b0;
      end
    end
    for (int k = 0; k < NB; k++) prefix[k] = &(ok | ~(NB'((1 << (k + 1)) - 1)));
    commit_valid = single_commit ? NB'(1) : (group_go ? prefix : '0);
  end

  // ---- head information (Rob::comb_ready / comb_ftq_pc_req / comb_commit_compact) ----
  // the first window slot that holds an incomplete entry
  logic [NB-1:0] incpl_oh;
  logic [BW-1:0] incpl_k;
  ttg_first_set #(.N(NB)) u_incpl (.req(w_in & ~w_complete), .onehot(incpl_oh), .any(bcast_head_incomplete_valid));
  ttg_onehot_to_idx #(.N(NB), .IDXW(BW)) u_incpl_k (.onehot(incpl_oh), .idx(incpl_k));
  assign bcast_head_incomplete_rob_idx = bcast_head_incomplete_valid ? head_w + IW'(incpl_k) : '0;
  always_comb begin
    rob2dis_stall = |(w_in & w_flush);
    ftq_req_ftq_idx = w_uop[0].ftq_idx;
    ftq_req_ftq_offset = w_uop[0].ftq_offset;
    bcast_head_valid = nonempty;
    bcast_head_rob_idx = nonempty ? head_w : '0;
  end

  // ---- dispatch side (Rob::comb_commit_compact tail, comb_ready) ----
  logic [IW:0] tail_sum;
  assign tail_sum         = {1'b0, head_w} + count_w;
  assign rob2dis_enq_idx  = tail_sum[IW-1:0];
  assign rob2dis_rob_flag = hflag_w ^ tail_sum[IW];
  assign rob2dis_free     = (IW+1)'(ROB_NUM) - count_w;
  assign rob2dis_empty    = !nonempty;
  assign rob2dis_ready    = count_w != (IW+1)'(ROB_NUM);

  // ---- enqueue (Rob::comb_fire): Dispatch numbered the fired slots tail, tail+1, ...; bank b takes the slot
  // whose rob_idx falls in it (at most one: at most 8 consecutive entries) ----
  logic [31:0] bank_inst_word [NB];
  logic [31:0] bank_inst_rd   [NB];
  logic [31:0] head_inst_word;

  ttg_popcount #(.N(NB), .CW(CW)) u_m_fire (.bits(dis_fire & {NB{rob2dis_ready}}), .count(m_fire));
  always_comb begin
    for (int b = 0; b < NB; b++) begin
      bank_we[b]        = 1'b0;
      bank_uop[b]       = '0;
      bank_line[b]      = '0;
      bank_inst_word[b] = '0;
      for (int i = 0; i < NB; i++) begin
        if (dis_fire[i] && rob2dis_ready && dis_rob_idx[i][BW-1:0] == BW'(b)) begin
          bank_we[b]        = 1'b1;
          bank_uop[b]       = dis_uop[i];
          bank_line[b]      = dis_rob_idx[i][IW-1:BW];
          bank_inst_word[b] = dis_trap_val[i][31:0];
        end
      end
    end
  end

  // 8 x (32 x 32b) strict sync 1R1W SRAM storing 32-bit instruction words for illegal-instruction mtval
  // (covers decode-time, FS=Off, and execute-time FP illegal exceptions with 0 ROB entry FF overhead).
  for (genvar b = 0; b < NB; b++) begin : g_inst_sram
    ttg_sram_1r1w #(
      .DEPTH      (NL),
      .WIDTH      (32),
      .MASK_W     (1),
      .TAG        ("ROB_INST_WORD")
    ) u_inst_sram (
      .clk  (clk), .rst_n(rst_n),
      .re   (hb_oh_q[b]),
      .raddr(head_w[IW-1:BW]),
      .rdata(bank_inst_rd[b]),
      .we   (bank_we[b]),
      .waddr(bank_line[b]),
      .wdata(bank_inst_word[b]),
      .wmask(1'b1)
    );
  end
  assign head_inst_word = bank_inst_rd[head_w[BW-1:0]];

  // ---- branch recovery (Rob::comb_branch): keep the entries up to the branch ----
  assign br_off = dec_redirect_rob_idx - head_w;
  assign keep   = {1'b0, br_off} + (IW+1)'(1);

  // ---- storage ----
  for (genvar b = 0; b < NB; b++) begin : g_bank
    for (genvar l = 0; l < NL; l++) begin : g_line
      localparam int E = l * NB + b;
      logic [IW-1:0] off;
      logic          clr_commit, clr_branch, mark;
      assign off        = IW'(E) - head_w;
      // committed: window slot (b - head) mod 8 of the line that bank b reads
      assign clr_commit = bank_clr[b] && rd_onehot_q[b][l];
      assign clr_branch = recover && off > br_off;
      assign mark       = recover && dec_redirect_rob_idx == IW'(E);
      rob_entry #(.ENTRY_IDX(E)) u_entry (
        .clk(clk), .rst_n(rst_n), .flush(flush_w),
        .fire_we(bank_we[b] && bank_line[b] == LW'(l)), .fire_uop(bank_uop[b]),
        .commit_clr(clr_commit), .branch_clr(clr_branch), .mark_last(mark),
        .wb_ev(wb_ev), .vio_req(vio_req), .entry_valid(slot_valid[b][l]), .entry_uop(slot_uop[b][l])
      );
      assign slot_bits[b][l] = {slot_valid[b][l], slot_uop[b][l]};
    end
  end

  // ---- oldest pf_load / pf_store faulting-vaddr tracker (3-level 12b key tournament + 8:1 payload mux) ----
  typedef struct packed {
    logic          v;
    logic [IW-1:0] off;
    logic [2:0]    src;
  } trap_key_t;

  function automatic trap_key_t pick_older_trap(input trap_key_t a, input trap_key_t b);
    if (!a.v)                return b;
    else if (!b.v)           return a;
    else if (b.off <= a.off) return b; // higher port (STA > LD > cur) wins ties (e.g. AMO pf_store over pf_load)
    else                     return a;
  endfunction

  logic [7:0]          trap_win_oh;
  logic [IW-1:0]       trap_cand_idx [8], trap_win_idx;
  logic [ROB_XLEN-1:0] trap_cand_val [8], trap_win_val;
  logic                trap_win_v;

  always_comb begin
    trap_key_t k0 [8];
    trap_key_t k1 [4];
    trap_key_t k2 [2];
    /* verilator lint_off UNUSEDSIGNAL */
    trap_key_t win;
    /* verilator lint_on UNUSEDSIGNAL */

    for (int k = 0; k < 8; k++) begin
      k0[k]            = '0;
      trap_cand_idx[k] = '0;
      trap_cand_val[k] = '0;
    end
    k0[0].v          = trap_v_q && !(recover && ((trap_idx_q - head_w) > br_off));
    k0[0].off        = trap_idx_q - head_w;
    k0[0].src        = 3'd0;
    trap_cand_idx[0] = trap_idx_q;
    trap_cand_val[0] = trap_val_q;

    for (int k = 0; k < LSU_LOAD_WB_WIDTH; k++) begin
      logic [IW-1:0] off_p;
      off_p = wb_ev[ROB_WB_LD_BASE + k].rob_idx - head_w;
      k0[1 + k].v          = wb_ev[ROB_WB_LD_BASE + k].valid &&
                             (wb_ev[ROB_WB_LD_BASE + k].pf_load || wb_ev[ROB_WB_LD_BASE + k].pf_store) &&
                             (!recover || (off_p <= br_off));
      k0[1 + k].off        = off_p;
      k0[1 + k].src        = 3'(1 + k);
      trap_cand_idx[1 + k] = wb_ev[ROB_WB_LD_BASE + k].rob_idx;
      trap_cand_val[1 + k] = wb[ROB_WB_LD_BASE + k].result;
    end
    for (int k = 0; k < LSU_STA_COUNT; k++) begin
      logic [IW-1:0] off_p;
      off_p = wb_ev[ROB_WB_STA_BASE + k].rob_idx - head_w;
      k0[1 + LSU_LOAD_WB_WIDTH + k].v          =
        wb_ev[ROB_WB_STA_BASE + k].valid &&
        (wb_ev[ROB_WB_STA_BASE + k].pf_load || wb_ev[ROB_WB_STA_BASE + k].pf_store) &&
        (!recover || (off_p <= br_off));
      k0[1 + LSU_LOAD_WB_WIDTH + k].off        = off_p;
      k0[1 + LSU_LOAD_WB_WIDTH + k].src        = 3'(1 + LSU_LOAD_WB_WIDTH + k);
      trap_cand_idx[1 + LSU_LOAD_WB_WIDTH + k] = wb_ev[ROB_WB_STA_BASE + k].rob_idx;
      trap_cand_val[1 + LSU_LOAD_WB_WIDTH + k] = wb[ROB_WB_STA_BASE + k].result;
    end

    for (int k = 0; k < 4; k++) k1[k] = pick_older_trap(k0[2*k], k0[2*k + 1]);
    for (int k = 0; k < 2; k++) k2[k] = pick_older_trap(k1[2*k], k1[2*k + 1]);
    win        = pick_older_trap(k2[0], k2[1]);
    trap_win_v = win.v;
    for (int k = 0; k < 8; k++) trap_win_oh[k] = (win.src == 3'(k));
  end

  ttg_onehot_mux #(.N(8), .W(IW))       u_trap_idx_mux (.sel(trap_win_oh), .data(trap_cand_idx), .out(trap_win_idx));
  ttg_onehot_mux #(.N(8), .W(ROB_XLEN)) u_trap_val_mux (.sel(trap_win_oh), .data(trap_cand_val), .out(trap_win_val));

  always_comb begin
    if (flush_w || !trap_win_v) begin
      trap_v_d   = 1'b0;
      trap_idx_d = '0;
      trap_val_d = '0;
    end else begin
      trap_v_d   = 1'b1;
      trap_idx_d = trap_win_idx;
      trap_val_d = trap_win_val;
    end
  end

  // ---- trap / flush of the single-retired head ----
  rob_trap_ctrl u_trap (
    .single_commit(single_commit), .interrupt_fire(interrupt_fire),
    .single_uop(w_uop[0]), .ftq_resp_pc(ftq_resp_pc),
    .oldest_trap_val((trap_v_q && (trap_idx_q == head_w)) ? trap_val_q : '0),
    .head_inst_word(head_inst_word),
    .flush(flush_w), .exception(bcast_exception), .mret(bcast_mret), .sret(bcast_sret), .ecall(bcast_ecall),
    .fence(bcast_fence), .fence_i(bcast_fence_i),
    .page_fault_inst(bcast_page_fault_inst), .page_fault_load(bcast_page_fault_load),
    .page_fault_store(bcast_page_fault_store), .illegal_inst(bcast_illegal_inst), .breakpoint(bcast_breakpoint),
    .flush_self(bcast_flush_self),
    .rob2csr_commit(rob2csr_commit), .trap_val(bcast_trap_val), .pc(bcast_pc)
  );
  assign bcast_flush            = flush_w;
  assign bcast_interrupt        = interrupt_fire;
  assign rob2csr_interrupt_resp = interrupt_fire;

  // ---- next state (Rob::seq): flush > recovery > commit + enqueue.  commit_valid is a thermometer (a prefix), so the
  // committed count selects among precomputed head+j / (count+m_fire)-j candidates (no adder after commit_valid!) ----
  logic [NB:0] n_oh;
  logic [IW:0] tail_norm, tail_rec;
  logic [IW:0] head_cand [NB+1];
  logic [IW:0] head_sel;

  assign tail_norm = tail_tag_q + (IW+1)'(m_fire);
  assign tail_rec  = head_tag_q + keep + (IW+1)'(m_fire);
  for (genvar j = 0; j <= NB; j++) begin : g_next_cand
    assign head_cand[j] = head_tag_q + (IW+1)'(j);   // the flag flips when the head wraps
  end

  always_comb begin
    n_oh[0] = !commit_valid[0];
    for (int j = 1; j < NB; j++) n_oh[j] = commit_valid[j-1] & !commit_valid[j];
    n_oh[NB] = commit_valid[NB-1];
  end

  ttg_onehot_mux #(.N(NB + 1), .W(IW + 1)) u_head_sel (.sel(n_oh), .data(head_cand), .out(head_sel));

  always_comb begin
    if (flush_w) begin
      head_tag_d = '0;
      tail_tag_d = '0;
    end else begin
      head_tag_d = head_sel;
      tail_tag_d = recover ? tail_rec : tail_norm;
    end
  end

  // precompute each bank's next one-hot line directly from head_d (eliminates use_next_q fanout on read path)
  logic [NL-1:0] rd_onehot_d [NB];
  always_comb begin
    logic [LW-1:0] hl_d, nl_d;
    hl_d = head_d[IW-1:BW];
    nl_d = hl_d + LW'(1);
    for (int b = 0; b < NB; b++) begin
      logic [LW-1:0] bl_d;
      bl_d = (head_d[BW-1:0] > BW'(b)) ? nl_d : hl_d;
      for (int l = 0; l < NL; l++) rd_onehot_d[b][l] = (bl_d == LW'(l));
    end
  end

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      head_tag_q <= '0;
      tail_tag_q <= '0;
      prev_ctl_q <= '0;
      prev_blk_q <= '0;
      for (int b = 0; b < NB; b++) rd_onehot_q[b] <= NL'(1);
      hb_oh_q    <= NB'(1);
      trap_v_q          <= 1'b0;
      trap_idx_q        <= '0;
      trap_val_q        <= '0;
      head_inst_valid_q <= 1'b0;
    end else begin
      prev_ctl_q        <= ctl_c;
      prev_blk_q        <= blk_c;
      head_tag_q        <= head_tag_d;
      tail_tag_q        <= tail_tag_d;
      for (int b = 0; b < NB; b++) rd_onehot_q[b] <= rd_onehot_d[b];
      for (int b = 0; b < NB; b++) hb_oh_q[b] <= head_d[BW-1:0] == BW'(b);
      trap_v_q          <= trap_v_d;
      trap_idx_q        <= trap_idx_d;
      trap_val_q        <= trap_val_d;
      head_inst_valid_q <= nonempty && !flush_w && !(|commit_valid);
    end
  end

`ifndef SYNTHESIS
  for (genvar b = 0; b < NB; b++) begin : g_sva_rd
    assert property (@(posedge clk) disable iff (!rst_n)
      rd_onehot_q[b] == (NL'(1) << (head_w[IW-1:BW] + LW'({1'b0, head_w[BW-1:0]} > (BW + 1)'(b)))));
  end
`endif

  // lint sink (Verilator ignores unused_* names): w_valid is the stored valid bit of the window slots; the window
  // position (w_in) is what the logic uses
  logic unused_ok;
  always_comb begin
    unused_ok = ^w_valid;
    for (int i = 0; i < NB; i++) unused_ok = unused_ok ^ (^dis_trap_val[i][ROB_XLEN-1:32]);
  end

endmodule

`default_nettype wire
