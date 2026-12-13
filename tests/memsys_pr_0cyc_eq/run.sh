#!/usr/bin/env bash
# Cycle-by-cycle equivalence test of modified l2_cache & l3_cache (rtl/memsys-pr-0cyc)
# vs frozen 2f1a3a2 reference snapshots, in both sim (--assert --x-initial unique)
# and synth (-DSYNTHESIS --x-initial unique) modes, plus 3 fault-injection checks.
#   usage: run.sh [cycles=60000] [modes="sim synth"] [--with-faults]
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/../.." && pwd)
TDIR="$ROOT/tests/memsys_pr_0cyc_eq"
OUT=${OUT:-/tmp/test_memsys_pr_0cyc_eq_$$}
NCYC=${1:-60000}
MODES=${2:-"sim synth"}
WITH_FAULTS="0"
for arg in "$@"; do
  [ "$arg" = "--with-faults" ] && WITH_FAULTS="1"
done
JOBS=$(getconf _NPROCESSORS_ONLN 2>/dev/null || echo 4)
[ "$JOBS" -gt 16 ] && JOBS=16
trap 'rm -rf "$OUT"' EXIT

run_l2() {
  local mode="$1" l2_cache_sv="$2" l2_bank_sv="$3" tag="$4" cyc="$5"
  local d="$OUT/l2_${tag}_${mode}"
  rm -rf "$d"; mkdir -p "$d"
  local EXTRA=(--x-initial unique)
  if [ "$mode" = "sim" ]; then EXTRA+=(--assert); else EXTRA+=(-DSYNTHESIS); fi
  verilator --binary -j "$JOBS" -Wno-fatal -Wno-lint -Wno-style "${EXTRA[@]}" \
    --top-module eq_l2_top -GNCYC="$cyc" -Mdir "$d/obj" \
    "$ROOT/rtl/common/ttg_cfg_pkg.sv" \
    "$ROOT/rtl/common/ttg_util_pkg.sv" \
    "$ROOT/rtl/common/ttg_first_set.sv" \
    "$ROOT/rtl/common/ttg_onehot_to_idx.sv" \
    "$ROOT/rtl/common/ttg_popcount.sv" \
    "$ROOT/rtl/common/ttg_onehot_mux.sv" \
    "$ROOT/rtl/common/sram/ttg_sram_pkg.sv" \
    "$ROOT/rtl/common/sram/ttg_sram_1rw.sv" \
    "$ROOT/rtl/memsys/l2_cache/l2_pkg.sv" \
    "$ROOT/rtl/memsys/l2_cache/l2_pfq.sv" \
    "$ROOT/rtl/memsys/l2_cache/l2_bop.sv" \
    "$ROOT/rtl/memsys/l2_cache/l2_bingo_agt.sv" \
    "$ROOT/rtl/memsys/l2_cache/l2_bingo_pht.sv" \
    "$ROOT/rtl/memsys/l2_cache/l2_bingo.sv" \
    "$TDIR/l2_bank_ref.sv" \
    "$TDIR/l2_cache_ref.sv" \
    "$l2_bank_sv" \
    "$l2_cache_sv" \
    "$TDIR/eq_l2_top.sv" \
    > "$d/build.log" 2>&1 || { tail -40 "$d/build.log"; return 2; }
  "$d/obj/Veq_l2_top"
}

run_l3() {
  local mode="$1" l3_cache_sv="$2" l3_slice_sv="$3" tag="$4" cyc="$5"
  local d="$OUT/l3_${tag}_${mode}"
  rm -rf "$d"; mkdir -p "$d"
  local EXTRA=(--x-initial unique)
  if [ "$mode" = "sim" ]; then EXTRA+=(--assert); else EXTRA+=(-DSYNTHESIS); fi
  verilator --binary -j "$JOBS" -Wno-fatal -Wno-lint -Wno-style "${EXTRA[@]}" \
    --top-module eq_l3_top -GNCYC="$cyc" -Mdir "$d/obj" \
    "$ROOT/rtl/common/ttg_first_set.sv" \
    "$ROOT/rtl/common/ttg_onehot_to_idx.sv" \
    "$ROOT/rtl/common/sram/ttg_sram_pkg.sv" \
    "$ROOT/rtl/common/sram/ttg_sram_1rw.sv" \
    "$ROOT/rtl/memsys/l3_cache/l3_pkg.sv" \
    "$ROOT/rtl/memsys/l3_cache/l3_stream_pf.sv" \
    "$TDIR/l3_slice_ref.sv" \
    "$TDIR/l3_cache_ref.sv" \
    "$l3_slice_sv" \
    "$l3_cache_sv" \
    "$TDIR/eq_l3_top.sv" \
    > "$d/build.log" 2>&1 || { tail -40 "$d/build.log"; return 2; }
  "$d/obj/Veq_l3_top"
}

