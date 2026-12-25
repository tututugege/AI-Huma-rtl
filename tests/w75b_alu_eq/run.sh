#!/usr/bin/env bash
# W7.5-B Combinational + Sequential Equivalence & Fault-Injection Test
# Covers:
#   1. alu_decode_fn + alu + alu_shift + alu_bitcnt (>=250k vectors, all RV64I/*W/Zba/Zbb/Zbs/Zicond)
#   2. exu_ctrl_slot + exu_ctrl_csr_req + exu_ctrl_wb_prf (20k randomized cycles)
#   3. Both normal (--assert --x-initial unique) and -DSYNTHESIS (--x-initial unique)
#   4. 4 fault injections (--fault-inject) that MUST ALL fail (rc!=0)
set -euo pipefail

ROOT=$(cd "$(dirname "$0")/../.." && pwd)
OUT=${OUT:-$ROOT/build/test_w75b_alu_eq}
NOPS=${NOPS:-250000}
NCYC=${NCYC:-20000}
JOBS=${JOBS:-4}
DO_FAULT=0

for arg in "$@"; do
  case "$arg" in
    --fault-inject) DO_FAULT=1 ;;
    *) NOPS="$arg" ;;
  esac
done

BASE_SV=(
  "$ROOT/rtl/common/ttg_cfg_pkg.sv"
  "$ROOT/rtl/common/ttg_onehot_mux.sv"
  "$ROOT/rtl/common/ttg_first_set.sv"
  "$ROOT/rtl/common/ttg_onehot_to_idx.sv"
  "$ROOT/rtl/backend/dispatch/dis_pkg.sv"
  "$ROOT/rtl/backend/exu_fu/fp_arith_pkg.sv"
  "$ROOT/rtl/backend/exu_fu/alu_shift.sv"
  "$ROOT/rtl/backend/exu_ctrl/exu_ctrl_pkg.sv"
  "$ROOT/rtl/backend/exu_ctrl/exu_ctrl_slot.sv"
  "$ROOT/rtl/backend/exu_ctrl/exu_ctrl_fu_in.sv"
  "$ROOT/rtl/backend/exu_ctrl/exu_ctrl_fu_view.sv"
  "$ROOT/rtl/backend/exu_ctrl/exu_ctrl_port_arb.sv"
  "$ROOT/rtl/backend/exu_ctrl/exu_ctrl_csr_req.sv"
)

build_and_run() {
  local tag=$1; shift
  local pkg_f=$1; shift
  local bit_f=$1; shift
  local alu_f=$1; shift
  local wbp_f=$1; shift
  local extra=("$@")
  local dir="$OUT/$tag"
  rm -rf "$dir" && mkdir -p "$dir"
  verilator --binary --build-jobs "$JOBS" --timing -Wall --x-initial unique \
    -GNOPS="$NOPS" -GNCYC="$NCYC" \
    --top-module eq_top --Mdir "$dir" -I"$ROOT/rtl/common" \
    -Wno-UNUSEDSIGNAL -Wno-UNUSEDPARAM \
    "${extra[@]}" \
    "$ROOT/rtl/common/ttg_cfg_pkg.sv" \
    "$ROOT/rtl/common/ttg_onehot_mux.sv" \
    "$ROOT/rtl/common/ttg_first_set.sv" \
    "$ROOT/rtl/common/ttg_onehot_to_idx.sv" \
    "$ROOT/rtl/common/fp_pkg.sv" \
    "$ROOT/rtl/backend/dispatch/dis_pkg.sv" \
    "$pkg_f" \
    "$ROOT/rtl/backend/exu_fu/alu_shift.sv" \
    "$bit_f" \
    "$alu_f" \
    "$ROOT/rtl/backend/exu_ctrl/exu_ctrl_pkg.sv" \
    "$ROOT/rtl/backend/exu_ctrl/exu_ctrl_slot.sv" \
    "$ROOT/rtl/backend/exu_ctrl/exu_ctrl_fu_in.sv" \
    "$ROOT/rtl/backend/exu_ctrl/exu_ctrl_fu_view.sv" \
    "$ROOT/rtl/backend/exu_ctrl/exu_ctrl_port_arb.sv" \
    "$ROOT/rtl/backend/exu_ctrl/exu_ctrl_csr_req.sv" \
    "$wbp_f" \
    "$ROOT/tests/w75b_alu_eq/eq_top.sv" > "$dir/build.log" 2>&1 || { tail -30 "$dir/build.log"; exit 1; }
  "$dir/Veq_top"
}

