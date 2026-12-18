#!/usr/bin/env bash
# Tier 2b: Generic Bottom-Up .ddc Stitch & Global Verification (DC Incremental or PrimeTime CCS STA)
#
# Generic mode (recommended, works for bpu/lsu/front_top/back_top/mem_top/soc_top):
#   run_tier2b_dc_inc.sh --base-ddc <baseline.ddc> --top <top_design> \
#     --replace <design_name>:<new_ddc_or_v> [--replace ...] \
#     --out <out_dir> [--clk 0.667 --unc 0.05 --io 0.12] [--cores 8] [--pt-only]
#
# Legacy positional mode (front_top with bpu.ddc + icache.ddc) is preserved when $1 does not start with "--".
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
for _env in "$SCRIPT_DIR/../local.env" "$SCRIPT_DIR/../../local.env" "${AI_HUMA_LOCAL_ENV:-}"; do
  [ -n "$_env" ] && [ -f "$_env" ] && source "$_env"
done

source /eda-tools/modulefiles/init.sh 2>/dev/null || true
[ -d /eda-tools/synopsys/syn/W-2024.09-SP2/bin ] && export PATH="/eda-tools/synopsys/syn/W-2024.09-SP2/bin:$PATH"
[ -d /eda-tools/synopsys/prime/W-2024.09-SP2/bin ] && export PATH="/eda-tools/synopsys/prime/W-2024.09-SP2/bin:$PATH"

SMIC12_DB_DIR="${SMIC12_DB_DIR:-${SMIC12_PDK_DIR:-}}"
if [ -z "$SMIC12_DB_DIR" ] || [ ! -d "$SMIC12_DB_DIR" ]; then
  echo "ERROR: SMIC12_DB_DIR (or SMIC12_PDK_DIR) must be set to a valid directory (e.g. via local.env)" >&2
  exit 1
fi
SMIC12_ULVT="${SMIC12_ULVT:-0}"
TARGET_LIBS_TCL="scc12nsfe_90sdb_9tc20_rvt_ssg_v0p72_-40c_ccs.db scc12nsfe_90sdb_9tc20_lvt_ssg_v0p72_-40c_ccs.db"
[ "$SMIC12_ULVT" = "1" ] && TARGET_LIBS_TCL+=" scc12nsfe_90sdb_9tc20_ulvt_ssg_v0p72_-40c_ccs.db"

