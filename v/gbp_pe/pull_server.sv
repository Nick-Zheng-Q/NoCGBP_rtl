// pull_server.sv
// Responds to FETCH_REQUEST from other PEs.
// Reads NodeHeader from SPM, then streams STATE data as FETCH_RESPONSE.
// FSM: IDLE → LOOKUP → SEND_DATA → SEND_DONE

module pull_server
  import gbp_pkg::*;
#(
    parameter int NODE_ID_W     = gbp_pkg::NODE_ID_W
    , parameter int DOF_W       = gbp_pkg::DOF_W
    , parameter int ADJ_COUNT_W = gbp_pkg::ADJ_COUNT_W
    , parameter int STATE_WORDS_W = gbp_pkg::STATE_WORDS_W
    , parameter int SPM_ADDR_W  = gbp_pkg::SPM_ADDR_W
    , parameter int BEAT_BITS   = gbp_pkg::BEAT_BITS
    , parameter int X_CORD_W    = gbp_pkg::X_CORD_W
    , parameter int Y_CORD_W    = gbp_pkg::Y_CORD_W
    , parameter int TXN_ID_W    = gbp_pkg::TXN_ID_W
    , parameter int DATA_WIDTH  = gbp_pkg::NOC_DATA_W
) (
    input  logic clk_i
    , input  logic rst_n_i

    // Fetch request ingress (from NoC Adapter RX)
    , input  logic                 req_valid_i
    , output logic                 req_ready_o
    , input  logic [NODE_ID_W-1:0] req_target_node_id_i
    , input  logic [NODE_ID_W-1:0] req_consumer_node_id_i
    , input  logic                 req_is_factor_i
    , input  logic [X_CORD_W-1:0]  req_fetch_src_x_i
    , input  logic [Y_CORD_W-1:0]  req_fetch_src_y_i
    , input  logic [TXN_ID_W-1:0]  req_txn_id_i
    , input  logic                 req_ba_snapshot_i

    // SPM read port (to SPM Arbiter)
    , output logic                 spm_rd_valid_o
    , output logic [SPM_ADDR_W-1:0] spm_rd_addr_o
    , input  logic                 spm_rd_ready_i
    , input  logic [BEAT_BITS-1:0] spm_rd_data_i

    // To NoC Adapter (FETCH_RESPONSE TX)
    , output logic                     tx_fetch_resp_valid_o
    , input  logic                     tx_fetch_resp_ready_i
    , output logic [NODE_ID_W-1:0]     tx_fetch_resp_node_id_o
    , output logic [NODE_ID_W-1:0]     tx_fetch_resp_consumer_node_id_o
    , output logic [X_CORD_W-1:0]      tx_fetch_resp_target_x_o
    , output logic [Y_CORD_W-1:0]      tx_fetch_resp_target_y_o
    , output logic                     tx_fetch_resp_is_factor_o
    , output logic [STATE_WORDS_W-1:0] tx_fetch_resp_state_words_o
    , output logic [DATA_WIDTH-1:0]    tx_fetch_resp_data_o
    , output logic                     tx_fetch_resp_data_valid_o
    , output logic                     tx_fetch_resp_last_o
    , output logic [TXN_ID_W-1:0]      tx_fetch_resp_txn_id_o
);

  // FSM states
  localparam S_IDLE        = 3'd0;
  localparam S_LOOKUP      = 3'd1;  // issue NodeHeader read
  localparam S_LOOKUP_WAIT = 3'd2;  // wait for NodeHeader read response
  localparam S_REQ_DATA    = 3'd3;  // issue one state-word read
  localparam S_WAIT_DATA   = 3'd4;  // wait for one state-word read response
  localparam S_SEND_DATA   = 3'd5;  // send the captured state word
  localparam S_SEND_DONE   = 3'd6;  // send done signal

  logic rst_i;
  assign rst_i = ~rst_n_i;

  logic [2:0] state_r;

  // Latched request
  logic [NODE_ID_W-1:0] target_node_id_r;
  logic [NODE_ID_W-1:0] consumer_node_id_r;
  logic                  is_factor_r;
  logic [X_CORD_W-1:0]  src_x_r;
  logic [Y_CORD_W-1:0]  src_y_r;
  logic [TXN_ID_W-1:0]  txn_id_r;
  logic                 ba_snapshot_r;

  // Latched header fields
  logic [SPM_ADDR_W-1:0]    state_base_r;
  logic [STATE_WORDS_W-1:0] state_words_r;
  logic [DOF_W-1:0]         state_dof_r;

  // Data word counter
  logic [STATE_WORDS_W-1:0] data_cnt_r;
  logic [DATA_WIDTH-1:0] data_word_r;
  logic [BEAT_BITS-1:0] beat_data_r;
  logic [SPM_ADDR_W-1:0] beat_addr_r;

  logic [STATE_WORDS_W-1:0] header_response_words;
  logic header_response_supported;

  always_comb begin
    header_response_words =
        spm_rd_data_i[HDR_STATE_WORDS_LSB +: STATE_WORDS_W];
    header_response_supported = 1'b1;
    if (is_factor_r && spm_rd_data_i[HDR_IS_BA_FACTOR_BIT]) begin
      unique case (spm_rd_data_i[HDR_DOF_LSB +: DOF_W])
        4'd6: header_response_words = STATE_WORDS_W'(27);
        4'd3: header_response_words = STATE_WORDS_W'(9);
        default: begin
          header_response_words = '0;
          header_response_supported = 1'b0;
        end
      endcase
    end else if (ba_snapshot_r) begin
      unique case (spm_rd_data_i[HDR_DOF_LSB +: DOF_W])
        4'd6: header_response_words =
            STATE_WORDS_W'(BA_REMOTE_CAMERA_SNAPSHOT_WORDS);
        4'd3: header_response_words =
            STATE_WORDS_W'(BA_REMOTE_LANDMARK_SNAPSHOT_WORDS);
        default: begin
          header_response_words = '0;
          header_response_supported = 1'b0;
        end
      endcase
    end
  end

  // Header address from the latched request.  The ingress request can be a
  // one-cycle handshake; after S_IDLE accepts it, S_LOOKUP must not depend on
  // the live request input bus.
  wire [SPM_ADDR_W-1:0] header_addr_w = SPM_ADDR_W'(target_node_id_r) << 1;

  function automatic [SPM_ADDR_W-1:0] state_addr_for_index(
      input logic [STATE_WORDS_W-1:0] word_idx);
    logic [SPM_ADDR_W-1:0] addr;
    begin
      addr = state_base_r + SPM_ADDR_W'(word_idx);
      if (ba_snapshot_r) begin
        unique case (state_dof_r)
          4'd6: begin
            if (word_idx < 27)
              addr = state_base_r + SPM_ADDR_W'(27) + SPM_ADDR_W'(word_idx);
            else
              addr = state_base_r + SPM_ADDR_W'(54) + SPM_ADDR_W'(word_idx - 27);
          end
          4'd3: begin
            if (word_idx < 9)
              addr = state_base_r + SPM_ADDR_W'(9) + SPM_ADDR_W'(word_idx);
            else
              addr = state_base_r + SPM_ADDR_W'(18) + SPM_ADDR_W'(word_idx - 9);
          end
          default: addr = state_base_r;
        endcase
      end
      state_addr_for_index = addr;
    end
  endfunction

  wire [SPM_ADDR_W-1:0] state_addr_w = state_addr_for_index(data_cnt_r);
  wire [SPM_ADDR_W-1:0] next_state_addr_w = state_addr_for_index(data_cnt_r + 1'b1);
  wire next_word_in_cached_beat_w =
      (next_state_addr_w[SPM_ADDR_W-1:1] == beat_addr_r[SPM_ADDR_W-1:1]);
  wire prefetch_next_beat_w = (state_r == S_SEND_DATA)
                           && tx_fetch_resp_ready_i
                           && (data_cnt_r != state_words_r - 1'b1)
                           && !next_word_in_cached_beat_w;

  // Output assignments
  assign req_ready_o = (state_r == S_IDLE);

  // SPM read
  assign spm_rd_valid_o = (state_r == S_LOOKUP) || (state_r == S_REQ_DATA)
                       || prefetch_next_beat_w;
  assign spm_rd_addr_o  = (state_r == S_LOOKUP) ? header_addr_w
                        : prefetch_next_beat_w ? next_state_addr_w
                        : state_addr_w;

  // TX output
  assign tx_fetch_resp_valid_o           = (state_r == S_SEND_DATA) || (state_r == S_SEND_DONE);
  assign tx_fetch_resp_node_id_o         = target_node_id_r;
  assign tx_fetch_resp_consumer_node_id_o = consumer_node_id_r;
  assign tx_fetch_resp_target_x_o        = src_x_r;
  assign tx_fetch_resp_target_y_o        = src_y_r;
  assign tx_fetch_resp_is_factor_o       = is_factor_r;
  assign tx_fetch_resp_state_words_o     = state_words_r;
  assign tx_fetch_resp_data_o            = data_word_r;
  assign tx_fetch_resp_data_valid_o      = (state_r == S_SEND_DATA);
  assign tx_fetch_resp_last_o            = (state_r == S_SEND_DATA) && (data_cnt_r == state_words_r - 1);
  assign tx_fetch_resp_txn_id_o          = txn_id_r;

  // FSM
  always_ff @(posedge clk_i) begin
    if (rst_i) begin
      state_r <= S_IDLE;
      target_node_id_r <= '0;
      consumer_node_id_r <= '0;
      is_factor_r <= 1'b0;
      src_x_r <= '0;
      src_y_r <= '0;
      txn_id_r <= '0;
      ba_snapshot_r <= 1'b0;
      state_base_r <= '0;
      state_words_r <= '0;
      state_dof_r <= '0;
      data_cnt_r <= '0;
      data_word_r <= '0;
      beat_data_r <= '0;
      beat_addr_r <= '0;
    end else begin
      case (state_r)
        S_IDLE: begin
          if (req_valid_i) begin
            // Latch request
            target_node_id_r <= req_target_node_id_i;
            consumer_node_id_r <= req_consumer_node_id_i;
            is_factor_r <= req_is_factor_i;
            src_x_r <= req_fetch_src_x_i;
            src_y_r <= req_fetch_src_y_i;
            txn_id_r <= req_txn_id_i;
            ba_snapshot_r <= 1'b0;
            if (req_ba_snapshot_i) ba_snapshot_r <= 1'b1;
            state_r <= S_LOOKUP;
          end
        end

        S_LOOKUP: begin
          // Issue exactly one header read.  The SPM arbiter returns data on
          // spm_rd_ready_i in a later cycle.
          state_r <= S_LOOKUP_WAIT;
        end

        S_LOOKUP_WAIT: begin
          // Wait for SPM to return header.  If the one-cycle request was not
          // granted, retry it instead of holding valid high and issuing
          // duplicate reads.
          if (spm_rd_ready_i) begin
            // Parse header: same layout as metadata_scanner
            // NodeHeader layout (packed):
            // [NODE_ID_W-1:0]                    node_id
            // [NODE_ID_W+DOF_W-1:NODE_ID_W]     dof
            // [+: ADJ_COUNT_W]                   adj_count
            // [+: SPM_ADDR_W]                    adj_base
            // [+: SPM_ADDR_W]                    state_base
            // [+: STATE_WORDS_W]                 state_words
            state_base_r  <= spm_rd_data_i[HDR_STATE_BASE_LSB +: SPM_ADDR_W];
            state_dof_r <= spm_rd_data_i[HDR_DOF_LSB +: DOF_W];
            state_words_r <= header_response_words;
            data_cnt_r <= '0;
            if (!header_response_supported) begin
              state_r <= S_SEND_DONE;
            end else if (header_response_words == '0) begin
              // No state words, go directly to DONE
              state_r <= S_SEND_DONE;
            end else begin
              state_r <= S_REQ_DATA;
            end
          end else begin
            state_r <= S_LOOKUP;
          end
        end

        S_REQ_DATA: begin
          // Issue exactly one state read.
          state_r <= S_WAIT_DATA;
        end

        S_WAIT_DATA: begin
          if (spm_rd_ready_i) begin
            beat_data_r <= spm_rd_data_i;
            beat_addr_r <= {state_addr_w[SPM_ADDR_W-1:1], 1'b0};
            data_word_r <= state_addr_w[0]
                           ? spm_rd_data_i[2*DATA_WIDTH-1:DATA_WIDTH]
                           : spm_rd_data_i[DATA_WIDTH-1:0];
            state_r <= S_SEND_DATA;
          end else begin
            state_r <= S_REQ_DATA;
          end
        end

        S_SEND_DATA: begin
          if (tx_fetch_resp_ready_i) begin
            if (data_cnt_r == state_words_r - 1) begin
              state_r <= S_SEND_DONE;
            end else if (next_word_in_cached_beat_w) begin
              data_cnt_r <= data_cnt_r + 1'b1;
              data_word_r <= next_state_addr_w[0]
                           ? beat_data_r[2*DATA_WIDTH-1:DATA_WIDTH]
                           : beat_data_r[DATA_WIDTH-1:0];
            end else begin
              data_cnt_r <= data_cnt_r + 1'b1;
              // The next-beat request is presented in this accepted send
              // cycle. Wait for its delayed response before retrying.
              state_r <= S_WAIT_DATA;
            end
          end
        end

        S_SEND_DONE: begin
          if (tx_fetch_resp_ready_i) begin
            state_r <= S_IDLE;
          end
        end

        default: state_r <= S_IDLE;
      endcase
    end
  end

endmodule
