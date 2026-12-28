`default_nettype none
// Ref: RealDcache.h  decode() (tree PLRU: ttg_util_pkg::ttg_plru4_*, ReplayType: memcpu_pkg::REPLAY_*)
// Shared constants and small functions of the DCache domain (docs/modules/dcache.md).
package dcache_pkg;
  import ttg_cfg_pkg::*;

  localparam int NLD       = LSU_LDU_COUNT;                // load ports            (slots 0..NLD-1)
  localparam int NST       = DCACHE_STORE_PORTS;           // store ports (slots NLD..NSLOT-1; 1 from Micro-WCB)
  localparam int NSLOT     = NLD + NST;
  localparam int WAYS      = DCACHE_WAYS_NUM;
  localparam int WORDS     = DCACHE_WORD_NUM;
  // data word of the core side (LSU <-> dcache load): XLEN bits; stores carry a full 64B cache line
  localparam int DW        = XLEN_BITS;
  localparam int SBW       = DW / 8;                       // byte-strobe width of one data word
  localparam int SB_OFF    = $clog2(SBW);                  // address bits inside a data word
  localparam int LINE_BITS = WORDS * 32;
  localparam int LINE_BYTES = LINE_BITS / 8;
  localparam int DWORDS    = LINE_BITS / DW;               // data words per line
  localparam int WORD_W    = $clog2(DWORDS);               // index of a data word inside a line
  localparam int SET_W       = DCACHE_SET_BITS;              // 8 (VA[13:6])
  localparam int SETS        = DCACHE_SETS_NUM;              // 256
  localparam int COLOR_W     = DCACHE_COLOR_BITS;            // 2 (VA[13:12])
  localparam int PAGE_SET_W  = SET_W - COLOR_W;              // 6 (PA[11:6])
  localparam int TAG_W       = DCACHE_TAG_BITS;              // PPN_BITS (24: PA[35:12])
  localparam int UTAG_W      = DCACHE_UTAG_BITS;             // 15 (A1-v2 ASID-mixed linear micro-tag, 16b/way)
  localparam int OFF_W       = DCACHE_OFFSET_BITS;           // 6
  localparam int LINE_W      = PA_BITS - OFF_W;              // 30 (PA[35:6] = {tag[23:0], set[5:0]})
  localparam int PROBE_PORTS = (NST >= 2) ? 3 : (1 + NST);   // {u_tag_fs_sram, u_tag_st_sram[0]} = 2 when NST=1
  localparam int WBANKS      = DWORDS;                       // 8 doubleword (64-bit) 1RW banks: addr[5:3]
  localparam int WBANK_W     = WORD_W;                       // 3-bit word-bank index
  localparam int SWB_N       = DCACHE_SWB_ENTRIES;           // 4-entry line-coalescing Load-priority SWB
  localparam int SWB_CNT_W   = $clog2(SWB_N + 1);
  localparam int MSHR_N        = DCACHE_MSHR_ENTRIES;
  localparam int MSHR_IDW      = DCACHE_MSHR_BITS;
  localparam int ST_POOL_N     = DCACHE_MSHR_ST_POOL_ENTRIES;    // A7: dynamic store-merge payload pool (8)
  localparam int ST_POOL_W     = DCACHE_MSHR_ST_POOL_BITS;       // 3
  localparam int ST_POOL_CNT_W = DCACHE_MSHR_ST_POOL_COUNT_BITS; // 4 (counts 0..8)
  localparam int WB_N          = DCACHE_WB_ENTRIES;
  localparam int WB_IDW        = DCACHE_WB_BITS;
  localparam int CNT_W         = DCACHE_MSHR_COUNT_BITS;       // free counts 0..MSHR_N (16) and 0..WB_N

  // A1 Scheme A: 1-entry 1RW u_utag_sram repair queue payload (zero extra SRAM ports)
  typedef struct packed {
    logic                valid;
    logic [SET_W-1:0]    set_idx;
    logic [WAYS-1:0]     way_oh;
    logic [WAYS-1:0]     clr_oh;
    logic [UTAG_W-1:0]   utag;
  } utag_rep_t;

  // A1-v2: 15-bit ASID-mixed linear-address micro-tag hash (matches PfStats.h dcache_utag_hash)
  // Folds Sv39 VA[38:14] (25b) + 16b eff_asid into 15b so {uvalid, utag[14:0]} fills all 16b/way in 256x64 SRAM.
  function automatic logic [UTAG_W-1:0] dcache_utag_hash(
    input logic [38:14] vpn_hi,
    input logic [15:0]  eff_asid
  );
    return vpn_hi[28:14] ^ {5'b0, vpn_hi[38:29]} ^ eff_asid[14:0] ^ {eff_asid[15], 14'b0};
  endfunction

  function automatic logic [UTAG_W-1:0] dcache_utag_hash10(
    input logic [38:14] vpn_hi,
    input logic [15:0]  eff_asid
  );
    return dcache_utag_hash(vpn_hi, eff_asid);
  endfunction

  // VIPT Scheme B 3-Stage Probe & Pure-FF Synonym Evict FSM types
  typedef enum logic [1:0] {
    SYN_IDLE     = 2'd0,
    SYN_EVICT_S1 = 2'd1,
    SYN_EVICT_S2 = 2'd2
  } syn_state_e;

  typedef struct packed {
    logic                valid;
    logic                is_final;
    logic                skip_sram;
    logic [MSHR_IDW-1:0] mshr_id;
    logic [LINE_W-1:0]   pa_line;
  } probe_p2_t;

  typedef struct packed {
    syn_state_e          state;
    logic [MSHR_IDW-1:0] mshr_id;
    logic [LINE_W-1:0]   pa_line;
    logic [SET_W-1:0]    syn_set;
    logic [1:0]          syn_way;
  } syn_evict_t;

  // address fields (C++ decode()): line = addr[31:6], set = addr[13:6], word/wbank = addr[5:3]

  function automatic logic [DW-1:0] line_word(input logic [LINE_BITS-1:0] l, input logic [WORD_W-1:0] w);
    logic [DW-1:0] r;
    r = '0;
    for (int i = 0; i < DWORDS; i++) begin
      if (w == WORD_W'(i)) r = l[i * DW +: DW];
    end
    return r;
  endfunction

  // Merge NST 64B line-store ports into a 64B cache line (later port wins on overlapping bytes).
  function automatic logic [LINE_BITS-1:0] line_merge_n(
    input logic [LINE_BITS-1:0]            l,
    input logic [NST-1:0]                  en,
    input logic [NST-1:0][LINE_BITS-1:0]   d,
    input logic [NST-1:0][LINE_BYTES-1:0]  s);
    logic [LINE_BITS-1:0] r;
    r = l;
    for (int bi = 0; bi < LINE_BYTES; bi++) begin
      for (int k = 0; k < NST; k++) begin
        if (en[k] && s[k][bi]) r[8*bi +: 8] = d[k][8*bi +: 8];
      end
    end
    return r;
  endfunction
endpackage
`default_nettype wire
