module ba_canonical_builder_top (
    input logic clk_i
    , input logic reset_i
    , input logic start_valid_i
    , output logic start_ready_o
    , input logic [2*9*32-1:0] start_jacobian_flat_i
    , input logic [9*32-1:0] start_state_flat_i
    , input logic [2*32-1:0] start_residual_flat_i
    , input logic [31:0] start_variance_i
    , output logic result_valid_o
    , input logic result_ready_i
    , output logic [9*32-1:0] result_eta_flat_o
    , output logic [9*9*32-1:0] result_lambda_flat_o
    , output logic result_fail_o
);
  ba_canonical_builder dut (
      .start_defer_variance_i(1'b0), .variance_valid_i(1'b0),
      .variance_ready_o(), .variance_i('0),
      .ext_fma_valid_o(), .ext_fma_ready_i('0),
      .ext_fma_op_flat_o(), .ext_fma_a_flat_o(), .ext_fma_b_flat_o(),
      .ext_fma_c_flat_o(), .ext_fma_tag_flat_o(),
      .ext_fma_valid_i('0), .ext_fma_z_flat_i('0), .ext_fma_tag_flat_i('0),
      .ext_div_valid_o(), .ext_div_ready_i(1'b0),
      .ext_div_a_o(), .ext_div_b_o(), .ext_div_valid_i(1'b0), .ext_div_z_i('0),
      .*
  );
endmodule
