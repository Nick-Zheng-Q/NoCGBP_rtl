#!/usr/bin/env bash
set -euo pipefail

# Quickly map modules covering the failing PE timing paths. This uses the
# basic compile command rather than compile_ultra and keeps every module's
# work, reports, results, and log separate.
#
# Usage:
#   ./scripts/run_critical_modules_basic_dc.sh
#   ./scripts/run_critical_modules_basic_dc.sh fp32_fma_pipe gbp_shared_fp_fabric

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
RTL_ROOT=$(cd "$SCRIPT_DIR/.." && pwd)

export CLK_PERIOD_NS=${CLK_PERIOD_NS:-2.0}
export PROCESS=${PROCESS:-smic28}
export USE_SRAM8KB=0
export DO_COMPILE=1
export COMPILE_MODE=basic
export BASIC_MAP_EFFORT=${BASIC_MAP_EFFORT:-low}
export DC_MAX_CORES=${DC_MAX_CORES:-16}
export DC_RUN_INCREMENTAL=0
export DC_RUN_UNIQUIFY=1
export DC_VERSION=${DC_VERSION:-2025.06}
export LC_VERSION=${LC_VERSION:-2023.12}
export GBP_DC_SOURCE_TCL=gbp_pe_sources.tcl
export BOTTOM_UP_DDC=
export BOTTOM_UP_BLOCK_PATTERN=
export COMPILE_TOP_ONLY=0

if (($#)); then
  modules=("$@")
else
  modules=(
    fp32_fma_pipe
    gbp_shared_fp_fabric
    compute_unit_wrapper
    gbp_pe_compute_subsystem
  )
fi

mkdir -p "$RTL_ROOT/syn/dc/logs"

for module in "${modules[@]}"; do
  tag="basic_${BASIC_MAP_EFFORT}_500mhz"
  log="$RTL_ROOT/syn/dc/logs/${module}_${tag}.log"
  echo "==> Basic compile: $module"
  env \
    TOP_MODULE="$module" \
    TOP_PARAMS= \
    DC_RUN_TAG="$tag" \
    "$SCRIPT_DIR/run_gbp_pe_dc.sh" 2>&1 | tee "$log"
done
