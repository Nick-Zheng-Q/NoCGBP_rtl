# GBP PE Design Compiler runbook

This note records the current minimal Design Compiler entry point for `gbp_pe`.

## Files

```text
syn/dc/gbp_pe_sources.tcl
syn/dc/run_gbp_pe_dc.tcl
syn/dc/README.md
```

`gbp_pe_sources.tcl` is derived from the Verilator `gbp_pe` file list, with Verilator-only flags removed.  The source paths are relative to the repository root.

## Basic analyze/elaborate/check run

Run from the repository root:

```sh
dc_shell -f syn/dc/run_gbp_pe_dc.tcl
```

Expected outputs:

```text
syn/dc/results/gbp_pe.elab.ddc
syn/dc/reports/gbp_pe.check_design.rpt
syn/dc/reports/gbp_pe.hierarchy.rpt
```

This mode does not require a technology library.  It is intended to catch DC parsing/elaboration issues.

## Technology compile

Provide `.db` libraries through environment variables:

```sh
TARGET_LIB="/path/to/typical.db" \
LINK_LIB="/path/to/typical.db" \
CLK_PERIOD_NS=5.0 \
DO_COMPILE=1 \
dc_shell -f syn/dc/run_gbp_pe_dc.tcl
```

Expected additional outputs:

```text
syn/dc/results/gbp_pe.ddc
syn/dc/results/gbp_pe.mapped.v
syn/dc/reports/gbp_pe.timing.rpt
syn/dc/reports/gbp_pe.area.rpt
```

## Current synthesis notes

- `v/gbp_pe/spm_bank.sv` has no simulation preload; testbenches initialize SPM through C++/DPI or explicit writes.
- The current SPM banks infer large register/memory arrays unless the flow binds SRAM macros.
- For real area and timing, replace or bind `spm_bank` memories to SRAM macros.
- The script does not include Verilator/C++ testbench files or `nocbp_verilator/sim/spm_bank_dpi.sv`.
- `basejump_stl` is used as an RTL dependency, but the current local dirty submodule pointer is not part of the GBP PE changes.
