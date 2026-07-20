# BA nonlinear factor target

## 1. Architectural rule

BA is an input format for the existing GBP machine. It is not a second GBP
datapath. Every directed Gaussian message, regardless of application, uses the
single `gbp_compute_core` already present in each PE:

```text
operand streams
  -> cavity_builder
  -> rhs_builder_for_message
  -> ldlt_solve_core
  -> schur_update_unit
  -> damping_unit
  -> normal writeback
```

No BA-specific cavity, solver, Schur, damping, result lane, or writeback engine
is permitted. In particular, PartialPivLU is not part of the RTL target.

## 2. Graph lowering

One camera-landmark measurement is lowered into two ordinary directed factor
nodes:

```text
camera target:   dim_i=6, dim_o=3
landmark target: dim_i=3, dim_o=6
```

Each node owns one output message and commits it independently through the
normal `WB_MSG` path. This is the same asynchronous publication model used by
the synthetic directed-factor workload. Both nodes are assigned to the
physical factor's partition owner.

The directed node adjacency order is fixed:

```text
entry 0: eliminated/other variable
entry 1: target variable
```

The target variable consumes the node's output. The other variable is read to
form the cavity but is not notified as an output consumer.

## 3. Allowed BA-specific arithmetic

Only the nonlinear front end is BA-specific:

1. relinearization: projection, residual, Jacobian, and canonical block build;
2. robustness: Huber adaptive variance;
3. damping policy: select the coefficient passed to the existing damping unit.

Canonical construction (`J^T W J` and `J^T W g`) is part of relinearization.
Its output must be converted to the existing four operand stream kinds. Once
those streams are produced, all arithmetic is application-independent.

## 4. Workload contract

The first full-system target remains `fr1desk_small`:

```text
20 camera variables, dimension 6
1216 landmark variables, dimension 3
3917 measurements -> 7834 directed factor nodes
16 PEs in a 4x4 mesh
three resident regions, camera groups 7/7/6, k_local=1
FP32 RTL arithmetic
Huber threshold 3.0, noise standard deviation 2.0
eta damping 0.4, beta 0.01, min_linear_iters 8
relinearization damping smoothing 0.5/0.2, Region commit alpha 0.7
relinearization displacement cap 1.5
warmup reset epochs 3 and 8
```

The simulator-exported Region mapping distinguishes core variables from halo
variables. Both classes are resident and addressable while a Region runs, but
only core variables are inserted into the variable-phase scheduler. Halo
variables retain their headers, state, adjacency, pull visibility, and
cross-Region state restore; they are read-only inputs for the current dwell.
For Regions 0/1/2 the schedulable core-variable counts are 472/418/346 and the
resident halo-variable counts are 127/237/91.

`beta` is a relinearization displacement threshold. It is not matrix
regularization and not message damping.

## 5. Acceptance criteria

1. Synthetic scalar, 3D, 6D, high-degree, and remote-fetch regressions remain
   correct.
2. BA 6-to-3 and 3-to-6 commands use the same physical LDLT/Schur/damping
   instances as synthetic commands.
3. A synthesis hierarchy contains exactly one `ldlt_solve_core`, one
   `schur_update_unit`, one `cavity_builder`, and one `damping_unit` per PE.
4. There are no PartialPivLU instances, BA compute lanes, or paired BA commit
   engines.
5. The graph contains 3917 unique observations and 7834 unique directed BA
   nodes. The exact simulator Region mapping contains 1639/1646/1253 physical
   factor replicas, or 3278/3292/2506 resident directed nodes, and fits the
   existing SPM and node-ID bounds.
6. The 4x4 RTL run is compared with the simulator convergence result. Exact
   cycle equality and exact FP64 equality are not required.
7. Performance is measured after consolidation. The 100--200 cycle target
   applies to a fresh BA nonlinear-front-end path; it is not a reason to clone
   the shared GBP arithmetic in this change.

## 6. Front-end latency target

The two directed nodes of one physical observation may share nonlinear work.
After one direction has produced a valid canonical model, the immediately
following complementary direction may reuse the retained record, state
snapshots, projection, Jacobian, robust variance, eta, and Lambda. It still
formats direction-specific operands and independently executes the existing
GBP core and normal message writeback.

