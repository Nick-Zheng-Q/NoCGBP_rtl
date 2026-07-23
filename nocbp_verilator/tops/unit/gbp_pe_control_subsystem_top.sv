// gbp_pe_control_subsystem_top.sv
// Unit-test wrapper for control subsystem.
// Provides a fake SPM that returns a simple NodeHeader + AdjEntries.

module gbp_pe_control_subsystem_top (
    input logic clk
    , input logic rst_n

    // Backdoor controls
    , input logic        wb_done_i
    , input logic        comp_cmd_ready_i
    , input logic        adj_ready_i
    , input logic        local_ready_i
    , input logic        stream_msg_ready_i

    // External start instruction
    , input logic        start_valid_i
    , output logic       start_ready_o
    , input logic [gbp_pkg::NODE_ID_W-1:0] start_node_id_i
    , input logic        start_is_factor_i

    // Outputs to observe
    , output logic       comp_cmd_valid_o
    , output logic [gbp_pkg::NODE_ID_W-1:0] comp_cmd_node_id_o
    , output logic       comp_cmd_is_factor_o
    , output logic       comp_cmd_is_ba_factor_o
    , output logic [gbp_pkg::DOF_W-1:0]     comp_cmd_dof_o
    , output logic [gbp_pkg::NODE_ADJ_COUNT_W-1:0] comp_cmd_adj_count_o
    , output logic [gbp_pkg::STATE_WORDS_W-1:0] comp_cmd_state_words_o
    , output logic [gbp_pkg::SPM_ADDR_W-1:0]  comp_cmd_state_base_o
    , output logic       comp_cmd_stream_messages_o
    , output logic       stream_msg_valid_o
    , output logic [gbp_pkg::SPM_ADDR_W-1:0] stream_msg_base_o
    , output logic [15:0] stream_msg_nbeats_o

    , output logic       adj_valid_o
    , output logic [gbp_pkg::NODE_ID_W-1:0] adj_neighbor_id_o
    , output logic [gbp_pkg::X_CORD_W-1:0]  adj_neighbor_x_o
    , output logic [gbp_pkg::Y_CORD_W-1:0]  adj_neighbor_y_o
    , output logic       adj_is_local_o
    , output logic       adj_last_o
    , output logic [gbp_pkg::NODE_ADJ_COUNT_W-1:0] adj_edge_idx_o

    , output logic       local_valid_o
    , output logic [gbp_pkg::FP32_W-1:0]   local_data_o
    , output logic       local_last_o

    , output logic [gbp_pkg::MAX_ADJ_COUNT-1:0][gbp_pkg::DOF_W-1:0] comp_cmd_neighbor_dofs_o
    , output logic [gbp_pkg::NODE_ADJ_COUNT_W-1:0] wb_adj_count_o
    , output logic       phase_factor_first_o
    , output logic       phase_switch_pulse_o
    , output logic       no_schedulable_nodes_o
    , output logic [gbp_pkg::NUM_NODES_PER_PE-1:0] visited_mask_o
    , output logic [gbp_pkg::SPM_ADDR_W-1:0] debug_spm_rd_addr_o
    , output logic [gbp_pkg::NODE_ID_W-1:0] debug_sched_node_id_o
);

  // Fake SPM: combinational responses based on address
  logic                  spm_rd_valid;
  logic [gbp_pkg::SPM_ADDR_W-1:0] spm_rd_addr;
  logic                  spm_rd_ready;
  logic [gbp_pkg::BEAT_BITS-1:0]  spm_rd_data;
  logic remote_base_valid;
  logic [gbp_pkg::NODE_ID_W-1:0] last_start_node_r;
  logic [gbp_pkg::NODE_ID_W-1:0] last_cmd_node_r;
  logic last_cmd_is_factor_r;

  assign spm_rd_ready = 1'b1; // SPM always ready for reads
  always_comb begin
    spm_rd_data = '0;
    case (spm_rd_addr)
      gbp_pkg::SPM_ADDR_W'(0),
      gbp_pkg::SPM_ADDR_W'(2),
      gbp_pkg::SPM_ADDR_W'(128),
      gbp_pkg::SPM_ADDR_W'(160),
      gbp_pkg::SPM_ADDR_W'(256): begin
        // NodeHeader: node_id=1, dof=3, adj_count=2, adj_base=4, state_base=8, state_words=2
        spm_rd_data[gbp_pkg::NODE_ID_W-1:0] = gbp_pkg::NODE_ID_W'(1);
        spm_rd_data[gbp_pkg::NODE_ID_W+gbp_pkg::DOF_W-1:gbp_pkg::NODE_ID_W] = gbp_pkg::DOF_W'(3);
        spm_rd_data[gbp_pkg::NODE_ID_W+gbp_pkg::DOF_W+gbp_pkg::ADJ_COUNT_W-1:gbp_pkg::NODE_ID_W+gbp_pkg::DOF_W] = gbp_pkg::ADJ_COUNT_W'(2);
        spm_rd_data[gbp_pkg::NODE_ID_W+gbp_pkg::DOF_W+gbp_pkg::ADJ_COUNT_W+gbp_pkg::SPM_ADDR_W-1:gbp_pkg::NODE_ID_W+gbp_pkg::DOF_W+gbp_pkg::ADJ_COUNT_W] = gbp_pkg::SPM_ADDR_W'(16);
        spm_rd_data[gbp_pkg::NODE_ID_W+gbp_pkg::DOF_W+gbp_pkg::ADJ_COUNT_W+2*gbp_pkg::SPM_ADDR_W-1:gbp_pkg::NODE_ID_W+gbp_pkg::DOF_W+gbp_pkg::ADJ_COUNT_W+gbp_pkg::SPM_ADDR_W] = gbp_pkg::SPM_ADDR_W'(8);
        spm_rd_data[gbp_pkg::NODE_ID_W+gbp_pkg::DOF_W+gbp_pkg::ADJ_COUNT_W+2*gbp_pkg::SPM_ADDR_W+gbp_pkg::STATE_WORDS_W-1:gbp_pkg::NODE_ID_W+gbp_pkg::DOF_W+gbp_pkg::ADJ_COUNT_W+2*gbp_pkg::SPM_ADDR_W] = gbp_pkg::STATE_WORDS_W'(2);
      end
      gbp_pkg::SPM_ADDR_W'(16): begin
        // AdjEntry[0]: neighbor_id=2, x=1, y=0 (local)
        spm_rd_data[gbp_pkg::NODE_ID_W-1:0] = gbp_pkg::NODE_ID_W'(2);
        spm_rd_data[gbp_pkg::NODE_ID_W+gbp_pkg::X_CORD_W-1:gbp_pkg::NODE_ID_W] = gbp_pkg::X_CORD_W'(1);
        spm_rd_data[gbp_pkg::NODE_ID_W+gbp_pkg::X_CORD_W+gbp_pkg::Y_CORD_W-1:gbp_pkg::NODE_ID_W+gbp_pkg::X_CORD_W] = gbp_pkg::Y_CORD_W'(0);
      end
      gbp_pkg::SPM_ADDR_W'(18): begin
        // AdjEntry[1]: neighbor_id=3, x=2, y=1 (remote)
        spm_rd_data[gbp_pkg::NODE_ID_W-1:0] = gbp_pkg::NODE_ID_W'(3);
        spm_rd_data[gbp_pkg::NODE_ID_W+gbp_pkg::X_CORD_W-1:gbp_pkg::NODE_ID_W] = gbp_pkg::X_CORD_W'(2);
        spm_rd_data[gbp_pkg::NODE_ID_W+gbp_pkg::X_CORD_W+gbp_pkg::Y_CORD_W-1:gbp_pkg::NODE_ID_W+gbp_pkg::X_CORD_W] = gbp_pkg::Y_CORD_W'(1);
      end
      gbp_pkg::SPM_ADDR_W'(8), gbp_pkg::SPM_ADDR_W'(9): begin
        // State words (lower 32b = FP32 value = address)
        spm_rd_data[31:0] = 32'(spm_rd_addr);
      end
      gbp_pkg::SPM_ADDR_W'(4): begin
        // Neighbor NodeHeader for local neighbor id=2: state_base=8, state_words=2
        spm_rd_data[gbp_pkg::NODE_ID_W-1:0] = gbp_pkg::NODE_ID_W'(2);
        spm_rd_data[gbp_pkg::NODE_ID_W+gbp_pkg::DOF_W+gbp_pkg::ADJ_COUNT_W+2*gbp_pkg::SPM_ADDR_W-1:gbp_pkg::NODE_ID_W+gbp_pkg::DOF_W+gbp_pkg::ADJ_COUNT_W+gbp_pkg::SPM_ADDR_W] = gbp_pkg::SPM_ADDR_W'(8);
        spm_rd_data[gbp_pkg::NODE_ID_W+gbp_pkg::DOF_W+gbp_pkg::ADJ_COUNT_W+2*gbp_pkg::SPM_ADDR_W+gbp_pkg::STATE_WORDS_W-1:gbp_pkg::NODE_ID_W+gbp_pkg::DOF_W+gbp_pkg::ADJ_COUNT_W+2*gbp_pkg::SPM_ADDR_W] = gbp_pkg::STATE_WORDS_W'(2);
      end
      default: spm_rd_data = '0;
    endcase

    // High-degree variable node 300 has nine local neighbors.  This isolates
    // the dynamic descriptor path from the legacy eight-entry command arrays.
    if (spm_rd_addr == gbp_pkg::SPM_ADDR_W'(600)) begin
      spm_rd_data = gbp_pkg::pack_node_header(
          gbp_pkg::NODE_ID_W'(300), gbp_pkg::DOF_W'(3),
          gbp_pkg::NODE_ADJ_COUNT_W'(9), gbp_pkg::SPM_ADDR_W'(1024),
          gbp_pkg::SPM_ADDR_W'(1100), gbp_pkg::STATE_WORDS_W'(2), 1'b0);
    end else if (spm_rd_addr == gbp_pkg::SPM_ADDR_W'(602)) begin
      spm_rd_data = gbp_pkg::pack_node_header(
          gbp_pkg::NODE_ID_W'(301), gbp_pkg::DOF_W'(3),
          gbp_pkg::NODE_ADJ_COUNT_W'(287), gbp_pkg::SPM_ADDR_W'(2048),
          gbp_pkg::SPM_ADDR_W'(6100), gbp_pkg::STATE_WORDS_W'(2), 1'b0);
    end else if ((spm_rd_addr >= gbp_pkg::SPM_ADDR_W'(800))
                 && (spm_rd_addr <= gbp_pkg::SPM_ADDR_W'(816))
                 && !spm_rd_addr[0]) begin
      spm_rd_data = gbp_pkg::pack_node_header(
          gbp_pkg::NODE_ID_W'(400 + ((spm_rd_addr - gbp_pkg::SPM_ADDR_W'(800)) >> 1)),
          gbp_pkg::DOF_W'(3), '0, '0,
          gbp_pkg::SPM_ADDR_W'(1200), gbp_pkg::STATE_WORDS_W'(2), 1'b0);
    end else if ((spm_rd_addr >= gbp_pkg::SPM_ADDR_W'(1200))
                 && (spm_rd_addr <= gbp_pkg::SPM_ADDR_W'(1772))
                 && !spm_rd_addr[0]) begin
      spm_rd_data = gbp_pkg::pack_node_header(
          gbp_pkg::NODE_ID_W'(600 + ((spm_rd_addr - gbp_pkg::SPM_ADDR_W'(1200)) >> 1)),
          gbp_pkg::DOF_W'(3), '0, '0,
          gbp_pkg::SPM_ADDR_W'(6000), gbp_pkg::STATE_WORDS_W'(2), 1'b0);
    end else if ((spm_rd_addr >= gbp_pkg::SPM_ADDR_W'(1024))
                 && (spm_rd_addr <= gbp_pkg::SPM_ADDR_W'(1040))
                 && !spm_rd_addr[0]) begin
      spm_rd_data[gbp_pkg::NODE_ID_W-1:0] = gbp_pkg::NODE_ID_W'(400 + ((spm_rd_addr - gbp_pkg::SPM_ADDR_W'(1024)) >> 1));
      spm_rd_data[gbp_pkg::NODE_ID_W +: gbp_pkg::X_CORD_W] = gbp_pkg::X_CORD_W'(1);
      spm_rd_data[gbp_pkg::NODE_ID_W + gbp_pkg::X_CORD_W +: gbp_pkg::Y_CORD_W] = gbp_pkg::Y_CORD_W'(0);
      spm_rd_data[gbp_pkg::NODE_ID_W + gbp_pkg::X_CORD_W + gbp_pkg::Y_CORD_W +: gbp_pkg::DOF_W] = gbp_pkg::DOF_W'(3);
      spm_rd_data[gbp_pkg::NODE_ID_W + gbp_pkg::X_CORD_W + gbp_pkg::Y_CORD_W + gbp_pkg::DOF_W +: gbp_pkg::NODE_ADJ_COUNT_W] =
          gbp_pkg::NODE_ADJ_COUNT_W'((spm_rd_addr - gbp_pkg::SPM_ADDR_W'(1024)) >> 1);
    end else if ((spm_rd_addr >= gbp_pkg::SPM_ADDR_W'(2048))
                 && (spm_rd_addr <= gbp_pkg::SPM_ADDR_W'(2620))
                 && !spm_rd_addr[0]) begin
      spm_rd_data[gbp_pkg::NODE_ID_W-1:0] = gbp_pkg::NODE_ID_W'(600 + ((spm_rd_addr - gbp_pkg::SPM_ADDR_W'(2048)) >> 1));
      spm_rd_data[gbp_pkg::NODE_ID_W +: gbp_pkg::X_CORD_W] = gbp_pkg::X_CORD_W'(1);
      spm_rd_data[gbp_pkg::NODE_ID_W + gbp_pkg::X_CORD_W +: gbp_pkg::Y_CORD_W] = gbp_pkg::Y_CORD_W'(0);
      spm_rd_data[gbp_pkg::NODE_ID_W + gbp_pkg::X_CORD_W + gbp_pkg::Y_CORD_W +: gbp_pkg::DOF_W] = gbp_pkg::DOF_W'(3);
      spm_rd_data[gbp_pkg::NODE_ID_W + gbp_pkg::X_CORD_W + gbp_pkg::Y_CORD_W + gbp_pkg::DOF_W +: gbp_pkg::NODE_ADJ_COUNT_W] =
          gbp_pkg::NODE_ADJ_COUNT_W'((spm_rd_addr - gbp_pkg::SPM_ADDR_W'(2048)) >> 1);
    end
  end

  gbp_pe_control_subsystem #(
    .EXPLICIT_START_ONLY(1'b1)
  ) u_dut (
    .clk(clk)
    ,.rst_n(rst_n)
    ,.start_valid_i(start_valid_i)
    ,.start_ready_o(start_ready_o)
    ,.start_node_id_i(start_node_id_i)
    ,.start_is_factor_i(start_is_factor_i)
    ,.range_start_valid_i(1'b0)
    ,.range_start_ready_o()
    ,.range_start_base_node_id_i('0)
    ,.range_start_count_i('0)
    ,.range_start_is_factor_i(1'b0)
    ,.range_seed_busy_o()
    ,.range_seed_done_o()
    ,.bitmap_wr_valid_i(1'b0)
    ,.bitmap_wr_ready_o()
    ,.bitmap_wr_is_factor_i(1'b0)
    ,.bitmap_wr_next_i(1'b0)
    ,.bitmap_wr_chunk_idx_i('0)
    ,.bitmap_wr_data_i('0)
    ,.bitmap_wr_mask_i('0)
    ,.region_start_i(1'b0)
    ,.region_clear_i(1'b0)
    ,.region_k_local_i('0)
    ,.region_active_o()
    ,.region_factor_done_o()
    ,.region_variable_done_o()
    ,.region_final_round_o()
    ,.region_done_o()
    ,.region_quiescent_o()
    ,.wb_done_i(wb_done_i)
    ,.cmd_valid_o(comp_cmd_valid_o)
    ,.cmd_ready_i(comp_cmd_ready_i)
    ,.cmd_node_id_o(comp_cmd_node_id_o)
    ,.cmd_is_factor_o(comp_cmd_is_factor_o)
    ,.cmd_is_ba_factor_o(comp_cmd_is_ba_factor_o)
    ,.cmd_dof_o(comp_cmd_dof_o)
    ,.cmd_adj_count_o(comp_cmd_adj_count_o)
    ,.cmd_state_words_o(comp_cmd_state_words_o)
    ,.cmd_state_base_o(comp_cmd_state_base_o)
    ,.cmd_neighbor_dofs_o(comp_cmd_neighbor_dofs_o)
    ,.cmd_msg_bases_o()
    ,.cmd_stream_messages_o(comp_cmd_stream_messages_o)
    ,.stream_msg_valid_o(stream_msg_valid_o)
    ,.stream_msg_ready_i(stream_msg_ready_i)
    ,.stream_msg_base_o(stream_msg_base_o)
    ,.stream_msg_nbeats_o(stream_msg_nbeats_o)
    ,.wb_adj_count_o(wb_adj_count_o)
    ,.wb_adj_neighbor_ids_o()
    ,.wb_adj_neighbor_xs_o()
    ,.wb_adj_neighbor_ys_o()
    ,.wb_adj_is_local_o()
    ,.adj_valid_o(adj_valid_o)
    ,.adj_ready_i(adj_ready_i)
    ,.adj_neighbor_id_o(adj_neighbor_id_o)
    ,.adj_neighbor_x_o(adj_neighbor_x_o)
    ,.adj_neighbor_y_o(adj_neighbor_y_o)
    ,.adj_is_local_o(adj_is_local_o)
    ,.adj_last_o(adj_last_o)
    ,.adj_edge_idx_o(adj_edge_idx_o)
    ,.adj_msg_slot_o()
    ,.adj_neighbor_dof_o()
    ,.adj_current_node_id_o()
    ,.adj_current_is_factor_o()
    ,.adj_current_is_ba_factor_o()
    ,.remote_base_valid_i(remote_base_valid)
    ,.remote_base_consumer_node_id_i((last_start_node_r != '0) ? last_start_node_r : comp_cmd_node_id_o)
    ,.remote_base_edge_idx_i(adj_edge_idx_o)
    ,.remote_base_addr_i(gbp_pkg::SPM_ADDR_W'(gbp_pkg::STAGING_BASE_WORD))
    ,.remote_message_valid_i(1'b0)
    ,.remote_message_ready_o()
    ,.remote_message_consumer_node_id_i('0)
    ,.remote_message_edge_idx_i('0)
    ,.remote_message_base_addr_i('0)
    ,.node_ready_i({gbp_pkg::NUM_NODES_PER_PE{1'b1}})
    ,.affected_valid_i(1'b0)
    ,.affected_local_id_i('0)
    ,.reset_valid_i(wb_done_i)
    ,.reset_node_id_i(last_cmd_node_r)
    ,.reset_is_factor_i(last_cmd_is_factor_r)
    ,.wb_ms_cmd_valid_i(1'b0)
    ,.wb_ms_cmd_node_id_i('0)
    ,.wb_ms_cmd_is_factor_i(1'b0)
    ,.wb_lr_valid_i(1'b0)
    ,.wb_lr_state_base_i('0)
    ,.wb_lr_state_words_i('0)
    ,.wb_lr_neighbor_id_i('0)
    ,.spm_rd_valid_o(spm_rd_valid)
    ,.spm_rd_ready_i(spm_rd_ready)
    ,.spm_rd_addr_o(spm_rd_addr)
    ,.spm_rd_data_i(spm_rd_data)
    ,.local_valid_o(local_valid_o)
    ,.local_ready_i(local_ready_i)
    ,.local_data_o(local_data_o)
    ,.local_last_o(local_last_o)
    ,.my_x_i(gbp_pkg::X_CORD_W'(1))
    ,.my_y_i(gbp_pkg::Y_CORD_W'(0))
  );

  assign phase_factor_first_o = u_dut.u_phase_controller.phase_factor_first_o;
  assign phase_switch_pulse_o = u_dut.u_phase_controller.phase_switch_pulse_o;
  assign no_schedulable_nodes_o = u_dut.u_node_scheduler.no_schedulable_nodes_o;
  assign visited_mask_o = '0;
  assign debug_spm_rd_addr_o = spm_rd_addr;
  assign debug_sched_node_id_o = u_dut.u_node_scheduler.sched_node_id_o;
  assign remote_base_valid = adj_valid_o && !adj_is_local_o;
  always_ff @(posedge clk) begin
    if (!rst_n) begin
      last_start_node_r <= '0;
      last_cmd_node_r <= '0;
      last_cmd_is_factor_r <= 1'b0;
    end else begin
      if (start_valid_i && start_ready_o) begin
        last_start_node_r <= start_node_id_i;
      end
      if (comp_cmd_valid_o && comp_cmd_ready_i) begin
        last_cmd_node_r <= comp_cmd_node_id_o;
        last_cmd_is_factor_r <= comp_cmd_is_factor_o;
      end
    end
  end

endmodule
