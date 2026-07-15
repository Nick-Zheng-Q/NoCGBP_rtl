# Microarchitecture Guidance

Use this guide when the main risk is how the behavior is implemented: control decomposition, buffering, arbitration, datapath staging, or timing closure pressure.

## FSM Structure

Prefer FSMs that separate:

- state register
- next-state logic
- output decode

Required rules:

- define reset state explicitly
- define legal transitions explicitly
- define default or illegal-state recovery behavior explicitly

Prefer enumerated state roles in the spec and comments, not opaque symbolic names with hidden meaning.

Anti-patterns:

- one block mixing state register, next-state logic, and outputs without defaults
- transitions that depend on implied latch behavior
- output behavior that is only inferable from nested conditions

## Datapath / Control Separation

Use separate conceptual blocks when one part decides "what happens next" and another carries or transforms data.

Prefer:

- control selects
- datapath registers
- narrow handshake/control conditions

Avoid:

- long arithmetic expressions mixed into branch-heavy control
- repeating the same enable conditions in several always blocks

## Pipeline Staging

Use when arithmetic depth, fanout, or protocol timing demands more than one cycle.

Required rules:

- name the stage boundaries
- state whether latency is fixed or stall-dependent
- define which signals advance together
- define what happens on bubbles, flushes, and stalls

Anti-patterns:

- hidden extra cycles introduced by convenience registers
- stage-valid bits not aligned with payload/control fields
- timing closure depending on undocumented combinational bypass

## Buffers And Skid Buffers

Use explicit buffering when backpressure must be absorbed without losing throughput or when timing isolation is needed.

Required rules:

- define capacity in beats or entries
- define pass-through versus registered behavior
- define same-cycle push/pop behavior
- define what happens on full and empty boundaries

Prefer a small explicit buffer over ad hoc holding registers with duplicated conditions.

## Arbitration

Use when several requesters contend for one sink or shared resource.

Required rules:

- define priority policy: fixed, round-robin, age-based, or other
- define fairness expectations
- define whether grants are combinational or registered
- define behavior when the granted requester stalls

Anti-patterns:

- priority policy implied by `if` ordering but never documented
- fairness requirements assumed but not implemented

## Counters And Timers

Required rules:

- define start condition, terminal condition, and rollover behavior
- define inclusive versus exclusive comparisons explicitly
- define reset value and reload value explicitly

Anti-patterns:

- counter terminal compare off by one
- width chosen by convenience instead of range
- timer behavior tied to unstated latency assumptions

## Submodule Split Guidance

Split into a helper block or submodule when:

- a protocol boundary deserves its own contract
- buffering or arbitration logic is reusable or independently risky
- datapath logic and control logic would otherwise become entangled

Keep local when:

- the logic is tiny and tightly coupled
- splitting would create interface noise without clarifying behavior

## Review Heuristics

- Ask whether the implementation shape makes the intended latency obvious.
- Ask whether backpressure, stalls, and bubbles are first-class concepts or hidden side effects.
- Ask whether the datapath can be verified independently of the control.
- Ask whether the microarchitecture added complexity not justified by the target note.

## Prefer Explicit Tradeoffs

Good:

```text
Insert one pipeline stage after multiply-accumulate to meet timing; this adds one cycle of fixed latency.
```

Bad:

```text
Pipeline the block a bit for timing.
```
