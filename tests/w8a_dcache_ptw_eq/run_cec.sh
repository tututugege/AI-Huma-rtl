#!/usr/bin/env bash
# Push-button Yosys + slang + Bitwuzla Formal CEC + 5/5 Fault-Injection self-check for Wave 8 W8-A:
#   1) cec_w8a_berti_tab_t2    : dcache_pf_berti_tab Stage T2 16x16 pairwise tournament vs frozen merge_min2
#   2) cec_w8a_mem_route_state : mem_route_state ic_start_de (ic_addr_eff_line) vs route_addr_d
#   3) cec_w8a_ptw_walk        : ptw_walk_engine (dtlb_q + state_q event_hit) + ptw_walk_l2tlb (parallel PWC)
#   4) 5/5 mandatory 1-bit production RTL fault injections (ALL 5 MUST produce SAT CEX!)
set -euo pipefail

SCRIPT_DIR=$(cd "$(dirname "$0")" && pwd)
RTL_ROOT=$(cd "$SCRIPT_DIR/../.." && pwd)
AI_HUMA_ROOT=$(cd "$RTL_ROOT/.." && pwd)
OUT_DIR="${OUT_DIR:-/tmp/w8a_cec_$$}"

# Load local cluster environment if present
if [ -f "$AI_HUMA_ROOT/local.env" ]; then
  # shellcheck disable=SC1091
  source "$AI_HUMA_ROOT/local.env"
fi

# Locate formal tools (local.env / CLUSTER_TOOLS_DIR / PATH)
if [ -d "${CLUSTER_TOOLS_DIR:-/opt/eda-tools}/bitwuzla-0.11.1" ]; then
  export PATH="${CLUSTER_TOOLS_DIR:-/opt/eda-tools}/bitwuzla-0.11.1:$PATH"
fi
if [ -n "${OSS_CAD_BIN:-}" ] && [ -d "$OSS_CAD_BIN" ]; then
  export PATH="$OSS_CAD_BIN:$PATH"
elif [ -d "${CLUSTER_TOOLS_DIR:-/opt/eda-tools}/oss-cad-suite/bin" ]; then
  export PATH="${CLUSTER_TOOLS_DIR:-/opt/eda-tools}/oss-cad-suite/bin:$PATH"
fi
YOSYS_BIN="${YOSYS_BIN:-$(command -v yosys)}"
BITWUZLA_BIN="${BITWUZLA_BIN:-$(command -v bitwuzla)}"
SLANG_SO="${SLANG:-${YOSYS_SLANG_SO:-${CLUSTER_TOOLS_DIR:-/opt/eda-tools}/oss-cad-suite/share/yosys/plugins/slang.so}}"

rm -rf "$OUT_DIR"
mkdir -p "$OUT_DIR/fi_src"
trap 'rm -rf "$OUT_DIR"' EXIT

run_smt_case() {
  local mode="$1" name="$2" top="$3" raw_files="$4"
  local fi_target="${5:-}" fi_find="${6:-}" fi_repl="${7:-}"
  local work="$OUT_DIR/$name"
  mkdir -p "$work"

  local src_list=()
  local f
  for f in $raw_files; do
    if [ "$mode" = "fi" ] && [ "$f" = "$fi_target" ]; then
      local mut="$OUT_DIR/fi_src/${name}_$(basename "$f")"
      python3 - "$RTL_ROOT/$f" "$mut" "$fi_find" "$fi_repl" <<'PY'
import sys
src, dst, needle, repl = sys.argv[1:5]
txt = open(src, encoding="utf-8").read()
if needle not in txt:
    sys.stderr.write(f"FI_ERR: pattern not found in {src}: {needle!r}\n")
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
    [ -n "$pf" ] && pkg_list+=("$RTL_ROOT/$pf")
  done < <(python3 "$RTL_ROOT/scripts/list_sv_files.py" --pkgs "$RTL_ROOT" "${src_list[@]}")

  local all_files=()
  for f in "${pkg_list[@]+"${pkg_list[@]}"}" "${src_list[@]}"; do
    all_files+=("$f")
  done

  local t0 t1
  t0=$(date +%s%3N)
  # EVERT_DFF=1: expose all DFF outputs as unconstrained symbolic wires; remove SRAM memories not in PWC cone
  "$YOSYS_BIN" -m "$SLANG_SO" -q -l "$work/yosys.log" -p "
    read_slang --top $top --std 1800-2017 --unroll-limit=100000 -I $RTL_ROOT/rtl/common ${all_files[*]}
    hierarchy -check -top $top
    proc -norom; flatten; opt_expr; opt_clean
    dffunmap; delete t:\$dff; delete t:\$mem_v2; setundef -undriven -expose; opt_clean
    memory_map; opt -fast; setundef -zero; opt_clean
    write_smt2 -wires $work/miter.smt2
  " > "$work/yosys.err" 2>&1 || { cat "$work/yosys.err"; tail -30 "$work/yosys.log"; exit 1; }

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

  local out r1 r2
  out=$(timeout 300 "$BITWUZLA_BIN" "$work/miter.smt2")
  r1=$(echo "$out" | sed -n '1p' | tr -d '\r ')
  r2=$(echo "$out" | sed -n '2p' | tr -d '\r ')
  t1=$(date +%s%3N)

  if [ "$r1" != "sat" ]; then
    echo "FAIL [$name] VACUOUS assume_ok=$r1" >&2; exit 1
  fi
  if [ "$mode" = "proof" ]; then
    if [ "$r2" != "unsat" ]; then
      echo "FAIL [$name] EXPECTED unsat, GOT $r2 ($((t1-t0))ms)" >&2; exit 1
    fi
    printf "PASS  %-26s proof  assume_ok=sat trigger=unsat (%dms)\n" "$name" "$((t1-t0))"
  else
    if [ "$r2" != "sat" ]; then
      echo "FAIL [$name] FI ESCAPED (got $r2, expected sat CEX)" >&2; exit 1
    fi
    printf "PASS  %-26s fi     assume_ok=sat trigger=sat   (%dms, CEX caught!)\n" "$name" "$((t1-t0))"
  fi
}

