// damping_unit.sv
// msg_new = msg_raw + damping * (msg_old - msg_raw)
// Reuses nine lanes of the shared FMA fabric in two batch phases.  The first
// phase forms old-raw; the second forms raw+damping*diff.  No private FP
// arithmetic is instantiated.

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

  output logic [8:0] shared_fma_valid_o,
  output logic [2:0] shared_fma_op_o [9],
  output fp32_t shared_fma_a_o [9],
  output fp32_t shared_fma_b_o [9],
  output fp32_t shared_fma_c_o [9],
  input logic [8:0] shared_fma_valid_i,
  input fp32_t shared_fma_z_i [9]
);

  localparam int LANES = 9;
  localparam int TAG_DEPTH = 4;
  localparam logic [31:0] FP32_ONE = 32'h3f80_0000;

  logic [2:0] d_i;
  logic [4:0] p_i, total_elems;
  assign d_i = dim_to_val(dim_i_i);
  assign p_i = 5'(P(d_i));
  assign total_elems = d_i + p_i;

  logic [31:0] raw_vals [GBP_MAX_MSG_SCALAR];
  logic [31:0] old_vals [GBP_MAX_MSG_SCALAR];
  logic [31:0] diff_r   [GBP_MAX_MSG_SCALAR];
  logic [31:0] result_r [GBP_MAX_MSG_SCALAR];

  always_comb begin
    for (int i = 0; i < GBP_MAX_MSG_SCALAR; i++) begin
      raw_vals[i] = '0;
      old_vals[i] = '0;
    end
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

  typedef enum logic [2:0] {
    ST_IDLE,
    ST_DIFF,
    ST_DIFF_DRAIN,
    ST_BLEND,
    ST_BLEND_DRAIN,
    ST_DONE
  } state_e;

  state_e state_r;
  logic [4:0] issue_base_r;
  logic [4:0] tag_fifo_r [LANES][TAG_DEPTH];
  logic [1:0] tag_head_r [LANES];
  logic [1:0] tag_tail_r [LANES];
  logic [2:0] tag_count_r[LANES];

  logic [LANES-1:0] fma_v_i, fma_v_o;
  logic [2:0] fma_op_i [LANES];
  fp32_t fma_a_i[LANES], fma_b_i[LANES], fma_c_i[LANES], fma_z_o[LANES];
  logic [4:0] issue_idx[LANES];
  logic [LANES-1:0] issue_lane_valid;
  logic issue_batch_w, tags_empty_w;

  always_comb begin
    tags_empty_w = 1'b1;
    for (int lane = 0; lane < LANES; lane++) begin
      issue_idx[lane] = issue_base_r + 5'(lane);
      issue_lane_valid[lane] = issue_idx[lane] < total_elems;
      tags_empty_w &= (tag_count_r[lane] == 0);
    end
  end

  always_comb begin
    issue_batch_w = ((state_r == ST_DIFF) || (state_r == ST_BLEND));
    for (int lane = 0; lane < LANES; lane++) begin
      if (issue_lane_valid[lane])
        issue_batch_w &= (tag_count_r[lane] < TAG_DEPTH);
    end
  end

  always_comb begin
    for (int lane = 0; lane < LANES; lane++) begin
      logic [4:0] storage_idx;
      storage_idx = val_idx(issue_idx[lane], d_i);
      fma_v_i[lane] = issue_batch_w && issue_lane_valid[lane];
      fma_op_i[lane] = (state_r == ST_DIFF) ? 3'b010 : 3'b000;
      if (state_r == ST_DIFF) begin
        fma_a_i[lane] = FP32_ONE;
        fma_b_i[lane] = raw_vals[storage_idx];
        fma_c_i[lane] = old_vals[storage_idx];
      end else begin
        fma_a_i[lane] = damping_i;
        fma_b_i[lane] = diff_r[storage_idx];
        fma_c_i[lane] = raw_vals[storage_idx];
      end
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

  always_ff @(posedge clk_i) begin
    if (reset_i) begin
      state_r <= ST_IDLE;
      issue_base_r <= '0;
      for (int i = 0; i < GBP_MAX_MSG_SCALAR; i++) begin
        diff_r[i] <= '0;
        result_r[i] <= '0;
      end
      for (int lane = 0; lane < LANES; lane++) begin
        tag_head_r[lane] <= '0;
        tag_tail_r[lane] <= '0;
        tag_count_r[lane] <= '0;
        for (int t = 0; t < TAG_DEPTH; t++) tag_fifo_r[lane][t] <= '0;
      end
    end else begin
      for (int lane = 0; lane < LANES; lane++) begin
        logic push_w, pop_w;
        push_w = fma_v_i[lane];
        pop_w = fma_v_o[lane] && (tag_count_r[lane] != 0);
        if (push_w) begin
          tag_fifo_r[lane][tag_tail_r[lane]] <= issue_idx[lane];
          tag_tail_r[lane] <= tag_tail_r[lane] + 2'd1;
        end
        if (pop_w) begin
          if ((state_r == ST_DIFF) || (state_r == ST_DIFF_DRAIN))
            diff_r[val_idx(tag_fifo_r[lane][tag_head_r[lane]], d_i)] <= fma_z_o[lane];
          else
            result_r[val_idx(tag_fifo_r[lane][tag_head_r[lane]], d_i)] <= fma_z_o[lane];
          tag_head_r[lane] <= tag_head_r[lane] + 2'd1;
        end
        unique case ({push_w, pop_w})
          2'b10: tag_count_r[lane] <= tag_count_r[lane] + 3'd1;
          2'b01: tag_count_r[lane] <= tag_count_r[lane] - 3'd1;
          default: begin end
        endcase
      end

      case (state_r)
        ST_IDLE: begin
          if (valid_i && ready_o) begin
            issue_base_r <= '0;
            state_r <= ST_DIFF;
          end
        end

        ST_DIFF: begin
          if (issue_batch_w) begin
            issue_base_r <= issue_base_r + LANES;
            if (issue_base_r + LANES >= total_elems)
              state_r <= ST_DIFF_DRAIN;
          end
        end

        ST_DIFF_DRAIN: begin
          if (tags_empty_w) begin
            issue_base_r <= '0;
            state_r <= ST_BLEND;
          end
        end

        ST_BLEND: begin
          if (issue_batch_w) begin
            issue_base_r <= issue_base_r + LANES;
            if (issue_base_r + LANES >= total_elems)
              state_r <= ST_BLEND_DRAIN;
          end
        end

        ST_BLEND_DRAIN: begin
          if (tags_empty_w) state_r <= ST_DONE;
        end

        ST_DONE: begin
          if (ready_i) state_r <= ST_IDLE;
        end

        default: state_r <= ST_IDLE;
      endcase
    end
  end

  assign valid_o = (state_r == ST_DONE);
  assign ready_o = (state_r == ST_IDLE);

  always_comb begin
    msg_eta_flat_o = '0;
    msg_L_flat_o = '0;
    for (int i = 0; i < GBP_MAX_VAR_DIM; i++)
      msg_eta_flat_o[i*32 +: 32] = result_r[i];
    for (int i = 0; i < GBP_MAX_PACKED_VAR; i++)
      msg_L_flat_o[i*32 +: 32] = result_r[GBP_MAX_VAR_DIM + i];
  end

endmodule
