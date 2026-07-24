module fp_shared_equivalence_top (
  input  logic        clk_i,
  input  logic        reset_i,
  input  logic        v_i,
  input  logic        sub_i,
  input  logic [31:0] a_i,
  input  logic [31:0] b_i,
  output logic        add_ref_v_o,
  output logic [31:0] add_ref_z_o,
  output logic        add_fma_v_o,
  output logic [31:0] add_fma_z_o,
  output logic        mul_ref_v_o,
  output logic [31:0] mul_ref_z_o,
  output logic        mul_fma_v_o,
  output logic [31:0] mul_fma_z_o
);

  logic add_ref_ready, mul_ref_ready;

  bsg_fpu_add_sub #(.e_p(8), .m_p(23)) u_add_ref (
    .clk_i(clk_i),
    .reset_i(reset_i),
    .en_i(1'b1),
    .v_i(v_i),
    .a_i(a_i),
    .b_i(b_i),
    .sub_i(sub_i),
    .ready_and_o(add_ref_ready),
    .v_o(add_ref_v_o),
    .z_o(add_ref_z_o),
    .unimplemented_o(),
    .invalid_o(),
    .overflow_o(),
    .underflow_o(),
    .yumi_i(add_ref_v_o)
  );

  bsg_fpu_mul #(.e_p(8), .m_p(23)) u_mul_ref (
    .clk_i(clk_i),
    .reset_i(reset_i),
    .en_i(1'b1),
    .v_i(v_i),
    .a_i(a_i),
    .b_i(b_i),
    .ready_and_o(mul_ref_ready),
    .v_o(mul_ref_v_o),
    .z_o(mul_ref_z_o),
    .unimplemented_o(),
    .invalid_o(),
    .overflow_o(),
    .underflow_o(),
    .yumi_i(mul_ref_v_o)
  );

  // add: 1*a+b.  subtract: a-1*b.
  fp32_fma_pipe u_add_fma (
    .clk_i(clk_i),
    .reset_i(reset_i),
    .v_i(v_i),
    .op_i(sub_i ? 3'b010 : 3'b000),
    .a_i(sub_i ? 32'h3f800000 : 32'h3f800000),
    .b_i(sub_i ? b_i : a_i),
    .c_i(sub_i ? a_i : b_i),
    .ready_and_o(),
    .v_o(add_fma_v_o),
    .z_o(add_fma_z_o)
  );

  fp32_fma_pipe u_mul_fma (
    .clk_i(clk_i),
    .reset_i(reset_i),
    .v_i(v_i),
    .op_i(3'b000),
    .a_i(a_i),
    .b_i(b_i),
    .c_i(32'h00000000),
    .ready_and_o(),
    .v_o(mul_fma_v_o),
    .z_o(mul_fma_z_o)
  );

endmodule
