// control_subsystem_top.sv
// Integration test top for Control Subsystem:
// phase_controller + node_scheduler + metadata_scanner

module control_subsystem_top #(
    parameter int NUM_NODES = 64,
    parameter int NODE_ID_W = 6
) (
    input  logic clk,
    input  logic rst_n,

    // Mocked inputs
    input  logic [NUM_NODES-1:0] node_ready,
    input  logic seed_valid,
    output logic seed_ready,
    input  logic [NODE_ID_W-1:0] seed_node_id,
    input  logic seed_is_factor,
    input  logic wb_done,
    input  logic spm_rd_ready,
    input  logic [63:0] spm_rd_data,
    input  logic adj_ready,
    input  logic [5:0] my_x,
    input  logic [4:0] my_y,

    // Outputs
    output logic spm_rd_valid,
    output logic [17:0] spm_rd_addr,
    output logic adj_valid,
    output logic [9:0] adj_neighbor_id,
    output logic [5:0] adj_neighbor_x,
    output logic [4:0] adj_neighbor_y,
    output logic adj_is_local,
    output logic adj_last,
    output logic [3:0] adj_edge_idx,
    output logic info_valid,
    output logic [3:0] info_dof,
    output logic [3:0] info_adj_count,
    output logic [17:0] info_state_base,
    output logic [5:0] info_state_words,
    output logic phase_factor_first,
    output logic phase_switch_pulse,
    output logic sched_valid,
    output logic [NODE_ID_W-1:0] sched_node_id,
    output logic sched_is_factor,
    output logic no_schedulable_nodes
);

  logic rst_i;
  assign rst_i = ~rst_n;

  // Internal signals
  logic sched_ready;

  logic scheduler_has_any_pending;
  logic phase_had_pending_r;
  logic phase_no_schedulable;

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      phase_had_pending_r <= 1'b0;
    end else if (phase_switch_pulse) begin
      phase_had_pending_r <= 1'b0;
    end else if (scheduler_has_any_pending) begin
      phase_had_pending_r <= 1'b1;
    end
  end

  assign phase_no_schedulable = no_schedulable_nodes && phase_had_pending_r;

  // Phase Controller
  phase_controller u_phase_controller (
    .clk_i(clk),
    .rst_n_i(rst_n),
    .sched_valid_i(sched_valid),
    .no_schedulable_nodes_i(phase_no_schedulable),
    .wb_done_i(wb_done),
    .phase_factor_first_o(phase_factor_first),
    .phase_switch_pulse_o(phase_switch_pulse)
  );

  // Node Scheduler
  node_scheduler #(
    .NUM_NODES(NUM_NODES),
    .NODE_ID_W(NODE_ID_W)
  ) u_node_scheduler (
    .clk_i(clk),
    .rst_n_i(rst_n),
    .phase_factor_first_i(phase_factor_first),
    .phase_switch_i(phase_switch_pulse),
    .clear_i(1'b0),
    .enable_i(1'b1),
    .affected_valid_i(seed_valid),
    .affected_ready_o(seed_ready),
    .affected_local_id_i(seed_node_id),
    .affected_is_factor_i(seed_is_factor),
    .affected_force_fifo_i(1'b1),
    .bitmap_wr_valid_i(1'b0),
    .bitmap_wr_ready_o(),
    .bitmap_wr_is_factor_i(1'b0),
    .bitmap_wr_next_i(1'b0),
    .bitmap_wr_chunk_idx_i('0),
    .bitmap_wr_data_i('0),
    .bitmap_wr_mask_i('0),
    .sched_ready_i(sched_ready),
    .sched_valid_o(sched_valid),
    .sched_node_id_o(sched_node_id),
    .sched_is_factor_o(sched_is_factor),
    .no_schedulable_nodes_o(no_schedulable_nodes),
    .has_any_pending_o(scheduler_has_any_pending),
    .pending_q_overflow_o()
  );

  wire unused_node_ready = ^node_ready;

  // Metadata Scanner
  metadata_scanner u_metadata_scanner (
    .clk_i(clk),
    .rst_n_i(rst_n),
    .cmd_valid_i(sched_valid),
    .cmd_node_id_i(sched_node_id),
    .cmd_is_factor_i(sched_is_factor),
    .cmd_ready_o(sched_ready),
    .spm_rd_valid_o(spm_rd_valid),
    .spm_rd_addr_o(spm_rd_addr),
    .spm_rd_ready_i(spm_rd_ready),
    .spm_rd_data_i(spm_rd_data),
    .adj_valid_o(adj_valid),
    .adj_ready_i(adj_ready),
    .adj_neighbor_id_o(adj_neighbor_id),
    .adj_neighbor_x_o(adj_neighbor_x),
    .adj_neighbor_y_o(adj_neighbor_y),
    .adj_is_local_o(adj_is_local),
    .adj_last_o(adj_last),
    .adj_edge_idx_o(adj_edge_idx),
    .info_valid_o(info_valid),
    .info_dof_o(info_dof),
    .info_adj_count_o(info_adj_count),
    .info_state_base_o(info_state_base),
    .info_state_words_o(info_state_words),
    .info_is_ba_factor_o(),
    .my_x_i(my_x),
    .my_y_i(my_y)
  );

endmodule
