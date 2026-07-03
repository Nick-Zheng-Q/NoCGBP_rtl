# BA and nonlinear factor processing plan

This document describes how bundle adjustment style nonlinear factors should enter the current GBP accelerator flow.  It does not choose the final hardware implementation yet.  That decision should use both system-level statistics and DC PPA results.

## 1. Current accelerator boundary

The current PE compute path consumes linear Gaussian information-form data:

```text
variable belief: eta, Lambda, mu
factor/message: eta block, Lambda block, cross block, old message
GBP update: cavity, solve, Schur update, damping, belief update
```

This is enough for synthetic line/lattice after the graph has already been represented as linear pairwise Gaussian factors.

BA introduces a nonlinear step before this linear GBP update:

```text
camera state / point state
observation residual
Jacobian
robust weight
linearized Gaussian factor
GBP message update
```

Therefore BA support is not only a new graph format.  It requires a choice about where nonlinear linearization and robustness are computed.

## 2. First implementation choice

Use host-side or C++-model linearization first:

```text
Host/C++ linearizes BA factors
Host/C++ writes linearized Gaussian factors into DRAM subgraph image
DMA loads subgraph image into PE SPM
PE runs the existing linear GBP update
```

Reasons:

```text
1. It reuses the current PE compute path.
2. It exercises subgraph scheduling, DMA, remote messages, and convergence before adding new datapaths.
3. It avoids committing RTL area to projection/Jacobian/robust units before DC PPA is known.
4. It gives a golden model for later PE-side linearization.
```

PE-side nonlinear linearization should be a later option, not the first BA path.

## 3. BA data model

A minimal BA graph contains:

```text
camera variables
point variables
observation factors
optional priors
```

Typical variable dimensions:

```text
camera: 6 or more parameters depending on model
point:  3 parameters
```

The current compute path supports dim=1/3/6 packed Gaussian operations.  A first BA prototype should use:

```text
point dim=3
camera dim=6
```

If camera state needs more than 6 parameters, split the first prototype or keep extra intrinsics fixed on the host side.

## 4. Host-linearized factor format

For each observation factor after linearization, the loader should produce the same data that the PE factor update already expects:

```text
self variable block: eta_i, Lambda_ii
other variable belief/cavity input: eta_o, Lambda_oo
cross block: Lambda_io
old directed message: eta_old, Lambda_old
metadata/adjoining entries: target variable, eliminated variable, owner/consumer mapping
```

For a camera-point observation, one physical observation may produce two directed factor-message commands:

```text
observation -> camera message
observation -> point message
```

Each directed command owns one output message.  This matches the current directed pairwise message model.

## 5. Robustness computation

Robust kernel support should start outside RTL:

```text
residual r
robust weight w(r)
weighted Jacobian and residual
linearized information contribution
```

The host/C++ reference computes these and writes already-weighted linearized Gaussian factors into the subgraph image.

Later PE-side options:

```text
Option A: PE has no nonlinear unit; host always linearizes.
Option B: PE has a residual/Jacobian unit for a fixed camera model, robust weight remains host-side.
Option C: PE has residual/Jacobian/robust weight units for selected factor types.
```

Do not choose B/C until DC PPA and BA workload statistics are available.

## 6. Storage implications

BA has higher pressure than line/lattice:

```text
more variables
higher degree variables
more directed messages
larger factor state
relinearization data
```

The subgraph image must include enough information to rebuild or load linearized factors:

```text
variable state section
observation/factor state section
linearized Gaussian section
message section
adjacency and reverse index section
mapping table
```

If host linearization is used, raw observation data can stay in DRAM and only linearized Gaussian factors need to be loaded into PE SPM for compute.

If PE linearization is used later, raw observation data and variable states must also be loaded into SPM or streamed to the PE.

## 7. High-degree variables

BA graphs can have variables connected to many observations.  The current max-degree-style local message layout is not enough for extreme degree cases.

Short-term path:

```text
subgraph partitioning limits the active degree per loaded image
boundary messages are stored in DRAM between subgraphs
variable belief accumulation streams messages rather than storing a full fixed max-degree array where possible
```

Long-term path:

```text
store aggregate belief/accumulation and old directed messages separately
avoid duplicating every message in every consumer variable state
stream high-degree adjacency/message lists from SPM/DRAM sections
```

This connects directly to the high-degree streaming plan.

## 8. Relinearization policy

For nonlinear BA, factor linearization may be refreshed periodically rather than every message update.

First prototype:

```text
for each global iteration:
  host/C++ linearizes all active BA factors for the selected subgraph
  DMA loads linearized subgraph image
  PE runs one or more GBP rounds inside the subgraph
  DMA stores variable updates/messages needed globally
```

Open choices:

```text
1. linearize every global iteration or every K iterations
2. linearize only subgraphs whose state changed enough
3. run one GBP round per linearization or multiple rounds
4. convergence metric uses residual, MAE, or energy decrease
```

## 9. Hardware work that can wait for DC

Wait for DC PPA before implementing:

```text
projection residual datapath
Jacobian datapath
robust kernel datapath
extra transcendental/div/sqrt approximations
larger dim support beyond 6
additional SPM ports only for nonlinear units
```

The non-DC work is:

```text
BA dataset parser / converter
host-side linearization golden model
DRAM subgraph image builder
subgraph scheduler interface
linearized BA system smoke test
```

## 10. Suggested BA bring-up order

```text
B0: Host/C++ linearizes a tiny BA graph into dim=3/6 Gaussian factors.
B1: One PE local BA smoke: one camera, one point, one observation, no remote fetch.
B2: Two PE remote BA smoke: camera on PE0, point on PE1, one observation factor.
B3: Small BA subgraph: several cameras/points, DMA load, bitmap start, DMA result check.
B4: Multi-subgraph BA: boundary messages through DRAM store/load.
B5: Decide whether PE-side linearization is worth RTL area after DC PPA and workload profiling.
```

## 11. Required C++ infrastructure

Before changing RTL, add or reuse C++ code for:

```text
BA input parser
camera/point state storage
projection residual calculation
Jacobian calculation
robust weight calculation
linearized Gaussian factor emitter
comparison against reference nonlinear cost
subgraph image builder
```

This gives a stable golden path before adding any nonlinear RTL.

## 12. Open decisions requiring user guidance

```text
1. Which BA camera model is the first target.
2. Whether intrinsics are fixed or optimized.
3. Which robust kernel is required.
4. Whether first BA runs should optimize camera only, point only, or both.
5. Subgraph partitioning rule for cameras/points/observations.
6. Relinearization frequency.
7. Whether PE-side nonlinear units are required for the first hardware milestone.
```
