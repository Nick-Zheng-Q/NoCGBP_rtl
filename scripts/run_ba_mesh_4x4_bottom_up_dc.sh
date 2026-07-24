#!/usr/bin/env bash
set -euo pipefail

# Bottom-up compile for the complete 4x4 BA mesh.
#
# Stage 1 maps the exact gbp_pe configuration used by the 4x4 top.
# Stage 2 reads that mapped DDC, protects the mapped PE reference, and runs
# compile_ultra on the remaining top-level, NoC, DMA, and control logic.
#
# Usage:
#   ./scripts/run_ba_mesh_4x4_bottom_up_dc.sh pe
#   ./scripts/run_ba_mesh_4x4_bottom_up_dc.sh top
#   ./scripts/run_ba_mesh_4x4_bottom_up_dc.sh all

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
RTL_ROOT=$(cd "$SCRIPT_DIR/.." && pwd)
STAGE=${1:-all}

export CLK_PERIOD_NS=${CLK_PERIOD_NS:-2.0}
export PROCESS=${PROCESS:-smic28}
export USE_SRAM8KB=${USE_SRAM8KB:-1}
export DO_COMPILE=1
export DC_MAX_CORES=${DC_MAX_CORES:-16}
export DC_RUN_INCREMENTAL=${DC_RUN_INCREMENTAL:-0}
export DC_VERSION=${DC_VERSION:-2023.12}
export LC_VERSION=${LC_VERSION:-2023.12}

PE_PARAMS="x_cord_width_p=6 y_cord_width_p=5 data_width_p=32 addr_width_p=16 dmem_size_p=1024 debug_p=0 num_tiles_x_p=4 num_tiles_y_p=4 pod_x_cord_width_p=1 pod_y_cord_width_p=1 fwd_fifo_els_p=4 rev_fifo_els_p=4 barrier_dirs_p=4 ipoly_hashing_p=0 explicit_start_only_p=1 physical_fma_lanes_p=9"
PE_DDC="$RTL_ROOT/syn/dc/results/gbp_pe/gbp_pe.ddc"
PE_DESIGN_PATTERN="gbp_pe_x_cord_width_p6_y_cord_width_p5_*physical_fma_lanes_p9"

run_pe() {
  echo "==> Bottom-up stage 1/2: map one exact 4x4 gbp_pe implementation"
  env \
    GBP_DC_SOURCE_TCL=gbp_pe_sources.tcl \
    TOP_MODULE=gbp_pe \
    TOP_PARAMS="$PE_PARAMS" \
    DC_RUN_UNIQUIFY=1 \
    BOTTOM_UP_DDC= \
    BOTTOM_UP_BLOCK_PATTERN= \
    COMPILE_TOP_ONLY=0 \
    "$SCRIPT_DIR/run_gbp_pe_dc.sh"
  test -f "$PE_DDC"
  echo "==> PE DDC ready: $PE_DDC"
}

run_top() {
  if [[ ! -f "$PE_DDC" ]]; then
    echo "ERROR: mapped PE DDC is missing: $PE_DDC" >&2
    echo "Run '$0 pe' first." >&2
    exit 1
  fi

  echo "==> Bottom-up stage 2/2: compile 4x4 top around mapped PE"
  env \
    GBP_DC_SOURCE_TCL=gbp_mesh_4x4_sources.tcl \
    TOP_MODULE=ba_mesh_4x4_region_top \
    TOP_PARAMS= \
    DC_RUN_UNIQUIFY=0 \
    BOTTOM_UP_DDC="$PE_DDC" \
    BOTTOM_UP_BLOCK_PATTERN="$PE_DESIGN_PATTERN" \
    COMPILE_TOP_ONLY=1 \
    "$SCRIPT_DIR/run_gbp_pe_dc.sh"
}

case "$STAGE" in
  pe)
    run_pe
    ;;
  top)
    run_top
    ;;
  all)
    run_pe
    run_top
    ;;
  *)
    echo "Usage: $0 {pe|top|all}" >&2
    exit 2
    ;;
esac
