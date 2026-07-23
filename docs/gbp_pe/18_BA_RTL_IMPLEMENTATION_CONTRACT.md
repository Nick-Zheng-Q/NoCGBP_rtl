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

### 2.1 BA variable record

A BA variable is identified by both its dimension and its exact state size:

```text
camera:   dof=6, state_words=60
landmark: dof=3, state_words=22
```

These records contain an immutable prior followed by the current belief and
mean. `E(d) = d + d*(d+1)/2`:

```text
camera:   0..26 prior, 27..53 current eta/Lambda, 54..59 current mean
landmark: 0..8  prior, 9..17  current eta/Lambda, 18..20 current mean,
          21 padding
```

For `OP_BELIEF`, `gbp_pe_compute_subsystem` reads the prior from `state_base`
and writes the result at `state_base + E(d)`. The write contains exactly
`E(d)+d` words. The generic belief residual remains available on the done
channel but is not stored in a BA variable record. Therefore belief writeback
must not modify the prior, landmark padding word 21, or the word immediately
following either record. Generic non-BA variable records retain their existing
contiguous `eta/Lambda/mean/residual` writeback format.

BA variable solves use the existing LDLT diagonal-loading controls with
`diag_lambda=1e-3`. If LDLT still reports fail or
`nan_guard`, writeback commits only the finite accumulated `eta/Lambda`
(`E(d)` words) and leaves the previous mean unchanged. A failed solve must
never publish its undefined `mu` into persistent BA state.

LDLT pivot validity follows FP32 numeric semantics, not unsigned ordering of
the encoded bits. Because LDLT supports symmetric indefinite matrices, a valid
pivot may be positive or negative; it must be finite and have magnitude
strictly greater than `pivot_eps`. NaN, infinity, and near-zero pivots report
failure.

The compact-BA writeback attribute is sampled with the wrapper command
handshake and retained until that command's response is packed. It adds no
pipeline stage, arithmetic unit, or backpressure condition; its hardware state
cost is one command-context bit in `compute_unit_wrapper`.

High-degree belief message descriptors arrive after the command handshake.
Their dispatcher `op_id` is therefore taken from a 32-bit command-context
register captured on that handshake, never from the live control-command
input. The register is held until belief completion. This adds 32 state bits
per PE and no arithmetic unit or pipeline stage.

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

The target simulator configuration has `damp_lambda_messages=false`: it damps
only a proposed message's `eta`, then applies Region `commit_alpha` to both
`eta` and `Lambda`. The fused Schur stage therefore uses two algebraically
equivalent blend coefficients:

```text
eta_core_damping    = 1 - commit_alpha * (1 - message_damping)
lambda_core_damping = 1 - commit_alpha
```

For the convergent fixed target, `relin_damping_smoothing=false`,
`num_undamped_iters=6`, and message damping advances from 0.0 to 0.2. With
`commit_alpha=0.7`, words 39..40 therefore start at core damping 0.30 and
advance together to 0.44 when `iters_since_relin` reaches 6. Relinearization
resets the counter and both coefficients to 0.30. The complementary directed
node reuses the retained physical-factor result, so both outputs use one
coefficient as in the simulator. BA `Lambda` outputs use 0.30 in both phases.
The threshold uses the existing persisted counter in word 41 and adds no
registered state, arithmetic unit, latency, or initiation interval; it adds a
constant comparison and 32-bit coefficient muxing only.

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
damping. BA factor-message and variable solves use `diag_lambda=1e-3`, matching
the software mapping contract.

After fused damping, a BA factor message with any negative valid diagonal is
invalid because a Gaussian information matrix must be positive semidefinite.
The core writes a neutral all-zero message instead of publishing that result.
This prevents one FP32 cancellation error from entering SPM and contaminating
later cavities in the same asynchronous Region. The guard adds zero registered
bits and zero FMA, divider, multiplier, adder, or solver instances, and changes
neither latency nor initiation interval. Its exact combinational structure is
six Lambda sign-bit taps, one at-most-six-input OR, one `factor_type==FACTOR_BA`
comparison, and 27 32-bit result/zero muxes (six eta plus 21 packed Lambda).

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
Subsystem tests must also cover camera and landmark variable records with
sentinels in the prior, padding, and first word after the record. They must
prove that only the current belief/mean range changes and that the stored mean
equals the solve result.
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
one shared cavity/LDLT/Schur chain; damping is fused into each Schur output
context rather than instantiated as a separate production module.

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

The LDLT factor and forward-substitution controllers share the eight solve
FMA lanes as two interleaved feedback contexts.  A forward row becomes ready
after factorization has produced its final required `L[row][j]` value.  While
the factor context is waiting for the fixed two-cycle FMA response, the ready
forward context may issue one batch on the otherwise idle lanes.  Factor has
priority when both contexts can issue.  Each forward row still accumulates in
strict increasing column order, and factorization does not leave `ST_FACTOR`
until every issued forward batch has retired.  The overlap adds one seven-word
forward accumulator plus row/readiness/owner state; it does not add arithmetic
or a second solve transaction context.

