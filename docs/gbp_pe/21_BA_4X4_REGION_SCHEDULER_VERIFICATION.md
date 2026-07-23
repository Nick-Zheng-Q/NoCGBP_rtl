# BA 4x4 Region Scheduler Verification Contract

## Change Target

Problem: existing system-level region tests are fixed at four PEs and construct
the legacy generic GBP SPM layout. They cannot consume the deterministic
`fr1desk_small` 16-PE BA images or demonstrate a complete region schedule.

Goal: a Verilator-only 4x4 mesh test top must preload all sixteen generated PE
images, program each PE's factor and variable bitmaps, execute round-robin
Region dwells, and prove every PE reaches `region_done` and
`region_quiescent` after real NoC traffic has drained.

Scope: `ba_mesh_4x4_region_top`, its C++ harness, and its test manifest. The
existing `gbp_pe`, image format, NoC protocol, and global RTL region controller
are not changed by this test-only integration.

Each PE owns its factor/variable phase state and switches after its own current
phase has no pending scheduler or control context. There is no all-PE factor
barrier: a PE may enter its variable phase while another PE remains in its
factor phase. A single PE still schedules only its selected phase and does not
use ready nodes of the other type to fill a blocked cycle.

The DRAM-timing extension adds four instances of the existing shared
`dma_engine`, one for each 2x2 PE tile. It does not add a BA-specific DMA or any
GBP arithmetic. Each DMA reaches the four existing `gbp_pe` SPM client ports in
its tile and exposes one AXI master at the simulation boundary. Direct DPI
preload remains available as the fast scheduler regression; DMA preload is the
path used when measuring memory-system latency with Ramulator.

Constraints: the mesh is exactly 4x4, uses the image's `(x,y)` coordinates,
and exposes no whitebox command or injected-fetch path. The host writes one
bitmap chunk at a time; a write is accepted only when
`bitmap_wr_valid_i && bitmap_wr_ready_o`. A region starts only from a one-cycle
`region_start_i` pulse after bitmap programming. Reset is active-low at the
test-top boundary and clears all PE scheduler state.

Each 2x2 tile accepts at most one DMA descriptor at a time. The descriptor PE
ID is tile-local: `0=(0,0)`, `1=(1,0)`, `2=(0,1)`, and `3=(1,1)` within the
tile. AXI read responses on each exposed master remain in address-request order,
as required by `dma_engine`; backpressure may delay but must not drop, duplicate,
or reorder a beat. No DMA burst crosses a 64-byte cache line.

Validation: build the deterministic images, preload all 16 SPMs through the
DPI memories, and require all 16 bits of both done and quiescent status before
each dwell timeout. At quiescence the harness snapshots state by global
variable ID and physical factor ID, then overlays it on the next Region's PE
placement. This preserves variable prior/belief/mean state plus both directed
messages, nonlinear cache, damping, and relinearization counters. Epochs 3 and
8 reset every persisted factor's relinearization counter to one. The harness
also records physical fetch request/response observations and rejects
non-finite published BA messages.

Acceptance: an image-preloaded 4x4 system test completes each Region without
host-side fetch injection or individual node command injection. A fixed-dwell
run is a scheduling/transport and state-migration test, not numeric convergence
proof. Performance publication remains blocked until an ARE/convergence check
in `NOCBP_BA_TARGET_RUN=1` reaches the YAML threshold of 1.7 before the
30,000,000-cycle cap and is compared with the simulator result. The harness
computes ARE from persisted global means with the simulator's reprojection
definition after each complete three-Region sweep. Until that run passes, the
static image manifest keeps `target_runtime_complete=false`.

The scheduler/transport regression uses four persistent dwells and must observe
the exact Region sequence `0 -> 1 -> 2 -> 0`. Every dwell must reach all-PE done
and quiescent status below its timeout, with zero common-core failures, zero
stream errors, and no completion queue or control context left occupied. This
four-dwell gate specifically covers completion-consumer backpressure and state
migration across a complete Region wrap.

The control regression must also cover a high-degree variable discovered while
an older command holds the compute command slot.  A resolved local message may
stall in the local reader until the older command retires, after which the same
streaming context must acquire the slot and release the reader.  The test fails
if a message descriptor is exposed before that context is selected or if the
reader remains in `S_PARSE_HDR` after the older command is accepted.

## Module Interface Spec

Module: `ba_mesh_4x4_region_top`.

Responsibilities:

- Instantiate sixteen unmodified `gbp_pe` instances and a 4x4 BaseJump mesh.
- Route a single host bitmap-write channel to the selected PE.
- Broadcast a region clear/start mask and one common `k_local` value.
- Expose aggregate per-PE active, factor-done, variable-done, done, and
  quiescent status to the C++ harness.
