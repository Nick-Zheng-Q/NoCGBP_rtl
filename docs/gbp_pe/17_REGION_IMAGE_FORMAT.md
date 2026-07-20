# Region image format and RTL subgraph scheduling V0

Status: Draft V0 for RTL implementation

Date: 2026-07-13
Related docs: `docs/gbp_pe/16_SUBGRAPH_SCHEDULING_INTERFACE.md`, `../simulator/docs/GBPSIM_SUBGRAPH_SCHEDULING.md`

## 1. Purpose

This document defines the first RTL-facing format for running graphs that do not fit in the per-PE SPM.  The graph partitioner and region builder run in software.  RTL consumes a prebuilt region descriptor, loads one region image into each PE, runs the PE schedulers for `k_local` local updates, stores selected results, then switches to the next region.

The V0 design is intentionally synchronous:

```text
load one region -> run factor phase and variable phase -> quiesce -> store results -> next region
```

V0 does not implement graph partitioning, residual-based region selection, retained-node diff migration, DMA/compute overlap, or a global message cache in RTL.

## 2. Terms

| Term | Meaning in RTL V0 |
|---|---|
| region | One software-built subgraph image loaded into PE SPMs. |
| core variable | A variable in the current region that can be updated by variable phase. |
| halo variable | A variable loaded for factor inputs but not updated by variable phase. |
| factor node | One directed factor task. A BA observation has two factor nodes that share nonlinear state but commit messages independently. |
| local node id | PE-local RTL node id. Software maps global ids to these ids before image generation. |
| region image | The set of DRAM sections copied into one PE SPM for a region. |
| result section | SPM words copied back to DRAM after region execution. |

## 3. Capacity rule

For the current target parameters:

```text
TOTAL_SPM_BYTES  = 1 MiB
TARGET_NUM_PE    = 16
SPM_BYTES_PER_PE = 64 KiB
SPM_WORDS_PER_PE = 16384 words
SPM_ADDR_W       = 14
STAGING_BASE     = 0x3bc0 words
STAGING_SIZE     = 0x0480 words (32 entries x 36 words)
```

A region image for one PE must satisfy:

```text
0 <= section.spm_word_addr
section.spm_word_addr + section.word_count <= 0x4000
```

Static sections must not overlap the staging area unless the section is explicitly a staging initialization section:

```text
static section range must not overlap [0x3bc0, 0x4000)
```

The software region builder must reject any PE image that violates this.  The RTL loader should also expose an error bit if a descriptor exceeds the configured SPM range.

## 4. SPM layout for a loaded PE image

V0 uses sparse allocation.  Reserving every possible node-header address leaves
too little room for BA state.  The image builder protects only active header
beats and the fixed staging interval, then places aligned state, adjacency, and
reverse-index records in the remaining intervals.

Per-node headers remain at the current node-id-indexed addresses:

```text
header_word_addr = local_node_id << 1
```

The active local IDs and header addresses are fixed before other sections are
allocated.  No state or table may overlap an active header beat.

For V0 region images, software may choose any non-overlapping addresses under `0x3bc0` for:

```text
variable state
factor state
variable adjacency
factor adjacency
reverse-index entries
boundary message snapshots
```

Every address written into a node header or adjacency entry must already be the final PE-local SPM word address.  RTL must not translate global graph ids or global addresses during compute.

## 5. DRAM descriptor format

All multiword fields are little-endian 32-bit words in DRAM.  V0 descriptors use 32-bit DRAM byte addresses and 14-bit SPM word addresses, carried in 32-bit descriptor fields for alignment.

### 5.1 Region table entry

One entry per region:

```text
word 0: magic/version        [31:16] magic = 0x5247 ('RG'), [15:0] version = 1
word 1: region_id
word 2: k_local
word 3: pe_count
word 4: pe_desc_base_dram_byte_addr
word 5: result_desc_base_dram_byte_addr
word 6: result_desc_count
word 7: flags
```

Flags:

```text
bit 0: use_factor_phase
bit 1: use_variable_phase
bit 2: store_results_after_region
bit 3: boundary_notification_refresh
bits 31:4 reserved, must be zero
```

### 5.2 PE image descriptor

One entry per PE participating in the region:

```text
word 0: pe_id
word 1: load_section_count
word 2: load_section_desc_base_dram_byte_addr
word 3: active_var_bitmap_dram_byte_addr
word 4: active_var_bitmap_words        // 32-bit words in DRAM bitmap
word 5: active_fac_bitmap_dram_byte_addr
word 6: active_fac_bitmap_words
word 7: halo_var_bitmap_dram_byte_addr
word 8: halo_var_bitmap_words
word 9: core_var_count
word10: core_fac_count
word11: flags
```

The bitmap bit numbering is:

```text
variable bit i -> local node id VAR_NODE_BASE + i
factor bit i   -> local node id FAC_NODE_BASE + i
```

`halo_var_bitmap` must be a subset of `active_var_bitmap`.  A halo variable is resident and readable, but not scheduled in variable phase and not counted toward region completion.

### 5.3 Load section descriptor

Each section is a plain DMA copy from DRAM to PE SPM:

```text
word 0: pe_id
word 1: dram_byte_addr
word 2: spm_word_addr
word 3: word_count
word 4: section_type
word 5: flags
```

Section types:

```text
0: node_headers
1: variable_state
2: factor_state
3: variable_adjacency
4: factor_adjacency
5: reverse_index
6: boundary_message_input
7: bitmap_payload
8: status_or_debug
```

Flags:

```text
bit 0: may_overlap_staging
bits 31:1 reserved
```

For ordinary sections, `may_overlap_staging` must be zero.

### 5.4 Result store descriptor

Each result descriptor is a plain DMA copy from PE SPM to DRAM:

```text
word 0: pe_id
word 1: spm_word_addr
word 2: word_count
word 3: dram_byte_addr
word 4: result_type
word 5: global_id_or_edge_id_lo
word 6: global_id_or_edge_id_hi
word 7: flags
```

Result types:

```text
0: variable_belief
1: directed_factor_message
2: boundary_message_snapshot
3: convergence_summary
4: status_block
```

V0 can conservatively store:

```text
all core variable belief states after variable phase
all directed factor messages that cross a region boundary after factor phase
one status block per PE per region
```

### 5.5 Complete V0 region image manifest

The complete DRAM image for one region is described by a small manifest plus
opaque section payloads.  The manifest is software-built.  RTL does not build
node headers, state words, or adjacency words; it only reads descriptors and
copies the referenced payload words into PE-local SPM.

The current `global_region_descriptor_reader_v0` consumes the flat descriptor
table described in section 16.  The manifest below is the higher-level image
format that the region-image builder must emit.  For V0, software lowers this
manifest into the flat reader table by emitting:

```text
one load_dma descriptor per static load section
one load_dma descriptor per dynamic state-load section
one factor_bitmap descriptor per factor bitmap chunk
one variable_bitmap descriptor per variable bitmap chunk
one store_dma descriptor per persistent result section
```

#### 5.5.1 Region image header

One header exists per region.  It is the software-facing source for the run
header used by `global_region_descriptor_reader_v0`.

```text
word  0: magic/version        [31:16] magic = 0x5249 ('RI'), [15:0] version = 1
word  1: region_id
word  2: k_local
word  3: pe_count
word  4: pe_image_desc_base_dram_byte_addr
word  5: pe_image_desc_stride_words
word  6: flat_reader_desc_base_dram_byte_addr
word  7: flat_reader_desc_count
word  8: run_header_dram_byte_addr
word  9: flags
word 10: reserved
word 11: reserved
```

Flags:

```text
bit 0: static_loads_present
bit 1: dynamic_loads_present
bit 2: result_stores_present
bit 3: persistent_state_layout_present
bits 31:4 reserved, must be zero
```

The run header at `run_header_dram_byte_addr` uses the section-16 `'RH'`
format and points at `flat_reader_desc_base_dram_byte_addr`.

#### 5.5.2 PE image descriptor

One descriptor exists for each PE that participates in the region.  All
addresses are DRAM byte addresses.

```text
word  0: pe_id
word  1: static_load_section_count
word  2: static_load_section_base_dram_byte_addr
word  3: dynamic_load_section_count
word  4: dynamic_load_section_base_dram_byte_addr
word  5: result_store_section_count
word  6: result_store_section_base_dram_byte_addr
word  7: factor_bitmap_chunk_count
word  8: factor_bitmap_chunk_base_dram_byte_addr
word  9: variable_bitmap_chunk_count
word 10: variable_bitmap_chunk_base_dram_byte_addr
word 11: local_map_count
word 12: local_map_base_dram_byte_addr
word 13: image_payload_base_dram_byte_addr
word 14: image_payload_words
word 15: flags
```

`image_payload_base_dram_byte_addr` points at the packed static SPM payload
words for this PE.  Static load-section descriptors point into this payload.

#### 5.5.3 Static load-section descriptor

Each static load section is one contiguous copy from DRAM into PE SPM:

```text
word 0: section_type
word 1: flags
word 2: dram_byte_addr
word 3: spm_word_addr
word 4: word_count
word 5: logical_object_count
word 6: reserved
word 7: reserved
```

Section types:

```text
0: node_headers
1: variable_state
2: factor_state
3: variable_adjacency
4: factor_adjacency
5: reverse_index
6: boundary_message_input
7: bitmap_payload
8: status_or_debug
```

Flags:

```text
bit 0: may_overlap_staging
bit 1: payload_is_zero_filled_padding
bits 31:2 reserved, must be zero
```

The descriptor must obey the capacity rule in section 3.  Unless
`may_overlap_staging` is set, the range must not overlap
`[STAGING_BASE, STAGING_BASE + STAGING_SIZE)`.

#### 5.5.4 Dynamic load-section descriptor

Dynamic sections load state that changes across regions or iterations.  They
use the same copy fields as static sections, plus a state kind:

```text
word 0: state_type
word 1: flags
word 2: dram_byte_addr
word 3: spm_word_addr
word 4: word_count
word 5: global_id_or_edge_id_lo
word 6: global_id_or_edge_id_hi
word 7: reserved
```

State types:

```text
0: variable_iteration_eta_lambda
1: variable_persistent_mu_and_reserved
2: directed_message_eta_lambda
```

Dynamic load flags for `variable_persistent_mu_and_reserved`:

```text
bit 0: preserve_mu_on_zero_precision
bits 31:1 reserved, must be zero
```

When `preserve_mu_on_zero_precision` is set, the loaded `mu` is the previous
global estimate for the variable.  If the later variable update has
`abs(lambda) < 1.0e-20` and the computed/stored `mu` is not finite, the result
consumer keeps the previous finite `mu` instead of treating the non-finite value
as the new persistent state.  A later region or iteration may replace it when
messages produce nonzero precision.

Current system tests emit three dynamic loads per active variable/factor-message
case:

```text
variable eta/lambda snapshot -> variable state words 0..1
variable mu/reserved         -> variable state words 2..3
opposite old message         -> factor operand old-message words
```

#### 5.5.5 Result store-section descriptor

Result stores use the existing result-store descriptor in section 5.4.  The
software image builder must generate result descriptors for:

```text
directed message eta/lambda written by factor phase
core variable eta/lambda/mu/reserved written by variable phase
optional status/debug words
```

Result store flags for `variable_belief`:

```text
bit 0: preserve_mu_on_zero_precision
bits 31:1 reserved, must be zero
```

