#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
VERILATOR_ROOT=$(cd "${SCRIPT_DIR}/../.." && pwd)
RTL_ROOT=$(cd "${VERILATOR_ROOT}/.." && pwd)
REPO_ROOT=$(cd "${RTL_ROOT}/.." && pwd)
DATASET=${NOCBP_BA_DATASET:-"${REPO_ROOT}/simulator/data/fr1desk_small.txt"}
OUT=${NOCBP_BA_PARTITION_OUT:-"${TMPDIR:-/tmp}/bal_fr1desk_small_partition_16pe_4x4_probe.json"}

NOCBP_BA_DATASET_ALLOW_LOCAL_FALLBACK=1 \
python3 "${VERILATOR_ROOT}/tests/tools/export_gbp_partition_map.py" \
  --workload bal_fr1desk_small \
  --seed 42 \
  --pes 16 \
  --mesh-x 4 \
  --mesh-y 4 \
  --mode scotch \
  --dataset "${DATASET}" \
  --output "${OUT}"

python3 - "${OUT}" <<'PY'
import json
import sys
p = sys.argv[1]
d = json.load(open(p, encoding="utf-8"))
assert d["workload"] == "bal_fr1desk_small"
assert d["graph"]["n_fac_nodes"] == 3917
assert d["graph"]["n_var_nodes"] == 1236
assert len(d["graph"]["factor_var_edges"]) == 7834
assert d["mapping_info"]["mapping_backend"] in {"simulator_scotch", "local_round_robin_fallback"}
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
  --camera-groups "${NOCBP_BA_REGION_CAMERA_GROUPS:-7,7,6}"
)
if [[ -n "${NOCBP_BA_REGION_MAPPING:-}" ]]; then
  planner_args+=(--region-mapping "${NOCBP_BA_REGION_MAPPING}")
fi
python3 "${VERILATOR_ROOT}/tests/tools/plan_ba_region_image.py" "${planner_args[@]}"