- Instantiate four unmodified `dma_engine` blocks. Tile IDs use
  `tile=(y>>1)*2+(x>>1)` and local PE IDs use
  `local_pe=((y&1)<<1)+(x&1)`; no division or modulo operator is required in
  the synthesizable mapping.
- Connect each tile DMA directly to the existing SPM read/write client port of
  its four PEs and expose four independent AXI master interfaces.

Important ports:

- `bitmap_target_pe_i[3:0]` selects a PE ID `y*4+x`; the target samples all
  bitmap fields only on its valid/ready handshake.
- `bitmap_is_factor_i`, `bitmap_next_i`, `bitmap_chunk_idx_i`,
  `bitmap_data_i`, and `bitmap_mask_i` use the existing PE bitmap contract and
  remain stable while a write is stalled.
- `region_clear_i[15:0]` and `region_start_i[15:0]` are one-cycle pulses to
  individual PEs. `region_k_local_i[7:0]` is sampled with `region_start_i`.
- `region_done_o[15:0]` and `region_quiescent_o[15:0]` are PE outputs; a
  region is terminal only when every selected PE asserts both.
- `tx_fetch_req_active_o[15:0]` and `tx_fetch_resp_active_o[15:0]` expose the
  normal PE-to-NoC request/response valid activity for system-test accounting;
  they do not alter handshake behavior.
- `dma_desc_*_i[3:0]` and `dma_desc_ready_o[3:0]` are four independent
  ready/valid descriptor channels. Descriptor payload remains stable until its
  channel handshakes.
- `dma_busy_o`, `dma_done_valid_o`, `dma_done_tag_o`, `dma_done_pe_id_o`, and
  `dma_error_o` report completion per tile; `done_pe_id` is tile-local.
- `dma_axi_*[3:0]` are four AXI4 master channels without an ID field. The
  timing model must return each tile's read responses in that tile's accepted
  AR order and assert `rlast` on the final beat of every accepted burst.

Timing and corner cases:

- The top contains no combinational path from a PE's bitmap ready output to a
  different PE's bitmap valid input.
- The 4-bit target encoding covers exactly PE IDs `0..15`.
- Image preload completes before reset release, so no scheduler or NoC client
  accesses partially initialized SPM contents.
- DMA preload completes before bitmap programming or region start. The harness
  treats any asserted `dma_error_o` as a test failure and does not count a DMA
  descriptor complete until `dma_done_valid_o` is observed.
- The image schedule distinguishes schedulable core variables from resident
  read-only halo variables. Halo state is restored across dwells but halo local
  IDs are never written into the variable-phase bitmap.
- A reset between dwells clears only microarchitectural transient state. The
  harness restores the captured algorithm state before reset release.
- The harness waits for quiescence rather than treating PE phase completion as
  a transport-complete event.
- The harness records each PE's first factor-to-variable switch and first
  variable completion. At least one mixed-phase cycle must be observed whenever
  those local switch times differ; this guards against accidentally adding a
  global factor barrier.

## Verified Four-Dwell Result

The optimized four-thread Verilator model completed the required persistent
sequence on 2026-07-19 with a 500,000-cycle limit per dwell:

| Epoch | Region | Cycles | Core failures | Stream errors |
|---:|---:|---:|---:|---:|
| 0 | 0 | 246,862 | 0 | 0 |
| 1 | 1 | 233,244 | 0 | 0 |
| 2 | 2 | 197,465 | 0 | 0 |
| 3 | 0 | 228,143 | 0 | 0 |

The harness reported `PASS first_region=0 dwells=4 persistent=1`.  Wall time was
4 minutes 47.14 seconds at approximately four fully utilized host cores, with a
20,060 KiB maximum resident set.  Region 2 completed normally rather than
remaining in the former PE1 local-reader/stream-descriptor wait cycle.

After correcting the image schedule so halo variables remain resident but are
not inserted into the variable bitmap, the four-dwell run was repeated on
2026-07-19. The schedulable core-variable counts were 472/418/346 and the
resident halo counts were 127/237/91. The run again completed with zero core
failures and zero stream errors:

| Epoch | Region | Cycles |
|---:|---:|---:|
| 0 | 0 | 238,280 |
| 1 | 1 | 225,989 |
| 2 | 2 | 198,279 |
| 3 | 0 | 229,671 |

The total was 892,219 cycles for 14,062 scheduled directed-factor/core-variable
commands, or 63.45 cycles/command. Wall time was 4 minutes 42.12 seconds at
397% host CPU and 20,072 KiB maximum resident set.

