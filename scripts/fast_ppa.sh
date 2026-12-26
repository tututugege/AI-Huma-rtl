#!/usr/bin/env bash
# Unified AI-Huma Fast PPA Wrapper across Tier 0 / 0-elab / 1 / 2a / 2b / 2c
# Refuses running heavy synthesis (Tier 1/2a/2b/2c) on login/jump hosts or hosts without PDK.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
for _env in "$SCRIPT_DIR/../local.env" "$REPO_ROOT/local.env" "${AI_HUMA_LOCAL_ENV:-}"; do
  [ -n "$_env" ] && [ -f "$_env" ] && source "$_env"
done
NFS_EVAL_ROOT="${EDA_NFS_ROOT:-}"

TIER="1"
MOD="front_top"
SRAM_MODE=""
EFFORT="dc-ultra-relax"
CLK_NS=""
UNC_NS=""
IO_NS=""
OUT_DIR=""
CORES="8"
BPU_DDC=""
ICACHE_DDC=""
BASE_DDC=""
CHAR_TCL=""
CELLS=""
CLUSTER_NAME=""
CRIT_RANGE=""
PREFIX=""
SINGLE_LVT="0"
GATE_CLOCK="${DC_GATE_CLOCK:-0}"
PT_ONLY="0"
declare -a REPLACES=()
RTL_ROOT=""
HOST=""

usage() {
  cat <<EOF
Usage: $(basename "$0") [options]
  --tier <0|0-elab|1|2a|2b|2c> Estimation tier (default: 1)
  --mod <module|all>          Target module (default: front_top; 'all' supported in tier 0/0-elab)
  --mode <real|bb|none>       SRAM handling mode (default: auto per module)
  --effort <mode>             Tier 2a effort: dc-ultra-relax|dc-ultra-fast|dc-ultra|dc-low|dc-med|dc-low-relax
  --clk <ns>                  Clock period in ns (default: 0.65 frontend / 0.50 backend+mmu)
  --unc <ns>                  Clock uncertainty in ns (default: 0.05 frontend / 0.03 others)
  --io <ns>                   Input/output delay in ns (default: 0.12 frontend / 0.05 others)
  --out <dir>                 Output directory (default: <eval_root>/ad_hoc/<tier>_<mod>)
  --cores <n>                 DC max_cores for Tier 2a/2b/2c (default: 8)
  --bpu-ddc <path>            Legacy Tier 2b: precompiled bpu.ddc
  --icache-ddc <path>         Legacy Tier 2b: precompiled icache.ddc
  --base-ddc <path>           Generic Tier 2b: baseline subsystem .ddc
  --replace <des:ddc>         Generic Tier 2b: replace design with new .ddc (repeatable)
  --pt-only                   Generic Tier 2b: run stitched PrimeTime CCS STA only (skip DC inc)
  --char-tcl <path>           Tier 2c: characterized boundary constraint tcl (from extract_char.tcl)
  --cells "<c1 [c2..]>"       Tier 2c: target cell instance(s) inside --mod
  --cluster-name <name>       Tier 2c: cluster design/output label
  --crit-range <ns>           Tier 2c: optional set_critical_range for large clusters
  --prefix <str>              Tier 2c: unique sub-design prefix before writing .ddc
  --single-lvt                Tier 2c: LVT-only screening for critical path
  --gate-clock                Tier 2a/2c: enable Auto-ICG (compile_ultra -gate_clock; or env DC_GATE_CLOCK=1)
  --rtl-root <path>           RTL root containing rtl/ and optional files.f
  --host <compute-node>       Dispatch command to remote compute node via ssh
  -h, --help                  Show this help message
EOF
}

