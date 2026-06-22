# GBP PE Compute Pipeline Slot Design

## 1. Purpose

This note defines a practical compute-pipeline proposal for `gbp_pe` after the current system-level tests reached near-full PE occupancy. The goal is to increase PE throughput by overlapping different node-update stages inside the compute path, without fully unrolling dim=6 arithmetic.

The proposal is intentionally limited to the compute path. It does not change the global factor/variable phase rule:

```text
factor phase:   factor nodes are schedulable
variable phase: variable nodes are schedulable
```

The main design point is:

```text
payload stays in compute-local staging slots;
pipeline stages pass small control tokens containing slot_id and metadata.
```

This avoids copying large Gaussian payloads through FF-heavy pipeline registers.

## 2. Current Evidence

Recent `line1000` / `lattice1000` system runs show:

```text
line1000 remote factors, 10 iterations:
  completed_cmds                 = 19980
  throughput                     = 0.031602 cmd/cycle
  compute_pipeline_busy_util avg = 99.66%
  factor cycles/node             ≈ 40.29
  variable cycles/node           ≈ 22.96
```

So the immediate problem is no longer lack of PE work. The problem is the latency and initiation interval of each compute command.

Core-state breakdown for `line1000 remote factors` shows:

```text
factor core:
  MSG_CAVITY ≈ 30.0%
  MSG_SOLVE  ≈ 17.4%
  MSG_SCHUR  ≈ 20.5%
  MSG_DAMP   ≈ 16.2%

variable core:
  BEL_MSG    ≈ 24.7%
  BEL_SOLVE  ≈ 30.6%
  BEL_RESULT ≈ 16.4%
```

The intended pipeline overlaps these stages across different nodes.

## 3. Non-goals

This document does not propose:

```text
1. Full dim=6 unroll with hundreds of FP lanes.
2. Per-edge old-message incremental belief update.
3. Approximate reciprocal or Newton refinement.
4. Factor and variable phase execution at the same time.
5. Using 4KB/PE of FFs as pipeline registers.
```

The 4KB/PE buffer discussed below is a compute-local staging SRAM / SPM-reserved region / small local SRAM-style buffer, not a pure FF pipeline register file.

## 4. Supported Dimensions and Counts

The compute unit supports:

```text
dim ∈ {1, 3, 6}
max dim = 6
max degree = 8
```

Useful scalar counts:

```text
P(d) = d * (d + 1) / 2
E(d) = d + P(d)

E(1) = 2
E(3) = 9
E(6) = 27
P(6) = 21
```

A dim=6 Gaussian message has:

```text
eta      = 6 FP32
L_packed = 21 FP32
total    = 27 FP32
```

## 5. Target Initiation Interval

The target for non-LDLT dim=6 stages is roughly:

```text
27 cycles / PE-command
```

Reason:

```text
BEL_MSG dim=6, degree=8:
  27 scalars * 8 incoming messages = 216 FP add operations
  216 / 8 add lanes = 27 issue cycles
```

This is an initiation-interval target, not a single-node latency target. Actual stage latency includes FP pipeline latency and drain cycles.

Later sections reserve one add/sub lane for BEL_RESULT when BEL_MSG and BEL_RESULT overlap. Under that static partition, BEL_MSG gets 7 add lanes and its issue target becomes:

```text
216 / 7 ≈ 31 cycles
```

So the practical V1b non-LDLT target is:

```text
~27 cycles for factor stages
~31 cycles for variable BEL_MSG when BEL_RESULT overlaps
```

## 6. Proposed Execution Resources

Per PE, add:

```text
8 x FP32 add/sub lanes
8 x FP32 FMA lanes
4KB V1a minimum or 8KB V1b target compute staging buffer
~256B control/context FFs
```

Keep existing LDLT resources private to the LDLT stage:

```text
8 x FP32 FMA lanes inside LDLT
1 x FP div/reciprocal pipeline inside LDLT
```

LDLT-private lanes are not shared with SCHUR/DAMP/BEL_MSG in this proposal. If LDLT and SCHUR shared the same FMA lanes, the stage pipeline would serialize and lose most of its benefit.

## 7. Lane Sizing Rationale

### 7.1 CAVITY

Formula:

```text
cavity = factor_o + belief_o - old_msg
```

For dim=6:

```text
ops = 2 * E(6) = 54 add/sub operations
```

