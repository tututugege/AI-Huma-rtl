#!/usr/bin/env bash
# Formal Combinational Equivalence Check + 1-bit Fault-Injection self-test for Wave 8 W8-B (bpu).
# Uses Yosys + yosys-slang + Bitwuzla (SMT2) against the REAL production RTL modules:
#   - cec_w8b_c2c:     bpu_s2_late_eval.sv + bpu_types_pkg::bpu_s3_can_skip_mask
#   - cec_w8b_c2b:     bpu_spec.sv (hardwired u_q1 + hoisted use_q1)
#   - cec_w8b_sc_hist: bpu_sc_hist.sv (Pair-A/Pair-B imli + outer use_s0 mux)
set -euo pipefail

DIR=$(cd "$(dirname "$0")" && pwd)
RTL_ROOT=$(cd "$DIR/../.." && pwd)
AI_HUMA_ROOT=$(cd "$RTL_ROOT/.." && pwd)

if [ -f "$AI_HUMA_ROOT/local.env" ]; then
  # shellcheck disable=SC1091
  source "$AI_HUMA_ROOT/local.env"
fi
if [ -d "${CLUSTER_TOOLS_DIR:-/opt/eda-tools}/bitwuzla-0.11.1" ]; then
  export PATH="${CLUSTER_TOOLS_DIR:-/opt/eda-tools}/bitwuzla-0.11.1:$PATH"
fi
if [ -n "${OSS_CAD_BIN:-}" ] && [ -d "$OSS_CAD_BIN" ]; then
  export PATH="$OSS_CAD_BIN:$PATH"
elif [ -d "${CLUSTER_TOOLS_DIR:-/opt/eda-tools}/oss-cad-suite/bin" ]; then
  export PATH="${CLUSTER_TOOLS_DIR:-/opt/eda-tools}/oss-cad-suite/bin:$PATH"
fi

YOSYS_BIN="${YOSYS_BIN:-$(command -v yosys 2>/dev/null || true)}"
BITWUZLA_BIN="${BITWUZLA_BIN:-$(command -v bitwuzla 2>/dev/null || true)}"
SLANG_SO="${SLANG:-${YOSYS_SLANG_SO:-${CLUSTER_TOOLS_DIR:-/opt/eda-tools}/oss-cad-suite/share/yosys/plugins/slang.so}}"

if [ -z "$YOSYS_BIN" ] || [ -z "$BITWUZLA_BIN" ] || [ ! -f "$SLANG_SO" ]; then
  echo "ERROR: missing formal tools (YOSYS_BIN=$YOSYS_BIN BITWUZLA_BIN=$BITWUZLA_BIN SLANG_SO=$SLANG_SO)" >&2
  exit 2
fi

OUT_DIR="${OUT_DIR:-/tmp/w8b_cec_$$}"
rm -rf "$OUT_DIR"
mkdir -p "$OUT_DIR"
trap 'rm -rf "$OUT_DIR"' EXIT

run_one() {
  local mode=$1   # proof | fi
  local name=$2
  local top=$3
  local ev=$4
  local files_str=$5
  local fi_target=${6:-}
  local fi_find=${7:-}
  local fi_repl=${8:-}

  local work="$OUT_DIR/$name"
  mkdir -p "$work"

  local src_list=()
  local f
  for f in $files_str; do
    if [ "$mode" = "fi" ] && [ "$f" = "$fi_target" ]; then
      local mut="$work/mut_$(basename "$f")"
      python3 - "$RTL_ROOT/$f" "$mut" "$fi_find" "$fi_repl" <<'PY'
import sys
src, dst, needle, repl = sys.argv[1:5]
txt = open(src, encoding="utf-8").read()
if needle not in txt:
    sys.stderr.write(f"FI_ERROR: needle not found in {src}: {needle!r}\n")
    sys.exit(1)
open(dst, "w", encoding="utf-8").write(txt.replace(needle, repl, 1))
PY
      src_list+=("$mut")
    else
      src_list+=("$RTL_ROOT/$f")
    fi
  done

  local pkg_list=()
  while IFS= read -r pf; do
    [ -n "$pf" ] || continue
    if [ "$mode" = "fi" ] && [ "$pf" = "$fi_target" ]; then
      local mut_pkg="$work/mut_$(basename "$pf")"
      python3 - "$RTL_ROOT/$pf" "$mut_pkg" "$fi_find" "$fi_repl" <<'PY'
import sys
src, dst, needle, repl = sys.argv[1:5]
txt = open(src, encoding="utf-8").read()
if needle not in txt:
    sys.stderr.write(f"FI_ERROR: needle not found in {src}: {needle!r}\n")
    sys.exit(1)
open(dst, "w", encoding="utf-8").write(txt.replace(needle, repl, 1))
PY
      pkg_list+=("$mut_pkg")
    else
      pkg_list+=("$RTL_ROOT/$pf")
    fi
  done < <(python3 "$RTL_ROOT/scripts/list_sv_files.py" --pkgs "$RTL_ROOT" "${src_list[@]}")

  local ev_cmd=""
  if [ "$ev" = "1" ]; then
    ev_cmd="dffunmap; delete t:\$dff; setundef -undriven -expose; opt_clean"
  fi

  local t0 t1
  t0=$(date +%s%3N)
  "$YOSYS_BIN" -m "$SLANG_SO" -q -l "$work/yosys.log" -p "
    read_slang -D SYNTHESIS --top $top --std 1800-2017 --unroll-limit=100000 -I $RTL_ROOT/rtl/common ${pkg_list[*]} ${src_list[*]}
    hierarchy -check -top $top
    proc -norom; flatten; opt_expr; opt_clean; memory_map; opt -fast
    $ev_cmd
    setundef -zero; opt_clean
    write_smt2 -wires $work/miter.smt2
  " > "$work/yosys.err" 2>&1

  cat >> "$work/miter.smt2" <<EOF
(declare-const s0 |${top}_s|)
(assert (|${top}_h| s0))
(assert (|${top}_n assume_ok| s0))
(check-sat)
(push 1)
(assert (|${top}_n trigger| s0))
(check-sat)
(pop 1)
EOF

  local raw r1 r2
  raw=$(timeout 180 "$BITWUZLA_BIN" "$work/miter.smt2" 2>"$work/solver.err")
  r1=$(echo "$raw" | sed -n '1p' | tr -d '\r ')
  r2=$(echo "$raw" | sed -n '2p' | tr -d '\r ')
  t1=$(date +%s%3N)

  if [ "$r1" != "sat" ]; then
    echo "FAIL  $name  ($((t1-t0))ms)  VACUOUS assume_ok=$r1" >&2
    return 1
  fi
  if [ "$mode" = "proof" ] && [ "$r2" = "unsat" ]; then
    echo "PASS  $name  ($((t1-t0))ms)  assume_ok=SAT  trigger=UNSAT (PROVED)"
    return 0
  elif [ "$mode" = "fi" ] && [ "$r2" = "sat" ]; then
    echo "PASS  $name  ($((t1-t0))ms)  assume_ok=SAT  trigger=SAT (FI CAUGHT)"
    return 0
  else
    echo "FAIL  $name  ($((t1-t0))ms)  mode=$mode assume_ok=$r1 trigger=$r2" >&2
    return 1
  fi
}

