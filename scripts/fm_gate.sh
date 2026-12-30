#!/usr/bin/env bash
# fm_gate.sh <core_tb> <outdir>: every program in scripts/ref_cycles.txt on the RTL core+memsys (soc_top) with per-commit FM check.
#   build the testbench with  SOC_FM=1 CORE_OUT=<abs dir> bash tb/core/build.sh   (CORE_OUT must be an absolute path)
#   PASS = ebreak reached within 3x(ref)+20000 cycles and no [FM] mismatch line ("rtl=" / "rejects"); the
#   "[FM] N instructions checked" summary line is not a mismatch. Writes <outdir>/<name>.log and <outdir>/summary.txt
#   ("PASS name cycles committed ref=..."). Cycles are not compared here: compare summary.txt with ref_cycles.txt / trace-model.
#   Scheduling & NUMA env knobs:
#     JOBS           worker concurrency (default: auto-sized from physical cores / TB_THREADS to avoid spin-barrier oversubscription)
#     FM_GATE_NUMA=1 bind each worker slot to a single NUMA socket's physical cores via taskset (default: 1 on Linux when taskset exists)
#     TB_THREADS     threads per core_tb instance (default: auto-detected from Vsoc_top.mk next to core_tb, else 1)
#     TB_LONG        optional high-thread core_tb binary used for long programs (ref >= LONG_THRESH, default 100000)
#     REF_CYCLES     reference table (default: scripts/ref_cycles.txt; automatically sorted longest-first for LPT scheduling)
#     CHECK_CYCLES=1 fail if any PASS program's cycle count differs from REF_CYCLES
set -uo pipefail
ROOT=$(cd "$(dirname "$0")/.." && pwd); . "$ROOT/scripts/env.sh"
TB=$1; OUT=$2; mkdir -p "$OUT"
[ -x "$TB" ] || { echo "ERROR: fm_gate: core_tb not executable: $TB" >&2; exit 2; }
TB_LONG=${TB_LONG:-}
[ -z "$TB_LONG" ] || [ -x "$TB_LONG" ] || { echo "ERROR: fm_gate: TB_LONG not executable: $TB_LONG" >&2; exit 2; }
REF_FILE="${REF_CYCLES:-$ROOT/scripts/ref_cycles.txt}"
[ -f "$REF_FILE" ] || { echo "ERROR: fm_gate: ref_cycles file not found: $REF_FILE" >&2; exit 2; }
{ ls "$TTG_PROGS"/tests/*/*.bin "$ROOT"/programs/directed/*.bin 2>/dev/null || true; echo "$TTG_BIG/dhrystone.bin"; echo "$TTG_BIG/coremark.bin"; } > "$OUT/progs.txt"

# Auto-detect compiled Verilator thread count from Vsoc_top.cpp next to core_tb
TB_CPP="$(dirname "$TB")/Vsoc_top.cpp"
if [ -z "${TB_THREADS:-}" ]; then
  if [ -f "$TB_CPP" ]; then
    TB_THREADS=$(sed -n 's/.*Vsoc_top::threads().*return \([0-9]*\).*/\1/p' "$TB_CPP" | head -1)
  fi
  TB_THREADS=${TB_THREADS:-1}
fi
[ "$TB_THREADS" -lt 1 ] 2>/dev/null && TB_THREADS=1

# Discover per-NUMA-socket physical CPU masks on Linux (avoids cross-socket LLC thrashing and SMT contention)
NUMA_MASKS=()
NPHYS=0
if [ "${FM_GATE_NUMA:-1}" = 1 ] && [ "$(uname -s)" = "Linux" ] && command -v taskset >/dev/null 2>&1 && [ -d /sys/devices/system/node/node0 ]; then
  while IFS= read -r mask; do
    [ -n "$mask" ] && NUMA_MASKS+=("$mask")
  done < <(python3 -c '
import glob, os
def parse_list(s):
    out = set()
    for part in s.strip().split(","):
        if not part: continue
        if "-" in part:
            a, b = part.split("-")
            out.update(range(int(a), int(b) + 1))
        else:
            out.add(int(part))
    return out
phys = set()
for p in glob.glob("/sys/devices/system/cpu/cpu[0-9]*/topology/thread_siblings_list"):
    try:
        s = open(p).read().strip()
        first = min(parse_list(s))
        phys.add(first)
    except Exception:
        pass
for n in sorted(glob.glob("/sys/devices/system/node/node[0-9]*"), key=lambda x: int(os.path.basename(x)[4:])):
    cpuf = os.path.join(n, "cpulist")
    if not os.path.exists(cpuf): continue
    cpus = sorted(parse_list(open(cpuf).read()) & (phys if phys else parse_list(open(cpuf).read())))
    if cpus:
        # compact range notation
        ranges = []
        s = e = cpus[0]
        for c in cpus[1:]:
            if c == e + 1: e = c
            else:
                ranges.append(f"{s}-{e}" if s != e else f"{s}")
                s = e = c
        ranges.append(f"{s}-{e}" if s != e else f"{s}")
        print(",".join(ranges))
' 2>/dev/null || true)
  NPHYS=$(python3 -c '
import glob
s = set()
for p in glob.glob("/sys/devices/system/cpu/cpu[0-9]*/topology/thread_siblings_list"):
    try: s.add(open(p).read().strip())
    except Exception: pass
print(len(s))
' 2>/dev/null || echo 0)
fi

NCPU=$(getconf _NPROCESSORS_ONLN 2>/dev/null || echo 8)
[ "${NPHYS:-0}" -le 0 ] && NPHYS=$NCPU
NNUMA=${#NUMA_MASKS[@]}

MAX_MT_JOBS=0
if [ "$TB_THREADS" -gt 1 ]; then
  # Never oversubscribe physical cores with busy-spinning Verilator threads (prevents spin-barrier convoying)
  MAX_MT_JOBS=$(( NPHYS / TB_THREADS ))
  [ "$MAX_MT_JOBS" -lt 1 ] && MAX_MT_JOBS=1
  [ "$NNUMA" -gt 0 ] && [ "$MAX_MT_JOBS" -lt "$NNUMA" ] && MAX_MT_JOBS=$NNUMA
  [ "$MAX_MT_JOBS" -gt 24 ] && MAX_MT_JOBS=24
fi

if [ -z "${JOBS:-}" ]; then
  if [ "$TB_THREADS" -gt 1 ]; then
    JOBS=$MAX_MT_JOBS
  else
    DJOBS=$(( NCPU / 2 )); [ "$DJOBS" -lt 6 ] && DJOBS=6; [ "$DJOBS" -gt 16 ] && DJOBS=16
    JOBS=$DJOBS
  fi
elif [ "$TB_THREADS" -gt 1 ] && [ "${FM_GATE_ALLOW_OVERSUB:-0}" != 1 ] && [ "$JOBS" -gt "$MAX_MT_JOBS" ]; then
  JOBS=$MAX_MT_JOBS
fi

# Sort jobs longest-first (LPT scheduling) so long tails (pf-stress, timer-mmio, memory-stress-small, coremark, itt-dispatch) start at t=0
JOBLIST="$OUT/.jobs_lpt.txt"
grep -v '^#' "$REF_FILE" | grep . | sort -k1,1nr > "$JOBLIST"

LONG_THRESH=${LONG_THRESH:-100000}

run_one() {
  local ref=$1 rel=$2 pin=$3
  local n p bin sim_rc=0
  n=$(basename "$rel" .bin)
  p=$(grep -F "/$rel" "$OUT/progs.txt" | head -1); [ -n "$p" ] || { echo "SKIP $n"; return; }
  bin="$TB"
  if [ -n "$TB_LONG" ] && [ "$ref" -ge "$LONG_THRESH" ]; then bin="$TB_LONG"; fi
  if [ -n "$pin" ]; then
    SOC_TB_FM=1 SOC_TB_COV_OUT="$OUT/$n.cov.dat" taskset -c "$pin" perl -e 'alarm 5400; exec @ARGV' "$bin" "$p" $((ref * 3 + 20000)) > "$OUT/$n.log" 2>&1 || sim_rc=$?
  else
    SOC_TB_FM=1 SOC_TB_COV_OUT="$OUT/$n.cov.dat" perl -e 'alarm 5400; exec @ARGV' "$bin" "$p" $((ref * 3 + 20000)) > "$OUT/$n.log" 2>&1 || sim_rc=$?
  fi
  local l fm sva cyc
  l=$(grep -a "sim-time" "$OUT/$n.log" | head -1)
  fm=$(grep -aE "^\[FM\].*(rtl=|rejects)" "$OUT/$n.log" | wc -l | tr -d " ")
  sva=$(grep -aE "%Error|Assertion failed|\[SVA_" "$OUT/$n.log" | wc -l | tr -d " ")
  cyc=$(echo "$l" | sed -n 's/.*= \([0-9]*\), committed= \([0-9]*\).*/\1 \2/p')
  if [ "$sim_rc" -eq 0 ] && [ -n "$cyc" ] && [ "$fm" = 0 ] && [ "$sva" = 0 ] && ! echo "$l" | grep -q "NO EBREAK"; then
    echo "PASS $n $cyc ref=$ref"
  else
    echo "FAIL $n rc=$sim_rc fm=$fm sva=$sva $l"
  fi
}

# Dynamic LPT worker pool: JOBS persistent workers pull from a shared atomic queue; each worker is pinned to 1 NUMA socket
QUEUE_LOCK="$OUT/.q.lock"
QUEUE_IDX="$OUT/.q.idx"
echo 1 > "$QUEUE_IDX"
TOTAL_JOBS=$(wc -l < "$JOBLIST" | tr -d ' ')
if [ "$TOTAL_JOBS" -eq 0 ]; then
  echo "ERROR: fm_gate: empty joblist from $REF_FILE" >&2
  exit 1
fi
RES_DIR="$OUT/.res"; rm -rf "$RES_DIR"; mkdir -p "$RES_DIR"

worker() {
  local wid=$1 pin=$2
  local idx rc line ref rel
  while true; do
    idx=$(flock "$QUEUE_LOCK" bash -c '
      set -euo pipefail
      i=$(cat "$1")
      case "$i" in ""|*[!0-9]*) exit 2 ;; esac
      if [ "$i" -le "$2" ]; then
        echo $((i + 1)) > "$1"
        echo "$i"
      else
        echo "DONE"
      fi
    ' _ "$QUEUE_IDX" "$TOTAL_JOBS")
    rc=$?
    if [ "$rc" -ne 0 ]; then
      echo "ERROR: fm_gate worker $wid: queue flock failed (rc=$rc)" >&2
      return 1
    fi
    if [ "$idx" = "DONE" ]; then
      break
    fi
    case "$idx" in
      ""|*[!0-9]*)
        echo "ERROR: fm_gate worker $wid: invalid queue index '$idx'" >&2
        return 1
        ;;
    esac
    if [ "$idx" -lt 1 ] || [ "$idx" -gt "$TOTAL_JOBS" ]; then
      echo "ERROR: fm_gate worker $wid: out-of-range queue index '$idx' (total=$TOTAL_JOBS)" >&2
      return 1
    fi
    line=$(sed -n "${idx}p" "$JOBLIST")
    read -r ref rel <<< "$line"
    if [ -z "${ref:-}" ] || [ -z "${rel:-}" ]; then
      echo "ERROR: fm_gate worker $wid: malformed joblist line $idx ('$line')" >&2
      return 1
    fi
    run_one "$ref" "$rel" "$pin" >> "$RES_DIR/w${wid}.txt" || {
      echo "ERROR: fm_gate worker $wid: run_one failed on $rel" >&2
      return 1
    }
  done
  return 0
}

WORKER_RC=0
# If flock is unavailable (e.g. macOS), fall back cleanly to xargs -P
if command -v flock >/dev/null 2>&1; then
  PIDS=()
  for ((w=0; w<JOBS; w++)); do
    pin=""
    if [ "$NNUMA" -gt 0 ]; then pin="${NUMA_MASKS[$((w % NNUMA))]}"; fi
    worker "$w" "$pin" &
    PIDS+=($!)
  done
  for pid in "${PIDS[@]}"; do
    if ! wait "$pid"; then
      WORKER_RC=1
    fi
  done
  shopt -s nullglob
  res_files=("$RES_DIR"/w*.txt)
  shopt -u nullglob
  if [ "${#res_files[@]}" -gt 0 ]; then
    cat "${res_files[@]}" | sort > "$OUT/summary.txt"
  else
    : > "$OUT/summary.txt"
  fi
  rm -rf "$RES_DIR" "$QUEUE_LOCK" "$QUEUE_IDX"
else
  export -f run_one; export OUT TB TB_LONG LONG_THRESH
  if ! xargs -P "$JOBS" -L1 bash -c 'run_one "$0" "$1" ""' < "$JOBLIST" | sort > "$OUT/summary.txt"; then
    WORKER_RC=1
  fi
fi

# Verify exact 1:1 completeness and uniqueness between JOBLIST and summary.txt
EXPECTED_SET="$OUT/.expected.txt"
ACTUAL_SET="$OUT/.actual.txt"
awk '{ n=$2; sub(/^.*\//, "", n); sub(/\.bin$/, "", n); print n }' "$JOBLIST" | sort > "$EXPECTED_SET"
awk 'NF >= 2 { print $2 }' "$OUT/summary.txt" | sort > "$ACTUAL_SET"
ACTUAL_JOBS=$(wc -l < "$ACTUAL_SET" | tr -d ' ')
COMPLETE_RC=0
diff -u "$EXPECTED_SET" "$ACTUAL_SET" > "$OUT/.completeness.diff" 2>&1
DIFF_RC=$?
if [ "$ACTUAL_JOBS" -ne "$TOTAL_JOBS" ] || [ "$DIFF_RC" -ne 0 ]; then
  COMPLETE_RC=1
  echo "ERROR: fm_gate summary completeness mismatch (expected=$TOTAL_JOBS actual=$ACTUAL_JOBS):" >&2
  head -30 "$OUT/.completeness.diff" >&2
fi
rm -f "$JOBLIST" "$EXPECTED_SET" "$ACTUAL_SET" "$OUT/.completeness.diff"

PASS_N=$(grep -c '^PASS ' "$OUT/summary.txt" || true)
FAIL_N=$(grep -c '^FAIL ' "$OUT/summary.txt" || true)
SKIP_N=$(grep -c '^SKIP ' "$OUT/summary.txt" || true)
echo "== $(basename "$OUT"): PASS $PASS_N  FAIL $FAIL_N  SKIP $SKIP_N"
CYC_DIFF=$(awk '$1=="PASS" { split($5, r, "="); if ($3 != r[2]) d++ } END { print d+0 }' "$OUT/summary.txt")
echo "cycles different from ref_cycles.txt: $CYC_DIFF"

if [ "$WORKER_RC" -ne 0 ] || [ "$COMPLETE_RC" -ne 0 ]; then
  echo "ERROR: fm_gate aborted due to worker/queue failure (worker_rc=$WORKER_RC completeness_rc=$COMPLETE_RC)" >&2
  exit 1
fi
if [ "$FAIL_N" -ne 0 ] || [ "$SKIP_N" -ne 0 ] || [ "$PASS_N" -ne "$TOTAL_JOBS" ]; then
  echo "ERROR: fm_gate FAILED (pass=$PASS_N fail=$FAIL_N skip=$SKIP_N expected=$TOTAL_JOBS)" >&2
  exit 1
fi
if [ "${CHECK_CYCLES:-0}" = 1 ] && [ "$CYC_DIFF" -ne 0 ]; then
  echo "ERROR: fm_gate FAILED: $CYC_DIFF program(s) differ from ref_cycles (CHECK_CYCLES=1)" >&2
  exit 1
fi
