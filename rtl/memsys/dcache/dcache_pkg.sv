`default_nettype none
// Ref: RealDcache.h  decode() (tree PLRU: ttg_util_pkg::ttg_plru4_*, ReplayType: memcpu_pkg::REPLAY_*)
// Shared constants and small functions of the DCache domain (docs/modules/dcache.md).
package dcache_pkg;
  import ttg_cfg_pkg::*;

  localparam int NLD       = LSU_LDU_COUNT;                // load ports            (slots 0..NLD-1)
  localparam int NST       = LSU_STA_COUNT;                // store ports           (slots NLD..NSLOT-1)
  localparam int NSLOT     = NLD + NST;
  localparam int WAYS      = DCACHE_WAYS_NUM;
  localparam int WORDS     = DCACHE_WORD_NUM;
  // data word of the core side (LSU <-> dcache): XLEN bits; the line (and the AXI side) stays a vector of 32-bit words
  localparam int DW        = XLEN_BITS;
  localparam int SBW       = DW / 8;                       // byte-strobe width of one data word
  localparam int SB_OFF    = $clog2(SBW);                  // address bits inside a data word
  localparam int LINE_BITS = WORDS * 32;
  localparam int DWORDS    = LINE_BITS / DW;               // data words per line
  localparam int WORD_W    = $clog2(DWORDS);               // index of a data word inside a line
  localparam int SET_W       = DCACHE_SET_BITS;              // 8 (VA[13:6])
  localparam int SETS        = DCACHE_SETS_NUM;              // 256
  localparam int COLOR_W     = DCACHE_COLOR_BITS;            // 2 (VA[13:12])
  localparam int PAGE_SET_W  = SET_W - COLOR_W;              // 6 (PA[11:6])
  localparam int TAG_W       = DCACHE_TAG_BITS;              // 20 (PA[31:12])
  localparam int OFF_W       = DCACHE_OFFSET_BITS;           // 6
  localparam int LINE_W      = 32 - OFF_W;                   // 26 (PA[31:6] = {tag[19:0], set[5:0]})
  localparam int PROBE_PORTS = 3;                            // {u_tag_fs_sram, u_tag_st_sram[0..1]}
  localparam int WBANKS      = DWORDS;                       // 8 doubleword (64-bit) 1RW banks: addr[5:3]
  localparam int WBANK_W     = WORD_W;                       // 3-bit word-bank index
  localparam int SWB_N       = 8;                            // 8-entry line-coalescing Load-priority SWB
  localparam int SWB_CNT_W   = $clog2(SWB_N + 1);
  localparam int MSHR_N      = DCACHE_MSHR_ENTRIES;
  localparam int MSHR_IDW    = DCACHE_MSHR_BITS;
  localparam int WB_N        = DCACHE_WB_ENTRIES;
  localparam int WB_IDW      = DCACHE_WB_BITS;
  localparam int CNT_W       = DCACHE_MSHR_COUNT_BITS;       // free counts 0..MSHR_N (16) and 0..WB_N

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

  // second store word of a merged store request (EXP-024, model LSU_PIPE_MERGE): same line as the first word of
  // its port; strb == 0 means no second word, so every consumer can apply it unconditionally after the first
  typedef struct packed {
    logic [SBW-1:0]    strb;
    logic [WORD_W-1:0] word;
    logic [DW-1:0]     data;
  } st2_t;

  // address fields (C++ decode()): line = addr[31:6], set = addr[13:6], word/wbank = addr[5:3]

  function automatic logic [DW-1:0] line_word(input logic [LINE_BITS-1:0] l, input logic [WORD_W-1:0] w);
    logic [DW-1:0] r;
    r = '0;
    for (int i = 0; i < DWORDS; i++) begin
      if (w == WORD_W'(i)) r = l[i * DW +: DW];
    end
    return r;
  endfunction

  // All store words of one tick merged into a line in one parallel step per byte (EXP-024: two words per port).
  // Priority (later wins): port order, lane 1 before lane 2.
  function automatic logic [LINE_BITS-1:0] line_merge_n(
    input logic [LINE_BITS-1:0]       l,
    input logic [NST-1:0]             en,
    input logic [NST-1:0][WORD_W-1:0] w1, input logic [NST-1:0][DW-1:0] d1, input logic [NST-1:0][SBW-1:0] s1,
    input logic [NST-1:0][WORD_W-1:0] w2, input logic [NST-1:0][DW-1:0] d2, input logic [NST-1:0][SBW-1:0] s2);
    logic [LINE_BITS-1:0] r;
    r = l;
    for (int bi = 0; bi < LINE_BITS / 8; bi++) begin
      for (int k = 0; k < NST; k++) begin
        if (en[k] && w1[k] == WORD_W'(bi / SBW) && s1[k][bi % SBW]) r[8*bi +: 8] = d1[k][8*(bi % SBW) +: 8];
        if (en[k] && w2[k] == WORD_W'(bi / SBW) && s2[k][bi % SBW]) r[8*bi +: 8] = d2[k][8*(bi % SBW) +: 8];
      end
    end
    return r;
  endfunction
endpackage
`default_nettype wire