To target 27 issue cycles:

```text
54 / 27 = 2 add/sub lanes
```

### 7.2 SCHUR

Use FMA form:

```text
acc[k] = factor_self[k]
acc[k] -= L_io[row] * solve_X[col]
```

For dim=6:

```text
outputs    = E(6) = 27
terms/out  = dim_o = 6
ops        = 27 * 6 = 162 FMA operations
```

To target 27 issue cycles:

```text
162 / 27 = 6 FMA lanes
```

SCHUR also requires local slot / operand RF access to feed six FMA lanes per cycle. It must not fetch lane operands directly from main SPM banks during execution.

Implementation detail: if one output scalar is accumulated serially on one lane for all six dot-product terms, 27 outputs over 6 lanes take about:

```text
ceil(27 / 6) * 6 = 30 issue cycles
```

A cross-lane reduction can approach the 27-cycle lower bound but needs extra reduction hardware/control. V1 should use lane-local serial FMA accumulation first and budget SCHUR as roughly 30 issue cycles. Cross-lane reduction is a later optimization because it only improves the issue target from about 30 cycles to about 27 cycles.

### 7.3 DAMP

Formula:

```text
diff = old - raw
out  = raw + damping * diff
```

For dim=6:

```text
27 sub operations
27 FMA operations
```

To target about 27 issue cycles:

```text
1 add/sub lane
1 FMA lane
```

### 7.4 BEL_MSG

Formula:

```text
belief = prior + Σ incoming messages
```

For dim=6, degree=8:

```text
27 scalars * 8 messages = 216 add operations
```

To target 27 issue cycles:

```text
216 / 27 = 8 add/sub lanes
```

### 7.5 BEL_RESULT

If belief solve only computes:

```text
mu = Lambda^{-1} eta
```

then BEL_RESULT needs mainly:

```text
diff = mu_new - mu_old
residual += diff * diff
```

For dim=6 this is small compared with BEL_MSG:

```text
6 sub
6 mul/FMA
5 add reduction
```

A minimal BEL_RESULT stage can use:

```text
1 add/sub lane
1 FMA lane
```

The critical BEL_RESULT output is the updated belief payload. If residual is only used for convergence reporting or debug, residual reduction may be delayed or reported through a tagged side result, as long as writeback correctness and residual tagging are preserved. Residual computation should not unnecessarily block belief writeback.

## 8. Phase-based Static Lane Partition

The first implementation should use static lane partition by phase. Avoid dynamic multi-client issue in V1.

Important: lane counts below describe arithmetic issue capacity only. A true stage-overlap pipeline also needs enough slots to keep multiple commands in flight. A two-slot prototype can validate token/slot correctness, but it cannot sustain the four factor stages shown below at a 27-cycle II.

### 8.1 Factor Phase

```text
add/sub lanes:
  lane 0-1 : CAVITY
  lane 2   : DAMP diff
  lane 3-7 : spare / clock gated

FMA lanes:
  lane 0-5 : SCHUR
  lane 6   : DAMP out
  lane 7   : spare / clock gated
```

This supports concurrent factor-stage execution:

```text
node A: CAVITY
node B: LDLT
node C: SCHUR
node D: DAMP
```

### 8.2 Variable Phase

Use a static partition that leaves one add/sub lane for BEL_RESULT when BEL_MSG and BEL_RESULT overlap:

```text
add/sub lanes:
  lane 0-6 : BEL_MSG accumulation
  lane 7   : BEL_RESULT diff / residual add

FMA lanes:
  lane 0   : BEL_RESULT residual multiply/FMA
  lane 1-7 : spare / clock gated
```

With this partition, dim=6 degree=8 BEL_MSG issue time becomes:

```text
216 add operations / 7 lanes = 30.9 issue cycles
```

If the design chooses to serialize BEL_RESULT after BEL_MSG, all 8 add lanes may be assigned to BEL_MSG and BEL_MSG returns to the 27-cycle compute target. The default V1b pipeline assumes the 7+1 split because it preserves overlap.

This supports concurrent variable-stage execution:

```text
node A: BEL_MSG
node B: LDLT
node C: BEL_RESULT
```

## 9. Token and Slot Model

Pipeline stages move tokens, not payloads.

A token contains:

