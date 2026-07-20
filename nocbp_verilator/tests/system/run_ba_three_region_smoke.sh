#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
VERILATOR_ROOT=$(cd "${SCRIPT_DIR}/../.." && pwd)
ARTIFACT=${NOCBP_BA_PARTITION_ARTIFACT:-"${VERILATOR_ROOT}/tests/oracle/generated/bal_fr1desk_small_partition_16pe_4x4.json"}
DATASET=${NOCBP_BA_DATASET:-"${VERILATOR_ROOT}/data/fr1desk_small.txt"}
IMAGE_OUT=${NOCBP_BA_IMAGE_OUT:-"$(mktemp -d)"}
KEEP_IMAGE_OUT=${NOCBP_BA_KEEP_IMAGE_OUT:-0}

cleanup() {
  if [[ "${KEEP_IMAGE_OUT}" != "1" && -z "${NOCBP_BA_IMAGE_OUT:-}" ]]; then
    rm -rf "${IMAGE_OUT}"
  fi
}
trap cleanup EXIT

python3 "${VERILATOR_ROOT}/tests/tools/build_ba_region_image.py" \
  "${ARTIFACT}" --dataset "${DATASET}" --output "${IMAGE_OUT}"

for region in 0 1 2; do
  producer_pe=$(python3 - "${IMAGE_OUT}/manifest.json" "${region}" <<'PY'
import json
import struct
import sys
from pathlib import Path

manifest_path = Path(sys.argv[1])
region_id = int(sys.argv[2])
manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
region = manifest["regions"][region_id]
consumer = region["pes"][4]  # GBP coordinates (0,1), matching gbp_pe_top
image = manifest_path.parent / consumer["image"]
words = struct.unpack("<%dI" % (image.stat().st_size // 4), image.read_bytes())
for factor in consumer["local_factors"]:
    header = words[factor["local_node_id"] * 2] | (words[factor["local_node_id"] * 2 + 1] << 32)
    adj_base = (header >> 19) & 0x3fff
    camera = words[adj_base] | (words[adj_base + 1] << 32)
    landmark = words[adj_base + 2] | (words[adj_base + 3] << 32)
    camera_x, camera_y, camera_dof = (camera >> 11) & 0x3f, (camera >> 17) & 0x1f, (camera >> 22) & 0xf
    landmark_x, landmark_y, landmark_dof = (landmark >> 11) & 0x3f, (landmark >> 17) & 0x1f, (landmark >> 22) & 0xf
    if camera_dof == 6 and (camera_x, camera_y) != (0, 1) and landmark_dof == 3 and (landmark_x, landmark_y) == (0, 1):
        print(camera_y * 4 + camera_x)
        raise SystemExit(0)
raise SystemExit("no remote-camera/local-landmark factor for region")
PY
)
  printf -v region_file 'region_%02d_pe_04.bin' "${region}"
  printf -v producer_file 'region_%02d_pe_%02d.bin' "${region}" "${producer_pe}"
  echo "BA region smoke: region=${region} consumer_pe=4 producer_pe=${producer_pe}"
  NOCBP_BA_IMAGE_SMOKE="${IMAGE_OUT}/${region_file}" \
  NOCBP_BA_REMOTE_IMAGE_SMOKE="${IMAGE_OUT}/${producer_file}" \
  CCACHE_DISABLE=1 make -C "${VERILATOR_ROOT}" LEVEL=unit TEST=gbp_pe \
    VERILATOR='verilator --build-jobs 2' VERILATOR_WARNINGS=none run
done

echo "BA three-region image smoke PASS: regions=3"
