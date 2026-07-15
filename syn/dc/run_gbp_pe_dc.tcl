# Design Compiler script for the nocgbp GBP PE RTL.
# Run from the bsg_manycore/nocgbp RTL repository root or from any directory:
#   dc_shell -f syn/dc/run_gbp_pe_dc.tcl
#
# Common environment overrides:
#   TOP_MODULE=gbp_pe
#   CLK_PERIOD_NS=1.25
#   PROCESS=smic28
#   TARGET_LIB="/path/to/stdcell.db"
#   LINK_LIB="/path/to/stdcell.db /path/to/macro.db"
#   DO_COMPILE=1

# -----------------------------------------------------------------------------
# Locate repository and load source list
# -----------------------------------------------------------------------------
set script_path [file normalize [info script]]
set script_dir  [file dirname $script_path]
set repo_root   [file normalize [file join $script_dir ../..]]

cd $repo_root
source [file join $script_dir gbp_pe_sources.tcl]

# -----------------------------------------------------------------------------
# User settings
# -----------------------------------------------------------------------------
set top_module [expr {[info exists ::env(TOP_MODULE)] && $::env(TOP_MODULE) ne "" ? $::env(TOP_MODULE) : "gbp_pe"}]
set clk_period [expr {[info exists ::env(CLK_PERIOD_NS)] && $::env(CLK_PERIOD_NS) ne "" ? $::env(CLK_PERIOD_NS) : "1.25"}]
set process    [expr {[info exists ::env(PROCESS)] && $::env(PROCESS) ne "" ? $::env(PROCESS) : "smic28"}]

set sram8kb_lib [file join $repo_root syn/sram/sram_8kb_tt_ctypical_0p90v_0p90v_25c.lib]
set sram8kb_db  [file join $repo_root syn/sram/sram_8kb_tt_ctypical_0p90v_0p90v_25c.db]
set sram8kb_timing_lib [expr {[file exists $sram8kb_db] ? $sram8kb_db : $sram8kb_lib}]
set use_sram8kb_macro false
if {[info exists ::env(USE_SRAM8KB)] && $::env(USE_SRAM8KB) ne ""} {
  set use_sram8kb_macro [expr {$::env(USE_SRAM8KB) == "1" || $::env(USE_SRAM8KB) == "true"}]
} elseif {$process == "smic28" && [file exists $sram8kb_lib]} {
  set use_sram8kb_macro true
}

# Default gbp_pe parameter values match nocbp_verilator/tops/unit/gbp_pe_top.sv.
# For any other top, TOP_PARAMS is optional and is passed to elaborate when set.
if {[info exists ::env(TOP_PARAMS)] && $::env(TOP_PARAMS) ne ""} {
  set top_params [split $::env(TOP_PARAMS)]
} elseif {$top_module == "gbp_pe"} {
  set top_params [list \
    x_cord_width_p=6 \
    y_cord_width_p=5 \
    data_width_p=32 \
    addr_width_p=16 \
    dmem_size_p=1024 \
    debug_p=0 \
    num_tiles_x_p=2 \
    num_tiles_y_p=2 \
    pod_x_cord_width_p=1 \
    pod_y_cord_width_p=1 \
    fwd_fifo_els_p=4 \
    rev_fifo_els_p=4 \
    barrier_dirs_p=4 \
    ipoly_hashing_p=0 \
  ]
} else {
  set top_params [list]
}

set run_compile false
if {[info exists ::env(DO_COMPILE)] && $::env(DO_COMPILE) ne ""} {
  set run_compile [expr {$::env(DO_COMPILE) == "1" || $::env(DO_COMPILE) == "true"}]
}

set dc_max_cores 8
if {[info exists ::env(DC_MAX_CORES)] && $::env(DC_MAX_CORES) ne ""} {
  set dc_max_cores $::env(DC_MAX_CORES)
}

set dc_run_incremental false
if {[info exists ::env(DC_RUN_INCREMENTAL)] && $::env(DC_RUN_INCREMENTAL) ne ""} {
  set dc_run_incremental [expr {$::env(DC_RUN_INCREMENTAL) == "1" || $::env(DC_RUN_INCREMENTAL) == "true"}]
}

set dc_max_area ""
if {[info exists ::env(DC_MAX_AREA)] && $::env(DC_MAX_AREA) ne ""} {
  set dc_max_area $::env(DC_MAX_AREA)
}

# -----------------------------------------------------------------------------
# Output directories
# -----------------------------------------------------------------------------
set work_dir    [file join $script_dir work]
set report_dir  [file join $script_dir reports $top_module]
set result_dir  [file join $script_dir results $top_module]
file delete -force $work_dir
file mkdir $work_dir $report_dir $result_dir

