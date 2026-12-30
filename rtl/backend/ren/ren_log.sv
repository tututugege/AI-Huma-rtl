// Ref: back-end/Ren.cpp  class Ren  (local ROB-indexed rename log, 8 banks x ROB_LINE_NUM rows, 1R1W, 25b packed)
`default_nettype none

// Local ROB-indexed rename log inside Ren (256 entries, 8 banks x 32 rows, 25 bits/entry stored).
// Packs dest_preg / old_dest_preg as 8-bit low tags (MSB == dest_fp) to save 2 bits/entry (512 FFs).
// Accepts pre-decoded one-hot line select (rd_base_oh) + per-bank use_next mask from ren_ckpt_ctl so
// bank_rd_q bypasses the 5->32 line decode and +1 adder on the mispredict critical path.
module ren_log
  import ttg_cfg_pkg::*;
  import ren_pkg::*;
#(
  parameter int N = DECODE_WIDTH
) (
  input  logic                     clk,
  input  logic [N-1:0]             wr_valid,        // candidate write lanes (out_valid; independent of dis_ready)
  input  logic                     wr_en,           // late dis_ready gated only at bank_we
  input  logic [ROB_IDX_WIDTH-1:0] wr_rob_idx [N],
  input  ren_log_entry_t           wr_entry [N],
  input  logic [ROB_LINE_NUM-1:0]  rd_base_oh,
  input  logic [ROB_BANK_NUM-1:0]  rd_use_next,
  input  logic [ROB_LINE_NUM-1:0]  rd_cur_base_oh,
  input  logic [ROB_BANK_NUM-1:0]  rd_cur_use_next,
  input  logic [ROB_BANK_NUM-1:0]  rd_bank_adv,
  input  logic [$clog2(ROB_BANK_NUM)-1:0] rd_base_bank,
  output ren_log_entry_t           rd_slot [N]
);

  localparam int NB = ROB_BANK_NUM;
  localparam int NL = ROB_LINE_NUM;
  localparam int BW = $clog2(NB);
  localparam int LW = $clog2(NL);
  localparam int TW = $clog2(PRF_NUM);   // 8 bits (MSB reconstructed from dest_fp)

`ifndef SYNTHESIS
  if ((NB & (NB - 1)) != 0 || (NL & (NL - 1)) != 0 || (ROB_NUM != NB * NL) ||
      (PRF_NUM != (1 << TW)) || (FP_TAG_BASE != PRF_NUM) ||
      (FPRF_NUM > (1 << TW)) || (PRF_IDX_WIDTH != TW + 1)) begin : g_cfg_chk
    $error("ren_log: requires power-of-2 ROB ring and FP_TAG_BASE == PRF_NUM == 2^TW tag encoding");
  end