If this flag is set and the stored variable belief has zero precision
(`abs(lambda) < 1.0e-20`) with a non-finite `mu`, the persistent-result consumer
must preserve the previous finite `mu` value in the global state table.  The
stored eta/lambda values are still accepted.  This policy is used by V0 because
a zero-precision scalar belief has no finite mean, but downstream region image
generation still needs a finite estimate until precision becomes nonzero.

For V0, these result descriptors are lowered into `store_dma` entries in the
flat reader descriptor table before the run starts.  The actual DMA store is
started by `global_region_controller_v0` after compute quiesces.

#### 5.5.6 Local mapping table

The local mapping table is not consumed by PE compute RTL.  It is part of the
image contract so software can check results and build later region images
without relying on C++ local variables.

```text
word 0: global_id_or_edge_id_lo
word 1: global_id_or_edge_id_hi
word 2: local_node_id
word 3: pe_id
word 4: node_type             // 0 variable, 1 directed factor-message
word 5: state_base_spm_word
word 6: state_words
word 7: flags
```

Flags:

```text
bit 0: core_variable
bit 1: halo_variable
bit 2: directed_message_to_edge_dst
bits 31:3 reserved, must be zero
```

This table is the replacement target for the current C++ helper-owned
`region_vars`, `rvars`, and `rfactors` bookkeeping in the system test.

#### 5.5.7 Required builder checks

Before a region image can be accepted, the builder must check:

```text
all PE-local SPM ranges are inside [0, SPM_WORDS_PER_PE)
ordinary static sections do not overlap the staging area
static load sections for one PE do not overlap each other
local_node_id values match the bitmap bit positions
factor and variable adjacency entries point at valid PE-local node ids
dynamic load/store ranges are 64-bit aligned when they are lowered to DMA
flat_reader_desc_count matches the number of lowered descriptors
```

The current C++ system test already performs several of these checks
implicitly.  The remaining implementation work is to make the manifest the
source of truth and remove direct dependence on helper-local vectors when
starting the RTL run-list path.

## 6. PE-visible region registers and signals

Each PE needs a small region control interface.  These can be driven by a global region controller or by the testbench in the first bring-up.

```systemverilog
input  logic                 region_start_i;
input  logic [15:0]          region_id_i;
input  logic [7:0]           region_k_local_i;
input  logic                 region_clear_i;

input  logic                 region_bitmap_wr_valid_i;
output logic                 region_bitmap_wr_ready_o;
input  logic                 region_bitmap_wr_is_factor_i;
input  logic                 region_bitmap_wr_is_halo_i;
input  logic [7:0]           region_bitmap_wr_chunk_idx_i;
input  logic [63:0]          region_bitmap_wr_data_i;
input  logic [63:0]          region_bitmap_wr_mask_i;

output logic                 region_factor_done_o;
output logic                 region_variable_done_o;
output logic                 region_quiescent_o;
output logic                 region_error_o;
```

The existing bitmap write path can be reused for `region_bitmap_wr_*` if the scheduler gets region compute counters and halo bits.

## 7. Node scheduler behavior

The existing scheduler keeps active bitmaps and scans one node per cycle.  V0 region mode extends it with per-slot compute counters and halo bits.

Required state:

```text
var_active[LOCAL_VAR_CAP]
fac_active[LOCAL_FAC_CAP]
var_halo[LOCAL_VAR_CAP]
var_compute_count[LOCAL_VAR_CAP]
fac_compute_count[LOCAL_FAC_CAP]
var_in_fifo[LOCAL_VAR_CAP]
fac_in_fifo[LOCAL_FAC_CAP]
```

A factor is schedulable when:

```text
fac_active[i]
&& fac_compute_count[i] < k_local
&& !fac_in_fifo[i]
&& input_ready_for_factor
```

A variable is schedulable when:

```text
var_active[i]
&& !var_halo[i]
&& var_compute_count[i] < k_local
&& !var_in_fifo[i]
&& input_ready_for_variable
```

When writeback commits a node:

```text
if factor:   fac_compute_count[slot]++
if variable: var_compute_count[slot]++
```

Do not increment the counter at command issue.  The update must correspond to committed writeback so that a stalled or reset compute does not count as completed work.

## 8. Region done and quiesce

Each PE asserts factor done when every active factor reached `k_local`:

```text
for all i:
  !fac_active[i] || fac_compute_count[i] >= k_local
```

Each PE asserts variable done when every active non-halo variable reached `k_local`:

```text
for all i:
  !var_active[i] || var_halo[i] || var_compute_count[i] >= k_local
```

`region_quiescent_o` means all transient work that can touch SPM or scheduler state is drained:

```text
node scheduler ready FIFO empty
control context table empty
metadata scanner idle
local reader idle
compute wrapper idle
writeback idle
scoreboard fetch FIFO empty
scoreboard in-flight count zero
response collector beat FIFO empty
NoC adapter has no pending TX/RX payload for this PE
DMA engine not writing this PE SPM
```

Region switch is only legal after:

```text
all PE region_factor_done and region_variable_done are true
all PE region_quiescent are true
NoC/global DMA quiescent are true
```

## 9. Region controller V0 sequence

A global region controller can be implemented after the testbench-driven path works.  V0 controller sequence:

```text
IDLE
  wait host start
LOAD_REGION_DESC
  read region table entry
LOAD_PE_IMAGE
  issue load section DMA descriptors for each PE
LOAD_BITMAPS
  write active factor, active variable, and halo bitmaps into each PE
START_REGION
  pulse region_start_i
RUN_FACTOR
  wait all PE factor done and quiescent enough to switch phase
RUN_VARIABLE
  wait all PE variable done and quiescent enough to leave region
STORE_RESULTS
  issue result DMA descriptors
NEXT_REGION
  current_region = next round-robin region
```

First selector:

```text
next_region = (current_region + 1) % region_count
```

No residual-priority selector in V0.

## 10. Boundary messages

V0 stores boundary messages through DRAM.  It does not add a global message cache.

If a produced directed factor message is consumed inside the same region, normal local/remote fetch is used.  If the consumer belongs to a later region, software emits a result store descriptor for that message and includes a boundary-message load section in the later region image.

This keeps RTL simple:

```text
region boundary = DMA store/load boundary messages
No cross-region fetch requests remain in flight across quiesce
```

## 11. Test plan

Recommended implementation order:

```text
L0: testbench-built one-region image for line10, existing PE bitmap path
L1: two-region line100, software copies boundary messages through DRAM arrays
L2: region capacity checker rejects line1000 as one region
L3: line1000 split into multiple regions, each PE image <= 64KB
L4: lattice1000 split into multiple regions
L5: replace testbench region sequencing with RTL region_controller
```

For L3/L4, the region builder must print per-PE image size:

```text
region_id pe_id image_words static_words staging_words result_words
```

The test must fail before simulation if any `image_words > 0x4000` or any static section overlaps `[0x3000, 0x4000)`.

## 12. Decisions fixed for V0

```text
1. RTL does not partition graphs.
2. RTL uses software-built region descriptors and PE images.
3. Region selector is round-robin.
4. k_local is a per-node committed-writeback count.
5. Halo variables are resident and read-only; they are not variable-phase work.
6. Region switch requires PE, DMA, and NoC quiesce.
7. Boundary messages use DRAM store/load.
8. No retained-node diff migration in V0; full region image reload is allowed.
9. No DMA/compute overlap in V0.
10. No residual-priority or relinearization policy in RTL V0.
```

## 13. Testbench bring-up status

The first checked-in bring-up step is a synthetic-line region planner in
`nocbp_verilator/tests/system/mesh_small_gbp_10node.cc`.

Environment variables:

```text
NOCBP_REGION_PLAN_ONLY=1      build and print/check the region plan, then exit
NOCBP_REGION_PLAN_VERBOSE=1   print region/PE word counts when region scheduling is enabled
NOCBP_REGION_EDGE_CAP=<N>     maximum input edges per region, default 80
NOCBP_REGION_SCHEDULING=1     run synthetic-line multi-region execution from C++-built images
NOCBP_USE_DMA_LOAD=1          load each region image through DMA descriptors
NOCBP_REGION_RESULT_DMA=1     store region factor/variable state through DMA descriptors before checking
NOCBP_REGION_RESULT_PERSISTENT_DMA=1
                              store factor messages and core variable state directly into the persistent DRAM state table
NOCBP_REGION_DYNAMIC_LOAD_DMA=1
                              load changing per-iteration inputs from the persistent DRAM state table through explicit DMA descriptors
NOCBP_REGION_STATE_DRAM=1     keep inter-region messages and variable state in the C++ DRAM model
NOCBP_RTL_REGION_CONTROLLER=1  run the region sequence through `global_region_controller_v0`
NOCBP_RTL_REGION_WALKER=1      drive controller/GS DMA from the host-loaded RTL descriptor walker
NOCBP_RTL_REGION_READER=1      read the flat descriptor table from C++ DRAM through the RTL descriptor reader
NOCBP_RTL_REGION_READER_HEADER=1
                              read descriptor table base/count, PE mask, and k_local from a two-beat DRAM run header
NOCBP_RTL_REGION_RUN_LIST=1
                              start the descriptor reader through global_region_run_list_controller_v0
NOCBP_RTL_REGION_RUN_LIST_BATCH=1
                              preload all run-header addresses, then start the run-list controller once for the full region sequence
```

Current status:

```text
implemented: plan construction and per-PE 64 KiB capacity check
implemented: synthetic-line multi-region direct-SPM load/run/check path
implemented: optional DMA descriptor load for each region image
implemented: optional DMA descriptor store for region factor/variable state results
implemented: optional explicit DMA result descriptors that store factor messages and core variable state directly to persistent DRAM addresses
implemented: optional explicit DMA load descriptors that refresh dynamic operands from persistent DRAM before compute
implemented: optional persistent C++ DRAM state table for inter-region messages and variable state
implemented: standalone RTL `global_region_controller_v0` for one-region sequencing
implemented: 2x2 system-top integration of `global_region_controller_v0`
implemented: host-loaded RTL descriptor walker for GS DMA descriptors, bitmap chunks, and controller start
implemented: standalone DRAM descriptor reader front-end for the host-loaded descriptor walker
implemented: standalone run-header address list controller that can start the descriptor reader once per region
implemented: 2x2 system-top integration of `global_region_descriptor_reader_v0` through the existing DMA read-channel testbench port
implemented: 2x2 system-top integration of `global_region_run_list_controller_v0` as the outer region-header loop controller
implemented: optional two-beat DRAM run header for `global_region_descriptor_reader_v0`
implemented: optional one-start run-list batch mode for the full synthetic-line region sequence
implemented: `global_region_scheduler_v0` synthesis wrapper for the run-list/reader/walker/controller/GS-DMA chain
implemented: DC source list includes the standalone `global_region_*` RTL modules and `global_region_scheduler_v0`
validated: `global_region_scheduler_v0` integrated unit smoke reads run headers, issues a DMA-load descriptor, writes a bitmap chunk, and drives PE region clear/start
```

For a 1000-variable line graph with `NOCBP_REGION_EDGE_CAP=80`, the planner
builds 13 regions.  The largest PE image in the planner currently ends near
`0x1460` words, below the 64 KiB/PE limit of `0x4000` words.

The current multi-region testbench path can either directly write each PE SPM
image from C++, or build a C++ loader image and load it through the existing DMA
descriptor path before pulsing `region_clear_i`, loading scheduler bitmaps, and
pulsing `region_start_i`.  With `NOCBP_REGION_RESULT_DMA=1`, it also stores the
factor and variable state sections back to the C++ DRAM model through DMA
descriptors and reads the checked results from that DRAM copy.

