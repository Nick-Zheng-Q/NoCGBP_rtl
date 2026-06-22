# High-Degree Node Streaming Support

## 1. Problem

Current GBP PE documents and RTL assume:

```text
MAX_DEGREE = 8
```

This is acceptable for line and lattice graphs:

```text
line:    variable degree <= 2, factor degree = 2
lattice: variable degree <= 4, factor degree = 2
```

It is not sufficient for BA-style or other irregular graphs, where one variable may connect to hundreds or thousands of factors.

The problem is not the arithmetic dimension. The problem is representing and consuming all incoming messages for one high-degree node without allocating:

```text
MAX_DEGREE * E(dim)
```

storage and fixed ports for every node.

---

## 2. Goal

Support high-degree variable nodes by changing variable belief construction from fixed neighbor slots to streaming accumulation:

```text
acc = prior
for each incoming message of this variable:
    acc += incoming_message
belief = acc
mu = solve(acc.L, acc.eta)
```

The hardware should keep fixed compute width:

```text
accumulator width = E(dim)
message staging width = one message or small FIFO
```

The hardware should not require the graph-level maximum degree to fit into a fixed per-node message array.

---

## 3. Scope

In scope:

| Area | Change |
|------|--------|
| Metadata | Add or formalize adjacency `base/count` for variable nodes |
| SPM layout | Store variable incoming message references in a contiguous adjacency/message list |
| Scheduler | Schedule by node readiness, not by fixed neighbor-slot fullness |
| Scoreboard / prefetch | Stream all messages for one node using `base/count` |
| Compute | Accumulate messages into one `E(dim)` accumulator |
| Tests | Add high-degree variable cases beyond degree 8 |

Review-only neighbors:

| Area | Reason |
|------|--------|
| NoC staging | Remote messages must still resolve to the correct source message |
| Response collector | Multiple responses for the same consumer node need edge/message identity |
| Writeback | Variable belief writeback is still one per variable update |

Out of scope for the first implementation:

```text
1. High-degree factor nodes with dense multi-variable factors.
2. Per-edge old-message incremental belief update.
3. Dynamic memory allocation in RTL.
4. Running factor and variable phases at the same time.
5. Changing LDLT arithmetic.
```

The first target is high-degree variable belief accumulation.

---

## 4. Current Fixed-Degree Model

The current design treats degree as a small bounded field:

```text
node header
  degree <= 8
  adjacency slot 0
  adjacency slot 1
  ...
  adjacency slot 7
```

This makes small graphs simple:

```text
1. The host writes up to 8 adjacency entries per node.
2. The scheduler checks whether required messages are ready.
3. The compute path reads a bounded number of messages.
4. BEL_MSG accumulates at most 8 messages.
```

The cost is that a graph with degree greater than 8 cannot be represented without splitting nodes or changing the RTL limit.

Increasing `MAX_DEGREE` directly is not a good fix:

```text
MAX_DEGREE = 1024
```

would inflate metadata, staging storage, scoreboard state, and tests for all nodes, including normal low-degree nodes.

---

## 5. Proposed Data Model

### 5.1 Node Header

Each local variable node should carry an adjacency range:

```systemverilog
typedef struct packed {
    logic [NODE_ID_W-1:0]      global_node_id;
    logic [LOCAL_IDX_W-1:0]    local_index;
    logic [DIM_W-1:0]          dim;
    logic [ADJ_ADDR_W-1:0]     adj_base;
    logic [ADJ_COUNT_W-1:0]    adj_count;
    logic [SPM_ADDR_W-1:0]     prior_base;
    logic [SPM_ADDR_W-1:0]     belief_base;
} variable_header_t;
```

| Field | Meaning |
|-------|---------|
| `global_node_id` | Global graph id used by host-side graph construction and remote routing tables |
| `local_index` | Compact local variable index inside this PE |
| `dim` | Variable dimension, currently 1/3/6 |
| `adj_base` | First adjacency entry for this variable |
| `adj_count` | Number of incoming message references |
| `prior_base` | SPM address of prior Gaussian |
| `belief_base` | SPM address for variable belief writeback |

