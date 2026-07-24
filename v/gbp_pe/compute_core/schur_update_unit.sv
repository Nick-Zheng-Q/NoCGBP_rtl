// schur_update_unit.sv
// GBP Compute Core v0.7 - Schur update unit
// Computes raw message: msg = factor_self - L_io * solve_X.
// Rotating accumulator contexts hide the selected FMA response latency.
// Each output scalar still accumulates m in order.

module schur_update_unit
  import gbp_op_pkg::*;
#(
  parameter bit EXTERNAL_SHARED_ARITH_P = 1'b0,
  parameter bit FUSED_DAMP_P = 1'b0
)
(
  input  logic     clk_i,
  input  logic     reset_i,

  input  logic     valid_i,
  output logic     ready_o,
  input  gbp_dim_e dim_i_i,
  input  gbp_dim_e dim_o_i,

  input  logic [GBP_MAX_VAR_DIM*32-1:0]                 factor_eta_flat_i,
  input  logic [GBP_MAX_PACKED_VAR*32-1:0]              factor_L_ii_flat_i,
  input  logic [GBP_MAX_VAR_DIM*GBP_MAX_VAR_DIM*32-1:0] L_io_dense_flat_i,
  input  logic [GBP_MAX_VAR_DIM*GBP_MAX_RHS*32-1:0]     solve_X_flat_i,
  input  fp32_t                                         damping_i,
  input  fp32_t                                         lambda_damping_i,
  input  logic [GBP_MAX_VAR_DIM*32-1:0]                 old_msg_eta_flat_i,
  input  logic [GBP_MAX_PACKED_VAR*32-1:0]              old_msg_L_flat_i,

  output logic     valid_o,
  input  logic     ready_i,
  output logic [GBP_MAX_VAR_DIM*32-1:0]    msg_eta_raw_flat_o,
  output logic [GBP_MAX_PACKED_VAR*32-1:0] msg_L_raw_flat_o,

  output logic [8:0] shared_fma_valid_o,
  output logic [2:0] shared_fma_op_o [9],
  output fp32_t shared_fma_a_o [9],
  output fp32_t shared_fma_b_o [9],
  output fp32_t shared_fma_c_o [9],
  input logic [8:0] shared_fma_valid_i,
  input fp32_t shared_fma_z_i [9]
);

  // Nine lanes cover all message outputs in one batch. The context count below
  // follows the selected local or shared FMA latency.
  localparam int LANES = 9;
  // The shared per-PE fabric registers selected FMA commands before the
  // two-cycle FMA pipeline. Four contexts keep one issue per lane per cycle
  // without revisiting a context before its previous result returns. The
  // standalone local-FMA configuration retains the original three contexts.
  localparam int CONTEXTS_PER_LANE = EXTERNAL_SHARED_ARITH_P ? 4 : 3;
  localparam int OUTPUTS_PER_BATCH = LANES * CONTEXTS_PER_LANE;
  localparam fp32_t FP32_ONE = 32'h3f80_0000;

  logic [2:0] d_i, d_o;
  logic [4:0] p_i, e_i;
  assign d_i = dim_to_val(dim_i_i);
  assign d_o = dim_to_val(dim_o_i);
  assign p_i = 5'(P(d_i));
  assign e_i = 5'(E(d_i));

  fp32_t factor_eta [GBP_MAX_VAR_DIM];
  fp32_t factor_L   [GBP_MAX_PACKED_VAR];
  fp32_t L_io       [GBP_MAX_VAR_DIM][GBP_MAX_VAR_DIM];
  fp32_t solve_X    [GBP_MAX_VAR_DIM][GBP_MAX_RHS];
  fp32_t msg_eta    [GBP_MAX_VAR_DIM];
  fp32_t msg_L      [GBP_MAX_PACKED_VAR];
  fp32_t old_msg_eta[GBP_MAX_VAR_DIM];
  fp32_t old_msg_L  [GBP_MAX_PACKED_VAR];

  function automatic logic [2:0] packed_row(input logic [4:0] idx, input logic [2:0] dim);
    begin
      case (dim)
        3'd1: packed_row = 3'd0;
        3'd3: begin
          case (idx)
            5'd0, 5'd1, 5'd2: packed_row = 3'd0;
            5'd3, 5'd4:       packed_row = 3'd1;
            5'd5:              packed_row = 3'd2;
            default:           packed_row = '0;
          endcase
        end
        3'd6: begin
          case (idx)
            5'd0, 5'd1, 5'd2, 5'd3, 5'd4, 5'd5: packed_row = 3'd0;
            5'd6, 5'd7, 5'd8, 5'd9, 5'd10:       packed_row = 3'd1;
            5'd11, 5'd12, 5'd13, 5'd14:           packed_row = 3'd2;
            5'd15, 5'd16, 5'd17:                   packed_row = 3'd3;
            5'd18, 5'd19:                          packed_row = 3'd4;
            5'd20:                                 packed_row = 3'd5;
            default:                                packed_row = '0;
          endcase
        end
        default: packed_row = '0;
      endcase
    end
  endfunction

  function automatic logic [2:0] packed_col(input logic [4:0] idx, input logic [2:0] dim);
    begin
      case (dim)
        3'd1: packed_col = 3'd0;
        3'd3: begin
          case (idx)
            5'd0: packed_col = 3'd0;
            5'd1, 5'd3: packed_col = 3'd1;
            5'd2, 5'd4, 5'd5: packed_col = 3'd2;
            default: packed_col = '0;
          endcase
        end
        3'd6: begin
          case (idx)
            5'd0: packed_col = 3'd0;
            5'd1, 5'd6: packed_col = 3'd1;
            5'd2, 5'd7, 5'd11: packed_col = 3'd2;
            5'd3, 5'd8, 5'd12, 5'd15: packed_col = 3'd3;
            5'd4, 5'd9, 5'd13, 5'd16, 5'd18: packed_col = 3'd4;
            5'd5, 5'd10, 5'd14, 5'd17, 5'd19, 5'd20: packed_col = 3'd5;
            default: packed_col = '0;
          endcase
        end
        default: packed_col = '0;
      endcase
    end
  endfunction

  function automatic fp32_t output_base(input logic [4:0] out_idx, input logic [2:0] dim);
    logic [4:0] lidx;
    begin
      if (out_idx < dim) begin
        output_base = factor_eta[out_idx];
      end else begin
        lidx = out_idx - dim;
        output_base = factor_L[lidx];
      end
    end
  endfunction

  function automatic fp32_t old_output_base(input logic [4:0] out_idx, input logic [2:0] dim);
    logic [4:0] lidx;
    begin
      if (out_idx < dim) old_output_base = old_msg_eta[out_idx];
      else begin
        lidx = out_idx - dim;
        old_output_base = old_msg_L[lidx];
      end
    end
  endfunction

  function automatic logic [2:0] output_row(input logic [4:0] out_idx, input logic [2:0] dim);
    logic [4:0] lidx;
    begin
      if (out_idx < dim) output_row = out_idx[2:0];
      else begin
        lidx = out_idx - dim;
        output_row = packed_row(lidx, dim);
      end
    end
  endfunction

  function automatic logic [2:0] output_col(input logic [4:0] out_idx, input logic [2:0] dim);
    logic [4:0] lidx;
    begin
      if (out_idx < dim) output_col = dim;
      else begin
        lidx = out_idx - dim;
        output_col = packed_col(lidx, dim);
      end
    end
  endfunction

  typedef enum logic [2:0] {
    ST_IDLE,
    ST_INIT,
    ST_RUN,
    ST_STORE,
    ST_DONE
  } state_e;

  state_e state_r;
  logic [4:0] out_base_r;
  logic [1:0] rr_ctx_r;
  logic       ctx_active_r  [LANES][CONTEXTS_PER_LANE];
  logic [4:0] ctx_out_idx_r [LANES][CONTEXTS_PER_LANE];
  logic [2:0] ctx_m_r       [LANES][CONTEXTS_PER_LANE];
  fp32_t      ctx_acc_r     [LANES][CONTEXTS_PER_LANE];
  fp32_t      ctx_raw_r     [LANES][CONTEXTS_PER_LANE];
  logic [1:0] ctx_phase_r   [LANES][CONTEXTS_PER_LANE];

  // Tags follow either the local two-cycle FMA valid pipeline or the external
  // shared fabric's registered-command plus two-cycle FMA pipeline.
  logic       tag_valid_0_r [LANES];
  logic       tag_valid_1_r [LANES];
  logic       tag_valid_2_r [LANES];
  logic [1:0] tag_ctx_0_r   [LANES];
  logic [1:0] tag_ctx_1_r   [LANES];
  logic [1:0] tag_ctx_2_r   [LANES];
  logic       tag_response_valid [LANES];
  logic [1:0] tag_response_ctx [LANES];

  logic [LANES-1:0] fma_v_i, fma_v_o;
  logic [2:0]       fma_op_i [LANES];
  fp32_t            fma_a_i  [LANES];
  fp32_t            fma_b_i  [LANES];
  fp32_t            fma_c_i  [LANES];
  fp32_t            fma_z_o  [LANES];

  always_comb begin
    for (int lane = 0; lane < LANES; lane++) begin
      shared_fma_valid_o[lane] = fma_v_i[lane];
      shared_fma_op_o[lane] = fma_op_i[lane];
      shared_fma_a_o[lane] = fma_a_i[lane];
      shared_fma_b_o[lane] = fma_b_i[lane];
      shared_fma_c_o[lane] = fma_c_i[lane];
    end
  end

  generate
    if (EXTERNAL_SHARED_ARITH_P) begin : gen_external_fma
      always_comb begin
        fma_v_o = shared_fma_valid_i;
        for (int lane = 0; lane < LANES; lane++)
          fma_z_o[lane] = shared_fma_z_i[lane];
      end
    end else begin : gen_local_fma
      for (genvar lane = 0; lane < LANES; lane++) begin : gen_fma_lane
        fp32_fma_pipe u_fma (
          .clk_i(clk_i), .reset_i(reset_i), .v_i(fma_v_i[lane]),
          .op_i(fma_op_i[lane]), .a_i(fma_a_i[lane]),
          .b_i(fma_b_i[lane]), .c_i(fma_c_i[lane]), .ready_and_o(),
          .v_o(fma_v_o[lane]), .z_o(fma_z_o[lane])
        );
      end
    end
  endgenerate

  logic [2:0] issue_row [LANES];
  logic [2:0] issue_col [LANES];
  logic [LANES-1:0] issue_valid;
  always_comb begin
    for (int l = 0; l < LANES; l++) begin
      tag_response_valid[l] = EXTERNAL_SHARED_ARITH_P
                            ? tag_valid_2_r[l] : tag_valid_1_r[l];
      tag_response_ctx[l] = EXTERNAL_SHARED_ARITH_P
                          ? tag_ctx_2_r[l] : tag_ctx_1_r[l];
      issue_row[l] = output_row(ctx_out_idx_r[l][rr_ctx_r], d_i);
      issue_col[l] = output_col(ctx_out_idx_r[l][rr_ctx_r], d_i);
      issue_valid[l] = (state_r == ST_RUN)
                    && ctx_active_r[l][rr_ctx_r]
                    && (ctx_phase_r[l][rr_ctx_r] != 2'd3);
    end
  end

  always_comb begin
    for (int l = 0; l < LANES; l++) begin
      fma_v_i[l]  = issue_valid[l];
      unique case (ctx_phase_r[l][rr_ctx_r])
        2'd0: begin
          fma_op_i[l] = 3'b010; // Schur: c - a*b
          fma_a_i[l]  = L_io[issue_row[l]][ctx_m_r[l][rr_ctx_r]];
          fma_b_i[l]  = solve_X[ctx_m_r[l][rr_ctx_r]][issue_col[l]];
          fma_c_i[l]  = ctx_acc_r[l][rr_ctx_r];
        end
        2'd1: begin
          fma_op_i[l] = 3'b010; // diff = old - raw
          fma_a_i[l]  = FP32_ONE;
          fma_b_i[l]  = ctx_raw_r[l][rr_ctx_r];
          fma_c_i[l]  = old_output_base(ctx_out_idx_r[l][rr_ctx_r], d_i);
        end
        default: begin
          fma_op_i[l] = 3'b000; // result = raw + damping*diff
          fma_a_i[l]  = (ctx_out_idx_r[l][rr_ctx_r] < d_i)
                      ? damping_i : lambda_damping_i;
          fma_b_i[l]  = ctx_acc_r[l][rr_ctx_r];
          fma_c_i[l]  = ctx_raw_r[l][rr_ctx_r];
        end
      endcase
    end
  end

  logic run_complete_w;
  always_comb begin
    run_complete_w = 1'b1;
    for (int l = 0; l < LANES; l++) begin
      if (tag_valid_0_r[l] || tag_valid_1_r[l]
          || (EXTERNAL_SHARED_ARITH_P && tag_valid_2_r[l]) || fma_v_o[l])
        run_complete_w = 1'b0;
      for (int c = 0; c < CONTEXTS_PER_LANE; c++) begin
        if (ctx_active_r[l][c] && (ctx_phase_r[l][c] != 2'd3))
          run_complete_w = 1'b0;
      end
    end
  end

  always_ff @(posedge clk_i) begin
    if (reset_i) begin
      state_r <= ST_IDLE;
      valid_o <= 1'b0;
      out_base_r <= '0;
      rr_ctx_r <= '0;
      for (int l = 0; l < LANES; l++) begin
        tag_valid_0_r[l] <= 1'b0;
        tag_valid_1_r[l] <= 1'b0;
        tag_valid_2_r[l] <= 1'b0;
        tag_ctx_0_r[l] <= '0;
        tag_ctx_1_r[l] <= '0;
        tag_ctx_2_r[l] <= '0;
        for (int c = 0; c < CONTEXTS_PER_LANE; c++) begin
          ctx_active_r[l][c] <= 1'b0;
          ctx_out_idx_r[l][c] <= '0;
          ctx_m_r[l][c] <= '0;
          ctx_acc_r[l][c] <= '0;
          ctx_raw_r[l][c] <= '0;
          ctx_phase_r[l][c] <= 2'd3;
        end
      end
      for (int i = 0; i < GBP_MAX_VAR_DIM; i++) begin
        factor_eta[i] <= '0;
        old_msg_eta[i] <= '0;
        msg_eta[i] <= '0;
        for (int j = 0; j < GBP_MAX_VAR_DIM; j++) L_io[i][j] <= '0;
        for (int j = 0; j < GBP_MAX_RHS; j++) solve_X[i][j] <= '0;
      end
      for (int i = 0; i < GBP_MAX_PACKED_VAR; i++) begin
        factor_L[i] <= '0;
        old_msg_L[i] <= '0;
        msg_L[i] <= '0;
      end
    end else begin
      case (state_r)
        ST_IDLE: begin
          valid_o <= 1'b0;
          if (valid_i && ready_o) begin
            out_base_r <= '0;
            for (int i = 0; i < GBP_MAX_VAR_DIM; i++) begin
              factor_eta[i] <= factor_eta_flat_i[i*32 +: 32];
              old_msg_eta[i] <= old_msg_eta_flat_i[i*32 +: 32];
              for (int j = 0; j < GBP_MAX_VAR_DIM; j++)
                L_io[i][j] <= L_io_dense_flat_i[(i*GBP_MAX_VAR_DIM + j)*32 +: 32];
              for (int j = 0; j < GBP_MAX_RHS; j++)
                solve_X[i][j] <= solve_X_flat_i[(i*GBP_MAX_RHS + j)*32 +: 32];
            end
            for (int i = 0; i < GBP_MAX_PACKED_VAR; i++)
              factor_L[i] <= factor_L_ii_flat_i[i*32 +: 32];
            for (int i = 0; i < GBP_MAX_PACKED_VAR; i++)
              old_msg_L[i] <= old_msg_L_flat_i[i*32 +: 32];
            state_r <= ST_INIT;
          end
        end

        ST_INIT: begin
          for (int l = 0; l < LANES; l++) begin
            tag_valid_0_r[l] <= 1'b0;
            tag_valid_1_r[l] <= 1'b0;
            tag_valid_2_r[l] <= 1'b0;
            for (int c = 0; c < CONTEXTS_PER_LANE; c++) begin
              logic [4:0] output_idx;
              output_idx = out_base_r + 5'(c * LANES + l);
              ctx_out_idx_r[l][c] <= output_idx;
              ctx_active_r[l][c]  <= (output_idx < e_i);
              ctx_m_r[l][c]       <= '0;
              ctx_acc_r[l][c]     <= output_base(output_idx, d_i);
              ctx_raw_r[l][c]     <= '0;
              ctx_phase_r[l][c]   <= 2'd0;
            end
          end
          rr_ctx_r <= '0;
          state_r <= ST_RUN;
        end

        ST_RUN: begin
          for (int l = 0; l < LANES; l++) begin
            tag_valid_1_r[l] <= tag_valid_0_r[l];
            tag_ctx_1_r[l] <= tag_ctx_0_r[l];
            tag_valid_2_r[l] <= tag_valid_1_r[l];
            tag_ctx_2_r[l] <= tag_ctx_1_r[l];
            tag_valid_0_r[l] <= issue_valid[l];
            tag_ctx_0_r[l] <= rr_ctx_r;

            if (fma_v_o[l] && tag_response_valid[l]) begin
              if (ctx_phase_r[l][tag_response_ctx[l]] == 2'd0) begin
                if (ctx_m_r[l][tag_response_ctx[l]] + 3'd1 >= d_o) begin
                  ctx_acc_r[l][tag_response_ctx[l]] <= fma_z_o[l];
                  ctx_raw_r[l][tag_response_ctx[l]] <= fma_z_o[l];
                  ctx_phase_r[l][tag_response_ctx[l]] <= FUSED_DAMP_P ? 2'd1 : 2'd3;
                end else begin
                  ctx_acc_r[l][tag_response_ctx[l]] <= fma_z_o[l];
                  ctx_m_r[l][tag_response_ctx[l]] <=
                      ctx_m_r[l][tag_response_ctx[l]] + 3'd1;
                end
              end else if (ctx_phase_r[l][tag_response_ctx[l]] == 2'd1) begin
                ctx_acc_r[l][tag_response_ctx[l]] <= fma_z_o[l];
                ctx_phase_r[l][tag_response_ctx[l]] <= 2'd2;
              end else begin
                ctx_acc_r[l][tag_response_ctx[l]] <= fma_z_o[l];
                ctx_phase_r[l][tag_response_ctx[l]] <= 2'd3;
              end
            end
          end

          if (rr_ctx_r == CONTEXTS_PER_LANE - 1) rr_ctx_r <= '0;
          else rr_ctx_r <= rr_ctx_r + 2'd1;

          if (run_complete_w) state_r <= ST_STORE;
        end

        ST_STORE: begin
          for (int l = 0; l < LANES; l++) begin
            for (int c = 0; c < CONTEXTS_PER_LANE; c++) begin
              if (ctx_active_r[l][c]) begin
                if (ctx_out_idx_r[l][c] < d_i)
                  msg_eta[ctx_out_idx_r[l][c]] <= ctx_acc_r[l][c];
                else
                  msg_L[ctx_out_idx_r[l][c] - d_i] <= ctx_acc_r[l][c];
              end
            end
          end
          if (out_base_r + OUTPUTS_PER_BATCH >= e_i) begin
            valid_o <= 1'b1;
            state_r <= ST_DONE;
          end else begin
            out_base_r <= out_base_r + OUTPUTS_PER_BATCH;
            state_r <= ST_INIT;
          end
        end

        ST_DONE: begin
          if (valid_o && ready_i) begin
            valid_o <= 1'b0;
            state_r <= ST_IDLE;
          end
        end

        default: state_r <= ST_IDLE;
      endcase
    end
  end

  assign ready_o = (state_r == ST_IDLE);

  always_comb begin
    msg_eta_raw_flat_o = '0;
    msg_L_raw_flat_o   = '0;
    for (int i = 0; i < GBP_MAX_VAR_DIM; i++) begin
      if (i < d_i) msg_eta_raw_flat_o[i*32 +: 32] = msg_eta[i];
    end
    for (int i = 0; i < GBP_MAX_PACKED_VAR; i++) begin
      if (i < p_i) msg_L_raw_flat_o[i*32 +: 32] = msg_L[i];
    end
  end

endmodule
