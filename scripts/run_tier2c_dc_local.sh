#!/usr/bin/env bash
# Tier 2c: Local Tight-Clock Synopsys DC Synthesis with Top-Down Characterized Constraints
# Uses exact parent-context boundary constraints (from extract_char.tcl) to achieve
# 1-10 min true-DC inner-loop timing evaluation with zero relaxation distortion.
#
# Supports two modes:
#   1) Parent-context mode (recommended, handles parameterized modules & multi-block clusters automatically):
#      run_tier2c_dc_local.sh --parent-top bpu --cells "u_arrays/u_ftb1" \
#        --char-tcl /path/to/u_arrays_u_ftb1_char.tcl --out /path/to/out [options]
#      run_tier2c_dc_local.sh --parent-top bpu --cells "u_brq u_arrays/u_ftb1" --cluster-name brq_ftb1 \
#        --char-tcl /path/to/brq_ftb1_char.tcl --out /path/to/out [options]
#   2) Standalone module mode:
#      run_tier2c_dc_local.sh --design bpu_eval --char-tcl /path/to/u_eval_char.tcl --out /path/to/out [options]
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
for _env in "$SCRIPT_DIR/../local.env" "$SCRIPT_DIR/../../local.env" "${AI_HUMA_LOCAL_ENV:-}"; do
  [ -n "$_env" ] && [ -f "$_env" ] && source "$_env"
done

PARENT_TOP=""
CELLS=""
CLUSTER_NAME=""
DESIGN=""
ELAB_PARAMS=""
CHAR_TCL=""
OUT=""
RTL_ROOT="${EDA_NFS_ROOT:-$SCRIPT_DIR/..}"
SRAM_MODE="real"
CORES="4"
CRIT_RANGE=""
PREFIX=""
SINGLE_LVT="0"
FAST_ULTRA="0"
GATE_CLOCK="${DC_GATE_CLOCK:-0}"
ICG_MIN_WIDTH="${DC_ICG_MIN_WIDTH:-4}"
ICG_MAX_FANOUT="${DC_ICG_MAX_FANOUT:-32}"
ALLOW_CHAR_WARN="0"

usage() {
  cat <<EOF
Usage: $(basename "$0") [options]
  --parent-top <top>      Parent top module to elaborate (auto-resolves parameters & clusters)
  --cells "<c1 [c2..]>"   Target cell instance path(s) inside --parent-top
  --cluster-name <name>   Design name when grouping >=2 cells (or label for single cell)
  --design <mod>          Standalone design name (alternative to --parent-top/--cells)
  --elab-params "<str>"   Optional DC elaborate -parameters string for standalone mode
  --char-tcl <path>       Characterized constraint script from extract_char.tcl (required)
  --out <dir>             Output directory (required)
  --rtl-root <dir>        RTL root containing files.f (default: $RTL_ROOT)
  --mode <real|none>      SRAM mode (default: real)
  --cores <n>             DC max_cores (default: 4; recommended 4-8)
  --crit-range <ns>       Optional set_critical_range (e.g. 0.10 for large clusters)
  --prefix <str>          Optional unique sub-design prefix before writing .ddc (prevents Tier 2b collisions)
  --single-lvt            Use LVT-only target_library for faster critical-path screening
  --fast                  Use compile_ultra -no_boundary_optimization -no_design_rule (3x-5x faster inner loop)
  --gate-clock            Enable Auto-ICG (set_clock_gating_style + compile_ultra -gate_clock; or env DC_GATE_CLOCK=1)
  --allow-char-warn       Do not abort on unmatched ports in char.tcl (NOT recommended)
EOF
}

while [ $# -gt 0 ]; do
  case "$1" in
    --parent-top)      PARENT_TOP="$2"; shift 2 ;;
    --cells)           CELLS="$2"; shift 2 ;;
    --cluster-name)    CLUSTER_NAME="$2"; shift 2 ;;
    --design)          DESIGN="$2"; shift 2 ;;
    --elab-params)     ELAB_PARAMS="$2"; shift 2 ;;
    --char-tcl)        CHAR_TCL="$2"; shift 2 ;;
    --out)             OUT="$2"; shift 2 ;;
    --rtl-root)        RTL_ROOT="$2"; shift 2 ;;
    --mode)            SRAM_MODE="$2"; shift 2 ;;
    --cores)           CORES="$2"; shift 2 ;;
    --crit-range)      CRIT_RANGE="$2"; shift 2 ;;
    --prefix)          PREFIX="$2"; shift 2 ;;
    --single-lvt)      SINGLE_LVT="1"; shift ;;
    --fast)            FAST_ULTRA="1"; shift ;;
    --gate-clock)      GATE_CLOCK="1"; shift ;;
    --allow-char-warn) ALLOW_CHAR_WARN="1"; shift ;;
    -h|--help)         usage; exit 0 ;;
    *) echo "ERROR: Unknown argument: $1" >&2; usage >&2; exit 1 ;;
  esac
