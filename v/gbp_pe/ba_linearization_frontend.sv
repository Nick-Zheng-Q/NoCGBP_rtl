// Complete registered BA linearization transaction through canonical blocks.
module ba_linearization_frontend
  import gbp_op_pkg::*;
#(parameter bit EXTERNAL_ARITH_P = 1'b0)
(
    input logic clk_i, input logic reset_i
    , input logic start_valid_i, output logic start_ready_o
    , input logic start_use_cache_i
    , input logic [9*32-1:0] start_state_flat_i
    , input logic [4*32-1:0] start_intrinsics_flat_i
    , input logic [2*32-1:0] start_measurement_flat_i
    , input logic [2*32-1:0] start_cached_prediction_flat_i
    , input logic [2*9*32-1:0] start_cached_jacobian_flat_i
    , input fp32_t start_base_variance_i, input fp32_t start_threshold_i
    , output logic result_valid_o, input logic result_ready_i
    , output logic [2*32-1:0] result_prediction_flat_o
    , output logic [2*32-1:0] result_residual_flat_o
    , output logic [2*9*32-1:0] result_jacobian_flat_o
    , output fp32_t result_variance_o, output logic result_robust_o
    , output logic [9*32-1:0] result_eta_flat_o
    , output logic [9*9*32-1:0] result_lambda_flat_o
    , output logic result_fail_o
    , output logic [11:0] ext_fma_valid_o, input logic [11:0] ext_fma_ready_i
    , output logic [12*3-1:0] ext_fma_op_flat_o
    , output logic [12*32-1:0] ext_fma_a_flat_o
    , output logic [12*32-1:0] ext_fma_b_flat_o
    , output logic [12*32-1:0] ext_fma_c_flat_o
    , output logic [12*8-1:0] ext_fma_tag_flat_o
    , input logic [11:0] ext_fma_valid_i
    , input logic [12*32-1:0] ext_fma_z_flat_i
    , input logic [12*8-1:0] ext_fma_tag_flat_i
    , output logic ext_div_valid_o, input logic ext_div_ready_i
    , output logic ext_div_sqrt_o, output fp32_t ext_div_a_o, output fp32_t ext_div_b_o
    , output logic [7:0] ext_div_tag_o
    , input logic ext_div_valid_i, input fp32_t ext_div_z_i, input logic [7:0] ext_div_tag_i
);
  localparam fp32_t FP_ZERO = 32'h00000000;
  localparam fp32_t FP_ONE = 32'h3f800000;
  typedef enum logic [3:0] {
    ST_IDLE, ST_GEOM_START, ST_GEOM_WAIT,
    ST_RESID0_ISSUE, ST_RESID0_WAIT, ST_RESID1_ISSUE, ST_RESID1_WAIT,
    ST_AUX_START, ST_AUX_WAIT, ST_DONE
  } state_e;
  state_e state_r;
  fp32_t state_rv [0:8], intrinsics_r [0:3], measurement_r [0:1], prediction_r [0:1], residual_r [0:1];
  fp32_t jacobian_r [0:1][0:8], variance_r, base_variance_r, threshold_r;
  logic robust_r, fail_r, got_jacobian_r;
  logic huber_started_r, canonical_started_r;
  logic jacobian_start_valid, jacobian_start_ready, jacobian_result_valid, jacobian_result_ready, jacobian_fail;
  logic huber_start_valid, huber_start_ready, huber_result_valid, huber_result_ready, huber_fail, huber_robust;
  logic canonical_start_valid, canonical_start_ready, canonical_result_valid, canonical_result_ready, canonical_fail;
  logic [2*32-1:0] projection_flat, huber_residual_flat;
  logic [9*32-1:0] state_flat;
  logic [4*32-1:0] intrinsics_flat;
  logic [2*9*32-1:0] jacobian_flat, jacobian_latched_flat;
  logic [9*32-1:0] canonical_eta_flat;
  logic [9*9*32-1:0] canonical_lambda_flat;
  fp32_t huber_variance, canonical_variance;
  logic fma_v_i, fma_v_o;
  logic fma_ready;
  fp32_t fma_a_i, fma_b_i, fma_c_i, fma_z_o;
  logic [11:0] jac_fma_req, jac_fma_ready, jac_fma_rsp;
  logic [12*3-1:0] jac_fma_op;
  logic [12*32-1:0] jac_fma_a, jac_fma_b, jac_fma_c, jac_fma_z;
  logic [12*4-1:0] jac_fma_req_tag, jac_fma_rsp_tag;
  logic jac_div_req, jac_div_ready, jac_div_sqrt, jac_div_rsp;
  fp32_t jac_div_a, jac_div_b, jac_div_z;
  logic [2:0] hub_fma_req, hub_fma_ready, hub_fma_rsp;
  logic [3*3-1:0] hub_fma_op;
  logic [3*32-1:0] hub_fma_a, hub_fma_b, hub_fma_c, hub_fma_z;
  logic [3*2-1:0] hub_fma_req_tag, hub_fma_rsp_tag;
  logic hub_div_req, hub_div_ready, hub_div_sqrt, hub_div_rsp;
  fp32_t hub_div_a, hub_div_b, hub_div_z;
  logic [11:0] can_fma_req, can_fma_ready, can_fma_rsp;
  logic [12*3-1:0] can_fma_op;
  logic [12*32-1:0] can_fma_a, can_fma_b, can_fma_c, can_fma_z;
  logic [12*4-1:0] can_fma_req_tag, can_fma_rsp_tag;
  logic can_div_req, can_div_ready, can_div_rsp;
  fp32_t can_div_a, can_div_b, can_div_z;
  logic can_variance_ready, can_variance_valid;

  ba_reprojection_jacobian u_jacobian (
      .clk_i(clk_i), .reset_i(reset_i), .start_valid_i(jacobian_start_valid), .start_ready_o(jacobian_start_ready),
      .start_state_flat_i(state_flat), .start_intrinsics_flat_i(intrinsics_flat),
      .result_valid_o(jacobian_result_valid), .result_ready_i(jacobian_result_ready),
      .result_prediction_flat_o(projection_flat),
      .result_jacobian_flat_o(jacobian_flat), .result_fail_o(jacobian_fail),
      .ext_fma_valid_o(jac_fma_req), .ext_fma_ready_i(jac_fma_ready),
      .ext_fma_op_flat_o(jac_fma_op), .ext_fma_a_flat_o(jac_fma_a),
      .ext_fma_b_flat_o(jac_fma_b), .ext_fma_c_flat_o(jac_fma_c),
      .ext_fma_tag_flat_o(jac_fma_req_tag),
      .ext_fma_valid_i(jac_fma_rsp), .ext_fma_z_flat_i(jac_fma_z),
      .ext_fma_tag_flat_i(jac_fma_rsp_tag),
      .ext_div_valid_o(jac_div_req), .ext_div_ready_i(jac_div_ready),
      .ext_div_sqrt_o(jac_div_sqrt), .ext_div_a_o(jac_div_a),
      .ext_div_b_o(jac_div_b), .ext_div_valid_i(jac_div_rsp),
      .ext_div_z_i(jac_div_z)
  );
  ba_huber_variance_shared u_huber (
      .clk_i(clk_i), .reset_i(reset_i), .start_valid_i(huber_start_valid), .start_ready_o(huber_start_ready),
      .start_residual_flat_i(huber_residual_flat), .start_base_variance_i(base_variance_r), .start_threshold_i(threshold_r),
      .result_valid_o(huber_result_valid), .result_ready_i(huber_result_ready), .result_variance_o(huber_variance),
      .result_robust_o(huber_robust), .result_fail_o(huber_fail),
      .ext_fma_valid_o(hub_fma_req), .ext_fma_ready_i(hub_fma_ready),
      .ext_fma_op_flat_o(hub_fma_op), .ext_fma_a_flat_o(hub_fma_a),
      .ext_fma_b_flat_o(hub_fma_b), .ext_fma_c_flat_o(hub_fma_c),
      .ext_fma_tag_flat_o(hub_fma_req_tag),
      .ext_fma_valid_i(hub_fma_rsp), .ext_fma_z_flat_i(hub_fma_z),
      .ext_fma_tag_flat_i(hub_fma_rsp_tag),
      .ext_div_valid_o(hub_div_req), .ext_div_ready_i(hub_div_ready),
      .ext_div_sqrt_o(hub_div_sqrt), .ext_div_a_o(hub_div_a),
      .ext_div_b_o(hub_div_b), .ext_div_valid_i(hub_div_rsp),
      .ext_div_z_i(hub_div_z)
  );
  ba_canonical_builder #(.EXTERNAL_ARITH_P(EXTERNAL_ARITH_P)) u_canonical (
      .clk_i(clk_i), .reset_i(reset_i), .start_valid_i(canonical_start_valid), .start_ready_o(canonical_start_ready),
      .start_jacobian_flat_i(jacobian_latched_flat), .start_state_flat_i(state_flat), .start_residual_flat_i(huber_residual_flat),
      .start_variance_i(canonical_variance), .start_defer_variance_i(1'b1),
      .variance_valid_i(can_variance_valid), .variance_ready_o(can_variance_ready),
      .variance_i(huber_variance),
      .result_valid_o(canonical_result_valid), .result_ready_i(canonical_result_ready),
      .result_eta_flat_o(canonical_eta_flat), .result_lambda_flat_o(canonical_lambda_flat), .result_fail_o(canonical_fail),
      .ext_fma_valid_o(can_fma_req), .ext_fma_ready_i(can_fma_ready),
      .ext_fma_op_flat_o(can_fma_op), .ext_fma_a_flat_o(can_fma_a),
      .ext_fma_b_flat_o(can_fma_b), .ext_fma_c_flat_o(can_fma_c),
      .ext_fma_tag_flat_o(can_fma_req_tag), .ext_fma_valid_i(can_fma_rsp),
      .ext_fma_z_flat_i(can_fma_z), .ext_fma_tag_flat_i(can_fma_rsp_tag),
      .ext_div_valid_o(can_div_req), .ext_div_ready_i(can_div_ready),
      .ext_div_a_o(can_div_a), .ext_div_b_o(can_div_b),
      .ext_div_valid_i(can_div_rsp), .ext_div_z_i(can_div_z)
  );

  localparam logic [3:0] CLIENT_JAC = 4'h1;
  localparam logic [3:0] CLIENT_HUB = 4'h2;
  localparam logic [3:0] CLIENT_RES = 4'h3;
  localparam logic [3:0] CLIENT_CAN = 4'h4;

  generate
    if (EXTERNAL_ARITH_P) begin : gen_external_arith
      always_comb begin
        int free_slot;
        ext_fma_valid_o = '0;
        ext_fma_op_flat_o = '0;
        ext_fma_a_flat_o = '0;
        ext_fma_b_flat_o = '0;
        ext_fma_c_flat_o = '0;
        ext_fma_tag_flat_o = '0;
        jac_fma_ready = '0;
        hub_fma_ready = '0;
        fma_ready = 1'b0;
        can_fma_ready = '0;
        free_slot = -1;

        if (|jac_fma_req) begin
          ext_fma_valid_o = jac_fma_req;
          ext_fma_op_flat_o = jac_fma_op;
          ext_fma_a_flat_o = jac_fma_a;
          ext_fma_b_flat_o = jac_fma_b;
          ext_fma_c_flat_o = jac_fma_c;
          jac_fma_ready = ext_fma_ready_i;
          for (int slot = 0; slot < 12; slot++)
            ext_fma_tag_flat_o[slot*8 +: 8] = {
              CLIENT_JAC, jac_fma_req_tag[slot*4 +: 4]
            };
        end else begin
          ext_fma_valid_o = can_fma_req;
          ext_fma_op_flat_o = can_fma_op;
          ext_fma_a_flat_o = can_fma_a;
          ext_fma_b_flat_o = can_fma_b;
          ext_fma_c_flat_o = can_fma_c;
          can_fma_ready = ext_fma_ready_i;
          for (int slot = 0; slot < 12; slot++)
            ext_fma_tag_flat_o[slot*8 +: 8] = {
              CLIENT_CAN, can_fma_req_tag[slot*4 +: 4]
            };
          for (int hub_slot = 0; hub_slot < 3; hub_slot++) begin
            if (hub_fma_req[hub_slot] && !can_fma_req[hub_slot + 9]) begin
              ext_fma_valid_o[hub_slot + 9] = 1'b1;
              ext_fma_op_flat_o[(hub_slot + 9)*3 +: 3] = hub_fma_op[hub_slot*3 +: 3];
              ext_fma_a_flat_o[(hub_slot + 9)*32 +: 32] = hub_fma_a[hub_slot*32 +: 32];
              ext_fma_b_flat_o[(hub_slot + 9)*32 +: 32] = hub_fma_b[hub_slot*32 +: 32];
              ext_fma_c_flat_o[(hub_slot + 9)*32 +: 32] = hub_fma_c[hub_slot*32 +: 32];
              ext_fma_tag_flat_o[(hub_slot + 9)*8 +: 8] = {
                CLIENT_HUB, 2'b00, hub_fma_req_tag[hub_slot*2 +: 2]
              };
              hub_fma_ready[hub_slot] = ext_fma_ready_i[hub_slot + 9];
            end
          end
          for (int slot = 0; slot < 12; slot++)
            if ((free_slot < 0) && !ext_fma_valid_o[slot]) free_slot = slot;
          if (!(|hub_fma_req) && fma_v_i && (free_slot >= 0)) begin
            ext_fma_valid_o[free_slot] = 1'b1;
            ext_fma_op_flat_o[free_slot*3 +: 3] = 3'b010;
            ext_fma_a_flat_o[free_slot*32 +: 32] = fma_a_i;
            ext_fma_b_flat_o[free_slot*32 +: 32] = fma_b_i;
            ext_fma_c_flat_o[free_slot*32 +: 32] = fma_c_i;
            ext_fma_tag_flat_o[free_slot*8 +: 8] = {CLIENT_RES, 4'h0};
            fma_ready = ext_fma_ready_i[free_slot];
          end
        end

        jac_fma_rsp = '0;
        jac_fma_z = ext_fma_z_flat_i;
        jac_fma_rsp_tag = '0;
        hub_fma_rsp = '0;
        hub_fma_z = '0;
        hub_fma_rsp_tag = '0;
        fma_v_o = 1'b0;
        fma_z_o = FP_ZERO;
        can_fma_rsp = '0;
        can_fma_z = ext_fma_z_flat_i;
        can_fma_rsp_tag = '0;
        begin
          int hub_response_slot;
          hub_response_slot = 0;
        for (int lane = 0; lane < 12; lane++) begin
          case (ext_fma_tag_flat_i[lane*8 + 4 +: 4])
            CLIENT_JAC: begin
              jac_fma_rsp[lane] = ext_fma_valid_i[lane];
              jac_fma_rsp_tag[lane*4 +: 4] = ext_fma_tag_flat_i[lane*8 +: 4];
            end
            CLIENT_HUB: begin
              if (ext_fma_valid_i[lane] && (hub_response_slot < 3)) begin
                hub_fma_rsp[hub_response_slot] = 1'b1;
                hub_fma_z[hub_response_slot*32 +: 32] = ext_fma_z_flat_i[lane*32 +: 32];
                hub_fma_rsp_tag[hub_response_slot*2 +: 2] = ext_fma_tag_flat_i[lane*8 +: 2];
                hub_response_slot++;
              end
            end
            CLIENT_RES: begin
              fma_v_o |= ext_fma_valid_i[lane];
              if (ext_fma_valid_i[lane]) fma_z_o = ext_fma_z_flat_i[lane*32 +: 32];
            end
            CLIENT_CAN: begin
              can_fma_rsp[lane] = ext_fma_valid_i[lane];
              can_fma_rsp_tag[lane*4 +: 4] = ext_fma_tag_flat_i[lane*8 +: 4];
            end
            default: begin end
          endcase
        end
        end

        ext_div_valid_o = 1'b0;
        ext_div_sqrt_o = 1'b0;
        ext_div_a_o = FP_ZERO;
        ext_div_b_o = FP_ONE;
        ext_div_tag_o = '0;
        jac_div_ready = 1'b0;
        hub_div_ready = 1'b0;
        can_div_ready = 1'b0;
        if (jac_div_req) begin
          ext_div_valid_o = 1'b1;
          ext_div_sqrt_o = jac_div_sqrt;
          ext_div_a_o = jac_div_a;
          ext_div_b_o = jac_div_b;
          ext_div_tag_o = {CLIENT_JAC, 4'h0};
          jac_div_ready = ext_div_ready_i;
        end else if (hub_div_req) begin
          ext_div_valid_o = 1'b1;
          ext_div_sqrt_o = hub_div_sqrt;
          ext_div_a_o = hub_div_a;
          ext_div_b_o = hub_div_b;
          ext_div_tag_o = {CLIENT_HUB, 4'h0};
          hub_div_ready = ext_div_ready_i;
        end else if (can_div_req) begin
          ext_div_valid_o = 1'b1;
          ext_div_a_o = can_div_a;
          ext_div_b_o = can_div_b;
          ext_div_tag_o = {CLIENT_CAN, 4'h0};
          can_div_ready = ext_div_ready_i;
        end
        jac_div_rsp = ext_div_valid_i && (ext_div_tag_i[7:4] == CLIENT_JAC);
        jac_div_z = ext_div_z_i;
        hub_div_rsp = ext_div_valid_i && (ext_div_tag_i[7:4] == CLIENT_HUB);
        hub_div_z = ext_div_z_i;
        can_div_rsp = ext_div_valid_i && (ext_div_tag_i[7:4] == CLIENT_CAN);
        can_div_z = ext_div_z_i;
      end
    end else begin : gen_local_arith
      assign fma_ready = 1'b1;
      fp32_fma_pipe u_fma (
          .clk_i(clk_i), .reset_i(reset_i), .v_i(fma_v_i), .op_i(3'b010),
          .a_i(fma_a_i), .b_i(fma_b_i), .c_i(fma_c_i), .ready_and_o(),
          .v_o(fma_v_o), .z_o(fma_z_o)
      );
      assign jac_fma_ready = '0;
      assign jac_fma_rsp = '0;
      assign jac_fma_z = '0;
      assign jac_fma_rsp_tag = '0;
      assign jac_div_ready = 1'b0;
      assign jac_div_rsp = 1'b0;
      assign jac_div_z = FP_ZERO;
      assign hub_fma_ready = '0;
      assign hub_fma_rsp = '0;
      assign hub_fma_z = '0;
      assign hub_fma_rsp_tag = '0;
      assign hub_div_ready = 1'b0;
      assign hub_div_rsp = 1'b0;
      assign hub_div_z = FP_ZERO;
      assign can_fma_ready = '0;
      assign can_fma_rsp = '0;
      assign can_fma_z = '0;
      assign can_fma_rsp_tag = '0;
      assign can_div_ready = 1'b0;
      assign can_div_rsp = 1'b0;
      assign can_div_z = FP_ZERO;
      assign ext_fma_valid_o = '0;
      assign ext_fma_op_flat_o = '0;
      assign ext_fma_a_flat_o = '0;
      assign ext_fma_b_flat_o = '0;
      assign ext_fma_c_flat_o = '0;
      assign ext_fma_tag_flat_o = '0;
      assign ext_div_valid_o = 1'b0;
      assign ext_div_sqrt_o = 1'b0;
      assign ext_div_a_o = FP_ZERO;
      assign ext_div_b_o = FP_ONE;
      assign ext_div_tag_o = '0;
    end
  endgenerate

  assign start_ready_o = (state_r == ST_IDLE);
  assign result_valid_o = (state_r == ST_DONE);
  assign result_prediction_flat_o = {prediction_r[1], prediction_r[0]};
  assign result_residual_flat_o = {residual_r[1], residual_r[0]};
  always_comb begin
    result_jacobian_flat_o = '0;
    for (int r=0;r<2;r++) for (int c=0;c<9;c++)
      result_jacobian_flat_o[(r*9+c)*32 +: 32] = jacobian_r[r][c];
  end
  assign result_variance_o = variance_r;
  assign result_robust_o = robust_r;
  assign result_eta_flat_o = canonical_eta_flat;
  assign result_lambda_flat_o = canonical_lambda_flat;
  assign result_fail_o = fail_r;
  assign jacobian_start_valid = (state_r == ST_GEOM_START);
  assign jacobian_result_ready = (state_r == ST_GEOM_WAIT) && !got_jacobian_r;
  assign huber_start_valid = (state_r == ST_AUX_START) && !huber_started_r;
  assign canonical_start_valid = (state_r == ST_AUX_START) && !canonical_started_r;
  assign huber_result_ready = (state_r == ST_AUX_WAIT) && can_variance_ready;
  assign can_variance_valid = (state_r == ST_AUX_WAIT)
                           && huber_result_valid && !huber_fail;
  assign canonical_result_ready = (state_r == ST_AUX_WAIT);
  assign huber_residual_flat = {residual_r[1], residual_r[0]};
  assign canonical_variance = variance_r;
  always_comb begin
    for (int i=0; i<9; i++) state_flat[i*32 +: 32] = state_rv[i];
    for (int i=0; i<4; i++) intrinsics_flat[i*32 +: 32] = intrinsics_r[i];
    for (int r=0; r<2; r++) for (int c=0; c<9; c++)
      jacobian_latched_flat[(r*9+c)*32 +: 32] = jacobian_r[r][c];
    fma_v_i = 1'b0; fma_a_i = FP_ONE; fma_b_i = FP_ZERO; fma_c_i = FP_ZERO;
    if (state_r == ST_RESID0_ISSUE) begin fma_v_i = 1'b1; fma_b_i = prediction_r[0]; fma_c_i = measurement_r[0]; end
    if (state_r == ST_RESID1_ISSUE) begin fma_v_i = 1'b1; fma_b_i = prediction_r[1]; fma_c_i = measurement_r[1]; end
  end

  always_ff @(posedge clk_i) begin
    if (reset_i) begin
      state_r <= ST_IDLE; variance_r <= FP_ZERO; base_variance_r <= FP_ZERO; threshold_r <= FP_ZERO; robust_r <= 1'b0; fail_r <= 1'b0; got_jacobian_r <= 1'b0;
      huber_started_r <= 1'b0; canonical_started_r <= 1'b0;
      for (int i=0;i<9;i++) state_rv[i] <= FP_ZERO;
      for (int i=0;i<4;i++) intrinsics_r[i] <= FP_ZERO;
      for (int i=0;i<2;i++) begin measurement_r[i] <= FP_ZERO; prediction_r[i] <= FP_ZERO; residual_r[i] <= FP_ZERO; end
      for (int r=0;r<2;r++) for(int c=0;c<9;c++) jacobian_r[r][c] <= FP_ZERO;
    end else begin
      unique case (state_r)
        ST_IDLE: if (start_valid_i && start_ready_o) begin
          for (int i=0;i<9;i++) state_rv[i] <= start_state_flat_i[i*32 +: 32];
          for (int i=0;i<4;i++) intrinsics_r[i] <= start_intrinsics_flat_i[i*32 +: 32];
          for (int i=0;i<2;i++) measurement_r[i] <= start_measurement_flat_i[i*32 +: 32];
          base_variance_r <= start_base_variance_i; threshold_r <= start_threshold_i;
          got_jacobian_r <= 1'b0; variance_r <= FP_ZERO; robust_r <= 1'b0; fail_r <= 1'b0;
          huber_started_r <= 1'b0; canonical_started_r <= 1'b0;
          state_r <= ST_GEOM_START;
          if (start_use_cache_i) begin
            for (int i=0; i<2; i++)
              prediction_r[i] <= start_cached_prediction_flat_i[i*32 +: 32];
            for (int r=0; r<2; r++) for (int c=0; c<9; c++)
              jacobian_r[r][c] <= start_cached_jacobian_flat_i[(r*9+c)*32 +: 32];
            state_r <= ST_RESID0_ISSUE;
          end
        end
        ST_GEOM_START: if (jacobian_start_ready) state_r <= ST_GEOM_WAIT;
        ST_GEOM_WAIT: begin
          if (jacobian_result_valid && jacobian_result_ready) begin for (int r=0;r<2;r++) for(int c=0;c<9;c++) jacobian_r[r][c] <= jacobian_flat[(r*9+c)*32 +: 32]; got_jacobian_r <= 1'b1; if (jacobian_fail) fail_r <= 1'b1; end
          if (jacobian_result_valid && jacobian_result_ready) begin
            prediction_r[0] <= projection_flat[0 +: 32];
            prediction_r[1] <= projection_flat[32 +: 32];
            if (jacobian_fail) state_r <= ST_DONE; else state_r <= ST_RESID0_ISSUE;
          end
        end
        ST_RESID0_ISSUE: if (fma_ready) state_r <= ST_RESID0_WAIT;
        ST_RESID0_WAIT: if (fma_v_o) begin residual_r[0] <= fma_z_o; state_r <= ST_RESID1_ISSUE; end
        ST_RESID1_ISSUE: if (fma_ready) state_r <= ST_RESID1_WAIT;
        ST_RESID1_WAIT: if (fma_v_o) begin residual_r[1] <= fma_z_o; state_r <= ST_AUX_START; end
        ST_AUX_START: begin
          if (huber_start_valid && huber_start_ready) huber_started_r <= 1'b1;
          if (canonical_start_valid && canonical_start_ready) canonical_started_r <= 1'b1;
          if ((huber_started_r || (huber_start_valid && huber_start_ready))
              && (canonical_started_r || (canonical_start_valid && canonical_start_ready)))
            state_r <= ST_AUX_WAIT;
        end
        ST_AUX_WAIT: begin
          if (huber_result_valid && huber_result_ready) begin
            variance_r <= huber_variance;
            robust_r <= huber_robust;
            if (huber_fail) begin fail_r <= 1'b1; state_r <= ST_DONE; end
          end
          if (canonical_result_valid && canonical_result_ready) begin
            if (canonical_fail) fail_r <= 1'b1;
            state_r <= ST_DONE;
          end
        end
        ST_DONE: if (result_ready_i) state_r <= ST_IDLE;
        default: state_r <= ST_IDLE;
      endcase
    end
  end
endmodule
