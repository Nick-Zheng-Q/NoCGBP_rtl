// gbp_pe_control_subsystem.sv
// Encapsulates the foreground control pipeline:
//   phase_controller -> node_scheduler -> metadata_scanner -> local_neighbor_state_reader
//
// The local_neighbor_state_reader is internal to this subsystem. It receives the
// adjacency stream from metadata_scanner, stalls the scanner when a local neighbor
// is encountered, reads the neighbor's NodeHeader to obtain state_base/state_words,
// then reads the neighbor state from SPM STATE and forwards it to the accumulator.

module gbp_pe_control_subsystem
  import gbp_pkg::*;
#(
    parameter int NUM_NODES     = gbp_pkg::NUM_NODES_PER_PE,
    parameter int NODE_ID_W     = gbp_pkg::NODE_ID_W,
    parameter int SPM_ADDR_W    = gbp_pkg::SPM_ADDR_W,
    parameter int STATE_WORDS_W = gbp_pkg::STATE_WORDS_W,
    parameter int ADJ_COUNT_W   = gbp_pkg::NODE_ADJ_COUNT_W,
    parameter int DOF_W         = gbp_pkg::DOF_W,
    parameter int BEAT_BITS     = gbp_pkg::BEAT_BITS,
    parameter int X_CORD_W      = gbp_pkg::X_CORD_W,
    parameter int Y_CORD_W      = gbp_pkg::Y_CORD_W,
    parameter bit EXPLICIT_START_ONLY = 1'b0,
    parameter bit READ_LOCAL_STATE_STREAM = 1'b1
)(
    input  logic clk,
    input  logic rst_n,

    // External start instruction and reverse_index_lookup affected nodes
    input  logic                 start_valid_i,
    output logic                 start_ready_o,
    input  logic [NODE_ID_W-1:0] start_node_id_i,
    input  logic                 start_is_factor_i,

    // Autonomous range seed.  This seeds one contiguous PE-local node-id range
    // into node_scheduler; compute still uses the normal scheduler/metadata path.
    input  logic                 range_start_valid_i,
    output logic                 range_start_ready_o,
    input  logic [NODE_ID_W-1:0] range_start_base_node_id_i,
    input  logic [15:0]          range_start_count_i,
    input  logic                 range_start_is_factor_i,
    output logic                 range_seed_busy_o,
    output logic                 range_seed_done_o,

    input  logic                 bitmap_wr_valid_i,
    output logic                 bitmap_wr_ready_o,
    input  logic                 bitmap_wr_is_factor_i,
    input  logic                 bitmap_wr_next_i,
    input  logic [7:0]           bitmap_wr_chunk_idx_i,
    input  logic [63:0]          bitmap_wr_data_i,
    input  logic [63:0]          bitmap_wr_mask_i,

    input  logic                 region_start_i,
    input  logic                 region_clear_i,
    input  logic [7:0]           region_k_local_i,
    output logic                 region_active_o,
    output logic                 region_factor_done_o,
    output logic                 region_variable_done_o,
    output logic                 region_done_o,
    output logic                 region_quiescent_o,
    output logic                 region_final_round_o,

    input  logic                 affected_valid_i,
    input  logic [NODE_ID_W-1:0] affected_local_id_i,

    // From writeback controller: completion pulse
    input  logic wb_done_i,

    // To compute subsystem: command + metadata
    output logic                 cmd_valid_o,
    input  logic                 cmd_ready_i,
    output logic [NODE_ID_W-1:0] cmd_node_id_o,
    output logic                 cmd_is_factor_o,
    output logic                 cmd_is_ba_factor_o,
    output logic [DOF_W-1:0]     cmd_dof_o,
    output logic [ADJ_COUNT_W-1:0] cmd_adj_count_o,
    output logic [STATE_WORDS_W-1:0] cmd_state_words_o,
    output logic [SPM_ADDR_W-1:0]  cmd_state_base_o,
    output logic [MAX_ADJ_COUNT-1:0][DOF_W-1:0] cmd_neighbor_dofs_o,
    output logic [MAX_ADJ_COUNT-1:0][SPM_ADDR_W-1:0] cmd_msg_bases_o,
    output logic                 cmd_stream_messages_o,
    output logic                 stream_msg_valid_o,
    input  logic                 stream_msg_ready_i,
    output logic [SPM_ADDR_W-1:0] stream_msg_base_o,
    output logic [15:0]          stream_msg_nbeats_o,

    // Adjacency info to writeback controller (latched when cmd fires)
    output logic [ADJ_COUNT_W-1:0] wb_adj_count_o,
    output logic [MAX_ADJ_COUNT-1:0][NODE_ID_W-1:0] wb_adj_neighbor_ids_o,
    output logic [MAX_ADJ_COUNT-1:0][X_CORD_W-1:0]  wb_adj_neighbor_xs_o,
    output logic [MAX_ADJ_COUNT-1:0][Y_CORD_W-1:0]  wb_adj_neighbor_ys_o,
    output logic [MAX_ADJ_COUNT-1:0]                 wb_adj_is_local_o,

    // Adjacency stream to fetch subsystem
    output logic                 adj_valid_o,
    input  logic                 adj_ready_i,
    output logic [NODE_ID_W-1:0] adj_neighbor_id_o,
    output logic [X_CORD_W-1:0]  adj_neighbor_x_o,
    output logic [Y_CORD_W-1:0]  adj_neighbor_y_o,
    output logic                 adj_is_local_o,
    output logic                 adj_last_o,
    output logic [ADJ_COUNT_W-1:0] adj_edge_idx_o,
    output logic [ADJ_COUNT_W-1:0] adj_msg_slot_o,
    output logic [DOF_W-1:0]       adj_neighbor_dof_o,
    output logic [NODE_ID_W-1:0]   adj_current_node_id_o,
    output logic                 adj_current_is_factor_o,
    output logic                 adj_current_is_ba_factor_o,

    input  logic                 remote_base_valid_i,
    input  logic [NODE_ID_W-1:0] remote_base_consumer_node_id_i,
    input  logic [ADJ_COUNT_W-1:0] remote_base_edge_idx_i,
    input  logic [SPM_ADDR_W-1:0] remote_base_addr_i,

    input  logic                 remote_message_valid_i,
    output logic                 remote_message_ready_o,
    input  logic [NODE_ID_W-1:0] remote_message_consumer_node_id_i,
    input  logic [ADJ_COUNT_W-1:0] remote_message_edge_idx_i,
    input  logic [SPM_ADDR_W-1:0] remote_message_base_addr_i,

    // From fetch scoreboard: bit is set after all remote fetch responses for
    // that consumer node have been staged into SPM.  The staging address can
    // arrive earlier than the data, so command issue must wait for this bit
    // when the scanned node has at least one remote dependency.
    input  logic [NUM_NODES-1:0] node_ready_i,

    // Scoreboard reset from writeback controller
    input  logic                 reset_valid_i,
    input  logic [NODE_ID_W-1:0] reset_node_id_i,
    input  logic                 reset_is_factor_i,

    // Whitebox metadata scanner override (active-high: use wb_ms_* instead of sched_valid)
    input  logic                 wb_ms_cmd_valid_i,
    input  logic [NODE_ID_W-1:0] wb_ms_cmd_node_id_i,
    input  logic                 wb_ms_cmd_is_factor_i,

    // Whitebox local reader override (active-high: skip SPM header read)
    input  logic                 wb_lr_valid_i,
    input  logic [SPM_ADDR_W-1:0] wb_lr_state_base_i,
    input  logic [STATE_WORDS_W-1:0] wb_lr_state_words_i,
    input  logic [NODE_ID_W-1:0] wb_lr_neighbor_id_i,

    // SPM read port (to memory subsystem) — shared by metadata_scanner and local_reader
    output logic                 spm_rd_valid_o,
    input  logic                 spm_rd_ready_i,
    output logic [SPM_ADDR_W-1:0] spm_rd_addr_o,
    input  logic [BEAT_BITS-1:0]  spm_rd_data_i,

    // Local neighbor state to accumulator
    output logic                 local_valid_o,
    input  logic                 local_ready_i,
    output logic [FP32_W-1:0]   local_data_o,
    output logic                 local_last_o,

    // My coordinates (for local/remote classification)
    input  logic [X_CORD_W-1:0] my_x_i,
    input  logic [Y_CORD_W-1:0] my_y_i
);

  // ========================================================================
  // Phase Controller
  // ========================================================================
  logic                 sched_valid;
  logic [NODE_ID_W-1:0] sched_node_id;
  logic                 sched_is_factor;
  logic                 no_schedulable_nodes;
  logic                 scheduler_has_any_pending;
  logic                 phase_factor_first;
  logic                 phase_switch_pulse;
  logic                 phase_no_schedulable;
  logic                 phase_had_pending_r;
  logic                 scheduler_clear_w;
  logic                 scheduler_enable_w;

  logic                 region_active_r;
  logic                 region_done_r;
  logic                 region_config_mode_r;
  logic [7:0]           region_k_local_r;
  logic [7:0]           region_iter_count_r;
  logic                 region_factor_done_r;
  logic                 region_variable_done_r;
  logic                 region_var_wb_seen_r;
  logic                 region_quiescent_w;

  wire region_factor_done_w = region_active_r && !region_done_r
                            && phase_switch_pulse && phase_factor_first;
  wire region_variable_done_w = region_active_r && !region_done_r
                              && region_var_wb_seen_r
                              && phase_switch_pulse && !phase_factor_first;
  wire [7:0] region_k_local_nonzero_w = (region_k_local_i == 8'd0) ? 8'd1 : region_k_local_i;

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      region_active_r <= 1'b0;
      region_done_r <= 1'b0;
      region_config_mode_r <= 1'b0;
      region_k_local_r <= 8'd1;
      region_iter_count_r <= '0;
      region_factor_done_r <= 1'b0;
      region_variable_done_r <= 1'b0;
      region_var_wb_seen_r <= 1'b0;
    end else begin
      region_factor_done_r <= 1'b0;
      region_variable_done_r <= 1'b0;
      if (region_clear_i) begin
        region_active_r <= 1'b0;
        region_done_r <= 1'b0;
        region_config_mode_r <= 1'b1;
        region_k_local_r <= 8'd1;
        region_iter_count_r <= '0;
        region_var_wb_seen_r <= 1'b0;
      end else if (region_start_i) begin
        region_active_r <= 1'b1;
        region_done_r <= 1'b0;
        region_config_mode_r <= 1'b0;
        region_k_local_r <= region_k_local_nonzero_w;
        region_iter_count_r <= '0;
        region_var_wb_seen_r <= 1'b0;
      end else begin
        if (phase_switch_pulse) begin
          region_var_wb_seen_r <= 1'b0;
        end else if (reset_valid_i && !reset_is_factor_i) begin
          region_var_wb_seen_r <= 1'b1;
        end
        if (region_factor_done_w) begin
          region_factor_done_r <= 1'b1;
        end
        if (region_variable_done_w) begin
          region_variable_done_r <= 1'b1;
          if ((region_iter_count_r + 8'd1) >= region_k_local_r) begin
            region_done_r <= 1'b1;
          end else begin
            region_iter_count_r <= region_iter_count_r + 8'd1;
          end
        end
      end
    end
  end

  assign scheduler_clear_w = region_clear_i;
  assign scheduler_enable_w = !region_config_mode_r && (!region_active_r || !region_done_r);
  assign region_active_o = region_active_r;
  assign region_factor_done_o = region_factor_done_r;
  assign region_variable_done_o = region_variable_done_r;
  assign region_done_o = region_done_r;
  assign region_final_round_o = region_active_r && !region_done_r
                              && ((region_iter_count_r + 8'd1) >= region_k_local_r);

  phase_controller u_phase_controller (
    .clk_i(clk)
    ,.rst_n_i(rst_n)
    ,.sched_valid_i(sched_valid)
    ,.no_schedulable_nodes_i(phase_no_schedulable)
    ,.wb_done_i(wb_done_i)
    ,.phase_factor_first_o(phase_factor_first)
    ,.phase_switch_pulse_o(phase_switch_pulse)
  );

  // ========================================================================
  // Node Scheduler
  // ========================================================================
  logic sched_ready;
  logic sched_affected_valid;
  logic sched_affected_ready;
  logic [NODE_ID_W-1:0] sched_affected_id;
  logic sched_affected_is_factor;
  logic sched_affected_force_fifo;

  logic range_active_r;
  logic [NODE_ID_W-1:0] range_next_node_r;
  logic [15:0] range_remaining_r;
  logic range_is_factor_r;
  logic range_seed_done_r;

  wire range_issue_w = range_active_r && sched_affected_ready;
  wire range_accept_w = range_start_valid_i && range_start_ready_o;

  assign range_start_ready_o = !range_active_r;
  assign range_seed_busy_o   = range_active_r;
  assign range_seed_done_o   = range_seed_done_r;

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      range_active_r <= 1'b0;
      range_next_node_r <= '0;
      range_remaining_r <= '0;
      range_is_factor_r <= 1'b0;
      range_seed_done_r <= 1'b0;
    end else begin
      range_seed_done_r <= 1'b0;
      if (range_accept_w) begin
        if (range_start_count_i == 16'd0) begin
          range_active_r <= 1'b0;
          range_remaining_r <= '0;
          range_seed_done_r <= 1'b1;
        end else begin
          range_active_r <= 1'b1;
          range_next_node_r <= range_start_base_node_id_i;
          range_remaining_r <= range_start_count_i;
          range_is_factor_r <= range_start_is_factor_i;
        end
      end else if (range_issue_w) begin
        range_next_node_r <= range_next_node_r + NODE_ID_W'(1);
        range_remaining_r <= range_remaining_r - 16'd1;
        if (range_remaining_r == 16'd1) begin
          range_active_r <= 1'b0;
          range_seed_done_r <= 1'b1;
        end
      end
    end
  end

  assign sched_affected_valid = range_active_r || start_valid_i || (!EXPLICIT_START_ONLY && affected_valid_i);
  assign sched_affected_id    = range_active_r ? range_next_node_r
                                : (start_valid_i ? start_node_id_i : affected_local_id_i);
  assign sched_affected_is_factor = range_active_r ? range_is_factor_r
                                      : (start_valid_i ? start_is_factor_i : 1'b0);
  assign sched_affected_force_fifo = range_active_r || start_valid_i;
  assign start_ready_o        = !range_active_r && sched_affected_ready;

  node_scheduler u_node_scheduler (
    .clk_i(clk)
    ,.rst_n_i(rst_n)
    ,.phase_factor_first_i(phase_factor_first)
    ,.phase_switch_i(phase_switch_pulse)
    ,.clear_i(scheduler_clear_w)
    ,.enable_i(scheduler_enable_w)
    ,.affected_valid_i(sched_affected_valid)
    ,.affected_ready_o(sched_affected_ready)
    ,.affected_local_id_i(sched_affected_id)
    ,.affected_is_factor_i(sched_affected_is_factor)
    ,.affected_force_fifo_i(sched_affected_force_fifo)
    ,.bitmap_wr_valid_i(bitmap_wr_valid_i)
    ,.bitmap_wr_ready_o(bitmap_wr_ready_o)
    ,.bitmap_wr_is_factor_i(bitmap_wr_is_factor_i)
    ,.bitmap_wr_next_i(bitmap_wr_next_i)
    ,.bitmap_wr_chunk_idx_i(bitmap_wr_chunk_idx_i)
    ,.bitmap_wr_data_i(bitmap_wr_data_i)
    ,.bitmap_wr_mask_i(bitmap_wr_mask_i)
    ,.sched_ready_i(sched_ready)
    ,.sched_valid_o(sched_valid)
    ,.sched_node_id_o(sched_node_id)
    ,.sched_is_factor_o(sched_is_factor)
    ,.no_schedulable_nodes_o(no_schedulable_nodes)
    ,.has_any_pending_o(scheduler_has_any_pending)
    ,.pending_q_overflow_o()  // debug only
  );

  // ========================================================================
  // Metadata Scanner
  // ========================================================================
  logic                 ms_cmd_valid;
  logic [NODE_ID_W-1:0] ms_cmd_node_id;
  logic                 ms_cmd_is_factor;
  logic                 ms_cmd_ready;

  logic                 ms_spm_rd_valid;
  logic [SPM_ADDR_W-1:0] ms_spm_rd_addr;
  logic                 ms_spm_rd_ready;

  logic                 ms_adj_valid;
  logic                 ms_adj_ready;
  logic [NODE_ID_W-1:0] ms_adj_neighbor_id;
  logic [X_CORD_W-1:0]  ms_adj_neighbor_x;
  logic [Y_CORD_W-1:0]  ms_adj_neighbor_y;
  logic                 ms_adj_is_local;
  logic                 ms_adj_last;
  logic [ADJ_COUNT_W-1:0] ms_adj_edge_idx;
  logic [DOF_W-1:0]     ms_adj_neighbor_dof;
  logic [ADJ_COUNT_W-1:0] ms_adj_msg_slot;

  logic                 ms_info_valid;
  logic [DOF_W-1:0]     ms_info_dof;
  logic [ADJ_COUNT_W-1:0] ms_info_adj_count;
  logic [SPM_ADDR_W-1:0]  ms_info_state_base;
  logic [STATE_WORDS_W-1:0] ms_info_state_words;
  logic                     ms_info_is_ba_factor;

  // Selected-node context table.  Scheduler pending work stays in compact
  // bitmaps; this table holds nodes that have already been selected and are
  // going through metadata scan, remote fetch registration, or waiting for the
  // compute unit.
  localparam int CTX_DEPTH = 8;
  localparam int CTX_IDX_W = $clog2(CTX_DEPTH);

  logic [CTX_DEPTH-1:0] ctx_valid_r;
  logic [CTX_DEPTH-1:0] ctx_meta_done_r;
  logic [CTX_DEPTH-1:0] ctx_in_compute_r;
  logic [CTX_DEPTH-1:0] ctx_has_remote_r;
  logic [CTX_DEPTH-1:0] ctx_scan_done_r;
  logic [CTX_DEPTH-1:0] ctx_stream_messages_r;
  logic [CTX_DEPTH-1:0][NODE_ID_W-1:0] ctx_node_id_r;
  logic [CTX_DEPTH-1:0] ctx_is_factor_r;
  logic [CTX_DEPTH-1:0] ctx_is_ba_factor_r;
  logic [CTX_DEPTH-1:0][DOF_W-1:0] ctx_dof_r;
  logic [CTX_DEPTH-1:0][ADJ_COUNT_W-1:0] ctx_adj_count_r;
  logic [CTX_DEPTH-1:0][STATE_WORDS_W-1:0] ctx_state_words_r;
  logic [CTX_DEPTH-1:0][SPM_ADDR_W-1:0] ctx_state_base_r;
  logic [CTX_DEPTH-1:0][ADJ_COUNT_W-1:0] ctx_adj_seen_count_r;
  logic [CTX_DEPTH-1:0][ADJ_COUNT_W-1:0] ctx_remote_count_r;
  logic [CTX_DEPTH-1:0][ADJ_COUNT_W-1:0] ctx_remote_base_count_r;
  logic [CTX_DEPTH-1:0][ADJ_COUNT_W-1:0] ctx_local_count_r;
  logic [CTX_DEPTH-1:0][ADJ_COUNT_W-1:0] ctx_local_base_count_r;
  logic [CTX_DEPTH-1:0][MAX_ADJ_COUNT-1:0][NODE_ID_W-1:0] ctx_neighbor_ids_r;
  logic [CTX_DEPTH-1:0][MAX_ADJ_COUNT-1:0][X_CORD_W-1:0] ctx_neighbor_xs_r;
  logic [CTX_DEPTH-1:0][MAX_ADJ_COUNT-1:0][Y_CORD_W-1:0] ctx_neighbor_ys_r;
  logic [CTX_DEPTH-1:0][MAX_ADJ_COUNT-1:0][DOF_W-1:0] ctx_neighbor_dofs_r;
  logic [CTX_DEPTH-1:0][MAX_ADJ_COUNT-1:0][SPM_ADDR_W-1:0] ctx_msg_bases_r;
  logic [CTX_DEPTH-1:0][MAX_ADJ_COUNT-1:0] ctx_is_local_r;

  logic [CTX_IDX_W-1:0] scan_ctx_idx_r;
  logic scan_ctx_valid_r;

  logic [CTX_IDX_W-1:0] free_ctx_idx;
  logic free_ctx_found;
  always_comb begin
    free_ctx_idx = '0;
    free_ctx_found = 1'b0;
    for (int i = 0; i < CTX_DEPTH; i++) begin
      if (!free_ctx_found && !ctx_valid_r[i]) begin
        free_ctx_found = 1'b1;
        free_ctx_idx = CTX_IDX_W'(i);
      end
    end
  end

  wire cmd_slot_can_accept_w = free_ctx_found && !scan_ctx_valid_r;

  logic phase_active_context;
  always_comb begin
    phase_active_context = scan_ctx_valid_r && (ctx_is_factor_r[scan_ctx_idx_r] == phase_factor_first);
    for (int i = 0; i < CTX_DEPTH; i++) begin
      if (ctx_valid_r[i] && (ctx_is_factor_r[i] == phase_factor_first)) begin
        phase_active_context = 1'b1;
      end
    end
  end
  always_ff @(posedge clk) begin
    if (!rst_n) begin
      phase_had_pending_r <= 1'b0;
    end else begin
      if (phase_switch_pulse) begin
        phase_had_pending_r <= 1'b0;
      end else if (scheduler_has_any_pending) begin
        phase_had_pending_r <= 1'b1;
      end
    end
  end

  assign phase_no_schedulable = no_schedulable_nodes && !phase_active_context && phase_had_pending_r;

  metadata_scanner u_metadata_scanner (
    .clk_i(clk)
    ,.rst_n_i(rst_n)
    ,.cmd_valid_i(ms_cmd_valid)
    ,.cmd_node_id_i(ms_cmd_node_id)
    ,.cmd_is_factor_i(ms_cmd_is_factor)
    ,.cmd_ready_o(ms_cmd_ready)
    ,.spm_rd_valid_o(ms_spm_rd_valid)
    ,.spm_rd_addr_o(ms_spm_rd_addr)
    ,.spm_rd_ready_i(ms_spm_rd_ready)
    ,.spm_rd_data_i(spm_rd_data_i)
    ,.adj_valid_o(ms_adj_valid)
    ,.adj_ready_i(ms_adj_ready)
    ,.adj_neighbor_id_o(ms_adj_neighbor_id)
    ,.adj_neighbor_x_o(ms_adj_neighbor_x)
    ,.adj_neighbor_y_o(ms_adj_neighbor_y)
    ,.adj_neighbor_dof_o(ms_adj_neighbor_dof)
    ,.adj_msg_slot_o(ms_adj_msg_slot)
    ,.adj_is_local_o(ms_adj_is_local)
    ,.adj_last_o(ms_adj_last)
    ,.adj_edge_idx_o(ms_adj_edge_idx)
    ,.info_valid_o(ms_info_valid)
    ,.info_dof_o(ms_info_dof)
    ,.info_adj_count_o(ms_info_adj_count)
    ,.info_state_base_o(ms_info_state_base)
    ,.info_state_words_o(ms_info_state_words)
    ,.info_is_ba_factor_o(ms_info_is_ba_factor)
    ,.my_x_i(my_x_i)
    ,.my_y_i(my_y_i)
  );

  assign ms_cmd_valid     = cmd_slot_can_accept_w && (wb_ms_cmd_valid_i ? 1'b1 : sched_valid);
  assign ms_cmd_node_id   = wb_ms_cmd_valid_i ? wb_ms_cmd_node_id_i : sched_node_id;
  assign ms_cmd_is_factor = wb_ms_cmd_valid_i ? wb_ms_cmd_is_factor_i : sched_is_factor;
  assign sched_ready      = cmd_slot_can_accept_w && ms_cmd_ready && ~wb_ms_cmd_valid_i;

  // ========================================================================
  // Local Neighbor State Reader
  // ========================================================================
  // For each local adjacency entry, reads neighbor NodeHeader, extracts
  // state_base/state_words, then reads state words sequentially from SPM.
  //
  // States:
  //   S_PASS      : passing adjacency entries through to fetch subsystem
  //   S_RD_HDR    : read neighbor NodeHeader
  //   S_PARSE_HDR : parse header fields
  //   S_RD_STATE  : read state words and stream to accumulator
  //
  localparam S_PASS     = 3'd0;
  localparam S_RD_HDR   = 3'd1;
  localparam S_PARSE_HDR= 3'd2;
  localparam S_RD_STATE = 3'd3;

  logic [2:0] lr_state_r;
  logic [NODE_ID_W-1:0] lr_neighbor_id_r;
  logic [ADJ_COUNT_W-1:0] lr_edge_idx_r;
  logic [ADJ_COUNT_W-1:0] lr_msg_slot_r;
  logic [DOF_W-1:0]       lr_neighbor_dof_r;
  logic                   lr_adj_last_r;
  logic [CTX_IDX_W-1:0]   lr_ctx_idx_r;
  logic [SPM_ADDR_W-1:0]  lr_state_base_r;
  logic [STATE_WORDS_W-1:0] lr_state_words_r;
  logic [STATE_WORDS_W-1:0] lr_state_cnt_r;
  logic [SPM_ADDR_W-1:0]    lr_spm_rd_addr_r;
  logic                     lr_wait_resp_r;
  logic [BEAT_BITS-1:0]     lr_hdr_data_r;

  // NodeHeader layout (packed in 64-bit beat):
  // [NODE_ID_W-1:0]                    node_id
  // [NODE_ID_W+DOF_W-1:NODE_ID_W]     dof
  // [+: ADJ_COUNT_W]                   adj_count
  // [+: SPM_ADDR_W]                    adj_base
  // [+: SPM_ADDR_W]                    state_base
  // [+: STATE_WORDS_W]                 state_words

  wire [SPM_ADDR_W-1:0] lr_spm_rd_addr_w;
  assign lr_spm_rd_addr_w = lr_spm_rd_addr_r;

  // The SPM read port returns data after the request cycle.  The shared port
  // therefore records which internal user owns the outstanding request, and
  // routes the returned ready/data indication only to that user.
  typedef enum logic [1:0] {
    RD_OWNER_NONE = 2'd0,
    RD_OWNER_MS   = 2'd1,
    RD_OWNER_LR   = 2'd2
  } rd_owner_e;

  rd_owner_e rd_owner_r;
  logic      rd_busy_r;
  logic      rd_drain_r;
  logic [SPM_ADDR_W-1:0] rd_addr_r;

  // Local reader wins over the scanner while it is active; otherwise the
  // scanner can issue its pending metadata/adjacency request.
  logic lr_spm_req;
  logic lr_spm_rd_ready;
  logic rd_take_lr_w;
  logic rd_take_ms_w;
  logic [1:0] local_count_r;
  logic [1:0][FP32_W-1:0] local_data_fifo_r;
  logic [1:0] local_last_fifo_r;
  wire  local_out_can_accept_w = (local_count_r != 2'd2);
  wire  local_push_w = (lr_state_r == S_RD_STATE) && lr_spm_rd_ready;

  assign lr_spm_req = (lr_state_r != S_PASS)
                    && ((lr_state_r != S_RD_STATE) || local_out_can_accept_w);
  assign rd_take_lr_w = !rd_busy_r && !rd_drain_r && lr_spm_req;
  assign rd_take_ms_w = !rd_busy_r && !rd_drain_r && !lr_spm_req && ms_spm_rd_valid;

  assign spm_rd_valid_o = rd_busy_r || rd_take_lr_w || rd_take_ms_w;
  assign spm_rd_addr_o  = rd_busy_r
                            ? rd_addr_r
                            : (rd_take_lr_w ? lr_spm_rd_addr_w : ms_spm_rd_addr);

  assign ms_spm_rd_ready = rd_busy_r && (rd_owner_r == RD_OWNER_MS) && spm_rd_ready_i;
  assign lr_spm_rd_ready = rd_busy_r && (rd_owner_r == RD_OWNER_LR) && spm_rd_ready_i;

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      rd_owner_r <= RD_OWNER_NONE;
      rd_busy_r  <= 1'b0;
      rd_drain_r <= 1'b0;
      rd_addr_r  <= '0;
    end else begin
      if (rd_drain_r) begin
        rd_drain_r <= 1'b0;
      end

      if (rd_busy_r) begin
        if (spm_rd_ready_i) begin
          rd_busy_r  <= 1'b0;
          rd_owner_r <= RD_OWNER_NONE;
          // Existing SPM clients hold request-valid until the response pulse.
          // That can present the same request for one extra arbitration cycle.
          // Hold the shared port idle for one cycle after a response so any
          // extra response pulse cannot be consumed by the next owner.
          rd_drain_r <= 1'b1;
        end
      end else if (!rd_drain_r) begin
        if (lr_spm_req) begin
          rd_busy_r  <= 1'b1;
          rd_owner_r <= RD_OWNER_LR;
          rd_addr_r  <= lr_spm_rd_addr_w;
        end else if (ms_spm_rd_valid) begin
          rd_busy_r  <= 1'b1;
          rd_owner_r <= RD_OWNER_MS;
          rd_addr_r  <= ms_spm_rd_addr;
        end
      end
    end
  end

  // These command-stream signals are used by the scanner gating below.
  // Declare them before first use for Design Compiler's SystemVerilog parser.
  logic [CTX_IDX_W-1:0] cmd_ctx_idx_r;
  logic                 stream_cmd_active_r;
  logic                 scan_stream_allowed_w;

  // adjacency backpressure: scanner stalls when the local reader is busy.
  // Send every adjacency entry to the fetch scoreboard, including local
  // entries.  The scoreboard uses adj_last_i to know that all dependencies for
  // the selected node have been seen; if only remote entries are sent, a node
  // whose final adjacency is local can wait forever with pending count zero.
  assign scan_stream_allowed_w = !stream_cmd_active_r
                              || (scan_ctx_idx_r == cmd_ctx_idx_r);
  assign ms_adj_ready = (lr_state_r == S_PASS)
                     && scan_ctx_valid_r
                     && scan_stream_allowed_w
                     && adj_ready_i;

  function automatic logic [SPM_ADDR_W-1:0] compact_words_for_dof(input logic [DOF_W-1:0] dof);
    case (dof)
      4'd6: compact_words_for_dof = SPM_ADDR_W'(27); // 6 + 6*7/2
      4'd3: compact_words_for_dof = SPM_ADDR_W'(9);  // 3 + 3*4/2
      default: compact_words_for_dof = SPM_ADDR_W'(2); // dim=1 eta + lambda
    endcase
  endfunction

  function automatic logic [SPM_ADDR_W-1:0] msg_slot_offset(
    input logic [ADJ_COUNT_W-1:0] slot,
    input logic [DOF_W-1:0] dof
  );
    logic [SPM_ADDR_W-1:0] slot_w;
    begin
      slot_w = SPM_ADDR_W'(slot);
      case (dof)
        4'd6: msg_slot_offset = (slot_w << 4) + (slot_w << 3)
                              + (slot_w << 1) + slot_w;
        4'd3: msg_slot_offset = (slot_w << 3) + slot_w;
        default: msg_slot_offset = slot_w << 1;
      endcase
    end
  endfunction

  // Adjacency output to fetch subsystem: every entry is sent so the scoreboard
  // sees adj_last_i.  Only remote entries allocate a fetch/staging address.
  assign adj_valid_o       = ms_adj_valid && scan_ctx_valid_r
                           && scan_stream_allowed_w;
  assign adj_neighbor_id_o = ms_adj_neighbor_id;
  assign adj_neighbor_x_o  = ms_adj_neighbor_x;
  assign adj_neighbor_y_o  = ms_adj_neighbor_y;
  assign adj_is_local_o    = ms_adj_is_local;
  assign adj_last_o        = ms_adj_last;
  assign adj_edge_idx_o    = ms_adj_edge_idx;
  assign adj_msg_slot_o    = ms_adj_msg_slot;
  assign adj_neighbor_dof_o = ms_adj_neighbor_dof;
  assign adj_current_node_id_o = scan_ctx_valid_r ? ctx_node_id_r[scan_ctx_idx_r] : '0;
  assign adj_current_is_factor_o = scan_ctx_valid_r ? ctx_is_factor_r[scan_ctx_idx_r] : 1'b0;
  assign adj_current_is_ba_factor_o = scan_ctx_valid_r
                                    && ctx_is_ba_factor_r[scan_ctx_idx_r];

  // =======================================================================
  // Context table updates and writeback adjacency snapshot
  // =======================================================================
  logic [MAX_ADJ_COUNT-1:0][NODE_ID_W-1:0] wb_adj_neighbor_ids_r;
  logic [MAX_ADJ_COUNT-1:0][X_CORD_W-1:0]  wb_adj_neighbor_xs_r;
  logic [MAX_ADJ_COUNT-1:0][Y_CORD_W-1:0]  wb_adj_neighbor_ys_r;
  logic [MAX_ADJ_COUNT-1:0]                wb_adj_is_local_r;
  logic [ADJ_COUNT_W-1:0]                  wb_adj_count_r;

  wire lr_local_base_valid_w = (lr_state_r == S_PARSE_HDR) && ctx_valid_r[lr_ctx_idx_r];
  // A nonlinear BA factor needs its two neighboring variable record bases,
  // not the legacy per-edge compact-message slots.
  wire [SPM_ADDR_W-1:0] lr_local_base_addr_w =
      ctx_is_ba_factor_r[lr_ctx_idx_r]
    ? lr_hdr_data_r[HDR_STATE_BASE_LSB +: SPM_ADDR_W]
      + compact_words_for_dof(lr_neighbor_dof_r)
    : lr_hdr_data_r[HDR_STATE_BASE_LSB +: SPM_ADDR_W]
      + msg_slot_offset(lr_msg_slot_r, lr_neighbor_dof_r);

  logic [CTX_IDX_W-1:0] cmd_pick_idx;
  logic                 cmd_pick_found;
  logic                 cmd_valid_r;
  logic [NODE_ID_W-1:0] cmd_node_id_r;
  logic                 cmd_is_factor_r;
  logic                 cmd_is_ba_factor_r;
  logic [DOF_W-1:0]     cmd_dof_r;
  logic [ADJ_COUNT_W-1:0] cmd_adj_count_r;
  logic [STATE_WORDS_W-1:0] cmd_state_words_r;
  logic [SPM_ADDR_W-1:0] cmd_state_base_r;
  logic [MAX_ADJ_COUNT-1:0][DOF_W-1:0] cmd_neighbor_dofs_r;
  logic [MAX_ADJ_COUNT-1:0][SPM_ADDR_W-1:0] cmd_msg_bases_r;
  logic                 cmd_stream_messages_r;
  logic                 stream_msg_valid_r;
  logic [SPM_ADDR_W-1:0] stream_msg_base_r;
  logic [15:0]          stream_msg_nbeats_r;
  logic [ADJ_COUNT_W-1:0] stream_descriptor_count_r;
  logic                 last_ba_cmd_valid_r;
  logic [NODE_ID_W-1:0] last_ba_cmd_node_id_r;
  logic                 remote_stream_ctx_owned;
  logic                 remote_stream_ctx_active;
  wire                  lr_stream_cmd_start_w;
  wire                  cmd_load_w;
  wire                  cmd_fire_w = cmd_valid_r && cmd_ready_i;

  logic context_any_valid;
  logic remote_message_ctx_found;
  logic [CTX_IDX_W-1:0] remote_message_ctx_idx;
  logic remote_stream_ctx_found;
  logic [CTX_IDX_W-1:0] remote_stream_ctx_idx;
  wire stream_msg_fire_w = stream_msg_valid_r && stream_msg_ready_i;
  wire local_stream_enqueue_w = (lr_state_r == S_PARSE_HDR)
                              && ctx_valid_r[lr_ctx_idx_r]
                              && stream_cmd_active_r
                              && (lr_ctx_idx_r == cmd_ctx_idx_r)
                              && (stream_descriptor_count_r < cmd_adj_count_r)
                              && ctx_stream_messages_r[lr_ctx_idx_r]
                              && ctx_in_compute_r[lr_ctx_idx_r]
                              && !stream_msg_valid_r;

  always_comb begin
    remote_message_ctx_found = 1'b0;
    remote_message_ctx_idx = '0;
    remote_stream_ctx_found = 1'b0;
    remote_stream_ctx_idx = '0;
    for (int i = 0; i < CTX_DEPTH; i++) begin
      if (!remote_message_ctx_found && ctx_valid_r[i]
          && (ctx_node_id_r[i] == remote_message_consumer_node_id_i)) begin
        remote_message_ctx_found = 1'b1;
        remote_message_ctx_idx = CTX_IDX_W'(i);
      end
    end
    remote_stream_ctx_found = remote_message_ctx_found
                            && ctx_stream_messages_r[remote_message_ctx_idx];
    remote_stream_ctx_idx = remote_message_ctx_idx;
    remote_stream_ctx_owned = remote_stream_ctx_found
                            && ctx_in_compute_r[remote_stream_ctx_idx]
                            && stream_cmd_active_r
                            && (remote_stream_ctx_idx == cmd_ctx_idx_r);
    remote_stream_ctx_active = remote_stream_ctx_owned
                             && (stream_descriptor_count_r < cmd_adj_count_r);
  end

  assign remote_message_ready_o = !remote_message_ctx_found
                               || (remote_message_ctx_found
                                   && ctx_meta_done_r[remote_message_ctx_idx]
                                   && !ctx_stream_messages_r[remote_message_ctx_idx])
                               || (remote_stream_ctx_active
                                   && !stream_msg_valid_r
                                   && !local_stream_enqueue_w)
                               || (remote_stream_ctx_owned
                                   && (stream_descriptor_count_r
                                       >= cmd_adj_count_r));
  always_comb begin
    context_any_valid = scan_ctx_valid_r || cmd_valid_r || (lr_state_r != S_PASS) || range_active_r;
    for (int i = 0; i < CTX_DEPTH; i++) begin
      if (ctx_valid_r[i]) context_any_valid = 1'b1;
    end
  end

  assign region_quiescent_w = region_done_r && !context_any_valid && !scheduler_has_any_pending;
  assign region_quiescent_o = region_quiescent_w;

  always_comb begin
    cmd_pick_idx = '0;
    cmd_pick_found = 1'b0;
    for (int i = 0; i < CTX_DEPTH; i++) begin
      logic ready_w;
      ready_w = ctx_valid_r[i] && ctx_meta_done_r[i] && !ctx_in_compute_r[i]
             && (ctx_stream_messages_r[i]
                 || (ctx_scan_done_r[i]
                     && (ctx_local_base_count_r[i] == ctx_local_count_r[i])
                     && (!ctx_has_remote_r[i]
                         || ((ctx_remote_base_count_r[i] == ctx_remote_count_r[i])
                             && node_ready_i[ctx_node_id_r[i]]))));
      if (!cmd_pick_found && ready_w) begin
        cmd_pick_found = 1'b1;
        cmd_pick_idx = CTX_IDX_W'(i);
      end
    end
    // Preserve the default lowest-slot policy unless the complementary
    // directed BA node is already ready. This improves retained-front-end
    // hits without waiting for metadata or remote fetch completion.
    for (int i = 0; i < CTX_DEPTH; i++) begin
      logic ready_w;
      ready_w = ctx_valid_r[i] && ctx_meta_done_r[i] && !ctx_in_compute_r[i]
             && (ctx_stream_messages_r[i]
                 || (ctx_scan_done_r[i]
                     && (ctx_local_base_count_r[i] == ctx_local_count_r[i])
                     && (!ctx_has_remote_r[i]
                         || ((ctx_remote_base_count_r[i] == ctx_remote_count_r[i])
                             && node_ready_i[ctx_node_id_r[i]]))));
      if (last_ba_cmd_valid_r && ready_w && ctx_is_ba_factor_r[i]
          && (ctx_node_id_r[i] == (last_ba_cmd_node_id_r ^ NODE_ID_W'(1)))) begin
        cmd_pick_found = 1'b1;
        cmd_pick_idx = CTX_IDX_W'(i);
      end
    end
    // A streaming context can encounter a local message while an older
    // command owns the compute slot. Prefer that blocked context once the
    // slot becomes free so its descriptor cannot deadlock behind S_PARSE_HDR.
    if ((lr_state_r == S_PARSE_HDR) && ctx_valid_r[lr_ctx_idx_r]
        && ctx_meta_done_r[lr_ctx_idx_r]
        && ctx_stream_messages_r[lr_ctx_idx_r]
        && !ctx_in_compute_r[lr_ctx_idx_r]) begin
      cmd_pick_found = 1'b1;
      cmd_pick_idx = lr_ctx_idx_r;
    end
  end

  assign lr_stream_cmd_start_w = (lr_state_r == S_PARSE_HDR)
                               && cmd_pick_found
                               && (cmd_pick_idx == lr_ctx_idx_r)
                               && ctx_stream_messages_r[lr_ctx_idx_r]
                               && !ctx_in_compute_r[lr_ctx_idx_r];
  // A streaming command continues to use cmd_ctx_idx_r/cmd_adj_count_r after
  // its command handshake. Keep those registers owned until writeback.
  assign cmd_load_w = !cmd_valid_r && !stream_cmd_active_r && cmd_pick_found
                    && ((lr_state_r == S_PASS) || lr_stream_cmd_start_w);

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      ctx_valid_r <= '0;
      ctx_meta_done_r <= '0;
      ctx_in_compute_r <= '0;
      ctx_has_remote_r <= '0;
      ctx_scan_done_r <= '0;
      ctx_stream_messages_r <= '0;
      ctx_is_ba_factor_r <= '0;
      scan_ctx_valid_r <= 1'b0;
      scan_ctx_idx_r <= '0;
      wb_adj_count_r <= '0;
      wb_adj_is_local_r <= '0;
      cmd_valid_r <= 1'b0;
      cmd_ctx_idx_r <= '0;
      cmd_node_id_r <= '0;
      cmd_is_factor_r <= 1'b0;
      cmd_is_ba_factor_r <= 1'b0;
      cmd_dof_r <= '0;
      cmd_adj_count_r <= '0;
      cmd_state_words_r <= '0;
      cmd_state_base_r <= '0;
      cmd_neighbor_dofs_r <= '0;
      cmd_msg_bases_r <= '0;
      cmd_stream_messages_r <= 1'b0;
      stream_msg_valid_r <= 1'b0;
      stream_msg_base_r <= '0;
      stream_msg_nbeats_r <= '0;
      stream_cmd_active_r <= 1'b0;
      stream_descriptor_count_r <= '0;
      last_ba_cmd_valid_r <= 1'b0;
      last_ba_cmd_node_id_r <= '0;
    end else begin
      if (region_clear_i) begin
        last_ba_cmd_valid_r <= 1'b0;
      end else if (cmd_fire_w) begin
        last_ba_cmd_valid_r <= cmd_is_ba_factor_r;
        last_ba_cmd_node_id_r <= cmd_node_id_r;
      end

      if (cmd_fire_w) begin
        cmd_valid_r <= 1'b0;
      end

      if (stream_msg_fire_w) begin
        stream_msg_valid_r <= 1'b0;
        stream_descriptor_count_r <= stream_descriptor_count_r + 1'b1;
      end
      if (remote_message_valid_i && remote_message_ready_o && remote_stream_ctx_active) begin
        stream_msg_valid_r <= 1'b1;
        stream_msg_base_r <= remote_message_base_addr_i;
        stream_msg_nbeats_r <= (compact_words_for_dof(ctx_dof_r[remote_stream_ctx_idx])
                              + 16'd15) >> 4;
      end else if (local_stream_enqueue_w) begin
        stream_msg_valid_r <= 1'b1;
        stream_msg_base_r <= lr_local_base_addr_w;
        stream_msg_nbeats_r <= (compact_words_for_dof(ctx_dof_r[lr_ctx_idx_r])
                              + 16'd15) >> 4;
      end

      if (ms_cmd_valid && ms_cmd_ready) begin
        ctx_valid_r[free_ctx_idx] <= 1'b1;
        ctx_meta_done_r[free_ctx_idx] <= 1'b0;
        ctx_in_compute_r[free_ctx_idx] <= 1'b0;
        ctx_has_remote_r[free_ctx_idx] <= 1'b0;
        ctx_scan_done_r[free_ctx_idx] <= 1'b0;
        ctx_stream_messages_r[free_ctx_idx] <= 1'b0;
        ctx_node_id_r[free_ctx_idx] <= ms_cmd_node_id;
        ctx_is_factor_r[free_ctx_idx] <= ms_cmd_is_factor;
        ctx_is_ba_factor_r[free_ctx_idx] <= 1'b0;
        ctx_adj_seen_count_r[free_ctx_idx] <= '0;
        ctx_remote_count_r[free_ctx_idx] <= '0;
        ctx_remote_base_count_r[free_ctx_idx] <= '0;
        ctx_local_count_r[free_ctx_idx] <= '0;
        ctx_local_base_count_r[free_ctx_idx] <= '0;
        ctx_msg_bases_r[free_ctx_idx] <= '0;
        ctx_is_local_r[free_ctx_idx] <= '0;
        scan_ctx_idx_r <= free_ctx_idx;
        scan_ctx_valid_r <= 1'b1;
      end

      if (ms_info_valid && scan_ctx_valid_r) begin
        ctx_meta_done_r[scan_ctx_idx_r] <= 1'b1;
        ctx_dof_r[scan_ctx_idx_r] <= ms_info_dof;
        ctx_adj_count_r[scan_ctx_idx_r] <= ms_info_adj_count;
        ctx_state_base_r[scan_ctx_idx_r] <= ms_info_state_base;
        ctx_state_words_r[scan_ctx_idx_r] <= ms_info_state_words;
        ctx_is_ba_factor_r[scan_ctx_idx_r] <= ms_info_is_ba_factor;
        ctx_stream_messages_r[scan_ctx_idx_r] <= !ctx_is_factor_r[scan_ctx_idx_r]
                                                 && (ms_info_adj_count > ADJ_COUNT_W'(MAX_ADJ_COUNT));
        if (ms_info_adj_count == '0) begin
          ctx_scan_done_r[scan_ctx_idx_r] <= 1'b1;
          scan_ctx_valid_r <= 1'b0;
        end
      end

      if (ms_adj_valid && ms_adj_ready && scan_ctx_valid_r) begin
        if (!ctx_stream_messages_r[scan_ctx_idx_r]) begin
          ctx_neighbor_ids_r[scan_ctx_idx_r][ms_adj_edge_idx] <= ms_adj_neighbor_id;
          ctx_neighbor_xs_r[scan_ctx_idx_r][ms_adj_edge_idx]  <= ms_adj_neighbor_x;
          ctx_neighbor_ys_r[scan_ctx_idx_r][ms_adj_edge_idx]  <= ms_adj_neighbor_y;
          ctx_neighbor_dofs_r[scan_ctx_idx_r][ms_adj_edge_idx] <= ms_adj_neighbor_dof;
          ctx_is_local_r[scan_ctx_idx_r][ms_adj_edge_idx] <= ms_adj_is_local;
        end
        ctx_adj_seen_count_r[scan_ctx_idx_r] <= ADJ_COUNT_W'(ms_adj_edge_idx + 1);
        if (!ms_adj_is_local) begin
          ctx_has_remote_r[scan_ctx_idx_r] <= 1'b1;
          ctx_remote_count_r[scan_ctx_idx_r] <= ctx_remote_count_r[scan_ctx_idx_r] + 1'b1;
        end
        if (ms_adj_is_local) begin
          ctx_local_count_r[scan_ctx_idx_r] <= ctx_local_count_r[scan_ctx_idx_r] + 1'b1;
        end
        if (ms_adj_last) begin
          ctx_scan_done_r[scan_ctx_idx_r] <= 1'b1;
          scan_ctx_valid_r <= 1'b0;
        end
      end

      if (cmd_load_w) begin
        ctx_in_compute_r[cmd_pick_idx] <= 1'b1;
        wb_adj_count_r <= ctx_adj_count_r[cmd_pick_idx];
        wb_adj_neighbor_ids_r <= ctx_neighbor_ids_r[cmd_pick_idx];
        wb_adj_neighbor_xs_r <= ctx_neighbor_xs_r[cmd_pick_idx];
        wb_adj_neighbor_ys_r <= ctx_neighbor_ys_r[cmd_pick_idx];
        wb_adj_is_local_r <= ctx_is_local_r[cmd_pick_idx];
        cmd_valid_r <= 1'b1;
        cmd_ctx_idx_r <= cmd_pick_idx;
        cmd_node_id_r <= ctx_node_id_r[cmd_pick_idx];
        cmd_is_factor_r <= ctx_is_factor_r[cmd_pick_idx];
        cmd_is_ba_factor_r <= ctx_is_ba_factor_r[cmd_pick_idx];
        cmd_dof_r <= ctx_dof_r[cmd_pick_idx];
        cmd_adj_count_r <= ctx_adj_count_r[cmd_pick_idx];
        cmd_state_words_r <= ctx_state_words_r[cmd_pick_idx];
        cmd_state_base_r <= ctx_state_base_r[cmd_pick_idx];
        cmd_neighbor_dofs_r <= ctx_neighbor_dofs_r[cmd_pick_idx];
        cmd_msg_bases_r <= ctx_msg_bases_r[cmd_pick_idx];
        cmd_stream_messages_r <= ctx_stream_messages_r[cmd_pick_idx];
      end

      if (cmd_fire_w && cmd_stream_messages_r) begin
        stream_cmd_active_r <= 1'b1;
        stream_descriptor_count_r <= '0;
      end

      if (reset_valid_i) begin
        if (stream_cmd_active_r && (reset_node_id_i == cmd_node_id_r))
          stream_cmd_active_r <= 1'b0;
        for (int i = 0; i < CTX_DEPTH; i++) begin
          if (ctx_valid_r[i] && ctx_node_id_r[i] == reset_node_id_i) begin
            ctx_valid_r[i] <= 1'b0;
            ctx_meta_done_r[i] <= 1'b0;
            ctx_in_compute_r[i] <= 1'b0;
            ctx_has_remote_r[i] <= 1'b0;
            ctx_scan_done_r[i] <= 1'b0;
            ctx_stream_messages_r[i] <= 1'b0;
            ctx_local_count_r[i] <= '0;
            ctx_local_base_count_r[i] <= '0;
            if (cmd_valid_r && (cmd_ctx_idx_r == CTX_IDX_W'(i))) begin
              cmd_valid_r <= 1'b0;
            end
          end
        end
      end

      if (wb_done_i) begin
        wb_adj_count_r <= '0;
      end

      if (remote_base_valid_i) begin
        for (int i = 0; i < CTX_DEPTH; i++) begin
          if (ctx_valid_r[i] && ctx_node_id_r[i] == remote_base_consumer_node_id_i) begin
            if (!ctx_stream_messages_r[i]) begin
              ctx_msg_bases_r[i][remote_base_edge_idx_i] <= remote_base_addr_i;
              ctx_remote_base_count_r[i] <= ctx_remote_base_count_r[i] + 1'b1;
            end
          end
        end
      end

      // A context slot can be recycled after its command has completed while
      // the local-reader response from the previous owner is still retiring.
      // Accept a local base only while the current context has an unmatched
      // local adjacency; otherwise that stale response would make its base
      // count exceed the recorded local-neighbor count and block command issue.
      if (lr_local_base_valid_w && !ctx_stream_messages_r[lr_ctx_idx_r]
          && (ctx_local_base_count_r[lr_ctx_idx_r] < ctx_local_count_r[lr_ctx_idx_r])) begin
        ctx_msg_bases_r[lr_ctx_idx_r][lr_edge_idx_r] <= lr_local_base_addr_w;
        ctx_local_base_count_r[lr_ctx_idx_r] <= ctx_local_base_count_r[lr_ctx_idx_r] + 1'b1;
      end
    end
  end

  assign wb_adj_count_o         = wb_adj_count_r;
  assign wb_adj_neighbor_ids_o  = wb_adj_neighbor_ids_r;
  assign wb_adj_neighbor_xs_o   = wb_adj_neighbor_xs_r;
  assign wb_adj_neighbor_ys_o   = wb_adj_neighbor_ys_r;
  assign wb_adj_is_local_o      = wb_adj_is_local_r;

  // Local reader FSM
  always_ff @(posedge clk) begin
    if (!rst_n) begin
      lr_state_r <= S_PASS;
      lr_neighbor_id_r <= '0;
      lr_edge_idx_r <= '0;
      lr_msg_slot_r <= '0;
      lr_neighbor_dof_r <= '0;
      lr_adj_last_r <= 1'b0;
      lr_ctx_idx_r <= '0;
      lr_state_base_r <= '0;
      lr_state_words_r <= '0;
      lr_state_cnt_r <= '0;
      lr_spm_rd_addr_r <= '0;
      lr_wait_resp_r <= 1'b0;
      lr_hdr_data_r <= '0;
      local_count_r <= '0;
      local_data_fifo_r <= '0;
      local_last_fifo_r <= '0;
    end else begin
      case ({local_push_w, (local_count_r != 0) && local_ready_i})
        2'b01: begin
          if (local_count_r == 2'd2) begin
            local_data_fifo_r[0] <= local_data_fifo_r[1];
            local_last_fifo_r[0] <= local_last_fifo_r[1];
          end
          local_count_r <= local_count_r - 1'b1;
        end

        2'b10: begin
          if (local_count_r == 2'd0) begin
            local_data_fifo_r[0] <= spm_rd_data_i[FP32_W-1:0];
            local_last_fifo_r[0] <= (lr_state_cnt_r + 1 == lr_state_words_r);
          end else begin
            local_data_fifo_r[1] <= spm_rd_data_i[FP32_W-1:0];
            local_last_fifo_r[1] <= (lr_state_cnt_r + 1 == lr_state_words_r);
          end
          local_count_r <= local_count_r + 1'b1;
        end

        2'b11: begin
          if (local_count_r == 2'd1) begin
            local_data_fifo_r[0] <= spm_rd_data_i[FP32_W-1:0];
            local_last_fifo_r[0] <= (lr_state_cnt_r + 1 == lr_state_words_r);
          end else begin
            local_data_fifo_r[0] <= local_data_fifo_r[1];
            local_last_fifo_r[0] <= local_last_fifo_r[1];
            local_data_fifo_r[1] <= spm_rd_data_i[FP32_W-1:0];
            local_last_fifo_r[1] <= (lr_state_cnt_r + 1 == lr_state_words_r);
          end
        end

        default: begin
        end
      endcase

      if (local_count_r == 2'd1 && local_ready_i && !local_push_w) begin
        local_data_fifo_r[0] <= '0;
        local_last_fifo_r[0] <= 1'b0;
      end

      case (lr_state_r)
        S_PASS: begin
          if (wb_lr_valid_i) begin
            lr_neighbor_id_r <= wb_lr_neighbor_id_i;
            lr_state_base_r  <= wb_lr_state_base_i;
            lr_state_words_r <= wb_lr_state_words_i;
            lr_state_cnt_r   <= '0;
            lr_spm_rd_addr_r <= wb_lr_state_base_i;
            lr_state_r       <= (wb_lr_state_words_i == 0) ? S_PASS : S_RD_STATE;
          end else if (ms_adj_valid && ms_adj_ready && ms_adj_is_local) begin
            lr_neighbor_id_r <= ms_adj_neighbor_id;
            lr_edge_idx_r    <= ms_adj_edge_idx;
            lr_msg_slot_r    <= ms_adj_msg_slot;
            lr_neighbor_dof_r <= ms_adj_neighbor_dof;
            lr_adj_last_r    <= ms_adj_last;
            lr_ctx_idx_r     <= scan_ctx_idx_r;
            lr_wait_resp_r  <= 1'b1;
            lr_spm_rd_addr_r <= (SPM_ADDR_W'(ms_adj_neighbor_id) << 1);
            lr_state_r       <= S_RD_HDR;
          end
        end

        S_RD_HDR: begin
          if (lr_wait_resp_r) begin
            lr_wait_resp_r <= 1'b0;
          end else if (lr_spm_rd_ready) begin
            lr_hdr_data_r <= spm_rd_data_i;
            lr_state_r <= S_PARSE_HDR;
          end
        end

        S_PARSE_HDR: begin
          lr_state_base_r  <= lr_hdr_data_r[HDR_STATE_BASE_LSB +: SPM_ADDR_W];
          lr_state_words_r <= lr_hdr_data_r[HDR_STATE_WORDS_LSB +: STATE_WORDS_W];
          lr_state_cnt_r   <= '0;
          lr_spm_rd_addr_r <= lr_hdr_data_r[HDR_STATE_BASE_LSB +: SPM_ADDR_W];
          if (ctx_stream_messages_r[lr_ctx_idx_r]) begin
            if (!ctx_valid_r[lr_ctx_idx_r]) begin
              lr_state_r <= S_PASS;
            end else if (ctx_in_compute_r[lr_ctx_idx_r]
                         && stream_cmd_active_r
                         && (lr_ctx_idx_r == cmd_ctx_idx_r)
                         && !stream_msg_valid_r) begin
              lr_state_r <= S_PASS;
            end
          end else if (!READ_LOCAL_STATE_STREAM ||
              (lr_hdr_data_r[HDR_STATE_WORDS_LSB +: STATE_WORDS_W] == 0)) begin
            lr_state_r <= S_PASS;
          end else begin
            lr_state_r <= S_RD_STATE;
          end
        end

        S_RD_STATE: begin
          if (lr_spm_rd_ready) begin
            if (lr_state_cnt_r + 1 == lr_state_words_r) begin
              lr_state_cnt_r <= '0;
              lr_state_r <= S_PASS;
            end else begin
              lr_state_cnt_r <= lr_state_cnt_r + 1;
              lr_spm_rd_addr_r <= lr_spm_rd_addr_r + SPM_ADDR_W'(1);
            end
          end
        end

        default: lr_state_r <= S_PASS;
      endcase
    end
  end

  // Local state output to accumulator
  // Register the SPM response before exposing it to the accumulator.  This
  // removes the direct spm_rd_ready_i/spm_rd_data_i to local_*_o path and keeps
  // payload stable while local_valid_o is asserted.
  assign local_valid_o = (local_count_r != 0);
  assign local_data_o  = local_data_fifo_r[0];
  assign local_last_o  = local_last_fifo_r[0];

  // ========================================================================
  // Command issue to compute subsystem
  // ========================================================================
  assign cmd_valid_o       = cmd_valid_r;
  assign cmd_node_id_o     = cmd_node_id_r;
  assign cmd_is_factor_o   = cmd_is_factor_r;
  assign cmd_is_ba_factor_o = cmd_is_ba_factor_r;
  assign cmd_dof_o         = cmd_dof_r;
  assign cmd_adj_count_o   = cmd_adj_count_r;
  assign cmd_state_words_o = cmd_state_words_r;
  assign cmd_state_base_o  = cmd_state_base_r;
  assign cmd_neighbor_dofs_o = cmd_neighbor_dofs_r;
  assign cmd_msg_bases_o     = cmd_msg_bases_r;
  assign cmd_stream_messages_o = cmd_stream_messages_r;
  assign stream_msg_valid_o = stream_msg_valid_r;
  assign stream_msg_base_o = stream_msg_base_r;
  assign stream_msg_nbeats_o = stream_msg_nbeats_r;

endmodule
