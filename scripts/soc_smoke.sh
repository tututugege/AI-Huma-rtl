#!/usr/bin/env bash
# Closed-loop check: run programs on RTL core+memsys (tb/core/core_tb, Verilated u_core_tile + u_l3_subsys) and compare the cycle count with the
# trace-model's (scripts/ref_cycles.txt: "<cycles> <dir>/<file>.bin" = the trace-model gate baseline; a performance reference, not a correctness one).
#   usage: soc_smoke.sh [max_ref_cycles=20000]      env JOBS (default 4), MINC (skip programs shorter than this)
set -uo pipefail
ROOT=$(cd "$(dirname "$0")/.." && pwd)
. "$ROOT/scripts/env.sh"
MAXC=${1:-20000}; MINC=${MINC:-0}
TB=${CORE_OUT:-${SOC_OUT:-$ROOT/build/core}}/obj/core_tb
[ -x "$TB" ] || { echo "build first: bash tb/core/build.sh"; exit 2; }
mkdir -p "$ROOT/build"
run_one() {
  local ref=$1 rel=$2 p sim_out sim_rc=0 out got
  p=$(grep -F "/$rel" "$ROOT/build/soc_progs.txt" | head -1)
  [ -n "$p" ] || { echo "SKIP $rel (not found)"; return; }
  sim_out=$(perl -e 'alarm 2400; exec @ARGV' "$TB" "$p" $((ref * 2 + 100)) 2>&1) || sim_rc=$?
  out=$(printf '%s\n' "$sim_out" | grep -a "sim-time" | head -1)
  got=$(echo "$out" | sed -n 's/.*= \([0-9]*\),.*/\1/p')
  if [ "$sim_rc" -eq 0 ] && [ "$got" = "$ref" ] && ! echo "$out" | grep -q "NO EBREAK"; then
    echo "PASS $rel $ref"
  else
    echo "FAIL $rel rc=$sim_rc ref=$ref rtl=${got:-none} $out"
  fi
}
export -f run_one; export ROOT TB
{ ls "$TTG_PROGS"/tests/*/*.bin "$ROOT"/programs/directed/*.bin 2>/dev/null || true; echo "$TTG_BIG/dhrystone.bin"; echo "$TTG_BIG/coremark.bin"; } > "$ROOT/build/soc_progs.txt"
JOBLIST="$ROOT/build/.soc_smoke_jobs.txt"
grep -v '^#' "$ROOT/scripts/ref_cycles.txt" | awk -v m="$MAXC" -v n="$MINC" 'NF>=2 && $1<=m && $1>=n' > "$JOBLIST"
TOTAL=$(wc -l < "$JOBLIST" | tr -d ' ')
xargs_rc=0
xargs -P "${JOBS:-4}" -L1 bash -c 'run_one "$0" "$1"' < "$JOBLIST" | tee "$ROOT/build/soc_smoke.log" || xargs_rc=$?
rm -f "$JOBLIST"
PASS_N=$(grep -c '^PASS ' "$ROOT/build/soc_smoke.log" || true)
FAIL_N=$(grep -c '^FAIL ' "$ROOT/build/soc_smoke.log" || true)
SKIP_N=$(grep -c '^SKIP ' "$ROOT/build/soc_smoke.log" || true)
echo "== PASS: $PASS_N  FAIL: $FAIL_N  SKIP: $SKIP_N  TOTAL: $TOTAL"
if [ "$xargs_rc" -ne 0 ] || [ "$TOTAL" -eq 0 ] || [ "$FAIL_N" -ne 0 ] || [ "$SKIP_N" -ne 0 ] || [ "$PASS_N" -eq 0 ] || [ "$PASS_N" -ne "$TOTAL" ]; then
  exit 1
fi