SRAM_DB_DIR="${SMIC12_SRAM_DB_DIR:-${SMIC12_SRAM_DIR:-}}"
SRAM_LIBS_TCL=""
SRAM_DBS_FULL=""
if [ -d "$SRAM_DB_DIR" ]; then
  for df in "$SRAM_DB_DIR"/*.db; do
    [ -f "$df" ] || continue
    SRAM_LIBS_TCL+=" $(basename "$df")"
    SRAM_DBS_FULL+=" $df"
  done
fi

# ---- Generic flag-based mode ----
if [ $# -gt 0 ] && [[ "$1" == --* ]]; then
  BASE_DDC=""
  TOP_DESIGN=""
  OUT=""
  CLK_NS=""
  UNC_NS="0.05"
  IO_NS="0.12"
  CORES="8"
  PT_ONLY="0"
  RTL_ROOT="${EDA_NFS_ROOT:-$SCRIPT_DIR/..}"
  declare -a REPLACES=()
  declare -a UNTOUCHED=()

  while [ $# -gt 0 ]; do
    case "$1" in
      --base-ddc)  BASE_DDC="$2"; shift 2 ;;
      --top)       TOP_DESIGN="$2"; shift 2 ;;
      --replace)   REPLACES+=("$2"); shift 2 ;;
      --untouched) UNTOUCHED+=("$2"); shift 2 ;;
      --out)       OUT="$2"; shift 2 ;;
      --clk)       CLK_NS="$2"; shift 2 ;;
      --unc)       UNC_NS="$2"; shift 2 ;;
      --io)        IO_NS="$2"; shift 2 ;;
      --cores)     CORES="$2"; shift 2 ;;
      --pt-only)   PT_ONLY="1"; shift ;;
      --rtl-root)  RTL_ROOT="$2"; shift 2 ;;
      -h|--help)
        echo "Usage: $(basename "$0") --base-ddc <subsys.ddc> --top <top> --replace <design>:<new.ddc> [--replace ...] --out <dir> [--clk <ns>] [--cores 8] [--pt-only]"
        exit 0 ;;
      *) echo "ERROR: Unknown argument: $1" >&2; exit 1 ;;
    esac
  done

  if [ -z "$BASE_DDC" ] || [ ! -f "$BASE_DDC" ] || [ -z "$TOP_DESIGN" ] || [ -z "$OUT" ] || [ "${#REPLACES[@]}" -eq 0 ]; then
    echo "ERROR: --base-ddc, --top, --out, and at least one --replace <design>:<ddc> are required" >&2
    exit 1
  fi

  BASE_DDC="$(cd "$(dirname "$BASE_DDC")" && pwd)/$(basename "$BASE_DDC")"
  OUT="$(mkdir -p "$OUT" && cd "$OUT" && pwd)"
  WORK="/tmp/tier2b_${TOP_DESIGN}_$$"
  mkdir -p "$WORK"
  trap 'rm -rf "$WORK"' EXIT

  EXTRACT_PATHS_TCL="$SCRIPT_DIR/extract_paths.tcl"
  [ -f "$EXTRACT_PATHS_TCL" ] || EXTRACT_PATHS_TCL="$RTL_ROOT/scripts/extract_paths.tcl"

  REPLACE_TCL=""
  REPLACED_DESIGNS=""
  for item in "${REPLACES[@]}"; do
    des="${item%%:*}"
    pth="${item#*:}"
    if [ ! -f "$pth" ]; then
      echo "ERROR: replacement file not found: $pth" >&2
      exit 1
    fi
    pth="$(cd "$(dirname "$pth")" && pwd)/$(basename "$pth")"
    REPLACED_DESIGNS+=" $des"
    REPLACE_TCL+="puts \"TIER2B_REPLACE design=$des file=$pth\"
remove_design -quiet $des
read_ddc $pth
"
  done

  UNTOUCHED_TCL=""
  if [ "${#UNTOUCHED[@]}" -gt 0 ]; then
    UNTOUCHED_TCL="set_dont_touch [get_cells -quiet {${UNTOUCHED[*]}}]"
  else
    # Automatically protect all top-level hierarchical cells whose ref_name was NOT replaced
    UNTOUCHED_TCL='set rep_list {'"$REPLACED_DESIGNS"'}
foreach_in_collection c [get_cells -quiet -filter "is_hierarchical==true"] {
  set rn [get_attribute -quiet $c ref_name]
  if {[lsearch -exact $rep_list $rn] < 0} {
    set_dont_touch $c
  }
}'
  fi

  SDC_OVERRIDE=""
  if [ -n "$CLK_NS" ]; then
    SDC_OVERRIDE="
if {[sizeof_collection [get_clocks -quiet clk]] > 0} { remove_clock [get_clocks -quiet clk] }
set clk_port [get_ports -quiet clk]
if {[sizeof_collection \$clk_port] > 0} {
  create_clock -name clk -period $CLK_NS \$clk_port
  set_clock_uncertainty $UNC_NS [get_clocks clk]
  set_input_delay $IO_NS -clock clk [remove_from_collection [all_inputs] \$clk_port]
  set_output_delay $IO_NS -clock clk [all_outputs]
}
set rst_port [get_ports -quiet rst_n]
if {[sizeof_collection \$rst_port] > 0} { set_false_path -from \$rst_port }
"
  fi

  COMPILE_STEP="compile_ultra -incremental"
  if [ "$PT_ONLY" = "1" ]; then
    COMPILE_STEP="puts \"TIER2B_PT_ONLY: skipping compile_ultra -incremental; exporting stitched netlist for PrimeTime CCS STA\""
  fi

  cat > "$WORK/stitch.tcl" <<TCL
set_host_options -max_cores $CORES
define_design_lib WORK -path $WORK/WORK
set search_path [concat \$search_path [list $SMIC12_DB_DIR $SRAM_DB_DIR]]
set target_library [list $TARGET_LIBS_TCL]
set sram_libs [list $SRAM_LIBS_TCL]
set link_library [concat * \$target_library [list dw_foundation.sldb] \$sram_libs]

set t_start [clock seconds]
read_ddc "$BASE_DDC"
current_design $TOP_DESIGN

$REPLACE_TCL

current_design $TOP_DESIGN
set ls [link]
puts "DC_LINK_STATUS=\$ls"
if {\$ls != 1} {
  puts "ERROR: stitched link failed for $TOP_DESIGN"
  exit 2
}

$SDC_OVERRIDE
# Mission-mode static case analysis: disable SMIC 12nm SRAM TEST1=1 fake half-cycle (+333ps) & RME=1 slow arcs
set _ca0_ports [get_ports -quiet {sram_cfg[test1] sram_cfg[rme] sram_cfg[0] sram_cfg[1] dft_scan_en dft_test_mode}]
if {[sizeof_collection \$_ca0_ports] > 0} {
  set_case_analysis 0 \$_ca0_ports
}
set _sram_rm_ports [get_ports -quiet {sram_cfg[rm][*] sram_cfg[5] sram_cfg[4] sram_cfg[3] sram_cfg[2]}]
if {[sizeof_collection \$_sram_rm_ports] > 0} {
  set_false_path -from \$_sram_rm_ports
}
$UNTOUCHED_TCL

set t_c0 [clock seconds]
$COMPILE_STEP
set t_comp [expr {[clock seconds] - \$t_c0}]
puts "DC_COMPILE_SEC=\$t_comp"

update_timing
write -format ddc -hierarchy -output "$OUT/${TOP_DESIGN}_stitched.ddc"
write -format verilog -hierarchy -output "$OUT/${TOP_DESIGN}_stitched.v"
write_sdc -nosplit "$OUT/${TOP_DESIGN}_stitched.sdc"
report_qor > "$OUT/qor.rpt"
report_area -hierarchy > "$OUT/area.rpt"
report_timing -delay_type max -max_paths 50 -input_pins -nets -transition_time -capacitance -nosplit > "$OUT/timing_max.rpt"
report_timing -delay_type max -from [all_registers -clock_pins] -to [all_registers -data_pins] -max_paths 30 -input_pins -nosplit > "$OUT/timing_reg2reg.rpt"

set PATHS_OUT_JSON "$OUT/paths_top.json"
set PATHS_TOP_MOD "${TOP_DESIGN}"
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

  echo "[$(date +%T)] $(hostname -s) Tier2b(Generic) START top=$TOP_DESIGN pt_only=$PT_ONLY cores=$CORES"
  t0=$(date +%s)
  (cd "$WORK" && dc_shell -f "$WORK/stitch.tcl") > "$OUT/dc.log" 2>&1
  rc=$?
  t1=$(date +%s)

  dc_link=$(grep -m1 "^DC_LINK_STATUS=" "$OUT/dc.log" | awk -F= '{print $2}' | tr -d ' ')
  if [ $rc -ne 0 ] || [ ! -s "$OUT/qor.rpt" ] || [ "${dc_link:-0}" != "1" ]; then
    echo "ERROR: Tier2b stitch failed (rc=$rc DC_LINK_STATUS=${dc_link:-missing})" >&2
    grep -iE "Error:" "$OUT/dc.log" | head -n 20 >&2
    tail -n 20 "$OUT/dc.log" >&2
    exit 1
  fi

  # Optional PrimeTime CCS STA pass (always run in --pt-only mode)
  if [ "$PT_ONLY" = "1" ]; then
    PT_STD_DBS="$SMIC12_DB_DIR/scc12nsfe_90sdb_9tc20_rvt_ssg_v0p72_-40c_ccs.db $SMIC12_DB_DIR/scc12nsfe_90sdb_9tc20_lvt_ssg_v0p72_-40c_ccs.db"
    [ "$SMIC12_ULVT" = "1" ] && PT_STD_DBS+=" $SMIC12_DB_DIR/scc12nsfe_90sdb_9tc20_ulvt_ssg_v0p72_-40c_ccs.db"
    cat > "$WORK/pt.tcl" <<PTTCL
set search_path [list $SMIC12_DB_DIR $SRAM_DB_DIR]
set link_path [list * $PT_STD_DBS $SRAM_DBS_FULL]
read_verilog "$OUT/${TOP_DESIGN}_stitched.v"
current_design $TOP_DESIGN
set ls [link_design]
puts "PT_LINK_STATUS=\$ls"
if {\$ls != 1} { exit 3 }
read_sdc "$OUT/${TOP_DESIGN}_stitched.sdc"
set _ca0_ports [get_ports -quiet {sram_cfg[test1] sram_cfg[rme] sram_cfg[0] sram_cfg[1] dft_scan_en dft_test_mode}]
if {[sizeof_collection \$_ca0_ports] > 0} {
  set_case_analysis 0 \$_ca0_ports
}
set _sram_rm_ports [get_ports -quiet {sram_cfg[rm][*] sram_cfg[5] sram_cfg[4] sram_cfg[3] sram_cfg[2]}]
if {[sizeof_collection \$_sram_rm_ports] > 0} {
  set_false_path -from \$_sram_rm_ports
}
update_timing
report_qor > "$OUT/pt_qor.rpt"
report_global_timing > "$OUT/pt_global_timing.rpt"
report_timing -delay_type max -max_paths 50 -input_pins -nets -transition_time -capacitance -nosplit > "$OUT/pt_timing_max.rpt"
set PATHS_OUT_JSON "$OUT/pt_paths_top.json"
set PATHS_TOP_MOD "${TOP_DESIGN}"
set PATHS_MAX 100
if {[file exists "$EXTRACT_PATHS_TCL"]} {
  source "$EXTRACT_PATHS_TCL"
}
quit
PTTCL
    t2=$(date +%s)
    pt_shell -f "$WORK/pt.tcl" > "$OUT/pt.log" 2>&1
    rc_pt=$?
    t3=$(date +%s)
    pt_link=$(grep -m1 "^PT_LINK_STATUS=" "$OUT/pt.log" | awk -F= '{print $2}' | tr -d ' ')
    if [ $rc_pt -ne 0 ] || [ "${pt_link:-0}" != "1" ]; then
      echo "ERROR: Tier2b PrimeTime STA failed (rc=$rc_pt PT_LINK_STATUS=${pt_link:-missing})" >&2
      grep -iE "Error:|unresolved" "$OUT/pt.log" | head -n 20 >&2
      exit 3
    fi
    echo "TIER2B_PT_DONE pt_wall=$((t3-t2))s PT_LINK_STATUS=$pt_link" > "$OUT/pt_summary.txt"
    grep -E "Critical Path|Total Negative|Leaf Cell" "$OUT/pt_qor.rpt" >> "$OUT/pt_summary.txt" || true
  fi

  {
    echo "TIER2B_DONE top=$TOP_DESIGN pt_only=$PT_ONLY dc_wall=$((t1-t0))s"
    grep -E "DC_LINK_STATUS|DC_COMPILE_SEC|DC_TOTAL_SEC|Elapsed time|Memory usage" "$OUT/dc.log" || true
    grep -E "Critical Path|Total Negative|Leaf Cell|Combinational Area|Noncombinational Area|Macro/Black Box|Cell Area:" "$OUT/qor.rpt" || true
    [ -f "$OUT/pt_summary.txt" ] && cat "$OUT/pt_summary.txt"
  } > "$OUT/timing_summary.txt"
  cat "$OUT/timing_summary.txt"
  exit 0
fi

# ---- Legacy positional mode (front_top with bpu.ddc + icache.ddc, tight DRC enabled) ----
BPU_DDC=$1
ICACHE_DDC=$2
CLK_NS=${3:-0.667}
UNC_NS=${4:-0.05}
IO_NS=${5:-0.12}
OUT=$6
CORES=${7:-8}
RTL_ROOT=${8:-${EDA_NFS_ROOT:-$SCRIPT_DIR/..}}

DEFS_TCL="{SYNTHESIS SYNTH_SMIC12_SRAM}"

if [ ! -f "$BPU_DDC" ] || [ ! -f "$ICACHE_DDC" ]; then
  echo "ERROR: missing input ddc: $BPU_DDC or $ICACHE_DDC" >&2
  exit 1
fi

BPU_DDC="$(cd "$(dirname "$BPU_DDC")" && pwd)/$(basename "$BPU_DDC")"
ICACHE_DDC="$(cd "$(dirname "$ICACHE_DDC")" && pwd)/$(basename "$ICACHE_DDC")"
OUT="$(mkdir -p "$OUT" && cd "$OUT" && pwd)"
WORK="/tmp/tier2b_front_top_$$"
mkdir -p "$WORK"
trap 'rm -rf "$WORK"' EXIT

python3 -c "
for line in open('$RTL_ROOT/files.f'):
    s = line.strip()
    if not s or '/rtl/soc/' in s:
        continue
    if ('/frontend/bpu/' in s or '/frontend/icache/' in s) and not s.endswith('_pkg.sv'):
        continue
    print(s)
" > "$WORK/glue_files.f"

cat > "$WORK/run.tcl" <<TCL
set_host_options -max_cores $CORES
define_design_lib WORK -path $WORK/WORK
set search_path [concat \$search_path [list $SMIC12_DB_DIR $SRAM_DB_DIR]]
set target_library [list $TARGET_LIBS_TCL]
set sram_libs [list $SRAM_LIBS_TCL]
set link_library [concat * \$target_library [list dw_foundation.sldb] \$sram_libs]

set t_start [clock seconds]
read_ddc $BPU_DDC
read_ddc $ICACHE_DDC
set preloaded_designs [get_designs *]
set_dont_touch \$preloaded_designs

set fp [open "$WORK/glue_files.f" r]
set flist [split [string trim [read \$fp]] "\n"]
close \$fp

analyze -format sverilog -define $DEFS_TCL \$flist
elaborate front_top
current_design front_top
set ls [link]
puts "DC_LINK_STATUS=\$ls"

set_dont_touch [get_designs {bpu icache}]
set_dont_touch [get_cells -quiet {u_icache u_pred_path/u_bpu}]
set t_elab [expr {[clock seconds] - \$t_start}]
puts "DC_ELAB_SEC=\$t_elab"

set clk_port [get_ports -quiet clk]
create_clock -name clk -period $CLK_NS \$clk_port
set_clock_uncertainty $UNC_NS [get_clocks clk]
set_input_delay $IO_NS -clock clk [remove_from_collection [all_inputs] \$clk_port]
set_output_delay $IO_NS -clock clk [all_outputs]
set_false_path -from [get_ports -quiet rst_n]
set _ca0_ports [get_ports -quiet {sram_cfg[test1] sram_cfg[rme] sram_cfg[0] sram_cfg[1] dft_scan_en dft_test_mode}]
if {[sizeof_collection \$_ca0_ports] > 0} {
  set_case_analysis 0 \$_ca0_ports
}
set _sram_rm_ports [get_ports -quiet {sram_cfg[rm][*] sram_cfg[5] sram_cfg[4] sram_cfg[3] sram_cfg[2]}]
if {[sizeof_collection \$_sram_rm_ports] > 0} {
  set_false_path -from \$_sram_rm_ports
}

set t_c0 [clock seconds]
compile_ultra -no_autoungroup -no_boundary_optimization
set t_comp [expr {[clock seconds] - \$t_c0}]
puts "DC_COMPILE_SEC=\$t_comp"

report_qor > $OUT/qor.rpt
report_area -hierarchy > $OUT/area.rpt
report_timing -delay_type max -max_paths 20 -input_pins -nets -nosplit > $OUT/timing_max.rpt
report_timing -delay_type max -from [all_registers -clock_pins] -to [all_registers -data_pins] -max_paths 20 -input_pins -nosplit > $OUT/timing_reg2reg.rpt

set t_tot [expr {[clock seconds] - \$t_start}]
puts "DC_TOTAL_SEC=\$t_tot"
quit
TCL

ALIB_SEED="${SMIC12_ALIB_SEED:-}"
[ -n "$ALIB_SEED" ] && [ -d "$ALIB_SEED" ] && cp -r "$ALIB_SEED" "$WORK/alib-52"

echo "[$(date +%T)] $(hostname -s) Tier2b START front_top incremental (clk=${CLK_NS}ns cores=$CORES)"
t0=$(date +%s)
(cd "$WORK" && dc_shell -f "$WORK/run.tcl") > "$OUT/dc.log" 2>&1
rc=$?
t1=$(date +%s)

dc_link=$(grep -m1 "^DC_LINK_STATUS=" "$OUT/dc.log" | awk -F= '{print $2}' | tr -d ' ')
if [ $rc -ne 0 ] || [ ! -s "$OUT/qor.rpt" ] || [ "${dc_link:-0}" != "1" ]; then
  echo "ERROR: Tier2b failed (rc=$rc DC_LINK_STATUS=${dc_link:-missing})" >&2
  grep -iE "Error:" "$OUT/dc.log" | head -n 20 >&2
  exit 1
fi

echo "TIER2B_DONE mod=front_top wall=$((t1-t0))s" > "$OUT/timing_summary.txt"
grep -E "DC_LINK_STATUS|DC_ELAB_SEC|DC_COMPILE_SEC|DC_TOTAL_SEC|Elapsed time|Memory usage" "$OUT/dc.log" >> "$OUT/timing_summary.txt" || true
grep -E "Critical Path|Total Negative|Leaf Cell|Combinational Area|Noncombinational Area|Macro/Black Box|Cell Area:" "$OUT/qor.rpt" >> "$OUT/timing_summary.txt" || true
cat "$OUT/timing_summary.txt"
