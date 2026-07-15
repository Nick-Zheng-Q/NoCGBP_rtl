# Verification Templates

Use this guide when Verilator verification needs a repeatable harness shape rather than ad hoc checks.

## Default Layout

Use a compact split like this unless the repo already defines a different layout:

```text
tb/
  tb_top.sv              # optional SV wrapper or stimulus shell
sim/
  main.cpp               # Verilator harness entrypoint
  scoreboard.cpp         # transaction compare or queue logic
  golden_model.cpp       # optional C++ reference model
  dpi_ref.cpp            # optional DPI-C bridge
```

Keep ownership clear:

- `tb_top.sv` handles clocks, resets, and DUT-facing glue
- `main.cpp` drives time, reset, and top-level scenario sequencing
- `scoreboard.cpp` owns comparisons and failure reporting
- `golden_model.cpp` owns expected behavior
- `dpi_ref.cpp` owns a narrow DPI-C boundary when needed

## Template 1: Verilator-Only Self-Checking Harness

Use when the expected behavior is simple enough to express directly in the harness.

Pattern:

```text
1. Reset DUT
2. Drive one scenario at a time
3. Capture visible DUT outputs at handshake or response boundaries
4. Compare against expected values in the harness
5. Fail immediately with a message tied to the target/spec wording
```

Preferred mismatch format:

```text
Mismatch: output transaction 5 violated spec rule "accepted input appears after 1 cycle in no-stall mode"; expected=0x12 actual=0x10
```

## Template 2: DPI-C Reference Function

Use when a pure function or small software oracle is more natural in C/C++ than in SystemVerilog.

Recommended shape:

```text
SystemVerilog:
- import one narrow DPI-C function
- call it with semantic fields only

C/C++:
- expose one small pure function or explicit state object
- return only architecturally visible results
```

Avoid:

- passing internal pipeline stage state
- exploding the API into many helper calls that mirror the RTL decomposition

## Template 3: C++ Golden Model + Scoreboard

Use when transactions, packets, or variable-latency responses need queued comparison.

Pattern:

```text
1. On accepted DUT input, convert visible fields into a semantic transaction.
2. Feed that transaction into the C++ golden model.
3. Push expected output into a queue.
4. On DUT output completion, pop the next expected output and compare.
5. Report mismatches with transaction index, rule name, and visible field values.
```

Preferred scoreboard state:

- monotonic transaction index
- queue of expected outputs
- explicit reset/flush hook
- helper for formatted mismatch messages

## Template 4: Variable-Latency Compare

Use when latency can vary because of stalls, backpressure, or pipeline occupancy.

Rules:

- compare at completion boundaries, not at fixed cycle offsets
- keep latency checks separate from functional checks unless exact timing is required
- if latency is bounded by spec, record acceptance cycle and completion cycle separately

Good message:

```text
Latency violation: transaction 8 completed in 5 cycles, spec allows at most 3 cycles after accept.
```

## Template 5: Review Output Format

When reviewing an existing harness, structure findings around:

- boundary choice
- oracle quality
- scoreboard alignment
- reset/stall/flush handling
- mismatch message usefulness

Good finding:

```text
The scoreboard compares internal stage registers rather than output transactions, so it will break on legal pipeline retiming and does not match the spec boundary.
```

## Minimum Acceptance Cases

For most blocks, cover at least:

- reset then idle
- one nominal transfer
- a boundary or corner value
- backpressure or stall if the interface supports it
- one malformed or unexpected case if behavior is defined

## Template Selection

- Use Template 1 for simple control logic or fixed outputs.
- Use Template 2 for pure reference computations.
- Use Template 3 for packet, queue, arithmetic, or protocol-heavy behavior.
- Use Template 4 when latency varies.
- Use Template 5 when the task is harness review rather than new implementation.
