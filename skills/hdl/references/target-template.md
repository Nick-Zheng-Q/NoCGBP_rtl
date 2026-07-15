# Change Target Template

Use this template to describe why the change exists and what success looks like. This is separate from the module spec.

## 1. Problem

- What user-visible or system-visible problem is being solved?
- What symptom, bug, limitation, or requested feature triggered this change?

Example:

```text
Backpressure from decode can cause the input path to lose one transfer during a one-cycle stall.
```

## 2. Goal

- What should be true after the change?
- What behavior should improve or become newly supported?

Example:

```text
The receive path must tolerate transient downstream stalls without dropping accepted transfers.
```

## 3. Scope

- Which modules or files are in scope?
- Which adjacent modules may need interface-aware review?
- What is explicitly out of scope?

Example:

```text
In scope: `rx_stage.sv` and its local testbench.
Review-only neighbors: `rx_frontend.sv`, `decode_stage.sv`.
Out of scope: packet format changes, arbitration, CSR behavior.
```

## 4. Constraints

- Throughput targets
- Latency budget
- Reset style or protocol compatibility
- Forbidden implementation choices

Example:

```text
Maintain one-transfer-per-cycle throughput in the no-stall case.
Allow at most one extra cycle of recovery latency.
Do not introduce `*`, `/`, or `%`.
Keep the existing active-low synchronous reset convention.
```

## 5. Validation Plan

- What will be linted?
- Which simulations or checks are required?
- What failures must be ruled out?

Example:

```text
Run `verilator --lint-only -Wall`.
Simulate pass-through, single-cycle stall, long stall, and stall-release behavior.
Confirm no transfer is lost or duplicated.
```

## 6. Acceptance Criteria

- What concrete outcomes define done?

Example:

```text
- Stalls do not drop accepted transfers.
- Existing interface naming remains unchanged.
- Verilator warnings are resolved or explicitly justified.
```

## Minimal Short Form

For small changes, condense the same structure:

```text
Problem:
Goal:
Scope:
Constraints:
Validation:
Acceptance criteria:
```