F_TAB="rtl/common/ttg_first_set.sv rtl/common/ttg_onehot_to_idx.sv rtl/common/ttg_onehot_mux.sv rtl/common/ttg_pick_k.sv rtl/memsys/dcache/dcache_pf_berti_tab.sv tests/w8a_dcache_ptw_eq/cec_w8a_berti_tab_t2.sv"
F_RT="rtl/memsys/mem_route/mem_route_state.sv rtl/memsys/mem_route/mem_route_req.sv rtl/memsys/mem_route/mem_route_resp.sv rtl/memsys/mem_route/mem_route.sv tests/w8a_dcache_ptw_eq/cec_w8a_mem_route_state.sv"
F_PTW="rtl/common/ttg_first_set.sv rtl/common/ttg_onehot_mux.sv rtl/common/sram/ttg_sram_1rw.sv rtl/memsys/ptw_walk/ptw_walk_pte.sv rtl/memsys/ptw_walk/ptw_walk_l2tlb.sv rtl/memsys/ptw_walk/ptw_walk_engine.sv tests/w8a_dcache_ptw_eq/cec_w8a_ptw_walk.sv"

echo "=== W8-A Formal CEC Proofs (Yosys + slang + Bitwuzla) ==="
run_smt_case proof cec_w8a_berti_tab_t2    cec_w8a_berti_tab_t2    "$F_TAB"
run_smt_case proof cec_w8a_mem_route_state cec_w8a_mem_route_state "$F_RT"
run_smt_case proof cec_w8a_ptw_walk        cec_w8a_ptw_walk        "$F_PTW"

echo "=== W8-A Mandatory 1-bit Production RTL Fault Injections (5/5 SAT CEX) ==="
run_smt_case fi fi_berti_tie cec_w8a_berti_tab_t2 "$F_TAB" \
  "rtl/memsys/dcache/dcache_pf_berti_tab.sv" \
  "i_le_j        = (t1_hit_dl_q[i].cov <= t1_hit_dl_q[j].cov);" \
  "i_le_j        = (t1_hit_dl_q[i].cov < t1_hit_dl_q[j].cov);"

run_smt_case fi fi_berti_cold_cnew cec_w8a_berti_tab_t2 "$F_TAB" \
  "rtl/memsys/dcache/dcache_pf_berti_tab.sv" \
  "c_old_lt_cnew = |(c_old_oh & (cov_eq0 | (cov_eq1 & s0_gt_mask)));" \
  "c_old_lt_cnew = |(c_old_oh & cov_eq0);"

run_smt_case fi fi_route_ic_pend cec_w8a_mem_route_state "$F_RT" \
  "rtl/memsys/mem_route/mem_route_state.sv" \
  "ic_pend_valid_q ? ic_pend_addr_q[PA_BITS-1:6] : icache_req_addr[PA_BITS-1:6];" \
  "icache_req_addr[PA_BITS-1:6];"

run_smt_case fi fi_pwc_l1_l2_prio cec_w8a_ptw_walk "$F_PTW" \
  "rtl/memsys/ptw_walk/ptw_walk_l2tlb.sv" \
  "assign pwc_ppn        = pwc_lk_en ? (pwc_l1_any ? pwc_l1_ppn : pwc_l2_ppn) : '0;" \
  "assign pwc_ppn        = pwc_lk_en ? (pwc_l2_any ? pwc_l2_ppn : pwc_l1_ppn) : '0;"

run_smt_case fi fi_ptw_in_first_wait cec_w8a_ptw_walk "$F_PTW" \
  "rtl/memsys/ptw_walk/ptw_walk_engine.sv" \
  "wire in_first_wait = (state_q == PW_FIRST_WAIT);" \
  "wire in_first_wait = 1'b0;"

echo "ALL W8-A FORMAL CEC PROOFS (3/3 UNSAT) + FAULT INJECTIONS (5/5 SAT CEX) PASSED!"
