// scoreboard_prefetcher.sv
// Tracks remote dependencies and maps repeated pulls of the same remote node
// to one staging entry.

module scoreboard_prefetcher
  import gbp_pkg::*;
#(
    parameter int NODE_ID_W       = gbp_pkg::NODE_ID_W
    , parameter int X_CORD_W      = gbp_pkg::X_CORD_W
    , parameter int Y_CORD_W      = gbp_pkg::Y_CORD_W
    , parameter int ADJ_COUNT_W   = gbp_pkg::ADJ_COUNT_W
    , parameter int DOF_W         = gbp_pkg::DOF_W
    , parameter int TXN_ID_W      = gbp_pkg::TXN_ID_W
    , parameter int STATE_WORDS_W = gbp_pkg::STATE_WORDS_W
    , parameter int SPM_ADDR_W    = gbp_pkg::SPM_ADDR_W
    , parameter int SCOREBOARD_DEPTH = gbp_pkg::SCOREBOARD_DEPTH
    , parameter int NUM_NODES     = gbp_pkg::NUM_NODES_PER_PE
    , parameter int STAGING_ENTRIES = gbp_pkg::STAGING_ENTRIES
    , parameter int STAGING_ENTRY_WORDS = gbp_pkg::STAGING_ENTRY_WORDS
    , parameter int STAGING_ENTRY_ID_W = gbp_pkg::STAGING_ENTRY_ID_W
) (
    input  logic clk_i
    , input  logic rst_n_i

    , input  logic                 rx_notif_valid_i
    , output logic                 rx_notif_ready_o
    , input  logic [NODE_ID_W-1:0] rx_notif_source_node_id_i
    , input  logic                 rx_notif_is_factor_i
    , input  logic [X_CORD_W-1:0]  rx_notif_source_x_i
    , input  logic [Y_CORD_W-1:0]  rx_notif_source_y_i

    , output logic                 fetch_req_valid_o
    , input  logic                 fetch_req_ready_i
    , output logic [NODE_ID_W-1:0] fetch_req_target_node_id_o
    , output logic [NODE_ID_W-1:0] fetch_req_consumer_node_id_o
    , output logic                 fetch_req_is_factor_o
    , output logic [X_CORD_W-1:0]  fetch_req_target_x_o
    , output logic [Y_CORD_W-1:0]  fetch_req_target_y_o
    , output logic [TXN_ID_W-1:0]  fetch_req_txn_id_o

    , input  logic                 complete_valid_i
    , input  logic [TXN_ID_W-1:0]  complete_txn_id_i
    , input  logic [NODE_ID_W-1:0] complete_node_id_i
    , input  logic [NODE_ID_W-1:0] complete_consumer_node_id_i

    , output logic                     staging_reserve_valid_o
    , output logic [STATE_WORDS_W-1:0] staging_reserve_words_o
    , output logic [TXN_ID_W-1:0]      staging_reserve_txn_id_o
    , output logic [SPM_ADDR_W-1:0]    staging_reserve_base_o
    , input  logic                     staging_reserve_ready_i
    , input  logic                     staging_batch_closed_i

    , input  logic                 adj_valid_i
    , output logic                 adj_ready_o
    , input  logic [NODE_ID_W-1:0] adj_neighbor_id_i
    , input  logic [X_CORD_W-1:0]  adj_neighbor_x_i
    , input  logic [Y_CORD_W-1:0]  adj_neighbor_y_i
    , input  logic                 adj_is_local_i
    , input  logic                 adj_last_i
    , input  logic [ADJ_COUNT_W-1:0] adj_edge_idx_i
    , input  logic [ADJ_COUNT_W-1:0] adj_msg_slot_i
    , input  logic [DOF_W-1:0]       adj_neighbor_dof_i
    , input  logic [NODE_ID_W-1:0] adj_current_node_id_i
    , input  logic                 adj_current_is_factor_i

    , output logic                 remote_base_valid_o
    , output logic [NODE_ID_W-1:0] remote_base_consumer_node_id_o
    , output logic [ADJ_COUNT_W-1:0] remote_base_edge_idx_o
    , output logic [SPM_ADDR_W-1:0] remote_base_addr_o

    , input  logic                 reset_valid_i
    , input  logic [NODE_ID_W-1:0] reset_node_id_i
    , input  logic                 reset_is_factor_i
    , input  logic                 clear_staging_i

    , output logic [NUM_NODES-1:0] node_ready_o

    , output logic [$clog2(SCOREBOARD_DEPTH):0] scoreboard_occupancy_o
    , output logic scoreboard_full_o
);


  localparam int FETCH_CONTEXTS = 8;
  localparam int FETCH_CONTEXT_W = $clog2(FETCH_CONTEXTS);
  localparam int PENDING_W = $clog2(SCOREBOARD_DEPTH + 1);

  typedef struct packed {
    logic [NODE_ID_W-1:0]         target_node;
    logic [NODE_ID_W-1:0]         consumer_node;
    logic                         source_is_factor;
    logic [X_CORD_W-1:0]          target_x;
    logic [Y_CORD_W-1:0]          target_y;
    logic [TXN_ID_W-1:0]          txn_id;
  } fetch_desc_t;

  fetch_desc_t fetch_fifo [SCOREBOARD_DEPTH];

  logic [TXN_ID_W-1:0] fifo_wr_ptr_r;
  logic [TXN_ID_W-1:0] fifo_rd_ptr_r;
  logic [$clog2(SCOREBOARD_DEPTH):0] fifo_count_r;
  logic [$clog2(SCOREBOARD_DEPTH):0] in_flight_count_r;
  logic [TXN_ID_W-1:0] next_txn_id_r;

  logic [FETCH_CONTEXTS-1:0] ctx_valid_r;
  logic [FETCH_CONTEXTS-1:0] ctx_adj_done_r;
  logic [FETCH_CONTEXTS-1:0][NODE_ID_W-1:0] ctx_node_id_r;
  logic [FETCH_CONTEXTS-1:0][PENDING_W-1:0] ctx_pending_r;

  logic adj_ctx_found;
  logic [FETCH_CONTEXT_W-1:0] adj_ctx_idx;
  logic ctx_free_found;
  logic [FETCH_CONTEXT_W-1:0] ctx_free_idx;
  logic complete_ctx_found;
  logic [FETCH_CONTEXT_W-1:0] complete_ctx_idx;

  logic complete_buf_valid_r;
  logic [TXN_ID_W-1:0] complete_txn_id_r;
  logic [NODE_ID_W-1:0] complete_node_id_r;
  logic [NODE_ID_W-1:0] complete_consumer_node_id_r;

  logic [NUM_NODES-1:0] node_ready_r;

  logic adj_buf_valid_r;
  logic [NODE_ID_W-1:0] adj_neighbor_id_r;
  logic [X_CORD_W-1:0]  adj_neighbor_x_r;
  logic [Y_CORD_W-1:0]  adj_neighbor_y_r;
  logic                 adj_is_local_r;
  logic                 adj_last_r;
  logic [ADJ_COUNT_W-1:0] adj_edge_idx_r;
  logic [ADJ_COUNT_W-1:0] adj_msg_slot_r;
  logic [DOF_W-1:0]       adj_neighbor_dof_r;
  logic [NODE_ID_W-1:0] adj_current_node_id_r;
  logic                 adj_current_is_factor_r;

  logic fetch_pending_r;
  logic fetch_reserve_valid_r;
  logic fetch_reserved_r;
  fetch_desc_t fetch_pending_desc_r;

  logic remote_base_valid_r;
  logic [NODE_ID_W-1:0] remote_base_consumer_node_id_r;
  logic [ADJ_COUNT_W-1:0] remote_base_edge_idx_r;
  logic [SPM_ADDR_W-1:0] remote_base_addr_r;

  wire [$clog2(SCOREBOARD_DEPTH):0] total_used_w = fifo_count_r + in_flight_count_r;
  wire fifo_full_w = (total_used_w >= SCOREBOARD_DEPTH[$clog2(SCOREBOARD_DEPTH):0]);
  wire fifo_empty_w = (fifo_count_r == '0);
  wire adj_input_accept_w = adj_valid_i && adj_ready_o;
  wire adj_process_w = adj_buf_valid_r && !staging_batch_closed_i
                     && (adj_is_local_r || !fifo_full_w)
                     && (adj_ctx_found || ctx_free_found);
  wire reserve_accept_w = fetch_reserve_valid_r && staging_reserve_ready_i;
  wire fetch_accept_w = fetch_pending_r && fetch_reserved_r && fetch_req_ready_i;
  wire complete_process_w = complete_buf_valid_r;

  always_comb begin
    adj_ctx_found = 1'b0;
    adj_ctx_idx = '0;
    ctx_free_found = 1'b0;
    ctx_free_idx = '0;
    complete_ctx_found = 1'b0;
    complete_ctx_idx = '0;
    for (int i = 0; i < FETCH_CONTEXTS; i++) begin
      if (!adj_ctx_found && adj_buf_valid_r && ctx_valid_r[i] && (ctx_node_id_r[i] == adj_current_node_id_r)) begin
        adj_ctx_found = 1'b1;
        adj_ctx_idx = FETCH_CONTEXT_W'(i);
      end
      if (!ctx_free_found && !ctx_valid_r[i]) begin
        ctx_free_found = 1'b1;
        ctx_free_idx = FETCH_CONTEXT_W'(i);
      end
      if (!complete_ctx_found && complete_buf_valid_r && ctx_valid_r[i]
          && (ctx_node_id_r[i] == complete_consumer_node_id_r)) begin
        complete_ctx_found = 1'b1;
        complete_ctx_idx = FETCH_CONTEXT_W'(i);
      end
    end
  end

  assign rx_notif_ready_o = 1'b1;
  assign scoreboard_occupancy_o = in_flight_count_r;
  assign scoreboard_full_o = fifo_full_w;

  assign fetch_req_valid_o = fetch_pending_r && fetch_reserved_r;
  assign fetch_req_target_node_id_o = fetch_pending_desc_r.target_node;
  assign fetch_req_consumer_node_id_o = fetch_pending_desc_r.consumer_node;
  assign fetch_req_is_factor_o = fetch_pending_desc_r.source_is_factor;
  assign fetch_req_target_x_o = fetch_pending_desc_r.target_x;
  assign fetch_req_target_y_o = fetch_pending_desc_r.target_y;
  assign fetch_req_txn_id_o = fetch_pending_desc_r.txn_id;

  assign staging_reserve_valid_o = fetch_reserve_valid_r;
  assign staging_reserve_words_o = STATE_WORDS_W'(STAGING_ENTRY_WORDS);
  assign staging_reserve_txn_id_o = fetch_pending_desc_r.txn_id;
  assign staging_reserve_base_o = gbp_pkg::SPM_ADDR_W'(gbp_pkg::STAGING_BASE_WORD)
                                + (SPM_ADDR_W'(fetch_pending_desc_r.txn_id) * SPM_ADDR_W'(STAGING_ENTRY_WORDS));

  assign remote_base_valid_o = remote_base_valid_r;
  assign remote_base_consumer_node_id_o = remote_base_consumer_node_id_r;
  assign remote_base_edge_idx_o = remote_base_edge_idx_r;
  assign remote_base_addr_o = remote_base_addr_r;

  assign node_ready_o = node_ready_r;

  assign adj_ready_o = !adj_buf_valid_r;

  function automatic [SPM_ADDR_W-1:0] compact_words_for_dof(input logic [DOF_W-1:0] dof);
    case (dof)
      4'd6: compact_words_for_dof = SPM_ADDR_W'(27);
      4'd3: compact_words_for_dof = SPM_ADDR_W'(9);
      default: compact_words_for_dof = SPM_ADDR_W'(2);
    endcase
  endfunction

  function automatic fetch_desc_t make_desc(
    input logic [NODE_ID_W-1:0] target_node,
    input logic [NODE_ID_W-1:0] consumer_node,
    input logic source_is_factor,
    input logic [X_CORD_W-1:0] target_x,
    input logic [Y_CORD_W-1:0] target_y,
    input logic [TXN_ID_W-1:0] txn_id
  );
    fetch_desc_t d;
    d.target_node = target_node;
    d.consumer_node = consumer_node;
    d.source_is_factor = source_is_factor;
    d.target_x = target_x;
    d.target_y = target_y;
    d.txn_id = txn_id;
    return d;
  endfunction

  always_ff @(posedge clk_i) begin
    if (!rst_n_i) begin
      fifo_wr_ptr_r <= '0;
      fifo_rd_ptr_r <= '0;
      fifo_count_r <= '0;
      in_flight_count_r <= '0;
      next_txn_id_r <= '0;
      ctx_valid_r <= '0;
      ctx_adj_done_r <= '0;
      ctx_node_id_r <= '0;
      ctx_pending_r <= '0;
      node_ready_r <= '0;
      complete_buf_valid_r <= 1'b0;
      complete_txn_id_r <= '0;
      complete_node_id_r <= '0;
      complete_consumer_node_id_r <= '0;
      adj_buf_valid_r <= 1'b0;
      adj_neighbor_id_r <= '0;
      adj_neighbor_x_r <= '0;
      adj_neighbor_y_r <= '0;
      adj_is_local_r <= 1'b0;
      adj_last_r <= 1'b0;
      adj_edge_idx_r <= '0;
      adj_msg_slot_r <= '0;
      adj_neighbor_dof_r <= '0;
      adj_current_node_id_r <= '0;
      adj_current_is_factor_r <= 1'b0;
      fetch_pending_r <= 1'b0;
      fetch_reserve_valid_r <= 1'b0;
      fetch_reserved_r <= 1'b0;
      fetch_pending_desc_r <= '0;
      remote_base_valid_r <= 1'b0;
      remote_base_consumer_node_id_r <= '0;
      remote_base_edge_idx_r <= '0;
      remote_base_addr_r <= '0;
      for (int i = 0; i < SCOREBOARD_DEPTH; i++) begin
        fetch_fifo[i] <= '0;
      end
    end else begin
      logic [$clog2(SCOREBOARD_DEPTH):0] fifo_count_next;
      logic [$clog2(SCOREBOARD_DEPTH):0] in_flight_count_next;
      logic [FETCH_CONTEXT_W-1:0] use_ctx_idx;
      logic [PENDING_W-1:0] pending_after_complete;
      logic source_is_factor_w;
      logic [SPM_ADDR_W-1:0] entry_base_w;
      logic [SPM_ADDR_W-1:0] source_offset_w;

      fifo_count_next = fifo_count_r;
      in_flight_count_next = in_flight_count_r;
      use_ctx_idx = adj_ctx_found ? adj_ctx_idx : ctx_free_idx;
      source_is_factor_w = !adj_current_is_factor_r;
      remote_base_valid_r <= 1'b0;

      if (clear_staging_i) begin
        fifo_wr_ptr_r <= '0;
        fifo_rd_ptr_r <= '0;
        fifo_count_next = '0;
        in_flight_count_next = '0;
        next_txn_id_r <= '0;
        adj_buf_valid_r <= 1'b0;
        fetch_pending_r <= 1'b0;
        fetch_reserve_valid_r <= 1'b0;
        fetch_reserved_r <= 1'b0;
        fetch_pending_desc_r <= '0;
        ctx_valid_r <= '0;
        ctx_adj_done_r <= '0;
        ctx_pending_r <= '0;
        complete_buf_valid_r <= 1'b0;
      end else begin
        if (adj_process_w) begin
          adj_buf_valid_r <= 1'b0;
          if (!adj_ctx_found) begin
            ctx_valid_r[use_ctx_idx] <= 1'b1;
            ctx_adj_done_r[use_ctx_idx] <= 1'b0;
            ctx_node_id_r[use_ctx_idx] <= adj_current_node_id_r;
            ctx_pending_r[use_ctx_idx] <= '0;
          end

          node_ready_r[adj_current_node_id_r] <= 1'b0;

          if (!adj_is_local_r) begin
            fetch_fifo[fifo_wr_ptr_r] <= make_desc(adj_neighbor_id_r,
                                                   adj_current_node_id_r,
                                                   source_is_factor_w,
                                                   adj_neighbor_x_r,
                                                   adj_neighbor_y_r,
                                                   next_txn_id_r);
            fifo_wr_ptr_r <= fifo_wr_ptr_r + 1'b1;
            fifo_count_next = fifo_count_next + 1'b1;
            next_txn_id_r <= next_txn_id_r + 1'b1;
            ctx_pending_r[use_ctx_idx] <= ctx_pending_r[use_ctx_idx] + PENDING_W'(1);

            entry_base_w = gbp_pkg::SPM_ADDR_W'(gbp_pkg::STAGING_BASE_WORD)
                         + (SPM_ADDR_W'(next_txn_id_r) * SPM_ADDR_W'(STAGING_ENTRY_WORDS));
            source_offset_w = SPM_ADDR_W'(adj_msg_slot_r) * compact_words_for_dof(adj_neighbor_dof_r);
            remote_base_valid_r <= 1'b1;
            remote_base_consumer_node_id_r <= adj_current_node_id_r;
            remote_base_edge_idx_r <= adj_edge_idx_r;
            remote_base_addr_r <= entry_base_w + source_offset_w;
          end

          if (adj_last_r) begin
            ctx_adj_done_r[use_ctx_idx] <= 1'b1;
            if (adj_is_local_r && (ctx_pending_r[use_ctx_idx] == '0)) begin
              node_ready_r[adj_current_node_id_r] <= 1'b1;
              ctx_valid_r[use_ctx_idx] <= 1'b0;
            end
          end
        end

        if (reserve_accept_w) begin
          fetch_reserve_valid_r <= 1'b0;
          fetch_reserved_r <= 1'b1;
        end

        if (fetch_accept_w) begin
          fetch_pending_r <= 1'b0;
          fetch_reserve_valid_r <= 1'b0;
          fetch_reserved_r <= 1'b0;
          in_flight_count_next = in_flight_count_next + 1'b1;
        end

        if (!fetch_pending_r && !fifo_empty_w && (in_flight_count_next == '0) && !staging_batch_closed_i) begin
          fetch_pending_desc_r <= fetch_fifo[fifo_rd_ptr_r];
          fetch_pending_r <= 1'b1;
          fetch_reserve_valid_r <= 1'b1;
          fetch_reserved_r <= 1'b0;
          fifo_rd_ptr_r <= fifo_rd_ptr_r + 1'b1;
          fifo_count_next = fifo_count_next - 1'b1;
        end

        if (complete_process_w) begin
          if (in_flight_count_next > 0) begin
            in_flight_count_next = in_flight_count_next - 1'b1;
          end
          if (complete_ctx_found && (ctx_pending_r[complete_ctx_idx] > 0)) begin
            pending_after_complete = ctx_pending_r[complete_ctx_idx] - PENDING_W'(1);
            ctx_pending_r[complete_ctx_idx] <= pending_after_complete;
            if (ctx_adj_done_r[complete_ctx_idx] && (pending_after_complete == '0)) begin
              node_ready_r[ctx_node_id_r[complete_ctx_idx]] <= 1'b1;
              ctx_valid_r[complete_ctx_idx] <= 1'b0;
            end
          end
        end

        if (reset_valid_i) begin
          // A writeback resets readiness for the completed consumer node only.
          // Do not clear the global fetch queue, in-flight count, or txn_id
          // allocator here: other scheduled nodes in the same phase can still
          // have remote fetches pending.  Clearing those global structures would
          // strand their control contexts waiting for node_ready_i.
          node_ready_r[reset_node_id_i] <= 1'b0;
          for (int i = 0; i < FETCH_CONTEXTS; i++) begin
            if (ctx_valid_r[i] && (ctx_node_id_r[i] == reset_node_id_i)) begin
              ctx_valid_r[i] <= 1'b0;
              ctx_adj_done_r[i] <= 1'b0;
              ctx_pending_r[i] <= '0;
            end
          end
        end

        if (complete_process_w) begin
          complete_buf_valid_r <= 1'b0;
        end

        if (complete_valid_i) begin
          complete_buf_valid_r <= 1'b1;
          complete_txn_id_r <= complete_txn_id_i;
          complete_node_id_r <= complete_node_id_i;
          complete_consumer_node_id_r <= complete_consumer_node_id_i;
        end

        if (adj_input_accept_w) begin
          adj_buf_valid_r <= 1'b1;
          adj_neighbor_id_r <= adj_neighbor_id_i;
          adj_neighbor_x_r <= adj_neighbor_x_i;
          adj_neighbor_y_r <= adj_neighbor_y_i;
          adj_is_local_r <= adj_is_local_i;
          adj_last_r <= adj_last_i;
          adj_edge_idx_r <= adj_edge_idx_i;
          adj_msg_slot_r <= adj_msg_slot_i;
          adj_neighbor_dof_r <= adj_neighbor_dof_i;
          adj_current_node_id_r <= adj_current_node_id_i;
          adj_current_is_factor_r <= adj_current_is_factor_i;
        end
      end

      fifo_count_r <= fifo_count_next;
      in_flight_count_r <= in_flight_count_next;
    end
  end

  // Notification inputs are accepted but fetch issue is driven by the adjacency
  // stream.  Completion node fields are retained for interface compatibility.
  wire unused_notif = rx_notif_valid_i ^ rx_notif_is_factor_i
                    ^ ^rx_notif_source_node_id_i ^ ^rx_notif_source_x_i
                    ^ ^rx_notif_source_y_i ^ complete_node_id_i[0]
                    ^ complete_txn_id_i[0] ^ reset_is_factor_i
                    ^ (STAGING_ENTRIES == 0) ^ (STAGING_ENTRY_ID_W == 0);

endmodule
