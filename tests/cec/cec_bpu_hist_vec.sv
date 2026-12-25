// Formal CEC miter for rtl/frontend/bpu/bpu_hist_vec.sv (MAX_SYM=1)
// Proves exhaustive equivalence of zero-shift 2-level (5->32)x(5->32) ring write + shared 4x256/16x64 MUX4 banks
// against clean sequential bit-by-bit HistRing::push specification (3 sequential 1-bit shifts of d[2], d[1], d[0]).
`default_nettype none

module cec_bpu_hist_vec
  import bpu_pkg::*;
  import bpu_stage_pkg::*;
(
  input  hist_t        h,
  input  logic [3:0]   sym_n,
  input  logic [23:0]  d,
  output logic         trigger
);
  (* keep *) logic assume_ok;
  hist_t dut_next, ref_next;

  bpu_hist_vec #(.MAX_SYM(1), .DW(24)) u_dut (
    .h      (h),
    .sym_n  (sym_n),
    .d      (d),
    .h_next (dut_next)
  );

  // Golden behavioral specification: push 3 bits MSB-first (d[2], d[1], d[0]) when sym_n != 0.
  // Each 1-bit push writes ring[head], advances head = (head + 1) mod 1024, rotates folded history left by 1,
  // XORs in the new bit at bit 0, and XORs out the exiting bit ring[(head - GHR_LEN) mod 1024] at (GHR_LEN % FL).
  function automatic logic [EX_FH_W-1:0] push1_fh(
    input logic [EX_FH_W-1:0] cur,
    input logic               in_bit,
    input logic               out_bit,
    input int unsigned        ghr_len,
    input int unsigned        fl
  );
    logic [EX_FH_W-1:0] nxt;
    nxt = '0;
    for (int unsigned b = 0; b < fl; b++) begin
      nxt[b] = (b == 0) ? cur[fl - 1] : cur[b - 1];
    end
    nxt[0]            = nxt[0] ^ in_bit;
    nxt[ghr_len % fl] = nxt[ghr_len % fl] ^ out_bit;
    return nxt;
  endfunction

  always_comb begin
    hist_t st;
    st = h;
    if (sym_n != 4'd0) begin
      for (int step = 0; step < 3; step++) begin
        logic                b_in;
        logic [HR_PTR_W-1:0] hd;
        b_in = d[2 - step];
        hd   = st.head;

        // 1. ExTAGE ex_fh[3][6]
        for (int i = 0; i < EX_TN; i++) begin
          logic [HR_PTR_W-1:0] exit_idx;
          logic                b_out;
          exit_idx = hd - HR_PTR_W'(ex_ghr_len(i));
          b_out    = st.ring[exit_idx];
          for (int k = 0; k < EX_FH_K; k++) begin
            st.ex_fh[k][i] = push1_fh(st.ex_fh[k][i], b_in, b_out, ex_ghr_len(i), ex_fh_len(k));
          end
        end

        // 2. Compact SC sc_fh[3]
        st.sc_fh.f0 = {st.sc_fh.f0[2:0], b_in};
        begin
          logic [HR_PTR_W-1:0] idx1, idx2;
          logic [EX_FH_W-1:0]  t1, t2;
          idx1 = hd - HR_PTR_W'(sc_ghr_len(1));
          idx2 = hd - HR_PTR_W'(sc_ghr_len(2));
          t1   = push1_fh({3'd0, st.sc_fh.f1}, b_in, st.ring[idx1], sc_ghr_len(1), SC_FH_LEN);
          t2   = push1_fh({3'd0, st.sc_fh.f2}, b_in, st.ring[idx2], sc_ghr_len(2), SC_FH_LEN);
          st.sc_fh.f1 = t1[SC_FH_LEN-1:0];
          st.sc_fh.f2 = t2[SC_FH_LEN-1:0];
        end

        // 3. BackTAGE bt_fh[3][4]
        for (int i = 0; i < BT_TN; i++) begin
          logic [HR_PTR_W-1:0] exit_idx;
          logic                b_out;
          logic [EX_FH_W-1:0]  t0, t1, t2;
          exit_idx = hd - HR_PTR_W'(bt_ghr_len(i));
          b_out    = st.ring[exit_idx];
          t0 = push1_fh({3'd0, st.bt_fh.f0[i]}, b_in, b_out, bt_ghr_len(i), bt_fh_len(0));
          t1 = push1_fh(st.bt_fh.f1[i],         b_in, b_out, bt_ghr_len(i), bt_fh_len(1));
          t2 = push1_fh({1'b0, st.bt_fh.f2[i]}, b_in, b_out, bt_ghr_len(i), bt_fh_len(2));
          st.bt_fh.f0[i] = t0[8:0];
          st.bt_fh.f1[i] = t1[11:0];
          st.bt_fh.f2[i] = t2[10:0];
        end

        // Update ring & head after reading exiting bits
        st.ring[hd] = b_in;
        st.head     = hd + HR_PTR_W'(1);
      end
    end
    ref_next = st;
  end

  // Architectural contract:
  //   1) MAX_SYM=1 callers only pass sym_n in {0, 1}
  //   2) Reachable folded-history registers keep unused upper padding bits zero (masked by rotl_const_ex on every push:
  //      ex_fh[1][i] is 11-bit so bit 11 == 0; ex_fh[2][i] is 10-bit so bits [11:10] == 0).
  always_comb begin
    assume_ok = (sym_n <= 4'd1);
    for (int i = 0; i < EX_TN; i++) begin
      if (h.ex_fh[1][i][11] != 1'b0)     assume_ok = 1'b0;
      if (h.ex_fh[2][i][11:10] != 2'b00) assume_ok = 1'b0;
    end
  end
  assign trigger   = assume_ok && (dut_next != ref_next);
endmodule

`default_nettype wire
