#!/usr/bin/env bash
set -euo pipefail

# Synthesize the complete 4x4 BA mesh:
#   - 16 gbp_pe instances
#   - 4x4 forward/reverse NoC routers
#   - four shared DMA engines
#   - region-transition schedulers
#
# Defaults target SMIC28 at 500 MHz with the 8 KiB SRAM macros enabled.
# Any exported environment variable below can override its default.

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)

export GBP_DC_SOURCE_TCL=${GBP_DC_SOURCE_TCL:-gbp_mesh_4x4_sources.tcl}
export TOP_MODULE=${TOP_MODULE:-ba_mesh_4x4_region_top}
export CLK_PERIOD_NS=${CLK_PERIOD_NS:-2.0}
export PROCESS=${PROCESS:-smic28}
export USE_SRAM8KB=${USE_SRAM8KB:-1}
export DO_COMPILE=${DO_COMPILE:-1}
export DC_MAX_CORES=${DC_MAX_CORES:-16}
export DC_RUN_INCREMENTAL=${DC_RUN_INCREMENTAL:-0}
export DC_RUN_UNIQUIFY=${DC_RUN_UNIQUIFY:-0}
export PREELAB_LEAFS=${PREELAB_LEAFS:-"read_stream_engine write_stream_engine spm_bank gbp_compute_core"}

exec "$SCRIPT_DIR/run_gbp_pe_dc.sh"