done

if [ -z "$CHAR_TCL" ] || [ ! -f "$CHAR_TCL" ]; then
  echo "ERROR: missing or unreadable --char-tcl: $CHAR_TCL" >&2
  exit 1
fi
if [ -z "$OUT" ]; then
  echo "ERROR: --out is required" >&2
  exit 1
fi
if [ -z "$DESIGN" ] && { [ -z "$PARENT_TOP" ] || [ -z "$CELLS" ]; }; then
  echo "ERROR: specify either (--parent-top + --cells) or --design" >&2
  exit 1
fi

CHAR_TCL="$(cd "$(dirname "$CHAR_TCL")" && pwd)/$(basename "$CHAR_TCL")"
OUT="$(mkdir -p "$OUT" && cd "$OUT" && pwd)"

source /eda-tools/modulefiles/init.sh 2>/dev/null || true
[ -d /eda-tools/synopsys/syn/W-2024.09-SP2/bin ] && export PATH="/eda-tools/synopsys/syn/W-2024.09-SP2/bin:$PATH"

SMIC12_DB_DIR="${SMIC12_DB_DIR:-${SMIC12_PDK_DIR:-}}"
if [ -z "$SMIC12_DB_DIR" ] || [ ! -d "$SMIC12_DB_DIR" ]; then
  echo "ERROR: SMIC12_DB_DIR (or SMIC12_PDK_DIR) must be set to a valid directory (e.g. via local.env)" >&2
  exit 1
fi
SMIC12_ULVT="${SMIC12_ULVT:-0}"
LINK_STD_LIBS_TCL="scc12nsfe_90sdb_9tc20_rvt_ssg_v0p72_-40c_ccs.db scc12nsfe_90sdb_9tc20_lvt_ssg_v0p72_-40c_ccs.db"
[ "$SMIC12_ULVT" = "1" ] && LINK_STD_LIBS_TCL+=" scc12nsfe_90sdb_9tc20_ulvt_ssg_v0p72_-40c_ccs.db"
if [ "$SINGLE_LVT" = "1" ]; then
  # Keep RVT in link_library so parent characterized driving_cells (which may be RVT) resolve cleanly,
  # while restricting target_library to LVT-only for faster critical-path mapping.
  TARGET_LIBS_TCL="scc12nsfe_90sdb_9tc20_lvt_ssg_v0p72_-40c_ccs.db"
else
  TARGET_LIBS_TCL="$LINK_STD_LIBS_TCL"
fi

