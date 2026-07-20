#!/usr/bin/env python3
"""Check BA resident-region images against the RTL 64 KiB/PE contract.

The checker accepts the deterministic partition artifact produced by
export_gbp_partition_map.py.  When a GBPSim region mapping JSON is supplied it
uses the exact region replicas and per-region PE placement.  Without one it
uses explicit camera groups (7,7,6 by default) and the artifact's global PE
mapping; that fallback is useful for early sizing but is not a convergence
mapping gate.

This script plans addresses but does not yet emit binary SPM contents.
"""

from __future__ import annotations

import argparse
import json
from dataclasses import dataclass, field
from pathlib import Path
from typing import Any, Iterable

VAR_NODE_BASE = 128
FAC_NODE_BASE = 512
NUM_NODES_PER_PE = 2048
LOCAL_VAR_CAP = FAC_NODE_BASE - VAR_NODE_BASE
LOCAL_FAC_CAP = NUM_NODES_PER_PE - FAC_NODE_BASE
SPM_WORDS_PER_PE = 1 << 14
BA_INTRINSICS_BASE_WORD = 0
BA_INTRINSICS_WORDS = 4
BA_LAYOUT_CONFIG_BASE_WORD = 4
BA_LAYOUT_CONFIG_WORDS = 4

CAMERA_STATE_WORDS = 60
LANDMARK_STATE_WORDS = 22
BA_FACTOR_STATE_WORDS = 72
ADJ_ENTRY_WORDS = 2
REV_KEY_BUCKETS = 1024
REV_KEY_WORDS = 2
REV_HEADER_WORDS = 2
REV_ENTRY_WORDS = 2
REV_MAX_KEYS = 576
REV_MAX_PROBE = 32
STAGING_ENTRY_WORDS = 34
STAGING_ENTRIES = 32
STAGING_BASE_WORD = SPM_WORDS_PER_PE - STAGING_ENTRY_WORDS * STAGING_ENTRIES


@dataclass
class Allocation:
    name: str
    begin: int
    end: int


@dataclass
class PePlan:
    cameras: set[int] = field(default_factory=set)
    landmarks: set[int] = field(default_factory=set)
    core_variables: set[int] = field(default_factory=set)
    # (physical factor id, direction), where direction 0 targets the camera
    # and direction 1 targets the landmark.
    factors: set[tuple[int, int]] = field(default_factory=set)
    variable_adj: dict[int, int] = field(default_factory=dict)
    remote_keys: set[tuple[int, bool]] = field(default_factory=set)
    reverse_refs: int = 0
    allocations: list[Allocation] = field(default_factory=list)
    fits_node_ids: bool = True
    fits_spm: bool = True
    error: str = ""

    @property
    def active_vars(self) -> int:
        return len(self.cameras) + len(self.landmarks)

    @property
    def adjacency_edges(self) -> int:
        return sum(self.variable_adj.values()) + 2 * len(self.factors)

    @property
    def physical_factors(self) -> set[int]:
        return {factor_id for factor_id, _ in self.factors}

    @property
    def max_degree(self) -> int:
        return max(self.variable_adj.values(), default=0)

    @property
    def highest_word(self) -> int:
        return max((a.end for a in self.allocations), default=0)


class SparseAllocator:
    def __init__(self, protected: Iterable[Allocation]):
        self.items = sorted(protected, key=lambda a: (a.begin, a.end))

    def allocate(self, name: str, words: int) -> Allocation:
        if words == 0:
            return Allocation(name, 0, 0)
        words = (words + 1) & ~1
        cursor = 0
        for item in self.items:
            cursor = (cursor + 1) & ~1
            if cursor + words <= item.begin:
                break
            cursor = max(cursor, item.end)
        cursor = (cursor + 1) & ~1
        result = Allocation(name, cursor, cursor + words)
        if result.end > SPM_WORDS_PER_PE:
            raise ValueError(
                f"cannot allocate {name} ({words} words), first-fit end=0x{result.end:04x}"
            )
        self.items.append(result)
        self.items.sort(key=lambda a: (a.begin, a.end))
        return result

    def free_intervals(self) -> list[tuple[int, int]]:
        free: list[tuple[int, int]] = []
        cursor = 0
        for item in self.items:
            if item.begin > cursor:
                free.append((cursor, item.begin))
            cursor = max(cursor, item.end)
        if cursor < SPM_WORDS_PER_PE:
            free.append((cursor, SPM_WORDS_PER_PE))
        return free


