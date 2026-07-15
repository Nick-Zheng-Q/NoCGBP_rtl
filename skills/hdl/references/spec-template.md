# Module Spec Template

Use this template to describe the affected modules and interfaces before editing Verilog or SystemVerilog. This is not the change target. This document is the source of truth for module responsibility, port meaning, and key timing behavior. For wording conventions, use `references/language-style.md`; keep this template focused on structure and content.

## 1. Module Summary

- Module name
- One-sentence purpose
- Upstream and downstream context

Example:

```text
Module: `rx_stage`
Purpose: Accept input flits on a ready/valid interface and present a registered output toward decode.
Context: Upstream producer is `rx_frontend`; downstream consumer is `decode_stage`.
```

## 2. Responsibilities

- What this module must do
- What this module must not do
- Which functions belong to neighboring modules instead

Example:

```text
- Accept one input transfer per cycle when not stalled.
- Buffer at most one pending transfer during downstream backpressure.
- Do not decode packet type or modify payload contents.
```

## 3. Ports And Parameters

For every important port and parameter, document:

- Direction
- Width or type
- Meaning
- When it is sampled or driven
- Any reset value or idle requirement

Example:

```text
`clk`:
- input, 1 bit
- Rising-edge clock for all sequential state

`rst_n`:
- input, 1 bit
- Active-low synchronous reset
- Clears internal valid state

`in_valid`:
- input, 1 bit
- Producer indicates input payload is available

`in_ready`:
- output, 1 bit
- Module can accept `in_data` on this cycle

`in_data`:
- input, 32 bits
- Payload associated with `in_valid`
- Must be captured only on `in_valid && in_ready`
```

## 4. Timing And Handshake Rules

- Reset behavior
- Ready/valid or req/ack protocol rules
- Registered vs combinational outputs
- Allowed latency
- Backpressure or stall behavior
- Any forbidden timing patterns

State the project-specific rules here, but use the shared phrasing conventions from `references/language-style.md`.

Example:

```text
- `out_valid` is registered.
- `in_ready` may deassert combinationally based on internal buffer-full state, but must not depend combinationally on downstream `out_ready` in a way that creates a loop.
- Accepted input data appears at the output in the same cycle when bypassing, otherwise after stall recovery.
- Reset clears pending buffered data.
```

## 5. Corner Cases

- Reset entry and reset release
- Full/empty transitions
- Simultaneous input/output handshakes
- Stall, flush, drop, or replay conditions
- Width, signedness, saturation, or overflow behavior if arithmetic exists

## 6. Verification Hooks

- Which assertions or invariants matter
- Which waveforms or internal states are useful during debug
- Which interface guarantees must be exercised in simulation

Example:

```text
- Assert buffered-valid implies buffer contents are stable until consumed.
- Exercise pass-through, one-cycle stall, long stall, and stall-release transitions.
- Verify no duplicate or dropped transfers.
```

## Minimal Short Form

For small changes, condense the same structure:

```text
Module summary:
Responsibilities:
Ports/parameters:
Timing/handshake rules:
Corner cases:
Verification hooks:
```
