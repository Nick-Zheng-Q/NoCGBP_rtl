import json
import struct
import subprocess
import sys
from pathlib import Path

import pytest


REPO_ROOT = Path(__file__).resolve().parents[3]
TOOL = REPO_ROOT / "nocbp_verilator/tests/tools/build_ba_region_image.py"
ARTIFACT = REPO_ROOT / "nocbp_verilator/tests/oracle/generated/bal_fr1desk_small_partition_16pe_4x4.json"
DATASET = REPO_ROOT / "nocbp_verilator/data/fr1desk_small.txt"
STAGING_BASE = 0x3BC0


def read_header(image: Path, local_node_id: int) -> int:
    with image.open("rb") as source:
        source.seek(local_node_id * 8)
        return struct.unpack("<Q", source.read(8))[0]


def adjacency_count(header: int) -> int:
    return (((header >> 56) & 0x7F) << 4) | ((header >> 15) & 0xF)


def read_word(image: Path, word_addr: int) -> int:
    with image.open("rb") as source:
        source.seek(word_addr * 4)
        return struct.unpack("<I", source.read(4))[0]


def packed_upper_index(row: int, col: int, dim: int) -> int:
    return row * dim - row * (row - 1) // 2 + (col - row)


def test_builder_emits_valid_3_region_16pe_images(tmp_path: Path) -> None:
    subprocess.run(
        [sys.executable, str(TOOL), str(ARTIFACT), "--dataset", str(DATASET), "--output", str(tmp_path)],
        cwd=REPO_ROOT,
        check=True,
        text=True,
        capture_output=True,
    )
    manifest = json.loads((tmp_path / "manifest.json").read_text(encoding="utf-8"))
    assert manifest["schema_version"] == "ba_region_image_v1"
    assert manifest["execution_scope"] == "static_initial_state"
    assert manifest["target_runtime_complete"] is False
    assert manifest["staging_base_word"] == STAGING_BASE
    assert manifest["workload"]["eta_damping"] == 0.4
    assert manifest["workload"]["initial_algorithm_damping"] == 0.0
    assert manifest["workload"]["first_used_algorithm_damping"] == 0.2
    assert manifest["workload"]["initial_core_damping"] == pytest.approx(0.44)
    assert manifest["workload"]["steady_core_damping"] == pytest.approx(0.58)
    assert manifest["workload"]["num_undamped_iters"] == 6
    assert manifest["intrinsics"] == {
        "fx": 517.306408, "fy": 516.469215, "cx": 318.64304, "cy": 255.313989,
    }
    assert len(manifest["regions"]) == 3
    assert manifest["region_mapping_sha256"]
    max_degree = 0
    expected_core_variables = (472, 418, 346)
    expected_halo_variables = (127, 237, 91)
    for region_index, (region, expected_physical_factors) in enumerate(
        zip(manifest["regions"], (1639, 1646, 1253))
    ):
        assert len(region["pes"]) == 16
        directed_by_physical: dict[int, set[int]] = {}
        schedule = tmp_path / region["schedule"]
        assert schedule.is_file()
        schedule_fields = [
            line.split() for line in schedule.read_text(encoding="ascii").splitlines()
        ]
        assert all(fields[1] in {"F", "V", "H"} for fields in schedule_fields)
        assert all(len(fields) == (7 if fields[1] == "F" else 5)
                   for fields in schedule_fields)
        schedule_entries = {
            (int(fields[0]), fields[1], int(fields[2]), int(fields[3]))
            for fields in schedule_fields
        }
        manifest_entries = {
            (int(pe["pe_id"]), "V" if node["is_core"] else "H",
             int(node["local_node_id"]), int(node["state_base"]))
            for pe in region["pes"] for node in pe["local_variables"]
        } | {
            (int(pe["pe_id"]), "F", int(node["local_node_id"]), int(node["state_base"]))
            for pe in region["pes"] for node in pe["local_factors"]
        }
        assert schedule_entries == manifest_entries
        schedule_factor_metadata = {
            (int(fields[0]), int(fields[2])): (
                int(fields[4]), int(fields[5]), int(fields[6])
            )
            for fields in schedule_fields if fields[1] == "F"
        }
        schedule_variable_ids = {
            (int(fields[0]), int(fields[2])): int(fields[4])
            for fields in schedule_fields if fields[1] in {"V", "H"}
        }
        assert sum(fields[1] == "V" for fields in schedule_fields) == expected_core_variables[region_index]
        assert sum(fields[1] == "H" for fields in schedule_fields) == expected_halo_variables[region_index]
        for pe in region["pes"]:
            image = tmp_path / pe["image"]
            assert image.stat().st_size == 16384 * 4
            assert pe["highest_used_word"] <= STAGING_BASE
            assert pe["reverse_key_count"] <= 576
            assert pe["max_reverse_probe"] <= 32
            assert [read_word(image, word) for word in range(4)] == [
                struct.unpack("<I", struct.pack("<f", value))[0]
                for value in (517.306408, 516.469215, 318.64304, 255.313989)
            ]
            assert {"type": "ba_intrinsics", "spm_word_addr": 0, "word_count": 4} in pe["sections"]
            sections = {section["type"]: section for section in pe["sections"]}
            assert read_word(image, 4) == sections["reverse_keys"]["spm_word_addr"]
            assert read_word(image, 5) == sections["reverse_headers"]["spm_word_addr"]
            assert read_word(image, 6) == struct.unpack("<I", struct.pack("<f", 0.58))[0]
            assert read_word(image, 7) == struct.unpack("<I", struct.pack("<f", 0.44))[0]
            for section in pe["sections"]:
                begin = section["spm_word_addr"]
                end = begin + section["word_count"]
                assert end <= STAGING_BASE
            for factor in pe["local_factors"]:
                header = read_header(image, factor["local_node_id"])
                assert header >> 63 == 1
                assert ((header >> 47) & 0x1FF) == 72
                assert ((header >> 11) & 0xF) == (6 if factor["direction"] == 0 else 3)
                assert ((header >> 33) & 0x3FFF) == factor["state_base"]
                assert factor["state_base"] == (
                    factor["physical_state_base"] + (27 if factor["direction"] else 0)
                )
                assert schedule_factor_metadata[(pe["pe_id"], factor["local_node_id"])] == (
                    factor["physical_state_base"], factor["direction"],
                    factor["physical_factor_id"]
                )
                assert read_word(image, factor["physical_state_base"] + 39) == read_word(image, 7)
                assert read_word(image, factor["physical_state_base"] + 40) == read_word(image, 7)
                directed_by_physical.setdefault(
                    factor["physical_factor_id"], set()
                ).add(factor["direction"])
            for variable in pe["local_variables"]:
                assert schedule_variable_ids[(pe["pe_id"], variable["local_node_id"])] == variable["global_id"]
                header = read_header(image, variable["local_node_id"])
                assert header >> 63 == 0
                degree = adjacency_count(header)
                max_degree = max(max_degree, degree)
                adjacency_base = (header >> 19) & 0x3FFF
                for edge in range(degree):
                    adjacency = (
                        read_word(image, adjacency_base + 2 * edge)
                        | (read_word(image, adjacency_base + 2 * edge + 1) << 32)
                    )
                    assert ((adjacency >> 26) & 0x7FF) == 0
                dof = (header >> 11) & 0xF
                belief_offset = {6: 27, 3: 9}[dof]
                assert [
                    read_word(image, variable["state_base"] + index)
                    for index in range(belief_offset)
                ] == [
                    read_word(image, variable["state_base"] + belief_offset + index)
                    for index in range(belief_offset)
                ]
                for diagonal in range(dof):
                    diagonal_bits = read_word(
                        image,
                        variable["state_base"] + belief_offset + dof
                        + packed_upper_index(diagonal, diagonal, dof),
                    )
                    assert diagonal_bits not in (0, struct.unpack("<I", struct.pack("<f", 1.0))[0])
        assert directed_by_physical
        assert all(directions == {0, 1} for directions in directed_by_physical.values())
        assert len(directed_by_physical) == expected_physical_factors
    assert max_degree >= 287
