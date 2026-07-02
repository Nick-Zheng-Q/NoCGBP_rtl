# GBP PE Design Compiler scripts

These scripts are a minimal DC entry point for the current `gbp_pe` RTL.

Run from the repository root:

```sh
dc_shell -f syn/dc/run_gbp_pe_dc.tcl
```

By default the script performs `analyze`, `elaborate`, `link`, `uniquify`, and `check_design` for `gbp_pe`, then writes an elaborated DDC:

```text
syn/dc/results/gbp_pe.elab.ddc
syn/dc/reports/gbp_pe.check_design.rpt
syn/dc/reports/gbp_pe.hierarchy.rpt
```

For a technology compile, provide library paths through environment variables:

```sh
TARGET_LIB="/path/to/typical.db" \
LINK_LIB="/path/to/typical.db" \
CLK_PERIOD_NS=5.0 \
DO_COMPILE=1 \
dc_shell -f syn/dc/run_gbp_pe_dc.tcl
```

Notes:

- `gbp_pe_sources.tcl` is derived from `nocbp_verilator/tests/unit/gbp_pe.f`, with Verilator-only flags removed.
- The script does not include C++/Verilator testbench files.
- The SPM RTL keeps simulation memory preload under `synthesis translate_off`, so DC should not process `$readmemh`.
- The current SPM banks infer large memories. For real area/timing, replace or bind them to your SRAM macros.
