#!/usr/bin/env bash
# PMU tier-1 parity: per-event totals of the RTL SoC testbench (SOC_TB_PMU=1) vs the trace-model (PMU=1), one program.
#   usage: pmu_parity.sh <prog.bin> [core_tb] [trace-model simulator]
# Only the events of "RTL tier 1" (trace-model include/pmu_events.def) are compared; they must be equal.
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/.." && pwd)
P=$1; SOC=${2:-$ROOT/build/core/obj/core_tb}; TM=${3:-$ROOT/../trace-model/build/simulator}
DEF=${PMU_EVENTS_DEF:-$ROOT/../trace-model/include/pmu_events.def}
T1="CYCLES INSTRET COMMIT_LOAD COMMIT_STORE COMMIT_BRANCH COMMIT_JUMP CYC_COMMIT_ZERO CYC_COMMIT_FULL BR_MISPRED FLUSH_EXCEPTION FLUSH_OTHER SLOT_FIRE SLOT_KILLED SLOT_FE_EMPTY SLOT_FE_RECOV_MISPRED SLOT_FE_RECOV_FLUSH SLOT_BE CYC_RECOVERING"
TMF=$(mktemp -d)
trap 'rm -rf "$TMF"' EXIT
tm_rc=0
PMU=1 PMU_OUT=$TMF/p PMU_PCPROF=0 "$TM" "$P" > "$TMF/tm.log" 2>&1 || tm_rc=$?
if [ "$tm_rc" -ne 0 ]; then
  echo "ERROR: pmu_parity: trace-model failed (rc=$tm_rc)" >&2
  tail -20 "$TMF/tm.log" >&2
  exit 1
fi
rtl_rc=0
SOC_TB_PMU=1 "$SOC" "$P" 20000000 > "$TMF/rtl.log" 2>&1 || rtl_rc=$?
if [ "$rtl_rc" -ne 0 ]; then
  echo "ERROR: pmu_parity: RTL core_tb failed (rc=$rtl_rc)" >&2
  tail -20 "$TMF/rtl.log" >&2
  exit 1
fi
python3 - "$DEF" "$TMF" "$T1" <<'PY'
import re, sys, csv
deffile, d, t1 = sys.argv[1], sys.argv[2], sys.argv[3].split()
names = [m.group(1) for l in open(deffile) if (m := re.match(r'\s*PMU_EV\((\w+),', l))]
tm = {r['event']: int(r['count']) for r in csv.DictReader(open(f"{d}/p_events.csv"))}
rtl = {}
for l in open(f"{d}/rtl.log", errors="ignore"):
    m = re.match(r'PMU_EV (\d+) (\d+)', l)
    if m:
        idx = int(m.group(1))
        if idx < len(names):
            rtl[names[idx]] = int(m.group(2))
bad = 0
for n in t1:
    tv, rv = tm.get(n), rtl.get(n)
    ok = (tv is not None) and (rv is not None) and (tv == rv)
    bad += not ok
    print(f"{'OK  ' if ok else 'DIFF'} {n:18} trace-model {tv!s:>10}  rtl {rv!s:>10}")
print("PMU_PARITY", "PASS" if not bad else f"FAIL ({bad} events differ/missing)")
sys.exit(1 if bad else 0)
PY
