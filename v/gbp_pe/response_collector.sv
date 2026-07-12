// response_collector.sv
// Receives FETCH_RESPONSE from NoC Adapter.
// Streams data to accumulator AND writes to STAGING SPM.
// Manages STAGING allocation and batch control.
// Assembles 32-bit NoC flits into 64-bit SPM beats.

module response_collector
  import gbp_pkg::*;
#(
    parameter int NODE_ID_W     = gbp_pkg::NODE_ID_W
    , parameter int STATE_WORDS_W = gbp_pkg::STATE_WORDS_W
    , parameter int TXN_ID_W    = gbp_pkg::TXN_ID_W
    , parameter int DATA_WIDTH  = gbp_pkg::NOC_DATA_W
    , parameter int SPM_ADDR_W  = gbp_pkg::SPM_ADDR_W
    , parameter int BEAT_WIDTH  = gbp_pkg::BEAT_BITS
) (
    input  logic clk_i
    , input  logic rst_n_i

    // Fetch response ingress (from NoC Adapter RX)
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

    // STAGING write port (to SPM Arbiter)
    , output logic                 staging_wr_valid_o
    , input  logic                 staging_wr_ready_i
    , output logic [SPM_ADDR_W-1:0] staging_wr_addr_o
    , output logic [BEAT_WIDTH-1:0] staging_wr_data_o
    , output logic [WSTRB_W-1:0]    staging_wr_wstrb_o

    // Remote neighbor state stream to Accumulator
    , output logic                 remote_valid_o
    , input  logic                 remote_ready_i
    , output logic [DATA_WIDTH-1:0] remote_data_o
    , output logic                 remote_last_o

    // STAGING Allocator coordination (from ScoreboardPrefetcher)
    , input  logic                     staging_reserve_valid_i
    , input  logic [STATE_WORDS_W-1:0] staging_reserve_words_i
    , input  logic [TXN_ID_W-1:0]      staging_reserve_txn_id_i
    , input  logic [SPM_ADDR_W-1:0]    staging_reserve_base_i
    , output logic                     staging_reserve_ready_o

    // Batch control
    , output logic                     staging_batch_closed_o
    , input  logic                     staging_batch_done_i

    // To ScoreboardPrefetcher (completion notification)
    , output logic                 complete_valid_o
    , output logic [TXN_ID_W-1:0]  complete_txn_id_o
    , output logic [NODE_ID_W-1:0] complete_node_id_o
    , output logic [NODE_ID_W-1:0] complete_consumer_node_id_o
);

  // STAGING allocator state
  logic [SPM_ADDR_W-1:0] staging_bump_r;
  logic [SPM_ADDR_W-1:0] staging_reserved_r;
  logic [STATE_WORDS_W-1:0] batch_outstanding_r;

  // Transaction table (simplified: single entry for now)
  logic                     txn_valid_r;
  logic [SPM_ADDR_W-1:0]   txn_base_r;
  logic [STATE_WORDS_W-1:0] txn_words_r;
  logic [STATE_WORDS_W-1:0] txn_received_r;
  logic [TXN_ID_W-1:0]      txn_id_r;
  logic                         drain_active_r;
  logic [SPM_ADDR_W-1:0] txn_base_table_r [1 << TXN_ID_W];

  // Complete only after the final staged SPM write has been accepted.
  // Otherwise the control path can mark the consumer node ready in the same
  // cycle that the last remote word is still being written.
  logic                 done_pending_r;
  logic [TXN_ID_W-1:0]  done_txn_id_r;
  logic [NODE_ID_W-1:0] done_node_id_r;
  logic [NODE_ID_W-1:0] done_consumer_node_id_r;

  // Data write state
  logic writing_r;

  // 32 -> 64 beat assembly plus a small beat FIFO.  The NoC RX path
  // currently cannot be backpressured, so the collector must absorb a burst of
  // response data beats while the SPM arbiter accepts writes.
  logic [DATA_WIDTH-1:0]    beat_hold_r;
  logic [SPM_ADDR_W-1:0]    beat_addr_r;

  // The response collector drains assembled 64-bit writes only after the DONE
  // packet, so this FIFO must hold the largest compact fetch payload.  The
  // node header state_words field is 6 bits, i.e. at most 63 FP32 words, which
  // takes ceil(63/2)=32 64-bit SPM writes.
  localparam int BEAT_FIFO_DEPTH = 32;
  localparam int BEAT_FIFO_PTR_W = $clog2(BEAT_FIFO_DEPTH);
  logic [BEAT_FIFO_PTR_W-1:0] beat_fifo_wr_ptr_r;
  logic [BEAT_FIFO_PTR_W-1:0] beat_fifo_rd_ptr_r;
  logic [BEAT_FIFO_PTR_W:0]   beat_fifo_count_r;
  logic [BEAT_FIFO_DEPTH-1:0][BEAT_WIDTH-1:0]  beat_fifo_data_r;
  logic [BEAT_FIFO_DEPTH-1:0][SPM_ADDR_W-1:0]  beat_fifo_addr_r;
  logic [BEAT_FIFO_DEPTH-1:0][WSTRB_W-1:0]     beat_fifo_wstrb_r;

  // STAGING reservation: response data is written to a fixed slot derived
  // from txn_id.  Do not limit reservations by a monotonic per-batch bump:
  // a long phase can issue more than STAGING_ENTRIES total fetches, while only
  // a small number of contexts are live at once.  Limit only the number of
  // outstanding responses.
  localparam OUTSTANDING_DEPTH = 8;
  wire [SPM_ADDR_W-1:0] reserve_words = SPM_ADDR_W'(staging_reserve_words_i);
  assign staging_reserve_ready_o = (batch_outstanding_r < OUTSTANDING_DEPTH);

  // Batch closed when outstanding count reaches limit
  assign staging_batch_closed_o = (batch_outstanding_r >= OUTSTANDING_DEPTH);

  logic rst_i;
  assign rst_i = ~rst_n_i;

  logic                    remote_valid_r;
  logic [DATA_WIDTH-1:0]   remote_data_r;
  logic                    remote_last_r;

  // Data stream to accumulator.  Register these outputs to avoid a direct
  // rx_fetch_resp_* input to remote_* output timing path.
  assign remote_valid_o = remote_valid_r;
  assign remote_data_o  = remote_data_r;
  assign remote_last_o  = remote_last_r;

  // The current NoC RX adapter consumes mailbox stores immediately, so this
  // ready is informational until the adapter grows response backpressure.
  assign rx_fetch_resp_ready_o = 1'b1;

  wire rx_meta_accept_w = rx_fetch_resp_valid_i
                        && !rx_fetch_resp_data_valid_i && !rx_fetch_resp_done_valid_i;
  wire rx_data_accept_w = rx_fetch_resp_valid_i && rx_fetch_resp_data_valid_i;
  wire rx_done_accept_w = rx_fetch_resp_valid_i && rx_fetch_resp_done_valid_i;

  // Completion.  The pulse is delayed until no staged write is pending.
  assign complete_valid_o = done_pending_r && (beat_fifo_count_r == '0);
  assign complete_txn_id_o = done_txn_id_r;
  assign complete_node_id_o = done_node_id_r;
  assign complete_consumer_node_id_o = done_consumer_node_id_r;

  // STAGING write: drain the assembled beat FIFO into the SPM arbiter.
  assign staging_wr_valid_o = drain_active_r && (beat_fifo_count_r != '0);
  wire beat_fifo_pop_w = staging_wr_valid_o && staging_wr_ready_i;
  assign staging_wr_data_o  = beat_fifo_data_r[beat_fifo_rd_ptr_r];
  assign staging_wr_addr_o  = txn_base_r + beat_fifo_addr_r[beat_fifo_rd_ptr_r];
  assign staging_wr_wstrb_o = beat_fifo_wstrb_r[beat_fifo_rd_ptr_r];

  always_ff @(posedge clk_i) begin
    if (rst_i) begin
      staging_bump_r <= '0;
      staging_reserved_r <= '0;
      batch_outstanding_r <= '0;
      txn_valid_r <= 1'b0;
      txn_base_r <= '0;
      txn_words_r <= '0;
      txn_received_r <= '0;
      txn_id_r <= '0;
      drain_active_r <= 1'b0;
      done_pending_r <= 1'b0;
      done_txn_id_r <= '0;
      done_node_id_r <= '0;
      done_consumer_node_id_r <= '0;
      writing_r <= 1'b0;
      beat_hold_r <= '0;
      beat_addr_r <= '0;
      beat_fifo_wr_ptr_r <= '0;
      beat_fifo_rd_ptr_r <= '0;
      beat_fifo_count_r <= '0;
      beat_fifo_data_r <= '0;
      beat_fifo_addr_r <= '0;
      beat_fifo_wstrb_r <= '0;
      remote_valid_r <= 1'b0;
      remote_data_r <= '0;
      remote_last_r <= 1'b0;
      for (int i = 0; i < (1 << TXN_ID_W); i++) begin
        txn_base_table_r[i] <= '0;
      end
    end else begin
      remote_valid_r <= rx_data_accept_w;
      if (rx_data_accept_w) begin
        remote_data_r <= rx_fetch_resp_data_i;
        remote_last_r <= rx_fetch_resp_last_i;
      end else begin
        remote_last_r <= 1'b0;
      end

      // Drain one assembled beat when the SPM arbiter accepts it.
      if (beat_fifo_pop_w) begin
        beat_fifo_rd_ptr_r <= beat_fifo_rd_ptr_r + 1'b1;
        beat_fifo_count_r <= beat_fifo_count_r - 1'b1;
      end

      if (complete_valid_o) begin
        done_pending_r <= 1'b0;
        drain_active_r <= 1'b0;
      end

      // Handle reservation
      if (staging_reserve_valid_i && staging_reserve_ready_o) begin
        txn_base_table_r[staging_reserve_txn_id_i] <= staging_reserve_base_i;
        batch_outstanding_r <= batch_outstanding_r + 1;
      end

      // Handle response metadata
      if (rx_meta_accept_w) begin
        // Metadata starts a response.  The transaction id tags the staging
        // entry, so the base address is derived directly from the id.  The
        // reservation table is still filled for debug and range accounting.
        txn_valid_r <= 1'b1;
        txn_base_r <= gbp_pkg::SPM_ADDR_W'(gbp_pkg::STAGING_BASE_WORD)
                    + (SPM_ADDR_W'(rx_fetch_resp_txn_id_i) * SPM_ADDR_W'(gbp_pkg::STAGING_ENTRY_WORDS));
        txn_words_r <= rx_fetch_resp_state_words_i;
        txn_received_r <= '0;
        txn_id_r <= rx_fetch_resp_txn_id_i;
        staging_bump_r <= staging_bump_r + SPM_ADDR_W'((rx_fetch_resp_state_words_i + 1) >> 1); // beats = ceil(words/2)
        writing_r <= 1'b1;
      end

      // Handle data words
      if (rx_data_accept_w && writing_r) begin
        if (txn_received_r[0] == 1'b0) begin
          // First word of 64-bit beat
          beat_hold_r <= rx_fetch_resp_data_i;
          beat_addr_r <= txn_base_r + SPM_ADDR_W'((txn_received_r >> 1) << 1);
        end else begin
          // Second word: assemble full beat and enqueue it for SPM write.
          beat_fifo_data_r[beat_fifo_wr_ptr_r] <= {rx_fetch_resp_data_i, beat_hold_r};
          beat_fifo_addr_r[beat_fifo_wr_ptr_r] <= SPM_ADDR_W'((txn_received_r >> 1) << 1);
          beat_fifo_wstrb_r[beat_fifo_wr_ptr_r] <= {WSTRB_W{1'b1}};
          beat_fifo_wr_ptr_r <= beat_fifo_wr_ptr_r + 1'b1;
          beat_fifo_count_r <= beat_fifo_count_r + 1'b1 - {{BEAT_FIFO_PTR_W{1'b0}}, beat_fifo_pop_w};
        end

        txn_received_r <= txn_received_r + 1;

        if (rx_fetch_resp_last_i) begin
          writing_r <= 1'b0;
          if (txn_received_r[0] == 1'b0) begin
            // Odd word count: flush single 32-bit word in lower half.
            beat_fifo_data_r[beat_fifo_wr_ptr_r] <= BEAT_WIDTH'(rx_fetch_resp_data_i);
            beat_fifo_addr_r[beat_fifo_wr_ptr_r] <= SPM_ADDR_W'((txn_received_r >> 1) << 1);
            beat_fifo_wstrb_r[beat_fifo_wr_ptr_r] <= WSTRB_W'(4'b1111);
            beat_fifo_wr_ptr_r <= beat_fifo_wr_ptr_r + 1'b1;
            beat_fifo_count_r <= beat_fifo_count_r + 1'b1 - {{BEAT_FIFO_PTR_W{1'b0}}, beat_fifo_pop_w};
          end
        end
      end

      // Handle done.  Latch completion fields, but do not notify the
      // scoreboard until any assembled SPM write has drained.
      if (rx_done_accept_w) begin
        txn_valid_r <= 1'b0;
        drain_active_r <= 1'b1;
        done_pending_r <= 1'b1;
        done_txn_id_r <= rx_fetch_resp_txn_id_i;
        done_node_id_r <= rx_fetch_resp_node_id_i;
        done_consumer_node_id_r <= rx_fetch_resp_consumer_node_id_i;
        if (batch_outstanding_r > 0) begin
          batch_outstanding_r <= batch_outstanding_r - 1;
        end
      end

      // Handle batch done
      if (staging_batch_done_i) begin
        staging_bump_r <= '0;
        staging_reserved_r <= '0;
      end
    end
  end

endmodule
