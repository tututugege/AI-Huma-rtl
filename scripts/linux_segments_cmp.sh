#!/usr/bin/env bash
# linux_segments_cmp.sh <core_tb> <trace-model simulator> <ckpt-dir> <out-dir> [cycles-per-segment=4000000]
# Linux check in parallel windows, RTL against the trace-model: every ckpt_special_sNN_*.gz in <ckpt-dir> (function-model `--mode special-ckpt`) is restored
# on both the RTL SoC (ckpt2image.py + ckpt2stub.py, SOC_TB_STUB, per-commit function-model check) and the trace-model (`--mode ckpt --restore-stub`), both cold,
# and run for the same number of cycles.  PASS per segment = no [FM] mismatch/reject line and the PT / UP fingerprints are equal (scripts/align_check.py).
# PMU_CMP=1 also compares tier-1 PMU intervals starting from interval 0: both core_tb (SOC_TB_STUB) and trace-model (--restore-stub) defer PMU counting until the
# restore stub's MRET commits, so PMU intervals align cleanly without skipping interval 0 (note: align_check.py ignores the last row, so PMU_CMP=1 requires at least 2 complete IV intervals).
# Replaces the 140M-cycle run from reset as the quick Linux gate (each window needs a few minutes, windows run in parallel); the from-reset run stays the final gate.
# The model stops at whichever comes first: MAX_INSTS committed post-stub instructions (`-c`, default 6,000,000 = 5M ckpt spacing + 1M overlap cushion; set MAX_INSTS=0 for pure cycle cap) or SIM_MAX_CYCLES (default 4,000,000 fallback cap for low-IPC tail windows). The RTL testbench uses the matching SOC_TB_ROI_INSTS + cycle cap.
# env JOBS (default 2: the RTL testbench of build_soc64_linux.sh runs 8 threads), SEGS (list like "s03 s07", default all), MAX_INSTS (default 6000000; 0=cycle-only), IV (PMU interval, default 500000), BIN (fingerprint bin, default 1000),
#     TM_ENV (extra trace-model environment, default empty: the model default = the RTL configuration).
set -uo pipefail
ROOT=$(cd "$(dirname "$0")/.." && pwd); . "$ROOT/scripts/env.sh"
TB=$1; TMS=$2; CK=$3; OUT=$4; CYC=${5:-4000000}; MAX_INSTS=${MAX_INSTS:-6000000}; IV=${IV:-500000}; BIN=${BIN:-1000}; mkdir -p "$OUT"
[ -x "$TB" ] || { echo "ERROR: core_tb not executable: $TB" >&2; exit 2; }
[ -x "$TMS" ] || { echo "ERROR: trace-model simulator not executable: $TMS" >&2; exit 2; }
[ -d "$CK" ] || { echo "ERROR: ckpt-dir not found: $CK" >&2; exit 2; }
FM=$AI_HUMA_ROOT/function-model
if [ -n "${PMU_EVENTS_DEF:-}" ]; then
  DEF="$PMU_EVENTS_DEF"
elif [ -f "$(dirname "$(dirname "$TMS")")/include/pmu_events.def" ]; then
  DEF="$(dirname "$(dirname "$TMS")")/include/pmu_events.def"
else
  DEF="$AI_HUMA_ROOT/trace-model/include/pmu_events.def"