for mode in $MODES; do
  echo "=== L2 EQ [$mode] NCYC=$NCYC ==="
  run_l2 "$mode" "$ROOT/rtl/memsys/l2_cache/l2_cache.sv" "$ROOT/rtl/memsys/l2_cache/l2_bank.sv" "clean" "$NCYC"
  echo "=== L3 EQ [$mode] NCYC=$NCYC ==="
  run_l3 "$mode" "$ROOT/rtl/memsys/l3_cache/l3_cache.sv" "$ROOT/rtl/memsys/l3_cache/l3_slice.sv" "clean" "$NCYC"
done

if [ "$WITH_FAULTS" = "1" ]; then
  mkdir -p "$OUT/faults"

  echo "=== FAULT 1: L2 VQD dn_w_beat inversion (must fail rc=1) ==="
  python3 - "$ROOT/rtl/memsys/l2_cache/l2_bank.sv" "$OUT/faults/l2_bank_f1.sv" <<'PY'
import sys, pathlib
s = pathlib.Path(sys.argv[1]).read_text()
old = "assign dn_w_data   = dn_w_beat ? vqd_wdata_q[dn_w_slot][511:256] : vqd_wdata_q[dn_w_slot][255:0];"
new = "assign dn_w_data   = (~dn_w_beat) ? vqd_wdata_q[dn_w_slot][511:256] : vqd_wdata_q[dn_w_slot][255:0];"
assert old in s, "fault1 target not found"
pathlib.Path(sys.argv[2]).write_text(s.replace(old, new, 1))
PY
  if run_l2 "sim" "$ROOT/rtl/memsys/l2_cache/l2_cache.sv" "$OUT/faults/l2_bank_f1.sv" "f1" 10000; then
    echo "ERROR: FAULT 1 was NOT caught!" >&2; exit 1
  else
    echo "FAULT 1 CAUGHT (rc=1 as expected)"
  fi

  echo "=== FAULT 2: L3 homogeneous slice_id_i stuck at 0 (must fail rc=1) ==="
  python3 - "$ROOT/rtl/memsys/l3_cache/l3_cache.sv" "$OUT/faults/l3_cache_f2.sv" <<'PY'
import sys, pathlib
s = pathlib.Path(sys.argv[1]).read_text()
old = ".slice_id_i      (L3_SLICE_W'(s)),"
new = ".slice_id_i      (L3_SLICE_W'(0)),"
assert old in s, "fault2 target not found"
pathlib.Path(sys.argv[2]).write_text(s.replace(old, new, 1))
PY
  if run_l3 "sim" "$OUT/faults/l3_cache_f2.sv" "$ROOT/rtl/memsys/l3_cache/l3_slice.sv" "f2" 15000; then
    echo "ERROR: FAULT 2 was NOT caught!" >&2; exit 1
  else
    echo "FAULT 2 CAUGHT (rc=1 as expected)"
  fi

  echo "=== FAULT 3: L3 VQD dn_w_beat inversion (must fail rc=1) ==="
  python3 - "$ROOT/rtl/memsys/l3_cache/l3_slice.sv" "$OUT/faults/l3_slice_f3.sv" <<'PY'
import sys, pathlib
s = pathlib.Path(sys.argv[1]).read_text()
old = "assign dn_w_data   = dn_w_beat ? vqd_wdata_q[dn_w_slot][511:256] : vqd_wdata_q[dn_w_slot][255:0];"
new = "assign dn_w_data   = (~dn_w_beat) ? vqd_wdata_q[dn_w_slot][511:256] : vqd_wdata_q[dn_w_slot][255:0];"
assert old in s, "fault3 target not found"
pathlib.Path(sys.argv[2]).write_text(s.replace(old, new, 1))
PY
  if run_l3 "sim" "$ROOT/rtl/memsys/l3_cache/l3_cache.sv" "$OUT/faults/l3_slice_f3.sv" "f3" 15000; then
    echo "ERROR: FAULT 3 was NOT caught!" >&2; exit 1
  else
    echo "FAULT 3 CAUGHT (rc=1 as expected)"
  fi

  echo "=== FAULT 4: L2 post-dp2_q bypass shift disabled (must fail rc=1) ==="
  python3 - "$ROOT/rtl/memsys/l2_cache/l2_bank.sv" "$OUT/faults/l2_bank_f4.sv" <<'PY'
import sys, pathlib
s = pathlib.Path(sys.argv[1]).read_text()
old = "dp2_data_eff = dp2_q.is_bypass ? (dp2_q.data >> {dp2_q.addr_off, 3'b000}) : dp2_q.data;"
new = "dp2_data_eff = dp2_q.data;"
assert old in s, "fault4 target not found"
pathlib.Path(sys.argv[2]).write_text(s.replace(old, new, 1))
PY
  if run_l2 "sim" "$ROOT/rtl/memsys/l2_cache/l2_cache.sv" "$OUT/faults/l2_bank_f4.sv" "f4" 10000; then
    echo "ERROR: FAULT 4 was NOT caught!" >&2; exit 1
  else
    echo "FAULT 4 CAUGHT (rc=1 as expected)"
  fi
fi
