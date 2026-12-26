#!/usr/bin/env bash
# S4a 1RW ICache Tag SRAM Directed + 100k-Cycle Randomized Equivalence & Fault-Injection Gate
# Runs:
#   1) Clean sim build (SVA + ASSERT + X-init) -> PASS
#   2) Clean -DSYNTHESIS build -> PASS
#   3) FI1: bypass dem_rd_req blocking fdip_peek_rd_gnt -> MUST FAIL (SVA/mismatch)
#   4) FI2: disable inv_all valid_q clear -> MUST FAIL (D3/equiv)
#   5) FI3: drive simultaneous re=1 && we=1 on icache_tag_bank -> MUST FAIL (1RW SVA)
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
OUT="${1:-$ROOT/build/s4a_icache_tag_eq}"
rm -rf "$OUT" && mkdir -p "$OUT/mut"

SRCS=(
  "$ROOT/rtl/common/ttg_cfg_pkg.sv"
  "$ROOT/rtl/common/ttg_util_pkg.sv"
  "$ROOT/rtl/common/sram/ttg_sram_pkg.sv"
  "$ROOT/rtl/common/sram/ttg_rst_sweep.sv"
  "$ROOT/rtl/common/sram/ttg_sram_1rw.sv"
  "$ROOT/rtl/common/ttg_first_set.sv"
  "$ROOT/rtl/common/ttg_onehot_to_idx.sv"
  "$ROOT/rtl/frontend/icache/icache_pkg.sv"
  "$ROOT/rtl/frontend/icache/icache_tag_bank.sv"
  "$ROOT/rtl/frontend/icache/icache_arr.sv"
  "$ROOT/rtl/frontend/icache/icache_fdip.sv"
  "$SCRIPT_DIR/eq_top.sv"
)

run_case() {
  local name="$1"; shift
  local expect_fail="$1"; shift
  local mdir="$OUT/obj_$name"
  verilator --binary --timing --assert --x-initial unique --x-assign unique \
    -Wno-INITIALDLY -Wno-BLKSEQ -Wno-TIMESCALEMOD \
    --top-module s4a_icache_tag_eq_top -Mdir "$mdir" -j 4 "$@" -o "sim_$name" \
    > "$OUT/build_$name.log" 2>&1
  set +e
  "$mdir/sim_$name" > "$OUT/run_$name.log" 2>&1
  local rc=$?
  set -e
  if [ "$expect_fail" -eq 0 ]; then
    if [ "$rc" -ne 0 ]; then
      echo "FAIL [$name]: expected PASS but rc=$rc"
      tail -n 30 "$OUT/run_$name.log"
      exit 1
    fi
    echo "PASS [$name]: $(grep -E 'PASS |COV ' "$OUT/run_$name.log" | tr '\n' ' ')"
  else
    if [ "$rc" -eq 0 ]; then
      echo "FAIL [$name]: fault injection unexpectedly PASSED!"
      tail -n 20 "$OUT/run_$name.log"
      exit 1
    fi
    echo "PASS [$name]: fault caught as expected (rc=$rc: $(grep -E 'FAIL|Assertion|Error|Fatal' "$OUT/run_$name.log" | head -n 1))"
  fi
}

echo "=== [1/5] Clean simulation (SVA + ASSERT + X-init) ==="
run_case sim 0 "${SRCS[@]}"

echo "=== [2/5] Clean -DSYNTHESIS build ==="
run_case synth 0 -DSYNTHESIS "${SRCS[@]}"

echo "=== [3/5] FI1: drop dem_rd_req from fdip_peek_rd_gnt (must fail) ==="
sed 's/!dem_rd_req\[fp_rd_bk\] && /1'\''b1 \&\& /' "$ROOT/rtl/frontend/icache/icache_arr.sv" > "$OUT/mut/icache_arr_fi1.sv"
SRCS_FI1=("${SRCS[@]/$ROOT\/rtl\/frontend\/icache\/icache_arr.sv/$OUT/mut/icache_arr_fi1.sv}")
run_case fi1_no_defer 1 "${SRCS_FI1[@]}"

echo "=== [4/5] FI2: disable inv_all valid_q clear in icache_tag_bank (must fail) ==="
sed 's/if (!rst_n || inv_all)/if (!rst_n)/' "$ROOT/rtl/frontend/icache/icache_tag_bank.sv" > "$OUT/mut/icache_tag_bank_fi2.sv"
SRCS_FI2=("${SRCS[@]/$ROOT\/rtl\/frontend\/icache\/icache_tag_bank.sv/$OUT/mut/icache_tag_bank_fi2.sv}")
run_case fi2_no_fence 1 "${SRCS_FI2[@]}"

echo "=== [5/5] FI3: simultaneous re=1 && we=1 on icache_tag_bank (must fail 1RW SVA) ==="
run_case fi3_re_we_sva 1 -DFI_ALLOW_RE_WE "${SRCS[@]}"

echo "ALL 5/5 s4a_icache_tag_eq GATES PASSED!"