At the maximum supported shape, the overlap state is exactly 237 bits:
`fwd_acc_r[7]` is 224 bits, the next-row, ready-row, and column indices are
9 bits, busy/wait are 2 bits, and the two-stage FMA owner tag is 2 bits.

Within one LDLT context, an accepted FMA response may directly launch the next
dependent FMA in the same cycle.  The required response bypasses are factor-D
product to first reduction, consecutive factor-D reduction levels, final
L-column accumulation to column scaling, and the final backward accumulation
of one row to the first accumulation of the following row.  Each chain must
retain the original arithmetic order and active-lane mask.  The response owner
tag for the launched request is the next micro-operation, not the retiring
micro-operation.  These bypasses add no registered state and no arithmetic
instance; their exact state cost is zero bits.  Reset and response ownership
remain governed by the existing registered FMA valid/owner pipeline.

Schur-to-damping execution is element-streamed.  A Schur output may become a
damping input only after its last eliminated-dimension FMA retires.  Damping
may use physical FMA lanes not issued by Schur in that cycle, and completed
elements commit to the normal packed response only after both damping FMAs
retire.  Per-element valid state must be cleared by synchronous reset and no
element may be issued twice.

The fused Schur state is exactly 1,782 bits at the maximum shape: 864 bits of
retained old message, 864 bits of raw Schur context values, and 54 bits of
two-bit phase state. It replaces the old external-arithmetic damping unit's
1,979 state bits: 1,728 data bits, 180 tag-FIFO bits, 36 tag-pointer bits,
27 tag-count bits, a 5-bit issue index, and a 3-bit FSM. Fusion therefore
removes 197 bits while preserving the same FMA fabric.

The BA work bank remains single-transaction because the surrounding load FSM
does not present a second linearization before the first result retires. A
second Huber-only context is therefore unreachable and must not be added.
Same-cycle dependency chaining was also evaluated: it saves four cycles in the
standalone frontend but increases shared-fabric phase skew in the 4x4 Region
workload. The production Huber controller consequently retains registered
dependency transitions and adds no context, register, or arithmetic instance.

`schur_update_unit` keeps the nine existing shared FP32 FMA issue lanes. Each
lane owns three accumulator contexts and visits them round-robin so that the two-cycle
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

Pull-server request-overlap target: Region profiling identifies the serial
producer read/send loop as the dominant remote-data wait for the critical PE.
For every non-final word whose following logical word is not in the retained
64-bit beat, the server must present the following SPM read in the same cycle
that the current response word completes.  The change is confined to
`pull_server`; request ordering, META/DATA/DONE ordering, snapshot address
mapping, and the one-request-at-a-time server contract remain unchanged.

Pull-server timing specification: an SPM request is a one-cycle pulse.  The
later `spm_rd_ready_i` pulse identifies that request's response.  If no response
arrives in the wait state, the saved address is retried without advancing the
logical word counter.  A prefetched request may be launched only on
`tx_fetch_resp_valid_o && tx_fetch_resp_ready_i`, so NoC backpressure cannot
advance the read stream.  Reset returns the server to `S_IDLE`; no pre-reset
request may produce a response after reset.  The overlap adds no data or valid
registers and no arithmetic instance.  Unit verification must cover adjacent
words in one beat, a transition to a new beat, snapshot discontinuities, and
NoC backpressure.  Region acceptance requires unchanged messages and a lower
exact Region-0 compute-cycle count.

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
until completion. That priority begins when the wrapper writeback handshake
captures its retained completion identity and continues through the adapter
descriptor handshake; the one-cycle adapter gap is not an idle writer window.
A neutral BA-drop completion and a common-core completion
must never push the single-write-port completion queue in the same cycle. A
held common-core completion has priority, and `BA_DROP_DESC` remains
backpressured until that completion is accepted. This exclusion adds no state,
queue port, or arithmetic instance; it adds one control qualification on the
drop-descriptor start condition. A front-end descriptor-wait state may advance only on a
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
at the first adjacency of another streaming context rather than enqueue a
remote fetch or resolve a local descriptor for a command that has not started.
This prevents a future context's completed fetch from head-of-line blocking the
scoreboard's single completion output while the active context still needs
remote descriptors. The interlock is combinational and adds no retained state.
If the local reader is holding such a resolved message in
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

`compute_unit_wrapper` exposes twelve logical FMA request slots but may contain
between nine and twelve physical FMA pipelines. Common-core logical requests
are fixed: LDLT uses lanes 0 through 7 and fused Schur/damping uses lanes 0
through 8. Those nine common-core lanes retain their same-numbered physical
lane and priority. Every physical lane without a common-core request is
available to any of the twelve BA auxiliary requesters. A BA request advances
only when its ready bit is asserted; the BA response tag, not the physical lane
number, identifies the result. Configurations below nine physical lanes are
illegal because they would require replay/backpressure inside the common core.

