#!/usr/bin/env bash
set -euo pipefail

# Upload the nocgbp RTL/DC synthesis files to the EDA server.
# Default SSH host uses the local ssh alias: eda
#
# Usage from nocgbp/rtl:
#   ./scripts/sync_to_eda.sh
#
# Optional:
#   REMOTE_ROOT=/path/on/eda/eda_synth_ws DRY_RUN=1 ./scripts/sync_to_eda.sh
#   EDA_HOST=eda EDA_PORT=22 ./scripts/sync_to_eda.sh

EDA_HOST=${EDA_HOST:-eda}
EDA_PORT=${EDA_PORT:-22}
REMOTE_ROOT=${REMOTE_ROOT:-eda_synth_ws}
DRY_RUN=${DRY_RUN:-0}
FULL_SYNC=${FULL_SYNC:-0}

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
RTL_ROOT=$(cd "$SCRIPT_DIR/.." && pwd)
REMOTE_RTL_DIR="$REMOTE_ROOT/nocgbp/rtl"

RSYNC_FLAGS=(
  -az --delete --human-readable --progress
  -e "ssh -p ${EDA_PORT}"
  --rsync-path "mkdir -p '$REMOTE_RTL_DIR' && rsync"
)
if [[ "$DRY_RUN" == "1" ]]; then
  RSYNC_FLAGS+=(--dry-run)
fi

if [[ "$FULL_SYNC" == "1" ]]; then
  echo "==> Full sync nocgbp/rtl to $EDA_HOST:$REMOTE_RTL_DIR"
  rsync "${RSYNC_FLAGS[@]}" \
    --exclude '.git/' \
    --exclude 'nocbp_verilator/build/' \
    --exclude 'software/riscv-tools/riscv-install/' \
    --exclude 'software/riscv-tools/rocket-chip/' \
    --exclude 'syn/dc/work/' \
    --exclude 'syn/dc/reports/' \
    --exclude 'syn/dc/results/' \
    --exclude 'obj_dir*/' \
    --exclude '*.vcd' \
    --exclude '*.vdb/' \
    --exclude '*.log' \
    "$RTL_ROOT/" "$EDA_HOST:$REMOTE_RTL_DIR/"
else
  echo "==> Minimal sync for GBP PE DC synthesis to $EDA_HOST:$REMOTE_RTL_DIR"
  rsync "${RSYNC_FLAGS[@]}" \
    --exclude '/syn/dc/work/' \
    --exclude '/syn/dc/reports/' \
    --exclude '/syn/dc/results/' \
    --exclude '/syn/dc/logs/' \
    --exclude '/syn/sram/*.db' \
    --include '/.BSG_MANYCORE_ROOT' \
    --include '/scripts/' \
    --include '/scripts/sync_to_eda.sh' \
    --include '/scripts/run_gbp_pe_dc.sh' \
    --include '/scripts/run_ba_mesh_4x4_dc.sh' \
    --include '/scripts/run_ba_mesh_4x4_bottom_up_dc.sh' \
    --include '/scripts/run_gbp_subsystem_bottom_up_dc.sh' \
    --include '/scripts/run_critical_modules_basic_dc.sh' \
    --include '/scripts/report_ddc_paths.sh' \
    --include '/syn/' --include '/syn/dc/***' --include '/syn/sram/***' \
    --include '/v/' --include '/v/***' \
    --include '/nocbp_verilator/' \
    --include '/nocbp_verilator/tops/' \
    --include '/nocbp_verilator/tops/system/' \
    --include '/nocbp_verilator/tops/system/ba_mesh_4x4_region_top.sv' \
    --include '/basejump_stl/' \
    --include '/basejump_stl/bsg_dataflow/***' \
    --include '/basejump_stl/bsg_misc/***' \
    --include '/basejump_stl/bsg_mem/***' \
    --include '/basejump_stl/bsg_noc/***' \
    --include '/basejump_stl/bsg_fpu/***' \
    --include '/imports/' --include '/imports/HardFloat/' --include '/imports/HardFloat/source/***' \
    --exclude '*' \
    "$RTL_ROOT/" "$EDA_HOST:$REMOTE_RTL_DIR/"
fi

cat <<MSG

Done.
Remote RTL directory:
  $REMOTE_RTL_DIR

First check on the EDA server:
  ssh $EDA_HOST
  cd $REMOTE_RTL_DIR
  DC_MAX_CORES=8 ./scripts/run_gbp_pe_dc.sh

Run through LSF with 8 requested cores:
  cd $REMOTE_RTL_DIR
  USE_BSUB=1 DC_MAX_CORES=8 ./scripts/run_gbp_pe_dc.sh

Technology compile:
  cd $REMOTE_RTL_DIR
  DO_COMPILE=1 DC_MAX_CORES=8 ./scripts/run_gbp_pe_dc.sh
MSG