SRAM_DB_DIR="${SMIC12_SRAM_DB_DIR:-${SMIC12_SRAM_DIR:-}}"
SRAM_LIBS_TCL=""
DEFS="{SYNTHESIS}"
if [ "$SRAM_MODE" = "real" ]; then
  DEFS="{SYNTHESIS SYNTH_SMIC12_SRAM}"
  for df in "$SRAM_DB_DIR"/*.db; do
    [ -f "$df" ] || continue
    SRAM_LIBS_TCL+=" $(basename "$df")"
  done
  if [ -z "$SRAM_LIBS_TCL" ]; then
    echo "ERROR: SRAM_MODE=real but no .db found in $SRAM_DB_DIR" >&2
    exit 1
  fi
fi

WORK="/tmp/tier2c_${CLUSTER_NAME:-${DESIGN:-sub}}_$$"
mkdir -p "$WORK"
trap 'rm -rf "$WORK"' EXIT

if [ ! -f "$RTL_ROOT/files.f" ]; then
  echo "ERROR: missing $RTL_ROOT/files.f" >&2
  exit 1
fi
grep -v '/rtl/soc/' "$RTL_ROOT/files.f" > "$WORK/files.f"

EXTRACT_PATHS_TCL="$SCRIPT_DIR/extract_paths.tcl"
[ -f "$EXTRACT_PATHS_TCL" ] || EXTRACT_PATHS_TCL="$RTL_ROOT/scripts/extract_paths.tcl"

COMPILE_LINE="compile_ultra"
if [ "$FAST_ULTRA" = "1" ]; then
  COMPILE_LINE="compile_ultra -no_boundary_optimization -no_design_rule"
fi
ICG_STYLE_TCL=""
ICG_REPORT_TCL=""
if [ "$GATE_CLOCK" = "1" ]; then
  ICG_STYLE_TCL="set_clock_gating_style -sequential_cell latch -positive_edge_logic integrated -control_point before -minimum_bitwidth $ICG_MIN_WIDTH -max_fanout $ICG_MAX_FANOUT"
  COMPILE_LINE="$COMPILE_LINE -gate_clock"
  ICG_REPORT_TCL="report_clock_gating -gating_elements > \"$OUT/clock_gating.rpt\""
fi

cat > "$WORK/run.tcl" <<TCL
set_host_options -max_cores $CORES
define_design_lib WORK -path $WORK/WORK
set search_path [concat \$search_path [list $SMIC12_DB_DIR $SRAM_DB_DIR]]
set target_library [list $TARGET_LIBS_TCL]
set link_std_libs [list $LINK_STD_LIBS_TCL]
set sram_libs [list $SRAM_LIBS_TCL]
set link_library [concat * \$link_std_libs [list dw_foundation.sldb] \$sram_libs]

set fp [open "$WORK/files.f" r]
set flist [split [string trim [read \$fp]] "\n"]
close \$fp

set t_start [clock seconds]
analyze -format sverilog -define $DEFS \$flist

set parent_top "$PARENT_TOP"
set cells_str  "$CELLS"
set cl_name    "$CLUSTER_NAME"
set stand_des  "$DESIGN"
set elab_p     "$ELAB_PARAMS"

if {\$parent_top ne ""} {
  elaborate \$parent_top
  current_design \$parent_top
  set ls_top [link]
  puts "DC_TOP_LINK_STATUS=\$ls_top"
  if {\$ls_top != 1} {
    puts "ERROR: parent top link failed"
    exit 2
  }
  set cell_list [split [string trim \$cells_str]]
  set resolved [get_cells -quiet \$cell_list]
  if {[sizeof_collection \$resolved] != [llength \$cell_list] || [sizeof_collection \$resolved] == 0} {
    puts "ERROR: failed to match cells (\$cells_str) in \$parent_top"
    exit 3
  }
  if {[sizeof_collection \$resolved] == 1} {
    set target_des [get_attribute \$resolved ref_name]
    set out_label [expr {\$cl_name ne "" ? \$cl_name : \$target_des}]
  } else {
    if {\$cl_name eq ""} { set cl_name "cluster_sub" }
    group \$resolved -design_name \$cl_name -cell_name u_\${cl_name}
    set target_des \$cl_name
    set out_label \$cl_name
  }
  current_design \$target_des
  # Remove unused parent shell to keep compile_ultra strictly scoped to target_des
  remove_design -quiet \$parent_top
  current_design \$target_des
} else {
  if {\$elab_p ne ""} {
    elaborate \$stand_des -parameters "\$elab_p"
  } else {
    elaborate \$stand_des
  }
  set target_des \$stand_des
  set out_label [expr {\$cl_name ne "" ? \$cl_name : \$stand_des}]
  current_design \$target_des
}

set ls [link]
puts "DC_LINK_STATUS=\$ls"
puts "TIER2C_TARGET_DESIGN=\$target_des"
puts "TIER2C_OUT_LABEL=\$out_label"
if {\$ls != 1} {
  puts "ERROR: target design link failed"
  exit 4
}
set t_elab [expr {[clock seconds] - \$t_start}]
puts "DC_ELAB_SEC=\$t_elab"

# Source characterized boundary constraints inside sentinel markers for strict 0-miss checking
puts "=== BEGIN_CHAR_TCL ==="
source -echo -verbose "$CHAR_TCL"
puts "=== END_CHAR_TCL ==="

# Mission-mode static case analysis: disable 12nm PDK SRAM TEST1=1 fake half-cycle (+333ps) & RME=1 slow arcs
set _ca0_ports [get_ports -quiet {sram_cfg[test1] sram_cfg[rme] sram_cfg[0] sram_cfg[1] dft_scan_en dft_test_mode}]
if {[sizeof_collection \$_ca0_ports] > 0} {
  set_case_analysis 0 \$_ca0_ports
  puts "TIER2C_CASE_ANALYSIS_0=[sizeof_collection \$_ca0_ports]"
}
set _sram_rm_ports [get_ports -quiet {sram_cfg[rm][*] sram_cfg[5] sram_cfg[4] sram_cfg[3] sram_cfg[2]}]
if {[sizeof_collection \$_sram_rm_ports] > 0} {
  set_false_path -from \$_sram_rm_ports
}

# Delay-first priority; optional critical_range for large clusters
set_cost_priority -delay
set crit_r "$CRIT_RANGE"
if {\$crit_r ne ""} {
  set_critical_range \$crit_r [current_design]
  puts "TIER2C_CRIT_RANGE=\$crit_r"
}

$ICG_STYLE_TCL
set t_c0 [clock seconds]
$COMPILE_LINE
set t_comp [expr {[clock seconds] - \$t_c0}]
puts "DC_COMPILE_SEC=\$t_comp"

# Optional sub-design prefixing to avoid parameterized sub-design name collisions during Tier 2b stitching
set pfx "$PREFIX"
if {\$pfx ne ""} {
  uniquify -force
  foreach_in_collection d [remove_from_collection [get_designs *] [current_design]] {
    set dname [get_object_name \$d]
    if {![string match "\${pfx}_*" \$dname]} {
      catch { rename_design \$d "\${pfx}_\${dname}" }
    }
  }
}

write -format ddc -hierarchy -output "$OUT/\${out_label}.ddc"
write -format verilog -hierarchy -output "$OUT/\${out_label}.v"
report_qor > "$OUT/qor.rpt"
report_area -hierarchy > "$OUT/area.rpt"
$ICG_REPORT_TCL
report_timing -delay_type max -max_paths 30 -input_pins -nets -transition_time -capacitance -nosplit > "$OUT/timing_max.rpt"
report_timing -delay_type max -from [all_registers -clock_pins] -to [all_registers -data_pins] -max_paths 20 -input_pins -nosplit > "$OUT/timing_reg2reg.rpt"

set PATHS_OUT_JSON "$OUT/paths_top.json"
set PATHS_TOP_MOD \$out_label
set PATHS_MAX 100
if {[file exists "$EXTRACT_PATHS_TCL"]} {
  source "$EXTRACT_PATHS_TCL"
}

set t_tot [expr {[clock seconds] - \$t_start}]
puts "DC_TOTAL_SEC=\$t_tot"
quit
TCL

ALIB_SEED="${SMIC12_ALIB_SEED:-}"
[ -n "$ALIB_SEED" ] && [ -d "$ALIB_SEED" ] && cp -r "$ALIB_SEED" "$WORK/alib-52"

echo "[$(date +%T)] $(hostname -s) Tier2c START label=${CLUSTER_NAME:-${DESIGN:-$CELLS}} cores=$CORES lvt_only=$SINGLE_LVT fast=$FAST_ULTRA gate_clock=$GATE_CLOCK crit_range=${CRIT_RANGE:-none}"
t0=$(date +%s)
(cd "$WORK" && dc_shell -f "$WORK/run.tcl") > "$OUT/dc.log" 2>&1
rc=$?
t1=$(date +%s)

# Strict 0-miss constraint check inside CHAR_TCL section
char_misses=$(awk '/=== BEGIN_CHAR_TCL ===/{f=1;next} /=== END_CHAR_TCL ===/{f=0} f' "$OUT/dc.log" \
  | grep -cE "Can't find (port|pin|cell|net|clock|design)|Nothing matched|UID-101|Error:" || true)

dc_link=$(grep -m1 "^DC_LINK_STATUS=" "$OUT/dc.log" | awk -F= '{print $2}' | tr -d ' ')
echo "CHAR_TCL_MISSES=$char_misses" > "$OUT/timing_summary.txt"
if [ "$char_misses" -gt 0 ] && [ "$ALLOW_CHAR_WARN" != "1" ]; then
  echo "ERROR: $char_misses unmatched constraint/port error(s) while sourcing $CHAR_TCL! Refusing silent 0-arrival result." >&2
  awk '/=== BEGIN_CHAR_TCL ===/{f=1;next} /=== END_CHAR_TCL ===/{f=0} f' "$OUT/dc.log" \
    | grep -E "Can't find|Nothing matched|UID-101|Error:" | head -n 20 >&2
  exit 5
fi

if [ $rc -ne 0 ] || [ ! -s "$OUT/qor.rpt" ] || [ "${dc_link:-0}" != "1" ]; then
  echo "ERROR: dc_shell failed (rc=$rc DC_LINK_STATUS=${dc_link:-missing})" >&2
  grep -iE "Error:" "$OUT/dc.log" | head -n 20 >&2
  tail -n 20 "$OUT/dc.log" >&2
  exit 1
fi

{
  echo "TIER2C_DONE wall=$((t1-t0))s cores=$CORES single_lvt=$SINGLE_LVT gate_clock=$GATE_CLOCK crit_range=${CRIT_RANGE:-none} char_misses=$char_misses"
  grep -E "TIER2C_TARGET_DESIGN|TIER2C_OUT_LABEL|DC_LINK_STATUS|DC_ELAB_SEC|DC_COMPILE_SEC|DC_TOTAL_SEC|Elapsed time|Memory usage" "$OUT/dc.log" || true
  grep -E "Critical Path|Total Negative|Leaf Cell|Combinational Area|Noncombinational Area|Macro/Black Box|Cell Area:" "$OUT/qor.rpt" || true
} >> "$OUT/timing_summary.txt"
cat "$OUT/timing_summary.txt"
