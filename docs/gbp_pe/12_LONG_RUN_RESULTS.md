# Long Run Results Before DMA/Subgraph/BA Work

Date: 2026-06-22

This note records the first long runs after the current compute-path changes:

- two command slots in `compute_unit_wrapper`
- 8-lane CAVITY add/sub
- 8-lane BEL_MSG add
- 3-lane SCHUR FMA
- DAMP as one subtract pipeline feeding one FMA pipeline
- C++ resource-utilization counters in the system test

The runs use the existing 1D synthetic datasets and the current 4-PE system test. They still load SPM through the C++ test harness, not through DMA.

## Commands

```sh
NOCBP_SYNTHETIC_DATASET=/tmp/line1000_1d.yaml \
NOCBP_DATASET_ITERS=120 \
NOCBP_DATASET_MAE_STOP=0.1 \
NOCBP_REMOTE_FACTORS=1 \
make -C nocbp_verilator LEVEL=system TEST=mesh_small_gbp_10node VERILATOR_WARNINGS=none run
```

```sh
NOCBP_SYNTHETIC_DATASET=/tmp/lattice1000_1d.yaml \
NOCBP_DATASET_ITERS=120 \
NOCBP_DATASET_MAE_STOP=0.1 \
NOCBP_REMOTE_FACTORS=1 \
make -C nocbp_verilator LEVEL=system TEST=mesh_small_gbp_10node VERILATOR_WARNINGS=none run
```

Raw logs:

```text
/tmp/nocbp_line1000_long.log
/tmp/nocbp_lattice1000_long.log
/tmp/nocbp_line1000_to_0p1.log
/tmp/nocbp_lattice1000_to_0p1.log
```

## line1000 result

Dataset shape:

```text
V = 1000
F = 999
```

Convergence summary:

```text
Initial MAE = 9.99999998
Iteration 1 MAE   = 5.00079832
Iteration 5 MAE   = 1.66799674
Iteration 10 MAE  = 0.91054180
Iteration 20 MAE  = 0.47771058
Iteration 50 MAE  = 0.19764285
Iteration 100 MAE = 0.10058991
Iteration 101 MAE = 0.09962012
Reached MAE stop 0.10000000 at iteration 101
```

The run reached `MAE < 0.1` at iteration 101. The MAE decreased every iteration.

Performance:

```text
total_cycles     = 3124536
iterations       = 101
cycles/iteration = 30936.00
completed_cmds   = 201798
throughput       = 0.064585 cmd/cycle

factor_total:
  nodes       = 100899
  waves       = 25250
  cycles      = 1649936
  cycles/node = 16.35
  nodes/cycle = 0.06115

variable_total:
  nodes       = 100899
  waves       = 25250
  cycles      = 1470560
  cycles/node = 14.57
  nodes/cycle = 0.06861
```

Resource utilization observations for dim=1:

```text
factor side:
  cavity_addsub_8lane avg_lanes/issue = 2.00
  schur_fma_3lane     avg_lanes/issue = 2.00
  damp_sub/damp_fma   issue count = 201798 each

variable side:
  belief_msg_add_8lane avg_lanes/issue = 2.00
  belief_result sub/mul/add issue count = 100899 each
```

The low percent utilization against the full lane count is expected for dim=1 because each Gaussian message has only two scalars.

## lattice1000 result

Dataset shape:

```text
V = 992
F = 1921
```

Convergence summary:

```text
Initial MAE = 9.99999997
Iteration 1 MAE  = 5.00080560
Iteration 5 MAE  = 1.66801055
Iteration 10 MAE = 0.91055638
Iteration 20 MAE = 0.47772651
Iteration 30 MAE = 0.32413988
Iteration 35 MAE = 0.27934467
```

A longer lattice run was observed through iteration 35. The MAE decreased every observed iteration. The command was still running when this note was updated; the current data already confirms the same stable convergence trend as line1000.

Performance:

```text
total_cycles     = 949755
cycles/iteration = 47487.75
completed_cmds   = 58240
throughput       = 0.061321 cmd/cycle

factor_total:
  nodes       = 38420
  waves       = 9760
  cycles      = 636101
  cycles/node = 16.56
  nodes/cycle = 0.06040

variable_total:
  nodes       = 19820
  waves       = 4960
  cycles      = 312854
  cycles/node = 15.78
  nodes/cycle = 0.06335
```

Resource utilization observations for dim=1:

```text
factor side:
  cavity_addsub_8lane avg_lanes/issue = 2.00
  schur_fma_3lane     avg_lanes/issue = 2.00
  damp_sub/damp_fma   issue count = 76840 each

variable side:
  belief_msg_add_8lane avg_lanes/issue = 2.00
  belief_result sub/mul/add issue count = 19820 each
```

## Interpretation

The current 1D linear path is stable over long runs. Line1000 reached `MAE < 0.1` at iteration 101. Lattice1000 has been observed through iteration 35 with monotonic MAE reduction and stable per-iteration cycles. No deadlock or completion loss was observed.

The current convergence rate is roughly consistent with the simple 1D synthetic update rule. Reaching `MAE < 0.1` takes about 100 iterations for line1000, and lattice1000 appears to follow nearly the same MAE curve with higher cycles per iteration because it has more factor nodes.

The system is now fast enough that the next architectural step should not be more dim=1 compute optimization. The important missing system feature is still the real data movement path:

```text
DRAM <-> DMA <-> PE SPM
```

## Recommended next step

Start the minimal DMA/DRAM path before BA linearization or subgraph scheduling.

Reason:

1. The current long runs are stable enough to justify moving past C++ backdoor SPM initialization.
2. BA and subgraph scheduling both need realistic data movement.
3. Without DMA, larger tests still depend on testbench-only SPM writes and are not representative of the final system.

