#!/usr/bin/env bash
# S1a u_ah_ex_tage (Folded 2-Slot + 2-Bank Write-Wins 1RW) 100k-Cycle Equivalence, SVA & Fault-Injection Gate
# Runs:
#   1) Clean sim build (SVA + ASSERT + X-init) -> PASS
#   2) Clean -DSYNTHESIS build -> PASS
#   3) FI1: drop rd_sup0[0] suppression on bank conflict -> MUST FAIL (1RW !(re && we) SVA)
#   4) FI2: disable tag MSB XOR (tag_msb_inv) in bpu_types_pkg.sv -> MUST FAIL (folded slot 2/3 eq)
#   5) FI3: corrupt rst_wmask slot selection in bpu_ftb_ex_tage.sv -> MUST FAIL (uhi reset eq)
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
OUT="${1:-$ROOT/build/s1a_extage_eq}"
JOBS="${JOBS:-4}"
rm -rf "$OUT" && mkdir -p "$OUT/mut"

SRCS=(
  "$ROOT/rtl/common/ttg_cfg_pkg.sv"
  "$ROOT/rtl/common/ttg_util_pkg.sv"
  "$ROOT/rtl/common/sram/ttg_sram_pkg.sv"
  "$ROOT/rtl/common/sram/ttg_sram_1rw.sv"
  "$ROOT/rtl/common/ttg_first_set.sv"
  "$ROOT/rtl/common/ttg_onehot_to_idx.sv"
  "$ROOT/rtl/common/ttg_onehot_mux.sv"
  "$ROOT/rtl/common/ttg_pick_k.sv"
  "$ROOT/rtl/frontend/bpu/bpu_pkg.sv"
  "$ROOT/rtl/frontend/bpu/bpu_stage_pkg.sv"
  "$ROOT/rtl/frontend/bpu/bpu_types_pkg.sv"
  "$ROOT/rtl/frontend/bpu/bpu_sram_1rw_banked.sv"
  "$ROOT/rtl/frontend/bpu/bpu_ftb_ex_tage.sv"
  "$ROOT/rtl/frontend/bpu/bpu_eval.sv"
  "$SCRIPT_DIR/eq_top.sv"
)

run_case() {
  local name="$1"; shift
  local expect_fail="$1"; shift
  local mdir="$OUT/obj_$name"
  verilator --binary --timing --assert --x-initial unique --x-assign unique \
    -Wno-INITIALDLY -Wno-BLKSEQ -Wno-TIMESCALEMOD -Wno-fatal \
    --top-module s1a_extage_eq_top -Mdir "$mdir" -j "$JOBS" "$@" -o "sim_$name" \
    > "$OUT/build_$name.log" 2>&1 || { tail -n 30 "$OUT/build_$name.log"; exit 1; }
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
    echo "PASS [$name]: fault caught as expected (rc=$rc: $(grep -E 'FAIL|Assertion|Error|Fatal|violation' "$OUT/run_$name.log" | head -n 1))"
  fi
}

echo "=== [1/5] Clean simulation (SVA + ASSERT + X-init) ==="
run_case sim 0 "${SRCS[@]}"

echo "=== [2/5] Clean -DSYNTHESIS build ==="
run_case synth 0 -DSYNTHESIS "${SRCS[@]}"

echo "=== [3/5] FI1: drop rd_sup0[0] write-wins suppression (must fail 1RW SVA) ==="
run_case fi1_drop_rd_sup 1 -DFI_DROP_RD_SUP "${SRCS[@]}"

echo "=== [4/5] FI2: disable tag MSB fold XOR in bpu_types_pkg.sv (must fail folded slot 2/3 eq) ==="
sed 's/\^ tag_msb_inv/^ 1'\''b0/' "$ROOT/rtl/frontend/bpu/bpu_types_pkg.sv" > "$OUT/mut/bpu_types_pkg_fi2.sv"
SRCS_FI2=("${SRCS[@]/$ROOT\/rtl\/frontend\/bpu\/bpu_types_pkg.sv/$OUT/mut/bpu_types_pkg_fi2.sv}")
run_case fi2_no_tag_fold 1 "${SRCS_FI2[@]}"

echo "=== [5/5] FI3: force rst_wmask to slot 0 only in bpu_ftb_ex_tage.sv (must fail uhi reset eq) ==="
sed 's/int'\''(rst_sl_eff) \* 16 + 15/15/' "$ROOT/rtl/frontend/bpu/bpu_ftb_ex_tage.sv" > "$OUT/mut/bpu_ftb_ex_tage_fi3.sv"
SRCS_FI3=("${SRCS[@]/$ROOT\/rtl\/frontend\/bpu\/bpu_ftb_ex_tage.sv/$OUT/mut/bpu_ftb_ex_tage_fi3.sv}")
run_case fi3_bad_rst_slot 1 "${SRCS_FI3[@]}"

echo "ALL 5/5 s1a_extage_eq GATES PASSED!"