Reuse is opportunistic and must be guarded by both the physical record base
and the complementary node/direction identity. A mismatch, reset, failed
linearization, or intervening BA observation takes the full descriptor-driven
path. Correctness must not depend on scheduler adjacency.

The front end also caches the region-global four-word intrinsics after their
first accepted stream, skips displacement arithmetic while
`iters_since_relin < 8`, and reduces Huber outlier magnitude to one divide and
one square root. These optimizations reuse the existing FMA and div/sqrt
instances; they do not add GBP or BA arithmetic lanes.

For an asymmetric directed factor, target/static stream sizing uses
`E(dim_i)`, while all three cavity streams use `E(dim_o)`. A 4x4 performance
run is valid only when every shared-core response reports both `fail=0` and
`stream_error=0`; region quiescence alone is not a numerical-completion check.

The canonical builder interleaves three partial `J*x` sums through its existing
two-cycle FMA pipeline and reduces them after all nine columns are issued. This
changes only accumulation order and FP32 rounding, not the canonical formula
or the number of arithmetic instances.

Fresh geometry uses one retained SO(3) rotation matrix for projection and
Jacobian construction. Rotation-matrix element construction is issued as
three nine-element stages through the existing FMA rather than waiting after
every element. The combined geometry block returns prediction and Jacobian;
the PE hierarchy must not retain a parallel standalone projection datapath.
The point-Jacobian `T` numerator, skew adjustment, and scale stages use the
same nine-element staged schedule.
The three camera-point dot products are interleaved by row, and the paired
projection partials are issued back-to-back through the same geometry FMA.

## 7. Measured front-end optimization result

**Invalidation notice (2026-07-18):** all measurements in this section used a
non-target workload artifact: local-round-robin fallback placement, camera-only
Region construction instead of the simulator-exported Region mapping, and
identity initial beliefs instead of the simulator-generated weak priors. They
must not be used as BA target latency or utilization results. New performance
measurement is blocked until the full cross-Region/epoch execution contract is
implemented and checked against the target manifest hashes.

An early 4x4 O3 control-flow regression on 2026-07-17 completed all three
regions in 950,240 cycles, down from the 1,165,222-cycle baseline (18.45%).
These numbers are listed only to identify the invalidated run; they are not
valid GBP performance results. Per-region control-flow cycles were:

```text
region 0: 459,879 -> 375,490  (-18.35%)
region 1: 407,734 -> 324,796  (-20.34%)
region 2: 297,609 -> 249,954  (-16.01%)
```

The initial post-optimization Region 2 run completed control flow in 249,981
cycles, but detailed core-state instrumentation subsequently found 3,853
stream-error responses among 3,868 BA core responses. That run and the earlier
three-region cycle totals are therefore retained only as invalidated control
baselines, not as GBP performance results. The error was caused by sizing the
asymmetric cavity streams from `dim_i` instead of `dim_o`, followed by a
non-recovering cavity error state.

After fixing the cavity stream dimensions, error recovery, the FP32 pivot
epsilon, and odd-word SPM snapshot alignment, a strict Region 2 rerun completed
in 333,304 RTL cycles. It produced 4,004 shared-core responses with zero core
failures and zero stream errors. The mutually exclusive classification over
all 16 PEs (5,332,864 PE-cycles) was:

```text
shared GBP core       27.29%
BA nonlinear frontend 35.86%
fetch only             2.42%
scheduler/context     24.32%
done wait             10.11%
```

Inside the shared GBP core, solve was 14.98% of total PE-cycles, Schur 7.36%,
cavity construction 2.29%, damping 1.88%, static operand handling 0.45%, RHS
setup 0.08%, and response handling 0.15%. Average shared-core residence was
362.00 cycles per response. These are aggregate PE-cycle shares: idle or
scheduler work on other PEs remains in the denominator, so they must not be
interpreted as the latency breakdown of one isolated factor.

The prior 0.94% shared-core result was an instrumentation artifact of the
invalid run: 3,853 of 3,868 requests terminated with a stream error before
performing normal GBP arithmetic. It is superseded by the zero-error 27.29%
measurement above.

The invalidation above applies to full-workload utilization and convergence
claims, not deterministic standalone module latency.  The current O3 unit
microbenchmarks measured on 2026-07-18 are:

```text
ba_reprojection_jacobian: cold nonzero 98 cycles
                           exact camera hit, new point 49 cycles
ba_canonical_builder:     78 cycles
ba_linearization_frontend: cold 197 cycles
                            exact camera hit, new landmark 148 cycles
```

The cold linearization path is down from the original 609 cycles to 197 cycles
and now meets the 100--200-cycle fresh-path target.  The hot geometry path
benefits from the retained rotation and `T` matrices but still executes
point-dependent derivatives, residual, robustness, and canonical construction.
A complementary directed factor can bypass nonlinear work by
using the retained physical-factor result; the compute-subsystem regression
accepts that complementary command before the first shared-core completion
and confirms that the cache generation is not advanced twice.

One physical observation supplies both directed nodes, so the measured hot
nonlinear work amortizes to 74 cycles per directed node (148 divided by two).
This is the frontend throughput figure, not end-to-end command latency.  The
production compute-subsystem regression currently measures 777 cycles from the
first directed accept to completion, 619 cycles for the retained complementary
direction, and 1,132 cycles from the first accept until both complete.  Those
figures include operand handling, the unchanged shared GBP core, writeback, and
completion control.

The same regression confirms that front-end loading and the shared core use
separate work/core operand banks.  This overlaps preparation of a following BA
command with the existing core; it does not add cavity, solve, Schur, damping,
or writeback arithmetic.

### 7.1 One-entry BA command FIFO target

Problem: the control scheduler currently holds a complementary BA command
until the nonlinear work bank becomes idle.  The standalone pair regression
measures 360 cycles from presentation of that command until acceptance, even
though retaining the command itself does not require another operand bank.

Goal: accept one following BA command into a one-entry FIFO while the current
BA nonlinear command is loading or computing.  An empty FIFO and idle work
bank use a combinational bypass so the first command does not acquire an extra
cycle.  The FIFO stores only the converted command and the two
variable-snapshot addresses.  It must not copy the 153 FP32 common-core
operands and must not add SPM ports or arithmetic.

The FIFO is ordered and BA-only.  A transfer into it completes when
`cmd_valid_i && cmd_ready_o` is high.  An unqueued command starts directly when
the work bank is idle; otherwise the entry starts the nonlinear front end only
when that bank becomes idle.  Simultaneous dequeue and enqueue replace the
entry without creating an empty cycle.  Reset and `region_clear_i` discard an
unstarted entry.  A non-BA command may not bypass a queued BA command.

Validation compares the existing 603/535/896-cycle two-direction baseline with
the FIFO implementation, checks that the complementary command is accepted
before the first nonlinear result is ready, and preserves the retained-result,
cache-generation, common-core failure, and stream-error checks.

Measured on 2026-07-20, the one-entry FIFO with idle bypass reduced the
complementary command's presentation-to-acceptance wait from 360 cycles to zero.
The first direction still completed 603 cycles after its acceptance, and both
directions still completed 896 cycles after the first acceptance.  Because the
second command is now accepted earlier, its acceptance-to-completion interval
is 895 cycles; this is queue residence plus execution and is not a core-latency
regression.  All 209 compute-subsystem checks passed, including one shared
cache generation for the two directions and zero common-core failure/stream
errors.

The exact 4x4 Region 0 Ramulator comparison used the same image and timing
parameters.  The pre-FIFO baseline was 176583 compute cycles plus 98957
transition-tail cycles, for 275540 cycles at the Region boundary.  The bypassed
FIFO measured 176545 plus 98995, also 275540 cycles.  It therefore removes
local scheduler backpressure and advances useful compute by 38 cycles, but
does not improve the current full-system Region throughput because the same 38
cycles move into the transition tail.  This bounds the benefit of deeper local
command buffering unless Region completion or inter-PE phase skew is improved.

The isolated shared-core O3 profile after the shared-LDLT controller changes is:

```text
message 6->6: 382 cycles = solve 226, Schur 71, cavity 40,
                              damping 34, static 8, RHS 1, response 2
BA message 6->3: 194 cycles
BA message 3->6: 312 cycles
```