With `NOCBP_REGION_STATE_DRAM=1`, the testbench also keeps a persistent C++ DRAM
state table for inter-region directed messages and variable state.  Region image
construction reads old directed messages and current `mu` from that DRAM table;
after a region completes, checked factor and variable results are written back to
the same table.  This is still driven by C++ helper code rather than an RTL
descriptor-table walker, but it removes the previous pure C++ array handoff for
boundary messages.

With `NOCBP_REGION_DYNAMIC_LOAD_DMA=1`, the static region image intentionally
leaves the changing per-iteration fields as zero.  The testbench then emits
extra DMA load descriptors before region compute:

```text
for each resident region variable:
  load iteration-snapshot eta/lambda into variable state words 0..1
  load persistent mu/padding into variable state words 2..3

for each directed factor output message:
  load old opposite-direction message eta/lambda into factor operand words 48..49
```

The opposite-direction message is used because a factor update for `u -> v`
consumes the old message for `v -> u`.  The explicit result-store descriptors
write the newly computed `u -> v` message back to the persistent DRAM entry for
`u -> v`.

For scalar beliefs with zero accumulated precision, the current compute path can
produce a non-finite `mu` because the solve is singular.  The multi-region
testbench keeps the previous global `mu` when `lambda == 0` and only treats a
non-finite `mu` as a failure when the corresponding accumulated precision is
nonzero.  The factor messages and variable `eta/lambda` fields are still checked
against the C++ golden model.

The C++ performance monitor now records bitmap-started commands from the accepted
compute command fields, including the factor/variable bit.  This keeps the
system-level latency bookkeeping aligned with region-scheduled work, where there
is no host `sys_start_*` transaction for each node.

## 14. RTL bring-up status

The first RTL-facing region control path is now present in `gbp_pe` and
`gbp_pe_control_subsystem`.

Implemented RTL behavior:

```text
region_clear_i          clears scheduler valid/computed/FIFO state and holds bitmap scheduling disabled
bitmap writes           seed active factor/variable node bitmaps while scheduling is disabled
region_start_i          enables scheduling for the loaded region and captures k_local
region_factor_done_o    pulses when the factor phase drains
region_variable_done_o  pulses when the variable phase drains after at least one variable writeback
region_done_o           stays high after k_local variable phases complete
region_quiescent_o      goes high after region_done and control contexts are empty
```

The node scheduler also has explicit `clear_i` and `enable_i` inputs.  The
scheduler still scans one node per cycle and uses the ready FIFO; it does not
partition graphs or generate region images.

`global_region_controller_v0` is now connected in the 2x2 system Verilator top
as an optional controller for the control sequence around one already-described
region:

```text
optional gs DMA load start
region_clear_i pulse
factor bitmap chunk writes
variable bitmap chunk writes
region_start_i pulse
wait region_done_o and region_quiescent_o
optional gs DMA store start
done_valid_o
```

The host/C++ side still loads the bitmap chunk table and DMA descriptor table.
This controller does not yet read the region descriptor format from DRAM.
When enabled, the controller owns the PE bitmap/region ports and the GS DMA
start port. The host still fills the GS DMA descriptor table before asserting
the controller start.

The system Verilator top exposes the region control signals per PE.  The
synthetic dataset test can exercise one loaded image as a region with:

```text
NOCBP_REGION_CONTROL=1
```

The multi-region test can exercise the RTL controller path with:

```text
NOCBP_RTL_REGION_CONTROLLER=1
```

If controller-driven DMA load or result store is requested, the GS DMA path must
also be enabled:

```text
NOCBP_USE_GS_DMA=1
```

Validated on 2026-07-13:

```text
line100 single-image legacy scheduling:
  PASS: best MAE 9.26676430 total_cycles=13471

line100 single-image region-control scheduling:
  PASS: best MAE 9.26676430 total_cycles=22030

line100 single-image region-control scheduling through global_region_controller_v0:
  PASS: best MAE 9.26676430 total_cycles=22056

line1000 region plan only, edge_cap=80:
  PASS: all planned PE images fit below 0x4000 words

line1000 multi-region direct-SPM scheduling, edge_cap=80:
  PASS: 13 regions, 1998 directed factor nodes, 1000 variable nodes,
        final MAE 8.70628280, region compute cycles=226800

line1000 multi-region with DMA region load and DMA result store, edge_cap=80:
  PASS: 13 regions, 1998 directed factor nodes, 1000 variable nodes,
        final MAE 8.70628280, region compute cycles=226803,
        DMA load 104 descriptors / 210640 words,
        DMA store 52 descriptors / 192608 words

line1000 multi-region with DMA load, DMA result store, and persistent C++ DRAM state, edge_cap=80:
  PASS: 13 regions, 1998 directed factor nodes, 1000 variable nodes,
        final MAE 8.70628280, region compute cycles=226803,
        DMA load 104 descriptors / 210640 words,
        DMA store 52 descriptors / 192608 words

line1000 multi-region through global_region_controller_v0 with DMA load,
DMA result store, and persistent C++ DRAM state, edge_cap=80:
  PASS: 13 regions, 1998 directed factor nodes, 1000 variable nodes,
        final MAE 8.70628280, total controller cycles=1121313,
        DMA load 104 descriptors / 210640 words,
        DMA store 52 descriptors / 192608 words

line1000 multi-region through global_region_descriptor_walker_v0 with DMA load,
DMA result store, and persistent C++ DRAM state, edge_cap=80:
  PASS: 13 regions, 1998 directed factor nodes, 1000 variable nodes,
        final MAE 8.70628280, total walker/controller cycles=1121770,
        DMA load 104 descriptors / 210640 words,
        DMA store 52 descriptors / 192608 words

global_region_controller_v0 unit:
  PASS: DMA load -> region clear -> factor/variable bitmap writes ->
        region start/wait -> DMA store sequence

global_region_descriptor_walker_v0 unit:
  PASS: host-loaded descriptor table -> GS DMA descriptors ->
        controller bitmap chunks -> controller start/wait

global_region_descriptor_reader_v0 unit:
  PASS: DRAM descriptor beats -> walker descriptor entries ->
        walker start/wait, including direct descriptor-table mode, DRAM run-header mode,
        explicit dynamic-load/persistent-result descriptors, and read/entry/start backpressure

global_region_run_list_controller_v0 unit:
  PASS: host-loaded run-header address list starts descriptor reader in order,
        including reader-start backpressure, invalid region count, and reader error propagation

global_region_descriptor_reader_v0 16PE parameter lint:
  PASS: NUM_PE=16, SPM_ADDR_W=14 first-beat field layout elaborates

line1000 multi-region through global_region_descriptor_reader_v0 with DMA load,
DMA result store, and persistent C++ DRAM state, edge_cap=80:
  PASS: 13 regions, 1998 directed factor nodes, 1000 variable nodes,
        final MAE 8.70628280, total reader/walker/controller cycles=1124177,
        DMA load 104 descriptors / 210640 words,
        DMA store 52 descriptors / 192608 words

line1000 multi-region through global_region_descriptor_reader_v0 DRAM run-header mode
with DMA load, DMA result store, and persistent C++ DRAM state, edge_cap=80:
  PASS: 13 regions, 1998 directed factor nodes, 1000 variable nodes,
        final MAE 8.70628280, total reader/walker/controller cycles=1124176,
        DMA load 104 descriptors / 210640 words,
        DMA store 52 descriptors / 192608 words

line1000 multi-region through global_region_descriptor_reader_v0 DRAM run-header mode
with DMA load and explicit persistent-result store descriptors, edge_cap=80:
  PASS: 13 regions, 1998 directed factor nodes, 1000 variable nodes,
        final MAE 8.70628280, total reader/walker/controller cycles=611432,
        DMA load 104 descriptors / 210640 words,
        DMA store 2998 descriptors / 7996 words

line1000 multi-region through global_region_descriptor_reader_v0 DRAM run-header mode
with explicit dynamic-load descriptors and explicit persistent-result store descriptors,
edge_cap=80:
  PASS: 13 regions, 1998 directed factor nodes, 1000 variable nodes,
        final MAE 8.70628280, total reader/walker/controller cycles=680361,
        DMA load 4150 descriptors / 218732 words,
        DMA store 2998 descriptors / 7996 words
        after fixing the C++ performance monitor, this run reports 0 PERF_WARN lines

line1000 multi-region through global_region_run_list_controller_v0, one run-header list entry per region,
with explicit dynamic-load descriptors and explicit persistent-result store descriptors,
edge_cap=80:
  PASS: 13 regions, 1998 directed factor nodes, 1000 variable nodes,
        final MAE 8.70628280, total run-list/reader/walker/controller cycles=680433,
        DMA load 4150 descriptors / 218732 words,
        DMA store 2998 descriptors / 7996 words,
        PERF_WARN=0

line1000 multi-region through global_region_run_list_controller_v0, all run-header
addresses preloaded and one run-list start for the full sequence, with explicit
dynamic-load descriptors and explicit persistent-result store descriptors,
edge_cap=80:
  PASS: 13 regions, 1998 directed factor nodes, 1000 variable nodes,
        final MAE 8.70628280, total run-list/reader/walker/controller cycles=680376,
        DMA load 4150 descriptors / 218732 words,
        DMA store 2998 descriptors / 7996 words
```

Remaining work status for full subgraph execution:

```text
1. Partially done: section 5.5 now defines the complete region/PE image manifest; bitmap start sets, dynamic-load ranges, persistent-result store ranges, non-persistent result ranges, result check sets/addresses, and region timeout work counts now come from manifest entries.  The helper-local C++ vectors still construct the temporary region image; directed-factor golden inputs and variable prior golden inputs now live in manifest metadata where practical; helper-local vectors still supply the temporary image contents and dataset-edge traversal used by the scalar checker.
2. Partially done: the testbench-only DMA read-channel mux has been moved into global_region_read_arbiter_v0 as a synthesizable descriptor-reader-priority connection.  A full concurrent memory interconnect with response owner tracking remains open.
3. Done for V0: hardware-visible descriptors now cover dynamic loads, bitmap chunks, region start, and persistent result stores.
4. Done for V0 testbench: persistent-state table creation and per-iteration variable snapshots now use RegionPersistentStateView.
5. Done for V0: zero-precision variable belief results preserve the previous finite mu when lambda is zero and the computed mu is non-finite; section 5.5 encodes this with preserve_mu_on_zero_precision flags.
6. Partially done: explicit descriptor ranges are now coalesced when both DRAM and SPM ranges are strictly contiguous; meaningful count reduction still requires a layout or descriptor-format change.
7. Partially done: line100, line1000, lattice10x10, and lattice1000 are covered through RTL run-list batch mode, and the region RTL unit suite passes.  BA/ba_camera_landmark validation remains open because the existing BA helper exports graph structure/mapping but not the BA operand/state lowering needed by the V0 region image.
```

## 15. Descriptor walker V0 target

The next RTL step is a descriptor walker that reduces host involvement from:

```text
host writes GS DMA descriptor table
host writes bitmap chunk table
host starts global_region_controller_v0
```

to:

```text
host writes one ordered region descriptor table
RTL walker writes the GS DMA descriptor table
RTL walker writes the global_region_controller_v0 bitmap chunk table
RTL walker starts global_region_controller_v0
RTL walker waits for controller done
```

This is implemented as `global_region_descriptor_walker_v0`.  It is still not a DRAM-reading walker.  The host-visible descriptor table is a
standalone RTL memory populated through a ready/valid write port.  A later
version can replace the host write port with an AXI/DRAM read path without
changing the downstream GS DMA or region-controller sequencing.

