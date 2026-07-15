// global_region_read_arbiter_v0.sv
// V0 shared 64-bit read-channel connection for the global region descriptor
// reader and the DMA engine.
//
// This block keeps the descriptor-reader transaction behavior that is currently
// validated by the system testbench: when the descriptor reader is enabled and
// is issuing or accepting a read, it owns the shared external read channel until
// its one-beat response is accepted.  Otherwise the DMA engine owns the shared
// external read channel.  This is a conservative descriptor-reader priority
// connection, not a full concurrent AXI interconnect.

module global_region_read_arbiter_v0 #(
    parameter int AXI_ADDR_W = 32,
    parameter int AXI_DATA_W = 64
) (
    input  logic clk_i,
    input  logic rst_n_i,

    input  logic reader_enable_i,

    input  logic [AXI_ADDR_W-1:0] reader_araddr_i,
    input  logic                  reader_arvalid_i,
    output logic                  reader_arready_o,
    output logic [AXI_DATA_W-1:0] reader_rdata_o,
    output logic                  reader_rvalid_o,
    input  logic                  reader_rready_i,

    input  logic [AXI_ADDR_W-1:0] dma_araddr_i,
    input  logic [7:0]            dma_arlen_i,
    input  logic [2:0]            dma_arsize_i,
    input  logic                  dma_arvalid_i,
    output logic                  dma_arready_o,
    output logic [AXI_DATA_W-1:0] dma_rdata_o,
    output logic                  dma_rvalid_o,
    input  logic                  dma_rready_i,
    output logic                  dma_rlast_o,

    output logic [AXI_ADDR_W-1:0] mem_araddr_o,
    output logic [7:0]            mem_arlen_o,
    output logic [2:0]            mem_arsize_o,
    output logic                  mem_arvalid_o,
    input  logic                  mem_arready_i,
    input  logic [AXI_DATA_W-1:0] mem_rdata_i,
    input  logic                  mem_rvalid_i,
    output logic                  mem_rready_o,
    input  logic                  mem_rlast_i
);

  logic reader_active_r;
  logic reader_select;
  logic reader_ar_fire;
  logic reader_r_fire;

  assign reader_select = reader_enable_i
                      && (reader_arvalid_i || reader_rready_i || reader_active_r);

  assign reader_ar_fire = reader_arvalid_i && reader_arready_o;
  assign reader_r_fire = reader_rvalid_o && reader_rready_i;

  assign mem_araddr_o  = reader_select ? reader_araddr_i : dma_araddr_i;
  assign mem_arlen_o   = reader_select ? 8'd0            : dma_arlen_i;
  assign mem_arsize_o  = reader_select ? 3'd3            : dma_arsize_i;
  assign mem_arvalid_o = reader_select ? reader_arvalid_i : dma_arvalid_i;

  assign reader_arready_o = reader_select ? mem_arready_i : 1'b0;
  assign dma_arready_o = reader_select ? 1'b0 : mem_arready_i;

  assign reader_rdata_o = mem_rdata_i;
  assign reader_rvalid_o = reader_select ? mem_rvalid_i : 1'b0;

  assign dma_rdata_o = mem_rdata_i;
  assign dma_rvalid_o = reader_select ? 1'b0 : mem_rvalid_i;
  assign dma_rlast_o = reader_select ? 1'b0 : mem_rlast_i;

  assign mem_rready_o = reader_select ? reader_rready_i : dma_rready_i;

  always_ff @(posedge clk_i) begin
    if (!rst_n_i) begin
      reader_active_r <= 1'b0;
    end else if (!reader_enable_i) begin
      reader_active_r <= 1'b0;
    end else begin
      if (reader_ar_fire) begin
        reader_active_r <= 1'b1;
      end else if (reader_r_fire) begin
        reader_active_r <= 1'b0;
      end
    end
  end

endmodule
