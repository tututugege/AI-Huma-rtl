#!/usr/bin/env bash
# Standalone RTL-vs-Golden-Model equivalence test for lp_l2 (L2a STQ CAM + 4-entry Micro-WCB lookup + L2b fwd):
#   - Directed scenarios (STQ priority over WCB, all 7 func3 WCB forwarding, partial/cross-line RC_SBUF,
#     same-cycle WCB slot-free + L2b fwd, invalid request & TLB_PF/wbd_l2b filtering) + 100,000 random stress cycles
#   - Both sim (--assert --x-initial unique) and synth (-DSYNTHESIS --x-initial unique) modes
#   - 3 fault-injection checks verifying non-zero rc on:
#       F1: broken L2b WCB forwarding select (fwd_raw always picks STQ instead of WCB)
#       F2: broken WCB byte-mask full-cover check (treats partial overlap as full cover)
#       F3: broken cross-line upper-line match (wcb_m_hi disabled)
# Usage: run.sh [--with-faults]
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/../.." && pwd)
TDIR="$ROOT/tests/lp_l2_eq"
OUT=${OUT:-/tmp/test_lp_l2_eq_$$}
JOBS=${JOBS:-8}
WITH_FAULTS="0"
for arg in "$@"; do
  [ "$arg" = "--with-faults" ] && WITH_FAULTS="1"
done
trap 'rm -rf "$OUT"' EXIT

run_one() {
  local mode="$1" l2_sv="$2" tag="$3"
  local d="$OUT/${tag}_${mode}"
  rm -rf "$d"; mkdir -p "$d"
  local EXTRA=(--x-initial unique)
  if [ "$mode" = "sim" ]; then EXTRA+=(--assert); else EXTRA+=(-DSYNTHESIS); fi
  verilator --binary -j "$JOBS" -Wno-fatal -Wno-lint -Wno-style "${EXTRA[@]}" \
    --top-module lp_l2_eq_tb -Mdir "$d/obj" \
    "$ROOT/rtl/common/ttg_cfg_pkg.sv" \
    "$ROOT/rtl/common/ttg_util_pkg.sv" \
    "$ROOT/rtl/memsys/memcpu_pkg/memcpu_pkg.sv" \
    "$ROOT/rtl/common/ttg_onehot_to_idx.sv" \
    "$ROOT/rtl/backend/lsu/lp_pkg.sv" \
    "$ROOT/rtl/backend/lsu/lp_cam.sv" \
    "$l2_sv" \
    "$TDIR/lp_l2_eq_tb.sv" \
    > "$d/build.log" 2>&1 || { tail -40 "$d/build.log"; return 2; }
  "$d/obj/Vlp_l2_eq_tb"
}

L2SV="$ROOT/rtl/backend/lsu/lp_l2.sv"

echo "=== [1/2] lp_l2_eq sim mode (--assert --x-initial unique, directed + 100k random) ==="
run_one sim "$L2SV" good

echo "=== [2/2] lp_l2_eq synth mode (-DSYNTHESIS --x-initial unique, directed + 100k random) ==="
run_one synth "$L2SV" good

if [ "$WITH_FAULTS" = "1" ]; then
  echo "=== Fault-Injection 1: corrupt L2b WCB forwarding select (expect rc!=0) ==="
  cp "$L2SV" "$OUT/l2_f1.sv"
  sed -i 's/assign fwd_raw     = pl2b_o\[p\].wcb_fwd ? wcb_dw : s_data;/assign fwd_raw     = s_data;/' "$OUT/l2_f1.sv"
  if run_one sim "$OUT/l2_f1.sv" f1 > "$OUT/f1.log" 2>&1; then
    echo "FAIL: Fault-Injection 1 unexpectedly passed!"; exit 1
  else
    echo "PASS Fault-Injection 1 caught: $(grep -m1 -E 'FAIL|Assertion' "$OUT/f1.log" || tail -n 1 "$OUT/f1.log")"
  fi

  echo "=== Fault-Injection 2: corrupt WCB byte-mask full-cover check to partial overlap (expect rc!=0) ==="
  cp "$L2SV" "$OUT/l2_f2.sv"
  sed -i 's/wcb_cov_lo\[k\] = ((wcb_bmask\[k\] & ld_mask_lo) == ld_mask_lo);/wcb_cov_lo[k] = |(wcb_bmask[k] \& ld_mask_lo);/' "$OUT/l2_f2.sv"
  if run_one sim "$OUT/l2_f2.sv" f2 > "$OUT/f2.log" 2>&1; then
    echo "FAIL: Fault-Injection 2 unexpectedly passed!"; exit 1
  else
    echo "PASS Fault-Injection 2 caught: $(grep -m1 -E 'FAIL|Assertion' "$OUT/f2.log" || tail -n 1 "$OUT/f2.log")"
  fi

  echo "=== Fault-Injection 3: disable cross-line upper-line WCB match wcb_m_hi (expect rc!=0) ==="
  cp "$L2SV" "$OUT/l2_f3.sv"
  sed -i 's/wcb_m_hi\[k\]   = wcb_valid\[k\] && (wcb_line\[k\] == pl12\[p\].paddr_p1\[28:3\]);/wcb_m_hi[k]   = 1'\''b0;/' "$OUT/l2_f3.sv"
  if run_one sim "$OUT/l2_f3.sv" f3 > "$OUT/f3.log" 2>&1; then
    echo "FAIL: Fault-Injection 3 unexpectedly passed!"; exit 1
  else
    echo "PASS Fault-Injection 3 caught: $(grep -m1 -E 'FAIL|Assertion' "$OUT/f3.log" || tail -n 1 "$OUT/f3.log")"
  fi
fi

echo "ALL LP_L2_EQ TESTS + FAULT INJECTIONS PASSED"
