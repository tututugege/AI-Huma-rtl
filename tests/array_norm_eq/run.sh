#!/usr/bin/env bash
# Equivalence & 4-state verification suite for rtl/array-norm:
#   1. ftq_bpu: 4-state (iverilog -g2012) side-by-side check (main vs HEAD) over all valid
#      rd_offset 0..15 plus X/Z rd_offset & X/Z pd_kind, plus MUTATE=1 fault injection.
#   2. icache_arr + icache_tag_bank: Verilator side-by-side 100k-cycle random + corner check
#      (main vs HEAD) covering A/B bank switching, wrap-around, we/fdip_we/inv_all/rst_n
#      priorities, FDIP peek/fill dedup, and SRRIP, plus MUTATE=1 fault injection.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
OUT="${EQ_OUT:-$ROOT/build/array_norm_eq}"
BASE_REF="${BASE_REF:-main}"
IVERILOG_BIN="${IVERILOG_BIN:-$(command -v iverilog || true)}"
VVP_BIN="${VVP_BIN:-$(command -v vvp || true)}"

mkdir -p "$OUT"
rm -rf "$OUT/gen" "$OUT/obj_ok" "$OUT/obj_mut" "$OUT/ftq_ok.vvp" "$OUT/ftq_mut.vvp"
mkdir -p "$OUT/gen"

# Extract reference RTL from BASE_REF and rename modules to *_ref
git -C "$ROOT" show "$BASE_REF:rtl/backend/ftq_ibuf/ftq_bpu.sv" \
  | sed 's/\bmodule ftq_bpu\b/module ftq_bpu_ref/' > "$OUT/gen/ftq_bpu_ref.sv"

git -C "$ROOT" show "$BASE_REF:rtl/common/sram/ttg_sram_1rw.sv" \
  | sed 's/\bmodule ttg_sram_1rw\b/module ttg_sram_1rw_ref/' > "$OUT/gen/ttg_sram_1rw_ref.sv"

git -C "$ROOT" show "$BASE_REF:rtl/frontend/icache/icache_arr.sv" \
  | sed -e 's/\bmodule icache_arr\b/module icache_arr_ref/' \
        -e 's/\bttg_sram_1rw\b/ttg_sram_1rw_ref/g' > "$OUT/gen/icache_arr_ref.sv"

# ---- 1. ftq_bpu 4-state equivalence test (iverilog -g2012, instantiating real main vs HEAD RTL) ----
echo "=== [1/2] ftq_bpu 4-state equivalence (main vs HEAD) ==="
if [ -z "$IVERILOG_BIN" ] || [ -z "$VVP_BIN" ]; then
  echo "ERROR: iverilog/vvp not found in PATH (set IVERILOG_BIN/VVP_BIN)" >&2
  exit 2
fi

# Strip SV package import clause in module header so iverilog -g2012 compiles the real RTL files directly
python3 - "$OUT/gen/ftq_bpu_ref.sv" "$ROOT/rtl/backend/ftq_ibuf/ftq_bpu.sv" "$OUT/gen/ftq_bpu_ref_iv.sv" "$OUT/gen/ftq_bpu_new_iv.sv" "$OUT/gen/ftq_bpu_mut_iv.sv" <<'PY'
import re, sys
ref_in, new_in, ref_out, new_out, mut_out = sys.argv[1:6]
params = """#(
  parameter int FTQ_SIZE         = 64,
  parameter int FTQ_IDX_WIDTH    = 6,
  parameter int FETCH_WIDTH      = 16,
  parameter int FTQ_OFFSET_WIDTH = 4,
  parameter int KIND_W           = 3,
  parameter int FTB_BLK_ID_W     = 10
) ("""
def adapt(src):
    s = open(src).read()
    s = re.sub(r"import\s+[^\(]+\(", params, s, count=1)
    s = s.replace("always_comb", "always @(*)").replace("always_ff", "always")
    return s
