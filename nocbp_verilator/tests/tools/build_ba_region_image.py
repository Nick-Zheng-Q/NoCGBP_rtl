#!/usr/bin/env python3
"""Lower a deterministic BA partition artifact into PE-local SPM images.

The builder deliberately owns physical addresses, local IDs, headers,
adjacency, reverse indices, and a machine-readable manifest.  It is a build
artifact producer; RTL remains responsible only for consuming these records.
"""

from __future__ import annotations

import argparse
import hashlib
import json
import struct
from collections import defaultdict
from pathlib import Path
from typing import Any

import yaml
import numpy as np

from ba_factor_reference import canonical_blocks, reprojection, reprojection_jacobian
from export_gbp_partition_map import tokenize_bal_txt
from plan_ba_region_image import (
    ADJ_ENTRY_WORDS,
    Allocation,
    BA_INTRINSICS_BASE_WORD,
    BA_INTRINSICS_WORDS,
    BA_LAYOUT_CONFIG_BASE_WORD,
    BA_LAYOUT_CONFIG_WORDS,
    BA_FACTOR_STATE_WORDS,
    CAMERA_STATE_WORDS,
    FAC_NODE_BASE,
    LANDMARK_STATE_WORDS,
    REV_HEADER_WORDS,
    REV_KEY_BUCKETS,
    REV_KEY_WORDS,
    REV_MAX_KEYS,
    REV_MAX_PROBE,
    SPM_WORDS_PER_PE,
    STAGING_BASE_WORD,
    VAR_NODE_BASE,
    invert_mapping,
    layout_plan,
    observation_tables,
    parse_camera_groups,
    plans_from_camera_groups,
    plans_from_region_mapping,
)

NODE_ADJ_COUNT_W = 11
DEFAULT_CONFIG = Path(__file__).resolve().parents[2] / "config/_ba_region_fr1desk_small.yml"
DEFAULT_REGION_MAPPING = (
    Path(__file__).resolve().parents[2] / "data/fr1desk_small_region_mapping_4x4.json"
)


def fp32(value: float) -> int:
    return struct.unpack("<I", struct.pack("<f", value))[0]


def committed_damping(message_damping: float, commit_alpha: float) -> float:
    """Fold the simulator's post-message commit blend into the shared damping unit."""
    return 1.0 - commit_alpha * (1.0 - message_damping)


def packed_upper_index(row: int, col: int, dim: int) -> int:
    """Row-major packed upper-triangular index for row <= col."""
    if not (0 <= row <= col < dim):
        raise ValueError(f"invalid packed upper index ({row}, {col}) for dim {dim}")
    return row * dim - row * (row - 1) // 2 + (col - row)


def initialize_variable_state(
    words: list[int], base: int, mean: list[float], precision: float, belief_offset: int
) -> None:
    """Write the simulator's generated weak prior and matching initial belief."""
    dim = len(mean)
    for offset in (0, belief_offset):
        for index, value in enumerate(mean):
            words[base + offset + index] = fp32(precision * value)
        for diagonal in range(dim):
            packed = packed_upper_index(diagonal, diagonal, dim)
            words[base + offset + dim + packed] = fp32(precision)


def generated_prior_precisions(
    artifact: dict[str, Any], cameras: list[list[float]], landmarks: list[list[float]],
    intrinsics: list[float], base_variance: float, weaker_factor: int = 100,
) -> list[float]:
    """Mirror BAFactorGraph::generate_priors_var at the BAL initial state."""
    n_cameras = len(cameras)
    n_variables = n_cameras + len(landmarks)
    maxima = np.zeros(n_variables, dtype=np.float64)
    camera_matrix = np.array(
        ((intrinsics[0], 0.0, intrinsics[2]),
         (0.0, intrinsics[1], intrinsics[3]),
         (0.0, 0.0, 1.0)),
        dtype=np.float64,
    )
    observations, _ = observation_tables(artifact)
    for obs in observations.values():
        camera = int(obs["camera_var_id"])
        landmark = int(obs["landmark_var_id"])
        state = np.asarray(cameras[camera] + landmarks[landmark - n_cameras], dtype=np.float64)
        measurement = np.asarray((obs["pixel_u"], obs["pixel_v"]), dtype=np.float64)
        _, lam = canonical_blocks(state, measurement, camera_matrix, base_variance)
        factor_max = float(np.max(lam))
        maxima[camera] = max(maxima[camera], factor_max)
        maxima[landmark] = max(maxima[landmark], factor_max)
    return [float(value / (weaker_factor * weaker_factor)) for value in maxima]


