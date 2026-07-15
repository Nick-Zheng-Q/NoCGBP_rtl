# HDL Language Style

Use this file for wording conventions in target notes, module specs, review comments, and verification notes. This is not the structural template. It standardizes how to describe clocks, resets, ports, latency, and timing behavior.

## Core Rule

- Keep wording explicit and operational.
- Prefer statements that can be checked in code or simulation.
- Use the same term consistently for the same event. Do not alternate between vague synonyms.

## Clock And Reset Wording

- Name the clock edge explicitly: "sampled on the rising edge of `clk`" or "updated on the falling edge of `clk`".
- State reset polarity and style explicitly: "active-low synchronous reset `rst_n`" or "active-high asynchronous reset `rst`".
- State reset effect in behavioral terms: "reset clears buffered-valid state" rather than "reset initializes logic".
- Distinguish reset assertion behavior from reset release behavior when both matter.

Preferred examples:

```text
State updates on the rising edge of `clk`.
`rst_n` is an active-low synchronous reset.
When reset is asserted, `out_valid` is cleared to `0`.
After reset release, the module accepts traffic on the next rising edge.
```

## Port Description Wording

For important ports, prefer a fixed description order:

1. Direction and width/type
2. Meaning
3. When sampled or driven
4. Idle/reset behavior if relevant

Preferred example:

```text
`in_data`: input, 32 bits. Payload associated with `in_valid`. Sample only when `in_valid && in_ready`.
```

Avoid vague descriptions like:

```text
`in_data`: data input.
```

## Ready/Valid And Handshake Wording

- Define completion explicitly: "a transfer completes when `valid && ready`".
- Say whether payload must remain stable while `valid` is asserted and transfer has not completed.
- Say whether `ready` or `valid` is registered or combinational when that matters.
- Call out forbidden combinational dependencies directly.

Preferred examples:

```text
A transfer completes on any cycle where `in_valid && in_ready` is `1`.
`in_data` must remain stable while `in_valid` is asserted and the transfer has not completed.
`out_valid` is registered.
`in_ready` must not depend combinationally on downstream `out_ready` if that would create a loop.
```

## Latency Wording

- State latency in cycles, from a named event to a named observable result.
- Distinguish best-case, nominal, and worst-case latency when relevant.
- Say explicitly whether latency may vary with stalls or backpressure.

Preferred examples:

```text
In the no-stall case, accepted input data appears at the output in 1 cycle.
Latency may increase under downstream backpressure.
This change may add at most one recovery cycle after stall release.
```

## Timing Note Wording

- Use short textual timing notes instead of loose prose.
- Describe event order clearly: accept, buffer, present, consume, clear.
- Mention simultaneous events explicitly when they are legal or special.

Preferred examples:

```text
If input and output handshakes occur in the same cycle, the buffer remains empty.
If a transfer is accepted while downstream is stalled, store exactly one buffered item.
Clear buffered-valid only after the buffered transfer completes.
```

## Review Comment Wording

- Tie each finding to a concrete rule, not a vague preference.
- Prefer "This spec says X, but the code does Y" over "This looks wrong".
- Name the exact signal, cycle relationship, or handshake condition involved.

Preferred examples:

```text
The spec says `out_valid` is registered, but this implementation drives it combinationally from `in_valid`.
The target allows no added latency in the pass-through case, but this pipeline inserts one unconditional cycle.
```

## Avoid

- "handles data somehow"
- "works after reset"
- "low latency" without cycle counts
- "normal handshake"
- "timing should be okay"