open(ref_out, "w").write(adapt(ref_in))
new_s = adapt(new_in)
open(new_out, "w").write(new_s)
# Fault injection: replace 4-state dynamic part-select with the buggy X-masking loop
mut_s = new_s.replace(
    "rd_type = kind_r[rd_offset * KIND_W +: KIND_W];",
    "rd_type = 3'b000; for (int s = 0; s < FETCH_WIDTH; s++) if (rd_offset == s[3:0]) rd_type = kind_r[s * KIND_W +: KIND_W];"
)
assert mut_s != new_s, "Failed to inject ftq_bpu mutation"
open(mut_out, "w").write(mut_s)
PY

cat > "$OUT/gen/tb_ftq_bpu_4state.sv" <<'EOF'
`timescale 1ns/1ps
module tb_ftq_bpu_4state;
  localparam int FTQ_SIZE         = 64;
  localparam int FTQ_IDX_WIDTH    = 6;
  localparam int FETCH_WIDTH      = 16;
  localparam int FTQ_OFFSET_WIDTH = 4;
  localparam int KIND_W           = 3;
  localparam int FTB_BLK_ID_W     = 10;

  logic clk = 1'b0;
  always #5 clk = ~clk;

  logic                                s2_wr_en;
  logic [FTQ_IDX_WIDTH-1:0]            s2_idx;
  logic [FTB_BLK_ID_W-1:0]             s2_blk_id;
  logic                                pd_fire;
  logic [FTQ_IDX_WIDTH-1:0]            pd_idx;
  logic [FETCH_WIDTH-1:0][KIND_W-1:0]  pd_kind_2d;
  logic [FETCH_WIDTH*KIND_W-1:0]       pd_kind_1d;
  logic [FTQ_IDX_WIDTH-1:0]            rd_idx;
  logic [FTQ_OFFSET_WIDTH-1:0]         rd_offset;

  assign pd_kind_1d = pd_kind_2d;

  logic [FTB_BLK_ID_W-1:0]             ref_blk, new_blk;
  logic [2:0]                          ref_type, new_type;

  ftq_bpu_ref u_ref (
    .clk(clk), .s2_wr_en(s2_wr_en), .s2_idx(s2_idx), .s2_blk_id(s2_blk_id),
    .pd_fire(pd_fire), .pd_idx(pd_idx), .pd_kind(pd_kind_2d),
    .rd_idx(rd_idx), .rd_offset(rd_offset), .rd_blk(ref_blk), .rd_type(ref_type)
  );

  ftq_bpu u_new (
    .clk(clk), .s2_wr_en(s2_wr_en), .s2_idx(s2_idx), .s2_blk_id(s2_blk_id),
    .pd_fire(pd_fire), .pd_idx(pd_idx), .pd_kind(pd_kind_1d),
    .rd_idx(rd_idx), .rd_offset(rd_offset), .rd_blk(new_blk), .rd_type(new_type)
  );

  integer seed = 32'h20261212;
  integer errs = 0;
  integer i, off;

  task automatic check_now(input [63:0] tag);
    #1;
    if (ref_blk !== new_blk || ref_type !== new_type) begin
      $display("FAIL ftq_bpu tag=%0d idx=%0d off=%b ref_type=%b new_type=%b ref_blk=%b new_blk=%b",
               tag, rd_idx, rd_offset, ref_type, new_type, ref_blk, new_blk);
      errs = errs + 1;
    end
  endtask

  initial begin
    s2_wr_en = 0; s2_idx = 0; s2_blk_id = 0;
    pd_fire = 0; pd_idx = 0; pd_kind_2d = 0;
    rd_idx = 0; rd_offset = 0;

    // 1. Fill all 64 entries with random 2-state and selected 4-state patterns
    for (i = 0; i < FTQ_SIZE; i = i + 1) begin
      @(negedge clk);
      s2_wr_en = 1; s2_idx = i[5:0]; s2_blk_id = $random(seed);
      pd_fire  = 1; pd_idx = i[5:0];
      pd_kind_2d = {$random(seed), $random(seed)};
      if (i == 7)  pd_kind_2d[5]  = 3'b1x0;
      if (i == 19) pd_kind_2d[11] = 3'b0z1;
      @(posedge clk);
    end
    @(negedge clk); s2_wr_en = 0; pd_fire = 0;

    // 2. Exhaustively check all 64 x 16 valid offsets (including X/Z data in entries 7 and 19)
    for (i = 0; i < FTQ_SIZE; i = i + 1) begin
      for (off = 0; off < FETCH_WIDTH; off = off + 1) begin
        rd_idx = i[5:0];
        rd_offset = off[3:0];
        check_now(i * 16 + off);
      end
    end

    // 3. Check 4-state X/Z rd_offset cases (must return 3'bxxx, matching reference)
    rd_idx = 6'd3;
    rd_offset = 4'b000x; check_now(10001);
    rd_offset = 4'b001z; check_now(10002);
    rd_offset = 4'bxxxx; check_now(10003);
    rd_offset = 4'bzzzz; check_now(10004);
    rd_offset = 4'b1x0z; check_now(10005);
    rd_idx = 6'd15;
    rd_offset = 4'bx000; check_now(10006);
    if (new_type !== 3'bxxx) begin
      $display("FAIL ftq_bpu X-offset did not produce 3'bxxx: got %b", new_type);
      errs = errs + 1;
    end

    // 4. 5000 random write/read cycles
    for (i = 0; i < 5000; i = i + 1) begin
      @(negedge clk);
      s2_wr_en   = $random(seed) & 1;
      s2_idx     = $random(seed);
      s2_blk_id  = $random(seed);
      pd_fire    = $random(seed) & 1;
      pd_idx     = $random(seed);
      pd_kind_2d = {$random(seed), $random(seed)};
      rd_idx     = $random(seed);
      rd_offset  = $random(seed);
      check_now(20000 + i);
      @(posedge clk);
    end

    if (errs == 0) begin
      $display("PASS ftq_bpu_4state (64x16 exhaustive + X/Z offset + 5000 random cycles, 0 mismatches)");
      $finish;
    end else begin
      $display("FAIL ftq_bpu_4state (%0d mismatches)", errs);
      $fatal(1);
    end
  end
endmodule
EOF

"$IVERILOG_BIN" -g2012 -o "$OUT/ftq_ok.vvp" "$OUT/gen/ftq_bpu_ref_iv.sv" "$OUT/gen/ftq_bpu_new_iv.sv" "$OUT/gen/tb_ftq_bpu_4state.sv"
"$VVP_BIN" "$OUT/ftq_ok.vvp"

echo "--- ftq_bpu fault injection (MUTATE_MASK_X=1, must fail) ---"
"$IVERILOG_BIN" -g2012 -o "$OUT/ftq_mut.vvp" "$OUT/gen/ftq_bpu_ref_iv.sv" "$OUT/gen/ftq_bpu_mut_iv.sv" "$OUT/gen/tb_ftq_bpu_4state.sv"
if "$VVP_BIN" "$OUT/ftq_mut.vvp" > "$OUT/ftq_mut.log" 2>&1; then
  echo "ERROR: ftq_bpu mutation was NOT caught!" >&2
  exit 1
else
  echo "PASS ftq_bpu_mutate_caught: $(grep -m1 '^FAIL' "$OUT/ftq_mut.log")"
fi

# ---- 2. icache_arr + icache_tag_bank side-by-side equivalence (Verilator) ----
echo "=== [2/2] icache_arr side-by-side equivalence (main vs HEAD, 100k cycles) ==="

cat > "$OUT/gen/icache_arr_eq_top.sv" <<'EOF'
`default_nettype none
module icache_arr_eq_top import icache_pkg::*; import ttg_sram_pkg::SRAM_SWEEP_AW; (
  input  logic                     clk,
  input  logic                     rst_n,
  input  logic [SRAM_SWEEP_AW-1:0] rst_sw_addr,
  input  logic                    rd_en,
  input  logic                    data_rd_en,
  input  logic [IC_IDX_W-1:0]     rd_index,
  input  logic                    rd_pc_hi,
  input  logic                    rd_b_need,
  input  logic                    cmp_valid,
  input  logic [IC_TAG_W-1:0]     cmp_tag,
  input  logic [IC_IDX_W-1:0]     fdip_peek_index,
  input  logic [IC_TAG_W-1:0]     fdip_peek_tag,
  input  logic                    we,
  input  logic [IC_IDX_W-1:0]     w_index,
  input  logic [IC_WAY_W-1:0]     w_way,
  input  logic [IC_TAG_W-1:0]     w_tag,
  input  logic [IC_LINE_W-1:0]    w_line,
  input  logic                    inv_all,
  input  logic                    fdip_we,
  input  logic [IC_IDX_W-1:0]     fdip_w_index,
  input  logic [IC_TAG_W-1:0]     fdip_w_tag,
  input  logic [IC_LINE_W-1:0]    fdip_w_line,
  output logic                    mismatch,
  output logic [7:0]              mismatch_mask
);
  logic                   r_hit, r_b_hit, r_has_inv, r_fp_hit;
  logic [IC_WAY_W-1:0]    r_first_inv, r_repl_way;
  logic [IC_LINE_W/2-1:0] r_lo, r_hi;

  logic                   n_hit, n_b_hit, n_has_inv, n_fp_hit;
  logic [IC_WAY_W-1:0]    n_first_inv, n_repl_way;
  logic [IC_LINE_W/2-1:0] n_lo, n_hi;

  icache_arr_ref u_ref (
    .clk, .rst_n, .rd_en, .data_rd_en, .rd_index, .rd_pc_hi, .rd_b_need, .cmp_valid, .cmp_tag,
    .hit(r_hit), .b_hit(r_b_hit), .has_invalid(r_has_inv), .first_invalid(r_first_inv),
    .repl_way(r_repl_way), .lo_rdata(r_lo), .hi_rdata(r_hi),
    .fdip_peek_index, .fdip_peek_tag, .fdip_peek_hit(r_fp_hit),
    .we, .w_index, .w_way, .w_tag, .w_line, .inv_all,
    .fdip_we, .fdip_w_index, .fdip_w_tag, .fdip_w_line
  );

  logic [IC_IDX_W-1:0] new_rd_index;