# -----------------------------------------------------------------------------
# DC setup
# -----------------------------------------------------------------------------
define_design_lib WORK -path $work_dir

set_app_var hdlin_sv_enable_rtl_attributes true
set_app_var hdlin_translate_off_skip_text true
set_app_var verilogout_show_unconnected_pins true
set_app_var verilogout_no_tri true

# Include directories for `include files and package dependencies.
set search_path [concat [list . $repo_root] $GBP_PE_INCLUDE_DIRS $search_path]

# Library setup. Environment variables win; otherwise use known SMIC28 defaults.
set target_library [list]
set synthetic_library [list standard.sldb dw_foundation.sldb]
set link_library [concat [list *] $synthetic_library]

if {[info exists ::env(TARGET_LIB)] && $::env(TARGET_LIB) ne ""} {
  set target_library [split $::env(TARGET_LIB)]
} elseif {$process == "smic28"} {
  set target_library [list scc28nhkcp_hdc35p140_rvt_tt_v0p9_25c_basic.db]
  if {$use_sram8kb_macro} {
    lappend target_library $sram8kb_timing_lib
  }
  set search_path [concat $search_path [list \
    /hpc/Edatools/synopsys/design_compiler/V-2023.12/libraries/syn \
    /hpc/Tech.ori/SMIC/digital/SMIC28HKCP_LG/SCC28NHKCP_HDC35P140_RVT/SCC28NHKCP_HDC35P140_RVT_V0p2/liberty/0.9v \
    /hpc/Tech.ori/SMIC/digital/SMIC28HKCP_LG/SCC28NHKCP_VHSC30P140_PMK_LVT_V0p1a/liberty/0.9v \
  ]]
} elseif {$process == "saed14"} {
  set target_library [list saed14lvt_tt0p8v25c.db]
  set search_path [concat $search_path [list \
    /hpc/Edatools/synopsys/design_compiler/V-2023.12/libraries/syn \
    /hpc/Tech.ori/iPDK/SAED14nm_EDK/stdcell_lvt/db_nldm \
  ]]
} else {
  puts "WARNING: Unknown PROCESS=$process and TARGET_LIB is not set. Compile is disabled."
}

if {[info exists ::env(LINK_LIB)] && $::env(LINK_LIB) ne ""} {
  set link_library [concat [list *] [split $::env(LINK_LIB)]]
  if {$use_sram8kb_macro} {
    set link_library [concat $link_library [list $sram8kb_timing_lib]]
  }
} elseif {[llength $target_library] > 0} {
  set link_library [concat [list *] $target_library $synthetic_library]
} else {
  set link_library [concat [list *] $synthetic_library]
}

if {[llength $target_library] == 0} {
  set run_compile false
}

set_host_options -max_cores $dc_max_cores

puts "============================================================"
puts "GBP PE DC setup"
puts "============================================================"
puts "Repo root:       $repo_root"
puts "Top module:      $top_module"
set top_param_string [join $top_params ","]
puts "Top params:      $top_params"
puts "Top param string: $top_param_string"
puts "Clock period:    $clk_period ns"
puts "Process:         $process"
puts "Run compile:     $run_compile"
puts "DC max cores:    $dc_max_cores"
puts "DC incremental:  $dc_run_incremental"
puts "DC max area:     [expr {$dc_max_area eq "" ? "unset" : $dc_max_area}]"
puts "Use sram_8kb:    $use_sram8kb_macro"
puts "sram_8kb lib:    $sram8kb_lib"
puts "sram_8kb db:     $sram8kb_db"
puts "sram_8kb timing: $sram8kb_timing_lib"
puts "Target library:  $target_library"
puts "Synthetic lib:   $synthetic_library"
puts "Link library:    $link_library"
puts "Report dir:      $report_dir"
puts "Result dir:      $result_dir"
puts "============================================================"

# -----------------------------------------------------------------------------
# Read RTL
# -----------------------------------------------------------------------------
set analyze_defines [list]
if {$use_sram8kb_macro} {
  lappend analyze_defines GBP_USE_SRAM8KB
}

foreach f $GBP_PE_RTL_FILES {
  if {![file exists $f]} {
    puts "ERROR: RTL file not found: $f"
    exit 1
  }
  puts "ANALYZE $f"
  set analyze_cmd [list analyze -format sverilog]
  if {[llength $analyze_defines] > 0} {
    lappend analyze_cmd -define $analyze_defines
  }
  lappend analyze_cmd $f
  if {[catch {eval $analyze_cmd} analyze_msg]} {
    puts "ERROR: analyze failed for $f"
    puts $analyze_msg
    exit 1
  }
}

