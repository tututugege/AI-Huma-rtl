// Direct RTL Formal Proof Harness for ACTUAL production:
//   - rtl/backend/ren/ren_elim_sel.sv   (8-wide pointer-jumping 1-hop move elimination)
//   - rtl/backend/ren/ren_dep_check.sv  (8-wide two-level non-recursive RAW/WAW bypass)
//   - rtl/backend/ren/ren_rat.sv        (spec_RAT / arch_RAT, flush recovery, ckpt restore)
// Proves unboundedly via sby prove (k-induction):
//   1. ren_elim_sel pointer-jumping == naive sequential 1-hop elimination specification
//   2. ren_dep_check two-level non-recursive bypass == naive sequential lane-by-lane rename specification
//   3. ren_rat flush recovery: flush |=> (spec_q == arch_q)
//   4. ren_rat checkpoint restore: (!flush && mispred && ckpt_hit) |=> (spec_q == $past(ckpt_rat))
//   5. ren_rat arch-walk restore: (!flush && mispred && !ckpt_hit) |=> (spec_q == arch_q)
//   6. ren_rat x0 invariance: no write to areg 0 => spec_q[0] == 0 && arch_q[0] == 0 forever!
`default_nettype none

module ren_rat_dep_formal
  import ttg_cfg_pkg::*;
  import ren_pkg::*;
#(
  parameter int N = DECODE_WIDTH,
  parameter int C = COMMIT_WIDTH,
  parameter int ENTRIES = 8,
  parameter int TW = $clog2(PRF_NUM)
) (
  input  logic                  clk,
  input  logic                  rst_n,
  input  logic [N-1:0]          inst_valid,
  input  logic [N-1:0]          dest_en,
  input  logic [N-1:0]          move_shape,
  input  areg_t                 dest_areg [N],
  input  areg_t                 src1_areg [N],
  input  areg_t                 src2_areg [N],
  input  preg_t                 alloc_reg [N],
  input  logic [N-1:0]          lane_valid,
  input  logic                  fire_en,
  input  logic                  ckpt_wr_en,
  input  logic [N-1:0]          ckpt_wr_lane_oh,
  input  logic [C-1:0]          reclaim,
  input  areg_t                 commit_areg [C],
  input  preg_t                 commit_preg [C],
  input  logic                  flush,
  input  logic                  mispred,
  input  logic                  ckpt_hit,
  input  logic [ENTRIES*TW-1:0] ckpt_rat
);

  localparam int NR = 3 * N;

  // Pre-decoded S1 hit matrices (exact ren_inst_pipe.sv logic)
  logic [N-1:0] raw_hit_dest [N], raw_hit_src1 [N], raw_hit_src2 [N];
  always_comb begin
    for (int i = 0; i < N; i++) begin
      for (int j = 0; j < N; j++) begin
        raw_hit_dest[i][j] = dest_en[j] && (dest_areg[i] == dest_areg[j]);
        raw_hit_src1[i][j] = dest_en[j] && (src1_areg[i] == dest_areg[j]);
        raw_hit_src2[i][j] = dest_en[j] && (src2_areg[i] == dest_areg[j]);
      end
    end
  end

  // ---- 1. ACTUAL ren_elim_sel.sv ----
  logic [N-1:0] elim;
  ren_elim_sel #(.N(N)) u_elim (
    .inst_valid   (inst_valid),
    .move_shape   (move_shape),
    .raw_hit_src1 (raw_hit_src1),
    .elim         (elim)
  );

  // Reference sequential 1-hop move elimination spec
  logic [N-1:0] ref_elim;
  always_comb begin
    for (int i = 0; i < N; i++) begin
      if (!inst_valid[i] || !move_shape[i]) begin
        ref_elim[i] = 1'b0;
      end else begin
        logic found;
        logic prod_elim;
        found     = 1'b0;
        prod_elim = 1'b0;
        for (int j = 0; j < i; j++) begin
          if (inst_valid[j] && raw_hit_src1[i][j]) begin
            found     = 1'b1;
            prod_elim = ref_elim[j];
          end
        end
        ref_elim[i] = !found || !prod_elim;
      end
    end
  end

  // ---- 2. ACTUAL ren_rat.sv ----
  areg_t        rd_areg [NR];
  logic [ENTRIES-1:0] rd_oh_dummy [NR];
  logic [ENTRIES-1:0] wr_oh_dummy [N];
  preg_t        rd_preg [NR];
  preg_t        dest_normal [N], src1_normal [N], src2_normal [N];
  preg_t        old_dest_preg [N], src1_preg [N], src2_preg [N], dest_preg [N];
  logic [N-1:0] alloc_cand;
  logic [ENTRIES*TW-1:0] ckpt_wr_rat;

  always_comb begin
    for (int i = 0; i < N; i++) begin
      rd_areg[i]     = dest_areg[i];
      rd_areg[N+i]   = src1_areg[i];
      rd_areg[2*N+i] = src2_areg[i];
      dest_normal[i] = rd_preg[i];
      src1_normal[i] = rd_preg[N+i];
      src2_normal[i] = rd_preg[2*N+i];
      alloc_cand[i]  = inst_valid[i] && dest_en[i];
      wr_oh_dummy[i] = '0;
    end
    for (int r = 0; r < NR; r++) rd_oh_dummy[r] = '0;
  end

  ren_rat #(
    .N       (N),
    .C       (C),
    .NR      (NR),
    .ENTRIES (ENTRIES),
    .FP      (1'b0),
    .TW      (TW),
    .PRE_OH  (1'b0)
  ) u_rat (
    .clk             (clk),
    .rst_n           (rst_n),
    .rd_areg         (rd_areg),
    .rd_oh_in        (rd_oh_dummy),
    .rd_preg         (rd_preg),
    .alloc_cand      (alloc_cand),
    .lane_valid      (lane_valid),
    .fire_en         (fire_en),
    .alloc_areg      (dest_areg),
    .wr_oh_in        (wr_oh_dummy),
    .use_wr_oh       (1'b0),
    .alloc_preg      (dest_preg),
    .ckpt_wr_en      (ckpt_wr_en),
    .ckpt_wr_lane_oh (ckpt_wr_lane_oh),
    .reclaim         (reclaim),
    .commit_areg     (commit_areg),
    .commit_preg     (commit_preg),
    .flush           (flush),
    .mispred         (mispred),
    .ckpt_hit        (ckpt_hit),
    .ckpt_rat        (ckpt_rat),
    .ckpt_wr_rat     (ckpt_wr_rat)
  );

  // ---- 3. ACTUAL ren_dep_check.sv ----
  ren_dep_check #(.N(N)) u_dep (
    .inst_valid    (inst_valid[N-2:0]),
    .raw_hit_dest  (raw_hit_dest),
    .raw_hit_src1  (raw_hit_src1),
    .raw_hit_src2  (raw_hit_src2),
    .alloc_reg     (alloc_reg),
    .elim          (elim),
    .dest_normal   (dest_normal),
    .src1_normal   (src1_normal),
    .src2_normal   (src2_normal),
    .old_dest_preg (old_dest_preg),
    .src1_preg     (src1_preg),
    .src2_preg     (src2_preg),
    .dest_preg_out (dest_preg)
  );

  // Reference sequential lane-by-lane RAW/WAW + move-elim bypass spec
  preg_t ref_dest [N], ref_old [N], ref_s1 [N], ref_s2 [N];
  always_comb begin
    for (int i = 0; i < N; i++) begin
      preg_t s1, s2, od;
      s1 = src1_normal[i];
      s2 = src2_normal[i];
      od = dest_normal[i];
      for (int j = 0; j < i; j++) begin
        if (inst_valid[j] && dest_en[j]) begin
          if (src1_areg[i] == dest_areg[j]) s1 = ref_dest[j];
          if (src2_areg[i] == dest_areg[j]) s2 = ref_dest[j];
          if (dest_areg[i] == dest_areg[j]) od = ref_dest[j];
        end
      end
      ref_s1[i]   = s1;
      ref_s2[i]   = s2;
      ref_old[i]  = od;
      ref_dest[i] = ref_elim[i] ? s1 : alloc_reg[i];
    end
  end

`ifdef FORMAL
  logic f_past_valid = 1'b0;
  always_ff @(posedge clk) f_past_valid <= 1'b1;

  always_comb begin
    if (!f_past_valid) assume (!rst_n);
    // RISC-V decoder invariants: x0 never has dest_en, move_shape implies dest_en & rd != 0,
    // all aregs within ENTRIES, ckpt_rat[0] == 0
    for (int i = 0; i < N; i++) begin
      assume (dest_areg[i] < areg_t'(ENTRIES));
      assume (src1_areg[i] < areg_t'(ENTRIES));
      assume (src2_areg[i] < areg_t'(ENTRIES));
      assume ((dest_areg[i] != '0) || !dest_en[i]);
      assume (!move_shape[i] || (dest_en[i] && (dest_areg[i] != '0)));
    end
    for (int k = 0; k < C; k++) begin
      assume (commit_areg[k] < areg_t'(ENTRIES));
      assume (!reclaim[k] || (commit_areg[k] != '0));
    end
    assume (ckpt_rat[TW-1:0] == '0);
  end

  logic                  p_rst_n, p_flush, p_mispred, p_ckpt_hit;
  logic [ENTRIES*TW-1:0] p_ckpt_rat;
  always_ff @(posedge clk) begin
    p_rst_n    <= rst_n;
    p_flush    <= flush;
    p_mispred  <= mispred;
    p_ckpt_hit <= ckpt_hit;
    p_ckpt_rat <= ckpt_rat;
  end

  // Combinational proofs (exact at every cycle!)
  always_comb begin
    a_elim_exact: assert (elim == ref_elim);
    for (int i = 0; i < N; i++) begin
      assert (src1_preg[i]     == ref_s1[i]);
      assert (src2_preg[i]     == ref_s2[i]);
      assert (old_dest_preg[i] == ref_old[i]);
      assert (dest_preg[i]     == ref_dest[i]);
    end
  end

  // Sequential k-induction proofs on ACTUAL ren_rat.sv!
  always_ff @(posedge clk) begin
    if (rst_n) begin
      a_rat_x0_spec: assert (u_rat.spec_q[0] == '0);
      a_rat_x0_arch: assert (u_rat.arch_q[0] == '0);
      if (f_past_valid && p_rst_n) begin
        if (p_flush) begin
          a_rat_trap_recovery: assert (u_rat.spec_q == u_rat.arch_q);
        end else if (p_mispred && p_ckpt_hit) begin
          a_rat_ckpt_restore:  assert (u_rat.spec_q == p_ckpt_rat);
        end else if (p_mispred && !p_ckpt_hit) begin
          a_rat_arch_restore:  assert (u_rat.spec_q == u_rat.arch_q);
        end
      end
    end
  end
`endif

endmodule
`default_nettype wire
