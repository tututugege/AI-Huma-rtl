#!/usr/bin/env bash
# Whole-program comparison RTL closed loop (tb/core/core_tb) vs the trace-model simulator: cycle count and committed-instruction count.
#   usage: cmp_trace_model.sh [list-file=scripts/progs_smoke.txt]     env TM (trace-model simulator, default AI-Huma/trace-model/build/simulator), JOBS (4)
# The instruction count follows the reference (Ren.cpp commit_num): a commit slot is not counted in a cycle where rob_bcast.interrupt is set.
set -uo pipefail
ROOT=$(cd "$(dirname "$0")/.." && pwd)
. "$ROOT/scripts/env.sh"
LIST=${1:-$ROOT/scripts/progs_smoke.txt}
TB=${CORE_TB:-$ROOT/build/core/obj/core_tb}
[ -x "$TM" ] || { echo "ERROR: trace-model simulator not executable: $TM" >&2; exit 2; }
[ -x "$TB" ] || { echo "ERROR: core_tb not executable: $TB" >&2; exit 2; }
[ -f "$LIST" ] || { echo "ERROR: list file not found: $LIST" >&2; exit 2; }
mkdir -p "$ROOT/build"
export ROOT TM TB
one() {
  local p=$1 n tm_out tm_rc=0 rtl_out rtl_rc=0 a ic cy b rc rn st
  n=$(basename "$p" .bin)
  tm_out=$(cd "$(dirname "$(dirname "$TM")")" && perl -e 'alarm 600; exec @ARGV' "$TM" "$p" 2>&1) || tm_rc=$?
  a=$(printf '%s\n' "$tm_out" | sed 's/\x1b\[[0-9;]*m//g' | grep -aE "^cycle +num|^instruction num" | awk '{print $NF}' | tr '\n' ' ')
  ic=$(echo "$a" | awk '{print $1}'); cy=$(echo "$a" | awk '{print $2}')
  rtl_out=$(perl -e 'alarm 900; exec @ARGV' "$TB" "$p" 2000000 2>&1) || rtl_rc=$?
  b=$(printf '%s\n' "$rtl_out" | grep -a "sim-time" | sed -n 's/.*= \([0-9]*\), committed= \([0-9]*\).*/\1 \2/p' | head -1)
  rc=$(echo "$b" | awk '{print $1}'); rn=$(echo "$b" | awk '{print $2}')
  st=PASS
  if [ "$tm_rc" -ne 0 ] || [ "$rtl_rc" -ne 0 ]; then
    st="SIM-ERR(tm_rc=$tm_rc,rtl_rc=$rtl_rc)"
  else
    [ -n "$cy" ] && [ "$cy" = "$rc" ] || st=CYCLE-DIFF
    [ -n "$ic" ] && [ "$ic" = "$rn" ] || st="$st/INSTR-DIFF"
  fi
  echo "$st $n trace-model: cyc=${cy:-none} inst=${ic:-none} | rtl: cyc=${rc:-none} commits=${rn:-none}"
}
export -f one
OUT=$ROOT/build/cmp_trace_model.txt
JOBLIST=$ROOT/build/.cmp_tm_jobs.txt
ttg_resolve_list "$LIST" > "$JOBLIST"
TOTAL=$(wc -l < "$JOBLIST" | tr -d ' ')
xargs_rc=0
xargs -P "${JOBS:-4}" -I{} bash -c 'one "$1"' _ {} < "$JOBLIST" | tee "$OUT" || xargs_rc=$?
rm -f "$JOBLIST"
PASS_N=$(grep -c '^PASS ' "$OUT" || true)
DIFF_N=$(grep -vc '^PASS ' "$OUT" || true)
echo "== PASS: $PASS_N  DIFF: $DIFF_N  TOTAL: $TOTAL"
if [ "$xargs_rc" -ne 0 ] || [ "$TOTAL" -eq 0 ] || [ "$DIFF_N" -ne 0 ] || [ "$PASS_N" -eq 0 ] || [ "$PASS_N" -ne "$TOTAL" ]; then
  exit 1
fi
