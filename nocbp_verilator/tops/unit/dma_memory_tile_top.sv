module dma_memory_tile_top (
    input  logic clk,
    input  logic rst_n,

    input  logic        desc_valid_i,
    output logic        desc_ready_o,
    input  logic        desc_direction_i,
    input  logic [1:0]  desc_pe_id_i,
    input  logic [31:0] desc_dram_addr_i,
    input  logic [gbp_pkg::SPM_ADDR_W-1:0] desc_spm_addr_i,
    input  logic [15:0] desc_length_words_i,
    input  logic [7:0]  desc_tag_i,

    output logic        busy_o,
    output logic        done_valid_o,
    output logic [7:0]  done_tag_o,
    output logic [1:0]  done_pe_id_o,
    output logic        error_o,

    output logic [31:0] axi_araddr_o,
    output logic [7:0]  axi_arlen_o,
    output logic [2:0]  axi_arsize_o,
    output logic        axi_arvalid_o,
    input  logic        axi_arready_i,
    input  logic [63:0] axi_rdata_i,
    input  logic        axi_rvalid_i,
    output logic        axi_rready_o,
    input  logic        axi_rlast_i,

    output logic [31:0] axi_awaddr_o,
    output logic [7:0]  axi_awlen_o,
    output logic [2:0]  axi_awsize_o,
    output logic        axi_awvalid_o,
    input  logic        axi_awready_i,
    output logic [63:0] axi_wdata_o,
    output logic [7:0]  axi_wstrb_o,
    output logic        axi_wlast_o,
    output logic        axi_wvalid_o,
    input  logic        axi_wready_i,
    input  logic        axi_bvalid_i,
    output logic        axi_bready_o,

    // Debug SPM access through client 0 of each PE memory subsystem.
    input  logic [3:0] dbg_rd_valid_i,
    output logic [3:0] dbg_rd_ready_o,
    input  logic [3:0][gbp_pkg::SPM_ADDR_W-1:0] dbg_rd_addr_i,
    output logic [3:0][63:0] dbg_rd_data_o,
    input  logic [3:0] dbg_wr_valid_i,
    output logic [3:0] dbg_wr_ready_o,
    input  logic [3:0][gbp_pkg::SPM_ADDR_W-1:0] dbg_wr_addr_i,
    input  logic [3:0][63:0] dbg_wr_data_i,
    input  logic [3:0][7:0] dbg_wr_wstrb_i
);
  localparam int NUM_PE = 4;
  localparam int MEM_CLIENTS = 8;
  localparam int DMA_CLIENT = 7;

  logic [NUM_PE-1:0] dma_spm_rd_valid;
  logic [NUM_PE-1:0] dma_spm_rd_ready;
  logic [NUM_PE-1:0][gbp_pkg::SPM_ADDR_W-1:0] dma_spm_rd_addr;
  logic [NUM_PE-1:0][63:0] dma_spm_rd_data;
  logic [NUM_PE-1:0] dma_spm_wr_valid;
  logic [NUM_PE-1:0] dma_spm_wr_ready;
  logic [NUM_PE-1:0][gbp_pkg::SPM_ADDR_W-1:0] dma_spm_wr_addr;
  logic [NUM_PE-1:0][63:0] dma_spm_wr_data;
  logic [NUM_PE-1:0][7:0] dma_spm_wr_wstrb;

  dma_engine #(
    .NUM_PE(NUM_PE),
    .SPM_ADDR_W(gbp_pkg::SPM_ADDR_W),
    .AXI_ADDR_W(32),
    .AXI_DATA_W(64),
    .TAG_W(8)
  ) u_dma (
    .clk_i(clk),
    .rst_n_i(rst_n),
    .desc_valid_i(desc_valid_i),
    .desc_ready_o(desc_ready_o),
    .desc_direction_i(desc_direction_i),
    .desc_pe_id_i(desc_pe_id_i),
    .desc_dram_addr_i(desc_dram_addr_i),
    .desc_spm_addr_i(desc_spm_addr_i),
    .desc_length_words_i(desc_length_words_i),
    .desc_tag_i(desc_tag_i),
    .busy_o(busy_o),
    .done_valid_o(done_valid_o),
    .done_tag_o(done_tag_o),
    .done_pe_id_o(done_pe_id_o),
    .error_o(error_o),
    .axi_araddr_o(axi_araddr_o),
    .axi_arlen_o(axi_arlen_o),
    .axi_arsize_o(axi_arsize_o),
    .axi_arvalid_o(axi_arvalid_o),
    .axi_arready_i(axi_arready_i),
    .axi_rdata_i(axi_rdata_i),
    .axi_rvalid_i(axi_rvalid_i),
    .axi_rready_o(axi_rready_o),
    .axi_rlast_i(axi_rlast_i),
    .axi_awaddr_o(axi_awaddr_o),
    .axi_awlen_o(axi_awlen_o),
    .axi_awsize_o(axi_awsize_o),
    .axi_awvalid_o(axi_awvalid_o),
    .axi_awready_i(axi_awready_i),
    .axi_wdata_o(axi_wdata_o),
    .axi_wstrb_o(axi_wstrb_o),
    .axi_wlast_o(axi_wlast_o),
    .axi_wvalid_o(axi_wvalid_o),
    .axi_wready_i(axi_wready_i),
    .axi_bvalid_i(axi_bvalid_i),
    .axi_bready_o(axi_bready_o),
    .spm_rd_valid_o(dma_spm_rd_valid),
    .spm_rd_ready_i(dma_spm_rd_ready),
    .spm_rd_addr_o(dma_spm_rd_addr),
    .spm_rd_data_i(dma_spm_rd_data),
    .spm_wr_valid_o(dma_spm_wr_valid),
    .spm_wr_ready_i(dma_spm_wr_ready),
    .spm_wr_addr_o(dma_spm_wr_addr),
    .spm_wr_data_o(dma_spm_wr_data),
    .spm_wr_wstrb_o(dma_spm_wr_wstrb)
  );

  for (genvar pe = 0; pe < NUM_PE; pe++) begin : gen_pe_mem
    logic [MEM_CLIENTS-1:0] rd_valid;
    logic [MEM_CLIENTS-1:0] rd_ready;
    logic [MEM_CLIENTS-1:0][gbp_pkg::SPM_ADDR_W-1:0] rd_addr;
    logic [MEM_CLIENTS-1:0][63:0] rd_data;
    logic [MEM_CLIENTS-1:0] wr_valid;
    logic [MEM_CLIENTS-1:0] wr_ready;
    logic [MEM_CLIENTS-1:0][gbp_pkg::SPM_ADDR_W-1:0] wr_addr;
    logic [MEM_CLIENTS-1:0][63:0] wr_data;
    logic [MEM_CLIENTS-1:0][7:0] wr_wstrb;

    always_comb begin
      rd_valid = '0;
      rd_addr = '0;
      wr_valid = '0;
      wr_addr = '0;
      wr_data = '0;
      wr_wstrb = '0;
      rd_valid[0] = dbg_rd_valid_i[pe];
      rd_addr[0] = dbg_rd_addr_i[pe];
      wr_valid[0] = dbg_wr_valid_i[pe];
      wr_addr[0] = dbg_wr_addr_i[pe];
      wr_data[0] = dbg_wr_data_i[pe];
      wr_wstrb[0] = dbg_wr_wstrb_i[pe];
      rd_valid[DMA_CLIENT] = dma_spm_rd_valid[pe];
      rd_addr[DMA_CLIENT] = dma_spm_rd_addr[pe];
      wr_valid[DMA_CLIENT] = dma_spm_wr_valid[pe];
      wr_addr[DMA_CLIENT] = dma_spm_wr_addr[pe];
      wr_data[DMA_CLIENT] = dma_spm_wr_data[pe];
      wr_wstrb[DMA_CLIENT] = dma_spm_wr_wstrb[pe];
    end

    assign dbg_rd_ready_o[pe] = rd_ready[0];
    assign dbg_rd_data_o[pe] = rd_data[0];
    assign dbg_wr_ready_o[pe] = wr_ready[0];
    assign dma_spm_rd_ready[pe] = rd_ready[DMA_CLIENT];
    assign dma_spm_rd_data[pe] = rd_data[DMA_CLIENT];
    assign dma_spm_wr_ready[pe] = wr_ready[DMA_CLIENT];

    gbp_pe_memory_subsystem #(
      .NUM_CLIENTS(MEM_CLIENTS)
    ) u_mem (
      .clk(clk),
      .rst_n(rst_n),
      .rd_valid_i(rd_valid),
      .rd_ready_o(rd_ready),
      .rd_addr_i(rd_addr),
      .rd_data_o(rd_data),
      .wr_valid_i(wr_valid),
      .wr_ready_o(wr_ready),
      .wr_addr_i(wr_addr),
      .wr_data_i(wr_data),
      .wr_wstrb_i(wr_wstrb)
      ,.writes_idle_o()
    );
  end
endmodule
