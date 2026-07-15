// global_region_scheduler_v0.sv
//
// Synthesizable integration wrapper for RTL V0 subgraph scheduling.
//
// The host writes one DRAM run-header address per region, then starts this
// wrapper once with the number of regions to run.  Internally it connects:
//
//   run-list controller -> descriptor reader -> descriptor walker
//     -> region controller -> GS DMA sequencer
//
// External logic still provides the DRAM read data for descriptor fetches, the
// DMA engine descriptor/done interface, and the PE bitmap/region control ports.

module global_region_scheduler_v0 #(
    parameter int NUM_PE            = 4,
    parameter int PE_W              = (NUM_PE <= 1) ? 1 : $clog2(NUM_PE),
    parameter int AXI_ADDR_W        = 32,
    parameter int SPM_ADDR_W        = 16,
    parameter int TAG_W             = 8,
    parameter int CHUNK_IDX_W       = 8,
    parameter int K_LOCAL_W         = 8,
    parameter int MAX_REGIONS       = 256,
    parameter int REGION_W         = (MAX_REGIONS <= 1) ? 1 : $clog2(MAX_REGIONS + 1),
    parameter int MAX_DESC_ENTRIES  = 256,
    parameter int MAX_BITMAP_CHUNKS = 256,
    parameter int MAX_DMA_DESC      = 256
) (
    input  logic clk_i,
    input  logic rst_n_i,

    input  logic clear_i,

    // Host-loaded DRAM run-header byte-address list.
    input  logic                  host_region_valid_i,
    output logic                  host_region_ready_o,
    input  logic [AXI_ADDR_W-1:0] host_region_header_addr_i,

    input  logic                  start_valid_i,
    output logic                  start_ready_o,
    input  logic [REGION_W-1:0]   start_region_count_i,

    output logic                  busy_o,
    output logic                  done_valid_o,
    output logic                  overflow_o,
    output logic                  error_o,
    output logic [REGION_W-1:0]   loaded_region_count_o,
    output logic [REGION_W-1:0]   issued_region_count_o,
    output logic                  reader_overflow_seen_o,
    output logic                  walker_error_seen_o,
    output logic [REGION_W-1:0]   error_region_index_o,

    // 64-bit DRAM read interface used only for run headers and descriptors.
    output logic [AXI_ADDR_W-1:0] axi_araddr_o,
    output logic                  axi_arvalid_o,
    input  logic                  axi_arready_i,
    input  logic [63:0]           axi_rdata_i,
    input  logic                  axi_rvalid_i,
    output logic                  axi_rready_o,

    // DMA descriptor interface driven through global_scheduler_dma_v0.
    output logic                  dma_desc_valid_o,
    input  logic                  dma_desc_ready_i,
    output logic                  dma_desc_direction_o,
    output logic [PE_W-1:0]       dma_desc_pe_id_o,
    output logic [AXI_ADDR_W-1:0] dma_desc_dram_addr_o,
    output logic [SPM_ADDR_W-1:0] dma_desc_spm_addr_o,
    output logic [15:0]           dma_desc_length_words_o,
    output logic [TAG_W-1:0]      dma_desc_tag_o,

    input  logic                  dma_done_valid_i,
    input  logic [TAG_W-1:0]      dma_done_tag_i,
    input  logic [PE_W-1:0]       dma_done_pe_id_i,
    input  logic                  dma_error_i,

    // PE bitmap write and region start/clear ports.
    output logic [NUM_PE-1:0]                 sys_bitmap_wr_valid_o,
    input  logic [NUM_PE-1:0]                 sys_bitmap_wr_ready_i,
    output logic [NUM_PE-1:0]                 sys_bitmap_wr_is_factor_o,
    output logic [NUM_PE-1:0]                 sys_bitmap_wr_next_o,
    output logic [NUM_PE-1:0][CHUNK_IDX_W-1:0] sys_bitmap_wr_chunk_idx_o,
    output logic [NUM_PE-1:0][63:0]           sys_bitmap_wr_data_o,
    output logic [NUM_PE-1:0][63:0]           sys_bitmap_wr_mask_o,

    output logic [NUM_PE-1:0]                 sys_region_clear_o,
    output logic [NUM_PE-1:0]                 sys_region_start_o,
    output logic [NUM_PE-1:0][K_LOCAL_W-1:0]  sys_region_k_local_o,
    input  logic [NUM_PE-1:0]                 sys_region_done_i,
    input  logic [NUM_PE-1:0]                 sys_region_quiescent_i,

    // Additional status from internal controllers.
    output logic                  gs_busy_o,
    output logic                  gs_done_valid_o,
    output logic [15:0]           gs_loaded_desc_count_o,
    output logic [15:0]           gs_issued_desc_count_o,
    output logic                  gs_overflow_o,
    output logic                  gs_mismatch_o,
    output logic                  grdr_busy_o,
    output logic                  grdr_done_valid_o,
    output logic [15:0]           grdr_issued_entry_count_o,
    output logic                  grdw_busy_o,
    output logic                  grdw_done_valid_o,
    output logic [15:0]           grdw_loaded_entry_count_o,
    output logic                  grc_busy_o,
    output logic                  grc_done_valid_o
);

  logic        grrl_grdr_clear;
  logic        grrl_grdr_start_valid;
  logic        grrl_grdr_start_ready;
  logic        grrl_grdr_use_header;
  logic [AXI_ADDR_W-1:0] grrl_grdr_desc_base_addr;
  logic [15:0] grrl_grdr_desc_count;
  logic [NUM_PE-1:0] grrl_grdr_start_pe_mask;
  logic [K_LOCAL_W-1:0] grrl_grdr_start_k_local;
  logic        grrl_busy;
  logic        grrl_done_valid;
  logic        grrl_overflow;
  logic        grrl_reader_error;

  logic        grdr_overflow;
  logic        grdr_walker_error;
  logic        grdr_entry_valid;
  logic        grdr_entry_ready;
  logic [1:0]  grdr_entry_kind;
  logic [PE_W-1:0] grdr_entry_pe;
  logic [AXI_ADDR_W-1:0] grdr_entry_dram_addr;
  logic [SPM_ADDR_W-1:0] grdr_entry_spm_addr;
  logic [15:0] grdr_entry_length_words;
  logic [TAG_W-1:0] grdr_entry_tag;
  logic [CHUNK_IDX_W-1:0] grdr_entry_chunk_idx;
  logic [63:0] grdr_entry_chunk_data;
  logic [63:0] grdr_entry_chunk_mask;
  logic        grdr_walker_start_valid;
  logic        grdr_walker_start_ready;
  logic [NUM_PE-1:0] grdr_walker_start_pe_mask;
  logic [K_LOCAL_W-1:0] grdr_walker_start_k_local;

  logic        grdw_overflow;
  logic        grdw_region_error;
  logic        grdw_gs_dma_clear;
  logic        grdw_gs_desc_valid;
  logic        grdw_gs_desc_ready;
  logic        grdw_gs_desc_direction;
  logic [PE_W-1:0] grdw_gs_desc_pe_id;
  logic [AXI_ADDR_W-1:0] grdw_gs_desc_dram_addr;
  logic [SPM_ADDR_W-1:0] grdw_gs_desc_spm_addr;
  logic [15:0] grdw_gs_desc_length_words;
  logic [TAG_W-1:0] grdw_gs_desc_tag;
  logic        grdw_grc_clear;
  logic        grdw_grc_chunk_valid;
  logic        grdw_grc_chunk_ready;
  logic        grdw_grc_chunk_is_factor;
  logic [PE_W-1:0] grdw_grc_chunk_pe;
  logic [CHUNK_IDX_W-1:0] grdw_grc_chunk_idx;
  logic [63:0] grdw_grc_chunk_data;
  logic [63:0] grdw_grc_chunk_mask;
  logic        grdw_grc_start_valid;
  logic        grdw_grc_start_ready;
  logic [NUM_PE-1:0] grdw_grc_start_pe_mask;
  logic [K_LOCAL_W-1:0] grdw_grc_start_k_local;
  logic        grdw_grc_start_do_dma_load;
  logic        grdw_grc_start_do_dma_store;

  logic        grc_overflow;
  logic        grc_dma_error;
  logic        grc_gs_start_valid;
  logic        grc_gs_start_ready;
  logic        grc_gs_start_direction;

  assign busy_o = grrl_busy;
  assign done_valid_o = grrl_done_valid;
  assign overflow_o = grrl_overflow || grdr_overflow || grdw_overflow || grc_overflow || gs_overflow_o;
  assign error_o = grrl_reader_error || grdr_walker_error || grdw_region_error || grc_dma_error || gs_mismatch_o;

  global_region_run_list_controller_v0 #(
    .MAX_REGIONS(MAX_REGIONS),
    .REGION_W(REGION_W),
    .AXI_ADDR_W(AXI_ADDR_W),
    .NUM_PE(NUM_PE),
    .K_LOCAL_W(K_LOCAL_W)
  ) u_run_list (
    .clk_i(clk_i),
    .rst_n_i(rst_n_i),
    .clear_i(clear_i),
    .host_region_valid_i(host_region_valid_i),
    .host_region_ready_o(host_region_ready_o),
    .host_region_header_addr_i(host_region_header_addr_i),
    .start_valid_i(start_valid_i),
    .start_ready_o(start_ready_o),
    .start_region_count_i(start_region_count_i),
    .busy_o(grrl_busy),
    .done_valid_o(grrl_done_valid),
    .overflow_o(grrl_overflow),
    .reader_error_o(grrl_reader_error),
    .loaded_region_count_o(loaded_region_count_o),
    .issued_region_count_o(issued_region_count_o),
    .reader_overflow_seen_o(reader_overflow_seen_o),
    .walker_error_seen_o(walker_error_seen_o),
    .error_region_index_o(error_region_index_o),
    .grdr_clear_o(grrl_grdr_clear),
    .grdr_start_valid_o(grrl_grdr_start_valid),
    .grdr_start_ready_i(grrl_grdr_start_ready),
    .grdr_use_header_o(grrl_grdr_use_header),
    .grdr_desc_base_addr_o(grrl_grdr_desc_base_addr),
    .grdr_desc_count_o(grrl_grdr_desc_count),
    .grdr_start_pe_mask_o(grrl_grdr_start_pe_mask),
    .grdr_start_k_local_o(grrl_grdr_start_k_local),
    .grdr_done_valid_i(grdr_done_valid_o),
    .grdr_overflow_i(grdr_overflow),
    .grdr_walker_error_i(grdr_walker_error)
  );

  global_region_descriptor_reader_v0 #(
    .NUM_PE(NUM_PE),
    .PE_W(PE_W),
    .AXI_ADDR_W(AXI_ADDR_W),
    .SPM_ADDR_W(SPM_ADDR_W),
    .TAG_W(TAG_W),
    .CHUNK_IDX_W(CHUNK_IDX_W),
    .K_LOCAL_W(K_LOCAL_W),
    .COUNT_W(16)
  ) u_descriptor_reader (
    .clk_i(clk_i),
    .rst_n_i(rst_n_i),
    .clear_i(clear_i || grrl_grdr_clear),
    .start_valid_i(grrl_grdr_start_valid),
    .start_ready_o(grrl_grdr_start_ready),
    .use_header_i(grrl_grdr_use_header),
    .desc_base_addr_i(grrl_grdr_desc_base_addr),
    .desc_count_i(grrl_grdr_desc_count),
    .start_pe_mask_i(grrl_grdr_start_pe_mask),
    .start_k_local_i(grrl_grdr_start_k_local),
    .busy_o(grdr_busy_o),
    .done_valid_o(grdr_done_valid_o),
    .overflow_o(grdr_overflow),
    .walker_error_o(grdr_walker_error),
    .issued_entry_count_o(grdr_issued_entry_count_o),
    .axi_araddr_o(axi_araddr_o),
    .axi_arvalid_o(axi_arvalid_o),
    .axi_arready_i(axi_arready_i),
    .axi_rdata_i(axi_rdata_i),
    .axi_rvalid_i(axi_rvalid_i),
    .axi_rready_o(axi_rready_o),
    .walker_entry_valid_o(grdr_entry_valid),
    .walker_entry_ready_i(grdr_entry_ready),
    .walker_entry_kind_o(grdr_entry_kind),
    .walker_entry_pe_o(grdr_entry_pe),
    .walker_entry_dram_addr_o(grdr_entry_dram_addr),
    .walker_entry_spm_addr_o(grdr_entry_spm_addr),
    .walker_entry_length_words_o(grdr_entry_length_words),
    .walker_entry_tag_o(grdr_entry_tag),
    .walker_entry_chunk_idx_o(grdr_entry_chunk_idx),
    .walker_entry_chunk_data_o(grdr_entry_chunk_data),
    .walker_entry_chunk_mask_o(grdr_entry_chunk_mask),
    .walker_start_valid_o(grdr_walker_start_valid),
    .walker_start_ready_i(grdr_walker_start_ready),
    .walker_start_pe_mask_o(grdr_walker_start_pe_mask),
    .walker_start_k_local_o(grdr_walker_start_k_local),
    .walker_done_valid_i(grdw_done_valid_o),
    .walker_overflow_i(grdw_overflow),
    .walker_region_error_i(grdw_region_error)
  );

  global_region_descriptor_walker_v0 #(
    .NUM_PE(NUM_PE),
    .PE_W(PE_W),
    .MAX_ENTRIES(MAX_DESC_ENTRIES),
    .SPM_ADDR_W(SPM_ADDR_W),
    .AXI_ADDR_W(AXI_ADDR_W),
    .TAG_W(TAG_W),
    .CHUNK_IDX_W(CHUNK_IDX_W),
    .K_LOCAL_W(K_LOCAL_W)
  ) u_descriptor_walker (
    .clk_i(clk_i),
    .rst_n_i(rst_n_i),
    .clear_i(clear_i || grrl_grdr_clear),
    .host_entry_valid_i(grdr_entry_valid),
    .host_entry_ready_o(grdr_entry_ready),
    .host_entry_kind_i(grdr_entry_kind),
    .host_entry_pe_i(grdr_entry_pe),
    .host_entry_dram_addr_i(grdr_entry_dram_addr),
    .host_entry_spm_addr_i(grdr_entry_spm_addr),
    .host_entry_length_words_i(grdr_entry_length_words),
    .host_entry_tag_i(grdr_entry_tag),
    .host_entry_chunk_idx_i(grdr_entry_chunk_idx),
    .host_entry_chunk_data_i(grdr_entry_chunk_data),
    .host_entry_chunk_mask_i(grdr_entry_chunk_mask),
    .start_valid_i(grdr_walker_start_valid),
    .start_ready_o(grdr_walker_start_ready),
    .start_pe_mask_i(grdr_walker_start_pe_mask),
    .start_k_local_i(grdr_walker_start_k_local),
    .busy_o(grdw_busy_o),
    .done_valid_o(grdw_done_valid_o),
    .overflow_o(grdw_overflow),
    .region_error_o(grdw_region_error),
    .loaded_entry_count_o(grdw_loaded_entry_count_o),
    .gs_dma_clear_o(grdw_gs_dma_clear),
    .gs_desc_valid_o(grdw_gs_desc_valid),
    .gs_desc_ready_i(grdw_gs_desc_ready),
    .gs_desc_direction_o(grdw_gs_desc_direction),
    .gs_desc_pe_id_o(grdw_gs_desc_pe_id),
    .gs_desc_dram_addr_o(grdw_gs_desc_dram_addr),
    .gs_desc_spm_addr_o(grdw_gs_desc_spm_addr),
    .gs_desc_length_words_o(grdw_gs_desc_length_words),
    .gs_desc_tag_o(grdw_gs_desc_tag),
    .grc_clear_o(grdw_grc_clear),
    .grc_chunk_valid_o(grdw_grc_chunk_valid),
    .grc_chunk_ready_i(grdw_grc_chunk_ready),
    .grc_chunk_is_factor_o(grdw_grc_chunk_is_factor),
    .grc_chunk_pe_o(grdw_grc_chunk_pe),
    .grc_chunk_idx_o(grdw_grc_chunk_idx),
    .grc_chunk_data_o(grdw_grc_chunk_data),
    .grc_chunk_mask_o(grdw_grc_chunk_mask),
    .grc_start_valid_o(grdw_grc_start_valid),
    .grc_start_ready_i(grdw_grc_start_ready),
    .grc_start_pe_mask_o(grdw_grc_start_pe_mask),
    .grc_start_k_local_o(grdw_grc_start_k_local),
    .grc_start_do_dma_load_o(grdw_grc_start_do_dma_load),
    .grc_start_do_dma_store_o(grdw_grc_start_do_dma_store),
    .grc_done_valid_i(grc_done_valid_o),
    .grc_overflow_i(grc_overflow),
    .grc_dma_error_i(grc_dma_error)
  );

  global_region_controller_v0 #(
    .NUM_PE(NUM_PE),
    .PE_W(PE_W),
    .MAX_BITMAP_CHUNKS(MAX_BITMAP_CHUNKS),
    .CHUNK_IDX_W(CHUNK_IDX_W),
    .K_LOCAL_W(K_LOCAL_W)
  ) u_region_controller (
    .clk_i(clk_i),
    .rst_n_i(rst_n_i),
    .clear_i(clear_i || grdw_grc_clear),
    .host_chunk_valid_i(grdw_grc_chunk_valid),
    .host_chunk_ready_o(grdw_grc_chunk_ready),
    .host_chunk_is_factor_i(grdw_grc_chunk_is_factor),
    .host_chunk_pe_i(grdw_grc_chunk_pe),
    .host_chunk_idx_i(grdw_grc_chunk_idx),
    .host_chunk_data_i(grdw_grc_chunk_data),
    .host_chunk_mask_i(grdw_grc_chunk_mask),
    .start_valid_i(grdw_grc_start_valid),
    .start_ready_o(grdw_grc_start_ready),
    .start_pe_mask_i(grdw_grc_start_pe_mask),
    .start_k_local_i(grdw_grc_start_k_local),
    .start_do_dma_load_i(grdw_grc_start_do_dma_load),
    .start_do_dma_store_i(grdw_grc_start_do_dma_store),
    .busy_o(grc_busy_o),
    .done_valid_o(grc_done_valid_o),
    .overflow_o(grc_overflow),
    .dma_error_o(grc_dma_error),
    .gs_start_valid_o(grc_gs_start_valid),
    .gs_start_ready_i(grc_gs_start_ready),
    .gs_start_direction_o(grc_gs_start_direction),
    .gs_done_valid_i(gs_done_valid_o),
    .gs_mismatch_i(gs_mismatch_o),
    .gs_overflow_i(gs_overflow_o),
    .sys_bitmap_wr_valid_o(sys_bitmap_wr_valid_o),
    .sys_bitmap_wr_ready_i(sys_bitmap_wr_ready_i),
    .sys_bitmap_wr_is_factor_o(sys_bitmap_wr_is_factor_o),
    .sys_bitmap_wr_next_o(sys_bitmap_wr_next_o),
    .sys_bitmap_wr_chunk_idx_o(sys_bitmap_wr_chunk_idx_o),
    .sys_bitmap_wr_data_o(sys_bitmap_wr_data_o),
    .sys_bitmap_wr_mask_o(sys_bitmap_wr_mask_o),
    .sys_region_clear_o(sys_region_clear_o),
    .sys_region_start_o(sys_region_start_o),
    .sys_region_k_local_o(sys_region_k_local_o),
    .sys_region_done_i(sys_region_done_i),
    .sys_region_quiescent_i(sys_region_quiescent_i)
  );

  global_scheduler_dma_v0 #(
    .NUM_PE(NUM_PE),
    .SPM_ADDR_W(SPM_ADDR_W),
    .AXI_ADDR_W(AXI_ADDR_W),
    .TAG_W(TAG_W),
    .MAX_DESC(MAX_DMA_DESC)
  ) u_gs_dma (
    .clk_i(clk_i),
    .rst_n_i(rst_n_i),
    .clear_i(clear_i || grdw_gs_dma_clear),
    .host_desc_valid_i(grdw_gs_desc_valid),
    .host_desc_ready_o(grdw_gs_desc_ready),
    .host_desc_direction_i(grdw_gs_desc_direction),
    .host_desc_pe_id_i(grdw_gs_desc_pe_id),
    .host_desc_dram_addr_i(grdw_gs_desc_dram_addr),
    .host_desc_spm_addr_i(grdw_gs_desc_spm_addr),
    .host_desc_length_words_i(grdw_gs_desc_length_words),
    .host_desc_tag_i(grdw_gs_desc_tag),
    .start_valid_i(grc_gs_start_valid),
    .start_ready_o(grc_gs_start_ready),
    .start_direction_i(grc_gs_start_direction),
    .busy_o(gs_busy_o),
    .done_valid_o(gs_done_valid_o),
    .loaded_desc_count_o(gs_loaded_desc_count_o),
    .issued_desc_count_o(gs_issued_desc_count_o),
    .overflow_o(gs_overflow_o),
    .mismatch_o(gs_mismatch_o),
    .dma_desc_valid_o(dma_desc_valid_o),
    .dma_desc_ready_i(dma_desc_ready_i),
    .dma_desc_direction_o(dma_desc_direction_o),
    .dma_desc_pe_id_o(dma_desc_pe_id_o),
    .dma_desc_dram_addr_o(dma_desc_dram_addr_o),
    .dma_desc_spm_addr_o(dma_desc_spm_addr_o),
    .dma_desc_length_words_o(dma_desc_length_words_o),
    .dma_desc_tag_o(dma_desc_tag_o),
    .dma_done_valid_i(dma_done_valid_i),
    .dma_done_tag_i(dma_done_tag_i),
    .dma_done_pe_id_i(dma_done_pe_id_i),
    .dma_error_i(dma_error_i)
  );

endmodule
