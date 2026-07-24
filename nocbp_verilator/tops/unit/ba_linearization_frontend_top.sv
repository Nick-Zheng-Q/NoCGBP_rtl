module ba_linearization_frontend_top
  import gbp_op_pkg::*;
(
    input logic clk_i, input logic reset_i,
    input logic start_valid_i, output logic start_ready_o,
    input logic start_use_cache_i,
    input logic [9*32-1:0] start_state_flat_i,
    input logic [4*32-1:0] start_intrinsics_flat_i,
    input logic [2*32-1:0] start_measurement_flat_i,
    input logic [2*32-1:0] start_cached_prediction_flat_i,
    input logic [2*9*32-1:0] start_cached_jacobian_flat_i,
    input logic [31:0] start_base_variance_i,
    input logic [31:0] start_threshold_i,
    output logic result_valid_o, input logic result_ready_i,
    output logic [2*32-1:0] result_prediction_flat_o,
    output logic [2*32-1:0] result_residual_flat_o,
    output logic [2*9*32-1:0] result_jacobian_flat_o,
    output logic [31:0] result_variance_o, output logic result_robust_o,
    output logic [9*32-1:0] result_eta_flat_o,
    output logic [9*9*32-1:0] result_lambda_flat_o,
    output logic result_fail_o
);
  logic [11:0] fma_req, fma_ready, fma_rsp;
  logic [12*3-1:0] fma_op_flat;
  logic [12*32-1:0] fma_a_flat, fma_b_flat, fma_c_flat, fma_z_flat;
  logic [12*8-1:0] fma_req_tag_flat, fma_rsp_tag_flat;
  logic [2:0] fma_op [12], core_fma_op [12];
  fp32_t fma_a [12], fma_b [12], fma_c [12], fma_z [12];
  fp32_t core_fma_a [12], core_fma_b [12], core_fma_c [12], core_fma_z [12];
  logic [7:0] fma_req_tag [12], fma_rsp_tag [12];
  logic div_req, div_ready, div_sqrt, div_rsp;
  fp32_t div_a, div_b, div_z;
  logic [7:0] div_req_tag, div_rsp_tag;

  for (genvar lane = 0; lane < 12; lane++) begin : gen_flatten
    assign fma_op[lane] = fma_op_flat[lane*3 +: 3];
    assign fma_a[lane] = fma_a_flat[lane*32 +: 32];
    assign fma_b[lane] = fma_b_flat[lane*32 +: 32];
    assign fma_c[lane] = fma_c_flat[lane*32 +: 32];
    assign fma_req_tag[lane] = fma_req_tag_flat[lane*8 +: 8];
    assign fma_z_flat[lane*32 +: 32] = fma_z[lane];
    assign fma_rsp_tag_flat[lane*8 +: 8] = fma_rsp_tag[lane];
    assign core_fma_op[lane] = '0;
    assign core_fma_a[lane] = '0;
    assign core_fma_b[lane] = '0;
    assign core_fma_c[lane] = '0;
  end

  gbp_shared_fp_fabric #(.FMA_LANES(12), .BA_TAG_W(8)) u_shared_fabric (
    .clk_i(clk_i), .reset_i(reset_i),
    .core_fma_valid_i('0), .core_fma_op_i(core_fma_op),
    .core_fma_a_i(core_fma_a), .core_fma_b_i(core_fma_b),
    .core_fma_c_i(core_fma_c), .core_fma_valid_o(), .core_fma_z_o(core_fma_z),
    .aux_fma_valid_i('0), .aux_fma_ready_o(),
    .aux_fma_op_i('{default:'0}), .aux_fma_a_i('{default:'0}),
    .aux_fma_b_i('{default:'0}), .aux_fma_c_i('{default:'0}),
    .aux_fma_valid_o(), .aux_fma_z_o(),
    .ba_fma_valid_i(fma_req), .ba_fma_ready_o(fma_ready),
    .ba_fma_op_i(fma_op), .ba_fma_a_i(fma_a), .ba_fma_b_i(fma_b),
    .ba_fma_c_i(fma_c), .ba_fma_tag_i(fma_req_tag),
    .ba_fma_valid_o(fma_rsp), .ba_fma_z_o(fma_z), .ba_fma_tag_o(fma_rsp_tag),
    .core_div_valid_i(1'b0), .core_div_ready_o(), .core_div_sqrt_i(1'b0),
    .core_div_a_i('0), .core_div_b_i('0), .core_div_valid_o(), .core_div_z_o(),
    .ba_div_valid_i(div_req), .ba_div_ready_o(div_ready),
    .ba_div_sqrt_i(div_sqrt), .ba_div_a_i(div_a), .ba_div_b_i(div_b),
    .ba_div_tag_i(div_req_tag), .ba_div_valid_o(div_rsp), .ba_div_z_o(div_z),
    .ba_div_tag_o(div_rsp_tag)
  );

  ba_linearization_frontend #(.EXTERNAL_ARITH_P(1'b1)) dut (
    .clk_i(clk_i), .reset_i(reset_i),
    .start_valid_i(start_valid_i), .start_ready_o(start_ready_o),
    .start_use_cache_i(start_use_cache_i),
    .start_state_flat_i(start_state_flat_i),
    .start_intrinsics_flat_i(start_intrinsics_flat_i),
    .start_measurement_flat_i(start_measurement_flat_i),
    .start_cached_prediction_flat_i(start_cached_prediction_flat_i),
    .start_cached_jacobian_flat_i(start_cached_jacobian_flat_i),
    .start_base_variance_i(start_base_variance_i),
    .start_threshold_i(start_threshold_i),
    .result_valid_o(result_valid_o), .result_ready_i(result_ready_i),
    .result_prediction_flat_o(result_prediction_flat_o),
    .result_residual_flat_o(result_residual_flat_o),
    .result_jacobian_flat_o(result_jacobian_flat_o),
    .result_variance_o(result_variance_o), .result_robust_o(result_robust_o),
    .result_eta_flat_o(result_eta_flat_o),
    .result_lambda_flat_o(result_lambda_flat_o), .result_fail_o(result_fail_o),
    .ext_fma_valid_o(fma_req), .ext_fma_ready_i(fma_ready),
    .ext_fma_op_flat_o(fma_op_flat), .ext_fma_a_flat_o(fma_a_flat),
    .ext_fma_b_flat_o(fma_b_flat), .ext_fma_c_flat_o(fma_c_flat),
    .ext_fma_tag_flat_o(fma_req_tag_flat), .ext_fma_valid_i(fma_rsp),
    .ext_fma_z_flat_i(fma_z_flat), .ext_fma_tag_flat_i(fma_rsp_tag_flat),
    .ext_div_valid_o(div_req), .ext_div_ready_i(div_ready),
    .ext_div_sqrt_o(div_sqrt), .ext_div_a_o(div_a), .ext_div_b_o(div_b),
    .ext_div_tag_o(div_req_tag), .ext_div_valid_i(div_rsp),
    .ext_div_z_i(div_z), .ext_div_tag_i(div_rsp_tag)
  );
endmodule
