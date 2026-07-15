// node_scheduler
// Scheduler for autonomous GBP PE execution.
//
// The scheduler keeps compact valid/computed/in-fifo bit tables for local
// variable and factor nodes.  A small round-robin scanner checks one node per
// cycle in the active phase.  When a valid node has not been computed in the
// active phase and is not already queued, the node is pushed into a ready FIFO.
// The compute/control pipeline then consumes nodes from the explicit FIFO first
// and the ready FIFO second.

module node_scheduler #(
    parameter int NUM_NODES = gbp_pkg::NUM_NODES_PER_PE,
    parameter int NODE_ID_W = gbp_pkg::NODE_ID_W,
    parameter int LOCAL_VAR_CAP = gbp_pkg::LOCAL_VAR_CAP,
    parameter int LOCAL_FAC_CAP = gbp_pkg::LOCAL_FAC_CAP,
    parameter int VAR_NODE_BASE = gbp_pkg::VAR_NODE_BASE,
    parameter int FAC_NODE_BASE = gbp_pkg::FAC_NODE_BASE,
    parameter int PENDING_Q_DEPTH = 16,
    // Kept for interface compatibility.  The implementation checks one node
    // per cycle regardless of this value.
    parameter int SCHED_SCAN_COUNT = 1
)(
    input  logic clk_i,
    input  logic rst_n_i,

    input  logic phase_factor_first_i,
    input  logic phase_switch_i,
    input  logic clear_i,
    input  logic enable_i,

    input  logic                 affected_valid_i,
    output logic                 affected_ready_o,
    input  logic [NODE_ID_W-1:0] affected_local_id_i,
    input  logic                 affected_is_factor_i,
    input  logic                 affected_force_fifo_i,

    input  logic                 bitmap_wr_valid_i,
    output logic                 bitmap_wr_ready_o,
    input  logic                 bitmap_wr_is_factor_i,
    input  logic                 bitmap_wr_next_i,
    input  logic [7:0]           bitmap_wr_chunk_idx_i,
    input  logic [63:0]          bitmap_wr_data_i,
    input  logic [63:0]          bitmap_wr_mask_i,

    input  logic sched_ready_i,
    output logic sched_valid_o,
    output logic [NODE_ID_W-1:0] sched_node_id_o,
    output logic sched_is_factor_o,
    output logic no_schedulable_nodes_o,
    output logic has_any_pending_o,

    output logic pending_q_overflow_o
);

  localparam int VAR_IDX_W = (LOCAL_VAR_CAP <= 1) ? 1 : $clog2(LOCAL_VAR_CAP);
  localparam int FAC_IDX_W = (LOCAL_FAC_CAP <= 1) ? 1 : $clog2(LOCAL_FAC_CAP);
  localparam int FIFO_DEPTH_SAFE = (PENDING_Q_DEPTH < 1) ? 1 : PENDING_Q_DEPTH;
  localparam int FIFO_IDX_W = (FIFO_DEPTH_SAFE <= 1) ? 1 : $clog2(FIFO_DEPTH_SAFE);
  localparam int FIFO_COUNT_W = $clog2(FIFO_DEPTH_SAFE + 1);
  localparam int VAR_SCAN_COUNT_W = $clog2(LOCAL_VAR_CAP + 1);
  localparam int FAC_SCAN_COUNT_W = $clog2(LOCAL_FAC_CAP + 1);

  logic [LOCAL_VAR_CAP-1:0] var_valid_r;
  logic [LOCAL_VAR_CAP-1:0] var_computed_epoch_r;
  logic [LOCAL_VAR_CAP-1:0] var_in_fifo_r;
  logic [LOCAL_FAC_CAP-1:0] fac_valid_r;
  logic [LOCAL_FAC_CAP-1:0] fac_computed_epoch_r;
  logic [LOCAL_FAC_CAP-1:0] fac_in_fifo_r;
  logic var_epoch_r;
  logic fac_epoch_r;
  logic [VAR_IDX_W-1:0] var_scan_idx_r;
  logic [FAC_IDX_W-1:0] fac_scan_idx_r;
  logic [VAR_SCAN_COUNT_W-1:0] var_scan_count_r;
  logic [FAC_SCAN_COUNT_W-1:0] fac_scan_count_r;
  logic [VAR_SCAN_COUNT_W-1:0] var_valid_count_r;
  logic [FAC_SCAN_COUNT_W-1:0] fac_valid_count_r;

  logic [FIFO_DEPTH_SAFE-1:0][NODE_ID_W-1:0] explicit_node_id_r;
  logic [FIFO_DEPTH_SAFE-1:0] explicit_is_factor_r;
  logic [FIFO_IDX_W-1:0] explicit_head_r, explicit_tail_r;
  logic [FIFO_COUNT_W-1:0] explicit_count_r;

  logic [FIFO_DEPTH_SAFE-1:0][NODE_ID_W-1:0] ready_node_id_r;
  logic [FIFO_DEPTH_SAFE-1:0] ready_is_factor_r;
  logic [FIFO_IDX_W-1:0] ready_head_r, ready_tail_r;
  logic [FIFO_COUNT_W-1:0] ready_count_r;

  logic phase_switch_r;
  wire phase_switch_edge_w = phase_switch_i && !phase_switch_r;

  wire explicit_empty_w = (explicit_count_r == '0);
  wire explicit_full_w  = (explicit_count_r == FIFO_COUNT_W'(FIFO_DEPTH_SAFE));
  wire ready_empty_w = (ready_count_r == '0);
  wire ready_full_w  = (ready_count_r == FIFO_COUNT_W'(FIFO_DEPTH_SAFE));

  wire [FIFO_IDX_W-1:0] explicit_head_next_w =
      (explicit_head_r == FIFO_IDX_W'(FIFO_DEPTH_SAFE - 1)) ? '0 : (explicit_head_r + 1'b1);
  wire [FIFO_IDX_W-1:0] explicit_tail_next_w =
      (explicit_tail_r == FIFO_IDX_W'(FIFO_DEPTH_SAFE - 1)) ? '0 : (explicit_tail_r + 1'b1);
  wire [FIFO_IDX_W-1:0] ready_head_next_w =
      (ready_head_r == FIFO_IDX_W'(FIFO_DEPTH_SAFE - 1)) ? '0 : (ready_head_r + 1'b1);
  wire [FIFO_IDX_W-1:0] ready_tail_next_w =
      (ready_tail_r == FIFO_IDX_W'(FIFO_DEPTH_SAFE - 1)) ? '0 : (ready_tail_r + 1'b1);

  wire affected_is_var_range_w = (affected_local_id_i >= NODE_ID_W'(VAR_NODE_BASE))
                              && (affected_local_id_i <  NODE_ID_W'(FAC_NODE_BASE));
  wire affected_is_fac_range_w = (affected_local_id_i >= NODE_ID_W'(FAC_NODE_BASE));
  wire [VAR_IDX_W-1:0] affected_var_idx_w = VAR_IDX_W'(affected_local_id_i - NODE_ID_W'(VAR_NODE_BASE));
  wire [FAC_IDX_W-1:0] affected_fac_idx_w = FAC_IDX_W'(affected_local_id_i - NODE_ID_W'(FAC_NODE_BASE));

  wire selected_from_explicit_w = !explicit_empty_w;
  wire selected_from_ready_w = explicit_empty_w && !ready_empty_w;
  wire selected_found_w = selected_from_explicit_w || selected_from_ready_w;
  wire selected_is_factor_w = selected_from_explicit_w ? explicit_is_factor_r[explicit_head_r]
                                                       : ready_is_factor_r[ready_head_r];
  wire [NODE_ID_W-1:0] selected_node_w = selected_from_explicit_w ? explicit_node_id_r[explicit_head_r]
                                                                  : ready_node_id_r[ready_head_r];
  wire accept_w = sched_valid_o && sched_ready_i;
  wire pop_explicit_w = accept_w && selected_from_explicit_w;
  wire pop_ready_w = accept_w && !selected_from_explicit_w && selected_from_ready_w;

  logic seed_active_r;
  logic seed_is_factor_r;
  logic seed_next_r;
  logic [7:0] seed_chunk_idx_r;
  logic [63:0] seed_data_r;
  logic [63:0] seed_mask_r;
  logic [5:0] seed_bit_idx_r;

  assign affected_ready_o = !explicit_full_w;
  assign bitmap_wr_ready_o = !seed_active_r;

  wire scan_var_w = enable_i && !phase_factor_first_i && !ready_full_w && !seed_active_r;
  wire scan_fac_w = enable_i &&  phase_factor_first_i && !ready_full_w && !seed_active_r;
  wire var_scan_candidate_w = scan_var_w
                            && var_valid_r[var_scan_idx_r]
                            && (var_computed_epoch_r[var_scan_idx_r] != var_epoch_r)
                            && !var_in_fifo_r[var_scan_idx_r];
  wire fac_scan_candidate_w = scan_fac_w
                            && fac_valid_r[fac_scan_idx_r]
                            && (fac_computed_epoch_r[fac_scan_idx_r] != fac_epoch_r)
                            && !fac_in_fifo_r[fac_scan_idx_r];
  wire scan_push_w = var_scan_candidate_w || fac_scan_candidate_w;

  wire var_scan_done_w = (var_scan_count_r >= VAR_SCAN_COUNT_W'(LOCAL_VAR_CAP));
  wire fac_scan_done_w = (fac_scan_count_r >= FAC_SCAN_COUNT_W'(LOCAL_FAC_CAP));

  assign sched_valid_o = enable_i && selected_found_w;
  assign sched_node_id_o = selected_node_w;
  assign sched_is_factor_o = selected_is_factor_w;
  assign no_schedulable_nodes_o = !selected_found_w
                               && (phase_factor_first_i
                                   ? ((fac_valid_count_r == '0) || fac_scan_done_w)
                                   : ((var_valid_count_r == '0) || var_scan_done_w));
  assign has_any_pending_o = seed_active_r
                          || (enable_i && (selected_found_w || scan_push_w
                          || (phase_factor_first_i
                              ? ((fac_valid_count_r != '0) && !fac_scan_done_w)
                              : ((var_valid_count_r != '0) && !var_scan_done_w))));

  always_ff @(posedge clk_i) begin
    if (!rst_n_i) begin
      var_valid_r <= '0;
      var_computed_epoch_r <= '0;
      var_in_fifo_r <= '0;
      fac_valid_r <= '0;
      fac_computed_epoch_r <= '0;
      fac_in_fifo_r <= '0;
      var_epoch_r <= 1'b1;
      fac_epoch_r <= 1'b1;
      var_scan_idx_r <= '0;
      fac_scan_idx_r <= '0;
      var_scan_count_r <= '0;
      fac_scan_count_r <= '0;
      var_valid_count_r <= '0;
      fac_valid_count_r <= '0;
      explicit_node_id_r <= '0;
      explicit_is_factor_r <= '0;
      explicit_head_r <= '0;
      explicit_tail_r <= '0;
      explicit_count_r <= '0;
      ready_node_id_r <= '0;
      ready_is_factor_r <= '0;
      ready_head_r <= '0;
      ready_tail_r <= '0;
      ready_count_r <= '0;
      phase_switch_r <= 1'b0;
      seed_active_r <= 1'b0;
      seed_is_factor_r <= 1'b0;
      seed_next_r <= 1'b0;
      seed_chunk_idx_r <= '0;
      seed_data_r <= '0;
      seed_mask_r <= '0;
      seed_bit_idx_r <= '0;
      pending_q_overflow_o <= 1'b0;
    end else if (clear_i) begin
      var_valid_r <= '0;
      var_computed_epoch_r <= '0;
      var_in_fifo_r <= '0;
      fac_valid_r <= '0;
      fac_computed_epoch_r <= '0;
      fac_in_fifo_r <= '0;
      var_scan_idx_r <= '0;
      fac_scan_idx_r <= '0;
      var_scan_count_r <= '0;
      fac_scan_count_r <= '0;
      var_valid_count_r <= '0;
      fac_valid_count_r <= '0;
      explicit_head_r <= '0;
      explicit_tail_r <= '0;
      explicit_count_r <= '0;
      ready_head_r <= '0;
      ready_tail_r <= '0;
      ready_count_r <= '0;
      seed_active_r <= 1'b0;
      seed_is_factor_r <= 1'b0;
      seed_next_r <= 1'b0;
      seed_chunk_idx_r <= '0;
      seed_data_r <= '0;
      seed_mask_r <= '0;
      seed_bit_idx_r <= '0;
    end else begin
      logic [FIFO_COUNT_W-1:0] explicit_count_next;
      logic [FIFO_COUNT_W-1:0] ready_count_next;
      logic ready_push;
      logic [NODE_ID_W-1:0] ready_push_node;
      logic ready_push_is_factor;

      explicit_count_next = explicit_count_r;
      ready_count_next = ready_count_r;
      ready_push = 1'b0;
      ready_push_node = '0;
      ready_push_is_factor = 1'b0;
      phase_switch_r <= phase_switch_i;

      if (phase_switch_edge_w) begin
        if (phase_factor_first_i) begin
          var_epoch_r <= ~var_epoch_r;
          var_scan_idx_r <= '0;
          var_scan_count_r <= '0;
          var_in_fifo_r <= '0;
          ready_head_r <= '0;
          ready_tail_r <= '0;
          ready_count_next = '0;
        end else begin
          fac_epoch_r <= ~fac_epoch_r;
          fac_scan_idx_r <= '0;
          fac_scan_count_r <= '0;
          fac_in_fifo_r <= '0;
          ready_head_r <= '0;
          ready_tail_r <= '0;
          ready_count_next = '0;
        end
      end

      if (pop_explicit_w) begin
        explicit_head_r <= explicit_head_next_w;
        explicit_count_next = explicit_count_next - 1'b1;
      end
      if (pop_ready_w) begin
        ready_head_r <= ready_head_next_w;
        ready_count_next = ready_count_next - 1'b1;
        if (selected_is_factor_w) begin
          fac_computed_epoch_r[FAC_IDX_W'(selected_node_w - NODE_ID_W'(FAC_NODE_BASE))] <= fac_epoch_r;
          fac_in_fifo_r[FAC_IDX_W'(selected_node_w - NODE_ID_W'(FAC_NODE_BASE))] <= 1'b0;
        end else begin
          var_computed_epoch_r[VAR_IDX_W'(selected_node_w - NODE_ID_W'(VAR_NODE_BASE))] <= var_epoch_r;
          var_in_fifo_r[VAR_IDX_W'(selected_node_w - NODE_ID_W'(VAR_NODE_BASE))] <= 1'b0;
        end
      end

      if (affected_valid_i && affected_force_fifo_i) begin
        if (!explicit_full_w) begin
          explicit_node_id_r[explicit_tail_r] <= affected_local_id_i;
          explicit_is_factor_r[explicit_tail_r] <= affected_is_factor_i;
          explicit_tail_r <= explicit_tail_next_w;
          explicit_count_next = explicit_count_next + 1'b1;
        end else begin
          pending_q_overflow_o <= 1'b1;
        end
      end

      if (affected_valid_i && affected_ready_o && !affected_force_fifo_i) begin
        if (affected_is_var_range_w) begin
          if (!var_valid_r[affected_var_idx_w]) begin
            var_valid_count_r <= var_valid_count_r + 1'b1;
          end
          var_valid_r[affected_var_idx_w] <= 1'b1;
          var_computed_epoch_r[affected_var_idx_w] <= ~var_epoch_r;
          var_scan_idx_r <= affected_var_idx_w;
          var_scan_count_r <= '0;
        end else if (affected_is_fac_range_w) begin
          if (!fac_valid_r[affected_fac_idx_w]) begin
            fac_valid_count_r <= fac_valid_count_r + 1'b1;
          end
          fac_valid_r[affected_fac_idx_w] <= 1'b1;
          fac_computed_epoch_r[affected_fac_idx_w] <= ~fac_epoch_r;
          fac_scan_idx_r <= affected_fac_idx_w;
          fac_scan_count_r <= '0;
        end else begin
          pending_q_overflow_o <= 1'b1;
        end
      end

      if (bitmap_wr_valid_i && bitmap_wr_ready_o) begin
        seed_active_r <= 1'b1;
        seed_is_factor_r <= bitmap_wr_is_factor_i;
        seed_next_r <= bitmap_wr_next_i;
        seed_chunk_idx_r <= bitmap_wr_chunk_idx_i;
        seed_data_r <= bitmap_wr_data_i;
        seed_mask_r <= bitmap_wr_mask_i;
        seed_bit_idx_r <= '0;
      end else if (seed_active_r) begin
        int unsigned bit_idx;
        bit_idx = ({24'd0, seed_chunk_idx_r} << 6) + seed_bit_idx_r;
        if (seed_mask_r[seed_bit_idx_r]) begin
          if (seed_is_factor_r) begin
            if (bit_idx < LOCAL_FAC_CAP) begin
              if (seed_data_r[seed_bit_idx_r] && !fac_valid_r[bit_idx]) begin
                fac_valid_count_r <= fac_valid_count_r + 1'b1;
              end else if (!seed_data_r[seed_bit_idx_r] && fac_valid_r[bit_idx] && (fac_valid_count_r != '0)) begin
                fac_valid_count_r <= fac_valid_count_r - 1'b1;
              end
              fac_valid_r[bit_idx] <= seed_data_r[seed_bit_idx_r];
              fac_in_fifo_r[bit_idx] <= 1'b0;
              if (seed_data_r[seed_bit_idx_r]) begin
                fac_computed_epoch_r[bit_idx] <= seed_next_r ? fac_epoch_r : ~fac_epoch_r;
                fac_scan_idx_r <= FAC_IDX_W'(bit_idx);
                fac_scan_count_r <= '0;
              end
            end
          end else begin
            if (bit_idx < LOCAL_VAR_CAP) begin
              if (seed_data_r[seed_bit_idx_r] && !var_valid_r[bit_idx]) begin
                var_valid_count_r <= var_valid_count_r + 1'b1;
              end else if (!seed_data_r[seed_bit_idx_r] && var_valid_r[bit_idx] && (var_valid_count_r != '0)) begin
                var_valid_count_r <= var_valid_count_r - 1'b1;
              end
              var_valid_r[bit_idx] <= seed_data_r[seed_bit_idx_r];
              var_in_fifo_r[bit_idx] <= 1'b0;
              if (seed_data_r[seed_bit_idx_r]) begin
                var_computed_epoch_r[bit_idx] <= seed_next_r ? var_epoch_r : ~var_epoch_r;
                var_scan_idx_r <= VAR_IDX_W'(bit_idx);
                var_scan_count_r <= '0;
              end
            end
          end
        end
        if (seed_bit_idx_r == 6'd63) begin
          seed_active_r <= 1'b0;
        end else begin
          seed_bit_idx_r <= seed_bit_idx_r + 1'b1;
        end
      end

      if (scan_push_w && !ready_full_w) begin
        ready_push = 1'b1;
        if (var_scan_candidate_w) begin
          ready_push_node = NODE_ID_W'(VAR_NODE_BASE) + NODE_ID_W'(var_scan_idx_r);
          ready_push_is_factor = 1'b0;
          var_in_fifo_r[var_scan_idx_r] <= 1'b1;
          var_scan_count_r <= '0;
        end else begin
          ready_push_node = NODE_ID_W'(FAC_NODE_BASE) + NODE_ID_W'(fac_scan_idx_r);
          ready_push_is_factor = 1'b1;
          fac_in_fifo_r[fac_scan_idx_r] <= 1'b1;
          fac_scan_count_r <= '0;
        end
      end

      if (ready_push && (ready_count_next != FIFO_COUNT_W'(FIFO_DEPTH_SAFE))) begin
        ready_node_id_r[ready_tail_r] <= ready_push_node;
        ready_is_factor_r[ready_tail_r] <= ready_push_is_factor;
        ready_tail_r <= ready_tail_next_w;
        ready_count_next = ready_count_next + 1'b1;
      end else if (ready_push) begin
        pending_q_overflow_o <= 1'b1;
      end

      if (scan_var_w) begin
        var_scan_idx_r <= (var_scan_idx_r == VAR_IDX_W'(LOCAL_VAR_CAP - 1)) ? '0 : (var_scan_idx_r + 1'b1);
        if (!var_scan_done_w && !var_scan_candidate_w) begin
          var_scan_count_r <= var_scan_count_r + 1'b1;
        end
      end
      if (scan_fac_w) begin
        fac_scan_idx_r <= (fac_scan_idx_r == FAC_IDX_W'(LOCAL_FAC_CAP - 1)) ? '0 : (fac_scan_idx_r + 1'b1);
        if (!fac_scan_done_w && !fac_scan_candidate_w) begin
          fac_scan_count_r <= fac_scan_count_r + 1'b1;
        end
      end

      explicit_count_r <= explicit_count_next;
      ready_count_r <= ready_count_next;
    end
  end

  wire unused = affected_is_factor_i ^ seed_next_r ^ (SCHED_SCAN_COUNT == 0) ^ (NUM_NODES == 0);

endmodule
