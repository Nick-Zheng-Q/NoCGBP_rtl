// gbp_pe_compute_subsystem.sv
// Encapsulates the descriptor-driven compute datapath using the new
// gbp_compute_core via compute_unit_wrapper.
//
// V0 scope:
//   - One 64-bit SPM read port (operand streams)
//   - One 64-bit SPM write port (writeback)
//   - Legacy scalar command interface is converted to cu_cmd_t internally.
//   - OP_BELIEF with degree == 0 (prior-only) is the first supported path.

module gbp_pe_compute_subsystem
  import gbp_pkg::*;
  import gbp_op_pkg::*;
#(
    parameter int NODE_ID_W     = gbp_pkg::NODE_ID_W,
    parameter int SPM_ADDR_W    = gbp_pkg::SPM_ADDR_W,
    parameter int STATE_WORDS_W = gbp_pkg::STATE_WORDS_W,
    parameter int ADJ_COUNT_W   = gbp_pkg::NODE_ADJ_COUNT_W,
    parameter int DOF_W         = gbp_pkg::DOF_W,
    parameter int BEAT_BITS     = gbp_pkg::BEAT_BITS,
    parameter int FP32_W        = gbp_pkg::FP32_W,
    parameter int PHYSICAL_FMA_LANES_P = 9,
    parameter int BA_NUM_UNDAMPED_ITERS_P = 6
) (
    input logic clk,
    input logic rst_n,
    input logic region_clear_i,

    // Command from control subsystem
    input  logic                                cmd_valid_i,
    output logic                                cmd_ready_o,
    input  logic [    NODE_ID_W-1:0]            cmd_node_id_i,
    input  logic                                cmd_is_factor_i,
    input  logic                                cmd_is_ba_factor_i,
    input  logic [        DOF_W-1:0]            cmd_dof_i,
    input  logic [  ADJ_COUNT_W-1:0]            cmd_adj_count_i,
    input  logic [STATE_WORDS_W-1:0]            cmd_state_words_i,
    input  logic [   SPM_ADDR_W-1:0]            cmd_state_base_i,
    input  logic [MAX_ADJ_COUNT-1:0][DOF_W-1:0] cmd_neighbor_dofs_i,
    input  logic [MAX_ADJ_COUNT-1:0][SPM_ADDR_W-1:0] cmd_msg_bases_i,
    // High-degree variables supply incoming message descriptors one at a time
    // after their prior descriptor has been issued.  This removes the fixed
    // descriptor-count limit from the active belief path.
    input  logic                                cmd_stream_messages_i,
    input  logic                                stream_msg_valid_i,
    output logic                                stream_msg_ready_o,
    input  logic [SPM_ADDR_W-1:0]              stream_msg_base_i,
    input  logic [15:0]                        stream_msg_nbeats_i,

    // Neighbor state from accumulator (legacy port; unused in V0 new-core path)
    input  logic              ns_valid_i,
    output logic              ns_ready_o,
    input  logic [FP32_W-1:0] ns_data_i,
    input  logic              ns_last_i,

    // SPM read port 0: operand streams (to memory subsystem)
    output logic                  spm_rd0_valid_o,
    input  logic                  spm_rd0_ready_i,
    output logic [SPM_ADDR_W-1:0] spm_rd0_addr_o,
    input  logic [ BEAT_BITS-1:0] spm_rd0_data_i,

    // SPM read port 1: unused in V0
    output logic                  spm_rd1_valid_o,
    input  logic                  spm_rd1_ready_i,
    output logic [SPM_ADDR_W-1:0] spm_rd1_addr_o,
    input  logic [ BEAT_BITS-1:0] spm_rd1_data_i,

    // SPM write port (to memory subsystem)
    output logic                   spm_wr_valid_o,
    input  logic                   spm_wr_ready_i,
    output logic [ SPM_ADDR_W-1:0] spm_wr_addr_o,
    output logic [  BEAT_BITS-1:0] spm_wr_data_o,
    output logic [BEAT_BITS/8-1:0] spm_wr_wstrb_o,

    // Completion
    output logic                 done_valid_o,
    input  logic                 done_ready_i,
    output logic [NODE_ID_W-1:0] done_node_id_o,
    output logic                 done_is_factor_o,

    // Batch completion (to fetch subsystem / response collector)
    output logic batch_done_o,

    // No outstanding command, operand stream, writeback, or completion token.
    output logic idle_o
);

  // ------------------------------------------------------------------
  // Command conversion: legacy scalar fields -> cu_cmd_t
  // ------------------------------------------------------------------
  cu_cmd_t cu_cmd;
  logic [2:0] cu_cmd_d_i;
  logic [15:0] cu_cmd_e_i;
  logic [15:0] cu_cmd_e_o;
  logic [15:0] cu_cmd_static_words_i;
  logic [15:0] cu_cmd_nbeats_per_stream;
  logic [15:0] cu_cmd_other_nbeats_per_stream;
  logic [15:0] cu_cmd_static_nbeats;
  logic [15:0] cu_cmd_prior_nbeats;
  logic [15:0] cu_cmd_stream_stride_i;
  logic [15:0] cu_cmd_static_stride_i;
  logic [2:0]  cu_cmd_d_o;

  typedef enum logic [3:0] {
    BA_IDLE,
    BA_LOAD,
    BA_POLICY_START,
    BA_POLICY_WAIT,
    BA_RELIN_START,
    BA_RELIN_WAIT,
    BA_CACHE_DESC,
    BA_CACHE_WORDS,
    BA_CACHE_WAIT,
    // Invalid BA observations are a neutral factor.  They bypass the common
    // core and commit a zero message through the existing write engine.
    BA_DROP_DESC,
    BA_DROP_WORDS,
    BA_DROP_WAIT,
    BA_REUSE_PREP,
    BA_QUEUE
  } ba_state_e;

  typedef enum logic [1:0] {
    BA_CORE_IDLE,
    BA_CORE_READY,
    BA_CORE_ACTIVE
  } ba_core_state_e;

  ba_state_e ba_state_r;
  ba_core_state_e ba_core_state_r;
  logic      ba_core_prefetched_r;
  logic      ba_core_bank_available;
  logic      ba_core_bank_load;
  cu_cmd_t   ba_cmd_r;
  cu_cmd_t   ba_core_cmd_r;
  cu_cmd_t   ba_pending_cmd_r;
  logic      ba_pending_valid_r;
  logic      ba_pending_enqueue;
  logic      ba_pending_dequeue;
  logic      ba_cmd_bypass;
  logic [2:0] ba_raw_desc_idx_r;
  logic [2:0] ba_emit_stream_r;
  logic [15:0] ba_emit_beat_r;
  logic [5:0] ba_cache_word_idx_r;
  logic [BA_FACTOR_STATE_WORDS-1:0][31:0] ba_record_r;
  logic [BA_GLOBAL_CONFIG_WORDS-1:0][31:0] ba_intrinsics_r;
  logic ba_intrinsics_valid_r;
  logic [BA_REMOTE_CAMERA_SNAPSHOT_WORDS-1:0][31:0] ba_other_state_r;
  logic [BA_REMOTE_CAMERA_SNAPSHOT_WORDS-1:0][31:0] ba_target_state_r;
  logic [71:0][31:0] ba_static_r, ba_static_next;
  logic [26:0][31:0] ba_factor_o_r, ba_factor_o_next;
  logic [26:0][31:0] ba_belief_o_r, ba_belief_o_next;
  logic [26:0][31:0] ba_old_o_r, ba_old_o_next;
  logic [71:0][31:0] ba_core_static_r;
  logic [26:0][31:0] ba_core_factor_o_r;
  logic [26:0][31:0] ba_core_belief_o_r;
  logic [26:0][31:0] ba_core_old_o_r;

  logic ba_linearize_start_valid;
  logic ba_linearize_start_ready;
  logic ba_linearize_result_valid;
  logic [2*32-1:0] ba_linearize_prediction_flat;
  logic [2*32-1:0] ba_linearize_residual_flat;
  logic [2*9*32-1:0] ba_linearize_jacobian_flat;
  fp32_t ba_linearize_variance;
  logic ba_linearize_robust;
  logic [9*32-1:0] ba_linearize_eta_flat;
  logic [9*9*32-1:0] ba_linearize_lambda_flat;
  logic ba_linearize_fail;
  logic [9*32-1:0] ba_current_state_flat;
  logic [9*32-1:0] ba_linpoint_flat;
  logic [9*32-1:0] ba_linearize_state_flat;
  logic [4*32-1:0] ba_intrinsics_flat;
  logic [2*32-1:0] ba_measurement_flat;
  logic [2*32-1:0] ba_cached_prediction_flat;
  logic [2*9*32-1:0] ba_cached_jacobian_flat;
  logic ba_policy_start_valid, ba_policy_start_ready;
  logic ba_policy_result_valid, ba_policy_relinearize, ba_policy_fail;
  logic [31:0] ba_policy_norm_sq;
  logic ba_policy_fma_req, ba_policy_fma_ready, ba_policy_fma_rsp;
  logic [2:0] ba_policy_fma_op;
  fp32_t ba_policy_fma_a, ba_policy_fma_b, ba_policy_fma_c, ba_policy_fma_z;
  logic [11:0] ba_lin_fma_req, ba_lin_fma_ready, ba_lin_fma_rsp;
  logic [12*3-1:0] ba_lin_fma_op;
  logic [12*32-1:0] ba_lin_fma_a, ba_lin_fma_b, ba_lin_fma_c, ba_lin_fma_z;
  logic [12*8-1:0] ba_lin_fma_req_tag, ba_lin_fma_rsp_tag;
  logic ba_lin_div_req, ba_lin_div_ready, ba_lin_div_sqrt, ba_lin_div_rsp;
  fp32_t ba_lin_div_a, ba_lin_div_b, ba_lin_div_z;
  logic [7:0] ba_lin_div_req_tag, ba_lin_div_rsp_tag;
  logic [11:0] ba_shared_fma_req, ba_shared_fma_ready, ba_shared_fma_rsp;
  logic [12*3-1:0] ba_shared_fma_op;
  logic [12*32-1:0] ba_shared_fma_a, ba_shared_fma_b, ba_shared_fma_c, ba_shared_fma_z;
  logic [12*8-1:0] ba_shared_fma_req_tag, ba_shared_fma_rsp_tag;
  logic ba_shared_div_req, ba_shared_div_ready, ba_shared_div_sqrt, ba_shared_div_rsp;
  fp32_t ba_shared_div_a, ba_shared_div_b, ba_shared_div_z;
  logic [7:0] ba_shared_div_req_tag, ba_shared_div_rsp_tag;
  logic ba_relinearize_r;
  logic ba_reuse_valid_r;
  logic [NODE_ID_W-1:0] ba_reuse_node_id_r;
  logic ba_reuse_direction_r;
  logic [SPM_ADDR_W-1:0] ba_reuse_physical_base_r;
  logic ba_reuse_hit;

  logic ba_raw_req_valid;
  logic [31:0] ba_raw_req_op_id;
  operand_stream_kind_e ba_raw_req_kind;
  logic [SPM_ADDR_W-1:0] ba_raw_req_base_addr;
  logic [15:0] ba_raw_req_nbeats;
  logic ba_raw_req_fire;
  logic ba_cmd_accept;
  logic ba_variable_cmd;
  logic wrapper_cmd_omit_belief_residual;

  cu_cmd_t wrapper_cu_cmd;
  cu_cmd_t ba_launch_cmd;

  function automatic gbp_dim_e dof_to_dim(input logic [DOF_W-1:0] dof);
    case (dof)
      DOF_W'(3): dof_to_dim = DIM_3;
      DOF_W'(6): dof_to_dim = DIM_6;
      default:   dof_to_dim = DIM_1;
    endcase
  endfunction

  function automatic logic [2:0] dof_to_val(input logic [DOF_W-1:0] dof);
    case (dof)
      DOF_W'(3): dof_to_val = 3'd3;
      DOF_W'(6): dof_to_val = 3'd6;
      default:   dof_to_val = 3'd1;
    endcase
  endfunction

  function automatic logic [15:0] compact_words_for_val(input logic [2:0] dim_val);
    case (dim_val)
      3'd3: compact_words_for_val = 16'd9;
      3'd6: compact_words_for_val = 16'd27;
      default: compact_words_for_val = 16'd2;
    endcase
  endfunction

  always_comb begin
    ba_variable_cmd = !cmd_is_factor_i
                   && (((cmd_dof_i == DOF_W'(6))
                        && (cmd_state_words_i == STATE_WORDS_W'(BA_CAMERA_STATE_WORDS)))
                       || ((cmd_dof_i == DOF_W'(3))
                           && (cmd_state_words_i == STATE_WORDS_W'(BA_LANDMARK_STATE_WORDS))));
  end

  always_comb begin
    cu_cmd.op = cmd_is_factor_i ? OP_MSG_F2V : OP_BELIEF;

    // Current compute-core message path uses dim_i for the produced/current
    // message side and dim_o for the eliminated/neighbor side.  For symmetric
    // scalar/SE2/SE3 factors this is identical to the legacy cmd_dof_i path.
    // For BA-style factors, the factor node header carries the produced side
    // dof and adjacency[0] carries the neighbor dof.
    cu_cmd.dim_i = dof_to_dim(cmd_dof_i);
    cu_cmd_d_i   = dof_to_val(cmd_dof_i);
    if (cmd_is_factor_i && (cmd_adj_count_i != '0) && (cmd_neighbor_dofs_i[0] != '0)) begin
      cu_cmd.dim_o = dof_to_dim(cmd_neighbor_dofs_i[0]);
      cu_cmd_d_o   = dof_to_val(cmd_neighbor_dofs_i[0]);
    end else begin
      cu_cmd.dim_o = dof_to_dim(cmd_dof_i);
      cu_cmd_d_o   = dof_to_val(cmd_dof_i);
    end

    if (!cmd_is_factor_i) begin
      cu_cmd.factor_type = FACTOR_SCALAR;
    end else if (cmd_is_ba_factor_i) begin
      cu_cmd.factor_type = FACTOR_BA;
    end else begin
      case (cu_cmd_d_i)
        3'd3: cu_cmd.factor_type = FACTOR_SE2;
        3'd6: cu_cmd.factor_type = FACTOR_SE3;
        default: cu_cmd.factor_type = FACTOR_SCALAR;
      endcase
    end

    // Direction is only used by the current op_decoder sanity check.  Match its
    // BA convention: 6->3 uses 0, 3->6 uses 1.
    cu_cmd.direction = (cu_cmd.factor_type == FACTOR_BA) && (cu_cmd_d_i == 3'd3) && (cu_cmd_d_o == 3'd6);

    cu_cmd.ctx_id            = 1'b0;
    cu_cmd.op_id             = {{32 - NODE_ID_W{1'b0}}, cmd_node_id_i};
    cu_cmd.node_id           = {{32 - NODE_ID_W{1'b0}}, cmd_node_id_i};
    cu_cmd.factor_id         = '0;
    // BA variables retain an immutable prior at state_base and store the
    // current compact belief/mean immediately after it. Generic variables
    // retain their legacy contiguous writeback at state_base.
    cu_cmd.dst_addr          = ba_variable_cmd
      ? {{32 - SPM_ADDR_W{1'b0}},
         SPM_ADDR_W'(cmd_state_base_i + compact_words_for_val(cu_cmd_d_i))}
      : {{32 - SPM_ADDR_W{1'b0}}, cmd_state_base_i};
    cu_cmd.aux_addr          = '0;
    cu_cmd.damping           = '0;
    // The simulator uses a general pivoted solve for BA cavities. The shared
    // hardware LDLT instead uses its existing diagonal-loading control to
    // absorb small FP32 indefiniteness without adding an application solver.
    cu_cmd.diag_lambda       = (cmd_is_ba_factor_i || ba_variable_cmd)
                             ? 32'h3A83126F : '0;  // 1e-3
    cu_cmd.pivot_eps         = 32'h2B8CBCCC;  // FP32 1e-12
    cu_cmd.regularize_en     = cmd_is_ba_factor_i || ba_variable_cmd;
    cu_cmd.degree            = 16'(cmd_adj_count_i);

    // Message scalar count E(dim_i) = dim_i + P(dim_i).  The current
    // compute-core operand_window stores the old message with the dim_i side,
    // so the static stream length is E(dim_i) + dim_i*dim_o + E(dim_i).
    cu_cmd_e_i = compact_words_for_val(cu_cmd_d_i);
    cu_cmd_e_o = compact_words_for_val(cu_cmd_d_o);
    cu_cmd_static_words_i = cu_cmd_e_i + 16'(dim_product(cu_cmd_d_i, cu_cmd_d_o)) + cu_cmd_e_i;
    cu_cmd_nbeats_per_stream = (cu_cmd_e_i + 16'd15) >> 4;
    cu_cmd_other_nbeats_per_stream = (cu_cmd_e_o + 16'd15) >> 4;
    cu_cmd_static_nbeats     = (cu_cmd_static_words_i + 16'd15) >> 4;
    cu_cmd_prior_nbeats      = (cu_cmd_e_i + 16'(cu_cmd_d_i) + 16'd15) >> 4;
    cu_cmd_stream_stride_i   = cu_cmd_nbeats_per_stream << 4;
    cu_cmd_static_stride_i   = cu_cmd_static_nbeats << 4;

    if (cmd_is_factor_i) begin
      // Factor (OP_MSG_F2V): the static stream is
      //   eta_i/L_ii, L_io_dense, old_msg_to_i
      // with length 2*E(d) + d*d.  Legacy one-neighbor tests keep this stream
      // at state_base.  Directed pairwise nodes keep the output message at
      // state_base and put immutable factor operands at state_base + 16 words.
      cu_cmd.operand_desc[0].valid = 1'b1;
      cu_cmd.operand_desc[0].kind = OST_MSG_STATIC;
      cu_cmd.operand_desc[0].base_addr = (cmd_state_words_i <= STATE_WORDS_W'(2))
        ? {{32 - SPM_ADDR_W{1'b0}}, SPM_ADDR_W'(cmd_state_base_i + SPM_ADDR_W'(16))}
        : {{32 - SPM_ADDR_W{1'b0}}, cmd_state_base_i};
      cu_cmd.operand_desc[0].nbeats = cu_cmd_static_nbeats;

      cu_cmd.operand_desc[1].valid = 1'b1;
      cu_cmd.operand_desc[1].kind = OST_CAV_FACTOR_O;
      cu_cmd.operand_desc[1].base_addr = (cmd_state_words_i <= STATE_WORDS_W'(2))
        ? {{32 - SPM_ADDR_W{1'b0}},
           SPM_ADDR_W'(cmd_state_base_i + SPM_ADDR_W'(16) + cu_cmd_static_stride_i)}
        : {{32 - SPM_ADDR_W{1'b0}}, SPM_ADDR_W'(cmd_state_base_i + cu_cmd_static_stride_i)};
      cu_cmd.operand_desc[1].nbeats = cu_cmd_other_nbeats_per_stream;

      cu_cmd.operand_desc[2].valid = 1'b1;
      cu_cmd.operand_desc[2].kind = OST_CAV_BELIEF_O;
      // For pairwise factor-message nodes, adjacency entry 0 points to the
      // eliminated/other variable.  Use that variable's current compact belief
      // as the cavity belief stream when the node has the two-entry pairwise
      // adjacency shape.  Older one-neighbor smoke tests keep using the
      // hand-written cavity belief stream in the factor state region.
      cu_cmd.operand_desc[2].base_addr = (cmd_state_words_i <= STATE_WORDS_W'(2))
        ? {{32 - SPM_ADDR_W{1'b0}}, cmd_msg_bases_i[0]}
        : {{32 - SPM_ADDR_W{1'b0}},
           SPM_ADDR_W'(cmd_state_base_i + cu_cmd_static_stride_i + cu_cmd_stream_stride_i)};
      cu_cmd.operand_desc[2].nbeats = cu_cmd_other_nbeats_per_stream;

      cu_cmd.operand_desc[3].valid = 1'b1;
      cu_cmd.operand_desc[3].kind = OST_CAV_OLD_TO_O;
      cu_cmd.operand_desc[3].base_addr = (cmd_state_words_i <= STATE_WORDS_W'(2))
        ? {{32 - SPM_ADDR_W{1'b0}},
           SPM_ADDR_W'(cmd_state_base_i + SPM_ADDR_W'(16) + cu_cmd_static_stride_i + (cu_cmd_stream_stride_i << 1))}
        : {{32 - SPM_ADDR_W{1'b0}},
           SPM_ADDR_W'(cmd_state_base_i + cu_cmd_static_stride_i + (cu_cmd_stream_stride_i << 1))};
      cu_cmd.operand_desc[3].nbeats = cu_cmd_other_nbeats_per_stream;

      for (int i = 4; i < 9; i++) begin
        cu_cmd.operand_desc[i].valid     = 1'b0;
        cu_cmd.operand_desc[i].kind      = OST_MSG_STATIC;
        cu_cmd.operand_desc[i].base_addr = '0;
        cu_cmd.operand_desc[i].nbeats    = '0;
      end
    end else begin
      // Belief (OP_BELIEF): prior stream + message stream (if degree >= 1)
      cu_cmd.operand_desc[0].valid     = 1'b1;
      cu_cmd.operand_desc[0].kind      = OST_BELIEF_PRIOR;
      cu_cmd.operand_desc[0].base_addr =
        ba_variable_cmd
          ? {{32 - SPM_ADDR_W{1'b0}}, cmd_state_base_i}
          : (cmd_state_words_i > STATE_WORDS_W'(cu_cmd_stream_stride_i + 16'd6))
          ? {{32 - SPM_ADDR_W{1'b0}}, SPM_ADDR_W'(cmd_state_base_i + cu_cmd_stream_stride_i)}
          : {{32 - SPM_ADDR_W{1'b0}}, cmd_state_base_i};
      cu_cmd.operand_desc[0].nbeats    = cu_cmd_prior_nbeats;

      for (int i = 1; i < 9; i++) begin
        cu_cmd.operand_desc[i].valid     = !cmd_stream_messages_i && (cmd_adj_count_i >= ADJ_COUNT_W'(i));
        cu_cmd.operand_desc[i].kind      = OST_BELIEF_MSG;
        cu_cmd.operand_desc[i].base_addr = {
          {32 - SPM_ADDR_W{1'b0}}, cmd_msg_bases_i[i-1]
        };
        cu_cmd.operand_desc[i].nbeats    = cu_cmd_nbeats_per_stream;
      end
    end
  end

  always_comb begin
    wrapper_cu_cmd = cu_cmd;
    if (ba_core_state_r != BA_CORE_IDLE) begin
      wrapper_cu_cmd = ba_core_cmd_r;
    end
  end

  always_comb begin
    ba_launch_cmd = cu_cmd;
    ba_launch_cmd.operand_desc[2].base_addr =
        {{32-SPM_ADDR_W{1'b0}}, cmd_msg_bases_i[0]};
    ba_launch_cmd.aux_addr = {{32-SPM_ADDR_W{1'b0}}, cmd_msg_bases_i[1]};
    if (ba_pending_dequeue) begin
      ba_launch_cmd = ba_pending_cmd_r;
    end
  end

  always_comb begin
    ba_current_state_flat = '0;
    ba_linpoint_flat = '0;
    ba_cached_prediction_flat = '0;
    ba_cached_jacobian_flat = '0;
    ba_intrinsics_flat = '0;
    ba_measurement_flat = {ba_record_r[37], ba_record_r[36]};
    for (int i = 0; i < 4; i++) begin
      ba_intrinsics_flat[i*32 +: 32] = ba_intrinsics_r[i];
    end
    for (int i = 0; i < 9; i++) begin
      ba_linpoint_flat[i*32 +: 32] = ba_record_r[43+i];
    end
    for (int i = 0; i < 2; i++) begin
      ba_cached_prediction_flat[i*32 +: 32] = ba_record_r[52+i];
    end
    for (int i = 0; i < 18; i++) begin
      ba_cached_jacobian_flat[i*32 +: 32] = ba_record_r[54+i];
    end
    if (!ba_cmd_r.direction) begin
      for (int i = 0; i < 6; i++) begin
        ba_current_state_flat[i*32 +: 32] = ba_target_state_r[27+i];
      end
      for (int i = 0; i < 3; i++) begin
        ba_current_state_flat[(6+i)*32 +: 32] = ba_other_state_r[9+i];
      end
    end else begin
      for (int i = 0; i < 6; i++) begin
        ba_current_state_flat[i*32 +: 32] = ba_other_state_r[27+i];
      end
      for (int i = 0; i < 3; i++) begin
        ba_current_state_flat[(6+i)*32 +: 32] = ba_target_state_r[9+i];
      end
    end
  end

  assign ba_policy_start_valid = (ba_state_r == BA_POLICY_START);
  assign ba_linearize_state_flat = ba_relinearize_r
                                 ? ba_current_state_flat : ba_linpoint_flat;
  assign ba_linearize_start_valid = (ba_state_r == BA_RELIN_START);

  ba_relinearize_policy #(.EXTERNAL_ARITH_P(1'b1)) u_ba_relinearize_policy (
      .clk_i(clk),
      .reset_i(~rst_n),
      .start_valid_i(ba_policy_start_valid),
      .start_ready_o(ba_policy_start_ready),
      .start_cache_valid_i(ba_record_r[42] != '0),
      .start_iters_since_relin_i(ba_record_r[41]),
      .start_current_state_flat_i(ba_current_state_flat),
      .start_linpoint_flat_i(ba_linpoint_flat),
      .result_valid_o(ba_policy_result_valid),
      .result_ready_i(ba_state_r == BA_POLICY_WAIT),
      .result_relinearize_o(ba_policy_relinearize),
      .result_norm_sq_o(ba_policy_norm_sq),
      .result_fail_o(ba_policy_fail),
      .ext_fma_valid_o(ba_policy_fma_req),
      .ext_fma_ready_i(ba_policy_fma_ready),
      .ext_fma_op_o(ba_policy_fma_op), .ext_fma_a_o(ba_policy_fma_a),
      .ext_fma_b_o(ba_policy_fma_b), .ext_fma_c_o(ba_policy_fma_c),
      .ext_fma_valid_i(ba_policy_fma_rsp), .ext_fma_z_i(ba_policy_fma_z)
  );

  ba_linearization_frontend #(.EXTERNAL_ARITH_P(1'b1)) u_ba_linearization (
      .clk_i(clk),
      .reset_i(~rst_n),
      .start_valid_i(ba_linearize_start_valid),
      .start_ready_o(ba_linearize_start_ready),
      .start_use_cache_i(!ba_relinearize_r),
      .start_state_flat_i(ba_linearize_state_flat),
      .start_intrinsics_flat_i(ba_intrinsics_flat),
      .start_measurement_flat_i(ba_measurement_flat),
      .start_cached_prediction_flat_i(ba_cached_prediction_flat),
      .start_cached_jacobian_flat_i(ba_cached_jacobian_flat),
      .start_base_variance_i(ba_record_r[38]),
      .start_threshold_i(32'h40400000),
      .result_valid_o(ba_linearize_result_valid),
      .result_ready_i(ba_state_r == BA_RELIN_WAIT),
      .result_prediction_flat_o(ba_linearize_prediction_flat),
      .result_residual_flat_o(ba_linearize_residual_flat),
      .result_jacobian_flat_o(ba_linearize_jacobian_flat),
      .result_variance_o(ba_linearize_variance),
      .result_robust_o(ba_linearize_robust),
      .result_eta_flat_o(ba_linearize_eta_flat),
      .result_lambda_flat_o(ba_linearize_lambda_flat),
      .result_fail_o(ba_linearize_fail),
      .ext_fma_valid_o(ba_lin_fma_req), .ext_fma_ready_i(ba_lin_fma_ready),
      .ext_fma_op_flat_o(ba_lin_fma_op), .ext_fma_a_flat_o(ba_lin_fma_a),
      .ext_fma_b_flat_o(ba_lin_fma_b), .ext_fma_c_flat_o(ba_lin_fma_c),
      .ext_fma_tag_flat_o(ba_lin_fma_req_tag),
      .ext_fma_valid_i(ba_lin_fma_rsp), .ext_fma_z_flat_i(ba_lin_fma_z),
      .ext_fma_tag_flat_i(ba_lin_fma_rsp_tag),
      .ext_div_valid_o(ba_lin_div_req), .ext_div_ready_i(ba_lin_div_ready),
      .ext_div_sqrt_o(ba_lin_div_sqrt), .ext_div_a_o(ba_lin_div_a),
      .ext_div_b_o(ba_lin_div_b), .ext_div_tag_o(ba_lin_div_req_tag),
      .ext_div_valid_i(ba_lin_div_rsp), .ext_div_z_i(ba_lin_div_z),
      .ext_div_tag_i(ba_lin_div_rsp_tag)
  );

  always_comb begin
    ba_shared_fma_req = ba_lin_fma_req;
    ba_shared_fma_op = ba_lin_fma_op;
    ba_shared_fma_a = ba_lin_fma_a;
    ba_shared_fma_b = ba_lin_fma_b;
    ba_shared_fma_c = ba_lin_fma_c;
    ba_shared_fma_req_tag = ba_lin_fma_req_tag;
    ba_lin_fma_ready = ba_shared_fma_ready;
    ba_policy_fma_ready = 1'b0;
    if (ba_policy_fma_req) begin
      ba_shared_fma_req = '0;
      ba_shared_fma_req[0] = 1'b1;
      ba_shared_fma_op = '0;
      ba_shared_fma_a = '0;
      ba_shared_fma_b = '0;
      ba_shared_fma_c = '0;
      ba_shared_fma_req_tag = '0;
      ba_shared_fma_op[0 +: 3] = ba_policy_fma_op;
      ba_shared_fma_a[0 +: 32] = ba_policy_fma_a;
      ba_shared_fma_b[0 +: 32] = ba_policy_fma_b;
      ba_shared_fma_c[0 +: 32] = ba_policy_fma_c;
      ba_shared_fma_req_tag[0 +: 8] = 8'h50;
      ba_policy_fma_ready = ba_shared_fma_ready[0];
      ba_lin_fma_ready = '0;
    end

    ba_policy_fma_rsp = 1'b0;
    ba_policy_fma_z = '0;
    ba_lin_fma_rsp = '0;
    ba_lin_fma_z = ba_shared_fma_z;
    ba_lin_fma_rsp_tag = ba_shared_fma_rsp_tag;
    for (int lane = 0; lane < 12; lane++) begin
      if (ba_shared_fma_rsp[lane]
          && (ba_shared_fma_rsp_tag[lane*8 + 4 +: 4] == 4'h5)) begin
        ba_policy_fma_rsp = 1'b1;
        ba_policy_fma_z = ba_shared_fma_z[lane*32 +: 32];
      end else begin
        ba_lin_fma_rsp[lane] = ba_shared_fma_rsp[lane];
      end
    end

    ba_shared_div_req = ba_lin_div_req;
    ba_shared_div_sqrt = ba_lin_div_sqrt;
    ba_shared_div_a = ba_lin_div_a;
    ba_shared_div_b = ba_lin_div_b;
    ba_shared_div_req_tag = ba_lin_div_req_tag;
    ba_lin_div_ready = ba_shared_div_ready;
    ba_lin_div_rsp = ba_shared_div_rsp;
    ba_lin_div_z = ba_shared_div_z;
    ba_lin_div_rsp_tag = ba_shared_div_rsp_tag;
  end

  // ------------------------------------------------------------------
  // Compute unit wrapper + adapters
  // ------------------------------------------------------------------
  logic wrapper_cmd_valid, wrapper_cmd_ready;
  logic stream_messages_active_r;
  logic [31:0] stream_messages_op_id_r;
  logic wrapper_belief_msg_phase;

  logic wrapper_rd_req_valid, wrapper_rd_req_ready;
  logic [31:0] wrapper_rd_req_op_id;
  logic [ 3:0] wrapper_rd_req_op;
  logic [31:0] wrapper_rd_req_base_addr;
  logic [15:0] wrapper_rd_req_nbeats;
  logic [ 3:0] wrapper_rd_req_kind;

  logic dispatcher_desc_valid, dispatcher_desc_ready;
  logic                 [          31:0] dispatcher_desc_op_id;
  operand_stream_kind_e                  dispatcher_desc_kind;
  logic                 [SPM_ADDR_W-1:0] dispatcher_desc_base_addr;
  logic                 [          15:0] dispatcher_desc_nbeats;

  logic wrapper_wb_valid, wrapper_wb_ready;
  logic              [                       31:0] wrapper_wb_addr;
  logic              [                       15:0] wrapper_wb_nwords;
  logic              [                        3:0] wrapper_wb_kind;
  logic              [  GBP_MAX_WB_SCALARS*32-1:0] wrapper_wb_payload_flat;
  logic                                            wrapper_wb_fail;
  logic                                            wrapper_wb_regularized;
  logic                                            wrapper_wb_nan_guard;
  logic                                            ba_wrapper_bad_message;
  writeback_record_t                               wrapper_wb;

  logic                                            wrapper_operand_ready;
  logic              [OPERAND_STREAM_WIDTH*32-1:0] asm_operand_data_flat;
  logic                                            ba_emit_valid;
  logic                                            ba_emit_ready;
  operand_stream_kind_e                            ba_emit_kind;
  logic [15:0]                                     ba_emit_nbeats;
  logic [OPERAND_STREAM_WIDTH*32-1:0]              ba_emit_data_flat;

  logic wrapper_done_valid, wrapper_done_ready;
  logic [31:0] wrapper_done_node_id;
  logic [ 3:0] wrapper_done_op;

  localparam int DONE_Q_DEPTH = 2;
  localparam int DONE_Q_IDX_W = 1;
  logic [DONE_Q_DEPTH-1:0][NODE_ID_W-1:0] done_q_node_id_r;
  logic [DONE_Q_DEPTH-1:0]                done_q_is_factor_r;
  logic [DONE_Q_IDX_W-1:0]                done_q_head_r;
  logic [DONE_Q_IDX_W-1:0]                done_q_tail_r;
  logic [1:0]                             done_q_count_r;
  logic [1:0]                             done_q_committed_count_r;
  logic                                   done_q_empty_w;
  logic                                   done_q_full_w;
  logic                                   done_q_commit_w;
  logic                                   done_q_pop_w;
  logic                                   done_q_push_w;
  logic                                   wrapper_completion_desc_fire_w;
  logic                                   wrapper_done_push_w;
  logic                                   ba_drop_done_push_w;
  logic                                   wrapper_completion_pending_r;
  logic [NODE_ID_W-1:0]                   wrapper_completion_node_id_r;
  logic                                   wrapper_completion_is_factor_r;

  logic wse_done_valid;
  logic wse_completion_write_r;

  // Reconstruct writeback_record_t for wb_to_wse_adapter.  BA owns only the
  // nonlinear control path; all GBP arithmetic and message formation remain
  // in the common compute wrapper.  A failed or non-finite common-core BA
  // result is a neutral factor contribution, so clamp the committed message
  // here rather than allowing it to contaminate subsequent variable beliefs.
  always_comb begin
    ba_wrapper_bad_message = (ba_core_state_r == BA_CORE_ACTIVE)
                          && (wrapper_wb_fail || wrapper_wb_nan_guard);
    if ((ba_core_state_r == BA_CORE_ACTIVE) && wrapper_wb_valid) begin
      for (int i = 0; i < GBP_MAX_WB_SCALARS; i++) begin
        if ((i < wrapper_wb_nwords)
            && (wrapper_wb_payload_flat[i*32 + 23 +: 8] == 8'hff)) begin
          ba_wrapper_bad_message = 1'b1;
        end
      end
    end

    wrapper_wb.addr        = wrapper_wb_addr;
    wrapper_wb.nwords      = wrapper_wb_nwords;
    wrapper_wb.kind        = wb_kind_e'(wrapper_wb_kind);
    wrapper_wb.fail        = wrapper_wb_fail;
    wrapper_wb.regularized = wrapper_wb_regularized;
    wrapper_wb.nan_guard   = wrapper_wb_nan_guard;
    for (int i = 0; i < GBP_MAX_WB_SCALARS; i++) begin
      wrapper_wb.payload[i] = ba_wrapper_bad_message
                            ? '0 : wrapper_wb_payload_flat[i*32+:32];
    end
  end

  // These write-stream signals are used by the completion and BA state logic
  // below. Declare them before first use for Design Compiler's parser.
  logic              wse_desc_valid;
  logic              wse_desc_ready;
  logic              wse_word_ready;
  logic [FP32_W-1:0] ba_command_damping;
  logic [15:0]       ba_drop_word_count;
  wire               ba_cache_write_active;
  wire               ba_drop_write_active;

  assign done_q_empty_w     = (done_q_count_r == 2'd0);
  assign done_q_full_w      = (done_q_count_r == 2'(DONE_Q_DEPTH));
  // A completion becomes externally visible only after the write stream has
  // committed its final beat and the notification walker can accept it.
  // Keeping both conditions preserves the original writeback commit point
  // while adding walker backpressure.
  assign done_q_commit_w    = wse_done_valid && wse_completion_write_r;
  assign done_q_pop_w       = !done_q_empty_w
                            && (done_q_committed_count_r != 2'd0)
                            && done_ready_i;
  assign wrapper_done_ready = !done_q_full_w || done_q_pop_w;
  // A dropped BA observation has no core response.  Its completion token is
  // queued when the neutral-message descriptor is accepted, and is released
  // at the same write-stream commit point as ordinary wrapper writeback.
  assign ba_drop_done_push_w = (ba_state_r == BA_DROP_DESC)
                            && ba_drop_write_active
                            && wse_desc_valid && wse_desc_ready && !done_q_full_w;
  assign wrapper_done_push_w = wrapper_completion_desc_fire_w;
  assign done_q_push_w = wrapper_done_push_w || ba_drop_done_push_w;

  // Once all four streams have entered the wrapper, the core bank no longer
  // belongs to the active solve.  Reuse that same bank for one following BA
  // command while the shared arithmetic pipeline finishes the active command.
  assign ba_core_bank_available = (ba_core_state_r == BA_CORE_IDLE)
                                || ((ba_core_state_r == BA_CORE_ACTIVE)
                                    && (ba_emit_stream_r >= 3'd4)
                                    && !ba_core_prefetched_r);
  assign ba_core_bank_load = (ba_state_r == BA_QUEUE)
                           && ba_core_bank_available;

  assign ba_pending_dequeue = ba_pending_valid_r
                           && (ba_state_r == BA_IDLE)
                           && !done_q_full_w
                           && !region_clear_i;
  assign ba_cmd_bypass = cmd_valid_i && cmd_ready_o && cmd_is_ba_factor_i
                       && !ba_pending_valid_r && (ba_state_r == BA_IDLE);
  assign ba_pending_enqueue = cmd_valid_i && cmd_ready_o && cmd_is_ba_factor_i
                            && !ba_cmd_bypass;
  assign ba_cmd_accept = ba_pending_dequeue || ba_cmd_bypass;
  assign ba_reuse_hit = ba_reuse_valid_r
                      && (NODE_ID_W'(ba_launch_cmd.node_id)
                          == (ba_reuse_node_id_r ^ NODE_ID_W'(1)))
                      && (ba_launch_cmd.direction != ba_reuse_direction_r)
                      && (SPM_ADDR_W'(ba_launch_cmd.dst_addr)
                          - (ba_launch_cmd.direction ? SPM_ADDR_W'(27) : '0)
                          == ba_reuse_physical_base_r);
  assign wrapper_cmd_valid = ((ba_core_state_r == BA_CORE_READY)
                           || ((ba_core_state_r == BA_CORE_IDLE)
                               && (ba_state_r == BA_IDLE) && cmd_valid_i
                               && !cmd_is_ba_factor_i && !ba_pending_valid_r))
                          && !done_q_full_w;
  assign wrapper_cmd_omit_belief_residual =
      (ba_core_state_r == BA_CORE_IDLE) && ba_variable_cmd;
  assign cmd_ready_o = !region_clear_i && !done_q_full_w
                     && (cmd_is_ba_factor_i
                         ? (!ba_pending_valid_r || ba_pending_dequeue)
                         : ((ba_state_r == BA_IDLE) && !ba_pending_valid_r
                            && (ba_core_state_r == BA_CORE_IDLE)
                            && wrapper_cmd_ready));

  // Descriptor FIFO: the wrapper issues static descriptors up-front.  In
  // streaming belief mode the control path appends one OST_BELIEF_MSG
  // descriptor per resolved adjacency, preserving FIFO order behind PRIOR.
  logic dispatcher_req_valid;
  logic dispatcher_req_ready;
  logic wrapper_rd_req_dispatch;
  logic [31:0] dispatcher_req_op_id;
  operand_stream_kind_e dispatcher_req_kind;
  logic [SPM_ADDR_W-1:0] dispatcher_req_base_addr;
  logic [15:0] dispatcher_req_nbeats;
  logic operand_asm_valid;
  operand_stream_beat_t operand_asm;

  always_comb begin
    ba_raw_req_valid = (ba_state_r == BA_LOAD) && (ba_raw_desc_idx_r < 3'd4);
    ba_raw_req_op_id = ba_cmd_r.op_id;
    ba_raw_req_kind = OST_BA_RECORD;
    ba_raw_req_base_addr = SPM_ADDR_W'(ba_cmd_r.dst_addr);
    ba_raw_req_nbeats = 16'd5;
    unique case (ba_raw_desc_idx_r)
      3'd0: begin
        ba_raw_req_kind = OST_BA_RECORD;
        ba_raw_req_base_addr = SPM_ADDR_W'(ba_cmd_r.dst_addr)
                             - (ba_cmd_r.direction ? SPM_ADDR_W'(27) : '0);
        ba_raw_req_nbeats = 16'd5;
      end
      3'd1: begin
        ba_raw_req_kind = OST_BA_INTRINSICS;
        ba_raw_req_base_addr = SPM_ADDR_W'(BA_INTRINSICS_BASE_WORD);
        ba_raw_req_nbeats = 16'd1;
      end
      3'd2: begin
        ba_raw_req_kind = OST_BA_OTHER_STATE;
        ba_raw_req_base_addr = SPM_ADDR_W'(ba_cmd_r.operand_desc[2].base_addr);
        ba_raw_req_nbeats = (ba_cmd_r.dim_o == DIM_6) ? 16'd3 : 16'd1;
      end
      3'd3: begin
        ba_raw_req_kind = OST_BA_TARGET_STATE;
        ba_raw_req_base_addr = SPM_ADDR_W'(ba_cmd_r.aux_addr);
        ba_raw_req_nbeats = (ba_cmd_r.dim_i == DIM_6) ? 16'd3 : 16'd1;
      end
      default: begin end
    endcase
  end

  // BA core operands are emitted from the retained frontend bank. The wrapper
  // descriptor handshake advances its local walker without issuing an SPM read.
  assign wrapper_rd_req_dispatch = wrapper_rd_req_valid
                                && (ba_core_state_r != BA_CORE_ACTIVE);
  assign dispatcher_req_valid = ba_raw_req_valid || wrapper_rd_req_dispatch
                             || (stream_messages_active_r && wrapper_belief_msg_phase
                                 && stream_msg_valid_i);
  assign dispatcher_req_op_id = ba_raw_req_valid
                              ? ba_raw_req_op_id
                              : wrapper_rd_req_dispatch
                              ? wrapper_rd_req_op_id
                              : stream_messages_op_id_r;
  assign dispatcher_req_kind = ba_raw_req_valid
                             ? ba_raw_req_kind
                             : wrapper_rd_req_dispatch
                             ? operand_stream_kind_e'(wrapper_rd_req_kind)
                             : OST_BELIEF_MSG;
  assign dispatcher_req_base_addr = ba_raw_req_valid
                                  ? ba_raw_req_base_addr
                                  : wrapper_rd_req_dispatch
                                  ? SPM_ADDR_W'(wrapper_rd_req_base_addr)
                                  : stream_msg_base_i;
  assign dispatcher_req_nbeats = ba_raw_req_valid
                               ? ba_raw_req_nbeats
                               : wrapper_rd_req_dispatch
                               ? wrapper_rd_req_nbeats
                               : stream_msg_nbeats_i;
  assign ba_raw_req_fire = ba_raw_req_valid && dispatcher_req_ready;
  assign wrapper_rd_req_ready = (ba_core_state_r == BA_CORE_ACTIVE)
                              ? wrapper_rd_req_valid
                              : (dispatcher_req_ready && wrapper_rd_req_valid
                                 && !ba_raw_req_valid);
  assign stream_msg_ready_o = stream_messages_active_r
                           && !wrapper_rd_req_valid
                           && !ba_raw_req_valid
                           && wrapper_belief_msg_phase
                           && dispatcher_req_ready;

  operand_stream_dispatcher u_op_dispatcher (
      .clk_i           (clk),
      .rst_n_i         (rst_n),
      .req_valid_i     (dispatcher_req_valid),
      .req_ready_o     (dispatcher_req_ready),
      .req_op_id_i     (dispatcher_req_op_id),
      .req_kind_i      (dispatcher_req_kind),
      .req_base_addr_i (dispatcher_req_base_addr),
      .req_nbeats_i    (dispatcher_req_nbeats),
      .desc_valid_o    (dispatcher_desc_valid),
      .desc_ready_i    (dispatcher_desc_ready),
      .desc_op_id_o    (dispatcher_desc_op_id),
      .desc_kind_o     (dispatcher_desc_kind),
      .desc_base_addr_o(dispatcher_desc_base_addr),
      .desc_nbeats_o   (dispatcher_desc_nbeats)
  );

  // Read request -> operand stream assembler
  operand_stream_assembler u_op_asm (
      .clk_i           (clk),
      .rst_n_i         (rst_n),
      .desc_valid_i    (dispatcher_desc_valid),
      .desc_ready_o    (dispatcher_desc_ready),
      .desc_kind_i     (dispatcher_desc_kind),
      .desc_op_id_i    (dispatcher_desc_op_id),
      .desc_base_addr_i(dispatcher_desc_base_addr),
      .desc_nbeats_i   (dispatcher_desc_nbeats),
      .operand_valid_o (operand_asm_valid),
      .operand_ready_i ((ba_state_r == BA_LOAD) ? 1'b1 : wrapper_operand_ready),
      .operand_o       (operand_asm),
      .spm_rd_valid_o  (spm_rd0_valid_o),
      .spm_rd_ready_i  (spm_rd0_ready_i),
      .spm_rd_addr_o   (spm_rd0_addr_o),
      .spm_rd_data_i   (spm_rd0_data_i)
  );

  // Flatten operand_stream_beat_t from assembler
  always_comb begin
    asm_operand_data_flat = '0;
    for (int i = 0; i < OPERAND_STREAM_WIDTH; i++)
    asm_operand_data_flat[i*32+:32] = operand_asm.data[i];
  end

  always_comb begin : ba_operand_format
    int cursor;
    int target_index;
    int other_index;
    int target_dim;
    int other_dim;
    int target_e;
    int other_e;
    int target_msg_base;
    int other_msg_base;

    ba_static_next = '0;
    ba_factor_o_next = '0;
    ba_belief_o_next = '0;
    ba_old_o_next = '0;
    target_dim = ba_cmd_r.direction ? 3 : 6;
    other_dim = ba_cmd_r.direction ? 6 : 3;
    target_e = ba_cmd_r.direction ? 9 : 27;
    other_e = ba_cmd_r.direction ? 27 : 9;
    target_msg_base = ba_cmd_r.direction ? 27 : 0;
    other_msg_base = ba_cmd_r.direction ? 0 : 27;

    cursor = 0;
    for (int r = 0; r < target_dim; r++) begin
      target_index = ba_cmd_r.direction ? r + 6 : r;
      ba_static_next[cursor] = ba_linearize_eta_flat[target_index*32 +: 32];
      cursor++;
    end
    for (int r = 0; r < target_dim; r++) begin
      for (int c = r; c < target_dim; c++) begin
        target_index = ba_cmd_r.direction ? r + 6 : r;
        other_index = ba_cmd_r.direction ? c + 6 : c;
        ba_static_next[cursor] =
            ba_linearize_lambda_flat[(target_index*9+other_index)*32 +: 32];
        cursor++;
      end
    end
    for (int r = 0; r < target_dim; r++) begin
      for (int c = 0; c < other_dim; c++) begin
        target_index = ba_cmd_r.direction ? r + 6 : r;
        other_index = ba_cmd_r.direction ? c : c + 6;
        ba_static_next[cursor] =
            ba_linearize_lambda_flat[(target_index*9+other_index)*32 +: 32];
        cursor++;
      end
    end
    for (int i = 0; i < target_e; i++) begin
      ba_static_next[cursor+i] = ba_record_r[target_msg_base+i];
    end

    cursor = 0;
    for (int r = 0; r < other_dim; r++) begin
      other_index = ba_cmd_r.direction ? r : r + 6;
      ba_factor_o_next[cursor] = ba_linearize_eta_flat[other_index*32 +: 32];
      cursor++;
    end
    for (int r = 0; r < other_dim; r++) begin
      for (int c = r; c < other_dim; c++) begin
        target_index = ba_cmd_r.direction ? r : r + 6;
        other_index = ba_cmd_r.direction ? c : c + 6;
        ba_factor_o_next[cursor] =
            ba_linearize_lambda_flat[(target_index*9+other_index)*32 +: 32];
        cursor++;
      end
    end
    for (int i = 0; i < other_e; i++) begin
      ba_belief_o_next[i] = ba_other_state_r[i];
      ba_old_o_next[i] = ba_record_r[other_msg_base+i];
    end
  end

  always_comb begin
    ba_emit_valid = (ba_core_state_r == BA_CORE_ACTIVE) && (ba_emit_stream_r < 3'd4);
    ba_emit_ready = wrapper_operand_ready;
    ba_emit_kind = OST_MSG_STATIC;
    ba_emit_nbeats = ba_core_cmd_r.operand_desc[0].nbeats;
    ba_emit_data_flat = '0;
    unique case (ba_emit_stream_r)
      3'd0: begin
        ba_emit_kind = OST_MSG_STATIC;
        ba_emit_nbeats = ba_core_cmd_r.operand_desc[0].nbeats;
        for (int i = 0; i < OPERAND_STREAM_WIDTH; i++) begin
          if ((ba_emit_beat_r * OPERAND_STREAM_WIDTH + i) < 72)
            ba_emit_data_flat[i*32 +: 32] =
                ba_core_static_r[ba_emit_beat_r * OPERAND_STREAM_WIDTH + i];
        end
      end
      3'd1: begin
        ba_emit_kind = OST_CAV_FACTOR_O;
        ba_emit_nbeats = ba_core_cmd_r.operand_desc[1].nbeats;
        for (int i = 0; i < OPERAND_STREAM_WIDTH; i++) begin
          if ((ba_emit_beat_r * OPERAND_STREAM_WIDTH + i) < 27)
            ba_emit_data_flat[i*32 +: 32] =
                ba_core_factor_o_r[ba_emit_beat_r * OPERAND_STREAM_WIDTH + i];
        end
      end
      3'd2: begin
        ba_emit_kind = OST_CAV_BELIEF_O;
        ba_emit_nbeats = ba_core_cmd_r.operand_desc[2].nbeats;
        for (int i = 0; i < OPERAND_STREAM_WIDTH; i++) begin
          if ((ba_emit_beat_r * OPERAND_STREAM_WIDTH + i) < 27)
            ba_emit_data_flat[i*32 +: 32] =
                ba_core_belief_o_r[ba_emit_beat_r * OPERAND_STREAM_WIDTH + i];
        end
      end
      3'd3: begin
        ba_emit_kind = OST_CAV_OLD_TO_O;
        ba_emit_nbeats = ba_core_cmd_r.operand_desc[3].nbeats;
        for (int i = 0; i < OPERAND_STREAM_WIDTH; i++) begin
          if ((ba_emit_beat_r * OPERAND_STREAM_WIDTH + i) < 27)
            ba_emit_data_flat[i*32 +: 32] =
                ba_core_old_o_r[ba_emit_beat_r * OPERAND_STREAM_WIDTH + i];
        end
      end
      default: begin end
    endcase
  end

  always_ff @(posedge clk) begin : ba_frontend_control
    int scalar_index;
    if (!rst_n) begin
      ba_state_r <= BA_IDLE;
      ba_core_state_r <= BA_CORE_IDLE;
      ba_core_prefetched_r <= 1'b0;
      ba_pending_valid_r <= 1'b0;
      ba_raw_desc_idx_r <= '0;
      ba_emit_stream_r <= '0;
      ba_emit_beat_r <= '0;
      ba_cache_word_idx_r <= '0;
      ba_relinearize_r <= 1'b0;
      ba_record_r <= '0;
      ba_intrinsics_r <= '0;
      ba_intrinsics_valid_r <= 1'b0;
      ba_other_state_r <= '0;
      ba_target_state_r <= '0;
      ba_static_r <= '0;
      ba_factor_o_r <= '0;
      ba_belief_o_r <= '0;
      ba_old_o_r <= '0;
      ba_core_static_r <= '0;
      ba_core_factor_o_r <= '0;
      ba_core_belief_o_r <= '0;
      ba_core_old_o_r <= '0;
      ba_reuse_valid_r <= 1'b0;
      ba_reuse_node_id_r <= '0;
      ba_reuse_direction_r <= 1'b0;
      ba_reuse_physical_base_r <= '0;
    end else begin
      if (region_clear_i) begin
        ba_reuse_valid_r <= 1'b0;
        ba_pending_valid_r <= 1'b0;
      end

      if (cmd_valid_i && cmd_ready_o && !cmd_is_ba_factor_i) begin
        ba_reuse_valid_r <= 1'b0;
      end

      if (ba_cmd_accept) begin
        ba_cmd_r <= ba_launch_cmd;
        ba_pending_valid_r <= 1'b0;
        ba_raw_desc_idx_r <= '0;
        ba_relinearize_r <= 1'b0;
        ba_reuse_valid_r <= 1'b0;
        if (ba_reuse_hit) begin
          // The canonical result is direction-independent. Swap the retained
          // target/other snapshots so operand formatting sees the new view.
          ba_other_state_r <= ba_target_state_r;
          ba_target_state_r <= ba_other_state_r;
          ba_state_r <= BA_REUSE_PREP;
        end else begin
          ba_state_r <= BA_LOAD;
        end
      end

      // One BA-only pending entry decouples scheduler acceptance from the
      // nonlinear work bank.  Enqueue follows dequeue so a simultaneous pair
      // starts the older command and retains the newer command without a gap.
      if (ba_pending_enqueue) begin
        ba_pending_cmd_r <= cu_cmd;
        // Raw variable snapshot bases are carried separately from the four
        // standard operand descriptors constructed after relinearization.
        ba_pending_cmd_r.operand_desc[2].base_addr <=
            {{32-SPM_ADDR_W{1'b0}}, cmd_msg_bases_i[0]};
        ba_pending_cmd_r.aux_addr <= {{32-SPM_ADDR_W{1'b0}}, cmd_msg_bases_i[1]};
        ba_pending_valid_r <= 1'b1;
      end

      if (ba_raw_req_fire) begin
        if ((ba_raw_desc_idx_r == 3'd0) && ba_intrinsics_valid_r)
          ba_raw_desc_idx_r <= 3'd2;
        else
          ba_raw_desc_idx_r <= ba_raw_desc_idx_r + 1'b1;
      end

      if ((ba_state_r == BA_LOAD) && operand_asm_valid) begin
        for (int i = 0; i < OPERAND_STREAM_WIDTH; i++) begin
          scalar_index = int'(operand_asm.beat_idx) * OPERAND_STREAM_WIDTH + i;
          unique case (operand_asm.kind)
            OST_BA_RECORD: begin
              if (scalar_index < BA_FACTOR_STATE_WORDS)
                ba_record_r[scalar_index] <= operand_asm.data[i];
            end
            OST_BA_INTRINSICS: begin
              if (scalar_index < BA_GLOBAL_CONFIG_WORDS)
                ba_intrinsics_r[scalar_index] <= operand_asm.data[i];
              if (operand_asm.last)
                ba_intrinsics_valid_r <= 1'b1;
            end
            OST_BA_OTHER_STATE: begin
              if (scalar_index < BA_REMOTE_CAMERA_SNAPSHOT_WORDS)
                ba_other_state_r[scalar_index] <= operand_asm.data[i];
            end
            OST_BA_TARGET_STATE: begin
              if (scalar_index < BA_REMOTE_CAMERA_SNAPSHOT_WORDS)
                ba_target_state_r[scalar_index] <= operand_asm.data[i];
            end
            default: begin end
          endcase
        end
        if ((operand_asm.kind == OST_BA_TARGET_STATE)
            && operand_asm.last) begin
          ba_state_r <= BA_POLICY_START;
        end
      end

      if ((ba_state_r == BA_POLICY_START) && ba_policy_start_ready) begin
        ba_state_r <= BA_POLICY_WAIT;
      end

      if ((ba_state_r == BA_POLICY_WAIT) && ba_policy_result_valid) begin
        // A non-finite displacement is forced through fresh geometry so the
        // existing frontend/core failure guards report the command failure.
        ba_relinearize_r <= ba_policy_relinearize || ba_policy_fail;
        ba_state_r <= BA_RELIN_START;
      end

      if ((ba_state_r == BA_RELIN_START) && ba_linearize_start_ready) begin
        ba_state_r <= BA_RELIN_WAIT;
      end

      if ((ba_state_r == BA_RELIN_WAIT) && ba_linearize_result_valid) begin
        ba_cache_word_idx_r <= '0;
        if (ba_linearize_fail) begin
          // Do not cache invalid geometry: a later execution must retry the
          // projection instead of treating an invalid cache as a valid model.
          ba_state_r <= BA_DROP_DESC;
          ba_reuse_valid_r <= 1'b0;
        end else begin
          ba_static_r <= ba_static_next;
          ba_factor_o_r <= ba_factor_o_next;
          ba_belief_o_r <= ba_belief_o_next;
          ba_old_o_r <= ba_old_o_next;
          ba_cmd_r.damping <= ba_command_damping;
          ba_reuse_valid_r <= 1'b1;
          ba_reuse_node_id_r <= ba_cmd_r.node_id[NODE_ID_W-1:0];
          ba_reuse_direction_r <= ba_cmd_r.direction;
          ba_reuse_physical_base_r <= SPM_ADDR_W'(ba_cmd_r.dst_addr)
                                    - (ba_cmd_r.direction ? SPM_ADDR_W'(27) : '0);
          ba_state_r <= BA_CACHE_DESC;
        end
      end

      if (ba_state_r == BA_REUSE_PREP) begin
        ba_static_r <= ba_static_next;
        ba_factor_o_r <= ba_factor_o_next;
        ba_belief_o_r <= ba_belief_o_next;
        ba_old_o_r <= ba_old_o_next;
        ba_cmd_r.damping <= ba_command_damping;
        ba_state_r <= BA_QUEUE;
      end

      if ((ba_state_r == BA_CACHE_DESC) && ba_cache_write_active
          && wse_desc_valid && wse_desc_ready) begin
        ba_state_r <= BA_CACHE_WORDS;
      end

      if ((ba_state_r == BA_CACHE_WORDS) && wse_word_ready) begin
        if (ba_cache_word_idx_r == (ba_relinearize_r ? 6'd33 : 6'd4)) begin
          ba_state_r <= BA_CACHE_WAIT;
        end else begin
          ba_cache_word_idx_r <= ba_cache_word_idx_r + 1'b1;
        end
      end

      if ((ba_state_r == BA_CACHE_WAIT) && wse_done_valid) begin
        ba_state_r <= BA_QUEUE;
      end

      if ((ba_state_r == BA_DROP_DESC) && ba_drop_write_active
          && wse_desc_valid && wse_desc_ready && !done_q_full_w) begin
        ba_state_r <= BA_DROP_WORDS;
      end

      if ((ba_state_r == BA_DROP_WORDS) && wse_word_ready) begin
        if (ba_cache_word_idx_r + 1'b1 == ba_drop_word_count) begin
          ba_state_r <= BA_DROP_WAIT;
        end else begin
          ba_cache_word_idx_r <= ba_cache_word_idx_r + 1'b1;
        end
      end

      if ((ba_state_r == BA_DROP_WAIT) && wse_done_valid) begin
        ba_state_r <= BA_IDLE;
      end

      // The work bank is released as soon as its operands are copied into the
      // reusable core bank.  After the active command's final operand beat,
      // that bank may hold one prefetched command during the active solve.
      if (ba_core_bank_load) begin
        ba_core_cmd_r <= ba_cmd_r;
        ba_core_static_r <= ba_static_r;
        ba_core_factor_o_r <= ba_factor_o_r;
        ba_core_belief_o_r <= ba_belief_o_r;
        ba_core_old_o_r <= ba_old_o_r;
        ba_state_r <= BA_IDLE;
      end

      if ((ba_core_state_r == BA_CORE_ACTIVE) && wrapper_done_valid && wrapper_done_ready) begin
        // ba_core_bank_load may coincide with completion.  In both that case
        // and the already-prefetched case, retain the bank as the next command.
        ba_core_state_r <= (ba_core_prefetched_r || ba_core_bank_load)
                         ? BA_CORE_READY : BA_CORE_IDLE;
        ba_core_prefetched_r <= 1'b0;
      end else if (ba_core_bank_load) begin
        if (ba_core_state_r == BA_CORE_ACTIVE) begin
          ba_core_prefetched_r <= 1'b1;
        end else begin
          ba_core_state_r <= BA_CORE_READY;
          ba_core_prefetched_r <= 1'b0;
        end
      end else if ((ba_core_state_r == BA_CORE_READY)
                   && wrapper_cmd_valid && wrapper_cmd_ready) begin
        ba_emit_stream_r <= '0;
        ba_emit_beat_r <= '0;
        ba_core_state_r <= BA_CORE_ACTIVE;
      end

      if (ba_emit_valid && ba_emit_ready) begin
        if (ba_emit_beat_r + 1'b1 == ba_emit_nbeats) begin
          ba_emit_stream_r <= ba_emit_stream_r + 1'b1;
          ba_emit_beat_r <= '0;
        end else begin
          ba_emit_beat_r <= ba_emit_beat_r + 1'b1;
        end
      end

    end
  end

  compute_unit_wrapper #(
      .PHYSICAL_FMA_LANES_P(PHYSICAL_FMA_LANES_P)
  ) u_compute_unit_wrapper (
      .clk_i(clk),
      .reset_i(~rst_n),
      .cmd_valid_i(wrapper_cmd_valid),
      .cmd_ready_o(wrapper_cmd_ready),
      .cmd_op_i(wrapper_cu_cmd.op),
      .cmd_factor_type_i(wrapper_cu_cmd.factor_type),
      .cmd_dim_i_i(wrapper_cu_cmd.dim_i),
      .cmd_dim_o_i(wrapper_cu_cmd.dim_o),
      .cmd_direction_i(wrapper_cu_cmd.direction),
      .cmd_ctx_id_i(wrapper_cu_cmd.ctx_id),
      .cmd_op_id_i(wrapper_cu_cmd.op_id),
      .cmd_node_id_i(wrapper_cu_cmd.node_id),
      .cmd_factor_id_i(wrapper_cu_cmd.factor_id),
      .cmd_dst_addr_i(wrapper_cu_cmd.dst_addr),
      .cmd_aux_addr_i(wrapper_cu_cmd.aux_addr),
      .cmd_degree_i(wrapper_cu_cmd.degree),
      .cmd_damping_i(wrapper_cu_cmd.damping),
      .cmd_diag_lambda_i(wrapper_cu_cmd.diag_lambda),
      .cmd_pivot_eps_i(wrapper_cu_cmd.pivot_eps),
      .cmd_regularize_en_i(wrapper_cu_cmd.regularize_en),
      .cmd_omit_belief_residual_i(wrapper_cmd_omit_belief_residual),
      .cmd_operand_desc_valid_i({
        wrapper_cu_cmd.operand_desc[8].valid,
        wrapper_cu_cmd.operand_desc[7].valid,
        wrapper_cu_cmd.operand_desc[6].valid,
        wrapper_cu_cmd.operand_desc[5].valid,
        wrapper_cu_cmd.operand_desc[4].valid,
        wrapper_cu_cmd.operand_desc[3].valid,
        wrapper_cu_cmd.operand_desc[2].valid,
        wrapper_cu_cmd.operand_desc[1].valid,
        wrapper_cu_cmd.operand_desc[0].valid
      }),
      .cmd_operand_desc_kind_i({
        wrapper_cu_cmd.operand_desc[8].kind,
        wrapper_cu_cmd.operand_desc[7].kind,
        wrapper_cu_cmd.operand_desc[6].kind,
        wrapper_cu_cmd.operand_desc[5].kind,
        wrapper_cu_cmd.operand_desc[4].kind,
        wrapper_cu_cmd.operand_desc[3].kind,
        wrapper_cu_cmd.operand_desc[2].kind,
        wrapper_cu_cmd.operand_desc[1].kind,
        wrapper_cu_cmd.operand_desc[0].kind
      }),
      .cmd_operand_desc_base_addr_i({
        wrapper_cu_cmd.operand_desc[8].base_addr,
        wrapper_cu_cmd.operand_desc[7].base_addr,
        wrapper_cu_cmd.operand_desc[6].base_addr,
        wrapper_cu_cmd.operand_desc[5].base_addr,
        wrapper_cu_cmd.operand_desc[4].base_addr,
        wrapper_cu_cmd.operand_desc[3].base_addr,
        wrapper_cu_cmd.operand_desc[2].base_addr,
        wrapper_cu_cmd.operand_desc[1].base_addr,
        wrapper_cu_cmd.operand_desc[0].base_addr
      }),
      .cmd_operand_desc_nbeats_i({
        wrapper_cu_cmd.operand_desc[8].nbeats,
        wrapper_cu_cmd.operand_desc[7].nbeats,
        wrapper_cu_cmd.operand_desc[6].nbeats,
        wrapper_cu_cmd.operand_desc[5].nbeats,
        wrapper_cu_cmd.operand_desc[4].nbeats,
        wrapper_cu_cmd.operand_desc[3].nbeats,
        wrapper_cu_cmd.operand_desc[2].nbeats,
        wrapper_cu_cmd.operand_desc[1].nbeats,
        wrapper_cu_cmd.operand_desc[0].nbeats
      }),

      .rd_req_valid_o    (wrapper_rd_req_valid),
      .rd_req_ready_i    (wrapper_rd_req_ready),
      .rd_req_op_id_o    (wrapper_rd_req_op_id),
      .rd_req_op_o       (wrapper_rd_req_op),
      .rd_req_base_addr_o(wrapper_rd_req_base_addr),
      .rd_req_nbeats_o   (wrapper_rd_req_nbeats),
      .rd_req_kind_o     (wrapper_rd_req_kind),

      .operand_valid_i    ((ba_core_state_r == BA_CORE_ACTIVE) ? ba_emit_valid : operand_asm_valid),
      .operand_ready_o    (wrapper_operand_ready),
      .operand_kind_i     ((ba_core_state_r == BA_CORE_ACTIVE) ? ba_emit_kind : operand_asm.kind),
      .operand_ctx_id_i   ((ba_core_state_r == BA_CORE_ACTIVE) ? ba_core_cmd_r.ctx_id : operand_asm.ctx_id),
      .operand_op_id_i    ((ba_core_state_r == BA_CORE_ACTIVE) ? ba_core_cmd_r.op_id : operand_asm.op_id),
      .operand_beat_idx_i ((ba_core_state_r == BA_CORE_ACTIVE) ? ba_emit_beat_r : operand_asm.beat_idx),
      .operand_last_i     ((ba_core_state_r == BA_CORE_ACTIVE)
                           ? (ba_emit_beat_r + 1'b1 == ba_emit_nbeats)
                           : operand_asm.last),
      .operand_data_flat_i((ba_core_state_r == BA_CORE_ACTIVE) ? ba_emit_data_flat : asm_operand_data_flat),

      .wb_valid_o (wrapper_wb_valid),
      .wb_ready_i (wrapper_wb_ready),
      .wb_addr_o  (wrapper_wb_addr),
      .wb_nwords_o (wrapper_wb_nwords),
      .wb_kind_o   (wrapper_wb_kind),
      .wb_payload_flat_o (wrapper_wb_payload_flat),
      .wb_fail_o   (wrapper_wb_fail),
      .wb_regularized_o (wrapper_wb_regularized),
      .wb_nan_guard_o   (wrapper_wb_nan_guard),

      .done_valid_o          (wrapper_done_valid),
      .done_ready_i          (wrapper_done_ready),
      .done_node_id_o        (wrapper_done_node_id),
      .done_factor_id_o      (),
      .done_op_o             (wrapper_done_op),
      .done_ctx_id_o         (),
      .done_success_o        (),
      .done_fail_o           (),
      .done_regularized_o    (),
      .done_nan_guard_o      (),
      .done_degree_mismatch_o(),
      .done_stream_error_o   (),
      .done_residual_o       (),
      .done_min_pivot_o      (),
      .belief_msg_phase_o    (wrapper_belief_msg_phase),
      .ba_fma_valid_i(ba_shared_fma_req), .ba_fma_ready_o(ba_shared_fma_ready),
      .ba_fma_op_flat_i(ba_shared_fma_op), .ba_fma_a_flat_i(ba_shared_fma_a),
      .ba_fma_b_flat_i(ba_shared_fma_b), .ba_fma_c_flat_i(ba_shared_fma_c),
      .ba_fma_tag_flat_i(ba_shared_fma_req_tag), .ba_fma_valid_o(ba_shared_fma_rsp),
      .ba_fma_z_flat_o(ba_shared_fma_z), .ba_fma_tag_flat_o(ba_shared_fma_rsp_tag),
      .ba_div_valid_i(ba_shared_div_req), .ba_div_ready_o(ba_shared_div_ready),
      .ba_div_sqrt_i(ba_shared_div_sqrt), .ba_div_a_i(ba_shared_div_a),
      .ba_div_b_i(ba_shared_div_b), .ba_div_tag_i(ba_shared_div_req_tag),
      .ba_div_valid_o(ba_shared_div_rsp), .ba_div_z_o(ba_shared_div_z),
      .ba_div_tag_o(ba_shared_div_rsp_tag)
  );

  // Writeback -> write_stream_engine adapter
  logic [SPM_ADDR_W-1:0] wse_desc_base_addr;
  logic [          15:0] wse_desc_word_count;
  logic wse_word_valid;
  logic [FP32_W-1:0] wse_word_data;
  logic wb_wse_desc_valid, wb_wse_desc_ready;
  logic [SPM_ADDR_W-1:0] wb_wse_desc_base_addr;
  logic [15:0] wb_wse_desc_word_count;
  logic wb_wse_word_valid, wb_wse_word_ready;
  logic [FP32_W-1:0] wb_wse_word_data;
  logic [FP32_W-1:0] ba_cache_word_data;
  // Start cache maintenance during core arithmetic when the shared writer is
  // idle.  A core writeback already at either adapter boundary keeps priority;
  // once a cache descriptor is accepted, the transaction remains atomic.
  assign ba_cache_write_active = (ba_state_r == BA_CACHE_WORDS)
                            || (ba_state_r == BA_CACHE_WAIT)
                            || ((ba_state_r == BA_CACHE_DESC)
                                && wse_desc_ready
                                && !wrapper_wb_valid
                                && !wb_wse_desc_valid
                                && !wrapper_completion_pending_r
                                && done_q_empty_w);
  assign ba_drop_write_active = (ba_state_r == BA_DROP_WORDS)
                           || (ba_state_r == BA_DROP_WAIT)
                           || ((ba_state_r == BA_DROP_DESC)
                               && (ba_core_state_r == BA_CORE_IDLE)
                               && done_q_empty_w
                               // A neutral write must not overtake a normal
                               // core write already waiting at either adapter
                               // boundary. Completion tokens are committed in
                               // WSE transaction order.
                               && !wrapper_wb_valid
                               && !wb_wse_desc_valid
                               && !wrapper_completion_pending_r
                               // The completion queue has one write port.
                               // Do not consume a held wrapper completion and
                               // a neutral-drop completion in the same cycle.
                               && !wrapper_done_valid);
  wire [SPM_ADDR_W-1:0] ba_physical_state_base =
      SPM_ADDR_W'(ba_cmd_r.dst_addr)
      - (ba_cmd_r.direction ? SPM_ADDR_W'(27) : '0);

  always_comb begin
    ba_command_damping = ba_cmd_r.direction ? ba_record_r[40]
                                             : ba_record_r[39];
    if (ba_intrinsics_r[6] != '0) begin
      if (ba_relinearize_r) begin
        ba_command_damping = ba_intrinsics_r[7];
      end else if ((ba_record_r[41] + 1'b1) >= BA_NUM_UNDAMPED_ITERS_P) begin
        ba_command_damping = ba_intrinsics_r[6];
      end
    end
  end

  always_comb begin
    ba_cache_word_data = '0;
    unique case (ba_cache_word_idx_r)
      6'd0: ba_cache_word_data = ba_record_r[38];
      // Config word 6 is the target-specific composition of message damping
      // and Region commit_alpha. Zero retains legacy unit-test behavior.
      6'd1: ba_cache_word_data = ba_relinearize_r ? ba_intrinsics_r[7]
                            : ((ba_intrinsics_r[6] != '0)
                               && ((ba_record_r[41] + 1'b1) >= BA_NUM_UNDAMPED_ITERS_P))
                            ? ba_intrinsics_r[6] : ba_record_r[39];
      6'd2: ba_cache_word_data = ba_relinearize_r ? ba_intrinsics_r[7]
                            : ((ba_intrinsics_r[6] != '0)
                               && ((ba_record_r[41] + 1'b1) >= BA_NUM_UNDAMPED_ITERS_P))
                            ? ba_intrinsics_r[6] : ba_record_r[40];
      6'd3: ba_cache_word_data = ba_relinearize_r ? '0 : ba_record_r[41] + 1'b1;
      6'd4: ba_cache_word_data = ba_record_r[42] + 1'b1;
      6'd5, 6'd6, 6'd7, 6'd8, 6'd9, 6'd10, 6'd11, 6'd12, 6'd13:
        ba_cache_word_data = ba_current_state_flat[(ba_cache_word_idx_r-5)*32 +: 32];
      6'd14, 6'd15:
        ba_cache_word_data = ba_linearize_prediction_flat[(ba_cache_word_idx_r-14)*32 +: 32];
      default: begin
        if (ba_cache_word_idx_r <= 6'd33)
          ba_cache_word_data = ba_linearize_jacobian_flat[(ba_cache_word_idx_r-16)*32 +: 32];
      end
    endcase
  end

  assign ba_drop_word_count = ba_cmd_r.direction ? 16'd9 : 16'd27;

  assign wse_desc_valid = ba_cache_write_active
                        ? (ba_state_r == BA_CACHE_DESC)
                        : ba_drop_write_active
                        ? ((ba_state_r == BA_DROP_DESC) && !done_q_full_w)
                        : wb_wse_desc_valid;
  assign wse_desc_base_addr = ba_cache_write_active
                            ? ba_physical_state_base + SPM_ADDR_W'(38)
                            : ba_drop_write_active ? ba_cmd_r.dst_addr
                            : wb_wse_desc_base_addr;
  assign wse_desc_word_count = ba_cache_write_active
                             ? (ba_relinearize_r ? 16'd34 : 16'd5)
                             : ba_drop_write_active ? ba_drop_word_count
                             : wb_wse_desc_word_count;
  assign wse_word_valid = ba_cache_write_active
                        ? (ba_state_r == BA_CACHE_WORDS)
                        : ba_drop_write_active ? (ba_state_r == BA_DROP_WORDS)
                        : wb_wse_word_valid;
  assign wse_word_data = ba_cache_write_active ? ba_cache_word_data
                       : ba_drop_write_active ? '0 : wb_wse_word_data;
  assign wb_wse_desc_ready = (ba_cache_write_active || ba_drop_write_active)
                           ? 1'b0
                           : (wrapper_completion_pending_r && !done_q_full_w
                              && wse_desc_ready);
  assign wrapper_completion_desc_fire_w = wb_wse_desc_valid
                                         && wb_wse_desc_ready;
  assign wb_wse_word_ready = (ba_cache_write_active || ba_drop_write_active)
                           ? 1'b0 : wse_word_ready;

  wb_to_wse_adapter u_wb_adapter (
      .clk_i            (clk),
      .rst_n_i          (rst_n),
      .wb_valid_i       (wrapper_wb_valid),
      .wb_ready_o       (wrapper_wb_ready),
      .wb_i             (wrapper_wb),
      .desc_valid_o     (wb_wse_desc_valid),
      .desc_ready_i     (wb_wse_desc_ready),
      .desc_base_addr_o (wb_wse_desc_base_addr),
      .desc_word_count_o(wb_wse_desc_word_count),
      .word_valid_o     (wb_wse_word_valid),
      .word_ready_i     (wb_wse_word_ready),
      .word_data_o      (wb_wse_word_data)
  );

  write_stream_engine u_wse (
      .clk_i            (clk),
      .rst_n_i          (rst_n),
      .desc_valid_i     (wse_desc_valid),
      .desc_ready_o     (wse_desc_ready),
      .desc_base_addr_i (wse_desc_base_addr),
      .desc_word_count_i(wse_desc_word_count),
      .word_valid_i     (wse_word_valid),
      .word_ready_o     (wse_word_ready),
      .word_data_i      (wse_word_data),
      .spm_wr_valid_o,
      .spm_wr_ready_i,
      .spm_wr_addr_o,
      .spm_wr_data_o,
      .spm_wr_wstrb_o,
      .done_valid_o(wse_done_valid)
  );

  // Report completion only after the write stream engine has committed the
  // last SPM beat.  This makes sys_done a writeback commit point, so C++ tests
  // can safely read SPM immediately after observing done.
  always_ff @(posedge clk) begin
    if (!rst_n) begin
      done_q_head_r  <= '0;
      done_q_tail_r  <= '0;
      done_q_count_r <= '0;
      done_q_committed_count_r <= '0;
      wse_completion_write_r <= 1'b0;
      wrapper_completion_pending_r <= 1'b0;
      wrapper_completion_node_id_r <= '0;
      wrapper_completion_is_factor_r <= 1'b0;
      for (int i = 0; i < DONE_Q_DEPTH; i++) begin
        done_q_node_id_r[i]   <= '0;
        done_q_is_factor_r[i] <= 1'b0;
      end
      stream_messages_active_r <= 1'b0;
      stream_messages_op_id_r <= '0;
    end else begin
      if (wrapper_wb_valid && wrapper_wb_ready) begin
        wrapper_completion_pending_r <= 1'b1;
        wrapper_completion_node_id_r <= NODE_ID_W'(wrapper_done_node_id);
        wrapper_completion_is_factor_r
            <= (gbp_op_e'(wrapper_done_op) == OP_MSG_F2V);
      end
      if (wrapper_completion_desc_fire_w) begin
        wrapper_completion_pending_r <= 1'b0;
      end
      if (wse_desc_valid && wse_desc_ready) begin
        // Classify the accepted WSE transaction once. The BA frontend may
        // advance to another command before this write finishes, so its live
        // state cannot identify the owner at wse_done_valid time.
        wse_completion_write_r <= !ba_cache_write_active;
      end
      if (wrapper_cmd_valid && wrapper_cmd_ready) begin
        stream_messages_active_r <= (ba_core_state_r == BA_CORE_IDLE)
                                  && (ba_state_r == BA_IDLE)
                                  && cmd_stream_messages_i && !cmd_is_factor_i;
        if ((ba_core_state_r == BA_CORE_IDLE) && (ba_state_r == BA_IDLE)
            && cmd_stream_messages_i && !cmd_is_factor_i) begin
          stream_messages_op_id_r <= cu_cmd.op_id;
        end
      end
      if (wrapper_done_valid && wrapper_done_ready) begin
        stream_messages_active_r <= 1'b0;
      end
      if (done_q_push_w) begin
        done_q_node_id_r[done_q_tail_r] <= ba_drop_done_push_w
                                           ? ba_cmd_r.node_id
                                           : wrapper_completion_node_id_r;
        done_q_is_factor_r[done_q_tail_r] <= ba_drop_done_push_w
                                           ? 1'b1
                                           : wrapper_completion_is_factor_r;
      end

      unique case ({done_q_push_w, done_q_pop_w})
        2'b10: begin
          done_q_tail_r  <= done_q_tail_r + DONE_Q_IDX_W'(1);
          done_q_count_r <= done_q_count_r + 2'd1;
        end
        2'b01: begin
          done_q_head_r  <= done_q_head_r + DONE_Q_IDX_W'(1);
          done_q_count_r <= done_q_count_r - 2'd1;
        end
        2'b11: begin
          done_q_tail_r <= done_q_tail_r + DONE_Q_IDX_W'(1);
          done_q_head_r <= done_q_head_r + DONE_Q_IDX_W'(1);
        end
        default: begin
        end
      endcase

      unique case ({done_q_commit_w, done_q_pop_w})
        2'b10: done_q_committed_count_r <= done_q_committed_count_r + 2'd1;
        2'b01: done_q_committed_count_r <= done_q_committed_count_r - 2'd1;
        default: begin
        end
      endcase
    end
  end

  // Done -> legacy completion
  assign done_valid_o       = !done_q_empty_w && (done_q_committed_count_r != 2'd0);
  assign done_node_id_o     = done_q_node_id_r[done_q_head_r];
  assign done_is_factor_o   = done_q_is_factor_r[done_q_head_r];
  assign batch_done_o       = done_valid_o;
  assign idle_o             = (ba_state_r == BA_IDLE)
                            && (ba_core_state_r == BA_CORE_IDLE)
                            && !ba_pending_valid_r
                            && wrapper_cmd_ready && done_q_empty_w
                            && !spm_rd0_valid_o && !spm_wr_valid_o;

  // Unused legacy / V0 ports
  assign spm_rd1_valid_o    = 1'b0;
  assign spm_rd1_addr_o     = '0;
  // The current descriptor-driven compute path reads message operands from SPM.
  // Drain the neighbor-state stream so the control pipeline can finish metadata
  // scanning for local adjacencies.
  assign ns_ready_o         = 1'b1;

endmodule
