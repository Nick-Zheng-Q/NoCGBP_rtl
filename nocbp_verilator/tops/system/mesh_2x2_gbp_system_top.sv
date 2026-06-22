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
        ,.sys_bitmap_wr_valid_i(sys_bitmap_wr_valid_i[pe_idx])
        ,.sys_bitmap_wr_ready_o(sys_bitmap_wr_ready_o[pe_idx])
        ,.sys_bitmap_wr_is_factor_i(sys_bitmap_wr_is_factor_i[pe_idx])
        ,.sys_bitmap_wr_next_i(sys_bitmap_wr_next_i[pe_idx])
        ,.sys_bitmap_wr_chunk_idx_i(sys_bitmap_wr_chunk_idx_i[pe_idx])
        ,.sys_bitmap_wr_data_i(sys_bitmap_wr_data_i[pe_idx])
        ,.sys_bitmap_wr_mask_i(sys_bitmap_wr_mask_i[pe_idx])
        ,.sys_done_valid_o(sys_done_valid_o[pe_idx])
        ,.sys_done_node_id_o(sys_done_node_id_o[pe_idx])
        ,.sys_done_is_factor_o(sys_done_is_factor_o[pe_idx])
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
    .clear_i(gs_dma_clear_i),
    .host_desc_valid_i(gs_desc_valid_i),
    .host_desc_ready_o(gs_desc_ready_o),
    .host_desc_direction_i(gs_desc_direction_i),
    .host_desc_pe_id_i(gs_desc_pe_id_i),
    .host_desc_dram_addr_i(gs_desc_dram_addr_i),
    .host_desc_spm_addr_i(gs_desc_spm_addr_i),
    .host_desc_length_words_i(gs_desc_length_words_i),
    .host_desc_tag_i(gs_desc_tag_i),
    .start_valid_i(gs_start_valid_i),
    .start_ready_o(gs_start_ready_o),
    .start_direction_i(gs_start_direction_i),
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
    .axi_araddr_o(dma_axi_araddr_o),
    .axi_arlen_o(dma_axi_arlen_o),
    .axi_arsize_o(dma_axi_arsize_o),
    .axi_arvalid_o(dma_axi_arvalid_o),
    .axi_arready_i(dma_axi_arready_i),
    .axi_rdata_i(dma_axi_rdata_i),
    .axi_rvalid_i(dma_axi_rvalid_i),
    .axi_rready_o(dma_axi_rready_o),
    .axi_rlast_i(dma_axi_rlast_i),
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
