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
#(
    parameter int PHYSICAL_FMA_LANES_P = 9
)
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
    input  logic         cmd_omit_belief_residual_i,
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
    output logic [31:0] done_min_pivot_o,

    output logic        belief_msg_phase_o,

    input logic [11:0] ba_fma_valid_i,
    output logic [11:0] ba_fma_ready_o,
    input logic [12*3-1:0] ba_fma_op_flat_i,
    input logic [12*32-1:0] ba_fma_a_flat_i,
    input logic [12*32-1:0] ba_fma_b_flat_i,
    input logic [12*32-1:0] ba_fma_c_flat_i,
    input logic [12*8-1:0] ba_fma_tag_flat_i,
    output logic [11:0] ba_fma_valid_o,
    output logic [12*32-1:0] ba_fma_z_flat_o,
    output logic [12*8-1:0] ba_fma_tag_flat_o,
    input logic ba_div_valid_i,
    output logic ba_div_ready_o,
    input logic ba_div_sqrt_i,
    input fp32_t ba_div_a_i,
    input fp32_t ba_div_b_i,
    input logic [7:0] ba_div_tag_i,
    output logic ba_div_valid_o,
    output fp32_t ba_div_z_o,
    output logic [7:0] ba_div_tag_o
);

  localparam int DESC_COUNT = 9;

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
    for (int i = 0; i < DESC_COUNT; i++) begin
      cmd_i.operand_desc[i].valid     = cmd_operand_desc_valid_i[i];
      cmd_i.operand_desc[i].kind      = operand_stream_kind_e'(cmd_operand_desc_kind_i[i*4 +: 4]);
      cmd_i.operand_desc[i].base_addr = cmd_operand_desc_base_addr_i[i*32 +: 32];
      cmd_i.operand_desc[i].nbeats    = cmd_operand_desc_nbeats_i[i*16 +: 16];
    end
  end

  cu_cmd_t cmd_r;
  logic active_r;
  logic cmd_sent_r;
  logic desc_done_r;
  logic [3:0] desc_idx_r;

  logic       rd_req_valid_r;
  cu_rd_req_t rd_req_r;
  logic current_desc_valid;
  operand_stream_kind_e current_desc_kind;
  logic [31:0] current_desc_base_addr;
  logic [15:0] current_desc_nbeats;

  // Keep the descriptor array statically indexed. Besides producing a bounded
  // mux in hardware, this avoids Verilator generating C++ boolean operators on
  // an unpacked struct when a variable indexes a struct-member array.
  always_comb begin
    current_desc_valid = 1'b0;
    current_desc_kind = OST_MSG_STATIC;
    current_desc_base_addr = '0;
    current_desc_nbeats = '0;
    unique case (desc_idx_r)
      4'd0: begin current_desc_valid = cmd_r.operand_desc[0].valid; current_desc_kind = cmd_r.operand_desc[0].kind; current_desc_base_addr = cmd_r.operand_desc[0].base_addr; current_desc_nbeats = cmd_r.operand_desc[0].nbeats; end
      4'd1: begin current_desc_valid = cmd_r.operand_desc[1].valid; current_desc_kind = cmd_r.operand_desc[1].kind; current_desc_base_addr = cmd_r.operand_desc[1].base_addr; current_desc_nbeats = cmd_r.operand_desc[1].nbeats; end
      4'd2: begin current_desc_valid = cmd_r.operand_desc[2].valid; current_desc_kind = cmd_r.operand_desc[2].kind; current_desc_base_addr = cmd_r.operand_desc[2].base_addr; current_desc_nbeats = cmd_r.operand_desc[2].nbeats; end
      4'd3: begin current_desc_valid = cmd_r.operand_desc[3].valid; current_desc_kind = cmd_r.operand_desc[3].kind; current_desc_base_addr = cmd_r.operand_desc[3].base_addr; current_desc_nbeats = cmd_r.operand_desc[3].nbeats; end
      4'd4: begin current_desc_valid = cmd_r.operand_desc[4].valid; current_desc_kind = cmd_r.operand_desc[4].kind; current_desc_base_addr = cmd_r.operand_desc[4].base_addr; current_desc_nbeats = cmd_r.operand_desc[4].nbeats; end
      4'd5: begin current_desc_valid = cmd_r.operand_desc[5].valid; current_desc_kind = cmd_r.operand_desc[5].kind; current_desc_base_addr = cmd_r.operand_desc[5].base_addr; current_desc_nbeats = cmd_r.operand_desc[5].nbeats; end
      4'd6: begin current_desc_valid = cmd_r.operand_desc[6].valid; current_desc_kind = cmd_r.operand_desc[6].kind; current_desc_base_addr = cmd_r.operand_desc[6].base_addr; current_desc_nbeats = cmd_r.operand_desc[6].nbeats; end
      4'd7: begin current_desc_valid = cmd_r.operand_desc[7].valid; current_desc_kind = cmd_r.operand_desc[7].kind; current_desc_base_addr = cmd_r.operand_desc[7].base_addr; current_desc_nbeats = cmd_r.operand_desc[7].nbeats; end
      4'd8: begin current_desc_valid = cmd_r.operand_desc[8].valid; current_desc_kind = cmd_r.operand_desc[8].kind; current_desc_base_addr = cmd_r.operand_desc[8].base_addr; current_desc_nbeats = cmd_r.operand_desc[8].nbeats; end
      default: begin end
    endcase
  end

  gbp_core_req_t core_cmd;
  operand_stream_beat_t core_operand;
  logic core_cmd_valid, core_cmd_ready;
  logic core_operand_valid, core_operand_ready;
  logic core_rsp_valid, core_rsp_ready;
  gbp_core_rsp_t core_rsp;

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

  logic wb_pending_r;
  logic omit_belief_residual_r;
  logic done_hold_valid_r;
  logic [31:0] done_node_id_r, done_factor_id_r, done_residual_r, done_min_pivot_r;
  logic [3:0] done_op_r;
  logic done_ctx_id_r, done_success_r, done_fail_r, done_regularized_r, done_nan_guard_r;
  logic done_degree_mismatch_r, done_stream_error_r;

  wire cmd_fire_w = cmd_valid_i && cmd_ready_o;
  wire core_rsp_fire_w = core_rsp_valid && core_rsp_ready;
  wire done_can_accept_w = !done_hold_valid_r || done_ready_i;
  wire wb_fire_w = wb_valid_o && wb_ready_i && done_can_accept_w;

  assign cmd_ready_o = !active_r && !wb_pending_r && !done_hold_valid_r;

  assign rd_req_valid_o     = rd_req_valid_r;
  assign rd_req_op_id_o     = rd_req_r.op_id;
  assign rd_req_op_o        = rd_req_r.op;
  assign rd_req_base_addr_o = rd_req_r.base_addr;
  assign rd_req_nbeats_o    = rd_req_r.nbeats;
  assign rd_req_kind_o      = rd_req_r.kind;

  always_comb begin
    core_cmd.op            = cmd_r.op;
    core_cmd.factor_type   = cmd_r.factor_type;
    core_cmd.dim_i         = cmd_r.dim_i;
    core_cmd.dim_o         = cmd_r.dim_o;
    core_cmd.direction     = cmd_r.direction;
    core_cmd.ctx_id        = cmd_r.ctx_id;
    core_cmd.op_id         = cmd_r.op_id;
    core_cmd.node_id       = cmd_r.node_id;
    core_cmd.factor_id     = cmd_r.factor_id;
    core_cmd.dst_addr      = cmd_r.dst_addr;
    core_cmd.aux_addr      = cmd_r.aux_addr;
    core_cmd.damping       = cmd_r.damping;
    core_cmd.diag_lambda   = cmd_r.diag_lambda;
    core_cmd.pivot_eps     = cmd_r.pivot_eps;
    core_cmd.regularize_en = cmd_r.regularize_en;
    core_cmd.degree        = cmd_r.degree;
  end

  always_comb begin
    core_operand.kind     = operand_stream_kind_e'(operand_kind_i);
    core_operand.ctx_id   = operand_ctx_id_i;
    core_operand.op_id    = operand_op_id_i;
    core_operand.beat_idx = operand_beat_idx_i;
    core_operand.last     = operand_last_i;
    for (int i = 0; i < OPERAND_STREAM_WIDTH; i++) begin
      core_operand.data[i] = operand_data_flat_i[i*32 +: 32];
    end
  end

  assign core_cmd_valid     = active_r && !cmd_sent_r;
  assign core_operand_valid = active_r && cmd_sent_r && operand_valid_i;
  assign operand_ready_o    = active_r && cmd_sent_r && core_operand_ready;

  logic [11:0] core_fma_req_valid, core_fma_rsp_valid;
  logic [2:0] core_fma_req_op [12], ba_fma_req_op [12];
  fp32_t core_fma_req_a [12], core_fma_req_b [12], core_fma_req_c [12];
  fp32_t core_fma_rsp_z [12];
  logic [7:0] core_aux_fma_req_valid, core_aux_fma_req_ready;
  logic [7:0] core_aux_fma_rsp_valid;
  logic [2:0] core_aux_fma_req_op [8];
  fp32_t core_aux_fma_req_a [8], core_aux_fma_req_b [8];
  fp32_t core_aux_fma_req_c [8], core_aux_fma_rsp_z [8];
  fp32_t ba_fma_req_a [12], ba_fma_req_b [12], ba_fma_req_c [12];
  fp32_t ba_fma_rsp_z [12];
  logic [7:0] ba_fma_req_tag [12], ba_fma_rsp_tag [12];
  logic core_div_req_valid, core_div_req_ready, core_div_rsp_valid;
  fp32_t core_div_req_a, core_div_req_b, core_div_rsp_z;

  always_comb begin
    for (int lane = 0; lane < 12; lane++) begin
      ba_fma_req_op[lane] = ba_fma_op_flat_i[lane*3 +: 3];
      ba_fma_req_a[lane] = ba_fma_a_flat_i[lane*32 +: 32];
      ba_fma_req_b[lane] = ba_fma_b_flat_i[lane*32 +: 32];
      ba_fma_req_c[lane] = ba_fma_c_flat_i[lane*32 +: 32];
      ba_fma_req_tag[lane] = ba_fma_tag_flat_i[lane*8 +: 8];
      ba_fma_z_flat_o[lane*32 +: 32] = ba_fma_rsp_z[lane];
      ba_fma_tag_flat_o[lane*8 +: 8] = ba_fma_rsp_tag[lane];
    end
  end

  gbp_shared_fp_fabric #(
      .PHYSICAL_FMA_LANES(PHYSICAL_FMA_LANES_P)
  ) u_shared_fp_fabric (
      .clk_i(clk_i), .reset_i(reset_i),
      .core_fma_valid_i(core_fma_req_valid),
      .core_fma_op_i(core_fma_req_op), .core_fma_a_i(core_fma_req_a),
      .core_fma_b_i(core_fma_req_b), .core_fma_c_i(core_fma_req_c),
      .core_fma_valid_o(core_fma_rsp_valid), .core_fma_z_o(core_fma_rsp_z),
      .aux_fma_valid_i(core_aux_fma_req_valid),
      .aux_fma_ready_o(core_aux_fma_req_ready),
      .aux_fma_op_i(core_aux_fma_req_op),
      .aux_fma_a_i(core_aux_fma_req_a),
      .aux_fma_b_i(core_aux_fma_req_b),
      .aux_fma_c_i(core_aux_fma_req_c),
      .aux_fma_valid_o(core_aux_fma_rsp_valid),
      .aux_fma_z_o(core_aux_fma_rsp_z),
      .ba_fma_valid_i(ba_fma_valid_i), .ba_fma_ready_o(ba_fma_ready_o),
      .ba_fma_op_i(ba_fma_req_op), .ba_fma_a_i(ba_fma_req_a),
      .ba_fma_b_i(ba_fma_req_b), .ba_fma_c_i(ba_fma_req_c),
      .ba_fma_tag_i(ba_fma_req_tag), .ba_fma_valid_o(ba_fma_valid_o),
      .ba_fma_z_o(ba_fma_rsp_z), .ba_fma_tag_o(ba_fma_rsp_tag),
      .core_div_valid_i(core_div_req_valid), .core_div_ready_o(core_div_req_ready),
      .core_div_sqrt_i(1'b0), .core_div_a_i(core_div_req_a),
      .core_div_b_i(core_div_req_b), .core_div_valid_o(core_div_rsp_valid),
      .core_div_z_o(core_div_rsp_z), .ba_div_valid_i(ba_div_valid_i),
      .ba_div_ready_o(ba_div_ready_o), .ba_div_sqrt_i(ba_div_sqrt_i),
      .ba_div_a_i(ba_div_a_i), .ba_div_b_i(ba_div_b_i),
      .ba_div_tag_i(ba_div_tag_i), .ba_div_valid_o(ba_div_valid_o),
      .ba_div_z_o(ba_div_z_o), .ba_div_tag_o(ba_div_tag_o)
  );

  gbp_compute_core #(
      .EXTERNAL_LDLT_P(1'b0),
      .EXTERNAL_SHARED_ARITH_P(1'b1)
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
      .belief_msg_phase_o(belief_msg_phase_o),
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
      .ext_ldlt_rsp_min_pivot_i('0),
      .shared_fma_valid_o(core_fma_req_valid),
      .shared_fma_op_o(core_fma_req_op),
      .shared_fma_a_o(core_fma_req_a),
      .shared_fma_b_o(core_fma_req_b),
      .shared_fma_c_o(core_fma_req_c),
      .shared_fma_valid_i(core_fma_rsp_valid),
      .shared_fma_z_i(core_fma_rsp_z),
      .shared_aux_fma_valid_o(core_aux_fma_req_valid),
      .shared_aux_fma_ready_i(core_aux_fma_req_ready),
      .shared_aux_fma_op_o(core_aux_fma_req_op),
      .shared_aux_fma_a_o(core_aux_fma_req_a),
      .shared_aux_fma_b_o(core_aux_fma_req_b),
      .shared_aux_fma_c_o(core_aux_fma_req_c),
      .shared_aux_fma_valid_i(core_aux_fma_rsp_valid),
      .shared_aux_fma_z_i(core_aux_fma_rsp_z),
      .shared_div_valid_o(core_div_req_valid),
      .shared_div_ready_i(core_div_req_ready),
      .shared_div_a_o(core_div_req_a),
      .shared_div_b_o(core_div_req_b),
      .shared_div_valid_i(core_div_rsp_valid),
      .shared_div_z_i(core_div_rsp_z)
  );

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

  assign wb_valid_o = wbp_wb_valid && wb_pending_r && done_can_accept_w;
  assign wb_addr_o = wbp_addr;
  // BA records have no residual slot. A failed solve has no valid mu either,
  // so stop after eta/Lambda and retain the previous persistent mean.
  assign wb_nwords_o = omit_belief_residual_r
                     ? ((wbp_fail || wbp_nan_guard)
                        ? 16'(E(dim_to_val(cmd_r.dim_i)))
                        : (wbp_nwords - 16'd1))
                     : wbp_nwords;
  assign wb_kind_o = wbp_kind;
  assign wb_payload_flat_o = wbp_payload_flat;
  assign wb_fail_o = wbp_fail;
  assign wb_regularized_o = wbp_regularized;
  assign wb_nan_guard_o = wbp_nan_guard;
  assign wbp_wb_ready = wb_ready_i && wb_pending_r && done_can_accept_w;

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
      active_r <= 1'b0;
      cmd_sent_r <= 1'b0;
      desc_done_r <= 1'b0;
      desc_idx_r <= '0;
      rd_req_valid_r <= 1'b0;
      wb_pending_r <= 1'b0;
      omit_belief_residual_r <= 1'b0;
      done_hold_valid_r <= 1'b0;
      done_node_id_r <= '0;
      done_factor_id_r <= '0;
      done_op_r <= '0;
      done_ctx_id_r <= '0;
      done_success_r <= 1'b0;
      done_fail_r <= 1'b0;
      done_regularized_r <= 1'b0;
      done_nan_guard_r <= 1'b0;
      done_degree_mismatch_r <= 1'b0;
      done_stream_error_r <= 1'b0;
      done_residual_r <= '0;
      done_min_pivot_r <= '0;
    end else begin
      if (done_hold_valid_r && done_ready_i) begin
        done_hold_valid_r <= 1'b0;
      end

      if (cmd_fire_w) begin
        cmd_r <= cmd_i;
        omit_belief_residual_r <= cmd_omit_belief_residual_i;
        active_r <= 1'b1;
        cmd_sent_r <= 1'b0;
        desc_done_r <= 1'b0;
        desc_idx_r <= '0;
      end

      if (core_cmd_valid && core_cmd_ready) begin
        cmd_sent_r <= 1'b1;
      end

      if (rd_req_valid_r && rd_req_ready_i) begin
        rd_req_valid_r <= 1'b0;
        if (desc_idx_r >= 4'(DESC_COUNT-1)) begin
          desc_idx_r <= 4'(DESC_COUNT);
          desc_done_r <= 1'b1;
        end else begin
          desc_idx_r <= desc_idx_r + 4'd1;
        end
      end else if (active_r && cmd_sent_r && !desc_done_r && !rd_req_valid_r) begin
        if (desc_idx_r >= 4'(DESC_COUNT)) begin
          desc_done_r <= 1'b1;
        end else if (current_desc_valid) begin
          rd_req_valid_r <= 1'b1;
          rd_req_r.op_id <= cmd_r.op_id;
          rd_req_r.op <= cmd_r.op;
          rd_req_r.base_addr <= current_desc_base_addr;
          rd_req_r.nbeats <= current_desc_nbeats;
          rd_req_r.kind <= current_desc_kind;
        end else if (desc_idx_r >= 4'(DESC_COUNT-1)) begin
          desc_idx_r <= 4'(DESC_COUNT);
          desc_done_r <= 1'b1;
        end else begin
          desc_idx_r <= desc_idx_r + 4'd1;
        end
      end

      if (core_rsp_fire_w) begin
        active_r <= 1'b0;
        cmd_sent_r <= 1'b0;
        desc_done_r <= 1'b1;
        rd_req_valid_r <= 1'b0;
        wb_pending_r <= 1'b1;
        done_node_id_r <= cmd_r.node_id;
        done_factor_id_r <= cmd_r.factor_id;
        done_op_r <= cmd_r.op;
        done_ctx_id_r <= cmd_r.ctx_id;
        done_degree_mismatch_r <= core_rsp.degree_mismatch;
        done_stream_error_r <= core_rsp.stream_error;
        done_residual_r <= core_rsp.belief_result.residual;
        done_min_pivot_r <= core_rsp.min_pivot;
      end

      if (wb_fire_w) begin
        wb_pending_r <= 1'b0;
        done_hold_valid_r <= 1'b1;
        done_success_r <= !wbp_fail;
        done_fail_r <= wbp_fail;
        done_regularized_r <= wbp_regularized;
        done_nan_guard_r <= wbp_nan_guard;
      end
    end
  end

endmodule
