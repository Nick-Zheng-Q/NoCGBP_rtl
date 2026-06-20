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

  localparam EDGE_IDLE      = 2'b00;
  localparam EDGE_NOTIFIED  = 2'b01;
  localparam EDGE_IN_FLIGHT = 2'b10;
  localparam EDGE_READY     = 2'b11;
  localparam CACHE_INVALID  = 2'b00;
  localparam CACHE_FILLING  = 2'b01;
  localparam CACHE_VALID    = 2'b10;
  localparam int PENDING_W  = NUM_NODES * ADJ_COUNT_W;

  typedef struct packed {
    logic [1:0]                   state;
    logic [NODE_ID_W-1:0]         consumer_node;
    logic [NODE_ID_W-1:0]         source_node;
    logic [X_CORD_W-1:0]          source_x;
    logic [Y_CORD_W-1:0]          source_y;
    logic                         source_is_factor;
    logic [STAGING_ENTRY_ID_W-1:0] entry_id;
  } edge_entry_t;

  typedef struct packed {
    logic [1:0]             state;
    logic [NODE_ID_W-1:0]   source_node;
    logic [X_CORD_W-1:0]    source_x;
    logic [Y_CORD_W-1:0]    source_y;
    logic                   source_is_factor;
  } cache_entry_t;

  edge_entry_t edges [SCOREBOARD_DEPTH];
  cache_entry_t cache [STAGING_ENTRIES];
  
  logic [NUM_NODES-1:0] node_has_edge_r;
  logic [PENDING_W-1:0] node_pending_r;
  logic [NUM_NODES-1:0] node_registered_r;
  logic [$clog2(SCOREBOARD_DEPTH):0] sb_count_r;
  logic [TXN_ID_W-1:0] free_ptr_r;
  logic [TXN_ID_W-1:0] scan_ptr_r;
  logic [STAGING_ENTRY_ID_W-1:0] cache_alloc_ptr_r;
  logic cache_free_found;
  logic [STAGING_ENTRY_ID_W-1:0] cache_free_idx;
  logic adj_cache_match_found;
  logic adj_source_is_factor;

  logic                 fetch_pending_r;
  logic [NODE_ID_W-1:0] fetch_target_r;
  logic [NODE_ID_W-1:0] fetch_consumer_r;
  logic                 fetch_is_factor_r;
  logic [X_CORD_W-1:0]  fetch_target_x_r;
  logic [Y_CORD_W-1:0]  fetch_target_y_r;
  logic [TXN_ID_W-1:0]  fetch_txn_id_r;
  logic [TXN_ID_W-1:0]  fetch_edge_idx_r;

  logic remote_base_valid_r;
  logic [NODE_ID_W-1:0] remote_base_consumer_node_id_r;
  logic [ADJ_COUNT_W-1:0] remote_base_edge_idx_r;
  logic [SPM_ADDR_W-1:0] remote_base_addr_r;

  assign rx_notif_ready_o = 1'b1;
  assign scoreboard_occupancy_o = sb_count_r;
  assign scoreboard_full_o = (sb_count_r >= SCOREBOARD_DEPTH);

  assign fetch_req_valid_o = fetch_pending_r && !staging_batch_closed_i;
  assign fetch_req_target_node_id_o = fetch_target_r;
  assign fetch_req_consumer_node_id_o = fetch_consumer_r;
  assign fetch_req_is_factor_o = fetch_is_factor_r;
  assign fetch_req_target_x_o = fetch_target_x_r;
  assign fetch_req_target_y_o = fetch_target_y_r;
  assign fetch_req_txn_id_o = fetch_txn_id_r;

  assign staging_reserve_valid_o = fetch_pending_r && fetch_req_ready_i && !staging_batch_closed_i;
  assign staging_reserve_words_o = STATE_WORDS_W'(STAGING_ENTRY_WORDS);
  assign staging_reserve_txn_id_o = fetch_txn_id_r;
  assign staging_reserve_base_o = gbp_pkg::SPM_ADDR_W'(gbp_pkg::STAGING_BASE_WORD)
                                + (SPM_ADDR_W'(fetch_txn_id_r) * SPM_ADDR_W'(STAGING_ENTRY_WORDS));

  assign remote_base_valid_o = remote_base_valid_r;
  assign remote_base_consumer_node_id_o = remote_base_consumer_node_id_r;
  assign remote_base_edge_idx_o = remote_base_edge_idx_r;
  assign remote_base_addr_o = remote_base_addr_r;

  generate
    for (genvar gi = 0; gi < NUM_NODES; gi++) begin : g_nr
      assign node_ready_o[gi] = node_has_edge_r[gi]
              && (node_pending_r[gi*ADJ_COUNT_W +: ADJ_COUNT_W] == '0);
    end
  endgenerate

  function automatic [SPM_ADDR_W-1:0] compact_words_for_dof(input logic [DOF_W-1:0] dof);
    case (dof)
      4'd6: compact_words_for_dof = SPM_ADDR_W'(27);
      4'd3: compact_words_for_dof = SPM_ADDR_W'(9);
      default: compact_words_for_dof = SPM_ADDR_W'(2);
    endcase
  endfunction

  function automatic [PENDING_W-1:0] pending_incr(
    input [PENDING_W-1:0] cur,
    input [NODE_ID_W-1:0] node_id
  );
    pending_incr = cur;
    pending_incr[node_id*ADJ_COUNT_W +: ADJ_COUNT_W] =
      cur[node_id*ADJ_COUNT_W +: ADJ_COUNT_W] + 1'b1;
  endfunction

  function automatic [PENDING_W-1:0] pending_decr(
    input [PENDING_W-1:0] cur,
    input [NODE_ID_W-1:0] node_id
  );
    pending_decr = cur;
    pending_decr[node_id*ADJ_COUNT_W +: ADJ_COUNT_W] =
      cur[node_id*ADJ_COUNT_W +: ADJ_COUNT_W] - 1'b1;
  endfunction

  function automatic [PENDING_W-1:0] pending_clear_node(
    input [PENDING_W-1:0] cur,
    input [NODE_ID_W-1:0] node_id
  );
    pending_clear_node = cur;
    pending_clear_node[node_id*ADJ_COUNT_W +: ADJ_COUNT_W] = '0;
  endfunction

  function automatic logic cache_match(
    input cache_entry_t e,
    input [NODE_ID_W-1:0] node_id,
    input [X_CORD_W-1:0] x,
    input [Y_CORD_W-1:0] y,
    input logic is_factor
  );
    cache_match = (e.state != CACHE_INVALID)
               && (e.source_node == node_id)
               && (e.source_x == x)
               && (e.source_y == y)
               && (e.source_is_factor == is_factor);
  endfunction

  assign adj_source_is_factor = !adj_current_is_factor_i;

  always_comb begin
    cache_free_found = 1'b0;
    cache_free_idx = '0;
    adj_cache_match_found = 1'b0;
    for (int i = 0; i < STAGING_ENTRIES; i++) begin
      if (!cache_free_found && cache[i].state == CACHE_INVALID) begin
        cache_free_found = 1'b1;
        cache_free_idx = STAGING_ENTRY_ID_W'(i);
      end
      if (!adj_cache_match_found && cache_match(cache[i], adj_neighbor_id_i, adj_neighbor_x_i,
                                                adj_neighbor_y_i, adj_source_is_factor)) begin
        adj_cache_match_found = 1'b1;
      end
    end
  end

  assign adj_ready_o = !scoreboard_full_o
                    && !staging_batch_closed_i
                    && (adj_is_local_i || adj_cache_match_found || cache_free_found);

  always_ff @(posedge clk_i) begin
    if (!rst_n_i) begin
      sb_count_r <= '0;
      free_ptr_r <= '0;
      scan_ptr_r <= '0;
      cache_alloc_ptr_r <= '0;
      fetch_pending_r <= 1'b0;
      node_has_edge_r <= '0;
      node_pending_r <= '0;
      node_registered_r <= '0;
      remote_base_valid_r <= 1'b0;
      remote_base_consumer_node_id_r <= '0;
      remote_base_edge_idx_r <= '0;
      remote_base_addr_r <= '0;
      for (int i = 0; i < SCOREBOARD_DEPTH; i++) begin
        edges[i] <= '0;
      end
      for (int i = 0; i < STAGING_ENTRIES; i++) begin
        cache[i] <= '0;
      end
    end else begin
      logic [PENDING_W-1:0] pending_next;
      logic [$clog2(SCOREBOARD_DEPTH):0] sb_next;
      logic [STAGING_ENTRY_ID_W-1:0] matched_entry;
      logic match_found;
      logic matched_valid;
      logic source_is_factor_w;
      logic [SPM_ADDR_W-1:0] entry_base_w;
      logic [SPM_ADDR_W-1:0] source_offset_w;

      pending_next = node_pending_r;
      sb_next = sb_count_r;
      remote_base_valid_r <= 1'b0;

      if (clear_staging_i) begin
        for (int i = 0; i < STAGING_ENTRIES; i++) begin
          cache[i].state <= CACHE_INVALID;
        end
        fetch_pending_r <= 1'b0;
        sb_next = '0;
      end

      if (adj_valid_i && adj_ready_o && !node_registered_r[adj_current_node_id_i]) begin
        node_has_edge_r[adj_current_node_id_i] <= 1'b1;
        source_is_factor_w = !adj_current_is_factor_i;
        match_found = 1'b0;
        matched_valid = 1'b0;
        matched_entry = '0;
        for (int i = 0; i < STAGING_ENTRIES; i++) begin
          if (!match_found && cache_match(cache[i], adj_neighbor_id_i, adj_neighbor_x_i,
                                          adj_neighbor_y_i, source_is_factor_w)) begin
            match_found = 1'b1;
            matched_entry = STAGING_ENTRY_ID_W'(i);
            matched_valid = (cache[i].state == CACHE_VALID);
          end
        end
        if (!match_found) begin
          matched_entry = cache_free_idx;
          cache[cache_free_idx].state <= CACHE_FILLING;
          cache[cache_free_idx].source_node <= adj_neighbor_id_i;
          cache[cache_free_idx].source_x <= adj_neighbor_x_i;
          cache[cache_free_idx].source_y <= adj_neighbor_y_i;
          cache[cache_free_idx].source_is_factor <= source_is_factor_w;
          cache_alloc_ptr_r <= cache_free_idx + 1'b1;
        end

        edges[free_ptr_r].consumer_node <= adj_current_node_id_i;
        edges[free_ptr_r].source_node <= adj_neighbor_id_i;
        edges[free_ptr_r].source_x <= adj_neighbor_x_i;
        edges[free_ptr_r].source_y <= adj_neighbor_y_i;
        edges[free_ptr_r].source_is_factor <= source_is_factor_w;
        edges[free_ptr_r].entry_id <= matched_entry;

        if (adj_is_local_i || matched_valid) begin
          edges[free_ptr_r].state <= EDGE_READY;
        end else if (match_found) begin
          edges[free_ptr_r].state <= EDGE_IN_FLIGHT;
          pending_next = pending_incr(pending_next, adj_current_node_id_i);
        end else begin
          edges[free_ptr_r].state <= EDGE_NOTIFIED;
          pending_next = pending_incr(pending_next, adj_current_node_id_i);
        end

        if (!adj_is_local_i) begin
          entry_base_w = gbp_pkg::SPM_ADDR_W'(gbp_pkg::STAGING_BASE_WORD)
                       + (SPM_ADDR_W'(matched_entry) * SPM_ADDR_W'(STAGING_ENTRY_WORDS));
          source_offset_w = SPM_ADDR_W'(adj_msg_slot_i) * compact_words_for_dof(adj_neighbor_dof_i);
          remote_base_valid_r <= 1'b1;
          remote_base_consumer_node_id_r <= adj_current_node_id_i;
          remote_base_edge_idx_r <= adj_edge_idx_i;
          remote_base_addr_r <= entry_base_w + source_offset_w;
        end

        free_ptr_r <= free_ptr_r + 1'b1;
        if (adj_last_i) begin
          node_registered_r[adj_current_node_id_i] <= 1'b1;
        end
      end

      if (fetch_pending_r && fetch_req_ready_i && staging_reserve_ready_i && !staging_batch_closed_i) begin
        edges[fetch_edge_idx_r].state <= EDGE_IN_FLIGHT;
        fetch_pending_r <= 1'b0;
        sb_next = sb_next + 1'b1;
      end

      // The response path carries txn_id in META/DONE, not in every DATA
      // flit, so this PE accepts one remote response stream at a time.
      // Keep fetch issue serialized until response_collector is widened to
      // track multiple interleaved response streams.
      if (!fetch_pending_r && (sb_count_r == '0) && !staging_batch_closed_i) begin
        for (int i = 0; i < SCOREBOARD_DEPTH; i++) begin
          logic [TXN_ID_W-1:0] idx;
          idx = scan_ptr_r + TXN_ID_W'(i);
          if (edges[idx].state == EDGE_NOTIFIED) begin
            fetch_pending_r   <= 1'b1;
            fetch_target_r    <= edges[idx].source_node;
            fetch_consumer_r  <= edges[idx].consumer_node;
            fetch_is_factor_r <= edges[idx].source_is_factor;
            fetch_target_x_r  <= edges[idx].source_x;
            fetch_target_y_r  <= edges[idx].source_y;
            // The transaction id tags the staging entry.  A completion for
            // this id marks every consumer edge that was waiting for the same
            // remote source.
            fetch_txn_id_r    <= TXN_ID_W'(edges[idx].entry_id);
            fetch_edge_idx_r  <= idx;
            scan_ptr_r        <= idx + 1'b1;
            break;
          end
        end
      end

      if (complete_valid_i) begin
        logic [STAGING_ENTRY_ID_W-1:0] done_entry;
        done_entry = STAGING_ENTRY_ID_W'(complete_txn_id_i);
        cache[done_entry].state <= CACHE_VALID;
        if (sb_next > 0) sb_next = sb_next - 1'b1;
        for (int i = 0; i < SCOREBOARD_DEPTH; i++) begin
          if (edges[i].state == EDGE_IN_FLIGHT && edges[i].entry_id == done_entry) begin
            edges[i].state <= EDGE_READY;
            pending_next = pending_decr(pending_next, edges[i].consumer_node);
          end
        end
      end

      if (reset_valid_i) begin
        for (int i = 0; i < SCOREBOARD_DEPTH; i++) begin
          if (edges[i].consumer_node == reset_node_id_i) begin
            logic keep_entry_live;
            keep_entry_live = 1'b0;
            for (int j = 0; j < SCOREBOARD_DEPTH; j++) begin
              if ((j != i)
                  && (edges[j].state != EDGE_IDLE)
                  && (edges[j].entry_id == edges[i].entry_id)
                  && (edges[j].consumer_node != reset_node_id_i)) begin
                keep_entry_live = 1'b1;
              end
            end
            if (!keep_entry_live) begin
              cache[edges[i].entry_id].state <= CACHE_INVALID;
            end
            edges[i].state <= EDGE_IDLE;
          end
        end
        pending_next = pending_clear_node(pending_next, reset_node_id_i);
        node_has_edge_r[reset_node_id_i] <= 1'b0;
        node_registered_r[reset_node_id_i] <= 1'b0;
      end

      sb_count_r <= sb_next;
      node_pending_r <= pending_next;
    end
  end

  // Silence unused debug inputs until notification-driven filtering is restored.
  wire unused_notif = rx_notif_valid_i ^ rx_notif_is_factor_i
                    ^ ^rx_notif_source_node_id_i ^ ^rx_notif_source_x_i
                    ^ ^rx_notif_source_y_i ^ complete_node_id_i[0]
                    ^ complete_consumer_node_id_i[0] ^ reset_is_factor_i;

endmodule
