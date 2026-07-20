// response_collector.sv
// Collects interleaved FETCH_RESPONSE packets and writes compact snapshots to
// transaction-indexed staging slots.  NoC DATA carries txn_id as an internal
// sideband recovered by noc_adapter_rx from the packet source context.

module response_collector
  import gbp_pkg::*;
#(
    parameter int NODE_ID_W       = gbp_pkg::NODE_ID_W
    , parameter int STATE_WORDS_W = gbp_pkg::STATE_WORDS_W
    , parameter int TXN_ID_W      = gbp_pkg::TXN_ID_W
    , parameter int DATA_WIDTH    = gbp_pkg::NOC_DATA_W
    , parameter int SPM_ADDR_W    = gbp_pkg::SPM_ADDR_W
    , parameter int BEAT_WIDTH    = gbp_pkg::BEAT_BITS
    , parameter int OUTSTANDING_DEPTH = 8
) (
    input  logic clk_i
    , input  logic rst_n_i

    , input  logic                     rx_fetch_resp_valid_i
    , output logic                     rx_fetch_resp_ready_o
    , input  logic                     rx_fetch_resp_is_factor_i
    , input  logic [STATE_WORDS_W-1:0] rx_fetch_resp_state_words_i
    , input  logic [DATA_WIDTH-1:0]    rx_fetch_resp_data_i
    , input  logic                     rx_fetch_resp_data_valid_i
    , input  logic                     rx_fetch_resp_last_i
    , input  logic                     rx_fetch_resp_done_valid_i
    , input  logic [TXN_ID_W-1:0]      rx_fetch_resp_txn_id_i
    , input  logic [NODE_ID_W-1:0]     rx_fetch_resp_node_id_i
    , input  logic [NODE_ID_W-1:0]     rx_fetch_resp_consumer_node_id_i

    , output logic                  staging_wr_valid_o
    , input  logic                  staging_wr_ready_i
    , output logic [SPM_ADDR_W-1:0] staging_wr_addr_o
    , output logic [BEAT_WIDTH-1:0] staging_wr_data_o
    , output logic [WSTRB_W-1:0]    staging_wr_wstrb_o

    , output logic                  remote_valid_o
    , input  logic                  remote_ready_i
    , output logic [DATA_WIDTH-1:0] remote_data_o
    , output logic                  remote_last_o

    , input  logic                     staging_reserve_valid_i
    , input  logic [STATE_WORDS_W-1:0] staging_reserve_words_i
    , input  logic [TXN_ID_W-1:0]      staging_reserve_txn_id_i
    , input  logic [SPM_ADDR_W-1:0]    staging_reserve_base_i
    , output logic                     staging_reserve_ready_o

    , output logic staging_batch_closed_o
    , input  logic staging_batch_done_i

    , output logic                 complete_valid_o
    , input  logic                 complete_ready_i
    , output logic [TXN_ID_W-1:0]  complete_txn_id_o
    , output logic [NODE_ID_W-1:0] complete_node_id_o
    , output logic [NODE_ID_W-1:0] complete_consumer_node_id_o
);

  localparam int TXN_COUNT = 1 << TXN_ID_W;
  localparam int MAX_WORDS_PER_TXN = gbp_pkg::STAGING_ENTRY_WORDS;
  localparam int MAX_BEATS_PER_TXN = (MAX_WORDS_PER_TXN + 1) / 2;
  // The RX mailbox cannot backpressure DATA already admitted by the endpoint.
  // This holds eight maximum BA compact snapshots even if SPM is stalled.
  localparam int BEAT_FIFO_DEPTH = 256;
  localparam int BEAT_FIFO_PTR_W = $clog2(BEAT_FIFO_DEPTH);
  localparam int PENDING_W = $clog2(MAX_BEATS_PER_TXN + 1);

  logic rst_i;
  assign rst_i = ~rst_n_i;

  logic [STATE_WORDS_W-1:0] batch_outstanding_r;
  logic [TXN_COUNT-1:0] txn_reserved_r;
  logic [TXN_COUNT-1:0] txn_valid_r;
  logic [TXN_COUNT-1:0][SPM_ADDR_W-1:0] txn_base_r;
  logic [TXN_COUNT-1:0][STATE_WORDS_W-1:0] txn_capacity_r;
  logic [TXN_COUNT-1:0][STATE_WORDS_W-1:0] txn_words_r;
  logic [TXN_COUNT-1:0][STATE_WORDS_W-1:0] txn_received_r;
  logic [TXN_COUNT-1:0][DATA_WIDTH-1:0] txn_half_word_r;
  logic [TXN_COUNT-1:0][PENDING_W-1:0] txn_pending_writes_r;

  logic [TXN_COUNT-1:0] done_pending_r;
  logic [TXN_COUNT-1:0][NODE_ID_W-1:0] done_node_id_r;
  logic [TXN_COUNT-1:0][NODE_ID_W-1:0] done_consumer_node_id_r;

  logic [BEAT_FIFO_PTR_W-1:0] beat_fifo_wr_ptr_r;
  logic [BEAT_FIFO_PTR_W-1:0] beat_fifo_rd_ptr_r;
  logic [BEAT_FIFO_PTR_W:0] beat_fifo_count_r;
  logic [BEAT_FIFO_DEPTH-1:0][BEAT_WIDTH-1:0] beat_fifo_data_r;
  logic [BEAT_FIFO_DEPTH-1:0][SPM_ADDR_W-1:0] beat_fifo_addr_r;
  logic [BEAT_FIFO_DEPTH-1:0][WSTRB_W-1:0] beat_fifo_wstrb_r;
  logic [BEAT_FIFO_DEPTH-1:0][TXN_ID_W-1:0] beat_fifo_txn_r;

  logic remote_valid_r;
  logic [DATA_WIDTH-1:0] remote_data_r;
  logic remote_last_r;

  wire rx_meta_accept_w = rx_fetch_resp_valid_i
                        && !rx_fetch_resp_data_valid_i
                        && !rx_fetch_resp_done_valid_i;
  wire rx_data_accept_w = rx_fetch_resp_valid_i && rx_fetch_resp_data_valid_i;
  wire rx_done_accept_w = rx_fetch_resp_valid_i && rx_fetch_resp_done_valid_i;
  wire reserve_accept_w = staging_reserve_valid_i && staging_reserve_ready_o;
  wire current_word_odd_w = txn_received_r[rx_fetch_resp_txn_id_i][0];
  wire rx_data_tracked_w = rx_data_accept_w
                         && txn_valid_r[rx_fetch_resp_txn_id_i];
  wire rx_data_in_bounds_w = rx_data_tracked_w
                           && (!txn_reserved_r[rx_fetch_resp_txn_id_i]
                               || (txn_received_r[rx_fetch_resp_txn_id_i]
                                   < txn_capacity_r[rx_fetch_resp_txn_id_i]));
  wire beat_fifo_push_w = rx_data_in_bounds_w
                        && (current_word_odd_w || rx_fetch_resp_last_i);
  wire beat_fifo_pop_w = staging_wr_valid_o && staging_wr_ready_i;
  wire [TXN_ID_W-1:0] popped_txn_w = beat_fifo_txn_r[beat_fifo_rd_ptr_r];

  logic complete_found;
  logic [TXN_ID_W-1:0] complete_idx;
  always_comb begin
    complete_found = 1'b0;
    complete_idx = '0;
    for (int t = 0; t < TXN_COUNT; t++) begin
      if (!complete_found && done_pending_r[t]
          && (txn_pending_writes_r[t] == '0)) begin
        complete_found = 1'b1;
        complete_idx = TXN_ID_W'(t);
      end
    end
  end

  assign rx_fetch_resp_ready_o = 1'b1;
  assign staging_reserve_ready_o =
      (batch_outstanding_r < OUTSTANDING_DEPTH)
      && !txn_reserved_r[staging_reserve_txn_id_i];
  assign staging_batch_closed_o = (batch_outstanding_r >= OUTSTANDING_DEPTH);

  assign staging_wr_valid_o = (beat_fifo_count_r != '0);
  assign staging_wr_data_o = beat_fifo_data_r[beat_fifo_rd_ptr_r];
  assign staging_wr_addr_o = beat_fifo_addr_r[beat_fifo_rd_ptr_r];
  assign staging_wr_wstrb_o = beat_fifo_wstrb_r[beat_fifo_rd_ptr_r];

  assign remote_valid_o = remote_valid_r;
  assign remote_data_o = remote_data_r;
  assign remote_last_o = remote_last_r;

  assign complete_valid_o = complete_found;
  assign complete_txn_id_o = complete_idx;
  assign complete_node_id_o = done_node_id_r[complete_idx];
  assign complete_consumer_node_id_o = done_consumer_node_id_r[complete_idx];
  wire complete_accept_w = complete_valid_o && complete_ready_i;

  always_ff @(posedge clk_i) begin
    if (rst_i) begin
      batch_outstanding_r <= '0;
      txn_reserved_r <= '0;
      txn_valid_r <= '0;
      txn_base_r <= '0;
      txn_capacity_r <= '0;
      txn_words_r <= '0;
      txn_received_r <= '0;
      txn_half_word_r <= '0;
      txn_pending_writes_r <= '0;
      done_pending_r <= '0;
      done_node_id_r <= '0;
      done_consumer_node_id_r <= '0;
      beat_fifo_wr_ptr_r <= '0;
      beat_fifo_rd_ptr_r <= '0;
      beat_fifo_count_r <= '0;
      remote_valid_r <= 1'b0;
      remote_data_r <= '0;
      remote_last_r <= 1'b0;
    end else begin
      remote_valid_r <= rx_data_accept_w;
      if (rx_data_accept_w) begin
        remote_data_r <= rx_fetch_resp_data_i;
        remote_last_r <= rx_fetch_resp_last_i;
      end else begin
        remote_last_r <= 1'b0;
      end

      unique case ({reserve_accept_w, complete_accept_w})
        2'b10: batch_outstanding_r <= batch_outstanding_r + 1'b1;
        2'b01: if (batch_outstanding_r != '0)
                 batch_outstanding_r <= batch_outstanding_r - 1'b1;
        default: ;
      endcase

      if (reserve_accept_w) begin
        txn_reserved_r[staging_reserve_txn_id_i] <= 1'b1;
        txn_base_r[staging_reserve_txn_id_i] <= staging_reserve_base_i;
        txn_capacity_r[staging_reserve_txn_id_i]
            <= staging_reserve_words_i;
      end

      if (rx_meta_accept_w) begin
        txn_valid_r[rx_fetch_resp_txn_id_i] <= 1'b1;
        txn_words_r[rx_fetch_resp_txn_id_i] <= rx_fetch_resp_state_words_i;
        txn_received_r[rx_fetch_resp_txn_id_i] <= '0;
        txn_pending_writes_r[rx_fetch_resp_txn_id_i] <= '0;
        done_pending_r[rx_fetch_resp_txn_id_i] <= 1'b0;
      end

      if (rx_data_tracked_w) begin
        txn_received_r[rx_fetch_resp_txn_id_i]
            <= txn_received_r[rx_fetch_resp_txn_id_i] + 1'b1;
        if (!current_word_odd_w)
          txn_half_word_r[rx_fetch_resp_txn_id_i] <= rx_fetch_resp_data_i;
      end

      if (beat_fifo_push_w) begin
        beat_fifo_txn_r[beat_fifo_wr_ptr_r] <= rx_fetch_resp_txn_id_i;
        beat_fifo_addr_r[beat_fifo_wr_ptr_r]
            <= txn_base_r[rx_fetch_resp_txn_id_i]
             + SPM_ADDR_W'((txn_received_r[rx_fetch_resp_txn_id_i] >> 1) << 1);
        if (current_word_odd_w) begin
          beat_fifo_data_r[beat_fifo_wr_ptr_r]
              <= {rx_fetch_resp_data_i, txn_half_word_r[rx_fetch_resp_txn_id_i]};
          beat_fifo_wstrb_r[beat_fifo_wr_ptr_r] <= {WSTRB_W{1'b1}};
        end else begin
          beat_fifo_data_r[beat_fifo_wr_ptr_r] <= BEAT_WIDTH'(rx_fetch_resp_data_i);
          beat_fifo_wstrb_r[beat_fifo_wr_ptr_r] <= WSTRB_W'(4'b1111);
        end
        beat_fifo_wr_ptr_r <= beat_fifo_wr_ptr_r + 1'b1;
      end

      if (beat_fifo_pop_w)
        beat_fifo_rd_ptr_r <= beat_fifo_rd_ptr_r + 1'b1;

      unique case ({beat_fifo_push_w, beat_fifo_pop_w})
        2'b10: beat_fifo_count_r <= beat_fifo_count_r + 1'b1;
        2'b01: beat_fifo_count_r <= beat_fifo_count_r - 1'b1;
        default: ;
      endcase

      if (beat_fifo_push_w && beat_fifo_pop_w
          && (rx_fetch_resp_txn_id_i == popped_txn_w)) begin
        txn_pending_writes_r[rx_fetch_resp_txn_id_i]
            <= txn_pending_writes_r[rx_fetch_resp_txn_id_i];
      end else begin
        if (beat_fifo_push_w)
          txn_pending_writes_r[rx_fetch_resp_txn_id_i]
              <= txn_pending_writes_r[rx_fetch_resp_txn_id_i] + 1'b1;
        if (beat_fifo_pop_w)
          txn_pending_writes_r[popped_txn_w]
              <= txn_pending_writes_r[popped_txn_w] - 1'b1;
      end

      if (rx_done_accept_w) begin
        done_pending_r[rx_fetch_resp_txn_id_i] <= 1'b1;
        done_node_id_r[rx_fetch_resp_txn_id_i] <= rx_fetch_resp_node_id_i;
        done_consumer_node_id_r[rx_fetch_resp_txn_id_i]
            <= rx_fetch_resp_consumer_node_id_i;
      end

      if (complete_accept_w) begin
        done_pending_r[complete_idx] <= 1'b0;
        txn_reserved_r[complete_idx] <= 1'b0;
        txn_valid_r[complete_idx] <= 1'b0;
      end

      if (staging_batch_done_i && (batch_outstanding_r == '0)) begin
        txn_valid_r <= '0;
        done_pending_r <= '0;
      end
    end
  end

  wire unused_inputs = rx_fetch_resp_is_factor_i ^ remote_ready_i
                     ^ ^txn_words_r;

endmodule
