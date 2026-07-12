# GBP PE Design Compiler scripts

This directory contains the DC entry point for the `gbp_pe` RTL in `../..`.
It is the preferred synthesis entry point for this project because it already
keeps the SystemVerilog file order and include paths for `v/gbp_pe`,
`basejump_stl`, and `HardFloat`.

## Analyze/elaborate only

Run from the repository root:

```sh
cd nocgbp/rtl
dc_shell -f syn/dc/run_gbp_pe_dc.tcl
```

Outputs:

```text
syn/dc/results/gbp_pe/gbp_pe.elab.ddc
syn/dc/reports/gbp_pe/gbp_pe.check_design.rpt
syn/dc/reports/gbp_pe/gbp_pe.hierarchy.rpt
```

## Technology compile

The script defaults to `PROCESS=smic28`, `CLK_PERIOD_NS=1.25`, and known SMIC28
library search paths used by the existing synthesis workspace. You can override
libraries explicitly:

```sh
cd nocgbp/rtl
TARGET_LIB="/path/to/stdcell_typical.db" \
LINK_LIB="/path/to/stdcell_typical.db /path/to/macro.db" \
CLK_PERIOD_NS=1.25 \
DO_COMPILE=1 \
dc_shell -f syn/dc/run_gbp_pe_dc.tcl
```

Outputs for compile mode:

```text
syn/dc/results/gbp_pe/gbp_pe.ddc
syn/dc/results/gbp_pe/gbp_pe.mapped.v
syn/dc/results/gbp_pe/gbp_pe.sdc
syn/dc/results/gbp_pe/gbp_pe.sdf
syn/dc/reports/gbp_pe/gbp_pe.timing.rpt
syn/dc/reports/gbp_pe/gbp_pe.area.rpt
syn/dc/reports/gbp_pe/gbp_pe.power.rpt
syn/dc/reports/gbp_pe/gbp_pe.qor.rpt
syn/dc/reports/gbp_pe/gbp_pe.constraints.rpt
```

## Useful environment variables

| Variable | Default | Meaning |
| --- | --- | --- |
| `TOP_MODULE` | `gbp_pe` | DC top module. |
| `TOP_PARAMS` | unit-test `gbp_pe_top` values | Tcl list of `parameter=value` entries passed to `elaborate`. |
| `CLK_PERIOD_NS` | `1.25` | Clock period for `clk_i`/`clk`. |
| `PROCESS` | `smic28` | Built-in library search-path selection: `smic28` or `saed14`. |
| `TARGET_LIB` | process default if known | Whitespace-separated target `.db` files. |
| `LINK_LIB` | `TARGET_LIB` | Whitespace-separated link `.db` files. |
| `DO_COMPILE` | `0` unless set | Set to `1` to run `compile_ultra`. |
| `DC_MAX_CORES` | `8` | Maximum DC host cores passed to `set_host_options`. DC may use fewer cores in some optimization phases. |
| `DC_RUN_INCREMENTAL` | `0` | Set to `1` to run a second incremental `compile_ultra` pass. |
| `DC_MAX_AREA` | unset | Optional value for `set_max_area`. If unset, the script does not force area to zero. |
| `USE_SRAM8KB` | auto for SMIC28 when `syn/sram` macro exists | Set to `1` to link and preserve the generated `sram_8kb` macro. |

Default `TOP_PARAMS` are copied from `nocbp_verilator/tops/unit/gbp_pe_top.sv`:

```text
x_cord_width_p=6 y_cord_width_p=5 data_width_p=32 addr_width_p=16
num_tiles_x_p=2 num_tiles_y_p=2 pod_x_cord_width_p=1 pod_y_cord_width_p=1
fwd_fifo_els_p=4 rev_fifo_els_p=4 barrier_dirs_p=4 ipoly_hashing_p=0
```

Override them like this if you want the manycore Makefile-style dimensions:

```sh
TOP_PARAMS="x_cord_width_p=7 y_cord_width_p=7 data_width_p=32 addr_width_p=28 dmem_size_p=1024 debug_p=0 num_tiles_x_p=16 num_tiles_y_p=8 pod_x_cord_width_p=3 pod_y_cord_width_p=4 fwd_fifo_els_p=4 rev_fifo_els_p=4 barrier_dirs_p=4 ipoly_hashing_p=0" \
DO_COMPILE=1 \
dc_shell -f syn/dc/run_gbp_pe_dc.tcl
```

## Memory note

With `USE_SRAM8KB=1`, `spm_bank` instantiates the generated ARM/SMIC
`sram_8kb` macro under `syn/sram`.  The DC script links the macro timing
library, marks the SRAM instances `dont_touch`, and the expected `gbp_pe`
configuration contains eight SRAM macros:

```text
Macro Count: 8
```

## Top-level timing exceptions

The full `gbp_pe` top exposes the BaseJump manycore `link_sif` port and static
coordinate pins.  The generic input/output delay model in the script is intended
for ordinary input-to-register and register-to-output paths, not for these two
top-boundary cases:

- `my_x_i`, `my_y_i`, `pod_x_i`, and `pod_y_i` are static PE location inputs.
  They are treated as configuration pins, not cycle-by-cycle datapath inputs.
- `link_sif_i -> link_sif_o` contains the BaseJump endpoint ready/credit
  feedthrough.  That path is timed by the surrounding NoC integration.  The
  standalone PE report therefore excludes the direct top-level feedthrough path
  while still timing register-to-register paths and I/O-to-register paths inside
  the PE.

These exceptions are only applied when `TOP_MODULE=gbp_pe`.  Subsystem runs keep
the normal generic I/O constraints.

## Current 500 MHz reference result

The latest checked top-level run used:

```sh
TOP_MODULE=gbp_pe \
CLK_PERIOD_NS=2.0 \
USE_SRAM8KB=1 \
DO_COMPILE=1 \
DC_MAX_CORES=8 \
DC_RUN_INCREMENTAL=0 \
./scripts/run_gbp_pe_dc.sh
```

The setup result was clean:

```text
Critical Path Slack:     0.00
Total Negative Slack:    0.00
Violating setup paths:   0
Cell Area:               411420.739665
Macro/Black Box Area:    130615.750000
```

The remaining reported issues are not current RTL setup blockers:

- Hold violations are pre-CTS hold checks and are expected to be fixed in the
  backend clock-tree/hold-fixing flow.
- Five max-transition violations remain.  The worst transition is 0.2033 ns
  against a 0.2000 ns limit, and the other four are within 0.0016 ns, 0.0009 ns,
  0.0006 ns, and 0.0001 ns of the limit.  These are small mapped-net violations,
  not large RTL fanout structures.
