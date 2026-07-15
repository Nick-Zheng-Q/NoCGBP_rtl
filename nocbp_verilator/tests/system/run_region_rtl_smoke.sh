#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
GEN="${ROOT_DIR}/tests/tools/generate_synthetic_1d_dataset.py"
OUT_DIR="${TMPDIR:-/tmp}"
LINE_DATASET="${OUT_DIR}/nocgbp_line100_region_smoke.json"
LATTICE_DATASET="${OUT_DIR}/nocgbp_lattice10x10_region_smoke.json"

: "${NOCBP_LINE_ITERS:=1}"
: "${NOCBP_LATTICE_ITERS:=1}"
: "${NOCBP_ANCHOR_STRIDE:=16}"

run_region_case() {
  local dataset="$1"
  local iters="$2"

  NOCBP_USE_DMA_LOAD=1 \
  NOCBP_USE_GS_DMA=1 \
  NOCBP_SYNTHETIC_DATASET="${dataset}" \
  NOCBP_SYNTHETIC_PAIRWISE_DIRECTED=1 \
  NOCBP_DATASET_ITERS="${iters}" \
  NOCBP_REMOTE_FACTORS=1 \
  NOCBP_REGION_SCHEDULING=1 \
  NOCBP_REGION_STATE_DRAM=1 \
  NOCBP_REGION_DYNAMIC_LOAD_DMA=1 \
  NOCBP_REGION_RESULT_DMA=1 \
  NOCBP_REGION_RESULT_PERSISTENT_DMA=1 \
  NOCBP_RTL_REGION_CONTROLLER=1 \
  NOCBP_RTL_REGION_WALKER=1 \
  NOCBP_RTL_REGION_READER=1 \
  NOCBP_RTL_REGION_READER_HEADER=1 \
  NOCBP_RTL_REGION_RUN_LIST=1 \
  NOCBP_RTL_REGION_RUN_LIST_BATCH=1 \
  make -C "${ROOT_DIR}" LEVEL=system TEST=mesh_small_gbp_10node VERILATOR_WARNINGS=none run
}

python3 "${GEN}" \
  --preset line100 \
  --anchor-mode stride \
  --anchor-stride "${NOCBP_ANCHOR_STRIDE}" \
  --output "${LINE_DATASET}"
run_region_case "${LINE_DATASET}" "${NOCBP_LINE_ITERS}"

python3 "${GEN}" \
  --preset lattice10x10 \
  --anchor-mode stride \
  --anchor-stride "${NOCBP_ANCHOR_STRIDE}" \
  --output "${LATTICE_DATASET}"
run_region_case "${LATTICE_DATASET}" "${NOCBP_LATTICE_ITERS}"