def pack_header(node_id: int, dof: int, adj_count: int, adj_base: int,
                state_base: int, state_words: int, is_ba_factor: bool) -> int:
    if not 0 <= adj_count < (1 << NODE_ADJ_COUNT_W):
        raise ValueError(f"adjacency count {adj_count} outside 11-bit header range")
    result = node_id | (dof << 11) | ((adj_count & 0xf) << 15)
    result |= adj_base << 19
    result |= state_base << 33
    result |= state_words << 47
    result |= (adj_count >> 4) << 56
    result |= int(is_ba_factor) << 63
    return result


def pack_adj(target_id: int, target_x: int, target_y: int, target_dof: int,
             msg_slot: int) -> int:
    return (target_id | (target_x << 11) | (target_y << 17) |
            (target_dof << 22) | (msg_slot << 26))


def key_hash(x: int, y: int, node_id: int, is_factor: bool) -> int:
    return (node_id ^ (node_id << 5) ^ (node_id >> 4) ^ (x << 1) ^ (x << 6)
            ^ (y << 3) ^ (y << 8) ^ (0x2D if is_factor else 0)) & 0x3ff


def data_vectors(dataset: Path, n_cameras: int, n_landmarks: int,
                 n_observations: int) -> tuple[list[list[float]], list[list[float]], list[float]]:
    tokens = tokenize_bal_txt(dataset)
    intrinsics = [float(tokens[3 + index]) for index in range(BA_INTRINSICS_WORDS)]
    start = 3 + 4 + n_observations * 4
    # This repository's BAL export stores the six pose coordinates per camera;
    # shared intrinsics are the four values immediately after the file header.
    cameras = [[float(tokens[start + 6 * i + j]) for j in range(6)] for i in range(n_cameras)]
    start += n_cameras * 6
    landmarks = [[float(tokens[start + 3 * i + j]) for j in range(3)] for i in range(n_landmarks)]
    return cameras, landmarks, intrinsics


def put64(words: list[int], address: int, value: int) -> None:
    words[address] = value & 0xffffffff
    words[address + 1] = (value >> 32) & 0xffffffff


def allocation(plan: Any, name: str) -> Any:
    matches = [item for item in plan.allocations if item.name == name]
    if not matches:
        return Allocation(name, 0, 0)
    if len(matches) != 1:
        raise ValueError(f"expected exactly one {name} allocation, got {len(matches)}")
    return matches[0]


def sections_for(plan: Any) -> list[dict[str, int | str]]:
    result: list[dict[str, int | str]] = [{
        "type": "ba_intrinsics",
        "spm_word_addr": BA_INTRINSICS_BASE_WORD,
        "word_count": BA_INTRINSICS_WORDS,
    }, {
        "type": "ba_layout_config",
        "spm_word_addr": BA_LAYOUT_CONFIG_BASE_WORD,
        "word_count": BA_LAYOUT_CONFIG_WORDS,
    }]
    for item in plan.allocations:
        if item.name in {"staging", "variable_header", "factor_header", "ba_intrinsics", "ba_layout_config"}:
            continue
        result.append({"type": item.name, "spm_word_addr": item.begin,
                       "word_count": item.end - item.begin})
    if plan.active_vars:
        result.append({"type": "node_headers", "spm_word_addr": 2 * VAR_NODE_BASE,
                       "word_count": 2 * plan.active_vars})
    if plan.factors:
        result.append({"type": "node_headers", "spm_word_addr": 2 * FAC_NODE_BASE,
                       "word_count": 2 * len(plan.factors)})
    return sorted(result, key=lambda item: int(item["spm_word_addr"]))


