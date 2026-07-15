# Subgraph scheduling interface plan

Status: interface background.  The current RTL-facing V0 descriptor format,
implemented modules, environment variables, and validation results are tracked in
`docs/gbp_pe/17_REGION_IMAGE_FORMAT.md`.

This document defines the first interface target for running graphs that are too large or too irregular to keep as one fixed PE-local image.  It is intentionally an interface document, not a final partitioning algorithm.  The subgraph selection policy still runs in software for V0.

## 1. Goal

The goal is to let the host/global scheduler run a sequence of loaded subgraphs:

```text
DRAM subgraph image
  -> DMA load into each PE SPM
  -> PE runs factor phase and variable phase using active bitmaps
  -> PE reports completion and dirty result information
  -> DMA stores selected results/messages back to DRAM when needed
  -> global scheduler chooses the next subgraph
```

C++ system tests should move toward this same path.  Direct C++ writes to PE SPM should remain only for low-level bring-up or failure inspection.

## 2. Current assumptions from RTL path

Current RTL uses PE-local node IDs inside the loaded image:

```text
variable local slot: var_bitmap[index] maps to local variable node id
factor local slot:   fac_bitmap[index] maps to local factor node id
NoC packet:          PE coordinates + PE-local node/message ids
```

The host/loader owns the global-to-local mapping when it builds the subgraph image.  A PE does not need to know another PE's global node ID during compute.  Remote fetch and notification use the mapped destination PE coordinates and local slot IDs already written into adjacency/mapping data.

## 3. DRAM-side subgraph descriptor

A subgraph descriptor should be stored in DRAM and read by host/global control.  First version fields:

```text
subgraph_id
iteration_count_for_this_subgraph
num_pe_images
pe_image_desc_base
result_store_desc_base
status_store_addr
```

Each PE image descriptor contains:

```text
pe_id
load_section_count
load_section_desc_base
variable_bitmap_words
variable_bitmap_dram_addr
factor_bitmap_words
factor_bitmap_dram_addr
local_map_count
local_map_dram_addr
```

Each load section descriptor contains:

```text
dram_addr
spm_word_addr
word_count
section_type
```

`section_type` is for debug/statistics and for deciding result writeback policy.  The DMA does not need to interpret it for a plain copy.

Suggested section types:

```text
node_headers
variable_state
factor_state
variable_adjacency
factor_adjacency
reverse_index
remote_mapping
initial_staging_or_result
```

## 4. Local mapping table

The subgraph loader must be able to map global IDs to local PE slots and later map local results back to global IDs.

Minimum table entry:

```text
global_id
node_type        // variable or factor/factor-message
pe_id
local_slot_index
local_node_id
state_base
state_words
flags
```

This table can live in DRAM.  The PE does not need to read the full table for normal compute.  It is used by:

```text
host/global scheduler
DMA image builder
result store/checker
subgraph boundary update code
```

For NoC correctness, adjacency entries inside SPM must already contain the destination PE coordinate and destination local node/message slot.

## 5. PE start interface

The preferred system-level start path is bitmap-based, not per-node command loops and not contiguous range start.

For each PE and each phase:

```text
factor phase:
  write factor active bitmap
  start PE phase
  PE round-robins over active factor slots
  PE sets visited bit when each selected factor finishes
  PE done when all active factor slots are visited and in-flight work is drained

variable phase:
  write variable active bitmap
  start PE phase
  PE round-robins over active variable slots
  PE sets visited bit when each selected variable finishes
  PE done when all active variable slots are visited and in-flight work is drained
```

Only two per-slot bits are required for this synchronous phase model:

```text
active bit:  this slot should run in the current phase
visited bit: this slot has already run in the current phase
```

A separate inflight bit can be internal to the scheduler/compute path if more than one command can be outstanding later, but it does not need to be part of the host-visible bitmap format for the first synchronous implementation.

Phase switching rule:

```text
factor -> variable only after all PE factor tokens commit writeback
variable -> next factor/subgraph only after all PE variable tokens commit writeback
```

## 6. Dirty result reporting

For the first subgraph version, do not write every SPM word back by default.  Only store results needed by the next subgraph or by final convergence checking.

Recommended result classes:

```text
variable belief result: eta/lambda/mu or compact belief state
factor-owned message result: directed message payload needed by another subgraph
convergence result: residual/MAE contribution or per-variable error contribution
status counters: completed node count, error flags, optional cycle counters
```

