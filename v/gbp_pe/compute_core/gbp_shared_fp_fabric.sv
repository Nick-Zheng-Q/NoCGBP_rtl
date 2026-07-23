// One per-PE floating-point fabric shared by the common GBP core and BA.
// Native GBP requests have per-lane priority; BA uses every unclaimed lane.
`include "HardFloat_consts.vi"
`include "HardFloat_specialize.vi"

module gbp_shared_fp_fabric
  import gbp_op_pkg::*;
#(
  parameter int FMA_LANES = 12,
  parameter int PHYSICAL_FMA_LANES = 9,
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
  logic [PHYSICAL_FMA_LANES-1:0] fma_valid_i, fma_valid_o;
  logic [2:0] fma_op [PHYSICAL_FMA_LANES];
  fp32_t fma_a [PHYSICAL_FMA_LANES], fma_b [PHYSICAL_FMA_LANES];
  fp32_t fma_c [PHYSICAL_FMA_LANES], fma_z [PHYSICAL_FMA_LANES];
  logic [PHYSICAL_FMA_LANES-1:0] owner_ba_0_r, owner_ba_1_r;
  logic [BA_TAG_W-1:0] ba_tag_0_r [PHYSICAL_FMA_LANES];
  logic [BA_TAG_W-1:0] ba_tag_1_r [PHYSICAL_FMA_LANES];
  logic [PHYSICAL_FMA_LANES-1:0] lane_uses_ba;
  logic [BA_TAG_W-1:0] selected_ba_tag [PHYSICAL_FMA_LANES];

  if ((PHYSICAL_FMA_LANES < 9) || (PHYSICAL_FMA_LANES > FMA_LANES)) begin : gen_bad_lane_count
    initial $error("PHYSICAL_FMA_LANES must be in [9, FMA_LANES]");
  end

  always_comb begin
    logic [FMA_LANES-1:0] request_used;
    int selected;
    request_used = '0;
    ba_fma_ready_o = '0;
    for (int lane = 0; lane < PHYSICAL_FMA_LANES; lane++) begin
      selected = -1;
      if (!reset_i && !core_fma_valid_i[lane]) begin
        for (int request = 0; request < FMA_LANES; request++) begin
          if ((selected < 0) && ba_fma_valid_i[request] && !request_used[request])
            selected = request;
        end
      end
      lane_uses_ba[lane] = (selected >= 0);
      selected_ba_tag[lane] = '0;
      fma_valid_i[lane] = core_fma_valid_i[lane] || lane_uses_ba[lane];
      if (core_fma_valid_i[lane]) begin
        fma_op[lane] = core_fma_op_i[lane];
        fma_a[lane] = core_fma_a_i[lane];
        fma_b[lane] = core_fma_b_i[lane];
        fma_c[lane] = core_fma_c_i[lane];
      end else if (selected >= 0) begin
        request_used[selected] = 1'b1;
        ba_fma_ready_o[selected] = 1'b1;
        fma_op[lane] = ba_fma_op_i[selected];
        fma_a[lane] = ba_fma_a_i[selected];
        fma_b[lane] = ba_fma_b_i[selected];
        fma_c[lane] = ba_fma_c_i[selected];
        selected_ba_tag[lane] = ba_fma_tag_i[selected];
      end else begin
        fma_op[lane] = '0;
        fma_a[lane] = '0;
        fma_b[lane] = '0;
        fma_c[lane] = '0;
      end
    end
  end

  for (genvar lane = 0; lane < FMA_LANES; lane++) begin : gen_fma_output
    if (lane < PHYSICAL_FMA_LANES) begin : gen_physical_fma
      fp32_fma_pipe u_fma (
        .clk_i(clk_i), .reset_i(reset_i), .v_i(fma_valid_i[lane]),
        .op_i(fma_op[lane]), .a_i(fma_a[lane]), .b_i(fma_b[lane]),
        .c_i(fma_c[lane]), .ready_and_o(), .v_o(fma_valid_o[lane]),
        .z_o(fma_z[lane])
      );
      assign core_fma_valid_o[lane] = fma_valid_o[lane] && !owner_ba_1_r[lane];
      assign core_fma_z_o[lane] = fma_z[lane];
      assign ba_fma_valid_o[lane] = fma_valid_o[lane] && owner_ba_1_r[lane];
      assign ba_fma_z_o[lane] = fma_z[lane];
      assign ba_fma_tag_o[lane] = ba_tag_1_r[lane];
    end else begin : gen_no_physical_fma
      assign core_fma_valid_o[lane] = 1'b0;
      assign core_fma_z_o[lane] = '0;
      assign ba_fma_valid_o[lane] = 1'b0;
      assign ba_fma_z_o[lane] = '0;
      assign ba_fma_tag_o[lane] = '0;
    end
  end

  always_ff @(posedge clk_i) begin
    if (reset_i) begin
      owner_ba_0_r <= '0;
      owner_ba_1_r <= '0;
      for (int lane = 0; lane < PHYSICAL_FMA_LANES; lane++) begin
        ba_tag_0_r[lane] <= '0;
        ba_tag_1_r[lane] <= '0;
      end
    end else begin
      for (int lane = 0; lane < PHYSICAL_FMA_LANES; lane++) begin
        owner_ba_0_r[lane] <= lane_uses_ba[lane];
        owner_ba_1_r[lane] <= owner_ba_0_r[lane];
        if (lane_uses_ba[lane])
          ba_tag_0_r[lane] <= selected_ba_tag[lane];
        ba_tag_1_r[lane] <= ba_tag_0_r[lane];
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
