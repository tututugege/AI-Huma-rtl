// Full-module cycle-exact equivalence testbench: new rtl/backend/ren (rtl/ren-0cyc) vs. main (8bd7caf) ref_ren.
// Exercises:
//   - Directed edge cases: INT+FP free-list drain to 0 + same-cycle reclaim write bypass (mod-256 & mod-96 wrap),
//     partial-fire mid-move-elimination chain (u_elim_suf[1..7]), x0/f0/AMO(areg=32)/3-src FMA, exact ckpt hit
//     (0-cycle walk), ckpt hit + partial walk, ckpt miss + full walk, flush+commit+interrupt, back-to-back recovery.
//   - Randomized ROB-consistent adversarial stress (default 200,000 cycles) with periodic drain/refill bursts,
//     random dis2ren_ready backpressure, sparse dec2ren_valid holes, exceptions, interrupts, mispredicts & resets.
`default_nettype none
module eq_top
  import ttg_cfg_pkg::*;
  import ren_pkg::*;
#(
  parameter int NVEC = 200000
) ();

  localparam int N = DECODE_WIDTH;
  localparam int C = COMMIT_WIDTH;

  logic clk = 1'b0;
  longint unsigned rs = 64'h243f6a8885a308d3;
  function automatic longint unsigned rnd();
    rs ^= rs << 13; rs ^= rs >> 7; rs ^= rs << 17;
    return rs;
  endfunction

  // ---- Shared stimulus inputs ----
  logic                        rst_n;
  logic [N-1:0]                dec2ren_valid;
  ren_inst_t                   dec2ren_uop [N];
  logic                        dec_bcast_mispred;
  logic [ROB_IDX_WIDTH-1:0]    dec_bcast_redirect_rob_idx;
  logic                        dis2ren_ready;
  logic                        rob_bcast_flush;
  logic                        rob_bcast_interrupt;
  logic [C-1:0]                rob_commit_valid;
  logic [dis_pkg::INST_TYPE_W-1:0] rob_commit_uop_type [C];
  logic [C-1:0]                rob_commit_uop_page_fault_inst;
  logic [C-1:0]                rob_commit_uop_page_fault_load;
  logic [C-1:0]                rob_commit_uop_page_fault_store;
  logic [C-1:0]                rob_commit_uop_illegal_inst;

  // ---- Outputs: new vs ref ----
  logic                        ready_new, ready_ref;
  logic                        walk_new,  walk_ref;
  logic [PRF_IDX_WIDTH-1:0]    cpreg_new [C], cpreg_ref [C];
  logic [N-1:0]                valid_new, valid_ref;
  ren_out_uop_t                uop_new [N], uop_ref [N];

  ren u_new (
    .clk, .rst_n,
    .dec2ren_valid, .dec2ren_uop,
    .dec_bcast_mispred, .dec_bcast_redirect_rob_idx,
    .dis2ren_ready, .rob_bcast_flush, .rob_bcast_interrupt,
    .rob_commit_valid, .rob_commit_uop_type,
    .rob_commit_uop_page_fault_inst, .rob_commit_uop_page_fault_load,
    .rob_commit_uop_page_fault_store, .rob_commit_uop_illegal_inst,
    .ren2dec_ready(ready_new), .ren2rob_walking(walk_new),
    .ren_commit_dest_preg(cpreg_new),
    .ren2dis_valid(valid_new), .ren2dis_uop(uop_new)
  );

  ref_ren u_ref (
    .clk, .rst_n,
    .dec2ren_valid, .dec2ren_uop,
    .dec_bcast_mispred, .dec_bcast_redirect_rob_idx,
    .dis2ren_ready, .rob_bcast_flush, .rob_bcast_interrupt,
    .rob_commit_valid, .rob_commit_uop_type,
    .rob_commit_uop_page_fault_inst, .rob_commit_uop_page_fault_load,
    .rob_commit_uop_page_fault_store, .rob_commit_uop_illegal_inst,
    .ren2dec_ready(ready_ref), .ren2rob_walking(walk_ref),
    .ren_commit_dest_preg(cpreg_ref),
    .ren2dis_valid(valid_ref), .ren2dis_uop(uop_ref)
  );

  // ---- Shadow ROB model to drive architecturally legal commits & mispredict ROB indices ----
  logic [ROB_IDX_WIDTH-1:0] rob_head, rob_tail;
  int                       rob_used;
  logic                     rob_is_br  [ROB_NUM];
  logic [dis_pkg::INST_TYPE_W-1:0] rob_itype [ROB_NUM];
  logic                     rob_pf_i   [ROB_NUM];
  logic                     rob_ill    [ROB_NUM];

  // ---- Coverage & error counters ----
  int nvec = 0, nerr = 0;
  int cov_fire_full = 0, cov_partial_fire = 0, cov_elim_partial = 0;
  int cov_fl_low_int = 0, cov_fl_low_fp = 0, cov_fl_byp_int = 0, cov_fl_byp_fp = 0;
  int cov_mispred = 0, cov_walk = 0, cov_flush = 0, cov_exc = 0, cov_int = 0;
  int cov_amo32 = 0, cov_f0 = 0, cov_x0 = 0;

  function automatic ren_inst_t mk_inst(
    input bit is_move, input bit is_fp, input bit is_br, input bit is_amo32,
    input bit dest_en, input areg_t rd, input areg_t rs1, input areg_t rs2, input areg_t rs3,
    input bit exc
  );
    ren_inst_t u;
    u = '0;
    u.diag_val     = {32'h0, 32'(nvec)};
    u.dest_en      = dest_en;
    u.dest_fp      = is_fp;
    u.dest_areg    = is_amo32 ? areg_t'(ARF_NUM) : rd;
    u.src1_en      = 1'b1;
    u.src1_fp      = is_fp;
    u.src1_areg    = rs1;
    u.src2_en      = !is_move;
    u.src2_fp      = is_fp;
    u.src2_areg    = rs2;
    u.src3_en      = is_fp;
    u.src3_areg    = rs3;
    if (is_move) begin
      u.inst_type   = dis_pkg::INST_ADD;
      u.src2_is_imm = 1'b1;
      u.is_word     = 1'b0;
      u.func3       = 3'd0;
      u.imm         = 32'd0;
      u.src1_is_pc  = 1'b0;
    end else if (is_br) begin
      u.inst_type   = dis_pkg::INST_BR;
    end else if (is_amo32) begin
      u.inst_type   = dis_pkg::INST_AMO;
      u.is_atomic   = 1'b1;
    end else begin
      u.inst_type   = dis_pkg::INST_ADD;
      u.src2_is_imm = 1'b0;
    end
    u.illegal_inst = exc;
    return u;
  endfunction

  // ---- Output checker on negedge (combinational outputs settled) ----
  task automatic check_outputs();
    if (!rst_n || nvec <= 4) return;

    if (ready_new !== ready_ref) begin
      nerr++;
      if (nerr <= 10) $display("MISMATCH cyc=%0d ren2dec_ready new=%b ref=%b", nvec, ready_new, ready_ref);
    end
    if (walk_new !== walk_ref) begin
      nerr++;
      if (nerr <= 10) $display("MISMATCH cyc=%0d ren2rob_walking new=%b ref=%b", nvec, walk_new, walk_ref);
    end
    if (valid_new !== valid_ref) begin
      nerr++;
      if (nerr <= 10) $display("MISMATCH cyc=%0d ren2dis_valid new=%b ref=%b", nvec, valid_new, valid_ref);
    end
    for (int i = 0; i < N; i++) begin
      if (valid_ref[i] && (uop_new[i] !== uop_ref[i])) begin
        nerr++;
        if (nerr <= 10) begin
          $display("MISMATCH cyc=%0d lane=%0d ren2dis_uop dest=%0d/%0d s1=%0d/%0d s2=%0d/%0d s3=%0d/%0d elim=%b/%b",
                   nvec, i,
                   uop_new[i].dest_preg, uop_ref[i].dest_preg,
                   uop_new[i].src1_preg, uop_ref[i].src1_preg,
                   uop_new[i].src2_preg, uop_ref[i].src2_preg,
                   uop_new[i].src3_preg, uop_ref[i].src3_preg,
                   uop_new[i].me_elim,   uop_ref[i].me_elim);
        end
      end
    end
    for (int k = 0; k < C; k++) begin
      if (rob_commit_valid[k] && (cpreg_new[k] !== cpreg_ref[k])) begin
        nerr++;
        if (nerr <= 10) $display("MISMATCH cyc=%0d commit_dest_preg[%0d] new=%0d ref=%0d",
                                 nvec, k, cpreg_new[k], cpreg_ref[k]);
      end
    end
  endtask

  // ---- Advance shadow ROB to match the posedge that just happened ----
  task automatic step_shadow_rob();
    if (!rst_n || rob_bcast_flush) begin
      rob_head = '0;
      rob_tail = '0;
      rob_used = 0;
      return;
    end
    if (dec_bcast_mispred) begin
      logic [ROB_IDX_WIDTH-1:0] diff;
      int age;
      diff = dec_bcast_redirect_rob_idx - rob_head;
      age = int'(diff);
      rob_used = age + 1;
      rob_tail = rob_head + ROB_IDX_WIDTH'(rob_used);
      return;
    end
    // Commit retired entries
    for (int k = 0; k < C; k++) begin
      if (rob_commit_valid[k]) begin
        rob_head = rob_head + ROB_IDX_WIDTH'(1);
        rob_used--;
      end
    end
    // Push newly fired entries (only when not walking)
    if (!walk_ref && dis2ren_ready) begin
      int fired;
      fired = 0;
      for (int i = 0; i < N; i++) begin
        if (valid_ref[i]) begin
          rob_is_br[rob_tail] = (uop_ref[i].inst_type == dis_pkg::INST_BR) ||
                                (uop_ref[i].inst_type == dis_pkg::INST_JALR);
          rob_itype[rob_tail] = uop_ref[i].inst_type;
          rob_pf_i[rob_tail]  = uop_ref[i].page_fault_inst;
          rob_ill[rob_tail]   = uop_ref[i].illegal_inst;
          rob_tail = rob_tail + ROB_IDX_WIDTH'(1);
          rob_used++;
          fired++;
        end
      end
      if (fired == N) cov_fire_full++;
      else if (fired > 0 && (valid_ref != u_ref.u_core.inst_valid)) begin
        cov_partial_fire++;
        if (|(u_ref.u_core.elim & ~valid_ref)) cov_elim_partial++;
      end
    end
    // Coverage probes on internal ref free_count / reclaim activity
    if (int'(u_ref.u_core.free_count) < N) begin
      cov_fl_low_int++;
      if (|u_ref.u_core.free_q) cov_fl_byp_int++;
    end
    if (int'(u_ref.u_core.u_fp.free_count) < N) begin
      cov_fl_low_fp++;
      if (|u_ref.u_core.reclaim_fp) cov_fl_byp_fp++;
    end
    if (walk_ref) cov_walk++;
  endtask

  // ---- Drive next-cycle stimulus ----
  task automatic drive_next_stimulus();
    longint unsigned m;
    int phase;
    int max_cmt, n_cmt;
    bit drain_mode, fp_heavy, move_heavy;

    m = rnd();
    // Phase 0..799: directed stress (FP drain + wrap, INT drain + move-elim partial fire, ckpt hit/miss/walk, flush)
    // Phase 800..NVEC: randomized stress with periodic drain/refill windows
    phase = nvec;

    // Default idle controls
    dec_bcast_mispred          = 1'b0;
    dec_bcast_redirect_rob_idx = '0;
    rob_bcast_flush            = 1'b0;
    rob_bcast_interrupt        = 1'b0;
    rob_commit_valid           = '0;
    rob_commit_uop_page_fault_inst  = '0;
    rob_commit_uop_page_fault_load  = '0;
    rob_commit_uop_page_fault_store = '0;
    rob_commit_uop_illegal_inst     = '0;
    for (int k = 0; k < C; k++) rob_commit_uop_type[k] = dis_pkg::INST_ADD;

    if (phase < 4) begin
      rst_n = 1'b0;
      dis2ren_ready = 1'b1;
      dec2ren_valid = '0;
      for (int i = 0; i < N; i++) dec2ren_uop[i] = '0;
      return;
    end

    // Occasional random reset in random phase
    if (phase >= 800 && (m[13:0] == 14'd0)) begin
      rst_n = 1'b0;
      dis2ren_ready = 1'b1;
      dec2ren_valid = '0;
      for (int i = 0; i < N; i++) dec2ren_uop[i] = '0;
      return;
    end
    rst_n = 1'b1;

    // ---- Directed Phase A (cyc 4..99): drain FP free list to 0, wrap mod 96, reclaim while empty ----
    if (phase < 100) begin
      dis2ren_ready = (phase % 7 != 0);
      if (ready_ref) begin
        dec2ren_valid = 8'hFF;
        for (int i = 0; i < N; i++) begin
          areg_t rd, rs1, rs2, rs3;
          rd  = areg_t'((phase + i) % 32); // includes f0!
          rs1 = areg_t'((phase + i + 31) % 32);
          rs2 = areg_t'((phase + i + 1) % 32);
          rs3 = areg_t'((phase + i + 2) % 32);
          if (rd == 0) cov_f0++;
          dec2ren_uop[i] = mk_inst(1'b0, 1'b1, 1'b0, 1'b0, 1'b1, rd, rs1, rs2, rs3, 1'b0);
        end
      end
      // Start committing once FP free list is exhausted (phase >= 18) with small counts 1..4 to hit bypass!
      if (!walk_ref && phase >= 18 && rob_used > 0) begin
        n_cmt = (phase % 5);
        if (n_cmt > rob_used) n_cmt = rob_used;
        for (int k = 0; k < n_cmt; k++) begin
          rob_commit_valid[k]    = 1'b1;
          rob_commit_uop_type[k] = rob_itype[ROB_IDX_WIDTH'(rob_head + ROB_IDX_WIDTH'(k))];
        end
      end
      return;
    end

    // ---- Directed Phase B (cyc 100..260): flush, then drain INT free list + 8-lane move chains + partial fire ----
    if (phase == 100) begin
      rob_bcast_flush = 1'b1;
      cov_flush++;
      dis2ren_ready = 1'b0;
      return;
    end
    if (phase < 260) begin
      dis2ren_ready = (phase % 9 != 0);
      if (ready_ref) begin
        dec2ren_valid = 8'hFF;
        if (phase >= 125 && (phase % 2 == 0)) begin
          // Dense 8-lane dependent move-elimination chain + FP mix so partial fire hits mid-chain!
          for (int i = 0; i < N; i++) begin
            if (i == 0) begin
              dec2ren_uop[i] = mk_inst(1'b0, 1'b0, 1'b0, 1'b0, 1'b1, 6'd1, 6'd2, 6'd3, 6'd0, 1'b0);
            end else begin
              dec2ren_uop[i] = mk_inst(1'b1, 1'b0, 1'b0, 1'b0, 1'b1, areg_t'(i + 1), areg_t'(i), 6'd0, 6'd0, 1'b0);
            end
          end
        end else begin
          for (int i = 0; i < N; i++) begin
            bit is_amo = (i == 3 && (phase % 4 == 0));
            bit is_x0  = (i == 7 && (phase % 3 == 0));
            areg_t rd  = is_x0 ? 6'd0 : areg_t'(1 + ((phase * 3 + i) % 31));
            if (is_amo) cov_amo32++;
            if (is_x0)  cov_x0++;
            dec2ren_uop[i] = mk_inst(1'b0, 1'b0, (i == 5), is_amo, !is_x0, rd, areg_t'((i + 1) % 32), areg_t'((i + 2) % 32), 6'd0, 1'b0);
          end
        end
      end
      // Commit slowly after INT free list drains (phase >= 145) to trigger INT empty + write bypass + partial fire
      if (!walk_ref && phase >= 145 && rob_used > 0) begin
        n_cmt = ((phase % 4) == 0) ? 3 : ((phase % 4) == 2 ? 1 : 0);
        if (n_cmt > rob_used) n_cmt = rob_used;
        for (int k = 0; k < n_cmt; k++) begin
          rob_commit_valid[k]    = 1'b1;
          rob_commit_uop_type[k] = rob_itype[ROB_IDX_WIDTH'(rob_head + ROB_IDX_WIDTH'(k))];
        end
      end
      return;
    end

    // ---- Directed Phase C (cyc 260..320): mispredict -> ckpt hit / miss / walk + back-to-back flush ----
    if (phase == 260 && rob_used > 10 && !walk_ref) begin
      dec_bcast_mispred          = 1'b1;
      dec_bcast_redirect_rob_idx = rob_head + ROB_IDX_WIDTH'(rob_used / 2);
      cov_mispred++;
      dis2ren_ready = 1'b1;
      return;
    end
    if (phase == 280 && rob_used > 4 && !walk_ref) begin
      dec_bcast_mispred          = 1'b1;
      dec_bcast_redirect_rob_idx = rob_head + ROB_IDX_WIDTH'(rob_used - 1);
      cov_mispred++;
      dis2ren_ready = 1'b0;
      return;
    end
    if (phase == 300) begin
      // Simultaneous flush + commit + interrupt
      rob_bcast_flush     = 1'b1;
      rob_bcast_interrupt = 1'b1;
      cov_flush++;
      cov_int++;
      if (!walk_ref && rob_used > 0) begin
        n_cmt = (rob_used < 4) ? rob_used : 4;
        for (int k = 0; k < n_cmt; k++) rob_commit_valid[k] = 1'b1;
      end
      dis2ren_ready = 1'b1;
      return;
    end

    // ---- Randomized ROB-consistent adversarial phase ----
    drain_mode = ((phase / 128) % 3 == 0);   // 1/3 of time: low commit to drain INT/FP free lists & RenLog
    fp_heavy   = ((phase / 64)  % 2 == 1);
    move_heavy = ((phase / 96)  % 2 == 1);

    dis2ren_ready = (m[2:0] != 3'd0);        // 87.5% ready, 12.5% backpressure stalls

    // 1) Decide recovery (flush or mispred) — note in real CPU commit==0 during mispred
    if (m[10:4] == 7'd0) begin
      rob_bcast_flush     = 1'b1;
      rob_bcast_interrupt = m[11];
      cov_flush++;
      if (m[11]) cov_int++;
      // Allow simultaneous commit + flush (exception/trap commit) when not walking
      if (!walk_ref && rob_used > 0 && m[12]) begin
        max_cmt = (rob_used < C) ? rob_used : C;
        n_cmt   = 1 + int'(rnd() % 64'(max_cmt));
        for (int k = 0; k < n_cmt; k++) begin
          rob_commit_valid[k]    = 1'b1;
          rob_commit_uop_type[k] = rob_itype[ROB_IDX_WIDTH'(rob_head + ROB_IDX_WIDTH'(k))];
          if (k == n_cmt - 1 && m[13]) begin
            rob_commit_uop_illegal_inst[k] = 1'b1;
            cov_exc++;
          end
        end
      end
    end else if (!walk_ref && rob_used > 0 && (m[19:14] == 6'd0)) begin
      // Mispredict to a random live in-flight ROB entry (covers exact ckpt hit, partial walk, and full walk!)
      int off;
      off = int'(rnd() % 64'(rob_used));
      dec_bcast_mispred          = 1'b1;
      dec_bcast_redirect_rob_idx = rob_head + ROB_IDX_WIDTH'(off);
      cov_mispred++;
    end else if (!walk_ref && rob_used > 0) begin
      // Normal commit (slow during drain_mode to exhaust free lists and force partial fire + write bypass)
      max_cmt = (rob_used < C) ? rob_used : C;
      if (drain_mode) begin
        n_cmt = (m[22:20] == 3'd0) ? int'(rnd() % 64'(max_cmt + 1)) : ((m[23]) ? 1 : 0);
      end else begin
        n_cmt = int'(rnd() % 64'(max_cmt + 1));
      end
      for (int k = 0; k < n_cmt; k++) begin
        logic [ROB_IDX_WIDTH-1:0] ridx;
        ridx = rob_head + ROB_IDX_WIDTH'(k);
        rob_commit_valid[k]    = 1'b1;
        rob_commit_uop_type[k] = rob_itype[ridx];
        // Inject occasional exception (PF / illegal / ECALL)
        if ((rnd() & 64'h3F) == 64'd0) begin
          case (rnd() & 64'd3)
            64'd0: rob_commit_uop_page_fault_inst[k]  = 1'b1;
            64'd1: rob_commit_uop_page_fault_load[k]  = 1'b1;
            64'd2: rob_commit_uop_page_fault_store[k] = 1'b1;
            default: rob_commit_uop_illegal_inst[k]   = 1'b1;
          endcase
          cov_exc++;
        end
      end
    end

    // 2) Drive next decode group whenever ready_ref (or randomly change when not ready to test hold)
    if (ready_ref || (m[24])) begin
      logic [N-1:0] vmask;
      longint unsigned r0;
      r0 = rnd();
      // Mix full 8-wide groups, partial prefixes, and sparse holes
      case (r0[2:0])
        3'd0:    vmask = '0;
        3'd1:    vmask = r0[10:3];
        default: vmask = 8'hFF;
      endcase
      dec2ren_valid = vmask;
      for (int i = 0; i < N; i++) begin
        longint unsigned ri;
        bit is_fp, is_mv, is_br, is_amo, den;
        areg_t rd, rs1, rs2, rs3;
        ri     = rnd();
        is_fp  = fp_heavy ? (ri[1:0] != 2'd0) : (ri[2:0] == 3'd0);
        is_mv  = !is_fp && (move_heavy ? (ri[4:3] != 2'd0) : (ri[5:3] == 3'd0));
        is_br  = !is_fp && !is_mv && (ri[8:6] == 3'd0);
        is_amo = !is_fp && !is_mv && !is_br && (ri[12:9] == 4'd0);
        // Pick small register pool in move_heavy mode to maximize intra-group RAW/WAW chains!
        if (is_fp) begin
          den = (ri[15:13] != 3'd0);
          rd  = areg_t'(ri[20:16]); // 0..31 (f0 is real!)
          rs1 = areg_t'(ri[25:21]);
          rs2 = areg_t'(ri[30:26]);
          rs3 = areg_t'(ri[35:31]);
          if (den && rd == 0) cov_f0++;
        end else if (is_mv) begin
          den = 1'b1;
          rd  = areg_t'(1 + (int'(ri[19:16]) % 7));
          rs1 = areg_t'(1 + (int'(ri[23:20]) % 7));
          rs2 = 6'd0;
          rs3 = 6'd0;
        end else if (is_amo) begin
          den = 1'b1;
          rd  = areg_t'(ARF_NUM);
          rs1 = areg_t'(ri[20:16]);
          rs2 = areg_t'(ri[25:21]);
          rs3 = 6'd0;
          cov_amo32++;
        end else begin
          rd  = areg_t'(ri[20:16]);
          den = (rd != 6'd0) && (ri[15:13] != 3'd0);
          rs1 = areg_t'(ri[25:21]);
          rs2 = areg_t'(ri[30:26]);
          rs3 = 6'd0;
          if (rd == 0) cov_x0++;
        end
        dec2ren_uop[i] = mk_inst(is_mv, is_fp, is_br, is_amo, den, rd, rs1, rs2, rs3, 1'b0);
      end
    end
  endtask

  initial begin
    rst_n = 1'b0;
    dec2ren_valid = '0;
    dec_bcast_mispred = 1'b0;
    dec_bcast_redirect_rob_idx = '0;
    dis2ren_ready = 1'b1;
    rob_bcast_flush = 1'b0;
    rob_bcast_interrupt = 1'b0;
    rob_commit_valid = '0;
    rob_commit_uop_page_fault_inst  = '0;
    rob_commit_uop_page_fault_load  = '0;
    rob_commit_uop_page_fault_store = '0;
    rob_commit_uop_illegal_inst     = '0;
    for (int i = 0; i < N; i++) dec2ren_uop[i] = '0;
    for (int k = 0; k < C; k++) rob_commit_uop_type[k] = dis_pkg::INST_ADD;
    rob_head = '0; rob_tail = '0; rob_used = 0;
    for (int r = 0; r < ROB_NUM; r++) begin
      rob_is_br[r] = 1'b0; rob_itype[r] = dis_pkg::INST_ADD; rob_pf_i[r] = 1'b0; rob_ill[r] = 1'b0;
    end

    for (int cyc = 0; cyc < NVEC; cyc++) begin
      nvec = cyc;
      #1;
      check_outputs();
      if (nerr >= 10) break;
      step_shadow_rob();
      #1 clk = 1'b1;
      #1 clk = 1'b0;
      drive_next_stimulus();
    end

    $display("COV cycles=%0d full_fire=%0d partial_fire=%0d elim_partial=%0d fl_low_int=%0d fl_byp_int=%0d fl_low_fp=%0d fl_byp_fp=%0d mispred=%0d walk=%0d flush=%0d exc=%0d intr=%0d amo32=%0d f0=%0d x0=%0d",
             nvec + 1, cov_fire_full, cov_partial_fire, cov_elim_partial,
             cov_fl_low_int, cov_fl_byp_int, cov_fl_low_fp, cov_fl_byp_fp,
             cov_mispred, cov_walk, cov_flush, cov_exc, cov_int, cov_amo32, cov_f0, cov_x0);

    if (nerr == 0) begin
      $display("PASS ren_0cyc_eq: %0d cycles, 0 mismatches", nvec + 1);
      $finish;
    end else begin
      $display("FAIL ren_0cyc_eq: %0d mismatches (stopped at cyc %0d)", nerr, nvec);
      $fatal(1, "ren_0cyc_eq FAILED");
    end
  end
endmodule
`default_nettype wire
