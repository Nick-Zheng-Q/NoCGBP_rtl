// packed_accumulator.sv
// GBP Compute Core v0.7 — packed accumulator for belief update
// Accumulates prior + incoming factor-to-variable messages.
// V1a: use 8 FP32 add lanes and keep acc/message data in local registers.

module packed_accumulator
  import gbp_op_pkg::*;
#(
  parameter bit EXTERNAL_SHARED_ARITH_P = 1'b0
)
(
  input  logic     clk_i,
  input  logic     reset_i,

  input  logic     start_valid_i,
  output logic     start_ready_o,
  input  gbp_dim_e dim_i,
  input  logic [GBP_MAX_VAR_DIM*32-1:0]    prior_eta_flat_i,
  input  logic [GBP_MAX_PACKED_VAR*32-1:0] prior_L_flat_i,
  input  logic [15:0] degree_i,

  input  logic     msg_valid_i,
  output logic     msg_ready_o,
  input  logic [GBP_MAX_VAR_DIM*32-1:0]    msg_eta_flat_i,
  input  logic [GBP_MAX_PACKED_VAR*32-1:0] msg_L_flat_i,
  input  logic     msg_last_i,

  output logic     acc_valid_o,
  input  logic     acc_ready_i,
  output gbp_dim_e dim_o,
  output logic [GBP_MAX_VAR_DIM*32-1:0]    acc_eta_flat_o,
  output logic [GBP_MAX_PACKED_VAR*32-1:0] acc_L_flat_o,
  output logic [15:0] msg_count_o,
  output logic     degree_mismatch_o,

  output logic [7:0] shared_fma_valid_o,
  input  logic [7:0] shared_fma_ready_i,
  output logic [2:0] shared_fma_op_o [8],
  output fp32_t shared_fma_a_o [8],
  output fp32_t shared_fma_b_o [8],
  output fp32_t shared_fma_c_o [8],
  input  logic [7:0] shared_fma_valid_i,
  input  fp32_t shared_fma_z_i [8]
);

  localparam int FP_E = 8;
  localparam int FP_M = 23;
  localparam int LANES = 8;
  localparam int ETA_OFF = 0;
  localparam int L_OFF   = GBP_MAX_VAR_DIM;

  function automatic logic is_fp_zero(input logic [31:0] x);
    is_fp_zero = (x[30:23] == 8'h00) && (x[22:0] == 23'h0);
  endfunction

  logic [2:0] d_i;
  logic [4:0] e_i, p_i;
  assign d_i = dim_to_val(dim_i);
  assign e_i = 5'(E(d_i));
  assign p_i = 5'(P(d_i));

  logic [31:0] acc     [GBP_MAX_MSG_SCALAR];
  logic [31:0] msg_buf [GBP_MAX_MSG_SCALAR];

  function automatic logic [4:0] scalar_addr(input logic [4:0] scalar_idx, input logic [2:0] dim);
    if (scalar_idx < dim)
      scalar_addr = ETA_OFF + scalar_idx;
    else
      scalar_addr = L_OFF + (scalar_idx - dim);
  endfunction

  typedef enum logic [1:0] {
    ST_IDLE,
    ST_WAIT_MSG,
    ST_ADD,
    ST_DONE
  } state_e;

  state_e state_r;
  logic [4:0]  add_base_r;
  logic [15:0] msg_count_r;
  logic        degree_mismatch_r;
  logic        msg_last_r;
  logic        fp_started_r;
  logic [LANES-1:0] lane_active_r;
  logic [LANES-1:0] lane_done_w;
  logic [31:0] fp_a_r [LANES];
  logic [31:0] fp_b_r [LANES];

  logic [LANES-1:0] fp_v_i, fp_ready, fp_v_o, fp_yumi;
  logic [31:0] fp_a_i [LANES];
  logic [31:0] fp_b_i [LANES];
  logic [31:0] fp_z_o [LANES];

  for (genvar l = 0; l < LANES; l++) begin : gen_add_lane
    assign shared_fma_valid_o[l] = EXTERNAL_SHARED_ARITH_P ? fp_v_i[l] : 1'b0;
    assign shared_fma_op_o[l] = 3'b000;
    assign shared_fma_a_o[l] = 32'h3f80_0000;
    assign shared_fma_b_o[l] = fp_a_i[l];
    assign shared_fma_c_o[l] = fp_b_i[l];
    if (EXTERNAL_SHARED_ARITH_P) begin : gen_shared_add
      assign fp_ready[l] = shared_fma_ready_i[l];
      assign fp_v_o[l] = shared_fma_valid_i[l];
      assign fp_z_o[l] = shared_fma_z_i[l];
    end else begin : gen_local_add
      bsg_fpu_add_sub #(.e_p(FP_E), .m_p(FP_M)) u_fp (
        .clk_i(clk_i), .reset_i(reset_i), .en_i(1'b1),
        .v_i(fp_v_i[l]), .a_i(fp_a_i[l]), .b_i(fp_b_i[l]), .sub_i(1'b0),
        .ready_and_o(fp_ready[l]),
        .v_o(fp_v_o[l]), .z_o(fp_z_o[l]),
        .unimplemented_o(), .invalid_o(), .overflow_o(), .underflow_o(),
        .yumi_i(fp_yumi[l])
      );
    end
  end

  logic all_ready_w;
  always_comb begin
    all_ready_w = 1'b1;
    for (int l = 0; l < LANES; l++) begin
      if ((add_base_r + 5'(l)) < e_i)
        all_ready_w &= fp_ready[l];
    end
  end

  always_comb begin
    for (int l = 0; l < LANES; l++) begin
      lane_done_w[l] = (!lane_active_r[l]) || fp_v_o[l];
      fp_v_i[l] = 1'b0;
      fp_a_i[l] = '0;
      fp_b_i[l] = '0;
      fp_yumi[l] = 1'b0;

      if (state_r == ST_ADD) begin
        if (fp_started_r) begin
          if (lane_active_r[l] && fp_v_o[l])
            fp_yumi[l] = 1'b1;
        end else if ((add_base_r + 5'(l)) < e_i) begin
          fp_v_i[l] = 1'b1;
          fp_a_i[l] = acc[scalar_addr(add_base_r + 5'(l), d_i)];
          fp_b_i[l] = msg_buf[scalar_addr(add_base_r + 5'(l), d_i)];
        end
      end
    end
  end

  logic wave_done_w;
  always_comb begin
    wave_done_w = 1'b1;
    for (int l = 0; l < LANES; l++)
      wave_done_w &= lane_done_w[l];
  end

  always_ff @(posedge clk_i) begin
    if (reset_i) begin
      state_r           <= ST_IDLE;
      add_base_r        <= '0;
      msg_count_r       <= '0;
      degree_mismatch_r <= 1'b0;
      msg_last_r        <= 1'b0;
      fp_started_r      <= 1'b0;
      lane_active_r     <= '0;
      for (int i = 0; i < GBP_MAX_MSG_SCALAR; i++) begin
        acc[i]     <= '0;
        msg_buf[i] <= '0;
      end
      for (int l = 0; l < LANES; l++) begin
        fp_a_r[l] <= '0;
        fp_b_r[l] <= '0;
      end
    end else begin
      case (state_r)
        ST_IDLE: begin
          degree_mismatch_r <= 1'b0;
          fp_started_r      <= 1'b0;
          lane_active_r     <= '0;
          if (start_valid_i && start_ready_o) begin
            state_r     <= ST_WAIT_MSG;
            msg_count_r <= '0;
            add_base_r  <= '0;
            for (int i = 0; i < GBP_MAX_VAR_DIM; i++) begin
              if (i < d_i) acc[ETA_OFF + i] <= prior_eta_flat_i[i*32 +: 32];
              else         acc[ETA_OFF + i] <= '0;
            end
            for (int i = 0; i < GBP_MAX_PACKED_VAR; i++) begin
              if (i < p_i) acc[L_OFF + i] <= prior_L_flat_i[i*32 +: 32];
              else         acc[L_OFF + i] <= '0;
            end
          end
        end

        ST_WAIT_MSG: begin
          fp_started_r  <= 1'b0;
          lane_active_r <= '0;
          if (msg_valid_i && msg_ready_o) begin
            msg_last_r <= msg_last_i;
            for (int i = 0; i < GBP_MAX_VAR_DIM; i++) begin
              if (i < d_i) msg_buf[ETA_OFF + i] <= msg_eta_flat_i[i*32 +: 32];
              else         msg_buf[ETA_OFF + i] <= '0;
            end
            for (int i = 0; i < GBP_MAX_PACKED_VAR; i++) begin
              if (i < p_i) msg_buf[L_OFF + i] <= msg_L_flat_i[i*32 +: 32];
              else         msg_buf[L_OFF + i] <= '0;
            end
            add_base_r <= '0;
            state_r    <= ST_ADD;
          end else if (msg_count_r == degree_i) begin
            state_r <= ST_DONE;
          end
        end

        ST_ADD: begin
          if (!fp_started_r && all_ready_w) begin
            fp_started_r <= 1'b1;
            for (int l = 0; l < LANES; l++) begin
              if ((add_base_r + 5'(l)) < e_i) begin
                lane_active_r[l] <= 1'b1;
                fp_a_r[l] <= acc[scalar_addr(add_base_r + 5'(l), d_i)];
                fp_b_r[l] <= msg_buf[scalar_addr(add_base_r + 5'(l), d_i)];
              end else begin
                lane_active_r[l] <= 1'b0;
                fp_a_r[l] <= '0;
                fp_b_r[l] <= '0;
              end
            end
          end else if (fp_started_r && wave_done_w) begin
            for (int l = 0; l < LANES; l++) begin
              if (lane_active_r[l]) begin
                if (is_fp_zero(fp_a_r[l]) && is_fp_zero(fp_b_r[l]))
                  acc[scalar_addr(add_base_r + 5'(l), d_i)] <= 32'h0;
                else
                  acc[scalar_addr(add_base_r + 5'(l), d_i)] <= fp_z_o[l];
              end
            end
            fp_started_r  <= 1'b0;
            lane_active_r <= '0;
            if (add_base_r + LANES >= e_i) begin
              msg_count_r <= msg_count_r + 16'd1;
              if ((msg_last_r && (msg_count_r + 16'd1 != degree_i)) ||
                  (!msg_last_r && (msg_count_r + 16'd1 == degree_i))) begin
                degree_mismatch_r <= 1'b1;
                state_r <= ST_DONE;
              end else if (msg_count_r + 16'd1 >= degree_i) begin
                state_r <= ST_DONE;
              end else begin
                state_r <= ST_WAIT_MSG;
              end
            end else begin
              add_base_r <= add_base_r + LANES;
            end
          end
        end

        ST_DONE: begin
          if (acc_ready_i)
            state_r <= ST_IDLE;
        end

        default: state_r <= ST_IDLE;
      endcase
    end
  end

  assign start_ready_o = (state_r == ST_IDLE);
  assign msg_ready_o   = (state_r == ST_WAIT_MSG) && (msg_count_r < degree_i);
  assign acc_valid_o   = (state_r == ST_DONE);
  assign dim_o         = dim_i;
  assign msg_count_o   = msg_count_r;
  assign degree_mismatch_o = degree_mismatch_r;

  always_comb begin
    acc_eta_flat_o = '0;
    acc_L_flat_o   = '0;
    for (int i = 0; i < GBP_MAX_VAR_DIM; i++) begin
      if (i < d_i)
        acc_eta_flat_o[i*32 +: 32] = acc[ETA_OFF + i];
    end
    for (int i = 0; i < GBP_MAX_PACKED_VAR; i++) begin
      if (i < p_i)
        acc_L_flat_o[i*32 +: 32] = acc[L_OFF + i];
    end
  end

endmodule
