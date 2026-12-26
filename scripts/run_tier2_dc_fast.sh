#!/usr/bin/env bash
# Tier 2a: Synopsys DC Fast Mode on 12nm PDK 9T (SSG 0.72V -40C CCS, RVT+LVT; optional SMIC12_ULVT=1)
# Modes: dc-ultra | dc-ultra-relax | dc-ultra-fast | dc-low | dc-med | dc-low-relax
# Usage: run_tier2_dc_fast.sh <module> <sram_mode: real|bb|none> <effort_mode> <clk_ns> <unc_ns> <io_ns> <out_dir> [cores] [rtl_root]
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
for _env in "$SCRIPT_DIR/../local.env" "$SCRIPT_DIR/../../local.env" "${AI_HUMA_LOCAL_ENV:-}"; do
  [ -n "$_env" ] && [ -f "$_env" ] && source "$_env"
done

M=$1
SRAM_MODE=${2:-none}
EFFORT=${3:-dc-ultra-relax}
CLK_NS=${4:-0.50}
UNC_NS=${5:-0.03}
IO_NS=${6:-0.05}
OUT=$7
CORES=${8:-16}
RTL_ROOT=${9:-${EDA_NFS_ROOT:-$SCRIPT_DIR/..}}

source /eda-tools/modulefiles/init.sh 2>/dev/null || true
[ -d /eda-tools/synopsys/syn/W-2024.09-SP2/bin ] && export PATH="/eda-tools/synopsys/syn/W-2024.09-SP2/bin:$PATH"

# 12nm PDK 9T standard cell library (2026 Q2 PDK, SSG 0.72V -40C CCS)
SMIC12_DB_DIR="${SMIC12_DB_DIR:-${SMIC12_PDK_DIR:-}}"
if [ -z "$SMIC12_DB_DIR" ] || [ ! -d "$SMIC12_DB_DIR" ]; then
  echo "ERROR: SMIC12_DB_DIR (or SMIC12_PDK_DIR) must be set to a valid directory (e.g. via local.env)" >&2
  exit 1
fi
SMIC12_ULVT="${SMIC12_ULVT:-0}"
TARGET_LIBS_TCL="scc12nsfe_90sdb_9tc20_rvt_ssg_v0p72_-40c_ccs.db scc12nsfe_90sdb_9tc20_lvt_ssg_v0p72_-40c_ccs.db"
if [ "$SMIC12_ULVT" = "1" ]; then
  TARGET_LIBS_TCL+=" scc12nsfe_90sdb_9tc20_ulvt_ssg_v0p72_-40c_ccs.db"
fi
SRAM_DB_DIR="${SMIC12_SRAM_DB_DIR:-${SMIC12_SRAM_DIR:-}}"