# -----------------------------------------------------------------------------
# Pre-elaborate reusable leaf designs
# -----------------------------------------------------------------------------
# Some DC versions do not auto-elaborate every analyzed SystemVerilog design
# before linking a parameterized top. Elaborating these reusable modules after
# all HDL has been analyzed keeps link from treating them as black boxes.
set preelab_leaf_designs [list]
if {$top_module == "gbp_pe" || $top_module == "gbp_pe_compute_subsystem"} {
  set preelab_leaf_designs [list read_stream_engine write_stream_engine spm_bank gbp_compute_core]
}
if {[info exists ::env(PREELAB_LEAFS)] && $::env(PREELAB_LEAFS) ne ""} {
  set preelab_leaf_designs [split $::env(PREELAB_LEAFS)]
}
foreach leaf_design $preelab_leaf_designs {
  if {[sizeof_collection [get_designs -quiet $leaf_design]] == 0} {
    puts "PRE-ELABORATE $leaf_design"
    if {[catch {elaborate $leaf_design} leaf_msg]} {
      puts "ERROR: pre-elaborate failed for $leaf_design"
      puts $leaf_msg
      exit 1
    }
  }
}

# -----------------------------------------------------------------------------
# Elaborate and link
# -----------------------------------------------------------------------------
if {[llength $top_params] > 0} {
  if {[catch {elaborate $top_module -parameters $top_param_string} elaborate_msg]} {
    puts "ERROR: elaborate failed for $top_module"
    puts $elaborate_msg
    exit 1
  }
} else {
  if {[catch {elaborate $top_module} elaborate_msg]} {
    puts "ERROR: elaborate failed for $top_module"
    puts $elaborate_msg
    exit 1
  }
}
set top_design [get_object_name [current_design]]
puts "Elaborated design: $top_design"
if {[catch {link} link_msg]} {
  puts "ERROR: link failed for $top_design"
  puts $link_msg
  exit 1
}
# Capture link details even when unresolved references are warnings rather than
# Tcl errors. This makes missing macro/library cells easy to diagnose from files.
redirect -file [file join $report_dir ${top_module}.link.rpt] {link}
redirect -file [file join $report_dir ${top_module}.designs.rpt] {list_designs}
if {[catch {uniquify} uniquify_msg]} {
  puts "ERROR: uniquify failed for $top_design"
  puts $uniquify_msg
  exit 1
}
set top_design [get_object_name [current_design]]
puts "Current design after uniquify: $top_design"

if {$use_sram8kb_macro} {
  set sram_cells [get_cells -hierarchical -quiet -filter "ref_name == sram_8kb"]
  if {[sizeof_collection $sram_cells] > 0} {
    set_dont_touch $sram_cells true
    puts "Found and marked sram_8kb instances dont_touch: [sizeof_collection $sram_cells]"
  } else {
    puts "WARNING: USE_SRAM8KB is enabled but no sram_8kb instances were found after link."
  }
}

# -----------------------------------------------------------------------------
# Constraints
# -----------------------------------------------------------------------------
if {[sizeof_collection [get_ports -quiet clk_i]] > 0} {
  create_clock -period $clk_period -name clk_i [get_ports clk_i]
  set_dont_touch_network [get_ports clk_i]
} elseif {[sizeof_collection [get_ports -quiet clk]] > 0} {
  create_clock -period $clk_period -name clk [get_ports clk]
  set_dont_touch_network [get_ports clk]
} else {
  puts "WARNING: no clk_i or clk port found; no clock created."
}

set active_clocks [all_clocks]
if {[sizeof_collection $active_clocks] > 0} {
  set_clock_uncertainty -setup 0.08 $active_clocks
  set_clock_uncertainty -hold  0.05 $active_clocks

  set all_in [all_inputs]
  set clk_ports [get_ports -quiet {clk_i clk}]
  if {[sizeof_collection $clk_ports] > 0} {
    set data_in [remove_from_collection $all_in $clk_ports]
  } else {
    set data_in $all_in
  }
  if {[sizeof_collection $data_in] > 0} {
    set_input_delay  -max [expr {$clk_period * 0.30}] -clock [lindex [get_object_name $active_clocks] 0] $data_in
    set_input_delay  -min 0                         -clock [lindex [get_object_name $active_clocks] 0] $data_in
    set_input_transition 0.08 $data_in
  }
  set all_out [all_outputs]
  if {[sizeof_collection $all_out] > 0} {
    set_output_delay -max [expr {$clk_period * 0.70}] -clock [lindex [get_object_name $active_clocks] 0] $all_out
    set_output_delay -min 0                         -clock [lindex [get_object_name $active_clocks] 0] $all_out
    set_load 0.008 $all_out
  }
}

