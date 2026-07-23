`include "bsg_manycore_defines.svh"

module gbp_pe
  import bsg_manycore_pkg::*;
  import gbp_pkg::*;
#(
    x_cord_width_p
    , y_cord_width_p
    , data_width_p
    , addr_width_p
    , dmem_size_p
    , debug_p = 0
    , num_tiles_x_p
    , num_tiles_y_p
    , pod_x_cord_width_p
    , pod_y_cord_width_p
    , fwd_fifo_els_p
    , rev_fifo_els_p
    , barrier_dirs_p
    , ipoly_hashing_p
    , explicit_start_only_p = 0
    , physical_fma_lanes_p = 9

    , localparam x_subcord_width_lp = `BSG_SAFE_CLOG2(num_tiles_x_p)
    , localparam y_subcord_width_lp = `BSG_SAFE_CLOG2(num_tiles_y_p)
    , localparam barrier_lg_dirs_lp = `BSG_SAFE_CLOG2(barrier_dirs_p+1)
    , localparam link_sif_width_lp =
      `bsg_manycore_link_sif_width(addr_width_p,data_width_p,x_cord_width_p,y_cord_width_p)
    , localparam packet_width_lp =
      `bsg_manycore_packet_width(addr_width_p,data_width_p,x_cord_width_p,y_cord_width_p)
    , localparam credit_counter_width_lp = `BSG_WIDTH(32)
  )
  (
    input clk_i
    , input reset_i

    , input  [link_sif_width_lp-1:0] link_sif_i
    , output [link_sif_width_lp-1:0] link_sif_o

    , input  barrier_data_i
    , output barrier_data_o
    , output [barrier_dirs_p-1:0]     barrier_src_r_o
    , output [barrier_lg_dirs_lp-1:0] barrier_dest_r_o

    , input [x_subcord_width_lp-1:0] my_x_i
    , input [y_subcord_width_lp-1:0] my_y_i

    , input [pod_x_cord_width_p-1:0] pod_x_i
    , input [pod_y_cord_width_p-1:0] pod_y_i

    // System-level start/status port.  This only enqueues a node id;
    // metadata, adjacency, operands, and writeback still come from SPM.
    , input  logic sys_start_valid_i
    , output logic sys_start_ready_o
    , input  logic [NODE_ID_W-1:0] sys_start_node_id_i
    , input  logic sys_start_is_factor_i
    , input  logic sys_range_start_valid_i
    , output logic sys_range_start_ready_o
    , input  logic [NODE_ID_W-1:0] sys_range_start_base_node_id_i
    , input  logic [15:0] sys_range_start_count_i
    , input  logic sys_range_start_is_factor_i
    , output logic sys_range_seed_busy_o
    , output logic sys_range_seed_done_o
    , input  logic sys_bitmap_wr_valid_i
    , output logic sys_bitmap_wr_ready_o
    , input  logic sys_bitmap_wr_is_factor_i
    , input  logic sys_bitmap_wr_next_i
    , input  logic [7:0] sys_bitmap_wr_chunk_idx_i
    , input  logic [63:0] sys_bitmap_wr_data_i
    , input  logic [63:0] sys_bitmap_wr_mask_i
    , input  logic sys_region_start_i
    , input  logic sys_region_clear_i
    , input  logic [7:0] sys_region_k_local_i
    , output logic sys_region_active_o
    , output logic sys_region_factor_done_o
    , output logic sys_region_variable_done_o
    , output logic sys_region_done_o
    , output logic sys_region_quiescent_o
    , output logic sys_region_final_round_o
    , output logic sys_done_valid_o
    , output logic [NODE_ID_W-1:0] sys_done_node_id_o
    , output logic sys_done_is_factor_o
    , output logic sys_spm_writes_idle_o
    , output logic tx_fetch_req_active_o
    , output logic tx_fetch_resp_active_o

    // External DMA / loader SPM client. Used by system DMA before/after PE run.
    , input  logic dma_spm_rd_valid_i
    , output logic dma_spm_rd_ready_o
    , input  logic [SPM_ADDR_W-1:0] dma_spm_rd_addr_i
    , output logic [BEAT_BITS-1:0] dma_spm_rd_data_o
    , input  logic dma_spm_wr_valid_i
    , output logic dma_spm_wr_ready_o
    , input  logic [SPM_ADDR_W-1:0] dma_spm_wr_addr_i
    , input  logic [BEAT_BITS-1:0] dma_spm_wr_data_i
    , input  logic [WSTRB_W-1:0] dma_spm_wr_wstrb_i
`ifdef GBP_WHITEBOX_TEST
    , input logic wb_cmd_valid_i
    , input logic [NODE_ID_W-1:0] wb_cmd_node_id_i
    , input logic wb_cmd_is_factor_i
    , input logic [DOF_W-1:0] wb_cmd_dof_i
    , input logic [ADJ_COUNT_W-1:0] wb_cmd_adj_count_i
    , input logic [MAX_ADJ_COUNT-1:0][DOF_W-1:0] wb_cmd_neighbor_dofs_i
    , input logic [MAX_ADJ_COUNT-1:0][SPM_ADDR_W-1:0] wb_cmd_msg_bases_i
    , input logic [STATE_WORDS_W-1:0] wb_cmd_state_words_i
    , input logic [MAX_ADJ_COUNT-1:0] wb_cmd_adj_is_local_i
    , input logic [MAX_ADJ_COUNT-1:0][X_CORD_W-1:0] wb_cmd_adj_neighbor_xs_i
    , input logic [MAX_ADJ_COUNT-1:0][Y_CORD_W-1:0] wb_cmd_adj_neighbor_ys_i
    , input logic wb_force_done_valid_i
    , output logic wb_cmd_ready_o
    , output logic wb_done_valid_o
    , output logic tx_notif_valid_o
    , output logic reset_valid_o
    , output logic rx_notif_valid_o
    , output logic [NODE_ID_W-1:0] rx_notif_source_node_id_o
    , output logic rx_notif_is_factor_o
    , output logic rx_fetch_req_valid_o
    , output logic rx_fetch_resp_valid_o
    , output logic tx_fetch_req_valid_o
    , output logic tx_fetch_req_ba_snapshot_o
    , output logic tx_fetch_resp_valid_o

    // Fetch Response injection (testbench simulates pull_server)
    , input logic wb_inject_fetch_resp_valid_i
    , input logic [STATE_WORDS_W-1:0] wb_inject_fetch_resp_state_words_i
    , input logic wb_inject_fetch_resp_data_valid_i
    , input logic [data_width_p-1:0] wb_inject_fetch_resp_data_i
    , input logic wb_inject_fetch_resp_last_i
    , input logic wb_inject_fetch_resp_done_valid_i
    , input logic [TXN_ID_W-1:0] wb_inject_fetch_resp_txn_id_i
    , input logic [NODE_ID_W-1:0] wb_inject_fetch_resp_node_id_i
    , input logic [NODE_ID_W-1:0] wb_inject_fetch_resp_consumer_node_id_i

    // Whitebox local reader override
    , input logic wb_lr_valid_i
    , input logic [SPM_ADDR_W-1:0] wb_lr_state_base_i
    , input logic [STATE_WORDS_W-1:0] wb_lr_state_words_i
    , input logic [NODE_ID_W-1:0] wb_lr_neighbor_id_i
