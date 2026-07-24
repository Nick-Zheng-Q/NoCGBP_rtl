# Source list for the complete 4x4 BA mesh synthesis top.
#
# Start with the exact single-PE source list, then append only the NoC mesh
# modules and the existing 16-PE system top required by
# ba_mesh_4x4_region_top.

source [file join $script_dir gbp_pe_sources.tcl]

lappend GBP_PE_RTL_FILES \
  basejump_stl/bsg_misc/bsg_transpose.sv \
  basejump_stl/bsg_misc/bsg_array_concentrate_static.sv \
  basejump_stl/bsg_misc/bsg_concentrate_static.sv \
  basejump_stl/bsg_misc/bsg_unconcentrate_static.sv \
  basejump_stl/bsg_misc/bsg_arb_round_robin.sv \
  basejump_stl/bsg_noc/bsg_mesh_router_decoder_dor.sv \
  basejump_stl/bsg_noc/bsg_mesh_router.sv \
  basejump_stl/bsg_noc/bsg_mesh_router_buffered.sv \
  basejump_stl/bsg_noc/bsg_mesh_stitch.sv \
  basejump_stl/bsg_noc/bsg_barrier.sv \
  v/bsg_ruche_buffer.sv \
  v/bsg_manycore_mesh_node.sv \
  v/bsg_manycore_link_sif_tieoff.sv \
  nocbp_verilator/tops/system/ba_mesh_4x4_region_top.sv
