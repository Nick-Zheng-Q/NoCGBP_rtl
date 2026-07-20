// Registered BA reprojection and analytic 2-by-9 Jacobian requester.
// Floating-point operations are issued to the per-PE shared GBP fabric.
`include "HardFloat_consts.vi"
`include "HardFloat_specialize.vi"

module ba_reprojection_jacobian
  import gbp_op_pkg::*;
(
    input logic clk_i,
    input logic reset_i,
    input logic start_valid_i,
    output logic start_ready_o,
    input logic [9*32-1:0] start_state_flat_i,
    input logic [4*32-1:0] start_intrinsics_flat_i,
    output logic result_valid_o,
    input logic result_ready_i,
    output logic [2*32-1:0] result_prediction_flat_o,
    output logic [2*9*32-1:0] result_jacobian_flat_o,
    output logic result_fail_o,

    output logic [11:0] ext_fma_valid_o,
    input logic [11:0] ext_fma_ready_i,
    output logic [12*3-1:0] ext_fma_op_flat_o,
    output logic [12*32-1:0] ext_fma_a_flat_o,
    output logic [12*32-1:0] ext_fma_b_flat_o,
    output logic [12*32-1:0] ext_fma_c_flat_o,
    output logic [12*4-1:0] ext_fma_tag_flat_o,
    input logic [11:0] ext_fma_valid_i,
    input logic [12*32-1:0] ext_fma_z_flat_i,
    input logic [12*4-1:0] ext_fma_tag_flat_i,

    output logic ext_div_valid_o,
    input logic ext_div_ready_i,
    output logic ext_div_sqrt_o,
    output fp32_t ext_div_a_o,
    output fp32_t ext_div_b_o,
    input logic ext_div_valid_i,
    input fp32_t ext_div_z_i
);
  localparam fp32_t FP_ZERO = 32'h00000000;
  localparam fp32_t FP_ONE = 32'h3f800000;

  typedef enum logic [4:0] {
    ST_IDLE,
    ST_ROT_START, ST_ROT_WAIT,
    ST_DERIV_START, ST_DERIV_WAIT,
    ST_POINT, ST_POINT_CHECK,
    ST_INVZ_ISSUE, ST_INVZ_WAIT,
    ST_INVZ2, ST_DBASE, ST_SCALE, ST_DTAIL, ST_PRED, ST_JAC,
    ST_DONE
  } state_e;

  state_e state_r;
  fp32_t state_vec_r [0:8];
  fp32_t intrinsics_r [0:3];
  fp32_t matrix_r [0:8];
  fp32_t rotation_derivative_r [0:8];
  fp32_t point_r [0:2];
  fp32_t prediction_r [0:1];
  fp32_t jacobian_r [0:1][0:8];
  fp32_t inv_z_r, inv_z_sq_r;
  fp32_t d00_r, d02_r, d11_r, d12_r;
  fp32_t xscale_r, yscale_r;
  logic [1:0] k_r;
  logic [11:0] issue_pending_r;
  logic [4:0] response_count_r;
  logic fail_r;

  logic rotation_cache_valid_r;
  fp32_t rotation_cache_key_r [0:2];
  fp32_t rotation_cache_matrix_r [0:8];
  logic rotation_cache_hit;
  logic input_finite;

  logic rotation_start_valid, rotation_start_ready;
  logic rotation_result_valid, rotation_result_ready, rotation_fail;
  logic [3*32-1:0] rotation_flat;
  logic [9*32-1:0] rotation_matrix_flat;
  logic [11:0] rot_fma_valid, rot_fma_ready, rot_fma_rsp;
  logic [12*3-1:0] rot_fma_op;
  logic [12*32-1:0] rot_fma_a, rot_fma_b, rot_fma_c, rot_fma_z;
  logic [12*4-1:0] rot_fma_req_tag, rot_fma_rsp_tag;

  logic derivative_start_valid, derivative_start_ready;
  logic derivative_result_valid, derivative_result_ready, derivative_fail;
  logic [3*32-1:0] landmark_flat;
  logic [3*32-1:0] translation_flat, derivative_point_flat;
  logic [9*32-1:0] matrix_latched_flat, derivative_flat;
  logic [11:0] deriv_fma_valid, deriv_fma_ready, deriv_fma_rsp;
  logic [12*3-1:0] deriv_fma_op;
  logic [12*32-1:0] deriv_fma_a, deriv_fma_b, deriv_fma_c, deriv_fma_z;
  logic [12*4-1:0] deriv_fma_req_tag, deriv_fma_rsp_tag;
  logic deriv_div_valid, deriv_div_ready, deriv_div_rsp;
  fp32_t deriv_div_a, deriv_div_b, deriv_div_z;
  logic derivative_matrix_valid, derivative_matrix_ready;
  logic derivative_point_valid;
  logic rotation_started_r, derivative_started_r;
  logic early_invz_issued_r, early_invz_done_r;

  logic self_fma_state;
  logic [4:0] response_seen;

  ba_so3_rotation_shared u_rotation (
    .clk_i(clk_i), .reset_i(reset_i),
    .start_valid_i(rotation_start_valid), .start_ready_o(rotation_start_ready),
    .start_rotation_flat_i(rotation_flat),
    .result_valid_o(rotation_result_valid), .result_ready_i(rotation_result_ready),
    .result_rotation_flat_o(rotation_matrix_flat), .result_fail_o(rotation_fail),
    .ext_fma_valid_o(rot_fma_valid), .ext_fma_ready_i(rot_fma_ready),
    .ext_fma_op_flat_o(rot_fma_op), .ext_fma_a_flat_o(rot_fma_a),
    .ext_fma_b_flat_o(rot_fma_b), .ext_fma_c_flat_o(rot_fma_c),
    .ext_fma_tag_flat_o(rot_fma_req_tag), .ext_fma_valid_i(rot_fma_rsp),
    .ext_fma_z_flat_i(rot_fma_z), .ext_fma_tag_flat_i(rot_fma_rsp_tag)
  );

  ba_so3_point_jacobian_shared u_rotation_derivative (
    .clk_i(clk_i), .reset_i(reset_i),
    .start_valid_i(derivative_start_valid), .start_ready_o(derivative_start_ready),
    .start_rotation_flat_i(rotation_flat), .start_point_flat_i(landmark_flat),
    .start_translation_flat_i(translation_flat),
    .start_rotation_matrix_flat_i(matrix_latched_flat),
    .start_defer_matrix_i(state_r == ST_ROT_START),
    .matrix_valid_i(derivative_matrix_valid),
    .matrix_ready_o(derivative_matrix_ready),
    .matrix_flat_i(rotation_matrix_flat),
    .result_valid_o(derivative_result_valid),
    .result_ready_i(derivative_result_ready),
    .result_jacobian_flat_o(derivative_flat), .result_fail_o(derivative_fail),
    .point_valid_o(derivative_point_valid), .point_flat_o(derivative_point_flat),
    .ext_fma_valid_o(deriv_fma_valid), .ext_fma_ready_i(deriv_fma_ready),
    .ext_fma_op_flat_o(deriv_fma_op), .ext_fma_a_flat_o(deriv_fma_a),
    .ext_fma_b_flat_o(deriv_fma_b), .ext_fma_c_flat_o(deriv_fma_c),
    .ext_fma_tag_flat_o(deriv_fma_req_tag),
    .ext_fma_valid_i(deriv_fma_rsp), .ext_fma_z_flat_i(deriv_fma_z),
    .ext_fma_tag_flat_i(deriv_fma_rsp_tag),
    .ext_div_valid_o(deriv_div_valid), .ext_div_ready_i(deriv_div_ready),
    .ext_div_a_o(deriv_div_a), .ext_div_b_o(deriv_div_b),
    .ext_div_valid_i(deriv_div_rsp), .ext_div_z_i(deriv_div_z)
  );

  function automatic logic finite(input fp32_t value);
    finite = (value[30:23] != 8'hff);
  endfunction

  function automatic fp32_t neg(input fp32_t value);
    neg = {~value[31], value[30:0]};
  endfunction

  function automatic logic job_row(input logic [3:0] job);
    job_row = (job >= 4'd6);
  endfunction

  function automatic logic job_landmark(input logic [3:0] job);
    case (job)
      4'd3, 4'd4, 4'd5, 4'd9, 4'd10, 4'd11: job_landmark = 1'b1;
      default: job_landmark = 1'b0;
    endcase
  endfunction

  function automatic logic [1:0] job_col(input logic [3:0] job);
    case (job)
      4'd0, 4'd3, 4'd6, 4'd9: job_col = 2'd0;
      4'd1, 4'd4, 4'd7, 4'd10: job_col = 2'd1;
      default: job_col = 2'd2;
    endcase
  endfunction

  function automatic fp32_t projection_partial(
    input logic row, input logic [1:0] column
  );
    if (!row) begin
      case (column)
        2'd0: projection_partial = d00_r;
        2'd1: projection_partial = FP_ZERO;
        default: projection_partial = d02_r;
      endcase
    end else begin
      case (column)
        2'd0: projection_partial = FP_ZERO;
        2'd1: projection_partial = d11_r;
        default: projection_partial = d12_r;
      endcase
    end
  endfunction

  assign start_ready_o = (state_r == ST_IDLE);
  assign result_valid_o = (state_r == ST_DONE);
  assign result_fail_o = fail_r;
  assign result_prediction_flat_o = {prediction_r[1], prediction_r[0]};
  assign rotation_start_valid = (state_r == ST_ROT_START) && !rotation_started_r;
  assign rotation_result_ready = (state_r == ST_ROT_WAIT)
                              && (derivative_matrix_ready || derivative_result_valid);
  assign derivative_start_valid = ((state_r == ST_ROT_START) && !derivative_started_r)
                               || (state_r == ST_DERIV_START);
  assign derivative_result_ready = (state_r == ST_DERIV_WAIT)
                                && (!derivative_point_valid || early_invz_done_r
                                    || (ext_div_valid_i && early_invz_issued_r));
  assign derivative_matrix_valid = (state_r == ST_ROT_WAIT) && rotation_result_valid
                                 && derivative_matrix_ready;

  always_comb begin
    result_jacobian_flat_o = '0;
    for (int row = 0; row < 2; row++)
      for (int column = 0; column < 9; column++)
        result_jacobian_flat_o[(row*9+column)*32 +: 32] =
          jacobian_r[row][column];
  end

  always_comb begin
    for (int index = 0; index < 3; index++) begin
      translation_flat[index*32 +: 32] = state_vec_r[index];
      rotation_flat[index*32 +: 32] = state_vec_r[3+index];
      landmark_flat[index*32 +: 32] = state_vec_r[6+index];
    end
    for (int index = 0; index < 9; index++)
      matrix_latched_flat[index*32 +: 32] = matrix_r[index];
  end

  always_comb begin
    rotation_cache_hit = rotation_cache_valid_r;
    for (int index = 0; index < 3; index++)
      if (rotation_cache_key_r[index] != start_state_flat_i[(3+index)*32 +: 32])
        rotation_cache_hit = 1'b0;

    input_finite = 1'b1;
    for (int index = 0; index < 9; index++)
      if (!finite(start_state_flat_i[index*32 +: 32])) input_finite = 1'b0;
    for (int index = 0; index < 4; index++)
      if (!finite(start_intrinsics_flat_i[index*32 +: 32])) input_finite = 1'b0;
  end

  always_comb begin
    self_fma_state = 1'b0;
    unique case (state_r)
      ST_POINT, ST_INVZ2, ST_DBASE, ST_SCALE, ST_DTAIL, ST_PRED, ST_JAC:
        self_fma_state = 1'b1;
      default: begin end
    endcase
  end

  always_comb begin
    int derivative_slot;
    ext_fma_valid_o = '0;
    ext_fma_op_flat_o = '0;
    ext_fma_a_flat_o = '0;
    ext_fma_b_flat_o = '0;
    ext_fma_c_flat_o = '0;
    ext_fma_tag_flat_o = '0;
    rot_fma_ready = '0;
    deriv_fma_ready = '0;
    derivative_slot = -1;

    if (state_r inside {ST_ROT_START, ST_ROT_WAIT}) begin
      ext_fma_valid_o = rot_fma_valid;
      ext_fma_op_flat_o = rot_fma_op;
      ext_fma_a_flat_o = rot_fma_a;
      ext_fma_b_flat_o = rot_fma_b;
      ext_fma_c_flat_o = rot_fma_c;
      ext_fma_tag_flat_o = rot_fma_req_tag;
      rot_fma_ready = ext_fma_ready_i;
      for (int slot = 0; slot < 12; slot++)
        if ((derivative_slot < 0) && !rot_fma_valid[slot]) derivative_slot = slot;
      if (deriv_fma_valid[0] && (derivative_slot >= 0)) begin
        ext_fma_valid_o[derivative_slot] = 1'b1;
        ext_fma_op_flat_o[derivative_slot*3 +: 3] = deriv_fma_op[0 +: 3];
        ext_fma_a_flat_o[derivative_slot*32 +: 32] = deriv_fma_a[0 +: 32];
        ext_fma_b_flat_o[derivative_slot*32 +: 32] = deriv_fma_b[0 +: 32];
        ext_fma_c_flat_o[derivative_slot*32 +: 32] = deriv_fma_c[0 +: 32];
        ext_fma_tag_flat_o[derivative_slot*4 +: 4] = 4'hf;
        deriv_fma_ready[0] = ext_fma_ready_i[derivative_slot];
      end
    end else if (state_r inside {ST_DERIV_START, ST_DERIV_WAIT}) begin
      ext_fma_valid_o = deriv_fma_valid;
      ext_fma_op_flat_o = deriv_fma_op;
      ext_fma_a_flat_o = deriv_fma_a;
      ext_fma_b_flat_o = deriv_fma_b;
      ext_fma_c_flat_o = deriv_fma_c;
      ext_fma_tag_flat_o = deriv_fma_req_tag;
      deriv_fma_ready = ext_fma_ready_i;
    end else if (self_fma_state) begin
      for (int slot = 0; slot < 12; slot++) begin
        ext_fma_valid_o[slot] = issue_pending_r[slot];
        ext_fma_tag_flat_o[slot*4 +: 4] = slot[3:0];
      end
      unique case (state_r)
        ST_POINT: begin
          for (int row = 0; row < 3; row++) begin
            ext_fma_a_flat_o[row*32 +: 32] = matrix_r[row*3+k_r];
            ext_fma_b_flat_o[row*32 +: 32] = state_vec_r[6+k_r];
            ext_fma_c_flat_o[row*32 +: 32] = point_r[row];
          end
        end
        ST_INVZ2: begin
          ext_fma_a_flat_o[0 +: 32] = inv_z_r;
          ext_fma_b_flat_o[0 +: 32] = inv_z_r;
        end
        ST_DBASE: begin
          ext_fma_a_flat_o[0 +: 32] = intrinsics_r[0];
          ext_fma_b_flat_o[0 +: 32] = inv_z_r;
          ext_fma_a_flat_o[32 +: 32] = intrinsics_r[1];
          ext_fma_b_flat_o[32 +: 32] = inv_z_r;
        end
        ST_SCALE: begin
          ext_fma_a_flat_o[0 +: 32] = point_r[0];
          ext_fma_b_flat_o[0 +: 32] = inv_z_sq_r;
          ext_fma_a_flat_o[32 +: 32] = point_r[1];
          ext_fma_b_flat_o[32 +: 32] = inv_z_sq_r;
        end
        ST_DTAIL: begin
          ext_fma_a_flat_o[0 +: 32] = neg(intrinsics_r[0]);
          ext_fma_b_flat_o[0 +: 32] = xscale_r;
          ext_fma_a_flat_o[32 +: 32] = neg(intrinsics_r[1]);
          ext_fma_b_flat_o[32 +: 32] = yscale_r;
        end
        ST_PRED: begin
          ext_fma_a_flat_o[0 +: 32] = d00_r;
          ext_fma_b_flat_o[0 +: 32] = point_r[0];
          ext_fma_c_flat_o[0 +: 32] = intrinsics_r[2];
          ext_fma_a_flat_o[32 +: 32] = d11_r;
          ext_fma_b_flat_o[32 +: 32] = point_r[1];
          ext_fma_c_flat_o[32 +: 32] = intrinsics_r[3];
        end
        ST_JAC: begin
          for (int job = 0; job < 12; job++) begin
            ext_fma_a_flat_o[job*32 +: 32] =
              projection_partial(job_row(job[3:0]), k_r);
            if (job_landmark(job[3:0]))
              ext_fma_b_flat_o[job*32 +: 32] = matrix_r[k_r*3+job_col(job[3:0])];
            else
              ext_fma_b_flat_o[job*32 +: 32] =
                rotation_derivative_r[k_r*3+job_col(job[3:0])];
            if (k_r != 2'd0)
              ext_fma_c_flat_o[job*32 +: 32] =
                jacobian_r[job_row(job[3:0])]
                  [(job_landmark(job[3:0]) ? 6 : 3)+job_col(job[3:0])];
          end
        end
        default: begin end
      endcase
    end
  end

  always_comb begin
    rot_fma_rsp = '0;
    rot_fma_z = ext_fma_z_flat_i;
    rot_fma_rsp_tag = ext_fma_tag_flat_i;
    deriv_fma_rsp = '0;
    deriv_fma_z = ext_fma_z_flat_i;
    deriv_fma_rsp_tag = ext_fma_tag_flat_i;
    response_seen = '0;
    for (int lane = 0; lane < 12; lane++) begin
      if (state_r inside {ST_ROT_START, ST_ROT_WAIT}) begin
        if (ext_fma_tag_flat_i[lane*4 +: 4] == 4'hf) begin
          deriv_fma_rsp[lane] = ext_fma_valid_i[lane];
          deriv_fma_rsp_tag[lane*4 +: 4] = 4'h0;
        end else begin
          rot_fma_rsp[lane] = ext_fma_valid_i[lane];
        end
      end else if (state_r inside {ST_DERIV_START, ST_DERIV_WAIT}) begin
        deriv_fma_rsp[lane] = ext_fma_valid_i[lane];
      end else if (self_fma_state && ext_fma_valid_i[lane]) begin
        response_seen = response_seen + 1'b1;
      end
    end
  end

  always_comb begin
    ext_div_valid_o = 1'b0;
    ext_div_sqrt_o = 1'b0;
    ext_div_a_o = FP_ZERO;
    ext_div_b_o = FP_ONE;
    deriv_div_ready = 1'b0;
    deriv_div_rsp = 1'b0;
    deriv_div_z = ext_div_z_i;
    if (state_r inside {ST_ROT_START, ST_ROT_WAIT, ST_DERIV_START, ST_DERIV_WAIT}) begin
      // Until the early projection divide is issued, the only divider owner is
      // the rotation derivative requester.  The response arrives many cycles
      // after its request valid has dropped, so ownership cannot depend on the
      // current request signal.
      deriv_div_rsp = ext_div_valid_i && !early_invz_issued_r;
      if (deriv_div_valid) begin
        ext_div_valid_o = 1'b1;
        ext_div_a_o = deriv_div_a;
        ext_div_b_o = deriv_div_b;
        deriv_div_ready = ext_div_ready_i;
      end else if ((state_r == ST_DERIV_WAIT) && derivative_point_valid
                   && !early_invz_issued_r) begin
        ext_div_valid_o = 1'b1;
        ext_div_a_o = FP_ONE;
        ext_div_b_o = derivative_point_flat[64 +: 32];
      end
    end else if (state_r == ST_INVZ_ISSUE) begin
      ext_div_valid_o = 1'b1;
      ext_div_a_o = FP_ONE;
      ext_div_b_o = point_r[2];
    end
  end

  always_ff @(posedge clk_i) begin
    if (reset_i) begin
      state_r <= ST_IDLE;
      k_r <= '0;
      issue_pending_r <= '0;
      response_count_r <= '0;
      fail_r <= 1'b0;
      rotation_cache_valid_r <= 1'b0;
      rotation_started_r <= 1'b0;
      derivative_started_r <= 1'b0;
      early_invz_issued_r <= 1'b0;
      early_invz_done_r <= 1'b0;
      inv_z_r <= FP_ZERO;
      inv_z_sq_r <= FP_ZERO;
      d00_r <= FP_ZERO;
      d02_r <= FP_ZERO;
      d11_r <= FP_ZERO;
      d12_r <= FP_ZERO;
      xscale_r <= FP_ZERO;
      yscale_r <= FP_ZERO;
      for (int index = 0; index < 9; index++) begin
        state_vec_r[index] <= FP_ZERO;
        matrix_r[index] <= FP_ZERO;
        rotation_derivative_r[index] <= FP_ZERO;
        rotation_cache_matrix_r[index] <= FP_ZERO;
      end
      for (int index = 0; index < 4; index++) intrinsics_r[index] <= FP_ZERO;
      for (int index = 0; index < 3; index++) begin
        point_r[index] <= FP_ZERO;
        rotation_cache_key_r[index] <= FP_ZERO;
      end
      for (int index = 0; index < 2; index++) prediction_r[index] <= FP_ZERO;
      for (int row = 0; row < 2; row++)
        for (int column = 0; column < 9; column++)
          jacobian_r[row][column] <= FP_ZERO;
    end else begin
      if (self_fma_state) begin
        for (int slot = 0; slot < 12; slot++)
          if (ext_fma_valid_o[slot] && ext_fma_ready_i[slot])
            issue_pending_r[slot] <= 1'b0;
        if (response_seen != 0)
          response_count_r <= response_count_r + response_seen;
      end

      unique case (state_r)
        ST_IDLE: if (start_valid_i && start_ready_o) begin
          for (int index = 0; index < 9; index++) begin
            state_vec_r[index] <= start_state_flat_i[index*32 +: 32];
            rotation_derivative_r[index] <= FP_ZERO;
          end
          for (int index = 0; index < 4; index++)
            intrinsics_r[index] <= start_intrinsics_flat_i[index*32 +: 32];
          for (int row = 0; row < 2; row++)
            for (int column = 0; column < 9; column++)
              jacobian_r[row][column] <= FP_ZERO;
          fail_r <= !input_finite;
          rotation_started_r <= 1'b0;
          derivative_started_r <= 1'b0;
          early_invz_issued_r <= 1'b0;
          early_invz_done_r <= 1'b0;
          issue_pending_r <= '0;
          response_count_r <= '0;
          if (!input_finite) begin
            state_r <= ST_DONE;
          end else if (rotation_cache_hit) begin
            for (int index = 0; index < 9; index++)
              matrix_r[index] <= rotation_cache_matrix_r[index];
            state_r <= ST_DERIV_START;
          end else begin
            state_r <= ST_ROT_START;
          end
        end

        ST_ROT_START: begin
          if (rotation_start_valid && rotation_start_ready) rotation_started_r <= 1'b1;
          if (derivative_start_valid && derivative_start_ready) derivative_started_r <= 1'b1;
          if ((rotation_started_r || (rotation_start_valid && rotation_start_ready))
              && (derivative_started_r || (derivative_start_valid && derivative_start_ready)))
            state_r <= ST_ROT_WAIT;
        end

        ST_ROT_WAIT: if (rotation_result_valid && rotation_result_ready) begin
          if (rotation_fail) fail_r <= 1'b1;
          else begin
            rotation_cache_valid_r <= 1'b1;
            for (int index = 0; index < 3; index++)
              rotation_cache_key_r[index] <= state_vec_r[3+index];
            for (int index = 0; index < 9; index++) begin
              matrix_r[index] <= rotation_matrix_flat[index*32 +: 32];
              rotation_cache_matrix_r[index] <= rotation_matrix_flat[index*32 +: 32];
            end
          end
          state_r <= ST_DERIV_WAIT;
        end

        ST_DERIV_START: if (derivative_start_ready) begin
          early_invz_issued_r <= 1'b0;
          early_invz_done_r <= 1'b0;
          state_r <= ST_DERIV_WAIT;
        end

        ST_DERIV_WAIT: begin
          if (derivative_point_valid) begin
            for (int index = 0; index < 3; index++)
              point_r[index] <= derivative_point_flat[index*32 +: 32];
          end
          if (derivative_point_valid && !early_invz_issued_r
              && !deriv_div_valid && ext_div_ready_i)
            early_invz_issued_r <= 1'b1;
          if (ext_div_valid_i && early_invz_issued_r) begin
            inv_z_r <= ext_div_z_i;
            early_invz_done_r <= 1'b1;
            if (!finite(ext_div_z_i)) fail_r <= 1'b1;
          end
          if (derivative_result_valid && derivative_result_ready) begin
            if (derivative_fail || (ext_div_valid_i && early_invz_issued_r
                                    && !finite(ext_div_z_i))) begin
              fail_r <= 1'b1;
              state_r <= ST_DONE;
            end else begin
            for (int index = 0; index < 9; index++)
              rotation_derivative_r[index] <= derivative_flat[index*32 +: 32];
            response_count_r <= '0;
              if (derivative_point_valid) begin
                issue_pending_r <= 12'h001;
                state_r <= ST_INVZ2;
              end else begin
                for (int row = 0; row < 3; row++) point_r[row] <= state_vec_r[row];
                k_r <= 2'd0;
                issue_pending_r <= 12'h007;
                state_r <= ST_POINT;
              end
            end
          end
        end

        ST_POINT: begin
          for (int lane = 0; lane < 12; lane++) if (ext_fma_valid_i[lane])
            if (ext_fma_tag_flat_i[lane*4 +: 4] < 4'd3)
              point_r[ext_fma_tag_flat_i[lane*4 +: 4]] <=
                ext_fma_z_flat_i[lane*32 +: 32];
          if ((response_count_r + response_seen) == 5'd3) begin
            response_count_r <= '0;
            if (k_r == 2'd2) begin
              issue_pending_r <= '0;
              state_r <= ST_POINT_CHECK;
            end else begin
              k_r <= k_r + 1'b1;
              issue_pending_r <= 12'h007;
            end
          end
        end

        ST_POINT_CHECK: begin
          if (!finite(point_r[2]) || (point_r[2][30:0] == '0)) begin
            fail_r <= 1'b1;
            state_r <= ST_DONE;
          end else begin
            state_r <= ST_INVZ_ISSUE;
          end
        end

        ST_INVZ_ISSUE: if (ext_div_ready_i) state_r <= ST_INVZ_WAIT;

        ST_INVZ_WAIT: if (ext_div_valid_i) begin
          if (!finite(ext_div_z_i)) begin
            fail_r <= 1'b1;
            state_r <= ST_DONE;
          end else begin
            inv_z_r <= ext_div_z_i;
            issue_pending_r <= 12'h001;
            response_count_r <= '0;
            state_r <= ST_INVZ2;
          end
        end

        ST_INVZ2: begin
          for (int lane = 0; lane < 12; lane++)
            if (ext_fma_valid_i[lane]) inv_z_sq_r <= ext_fma_z_flat_i[lane*32 +: 32];
          if ((response_count_r + response_seen) == 5'd1) begin
            issue_pending_r <= 12'h003;
            response_count_r <= '0;
            state_r <= ST_DBASE;
          end
        end

        ST_DBASE: begin
          for (int lane = 0; lane < 12; lane++) if (ext_fma_valid_i[lane]) begin
            if (ext_fma_tag_flat_i[lane*4 +: 4] == 4'd0)
              d00_r <= ext_fma_z_flat_i[lane*32 +: 32];
            else
              d11_r <= ext_fma_z_flat_i[lane*32 +: 32];
          end
          if ((response_count_r + response_seen) == 5'd2) begin
            issue_pending_r <= 12'h003;
            response_count_r <= '0;
            state_r <= ST_SCALE;
          end
        end

        ST_SCALE: begin
          for (int lane = 0; lane < 12; lane++) if (ext_fma_valid_i[lane]) begin
            if (ext_fma_tag_flat_i[lane*4 +: 4] == 4'd0)
              xscale_r <= ext_fma_z_flat_i[lane*32 +: 32];
            else
              yscale_r <= ext_fma_z_flat_i[lane*32 +: 32];
          end
          if ((response_count_r + response_seen) == 5'd2) begin
            issue_pending_r <= 12'h003;
            response_count_r <= '0;
            state_r <= ST_DTAIL;
          end
        end

        ST_DTAIL: begin
          for (int lane = 0; lane < 12; lane++) if (ext_fma_valid_i[lane]) begin
            if (ext_fma_tag_flat_i[lane*4 +: 4] == 4'd0)
              d02_r <= ext_fma_z_flat_i[lane*32 +: 32];
            else
              d12_r <= ext_fma_z_flat_i[lane*32 +: 32];
          end
          if ((response_count_r + response_seen) == 5'd2) begin
            jacobian_r[0][0] <= d00_r;
            jacobian_r[0][1] <= FP_ZERO;
            jacobian_r[1][0] <= FP_ZERO;
            jacobian_r[1][1] <= d11_r;
            for (int lane = 0; lane < 12; lane++) if (ext_fma_valid_i[lane]) begin
              if (ext_fma_tag_flat_i[lane*4 +: 4] == 4'd0)
                jacobian_r[0][2] <= ext_fma_z_flat_i[lane*32 +: 32];
              else
                jacobian_r[1][2] <= ext_fma_z_flat_i[lane*32 +: 32];
            end
            issue_pending_r <= 12'h003;
            response_count_r <= '0;
            state_r <= ST_PRED;
          end
        end

        ST_PRED: begin
          for (int lane = 0; lane < 12; lane++) if (ext_fma_valid_i[lane])
            prediction_r[ext_fma_tag_flat_i[lane*4 +: 4][0]] <=
              ext_fma_z_flat_i[lane*32 +: 32];
          if ((response_count_r + response_seen) == 5'd2) begin
            k_r <= 2'd0;
            issue_pending_r <= 12'hfff;
            response_count_r <= '0;
            state_r <= ST_JAC;
          end
        end

        ST_JAC: begin
          for (int lane = 0; lane < 12; lane++) if (ext_fma_valid_i[lane]) begin
            logic [3:0] job;
            job = ext_fma_tag_flat_i[lane*4 +: 4];
            if (job < 4'd12)
              jacobian_r[job_row(job)]
                [(job_landmark(job) ? 6 : 3)+job_col(job)] <=
                  ext_fma_z_flat_i[lane*32 +: 32];
          end
          if ((response_count_r + response_seen) == 5'd12) begin
            response_count_r <= '0;
            if (k_r == 2'd2) begin
              issue_pending_r <= '0;
              state_r <= ST_DONE;
            end else begin
              k_r <= k_r + 1'b1;
              issue_pending_r <= 12'hfff;
            end
          end
        end

        ST_DONE: if (result_ready_i) state_r <= ST_IDLE;
        default: state_r <= ST_IDLE;
      endcase
    end
  end
endmodule
