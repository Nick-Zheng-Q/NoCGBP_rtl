# BA RTL Gap Analysis, 2026-07-15 (historical)

> This document records the now-rejected dedicated BA pipeline experiment.
> Its PartialPivLU, dual-Schur, multi-lane, atomic-commit architecture is not an
> implementation target. The active contract is defined by documents 17 and
> 18: two directed factor nodes and one shared GBP compute core per PE.

## Scope and baseline

This assessment compares the implementation with
`17_BA_NONLINEAR_FACTOR_PLAN.md` for the frozen `fr1desk_small` target: 16
PEs, three 7/7/6-camera regions, 64 KiB per PE, and FP32 arithmetic.  It is
based on source inspection and the unit regressions run on 2026-07-15; it is
not a BA convergence result.

## Status summary

| Plan item | Status | Evidence | Remaining work |
| --- | --- | --- | --- |
| Deterministic input and partition | Complete | Checked-in dataset/config and schema-1.1 16-PE partition artifact | Keep artifact regeneration as a CI gate. |
| 64 KiB region image layout | Complete for representative image smoke | `build_ba_region_image.py` creates 3 regions and 48 PE images; it protects SPM words 0..3, writes the dataset `fx/fy/cx/cy` tuple into every image and manifest, and initializes variable beliefs to zero eta plus identity packed Cholesky. `run_ba_image_pe_smoke.sh` loads a generated region-0 PE4 image and executes one local BA factor from its own headers and adjacency records. `run_ba_image_remote_pe_smoke.sh` pairs PE4 with the required camera record from generated PE0 image and executes the remote factor after compact staging. `run_ba_three_region_smoke.sh` repeats a remote-factor smoke for one actual factor in each region. | Add full image-preloaded region scheduling. |
| Header and metadata degree width | Partial | Shared header helpers and `metadata_scanner` cover 0/8/287/2047; active scanner/control/fetch/scoreboard/compute count and index interfaces are 11-bit. The control test wrapper now observes the 11-bit command and edge-count outputs directly. | `MAX_ADJ_COUNT=8` neighbor/base caches remain for low-degree compatibility and writeback metadata. |
| Streaming high-degree variable update | Partial | The generic belief core accepts a 2047-message continuous stream; the PE compute subsystem accepts one dynamic descriptor at a time after the belief prior. Control regressions cover degree 9 and 287 local descriptors, issued from header metadata without storing high-degree edges in fixed arrays. Fetch regression proves remote descriptors are published only after the final staging write and honors ready backpressure. | Add a PE-level image-preload regression containing high-degree local and remote variables, then remove the remaining low-degree compatibility arrays from command/writeback interfaces. |
| Reverse lookup and remote source key | Partial | Active PE receive path uses `ba_reverse_index_lookup` with `(x,y,node_id,is_factor)` and limits probes | Test a remote BA factor and consume returned edge identity in the fetch path. |
| Completion walker and quiescence | Partial | Active PE walker has FIFO/full/backpressure and degree-287 standalone coverage; completion is backpressured until accepted and PE quiescence gates walker/compute/fetch/staging/NoC/SPM drain | Add top-level high-degree and local-notification backpressure coverage. |
| Asymmetric linear core | Complete at core boundary | Compute-core regression covers 6-to-3 and 3-to-6; `FACTOR_BA` selects explicit LU mode | The old PE command interface can describe only the first neighbor and cannot produce two BA messages. |
| PartialPivLU | Partial transaction integration | FP32 pivoting solver has 3x3/6x6 row-swap tests and is selected by BA commands. `ba_dual_schur_eliminator` now invokes it for both 3D and 6D directed BA eliminations and rejects a singular direction atomically. | Wire BA damping/regularization policy and surface the transaction result through PE scheduling/writeback. |
| Projection, Jacobian, Huber, canonical blocks | Partial | `ba_factor_reference.py` mirrors simulator equations. `ba_intrinsics_reader` fetches protected image words 0..3 under SPM and result backpressure. `ba_linearization_frontend` joins the bounded `fr1desk_small` registered Rodrigues projection, complete analytic row-major 2-by-9 Jacobian, residual, Huber branch, and canonical `eta[9]/Lambda[9x9]` from one captured input transaction. `ba_factor_spm_frontend` reads actual 72/60/22-word image records plus intrinsics and drives them through cavity, dual elimination, damping, and atomic commit. | Add beta/epoch relinearization policy and validate against C++ goldens at the PE command/result boundary. |
| Atomic dual directed messages | Partial | `ba_factor_spm_frontend` composes record ingress, protected intrinsics reads, the common 6/3 cavity, both directed PartialPivLU/Schur results, per-direction damping, and `ba_dual_message_commit`; its corrected response-protocol regression completes in 2757 cycles after 79 SPM reads. `gbp_pe` allocates a dedicated ninth SPM client, schedules 72-word BA factors, and `ba_atomic_writeback_engine` writes both records before the generation publish word. | Implement beta/epoch relinearization and make readers validate generation. |
| Local/remote BA factor and 3-region smoke | Partial | `gbp_pe` TC5 executes one constructed local 6D-camera/3D-landmark factor through shared SPM arbitration and atomic writeback in 2783 cycles. `run_ba_image_pe_smoke.sh` executes a local factor from a generated 16-PE region image. `run_ba_image_remote_pe_smoke.sh` executes a remote-camera/local-landmark factor from generated PE4/PE0 images, asserts `MBX_FETCH_REQ_1`, stages the extracted 33-word response, and reaches atomic publish. `run_ba_three_region_smoke.sh` performs the same remote-factor check against one actual factor from each of regions 0, 1, and 2. `full_pull_cycle` proves the same mailbox transports the camera snapshot across NoC; pull-server unit coverage proves the 12-word landmark snapshot too. | Build a full multi-PE image-preloaded region schedule; the representative smoke is not convergence coverage. |
| `fr1desk_small` convergence | Not started | Existing BA probe validates export/image capacity only | Compare region-scheduled RTL result with simulator threshold. |
| 500 MHz DC after BA changes | Blocked by EDA environment | `syn/dc/gbp_pe_sources.tcl` includes the BA frontend, dual Schur/commit, atomic writeback, and reverse lookup modules, so `TOP_MODULE=gbp_pe CLK_PERIOD_NS=2.0` is the correct full-PE target. A 2026-07-15 invocation stopped before `dc_shell`: this environment cannot locate the required `lic/eda` modulefile. Historical full-PE 500 MHz evidence predates this BA work. | Run subsystem then full-PE 500 MHz DC in a shell with the licensed EDA modulefiles; preserve timing reports. |