```text
valid
slot_id
op_type               // factor message or variable belief
node_id
factor_id/op_id
dim_i/dim_o
degree
result/writeback address metadata
flags                 // regularize, nan_guard, fail, stream_error, etc.
```

Approximate token/context size:

```text
~256 bits/context
8 contexts ≈ 2048 bits ≈ 256 bytes FF
```

Large FP payloads remain in the staging slot.

Each stage interface is ready/valid:

```text
in_valid
in_ready
in_token
out_valid
out_ready
out_token
```

A stage may hold a token until its output token is accepted. The slot is freed only after the final writeback/response stage is done.

## 10. Slot Count Requirements

Slot count limits pipeline throughput. A slot is allocated at READ and is not freed until WRITEBACK consumes the final result. Therefore the number of live slots must be at least the number of long-latency stages that should overlap.

### 10.1 Factor Slot Count

A true factor stage pipeline overlaps:

```text
CAVITY / LDLT / SCHUR / DAMP
```

Minimum slot count:

```text
4 factor slots
```

Preferred slot count with READ and WRITEBACK overlap:

```text
5 factor slots
```

If factor stage latency is roughly:

```text
CAVITY 27 + LDLT 27 + SCHUR 30 + DAMP 27 ≈ 111 cycles
```

then two slots impose a slot-count throughput bound of:

```text
II >= 111 / 2 ≈ 55 cycles
```

So two slots are useful for a correctness prototype, but they are not enough for the 27-cycle stage-overlap target.

### 10.2 Variable Slot Count

A true variable stage pipeline overlaps:

```text
BEL_MSG / LDLT / BEL_RESULT
```

Minimum slot count:

```text
3 variable slots
```

Preferred slot count with READ and WRITEBACK overlap:

```text
4 variable slots
```

### 10.3 Versioned Goals

Use explicit implementation goals:

```text
V1a correctness prototype:
  2 slots
  4KB staging
  existing arithmetic or minimal wrappers
  goal: prove token/slot correctness
  no claim of true 27-cycle stage-pipeline II

V1b true stage-overlap pipeline:
  factor >= 4 slots, preferably 5
  variable >= 3 slots, preferably 4
  8 add/sub + 8 FMA non-LDLT fabric
  LDLT-private solve core
  goal: overlap CAVITY/LDLT/SCHUR/DAMP or BEL_MSG/LDLT/BEL_RESULT

V1c bandwidth-balanced version:
  wider or more banked staging fill path
  stronger prefetch/read engine
  goal: reduce dim=6 SPM/staging fill bottleneck
```

## 11. Factor Slot Layout and Lifetime

### 11.1 Factor Slot Payload

A factor slot should hold the following dim=6 maximum payloads:

```text
static inputs:
  factor_eta      6 FP32
  factor_L_ii     21 FP32
  L_io_dense      36 FP32
  old_msg         27 FP32
  subtotal        90 FP32

cavity / solve input:
  cav_L           21 FP32
  RHS             42 FP32
  subtotal        63 FP32

solve output:
  solve_X         42 FP32

message output:
  raw_msg         27 FP32
  damped_msg      27 FP32 optional
```

If `damped_msg` can be consumed directly by the response/writeback queue, it does not need long-lived storage. For a simple V1 slot, reserve space for it.

Upper slot estimate:

```text
90 + 63 + 42 + 27 = 222 FP32 without separate long-lived damped_msg
222 * 32 = 7104 bits = 888 bytes
```

With alignment, tags, and small skid space:

```text
~1.2KB per factor slot
2 slots ≈ 2.4KB for V1a correctness prototype only
4 slots ≈ 4.8KB before extra banking/debug margin
5 slots ≈ 6.0KB before extra banking/debug margin
```

### 11.2 Factor Slot Lifetime

```text
ALLOC slot
  READ fills static inputs
  CAVITY reads static inputs and writes cav_L/RHS
  LDLT reads cav_L/RHS and writes solve_X
  SCHUR reads static inputs + solve_X and writes raw_msg
  DAMP reads raw_msg + old_msg and writes damped_msg / response payload
  WRITEBACK consumes result
FREE slot
```

Stage boundaries pass only token fields such as `slot_id`, `dim`, and flags.

## 12. Variable Slot Layout and Lifetime

### 12.1 Variable Slot Payload

For streaming accumulation:

```text
acc eta/L        27 FP32
current msg buf  27 FP32
next msg buf     27 FP32 optional
mu_old           6 FP32
solve_mu         6 FP32
result eta/L/mu  33 FP32
```

Total with current and next message buffers:

```text
126 FP32
126 * 32 = 4032 bits = 504 bytes
```

Two variable slots:

```text
~1.0KB raw payload
~1.5KB with alignment and simple FIFOs
```

A current/next message buffer is a simple streaming design, but it does not by itself guarantee 27~31 cycle BEL_MSG command II with the current 64-bit SPM fill path. For dim=6:

```text
one message = 27 FP32
SPM fill at 2 FP32/cycle ≈ 14 cycles/message
7-lane BEL_MSG consume ≈ 4 cycles/message
```

So BEL_MSG compute time after operands are staged can be about 31 cycles, while command II including fill can be much larger unless messages are prefetched or the fill path is widened.

If the implementation fully decouples input reads by storing prior plus all degree-8 messages:

```text
prior + 8 messages = 243 FP32 = 972 bytes
```

Then a slot can approach:

```text
~1.3KB to 1.5KB per slot
2 slots ≈ 2.7KB to 3.0KB for V1a correctness prototype only
3 slots ≈ 3.9KB to 4.5KB before extra banking/debug margin
4 slots ≈ 5.2KB to 6.0KB before extra banking/debug margin
```

### 12.2 Variable Slot Lifetime

```text
ALLOC slot
  READ initializes acc from prior and fills message buffer/FIFO
  BEL_MSG streams incoming messages into acc
  LDLT reads acc_L/acc_eta and writes solve_mu
  BEL_RESULT reads solve_mu + mu_old and writes belief result/residual
  WRITEBACK consumes result
FREE slot
```

BEL_SOLVE should use one RHS for belief update:

```text
mu = Lambda^{-1} eta
```

Do not reserve 7 RHS for variable belief unless the design later needs explicit covariance/inverse output.

## 13. Staging Buffer Size

Use two capacity targets.

```text
4KB/PE V1a minimum:
  enough for the two-slot correctness prototype
  no claim of full 27-cycle stage-overlap II
  not the default target for true stage-overlap pipeline

8KB/PE V1b target:
  recommended target for true stage-overlap pipeline
  supports factor >=4 slots, preferably 5, with practical alignment/banking margin
  supports variable >=3 slots, preferably 4, with practical alignment/banking margin
  keeps payload in staging rather than FF pipeline registers
```

The staging buffer should be implemented as a compute-local SRAM-style buffer, small local memory, or an SPM-reserved region with suitable read/write access. It should not be implemented as several KB of FF pipeline registers.

Factor sizing example:

```text
factor raw slot upper ≈ 888B
4 raw slots ≈ 3.5KB
5 raw slots ≈ 4.3KB
with alignment/banking/tag margin: 6KB~8KB is safer
```

Variable sizing example:

```text
streaming variable slot ≈ 0.5KB raw
fully decoupled variable slot ≈ 1.3KB~1.5KB
3~4 variable slots fit in 4KB if tightly organized; 8KB gives margin
```

If future designs execute factor and variable pipelines concurrently, use at least:

```text
8KB/PE full-duplex staging target
```

## 14. SPM and Staging Bandwidth

The stage lanes assume operands are already in local slot storage. Main SPM should fill slots ahead of execution.

Capacity is not enough; local slot bandwidth also matters. SCHUR and BEL_MSG should not repeatedly read/write the main SPM per scalar operation.

Required local access patterns:

```text
SCHUR:
  needs up to 6 L_io scalars and 6 solve_X scalars per issue cycle
  should read from a slot-local operand RF or a sufficiently banked staging slot

BEL_MSG:
  should keep the 27-scalar accumulator in local registers during accumulation
  message scalars stream from staging/FIFO into the 7 or 8 add lanes
  avoid SRAM read-modify-write of the accumulator on every scalar add
```

Thus the slot design needs local operand RFs or banked staging read ports near the arithmetic lanes.

### 14.1 Capacity Layer vs Execution Layer

Use two levels of local storage:

```text
staging slot SRAM / SPM-reserved slot:
  stores the full command payload across stages
  owns lifetime from ALLOC to FREE
  optimized for capacity and multi-stage persistence

stage-local operand RF / registers:
  stores the hot operands for the currently executing stage
  feeds arithmetic lanes without returning to main SPM for every scalar
  optimized for per-cycle read/write bandwidth
```