echo "=== Wave 8 W8-B Formal CEC (Yosys + slang + Bitwuzla) ==="
run_one proof cec_w8b_c2c     cec_w8b_c2c     0 "rtl/frontend/bpu/bpu_s2_late_eval.sv tests/w8b_bpu_eq/cec_w8b_comb.sv"
run_one proof cec_w8b_c2b     cec_w8b_c2b     1 "rtl/frontend/bpu/bpu_hist_vec.sv rtl/frontend/bpu/bpu_hist_vec_rf.sv rtl/frontend/bpu/bpu_spec.sv tests/w8b_bpu_eq/cec_w8b_comb.sv"
run_one proof cec_w8b_sc_hist cec_w8b_sc_hist 1 "rtl/frontend/bpu/bpu_sc_hist.sv tests/w8b_bpu_eq/cec_w8b_comb.sv"

echo "=== Wave 8 W8-B Formal 1-bit Fault Injection (4/4 SAT CEX required) ==="
run_one fi fi_c2c_cskip  cec_w8b_c2c     0 "rtl/frontend/bpu/bpu_s2_late_eval.sv tests/w8b_bpu_eq/cec_w8b_comb.sv" \
  "rtl/frontend/bpu/bpu_types_pkg.sv" \
  "ftb_sat = pdir ? (sl_ctr == 2'd3) : (sl_ctr == 2'd0);" \
  "ftb_sat = pdir ? (sl_ctr == 2'd3) : (sl_ctr == 2'd1);"

run_one fi fi_c2c_after  cec_w8b_c2c     0 "rtl/frontend/bpu/bpu_s2_late_eval.sv tests/w8b_bpu_eq/cec_w8b_comb.sv" \
  "rtl/frontend/bpu/bpu_s2_late_eval.sv" \
  "after_win = |(s3_slot_tk_pre & off_gt[k]);" \
  "after_win = |(s3_slot_tk_pre & off_bef[k]);"

run_one fi fi_c2c_s3bh   cec_w8b_c2c     0 "rtl/frontend/bpu/bpu_s2_late_eval.sv tests/w8b_bpu_eq/cec_w8b_comb.sv" \
  "rtl/frontend/bpu/bpu_s2_late_eval.sv" \
  "s3_bh_c.dirs[r] = |(rk_hit[r] & ~after_win_v & s3_slot_tk_pre);" \
  "s3_bh_c.dirs[r] = |(rk_hit[r] & s3_slot_tk_pre);"

run_one fi fi_c2b_hoist  cec_w8b_c2b     1 "rtl/frontend/bpu/bpu_hist_vec.sv rtl/frontend/bpu/bpu_hist_vec_rf.sv rtl/frontend/bpu/bpu_spec.sv tests/w8b_bpu_eq/cec_w8b_comb.sv" \
  "rtl/frontend/bpu/bpu_spec.sv" \
  "assign use_q1     = !refetch &&  issue && g0_h_en;" \
  "assign use_q1     = !refetch &&  issue;"

run_one fi fi_sc_imli    cec_w8b_sc_hist 1 "rtl/frontend/bpu/bpu_sc_hist.sv tests/w8b_bpu_eq/cec_w8b_comb.sv" \
  "rtl/frontend/bpu/bpu_sc_hist.sv" \
  "e1        = inc[1] && !clr[2] && !clr[3];" \
  "e1        = inc[1] && !clr[2];"

echo "=== ALL W8-B FORMAL CEC PROOFS (3/3) & FI (5/5) PASSED ==="