All three commands traverse the same `gbp_compute_core`, LDLT, Schur, cavity,
and damping instances.  The 6x6, seven-RHS LDLT unit itself changed from 296
to 225 cycles without adding arithmetic instances.  On the exact Region-0
workload this reduced end-to-end latency from 238,280 to 234,305 cycles.  The
small 1.67% Region reduction, despite a 24.0% isolated LDLT reduction, shows
that further isolated-solver work is no longer the first optimization target.

Remote scheduling now supports eight global requests, one live response
context per remote source, different-source out-of-order completion, and a
one-edge-per-cycle adjacency consume/refill path.  Integration regressions
cover two and four simultaneous distinct sources and the full 33-word compact
camera snapshot.  These tests are protocol/latency evidence only; they do not
replace the target-manifest 4x4 convergence run.

## 8. Shared nonlinear arithmetic target

The production PE owns one floating-point issue fabric for both the common GBP
core and the BA nonlinear front end.  The fabric contains exactly the arithmetic
that already exists in the common core: twelve FP32 FMA lanes (eight LDLT,
three Schur, and one damping) and one FP32 divide/square-root unit.  BA
relinearization, geometry, robustness, residual, and canonical construction
must not instantiate another FMA or divide/square-root unit.

The original GBP clients retain priority on their native lanes.  In a cycle in
which a native client does not issue, the BA front end may issue on that lane.
Accepted operations carry an owner and context tag through the fixed-latency
FMA pipeline.  The divider is non-preemptive; an LDLT request wins when LDLT
and BA request an idle divider in the same cycle.  This preserves common-core
issue bandwidth while allowing the next nonlinear factor to execute in
parallel with unused arithmetic from the preceding common-core command.

The consolidated production hierarchy target per PE is twelve
`fp32_fma_pipe` instances and one `divSqrtFN` instance.  Add/subtract and
multiply units already owned by the common core are unchanged.  Arbitration,
tags, operand/result registers, and counters are allowed; additional
floating-point arithmetic instances are not.

## 9. Shared LDLT latency optimization target

### 9.1 Change target

Problem: on the target 4x4 Region-0 workload, the shared GBP core accounts for
52.07% of aggregate PE-cycles and `ldlt_solve_core` alone accounts for 31.66%.
The isolated 6x6, seven-RHS solve takes approximately 297 cycles, so control
bubbles inside the common solver are a first-order end-to-end cost rather than
a BA-only front-end cost.

Goal: reduce the latency of the existing common LDLT solver without changing
the GBP equations, floating-point operation order, request/response payload, or
the number of arithmetic instances.  The optimization applies equally to
synthetic GBP, BA factor messages, and belief solves.

Scope: `ldlt_solve_core`, its unit-test profiling, and the existing
`gbp_compute_core` integration.  The BA nonlinear frontend, Schur unit,
damping unit, SPM format, and NoC protocol are out of scope for this step.

Constraints:

- Keep one common solver and the existing eight shared solve FMA lanes plus the
  existing shared divide unit.
- Do not instantiate a BA-specific solver, cavity, Schur, or damping datapath.
- Do not add FP add, multiply, FMA, divide, or square-root instances.
- Preserve the accepted-request and held-response ready/valid behavior.
- Preserve active-high synchronous reset and clear all outstanding arithmetic
  state on reset.
- Preserve the current FP32 arithmetic sequence unless a directed golden-model
  test proves that a different association is within the existing tolerance.
- First optimize controller-only dispatch bubbles, dependent-operation
  chaining, and overlap with the already-issued reciprocal.

Validation:

- Record cycle counts by solver phase, micro-operation, and arithmetic-wait
  kind for 6x6 with seven RHS before selecting the RTL change.
- Run all existing 1x1, 3x3, and 6x6 golden-model unit cases.
- Run the isolated shared-core 6-to-6 profile and require zero solve failure,
  NaN guard, and stream error.
- Re-run the same 4x4 Region workload and report both cycles/command and the
  mutually exclusive PE-cycle breakdown.

Acceptance criteria: the unit and Region outputs remain numerically valid,
the synthesis hierarchy contains no additional floating-point instances, and
the measured solve and Region latency do not regress.  A latency claim is valid
only when the before/after runs use the same RTL workload image and command
count.

### 9.3 Measured result and next bottleneck

