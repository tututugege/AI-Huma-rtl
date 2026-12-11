# extract_paths.tcl - White-box timing path JSON extractor for Synopsys DC / PrimeTime
# Expects caller to set (or uses defaults):
#   PATHS_OUT_JSON : output JSON file path (default: ./paths_top.json)
#   PATHS_MAX      : max paths to extract (default: 100)
#   PATHS_NWORST   : nworst per endpoint (default: 1)
#   PATHS_TOP_MOD  : optional top module label for JSON metadata

if {![info exists PATHS_OUT_JSON]} { set PATHS_OUT_JSON "paths_top.json" }
if {![info exists PATHS_MAX]}      { set PATHS_MAX 100 }
if {![info exists PATHS_NWORST]}   { set PATHS_NWORST 1 }
if {![info exists PATHS_TOP_MOD]}  { set PATHS_TOP_MOD [get_object_name [current_design]] }

proc _json_esc {s} {
  regsub -all {\\} $s {\\\\} s
  regsub -all {"}  $s {\\"}  s
  regsub -all {\n} $s {\\n}  s
  regsub -all {\r} $s {}     s
  regsub -all {\t} $s {\\t}  s
  return $s
}

proc _block_of_pin {pin_name} {
  set parts [split $pin_name "/"]
  set n [llength $parts]
  if {$n <= 1} {
    return "TOP_IO"
  } elseif {$n == 2} {
    return [lindex $parts 0]
  } else {
    set p0 [lindex $parts 0]
    set p1 [lindex $parts 1]
    if {$p0 eq "u_arrays" || $p0 eq "u_pred_path" || $p0 eq "u_lsu" || $p0 eq "u_dcache" || $p0 eq "u_icache"} {
      return "${p0}/${p1}"
    }
    return $p0
  }
}

set paths [get_timing_paths -delay_type max -max_paths $PATHS_MAX -nworst $PATHS_NWORST -path_type full_clock_expanded]
if {[sizeof_collection $paths] == 0} {
  set paths [get_timing_paths -delay_type max -max_paths $PATHS_MAX -nworst $PATHS_NWORST]
}

set fp [open $PATHS_OUT_JSON w]
puts $fp "\{"
puts $fp "  \"design\": \"[_json_esc $PATHS_TOP_MOD]\","
puts $fp "  \"path_count\": [sizeof_collection $paths],"
puts $fp "  \"paths\": \["

array set hs_cnt {}
array set hs_wns {}
array set hs_lvl {}

