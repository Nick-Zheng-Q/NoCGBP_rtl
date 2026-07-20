`include "bsg_manycore_defines.svh"

module mesh_2x2_gbp_system_top (
    input  logic clk
  , input  logic rst_n

  // System-level start/status.  The start port only supplies a node id;
  // each PE reads metadata, adjacency, operands, and writeback addresses from SPM.
  , input  logic [3:0] sys_start_valid_i
  , output logic [3:0] sys_start_ready_o
  , input  logic [gbp_pkg::NODE_ID_W-1:0] sys_start_node_id_pe0_i
  , input  logic [gbp_pkg::NODE_ID_W-1:0] sys_start_node_id_pe1_i
  , input  logic [gbp_pkg::NODE_ID_W-1:0] sys_start_node_id_pe2_i
  , input  logic [gbp_pkg::NODE_ID_W-1:0] sys_start_node_id_pe3_i
  , input  logic [3:0] sys_start_is_factor_i
  , input  logic [3:0] sys_range_start_valid_i
  , output logic [3:0] sys_range_start_ready_o
  , input  logic [gbp_pkg::NODE_ID_W-1:0] sys_range_start_base_node_id_pe0_i
  , input  logic [gbp_pkg::NODE_ID_W-1:0] sys_range_start_base_node_id_pe1_i
  , input  logic [gbp_pkg::NODE_ID_W-1:0] sys_range_start_base_node_id_pe2_i
  , input  logic [gbp_pkg::NODE_ID_W-1:0] sys_range_start_base_node_id_pe3_i
  , input  logic [15:0] sys_range_start_count_pe0_i
  , input  logic [15:0] sys_range_start_count_pe1_i
  , input  logic [15:0] sys_range_start_count_pe2_i
  , input  logic [15:0] sys_range_start_count_pe3_i
  , input  logic [3:0] sys_range_start_is_factor_i
  , output logic [3:0] sys_range_seed_busy_o
  , output logic [3:0] sys_range_seed_done_o
  , input  logic [3:0] sys_bitmap_wr_valid_i
  , output logic [3:0] sys_bitmap_wr_ready_o
  , input  logic [3:0] sys_bitmap_wr_is_factor_i
  , input  logic [3:0] sys_bitmap_wr_next_i
  , input  logic [7:0] sys_bitmap_wr_chunk_idx_pe0_i
  , input  logic [7:0] sys_bitmap_wr_chunk_idx_pe1_i
  , input  logic [7:0] sys_bitmap_wr_chunk_idx_pe2_i
  , input  logic [7:0] sys_bitmap_wr_chunk_idx_pe3_i
  , input  logic [63:0] sys_bitmap_wr_data_pe0_i
  , input  logic [63:0] sys_bitmap_wr_data_pe1_i
  , input  logic [63:0] sys_bitmap_wr_data_pe2_i
  , input  logic [63:0] sys_bitmap_wr_data_pe3_i
  , input  logic [63:0] sys_bitmap_wr_mask_pe0_i
  , input  logic [63:0] sys_bitmap_wr_mask_pe1_i
  , input  logic [63:0] sys_bitmap_wr_mask_pe2_i
  , input  logic [63:0] sys_bitmap_wr_mask_pe3_i
  , input  logic [3:0] sys_region_start_i
  , input  logic [3:0] sys_region_clear_i
  , input  logic [7:0] sys_region_k_local_pe0_i
  , input  logic [7:0] sys_region_k_local_pe1_i
  , input  logic [7:0] sys_region_k_local_pe2_i
  , input  logic [7:0] sys_region_k_local_pe3_i
  , output logic [3:0] sys_region_active_o
  , output logic [3:0] sys_region_factor_done_o
  , output logic [3:0] sys_region_variable_done_o
  , output logic [3:0] sys_region_done_o
  , output logic [3:0] sys_region_quiescent_o
  , output logic [3:0] sys_done_valid_o
  , output logic [gbp_pkg::NODE_ID_W-1:0] sys_done_node_id_pe0_o
  , output logic [gbp_pkg::NODE_ID_W-1:0] sys_done_node_id_pe1_o
  , output logic [gbp_pkg::NODE_ID_W-1:0] sys_done_node_id_pe2_o
  , output logic [gbp_pkg::NODE_ID_W-1:0] sys_done_node_id_pe3_o
  , output logic [3:0] sys_done_is_factor_o

  // Optional RTL DMA descriptor sequencer. When gs_dma_enable_i is 1,
  // descriptors are written into the sequencer and it drives dma_engine.
  // When gs_dma_enable_i is 0, the legacy direct dma_desc_* ports drive dma_engine.
  , input  logic        gs_dma_enable_i
  , input  logic        gs_dma_clear_i
  , input  logic        gs_desc_valid_i
  , output logic        gs_desc_ready_o
  , input  logic        gs_desc_direction_i
  , input  logic [1:0]  gs_desc_pe_id_i
  , input  logic [31:0] gs_desc_dram_addr_i
  , input  logic [gbp_pkg::SPM_ADDR_W-1:0] gs_desc_spm_addr_i
  , input  logic [15:0] gs_desc_length_words_i
  , input  logic [7:0]  gs_desc_tag_i
  , input  logic        gs_start_valid_i
  , output logic        gs_start_ready_o
  , input  logic        gs_start_direction_i
  , output logic        gs_busy_o
  , output logic        gs_done_valid_o
  , output logic [15:0] gs_loaded_desc_count_o
  , output logic [15:0] gs_issued_desc_count_o
  , output logic        gs_overflow_o
  , output logic        gs_mismatch_o

  // Optional RTL region controller. When grc_enable_i is 1, the controller
  // drives PE region clear/start and bitmap writes, and starts the GS DMA
  // sequencer for load/store. The host still preloads GS DMA descriptors and
  // bitmap chunks.
  , input  logic        grc_enable_i
  , input  logic        grc_clear_i
  , input  logic        grc_chunk_valid_i
  , output logic        grc_chunk_ready_o
  , input  logic        grc_chunk_is_factor_i
  , input  logic [1:0]  grc_chunk_pe_i
  , input  logic [7:0]  grc_chunk_idx_i
  , input  logic [63:0] grc_chunk_data_i
  , input  logic [63:0] grc_chunk_mask_i
  , input  logic        grc_start_valid_i
  , output logic        grc_start_ready_o
  , input  logic [3:0]  grc_start_pe_mask_i
  , input  logic [7:0]  grc_start_k_local_i
  , input  logic        grc_start_do_dma_load_i
  , input  logic        grc_start_do_dma_store_i
  , output logic        grc_busy_o
  , output logic        grc_done_valid_o
  , output logic        grc_overflow_o
  , output logic        grc_dma_error_o

  // Optional RTL region descriptor walker. When grdw_enable_i is 1, the
  // walker fills the GS DMA descriptor table and region-controller bitmap
  // table, then starts the region controller.
  , input  logic        grdw_enable_i
  , input  logic        grdw_clear_i
  , input  logic        grdw_entry_valid_i
  , output logic        grdw_entry_ready_o
  , input  logic [1:0]  grdw_entry_kind_i
  , input  logic [1:0]  grdw_entry_pe_i
  , input  logic [31:0] grdw_entry_dram_addr_i
  , input  logic [gbp_pkg::SPM_ADDR_W-1:0] grdw_entry_spm_addr_i
  , input  logic [15:0] grdw_entry_length_words_i
  , input  logic [7:0]  grdw_entry_tag_i
  , input  logic [7:0]  grdw_entry_chunk_idx_i
  , input  logic [63:0] grdw_entry_chunk_data_i
  , input  logic [63:0] grdw_entry_chunk_mask_i
  , input  logic        grdw_start_valid_i
  , output logic        grdw_start_ready_o
  , input  logic [3:0]  grdw_start_pe_mask_i
  , input  logic [7:0]  grdw_start_k_local_i
  , output logic        grdw_busy_o
  , output logic        grdw_done_valid_o
  , output logic        grdw_overflow_o
  , output logic        grdw_region_error_o
  , output logic [15:0] grdw_loaded_entry_count_o

  // Optional RTL DRAM descriptor reader. When grdr_enable_i is 1, it reads a
  // flat descriptor table from the shared AXI read channel, writes decoded
  // entries into the descriptor walker, and starts the walker.
  , input  logic        grdr_enable_i
  , input  logic        grdr_clear_i
  , input  logic        grdr_start_valid_i
  , output logic        grdr_start_ready_o
  , input  logic        grdr_use_header_i
  , input  logic [31:0] grdr_desc_base_addr_i
  , input  logic [15:0] grdr_desc_count_i
  , input  logic [3:0]  grdr_start_pe_mask_i
  , input  logic [7:0]  grdr_start_k_local_i
  , output logic        grdr_busy_o
  , output logic        grdr_done_valid_o
  , output logic        grdr_overflow_o
  , output logic        grdr_walker_error_o
  , output logic [15:0] grdr_issued_entry_count_o

  // Optional RTL run-list controller. When grrl_enable_i is 1, the host writes
  // one DRAM run-header address per region and starts this controller once. The
  // controller starts the descriptor reader once per region.
  , input  logic        grrl_enable_i
  , input  logic        grrl_clear_i
  , input  logic        grrl_region_valid_i
  , output logic        grrl_region_ready_o
  , input  logic [31:0] grrl_region_header_addr_i
  , input  logic        grrl_start_valid_i
  , output logic        grrl_start_ready_o
  , input  logic [15:0] grrl_start_region_count_i
  , output logic        grrl_busy_o
  , output logic        grrl_done_valid_o
  , output logic        grrl_overflow_o
  , output logic        grrl_reader_error_o
  , output logic [15:0] grrl_loaded_region_count_o
  , output logic [15:0] grrl_issued_region_count_o
  , output logic        grrl_reader_overflow_seen_o
  , output logic        grrl_walker_error_seen_o
  , output logic [15:0] grrl_error_region_index_o

  // Shared 4PE DMA descriptor and AXI BFM interface.
  , input  logic        dma_desc_valid_i
  , output logic        dma_desc_ready_o
  , input  logic        dma_desc_direction_i
  , input  logic [1:0]  dma_desc_pe_id_i
  , input  logic [31:0] dma_desc_dram_addr_i
  , input  logic [gbp_pkg::SPM_ADDR_W-1:0] dma_desc_spm_addr_i
  , input  logic [15:0] dma_desc_length_words_i
  , input  logic [7:0]  dma_desc_tag_i
  , output logic        dma_busy_o
  , output logic        dma_done_valid_o
  , output logic [7:0]  dma_done_tag_o
  , output logic [1:0]  dma_done_pe_id_o
  , output logic        dma_error_o
  , output logic [31:0] dma_axi_araddr_o
  , output logic [7:0]  dma_axi_arlen_o
  , output logic [2:0]  dma_axi_arsize_o
  , output logic        dma_axi_arvalid_o
  , input  logic        dma_axi_arready_i
  , input  logic [63:0] dma_axi_rdata_i
  , input  logic        dma_axi_rvalid_i
  , output logic        dma_axi_rready_o
  , input  logic        dma_axi_rlast_i
  , output logic [31:0] dma_axi_awaddr_o
  , output logic [7:0]  dma_axi_awlen_o
  , output logic [2:0]  dma_axi_awsize_o
  , output logic        dma_axi_awvalid_o
  , input  logic        dma_axi_awready_i
  , output logic [63:0] dma_axi_wdata_o
  , output logic [7:0]  dma_axi_wstrb_o
  , output logic        dma_axi_wlast_o
  , output logic        dma_axi_wvalid_o
  , input  logic        dma_axi_wready_i
  , input  logic        dma_axi_bvalid_i
  , output logic        dma_axi_bready_o

  // NoC link observation (one per PE)
  , output logic [link_sif_width_lp-1:0] pe0_link_sif_o
  , output logic [link_sif_width_lp-1:0] pe1_link_sif_o
  , output logic [link_sif_width_lp-1:0] pe2_link_sif_o
  , output logic [link_sif_width_lp-1:0] pe3_link_sif_o
  , output logic [3:0] pe_router_ready_o

  // System debug observation.  These are passive event-level probes; the
  // system test still drives only SPM contents and start commands.
  , output logic [3:0] dbg_tx_fetch_req_valid_o
  , output logic [3:0] dbg_tx_fetch_req_ready_o
  , output logic [3:0][1:0] dbg_tx_fetch_req_store_idx_o
  , output logic [11:0] dbg_pull_client_state_o
  , output logic [3:0] dbg_rx_fetch_req_valid_o
  , output logic [3:0] dbg_rx_fetch_req_ready_o
  , output logic [3:0] dbg_tx_fetch_resp_valid_o
  , output logic [3:0] dbg_tx_fetch_resp_ready_o
  , output logic [3:0] dbg_tx_fetch_resp_data_valid_o
  , output logic [3:0] dbg_tx_fetch_resp_last_o
  , output logic [3:0] dbg_rx_fetch_resp_valid_o
  , output logic [3:0] dbg_rx_fetch_resp_data_valid_o
  , output logic [3:0] dbg_rx_fetch_resp_done_valid_o
  , output logic [3:0] dbg_fetch_spm_wr_valid_o
  , output logic [15:0] dbg_pe0_fetch_spm_wr_addr_o
  , output logic [15:0] dbg_pe1_fetch_spm_wr_addr_o
  , output logic [63:0] dbg_pe0_fetch_spm_wr_data_o
  , output logic [63:0] dbg_pe1_fetch_spm_wr_data_o
  , output logic [3:0] dbg_noc_in_v_o
  , output logic [3:0] dbg_noc_in_we_o
  , output logic [3:0] dbg_noc_in_yumi_o
  , output logic [15:0] dbg_pe0_noc_in_addr_o
  , output logic [15:0] dbg_pe1_noc_in_addr_o
  , output logic [31:0] dbg_pe0_noc_in_data_o
  , output logic [31:0] dbg_pe1_noc_in_data_o
  , output logic [3:0] dbg_noc_out_v_o
  , output logic [3:0] dbg_noc_out_ready_o
  , output logic [15:0] dbg_pe0_noc_out_addr_o
  , output logic [15:0] dbg_pe1_noc_out_addr_o
  , output logic [31:0] dbg_pe0_noc_out_data_o
  , output logic [31:0] dbg_pe1_noc_out_data_o
  , output logic [3:0] dbg_comp_cmd_valid_o
  , output logic [3:0] dbg_comp_cmd_ready_o
  , output logic [3:0] dbg_comp_rd_valid_o
  , output logic [3:0] dbg_comp_rd_ready_o
  , output logic [15:0] dbg_pe0_comp_rd_addr_o
  , output logic [15:0] dbg_pe1_comp_rd_addr_o
  , output logic [15:0] dbg_pe0_comp_rd_issued_addr_o
  , output logic [15:0] dbg_pe1_comp_rd_issued_addr_o
  , output logic [63:0] dbg_pe0_comp_rd_data_o
  , output logic [63:0] dbg_pe1_comp_rd_data_o
  , output logic [3:0] dbg_ctrl_ms_adj_valid_o
  , output logic [3:0] dbg_ctrl_ms_adj_ready_o
  , output logic [3:0] dbg_ctrl_ms_adj_is_local_o
  , output logic [3:0][gbp_pkg::NODE_ID_W-1:0] dbg_ctrl_ms_adj_neighbor_id_o
  , output logic [3:0][gbp_pkg::X_CORD_W-1:0] dbg_ctrl_ms_adj_neighbor_x_o
  , output logic [3:0][gbp_pkg::Y_CORD_W-1:0] dbg_ctrl_ms_adj_neighbor_y_o
  , output logic [3:0][gbp_pkg::ADJ_COUNT_W-1:0] dbg_ctrl_ms_adj_edge_idx_o
  , output logic [3:0][gbp_pkg::SPM_ADDR_W-1:0] dbg_ctrl_spm_rd_addr_o
);

  import bsg_manycore_pkg::*;
  import bsg_noc_pkg::*;
  import gbp_pkg::*;

  localparam int x_cord_width_p = gbp_pkg::X_CORD_W;
  localparam int y_cord_width_p = gbp_pkg::Y_CORD_W;
  localparam int data_width_p   = 32;
  localparam int addr_width_p   = 16;
  localparam int dmem_size_p    = 1024;
  localparam int debug_p        = 0;
  localparam int num_tiles_x_p  = 2;
  localparam int num_tiles_y_p  = 2;
  localparam int pod_x_cord_width_p = 1;
  localparam int pod_y_cord_width_p = 1;
  localparam int fwd_fifo_els_p = 4;
  localparam int rev_fifo_els_p = 4;
  localparam int barrier_dirs_p = 4;
  localparam int ipoly_hashing_p = 0;

  localparam int x_subcord_width_lp = (num_tiles_x_p <= 1) ? 1 : $clog2(num_tiles_x_p);
  localparam int y_subcord_width_lp = (num_tiles_y_p <= 1) ? 1 : $clog2(num_tiles_y_p);
  localparam int link_sif_width_lp =
    `bsg_manycore_link_sif_width(addr_width_p, data_width_p, x_cord_width_p, y_cord_width_p);
  localparam int barrier_lg_dirs_lp = $clog2(barrier_dirs_p + 1);

  `declare_bsg_manycore_link_sif_s(addr_width_p, data_width_p, x_cord_width_p, y_cord_width_p);
  `declare_bsg_manycore_packet_s(addr_width_p, data_width_p, x_cord_width_p, y_cord_width_p);

  logic reset_i;
  assign reset_i = ~rst_n;

  bsg_manycore_link_sif_s [1:0][1:0] pe_link_li, pe_link_lo;
  logic [1:0][1:0] pe_barrier_data_i, pe_barrier_data_o;
  logic [1:0][1:0][barrier_dirs_p-1:0] pe_barrier_src_r_o;
  logic [1:0][1:0][barrier_lg_dirs_lp-1:0] pe_barrier_dest_r_o;
  assign pe_barrier_data_i = '0;

  logic [3:0][gbp_pkg::NODE_ID_W-1:0] sys_start_node_id_i;
  logic [3:0][gbp_pkg::NODE_ID_W-1:0] sys_range_start_base_node_id_i;
  logic [3:0][15:0] sys_range_start_count_i;
  logic [3:0][7:0] sys_bitmap_wr_chunk_idx_i;
  logic [3:0][63:0] sys_bitmap_wr_data_i;
  logic [3:0][63:0] sys_bitmap_wr_mask_i;
  logic [3:0][7:0] sys_region_k_local_i;
  logic [3:0] sys_bitmap_wr_valid_mux;
  logic [3:0] sys_bitmap_wr_is_factor_mux;
  logic [3:0] sys_bitmap_wr_next_mux;
  logic [3:0][7:0] sys_bitmap_wr_chunk_idx_mux;
  logic [3:0][63:0] sys_bitmap_wr_data_mux;
  logic [3:0][63:0] sys_bitmap_wr_mask_mux;
  logic [3:0] sys_region_start_mux;
  logic [3:0] sys_region_clear_mux;
  logic [3:0][7:0] sys_region_k_local_mux;
  logic [3:0][gbp_pkg::NODE_ID_W-1:0] sys_done_node_id_o;

  logic [3:0] dma_spm_rd_valid;
  logic [3:0] dma_spm_rd_ready;
  logic [3:0][gbp_pkg::SPM_ADDR_W-1:0] dma_spm_rd_addr;
  logic [3:0][gbp_pkg::BEAT_BITS-1:0] dma_spm_rd_data;
  logic [3:0] dma_spm_wr_valid;
  logic [3:0] dma_spm_wr_ready;
  logic [3:0][gbp_pkg::SPM_ADDR_W-1:0] dma_spm_wr_addr;
  logic [3:0][gbp_pkg::BEAT_BITS-1:0] dma_spm_wr_data;
  logic [3:0][gbp_pkg::WSTRB_W-1:0] dma_spm_wr_wstrb;

  logic        gs_dma_desc_valid;
  logic        gs_dma_desc_ready;
  logic        gs_dma_desc_direction;
  logic [1:0]  gs_dma_desc_pe_id;
  logic [31:0] gs_dma_desc_dram_addr;
  logic [gbp_pkg::SPM_ADDR_W-1:0] gs_dma_desc_spm_addr;
  logic [15:0] gs_dma_desc_length_words;
  logic [7:0]  gs_dma_desc_tag;
  logic        gs_start_ready_int;
  logic        grc_gs_start_valid;
  logic        grc_gs_start_direction;
  logic [3:0] grc_bitmap_wr_valid;
  logic [3:0] grc_bitmap_wr_is_factor;
  logic [3:0] grc_bitmap_wr_next;
  logic [3:0][7:0] grc_bitmap_wr_chunk_idx;
  logic [3:0][63:0] grc_bitmap_wr_data;
  logic [3:0][63:0] grc_bitmap_wr_mask;
  logic [3:0] grc_region_clear;
  logic [3:0] grc_region_start;
  logic [3:0][7:0] grc_region_k_local;
  logic        region_controller_enable;

  logic        gs_desc_ready_int;
  logic        gs_dma_clear_mux;
  logic        gs_desc_valid_mux;
  logic        gs_desc_direction_mux;
  logic [1:0]  gs_desc_pe_id_mux;
  logic [31:0] gs_desc_dram_addr_mux;
  logic [gbp_pkg::SPM_ADDR_W-1:0] gs_desc_spm_addr_mux;
  logic [15:0] gs_desc_length_words_mux;
  logic [7:0]  gs_desc_tag_mux;

  logic        grc_clear_mux;
  logic        grc_chunk_valid_mux;
  logic        grc_chunk_ready_int;
  logic        grc_chunk_is_factor_mux;
  logic [1:0]  grc_chunk_pe_mux;
  logic [7:0]  grc_chunk_idx_mux;
  logic [63:0] grc_chunk_data_mux;
  logic [63:0] grc_chunk_mask_mux;
  logic        grc_start_valid_mux;
  logic        grc_start_ready_int;
  logic [3:0]  grc_start_pe_mask_mux;
  logic [7:0]  grc_start_k_local_mux;
  logic        grc_start_do_dma_load_mux;
  logic        grc_start_do_dma_store_mux;

  logic        grdw_gs_dma_clear;
  logic        grdw_gs_desc_valid;
  logic        grdw_gs_desc_direction;
  logic [1:0]  grdw_gs_desc_pe_id;
  logic [31:0] grdw_gs_desc_dram_addr;
  logic [gbp_pkg::SPM_ADDR_W-1:0] grdw_gs_desc_spm_addr;
  logic [15:0] grdw_gs_desc_length_words;
  logic [7:0]  grdw_gs_desc_tag;
  logic        grdw_grc_clear;
  logic        grdw_grc_chunk_valid;
  logic        grdw_grc_chunk_is_factor;
  logic [1:0]  grdw_grc_chunk_pe;
  logic [7:0]  grdw_grc_chunk_idx;
  logic [63:0] grdw_grc_chunk_data;
  logic [63:0] grdw_grc_chunk_mask;
  logic        grdw_grc_start_valid;
  logic [3:0]  grdw_grc_start_pe_mask;
  logic [7:0]  grdw_grc_start_k_local;
  logic        grdw_grc_start_do_dma_load;
  logic        grdw_grc_start_do_dma_store;
  logic        descriptor_walker_enable;

  logic        grdr_entry_valid;
  logic        grdr_entry_ready;
  logic [1:0]  grdr_entry_kind;
  logic [1:0]  grdr_entry_pe;
  logic [31:0] grdr_entry_dram_addr;
  logic [gbp_pkg::SPM_ADDR_W-1:0] grdr_entry_spm_addr;
  logic [15:0] grdr_entry_length_words;
  logic [7:0]  grdr_entry_tag;
  logic [7:0]  grdr_entry_chunk_idx;
  logic [63:0] grdr_entry_chunk_data;
  logic [63:0] grdr_entry_chunk_mask;
  logic        grdr_walker_start_valid;
  logic        grdr_walker_start_ready;
  logic [3:0]  grdr_walker_start_pe_mask;
  logic [7:0]  grdr_walker_start_k_local;

  logic        grrl_grdr_clear;
  logic        grrl_grdr_start_valid;
  logic        grrl_grdr_start_ready;
  logic        grrl_grdr_use_header;
  logic [31:0] grrl_grdr_desc_base_addr;
  logic [15:0] grrl_grdr_desc_count;
  logic [3:0]  grrl_grdr_start_pe_mask;
  logic [7:0]  grrl_grdr_start_k_local;
  logic        descriptor_reader_enable;
  logic        grrl_region_ready_int;
  logic        grrl_start_ready_int;
  logic        grrl_busy_int;
  logic        grrl_done_valid_int;
  logic        grrl_overflow_int;
  logic        grrl_reader_error_int;
  logic [15:0] grrl_loaded_region_count_int;
  logic [15:0] grrl_issued_region_count_int;
  logic        grrl_reader_overflow_seen_int;
  logic        grrl_walker_error_seen_int;
  logic [15:0] grrl_error_region_index_int;

  logic [31:0] reader_axi_araddr;
  logic        reader_axi_arvalid;
  logic        reader_axi_arready;
  logic [63:0] reader_axi_rdata;
  logic        reader_axi_rvalid;
  logic        reader_axi_rready;

  logic [31:0] dma_axi_araddr_int;
  logic [7:0]  dma_axi_arlen_int;
  logic [2:0]  dma_axi_arsize_int;
  logic        dma_axi_arvalid_int;
  logic        dma_axi_arready_int;
  logic [63:0] dma_axi_rdata_int;
  logic        dma_axi_rvalid_int;
  logic        dma_axi_rready_int;
  logic        dma_axi_rlast_int;

  logic        dma_desc_valid_mux;
  logic        dma_desc_direction_mux;
  logic [1:0]  dma_desc_pe_id_mux;
  logic [31:0] dma_desc_dram_addr_mux;
  logic [gbp_pkg::SPM_ADDR_W-1:0] dma_desc_spm_addr_mux;
  logic [15:0] dma_desc_length_words_mux;
  logic [7:0]  dma_desc_tag_mux;
  logic        dma_desc_ready_o_int;

  assign sys_start_node_id_i[0] = sys_start_node_id_pe0_i;
  assign sys_start_node_id_i[1] = sys_start_node_id_pe1_i;
  assign sys_start_node_id_i[2] = sys_start_node_id_pe2_i;
  assign sys_start_node_id_i[3] = sys_start_node_id_pe3_i;
  assign sys_range_start_base_node_id_i[0] = sys_range_start_base_node_id_pe0_i;
  assign sys_range_start_base_node_id_i[1] = sys_range_start_base_node_id_pe1_i;
  assign sys_range_start_base_node_id_i[2] = sys_range_start_base_node_id_pe2_i;
  assign sys_range_start_base_node_id_i[3] = sys_range_start_base_node_id_pe3_i;
  assign sys_range_start_count_i[0] = sys_range_start_count_pe0_i;
  assign sys_range_start_count_i[1] = sys_range_start_count_pe1_i;
  assign sys_range_start_count_i[2] = sys_range_start_count_pe2_i;
  assign sys_range_start_count_i[3] = sys_range_start_count_pe3_i;
  assign sys_bitmap_wr_chunk_idx_i[0] = sys_bitmap_wr_chunk_idx_pe0_i;
  assign sys_bitmap_wr_chunk_idx_i[1] = sys_bitmap_wr_chunk_idx_pe1_i;
  assign sys_bitmap_wr_chunk_idx_i[2] = sys_bitmap_wr_chunk_idx_pe2_i;
  assign sys_bitmap_wr_chunk_idx_i[3] = sys_bitmap_wr_chunk_idx_pe3_i;
  assign sys_bitmap_wr_data_i[0] = sys_bitmap_wr_data_pe0_i;
  assign sys_bitmap_wr_data_i[1] = sys_bitmap_wr_data_pe1_i;
  assign sys_bitmap_wr_data_i[2] = sys_bitmap_wr_data_pe2_i;
  assign sys_bitmap_wr_data_i[3] = sys_bitmap_wr_data_pe3_i;
  assign sys_bitmap_wr_mask_i[0] = sys_bitmap_wr_mask_pe0_i;
  assign sys_bitmap_wr_mask_i[1] = sys_bitmap_wr_mask_pe1_i;
  assign sys_bitmap_wr_mask_i[2] = sys_bitmap_wr_mask_pe2_i;
  assign sys_bitmap_wr_mask_i[3] = sys_bitmap_wr_mask_pe3_i;
  assign sys_region_k_local_i[0] = sys_region_k_local_pe0_i;
  assign sys_region_k_local_i[1] = sys_region_k_local_pe1_i;
  assign sys_region_k_local_i[2] = sys_region_k_local_pe2_i;
  assign sys_region_k_local_i[3] = sys_region_k_local_pe3_i;

  assign descriptor_reader_enable = grdr_enable_i || grrl_enable_i;
  assign descriptor_walker_enable = grdw_enable_i || descriptor_reader_enable;
  assign region_controller_enable = grc_enable_i || descriptor_walker_enable;

  assign sys_bitmap_wr_valid_mux      = region_controller_enable ? grc_bitmap_wr_valid      : sys_bitmap_wr_valid_i;
  assign sys_bitmap_wr_is_factor_mux  = region_controller_enable ? grc_bitmap_wr_is_factor  : sys_bitmap_wr_is_factor_i;
  assign sys_bitmap_wr_next_mux       = region_controller_enable ? grc_bitmap_wr_next       : sys_bitmap_wr_next_i;
  assign sys_bitmap_wr_chunk_idx_mux  = region_controller_enable ? grc_bitmap_wr_chunk_idx  : sys_bitmap_wr_chunk_idx_i;
  assign sys_bitmap_wr_data_mux       = region_controller_enable ? grc_bitmap_wr_data       : sys_bitmap_wr_data_i;
  assign sys_bitmap_wr_mask_mux       = region_controller_enable ? grc_bitmap_wr_mask       : sys_bitmap_wr_mask_i;
  assign sys_region_start_mux         = region_controller_enable ? grc_region_start         : sys_region_start_i;
  assign sys_region_clear_mux         = region_controller_enable ? grc_region_clear         : sys_region_clear_i;
  assign sys_region_k_local_mux       = region_controller_enable ? grc_region_k_local       : sys_region_k_local_i;

  assign gs_dma_clear_mux        = descriptor_walker_enable ? grdw_gs_dma_clear        : gs_dma_clear_i;
  assign gs_desc_valid_mux       = descriptor_walker_enable ? grdw_gs_desc_valid       : gs_desc_valid_i;
  assign gs_desc_direction_mux   = descriptor_walker_enable ? grdw_gs_desc_direction   : gs_desc_direction_i;
  assign gs_desc_pe_id_mux       = descriptor_walker_enable ? grdw_gs_desc_pe_id       : gs_desc_pe_id_i;
  assign gs_desc_dram_addr_mux   = descriptor_walker_enable ? grdw_gs_desc_dram_addr   : gs_desc_dram_addr_i;
  assign gs_desc_spm_addr_mux    = descriptor_walker_enable ? grdw_gs_desc_spm_addr    : gs_desc_spm_addr_i;
  assign gs_desc_length_words_mux= descriptor_walker_enable ? grdw_gs_desc_length_words: gs_desc_length_words_i;
  assign gs_desc_tag_mux         = descriptor_walker_enable ? grdw_gs_desc_tag         : gs_desc_tag_i;
  assign gs_desc_ready_o         = descriptor_walker_enable ? 1'b0 : gs_desc_ready_int;

  assign grc_clear_mux                = descriptor_walker_enable ? grdw_grc_clear                : grc_clear_i;
  assign grc_chunk_valid_mux          = descriptor_walker_enable ? grdw_grc_chunk_valid          : grc_chunk_valid_i;
  assign grc_chunk_is_factor_mux      = descriptor_walker_enable ? grdw_grc_chunk_is_factor      : grc_chunk_is_factor_i;
  assign grc_chunk_pe_mux             = descriptor_walker_enable ? grdw_grc_chunk_pe             : grc_chunk_pe_i;
  assign grc_chunk_idx_mux            = descriptor_walker_enable ? grdw_grc_chunk_idx            : grc_chunk_idx_i;
  assign grc_chunk_data_mux           = descriptor_walker_enable ? grdw_grc_chunk_data           : grc_chunk_data_i;
  assign grc_chunk_mask_mux           = descriptor_walker_enable ? grdw_grc_chunk_mask           : grc_chunk_mask_i;
  assign grc_start_valid_mux          = descriptor_walker_enable ? grdw_grc_start_valid          : grc_start_valid_i;
  assign grc_start_pe_mask_mux        = descriptor_walker_enable ? grdw_grc_start_pe_mask        : grc_start_pe_mask_i;
  assign grc_start_k_local_mux        = descriptor_walker_enable ? grdw_grc_start_k_local        : grc_start_k_local_i;
  assign grc_start_do_dma_load_mux    = descriptor_walker_enable ? grdw_grc_start_do_dma_load    : grc_start_do_dma_load_i;
  assign grc_start_do_dma_store_mux   = descriptor_walker_enable ? grdw_grc_start_do_dma_store   : grc_start_do_dma_store_i;
  assign grc_chunk_ready_o            = descriptor_walker_enable ? 1'b0 : grc_chunk_ready_int;
  assign grc_start_ready_o            = descriptor_walker_enable ? 1'b0 : grc_start_ready_int;

  assign sys_done_node_id_pe0_o = sys_done_node_id_o[0];
  assign sys_done_node_id_pe1_o = sys_done_node_id_o[1];
  assign sys_done_node_id_pe2_o = sys_done_node_id_o[2];
  assign sys_done_node_id_pe3_o = sys_done_node_id_o[3];

  for (genvar r = 0; r < 2; r++) begin : g_pe_r
    for (genvar c = 0; c < 2; c++) begin : g_pe_c
      localparam int pe_idx = r * 2 + c;

      gbp_pe #(
        .x_cord_width_p(x_cord_width_p)
        ,.y_cord_width_p(y_cord_width_p)
        ,.data_width_p(data_width_p)
        ,.addr_width_p(addr_width_p)
        ,.dmem_size_p(dmem_size_p)
        ,.debug_p(debug_p)
        ,.num_tiles_x_p(num_tiles_x_p)
        ,.num_tiles_y_p(num_tiles_y_p)
        ,.pod_x_cord_width_p(pod_x_cord_width_p)
        ,.pod_y_cord_width_p(pod_y_cord_width_p)
        ,.fwd_fifo_els_p(fwd_fifo_els_p)
        ,.rev_fifo_els_p(rev_fifo_els_p)
        ,.barrier_dirs_p(barrier_dirs_p)
        ,.ipoly_hashing_p(ipoly_hashing_p)
        ,.explicit_start_only_p(1)
      ) pe (
        .clk_i(clk)
        ,.reset_i(reset_i)
        ,.link_sif_i(pe_link_li[r][c])
        ,.link_sif_o(pe_link_lo[r][c])
        ,.barrier_data_i(pe_barrier_data_i[r][c])
        ,.barrier_data_o(pe_barrier_data_o[r][c])
        ,.barrier_src_r_o(pe_barrier_src_r_o[r][c])
        ,.barrier_dest_r_o(pe_barrier_dest_r_o[r][c])
        ,.my_x_i(x_subcord_width_lp'(c))
        ,.my_y_i(y_subcord_width_lp'(r))
        ,.pod_x_i(pod_x_cord_width_p'(0))
        ,.pod_y_i(pod_y_cord_width_p'(0))
        ,.sys_start_valid_i(sys_start_valid_i[pe_idx])
        ,.sys_start_ready_o(sys_start_ready_o[pe_idx])
        ,.sys_start_node_id_i(sys_start_node_id_i[pe_idx])
        ,.sys_start_is_factor_i(sys_start_is_factor_i[pe_idx])
        ,.sys_range_start_valid_i(sys_range_start_valid_i[pe_idx])
        ,.sys_range_start_ready_o(sys_range_start_ready_o[pe_idx])
        ,.sys_range_start_base_node_id_i(sys_range_start_base_node_id_i[pe_idx])
        ,.sys_range_start_count_i(sys_range_start_count_i[pe_idx])
        ,.sys_range_start_is_factor_i(sys_range_start_is_factor_i[pe_idx])
        ,.sys_range_seed_busy_o(sys_range_seed_busy_o[pe_idx])
        ,.sys_range_seed_done_o(sys_range_seed_done_o[pe_idx])
        ,.sys_bitmap_wr_valid_i(sys_bitmap_wr_valid_mux[pe_idx])
        ,.sys_bitmap_wr_ready_o(sys_bitmap_wr_ready_o[pe_idx])
        ,.sys_bitmap_wr_is_factor_i(sys_bitmap_wr_is_factor_mux[pe_idx])
        ,.sys_bitmap_wr_next_i(sys_bitmap_wr_next_mux[pe_idx])
        ,.sys_bitmap_wr_chunk_idx_i(sys_bitmap_wr_chunk_idx_mux[pe_idx])
        ,.sys_bitmap_wr_data_i(sys_bitmap_wr_data_mux[pe_idx])
        ,.sys_bitmap_wr_mask_i(sys_bitmap_wr_mask_mux[pe_idx])
        ,.sys_region_start_i(sys_region_start_mux[pe_idx])
        ,.sys_region_clear_i(sys_region_clear_mux[pe_idx])
        ,.sys_region_k_local_i(sys_region_k_local_mux[pe_idx])
        ,.sys_region_active_o(sys_region_active_o[pe_idx])
        ,.sys_region_factor_done_o(sys_region_factor_done_o[pe_idx])
        ,.sys_region_variable_done_o(sys_region_variable_done_o[pe_idx])
        ,.sys_region_done_o(sys_region_done_o[pe_idx])
        ,.sys_region_quiescent_o(sys_region_quiescent_o[pe_idx])
        ,.sys_done_valid_o(sys_done_valid_o[pe_idx])
        ,.sys_done_node_id_o(sys_done_node_id_o[pe_idx])
        ,.sys_done_is_factor_o(sys_done_is_factor_o[pe_idx])
        ,.sys_spm_writes_idle_o()
        ,.dma_spm_rd_valid_i(dma_spm_rd_valid[pe_idx])
        ,.dma_spm_rd_ready_o(dma_spm_rd_ready[pe_idx])
        ,.dma_spm_rd_addr_i(dma_spm_rd_addr[pe_idx])
        ,.dma_spm_rd_data_o(dma_spm_rd_data[pe_idx])
        ,.dma_spm_wr_valid_i(dma_spm_wr_valid[pe_idx])
        ,.dma_spm_wr_ready_o(dma_spm_wr_ready[pe_idx])
        ,.dma_spm_wr_addr_i(dma_spm_wr_addr[pe_idx])
        ,.dma_spm_wr_data_i(dma_spm_wr_data[pe_idx])
        ,.dma_spm_wr_wstrb_i(dma_spm_wr_wstrb[pe_idx])
      );

      assign dbg_tx_fetch_req_valid_o[pe_idx] = pe.tx_fetch_req_valid;
      assign dbg_tx_fetch_req_ready_o[pe_idx] = pe.tx_fetch_req_ready;
      assign dbg_tx_fetch_req_store_idx_o[pe_idx] = pe.tx_fetch_req_store_idx;
      assign dbg_pull_client_state_o[pe_idx*3 +: 3] = pe.u_fetch_subsystem.u_pull_client.state_r;
      assign dbg_rx_fetch_req_valid_o[pe_idx] = pe.rx_fetch_req_valid;
      assign dbg_rx_fetch_req_ready_o[pe_idx] = pe.rx_fetch_req_ready;
      assign dbg_tx_fetch_resp_valid_o[pe_idx] = pe.tx_fetch_resp_valid;
      assign dbg_tx_fetch_resp_ready_o[pe_idx] = pe.tx_fetch_resp_ready;
      assign dbg_tx_fetch_resp_data_valid_o[pe_idx] = pe.tx_fetch_resp_data_valid;
      assign dbg_tx_fetch_resp_last_o[pe_idx] = pe.tx_fetch_resp_last;
      assign dbg_rx_fetch_resp_valid_o[pe_idx] = pe.rx_fetch_resp_valid;
      assign dbg_rx_fetch_resp_data_valid_o[pe_idx] = pe.rx_fetch_resp_data_valid;
      assign dbg_rx_fetch_resp_done_valid_o[pe_idx] = pe.rx_fetch_resp_done_valid;
      assign dbg_fetch_spm_wr_valid_o[pe_idx] = pe.fetch_spm_wr_valid;
      assign dbg_noc_in_v_o[pe_idx] = pe.u_noc_adapter.in_v_lo;
      assign dbg_noc_in_we_o[pe_idx] = pe.u_noc_adapter.in_we_lo;
      assign dbg_noc_in_yumi_o[pe_idx] = pe.u_noc_adapter.in_yumi_li;
      assign dbg_noc_out_v_o[pe_idx] = pe.u_noc_adapter.out_v_li;
      assign dbg_noc_out_ready_o[pe_idx] = pe.u_noc_adapter.out_credit_or_ready_lo;
      assign dbg_comp_cmd_valid_o[pe_idx] = pe.ctrl_cmd_valid;
      assign dbg_comp_cmd_ready_o[pe_idx] = pe.ctrl_cmd_ready;
      assign dbg_comp_rd_valid_o[pe_idx] = pe.comp_spm_rd0_valid;
      assign dbg_comp_rd_ready_o[pe_idx] = pe.comp_spm_rd0_ready;

      assign dbg_ctrl_ms_adj_valid_o[pe_idx] = pe.u_control_subsystem.ms_adj_valid;
      assign dbg_ctrl_ms_adj_ready_o[pe_idx] = pe.u_control_subsystem.ms_adj_ready;
      assign dbg_ctrl_ms_adj_is_local_o[pe_idx] = pe.u_control_subsystem.ms_adj_is_local;
      assign dbg_ctrl_ms_adj_neighbor_id_o[pe_idx] = pe.u_control_subsystem.ms_adj_neighbor_id;
      assign dbg_ctrl_ms_adj_neighbor_x_o[pe_idx] = pe.u_control_subsystem.ms_adj_neighbor_x;
      assign dbg_ctrl_ms_adj_neighbor_y_o[pe_idx] = pe.u_control_subsystem.ms_adj_neighbor_y;
      assign dbg_ctrl_ms_adj_edge_idx_o[pe_idx] = pe.u_control_subsystem.ms_adj_edge_idx;
      assign dbg_ctrl_spm_rd_addr_o[pe_idx] = pe.ctrl_spm_rd_addr;

      bsg_manycore_packet_s dbg_out_packet;
      assign dbg_out_packet = pe.u_noc_adapter.out_packet_li;

      if (pe_idx == 0) begin : g_dbg_pe0
        assign dbg_pe0_noc_in_addr_o = pe.u_noc_adapter.in_addr_lo;
        assign dbg_pe0_noc_in_data_o = pe.u_noc_adapter.in_data_lo;
        assign dbg_pe0_noc_out_addr_o = dbg_out_packet.addr;
        assign dbg_pe0_noc_out_data_o = dbg_out_packet.payload;
        assign dbg_pe0_fetch_spm_wr_addr_o = pe.fetch_spm_wr_addr;
        assign dbg_pe0_fetch_spm_wr_data_o = pe.fetch_spm_wr_data;
        assign dbg_pe0_comp_rd_addr_o = pe.comp_spm_rd0_addr;
        assign dbg_pe0_comp_rd_issued_addr_o = pe.u_compute_subsystem.u_op_asm.u_rse.issued_addr_r;
        assign dbg_pe0_comp_rd_data_o = pe.comp_spm_rd0_data;
      end
      if (pe_idx == 1) begin : g_dbg_pe1
        assign dbg_pe1_noc_in_addr_o = pe.u_noc_adapter.in_addr_lo;
        assign dbg_pe1_noc_in_data_o = pe.u_noc_adapter.in_data_lo;
        assign dbg_pe1_noc_out_addr_o = dbg_out_packet.addr;
        assign dbg_pe1_noc_out_data_o = dbg_out_packet.payload;
        assign dbg_pe1_fetch_spm_wr_addr_o = pe.fetch_spm_wr_addr;
        assign dbg_pe1_fetch_spm_wr_data_o = pe.fetch_spm_wr_data;
        assign dbg_pe1_comp_rd_addr_o = pe.comp_spm_rd0_addr;
        assign dbg_pe1_comp_rd_issued_addr_o = pe.u_compute_subsystem.u_op_asm.u_rse.issued_addr_r;
        assign dbg_pe1_comp_rd_data_o = pe.comp_spm_rd0_data;
      end
    end
  end

  assign pe0_link_sif_o = link_sif_width_lp'(pe_link_lo[0][0]);
  assign pe1_link_sif_o = link_sif_width_lp'(pe_link_lo[0][1]);
  assign pe2_link_sif_o = link_sif_width_lp'(pe_link_lo[1][0]);
  assign pe3_link_sif_o = link_sif_width_lp'(pe_link_lo[1][1]);

  assign pe_router_ready_o[0] = pe_link_li[0][0].fwd.ready_and_rev;
  assign pe_router_ready_o[1] = pe_link_li[0][1].fwd.ready_and_rev;
  assign pe_router_ready_o[2] = pe_link_li[1][0].fwd.ready_and_rev;
  assign pe_router_ready_o[3] = pe_link_li[1][1].fwd.ready_and_rev;

  bsg_manycore_link_sif_s [1:0][1:0][3:0] router_link_li, router_link_lo;

  for (genvar r = 0; r < 2; r++) begin : g_rtr_r
    for (genvar c = 0; c < 2; c++) begin : g_rtr_c
      bsg_manycore_mesh_node #(
        .x_cord_width_p(x_cord_width_p)
        ,.y_cord_width_p(y_cord_width_p)
        ,.data_width_p(data_width_p)
        ,.addr_width_p(addr_width_p)
        ,.dims_p(2)
        ,.stub_p(4'b0000)
        ,.repeater_output_p(4'b0000)
        ,.fwd_use_credits_p({5{1'b0}})
        ,.rev_use_credits_p({5{1'b0}})
        ,.fwd_fifo_els_p('{2,2,2,2,2})
        ,.rev_fifo_els_p('{2,2,2,2,2})
        ,.debug_p(0)
      ) router (
        .clk_i(clk)
        ,.reset_i(reset_i)
        ,.links_sif_i(router_link_li[r][c])
        ,.links_sif_o(router_link_lo[r][c])
        ,.proc_link_sif_i(pe_link_lo[r][c])
        ,.proc_link_sif_o(pe_link_li[r][c])
        ,.global_x_i(x_cord_width_p'(c))
        ,.global_y_i(y_cord_width_p'(r))
      );
    end
  end

  assign router_link_li[0][1][0] = router_link_lo[0][0][1];
  assign router_link_li[0][0][1] = router_link_lo[0][1][0];
  assign router_link_li[1][1][0] = router_link_lo[1][0][1];
  assign router_link_li[1][0][1] = router_link_lo[1][1][0];

  assign router_link_li[1][0][2] = router_link_lo[0][0][3];
  assign router_link_li[0][0][3] = router_link_lo[1][0][2];
  assign router_link_li[1][1][2] = router_link_lo[0][1][3];
  assign router_link_li[0][1][3] = router_link_lo[1][1][2];

  bsg_manycore_link_sif_s [1:0] tie_west_li,  tie_west_lo;
  bsg_manycore_link_sif_s [1:0] tie_east_li,  tie_east_lo;
  bsg_manycore_link_sif_s [1:0] tie_north_li, tie_north_lo;
  bsg_manycore_link_sif_s [1:0] tie_south_li, tie_south_lo;

  assign router_link_li[0][0][0] = tie_west_lo[0];
  assign tie_west_li[0] = router_link_lo[0][0][0];
  assign router_link_li[1][0][0] = tie_west_lo[1];
  assign tie_west_li[1] = router_link_lo[1][0][0];

  assign router_link_li[0][1][1] = tie_east_lo[0];
  assign tie_east_li[0] = router_link_lo[0][1][1];
  assign router_link_li[1][1][1] = tie_east_lo[1];
  assign tie_east_li[1] = router_link_lo[1][1][1];

  for (genvar i = 0; i < 2; i++) begin : g_tieoff
    bsg_manycore_link_sif_tieoff #(
      .addr_width_p(addr_width_p), .data_width_p(data_width_p),
      .x_cord_width_p(x_cord_width_p), .y_cord_width_p(y_cord_width_p)
    ) tie_west (.clk_i(clk), .reset_i(reset_i), .link_sif_i(tie_west_li[i]), .link_sif_o(tie_west_lo[i]));
    bsg_manycore_link_sif_tieoff #(
      .addr_width_p(addr_width_p), .data_width_p(data_width_p),
      .x_cord_width_p(x_cord_width_p), .y_cord_width_p(y_cord_width_p)
    ) tie_east (.clk_i(clk), .reset_i(reset_i), .link_sif_i(tie_east_li[i]), .link_sif_o(tie_east_lo[i]));
    bsg_manycore_link_sif_tieoff #(
      .addr_width_p(addr_width_p), .data_width_p(data_width_p),
      .x_cord_width_p(x_cord_width_p), .y_cord_width_p(y_cord_width_p)
    ) tie_north (.clk_i(clk), .reset_i(reset_i), .link_sif_i(tie_north_li[i]), .link_sif_o(tie_north_lo[i]));
    bsg_manycore_link_sif_tieoff #(
      .addr_width_p(addr_width_p), .data_width_p(data_width_p),
      .x_cord_width_p(x_cord_width_p), .y_cord_width_p(y_cord_width_p)
    ) tie_south (.clk_i(clk), .reset_i(reset_i), .link_sif_i(tie_south_li[i]), .link_sif_o(tie_south_lo[i]));
  end

  global_scheduler_dma_v0 #(
    .NUM_PE(4),
    .SPM_ADDR_W(gbp_pkg::SPM_ADDR_W),
    .AXI_ADDR_W(32),
    .TAG_W(8),
    .MAX_DESC(4096)
  ) u_gs_dma (
    .clk_i(clk),
    .rst_n_i(rst_n),
    .clear_i(gs_dma_clear_mux),
    .host_desc_valid_i(gs_desc_valid_mux),
    .host_desc_ready_o(gs_desc_ready_int),
    .host_desc_direction_i(gs_desc_direction_mux),
    .host_desc_pe_id_i(gs_desc_pe_id_mux),
    .host_desc_dram_addr_i(gs_desc_dram_addr_mux),
    .host_desc_spm_addr_i(gs_desc_spm_addr_mux),
    .host_desc_length_words_i(gs_desc_length_words_mux),
    .host_desc_tag_i(gs_desc_tag_mux),
    .start_valid_i(region_controller_enable ? grc_gs_start_valid : gs_start_valid_i),
    .start_ready_o(gs_start_ready_int),
    .start_direction_i(region_controller_enable ? grc_gs_start_direction : gs_start_direction_i),
    .busy_o(gs_busy_o),
    .done_valid_o(gs_done_valid_o),
    .loaded_desc_count_o(gs_loaded_desc_count_o),
    .issued_desc_count_o(gs_issued_desc_count_o),
    .overflow_o(gs_overflow_o),
    .mismatch_o(gs_mismatch_o),
    .dma_desc_valid_o(gs_dma_desc_valid),
    .dma_desc_ready_i(gs_dma_desc_ready),
    .dma_desc_direction_o(gs_dma_desc_direction),
    .dma_desc_pe_id_o(gs_dma_desc_pe_id),
    .dma_desc_dram_addr_o(gs_dma_desc_dram_addr),
    .dma_desc_spm_addr_o(gs_dma_desc_spm_addr),
    .dma_desc_length_words_o(gs_dma_desc_length_words),
    .dma_desc_tag_o(gs_dma_desc_tag),
    .dma_done_valid_i(dma_done_valid_o),
    .dma_done_tag_i(dma_done_tag_o),
    .dma_done_pe_id_i(dma_done_pe_id_o),
    .dma_error_i(dma_error_o)
  );

  assign gs_start_ready_o = region_controller_enable ? 1'b0 : gs_start_ready_int;

  global_region_descriptor_reader_v0 #(
    .NUM_PE(4),
    .AXI_ADDR_W(32),
    .SPM_ADDR_W(gbp_pkg::SPM_ADDR_W),
    .TAG_W(8),
    .CHUNK_IDX_W(8),
    .K_LOCAL_W(8),
    .COUNT_W(16)
  ) u_region_descriptor_reader (
    .clk_i(clk),
    .rst_n_i(rst_n),
    .clear_i(grdr_clear_i || grrl_clear_i || grrl_grdr_clear),
    .start_valid_i(grrl_enable_i ? grrl_grdr_start_valid : grdr_start_valid_i),
    .start_ready_o(grrl_grdr_start_ready),
    .use_header_i(grrl_enable_i ? grrl_grdr_use_header : grdr_use_header_i),
    .desc_base_addr_i(grrl_enable_i ? grrl_grdr_desc_base_addr : grdr_desc_base_addr_i),
    .desc_count_i(grrl_enable_i ? grrl_grdr_desc_count : grdr_desc_count_i),
    .start_pe_mask_i(grrl_enable_i ? grrl_grdr_start_pe_mask : grdr_start_pe_mask_i),
    .start_k_local_i(grrl_enable_i ? grrl_grdr_start_k_local : grdr_start_k_local_i),
    .busy_o(grdr_busy_o),
    .done_valid_o(grdr_done_valid_o),
    .overflow_o(grdr_overflow_o),
    .walker_error_o(grdr_walker_error_o),
    .issued_entry_count_o(grdr_issued_entry_count_o),
    .axi_araddr_o(reader_axi_araddr),
    .axi_arvalid_o(reader_axi_arvalid),
    .axi_arready_i(reader_axi_arready),
    .axi_rdata_i(reader_axi_rdata),
    .axi_rvalid_i(reader_axi_rvalid),
    .axi_rready_o(reader_axi_rready),
    .walker_entry_valid_o(grdr_entry_valid),
    .walker_entry_ready_i(descriptor_reader_enable ? grdr_entry_ready : 1'b0),
    .walker_entry_kind_o(grdr_entry_kind),
    .walker_entry_pe_o(grdr_entry_pe),
    .walker_entry_dram_addr_o(grdr_entry_dram_addr),
    .walker_entry_spm_addr_o(grdr_entry_spm_addr),
    .walker_entry_length_words_o(grdr_entry_length_words),
    .walker_entry_tag_o(grdr_entry_tag),
    .walker_entry_chunk_idx_o(grdr_entry_chunk_idx),
    .walker_entry_chunk_data_o(grdr_entry_chunk_data),
    .walker_entry_chunk_mask_o(grdr_entry_chunk_mask),
    .walker_start_valid_o(grdr_walker_start_valid),
    .walker_start_ready_i(descriptor_reader_enable ? grdr_walker_start_ready : 1'b0),
    .walker_start_pe_mask_o(grdr_walker_start_pe_mask),
    .walker_start_k_local_o(grdr_walker_start_k_local),
    .walker_done_valid_i(descriptor_reader_enable ? grdw_done_valid_o : 1'b0),
    .walker_overflow_i(grdw_overflow_o),
    .walker_region_error_i(grdw_region_error_o)
  );

  assign grdr_start_ready_o = grrl_enable_i ? 1'b0 : grrl_grdr_start_ready;

  global_region_descriptor_walker_v0 #(
    .NUM_PE(4),
    .MAX_ENTRIES(4096),
    .SPM_ADDR_W(gbp_pkg::SPM_ADDR_W),
    .AXI_ADDR_W(32),
    .TAG_W(8),
    .CHUNK_IDX_W(8),
    .K_LOCAL_W(8)
  ) u_region_descriptor_walker (
    .clk_i(clk),
    .rst_n_i(rst_n),
    .clear_i(grdw_clear_i || grdr_clear_i || grrl_clear_i || grrl_grdr_clear),
    .host_entry_valid_i(descriptor_reader_enable ? grdr_entry_valid : grdw_entry_valid_i),
    .host_entry_ready_o(grdr_entry_ready),
    .host_entry_kind_i(descriptor_reader_enable ? grdr_entry_kind : grdw_entry_kind_i),
    .host_entry_pe_i(descriptor_reader_enable ? grdr_entry_pe : grdw_entry_pe_i),
    .host_entry_dram_addr_i(descriptor_reader_enable ? grdr_entry_dram_addr : grdw_entry_dram_addr_i),
    .host_entry_spm_addr_i(descriptor_reader_enable ? grdr_entry_spm_addr : grdw_entry_spm_addr_i),
    .host_entry_length_words_i(descriptor_reader_enable ? grdr_entry_length_words : grdw_entry_length_words_i),
    .host_entry_tag_i(descriptor_reader_enable ? grdr_entry_tag : grdw_entry_tag_i),
    .host_entry_chunk_idx_i(descriptor_reader_enable ? grdr_entry_chunk_idx : grdw_entry_chunk_idx_i),
    .host_entry_chunk_data_i(descriptor_reader_enable ? grdr_entry_chunk_data : grdw_entry_chunk_data_i),
    .host_entry_chunk_mask_i(descriptor_reader_enable ? grdr_entry_chunk_mask : grdw_entry_chunk_mask_i),
    .start_valid_i(descriptor_reader_enable ? grdr_walker_start_valid : grdw_start_valid_i),
    .start_ready_o(grdr_walker_start_ready),
    .start_pe_mask_i(descriptor_reader_enable ? grdr_walker_start_pe_mask : grdw_start_pe_mask_i),
    .start_k_local_i(descriptor_reader_enable ? grdr_walker_start_k_local : grdw_start_k_local_i),
    .busy_o(grdw_busy_o),
    .done_valid_o(grdw_done_valid_o),
    .overflow_o(grdw_overflow_o),
    .region_error_o(grdw_region_error_o),
    .loaded_entry_count_o(grdw_loaded_entry_count_o),
    .gs_dma_clear_o(grdw_gs_dma_clear),
    .gs_desc_valid_o(grdw_gs_desc_valid),
    .gs_desc_ready_i(descriptor_walker_enable ? gs_desc_ready_int : 1'b0),
    .gs_desc_direction_o(grdw_gs_desc_direction),
    .gs_desc_pe_id_o(grdw_gs_desc_pe_id),
    .gs_desc_dram_addr_o(grdw_gs_desc_dram_addr),
    .gs_desc_spm_addr_o(grdw_gs_desc_spm_addr),
    .gs_desc_length_words_o(grdw_gs_desc_length_words),
    .gs_desc_tag_o(grdw_gs_desc_tag),
    .grc_clear_o(grdw_grc_clear),
    .grc_chunk_valid_o(grdw_grc_chunk_valid),
    .grc_chunk_ready_i(descriptor_walker_enable ? grc_chunk_ready_int : 1'b0),
    .grc_chunk_is_factor_o(grdw_grc_chunk_is_factor),
    .grc_chunk_pe_o(grdw_grc_chunk_pe),
    .grc_chunk_idx_o(grdw_grc_chunk_idx),
    .grc_chunk_data_o(grdw_grc_chunk_data),
    .grc_chunk_mask_o(grdw_grc_chunk_mask),
    .grc_start_valid_o(grdw_grc_start_valid),
    .grc_start_ready_i(descriptor_walker_enable ? grc_start_ready_int : 1'b0),
    .grc_start_pe_mask_o(grdw_grc_start_pe_mask),
    .grc_start_k_local_o(grdw_grc_start_k_local),
    .grc_start_do_dma_load_o(grdw_grc_start_do_dma_load),
    .grc_start_do_dma_store_o(grdw_grc_start_do_dma_store),
    .grc_done_valid_i(descriptor_walker_enable ? grc_done_valid_o : 1'b0),
    .grc_overflow_i(grc_overflow_o),
    .grc_dma_error_i(grc_dma_error_o)
  );

  assign grdw_entry_ready_o = descriptor_reader_enable ? 1'b0 : grdr_entry_ready;
  assign grdw_start_ready_o = descriptor_reader_enable ? 1'b0 : grdr_walker_start_ready;

  assign grrl_region_ready_o = grrl_enable_i ? grrl_region_ready_int : 1'b0;
  assign grrl_start_ready_o = grrl_enable_i ? grrl_start_ready_int : 1'b0;
  assign grrl_busy_o = grrl_enable_i ? grrl_busy_int : 1'b0;
  assign grrl_done_valid_o = grrl_enable_i ? grrl_done_valid_int : 1'b0;
  assign grrl_overflow_o = grrl_enable_i ? grrl_overflow_int : 1'b0;
  assign grrl_reader_error_o = grrl_enable_i ? grrl_reader_error_int : 1'b0;
  assign grrl_loaded_region_count_o = grrl_enable_i ? grrl_loaded_region_count_int : '0;
  assign grrl_issued_region_count_o = grrl_enable_i ? grrl_issued_region_count_int : '0;
  assign grrl_reader_overflow_seen_o = grrl_enable_i ? grrl_reader_overflow_seen_int : 1'b0;
  assign grrl_walker_error_seen_o = grrl_enable_i ? grrl_walker_error_seen_int : 1'b0;
  assign grrl_error_region_index_o = grrl_enable_i ? grrl_error_region_index_int : '0;

  global_region_run_list_controller_v0 #(
    .MAX_REGIONS(1024),
    .REGION_W(16),
    .AXI_ADDR_W(32),
    .NUM_PE(4),
    .K_LOCAL_W(8)
  ) u_region_run_list_controller (
    .clk_i(clk),
    .rst_n_i(rst_n),
    .clear_i(grrl_clear_i),
    .host_region_valid_i(grrl_enable_i ? grrl_region_valid_i : 1'b0),
    .host_region_ready_o(grrl_region_ready_int),
    .host_region_header_addr_i(grrl_region_header_addr_i),
    .start_valid_i(grrl_enable_i ? grrl_start_valid_i : 1'b0),
    .start_ready_o(grrl_start_ready_int),
    .start_region_count_i(grrl_start_region_count_i),
    .busy_o(grrl_busy_int),
    .done_valid_o(grrl_done_valid_int),
    .overflow_o(grrl_overflow_int),
    .reader_error_o(grrl_reader_error_int),
    .loaded_region_count_o(grrl_loaded_region_count_int),
    .issued_region_count_o(grrl_issued_region_count_int),
    .reader_overflow_seen_o(grrl_reader_overflow_seen_int),
    .walker_error_seen_o(grrl_walker_error_seen_int),
    .error_region_index_o(grrl_error_region_index_int),
    .grdr_clear_o(grrl_grdr_clear),
    .grdr_start_valid_o(grrl_grdr_start_valid),
    .grdr_start_ready_i(grrl_enable_i ? grrl_grdr_start_ready : 1'b0),
    .grdr_use_header_o(grrl_grdr_use_header),
    .grdr_desc_base_addr_o(grrl_grdr_desc_base_addr),
    .grdr_desc_count_o(grrl_grdr_desc_count),
    .grdr_start_pe_mask_o(grrl_grdr_start_pe_mask),
    .grdr_start_k_local_o(grrl_grdr_start_k_local),
    .grdr_done_valid_i(grrl_enable_i ? grdr_done_valid_o : 1'b0),
    .grdr_overflow_i(grdr_overflow_o),
    .grdr_walker_error_i(grdr_walker_error_o)
  );

  global_region_controller_v0 #(
    .NUM_PE(4),
    .MAX_BITMAP_CHUNKS(4096),
    .CHUNK_IDX_W(8),
    .K_LOCAL_W(8)
  ) u_region_controller (
    .clk_i(clk),
    .rst_n_i(rst_n),
    .clear_i(grc_clear_mux),
    .host_chunk_valid_i(grc_chunk_valid_mux),
    .host_chunk_ready_o(grc_chunk_ready_int),
    .host_chunk_is_factor_i(grc_chunk_is_factor_mux),
    .host_chunk_pe_i(grc_chunk_pe_mux),
    .host_chunk_idx_i(grc_chunk_idx_mux),
    .host_chunk_data_i(grc_chunk_data_mux),
    .host_chunk_mask_i(grc_chunk_mask_mux),
    .start_valid_i(grc_start_valid_mux),
    .start_ready_o(grc_start_ready_int),
    .start_pe_mask_i(grc_start_pe_mask_mux),
    .start_k_local_i(grc_start_k_local_mux),
    .start_do_dma_load_i(grc_start_do_dma_load_mux),
    .start_do_dma_store_i(grc_start_do_dma_store_mux),
    .busy_o(grc_busy_o),
    .done_valid_o(grc_done_valid_o),
    .overflow_o(grc_overflow_o),
    .dma_error_o(grc_dma_error_o),
    .gs_start_valid_o(grc_gs_start_valid),
    .gs_start_ready_i(region_controller_enable ? gs_start_ready_int : 1'b0),
    .gs_start_direction_o(grc_gs_start_direction),
    .gs_done_valid_i(region_controller_enable ? gs_done_valid_o : 1'b0),
    .gs_mismatch_i(gs_mismatch_o),
    .gs_overflow_i(gs_overflow_o),
    .sys_bitmap_wr_valid_o(grc_bitmap_wr_valid),
    .sys_bitmap_wr_ready_i(sys_bitmap_wr_ready_o),
    .sys_bitmap_wr_is_factor_o(grc_bitmap_wr_is_factor),
    .sys_bitmap_wr_next_o(grc_bitmap_wr_next),
    .sys_bitmap_wr_chunk_idx_o(grc_bitmap_wr_chunk_idx),
    .sys_bitmap_wr_data_o(grc_bitmap_wr_data),
    .sys_bitmap_wr_mask_o(grc_bitmap_wr_mask),
    .sys_region_clear_o(grc_region_clear),
    .sys_region_start_o(grc_region_start),
    .sys_region_k_local_o(grc_region_k_local),
    .sys_region_done_i(sys_region_done_o),
    .sys_region_quiescent_i(sys_region_quiescent_o)
  );

  global_region_read_arbiter_v0 #(
    .AXI_ADDR_W(32),
    .AXI_DATA_W(64)
  ) u_region_read_arbiter (
    .clk_i(clk),
    .rst_n_i(rst_n),
    .reader_enable_i(descriptor_reader_enable),
    .reader_araddr_i(reader_axi_araddr),
    .reader_arvalid_i(reader_axi_arvalid),
    .reader_arready_o(reader_axi_arready),
    .reader_rdata_o(reader_axi_rdata),
    .reader_rvalid_o(reader_axi_rvalid),
    .reader_rready_i(reader_axi_rready),
    .dma_araddr_i(dma_axi_araddr_int),
    .dma_arlen_i(dma_axi_arlen_int),
    .dma_arsize_i(dma_axi_arsize_int),
    .dma_arvalid_i(dma_axi_arvalid_int),
    .dma_arready_o(dma_axi_arready_int),
    .dma_rdata_o(dma_axi_rdata_int),
    .dma_rvalid_o(dma_axi_rvalid_int),
    .dma_rready_i(dma_axi_rready_int),
    .dma_rlast_o(dma_axi_rlast_int),
    .mem_araddr_o(dma_axi_araddr_o),
    .mem_arlen_o(dma_axi_arlen_o),
    .mem_arsize_o(dma_axi_arsize_o),
    .mem_arvalid_o(dma_axi_arvalid_o),
    .mem_arready_i(dma_axi_arready_i),
    .mem_rdata_i(dma_axi_rdata_i),
    .mem_rvalid_i(dma_axi_rvalid_i),
    .mem_rready_o(dma_axi_rready_o),
    .mem_rlast_i(dma_axi_rlast_i)
  );

  assign dma_desc_valid_mux        = gs_dma_enable_i ? gs_dma_desc_valid        : dma_desc_valid_i;
  assign dma_desc_direction_mux    = gs_dma_enable_i ? gs_dma_desc_direction    : dma_desc_direction_i;
  assign dma_desc_pe_id_mux        = gs_dma_enable_i ? gs_dma_desc_pe_id        : dma_desc_pe_id_i;
  assign dma_desc_dram_addr_mux    = gs_dma_enable_i ? gs_dma_desc_dram_addr    : dma_desc_dram_addr_i;
  assign dma_desc_spm_addr_mux     = gs_dma_enable_i ? gs_dma_desc_spm_addr     : dma_desc_spm_addr_i;
  assign dma_desc_length_words_mux = gs_dma_enable_i ? gs_dma_desc_length_words : dma_desc_length_words_i;
  assign dma_desc_tag_mux          = gs_dma_enable_i ? gs_dma_desc_tag          : dma_desc_tag_i;
  assign dma_desc_ready_o          = gs_dma_enable_i ? 1'b0 : dma_desc_ready_o_int;
  assign gs_dma_desc_ready         = gs_dma_enable_i ? dma_desc_ready_o_int : 1'b0;

  dma_engine #(
    .NUM_PE(4),
    .SPM_ADDR_W(gbp_pkg::SPM_ADDR_W),
    .AXI_ADDR_W(32),
    .AXI_DATA_W(64),
    .TAG_W(8)
  ) u_dma (
    .clk_i(clk),
    .rst_n_i(rst_n),
    .desc_valid_i(dma_desc_valid_mux),
    .desc_ready_o(dma_desc_ready_o_int),
    .desc_direction_i(dma_desc_direction_mux),
    .desc_pe_id_i(dma_desc_pe_id_mux),
    .desc_dram_addr_i(dma_desc_dram_addr_mux),
    .desc_spm_addr_i(dma_desc_spm_addr_mux),
    .desc_length_words_i(dma_desc_length_words_mux),
    .desc_tag_i(dma_desc_tag_mux),
    .busy_o(dma_busy_o),
    .done_valid_o(dma_done_valid_o),
    .done_tag_o(dma_done_tag_o),
    .done_pe_id_o(dma_done_pe_id_o),
    .error_o(dma_error_o),
    .axi_araddr_o(dma_axi_araddr_int),
    .axi_arlen_o(dma_axi_arlen_int),
    .axi_arsize_o(dma_axi_arsize_int),
    .axi_arvalid_o(dma_axi_arvalid_int),
    .axi_arready_i(dma_axi_arready_int),
    .axi_rdata_i(dma_axi_rdata_int),
    .axi_rvalid_i(dma_axi_rvalid_int),
    .axi_rready_o(dma_axi_rready_int),
    .axi_rlast_i(dma_axi_rlast_int),
    .axi_awaddr_o(dma_axi_awaddr_o),
    .axi_awlen_o(dma_axi_awlen_o),
    .axi_awsize_o(dma_axi_awsize_o),
    .axi_awvalid_o(dma_axi_awvalid_o),
    .axi_awready_i(dma_axi_awready_i),
    .axi_wdata_o(dma_axi_wdata_o),
    .axi_wstrb_o(dma_axi_wstrb_o),
    .axi_wlast_o(dma_axi_wlast_o),
    .axi_wvalid_o(dma_axi_wvalid_o),
    .axi_wready_i(dma_axi_wready_i),
    .axi_bvalid_i(dma_axi_bvalid_i),
    .axi_bready_o(dma_axi_bready_o),
    .spm_rd_valid_o(dma_spm_rd_valid),
    .spm_rd_ready_i(dma_spm_rd_ready),
    .spm_rd_addr_o(dma_spm_rd_addr),
    .spm_rd_data_i(dma_spm_rd_data),
    .spm_wr_valid_o(dma_spm_wr_valid),
    .spm_wr_ready_i(dma_spm_wr_ready),
    .spm_wr_addr_o(dma_spm_wr_addr),
    .spm_wr_data_o(dma_spm_wr_data),
    .spm_wr_wstrb_o(dma_spm_wr_wstrb)
  );
endmodule
