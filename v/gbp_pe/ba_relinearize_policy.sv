// BA cache policy: measure displacement from the cached linearization point.
module ba_relinearize_policy
  import gbp_op_pkg::*;
#(parameter bit EXTERNAL_ARITH_P = 1'b0)
(
    input  logic              clk_i,
    input  logic              reset_i,
    input  logic              start_valid_i,
    output logic              start_ready_o,
    input  logic              start_cache_valid_i,
    input  logic [31:0]       start_iters_since_relin_i,
    input  logic [9*32-1:0]  start_current_state_flat_i,
    input  logic [9*32-1:0]  start_linpoint_flat_i,
    output logic              result_valid_o,
    input  logic              result_ready_i,
    output logic              result_relinearize_o,
    output logic [31:0]       result_norm_sq_o,
    output logic              result_fail_o,
    output logic ext_fma_valid_o, input logic ext_fma_ready_i,
    output logic [2:0] ext_fma_op_o,
    output fp32_t ext_fma_a_o, output fp32_t ext_fma_b_o,
    output fp32_t ext_fma_c_o,
    input logic ext_fma_valid_i, input fp32_t ext_fma_z_i
);
  localparam logic [31:0] FP_ZERO       = 32'h00000000;
  localparam logic [31:0] FP_ONE        = 32'h3f800000;
  localparam logic [31:0] BETA_SQ       = 32'h38d1b717; // 0.01^2
  localparam logic [31:0] DISP_CAP_SQ   = 32'h40100000; // 1.5^2
  localparam logic [31:0] MIN_ITERS     = 32'd8;

  typedef enum logic [2:0] {
    ST_IDLE, ST_SUB_ISSUE, ST_SUB_WAIT,
    ST_SQ_ISSUE, ST_SQ_WAIT, ST_DONE
  } state_e;
  state_e state_r;

  logic [3:0] index_r;
  logic [31:0] current_r [0:8];
  logic [31:0] linpoint_r [0:8];
  logic [31:0] delta_r, norm_sq_r, iters_r;
  logic cache_valid_r, relinearize_r, fail_r;
  logic fma_v_i, fma_v_o;
  logic fma_ready;
  logic [2:0] fma_op_i;
  logic [31:0] fma_a_i, fma_b_i, fma_c_i, fma_z_o;

  function automatic logic fp32_nonfinite(input logic [31:0] value);
    fp32_nonfinite = (&value[30:23]);
  endfunction

  assign start_ready_o = (state_r == ST_IDLE);
  assign result_valid_o = (state_r == ST_DONE);
  assign result_relinearize_o = relinearize_r;
  assign result_norm_sq_o = norm_sq_r;
  assign result_fail_o = fail_r;

  always_comb begin
    fma_v_i = 1'b0;
    fma_op_i = 3'b000;
    fma_a_i = FP_ZERO;
    fma_b_i = FP_ZERO;
    fma_c_i = FP_ZERO;
    if (state_r == ST_SUB_ISSUE) begin
      // current - linpoint = 1*current + (-linpoint)
      fma_v_i = 1'b1;
      fma_a_i = FP_ONE;
      fma_b_i = current_r[index_r];
      fma_c_i = {~linpoint_r[index_r][31], linpoint_r[index_r][30:0]};
    end else if (state_r == ST_SQ_ISSUE) begin
      fma_v_i = 1'b1;
      fma_a_i = delta_r;
      fma_b_i = delta_r;
      fma_c_i = norm_sq_r;
    end
  end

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
          .a_i(fma_a_i), .b_i(fma_b_i), .c_i(fma_c_i),
          .ready_and_o(), .v_o(fma_v_o), .z_o(fma_z_o)
      );
    end
  endgenerate

  always_ff @(posedge clk_i) begin
    if (reset_i) begin
      state_r <= ST_IDLE;
      index_r <= '0;
      delta_r <= FP_ZERO;
      norm_sq_r <= FP_ZERO;
      iters_r <= '0;
      cache_valid_r <= 1'b0;
      relinearize_r <= 1'b0;
      fail_r <= 1'b0;
      for (int i = 0; i < 9; i++) begin
        current_r[i] <= FP_ZERO;
        linpoint_r[i] <= FP_ZERO;
      end
    end else begin
      unique case (state_r)
        ST_IDLE: if (start_valid_i && start_ready_o) begin
          for (int i = 0; i < 9; i++) begin
            current_r[i] <= start_current_state_flat_i[i*32 +: 32];
            linpoint_r[i] <= start_linpoint_flat_i[i*32 +: 32];
          end
          index_r <= '0;
          delta_r <= FP_ZERO;
          norm_sq_r <= FP_ZERO;
          iters_r <= start_iters_since_relin_i;
          cache_valid_r <= start_cache_valid_i;
          relinearize_r <= !start_cache_valid_i;
          fail_r <= 1'b0;
          // Before MIN_ITERS the displacement cannot affect the decision.
          // Return immediately instead of spending 18 dependent FP32 FMAs.
          state_r <= (start_cache_valid_i
                   && (start_iters_since_relin_i >= MIN_ITERS))
                   ? ST_SUB_ISSUE : ST_DONE;
        end
        ST_SUB_ISSUE: if (fma_ready) state_r <= ST_SUB_WAIT;
        ST_SUB_WAIT: if (fma_v_o) begin
          delta_r <= fma_z_o;
          if (fp32_nonfinite(fma_z_o)) begin
            fail_r <= 1'b1;
            relinearize_r <= 1'b0;
            state_r <= ST_DONE;
          end else begin
            state_r <= ST_SQ_ISSUE;
          end
        end
        ST_SQ_ISSUE: if (fma_ready) state_r <= ST_SQ_WAIT;
        ST_SQ_WAIT: if (fma_v_o) begin
          norm_sq_r <= fma_z_o;
          if (fp32_nonfinite(fma_z_o)) begin
            fail_r <= 1'b1;
            relinearize_r <= 1'b0;
            state_r <= ST_DONE;
          end else if (index_r == 4'd8) begin
            // All values are non-negative finite FP32 numbers, so unsigned
            // ordering is equivalent to numerical ordering here.
            relinearize_r <= cache_valid_r
                          && (iters_r >= MIN_ITERS)
                          && (fma_z_o > BETA_SQ)
                          && (fma_z_o <= DISP_CAP_SQ);
            state_r <= ST_DONE;
          end else begin
            index_r <= index_r + 1'b1;
            state_r <= ST_SUB_ISSUE;
          end
        end
        ST_DONE: if (result_ready_i) state_r <= ST_IDLE;
        default: state_r <= ST_IDLE;
      endcase
    end
  end
endmodule
