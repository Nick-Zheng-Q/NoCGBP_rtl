---
name: hdl
description: Implement, review, debug, and validate Verilog and SystemVerilog code for practical RTL workflows. Use when Codex needs to create or modify RTL modules, write or fix testbenches, review reset- or handshake-sensitive logic, debug Verilator warnings or failures, explain existing Verilog/SystemVerilog code, or work with nearby hardware design files such as simple constraints and package files.
---

# HDL

## Overview

Use this skill for practical Verilog and SystemVerilog engineering work: reading an existing design, implementing or repairing RTL, building a testbench, and validating the result with Verilator when available.

Assume the request may target simulation-only code, synthesizable RTL, or a mixed review/debug flow. Establish which one applies before editing.

## Workflow

### 1. Work top-down and maintain two documents before changing RTL

Before modifying RTL, maintain two short documents unless equivalent sources already exist in the repo:

- A target note: why this change exists, what behavior should change, what is in scope, and how success will be judged
- A module spec: what each affected module does, what each important port means, and which timing rules or interface constraints must hold

Use the templates in [`references/target-template.md`](./references/target-template.md) and [`references/spec-template.md`](./references/spec-template.md) instead of inventing a new structure each time.
Use [`references/language-style.md`](./references/language-style.md) for how to phrase clock/reset behavior, ready/valid semantics, latency, and timing notes. Do not overload the spec template with global wording rules.

If the repo already has an issue, design note, block spec, or interface documentation, summarize and tighten those sources instead of creating parallel documents. Do not start changing RTL until both the change target and the module/interface spec are concrete enough to review against.

The implementation should not need to guess:

- Why the change is needed
- Which modules are affected
- What each affected module is responsible for
- What each externally relevant port means
- Which latency, handshake, reset, or backpressure rules are mandatory
- Which cases must be covered in verification

### 2. Classify the request

Determine all of the following before changing code:

- Language: Verilog or SystemVerilog
- Intent: synthesizable RTL, testbench, assertions, or explanation/review/debug
- Integration point: standalone module, package, top-level wrapper, or existing project
- Validation target: Verilator lint only, or lint plus a simple Verilator simulation flow

If the request does not state clocking, reset style, interface timing, or parameter expectations, infer them from nearby files before introducing new conventions.

Route yourself to the right reference before writing code:

- Interface-heavy task: read [`references/interface-guidance.md`](./references/interface-guidance.md)
- Control-heavy or datapath-heavy task: read [`references/microarchitecture-guidance.md`](./references/microarchitecture-guidance.md)
- Verification-heavy task: read [`references/verification-templates.md`](./references/verification-templates.md) and [`references/verilator-dpi-gold-model.md`](./references/verilator-dpi-gold-model.md)
- Review-heavy task: use [`references/hdl-checklist.md`](./references/hdl-checklist.md) plus the most relevant interface or microarchitecture guide

### 3. Read the design before editing

Inspect existing modules, packages, and testbenches first. Build a compact mental model of:

- Clock and reset domains
- Port directions, widths, signedness, and parameterization
- Handshake protocol or transaction framing
- State machines, counters, FIFOs, RAM interfaces, and CDC boundaries
- Expected observable behavior in the current tests

When the codebase is nontrivial, read the top-level integration and the nearest testbench before editing leaf modules.

### 4. Implement with conservative RTL rules

Prefer boring, explicit, synthesizable code over clever compactness.

- Keep combinational and sequential logic clearly separated.
- Use nonblocking assignments for clocked logic and blocking assignments for combinational logic.
- Give combinational outputs and next-state logic safe defaults to avoid inferred latches.
- Be explicit about bit widths, casts, signedness, and concatenation ordering.
- Preserve parameterization; do not hardcode widths that are already derived from parameters.
- Avoid simulation-only constructs in synthesizable paths unless the user explicitly asks for them.
- Keep reset behavior consistent with the surrounding design. Do not switch async/sync reset style casually.
- When modifying an FSM, verify reset state, legal transitions, and default recovery behavior.
- When touching counters or address logic, re-check terminal conditions and off-by-one behavior.
- Prefer top-down decomposition: define the interface and behavior first, then split complex logic into smaller stages or helper blocks instead of writing one monolithic always block.
- Avoid multiplication and division in synthesizable RTL unless they are already part of the design intent or clearly acceptable for the target. Prefer shifts, adds, subtracts, compares, lookup tables, counters, and explicit pipelining when they satisfy the requirement.
- Treat `%` with the same suspicion as division; only use it when the behavior is required and the implementation cost is acceptable.
- If arithmetic is expensive or timing-sensitive, prefer staged datapaths and explicit latency over large one-cycle combinational expressions.
- Prefer power-of-two sizing and alignment when it simplifies address math, buffering, or throughput accounting.