The first area/power target is twelve to nine physical lanes without changing
the twelve-slot logical interface or any FP32 operation order. This removes
exactly three `fp32_fma_pipe` instances per PE and adds no arithmetic or state.
At the current HardFloat `{1,1}` pipeline setting, each removed lane contains
151 pipeline register bits: 49 multiply-result bits, 50 first-stage shunt bits,
42 pre-round bits, eight two-stage rounding/control shunt bits, and two result
valid bits. Its fabric ownership pipeline contains another 18 bits: two owner
bits and two eight-bit BA tags. Thus twelve-to-nine removes exactly 507 RTL
register bits and three FMA pipelines per PE, or 8,112 bits and 48 FMA
pipelines over the 16-PE mesh. Synthesis retiming may change the eventual cell
count, but not this exact pre-synthesis RTL state count.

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
do not change. Standalone unit-test wrappers may instantiate the shared fabric,
but the production BA hierarchy contains no separate `fp32_fma_pipe` or
`divSqrtFN` instances. The complete production PE hierarchy contains exactly
the configured nine-to-twelve FMA pipelines and one divide/square-root
instance. Acceptance requires bit-identical completed messages and an exact
Region-cycle comparison against the twelve-lane configuration.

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

A complete per-PE factor-state section becomes immutable after every directed
factor command expected in the final local round has committed and that PE's
SPM write buffers are empty. Phase-drain pulses are not a valid trigger: the
number and timing of factor waves differ across PEs as variable notifications
arrive. The transition scheduler therefore uses trigger encoding 2 as a
per-PE final-factor-commit-count threshold; the descriptor's existing
`trigger_node` field carries the expected count. The current seeded BA dwell
programs twice the number of directed factor nodes because each is dispatched
in both factor waves, then releases the factor-state store instead of waiting
for whole-Region quiescence.
Variable records retain their per-node final-commit trigger. Region-class loads
whose destination overlaps live current-Region storage still wait for every
store on their tile. This changes no descriptor storage and adds an 11-bit
saturating commit counter per PE: 44 bits per DMA tile and 176 bits for the
16-PE chip. It also adds one 11-bit incrementer per PE and one selected 11-bit
threshold comparator per DMA tile, with no new FMA, divider, or DMA engine.
Acceptance requires unchanged three-Region persistent state and a measured
reduction in transition tail.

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

## 14. BA core-bank lifetime

Problem: the BA core operand bank was treated as occupied until the common
core completed, although `compute_unit_wrapper` has already retained the
command and all four operand streams before LDLT starts.  A prepared following
direction therefore held the nonlinear work bank throughout the preceding
solve and prevented the front end from starting another factor.

The core operand bank becomes reusable after the wrapper has accepted the
last beat of `OST_CAV_OLD_TO_O`.  While the preceding command remains active,
the subsystem may copy exactly one prepared BA command into that same physical
bank and mark it prefetched.  It must not present the prefetched command to the
wrapper until the active command completion handshake occurs.  On completion,
the prefetched bank becomes the READY command without returning through
BA_CORE_IDLE.  A simultaneous completion and prefetch retains the new command.

This optimization adds only bank-ownership control state.  It does not add an
operand bank, command FIFO entry, arithmetic instance, or externally visible
interface.  The active command's writeback and completion identity come from
the wrapper's retained command, never from the reusable operand bank.  Reset
clears the prefetched-valid state.  Verification must prove that the second
direction can be prefetched before the first direction completes, that the
nonlinear work bank is then released, and that both messages still complete in
order with unchanged finite results.

While `BA_CORE_ACTIVE` is supplying those four retained streams directly, the
wrapper still walks its command descriptors. Their ready handshakes retire the
wrapper bookkeeping only; they must not enqueue duplicate SPM reads into the
shared operand dispatcher. The dispatcher may accept wrapper read descriptors
only outside `BA_CORE_ACTIVE`. Otherwise stale BA operands can survive the
factor phase and be consumed as the following variable's prior stream. This
gate adds no register or arithmetic unit. Verification must execute a variable
command immediately after a BA command and reject any stream error or stale
operand.

Each streaming command has a hard descriptor budget equal to its retained
11-bit adjacency count. Ownership begins when the command fires and remains
with that command until its identified compute completion is accepted, so an
unrelated notification-walker drain cannot release the shared command context
and degree while dynamic messages are still in flight. The
control path counts successful message-descriptor handshakes and stops
publishing after exactly that many; later local or remote returns for the
completed context are drained without entering the operand dispatcher. This
prevents an over-produced message from becoming the next variable's prior
operand. The bound adds one 11-bit counter and one active bit per PE, plus
comparison/increment control, with no FMA, divider, LDLT, or memory instance.
