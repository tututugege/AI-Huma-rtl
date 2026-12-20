#!/usr/bin/env bash
# Wave 5C directed + random equivalence & fault-injection test (lp_ldq_ent, lp_wb, lp_stq_ent, lp_rawq)
# Usage: bash tests/w5c_lsu_eq/run.sh [--fault-inject] [NVEC]
set -euo pipefail

ROOT=$(cd "$(dirname "$0")/../.." && pwd)
OUT=${OUT:-/tmp/test_w5c_lsu_eq_$$}
NVEC=30000
JOBS=${JOBS:-4}
DO_FAULT=0

for arg in "$@"; do
  case "$arg" in
    --fault-inject) DO_FAULT=1 ;;
    *) NVEC="$arg" ;;
  esac
done
trap 'rm -rf "$OUT"' EXIT

PKGS=(
  "$ROOT/rtl/common/ttg_cfg_pkg.sv"
  "$ROOT/rtl/common/ttg_util_pkg.sv"
  "$ROOT/rtl/memsys/memcpu_pkg/memcpu_pkg.sv"
  "$ROOT/rtl/backend/dispatch/dis_pkg.sv"
  "$ROOT/rtl/backend/lsu/lp_pkg.sv"
)
PRIMS=(
  "$ROOT/rtl/common/ttg_first_set.sv"
  "$ROOT/rtl/common/ttg_onehot_to_idx.sv"
  "$ROOT/rtl/common/ttg_onehot_mux.sv"
  "$ROOT/rtl/common/ttg_pick_k.sv"
  "$ROOT/rtl/common/ttg_popcount.sv"
  "$ROOT/rtl/backend/lsu/lp_pickn.sv"
  "$ROOT/rtl/backend/lsu/lp_wk.sv"
)

build_and_run() {
  local tag=$1; shift
  local lsu_dir=$1; shift
  local extra_flags=("$@")
  local dir="$OUT/$tag"
  rm -rf "$dir" && mkdir -p "$dir"
  verilator --binary --build-jobs "$JOBS" --timing -Wall --x-initial unique -GNVEC="$NVEC" \
    --top-module eq_top --Mdir "$dir" -I"$ROOT/rtl/common" \
    -Wno-UNUSEDSIGNAL -Wno-UNUSEDPARAM \
    "${extra_flags[@]}" \
    "${PKGS[@]}" "${PRIMS[@]}" \
    "$lsu_dir/lp_ldq_ent.sv" "$lsu_dir/lp_wb.sv" "$lsu_dir/lp_stq_ent.sv" \
    "$ROOT/tests/w5c_lsu_eq/eq_top.sv" > "$dir/build.log" 2>&1 || { tail -40 "$dir/build.log"; exit 1; }
  "$dir/Veq_top"
}

echo "=== [1/2] w5c_lsu_eq: sim + --assert + --x-initial unique (NVEC=$NVEC) ==="
build_and_run sim "$ROOT/rtl/backend/lsu" --assert

echo "=== [2/2] w5c_lsu_eq: -DSYNTHESIS + --x-initial unique (NVEC=$NVEC) ==="
build_and_run synth "$ROOT/rtl/backend/lsu" -DSYNTHESIS

if [ "$DO_FAULT" = 1 ]; then
  NVEC=2000
  echo "=== [FAULT-1] lp_ldq_ent: drop !f_q.pf guard on rs_raw_we ==="
  mut1="$OUT/mut1"; rm -rf "$mut1" && mkdir -p "$mut1"
  cp "$ROOT/rtl/backend/lsu"/{lp_ldq_ent,lp_wb,lp_stq_ent}.sv "$mut1/"
  sed -i 's/rs_raw_we = rs_v && rs_hit && rs_busy && !f_q.pf && (f_q.epoch == rs_ep) &&/rs_raw_we = rs_v \&\& rs_hit \&\& rs_busy \&\& (f_q.epoch == rs_ep) \&\&/' "$mut1/lp_ldq_ent.sv"
  if build_and_run fi1 "$mut1" --assert; then echo "ERROR: FAULT-1 NOT caught!"; exit 1; else echo "FAULT-1 CAUGHT OK"; fi

  echo "=== [FAULT-2] lp_wb: drop l3_ent[p].pf mask on l3_dest_en ==="
  mut2="$OUT/mut2"; rm -rf "$mut2" && mkdir -p "$mut2"
  cp "$ROOT/rtl/backend/lsu"/{lp_ldq_ent,lp_wb,lp_stq_ent}.sv "$mut2/"
  sed -i 's/l3_dest_en\[p\] = !l3_ent\[p\].pf && (l3_ent\[p\].dest_preg != '\''0);/l3_dest_en[p] = (l3_ent[p].dest_preg != '\''0);/' "$mut2/lp_wb.sv"
  if build_and_run fi2 "$mut2" --assert; then echo "ERROR: FAULT-2 NOT caught!"; exit 1; else echo "FAULT-2 CAUGHT OK"; fi

  echo "=== [FAULT-3] lp_ldq_ent: drop raw vaddr[63:39] save at ag_we (sv39_edge regression) ==="
  mut3="$OUT/mut3"; rm -rf "$mut3" && mkdir -p "$mut3"
  cp "$ROOT/rtl/backend/lsu"/{lp_ldq_ent,lp_wb,lp_stq_ent}.sv "$mut3/"
  sed -i "s/f_q.result     <= {ag_s.vaddr\[XLEN_BITS-1:39\], 39'd0};/f_q.result     <= '0;/" "$mut3/lp_ldq_ent.sv"
  if build_and_run fi3 "$mut3" --assert; then echo "ERROR: FAULT-3 NOT caught!"; exit 1; else echo "FAULT-3 CAUGHT OK"; fi

  echo "=== [FAULT-4] lp_stq_ent: drop va_ext6 upper bits on STA arrival ==="
  mut4="$OUT/mut4"; rm -rf "$mut4" && mkdir -p "$mut4"
  cp "$ROOT/rtl/backend/lsu"/{lp_ldq_ent,lp_wb,lp_stq_ent}.sv "$mut4/"
  sed -i 's/va_ext6 = sa_any ? sta_s.vaddr\[XLEN_BITS-1:39\] : va_ext_q;/va_ext6 = sa_any ? {25{sta_s.vaddr[38]}} : va_ext_q;/' "$mut4/lp_stq_ent.sv"
  if build_and_run fi4 "$mut4" --assert; then echo "ERROR: FAULT-4 NOT caught!"; exit 1; else echo "FAULT-4 CAUGHT OK"; fi
  echo "ALL 4 W5C FAULT INJECTIONS CAUGHT!"
fi
