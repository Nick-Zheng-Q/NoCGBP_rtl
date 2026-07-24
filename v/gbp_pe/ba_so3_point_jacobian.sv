// Registered analytic d(exp(w) * point)/dw using the simulator convention.
`include "HardFloat_consts.vi"
`include "HardFloat_specialize.vi"

module ba_so3_point_jacobian
  import gbp_op_pkg::*;
#(
    parameter bit EXTERNAL_ROTATION_ONLY = 1'b0,
    parameter bit EXTERNAL_ARITH_P = 1'b0
)
(
    input logic clk_i, input logic reset_i
    , input logic start_valid_i, output logic start_ready_o
    , input logic [3*32-1:0] start_rotation_flat_i
    , input logic [3*32-1:0] start_point_flat_i
    , input logic start_use_rotation_matrix_i
    , input logic [9*32-1:0] start_rotation_matrix_flat_i
    , output logic result_valid_o, input logic result_ready_i
    , output logic [9*32-1:0] result_jacobian_flat_o
    , output logic result_fail_o
    , output logic ext_fma_valid_o, input logic ext_fma_ready_i
    , output logic [2:0] ext_fma_op_o
    , output fp32_t ext_fma_a_o, output fp32_t ext_fma_b_o, output fp32_t ext_fma_c_o
    , input logic ext_fma_valid_i, input fp32_t ext_fma_z_i
    , output logic ext_div_valid_o, input logic ext_div_ready_i
    , output fp32_t ext_div_a_o, output fp32_t ext_div_b_o
    , input logic ext_div_valid_i, input fp32_t ext_div_z_i
);
  localparam fp32_t FP_ZERO = 32'h00000000;
  localparam fp32_t FP_EPSILON_SQ = 32'h322bcc77; // 1e-8

  typedef enum logic [5:0] {
    ST_IDLE, ST_ROT_START, ST_ROT_WAIT,
    ST_Q0_ISSUE, ST_Q0_WAIT, ST_Q1_ISSUE, ST_Q1_WAIT, ST_Q2_ISSUE, ST_Q2_WAIT,
    ST_INVQ_ISSUE, ST_INVQ_WAIT,
    ST_A_RUN,
    ST_T_NUM_ISSUE, ST_T_NUM_WAIT, ST_T_ADJ_ISSUE, ST_T_ADJ_WAIT, ST_T_SCALE_ISSUE, ST_T_SCALE_WAIT,
    ST_B_RUN,
    ST_D_RUN,
    ST_DONE
  } state_e;
  state_e state_r;
  fp32_t rotation_r [0:2];
  fp32_t point_r [0:2];
  fp32_t matrix_r [0:8];
  fp32_t a_matrix_r [0:8];
  fp32_t t_numerator_r [0:8];
  fp32_t t_adjusted_r [0:8];
  fp32_t t_matrix_r [0:8];
  fp32_t b_matrix_r [0:8];
  fp32_t jacobian_r [0:8];
  logic t_cache_valid_r;
  fp32_t t_cache_rotation_r [0:2];
  fp32_t t_cache_matrix_r [0:8];
  fp32_t t_cache_value_r [0:8];
  fp32_t q_r, inv_q_r, temporary_r, numerator_r;
  logic [1:0] row_r, col_r, k_r;
  logic [4:0] b_issue_r, b_complete_r;
  logic b_tag0_valid_r, b_tag1_valid_r;
  logic [3:0] b_tag0_job_r, b_tag1_job_r;
  logic [1:0] b_tag0_k_r, b_tag1_k_r;
  logic fail_r;

  logic so3_start_valid, so3_start_ready, so3_result_valid, so3_result_ready, so3_result_fail;
  logic [9*32-1:0] so3_matrix_flat;
  logic fma_v_i, fma_v_o;
  logic fma_ready;
  logic [2:0] fma_op_i;
  fp32_t fma_a_i, fma_b_i, fma_c_i, fma_z_o;
  logic div_in_ready, div_in_valid, div_out_valid;
  fp32_t div_a_i, div_b_i, div_z_o;
  logic t_cache_hit;

  generate
    if (EXTERNAL_ROTATION_ONLY) begin : g_external_rotation
      assign so3_start_ready = 1'b0;
      assign so3_result_valid = 1'b0;
      assign so3_matrix_flat = '0;
      assign so3_result_fail = 1'b0;
    end else begin : g_internal_rotation
      ba_so3_rotation u_rotation (
          .clk_i(clk_i), .reset_i(reset_i), .start_valid_i(so3_start_valid), .start_ready_o(so3_start_ready),
          .start_rotation_flat_i(start_rotation_flat_i), .result_valid_o(so3_result_valid),
          .result_ready_i(so3_result_ready), .result_rotation_flat_o(so3_matrix_flat), .result_fail_o(so3_result_fail),
          .ext_fma_valid_o(), .ext_fma_ready_i(1'b0), .ext_fma_op_o(),
          .ext_fma_a_o(), .ext_fma_b_o(), .ext_fma_c_o(),
          .ext_fma_valid_i(1'b0), .ext_fma_z_i('0)
      );
    end
  endgenerate
  assign ext_fma_valid_o = fma_v_i;
  assign ext_fma_op_o = fma_op_i;
  assign ext_fma_a_o = fma_a_i;
  assign ext_fma_b_o = fma_b_i;
  assign ext_fma_c_o = fma_c_i;
  assign ext_div_valid_o = div_in_valid;
  assign ext_div_a_o = div_a_i;
  assign ext_div_b_o = div_b_i;
  generate
    if (EXTERNAL_ARITH_P) begin : gen_external_arith
      assign fma_ready = ext_fma_ready_i;
      assign fma_v_o = ext_fma_valid_i;
      assign fma_z_o = ext_fma_z_i;
      assign div_in_ready = ext_div_ready_i;
      assign div_out_valid = ext_div_valid_i;
      assign div_z_o = ext_div_z_i;
    end else begin : gen_local_arith
      assign fma_ready = 1'b1;
      fp32_fma_pipe u_fma (
          .clk_i(clk_i), .reset_i(reset_i), .v_i(fma_v_i), .op_i(fma_op_i),
          .a_i(fma_a_i), .b_i(fma_b_i), .c_i(fma_c_i), .ready_and_o(),
          .v_o(fma_v_o), .z_o(fma_z_o)
      );
      divSqrtFN #(.expWidth(8), .sigWidth(24), .bits_per_iter_p(2)) u_div (
          .nReset(~reset_i), .clock(clk_i), .control(`flControl_default),
          .inReady(div_in_ready), .inValid(div_in_valid), .sqrtOp(1'b0),
          .a(div_a_i), .b(div_b_i), .roundingMode(3'b000),
          .outValid(div_out_valid), .sqrtOpOut(), .out(div_z_o), .exceptionFlags()
      );
    end
  endgenerate

  function automatic logic finite(input fp32_t value);
    finite = (value[30:23] != 8'hff);
  endfunction
  function automatic fp32_t neg(input fp32_t value);
    neg = {~value[31], value[30:0]};
  endfunction
  function automatic fp32_t rotation_skew(input logic [1:0] row, input logic [1:0] col);
    case ({row, col})
      4'b0000, 4'b0101, 4'b1010: rotation_skew = FP_ZERO;
      4'b0001: rotation_skew = neg(rotation_r[2]);
      4'b0010: rotation_skew = rotation_r[1];
      4'b0100: rotation_skew = rotation_r[2];
      4'b0110: rotation_skew = neg(rotation_r[0]);
      4'b1000: rotation_skew = neg(rotation_r[1]);
      4'b1001: rotation_skew = rotation_r[0];
      default: rotation_skew = FP_ZERO;
    endcase
  endfunction
  function automatic fp32_t point_skew(input logic [1:0] row, input logic [1:0] col);
    case ({row, col})
      4'b0000, 4'b0101, 4'b1010: point_skew = FP_ZERO;
      4'b0001: point_skew = neg(point_r[2]);
      4'b0010: point_skew = point_r[1];
      4'b0100: point_skew = point_r[2];
      4'b0110: point_skew = neg(point_r[0]);
      4'b1000: point_skew = neg(point_r[1]);
      4'b1001: point_skew = point_r[0];
      default: point_skew = FP_ZERO;
    endcase
  endfunction
  function automatic logic [1:0] lane3(input logic [4:0] index);
    case (index)
      5'd0, 5'd3, 5'd6, 5'd9, 5'd12, 5'd15,
      5'd18, 5'd21, 5'd24: lane3 = 2'd0;
      5'd1, 5'd4, 5'd7, 5'd10, 5'd13, 5'd16,
      5'd19, 5'd22, 5'd25: lane3 = 2'd1;
      default: lane3 = 2'd2;
    endcase
  endfunction
  function automatic logic [1:0] group3(input logic [4:0] index);
    if (index < 5'd3)       group3 = 2'd0;
    else if (index < 5'd6)  group3 = 2'd1;
    else                    group3 = 2'd2;
  endfunction
  function automatic logic [1:0] job_group3(input logic [3:0] job);
    if (job < 4'd3)       job_group3 = 2'd0;
    else if (job < 4'd6)  job_group3 = 2'd1;
    else                  job_group3 = 2'd2;
  endfunction
  function automatic logic [3:0] batch_job(input logic [4:0] issue);
    if (issue < 5'd9)       batch_job = {2'b00, lane3(issue)};
    else if (issue < 5'd18) batch_job = 4'd3 + lane3(issue);
    else                    batch_job = 4'd6 + lane3(issue);
  endfunction
  function automatic logic [1:0] batch_k(input logic [4:0] issue);
    case (issue)
      5'd0, 5'd1, 5'd2, 5'd9, 5'd10, 5'd11,
      5'd18, 5'd19, 5'd20: batch_k = 2'd0;
      5'd3, 5'd4, 5'd5, 5'd12, 5'd13, 5'd14,
      5'd21, 5'd22, 5'd23: batch_k = 2'd1;
      default: batch_k = 2'd2;
    endcase
  endfunction

  assign start_ready_o = (state_r == ST_IDLE);
  assign result_valid_o = (state_r == ST_DONE);
  assign result_fail_o = fail_r;
  assign so3_start_valid = (state_r == ST_ROT_START);
  assign so3_result_ready = (state_r == ST_ROT_WAIT);
  always_comb begin
    for (int index = 0; index < 9; index++) result_jacobian_flat_o[index*32 +: 32] = jacobian_r[index];
  end

  always_comb begin
    t_cache_hit = t_cache_valid_r;
    for (int index = 0; index < 3; index++)
      t_cache_hit &= (start_rotation_flat_i[index*32 +: 32] == t_cache_rotation_r[index]);
    if (EXTERNAL_ROTATION_ONLY || start_use_rotation_matrix_i)
      for (int index = 0; index < 9; index++)
        t_cache_hit &= (start_rotation_matrix_flat_i[index*32 +: 32] == t_cache_matrix_r[index]);
  end

  always_comb begin
    fma_v_i = 1'b0; fma_op_i = 3'b000; fma_a_i = FP_ZERO; fma_b_i = FP_ZERO; fma_c_i = FP_ZERO;
    div_in_valid = 1'b0; div_a_i = FP_ZERO; div_b_i = FP_ZERO;
    unique case (state_r)
      ST_Q0_ISSUE: begin fma_v_i = 1'b1; fma_a_i = rotation_r[0]; fma_b_i = rotation_r[0]; end
      ST_Q1_ISSUE: begin fma_v_i = 1'b1; fma_a_i = rotation_r[1]; fma_b_i = rotation_r[1]; fma_c_i = q_r; end
      ST_Q2_ISSUE: begin fma_v_i = 1'b1; fma_a_i = rotation_r[2]; fma_b_i = rotation_r[2]; fma_c_i = q_r; end
      // A = R^T * [w]x. The later T stage subtracts [w]x explicitly.
      ST_A_RUN: if (b_issue_r < 27) begin
        fma_v_i = 1'b1;
        fma_a_i = matrix_r[batch_k(b_issue_r) * 3
                           + job_group3(batch_job(b_issue_r))];
        fma_b_i = rotation_skew(batch_k(b_issue_r),
                                lane3({1'b0, batch_job(b_issue_r)}));
        fma_c_i = (batch_k(b_issue_r) == 0) ? FP_ZERO : a_matrix_r[batch_job(b_issue_r)];
      end
      ST_T_NUM_ISSUE: if (b_issue_r < 9) begin
        fma_v_i = 1'b1;
        fma_a_i = rotation_r[group3(b_issue_r)];
        fma_b_i = rotation_r[lane3(b_issue_r)];
        fma_c_i = a_matrix_r[b_issue_r];
      end
      ST_T_ADJ_ISSUE: if (b_issue_r < 9) begin
        fma_v_i = 1'b1;
        fma_a_i = 32'h3f800000;
        fma_b_i = rotation_skew(group3(b_issue_r), lane3(b_issue_r));
        fma_c_i = t_numerator_r[b_issue_r];
        fma_op_i = 3'b010;
      end
      ST_INVQ_ISSUE: begin div_in_valid = 1'b1; div_a_i = 32'h3f800000; div_b_i = q_r; end
      ST_T_SCALE_ISSUE: if (b_issue_r < 9) begin
        fma_v_i = 1'b1; fma_a_i = t_adjusted_r[b_issue_r]; fma_b_i = inv_q_r;
      end
      // B = -R * [point]x. Interleave three independent dot products so the
      // existing two-cycle FMA pipeline accepts one operation every cycle.
      ST_B_RUN: if (b_issue_r < 27) begin
        fma_v_i = 1'b1;
        fma_a_i = neg(matrix_r[job_group3(batch_job(b_issue_r)) * 3
                               + batch_k(b_issue_r)]);
        fma_b_i = point_skew(batch_k(b_issue_r),
                             lane3({1'b0, batch_job(b_issue_r)}));
        fma_c_i = (batch_k(b_issue_r) == 0) ? FP_ZERO : b_matrix_r[batch_job(b_issue_r)];
      end
      ST_D_RUN: if (b_issue_r < 27) begin
        fma_v_i = 1'b1;
        fma_a_i = b_matrix_r[job_group3(batch_job(b_issue_r)) * 3
                             + batch_k(b_issue_r)];
        fma_b_i = t_matrix_r[batch_k(b_issue_r) * 3
                             + lane3({1'b0, batch_job(b_issue_r)})];
        fma_c_i = (batch_k(b_issue_r) == 0) ? FP_ZERO : jacobian_r[batch_job(b_issue_r)];
      end
      default: begin end
    endcase
  end

  always_ff @(posedge clk_i) begin
    if (reset_i) begin
      state_r <= ST_IDLE; q_r <= FP_ZERO; inv_q_r <= FP_ZERO; temporary_r <= FP_ZERO; numerator_r <= FP_ZERO;
      row_r <= '0; col_r <= '0; k_r <= '0; fail_r <= 1'b0;
      t_cache_valid_r <= 1'b0;
      b_issue_r <= '0; b_complete_r <= '0; b_tag0_valid_r <= 1'b0; b_tag1_valid_r <= 1'b0; b_tag0_job_r <= '0; b_tag1_job_r <= '0; b_tag0_k_r <= '0; b_tag1_k_r <= '0;
      for (int index = 0; index < 3; index++) begin
        rotation_r[index] <= FP_ZERO; point_r[index] <= FP_ZERO; t_cache_rotation_r[index] <= FP_ZERO;
      end
      for (int index = 0; index < 9; index++) begin
        matrix_r[index] <= FP_ZERO; a_matrix_r[index] <= FP_ZERO;
        t_numerator_r[index] <= FP_ZERO; t_adjusted_r[index] <= FP_ZERO;
        t_matrix_r[index] <= FP_ZERO; b_matrix_r[index] <= FP_ZERO; jacobian_r[index] <= FP_ZERO;
        t_cache_matrix_r[index] <= FP_ZERO; t_cache_value_r[index] <= FP_ZERO;
      end
    end else begin
      unique case (state_r)
        ST_IDLE: if (start_valid_i && start_ready_o) begin
          for (int index = 0; index < 3; index++) begin rotation_r[index] <= start_rotation_flat_i[index*32 +: 32]; point_r[index] <= start_point_flat_i[index*32 +: 32]; end
          if (EXTERNAL_ROTATION_ONLY || start_use_rotation_matrix_i)
            for (int index = 0; index < 9; index++) matrix_r[index] <= start_rotation_matrix_flat_i[index*32 +: 32];
          fail_r <= !finite(start_point_flat_i[0 +: 32]) || !finite(start_point_flat_i[32 +: 32]) || !finite(start_point_flat_i[64 +: 32]);
          if (!(finite(start_point_flat_i[0 +: 32]) && finite(start_point_flat_i[32 +: 32]) && finite(start_point_flat_i[64 +: 32]))) begin
            state_r <= ST_DONE;
          end else if (t_cache_hit) begin
            for (int index = 0; index < 9; index++) begin
              matrix_r[index] <= t_cache_matrix_r[index];
              t_matrix_r[index] <= t_cache_value_r[index];
            end
            b_issue_r <= '0; b_complete_r <= '0;
            b_tag0_valid_r <= 1'b0; b_tag1_valid_r <= 1'b0;
            state_r <= ST_B_RUN;
          end else begin
            state_r <= (EXTERNAL_ROTATION_ONLY || start_use_rotation_matrix_i) ? ST_Q0_ISSUE : ST_ROT_START;
          end
        end
        ST_ROT_START: if (so3_start_ready) state_r <= ST_ROT_WAIT;
        ST_ROT_WAIT: if (so3_result_valid) begin
          if (so3_result_fail) begin fail_r <= 1'b1; state_r <= ST_DONE; end
          else begin
            for (int index = 0; index < 9; index++) matrix_r[index] <= so3_matrix_flat[index*32 +: 32];
            state_r <= ST_Q0_ISSUE;
          end
        end
        ST_Q0_ISSUE: if (fma_ready) state_r <= ST_Q0_WAIT;
        ST_Q0_WAIT: if (fma_v_o) begin q_r <= fma_z_o; state_r <= ST_Q1_ISSUE; end
        ST_Q1_ISSUE: if (fma_ready) state_r <= ST_Q1_WAIT;
        ST_Q1_WAIT: if (fma_v_o) begin q_r <= fma_z_o; state_r <= ST_Q2_ISSUE; end
        ST_Q2_ISSUE: if (fma_ready) state_r <= ST_Q2_WAIT;
        ST_Q2_WAIT: if (fma_v_o) begin
          q_r <= fma_z_o;
          if (!finite(fma_z_o)) begin fail_r <= 1'b1; state_r <= ST_DONE; end
          else if (fma_z_o[30:0] < FP_EPSILON_SQ[30:0]) begin
            for (int index = 0; index < 9; index++) jacobian_r[index] <= FP_ZERO;
            state_r <= ST_DONE;
          end else state_r <= ST_INVQ_ISSUE;
        end
        ST_INVQ_ISSUE: if (div_in_ready) state_r <= ST_INVQ_WAIT;
        ST_INVQ_WAIT: if (div_out_valid) begin
          if (!finite(div_z_o)) begin fail_r <= 1'b1; state_r <= ST_DONE; end
          else begin b_issue_r <= '0; b_complete_r <= '0; b_tag0_valid_r <= 1'b0; b_tag1_valid_r <= 1'b0; inv_q_r <= div_z_o; state_r <= ST_A_RUN; end
        end
        ST_A_RUN: begin
          b_tag1_valid_r <= b_tag0_valid_r;
          b_tag1_job_r <= b_tag0_job_r;
          b_tag1_k_r <= b_tag0_k_r;
          b_tag0_valid_r <= fma_v_i && fma_ready;
          if (fma_v_i && fma_ready) begin
            b_tag0_job_r <= batch_job(b_issue_r);
            b_tag0_k_r <= batch_k(b_issue_r);
            b_issue_r <= b_issue_r + 1'b1;
          end
          if (fma_v_o && b_tag1_valid_r) begin
            a_matrix_r[b_tag1_job_r] <= fma_z_o;
            b_complete_r <= b_complete_r + 1'b1;
            if (b_complete_r == 26) begin
              b_issue_r <= '0; b_complete_r <= '0;
              b_tag0_valid_r <= 1'b0; b_tag1_valid_r <= 1'b0;
              state_r <= ST_T_NUM_ISSUE;
            end
          end
        end
        ST_T_NUM_ISSUE: begin
          b_tag1_valid_r <= b_tag0_valid_r; b_tag1_job_r <= b_tag0_job_r;
          b_tag0_valid_r <= fma_v_i && fma_ready;
          if (fma_v_i && fma_ready) begin b_tag0_job_r <= b_issue_r[3:0]; b_issue_r <= b_issue_r + 1'b1; end
          if (fma_v_o && b_tag1_valid_r) begin
            t_numerator_r[b_tag1_job_r] <= fma_z_o;
            b_complete_r <= b_complete_r + 1'b1;
            if (b_complete_r == 8) begin
              b_issue_r <= '0; b_complete_r <= '0; b_tag0_valid_r <= 1'b0; b_tag1_valid_r <= 1'b0;
              state_r <= ST_T_ADJ_ISSUE;
            end
          end
        end
        ST_T_ADJ_ISSUE: begin
          b_tag1_valid_r <= b_tag0_valid_r; b_tag1_job_r <= b_tag0_job_r;
          b_tag0_valid_r <= fma_v_i && fma_ready;
          if (fma_v_i && fma_ready) begin b_tag0_job_r <= b_issue_r[3:0]; b_issue_r <= b_issue_r + 1'b1; end
          if (fma_v_o && b_tag1_valid_r) begin
            t_adjusted_r[b_tag1_job_r] <= fma_z_o;
            b_complete_r <= b_complete_r + 1'b1;
            if (b_complete_r == 8) begin
              b_issue_r <= '0; b_complete_r <= '0; b_tag0_valid_r <= 1'b0; b_tag1_valid_r <= 1'b0;
              state_r <= ST_T_SCALE_ISSUE;
            end
          end
        end
        ST_T_SCALE_ISSUE: begin
          b_tag1_valid_r <= b_tag0_valid_r; b_tag1_job_r <= b_tag0_job_r;
          b_tag0_valid_r <= fma_v_i && fma_ready;
          if (fma_v_i && fma_ready) begin b_tag0_job_r <= b_issue_r[3:0]; b_issue_r <= b_issue_r + 1'b1; end
          if (fma_v_o && b_tag1_valid_r) begin
            t_matrix_r[b_tag1_job_r] <= fma_z_o;
            b_complete_r <= b_complete_r + 1'b1;
            if (b_complete_r == 8) begin
              t_cache_valid_r <= 1'b1;
              for (int index = 0; index < 3; index++) t_cache_rotation_r[index] <= rotation_r[index];
              for (int index = 0; index < 9; index++) begin
                t_cache_matrix_r[index] <= matrix_r[index];
                t_cache_value_r[index] <= (b_tag1_job_r == index) ? fma_z_o : t_matrix_r[index];
              end
              b_issue_r <= '0; b_complete_r <= '0; b_tag0_valid_r <= 1'b0; b_tag1_valid_r <= 1'b0;
              state_r <= ST_B_RUN;
            end
          end
        end
        ST_B_RUN: begin
          b_tag1_valid_r <= b_tag0_valid_r;
          b_tag1_job_r <= b_tag0_job_r;
          b_tag1_k_r <= b_tag0_k_r;
          b_tag0_valid_r <= fma_v_i && fma_ready;
          if (fma_v_i && fma_ready) begin
            b_tag0_job_r <= batch_job(b_issue_r);
            b_tag0_k_r <= batch_k(b_issue_r);
            b_issue_r <= b_issue_r + 1'b1;
          end
          if (fma_v_o && b_tag1_valid_r) begin
            b_matrix_r[b_tag1_job_r] <= fma_z_o;
            b_complete_r <= b_complete_r + 1'b1;
            if (b_complete_r == 26) begin b_issue_r <= '0; b_complete_r <= '0; b_tag0_valid_r <= 1'b0; b_tag1_valid_r <= 1'b0; state_r <= ST_D_RUN; end
          end
        end
        ST_D_RUN: begin
          b_tag1_valid_r <= b_tag0_valid_r;
          b_tag1_job_r <= b_tag0_job_r;
          b_tag1_k_r <= b_tag0_k_r;
          b_tag0_valid_r <= fma_v_i && fma_ready;
          if (fma_v_i && fma_ready) begin
            b_tag0_job_r <= batch_job(b_issue_r);
            b_tag0_k_r <= batch_k(b_issue_r);
            b_issue_r <= b_issue_r + 1'b1;
          end
          if (fma_v_o && b_tag1_valid_r) begin
            jacobian_r[b_tag1_job_r] <= fma_z_o;
            b_complete_r <= b_complete_r + 1'b1;
            if (b_complete_r == 26) state_r <= ST_DONE;
          end
        end
        ST_DONE: if (result_ready_i) state_r <= ST_IDLE;
        default: state_r <= ST_IDLE;
      endcase
    end
  end
endmodule

// Shared-fabric requester for d(exp(w) * point)/dw with an external R matrix.
// The production BA path uses this control-only implementation.
module ba_so3_point_jacobian_shared
  import gbp_op_pkg::*;
(
    input logic clk_i, input logic reset_i,
    input logic start_valid_i, output logic start_ready_o,
    input logic [3*32-1:0] start_rotation_flat_i,
    input logic [3*32-1:0] start_point_flat_i,
    input logic [3*32-1:0] start_translation_flat_i,
    input logic [9*32-1:0] start_rotation_matrix_flat_i,
    input logic start_defer_matrix_i,
    input logic matrix_valid_i,
    output logic matrix_ready_o,
    input logic [9*32-1:0] matrix_flat_i,
    output logic result_valid_o, input logic result_ready_i,
    output logic [9*32-1:0] result_jacobian_flat_o,
    output logic point_valid_o,
    output logic [3*32-1:0] point_flat_o,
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
    output fp32_t ext_div_a_o,
    output fp32_t ext_div_b_o,
    input logic ext_div_valid_i,
    input fp32_t ext_div_z_i
);
  localparam fp32_t FP_ZERO = 32'h00000000;
  localparam fp32_t FP_ONE = 32'h3f800000;
  localparam fp32_t FP_EPSILON_SQ = 32'h322bcc77;

  typedef enum logic [3:0] {
    STS_IDLE, STS_Q0, STS_Q1, STS_Q2,
    STS_INVQ_ISSUE, STS_INVQ_WAIT, STS_WAIT_MATRIX,
    STS_A, STS_TNUM, STS_TADJ, STS_TSCALE,
    STS_B, STS_D, STS_DONE
  } state_e;
  state_e state_r;
  fp32_t rotation_r [0:2], point_r [0:2];
  fp32_t transformed_point_r [0:2];
  fp32_t matrix_r [0:8], a_matrix_r [0:8], t_numerator_r [0:8];
  fp32_t t_adjusted_r [0:8], t_matrix_r [0:8], b_matrix_r [0:8];
  fp32_t jacobian_r [0:8];
  fp32_t q_r, inv_q_r;
  logic [1:0] k_r;
  logic [11:0] issue_pending_r;
  logic [4:0] response_count_r, response_seen;
  logic fail_r, input_finite, matrix_update_finite, matrix_available_r;
  logic point_computed_r;
  logic t_cache_valid_r, t_cache_hit;
  fp32_t t_cache_rotation_r [0:2];
  fp32_t t_cache_matrix_r [0:8], t_cache_value_r [0:8];

  function automatic logic finite(input fp32_t value);
    finite = (value[30:23] != 8'hff);
  endfunction
  function automatic fp32_t neg(input fp32_t value);
    neg = {~value[31], value[30:0]};
  endfunction
  function automatic logic [1:0] element_row(input logic [3:0] index);
    if (index < 4'd3) element_row = 2'd0;
    else if (index < 4'd6) element_row = 2'd1;
    else element_row = 2'd2;
  endfunction
  function automatic logic [1:0] element_col(input logic [3:0] index);
    case (index)
      4'd0, 4'd3, 4'd6: element_col = 2'd0;
      4'd1, 4'd4, 4'd7: element_col = 2'd1;
      default: element_col = 2'd2;
    endcase
  endfunction
  function automatic fp32_t rotation_skew(input logic [1:0] row, input logic [1:0] col);
    case ({row, col})
      4'b0000, 4'b0101, 4'b1010: rotation_skew = FP_ZERO;
      4'b0001: rotation_skew = neg(rotation_r[2]);
      4'b0010: rotation_skew = rotation_r[1];
      4'b0100: rotation_skew = rotation_r[2];
      4'b0110: rotation_skew = neg(rotation_r[0]);
      4'b1000: rotation_skew = neg(rotation_r[1]);
      4'b1001: rotation_skew = rotation_r[0];
      default: rotation_skew = FP_ZERO;
    endcase
  endfunction
  function automatic fp32_t point_skew(input logic [1:0] row, input logic [1:0] col);
    case ({row, col})
      4'b0000, 4'b0101, 4'b1010: point_skew = FP_ZERO;
      4'b0001: point_skew = neg(point_r[2]);
      4'b0010: point_skew = point_r[1];
      4'b0100: point_skew = point_r[2];
      4'b0110: point_skew = neg(point_r[0]);
      4'b1000: point_skew = neg(point_r[1]);
      4'b1001: point_skew = point_r[0];
      default: point_skew = FP_ZERO;
    endcase
  endfunction

  assign start_ready_o = (state_r == STS_IDLE);
  assign result_valid_o = (state_r == STS_DONE);
  assign result_fail_o = fail_r;
  assign point_valid_o = point_computed_r;
  assign ext_div_valid_o = (state_r == STS_INVQ_ISSUE);
  assign ext_div_a_o = FP_ONE;
  assign ext_div_b_o = q_r;
  assign matrix_ready_o = (state_r != STS_IDLE) && (state_r != STS_DONE)
                        && !matrix_available_r;
  always_comb begin
    for (int index = 0; index < 9; index++)
      result_jacobian_flat_o[index*32 +: 32] = jacobian_r[index];
    for (int index = 0; index < 3; index++)
      point_flat_o[index*32 +: 32] = transformed_point_r[index];

    input_finite = 1'b1;
    for (int index = 0; index < 3; index++) begin
      if (!finite(start_rotation_flat_i[index*32 +: 32])) input_finite = 1'b0;
      if (!finite(start_point_flat_i[index*32 +: 32])) input_finite = 1'b0;
    end
    matrix_update_finite = 1'b1;
    for (int index = 0; index < 9; index++) begin
      if (!finite(matrix_flat_i[index*32 +: 32])) matrix_update_finite = 1'b0;
      if (!start_defer_matrix_i
          && !finite(start_rotation_matrix_flat_i[index*32 +: 32])) input_finite = 1'b0;
    end

    t_cache_hit = t_cache_valid_r;
    for (int index = 0; index < 3; index++)
      if (start_rotation_flat_i[index*32 +: 32] != t_cache_rotation_r[index])
        t_cache_hit = 1'b0;
    if (start_defer_matrix_i) begin
      t_cache_hit = 1'b0;
    end else begin
      for (int index = 0; index < 9; index++)
        if (start_rotation_matrix_flat_i[index*32 +: 32] != t_cache_matrix_r[index])
          t_cache_hit = 1'b0;
    end
  end

  always_comb begin
    ext_fma_valid_o = issue_pending_r;
    ext_fma_op_flat_o = '0;
    ext_fma_a_flat_o = '0;
    ext_fma_b_flat_o = '0;
    ext_fma_c_flat_o = '0;
    ext_fma_tag_flat_o = '0;
    for (int slot = 0; slot < 12; slot++)
      ext_fma_tag_flat_o[slot*4 +: 4] = slot[3:0];
    unique case (state_r)
      STS_Q0: begin
        ext_fma_a_flat_o[0 +: 32] = rotation_r[0];
        ext_fma_b_flat_o[0 +: 32] = rotation_r[0];
      end
      STS_Q1: begin
        ext_fma_a_flat_o[0 +: 32] = rotation_r[1];
        ext_fma_b_flat_o[0 +: 32] = rotation_r[1];
        ext_fma_c_flat_o[0 +: 32] = q_r;
      end
      STS_Q2: begin
        ext_fma_a_flat_o[0 +: 32] = rotation_r[2];
        ext_fma_b_flat_o[0 +: 32] = rotation_r[2];
        ext_fma_c_flat_o[0 +: 32] = q_r;
      end
      STS_A: for (int index = 0; index < 9; index++) begin
        ext_fma_a_flat_o[index*32 +: 32] = matrix_r[k_r*3+element_row(index[3:0])];
        ext_fma_b_flat_o[index*32 +: 32] = rotation_skew(k_r, element_col(index[3:0]));
        if (k_r != 2'd0) ext_fma_c_flat_o[index*32 +: 32] = a_matrix_r[index];
      end
      STS_TNUM: for (int index = 0; index < 9; index++) begin
        ext_fma_a_flat_o[index*32 +: 32] = rotation_r[element_row(index[3:0])];
        ext_fma_b_flat_o[index*32 +: 32] = rotation_r[element_col(index[3:0])];
        ext_fma_c_flat_o[index*32 +: 32] = a_matrix_r[index];
      end
      STS_TADJ: for (int index = 0; index < 9; index++) begin
        ext_fma_op_flat_o[index*3 +: 3] = 3'b010;
        ext_fma_a_flat_o[index*32 +: 32] = FP_ONE;
        ext_fma_b_flat_o[index*32 +: 32] =
          rotation_skew(element_row(index[3:0]), element_col(index[3:0]));
        ext_fma_c_flat_o[index*32 +: 32] = t_numerator_r[index];
      end
      STS_TSCALE: for (int index = 0; index < 9; index++) begin
        ext_fma_a_flat_o[index*32 +: 32] = t_adjusted_r[index];
        ext_fma_b_flat_o[index*32 +: 32] = inv_q_r;
      end
      STS_B: begin
        for (int index = 0; index < 9; index++) begin
          ext_fma_a_flat_o[index*32 +: 32] = neg(matrix_r[element_row(index[3:0])*3+k_r]);
          ext_fma_b_flat_o[index*32 +: 32] = point_skew(k_r, element_col(index[3:0]));
          if (k_r != 2'd0) ext_fma_c_flat_o[index*32 +: 32] = b_matrix_r[index];
        end
        for (int row = 0; row < 3; row++) begin
          ext_fma_a_flat_o[(9+row)*32 +: 32] = matrix_r[row*3+k_r];
          ext_fma_b_flat_o[(9+row)*32 +: 32] = point_r[k_r];
          ext_fma_c_flat_o[(9+row)*32 +: 32] = transformed_point_r[row];
        end
      end
      STS_D: for (int index = 0; index < 9; index++) begin
        ext_fma_a_flat_o[index*32 +: 32] = b_matrix_r[element_row(index[3:0])*3+k_r];
        ext_fma_b_flat_o[index*32 +: 32] = t_matrix_r[k_r*3+element_col(index[3:0])];
        if (k_r != 2'd0) ext_fma_c_flat_o[index*32 +: 32] = jacobian_r[index];
      end
      default: begin end
    endcase
  end

  always_comb begin
    response_seen = '0;
    for (int lane = 0; lane < 12; lane++)
      if (ext_fma_valid_i[lane]) response_seen = response_seen + 1'b1;
  end

  always_ff @(posedge clk_i) begin
    if (reset_i) begin
      state_r <= STS_IDLE;
      q_r <= FP_ZERO;
      inv_q_r <= FP_ZERO;
      k_r <= '0;
      issue_pending_r <= '0;
      response_count_r <= '0;
      fail_r <= 1'b0;
      matrix_available_r <= 1'b0;
      point_computed_r <= 1'b0;
      t_cache_valid_r <= 1'b0;
      for (int index = 0; index < 3; index++) begin
        rotation_r[index] <= FP_ZERO;
        point_r[index] <= FP_ZERO;
        transformed_point_r[index] <= FP_ZERO;
        t_cache_rotation_r[index] <= FP_ZERO;
      end
      for (int index = 0; index < 9; index++) begin
        matrix_r[index] <= FP_ZERO;
        a_matrix_r[index] <= FP_ZERO;
        t_numerator_r[index] <= FP_ZERO;
        t_adjusted_r[index] <= FP_ZERO;
        t_matrix_r[index] <= FP_ZERO;
        b_matrix_r[index] <= FP_ZERO;
        jacobian_r[index] <= FP_ZERO;
        t_cache_matrix_r[index] <= FP_ZERO;
        t_cache_value_r[index] <= FP_ZERO;
      end
    end else begin
      for (int slot = 0; slot < 12; slot++)
        if (ext_fma_valid_o[slot] && ext_fma_ready_i[slot])
          issue_pending_r[slot] <= 1'b0;
      if (response_seen != 0) response_count_r <= response_count_r + response_seen;

      unique case (state_r)
        STS_IDLE: if (start_valid_i && start_ready_o) begin
          for (int index = 0; index < 3; index++) begin
            rotation_r[index] <= start_rotation_flat_i[index*32 +: 32];
            point_r[index] <= start_point_flat_i[index*32 +: 32];
            transformed_point_r[index] <= start_translation_flat_i[index*32 +: 32];
          end
          for (int index = 0; index < 9; index++) begin
            if (!start_defer_matrix_i)
              matrix_r[index] <= start_rotation_matrix_flat_i[index*32 +: 32];
            jacobian_r[index] <= FP_ZERO;
          end
          matrix_available_r <= !start_defer_matrix_i;
          point_computed_r <= 1'b0;
          fail_r <= !input_finite;
          response_count_r <= '0;
          if (!input_finite) begin
            issue_pending_r <= '0;
            state_r <= STS_DONE;
          end else if (t_cache_hit) begin
            for (int index = 0; index < 9; index++) begin
              matrix_r[index] <= t_cache_matrix_r[index];
              t_matrix_r[index] <= t_cache_value_r[index];
            end
            k_r <= 2'd0;
            issue_pending_r <= 12'hfff;
            state_r <= STS_B;
          end else begin
            issue_pending_r <= 12'h001;
            state_r <= STS_Q0;
          end
        end
        STS_Q0, STS_Q1, STS_Q2: begin
          for (int lane = 0; lane < 12; lane++)
            if (ext_fma_valid_i[lane]) q_r <= ext_fma_z_flat_i[lane*32 +: 32];
          if ((response_count_r + response_seen) == 5'd1) begin
            response_count_r <= '0;
            if (state_r == STS_Q0) begin issue_pending_r <= 12'h001; state_r <= STS_Q1; end
            else if (state_r == STS_Q1) begin issue_pending_r <= 12'h001; state_r <= STS_Q2; end
            else begin
              for (int lane = 0; lane < 12; lane++) if (ext_fma_valid_i[lane]) begin
                if (!finite(ext_fma_z_flat_i[lane*32 +: 32])) begin
                  fail_r <= 1'b1;
                  issue_pending_r <= '0;
                  state_r <= STS_DONE;
                end else if ((ext_fma_z_flat_i[lane*32 +: 32] & 32'h7fff_ffff)
                             < (FP_EPSILON_SQ & 32'h7fff_ffff)) begin
                  issue_pending_r <= '0;
                  state_r <= STS_DONE;
                end else begin
                  issue_pending_r <= '0;
                  state_r <= STS_INVQ_ISSUE;
                end
              end
            end
          end
        end
        STS_INVQ_ISSUE: if (ext_div_ready_i) state_r <= STS_INVQ_WAIT;
        STS_INVQ_WAIT: if (ext_div_valid_i) begin
          if (!finite(ext_div_z_i)) begin
            fail_r <= 1'b1;
            state_r <= STS_DONE;
          end else begin
            inv_q_r <= ext_div_z_i;
            response_count_r <= '0;
            if (matrix_available_r) begin
              k_r <= 2'd0;
              issue_pending_r <= 12'h1ff;
              state_r <= STS_A;
            end else begin
              issue_pending_r <= '0;
              state_r <= STS_WAIT_MATRIX;
            end
          end
        end
        // The divider response and deferred rotation matrix may be accepted in
        // the same cycle.  In that case STS_INVQ_WAIT observes the old
        // matrix_available_r value while the matrix capture below sets it for
        // the next cycle.  Re-check the registered availability here so that
        // the transaction cannot remain parked after the matrix has arrived.
        STS_WAIT_MATRIX: if (matrix_available_r) begin
          k_r <= 2'd0;
          issue_pending_r <= 12'h1ff;
          response_count_r <= '0;
          state_r <= STS_A;
        end
        STS_A, STS_B, STS_D: begin
          for (int lane = 0; lane < 12; lane++) if (ext_fma_valid_i[lane]) begin
            logic [3:0] index;
            index = ext_fma_tag_flat_i[lane*4 +: 4];
            if ((state_r == STS_B) && (index >= 4'd9) && (index < 4'd12)) begin
              transformed_point_r[index-4'd9] <= ext_fma_z_flat_i[lane*32 +: 32];
            end else if (index < 4'd9) begin
              if (state_r == STS_A) a_matrix_r[index] <= ext_fma_z_flat_i[lane*32 +: 32];
              else if (state_r == STS_B) b_matrix_r[index] <= ext_fma_z_flat_i[lane*32 +: 32];
              else jacobian_r[index] <= ext_fma_z_flat_i[lane*32 +: 32];
            end
          end
          if ((response_count_r + response_seen)
              == ((state_r == STS_B) ? 5'd12 : 5'd9)) begin
            response_count_r <= '0;
            if (k_r != 2'd2) begin
              k_r <= k_r + 1'b1;
              issue_pending_r <= (state_r == STS_B) ? 12'hfff : 12'h1ff;
            end else if (state_r == STS_A) begin
              issue_pending_r <= 12'h1ff;
              state_r <= STS_TNUM;
            end else if (state_r == STS_B) begin
              k_r <= 2'd0;
              issue_pending_r <= 12'h1ff;
              point_computed_r <= 1'b1;
              state_r <= STS_D;
            end else begin
              issue_pending_r <= '0;
              state_r <= STS_DONE;
            end
          end
        end
        STS_TNUM, STS_TADJ, STS_TSCALE: begin
          for (int lane = 0; lane < 12; lane++) if (ext_fma_valid_i[lane]) begin
            logic [3:0] index;
            index = ext_fma_tag_flat_i[lane*4 +: 4];
            if (index < 4'd9) begin
              if (state_r == STS_TNUM) t_numerator_r[index] <= ext_fma_z_flat_i[lane*32 +: 32];
              else if (state_r == STS_TADJ) t_adjusted_r[index] <= ext_fma_z_flat_i[lane*32 +: 32];
              else t_matrix_r[index] <= ext_fma_z_flat_i[lane*32 +: 32];
            end
          end
          if ((response_count_r + response_seen) == 5'd9) begin
            response_count_r <= '0;
            issue_pending_r <= (state_r == STS_TSCALE) ? 12'hfff : 12'h1ff;
            if (state_r == STS_TNUM) state_r <= STS_TADJ;
            else if (state_r == STS_TADJ) state_r <= STS_TSCALE;
            else begin
              t_cache_valid_r <= 1'b1;
              for (int index = 0; index < 3; index++)
                t_cache_rotation_r[index] <= rotation_r[index];
              for (int index = 0; index < 9; index++) begin
                t_cache_matrix_r[index] <= matrix_r[index];
                t_cache_value_r[index] <= t_matrix_r[index];
              end
              for (int lane = 0; lane < 12; lane++) if (ext_fma_valid_i[lane])
                if (ext_fma_tag_flat_i[lane*4 +: 4] < 4'd9)
                  t_cache_value_r[ext_fma_tag_flat_i[lane*4 +: 4]] <=
                    ext_fma_z_flat_i[lane*32 +: 32];
              k_r <= 2'd0;
              state_r <= STS_B;
            end
          end
        end
        STS_DONE: if (result_ready_i) state_r <= STS_IDLE;
        default: state_r <= STS_IDLE;
      endcase
      if (matrix_valid_i && matrix_ready_o) begin
        if (!matrix_update_finite) begin
          fail_r <= 1'b1;
          issue_pending_r <= '0;
          state_r <= STS_DONE;
        end else begin
          matrix_available_r <= 1'b1;
          for (int index = 0; index < 9; index++)
            matrix_r[index] <= matrix_flat_i[index*32 +: 32];
          if (state_r == STS_WAIT_MATRIX) begin
            k_r <= 2'd0;
            issue_pending_r <= 12'h1ff;
            response_count_r <= '0;
            state_r <= STS_A;
          end
        end
      end
    end
  end
endmodule