Against the nine ordered verification gates in section 10 of the plan, gates
1-3 are complete, gate 7 now has a local PE-level path, and gates 4-6 and 8-9
remain. In practical terms, the project has a runnable local nonlinear BA
factor path, but not yet image-preloaded multi-region BA execution.

## Critical path to the final target

1. Remove the remaining low-degree command/writeback compatibility arrays, so
   a degree-287 camera has no representable path through an 8-entry interface.
   The active stream path now bypasses those arrays, but the interfaces still
   exist for low-degree nodes.
2. Implement beta/epoch relinearization and generation validation in
   factor-message readers. Validate the PE command/result boundary against
   C++ goldens.
3. Build a full multi-PE image-preloaded region schedule around the generated
   local/remote factor paths, using the existing compact NoC transport.
4. Carry reverse-lookup edge identity through remote fetches and add
   high-degree PE-level walker/quiescence coverage.
5. Use the checked-in images for full-region RTL scheduling, then run
   convergence and fresh 500 MHz DC from a licensed EDA environment.

The main risk is integration rather than image capacity or matrix solve
arithmetic. High-degree variables now bypass the old `MAX_ADJ_COUNT=8` arrays
through the active control/fetch/compute stream, but the PE lacks a full
multi-PE BA image-preloaded schedule and the compatibility interfaces remain
exposed to writeback. A representative factor smoke is therefore not evidence
of full BA execution.

## Verified in this assessment

