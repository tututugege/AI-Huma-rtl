# extract_char.tcl - Extract Top-Down characterize boundary constraints from a tight-clock Nightly .ddc
# Supports single sub-block or multi-block cross-boundary Mini-Cluster.
# Usage (via dc_shell -x "set ...; source extract_char.tcl"):
#   NIGHTLY_DDC   : path to tight-clock baseline .ddc (with seams kept via set_ungroup false)
#   TOP_DESIGN    : top design name inside NIGHTLY_DDC (e.g., bpu, lsu, front_top)
#   TARGET_CELLS  : space-separated cell instance paths inside TOP_DESIGN
#                   (1 cell = single block; >=2 cells = grouped into a Mini-Cluster)
#   OUT_DIR       : output directory for *_char.tcl and metadata
#   CLUSTER_NAME  : required when TARGET_CELLS has >=2 cells (optional label for single cell)

if {![info exists NIGHTLY_DDC] || ![info exists TOP_DESIGN] || ![info exists TARGET_CELLS] || ![info exists OUT_DIR]} {
  puts "ERROR: extract_char.tcl requires NIGHTLY_DDC, TOP_DESIGN, TARGET_CELLS, OUT_DIR"
  exit 1
}

file mkdir $OUT_DIR

if {[info exists ::env(SMIC12_DB_DIR)] && $::env(SMIC12_DB_DIR) ne ""} {
  set SMIC12_DB_DIR $::env(SMIC12_DB_DIR)
} elseif {[info exists ::env(SMIC12_PDK_DIR)] && $::env(SMIC12_PDK_DIR) ne ""} {
  set SMIC12_DB_DIR $::env(SMIC12_PDK_DIR)
} else {
  puts "ERROR: SMIC12_DB_DIR (or SMIC12_PDK_DIR) environment variable must be set (e.g. via local.env)"
  exit 1
}
if {[info exists ::env(SMIC12_SRAM_DB_DIR)] && $::env(SMIC12_SRAM_DB_DIR) ne ""} {
  set SRAM_DB_DIR $::env(SMIC12_SRAM_DB_DIR)
} elseif {[info exists ::env(SMIC12_SRAM_DIR)] && $::env(SMIC12_SRAM_DIR) ne ""} {
  set SRAM_DB_DIR $::env(SMIC12_SRAM_DIR)
} else {
  puts "ERROR: SMIC12_SRAM_DB_DIR (or SMIC12_SRAM_DIR) environment variable must be set (e.g. via local.env)"
  exit 1
}
set SMIC12_ULVT   [expr {[info exists ::env(SMIC12_ULVT)] ? $::env(SMIC12_ULVT) : "0"}]

set search_path [concat $search_path [list $SMIC12_DB_DIR $SRAM_DB_DIR]]
set target_library [list \
  scc12nsfe_90sdb_9tc20_rvt_ssg_v0p72_-40c_ccs.db \
  scc12nsfe_90sdb_9tc20_lvt_ssg_v0p72_-40c_ccs.db]
if {$SMIC12_ULVT eq "1"} {
  lappend target_library scc12nsfe_90sdb_9tc20_ulvt_ssg_v0p72_-40c_ccs.db
}
set sram_libs {}
foreach df [glob -nocomplain -directory $SRAM_DB_DIR *.db] {
  lappend sram_libs [file tail $df]
}
set link_library [concat * $target_library [list dw_foundation.sldb] $sram_libs]

# Independent DesignWare license retry loop (NEVER combine -checkout DesignWare with get_license -> UI-31)
set _lic_tries [expr {[info exists ::env(EXTRACT_CHAR_LIC_TRIES)] ? int($::env(EXTRACT_CHAR_LIC_TRIES)) : 120}]
set _has_dw 0
for {set _try 0} {$_try < $_lic_tries} {incr _try} {
  if {!$_has_dw && [get_license DesignWare]} {
    set _has_dw 1
    break
  }
  puts "EXTRACT_CHAR: WAIT_LICENSE DesignWare try=$_try/$_lic_tries sleeping 30s..."
  sh sleep 30
}
if {!$_has_dw} {
  puts "ERROR: extract_char.tcl failed to acquire DesignWare license after $_lic_tries retries"
  exit 9
}
puts "EXTRACT_CHAR: LICENSE_DESIGNWARE=1"
set_app_var synlib_wait_for_design_license [list "DesignWare"]

puts "EXTRACT_CHAR: reading $NIGHTLY_DDC (top=$TOP_DESIGN)"
read_ddc $NIGHTLY_DDC
current_design $TOP_DESIGN
set ls [link]
puts "DC_LINK_STATUS=$ls"
if {$ls != 1} {
  puts "ERROR: link failed for $TOP_DESIGN from $NIGHTLY_DDC"
  exit 2
}

