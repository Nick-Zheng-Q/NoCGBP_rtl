#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
VERILATOR_ROOT=$(cd "${SCRIPT_DIR}/../.." && pwd)
RTL_ROOT=$(cd "${VERILATOR_ROOT}/.." && pwd)
REPO_ROOT=$(cd "${RTL_ROOT}/.." && pwd)
DATASET=${NOCBP_BA_DATASET:-"${VERILATOR_ROOT}/data/fr1desk_small.txt"}
OUT=${NOCBP_BA_PARTITION_OUT:-"${TMPDIR:-/tmp}/bal_fr1desk_small_partition_16pe_4x4_probe.json"}
IMAGE_OUT=${NOCBP_BA_IMAGE_OUT:-"${TMPDIR:-/tmp}/bal_fr1desk_small_region_images_probe"}
MAPPING=${NOCBP_BA_MAPPING:-"${VERILATOR_ROOT}/data/mapping_sweep_v2_3.txt"}
REGION_MAPPING=${NOCBP_BA_REGION_MAPPING:-"${VERILATOR_ROOT}/data/fr1desk_small_region_mapping_4x4.json"}

python3 "${VERILATOR_ROOT}/tests/tools/export_gbp_partition_map.py" \
  --workload bal_fr1desk_small \
  --seed 12345 \
  --pes 16 \
  --mesh-x 4 \
  --mesh-y 4 \
  --mode scotch \
  --dataset "${DATASET}" \
  --mapping-file "${MAPPING}" \
  --output "${OUT}"

python3 - "${OUT}" <<'PY'
import json
import sys
p = sys.argv[1]
d = json.load(open(p, encoding="utf-8"))
assert d["workload"] == "bal_fr1desk_small"
assert d["schema_version"] == "1.1"
assert d["dataset"]["path"] == "nocbp_verilator/data/fr1desk_small.txt"
assert d["dataset"]["sha256"] == "9a7eeea2a9f9b99715a090df7597a444b411eea01fab87bb919df356dbd669db"
assert d["graph"]["n_fac_nodes"] == 3917
assert d["graph"]["n_var_nodes"] == 1236
assert len(d["graph"]["factor_var_edges"]) == 7834
assert d["mapping_info"]["mapping_backend"] == "simulator_mapping_file"
assert not d["mapping_info"]["fallback_used"]
ba = d["graph"].get("ba")
assert ba is not None
assert ba["n_cameras"] == 20
assert ba["n_landmarks"] == 1216
assert ba["n_observations"] == 3917
assert ba["camera_var_base"] == 0
assert ba["landmark_var_base"] == 20
assert len(ba["variable_kinds"]) == 1236
assert len(ba["factor_observations"]) == 3917
assert ba["factor_observations"][0]["camera_var_id"] == 0
assert ba["factor_observations"][0]["landmark_var_id"] == 20
print(
    "BA region export probe PASS: "
    f"factors={d['graph']['n_fac_nodes']} "
    f"variables={d['graph']['n_var_nodes']} "
    f"edges={len(d['graph']['factor_var_edges'])} "
    f"cameras={ba['n_cameras']} landmarks={ba['n_landmarks']} "
    f"backend={d['mapping_info']['mapping_backend']}"
)
PY

planner_args=(
  "${OUT}"
  --region-mapping "${REGION_MAPPING}"
)
python3 "${VERILATOR_ROOT}/tests/tools/plan_ba_region_image.py" "${planner_args[@]}"

image_args=(
  "${OUT}"
  --dataset "${DATASET}"
  --output "${IMAGE_OUT}"
  --region-mapping "${REGION_MAPPING}"
)
python3 "${VERILATOR_ROOT}/tests/tools/build_ba_region_image.py" "${image_args[@]}"

python3 - "${IMAGE_OUT}/manifest.json" <<'PY'
import json
import struct
import sys
from pathlib import Path

manifest_path = Path(sys.argv[1])
manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
intrinsics = (517.306408, 516.469215, 318.64304, 255.313989)
assert manifest["schema_version"] == "ba_region_image_v1"
assert manifest["intrinsics"] == dict(zip(("fx", "fy", "cx", "cy"), intrinsics))
assert len(manifest["regions"]) == 3
expected_words = [struct.unpack("<I", struct.pack("<f", value))[0] for value in intrinsics]
for region in manifest["regions"]:
    assert len(region["pes"]) == 16
    for pe in region["pes"]:
        image = manifest_path.parent / pe["image"]
        with image.open("rb") as source:
            words = list(struct.unpack("<4I", source.read(16)))
        assert words == expected_words
        assert {"type": "ba_intrinsics", "spm_word_addr": 0, "word_count": 4} in pe["sections"]
print("BA region image probe PASS: regions=3 images=48 intrinsics=fx/fy/cx/cy@0..3")
PY
