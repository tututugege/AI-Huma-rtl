#!/usr/bin/env bash
# Production-RTL 0-cycle equivalence & fault-injection test for ftq_ibuf:
#   - Cut 1: ftq_pc 1-entry registered pd_head cache (S0/S2/PD/mispred/flush/reset forwarding)
#   - Cut 2: ftq_ibuf_ctrl + ibuf split 8+8 half popcount/compaction, direct ftq_idx bypass, one-hot pop_oh head_tag
# Cases:
#   1) 200k cycles in sim mode (--assert --x-initial unique)
#   2) 200k cycles in -DSYNTHESIS mode (--x-initial unique)
#   3) Fault injection #1: drop S2->pd_head forwarding on s2_idx == pd_p1 in ftq_pc.sv -> must fail (rc!=0)
#   4) Fault injection #2: break split 8+8 merge index in ibuf.sv -> must fail (rc!=0)
#   5) Fault injection #3: break pop_oh leading-ones in ftq_ibuf_ctrl.sv -> must fail (rc!=0)
set -euo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
ROOT=$(cd "$HERE/../.." && pwd)
VERILATOR=${VERILATOR:-verilator}
NVEC=${1:-200000}
BUILD=${BUILD:-"$ROOT/build/test_ftq_ibuf_0cyc_eq"}
mkdir -p "$BUILD"

COMMON_SRCS=(
  "$ROOT/rtl/common/ttg_cfg_pkg.sv"
  "$ROOT/rtl/common/ttg_popcount.sv"
  "$ROOT/rtl/common/ttg_onehot_mux.sv"
  "$ROOT/rtl/frontend/bpu/bpu_pkg.sv"
  "$ROOT/rtl/frontend/bpu/bpu_stage_pkg.sv"
  "$ROOT/rtl/frontend/bpu/bpu_types_pkg.sv"
  "$ROOT/rtl/frontend/front_pkg.sv"
)

run_case() {
  local tag="$1" nvec="$2" extra_flags="$3" ftq_dir="$4" expect_fail="$5"
  local obj="$BUILD/obj_$tag"
  rm -rf "$obj"
  # shellcheck disable=SC2086
  "$VERILATOR" --binary --timing --top-module eq_top -Mdir "$obj" -j 4 \
    -Wno-UNUSEDSIGNAL -Wno-UNUSEDPARAM \
    -DEQ_NVEC="$nvec" $extra_flags \
    "${COMMON_SRCS[@]}" \
    "$ftq_dir/ftq_ibuf_pkg.sv" \
    "$ftq_dir/ftq_ibuf_ctrl.sv" \
    "$ftq_dir/ibuf.sv" \
    "$ftq_dir/ftq_ptr.sv" \
    "$ftq_dir/ftq_pc.sv" \
    "$ftq_dir/ftq_meta.sv" \
    "$ftq_dir/ftq_bpu.sv" \
    "$ftq_dir/ftq_ibuf.sv" \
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

echo "=== [1/5] PRODUCTION FTQ_IBUF SIM (--assert --x-initial unique, NVEC=$NVEC) ==="
run_case sim "$NVEC" "--assert --x-initial unique" "$ROOT/rtl/backend/ftq_ibuf" 0

echo "=== [2/5] PRODUCTION FTQ_IBUF SYNTHESIS (-DSYNTHESIS --x-initial unique, NVEC=$NVEC) ==="
run_case synth "$NVEC" "-DSYNTHESIS --x-initial unique" "$ROOT/rtl/backend/ftq_ibuf" 0

echo "=== [3/5] FAULT_INJ_PD_HEAD_S2_FWD (drop s2->pd_p1 fwd in ftq_pc.sv, must fail) ==="
MUT1="$BUILD/mut_pd_s2"
rm -rf "$MUT1" && cp -a "$ROOT/rtl/backend/ftq_ibuf" "$MUT1"
python3 - "$MUT1/ftq_pc.sv" << 'PY'
import sys
p = sys.argv[1]
s = open(p).read()
old = "if (s2_wr_any && (s2_wr_idx == pd_p1)) begin"
new = "if (1'b0 && s2_wr_any && (s2_wr_idx == pd_p1)) begin // FAULT_INJ_PD_HEAD_S2_FWD"
assert old in s, "mutation target 1 not found in ftq_pc.sv"
open(p, "w").write(s.replace(old, new, 1))
PY
run_case fault_pd_s2 5000 "--x-initial unique" "$MUT1" 1

echo "=== [4/5] FAULT_INJ_IBUF_MERGE (break split 8+8 merge in ibuf.sv, must fail) ==="
MUT2="$BUILD/mut_ibuf_merge"
rm -rf "$MUT2" && cp -a "$ROOT/rtl/backend/ftq_ibuf" "$MUT2"
python3 - "$MUT2/ibuf.sv" << 'PY'
import sys
p = sys.argv[1]
s = open(p).read()
old = "merge_in[c + 1]  = hi_pay[i - c];"
new = "merge_in[c + 1]  = hi_pay[0]; // FAULT_INJ_IBUF_MERGE"
assert old in s, "mutation target 2 not found in ibuf.sv"
open(p, "w").write(s.replace(old, new, 1))
PY
run_case fault_ibuf_merge 5000 "--x-initial unique" "$MUT2" 1

echo "=== [5/5] FAULT_INJ_POP_OH (break pop_oh leading-ones in ftq_ibuf_ctrl.sv, must fail) ==="
MUT3="$BUILD/mut_pop_oh"
rm -rf "$MUT3" && cp -a "$ROOT/rtl/backend/ftq_ibuf" "$MUT3"
python3 - "$MUT3/ftq_ibuf_ctrl.sv" << 'PY'
import sys
p = sys.argv[1]
s = open(p).read()
old = "assign pop_oh[k] = (&idu_fire[k-1:0]) && !idu_fire[k];"
new = "assign pop_oh[k] = (k == 3) ? 1'b0 : ((&idu_fire[k-1:0]) && !idu_fire[k]); // FAULT_INJ_POP_OH"
assert old in s, "mutation target 3 not found in ftq_ibuf_ctrl.sv"
open(p, "w").write(s.replace(old, new, 1))
PY
run_case fault_pop_oh 5000 "--x-initial unique" "$MUT3" 1

echo "ALL_FTQ_IBUF_0CYC_EQ_TESTS_PASS"
