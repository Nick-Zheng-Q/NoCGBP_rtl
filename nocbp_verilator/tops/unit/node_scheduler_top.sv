// node_scheduler_top.sv
// Unit test wrapper for node_scheduler

module node_scheduler_top #(
    parameter int NUM_NODES = 1024,
    parameter int NODE_ID_W = 10,
    parameter int VAR_NODE_BASE = 128,
    parameter int FAC_NODE_BASE = 512,
    parameter int LOCAL_VAR_CAP = FAC_NODE_BASE - VAR_NODE_BASE,
    parameter int LOCAL_FAC_CAP = NUM_NODES - FAC_NODE_BASE
) (
    input  logic clk,
    input  logic rst_n,
    input  logic phase_factor_first_i,
    input  logic phase_switch_i,
    input  logic clear_i,
    input  logic enable_i,
    input  logic affected_valid_i,
    output logic affected_ready_o,
    input  logic [NODE_ID_W-1:0] affected_local_id_i,
    input  logic affected_is_factor_i,
    input  logic affected_force_fifo_i,
    input  logic bitmap_wr_valid_i,
    output logic bitmap_wr_ready_o,
    input  logic bitmap_wr_is_factor_i,
    input  logic bitmap_wr_next_i,
    input  logic [7:0] bitmap_wr_chunk_idx_i,
    input  logic [63:0] bitmap_wr_data_i,
    input  logic [63:0] bitmap_wr_mask_i,
    input  logic sched_ready_i,
    output logic sched_valid_o,
    output logic [NODE_ID_W-1:0] sched_node_id_o,
    output logic sched_is_factor_o,
    output logic no_schedulable_nodes_o,
    output logic has_any_pending_o,
    output logic pending_q_overflow_o
);

  node_scheduler #(
    .NUM_NODES(NUM_NODES),
    .NODE_ID_W(NODE_ID_W),
    .LOCAL_VAR_CAP(LOCAL_VAR_CAP),
    .LOCAL_FAC_CAP(LOCAL_FAC_CAP),
    .VAR_NODE_BASE(VAR_NODE_BASE),
    .FAC_NODE_BASE(FAC_NODE_BASE),
    .PENDING_Q_DEPTH(16),
    .SCHED_SCAN_COUNT(8)
  ) dut (
    .clk_i(clk),
    .rst_n_i(rst_n),
    .phase_factor_first_i(phase_factor_first_i),
    .phase_switch_i(phase_switch_i),
    .clear_i(clear_i),
    .enable_i(enable_i),
    .affected_valid_i(affected_valid_i),
    .affected_ready_o(affected_ready_o),
    .affected_local_id_i(affected_local_id_i),
    .affected_is_factor_i(affected_is_factor_i),
    .affected_force_fifo_i(affected_force_fifo_i),
    .bitmap_wr_valid_i(bitmap_wr_valid_i),
    .bitmap_wr_ready_o(bitmap_wr_ready_o),
    .bitmap_wr_is_factor_i(bitmap_wr_is_factor_i),
    .bitmap_wr_next_i(bitmap_wr_next_i),
    .bitmap_wr_chunk_idx_i(bitmap_wr_chunk_idx_i),
    .bitmap_wr_data_i(bitmap_wr_data_i),
    .bitmap_wr_mask_i(bitmap_wr_mask_i),
    .sched_ready_i(sched_ready_i),
    .sched_valid_o(sched_valid_o),
    .sched_node_id_o(sched_node_id_o),
    .sched_is_factor_o(sched_is_factor_o),
    .no_schedulable_nodes_o(no_schedulable_nodes_o),
    .has_any_pending_o(has_any_pending_o),
    .pending_q_overflow_o(pending_q_overflow_o)
  );

endmodule
