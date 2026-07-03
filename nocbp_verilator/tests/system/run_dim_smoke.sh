#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"

# NOCBP_DIM_SMOKE can be:
#   all: run dim=3, dim=3 nonzero L_io, dim=6, dim=6 nonzero L_io
#   3:   run dim=3 and dim=3 nonzero L_io
#   6:   run dim=6 and dim=6 nonzero L_io
: "${NOCBP_DIM_SMOKE:=all}"

NOCBP_RUN_DIM_SMOKE="${NOCBP_DIM_SMOKE}" \
make -C "${ROOT_DIR}" LEVEL=system TEST=mesh_small_gbp_10node VERILATOR_WARNINGS=none run