`adj_count` must support the largest expected variable degree for target datasets. A 16-bit count is enough for degree up to 65535.

### 5.2 Adjacency Entry

Each adjacency entry describes one incoming message that contributes to the variable belief:

```systemverilog
typedef struct packed {
    logic [NODE_ID_W-1:0]      src_global_node_id;
    logic [NODE_ID_W-1:0]      dst_global_node_id;
    logic [EDGE_ID_W-1:0]      edge_id;
    logic [PE_ID_W-1:0]        owner_pe;
    logic [SPM_ADDR_W-1:0]     local_msg_base;
    logic                      is_remote;
    logic [REMOTE_KEY_W-1:0]   remote_key;
} variable_adj_entry_t;
```

| Field | Meaning |
|-------|---------|
| `src_global_node_id` | Factor node that produced the incoming message |
| `dst_global_node_id` | Consumer variable node |
| `edge_id` | Stable graph edge/message identity |
| `owner_pe` | PE that owns the message storage if remote |
| `local_msg_base` | SPM address when the message is local or already staged |
| `is_remote` | Selects local SPM read or remote fetch path |
| `remote_key` | Lookup key for remote request/response matching |

The adjacency list stores global ids because a PE should not need to know another PE's local node index. Host initialization maps global ids to local SPM addresses and remote routing entries.

### 5.3 Message Storage

Incoming messages are not stored inside the variable node header. They are stored in one of two places:

```text
local message:
  factor-owned edge/message slot in local SPM

remote message:
  local staging slot after NoC fetch response
```

The variable adjacency entry points to the message location or to the information needed to fetch it.

---

## 6. Variable Streaming Accumulation Flow

### 6.1 BEL_MSG Flow

```text
1. Scheduler selects a ready variable node.
2. Read variable header.
3. Initialize accumulator from prior:
     acc_eta = prior_eta
     acc_L   = prior_L
4. Set adj_ptr = adj_base.
5. Repeat adj_count times:
     a. Read adjacency entry.
     b. If local, read message from local SPM.
     c. If remote, issue fetch and wait for response/staging.
     d. Add message into accumulator.
     e. adj_ptr++.
6. Run LDLT solve using acc_L and acc_eta.
7. Write belief and mu to variable state.
8. Notify dependent factor messages for the next factor phase.
```

### 6.2 Accumulator Width

The accumulator is fixed by `dim`, not by degree:

```text
E(1) = 2
E(3) = 9
E(6) = 27
```

For dim=6:

```text
acc_eta[6]
acc_L_packed[21]
```

Only one accumulator is required per active variable update slot.

### 6.3 Throughput

For degree `D` and message scalar count `E(dim)`, the add operation count is:

```text
D * E(dim)
```

With 8 add lanes, compute issue cycles are approximately:

```text
ceil(D * E(dim) / 8)
```

For dim=6:

| Degree | Adds | 8-lane issue cycles |
|--------|------|---------------------|
| 8 | 216 | 27 |
| 32 | 864 | 108 |
| 128 | 3456 | 432 |
| 1024 | 27648 | 3456 |

High degree becomes a longer streaming command, not an unsupported graph case.

---

## 7. Scheduler Rules

The scheduler should keep one pending bit per local variable index:

```text
var_pending[local_var_index]
var_done_in_phase[local_var_index]
```

It should not allocate one pending bit per edge.

A variable is schedulable when:

```text
var_pending[index] == 1
var_done_in_phase[index] == 0
current_phase == VARIABLE_PHASE
variable_in_flight[index] == 0
```

When selected:

```text
variable_in_flight[index] = 1
```

When writeback commits:

```text
variable_in_flight[index] = 0
var_done_in_phase[index] = 1
```

At phase transition:

```text
var_done_in_phase[*] = 0
```

