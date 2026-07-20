module ba_relinearize_policy_top (
    input logic clk_i, input logic reset_i,
    input logic start_valid_i, output logic start_ready_o,
    input logic start_cache_valid_i,
    input logic [31:0] start_iters_since_relin_i,
    input logic [9*32-1:0] start_current_state_flat_i,
    input logic [9*32-1:0] start_linpoint_flat_i,
    output logic result_valid_o, input logic result_ready_i,
    output logic result_relinearize_o,
    output logic [31:0] result_norm_sq_o,
    output logic result_fail_o
);
  ba_relinearize_policy dut (
      .ext_fma_valid_o(), .ext_fma_ready_i(1'b0), .ext_fma_op_o(),
      .ext_fma_a_o(), .ext_fma_b_o(), .ext_fma_c_o(),
      .ext_fma_valid_i(1'b0), .ext_fma_z_i('0),
      .*
  );
endmodule
