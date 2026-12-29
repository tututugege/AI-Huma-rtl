#!/usr/bin/env python3
"""Find the first point where the RTL and the trace-model disagree.

usage: align_check.py <model_stderr> <model_series.csv> <rtl_stdout> <rtl_stderr> <pmu_events.def> [--bin N] [--skip K]
  --full-intervals CYCLES PERIOD: require and compare every complete boot PMU interval, including the last.
  --skip K: do not compare the first K PMU intervals (a run restored from a checkpoint: interval 0 holds the restore program's statistics)

Two independent kinds of evidence, both written by the simulators themselves (scripts/align_check.sh runs them):
  * PMU time series: the tier-1 event counts of every PMU_INTERVAL cycles (model: PMU=1 CSV, RTL: SOC_TB_PMU_IV lines).  The first interval in
    which any event count differs says which subsystem diverges first and within how many cycles.
  * fingerprints (trace-model front-end/BPU/fpr.h, same code in the RTL testbench): per bin of FPR cycles, the number of PTAB writes (PT) and of
    predictor-table updates (UP) and a commutative hash of them.  The first bin whose (count, hash) differs is the first divergence of that stream.
Exit status 0 = no difference in the compared range, 1 = a difference was found.  The last (incomplete) interval / bin of each run is ignored.
"""
import csv, re, sys

def names_from_def(path):
    return [m.group(1) for l in open(path) if (m := re.match(r'\s*PMU_EV\((\w+),', l))]

def read_fpr(path):
    d = {"PT": {}, "UP": {}}
    for l in open(path, errors="ignore"):
        m = re.match(r'FPR (PT|UP) bin=(\d+) n=(\d+) h=([0-9a-f]+)', l)
        if m: d[m.group(1)][int(m.group(2))] = (int(m.group(3)), m.group(4))
    return d

