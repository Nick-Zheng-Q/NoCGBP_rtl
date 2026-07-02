# Minimal Synopsys Design Compiler script for the GBP PE RTL.
# Run from repository root:
#   dc_shell -f syn/dc/run_gbp_pe_dc.tcl
#
# Optional environment variables:
#   TOP_MODULE     default: gbp_pe
#   CLK_PERIOD_NS  default: 5.0
#   TARGET_LIB     whitespace-separated .db list
#   LINK_LIB       whitespace-separated .db list, defaults to TARGET_LIB plus '*'
#   DO_COMPILE     set to 1 to run compile_ultra after elaborate/link/check_design

set repo_root [pwd]
set top_module [expr {[info exists ::env(TOP_MODULE)] ? $::env(TOP_MODULE) : "gbp_pe"}]
set clk_period [expr {[info exists ::env(CLK_PERIOD_NS)] ? $::env(CLK_PERIOD_NS) : "5.0"}]

source syn/dc/gbp_pe_sources.tcl

set_app_var hdlin_sv_enable_rtl_attributes true
set_app_var verilogout_show_unconnected_pins true

set search_path [concat [list . $repo_root] $GBP_PE_INCLUDE_DIRS $search_path]

if {[info exists ::env(TARGET_LIB)] && $::env(TARGET_LIB) ne ""} {
  set target_library [split $::env(TARGET_LIB)]
  if {[info exists ::env(LINK_LIB)] && $::env(LINK_LIB) ne ""} {
    set link_library [concat [list *] [split $::env(LINK_LIB)]]
  } else {
    set link_library [concat [list *] $target_library]
  }
} else {
  puts "INFO: TARGET_LIB is not set. DC will analyze/elaborate, but technology compile is disabled."
  set target_library [list]
  set link_library [list *]
}

file mkdir syn/dc/work syn/dc/reports syn/dc/results
define_design_lib WORK -path syn/dc/work

set_app_var hdlin_translate_off_skip_text true

foreach f $GBP_PE_RTL_FILES {
  puts "ANALYZE $f"
  analyze -format sverilog $f
}

elaborate $top_module
current_design $top_module
link
uniquify

if {[sizeof_collection [get_ports clk_i -quiet]] > 0} {
  create_clock -period $clk_period -name clk_i [get_ports clk_i]
}
if {[sizeof_collection [get_ports rst_n_i -quiet]] > 0} {
  set_false_path -from [get_ports rst_n_i]
}

check_design > syn/dc/reports/${top_module}.check_design.rpt
report_hierarchy > syn/dc/reports/${top_module}.hierarchy.rpt

if {[info exists ::env(DO_COMPILE)] && $::env(DO_COMPILE) == "1"} {
  if {[llength $target_library] == 0} {
    puts "ERROR: DO_COMPILE=1 requires TARGET_LIB to point at one or more .db files."
    exit 1
  }
  compile_ultra
  report_timing > syn/dc/reports/${top_module}.timing.rpt
  report_area -hierarchy > syn/dc/reports/${top_module}.area.rpt
  write -format ddc -hierarchy -output syn/dc/results/${top_module}.ddc
  write -format verilog -hierarchy -output syn/dc/results/${top_module}.mapped.v
} else {
  write -format ddc -hierarchy -output syn/dc/results/${top_module}.elab.ddc
}

puts "GBP PE DC script completed for top=$top_module"
