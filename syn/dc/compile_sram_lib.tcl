# Convert the generated ARM SRAM Liberty file to Synopsys .db when Library Compiler is available.
set script_path [file normalize [info script]]
set script_dir  [file dirname $script_path]
set repo_root   [file normalize [file join $script_dir ../..]]
set sram_lib [file join $repo_root syn/sram/sram_8kb_tt_ctypical_0p90v_0p90v_25c.lib]
set sram_db  [file join $repo_root syn/sram/sram_8kb_tt_ctypical_0p90v_0p90v_25c.db]
if {![file exists $sram_lib]} {
  puts "ERROR: SRAM Liberty file not found: $sram_lib"
  exit 1
}
read_lib $sram_lib
write_lib sram_8kb_tt_ctypical_0p90v_0p90v_25c -format db -output $sram_db
exit
