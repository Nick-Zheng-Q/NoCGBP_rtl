#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
RTL_DIR="$(cd "${ROOT_DIR}/.." && pwd)"
GEN="${ROOT_DIR}/tests/tools/generate_synthetic_1d_dataset.py"
LINE_DATASET="${TMPDIR:-/tmp}/nocgbp_line100_a.json"
LATTICE_DATASET="${TMPDIR:-/tmp}/nocgbp_lattice100_a.json"

python3 "${GEN}" --preset line100 --anchor-mode stride --anchor-stride 16 --output "${LINE_DATASET}"
NOCBP_USE_DMA_LOAD=1 \
NOCBP_USE_GS_DMA=1 \
NOCBP_SYNTHETIC_DATASET="${LINE_DATASET}" \
NOCBP_SYNTHETIC_PAIRWISE_DIRECTED=1 \
NOCBP_DATASET_ITERS="${NOCBP_LINE_ITERS:-2}" \
NOCBP_REMOTE_FACTORS=1 \
make -C "${ROOT_DIR}" LEVEL=system TEST=mesh_small_gbp_10node VERILATOR_WARNINGS=none run

python3 "${GEN}" --preset lattice10x10 --anchor-mode stride --anchor-stride 16 --output "${LATTICE_DATASET}"
NOCBP_USE_DMA_LOAD=1 \
NOCBP_USE_GS_DMA=1 \
NOCBP_SYNTHETIC_DATASET="${LATTICE_DATASET}" \
NOCBP_SYNTHETIC_PAIRWISE_DIRECTED=1 \
NOCBP_DATASET_ITERS="${NOCBP_LATTICE_ITERS:-1}" \
NOCBP_REMOTE_FACTORS=1 \
make -C "${ROOT_DIR}" LEVEL=system TEST=mesh_small_gbp_10node VERILATOR_WARNINGS=none run
