// Ref: back-end/Dispatch.cpp  Dispatch::comb_dispatch (IQ capacity check and 1-bit parallel rank assignment)
`default_nettype none

// Issue-queue port allocation (7 physical IQs: INT0, LD0, LD1, STA, STD, FP, INT1):
//   - Every instruction sends <= 1 uop per physical IQ (even AMO.RMW splits LD -> LD0/LD1, STA -> STA, STD -> STD).
//   - IQ_LD0/IQ_LD1 directly reuse O(1) closed-form ld_sub_rank; IQ_STA/IQ_STD directly reuse st_rank from
//     dispatch_lsu_alloc (zero duplicate popcounts). Only INT0/INT1/FP run 1-bit parallel 3-bit ttg_popcount.
//   - Per-IQ capped ready count ready_cap[q] = min(ready_num[q], EW_Q) is computed once from registered ready_num,
//     so every lane checks a single 3-bit unsigned comparator (iq_rank < ready_cap).
module dispatch_iq_alloc
  import ttg_cfg_pkg::*;
  import dis_pkg::*;
(
  /* verilator lint_off UNUSEDSIGNAL */  // waiver: highest lane inst_valid[NUM_SLOTS-1] has no younger prefix consumer
  input  logic [NUM_SLOTS-1:0]                 inst_valid,
  /* verilator lint_on UNUSEDSIGNAL */
  input  logic [IQ_NUM*NUM_SLOTS-1:0]          has_iq_flat, // flattened [q * NUM_SLOTS + i]: lane i targets IQ q
  input  logic [IQ_POS_W-1:0]                  ld_sub_rank [NUM_SLOTS], // O(1) per-bank rank for LD0 / LD1
  input  logic [IQ_POS_W-1:0]                  st_rank     [NUM_SLOTS], // store rank from dispatch_lsu_alloc
  input  logic [IQ_READY_NUM_WIDTH-1:0]        ready_num   [IQ_NUM],
  output logic [IQ_NUM*NUM_SLOTS*IQ_POS_W-1:0] used_pos,    // flattened [q * NUM_SLOTS + i]: 1-bit rank (0..7)
  output logic [NUM_SLOTS-1:0]                 fit          // every targeted IQ has room
);

  logic [IQ_POS_W-1:0] ready_cap [IQ_NUM];

  for (genvar q = 0; q < IQ_NUM; q++) begin : g_iq
    localparam int EW_Q = dis_iq_enq_w(q);
    assign ready_cap[q] = (ready_num[q] >= IQ_READY_NUM_WIDTH'(EW_Q))
                          ? IQ_POS_W'(EW_Q) : ready_num[q][IQ_POS_W-1:0];

    if (q == IQ_LD0 || q == IQ_LD1) begin : g_ld_rank
      for (genvar i = 0; i < NUM_SLOTS; i++) begin : g_i
        assign used_pos[(q * NUM_SLOTS + i) * IQ_POS_W +: IQ_POS_W] = ld_sub_rank[i];
      end
    end else if (q == IQ_STA || q == IQ_STD) begin : g_st_rank
      for (genvar i = 0; i < NUM_SLOTS; i++) begin : g_i
        assign used_pos[(q * NUM_SLOTS + i) * IQ_POS_W +: IQ_POS_W] = st_rank[i];
      end
    end else begin : g_pop_rank
      logic [NUM_SLOTS-2:0] req_iq;
      assign req_iq = inst_valid[NUM_SLOTS-2:0] & has_iq_flat[q * NUM_SLOTS +: (NUM_SLOTS - 1)];
      assign used_pos[(q * NUM_SLOTS + 0) * IQ_POS_W +: IQ_POS_W] = '0;
      for (genvar i = 1; i < NUM_SLOTS; i++) begin : g_rank
        logic [IQ_POS_W-1:0] rank_i;
        ttg_popcount #(.N(i), .CW(IQ_POS_W)) u_pc (
          .bits(req_iq[i-1:0]),
          .count(rank_i)
        );
        assign used_pos[(q * NUM_SLOTS + i) * IQ_POS_W +: IQ_POS_W] = rank_i;
      end
    end
  end

  for (genvar i = 0; i < NUM_SLOTS; i++) begin : g_lane
    logic [IQ_NUM-1:0] room;
    for (genvar q = 0; q < IQ_NUM; q++) begin : g_iq_room
      logic                has_v;
      logic [IQ_POS_W-1:0] rank_qi;
      assign has_v   = has_iq_flat[q * NUM_SLOTS + i];
      assign rank_qi = used_pos[(q * NUM_SLOTS + i) * IQ_POS_W +: IQ_POS_W];
      assign room[q] = !has_v || (rank_qi < ready_cap[q]);
    end
    assign fit[i] = &room;
  end

endmodule

`default_nettype wire