The 2026-07-19 four-thread, O3 Region-0 regression used the same generated
images and 3,750 scheduled commands as the pre-change baseline.  It completed
in 234,305 cycles with zero common-core failures and zero stream errors.  The
mutually exclusive aggregate PE-cycle breakdown was:

```text
shared core          44.99%
BA nonlinear front   36.29%
fetch only            4.84%
scheduler/context     5.21%
done wait              8.66%
```

Within the common core, solve occupied 24.52% of PE-cycles.  Within BA loading,
request issue and response wait each occupied 13.47%, while other active read
work occupied 12.41%.  This load cost is not caused by the NoC remote-fetch
scoreboard: that scoreboard already permits eight global requests and
different-source out-of-order completion.  It is caused by the local
`read_stream_engine` issuing one 64-bit SPM request and then deliberately
deasserting request valid while it waits for the one-cycle-later arbiter
response.

The next control-only target is therefore a pipelined local SPM read path with
ordered response buffering.  Consecutive accepted reads should sustain one
64-bit beat per cycle when the selected banks are available, retain/retry an
address when arbitration denies it, and preserve the existing descriptor and
operand order.  This may add request/response bookkeeping and storage, but no
floating-point or GBP computation instances.

The first implementation keeps the existing AGU and one-entry output skid
buffer.  The delayed arbiter response for request N is used combinationally to
select either request N+1 or a retry of N in the same cycle.  A response that
cannot bypass to the consumer reserves the skid entry and stops further issue
until space is available.  This permits consecutive request-valid cycles on
the unchanged single SPM read port; it does not add a port, remote request, or
out-of-order data path.

Unit results are numerically unchanged.  The assembler's two 16-word operand
case completes in 19 cycles with the synchronous SPM model.  The BA pair
compute-subsystem regression changes from 755/535/1,048 cycles for first
direction, retained direction, and both directions to 603/535/896 cycles.
All 207 compute-subsystem checks, the complete PE regression, odd-address
realignment, read backpressure, and SPM bank-arbitration regressions pass.

The same-image 4x4 Region-0 run then completed in 186,037 cycles, down from
234,305 cycles after the LDLT-only optimization.  Allowing nonlinear-cache
maintenance writes to acquire the otherwise-idle shared writer during common
core arithmetic reduced the result again to 183,444 cycles.  This is 48.92
cycles per each of the unchanged 3,750 commands, or 20.44 commands per 1,000
cycles.  The matching simulator schedule is 46.2045 cycles per command, so the
remaining steady execution difference is 5.87%.

The remote scoreboard averages 0.73 live requests, has more than one live
request in 6.12% of aggregate PE-cycles, and reaches the configured peak of
eight.  Directly permitting two requests to the same remote PE was rejected by
the full-system regression: many requesters can then fill a producer's
16-entry fetch-request FIFO and create a forward request/response backpressure
cycle.  The current one-per-source rule bounds a 4x4 producer to at most 15
remote requests.  Response DATA stores also carry no transaction ID, so each
producer must continue serializing complete META/DATA/DONE responses.  Changing
this rule requires explicit producer credits or deeper deadlock-safe virtual
queues, not a scoreboard-only optimization.

### 9.4 Shared-lane packing experiment

Huber and canonical construction start in parallel and reuse the existing
twelve-request FMA interface.  The three Huber request slots are fixed to
logical slots 9, 10, and 11; the shared FP fabric subsequently compacts accepted
BA requests onto any physical lane not occupied by the common GBP core.
Responses therefore remain tag-routed and must not be decoded from the physical
result lane.

Two no-new-arithmetic experiments were evaluated and rejected.  Greedily
placing Huber requests into any unused frontend logical slot, together with
dependent Huber request chaining, passed numerical regressions but completed
the exact Region-0 workload in 188,470 cycles.  Restoring fixed logical slots
while retaining dependency chaining improved that result to 185,185 cycles.
Both are regressions from the 183,444-cycle staged-Huber baseline: 2.74% and
0.95%, respectively.

