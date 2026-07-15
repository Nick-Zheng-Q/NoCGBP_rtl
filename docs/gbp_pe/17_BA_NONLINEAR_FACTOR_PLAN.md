# BA nonlinear factor and region-image implementation specification

## 1. Target and acceptance criteria

The first RTL BA target is the existing `fr1desk_small` workload and the
configuration in `../simulator/config/_ba_region_fr1desk_small.yml`:

```text
20 camera variables, dimension 6
1216 landmark variables, dimension 3
3917 camera-landmark observation factors
3 resident regions, camera groups 7/7/6, halo_hops=1, k_local=1
FP32 RTL arithmetic
Huber loss, noise standard deviation 2.0, threshold 3.0
eta damping 0.4, beta 0.01, minimum linear iterations 8
relinearization reset epochs 3 and 8, displacement cap 1.5
region commit alpha 0.7
64 KiB SPM per PE, 16 PEs, 8 physical SRAM banks per PE
```

The existing simulator remains the system-level reference.  Small C++ golden
functions are used only for projection, Jacobian, robust weighting, canonical
block construction, and directed-message comparison.

Success requires:

1. Every resident image fits the 64 KiB/PE SPM and local node-ID ranges.
2. A factor computes both camera and landmark messages from the same input
   snapshot and commits both outputs once.
3. High-degree camera variables are processed by streaming adjacency entries;
   no degree-sized RTL arrays or degree-sized combinational muxes are allowed.
4. Remote source keys include source PE coordinates, source local node ID, and
   node type.
5. Unit tests cover 6-to-3 and 3-to-6 factor directions, robust weighting,
   high-degree scanning, backpressure, reset, and region quiescence.
6. The system test reaches the simulator convergence threshold under the same
   region schedule.  Exact cycle equality is not required.
7. DC meets the existing 500 MHz target, or reports a concrete failing path.

The old mapping file named by the simulator configuration is absent from the
local repository and server search.  A deterministic exported mapping must be
checked into the generated test artifacts before it can become a reproducible
gate.  Until then, mapping results must state which deterministic fallback was
used.

## 2. System behavior

Each region activation performs these operations:

```text
load region descriptors and PE-local image from DRAM
initialize scheduler valid/computed state
run factor and variable phases for k_local=1
drain completed-node notification walkers, fetch transactions, and NoC traffic
store modified variable and factor records to their global DRAM records
commit region results with commit_alpha
activate the next region
```

An observation can be present in more than one region.  It still has one
global DRAM factor record.  Region replicas load and store that record
sequentially; they are not independent factors.

Region completion is legal only when all of the following are empty or idle:

```text
compute command and result paths
completed-node FIFO and its adjacency notification walker
remote-fetch scoreboard and staging transactions
SPM read/write streams
NoC injection/ejection queues relevant to the PE
```

## 3. Node-header and adjacency interface

Node headers remain one 64-bit beat.  Existing low fields retain their current
positions.  The four low adjacency-count bits remain at bits `[18:15]`; seven
new high bits occupy `[62:56]`, producing an 11-bit count.  Bit 63 marks a BA
observation factor.

```text
bit  63       is_ba_observation
bits 62:56    adj_count[10:4]
existing      node_id, dof, adj_count[3:0], adj_base,
              state_base, and state_words fields
```

Header packing and unpacking must use package constants/functions rather than
repeating concatenation offsets in several modules.

The metadata scanner issues one adjacency entry at a time with ready/valid
backpressure.  `adj_edge_idx` and `adj_msg_slot` are 11 bits.  A zero-degree
node still produces one node-info transaction and no adjacency transaction.

`MAX_ADJ_COUNT=8` must not be increased to 2048.  All fixed arrays that use it
are temporary compatibility interfaces and must be removed from high-degree
paths.

## 4. Compute command interface

The compute command carries explicit input and output dimensions.  The generic
linear Gaussian core must not infer them from `factor_type` or `state_words`.
It also carries an explicit solve-mode field because the reference BA run uses
PartialPivLU behavior rather than the optional LDLT path.

For a variable command, messages are streamed and accumulated one at a time.
The command does not contain one descriptor per neighbor.

For a BA observation command:

```text
camera side dimension   6
landmark side dimension 3
one factor invocation produces both directed messages
both cavity inputs and old messages are captured before either output commits
```

## 5. BA state records