# Resolve target cells
set cell_list [split [string trim $TARGET_CELLS]]
set resolved_cells [get_cells -quiet $cell_list]
set n_req [llength $cell_list]
set n_got [sizeof_collection $resolved_cells]
if {$n_got != $n_req || $n_got == 0} {
  puts "ERROR: requested $n_req cells ($TARGET_CELLS), matched $n_got in $TOP_DESIGN."
  puts "Available top-level hierarchical cells:"
  foreach_in_collection c [get_cells -quiet -filter "is_hierarchical==true"] {
    puts "  [get_object_name $c] ([get_attribute $c ref_name])"
  }
  exit 3
}

if {$n_got == 1} {
  set target_cell_obj $resolved_cells
  set target_cell_name [get_object_name $target_cell_obj]
  set target_design [get_attribute $target_cell_obj ref_name]
  if {![info exists CLUSTER_NAME] || $CLUSTER_NAME eq ""} {
    regsub -all {/} $target_cell_name "_" CLUSTER_NAME
  }
  puts "EXTRACT_CHAR: single block cell=$target_cell_name design=$target_design label=$CLUSTER_NAME"
} else {
  if {![info exists CLUSTER_NAME] || $CLUSTER_NAME eq ""} {
    set CLUSTER_NAME "cluster_sub"
  }
  set inst_name "u_${CLUSTER_NAME}"
  puts "EXTRACT_CHAR: grouping $n_got cells into mini-cluster design=$CLUSTER_NAME cell=$inst_name"
  group $resolved_cells -design_name $CLUSTER_NAME -cell_name $inst_name
  set target_cell_obj [get_cells $inst_name]
  set target_cell_name $inst_name
  set target_design $CLUSTER_NAME
}

# Mission-mode static case analysis before characterize (disable 12nm PDK SRAM TEST1/RME fake arcs)
set _ca0_ports [get_ports -quiet {sram_cfg[test1] sram_cfg[rme] sram_cfg[0] sram_cfg[1] dft_scan_en dft_test_mode}]
if {[sizeof_collection $_ca0_ports] > 0} {
  set_case_analysis 0 $_ca0_ports
}
set _sram_rm_ports [get_ports -quiet {sram_cfg[rm][*] sram_cfg[5] sram_cfg[4] sram_cfg[3] sram_cfg[2]}]
if {[sizeof_collection $_sram_rm_ports] > 0} {
  set_false_path -from $_sram_rm_ports
}

# Ensure timing is up to date before characterize
update_timing

# Dump top-level baseline paths touching this target before characterize
set PATHS_OUT_JSON "$OUT_DIR/${CLUSTER_NAME}_top_context_paths.json"
set PATHS_TOP_MOD "${TOP_DESIGN}:${CLUSTER_NAME}"
set PATHS_MAX 40
if {[info exists EXTRACT_PATHS_TCL] && [file exists $EXTRACT_PATHS_TCL]} {
  source $EXTRACT_PATHS_TCL
}

# Run Top-Down characterize
characterize -constraints -connections $target_cell_obj
current_design $target_design
set char_tcl "$OUT_DIR/${CLUSTER_NAME}_char.tcl"
write_script -output $char_tcl

# Also export port list and parent-context QoR for strict 0-miss verification
set pfp [open "$OUT_DIR/${CLUSTER_NAME}_ports.txt" w]
foreach_in_collection p [get_ports *] {
  puts $pfp "[get_object_name $p] [get_attribute -quiet $p direction]"
}
close $pfp

set mfp [open "$OUT_DIR/${CLUSTER_NAME}_meta.env" w]
puts $mfp "TOP_DESIGN=$TOP_DESIGN"
puts $mfp "TARGET_CELL=$target_cell_name"
puts $mfp "TARGET_DESIGN=$target_design"
puts $mfp "CLUSTER_NAME=$CLUSTER_NAME"
puts $mfp "NIGHTLY_DDC=$NIGHTLY_DDC"
puts $mfp "CHAR_TCL=$char_tcl"
puts $mfp "PORT_COUNT=[sizeof_collection [get_ports *]]"
close $mfp

# Report local timing inside characterized context as reference
update_timing
report_qor > "$OUT_DIR/${CLUSTER_NAME}_char_qor.rpt"
report_timing -delay_type max -max_paths 20 -input_pins -nets -nosplit > "$OUT_DIR/${CLUSTER_NAME}_char_timing.rpt"

puts "EXTRACT_CHAR_DONE label=$CLUSTER_NAME design=$target_design ports=[sizeof_collection [get_ports *]] char_tcl=$char_tcl"
quit
