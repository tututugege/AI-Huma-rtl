#!/usr/bin/env bash
# Production-RTL equivalence & fault-injection test for dispatch_core (split IQ_LD0/LD1/STA steering,
# LDQ/STQ prefix-cap factorization, fit, dis_fire, AMO/CSR/WFI serialization, flush/rob_stall):
#   1) 200k cycles in sim mode (--assert --x-initial unique)
#   2) 200k cycles in -DSYNTHESIS mode (--x-initial unique)
#   3) Fault injection #1 on mutated production dispatch_core.sv (break LD0/LD1 bank steering) -> must fail (rc=1)
#   4) Fault injection #2 on mutated production dispatch_lsu_alloc.sv (break LDQ_ACTIVE prefix cap) -> must fail (rc=1)
set -euo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
ROOT=$(cd "$HERE/../.." && pwd)
VERILATOR=${VERILATOR:-verilator}
NVEC=${1:-200000}
BUILD=${BUILD:-"$ROOT/build/test_isu_par_dis_eq"}
mkdir -p "$BUILD"

COMMON_SRCS=(
  "$ROOT/rtl/common/ttg_cfg_pkg.sv"
  "$ROOT/rtl/common/ttg_popcount.sv"
  "$ROOT/rtl/common/ttg_onehot_mux.sv"
)

run_case() {
  local tag="$1" nvec="$2" extra_flags="$3" dis_dir="$4" expect_fail="$5"
  local obj="$BUILD/obj_$tag"
  rm -rf "$obj"
  # shellcheck disable=SC2086
  "$VERILATOR" --binary --timing --top-module eq_top -Mdir "$obj" -j 4 \
    -Wno-UNUSEDSIGNAL -Wno-UNUSEDPARAM \
    -DEQ_NVEC="$nvec" $extra_flags \
    "${COMMON_SRCS[@]}" \
    "$dis_dir/dis_pkg.sv" \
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
    "$HERE/eq_top.sv" >/dev/null
  set +e
  "$obj/Veq_top"
  local rc=$?
  set -e
  if [ "$expect_fail" = "1" ]; then
    if [ "$rc" -eq 0 ]; then
      echo "[$tag] ERROR: fault injection was NOT caught (rc=0)!"
      exit 1
    fi
    echo "[$tag] FAULT CAUGHT PASS (rc=$rc)"
  else
    if [ "$rc" -ne 0 ]; then
      echo "[$tag] FAIL (rc=$rc)"
      exit "$rc"
    fi
    echo "[$tag] PASS (rc=0)"
  fi
}

echo "=== [1/4] PRODUCTION DISPATCH SIM (--assert --x-initial unique, NVEC=$NVEC) ==="
run_case sim "$NVEC" "--assert --x-initial unique" "$ROOT/rtl/backend/dispatch" 0

echo "=== [2/4] PRODUCTION DISPATCH SYNTHESIS (-DSYNTHESIS --x-initial unique, NVEC=$NVEC) ==="
run_case synth "$NVEC" "-DSYNTHESIS --x-initial unique" "$ROOT/rtl/backend/dispatch" 0

echo "=== [3/4] FAULT_INJ_DIS_STEER (mutate production dispatch_core.sv ld_to_ld1, must fail) ==="
MUT1="$BUILD/mut_steer"
rm -rf "$MUT1" && cp -a "$ROOT/rtl/backend/dispatch" "$MUT1"
python3 - "$MUT1/dispatch_core.sv" << 'PY'
import sys
p = sys.argv[1]
s = open(p).read()
old = "ld_to_ld1[i]   = ld_tog_q ^ rk[0];"
new = "ld_to_ld1[i]   = ~(ld_tog_q ^ rk[0]); // FAULT_INJ_DIS_STEER"
assert old in s, "mutation target not found in dispatch_core.sv"
open(p, "w").write(s.replace(old, new, 1))
PY
run_case fault_steer 5000 "--x-initial unique" "$MUT1" 1

echo "=== [4/4] FAULT_INJ_DIS_LDQ_CAP (mutate production dispatch_lsu_alloc.sv ld_pfx_ok cap, must fail) ==="
MUT2="$BUILD/mut_ldq_cap"
rm -rf "$MUT2" && cp -a "$ROOT/rtl/backend/dispatch" "$MUT2"
python3 - "$MUT2/dispatch_lsu_alloc.sv" << 'PY'
import sys
p = sys.argv[1]
s = open(p).read()
old = "ld_pfx_ok[i] = |(ld_cnt_oh & ld_ge);"
new = "ld_pfx_ok[i] = (ld_cnt_inc <= ldq_free[IQ_POS_W:0]) || ldq_ge8; // FAULT_INJ_DIS_LDQ_CAP (drops LDQ_ACTIVE=6 cap)"
assert old in s, "mutation target not found in dispatch_lsu_alloc.sv"
open(p, "w").write(s.replace(old, new, 1))
PY
run_case fault_ldq_cap 5000 "--x-initial unique" "$MUT2" 1

echo "ALL_ISU_PAR_DIS_EQ_TESTS_PASS"
