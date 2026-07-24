// gbp_compute_core.sv
// GBP Compute Core v0.7 — top-level compute core
// Receives assembled operand beats and produces packed result packets.
// Source: docs/gbp_pe/08_NEW_COMPUTE_UNIT.md §8

module gbp_compute_core
  import gbp_op_pkg::*;
#(
    parameter bit EXTERNAL_LDLT_P = 1'b0,
    parameter bit EXTERNAL_SHARED_ARITH_P = 1'b0
)
(
    input  logic clk_i,
    input  logic reset_i,

    // Command channel
    input  logic          cmd_valid_i,
    output logic          cmd_ready_o,
    input  gbp_core_req_t cmd_i,

    // Operand stream channel
    input  logic                 operand_valid_i,
    output logic                 operand_ready_o,
    input  operand_stream_beat_t operand_i,

    // Response channel
    output logic          rsp_valid_o,
    input  logic          rsp_ready_i,
    output gbp_core_rsp_t rsp_o,

    // High-degree belief clients may append message descriptors only after
    // the prior has reached the belief-message phase.
    output logic          belief_msg_phase_o,

    // Optional external LDLT solve port.  When EXTERNAL_LDLT_P=0 these
    // ports are unused and the core instantiates its own solver.  When
    // EXTERNAL_LDLT_P=1 the wrapper owns the solver and arbitrates requests
    // from multiple command slots.
    output logic                                    ext_ldlt_req_valid_o,
    input  logic                                    ext_ldlt_req_ready_i,
    output gbp_dim_e                                ext_ldlt_req_dim_o,
    output logic [2:0]                              ext_ldlt_req_nrhs_o,
    output logic [GBP_MAX_PACKED_VAR*32-1:0]        ext_ldlt_req_A_flat_o,
    output logic [GBP_MAX_VAR_DIM*GBP_MAX_RHS*32-1:0] ext_ldlt_req_B_flat_o,
    output logic [31:0]                             ext_ldlt_req_diag_lambda_o,
    output logic [31:0]                             ext_ldlt_req_pivot_eps_o,
    output logic                                    ext_ldlt_req_regularize_en_o,
    input  logic                                    ext_ldlt_rsp_valid_i,
    output logic                                    ext_ldlt_rsp_ready_o,
    input  logic [GBP_MAX_VAR_DIM*GBP_MAX_RHS*32-1:0] ext_ldlt_rsp_X_flat_i,
    input  logic                                    ext_ldlt_rsp_fail_i,
    input  logic                                    ext_ldlt_rsp_regularized_i,
    input  logic                                    ext_ldlt_rsp_nan_guard_i,
    input  logic [31:0]                             ext_ldlt_rsp_min_pivot_i,

    output logic [11:0] shared_fma_valid_o,
    output logic [2:0] shared_fma_op_o [12],
    output fp32_t shared_fma_a_o [12],
    output fp32_t shared_fma_b_o [12],
    output fp32_t shared_fma_c_o [12],
    input logic [11:0] shared_fma_valid_i,
    input fp32_t shared_fma_z_i [12],
    output logic [7:0] shared_aux_fma_valid_o,
    input logic [7:0] shared_aux_fma_ready_i,
    output logic [2:0] shared_aux_fma_op_o [8],
    output fp32_t shared_aux_fma_a_o [8],
    output fp32_t shared_aux_fma_b_o [8],
    output fp32_t shared_aux_fma_c_o [8],
    input logic [7:0] shared_aux_fma_valid_i,
    input fp32_t shared_aux_fma_z_i [8],
    output logic shared_div_valid_o,
    input logic shared_div_ready_i,
    output fp32_t shared_div_a_o,
    output fp32_t shared_div_b_o,
    input logic shared_div_valid_i,
    input fp32_t shared_div_z_i
);

  // ----------------------------------------------------------
  // Latched command and decode
  // ----------------------------------------------------------
  gbp_core_req_t cmd_r;

  // Flatten unpacked operand data array for submodules that expect a bus
  logic [OPERAND_STREAM_WIDTH*32-1:0] operand_data_flat;
  always_comb begin
    for (int i = 0; i < OPERAND_STREAM_WIDTH; i++)
      operand_data_flat[i*32 +: 32] = operand_i.data[i];
  end

  // Flatten mu_old register for belief_result_builder
  logic [GBP_MAX_VAR_DIM*32-1:0] mu_old_flat;
  always_comb begin
    for (int i = 0; i < GBP_MAX_VAR_DIM; i++)
      mu_old_flat[i*32 +: 32] = mu_old_r[i];
  end

  logic        is_msg_r, is_belief_r;
  logic [2:0]  dim_i_val_r, dim_o_val_r;
  logic [4:0]  e_i_r, e_o_r, p_i_r, p_o_r;
  logic [2:0]  nrhs_r;
  logic        legal_r;

  // Combinational decode of current/latched command
  logic        dec_is_msg, dec_is_belief, dec_legal;
  logic [2:0]  dec_dim_i_val, dec_dim_o_val;
  logic [4:0]  dec_e_i, dec_e_o, dec_p_i, dec_p_o;
  logic [2:0]  dec_nrhs;

  op_decoder u_dec (
      .cmd_op_i          (cmd_i.op),
      .cmd_factor_type_i (cmd_i.factor_type),
      .cmd_dim_i_i       (cmd_i.dim_i),
      .cmd_dim_o_i       (cmd_i.dim_o),
      .cmd_direction_i   (cmd_i.direction),
      .is_msg_o          (dec_is_msg),
      .is_belief_o       (dec_is_belief),
      .is_relin_o        (),
      .is_robust_o       (),
      .dim_i_val_o       (dec_dim_i_val),
      .dim_o_val_o       (dec_dim_o_val),
      .e_i_o             (dec_e_i),
      .e_o_o             (dec_e_o),
      .p_i_o             (dec_p_i),
      .p_o_o             (dec_p_o),
      .nrhs_o            (dec_nrhs),
      .legal_o           (dec_legal),
      .illegal_dim_o     (),
      .illegal_factor_o  (),
      .illegal_op_o      ()
  );

  // ----------------------------------------------------------
  // FSM
  // ----------------------------------------------------------
  typedef enum logic [4:0] {
    ST_IDLE,
    ST_RSP,
    // OP_MSG_F2V path
    ST_MSG_M1_STATIC,
    ST_MSG_M2_CAVITY,
    ST_MSG_M3_RHS,
    ST_MSG_M4_SOLVE,
    ST_MSG_M5_SCHUR,
    ST_MSG_M6_DAMP, // Reserved encoding; production damping is fused in Schur.
    // OP_BELIEF path
    ST_BEL_B1_PRIOR,
    ST_BEL_B2_MSG,
    ST_BEL_B3_ADAPT,
    ST_BEL_B4_SOLVE,
    ST_BEL_B5_RESULT
  } state_e;

  state_e state_r, state_1d_r;

  assign belief_msg_phase_o = (state_r == ST_BEL_B2_MSG);

  always_ff @(posedge clk_i) begin
    if (reset_i) begin
      state_1d_r <= ST_IDLE;
    end else begin
      state_1d_r <= state_r;
    end
  end

  // One-cycle entry pulses for modules that need them
  logic ow_start, cav_start;
  assign ow_start  = (state_r == ST_MSG_M1_STATIC) && (state_1d_r != ST_MSG_M1_STATIC);
  assign cav_start = (state_r == ST_MSG_M2_CAVITY) && (state_1d_r != ST_MSG_M2_CAVITY);

  // ----------------------------------------------------------
  // Status / result registers
  // ----------------------------------------------------------
  logic        rsp_fail_r, rsp_regularized_r, rsp_nan_guard_r;
  logic        rsp_degree_mismatch_r, rsp_stream_error_r;
  logic [31:0] rsp_min_pivot_r;

  logic [31:0] msg_eta_r [GBP_MAX_VAR_DIM];
  logic [31:0] msg_L_r   [GBP_MAX_PACKED_VAR];

  logic [31:0] bel_eta_r     [GBP_MAX_VAR_DIM];
  logic [31:0] bel_L_r       [GBP_MAX_PACKED_VAR];
  logic [31:0] bel_mu_r      [GBP_MAX_VAR_DIM];
  logic [31:0] bel_residual_r;
  logic [31:0] mu_old_r      [GBP_MAX_VAR_DIM];

  // ----------------------------------------------------------
  // Submodules
  // ----------------------------------------------------------

  // Operand window (active-low reset)
  logic ow_load_valid, ow_load_ready, ow_static_valid, ow_clear;
  logic [GBP_MAX_VAR_DIM*32-1:0]                ow_eta_flat;
  logic [GBP_MAX_PACKED_VAR*32-1:0]             ow_L_ii_flat;
  logic [GBP_MAX_VAR_DIM*GBP_MAX_VAR_DIM*32-1:0] ow_L_io_flat;
  logic [GBP_MAX_VAR_DIM*32-1:0]                ow_old_eta_flat;
  logic [GBP_MAX_PACKED_VAR*32-1:0]             ow_old_L_flat;

  operand_window u_ow (
      .clk_i              (clk_i),
      .rst_n_i            (~reset_i),
      .dim_i_i            (cmd_r.dim_i),
      .dim_o_i            (cmd_r.dim_o),
      .start_i            (ow_start),
      .load_valid_i       (ow_load_valid),
      .load_ready_o       (ow_load_ready),
      .load_kind_i        (operand_i.kind),
      .load_data_flat_i   (operand_data_flat),
      .load_last_i        (operand_i.last),
      .msg_dim_i_o        (),
      .msg_dim_o_o        (),
      .msg_eta_flat_o     (ow_eta_flat),
      .msg_L_ii_flat_o    (ow_L_ii_flat),
      .msg_L_io_flat_o    (ow_L_io_flat),
      .msg_old_eta_flat_o (ow_old_eta_flat),
      .msg_old_L_flat_o   (ow_old_L_flat),
      .msg_static_valid_o (ow_static_valid),
      .clear_i            (ow_clear)
  );

  // Cavity builder
  logic cav_start_valid, cav_start_ready, cav_beat_valid, cav_beat_ready;
  logic cav_valid, cav_ready;
  logic [GBP_MAX_VAR_DIM*32-1:0]    cav_eta_flat;
  logic [GBP_MAX_PACKED_VAR*32-1:0] cav_L_flat;
  logic cav_stream_error;
  logic [7:0] cav_aux_valid, cav_aux_ready, cav_aux_rsp_valid;
  logic [2:0] cav_aux_op [8];
  fp32_t cav_aux_a [8], cav_aux_b [8], cav_aux_c [8], cav_aux_z [8];

  cavity_builder #(
      .EXTERNAL_SHARED_ARITH_P(EXTERNAL_SHARED_ARITH_P)
  ) u_cav (
      .clk_i              (clk_i),
      .reset_i            (reset_i),
      .dim_o_i            (cmd_r.dim_o),
      .start_valid_i      (cav_start_valid),
      .start_ready_o      (cav_start_ready),
      .beat_valid_i       (cav_beat_valid),
      .beat_ready_o       (cav_beat_ready),
      .beat_kind_i        (operand_i.kind),
      .beat_data_flat_i   (operand_data_flat),
      .beat_last_i        (operand_i.last),
      .cav_valid_o        (cav_valid),
      .cav_ready_i        (cav_ready),
      .cav_eta_flat_o     (cav_eta_flat),
      .cav_L_flat_o       (cav_L_flat),
      .stream_error_o     (cav_stream_error),
      .shared_fma_valid_o (cav_aux_valid),
      .shared_fma_ready_i (cav_aux_ready),
      .shared_fma_op_o    (cav_aux_op),
      .shared_fma_a_o     (cav_aux_a),
      .shared_fma_b_o     (cav_aux_b),
      .shared_fma_c_o     (cav_aux_c),
      .shared_fma_valid_i (cav_aux_rsp_valid),
      .shared_fma_z_i     (cav_aux_z)
  );

  // RHS builder (combinational)
  logic [2:0] rhs_nrhs;
  logic [GBP_MAX_VAR_DIM*GBP_MAX_RHS*32-1:0] rhs_B_flat;

  rhs_builder_for_message u_rhs (
      .dim_i_i          (cmd_r.dim_i),
      .dim_o_i          (cmd_r.dim_o),
      .L_io_dense_flat_i(ow_L_io_flat),
      .cav_eta_flat_i   (cav_eta_flat),
      .nrhs_o           (rhs_nrhs),
      .B_flat_o         (rhs_B_flat)
  );

  // LDLT solver
  logic ldlt_req_valid, ldlt_req_ready;
  logic ldlt_rsp_valid, ldlt_rsp_ready;
  logic [GBP_MAX_VAR_DIM*GBP_MAX_RHS*32-1:0] ldlt_X_flat;
  logic        ldlt_fail, ldlt_regularized, ldlt_nan_guard;
  logic [31:0] ldlt_min_pivot;
  logic [GBP_MAX_VAR_DIM*GBP_MAX_RHS*32-1:0] ldlt_X_hold_r;
  logic        ldlt_fail_hold_r, ldlt_regularized_hold_r, ldlt_nan_guard_hold_r;
  logic [31:0] ldlt_min_pivot_hold_r;
  logic int_ldlt_req_ready;
  logic int_ldlt_rsp_valid;
  logic [GBP_MAX_VAR_DIM*GBP_MAX_RHS*32-1:0] int_ldlt_X_flat;
  logic        int_ldlt_fail, int_ldlt_regularized, int_ldlt_nan_guard;
  logic [31:0] int_ldlt_min_pivot;

  logic [7:0] ldlt_fma_req_valid, ldlt_fma_rsp_valid;
  logic [2:0] ldlt_fma_req_op [8];
  fp32_t ldlt_fma_req_a [8], ldlt_fma_req_b [8], ldlt_fma_req_c [8];
  fp32_t ldlt_fma_rsp_z [8];
  logic [7:0] ldlt_aux_valid, ldlt_aux_ready, ldlt_aux_rsp_valid;
  logic [2:0] ldlt_aux_op [8];
  fp32_t ldlt_aux_a [8], ldlt_aux_b [8], ldlt_aux_c [8], ldlt_aux_z [8];
  logic [7:0] acc_aux_valid, acc_aux_ready, acc_aux_rsp_valid;
  logic [2:0] acc_aux_op [8];
  fp32_t acc_aux_a [8], acc_aux_b [8], acc_aux_c [8], acc_aux_z [8];
  logic brb_aux_valid, brb_aux_ready, brb_aux_rsp_valid;
  logic [2:0] brb_aux_op;
  fp32_t brb_aux_a, brb_aux_b, brb_aux_c, brb_aux_z;
  logic ldlt_div_req_valid, ldlt_div_req_ready, ldlt_div_rsp_valid;
  fp32_t ldlt_div_req_a, ldlt_div_req_b, ldlt_div_rsp_z;

  logic [8:0] schur_fma_req_valid, schur_fma_rsp_valid;
  logic [2:0] schur_fma_req_op [9];
  fp32_t schur_fma_req_a [9], schur_fma_req_b [9], schur_fma_req_c [9];
  fp32_t schur_fma_rsp_z [9];

  always_comb begin
    shared_fma_valid_o = '0;
    for (int lane = 0; lane < 12; lane++) begin
      shared_fma_op_o[lane] = '0;
      shared_fma_a_o[lane] = '0;
      shared_fma_b_o[lane] = '0;
      shared_fma_c_o[lane] = '0;
    end
    ldlt_fma_rsp_valid = '0;
    schur_fma_rsp_valid = '0;
    for (int lane = 0; lane < 8; lane++) ldlt_fma_rsp_z[lane] = '0;
    for (int lane = 0; lane < 9; lane++) schur_fma_rsp_z[lane] = '0;

    if (state_r == ST_MSG_M5_SCHUR) begin
      // LDLT is idle in this phase.  Reuse lanes 0..8 for one 27-output Schur
      // batch and leave lanes 9..11 available to the BA front end.
      for (int lane = 0; lane < 9; lane++) begin
        shared_fma_valid_o[lane] = schur_fma_req_valid[lane];
        shared_fma_op_o[lane] = schur_fma_req_op[lane];
        shared_fma_a_o[lane] = schur_fma_req_a[lane];
        shared_fma_b_o[lane] = schur_fma_req_b[lane];
        shared_fma_c_o[lane] = schur_fma_req_c[lane];
        schur_fma_rsp_valid[lane] = shared_fma_valid_i[lane];
        schur_fma_rsp_z[lane] = shared_fma_z_i[lane];
      end
    end else begin
      for (int lane = 0; lane < 8; lane++) begin
        shared_fma_valid_o[lane] = ldlt_fma_req_valid[lane];
        shared_fma_op_o[lane] = ldlt_fma_req_op[lane];
        shared_fma_a_o[lane] = ldlt_fma_req_a[lane];
        shared_fma_b_o[lane] = ldlt_fma_req_b[lane];
        shared_fma_c_o[lane] = ldlt_fma_req_c[lane];
        ldlt_fma_rsp_valid[lane] = shared_fma_valid_i[lane];
        ldlt_fma_rsp_z[lane] = shared_fma_z_i[lane];
      end
    end
  end

  // The common core is single issue, so only one of these converted
  // add/multiply clients is active at a time. Keep the logical lane number
  // unchanged and let the outer fabric place accepted requests on any
  // unclaimed physical FMA lane.
  always_comb begin
    shared_aux_fma_valid_o = '0;
    // Ready must not depend on valid.  The cavity, accumulator, and LDLT
    // vector paths first check that every required lane is ready and only
    // then assert their request valids.
    cav_aux_ready = shared_aux_fma_ready_i;
    acc_aux_ready = shared_aux_fma_ready_i;
    ldlt_aux_ready = shared_aux_fma_ready_i;
    brb_aux_ready = shared_aux_fma_ready_i[0];
    cav_aux_rsp_valid = shared_aux_fma_valid_i;
    acc_aux_rsp_valid = shared_aux_fma_valid_i;
    ldlt_aux_rsp_valid = shared_aux_fma_valid_i;
    brb_aux_rsp_valid = shared_aux_fma_valid_i[0];
    brb_aux_z = shared_aux_fma_z_i[0];
    for (int lane = 0; lane < 8; lane++) begin
      shared_aux_fma_op_o[lane] = '0;
      shared_aux_fma_a_o[lane] = '0;
      shared_aux_fma_b_o[lane] = '0;
      shared_aux_fma_c_o[lane] = '0;
      cav_aux_z[lane] = shared_aux_fma_z_i[lane];
      acc_aux_z[lane] = shared_aux_fma_z_i[lane];
      ldlt_aux_z[lane] = shared_aux_fma_z_i[lane];
      if (cav_aux_valid[lane]) begin
        shared_aux_fma_valid_o[lane] = 1'b1;
        shared_aux_fma_op_o[lane] = cav_aux_op[lane];
        shared_aux_fma_a_o[lane] = cav_aux_a[lane];
        shared_aux_fma_b_o[lane] = cav_aux_b[lane];
        shared_aux_fma_c_o[lane] = cav_aux_c[lane];
      end else if (acc_aux_valid[lane]) begin
        shared_aux_fma_valid_o[lane] = 1'b1;
        shared_aux_fma_op_o[lane] = acc_aux_op[lane];
        shared_aux_fma_a_o[lane] = acc_aux_a[lane];
        shared_aux_fma_b_o[lane] = acc_aux_b[lane];
        shared_aux_fma_c_o[lane] = acc_aux_c[lane];
      end else if ((lane == 0) && brb_aux_valid) begin
        shared_aux_fma_valid_o[lane] = 1'b1;
        shared_aux_fma_op_o[lane] = brb_aux_op;
        shared_aux_fma_a_o[lane] = brb_aux_a;
        shared_aux_fma_b_o[lane] = brb_aux_b;
        shared_aux_fma_c_o[lane] = brb_aux_c;
      end else if (ldlt_aux_valid[lane]) begin
        shared_aux_fma_valid_o[lane] = 1'b1;
        shared_aux_fma_op_o[lane] = ldlt_aux_op[lane];
        shared_aux_fma_a_o[lane] = ldlt_aux_a[lane];
        shared_aux_fma_b_o[lane] = ldlt_aux_b[lane];
        shared_aux_fma_c_o[lane] = ldlt_aux_c[lane];
      end
    end
  end

  assign shared_div_valid_o = ldlt_div_req_valid;
  assign shared_div_a_o = ldlt_div_req_a;
  assign shared_div_b_o = ldlt_div_req_b;
  assign ldlt_div_req_ready = shared_div_ready_i;
  assign ldlt_div_rsp_valid = shared_div_valid_i;
  assign ldlt_div_rsp_z = shared_div_z_i;

  logic [2:0]                                  bsa_req_nrhs_o;
  logic [GBP_MAX_PACKED_VAR*32-1:0]            bsa_A_flat;
  logic [GBP_MAX_VAR_DIM*GBP_MAX_RHS*32-1:0]   bsa_B_flat;

  // LDLT request muxing between message and belief paths
  gbp_dim_e                              ldlt_req_dim;
  logic [2:0]                            ldlt_req_nrhs;
  logic [GBP_MAX_PACKED_VAR*32-1:0]      ldlt_req_A_flat;
  logic [GBP_MAX_VAR_DIM*GBP_MAX_RHS*32-1:0] ldlt_req_B_flat;
  fp32_t ldlt_req_diag_lambda;

  always_comb begin
    if (is_belief_r) begin
      ldlt_req_dim     = cmd_r.dim_i;
      ldlt_req_nrhs    = bsa_req_nrhs_o;
      ldlt_req_A_flat  = bsa_A_flat;
      ldlt_req_B_flat  = bsa_B_flat;
    end else begin
      ldlt_req_dim     = cmd_r.dim_o;
      ldlt_req_nrhs    = rhs_nrhs;
      ldlt_req_A_flat  = cav_L_flat;
      ldlt_req_B_flat  = rhs_B_flat;
    end
  end

  assign ldlt_req_diag_lambda = cmd_r.diag_lambda;

  assign ext_ldlt_req_valid_o        = ldlt_req_valid;
  assign ext_ldlt_req_dim_o          = ldlt_req_dim;
  assign ext_ldlt_req_nrhs_o         = ldlt_req_nrhs;
  assign ext_ldlt_req_A_flat_o       = ldlt_req_A_flat;
  assign ext_ldlt_req_B_flat_o       = ldlt_req_B_flat;
  assign ext_ldlt_req_diag_lambda_o  = ldlt_req_diag_lambda;
  assign ext_ldlt_req_pivot_eps_o    = cmd_r.pivot_eps;
  assign ext_ldlt_req_regularize_en_o= cmd_r.regularize_en;
  assign ext_ldlt_rsp_ready_o        = ldlt_rsp_ready;

  generate
    if (EXTERNAL_LDLT_P) begin : gen_external_ldlt
      assign ldlt_req_ready   = ext_ldlt_req_ready_i;
      assign ldlt_rsp_valid   = ext_ldlt_rsp_valid_i;
      assign ldlt_X_flat      = ext_ldlt_rsp_X_flat_i;
      assign ldlt_fail        = ext_ldlt_rsp_fail_i;
      assign ldlt_regularized = ext_ldlt_rsp_regularized_i;
      assign ldlt_nan_guard   = ext_ldlt_rsp_nan_guard_i;
      assign ldlt_min_pivot   = ext_ldlt_rsp_min_pivot_i;

      assign int_ldlt_req_ready   = 1'b0;
      assign int_ldlt_rsp_valid   = 1'b0;
      assign int_ldlt_X_flat      = '0;
      assign int_ldlt_fail        = 1'b0;
      assign int_ldlt_regularized = 1'b0;
      assign int_ldlt_nan_guard   = 1'b0;
      assign int_ldlt_min_pivot   = '0;
      assign ldlt_aux_valid = '0;
      for (genvar lane = 0; lane < 8; lane++) begin : gen_no_ldlt_aux
        assign ldlt_aux_op[lane] = '0;
        assign ldlt_aux_a[lane] = '0;
        assign ldlt_aux_b[lane] = '0;
        assign ldlt_aux_c[lane] = '0;
      end
    end else begin : gen_internal_ldlt
      ldlt_solve_core #(
          .EXTERNAL_SHARED_ARITH_P(EXTERNAL_SHARED_ARITH_P)
      ) u_ldlt (
          .clk_i              (clk_i),
          .reset_i            (reset_i),
          .req_valid_i        (ldlt_req_valid),
          .req_ready_o        (int_ldlt_req_ready),
          .req_dim_i          (ldlt_req_dim),
          .req_nrhs_i         (ldlt_req_nrhs),
          .req_A_flat_i       (ldlt_req_A_flat),
          .req_B_flat_i       (ldlt_req_B_flat),
          .req_diag_lambda_i  (ldlt_req_diag_lambda),
          .req_pivot_eps_i    (cmd_r.pivot_eps),
          .req_regularize_en_i(cmd_r.regularize_en),
          .rsp_valid_o        (int_ldlt_rsp_valid),
          .rsp_ready_i        (ldlt_rsp_ready),
          .rsp_dim_o          (),
          .rsp_nrhs_o         (),
          .rsp_X_flat_o       (int_ldlt_X_flat),
          .rsp_fail_o         (int_ldlt_fail),
          .rsp_regularized_o  (int_ldlt_regularized),
          .rsp_nan_guard_o    (int_ldlt_nan_guard),
          .rsp_min_pivot_o    (int_ldlt_min_pivot),
          .shared_fma_valid_o (ldlt_fma_req_valid),
          .shared_fma_op_o    (ldlt_fma_req_op),
          .shared_fma_a_o     (ldlt_fma_req_a),
          .shared_fma_b_o     (ldlt_fma_req_b),
          .shared_fma_c_o     (ldlt_fma_req_c),
          .shared_fma_valid_i (ldlt_fma_rsp_valid),
          .shared_fma_z_i     (ldlt_fma_rsp_z),
          .shared_aux_fma_valid_o(ldlt_aux_valid),
          .shared_aux_fma_ready_i(ldlt_aux_ready),
          .shared_aux_fma_op_o(ldlt_aux_op),
          .shared_aux_fma_a_o(ldlt_aux_a),
          .shared_aux_fma_b_o(ldlt_aux_b),
          .shared_aux_fma_c_o(ldlt_aux_c),
          .shared_aux_fma_valid_i(ldlt_aux_rsp_valid),
          .shared_aux_fma_z_i(ldlt_aux_z),
          .shared_div_valid_o (ldlt_div_req_valid),
          .shared_div_ready_i (ldlt_div_req_ready),
          .shared_div_a_o     (ldlt_div_req_a),
          .shared_div_b_o     (ldlt_div_req_b),
          .shared_div_valid_i (ldlt_div_rsp_valid),
          .shared_div_z_i     (ldlt_div_rsp_z)
      );

      assign ldlt_req_ready   = int_ldlt_req_ready;
      assign ldlt_rsp_valid   = int_ldlt_rsp_valid;
      assign ldlt_X_flat      = int_ldlt_X_flat;
      assign ldlt_fail        = int_ldlt_fail;
      assign ldlt_regularized = int_ldlt_regularized;
      assign ldlt_nan_guard   = int_ldlt_nan_guard;
      assign ldlt_min_pivot   = int_ldlt_min_pivot;
    end
  endgenerate

  // Schur update unit
  logic schur_valid_i, schur_ready_o, schur_valid_o, schur_ready_i;
  logic [GBP_MAX_VAR_DIM*32-1:0]    schur_eta_flat;
  logic [GBP_MAX_PACKED_VAR*32-1:0] schur_L_flat;
  logic schur_negative_diag, schur_invalid_ba;

  always_comb begin
    schur_negative_diag = 1'b0;
    unique case (cmd_r.dim_i)
      DIM_3: schur_negative_diag = schur_L_flat[0*32 + 31]
                                        || schur_L_flat[3*32 + 31]
                                        || schur_L_flat[5*32 + 31];
      DIM_6: schur_negative_diag = schur_L_flat[0*32 + 31]
                                        || schur_L_flat[6*32 + 31]
                                        || schur_L_flat[11*32 + 31]
                                        || schur_L_flat[15*32 + 31]
                                        || schur_L_flat[18*32 + 31]
                                        || schur_L_flat[20*32 + 31];
      default: schur_negative_diag = schur_L_flat[31];
    endcase
    schur_invalid_ba = (cmd_r.factor_type == FACTOR_BA) && schur_negative_diag;
  end

  schur_update_unit #(
      .EXTERNAL_SHARED_ARITH_P(EXTERNAL_SHARED_ARITH_P),
      .FUSED_DAMP_P(1'b1)
  ) u_schur (
      .clk_i              (clk_i),
      .reset_i            (reset_i),
      .valid_i            (schur_valid_i),
      .ready_o            (schur_ready_o),
      .dim_i_i            (cmd_r.dim_i),
      .dim_o_i            (cmd_r.dim_o),
      .factor_eta_flat_i  (ow_eta_flat),
      .factor_L_ii_flat_i (ow_L_ii_flat),
      .L_io_dense_flat_i  (ow_L_io_flat),
      .solve_X_flat_i     (ldlt_X_hold_r),
      .damping_i          (cmd_r.damping),
      // The BA image folds Region commit damping into the command coefficient.
      // Reuse it for Lambda so the retained fraction follows the image config.
      .lambda_damping_i   (cmd_r.damping),
      .old_msg_eta_flat_i (ow_old_eta_flat),
      .old_msg_L_flat_i   (ow_old_L_flat),
      .valid_o            (schur_valid_o),
      .ready_i            (schur_ready_i),
      .msg_eta_raw_flat_o (schur_eta_flat),
      .msg_L_raw_flat_o   (schur_L_flat),
      .shared_fma_valid_o (schur_fma_req_valid),
      .shared_fma_op_o    (schur_fma_req_op),
      .shared_fma_a_o     (schur_fma_req_a),
      .shared_fma_b_o     (schur_fma_req_b),
      .shared_fma_c_o     (schur_fma_req_c),
      .shared_fma_valid_i (schur_fma_rsp_valid),
      .shared_fma_z_i     (schur_fma_rsp_z)
  );

  // Belief operand unpacker
  logic bop_beat_valid, bop_beat_ready;
  logic bop_prior_valid, bop_prior_ready;
  logic bop_msg_valid, bop_msg_ready;
  logic bop_msg_last;
  logic [GBP_MAX_VAR_DIM*32-1:0]    bop_prior_eta_flat;
  logic [GBP_MAX_PACKED_VAR*32-1:0] bop_prior_L_flat;
  logic [GBP_MAX_VAR_DIM*32-1:0]    bop_prior_mu_old_flat;
  logic [GBP_MAX_VAR_DIM*32-1:0]    bop_msg_eta_flat;
  logic [GBP_MAX_PACKED_VAR*32-1:0] bop_msg_L_flat;
  logic bop_stream_error;

  belief_operand_unpacker u_bop (
      .clk_i                (clk_i),
      .reset_i              (reset_i),
      .dim_i                (cmd_r.dim_i),
      .degree_i             (cmd_r.degree),
      .op_id_i              (cmd_r.op_id),
      .beat_valid_i         (bop_beat_valid),
      .beat_ready_o         (bop_beat_ready),
      .beat_kind_i          (operand_i.kind),
      .beat_data_flat_i     (operand_data_flat),
      .beat_op_id_i         (operand_i.op_id),
      .beat_beat_idx_i      (operand_i.beat_idx),
      .beat_last_i          (operand_i.last),
      .prior_valid_o        (bop_prior_valid),
      .prior_ready_i        (bop_prior_ready),
      .prior_dim_o          (),
      .prior_degree_o       (),
      .prior_eta_flat_o     (bop_prior_eta_flat),
      .prior_L_flat_o       (bop_prior_L_flat),
      .prior_mu_old_flat_o  (bop_prior_mu_old_flat),
      .msg_valid_o          (bop_msg_valid),
      .msg_ready_i          (bop_msg_ready),
      .msg_dim_o            (),
      .msg_eta_flat_o       (bop_msg_eta_flat),
      .msg_L_flat_o         (bop_msg_L_flat),
      .msg_last_o           (bop_msg_last),
      .stream_error_o       (bop_stream_error)
  );

  // Packed accumulator
  logic acc_start_valid, acc_start_ready;
  logic acc_msg_valid, acc_msg_ready;
  logic acc_valid, acc_ready;
  logic [15:0] acc_msg_count;
  logic        acc_degree_mismatch;
  logic [GBP_MAX_VAR_DIM*32-1:0]    acc_eta_flat;
  logic [GBP_MAX_PACKED_VAR*32-1:0] acc_L_flat;
  packed_accumulator #(
      .EXTERNAL_SHARED_ARITH_P(EXTERNAL_SHARED_ARITH_P)
  ) u_acc (
      .clk_i              (clk_i),
      .reset_i            (reset_i),
      .start_valid_i      (acc_start_valid),
      .start_ready_o      (acc_start_ready),
      .dim_i              (cmd_r.dim_i),
      .prior_eta_flat_i   (bop_prior_eta_flat),
      .prior_L_flat_i     (bop_prior_L_flat),
      .degree_i           (cmd_r.degree),
      .msg_valid_i        (acc_msg_valid),
      .msg_ready_o        (acc_msg_ready),
      .msg_eta_flat_i     (bop_msg_eta_flat),
      .msg_L_flat_i       (bop_msg_L_flat),
      .msg_last_i         (bop_msg_last),
      .acc_valid_o        (acc_valid),
      .acc_ready_i        (acc_ready),
      .dim_o              (),
      .acc_eta_flat_o     (acc_eta_flat),
      .acc_L_flat_o       (acc_L_flat),
      .msg_count_o        (acc_msg_count),
      .degree_mismatch_o  (acc_degree_mismatch),
      .shared_fma_valid_o (acc_aux_valid),
      .shared_fma_ready_i (acc_aux_ready),
      .shared_fma_op_o    (acc_aux_op),
      .shared_fma_a_o     (acc_aux_a),
      .shared_fma_b_o     (acc_aux_b),
      .shared_fma_c_o     (acc_aux_c),
      .shared_fma_valid_i (acc_aux_rsp_valid),
      .shared_fma_z_i     (acc_aux_z)
  );

  // Belief solve adapter
  logic bsa_valid, bsa_ready;
  logic bsa_req_valid, bsa_req_ready;
  belief_solve_adapter u_bsa (
      .clk_i                   (clk_i),
      .reset_i                 (reset_i),
      .valid_i                 (bsa_valid),
      .ready_o                 (bsa_ready),
      .dim_i                   (cmd_r.dim_i),
      .acc_eta_flat_i          (acc_eta_flat),
      .acc_L_flat_i            (acc_L_flat),
      .diag_lambda_i           (cmd_r.diag_lambda),
      .pivot_eps_i             (cmd_r.pivot_eps),
      .regularize_en_i         (cmd_r.regularize_en),
      .solve_req_valid_o       (bsa_req_valid),
      .solve_req_ready_i       (bsa_req_ready),
      .solve_req_dim_o         (),
      .solve_req_nrhs_o        (bsa_req_nrhs_o),
      .solve_req_A_flat_o      (bsa_A_flat),
      .solve_req_B_flat_o      (bsa_B_flat),
      .solve_req_diag_lambda_o (),
      .solve_req_pivot_eps_o   (),
      .solve_req_regularize_en_o()
  );

  // Belief result builder
  logic brb_valid, brb_ready, brb_valid_o, brb_ready_i;
  logic [GBP_MAX_VAR_DIM*32-1:0]    brb_eta_flat;
  logic [GBP_MAX_PACKED_VAR*32-1:0] brb_L_flat;
  logic [GBP_MAX_VAR_DIM*32-1:0]    brb_mu_flat;
  logic [31:0] brb_residual;
  logic        brb_fail, brb_regularized, brb_nan_guard, brb_degree_mismatch;
  logic [31:0] brb_min_pivot;
  belief_result_builder #(
      .EXTERNAL_SHARED_ARITH_P(EXTERNAL_SHARED_ARITH_P)
  ) u_brb (
      .clk_i                     (clk_i),
      .reset_i                   (reset_i),
      .valid_i                   (brb_valid),
      .ready_o                   (brb_ready),
      .dim_i                     (cmd_r.dim_i),
      .acc_eta_flat_i            (acc_eta_flat),
      .acc_L_flat_i              (acc_L_flat),
      .mu_old_flat_i             (mu_old_flat),
      .solve_dim_i               (cmd_r.dim_i),
      .solve_X_flat_i            (ldlt_X_hold_r),
      .solve_fail_i              (ldlt_fail_hold_r),
      .solve_regularized_i       (ldlt_regularized_hold_r),
      .solve_nan_guard_i         (ldlt_nan_guard_hold_r),
      .solve_min_pivot_i         (ldlt_min_pivot_hold_r),
      .valid_o                   (brb_valid_o),
      .ready_i                   (brb_ready_i),
      .result_dim_o              (),
      .result_eta_flat_o         (brb_eta_flat),
      .result_L_flat_o           (brb_L_flat),
      .result_mu_flat_o          (brb_mu_flat),
      .result_residual_o         (brb_residual),
      .result_fail_o             (brb_fail),
      .result_regularized_o      (brb_regularized),
      .result_nan_guard_o        (brb_nan_guard),
      .result_degree_mismatch_o  (brb_degree_mismatch),
      .result_min_pivot_o        (brb_min_pivot),
      .shared_fma_valid_o        (brb_aux_valid),
      .shared_fma_ready_i        (brb_aux_ready),
      .shared_fma_op_o           (brb_aux_op),
      .shared_fma_a_o            (brb_aux_a),
      .shared_fma_b_o            (brb_aux_b),
      .shared_fma_c_o            (brb_aux_c),
      .shared_fma_valid_i        (brb_aux_rsp_valid),
      .shared_fma_z_i            (brb_aux_z)
  );

  // ----------------------------------------------------------
  // Output response assembly
  // ----------------------------------------------------------
  always_comb begin
    rsp_o.op               = cmd_r.op;
    rsp_o.ctx_id           = cmd_r.ctx_id;
    rsp_o.op_id            = cmd_r.op_id;
    rsp_o.dst_addr         = cmd_r.dst_addr;
    rsp_o.aux_addr         = cmd_r.aux_addr;
    rsp_o.node_id          = cmd_r.node_id;
    rsp_o.factor_id        = cmd_r.factor_id;

    rsp_o.fail             = rsp_fail_r;
    rsp_o.regularized      = rsp_regularized_r;
    rsp_o.nan_guard        = rsp_nan_guard_r;
    rsp_o.degree_mismatch  = rsp_degree_mismatch_r;
    rsp_o.stream_error     = rsp_stream_error_r;
    rsp_o.min_pivot        = rsp_min_pivot_r;

    rsp_o.msg_result.dim        = cmd_r.dim_i;
    rsp_o.msg_result.fail       = rsp_fail_r;
    rsp_o.msg_result.regularized= rsp_regularized_r;
    rsp_o.msg_result.nan_guard  = rsp_nan_guard_r;
    rsp_o.msg_result.min_pivot  = rsp_min_pivot_r;

    rsp_o.belief_result.dim             = cmd_r.dim_i;
    rsp_o.belief_result.fail            = rsp_fail_r;
    rsp_o.belief_result.regularized     = rsp_regularized_r;
    rsp_o.belief_result.nan_guard       = rsp_nan_guard_r;
    rsp_o.belief_result.degree_mismatch = rsp_degree_mismatch_r;
    rsp_o.belief_result.min_pivot       = rsp_min_pivot_r;
    rsp_o.belief_result.residual        = bel_residual_r;

    for (int i = 0; i < GBP_MAX_VAR_DIM; i++) begin
      rsp_o.msg_result.eta[i]    = msg_eta_r[i];
      rsp_o.belief_result.eta[i] = bel_eta_r[i];
      rsp_o.belief_result.mu[i]  = bel_mu_r[i];
    end
    for (int i = 0; i < GBP_MAX_PACKED_VAR; i++) begin
      rsp_o.msg_result.L_packed[i]    = msg_L_r[i];
      rsp_o.belief_result.L_packed[i] = bel_L_r[i];
    end

    rsp_o.relin_result.need_refresh  = 1'b0;
    rsp_o.relin_result.delta_norm_sq = '0;
    rsp_o.robust_result.factor_type = FACTOR_SCALAR;
    rsp_o.robust_result.dim0        = DIM_1;
    rsp_o.robust_result.dim1        = DIM_1;
    rsp_o.robust_result.weight      = '0;
    for (int i = 0; i < GBP_MAX_VAR_DIM; i++) begin
      rsp_o.robust_result.eta0[i] = '0;
      rsp_o.robust_result.eta1[i] = '0;
    end
    for (int i = 0; i < GBP_MAX_PACKED_VAR; i++) begin
      rsp_o.robust_result.L00_packed[i] = '0;
      rsp_o.robust_result.L11_packed[i] = '0;
    end
    for (int i = 0; i < GBP_MAX_VAR_DIM * GBP_MAX_VAR_DIM; i++) begin
      rsp_o.robust_result.L01_dense[i] = '0;
    end
  end

  // ----------------------------------------------------------
  // Control / handshake routing
  // ----------------------------------------------------------
  assign cmd_ready_o = (state_r == ST_IDLE);

  // Operand stream ready mux
  assign ow_load_valid  = (state_r == ST_MSG_M1_STATIC) ? operand_valid_i : 1'b0;
  assign cav_beat_valid = (state_r == ST_MSG_M2_CAVITY) ? operand_valid_i : 1'b0;
  assign bop_beat_valid = ((state_r == ST_BEL_B1_PRIOR) || (state_r == ST_BEL_B2_MSG)) ? operand_valid_i : 1'b0;

  always_comb begin
    case (state_r)
      ST_MSG_M1_STATIC:  operand_ready_o = ow_load_ready;
      ST_MSG_M2_CAVITY:  operand_ready_o = cav_beat_ready;
      ST_BEL_B1_PRIOR,
      ST_BEL_B2_MSG:     operand_ready_o = bop_beat_ready;
      default:           operand_ready_o = 1'b0;
    endcase
  end

  // Cavity builder start pulse
  assign cav_start_valid = cav_start;

  // Packed accumulator / belief unpacker hookup
  assign acc_start_valid = (state_r == ST_BEL_B1_PRIOR) && bop_prior_valid;
  assign bop_prior_ready = (state_r == ST_BEL_B1_PRIOR) && acc_start_ready;
  assign acc_msg_valid   = bop_msg_valid;
  assign bop_msg_ready   = acc_msg_ready;

  // Belief solve adapter input
  assign bsa_valid = (state_r == ST_BEL_B3_ADAPT) && acc_valid;
  assign bsa_req_ready = ldlt_req_ready;

  // LDLT request muxing
  always_comb begin
    if (is_msg_r) begin
      ldlt_req_valid        = (state_r == ST_MSG_M3_RHS);
    end else if (is_belief_r) begin
      ldlt_req_valid        = bsa_req_valid && (state_r == ST_BEL_B3_ADAPT);
    end else begin
      ldlt_req_valid        = 1'b0;
    end
  end

  // LDLT response ready
  assign ldlt_rsp_ready = (state_r == ST_MSG_M4_SOLVE) || (state_r == ST_BEL_B4_SOLVE);

  // Schur input
  assign schur_valid_i = (state_r == ST_MSG_M5_SCHUR);

  // Result builder input pulse
  assign brb_valid = (state_r == ST_BEL_B5_RESULT) && (state_1d_r != ST_BEL_B5_RESULT);

  // Ready pulses to consume submodule outputs
  assign cav_ready     = (state_r == ST_MSG_M3_RHS) && ldlt_req_ready && is_msg_r;
  assign schur_ready_i = (state_r == ST_MSG_M5_SCHUR) && schur_valid_o;
  assign brb_ready_i   = (state_r == ST_RSP) && (state_1d_r != ST_RSP) && is_belief_r;

  // Accumulator ready: release once result builder has accepted its input
  assign acc_ready     = (state_r == ST_BEL_B5_RESULT) && (state_1d_r != ST_BEL_B5_RESULT);

  // Operand window clear on completion
  assign ow_clear = (state_r == ST_IDLE) && (state_1d_r == ST_RSP);

  // ----------------------------------------------------------
  // Sequential FSM and register updates
  // ----------------------------------------------------------
  always_ff @(posedge clk_i) begin
    if (reset_i) begin
      state_r <= ST_IDLE;
      cmd_r.op            <= OP_MSG_F2V;
      cmd_r.factor_type   <= FACTOR_SCALAR;
      cmd_r.dim_i         <= DIM_1;
      cmd_r.dim_o         <= DIM_1;
      cmd_r.direction     <= 1'b0;
      cmd_r.ctx_id        <= 1'b0;
      cmd_r.op_id         <= '0;
      cmd_r.node_id       <= '0;
      cmd_r.factor_id     <= '0;
      cmd_r.dst_addr      <= '0;
      cmd_r.aux_addr      <= '0;
      cmd_r.damping       <= '0;
      cmd_r.diag_lambda   <= '0;
      cmd_r.pivot_eps     <= '0;
      cmd_r.regularize_en <= 1'b0;
      cmd_r.degree        <= '0;
      is_msg_r <= 1'b0;
      is_belief_r <= 1'b0;
      dim_i_val_r <= '0;
      dim_o_val_r <= '0;
      e_i_r <= '0; e_o_r <= '0;
      p_i_r <= '0; p_o_r <= '0;
      nrhs_r <= '0;
      legal_r <= 1'b0;
      rsp_fail_r <= 1'b0;
      rsp_regularized_r <= 1'b0;
      rsp_nan_guard_r <= 1'b0;
      rsp_degree_mismatch_r <= 1'b0;
      rsp_stream_error_r <= 1'b0;
      rsp_min_pivot_r <= '0;
      ldlt_X_hold_r <= '0;
      ldlt_fail_hold_r <= 1'b0;
      ldlt_regularized_hold_r <= 1'b0;
      ldlt_nan_guard_hold_r <= 1'b0;
      ldlt_min_pivot_hold_r <= '0;

      bel_residual_r <= '0;
    end else begin
      if (ldlt_rsp_valid && ldlt_rsp_ready) begin
        ldlt_X_hold_r <= ldlt_X_flat;
        ldlt_fail_hold_r <= ldlt_fail;
        ldlt_regularized_hold_r <= ldlt_regularized;
        ldlt_nan_guard_hold_r <= ldlt_nan_guard;
        ldlt_min_pivot_hold_r <= ldlt_min_pivot;
      end

      case (state_r)
        ST_IDLE: begin
          rsp_valid_o <= 1'b0;
          if (cmd_valid_i && cmd_ready_o) begin
            cmd_r <= cmd_i;
            is_msg_r     <= dec_is_msg;
            is_belief_r  <= dec_is_belief;
            dim_i_val_r  <= dec_dim_i_val;
            dim_o_val_r  <= dec_dim_o_val;
            e_i_r        <= dec_e_i;
            e_o_r        <= dec_e_o;
            p_i_r        <= dec_p_i;
            p_o_r        <= dec_p_o;
            nrhs_r       <= dec_nrhs;
            legal_r      <= dec_legal;

            rsp_fail_r            <= 1'b0;
            rsp_regularized_r     <= 1'b0;
            rsp_nan_guard_r       <= 1'b0;
            rsp_degree_mismatch_r <= 1'b0;
            rsp_stream_error_r    <= 1'b0;
            rsp_min_pivot_r       <= '0;
            bel_residual_r        <= '0;

            if (!dec_legal) begin
              rsp_fail_r <= 1'b1;
              state_r    <= ST_RSP;
            end else if (dec_is_msg) begin
              state_r <= ST_MSG_M1_STATIC;
            end else if (dec_is_belief) begin
              state_r <= ST_BEL_B1_PRIOR;
            end else begin
              // relin/robust not supported
              rsp_fail_r <= 1'b1;
              state_r    <= ST_RSP;
            end
          end
        end

        ST_MSG_M1_STATIC: begin
          if (cav_stream_error) begin
            rsp_stream_error_r <= 1'b1;
            state_r <= ST_RSP;
          end else if (ow_static_valid) begin
            state_r <= ST_MSG_M2_CAVITY;
          end
        end

        ST_MSG_M2_CAVITY: begin
          if (cav_stream_error) begin
            rsp_stream_error_r <= 1'b1;
            state_r <= ST_RSP;
          end else if (cav_valid) begin
            state_r <= ST_MSG_M3_RHS;
          end
        end

        ST_MSG_M3_RHS: begin
          if (ldlt_req_ready) begin
            state_r <= ST_MSG_M4_SOLVE;
          end
        end

        ST_MSG_M4_SOLVE: begin
          if (ldlt_rsp_valid) begin
            rsp_fail_r        <= ldlt_fail;
            rsp_regularized_r <= ldlt_regularized;
            rsp_nan_guard_r   <= ldlt_nan_guard;
            rsp_min_pivot_r   <= ldlt_min_pivot;
            state_r <= ST_MSG_M5_SCHUR;
          end
        end

        ST_MSG_M5_SCHUR: begin
          if (schur_valid_o) begin
            for (int i = 0; i < GBP_MAX_VAR_DIM; i++)
              msg_eta_r[i] <= schur_invalid_ba ? '0 : schur_eta_flat[i*32 +: 32];
            for (int i = 0; i < GBP_MAX_PACKED_VAR; i++)
              msg_L_r[i] <= schur_invalid_ba ? '0 : schur_L_flat[i*32 +: 32];
            state_r <= ST_RSP;
          end
        end

        ST_BEL_B1_PRIOR: begin
          if (bop_stream_error) begin
            rsp_stream_error_r <= 1'b1;
            state_r <= ST_RSP;
          end else if (bop_prior_valid && acc_start_ready) begin
            for (int i = 0; i < GBP_MAX_VAR_DIM; i++)
              mu_old_r[i] <= bop_prior_mu_old_flat[i*32 +: 32];
            state_r <= ST_BEL_B2_MSG;
          end
        end

        ST_BEL_B2_MSG: begin
          if (bop_stream_error) begin
            rsp_stream_error_r <= 1'b1;
            state_r <= ST_RSP;
          end else if (acc_valid) begin
            rsp_degree_mismatch_r <= acc_degree_mismatch;
            state_r <= ST_BEL_B3_ADAPT;
          end
        end

        ST_BEL_B3_ADAPT: begin
          if (bsa_req_valid && ldlt_req_ready) begin
            state_r <= ST_BEL_B4_SOLVE;
          end
        end

        ST_BEL_B4_SOLVE: begin
          if (ldlt_rsp_valid) begin
            rsp_fail_r        <= ldlt_fail;
            rsp_regularized_r <= ldlt_regularized;
            rsp_nan_guard_r   <= ldlt_nan_guard;
            rsp_min_pivot_r   <= ldlt_min_pivot;
            state_r <= ST_BEL_B5_RESULT;
          end
        end

        ST_BEL_B5_RESULT: begin
          if (brb_valid_o) begin
            for (int i = 0; i < GBP_MAX_VAR_DIM; i++) begin
              bel_eta_r[i] <= brb_eta_flat[i*32 +: 32];
              bel_mu_r[i]  <= brb_mu_flat[i*32 +: 32];
            end
            for (int i = 0; i < GBP_MAX_PACKED_VAR; i++)
              bel_L_r[i] <= brb_L_flat[i*32 +: 32];
            bel_residual_r <= brb_residual;
            state_r <= ST_RSP;
          end
        end

        ST_RSP: begin
          rsp_valid_o <= 1'b1;
          if (rsp_ready_i) begin
            rsp_valid_o <= 1'b0;
            state_r <= ST_IDLE;
          end
        end

        default: state_r <= ST_IDLE;
      endcase
    end
  end

endmodule