SRAM_LIBS_TCL=""
if [ "$SRAM_MODE" = "real" ]; then
  if [ -d "$SRAM_DB_DIR" ]; then
    for df in "$SRAM_DB_DIR"/*.db; do
      [ -f "$df" ] || continue
      SRAM_LIBS_TCL+=" $(basename "$df")"
    done
  fi
  if [ -z "$SRAM_LIBS_TCL" ]; then
    echo "ERROR: SRAM_MODE=real requested for 12nm-PDK, but no 12nm-PDK SRAM .db found in $SRAM_DB_DIR (generate via VMC or set SMIC12_SRAM_DB_DIR)" >&2
    exit 1
  fi
fi

DEFS="{SYNTHESIS}"
if [ "$SRAM_MODE" = "real" ]; then
  DEFS="{SYNTHESIS SYNTH_SMIC12_SRAM}"
elif [ "$SRAM_MODE" = "bb" ]; then
  echo "ERROR: SRAM_MODE=bb (SRAM_BLACKBOX) was removed in EXP-073; use --mode real or --mode none." >&2
  exit 1
fi

OUT="$(mkdir -p "$OUT" && cd "$OUT" && pwd)"
WORK="/tmp/tier2a_${M}_${EFFORT}_$$"
mkdir -p "$WORK"
trap 'rm -rf "$WORK"' EXIT

if [[ "$M" != soc_* && "$M" != "chip_top" ]]; then
  grep -v '/rtl/soc/' "$RTL_ROOT/files.f" > "$WORK/files.f"
else
  cp "$RTL_ROOT/files.f" "$WORK/files.f"
fi

PRE_COMPILE_TCL="${PRE_COMPILE_TCL:-}"
GATE_CLOCK="${DC_GATE_CLOCK:-0}"
ICG_MIN_WIDTH="${DC_ICG_MIN_WIDTH:-4}"
ICG_MAX_FANOUT="${DC_ICG_MAX_FANOUT:-32}"
RETIME_AFTER=0
if [ "$EFFORT" = "dc-ultra" ]; then
  COMPILE_CLK="$CLK_NS"
  COMPILE_CMD="compile_ultra"
elif [ "$EFFORT" = "dc-ultra-relax" ]; then
  COMPILE_CLK="5.00"
  COMPILE_CMD="compile_ultra -no_autoungroup -no_boundary_optimization -no_design_rule"
  RETIME_AFTER=1
elif [ "$EFFORT" = "dc-ultra-fast" ]; then
  COMPILE_CLK="$CLK_NS"
  COMPILE_CMD="compile_ultra -no_autoungroup -no_boundary_optimization -no_design_rule"
elif [ "$EFFORT" = "dc-low" ]; then
  COMPILE_CLK="$CLK_NS"
  COMPILE_CMD="compile -map_effort low -area_effort none"
elif [ "$EFFORT" = "dc-med" ]; then
  COMPILE_CLK="$CLK_NS"
  COMPILE_CMD="compile -map_effort medium -area_effort none"
elif [ "$EFFORT" = "dc-low-relax" ]; then
  COMPILE_CLK="2.00"
  COMPILE_CMD="compile -map_effort low -area_effort none"
  RETIME_AFTER=1
else
  echo "ERROR: unknown effort_mode $EFFORT" >&2
  exit 1
fi

ICG_STYLE_TCL=""
ICG_REPORT_TCL=""
if [ "$GATE_CLOCK" = "1" ] && [[ "$COMPILE_CMD" == compile_ultra* ]]; then
  ICG_STYLE_TCL="set_clock_gating_style -sequential_cell latch -positive_edge_logic integrated -control_point before -minimum_bitwidth $ICG_MIN_WIDTH -max_fanout $ICG_MAX_FANOUT"
  COMPILE_CMD="$COMPILE_CMD -gate_clock"
  ICG_REPORT_TCL="report_clock_gating -gating_elements > $OUT/clock_gating.rpt"
fi

RETIME_CMD=""
if [ "$RETIME_AFTER" -eq 1 ]; then
  RETIME_CMD="apply_sdc $CLK_NS $UNC_NS $IO_NS
update_timing"
fi

cat > "$WORK/run.tcl" <<TCL
set_host_options -max_cores $CORES
define_design_lib WORK -path $WORK/WORK
set search_path [concat \$search_path [list \
  $SMIC12_DB_DIR \
  $SRAM_DB_DIR]]
set target_library [list $TARGET_LIBS_TCL]
set sram_libs [list $SRAM_LIBS_TCL]
set link_library [concat * \$target_library [list dw_foundation.sldb] \$sram_libs]

set fp [open "$WORK/files.f" r]
set flist [split [string trim [read \$fp]] "\n"]
close \$fp

set t_start [clock seconds]
analyze -format sverilog -define $DEFS \$flist
elaborate $M
current_design $M
set ls [link]
puts "DC_LINK_STATUS=\$ls"
set t_elab [expr {[clock seconds] - \$t_start}]
puts "DC_ELAB_SEC=\$t_elab"

proc apply_sdc {per unc io} {
  if {[sizeof_collection [get_clocks -quiet clk]] > 0} {
    remove_clock [get_clocks -quiet clk]
  }
  set clk_port [get_ports -quiet clk]
  if {[sizeof_collection \$clk_port] > 0} {
    create_clock -name clk -period \$per \$clk_port
    set_clock_uncertainty \$unc [get_clocks clk]
    set_input_delay \$io -clock clk [remove_from_collection [all_inputs] \$clk_port]
    set_output_delay \$io -clock clk [all_outputs]
  }
  set rst_port [get_ports -quiet rst_n]
  if {[sizeof_collection \$rst_port] > 0} {
    set_false_path -from \$rst_port
  }
  # Mission-mode static case analysis: disable 12nm PDK SRAM TEST1=1 fake half-cycle (+333ps) & RME=1 slow arcs
  set _ca0_ports [get_ports -quiet {sram_cfg[test1] sram_cfg[rme] sram_cfg[0] sram_cfg[1] dft_scan_en dft_test_mode}]
  if {[sizeof_collection \$_ca0_ports] > 0} {
    set_case_analysis 0 \$_ca0_ports
  }
  set _sram_rm_ports [get_ports -quiet {sram_cfg[rm][*] sram_cfg[5] sram_cfg[4] sram_cfg[3] sram_cfg[2]}]
  if {[sizeof_collection \$_sram_rm_ports] > 0} {
    set_false_path -from \$_sram_rm_ports
  }
}

apply_sdc $COMPILE_CLK $UNC_NS $IO_NS
$ICG_STYLE_TCL
$PRE_COMPILE_TCL

set t_c0 [clock seconds]
$COMPILE_CMD
set t_comp [expr {[clock seconds] - \$t_c0}]
puts "DC_COMPILE_SEC=\$t_comp"

$RETIME_CMD

write -format ddc -hierarchy -output $OUT/$M.ddc
report_qor > $OUT/qor.rpt
report_area -hierarchy > $OUT/area.rpt
$ICG_REPORT_TCL
report_timing -delay_type max -max_paths 10 -input_pins -nets -nosplit > $OUT/timing_max.rpt
report_timing -delay_type max -from [all_registers -clock_pins] -to [all_registers -data_pins] -max_paths 10 -input_pins -nosplit > $OUT/timing_reg2reg.rpt

set t_tot [expr {[clock seconds] - \$t_start}]
puts "DC_TOTAL_SEC=\$t_tot"
quit
TCL

ALIB_SEED="${SMIC12_ALIB_SEED:-}"
[ -n "$ALIB_SEED" ] && [ -d "$ALIB_SEED" ] && cp -r "$ALIB_SEED" "$WORK/alib-52"
echo "[$(date +%T)] $(hostname -s) Tier2a(12nm-PDK) START $M ($EFFORT mode=$SRAM_MODE clk=${CLK_NS}ns ulvt=$SMIC12_ULVT gate_clock=$GATE_CLOCK cores=$CORES)"
t0=$(date +%s)
(cd "$WORK" && dc_shell -f "$WORK/run.tcl") > "$OUT/dc.log" 2>&1
rc=$?
t1=$(date +%s)
if [ $rc -eq 0 ] && [ -n "$ALIB_SEED" ] && [ ! -d "$ALIB_SEED" ] && [ -d "$WORK/alib-52" ]; then
  mkdir -p "$(dirname "$ALIB_SEED")" && cp -r "$WORK/alib-52" "$ALIB_SEED" 2>/dev/null || true
fi

dc_link=$(grep -m1 "^DC_LINK_STATUS=" "$OUT/dc.log" | awk -F= '{print $2}' | tr -d ' ')
if [ $rc -ne 0 ] || [ ! -s "$OUT/qor.rpt" ] || [ "${dc_link:-0}" != "1" ]; then
  echo "ERROR: dc_shell failed (rc=$rc DC_LINK_STATUS=${dc_link:-missing}) for $M ($EFFORT)"
  grep -iE "Error:" "$OUT/dc.log" | head -n 20
  tail -n 20 "$OUT/dc.log"
  exit 1
fi

echo "TIER2A_DONE mod=$M effort=$EFFORT mode=$SRAM_MODE wall=$((t1-t0))s" > "$OUT/timing_summary.txt"
grep -E "DC_LINK_STATUS|DC_ELAB_SEC|DC_COMPILE_SEC|DC_TOTAL_SEC|Elapsed time|Memory usage" "$OUT/dc.log" >> "$OUT/timing_summary.txt" || true
grep -E "Critical Path|Total Negative|Leaf Cell|Combinational Area|Noncombinational Area|Macro/Black Box|Cell Area:" "$OUT/qor.rpt" >> "$OUT/timing_summary.txt" || true
grep -E "Number of macros/black boxes" "$OUT/area.rpt" >> "$OUT/timing_summary.txt" || true
cat "$OUT/timing_summary.txt"