`endif
  );

  logic rst_n;
  assign rst_n = ~reset_i;

  // My coordinates as seen by GBP subsystems (subcord width)
  wire [X_CORD_W-1:0] my_x_gbp = X_CORD_W'(my_x_i);
  wire [Y_CORD_W-1:0] my_y_gbp = Y_CORD_W'(my_y_i);

  // Global manycore coordinates for the NoC adapter.  The pod/subcord
  // concatenation is zero-extended to the configured manycore coordinate width.
  wire [x_cord_width_p-1:0] my_x_manycore = x_cord_width_p'({pod_x_i, my_x_i});
  wire [y_cord_width_p-1:0] my_y_manycore = y_cord_width_p'({pod_y_i, my_y_i});

  // ========================================================================
  // NoC Adapter
  // ========================================================================
  // TX: Writeback Controller -> NoC (NOTIFICATION)
  logic                 tx_notif_valid;
  logic                 tx_notif_ready;
  logic [NODE_ID_W-1:0] tx_notif_source_node_id;
  logic [NODE_ID_W-1:0] tx_notif_target_node_id;
  logic                 tx_notif_is_factor;
  logic [x_cord_width_p-1:0] tx_notif_target_x;
  logic [y_cord_width_p-1:0] tx_notif_target_y;

  // TX: Fetch Subsystem -> NoC (FETCH_REQUEST)
  logic                 tx_fetch_req_valid;
  logic                 tx_fetch_req_ready;
  logic [NODE_ID_W-1:0] tx_fetch_req_target_node_id;
  logic [NODE_ID_W-1:0] tx_fetch_req_consumer_node_id;
  logic                 tx_fetch_req_is_factor;
  logic [x_cord_width_p-1:0] tx_fetch_req_target_x;
  logic [y_cord_width_p-1:0] tx_fetch_req_target_y;
  logic [TXN_ID_W-1:0]  tx_fetch_req_txn_id;
  logic                 tx_fetch_req_ba_snapshot;
  logic [1:0]           tx_fetch_req_store_idx;

  // TX: Pull Server -> NoC (FETCH_RESPONSE) — not integrated; tied off
  logic                 tx_fetch_resp_valid;
  logic                 tx_fetch_resp_ready;
  logic [NODE_ID_W-1:0] tx_fetch_resp_node_id;
  logic [NODE_ID_W-1:0] tx_fetch_resp_consumer_node_id;
  logic [x_cord_width_p-1:0] tx_fetch_resp_target_x;
  logic [y_cord_width_p-1:0] tx_fetch_resp_target_y;
  logic                 tx_fetch_resp_is_factor;
  logic [STATE_WORDS_W-1:0] tx_fetch_resp_state_words;
  logic [data_width_p-1:0]  tx_fetch_resp_data;
  logic                 tx_fetch_resp_data_valid;
  logic                 tx_fetch_resp_last;
  logic [TXN_ID_W-1:0]  tx_fetch_resp_txn_id;
  logic                 noc_tx_busy;

  // RX: NoC -> Fetch Subsystem (NOTIFICATION)
  logic                 rx_notif_valid;
  logic                 rx_notif_ready;
  logic [NODE_ID_W-1:0] rx_notif_source_node_id;
  logic                 rx_notif_is_factor;
  logic [x_cord_width_p-1:0] rx_notif_source_x;
  logic [y_cord_width_p-1:0] rx_notif_source_y;

  // RX: NoC -> Pull Server (FETCH_REQUEST) — not integrated; tied off
  logic                 rx_fetch_req_valid;
  logic                 rx_fetch_req_ready;
  logic [NODE_ID_W-1:0] rx_fetch_req_target_node_id;
  logic [NODE_ID_W-1:0] rx_fetch_req_consumer_node_id;
  logic                 rx_fetch_req_is_factor;
  logic                 rx_fetch_req_ba_snapshot;
  logic [x_cord_width_p-1:0] rx_fetch_req_src_x;
  logic [y_cord_width_p-1:0] rx_fetch_req_src_y;
  logic [TXN_ID_W-1:0]  rx_fetch_req_txn_id;

  // RX: NoC -> Fetch Subsystem (FETCH_RESPONSE)
  logic                 rx_fetch_resp_valid;
  logic                 rx_fetch_resp_is_factor;
  logic [STATE_WORDS_W-1:0] rx_fetch_resp_state_words;
  logic [data_width_p-1:0]  rx_fetch_resp_data;
  logic                 rx_fetch_resp_data_valid;
  logic                 rx_fetch_resp_last;
  logic                 rx_fetch_resp_done_valid;
  logic [TXN_ID_W-1:0]  rx_fetch_resp_txn_id;
  logic [NODE_ID_W-1:0] rx_fetch_resp_node_id;
  logic [NODE_ID_W-1:0] rx_fetch_resp_consumer_node_id;

  noc_adapter #(
    .data_width_p(data_width_p)
    ,.addr_width_p(addr_width_p)
    ,.x_cord_width_p(x_cord_width_p)
    ,.y_cord_width_p(y_cord_width_p)
    ,.fifo_els_p(fwd_fifo_els_p)
    ,.rev_fifo_els_p(rev_fifo_els_p)
  ) u_noc_adapter (
    .clk_i(clk_i)
    ,.rst_n_i(rst_n)
    ,.link_sif_i(link_sif_i)
    ,.link_sif_o(link_sif_o)
    ,.my_x_i(my_x_manycore)
    ,.my_y_i(my_y_manycore)

    ,.tx_notif_valid_i(tx_notif_valid)
    ,.tx_notif_ready_o(tx_notif_ready)
    ,.tx_notif_source_node_id_i(tx_notif_source_node_id)
    ,.tx_notif_target_node_id_i(tx_notif_target_node_id)
    ,.tx_notif_is_factor_i(tx_notif_is_factor)
    ,.tx_notif_target_x_i(tx_notif_target_x)
    ,.tx_notif_target_y_i(tx_notif_target_y)

    ,.tx_fetch_req_valid_i(tx_fetch_req_valid)
    ,.tx_fetch_req_ready_o(tx_fetch_req_ready)
    ,.tx_fetch_req_target_node_id_i(tx_fetch_req_target_node_id)
    ,.tx_fetch_req_consumer_node_id_i(tx_fetch_req_consumer_node_id)
    ,.tx_fetch_req_is_factor_i(tx_fetch_req_is_factor)
    ,.tx_fetch_req_target_x_i(tx_fetch_req_target_x)
    ,.tx_fetch_req_target_y_i(tx_fetch_req_target_y)
    ,.tx_fetch_req_txn_id_i(tx_fetch_req_txn_id)
    ,.tx_fetch_req_ba_snapshot_i(tx_fetch_req_ba_snapshot)
    ,.tx_fetch_req_store_idx_i(tx_fetch_req_store_idx)

    ,.tx_fetch_resp_valid_i(tx_fetch_resp_valid)
    ,.tx_fetch_resp_ready_o(tx_fetch_resp_ready)
    ,.tx_fetch_resp_node_id_i(tx_fetch_resp_node_id)
    ,.tx_fetch_resp_consumer_node_id_i(tx_fetch_resp_consumer_node_id)
    ,.tx_fetch_resp_target_x_i(tx_fetch_resp_target_x)
    ,.tx_fetch_resp_target_y_i(tx_fetch_resp_target_y)
    ,.tx_fetch_resp_is_factor_i(tx_fetch_resp_is_factor)
    ,.tx_fetch_resp_state_words_i(tx_fetch_resp_state_words)
    ,.tx_fetch_resp_data_i(tx_fetch_resp_data)
    ,.tx_fetch_resp_data_valid_i(tx_fetch_resp_data_valid)
    ,.tx_fetch_resp_last_i(tx_fetch_resp_last)
    ,.tx_fetch_resp_txn_id_i(tx_fetch_resp_txn_id)

    ,.rx_notif_valid_o(rx_notif_valid)
    ,.rx_notif_ready_i(rx_notif_ready)
    ,.rx_notif_source_node_id_o(rx_notif_source_node_id)
    ,.rx_notif_is_factor_o(rx_notif_is_factor)
    ,.rx_notif_source_x_o(rx_notif_source_x)
    ,.rx_notif_source_y_o(rx_notif_source_y)

    ,.rx_fetch_req_valid_o(rx_fetch_req_valid)
    ,.rx_fetch_req_ready_i(rx_fetch_req_ready)
    ,.rx_fetch_req_target_node_id_o(rx_fetch_req_target_node_id)
    ,.rx_fetch_req_consumer_node_id_o(rx_fetch_req_consumer_node_id)
    ,.rx_fetch_req_is_factor_o(rx_fetch_req_is_factor)
    ,.rx_fetch_req_ba_snapshot_o(rx_fetch_req_ba_snapshot)
    ,.rx_fetch_req_src_x_o(rx_fetch_req_src_x)
    ,.rx_fetch_req_src_y_o(rx_fetch_req_src_y)
    ,.rx_fetch_req_txn_id_o(rx_fetch_req_txn_id)

    ,.rx_fetch_resp_valid_o(rx_fetch_resp_valid)
    ,.rx_fetch_resp_is_factor_o(rx_fetch_resp_is_factor)
    ,.rx_fetch_resp_state_words_o(rx_fetch_resp_state_words)
    ,.rx_fetch_resp_data_o(rx_fetch_resp_data)
    ,.rx_fetch_resp_data_valid_o(rx_fetch_resp_data_valid)
    ,.rx_fetch_resp_last_o(rx_fetch_resp_last)
    ,.rx_fetch_resp_done_valid_o(rx_fetch_resp_done_valid)
    ,.rx_fetch_resp_txn_id_o(rx_fetch_resp_txn_id)
    ,.rx_fetch_resp_node_id_o(rx_fetch_resp_node_id)
    ,.rx_fetch_resp_consumer_node_id_o(rx_fetch_resp_consumer_node_id)

    ,.tx_busy_o(noc_tx_busy)
  );

  // ========================================================================
  // Control Subsystem
  // ========================================================================
  logic [NUM_NODES_PER_PE-1:0] ctrl_node_ready;
  logic                 ctrl_cmd_valid;
  logic                 ctrl_cmd_ready;
  logic [NODE_ID_W-1:0] ctrl_cmd_node_id;
  logic                 ctrl_cmd_is_factor;
  logic                 ctrl_cmd_is_ba_factor;
  logic [DOF_W-1:0]     ctrl_cmd_dof;
  logic [NODE_ADJ_COUNT_W-1:0] ctrl_cmd_adj_count;
  logic [STATE_WORDS_W-1:0] ctrl_cmd_state_words;
  logic [SPM_ADDR_W-1:0]  ctrl_cmd_state_base;
  logic [MAX_ADJ_COUNT-1:0][DOF_W-1:0] ctrl_cmd_neighbor_dofs;
  logic [MAX_ADJ_COUNT-1:0][SPM_ADDR_W-1:0] ctrl_cmd_msg_bases;
  logic                 ctrl_cmd_stream_messages;
  logic                 ctrl_stream_msg_valid;
  logic                 ctrl_stream_msg_ready;
  logic [SPM_ADDR_W-1:0] ctrl_stream_msg_base;
  logic [15:0]          ctrl_stream_msg_nbeats;

  logic [NODE_ADJ_COUNT_W-1:0] ctrl_wb_adj_count;
  logic [MAX_ADJ_COUNT-1:0][NODE_ID_W-1:0] ctrl_wb_adj_neighbor_ids;
  logic [MAX_ADJ_COUNT-1:0][X_CORD_W-1:0]  ctrl_wb_adj_neighbor_xs;
  logic [MAX_ADJ_COUNT-1:0][Y_CORD_W-1:0]  ctrl_wb_adj_neighbor_ys;
  logic [MAX_ADJ_COUNT-1:0]                ctrl_wb_adj_is_local;

  logic [NODE_ADJ_COUNT_W-1:0] ctrl_wb_adj_count_ctrl;
  logic [MAX_ADJ_COUNT-1:0][NODE_ID_W-1:0] ctrl_wb_adj_neighbor_ids_ctrl;
  logic [MAX_ADJ_COUNT-1:0][X_CORD_W-1:0]  ctrl_wb_adj_neighbor_xs_ctrl;
  logic [MAX_ADJ_COUNT-1:0][Y_CORD_W-1:0]  ctrl_wb_adj_neighbor_ys_ctrl;
  logic [MAX_ADJ_COUNT-1:0]                ctrl_wb_adj_is_local_ctrl;

  logic                 ctrl_adj_valid;
  logic                 ctrl_adj_ready;
  logic [NODE_ID_W-1:0] ctrl_adj_neighbor_id;
  logic [X_CORD_W-1:0]  ctrl_adj_neighbor_x;
  logic [Y_CORD_W-1:0]  ctrl_adj_neighbor_y;
  logic                 ctrl_adj_is_local;
  logic                 ctrl_adj_last;
  logic [NODE_ADJ_COUNT_W-1:0] ctrl_adj_edge_idx;
  logic [NODE_ADJ_COUNT_W-1:0] ctrl_adj_msg_slot;
  logic [DOF_W-1:0]       ctrl_adj_neighbor_dof;
  logic [NODE_ID_W-1:0]   ctrl_adj_current_node_id;
  logic                   ctrl_adj_current_is_factor;
  logic                   ctrl_adj_current_is_ba_factor;
  logic                   fetch_remote_base_valid;
  logic [NODE_ID_W-1:0]   fetch_remote_base_consumer_node_id;
  logic [NODE_ADJ_COUNT_W-1:0] fetch_remote_base_edge_idx;
  logic [SPM_ADDR_W-1:0]  fetch_remote_base_addr;
  logic                 fetch_remote_message_valid;
  logic                 fetch_remote_message_ready;
  logic [NODE_ID_W-1:0] fetch_remote_message_consumer_node_id;
  logic [NODE_ADJ_COUNT_W-1:0] fetch_remote_message_edge_idx;
  logic [SPM_ADDR_W-1:0] fetch_remote_message_base_addr;

  logic                 ctrl_spm_rd_valid;
  logic                 ctrl_spm_rd_ready;
  logic [SPM_ADDR_W-1:0] ctrl_spm_rd_addr;
  logic [BEAT_BITS-1:0] ctrl_spm_rd_data;

  logic                 ctrl_reset_valid;
  logic [NODE_ID_W-1:0] ctrl_reset_node_id;
  logic                 ctrl_reset_is_factor;

  logic                 ctrl_wb_done;
  logic                 ctrl_region_quiescent;

  // One-entry input buffers for top-level start commands.  These remove
  // combinational valid-to-ready paths from the top-level ports through the
  // control subsystem.
  logic                 sys_start_buf_valid_r;
  logic [NODE_ID_W-1:0] sys_start_node_id_r;
  logic                 sys_start_is_factor_r;
  logic                 ctrl_sys_start_ready;

  logic                 sys_range_start_buf_valid_r;
  logic [NODE_ID_W-1:0] sys_range_start_base_node_id_r;
  logic [15:0]          sys_range_start_count_r;
  logic                 sys_range_start_is_factor_r;
  logic                 ctrl_sys_range_start_ready;

  assign sys_start_ready_o       = !sys_start_buf_valid_r;
  assign sys_range_start_ready_o = !sys_range_start_buf_valid_r;

  always_ff @(posedge clk_i) begin
    if (reset_i) begin
      sys_start_buf_valid_r           <= 1'b0;
      sys_start_node_id_r             <= '0;
      sys_start_is_factor_r           <= 1'b0;
      sys_range_start_buf_valid_r     <= 1'b0;
      sys_range_start_base_node_id_r  <= '0;
      sys_range_start_count_r         <= '0;
      sys_range_start_is_factor_r     <= 1'b0;
    end else begin
      if (sys_start_buf_valid_r && ctrl_sys_start_ready) begin
        sys_start_buf_valid_r <= 1'b0;
      end
      if (!sys_start_buf_valid_r && sys_start_valid_i) begin
        sys_start_buf_valid_r <= 1'b1;
        sys_start_node_id_r   <= sys_start_node_id_i;
        sys_start_is_factor_r <= sys_start_is_factor_i;
      end

      if (sys_range_start_buf_valid_r && ctrl_sys_range_start_ready) begin
        sys_range_start_buf_valid_r <= 1'b0;
      end
      if (!sys_range_start_buf_valid_r && sys_range_start_valid_i) begin
        sys_range_start_buf_valid_r    <= 1'b1;
        sys_range_start_base_node_id_r <= sys_range_start_base_node_id_i;
        sys_range_start_count_r        <= sys_range_start_count_i;
        sys_range_start_is_factor_r    <= sys_range_start_is_factor_i;
      end
    end
  end

  // Signals for reverse_index_lookup -> control_subsystem
  logic                 ri_affected_valid;
  logic [NODE_ID_W-1:0] ri_affected_local_id;
  logic                 local_affected_valid;
  logic [NODE_ID_W-1:0] local_affected_node_id;

  gbp_pe_control_subsystem #(
    .EXPLICIT_START_ONLY(explicit_start_only_p != 0),
    .READ_LOCAL_STATE_STREAM(1'b0)
  ) u_control_subsystem (
    .clk(clk_i)
    ,.rst_n(rst_n)
    ,.start_valid_i(sys_start_buf_valid_r)
    ,.start_ready_o(ctrl_sys_start_ready)
    ,.start_node_id_i(sys_start_node_id_r)
    ,.start_is_factor_i(sys_start_is_factor_r)
    ,.range_start_valid_i(sys_range_start_buf_valid_r)
    ,.range_start_ready_o(ctrl_sys_range_start_ready)
    ,.range_start_base_node_id_i(sys_range_start_base_node_id_r)
    ,.range_start_count_i(sys_range_start_count_r)
    ,.range_start_is_factor_i(sys_range_start_is_factor_r)
    ,.range_seed_busy_o(sys_range_seed_busy_o)
    ,.range_seed_done_o(sys_range_seed_done_o)
    ,.bitmap_wr_valid_i(sys_bitmap_wr_valid_i)
    ,.bitmap_wr_ready_o(sys_bitmap_wr_ready_o)
    ,.bitmap_wr_is_factor_i(sys_bitmap_wr_is_factor_i)
    ,.bitmap_wr_next_i(sys_bitmap_wr_next_i)
    ,.bitmap_wr_chunk_idx_i(sys_bitmap_wr_chunk_idx_i)
    ,.bitmap_wr_data_i(sys_bitmap_wr_data_i)
    ,.bitmap_wr_mask_i(sys_bitmap_wr_mask_i)
    ,.region_start_i(sys_region_start_i)
    ,.region_clear_i(sys_region_clear_i)
    ,.region_k_local_i(sys_region_k_local_i)
    ,.region_active_o(sys_region_active_o)
    ,.region_factor_done_o(sys_region_factor_done_o)
    ,.region_variable_done_o(sys_region_variable_done_o)
    ,.region_done_o(sys_region_done_o)
    ,.region_quiescent_o(ctrl_region_quiescent)
    ,.region_final_round_o(sys_region_final_round_o)
    ,.affected_valid_i(ri_affected_valid | local_affected_valid)
    ,.affected_local_id_i(local_affected_valid ? local_affected_node_id : ri_affected_local_id)
    ,.wb_done_i(ctrl_wb_done)
    ,.cmd_valid_o(ctrl_cmd_valid)
    ,.cmd_ready_i(ctrl_cmd_ready)
    ,.cmd_node_id_o(ctrl_cmd_node_id)
    ,.cmd_is_factor_o(ctrl_cmd_is_factor)
    ,.cmd_is_ba_factor_o(ctrl_cmd_is_ba_factor)
    ,.cmd_dof_o(ctrl_cmd_dof)
    ,.cmd_adj_count_o(ctrl_cmd_adj_count)
    ,.cmd_state_words_o(ctrl_cmd_state_words)
    ,.cmd_state_base_o(ctrl_cmd_state_base)
    ,.cmd_neighbor_dofs_o(ctrl_cmd_neighbor_dofs)
    ,.cmd_msg_bases_o(ctrl_cmd_msg_bases)
    ,.cmd_stream_messages_o(ctrl_cmd_stream_messages)
    ,.stream_msg_valid_o(ctrl_stream_msg_valid)
    ,.stream_msg_ready_i(ctrl_stream_msg_ready)
    ,.stream_msg_base_o(ctrl_stream_msg_base)
    ,.stream_msg_nbeats_o(ctrl_stream_msg_nbeats)
    ,.wb_adj_count_o(ctrl_wb_adj_count_ctrl)
    ,.wb_adj_neighbor_ids_o(ctrl_wb_adj_neighbor_ids_ctrl)
    ,.wb_adj_neighbor_xs_o(ctrl_wb_adj_neighbor_xs_ctrl)
    ,.wb_adj_neighbor_ys_o(ctrl_wb_adj_neighbor_ys_ctrl)
    ,.wb_adj_is_local_o(ctrl_wb_adj_is_local_ctrl)
    ,.adj_valid_o(ctrl_adj_valid)
    ,.adj_ready_i(ctrl_adj_ready)
    ,.adj_neighbor_id_o(ctrl_adj_neighbor_id)
    ,.adj_neighbor_x_o(ctrl_adj_neighbor_x)
    ,.adj_neighbor_y_o(ctrl_adj_neighbor_y)
    ,.adj_is_local_o(ctrl_adj_is_local)
    ,.adj_last_o(ctrl_adj_last)
    ,.adj_edge_idx_o(ctrl_adj_edge_idx)
    ,.adj_msg_slot_o(ctrl_adj_msg_slot)
    ,.adj_neighbor_dof_o(ctrl_adj_neighbor_dof)
    ,.adj_current_node_id_o(ctrl_adj_current_node_id)
    ,.adj_current_is_factor_o(ctrl_adj_current_is_factor)
    ,.adj_current_is_ba_factor_o(ctrl_adj_current_is_ba_factor)
    ,.remote_base_valid_i(fetch_remote_base_valid)
    ,.remote_base_consumer_node_id_i(fetch_remote_base_consumer_node_id)
    ,.remote_base_edge_idx_i(fetch_remote_base_edge_idx)
    ,.remote_base_addr_i(fetch_remote_base_addr)
    ,.remote_message_valid_i(fetch_remote_message_valid)
    ,.remote_message_ready_o(fetch_remote_message_ready)
    ,.remote_message_consumer_node_id_i(fetch_remote_message_consumer_node_id)
    ,.remote_message_edge_idx_i(fetch_remote_message_edge_idx)
    ,.remote_message_base_addr_i(fetch_remote_message_base_addr)
    ,.node_ready_i(ctrl_node_ready)
    ,.reset_valid_i(ctrl_reset_valid)
    ,.reset_node_id_i(ctrl_reset_node_id)
    ,.reset_is_factor_i(ctrl_reset_is_factor)
`ifdef GBP_WHITEBOX_TEST
    ,.wb_ms_cmd_valid_i(wb_cmd_valid_i)
    ,.wb_ms_cmd_node_id_i(wb_cmd_node_id_i)
    ,.wb_ms_cmd_is_factor_i(wb_cmd_is_factor_i)
    ,.wb_lr_valid_i(wb_lr_valid_i)
    ,.wb_lr_state_base_i(wb_lr_state_base_i)
    ,.wb_lr_state_words_i(wb_lr_state_words_i)
    ,.wb_lr_neighbor_id_i(wb_lr_neighbor_id_i)
