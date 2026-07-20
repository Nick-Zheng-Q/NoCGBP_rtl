# BA RTL implementation contract

## 1. Directed command

A BA factor command is a normal `OP_MSG_F2V` request with `FACTOR_BA` and
explicit asymmetric dimensions. The PE command path must carry the BA type;
it must not infer BA from `state_words`.

```text
camera message:   target dim_i=6, eliminated dim_o=3, direction=0
landmark message: target dim_i=3, eliminated dim_o=6, direction=1
```

The core request has no solver selection. All message and belief solves use
the existing LDLT core with the existing diagonal-loading controls.

## 2. Shared observation record

SPM words 0..3 contain `fx/fy/cx/cy`. Words 4..5 contain the per-image
`reverse_keys` and `reverse_headers` word bases. Words 6..7 contain the steady
and initial effective core-damping coefficients. Reverse lookup reads words
4..5 before probing; it must not assume fixed section addresses.

The two directed nodes of one physical observation share one 72-word record.
Only their output slots are distinct:

```text
0..26   camera-target output/old message
27..35  landmark-target output/old message
36..37  pixel measurement
38      base variance
39      camera-target effective core-damping coefficient
40      landmark-target effective core-damping coefficient
41      iters_since_relin
42      linearization-valid flag and generation
43..51  camera6 + landmark3 linearization point
52..53  cached projection
54..71  cached row-major 2x9 Jacobian
```

The existing 16-word operand beat interface fetches an 80-word envelope. The
front end consumes only words 0..71 and discards the eight tail lanes; records
therefore retain a compact 72-word allocation stride.

The generated Region schedule sidecar classifies resident variables as `V`
(core, schedulable) or `H` (halo, read-only for this dwell). Both entries name a
valid variable header and participate in persistent-state restore/capture. Only
`V` entries are written into the PE variable bitmap. A factor may address or
fetch either class through the normal adjacency and reverse-index paths.

The camera-target header uses the physical record base as `state_base`; the
landmark-target header uses `physical_base + 27`. Normal writeback therefore
commits the two messages independently. The nonlinear front end recovers the
physical base from direction, and the opposite output slot supplies the old
message subtracted from the eliminated variable cavity.

## 3. Nonlinear front end

The nonlinear front end consumes descriptor-driven streams from the existing
read stream engine. It must not own an extra PE SPM client. Its inputs are:

```text
directional factor record
camera current belief and mean
landmark current belief and mean
shared fx, fy, cx, cy
region epoch and relinearization policy
```

The relinearization decision follows the simulator contract:

```text
relinearize when:
  iters_since_relin >= 8
  and norm(current_state - linpoint) > 0.01
  and norm(current_state - linpoint) <= 1.5
```

Invalid geometry or non-finite arithmetic fails the directed command without a
message commit. Successful relinearization updates the cached model and
generation. Huber robustness supplies the adaptive variance used by the
canonical builder.

The simulator first damps a proposed message, then applies Region
`commit_alpha` to that damped proposal. The shared RTL damping unit performs
the algebraically equivalent single blend:

```text
core_damping = 1 - commit_alpha * (1 - message_damping)
```

For the fixed target, smoothing changes the first used message damping from
0.0 to 0.2. With `commit_alpha=0.7`, words 39..40 therefore start at 0.44 and
advance together to the steady value 0.58 after the first physical-factor
execution. The complementary directed node reuses the retained old value, so
both outputs of that physical execution use one coefficient as in the
simulator. No second damping datapath is added.

## 4. Common-core operand contract

For one direction, the front end emits the existing streams in this order:

```text
OST_MSG_STATIC:    target eta/Lambda, cross block, old target message
OST_CAV_FACTOR_O:  eliminated-side factor eta/Lambda
OST_CAV_BELIEF_O:  eliminated variable current belief
OST_CAV_OLD_TO_O:  old companion message
```

The streams enter the unmodified message pipeline. The BA front end must not
instantiate cavity, solve, Schur, or damping arithmetic.

For asymmetric BA commands, `OST_MSG_STATIC` contains target-side data and is
sized from `E(dim_i)`. `OST_CAV_FACTOR_O`, `OST_CAV_BELIEF_O`, and
`OST_CAV_OLD_TO_O` contain eliminated-side data and are each sized from
`E(dim_o)`. Padding in the final beat is ignored; an extra beat is forbidden
because it changes the following stream's kind alignment.