The packing opportunity is only 0.12% of aggregate PE-cycles.  Dependency
chaining reduces the isolated frontend from 197/148 to 190/141 cold/hot cycles
and the BA pair from 603/535/896 to 596/535/889 cycles, but advances different
PEs into NoC and variable phases at different times.  The resulting contention
and tail imbalance outweigh the local seven-cycle saving.  The accepted RTL
therefore keeps fixed Huber logical slots and registered transitions between
dependent Huber stages.  Reconsidering this optimization requires a scheduler
or NoC mechanism that controls global phase skew, not another local bypass.

### 9.2 `ldlt_solve_core` interface and timing contract

Module summary: `ldlt_solve_core` solves `A * X = B` for dimensions 1, 3, and 6
with up to seven RHS.  It is the only solver used by both message and belief
commands in the shared `gbp_compute_core`.

Responsibilities:

- Unpack the symmetric matrix and RHS on an accepted request.
- Optionally apply the requested diagonal loading.
- perform LDLT factorization, forward substitution, diagonal scaling, and
  backward substitution;
- report pivot failure, regularization, non-finite results, and minimum pivot;
- hold the packed response stable until the response handshake.

Important interface rules:

- A request is accepted only when `req_valid_i && req_ready_o`; input payloads
  are sampled on that edge.
- `req_ready_o` is asserted only while idle.  The solver has one transaction
  context and does not accept a second request before the first response is
  consumed.
- `rsp_valid_o` remains asserted with stable result and status until
  `rsp_ready_i` is sampled high.
- With `EXTERNAL_SHARED_ARITH_P=1`, FMA and divide requests use the existing
  tagged shared fabric.  A returned valid belongs to the outstanding solver
  operation selected by the solver controller; reset cancels that ownership.
- FMA lanes are fixed-latency and always-ready in the current fabric.  The
  divide request may wait for ready and is non-preemptive after acceptance.
- A controller optimization may issue the next dependent FMA using the current
  returned FMA result in the same cycle, but it must advance all lane-active,
  row/RHS index, and accumulation state atomically on the clock edge.
- Diagonal scaling contains independent row/RHS elements and may keep the
  existing FMA pipeline full with consecutive batches.  Issue and retirement
  indices remain ordered, and the final partial batch must not write inactive
  lanes.  Row/RHS decoding must use bounded compare/subtract logic rather than
  synthesizable division or modulo.

Corner cases and verification hooks: cover `dim=1`, `nrhs=1`, `dim=6`,
`nrhs=7`, identity/diagonal and non-diagonal SPD matrices, disabled and enabled
regularization, response backpressure, reset during an outstanding arithmetic
operation, and a pivot-failure input.  Unit profiling must distinguish useful
issue cycles from fixed arithmetic latency and controller-only cycles.

## 10. Runtime DRAM timing target

The exact 4x4 BA acceptance run must model the complete Region memory
boundary, not only a synthetic full-SPM cold preload. Before Region start, the
four existing tile DMA engines load only the aligned image sections named by
the generated Region manifest. After all PEs report both done and quiescent,
the same engines store the resident variable state and each unique physical
factor state to a distinct DRAM result area.

Both directions pass through Ramulator DDR4 timing. A load completes only
after its ordered AXI read response is consumed. A store becomes visible in
the backing memory only after Ramulator completes the WRITE request, and its
AXI `B` response remains pending until the DMA accepts it. The test compares
every stored word against the quiescent SPM image.

Acceptance reports section-load, GBP execution, result-store, and end-to-end
cycles separately, together with read/write request counts, retry counts,
completion latency, and AXI stall time. The first bounded target is the exact
Region-0 image and command schedule. Persistent three-Region DRAM ownership
and cross-Region image patching remain a separate target while the generated
manifest declares `target_runtime_complete=false`.

### Store-burst optimization target

The result-store path must no longer serialize one AW/W/B transaction for
every 64-bit SPM beat. It reuses the DMA load FIFO to collect a cacheline-
bounded burst of up to eight beats, emits one AW with the corresponding
`awlen`, streams the buffered W beats, and consumes one B response. No second
DMA FIFO or GBP arithmetic resource is added.

Acceptance requires correct address, data, strobe, and `wlast` behavior for
aligned, cacheline-crossing, partial-final, and backpressured transfers. The
exact Region-0 result-store word comparison must still pass. The performance
target is to reduce result-store latency from 112,593 cycles to below 60,000
cycles without changing the 183,444-cycle GBP execution result.
