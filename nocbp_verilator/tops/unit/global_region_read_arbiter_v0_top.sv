module global_region_read_arbiter_v0_top (
    input  logic clk,
    input  logic rst_n,

    input  logic reader_enable_i,

    input  logic [31:0] reader_araddr_i,
    input  logic        reader_arvalid_i,
    output logic        reader_arready_o,
    output logic [63:0] reader_rdata_o,
    output logic        reader_rvalid_o,
    input  logic        reader_rready_i,

    input  logic [31:0] dma_araddr_i,
    input  logic [7:0]  dma_arlen_i,
    input  logic [2:0]  dma_arsize_i,
    input  logic        dma_arvalid_i,
    output logic        dma_arready_o,
    output logic [63:0] dma_rdata_o,
    output logic        dma_rvalid_o,
    input  logic        dma_rready_i,
    output logic        dma_rlast_o,

    output logic [31:0] mem_araddr_o,
    output logic [7:0]  mem_arlen_o,
    output logic [2:0]  mem_arsize_o,
    output logic        mem_arvalid_o,
    input  logic        mem_arready_i,
    input  logic [63:0] mem_rdata_i,
    input  logic        mem_rvalid_i,
    output logic        mem_rready_o,
    input  logic        mem_rlast_i
);
  global_region_read_arbiter_v0 #(
    .AXI_ADDR_W(32),
    .AXI_DATA_W(64)
  ) dut (
    .clk_i(clk),
    .rst_n_i(rst_n),
    .reader_enable_i(reader_enable_i),
    .reader_araddr_i(reader_araddr_i),
    .reader_arvalid_i(reader_arvalid_i),
    .reader_arready_o(reader_arready_o),
    .reader_rdata_o(reader_rdata_o),
    .reader_rvalid_o(reader_rvalid_o),
    .reader_rready_i(reader_rready_i),
    .dma_araddr_i(dma_araddr_i),
    .dma_arlen_i(dma_arlen_i),
    .dma_arsize_i(dma_arsize_i),
    .dma_arvalid_i(dma_arvalid_i),
    .dma_arready_o(dma_arready_o),
    .dma_rdata_o(dma_rdata_o),
    .dma_rvalid_o(dma_rvalid_o),
    .dma_rready_i(dma_rready_i),
    .dma_rlast_o(dma_rlast_o),
    .mem_araddr_o(mem_araddr_o),
    .mem_arlen_o(mem_arlen_o),
    .mem_arsize_o(mem_arsize_o),
    .mem_arvalid_o(mem_arvalid_o),
    .mem_arready_i(mem_arready_i),
    .mem_rdata_i(mem_rdata_i),
    .mem_rvalid_i(mem_rvalid_i),
    .mem_rready_o(mem_rready_o),
    .mem_rlast_i(mem_rlast_i)
  );
endmodule
