# Source list for the GBP PE Design Compiler run.
# Paths are relative to the nocgbp/rtl repository root.
# Keep package/define files before modules that import or include them.
#
# This list is derived from nocbp_verilator/tests/unit/gbp_pe.f with
# Verilator-only flags removed. It intentionally uses synthesizable RTL only;
# C++ testbench files and Verilator wrappers are not included.

set GBP_PE_INCLUDE_DIRS [list \
  v \
  v/gbp_pe \
  v/gbp_pe/compute/include \
  v/pe \
  basejump_stl \
  basejump_stl/bsg_dataflow \
  basejump_stl/bsg_misc \
  basejump_stl/bsg_mem \
  basejump_stl/bsg_noc \
  basejump_stl/bsg_fpu \
  imports/HardFloat/source \
  imports/HardFloat/source/RISCV \
]

set GBP_PE_RTL_FILES [list \
  basejump_stl/bsg_misc/bsg_defines.sv \
  basejump_stl/bsg_noc/bsg_noc_pkg.sv \
  basejump_stl/bsg_noc/bsg_mesh_router_pkg.sv \
  basejump_stl/bsg_dataflow/bsg_fifo_1r1w_large.sv \
  basejump_stl/bsg_mem/bsg_mem_1rw_sync.sv \
  basejump_stl/bsg_mem/bsg_mem_1rw_sync_synth.sv \
  v/bsg_manycore_pkg.sv \
  v/bsg_manycore_reg_id_decode.sv \
  v/bsg_manycore_endpoint.sv \
  v/bsg_manycore_endpoint_fc.sv \
  v/bsg_manycore_endpoint_standard.sv \
  v/bsg_manycore_eva_to_npa.sv \
  v/gbp_pe/gbp_pkg.sv \
  v/gbp_pe/compute_core/gbp_op_pkg.sv \
  v/gbp_pe/noc_adapter_rx.sv \
  v/gbp_pe/noc_adapter_tx.sv \
  v/gbp_pe/noc_adapter.sv \
  v/gbp_pe/phase_controller.sv \
  v/gbp_pe/node_scheduler.sv \
  v/gbp_pe/metadata_scanner.sv \
  v/gbp_pe/scoreboard_prefetcher.sv \
  v/gbp_pe/pull_client.sv \
  v/gbp_pe/response_collector.sv \
  v/gbp_pe/writeback_controller.sv \
  v/gbp_pe/completed_node_walker.sv \
  v/gbp_pe/agu.sv \
  v/gbp_pe/read_stream_engine.sv \
  v/gbp_pe/write_stream_engine.sv \
  v/gbp_pe/ba_so3_rotation.sv \
  v/gbp_pe/ba_so3_point_jacobian.sv \
  v/gbp_pe/ba_reprojection_jacobian.sv \
  v/gbp_pe/ba_projection.sv \
  v/gbp_pe/ba_relinearize_policy.sv \
  v/gbp_pe/ba_linearization_frontend.sv \
  v/gbp_pe/compute_core/op_decoder.sv \
  v/gbp_pe/compute_core/operand_window.sv \
  v/gbp_pe/compute_core/packed_accumulator.sv \
  v/gbp_pe/compute_core/schur_update_unit.sv \
  v/gbp_pe/compute_core/rhs_builder_for_message.sv \
  v/gbp_pe/compute_core/cavity_builder.sv \
  v/gbp_pe/compute_core/ldlt_solve_core.sv \
  v/gbp_pe/compute_core/gbp_shared_fp_fabric.sv \
  v/gbp_pe/ba_canonical_builder.sv \
  v/gbp_pe/ba_huber_variance.sv \
  v/gbp_pe/compute_core/belief_operand_unpacker.sv \
  v/gbp_pe/compute_core/belief_solve_adapter.sv \
  v/gbp_pe/compute_core/belief_result_builder.sv \
  v/gbp_pe/compute_core/damping_unit.sv \
  v/gbp_pe/compute_core/gbp_compute_core.sv \
  v/gbp_pe/compute_core/writeback_packer.sv \
  v/gbp_pe/compute_core/operand_stream_assembler.sv \
  v/gbp_pe/compute_core/operand_stream_dispatcher.sv \
  v/gbp_pe/compute_core/wb_to_wse_adapter.sv \
  v/gbp_pe/compute_core/compute_unit_wrapper.sv \
  v/gbp_pe/pull_server.sv \
  v/gbp_pe/reverse_index_lookup.sv \
  v/gbp_pe/ba_reverse_index_lookup.sv \
  v/gbp_pe/spm_arbiter.sv \
  v/gbp_pe/spm_bank.sv \
  v/gbp_pe/dma_engine.sv \
  v/gbp_pe/region_transition_dma_scheduler.sv \
  v/gbp_pe/global_scheduler_dma_v0.sv \
  v/gbp_pe/global_region_controller_v0.sv \
  v/gbp_pe/global_region_descriptor_walker_v0.sv \
  v/gbp_pe/global_region_descriptor_reader_v0.sv \
  v/gbp_pe/global_region_read_arbiter_v0.sv \
  v/gbp_pe/global_region_run_list_controller_v0.sv \
  v/gbp_pe/global_region_scheduler_v0.sv \
  v/gbp_pe/gbp_pe_control_subsystem.sv \
  v/gbp_pe/gbp_pe_compute_subsystem.sv \
  v/gbp_pe/gbp_pe_memory_subsystem.sv \
  v/gbp_pe/gbp_pe_fetch_subsystem.sv \
  v/gbp_pe/gbp_pe.sv \
  basejump_stl/bsg_misc/bsg_counter_up_down.sv \
  basejump_stl/bsg_misc/bsg_dff_reset_en.sv \
  basejump_stl/bsg_misc/bsg_dff_en.sv \
  basejump_stl/bsg_misc/bsg_dff_reset.sv \
  basejump_stl/bsg_misc/bsg_dff.sv \
  basejump_stl/bsg_misc/bsg_decode_with_v.sv \
  basejump_stl/bsg_misc/bsg_buf.sv \
  basejump_stl/bsg_misc/bsg_circular_ptr.sv \
  basejump_stl/bsg_dataflow/bsg_fifo_tracker.sv \
  basejump_stl/bsg_dataflow/bsg_fifo_1r1w_small.sv \
  basejump_stl/bsg_dataflow/bsg_fifo_1r1w_small_unhardened.sv \
  basejump_stl/bsg_dataflow/bsg_two_fifo.sv \
  basejump_stl/bsg_mem/bsg_mem_1r1w.sv \
  basejump_stl/bsg_mem/bsg_mem_1r1w_synth.sv \
  basejump_stl/bsg_fpu/bsg_fpu_add_sub.sv \
  basejump_stl/bsg_fpu/bsg_fpu_mul.sv \
  basejump_stl/bsg_fpu/bsg_fpu_preprocess.sv \
  basejump_stl/bsg_fpu/bsg_fpu_sticky.sv \
  basejump_stl/bsg_fpu/bsg_fpu_clz.sv \
  basejump_stl/bsg_misc/bsg_less_than.sv \
  basejump_stl/bsg_misc/bsg_reduce.sv \
  basejump_stl/bsg_misc/bsg_mul_synth.sv \
  basejump_stl/bsg_misc/bsg_priority_encode.sv \
  basejump_stl/bsg_misc/bsg_priority_encode_one_hot_out.sv \
  basejump_stl/bsg_misc/bsg_encode_one_hot.sv \
  basejump_stl/bsg_misc/bsg_scan.sv \
  basejump_stl/bsg_misc/bsg_counting_leading_zeros.sv \
  basejump_stl/bsg_misc/bsg_dff_chain.sv \
  basejump_stl/bsg_misc/bsg_mul_add_unsigned.sv \
  basejump_stl/bsg_misc/bsg_mux_one_hot.sv \
  imports/HardFloat/source/HardFloat_primitives.v \
  imports/HardFloat/source/HardFloat_rawFN.v \
  imports/HardFloat/source/isSigNaNRecFN.v \
  imports/HardFloat/source/fNToRecFN.v \
  imports/HardFloat/source/recFNToFN.v \
  imports/HardFloat/source/mulAddRecFN.v \
  imports/HardFloat/source/divSqrtRecFN_small.v \
  imports/HardFloat/source/divSqrtRecFN_medium.v \
  imports/HardFloat/source/divSqrtRecFN.v \
  imports/HardFloat/source/divSqrtFN.v \
]
