// BA reverse-index lookup keyed by the complete remote-source identity.
module ba_reverse_index_lookup
  import gbp_pkg::*;
#(
    parameter int NODE_ID_W = gbp_pkg::NODE_ID_W,
    parameter int SPM_ADDR_W = gbp_pkg::SPM_ADDR_W,
    parameter int BEAT_BITS = gbp_pkg::BEAT_BITS,
    parameter int X_CORD_W = gbp_pkg::X_CORD_W,
    parameter int Y_CORD_W = gbp_pkg::Y_CORD_W,
    parameter int REV_CONFIG_BASE = 14'h0004
) (
    input logic clk_i,
    input logic rst_n_i,
    input logic lookup_valid_i,
    output logic lookup_ready_o,
    input logic [X_CORD_W-1:0] source_x_i,
    input logic [Y_CORD_W-1:0] source_y_i,
    input logic [NODE_ID_W-1:0] source_node_id_i,
    input logic source_is_factor_i,

    output logic spm_rd_valid_o,
    input logic spm_rd_ready_i,
    output logic [SPM_ADDR_W-1:0] spm_rd_addr_o,
    input logic [BEAT_BITS-1:0] spm_rd_data_i,

    output logic affected_valid_o,
    input logic affected_ready_i,
    output logic [NODE_ID_W-1:0] affected_local_id_o,
    output logic [EDGE_IDX_W-1:0] affected_edge_idx_o,
    output logic error_valid_o,
    output logic idle_o
);

  typedef enum logic [2:0] {
    ST_IDLE,
    ST_RD_CONFIG,
    ST_RD_KEY,
    ST_RD_HEADER,
    ST_RD_ENTRY,
    ST_OUTPUT,
    ST_ERROR
  } state_e;

  state_e state_r;
  logic [X_CORD_W-1:0] source_x_r;
  logic [Y_CORD_W-1:0] source_y_r;
  logic [NODE_ID_W-1:0] source_node_id_r;
  logic source_is_factor_r;
  logic [9:0] bucket_r;
  logic [5:0] probe_r;
  logic [REV_ID_W-1:0] rev_id_r;
  logic [REV_LEN_W-1:0] rev_len_r;
  logic [REV_LEN_W-1:0] entry_idx_r;
  logic [SPM_ADDR_W-1:0] entry_base_r;
  logic [SPM_ADDR_W-1:0] rev_key_base_r, rev_header_base_r;
  logic spm_rd_valid_r;
  logic [SPM_ADDR_W-1:0] spm_rd_addr_r;
  logic [NODE_ID_W-1:0] affected_local_id_r;
  logic [EDGE_IDX_W-1:0] affected_edge_idx_r;

  wire key_valid_w = spm_rd_data_i[0];
  wire key_is_factor_w = spm_rd_data_i[1];
  wire [NODE_ID_W-1:0] key_node_id_w = spm_rd_data_i[2 +: NODE_ID_W];
  wire [X_CORD_W-1:0] key_x_w = spm_rd_data_i[2 + NODE_ID_W +: X_CORD_W];
  wire [Y_CORD_W-1:0] key_y_w = spm_rd_data_i[2 + NODE_ID_W + X_CORD_W +: Y_CORD_W];
  wire [REV_ID_W-1:0] key_rev_id_w =
      spm_rd_data_i[2 + NODE_ID_W + X_CORD_W + Y_CORD_W +: REV_ID_W];
  wire key_match_w = key_valid_w && (key_is_factor_w == source_is_factor_r)
                   && (key_node_id_w == source_node_id_r) && (key_x_w == source_x_r)
                   && (key_y_w == source_y_r);

  function automatic logic [9:0] hash_key(
      input logic [X_CORD_W-1:0] source_x,
      input logic [Y_CORD_W-1:0] source_y,
      input logic [NODE_ID_W-1:0] source_node_id,
      input logic source_is_factor
  );
    logic [15:0] mixed;
    begin
      // Mix local-id high bits before folding coordinates.  The earlier direct
      // XOR formed long clusters for consecutive source-local IDs from several
      // remote PEs, even below the 50 percent table occupancy contract.
      mixed = source_node_id ^ (16'(source_node_id) << 5) ^ (16'(source_node_id) >> 4)
            ^ (16'(source_x) << 1) ^ (16'(source_x) << 6)
            ^ (16'(source_y) << 3) ^ (16'(source_y) << 8)
            ^ (source_is_factor ? 16'h02d : 16'h000);
      hash_key = mixed[9:0];
    end
  endfunction

  assign lookup_ready_o = (state_r == ST_IDLE);
  assign spm_rd_valid_o = spm_rd_valid_r;
  assign spm_rd_addr_o = spm_rd_addr_r;
  assign affected_valid_o = (state_r == ST_OUTPUT);
  assign affected_local_id_o = affected_local_id_r;
  assign affected_edge_idx_o = affected_edge_idx_r;
  assign error_valid_o = (state_r == ST_ERROR);
  assign idle_o = (state_r == ST_IDLE);

  always_ff @(posedge clk_i) begin
    if (!rst_n_i) begin
      state_r <= ST_IDLE;
      source_x_r <= '0;
      source_y_r <= '0;
      source_node_id_r <= '0;
      source_is_factor_r <= 1'b0;
      bucket_r <= '0;
      probe_r <= '0;
      rev_id_r <= '0;
      rev_len_r <= '0;
      entry_idx_r <= '0;
      entry_base_r <= '0;
      rev_key_base_r <= '0;
      rev_header_base_r <= '0;
      spm_rd_valid_r <= 1'b0;
      spm_rd_addr_r <= '0;
      affected_local_id_r <= '0;
      affected_edge_idx_r <= '0;
    end else begin
      unique case (state_r)
        ST_IDLE: begin
          if (lookup_valid_i) begin
            source_x_r <= source_x_i;
            source_y_r <= source_y_i;
            source_node_id_r <= source_node_id_i;
            source_is_factor_r <= source_is_factor_i;
            bucket_r <= hash_key(source_x_i, source_y_i, source_node_id_i, source_is_factor_i);
            probe_r <= '0;
            spm_rd_addr_r <= SPM_ADDR_W'(REV_CONFIG_BASE);
            spm_rd_valid_r <= 1'b1;
            state_r <= ST_RD_CONFIG;
          end
        end
        ST_RD_CONFIG: begin
          if (spm_rd_ready_i) begin
            rev_key_base_r <= spm_rd_data_i[0 +: SPM_ADDR_W];
            rev_header_base_r <= spm_rd_data_i[32 +: SPM_ADDR_W];
            spm_rd_addr_r <= spm_rd_data_i[0 +: SPM_ADDR_W]
                           + (SPM_ADDR_W'(bucket_r) << 1);
            state_r <= ST_RD_KEY;
          end
        end
        ST_RD_KEY: begin
          if (spm_rd_ready_i) begin
            spm_rd_valid_r <= 1'b0;
            if (key_match_w) begin
              rev_id_r <= key_rev_id_w;
              spm_rd_addr_r <= rev_header_base_r + (SPM_ADDR_W'(key_rev_id_w) << 1);
              spm_rd_valid_r <= 1'b1;
              state_r <= ST_RD_HEADER;
            end else if (!key_valid_w || (probe_r + 1'b1 >= REV_MAX_PROBE)) begin
              state_r <= ST_ERROR;
            end else begin
              bucket_r <= bucket_r + 1'b1;
              probe_r <= probe_r + 1'b1;
              spm_rd_addr_r <= rev_key_base_r + (SPM_ADDR_W'(bucket_r + 1'b1) << 1);
              spm_rd_valid_r <= 1'b1;
            end
          end
        end
        ST_RD_HEADER: begin
          if (spm_rd_ready_i) begin
            spm_rd_valid_r <= 1'b0;
            rev_len_r <= spm_rd_data_i[REV_LEN_W-1:0];
            entry_base_r <= spm_rd_data_i[REV_LEN_W +: SPM_ADDR_W];
            if (spm_rd_data_i[REV_LEN_W-1:0] == '0) begin
              state_r <= ST_IDLE;
            end else begin
              entry_idx_r <= '0;
              spm_rd_addr_r <= spm_rd_data_i[REV_LEN_W +: SPM_ADDR_W];
              spm_rd_valid_r <= 1'b1;
              state_r <= ST_RD_ENTRY;
            end
          end
        end
        ST_RD_ENTRY: begin
          if (spm_rd_ready_i) begin
            spm_rd_valid_r <= 1'b0;
            affected_local_id_r <= spm_rd_data_i[NODE_ID_W-1:0];
            affected_edge_idx_r <= spm_rd_data_i[NODE_ID_W +: EDGE_IDX_W];
            state_r <= ST_OUTPUT;
          end
        end
        ST_OUTPUT: begin
          if (affected_ready_i) begin
            if (entry_idx_r == rev_len_r - 1'b1) begin
              state_r <= ST_IDLE;
            end else begin
              entry_idx_r <= entry_idx_r + 1'b1;
              spm_rd_addr_r <= entry_base_r + (SPM_ADDR_W'(entry_idx_r + 1'b1) << 1);
              spm_rd_valid_r <= 1'b1;
              state_r <= ST_RD_ENTRY;
            end
          end
        end
        ST_ERROR: state_r <= ST_IDLE;
        default: state_r <= ST_IDLE;
      endcase
    end
  end
endmodule