while [ $# -gt 0 ]; do
  case "$1" in
    --tier)       TIER="$2"; shift 2 ;;
    --mod)        MOD="$2"; shift 2 ;;
    --mode)       SRAM_MODE="$2"; shift 2 ;;
    --effort)     EFFORT="$2"; shift 2 ;;
    --clk)        CLK_NS="$2"; shift 2 ;;
    --unc)        UNC_NS="$2"; shift 2 ;;
    --io)         IO_NS="$2"; shift 2 ;;
    --out)        OUT_DIR="$2"; shift 2 ;;
    --cores)      CORES="$2"; shift 2 ;;
    --bpu-ddc)    BPU_DDC="$2"; shift 2 ;;
    --icache-ddc) ICACHE_DDC="$2"; shift 2 ;;
    --base-ddc)   BASE_DDC="$2"; shift 2 ;;
    --replace)    REPLACES+=("$2"); shift 2 ;;
    --pt-only)    PT_ONLY="1"; shift ;;
    --char-tcl)   CHAR_TCL="$2"; shift 2 ;;
    --cells)      CELLS="$2"; shift 2 ;;
    --cluster-name) CLUSTER_NAME="$2"; shift 2 ;;
    --crit-range) CRIT_RANGE="$2"; shift 2 ;;
    --prefix)     PREFIX="$2"; shift 2 ;;
    --single-lvt) SINGLE_LVT="1"; shift ;;
    --gate-clock) GATE_CLOCK="1"; shift ;;
    --rtl-root)   RTL_ROOT="$2"; shift 2 ;;
    --host)       HOST="$2"; shift 2 ;;
    -h|--help)    usage; exit 0 ;;
    *) echo "ERROR: Unknown argument: $1" >&2; usage >&2; exit 1 ;;
  esac
done

# Auto-defaults per module (12nm PDK default PDK; SRAM_BLACKBOX was removed in EXP-073)
if [ -z "$SRAM_MODE" ]; then
  case "$MOD" in
    isu|lsu|dispatch|ren|rob|idu|ftq|ibuf|alu|bru|fpu|exu|lp_*) SRAM_MODE="none" ;;
    *)       SRAM_MODE="real" ;;
  esac
fi

if [ -z "$CLK_NS" ]; then
  case "$MOD" in
    bpu|icache|front_top) CLK_NS="0.65"; UNC_NS="${UNC_NS:-0.05}"; IO_NS="${IO_NS:-0.12}" ;;
    *)                    CLK_NS="0.50"; UNC_NS="${UNC_NS:-0.03}"; IO_NS="${IO_NS:-0.05}" ;;
  esac
else
  UNC_NS="${UNC_NS:-0.05}"
  IO_NS="${IO_NS:-0.12}"
fi

# If --host is specified and we are not already on that host, forward via SSH
CUR_HOST="$(hostname -s)"
if [ -n "$HOST" ] && [ "$CUR_HOST" != "$HOST" ]; then
  for _fh in ${PPA_FORBIDDEN_HOSTS:-}; do
    if [ "$HOST" = "$_fh" ]; then
      echo "ERROR: Refusing to dispatch heavy/PDK jobs onto forbidden host $HOST; specify a compute node." >&2
      exit 1
    fi
  done
  if [ -z "$NFS_EVAL_ROOT" ]; then
    echo "ERROR: EDA_NFS_ROOT must be set (e.g. in local.env) when using --host remote dispatch." >&2
    exit 1
  fi
  REMOTE_OUT="${OUT_DIR:-$NFS_EVAL_ROOT/ad_hoc/${TIER}_${MOD}}"
  REMOTE_RTL="${RTL_ROOT:-$NFS_EVAL_ROOT}"
  CMD_ARGS=(--tier "$TIER" --mod "$MOD" --mode "$SRAM_MODE" --effort "$EFFORT" --clk "$CLK_NS" --unc "$UNC_NS" --io "$IO_NS" --out "$REMOTE_OUT" --cores "$CORES" --rtl-root "$REMOTE_RTL")
  [ -n "$BPU_DDC" ] && CMD_ARGS+=(--bpu-ddc "$BPU_DDC")
  [ -n "$ICACHE_DDC" ] && CMD_ARGS+=(--icache-ddc "$ICACHE_DDC")
  [ -n "$BASE_DDC" ] && CMD_ARGS+=(--base-ddc "$BASE_DDC")
  for r in "${REPLACES[@]}"; do CMD_ARGS+=(--replace "$r"); done
  [ "$PT_ONLY" = "1" ] && CMD_ARGS+=(--pt-only)
  [ -n "$CHAR_TCL" ] && CMD_ARGS+=(--char-tcl "$CHAR_TCL")
  [ -n "$CELLS" ] && CMD_ARGS+=(--cells "$CELLS")
  [ -n "$CLUSTER_NAME" ] && CMD_ARGS+=(--cluster-name "$CLUSTER_NAME")
  [ -n "$CRIT_RANGE" ] && CMD_ARGS+=(--crit-range "$CRIT_RANGE")
  [ -n "$PREFIX" ] && CMD_ARGS+=(--prefix "$PREFIX")
  [ "$SINGLE_LVT" = "1" ] && CMD_ARGS+=(--single-lvt)
  [ "$GATE_CLOCK" = "1" ] && CMD_ARGS+=(--gate-clock)
  QARGS=$(printf '%q ' "${CMD_ARGS[@]}")
  exec ssh -o ConnectTimeout=5 -o BatchMode=yes "$HOST" "bash $NFS_EVAL_ROOT/scripts/fast_ppa.sh $QARGS"