Phase transition is allowed only after all in-flight variable updates from the current phase have committed.

---

## 8. Scoreboard and Fetch Changes

### 8.1 Current Limitation

The current fixed-degree approach can treat each neighbor slot as a small finite set:

```text
slot 0 ready
slot 1 ready
...
slot 7 ready
```

That does not scale to high-degree variables.

### 8.2 Required Behavior

For streaming variables, the scoreboard/prefetch path must track progress through an adjacency range:

```text
node_id
adj_base
adj_count
adj_index
accumulator_slot
outstanding_remote_count
```

Each active variable update owns a cursor:

```text
current_adj_addr = adj_base + adj_index
```

The update completes BEL_MSG only when:

```text
adj_index == adj_count
all accepted remote responses have been consumed
all local message reads have been accumulated
```

### 8.3 Remote Response Matching

A remote response must identify the message, not only the consumer node.

At minimum, the response path needs:

```text
consumer_global_node_id
src_global_node_id or edge_id
message_direction
request_tag
```

The collector must write the response into the staging slot associated with the request tag. If multiple remote messages target the same consumer variable, they must not overwrite each other.

---

## 9. SPM Layout

### 9.1 Recommended Layout

Use separate arrays for compact access:

```text
variable headers
factor headers
adjacency entries
local factor-owned messages
variable beliefs
remote staging entries
```

For high-degree support, the adjacency list should be contiguous:

```text
adjacency_entries[adj_base + 0]
adjacency_entries[adj_base + 1]
...
adjacency_entries[adj_base + adj_count - 1]
```

This lets the read path issue burst-like reads through the adjacency list.

### 9.2 Message Ownership

Factor-to-variable messages should remain stored in factor-owned edge slots when local:

```text
factor-owned message slot:
  message for edge/direction
```

Variable belief state should remain in variable state:

```text
variable state:
  belief eta/L
  mu
  convergence metadata
```

Do not store factor-to-variable message results directly inside variable state. The variable update consumes messages and produces belief.

### 9.3 Bank Placement

To reduce bank conflicts, place high-traffic data in different banks where possible:

| Data | Access Pattern | Preferred Placement |
|------|----------------|---------------------|
| Variable headers | One read per variable update | Header bank or compact header region |
| Adjacency entries | Sequential scan | Banked or interleaved adjacency region |
| Messages | Sequential message reads | Interleaved message region |
| Accumulator | Repeated add updates | Local registers, not SPM read-modify-write |
| Belief writeback | One write per variable update | Variable state region |

The accumulator should stay in compute-local registers or a small local buffer while accumulating one node.

---

## 10. Compute Path Changes

### 10.1 BEL_MSG Stage

The BEL_MSG stage should accept a stream of message scalars:

```text
message_valid
message_ready
message_scalar_index
message_data
message_last_for_node
```

It updates the active accumulator:

```text
acc[message_scalar_index] += message_data
```

The scalar index wraps from `E(dim)-1` to `0` for each message.

### 10.2 LDLT Interface

After accumulation completes, the solve input is:

```text
A = acc_L
B = acc_eta
```

Variable belief solve needs one RHS for `mu`:

```text
mu = inverse(acc_L) * acc_eta
```

It does not need the 7-RHS factor-message solve path unless marginal covariance is explicitly requested.

### 10.3 Writeback

Writeback commits:

```text
belief_eta = acc_eta
belief_L   = acc_L
mu         = solve_mu
residual   = optional convergence metric
```

Residual reporting must be tagged with the variable node id and iteration/phase if it is accumulated outside the critical writeback path.

---

## 11. Factor Path

The first implementation may keep factor node degree bounded by the existing limit.

Reason:

```text
pairwise factors dominate line/lattice and many BA factor graphs;
variable degree is the storage and accumulation pressure point.
```

If high-degree factor nodes are required later, they should use a separate design review because factor update cost includes dense cross terms and factor-specific math, not only message summation.

---

## 12. Verification Plan

