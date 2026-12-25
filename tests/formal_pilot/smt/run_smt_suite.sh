#!/usr/bin/env bash
# Run Pilot 1 (Rename/FreeList/ROB) and Pilot 2 (LSU Forwarding/RawQ/WCB/LR-SC/W7-B2)
# SMT-LIB2 unbounded inductive proofs with independent dual-solver checking (Bitwuzla 0.11.1 + Boolector).
set -euo pipefail

DIR=$(cd "$(dirname "$0")" && pwd)
OUT=${OUT:-/tmp/worker_i_smt_out}
SOLVERS=${SOLVERS:-bitwuzla,boolector}
JOBS=${JOBS:-8}
TIMEOUT=${TIMEOUT:-90}
BWZ=${BWZ:-${CLUSTER_TOOLS_DIR:-/opt/eda-tools}/bitwuzla-0.11.1/bitwuzla}
Z3=${Z3:-${CLUSTER_TOOLS_DIR:-/opt/eda-tools}/oss-cad-suite/bin/z3}

export PATH="${CLUSTER_TOOLS_DIR:-/opt/eda-tools}/oss-cad-suite/bin:$PATH"
mkdir -p "$OUT/p1" "$OUT/p2"

python3 -u "$DIR/prove_pilot1_rename.py" \
  --out-dir "$OUT/p1" --solvers "$SOLVERS" \
  --bitwuzla-bin "$BWZ" --z3-bin "$Z3" --timeout "$TIMEOUT" --jobs "$JOBS"

python3 -u "$DIR/prove_pilot2_lsu.py" \
  --out-dir "$OUT/p2" --solvers "$SOLVERS" \
  --bitwuzla-bin "$BWZ" --z3-bin "$Z3" --timeout "$TIMEOUT" --jobs "$JOBS"