`ifdef MUTATE_ICACHE_BK
  assign new_rd_index = rd_index ^ IC_IDX_W'(1);
`else
  assign new_rd_index = rd_index;
`endif

  icache_arr u_new (
    .clk, .rst_n, .rst_sw_addr, .rd_en, .data_rd_en, .rd_index(new_rd_index), .rd_pc_hi, .rd_b_need, .cmp_valid, .cmp_tag,
    .hit(n_hit), .b_hit(n_b_hit), .has_invalid(n_has_inv), .first_invalid(n_first_inv),
    .repl_way(n_repl_way), .lo_rdata(n_lo), .hi_rdata(n_hi),
    .fdip_peek_index, .fdip_peek_tag, .fdip_peek_hit(n_fp_hit),
    .we, .w_index, .w_way, .w_tag, .w_line, .inv_all,
    .fdip_we, .fdip_w_index, .fdip_w_tag, .fdip_w_line
  );

  assign mismatch_mask = {
    (r_lo        != n_lo),
    (r_hi        != n_hi),
    (r_fp_hit    != n_fp_hit),
    (r_repl_way  != n_repl_way),
    (r_first_inv != n_first_inv),
    (r_has_inv   != n_has_inv),
    (r_b_hit     != n_b_hit),
    (r_hit       != n_hit)
  };
  assign mismatch = |mismatch_mask;
endmodule
`default_nettype wire
EOF

