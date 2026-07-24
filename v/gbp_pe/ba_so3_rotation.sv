// Registered Rodrigues rotation for the bounded fr1desk_small BA pose range.
// The Taylor coefficients retain terms through theta^8 and the transaction
// fails outside theta^2 <= 1 instead of silently using an inaccurate model.
`include "HardFloat_consts.vi"
`include "HardFloat_specialize.vi"

module ba_so3_rotation
  import gbp_op_pkg::*;
#(parameter bit EXTERNAL_ARITH_P = 1'b0)
(
    input  logic clk_i
    , input logic reset_i
    , input logic start_valid_i
    , output logic start_ready_o
    , input logic [3*32-1:0] start_rotation_flat_i
    , output logic result_valid_o
    , input logic result_ready_i
    , output logic [9*32-1:0] result_rotation_flat_o
    , output logic result_fail_o
    , output logic ext_fma_valid_o, input logic ext_fma_ready_i
    , output logic [2:0] ext_fma_op_o
    , output fp32_t ext_fma_a_o, output fp32_t ext_fma_b_o, output fp32_t ext_fma_c_o
    , input logic ext_fma_valid_i, input fp32_t ext_fma_z_i
);

  localparam fp32_t FP_ZERO = 32'h00000000;
  localparam fp32_t FP_ONE = 32'h3f800000;
  localparam fp32_t FP_HALF = 32'h3f000000;
  localparam fp32_t INV_6 = 32'h3e2aaaab;
  localparam fp32_t INV_24 = 32'h3d2aaaab;
  localparam fp32_t INV_120 = 32'h3c088889;
  localparam fp32_t INV_720 = 32'h3ab60b61;
  localparam fp32_t INV_5040 = 32'h39500d01;
  localparam fp32_t INV_40320 = 32'h37d00d01;
  localparam fp32_t INV_362880 = 32'h3638ef1d;
  localparam fp32_t INV_3628800 = 32'h3493f27e;

  typedef enum logic [5:0] {
    ST_IDLE,
    ST_Q0_ISSUE, ST_Q0_WAIT, ST_Q1_ISSUE, ST_Q1_WAIT, ST_Q2_ISSUE, ST_Q2_WAIT,
    ST_A1_ISSUE, ST_A1_WAIT, ST_A2_ISSUE, ST_A2_WAIT, ST_A3_ISSUE, ST_A3_WAIT,
    ST_A4_ISSUE, ST_A4_WAIT,
    ST_B1_ISSUE, ST_B1_WAIT, ST_B2_ISSUE, ST_B2_WAIT, ST_B3_ISSUE, ST_B3_WAIT,
    ST_B4_ISSUE, ST_B4_WAIT,
    ST_R_TEMP_ISSUE, ST_R_TEMP_WAIT,
    ST_R_W2_ISSUE, ST_R_W2_WAIT,
    ST_R_OUT_ISSUE, ST_R_OUT_WAIT,
    ST_DONE
  } state_e;
  state_e state_r;
  fp32_t rotation_r [0:2];
  fp32_t q_r, a_r, b_r, temporary_r, w2_r;
  fp32_t matrix_temp_r [0:8];
  fp32_t matrix_w2_r [0:8];
  fp32_t matrix_r [0:8];
  logic [3:0] matrix_idx_r;
  logic [3:0] matrix_complete_r;
  logic matrix_tag0_valid_r, matrix_tag1_valid_r;
  logic [3:0] matrix_tag0_idx_r, matrix_tag1_idx_r;
  logic fail_r;

  logic fma_v_i, fma_v_o;
  logic fma_ready;
  logic [2:0] fma_op_i;
  fp32_t fma_a_i, fma_b_i, fma_c_i, fma_z_o;

  assign ext_fma_valid_o = fma_v_i;
  assign ext_fma_op_o = fma_op_i;
  assign ext_fma_a_o = fma_a_i;
  assign ext_fma_b_o = fma_b_i;
  assign ext_fma_c_o = fma_c_i;
  generate
    if (EXTERNAL_ARITH_P) begin : gen_external_fma
      assign fma_ready = ext_fma_ready_i;
      assign fma_v_o = ext_fma_valid_i;
      assign fma_z_o = ext_fma_z_i;
    end else begin : gen_local_fma
      assign fma_ready = 1'b1;
      fp32_fma_pipe u_fma (
          .clk_i(clk_i), .reset_i(reset_i), .v_i(fma_v_i), .op_i(fma_op_i),
          .a_i(fma_a_i), .b_i(fma_b_i), .c_i(fma_c_i), .ready_and_o(),
          .v_o(fma_v_o), .z_o(fma_z_o)
      );
    end
  endgenerate

  function automatic logic finite(input fp32_t value);
    finite = (value[30:23] != 8'hff);
  endfunction
  function automatic fp32_t neg(input fp32_t value);
    neg = {~value[31], value[30:0]};
  endfunction
  function automatic fp32_t skew_at(input logic [3:0] index);
    case (index)
      4'd0, 4'd4, 4'd8: skew_at = FP_ZERO;
      4'd1: skew_at = neg(rotation_r[2]);
      4'd2: skew_at = rotation_r[1];
      4'd3: skew_at = rotation_r[2];
      4'd5: skew_at = neg(rotation_r[0]);
      4'd6: skew_at = neg(rotation_r[1]);
      4'd7: skew_at = rotation_r[0];
      default: skew_at = FP_ZERO;
    endcase
  endfunction
  function automatic fp32_t component_at(input logic [3:0] index, input logic row);
    if (row) begin
      case (index)
        4'd0, 4'd3, 4'd6: component_at = rotation_r[0];
        4'd1, 4'd4, 4'd7: component_at = rotation_r[1];
        default:          component_at = rotation_r[2];
      endcase
    end else if (index < 4'd3) begin
      component_at = rotation_r[0];
    end else if (index < 4'd6) begin
      component_at = rotation_r[1];
    end else begin
      component_at = rotation_r[2];
    end
  endfunction

  assign start_ready_o = (state_r == ST_IDLE);
  assign result_valid_o = (state_r == ST_DONE);
  assign result_fail_o = fail_r;
  always_comb begin
    for (int index = 0; index < 9; index++)
      result_rotation_flat_o[index*32 +: 32] = matrix_r[index];
  end

  always_comb begin
    fma_v_i = 1'b0;
    fma_op_i = 3'b000;
    fma_a_i = FP_ZERO;
    fma_b_i = FP_ZERO;
    fma_c_i = FP_ZERO;
    unique case (state_r)
      ST_Q0_ISSUE: begin fma_v_i = 1'b1; fma_a_i = rotation_r[0]; fma_b_i = rotation_r[0]; end
      ST_Q1_ISSUE: begin fma_v_i = 1'b1; fma_a_i = rotation_r[1]; fma_b_i = rotation_r[1]; fma_c_i = q_r; end
      ST_Q2_ISSUE: begin fma_v_i = 1'b1; fma_a_i = rotation_r[2]; fma_b_i = rotation_r[2]; fma_c_i = q_r; end
      ST_A1_ISSUE: begin fma_v_i = 1'b1; fma_a_i = q_r; fma_b_i = INV_362880; fma_c_i = neg(INV_5040); end
      ST_A2_ISSUE: begin fma_v_i = 1'b1; fma_a_i = q_r; fma_b_i = temporary_r; fma_c_i = INV_120; end
      ST_A3_ISSUE: begin fma_v_i = 1'b1; fma_a_i = q_r; fma_b_i = temporary_r; fma_c_i = neg(INV_6); end
      ST_A4_ISSUE: begin fma_v_i = 1'b1; fma_a_i = q_r; fma_b_i = temporary_r; fma_c_i = FP_ONE; end
      ST_B1_ISSUE: begin fma_v_i = 1'b1; fma_a_i = q_r; fma_b_i = INV_3628800; fma_c_i = neg(INV_40320); end
      ST_B2_ISSUE: begin fma_v_i = 1'b1; fma_a_i = q_r; fma_b_i = temporary_r; fma_c_i = INV_720; end
      ST_B3_ISSUE: begin fma_v_i = 1'b1; fma_a_i = q_r; fma_b_i = temporary_r; fma_c_i = neg(INV_24); end
      ST_B4_ISSUE: begin fma_v_i = 1'b1; fma_a_i = q_r; fma_b_i = temporary_r; fma_c_i = FP_HALF; end
      ST_R_TEMP_ISSUE: begin
        if (matrix_idx_r < 4'd9) begin
          fma_v_i = 1'b1; fma_a_i = a_r; fma_b_i = skew_at(matrix_idx_r);
          fma_c_i = (matrix_idx_r == 4'd0 || matrix_idx_r == 4'd4 || matrix_idx_r == 4'd8) ? FP_ONE : FP_ZERO;
        end
      end
      ST_R_W2_ISSUE: begin
        if (matrix_idx_r < 4'd9) begin
          fma_v_i = 1'b1;
          fma_a_i = component_at(matrix_idx_r, 1'b0);
          fma_b_i = component_at(matrix_idx_r, 1'b1);
          if (matrix_idx_r == 4'd0 || matrix_idx_r == 4'd4 || matrix_idx_r == 4'd8) begin
            fma_c_i = neg(q_r);
          end
        end
      end
      ST_R_OUT_ISSUE: if (matrix_idx_r < 4'd9) begin
        fma_v_i = 1'b1; fma_a_i = b_r; fma_b_i = matrix_w2_r[matrix_idx_r];
        fma_c_i = matrix_temp_r[matrix_idx_r];
      end
      default: begin end
    endcase
  end

  always_ff @(posedge clk_i) begin
    if (reset_i) begin
      state_r <= ST_IDLE;
      q_r <= FP_ZERO; a_r <= FP_ZERO; b_r <= FP_ZERO;
      temporary_r <= FP_ZERO; w2_r <= FP_ZERO; matrix_idx_r <= '0;
      matrix_complete_r <= '0; matrix_tag0_valid_r <= 1'b0; matrix_tag1_valid_r <= 1'b0;
      matrix_tag0_idx_r <= '0; matrix_tag1_idx_r <= '0; fail_r <= 1'b0;
      for (int index = 0; index < 3; index++) rotation_r[index] <= FP_ZERO;
      for (int index = 0; index < 9; index++) begin
        matrix_temp_r[index] <= FP_ZERO; matrix_w2_r[index] <= FP_ZERO; matrix_r[index] <= FP_ZERO;
      end
    end else begin
      unique case (state_r)
        ST_IDLE: if (start_valid_i && start_ready_o) begin
          for (int index = 0; index < 3; index++) rotation_r[index] <= start_rotation_flat_i[index*32 +: 32];
          fail_r <= !finite(start_rotation_flat_i[0 +: 32]) || !finite(start_rotation_flat_i[32 +: 32]) || !finite(start_rotation_flat_i[64 +: 32]);
          state_r <= (finite(start_rotation_flat_i[0 +: 32]) && finite(start_rotation_flat_i[32 +: 32]) && finite(start_rotation_flat_i[64 +: 32])) ? ST_Q0_ISSUE : ST_DONE;
        end
        ST_Q0_ISSUE: if (fma_ready) state_r <= ST_Q0_WAIT;
        ST_Q0_WAIT: if (fma_v_o) begin q_r <= fma_z_o; state_r <= ST_Q1_ISSUE; end
        ST_Q1_ISSUE: if (fma_ready) state_r <= ST_Q1_WAIT;
        ST_Q1_WAIT: if (fma_v_o) begin q_r <= fma_z_o; state_r <= ST_Q2_ISSUE; end
        ST_Q2_ISSUE: if (fma_ready) state_r <= ST_Q2_WAIT;
        ST_Q2_WAIT: if (fma_v_o) begin q_r <= fma_z_o; if (finite(fma_z_o) && fma_z_o[30:0] <= FP_ONE[30:0]) state_r <= ST_A1_ISSUE; else begin fail_r <= 1'b1; state_r <= ST_DONE; end end
        ST_A1_ISSUE: if (fma_ready) state_r <= ST_A1_WAIT;
        ST_A1_WAIT: if (fma_v_o) begin temporary_r <= fma_z_o; state_r <= ST_A2_ISSUE; end
        ST_A2_ISSUE: if (fma_ready) state_r <= ST_A2_WAIT;
        ST_A2_WAIT: if (fma_v_o) begin temporary_r <= fma_z_o; state_r <= ST_A3_ISSUE; end
        ST_A3_ISSUE: if (fma_ready) state_r <= ST_A3_WAIT;
        ST_A3_WAIT: if (fma_v_o) begin temporary_r <= fma_z_o; state_r <= ST_A4_ISSUE; end
        ST_A4_ISSUE: if (fma_ready) state_r <= ST_A4_WAIT;
        ST_A4_WAIT: if (fma_v_o) begin a_r <= fma_z_o; state_r <= ST_B1_ISSUE; end
        ST_B1_ISSUE: if (fma_ready) state_r <= ST_B1_WAIT;
        ST_B1_WAIT: if (fma_v_o) begin temporary_r <= fma_z_o; state_r <= ST_B2_ISSUE; end
        ST_B2_ISSUE: if (fma_ready) state_r <= ST_B2_WAIT;
        ST_B2_WAIT: if (fma_v_o) begin temporary_r <= fma_z_o; state_r <= ST_B3_ISSUE; end
        ST_B3_ISSUE: if (fma_ready) state_r <= ST_B3_WAIT;
        ST_B3_WAIT: if (fma_v_o) begin temporary_r <= fma_z_o; state_r <= ST_B4_ISSUE; end
        ST_B4_ISSUE: if (fma_ready) state_r <= ST_B4_WAIT;
        ST_B4_WAIT: if (fma_v_o) begin
          b_r <= fma_z_o; matrix_idx_r <= '0; matrix_complete_r <= '0;
          matrix_tag0_valid_r <= 1'b0; matrix_tag1_valid_r <= 1'b0;
          state_r <= ST_R_TEMP_ISSUE;
        end
        ST_R_TEMP_ISSUE: begin
          matrix_tag1_valid_r <= matrix_tag0_valid_r;
          matrix_tag1_idx_r <= matrix_tag0_idx_r;
          matrix_tag0_valid_r <= fma_v_i && fma_ready;
          if (fma_v_i && fma_ready) begin
            matrix_tag0_idx_r <= matrix_idx_r;
            matrix_idx_r <= matrix_idx_r + 1'b1;
          end
          if (fma_v_o && matrix_tag1_valid_r) begin
            matrix_temp_r[matrix_tag1_idx_r] <= fma_z_o;
            matrix_complete_r <= matrix_complete_r + 1'b1;
            if (matrix_complete_r == 4'd8) begin
              matrix_idx_r <= '0; matrix_complete_r <= '0;
              matrix_tag0_valid_r <= 1'b0; matrix_tag1_valid_r <= 1'b0;
              state_r <= ST_R_W2_ISSUE;
            end
          end
        end
        ST_R_W2_ISSUE: begin
          matrix_tag1_valid_r <= matrix_tag0_valid_r;
          matrix_tag1_idx_r <= matrix_tag0_idx_r;
          matrix_tag0_valid_r <= fma_v_i && fma_ready;
          if (fma_v_i && fma_ready) begin
            matrix_tag0_idx_r <= matrix_idx_r;
            matrix_idx_r <= matrix_idx_r + 1'b1;
          end
          if (fma_v_o && matrix_tag1_valid_r) begin
            matrix_w2_r[matrix_tag1_idx_r] <= fma_z_o;
            matrix_complete_r <= matrix_complete_r + 1'b1;
            if (matrix_complete_r == 4'd8) begin
              matrix_idx_r <= '0; matrix_complete_r <= '0;
              matrix_tag0_valid_r <= 1'b0; matrix_tag1_valid_r <= 1'b0;
              state_r <= ST_R_OUT_ISSUE;
            end
          end
        end
        ST_R_OUT_ISSUE: begin
          matrix_tag1_valid_r <= matrix_tag0_valid_r;
          matrix_tag1_idx_r <= matrix_tag0_idx_r;
          matrix_tag0_valid_r <= fma_v_i && fma_ready;
          if (fma_v_i && fma_ready) begin
            matrix_tag0_idx_r <= matrix_idx_r;
            matrix_idx_r <= matrix_idx_r + 1'b1;
          end
          if (fma_v_o && matrix_tag1_valid_r) begin
            matrix_r[matrix_tag1_idx_r] <= fma_z_o;
            matrix_complete_r <= matrix_complete_r + 1'b1;
            if (matrix_complete_r == 4'd8) state_r <= ST_DONE;
          end
        end
        ST_DONE: if (result_ready_i) state_r <= ST_IDLE;
        default: state_r <= ST_IDLE;
      endcase
    end
  end
endmodule

// Twelve-candidate shared-fabric requester used by the production BA path.
// This module contains control and registers only; it owns no FMA instance.
module ba_so3_rotation_shared
  import gbp_op_pkg::*;
(
    input logic clk_i, input logic reset_i,
    input logic start_valid_i, output logic start_ready_o,
    input logic [3*32-1:0] start_rotation_flat_i,
    output logic result_valid_o, input logic result_ready_i,
    output logic [9*32-1:0] result_rotation_flat_o,
    output logic result_fail_o,
    output logic [11:0] ext_fma_valid_o,
    input logic [11:0] ext_fma_ready_i,
    output logic [12*3-1:0] ext_fma_op_flat_o,
    output logic [12*32-1:0] ext_fma_a_flat_o,
    output logic [12*32-1:0] ext_fma_b_flat_o,
    output logic [12*32-1:0] ext_fma_c_flat_o,
    output logic [12*4-1:0] ext_fma_tag_flat_o,
    input logic [11:0] ext_fma_valid_i,
    input logic [12*32-1:0] ext_fma_z_flat_i,
    input logic [12*4-1:0] ext_fma_tag_flat_i
);
  localparam fp32_t FP_ZERO = 32'h00000000;
  localparam fp32_t FP_ONE = 32'h3f800000;
  localparam fp32_t FP_HALF = 32'h3f000000;
  localparam fp32_t INV_6 = 32'h3e2aaaab;
  localparam fp32_t INV_24 = 32'h3d2aaaab;
  localparam fp32_t INV_120 = 32'h3c088889;
  localparam fp32_t INV_720 = 32'h3ab60b61;
  localparam fp32_t INV_5040 = 32'h39500d01;
  localparam fp32_t INV_40320 = 32'h37d00d01;
  localparam fp32_t INV_362880 = 32'h3638ef1d;
  localparam fp32_t INV_3628800 = 32'h3493f27e;

  typedef enum logic [3:0] {
    STS_IDLE, STS_Q0, STS_Q1, STS_Q2,
    STS_P1, STS_P2, STS_P3, STS_P4,
    STS_TEMP, STS_W2, STS_OUT, STS_DONE
  } state_e;
  state_e state_r;
  fp32_t rotation_r [0:2];
  fp32_t q_r, a_r, b_r, a_temp_r, b_temp_r;
  fp32_t matrix_temp_r [0:8], matrix_w2_r [0:8], matrix_r [0:8];
  logic [11:0] issue_pending_r;
  logic [4:0] response_count_r, response_seen;
  logic fail_r, input_finite;

  function automatic logic finite(input fp32_t value);
    finite = (value[30:23] != 8'hff);
  endfunction
  function automatic fp32_t neg(input fp32_t value);
    neg = {~value[31], value[30:0]};
  endfunction
  function automatic fp32_t skew_at(input logic [3:0] index);
    case (index)
      4'd0, 4'd4, 4'd8: skew_at = FP_ZERO;
      4'd1: skew_at = neg(rotation_r[2]);
      4'd2: skew_at = rotation_r[1];
      4'd3: skew_at = rotation_r[2];
      4'd5: skew_at = neg(rotation_r[0]);
      4'd6: skew_at = neg(rotation_r[1]);
      4'd7: skew_at = rotation_r[0];
      default: skew_at = FP_ZERO;
    endcase
  endfunction
  function automatic fp32_t row_component(input logic [3:0] index);
    if (index < 4'd3) row_component = rotation_r[0];
    else if (index < 4'd6) row_component = rotation_r[1];
    else row_component = rotation_r[2];
  endfunction
  function automatic fp32_t column_component(input logic [3:0] index);
    case (index)
      4'd0, 4'd3, 4'd6: column_component = rotation_r[0];
      4'd1, 4'd4, 4'd7: column_component = rotation_r[1];
      default: column_component = rotation_r[2];
    endcase
  endfunction

  assign start_ready_o = (state_r == STS_IDLE);
  assign result_valid_o = (state_r == STS_DONE);
  assign result_fail_o = fail_r;
  always_comb begin
    for (int index = 0; index < 9; index++)
      result_rotation_flat_o[index*32 +: 32] = matrix_r[index];
    input_finite = finite(start_rotation_flat_i[0 +: 32])
                 && finite(start_rotation_flat_i[32 +: 32])
                 && finite(start_rotation_flat_i[64 +: 32]);
  end

  always_comb begin
    ext_fma_valid_o = issue_pending_r;
    ext_fma_op_flat_o = '0;
    ext_fma_a_flat_o = '0;
    ext_fma_b_flat_o = '0;
    ext_fma_c_flat_o = '0;
    ext_fma_tag_flat_o = '0;
    for (int slot = 0; slot < 12; slot++)
      ext_fma_tag_flat_o[slot*4 +: 4] = slot[3:0];
    unique case (state_r)
      STS_Q0: begin
        ext_fma_a_flat_o[0 +: 32] = rotation_r[0];
        ext_fma_b_flat_o[0 +: 32] = rotation_r[0];
      end
      STS_Q1: begin
        ext_fma_a_flat_o[0 +: 32] = rotation_r[1];
        ext_fma_b_flat_o[0 +: 32] = rotation_r[1];
        ext_fma_c_flat_o[0 +: 32] = q_r;
      end
      STS_Q2: begin
        ext_fma_a_flat_o[0 +: 32] = rotation_r[2];
        ext_fma_b_flat_o[0 +: 32] = rotation_r[2];
        ext_fma_c_flat_o[0 +: 32] = q_r;
      end
      STS_P1: begin
        ext_fma_a_flat_o[0 +: 32] = q_r;
        ext_fma_b_flat_o[0 +: 32] = INV_362880;
        ext_fma_c_flat_o[0 +: 32] = neg(INV_5040);
        ext_fma_a_flat_o[32 +: 32] = q_r;
        ext_fma_b_flat_o[32 +: 32] = INV_3628800;
        ext_fma_c_flat_o[32 +: 32] = neg(INV_40320);
      end
      STS_P2: begin
        ext_fma_a_flat_o[0 +: 32] = q_r;
        ext_fma_b_flat_o[0 +: 32] = a_temp_r;
        ext_fma_c_flat_o[0 +: 32] = INV_120;
        ext_fma_a_flat_o[32 +: 32] = q_r;
        ext_fma_b_flat_o[32 +: 32] = b_temp_r;
        ext_fma_c_flat_o[32 +: 32] = INV_720;
      end
      STS_P3: begin
        ext_fma_a_flat_o[0 +: 32] = q_r;
        ext_fma_b_flat_o[0 +: 32] = a_temp_r;
        ext_fma_c_flat_o[0 +: 32] = neg(INV_6);
        ext_fma_a_flat_o[32 +: 32] = q_r;
        ext_fma_b_flat_o[32 +: 32] = b_temp_r;
        ext_fma_c_flat_o[32 +: 32] = neg(INV_24);
      end
      STS_P4: begin
        ext_fma_a_flat_o[0 +: 32] = q_r;
        ext_fma_b_flat_o[0 +: 32] = a_temp_r;
        ext_fma_c_flat_o[0 +: 32] = FP_ONE;
        ext_fma_a_flat_o[32 +: 32] = q_r;
        ext_fma_b_flat_o[32 +: 32] = b_temp_r;
        ext_fma_c_flat_o[32 +: 32] = FP_HALF;
      end
      STS_TEMP: for (int index = 0; index < 9; index++) begin
        ext_fma_a_flat_o[index*32 +: 32] = a_r;
        ext_fma_b_flat_o[index*32 +: 32] = skew_at(index[3:0]);
        if ((index == 0) || (index == 4) || (index == 8))
          ext_fma_c_flat_o[index*32 +: 32] = FP_ONE;
      end
      STS_W2: for (int index = 0; index < 9; index++) begin
        ext_fma_a_flat_o[index*32 +: 32] = row_component(index[3:0]);
        ext_fma_b_flat_o[index*32 +: 32] = column_component(index[3:0]);
        if ((index == 0) || (index == 4) || (index == 8))
          ext_fma_c_flat_o[index*32 +: 32] = neg(q_r);
      end
      STS_OUT: for (int index = 0; index < 9; index++) begin
        ext_fma_a_flat_o[index*32 +: 32] = b_r;
        ext_fma_b_flat_o[index*32 +: 32] = matrix_w2_r[index];
        ext_fma_c_flat_o[index*32 +: 32] = matrix_temp_r[index];
      end
      default: begin end
    endcase
  end

  always_comb begin
    response_seen = '0;
    for (int lane = 0; lane < 12; lane++)
      if (ext_fma_valid_i[lane]) response_seen = response_seen + 1'b1;
  end

  always_ff @(posedge clk_i) begin
    if (reset_i) begin
      state_r <= STS_IDLE;
      q_r <= FP_ZERO;
      a_r <= FP_ZERO;
      b_r <= FP_ZERO;
      a_temp_r <= FP_ZERO;
      b_temp_r <= FP_ZERO;
      issue_pending_r <= '0;
      response_count_r <= '0;
      fail_r <= 1'b0;
      for (int index = 0; index < 3; index++) rotation_r[index] <= FP_ZERO;
      for (int index = 0; index < 9; index++) begin
        matrix_temp_r[index] <= FP_ZERO;
        matrix_w2_r[index] <= FP_ZERO;
        matrix_r[index] <= FP_ZERO;
      end
    end else begin
      for (int slot = 0; slot < 12; slot++)
        if (ext_fma_valid_o[slot] && ext_fma_ready_i[slot])
          issue_pending_r[slot] <= 1'b0;
      if (response_seen != 0) response_count_r <= response_count_r + response_seen;

      unique case (state_r)
        STS_IDLE: if (start_valid_i && start_ready_o) begin
          for (int index = 0; index < 3; index++)
            rotation_r[index] <= start_rotation_flat_i[index*32 +: 32];
          fail_r <= !input_finite;
          response_count_r <= '0;
          issue_pending_r <= input_finite ? 12'h001 : 12'h000;
          state_r <= input_finite ? STS_Q0 : STS_DONE;
        end
        STS_Q0, STS_Q1, STS_Q2: begin
          for (int lane = 0; lane < 12; lane++)
            if (ext_fma_valid_i[lane]) q_r <= ext_fma_z_flat_i[lane*32 +: 32];
          if ((response_count_r + response_seen) == 5'd1) begin
            response_count_r <= '0;
            if (state_r == STS_Q0) begin
              issue_pending_r <= 12'h001;
              state_r <= STS_Q1;
            end else if (state_r == STS_Q1) begin
              issue_pending_r <= 12'h001;
              state_r <= STS_Q2;
            end else begin
              for (int lane = 0; lane < 12; lane++) if (ext_fma_valid_i[lane]) begin
                if (!finite(ext_fma_z_flat_i[lane*32 +: 32])
                    || ((ext_fma_z_flat_i[lane*32 +: 32] & 32'h7fff_ffff)
                        > (FP_ONE & 32'h7fff_ffff))) begin
                  fail_r <= 1'b1;
                  issue_pending_r <= '0;
                  state_r <= STS_DONE;
                end else begin
                  issue_pending_r <= 12'h003;
                  state_r <= STS_P1;
                end
              end
            end
          end
        end
        STS_P1, STS_P2, STS_P3, STS_P4: begin
          for (int lane = 0; lane < 12; lane++) if (ext_fma_valid_i[lane]) begin
            if (ext_fma_tag_flat_i[lane*4 +: 4] == 4'd0) begin
              if (state_r == STS_P4) a_r <= ext_fma_z_flat_i[lane*32 +: 32];
              else a_temp_r <= ext_fma_z_flat_i[lane*32 +: 32];
            end else begin
              if (state_r == STS_P4) b_r <= ext_fma_z_flat_i[lane*32 +: 32];
              else b_temp_r <= ext_fma_z_flat_i[lane*32 +: 32];
            end
          end
          if ((response_count_r + response_seen) == 5'd2) begin
            response_count_r <= '0;
            issue_pending_r <= (state_r == STS_P4) ? 12'h1ff : 12'h003;
            if (state_r == STS_P1) state_r <= STS_P2;
            else if (state_r == STS_P2) state_r <= STS_P3;
            else if (state_r == STS_P3) state_r <= STS_P4;
            else state_r <= STS_TEMP;
          end
        end
        STS_TEMP, STS_W2, STS_OUT: begin
          for (int lane = 0; lane < 12; lane++) if (ext_fma_valid_i[lane]) begin
            logic [3:0] index;
            index = ext_fma_tag_flat_i[lane*4 +: 4];
            if (index < 4'd9) begin
              if (state_r == STS_TEMP) matrix_temp_r[index] <= ext_fma_z_flat_i[lane*32 +: 32];
              else if (state_r == STS_W2) matrix_w2_r[index] <= ext_fma_z_flat_i[lane*32 +: 32];
              else matrix_r[index] <= ext_fma_z_flat_i[lane*32 +: 32];
            end
          end
          if ((response_count_r + response_seen) == 5'd9) begin
            response_count_r <= '0;
            if (state_r == STS_TEMP) begin issue_pending_r <= 12'h1ff; state_r <= STS_W2; end
            else if (state_r == STS_W2) begin issue_pending_r <= 12'h1ff; state_r <= STS_OUT; end
            else begin issue_pending_r <= '0; state_r <= STS_DONE; end
          end
        end
        STS_DONE: if (result_ready_i) state_r <= STS_IDLE;
        default: state_r <= STS_IDLE;
      endcase
    end
  end
endmodule
