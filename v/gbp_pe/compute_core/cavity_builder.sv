// cavity_builder.sv
// GBP Compute Core v0.7 — cavity builder
// A_cav = L_oo + belief_L - old_msg_L
// eta_cav = eta_o + belief_eta - old_msg_eta
// V1a: use 8 FP32 add/sub lanes and keep accumulator/beat data locally.

module cavity_builder
  import gbp_op_pkg::*;
(
  input  logic     clk_i,
  input  logic     reset_i,

  input  logic     start_valid_i,
  output logic     start_ready_o,
  input  gbp_dim_e dim_o_i,

  input  logic                 beat_valid_i,
  output logic                 beat_ready_o,
  input  operand_stream_kind_e beat_kind_i,
  input  logic [OPERAND_STREAM_WIDTH*32-1:0] beat_data_flat_i,
  input  logic                 beat_last_i,

  output logic     cav_valid_o,
  input  logic     cav_ready_i,
  output logic [GBP_MAX_VAR_DIM*32-1:0]    cav_eta_flat_o,
  output logic [GBP_MAX_PACKED_VAR*32-1:0] cav_L_flat_o,

  output logic     stream_error_o
);

  localparam int FP_E = 8;
  localparam int FP_M = 23;
  localparam int LANES = 8;

  logic [2:0] d_o;
  logic [4:0] e_o;
  assign d_o = dim_to_val(dim_o_i);
  assign e_o = 5'(E(d_o));

  logic [31:0] acc [GBP_MAX_MSG_SCALAR];
  logic [31:0] beat_data_r [OPERAND_STREAM_WIDTH];

  typedef enum logic [3:0] {
    ST_IDLE,
    ST_FACTOR,
    ST_BELIEF_LATCH,
    ST_BELIEF_FP,
    ST_OLD_LATCH,
    ST_OLD_FP,
    ST_DONE,
    ST_ERROR
  } state_e;

  state_e state_r;
  logic [4:0] global_idx_r;
  logic [3:0] beat_base_r;
  logic       beat_last_r;
  logic       fp_started_r;
  logic [LANES-1:0] lane_active_r;
  logic [LANES-1:0] lane_done_w;
  logic [4:0] scalars_in_beat;

  assign scalars_in_beat = beat_last_r
                         ? (e_o - 5'(global_idx_r - beat_base_r))
                         : 5'(OPERAND_STREAM_WIDTH);

  logic [LANES-1:0] fp_v_i, fp_ready, fp_v_o, fp_yumi;
  logic [31:0] fp_a_i [LANES];
  logic [31:0] fp_b_i [LANES];
  logic [31:0] fp_z_o [LANES];
  logic fp_sub_i;

  for (genvar l = 0; l < LANES; l++) begin : gen_add_lane
    bsg_fpu_add_sub #(.e_p(FP_E), .m_p(FP_M)) u_fp (
      .clk_i(clk_i), .reset_i(reset_i), .en_i(1'b1),
      .v_i(fp_v_i[l]), .a_i(fp_a_i[l]), .b_i(fp_b_i[l]), .sub_i(fp_sub_i),
      .ready_and_o(fp_ready[l]),
      .v_o(fp_v_o[l]), .z_o(fp_z_o[l]),
      .unimplemented_o(), .invalid_o(), .overflow_o(), .underflow_o(),
      .yumi_i(fp_yumi[l])
    );
  end

  logic [4:0] lane_abs_idx [LANES];
  logic [4:0] lane_beat_idx [LANES];
  logic [LANES-1:0] lane_valid_w;
  always_comb begin
    for (int l = 0; l < LANES; l++) begin
      lane_abs_idx[l]  = global_idx_r + 5'(l);
      lane_beat_idx[l] = 5'(beat_base_r) + 5'(l);
      lane_valid_w[l]  = (lane_abs_idx[l] < e_o) && (lane_beat_idx[l] < scalars_in_beat);
    end
  end

  logic all_ready_w;
  always_comb begin
    all_ready_w = 1'b1;
    for (int l = 0; l < LANES; l++) begin
      if (lane_valid_w[l])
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
      if ((state_r == ST_BELIEF_FP) || (state_r == ST_OLD_FP)) begin
        if (fp_started_r) begin
          if (lane_active_r[l] && fp_v_o[l])
            fp_yumi[l] = 1'b1;
        end else if (lane_valid_w[l]) begin
          fp_v_i[l] = 1'b1;
          fp_a_i[l] = acc[lane_abs_idx[l]];
          fp_b_i[l] = beat_data_r[lane_beat_idx[l][3:0]];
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
      state_r        <= ST_IDLE;
      global_idx_r   <= '0;
      beat_base_r    <= '0;
      beat_last_r    <= 1'b0;
      fp_started_r   <= 1'b0;
      lane_active_r  <= '0;
      stream_error_o <= 1'b0;
      for (int i = 0; i < GBP_MAX_MSG_SCALAR; i++) acc[i] <= '0;
      for (int i = 0; i < OPERAND_STREAM_WIDTH; i++) beat_data_r[i] <= '0;
    end else begin
      case (state_r)
        ST_IDLE: begin
          stream_error_o <= 1'b0;
          fp_started_r   <= 1'b0;
          lane_active_r  <= '0;
          if (start_valid_i && start_ready_o) begin
            state_r      <= ST_FACTOR;
            global_idx_r <= '0;
            beat_base_r  <= '0;
            for (int i = 0; i < GBP_MAX_MSG_SCALAR; i++) acc[i] <= '0;
          end
        end

        ST_FACTOR: begin
          if (beat_valid_i && beat_ready_o) begin
            if (beat_kind_i != OST_CAV_FACTOR_O) begin
              state_r <= ST_ERROR;
              stream_error_o <= 1'b1;
            end else begin
              for (int i = 0; i < OPERAND_STREAM_WIDTH; i++) begin
                if (global_idx_r + 5'(i) < e_o)
                  acc[global_idx_r + 5'(i)] <= beat_data_flat_i[i*32 +: 32];
              end
              if (beat_last_i) begin
                state_r      <= ST_BELIEF_LATCH;
                global_idx_r <= '0;
                beat_base_r  <= '0;
              end else begin
                global_idx_r <= global_idx_r + OPERAND_STREAM_WIDTH;
              end
            end
          end
        end

        ST_BELIEF_LATCH: begin
          if (beat_valid_i && beat_ready_o) begin
            if (beat_kind_i != OST_CAV_BELIEF_O) begin
              state_r <= ST_ERROR;
              stream_error_o <= 1'b1;
            end else begin
              beat_last_r <= beat_last_i;
              beat_base_r <= '0;
              fp_started_r <= 1'b0;
              lane_active_r <= '0;
              for (int i = 0; i < OPERAND_STREAM_WIDTH; i++)
                beat_data_r[i] <= beat_data_flat_i[i*32 +: 32];
              state_r <= ST_BELIEF_FP;
            end
          end
        end

        ST_BELIEF_FP: begin
          if (!fp_started_r && all_ready_w) begin
            fp_started_r <= 1'b1;
            lane_active_r <= lane_valid_w;
          end else if (fp_started_r && wave_done_w) begin
            for (int l = 0; l < LANES; l++) begin
              if (lane_active_r[l])
                acc[lane_abs_idx[l]] <= fp_z_o[l];
            end
            fp_started_r  <= 1'b0;
            lane_active_r <= '0;
            if (global_idx_r + LANES >= e_o) begin
              state_r      <= ST_OLD_LATCH;
              global_idx_r <= '0;
              beat_base_r  <= '0;
            end else if (beat_base_r + LANES >= scalars_in_beat) begin
              global_idx_r <= global_idx_r + LANES;
              beat_base_r <= '0;
              state_r <= ST_BELIEF_LATCH;
            end else begin
              global_idx_r <= global_idx_r + LANES;
              beat_base_r  <= beat_base_r + LANES;
            end
          end
        end

        ST_OLD_LATCH: begin
          if (beat_valid_i && beat_ready_o) begin
            if (beat_kind_i != OST_CAV_OLD_TO_O) begin
              state_r <= ST_ERROR;
              stream_error_o <= 1'b1;
            end else begin
              beat_last_r <= beat_last_i;
              beat_base_r <= '0;
              fp_started_r <= 1'b0;
              lane_active_r <= '0;
              for (int i = 0; i < OPERAND_STREAM_WIDTH; i++)
                beat_data_r[i] <= beat_data_flat_i[i*32 +: 32];
              state_r <= ST_OLD_FP;
            end
          end
        end

        ST_OLD_FP: begin
          if (!fp_started_r && all_ready_w) begin
            fp_started_r <= 1'b1;
            lane_active_r <= lane_valid_w;
          end else if (fp_started_r && wave_done_w) begin
            for (int l = 0; l < LANES; l++) begin
              if (lane_active_r[l])
                acc[lane_abs_idx[l]] <= fp_z_o[l];
            end
            fp_started_r  <= 1'b0;
            lane_active_r <= '0;
            if (global_idx_r + LANES >= e_o) begin
              state_r      <= ST_DONE;
              global_idx_r <= '0;
              beat_base_r  <= '0;
            end else if (beat_base_r + LANES >= scalars_in_beat) begin
              global_idx_r <= global_idx_r + LANES;
              beat_base_r <= '0;
              state_r <= ST_OLD_LATCH;
            end else begin
              global_idx_r <= global_idx_r + LANES;
              beat_base_r  <= beat_base_r + LANES;
            end
          end
        end

        ST_DONE: begin
          if (cav_ready_i)
            state_r <= ST_IDLE;
        end

        ST_ERROR: begin
          fp_started_r <= 1'b0;
          lane_active_r <= '0;
          // Report the malformed transaction for one cycle, then return to a
          // clean command boundary. A latched error would poison every later
          // command before the core can issue a new cavity-start handshake.
          state_r <= ST_IDLE;
          stream_error_o <= 1'b0;
        end

        default: begin
          state_r <= ST_ERROR;
          stream_error_o <= 1'b1;
        end
      endcase
    end
  end

  assign fp_sub_i = (state_r == ST_OLD_FP);
  assign start_ready_o = (state_r == ST_IDLE);
  assign beat_ready_o  = (state_r == ST_FACTOR)
                      || (state_r == ST_BELIEF_LATCH)
                      || (state_r == ST_OLD_LATCH);
  assign cav_valid_o   = (state_r == ST_DONE);

  always_comb begin
    cav_eta_flat_o = '0;
    cav_L_flat_o   = '0;
    for (int i = 0; i < GBP_MAX_VAR_DIM; i++) begin
      if (i < d_o)
        cav_eta_flat_o[i*32 +: 32] = acc[i];
    end
    for (int i = 0; i < GBP_MAX_PACKED_VAR; i++) begin
      if (i < P(d_o))
        cav_L_flat_o[i*32 +: 32] = acc[d_o + i];
    end
  end

endmodule
