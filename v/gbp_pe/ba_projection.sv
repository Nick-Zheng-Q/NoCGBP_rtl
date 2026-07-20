// Registered BA reprojection: K * (exp(w) * landmark + translation).
`include "HardFloat_consts.vi"
`include "HardFloat_specialize.vi"

module ba_projection
  import gbp_op_pkg::*;
(
    input  logic clk_i
    , input logic reset_i
    , input logic start_valid_i
    , output logic start_ready_o
    , input logic [9*32-1:0] start_state_flat_i
    , input logic [4*32-1:0] start_intrinsics_flat_i
    , output logic result_valid_o
    , input logic result_ready_i
    , output logic [2*32-1:0] result_prediction_flat_o
    , output logic result_fail_o
);

  localparam fp32_t FP_ZERO = 32'h00000000;
  localparam fp32_t FP_ONE = 32'h3f800000;

  typedef enum logic [4:0] {
    ST_IDLE, ST_ROT_START, ST_ROT_WAIT,
    ST_POINT_ISSUE, ST_POINT_WAIT,
    ST_DIV_U_ISSUE, ST_DIV_U_WAIT, ST_U_ISSUE, ST_U_WAIT,
    ST_DIV_V_ISSUE, ST_DIV_V_WAIT, ST_V_ISSUE, ST_V_WAIT,
    ST_DONE
  } state_e;
  state_e state_r;
  fp32_t state_vec_r [0:8];
  fp32_t intrinsics_r [0:3];
  fp32_t point_r [0:2];
  fp32_t temporary_r, ratio_r;
  fp32_t prediction_r [0:1];
  logic [1:0] row_r, col_r;
  logic fail_r;

  logic so3_start_valid, so3_start_ready, so3_result_valid, so3_result_ready, so3_result_fail;
  logic [3*32-1:0] so3_start_rotation_flat;
  logic [9*32-1:0] so3_matrix_flat;
  logic fma_v_i, fma_v_o;
  logic [2:0] fma_op_i;
  fp32_t fma_a_i, fma_b_i, fma_c_i, fma_z_o;
  logic div_in_ready, div_in_valid, div_out_valid;
  fp32_t div_a_i, div_b_i, div_z_o;

  ba_so3_rotation u_rotation (
      .clk_i(clk_i), .reset_i(reset_i), .start_valid_i(so3_start_valid),
      .start_ready_o(so3_start_ready), .start_rotation_flat_i(so3_start_rotation_flat),
      .result_valid_o(so3_result_valid), .result_ready_i(so3_result_ready),
      .result_rotation_flat_o(so3_matrix_flat), .result_fail_o(so3_result_fail),
      .ext_fma_valid_o(), .ext_fma_ready_i(1'b0), .ext_fma_op_o(),
      .ext_fma_a_o(), .ext_fma_b_o(), .ext_fma_c_o(),
      .ext_fma_valid_i(1'b0), .ext_fma_z_i('0)
  );
  fp32_fma_pipe u_fma (
      .clk_i(clk_i), .reset_i(reset_i), .v_i(fma_v_i), .op_i(fma_op_i),
      .a_i(fma_a_i), .b_i(fma_b_i), .c_i(fma_c_i), .ready_and_o(),
      .v_o(fma_v_o), .z_o(fma_z_o)
  );
  divSqrtFN #(.expWidth(8), .sigWidth(24), .bits_per_iter_p(2)) u_div (
      .nReset(~reset_i), .clock(clk_i), .control(`flControl_default),
      .inReady(div_in_ready), .inValid(div_in_valid), .sqrtOp(1'b0),
      .a(div_a_i), .b(div_b_i), .roundingMode(3'b000), .outValid(div_out_valid),
      .sqrtOpOut(), .out(div_z_o), .exceptionFlags()
  );

  function automatic logic finite(input fp32_t value);
    finite = (value[30:23] != 8'hff);
  endfunction
  function automatic logic positive_finite(input fp32_t value);
    positive_finite = !value[31] && value[30:0] != '0 && finite(value);
  endfunction

  assign start_ready_o = (state_r == ST_IDLE);
  assign result_valid_o = (state_r == ST_DONE);
  assign result_prediction_flat_o[0 +: 32] = prediction_r[0];
  assign result_prediction_flat_o[32 +: 32] = prediction_r[1];
  assign result_fail_o = fail_r;
  assign so3_start_valid = (state_r == ST_ROT_START);
  assign so3_result_ready = (state_r == ST_ROT_WAIT);
  always_comb begin
    for (int index = 0; index < 3; index++)
      so3_start_rotation_flat[index*32 +: 32] = state_vec_r[3 + index];
  end

  always_comb begin
    fma_v_i = 1'b0;
    fma_op_i = 3'b000;
    fma_a_i = FP_ZERO;
    fma_b_i = FP_ZERO;
    fma_c_i = FP_ZERO;
    div_in_valid = 1'b0;
    div_a_i = FP_ZERO;
    div_b_i = FP_ONE;
    unique case (state_r)
      ST_POINT_ISSUE: begin
        fma_v_i = 1'b1;
        fma_a_i = so3_matrix_flat[(row_r * 3 + col_r) * 32 +: 32];
        fma_b_i = state_vec_r[6 + col_r];
        fma_c_i = (col_r == 0) ? state_vec_r[row_r] : temporary_r;
      end
      ST_DIV_U_ISSUE: begin div_in_valid = 1'b1; div_a_i = point_r[0]; div_b_i = point_r[2]; end
      ST_U_ISSUE: begin fma_v_i = 1'b1; fma_a_i = intrinsics_r[0]; fma_b_i = ratio_r; fma_c_i = intrinsics_r[2]; end
      ST_DIV_V_ISSUE: begin div_in_valid = 1'b1; div_a_i = point_r[1]; div_b_i = point_r[2]; end
      ST_V_ISSUE: begin fma_v_i = 1'b1; fma_a_i = intrinsics_r[1]; fma_b_i = ratio_r; fma_c_i = intrinsics_r[3]; end
      default: begin end
    endcase
  end

  always_ff @(posedge clk_i) begin
    if (reset_i) begin
      state_r <= ST_IDLE;
      row_r <= '0; col_r <= '0; temporary_r <= FP_ZERO; ratio_r <= FP_ZERO; fail_r <= 1'b0;
      for (int index = 0; index < 9; index++) state_vec_r[index] <= FP_ZERO;
      for (int index = 0; index < 4; index++) intrinsics_r[index] <= FP_ZERO;
      for (int index = 0; index < 3; index++) point_r[index] <= FP_ZERO;
      for (int index = 0; index < 2; index++) prediction_r[index] <= FP_ZERO;
    end else begin
      unique case (state_r)
        ST_IDLE: if (start_valid_i && start_ready_o) begin
          for (int index = 0; index < 9; index++) state_vec_r[index] <= start_state_flat_i[index*32 +: 32];
          for (int index = 0; index < 4; index++) intrinsics_r[index] <= start_intrinsics_flat_i[index*32 +: 32];
          prediction_r[0] <= FP_ZERO; prediction_r[1] <= FP_ZERO;
          fail_r <= !positive_finite(start_intrinsics_flat_i[0 +: 32]) || !positive_finite(start_intrinsics_flat_i[32 +: 32]);
          state_r <= (positive_finite(start_intrinsics_flat_i[0 +: 32]) && positive_finite(start_intrinsics_flat_i[32 +: 32])) ? ST_ROT_START : ST_DONE;
        end
        ST_ROT_START: if (so3_start_ready) state_r <= ST_ROT_WAIT;
        ST_ROT_WAIT: if (so3_result_valid) begin
          if (so3_result_fail) begin fail_r <= 1'b1; state_r <= ST_DONE; end
          else begin row_r <= '0; col_r <= '0; temporary_r <= FP_ZERO; state_r <= ST_POINT_ISSUE; end
        end
        ST_POINT_ISSUE: state_r <= ST_POINT_WAIT;
        ST_POINT_WAIT: if (fma_v_o) begin
          if (col_r == 2) begin
            point_r[row_r] <= fma_z_o;
            if (row_r == 2) begin
              if (finite(fma_z_o) && fma_z_o[30:0] != '0) state_r <= ST_DIV_U_ISSUE;
              else begin fail_r <= 1'b1; state_r <= ST_DONE; end
            end else begin row_r <= row_r + 1'b1; col_r <= '0; temporary_r <= FP_ZERO; state_r <= ST_POINT_ISSUE; end
          end else begin col_r <= col_r + 1'b1; temporary_r <= fma_z_o; state_r <= ST_POINT_ISSUE; end
        end
        ST_DIV_U_ISSUE: if (div_in_ready) state_r <= ST_DIV_U_WAIT;
        ST_DIV_U_WAIT: if (div_out_valid) begin ratio_r <= div_z_o; if (finite(div_z_o)) state_r <= ST_U_ISSUE; else begin fail_r <= 1'b1; state_r <= ST_DONE; end end
        ST_U_ISSUE: state_r <= ST_U_WAIT;
        ST_U_WAIT: if (fma_v_o) begin prediction_r[0] <= fma_z_o; if (finite(fma_z_o)) state_r <= ST_DIV_V_ISSUE; else begin fail_r <= 1'b1; state_r <= ST_DONE; end end
        ST_DIV_V_ISSUE: if (div_in_ready) state_r <= ST_DIV_V_WAIT;
        ST_DIV_V_WAIT: if (div_out_valid) begin ratio_r <= div_z_o; if (finite(div_z_o)) state_r <= ST_V_ISSUE; else begin fail_r <= 1'b1; state_r <= ST_DONE; end end
        ST_V_ISSUE: state_r <= ST_V_WAIT;
        ST_V_WAIT: if (fma_v_o) begin prediction_r[1] <= fma_z_o; if (!finite(fma_z_o)) fail_r <= 1'b1; state_r <= ST_DONE; end
        ST_DONE: if (result_ready_i) state_r <= ST_IDLE;
        default: state_r <= ST_IDLE;
      endcase
    end
  end
endmodule