cat > "$OUT/gen/icache_arr_eq.cpp" <<'EOF'
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <random>
#include "Vicache_arr_eq_top.h"
#include "verilated.h"

int main(int argc, char** argv) {
  Verilated::commandArgs(argc, argv);
  auto* top = new Vicache_arr_eq_top;
  std::mt19937_64 rng(0x20261212ULL);

  auto set_line = [&](VlWide<16>& dst) {
    for (int i = 0; i < 16; ++i) dst[i] = uint32_t(rng());
  };

  // Hold reset >= 260 cycles so ttg_sram_1rw INIT_SWEEP clears all 256 sets identically
  top->clk = 0;
  top->rst_n = 0;
  top->rst_sw_addr = 0;
  top->rd_en = 0; top->data_rd_en = 0; top->rd_index = 0; top->rd_pc_hi = 0; top->rd_b_need = 0;
  top->cmp_valid = 0; top->cmp_tag = 0; top->fdip_peek_index = 0; top->fdip_peek_tag = 0;
  top->we = 0; top->w_index = 0; top->w_way = 0; top->w_tag = 0;
  top->inv_all = 0; top->fdip_we = 0; top->fdip_w_index = 0; top->fdip_w_tag = 0;
  set_line(top->w_line); set_line(top->fdip_w_line);

  auto step = [&]() {
    top->clk = 0; top->eval();
    top->clk = 1; top->eval();
  };

  for (int c = 0; c < 265; ++c) {
    top->rst_sw_addr = c;
    step();
  }
  top->rst_sw_addr = 0;

  // Small tag pool (8 tags) & hot set pool to force frequent hits, B-hits, bank switches, SRRIP evictions
  uint32_t tag_pool[8] = {0x12345, 0x12346, 0xABCDE, 0x00001, 0xFFFFF, 0x55555, 0x2468A, 0x77777};
  uint8_t  hot_sets[8] = {0, 1, 2, 3, 127, 128, 254, 255};

  uint64_t cycles = 100000;
  for (uint64_t cyc = 0; cyc < cycles; ++cyc) {
    // Periodic mid-run reset or inv_all
    bool do_rst = (cyc == 30000) || (cyc == 70000);
    if (do_rst) {
      top->rst_n = 0;
      top->rd_en = 0; top->data_rd_en = 0; top->we = 0; top->fdip_we = 0; top->inv_all = 0;
      for (int c = 0; c < 265; ++c) {
        top->rst_sw_addr = c;
        step();
      }
      top->rst_sw_addr = 0;
      continue;
    }
    top->rst_n = 1;

    uint32_t mode = rng() % 100;
    bool use_hot  = (rng() % 100) < 75;
    auto pick_idx = [&]() -> uint8_t { return use_hot ? hot_sets[rng() % 8] : uint8_t(rng() & 0xFF); };
    auto pick_tag = [&]() -> uint32_t { return use_hot ? tag_pool[rng() % 8] : uint32_t(rng() & 0xFFFFF); };

    // Respect icache_arr SVA mutual-exclusion contract:
    //   !(we && eff_fdip_we), !(we && hit_any), !(eff_fdip_we && hit_any), !(we && data_rd_en), !(eff_fdip_we && data_rd_en)
    top->rd_en           = 0;
    top->data_rd_en      = 0;
    top->cmp_valid       = 0;
    top->we              = 0;
    top->fdip_we         = 0;
    top->inv_all         = 0;
    top->rd_index        = pick_idx();
    top->rd_pc_hi        = rng() & 1;
    top->rd_b_need       = rng() & 1;
    top->cmp_tag         = pick_tag();
    top->fdip_peek_index = pick_idx();
    top->fdip_peek_tag   = pick_tag();
    top->w_index         = pick_idx();
    top->w_way           = rng() & 3;
    top->w_tag           = pick_tag();
    top->fdip_w_index    = pick_idx();
    top->fdip_w_tag      = pick_tag();
    set_line(top->w_line);
    set_line(top->fdip_w_line);

    if (mode < 2) {
      top->inv_all = 1;
      // Also test concurrent fdip_we & we under inv_all
      top->fdip_we = rng() & 1;
    } else if (mode < 30) {
      top->we = 1;
      // Test priority we > fdip_we
      top->fdip_we = rng() & 1;
    } else if (mode < 55) {
      top->fdip_we = 1;
    } else {
      top->rd_en      = 1;
      top->cmp_valid  = (rng() % 10) != 0;
      top->data_rd_en = (rng() % 5) != 0;
    }

    top->clk = 0; top->eval();
    if (top->mismatch) {
      std::printf("FAIL icache_arr_eq comb cyc=%llu mask=0x%02x rd_idx=%u pc_hi=%u b_need=%u we=%u fdip_we=%u inv=%u\n",
                  (unsigned long long)cyc, (unsigned)top->mismatch_mask, (unsigned)top->rd_index,
                  (unsigned)top->rd_pc_hi, (unsigned)top->rd_b_need, (unsigned)top->we,
                  (unsigned)top->fdip_we, (unsigned)top->inv_all);
      delete top;
      return 1;
    }
    top->clk = 1; top->eval();
    if (top->mismatch) {
      std::printf("FAIL icache_arr_eq seq cyc=%llu mask=0x%02x\n",
                  (unsigned long long)cyc, (unsigned)top->mismatch_mask);
      delete top;
      return 1;
    }
  }

  std::printf("PASS icache_arr_eq (%llu cycles, A/B wrap/bank/we/fdip_we/inv_all/rst_n, 0 mismatches)\n",
              (unsigned long long)cycles);
  delete top;
  return 0;
}
EOF

