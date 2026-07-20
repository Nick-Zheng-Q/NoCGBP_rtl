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

# Region-0 PE4 is at (0,1), matching gbp_pe_top. It has a factor whose camera
# lives on PE0 and whose landmark is local. TC9 extracts the compact camera
# snapshot from PE0's generated image after observing MBX_FETCH_REQ_1.
NOCBP_BA_IMAGE_SMOKE="${IMAGE_OUT}/region_00_pe_04.bin" \
NOCBP_BA_REMOTE_IMAGE_SMOKE="${IMAGE_OUT}/region_00_pe_00.bin" \
CCACHE_DISABLE=1 make -C "${VERILATOR_ROOT}" LEVEL=unit TEST=gbp_pe \
  VERILATOR='verilator --build-jobs 2' VERILATOR_WARNINGS=none run

echo "BA generated-image remote PE smoke PASS: region=0 consumer_pe=4 producer_pe=0"