Required execution-layer structures:

```text
SCHUR operand RF:
  L_io_dense   36 FP32
  solve_X      42 FP32
  factor_self  27 FP32 or accumulator init source
  output/acc   27 FP32

BEL_MSG local accumulator:
  acc          27 FP32 register array
  message FIFO / slice buffer feeding 7 or 8 add lanes

CAVITY/DAMP local slices:
  enough registers/FIFOs to stream E(d) scalars through assigned lanes
```

The staging slot is the capacity layer; the operand RF is the execution layer. V1 should not implement SCHUR or BEL_MSG as per-scalar staging-SRAM read-modify-write loops.

For variable BEL_MSG, the intended data movement is:

```text
READ:
  initialize local acc RF from prior eta/L

BEL_MSG:
  stream message scalars into 7 or 8 add lanes
  update local acc RF
  do not read-modify-write acc eta/L through staging SRAM every scalar

WRITEBACK:
  write final acc RF contents back to the owning slot or directly to variable state
```

For SCHUR, the intended data movement is:

```text
LOAD_EXECUTION_RF:
  copy L_io_dense / solve_X / output accumulator init from the slot

SCHUR:
  feed six FMA lanes from the execution RF
  keep partial sums in execution RF/registers

WRITEBACK_TO_SLOT:
  write raw_msg to the factor slot for DAMP
```

Dim=6 input pressure is high:

```text
factor initial operands: roughly O(100) FP32 words per command
variable degree=8 input: prior + 8 messages = 243 FP32 words
```

With current 64-bit beats:

```text
1 beat = 2 FP32 words
```

A variable degree=8 dim=6 input stream alone requires:

```text
243 / 2 ≈ 122 cycles at 1 beat/cycle
```

Therefore the final pipeline II is:

```text
II = max(non_LDLT_compute_II,
         LDLT_II,
         SPM_or_staging_bandwidth_II,
         slot_availability,
         control_writeback_overhead)
```

The 4KB staging buffer hides latency and provides local operand reuse. It does not create unlimited bandwidth. If dim=6 degree=8 becomes the main target, the SPM/staging read bandwidth must be revisited.

## 15. Expected Bottlenecks by Dimension

### dim=1

Non-LDLT stages become short:

```text
CAVITY/BEL_MSG/DAMP/SCHUR all small
```

Likely bottlenecks:

```text
LDLT fixed overhead
control overhead
stream setup
writeback/response overhead
```

### dim=3

Non-LDLT stages are below about 10 cycles with the proposed lanes. This is likely the most balanced case if LDLT is also moderate.

### dim=6

Non-LDLT stages target about 27-cycle II:

```text
CAVITY ≈ 27 issue cycles
SCHUR  ≈ 27 issue cycles
DAMP   ≈ 27 issue cycles
BEL_MSG degree=8 ≈ 27 issue cycles
```

Likely bottlenecks:

```text
LDLT dim=6 latency
SPM/staging bandwidth
```

## 16. Area and Power Estimate

New arithmetic:

```text
8 x FP32 add/sub lane
8 x FP32 FMA lane
```

Existing arithmetic kept:

```text
8 x LDLT-private FP32 FMA lane
1 x LDLT-private div/reciprocal
```

Arithmetic-only estimate:

```text
FP arithmetic datapath area roughly doubles relative to current LDLT-centered execution resources.
```

Full compute subsystem estimate should include:

```text
lane input/output muxes
stage partition logic
staging buffer ports
slot address generators
valid/ready control
clock gating
control contexts
```

So a safer full compute-subsystem estimate is:

```text
~2x to 3x current compute subsystem area/power for this pipeline version
```

Power control is required:

```text
per-lane valid gating
phase-based lane gating
dim-based lane gating
idle slot/stage clock gating
```

## 17. Backpressure and Ordering Rules

Required intra-slot rules:

```text
1. A slot cannot be freed until writeback/response has consumed the final result.
2. A token cannot advance unless the next stage accepts it.
3. A stage that has produced data into a slot must not overwrite that slot field until the owning token leaves the dependent stage.
4. LDLT accepts one token only when it can reserve its output field in the slot.
5. Writeback completion clears the slot and releases the node context.
```

Required cross-slot hazard rules:

