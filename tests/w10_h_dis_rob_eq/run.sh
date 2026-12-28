#!/usr/bin/env bash
# Wave 10 Hidden-Wall Group C (H5a + H5b + H5c) full-module randomized eq + fault-injection suite:
#   1) 200k cycles sim (--assert --x-initial unique)
#   2) 200k cycles -DSYNTHESIS (--x-initial unique)
#   3) FI-1: break H5a dispatch_src_busy FP 2-stage lookup -> must fail
#   4) FI-2: break H5b dispatch_lsu_alloc fused LD0+LD1 IQ cap -> must fail
#   5) FI-3: break H5c dispatch.sv fp_mem_fs_off is_int_steer override -> must fail
set -euo pipefail

DIR="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$DIR/../.." && pwd)"
OUT="${1:-$ROOT/build/w10_h_dis_rob_eq}"
NVEC="${NVEC:-200000}"
VERILATOR="${VERILATOR:-verilator}"
mkdir -p "$OUT"

PKGS=(
  "$ROOT/rtl/common/ttg_cfg_pkg.sv"
  "$ROOT/rtl/common/ttg_popcount.sv"
  "$ROOT/rtl/common/ttg_onehot_mux.sv"
  "$ROOT/rtl/backend/dispatch/dis_pkg.sv"
  "$ROOT/rtl/backend/ren/ren_pkg.sv"
)

run_case() {
  local tag="$1" nvec="$2" dis_dir="$3" expect_fail="$4"
  shift 4
  local obj="$OUT/obj_$tag"
  rm -rf "$obj"
  "$VERILATOR" --binary --timing --top-module eq_top --Mdir "$obj" -j 4 \
    -Wno-UNUSEDSIGNAL -Wno-UNUSEDPARAM \
    -GNVEC="$nvec" "$@" \
    "${PKGS[@]}" \
    "$dis_dir/dispatch_disbuf.sv" \
    "$dis_dir/dispatch_lsu_alloc.sv" \
    "$dis_dir/dispatch_src_busy.sv" \
    "$dis_dir/dispatch_busy_table.sv" \
    "$dis_dir/dispatch_decompose.sv" \
    "$dis_dir/dispatch_iq_alloc.sv" \
    "$dis_dir/dispatch_fire_ctl.sv" \
    "$dis_dir/dispatch_iq_req.sv" \
    "$dis_dir/dispatch_lsu_req.sv" \
    "$dis_dir/dispatch_core.sv" \
    "$dis_dir/dispatch.sv" \
    "$DIR/eq_top.sv" >/dev/null
  set +e
  "$obj/Veq_top"
  local rc=$?
  set -e
  if [ "$expect_fail" = "1" ]; then
    if [ "$rc" -eq 0 ]; then
      echo "[$tag] ERROR: fault injection was NOT caught!" >&2
      exit 1
    fi
    echo "[$tag] FAULT CAUGHT PASS (rc=$rc)"
  else
    if [ "$rc" -ne 0 ]; then
      echo "[$tag] FAIL (rc=$rc)" >&2
      exit "$rc"
    fi
    echo "[$tag] PASS (rc=0)"
  fi
}

echo "=== [1/5] w10_h_dis_rob_eq: sim + --assert + --x-initial unique (NVEC=$NVEC) ==="
run_case sim "$NVEC" "$ROOT/rtl/backend/dispatch" 0 --assert --x-initial unique

echo "=== [2/5] w10_h_dis_rob_eq: -DSYNTHESIS + --x-initial unique (NVEC=$NVEC) ==="
run_case synth "$NVEC" "$ROOT/rtl/backend/dispatch" 0 -DSYNTHESIS --x-initial unique

echo "=== [3/5] FI-1: break H5a dispatch_src_busy FP 2-stage lookup ==="
MUT1="$OUT/mut1"
rm -rf "$MUT1" && cp -a "$ROOT/rtl/backend/dispatch" "$MUT1"
python3 - "$MUT1/dispatch_src_busy.sv" << 'PY'
import sys
p = sys.argv[1]; s = open(p).read()
old = "oh[INT_GRPS + g] = d23_fp[g >> 2] & d01[g & 3];"
assert old in s
open(p, "w").write(s.replace(old, "oh[INT_GRPS + g] = 1'b0;", 1))
PY
run_case fi1 5000 "$MUT1" 1 -DSYNTHESIS --x-initial unique

echo "=== [4/5] FI-2: break H5b dispatch_lsu_alloc fused LD0+LD1 IQ cap ==="
MUT2="$OUT/mut2"
rm -rf "$MUT2" && cp -a "$ROOT/rtl/backend/dispatch" "$MUT2"
python3 - "$MUT2/dispatch_lsu_alloc.sv" << 'PY'
import sys
p = sys.argv[1]; s = open(p).read()
old = "ld_ge[k] = (ldq_ge8 || (ldq_free[2:0] >= 3'(k))) && (ld_iq_cap >= 4'(k));"
assert old in s
open(p, "w").write(s.replace(old, "ld_ge[k] = (ldq_ge8 || (ldq_free[2:0] >= 3'(k)));", 1))
PY
run_case fi2 5000 "$MUT2" 1 -DSYNTHESIS --x-initial unique

echo "=== [5/5] FI-3: break H5c dispatch.sv fp_mem_fs_off is_int_steer override ==="
MUT3="$OUT/mut3"
rm -rf "$MUT3" && cp -a "$ROOT/rtl/backend/dispatch" "$MUT3"
python3 - "$MUT3/dispatch.sv" << 'PY'
import sys
p = sys.argv[1]; s = open(p).read()
old = "dec_i.is_int_steer = (dec_raw.is_int_steer || (fp_mem_fs_off && !ren2dis_uop[i].me_elim));"
assert old in s
open(p, "w").write(s.replace(old, "dec_i.is_int_steer = dec_raw.is_int_steer;", 1))
PY
run_case fi3 5000 "$MUT3" 1 -DSYNTHESIS --x-initial unique

echo "ALL w10_h_dis_rob_eq CHECKS PASSED (5/5)!"