SV_SRCS=(
  "$ROOT/rtl/common/ttg_cfg_pkg.sv"
  "$ROOT/rtl/common/sram/ttg_sram_pkg.sv"
  "$ROOT/rtl/common/ttg_first_set.sv"
  "$ROOT/rtl/common/ttg_onehot_to_idx.sv"
  "$ROOT/rtl/common/sram/ttg_sram_1rw.sv"
  "$OUT/gen/ttg_sram_1rw_ref.sv"
  "$ROOT/rtl/frontend/icache/icache_pkg.sv"
  "$ROOT/rtl/frontend/icache/icache_tag_bank.sv"
  "$ROOT/rtl/frontend/icache/icache_arr.sv"
  "$OUT/gen/icache_arr_ref.sv"
  "$OUT/gen/icache_arr_eq_top.sv"
)

verilator --cc --exe --build -j 4 --assert -Wall -Wno-DECLFILENAME --x-initial 0 \
  --top-module icache_arr_eq_top -Mdir "$OUT/obj_ok" \
  -I"$ROOT/rtl/common" "$ROOT/scripts/lint_pkg.vlt" \
  "$OUT/gen/icache_arr_eq.cpp" "${SV_SRCS[@]}" -o icache_arr_eq > "$OUT/build_ok.log" 2>&1 || {
    tail -30 "$OUT/build_ok.log" >&2; exit 1;
  }
"$OUT/obj_ok/icache_arr_eq"

echo "--- icache_arr fault injection (MUTATE_ICACHE_BK=1, must fail) ---"
verilator --cc --exe --build -j 4 --assert -Wall -Wno-DECLFILENAME --x-initial 0 \
  -DMUTATE_ICACHE_BK \
  --top-module icache_arr_eq_top -Mdir "$OUT/obj_mut" \
  -I"$ROOT/rtl/common" "$ROOT/scripts/lint_pkg.vlt" \
  "$OUT/gen/icache_arr_eq.cpp" "${SV_SRCS[@]}" -o icache_arr_eq_mut > "$OUT/build_mut.log" 2>&1 || {
    tail -30 "$OUT/build_mut.log" >&2; exit 1;
  }
if "$OUT/obj_mut/icache_arr_eq_mut" > "$OUT/icache_mut.log" 2>&1; then
  echo "ERROR: icache_arr mutation was NOT caught!" >&2
  exit 1
else
  echo "PASS icache_arr_mutate_caught: $(grep -m1 '^FAIL' "$OUT/icache_mut.log")"
fi
echo "ALL_ARRAY_NORM_EQ_PASS"
