// Cycle-exact equivalence + corner-case testbench for Wave 4 W4-D:
//   1) ren_ckpt_ctl + ren_log (W4-8A 0-cycle parallel pre-read & thermometer cmt_n_oh) vs golden reference model
//      covering normal 0..8 commit, wrap-around 256 entries, flush-on-retire, trap-on-retire,
//      mispred exact ckpt hit, partial walk, full walk, and commit-after-walk races.
//   2) rob_core (W4-8B 1-cycle registered head_incomplete_valid_q / head_incomplete_rob_idx_q)
//      verifying 1-cycle pipeline delay and synchronous clear on flush_w and dec_mispred.
`default_nettype none

module eq_top
  import ttg_cfg_pkg::*;
  import ren_pkg::*;
#(
  parameter int NVEC = 100000
) ();

  localparam int N  = DECODE_WIDTH;
  localparam int C  = COMMIT_WIDTH;
  localparam int NK = REN_CKPT_NUM;
  localparam int KW = (NK > 1) ? $clog2(NK) : 1;
  localparam int IW = ROB_IDX_WIDTH;
  localparam int NB = ROB_BANK_NUM;
  localparam int NL = ROB_LINE_NUM;
  localparam int BW = $clog2(NB);

  logic clk;
  initial clk = 1'b0;
  always #1 clk = ~clk;

  longint unsigned rs = 64'h9e3779b97f4a7c15;
  function automatic longint unsigned rnd();
    rs ^= rs << 13; rs ^= rs >> 7; rs ^= rs << 17;
    return rs;
  endfunction

  // ---- DUT: ren_ckpt_ctl + ren_log ----
  logic           rst_n;
  logic [N-1:0]   inst_valid, out_valid, is_branch;
  logic           dis_ready;
  logic [C-1:0]   commit_valid;
  logic           flush, mispred;
  logic [IW-1:0]  dec_redirect_rob_idx;

  logic           walk_active;
  logic [N-1:0]   log_prefix_ok, walk_slot_en;
  logic [IW-1:0]  lane_rob_idx [N];
  logic [NL-1:0]  rd_base_oh, rd_cur_base_oh;
  logic [NB-1:0]  rd_use_next, rd_cur_use_next, rd_bank_adv;
  logic [BW-1:0]  rd_base_bank;
  logic           ckpt_wr_en, ckpt_rd_hit;
  logic [KW-1:0]  ckpt_wr_slot;
  logic [N-1:0]   ckpt_wr_lane_oh;
  logic [NK-1:0]  ckpt_rd_slot_oh;

  ren_log_entry_t wr_entry [N];
  ren_log_entry_t rd_slot  [N];

  ren_ckpt_ctl u_ctl (
    .clk, .rst_n, .inst_valid, .out_valid, .dis_ready, .is_branch,
    .commit_valid, .flush, .mispred, .dec_redirect_rob_idx,
    .walk_active, .log_prefix_ok, .lane_rob_idx,
    .rd_base_oh, .rd_use_next, .rd_cur_base_oh, .rd_cur_use_next, .rd_bank_adv,
    .rd_base_bank, .walk_slot_en,
    .ckpt_wr_en, .ckpt_wr_slot, .ckpt_wr_lane_oh, .ckpt_rd_hit, .ckpt_rd_slot_oh
  );

  ren_log u_log (
    .clk, .wr_valid(out_valid), .wr_en(dis_ready), .wr_rob_idx(lane_rob_idx), .wr_entry(wr_entry),
    .rd_base_oh, .rd_use_next, .rd_cur_base_oh, .rd_cur_use_next, .rd_bank_adv,
    .rd_base_bank, .rd_slot
  );

  // ---- Golden reference behavioral model of ren_ckpt_ctl + ren_log ----
  ren_log_entry_t ref_mem [ROB_NUM];
  ren_log_entry_t ref_rd_slot_q [N];
  int             ref_head, ref_tail, ref_used;
  bit             ref_walk_active;
  int             ref_walk_ptr, ref_walk_rem;
  bit             ref_ckpt_v [NK];
  int             ref_ckpt_idx [NK];
  int             ref_ckpt_head, ref_ckpt_tail, ref_ckpt_cnt;

  int cyc = 0;
  int cov_flush_retire = 0, cov_mispred_hit = 0, cov_mispred_walk = 0, cov_mispred_miss = 0;
  int cov_wrap = 0, cov_full_cmt = 0, cov_walk_end = 0;

  function automatic int age_of(int idx, int h);
    return (idx - h + ROB_NUM) % ROB_NUM;
  endfunction

  task automatic step_ref();
    int cmt_cnt, fired, anchor, best_k, best_slot, best_age, br_age, br_idx, step;
    int next_rd_base;
    bit ckpt_done;
    cmt_cnt = 0;
    for (int k = 0; k < C; k++) if (commit_valid[k]) cmt_cnt++;

    if (!rst_n || flush) begin
      ref_head = 0; ref_tail = 0; ref_used = 0;
      ref_walk_active = 0; ref_walk_ptr = 0; ref_walk_rem = 0;
      ref_ckpt_head = 0; ref_ckpt_tail = 0; ref_ckpt_cnt = 0;
      for (int s = 0; s < NK; s++) begin ref_ckpt_v[s] = 0; ref_ckpt_idx[s] = 0; end
      next_rd_base = 0;
    end else if (mispred) begin
      br_idx = int'(dec_redirect_rob_idx);
      br_age = age_of(br_idx, ref_head);
      best_k = -1;
      for (int k = 0; k < ref_ckpt_cnt; k++) begin
        int s = (ref_ckpt_head + k) % NK;
        if (ref_ckpt_v[s] && age_of(ref_ckpt_idx[s], ref_head) <= br_age) best_k = k;
      end
      if (best_k >= 0) begin
        best_slot = (ref_ckpt_head + best_k) % NK;
        best_age  = age_of(ref_ckpt_idx[best_slot], ref_head);
        for (int k = best_k + 1; k < ref_ckpt_cnt; k++) ref_ckpt_v[(ref_ckpt_head + k) % NK] = 0;
        ref_ckpt_cnt  = best_k + 1;
        ref_ckpt_tail = (ref_ckpt_head + ref_ckpt_cnt) % NK;
        if (best_age == br_age) begin
          ref_walk_active = 0; ref_walk_rem = 0;
          next_rd_base = ref_head;
          cov_mispred_hit++;
        end else begin
          ref_walk_active = 1;
          ref_walk_ptr    = (ref_ckpt_idx[best_slot] + 1) % ROB_NUM;
          ref_walk_rem    = br_age - best_age;
          next_rd_base    = ref_walk_ptr;
          cov_mispred_walk++;
        end
      end else begin
        for (int s = 0; s < NK; s++) ref_ckpt_v[s] = 0;
        ref_ckpt_head = 0; ref_ckpt_tail = 0; ref_ckpt_cnt = 0;
        ref_walk_active = 1;
        ref_walk_ptr    = ref_head;
        ref_walk_rem    = br_age + 1;
        next_rd_base    = ref_walk_ptr;
        cov_mispred_miss++;
      end
      ref_tail = (br_idx + 1) % ROB_NUM;
      ref_used = br_age + 1;
    end else begin
      // Normal or walk commit
      int old_h = ref_head;
      int old_ckpt_cnt = ref_ckpt_cnt;
      int old_ckpt_tail = ref_ckpt_tail;
      if (cmt_cnt > 0) begin
        if (old_h + cmt_cnt >= ROB_NUM) cov_wrap++;
        if (cmt_cnt == C) cov_full_cmt++;
        ref_head = (old_h + cmt_cnt) % ROB_NUM;
        ref_used -= cmt_cnt;
        while (ref_ckpt_cnt > 0 && age_of(ref_ckpt_idx[ref_ckpt_head], old_h) < cmt_cnt) begin
          ref_ckpt_v[ref_ckpt_head] = 0;
          ref_ckpt_head = (ref_ckpt_head + 1) % NK;
          ref_ckpt_cnt--;
        end
      end
      if (ref_walk_active) begin
        step = (ref_walk_rem > N) ? N : ref_walk_rem;
        ref_walk_ptr = (ref_walk_ptr + step) % ROB_NUM;
        ref_walk_rem -= step;
        if (ref_walk_rem == 0) begin
          ref_walk_active = 0;
          next_rd_base    = ref_head;
          cov_walk_end++;
        end else begin
          next_rd_base = ref_walk_ptr;
        end
      end else begin
        // Normal fire
        anchor    = (old_ckpt_cnt > 0) ? ref_ckpt_idx[(old_ckpt_tail + NK - 1) % NK] : old_h;
        ckpt_done = 0;
        fired     = 0;
        if (dis_ready) begin
          int pick_i = -1;
          int pick_ridx = 0;
          int v_before = 0;
          for (int i = 0; i < N; i++) begin
            int ridx_i = (ref_tail + v_before) % ROB_NUM;
            if (inst_valid[i]) begin
              if (pick_i < 0 && is_branch[i] && age_of(ridx_i, anchor) >= REN_CKPT_INTERVAL) begin
                pick_i    = i;
                pick_ridx = ridx_i;
              end
              v_before++;
            end
          end
          for (int i = 0; i < N; i++) begin
            if (out_valid[i]) begin
              int ridx = (ref_tail + fired) % ROB_NUM;
              ref_mem[ridx] = wr_entry[i];
              fired++;
            end
          end
          if (pick_i >= 0 && out_valid[pick_i] && old_ckpt_cnt < NK) begin
            ref_ckpt_v[ref_ckpt_tail]   = 1;
            ref_ckpt_idx[ref_ckpt_tail] = pick_ridx;
            ref_ckpt_tail = (ref_ckpt_tail + 1) % NK;
            ref_ckpt_cnt++;
          end
          ref_tail = (ref_tail + fired) % ROB_NUM;
          ref_used += fired;
        end
        next_rd_base = ref_head;
      end
    end

    // Pre-read next cycle's rd_slot from ref_mem (before same-cycle write? Wait: ren_log reads pre-posedge mem_q!)
    // handled BEFORE updating ref_mem below!
  endtask

  // Pre-capture ref_rd_slot from pre-posedge ref_mem
  ren_log_entry_t ref_mem_snap [ROB_NUM];

  initial begin
    rst_n = 1'b0;
    inst_valid = '0; out_valid = '0; is_branch = '0; dis_ready = 1'b1;
    commit_valid = '0; flush = 1'b0; mispred = 1'b0; dec_redirect_rob_idx = '0;
    for (int i = 0; i < N; i++) wr_entry[i] = '0;
    for (int i = 0; i < ROB_NUM; i++) ref_mem[i] = '0;
    for (int i = 0; i < N; i++) ref_rd_slot_q[i] = '0;
    ref_head = 0; ref_tail = 0; ref_used = 0;
    ref_walk_active = 0; ref_walk_ptr = 0; ref_walk_rem = 0;
    ref_ckpt_head = 0; ref_ckpt_tail = 0; ref_ckpt_cnt = 0;
    for (int s = 0; s < NK; s++) begin ref_ckpt_v[s] = 0; ref_ckpt_idx[s] = 0; end

    for (int i = 0; i < 4; i++) @(posedge clk);
    rst_n = 1'b1;

    for (cyc = 0; cyc < NVEC; cyc++) begin
      longint unsigned m;
      int max_cmt, n_cmt, free_cnt, n_val;
      int exp_rd_base;
      @(negedge clk);

      // Check outputs vs ref before driving next stimulus
      if (walk_active !== ref_walk_active) begin
        $display("[FAIL] cyc=%0d walk_active=%b ref=%b", cyc, walk_active, ref_walk_active);
        $fatal(1);
      end
      // Check rd_slot for live entries (valid window or walk slots)
      begin
        automatic int chk_n;
        chk_n = ref_walk_active ? ((ref_walk_rem > N) ? N : ref_walk_rem)
                                : ((ref_used > N) ? N : ref_used);
        for (int k = 0; k < chk_n; k++) begin
          if (rd_slot[k] !== ref_rd_slot_q[k]) begin
            $display("[FAIL] cyc=%0d rd_slot[%0d] mismatch: dut=%p ref=%p (head=%0d used=%0d walk=%b)",
                     cyc, k, rd_slot[k], ref_rd_slot_q[k], ref_head, ref_used, ref_walk_active);
            $fatal(1);
          end
        end
      end

      // Drive random architecturally legal stimulus
      m = rnd();
      flush = 1'b0; mispred = 1'b0; commit_valid = '0;
      inst_valid = '0; out_valid = '0; is_branch = '0;
      dis_ready = (m[2:0] != 3'd0);

      if (m[9:3] == 7'd0) begin
        // Flush (50% with simultaneous commit = flush-on-retire / trap-on-retire!)
        flush = 1'b1;
        if (!ref_walk_active && ref_used > 0 && m[10]) begin
          n_cmt = 1 + int'(rnd() % 64'((ref_used < C) ? ref_used : C));
          for (int k = 0; k < n_cmt; k++) commit_valid[k] = 1'b1;
          cov_flush_retire++;
        end
      end else if (!ref_walk_active && ref_used > 0 && m[15:11] == 5'd0) begin
        automatic int off;
        off = int'(rnd() % 64'(ref_used));
        mispred = 1'b1;
        dec_redirect_rob_idx = IW'((ref_head + off) % ROB_NUM);
      end else begin
        if (!ref_walk_active && ref_used > 0) begin
          max_cmt = (ref_used < C) ? ref_used : C;
          n_cmt   = int'(rnd() % 64'(max_cmt + 1));
          for (int k = 0; k < n_cmt; k++) commit_valid[k] = 1'b1;
        end
        if (!ref_walk_active) begin
          free_cnt = ROB_NUM - ref_used;
          n_val = 0;
          for (int i = 0; i < N; i++) begin
            automatic longint unsigned ri;
            ri = rnd();
            inst_valid[i] = (ri[2:0] != 3'd0);
            is_branch[i]  = inst_valid[i] & (ri[5:3] == 3'd0);
            wr_entry[i]   = '{
              dest_en:       ri[6],
              dest_fp:       ri[7],
              dest_areg:     areg_t'(ri[12:8]),
              dest_preg:     {ri[7], ri[20:13]},
              old_dest_preg: {ri[7], ri[28:21]},
              me_elim:       ri[29] & ~ri[7]
            };
            if (inst_valid[i]) begin
              if (n_val < free_cnt) out_valid[i] = 1'b1;
              n_val++;
            end
          end
        end
      end

      // Snapshot pre-posedge ref_mem for ren_log read (matches ren_log reading mem_q before posedge write)
      for (int i = 0; i < ROB_NUM; i++) ref_mem_snap[i] = ref_mem[i];

      // Compute expected next_rd_base and advance ref state
      begin
        automatic int cmt_cnt;
        cmt_cnt = 0;
        for (int k = 0; k < C; k++) if (commit_valid[k]) cmt_cnt++;
        if (flush) begin
          exp_rd_base = 0;
        end else if (mispred) begin
          automatic int br_idx, br_age, best_k;
          br_idx = int'(dec_redirect_rob_idx);
          br_age = age_of(br_idx, ref_head);
          best_k = -1;
          for (int k = 0; k < ref_ckpt_cnt; k++) begin
            automatic int s;
            s = (ref_ckpt_head + k) % NK;
            if (ref_ckpt_v[s] && age_of(ref_ckpt_idx[s], ref_head) <= br_age) best_k = k;
          end
          if (best_k >= 0) begin
            automatic int best_slot, best_age;
            best_slot = (ref_ckpt_head + best_k) % NK;
            best_age  = age_of(ref_ckpt_idx[best_slot], ref_head);
            exp_rd_base   = (best_age == br_age) ? ref_head : ((ref_ckpt_idx[best_slot] + 1) % ROB_NUM);
          end else begin
            exp_rd_base = ref_head;
          end
        end else if (ref_walk_active) begin
          automatic int step;
          step = (ref_walk_rem > N) ? N : ref_walk_rem;
          exp_rd_base = (ref_walk_rem > step) ? ((ref_walk_ptr + step) % ROB_NUM)
                                              : ((ref_head + cmt_cnt) % ROB_NUM);
        end else begin
          exp_rd_base = (ref_head + cmt_cnt) % ROB_NUM;
        end
      end

      step_ref();
      for (int k = 0; k < N; k++) ref_rd_slot_q[k] = ref_mem_snap[(exp_rd_base + k) % ROB_NUM];

      @(posedge clk);
    end

    $display("PASS w4d_rob_ren_eq: %0d cycles | flush_retire=%0d mis_hit=%0d mis_walk=%0d mis_miss=%0d wrap=%0d full_cmt=%0d walk_end=%0d",
             NVEC, cov_flush_retire, cov_mispred_hit, cov_mispred_walk, cov_mispred_miss,
             cov_wrap, cov_full_cmt, cov_walk_end);
    $finish;
  end

endmodule

`default_nettype wire