`else
    ,.wb_ms_cmd_valid_i(1'b0)
    ,.wb_ms_cmd_node_id_i('0)
    ,.wb_ms_cmd_is_factor_i(1'b0)
    ,.wb_lr_valid_i(1'b0)
    ,.wb_lr_state_base_i('0)
    ,.wb_lr_state_words_i('0)
    ,.wb_lr_neighbor_id_i('0)
`endif
    ,.spm_rd_valid_o(ctrl_spm_rd_valid)
    ,.spm_rd_ready_i(ctrl_spm_rd_ready)
    ,.spm_rd_addr_o(ctrl_spm_rd_addr)
    ,.spm_rd_data_i(ctrl_spm_rd_data)
    // The descriptor-driven compute path reads operands directly from SPM.
    // Drain the legacy local-neighbor stream; it is not part of the current
    // top-level compute path.
    ,.local_valid_o()
    ,.local_ready_i(1'b1)
    ,.local_data_o()
    ,.local_last_o()
    ,.my_x_i(my_x_gbp)
    ,.my_y_i(my_y_gbp)
  );

  // ========================================================================
  // Fetch Subsystem
  // ========================================================================
  logic                 fetch_tx_fetch_req_valid;
  logic                 fetch_tx_fetch_req_ready;
  logic [NODE_ID_W-1:0] fetch_tx_fetch_req_target_node_id;
  logic [NODE_ID_W-1:0] fetch_tx_fetch_req_consumer_node_id;
  logic                 fetch_tx_fetch_req_is_factor;
  logic [X_CORD_W-1:0]  fetch_tx_fetch_req_target_x;
  logic [Y_CORD_W-1:0]  fetch_tx_fetch_req_target_y;
  logic [TXN_ID_W-1:0]  fetch_tx_fetch_req_txn_id;
  logic                 fetch_tx_fetch_req_ba_snapshot;
  logic [1:0]           fetch_tx_fetch_req_store_idx;

  logic                 fetch_spm_rd_valid;
  logic                 fetch_spm_rd_ready;
  logic [SPM_ADDR_W-1:0] fetch_spm_rd_addr;
  logic [BEAT_BITS-1:0] fetch_spm_rd_data;

  logic                 fetch_spm_wr_valid;
  logic                 fetch_spm_wr_ready;
  logic [SPM_ADDR_W-1:0] fetch_spm_wr_addr;
  logic [BEAT_BITS-1:0] fetch_spm_wr_data;
  logic [WSTRB_W-1:0]   fetch_spm_wr_wstrb;

  logic                 rx_fetch_resp_valid_mux;
  logic                 rx_fetch_resp_is_factor_mux;
  logic [STATE_WORDS_W-1:0] rx_fetch_resp_state_words_mux;
  logic [data_width_p-1:0]  rx_fetch_resp_data_mux;
  logic                 rx_fetch_resp_data_valid_mux;
  logic                 rx_fetch_resp_last_mux;
  logic                 rx_fetch_resp_done_valid_mux;
  logic [TXN_ID_W-1:0]  rx_fetch_resp_txn_id_mux;
  logic [NODE_ID_W-1:0] rx_fetch_resp_node_id_mux;
  logic [NODE_ID_W-1:0] rx_fetch_resp_consumer_node_id_mux;

  logic                 comp_done_valid;
  logic [NODE_ID_W-1:0] comp_done_node_id;
  logic                 comp_done_is_factor;
  logic                 comp_batch_done;
  logic                 comp_idle;
  logic                 fetch_idle;
  logic                 writeback_idle;
  logic                 walker_done_ready;
  logic                 walker_notif_valid;
  logic                 walker_notif_is_local;
  logic [NODE_ID_W-1:0] walker_notif_source_node_id;
  logic                 walker_notif_source_is_factor;
  logic [NODE_ID_W-1:0] walker_notif_target_node_id;
  logic [X_CORD_W-1:0]  walker_notif_target_x;
  logic [Y_CORD_W-1:0]  walker_notif_target_y;
  logic [NODE_ADJ_COUNT_W-1:0] walker_notif_edge_idx;
  logic                 walker_drain_done;
  logic [NODE_ID_W-1:0] walker_drain_node_id;
  logic                 walker_drain_is_factor;
  logic                 walker_spm_rd_valid;
  logic                 walker_spm_rd_ready;
  logic [SPM_ADDR_W-1:0] walker_spm_rd_addr;
  logic [BEAT_BITS-1:0]  walker_spm_rd_data;

  gbp_pe_fetch_subsystem u_fetch_subsystem (
    .clk(clk_i)
    ,.rst_n(rst_n)
    ,.rx_notif_valid_i(1'b0)  // handled by ba_reverse_index_lookup below
    ,.rx_notif_ready_o()
    ,.rx_notif_source_node_id_i(rx_notif_source_node_id)
    ,.rx_notif_is_factor_i(rx_notif_is_factor)
    ,.rx_notif_source_x_i(X_CORD_W'(rx_notif_source_x))
    ,.rx_notif_source_y_i(Y_CORD_W'(rx_notif_source_y))
    ,.adj_valid_i(ctrl_adj_valid)
    ,.adj_ready_o(ctrl_adj_ready)
    ,.adj_neighbor_id_i(ctrl_adj_neighbor_id)
    ,.adj_neighbor_x_i(ctrl_adj_neighbor_x)
    ,.adj_neighbor_y_i(ctrl_adj_neighbor_y)
    ,.adj_is_local_i(ctrl_adj_is_local)
    ,.adj_last_i(ctrl_adj_last)
    ,.adj_edge_idx_i(ctrl_adj_edge_idx)
    ,.adj_msg_slot_i(ctrl_adj_msg_slot)
    ,.adj_neighbor_dof_i(ctrl_adj_neighbor_dof)
    ,.adj_current_node_id_i(ctrl_adj_current_node_id)
    ,.adj_current_is_factor_i(ctrl_adj_current_is_factor)
    ,.adj_current_is_ba_factor_i(ctrl_adj_current_is_ba_factor)
    ,.remote_base_valid_o(fetch_remote_base_valid)
    ,.remote_base_consumer_node_id_o(fetch_remote_base_consumer_node_id)
    ,.remote_base_edge_idx_o(fetch_remote_base_edge_idx)
    ,.remote_base_addr_o(fetch_remote_base_addr)
    ,.remote_message_valid_o(fetch_remote_message_valid)
    ,.remote_message_ready_i(fetch_remote_message_ready)
    ,.remote_message_consumer_node_id_o(fetch_remote_message_consumer_node_id)
    ,.remote_message_edge_idx_o(fetch_remote_message_edge_idx)
    ,.remote_message_base_addr_o(fetch_remote_message_base_addr)
    ,.node_ready_o(ctrl_node_ready)
    ,.reset_valid_i(ctrl_reset_valid)
    ,.reset_node_id_i(ctrl_reset_node_id)
    ,.reset_is_factor_i(ctrl_reset_is_factor)
    ,.clear_staging_i(1'b0)
    ,.tx_fetch_req_valid_o(fetch_tx_fetch_req_valid)
    ,.tx_fetch_req_ready_i(fetch_tx_fetch_req_ready)
    ,.tx_fetch_req_target_node_id_o(fetch_tx_fetch_req_target_node_id)
    ,.tx_fetch_req_consumer_node_id_o(fetch_tx_fetch_req_consumer_node_id)
    ,.tx_fetch_req_is_factor_o(fetch_tx_fetch_req_is_factor)
    ,.tx_fetch_req_target_x_o(fetch_tx_fetch_req_target_x)
    ,.tx_fetch_req_target_y_o(fetch_tx_fetch_req_target_y)
    ,.tx_fetch_req_txn_id_o(fetch_tx_fetch_req_txn_id)
    ,.tx_fetch_req_ba_snapshot_o(fetch_tx_fetch_req_ba_snapshot)
    ,.tx_fetch_req_store_idx_o(fetch_tx_fetch_req_store_idx)
    ,.rx_fetch_resp_valid_i(rx_fetch_resp_valid_mux)
    ,.rx_fetch_resp_is_factor_i(rx_fetch_resp_is_factor_mux)
    ,.rx_fetch_resp_state_words_i(rx_fetch_resp_state_words_mux)
    ,.rx_fetch_resp_data_i(rx_fetch_resp_data_mux)
    ,.rx_fetch_resp_data_valid_i(rx_fetch_resp_data_valid_mux)
    ,.rx_fetch_resp_last_i(rx_fetch_resp_last_mux)
    ,.rx_fetch_resp_done_valid_i(rx_fetch_resp_done_valid_mux)
    ,.rx_fetch_resp_txn_id_i(rx_fetch_resp_txn_id_mux)
    ,.rx_fetch_resp_node_id_i(rx_fetch_resp_node_id_mux)
    ,.rx_fetch_resp_consumer_node_id_i(rx_fetch_resp_consumer_node_id_mux)
    ,.spm_rd_valid_o(fetch_spm_rd_valid)
    ,.spm_rd_ready_i(fetch_spm_rd_ready)
    ,.spm_rd_addr_o(fetch_spm_rd_addr)
    ,.spm_rd_data_i(fetch_spm_rd_data)
    ,.spm_wr_valid_o(fetch_spm_wr_valid)
    ,.spm_wr_ready_i(fetch_spm_wr_ready)
    ,.spm_wr_addr_o(fetch_spm_wr_addr)
    ,.spm_wr_data_o(fetch_spm_wr_data)
    ,.spm_wr_wstrb_o(fetch_spm_wr_wstrb)
    // Remote data is written into SPM by the fetch subsystem.  The current
    // compute path consumes it later through operand descriptors, not through
    // this legacy stream.
    ,.remote_valid_o()
    ,.remote_ready_i(1'b1)
    ,.remote_data_o()
    ,.remote_last_o()
    ,.batch_done_i(comp_batch_done)
    ,.idle_o(fetch_idle)
  );

  // ========================================================================
  // Compute Subsystem
  // ========================================================================
  logic                 comp_cmd_valid;
  logic                 comp_cmd_ready;
  logic                 linear_cmd_ready;
  logic [NODE_ID_W-1:0] comp_cmd_node_id;
  logic                 comp_cmd_is_factor;
  logic                 comp_cmd_is_ba_factor;
  logic [DOF_W-1:0]     comp_cmd_dof;
  logic [NODE_ADJ_COUNT_W-1:0] comp_cmd_adj_count;
  logic [STATE_WORDS_W-1:0] comp_cmd_state_words;
  logic [SPM_ADDR_W-1:0]  comp_cmd_state_base;
  logic [MAX_ADJ_COUNT-1:0][DOF_W-1:0] comp_cmd_neighbor_dofs;
  logic [MAX_ADJ_COUNT-1:0][SPM_ADDR_W-1:0] comp_cmd_msg_bases;
  logic                 comp_cmd_stream_messages;
  logic                 comp_stream_msg_valid;
  logic                 comp_stream_msg_ready;
  logic [SPM_ADDR_W-1:0] comp_stream_msg_base;
  logic [15:0]          comp_stream_msg_nbeats;

  logic                 comp_spm_rd0_valid;
  logic                 comp_spm_rd0_ready;
  logic [SPM_ADDR_W-1:0] comp_spm_rd0_addr;
  logic [BEAT_BITS-1:0] comp_spm_rd0_data;

  logic                 comp_spm_rd1_valid;
  logic                 comp_spm_rd1_ready;
  logic [SPM_ADDR_W-1:0] comp_spm_rd1_addr;
  logic [BEAT_BITS-1:0] comp_spm_rd1_data;

  logic                 comp_spm_wr_valid;
  logic                 comp_spm_wr_ready;
  logic [SPM_ADDR_W-1:0] comp_spm_wr_addr;
  logic [BEAT_BITS-1:0] comp_spm_wr_data;
  logic [WSTRB_W-1:0]   comp_spm_wr_wstrb;

  assign comp_cmd_ready = linear_cmd_ready;

`ifdef GBP_WHITEBOX_TEST
  wire wb_cmd_sel = wb_cmd_valid_i;
  assign comp_cmd_valid        = wb_cmd_sel ? wb_cmd_valid_i       : ctrl_cmd_valid;
  assign comp_cmd_node_id      = wb_cmd_sel ? wb_cmd_node_id_i     : ctrl_cmd_node_id;
  assign comp_cmd_is_factor    = wb_cmd_sel ? wb_cmd_is_factor_i   : ctrl_cmd_is_factor;
  assign comp_cmd_is_ba_factor = wb_cmd_sel
                               ? (wb_cmd_is_factor_i
                                  && (wb_cmd_neighbor_dofs_i[0] != wb_cmd_dof_i))
                               : ctrl_cmd_is_ba_factor;
  assign comp_cmd_dof          = wb_cmd_sel ? wb_cmd_dof_i         : ctrl_cmd_dof;
  assign comp_cmd_adj_count    = wb_cmd_sel ? wb_cmd_adj_count_i   : ctrl_cmd_adj_count;
  assign comp_cmd_neighbor_dofs = wb_cmd_sel ? wb_cmd_neighbor_dofs_i : ctrl_cmd_neighbor_dofs;
  assign comp_cmd_msg_bases     = wb_cmd_sel ? wb_cmd_msg_bases_i     : ctrl_cmd_msg_bases;
  assign comp_cmd_stream_messages = wb_cmd_sel ? 1'b0 : ctrl_cmd_stream_messages;
  assign comp_stream_msg_valid = wb_cmd_sel ? 1'b0 : ctrl_stream_msg_valid;
  assign comp_stream_msg_base = ctrl_stream_msg_base;
  assign comp_stream_msg_nbeats = ctrl_stream_msg_nbeats;
  assign ctrl_stream_msg_ready = wb_cmd_sel ? 1'b0 : comp_stream_msg_ready;

  assign comp_cmd_state_words  = wb_cmd_sel ? wb_cmd_state_words_i : ctrl_cmd_state_words;
  assign comp_cmd_state_base   = wb_cmd_sel ? (SPM_ADDR_W'(wb_cmd_node_id_i) << 4) : ctrl_cmd_state_base;
  assign wb_cmd_ready_o        = comp_cmd_ready;
  assign wb_done_valid_o       = comp_done_valid;
  assign tx_notif_valid_o      = tx_notif_valid;
  assign reset_valid_o         = ctrl_reset_valid;
  assign rx_notif_valid_o      = rx_notif_valid;
  assign rx_notif_source_node_id_o = rx_notif_source_node_id;
  assign rx_notif_is_factor_o   = rx_notif_is_factor;
  assign rx_fetch_req_valid_o  = rx_fetch_req_valid;
  assign rx_fetch_resp_valid_o = rx_fetch_resp_valid;
  assign tx_fetch_req_valid_o  = tx_fetch_req_valid;
  assign tx_fetch_req_ba_snapshot_o = tx_fetch_req_ba_snapshot;
  assign tx_fetch_resp_valid_o = tx_fetch_resp_valid;

  // Whitebox hybrid mode:
  //   - explicit whitebox command can still drive compute directly
  //   - when no whitebox command is active, the normal control path can drive compute
  //   - control subsystem is allowed to read SPM and feed adjacency to fetch subsystem
  //   - fetch subsystem auto-generates FETCH_REQUESTs after NOTIFICATIONs
  //   - testbench can inject FETCH_RESPONSEs via wb_inject_fetch_resp_* ports
  assign ctrl_cmd_ready        = wb_cmd_sel ? 1'b0 : comp_cmd_ready;
  // ctrl_adj_ready, ctrl_spm_rd_ready, ctrl_wb_done, and ctrl_node_ready
  // remain driven by their respective submodules.
  assign ctrl_wb_adj_count     = wb_cmd_adj_count_i;
  assign ctrl_wb_adj_is_local  = wb_cmd_adj_is_local_i;
  assign ctrl_wb_adj_neighbor_ids = '0;
  assign ctrl_wb_adj_neighbor_xs  = wb_cmd_adj_neighbor_xs_i;
  assign ctrl_wb_adj_neighbor_ys  = wb_cmd_adj_neighbor_ys_i;

  // Fetch Response injection mux (testbench simulates pull_server)
  assign rx_fetch_resp_valid_mux        = rx_fetch_resp_valid | wb_inject_fetch_resp_valid_i;
  assign rx_fetch_resp_is_factor_mux    = wb_inject_fetch_resp_valid_i ? 1'b0 : rx_fetch_resp_is_factor;
  assign rx_fetch_resp_state_words_mux  = wb_inject_fetch_resp_valid_i
                                         ? wb_inject_fetch_resp_state_words_i
                                         : rx_fetch_resp_state_words;
  assign rx_fetch_resp_data_mux         = wb_inject_fetch_resp_data_valid_i ? wb_inject_fetch_resp_data_i : rx_fetch_resp_data;
  assign rx_fetch_resp_data_valid_mux   = rx_fetch_resp_data_valid | wb_inject_fetch_resp_data_valid_i;
  assign rx_fetch_resp_last_mux         = rx_fetch_resp_last | wb_inject_fetch_resp_last_i;
  assign rx_fetch_resp_done_valid_mux   = rx_fetch_resp_done_valid | wb_inject_fetch_resp_done_valid_i;
  assign rx_fetch_resp_txn_id_mux       = wb_inject_fetch_resp_valid_i ? wb_inject_fetch_resp_txn_id_i : rx_fetch_resp_txn_id;
  assign rx_fetch_resp_node_id_mux      = wb_inject_fetch_resp_valid_i ? wb_inject_fetch_resp_node_id_i : rx_fetch_resp_node_id;
  assign rx_fetch_resp_consumer_node_id_mux = wb_inject_fetch_resp_valid_i ? wb_inject_fetch_resp_consumer_node_id_i : rx_fetch_resp_consumer_node_id;
`else
  assign comp_cmd_valid        = ctrl_cmd_valid;
  assign comp_cmd_node_id      = ctrl_cmd_node_id;
  assign comp_cmd_is_factor    = ctrl_cmd_is_factor;
  assign comp_cmd_is_ba_factor = ctrl_cmd_is_ba_factor;
  assign comp_cmd_dof          = ctrl_cmd_dof;
  assign comp_cmd_adj_count    = ctrl_cmd_adj_count;
  assign comp_cmd_state_words  = ctrl_cmd_state_words;
  assign comp_cmd_state_base   = ctrl_cmd_state_base;
  assign comp_cmd_neighbor_dofs = ctrl_cmd_neighbor_dofs;
  assign comp_cmd_msg_bases     = ctrl_cmd_msg_bases;
  assign comp_cmd_stream_messages = ctrl_cmd_stream_messages;
  assign comp_stream_msg_valid = ctrl_stream_msg_valid;
  assign comp_stream_msg_base = ctrl_stream_msg_base;
  assign comp_stream_msg_nbeats = ctrl_stream_msg_nbeats;
  assign ctrl_stream_msg_ready = comp_stream_msg_ready;
  assign ctrl_cmd_ready        = comp_cmd_ready;
  assign ctrl_wb_adj_count     = ctrl_wb_adj_count_ctrl;
  assign ctrl_wb_adj_is_local  = ctrl_wb_adj_is_local_ctrl;
  assign ctrl_wb_adj_neighbor_ids = ctrl_wb_adj_neighbor_ids_ctrl;
  assign ctrl_wb_adj_neighbor_xs  = ctrl_wb_adj_neighbor_xs_ctrl;
  assign ctrl_wb_adj_neighbor_ys  = ctrl_wb_adj_neighbor_ys_ctrl;

  // No injection in non-whitebox mode
  assign rx_fetch_resp_valid_mux        = rx_fetch_resp_valid;
  assign rx_fetch_resp_is_factor_mux    = rx_fetch_resp_is_factor;
  assign rx_fetch_resp_state_words_mux  = rx_fetch_resp_state_words;
  assign rx_fetch_resp_data_mux         = rx_fetch_resp_data;
  assign rx_fetch_resp_data_valid_mux   = rx_fetch_resp_data_valid;
  assign rx_fetch_resp_last_mux         = rx_fetch_resp_last;
  assign rx_fetch_resp_done_valid_mux   = rx_fetch_resp_done_valid;
  assign rx_fetch_resp_txn_id_mux       = rx_fetch_resp_txn_id;
  assign rx_fetch_resp_node_id_mux      = rx_fetch_resp_node_id;
  assign rx_fetch_resp_consumer_node_id_mux = rx_fetch_resp_consumer_node_id;
`endif

  gbp_pe_compute_subsystem #(
    .PHYSICAL_FMA_LANES_P(physical_fma_lanes_p)
  ) u_compute_subsystem (
    .clk(clk_i)
    ,.rst_n(rst_n)
    ,.region_clear_i(sys_region_clear_i)
    ,.cmd_valid_i(comp_cmd_valid)
    ,.cmd_ready_o(linear_cmd_ready)
    ,.cmd_node_id_i(comp_cmd_node_id)
    ,.cmd_is_factor_i(comp_cmd_is_factor)
    ,.cmd_is_ba_factor_i(comp_cmd_is_ba_factor)
    ,.cmd_dof_i(comp_cmd_dof)
    ,.cmd_adj_count_i(comp_cmd_adj_count)
    ,.cmd_state_words_i(comp_cmd_state_words)
    ,.cmd_state_base_i(comp_cmd_state_base)
    ,.cmd_neighbor_dofs_i(comp_cmd_neighbor_dofs)
    ,.cmd_msg_bases_i(comp_cmd_msg_bases)
    ,.cmd_stream_messages_i(comp_cmd_stream_messages)
    ,.stream_msg_valid_i(comp_stream_msg_valid)
    ,.stream_msg_ready_o(comp_stream_msg_ready)
    ,.stream_msg_base_i(comp_stream_msg_base)
    ,.stream_msg_nbeats_i(comp_stream_msg_nbeats)
    ,.ns_valid_i(1'b0)
    ,.ns_ready_o()
    ,.ns_data_i('0)
    ,.ns_last_i(1'b0)
    ,.spm_rd0_valid_o(comp_spm_rd0_valid)
    ,.spm_rd0_ready_i(comp_spm_rd0_ready)
    ,.spm_rd0_addr_o(comp_spm_rd0_addr)
    ,.spm_rd0_data_i(comp_spm_rd0_data)
    ,.spm_rd1_valid_o(comp_spm_rd1_valid)
    ,.spm_rd1_ready_i(comp_spm_rd1_ready)
    ,.spm_rd1_addr_o(comp_spm_rd1_addr)
    ,.spm_rd1_data_i(comp_spm_rd1_data)
    ,.spm_wr_valid_o(comp_spm_wr_valid)
    ,.spm_wr_ready_i(comp_spm_wr_ready)
    ,.spm_wr_addr_o(comp_spm_wr_addr)
    ,.spm_wr_data_o(comp_spm_wr_data)
    ,.spm_wr_wstrb_o(comp_spm_wr_wstrb)
    ,.done_valid_o(comp_done_valid)
    ,.done_ready_i(walker_done_ready)
    ,.done_node_id_o(comp_done_node_id)
    ,.done_is_factor_o(comp_done_is_factor)
    ,.batch_done_o(comp_batch_done)
    ,.idle_o(comp_idle)
  );

  // ========================================================================
  // Completed-node notification walker
  // ========================================================================
  logic wb_done_valid;
`ifdef GBP_WHITEBOX_TEST
  assign wb_done_valid = wb_force_done_valid_i | comp_done_valid;
`else
  assign wb_done_valid = comp_done_valid;
`endif

  completed_node_walker u_completed_node_walker (
    .clk_i(clk_i)
    ,.rst_n_i(rst_n)
    ,.done_valid_i(wb_done_valid)
    ,.done_ready_o(walker_done_ready)
    ,.done_node_id_i(comp_done_node_id)
    ,.done_is_factor_i(comp_done_is_factor)
    ,.done_generation_i('0)
    ,.my_x_i(my_x_gbp)
    ,.my_y_i(my_y_gbp)
    ,.spm_rd_valid_o(walker_spm_rd_valid)
    ,.spm_rd_ready_i(walker_spm_rd_ready)
    ,.spm_rd_addr_o(walker_spm_rd_addr)
    ,.spm_rd_data_i(walker_spm_rd_data)
    ,.notif_valid_o(walker_notif_valid)
    ,.notif_ready_i(walker_notif_is_local ? 1'b1 : tx_notif_ready)
    ,.notif_source_node_id_o(walker_notif_source_node_id)
    ,.notif_source_is_factor_o(walker_notif_source_is_factor)
    ,.notif_generation_o()
    ,.notif_target_node_id_o(walker_notif_target_node_id)
    ,.notif_target_x_o(walker_notif_target_x)
    ,.notif_target_y_o(walker_notif_target_y)
    ,.notif_edge_idx_o(walker_notif_edge_idx)
    ,.notif_target_is_local_o(walker_notif_is_local)
    ,.drain_done_o(walker_drain_done)
    ,.drain_node_id_o(walker_drain_node_id)
    ,.drain_is_factor_o(walker_drain_is_factor)
    ,.idle_o(writeback_idle)
    ,.fifo_count_o()
  );

  assign tx_notif_valid          = walker_notif_valid && !walker_notif_is_local;
  assign tx_notif_source_node_id = walker_notif_source_node_id;
  assign tx_notif_target_node_id = walker_notif_target_node_id;
  assign tx_notif_is_factor      = walker_notif_source_is_factor;
  assign tx_notif_target_x       = walker_notif_target_x;
  assign tx_notif_target_y       = walker_notif_target_y;
  assign local_affected_valid    = walker_notif_valid && walker_notif_is_local;
  assign local_affected_node_id  = walker_notif_target_node_id;

  // Reset fetch/scoreboard ownership when (and only when) the walker accepts
  // a completed node. Scheduler phase completion waits for drain_done.
  assign ctrl_reset_valid     = wb_done_valid && walker_done_ready;
  assign ctrl_reset_node_id   = comp_done_node_id;
  assign ctrl_reset_is_factor = comp_done_is_factor;
  assign ctrl_wb_done         = walker_drain_done;

  // ========================================================================
  // Memory Subsystem
  // ========================================================================
  // Client mapping:
  //   0: control (rd)
  //   1: compute rd0 (STATE)
  //   2: compute rd1 (STAGING)
  //   3: compute wr
  //   4: pull_server rd
  //   5: fetch wr
  //   6: reverse_index_lookup (rd)
  //   7: external DMA / loader (rd/wr)
  //   8: completed-node adjacency notification walker (rd)
  localparam int MEM_CLIENTS = 9;
  logic [MEM_CLIENTS-1:0]                 mem_rd_valid;
  logic [MEM_CLIENTS-1:0]                 mem_rd_ready;
  logic [MEM_CLIENTS-1:0][SPM_ADDR_W-1:0] mem_rd_addr;
  logic [MEM_CLIENTS-1:0][BEAT_BITS-1:0]  mem_rd_data;

  logic [MEM_CLIENTS-1:0]                 mem_wr_valid;
  logic [MEM_CLIENTS-1:0]                 mem_wr_ready;
  logic [MEM_CLIENTS-1:0][SPM_ADDR_W-1:0] mem_wr_addr;
  logic [MEM_CLIENTS-1:0][BEAT_BITS-1:0]  mem_wr_data;
  logic [MEM_CLIENTS-1:0][WSTRB_W-1:0]   mem_wr_wstrb;
  logic                                  mem_writes_idle;

  // The control subsystem knows when scheduling has ended.  A region may only
  // become externally quiescent once all PE-owned compute, fetch, writeback,
  // NoC TX, and SPM clients have also drained.  Client 7 is external DMA and
  // deliberately excluded: it is used after a region completes to store/load
  // images and must not create a circular wait with this status bit.
  wire pe_spm_idle_w = !(|mem_rd_valid[6:0]) && !mem_rd_valid[8]
                    && !(|mem_wr_valid[6:0]);
  assign sys_region_quiescent_o = ctrl_region_quiescent
                               && comp_idle
                               && fetch_idle
                               && writeback_idle
                               && !noc_tx_busy
                               && pe_spm_idle_w;

  logic                 ps_spm_rd_valid;
  logic                 ps_spm_rd_ready;
  logic [SPM_ADDR_W-1:0] ps_spm_rd_addr;
  logic [BEAT_BITS-1:0]  ps_spm_rd_data;

  assign mem_rd_valid[0] = ctrl_spm_rd_valid;
  assign ctrl_spm_rd_ready = mem_rd_ready[0];
  assign mem_rd_addr[0]  = ctrl_spm_rd_addr;
  assign ctrl_spm_rd_data  = mem_rd_data[0];

  assign mem_rd_valid[1] = comp_spm_rd0_valid;
  assign comp_spm_rd0_ready = mem_rd_ready[1];
  assign mem_rd_addr[1]  = comp_spm_rd0_addr;
  assign comp_spm_rd0_data  = mem_rd_data[1];

  assign mem_rd_valid[2] = comp_spm_rd1_valid;
  assign comp_spm_rd1_ready = mem_rd_ready[2];
  assign mem_rd_addr[2]  = comp_spm_rd1_addr;
  assign comp_spm_rd1_data  = mem_rd_data[2];

  assign mem_wr_valid[3] = comp_spm_wr_valid;
  assign comp_spm_wr_ready = mem_wr_ready[3];
  assign mem_wr_addr[3]  = comp_spm_wr_addr;
  assign mem_wr_data[3]  = comp_spm_wr_data;
  assign mem_wr_wstrb[3] = comp_spm_wr_wstrb;

  // Compute owns only the write client.  Tie its unused read request off so
  // the memory arbiter never observes an X-valued client request.
  assign mem_rd_valid[3] = 1'b0;
  assign mem_rd_addr[3]  = '0;

  // Client 4: pull_server (STATE read for serving remote fetches)
  assign mem_rd_valid[4] = ps_spm_rd_valid;
  assign ps_spm_rd_ready = mem_rd_ready[4];
  assign mem_rd_addr[4]  = ps_spm_rd_addr;
  assign ps_spm_rd_data  = mem_rd_data[4];

  // Fetch subsystem read port unused (pull_server handles local STATE reads)
  assign fetch_spm_rd_ready = 1'b0;
  assign fetch_spm_rd_data  = '0;

  // Fetch owns only the write client.
  assign mem_rd_valid[5] = 1'b0;
  assign mem_rd_addr[5]  = '0;

  assign mem_wr_valid[5] = fetch_spm_wr_valid;
  assign fetch_spm_wr_ready = mem_wr_ready[5];
  assign mem_wr_addr[5]  = fetch_spm_wr_addr;
  assign mem_wr_data[5]  = fetch_spm_wr_data;
  assign mem_wr_wstrb[5] = fetch_spm_wr_wstrb;

  // Client 6: reverse_index_lookup (META read for notification processing)
  logic                 ri_spm_rd_valid;
  logic                 ri_spm_rd_ready;
  logic [SPM_ADDR_W-1:0] ri_spm_rd_addr;
  logic [BEAT_BITS-1:0]  ri_spm_rd_data;

  assign mem_rd_valid[6] = ri_spm_rd_valid;
  assign ri_spm_rd_ready = mem_rd_ready[6];
  assign mem_rd_addr[6]  = ri_spm_rd_addr;
  assign ri_spm_rd_data  = mem_rd_data[6];
  assign mem_wr_valid[6] = 1'b0;
  assign mem_wr_addr[6]  = '0;
  assign mem_wr_data[6]  = '0;
  assign mem_wr_wstrb[6] = '0;

  // Control and compute-read clients do not issue writes.
  assign mem_wr_valid[0] = 1'b0;
  assign mem_wr_addr[0]  = '0;
  assign mem_wr_data[0]  = '0;
  assign mem_wr_wstrb[0] = '0;
  assign mem_wr_valid[1] = 1'b0;
  assign mem_wr_addr[1]  = '0;
  assign mem_wr_data[1]  = '0;
  assign mem_wr_wstrb[1] = '0;
  assign mem_wr_valid[2] = 1'b0;
  assign mem_wr_addr[2]  = '0;
  assign mem_wr_data[2]  = '0;
  assign mem_wr_wstrb[2] = '0;
  assign mem_wr_valid[4] = 1'b0;
  assign mem_wr_addr[4]  = '0;
  assign mem_wr_data[4]  = '0;
  assign mem_wr_wstrb[4] = '0;

  // Client 8: completed-node walker rereads the header and one adjacency
  // entry at a time.  It is intentionally separate from the control reader
  // so a long notification walk cannot retain metadata context state.
  assign mem_rd_valid[8] = walker_spm_rd_valid;
  assign walker_spm_rd_ready = mem_rd_ready[8];
  assign mem_rd_addr[8] = walker_spm_rd_addr;
  assign walker_spm_rd_data = mem_rd_data[8];
  assign mem_wr_valid[8] = 1'b0;
  assign mem_wr_addr[8] = '0;
  assign mem_wr_data[8] = '0;
  assign mem_wr_wstrb[8] = '0;

  // Client 7: external DMA / loader
  // One-entry write buffer removes the top-level combinational path from
  // dma_spm_wr_addr_i through SPM arbitration to dma_spm_wr_ready_o.
  logic                   dma_spm_wr_buf_valid_r;
  logic [SPM_ADDR_W-1:0]  dma_spm_wr_addr_r;
  logic [BEAT_BITS-1:0]   dma_spm_wr_data_r;
  logic [WSTRB_W-1:0]     dma_spm_wr_wstrb_r;

  assign dma_spm_wr_ready_o = !dma_spm_wr_buf_valid_r;

  always_ff @(posedge clk_i) begin
    if (reset_i) begin
      dma_spm_wr_buf_valid_r <= 1'b0;
      dma_spm_wr_addr_r      <= '0;
      dma_spm_wr_data_r      <= '0;
      dma_spm_wr_wstrb_r     <= '0;
    end else begin
      if (dma_spm_wr_buf_valid_r && mem_wr_ready[7]) begin
        dma_spm_wr_buf_valid_r <= 1'b0;
      end
      if (!dma_spm_wr_buf_valid_r && dma_spm_wr_valid_i) begin
        dma_spm_wr_buf_valid_r <= 1'b1;
        dma_spm_wr_addr_r      <= dma_spm_wr_addr_i;
        dma_spm_wr_data_r      <= dma_spm_wr_data_i;
        dma_spm_wr_wstrb_r     <= dma_spm_wr_wstrb_i;
      end
    end
  end

  assign mem_rd_valid[7] = dma_spm_rd_valid_i;
  assign dma_spm_rd_ready_o = mem_rd_ready[7];
  assign mem_rd_addr[7] = dma_spm_rd_addr_i;
  assign dma_spm_rd_data_o = mem_rd_data[7];
  assign mem_wr_valid[7] = dma_spm_wr_buf_valid_r;
  assign mem_wr_addr[7] = dma_spm_wr_addr_r;
  assign mem_wr_data[7] = dma_spm_wr_data_r;
  assign mem_wr_wstrb[7] = dma_spm_wr_wstrb_r;

  // ========================================================================
  // BA Reverse Index Lookup (full remote-source key)
  // ========================================================================
  logic ba_ri_error_valid;
  logic [EDGE_IDX_W-1:0] ba_ri_affected_edge_idx;
  ba_reverse_index_lookup u_ba_reverse_index_lookup (
    .clk_i(clk_i)
    ,.rst_n_i(rst_n)
    ,.lookup_valid_i(rx_notif_valid)
    ,.lookup_ready_o(rx_notif_ready)
    ,.source_x_i(X_CORD_W'(rx_notif_source_x))
    ,.source_y_i(Y_CORD_W'(rx_notif_source_y))
    ,.source_node_id_i(rx_notif_source_node_id)
    ,.source_is_factor_i(rx_notif_is_factor)
    ,.affected_valid_o(ri_affected_valid)
    ,.affected_ready_i(1'b1)  // node_scheduler queue always ready to accept
    ,.affected_local_id_o(ri_affected_local_id)
    ,.affected_edge_idx_o(ba_ri_affected_edge_idx)
    ,.error_valid_o(ba_ri_error_valid)
    ,.idle_o()
    ,.spm_rd_valid_o(ri_spm_rd_valid)
    ,.spm_rd_ready_i(ri_spm_rd_ready)
    ,.spm_rd_addr_o(ri_spm_rd_addr)
    ,.spm_rd_data_i(ri_spm_rd_data)
  );

  gbp_pe_memory_subsystem #(
    .NUM_CLIENTS(MEM_CLIENTS)
  ) u_memory_subsystem (
    .clk(clk_i)
    ,.rst_n(rst_n)
    ,.rd_valid_i(mem_rd_valid)
    ,.rd_ready_o(mem_rd_ready)
    ,.rd_addr_i(mem_rd_addr)
    ,.rd_data_o(mem_rd_data)
    ,.wr_valid_i(mem_wr_valid)
    ,.wr_ready_o(mem_wr_ready)
    ,.wr_addr_i(mem_wr_addr)
    ,.wr_data_i(mem_wr_data)
    ,.wr_wstrb_i(mem_wr_wstrb)
    ,.writes_idle_o(mem_writes_idle)
  );

  // ========================================================================
  // NoC fetch request mapping (fetch subsystem -> noc_adapter)
  // ========================================================================
  assign tx_fetch_req_valid           = fetch_tx_fetch_req_valid;
  assign tx_fetch_req_active_o        = tx_fetch_req_valid;
  assign tx_fetch_resp_active_o       = tx_fetch_resp_valid;
  assign fetch_tx_fetch_req_ready     = tx_fetch_req_ready;
  assign tx_fetch_req_target_node_id  = fetch_tx_fetch_req_target_node_id;
  assign tx_fetch_req_consumer_node_id= fetch_tx_fetch_req_consumer_node_id;
  assign tx_fetch_req_is_factor       = fetch_tx_fetch_req_is_factor;
  assign tx_fetch_req_target_x        = x_cord_width_p'(fetch_tx_fetch_req_target_x);
  assign tx_fetch_req_target_y        = y_cord_width_p'(fetch_tx_fetch_req_target_y);
  assign tx_fetch_req_txn_id          = fetch_tx_fetch_req_txn_id;
  assign tx_fetch_req_ba_snapshot     = fetch_tx_fetch_req_ba_snapshot;
  assign tx_fetch_req_store_idx       = fetch_tx_fetch_req_store_idx;

  // ========================================================================
  // Pull Server — serves FETCH_REQUEST from other PEs
  // ========================================================================
  pull_server u_pull_server (
    .clk_i(clk_i)
    ,.rst_n_i(rst_n)
    ,.req_valid_i(rx_fetch_req_valid)
    ,.req_ready_o(rx_fetch_req_ready)
    ,.req_target_node_id_i(rx_fetch_req_target_node_id)
    ,.req_consumer_node_id_i(rx_fetch_req_consumer_node_id)
    ,.req_is_factor_i(rx_fetch_req_is_factor)
    ,.req_fetch_src_x_i(X_CORD_W'(rx_fetch_req_src_x))
    ,.req_fetch_src_y_i(Y_CORD_W'(rx_fetch_req_src_y))
    ,.req_txn_id_i(rx_fetch_req_txn_id)
    ,.req_ba_snapshot_i(rx_fetch_req_ba_snapshot)
    ,.spm_rd_valid_o(ps_spm_rd_valid)
    ,.spm_rd_addr_o(ps_spm_rd_addr)
    ,.spm_rd_ready_i(ps_spm_rd_ready)
    ,.spm_rd_data_i(ps_spm_rd_data)
    ,.tx_fetch_resp_valid_o(tx_fetch_resp_valid)
    ,.tx_fetch_resp_ready_i(tx_fetch_resp_ready)
    ,.tx_fetch_resp_node_id_o(tx_fetch_resp_node_id)
    ,.tx_fetch_resp_consumer_node_id_o(tx_fetch_resp_consumer_node_id)
    ,.tx_fetch_resp_target_x_o(tx_fetch_resp_target_x)
    ,.tx_fetch_resp_target_y_o(tx_fetch_resp_target_y)
    ,.tx_fetch_resp_is_factor_o(tx_fetch_resp_is_factor)
    ,.tx_fetch_resp_state_words_o(tx_fetch_resp_state_words)
    ,.tx_fetch_resp_data_o(tx_fetch_resp_data)
    ,.tx_fetch_resp_data_valid_o(tx_fetch_resp_data_valid)
    ,.tx_fetch_resp_last_o(tx_fetch_resp_last)
    ,.tx_fetch_resp_txn_id_o(tx_fetch_resp_txn_id)
  );

  // System-visible completion is a retirement event.  The compute completion
  // may precede the final SPM write becoming observable to transition DMA;
  // walker drain is also the commit point used by Region phase control.
  assign sys_done_valid_o     = walker_drain_done;
  assign sys_done_node_id_o   = walker_drain_node_id;
  assign sys_done_is_factor_o = walker_drain_is_factor;
  assign sys_spm_writes_idle_o = mem_writes_idle;

  // ========================================================================
  // Barrier (unused)
  // ========================================================================
  assign barrier_data_o = 1'b0;
  assign barrier_src_r_o = '0;
  assign barrier_dest_r_o = '0;

  // ========================================================================
  // Unused signals
  // ========================================================================
  logic unused_signals;
  assign unused_signals = barrier_data_i | debug_p | dmem_size_p | ipoly_hashing_p
    | ^pod_x_i | ^pod_y_i;

endmodule