Flag uncertainty instead of guessing on CDC strategy, RAM inference style, multi-cycle timing intent, or external protocol timing.

### 5. Build verification alongside the RTL

For new logic or bug fixes, prefer self-checking verification.

- Reuse existing testbench structure and naming if present.
- Drive realistic clock and reset sequencing.
- Cover nominal behavior, reset behavior, boundary values, and at least one failure path.
- Add assertions when they clarify protocol, latency, or one-hot/state invariants.
- Keep testbenches deterministic unless randomized stimulus already exists in the project.
- Keep the verification harness simple enough to work with a straightforward Verilator flow unless the repo already has a richer setup.
- Prefer the concrete harness shapes and message formats in [`references/verification-templates.md`](./references/verification-templates.md) instead of improvising a new verification layout for every task.
- When behavior is algorithmic, arithmetic-heavy, packet-oriented, or easy to express at transaction level, prefer a C++ golden model plus a Verilator harness over RTL-only expected-value code.
- Use DPI-C when the cleanest oracle or stimulus source already lives naturally in C/C++, or when sharing a reference model between simulation components is simpler than duplicating logic in SystemVerilog.
- Keep the golden model more abstract than the RTL. It should model intended behavior, not reproduce the same microarchitecture or state decomposition.
- Compare at stable transaction boundaries: accepted input transactions, produced outputs, error flags, or packet-level results. Do not overfit the checker to internal implementation details unless the spec explicitly requires cycle-accurate matching.

If the task needs stronger Verilator-based verification, read [`references/verilator-dpi-gold-model.md`](./references/verilator-dpi-gold-model.md) before choosing the harness shape.

If the request is review-only, read [`references/hdl-checklist.md`](./references/hdl-checklist.md) and use it to structure findings.

### 6. Validate in this order

Prefer Verilator-based validation. Probe the environment rather than assuming the tool exists.

Recommended order:

1. Fast syntax or lint pass
2. Simulation of the changed behavior when a simple Verilator testbench flow is practical
3. DPI-C plus C++ golden-model comparison when the behavior benefits from a software oracle

Typical commands:

```bash
verilator --lint-only -Wall path/to/file.sv
verilator --binary --sv path/to/tb.sv path/to/design.sv
./obj_dir/Vtb
```

If a repo already contains a Verilator plus C++ harness, extend that flow instead of inventing a second verification style.

Prefer existing project scripts, Makefiles, or documented flows only when they are already Verilator-based. If Verilator is unavailable, state that validation could not be run rather than substituting a different toolchain.

### 7. Report like a hardware engineer

Summarize:

- The requirement note or design intent you implemented against
- What changed in functional terms
- What assumptions were required
- Which validation steps ran and what they covered
- What remains unverified, especially CDC behavior, timing intent, external interfaces, or unmodeled environment behavior

## Language Notes

- Use SystemVerilog features only if the surrounding codebase already uses them or the user asked for them.
- For legacy Verilog code, avoid introducing `logic`, `always_comb`, or interfaces unless the repo already depends on modern constructs.
- When writing target notes or specs, follow [`references/language-style.md`](./references/language-style.md) for consistent wording around clocks, resets, ports, handshake semantics, latency, and timing notes.

## Constraints And Adjacent Files

If the task involves `.sdc`, `.xdc`, package files, or simple build manifests:

- Keep timing constraints aligned with the actual generated clocks and I/O naming.
- Verify renamed ports against top-level instantiations and constraints.
- Call out any change that affects timing exceptions or pin mappings, but keep the main effort on the RTL and verification task at hand.

## References

- Read [`references/target-template.md`](./references/target-template.md) before writing or tightening the change target for RTL work.
- Read [`references/spec-template.md`](./references/spec-template.md) before writing or tightening the module/interface spec for RTL work.
- Read [`references/language-style.md`](./references/language-style.md) before standardizing wording for clocks, resets, port descriptions, latency, or timing notes.
- Read [`references/interface-guidance.md`](./references/interface-guidance.md) when the main risk is protocol semantics, transfer rules, backpressure, or register/bus behavior.
- Read [`references/microarchitecture-guidance.md`](./references/microarchitecture-guidance.md) when the main risk is FSM shape, buffering, arbitration, pipeline staging, or datapath/control decomposition.
- Read [`references/verification-templates.md`](./references/verification-templates.md) when planning a Verilator harness, scoreboard, DPI-C boundary, or mismatch-report format.
- Read [`references/hdl-checklist.md`](./references/hdl-checklist.md) when performing review, debugging a suspicious waveform or synthesis issue, or preparing a more thorough verification pass.
- Read [`references/verilator-dpi-gold-model.md`](./references/verilator-dpi-gold-model.md) when planning a DPI-C harness, a C++ golden model, or a transaction-level Verilator checker.
