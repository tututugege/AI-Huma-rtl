`default_nettype none
// Ref: MemSubSystem/RealDcache.cpp  RealDcache::drive_response (A1 Scheme A: load fr_word bypass removed)
// Same-cycle DCache response publisher (AXI_SUBSYSTEM_FREQ_DIV == 1). Under A1 Scheme A, same-cycle fill-word
// forwarding for loads is removed from the 3c fast data path (loads retry cleanly after fill); stores retain
// direct to_fill merge in dcache_s2_st.
module dcache_resp
  import ttg_cfg_pkg::PA_BITS;
  import dcache_pkg::*;
(
  input  logic                 clk,
  input  logic                 rst_n,
  // raw stage-2 responses of this cycle
  input  logic [NLD-1:0]       ld_valid,
  input  logic [DW-1:0]        ld_data      [NLD],
  input  logic [31:0]          ld_id        [NLD],
  input  logic [NLD-1:0]       ld_retry,
  input  logic [NLD-1:0]       ld_bconf,
  input  logic [1:0]           ld_replay    [NLD],
  input  logic [NST-1:0]       st_valid,
  input  logic [1:0]           st_replay    [NST],
  input  logic [31:0]          st_id        [NST],
  input  logic                 fill_valid,              // stage-2 fill write (mshr_fill wakeup)
  input  logic                 rel_event,               // LLC-only prefetch entry released (wakeup, address 0)
  input  logic [LINE_W-1:0]    fill_line,
  // the request each store port is answering (for SVA check)
  input  logic [PA_BITS-1:0]   slot_addr    [NSLOT],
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
  output logic [DW-1:0]        pub_ld_data     [NLD],
  output logic [31:0]          pub_ld_id       [NLD],
  output logic [NLD-1:0]       pub_ld_retry,
  output logic [NLD-1:0]       pub_ld_bconf,
  output logic [1:0]           pub_ld_replay   [NLD],
  output logic [NST-1:0]       pub_st_valid,
  output logic [1:0]           pub_st_replay   [NST],
  output logic [31:0]          pub_st_id       [NST],
  output logic                 pub_fill,
  output logic [LINE_W-1:0]    pub_fill_line
);

  assign frf_data         = fr_data;
  assign frf_dirty        = fr_dirty;
  assign pend_valid       = {st_valid, ld_valid};
  assign pub_ld_valid     = ld_valid;
  assign pub_ld_data      = ld_data;
  assign pub_ld_id        = ld_id;
  assign pub_ld_retry     = ld_retry;
  assign pub_ld_bconf     = ld_bconf;
  assign pub_ld_replay    = ld_replay;
  assign pub_st_valid     = st_valid;
  assign pub_st_replay    = st_replay;
  assign pub_st_id        = st_id;
  assign pub_fill         = fill_valid || rel_event;
  assign pub_fill_line    = fill_valid ? fill_line : '0;

`ifndef SYNTHESIS
  // A fresh S2 store (st_valid=1) on fr_line always gets REPLAY_HIT (to_fill) or REPLAY_CONFLICT (replayed),
  // never st_replay[1]=1; thus frf_data/frf_dirty pass through identically to phase0 === 1'b1.
  for (genvar i = 0; i < NST; i++) begin : g_chk_st_fr
    assert property (@(posedge clk) disable iff (!rst_n)
      !(st_valid[i] && fr_valid && st_replay[i][1] && (slot_addr[NLD+i][PA_BITS-1:OFF_W] == fr_line)));
  end
`endif

  logic unused_ok;
  always_comb begin
    unused_ok = clk ^ rst_n ^ fr_valid ^ (^fr_line);
    for (int i = 0; i < NSLOT; i++) unused_ok ^= ^slot_addr[i];
  end

endmodule
`default_nettype wire
