// node_scheduler
// Bitmap scheduler for autonomous GBP PE execution.
//
// Work source is not a FIFO.  Notifications set compact variable/factor
// pending bits.  The scheduler round-robins over the current phase bitmap and
// holds one selected node on a ready/valid output until the control pipeline
// accepts it.

module node_scheduler #(
    parameter int NUM_NODES = gbp_pkg::NUM_NODES_PER_PE,
    parameter int NODE_ID_W = gbp_pkg::NODE_ID_W,
    parameter int LOCAL_VAR_CAP = gbp_pkg::LOCAL_VAR_CAP,
    parameter int LOCAL_FAC_CAP = gbp_pkg::LOCAL_FAC_CAP,
    parameter int VAR_NODE_BASE = gbp_pkg::VAR_NODE_BASE,
    parameter int FAC_NODE_BASE = gbp_pkg::FAC_NODE_BASE,
    parameter int PENDING_Q_DEPTH = 16
)(
    input  logic clk_i,
    input  logic rst_n_i,

    input  logic phase_factor_first_i,
    input  logic phase_switch_i,

    // Legacy inputs kept for existing wrappers.  node_ready_i can still seed
    // autonomous work in non-explicit tests; visited_mask_i is ignored because
    // this module owns the compact visited bitmaps.
    input  logic [NUM_NODES-1:0] node_ready_i,
    input  logic [NUM_NODES-1:0] visited_mask_i,

    // Affected node notification or explicit start.  affected_is_factor_i is
    // used when the node id is outside the fixed var/factor ranges.
    input  logic                 affected_valid_i,
    output logic                 affected_ready_o,
    input  logic [NODE_ID_W-1:0] affected_local_id_i,
    input  logic                 affected_is_factor_i,
    input  logic                 affected_force_legacy_i,

    // Bitmap chunk write.  Bitmap indices are compact local slots:
    //   var bit i -> local node id VAR_NODE_BASE + i
    //   fac bit i -> local node id FAC_NODE_BASE + i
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

  logic [LOCAL_VAR_CAP-1:0] var_valid_r, var_current_pending_r, var_next_pending_r;
  logic [LOCAL_FAC_CAP-1:0] fac_valid_r, fac_current_pending_r, fac_next_pending_r;
  logic [NUM_NODES-1:0] legacy_pending_r;
  logic [NUM_NODES-1:0] legacy_is_factor_r;
  logic [VAR_IDX_W-1:0] var_rr_r;
  logic [FAC_IDX_W-1:0] fac_rr_r;

  wire affected_is_var_range_w = (affected_local_id_i >= NODE_ID_W'(VAR_NODE_BASE))
                              && (affected_local_id_i <  NODE_ID_W'(FAC_NODE_BASE));
  wire affected_is_fac_range_w = (affected_local_id_i >= NODE_ID_W'(FAC_NODE_BASE));
  wire [VAR_IDX_W-1:0] affected_var_idx_w = VAR_IDX_W'(affected_local_id_i - NODE_ID_W'(VAR_NODE_BASE));
  wire [FAC_IDX_W-1:0] affected_fac_idx_w = FAC_IDX_W'(affected_local_id_i - NODE_ID_W'(FAC_NODE_BASE));
  wire accept_w = sched_valid_o && sched_ready_i;
  logic phase_switch_r;
  wire phase_switch_edge_w = phase_switch_i && !phase_switch_r;

  assign affected_ready_o = 1'b1;
  assign bitmap_wr_ready_o = 1'b1;

  logic [VAR_IDX_W-1:0] rr_var_selected;
  logic                 rr_var_found;
  logic [FAC_IDX_W-1:0] rr_fac_selected;
  logic                 rr_fac_found;
  logic [NODE_ID_W-1:0] rr_legacy_selected;
  logic                 rr_legacy_found;

  always_comb begin
    rr_var_selected = '0;
    rr_var_found = 1'b0;
    for (int i = 0; i < LOCAL_VAR_CAP; i++) begin
      logic [VAR_IDX_W-1:0] idx;
      int unsigned sum;
      sum = int'(var_rr_r) + i;
      if (sum >= LOCAL_VAR_CAP) begin
        idx = VAR_IDX_W'(sum - LOCAL_VAR_CAP);
      end else begin
        idx = VAR_IDX_W'(sum);
      end
      if (!rr_var_found && var_valid_r[idx] && var_current_pending_r[idx]
          && !(accept_w && !sched_is_factor_o
               && (sched_node_id_o == (NODE_ID_W'(VAR_NODE_BASE) + NODE_ID_W'(idx))))) begin
        rr_var_found = 1'b1;
        rr_var_selected = idx;
      end
    end
  end

  always_comb begin
    rr_fac_selected = '0;
    rr_fac_found = 1'b0;
    for (int i = 0; i < LOCAL_FAC_CAP; i++) begin
      logic [FAC_IDX_W-1:0] idx;
      int unsigned sum;
      sum = int'(fac_rr_r) + i;
      if (sum >= LOCAL_FAC_CAP) begin
        idx = FAC_IDX_W'(sum - LOCAL_FAC_CAP);
      end else begin
        idx = FAC_IDX_W'(sum);
      end
      if (!rr_fac_found && fac_valid_r[idx] && fac_current_pending_r[idx]
          && !(accept_w && sched_is_factor_o
               && (sched_node_id_o == (NODE_ID_W'(FAC_NODE_BASE) + NODE_ID_W'(idx))))) begin
        rr_fac_found = 1'b1;
        rr_fac_selected = idx;
      end
    end
  end


  always_comb begin
    rr_legacy_selected = '0;
    rr_legacy_found = 1'b0;
    for (int i = 0; i < NUM_NODES; i++) begin
      if (!rr_legacy_found && legacy_pending_r[i]
          && !(accept_w && (sched_node_id_o == NODE_ID_W'(i)))) begin
        rr_legacy_found = 1'b1;
        rr_legacy_selected = NODE_ID_W'(i);
      end
    end
  end

  wire selected_found_w = rr_legacy_found || (phase_factor_first_i ? rr_fac_found : rr_var_found);
  wire [NODE_ID_W-1:0] selected_node_w = rr_legacy_found
      ? rr_legacy_selected
      : (phase_factor_first_i
          ? (NODE_ID_W'(FAC_NODE_BASE) + NODE_ID_W'(rr_fac_selected))
          : (NODE_ID_W'(VAR_NODE_BASE) + NODE_ID_W'(rr_var_selected)));
  wire selected_is_factor_w = rr_legacy_found ? legacy_is_factor_r[rr_legacy_selected]
                                               : phase_factor_first_i;

  // The old overflow output now reports invalid affected ids.
  always_ff @(posedge clk_i) begin
    if (!rst_n_i) begin
      pending_q_overflow_o <= 1'b0;
    end else if (affected_valid_i && !affected_is_var_range_w && !affected_is_fac_range_w) begin
      pending_q_overflow_o <= 1'b1;
    end
  end

  always_ff @(posedge clk_i) begin
    if (!rst_n_i) begin
      var_valid_r <= '0;
      var_current_pending_r <= '0;
      var_next_pending_r <= '0;
      fac_valid_r <= '0;
      fac_current_pending_r <= '0;
      fac_next_pending_r <= '0;
      legacy_pending_r <= '0;
      legacy_is_factor_r <= '0;
      var_rr_r <= '0;
      fac_rr_r <= '0;
      phase_switch_r <= 1'b0;
      sched_valid_o <= 1'b0;
      sched_node_id_o <= '0;
      sched_is_factor_o <= 1'b0;
    end else begin
      phase_switch_r <= phase_switch_i;

      if (phase_switch_edge_w) begin
        if (phase_factor_first_i) begin
          // Leaving factor phase; make variable notifications visible.
          var_current_pending_r <= var_current_pending_r | var_next_pending_r;
          var_next_pending_r <= '0;
        end else begin
          // Leaving variable phase; make factor notifications visible.
          fac_current_pending_r <= fac_current_pending_r | fac_next_pending_r;
          fac_next_pending_r <= '0;
        end
      end

      if (accept_w) begin
        if (legacy_pending_r[sched_node_id_o]) begin
          legacy_pending_r[sched_node_id_o] <= 1'b0;
        end else if (sched_node_id_o >= NODE_ID_W'(FAC_NODE_BASE)) begin
          fac_current_pending_r[FAC_IDX_W'(sched_node_id_o - NODE_ID_W'(FAC_NODE_BASE))] <= 1'b0;
        end else if (sched_node_id_o >= NODE_ID_W'(VAR_NODE_BASE)) begin
          var_current_pending_r[VAR_IDX_W'(sched_node_id_o - NODE_ID_W'(VAR_NODE_BASE))] <= 1'b0;
        end
      end

      if (bitmap_wr_valid_i) begin
        for (int b = 0; b < 64; b++) begin
          int unsigned bit_idx;
          bit_idx = ({24'd0, bitmap_wr_chunk_idx_i} << 6) + b;
          if (bitmap_wr_mask_i[b]) begin
            if (bitmap_wr_is_factor_i) begin
              if (bit_idx < LOCAL_FAC_CAP) begin
                fac_valid_r[bit_idx] <= 1'b1;
                if (bitmap_wr_next_i) begin
                  fac_next_pending_r[bit_idx] <= bitmap_wr_data_i[b];
                end else begin
                  fac_current_pending_r[bit_idx] <= bitmap_wr_data_i[b];
                end
              end
            end else begin
              if (bit_idx < LOCAL_VAR_CAP) begin
                var_valid_r[bit_idx] <= 1'b1;
                if (bitmap_wr_next_i) begin
                  var_next_pending_r[bit_idx] <= bitmap_wr_data_i[b];
                end else begin
                  var_current_pending_r[bit_idx] <= bitmap_wr_data_i[b];
                end
              end
            end
          end
        end
      end

      // Legacy seed path for unit tests that drive node_ready_i directly.
      // Autonomous system mode uses affected_valid_i notifications instead.
      for (int i = 0; i < NUM_NODES; i++) begin
        if (node_ready_i[i] && !visited_mask_i[i]) begin
          legacy_pending_r[i] <= 1'b1;
          legacy_is_factor_r[i] <= phase_factor_first_i;
        end
      end

      if (affected_valid_i) begin
        if (affected_force_legacy_i) begin
          // Explicit host start path: preserve exact node id and requested
          // node type.  This path is independent of the current phase so a
          // host-started factor or variable cannot get stuck behind the other
          // phase's compact bitmap.
          legacy_pending_r[affected_local_id_i] <= 1'b1;
          legacy_is_factor_r[affected_local_id_i] <= affected_is_factor_i;
        end else if (affected_is_factor_i) begin
          legacy_pending_r[affected_local_id_i] <= 1'b1;
          legacy_is_factor_r[affected_local_id_i] <= 1'b1;
        end else if (affected_is_var_range_w) begin
          var_valid_r[affected_var_idx_w] <= 1'b1;
          var_next_pending_r[affected_var_idx_w] <= 1'b1;
        end else if (affected_is_fac_range_w) begin
          fac_valid_r[affected_fac_idx_w] <= 1'b1;
          fac_next_pending_r[affected_fac_idx_w] <= 1'b1;
        end else begin
          legacy_pending_r[affected_local_id_i] <= 1'b1;
          legacy_is_factor_r[affected_local_id_i] <= affected_is_factor_i;
        end
      end

      if (!sched_valid_o || sched_ready_i) begin
        sched_valid_o <= selected_found_w;
        sched_node_id_o <= selected_node_w;
        sched_is_factor_o <= selected_is_factor_w;
        if (selected_found_w) begin
          if (!rr_legacy_found && phase_factor_first_i) begin
            fac_rr_r <= (rr_fac_selected == FAC_IDX_W'(LOCAL_FAC_CAP - 1))
              ? '0 : (rr_fac_selected + 1'b1);
          end else if (!rr_legacy_found) begin
            var_rr_r <= (rr_var_selected == VAR_IDX_W'(LOCAL_VAR_CAP - 1))
              ? '0 : (rr_var_selected + 1'b1);
          end
        end
      end
    end
  end

  assign no_schedulable_nodes_o = !sched_valid_o && !selected_found_w;
  assign has_any_pending_o = (|legacy_pending_r)
                           || (|(var_valid_r & (var_current_pending_r | var_next_pending_r)))
                           || (|(fac_valid_r & (fac_current_pending_r | fac_next_pending_r)));

  wire unused = ^visited_mask_i ^ affected_is_factor_i ^ affected_force_legacy_i;

endmodule
