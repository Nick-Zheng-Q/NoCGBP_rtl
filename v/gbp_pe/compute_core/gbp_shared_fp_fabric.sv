// One per-PE floating-point fabric shared by the common GBP core and BA.
// Native GBP requests have per-lane priority; BA uses every unclaimed lane.
`include "HardFloat_consts.vi"
`include "HardFloat_specialize.vi"

module gbp_shared_fp_fabric
  import gbp_op_pkg::*;
#(
  parameter int FMA_LANES = 12,
  parameter int PHYSICAL_FMA_LANES = 9,
  parameter int AUX_FMA_LANES = 8,
  parameter int BA_TAG_W = 8
)(
  input logic clk_i,
  input logic reset_i,

  input logic [FMA_LANES-1:0] core_fma_valid_i,
  input logic [2:0] core_fma_op_i [FMA_LANES],
  input fp32_t core_fma_a_i [FMA_LANES],
  input fp32_t core_fma_b_i [FMA_LANES],
  input fp32_t core_fma_c_i [FMA_LANES],
  output logic [FMA_LANES-1:0] core_fma_valid_o,
  output fp32_t core_fma_z_o [FMA_LANES],

  input logic [AUX_FMA_LANES-1:0] aux_fma_valid_i,
  output logic [AUX_FMA_LANES-1:0] aux_fma_ready_o,
  input logic [2:0] aux_fma_op_i [AUX_FMA_LANES],
  input fp32_t aux_fma_a_i [AUX_FMA_LANES],
  input fp32_t aux_fma_b_i [AUX_FMA_LANES],
  input fp32_t aux_fma_c_i [AUX_FMA_LANES],
  output logic [AUX_FMA_LANES-1:0] aux_fma_valid_o,
  output fp32_t aux_fma_z_o [AUX_FMA_LANES],

  input logic [FMA_LANES-1:0] ba_fma_valid_i,
  output logic [FMA_LANES-1:0] ba_fma_ready_o,
  input logic [2:0] ba_fma_op_i [FMA_LANES],
  input fp32_t ba_fma_a_i [FMA_LANES],
  input fp32_t ba_fma_b_i [FMA_LANES],
  input fp32_t ba_fma_c_i [FMA_LANES],
  input logic [BA_TAG_W-1:0] ba_fma_tag_i [FMA_LANES],
  output logic [FMA_LANES-1:0] ba_fma_valid_o,
  output fp32_t ba_fma_z_o [FMA_LANES],
  output logic [BA_TAG_W-1:0] ba_fma_tag_o [FMA_LANES],

  input logic core_div_valid_i,
  output logic core_div_ready_o,
  input logic core_div_sqrt_i,
  input fp32_t core_div_a_i,
  input fp32_t core_div_b_i,
  output logic core_div_valid_o,
  output fp32_t core_div_z_o,

  input logic ba_div_valid_i,
  output logic ba_div_ready_o,
  input logic ba_div_sqrt_i,
  input fp32_t ba_div_a_i,
  input fp32_t ba_div_b_i,
  input logic [BA_TAG_W-1:0] ba_div_tag_i,
  output logic ba_div_valid_o,
  output fp32_t ba_div_z_o,
  output logic [BA_TAG_W-1:0] ba_div_tag_o
);
  localparam int AUX_COUNT_W = $clog2(AUX_FMA_LANES + 1);
  localparam int BA_COUNT_W = $clog2(FMA_LANES + 1);
  localparam int FREE_COUNT_W = $clog2(PHYSICAL_FMA_LANES + 1);

  logic [PHYSICAL_FMA_LANES-1:0] selected_fma_valid;
  logic [2:0] selected_fma_op [PHYSICAL_FMA_LANES];
  fp32_t selected_fma_a [PHYSICAL_FMA_LANES];
  fp32_t selected_fma_b [PHYSICAL_FMA_LANES];
  fp32_t selected_fma_c [PHYSICAL_FMA_LANES];
  logic [PHYSICAL_FMA_LANES-1:0] fma_valid_r, fma_valid_o;
  logic [2:0] fma_op_r [PHYSICAL_FMA_LANES];
  fp32_t fma_a_r [PHYSICAL_FMA_LANES], fma_b_r [PHYSICAL_FMA_LANES];
  fp32_t fma_c_r [PHYSICAL_FMA_LANES], fma_z [PHYSICAL_FMA_LANES];
  logic [PHYSICAL_FMA_LANES-1:0] owner_ba_0_r, owner_ba_1_r;
  logic [PHYSICAL_FMA_LANES-1:0] owner_ba_2_r;
  logic [PHYSICAL_FMA_LANES-1:0] owner_aux_0_r, owner_aux_1_r;
  logic [PHYSICAL_FMA_LANES-1:0] owner_aux_2_r;
  logic [$clog2(AUX_FMA_LANES)-1:0] aux_lane_0_r [PHYSICAL_FMA_LANES];
  logic [$clog2(AUX_FMA_LANES)-1:0] aux_lane_1_r [PHYSICAL_FMA_LANES];
  logic [$clog2(AUX_FMA_LANES)-1:0] aux_lane_2_r [PHYSICAL_FMA_LANES];
  logic [BA_TAG_W-1:0] ba_tag_0_r [PHYSICAL_FMA_LANES];
  logic [BA_TAG_W-1:0] ba_tag_1_r [PHYSICAL_FMA_LANES];
  logic [BA_TAG_W-1:0] ba_tag_2_r [PHYSICAL_FMA_LANES];
  logic [PHYSICAL_FMA_LANES-1:0] lane_uses_ba;
  logic [PHYSICAL_FMA_LANES-1:0] lane_uses_aux;
  logic [$clog2(AUX_FMA_LANES)-1:0] selected_aux_lane [PHYSICAL_FMA_LANES];
  logic [BA_TAG_W-1:0] selected_ba_tag [PHYSICAL_FMA_LANES];
  logic [AUX_COUNT_W-1:0] aux_prefix_count [AUX_FMA_LANES];
  logic [BA_COUNT_W-1:0] ba_prefix_count [FMA_LANES];

  if ((PHYSICAL_FMA_LANES < 9) || (PHYSICAL_FMA_LANES > FMA_LANES)) begin : gen_bad_lane_count
    initial $error("PHYSICAL_FMA_LANES must be in [9, FMA_LANES]");
  end

  // Prefix counts preserve increasing request-index priority without carrying
  // a used-request mask through every physical lane. Converted operations are
  // eligible only in the first aux_capacity logical request positions, as in
  // the original interface contract.
  always_comb begin
    int aux_capacity;
    int aux_valid_count;
    int ba_valid_count;
    int ba_capacity;

    aux_fma_ready_o = '0;
    ba_fma_ready_o = '0;
    aux_capacity = PHYSICAL_FMA_LANES;
    for (int lane = 0; lane < PHYSICAL_FMA_LANES; lane++)
      aux_capacity -= core_fma_valid_i[lane];

    aux_valid_count = 0;
    for (int request = 0; request < AUX_FMA_LANES; request++) begin
      aux_prefix_count[request] = AUX_COUNT_W'(aux_valid_count);
      aux_fma_ready_o[request] = !reset_i && (request < aux_capacity);
      if ((request < aux_capacity) && aux_fma_valid_i[request])
        aux_valid_count++;
    end

    ba_capacity = aux_capacity - aux_valid_count;
    ba_valid_count = 0;
    for (int request = 0; request < FMA_LANES; request++) begin
      ba_prefix_count[request] = BA_COUNT_W'(ba_valid_count);
      if (ba_fma_valid_i[request]) ba_valid_count++;
      ba_fma_ready_o[request] = !reset_i
                             && ba_fma_valid_i[request]
                             && (ba_prefix_count[request] < ba_capacity);
    end
  end

  always_comb begin
    int aux_capacity;
    int aux_valid_count;
    int free_lane_rank;
    int ba_rank;
    int selected_aux;
    int selected_ba;

    aux_capacity = PHYSICAL_FMA_LANES;
    for (int lane = 0; lane < PHYSICAL_FMA_LANES; lane++)
      aux_capacity -= core_fma_valid_i[lane];

    aux_valid_count = 0;
    for (int request = 0; request < AUX_FMA_LANES; request++) begin
      if ((request < aux_capacity) && aux_fma_valid_i[request])
        aux_valid_count++;
    end

    free_lane_rank = 0;
    for (int lane = 0; lane < PHYSICAL_FMA_LANES; lane++) begin
      selected_aux = -1;
      selected_ba = -1;
      if (!reset_i && !core_fma_valid_i[lane]) begin
        if (free_lane_rank < aux_valid_count) begin
          for (int request = 0; request < AUX_FMA_LANES; request++) begin
            if ((request < aux_capacity) && aux_fma_valid_i[request]
                && (aux_prefix_count[request] == free_lane_rank))
              selected_aux = request;
          end
        end else begin
          ba_rank = free_lane_rank - aux_valid_count;
          for (int request = 0; request < FMA_LANES; request++) begin
            if (ba_fma_valid_i[request]
                && (ba_prefix_count[request] == ba_rank))
              selected_ba = request;
          end
        end
        free_lane_rank++;
      end
      lane_uses_aux[lane] = (selected_aux >= 0);
      lane_uses_ba[lane] = (selected_ba >= 0);
      selected_aux_lane[lane] = '0;
      selected_ba_tag[lane] = '0;
      selected_fma_valid[lane] = core_fma_valid_i[lane]
                               || lane_uses_aux[lane] || lane_uses_ba[lane];
      if (core_fma_valid_i[lane]) begin
        selected_fma_op[lane] = core_fma_op_i[lane];
        selected_fma_a[lane] = core_fma_a_i[lane];
        selected_fma_b[lane] = core_fma_b_i[lane];
        selected_fma_c[lane] = core_fma_c_i[lane];
      end else if (selected_aux >= 0) begin
        selected_fma_op[lane] = aux_fma_op_i[selected_aux];
        selected_fma_a[lane] = aux_fma_a_i[selected_aux];
        selected_fma_b[lane] = aux_fma_b_i[selected_aux];
        selected_fma_c[lane] = aux_fma_c_i[selected_aux];
        selected_aux_lane[lane] =
            $clog2(AUX_FMA_LANES)'(selected_aux);
      end else if (selected_ba >= 0) begin
        selected_fma_op[lane] = ba_fma_op_i[selected_ba];
        selected_fma_a[lane] = ba_fma_a_i[selected_ba];
        selected_fma_b[lane] = ba_fma_b_i[selected_ba];
        selected_fma_c[lane] = ba_fma_c_i[selected_ba];
        selected_ba_tag[lane] = ba_fma_tag_i[selected_ba];
      end else begin
        selected_fma_op[lane] = '0;
        selected_fma_a[lane] = '0;
        selected_fma_b[lane] = '0;
        selected_fma_c[lane] = '0;
      end
    end
  end

  for (genvar lane = 0; lane < FMA_LANES; lane++) begin : gen_fma_output
    if (lane < PHYSICAL_FMA_LANES) begin : gen_physical_fma
      fp32_fma_pipe u_fma (
        .clk_i(clk_i), .reset_i(reset_i), .v_i(fma_valid_r[lane]),
        .op_i(fma_op_r[lane]), .a_i(fma_a_r[lane]), .b_i(fma_b_r[lane]),
        .c_i(fma_c_r[lane]), .ready_and_o(), .v_o(fma_valid_o[lane]),
        .z_o(fma_z[lane])
      );
      assign core_fma_valid_o[lane] = fma_valid_o[lane]
                                    && !owner_ba_2_r[lane]
                                    && !owner_aux_2_r[lane];
      assign core_fma_z_o[lane] = fma_z[lane];
      assign ba_fma_valid_o[lane] = fma_valid_o[lane] && owner_ba_2_r[lane];
      assign ba_fma_z_o[lane] = fma_z[lane];
      assign ba_fma_tag_o[lane] = ba_tag_2_r[lane];
    end else begin : gen_no_physical_fma
      assign core_fma_valid_o[lane] = 1'b0;
      assign core_fma_z_o[lane] = '0;
      assign ba_fma_valid_o[lane] = 1'b0;
      assign ba_fma_z_o[lane] = '0;
      assign ba_fma_tag_o[lane] = '0;
    end
  end

  always_comb begin
    aux_fma_valid_o = '0;
    for (int request = 0; request < AUX_FMA_LANES; request++)
      aux_fma_z_o[request] = '0;
    for (int lane = 0; lane < PHYSICAL_FMA_LANES; lane++) begin
      if (fma_valid_o[lane] && owner_aux_2_r[lane]) begin
        aux_fma_valid_o[aux_lane_2_r[lane]] = 1'b1;
        aux_fma_z_o[aux_lane_2_r[lane]] = fma_z[lane];
      end
    end
  end

  always_ff @(posedge clk_i) begin
    if (reset_i) begin
      fma_valid_r <= '0;
      owner_ba_0_r <= '0;
      owner_ba_1_r <= '0;
      owner_ba_2_r <= '0;
      owner_aux_0_r <= '0;
      owner_aux_1_r <= '0;
      owner_aux_2_r <= '0;
      for (int lane = 0; lane < PHYSICAL_FMA_LANES; lane++) begin
        fma_op_r[lane] <= '0;
        fma_a_r[lane] <= '0;
        fma_b_r[lane] <= '0;
        fma_c_r[lane] <= '0;
        aux_lane_0_r[lane] <= '0;
        aux_lane_1_r[lane] <= '0;
        aux_lane_2_r[lane] <= '0;
        ba_tag_0_r[lane] <= '0;
        ba_tag_1_r[lane] <= '0;
        ba_tag_2_r[lane] <= '0;
      end
    end else begin
      for (int lane = 0; lane < PHYSICAL_FMA_LANES; lane++) begin
        fma_valid_r[lane] <= selected_fma_valid[lane];
        fma_op_r[lane] <= selected_fma_op[lane];
        fma_a_r[lane] <= selected_fma_a[lane];
        fma_b_r[lane] <= selected_fma_b[lane];
        fma_c_r[lane] <= selected_fma_c[lane];
        owner_ba_0_r[lane] <= lane_uses_ba[lane];
        owner_ba_1_r[lane] <= owner_ba_0_r[lane];
        owner_ba_2_r[lane] <= owner_ba_1_r[lane];
        owner_aux_0_r[lane] <= lane_uses_aux[lane];
        owner_aux_1_r[lane] <= owner_aux_0_r[lane];
        owner_aux_2_r[lane] <= owner_aux_1_r[lane];
        if (lane_uses_aux[lane])
          aux_lane_0_r[lane] <= selected_aux_lane[lane];
        aux_lane_1_r[lane] <= aux_lane_0_r[lane];
        aux_lane_2_r[lane] <= aux_lane_1_r[lane];
        if (lane_uses_ba[lane])
          ba_tag_0_r[lane] <= selected_ba_tag[lane];
        ba_tag_1_r[lane] <= ba_tag_0_r[lane];
        ba_tag_2_r[lane] <= ba_tag_1_r[lane];
      end
    end
  end

  logic div_in_ready, div_in_valid, div_out_valid;
  logic div_owner_ba_r;
  logic div_select_ba;
  fp32_t div_a, div_b, div_z;
  logic div_sqrt;

  assign core_div_ready_o = !reset_i && div_in_ready;
  assign ba_div_ready_o = !reset_i && div_in_ready && !core_div_valid_i;
  assign div_select_ba = !core_div_valid_i && ba_div_valid_i;
  assign div_in_valid = div_in_ready && (core_div_valid_i || ba_div_valid_i);
  assign div_sqrt = div_select_ba ? ba_div_sqrt_i : core_div_sqrt_i;
  assign div_a = div_select_ba ? ba_div_a_i : core_div_a_i;
  assign div_b = div_select_ba ? ba_div_b_i : core_div_b_i;
  assign core_div_valid_o = div_out_valid && !div_owner_ba_r;
  assign ba_div_valid_o = div_out_valid && div_owner_ba_r;
  assign core_div_z_o = div_z;
  assign ba_div_z_o = div_z;

  divSqrtFN #(.expWidth(8), .sigWidth(24), .bits_per_iter_p(2)) u_div (
    .nReset(~reset_i), .clock(clk_i), .control(`flControl_default),
    .inReady(div_in_ready), .inValid(div_in_valid), .sqrtOp(div_sqrt),
    .a(div_a), .b(div_b), .roundingMode(3'b000), .outValid(div_out_valid),
    .sqrtOpOut(), .out(div_z), .exceptionFlags()
  );

  always_ff @(posedge clk_i) begin
    if (reset_i) begin
      div_owner_ba_r <= 1'b0;
      ba_div_tag_o <= '0;
    end else if (div_in_valid && div_in_ready) begin
      div_owner_ba_r <= div_select_ba;
      if (div_select_ba) ba_div_tag_o <= ba_div_tag_i;
    end
  end
endmodule
