#!/usr/bin/env bash
set -euo pipefail

# Bottom-up 500 MHz compile_ultra flow:
#   1. Compile the four PE subsystems once.
#   2. Read those mapped DDCs and compile the remaining PE integration logic.
#   3. Read the mapped PE DDC and compile the complete 4x4 mesh top.
#
# Usage:
#   ./scripts/run_gbp_subsystem_bottom_up_dc.sh subsystems
#   ./scripts/run_gbp_subsystem_bottom_up_dc.sh pe
#   ./scripts/run_gbp_subsystem_bottom_up_dc.sh top
#   ./scripts/run_gbp_subsystem_bottom_up_dc.sh all

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
RTL_ROOT=$(cd "$SCRIPT_DIR/.." && pwd)
STAGE=${1:-all}
RUN_TAG=${DC_RUN_TAG:-subsystem_bottom_up_500mhz}

export CLK_PERIOD_NS=${CLK_PERIOD_NS:-2.0}
export PROCESS=${PROCESS:-smic28}
export USE_SRAM8KB=${USE_SRAM8KB:-1}
export DO_COMPILE=1
export COMPILE_MODE=ultra
export DC_MAX_CORES=${DC_MAX_CORES:-16}
export DC_RUN_INCREMENTAL=${DC_RUN_INCREMENTAL:-0}
export DC_VERSION=${DC_VERSION:-2025.06}
export LC_VERSION=${LC_VERSION:-2023.12}

# A subsystem boundary has registered and combinational interfaces in both
# directions. Give input and output logic separate 15% budgets instead of the
# standalone PE's 30%/70% split, which leaves no delay for an input-to-output
# ready path.
export INPUT_DELAY_FRACTION=${INPUT_DELAY_FRACTION:-0.15}
export OUTPUT_DELAY_FRACTION=${OUTPUT_DELAY_FRACTION:-0.15}

RESULT_ROOT="$RTL_ROOT/syn/dc/results"
COMPUTE_DDC="$RESULT_ROOT/gbp_pe_compute_subsystem/$RUN_TAG/gbp_pe_compute_subsystem.ddc"
FETCH_DDC="$RESULT_ROOT/gbp_pe_fetch_subsystem/$RUN_TAG/gbp_pe_fetch_subsystem.ddc"
CONTROL_DDC="$RESULT_ROOT/gbp_pe_control_subsystem/$RUN_TAG/gbp_pe_control_subsystem.ddc"
MEMORY_DDC="$RESULT_ROOT/gbp_pe_memory_subsystem/$RUN_TAG/gbp_pe_memory_subsystem.ddc"
PE_DDC="$RESULT_ROOT/gbp_pe/$RUN_TAG/gbp_pe.ddc"

PE_PARAMS="x_cord_width_p=6 y_cord_width_p=5 data_width_p=32 addr_width_p=16 dmem_size_p=1024 debug_p=0 num_tiles_x_p=4 num_tiles_y_p=4 pod_x_cord_width_p=1 pod_y_cord_width_p=1 fwd_fifo_els_p=4 rev_fifo_els_p=4 barrier_dirs_p=4 ipoly_hashing_p=0 explicit_start_only_p=1 physical_fma_lanes_p=9"

run_block() {
  local top=$1
  local params=$2
  echo "==> compile_ultra subsystem: $top"
  env \
    GBP_DC_SOURCE_TCL=gbp_pe_sources.tcl \
    TOP_MODULE="$top" \
    TOP_PARAMS="$params" \
    DC_RUN_TAG="$RUN_TAG" \
    DC_RUN_UNIQUIFY=1 \
    BOTTOM_UP_DDCS= \
    BOTTOM_UP_BLOCK_PATTERNS= \
    COMPILE_TOP_ONLY=0 \
    "$SCRIPT_DIR/run_gbp_pe_dc.sh"
}

run_subsystems() {
  run_block gbp_pe_compute_subsystem "PHYSICAL_FMA_LANES_P=9"
  run_block gbp_pe_fetch_subsystem ""
  run_block gbp_pe_control_subsystem \
    "EXPLICIT_START_ONLY=1 READ_LOCAL_STATE_STREAM=0"
  run_block gbp_pe_memory_subsystem "NUM_CLIENTS=9"

  test -f "$COMPUTE_DDC"
  test -f "$FETCH_DDC"
  test -f "$CONTROL_DDC"
  test -f "$MEMORY_DDC"
  echo "==> All subsystem DDCs are ready."
}

require_subsystem_ddcs() {
  local ddc
  for ddc in "$COMPUTE_DDC" "$FETCH_DDC" "$CONTROL_DDC" "$MEMORY_DDC"; do
    if [[ ! -f "$ddc" ]]; then
      echo "ERROR: subsystem DDC is missing: $ddc" >&2
      echo "Run '$0 subsystems' first." >&2
      exit 1
    fi
  done
}

run_pe() {
  require_subsystem_ddcs
  echo "==> compile_ultra PE integration around mapped subsystems"
  env \
    GBP_DC_SOURCE_TCL=gbp_pe_sources.tcl \
    TOP_MODULE=gbp_pe \
    TOP_PARAMS="$PE_PARAMS" \
    DC_RUN_TAG="$RUN_TAG" \
    DC_RUN_UNIQUIFY=0 \
    BOTTOM_UP_DDCS="$COMPUTE_DDC $FETCH_DDC $CONTROL_DDC $MEMORY_DDC" \
    BOTTOM_UP_BLOCK_PATTERNS="gbp_pe_compute_subsystem* gbp_pe_fetch_subsystem* gbp_pe_control_subsystem* gbp_pe_memory_subsystem*" \
    COMPILE_TOP_ONLY=1 \
    INPUT_DELAY_FRACTION=0.30 \
    OUTPUT_DELAY_FRACTION=0.70 \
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

  echo "==> compile_ultra complete 4x4 top around mapped PE"
  env \
    GBP_DC_SOURCE_TCL=gbp_mesh_4x4_sources.tcl \
    TOP_MODULE=ba_mesh_4x4_region_top \
    TOP_PARAMS= \
    DC_RUN_TAG="$RUN_TAG" \
    DC_RUN_UNIQUIFY=0 \
    BOTTOM_UP_DDCS="$PE_DDC" \
    BOTTOM_UP_BLOCK_PATTERNS="gbp_pe_x_cord_width_p6_y_cord_width_p5_*physical_fma_lanes_p9*" \
    COMPILE_TOP_ONLY=1 \
    INPUT_DELAY_FRACTION=0.30 \
    OUTPUT_DELAY_FRACTION=0.70 \
    "$SCRIPT_DIR/run_gbp_pe_dc.sh"
}

case "$STAGE" in
  compute)
    run_block gbp_pe_compute_subsystem "PHYSICAL_FMA_LANES_P=9"
    ;;
  fetch)
    run_block gbp_pe_fetch_subsystem ""
    ;;
  control)
    run_block gbp_pe_control_subsystem \
      "EXPLICIT_START_ONLY=1 READ_LOCAL_STATE_STREAM=0"
    ;;
  memory)
    run_block gbp_pe_memory_subsystem "NUM_CLIENTS=9"
    ;;
  subsystems)
    run_subsystems
    ;;
  pe)
    run_pe
    ;;
  top)
    run_top
    ;;
  all)
    run_subsystems
    run_pe
    run_top
    ;;
  *)
    echo "Usage: $0 {compute|fetch|control|memory|subsystems|pe|top|all}" >&2
    exit 2
    ;;
esac