def build_region(region_id: int, plans: list[Any], artifact: dict[str, Any],
                 cameras: list[list[float]], landmarks: list[list[float]],
                 intrinsics: list[float], workload: dict[str, Any],
                 prior_precisions: list[float],
                 output: Path) -> dict[str, Any]:
    ba = artifact["graph"]["ba"]
    observations, _ = observation_tables(artifact)
    mesh_x = int(artifact["mesh"]["x"])
    local_vars: list[dict[int, int]] = []
    local_factors: list[dict[tuple[int, int], int]] = []
    var_edges: list[dict[int, list[tuple[tuple[int, int], int]]]] = []
    fac_edges: list[dict[tuple[int, int], list[tuple[int, int]]]] = []
    for plan in plans:
        layout_plan(plan)
        if not plan.fits_node_ids or not plan.fits_spm:
            raise ValueError(f"region {region_id} image does not fit: {plan.error}")
        variables = sorted(plan.cameras) + sorted(plan.landmarks)
        factors = sorted(plan.factors)
        local_vars.append({global_id: VAR_NODE_BASE + index for index, global_id in enumerate(variables)})
        local_factors.append({key: FAC_NODE_BASE + index for index, key in enumerate(factors)})
        var_edges.append(defaultdict(list))
        fac_edges.append(defaultdict(list))

    var_owner = [-1] * int(artifact["graph"]["n_var_nodes"])
    fac_owner = [-1] * int(artifact["graph"]["n_fac_nodes"])
    for pe, variables in enumerate(local_vars):
        for vid in variables:
            if var_owner[vid] >= 0:
                raise ValueError(f"region {region_id}: variable {vid} has multiple PE owners")
            var_owner[vid] = pe
    for pe, factors in enumerate(local_factors):
        for fid, _ in factors:
            if fac_owner[fid] not in (-1, pe):
                raise ValueError(f"region {region_id}: factor {fid} has multiple PE owners")
            fac_owner[fid] = pe
    for fpe, factors in enumerate(local_factors):
        for key in factors:
            fid, direction = key
            obs = observations[fid]
            camera = int(obs["camera_var_id"])
            landmark = int(obs["landmark_var_id"])
            target = camera if direction == 0 else landmark
            other = landmark if direction == 0 else camera
            for edge, vid in enumerate((other, target)):
                vpe = var_owner[vid]
                if vid not in local_vars[vpe]:
                    raise ValueError(f"region {region_id}: factor {fid} endpoint {vid} is absent")
                fac_edges[fpe][key].append((vid, edge))
            # A directed BA-factor header points directly at its only output
            # message, so the target variable always consumes slot zero.
            var_edges[var_owner[target]][target].append((key, 0))

    reverse: list[dict[tuple[int, int, bool], list[tuple[int, int]]]] = [defaultdict(list) for _ in plans]
    for fpe, factors in enumerate(local_factors):
        for key, flocal in factors.items():
            for vid, fedge in fac_edges[fpe][key]:
                vpe = var_owner[vid]
                vlocal = local_vars[vpe][vid]
                if fpe != vpe:
                    if fedge == 1:
                        vedge = next(
                            edge for factor, edge in var_edges[vpe][vid]
                            if factor == key
                        )
                        reverse[vpe][(fpe, flocal, True)].append((vlocal, vedge))
                    reverse[fpe][(vpe, vlocal, False)].append((flocal, fedge))

    pe_manifests: list[dict[str, Any]] = []
    output.mkdir(parents=True, exist_ok=True)
    for pe, plan in enumerate(plans):
        words = [0] * SPM_WORDS_PER_PE
        words[BA_INTRINSICS_BASE_WORD:BA_INTRINSICS_BASE_WORD + BA_INTRINSICS_WORDS] = [
            fp32(value) for value in intrinsics
        ]
        camera_state = allocation(plan, "camera_state")
        landmark_state = allocation(plan, "landmark_state")
        factor_state = allocation(plan, "factor_state")
        adjacency = allocation(plan, "adjacency")
        reverse_keys = allocation(plan, "reverse_keys")
        reverse_headers = allocation(plan, "reverse_headers")
        reverse_entries = allocation(plan, "reverse_entries")
        words[BA_LAYOUT_CONFIG_BASE_WORD] = reverse_keys.begin
        words[BA_LAYOUT_CONFIG_BASE_WORD + 1] = reverse_headers.begin
        words[BA_LAYOUT_CONFIG_BASE_WORD + 2] = fp32(float(workload["steady_core_damping"]))
        words[BA_LAYOUT_CONFIG_BASE_WORD + 3] = fp32(float(workload["initial_core_damping"]))
        variables = sorted(local_vars[pe])
        factor_keys = sorted(local_factors[pe])
        state_addr: dict[int, int] = {}
        camera_index = 0
        landmark_index = 0
        for vid in variables:
            if vid < int(ba["n_cameras"]):
                address = camera_state.begin + camera_index * CAMERA_STATE_WORDS
                camera_index += 1
                initialize_variable_state(words, address, cameras[vid], prior_precisions[vid], 27)
                words[address + 54:address + 60] = [fp32(value) for value in cameras[vid]]
            else:
                address = landmark_state.begin + landmark_index * LANDMARK_STATE_WORDS
                landmark_index += 1
                initialize_variable_state(
                    words, address, landmarks[vid - int(ba["n_cameras"])], prior_precisions[vid], 9
                )
                words[address + 18:address + 21] = [fp32(value) for value in landmarks[vid - int(ba["n_cameras"])]]
            state_addr[vid] = address
        physical_state_addr: dict[int, int] = {}
        for index, fid in enumerate(sorted(plan.physical_factors)):
            address = factor_state.begin + index * BA_FACTOR_STATE_WORDS
            physical_state_addr[fid] = address
            obs = observations[fid]
            # One physical observation owns two independent output slots and
            # one shared nonlinear cache.  The directed headers below point at
            # the appropriate output slot.
            words[address + 36] = fp32(float(obs["pixel_u"]))
            words[address + 37] = fp32(float(obs["pixel_v"]))
            words[address + 38] = fp32(float(workload["base_variance"]))
            words[address + 39] = fp32(float(workload["initial_core_damping"]))
            words[address + 40] = fp32(float(workload["initial_core_damping"]))
            words[address + 41] = int(workload["initial_iters_since_relin"])
            # The following linpoint, prediction, and Jacobian are generated
            # from the initial dataset state and are valid immediately.
            words[address + 42] = 1
            cam = int(obs["camera_var_id"])
            lmk = int(obs["landmark_var_id"]) - int(ba["n_cameras"])
            initial_state = np.asarray(cameras[cam] + landmarks[lmk], dtype=np.float64)
            camera_matrix = np.asarray(
                ((intrinsics[0], 0.0, intrinsics[2]),
                 (0.0, intrinsics[1], intrinsics[3]),
                 (0.0, 0.0, 1.0)),
                dtype=np.float64,
            )
            prediction = reprojection(initial_state, camera_matrix)
            jacobian = reprojection_jacobian(initial_state, camera_matrix)
            words[address + 43:address + 52] = [fp32(value) for value in initial_state]
            words[address + 52:address + 54] = [fp32(value) for value in prediction]
            words[address + 54:address + 72] = [fp32(value) for value in jacobian.reshape(-1)]

        factor_state_addr = {
            (fid, direction): physical_state_addr[fid] + (27 if direction else 0)
            for fid, direction in factor_keys
        }

        adj_cursor = adjacency.begin
        adj_addr: dict[tuple[bool, int], int] = {}
        for vid in variables:
            adj_addr[(False, vid)] = adj_cursor
            for key, slot in var_edges[pe][vid]:
                fid, _ = key
                fpe = fac_owner[fid]
                put64(words, adj_cursor, pack_adj(local_factors[fpe][key], fpe % mesh_x, fpe // mesh_x, 6 if vid < int(ba["n_cameras"]) else 3, slot))
                adj_cursor += ADJ_ENTRY_WORDS
        for key in factor_keys:
            adj_addr[(True, key)] = adj_cursor
            for vid, slot in fac_edges[pe][key]:
                vpe = var_owner[vid]
                put64(words, adj_cursor, pack_adj(local_vars[vpe][vid], vpe % mesh_x, vpe // mesh_x, 6 if vid < int(ba["n_cameras"]) else 3, slot))
                adj_cursor += ADJ_ENTRY_WORDS
        if adj_cursor != adjacency.end:
            raise ValueError(f"region {region_id} pe {pe}: adjacency layout mismatch")

        for vid in variables:
            local = local_vars[pe][vid]
            put64(words, local << 1, pack_header(local, 6 if vid < int(ba["n_cameras"]) else 3,
                len(var_edges[pe][vid]), adj_addr[(False, vid)], state_addr[vid],
                CAMERA_STATE_WORDS if vid < int(ba["n_cameras"]) else LANDMARK_STATE_WORDS, False))
        for key in factor_keys:
            fid, direction = key
            local = local_factors[pe][key]
            target_dof = 6 if direction == 0 else 3
            put64(words, local << 1, pack_header(
                local, target_dof, len(fac_edges[pe][key]),
                adj_addr[(True, key)], factor_state_addr[key],
                BA_FACTOR_STATE_WORDS, True,
            ))

        if len(reverse[pe]) > REV_MAX_KEYS:
            raise ValueError(f"region {region_id} pe {pe}: reverse key count exceeds {REV_MAX_KEYS}")
        entry_cursor = reverse_entries.begin
        header_cursor = reverse_headers.begin
        occupied: set[int] = set()
        max_reverse_probe = 0
        for rev_id, (key, refs) in enumerate(sorted(reverse[pe].items())):
            source_pe, source_local, source_is_factor = key
            bucket = key_hash(source_pe % mesh_x, source_pe // mesh_x, source_local, source_is_factor)
            for probe in range(REV_MAX_PROBE):
                slot = (bucket + probe) & (REV_KEY_BUCKETS - 1)
                if slot not in occupied:
                    occupied.add(slot)
                    packed_key = 1 | (int(source_is_factor) << 1) | (source_local << 2)
                    packed_key |= (source_pe % mesh_x) << 13
                    packed_key |= (source_pe // mesh_x) << 19
                    packed_key |= rev_id << 24
                    put64(words, reverse_keys.begin + slot * REV_KEY_WORDS, packed_key)
                    max_reverse_probe = max(max_reverse_probe, probe + 1)
                    break
            else:
                raise ValueError(f"region {region_id} pe {pe}: reverse probe exceeds {REV_MAX_PROBE}")
            put64(words, header_cursor, len(refs) | (entry_cursor << 11))
            header_cursor += REV_HEADER_WORDS
            for target_local, edge_idx in refs:
                put64(words, entry_cursor, target_local | (edge_idx << 11))
                entry_cursor += 2
        if header_cursor > reverse_headers.end or entry_cursor > reverse_entries.end:
            raise ValueError(f"region {region_id} pe {pe}: reverse layout overflow")

        image_path = output / f"region_{region_id:02d}_pe_{pe:02d}.bin"
        image_path.write_bytes(struct.pack("<" + "I" * len(words), *words))
        pe_manifests.append({
            "pe_id": pe,
            "image": image_path.name,
            "image_sha256": hashlib.sha256(image_path.read_bytes()).hexdigest(),
            "image_words": len(words),
            "sections": sections_for(plan),
            "local_variables": [{"global_id": vid, "local_node_id": local_vars[pe][vid],
                                  "state_base": state_addr[vid],
                                  "is_core": vid in plan.core_variables}
                                 for vid in variables],
            "local_factors": [{
                "global_id": 2 * fid + direction,
                "physical_factor_id": fid,
                "direction": direction,
                "local_node_id": local_factors[pe][(fid, direction)],
                "state_base": factor_state_addr[(fid, direction)],
                "physical_state_base": physical_state_addr[fid],
            } for fid, direction in factor_keys],
            "reverse_key_count": len(reverse[pe]),
            "max_reverse_probe": max_reverse_probe,
            "highest_used_word": max((item.end for item in plan.allocations if item.name != "staging"), default=0),
        })
    # The Verilator region harness consumes this compact schedule sidecar rather
    # than inferring live nodes from arbitrary SPM contents.  Inactive header
    # slots are intentionally available to the allocator and may therefore be
    # non-zero.
    schedule_path = output / f"region_{region_id:02d}_nodes.tsv"
    with schedule_path.open("w", encoding="ascii") as schedule:
        for pe_manifest in pe_manifests:
            pe_id = int(pe_manifest["pe_id"])
            for node in pe_manifest["local_variables"]:
                kind = "V" if node["is_core"] else "H"
                schedule.write(
                    f"{pe_id}\t{kind}\t{node['local_node_id']}\t{node['state_base']}\t"
                    f"{node['global_id']}\n"
                )
            for node in pe_manifest["local_factors"]:
                schedule.write(
                    f"{pe_id}\tF\t{node['local_node_id']}\t{node['state_base']}\t"
                    f"{node['physical_state_base']}\t{node['direction']}\t"
                    f"{node['physical_factor_id']}\n"
                )
    section_path = output / f"region_{region_id:02d}_sections.tsv"
    with section_path.open("w", encoding="ascii") as sections:
        for pe_manifest in pe_manifests:
            pe_id = int(pe_manifest["pe_id"])
            for section in pe_manifest["sections"]:
                sections.write(
                    f"{pe_id}\t{section['spm_word_addr']}\t{section['word_count']}\t"
                    f"{section['type']}\n"
                )
    return {"region_id": region_id, "k_local": 1, "pes": pe_manifests,
            "schedule": schedule_path.name,
            "schedule_sha256": hashlib.sha256(schedule_path.read_bytes()).hexdigest(),
            "sections": section_path.name,
            "sections_sha256": hashlib.sha256(section_path.read_bytes()).hexdigest()}


def main() -> int:
    parser = argparse.ArgumentParser(description="Build BA SPM images and manifest")
    parser.add_argument("artifact", type=Path)
    parser.add_argument("--dataset", type=Path, required=True)
    parser.add_argument("--output", type=Path, required=True)
    parser.add_argument("--region-mapping", type=Path, default=DEFAULT_REGION_MAPPING)
    parser.add_argument("--camera-groups", default="7,7,6")
    parser.add_argument("--config", type=Path, default=DEFAULT_CONFIG)
    args = parser.parse_args()
    artifact = json.loads(args.artifact.read_text(encoding="utf-8"))
    ba = artifact["graph"]["ba"]
    dataset = args.dataset.resolve()
    if not dataset.is_file():
        raise FileNotFoundError(dataset)
    expected_hash = artifact.get("dataset", {}).get("sha256")
    actual_hash = hashlib.sha256(dataset.read_bytes()).hexdigest()
    if expected_hash != actual_hash:
        raise ValueError("dataset hash does not match partition artifact")
    if artifact.get("mapping_info", {}).get("fallback_used"):
        raise ValueError("BA target image refuses a fallback PE mapping")
    config_path = args.config.resolve()
    config = yaml.safe_load(config_path.read_text(encoding="utf-8"))
    gbp = config["gbp"]
    region_cfg = config["region_scheduling"]
    if str(gbp["loss"]).upper() != "HUBER":
        raise ValueError("BA target requires HUBER loss")
    if int(region_cfg["k_local"]) != 1:
        raise ValueError("BA target image currently requires k_local=1")
    initial_iters_since_relin = 1
    target_damping = float(gbp["eta_damping"])
    initial_algorithm_damping = (
        0.0 if int(gbp["num_undamped_iters"]) > 0 else target_damping
    )
    first_used_algorithm_damping = (
        min(target_damping,
            initial_algorithm_damping + float(gbp["relin_damping_recovery_rate"]))
        if bool(gbp["relin_damping_smoothing"])
        else initial_algorithm_damping
    )
    commit_alpha = float(region_cfg["commit_alpha"])
    initial_core_damping = committed_damping(first_used_algorithm_damping, commit_alpha)
    steady_core_damping = committed_damping(target_damping, commit_alpha)
    workload = {
        "precision_reference": str(gbp["precision"]),
        "rtl_precision": "fp32",
        "eta_damping": target_damping,
        "initial_algorithm_damping": initial_algorithm_damping,
        "first_used_algorithm_damping": first_used_algorithm_damping,
        "initial_core_damping": initial_core_damping,
        "steady_core_damping": steady_core_damping,
        "num_undamped_iters": int(gbp["num_undamped_iters"]),
        "initial_iters_since_relin": initial_iters_since_relin,
        "beta": float(gbp["beta"]),
        "min_linear_iters": int(gbp["min_linear_iters"]),
        "relin_damping_smoothing": bool(gbp["relin_damping_smoothing"]),
        "relin_damping_init_ratio": float(gbp["relin_damping_init_ratio"]),
        "relin_damping_recovery_rate": float(gbp["relin_damping_recovery_rate"]),
        "noise_std": float(gbp["gauss_noise_std"]),
        "base_variance": float(gbp["gauss_noise_std"]) ** 2,
        "loss": str(gbp["loss"]).upper(),
        "mahalanobis_threshold": float(gbp["mahalanobis_threshold"]),
        "k_local": int(region_cfg["k_local"]),
        "halo_hops": int(region_cfg["halo_hops"]),
        "commit_alpha": commit_alpha,
        "relin_displacement_cap": float(region_cfg["relin_displacement_cap"]),
        "relin_warmup_reset_iters": [
            int(value) for value in str(region_cfg["relin_warmup_reset_iters"]).split(",")
        ],
        "prior_weaker_factor": 100,
    }
    if args.region_mapping:
        region_mapping_path = args.region_mapping.resolve()
        regions = plans_from_region_mapping(
            artifact, json.loads(region_mapping_path.read_text(encoding="utf-8"))
        )
    else:
        region_mapping_path = None
        regions = plans_from_camera_groups(artifact, parse_camera_groups(args.camera_groups, int(ba["n_cameras"])))
    cameras, landmarks, intrinsics = data_vectors(
        dataset, int(ba["n_cameras"]), int(ba["n_landmarks"]), int(ba["n_observations"]))
    prior_precisions = generated_prior_precisions(
        artifact, cameras, landmarks, intrinsics, float(workload["base_variance"]),
        int(workload["prior_weaker_factor"]),
    )
    args.output.mkdir(parents=True, exist_ok=True)
    manifest = {"schema_version": "ba_region_image_v1",
                "execution_scope": "static_initial_state",
                "target_runtime_complete": False,
                "artifact_sha256": hashlib.sha256(args.artifact.read_bytes()).hexdigest(),
                "dataset_sha256": actual_hash, "mesh": artifact["mesh"],
                "config_sha256": hashlib.sha256(config_path.read_bytes()).hexdigest(),
                "region_mapping_sha256": (
                    hashlib.sha256(region_mapping_path.read_bytes()).hexdigest()
                    if region_mapping_path is not None else ""
                ),
                "workload": workload,
                "spm_words_per_pe": SPM_WORDS_PER_PE,
                "intrinsics": {"fx": intrinsics[0], "fy": intrinsics[1],
                               "cx": intrinsics[2], "cy": intrinsics[3]},
                "staging_base_word": STAGING_BASE_WORD,
                "regions": [build_region(index, plans, artifact, cameras, landmarks, intrinsics, workload,
                                         prior_precisions, args.output)
                            for index, plans in enumerate(regions)]}
    (args.output / "manifest.json").write_text(json.dumps(manifest, indent=2, sort_keys=True) + "\n", encoding="utf-8")
    print(f"BA image build PASS: regions={len(regions)} output={args.output}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
