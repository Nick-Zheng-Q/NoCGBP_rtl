module completed_node_walker_top
  import gbp_pkg::*;
(
    input logic clk,
    input logic rst_n,
    input logic done_valid_i,
    output logic done_ready_o,
    input logic [NODE_ID_W-1:0] done_node_id_i,
    input logic done_is_factor_i,
    input logic [7:0] done_generation_i,
    input logic notif_ready_i,
    output logic notif_valid_o,
    output logic [NODE_ID_W-1:0] notif_source_node_id_o,
    output logic notif_source_is_factor_o,
    output logic [7:0] notif_generation_o,
    output logic [NODE_ID_W-1:0] notif_target_node_id_o,
    output logic [NODE_ADJ_COUNT_W-1:0] notif_edge_idx_o,
    output logic idle_o,
    output logic [4:0] fifo_count_o
);
  logic spm_rd_valid;
  logic [SPM_ADDR_W-1:0] spm_rd_addr;
  logic [BEAT_BITS-1:0] spm_rd_data;
  logic [NODE_ADJ_COUNT_W-1:0] edge_idx_w;

  always_comb begin
    spm_rd_data = '0;
    if (spm_rd_addr == SPM_ADDR_W'(34)) begin
      spm_rd_data = pack_node_header(NODE_ID_W'(17), DOF_W'(3), 11'd287,
                                     SPM_ADDR_W'(16'h0200), SPM_ADDR_W'(16'h0800),
                                     STATE_WORDS_W'(22), 1'b0);
    end else if (spm_rd_addr[0] == 1'b0 && spm_rd_addr < SPM_ADDR_W'(16'h0200)) begin
      spm_rd_data = pack_node_header(spm_rd_addr[NODE_ID_W:1], DOF_W'(3), '0,
                                     '0, SPM_ADDR_W'(16'h0800), STATE_WORDS_W'(22), 1'b0);
    end else begin
      edge_idx_w = NODE_ADJ_COUNT_W'((spm_rd_addr - SPM_ADDR_W'(16'h0200)) >> 1);
      spm_rd_data[NODE_ID_W-1:0] = edge_idx_w[NODE_ID_W-1:0];
      spm_rd_data[NODE_ID_W +: X_CORD_W] = X_CORD_W'(edge_idx_w[0] ? 2 : 1);
      spm_rd_data[NODE_ID_W + X_CORD_W +: Y_CORD_W] = Y_CORD_W'(0);
    end
  end

  completed_node_walker dut (
    .clk_i(clk), .rst_n_i(rst_n),
    .done_valid_i(done_valid_i), .done_ready_o(done_ready_o),
    .done_node_id_i(done_node_id_i), .done_is_factor_i(done_is_factor_i),
    .done_generation_i(done_generation_i),
    .my_x_i('0), .my_y_i('0),
    .spm_rd_valid_o(spm_rd_valid), .spm_rd_ready_i(spm_rd_valid),
    .spm_rd_addr_o(spm_rd_addr), .spm_rd_data_i(spm_rd_data),
    .notif_valid_o(notif_valid_o), .notif_ready_i(notif_ready_i),
    .notif_source_node_id_o(notif_source_node_id_o),
    .notif_source_is_factor_o(notif_source_is_factor_o), .notif_generation_o(notif_generation_o),
    .notif_target_node_id_o(notif_target_node_id_o), .notif_target_x_o(), .notif_target_y_o(),
    .notif_edge_idx_o(notif_edge_idx_o), .notif_target_is_local_o(), .drain_done_o(),
    .idle_o(idle_o), .fifo_count_o(fifo_count_o)
  );
endmodule