All sizes below count 32-bit words and are rounded to a whole 64-bit beat.

### Camera variable: 60 words

```text
fixed prior canonical eta/Lambda   27
current belief canonical eta/Lambda 27
current mean mu                     6
```

### Landmark variable: 22 words

```text
fixed prior canonical eta/Lambda    9
current belief canonical eta/Lambda 9
current mean mu                      3
padding                              1
```

The prior and current belief are separate storage.  A variable update starts
from the fixed prior, adds every incoming message, solves for `mu`, and writes
only the current belief and mean.

### BA observation factor: 72 words

```text
0..1    measured pixel
2       adaptive variance
3       eta damping
4       relinearization counter
5       relinearization generation
6..14   linearization point: camera6 + landmark3
15..16  predicted pixel
17..34  Jacobian, row-major 2x9
35..61  old/output camera message, 27 words
62..70  old/output landmark message, 9 words
71      padding
```

The factor stores the Jacobian and rebuilds canonical blocks during compute.
This avoids storing a 54-word canonical matrix but changes FP32 rounding versus
repeatedly rescaling stored canonical blocks.  The system convergence test is
therefore mandatory.

## 6. Nonlinear BA datapath

The supported factor model is the one used by the existing simulator.  The
datapath is explicitly staged:

```text
read camera/landmark means and observation
project landmark and calculate residual
calculate 2x9 Jacobian
calculate squared Mahalanobis residual and Huber weight
construct weighted canonical blocks
form both cavities from beliefs and old messages
solve eliminated landmark block for the camera message
solve eliminated camera block for the landmark message
apply damping/beta rules
write both messages and updated factor bookkeeping
```

The first implementation may share floating-point operators and take multiple
cycles.  It must use valid/ready interfaces and registered stage boundaries;
it must not form projection, robust weight, two matrix solves, and both message
updates in one combinational path.

## 7. Remote fetch and reverse lookup

A variable source returns current belief plus mean, at most 33 words.  A factor
source returns only the requested directed message, at most 27 words.

The staging allocation is:

```text
36 words per entry
32 entries
1152 total words
base word address 0x3b80 in a 16K-word PE SPM
```

These word addresses are interleaved over all eight SRAM banks.  Staging is not
a dedicated physical bank.

The reverse-index key is:

```text
source_x, source_y, source_local_node_id, source_is_factor
```

The table has 1024 buckets, supports at most 512 active remote source keys, and
stops after 32 probes.  An insertion or lookup that exceeds those limits is an
image-build or runtime error; it must not silently alias another source.

## 8. Completed-node notification path

Writeback does not latch all adjacency entries.  It enqueues a completed-node
record into a 16-entry FIFO.  An independent walker rereads that node's header
and adjacency list and emits one notification per cycle when the consumer is
ready.  Writeback backpressures compute completion when the FIFO is full.

The completed-node record contains node ID, node type, and any generation/phase
tag required to reject stale notifications.  It does not contain a degree-sized
neighbor array.

## 9. SPM image placement

The image builder allocates actual records rather than reserving every possible
header slot.  Local IDs remain:

```text
variables 128..511
factors   512..2047
```

Only active header beats are protected.  State, adjacency, reverse-index, and
staging records may use gaps left by inactive local IDs.  Every allocated
record is 64-bit aligned and cannot overlap an active header or staging record.

The image builder must report per PE and per region:

```text
active camera/landmark/factor counts
maximum variable degree
header, state, adjacency, reverse-index, and staging word counts
highest used word address and all free intervals
remote source-key count and maximum reverse-hash probe length
```

## 10. Verification order

1. Reproduce/export deterministic three-region mapping and record region/PE
   counts.
2. Run the image-capacity checker against 64 KiB/PE.
3. Test header pack/unpack and scanner counts 0, 8, 287, and 2047.
4. Test the streaming variable accumulator with more than eight messages.
5. Compare BA projection/Jacobian/Huber/canonical operations against C++ golden
   functions.
6. Test one BA factor locally in both directions, then with one remote side.
7. Test notification FIFO/walker backpressure and region drain.
8. Run small RTL region smoke tests, then `fr1desk_small` convergence.
9. Run subsystem DC followed by full PE DC at 500 MHz.

Any functional disagreement with the simulator stops RTL expansion until the
state layout, arithmetic convention, or schedule difference is understood.
