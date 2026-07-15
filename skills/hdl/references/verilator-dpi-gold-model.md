# Verilator DPI-C And C++ Golden Model Guide

Use this guide when Verilator-based verification needs more than a small RTL testbench. The goal is to keep the checker closer to the spec than to the RTL implementation.

## When To Use This Approach

Prefer DPI-C plus a C++ golden model when:

- The logic is algorithmic or arithmetic-heavy
- Packet or transaction behavior is easier to express in software than in RTL testbench code
- A reference model already exists in C or C++
- You need a reusable scoreboard or oracle across several related test cases
- The RTL latency may vary, but the functional result is still easy to compare at transaction boundaries

Avoid this approach when:

- A tiny self-checking Verilator testbench is already enough
- The behavior is trivial and the golden model would be more work than the RTL
- The checker would end up duplicating the exact same pipeline stages and bugs as the RTL

## Architecture

Keep the harness split into three roles:

1. RTL under Verilator
2. C++ golden model that computes expected behavior from the spec
3. Comparator or scoreboard that aligns DUT outputs with expected transactions

The comparator should operate on externally meaningful events:

- accepted requests
- produced responses
- packet boundaries
- status or error outputs

Do not drive checking directly from internal helper signals unless the spec explicitly exposes them.

## DPI-C Boundary Rules

- Keep the DPI-C API narrow and stable.
- Pass decoded semantic inputs, not arbitrary bundles of internal state.
- Use DPI-C for reference computation, packet transforms, encoders/decoders, or stimulus helpers.
- Avoid turning DPI-C into a mirror of every internal pipeline stage.

Preferred examples:

```text
- Call a C++ reference function with opcode, operands, and mode bits to compute the expected result.
- Push accepted packet fields into a C++ scoreboard and compare when the DUT emits an output packet.
```

Avoid:

```text
- Calling C++ once per internal stage just to reproduce the same RTL decomposition.
- Comparing unstable intermediate signals that are not part of the interface contract.
```

## Golden Model Rules

- Implement the model from the target note and module spec, not from the RTL.
- Keep it more abstract than the DUT.
- Prefer pure functions or small explicit state machines over tightly coupled procedural code.
- Model only architecturally visible state unless internal behavior is itself part of the requirement.
- Document any intentional mismatch in timing abstraction.

Good golden models:

- compute the same externally visible results
- tolerate different internal scheduling
- remain readable enough to audit against the spec

Bad golden models:

- copy the RTL line by line into C++
- depend on the same hidden assumptions as the DUT
- require cycle-accurate internal matching when the spec only requires transaction-level correctness

## Comparison Strategy

Choose one of these shapes based on the spec:

- Cycle-accurate compare: only when the spec requires exact per-cycle behavior
- Transaction-level compare: default for ready/valid, packets, requests/responses, queues, and arithmetic units with variable latency
- Event-driven compare: good for interrupts, flags, completion notifications, and error reports

For variable-latency designs:

- queue expected outputs when input transactions are accepted
- pop and compare when DUT output transactions complete
- make reset and flush behavior explicit in the scoreboard

## What To Check

- Reset behavior and post-reset warmup
- Nominal transactions
- Boundary values
- Backpressure or stalls
- Error handling or invalid inputs when defined
- Ordering guarantees
- Latency constraints only if they are part of the spec

## Review Heuristics

- Ask whether the golden model could carry the same bug as the DUT.
- Ask whether the DPI-C boundary is tied to the interface contract or to implementation accidents.
- Ask whether comparisons happen at the right semantic boundary.
- Ask whether reset, stall, and variable-latency behavior are covered explicitly.

## Minimal Pattern

For many tasks, this minimal pattern is enough:

```text
1. Accept input transaction in the Verilator harness.
2. Send semantic fields to a C++ golden model.
3. Store expected output in a queue.
4. When DUT output handshake completes, compare against the queued expected result.
5. Fail immediately on mismatch with a spec-oriented message.
```