```text
1. Each command has a conservative architectural read_set and write_set over message/belief state.
2. Do not issue if new.write_set intersects any in-flight read_set or write_set.
3. Do not issue if new.read_set intersects any in-flight write_set.
4. Writeback clears the relevant busy entries only after the architectural SPM update is committed.
```

The first RTL implementation does not need a general set-intersection CAM. It may use conservative busy bits:

```text
factor phase:
  busy by factor_id, or by all message ids touched by the factor command
  this is conservative but prevents old_msg read/write overlap hazards

variable phase:
  busy by variable node_id
```

This is required because two in-flight factor commands may otherwise read and write related old messages in the same phase and change the intended phase semantics.

Phase boundary rule:

```text
A phase transition is allowed only when all in-flight tokens of the current phase have committed writeback and released their busy entries.

factor -> variable:
  all factor message writebacks committed

variable -> factor:
  all variable belief writebacks committed
```

Factor and variable phases still enforce phase ordering at scheduler level. This pipeline only overlaps nodes within the same active phase.

## 18. First Implementation Recommendation

Do not implement the entire design in one patch. Recommended sequence:

```text
Step 1a:
  Implement a 2-slot token/slot skeleton with existing arithmetic.
  Validate allocation, token movement, writeback, free, and busy/hazard rules.
  Do not claim true stage-pipeline II from this step.

Step 1b:
  Implement factor READ -> CAVITY -> LDLT -> SCHUR -> DAMP token flow with 2 slots.
  Validate lifetime, hazards, phase drain, and writeback correctness.

Step 1c:
  Extend to at least 4 factor slots and 3 variable slots.
  Add occupancy counters and measure whether slot count is enough for stage overlap.

Step 2:
  Add static lane-partitioned 8 add/sub + 8 FMA stage resources.

Step 3:
  Implement variable READ -> BEL_MSG -> LDLT -> BEL_RESULT token flow.

Step 4:
  Measure dim=1/3/6 and decide whether LDLT or SPM/staging bandwidth needs the next upgrade.
```

## 19. Required Microarchitecture Blocks

The next design step should specify these RTL blocks before implementation:

```text
slot table:
  slot valid/free state
  phase/op type
  payload base offsets
  owner node/factor id

token FIFOs / skid buffers:
  READ->CAVITY/BEL_MSG
  CAVITY/BEL_MSG->LDLT
  LDLT->SCHUR/BEL_RESULT
  SCHUR->DAMP
  DAMP/BEL_RESULT->WRITEBACK

stage FSMs:
  READ fill FSM
  CAVITY stage FSM
  LDLT token adapter
  SCHUR stage FSM with lane-local serial accumulation
  DAMP stage FSM
  BEL_MSG stage FSM with local accumulator
  BEL_RESULT stage FSM
  WRITEBACK/free FSM

operand RFs:
  SCHUR RF for L_io, solve_X, factor_self, accumulators
  BEL_MSG accumulator registers and message slice FIFO

busy scoreboard:
  conservative factor busy tracking
  variable node busy tracking
  phase drain counter
```

The payload path should be slot/RF based; token FIFOs should not carry large FP arrays.

## 20. Validation Plan

Before and after each step, run:

```text
unit:    compute unit / LDLT tests
system:  mesh_small_gbp_10node
system:  line1000 local and remote factors
system:  lattice1000 local and remote factors
```

Required performance counters:

```text
per-stage token accepted count
per-stage busy cycles
per-stage stall cycles by downstream backpressure
slot occupancy
slot allocation stalls
SPM fill cycles per slot
LDLT token latency and II
non-LDLT lane issue count
```

Correctness must continue to be checked at commit points:

```text
SPM writeback result
node done event
MAE trend for synthetic datasets
```

## 21. Summary

The proposed V1 compute pipeline is:

```text
8 add/sub lanes + 8 FMA lanes for non-LDLT stages
LDLT-private 8 FMA lanes + 1 div/reciprocal
4KB/PE V1a minimum or 8KB/PE V1b target compute staging buffer
small FF token/context pipeline
phase-based static lane partition
slot_id token flow instead of payload copying
```

This balances the main non-LDLT dim=6 stages to about:

```text
~27-cycle initiation interval
```

Final throughput remains bounded by:

```text
max(non-LDLT compute, LDLT solve, SPM/staging bandwidth, control overhead)
```
