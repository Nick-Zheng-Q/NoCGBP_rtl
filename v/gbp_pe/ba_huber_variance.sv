// Registered FP32 Huber variance calculation for a 2D BA residual.
`include "HardFloat_consts.vi"
`include "HardFloat_specialize.vi"

module ba_huber_variance
  import gbp_op_pkg::*;
#(parameter bit EXTERNAL_ARITH_P = 1'b0)
(
    input  logic clk_i
    , input logic reset_i
    , input logic start_valid_i
    , output logic start_ready_o
    , input  logic [2*32-1:0] start_residual_flat_i
    , input  fp32_t start_base_variance_i
    , input  fp32_t start_threshold_i
    , output logic result_valid_o
    , input  logic result_ready_i
    , output fp32_t result_variance_o
    , output logic result_robust_o
    , output logic result_fail_o
    , output logic ext_fma_valid_o, input logic ext_fma_ready_i
    , output logic [2:0] ext_fma_op_o
    , output fp32_t ext_fma_a_o, output fp32_t ext_fma_b_o, output fp32_t ext_fma_c_o
    , input logic ext_fma_valid_i, input fp32_t ext_fma_z_i
    , output logic ext_div_valid_o, input logic ext_div_ready_i
    , output logic ext_div_sqrt_o, output fp32_t ext_div_a_o, output fp32_t ext_div_b_o
    , input logic ext_div_valid_i, input fp32_t ext_div_z_i
);

  localparam fp32_t FP_ZERO = 32'h00000000;
  localparam fp32_t FP_ONE = 32'h3f800000;
  localparam fp32_t FP_HALF = 32'h3f000000;
  localparam fp32_t FP_TWO = 32'h40000000;

  typedef enum logic [5:0] {
    ST_IDLE,
    ST_R0_ISSUE, ST_R0_WAIT, ST_R1_ISSUE, ST_R1_WAIT,
    ST_INLIER_T2_ISSUE, ST_INLIER_T2_WAIT,
    ST_INLIER_BOUND_ISSUE, ST_INLIER_BOUND_WAIT,
    ST_SQRT_R_ISSUE, ST_SQRT_R_WAIT,
    ST_SQRT_V_ISSUE, ST_SQRT_V_WAIT,
    ST_M_ISSUE, ST_M_WAIT,
    ST_T2_ISSUE, ST_T2_WAIT,
    ST_TM_ISSUE, ST_TM_WAIT,
    ST_HALF_T2_ISSUE, ST_HALF_T2_WAIT,
    ST_DIFF_ISSUE, ST_DIFF_WAIT,
    ST_DENOM_ISSUE, ST_DENOM_WAIT,
    ST_M2_ISSUE, ST_M2_WAIT,
    ST_NUM_ISSUE, ST_NUM_WAIT,
    ST_OUT_ISSUE, ST_OUT_WAIT,
    ST_DONE
  } state_e;
  state_e state_r;
  fp32_t residual_r [0:1];
  fp32_t base_variance_r, threshold_r;
  fp32_t mahalanobis_r;
  fp32_t temporary_r, residual_sq_r, numerator_r, denominator_r, result_variance_r;
  logic robust_r, fail_r;

  logic fma_v_i, fma_v_o;
  logic fma_ready;
  logic [2:0] fma_op_i;
  fp32_t fma_a_i, fma_b_i, fma_c_i, fma_z_o;
  logic div_in_ready, div_in_valid, div_out_valid;
  logic div_sqrt_op;
  fp32_t div_a_i, div_b_i, div_z_o;

  assign ext_fma_valid_o = fma_v_i;
  assign ext_fma_op_o = fma_op_i;
  assign ext_fma_a_o = fma_a_i;
  assign ext_fma_b_o = fma_b_i;
  assign ext_fma_c_o = fma_c_i;
  assign ext_div_valid_o = div_in_valid;
  assign ext_div_sqrt_o = div_sqrt_op;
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
          .inReady(div_in_ready), .inValid(div_in_valid), .sqrtOp(div_sqrt_op),
          .a(div_a_i), .b(div_b_i), .roundingMode(3'b000), .outValid(div_out_valid),
          .sqrtOpOut(), .out(div_z_o), .exceptionFlags()
      );
    end
  endgenerate

  function automatic logic positive_finite(input fp32_t value);
    positive_finite = !value[31] && (value[30:0] != '0) && (value[30:23] != 8'hff);
  endfunction
  function automatic logic finite(input fp32_t value);
    finite = (value[30:23] != 8'hff);
  endfunction

  assign start_ready_o = (state_r == ST_IDLE);
  assign result_valid_o = (state_r == ST_DONE);
  assign result_variance_o = result_variance_r;
  assign result_robust_o = robust_r;
  assign result_fail_o = fail_r;

  always_comb begin
    fma_v_i = 1'b0;
    fma_op_i = 3'b000;
    fma_a_i = FP_ZERO;
    fma_b_i = FP_ZERO;
    fma_c_i = FP_ZERO;
    div_in_valid = 1'b0;
    div_sqrt_op = 1'b0;
    div_a_i = FP_ZERO;
    div_b_i = FP_ONE;
    unique case (state_r)
      ST_R0_ISSUE: begin fma_v_i = 1'b1; fma_a_i = residual_r[0]; fma_b_i = residual_r[0]; end
      ST_R1_ISSUE: begin fma_v_i = 1'b1; fma_a_i = residual_r[1]; fma_b_i = residual_r[1]; fma_c_i = temporary_r; end
      ST_INLIER_T2_ISSUE: begin fma_v_i = 1'b1; fma_a_i = threshold_r; fma_b_i = threshold_r; end
      ST_INLIER_BOUND_ISSUE: begin fma_v_i = 1'b1; fma_a_i = temporary_r; fma_b_i = base_variance_r; end
      // m = sqrt(residual_sq / variance). This is algebraically equivalent to
      // sqrt(residual_sq) / sqrt(variance), but removes one div/sqrt request.
      ST_SQRT_R_ISSUE: begin div_in_valid = 1'b1; div_a_i = residual_sq_r; div_b_i = base_variance_r; end
      ST_SQRT_V_ISSUE: begin div_in_valid = 1'b1; div_sqrt_op = 1'b1; div_a_i = temporary_r; end
      ST_T2_ISSUE: begin fma_v_i = 1'b1; fma_a_i = threshold_r; fma_b_i = threshold_r; end
      ST_TM_ISSUE: begin fma_v_i = 1'b1; fma_a_i = threshold_r; fma_b_i = mahalanobis_r; end
      ST_HALF_T2_ISSUE: begin fma_v_i = 1'b1; fma_a_i = FP_HALF; fma_b_i = temporary_r; end
      ST_DIFF_ISSUE: begin fma_v_i = 1'b1; fma_op_i = 3'b010; fma_a_i = FP_ONE; fma_b_i = temporary_r; fma_c_i = denominator_r; end
      ST_DENOM_ISSUE: begin fma_v_i = 1'b1; fma_a_i = FP_TWO; fma_b_i = temporary_r; end
      ST_M2_ISSUE: begin fma_v_i = 1'b1; fma_a_i = mahalanobis_r; fma_b_i = mahalanobis_r; end
      ST_NUM_ISSUE: begin fma_v_i = 1'b1; fma_a_i = base_variance_r; fma_b_i = temporary_r; end
      ST_OUT_ISSUE: begin div_in_valid = 1'b1; div_a_i = numerator_r; div_b_i = denominator_r; end
      default: begin end
    endcase
  end

  always_ff @(posedge clk_i) begin
    if (reset_i) begin
      state_r <= ST_IDLE;
      residual_r[0] <= FP_ZERO; residual_r[1] <= FP_ZERO;
      base_variance_r <= FP_ZERO; threshold_r <= FP_ZERO;
      mahalanobis_r <= FP_ZERO;
      temporary_r <= FP_ZERO; residual_sq_r <= FP_ZERO; numerator_r <= FP_ZERO; denominator_r <= FP_ZERO;
      result_variance_r <= FP_ZERO; robust_r <= 1'b0; fail_r <= 1'b0;
    end else begin
      unique case (state_r)
        ST_IDLE: if (start_valid_i && start_ready_o) begin
          residual_r[0] <= start_residual_flat_i[0 +: 32];
          residual_r[1] <= start_residual_flat_i[32 +: 32];
          base_variance_r <= start_base_variance_i;
          threshold_r <= start_threshold_i;
          result_variance_r <= FP_ZERO;
          robust_r <= 1'b0;
          fail_r <= !positive_finite(start_base_variance_i) || !positive_finite(start_threshold_i);
          if (!positive_finite(start_base_variance_i) || !positive_finite(start_threshold_i)) begin
            state_r <= ST_DONE;
          end else if ((start_residual_flat_i[30:0] == '0) && (start_residual_flat_i[62:32] == '0)) begin
            // m=0 is strictly inside every valid positive Huber threshold.
            result_variance_r <= start_base_variance_i;
            robust_r <= 1'b0;
            state_r <= ST_DONE;
          end else begin
            state_r <= ST_R0_ISSUE;
          end
        end
        ST_R0_ISSUE: if (fma_ready) state_r <= ST_R0_WAIT;
        ST_R0_WAIT: if (fma_v_o) begin temporary_r <= fma_z_o; state_r <= ST_R1_ISSUE; end
        ST_R1_ISSUE: if (fma_ready) state_r <= ST_R1_WAIT;
        ST_R1_WAIT: if (fma_v_o) begin
          residual_sq_r <= fma_z_o;
          state_r <= finite(fma_z_o) ? ST_INLIER_T2_ISSUE : ST_DONE;
          if (!finite(fma_z_o)) fail_r <= 1'b1;
        end
        ST_INLIER_T2_ISSUE: if (fma_ready) state_r <= ST_INLIER_T2_WAIT;
        ST_INLIER_T2_WAIT: if (fma_v_o) begin
          temporary_r <= fma_z_o;
          state_r <= finite(fma_z_o) ? ST_INLIER_BOUND_ISSUE : ST_DONE;
          if (!finite(fma_z_o)) fail_r <= 1'b1;
        end
        ST_INLIER_BOUND_ISSUE: if (fma_ready) state_r <= ST_INLIER_BOUND_WAIT;
        ST_INLIER_BOUND_WAIT: if (fma_v_o) begin
          if (!finite(fma_z_o)) begin
            fail_r <= 1'b1;
            state_r <= ST_DONE;
          end else if (residual_sq_r[30:0] <= fma_z_o[30:0]) begin
            result_variance_r <= base_variance_r;
            robust_r <= 1'b0;
            state_r <= ST_DONE;
          end else begin
            state_r <= ST_SQRT_R_ISSUE;
          end
        end
        ST_SQRT_R_ISSUE: if (div_in_ready) state_r <= ST_SQRT_R_WAIT;
        ST_SQRT_R_WAIT: if (div_out_valid) begin temporary_r <= div_z_o; state_r <= finite(div_z_o) ? ST_SQRT_V_ISSUE : ST_DONE; if (!finite(div_z_o)) fail_r <= 1'b1; end
        ST_SQRT_V_ISSUE: if (div_in_ready) state_r <= ST_SQRT_V_WAIT;
        ST_SQRT_V_WAIT: if (div_out_valid) begin
          mahalanobis_r <= div_z_o;
          if (!finite(div_z_o)) begin fail_r <= 1'b1; state_r <= ST_DONE; end
          else if (div_z_o[30:0] <= threshold_r[30:0]) begin result_variance_r <= base_variance_r; robust_r <= 1'b0; state_r <= ST_DONE; end
          else state_r <= ST_T2_ISSUE;
        end
        ST_T2_ISSUE: if (fma_ready) state_r <= ST_T2_WAIT;
        ST_T2_WAIT: if (fma_v_o) begin temporary_r <= fma_z_o; state_r <= ST_TM_ISSUE; end
        ST_TM_ISSUE: if (fma_ready) state_r <= ST_TM_WAIT;
        ST_TM_WAIT: if (fma_v_o) begin denominator_r <= fma_z_o; state_r <= ST_HALF_T2_ISSUE; end
        ST_HALF_T2_ISSUE: if (fma_ready) state_r <= ST_HALF_T2_WAIT;
        ST_HALF_T2_WAIT: if (fma_v_o) begin temporary_r <= fma_z_o; state_r <= ST_DIFF_ISSUE; end
        ST_DIFF_ISSUE: if (fma_ready) state_r <= ST_DIFF_WAIT;
        ST_DIFF_WAIT: if (fma_v_o) begin temporary_r <= fma_z_o; state_r <= ST_DENOM_ISSUE; end
        ST_DENOM_ISSUE: if (fma_ready) state_r <= ST_DENOM_WAIT;
        ST_DENOM_WAIT: if (fma_v_o) begin denominator_r <= fma_z_o; state_r <= positive_finite(fma_z_o) ? ST_M2_ISSUE : ST_DONE; if (!positive_finite(fma_z_o)) fail_r <= 1'b1; end
        ST_M2_ISSUE: if (fma_ready) state_r <= ST_M2_WAIT;
        ST_M2_WAIT: if (fma_v_o) begin temporary_r <= fma_z_o; state_r <= ST_NUM_ISSUE; end
        ST_NUM_ISSUE: if (fma_ready) state_r <= ST_NUM_WAIT;
        ST_NUM_WAIT: if (fma_v_o) begin numerator_r <= fma_z_o; state_r <= ST_OUT_ISSUE; end
        ST_OUT_ISSUE: if (div_in_ready) state_r <= ST_OUT_WAIT;
        ST_OUT_WAIT: if (div_out_valid) begin result_variance_r <= div_z_o; robust_r <= 1'b1; if (!positive_finite(div_z_o)) fail_r <= 1'b1; state_r <= ST_DONE; end
        ST_DONE: if (result_ready_i) state_r <= ST_IDLE;
        default: state_r <= ST_IDLE;
      endcase
    end
  end
endmodule

// Multi-candidate Huber requester for the production shared arithmetic fabric.
module ba_huber_variance_shared
  import gbp_op_pkg::*;
(
    input logic clk_i, input logic reset_i,
    input logic start_valid_i, output logic start_ready_o,
    input logic [2*32-1:0] start_residual_flat_i,
    input fp32_t start_base_variance_i,
    input fp32_t start_threshold_i,
    output logic result_valid_o, input logic result_ready_i,
    output fp32_t result_variance_o,
    output logic result_robust_o, output logic result_fail_o,
    output logic [2:0] ext_fma_valid_o,
    input logic [2:0] ext_fma_ready_i,
    output logic [3*3-1:0] ext_fma_op_flat_o,
    output logic [3*32-1:0] ext_fma_a_flat_o,
    output logic [3*32-1:0] ext_fma_b_flat_o,
    output logic [3*32-1:0] ext_fma_c_flat_o,
    output logic [3*2-1:0] ext_fma_tag_flat_o,
    input logic [2:0] ext_fma_valid_i,
    input logic [3*32-1:0] ext_fma_z_flat_i,
    input logic [3*2-1:0] ext_fma_tag_flat_i,
    output logic ext_div_valid_o, input logic ext_div_ready_i,
    output logic ext_div_sqrt_o,
    output fp32_t ext_div_a_o, output fp32_t ext_div_b_o,
    input logic ext_div_valid_i, input fp32_t ext_div_z_i
);
  localparam fp32_t FP_ZERO = 32'h00000000;
  localparam fp32_t FP_ONE = 32'h3f800000;
  localparam fp32_t FP_TWO = 32'h40000000;

  typedef enum logic [3:0] {
    STS_IDLE, STS_INITIAL, STS_BOUND, STS_CHECK,
    STS_RATIO_ISSUE, STS_RATIO_WAIT, STS_SQRT_ISSUE, STS_SQRT_WAIT,
    STS_TM, STS_DENOM, STS_OUT_ISSUE, STS_OUT_WAIT, STS_DONE
  } state_e;
  state_e state_r;
  fp32_t residual_r [0:1];
  fp32_t base_variance_r, threshold_r, threshold_sq_r;
  fp32_t residual_sq_r, inlier_bound_r, mahalanobis_r, tm_r, denominator_r;
  fp32_t result_variance_r;
  logic [2:0] issue_pending_r;
  logic [2:0] response_count_r, response_seen;
  logic robust_r, fail_r;
  fp32_t denom_value_w;

  function automatic logic positive_finite(input fp32_t value);
    positive_finite = !value[31] && (value[30:0] != '0)
                    && (value[30:23] != 8'hff);
  endfunction
  function automatic logic finite(input fp32_t value);
    finite = (value[30:23] != 8'hff);
  endfunction
  function automatic fp32_t neg(input fp32_t value);
    neg = {~value[31], value[30:0]};
  endfunction

  assign start_ready_o = (state_r == STS_IDLE);
  assign result_valid_o = (state_r == STS_DONE);
  assign result_variance_o = result_variance_r;
  assign result_robust_o = robust_r;
  assign result_fail_o = fail_r;
  assign ext_div_valid_o = (state_r == STS_RATIO_ISSUE)
                         || (state_r == STS_SQRT_ISSUE)
                         || (state_r == STS_OUT_ISSUE);
  assign ext_div_sqrt_o = (state_r == STS_SQRT_ISSUE);
  assign ext_div_a_o = (state_r == STS_SQRT_ISSUE) ? mahalanobis_r
                     : residual_sq_r;
  assign ext_div_b_o = (state_r == STS_RATIO_ISSUE) ? base_variance_r
                     : (state_r == STS_OUT_ISSUE) ? denominator_r : FP_ONE;

  always_comb begin
    ext_fma_valid_o = issue_pending_r;
    ext_fma_op_flat_o = '0;
    ext_fma_a_flat_o = '0;
    ext_fma_b_flat_o = '0;
    ext_fma_c_flat_o = '0;
    ext_fma_tag_flat_o = {2'd2, 2'd1, 2'd0};
    unique case (state_r)
      STS_INITIAL: begin
        ext_fma_a_flat_o[0 +: 32] = residual_r[0];
        ext_fma_b_flat_o[0 +: 32] = residual_r[0];
        ext_fma_a_flat_o[32 +: 32] = residual_r[1];
        ext_fma_b_flat_o[32 +: 32] = residual_r[1];
        ext_fma_a_flat_o[64 +: 32] = threshold_r;
        ext_fma_b_flat_o[64 +: 32] = threshold_r;
      end
      STS_BOUND: begin
        ext_fma_a_flat_o[0 +: 32] = FP_ONE;
        ext_fma_b_flat_o[0 +: 32] = residual_r[1];
        ext_fma_c_flat_o[0 +: 32] = residual_r[0];
        ext_fma_a_flat_o[32 +: 32] = threshold_sq_r;
        ext_fma_b_flat_o[32 +: 32] = base_variance_r;
      end
      STS_TM: begin
        ext_fma_a_flat_o[0 +: 32] = threshold_r;
        ext_fma_b_flat_o[0 +: 32] = mahalanobis_r;
      end
      STS_DENOM: begin
        ext_fma_a_flat_o[0 +: 32] = FP_TWO;
        ext_fma_b_flat_o[0 +: 32] = tm_r;
        ext_fma_c_flat_o[0 +: 32] = neg(threshold_sq_r);
      end
      default: begin end
    endcase
  end

  always_comb begin
    response_seen = '0;
    for (int lane = 0; lane < 3; lane++)
      if (ext_fma_valid_i[lane]) response_seen = response_seen + 1'b1;
  end

  always_comb begin
    denom_value_w = denominator_r;
    for (int lane = 0; lane < 3; lane++) begin
      if (ext_fma_valid_i[lane] && (state_r == STS_DENOM))
        denom_value_w = ext_fma_z_flat_i[lane*32 +: 32];
    end
  end

  always_ff @(posedge clk_i) begin
    if (reset_i) begin
      state_r <= STS_IDLE;
      residual_r[0] <= FP_ZERO;
      residual_r[1] <= FP_ZERO;
      base_variance_r <= FP_ZERO;
      threshold_r <= FP_ZERO;
      threshold_sq_r <= FP_ZERO;
      residual_sq_r <= FP_ZERO;
      inlier_bound_r <= FP_ZERO;
      mahalanobis_r <= FP_ZERO;
      tm_r <= FP_ZERO;
      denominator_r <= FP_ZERO;
      result_variance_r <= FP_ZERO;
      issue_pending_r <= '0;
      response_count_r <= '0;
      robust_r <= 1'b0;
      fail_r <= 1'b0;
    end else begin
      for (int slot = 0; slot < 3; slot++)
        if (ext_fma_valid_o[slot] && ext_fma_ready_i[slot])
          issue_pending_r[slot] <= 1'b0;
      if (response_seen != 0) response_count_r <= response_count_r + response_seen;

      unique case (state_r)
        STS_IDLE: if (start_valid_i && start_ready_o) begin
          residual_r[0] <= start_residual_flat_i[0 +: 32];
          residual_r[1] <= start_residual_flat_i[32 +: 32];
          base_variance_r <= start_base_variance_i;
          threshold_r <= start_threshold_i;
          result_variance_r <= FP_ZERO;
          robust_r <= 1'b0;
          fail_r <= !positive_finite(start_base_variance_i)
                 || !positive_finite(start_threshold_i);
          response_count_r <= '0;
          if (!positive_finite(start_base_variance_i)
              || !positive_finite(start_threshold_i)) begin
            issue_pending_r <= '0;
            state_r <= STS_DONE;
          end else if ((start_residual_flat_i[30:0] == '0)
                       && (start_residual_flat_i[62:32] == '0)) begin
            result_variance_r <= start_base_variance_i;
            issue_pending_r <= '0;
            state_r <= STS_DONE;
          end else begin
            issue_pending_r <= 3'b111;
            state_r <= STS_INITIAL;
          end
        end
        STS_INITIAL: begin
          for (int lane = 0; lane < 3; lane++) if (ext_fma_valid_i[lane]) begin
            case (ext_fma_tag_flat_i[lane*2 +: 2])
              2'd0: residual_r[0] <= ext_fma_z_flat_i[lane*32 +: 32];
              2'd1: residual_r[1] <= ext_fma_z_flat_i[lane*32 +: 32];
              default: threshold_sq_r <= ext_fma_z_flat_i[lane*32 +: 32];
            endcase
          end
          if ((response_count_r + response_seen) == 3'd3) begin
            issue_pending_r <= 3'b011;
            response_count_r <= '0;
            state_r <= STS_BOUND;
          end
        end
        STS_BOUND: begin
          for (int lane = 0; lane < 3; lane++) if (ext_fma_valid_i[lane]) begin
            if (ext_fma_tag_flat_i[lane*2 +: 2] == 2'd0)
              residual_sq_r <= ext_fma_z_flat_i[lane*32 +: 32];
            else
              inlier_bound_r <= ext_fma_z_flat_i[lane*32 +: 32];
          end
          if ((response_count_r + response_seen) == 3'd2) begin
            issue_pending_r <= '0;
            response_count_r <= '0;
            state_r <= STS_CHECK;
          end
        end
        STS_CHECK: begin
          if (!finite(residual_sq_r) || !finite(inlier_bound_r)) begin
            fail_r <= 1'b1;
            state_r <= STS_DONE;
          end else if (residual_sq_r[30:0] <= inlier_bound_r[30:0]) begin
            result_variance_r <= base_variance_r;
            state_r <= STS_DONE;
          end else begin
            state_r <= STS_RATIO_ISSUE;
          end
        end
        STS_RATIO_ISSUE: if (ext_div_ready_i) state_r <= STS_RATIO_WAIT;
        STS_RATIO_WAIT: if (ext_div_valid_i) begin
          mahalanobis_r <= ext_div_z_i;
          if (!finite(ext_div_z_i)) begin fail_r <= 1'b1; state_r <= STS_DONE; end
          else state_r <= STS_SQRT_ISSUE;
        end
        STS_SQRT_ISSUE: if (ext_div_ready_i) state_r <= STS_SQRT_WAIT;
        STS_SQRT_WAIT: if (ext_div_valid_i) begin
          mahalanobis_r <= ext_div_z_i;
          if (!finite(ext_div_z_i)) begin fail_r <= 1'b1; state_r <= STS_DONE; end
          else begin
            issue_pending_r <= 3'b001;
            response_count_r <= '0;
            state_r <= STS_TM;
          end
        end
        STS_TM: begin
          for (int lane = 0; lane < 3; lane++)
            if (ext_fma_valid_i[lane]) tm_r <= ext_fma_z_flat_i[lane*32 +: 32];
          if ((response_count_r + response_seen) == 3'd1) begin
            issue_pending_r <= 3'b001;
            response_count_r <= '0;
            state_r <= STS_DENOM;
          end
        end
        STS_DENOM: begin
          for (int lane = 0; lane < 3; lane++)
            if (ext_fma_valid_i[lane]) denominator_r <= ext_fma_z_flat_i[lane*32 +: 32];
          if ((response_count_r + response_seen) == 3'd1) begin
            issue_pending_r <= '0;
            response_count_r <= '0;
            if (!positive_finite(denom_value_w)) begin
              fail_r <= 1'b1;
              state_r <= STS_DONE;
            end else begin
              state_r <= STS_OUT_ISSUE;
            end
          end
        end
        STS_OUT_ISSUE: if (ext_div_ready_i) state_r <= STS_OUT_WAIT;
        STS_OUT_WAIT: if (ext_div_valid_i) begin
          result_variance_r <= ext_div_z_i;
          robust_r <= 1'b1;
          if (!positive_finite(ext_div_z_i)) fail_r <= 1'b1;
          state_r <= STS_DONE;
        end
        STS_DONE: if (result_ready_i) state_r <= STS_IDLE;
        default: state_r <= STS_IDLE;
      endcase
    end
  end
endmodule
