// schur_update_unit.sv
// GBP Compute Core v0.7 — Schur update unit
// Computes raw message: msg = factor_self - L_io * solve_X.
// V1a/V1b trial: use two FP32 FMA lanes. Each lane owns one output scalar
// and accumulates its dim_o terms serially with c - a*b.

module schur_update_unit
  import gbp_op_pkg::*;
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

  output logic     valid_o,
  input  logic     ready_i,
  output logic [GBP_MAX_VAR_DIM*32-1:0]    msg_eta_raw_flat_o,
  output logic [GBP_MAX_PACKED_VAR*32-1:0] msg_L_raw_flat_o
);

  localparam int LANES = 3;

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

  function automatic int packed_idx(input int p, input int q, input int dim);
    packed_idx = p * dim - p * (p - 1) / 2 + (q - p);
  endfunction

  function automatic logic [2:0] packed_row(input logic [4:0] idx, input logic [2:0] dim);
    logic [2:0] rr;
    begin
      rr = '0;
      for (int r = 0; r < GBP_MAX_VAR_DIM; r++) begin
        for (int c = r; c < GBP_MAX_VAR_DIM; c++) begin
          if ((r < dim) && (c < dim) && (packed_idx(r, c, dim) == int'(idx)))
            rr = 3'(r);
        end
      end
      packed_row = rr;
    end
  endfunction

  function automatic logic [2:0] packed_col(input logic [4:0] idx, input logic [2:0] dim);
    logic [2:0] cc;
    begin
      cc = '0;
      for (int r = 0; r < GBP_MAX_VAR_DIM; r++) begin
        for (int c = r; c < GBP_MAX_VAR_DIM; c++) begin
          if ((r < dim) && (c < dim) && (packed_idx(r, c, dim) == int'(idx)))
            cc = 3'(c);
        end
      end
      packed_col = cc;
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
    ST_ISSUE,
    ST_WAIT,
    ST_STORE,
    ST_DONE
  } state_e;

  state_e state_r;
  logic [4:0] out_base_r;
  logic [LANES-1:0] lane_active_r;
  logic [4:0] lane_out_idx_r [LANES];
  logic [2:0] lane_m_r       [LANES];
  fp32_t      lane_acc_r     [LANES];

  logic [LANES-1:0] fma_v_i, fma_v_o;
  logic [2:0]       fma_op_i [LANES];
  fp32_t            fma_a_i  [LANES];
  fp32_t            fma_b_i  [LANES];
  fp32_t            fma_c_i  [LANES];
  fp32_t            fma_z_o  [LANES];

  for (genvar l = 0; l < LANES; l++) begin : gen_fma_lane
    fp32_fma_pipe u_fma (
      .clk_i(clk_i),
      .reset_i(reset_i),
      .v_i(fma_v_i[l]),
      .op_i(fma_op_i[l]),
      .a_i(fma_a_i[l]),
      .b_i(fma_b_i[l]),
      .c_i(fma_c_i[l]),
      .ready_and_o(),
      .v_o(fma_v_o[l]),
      .z_o(fma_z_o[l])
    );
  end

  logic [2:0] lane_row [LANES];
  logic [2:0] lane_col [LANES];
  always_comb begin
    for (int l = 0; l < LANES; l++) begin
      lane_row[l] = output_row(lane_out_idx_r[l], d_i);
      lane_col[l] = output_col(lane_out_idx_r[l], d_i);
    end
  end

  always_comb begin
    for (int l = 0; l < LANES; l++) begin
      fma_v_i[l]  = (state_r == ST_ISSUE) && lane_active_r[l] && (lane_m_r[l] < d_o);
      fma_op_i[l] = 3'b010; // c - a*b
      fma_a_i[l]  = L_io[lane_row[l]][lane_m_r[l]];
      fma_b_i[l]  = solve_X[lane_m_r[l]][lane_col[l]];
      fma_c_i[l]  = lane_acc_r[l];
    end
  end

  logic wait_done_w;
  always_comb begin
    wait_done_w = 1'b1;
    for (int l = 0; l < LANES; l++) begin
      if (lane_active_r[l] && (lane_m_r[l] < d_o))
        wait_done_w &= fma_v_o[l];
    end
  end

  always_ff @(posedge clk_i) begin
    if (reset_i) begin
      state_r <= ST_IDLE;
      valid_o <= 1'b0;
      out_base_r <= '0;
      lane_active_r <= '0;
      for (int l = 0; l < LANES; l++) begin
        lane_out_idx_r[l] <= '0;
        lane_m_r[l] <= '0;
        lane_acc_r[l] <= '0;
      end
      for (int i = 0; i < GBP_MAX_VAR_DIM; i++) begin
        factor_eta[i] <= '0;
        msg_eta[i] <= '0;
        for (int j = 0; j < GBP_MAX_VAR_DIM; j++) L_io[i][j] <= '0;
        for (int j = 0; j < GBP_MAX_RHS; j++) solve_X[i][j] <= '0;
      end
      for (int i = 0; i < GBP_MAX_PACKED_VAR; i++) begin
        factor_L[i] <= '0;
        msg_L[i] <= '0;
      end
    end else begin
      case (state_r)
        ST_IDLE: begin
          valid_o <= 1'b0;
          if (valid_i && ready_o) begin
            out_base_r <= '0;
            lane_active_r <= '0;
            for (int i = 0; i < GBP_MAX_VAR_DIM; i++) begin
              factor_eta[i] <= factor_eta_flat_i[i*32 +: 32];
              for (int j = 0; j < GBP_MAX_VAR_DIM; j++)
                L_io[i][j] <= L_io_dense_flat_i[(i*GBP_MAX_VAR_DIM + j)*32 +: 32];
              for (int j = 0; j < GBP_MAX_RHS; j++)
                solve_X[i][j] <= solve_X_flat_i[(i*GBP_MAX_RHS + j)*32 +: 32];
            end
            for (int i = 0; i < GBP_MAX_PACKED_VAR; i++)
              factor_L[i] <= factor_L_ii_flat_i[i*32 +: 32];
            state_r <= ST_INIT;
          end
        end

        ST_INIT: begin
          for (int l = 0; l < LANES; l++) begin
            lane_out_idx_r[l] <= out_base_r + 5'(l);
            lane_active_r[l]  <= ((out_base_r + 5'(l)) < e_i);
            lane_m_r[l]       <= '0;
            lane_acc_r[l]     <= output_base(out_base_r + 5'(l), d_i);
          end
          state_r <= ST_ISSUE;
        end

        ST_ISSUE: begin
          state_r <= ST_WAIT;
        end

        ST_WAIT: begin
          if (wait_done_w) begin
            for (int l = 0; l < LANES; l++) begin
              if (lane_active_r[l] && (lane_m_r[l] < d_o)) begin
                lane_acc_r[l] <= fma_z_o[l];
                lane_m_r[l]   <= lane_m_r[l] + 3'd1;
              end
            end
            state_r <= ST_STORE;
          end
        end

        ST_STORE: begin
          logic lanes_complete;
          lanes_complete = 1'b1;
          for (int l = 0; l < LANES; l++) begin
            if (lane_active_r[l] && (lane_m_r[l] < d_o))
              lanes_complete = 1'b0;
          end

          if (!lanes_complete) begin
            state_r <= ST_ISSUE;
          end else begin
            for (int l = 0; l < LANES; l++) begin
              if (lane_active_r[l]) begin
                if (lane_out_idx_r[l] < d_i)
                  msg_eta[lane_out_idx_r[l]] <= lane_acc_r[l];
                else
                  msg_L[lane_out_idx_r[l] - d_i] <= lane_acc_r[l];
              end
            end
            if (out_base_r + LANES >= e_i) begin
              valid_o <= 1'b1;
              state_r <= ST_DONE;
            end else begin
              out_base_r <= out_base_r + LANES;
              state_r <= ST_INIT;
            end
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