A PE should report which result slots are dirty after a subgraph.  First version can be conservative:

```text
all active variable slots dirty after variable phase
all active factor-message slots dirty after factor phase if their message leaves the current subgraph or must persist globally
```

Later this can be reduced using per-result dirty bitmaps.

## 7. Result store descriptor

Result store descriptor fields:

```text
pe_id
source_spm_word_addr
word_count
dram_addr
result_type
global_id_or_edge_id
```

The store path may be generated by host/global scheduler from the local mapping table.  The PE only needs to expose completion/status and maintain the result data in SPM until DMA store completes.

## 8. Inter-subgraph message ownership

For directed pairwise messages, the current compute path treats a directed factor-message node as owning its output message.

Across subgraphs, use this rule:

```text
message owner: directed factor-message node that produced the message
message consumer: variable node whose adjacency points to that message
```

If owner and consumer are in the same loaded subgraph, the message can stay in SPM and be fetched through local/remote PE paths.

If owner and consumer are not both resident in the same subgraph, the produced message must be stored to DRAM and loaded into the later consumer subgraph image or fetched through a future global message cache path.

For the first implementation, use DRAM store/load at subgraph boundaries.  Do not add a global message cache until the simpler path works.

## 9. Global scheduler sequence

First version sequence:

```text
for each global iteration:
  for each subgraph in chosen order:
    DMA load subgraph image sections
    write active factor bitmap to each PE
    start factor phase
    wait all PEs factor done
    write active variable bitmap to each PE
    start variable phase
    wait all PEs variable done
    DMA store selected dirty results/messages
    update global status / convergence summary
```

The current RTL implementation follows this sequence through four small
controllers:

```text
global_region_run_list_controller_v0
  -> global_region_descriptor_reader_v0
  -> global_region_descriptor_walker_v0
  -> global_region_controller_v0
```

The run-list controller can either run one region per host start or preload a
list of run-header addresses and run the full list from one start.  The full
descriptor word layout is defined in
`docs/gbp_pe/17_REGION_IMAGE_FORMAT.md`.

For synthesis, `global_region_scheduler_v0` wraps this same controller chain
without the Verilator whitebox debug ports from `mesh_2x2_gbp_system_top`.

This is intentionally synchronous.  It avoids partially updated asynchronous semantics for nonlinear problems.

Later optimizations can overlap:

```text
DMA load next subgraph while current subgraph computes
DMA store previous subgraph while current subgraph computes
```

but the first version should keep phase and subgraph boundaries explicit.

## 10. C++ test migration path

Current synthetic tests still directly read/write PE SPM through DPI for validation.  Migration path:

1. Keep low-level direct SPM tests for bring-up.
2. For system tests, construct a DRAM subgraph image.
3. Use DMA load to populate PE SPM.
4. Start PE bitmap phases.
5. Use DMA store or result status area for validation.
6. Compare result DRAM against C++ golden model.

## 11. Tests to add

Recommended order:

```text
L0: one PE, one subgraph, one variable/factor pair, DMA load, bitmap start, DMA store result
L1: 2 PE, one remote message, one subgraph
L2: 4 PE, one subgraph, line10
L3: two subgraphs, line split in half, boundary message stored through DRAM
L4: lattice10x10 split into multiple subgraphs
L5: line1000/lattice1000 using multiple subgraphs
```

## 12. Open decisions requiring user guidance

These should not be guessed in RTL:

```text
1. How to partition BA graphs into subgraphs.
2. Whether subgraphs overlap in variables/factors or are disjoint plus boundary messages.
3. How many local iterations a subgraph runs before switching.
4. Whether global ordering is fixed, residual-based, or application-driven.
5. Which data must be stored after every subgraph and which can remain local.
6. Whether relinearization happens every global iteration or only on selected subgraphs.
```

## 13. V0 decisions now defined

The concrete V0 region image format, PE-visible bitmap/counter semantics, quiesce rule, and descriptor fields are defined in:

```text
docs/gbp_pe/17_REGION_IMAGE_FORMAT.md
```

In short, V0 uses software-built region images, round-robin region order, per-node committed-writeback counts for `k_local`, halo-variable read-only bits, explicit PE/DMA/NoC quiesce before switching, and DRAM store/load for boundary messages.
