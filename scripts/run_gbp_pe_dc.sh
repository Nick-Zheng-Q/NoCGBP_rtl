#!/usr/bin/env bash
set -euo pipefail

# Load the EDA environment and run the GBP PE Design Compiler script.
# Run from the repository root or any subdirectory:
#   ./scripts/run_gbp_pe_dc.sh
#   DO_COMPILE=1 ./scripts/run_gbp_pe_dc.sh
#
# Optional overrides are passed through to syn/dc/run_gbp_pe_dc.tcl:
#   TOP_MODULE, TOP_PARAMS, CLK_PERIOD_NS, PROCESS, TARGET_LIB, LINK_LIB,
#   DO_COMPILE, COMPILE_MODE, BASIC_MAP_EFFORT, DC_RUN_TAG, DC_MAX_CORES
#
# Examples:
#   TOP_MODULE=gbp_pe DO_COMPILE=1 ./scripts/run_gbp_pe_dc.sh
#   TOP_MODULE=global_region_scheduler_v0 DO_COMPILE=1 ./scripts/run_gbp_pe_dc.sh
#   TOP_MODULE=global_region_scheduler_v0 TOP_PARAMS="MAX_DESC_ENTRIES=128 MAX_BITMAP_CHUNKS=128 MAX_DMA_DESC=128" ./scripts/run_gbp_pe_dc.sh

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
RTL_ROOT=$(cd "$SCRIPT_DIR/.." && pwd)

if ! command -v module >/dev/null 2>&1; then
  # Environment Modules is often a shell function, not an executable.
  # Source common init scripts if present.
  if [[ -f /etc/profile.d/modules.sh ]]; then
    # shellcheck disable=SC1091
    source /etc/profile.d/modules.sh
  elif [[ -f /usr/share/Modules/init/bash ]]; then
    # shellcheck disable=SC1091
    source /usr/share/Modules/init/bash
  fi
fi

DC_VERSION=${DC_VERSION:-2023.12}
LC_VERSION=${LC_VERSION:-$DC_VERSION}

if command -v module >/dev/null 2>&1; then
  module load lic/eda
  module load "dc/$DC_VERSION"
  module load "library_compiler/$LC_VERSION" 2>/dev/null || true
else
  echo "ERROR: 'module' command is not available; cannot load lic/eda and dc/$DC_VERSION" >&2
  exit 1
fi

cd "$RTL_ROOT"

SRAM_LIB="$RTL_ROOT/syn/sram/sram_8kb_tt_ctypical_0p90v_0p90v_25c.lib"
SRAM_DB="$RTL_ROOT/syn/sram/sram_8kb_tt_ctypical_0p90v_0p90v_25c.db"
if [[ -f "$SRAM_LIB" && ! -f "$SRAM_DB" ]] && command -v lc_shell >/dev/null 2>&1; then
  echo "==> Building SRAM .db from Liberty: $SRAM_DB"
  lc_shell -f syn/dc/compile_sram_lib.tcl
fi

DC_MAX_CORES=${DC_MAX_CORES:-8}
export DC_MAX_CORES

if [[ "${USE_BSUB:-0}" == "1" ]]; then
  QUEUE=${QUEUE:-cpu}
  mkdir -p syn/dc/logs
  exec bsub -q "$QUEUE" -Is -n "$DC_MAX_CORES" \
    "cd '$RTL_ROOT' && dc_shell -f syn/dc/run_gbp_pe_dc.tcl"
fi

exec dc_shell -f syn/dc/run_gbp_pe_dc.tcl
