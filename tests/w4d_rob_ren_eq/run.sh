#!/usr/bin/env bash
# Equivalence + corner-case + fault-injection test for Wave 4 W4-D (ren_ckpt_ctl + ren_log).
set -euo pipefail

ROOT=$(cd "$(dirname "$0")/../.." && pwd)
OUT=${OUT:-$ROOT/build/test_w4d_rob_ren_eq}
NVEC=${NVEC:-100000}
DO_FAULT=${FAULT_INJ:-0}

for arg in "$@"; do
  case "$arg" in
    --fault-inject) DO_FAULT=1 ;;
    *) NVEC="$arg" ;;
  esac
done

PKGS=(
  "$ROOT/rtl/common/ttg_cfg_pkg.sv"
  "$ROOT/rtl/backend/dispatch/dis_pkg.sv"
  "$ROOT/rtl/backend/ren/ren_pkg.sv"
)
PRIMS=()
while IFS= read -r f; do PRIMS+=("$f"); done < <(find "$ROOT/rtl/common" -maxdepth 1 -name 'ttg_*.sv' ! -name '*_pkg.sv' | sort)

build_and_run() {
  local tag=$1; shift
  local ren_dir=$1; shift
  local extra_flags=("$@")
  local dir="$OUT/$tag"
  rm -rf "$dir" && mkdir -p "$dir"
  verilator --binary --build-jobs 16 --timing -Wall --x-initial unique -GNVEC="$NVEC" \
    --top-module eq_top --Mdir "$dir" -I"$ROOT/rtl/common" \
    -Wno-UNUSEDSIGNAL -Wno-UNUSEDPARAM \
    "${extra_flags[@]}" \
    "${PKGS[@]}" "${PRIMS[@]}" \
    "$ren_dir/ren_last_write.sv" "$ren_dir/ren_ckpt_ctl.sv" "$ren_dir/ren_log.sv" \
    "$ROOT/tests/w4d_rob_ren_eq/eq_top.sv" >/dev/null
  "$dir/Veq_top"
}

echo "=== [1/2] w4d_rob_ren_eq: sim + --assert + --x-initial unique (NVEC=$NVEC) ==="
build_and_run sim "$ROOT/rtl/backend/ren" --assert

echo "=== [2/2] w4d_rob_ren_eq: -DSYNTHESIS + --x-initial unique (NVEC=$NVEC) ==="
build_and_run synth "$ROOT/rtl/backend/ren" -DSYNTHESIS

if [ "$DO_FAULT" = 1 ]; then
  echo "=== [FAULT-1] Inject rd_bank_adv bug in ren_log (force bank_rd_a only) ==="
  mut1="$OUT/mut_log"
  rm -rf "$mut1" && mkdir -p "$mut1"
  cp "$ROOT/rtl/backend/ren"/*.sv "$mut1/"
  sed -i 's/bank_rd_q\[b\] <= rd_bank_adv\[b\] ? bank_rd_b\[b\] : bank_rd_a\[b\];/bank_rd_q[b] <= bank_rd_a[b];/' "$mut1/ren_log.sv"
  set +e
  build_and_run fault_log "$mut1" -DSYNTHESIS
  rc1=$?
  set -e
  echo "FAULT-1 exit code: $rc1"
  if [ "$rc1" = 0 ]; then
    echo "ERROR: FAULT-1 was NOT caught!" >&2
    exit 1
  fi
  echo "FAULT INJECTION PASSED: FAULT-1 rc=$rc1 (caught!)"
fi
