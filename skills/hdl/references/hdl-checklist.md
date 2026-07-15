# HDL Checklist

Use this file when the request is review-heavy, bug-hunting, or under-specified in a Verilog/SystemVerilog codebase.

## Top-Down Process

- Confirm there is a short target note before editing RTL.
- Confirm there is a separate module/interface spec for the affected blocks before editing RTL.
- Prefer the standard structures in `references/target-template.md` and `references/spec-template.md` so docs are comparable across tasks.
- Prefer the wording rules in `references/language-style.md` so clocks, resets, latency, and handshake descriptions stay consistent across specs.
- Pull in `references/interface-guidance.md` when the change depends on transfer rules or visible protocol semantics.
- Pull in `references/microarchitecture-guidance.md` when the change depends on pipeline structure, buffering, arbitration, or FSM decomposition.
- Pull in `references/verification-templates.md` when the task needs a nontrivial Verilator harness, scoreboard, or DPI-C boundary.
- If the behavior is still ambiguous, resolve that ambiguity in writing before changing the module.
- Review code changes against the stated intent, not just against local syntax or style.
- Reject target notes that say only "fix the bug" or "add feature X" without defining scope or success criteria.
- Reject specs that do not describe module purpose, port purpose, reset rules, or key timing behavior.

## RTL Review

- Check that the implementation matches the target note rather than silently narrowing or expanding scope.
- Check that the implementation matches the module spec, especially module role boundaries and port semantics.
- Check that any latency, buffering, or pipeline change was explicitly allowed by the spec.
- Check that port descriptions and timing statements use consistent language for sampling edge, reset behavior, handshake completion, and latency.
- Confirm every port width and signedness matches upstream and downstream use.
- Check that sequential logic uses nonblocking assignment and combinational logic has full assignment coverage.
- Look for latch inference from missing defaults or incomplete `case`/`if` trees.
- Re-check reset values, reset release behavior, and reset-domain assumptions.
- Verify FSM encoding, default branch behavior, and illegal-state recovery.
- Check counters, timers, and address generators for fencepost and rollover mistakes.
- Inspect valid/ready or request/ack protocols for dropped, duplicated, or stale transfers.
- Check protocol details against `references/interface-guidance.md` instead of relying on ad hoc local interpretations.
- Call out mixed clock domains, derived clocks, or unsynchronized crossings.
- Verify memories, arrays, and initialization code are compatible with the intended Verilog/SystemVerilog flow.
- Question uses of `*`, `/`, and `%` in synthesizable logic unless they are clearly required by the design intent.
- Prefer shifts, adds, subtracts, threshold compares, small lookup tables, and pipelined arithmetic when they meet the requirement.
- Check that expensive arithmetic is staged appropriately instead of being buried in a single long combinational path.
- Prefer structurally simple dataflow over deeply nested conditionals when the same behavior can be expressed as smaller blocks.
- Check buffering, arbitration, and pipeline choices against `references/microarchitecture-guidance.md` instead of treating them as style-only decisions.

## Testbench Review

- Ensure clock and reset generation is explicit and stable.
- Prefer self-checking scoreboards, assertions, or expected-value comparisons over manual waveform inspection.
- Cover reset, idle, nominal traffic, boundary conditions, and at least one malformed or stress case.
- Make latency expectations explicit when outputs are pipelined.
- Avoid nondeterministic timing races in the testbench itself.
- If a C++ golden model is used, check that it represents intended behavior rather than copying the RTL structure line by line.
- If DPI-C is used, check that the boundary is stable and meaningful: transactions, decoded operations, packets, or reference computations, not fragile internal toggles.
- Check that comparison points are aligned to the spec, especially around reset, stalls, backpressure, and variable latency.
- Check that harness structure, scoreboard ownership, and mismatch messages follow `references/verification-templates.md`.

## Debugging Synthesis Or Lint Failures

- Reduce the failure to the smallest elaboratable unit before editing broadly.
- Check for undeclared nets, implicit widths, duplicate drivers, unsupported syntax, and accidental Verilog/SystemVerilog dialect mismatches first.
- Distinguish parse errors, elaboration errors, lint warnings, and simulation failures; they require different fixes.
- When a warning is intentional, document why before suppressing it.

## Verilator Triage

- Start with `verilator --lint-only -Wall` on the smallest failing file set.
- Treat width warnings, unused-signal warnings, and combinational loop warnings as design feedback unless the repo has a documented reason to waive them.
- Re-check generated warnings after each fix instead of suppressing several at once.
- If simulation is needed, prefer a simple Verilator build that keeps the changed module and testbench close together.
- If verification complexity grows, prefer a C++ harness with a golden model or scoreboard over encoding all checking logic directly in RTL testbench glue.
- Use DPI-C when it simplifies model reuse or reference computation, but keep the API narrow and spec-driven.
- If Verilator is not installed locally, report that validation could not be executed. Do not recommend a different simulator as fallback inside this skill.

```bash
verilator --lint-only -Wall path/to/file.sv
verilator --binary --sv path/to/tb.sv path/to/design.sv
./obj_dir/Vtb
```

## Common Failure Patterns

- Width mismatch masked by implicit truncation or extension
- Signed versus unsigned comparison producing unexpected behavior
- Blocking assignment in clocked logic causing simulation-only behavior
- Multiplier, divider, or modulus logic inferred accidentally from a convenient expression
- Golden model duplicates the same bug because it mirrors the RTL microarchitecture instead of the spec
- DPI-C boundary tied to internal signals instead of stable interface events
- Missing default assignment causing latch inference
- Reset not covering all state-holding elements
- Handshake logic allowing combinational loops or lost transfers
- Unused-signal warnings hiding dead logic or stale interfaces
- `case` statements missing a legal branch or default recovery path
- Testbench sampling on the wrong edge or before outputs settle