`endif

  typedef struct packed {
    logic          dest_en;
    logic          dest_fp;
    areg_t         dest_areg;
    logic [TW-1:0] dest_preg_lo;
    logic [TW-1:0] old_dest_preg_lo;
    logic          me_elim;
  } packed_log_t;

  localparam int EW = $bits(packed_log_t);

  // ---- write + read per bank: each bank is a standalone 1D [NL] FF storage array ----
  logic [NB-1:0] bank_we;
  logic [LW-1:0] bank_wline [NB];
  logic [EW-1:0] bank_wdata [NB];
  logic [NL-1:0] rd_next_oh, rd_cur_p1_oh, rd_cur_p2_oh;
  logic [BW-1:0] base_bank_q;
  logic [NB-1:0] bb_oh;
  logic [EW-1:0] bank_rd_a [NB];
  logic [EW-1:0] bank_rd_b [NB];
  logic [EW-1:0] bank_rd_q [NB];
  logic [EW-1:0] rd_slot_rot [NB];

  for (genvar l = 0; l < NL; l++) begin : g_next_oh
    // 0-gate cyclic shifts: +1 for A-path, +1 / +2 for pure-FF B-path (current head next line)
    assign rd_next_oh[l]   = rd_base_oh[(l + NL - 1) % NL];
    assign rd_cur_p1_oh[l] = rd_cur_base_oh[(l + NL - 1) % NL];
    assign rd_cur_p2_oh[l] = rd_cur_base_oh[(l + NL - 2) % NL];
  end

  for (genvar b = 0; b < NB; b++) begin : g_bank
    logic [EW-1:0] mem_q [NL];
    logic [N-1:0]  hit;
    logic [LW-1:0] lines [N];
    logic [EW-1:0] datas [N];
    logic [NL-1:0] rd_oh_a, rd_oh_b;
    for (genvar i = 0; i < N; i++) begin : g_wr_lane
      packed_log_t pe;
      assign pe = '{
        dest_en:          wr_entry[i].dest_en,
        dest_fp:          wr_entry[i].dest_fp,
        dest_areg:        wr_entry[i].dest_areg,
        dest_preg_lo:     wr_entry[i].dest_preg[TW-1:0],
        old_dest_preg_lo: wr_entry[i].old_dest_preg[TW-1:0],
        me_elim:          wr_entry[i].me_elim
      };
      assign hit[i]   = wr_valid[i] & (wr_rob_idx[i][BW-1:0] == BW'(b));
      assign lines[i] = wr_rob_idx[i][ROB_IDX_WIDTH-1:BW];
      assign datas[i] = pe;
    end
    assign bank_we[b] = wr_en & (|hit);
    ttg_onehot_mux #(.N(N), .W(LW)) u_wline (.sel(hit), .data(lines), .out(bank_wline[b]));
    ttg_onehot_mux #(.N(N), .W(EW)) u_wdata (.sel(hit), .data(datas), .out(bank_wdata[b]));

    always_ff @(posedge clk) begin
      if (bank_we[b]) mem_q[bank_wline[b]] <= bank_wdata[b];
    end

    if (b == NB - 1) begin : g_last_bank
      assign rd_oh_a = rd_base_oh;
      assign rd_oh_b = rd_cur_p1_oh;
    end else begin : g_other_bank
      assign rd_oh_a = rd_use_next[b]     ? rd_next_oh   : rd_base_oh;
      assign rd_oh_b = rd_cur_use_next[b] ? rd_cur_p2_oh : rd_cur_p1_oh;
    end
    ttg_onehot_mux #(.N(NL), .W(EW)) u_rd_a (.sel(rd_oh_a), .data(mem_q), .out(bank_rd_a[b]));
    ttg_onehot_mux #(.N(NL), .W(EW)) u_rd_b (.sel(rd_oh_b), .data(mem_q), .out(bank_rd_b[b]));
    always_ff @(posedge clk) begin
      bank_rd_q[b] <= rd_bank_adv[b] ? bank_rd_b[b] : bank_rd_a[b];
    end
  end

  always_ff @(posedge clk) begin
    base_bank_q <= rd_base_bank;
  end

  for (genvar b = 0; b < NB; b++) begin : g_bank_dec
    assign bb_oh[b] = (base_bank_q == BW'(b));
  end

  for (genvar k = 0; k < NB; k++) begin : g_rot
    logic [NB-1:0] slot_sel;
    packed_log_t   pe;
    for (genvar b = 0; b < NB; b++) begin : g_sel
      assign slot_sel[b] = bb_oh[(b - k + NB) % NB];
    end
    ttg_onehot_mux #(.N(NB), .W(EW)) u_rot (.sel(slot_sel), .data(bank_rd_q), .out(rd_slot_rot[k]));
    assign pe = packed_log_t'(rd_slot_rot[k]);
    assign rd_slot[k] = '{
      dest_en:       pe.dest_en,
      dest_fp:       pe.dest_fp,
      dest_areg:     pe.dest_areg,
      dest_preg:     {pe.dest_fp, pe.dest_preg_lo},
      old_dest_preg: {pe.dest_fp, pe.old_dest_preg_lo},
      me_elim:       pe.me_elim
    };
  end

  // lint sink (Verilator ignores unused_* names): MSB of wr_entry.dest_preg / old_dest_preg equals dest_fp;
  // rd_use_next[NB-1] and rd_cur_use_next[NB-1] are always 0
  logic unused_bits;
  always_comb begin
    unused_bits = rd_use_next[NB-1] ^ rd_cur_use_next[NB-1];
    for (int i = 0; i < N; i++) unused_bits ^= wr_entry[i].dest_preg[PRF_IDX_WIDTH-1] ^
        wr_entry[i].old_dest_preg[PRF_IDX_WIDTH-1];
  end

endmodule

`default_nettype wire
