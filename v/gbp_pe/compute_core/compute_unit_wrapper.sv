// compute_unit_wrapper.sv
// GBP Compute Core v0.7 — wrapper between PE stream engines and gbp_compute_core
// Source: docs/gbp_pe/08_NEW_COMPUTE_UNIT.md §24
//
// V1a slot/context prototype:
//   - two command slots hold command context and buffered operand beats
//   - one gbp_compute_core executes one ready slot at a time
//   - read/operand fill can continue for one slot while the core computes another
//   - this does not duplicate compute core arithmetic or LDLT resources

module compute_unit_wrapper
  import gbp_op_pkg::*;
(
    input  logic clk_i,
    input  logic reset_i,

    input  logic         cmd_valid_i,
    output logic         cmd_ready_o,
    input  logic [3:0]   cmd_op_i,
    input  logic [1:0]   cmd_factor_type_i,
    input  logic [1:0]   cmd_dim_i_i,
    input  logic [1:0]   cmd_dim_o_i,
    input  logic         cmd_direction_i,
    input  logic         cmd_ctx_id_i,
    input  logic [31:0]  cmd_op_id_i,
    input  logic [31:0]  cmd_node_id_i,
    input  logic [31:0]  cmd_factor_id_i,
    input  logic [31:0]  cmd_dst_addr_i,
    input  logic [31:0]  cmd_aux_addr_i,
    input  logic [15:0]  cmd_degree_i,
    input  logic [31:0]  cmd_damping_i,
    input  logic [31:0]  cmd_diag_lambda_i,
    input  logic [31:0]  cmd_pivot_eps_i,
    input  logic         cmd_regularize_en_i,
    input  logic [8:0]        cmd_operand_desc_valid_i,
    input  logic [9*4-1:0]    cmd_operand_desc_kind_i,
    input  logic [9*32-1:0]   cmd_operand_desc_base_addr_i,
    input  logic [9*16-1:0]   cmd_operand_desc_nbeats_i,

    output logic         rd_req_valid_o,
    input  logic         rd_req_ready_i,
    output logic [31:0]  rd_req_op_id_o,
    output logic [3:0]   rd_req_op_o,
    output logic [31:0]  rd_req_base_addr_o,
    output logic [15:0]  rd_req_nbeats_o,
    output logic [3:0]   rd_req_kind_o,

    input  logic        operand_valid_i,
    output logic        operand_ready_o,
    input  logic [3:0]  operand_kind_i,
    input  logic        operand_ctx_id_i,
    input  logic [31:0] operand_op_id_i,
    input  logic [15:0] operand_beat_idx_i,
    input  logic        operand_last_i,
    input  logic [OPERAND_STREAM_WIDTH*32-1:0] operand_data_flat_i,

    output logic        wb_valid_o,
    input  logic        wb_ready_i,
    output logic [31:0] wb_addr_o,
    output logic [15:0] wb_nwords_o,
    output logic [3:0]  wb_kind_o,
    output logic [GBP_MAX_WB_SCALARS*32-1:0] wb_payload_flat_o,
    output logic        wb_fail_o,
    output logic        wb_regularized_o,
    output logic        wb_nan_guard_o,

    output logic        done_valid_o,
    input  logic        done_ready_i,
    output logic [31:0] done_node_id_o,
    output logic [31:0] done_factor_id_o,
    output logic [3:0]  done_op_o,
    output logic        done_ctx_id_o,
    output logic        done_success_o,
    output logic        done_fail_o,
    output logic        done_regularized_o,
    output logic        done_nan_guard_o,
    output logic        done_degree_mismatch_o,
    output logic        done_stream_error_o,
    output logic [31:0] done_residual_o,
    output logic [31:0] done_min_pivot_o
);

  localparam int SLOT_COUNT = 2;
  localparam int SLOT_IDX_W = 1;
  localparam int MAX_SLOT_BEATS = 128;
  localparam int SLOT_BEAT_IDX_W = 7;

  cu_cmd_t cmd_i;
  always_comb begin
    cmd_i.op            = gbp_op_e'(cmd_op_i);
    cmd_i.factor_type   = gbp_factor_type_e'(cmd_factor_type_i);
    cmd_i.dim_i         = gbp_dim_e'(cmd_dim_i_i);
    cmd_i.dim_o         = gbp_dim_e'(cmd_dim_o_i);
    cmd_i.direction     = cmd_direction_i;
    cmd_i.ctx_id        = cmd_ctx_id_i;
    cmd_i.op_id         = cmd_op_id_i;
    cmd_i.node_id       = cmd_node_id_i;
    cmd_i.factor_id     = cmd_factor_id_i;
    cmd_i.dst_addr      = cmd_dst_addr_i;
    cmd_i.aux_addr      = cmd_aux_addr_i;
    cmd_i.degree        = cmd_degree_i;
    cmd_i.damping       = cmd_damping_i;
    cmd_i.diag_lambda   = cmd_diag_lambda_i;
    cmd_i.pivot_eps     = cmd_pivot_eps_i;
    cmd_i.regularize_en = cmd_regularize_en_i;
    for (int i = 0; i < 9; i++) begin
      cmd_i.operand_desc[i].valid     = cmd_operand_desc_valid_i[i];
      cmd_i.operand_desc[i].kind      = operand_stream_kind_e'(cmd_operand_desc_kind_i[i*4 +: 4]);
      cmd_i.operand_desc[i].base_addr = cmd_operand_desc_base_addr_i[i*32 +: 32];
      cmd_i.operand_desc[i].nbeats    = cmd_operand_desc_nbeats_i[i*16 +: 16];
    end
  end

  cu_cmd_t slot_cmd_r [SLOT_COUNT];
  logic [SLOT_COUNT-1:0] slot_valid_r;
  logic [SLOT_COUNT-1:0] slot_rd_done_r;
  logic [SLOT_COUNT-1:0] slot_desc_done_r;
  logic [SLOT_COUNT-1:0] slot_rsp_latched_r;
  logic [SLOT_COUNT-1:0][3:0] slot_desc_idx_r;
  logic [SLOT_COUNT-1:0][SLOT_BEAT_IDX_W:0] slot_beat_count_r;
  logic [SLOT_COUNT-1:0][SLOT_BEAT_IDX_W:0] slot_expected_count_r;

  operand_stream_kind_e slot_beat_kind_r [SLOT_COUNT][MAX_SLOT_BEATS];
  logic [SLOT_COUNT-1:0][MAX_SLOT_BEATS-1:0] slot_beat_ctx_id_r;
  logic [SLOT_COUNT-1:0][MAX_SLOT_BEATS-1:0][31:0] slot_beat_op_id_r;
  logic [SLOT_COUNT-1:0][MAX_SLOT_BEATS-1:0][15:0] slot_beat_idx_r;
  logic [SLOT_COUNT-1:0][MAX_SLOT_BEATS-1:0] slot_beat_last_r;
  logic [SLOT_COUNT-1:0][MAX_SLOT_BEATS-1:0][OPERAND_STREAM_WIDTH*32-1:0] slot_beat_data_r;

  logic alloc_found;
  logic [SLOT_IDX_W-1:0] alloc_idx;
  always_comb begin
    alloc_found = 1'b0;
    alloc_idx = '0;
    for (int i = 0; i < SLOT_COUNT; i++) begin
      if (!alloc_found && !slot_valid_r[i]) begin
        alloc_found = 1'b1;
        alloc_idx = SLOT_IDX_W'(i);
      end
    end
  end

  assign cmd_ready_o = alloc_found;
  wire cmd_fire_w = cmd_valid_i && cmd_ready_o;

  // Descriptor issue: one descriptor at a time from the oldest slot that still
  // needs operand reads.
  logic       rd_req_valid_r;
  cu_rd_req_t rd_req_r;
  logic [SLOT_IDX_W-1:0] rd_req_slot_r;

  logic rd_issue_found;
  logic [SLOT_IDX_W-1:0] rd_issue_slot;
  always_comb begin
    rd_issue_found = 1'b0;
    rd_issue_slot = '0;
    for (int i = 0; i < SLOT_COUNT; i++) begin
      if (!rd_issue_found && slot_valid_r[i] && !slot_desc_done_r[i]) begin
        rd_issue_found = 1'b1;
        rd_issue_slot = SLOT_IDX_W'(i);
      end
    end
  end

  assign rd_req_valid_o     = rd_req_valid_r;
  assign rd_req_op_id_o     = rd_req_r.op_id;
  assign rd_req_op_o        = rd_req_r.op;
  assign rd_req_base_addr_o = rd_req_r.base_addr;
  assign rd_req_nbeats_o    = rd_req_r.nbeats;
  assign rd_req_kind_o      = rd_req_r.kind;

  // Operand buffering into the matching slot by op_id.
  logic operand_slot_found;
  logic [SLOT_IDX_W-1:0] operand_slot;
  logic operand_slot_has_space;
  always_comb begin
    operand_slot_found = 1'b0;
    operand_slot = '0;
    for (int i = 0; i < SLOT_COUNT; i++) begin
      if (!operand_slot_found && slot_valid_r[i]
          && !slot_rd_done_r[i]
          && (operand_op_id_i == slot_cmd_r[i].op_id)) begin
        operand_slot_found = 1'b1;
        operand_slot = SLOT_IDX_W'(i);
      end
    end
    operand_slot_has_space = (slot_beat_count_r[operand_slot] < MAX_SLOT_BEATS[SLOT_BEAT_IDX_W:0]);
  end
  assign operand_ready_o = operand_slot_found && operand_slot_has_space;
  wire operand_fire_w = operand_valid_i && operand_ready_o;

  // One shared compute core.
  logic core_busy_r;
  logic core_cmd_sent_r;
  logic [SLOT_IDX_W-1:0] core_slot_r;
  logic [SLOT_BEAT_IDX_W:0] core_replay_idx_r;

  logic core_start_found;
  logic [SLOT_IDX_W-1:0] core_start_slot;
  always_comb begin
    core_start_found = 1'b0;
    core_start_slot = '0;
    for (int i = 0; i < SLOT_COUNT; i++) begin
      if (!core_start_found && slot_valid_r[i] && slot_rd_done_r[i] && !slot_rsp_latched_r[i]) begin
        core_start_found = 1'b1;
        core_start_slot = SLOT_IDX_W'(i);
      end
    end
  end

  gbp_core_req_t core_cmd;
  always_comb begin
    core_cmd.op            = slot_cmd_r[core_slot_r].op;
    core_cmd.factor_type   = slot_cmd_r[core_slot_r].factor_type;
    core_cmd.dim_i         = slot_cmd_r[core_slot_r].dim_i;
    core_cmd.dim_o         = slot_cmd_r[core_slot_r].dim_o;
    core_cmd.direction     = slot_cmd_r[core_slot_r].direction;
    core_cmd.ctx_id        = slot_cmd_r[core_slot_r].ctx_id;
    core_cmd.op_id         = slot_cmd_r[core_slot_r].op_id;
    core_cmd.node_id       = slot_cmd_r[core_slot_r].node_id;
    core_cmd.factor_id     = slot_cmd_r[core_slot_r].factor_id;
    core_cmd.dst_addr      = slot_cmd_r[core_slot_r].dst_addr;
    core_cmd.aux_addr      = slot_cmd_r[core_slot_r].aux_addr;
    core_cmd.damping       = slot_cmd_r[core_slot_r].damping;
    core_cmd.diag_lambda   = slot_cmd_r[core_slot_r].diag_lambda;
    core_cmd.pivot_eps     = slot_cmd_r[core_slot_r].pivot_eps;
    core_cmd.regularize_en = slot_cmd_r[core_slot_r].regularize_en;
    core_cmd.degree        = slot_cmd_r[core_slot_r].degree;
  end

  operand_stream_beat_t core_operand;
  always_comb begin
    core_operand.kind     = slot_beat_kind_r[core_slot_r][core_replay_idx_r[SLOT_BEAT_IDX_W-1:0]];
    core_operand.ctx_id   = slot_beat_ctx_id_r[core_slot_r][core_replay_idx_r[SLOT_BEAT_IDX_W-1:0]];
    core_operand.op_id    = slot_beat_op_id_r[core_slot_r][core_replay_idx_r[SLOT_BEAT_IDX_W-1:0]];
    core_operand.beat_idx = slot_beat_idx_r[core_slot_r][core_replay_idx_r[SLOT_BEAT_IDX_W-1:0]];
    core_operand.last     = slot_beat_last_r[core_slot_r][core_replay_idx_r[SLOT_BEAT_IDX_W-1:0]];
    for (int i = 0; i < OPERAND_STREAM_WIDTH; i++) begin
      core_operand.data[i] = slot_beat_data_r[core_slot_r][core_replay_idx_r[SLOT_BEAT_IDX_W-1:0]][i*32 +: 32];
    end
  end

  logic core_cmd_valid, core_cmd_ready;
  logic core_operand_valid, core_operand_ready;
  logic core_rsp_valid, core_rsp_ready;
  gbp_core_rsp_t core_rsp;

  assign core_cmd_valid = core_busy_r && !core_cmd_sent_r;
  assign core_operand_valid = core_busy_r && core_cmd_sent_r
      && (core_replay_idx_r < slot_beat_count_r[core_slot_r]);

  gbp_compute_core #(
      .EXTERNAL_LDLT_P(1'b0)
  ) u_core (
      .clk_i          (clk_i),
      .reset_i        (reset_i),
      .cmd_valid_i    (core_cmd_valid),
      .cmd_ready_o    (core_cmd_ready),
      .cmd_i          (core_cmd),
      .operand_valid_i(core_operand_valid),
      .operand_ready_o(core_operand_ready),
      .operand_i      (core_operand),
      .rsp_valid_o    (core_rsp_valid),
      .rsp_ready_i    (core_rsp_ready),
      .rsp_o          (core_rsp),
      .ext_ldlt_req_valid_o(),
      .ext_ldlt_req_ready_i(1'b0),
      .ext_ldlt_req_dim_o(),
      .ext_ldlt_req_nrhs_o(),
      .ext_ldlt_req_A_flat_o(),
      .ext_ldlt_req_B_flat_o(),
      .ext_ldlt_req_diag_lambda_o(),
      .ext_ldlt_req_pivot_eps_o(),
      .ext_ldlt_req_regularize_en_o(),
      .ext_ldlt_rsp_valid_i(1'b0),
      .ext_ldlt_rsp_ready_o(),
      .ext_ldlt_rsp_X_flat_i('0),
      .ext_ldlt_rsp_fail_i(1'b0),
      .ext_ldlt_rsp_regularized_i(1'b0),
      .ext_ldlt_rsp_nan_guard_i(1'b0),
      .ext_ldlt_rsp_min_pivot_i('0)
  );

  // One shared writeback packer.
  logic wbp_valid, wbp_ready, wbp_wb_valid, wbp_wb_ready;
  logic [31:0] wbp_addr;
  logic [15:0] wbp_nwords;
  wb_kind_e wbp_kind;
  logic [GBP_MAX_WB_SCALARS*32-1:0] wbp_payload_flat;
  logic wbp_fail, wbp_regularized, wbp_nan_guard;
  logic [GBP_MAX_VAR_DIM*32-1:0]    wbp_msg_eta_flat;
  logic [GBP_MAX_PACKED_VAR*32-1:0] wbp_msg_L_flat;
  logic [GBP_MAX_VAR_DIM*32-1:0]    wbp_bel_eta_flat;
  logic [GBP_MAX_PACKED_VAR*32-1:0] wbp_bel_L_flat;
  logic [GBP_MAX_VAR_DIM*32-1:0]    wbp_bel_mu_flat;

  always_comb begin
    for (int i = 0; i < GBP_MAX_VAR_DIM; i++) begin
      wbp_msg_eta_flat[i*32 +: 32] = core_rsp.msg_result.eta[i];
      wbp_bel_eta_flat[i*32 +: 32] = core_rsp.belief_result.eta[i];
      wbp_bel_mu_flat[i*32 +: 32]  = core_rsp.belief_result.mu[i];
    end
    for (int i = 0; i < GBP_MAX_PACKED_VAR; i++) begin
      wbp_msg_L_flat[i*32 +: 32] = core_rsp.msg_result.L_packed[i];
      wbp_bel_L_flat[i*32 +: 32] = core_rsp.belief_result.L_packed[i];
    end
  end

  writeback_packer u_wbp (
      .clk_i              (clk_i),
      .reset_i            (reset_i),
      .valid_i            (wbp_valid),
      .ready_o            (wbp_ready),
      .rsp_op_i           (core_rsp.op),
      .rsp_dst_addr_i     (core_rsp.dst_addr),
      .rsp_node_id_i      (core_rsp.node_id),
      .rsp_factor_id_i    (core_rsp.factor_id),
      .msg_dim_i          (core_rsp.msg_result.dim),
      .msg_eta_flat_i     (wbp_msg_eta_flat),
      .msg_L_flat_i       (wbp_msg_L_flat),
      .msg_fail_i         (core_rsp.fail),
      .msg_regularized_i  (core_rsp.regularized),
      .msg_nan_guard_i    (core_rsp.nan_guard),
      .msg_min_pivot_i    (core_rsp.min_pivot),
      .bel_dim_i          (core_rsp.belief_result.dim),
      .bel_eta_flat_i     (wbp_bel_eta_flat),
      .bel_L_flat_i       (wbp_bel_L_flat),
      .bel_mu_flat_i      (wbp_bel_mu_flat),
      .bel_residual_i     (core_rsp.belief_result.residual),
      .bel_fail_i         (core_rsp.fail),
      .bel_regularized_i  (core_rsp.regularized),
      .bel_nan_guard_i    (core_rsp.nan_guard),
      .bel_degree_mismatch_i(core_rsp.degree_mismatch),
      .bel_min_pivot_i    (core_rsp.min_pivot),
      .wb_valid_o         (wbp_wb_valid),
      .wb_ready_i         (wbp_wb_ready),
      .wb_addr_o          (wbp_addr),
      .wb_nwords_o        (wbp_nwords),
      .wb_kind_o          (wbp_kind),
      .wb_payload_flat_o  (wbp_payload_flat),
      .wb_fail_o          (wbp_fail),
      .wb_regularized_o   (wbp_regularized),
      .wb_nan_guard_o     (wbp_nan_guard)
  );

  assign wbp_valid = core_rsp_valid;
  assign core_rsp_ready = core_rsp_valid && wbp_ready;

  logic [SLOT_IDX_W-1:0] wb_slot_r;
  logic wb_slot_valid_r;
  logic done_hold_valid_r;
  logic [31:0] done_node_id_r, done_factor_id_r, done_residual_r, done_min_pivot_r;
  logic [3:0] done_op_r;
  logic done_ctx_id_r, done_success_r, done_fail_r, done_regularized_r, done_nan_guard_r;
  logic done_degree_mismatch_r, done_stream_error_r;

  wire done_can_accept_w = !done_hold_valid_r || done_ready_i;
  wire wb_fire_w = wb_valid_o && wb_ready_i && done_can_accept_w;

  assign wb_valid_o = wbp_wb_valid && wb_slot_valid_r && done_can_accept_w;
  assign wb_addr_o = wbp_addr;
  assign wb_nwords_o = wbp_nwords;
  assign wb_kind_o = wbp_kind;
  assign wb_payload_flat_o = wbp_payload_flat;
  assign wb_fail_o = wbp_fail;
  assign wb_regularized_o = wbp_regularized;
  assign wb_nan_guard_o = wbp_nan_guard;
  assign wbp_wb_ready = wb_ready_i && wb_slot_valid_r && done_can_accept_w;

  assign done_valid_o           = done_hold_valid_r;
  assign done_node_id_o         = done_node_id_r;
  assign done_factor_id_o       = done_factor_id_r;
  assign done_op_o              = done_op_r;
  assign done_ctx_id_o          = done_ctx_id_r;
  assign done_success_o         = done_success_r;
  assign done_fail_o            = done_fail_r;
  assign done_regularized_o     = done_regularized_r;
  assign done_nan_guard_o       = done_nan_guard_r;
  assign done_degree_mismatch_o = done_degree_mismatch_r;
  assign done_stream_error_o    = done_stream_error_r;
  assign done_residual_o        = done_residual_r;
  assign done_min_pivot_o       = done_min_pivot_r;

  always_ff @(posedge clk_i) begin
    if (reset_i) begin
      slot_valid_r <= '0;
      slot_rd_done_r <= '0;
      slot_desc_done_r <= '0;
      slot_rsp_latched_r <= '0;
      slot_desc_idx_r <= '0;
      slot_beat_count_r <= '0;
      slot_expected_count_r <= '0;
      rd_req_valid_r <= 1'b0;
      rd_req_slot_r <= '0;
      core_busy_r <= 1'b0;
      core_cmd_sent_r <= 1'b0;
      core_slot_r <= '0;
      core_replay_idx_r <= '0;
      wb_slot_r <= '0;
      wb_slot_valid_r <= 1'b0;
      done_hold_valid_r <= 1'b0;
      for (int s = 0; s < SLOT_COUNT; s++) begin
        slot_cmd_r[s].op <= OP_MSG_F2V;
        slot_cmd_r[s].factor_type <= FACTOR_SCALAR;
        slot_cmd_r[s].dim_i <= DIM_1;
        slot_cmd_r[s].dim_o <= DIM_1;
        slot_cmd_r[s].direction <= 1'b0;
        slot_cmd_r[s].ctx_id <= 1'b0;
        slot_cmd_r[s].op_id <= '0;
        slot_cmd_r[s].node_id <= '0;
        slot_cmd_r[s].factor_id <= '0;
        slot_cmd_r[s].dst_addr <= '0;
        slot_cmd_r[s].aux_addr <= '0;
        slot_cmd_r[s].degree <= '0;
        slot_cmd_r[s].damping <= '0;
        slot_cmd_r[s].diag_lambda <= '0;
        slot_cmd_r[s].pivot_eps <= '0;
        slot_cmd_r[s].regularize_en <= 1'b0;
        for (int dsc = 0; dsc < 9; dsc++) begin
          slot_cmd_r[s].operand_desc[dsc].valid <= 1'b0;
          slot_cmd_r[s].operand_desc[dsc].kind <= OST_MSG_STATIC;
          slot_cmd_r[s].operand_desc[dsc].base_addr <= '0;
          slot_cmd_r[s].operand_desc[dsc].nbeats <= '0;
        end
      end
    end else begin
      if (done_hold_valid_r && done_ready_i) begin
        done_hold_valid_r <= 1'b0;
      end

      if (cmd_fire_w) begin
        slot_valid_r[alloc_idx] <= 1'b1;
        slot_rd_done_r[alloc_idx] <= 1'b0;
        slot_desc_done_r[alloc_idx] <= 1'b0;
        slot_rsp_latched_r[alloc_idx] <= 1'b0;
        slot_desc_idx_r[alloc_idx] <= '0;
        slot_beat_count_r[alloc_idx] <= '0;
        slot_expected_count_r[alloc_idx] <= '0;
        slot_cmd_r[alloc_idx] <= cmd_i;
      end

      if (operand_fire_w) begin
        slot_beat_kind_r[operand_slot][slot_beat_count_r[operand_slot][SLOT_BEAT_IDX_W-1:0]] <= operand_stream_kind_e'(operand_kind_i);
        slot_beat_ctx_id_r[operand_slot][slot_beat_count_r[operand_slot][SLOT_BEAT_IDX_W-1:0]] <= operand_ctx_id_i;
        slot_beat_op_id_r[operand_slot][slot_beat_count_r[operand_slot][SLOT_BEAT_IDX_W-1:0]] <= operand_op_id_i;
        slot_beat_idx_r[operand_slot][slot_beat_count_r[operand_slot][SLOT_BEAT_IDX_W-1:0]] <= operand_beat_idx_i;
        slot_beat_last_r[operand_slot][slot_beat_count_r[operand_slot][SLOT_BEAT_IDX_W-1:0]] <= operand_last_i;
        slot_beat_data_r[operand_slot][slot_beat_count_r[operand_slot][SLOT_BEAT_IDX_W-1:0]] <= operand_data_flat_i;
        slot_beat_count_r[operand_slot] <= slot_beat_count_r[operand_slot] + {{SLOT_BEAT_IDX_W{1'b0}}, 1'b1};
      end

      if (rd_req_valid_r && rd_req_ready_i) begin
        rd_req_valid_r <= 1'b0;
        slot_expected_count_r[rd_req_slot_r] <= slot_expected_count_r[rd_req_slot_r] + {1'b0, rd_req_r.nbeats[SLOT_BEAT_IDX_W-1:0]};
        if (slot_desc_idx_r[rd_req_slot_r] >= 4'd8) begin
          slot_desc_idx_r[rd_req_slot_r] <= 4'd9;
          slot_desc_done_r[rd_req_slot_r] <= 1'b1;
        end else begin
          slot_desc_idx_r[rd_req_slot_r] <= slot_desc_idx_r[rd_req_slot_r] + 4'd1;
        end
      end else if (!rd_req_valid_r && rd_issue_found) begin
        if (slot_desc_idx_r[rd_issue_slot] >= 4'd9) begin
          slot_desc_done_r[rd_issue_slot] <= 1'b1;
        end else if (slot_cmd_r[rd_issue_slot].operand_desc[slot_desc_idx_r[rd_issue_slot]].valid) begin
          rd_req_valid_r <= 1'b1;
          rd_req_slot_r <= rd_issue_slot;
          rd_req_r.op_id <= slot_cmd_r[rd_issue_slot].op_id;
          rd_req_r.op <= slot_cmd_r[rd_issue_slot].op;
          rd_req_r.base_addr <= slot_cmd_r[rd_issue_slot].operand_desc[slot_desc_idx_r[rd_issue_slot]].base_addr;
          rd_req_r.nbeats <= slot_cmd_r[rd_issue_slot].operand_desc[slot_desc_idx_r[rd_issue_slot]].nbeats;
          rd_req_r.kind <= slot_cmd_r[rd_issue_slot].operand_desc[slot_desc_idx_r[rd_issue_slot]].kind;
        end else begin
          if (slot_desc_idx_r[rd_issue_slot] >= 4'd8) begin
            slot_desc_idx_r[rd_issue_slot] <= 4'd9;
            slot_desc_done_r[rd_issue_slot] <= 1'b1;
          end else begin
            slot_desc_idx_r[rd_issue_slot] <= slot_desc_idx_r[rd_issue_slot] + 4'd1;
          end
        end
      end

      for (int s = 0; s < SLOT_COUNT; s++) begin
        if (slot_valid_r[s] && slot_desc_done_r[s]
            && (slot_beat_count_r[s] >= slot_expected_count_r[s])) begin
          slot_rd_done_r[s] <= 1'b1;
        end
      end

      if (!core_busy_r && core_start_found) begin
        core_busy_r <= 1'b1;
        core_cmd_sent_r <= 1'b0;
        core_slot_r <= core_start_slot;
        core_replay_idx_r <= '0;
      end
      if (core_cmd_valid && core_cmd_ready) begin
        core_cmd_sent_r <= 1'b1;
      end
      if (core_operand_valid && core_operand_ready) begin
        core_replay_idx_r <= core_replay_idx_r + {{SLOT_BEAT_IDX_W{1'b0}}, 1'b1};
      end
      if (core_rsp_valid && core_rsp_ready) begin
        slot_rsp_latched_r[core_slot_r] <= 1'b1;
        wb_slot_r <= core_slot_r;
        wb_slot_valid_r <= 1'b1;
        core_busy_r <= 1'b0;
        core_cmd_sent_r <= 1'b0;
      end

      if (wb_fire_w) begin
        slot_valid_r[wb_slot_r] <= 1'b0;
        slot_rd_done_r[wb_slot_r] <= 1'b0;
        slot_desc_done_r[wb_slot_r] <= 1'b0;
        slot_rsp_latched_r[wb_slot_r] <= 1'b0;
        slot_beat_count_r[wb_slot_r] <= '0;
        slot_expected_count_r[wb_slot_r] <= '0;
        wb_slot_valid_r <= 1'b0;
        done_hold_valid_r <= 1'b1;
        done_node_id_r <= slot_cmd_r[wb_slot_r].node_id;
        done_factor_id_r <= slot_cmd_r[wb_slot_r].factor_id;
        done_op_r <= slot_cmd_r[wb_slot_r].op;
        done_ctx_id_r <= slot_cmd_r[wb_slot_r].ctx_id;
        done_success_r <= !wbp_fail;
        done_fail_r <= wbp_fail;
        done_regularized_r <= wbp_regularized;
        done_nan_guard_r <= wbp_nan_guard;
        done_degree_mismatch_r <= core_rsp.degree_mismatch;
        done_stream_error_r <= core_rsp.stream_error;
        done_residual_r <= core_rsp.belief_result.residual;
        done_min_pivot_r <= core_rsp.min_pivot;
      end
    end
  end

endmodule