def invert_mapping(table: list[list[int]], count: int) -> list[int]:
    owner = [-1] * count
    for pe, ids in enumerate(table):
        for idx in ids:
            if not 0 <= idx < count:
                raise ValueError(f"mapping id {idx} outside count {count}")
            if owner[idx] >= 0:
                raise ValueError(f"mapping id {idx} is assigned more than once")
            owner[idx] = pe
    missing = [idx for idx, pe in enumerate(owner) if pe < 0]
    if missing:
        raise ValueError(f"mapping missing ids: {missing[:8]}")
    return owner


def parse_camera_groups(text: str, n_cameras: int) -> list[set[int]]:
    sizes = [int(token) for token in text.split(",") if token.strip()]
    if not sizes or any(size <= 0 for size in sizes):
        raise ValueError("--camera-groups must contain positive comma-separated sizes")
    if sum(sizes) != n_cameras:
        raise ValueError(
            f"--camera-groups sums to {sum(sizes)}, expected {n_cameras} cameras"
        )
    result: list[set[int]] = []
    begin = 0
    for size in sizes:
        result.append(set(range(begin, begin + size)))
        begin += size
    return result


def observation_tables(artifact: dict[str, Any]) -> tuple[dict[int, dict[str, Any]], dict[int, list[int]]]:
    ba = artifact.get("graph", {}).get("ba")
    if not isinstance(ba, dict):
        raise ValueError(
            "artifact lacks graph.ba; regenerate it with the current export_gbp_partition_map.py"
        )
    observations = ba.get("factor_observations")
    if not isinstance(observations, list):
        raise ValueError("graph.ba.factor_observations must be a list")
    by_factor: dict[int, dict[str, Any]] = {}
    by_camera: dict[int, list[int]] = {}
    for obs in observations:
        fid = int(obs["factor_id"])
        cam = int(obs["camera_id"])
        by_factor[fid] = obs
        by_camera.setdefault(cam, []).append(fid)
    return by_factor, by_camera


def plans_from_camera_groups(
    artifact: dict[str, Any], camera_groups: list[set[int]], halo_hops: int = 1
) -> list[list[PePlan]]:
    """Mirror BACameraLandmarkPartitioner for the fixed 7/7/6 camera split."""
    graph = artifact["graph"]
    ba = graph["ba"]
    n_cameras = int(ba["n_cameras"])
    n_vars = int(graph["n_var_nodes"])
    n_factors = int(graph["n_fac_nodes"])
    pes = int(artifact["pes"])
    var_owner = invert_mapping(artifact["var_mapping_table"], n_vars)
    fac_owner = invert_mapping(artifact["fac_mapping_table"], n_factors)
    by_factor, _ = observation_tables(artifact)
    observers: dict[int, set[int]] = {vid: set() for vid in range(n_cameras, n_vars)}
    adjacency: dict[int, set[int]] = {vid: set() for vid in range(n_vars)}
    for obs in by_factor.values():
        camera = int(obs["camera_var_id"])
        landmark = int(obs["landmark_var_id"])
        observers[landmark].add(camera)
        adjacency[camera].add(landmark)
        adjacency[landmark].add(camera)

    landmark_groups = [set() for _ in camera_groups]
    region_sizes = [len(cameras) for cameras in camera_groups]
    for landmark in range(n_cameras, n_vars):
        best_region = min(
            range(len(camera_groups)),
            key=lambda region: (
                -len(observers[landmark] & camera_groups[region]),
                region_sizes[region],
                region,
            ),
        )
        landmark_groups[best_region].add(landmark)
        region_sizes[best_region] += 1

    regions: list[list[PePlan]] = []
    for region_id, cameras in enumerate(camera_groups):
        plans = [PePlan() for _ in range(pes)]
        core = set(cameras) | landmark_groups[region_id]
        variables = set(core)
        frontier = set(core)
        for _ in range(halo_hops):
            expanded = set().union(*(adjacency[vid] for vid in frontier)) if frontier else set()
            frontier = expanded - variables
            variables |= expanded
        factors = {
            fid for fid, obs in by_factor.items()
            if {int(obs["camera_var_id"]), int(obs["landmark_var_id"])} <= variables
            and bool({int(obs["camera_var_id"]), int(obs["landmark_var_id"])} & core)
        }
        for vid in variables:
            plan = plans[var_owner[vid]]
            (plan.cameras if vid < n_cameras else plan.landmarks).add(vid)
            if vid in core:
                plan.core_variables.add(vid)
        for fid in factors:
            plans[fac_owner[fid]].factors.add((fid, 0))
            plans[fac_owner[fid]].factors.add((fid, 1))
        add_edges(plans, by_factor, var_owner, fac_owner)
        regions.append(plans)
    return regions


