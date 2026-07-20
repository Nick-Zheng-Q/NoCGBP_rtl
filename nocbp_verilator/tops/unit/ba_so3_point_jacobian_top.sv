module ba_so3_point_jacobian_top (
    input logic clk_i, input logic reset_i
    , input logic start_valid_i, output logic start_ready_o
    , input logic [3*32-1:0] start_rotation_flat_i
    , input logic [3*32-1:0] start_point_flat_i
    , output logic result_valid_o, input logic result_ready_i
    , output logic [9*32-1:0] result_jacobian_flat_o
    , output logic result_fail_o
);
  ba_so3_point_jacobian dut (
      .start_use_rotation_matrix_i(1'b0),
      .start_rotation_matrix_flat_i('0),
      .ext_fma_valid_o(), .ext_fma_ready_i(1'b0), .ext_fma_op_o(),
      .ext_fma_a_o(), .ext_fma_b_o(), .ext_fma_c_o(),
      .ext_fma_valid_i(1'b0), .ext_fma_z_i('0),
      .ext_div_valid_o(), .ext_div_ready_i(1'b0),
      .ext_div_a_o(), .ext_div_b_o(), .ext_div_valid_i(1'b0), .ext_div_z_i('0),
      .*
  );
endmodule
