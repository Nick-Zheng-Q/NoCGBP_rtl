module ba_metadata_scanner_top
  import gbp_pkg::*;
(
    input  logic clk,
    input  logic rst_n,
    input  logic cmd_valid_i,
    input  logic [NODE_ID_W-1:0] cmd_node_id_i,
    output logic cmd_ready_o,
    input  logic adj_ready_i,
    output logic adj_valid_o,
    output logic [NODE_ADJ_COUNT_W-1:0] adj_edge_idx_o,
    output logic [NODE_ADJ_COUNT_W-1:0] adj_msg_slot_o,
    output logic [NODE_ID_W-1:0] adj_neighbor_id_o,
    output logic adj_last_o,
    output logic adj_is_local_o,
    output logic info_valid_o,
    output logic [NODE_ADJ_COUNT_W-1:0] info_adj_count_o
);

  logic spm_rd_valid;
  logic [SPM_ADDR_W-1:0] spm_rd_addr;
  logic [BEAT_BITS-1:0] spm_rd_data;
  logic [NODE_ADJ_COUNT_W-1:0] degree_w;
  logic [SPM_ADDR_W-1:0] adj_base_w;
  logic [NODE_ADJ_COUNT_W-1:0] edge_idx_w;

  always_comb begin
    degree_w = '0;
    adj_base_w = '0;
    unique case (spm_rd_addr)
      SPM_ADDR_W'(0): begin degree_w = 11'd0;    adj_base_w = SPM_ADDR_W'(16'h0100); end
      SPM_ADDR_W'(2): begin degree_w = 11'd8;    adj_base_w = SPM_ADDR_W'(16'h0200); end
      SPM_ADDR_W'(4): begin degree_w = 11'd287;  adj_base_w = SPM_ADDR_W'(16'h0400); end
      SPM_ADDR_W'(6): begin degree_w = 11'd2047; adj_base_w = SPM_ADDR_W'(16'h1000); end
      default: begin end
    endcase

    spm_rd_data = '0;
    if (spm_rd_addr <= SPM_ADDR_W'(6) && !spm_rd_addr[0]) begin
      spm_rd_data = pack_node_header(spm_rd_addr >> 1, DOF_W'(3), degree_w,
                                     adj_base_w, SPM_ADDR_W'(16'h0800),
                                     STATE_WORDS_W'(22), 1'b0);
    end else begin
      if (spm_rd_addr >= SPM_ADDR_W'(16'h1000)) begin
        edge_idx_w = NODE_ADJ_COUNT_W'((spm_rd_addr - SPM_ADDR_W'(16'h1000)) >> 1);
      end else if (spm_rd_addr >= SPM_ADDR_W'(16'h0400)) begin
        edge_idx_w = NODE_ADJ_COUNT_W'((spm_rd_addr - SPM_ADDR_W'(16'h0400)) >> 1);
      end else begin
        edge_idx_w = NODE_ADJ_COUNT_W'((spm_rd_addr - SPM_ADDR_W'(16'h0200)) >> 1);
      end
      spm_rd_data[NODE_ID_W-1:0] = edge_idx_w[NODE_ID_W-1:0];
      spm_rd_data[NODE_ID_W +: X_CORD_W] = X_CORD_W'(1);
      spm_rd_data[NODE_ID_W + X_CORD_W +: Y_CORD_W] = Y_CORD_W'(0);
      spm_rd_data[NODE_ID_W + X_CORD_W + Y_CORD_W +: DOF_W] = DOF_W'(3);
      spm_rd_data[NODE_ID_W + X_CORD_W + Y_CORD_W + DOF_W +: NODE_ADJ_COUNT_W] = edge_idx_w;
    end
  end

  metadata_scanner #(
    .ADJ_COUNT_W(NODE_ADJ_COUNT_W)
  ) dut (
    .clk_i(clk), .rst_n_i(rst_n),
    .cmd_valid_i(cmd_valid_i), .cmd_node_id_i(cmd_node_id_i), .cmd_is_factor_i(1'b0),
    .cmd_ready_o(cmd_ready_o),
    .spm_rd_valid_o(spm_rd_valid), .spm_rd_addr_o(spm_rd_addr),
    .spm_rd_ready_i(spm_rd_valid), .spm_rd_data_i(spm_rd_data),
    .adj_valid_o(adj_valid_o), .adj_ready_i(adj_ready_i),
    .adj_neighbor_id_o(adj_neighbor_id_o), .adj_neighbor_x_o(), .adj_neighbor_y_o(),
    .adj_neighbor_dof_o(), .adj_msg_slot_o(adj_msg_slot_o), .adj_is_local_o(adj_is_local_o),
    .adj_last_o(adj_last_o), .adj_edge_idx_o(adj_edge_idx_o),
    .info_valid_o(info_valid_o), .info_dof_o(), .info_adj_count_o(info_adj_count_o),
    .info_state_base_o(), .info_state_words_o(), .info_is_ba_factor_o(),
    .my_x_i(X_CORD_W'(1)), .my_y_i(Y_CORD_W'(0))
  );
endmodule
