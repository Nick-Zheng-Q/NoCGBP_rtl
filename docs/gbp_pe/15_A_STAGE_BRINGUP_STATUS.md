# A-stage bring-up status before DC PPA decisions

This note records the work that can be done before DC returns area, timing, and power numbers.
It separates simulation/dataflow work from hardware tradeoffs that should wait for PPA.

## 1. SPM model policy

Simulation now keeps two SPM paths:

- `v/gbp_pe/spm_bank.sv` is the synthesizable SPM and remains the default for unit tests, integration lint, and DC.
- `nocbp_verilator/sim/spm_bank_dpi.sv` is only used by tests whose filelist explicitly includes it.

The Verilator Makefile detects `spm_bank_dpi.sv` in the filelist and adds:

```text
-CFLAGS -DNOCBP_USE_DPI_SPM=1
```

That keeps DPI helper functions out of C++ tests that do not instantiate the DPI SPM.
The current `mesh_small_gbp_10node` system test still uses the DPI SPM because it checks PE SPM contents directly after compute.  The DMA-load path is enabled by environment variables and is used for end-to-end loader testing.

## 2. DMA load path

The current dataset path can build a host-side loader image, pack it into the DRAM model, and load it into PE SPM through DMA before PE compute starts:

```text
C++ dataset loader -> loader image -> DRAM model -> DMA load -> PE run
```

The synthetic dataset path uses section ranges by default when loader sections are present.  This avoids hundreds of small descriptors.  The C++ output prints all three costs when sections exist:

```text
footprint ranges
section ranges
chosen DMA load plan
```

SPM-to-DRAM dump remains optional and is not required for the current synthetic runs before subgraph scheduling needs result writeback.

## 3. System tests to run before DC

A helper script runs small line/lattice DMA-load smoke tests:

```bash
nocbp_verilator/tests/system/run_a_stage_smoke.sh
```

It generates:

```text
line100, stride anchors, directed pairwise, DMA load, GS DMA, 2 iterations by default
lattice10x10, stride anchors, directed pairwise, DMA load, GS DMA, 1 iteration by default
```

Iteration counts can be overridden:

```bash
NOCBP_LINE_ITERS=5 NOCBP_LATTICE_ITERS=3 nocbp_verilator/tests/system/run_a_stage_smoke.sh
```

## 4. Observed A-stage smoke results

Validated commands:

```bash
python3 nocbp_verilator/tests/tools/generate_synthetic_1d_dataset.py \
  --preset line100 --anchor-mode stride --anchor-stride 16 \
  --output /tmp/nocgbp_line100_a.json

NOCBP_USE_DMA_LOAD=1 NOCBP_USE_GS_DMA=1 \
NOCBP_SYNTHETIC_DATASET=/tmp/nocgbp_line100_a.json \
NOCBP_SYNTHETIC_PAIRWISE_DIRECTED=1 NOCBP_DATASET_ITERS=2 \
NOCBP_REMOTE_FACTORS=1 \
make -C nocbp_verilator LEVEL=system TEST=mesh_small_gbp_10node VERILATOR_WARNINGS=none run
```

Result:

```text
line100: initial MAE 9.99999981
iter1 MAE 7.61347166
iter2 MAE 6.21912298
DMA load: 8 descriptors, 20,824 words, 31,253 cycles via GS DMA
compute: 9,880 cycles for 2 iterations
throughput: 0.060324 command/cycle
compute busy: 96.31% average
```

Validated lattice smoke:

```bash
python3 nocbp_verilator/tests/tools/generate_synthetic_1d_dataset.py \
  --preset lattice10x10 --anchor-mode stride --anchor-stride 16 \
  --output /tmp/nocgbp_lattice100_a.json

NOCBP_USE_DMA_LOAD=1 NOCBP_USE_GS_DMA=1 \
NOCBP_SYNTHETIC_DATASET=/tmp/nocgbp_lattice100_a.json \
NOCBP_SYNTHETIC_PAIRWISE_DIRECTED=1 NOCBP_DATASET_ITERS=1 \
NOCBP_REMOTE_FACTORS=1 \
make -C nocbp_verilator LEVEL=system TEST=mesh_small_gbp_10node VERILATOR_WARNINGS=none run
```

Result:

```text
lattice10x10: initial MAE 9.99999981
iter1 MAE 6.85254975
DMA load: 8 descriptors, 35,080 words, 52,637 cycles via GS DMA
compute: 8,521 cycles for 1 iteration
throughput: 0.053984 command/cycle
compute busy: 94.44% average
```

## 5. Performance counters available before DC

The system test prints:

```text
total cycles
completed commands and throughput
factor/variable latency
compute busy utilization
compute command fire/stall
SPM read valid/fire/stall and visible stall reasons
NoC packet fire counts
remote fetch request/response/data counts
per-core state breakdown
per-resource issue/lane-utilization counters
DMA descriptor count, word count, and load cycles
SPM written footprint by bank
```

These counters are enough to continue dataflow and software-driven scheduling analysis before area/timing results are available.

## 6. Work that still should wait for DC PPA

Do not decide these from functional simulation alone:

```text
increase or reduce SCHUR FMA lanes
increase or reduce BEL_MSG add lanes
add more LDLT lanes
expand staging buffer from 4KB-style use to a larger multi-slot design
implement true multi-node compute pipeline overlap
change NoC endpoint buffering for area/timing reasons
```

Those decisions need at least PE-level area, critical path, slack, and rough switching/power information.

## 7. Optional large smoke script

For larger pre-DC checks, use:

```bash
nocbp_verilator/tests/system/run_a_stage_large.sh
```

Default behavior:

```text
line1000, stride anchors, directed pairwise, DMA load, GS DMA, 1 iteration
lattice1000 skipped by default
```

