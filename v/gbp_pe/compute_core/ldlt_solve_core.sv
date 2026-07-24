// ldlt_solve_core.sv
// GBP Compute Core v0.7 — LDLT solve core
// Solves A * X = B for SPD matrices with optional diagonal loading.
// Source: docs/gbp_pe/08_NEW_COMPUTE_UNIT.md §13
//
// V1 incremental optimization: keeps the sequential FSM, computes one
// reciprocal per pivot D[k], and replaces repeated division by D[k] with
// multiplication by invD[k].
// Uses bsg_fpu_add_sub, bsg_fpu_mul, and HardFloat divSqrtFN.

`include "HardFloat_consts.vi"
`include "HardFloat_specialize.vi"

module ldlt_solve_core
  import gbp_op_pkg::*;
#(
    parameter bit EXTERNAL_SHARED_ARITH_P = 1'b0
)
(
    input logic clk_i,
    input logic reset_i,

    // Request
    input  logic                                          req_valid_i,
    output logic                                          req_ready_o,
    input  gbp_dim_e                                      req_dim_i,
    input  logic     [                               2:0] req_nrhs_i,
    input  logic     [         GBP_MAX_PACKED_VAR*32-1:0] req_A_flat_i,
    input  logic     [GBP_MAX_VAR_DIM*GBP_MAX_RHS*32-1:0] req_B_flat_i,
    input  logic     [                              31:0] req_diag_lambda_i,
    input  logic     [                              31:0] req_pivot_eps_i,
    input  logic                                          req_regularize_en_i,

    // Response
    output logic                                          rsp_valid_o,
    input  logic                                          rsp_ready_i,
    output gbp_dim_e                                      rsp_dim_o,
    output logic     [                               2:0] rsp_nrhs_o,
    output logic     [GBP_MAX_VAR_DIM*GBP_MAX_RHS*32-1:0] rsp_X_flat_o,
    output logic                                          rsp_fail_o,
    output logic                                          rsp_regularized_o,
    output logic                                          rsp_nan_guard_o,
    output logic     [                              31:0] rsp_min_pivot_o,

    output logic [7:0] shared_fma_valid_o,
    output logic [2:0] shared_fma_op_o [8],
    output fp32_t shared_fma_a_o [8],
    output fp32_t shared_fma_b_o [8],
    output fp32_t shared_fma_c_o [8],
    input logic [7:0] shared_fma_valid_i,
    input fp32_t shared_fma_z_i [8],
    output logic [7:0] shared_aux_fma_valid_o,
    input logic [7:0] shared_aux_fma_ready_i,
    output logic [2:0] shared_aux_fma_op_o [8],
    output fp32_t shared_aux_fma_a_o [8],
    output fp32_t shared_aux_fma_b_o [8],
    output fp32_t shared_aux_fma_c_o [8],
    input logic [7:0] shared_aux_fma_valid_i,
    input fp32_t shared_aux_fma_z_i [8],
    output logic shared_div_valid_o,
    input logic shared_div_ready_i,
    output fp32_t shared_div_a_o,
    output fp32_t shared_div_b_o,
    input logic shared_div_valid_i,
    input fp32_t shared_div_z_i
);

  localparam int FP_E = 8;
  localparam int FP_M = 23;
  localparam logic [31:0] FP32_ONE = 32'h3F80_0000;
  localparam int SOLVE_LANES = 8;

  // ----------------------------------------------------------
  // Dimension decode
  // ----------------------------------------------------------
  logic [2:0] d;
  logic [4:0] p_d;
  assign d   = dim_to_val(req_dim_i);
  assign p_d = P(d);

  // ----------------------------------------------------------
  // Storage
  // A is symmetric dense dxd
  // L is unit lower triangular dxd (diagonal implicitly 1)
  // D is diagonal d
  // B is d x nrhs, overwritten in-place by X
  // ----------------------------------------------------------
  fp32_t A                                         [GBP_MAX_VAR_DIM] [GBP_MAX_VAR_DIM];
  fp32_t L                                         [GBP_MAX_VAR_DIM] [GBP_MAX_VAR_DIM];
  fp32_t LD                                        [GBP_MAX_VAR_DIM] [GBP_MAX_VAR_DIM];
  fp32_t D                                         [GBP_MAX_VAR_DIM];
  fp32_t invD                                      [GBP_MAX_VAR_DIM];
  fp32_t B                                         [GBP_MAX_VAR_DIM] [    GBP_MAX_RHS];

  // Working registers
  fp32_t acc_r;
  fp32_t f0_r;  // latch for intermediate FP result
  fp32_t acc_vec_r[GBP_MAX_RHS];
  fp32_t f0_vec_r [GBP_MAX_RHS];

  function automatic logic fp32_abs_gt(
      input fp32_t value,
      input fp32_t positive_limit
  );
    logic value_is_nan_or_inf;
    fp32_t value_magnitude;
    begin
      value_is_nan_or_inf = (&value[30:23]);
      value_magnitude = {1'b0, value[30:0]};
      // Finite non-negative IEEE-754 encodings have numeric unsigned order.
      fp32_abs_gt = !value_is_nan_or_inf
                  && (value_magnitude > positive_limit);
    end
  endfunction

  // Status
  logic  fail_r;
  logic  regularized_r;
  logic  nan_guard_r;
  fp32_t min_pivot_r;

  // ----------------------------------------------------------
  // FSM
  // ----------------------------------------------------------
  typedef enum logic [3:0] {
    ST_IDLE,
    ST_LOAD_A,
    ST_LOAD_B,
    ST_REGULARIZE,
    ST_FACTOR,
    ST_FORWARD,
    ST_DIAG,
    ST_BACKWARD,
    ST_PACK,
    ST_DONE
  } state_e;

  typedef enum logic [5:0] {
    UOP_NONE,
    UOP_REG_ADD,
    UOP_FACTOR_D_INIT,
    UOP_FACTOR_D_MUL1,
    UOP_FACTOR_D_MUL2,
    UOP_FACTOR_D_REDUCE,
    UOP_FACTOR_D_SUB_SUM,
    UOP_FACTOR_D_SUB,
    UOP_FACTOR_D_FINISH,
    UOP_FACTOR_D_RECIP,
    UOP_FACTOR_D_RECIP_WAIT,
    UOP_FACTOR_L_INIT,
    UOP_FACTOR_L_MUL1,
    UOP_FACTOR_L_MUL2,
    UOP_FACTOR_L_SUB,
    UOP_FACTOR_L_SCALE,
    UOP_FACTOR_L_FINISH,
    UOP_FACTOR_LD_MUL,
    UOP_FACTOR_L_COL_INIT,
    UOP_FACTOR_L_COL_MUL1,
    UOP_FACTOR_L_COL_MUL2,
    UOP_FACTOR_L_COL_SUB,
    UOP_FACTOR_L_COL_SCALE,
    UOP_FORWARD_INIT,
    UOP_FORWARD_MUL,
    UOP_FORWARD_FINISH,
    UOP_DIAG_SCALE,
    UOP_DIAG_FINISH,
    UOP_BACKWARD_INIT,
    UOP_BACKWARD_MUL,
    UOP_BACKWARD_FINISH
  } uop_e;

  typedef enum logic [3:0] {
    WAIT_NONE,
    WAIT_ADD,
    WAIT_MUL,
    WAIT_DIV,
    WAIT_VEC_ADD,
    WAIT_VEC_MUL,
    WAIT_D_VEC_MUL,
    WAIT_D_VEC_ADD,
    WAIT_LCOL_VEC_ADD,
    WAIT_LCOL_VEC_MUL,
    WAIT_REG_VEC_ADD,
    WAIT_DIV_LD_MUL,
    WAIT_FMA
  } fpu_wait_e;

  state_e state_r, next_state;
  uop_e uop_r, wait_uop_r;
  fpu_wait_e wait_kind_r, wait_start;
  logic fpu_wait_done;
  logic fma_chain_start;
  uop_e fma_chain_uop;
  logic recip_launch;
  logic recip_pending_r;
  logic [2:0] recip_k_r;
  logic [GBP_MAX_VAR_DIM-1:0] invD_valid_r;

  // Counters
  logic [5:0] k_r;
  logic [5:0] diag_retire_base_r;
  logic [2:0] i_r, j_r, r_r;
  logic [2:0] d_red_count_r;

  function automatic int rhs_row_base(input int row, input logic [2:0] nrhs);
    int nrhs_i;
    begin
      nrhs_i = int'(nrhs);
      case (row)
        0: rhs_row_base = 0;
        1: rhs_row_base = nrhs_i;
        2: rhs_row_base = nrhs_i + nrhs_i;
        3: rhs_row_base = nrhs_i + nrhs_i + nrhs_i;
        4: rhs_row_base = nrhs_i + nrhs_i + nrhs_i + nrhs_i;
        default: rhs_row_base = nrhs_i + nrhs_i + nrhs_i + nrhs_i + nrhs_i;
      endcase
    end
  endfunction

  // A second feedback context fills otherwise-idle cycles in the two-cycle
  // factor FMA dependency chain.  It owns only the current forward row, not a
  // second solve transaction.
  fp32_t fwd_acc_r[GBP_MAX_RHS];
  logic [2:0] fwd_next_row_r, fwd_ready_row_r, fwd_j_r;
  logic fwd_busy_r, fwd_wait_r;
  logic fma_owner_fwd_0_r, fma_owner_fwd_1_r, fma_owner_fwd_2_r;
  logic fma_owner_fwd_rsp;
  assign fma_owner_fwd_rsp = EXTERNAL_SHARED_ARITH_P
                           ? fma_owner_fwd_2_r : fma_owner_fwd_1_r;
  logic fma_issue_forward, fwd_rsp_done;


  // ----------------------------------------------------------
  // FP add/sub unit
  // ----------------------------------------------------------
  logic add_v_i, add_ready, add_v_o;
  fp32_t add_a_i, add_b_i, add_z_o;
  logic add_sub_i;
  logic add_yumi;

  // ----------------------------------------------------------
  // FP mul unit
  // ----------------------------------------------------------
  logic mul_v_i, mul_ready, mul_v_o;
  fp32_t mul_a_i, mul_b_i, mul_z_o;
  logic mul_yumi;

  // ----------------------------------------------------------
  // RHS-parallel FP units
  //
  // These lanes are used by diagonal regularization and by the
  // triangular solve.  Factorization still uses the scalar FP units
  // for loop-carried multiply/subtract work.
  // ----------------------------------------------------------
  logic  [GBP_MAX_RHS-1:0] add_vec_v_i, add_vec_ready, add_vec_v_o;
  fp32_t                   add_vec_a_i[GBP_MAX_RHS];
  fp32_t                   add_vec_b_i[GBP_MAX_RHS];
  fp32_t                   add_vec_z_o[GBP_MAX_RHS];
  logic  [GBP_MAX_RHS-1:0] add_vec_sub_i;
  logic  [GBP_MAX_RHS-1:0] add_vec_yumi;

  logic  [GBP_MAX_RHS-1:0] mul_vec_v_i, mul_vec_ready, mul_vec_v_o;
  fp32_t                   mul_vec_a_i[GBP_MAX_RHS];
  fp32_t                   mul_vec_b_i[GBP_MAX_RHS];
  fp32_t                   mul_vec_z_o[GBP_MAX_RHS];
  logic  [GBP_MAX_RHS-1:0] mul_vec_yumi;
  logic                    mul_vec_ready_all;
  logic                    mul_vec_done_all;
  logic                    add_vec_ready_all;
  logic                    add_vec_done_all;
  logic                    lcol_vec_ready_all;
  logic                    lcol_vec_done_all;
  logic                    d_vec_ready_all;
  logic                    d_vec_done_all;
  logic                    d_add_ready_all;
  logic                    d_add_done_all;

  // 8-lane FMA/MAC cluster. Used for row-parallel accumulation,
  // diagonal scaling, and small factorization reductions/scales.
  logic  [SOLVE_LANES-1:0] fma_v_i, fma_v_o, fma_active_r, fma_active_d;
  logic  [2:0]             fma_op_i[SOLVE_LANES];
  fp32_t                   fma_a_i[SOLVE_LANES];
  fp32_t                   fma_b_i[SOLVE_LANES];
  fp32_t                   fma_c_i[SOLVE_LANES];
  fp32_t                   fma_z_o[SOLVE_LANES];
  logic                    fma_done_all;

  always_comb begin
    shared_aux_fma_valid_o = '0;
    for (int lane = 0; lane < SOLVE_LANES; lane++) begin
      shared_aux_fma_op_o[lane] = 3'b000;
      shared_aux_fma_a_o[lane] = '0;
      shared_aux_fma_b_o[lane] = '0;
      shared_aux_fma_c_o[lane] = '0;
      if (EXTERNAL_SHARED_ARITH_P) begin
        if ((lane == 0) && add_v_i) begin
          shared_aux_fma_valid_o[lane] = 1'b1;
          shared_aux_fma_op_o[lane] = add_sub_i ? 3'b010 : 3'b000;
          shared_aux_fma_a_o[lane] = 32'h3f80_0000;
          shared_aux_fma_b_o[lane] = add_sub_i ? add_b_i : add_a_i;
          shared_aux_fma_c_o[lane] = add_sub_i ? add_a_i : add_b_i;
        end else if ((lane == 0) && mul_v_i) begin
          shared_aux_fma_valid_o[lane] = 1'b1;
          shared_aux_fma_a_o[lane] = mul_a_i;
          shared_aux_fma_b_o[lane] = mul_b_i;
        end else if ((lane < GBP_MAX_RHS) && add_vec_v_i[lane]) begin
          shared_aux_fma_valid_o[lane] = 1'b1;
          shared_aux_fma_op_o[lane] = add_vec_sub_i[lane] ? 3'b010 : 3'b000;
          shared_aux_fma_a_o[lane] = 32'h3f80_0000;
          shared_aux_fma_b_o[lane] =
              add_vec_sub_i[lane] ? add_vec_b_i[lane] : add_vec_a_i[lane];
          shared_aux_fma_c_o[lane] =
              add_vec_sub_i[lane] ? add_vec_a_i[lane] : add_vec_b_i[lane];
        end else if ((lane < GBP_MAX_RHS) && mul_vec_v_i[lane]) begin
          shared_aux_fma_valid_o[lane] = 1'b1;
          shared_aux_fma_a_o[lane] = mul_vec_a_i[lane];
          shared_aux_fma_b_o[lane] = mul_vec_b_i[lane];
        end
      end
    end
  end

  generate
    if (EXTERNAL_SHARED_ARITH_P) begin : gen_shared_add_mul
      assign add_ready = shared_aux_fma_ready_i[0];
      assign add_v_o = shared_aux_fma_valid_i[0];
      assign add_z_o = shared_aux_fma_z_i[0];
      assign mul_ready = shared_aux_fma_ready_i[0];
      assign mul_v_o = shared_aux_fma_valid_i[0];
      assign mul_z_o = shared_aux_fma_z_i[0];
      for (genvar rhs_lane = 0; rhs_lane < GBP_MAX_RHS; rhs_lane++) begin : gen_shared_rhs
        assign add_vec_ready[rhs_lane] = shared_aux_fma_ready_i[rhs_lane];
        assign add_vec_v_o[rhs_lane] = shared_aux_fma_valid_i[rhs_lane];
        assign add_vec_z_o[rhs_lane] = shared_aux_fma_z_i[rhs_lane];
        assign mul_vec_ready[rhs_lane] = shared_aux_fma_ready_i[rhs_lane];
        assign mul_vec_v_o[rhs_lane] = shared_aux_fma_valid_i[rhs_lane];
        assign mul_vec_z_o[rhs_lane] = shared_aux_fma_z_i[rhs_lane];
      end
    end else begin : gen_local_add_mul
      bsg_fpu_add_sub #(.e_p(FP_E), .m_p(FP_M)) u_add (
        .clk_i(clk_i), .reset_i(reset_i), .en_i(1'b1),
        .v_i(add_v_i), .a_i(add_a_i), .b_i(add_b_i), .sub_i(add_sub_i),
        .ready_and_o(add_ready), .v_o(add_v_o), .z_o(add_z_o),
        .unimplemented_o(), .invalid_o(), .overflow_o(), .underflow_o(),
        .yumi_i(add_yumi)
      );
      bsg_fpu_mul #(.e_p(FP_E), .m_p(FP_M)) u_mul (
        .clk_i(clk_i), .reset_i(reset_i), .en_i(1'b1),
        .v_i(mul_v_i), .a_i(mul_a_i), .b_i(mul_b_i),
        .ready_and_o(mul_ready), .v_o(mul_v_o), .z_o(mul_z_o),
        .unimplemented_o(), .invalid_o(), .overflow_o(), .underflow_o(),
        .yumi_i(mul_yumi)
      );
      for (genvar rhs_lane = 0; rhs_lane < GBP_MAX_RHS; rhs_lane++) begin : gen_rhs_fpu
        bsg_fpu_add_sub #(.e_p(FP_E), .m_p(FP_M)) u_add_vec (
          .clk_i(clk_i), .reset_i(reset_i), .en_i(1'b1),
          .v_i(add_vec_v_i[rhs_lane]), .a_i(add_vec_a_i[rhs_lane]),
          .b_i(add_vec_b_i[rhs_lane]), .sub_i(add_vec_sub_i[rhs_lane]),
          .ready_and_o(add_vec_ready[rhs_lane]), .v_o(add_vec_v_o[rhs_lane]),
          .z_o(add_vec_z_o[rhs_lane]), .unimplemented_o(), .invalid_o(),
          .overflow_o(), .underflow_o(), .yumi_i(add_vec_yumi[rhs_lane])
        );
        bsg_fpu_mul #(.e_p(FP_E), .m_p(FP_M)) u_mul_vec (
          .clk_i(clk_i), .reset_i(reset_i), .en_i(1'b1),
          .v_i(mul_vec_v_i[rhs_lane]), .a_i(mul_vec_a_i[rhs_lane]),
          .b_i(mul_vec_b_i[rhs_lane]), .ready_and_o(mul_vec_ready[rhs_lane]),
          .v_o(mul_vec_v_o[rhs_lane]), .z_o(mul_vec_z_o[rhs_lane]),
          .unimplemented_o(), .invalid_o(), .overflow_o(), .underflow_o(),
          .yumi_i(mul_vec_yumi[rhs_lane])
        );
      end
    end
  endgenerate


  always_comb begin
    for (int lane = 0; lane < SOLVE_LANES; lane++) begin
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
        for (int lane = 0; lane < SOLVE_LANES; lane++)
          fma_z_o[lane] = shared_fma_z_i[lane];
      end
    end else begin : gen_local_fma
      for (genvar fma_lane = 0; fma_lane < SOLVE_LANES; fma_lane++) begin : gen_fma_pipe
        fp32_fma_pipe u_fma (
            .clk_i(clk_i), .reset_i(reset_i), .v_i(fma_v_i[fma_lane]),
            .op_i(fma_op_i[fma_lane]), .a_i(fma_a_i[fma_lane]),
            .b_i(fma_b_i[fma_lane]), .c_i(fma_c_i[fma_lane]),
            .ready_and_o(), .v_o(fma_v_o[fma_lane]), .z_o(fma_z_o[fma_lane])
        );
      end
    end
  endgenerate



  // ----------------------------------------------------------
  // FP div unit (HardFloat)
  // ----------------------------------------------------------
  logic div_in_ready, div_in_valid, div_out_valid;
  fp32_t div_a_i, div_b_i, div_z_o;

  assign shared_div_valid_o = div_in_valid;
  assign shared_div_a_o = div_a_i;
  assign shared_div_b_o = div_b_i;

  generate
    if (EXTERNAL_SHARED_ARITH_P) begin : gen_external_div
      assign div_in_ready = shared_div_ready_i;
      assign div_out_valid = shared_div_valid_i;
      assign div_z_o = shared_div_z_i;
    end else begin : gen_local_div
      divSqrtFN #(
          .expWidth(FP_E), .sigWidth(FP_M + 1), .bits_per_iter_p(2)
      ) u_div (
          .nReset(~reset_i), .clock(clk_i), .control(`flControl_default),
          .inReady(div_in_ready), .inValid(div_in_valid), .sqrtOp(1'b0),
          .a(div_a_i), .b(div_b_i), .roundingMode(3'b000),
          .outValid(div_out_valid), .sqrtOpOut(), .out(div_z_o),
          .exceptionFlags()
      );
    end
  endgenerate

  // ----------------------------------------------------------
  // Helper: is NaN or Inf?
  // ----------------------------------------------------------
  function automatic logic is_nan_or_inf(input fp32_t x);
    is_nan_or_inf = (x[30:23] == 8'hFF);
  endfunction

  // ----------------------------------------------------------
  // Combinational FP control and next-state logic
  // ----------------------------------------------------------
  always_comb begin
    // Defaults
    next_state   = state_r;
    wait_start   = WAIT_NONE;
    fpu_wait_done = 1'b0;
    fma_chain_start = 1'b0;
    fma_chain_uop = wait_uop_r;
    recip_launch  = 1'b0;
    add_v_i      = 1'b0;
    add_a_i      = '0;
    add_b_i      = '0;
    add_sub_i    = 1'b0;
    add_yumi     = 1'b0;
    mul_v_i      = 1'b0;
    mul_a_i      = '0;
    mul_b_i      = '0;
    mul_yumi     = 1'b0;
    div_in_valid = 1'b0;
    div_a_i      = '0;
    div_b_i      = '0;
    add_vec_v_i   = '0;
    add_vec_sub_i = '0;
    add_vec_yumi  = '0;
    mul_vec_v_i   = '0;
    mul_vec_yumi  = '0;
    fma_v_i        = '0;
    fma_active_d   = '0;
    for (int ll = 0; ll < SOLVE_LANES; ll++) begin
      fma_op_i[ll] = 3'b000;
      fma_a_i[ll]  = '0;
      fma_b_i[ll]  = '0;
      fma_c_i[ll]  = '0;
    end
    for (int rr = 0; rr < GBP_MAX_RHS; rr++) begin
      add_vec_a_i[rr] = '0;
      add_vec_b_i[rr] = '0;
      mul_vec_a_i[rr] = '0;
      mul_vec_b_i[rr] = '0;
    end

    mul_vec_ready_all = 1'b1;
    mul_vec_done_all  = 1'b1;
    add_vec_ready_all  = 1'b1;
    add_vec_done_all   = 1'b1;
    lcol_vec_ready_all = 1'b1;
    lcol_vec_done_all  = 1'b1;
    d_vec_ready_all    = 1'b1;
    d_vec_done_all     = 1'b1;
    d_add_ready_all    = 1'b1;
    d_add_done_all     = 1'b1;
    fma_done_all        = 1'b1;
    fwd_rsp_done        = fma_owner_fwd_rsp;
    for (int ll = 0; ll < SOLVE_LANES; ll++) begin
      if (fma_active_r[ll])
        fma_done_all &= fma_v_o[ll] && !fma_owner_fwd_rsp;
      if (ll < req_nrhs_i)
        fwd_rsp_done &= fma_v_o[ll];
    end
    for (int rr = 0; rr < GBP_MAX_RHS; rr++) begin
      if (rr < req_nrhs_i) begin
        mul_vec_ready_all &= mul_vec_ready[rr];
        mul_vec_done_all  &= mul_vec_v_o[rr];
        add_vec_ready_all &= add_vec_ready[rr];
        add_vec_done_all  &= add_vec_v_o[rr];
      end
      if (k_r + 1 + rr < d) begin
        lcol_vec_ready_all &= mul_vec_ready[rr] & add_vec_ready[rr];
        lcol_vec_done_all  &= (wait_kind_r == WAIT_LCOL_VEC_ADD) ? add_vec_v_o[rr] : mul_vec_v_o[rr];
      end
      if (rr < k_r) begin
        d_vec_ready_all &= mul_vec_ready[rr];
        d_vec_done_all  &= mul_vec_v_o[rr];
      end
      if (rr < (d_red_count_r >> 1)) begin
        d_add_ready_all &= add_vec_ready[rr];
        d_add_done_all  &= add_vec_v_o[rr];
      end
    end

    if (wait_kind_r != WAIT_NONE) begin
      unique case (wait_kind_r)
        WAIT_ADD: begin
          fpu_wait_done = add_v_o;
          if (add_v_o) add_yumi = 1'b1;
        end
        WAIT_MUL: begin
          fpu_wait_done = mul_v_o;
          if (mul_v_o) mul_yumi = 1'b1;
        end
        WAIT_DIV: begin
          fpu_wait_done = div_out_valid;
        end
        WAIT_DIV_LD_MUL: begin
          fpu_wait_done = div_out_valid & d_vec_done_all;
          if (div_out_valid & d_vec_done_all) begin
            for (int rr = 0; rr < GBP_MAX_RHS; rr++) begin
              if (rr < k_r) mul_vec_yumi[rr] = 1'b1;
            end
          end
        end
        WAIT_FMA: begin
          fpu_wait_done = fma_done_all;
          if (fma_done_all) begin
            unique case (wait_uop_r)
              UOP_FACTOR_D_MUL1: begin
                if (k_r > 1) begin
                  for (int ll = 0; ll < SOLVE_LANES; ll++) begin
                    if (ll < (k_r >> 1)) begin
                      fma_v_i[ll]      = 1'b1;
                      fma_active_d[ll] = 1'b1;
                      fma_op_i[ll]     = 3'b000;
                      fma_a_i[ll]      = FP32_ONE;
                      fma_b_i[ll]      = fma_z_o[ll << 1];
                      fma_c_i[ll]      = fma_z_o[(ll << 1) + 1];
                    end
                  end
                  fma_chain_start = 1'b1;
                  fma_chain_uop   = UOP_FACTOR_D_REDUCE;
                end
              end
              UOP_FACTOR_D_REDUCE: begin : chain_d_reduce
                automatic logic [2:0] reduced_count;
                reduced_count = (d_red_count_r >> 1) + d_red_count_r[0];
                if (reduced_count > 1) begin
                  for (int ll = 0; ll < SOLVE_LANES; ll++) begin
                    if (ll < (reduced_count >> 1)) begin
                      automatic int left_idx = ll << 1;
                      automatic int right_idx = (ll << 1) + 1;
                      fma_v_i[ll]      = 1'b1;
                      fma_active_d[ll] = 1'b1;
                      fma_op_i[ll]     = 3'b000;
                      fma_a_i[ll]      = FP32_ONE;
                      fma_b_i[ll]      = (left_idx < (d_red_count_r >> 1))
                                          ? fma_z_o[left_idx]
                                          : f0_vec_r[d_red_count_r - 1];
                      fma_c_i[ll]      = (right_idx < (d_red_count_r >> 1))
                                          ? fma_z_o[right_idx]
                                          : f0_vec_r[d_red_count_r - 1];
                    end
                  end
                  fma_chain_start = 1'b1;
                  fma_chain_uop   = UOP_FACTOR_D_REDUCE;
                end
              end
              UOP_FACTOR_L_COL_MUL1: begin
                if (j_r + 1 < k_r) begin
                  for (int ll = 0; ll < SOLVE_LANES; ll++) begin
                    if (k_r + 1 + ll < d) begin
                      fma_v_i[ll]      = 1'b1;
                      fma_active_d[ll] = 1'b1;
                      fma_op_i[ll]     = 3'b010;
                      fma_a_i[ll]      = L[k_r + 1 + ll][j_r + 1];
                      fma_b_i[ll]      = LD[k_r][j_r + 1];
                      fma_c_i[ll]      = fma_z_o[ll];
                    end
                  end
                  fma_chain_start = 1'b1;
                end else if (invD_valid_r[k_r]) begin
                  for (int ll = 0; ll < SOLVE_LANES; ll++) begin
                    if (k_r + 1 + ll < d) begin
                      fma_v_i[ll]      = 1'b1;
                      fma_active_d[ll] = 1'b1;
                      fma_op_i[ll]     = 3'b000;
                      fma_a_i[ll]      = fma_z_o[ll];
                      fma_b_i[ll]      = invD[k_r];
                      fma_c_i[ll]      = '0;
                    end
                  end
                  fma_chain_start = 1'b1;
                  fma_chain_uop   = UOP_FACTOR_L_COL_SCALE;
                end
              end
              UOP_FORWARD_MUL: begin
                if (j_r + 1 < i_r) begin
                  for (int rr = 0; rr < SOLVE_LANES; rr++) begin
                    if (rr < req_nrhs_i) begin
                      fma_v_i[rr]      = 1'b1;
                      fma_active_d[rr] = 1'b1;
                      fma_op_i[rr]     = 3'b010;
                      fma_a_i[rr]      = L[i_r][j_r + 1];
                      fma_b_i[rr]      = B[j_r + 1][rr];
                      fma_c_i[rr]      = fma_z_o[rr];
                    end
                  end
                  fma_chain_start = 1'b1;
                end
              end
              UOP_BACKWARD_MUL: begin
                if (j_r > i_r + 1) begin
                  for (int rr = 0; rr < SOLVE_LANES; rr++) begin
                    if (rr < req_nrhs_i) begin
                      fma_v_i[rr]      = 1'b1;
                      fma_active_d[rr] = 1'b1;
                      fma_op_i[rr]     = 3'b010;
                      fma_a_i[rr]      = L[j_r - 1][i_r];
                      fma_b_i[rr]      = B[j_r - 1][rr];
                      fma_c_i[rr]      = fma_z_o[rr];
                    end
                  end
                  fma_chain_start = 1'b1;
                end else if (i_r != 0) begin
                  for (int rr = 0; rr < SOLVE_LANES; rr++) begin
                    if (rr < req_nrhs_i) begin
                      fma_v_i[rr]      = 1'b1;
                      fma_active_d[rr] = 1'b1;
                      fma_op_i[rr]     = 3'b010;
                      fma_a_i[rr]      = L[d - 1][i_r - 1];
                      fma_b_i[rr]      = B[d - 1][rr];
                      fma_c_i[rr]      = B[i_r - 1][rr];
                    end
                  end
                  fma_chain_start = 1'b1;
                end
              end
              default: ;
            endcase
          end
        end
        WAIT_VEC_ADD: begin
          fpu_wait_done = add_vec_done_all;
          if (add_vec_done_all) begin
            for (int rr = 0; rr < GBP_MAX_RHS; rr++) begin
              if (rr < req_nrhs_i) add_vec_yumi[rr] = 1'b1;
            end
          end
        end
        WAIT_VEC_MUL: begin
          fpu_wait_done = mul_vec_done_all;
          if (mul_vec_done_all) begin
            for (int rr = 0; rr < GBP_MAX_RHS; rr++) begin
              if (rr < req_nrhs_i) mul_vec_yumi[rr] = 1'b1;
            end
          end
        end
        WAIT_REG_VEC_ADD: begin
          fpu_wait_done = 1'b1;
          for (int rr = 0; rr < GBP_MAX_RHS; rr++) begin
            if (rr < d) fpu_wait_done &= add_vec_v_o[rr];
          end
          if (fpu_wait_done) begin
            for (int rr = 0; rr < GBP_MAX_RHS; rr++) begin
              if (rr < d) add_vec_yumi[rr] = 1'b1;
            end
          end
        end
        WAIT_D_VEC_MUL: begin
          fpu_wait_done = d_vec_done_all;
          if (d_vec_done_all) begin
            for (int rr = 0; rr < GBP_MAX_RHS; rr++) begin
              if (rr < k_r) mul_vec_yumi[rr] = 1'b1;
            end
          end
        end
        WAIT_D_VEC_ADD: begin
          fpu_wait_done = d_add_done_all;
          if (d_add_done_all) begin
            for (int rr = 0; rr < GBP_MAX_RHS; rr++) begin
              if (rr < (d_red_count_r >> 1)) add_vec_yumi[rr] = 1'b1;
            end
          end
        end
        WAIT_LCOL_VEC_ADD: begin
          fpu_wait_done = lcol_vec_done_all;
          if (lcol_vec_done_all) begin
            for (int rr = 0; rr < GBP_MAX_RHS; rr++) begin
              if (k_r + 1 + rr < d) add_vec_yumi[rr] = 1'b1;
            end
          end
        end
        WAIT_LCOL_VEC_MUL: begin
          fpu_wait_done = lcol_vec_done_all;
          if (lcol_vec_done_all) begin
            for (int rr = 0; rr < GBP_MAX_RHS; rr++) begin
              if (k_r + 1 + rr < d) mul_vec_yumi[rr] = 1'b1;
            end
          end
        end
        default: ;
      endcase
    end else begin
      unique case (state_r)
        ST_IDLE: begin
          if (req_valid_i && req_ready_o) next_state = ST_REGULARIZE;
        end

        ST_LOAD_A: begin
          next_state = ST_LOAD_B;
        end

        ST_LOAD_B: begin
          next_state = ST_REGULARIZE;
        end

        ST_REGULARIZE: begin
          if (!req_regularize_en_i) begin
            next_state = ST_FACTOR;
          end else if (add_vec_ready_all) begin
            for (int rr = 0; rr < GBP_MAX_RHS; rr++) begin
              if (rr < d) begin
                add_vec_v_i[rr]   = 1'b1;
                add_vec_a_i[rr]   = A[rr][rr];
                add_vec_b_i[rr]   = req_diag_lambda_i;
                add_vec_sub_i[rr] = 1'b0;
              end
            end
            wait_start = WAIT_REG_VEC_ADD;
          end
        end

        ST_FACTOR: begin
          unique case (uop_r)
            UOP_FACTOR_D_MUL1: begin
              if (j_r < k_r) begin
                for (int ll = 0; ll < SOLVE_LANES; ll++) begin
                  if (ll < k_r) begin
                    fma_v_i[ll]      = 1'b1;
                    fma_active_d[ll] = 1'b1;
                    fma_op_i[ll]     = 3'b010;  // c - L[k][j] * LD[k][j]
                    fma_a_i[ll]      = L[k_r][ll];
                    fma_b_i[ll]      = LD[k_r][ll];
                    fma_c_i[ll]      = (ll == 0) ? acc_r : '0;
                  end
                end
                wait_start = WAIT_FMA;
              end
            end
            UOP_FACTOR_D_MUL2: begin
              if (d_vec_ready_all) begin
                for (int rr = 0; rr < GBP_MAX_RHS; rr++) begin
                  if (rr < k_r) begin
                    mul_vec_v_i[rr] = 1'b1;
                    mul_vec_a_i[rr] = f0_vec_r[rr];
                    mul_vec_b_i[rr] = D[rr];
                  end
                end
                wait_start = WAIT_D_VEC_MUL;
              end
            end
            UOP_FACTOR_D_REDUCE: begin
              if (d_red_count_r > 3'd1) begin
                for (int ll = 0; ll < SOLVE_LANES; ll++) begin
                  if (ll < (d_red_count_r >> 1)) begin
                    fma_v_i[ll]      = 1'b1;
                    fma_active_d[ll] = 1'b1;
                    fma_op_i[ll]     = 3'b000;  // f0[2*i] + f0[2*i+1]
                    fma_a_i[ll]      = FP32_ONE;
                    fma_b_i[ll]      = f0_vec_r[ll << 1];
                    fma_c_i[ll]      = f0_vec_r[(ll << 1) + 1];
                  end
                end
                wait_start = WAIT_FMA;
              end
            end
            UOP_FACTOR_D_SUB_SUM: begin
              if (add_ready) begin
                add_v_i    = 1'b1;
                add_a_i    = acc_r;
                add_b_i    = f0_vec_r[0];
                add_sub_i  = 1'b1;
                wait_start = WAIT_ADD;
              end
            end
            UOP_FACTOR_D_SUB: begin
              if (add_ready) begin
                add_v_i    = 1'b1;
                add_a_i    = acc_r;
                add_b_i    = f0_vec_r[j_r];
                add_sub_i  = 1'b1;
                wait_start = WAIT_ADD;
              end
            end
            UOP_FACTOR_D_FINISH: begin
              if (div_in_ready && !recip_pending_r) begin
                div_in_valid = 1'b1;
                div_a_i      = FP32_ONE;
                div_b_i      = acc_r;
                recip_launch = 1'b1;
              end
            end
            UOP_FACTOR_D_RECIP: begin
              if (div_in_ready && !recip_pending_r) begin
                div_in_valid = 1'b1;
                div_a_i      = FP32_ONE;
                div_b_i      = D[k_r];
                recip_launch = 1'b1;
              end
            end
            UOP_FACTOR_L_MUL1: begin
              if (j_r < k_r && mul_ready) begin
                mul_v_i    = 1'b1;
                mul_a_i    = L[i_r][j_r];
                mul_b_i    = L[k_r][j_r];
                wait_start = WAIT_MUL;
              end
            end
            UOP_FACTOR_L_MUL2: begin
              if (mul_ready) begin
                mul_v_i    = 1'b1;
                mul_a_i    = f0_r;
                mul_b_i    = D[j_r];
                wait_start = WAIT_MUL;
              end
            end
            UOP_FACTOR_L_SUB: begin
              if (add_ready) begin
                add_v_i    = 1'b1;
                add_a_i    = acc_r;
                add_b_i    = f0_r;
                add_sub_i  = 1'b1;
                wait_start = WAIT_ADD;
              end
            end
            UOP_FACTOR_L_SCALE: begin
              if (mul_ready) begin
                mul_v_i    = 1'b1;
                mul_a_i    = acc_r;
                mul_b_i    = invD[k_r];
                wait_start = WAIT_MUL;
              end
            end
            UOP_FACTOR_LD_MUL: begin
              if (k_r > 0 && d_vec_ready_all) begin
                for (int rr = 0; rr < GBP_MAX_RHS; rr++) begin
                  if (rr < k_r) begin
                    mul_vec_v_i[rr] = 1'b1;
                    mul_vec_a_i[rr] = L[k_r][rr];
                    mul_vec_b_i[rr] = D[rr];
                  end
                end
                wait_start = WAIT_D_VEC_MUL;
              end
            end
            UOP_FACTOR_L_COL_MUL1: begin
              if (j_r < k_r) begin
                for (int ll = 0; ll < SOLVE_LANES; ll++) begin
                  if (k_r + 1 + ll < d) begin
                    fma_v_i[ll]      = 1'b1;
                    fma_active_d[ll] = 1'b1;
                    fma_op_i[ll]     = 3'b010;  // acc - L[row][j] * LD[k][j]
                    fma_a_i[ll]      = L[k_r + 1 + ll][j_r];
                    fma_b_i[ll]      = LD[k_r][j_r];
                    fma_c_i[ll]      = acc_vec_r[ll];
                  end
                end
                wait_start = WAIT_FMA;
              end
            end
            UOP_FACTOR_L_COL_SCALE: begin
              if (invD_valid_r[k_r]) begin
                for (int ll = 0; ll < SOLVE_LANES; ll++) begin
                  if (k_r + 1 + ll < d) begin
                    fma_v_i[ll]      = 1'b1;
                    fma_active_d[ll] = 1'b1;
                    fma_op_i[ll]     = 3'b000;  // numerator * invD[k] + 0
                    fma_a_i[ll]      = acc_vec_r[ll];
                    fma_b_i[ll]      = invD[k_r];
                    fma_c_i[ll]      = '0;
                  end
                end
                wait_start = WAIT_FMA;
              end
            end
            default: ;
          endcase
        end

        ST_FORWARD: begin
          unique case (uop_r)
            UOP_FORWARD_MUL: begin
              if (j_r < i_r) begin
                for (int rr = 0; rr < SOLVE_LANES; rr++) begin
                  if (rr < req_nrhs_i) begin
                    fma_v_i[rr]      = 1'b1;
                    fma_active_d[rr] = 1'b1;
                    fma_op_i[rr]     = 3'b010;  // acc - L[i][j] * B[j][rhs]
                    fma_a_i[rr]      = L[i_r][j_r];
                    fma_b_i[rr]      = B[j_r][rr];
                    fma_c_i[rr]      = acc_vec_r[rr];
                  end
                end
                wait_start = WAIT_FMA;
              end
            end
            default: ;
          endcase
        end

        ST_DIAG: begin
          if (uop_r == UOP_DIAG_SCALE && k_r < dim_product(d, req_nrhs_i)) begin
            for (int ll = 0; ll < SOLVE_LANES; ll++) begin
              automatic int task_idx = k_r + ll;
              automatic int row_idx = 0;
              automatic int rhs_idx = task_idx;
              for (int scan_row = 1; scan_row < GBP_MAX_VAR_DIM; scan_row++) begin
                if (task_idx >= rhs_row_base(scan_row, req_nrhs_i)) begin
                  row_idx = scan_row;
                  rhs_idx = task_idx - rhs_row_base(scan_row, req_nrhs_i);
                end
              end
              if (task_idx < dim_product(d, req_nrhs_i)) begin
                fma_v_i[ll]      = 1'b1;
                fma_active_d[ll] = 1'b1;
                fma_op_i[ll]     = 3'b000;  // B[row][rhs] * invD[row] + 0
                fma_a_i[ll]      = B[row_idx][rhs_idx];
                fma_b_i[ll]      = invD[row_idx];
                fma_c_i[ll]      = '0;
              end
            end
          end
        end

        ST_BACKWARD: begin
          unique case (uop_r)
            UOP_BACKWARD_MUL: begin
              if (j_r > i_r && j_r < d) begin
                for (int rr = 0; rr < SOLVE_LANES; rr++) begin
                  if (rr < req_nrhs_i) begin
                    fma_v_i[rr]      = 1'b1;
                    fma_active_d[rr] = 1'b1;
                    fma_op_i[rr]     = 3'b010;  // acc - L[j][i] * B[j][rhs]
                    fma_a_i[rr]      = L[j_r][i_r];
                    fma_b_i[rr]      = B[j_r][rr];
                    fma_c_i[rr]      = acc_vec_r[rr];
                  end
                end
                wait_start = WAIT_FMA;
              end
            end
            default: ;
          endcase
        end

        ST_PACK: begin
          next_state = ST_DONE;
        end

        ST_DONE: begin
          if (rsp_ready_i) next_state = ST_IDLE;
        end

        default: next_state = ST_IDLE;
      endcase
    end

    // Factor keeps priority.  Forward substitution uses a complete RHS batch
    // only when the primary context did not issue this cycle.  A returning
    // forward batch may chain its next column immediately, preserving the
    // original increasing-j operation order.
    fma_issue_forward = 1'b0;
    if ((state_r == ST_FACTOR) && !(|fma_v_i) && fwd_busy_r) begin
      if (fwd_rsp_done && (fwd_j_r + 1'b1 < fwd_next_row_r)) begin
        for (int rr = 0; rr < SOLVE_LANES; rr++) begin
          if (rr < req_nrhs_i) begin
            fma_v_i[rr]      = 1'b1;
            fma_active_d[rr] = 1'b1;
            fma_op_i[rr]     = 3'b010;
            fma_a_i[rr]      = L[fwd_next_row_r][fwd_j_r + 1'b1];
            fma_b_i[rr]      = B[fwd_j_r + 1'b1][rr];
            fma_c_i[rr]      = fma_z_o[rr];
          end
        end
        fma_issue_forward = 1'b1;
      end else if (!fwd_wait_r && !fwd_rsp_done) begin
        for (int rr = 0; rr < SOLVE_LANES; rr++) begin
          if (rr < req_nrhs_i) begin
            fma_v_i[rr]      = 1'b1;
            fma_active_d[rr] = 1'b1;
            fma_op_i[rr]     = 3'b010;
            fma_a_i[rr]      = L[fwd_next_row_r][fwd_j_r];
            fma_b_i[rr]      = B[fwd_j_r][rr];
            fma_c_i[rr]      = fwd_acc_r[rr];
          end
        end
        fma_issue_forward = 1'b1;
      end
    end
  end

  // ----------------------------------------------------------
  // Sequential logic
  // ----------------------------------------------------------
  always_ff @(posedge clk_i) begin
    if (reset_i) begin
      state_r       <= ST_IDLE;
      wait_kind_r   <= WAIT_NONE;
      wait_uop_r    <= UOP_NONE;
      uop_r         <= UOP_NONE;
      k_r           <= '0;
      diag_retire_base_r <= '0;
      i_r           <= '0;
      j_r           <= '0;
      r_r           <= '0;
      acc_r         <= '0;
      f0_r          <= '0;
      d_red_count_r <= '0;
      fma_active_r      <= '0;
      fwd_next_row_r    <= 3'd1;
      fwd_ready_row_r   <= '0;
      fwd_j_r           <= '0;
      fwd_busy_r        <= 1'b0;
      fwd_wait_r        <= 1'b0;
      fma_owner_fwd_0_r <= 1'b0;
      fma_owner_fwd_1_r <= 1'b0;
      fma_owner_fwd_2_r <= 1'b0;
      recip_pending_r  <= 1'b0;
      recip_k_r        <= '0;
      invD_valid_r     <= '0;
      fail_r        <= 1'b0;
      regularized_r <= 1'b0;
      nan_guard_r   <= 1'b0;
      min_pivot_r   <= '0;
      rsp_X_flat_o  <= '0;
      for (int rr = 0; rr < GBP_MAX_RHS; rr++) fwd_acc_r[rr] <= '0;
    end else begin
      state_r <= next_state;

      fma_owner_fwd_0_r <= fma_issue_forward && (|fma_v_i);
      fma_owner_fwd_1_r <= fma_owner_fwd_0_r;
      fma_owner_fwd_2_r <= fma_owner_fwd_1_r;

      if (state_r == ST_FACTOR) begin
        if (!fwd_busy_r && (fwd_next_row_r <= fwd_ready_row_r)
            && (fwd_next_row_r < d)) begin
          fwd_busy_r <= 1'b1;
          fwd_wait_r <= 1'b0;
          fwd_j_r <= '0;
          for (int rr = 0; rr < GBP_MAX_RHS; rr++) begin
            if (rr < req_nrhs_i) fwd_acc_r[rr] <= B[fwd_next_row_r][rr];
            else fwd_acc_r[rr] <= '0;
          end
        end
        if (fma_issue_forward) fwd_wait_r <= 1'b1;
        if (fwd_rsp_done) begin
          if (fwd_j_r + 1'b1 >= fwd_next_row_r) begin
            for (int rr = 0; rr < GBP_MAX_RHS; rr++) begin
              if (rr < req_nrhs_i) begin
                B[fwd_next_row_r][rr] <= fma_z_o[rr];
                if (is_nan_or_inf(fma_z_o[rr])) nan_guard_r <= 1'b1;
              end
            end
            fwd_next_row_r <= fwd_next_row_r + 1'b1;
            fwd_busy_r <= 1'b0;
            fwd_wait_r <= 1'b0;
          end else begin
            for (int rr = 0; rr < GBP_MAX_RHS; rr++) begin
              if (rr < req_nrhs_i) fwd_acc_r[rr] <= fma_z_o[rr];
            end
            fwd_j_r <= fwd_j_r + 1'b1;
            fwd_wait_r <= fma_issue_forward;
          end
        end
      end

      if (recip_pending_r && div_out_valid) begin
        invD[recip_k_r] <= div_z_o;
        invD_valid_r[recip_k_r] <= 1'b1;
        recip_pending_r <= 1'b0;
        if (is_nan_or_inf(div_z_o)) nan_guard_r <= 1'b1;
      end

      if (wait_start != WAIT_NONE) begin
        wait_kind_r  <= wait_start;
        wait_uop_r   <= (state_r == ST_REGULARIZE) ? UOP_REG_ADD : uop_r;
        fma_active_r   <= fma_active_d;
      end else if (fpu_wait_done) begin
        wait_kind_r  <= fma_chain_start ? WAIT_FMA : WAIT_NONE;
        wait_uop_r   <= fma_chain_start ? fma_chain_uop : UOP_NONE;
        fma_active_r <= fma_chain_start ? fma_active_d : '0;
        unique case (wait_uop_r)
          UOP_REG_ADD: begin
            for (int rr = 0; rr < GBP_MAX_RHS; rr++) begin
              if (rr < d) begin
                A[rr][rr] <= add_vec_z_o[rr];
                if (is_nan_or_inf(add_vec_z_o[rr])) nan_guard_r <= 1'b1;
              end
            end
            state_r <= ST_FACTOR;
            k_r     <= '0;
            i_r     <= '0;
            j_r     <= '0;
            acc_r   <= add_vec_z_o[0];
            uop_r   <= UOP_FACTOR_D_FINISH;
          end
          UOP_FACTOR_D_MUL1: begin
            for (int rr = 0; rr < SOLVE_LANES; rr++) begin
              if (rr < k_r) f0_vec_r[rr] <= fma_z_o[rr];
            end
            j_r           <= '0;
            d_red_count_r <= k_r[2:0];
            if (k_r <= 1) acc_r <= fma_z_o[0];
            uop_r         <= (k_r <= 1) ? UOP_FACTOR_D_FINISH : UOP_FACTOR_D_REDUCE;
          end
          UOP_FACTOR_D_MUL2: begin
            for (int rr = 0; rr < GBP_MAX_RHS; rr++) begin
              if (rr < k_r) f0_vec_r[rr] <= mul_vec_z_o[rr];
            end
            j_r           <= '0;
            d_red_count_r <= k_r[2:0];
            uop_r         <= UOP_FACTOR_D_REDUCE;
          end
          UOP_FACTOR_D_REDUCE: begin
            for (int rr = 0; rr < GBP_MAX_RHS; rr++) begin
              if (rr < (d_red_count_r >> 1)) f0_vec_r[rr] <= fma_z_o[rr];
            end
            if (d_red_count_r[0]) f0_vec_r[d_red_count_r >> 1] <= f0_vec_r[d_red_count_r - 1];
            d_red_count_r <= (d_red_count_r >> 1) + d_red_count_r[0];
            if (((d_red_count_r >> 1) + d_red_count_r[0]) <= 3'd1) begin
              acc_r <= fma_z_o[0];
              uop_r <= UOP_FACTOR_D_FINISH;
            end else begin
              uop_r <= UOP_FACTOR_D_REDUCE;
            end
          end
          UOP_FACTOR_D_SUB_SUM: begin
            acc_r <= add_z_o;
            j_r   <= '0;
            uop_r <= UOP_FACTOR_D_FINISH;
          end
          UOP_FACTOR_D_SUB: begin
            acc_r <= add_z_o;
            if (j_r + 1 < k_r) begin
              j_r   <= j_r + 1;
              uop_r <= UOP_FACTOR_D_SUB;
            end else begin
              j_r   <= '0;
              uop_r <= UOP_FACTOR_D_FINISH;
            end
          end
          UOP_FACTOR_D_RECIP: begin
            invD[k_r] <= div_z_o;
            invD_valid_r[k_r] <= 1'b1;
            if (is_nan_or_inf(div_z_o)) nan_guard_r <= 1'b1;
            j_r <= '0;
            if (k_r + 1 >= d) begin
              state_r <= ST_FORWARD;
              k_r     <= '0;
              i_r     <= '0;
              r_r     <= '0;
              uop_r   <= UOP_FORWARD_INIT;
            end else begin
              i_r   <= k_r + 1;
              uop_r <= UOP_FACTOR_L_COL_INIT;
            end
          end
          UOP_FACTOR_L_MUL1: begin
            f0_r  <= mul_z_o;
            uop_r <= UOP_FACTOR_L_MUL2;
          end
          UOP_FACTOR_L_MUL2: begin
            f0_r  <= mul_z_o;
            uop_r <= UOP_FACTOR_L_SUB;
          end
          UOP_FACTOR_L_SUB: begin
            acc_r <= add_z_o;
            j_r   <= j_r + 1;
            uop_r <= UOP_FACTOR_L_MUL1;
          end
          UOP_FACTOR_L_SCALE: begin
            L[i_r][k_r] <= mul_z_o;
            if (is_nan_or_inf(mul_z_o)) nan_guard_r <= 1'b1;
            uop_r <= UOP_FACTOR_L_FINISH;
          end
          UOP_FACTOR_LD_MUL: begin
            for (int rr = 0; rr < GBP_MAX_RHS; rr++) begin
              if (rr < k_r) LD[k_r][rr] <= mul_vec_z_o[rr];
            end
            uop_r <= UOP_FACTOR_L_COL_INIT;
          end
          UOP_FACTOR_L_COL_MUL1: begin
            for (int rr = 0; rr < SOLVE_LANES; rr++) begin
              if (k_r + 1 + rr < d) acc_vec_r[rr] <= fma_z_o[rr];
            end
            if (j_r + 1 >= k_r) begin
              uop_r <= UOP_FACTOR_L_COL_SCALE;
            end else begin
              j_r   <= j_r + 1;
              uop_r <= UOP_FACTOR_L_COL_MUL1;
            end
          end
          UOP_FACTOR_L_COL_MUL2: begin
            for (int rr = 0; rr < GBP_MAX_RHS; rr++) begin
              if (k_r + 1 + rr < d) f0_vec_r[rr] <= mul_vec_z_o[rr];
            end
            uop_r <= UOP_FACTOR_L_COL_SUB;
          end
          UOP_FACTOR_L_COL_SUB: begin
            for (int rr = 0; rr < GBP_MAX_RHS; rr++) begin
              if (k_r + 1 + rr < d) acc_vec_r[rr] <= add_vec_z_o[rr];
            end
            j_r   <= j_r + 1;
            uop_r <= UOP_FACTOR_L_COL_MUL1;
          end
          UOP_FACTOR_L_COL_SCALE: begin
            for (int rr = 0; rr < SOLVE_LANES; rr++) begin
              if (k_r + 1 + rr < d) begin
                L[k_r + 1 + rr][k_r]  <= fma_z_o[rr];
                LD[k_r + 1 + rr][k_r] <= acc_vec_r[rr];
                if (is_nan_or_inf(fma_z_o[rr])) nan_guard_r <= 1'b1;
              end
            end
            fwd_ready_row_r <= k_r + 1'b1;
            if (k_r + 1 < d) begin
              k_r   <= k_r + 1;
              i_r   <= k_r + 2;
              j_r   <= '0;
              acc_r <= A[k_r + 1][k_r + 1];
              uop_r <= UOP_FACTOR_D_MUL1;
            end else begin
              state_r <= ST_FORWARD;
              k_r     <= '0;
              i_r     <= '0;
              r_r     <= '0;
              uop_r   <= UOP_FORWARD_INIT;
            end
          end
          UOP_FORWARD_MUL: begin
            if (j_r + 1 >= i_r) begin
              for (int rr = 0; rr < GBP_MAX_RHS; rr++) begin
                if (rr < req_nrhs_i) begin
                  B[i_r][rr] <= fma_z_o[rr];
                  if (is_nan_or_inf(fma_z_o[rr])) nan_guard_r <= 1'b1;
                end
                if (i_r + 1 < d) begin
                  if (rr < req_nrhs_i) acc_vec_r[rr] <= B[i_r + 1][rr];
                  else acc_vec_r[rr] <= '0;
                end
              end
              if (i_r + 1 < d) begin
                i_r   <= i_r + 1;
                j_r   <= '0;
                uop_r <= UOP_FORWARD_MUL;
              end else begin
                state_r <= ST_DIAG;
                k_r     <= '0;
                diag_retire_base_r <= '0;
                i_r     <= '0;
                uop_r   <= UOP_DIAG_SCALE;
              end
            end else begin
              for (int rr = 0; rr < SOLVE_LANES; rr++) begin
                if (rr < req_nrhs_i) acc_vec_r[rr] <= fma_z_o[rr];
              end
              j_r   <= j_r + 1;
              uop_r <= UOP_FORWARD_MUL;
            end
          end
          UOP_BACKWARD_MUL: begin
            if (j_r == i_r + 1) begin
              for (int rr = 0; rr < GBP_MAX_RHS; rr++) begin
                if (rr < req_nrhs_i) begin
                  B[i_r][rr] <= fma_z_o[rr];
                  if (is_nan_or_inf(fma_z_o[rr])) nan_guard_r <= 1'b1;
                end
                if (i_r != 0) begin
                  if (rr < req_nrhs_i) acc_vec_r[rr] <= B[i_r - 1][rr];
                  else acc_vec_r[rr] <= '0;
                end
              end
              if (i_r != 0) begin
                i_r   <= i_r - 1;
                j_r   <= d - 1;
                uop_r <= UOP_BACKWARD_MUL;
              end else begin
                state_r <= ST_PACK;
                uop_r   <= UOP_NONE;
              end
            end else begin
              for (int rr = 0; rr < SOLVE_LANES; rr++) begin
                if (rr < req_nrhs_i) acc_vec_r[rr] <= fma_z_o[rr];
              end
              j_r   <= j_r - 1;
              uop_r <= UOP_BACKWARD_MUL;
            end
          end
          default: ;
        endcase
      end else begin
        unique case (state_r)
          ST_IDLE: begin
            if (req_valid_i && req_ready_o) begin
              automatic int packed_idx;
              packed_idx = 0;
              k_r           <= '0;
              i_r           <= '0;
              j_r           <= '0;
              r_r           <= '0;
              d_red_count_r <= '0;
              uop_r         <= UOP_NONE;
              wait_kind_r   <= WAIT_NONE;
              wait_uop_r    <= UOP_NONE;
              recip_pending_r <= 1'b0;
              recip_k_r       <= '0;
              invD_valid_r <= '0;
              fwd_next_row_r <= 3'd1;
              fwd_ready_row_r <= '0;
              fwd_j_r <= '0;
              fwd_busy_r <= 1'b0;
              fwd_wait_r <= 1'b0;
              fma_owner_fwd_0_r <= 1'b0;
              fma_owner_fwd_1_r <= 1'b0;
              fma_owner_fwd_2_r <= 1'b0;
              fail_r        <= 1'b0;
              regularized_r <= req_regularize_en_i;
              nan_guard_r   <= 1'b0;
              min_pivot_r   <= '0;
              for (int ii = 0; ii < GBP_MAX_VAR_DIM; ii++) begin
                for (int jj = 0; jj < GBP_MAX_VAR_DIM; jj++) begin
                  if (ii < d && jj < d && jj >= ii) begin
                    A[ii][jj] <= req_A_flat_i[packed_idx*32+:32];
                    A[jj][ii] <= req_A_flat_i[packed_idx*32+:32];
                    if (is_nan_or_inf(req_A_flat_i[packed_idx*32+:32])) nan_guard_r <= 1'b1;
                    packed_idx = packed_idx + 1;
                  end else if (ii < d && jj < d && jj < ii) begin
                    // Symmetric entry is assigned by the jj >= ii case.
                  end else begin
                    A[ii][jj] <= '0;
                  end
                end
              end
              for (int ii = 0; ii < GBP_MAX_VAR_DIM; ii++) begin
                for (int rr = 0; rr < GBP_MAX_RHS; rr++) begin
                  if (ii < d && rr < req_nrhs_i) B[ii][rr] <= req_B_flat_i[(ii*GBP_MAX_RHS+rr)*32+:32];
                  else B[ii][rr] <= '0;
                end
              end
            end
          end

          ST_LOAD_A: begin
            automatic int packed_idx;
            packed_idx = 0;
            for (int ii = 0; ii < GBP_MAX_VAR_DIM; ii++) begin
              for (int jj = 0; jj < GBP_MAX_VAR_DIM; jj++) begin
                if (ii < d && jj < d && jj >= ii) begin
                  A[ii][jj] <= req_A_flat_i[packed_idx*32+:32];
                  A[jj][ii] <= req_A_flat_i[packed_idx*32+:32];
                  if (is_nan_or_inf(req_A_flat_i[packed_idx*32+:32])) nan_guard_r <= 1'b1;
                  packed_idx = packed_idx + 1;
                end else if (ii < d && jj < d && jj < ii) begin
                  // Symmetric entry is assigned by the jj >= ii case.
                end else begin
                  A[ii][jj] <= '0;
                end
              end
            end
            k_r <= '0;
            i_r <= '0;
            j_r <= '0;
          end

          ST_LOAD_B: begin
            for (int ii = 0; ii < GBP_MAX_VAR_DIM; ii++) begin
              for (int rr = 0; rr < GBP_MAX_RHS; rr++) begin
                if (ii < d && rr < req_nrhs_i) B[ii][rr] <= req_B_flat_i[(ii*GBP_MAX_RHS+rr)*32+:32];
                else B[ii][rr] <= '0;
              end
            end
          end

          ST_REGULARIZE: begin
            if (!req_regularize_en_i) begin
              k_r   <= '0;
              i_r   <= '0;
              j_r   <= '0;
              acc_r <= A[0][0];
              uop_r <= UOP_FACTOR_D_FINISH;
            end else if (wait_start == WAIT_REG_VEC_ADD) begin
              uop_r <= UOP_REG_ADD;
            end
          end

          ST_FACTOR: begin
            unique case (uop_r)
              UOP_FACTOR_D_INIT: begin
                acc_r <= A[k_r][k_r];
                j_r   <= '0;
                uop_r <= UOP_FACTOR_D_MUL1;
              end
              UOP_FACTOR_D_MUL1: begin
                if (j_r >= k_r) uop_r <= UOP_FACTOR_D_FINISH;
              end
              UOP_FACTOR_D_REDUCE: begin
                if (d_red_count_r <= 3'd1) uop_r <= UOP_FACTOR_D_FINISH;
              end
              UOP_FACTOR_D_FINISH: begin
                if (recip_launch) begin
                  D[k_r] <= acc_r;
                  invD_valid_r[k_r] <= 1'b0;
                  recip_pending_r <= 1'b1;
                  recip_k_r       <= k_r[2:0];
                  if (!fp32_abs_gt(acc_r, req_pivot_eps_i)) fail_r <= 1'b1;
                  else if (min_pivot_r == '0 || acc_r < min_pivot_r) min_pivot_r <= acc_r;
                  if (is_nan_or_inf(acc_r)) nan_guard_r <= 1'b1;
                  if (k_r + 1 >= d) begin
                    uop_r <= UOP_FACTOR_D_RECIP_WAIT;
                  end else begin
                    i_r   <= k_r + 1;
                    j_r   <= '0;
                    uop_r <= UOP_FACTOR_L_COL_INIT;
                  end
                end
              end
              UOP_FACTOR_D_RECIP: begin
                if (recip_launch) begin
                  recip_pending_r <= 1'b1;
                  recip_k_r       <= k_r[2:0];
                  if (k_r + 1 >= d) begin
                    uop_r <= UOP_FACTOR_D_RECIP_WAIT;
                  end else begin
                    i_r   <= k_r + 1;
                    j_r   <= '0;
                    uop_r <= UOP_FACTOR_L_COL_INIT;
                  end
                end
              end
              UOP_FACTOR_D_RECIP_WAIT: begin
                if ((!recip_pending_r || (div_out_valid && recip_k_r == k_r[2:0]))
                    && !fwd_busy_r && !fwd_wait_r
                    && (fwd_next_row_r >= d)) begin
                  state_r <= ST_DIAG;
                  k_r     <= '0;
                  diag_retire_base_r <= '0;
                  i_r     <= '0;
                  r_r     <= '0;
                  uop_r   <= UOP_DIAG_SCALE;
                end
              end
              UOP_FACTOR_L_INIT: begin
                acc_r <= A[i_r][k_r];
                j_r   <= '0;
                uop_r <= UOP_FACTOR_L_MUL1;
              end
              UOP_FACTOR_L_COL_INIT: begin
                for (int rr = 0; rr < GBP_MAX_RHS; rr++) begin
                  if (k_r + 1 + rr < d) acc_vec_r[rr] <= A[k_r + 1 + rr][k_r];
                  else acc_vec_r[rr] <= '0;
                end
                j_r               <= '0;
                uop_r             <= (k_r == 0) ? UOP_FACTOR_L_COL_SCALE : UOP_FACTOR_L_COL_MUL1;
              end
              UOP_FACTOR_L_COL_MUL1: begin
                if (j_r >= k_r) uop_r <= UOP_FACTOR_L_COL_SCALE;
              end
              UOP_FACTOR_L_MUL1: begin
                if (j_r >= k_r) uop_r <= UOP_FACTOR_L_SCALE;
              end
              UOP_FACTOR_L_FINISH: begin
                j_r <= '0;
                if (i_r + 1 < d) begin
                  i_r   <= i_r + 1;
                  uop_r <= UOP_FACTOR_L_INIT;
                end else if (k_r + 1 < d) begin
                  k_r   <= k_r + 1;
                  i_r   <= k_r + 2;
                  uop_r <= UOP_FACTOR_D_INIT;
                end else begin
                  state_r <= ST_FORWARD;
                  k_r     <= '0;
                  i_r     <= '0;
                  r_r     <= '0;
                  uop_r   <= UOP_FORWARD_INIT;
                end
              end
              default: ;
            endcase
          end

          ST_FORWARD: begin
            unique case (uop_r)
              UOP_FORWARD_INIT: begin
                if (i_r == 0 && d > 1) begin
                  for (int rr = 0; rr < GBP_MAX_RHS; rr++) begin
                    if (rr < req_nrhs_i) acc_vec_r[rr] <= B[1][rr];
                    else acc_vec_r[rr] <= '0;
                  end
                  i_r   <= 3'd1;
                  j_r   <= '0;
                  uop_r <= UOP_FORWARD_MUL;
                end else if (i_r == 0) begin
                  state_r <= ST_DIAG;
                  k_r     <= '0;
                  diag_retire_base_r <= '0;
                  uop_r   <= UOP_DIAG_SCALE;
                end else begin
                  for (int rr = 0; rr < GBP_MAX_RHS; rr++) begin
                    if (rr < req_nrhs_i) acc_vec_r[rr] <= B[i_r][rr];
                    else acc_vec_r[rr] <= '0;
                  end
                  j_r   <= '0;
                  uop_r <= UOP_FORWARD_MUL;
                end
              end
              UOP_FORWARD_MUL: begin
                if (j_r >= i_r) uop_r <= UOP_FORWARD_FINISH;
              end
              UOP_FORWARD_FINISH: begin
                for (int rr = 0; rr < GBP_MAX_RHS; rr++) begin
                  if (rr < req_nrhs_i) begin
                    B[i_r][rr] <= acc_vec_r[rr];
                    if (is_nan_or_inf(acc_vec_r[rr])) nan_guard_r <= 1'b1;
                  end
                end
                r_r <= '0;
                if (i_r + 1 < d) begin
                  i_r   <= i_r + 1;
                  uop_r <= UOP_FORWARD_INIT;
                end else begin
                  state_r <= ST_DIAG;
                  k_r     <= '0;
                  diag_retire_base_r <= '0;
                  i_r     <= '0;
                  uop_r   <= UOP_DIAG_SCALE;
                end
              end
              default: ;
            endcase
          end

          ST_DIAG: begin
            if (uop_r == UOP_DIAG_SCALE && k_r < dim_product(d, req_nrhs_i)) begin
              k_r <= k_r + SOLVE_LANES;
            end
            if (uop_r == UOP_DIAG_SCALE && fma_v_o[0]) begin
              for (int ll = 0; ll < SOLVE_LANES; ll++) begin
                automatic int task_idx = diag_retire_base_r + ll;
                automatic int row_idx = 0;
                automatic int rhs_idx = task_idx;
                for (int scan_row = 1; scan_row < GBP_MAX_VAR_DIM; scan_row++) begin
                  if (task_idx >= rhs_row_base(scan_row, req_nrhs_i)) begin
                    row_idx = scan_row;
                    rhs_idx = task_idx - rhs_row_base(scan_row, req_nrhs_i);
                  end
                end
                if (task_idx < dim_product(d, req_nrhs_i)) begin
                  B[row_idx][rhs_idx] <= fma_z_o[ll];
                  if (is_nan_or_inf(fma_z_o[ll])) nan_guard_r <= 1'b1;
                end
              end
              diag_retire_base_r <= diag_retire_base_r + SOLVE_LANES;
            end
            if (uop_r == UOP_DIAG_SCALE && fma_v_o[0]
                && diag_retire_base_r + SOLVE_LANES >= dim_product(d, req_nrhs_i)) begin
              r_r     <= '0;
              k_r     <= '0;
              state_r <= ST_BACKWARD;
              i_r     <= d - 1;
              uop_r   <= UOP_BACKWARD_INIT;
            end
          end

          ST_BACKWARD: begin
            unique case (uop_r)
              UOP_BACKWARD_INIT: begin
                if (i_r + 1 >= d && i_r != 0) begin
                  for (int rr = 0; rr < GBP_MAX_RHS; rr++) begin
                    if (rr < req_nrhs_i) acc_vec_r[rr] <= B[i_r - 1][rr];
                    else acc_vec_r[rr] <= '0;
                  end
                  i_r   <= i_r - 1;
                  j_r   <= d - 1;
                  uop_r <= UOP_BACKWARD_MUL;
                end else if (i_r + 1 >= d) begin
                  state_r <= ST_PACK;
                  uop_r   <= UOP_NONE;
                end else begin
                  for (int rr = 0; rr < GBP_MAX_RHS; rr++) begin
                    if (rr < req_nrhs_i) acc_vec_r[rr] <= B[i_r][rr];
                    else acc_vec_r[rr] <= '0;
                  end
                  j_r   <= d - 1;
                  uop_r <= UOP_BACKWARD_MUL;
                end
              end
              UOP_BACKWARD_MUL: begin
                if (!(j_r > i_r && j_r < d)) uop_r <= UOP_BACKWARD_FINISH;
              end
              UOP_BACKWARD_FINISH: begin
                for (int rr = 0; rr < GBP_MAX_RHS; rr++) begin
                  if (rr < req_nrhs_i) begin
                    B[i_r][rr] <= acc_vec_r[rr];
                    if (is_nan_or_inf(acc_vec_r[rr])) nan_guard_r <= 1'b1;
                  end
                end
                r_r <= '0;
                if (i_r != 0) begin
                  i_r   <= i_r - 1;
                  uop_r <= UOP_BACKWARD_INIT;
                end else begin
                  state_r <= ST_PACK;
                  uop_r   <= UOP_NONE;
                end
              end
              default: ;
            endcase
          end

          ST_PACK: begin
            for (int ii = 0; ii < GBP_MAX_VAR_DIM; ii++) begin
              for (int rr = 0; rr < GBP_MAX_RHS; rr++) begin
                if (ii < d && rr < req_nrhs_i) rsp_X_flat_o[(ii*GBP_MAX_RHS+rr)*32+:32] <= B[ii][rr];
                else rsp_X_flat_o[(ii*GBP_MAX_RHS+rr)*32+:32] <= '0;
              end
            end
          end

          default: ;
        endcase
      end
    end
  end

  // ----------------------------------------------------------
  // Output assignments
  // ----------------------------------------------------------
  assign req_ready_o = (state_r == ST_IDLE);
  assign rsp_valid_o = (state_r == ST_DONE);
  assign rsp_dim_o = req_dim_i;
  assign rsp_nrhs_o = req_nrhs_i;
  assign rsp_fail_o = fail_r;
  assign rsp_regularized_o = regularized_r;
  assign rsp_nan_guard_o = nan_guard_r;
  assign rsp_min_pivot_o = min_pivot_r;

endmodule

// ----------------------------------------------------------
// FP32 fused multiply-add wrapper around HardFloat mulAddRecFN.
// op_i follows HardFloat mulAddRecFN op[1:0]:
//   3'b000: (a * b) + c
//   3'b010: c - (a * b)
// With pipelineStages={1,1}, v_o is delayed by two cycles.
// ----------------------------------------------------------
module fp32_fma_pipe (
    input  logic        clk_i,
    input  logic        reset_i,
    input  logic        v_i,
    input  logic [2:0]  op_i,
    input  logic [31:0] a_i,
    input  logic [31:0] b_i,
    input  logic [31:0] c_i,
    output logic        ready_and_o,
    output logic        v_o,
    output logic [31:0] z_o
);
  localparam int FP_E = 8;
  localparam int FP_M = 24;

  logic [32:0] rec_a, rec_b, rec_c, rec_z;
  logic [4:0]  exception_flags;
  logic [31:0] out_imul;
  logic [1:0]  v_pipe_r;

  assign ready_and_o = 1'b1;

  fNToRecFN #(.expWidth(FP_E), .sigWidth(FP_M)) u_rec_a (.in(a_i), .out(rec_a));
  fNToRecFN #(.expWidth(FP_E), .sigWidth(FP_M)) u_rec_b (.in(b_i), .out(rec_b));
  fNToRecFN #(.expWidth(FP_E), .sigWidth(FP_M)) u_rec_c (.in(c_i), .out(rec_c));

  mulAddRecFN #(
      .expWidth(FP_E),
      .sigWidth(FP_M),
      .pipelineStages('{1, 1}),
      .imulEn(1'b0)
  ) u_fma (
      .clock(clk_i),
      .control(`flControl_default),
      .op(op_i),
      .a(rec_a),
      .b(rec_b),
      .c(rec_c),
      .roundingMode(3'b000),
      .out(rec_z),
      .exceptionFlags(exception_flags),
      .out_imul(out_imul)
  );

  recFNToFN #(.expWidth(FP_E), .sigWidth(FP_M)) u_unrec (.in(rec_z), .out(z_o));

  always_ff @(posedge clk_i) begin
    if (reset_i) v_pipe_r <= '0;
    else v_pipe_r <= {v_pipe_r[0], v_i};
  end

  assign v_o = v_pipe_r[1];
endmodule