The shared LDLT request uses FP32 pivot epsilon `1e-12`
(`32'h2B8CBCCC`). This is only a numerical failure threshold; it is not BA
damping. BA factor-message solves enable the existing LDLT diagonal-loading
control with `diag_lambda = 1e-3` (`32'h3A83126F`). This compensates for small
FP32 indefiniteness in cavity blocks that the simulator's general pivoted
solver accepts; it does not add a BA solver or another arithmetic datapath.
Synthetic commands retain their existing regularization settings.

## 5. Writeback and completion

The directed result uses the existing `writeback_packer`, write stream engine,
and completion queue. Updated nonlinear metadata may be serialized through
that same write stream before the message; the message write is the visible
completion point. Camera and landmark directions do not wait for one another.

The write-stream commit event and completion-output handshake are independent.
Each message commit marks the oldest matching completion-queue entry committed;
that state is retained until `done_valid_o && done_ready_i`. A one-cycle write
commit pulse must not be lost when the completion consumer is stalled.
`done_valid_o`, `done_node_id_o`, and `done_is_factor_o` remain asserted and
stable under backpressure. Simultaneous completion enqueue, commit, and dequeue
preserve FIFO order and exact occupancy. Reset cancels an uncommitted command
and must not produce a completion.

The PE system-level `sys_done_*` interface is deliberately later than this
compute completion. It pulses when `completed_node_walker` retires that node,
after every local/remote notification has been accepted. Region-transition DMA
uses only this retirement event to release a node-triggered result store; it
never uses the earlier compute completion directly. Because the SPM write port
is buffered, the descriptor also waits for `sys_spm_writes_idle_o`; this proves
that accepted writeback beats have reached the SRAM bank before DMA reads them.

## 6. Required verification

Unit tests compare projection, Jacobian, Huber variance, canonical blocks, and
both directional operand streams with the software reference. Core tests then
exercise the same BA streams through LDLT, Schur, and damping. Integration
tests cover local/remote endpoints, independent directional completion,
completion-consumer backpressure across the write commit point, reset,
numerical failure, and 4x4 region quiescence.
The 4x4 test must also count shared-core responses and reject any run with a
core failure or stream error. Nonzero final SPM words and region quiescence are
insufficient success criteria by themselves.

## 7. Retained front-end result

`gbp_pe_compute_subsystem` may retain one successful BA nonlinear result for
the complementary directed node. The retained-valid state is cleared by
reset, region clear, a failed nonlinear result, a reuse hit, or acceptance of
a nonmatching BA command. A hit requires all of the following:

```text
new node_id == retained node_id XOR 1
new direction != retained direction
new physical record base == retained physical record base
```

On a hit, the subsystem updates the command identity, target address,
direction, and direction-specific damping, then regenerates the four common
operand streams from retained canonical data. It does not issue raw BA read
descriptors and does not update the shared nonlinear cache a second time.
Both directions still enter `compute_unit_wrapper` separately and commit only
their own normal message.

The control-subsystem arbiter may prefer the ready complementary BA context
after a BA command transfer. It must not wait for that context: when the
complement is absent or not ready, the original lowest-ready-context policy
applies.

The eight protected global words are PE-global configuration for one reset
epoch. The first accepted `OST_BA_INTRINSICS` stream fills the local register
and sets its valid bit; only words 0..3 feed geometry. Later full-path BA
commands skip that descriptor until reset.
All ready/valid payloads remain stable while stalled.

`ba_relinearize_policy` returns a cached/no-relinearize result without issuing
FP operations when `iters_since_relin < 8`. `ba_huber_variance` computes the
outlier magnitude as `sqrt(residual_sq / base_variance)`, using its existing
shared div/sqrt instance. These transformations may change FP32 rounding but
must remain within the software-reference tolerance.

## 8. Consolidated hierarchy check

The production PE hierarchy uses `compute_unit_wrapper` for both synthetic and
BA commands. BA RTL contains no PartialPivLU, BA solver, cavity builder, Schur
unit, damping unit, or message writeback engine. The active PE hierarchy has
one shared cavity/LDLT/Schur/damping chain.

Fresh BA geometry is produced by `ba_reprojection_jacobian`, which instantiates
one SO(3) rotation generator and passes the retained matrix into
`ba_so3_point_jacobian` with `EXTERNAL_ROTATION_ONLY=1`. That parameter removes
the derivative block's internal fallback rotation generator at elaboration.
The production hierarchy has no standalone `ba_projection` instance; the
module remains only as a standalone unit-test reference.

