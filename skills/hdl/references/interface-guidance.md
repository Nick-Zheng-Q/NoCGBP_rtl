# Interface Guidance

Use this guide when the main risk is protocol meaning rather than local arithmetic or control logic. The goal is to make transfer completion, signal stability, backpressure, and visible timing rules explicit.

## Ready/Valid

Use when both sides may apply flow control and data is transferred in beats or packets.

Required rules:

- A transfer completes only on cycles where `valid && ready` is `1`.
- Payload and sideband fields must remain stable while `valid` is asserted and the transfer has not completed, unless the spec explicitly allows otherwise.
- Define whether `ready` and `valid` are combinational or registered when that affects latency or loop risk.
- State whether zero-latency bypass is allowed.
- State reset and idle values for `valid` and any packet boundary flags.

Common failure modes:

- combinational loops between upstream `valid` and downstream `ready`
- payload changing while a stalled transfer is pending
- packet boundary flags drifting relative to data
- implicit assumptions about same-cycle bypass that the spec never granted

Do not use ready/valid guidance to describe one-shot control pulses or CSR-style accesses unless the interface is actually stream-like.

## Req/Ack

Use when the protocol is command/response or pulse-based rather than continuous streaming.

Required rules:

- Define whether `ack` means request acceptance, request completion, or response availability.
- Define whether requests may stay asserted across stalls or retries.
- Define whether multiple outstanding requests are legal.
- State whether request fields must remain stable until `ack`.

Common failure modes:

- conflating accept and complete events
- request side changing while `ack` is pending
- implicit one-request-at-a-time assumption when the interface permits pipelining

## FIFO-Style Enqueue/Dequeue

Use for queue boundaries where occupancy and full/empty behavior matter more than generic stream wording.

Required rules:

- Define enqueue completion and dequeue completion explicitly.
- State whether simultaneous enqueue and dequeue is legal.
- Define full, empty, almost-full, or almost-empty semantics if such signals exist.
- State reset occupancy and any required ordering guarantees.

Common failure modes:

- fencepost bugs on occupancy count
- incorrect same-cycle enqueue/dequeue handling
- full or empty flags lagging the actual storage state

## Memory-Like Request/Response

Use for address/data/enable style interfaces, including single-port or pipelined request paths.

Required rules:

- Define request acceptance event.
- Define read latency and whether it is fixed or variable.
- Define write visibility timing.
- Define byte-enable, mask, alignment, and illegal-address behavior when relevant.
- State whether responses are ordered and whether multiple requests may be in flight.

Common failure modes:

- underspecified read latency
- assuming writes are visible too early
- failing to say what happens on masked or misaligned accesses

## CSR / Register Interfaces

Use for low-bandwidth configuration and status paths.

Required rules:

- Define read side effects and write side effects explicitly.
- Define reset value for every externally meaningful register field.
- Define whether writes take effect immediately or on a later clock boundary.
- Define what happens on illegal addresses or unsupported accesses.

Common failure modes:

- status bits clearing unexpectedly on read
- silent mismatch between documented reset values and RTL reset logic
- ambiguous precedence when hardware updates and software writes happen together

## Interface Review Heuristics

- Ask what event means "the transfer happened".
- Ask which signals must remain stable until that event.
- Ask whether backpressure can delay, reorder, or merge visible behavior.
- Ask whether latency is constant, bounded, or variable.
- Ask whether reset produces a valid idle interface on the first cycle after release.

## Prefer Explicit Statements

Good:

```text
A write request is accepted on `req_valid && req_ready`.
Accepted write data becomes architecturally visible after one rising edge of `clk`.
```

Bad:

```text
Writes happen when the interface is active.
```
