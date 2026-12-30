`default_nettype none
// Ref: MemSubSystem/RealDcache.cpp  RealDcache::stage2 (A1-v2 Cycle-2 Track 1 + P3 coherent probe)
// Stage 2, load side (pure combinational — ZERO DTLB, ZERO MSHR, ZERO WB except P3 probe!):
//   - Track 1 (3-cycle Load-to-Use fast path):
//       15-bit u_utag_sram compare vs pure-FF slot_utag_q (or pa_hit_ff_oh when slot_utag_byp_q==1)
//       drives the 4x16b sliced 4:1 Data+SWB mux straight to resp_data[i].
//       Non-probe loads emit resp_valid=1 (REPLAY_HIT) ONLY on fast_hit; misses cancel early in Cycle 2.
//   - P3 ICache/PTW coherent probe (always pa_known==1, pure FF slot_addr_ff):
//       Uses dedicated pure-FF p3_byp_valid / p3_find_hit and emits Cycle-2 probe response immediately.
//   - All Track-2 PA tag verification, WB/fr_word forwarding, MSHR alloc, PLRU/PF, and utag repair run
//     in Cycle 3 (dcache_s3_ld) from pure FFs!
module dcache_s2_ld
  import ttg_cfg_pkg::PA_BITS;
  import dcache_pkg::*;
  import memcpu_pkg::REPLAY_HIT, memcpu_pkg::REPLAY_CONFLICT;
(
  input  logic [NLD-1:0]            slot_valid,
  input  logic [NLD-1:0]            slot_replayed,
  input  logic [NLD-1:0]            slot_pf,
  input  logic [UTAG_W-1:0]         slot_utag     [NLD],
  input  logic [NLD-1:0]            slot_utag_v,
  input  logic [NLD-1:0]            slot_utag_byp,       // 1 = pure-FF PA known bypass (P3 probe / utag_replayed / AMO)
  input  logic [PA_BITS-1:0]        slot_addr_ff  [NLD], // pure-FF slot_addr_q (used ONLY for slot_utag_byp & P3!)
  input  logic                      s2f_valid,
  input  logic [LINE_W-1:0]         s2f_line,
  input  logic                      fr_valid,
  input  logic [LINE_W-1:0]         fr_line,
  input  logic [2:0]                icache_req_s2,
  input  logic [WAYS-1:0]           rd_valid      [NLD],
  input  logic [NLD*WAYS*TAG_W-1:0] rd_tag,
  input  logic [WAYS-1:0]           rd_uvalid     [NLD],
  input  logic [NLD*WAYS*UTAG_W-1:0] rd_utag,
  input  logic [NLD*WAYS*DW-1:0]    rd_data,
  input  logic [DW-1:0]             swb_byp_data  [NLD][WAYS],
  input  logic [SBW-1:0]            swb_byp_strb  [NLD][WAYS],
  input  logic                      p3_byp_valid,        // pure-FF P3 probe WB hit
  input  logic                      p3_find_hit,         // pure-FF P3 probe MSHR presence
  output logic [NLD-1:0]            resp_valid,
  output logic [DW-1:0]             resp_data     [NLD],
  output logic [NLD-1:0]            resp_retry,
  output logic [NLD-1:0]            resp_bconf,
  output logic [1:0]                resp_replay   [NLD],
  output logic                      p3_wb_byp,           // P3 ICache/PTW probe 1-cycle WB bypass select
  output logic [NLD-1:0]            fast_hit_o,          // -> dcache_s3_ld
  output logic [WAYS-1:0]           utag_hit_oh_o [NLD], // -> dcache_s3_ld (+ SVA)
  output logic [WAYS-1:0]           data_sel_oh_o [NLD]  // Track-1 mux select (SVA soundness)
);

  for (genvar i = 0; i < NLD; i++) begin : g_ld
    logic [WAYS-1:0]         rd_valid_byp, rd_uvalid_nbyp, utag_hit_oh, pa_hit_ff_oh, data_sel_oh;
    logic                    pa_hit_ff_any, fast_hit;
    logic [WAYS-1:0][DW-1:0] merged_way_data;
    logic [TAG_W-1:0]        tag_ff;

    // ---- Track 1 (Fast 3c Data Path: ZERO DTLB, ZERO WB bypass, ZERO fr_word!) ----
    // Fold pure-FF slot_utag_byp[i] pre-compare into rd_valid_byp / rd_uvalid_nbyp and balance 24b Tag cmp (3x8b)
    assign tag_ff = slot_addr_ff[i][PA_BITS-1 -: TAG_W];
    always_comb begin
      for (int w = 0; w < WAYS; w++) begin
        logic [TAG_W-1:0]  way_tag;
        logic              pa_eq_lo, pa_eq_mid, pa_eq_hi, pa_eq, ut_eq;
        way_tag           = rd_tag[(i * WAYS + w) * TAG_W +: TAG_W];
        pa_eq_lo          = (way_tag[7:0]   == tag_ff[7:0]);
        pa_eq_mid         = (way_tag[15:8]  == tag_ff[15:8]);
        pa_eq_hi          = (way_tag[23:16] == tag_ff[23:16]);
        pa_eq             = pa_eq_lo && pa_eq_mid && pa_eq_hi;
        ut_eq             = (rd_utag[(i * WAYS + w) * UTAG_W +: UTAG_W] == slot_utag[i]);
        rd_valid_byp[w]   =  slot_utag_byp[i] && rd_valid[i][w];
        rd_uvalid_nbyp[w] = !slot_utag_byp[i] && rd_uvalid[i][w];
        utag_hit_oh[w]    = rd_uvalid[i][w] && ut_eq;
        pa_hit_ff_oh[w]   = rd_valid[i][w]  && pa_eq;
        data_sel_oh[w]    = (rd_valid_byp[w] && pa_eq) || (rd_uvalid_nbyp[w] && ut_eq);
      end
    end
    assign pa_hit_ff_any    = |pa_hit_ff_oh;
    assign utag_hit_oh_o[i] = utag_hit_oh;
    assign data_sel_oh_o[i] = data_sel_oh;

    // Pre-merge per-way Data SRAM output with pure-FF SWB bypass bytes IN PARALLEL with 15-bit utag compare
    for (genvar w = 0; w < WAYS; w++) begin : g_mw
      for (genvar b = 0; b < SBW; b++) begin : g_mb
        assign merged_way_data[w][8 * b +: 8] = swb_byp_strb[i][w][b]
          ? swb_byp_data[i][w][8 * b +: 8]
          : rd_data[(i * WAYS + w) * DW + 8 * b +: 8];
      end
    end

    // 4x16b sliced 4:1 one-hot mux directly to resp_data[i]
    for (genvar s = 0; s < 4; s++) begin : g_hit_sl
      logic [15:0] sl_in [WAYS];
      for (genvar w = 0; w < WAYS; w++) begin : g_hw
        assign sl_in[w] = merged_way_data[w][s * 16 +: 16];
      end
      ttg_onehot_mux #(.N(WAYS), .W(16)) u_hit_data (
        .sel(data_sel_oh), .data(sl_in), .out(resp_data[i][s * 16 +: 16])
      );
    end

    assign fast_hit      = !slot_pf[i] && (slot_utag_byp[i] ? pa_hit_ff_any : (slot_utag_v[i] && (|utag_hit_oh)));
    assign fast_hit_o[i] = fast_hit;

    // Specialize P3 coherent probe on port i == NLD-1 only (dcache.sv routes P3 probes strictly to port NLD-1)
    if (i == NLD - 1) begin : g_probe_port
      logic probe, p3_wb, p3_fill_same;
      assign probe        = (icache_req_s2 == 3'(NLD - 1));
      assign p3_wb        = p3_byp_valid && !p3_find_hit;
      assign p3_fill_same = (s2f_valid && (s2f_line == slot_addr_ff[i][PA_BITS-1:OFF_W])) ||
                            (fr_valid  && (fr_line  == slot_addr_ff[i][PA_BITS-1:OFF_W]));
      assign p3_wb_byp    = slot_valid[i] && !slot_replayed[i] && probe && p3_wb;

      always_comb begin
        // Pure-FF resp_valid[NLD-1] when probe==1 (decoupled from Tag SRAM pa_hit_ff_any!)
        resp_valid[i]  = slot_valid[i] && (probe || (!slot_replayed[i] && !slot_pf[i] && fast_hit));
        resp_retry[i]  = 1'b0;
        resp_bconf[i]  = 1'b0;
        resp_replay[i] = REPLAY_CONFLICT;
        if (slot_valid[i]) begin
          if (probe) begin
            if (slot_replayed[i]) begin
              resp_retry[i]  = 1'b1;
              resp_bconf[i]  = 1'b1;
              resp_replay[i] = REPLAY_CONFLICT;
            end else if (p3_wb || pa_hit_ff_any) begin
              resp_retry[i]  = 1'b0;
              resp_replay[i] = REPLAY_HIT;
            end else begin
              resp_retry[i]  = p3_find_hit || p3_fill_same;
              resp_replay[i] = REPLAY_CONFLICT;
            end
          end else if (!slot_replayed[i] && !slot_pf[i] && fast_hit) begin
            resp_replay[i] = REPLAY_HIT;
          end
        end
      end
    end else begin : g_non_probe_port
      always_comb begin
        resp_valid[i]  = slot_valid[i] && !slot_replayed[i] && !slot_pf[i] && fast_hit;
        resp_retry[i]  = 1'b0;
        resp_bconf[i]  = 1'b0;
        resp_replay[i] = resp_valid[i] ? REPLAY_HIT : REPLAY_CONFLICT;
      end
    end
  end

  logic unused_pa_lo;
  always_comb begin
    unused_pa_lo = 1'b0;
    for (int i = 0; i < NLD; i++) begin
      unused_pa_lo ^= ^slot_addr_ff[i][OFF_W-1:0];
      if (i < NLD - 1) unused_pa_lo ^= ^slot_addr_ff[i][PA_BITS-TAG_W-1:OFF_W];
    end
  end
endmodule
`default_nettype wire