## 9. Shared-datapath performance contract

Performance changes in the common GBP path must preserve the consolidated
hierarchy in section 8.  They may add control state and operand/result
registers, but must not add FMA, divide/square-root, LDLT, Schur, cavity, or
damping arithmetic instances.

`schur_update_unit` keeps the three existing FP32 FMA lanes.  Each lane owns
three accumulator contexts and visits them round-robin so that the two-cycle
FMA feedback latency is hidden.  A context is not revisited until its prior
result has returned.  For every output scalar, terms are still accumulated in
strict increasing eliminated-dimension order; backpressure may hold the final
result but cannot alter it.  The unit latency targets, measured from accepted
request through asserted response valid, are at most 70 cycles for 6-to-6,
45 cycles for 6-to-3, and 35 cycles for 3-to-6.

`pull_server` treats the SPM response as one aligned 64-bit beat.  When two
consecutive logical FP32 words map to the same beat, it reads the beat once,
retains it under NoC backpressure, and transmits the selected low and high
halves in consecutive accepted response cycles.  A discontinuity in the BA
snapshot address mapping starts a new SPM read.  Response data, `last`, node
identity, and transaction identity remain stable while response ready is low.

`read_stream_engine` preserves the SPM arbiter's delayed-ready contract: a
ready pulse identifies the request presented in the preceding cycle.  When
that request succeeds and output storage has room, the next AGU address may be
presented in the same cycle as the response.  When it fails, the saved address
is retried without advancing the AGU.  Returned beats remain ordered, odd-word
bases are realigned exactly as before, and output data remains stable under
backpressure.  This request pipeline uses the existing single read port and
does not create another memory or computation datapath.

The remote-fetch scoreboard permits at most eight requests globally and at
most one request to a given remote `(x,y)` source.  Pending requests remain in
arrival order, but issue selection may skip an older request whose source or
physical staging slot is busy.  Completion uses the returned transaction id
to recover the consumer, edge, and staging offset; response ordering between
different sources is not assumed.  Transaction-id wrap must not allow two live
requests to alias one physical staging entry.  The per-source restriction
bounds pressure on each producer's 16-entry request FIFO; in the 4x4 mesh it
limits that producer to at most 15 remote requests and prevents a forward
request/response backpressure cycle.  DATA stores carry no transaction id, so
the producer must also serialize each complete META/DATA/DONE response packet.

The nonlinear geometry block may retain the most recent camera rotation key,
its 3-by-3 rotation matrix, and the rotation-dependent point-Jacobian `T`
matrix.  An exact FP32 rotation-key hit skips rotation, quaternion-normalizing,
`A`, and `T` construction.  Point-dependent `B`/`D` derivatives, projection,
robustness, canonical construction, and both common-core directions still
execute normally.  An external rotation matrix is also part of the exact
`T`-cache key.  Reset invalidates both caches.  These caches add only retained
operands/results and control; they do not instantiate another geometry
arithmetic lane.

`gbp_pe_compute_subsystem` has one BA front-end work bank and one common-core
operand bank.  When a complete nonlinear result is queued, its command and
four operand streams are copied to the core bank.  The work bank may then load
the next BA command while the existing `compute_unit_wrapper` is active.  A
non-BA command cannot overlap the BA core owner.  Nonlinear cache updates may
acquire the existing write stream during common-core arithmetic when the writer
is idle and neither core adapter boundary holds a writeback request.  A core
writeback already present at either boundary has priority; after a cache
descriptor is accepted, the cache transaction retains the writer atomically
until completion.  Neutral-message writes and completion-queue conflicts retain
their existing exclusion rules. A front-end descriptor-wait state may advance only on a
handshake for the descriptor it owns; a simultaneous common-core writeback
descriptor handshake remains attributed to the common-core writer. This is
control/register double buffering, not a second GBP datapath.

The command input has one BA-only pending entry in front of the nonlinear work
bank.  When the entry is empty and the nonlinear work bank is `BA_IDLE`, an
external BA command bypasses the entry and starts without an added cycle.
Otherwise it is accepted into the entry when the entry is empty or when its
previous contents dequeue in the same cycle.  Dequeue occurs only while the
nonlinear work bank is `BA_IDLE`; it does not imply that the common core is
idle.  FIFO order is strict, and non-BA commands cannot bypass a valid pending
BA entry.