set idx 0
set total_p [sizeof_collection $paths]
foreach_in_collection p $paths {
  set sp_obj [get_attribute -quiet $p startpoint]
  set ep_obj [get_attribute -quiet $p endpoint]
  set sp [expr {$sp_obj ne "" ? [get_object_name $sp_obj] : "UNKNOWN"}]
  set ep [expr {$ep_obj ne "" ? [get_object_name $ep_obj] : "UNKNOWN"}]
  set sb [_block_of_pin $sp]
  set eb [_block_of_pin $ep]
  set slack [get_attribute -quiet $p slack]
  set arr   [get_attribute -quiet $p arrival]
  set req   [get_attribute -quiet $p required]
  if {$slack eq "" || $slack eq "INFINITY"} { set slack 999.0 }
  if {$arr eq ""} { set arr 0.0 }
  if {$req eq ""} { set req 0.0 }

  set pts [get_attribute -quiet $p points]
  set cell_d 0.0
  set net_d  0.0
  set lvls   0
  set prev_arr ""
  set prev_inst ""
  set cell_list {}

  foreach_in_collection pt $pts {
    set obj [get_attribute -quiet $pt object]
    if {$obj eq ""} { continue }
    set oname [get_object_name $obj]
    set oclass [get_attribute -quiet $obj object_class]
    set pa [get_attribute -quiet $pt arrival]
    if {$pa eq ""} { continue }

    set delta 0.0
    if {$prev_arr ne ""} {
      set delta [expr {$pa - $prev_arr}]
    }
    set cur_inst ""
    set ref ""
    set is_comb 0
    if {$oclass eq "pin"} {
      set c [get_cells -quiet -of_objects $obj]
      if {[sizeof_collection $c] > 0} {
        set cur_inst [get_object_name $c]
        set ref [get_attribute -quiet $c ref_name]
        set is_seq [get_attribute -quiet $c is_sequential]
        set is_bb  [get_attribute -quiet $c is_black_box]
        if {$is_seq ne "true" && $is_bb ne "true"} {
          set is_comb 1
        }
      }
      set dir [get_attribute -quiet $obj direction]
      if {$prev_arr ne "" && $delta > 0.0} {
        if {$cur_inst ne "" && $cur_inst eq $prev_inst} {
          set cell_d [expr {$cell_d + $delta}]
          if {$is_comb} { incr lvls }
          set trans [get_attribute -quiet $pt transition]
          if {$trans eq ""} { set trans 0.0 }
          set net_obj [get_nets -quiet -of_objects $obj]
          set fanout 0
          if {[sizeof_collection $net_obj] > 0} {
            set npins [get_pins -quiet -leaf -of_objects $net_obj]
            set fanout [expr {[sizeof_collection $npins] > 0 ? [sizeof_collection $npins] - 1 : 0}]
          }
          lappend cell_list [list $delta $cur_inst $ref $fanout $trans $pa]
        } else {
          set net_d [expr {$net_d + $delta}]
        }
      }
    }
    set prev_arr $pa
    set prev_inst $cur_inst
  }

  set tot_d [expr {$cell_d + $net_d}]
  set c_ratio [expr {$tot_d > 1e-6 ? ($cell_d / $tot_d) : 0.0}]
  set sorted_cells [lsort -real -decreasing -index 0 $cell_list]
  set top5 [lrange $sorted_cells 0 4]

  set hs_key "${sb} -> ${eb}"
  if {![info exists hs_cnt($hs_key)]} {
    set hs_cnt($hs_key) 0
    set hs_wns($hs_key) $slack
    set hs_lvl($hs_key) $lvls
  }
  incr hs_cnt($hs_key)
  if {$slack < $hs_wns($hs_key)} {
    set hs_wns($hs_key) $slack
    set hs_lvl($hs_key) $lvls
  }

  incr idx
  set comma [expr {$idx < $total_p ? "," : ""}]
  puts $fp "    \{"
  puts $fp "      \"rank\": $idx,"
  puts $fp "      \"startpoint\": \"[_json_esc $sp]\","
  puts $fp "      \"endpoint\": \"[_json_esc $ep]\","
  puts $fp "      \"start_block\": \"[_json_esc $sb]\","
  puts $fp "      \"end_block\": \"[_json_esc $eb]\","
  puts $fp [format "      \"slack\": %.4f," $slack]
  puts $fp [format "      \"arrival\": %.4f," $arr]
  puts $fp [format "      \"required\": %.4f," $req]
  puts $fp "      \"logic_levels\": $lvls,"
  puts $fp [format "      \"cell_delay\": %.4f," $cell_d]
  puts $fp [format "      \"net_delay\": %.4f," $net_d]
  puts $fp [format "      \"cell_delay_ratio\": %.3f," $c_ratio]
  puts $fp "      \"top_cells\": \["
  set ci 0
  set cn [llength $top5]
  foreach ce $top5 {
    incr ci
    set cc [expr {$ci < $cn ? "," : ""}]
    puts $fp [format "        {\"inst\": \"%s\", \"ref\": \"%s\", \"delay\": %.4f, \"fanout\": %d, \"trans\": %.4f, \"cum_arr\": %.4f}%s" \
      [_json_esc [lindex $ce 1]] [_json_esc [lindex $ce 2]] [lindex $ce 0] [lindex $ce 3] [lindex $ce 4] [lindex $ce 5] $cc]
  }
  puts $fp "      \]"
  puts $fp "    \}$comma"
}

puts $fp "  \],"
puts $fp "  \"hotspots\": \["
set hs_list {}
foreach k [array names hs_cnt] {
  lappend hs_list [list $hs_wns($k) $hs_cnt($k) $hs_lvl($k) $k]
}
set hs_sorted [lsort -real -increasing -index 0 $hs_list]
set hi 0
set hn [llength $hs_sorted]
foreach h $hs_sorted {
  incr hi
  set hc [expr {$hi < $hn ? "," : ""}]
  puts $fp [format "    {\"pair\": \"%s\", \"worst_slack\": %.4f, \"count\": %d, \"worst_levels\": %d}%s" \
    [_json_esc [lindex $h 3]] [lindex $h 0] [lindex $h 1] [lindex $h 2] $hc]
}
puts $fp "  \]"
puts $fp "\}"
close $fp
puts "EXTRACT_PATHS_DONE out=$PATHS_OUT_JSON count=$total_p"