# reset_i is active high and asynchronous at the gbp_pe boundary.
if {[sizeof_collection [get_ports -quiet reset_i]] > 0} {
  set_false_path -from [get_ports reset_i]
  set_input_transition 0.15 [get_ports reset_i]
}
if {[sizeof_collection [get_ports -quiet rst_n_i]] > 0} {
  set_false_path -from [get_ports rst_n_i]
  set_input_transition 0.15 [get_ports rst_n_i]
}
if {[sizeof_collection [get_ports -quiet rst_n]] > 0} {
  set_false_path -from [get_ports rst_n]
  set_input_transition 0.15 [get_ports rst_n]
}

# The full gbp_pe top exposes BaseJump manycore link_sif and static coordinate
# pins.  The generic input/output delay model above is useful for ordinary
# input-to-register and register-to-output paths, but it is too strict for two
# top-boundary cases:
#
#   * my_x_i/my_y_i/pod_x_i/pod_y_i are static PE location pins.  They are not
#     cycle-by-cycle datapath inputs.
#   * link_sif_i -> link_sif_o contains endpoint ready/credit feedthrough logic.
#     That path is timed in the surrounding NoC integration, not as a normal
#     PE-internal single-cycle datapath with the default 30%/70% I/O split.
#
# Keep all register-to-register and I/O-to-register PE logic constrained, but do
# not let these top-boundary feedthroughs dominate the standalone PE report.
if {$top_module == "gbp_pe"} {
  set static_coord_ports [get_ports -quiet {my_x_i[*] my_y_i[*] pod_x_i[*] pod_y_i[*]}]
  if {[sizeof_collection $static_coord_ports] > 0} {
    set_false_path -from $static_coord_ports
    puts "Applied gbp_pe static coordinate false paths: [get_object_name $static_coord_ports]"
  }

  set link_sif_in_ports  [get_ports -quiet {link_sif_i[*]}]
  set link_sif_out_ports [get_ports -quiet {link_sif_o[*]}]
  if {[sizeof_collection $link_sif_in_ports] > 0 && [sizeof_collection $link_sif_out_ports] > 0} {
    set_false_path -from $link_sif_in_ports -to $link_sif_out_ports
    puts "Applied gbp_pe link_sif_i to link_sif_o feedthrough false path."
  }
}

if {$run_compile} {
  set_max_transition 0.2 [current_design]
  set_max_capacitance 0.8 [current_design]
  set_max_fanout 20 [current_design]
  if {$dc_max_area ne ""} {
    set_max_area $dc_max_area
  }
}

# -----------------------------------------------------------------------------
# Check and compile
# -----------------------------------------------------------------------------
check_design > [file join $report_dir ${top_module}.check_design.rpt]
report_hierarchy > [file join $report_dir ${top_module}.hierarchy.rpt]

if {$run_compile} {
  compile_ultra -no_autoungroup -no_boundary_optimization -no_seq_output_inversion
  if {$dc_run_incremental} {
    compile_ultra -incremental -no_autoungroup -no_boundary_optimization -no_seq_output_inversion
  }

  current_design $top_design
  change_name -rule verilog -hierarchy

  report_qor > [file join $report_dir ${top_module}.qor.rpt]
  report_timing -max_paths 20 > [file join $report_dir ${top_module}.timing.rpt]
  report_constraint -all_violators -significant_digits 4 -nosplit -verbose > [file join $report_dir ${top_module}.constraints.rpt]
  report_area -hierarchy -nosplit > [file join $report_dir ${top_module}.area.rpt]
  report_power -hierarchy -nosplit > [file join $report_dir ${top_module}.power.rpt]

  write -format ddc -hierarchy -output [file join $result_dir ${top_module}.ddc]
  write -format verilog -hierarchy -output [file join $result_dir ${top_module}.mapped.v]
  write_sdc -nosplit [file join $result_dir ${top_module}.sdc]
  write_sdf [file join $result_dir ${top_module}.sdf]
} else {
  write -format ddc -hierarchy -output [file join $result_dir ${top_module}.elab.ddc]
}

puts "GBP PE DC script completed for top=$top_module"
puts "Reports: $report_dir"
puts "Results: $result_dir"
exit
