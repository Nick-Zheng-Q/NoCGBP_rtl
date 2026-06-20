# System event trace and small end-to-end debug target

## Change target

Problem:
- System failures are currently debugged by reading large waveforms first.
- The 2x2 system test can pass or fail without a structured record of accepted commands, NoC packet fires, SPM writes, and completions.

Goal:
- Add a simulation-only event trace that records accelerator-level commit points before opening waveforms.
- Keep the existing 2x2 system smoke test behavior unchanged when tracing is disabled.
- Make the trace usable for the next small real workload, starting with a line graph around 10 nodes.

Scope:
- In scope: Verilator C++ common debug helpers, `mesh_2x2_gbp_interconnect` system test instrumentation, and 2x2 top-level observation ports needed for packet fire logging.
- Review-only neighbors: `gbp_pe`, NoC adapter, memory subsystem, and existing unit/integration tests.
- Out of scope: changing NoC protocol, changing PE scheduling, or replacing waveforms.

Constraints:
- Tracing must be disabled by default.
- The default regression output must remain compact.
- Event logging must compare or count events at transaction boundaries rather than depend on fixed cycle latency.
- No synthesizable datapath behavior may change.

Validation:
- Build and run `mesh_2x2_gbp_interconnect` with tracing disabled.
- Build and run the same test with event tracing enabled.
- Run the existing regression after the instrumentation change.

Acceptance criteria:
- Existing tests still pass with tracing disabled.
- When `NOCBP_EVENT_TRACE=1` is set, the test prints structured events and a counter summary.
- The monitor reports command accept and completion counts, packet fire/stall events, RX events, and RTL SPM byte writes.
- Outstanding whitebox commands are checked at the end of the system test.

## Module and interface spec

Module/file summary:
- `nocbp_verilator/tests/common/gbp_system_debug.hpp`: C++ helper for event logging, simple counters, and outstanding-command checks.
- `nocbp_verilator/tests/system/mesh_2x2_gbp_interconnect.cc`: observes the 2x2 testbench pins on each tick and logs events.
- `nocbp_verilator/tops/system/mesh_2x2_gbp_top.sv`: exposes router-to-PE ready signals for all four PEs so the C++ monitor can distinguish link valid from link fire.

Responsibilities:
- The C++ monitor records visible testbench and top-level transactions only.
- The monitor does not model internal PE state machines and does not change DUT inputs.
- The SystemVerilog top only exposes observation signals; it must not alter NoC routing or PE connections.

Timing and handshake rules:
- A command is accepted when `wb_cmd_valid_i[pe] && wb_cmd_ready_o[pe]` is sampled after the rising edge of `clk`.
- A whitebox command is completed when `wb_done_valid_o[pe]` is sampled after the rising edge of `clk`.
- A PE-to-router packet fire is logged when the PE link forward valid bit and the corresponding router-ready signal are both `1`.
- A PE-to-router packet stall is logged when the PE link forward valid bit is `1` and router-ready is `0`.
- RTL SPM byte writes are logged from the DPI `pmem_write` callback. Backdoor SPM initialization in the testbench is not treated as an RTL commit.

Corner cases:
- Completion without an outstanding whitebox command is logged as an error.
- The same node may be issued multiple times across iterations; the monitor tracks outstanding count per PE, not unique node IDs.
- RX valid pins are logged as accepted PE-visible events, not raw NoC wire valid.

Verification hooks:
- `NOCBP_EVENT_TRACE=1`: enable event printing to stdout.
- `NOCBP_EVENT_TRACE_FILE=<path>`: write events to a file instead of stdout.
- `NOCBP_EVENT_TRACE_SPM=1`: include RTL SPM byte writes.
- The final summary prints event counters and reports whether command/completion counts are balanced.

## Small 10-node system test

A first small workload now exists as `mesh_small_gbp_10node`.

Scope:
- Uses the same `mesh_2x2_gbp_top` as the 2x2 system smoke test.
- Runs 10 variable-node belief updates distributed across the four PEs in the 2x2 mesh.
- Uses a line-shaped degree pattern: two endpoints have degree 1, eight interior nodes have degree 2.
- Issues one node per PE in each wave where possible. Over one round PE0 and PE1 each process 3 nodes, while PE2 and PE3 each process 2 nodes.
- Runs 3 rounds and reinitializes the fixed input before each round because writeback overwrites the compact prior area.
- Compares every node's compact belief `(eta, lambda)` against a C++ expected value after each round.

Layout note:
- Node IDs are spaced by 4 (`0, 4, ..., 36`) so each node has enough SPM space for a degree-2 dim=1 input within its PE-local SPM.
- The first message starts at `state_base + E(1)`.
- The second message starts one 16-word operand beat later.

RTL compatibility note:
- Degree greater than 1 requires the belief message operand descriptor to request `degree * ceil(E(d)/16)` operand beats.
- `gbp_pe_compute_subsystem` now requests that count for `OST_BELIEF_MSG`.

Validation command:

```bash
make -C nocbp_verilator LEVEL=system TEST=mesh_small_gbp_10node VERILATOR_WARNINGS=none run
```
