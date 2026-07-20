// Fixed-shape canonical construction for one 2-by-9 BA observation.
// Production uses the per-PE shared FMA/div fabric.  Twelve contexts keep
// independent eta/Lambda outputs in flight without changing per-output order.
`include "HardFloat_consts.vi"
`include "HardFloat_specialize.vi"

module ba_canonical_builder
  import gbp_op_pkg::*;
#(
  parameter bit EXTERNAL_ARITH_P = 1'b0
)(
  input logic clk_i, input logic reset_i,
  input logic start_valid_i, output logic start_ready_o,
  input logic [2*9*32-1:0] start_jacobian_flat_i,
  input logic [9*32-1:0] start_state_flat_i,
  input logic [2*32-1:0] start_residual_flat_i,
  input fp32_t start_variance_i,
  input logic start_defer_variance_i,
  input logic variance_valid_i,
  output logic variance_ready_o,
  input fp32_t variance_i,
  output logic result_valid_o, input logic result_ready_i,
  output logic [9*32-1:0] result_eta_flat_o,
  output logic [9*9*32-1:0] result_lambda_flat_o,
  output logic result_fail_o,

  output logic [11:0] ext_fma_valid_o,
  input logic [11:0] ext_fma_ready_i,
  output logic [12*3-1:0] ext_fma_op_flat_o,
  output logic [12*32-1:0] ext_fma_a_flat_o,
  output logic [12*32-1:0] ext_fma_b_flat_o,
  output logic [12*32-1:0] ext_fma_c_flat_o,
  output logic [12*4-1:0] ext_fma_tag_flat_o,
  input logic [11:0] ext_fma_valid_i,
  input logic [12*32-1:0] ext_fma_z_flat_i,
  input logic [12*4-1:0] ext_fma_tag_flat_i,
  output logic ext_div_valid_o, input logic ext_div_ready_i,
  output fp32_t ext_div_a_o, output fp32_t ext_div_b_o,
  input logic ext_div_valid_i, input fp32_t ext_div_z_i
);
  localparam int CONTEXTS = 12;
  localparam int OUTPUT_COUNT = 54;
  localparam fp32_t FP_ZERO = 32'h00000000;
  localparam fp32_t FP_ONE = 32'h3f800000;

  typedef enum logic [3:0] {
    ST_IDLE, ST_G_PRODUCT, ST_G_REDUCE0, ST_G_REDUCE1,
    ST_G_REDUCE2, ST_G_REDUCE3,
    ST_RAW_RUN, ST_INV_ISSUE, ST_INV_WAIT, ST_SCALE_RUN, ST_DONE
  } state_e;
  typedef enum logic [2:0] {
    CTX_FREE, CTX_S0_READY, CTX_S0_WAIT, CTX_S1_READY,
    CTX_S1_WAIT, CTX_S2_READY, CTX_S2_WAIT
  } ctx_state_e;

  state_e state_r;
  fp32_t jacobian_r [0:1][0:8], state_vec_r [0:8], residual_r [0:1];
  fp32_t g_r [0:1], eta_r [0:8];
  fp32_t g_product_r [0:1][0:8], g_reduce0_r [0:1][0:4];
  fp32_t g_reduce1_r [0:1][0:1], g_reduce2_r [0:1];
  fp32_t lambda_r [0:8][0:8];
  fp32_t raw_output_r [0:OUTPUT_COUNT-1];
  fp32_t variance_r, inv_variance_r;
  logic g_product_row_r;
  logic [11:0] g_issue_pending_r;
  logic [3:0] g_response_count_r, g_response_seen;
  logic [5:0] next_output_r, result_count_r;
  logic fail_r, variance_available_r;

  ctx_state_e ctx_state_r [CONTEXTS];
  logic [5:0] ctx_output_r [CONTEXTS];
  fp32_t ctx_partial_r [CONTEXTS];

  logic [11:0] fma_req_valid, fma_req_ready, fma_rsp_valid;
  logic [2:0] fma_req_op [CONTEXTS];
  fp32_t fma_req_a [CONTEXTS], fma_req_b [CONTEXTS], fma_req_c [CONTEXTS];
  fp32_t fma_rsp_z [CONTEXTS];
  logic [3:0] fma_req_tag [CONTEXTS], fma_rsp_tag [CONTEXTS];
  logic [CONTEXTS-1:0] ctx_rsp_valid;
  fp32_t ctx_rsp_z [CONTEXTS];
  logic div_req_valid, div_req_ready, div_rsp_valid;
  fp32_t div_rsp_z;

  function automatic logic positive_finite(input fp32_t value);
    positive_finite = !value[31] && (value[30:0] != '0)
                    && (value[30:23] != 8'hff);
  endfunction
  function automatic logic finite(input fp32_t value);
    finite = (value[30:23] != 8'hff);
  endfunction
  function automatic int output_row(input int index);
    int count;
    begin
      output_row = index;
      if (index >= 9) begin
        count = 9;
        for (int row = 0; row < 9; row++) begin
          for (int col = row; col < 9; col++) begin
            if (count == index) output_row = row;
            count++;
          end
        end
      end
    end
  endfunction
  function automatic int output_col(input int index);
    int count;
    begin
      output_col = 0;
      if (index >= 9) begin
        count = 9;
        for (int row = 0; row < 9; row++) begin
          for (int col = row; col < 9; col++) begin
            if (count == index) output_col = col;
            count++;
          end
        end
      end
    end
  endfunction

  task automatic store_output(input logic [5:0] index, input fp32_t value);
    case (index)
      0: eta_r[0] <= value; 1: eta_r[1] <= value;
      2: eta_r[2] <= value; 3: eta_r[3] <= value;
      4: eta_r[4] <= value; 5: eta_r[5] <= value;
      6: eta_r[6] <= value; 7: eta_r[7] <= value;
      8: eta_r[8] <= value;
      9: begin lambda_r[0][0] <= value; end
      10: begin lambda_r[0][1] <= value; lambda_r[1][0] <= value; end
      11: begin lambda_r[0][2] <= value; lambda_r[2][0] <= value; end
      12: begin lambda_r[0][3] <= value; lambda_r[3][0] <= value; end
      13: begin lambda_r[0][4] <= value; lambda_r[4][0] <= value; end
      14: begin lambda_r[0][5] <= value; lambda_r[5][0] <= value; end
      15: begin lambda_r[0][6] <= value; lambda_r[6][0] <= value; end
      16: begin lambda_r[0][7] <= value; lambda_r[7][0] <= value; end
      17: begin lambda_r[0][8] <= value; lambda_r[8][0] <= value; end
      18: begin lambda_r[1][1] <= value; end
      19: begin lambda_r[1][2] <= value; lambda_r[2][1] <= value; end
      20: begin lambda_r[1][3] <= value; lambda_r[3][1] <= value; end
      21: begin lambda_r[1][4] <= value; lambda_r[4][1] <= value; end
      22: begin lambda_r[1][5] <= value; lambda_r[5][1] <= value; end
      23: begin lambda_r[1][6] <= value; lambda_r[6][1] <= value; end
      24: begin lambda_r[1][7] <= value; lambda_r[7][1] <= value; end
      25: begin lambda_r[1][8] <= value; lambda_r[8][1] <= value; end
      26: begin lambda_r[2][2] <= value; end
      27: begin lambda_r[2][3] <= value; lambda_r[3][2] <= value; end
      28: begin lambda_r[2][4] <= value; lambda_r[4][2] <= value; end
      29: begin lambda_r[2][5] <= value; lambda_r[5][2] <= value; end
      30: begin lambda_r[2][6] <= value; lambda_r[6][2] <= value; end
      31: begin lambda_r[2][7] <= value; lambda_r[7][2] <= value; end
      32: begin lambda_r[2][8] <= value; lambda_r[8][2] <= value; end
      33: begin lambda_r[3][3] <= value; end
      34: begin lambda_r[3][4] <= value; lambda_r[4][3] <= value; end
      35: begin lambda_r[3][5] <= value; lambda_r[5][3] <= value; end
      36: begin lambda_r[3][6] <= value; lambda_r[6][3] <= value; end
      37: begin lambda_r[3][7] <= value; lambda_r[7][3] <= value; end
      38: begin lambda_r[3][8] <= value; lambda_r[8][3] <= value; end
      39: begin lambda_r[4][4] <= value; end
      40: begin lambda_r[4][5] <= value; lambda_r[5][4] <= value; end
      41: begin lambda_r[4][6] <= value; lambda_r[6][4] <= value; end
      42: begin lambda_r[4][7] <= value; lambda_r[7][4] <= value; end
      43: begin lambda_r[4][8] <= value; lambda_r[8][4] <= value; end
      44: begin lambda_r[5][5] <= value; end
      45: begin lambda_r[5][6] <= value; lambda_r[6][5] <= value; end
      46: begin lambda_r[5][7] <= value; lambda_r[7][5] <= value; end
      47: begin lambda_r[5][8] <= value; lambda_r[8][5] <= value; end
      48: begin lambda_r[6][6] <= value; end
      49: begin lambda_r[6][7] <= value; lambda_r[7][6] <= value; end
      50: begin lambda_r[6][8] <= value; lambda_r[8][6] <= value; end
      51: begin lambda_r[7][7] <= value; end
      52: begin lambda_r[7][8] <= value; lambda_r[8][7] <= value; end
      53: begin lambda_r[8][8] <= value; end
      default: begin end
    endcase
  endtask

  assign start_ready_o = (state_r == ST_IDLE);
  assign result_valid_o = (state_r == ST_DONE);
  assign result_fail_o = fail_r;
  assign variance_ready_o = (state_r != ST_IDLE) && (state_r != ST_DONE)
                         && !variance_available_r;
  assign ext_div_valid_o = div_req_valid;
  assign ext_div_a_o = FP_ONE;
  assign ext_div_b_o = variance_r;

  always_comb begin
    result_eta_flat_o = '0;
    result_lambda_flat_o = '0;
    for (int row = 0; row < 9; row++) begin
      result_eta_flat_o[row*32 +: 32] = eta_r[row];
      for (int col = 0; col < 9; col++)
        result_lambda_flat_o[(row*9+col)*32 +: 32] = lambda_r[row][col];
    end
  end

  always_comb begin
    ctx_rsp_valid = '0;
    for (int ctxt = 0; ctxt < CONTEXTS; ctxt++) ctx_rsp_z[ctxt] = FP_ZERO;
    for (int response = 0; response < CONTEXTS; response++) begin
      for (int ctxt = 0; ctxt < CONTEXTS; ctxt++) begin
        if (fma_rsp_valid[response] && (fma_rsp_tag[response] == ctxt)) begin
          ctx_rsp_valid[ctxt] = 1'b1;
          ctx_rsp_z[ctxt] = fma_rsp_z[response];
        end
      end
    end
  end

  always_comb begin
    g_response_seen = '0;
    if (state_r inside {ST_G_PRODUCT, ST_G_REDUCE0, ST_G_REDUCE1,
                        ST_G_REDUCE2, ST_G_REDUCE3}) begin
      for (int response = 0; response < CONTEXTS; response++)
        if (fma_rsp_valid[response]) g_response_seen = g_response_seen + 1'b1;
    end
  end

  always_comb begin
    fma_req_valid = '0;
    for (int slot = 0; slot < CONTEXTS; slot++) begin
      fma_req_op[slot] = 3'b000;
      fma_req_a[slot] = FP_ZERO;
      fma_req_b[slot] = FP_ZERO;
      fma_req_c[slot] = FP_ZERO;
      fma_req_tag[slot] = 4'(slot);
    end

    if (state_r == ST_G_PRODUCT) begin
      for (int slot = 0; slot < 9; slot++) begin
        fma_req_valid[slot] = g_issue_pending_r[slot];
        fma_req_a[slot] = jacobian_r[g_product_row_r][slot];
        fma_req_b[slot] = state_vec_r[slot];
      end
    end else if (state_r == ST_G_REDUCE0) begin
      for (int slot = 0; slot < 10; slot++) begin
        int row;
        int pair;
        row = (slot >= 5) ? 1 : 0;
        pair = row ? slot-5 : slot;
        fma_req_valid[slot] = g_issue_pending_r[slot];
        fma_req_a[slot] = FP_ONE;
        if (pair < 4) begin
          fma_req_b[slot] = g_product_r[row][pair*2];
          fma_req_c[slot] = g_product_r[row][pair*2+1];
        end else begin
          fma_req_b[slot] = g_product_r[row][8];
          fma_req_c[slot] = residual_r[row];
        end
      end
    end else if (state_r == ST_G_REDUCE1) begin
      for (int slot = 0; slot < 4; slot++) begin
        int row;
        int pair;
        row = (slot >= 2) ? 1 : 0;
        pair = row ? slot-2 : slot;
        fma_req_valid[slot] = g_issue_pending_r[slot];
        fma_req_a[slot] = FP_ONE;
        fma_req_b[slot] = g_reduce0_r[row][pair*2];
        fma_req_c[slot] = g_reduce0_r[row][pair*2+1];
      end
    end else if (state_r == ST_G_REDUCE2) begin
      for (int slot = 0; slot < 2; slot++) begin
        fma_req_valid[slot] = g_issue_pending_r[slot];
        fma_req_a[slot] = FP_ONE;
        fma_req_b[slot] = g_reduce1_r[slot][0];
        fma_req_c[slot] = g_reduce1_r[slot][1];
      end
    end else if (state_r == ST_G_REDUCE3) begin
      for (int slot = 0; slot < 2; slot++) begin
        fma_req_valid[slot] = g_issue_pending_r[slot];
        fma_req_a[slot] = FP_ONE;
        fma_req_b[slot] = g_reduce2_r[slot];
        fma_req_c[slot] = g_reduce0_r[slot][4];
      end
    end else if ((state_r == ST_RAW_RUN) || (state_r == ST_SCALE_RUN)) begin
      for (int ctx = 0; ctx < CONTEXTS; ctx++) begin
        if (state_r == ST_RAW_RUN)
          fma_req_valid[ctx] = ctx_state_r[ctx] inside {CTX_S0_READY, CTX_S1_READY};
        else
          fma_req_valid[ctx] = (ctx_state_r[ctx] == CTX_S2_READY);
        case (ctx_state_r[ctx])
          CTX_S0_READY: begin
            fma_req_a[ctx] = jacobian_r[0][output_row(ctx_output_r[ctx])];
            fma_req_b[ctx] = (ctx_output_r[ctx] < 9)
                             ? g_r[0]
                             : jacobian_r[0][output_col(ctx_output_r[ctx])];
          end
          CTX_S1_READY: begin
            fma_req_a[ctx] = jacobian_r[1][output_row(ctx_output_r[ctx])];
            fma_req_b[ctx] = (ctx_output_r[ctx] < 9)
                             ? g_r[1]
                             : jacobian_r[1][output_col(ctx_output_r[ctx])];
            fma_req_c[ctx] = ctx_partial_r[ctx];
          end
          CTX_S2_READY: begin
            fma_req_a[ctx] = inv_variance_r;
            fma_req_b[ctx] = ctx_partial_r[ctx];
          end
          default: begin end
        endcase
      end
    end
  end

  always_comb begin
    ext_fma_valid_o = fma_req_valid;
    for (int slot = 0; slot < CONTEXTS; slot++) begin
      ext_fma_op_flat_o[slot*3 +: 3] = fma_req_op[slot];
      ext_fma_a_flat_o[slot*32 +: 32] = fma_req_a[slot];
      ext_fma_b_flat_o[slot*32 +: 32] = fma_req_b[slot];
      ext_fma_c_flat_o[slot*32 +: 32] = fma_req_c[slot];
      ext_fma_tag_flat_o[slot*4 +: 4] = fma_req_tag[slot];
    end
  end

  generate
    if (EXTERNAL_ARITH_P) begin : gen_external_arith
      assign fma_req_ready = ext_fma_ready_i;
      assign fma_rsp_valid = ext_fma_valid_i;
      for (genvar slot = 0; slot < CONTEXTS; slot++) begin : gen_ext_unpack
        assign fma_rsp_z[slot] = ext_fma_z_flat_i[slot*32 +: 32];
        assign fma_rsp_tag[slot] = ext_fma_tag_flat_i[slot*4 +: 4];
      end
      assign div_req_ready = ext_div_ready_i;
      assign div_rsp_valid = ext_div_valid_i;
      assign div_rsp_z = ext_div_z_i;
    end else begin : gen_local_arith
      assign fma_req_ready = '1;
      for (genvar slot = 0; slot < CONTEXTS; slot++) begin : gen_local_fma
        logic [3:0] tag0_r, tag1_r;
        fp32_fma_pipe u_fma (
          .clk_i(clk_i), .reset_i(reset_i), .v_i(fma_req_valid[slot]),
          .op_i(fma_req_op[slot]), .a_i(fma_req_a[slot]),
          .b_i(fma_req_b[slot]), .c_i(fma_req_c[slot]), .ready_and_o(),
          .v_o(fma_rsp_valid[slot]), .z_o(fma_rsp_z[slot])
        );
        always_ff @(posedge clk_i) begin
          if (reset_i) begin tag0_r <= '0; tag1_r <= '0; end
          else begin tag0_r <= fma_req_tag[slot]; tag1_r <= tag0_r; end
        end
        assign fma_rsp_tag[slot] = tag1_r;
      end
      logic local_div_ready;
      assign div_req_ready = local_div_ready;
      divSqrtFN #(.expWidth(8), .sigWidth(24), .bits_per_iter_p(2)) u_div (
        .nReset(~reset_i), .clock(clk_i), .control(`flControl_default),
        .inReady(local_div_ready), .inValid(div_req_valid && local_div_ready),
        .sqrtOp(1'b0), .a(FP_ONE), .b(variance_r), .roundingMode(3'b000),
        .outValid(div_rsp_valid), .sqrtOpOut(), .out(div_rsp_z),
        .exceptionFlags()
      );
    end
  endgenerate

  assign div_req_valid = (state_r == ST_INV_ISSUE) && variance_available_r;

  always_ff @(posedge clk_i) begin : canonical_control
    int completed;
    int refill;
    int ctx;
    if (reset_i) begin
      state_r <= ST_IDLE;
      variance_r <= FP_ZERO;
      inv_variance_r <= FP_ZERO;
      g_product_row_r <= 1'b0;
      g_issue_pending_r <= '0;
      g_response_count_r <= '0;
      next_output_r <= '0;
      result_count_r <= '0;
      fail_r <= 1'b0;
      variance_available_r <= 1'b0;
      for (int row = 0; row < 2; row++) begin
        residual_r[row] <= FP_ZERO;
        g_r[row] <= FP_ZERO;
        g_reduce2_r[row] <= FP_ZERO;
        for (int col = 0; col < 9; col++) begin
          jacobian_r[row][col] <= FP_ZERO;
          g_product_r[row][col] <= FP_ZERO;
        end
        for (int element = 0; element < 5; element++)
          g_reduce0_r[row][element] <= FP_ZERO;
        for (int element = 0; element < 2; element++)
          g_reduce1_r[row][element] <= FP_ZERO;
      end
      for (int row = 0; row < 9; row++) begin
        state_vec_r[row] <= FP_ZERO;
        eta_r[row] <= FP_ZERO;
        for (int col = 0; col < 9; col++) lambda_r[row][col] <= FP_ZERO;
      end
      for (int slot = 0; slot < CONTEXTS; slot++) begin
        ctx_state_r[slot] <= CTX_FREE;
        ctx_output_r[slot] <= '0;
        ctx_partial_r[slot] <= FP_ZERO;
      end
      for (int output_index = 0; output_index < OUTPUT_COUNT; output_index++)
        raw_output_r[output_index] <= FP_ZERO;
    end else begin
      for (int slot = 0; slot < CONTEXTS; slot++)
        if (fma_req_valid[slot] && fma_req_ready[slot]
            && (state_r inside {ST_G_PRODUCT, ST_G_REDUCE0, ST_G_REDUCE1,
                                ST_G_REDUCE2, ST_G_REDUCE3}))
          g_issue_pending_r[slot] <= 1'b0;
      if (g_response_seen != 0)
        g_response_count_r <= g_response_count_r + g_response_seen;
      case (state_r)
        ST_IDLE: if (start_valid_i && start_ready_o) begin
          variance_r <= start_variance_i;
          variance_available_r <= !start_defer_variance_i;
          fail_r <= !start_defer_variance_i && !positive_finite(start_variance_i);
          for (int row = 0; row < 2; row++) begin
            residual_r[row] <= start_residual_flat_i[row*32 +: 32];
            g_r[row] <= FP_ZERO;
            for (int col = 0; col < 9; col++)
              jacobian_r[row][col] <= start_jacobian_flat_i[(row*9+col)*32 +: 32];
          end
          for (int row = 0; row < 9; row++) begin
            state_vec_r[row] <= start_state_flat_i[row*32 +: 32];
            eta_r[row] <= FP_ZERO;
            for (int col = 0; col < 9; col++) lambda_r[row][col] <= FP_ZERO;
          end
          g_product_row_r <= 1'b0;
          g_issue_pending_r <= 12'h1ff;
          g_response_count_r <= '0;
          state_r <= (start_defer_variance_i || positive_finite(start_variance_i))
                   ? ST_G_PRODUCT : ST_DONE;
        end
        ST_G_PRODUCT: begin
          for (int rsp = 0; rsp < CONTEXTS; rsp++)
            if (fma_rsp_valid[rsp] && (fma_rsp_tag[rsp] < 4'd9))
              g_product_r[g_product_row_r][fma_rsp_tag[rsp]] <= fma_rsp_z[rsp];
          if ((g_response_count_r + g_response_seen) == 4'd9) begin
            g_response_count_r <= '0;
            if (!g_product_row_r) begin
              g_product_row_r <= 1'b1;
              g_issue_pending_r <= 12'h1ff;
            end else begin
              g_issue_pending_r <= 12'h3ff;
              state_r <= ST_G_REDUCE0;
            end
          end
        end
        ST_G_REDUCE0: begin
          for (int rsp = 0; rsp < CONTEXTS; rsp++) begin
            if (fma_rsp_valid[rsp] && (fma_rsp_tag[rsp] < 4'd10)) begin
              if (fma_rsp_tag[rsp] < 4'd5)
                g_reduce0_r[0][fma_rsp_tag[rsp]] <= fma_rsp_z[rsp];
              else
                g_reduce0_r[1][fma_rsp_tag[rsp]-4'd5] <= fma_rsp_z[rsp];
            end
          end
          if ((g_response_count_r + g_response_seen) == 4'd10) begin
            g_response_count_r <= '0;
            g_issue_pending_r <= 12'h00f;
            state_r <= ST_G_REDUCE1;
          end
        end
        ST_G_REDUCE1: begin
          for (int rsp = 0; rsp < CONTEXTS; rsp++) begin
            if (fma_rsp_valid[rsp] && (fma_rsp_tag[rsp] < 4'd4)) begin
              if (fma_rsp_tag[rsp] < 4'd2)
                g_reduce1_r[0][fma_rsp_tag[rsp]] <= fma_rsp_z[rsp];
              else
                g_reduce1_r[1][fma_rsp_tag[rsp]-4'd2] <= fma_rsp_z[rsp];
            end
          end
          if ((g_response_count_r + g_response_seen) == 4'd4) begin
            g_response_count_r <= '0;
            g_issue_pending_r <= 12'h003;
            state_r <= ST_G_REDUCE2;
          end
        end
        ST_G_REDUCE2: begin
          for (int rsp = 0; rsp < CONTEXTS; rsp++)
            if (fma_rsp_valid[rsp] && (fma_rsp_tag[rsp] < 4'd2))
              g_reduce2_r[fma_rsp_tag[rsp]] <= fma_rsp_z[rsp];
          if ((g_response_count_r + g_response_seen) == 4'd2) begin
            g_response_count_r <= '0;
            g_issue_pending_r <= 12'h003;
            state_r <= ST_G_REDUCE3;
          end
        end
        ST_G_REDUCE3: begin
          for (int rsp = 0; rsp < CONTEXTS; rsp++)
            if (fma_rsp_valid[rsp] && (fma_rsp_tag[rsp] < 4'd2))
              g_r[fma_rsp_tag[rsp]] <= fma_rsp_z[rsp];
          if ((g_response_count_r + g_response_seen) == 4'd2) begin
            g_response_count_r <= '0;
            g_issue_pending_r <= '0;
            next_output_r <= CONTEXTS;
            result_count_r <= '0;
            for (int slot = 0; slot < CONTEXTS; slot++) begin
              ctx_output_r[slot] <= 6'(slot);
              ctx_state_r[slot] <= CTX_S0_READY;
            end
            state_r <= ST_RAW_RUN;
          end
        end
        ST_INV_ISSUE: if (div_req_valid && div_req_ready) state_r <= ST_INV_WAIT;
        ST_INV_WAIT: if (div_rsp_valid) begin
          if (!finite(div_rsp_z)) begin
            fail_r <= 1'b1;
            state_r <= ST_DONE;
          end else begin
            inv_variance_r <= div_rsp_z;
            next_output_r <= CONTEXTS;
            result_count_r <= '0;
            for (int slot = 0; slot < CONTEXTS; slot++) begin
              ctx_output_r[slot] <= 6'(slot);
              ctx_partial_r[slot] <= raw_output_r[slot];
              ctx_state_r[slot] <= CTX_S2_READY;
            end
            state_r <= ST_SCALE_RUN;
          end
        end
        ST_RAW_RUN: begin
          for (int slot = 0; slot < CONTEXTS; slot++) begin
            if (fma_req_valid[slot] && fma_req_ready[slot]) begin
              case (ctx_state_r[slot])
                CTX_S0_READY: ctx_state_r[slot] <= CTX_S0_WAIT;
                CTX_S1_READY: ctx_state_r[slot] <= CTX_S1_WAIT;
                default: begin end
              endcase
            end
          end
          completed = 0;
          refill = 0;
          for (int ctxt = 0; ctxt < CONTEXTS; ctxt++) begin
            if (ctx_rsp_valid[ctxt]) begin
              case (ctx_state_r[ctxt])
                CTX_S0_WAIT: begin
                  ctx_partial_r[ctxt] <= ctx_rsp_z[ctxt];
                  ctx_state_r[ctxt] <= CTX_S1_READY;
                end
                CTX_S1_WAIT: begin
                  completed++;
                  raw_output_r[ctx_output_r[ctxt]] <= ctx_rsp_z[ctxt];
                  if (next_output_r + refill < OUTPUT_COUNT) begin
                    ctx_output_r[ctxt] <= next_output_r + refill;
                    ctx_state_r[ctxt] <= CTX_S0_READY;
                    refill++;
                  end else begin
                    ctx_state_r[ctxt] <= CTX_FREE;
                  end
                end
                default: begin end
              endcase
            end
          end
          if (refill != 0) next_output_r <= next_output_r + refill;
          if (completed != 0) begin
            result_count_r <= result_count_r + completed;
            if (result_count_r + completed >= OUTPUT_COUNT) begin
              for (int ctxt = 0; ctxt < CONTEXTS; ctxt++)
                ctx_state_r[ctxt] <= CTX_FREE;
              state_r <= ST_INV_ISSUE;
            end
          end
        end
        ST_SCALE_RUN: begin
          for (int slot = 0; slot < CONTEXTS; slot++)
            if (fma_req_valid[slot] && fma_req_ready[slot])
              ctx_state_r[slot] <= CTX_S2_WAIT;
          completed = 0;
          refill = 0;
          for (int ctxt = 0; ctxt < CONTEXTS; ctxt++) begin
            if (ctx_rsp_valid[ctxt] && (ctx_state_r[ctxt] == CTX_S2_WAIT)) begin
              completed++;
              store_output(ctx_output_r[ctxt], ctx_rsp_z[ctxt]);
              if (next_output_r + refill < OUTPUT_COUNT) begin
                ctx_output_r[ctxt] <= next_output_r + refill;
                ctx_partial_r[ctxt] <= raw_output_r[next_output_r + refill];
                ctx_state_r[ctxt] <= CTX_S2_READY;
                refill++;
              end else begin
                ctx_state_r[ctxt] <= CTX_FREE;
              end
            end
          end
          if (refill != 0) next_output_r <= next_output_r + refill;
          if (completed != 0) begin
            result_count_r <= result_count_r + completed;
            if (result_count_r + completed >= OUTPUT_COUNT) state_r <= ST_DONE;
          end
        end
        ST_DONE: if (result_ready_i) state_r <= ST_IDLE;
        default: state_r <= ST_IDLE;
      endcase
      if (variance_valid_i && variance_ready_o) begin
        variance_r <= variance_i;
        variance_available_r <= positive_finite(variance_i);
        if (!positive_finite(variance_i)) begin
          fail_r <= 1'b1;
          state_r <= ST_DONE;
        end
      end
    end
  end
endmodule