def plans_from_region_mapping(
    artifact: dict[str, Any], mapping: dict[str, Any]
) -> list[list[PePlan]]:
    if mapping.get("format") != "gbpsim_region_mapping_v1":
        raise ValueError("unsupported region mapping format")
    pes = int(mapping["pe_x"]) * int(mapping["pe_y"])
    if pes != int(artifact["pes"]):
        raise ValueError("region mapping PE count differs from partition artifact")
    n_cameras = int(artifact["graph"]["ba"]["n_cameras"])
    by_factor, _ = observation_tables(artifact)
    regions: list[list[PePlan]] = []
    for region in mapping["regions"]:
        plans = [PePlan() for _ in range(pes)]
        var_owner: dict[int, int] = {}
        fac_owner: dict[int, int] = {}
        for entry in region["pes"]:
            pe = int(entry["pe"])
            for vid in entry["core_variables"]:
                vid = int(vid)
                var_owner[vid] = pe
                (plans[pe].cameras if vid < n_cameras else plans[pe].landmarks).add(vid)
                plans[pe].core_variables.add(vid)
            for vid in entry["halo_variables"]:
                vid = int(vid)
                var_owner[vid] = pe
                (plans[pe].cameras if vid < n_cameras else plans[pe].landmarks).add(vid)
            for fid in entry["core_factors"]:
                fid = int(fid)
                fac_owner[fid] = pe
                plans[pe].factors.add((fid, 0))
                plans[pe].factors.add((fid, 1))
        for fid in fac_owner:
            obs = by_factor[fid]
            for key in ("camera_var_id", "landmark_var_id"):
                if int(obs[key]) not in var_owner:
                    raise ValueError(f"region {region['id']} factor {fid} lacks active endpoint {key}")
        add_edges(plans, by_factor, var_owner, fac_owner)
        regions.append(plans)
    return regions


def add_edges(
    plans: list[PePlan],
    by_factor: dict[int, dict[str, Any]],
    var_owner: list[int] | dict[int, int],
    fac_owner: list[int] | dict[int, int],
) -> None:
    for fid, fpe in fac_owner.items() if isinstance(fac_owner, dict) else enumerate(fac_owner):
        if fpe < 0 or fid not in by_factor:
            continue
        if (fid, 0) not in plans[fpe].factors:
            continue
        obs = by_factor[fid]
        camera = int(obs["camera_var_id"])
        landmark = int(obs["landmark_var_id"])
        for direction, target in ((0, camera), (1, landmark)):
            target_pe = var_owner[target]
            plans[target_pe].variable_adj[target] = (
                plans[target_pe].variable_adj.get(target, 0) + 1
            )
            directed_id = 2 * fid + direction
            if target_pe != fpe:
                plans[target_pe].remote_keys.add((directed_id, True))
                plans[target_pe].reverse_refs += 1
            for endpoint in (camera, landmark):
                endpoint_pe = var_owner[endpoint]
                if endpoint_pe != fpe:
                    plans[fpe].remote_keys.add((endpoint, False))
                    plans[fpe].reverse_refs += 1


