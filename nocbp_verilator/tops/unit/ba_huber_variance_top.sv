module ba_huber_variance_top (
    input logic clk_i
    , input logic reset_i
    , input logic start_valid_i
    , output logic start_ready_o
    , input logic [2*32-1:0] start_residual_flat_i
    , input logic [31:0] start_base_variance_i
    , input logic [31:0] start_threshold_i
    , output logic result_valid_o
    , input logic result_ready_i
    , output logic [31:0] result_variance_o
    , output logic result_robust_o
    , output logic result_fail_o
);
  ba_huber_variance dut (
      .ext_fma_valid_o(), .ext_fma_ready_i(1'b0), .ext_fma_op_o(),
      .ext_fma_a_o(), .ext_fma_b_o(), .ext_fma_c_o(),
      .ext_fma_valid_i(1'b0), .ext_fma_z_i('0),
      .ext_div_valid_o(), .ext_div_ready_i(1'b0), .ext_div_sqrt_o(),
      .ext_div_a_o(), .ext_div_b_o(), .ext_div_valid_i(1'b0), .ext_div_z_i('0),
      .*
  );
endmodule
