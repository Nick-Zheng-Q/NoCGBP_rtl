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

# gbp_pe_top is instantiated at GBP coordinates (0,1); PE4 is the matching
# image in the 4x4 artifact. TC8 discovers a fully local BA factor itself.
NOCBP_BA_IMAGE_SMOKE="${IMAGE_OUT}/region_00_pe_04.bin" \
CCACHE_DISABLE=1 make -C "${VERILATOR_ROOT}" LEVEL=unit TEST=gbp_pe \
  VERILATOR='verilator --build-jobs 2' VERILATOR_WARNINGS=none run

echo "BA generated-image PE smoke PASS: region=0 pe=4"
