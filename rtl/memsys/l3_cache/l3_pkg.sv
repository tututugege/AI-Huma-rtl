`default_nettype none
// Ref: axi-interconnect-kit/axi_interconnect/include/AXI_L3.h
// Shared package for the 16 MiB 4-slice 16-way TRUE 6T 1RW Shared L3 (LLC).
package l3_pkg;
  import ttg_cfg_pkg::PA_BITS, ttg_cfg_pkg::PA_LINE_BITS;

  // Geometry (16 MiB = 4 slices x 4096 sets x 16 ways x 64 B)
  localparam int L3_PA_W        = PA_BITS;
  localparam int L3_SLICES      = 4;
  localparam int L3_SLICE_W     = 2;
  localparam int L3_SETS        = 4096;
  localparam int L3_SET_W       = 12;
  localparam int L3_WAYS        = 16;
  localparam int L3_WAY_W       = 4;
  localparam int L3_OFF_W       = 6;
  localparam int L3_TAG_W       = PA_BITS - L3_OFF_W - L3_SLICE_W - L3_SET_W; // 16 under PA36
  localparam int L3_LINE_W      = PA_LINE_BITS; // addr[PA_BITS-1:6]

  // Per-slice microarchitecture depths
  localparam int L3_MSHR_N      = 8;
  localparam int L3_MSHR_W      = 3;
  localparam int L3_VQD_N       = 8;
  localparam int L3_VQD_W       = 3;
  localparam int L3_WAIT_N      = 4;
  localparam int L3_RDQ_N       = 8;
  localparam int L3_WRQ_N       = 8;
  localparam int L3_PFQ_N       = 8;
  localparam int L3_ROUT_N      = 16;

  // Top-level AXI4 queue depths
  localparam int L3_UP_ARQ_N    = 8;
  localparam int L3_UP_AWQ_N    = 8;
  localparam int L3_UP_WQ_N     = 16;
  localparam int L3_UP_RQ_N     = 16;
  localparam int L3_UP_BQ_N     = 16;

  // Latency & Prefetcher parameters (tag_lat=3, data_lat=5, resp_extra_lat=0 -> 5-stage dp0..dp4_q + Reg-Slice)
  localparam int L3_PF_RES      = 2;
  localparam int L3_PF_MAX_INF  = 4;
  localparam int L3_PF_ENTRIES  = 32;
  localparam int L3_PF_IDX_W    = 5;
  localparam int L3_PF_DEG      = 4;
  localparam int L3_PF_MAX_DIST = 16;

  // Packed per-way Tag+Meta entry: 21b x 16 ways = 336b/set (TRUE 1RW SRAM, INIT_SWEEP=1) under PA36
  typedef struct packed {
    logic                v;
    logic                d;
    logic                pf;
    logic [L3_TAG_W-1:0] tag;
    logic [1:0]          rrpv;
  } l3_way_meta_t;

  localparam int L3_WAY_META_W = $bits(l3_way_meta_t); // 21
  localparam int L3_SET_META_W = L3_WAYS * L3_WAY_META_W; // 336

  localparam l3_way_meta_t L3_WAY_INIT = '{v: 1'b0, d: 1'b0, pf: 1'b0, tag: '0, rrpv: 2'd3};
  localparam logic [L3_SET_META_W-1:0] L3_SET_META_INIT = {L3_WAYS{L3_WAY_INIT}};

  typedef enum logic [2:0] {
    L3_OP_NONE      = 3'd0,
    L3_OP_DEMAND_RD = 3'd1,
    L3_OP_BYPASS_RD = 3'd2,
    L3_OP_CACHE_WR  = 3'd3,
    L3_OP_BYPASS_WR = 3'd4,
    L3_OP_PREFETCH  = 3'd5,
    L3_OP_REFILL    = 3'd6
  } l3_op_e;

  typedef enum logic [1:0] {
    L3_MS_FREE        = 2'd0,
    L3_MS_WAIT_AR     = 2'd1,
    L3_MS_WAIT_R      = 2'd2,
    L3_MS_WAIT_REFILL = 2'd3
  } l3_mshr_st_e;

  typedef enum logic [1:0] {
    L3_VQ_FREE      = 2'd0,
    L3_VQ_WAIT_AW   = 2'd1,
    L3_VQ_WAIT_B    = 2'd2,
    L3_VQ_WAIT_DATA = 2'd3
  } l3_vqd_st_e;

  typedef enum logic [2:0] {
    L3_EV_IDLE     = 3'd0,
    L3_EV_WAIT_RD  = 3'd1,
    L3_EV_DO_WR    = 3'd2,
    L3_EV_RMW_RD   = 3'd3,
    L3_EV_RMW_HOLD = 3'd4,
    L3_EV_RMW_CAP  = 3'd5,
    L3_EV_RMW_WR   = 3'd6
  } l3_ev_st_e;

  typedef struct packed {
    logic [PA_BITS-1:0] addr;
    logic [5:0]         up_id;
    logic               len;
    logic               is_bypass;
  } l3_rd_req_t;

  typedef struct packed {
    logic [PA_BITS-1:0] addr;
    logic [5:0]         up_id;
    logic               len;
    logic               is_bypass;
    logic [63:0]        strb;
    logic [511:0]       data;
  } l3_wr_req_t;

  typedef struct packed {
    logic [5:0]   id;
    logic         len;
    logic         beat;
    logic [511:0] data;
  } l3_up_r_t;

  /* verilator lint_off UNUSEDSIGNAL */
  // RAM cacheable address check (AXI_L3::is_ram_line_ok): [0x4000_0000,0x5000_0000) or >= 0x8000_0000
  function automatic logic l3_ram_line_ok(input logic [L3_LINE_W-1:0] ln);
    return (|ln[L3_LINE_W-1:25]) || (ln[L3_LINE_W-1:22] == (L3_LINE_W - 22)'(4));
  endfunction

  function automatic logic [L3_SET_W-1:0] l3_set_of(input logic [PA_BITS-1:0] addr);
    return addr[L3_OFF_W + L3_SLICE_W +: L3_SET_W];
  endfunction

  // Invertible XOR slice hash using set[7:6] (sh = 6, since set_bits=12 >= 6 + 2)
  function automatic logic [L3_SLICE_W-1:0] l3_xor_of_set(input logic [L3_SET_W-1:0] set_idx);
    return set_idx[6 +: L3_SLICE_W];
  endfunction

  function automatic logic [L3_SLICE_W-1:0] l3_slice_of(input logic [PA_BITS-1:0] addr);
    return addr[L3_OFF_W +: L3_SLICE_W] ^ l3_xor_of_set(l3_set_of(addr));
  endfunction

  function automatic logic [L3_TAG_W-1:0] l3_tag_of(input logic [PA_BITS-1:0] addr);
    return addr[L3_OFF_W + L3_SLICE_W + L3_SET_W +: L3_TAG_W];
  endfunction
  /* verilator lint_on UNUSEDSIGNAL */

  function automatic logic [L3_LINE_W-1:0] l3_line_of_sst(
    input logic [L3_SLICE_W-1:0] slice_id,
    input logic [L3_SET_W-1:0]   set_idx,
    input logic [L3_TAG_W-1:0]   tag_val
  );
    return {tag_val, set_idx, slice_id ^ l3_xor_of_set(set_idx)};
  endfunction

  // SRRIP victim picker: first invalid way, else lowest way with max RRPV (early stop at RRPV==3)
  function automatic logic [L3_WAY_W-1:0] l3_srrip_victim(input l3_way_meta_t ways [L3_WAYS]);
    logic                found_inv;
    logic [L3_WAY_W-1:0] inv_w, best_w;
    logic [1:0]          max_r;
    found_inv = 1'b0;
    inv_w     = '0;
    for (int w = L3_WAYS - 1; w >= 0; w--) begin
      if (!ways[w].v) begin
        found_inv = 1'b1;
        inv_w     = L3_WAY_W'(w);
      end
    end
    max_r  = 2'd0;
    best_w = '0;
    for (int w = 0; w < L3_WAYS; w++) begin
      if (ways[w].rrpv > max_r) begin
        max_r  = ways[w].rrpv;
        best_w = L3_WAY_W'(w);
      end
    end
    return found_inv ? inv_w : best_w;
  endfunction
endpackage
`default_nettype wire