fi

# Local execution guardrails (refuse forbidden login/dev hosts or hosts without 12nm-PDK PDK)
SMIC12_PDK_DIR="${SMIC12_DB_DIR:-${SMIC12_PDK_DIR:-}}"
_is_forbidden=0
for _fh in ${PPA_FORBIDDEN_HOSTS:-}; do
  [[ "$CUR_HOST" == "$_fh"* ]] && _is_forbidden=1
done
if [ "$_is_forbidden" -eq 1 ] || [ -z "$SMIC12_PDK_DIR" ] || [ ! -d "$SMIC12_PDK_DIR" ]; then
  echo "ERROR: Cannot run Tier $TIER directly on $CUR_HOST (missing SMIC12_PDK_DIR/SMIC12_DB_DIR or host forbidden). Set local.env or pass --host <compute-node>." >&2
  exit 1
fi

# Resolve RTL_ROOT & ensure files.f exists when running Tier 0-elab / 1 / 2a / 2b
if [ -z "$RTL_ROOT" ]; then
  if [ -f "$REPO_ROOT/rtl/rtl/common/ttg_cfg_pkg.sv" ]; then
    RTL_ROOT="$REPO_ROOT/rtl"
  else
    RTL_ROOT="$NFS_EVAL_ROOT"
  fi
fi

ensure_files_f() {
  if [ ! -f "$RTL_ROOT/files.f" ]; then
    local gen_dir="${OUT_DIR:-/tmp/fast_ppa_files_$$}"
    mkdir -p "$gen_dir"
    local list_py="$SCRIPT_DIR/list_sv_files.py"
    [ -f "$list_py" ] || list_py="$NFS_EVAL_ROOT/scripts/list_sv_files.py"
    python3 "$list_py" "$RTL_ROOT" > "$gen_dir/files.f"
    # Stage lightweight symlink wrapper dir if files.f is outside RTL_ROOT
    ln -sfn "$RTL_ROOT/rtl" "$gen_dir/rtl"
    RTL_ROOT="$gen_dir"
  fi
}

find_script() {
  local name="$1"
  if [ -f "$SCRIPT_DIR/$name" ]; then
    echo "$SCRIPT_DIR/$name"
  elif [ -f "$REPO_ROOT/scripts/$name" ]; then
    echo "$REPO_ROOT/scripts/$name"
  else
    echo "$NFS_EVAL_ROOT/scripts/$name"
  fi
}

OUT_DIR="${OUT_DIR:-${NFS_EVAL_ROOT:-/tmp/fast_ppa_eval}/ad_hoc/${TIER}_${MOD}}"

