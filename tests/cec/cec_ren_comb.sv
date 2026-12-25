// Formal CEC miter for Rename combinational suite:
//   1) rtl/backend/ren/ren_elim_sel.sv (log2(N) pointer-jumping doubling move elimination)
//   2) rtl/backend/ren/ren_dep_check.sv (2-level non-recursive RAW/WAW bypass under ren_elim_sel)
//   3) rtl/backend/ren/ren_handshake.sv (monotonic prefix feasibility + 2-gate first_blocked + factored dis_ready)
// Proves 100% exhaustive equivalence against naive sequential 8-lane loops!
`default_nettype none

module cec_ren_comb
  import ttg_cfg_pkg::*;
  import ren_pkg::*;
(
  input  logic [DECODE_WIDTH-1:0]               inst_valid,
  input  logic [DECODE_WIDTH-1:0]               move_shape,
  input  logic [DECODE_WIDTH*DECODE_WIDTH-1:0]  raw_hit_dest_flat,
  input  logic [DECODE_WIDTH*DECODE_WIDTH-1:0]  raw_hit_src1_flat,
  input  logic [DECODE_WIDTH*DECODE_WIDTH-1:0]  raw_hit_src2_flat,
  input  logic [DECODE_WIDTH*PRF_IDX_WIDTH-1:0] alloc_reg_flat,
  input  logic [DECODE_WIDTH*PRF_IDX_WIDTH-1:0] dest_normal_flat,
  input  logic [DECODE_WIDTH*PRF_IDX_WIDTH-1:0] src1_normal_flat,
  input  logic [DECODE_WIDTH*PRF_IDX_WIDTH-1:0] src2_normal_flat,
  input  logic [DECODE_WIDTH-1:0]               int_req,
  input  logic [DECODE_WIDTH-1:0]               fp_req,
  input  logic [3:0]                            int_free_cnt,
  input  logic [3:0]                            fp_free_cnt,
  input  logic [3:0]                            log_free_cnt,
  input  logic                                  walk_active,
  input  logic                                  s1_empty,
  input  logic                                  dis_ready,
  input  logic                                  flush,
  input  logic                                  mispred,
  output logic                                  trigger
);
  (* keep *) logic assume_ok;
  localparam int N = DECODE_WIDTH;

  logic [N-1:0] raw_hit_dest [N], raw_hit_src1 [N], raw_hit_src2 [N];
  preg_t        alloc_reg [N], dest_normal [N], src1_normal [N], src2_normal [N];

  for (genvar i = 0; i < N; i++) begin : g_unp
    assign raw_hit_dest[i] = raw_hit_dest_flat[i*N +: N];
    assign raw_hit_src1[i] = raw_hit_src1_flat[i*N +: N];
    assign raw_hit_src2[i] = raw_hit_src2_flat[i*N +: N];
    assign alloc_reg[i]    = alloc_reg_flat[i*PRF_IDX_WIDTH +: PRF_IDX_WIDTH];
    assign dest_normal[i]  = dest_normal_flat[i*PRF_IDX_WIDTH +: PRF_IDX_WIDTH];
    assign src1_normal[i]  = src1_normal_flat[i*PRF_IDX_WIDTH +: PRF_IDX_WIDTH];
    assign src2_normal[i]  = src2_normal_flat[i*PRF_IDX_WIDTH +: PRF_IDX_WIDTH];
  end

  // ---- 1. ren_elim_sel ----
  logic [N-1:0] d_elim, r_elim;
  ren_elim_sel #(.N(N)) u_dut_elim (
    .inst_valid(inst_valid), .move_shape(move_shape), .raw_hit_src1(raw_hit_src1), .elim(d_elim)
  );

  always_comb begin
    r_elim = '0;
    for (int i = 0; i < N; i++) begin
      if (inst_valid[i] && move_shape[i]) begin
        logic hit_any, prod_elim;
        hit_any   = 1'b0;
        prod_elim = 1'b0;
        for (int j = 0; j < i; j++) begin
          if (inst_valid[j] && raw_hit_src1[i][j]) begin
            hit_any   = 1'b1;
            prod_elim = r_elim[j];
          end
        end
        r_elim[i] = !hit_any || !prod_elim;
      end
    end
  end

  // ---- 2. ren_dep_check (fed by d_elim, exact structural producer in ren_core) ----
  preg_t d_old_dest [N], d_src1 [N], d_src2 [N], d_dest_out [N];
  preg_t r_old_dest [N], r_src1 [N], r_src2 [N], r_dest_out [N];

  ren_dep_check #(.N(N)) u_dut_dep (
    .inst_valid(inst_valid[N-2:0]),
    .raw_hit_dest(raw_hit_dest), .raw_hit_src1(raw_hit_src1), .raw_hit_src2(raw_hit_src2),
    .alloc_reg(alloc_reg), .elim(d_elim),
    .dest_normal(dest_normal), .src1_normal(src1_normal), .src2_normal(src2_normal),
    .old_dest_preg(d_old_dest), .src1_preg(d_src1), .src2_preg(d_src2), .dest_preg_out(d_dest_out)
  );

  always_comb begin
    for (int i = 0; i < N; i++) begin
      preg_t od, s1, s2;
      od = dest_normal[i];
      s1 = src1_normal[i];
      s2 = src2_normal[i];
      for (int j = 0; j < i; j++) begin
        if (inst_valid[j] && raw_hit_dest[i][j]) od = r_dest_out[j];
        if (inst_valid[j] && raw_hit_src1[i][j]) s1 = r_dest_out[j];
        if (inst_valid[j] && raw_hit_src2[i][j]) s2 = r_dest_out[j];
      end
      r_old_dest[i] = od;
      r_src1[i]     = s1;
      r_src2[i]     = s2;
      r_dest_out[i] = r_elim[i] ? s1 : alloc_reg[i];
    end
  end

  // ---- 3. ren_handshake (with monotonic prefix_ok constructed from free counts) ----
  logic [N-1:0] int_pfx_ok, fp_pfx_ok, log_pfx_ok;
  always_comb begin
    logic [3:0] ic, fc, lc;
    ic = 4'd0; fc = 4'd0; lc = 4'd0;
    for (int i = 0; i < N; i++) begin
      ic = ic + {3'd0, int_req[i]};
      fc = fc + {3'd0, fp_req[i]};
      lc = lc + {3'd0, inst_valid[i]};
      int_pfx_ok[i] = (ic <= int_free_cnt);
      fp_pfx_ok[i]  = (fc <= fp_free_cnt);
      log_pfx_ok[i] = (lc <= log_free_cnt);
    end
  end

  logic [N-1:0] d_out_v, d_fire, d_fb, r_out_v, r_fire, r_fb;
  logic         d_s2_take, d_ren_rdy, r_s2_take, r_ren_rdy;

  ren_handshake #(.N(N)) u_dut_hs (
    .inst_valid(inst_valid),
    .int_prefix_ok(int_pfx_ok), .fp_prefix_ok(fp_pfx_ok), .log_prefix_ok(log_pfx_ok),
    .walk_active(walk_active), .s1_empty(s1_empty), .dis_ready(dis_ready),
    .flush(flush), .mispred(mispred),
    .out_valid(d_out_v), .fire(d_fire), .first_blocked(d_fb),
    .s2_take_new(d_s2_take), .ren2dec_ready(d_ren_rdy)
  );

  // Golden sequential stall chain reference
  always_comb begin
    logic stalled, all_ok;
    stalled = 1'b0;
    all_ok  = 1'b1;
    r_fb    = '0;
    for (int i = 0; i < N; i++) begin
      logic lane_ok;
      lane_ok = int_pfx_ok[i] && fp_pfx_ok[i] && log_pfx_ok[i];
      if (!stalled && !lane_ok) begin
        r_fb[i] = 1'b1;
        stalled = 1'b1;
      end
      r_out_v[i] = inst_valid[i] && !stalled && !walk_active;
      r_fire[i]  = r_out_v[i] && dis_ready;
      if (inst_valid[i] && stalled) all_ok = 1'b0;
    end
    r_s2_take = ((inst_valid == '0) || (dis_ready && all_ok)) && !flush && !mispred && !walk_active;
    r_ren_rdy = (s1_empty || r_s2_take) && !flush && !mispred;
  end

  logic mismatch;
  always_comb begin
    mismatch = (d_elim != r_elim) || (d_out_v != r_out_v) || (d_fire != r_fire) ||
               (d_fb != r_fb) || (d_s2_take != r_s2_take) || (d_ren_rdy != r_ren_rdy);
    for (int i = 0; i < N; i++) begin
      if ((d_old_dest[i] != r_old_dest[i]) || (d_src1[i] != r_src1[i]) ||
          (d_src2[i] != r_src2[i]) || (d_dest_out[i] != r_dest_out[i])) begin
        mismatch = 1'b1;
      end
    end
  end

  assign assume_ok = 1'b1;
  assign trigger   = mismatch;
endmodule

`default_nettype wire