def layout_plan(plan: PePlan) -> None:
    plan.fits_node_ids = plan.active_vars <= LOCAL_VAR_CAP and len(plan.factors) <= LOCAL_FAC_CAP
    if not plan.fits_node_ids:
        plan.error = "local node-ID capacity exceeded"
        return
    protected = [
        Allocation("ba_intrinsics", BA_INTRINSICS_BASE_WORD,
                   BA_INTRINSICS_BASE_WORD + BA_INTRINSICS_WORDS),
        Allocation("ba_layout_config", BA_LAYOUT_CONFIG_BASE_WORD,
                   BA_LAYOUT_CONFIG_BASE_WORD + BA_LAYOUT_CONFIG_WORDS),
        Allocation("staging", STAGING_BASE_WORD, SPM_WORDS_PER_PE),
    ]
    for offset in range(plan.active_vars):
        begin = 2 * (VAR_NODE_BASE + offset)
        protected.append(Allocation("variable_header", begin, begin + 2))
    for offset in range(len(plan.factors)):
        begin = 2 * (FAC_NODE_BASE + offset)
        protected.append(Allocation("factor_header", begin, begin + 2))
    allocator = SparseAllocator(protected)
    try:
        requested = [
            ("camera_state", len(plan.cameras) * CAMERA_STATE_WORDS),
            ("landmark_state", len(plan.landmarks) * LANDMARK_STATE_WORDS),
            ("factor_state", len(plan.physical_factors) * BA_FACTOR_STATE_WORDS),
            ("adjacency", plan.adjacency_edges * ADJ_ENTRY_WORDS),
            ("reverse_keys", REV_KEY_BUCKETS * REV_KEY_WORDS),
            ("reverse_headers", len(plan.remote_keys) * REV_HEADER_WORDS),
            ("reverse_entries", plan.reverse_refs * REV_ENTRY_WORDS),
        ]
        plan.allocations = list(protected)
        for name, words in requested:
            allocation = allocator.allocate(name, words)
            if allocation.end:
                plan.allocations.append(allocation)
        if len(plan.remote_keys) > REV_MAX_KEYS:
            raise ValueError(
                f"remote source keys {len(plan.remote_keys)} exceed {REV_MAX_KEYS}"
            )
        # Exact probe length depends on the final key encoding and hash.  The
        # image emitter must check it; this planner records the limit.
        plan.allocations.sort(key=lambda a: (a.begin, a.end, a.name))
    except ValueError as exc:
        plan.fits_spm = False
        plan.error = str(exc)


def main() -> int:
    parser = argparse.ArgumentParser(description="Check BA resident-region SPM capacity")
    parser.add_argument("artifact", type=Path)
    parser.add_argument("--region-mapping", type=Path)
    parser.add_argument("--camera-groups", default="7,7,6")
    parser.add_argument("--verbose", action="store_true")
    args = parser.parse_args()

    artifact = json.loads(args.artifact.read_text(encoding="utf-8"))
    n_cameras = int(artifact["graph"]["ba"]["n_cameras"])
    if args.region_mapping:
        mapping = json.loads(args.region_mapping.read_text(encoding="utf-8"))
        regions = plans_from_region_mapping(artifact, mapping)
        source = str(args.region_mapping)
    else:
        groups = parse_camera_groups(args.camera_groups, n_cameras)
        regions = plans_from_camera_groups(artifact, groups)
        source = f"BACameraLandmarkPartitioner camera_groups={args.camera_groups} halo_hops=1"

    failures: list[str] = []
    maxima = {"vars": 0, "factors": 0, "degree": 0, "remote": 0, "word": 0}
    for rid, plans in enumerate(regions):
        for pe, plan in enumerate(plans):
            layout_plan(plan)
            maxima["vars"] = max(maxima["vars"], plan.active_vars)
            maxima["factors"] = max(maxima["factors"], len(plan.factors))
            maxima["degree"] = max(maxima["degree"], plan.max_degree)
            maxima["remote"] = max(maxima["remote"], len(plan.remote_keys))
            maxima["word"] = max(maxima["word"], plan.highest_word)
            if args.verbose:
                print(
                    f"region={rid} pe={pe} cameras={len(plan.cameras)} "
                    f"landmarks={len(plan.landmarks)} factors={len(plan.factors)} "
                    f"max_degree={plan.max_degree} remote_keys={len(plan.remote_keys)} "
                    f"reverse_refs={plan.reverse_refs} highest=0x{plan.highest_word:04x} "
                    f"fit={int(plan.fits_node_ids and plan.fits_spm)}"
                )
                for allocation in plan.allocations:
                    if allocation.name not in {"variable_header", "factor_header"}:
                        print(
                            f"  {allocation.name:16s} [0x{allocation.begin:04x},0x{allocation.end:04x}) "
                            f"{allocation.end-allocation.begin} words"
                        )
            if not plan.fits_node_ids or not plan.fits_spm:
                failures.append(f"region={rid} pe={pe}: {plan.error}")

    status = "FAIL" if failures else "PASS"
    print(
        f"BA region image {status}: source={source}; regions={len(regions)} "
        f"max_vars={maxima['vars']} max_factors={maxima['factors']} "
        f"max_degree={maxima['degree']} max_remote_keys={maxima['remote']} "
        f"max_used_word=0x{maxima['word']:04x} staging_base=0x{STAGING_BASE_WORD:04x} "
        f"reverse_probe_limit={REV_MAX_PROBE}"
    )
    for failure in failures[:32]:
        print("  " + failure)
    return 1 if failures else 0


if __name__ == "__main__":
    raise SystemExit(main())