Each V0 descriptor table entry has one of these roles:

```text
load_dma_desc      entry becomes one GS DMA descriptor with direction=DRAM->SPM
store_dma_desc     entry becomes one GS DMA descriptor with direction=SPM->DRAM
factor_bitmap      entry becomes one factor bitmap chunk for one PE
variable_bitmap    entry becomes one variable bitmap chunk for one PE
```

The walker sequence is:

```text
clear GS DMA descriptor table
clear global_region_controller_v0 table/state
scan all descriptor entries and enqueue load/store DMA descriptors into GS DMA
scan all descriptor entries and enqueue factor/variable bitmap chunks into the region controller
start global_region_controller_v0 with do_dma_load/store bits inferred from the descriptor table
wait for global_region_controller_v0 done_valid
raise done_valid for the host
```

The 2x2 system top exposes this path through `grdw_*` ports.  The synthetic
multi-region test can exercise it with:

```text
NOCBP_RTL_REGION_WALKER=1
```

If the descriptor table contains DMA load/store entries, the GS DMA path must
also be enabled:

```text
NOCBP_USE_GS_DMA=1
```

Handshake rules:

```text
host descriptor writes are accepted on host_entry_valid_i && host_entry_ready_o.
Descriptor payload must remain stable until accepted.
The start command is accepted on start_valid_i && start_ready_o.
The upstream block must not assert host_entry_valid_i and start_valid_i in the same cycle.
Downstream GS descriptor and bitmap writes follow the same ready/valid rule.
The walker allows one region in flight.
```

Reset/clear rules:

```text
rst_n_i=0 resets the walker to idle and clears table count/status.
clear_i=1 also returns the walker to idle and clears table count/status.
The downstream GS DMA and region controller are cleared with one-cycle pulses at the beginning of each run.
```

## 16. DRAM descriptor reader V0 target

`global_region_descriptor_reader_v0` is a standalone front-end for
`global_region_descriptor_walker_v0`.  It reads a flat descriptor table from a
64-bit DRAM read interface, converts each descriptor into one walker entry, then
starts the existing walker.

This module is implemented, unit-tested, and connected in the 2x2 Verilator
system top.  In the current test top, its descriptor reads share the existing
external DMA read-channel pins through a simple mux; the DMA engine still owns
the write channels.  The integration assumes the descriptor reader and DMA
engine are not issuing read transactions at the same time in the tested flow.

Each descriptor is four 64-bit beats, aligned to a 32-byte boundary:

```text
beat 0, with PE_W = max(1, clog2(NUM_PE)):
  [1:0]                         kind        0 load_dma, 1 store_dma, 2 factor_bitmap, 3 variable_bitmap
  [2 + PE_W - 1 : 2]            pe_id
  [2 + PE_W + 7 : 2 + PE_W]     tag
  [2 + PE_W + 15 : 2 + PE_W + 8] chunk_idx
  [2 + PE_W + 31 : 2 + PE_W + 16] length_words
  [2 + PE_W + 31 + SPM_ADDR_W : 2 + PE_W + 32] spm_word_addr
  [63 : 2 + PE_W + 32 + SPM_ADDR_W] reserved

For the current 4PE Verilator system, PE_W=2, so this is bit-compatible with
the older fixed layout: pe_id [3:2], tag [11:4], chunk_idx [19:12],
length_words [35:20], and spm_word_addr [51:36].  For the 16PE target,
PE_W=4, so the same descriptor can address all 16 PEs.

beat 1:
  [31:0]   dram_addr
  [63:32]  reserved

beat 2:
  [63:0]   chunk_data

beat 3:
  [63:0]   chunk_mask
```

For DMA descriptors, `chunk_data` and `chunk_mask` are ignored.  For bitmap
descriptors, `dram_addr`, `spm_word_addr`, `length_words`, and `tag` are
ignored.

The reader sequence is:

```text
host supplies descriptor base address, descriptor count, PE mask, and k_local
reader issues four 64-bit reads per descriptor
reader writes one decoded entry to global_region_descriptor_walker_v0
after all entries are written, reader starts global_region_descriptor_walker_v0
reader waits for walker done_valid and reports completion/error
```

If `use_header_i=1`, `desc_base_addr_i` points at a two-beat run header instead
of directly pointing at the descriptor table.  In that mode the host start port
does not need to supply `desc_count_i`, `start_pe_mask_i`, or `start_k_local_i`.
The run header is:

```text
beat 0:
  [15:0]              magic = 0x5248 ('RH')
  [31:16]             version = 1
  [32 + COUNT_W - 1 : 32] descriptor_count
  [63 : 32 + COUNT_W] reserved

beat 1:
  [AXI_ADDR_W-1:0]             descriptor_table_base_dram_byte_addr
  [32 + NUM_PE - 1 : 32]       pe_mask
  [32 + NUM_PE + K_LOCAL_W - 1 : 32 + NUM_PE] k_local
  [63 : 32 + NUM_PE + K_LOCAL_W] reserved
```

The run-header sequence is:

```text
host supplies run-header base address and sets use_header_i
reader reads and checks magic/version
reader reads descriptor table base/count, PE mask, and k_local from the header
reader issues the same four 64-bit reads per descriptor as direct mode
reader starts global_region_descriptor_walker_v0 with the header-supplied PE mask and k_local
```

The reader unit test now includes a descriptor table shaped like the current
subgraph execution path: static image loads, explicit dynamic loads, factor and
variable bitmap chunks, and explicit persistent-result stores.  That test also
stalls the read-address, walker-entry, and walker-start handshakes to check that
the reader holds each transaction stable until it is accepted.


## 17. Run-header address list controller V0 target

`global_region_run_list_controller_v0` is a standalone controller that reduces
host involvement from starting `global_region_descriptor_reader_v0` once per
region to starting one ordered list of region run headers.

The host-visible sequence is:

```text
host writes one DRAM run-header byte address per region
host starts the controller with region_count
RTL starts global_region_descriptor_reader_v0 for each run-header address in order
RTL waits for each descriptor reader run to finish before starting the next region
RTL reports done after the last region
```

The descriptor reader is still responsible for reading the run header, reading
the flat descriptor table, loading DMA/bitmap descriptors into the walker, and
waiting for the region controller to finish that region.  This block only owns
the outer loop across region headers.

Host write handshake:

```text
host_region_valid_i && host_region_ready_o accepts one run-header byte address.
The address must remain stable until accepted.
Writes are accepted only while the controller is idle.
The host must not assert host_region_valid_i and start_valid_i in the same cycle.
```

Start handshake:

```text
start_valid_i && start_ready_o accepts start_region_count_i.
The host must not assert start_valid_i and host_region_valid_i in the same cycle.
If start_region_count_i is zero, the controller immediately reports done.
If start_region_count_i is larger than the number of loaded addresses, overflow_o is set and no reader start is issued.
```

Descriptor-reader start behavior:

```text
grdr_clear_o pulses for one cycle before each descriptor-reader start.
In the 2x2 system top this pulse clears both the descriptor reader and the
descriptor walker so each region starts with an empty descriptor table.
grdr_start_valid_o remains high until grdr_start_ready_i accepts it.
grdr_use_header_o is always 1.
grdr_desc_base_addr_o is the selected run-header byte address.
grdr_desc_count_o, grdr_start_pe_mask_o, and grdr_start_k_local_o are zero because the run header supplies those fields.
```

Status behavior:

```text
done_valid_o remains high after the run-list finishes until clear_i resets the controller.
reader_error_o is sticky for the accepted start command.
reader_overflow_seen_o records that at least one descriptor-reader run reported overflow.
walker_error_seen_o records that at least one descriptor-reader run reported walker_error.
error_region_index_o records the first region index that reported one of those errors.
```

This module is unit-tested and connected into the 2x2 system top behind the
`grrl_*` ports.  The ports are gated by `grrl_enable_i`, so the existing direct
`grdr_*` reader-start path remains unchanged when run-list mode is disabled.
The C++ synthetic multi-region test can now start each region through
`global_region_run_list_controller_v0` by setting `NOCBP_RTL_REGION_RUN_LIST=1`.
Without `NOCBP_RTL_REGION_RUN_LIST_BATCH=1`, the testbench still uses a one-entry
run-header list per region so the existing per-region checker remains available.
With `NOCBP_RTL_REGION_RUN_LIST_BATCH=1`, the testbench preloads all run-header
addresses and lets one run-list start issue the full region sequence.  In batch
mode the C++ checker builds the expected final persistent DRAM state without
updating hardware-visible DRAM before the one run-list start, then compares the
hardware persistent DRAM state after the run-list reports done.  The batch loader
images use a DRAM address range starting at `0x04000000` so they do not overlap
the run-header/descriptor tables near `0x00800000` or the persistent state table
near `0x02000000`.

For synthesis, use `TOP_MODULE=global_region_scheduler_v0` to elaborate the
RTL subgraph scheduling chain without the Verilator-only debug hierarchy in
`mesh_2x2_gbp_system_top`.  That wrapper exposes descriptor-read, DMA-descriptor,
DMA-done, PE bitmap write, and PE region start/clear ports, while keeping the
controller sequence identical to the system simulation path.  Its default
table depths are synthesis-oriented (`MAX_REGIONS=256`,
`MAX_DESC_ENTRIES=256`, `MAX_BITMAP_CHUNKS=256`, `MAX_DMA_DESC=256`); override
them with `TOP_PARAMS` when a larger region descriptor table is required.

System-top build and line1000 reader/header dynamic-load + persistent-result
regression passed after this integration:

```text
without run-list controller:
  PASS: cycles=680361, DMA load 4150 descriptors / 218732 words,
        DMA store 2998 descriptors / 7996 words, PERF_WARN=0

with NOCBP_RTL_REGION_RUN_LIST=1, using one run-header list entry per region:
  PASS: cycles=680426, DMA load 4150 descriptors / 218732 words,
        DMA store 2998 descriptors / 7996 words, PERF_WARN=0

with NOCBP_RTL_REGION_RUN_LIST=1 and NOCBP_RTL_REGION_RUN_LIST_BATCH=1:
  PASS: cycles=680376, DMA load 4150 descriptors / 218732 words,
        DMA store 2998 descriptors / 7996 words, final MAE 8.70628280
```

## 18. Current DC synthesis status for global_region_scheduler_v0

As of 2026-07-13, `global_region_scheduler_v0` has been elaborated and compiled
with Design Compiler at 500 MHz using:

```text
TOP_MODULE=global_region_scheduler_v0
DO_COMPILE=1
CLK_PERIOD_NS=2.0
DC_MAX_CORES=8
```

The current synthesis wrapper uses small default table capacities for the first
synthesis pass:

```text
MAX_REGIONS       = 256
MAX_DESC_ENTRIES  = 256
MAX_BITMAP_CHUNKS = 256
MAX_DMA_DESC      = 256
```

The latest 500 MHz setup result is clean:

```text
setup WNS                 0.00 ns
setup TNS                 0.00 ns
setup violating paths     0
max transition violations 0
max capacitance violations 0
cell area                 359151.482854
sequential cells          117710
macro count               0
```

The reported largest blocks are:

```text
u_descriptor_walker  178668.0155  about 49.7%
u_region_controller 101364.1459  about 28.2%
u_gs_dma             54727.9050  about 15.2%
u_run_list           23490.3064  about 6.5%
u_descriptor_reader    897.7780  about 0.2%
```