```text
pytest -q nocbp_verilator/tests/tools/test_ba_onboarding_contract.py \
  nocbp_verilator/tests/tools/test_build_ba_region_image.py \
  nocbp_verilator/tests/integration/test_ba_scope_guards.py
# 19 passed

CCACHE_DISABLE=1 make -C nocbp_verilator LEVEL=unit TEST=partial_piv_lu_solve_core VERILATOR_WARNINGS=none run
# PASS

CCACHE_DISABLE=1 make -C nocbp_verilator LEVEL=unit TEST=gbp_compute_core VERILATOR_WARNINGS=none run
# 127 tests, 0 errors, including degree-2047 streamed belief

CCACHE_DISABLE=1 make -C nocbp_verilator LEVEL=unit TEST=compute_unit_wrapper VERILATOR_WARNINGS=none run
# 93 tests, 0 errors

CCACHE_DISABLE=1 make -C nocbp_verilator LEVEL=unit TEST=gbp_pe_compute_subsystem VERILATOR='verilator --build-jobs 8' VERILATOR_WARNINGS=none run
# 111 tests, 0 errors, including a dynamic-descriptor degree-9 belief

CCACHE_DISABLE=1 make -C nocbp_verilator LEVEL=unit TEST=gbp_pe VERILATOR='verilator --build-jobs 8' VERILATOR_WARNINGS=none run
# PASS: TC5 local and TC7 system-scheduled remote BA factor paths

CCACHE_DISABLE=1 make -C nocbp_verilator LEVEL=unit TEST=scoreboard_prefetcher VERILATOR_WARNINGS=none run
# 9 tests passed, including txn-id 32 physical staging-slot wrap

CCACHE_DISABLE=1 make -C nocbp_verilator LEVEL=unit TEST=response_collector VERILATOR_WARNINGS=none run
# 9 tests passed, including txn-id 32 physical staging-slot wrap

pytest -q nocbp_verilator/tests/tools/test_ba_factor_reference.py
# 4 passed: reprojection/Jacobian, Huber variance, and canonical blocks

CCACHE_DISABLE=1 make -C nocbp_verilator LEVEL=unit TEST=ba_intrinsics_reader VERILATOR='verilator --build-jobs 8' VERILATOR_WARNINGS=none run
# PASS: two-beat SPM intrinsics fetch and result backpressure

CCACHE_DISABLE=1 make -C nocbp_verilator LEVEL=unit TEST=ba_so3_rotation VERILATOR='verilator --build-jobs 8' VERILATOR_WARNINGS=none run
# PASS: bounded FP32 Rodrigues rotation, backpressure, and range failure

CCACHE_DISABLE=1 make -C nocbp_verilator LEVEL=unit TEST=ba_projection VERILATOR='verilator --build-jobs 8' VERILATOR_WARNINGS=none run
# PASS: registered reprojection, nonzero rotation, invalid depth, and backpressure

CCACHE_DISABLE=1 make -C nocbp_verilator LEVEL=unit TEST=ba_so3_point_jacobian VERILATOR='verilator --build-jobs 8' VERILATOR_WARNINGS=none run
# PASS: analytic rotation-point derivative and zero-rotation limit

CCACHE_DISABLE=1 make -C nocbp_verilator LEVEL=unit TEST=ba_reprojection_jacobian VERILATOR='verilator --build-jobs 8' VERILATOR_WARNINGS=none run
# PASS: complete analytic 2-by-9 reprojection Jacobian

CCACHE_DISABLE=1 make -C nocbp_verilator LEVEL=unit TEST=ba_linearization_frontend VERILATOR='verilator --build-jobs 8' VERILATOR_WARNINGS=none run
# PASS: projection/Jacobian/Huber/canonical transaction, including robust branch

CCACHE_DISABLE=1 make -C nocbp_verilator LEVEL=unit TEST=ba_cavity_builder VERILATOR='verilator --build-jobs 8' VERILATOR_WARNINGS=none run
# PASS: shared 6/3 cavity diagonal updates and preserved cross block

CCACHE_DISABLE=1 make -C nocbp_verilator LEVEL=unit TEST=ba_schur_operand_packer VERILATOR='verilator --build-jobs 8' VERILATOR_WARNINGS=none run
# PASS: correct 6->3 and 3->6 PartialPivLU/Schur operand mapping

CCACHE_DISABLE=1 make -C nocbp_verilator LEVEL=unit TEST=ba_dual_schur_eliminator VERILATOR='verilator --build-jobs 8' VERILATOR_WARNINGS=none run
# PASS: both directed raw Schur messages and atomic rejection of singular landmark solve

CCACHE_DISABLE=1 make -C nocbp_verilator LEVEL=unit TEST=ba_factor_transaction_pipeline VERILATOR='verilator --build-jobs 8' VERILATOR_WARNINGS=none run
# PASS: registered projection through damping and dual commit (2594 cycles), plus invalid-depth drop

CCACHE_DISABLE=1 make -C nocbp_verilator LEVEL=unit TEST=ba_factor_record_reader VERILATOR='verilator --build-jobs 8' VERILATOR_WARNINGS=none run
# PASS: exact 72/60/22-word image record offsets over 77 SPM beats

CCACHE_DISABLE=1 make -C nocbp_verilator LEVEL=unit TEST=ba_factor_spm_frontend VERILATOR='verilator --build-jobs 8' VERILATOR_WARNINGS=none run
# PASS: actual BA SPM records and intrinsics through atomic factor commit (79 reads, 2757 cycles)

CCACHE_DISABLE=1 make -C nocbp_verilator LEVEL=unit TEST=ba_canonical_builder VERILATOR='verilator --build-jobs 8' VERILATOR_WARNINGS=none run
# PASS: registered FP32 canonical eta/Lambda construction and zero-variance rejection

CCACHE_DISABLE=1 make -C nocbp_verilator LEVEL=unit TEST=ba_huber_variance VERILATOR='verilator --build-jobs 8' VERILATOR_WARNINGS=none run
# PASS: FP32 inlier/robust Huber variance and invalid-variance rejection

bash nocbp_verilator/tests/system/run_region_ba_export_probe.sh
# PASS: exported 16-PE artifact and all 48 images contain the manifest intrinsics at words 0..3

CCACHE_DISABLE=1 make -C nocbp_verilator LEVEL=unit TEST=completed_node_walker VERILATOR_WARNINGS=none run
# PASS

CCACHE_DISABLE=1 make -C nocbp_verilator LEVEL=unit TEST=gbp_pe VERILATOR_WARNINGS=none lint
# PASS after active walker/full-key reverse integration

CCACHE_DISABLE=1 make -C nocbp_verilator LEVEL=unit TEST=gbp_pe_fetch_subsystem VERILATOR_WARNINGS=none run
# 10 tests passed, including post-staging remote descriptor publication

CCACHE_DISABLE=1 make -C nocbp_verilator LEVEL=unit TEST=gbp_pe_control_subsystem VERILATOR='verilator --build-jobs 8' VERILATOR_WARNINGS=none run
# 10 tests passed, including degree-9 and degree-287 dynamic local descriptors

CCACHE_DISABLE=1 make -C nocbp_verilator LEVEL=unit TEST=pull_server VERILATOR='verilator --build-jobs 8' VERILATOR_WARNINGS=none run
# 8 tests passed, including 33-word camera and 12-word landmark BA snapshots

CCACHE_DISABLE=1 make -C nocbp_verilator LEVEL=integration TEST=full_pull_cycle VERILATOR='verilator --build-jobs 8' VERILATOR_WARNINGS=none run
# 4 tests passed, including MBX_FETCH_REQ_1 camera snapshot transport

bash nocbp_verilator/tests/system/run_ba_image_pe_smoke.sh
# PASS: generated region-0 PE4 image, local factor selected from image metadata

bash nocbp_verilator/tests/system/run_ba_image_remote_pe_smoke.sh
# PASS: generated region-0 PE4/PE0 remote-camera factor through compact staging

bash nocbp_verilator/tests/system/run_ba_three_region_smoke.sh
# PASS: one generated remote-camera/local-landmark factor in each of regions 0, 1, and 2

TOP_MODULE=gbp_pe CLK_PERIOD_NS=2.0 DO_COMPILE=1 DC_MAX_CORES=8 ./scripts/run_gbp_pe_dc.sh
# BLOCKED before dc_shell in this environment: no modulefile for lic/eda
```