The pending entry stores one converted `cu_cmd_t`; the two raw variable
snapshot bases are retained in `operand_desc[2].base_addr` and `aux_addr`.
It stores no nonlinear result and no common-core operand payload.  Reset and
`region_clear_i` clear pending-valid.  `idle_o` remains low while the entry is
valid.  A simultaneous dequeue and enqueue starts the older entry and retains
the newer entry for the next work-bank opportunity.

The scoreboard adjacency input uses a one-entry consume/refill buffer.  When
the buffered edge is processed, a new edge may be accepted in the same cycle,
so an unstalled adjacency stream sustains one edge per cycle.  Remote fetches
still obey the eight-global/one-per-source limits above.

For a variable whose degree exceeds the fixed command descriptor array, local
and remote message descriptors may enter the shared one-entry descriptor slot
only after that variable's control context owns the compute command slot.
Metadata scanning may overlap an older compute command, but it must backpressure
at a resolved message rather than enqueue a descriptor for a command that has
not started.  If the local reader is holding such a resolved message in
`S_PARSE_HDR`, that same streaming context is eligible to acquire the command
slot even though the reader is not in `S_PASS`.  Descriptors from different
streaming contexts must never be interleaved, and an unmatched stale remote
completion may be drained only when no live matching streaming context exists.

The response collector resets FIFO pointers, counts, transaction validity,
and completion state, but not the payload RAM/register arrays.  Empty-state
control prevents an unwritten payload from being consumed.  This avoids a
large payload reset network without changing transaction behavior.

## 10. Shared floating-point issue contract

Within `ba_linearization_frontend`, reprojection Jacobian requests retain
exclusive frontend priority.  During the concurrent canonical/Huber phase,
canonical requests claim their numbered logical request slots first.  Huber
uses fixed logical slots 9, 10, and 11 only when the corresponding canonical
slot is idle.  The shared fabric may compact an accepted logical request onto a
different physical arithmetic lane, so response routing uses the registered
client/operation tag and never the physical lane number.

`ba_huber_variance_shared` registers every dependent stage transition.  A
completed initial-square batch arms the residual-sum/inlier-bound batch for a
later cycle; bound checking, ratio, square root, denominator, and output divide
likewise advance through their explicit FSM states.  It must not issue a
dependent operation combinationally from a response.  Same-cycle chaining was
numerically correct in unit tests but increased the exact 4x4 Region-0 latency
from 183,444 to 185,185 cycles because it worsened inter-PE phase skew.

`compute_unit_wrapper` owns a twelve-lane FMA fabric.  Native lane ownership is
fixed: LDLT uses lanes 0 through 7, Schur uses lanes 8 through 10, and damping
uses lane 11.  A valid native request wins its lane for that cycle; every lane
without a native request is available to the BA auxiliary requester.  A BA
request advances only when its per-lane ready bit is asserted.

Every accepted FMA request has an owner and context tag registered alongside
the two-cycle result-valid pipeline.  Results are routed only to the recorded
owner.  Reset clears all tag-valid state, so an operation accepted before reset
cannot produce an observable response after reset.  BA transaction-generation
tags allow a failed or cancelled nonlinear transaction to discard late results.

The one common divider accepts `{sqrt_op, a, b, tag}`.  It records the selected
owner on the request handshake and retains ownership until `outValid`.  LDLT
has priority over BA only when both requests are valid while the divider is
idle.  An accepted operation is never preempted.

The external `gbp_pe` command, SPM, NoC, writeback, and completion interfaces
do not change.  Standalone unit-test wrappers may instantiate the shared
fabric, but the production BA hierarchy contains no `fp32_fma_pipe` or
`divSqrtFN` instances.  The complete production PE hierarchy contains exactly
twelve FMA pipelines and one divide/square-root instance.

The reprojection/Jacobian requester presents up to twelve independent FMA
candidates per cycle.  A candidate remains asserted, with an unchanged
operation and payload, until its own ready bit is sampled high.  Accepted
candidates carry a four-bit matrix-element tag; returned values are committed
by tag and never by physical fabric lane or assumed response order.  The
three rows of each 3-by-3 multiply advance together through their `k=0,1,2`
dependencies, and the twelve rotation/landmark projection products advance
together through the same three ordered accumulation stages.  Divider
requests remain single outstanding and hold valid until accepted.  Reset
clears request masks, response counts, and retained geometry-cache validity.

