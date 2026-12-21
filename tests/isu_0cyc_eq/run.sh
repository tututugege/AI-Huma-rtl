#!/usr/bin/env bash
# Full-module cycle-exact equivalence + fault-injection test for rtl/backend/isu (rtl/isu-0cyc vs main 2f1a3a2).
# Runs:
#   1. Normal sim (--assert --x-initial unique) with all `ifndef SYNTHESIS SVA assertions active
#   2. -DSYNTHESIS (--x-initial unique) verifying synthesis/sim behavioral equivalence
#   3. Fault injection (if --fault-inject): mutates Knife 1 (8-ch L1/L2 CAM), Knife 2 (NP-bit RR count),
#      Knife 4 (free_oh write-slot), and Knife 5 (upper-tri age)
#      and verifies ALL fail at runtime (exit code 1, not compile failure).
set -euo pipefail

ROOT=$(cd "$(dirname "$0")/../.." && pwd)
OUT=${OUT:-$ROOT/build/test_isu_0cyc_eq}
NVEC=${NVEC:-200000}
DO_FAULT=0

for arg in "$@"; do
  case "$arg" in
    --fault-inject) DO_FAULT=1 ;;
    *) NVEC="$arg" ;;
  esac
done

PKGS=(
  "$ROOT/rtl/common/ttg_cfg_pkg.sv"
  "$ROOT/rtl/common/ttg_util_pkg.sv"
  "$ROOT/rtl/backend/dispatch/dis_pkg.sv"
  "$ROOT/rtl/backend/isu/isu_pkg.sv"
)
PRIMS=()
while IFS= read -r f; do PRIMS+=("$f"); done < <(find "$ROOT/rtl/common" -maxdepth 1 -name 'ttg_*.sv' ! -name '*_pkg.sv' | sort)
REF_SRCS=()
while IFS= read -r f; do REF_SRCS+=("$f"); done < <(find "$ROOT/tests/isu_0cyc_eq/ref" -name 'ref_*.sv' | sort)

build_and_run() {
  local tag=$1; shift
  local isu_dir=$1; shift
  local nvec_run=$1; shift
  local extra_flags=("$@")
  local dir="$OUT/$tag"
  local new_srcs=()
  while IFS= read -r f; do new_srcs+=("$f"); done < <(find "$isu_dir" -maxdepth 1 -name '*.sv' ! -name '*_pkg.sv' | sort)
  rm -rf "$dir" && mkdir -p "$dir"
  verilator --binary --build-jobs 16 --timing -Wall --x-initial unique -GNVEC="$nvec_run" \
    --top-module eq_top --Mdir "$dir" -I"$ROOT/rtl/common" \
    -Wno-UNUSEDSIGNAL -Wno-UNUSEDPARAM \
    "${extra_flags[@]}" \
    "${PKGS[@]}" "${PRIMS[@]}" "${new_srcs[@]}" "${REF_SRCS[@]}" \
    "$ROOT/tests/isu_0cyc_eq/eq_top.sv" >"$dir/build.log" 2>&1 || { tail -40 "$dir/build.log"; return 2; }
  "$dir/Veq_top"
}

echo "=== [1/2] isu_0cyc_eq: sim + --assert + --x-initial unique (NVEC=$NVEC) ==="
build_and_run sim "$ROOT/rtl/backend/isu" "$NVEC" --assert

echo "=== [2/2] isu_0cyc_eq: -DSYNTHESIS + --x-initial unique (NVEC=$NVEC) ==="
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
    build_and_run "fault_${label}" "$mut" 20000 -DSYNTHESIS
    local rc=$?
    set -e
    echo "FAULT-${label} exit code: $rc"
    if [ "$rc" = 0 ] || [ "$rc" = 2 ]; then
      echo "ERROR: FAULT-${label} did not fail at runtime (rc=$rc)!" >&2
      exit 1
    fi
  }

  echo "=== [FAULT-1] Knife 1: drop s1_lsu_wake in isu_iq_store.sv ==="
  run_mut k1 isu_iq_store.sv 'import sys; p=sys.argv[1]; s=open(p).read(); n=s.replace("~(s1_slow | s1_lsu_wake | s1_fast)", "~(s1_slow | s1_fast)"); assert n!=s; open(p,"w").write(n)'

  echo "=== [FAULT-2] Knife 2: drop rr_park_ret in isu_iq.sv ==="
  run_mut k2 isu_iq.sv 'import sys; p=sys.argv[1]; s=open(p).read(); n=s.replace("rr_park_ret[p]    = act && !cn;", "rr_park_ret[p]    = 1'\''b0;"); assert n!=s; open(p,"w").write(n)'

  echo "=== [FAULT-4] Knife 4: drop write_slot gate on slot_cap_q in isu_iq.sv ==="
  run_mut k4 isu_iq.sv 'import sys; p=sys.argv[1]; s=open(p).read(); n=s.replace("assign nxt   = write_slot[i] ? nxt_v : slot_cap_q[i];", "assign nxt   = slot_cap_q[i];"); assert n!=s; open(p,"w").write(n)'

  echo "=== [FAULT-5] Knife 5: invert lower-tri age readout in isu_age_matrix.sv ==="
  run_mut k5 isu_age_matrix.sv 'import sys; p=sys.argv[1]; s=open(p).read(); n=s.replace("assign older[i][j] = ~u_q[PIDX];", "assign older[i][j] = u_q[PIDX];"); assert n!=s; open(p,"w").write(n)'

  echo "ALL 4 FAULT INJECTIONS PASSED (all caught at runtime!)"
fi