PKG="$ROOT/rtl/backend/exu_fu/exu_fu_pkg.sv"
BIT="$ROOT/rtl/backend/exu_fu/alu_bitcnt.sv"
ALU="$ROOT/rtl/backend/exu_fu/alu.sv"
WBP="$ROOT/rtl/backend/exu_ctrl/exu_ctrl_wb_prf.sv"

echo "=== [1/2] w75b_alu_eq: sim + --assert + --x-initial unique (NOPS=$NOPS NCYC=$NCYC) ==="
build_and_run sim "$PKG" "$BIT" "$ALU" "$WBP" --assert

echo "=== [2/2] w75b_alu_eq: -DSYNTHESIS + --x-initial unique (NOPS=$NOPS NCYC=$NCYC) ==="
build_and_run synth "$PKG" "$BIT" "$ALU" "$WBP" -DSYNTHESIS

if [ "$DO_FAULT" = 1 ]; then
  echo "=== [W75B-FAULT-1] Break add_sh_hi boundary (HI1 = i >= HW) in alu.sv ==="
  mkdir -p "$OUT/mut1"
  cp "$ALU" "$OUT/mut1/alu.sv"
  sed -i 's/localparam bit HI1 = (i >= HW + 1);/localparam bit HI1 = (i >= HW);/' "$OUT/mut1/alu.sv"
  set +e; build_and_run fault1 "$PKG" "$BIT" "$OUT/mut1/alu.sv" "$WBP" --assert; rc1=$?; set -e
  echo "W75B-FAULT-1 exit code: $rc1"
  [ "$rc1" -ne 0 ] || { echo "ERROR: W75B-FAULT-1 NOT caught!" >&2; exit 1; }

  echo "=== [W75B-FAULT-2] Break signed compare overflow check in alu.sv ==="
  mkdir -p "$OUT/mut2"
  cp "$ALU" "$OUT/mut2/alu.sv"
  sed -i 's/lt_s   = (opa\[XLEN_BITS-1\] == opb\[XLEN_BITS-1\]) ? lt_u : opa\[XLEN_BITS-1\];/lt_s   = lt_u;/' "$OUT/mut2/alu.sv"
  set +e; build_and_run fault2 "$PKG" "$BIT" "$OUT/mut2/alu.sv" "$WBP" --assert; rc2=$?; set -e
  echo "W75B-FAULT-2 exit code: $rc2"
  [ "$rc2" -ne 0 ] || { echo "ERROR: W75B-FAULT-2 NOT caught!" >&2; exit 1; }

  echo "=== [W75B-FAULT-3] Drop w_cnt mask on h2_m in alu_bitcnt.sv ==="
  mkdir -p "$OUT/mut3"
  cp "$BIT" "$OUT/mut3/alu_bitcnt.sv"
  sed -i 's/h2_m     = w_cnt ? 5'\''d0 : hpop\[2\];/h2_m     = hpop[2];/' "$OUT/mut3/alu_bitcnt.sv"
  set +e; build_and_run fault3 "$PKG" "$OUT/mut3/alu_bitcnt.sv" "$ALU" "$WBP" --assert; rc3=$?; set -e
  echo "W75B-FAULT-3 exit code: $rc3"
  [ "$rc3" -ne 0 ] || { echo "ERROR: W75B-FAULT-3 NOT caught!" >&2; exit 1; }

  echo "=== [W75B-FAULT-4] Drop other_any select in exu_ctrl_wb_prf.sv ==="
  mkdir -p "$OUT/mut4"
  cp "$WBP" "$OUT/mut4/exu_ctrl_wb_prf.sv"
  sed -i 's/fast_res = other_any ? other_res : fu_alu_result\[ALU_I\];/fast_res = fu_alu_result[ALU_I];/' "$OUT/mut4/exu_ctrl_wb_prf.sv"
  set +e; build_and_run fault4 "$PKG" "$BIT" "$ALU" "$OUT/mut4/exu_ctrl_wb_prf.sv" --assert; rc4=$?; set -e
  echo "W75B-FAULT-4 exit code: $rc4"
  [ "$rc4" -ne 0 ] || { echo "ERROR: W75B-FAULT-4 NOT caught!" >&2; exit 1; }

  echo "W75B_ALU_EQ FAULT INJECTION PASSED: F1 rc=$rc1, F2 rc=$rc2, F3 rc=$rc3, F4 rc=$rc4 (all 4 caught!)"
fi