The canonical builder uses the same twelve-lane requester for
`g = residual + J*x`.  It issues each row's nine products as one tagged batch,
then reduces both rows with a fixed `10 -> 4 -> 2 -> 2` addition tree.  Each
tree level waits for every tagged result from the preceding level.  Lane
backpressure may change latency but cannot change the FP32 addition order, and
the parallel reduction adds no arithmetic instance.

## 11. Four-tile DMA and Ramulator contract

The 4x4 system wrapper owns four independent `dma_engine` instances, one for
each 2x2 PE tile. Each descriptor channel is ready/valid: a descriptor is
accepted only when `dma_desc_valid_i && dma_desc_ready_o`, and its direction,
tile-local PE ID, DRAM address, SPM address, length, and tag remain stable
while stalled. A tile executes one descriptor at a time. Different tiles may
execute concurrently.

All generated load ranges have even SPM word addresses and even word counts.
The DMA translates them into aligned 64-bit transfers and cacheline-bounded
AXI read bursts. Read responses for one tile are returned in accepted AR
order, and `rlast` is asserted only on the final beat of that burst.

The DMA store path reuses its load FIFO to collect up to eight aligned 64-bit
beats without crossing a 64-byte boundary, then issues one AW, the ordered W
beats, and one B response. There is one outstanding write burst per tile. AW
and W may stall independently, and their payloads remain stable while stalled.
The SPM read `ready` pulse returns the request presented in the preceding
cycle. The DMA saves the issued address for retry after a denied request and
may issue the next address in the same cycle that the preceding data returns.
With no SPM contention, store FIFO filling therefore accepts one beat per
cycle after the initial response latency.
The timing model accepts a Ramulator WRITE only after all beats of the burst
are present, applies every byte strobe when Ramulator calls the completion
callback, and holds `bvalid` until `bready` completes the response. Writes are
ordered per tile. The harness applies reset only while all BFM queues are idle;
reset does not modify the architectural backing store.

Region execution starts only after all section-load descriptors complete.
Result-store descriptors start only after every PE reports done and
quiescent. Store acceptance is checked by comparing the DRAM result area with
the corresponding quiescent SPM words. Any DMA error, malformed burst,
misaligned range, missing completion, or data mismatch fails the system test.
This timing bridge changes no synthesizable PE datapath and adds no arithmetic
resource.

## 12. Overlapped Region transition contract

The host programs persistent-store metadata and next-Region preload descriptors
before the current Region reaches its final variable phase. The host selects
the preload contents; RTL owns descriptor issue timing.

A PE node completion is eligible for transition retirement only in the final
local round. Variable state becomes store-ready after its final SPM writeback.
A physical BA factor becomes store-ready after both directed outputs have
completed their final writebacks. In both cases the selected PE's SPM write
buffers must also be empty. A source SPM range is not reusable until its
completed-node notification walk and its DMA store have both completed.

The first implementation stores complete variable records and complete 72-word
physical-factor records. Restoring only belief/message outputs is not equivalent
to the target workload because words 39..71 contain damping, relinearization,
linearization-point, projection, and Jacobian state used by later Regions.

Preload descriptors have one of three release classes: immediate, node retire,
or Region quiescence. The image builder must conservatively select Region
quiescence whenever the destination overlaps multiple live records or shared
metadata. Region completion additionally waits for all mandatory store and
preload descriptors and all four DMA engines to become idle.

For Region-quiescence descriptors, stores form a hard dependency barrier:
loads remain ineligible until every programmed store on the same DMA tile has
completed. The host may still classify a next-Region range as immediate when
its destination does not overlap any current-Region live SPM range.

## 13. Remote BA staging bound

The 34-word staging entry is a hard capacity, not an allocation hint. A fetch
of a BA variable returns its 33-word camera or 12-word landmark belief/mean
snapshot. A fetch of a BA-factor header returns only the directed message named
by that header: 27 words for a camera target or 9 words for a landmark target.
It must not return the complete 72-word physical-factor record.

Because each directed BA-factor header already points at its one output slot,
the corresponding variable adjacency uses `msg_slot=0`. The response collector
records the word capacity at reservation time and never creates an SPM write
for a response word outside that capacity. This check prevents the top staging
entry from wrapping a 14-bit SPM address into the variable/header area if an
upstream response is malformed.
