#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
GEN="${ROOT_DIR}/tests/tools/generate_synthetic_1d_dataset.py"
OUT_DIR="${TMPDIR:-/tmp}"
LINE_DATASET="${OUT_DIR}/nocgbp_line1000_a.json"
LATTICE_DATASET="${OUT_DIR}/nocgbp_lattice1000_a.json"

: "${NOCBP_LINE_ITERS:=1}"
: "${NOCBP_LATTICE_ITERS:=1}"
: "${NOCBP_ANCHOR_STRIDE:=64}"
: "${NOCBP_RUN_LINE1000:=1}"
: "${NOCBP_RUN_LATTICE1000:=0}"

if [[ "${NOCBP_RUN_LINE1000}" == "1" ]]; then
python3 "${GEN}" --preset line1000 --anchor-mode stride --anchor-stride "${NOCBP_ANCHOR_STRIDE}" --output "${LINE_DATASET}"
NOCBP_USE_DMA_LOAD=1 \
NOCBP_USE_GS_DMA=1 \
NOCBP_SYNTHETIC_DATASET="${LINE_DATASET}" \
NOCBP_SYNTHETIC_PAIRWISE_DIRECTED=1 \
NOCBP_DATASET_ITERS="${NOCBP_LINE_ITERS}" \
NOCBP_REMOTE_FACTORS=1 \
make -C "${ROOT_DIR}" LEVEL=system TEST=mesh_small_gbp_10node VERILATOR_WARNINGS=none run
else
  echo "Skipping line1000. Set NOCBP_RUN_LINE1000=1 to run it."
fi

if [[ "${NOCBP_RUN_LATTICE1000}" == "1" ]]; then
  python3 "${GEN}" --preset lattice1000 --anchor-mode stride --anchor-stride "${NOCBP_ANCHOR_STRIDE}" --output "${LATTICE_DATASET}"
  NOCBP_USE_DMA_LOAD=1 \
  NOCBP_USE_GS_DMA=1 \
  NOCBP_SYNTHETIC_DATASET="${LATTICE_DATASET}" \
  NOCBP_SYNTHETIC_PAIRWISE_DIRECTED=1 \
  NOCBP_DATASET_ITERS="${NOCBP_LATTICE_ITERS}" \
  NOCBP_REMOTE_FACTORS=1 \
  make -C "${ROOT_DIR}" LEVEL=system TEST=mesh_small_gbp_10node VERILATOR_WARNINGS=none run
else
  echo "Skipping lattice1000. Set NOCBP_RUN_LATTICE1000=1 to run it."
fi