### 12.1 Unit Tests

Add tests for the streaming accumulator:

| Test | Purpose |
|------|---------|
| degree 1 | Smallest normal variable |
| degree 8 | Matches current fixed-degree limit |
| degree 9 | First case that old fixed-degree model cannot represent |
| degree 32 | Moderate high-degree case |
| degree 1024 | Stress count/cursor handling |

Each test should compare:

```text
acc = prior + sum(messages)
mu = solve(acc_L, acc_eta)
```

against a C++ reference model.

### 12.2 System Tests

Add graph-level tests:

```text
star_9
star_32
star_1024
BA small graph with one high-degree variable
```

The testbench should verify by reading SPM state after each iteration boundary, not by whitebox inspection of internal slots.

### 12.3 Assertions

Useful RTL assertions:

```systemverilog
// Cursor does not pass the declared adjacency count.
assert property (@(posedge clk) disable iff (reset)
  active_var_update |-> adj_index <= adj_count
);

// A remote response is consumed only by the request tag owner.
assert property (@(posedge clk) disable iff (reset)
  remote_rsp_fire |-> rsp_tag_valid[remote_rsp_tag]
);

// A variable cannot be issued twice while already in flight.
assert property (@(posedge clk) disable iff (reset)
  issue_variable |-> !variable_in_flight[issue_var_index]
);
```

---

## 13. Implementation Sequence

### 13.1 Step 1: Document Existing Layout

Confirm current fields for:

```text
variable header
factor header
adjacency entry
message slot
remote staging slot
```

Update `02_SPM_AND_METADATA.md` with the current fixed-degree layout before changing RTL.

### 13.2 Step 2: Add Adjacency Range Fields

Add or formalize:

```text
adj_base
adj_count
```

for variable nodes.

Keep the existing fixed-degree path working during this step.

### 13.3 Step 3: Add Streaming BEL_MSG Accumulator

Add a BEL_MSG mode that consumes a message stream and updates one accumulator.

Validation target:

```text
degree 1/8/9/32 unit tests pass
```

### 13.4 Step 4: Change Scoreboard/Prefetch Cursor

Change variable message collection from fixed slots to an adjacency cursor:

```text
adj_index = 0 ... adj_count-1
```

Local and remote messages must enter the same accumulator interface.

### 13.5 Step 5: Add High-Degree System Tests

Add `star_N` and small BA-style tests.

Validation target:

```text
N > 8 passes without changing RTL MAX_DEGREE
```

### 13.6 Step 6: Remove Fixed-Degree Assumptions from Variable Path

After tests pass, remove or isolate variable-path assumptions that require:

```text
MAX_DEGREE == 8
```

Factor path may still keep a separate small bound.

---

## 14. Acceptance Criteria

The change is complete when:

```text
1. A variable with degree > 8 can be initialized by host data.
2. The PE can schedule that variable without host issuing per-edge compute commands.
3. BEL_MSG accumulates all incoming messages using adj_base/adj_count.
4. Local and remote messages both use the same accumulation interface.
5. Multiple remote responses for one consumer variable are matched by request/message identity.
6. Existing line/lattice tests still pass.
7. New star_9 and star_32 tests pass.
```

A later performance target can add:

```text
streamed accumulation throughput close to min(SPM/message bandwidth, add-lane bandwidth)
```

but correctness should be implemented first.

---

## 15. Related Documents

| Document | Content |
|----------|---------|
| `01_ARCHITECTURE.md` | Overall GBP PE architecture |
| `02_SPM_AND_METADATA.md` | SPM layout and metadata fields |
| `03_NOC_PROTOCOL.md` | Remote message request/response behavior |
| `04_PE_MICROARCHITECTURE.md` | PE module-level implementation notes |
| `06_PE_CONTROL_FLOW.md` | Scheduler and phase control flow |
| `10_COMPUTE_PIPELINE_SLOT_DESIGN.md` | Compute staging slot and token pipeline proposal |
