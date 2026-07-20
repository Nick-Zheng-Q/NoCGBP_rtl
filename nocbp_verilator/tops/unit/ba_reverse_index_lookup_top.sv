module ba_reverse_index_lookup_top
  import gbp_pkg::*;
(
    input logic clk,
    input logic rst_n,
    input logic lookup_valid_i,
    output logic lookup_ready_o,
    input logic [X_CORD_W-1:0] source_x_i,
    input logic [Y_CORD_W-1:0] source_y_i,
    input logic [NODE_ID_W-1:0] source_node_id_i,
    input logic source_is_factor_i,
    input logic affected_ready_i,
    output logic affected_valid_o,
    output logic [NODE_ID_W-1:0] affected_local_id_o,
    output logic [EDGE_IDX_W-1:0] affected_edge_idx_o,
    output logic error_valid_o
);
  logic spm_rd_valid;
  logic [SPM_ADDR_W-1:0] spm_rd_addr;
  logic [BEAT_BITS-1:0] spm_rd_data;
  logic [9:0] hash_w;

  function automatic logic [9:0] hash_key(
      input logic [X_CORD_W-1:0] x, input logic [Y_CORD_W-1:0] y,
      input logic [NODE_ID_W-1:0] node, input logic is_factor);
    logic [15:0] mixed;
    begin
      mixed = node ^ (16'(node) << 5) ^ (16'(node) >> 4)
            ^ (16'(x) << 1) ^ (16'(x) << 6)
            ^ (16'(y) << 3) ^ (16'(y) << 8) ^ (is_factor ? 16'h02d : 16'h000);
      hash_key = mixed[9:0];
    end
  endfunction

  always_comb begin
    hash_w = hash_key(source_x_i, source_y_i, source_node_id_i, source_is_factor_i);
    spm_rd_data = '0;
    if (spm_rd_addr == SPM_ADDR_W'(14'h0004)) begin
      spm_rd_data[0 +: SPM_ADDR_W] = SPM_ADDR_W'(14'h1000);
      spm_rd_data[32 +: SPM_ADDR_W] = SPM_ADDR_W'(14'h1800);
    end else if ((source_x_i == X_CORD_W'(2)) && (source_y_i == Y_CORD_W'(3)) &&
        (source_node_id_i == NODE_ID_W'(77)) && source_is_factor_i &&
        (spm_rd_addr == SPM_ADDR_W'(14'h1000) + (SPM_ADDR_W'(hash_w) << 1))) begin
      spm_rd_data[0] = 1'b1;
      spm_rd_data[1] = source_is_factor_i;
      spm_rd_data[2 +: NODE_ID_W] = source_node_id_i;
      spm_rd_data[2 + NODE_ID_W +: X_CORD_W] = source_x_i;
      spm_rd_data[2 + NODE_ID_W + X_CORD_W +: Y_CORD_W] = source_y_i;
      spm_rd_data[2 + NODE_ID_W + X_CORD_W + Y_CORD_W +: REV_ID_W] = REV_ID_W'(4);
    end else if (spm_rd_addr == SPM_ADDR_W'(14'h1808)) begin
      spm_rd_data[REV_LEN_W-1:0] = REV_LEN_W'(2);
      spm_rd_data[REV_LEN_W +: SPM_ADDR_W] = SPM_ADDR_W'(14'h2400);
    end else if (spm_rd_addr == SPM_ADDR_W'(14'h2400)) begin
      spm_rd_data[NODE_ID_W-1:0] = NODE_ID_W'(31);
      spm_rd_data[NODE_ID_W +: EDGE_IDX_W] = EDGE_IDX_W'(7);
    end else if (spm_rd_addr == SPM_ADDR_W'(14'h2402)) begin
      spm_rd_data[NODE_ID_W-1:0] = NODE_ID_W'(32);
      spm_rd_data[NODE_ID_W +: EDGE_IDX_W] = EDGE_IDX_W'(8);
    end
  end

  ba_reverse_index_lookup dut (
    .clk_i(clk), .rst_n_i(rst_n), .lookup_valid_i(lookup_valid_i), .lookup_ready_o(lookup_ready_o),
    .source_x_i(source_x_i), .source_y_i(source_y_i), .source_node_id_i(source_node_id_i),
    .source_is_factor_i(source_is_factor_i), .spm_rd_valid_o(spm_rd_valid),
    .spm_rd_ready_i(spm_rd_valid), .spm_rd_addr_o(spm_rd_addr), .spm_rd_data_i(spm_rd_data),
    .affected_valid_o(affected_valid_o), .affected_ready_i(affected_ready_i),
    .affected_local_id_o(affected_local_id_o), .affected_edge_idx_o(affected_edge_idx_o),
    .error_valid_o(error_valid_o), .idle_o()
  );
endmodule
