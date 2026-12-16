#!/usr/bin/env bash
# Directed + 100k-cycle randomized equivalence test + fault injection for Wave 1B MemSys Prefetchers:
#   - P0-4: rtl/memsys/l3_cache/l3_stream_pf.sv
#   - P0-2: rtl/memsys/l2_cache/l2_bingo_agt.sv
# Runs sim (--assert --x-initial unique) and synth (-DSYNTHESIS --x-initial unique) modes,
# plus 3 fault injections (1 in l3_stream_pf, 2 in l2_bingo_agt) verifying runtime rc==1 in BOTH sim & synth.
#   usage: run.sh [ncyc=100000] [--with-faults]
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/../.." && pwd)
TDIR="$ROOT/tests/memsys_pf_w1_eq"
OUT=${OUT:-/tmp/test_memsys_pf_w1_eq_$$}
NCYC=${1:-100000}
WITH_FAULTS="0"
for arg in "$@"; do
  [ "$arg" = "--with-faults" ] && WITH_FAULTS="1"
done
JOBS=${JOBS:-4}
trap 'rm -rf "$OUT"' EXIT

run_one() {
  local mode="$1" l3_sv="$2" bg_sv="$3" tag="$4" cyc="$5"
  local d="$OUT/${tag}_${mode}"
  rm -rf "$d"; mkdir -p "$d"
  local EXTRA=(--x-initial unique)
  if [ "$mode" = "sim" ]; then EXTRA+=(--assert); else EXTRA+=(-DSYNTHESIS); fi
  verilator --binary -j "$JOBS" -Wno-fatal -Wno-lint -Wno-style "${EXTRA[@]}" \
    --top-module memsys_pf_w1_tb -GNCYC="$cyc" -Mdir "$d/obj" \
    "$ROOT/rtl/common/ttg_first_set.sv" \
    "$ROOT/rtl/common/ttg_onehot_to_idx.sv" \
    "$ROOT/rtl/common/ttg_onehot_mux.sv" \
    "$ROOT/rtl/memsys/l3_cache/l3_pkg.sv" \
    "$ROOT/rtl/memsys/l2_cache/l2_pkg.sv" \
    "$l3_sv" \
    "$bg_sv" \
    "$TDIR/memsys_pf_w1_tb.sv" \
    > "$d/build.log" 2>&1 || { echo "BUILD_FAIL ($tag/$mode)"; tail -40 "$d/build.log"; return 2; }
  "$d/obj/Vmemsys_pf_w1_tb"
}

mutate_file() {
  local src="$1" dst="$2" old="$3" new="$4"
  python3 - "$src" "$dst" "$old" "$new" <<'PY'
import sys
src, dst, old, new = sys.argv[1:5]
data = open(src).read()
assert old in data, f"Pattern not found in {src}: {old!r}"
open(dst, "w").write(data.replace(old, new, 1))
PY
}

check_fault() {
  local name="$1" fm="$2" l3_sv="$3" bg_sv="$4" tag="$5"
  set +e
  run_one "$fm" "$l3_sv" "$bg_sv" "${tag}_${fm}" 2000 > "$OUT/${tag}_${fm}.log" 2>&1
  local rc=$?
  set -e
  if [ "$rc" -eq 0 ]; then
    echo "FAIL: $name ($fm) unexpectedly passed (rc=0)!"; exit 1
  elif [ "$rc" -eq 2 ]; then
    echo "FAIL: $name ($fm) failed to compile (rc=2)!"; cat "$OUT/${tag}_${fm}.log"; exit 1
  elif ! grep -qE 'FAIL \[|Assertion failed|assert' "$OUT/${tag}_${fm}.log"; then
    echo "FAIL: $name ($fm) exited rc=$rc without expected runtime FAIL/Assertion!"; cat "$OUT/${tag}_${fm}.log"; exit 1
  else
    echo "PASS $name ($fm) caught (rc=$rc): $(grep -m1 -E 'FAIL \[|Assertion failed|assert' "$OUT/${tag}_${fm}.log")"
  fi
}

echo "=== [1/2] memsys_pf_w1_tb sim mode (--assert --x-initial unique, NCYC=$NCYC) ==="
run_one sim "$ROOT/rtl/memsys/l3_cache/l3_stream_pf.sv" "$ROOT/rtl/memsys/l2_cache/l2_bingo_agt.sv" good "$NCYC"

echo "=== [2/2] memsys_pf_w1_tb synth mode (-DSYNTHESIS --x-initial unique, NCYC=$NCYC) ==="
run_one synth "$ROOT/rtl/memsys/l3_cache/l3_stream_pf.sv" "$ROOT/rtl/memsys/l2_cache/l2_bingo_agt.sv" good "$NCYC"

if [ "$WITH_FAULTS" = "1" ]; then
  echo "=== Fault-Injection 1 (l3_stream_pf): disable s1_haz_same_ent squash ==="
  mutate_file "$ROOT/rtl/memsys/l3_cache/l3_stream_pf.sv" "$OUT/l3_f1.sv" \
    "s1_haz_same_ent  = s2_v_q && s1_hit_any && (s1_hit_idx == s2_wr_idx);" \
    "s1_haz_same_ent  = 1'b0;"
  check_fault "Fault-Injection 1" sim   "$OUT/l3_f1.sv" "$ROOT/rtl/memsys/l2_cache/l2_bingo_agt.sv" f1
  check_fault "Fault-Injection 1" synth "$OUT/l3_f1.sv" "$ROOT/rtl/memsys/l2_cache/l2_bingo_agt.sv" f1

  echo "=== Fault-Injection 2 (l2_bingo_agt): break evict_q > a_match priority ==="
  mutate_file "$ROOT/rtl/memsys/l2_cache/l2_bingo_agt.sv" "$OUT/bg_f2.sv" \
    "assign ev_blocks_trig = evict_v_q && (treg == evict_reg_q);" \
    "assign ev_blocks_trig = 1'b0;"
  check_fault "Fault-Injection 2" sim   "$ROOT/rtl/memsys/l3_cache/l3_stream_pf.sv" "$OUT/bg_f2.sv" f2
  check_fault "Fault-Injection 2" synth "$ROOT/rtl/memsys/l3_cache/l3_stream_pf.sv" "$OUT/bg_f2.sv" f2

  echo "=== Fault-Injection 3 (l2_bingo_agt): break double-commit guard agt_v_ev[a_vict] ==="
  mutate_file "$ROOT/rtl/memsys/l2_cache/l2_bingo_agt.sv" "$OUT/bg_f3.sv" \
    "pr_cmt_v    = do_promote && agt_v_ev[a_vict]" \
    "pr_cmt_v    = do_promote && agt_v_q[a_vict]"
  check_fault "Fault-Injection 3" sim   "$ROOT/rtl/memsys/l3_cache/l3_stream_pf.sv" "$OUT/bg_f3.sv" f3
  check_fault "Fault-Injection 3" synth "$ROOT/rtl/memsys/l3_cache/l3_stream_pf.sv" "$OUT/bg_f3.sv" f3
fi

echo "ALL MEMSYS_PF_W1 TESTS PASSED"
