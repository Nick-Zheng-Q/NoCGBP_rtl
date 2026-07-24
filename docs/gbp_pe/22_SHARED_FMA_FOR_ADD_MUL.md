# Use the Existing Per-PE FMA Lanes for GBP Add and Multiply Operations

## Change target

The current PE contains nine shared FP32 FMA pipelines, but the common GBP
core also instantiates separate add/subtract and multiply pipelines in the
cavity builder, packed accumulator, belief result builder, and LDLT solver.
The complete 4x4 BA simulation shows that these operations overlap with the
existing FMA workload, but demand exceeds nine lanes in fewer than 0.6% of
PE-cycles in the measured Regions.

This change removes those separate add/subtract and multiply pipelines from
the production `gbp_pe` configuration. Their operations are expressed as FMA
operations and sent to the existing per-PE FMA fabric:

```text
add: a + b = 1.0 * a + b
sub: a - b = a - 1.0 * b
mul: a * b = a * b + 0.0
```

The existing common-core FMA requests keep highest priority. Converted
add/multiply requests use unclaimed physical lanes next. BA frontend requests
use the remaining lanes. Converted requests may therefore stall when all nine
lanes are occupied.

The first 500 MHz synthesis pass found two long paths in this fabric:

1. BA request `valid` passed through the nested request/lane scan and returned
   as `ready` in the same cycle.
2. Common-core request generation, request selection, HardFloat input
   conversion, and the first FMA pipeline stage were all in one register-to-
   register path.

The request allocation is therefore expressed with request prefix counts
instead of repeatedly scanning an expanding used-request mask. The selected
operation and its owner/tag are registered before entering `fp32_fma_pipe`.
This adds one fixed cycle to every shared-FMA response while retaining one
accepted operation per physical lane per cycle.

Success requires:

1. No separate `bsg_fpu_add_sub` or `bsg_fpu_mul` instances remain in the
   production common GBP core when external shared arithmetic is enabled.
2. Existing unit tests remain functionally correct.
3. The 16-PE 4x4 BA test completes the persistent Region sequence
   `0 -> 1 -> 2 -> 0`.
4. The measured Region cycle increase is reported rather than assumed.
5. A request accepted on a shared FMA lane produces exactly one response with
   the original owner, logical lane, and BA tag after the added pipeline stage.
6. The shared fabric no longer contains the nested lane-by-request used-mask
   scan reported on the 500 MHz critical path.

Special FP32 encodings are not bit-identical between the old BSG add/multiply
units and the HardFloat FMA pipeline. Normal finite random operands were
bit-identical in the existing equivalence test. The full BA regression must
continue to reject non-finite published messages.

## Module and interface specification

### `gbp_shared_fp_fabric`

The fabric accepts three classes of FMA requests:

1. Existing common-core requests, with fixed physical-lane priority.
2. Up to eight converted add/multiply requests, selected into unclaimed
   physical lanes.
3. Existing BA requests, selected into lanes left by the first two classes.

A converted request transfers when its valid bit and returned ready bit are
both high. The fabric registers the selected operation before the FMA, then
records the logical converted-request lane through the two FMA valid stages
and returns a one-cycle response pulse to that logical lane. At most one
physical lane may select a given converted-request lane in a cycle.

Reset prevents all converted-request transfers and clears response ownership.

Request priority remains:

```text
fixed physical-lane common-core request
then eligible converted requests in increasing request index
then BA requests in increasing request index
```

For every physical lane not occupied by a common-core request, the fabric
uses that lane's free-lane rank to select the request with the same prefix
rank. `aux_fma_ready_o` retains its existing capacity-based behavior.
`ba_fma_ready_o` is high only for a valid BA request selected in the current
cycle. A transfer completes when `valid && ready` is high.

### Fixed-latency common-core users

`schur_update_unit` and the forward-solve owner tracking in
`ldlt_solve_core` keep local tags rather than using the BA tag return path.
When external shared arithmetic is enabled, those tags include the new
fabric input-register cycle. The Schur unit uses four rotating contexts per
lane so a context is not revisited before its previous result is available.
Standalone local-FMA configurations retain their original two-cycle tag
tracking and three rotating contexts.

### `gbp_compute_core`

The core exposes eight converted-operation request lanes and eight matching
response lanes. Cavity, accumulator, belief-result, and LDLT operations are
mutually exclusive for the current single-issue core, so they reuse these
logical lanes:

```text
lanes 0..7: cavity or packed-accumulator add/subtract
lane 0:     belief-result subtract, multiply, or add
lanes 0..6: LDLT vector add/multiply
lane 0:     LDLT scalar add/multiply
```

The core presents the fabric ready signals to every client, because the
vector clients check ready before asserting valid. Request operands are
selected from the one client that is issuing a valid request. Responses are
also presented to every client; only the active client is in a response-wait
state and consumes them. A client must hold its request and operands stable
until accepted. The client must not change phase until every accepted
response has returned.

### Leaf arithmetic clients

`cavity_builder`, `packed_accumulator`, `belief_result_builder`, and
`ldlt_solve_core` retain their local arithmetic implementation when
`EXTERNAL_SHARED_ARITH_P=0`, so standalone tests can compare both
configurations. When it is one, they do not instantiate local add/subtract or
multiply pipelines and instead use the converted-operation interface.

The converted response has no output backpressure. Existing client state and
tag tracking must be ready to consume every returned response pulse.

## Bottom-up synthesis boundary

The PE is synthesized using these reusable subsystem designs:

1. `gbp_pe_compute_subsystem`
2. `gbp_pe_fetch_subsystem`
3. `gbp_pe_control_subsystem`
4. `gbp_pe_memory_subsystem`

Each subsystem is compiled once with `compile_ultra` at a 2.0 ns clock period
and `set_max_transition 0.50`. The PE run reads all four mapped DDC files,
marks those mapped subsystem designs `dont_touch`, and compiles only the
remaining PE integration logic. The 4x4 run then reads the mapped PE DDC and
compiles the mesh-level logic.