def main():
    args = sys.argv[1:]
    expected = None
    if "--full-intervals" in args:
        pos = args.index("--full-intervals")
        cycles, period = map(int, args[pos + 1:pos + 3])
        if period <= 0 or cycles < period:
            sys.exit("PMU series: boot run has no complete interval")
        expected = list(range(period, cycles + 1, period))
        args = args[:pos] + args[pos + 3:]
    a = [x for x in args if not x.startswith("--")]
    binw = int(sys.argv[sys.argv.index("--bin") + 1]) if "--bin" in sys.argv else 256
    if "--bin" in sys.argv: a.remove(sys.argv[sys.argv.index("--bin") + 1])
    skip = int(sys.argv[sys.argv.index("--skip") + 1]) if "--skip" in sys.argv else 0
    if "--skip" in sys.argv: a.remove(sys.argv[sys.argv.index("--skip") + 1])
    tm_err, tm_csv, rtl_out, rtl_err, deffile = a[:5]
    names = names_from_def(deffile)
    bad = 0
    expect_fpr = ("--bin" in sys.argv) or ("--require-fpr" in sys.argv) or (expected is None)
    # ---- PMU series
    if expected is not None and tm_csv == "-":
        sys.exit("PMU series: --full-intervals requires a model CSV")
    tm = list(csv.DictReader(open(tm_csv))) if tm_csv != "-" else []
    rtl = []
    for l in open(rtl_out, errors="ignore"):
        k = l.find("PMU_IV ")   # not necessarily at the start of the line: the console text of an unfinished line (OpenSBI banner) comes first
        if k >= 0:
            f = l[k:].split(); rtl.append((int(f[1]), [int(x) for x in f[2:]]))
    t1 = ["CYCLES", "INSTRET", "COMMIT_LOAD", "COMMIT_STORE", "COMMIT_BRANCH", "COMMIT_JUMP", "CYC_COMMIT_ZERO", "CYC_COMMIT_FULL", "BR_MISPRED",
          "FLUSH_EXCEPTION", "FLUSH_OTHER", "SLOT_FIRE", "SLOT_KILLED", "SLOT_FE_EMPTY", "SLOT_FE_RECOV_MISPRED", "SLOT_FE_RECOV_FLUSH", "SLOT_BE", "CYC_RECOVERING"]
    n = min(len(tm), len(rtl)) - 1   # the last interval may be incomplete
    if expected is not None:
        if ([int(row["cycle"]) for row in tm[:len(expected)]] != expected or
                [cycle for cycle, _ in rtl[:len(expected)]] != expected):
            sys.exit("PMU series: missing or misaligned complete interval")
        if any(event not in names or event not in tm[0] for event in t1):
            sys.exit("PMU series: missing tier-1 event definition")
        last_index = max(names.index(event) for event in t1)
        if any(len(values) <= last_index for _, values in rtl[:len(expected)]):
            sys.exit("PMU series: incomplete RTL event record")
        n = len(expected)
    first = None
    for i in range(skip, max(n, 0)):
        diffs = []
        for e in t1:
            if e not in names or e not in tm[i]: continue
            idx = names.index(e)
            if idx >= len(rtl[i][1]): continue
            if int(tm[i][e]) != rtl[i][1][idx]: diffs.append((e, int(tm[i][e]), rtl[i][1][idx]))
        if diffs: first = (i, diffs); break
    if tm_csv == "-":
        print("PMU series: skipped (tm_csv='-')")
    elif not tm or not rtl:
        print("PMU series: FAIL (missing series: trace-model %d rows, rtl %d rows)" % (len(tm), len(rtl)))
        bad = 1
    elif first:
        i, diffs = first
        print("PMU series: first difference in interval %d (cycles %s..%s):" % (i, rtl[i - 1][0] if i else 0, rtl[i][0]))
        for e, x, y in diffs: print("   %-22s trace-model %8d   rtl %8d" % (e, x, y))
        bad = 1
    elif max(n - skip, 0) <= 0:
        print("PMU series: FAIL (0 complete intervals compared: trace-model %d rows, rtl %d rows, skip=%d)" % (len(tm), len(rtl), skip))
        bad = 1
    else:
        print("PMU series: %d intervals compared, tier-1 events equal" % (n - skip))
    # ---- fingerprints
    fm, fr = read_fpr(tm_err), read_fpr(rtl_err)
    for s in ("PT", "UP"):
        a_, b_ = fm[s], fr[s]
        if not a_ and not b_:
            if expect_fpr:
                print("%s fingerprint: FAIL (no FPR lines on either side)" % s)
                bad = 1
            else:
                print("%s fingerprint: not compared (no FPR lines)" % s)
            continue
        if not a_ or not b_:
            print("%s fingerprint: FAIL (missing FPR on one side: trace-model %d bins, rtl %d bins)" % (s, len(a_), len(b_)))
            bad = 1
            continue
        lim = min(max(a_), max(b_))   # compare the bins both runs completed
        if lim <= 0:
            print("%s fingerprint: FAIL (no completed bins to compare: lim=%d, trace-model %d / rtl %d non-empty bins)" % (s, lim, len(a_), len(b_)))
            bad = 1
            continue
        diff = None
        for k in sorted(set(a_) | set(b_)):
            if k >= lim: break
            if a_.get(k) != b_.get(k): diff = k; break
        if diff is None:
            print("%s fingerprint: bins 0..%d equal (%d / %d non-empty bins)" % (s, lim - 1, len(a_), len(b_)))
        else:
            lo, hi = diff * binw, (diff + 1) * binw - 1
            print("%s fingerprint: first difference in bin %d (cycles %d..%d): trace-model %s  rtl %s" % (s, diff, lo, hi, a_.get(diff), b_.get(diff)))
            print("   drill down: FPR=%d FPR_DUMP=%d:%d on both, FPRRAW lines of stream %s" % (binw, lo, hi, s))
            bad = 1
    return bad

sys.exit(main())
