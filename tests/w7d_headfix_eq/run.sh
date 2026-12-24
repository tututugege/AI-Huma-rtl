#!/usr/bin/env bash
# Wave 7 W7-D directed + 200k-cycle random equivalence & fault-injection suite:
#   - Normal sim (--assert --x-initial unique) and -DSYNTHESIS
#   - 3 fault-injection checks (each verified caught rc!=0):
#       1) front_head_fix.sv: corrupt sum22[21] high-carry select (2 MiB negative wrap)
#       2) front_head_fix.sv: corrupt asm_tgt slot_hw_off (-1 -> 0)
#       3) predecode_checker.sv: drop lane_hi_neq upper-43b mismatch check
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
OUT="${OUT:-$ROOT/build/test_w7d_headfix_eq}"
VERILATOR="${VERILATOR:-verilator}"
mkdir -p "$OUT"

run_case() {
  local tag="$1" flags="$2" rtl_root="$3" expect_fail="$4"
  local d="$OUT/$tag"
  rm -rf "$d" && mkdir -p "$d"
  # shellcheck disable=SC2086
  "$VERILATOR" --binary --timing -j 4 -Wno-fatal -Wno-lint -Wno-style $flags \
    --top-module eq_top -Mdir "$d/obj" \
    "$rtl_root/rtl/common/ttg_cfg_pkg.sv" \
    "$rtl_root/rtl/common/ttg_first_set.sv" \
    "$rtl_root/rtl/common/ttg_onehot_mux.sv" \
    "$rtl_root/rtl/frontend/bpu/bpu_pkg.sv" \
    "$rtl_root/rtl/frontend/front_pkg.sv" \
    "$rtl_root/rtl/frontend/rvc_expand.sv" \
    "$rtl_root/rtl/frontend/predecode_lane.sv" \
    "$rtl_root/rtl/frontend/inst_fifo.sv" \
    "$rtl_root/rtl/frontend/front_head_fix.sv" \
    "$rtl_root/rtl/frontend/predecode_checker.sv" \
    "$ROOT/tests/w7d_headfix_eq/ref/front_head_fix_ref.sv" \
    "$ROOT/tests/w7d_headfix_eq/ref/predecode_checker_ref.sv" \
    "$ROOT/tests/w7d_headfix_eq/eq_top.sv" \
    > "$d/build.log" 2>&1 || { tail -30 "$d/build.log"; return 1; }
  set +e
  "$d/obj/Veq_top" > "$d/run.log" 2>&1
  local rc=$?
  set -e
  if [ "$expect_fail" = "1" ]; then
    [ "$rc" -ne 0 ] || { echo "[$tag] ERROR: fault NOT caught!"; cat "$d/run.log"; return 1; }
    echo "[$tag] FAULT CAUGHT PASS (rc=$rc): $(head -1 "$d/run.log")"
  else
    [ "$rc" -eq 0 ] || { echo "[$tag] FAIL (rc=$rc)"; cat "$d/run.log"; return 1; }
    echo "[$tag] PASS: $(cat "$d/run.log")"
  fi
}

run_case sim   "--assert --x-initial unique" "$ROOT" 0
run_case synth "-DSYNTHESIS --x-initial unique" "$ROOT" 0

# FI 1: corrupt negative 2 MiB wrap carry-select in front_head_fix
M1="$OUT/mut_hi"; rm -rf "$M1" && mkdir -p "$M1" && cp -a "$ROOT/rtl" "$M1/rtl"
sed -i 's/hi_sel    = sum22\[21\] ? hi_m1 : (sum22\[20\] ? hi_p1 : hi0);/hi_sel    = sum22[20] ? hi_p1 : hi0;/' "$M1/rtl/frontend/front_head_fix.sv"
run_case fi_hi_sel "--assert --x-initial unique" "$M1" 1

# FI 2: corrupt asm_tgt slot_hw_off (-1 -> 0) in front_head_fix
M2="$OUT/mut_asm"; rm -rf "$M2" && mkdir -p "$M2" && cp -a "$ROOT/rtl" "$M2/rtl"
sed -i "s/22'h3fffff, asm_word);/22'd0, asm_word);/" "$M2/rtl/frontend/front_head_fix.sv"
run_case fi_asm_off "--assert --x-initial unique" "$M2" 1

# FI 3: drop upper-43b compare in predecode_checker
M3="$OUT/mut_chk"; rm -rf "$M3" && mkdir -p "$M3" && cp -a "$ROOT/rtl" "$M3/rtl"
sed -i 's/lane_tgt_neq\[i\] = lane_lo_neq\[i\] || lane_hi_neq\[i\];/lane_tgt_neq[i] = lane_lo_neq[i];/' "$M3/rtl/frontend/predecode_checker.sv"
run_case fi_chk_hi "--assert --x-initial unique" "$M3" 1

echo "ALL_W7D_HEADFIX_EQ_TESTS_PASS"
