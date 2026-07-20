// damping_unit.sv
// GBP Compute Core v0.7 — message damping unit
// msg_new = msg_raw + damping * (msg_old - msg_raw)
// V1 trial: one FP32 subtract pipeline feeds one FP32 FMA pipeline.

module damping_unit
  import gbp_op_pkg::*;
#(
  parameter bit EXTERNAL_SHARED_ARITH_P = 1'b0
)
(
  input  logic     clk_i,
  input  logic     reset_i,

  input  logic     valid_i,
  output logic     ready_o,
  input  gbp_dim_e dim_i_i,
  input  logic [31:0] damping_i,

  input  logic [GBP_MAX_VAR_DIM*32-1:0]    msg_eta_raw_flat_i,
  input  logic [GBP_MAX_PACKED_VAR*32-1:0] msg_L_raw_flat_i,
  input  logic [GBP_MAX_VAR_DIM*32-1:0]    old_msg_eta_flat_i,
  input  logic [GBP_MAX_PACKED_VAR*32-1:0] old_msg_L_flat_i,

  output logic     valid_o,
  input  logic     ready_i,
  output logic [GBP_MAX_VAR_DIM*32-1:0]    msg_eta_flat_o,
  output logic [GBP_MAX_PACKED_VAR*32-1:0] msg_L_flat_o,

  output logic shared_fma_valid_o,
  output logic [2:0] shared_fma_op_o,
  output fp32_t shared_fma_a_o,
  output fp32_t shared_fma_b_o,
  output fp32_t shared_fma_c_o,
  input logic shared_fma_valid_i,
  input fp32_t shared_fma_z_i
);

  localparam int FP_E = 8;
  localparam int FP_M = 23;

  logic [2:0] d_i;
  logic [4:0] p_i, total_elems;
  assign d_i = dim_to_val(dim_i_i);
  assign p_i = 5'(P(d_i));
  assign total_elems = d_i + p_i;

  logic [31:0] raw_vals [0:GBP_MAX_VAR_DIM + GBP_MAX_PACKED_VAR - 1];
  logic [31:0] old_vals [0:GBP_MAX_VAR_DIM + GBP_MAX_PACKED_VAR - 1];
  logic [31:0] result_r [0:GBP_MAX_VAR_DIM + GBP_MAX_PACKED_VAR - 1];

  always_comb begin
    for (int i = 0; i < GBP_MAX_VAR_DIM; i++) begin
      raw_vals[i] = msg_eta_raw_flat_i[i*32 +: 32];
      old_vals[i] = old_msg_eta_flat_i[i*32 +: 32];
    end
    for (int i = 0; i < GBP_MAX_PACKED_VAR; i++) begin
      raw_vals[GBP_MAX_VAR_DIM + i] = msg_L_raw_flat_i[i*32 +: 32];
      old_vals[GBP_MAX_VAR_DIM + i] = old_msg_L_flat_i[i*32 +: 32];
    end
  end

  function automatic logic [4:0] val_idx(input logic [4:0] idx, input logic [2:0] dim);
    if (idx < dim) val_idx = idx;
    else           val_idx = GBP_MAX_VAR_DIM + (idx - dim);
  endfunction

  typedef enum logic [1:0] {
    ST_IDLE,
    ST_RUN,
    ST_DONE
  } state_e;

  state_e state_r;
  logic [4:0] issue_idx_r;
  logic [4:0] result_count_r;
  logic       valid_r;

  logic sub_v_i, sub_ready, sub_v_o, sub_yumi;
  logic [31:0] sub_a_i, sub_b_i, sub_z_o;

  bsg_fpu_add_sub #(.e_p(FP_E), .m_p(FP_M)) u_sub (
    .clk_i(clk_i), .reset_i(reset_i), .en_i(1'b1),
    .v_i(sub_v_i), .a_i(sub_a_i), .b_i(sub_b_i), .sub_i(1'b1),
    .ready_and_o(sub_ready),
    .v_o(sub_v_o), .z_o(sub_z_o),
    .unimplemented_o(), .invalid_o(), .overflow_o(), .underflow_o(),
    .yumi_i(sub_yumi)
  );

  logic fma_v_i, fma_v_o;
  logic [31:0] fma_a_i, fma_b_i, fma_c_i, fma_z_o;

  assign shared_fma_valid_o = fma_v_i;
  assign shared_fma_op_o = 3'b000;
  assign shared_fma_a_o = fma_a_i;
  assign shared_fma_b_o = fma_b_i;
  assign shared_fma_c_o = fma_c_i;

  generate
    if (EXTERNAL_SHARED_ARITH_P) begin : gen_external_fma
      assign fma_v_o = shared_fma_valid_i;
      assign fma_z_o = shared_fma_z_i;
    end else begin : gen_local_fma
      fp32_fma_pipe u_fma (
        .clk_i(clk_i), .reset_i(reset_i), .v_i(fma_v_i),
        .op_i(3'b000), .a_i(fma_a_i), .b_i(fma_b_i), .c_i(fma_c_i),
        .ready_and_o(), .v_o(fma_v_o), .z_o(fma_z_o)
      );
    end
  endgenerate

  logic [4:0] sub_idx_pipe_r [3];
  logic [31:0] raw_pipe_r [3];
  logic [4:0] fma_idx_pipe_r [2];

  assign sub_v_i = (state_r == ST_RUN) && (issue_idx_r < total_elems) && sub_ready;
  assign sub_a_i = old_vals[val_idx(issue_idx_r, d_i)];
  assign sub_b_i = raw_vals[val_idx(issue_idx_r, d_i)];
  assign sub_yumi = sub_v_o;

  assign fma_v_i = (state_r == ST_RUN) && sub_v_o;
  assign fma_a_i = damping_i;
  assign fma_b_i = sub_z_o;
  assign fma_c_i = raw_pipe_r[2];

  always_ff @(posedge clk_i) begin
    if (reset_i) begin
      state_r <= ST_IDLE;
      issue_idx_r <= '0;
      result_count_r <= '0;
      valid_r <= 1'b0;
      for (int i = 0; i < GBP_MAX_VAR_DIM + GBP_MAX_PACKED_VAR; i++) result_r[i] <= '0;
      for (int i = 0; i < 3; i++) begin
        sub_idx_pipe_r[i] <= '0;
        raw_pipe_r[i] <= '0;
      end
      for (int i = 0; i < 2; i++) fma_idx_pipe_r[i] <= '0;
    end else begin
      // Track indices/data through the fixed-latency pipelines.
      if (sub_v_i) begin
        sub_idx_pipe_r[0] <= issue_idx_r;
        raw_pipe_r[0] <= raw_vals[val_idx(issue_idx_r, d_i)];
      end
      sub_idx_pipe_r[1] <= sub_idx_pipe_r[0];
      sub_idx_pipe_r[2] <= sub_idx_pipe_r[1];
      raw_pipe_r[1] <= raw_pipe_r[0];
      raw_pipe_r[2] <= raw_pipe_r[1];

      if (fma_v_i) fma_idx_pipe_r[0] <= sub_idx_pipe_r[2];
      fma_idx_pipe_r[1] <= fma_idx_pipe_r[0];

      case (state_r)
        ST_IDLE: begin
          valid_r <= 1'b0;
          if (valid_i && ready_o) begin
            issue_idx_r <= '0;
            result_count_r <= '0;
            state_r <= ST_RUN;
          end
        end

        ST_RUN: begin
          if (sub_v_i)
            issue_idx_r <= issue_idx_r + 5'd1;

          if (fma_v_o) begin
            result_r[val_idx(fma_idx_pipe_r[1], d_i)] <= fma_z_o;
            result_count_r <= result_count_r + 5'd1;
            if (result_count_r + 5'd1 >= total_elems) begin
              valid_r <= 1'b1;
              state_r <= ST_DONE;
            end
          end
        end

        ST_DONE: begin
          if (valid_r && ready_i) begin
            valid_r <= 1'b0;
            state_r <= ST_IDLE;
          end
        end

        default: state_r <= ST_IDLE;
      endcase
    end
  end

  assign valid_o = valid_r;
  assign ready_o = (state_r == ST_IDLE);

  always_comb begin
    msg_eta_flat_o = '0;
    msg_L_flat_o   = '0;
    for (int i = 0; i < GBP_MAX_VAR_DIM; i++)
      msg_eta_flat_o[i*32 +: 32] = result_r[i];
    for (int i = 0; i < GBP_MAX_PACKED_VAR; i++)
      msg_L_flat_o[i*32 +: 32] = result_r[GBP_MAX_VAR_DIM + i];
  end

endmodule
