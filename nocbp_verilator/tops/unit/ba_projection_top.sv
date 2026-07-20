module ba_projection_top (
    input logic clk_i, input logic reset_i
    , input logic start_valid_i, output logic start_ready_o
    , input logic [9*32-1:0] start_state_flat_i
    , input logic [4*32-1:0] start_intrinsics_flat_i
    , output logic result_valid_o, input logic result_ready_i
    , output logic [2*32-1:0] result_prediction_flat_o
    , output logic result_fail_o
);
  ba_projection dut (.*);
endmodule
