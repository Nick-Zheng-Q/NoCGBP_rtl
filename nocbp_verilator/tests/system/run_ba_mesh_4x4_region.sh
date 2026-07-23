#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
VERILATOR_ROOT=$(cd "${SCRIPT_DIR}/../.." && pwd)
ARTIFACT=${NOCBP_BA_PARTITION_ARTIFACT:-"${VERILATOR_ROOT}/tests/oracle/generated/bal_fr1desk_small_partition_16pe_4x4.json"}
DATASET=${NOCBP_BA_DATASET:-"${VERILATOR_ROOT}/data/fr1desk_small.txt"}
REGION_MAPPING=${NOCBP_BA_REGION_MAPPING:-"${VERILATOR_ROOT}/data/fr1desk_small_region_mapping_4x4.json"}
BA_CONFIG=${NOCBP_BA_CONFIG:-"${VERILATOR_ROOT}/config/_ba_region_fr1desk_small.yml"}
REGION_COUNT=${NOCBP_BA_REGION_COUNT:-3}
IMAGE_OUT=${NOCBP_BA_IMAGE_OUT:-"$(mktemp -d)"}
KEEP_IMAGE_OUT=${NOCBP_BA_KEEP_IMAGE_OUT:-0}
STAGE=${NOCBP_BA_4X4_STAGE:-generate}
BUILD_DIR=${NOCBP_BA_BUILD_DIR:-build/system/ba_mesh_4x4_region_mt4_o3}
OBJ_DIR=${VERILATOR_ROOT}/${BUILD_DIR}/obj_dir
TOP=ba_mesh_4x4_region_top
HIER_CONFIG=${VERILATOR_ROOT}/tests/system/ba_mesh_4x4_hier.vlt
MT4_CONFIG=${VERILATOR_ROOT}/tests/system/ba_mesh_4x4_mt4.vlt
HIERARCHICAL=${NOCBP_BA_HIERARCHICAL:-0}
VERILATOR_BUILD_JOBS=${NOCBP_BA_VERILATOR_BUILD_JOBS:-2}
VERILATOR_SIM_THREADS=${NOCBP_BA_VERILATOR_SIM_THREADS:-4}
VERILATOR_MAX_MTASKS=${NOCBP_BA_VERILATOR_MAX_MTASKS:-128}
VERILATOR_OUTPUT_SPLIT=${NOCBP_BA_VERILATOR_OUTPUT_SPLIT:-5000}
VERILATOR_OUTPUT_SPLIT_CFUNCS=${NOCBP_BA_VERILATOR_OUTPUT_SPLIT_CFUNCS:-500}
COMPILE_JOBS=${NOCBP_BA_COMPILE_JOBS:-2}
VERILATOR_USER_FLAGS=${NOCBP_BA_VERILATOR_EXTRA_FLAGS:-}
# Keep elaboration and C++ compilation bounded, while letting the generated
# model parallelize its compute/NoC evaluation across physical cores.  DPI SPM
# accesses share a C++ backing store, so they remain serialized for correctness.
if [[ "${HIERARCHICAL}" == "1" ]]; then
  VERILATOR_CONFIG=""
  VERILATOR_HIER_FLAGS="--hierarchical ${HIER_CONFIG}"
else
  # Hierarchical child models are intentionally emitted with --threads 1 by
  # Verilator, preventing PE-level runtime parallelism. Use a monolithic model
  # for the threaded 4x4 performance run.
  VERILATOR_CONFIG="${MT4_CONFIG}"
  VERILATOR_HIER_FLAGS=""
fi

# A Verilator config file must precede the RTL source list so its split_var
# directives apply while each source file is parsed.
VERILATOR_CMD="verilator ${VERILATOR_CONFIG} --build-jobs ${VERILATOR_BUILD_JOBS} --verilate-jobs 1 --threads ${VERILATOR_SIM_THREADS} --threads-dpi none --threads-max-mtasks ${VERILATOR_MAX_MTASKS} --output-split ${VERILATOR_OUTPUT_SPLIT} --output-split-cfuncs ${VERILATOR_OUTPUT_SPLIT_CFUNCS}"

cleanup() {
  if [[ "${KEEP_IMAGE_OUT}" != "1" && -z "${NOCBP_BA_IMAGE_OUT:-}" ]]; then
    rm -rf "${IMAGE_OUT}"
  fi
}
trap cleanup EXIT

assert_no_verilator() {
  if pgrep -x verilator_bin >/dev/null || pgrep -x verilator_bin_d >/dev/null; then
    echo "A Verilator frontend is already running; refusing to overlap 4x4 generation." >&2
    pgrep -a -x verilator_bin || true
    pgrep -a -x verilator_bin_d || true
    exit 1
  fi
}

case "${STAGE}" in
  generate)
    assert_no_verilator
    python3 "${VERILATOR_ROOT}/tests/tools/build_ba_region_image.py" \
      "${ARTIFACT}" --dataset "${DATASET}" --output "${IMAGE_OUT}" \
      --region-mapping "${REGION_MAPPING}" --config "${BA_CONFIG}"

    NOCBP_BA_IMAGE_DIR="${IMAGE_OUT}" \
    NOCBP_BA_REGION_COUNT="${REGION_COUNT}" \
    CCACHE_DISABLE=1 \
    VERILATOR="${VERILATOR_CMD}" \
    VERILATOR_MODE='--cc --exe' \
    VERILATOR_EXTRA_FLAGS="${VERILATOR_HIER_FLAGS} ${VERILATOR_USER_FLAGS}" \
    make -C "${VERILATOR_ROOT}" LEVEL=system TEST=ba_mesh_4x4_region \
      BUILD_DIR="${BUILD_DIR}" VERILATOR_WARNINGS=none verilate
    ;;
  compile)
    if [[ ! -f "${OBJ_DIR}/V${TOP}.mk" ]]; then
      echo "Missing generated model: run NOCBP_BA_4X4_STAGE=generate first." >&2
      exit 2
    fi

    CCACHE_DISABLE=1 make -C "${OBJ_DIR}" -f "V${TOP}.mk" -j"${COMPILE_JOBS}" \
      OPT_FAST=-O3 OPT_GLOBAL=-O3 OPT_SLOW=-O1
    ;;
  *)
    echo "Unsupported NOCBP_BA_4X4_STAGE=${STAGE}; use generate or compile." >&2
    exit 2
    ;;
esac
