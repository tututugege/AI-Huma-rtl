#!/usr/bin/env bash
# EXP-109 unit equivalence & fault-injection test for ftq_ibuf + bpu_ftb_brq:
#   1) 50k cycles sim mode (--assert --x-initial unique)
#   2) 50k cycles -DSYNTHESIS mode (--x-initial unique)
#   3) Fault injection #1: drop pd_flush -> cskip=0 gate in ftq_bpu.sv -> must fail
#   4) Fault injection #2: break lag > FTQ_TRAIN_LAG eviction in ftq_ptr.sv -> must fail
#   5) Fault injection #3: break trap_trunc lower_mask in ftq_bpu.sv -> must fail
#   6) Fault injection #4: break u_rec bank conflict detection in bpu_ftb_brq.sv -> must fail
set -euo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
ROOT=$(cd "$HERE/../.." && pwd)
VERILATOR=${VERILATOR:-verilator}
NVEC=${1:-50000}
BUILD=${BUILD:-"$ROOT/build/test_exp109_ftq_brq_eq"}
mkdir -p "$BUILD"

COMMON_SRCS=(
  "$ROOT/rtl/common/ttg_cfg_pkg.sv"
  "$ROOT/rtl/common/sram/ttg_sram_pkg.sv"
  "$ROOT/rtl/common/sram/ttg_sram_1rw.sv"
  "$ROOT/rtl/common/sram/ttg_sram_1r1w.sv"
  "$ROOT/rtl/common/ttg_popcount.sv"
  "$ROOT/rtl/common/ttg_onehot_mux.sv"
  "$ROOT/rtl/common/ttg_first_set.sv"
  "$ROOT/rtl/frontend/bpu/bpu_pkg.sv"
  "$ROOT/rtl/frontend/bpu/bpu_stage_pkg.sv"
  "$ROOT/rtl/frontend/bpu/bpu_types_pkg.sv"
  "$ROOT/rtl/frontend/front_pkg.sv"
)

run_case() {
  local tag="$1" nvec="$2" extra_flags="$3" ftq_dir="$4" brq_sv="$5" expect_fail="$6"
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
    "$ftq_dir/ftq_bpu.sv" \
    "$ftq_dir/ftq_ibuf.sv" \
    "$brq_sv" \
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

FTQ="$ROOT/rtl/backend/ftq_ibuf"
BRQ="$ROOT/rtl/frontend/bpu/bpu_ftb_brq.sv"

echo "=== [1/6] EXP-109 SIM (--assert --x-initial unique, NVEC=$NVEC) ==="
run_case sim "$NVEC" "--assert --x-initial unique" "$FTQ" "$BRQ" 0

echo "=== [2/6] EXP-109 SYNTHESIS (-DSYNTHESIS --x-initial unique, NVEC=$NVEC) ==="
run_case synth "$NVEC" "-DSYNTHESIS --x-initial unique" "$FTQ" "$BRQ" 0

echo "=== [3/6] FAULT_INJ_PD_FLUSH_CSKIP ==="
M1="$BUILD/mut1"; rm -rf "$M1" && cp -a "$FTQ" "$M1"
sed -i 's/pd_flush ? '\''0/1'\''b0 ? '\''0/' "$M1/ftq_bpu.sv"
run_case mut1 10000 "--assert --x-initial unique" "$M1" "$BRQ" 1

echo "=== [4/6] FAULT_INJ_LAG_EVICT ==="
M2="$BUILD/mut2"; rm -rf "$M2" && cp -a "$FTQ" "$M2"
sed -i 's/(train_lag > W'\''(FTQ_TRAIN_LAG))/1'\''b0/' "$M2/ftq_ptr.sv"
run_case mut2 10000 "--assert --x-initial unique" "$M2" "$BRQ" 1

echo "=== [5/6] FAULT_INJ_TRAP_TRUNC ==="
M3="$BUILD/mut3"; rm -rf "$M3" && cp -a "$FTQ" "$M3"
sed -i 's/need_train_mask_q\[trap_idx\] & lower_mask_of(trap_off)/need_train_mask_q[trap_idx]/' "$M3/ftq_bpu.sv"
run_case mut3 10000 "--assert --x-initial unique" "$M3" "$BRQ" 1

echo "=== [6/6] FAULT_INJ_BRQ_RADDR ==="
M4="$BUILD/bpu_ftb_brq_mut.sv"; cp "$BRQ" "$M4"
sed -i 's/\.raddr      (train_blk_id\[FTB_REC_W-1:0\])/\.raddr      (FTB_REC_W'\''(0))/' "$M4"
run_case mut4 10000 "--assert --x-initial unique" "$FTQ" "$M4" 1

echo "ALL 6/6 EXP-109 EQ & FAULT-INJECTION CASES PASSED!"