The setup critical paths after the ready-path cleanup are register-to-output paths, including
`u_descriptor_reader` state/address logic to `axi_araddr_o` and
`u_region_controller` scan index logic to `sys_bitmap_wr_mask_o`.  They meet
at the current 500 MHz constraint but have essentially no slack because the
standalone DC script assigns 70% of the clock period to output delay.

The report still shows small hold violations with ideal clocking:

```text
worst hold violation  -0.01 ns
total hold violation  -2.11 ns
hold violations        223
```

These are recorded as synthesis-report issues, not as RTL functional failures.
They should be revisited when a physical clock tree or a more realistic top-level
constraint environment is available.

Area note: this V0 wrapper still stores run-list entries, descriptors, bitmap
chunks, and DMA descriptors in flip-flop arrays.  That is acceptable for a first
synthesis wrapper and for functional integration, but it is not the final area
architecture.  If this block becomes area-critical, the next RTL change should
replace the large table storage with SRAM-backed or streaming storage instead of
increasing these flip-flop arrays.

## 19. Current system regression status after ready-path cleanup

After removing the top-level input-to-ready combinational dependencies in the
run-list controller and descriptor walker, the following regressions were rerun
on 2026-07-13.

Global-region unit tests:

```text
PASS: global_region_controller_v0 unit tests
PASS: global_region_descriptor_walker_v0 unit tests
PASS: global_region_descriptor_reader_v0 unit tests
PASS: global_region_run_list_controller_v0 unit tests
PASS: global_region_scheduler_v0 integrated smoke
```

System-level negative descriptor-format test:

```text
NOCBP_RUN_REGION_DESC_NEGATIVE=1 NOCBP_USE_GS_DMA=1
PASS: RTL run-list rejects empty run-list count and bad descriptor header
```

This covers two error paths through the system top: starting the run-list with a
region count larger than the loaded run-header list, and reading a DRAM run
header with an invalid magic/version field.

System-test environment for the full RTL run-list batch path:

```text
NOCBP_USE_DMA_LOAD=1
NOCBP_USE_GS_DMA=1
NOCBP_SYNTHETIC_PAIRWISE_DIRECTED=1
NOCBP_REMOTE_FACTORS=1
NOCBP_REGION_SCHEDULING=1
NOCBP_REGION_STATE_DRAM=1
NOCBP_REGION_DYNAMIC_LOAD_DMA=1
NOCBP_REGION_RESULT_DMA=1
NOCBP_REGION_RESULT_PERSISTENT_DMA=1
NOCBP_RTL_REGION_CONTROLLER=1
NOCBP_RTL_REGION_WALKER=1
NOCBP_RTL_REGION_READER=1
NOCBP_RTL_REGION_READER_HEADER=1
NOCBP_RTL_REGION_RUN_LIST=1
NOCBP_RTL_REGION_RUN_LIST_BATCH=1
```

line100, four iterations, generated with
`--preset line100 --anchor-mode stride --anchor-stride 16`:

```text
PASS: regions=2, factor_nodes=792, variable_nodes=400,
      final MAE 3.83836498, cycles=277321,
      DMA load 1672 descriptors / 86784 words,
      DMA store 1192 descriptors / 3184 words
```

line1000, two iterations, generated with
`--preset line1000 --anchor-mode stride --anchor-stride 64`:

```text
PASS: regions=13, factor_nodes=3996, variable_nodes=2000,
      final MAE 9.29787919, cycles=1360301,
      DMA load 8300 descriptors / 437464 words,
      DMA store 5996 descriptors / 15992 words
```

lattice10x10, one iteration, generated with
`--preset lattice10x10 --anchor-mode stride --anchor-stride 16`:

```text
PASS: regions=2, factor_nodes=360, variable_nodes=100,
      final MAE 6.85255357, cycles=114813,
      DMA load 616 descriptors / 36960 words,
      DMA store 460 descriptors / 1120 words
```

lattice1000, one iteration, generated with
`--preset lattice1000 --anchor-mode stride --anchor-stride 64`, rerun after the coverage gate was added:

```text
PASS: regions=13, factor_nodes=3842, variable_nodes=992,
      final MAE 9.54861275, cycles=1229243,
      DMA load 7466 descriptors / 412660 words,
      DMA store 4834 descriptors / 11652 words
```

The region path now enumerates directed factor-message nodes by scanning
`ds.edges`.  For each edge, it creates a directed message to the source variable
when the source is a core variable in the current region, and a directed message
to the destination variable when the destination is core.  The persistent message
state index is the dataset edge index.  This replaces the earlier line-only
`v-1`/`v` neighbor construction and is required for lattice graphs.

The system test also checks coverage before reporting PASS:

```text
observed directed factor nodes == iterations * 2 * factor_count
observed core variable nodes   == iterations * variable_count
```

This would have caught the earlier lattice issue where the test completed but
only launched the line-like subset of lattice edges.

The two-iteration failure seen earlier was caused by the C++ system-test DMA
helper, not by `global_region_run_list_controller_v0`.  The helper used to clear
the persistent-result DRAM destination beats while creating store descriptors.
In the RTL descriptor-walker/reader path, store descriptors are queued before
region execution, while the actual store happens after compute.  For persistent
message state, that destination table is also the source for dynamic loads in the
same region sequence and later iterations.  Clearing those beats before the run
therefore destroyed the old message values that the next dynamic load needed.
The testbench now skips this pre-clear step when the RTL descriptor walker/reader
path is active.

The system checker compares floating-point results using either the existing
absolute tolerance or a small relative tolerance.  This avoids rejecting fp32
results that differ by a few units at very large magnitudes while preserving the
strict absolute check for small values.

Persistent-state C++ helper cleanup after the regressions above:

The system test now uses a single `RegionPersistentStateView` helper for the
persistent DRAM state table and the per-iteration variable snapshot table.  The
helper owns the testbench-side reads and writes for:

```text
variable eta/lambda/mu persistent state
message eta/lambda persistent state
iteration-start variable eta/lambda snapshots
```

This keeps the RTL-facing dynamic-load and persistent-result descriptors tied to
one explicit DRAM layout instead of a set of local lambdas in the region loop.
After this cleanup, the negative descriptor test, line100 two-iteration batch
path, and line1000 two-iteration batch path were rerun and passed.

Descriptor-count cleanup after the persistent-state helper cleanup:

The C++ system-test descriptor builder now normalizes explicit dynamic-load and
persistent-result store ranges before pushing them into the RTL descriptor
walker.  The normalization removes invalid or zero-length ranges, sorts by PE
and DRAM address, and merges only strictly adjacent ranges where both the DRAM
byte address and PE-local SPM word address are contiguous:

```text
same PE
previous.dram_byte_addr + previous.length_words * 4 == next.dram_byte_addr
previous.spm_start_word + previous.length_words      == next.spm_start_word
merged length <= 0xffff words
```

This is deliberately conservative because the descriptor walker still describes
plain contiguous DMA copies.  It does not merge strided ranges and it does not
change any persistent-state layout.

After adding this normalization, the line100 one-iteration and lattice10x10
one-iteration full RTL run-list batch paths were rerun.  Their descriptor counts
did not change from the numbers above:

```text
line100:      DMA load 418 descriptors / 21696 words,
              DMA store 298 descriptors / 796 words
lattice10x10: DMA load 616 descriptors / 36960 words,
              DMA store 460 descriptors / 1120 words
```

The unchanged counts mean the current persistent-state and SPM layouts do not
present many ranges that are simultaneously contiguous in DRAM and SPM.  Any
meaningful further reduction should therefore come from changing the layout or
descriptor format, not from another local sort-and-merge pass.

## 20. Implementation plan from helper-built image to manifest-built image

Problem:

The current system test still builds region images with helper-local C++ vectors
and direct `spm_write_*` calls.  The RTL run-list path consumes the lowered flat
reader descriptor table, but the higher-level image manifest is not yet the
single source of truth.

Goal:

Make the section-5.5 manifest own all information needed to load one region,
start the bitmap phases, store persistent results, and check global results.
Direct helper-local vectors should become temporary builder inputs only; after
manifest construction, the RTL run-list path should use manifest-derived load,
bitmap, dynamic-load, and result-store sections.

Scope:

```text
in scope:
  docs/gbp_pe/17_REGION_IMAGE_FORMAT.md
  nocbp_verilator/tests/system/mesh_small_gbp_10node.cc manifest builder/checker path
  existing global_region_* RTL modules only if the flat reader descriptor format must change

out of scope for this step:
  graph partitioning policy in RTL
  residual-based region selection in RTL
  DMA/compute overlap
  physical memory interconnect replacement for the current testbench read mux
```

Constraints:

```text
keep global_region_descriptor_reader_v0 flat descriptor compatibility
keep the current 64-bit DRAM read beat interface
keep one region active at a time in V0
keep PE-local node ids in SPM headers and adjacency entries
keep software responsible for global-to-local mapping
```

Validation plan:

```text
1. Add a C++ manifest object that records region header, PE descriptors,
   typed static sections, dynamic sections, bitmap chunks, result stores,
   and local-map entries.
2. Lower that manifest into the existing flat reader descriptor table.
3. Check that lowered descriptor counts match the table consumed by
   global_region_descriptor_reader_v0.
4. Run the existing negative descriptor test.
5. Rerun line100 and lattice10x10 full RTL run-list batch tests.
6. Rerun line1000 or lattice1000 after the small tests pass.
```

Acceptance criteria:

```text
static load descriptors used by the RTL run-list path are derived from the manifest
bitmap descriptors used by the RTL run-list path are derived from the manifest
dynamic-load descriptors used by the RTL run-list path are derived from the manifest
persistent-result store descriptors used by the RTL run-list path are derived from the manifest
local result checking uses manifest local-map entries instead of separate ad hoc vectors where practical
existing line/lattice coverage checks still pass
```

Implementation progress after defining section 5.5:

```text
2026-07-14:
  The system-test static load-section record now carries the section-5.5
  section type in addition to the debug name, start word, and word count.
  A RegionImageManifest testbench object now records typed static sections per PE.
  This does not change the RTL descriptor format yet; it is the first step toward
  deriving the flat reader descriptors from the manifest rather than from loose
  helper-local vectors.

Validation:
  make -C nocbp_verilator LEVEL=system TEST=mesh_small_gbp_10node VERILATOR_WARNINGS=none build
  NOCBP_RUN_REGION_DESC_NEGATIVE=1 NOCBP_USE_GS_DMA=1 make -C nocbp_verilator LEVEL=system TEST=mesh_small_gbp_10node VERILATOR_WARNINGS=none run

Result:
  build passed
  negative descriptor test passed
```

Additional manifest-source cleanup:

```text
2026-07-14:
  The RegionImageManifest testbench object now also records factor bitmap chunks,
  variable bitmap chunks, normalized dynamic-load ranges, and normalized
  persistent-result store ranges.  The multi-region RTL paths now issue bitmap,
  dynamic-load, persistent-store, and static section DMA descriptors from the
  manifest object instead of from separate local range/chunk variables.

Validation:
  make -C nocbp_verilator LEVEL=system TEST=mesh_small_gbp_10node VERILATOR_WARNINGS=none build
  NOCBP_RUN_REGION_DESC_NEGATIVE=1 NOCBP_USE_GS_DMA=1 make -C nocbp_verilator LEVEL=system TEST=mesh_small_gbp_10node VERILATOR_WARNINGS=none run
  line100 one-iteration full RTL run-list batch with dynamic loads and persistent result stores

Result:
  build passed
  negative descriptor test passed
  line100 PASS: regions=2, factor_nodes=198, variable_nodes=100,
                final MAE 7.61347548, cycles=69249,
                DMA load 418 descriptors / 21696 words,
                DMA store 298 descriptors / 796 words
```