After the shared LDLT controller optimization, a same-image, same-command
Region-0 run completed on 2026-07-19 with zero core failures and zero stream
errors:

| Revision | Region cycles | GBP commands | Cycles/command | Commands/1,000 cycles |
|---|---:|---:|---:|---:|
| Pre-LDLT optimization | 238,280 | 3,750 | 63.54 | 15.74 |
| Shared LDLT optimized | 234,305 | 3,750 | 62.48 | 16.00 |
| Continuous local SPM reads | 186,037 | 3,750 | 49.61 | 20.16 |
| Cache-write overlap | 183,444 | 3,750 | 48.92 | 20.44 |
| Rejected dynamic Huber slots plus chaining | 188,470 | 3,750 | 50.26 | 19.90 |
| Rejected fixed Huber slots plus chaining | 185,185 | 3,750 | 49.38 | 20.25 |
| Restored staged Huber control | 183,444 | 3,750 | 48.92 | 20.44 |
| Matching simulator schedule | 173,267 equivalent | 3,750 | 46.2045 | 21.64 |

The isolated 6x6, seven-RHS solver improved from 296 to 225 cycles, while the
Region improved by 3,975 cycles, or 1.67%.  The new aggregate PE-cycle split is
44.99% shared core, 36.29% BA nonlinear frontend, 4.84% fetch-only,
5.21% scheduler/context, and 8.66% completion wait.  Common-core solve is
24.52% of PE-cycles.  The BA load profile identifies the next target: local
SPM request issue and response wait each consume 13.47% because
`read_stream_engine` currently alternates a request cycle with a response-wait
cycle.  This is separate from the existing eight-entry remote-fetch
scoreboard.

The continuous-read and cache-overlap rows were measured with the same Region-0
image and command count.  The accepted 183,444-cycle run has zero core failures
and zero stream errors.
Its aggregate split is 57.54% shared core, 15.39% nonlinear frontend, 7.23%
fetch-only, 10.15% scheduler/context, and 9.68% completion wait.  The remaining
cycles/command difference from the simulator is 5.87%.

The remote scoreboard averages 0.73 outstanding requests, exceeds one request
in 6.12% of PE-cycles, and reaches eight at peak.  A full-system experiment that
removed the per-source restriction made progress only through 350
directed-factor messages before producer request FIFOs and forward NoC traffic
entered a request/response backpressure cycle.  The 16-entry producer FIFO is
large enough for at most one request from each of the other 15 PEs in this
mesh.  The restriction was restored and the 11-case scoreboard suite plus the
full Region regression pass.

The two Huber rows use the same generated image, command count, four model
threads, and 500,000-cycle timeout.  Dynamic slot packing had only a 0.12%
aggregate opportunity.  Huber dependency chaining reduced the isolated
frontend by seven cycles, but changed when individual PEs entered NoC-heavy and
variable phases.  The slowest-PE tail increased enough to dominate the local
saving.  Both changes were removed; the final run exactly reproduced 183,444
cycles, with zero core failures and zero stream errors.

## Four-Tile DMA And Ramulator Result

The 4x4 wrapper now instantiates one existing `dma_engine` per 2x2 PE tile and
connects each engine to the four existing PE SPM client ports in that tile. The
testbench can enable four DDR4-2400 Ramulator timing instances with
`NOCBP_BA_DMA_RAMULATOR=1`. The four engines load one PE concurrently per round,
so sixteen complete 64 KiB SPM images require four descriptor rounds.

The first Region-0 comparison on 2026-07-19 used the same four-thread Verilator
binary and the same generated images for both runs. After DMA preload, the
harness resets transient PE, DMA, and SPM-arbiter control state while preserving
the loaded DPI-backed SPM contents. This makes the compute run directly
comparable with the DPI preload baseline:

| Mode | Cold preload cycles | Region cycles | GBP commands | Cycles/command |
|---|---:|---:|---:|---:|
| DPI preload | not modeled | 238,280 | 3,750 | 63.54 |
| Four-tile Ramulator preload | 66,482 | 238,280 | 3,750 | 63.54 steady |
| Ramulator, cold load amortized into one dwell | 66,482 | 304,762 total | 3,750 | 81.27 |

Each tile issued 4,096 cacheline-bounded requests and received 32,768 64-bit
beats. All 4,096 requests completed with zero retries and zero AR stall cycles;
average Ramulator completion latency was 29.88 cycles, peak AXI outstanding was
16, and ordered-response wait was 983 cycles. The Region completed with zero
common-core failures and zero stream errors. The steady Region throughput is
15.74 GBP commands per 1,000 cycles. Charging the entire 1 MiB cold image load
to this single dwell reduces the amortized throughput to 12.30 commands per
1,000 cycles; it does not change steady GBP execution because the current Region
run performs no DRAM request after preload.