Useful options:

```bash
NOCBP_LINE_ITERS=5 nocbp_verilator/tests/system/run_a_stage_large.sh
NOCBP_RUN_LATTICE1000=1 NOCBP_LATTICE_ITERS=1 nocbp_verilator/tests/system/run_a_stage_large.sh
NOCBP_ANCHOR_STRIDE=64 nocbp_verilator/tests/system/run_a_stage_large.sh
```

The lattice1000 run is gated because it is longer and should not be part of every quick regression.

## 8. Machine-readable summary line

Synthetic dataset runs now print one grep-friendly line:

```text
A_STAGE_SUMMARY dataset=... iterations=... initial_mae=... best_mae=... compute_cycles=... cycles_per_iter=... factor_nodes=... variable_nodes=... dma_load_cycles=... dma_load_desc=... dma_load_words=... throughput_cmd_per_cycle=... busy_avg_pct=...
```

This is intended for scripts that compare compute-only and DMA-load runs without parsing the full human-readable breakdown.

## 9. Large A-stage one-iteration results

Large pre-DC checks were run with directed pairwise factors, DMA load, GS DMA, remote factors, and stride anchors.

### line1000

Command:

```bash
NOCBP_LINE_ITERS=1 nocbp_verilator/tests/system/run_a_stage_large.sh
```

Observed summary:

```text
DMA load total_cycles=314761 descriptors=12 words=209824 via_gs
Iteration 1 MAE = 9.59344753 improvement = 0.40655246 cycles=45958 factor_cycles=33108 variable_cycles=12810 gap_cycles=40
A_STAGE_SUMMARY dataset=.../nocgbp_line1000_a.json iterations=1 initial_mae=9.99999998 best_mae=9.59344753 compute_cycles=45958 cycles_per_iter=45958.00 factor_nodes=1998 variable_nodes=1000 dma_load_cycles=314761 dma_load_desc=12 dma_load_words=209824 throughput_cmd_per_cycle=0.065233 busy_avg_pct=99.10
```

### lattice1000

Command:

```bash
NOCBP_RUN_LINE1000=0 NOCBP_RUN_LATTICE1000=1 NOCBP_LATTICE_ITERS=1 \
  nocbp_verilator/tests/system/run_a_stage_large.sh
```

Observed summary from the same configuration, with `lattice1000` enabled:

```text
DMA load total_cycles=557769 descriptors=16 words=371824 via_gs
Iteration 1 MAE = 9.54859522 improvement = 0.45140475 cycles=80580 factor_cycles=63822 variable_cycles=16718 gap_cycles=40
A_STAGE_SUMMARY dataset=.../nocgbp_lattice1000_a.json iterations=1 initial_mae=9.99999997 best_mae=9.54859522 compute_cycles=80580 cycles_per_iter=80580.00 factor_nodes=3842 variable_nodes=992 dma_load_cycles=557769 dma_load_desc=16 dma_load_words=371824 throughput_cmd_per_cycle=0.059990 busy_avg_pct=98.13
```

The large script now supports independent selection:

```bash
NOCBP_RUN_LINE1000=1 NOCBP_RUN_LATTICE1000=0 nocbp_verilator/tests/system/run_a_stage_large.sh
NOCBP_RUN_LINE1000=0 NOCBP_RUN_LATTICE1000=1 nocbp_verilator/tests/system/run_a_stage_large.sh
```

Main observation:

```text
1. Both line1000 and lattice1000 show MAE decrease in the first directed-pairwise iteration.
2. Compute busy is already high, about 98-99%.
3. DMA load is much larger than one compute iteration, so multi-iteration runs should amortize load cost or move toward subgraph-aware result store/load.
```

## 10. dim=3 / dim=6 system smoke

A dedicated script runs the existing higher-dimensional remote factor-to-variable smoke tests:

```bash
nocbp_verilator/tests/system/run_dim_smoke.sh
```

Options:

```bash
NOCBP_DIM_SMOKE=all nocbp_verilator/tests/system/run_dim_smoke.sh
NOCBP_DIM_SMOKE=3   nocbp_verilator/tests/system/run_dim_smoke.sh
NOCBP_DIM_SMOKE=6   nocbp_verilator/tests/system/run_dim_smoke.sh
```

The smoke test covers:

```text
dim=3 remote factor -> variable
dim=3 remote factor -> variable with nonzero L_io
dim=6 remote factor -> variable
dim=6 remote factor -> variable with nonzero L_io
```

Observed result:

```text
PASS: dim=3 remote factor message payload of 9 words was fetched and accumulated
  dim3_remote_perf factor_cycles=359 variable_cycles=289 total_compute_cycles=648

PASS: dim=3 remote factor message payload of 9 words was fetched and accumulated with nonzero L_io
  dim3_remote_perf_lio factor_cycles=359 variable_cycles=292 total_compute_cycles=651

PASS: dim=6 remote factor message payload of 27 words was fetched and accumulated
  dim6_remote_perf factor_cycles=946 variable_cycles=638 total_compute_cycles=1584

PASS: dim=6 remote factor message payload of 27 words was fetched and accumulated with nonzero L_io
  dim6_remote_perf_lio factor_cycles=946 variable_cycles=638 total_compute_cycles=1584
```

Main observation:

```text
1. The dim=3 and dim=6 system paths both work through remote fetch and variable accumulation.
2. Nonzero L_io is covered, so the Schur path is not just the trivial zero-cross-block case.
3. dim=6 latency is much larger than dim=3.  This is expected from the larger packed payload and LDLT solve cost.
4. Before large dim=6 datasets, decide whether the current latency is acceptable for small subgraphs or whether LDLT/factor solve should be optimized first.
```
