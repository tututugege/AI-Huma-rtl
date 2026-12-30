#!/usr/bin/env bash
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/../.." && pwd)
OUT="${OUT:-$ROOT/build/test_ren_bank_alloc_eq}"
NVEC="${NVEC:-200000}"
rm -rf "$OUT" && mkdir -p "$OUT"

run_mode() {
  local tag="$1"; shift
  local d="$OUT/$tag"
  mkdir -p "$d"
  verilator --binary --timing -Wall -Wno-DECLFILENAME -Wno-UNUSEDSIGNAL -Wno-UNUSEDPARAM \
    --top-module eq_top -GNVEC="$NVEC" -Mdir "$d/obj" "$@" \
    -I"$ROOT/rtl/common" -I"$ROOT/rtl/backend/dispatch" -I"$ROOT/rtl/backend/ren" \
    "$ROOT/rtl/common/ttg_cfg_pkg.sv" \
    "$ROOT/rtl/common/ttg_onehot_mux.sv" \
    "$ROOT/rtl/common/ttg_popcount.sv" \
    "$ROOT/rtl/backend/dispatch/dis_pkg.sv" \
    "$ROOT/rtl/backend/ren/ren_pkg.sv" \
    "$ROOT/rtl/backend/ren/ren_bank_alloc_sel.sv" \
    "$ROOT/tests/ren_bank_alloc_eq/eq_top.sv" \
    -o "$d/eq_sim"
  "$d/eq_sim"
}

run_mode sim --assert --x-initial unique
run_mode synth -DSYNTHESIS
