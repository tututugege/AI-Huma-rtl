// Ref: front-end/BPU/BPU_pipe.h  HistRing::push (Clean BPU v11: HR_BITS=256, unified ex_fh[3][6] only)
`default_nettype none

// Unified parallel barrel-shift / folded-history update (identical in simulation and synthesis).
// Precondition: sym_n <= MAX_SYM (clamped safely to MAX_SYM if exceeded). All instances in
// bpu_spec.sv (u_n1_ck / u_q1 / u_r1_ck) use MAX_SYM = 1 with sym_n = {3'd0, en}.
module bpu_hist_vec import bpu_pkg::*; import bpu_stage_pkg::*; #(
  parameter int MAX_SYM = 2,
  parameter int DW      = 24
) (
  input  hist_t          h,
  input  logic [3:0]     sym_n,
  input  logic [DW-1:0]  d,
  output hist_t          h_next
);

  localparam int NW = 3 * MAX_SYM;

  logic [3:0]          sym_eff;
  logic [5:0]          n_bits;
  logic [HR_PTR_W-1:0] head_new;
  logic [NW-1:0]       keep, din, din_of;
  logic [HR_BITS-1:0]  ring_new;
  logic [NW-1:0]       ex_outw [EX_TN];

  assign sym_eff  = (sym_n > 4'(MAX_SYM)) ? 4'(MAX_SYM) : sym_n;
  assign n_bits   = {2'b0, sym_eff} + {1'b0, sym_eff, 1'b0}; // 3 * sym_eff
  assign head_new = h.head + HR_PTR_W'(n_bits);

  always_comb begin
    for (int u = 0; u < NW; u++) begin
      keep[u] = (6'(u) < n_bits);
      din[u]  = d[u] && keep[u];
    end
    din_of = '0;
    for (int c = 1; c <= MAX_SYM; c++) begin
      if (sym_eff == 4'(c)) begin
        for (int j = 0; j < 3 * c; j++) din_of[j] = d[3 * c - 1 - j];
      end
    end
  end

  always_comb begin
    logic [HR_BITS + NW - 2 : 0] e_sh, m_sh;
    logic [HR_BITS-1:0]          ring_e, ring_m;
    e_sh   = {{(HR_BITS - 1){1'b0}}, din_of} << h.head;
    m_sh   = {{(HR_BITS - 1){1'b0}}, keep}   << h.head;
    ring_e = e_sh[HR_BITS-1:0] | {{(HR_BITS - NW + 1){1'b0}}, e_sh[HR_BITS + NW - 2 : HR_BITS]};
    ring_m = m_sh[HR_BITS-1:0] | {{(HR_BITS - NW + 1){1'b0}}, m_sh[HR_BITS + NW - 2 : HR_BITS]};
    ring_new = (h.ring & ~ring_m) | ring_e;
  end

  logic [HR_BITS + NW - 2 : 0] ring_ext;
  assign ring_ext = {h.ring[NW-2:0], h.ring};

  always_comb begin
    for (int i = 0; i < EX_TN; i++) begin
      logic [HR_PTR_W-1:0] rbase;
      logic [NW-1:0]       raw_o;
      rbase = h.head - HR_PTR_W'(ex_ghr_len(i));
      raw_o = ring_ext[{1'b0, rbase} +: NW];
      for (int j = 0; j < NW; j++) begin
        if (j >= ex_ghr_len(i)) raw_o[j] = din_of[j - ex_ghr_len(i)];
      end
      ex_outw[i] = '0;
      for (int c = 1; c <= MAX_SYM; c++) begin
        if (sym_eff == 4'(c)) begin
          for (int u = 0; u < 3 * c; u++) ex_outw[i][u] = raw_o[3 * c - 1 - u];
        end
      end
    end
  end

  always_comb begin
    h_next      = h;
    h_next.ring = ring_new;
    h_next.head = head_new;
    for (int k = 0; k < EX_FH_K; k++) begin
      for (int i = 0; i < EX_TN; i++) begin
        logic [EX_FH_W-1:0] acc;
        acc = rotl_sym_ex(h.ex_fh[k][i], sym_eff, ex_fh_len(k));
        for (int u = 0; u < NW; u++) begin
          acc = acc ^ rotl_const_ex(EX_FH_W'(din[u]) ^ (EX_FH_W'(ex_outw[i][u]) << (ex_ghr_len(i) % ex_fh_len(k))),
                                    u % ex_fh_len(k), ex_fh_len(k));
        end
        h_next.ex_fh[k][i] = acc;
      end
    end
  end

  logic unused_d;
  assign unused_d = ^d;

endmodule

`default_nettype wire