fi
one() {
  ck=$1; n=$(basename "$ck" .gz | sed 's/ckpt_special_//'); d=$OUT/$n; mkdir -p "$d"
  python3 "$ROOT/tools/ckpt2image.py" "$ck" "$d/ck.img" > /dev/null 2>&1 && python3 "$FM/tools/ckpt2stub.py" "$ck" "$d/ck.stub" > "$d/stub.log" 2>&1 \
    || { echo "FAIL $n (restore files)"; return; }
  if [ "${MAX_INSTS:-0}" -gt 0 ]; then tm_c="$MAX_INSTS"; else tm_c="1000000000"; fi
  tm_rc=0
  env ${TM_ENV:-} SIM_MAX_CYCLES=$CYC FPR=$BIN PMU=1 PMU_OUT="$d/p" PMU_INTERVAL=$IV PMU_PCPROF=0 "$TMS" --mode ckpt -w 0 --restore-stub "$d/ck.stub" -c "$tm_c" "$ck" > "$d/tm.out" 2> "$d/tm.err" || tm_rc=$?
  rtl_rc=0
  SOC_TB_STUB="$d/ck.stub" SOC_TB_FM=1 SOC_TB_SEMIHOST=1 SOC_TB_PMU=1 SOC_TB_PMU_IV=$IV SOC_TB_WARMUP_INSTS=0 SOC_TB_ROI_INSTS="${MAX_INSTS:-0}" FPR=$BIN perl -e 'alarm 14400; exec @ARGV' "$TB" "$d/ck.img" "$CYC" > "$d/rtl.out" 2> "$d/rtl.err" || rtl_rc=$?
  rtl_rc_ok=0
  if [ "$rtl_rc" -eq 0 ] || { [ "$rtl_rc" -eq 1 ] && grep -aq "RTL sim-time(cycle)=" "$d/rtl.out"; }; then
    rtl_rc_ok=1
  fi
  chk=$(grep -a -o '\[FM\] [0-9]* instructions checked' "$d/rtl.err" | grep -o '[0-9]*' | head -1); bad=$(grep -aE "^\[FM\].*(rtl=|rejects)" "$d/rtl.err" | wc -l | tr -d ' '); sva=$(grep -aE "(%Error|Assertion failed|\[SVA_)" "$d/rtl.err" | wc -l | tr -d ' ')
  if [ "${PMU_CMP:-0}" = 1 ]; then csv="$d/p_series.csv"; else csv=-; fi
  al_rc=0
  al=$(python3 "$ROOT/scripts/align_check.py" "$d/tm.err" "$csv" "$d/rtl.out" "$d/rtl.err" "$DEF" --bin "$BIN" --skip 0 2>&1) || al_rc=$?
  echo "$al" > "$d/align.txt"; rm -f "$d/ck.img"
  pmu_ok=1
  if [ "${PMU_CMP:-0}" = 1 ]; then
    echo "$al" | grep -qE '^PMU series: [1-9][0-9]* intervals compared, tier-1 events equal$' || pmu_ok=0
  fi
  if { [ "$tm_rc" -eq 0 ] || [ "$tm_rc" -eq 3 ]; } && [ "$rtl_rc_ok" -eq 1 ] && [ "$al_rc" -eq 0 ] && [ "$pmu_ok" -eq 1 ] && [ "${chk:-0}" -gt 100000 ] && [ "$bad" = 0 ] && [ "$sva" = 0 ] && ! echo "$al" | grep -q "first difference"; then
    echo "PASS $n checked=$chk"
  else
    echo "FAIL $n tm_rc=$tm_rc rtl_rc=$rtl_rc align_rc=$al_rc pmu_ok=$pmu_ok checked=${chk:-none} mismatches=$bad sva=$sva: $(echo "$al" | grep -aE 'first difference|PMU series|FAIL|Error|Traceback' | head -1 | cut -c1-110)"
  fi
}
export -f one; export ROOT OUT TB TMS CYC MAX_INSTS IV BIN FM DEF PMU_CMP
SEGLIST="$OUT/.segs.list"
list_rc=0
if [ -n "${SEGS:-}" ]; then
  { for s in $SEGS; do ls "$CK"/ckpt_special_${s}_*.gz; done; } > "$SEGLIST" || list_rc=$?
else
  ls "$CK"/ckpt_special_s*.gz > "$SEGLIST" || list_rc=$?
fi
TOTAL=$(wc -l < "$SEGLIST" | tr -d ' ')
if [ "$list_rc" -ne 0 ] || [ "$TOTAL" -eq 0 ]; then
  echo "ERROR: linux_segments_cmp: failed to collect checkpoints (list_rc=$list_rc total=$TOTAL)" >&2
  rm -f "$SEGLIST"
  exit 1
fi
xargs_rc=0
xargs -P "${JOBS:-2}" -I{} bash -c 'one "$1"' _ {} < "$SEGLIST" | sort | tee "$OUT/summary.txt" || xargs_rc=$?
rm -f "$SEGLIST"
PASS_N=$(grep -c '^PASS ' "$OUT/summary.txt" || true)
FAIL_N=$(grep -c '^FAIL ' "$OUT/summary.txt" || true)
echo "== $PASS_N PASS, $FAIL_N FAIL (expected $TOTAL)"
if [ "$xargs_rc" -ne 0 ] || [ "$FAIL_N" -ne 0 ] || [ "$PASS_N" -eq 0 ] || [ "$PASS_N" -ne "$TOTAL" ]; then
  exit 1
fi
