# Report path categories from an already mapped DDC without recompiling it.
#
# Required:
#   DDC_PATH=/absolute/or/repository/relative/design.ddc
#
# Optional:
#   DDC_REPORT_DIR=/path/for/reports
#   DDC_MAX_PATHS=50

if {![info exists ::env(DDC_PATH)] || $::env(DDC_PATH) eq ""} {
  puts "ERROR: DDC_PATH is required"
  exit 1
}

set script_path [file normalize [info script]]
set script_dir  [file dirname $script_path]
set repo_root   [file normalize [file join $script_dir ../..]]
set ddc_path   [file normalize $::env(DDC_PATH)]
if {![file exists $ddc_path]} {
  puts "ERROR: DDC does not exist: $ddc_path"
  exit 1
}

set report_dir [file join [file dirname $ddc_path] path_reports]
if {[info exists ::env(DDC_REPORT_DIR)] && $::env(DDC_REPORT_DIR) ne ""} {
  set report_dir [file normalize $::env(DDC_REPORT_DIR)]
}
set max_paths 50
if {[info exists ::env(DDC_MAX_PATHS)] && $::env(DDC_MAX_PATHS) ne ""} {
  set max_paths $::env(DDC_MAX_PATHS)
}
file mkdir $report_dir

set search_path [concat $search_path [list \
  $repo_root \
  /hpc/Edatools/synopsys/design_compiler/V-2023.12/libraries/syn \
  /hpc/Tech.ori/SMIC/digital/SMIC28HKCP_LG/SCC28NHKCP_HDC35P140_RVT/SCC28NHKCP_HDC35P140_RVT_V0p2/liberty/0.9v \
]]
set target_library [list scc28nhkcp_hdc35p140_rvt_tt_v0p9_25c_basic.db]
set link_library [concat [list *] $target_library [list standard.sldb dw_foundation.sldb]]

read_ddc $ddc_path
link

redirect -file [file join $report_dir input_to_output.rpt] {
  report_timing -from [all_inputs] -to [all_outputs] -max_paths $max_paths -nosplit
}

# Avoid constructing an explicit Cartesian product of every register output and
# data pin. With boundary paths disabled, the default timing query reports only
# internal sequential paths and is much faster on large mapped blocks.
set_false_path -from [all_inputs]
set_false_path -to [all_outputs]
redirect -file [file join $report_dir reg_to_reg.rpt] {
  report_timing -max_paths $max_paths -nosplit
}

puts "DDC timing category reports: $report_dir"
exit