case "$TIER" in
  0)
    PPA_PY="$(find_script ppa_est.py)"
    exec python3 "$PPA_PY" --module "$MOD" --mode analytical --sram-mode "$SRAM_MODE" --rtl-root "$RTL_ROOT"
    ;;
  0-elab)
    ensure_files_f
    PPA_PY="$(find_script ppa_est.py)"
    exec python3 "$PPA_PY" --module "$MOD" --mode elab --sram-mode "$SRAM_MODE" --rtl-root "$RTL_ROOT" --files-f "$RTL_ROOT/files.f"
    ;;
  1)
    ensure_files_f
    T1_SH="$(find_script run_tier1_yosys_pt.sh)"
    exec bash "$T1_SH" "$MOD" "$SRAM_MODE" "$CLK_NS" "$UNC_NS" "$IO_NS" "$OUT_DIR" "$RTL_ROOT"
    ;;
  2a)
    ensure_files_f
    T2A_SH="$(find_script run_tier2_dc_fast.sh)"
    export DC_GATE_CLOCK="$GATE_CLOCK"
    exec bash "$T2A_SH" "$MOD" "$SRAM_MODE" "$EFFORT" "$CLK_NS" "$UNC_NS" "$IO_NS" "$OUT_DIR" "$CORES" "$RTL_ROOT"
    ;;
  2b)
    T2B_SH="$(find_script run_tier2b_dc_inc.sh)"
    if [ -n "$BASE_DDC" ]; then
      T2B_ARGS=(--base-ddc "$BASE_DDC" --top "$MOD" --out "$OUT_DIR" --cores "$CORES" --rtl-root "$RTL_ROOT")
      for r in "${REPLACES[@]}"; do T2B_ARGS+=(--replace "$r"); done
      [ "$PT_ONLY" = "1" ] && T2B_ARGS+=(--pt-only)
      exec bash "$T2B_SH" "${T2B_ARGS[@]}"
    fi
    if [ "$MOD" != "front_top" ]; then
      echo "ERROR: Legacy Tier 2b supports --mod front_top only; pass --base-ddc + --replace for generic Tier 2b." >&2
      exit 1
    fi
    if [ -z "$BPU_DDC" ] || [ -z "$ICACHE_DDC" ]; then
      echo "ERROR: Legacy Tier 2b requires --bpu-ddc and --icache-ddc." >&2
      exit 1
    fi
    ensure_files_f
    exec bash "$T2B_SH" "$BPU_DDC" "$ICACHE_DDC" "$CLK_NS" "$UNC_NS" "$IO_NS" "$OUT_DIR" "$CORES" "$RTL_ROOT"
    ;;
  2c)
    ensure_files_f
    T2C_SH="$(find_script run_tier2c_dc_local.sh)"
    T2C_ARGS=(--char-tcl "$CHAR_TCL" --out "$OUT_DIR" --rtl-root "$RTL_ROOT" --mode "$SRAM_MODE" --cores "$CORES")
    if [ -n "$CELLS" ]; then
      T2C_ARGS+=(--parent-top "$MOD" --cells "$CELLS")
    else
      T2C_ARGS+=(--design "$MOD")
    fi
    [ -n "$CLUSTER_NAME" ] && T2C_ARGS+=(--cluster-name "$CLUSTER_NAME")
    [ -n "$CRIT_RANGE" ] && T2C_ARGS+=(--crit-range "$CRIT_RANGE")
    [ -n "$PREFIX" ] && T2C_ARGS+=(--prefix "$PREFIX")
    [ "$SINGLE_LVT" = "1" ] && T2C_ARGS+=(--single-lvt)
    [ "$GATE_CLOCK" = "1" ] && T2C_ARGS+=(--gate-clock)
    exec bash "$T2C_SH" "${T2C_ARGS[@]}"
    ;;
  *)
    echo "ERROR: Unknown --tier $TIER (expected 0|0-elab|1|2a|2b|2c)" >&2
    exit 1
    ;;
esac
