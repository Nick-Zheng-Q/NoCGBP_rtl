// ldlt_solve_core_top.sv
// Auto-generated unit-test wrapper for ldlt_solve_core

module ldlt_solve_core_top
  import gbp_op_pkg::*;
(
  input  logic clk_i,
  input  logic reset_i,

  // ldlt_solve_core
  input  logic     ldlt_req_valid_i,
  output logic     ldlt_req_ready_o,
  input  gbp_dim_e ldlt_req_dim_i,
  input  logic [2:0] ldlt_req_nrhs_i,
  input  logic [GBP_MAX_PACKED_VAR*32-1:0]            ldlt_req_A_flat_i,
  input  logic [GBP_MAX_VAR_DIM*GBP_MAX_RHS*32-1:0]   ldlt_req_B_flat_i,
  input  logic [31:0] ldlt_req_diag_lambda_i,
  input  logic [31:0] ldlt_req_pivot_eps_i,
  input  logic        ldlt_req_regularize_en_i,

  output logic     ldlt_rsp_valid_o,
  input  logic     ldlt_rsp_ready_i,
  output gbp_dim_e ldlt_rsp_dim_o,
  output logic [2:0] ldlt_rsp_nrhs_o,
  output logic [GBP_MAX_VAR_DIM*GBP_MAX_RHS*32-1:0] ldlt_rsp_X_flat_o,
  output logic     ldlt_rsp_fail_o,
  output logic     ldlt_rsp_regularized_o,
  output logic     ldlt_rsp_nan_guard_o,
  output logic [31:0] ldlt_rsp_min_pivot_o
);

  logic [7:0] ldlt_fma_valid, ldlt_fma_rsp_valid;
  logic [2:0] ldlt_fma_op [8];
  fp32_t ldlt_fma_a [8], ldlt_fma_b [8], ldlt_fma_c [8], ldlt_fma_z [8];
  logic [7:0] ldlt_aux_valid, ldlt_aux_ready, ldlt_aux_rsp_valid;
  logic [2:0] ldlt_aux_op [8];
  fp32_t ldlt_aux_a [8], ldlt_aux_b [8], ldlt_aux_c [8], ldlt_aux_z [8];
  logic ldlt_div_valid, ldlt_div_ready, ldlt_div_rsp_valid;
  fp32_t ldlt_div_a, ldlt_div_b, ldlt_div_z;

  logic [11:0] core_fma_valid, core_fma_rsp_valid;
  logic [2:0] core_fma_op [12];
  fp32_t core_fma_a [12], core_fma_b [12], core_fma_c [12], core_fma_z [12];
  logic [11:0] unused_ba_fma_ready, unused_ba_fma_valid;
  fp32_t unused_ba_fma_z [12];
  logic [7:0] unused_ba_fma_tag [12];

  always_comb begin
    core_fma_valid = '0;
    ldlt_fma_rsp_valid = core_fma_rsp_valid[7:0];
    for (int lane = 0; lane < 12; lane++) begin
      core_fma_op[lane] = '0;
      core_fma_a[lane] = '0;
      core_fma_b[lane] = '0;
      core_fma_c[lane] = '0;
      if (lane < 8) begin
        core_fma_valid[lane] = ldlt_fma_valid[lane];
        core_fma_op[lane] = ldlt_fma_op[lane];
        core_fma_a[lane] = ldlt_fma_a[lane];
        core_fma_b[lane] = ldlt_fma_b[lane];
        core_fma_c[lane] = ldlt_fma_c[lane];
        ldlt_fma_z[lane] = core_fma_z[lane];
      end
    end
  end

  ldlt_solve_core #(.EXTERNAL_SHARED_ARITH_P(1'b1)) u_ldlt (
    .clk_i                (clk_i),
    .reset_i              (reset_i),
    .req_valid_i          (ldlt_req_valid_i),
    .req_ready_o          (ldlt_req_ready_o),
    .req_dim_i            (ldlt_req_dim_i),
    .req_nrhs_i           (ldlt_req_nrhs_i),
    .req_A_flat_i         (ldlt_req_A_flat_i),
    .req_B_flat_i         (ldlt_req_B_flat_i),
    .req_diag_lambda_i    (ldlt_req_diag_lambda_i),
    .req_pivot_eps_i      (ldlt_req_pivot_eps_i),
    .req_regularize_en_i  (ldlt_req_regularize_en_i),
    .rsp_valid_o          (ldlt_rsp_valid_o),
    .rsp_ready_i          (ldlt_rsp_ready_i),
    .rsp_dim_o            (ldlt_rsp_dim_o),
    .rsp_nrhs_o           (ldlt_rsp_nrhs_o),
    .rsp_X_flat_o         (ldlt_rsp_X_flat_o),
    .rsp_fail_o           (ldlt_rsp_fail_o),
    .rsp_regularized_o    (ldlt_rsp_regularized_o),
    .rsp_nan_guard_o      (ldlt_rsp_nan_guard_o),
    .rsp_min_pivot_o      (ldlt_rsp_min_pivot_o),
    .shared_fma_valid_o   (ldlt_fma_valid),
    .shared_fma_op_o      (ldlt_fma_op),
    .shared_fma_a_o       (ldlt_fma_a),
    .shared_fma_b_o       (ldlt_fma_b),
    .shared_fma_c_o       (ldlt_fma_c),
    .shared_fma_valid_i   (ldlt_fma_rsp_valid),
    .shared_fma_z_i       (ldlt_fma_z),
    .shared_aux_fma_valid_o(ldlt_aux_valid),
    .shared_aux_fma_ready_i(ldlt_aux_ready),
    .shared_aux_fma_op_o  (ldlt_aux_op),
    .shared_aux_fma_a_o   (ldlt_aux_a),
    .shared_aux_fma_b_o   (ldlt_aux_b),
    .shared_aux_fma_c_o   (ldlt_aux_c),
    .shared_aux_fma_valid_i(ldlt_aux_rsp_valid),
    .shared_aux_fma_z_i   (ldlt_aux_z),
    .shared_div_valid_o   (ldlt_div_valid),
    .shared_div_ready_i   (ldlt_div_ready),
    .shared_div_a_o       (ldlt_div_a),
    .shared_div_b_o       (ldlt_div_b),
    .shared_div_valid_i   (ldlt_div_rsp_valid),
    .shared_div_z_i       (ldlt_div_z)
  );

  gbp_shared_fp_fabric u_fabric (
    .clk_i(clk_i), .reset_i(reset_i),
    .core_fma_valid_i(core_fma_valid), .core_fma_op_i(core_fma_op),
    .core_fma_a_i(core_fma_a), .core_fma_b_i(core_fma_b),
    .core_fma_c_i(core_fma_c), .core_fma_valid_o(core_fma_rsp_valid),
    .core_fma_z_o(core_fma_z),
    .aux_fma_valid_i(ldlt_aux_valid), .aux_fma_ready_o(ldlt_aux_ready),
    .aux_fma_op_i(ldlt_aux_op), .aux_fma_a_i(ldlt_aux_a),
    .aux_fma_b_i(ldlt_aux_b), .aux_fma_c_i(ldlt_aux_c),
    .aux_fma_valid_o(ldlt_aux_rsp_valid), .aux_fma_z_o(ldlt_aux_z),
    .ba_fma_valid_i('1),
    .ba_fma_ready_o(unused_ba_fma_ready), .ba_fma_op_i('{default:'0}),
    .ba_fma_a_i('{default:'0}), .ba_fma_b_i('{default:'0}),
    .ba_fma_c_i('{default:'0}), .ba_fma_tag_i('{default:'0}),
    .ba_fma_valid_o(unused_ba_fma_valid), .ba_fma_z_o(unused_ba_fma_z),
    .ba_fma_tag_o(unused_ba_fma_tag), .core_div_valid_i(ldlt_div_valid),
    .core_div_ready_o(ldlt_div_ready), .core_div_sqrt_i(1'b0),
    .core_div_a_i(ldlt_div_a), .core_div_b_i(ldlt_div_b),
    .core_div_valid_o(ldlt_div_rsp_valid), .core_div_z_o(ldlt_div_z),
    .ba_div_valid_i(1'b0), .ba_div_ready_o(), .ba_div_sqrt_i(1'b0),
    .ba_div_a_i('0), .ba_div_b_i('0), .ba_div_tag_i('0),
    .ba_div_valid_o(), .ba_div_z_o(), .ba_div_tag_o()
  );

endmodule