The comparable simulator result remains 46.2045 cycles/command, or 21.64
commands per 1,000 cycles.  The table above records the original 238,280-cycle
compute baseline used for the DMA experiment.  With the later compute-path
optimizations, steady RTL execution is 48.92 cycles/command, 5.87% higher than
the simulator; the 66,482-cycle cold preload cost has not yet been re-amortized
against that newer binary.  Charging the deliberately conservative full-SPM
cold load is therefore still reported only as a separate memory-system cost.
This cold-load number is not yet an exact simulator memory-traffic comparison:
the RTL test loads all SPM words, including zero/unreferenced capacity, and does
not yet issue the simulator's dynamic Region section loads and result stores.

The validated build uses the monolithic mt4 Verilator config before the RTL
file list, `--threads 4`, `--verilate-jobs 1`, `--build-jobs 2`,
`--output-split 5000`, and `--output-split-cfuncs 500`. Generated hot-path code
uses `OPT_FAST=-O3` and `OPT_GLOBAL=-O3`; initialization-only `Slow.cpp` code
uses `OPT_SLOW=-O1`. Generation took about one minute and the bounded two-job
compile took 8 minutes 41.55 seconds with a 339,904 KiB maximum resident set.

## Runtime Section Load And Result Store

The exact Region-0 run was repeated after extending the shared Ramulator AXI
BFM with timed AW/W/B handling and changing the image builder to emit aligned
section descriptors. This supersedes the full-SPM preload-only limitation in
the preceding subsection. The same four existing tile DMA engines now load
manifest sections before Region start and store quiescent variable/factor
state afterward.

| Phase | Cycles | Words | Descriptors |
|---|---:|---:|---:|
| Manifest section load | 56,690 | 204,176 | 168 |
| GBP Region execution | 183,444 | n/a | 3,750 commands |
| Mutable-state result store | 112,593 | 131,794 | 30 |
| DRAM-timed total | 352,727 | n/a | n/a |

The Region execution exactly reproduced the accepted 183,444-cycle compute
result with zero core failures and zero stream errors. The result-store
scoreboard compared every one of the 131,794 words with the quiescent SPM and
passed. End-to-end throughput, including both memory phases, is 10.63 GBP
commands per 1,000 cycles; compute-only throughput remains 20.44.

Across four controllers, section loading issued 12,888 Ramulator reads and
consumed 102,088 AXI 64-bit beats. All requests completed with zero retry and
zero AR stall cycles; the per-controller average completion latency was
34.04 to 36.31 cycles. Result storage issued 65,897 single-beat writes, again
with zero retry or AXI stall cycles. Ramulator called each completion at the
final DDR4 WRITE command, after which the BFM updated backing memory and
released AXI B. Average AW-to-WR-command time was 2.26 cycles because the
sequential state ranges mostly hit open rows.

This baseline store result was deliberately conservative in bandwidth
accounting. The pre-optimization `dma_engine` emitted one 64-bit AW/W/B
transaction at a time, while the
Ramulator interface schedules at 64-byte transaction granularity. Therefore
eight adjacent stores are not coalesced into one DRAM request. The run models
latency and ordering correctly for that narrow-store DMA, but it is
not a claim of optimal DRAM write bandwidth. Wall time was 2 minutes 12.93
seconds at 396 percent host CPU with a 26,140 KiB maximum resident set.

### Cacheline-bounded store burst result

The same exact Region-0 workload was rerun after changing `dma_engine` to
reuse its eight-beat load FIFO for SPM-to-DRAM store bursts. The DMA collects
up to eight beats without crossing a 64-byte boundary, issues one AW, streams
the buffered W beats, and waits for one B response. The SPM fill logic follows
the arbiter's delayed-ready protocol and can accept one returned beat per cycle
after the initial response latency. No GBP arithmetic unit or second DMA FIFO
was added.

| Phase | Single-beat store | Bursted store | Change |
|---|---:|---:|---:|
| Manifest section load | 56,690 | 56,623 | -67 |
| GBP Region execution | 183,444 | 183,444 | 0 |
| Mutable-state result store | 112,593 | 44,471 | -68,122 (-60.5%) |
| DRAM-timed total | 352,727 | 284,538 | -68,189 (-19.3%) |