Local-map cleanup:

```text
2026-07-14:
  The RegionImageManifest testbench object now records local-map entries for
  active variables and directed factor-message nodes.  Each entry records the
  global variable id or edge id, PE id, PE-local node id, state base, state word
  count, node type, and core/halo or message-direction flags.

  The multi-region coverage counters now use manifest local-map entries instead
  of directly counting helper-local rvars/rfactors vectors.  The test also checks
  that the manifest local-map factor/core-variable counts match the bitmap start
  sets before launching a region.

Validation:
  make -C nocbp_verilator LEVEL=system TEST=mesh_small_gbp_10node VERILATOR_WARNINGS=none build
  NOCBP_RUN_REGION_DESC_NEGATIVE=1 NOCBP_USE_GS_DMA=1 make -C nocbp_verilator LEVEL=system TEST=mesh_small_gbp_10node VERILATOR_WARNINGS=none run
  line100 one-iteration full RTL run-list batch with dynamic loads and persistent result stores

Result:
  build passed
  negative descriptor test passed
  line100 PASS: regions=2, factor_nodes=198, variable_nodes=100,
                final MAE 7.61347548, cycles=69249,
                DMA load 418 descriptors / 21696 words,
                DMA store 298 descriptors / 796 words
```

Result-checking local-map cleanup:

```text
2026-07-14:
  The per-region result checker now looks up directed factor-message result
  addresses and core variable result addresses through RegionImageManifest
  local-map entries.  The helper-local rvars/rfactors vectors are still used for
  golden-model inputs such as target variable, other variable, measurement, and
  edge direction, but the PE/state address used to read hardware results now
  comes from the manifest.

Validation:
  make -C nocbp_verilator LEVEL=system TEST=mesh_small_gbp_10node VERILATOR_WARNINGS=none build
  NOCBP_RUN_REGION_DESC_NEGATIVE=1 NOCBP_USE_GS_DMA=1 make -C nocbp_verilator LEVEL=system TEST=mesh_small_gbp_10node VERILATOR_WARNINGS=none run
  line100 one-iteration full RTL run-list batch with dynamic loads and persistent result stores

Result:
  build passed
  negative descriptor test passed
  line100 PASS: regions=2, factor_nodes=198, variable_nodes=100,
                final MAE 7.61347548, cycles=69249,
                DMA load 418 descriptors / 21696 words,
                DMA store 298 descriptors / 796 words
```

Manifest builder validation cleanup:

```text
2026-07-14:
  RegionImageManifest now validates the manifest before each multi-region launch.
  The validation checks that static sections stay inside PE SPM, do not overlap
  the staging range, and do not overlap other static sections for the same PE.
  It also checks that local-map state ranges are inside PE SPM, that directed
  factor-message nodes and core variable nodes are present in the corresponding
  bitmap chunks, and that dynamic-load and persistent-store DMA ranges are
  64-bit aligned and fit in one descriptor.

Validation:
  make -C nocbp_verilator LEVEL=system TEST=mesh_small_gbp_10node VERILATOR_WARNINGS=none build
  NOCBP_RUN_REGION_DESC_NEGATIVE=1 NOCBP_USE_GS_DMA=1 make -C nocbp_verilator LEVEL=system TEST=mesh_small_gbp_10node VERILATOR_WARNINGS=none run
  line100 one-iteration full RTL run-list batch with dynamic loads and persistent result stores
  lattice10x10 one-iteration full RTL run-list batch with dynamic loads and persistent result stores

Result:
  build passed
  negative descriptor test passed
  line100 PASS: regions=2, factor_nodes=198, variable_nodes=100,
                final MAE 7.61347548, cycles=69249,
                DMA load 418 descriptors / 21696 words,
                DMA store 298 descriptors / 796 words
  lattice10x10 PASS: regions=2, factor_nodes=360, variable_nodes=100,
                     final MAE 6.85255357, cycles=114813,
                     DMA load 616 descriptors / 36960 words,
                     DMA store 460 descriptors / 1120 words
```

Large-regression rerun after manifest validation:

```text
2026-07-14:
  After adding manifest validation, the larger line1000 and lattice1000 full RTL
  run-list batch paths were rerun to check that the new section/local-map/bitmap
  checks do not only cover small graphs.

Validation:
  line1000, two iterations, full RTL run-list batch with dynamic loads and persistent result stores
  lattice1000, one iteration, full RTL run-list batch with dynamic loads and persistent result stores

Result:
  line1000 PASS: regions=13, factor_nodes=3996, variable_nodes=2000,
                 final MAE 9.29787919, cycles=1360301,
                 DMA load 8300 descriptors / 437464 words,
                 DMA store 5996 descriptors / 15992 words
  lattice1000 PASS: regions=13, factor_nodes=3842, variable_nodes=992,
                    final MAE 9.54861275, cycles=1229243,
                    DMA load 7466 descriptors / 412660 words,
                    DMA store 4834 descriptors / 11652 words
```

Zero-precision mu policy cleanup:

```text
2026-07-14:
  The V0 image/result format now explicitly defines preserve_mu_on_zero_precision
  for variable persistent-mu dynamic loads and variable-belief result stores.
  If lambda is effectively zero and the computed/stored mu is non-finite, the
  persistent-result consumer keeps the previous finite mu while still accepting
  the new eta/lambda.  The C++ system checker now uses the same helper for
  per-region and batch paths, and the batch path writes the preserved mu back to
  the persistent DRAM table before any later dynamic load can read it.
```

Top-level descriptor-reader read-channel hold fix:

```text
2026-07-14:
  The 2x2 system top now keeps the external DMA read-channel selected for the
  descriptor reader from a descriptor-reader AR handshake until the corresponding
  one-beat R handshake is accepted.  This fixes the earlier single-outstanding
  replacement attempt that could route descriptor-reader response data incorrectly
  and caused the normal line100 run-list batch to fail with reader overflow.

  This is still the current testbench-level shared read-channel connection, not
  the final physical memory interconnect.  The final interconnect still needs an
  explicit arbiter and response owner tracking for concurrent descriptor-reader
  and DMA traffic against the target memory fabric.

Validation:
  git diff --check -- nocbp_verilator/tops/system/mesh_2x2_gbp_system_top.sv
  make -C nocbp_verilator LEVEL=system TEST=mesh_small_gbp_10node VERILATOR_WARNINGS=none build
  NOCBP_RUN_REGION_DESC_NEGATIVE=1 NOCBP_USE_GS_DMA=1 make -C nocbp_verilator LEVEL=system TEST=mesh_small_gbp_10node VERILATOR_WARNINGS=none run
  line100 one-iteration full RTL run-list batch with dynamic loads and persistent result stores

Result:
  build passed
  negative descriptor test passed
  line100 PASS: regions=2, factor_nodes=198, variable_nodes=100,
                final MAE 7.61347548, cycles=69249,
                DMA load 418 descriptors / 21696 words,
                DMA store 298 descriptors / 796 words
```

Manifest-sourced dynamic-load and persistent-store descriptor ranges:

```text
2026-07-14:
  The system test now builds dynamic-load descriptor ranges and persistent-result
  store descriptor ranges from RegionImageManifest local-map entries instead of
  directly from helper-local rvars/rfactors vectors.  Variable entries generate
  the per-iteration eta/lambda load and persistent mu/prior load.  Directed
  factor-message entries generate the old opposite-direction message load and
  the updated target-direction message store.  Core variable entries generate
  persistent variable-belief stores.

  The helper-local vectors are still used to construct the temporary region image
  and to compute golden-model expectations, but the hardware-visible descriptor
  address ranges now come from the manifest local map.

Validation:
  git diff --check -- nocbp_verilator/tests/system/mesh_small_gbp_10node.cc
  make -C nocbp_verilator LEVEL=system TEST=mesh_small_gbp_10node VERILATOR_WARNINGS=none build
  NOCBP_RUN_REGION_DESC_NEGATIVE=1 NOCBP_USE_GS_DMA=1 make -C nocbp_verilator LEVEL=system TEST=mesh_small_gbp_10node VERILATOR_WARNINGS=none run
  line100 one-iteration full RTL run-list batch with dynamic loads and persistent result stores

Result:
  build passed
  negative descriptor test passed
  line100 PASS: regions=2, factor_nodes=198, variable_nodes=100,
                final MAE 7.61347548, cycles=69249,
                DMA load 418 descriptors / 21696 words,
                DMA store 298 descriptors / 796 words
```

Large-regression rerun after manifest-sourced descriptor ranges:

```text
2026-07-14:
  After moving dynamic-load and persistent-result descriptor range generation to
  RegionImageManifest local-map entries, the larger line and lattice full RTL
  run-list batch paths were rerun.  This checks that the manifest-derived range
  generation is not only valid for the small line100 case.

Validation:
  line1000, two iterations, full RTL run-list batch with dynamic loads and persistent result stores
  lattice1000, one iteration, full RTL run-list batch with dynamic loads and persistent result stores

Result:
  line1000 PASS: regions=13, factor_nodes=3996, variable_nodes=2000,
                 final MAE 9.29787919, cycles=1360301,
                 DMA load 8300 descriptors / 437464 words,
                 DMA store 5996 descriptors / 15992 words
  lattice1000 PASS: regions=13, factor_nodes=3842, variable_nodes=992,
                    final MAE 9.54861275, cycles=1229243,
                    DMA load 7466 descriptors / 412660 words,
                    DMA store 4834 descriptors / 11652 words
```


Manifest-sourced bitmap start sets:

```text
2026-07-14:
  The system test now builds factor and core-variable bitmap start sets from
  RegionImageManifest local-map entries instead of directly from helper-local
  rvars/rfactors vectors.  The consistency check still compares the manifest
  counts against the helper-built temporary region image so a missing manifest
  entry is caught before launching a region.

Validation:
  git diff --check -- nocbp_verilator/tests/system/mesh_small_gbp_10node.cc
  make -C nocbp_verilator LEVEL=system TEST=mesh_small_gbp_10node VERILATOR_WARNINGS=none build
  NOCBP_RUN_REGION_DESC_NEGATIVE=1 NOCBP_USE_GS_DMA=1 make -C nocbp_verilator LEVEL=system TEST=mesh_small_gbp_10node VERILATOR_WARNINGS=none run
  line100 one-iteration full RTL run-list batch with dynamic loads and persistent result stores

Result:
  build passed
  negative descriptor test passed
  line100 PASS: regions=2, factor_nodes=198, variable_nodes=100,
                final MAE 7.61347548, cycles=69249,
                DMA load 418 descriptors / 21696 words,
                DMA store 298 descriptors / 796 words
```


Read-channel connection module cleanup:

```text
2026-07-14:
  The descriptor-reader/DMA shared external read-channel selection logic was
  moved out of mesh_2x2_gbp_system_top.sv into global_region_read_arbiter_v0.
  The module implements the descriptor-reader-priority behavior that is currently
  validated by the system testbench: while the descriptor reader is enabled and
  is issuing or accepting its one-beat read, it holds the shared read channel;
  otherwise the DMA engine uses the shared read channel.

  An attempted single-outstanding owner-tracking arbiter compiled and passed the
  negative descriptor test, but failed the normal line100 run-list batch with a
  descriptor-reader overflow.  That version was not kept.  The current committed
  behavior is the previously validated reader-priority connection packaged as a
  reusable RTL module.  A full concurrent memory interconnect with explicit
  response owner tracking remains open.

Files:
  v/gbp_pe/global_region_read_arbiter_v0.sv
  nocbp_verilator/tops/system/mesh_2x2_gbp_system_top.sv
  nocbp_verilator/tests/system/mesh_2x2_gbp_interconnect.f
  syn/dc/gbp_pe_sources.tcl

Validation:
  git diff --check
  make -C nocbp_verilator LEVEL=unit TEST=global_region_read_arbiter_v0 VERILATOR_WARNINGS=none run
  make -C nocbp_verilator LEVEL=system TEST=mesh_small_gbp_10node VERILATOR_WARNINGS=none build
  NOCBP_RUN_REGION_DESC_NEGATIVE=1 NOCBP_USE_GS_DMA=1 make -C nocbp_verilator LEVEL=system TEST=mesh_small_gbp_10node VERILATOR_WARNINGS=none run
  line100 one-iteration full RTL run-list batch with dynamic loads and persistent result stores

Result:
  diff check passed
  region RTL unit suite passed: read_arbiter, controller, descriptor_walker, descriptor_reader, run_list_controller, scheduler
  read arbiter unit test passed: DMA pass-through, reader priority/response hold, reader-disable release
  build passed
  negative descriptor test passed
  line100 PASS: regions=2, factor_nodes=198, variable_nodes=100,
                final MAE 7.61347548, cycles=69249,
                DMA load 418 descriptors / 21696 words,
                DMA store 298 descriptors / 796 words
```

## 25. Region RTL smoke regression entry

The checked-in smoke script for the full RTL region run-list path is:

```text
nocbp_verilator/tests/system/run_region_rtl_smoke.sh
make -C nocbp_verilator region-rtl-smoke
```

It generates line100 and lattice10x10 datasets and runs both through:

```text
NOCBP_REGION_SCHEDULING=1
NOCBP_REGION_STATE_DRAM=1
NOCBP_REGION_DYNAMIC_LOAD_DMA=1
NOCBP_REGION_RESULT_DMA=1
NOCBP_REGION_RESULT_PERSISTENT_DMA=1
NOCBP_RTL_REGION_CONTROLLER=1
NOCBP_RTL_REGION_WALKER=1
NOCBP_RTL_REGION_READER=1
NOCBP_RTL_REGION_READER_HEADER=1
NOCBP_RTL_REGION_RUN_LIST=1
NOCBP_RTL_REGION_RUN_LIST_BATCH=1
```

Validation on 2026-07-14:

```text
nocbp_verilator/tests/system/run_region_rtl_smoke.sh
```

Result:

```text
line100 PASS: regions=2, factor_nodes=198, variable_nodes=100,
              final MAE 7.61347548, cycles=69249,
              DMA load 418 descriptors / 21696 words,
              DMA store 298 descriptors / 796 words

lattice10x10 PASS: regions=2, factor_nodes=360, variable_nodes=100,
                   final MAE 6.85255357, cycles=114813,
                   DMA load 616 descriptors / 36960 words,
                   DMA store 460 descriptors / 1120 words
```



Makefile entry validation on 2026-07-14:

```text
make -C nocbp_verilator -n region-rtl-smoke
make -C nocbp_verilator -n region-rtl-large
make -C nocbp_verilator region-rtl-smoke
```

Result: dry-run targets resolve to the two checked-in scripts; `region-rtl-smoke`
passes line100 and lattice10x10 with the same PASS summaries above.

Scope note:

```text
This smoke covers the current RTL V0 contract: software-built region images and
run headers, RTL run-list sequencing, descriptor reading, DMA load/store
sequencing, bitmap seeding, and PE-local compute.  It does not claim BA
ba_camera_landmark partitioning support.  BA remains a later graph-loader and
region-image generation task unless its graph is first lowered into the same V0
region image and descriptor format.
```

## 26. Region RTL large regression entry

The checked-in large regression script for the full RTL region run-list path is:

```text
nocbp_verilator/tests/system/run_region_rtl_large.sh
make -C nocbp_verilator region-rtl-large
```

Default behavior:

```text
line1000: enabled, two iterations
lattice1000: disabled by default; enable with NOCBP_RUN_LATTICE1000=1
```

Validation on 2026-07-14:

```text
nocbp_verilator/tests/system/run_region_rtl_large.sh
```

Result:

```text
line1000 PASS: regions=13, factor_nodes=3996, variable_nodes=2000,
               final MAE 9.29787919, cycles=1360301,
               DMA load 8300 descriptors / 437464 words,
               DMA store 5996 descriptors / 15992 words

lattice1000 optional validation:
  command: NOCBP_RUN_LINE1000=0 NOCBP_RUN_LATTICE1000=1 nocbp_verilator/tests/system/run_region_rtl_large.sh
  PASS: regions=13, factor_nodes=3842, variable_nodes=992,
        final MAE 9.54861275, cycles=1229243,
        DMA load 7466 descriptors / 412660 words,
        DMA store 4834 descriptors / 11652 words
```

## 27. Manifest-based core-variable result check

2026-07-14 cleanup:

```text
The per-region core-variable result checker now iterates
RegionImageManifest::core_variable_entries() instead of walking the helper-local
rvars / region_vars / is_core vectors.  The expected numeric values still use the
C++ golden arrays and dataset edge list, but the set of result addresses to check
comes from the manifest local-map.
```

Validation:

```text
git diff --check -- nocbp_verilator/tests/system/mesh_small_gbp_10node.cc docs/gbp_pe/17_REGION_IMAGE_FORMAT.md nocbp_verilator/Makefile
make -C nocbp_verilator region-rtl-smoke
```

Result:

```text
line100 PASS: regions=2, factor_nodes=198, variable_nodes=100,
              final MAE 7.61347548, cycles=69249,
              DMA load 418 descriptors / 21696 words,
              DMA store 298 descriptors / 796 words

lattice10x10 PASS: regions=2, factor_nodes=360, variable_nodes=100,
                   final MAE 6.85255357, cycles=114813,
                   DMA load 616 descriptors / 36960 words,
                   DMA store 460 descriptors / 1120 words
```

## 28. Manifest-based directed-factor result check

2026-07-14 cleanup:

```text
The per-region directed-factor result checker now iterates
RegionImageManifest::directed_factor_entries() instead of walking rfactors as the
primary checked set.  The helper-local rfactors vector is still used to find the
measurement, weight, target variable, and other variable for the C++ golden
calculation, but the result address and the set of directed factor results to
check now come from the manifest local-map.
```

Validation:

```text
git diff --check -- nocbp_verilator/tests/system/mesh_small_gbp_10node.cc docs/gbp_pe/17_REGION_IMAGE_FORMAT.md
make -C nocbp_verilator region-rtl-smoke
```

Result:

```text
line100 PASS: regions=2, factor_nodes=198, variable_nodes=100,
              final MAE 7.61347548, cycles=69249,
              DMA load 418 descriptors / 21696 words,
              DMA store 298 descriptors / 796 words

lattice10x10 PASS: regions=2, factor_nodes=360, variable_nodes=100,
                   final MAE 6.85255357, cycles=114813,
                   DMA load 616 descriptors / 36960 words,
                   DMA store 460 descriptors / 1120 words
```

## 29. Manifest-based region timeout sizing

2026-07-14 cleanup:

```text
The per-region timeout estimate now uses manifest_factor_nodes plus
manifest_core_vars instead of rfactors.size() plus var_starts.size().  The timeout
is still only a testbench guard, but the work-count source is now the manifest
local-map rather than helper-local vectors.
```

Validation:

```text
git diff --check -- nocbp_verilator/tests/system/mesh_small_gbp_10node.cc
make -C nocbp_verilator region-rtl-smoke
```

Result:

```text
line100 PASS: regions=2, factor_nodes=198, variable_nodes=100,
              final MAE 7.61347548, cycles=69249,
              DMA load 418 descriptors / 21696 words,
              DMA store 298 descriptors / 796 words

lattice10x10 PASS: regions=2, factor_nodes=360, variable_nodes=100,
                   final MAE 6.85255357, cycles=114813,
                   DMA load 616 descriptors / 36960 words,
                   DMA store 460 descriptors / 1120 words
```

## 30. Manifest-based non-persistent result ranges

2026-07-14 cleanup:

```text
The non-persistent result DMA fallback now builds DmaWordRange lists from
RegionImageManifest static sections of type FactorState and VariableState.  This
replaces direct use of fac_state_base/fac_state_words_by_pe and
var_state_base/var_state_words_by_pe when deciding which SPM result ranges to
store.
```

Validation:

```text
git diff --check -- nocbp_verilator/tests/system/mesh_small_gbp_10node.cc
make -C nocbp_verilator region-rtl-smoke
NOCBP_USE_DMA_LOAD=1 NOCBP_USE_GS_DMA=1 \
NOCBP_SYNTHETIC_DATASET=/var/folders/xk/8p7hmy716kqc3zg4557tw4xw0000gn/T/nocgbp_line100_region_smoke.json \
NOCBP_SYNTHETIC_PAIRWISE_DIRECTED=1 NOCBP_DATASET_ITERS=1 \
NOCBP_REMOTE_FACTORS=1 NOCBP_REGION_SCHEDULING=1 \
NOCBP_REGION_STATE_DRAM=1 NOCBP_REGION_DYNAMIC_LOAD_DMA=1 \
NOCBP_REGION_RESULT_DMA=1 NOCBP_RTL_REGION_CONTROLLER=1 \
make -C nocbp_verilator LEVEL=system TEST=mesh_small_gbp_10node VERILATOR_WARNINGS=none run
```

Result:

```text
region-rtl-smoke passed line100 and lattice10x10.

non-persistent result DMA line100 PASS:
  regions=2, factor_nodes=198, variable_nodes=100,
  final MAE 7.61347548, cycles=115258,
  DMA load 418 descriptors / 21696 words,
  DMA store 8 descriptors / 19104 words
```

## 31. Manifest metadata for directed-factor golden inputs

2026-07-14 cleanup:

```text
The testbench RegionImageLocalMapEntry now records directed-factor metadata used
by the C++ golden checker: target_var, other_var, measurement, and weight.  The
directed-factor result checker no longer scans rfactors to find those values;
it reads them from the manifest local-map entry that also supplies the result PE
and SPM state address.
```

This is testbench manifest metadata only.  It does not change the 8-word
hardware-facing local mapping table described in section 5.5.6.

Validation:

```text
git diff --check -- nocbp_verilator/tests/system/mesh_small_gbp_10node.cc
make -C nocbp_verilator region-rtl-smoke
```

Result:

```text
line100 PASS: regions=2, factor_nodes=198, variable_nodes=100,
              final MAE 7.61347548, cycles=69249,
              DMA load 418 descriptors / 21696 words,
              DMA store 298 descriptors / 796 words

lattice10x10 PASS: regions=2, factor_nodes=360, variable_nodes=100,
                   final MAE 6.85255357, cycles=114813,
                   DMA load 616 descriptors / 36960 words,
                   DMA store 460 descriptors / 1120 words
```

## 32. Large regression after manifest golden metadata cleanup

Validation on 2026-07-14 after moving directed-factor golden inputs into the
manifest local-map metadata:

```text
make -C nocbp_verilator region-rtl-large
```

Result:

```text
line1000 PASS: regions=13, factor_nodes=3996, variable_nodes=2000,
               final MAE 9.29787919, cycles=1360301,
               DMA load 8300 descriptors / 437464 words,
               DMA store 5996 descriptors / 15992 words
```

## 33. Lattice1000 large regression after manifest golden metadata cleanup

Validation on 2026-07-14 after moving directed-factor golden inputs into the
manifest local-map metadata:

```text
NOCBP_RUN_LINE1000=0 NOCBP_RUN_LATTICE1000=1 make -C nocbp_verilator region-rtl-large
```

Result:

```text
lattice1000 PASS: regions=13, factor_nodes=3842, variable_nodes=992,
                  final MAE 9.54861275, cycles=1229243,
                  DMA load 7466 descriptors / 412660 words,
                  DMA store 4834 descriptors / 11652 words
```

## 34. Manifest metadata for variable prior golden inputs

2026-07-14 cleanup:

```text
The testbench RegionImageLocalMapEntry now records variable prior_eta and
prior_lam.  The core-variable result checker starts expected eta/lambda from the
manifest local-map entry instead of directly reading fixed_prior_eta/fixed_prior_lam.
It still walks the dataset edge list to accumulate incoming directed messages.
```

This is testbench manifest metadata only.  It does not change the 8-word
hardware-facing local mapping table described in section 5.5.6.

Validation:

```text
git diff --check -- nocbp_verilator/tests/system/mesh_small_gbp_10node.cc
make -C nocbp_verilator region-rtl-smoke
```

Result:

```text
line100 PASS: regions=2, factor_nodes=198, variable_nodes=100,
              final MAE 7.61347548, cycles=69249,
              DMA load 418 descriptors / 21696 words,
              DMA store 298 descriptors / 796 words

lattice10x10 PASS: regions=2, factor_nodes=360, variable_nodes=100,
                   final MAE 6.85255357, cycles=114813,
                   DMA load 616 descriptors / 36960 words,
                   DMA store 460 descriptors / 1120 words
```

## 35. Line1000 large regression after variable prior manifest cleanup

Validation on 2026-07-14 after moving variable prior golden inputs into the
manifest local-map metadata:

```text
make -C nocbp_verilator region-rtl-large
```

Result:

```text
line1000 PASS: regions=13, factor_nodes=3996, variable_nodes=2000,
               final MAE 9.29787919, cycles=1360301,
               DMA load 8300 descriptors / 437464 words,
               DMA store 5996 descriptors / 15992 words
```

## 36. Lattice1000 large regression after variable prior manifest cleanup

Validation on 2026-07-14 after moving variable prior golden inputs into the
manifest local-map metadata:

```text
NOCBP_RUN_LINE1000=0 NOCBP_RUN_LATTICE1000=1 make -C nocbp_verilator region-rtl-large
```

Result:

```text
lattice1000 PASS: regions=13, factor_nodes=3842, variable_nodes=992,
                  final MAE 9.54861275, cycles=1229243,
                  DMA load 7466 descriptors / 412660 words,
                  DMA store 4834 descriptors / 11652 words
```

## 37. Region RTL unit regression after manifest cleanup

Validation on 2026-07-14 after the line1000 and lattice1000 large regressions:

```text
for t in global_region_controller_v0 \
         global_region_descriptor_reader_v0 \
         global_region_descriptor_walker_v0 \
         global_region_read_arbiter_v0 \
         global_region_run_list_controller_v0 \
         global_region_scheduler_v0; do
  make -C nocbp_verilator LEVEL=unit TEST="$t" VERILATOR_WARNINGS=none run
done
```

Result:

```text
global_region_controller_v0 PASS
global_region_descriptor_reader_v0 PASS
global_region_descriptor_walker_v0 PASS
global_region_read_arbiter_v0 PASS
global_region_run_list_controller_v0 PASS
global_region_scheduler_v0 PASS
```

## 38. BA lowering gap for full subgraph scheduling

Current RTL status on 2026-07-14:

```text
The global_region_* RTL path runs V0 region images for scalar pairwise synthetic
line/lattice graphs.  The BA/ba_camera_landmark path is not covered by the
current system test because the existing BA helper only exports graph structure
and PE mapping, and the local checkout does not contain data/fr1desk_small.txt.
```

What the existing BA helper provides:

```text
nocbp_verilator/tests/tools/export_gbp_partition_map.py
  graph.n_fac_nodes
  graph.n_var_nodes
  graph.factor_var_edges
  fac_mapping_table
  var_mapping_table
```

What the V0 RTL image builder still needs before BA can run through the same
region descriptor path:

```text
1. A BA dataset source that is present in the local checkout or supplied by the
   test invocation.
2. A BA region builder that converts camera/landmark variables and BA factors
   into PE-local node ids, SPM headers, adjacency entries, state words, and
   factor operand words.
3. A BA manifest that records global-to-local mappings and result-store ranges
   for camera/landmark state and factor messages.
4. A golden checker that reads manifest result addresses instead of relying on
   scalar line/lattice edge metadata.
```

The current line/lattice lowering cannot simply be reused for BA because it
assumes:

```text
one scalar variable state stride
one scalar pairwise factor split into two directed factors
one scalar measurement and one scalar weight per factor
region partition by contiguous variable id ranges
```

BA needs a separate lowering step that preserves the same RTL-facing descriptor
interface but fills different node state, adjacency, and operand layouts.

## 39. Local BA graph/mapping export fallback

2026-07-14 progress toward BA lowering:

```text
nocbp_verilator/tests/tools/export_gbp_partition_map.py now has an opt-in local
fallback for BA graph/mapping export when the macOS checkout does not have the
Linux/Eigen/spdlog/SCOTCH build environment used by the simulator helper.
```

The default BA contract is unchanged:

```text
without NOCBP_BA_DATASET_ALLOW_LOCAL_FALLBACK=1:
  BA input is still locked to data/fr1desk_small.txt
  BA mode is still locked to scotch
  allowed topologies remain 2PE/2x1, 16PE/4x4, and 32PE/8x4
```

The local fallback does two things only when
`NOCBP_BA_DATASET_ALLOW_LOCAL_FALLBACK=1` is set:

```text
1. It accepts ../simulator/data/fr1desk_small.txt or
   ../algorithm/data/fr1desk_small.txt as a local copy of the locked dataset.
2. If simulator-backed graph or SCOTCH helper compilation fails, it parses the
   BAL text directly for graph structure and uses a deterministic factor_id/PE
   and variable_id/PE mapping.  The artifact records this as
   mapping_backend=local_round_robin_fallback and fallback_used=true.
```

Validation:

```text
NOCBP_BA_DATASET_ALLOW_LOCAL_FALLBACK=1 \
python3 nocbp_verilator/tests/tools/export_gbp_partition_map.py \
  --workload bal_fr1desk_small --seed 1 \
  --pes 16 --mesh-x 4 --mesh-y 4 --mode scotch \
  --dataset ../simulator/data/fr1desk_small.txt \
  --output /tmp/bal_fr1desk_small_partition_16pe_4x4_probe.json
```

Result:

```text
BA export fallback probe PASS
  factors=3917
  variables=1236
  factor_var_edges=7834
  mapping_backend=local_round_robin_fallback

BA locked-path guard PASS
  the same command without NOCBP_BA_DATASET_ALLOW_LOCAL_FALLBACK=1 still rejects
  ../simulator/data/fr1desk_small.txt and keeps the locked dataset contract.
```

This does not yet build a BA RTL region image.  It only makes the BA graph and
mapping input available locally so the next step can lower camera/landmark
variables and BA reprojection factors into the V0 region image format.

## 40. BA graph/mapping prerequisite Makefile target

A local prerequisite target now records whether the BA graph/mapping input can
be produced before writing the BA RTL image builder:

```text
make -C nocbp_verilator region-ba-export-probe
```

Result on 2026-07-14:

```text
partition artifact written: .../bal_fr1desk_small_partition_16pe_4x4_probe.json
mode: scotch
pe_count: 16 mesh: 4x4
fallback_used: True
BA region export probe PASS: factors=3917 variables=1236 edges=7834 backend=local_round_robin_fallback
```

This target does not run RTL.  It verifies that the BA graph and PE mapping
artifact needed by the future BA region image builder can be generated in this
local checkout.

## 41. BA region image plan-only sizing

2026-07-15 progress toward BA RTL region lowering:

```text
nocbp_verilator/tests/tools/plan_ba_region_image.py
```

This tool consumes the BA partition artifact and checks whether a simple
camera-chunk region plan can fit the V0 PE-local node-id and SPM layout limits.
It does not emit SPM contents and does not run RTL compute.

Current conservative BA plan assumptions:

```text
region split: one camera per region by default
active variables: core camera plus all landmarks observed by that camera
directed factors: two directed messages per BA observation
factor owner estimate: factor mapping from the partition artifact
variable owner estimate: variable mapping from the partition artifact
camera state estimate: 96 words
landmark state estimate: 48 words
directed BA factor state estimate: 128 words
```

Validation is included in:

```text
make -C nocbp_verilator region-ba-export-probe
```

Result on 2026-07-15:

```text
BA region export probe PASS: factors=3917 variables=1236 edges=7834 cameras=20 landmarks=1216 backend=local_round_robin_fallback
BA region plan PASS: regions=20 camera_cap=1 max_vars_per_pe=21 max_directed_factors_per_pe=36 max_end_word=0x1cfa
```

A larger `NOCBP_BA_REGION_CAMERA_CAP=2` currently fails under these conservative
state-size estimates because some PE images exceed the 16K-word SPM capacity.
This may improve after the real BA state/factor layout is finalized.

Important RTL limitation found during this check:

```text
gbp_compute_core supports FACTOR_BA legality for asymmetric 6->3 and 3->6
message directions, but gbp_pe_compute_subsystem still receives only one
cmd_dof_i value and builds dim_i == dim_o operand descriptors.  Therefore a BA
region image cannot be made executable through the current PE subsystem until
factor commands can carry direction plus separate input/output dimensions.
```

The next functional BA step is therefore not just filling SPM words.  The PE
compute command path must expose enough per-factor metadata to issue BA
6->3/3->6 message operations correctly.

## 42. Compute subsystem dimension derivation status

2026-07-15 update after wiring the region path to the existing compute
subsystem:

```text
compute command convention in the current core:
  dim_i = current/produced message side
  dim_o = neighbor/eliminated side
```

`gbp_pe_compute_subsystem` now derives the two dimensions separately for factor
commands:

```text
factor command:
  dim_i <- cmd_dof_i from the current node header
  dim_o <- cmd_neighbor_dofs_i[0] when adjacency metadata supplies it

belief command:
  dim_i <- cmd_dof_i
  dim_o <- cmd_dof_i
```

There is a deliberate compatibility fallback: if the first neighbor dof is zero,
the subsystem keeps `dim_o = dim_i`.  Existing scalar/SE2/SE3 tests and older
hand-written metadata depend on this because they did not populate the neighbor
DOF field.

The same conversion also derives the compute-core factor type from the dimension
pair instead of treating every factor as scalar:

```text
non-factor command      -> FACTOR_SCALAR
factor, dim_i != dim_o  -> FACTOR_BA
factor, dim_i == dim_o:
  3D -> FACTOR_SE2
  6D -> FACTOR_SE3
  else FACTOR_SCALAR
```

Current validation:

```text
make -C nocbp_verilator LEVEL=unit TEST=gbp_pe_compute_subsystem VERILATOR_WARNINGS=none run
make -C nocbp_verilator region-rtl-smoke
```

Both pass after the change.  The smoke target covers line100 and lattice10x10
region execution; it is still a scalar/symmetric path validation.

Important remaining limitation:

An attempted asymmetric BA smoke test exposed failures inside the compute-core
asymmetric data path, so BA region execution is not claimed to work yet.  The
next BA step is to make the compute-core internals consistently support the
chosen convention above, then add an executable asymmetric factor-message test
before building the BA region image contents.
