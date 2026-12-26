// Ref: Csr.cpp / Csr.h  Zihpm (HPM_NUM=8 64b counters 3..10, 11..31 WARL-0) + Sscofpmf (OF[63], scountovf, LCOFI #13)
`default_nettype none

module csr_hpm
  import csr_pkg::*;
  import ttg_cfg_pkg::*;
(
  input  logic                 clk,
  input  logic                 rst_n,
  input  logic [11:0]          exe_idx,
  input  logic [11:0]          pending_idx,
  input  logic                 commit_fire,
  input  logic [11:0]          commit_idx,
  input  logic [XLEN_BITS-1:0] commit_wdata,
  input  logic [1:0]           privilege,
  input  logic [HPM_NUM-1:0]   mcounteren_hpm,      // mcounteren[10:3]
  input  logic [HPM_NUM-1:0]   mcountinhibit_hpm,   // mcountinhibit[10:3]
  input  logic [3:0]           hpm_ev_inc [HPM_EV_NUM],
  output logic                 exe_hit,
  output logic [XLEN_BITS-1:0] exe_rdata,
  output logic                 pending_hit,
  output logic [XLEN_BITS-1:0] pending_rdata,
  output logic                 lcofi_pulse
);

  typedef struct packed {
    logic       of;
    logic       minh;
    logic       sinh;
    logic       uinh;
    logic [7:0] sel;
  } hpm_ev_t;

  hpm_ev_t              hpm_ev_q  [HPM_NUM];
  logic [XLEN_BITS-1:0] hpm_cnt_q [HPM_NUM];

  // Zero-FF 8x8b carry-select 60-bit incrementer (matches csr_regfile::inc60_csel, max 8b carry chain)
  function automatic logic [59:0] inc60_csel(input logic [59:0] x);
    logic [6:0]  all1;
    logic [7:0]  cin;
    logic [59:0] y;
    for (int k = 0; k < 7; k++) all1[k] = &x[k*8 +: 8];
    cin[0] = 1'b1;
    for (int k = 1; k < 8; k++) cin[k] = cin[k-1] & all1[k-1];
    for (int k = 0; k < 7; k++) y[k*8 +: 8] = cin[k] ? (x[k*8 +: 8] + 8'd1) : x[k*8 +: 8];
    y[59:56] = cin[7] ? (x[59:56] + 4'd1) : x[59:56];
    return y;
  endfunction

  function automatic logic [XLEN_BITS-1:0] ev_to_xlen(input hpm_ev_t e);
    return {e.of, e.minh, e.sinh, e.uinh, {(XLEN_BITS - 12){1'b0}}, e.sel};
  endfunction

  // ---- scountovf (0xDA0): OF bitmask [10:3], gated by mcounteren in S-mode ----
  logic [XLEN_BITS-1:0] scountovf_val;
  always_comb begin
    scountovf_val = '0;
    for (int i = 0; i < HPM_NUM; i++) begin
      scountovf_val[3 + i] = hpm_ev_q[i].of & ((privilege == PRV_M) | mcounteren_hpm[i]);
    end
  end

  // ---- address decode helper for read ports (exe & pending) ----
  function automatic void hpm_read_lookup(
    input  logic [11:0]          idx,
    input  hpm_ev_t              ev_arr  [HPM_NUM],
    input  logic [XLEN_BITS-1:0] cnt_arr [HPM_NUM],
    input  logic [XLEN_BITS-1:0] ovf_val,
    output logic                 hit_o,
    output logic [XLEN_BITS-1:0] rdata_o
  );
    logic is_ev, is_mcnt, is_ucnt, is_ovf;
    logic [4:0] sub;
    is_ev   = (idx[11:5] == 7'b0011_001) && (idx[4:0] >= 5'd3);   // 0x323..0x33F
    is_mcnt = (idx[11:5] == 7'b1011_000) && (idx[4:0] >= 5'd3);   // 0xB03..0xB1F
    is_ucnt = (idx[11:5] == 7'b1100_000) && (idx[4:0] >= 5'd3);   // 0xC03..0xC1F
    is_ovf  = (idx == CSR_SCOUNTOVF);                             // 0xDA0
    sub     = idx[4:0] - 5'd3;
    hit_o   = is_ev | is_mcnt | is_ucnt | is_ovf;
    rdata_o = '0;
    if (is_ovf) begin
      rdata_o = ovf_val;
    end else if (sub < 5'(HPM_NUM)) begin
      if (is_ev)                 rdata_o = ev_to_xlen(ev_arr[sub[2:0]]);
      else if (is_mcnt | is_ucnt) rdata_o = cnt_arr[sub[2:0]];
    end
  endfunction

  always_comb begin
    hpm_read_lookup(exe_idx,     hpm_ev_q, hpm_cnt_q, scountovf_val, exe_hit,     exe_rdata);
    hpm_read_lookup(pending_idx, hpm_ev_q, hpm_cnt_q, scountovf_val, pending_hit, pending_rdata);
  end

  // ---- per-counter event selection, 64b increment, and Sscofpmf overflow ----
  logic [HPM_NUM-1:0] of_trig;
  assign lcofi_pulse = |of_trig;

  hpm_ev_t ev_w_val;
  assign ev_w_val = '{
    of:   commit_wdata[63]  & MHPMEVENT_WMASK[63],
    minh: commit_wdata[62]  & MHPMEVENT_WMASK[62],
    sinh: commit_wdata[61]  & MHPMEVENT_WMASK[61],
    uinh: commit_wdata[60]  & MHPMEVENT_WMASK[60],
    sel:  commit_wdata[7:0] & MHPMEVENT_WMASK[7:0]
  };

  for (genvar i = 0; i < HPM_NUM; i++) begin : g_hpm
    localparam logic [11:0] EV_ADDR  = 12'h323 + 12'(i);
    localparam logic [11:0] CNT_ADDR = 12'hb03 + 12'(i);

    logic [HPM_EV_NUM-1:0] ev_oh;
    logic [3:0]            inc_i;
    for (genvar e = 0; e < HPM_EV_NUM; e++) begin : g_ev
      assign ev_oh[e] = (hpm_ev_q[i].sel == HPM_EV_SEL[e]);
    end
    ttg_onehot_mux #(.N(HPM_EV_NUM), .W(4)) u_ev_mux (
      .sel(ev_oh), .data(hpm_ev_inc), .out(inc_i)
    );

    logic                 wr_ev, wr_cnt, inh_priv, do_inc, hi_all1, wrap_i;
    logic [4:0]           lo_sum;
    logic [XLEN_BITS-5:0] hi_p1;
    logic [XLEN_BITS-1:0] cnt_inc;

    assign wr_ev    = commit_fire && (commit_idx == EV_ADDR);
    assign wr_cnt   = commit_fire && (commit_idx == CNT_ADDR);
    assign inh_priv = ((privilege == PRV_M) && hpm_ev_q[i].minh)
                    | ((privilege == PRV_S) && hpm_ev_q[i].sinh)
                    | ((privilege == PRV_U) && hpm_ev_q[i].uinh);
    assign do_inc   = !wr_cnt && !mcountinhibit_hpm[i] && !inh_priv && (|inc_i);

    assign hi_p1    = inc60_csel(hpm_cnt_q[i][XLEN_BITS-1:4]);
    assign lo_sum   = {1'b0, hpm_cnt_q[i][3:0]} + {1'b0, inc_i};
    assign cnt_inc  = {lo_sum[4] ? hi_p1 : hpm_cnt_q[i][XLEN_BITS-1:4], lo_sum[3:0]};
    assign hi_all1  = &hpm_cnt_q[i][XLEN_BITS-1:4];
    assign wrap_i   = do_inc && hi_all1 && lo_sum[4];
    assign of_trig[i] = wrap_i && !wr_ev && !hpm_ev_q[i].of;

    always_ff @(posedge clk) begin
      if (!rst_n) begin
        hpm_ev_q[i]  <= '0;
        hpm_cnt_q[i] <= '0;
      end else begin
        if (wr_ev) begin
          hpm_ev_q[i] <= ev_w_val;
        end else if (of_trig[i]) begin
          hpm_ev_q[i].of <= 1'b1;
        end

        if (wr_cnt)      hpm_cnt_q[i] <= commit_wdata;
        else if (do_inc) hpm_cnt_q[i] <= cnt_inc;
      end
    end
  end

endmodule

`default_nettype wire
