`default_nettype none
// Ref: MemSubSystem/MemSubsystem.cpp  forward_pending_response_from_fill / publish_pending_dcache_response
// Same-cycle DCache response publisher (AXI_SUBSYSTEM_FREQ_DIV == 1; algebraically equivalent to the
// legacy TICKS=16 latch with phase0 === 1'b1). When a fresh stage-2 load response misses into an MSHR
// (MSHR_HIT / MSHR_FULL) in the same cycle that the MSHR presents the fill of that same line, the load
// forwards the fill word and turns into REPLAY_HIT.
module dcache_resp
  import ttg_cfg_pkg::PA_BITS;
  import dcache_pkg::*;
  import memcpu_pkg::REPLAY_HIT, memcpu_pkg::REPLAY_MSHR_FULL;
(
  input  logic                 clk,
  input  logic                 rst_n,
  // raw stage-2 responses of this cycle
  input  logic [NLD-1:0]       ld_valid,
  input  logic [DW-1:0]        ld_data    [NLD],
  input  logic [31:0]          ld_id      [NLD],
  input  logic [NLD-1:0]       ld_retry,
  input  logic [NLD-1:0]       ld_bconf,
  input  logic [1:0]           ld_replay  [NLD],
  input  logic [NST-1:0]       st_valid,
  input  logic [1:0]           st_replay  [NST],
  input  logic [31:0]          st_id      [NST],
  input  logic                 fill_valid,              // stage-2 fill write (mshr_fill wakeup)
  input  logic                 rel_event,               // LLC-only prefetch entry released (wakeup, address 0)
  input  logic [LINE_W-1:0]    fill_line,
  // the request each port is answering (stage-1 slot registers)
  input  logic [PA_BITS-1:0]   slot_addr  [NSLOT],
  // fill request of this cycle from the MSHR
  input  logic                 fr_valid,
  input  logic [LINE_W-1:0]    fr_line,
  input  logic                 fr_dirty,
  input  logic [LINE_BITS-1:0] fr_data,
  // fill request pass-through (no multi-tick latched stores exist under AXI_SUBSYSTEM_FREQ_DIV == 1)
  output logic                 frf_dirty,
  output logic [LINE_BITS-1:0] frf_data,
  // a response is active at this port
  output logic [NSLOT-1:0]     pend_valid,
  // published response
  output logic [NLD-1:0]       pub_ld_valid,
  output logic [DW-1:0]        pub_ld_data   [NLD],
  output logic [31:0]          pub_ld_id     [NLD],
  output logic [NLD-1:0]       pub_ld_retry,
  output logic [NLD-1:0]       pub_ld_bconf,
  output logic [1:0]           pub_ld_replay [NLD],
  output logic [NST-1:0]       pub_st_valid,
  output logic [1:0]           pub_st_replay [NST],
  output logic [31:0]          pub_st_id     [NST],
  output logic                 pub_fill,
  output logic [LINE_W-1:0]    pub_fill_line
);

  assign frf_data   = fr_data;
  assign frf_dirty  = fr_dirty;
  assign pend_valid = {st_valid, ld_valid};

  always_comb begin
    pub_ld_valid  = ld_valid;
    pub_ld_retry  = ld_retry;
    pub_ld_bconf  = ld_bconf;
    pub_st_valid  = st_valid;
    pub_fill      = fill_valid || rel_event;
    pub_fill_line = fill_valid ? fill_line : '0;
    for (int i = 0; i < NLD; i++) begin
      // Same-cycle fill-word data forwarding is pre-muxed in dcache_s2_ld; pass ld_data through with zero gates.
      pub_ld_data[i]   = ld_data[i];
      pub_ld_id[i]     = ld_id[i];
      pub_ld_replay[i] = ld_replay[i];
      if (ld_valid[i] && fr_valid && ld_replay[i][1] && (slot_addr[i][PA_BITS-1:OFF_W] == fr_line)) begin
        pub_ld_replay[i] = REPLAY_HIT;
      end
    end
    for (int i = 0; i < NST; i++) begin
      pub_st_replay[i] = st_replay[i];
      pub_st_id[i]     = st_id[i];
    end
  end

`ifndef SYNTHESIS
  // A fresh S2 store (st_valid=1) on fr_line always gets REPLAY_HIT (to_fill) or REPLAY_CONFLICT (replayed),
  // never st_replay[1]=1; thus frf_data/frf_dirty pass through identically to phase0 === 1'b1.
  for (genvar i = 0; i < NST; i++) begin : g_chk_st_fr
    assert property (@(posedge clk) disable iff (!rst_n)
      !(st_valid[i] && fr_valid && st_replay[i][1] && (slot_addr[NLD+i][PA_BITS-1:OFF_W] == fr_line)));
  end
  // Verify dcache_s2_ld pre-forwarded the exact fill word whenever same-cycle fill-forward triggers.
  for (genvar i = 0; i < NLD; i++) begin : g_chk_ld_fr_data
    assert property (@(posedge clk) disable iff (!rst_n)
      (ld_valid[i] && fr_valid && ld_replay[i][1] && (slot_addr[i][PA_BITS-1:OFF_W] == fr_line))
      |-> (ld_data[i] == line_word(fr_data, slot_addr[i][SB_OFF +: WORD_W])));
  end
  // coverage: load forwarding path
  logic fwd_ld, fwd_ld_full;
  always_comb begin
    fwd_ld = 1'b0;
    fwd_ld_full = 1'b0;
    for (int i = 0; i < NLD; i++) begin
      if (ld_valid[i] && fr_valid && ld_replay[i][1] && (slot_addr[i][PA_BITS-1:OFF_W] == fr_line)) begin
        fwd_ld = 1'b1;
        if (ld_replay[i] == REPLAY_MSHR_FULL) fwd_ld_full = 1'b1;
      end
    end
  end
  cover property (@(posedge clk) disable iff (!rst_n) fwd_ld);
  cover property (@(posedge clk) disable iff (!rst_n) fwd_ld_full);
`endif

  logic unused_ok;
  always_comb begin
    unused_ok = clk ^ rst_n;
    for (int i = 0; i < NLD; i++) unused_ok ^= ^slot_addr[i][OFF_W-1:0];
    for (int i = 0; i < NST; i++) unused_ok ^= ^slot_addr[NLD+i];
  end

endmodule
`default_nettype wire