The 65,897 write beats were carried by 8,262 Ramulator write requests, or
7.98 beats per request. All writes completed with zero retry, AW stall, W
stall, or B wait cycles. Per-controller completion latency averaged 9.78 to
9.89 cycles. The result-store scoreboard again compared all 131,794 words and
passed. Compute-only throughput remains 20.44 commands per 1,000 cycles;
end-to-end throughput increases from 10.63 to 13.18. Wall time was 1 minute
46.97 seconds at 396 percent host CPU with a 26,028 KiB maximum resident set.

## Overlapped Store And Next-Region Preload Result

The 2026-07-20 run uses the final-round completed-node walker retirement as the
automatic-store trigger. A descriptor is released only after the selected PE's
write buffers are empty. The host supplies the next-Region preload descriptor
set; RTL schedules those loads concurrently with current-Region execution and
holds quiescence-class loads behind the tile's mandatory-store barrier.

An initial Region-0 store mismatch exposed an independent fetch-path bug. A
remote BA factor returned its complete 72-word record into a 34-word staging
entry. For physical slot 31, response word 48 wrapped the 14-bit SPM address to
word 14 and overwrote live variable state. The fixed pull server recognizes the
BA-factor header and returns only its 27/9-word directed message. Generated
variable adjacency entries use message slot zero, and the response collector
also enforces the reservation capacity. Unit coverage includes a two-word
reservation at the top of SPM followed by a malformed four-word response.

The four-thread O3 4x4 model then passed the three-Region Ramulator run:

| Region | Compute complete | Transition tail | Compute plus overlapped DMA | Standalone preload |
|---|---:|---:|---:|---:|
| 0 | 176,583 | 98,957 | 275,540 | 56,623 |
| 1 | 170,144 | 91,398 | 261,542 | 0 |
| 2 | 141,848 | 83,390 | 225,238 | 0 |

Every Region reported zero repeated variable completions and a maximum of one
completion per variable. The harness compared all automatic-store words with
the quiescent SPM and checked next-Region preload contents. All three checks
passed. The zero standalone preload for Regions 1 and 2 means those loads
completed during the preceding Region rather than after the Region boundary.
Region 0 including its cold preload took 332,163 cycles.

## 2026-07-21 Lane And Transition Sweep

The configurable physical-lane experiment kept the 12-lane logical request
interface and instantiated nine FMA pipelines per PE. On the same Region-0
image, the exact 12-lane baseline was 137,690 cycles and the nine-lane model
was 139,430 cycles: +1,740 cycles or +1.264%. Removing three lanes per PE
removes 507 registered bits per PE and 8,112 bits across 16 PEs, plus 48 FMA
pipeline instances across the chip. It adds no register or compute instance.

The transition experiment retained one contiguous factor-state store per PE
and released it after a host-programmed final-factor-commit threshold. The
threshold uses the descriptor's existing `trigger_node` field. RTL adds one
11-bit saturating counter per PE (176 registered bits chip-wide), 16 11-bit
incrementers, and four selected 11-bit comparators. It adds no FMA, divider,
DMA engine, or descriptor entry. The scheduler unit regression verified that
the store remains blocked below the programmed commit count and while SPM
writes are pending.

The 12-lane, four-thread O3 model passed a three-dwell Ramulator run with every
automatic store and next-Region preload compared word-for-word:

| Region | Previous compute | Previous tail | Previous total | Count-trigger compute | Count-trigger tail | Count-trigger total | Total change |
|---|---:|---:|---:|---:|---:|---:|---:|
| 0 | 139,716 | 98,593 | 238,309 | 137,455 | 75,420 | 212,875 | -25,434 (-10.67%) |
| 1 | 125,103 | 90,885 | 215,988 | 124,537 | 69,580 | 194,117 | -21,871 (-10.13%) |
| 2 | 114,287 | 82,546 | 196,833 | 114,022 | 63,849 | 177,871 | -18,962 (-9.63%) |

Across the three Regions, total time fell from 651,130 to 584,863 cycles,
or 10.18%. Transition tail fell from 272,024 to 208,849 cycles, or 23.22%.

The convergence gate is still open. A timed target run completed the first
0->1->2 sweep with ARE 201.971120539, then the Region-2-to-0 transition needed
more than the current 512 descriptors in DMA tile 2 and configuration stopped
at descriptor 513. A functional host-overlay experiment avoids that capacity
limit but is not equivalent to the DMA migration: Region 1 stopped with PE1
holding one remote-data context after the NoC became empty. Neither run is a
convergence PASS. The simulator oracle is healthy and first crosses the 1.7
threshold at its reported iteration 37 (ARE 1.65039; iteration 36 is 1.71097).
The manifest must retain `target_runtime_complete=false` until the RTL
multi-sweep migration path is fixed and reaches the same threshold class.
