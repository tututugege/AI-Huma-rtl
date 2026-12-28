#!/usr/bin/env bash
# Equivalence, stress & fault-injection test for rtl/isu-3color (Q4_MOD4 + Kunminghu EnqEntry).
#   1. Normal sim (--assert --x-initial unique, NVEC=120000) with all production SVAs active
#   2. -DSYNTHESIS (--x-initial unique, NVEC=120000) verifying synthesis/sim behavioral equivalence
#   3. --fault-inject: 4 targeted runtime mutations (FI-1..FI-4) verifying all fail at runtime (rc!=0 && rc!=2)
set -euo pipefail

ROOT=$(cd "$(dirname "$0")/../.." && pwd)
OUT=${OUT:-$ROOT/build/test_isu_3color_eq}
NVEC=${NVEC:-120000}
DO_FAULT=0

for arg in "$@"; do
  case "$arg" in
    --fault-inject) DO_FAULT=1 ;;
    *) NVEC="$arg" ;;
  esac
done

JOBS=$(getconf _NPROCESSORS_ONLN 2>/dev/null || echo 4)
[ "$JOBS" -gt 16 ] && JOBS=16

PKGS=(
  "$ROOT/rtl/common/ttg_cfg_pkg.sv"
  "$ROOT/rtl/common/ttg_util_pkg.sv"
  "$ROOT/rtl/backend/dispatch/dis_pkg.sv"
  "$ROOT/rtl/backend/isu/isu_pkg.sv"
)
PRIMS=()
while IFS= read -r f; do PRIMS+=("$f"); done < <(find "$ROOT/rtl/common" -maxdepth 1 -name 'ttg_*.sv' ! -name '*_pkg.sv' | sort)

build_and_run() {
  local tag=$1; shift
  local isu_dir=$1; shift
  local nvec_run=$1; shift
  local extra_flags=("$@")
  local dir="$OUT/$tag"
  local isu_srcs=()
  while IFS= read -r f; do isu_srcs+=("$f"); done < <(find "$isu_dir" -maxdepth 1 -name '*.sv' ! -name '*_pkg.sv' | sort)
  rm -rf "$dir" && mkdir -p "$dir"
  verilator --binary --build-jobs "$JOBS" --timing -Wall --x-initial unique -GNVEC="$nvec_run" \
    --top-module eq_top --Mdir "$dir" -I"$ROOT/rtl/common" \
    -Wno-UNUSEDSIGNAL -Wno-UNUSEDPARAM \
    "${extra_flags[@]}" \
    "${PKGS[@]}" "${PRIMS[@]}" "${isu_srcs[@]}" \
    "$ROOT/tests/isu_3color_eq/eq_top.sv" >"$dir/build.log" 2>&1 || { tail -40 "$dir/build.log"; return 2; }
  "$dir/Veq_top"
}

echo "=== [1/2] isu_3color_eq: sim + --assert + --x-initial unique (NVEC=$NVEC) ==="
build_and_run sim "$ROOT/rtl/backend/isu" "$NVEC" --assert

echo "=== [2/2] isu_3color_eq: -DSYNTHESIS + --x-initial unique (NVEC=$NVEC) ==="
build_and_run synth "$ROOT/rtl/backend/isu" "$NVEC" -DSYNTHESIS

if [ "$DO_FAULT" = 1 ]; then
  run_mut() {
    local label=$1; shift
    local file=$1; shift
    local py_code=$1; shift
    local mut="$OUT/mut_${label}"
    rm -rf "$mut" && mkdir -p "$mut"
    cp "$ROOT/rtl/backend/isu"/*.sv "$mut/"
    python3 -c "$py_code" "$mut/$file"
    set +e
    build_and_run "fault_${label}" "$mut" 5000 -DSYNTHESIS
    local rc=$?
    set -e
    echo "FAULT-${label} exit code: $rc"
    if [ "$rc" = 0 ] || [ "$rc" = 2 ]; then
      echo "ERROR: FAULT-${label} did not fail at runtime (rc=$rc)!" >&2
      exit 1
    fi
  }

  echo "=== [FAULT-1] Q4_MOD4: drop same_slot kill on p1 in isu_iq_select.sv ==="
  run_mut f1_same_slot isu_iq_select.sv 'import sys; p=sys.argv[1]; s=open(p).read(); n=s.replace("p1_gsel[k] && !same_slot && p1_goh[k][b]", "p1_gsel[k] && p1_goh[k][b]"); assert n!=s; open(p,"w").write(n)'

  echo "=== [FAULT-2] Q4_MOD4: drop lo_eq0 overlap check on p2 in isu_iq_select.sv ==="
  run_mut f2_lo_eq0 isu_iq_select.sv 'import sys; p=sys.argv[1]; s=open(p).read(); n=s.replace("p2_gv[k] && !(p0_gsel[k] && lo_eq0[k]) && !(p1_gsel[k] && lo_eq1[k])", "p2_gv[k] && !(p1_gsel[k] && lo_eq1[k])"); assert n!=s; open(p,"w").write(n)'

  echo "=== [FAULT-3] EnqEntry: drop prev_enq_fast1 from wait1_d in isu_iq_store.sv ==="
  run_mut f3_pe_wake isu_iq_store.sv 'import sys; p=sys.argv[1]; s=open(p).read(); n=s.replace("~(s1_slow | s1_lsu_wake | s1_fast | prev_enq_fast1[i])", "~(s1_slow | s1_lsu_wake | s1_fast)"); assert n!=s; open(p,"w").write(n)'

  echo "=== [FAULT-4] EnqEntry: drop prev_enq_fast1 from wbbyp1_d in isu_iq_store.sv ==="
  run_mut f4_pe_wbbyp isu_iq_store.sv 'import sys; p=sys.argv[1]; s=open(p).read(); n=s.replace("(|spec1_t1_v) || (|wb_l2_1_m) || wb_s1_slow ||\n                                                 prev_enq_fast1[i]))", "(|spec1_t1_v) || (|wb_l2_1_m) || wb_s1_slow))"); assert n!=s; open(p,"w").write(n)'

  echo "ALL 4 FAULT INJECTIONS PASSED (all caught at runtime!)"
fi
